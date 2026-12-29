//! Что начнёт и что перестанет синхронизироваться с новой настройкой.
use crate::config::{Config, show};
use crate::rules::{Gate, Rules};
use std::io::{Result, Write};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

fn entries(dir: &Path, rel: &[u8]) -> Vec<(Vec<u8>, std::fs::Metadata, std::path::PathBuf)> {
    let list = std::fs::read_dir(dir).into_iter().flatten().flatten();
    let mut all: Vec<_> = list
        .filter_map(|e| {
            let sep: &[u8] = if rel.is_empty() { b"" } else { b"/" };
            Some(([rel, sep, e.file_name().as_bytes()].concat(), e.metadata().ok()?, e.path()))
        })
        .collect();
    all.sort_by(|a, b| a.0.cmp(&b.0));
    all
}

type At<'a> = (&'a Rules, Gate);

fn step<'a>((rules, up): At<'a>, path: &[u8], dir: bool) -> Option<At<'a>> {
    Some((rules, rules.step(up, path, dir))).filter(|at| at.1 != Gate::Shut)
}

fn total(path: &Path, m: &std::fs::Metadata, rel: &[u8], at: At) -> (u64, u64) {
    if !m.is_dir() {
        return (1, if m.is_file() { m.len() } else { 0 });
    }
    let open = entries(path, rel).into_iter().filter_map(|(rel, m, path)| Some(total(&path, &m, &rel, step(at, &rel, m.is_dir())?)));
    open.fold((0, 0), |a, b| (a.0 + b.0, a.1 + b.1))
}

struct Diff {
    lines: Vec<Vec<u8>>,
    removed: bool,
}

impl Diff {
    fn walk(&mut self, dir: &Path, rel: &[u8], old: Option<At>, new: Option<At>) {
        for (rel, m, path) in entries(dir, rel) {
            let open = |at| step(at, &rel, m.is_dir());
            let (sign, at) = match (old.and_then(open), new.and_then(open)) {
                (old @ Some(_), new @ Some(_)) if m.is_dir() => {
                    self.walk(&path, &rel, old, new);
                    continue;
                }
                (Some(at), None) => ("-", at),
                (None, Some(at)) => ("+", at),
                _ => continue,
            };
            self.removed |= sign == "-";
            let (files, size) = total(&path, &m, &rel, at);
            let mut line = [b"    ", sign.as_bytes(), b" ", &rel].concat();
            if m.is_dir() {
                let _ = write!(line, "/  (файлов: {files}, МБ: {})", size.div_ceil(1_000_000));
            }
            self.lines.push(line);
        }
    }
}

pub fn check(old: Option<&Config>, new: &Config) -> Result<()> {
    let mut out = std::io::stdout().lock();
    let was = |name: &str| old.and_then(|c| c.folders.iter().find(|f| f.name == name));
    let gone = old.iter().flat_map(|c| &c.folders).filter(|f| new.folders.iter().all(|n| n.name != f.name));
    let mut same = true;
    let mut removed = false;
    for f in &new.folders {
        let old = was(&f.name);
        let mut d = Diff { lines: vec![], removed: false };
        d.walk(&f.root, b"", old.map(|f| (&f.rules, Gate::Open)), Some((&f.rules, Gate::Open)));
        if old.is_some() && d.lines.is_empty() {
            continue;
        }
        same = false;
        removed |= d.removed;
        let note = match (old, f.root.is_dir()) {
            (Some(_), _) => "",
            (None, true) => "  новая",
            (None, false) => "  новая, каталога здесь нет, будет создан",
        };
        writeln!(out, "{}{note}", show(&f.name))?;
        for l in d.lines {
            out.write_all(&l)?;
            writeln!(out)?;
        }
    }
    for f in gone {
        (same, removed) = (false, true);
        writeln!(out, "{}  больше не синхронизируется", show(&f.name))?;
    }
    if same {
        writeln!(out, "файлы те же")?;
    }
    if removed {
        writeln!(out, "То, что перестанет синхронизироваться, останется на обеих машинах.")?;
    }
    Ok(())
}
