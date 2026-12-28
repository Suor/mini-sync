//! Правила `.stignore`: решает первое совпавшее, правило каталога покрывает и содержимое.
use std::io::{Error, Result};
use std::path::Path;

enum Where {
    /// Без `/`: сравнивается с именем на любом уровне.
    Name,
    /// `/a/b`: только пути этой глубины.
    Depth(usize),
    /// `/a/**/b`: весь путь.
    Path,
    /// `a/b`: весь путь или его хвост.
    Tail,
}

struct Pat {
    neg: bool,
    text: Vec<u8>,
    at: Where,
}

#[derive(Default)]
pub struct Rules {
    pats: Vec<Pat>,
    /// Исходный текст вместе со включёнными файлами.
    pub text: Vec<u8>,
}

fn class(p: &[u8], ch: u8) -> Option<(bool, usize)> {
    let end = p.iter().skip(2).position(|&x| x == b']')? + 2;
    let neg = p[1] == b'!' || p[1] == b'^';
    let set = &p[if neg { 2 } else { 1 }..end];
    let mut hit = false;
    let mut i = 0;
    while i < set.len() {
        if i + 2 < set.len() && set[i + 1] == b'-' {
            hit |= set[i] <= ch && ch <= set[i + 2];
            i += 3;
        } else {
            hit |= set[i] == ch;
            i += 1;
        }
    }
    Some((hit != neg && ch != b'/', end + 1))
}

/// `*` и `?` не переходят через `/`, `**` переходит.
fn glob(mut p: &[u8], mut s: &[u8]) -> bool {
    loop {
        let Some(&ch) = p.first() else { return s.is_empty() };
        match ch {
            b'*' => {
                let deep = p.get(1) == Some(&b'*');
                let rest = &p[if deep { 2 } else { 1 }..];
                if rest.is_empty() {
                    return deep || !s.contains(&b'/');
                }
                for i in 0..=s.len() {
                    if glob(rest, &s[i..]) {
                        return true;
                    }
                    if !deep && s.get(i) == Some(&b'/') {
                        return false;
                    }
                }
                return false;
            }
            b'[' if class(p, 0).is_some() => {
                let Some(&x) = s.first() else { return false };
                let (hit, len) = class(p, x).unwrap();
                if !hit {
                    return false;
                }
                p = &p[len..];
            }
            b'?' => {
                if s.first().is_none_or(|&x| x == b'/') {
                    return false;
                }
                p = &p[1..];
            }
            _ => {
                let lit = if ch == b'\\' && p.len() > 1 { p[1] } else { ch };
                if s.first() != Some(&lit) {
                    return false;
                }
                p = &p[if ch == b'\\' && p.len() > 1 { 2 } else { 1 }..];
            }
        }
        s = &s[1..];
    }
}

fn depth(path: &[u8]) -> usize {
    path.iter().filter(|&&b| b == b'/').count() + 1
}

impl Rules {
    pub fn load(root: &Path) -> Result<Rules> {
        let mut r = Rules::default();
        r.include(root, ".stignore")?;
        Ok(r)
    }

    fn include(&mut self, root: &Path, name: &str) -> Result<()> {
        let text = std::fs::read(root.join(name)).map_err(|e| Error::new(e.kind(), format!("{name}: {e}")))?;
        self.text.extend(&text);
        for line in text.split(|&b| b == b'\n').map(|l| l.trim_ascii()) {
            if line.is_empty() || line.starts_with(b"//") {
                continue;
            }
            if let Some(file) = line.strip_prefix(b"#include ") {
                self.include(root, &String::from_utf8_lossy(file.trim_ascii()))?;
                continue;
            }
            let (neg, p) = line.strip_prefix(b"!").map_or((false, line), |p| (true, p));
            if p.is_empty() || p[0] == b'#' || p.starts_with(b"(?") || p.contains(&b'{') || p.ends_with(b"/") {
                let shown = String::from_utf8_lossy(line);
                return Err(Error::other(format!("{name}: правило не поддерживается: {shown}")));
            }
            let deep = p.windows(2).any(|w| w == b"**");
            let (text, at) = match p.strip_prefix(b"/") {
                Some(p) if deep => (p, Where::Path),
                Some(p) => (p, Where::Depth(depth(p))),
                None if deep || p.contains(&b'/') => (p, Where::Tail),
                None => (p, Where::Name),
            };
            self.pats.push(Pat { neg, text: text.to_vec(), at });
        }
        Ok(())
    }

    /// Номер первого правила для `path`; `above` — ответ для его каталога, у корня `none()`.
    pub fn first(&self, path: &[u8], above: usize) -> usize {
        let name = path.rsplit(|&b| b == b'/').next().unwrap();
        let level = depth(path);
        let hit = |p: &Pat| match p.at {
            Where::Name => glob(&p.text, name),
            Where::Depth(d) => d == level && glob(&p.text, path),
            Where::Path => glob(&p.text, path),
            Where::Tail => {
                glob(&p.text, path) || (0..path.len()).any(|i| path[i] == b'/' && glob(&p.text, &path[i + 1..]))
            }
        };
        self.pats[..above].iter().position(hit).unwrap_or(above)
    }

    pub fn none(&self) -> usize {
        self.pats.len()
    }

    pub fn ignored(&self, first: usize) -> bool {
        self.pats.get(first).is_some_and(|p| !p.neg)
    }

    /// `first` для пути целиком, от корня папки.
    pub fn first_deep(&self, path: &[u8]) -> usize {
        let mut best = self.none();
        for i in 0..=path.len() {
            if i > 0 && (i == path.len() || path[i] == b'/') {
                best = self.first(&path[..i], best);
            }
        }
        best
    }

    /// Может ли внутри игнорируемого каталога найтись то, что вернул `!`.
    pub fn can_reenter(&self, path: &[u8], first: usize) -> bool {
        let level = depth(path);
        self.pats[..first].iter().filter(|p| p.neg).any(|p| match p.at {
            Where::Depth(d) if d <= level => false,
            Where::Depth(_) => {
                let cut = p.text.iter().enumerate().filter(|&(_, &b)| b == b'/').nth(level - 1).unwrap().0;
                glob(&p.text[..cut], path)
            }
            _ => true,
        })
    }
}
