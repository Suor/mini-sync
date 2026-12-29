// Правила папки: сначала открыто всё, строка с `!` закрывает, без него открывает, решает последнее совпавшее.
import std;
import sys;
import bytes;

const AT_NAME: u8 = 0;  // без `/`: сравнивается с именем на любом уровне
const AT_DEPTH: u8 = 1; // `/a/b`: только пути этой глубины
const AT_PATH: u8 = 2;  // `/a/**/b`: весь путь

struct Pat { open: bool, dir: bool, at: u8, depth: i64, text: u32, len: u32 }
struct Apart { text: u32, len: u32 }
// Правила одной папки: pats[lo..hi]. aparts — пути, закрытые безусловно: другие папки и своё состояние.
struct Rules { lo: i64 = 0, hi: i64 = 0, apart_lo: i64 = 0, apart_hi: i64 = 0 }

// Ответ для пути. Не меньше нуля — каталог закрыт, но в глубину ведёт правило не раньше этого.
const OPEN = -1;
const SHUT = -2;

var pats: Pat[>..<];
var aparts: Apart[>..];
var rule_text: u8[>..];

fn text_of(p: Pat&) -> const u8[:] { rule_text[p.text..p.text + p.len] }
fn text_of(a: Apart&) -> const u8[:] { rule_text[a.text..a.text + a.len] }

fn class(p: const u8[:], ch: u8) -> bool, i64 {
    let end = position(p[2..], ']') + 2;
    let neg = p[1] == '!' || p[1] == '^';
    var i = if neg { 2 } else { 1 };
    var hit = false;
    while i < end {
        if i + 2 < end && p[i + 1] == '-' {
            if p[i] <= ch && ch <= p[i + 2] { hit = true; }
            i += 3;
        } else {
            if p[i] == ch { hit = true; }
            i += 1;
        }
    }
    return hit != neg && ch != '/', end + 1;
}

// `*` и `?` не переходят через `/`, `**` переходит, а `**/` может не совпасть ни с чем.
recursive fn glob(pat: const u8[:], str: const u8[:]) -> bool {
    var p = pat;
    var s = str;
    while p.len > 0 {
        let ch = p[0];
        if ch == '*' {
            let deep = p.len > 1 && p[1] == '*';
            let rest = p[if deep { 2 } else { 1 }..];
            if rest.len == 0 { return deep || !contains(s, '/'); }
            if deep && rest[0] == '/' && glob(rest[1..], s) { return true; }
            for i in s.len + 1 {
                if glob(rest, s[i..]) { return true; }
                if !deep && i < s.len && s[i] == '/' { return false; }
            }
            return false;
        }
        if s.len == 0 { return false; }
        if ch == '[' && p.len > 2 && position(p[2..], ']') >= 0 {
            let hit, n = class(p, s[0]);
            if !hit { return false; }
            p = p[n..];
        } else if ch == '?' {
            if s[0] == '/' { return false; }
            p = p[1..];
        } else {
            let quoted = ch == '\\' && p.len > 1;
            if s[0] != (if quoted { p[1] } else { ch }) { return false; }
            p = p[if quoted { 2 } else { 1 }..];
        }
        s = s[1..];
    }
    return s.len == 0;
}

fn depth_of(path: const u8[:]) -> i64 {
    var n = 1;
    for ch in path { if ch == '/' { n += 1; } }
    n
}

fn add_pat(line: const u8[:]) -> bool {
    let open = line[0] != '!';
    var p = if open { line } else { line[1..] };
    let dir = ends_with(p, "/");
    if dir { p = p[..p.len - 1]; }
    let root = starts_with(p, "/");
    if root { p = p[1..]; }
    // В git скобки буквальны, в Mutagen — перечисление: молча выбрать одно значило бы не закрыть нужное.
    if contains(p, '{') { return false; }
    for part in split(p, '/') {
        if part.len == 0 || part == "." || part == ".." || find(part, "**") >= 0 && part != "**" { return false; }
    }
    let at = if !root && !contains(p, '/') { AT_NAME } else if find(p, "**") >= 0 { AT_PATH } else { AT_DEPTH };
    pats.push(Pat { open: open, dir: dir, at: at, depth: depth_of(p), text: rule_text.len as! u32, len: p.len as! u32 });
    rule_text.append(p);
    return true;
}

fn add_apart(path: const u8[:]) {
    if path.len == 0 { return; }
    aparts.push(Apart { text: rule_text.len as! u32, len: path.len as! u32 });
    rule_text.append(path);
}

// Может ли совпасть что-то внутри каталога path.
fn leads(p: Pat&, path: const u8[:]) -> bool {
    var text = text_of(p);
    var rest = path;
    loop {
        let part, text_tail, deeper = split_once(text, '/');
        let name, rest_tail, more = split_once(rest, '/');
        if part == "**" { return true; }
        if !deeper || !glob(part, name) { return false; }
        if !more { return true; }
        text = text_tail;
        rest = rest_tail;
    }
}

fn sum_rules(r: Rules, seed: u64) -> u64 {
    var sum = seed;
    for i in r.lo..r.hi {
        let p .= pats[i];
        let kind: u8[3] = [if p.open { 1 } else { 0 }, if p.dir { 1 } else { 0 }, if p.at == AT_NAME { 1 } else { 0 }];
        sum = xxh64(text_of(p), xxh64(kind, sum));
    }
    for i in r.apart_lo..r.apart_hi { sum = xxh64(text_of(aparts[i]), sum); }
    return sum;
}

fn hits(p: Pat&, path: const u8[:], name: const u8[:], level: i64) -> bool {
    if p.at == AT_NAME { return glob(text_of(p), name); }
    return (p.at == AT_PATH || p.depth == level) && glob(text_of(p), path);
}

// Что с path, если с каталогом над ним — up.
fn step(r: Rules, up: i64, path: const u8[:], dir: bool) -> i64 {
    if up == SHUT { return SHUT; }
    for i in r.apart_lo..r.apart_hi { if text_of(aparts[i]) == path { return SHUT; } }
    let name = path[rfind(path, "/") + 1..];
    let level = depth_of(path);
    var from = if up == OPEN { 0 } else { up };
    var open = up == OPEN;
    var i = r.hi - r.lo;
    while i > from {
        i -= 1;
        let p .= pats[r.lo + i];
        // Имя не открывает ничего в закрытом каталоге: ради него пришлось бы обходить все.
        if p.dir && !dir || p.at == AT_NAME && p.open && up != OPEN || !hits(p, path, name, level) { continue; }
        if p.open { return OPEN; }
        from = i + 1;
        open = false;
        break;
    }
    if open { return OPEN; }
    if !dir { return SHUT; }
    for k in r.lo + from..r.hi {
        let p .= pats[k];
        if p.open && p.at != AT_NAME && leads(p, path) { return from; }
    }
    return SHUT;
}

// То же от корня папки.
fn gate(r: Rules, path: const u8[:], dir: bool) -> i64 {
    var g = OPEN;
    for i in 1..path.len + 1 {
        if i == path.len || path[i] == '/' { g = step(r, g, path[..i], dir || i < path.len); }
    }
    return g;
}
