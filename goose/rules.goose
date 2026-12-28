// Правила .stignore: решает первое совпавшее, правило каталога покрывает и содержимое.
import std;
import os;
import sys;

const AT_NAME: u8 = 0;  // без `/`: сравнивается с именем на любом уровне
const AT_DEPTH: u8 = 1; // `/a/b`: только пути этой глубины
const AT_PATH: u8 = 2;  // `/a/**/b`: весь путь
const AT_TAIL: u8 = 3;  // `a/b`: весь путь или его хвост

struct Pat { neg: bool, at: u8, depth: i64, text: u32, len: u32 }
// Правила одной папки: pats[lo..hi].
struct Rules { lo: i64 = 0, hi: i64 = 0 }

var pats: Pat[>..];
var pat_text: u8[>..];
// Текст правил разбираемой папки вместе со включёнными файлами.
var rule_src: u8[>..];

fn text_of(p: Pat&) -> const u8[:] { pat_text[p.text..p.text + p.len] }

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

// `*` и `?` не переходят через `/`, `**` переходит.
recursive fn glob(pat: const u8[:], str: const u8[:]) -> bool {
    var p = pat;
    var s = str;
    while p.len > 0 {
        let ch = p[0];
        if ch == '*' {
            let deep = p.len > 1 && p[1] == '*';
            let rest = p[if deep { 2 } else { 1 }..];
            if rest.len == 0 { return deep || !contains(s, '/'); }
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

fn add_rule(line: const u8[:]) -> bool {
    let neg = line[0] == '!';
    var p = if neg { line[1..] } else { line };
    if p.len == 0 || p[0] == '#' || starts_with(p, "(?") || contains(p, '{') || last(p) == '/' { return false; }
    let deep = find(p, "**") >= 0;
    var at = AT_NAME;
    if p[0] == '/' {
        p = p[1..];
        at = if deep { AT_PATH } else { AT_DEPTH };
    } else if deep || contains(p, '/') {
        at = AT_TAIL;
    }
    pats.push(Pat { neg: neg, at: at, depth: depth_of(p), text: pat_text.len as! u32, len: p.len as! u32 });
    pat_text.append(p);
    return true;
}

// Пустая строка в err — успех.
recursive fn include(root: const u8[:], name: const u8[:], err: u8[>..]&) {
    let lo = rule_src.len;
    if !read_file(str(root, "/", name), rule_src) {
        format(err, name, ": не читается");
        return;
    }
    let hi = rule_src.len;
    var at = lo;
    while at < hi && err.len == 0 {
        let n = position(rule_src[at..hi], '\n');
        let end = if n < 0 { hi } else { at + n };
        let line = trim(rule_src[at..end]);
        at = end + 1;
        if line.len == 0 || starts_with(line, "//") { continue; }
        if starts_with(line, "#include ") {
            include(root, trim(line[9..]), err);
        } else if !add_rule(line) {
            format(err, name, ": правило не поддерживается: ", line);
        }
    }
}

fn load_rules(root: const u8[:], err: u8[>..]&) -> Rules {
    rule_src.clear();
    let lo = pats.len;
    include(root, ".stignore", err);
    return Rules { lo: lo, hi: pats.len };
}

fn none(r: Rules&) -> i64 { r.hi - r.lo }
fn ignored(r: Rules&, first: i64) -> bool { first < r.none() && !pats[r.lo + first].neg }

fn hits(p: Pat&, path: const u8[:], name: const u8[:], level: i64) -> bool {
    let text = text_of(p);
    if p.at == AT_NAME { return glob(text, name); }
    if p.at == AT_DEPTH { return p.depth == level && glob(text, path); }
    if glob(text, path) { return true; }
    if p.at == AT_TAIL {
        for ch, i in path { if ch == '/' && glob(text, path[i + 1..]) { return true; } }
    }
    return false;
}

// Номер первого правила для path; above — ответ для его каталога, у корня none().
fn first(r: Rules&, path: const u8[:], above: i64) -> i64 {
    let name = path[rfind(path, "/") + 1..];
    let level = depth_of(path);
    for i in above {
        if hits(pats[r.lo + i], path, name, level) { return i; }
    }
    return above;
}

// first для пути целиком, от корня папки.
fn first_deep(r: Rules&, path: const u8[:]) -> i64 {
    var best = r.none();
    for i in 1..path.len + 1 {
        if i == path.len || path[i] == '/' { best = r.first(path[..i], best); }
    }
    return best;
}

// Может ли внутри игнорируемого каталога найтись то, что вернул `!`.
fn can_reenter(r: Rules&, path: const u8[:], first: i64) -> bool {
    let level = depth_of(path);
    for i in first {
        let p .= pats[r.lo + i];
        if !p.neg { continue; }
        if p.at != AT_DEPTH { return true; }
        if p.depth <= level { continue; }
        let text = text_of(p);
        var cut = 0;
        var seen = 0;
        while seen < level {
            if text[cut] == '/' { seen += 1; }
            cut += 1;
        }
        if glob(text[..cut - 1], path) { return true; }
    }
    return false;
}
