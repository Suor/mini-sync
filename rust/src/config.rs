//! Настройка: один файл на все машины. Копия последнего годного лежит в `state` на случай ошибки в нём.
use crate::rules::{Gate, Pat, Rules};
use std::io::{Error, ErrorKind, Result};
use std::net::SocketAddrV4;
use std::path::{Path, PathBuf};
use xxhash_rust::xxh64::xxh64;

const PORT: u16 = 22100;

pub struct Config {
    pub name: String,
    pub addr: SocketAddrV4,
    pub peer: String,
    pub peer_addr: SocketAddrV4,
    pub folders: Vec<Folder>,
    pub file: PathBuf,
    pub hash: u64,
}

pub struct Folder {
    /// Путь от домашнего каталога: по нему папку узнают обе стороны. У самого домашнего он пуст.
    pub name: String,
    pub root: PathBuf,
    pub rules: Rules,
}

pub fn home() -> PathBuf {
    PathBuf::from(std::env::var_os("HOME").unwrap_or_default())
}

pub fn state() -> PathBuf {
    home().join(".local/state/mini-sync")
}

pub fn versions() -> PathBuf {
    home().join(".local/share/mini-sync/versions")
}

pub fn show(name: &str) -> String {
    match name {
        "" => "~".into(),
        n if n.starts_with('/') => n.into(),
        n => format!("~/{n}"),
    }
}

fn real(path: PathBuf) -> PathBuf {
    path.canonicalize().unwrap_or(path)
}

/// Порт указывают, только если он не обычный.
fn address(s: &str) -> Option<SocketAddrV4> {
    s.parse().ok().or_else(|| Some(SocketAddrV4::new(s.parse().ok()?, PORT)))
}

/// `#` начинает примечание в начале строки и после пробела, `\#` — просто знак.
fn uncomment(line: &str) -> &str {
    let at = line.match_indices('#').find(|&(i, _)| line[..i].chars().next_back().is_none_or(char::is_whitespace));
    line[..at.map_or(line.len(), |a| a.0)].trim()
}

fn folder(path: &str) -> std::result::Result<Folder, String> {
    let name = match path.strip_prefix('~') {
        Some(rest) if rest.is_empty() || rest.starts_with('/') => rest.trim_matches('/'),
        None if path.starts_with('/') && path.len() > 1 => path.trim_end_matches('/'),
        _ => return Err(format!("unknown section: [{path}]")),
    };
    if name.split('/').any(|p| p == "." || p == "..") {
        return Err("folder path has . or .. in it".into());
    }
    Ok(Folder { name: name.into(), root: real(home().join(name)), rules: Rules::default() })
}

enum Section {
    None,
    Hosts,
    Ignore,
    Folder,
}

fn parse(file: &Path, text: &str, me: &str) -> Result<Config> {
    let mut section = Section::None;
    let mut hosts: Vec<(SocketAddrV4, String)> = vec![];
    let mut common: Vec<Pat> = vec![];
    let mut folders: Vec<Folder> = vec![];
    for (n, line) in text.lines().enumerate() {
        let bad = |what: String| Error::other(format!("{}:{}: {what}", file.display(), n + 1));
        let line = uncomment(line);
        if line.is_empty() {
            continue;
        }
        if let Some(head) = line.strip_prefix('[').and_then(|l| l.strip_suffix(']')) {
            section = match head {
                "hosts" => Section::Hosts,
                "ignore" => Section::Ignore,
                path => {
                    let f = folder(&path.replace("\\#", "#")).map_err(bad)?;
                    if folders.iter().any(|o| o.root == f.root) {
                        return Err(bad(format!("duplicate folder {path}")));
                    }
                    folders.push(f);
                    Section::Folder
                }
            };
            continue;
        }
        match section {
            Section::None => return Err(bad("line before the first section".into())),
            Section::Hosts => {
                let (name, addr) = line.split_once('=').ok_or_else(|| bad("expected: name = address".into()))?;
                let (name, addr) = (name.trim(), addr.trim());
                if hosts.iter().any(|h| h.1 == name) {
                    return Err(bad(format!("duplicate host {name}")));
                }
                hosts.push((address(addr).ok_or_else(|| bad(format!("expected an IPv4 address, not {addr}")))?, name.into()));
            }
            Section::Ignore => {
                let mut pat = Pat::parse(line).map_err(bad)?;
                if !std::mem::replace(&mut pat.open, false) {
                    return Err(bad("[ignore] lines go without !".into()));
                }
                common.push(pat);
            }
            Section::Folder => folders.last_mut().unwrap().rules.pats.push(Pat::parse(line).map_err(bad)?),
        }
    }

    let bad = |what: String| Error::other(format!("{}: {what}", file.display()));
    let own = hosts.iter().position(|h| h.1 == me).ok_or_else(|| bad(format!("this machine, {me}, is not in [hosts]")))?;
    if hosts.len() != 2 {
        return Err(bad("[hosts] should have exactly two machines for now".into()));
    }
    let ((peer_addr, peer), (addr, _)) = (hosts.swap_remove(1 - own), hosts.pop().unwrap());

    if folders.is_empty() {
        return Err(bad("no folders".into()));
    }
    let mut taken: Vec<PathBuf> = folders.iter().map(|f| f.root.clone()).collect();
    taken.extend([real(state()), real(versions())]);
    for f in &mut folders {
        let own = std::mem::replace(&mut f.rules.pats, common.clone());
        // Скорее всего, хотели «только это», а синхронизировалось бы всё.
        if let Some(p) = own.first().filter(|p| p.open && f.rules.gate(&p.text, true) == Gate::Open) {
            let text = String::from_utf8_lossy(&p.text);
            return Err(bad(format!("[{}]: {text} is synced anyway; to sync only what is named, start with !/*", show(&f.name))));
        }
        f.rules.pats.extend(own);
        let inner = taken.iter().filter_map(|p| p.strip_prefix(&f.root).ok()).filter(|p| !p.as_os_str().is_empty());
        f.rules.apart = inner.map(|p| p.as_os_str().as_encoded_bytes().to_vec()).collect();
    }
    Ok(Config { name: me.into(), addr, peer, peer_addr, folders, file: file.into(), hash: xxh64(text.as_bytes(), 0) })
}

fn read(file: &Path) -> Result<String> {
    std::fs::read_to_string(file).map_err(|e| Error::new(e.kind(), format!("{}: {e}", file.display())))
}

fn active() -> PathBuf {
    state().join("config")
}

/// Файл без последствий для работающей программы.
pub fn draft(file: &Path, me: &str) -> Result<Config> {
    parse(file, &read(file)?, me)
}

/// Последняя годная настройка; `None`, если ещё не было ни одной.
pub fn current(file: &Path, me: &str) -> Result<Option<Config>> {
    match read(&active()) {
        Ok(text) => parse(&active(), &text, me).map(|c| Some(Config { file: file.into(), ..c })),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

/// Читает файл и, если он годен, запоминает его.
pub fn load(file: &Path, me: &str) -> Result<Config> {
    let text = read(file)?;
    let cfg = parse(file, &text, me)?;
    activate(&text)?;
    Ok(cfg)
}

fn activate(text: &str) -> Result<()> {
    std::fs::create_dir_all(state())?;
    let tmp = state().join("config.new");
    std::fs::write(&tmp, text)?;
    std::fs::File::open(&tmp)?.sync_all()?;
    std::fs::rename(tmp, active())
}
