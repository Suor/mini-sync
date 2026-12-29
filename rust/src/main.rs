mod check;
mod config;
mod daemon;
mod index;
mod rules;
mod sys;

use std::io::{Error, Read, Result, Write};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};

fn ask(line: &str) -> Result<Vec<u8>> {
    let mut s = UnixStream::connect(config::state().join("sock"))?;
    writeln!(s, "{line}")?;
    let mut out = vec![];
    s.read_to_end(&mut out)?;
    Ok(out)
}

fn main() {
    if let Err(e) = command() {
        eprintln!("{e}");
        std::process::exit(1);
    }
}

fn command() -> Result<()> {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    let mut file = config::home().join(".config/mini-sync/config");
    let mut me = std::fs::read_to_string("/proc/sys/kernel/hostname")?.trim().split('.').next().unwrap().to_string();
    while args.len() > 1 && args[0].starts_with('-') {
        match args[0].as_str() {
            "-c" => file = PathBuf::from(args.remove(1)),
            "-n" => me = args.remove(1),
            _ => break,
        }
        args.remove(0);
    }
    match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["run"] => run(file, &me),
        ["check"] => check::check(config::current(&file, &me)?.as_ref(), &config::draft(&file, &me)?),
        ["status" | "rescan"] => std::io::stdout().write_all(&ask(&args[0])?),
        ["list", folder] => {
            // Оболочка раскрывает `~/` сама.
            let path = Path::new(folder);
            let name = path.strip_prefix(config::home()).unwrap_or(path).display().to_string();
            std::io::stdout().write_all(&ask(&format!("list {}", name.trim_end_matches('/')))?)
        }
        _ => {
            eprintln!("mini-sync [-c FILE] [-n HOSTNAME] run | check | status | list FOLDER | rescan");
            std::process::exit(2);
        }
    }
}

fn run(file: PathBuf, me: &str) -> Result<()> {
    let state = config::state();
    std::fs::create_dir_all(&state)?;
    std::fs::create_dir_all(config::versions())?;
    let lock = std::fs::File::create(state.join("lock"))?;
    lock.try_lock().map_err(|_| Error::other("already running"))?;
    // О негодном файле скажет `status`: из-за опечатки синхронизация не встаёт.
    let cfg = match (config::load(&file, me), config::current(&file, me)) {
        (Err(_), Ok(Some(old))) => old,
        (new, _) => new?,
    };
    let sock = state.join("sock");
    let _ = std::fs::remove_file(&sock);
    let control = UnixListener::bind(&sock)?;
    daemon::Daemon::new(cfg)?.run(control)
}
