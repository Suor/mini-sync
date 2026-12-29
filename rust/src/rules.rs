//! Правила папки: сначала открыто всё, строка с `!` закрывает, без него открывает, решает последнее совпавшее.
use xxhash_rust::xxh64::xxh64;

#[derive(Clone)]
enum Where {
    /// Без `/`: сравнивается с именем на любом уровне.
    Name,
    /// `/a/b`: только пути этой глубины.
    Depth(usize),
    /// `/a/**/b`: весь путь.
    Path,
}

#[derive(Clone)]
pub struct Pat {
    pub open: bool,
    dir: bool,
    pub text: Vec<u8>,
    at: Where,
}

#[derive(Clone, Copy, PartialEq)]
pub enum Gate {
    Open,
    /// Каталог закрыт, но в глубину ведёт правило не раньше этого по счёту.
    Road(usize),
    Shut,
}

#[derive(Clone, Default)]
pub struct Rules {
    pub pats: Vec<Pat>,
    /// Пути, закрытые безусловно: другие папки и своё состояние.
    pub apart: Vec<Vec<u8>>,
}

impl Pat {
    pub fn parse(line: &str) -> Result<Pat, String> {
        let (open, p) = line.strip_prefix('!').map_or((true, line), |p| (false, p));
        let (dir, p) = p.strip_suffix('/').map_or((false, p), |p| (true, p));
        let (rooted, p) = p.strip_prefix('/').map_or((p.contains('/'), p), |p| (true, p));
        // В git скобки буквальны, в Mutagen — перечисление: молча выбрать одно значило бы не закрыть нужное.
        let odd = |part: &str| part.is_empty() || part == "." || part == ".." || part.contains("**") && part != "**";
        if p.contains('{') || p.split('/').any(odd) {
            return Err(format!("правило не поддерживается: {line}"));
        }
        let at = match (rooted, p.contains("**")) {
            (false, _) => Where::Name,
            (true, true) => Where::Path,
            (true, false) => Where::Depth(depth(p.as_bytes())),
        };
        Ok(Pat { open, dir, text: p.into(), at })
    }

    /// Может ли совпасть что-то внутри каталога `path`.
    fn leads(&self, path: &[u8]) -> bool {
        let mut parts = self.text.split(|&b| b == b'/');
        for name in path.split(|&b| b == b'/') {
            match parts.next() {
                Some(b"**") => return true,
                Some(p) if glob(p, name) => {}
                _ => return false,
            }
        }
        parts.next().is_some()
    }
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

/// `*` и `?` не переходят через `/`, `**` переходит, а `**/` может не совпасть ни с чем.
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
                if deep && rest[0] == b'/' && glob(&rest[1..], s) {
                    return true;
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
    pub fn sum(&self) -> u64 {
        let pats = self.pats.iter().map(|p| [&[p.open as u8, p.dir as u8, matches!(p.at, Where::Name) as u8], &p.text[..]].concat());
        pats.chain(self.apart.iter().cloned()).fold(0, |sum, p| xxh64(&p, sum))
    }

    /// Что с `path`, если с каталогом над ним — `up`.
    pub fn step(&self, up: Gate, path: &[u8], dir: bool) -> Gate {
        let from = match up {
            Gate::Shut => return Gate::Shut,
            Gate::Road(n) => n,
            Gate::Open => 0,
        };
        if self.apart.iter().any(|p| p == path) {
            return Gate::Shut;
        }
        let name = path.rsplit(|&b| b == b'/').next().unwrap();
        let level = depth(path);
        let hit = |(_, p): &(usize, &Pat)| {
            (dir || !p.dir)
                && match p.at {
                    // Имя не открывает ничего в закрытом каталоге: ради него пришлось бы обходить все.
                    Where::Name => (up == Gate::Open || !p.open) && glob(&p.text, name),
                    Where::Depth(d) => d == level && glob(&p.text, path),
                    Where::Path => glob(&p.text, path),
                }
        };
        let from = match self.pats.iter().enumerate().skip(from).rev().find(hit) {
            Some((_, p)) if p.open => return Gate::Open,
            Some((i, _)) => i + 1,
            None if up == Gate::Open => return Gate::Open,
            None => from,
        };
        let road = |p: &Pat| p.open && !matches!(p.at, Where::Name) && p.leads(path);
        if dir && self.pats[from..].iter().any(road) { Gate::Road(from) } else { Gate::Shut }
    }

    /// То же от корня папки.
    pub fn gate(&self, path: &[u8], dir: bool) -> Gate {
        let ends = (1..=path.len()).filter(|&i| i == path.len() || path[i] == b'/');
        ends.fold(Gate::Open, |up, i| self.step(up, &path[..i], dir || i < path.len()))
    }
}
