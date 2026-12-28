mod daemon;
mod index;
mod rules;
mod sys;

use std::io::{Error, Read, Result, Write};
use std::net::{Ipv4Addr, SocketAddrV4};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::PathBuf;

#[derive(Default)]
pub struct Config {
    pub name: String,
    pub peer: String,
    pub listen: Option<SocketAddrV4>,
    pub from: Option<Ipv4Addr>,
    pub connect: Option<SocketAddrV4>,
    pub folders: Vec<(String, PathBuf)>,
    pub state: PathBuf,
    pub versions: PathBuf,
}

fn load(path: &str) -> Result<Config> {
    let home = PathBuf::from(std::env::var_os("HOME").unwrap_or_default());
    let place = |s: &str| home.join(s.strip_prefix("~/").unwrap_or(s));
    let bad = |what: String| Error::other(format!("{path}: {what}"));
    let mut cfg = Config::default();
    let text = std::fs::read_to_string(path).map_err(|e| bad(e.to_string()))?;
    let lines = |t: &str| -> Vec<(String, String)> {
        let kept = t.lines().map(str::trim).filter(|l| !l.is_empty() && !l.starts_with('#'));
        kept.map(|l| l.split_once(char::is_whitespace).unwrap_or((l, ""))).map(|(k, v)| (k.into(), v.trim().into())).collect()
    };
    for (key, val) in lines(&text) {
        let wrong = || bad(format!("{key} {val}"));
        match key.as_str() {
            "name" => cfg.name = val,
            "peer" => cfg.peer = val,
            "listen" => cfg.listen = Some(val.parse().map_err(|_| wrong())?),
            "from" => cfg.from = Some(val.parse().map_err(|_| wrong())?),
            "connect" => cfg.connect = Some(val.parse().map_err(|_| wrong())?),
            "state" => cfg.state = place(&val),
            "versions" => cfg.versions = place(&val),
            "folders" => {
                let list = std::fs::read_to_string(place(&val)).map_err(|e| bad(format!("{val}: {e}")))?;
                for (name, rel) in lines(&list) {
                    let root = place(&rel);
                    cfg.folders.push((name, root.canonicalize().unwrap_or(root)));
                }
            }
            _ => return Err(wrong()),
        }
    }
    if cfg.name.is_empty() || cfg.peer.is_empty() || cfg.name == cfg.peer || cfg.folders.is_empty() {
        return Err(bad("нужны разные name и peer, и folders".into()));
    }
    if cfg.listen.is_some() == cfg.connect.is_some() || cfg.listen.is_some() != cfg.from.is_some() {
        return Err(bad("нужно либо listen с from, либо connect".into()));
    }
    if cfg.state.as_os_str().is_empty() || cfg.versions.as_os_str().is_empty() {
        return Err(bad("нужны state и versions".into()));
    }
    Ok(cfg)
}

fn main() -> Result<()> {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let mut path = format!("{}/.config/mini-sync.conf", std::env::var("HOME").unwrap_or_default());
    if args.first().is_some_and(|a| a == "-c") && args.len() > 1 {
        path = args.remove(1);
        args.remove(0);
    }
    if args.is_empty() {
        eprintln!("mini-sync [-c файл] run | status | list ПАПКА | rescan");
        std::process::exit(2);
    }
    let cfg = load(&path)?;
    let sock = cfg.state.join("sock");
    if args[0] != "run" {
        let mut s = UnixStream::connect(&sock)?;
        writeln!(s, "{}", args.join(" "))?;
        let mut out = vec![];
        s.read_to_end(&mut out)?;
        return std::io::stdout().write_all(&out);
    }
    std::fs::create_dir_all(&cfg.state)?;
    std::fs::create_dir_all(&cfg.versions)?;
    let lock = std::fs::File::create(cfg.state.join("lock"))?;
    lock.try_lock().map_err(|_| Error::other("уже запущен"))?;
    let _ = std::fs::remove_file(&sock);
    let control = UnixListener::bind(&sock)?;
    daemon::Daemon::new(cfg)?.run(control)
}
