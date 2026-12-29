// Настройка: один файл на все машины. Копия последнего годного лежит в state_dir на случай ошибки в нём.
import std;
import os;
import sys;
import bytes;
import rules;

const PORT = 22100;

// name — путь от домашнего каталога, у самого домашнего пуст: по нему папку узнают обе стороны.
struct Folder { name: u8[..4096], root: u8[..4096], rules: Rules = Rules { .. }, stopped: bool = false, err: u8[..512] = "" }
struct Config {
    name: u8[..256] = "",
    peer: u8[..256] = "",
    ip: u32 = 0,
    port: i32 = 0,
    peer_ip: u32 = 0,
    peer_port: i32 = 0,
    hash: u64 = 0,
}
struct Host { name: u8[..256], ip: u32, port: i32 }

var cfg = Config { .. };
var folders: Folder[>..];
var home: u8[>..];
var state_dir: u8[>..];
var versions_dir: u8[>..];

fn init_dirs() {
    env("HOME", home);
    format(state_dir, home, "/.local/state/mini-sync");
    format(versions_dir, home, "/.local/share/mini-sync/versions");
}

fn show(name: const u8[:]) -> u8[>..] {
    if starts_with(name, "/") { return str(name); }
    return str(if name.len > 0 { "~/" } else { "~" }, name);
}

fn trim_slashes(s: const u8[:]) -> const u8[:] {
    var n = s.len;
    while n > 0 && s[n - 1] == '/' { n -= 1; }
    return s[..n];
}

// Часть path ниже каталога dir; пусто, если он не внутри.
fn below(dir: const u8[:], path: const u8[:]) -> const u8[:] {
    let n = if ends_with(dir, "/") { dir.len - 1 } else { dir.len };
    let inside = path.len > n + 1 && path[..n] == dir[..n] && path[n] == '/';
    return path[if inside { n + 1 } else { path.len }..];
}

fn real(path: const u8[:]) -> u8[>..] {
    var buf: u8[4096] = [0; 4096];
    let n = ms_realpath(path, buf);
    var out: u8[>..] = [];
    out.append(if n < 0 { path } else { buf[..n] });
    return out;
}

// `#` начинает примечание в начале строки и после пробела, `\#` — просто знак.
fn uncomment(line: const u8[:]) -> const u8[:] {
    for ch, i in line {
        if ch == '#' && (i == 0 || is_space(line[i - 1])) { return trim(line[..i]); }
    }
    return trim(line);
}

// Пустая строка в err — успех.
fn add_folder(list: Folder[>..]&, head: const u8[:], err: u8[>..]&) {
    var path: u8[>..] = [];
    for ch, i in head {
        if ch != '\\' || i + 1 == head.len || head[i + 1] != '#' { path.push(ch); }
    }
    var from = 0;
    if path == "~" || starts_with(path, "~/") {
        from = 1;
        while from < path.len && path[from] == '/' { from += 1; }
    } else if path.len < 2 || path[0] != '/' {
        format(err, "unknown section: [", path, "]");
        return;
    }
    let name = trim_slashes(path[from..]);
    for part in split(name, '/') {
        if part == "." || part == ".." {
            err.append("folder path has . or .. in it");
            return;
        }
    }
    let absolute = starts_with(name, "/");
    let root = real(str(if absolute { "" } else { home[..] }, if absolute || name.len == 0 { "" } else { "/" }, name));
    for &f in list {
        if f.root == root {
            format(err, "duplicate folder ", head);
            return;
        }
    }
    list.push(Folder { name: name, root: root });
}

// Порт указывают, только если он не обычный.
fn add_host(hosts: Host[>..]&, line: const u8[:], err: u8[>..]&) {
    let left_part, right_part, found = split_once(line, '=');
    if !found {
        err.append("expected: name = address");
        return;
    }
    let name = trim(left_part);
    let addr = trim(right_part);
    for &h in hosts {
        if h.name == name {
            format(err, "duplicate host ", name);
            return;
        }
    }
    let host, port_text, has_port = split_once(addr, ':');
    let ip = ms_ip(host);
    let port, good = parse_int(port_text);
    let digits = all(port_text) { ascii::is_digit(it) };
    if ip < 0 || has_port && !(good && digits && port < 65536) {
        format(err, "expected an IPv4 address, not ", addr);
        return;
    }
    hosts.push(Host { name: name, ip: ip as! u32, port: (if has_port { port } else { PORT }) as! i32 });
}

// Правила общие, затем свои; закрыты и другие папки внутри этой.
fn finish_folder(list: Folder[>..]&, f: i64, common: Pat[>..]&, err: u8[>..]&) {
    let own = list[f].rules;
    var all_rules = Rules { lo: pats.len, .. };
    for p in common { pats.push(p); }
    all_rules.hi = pats.len;
    // Скорее всего, хотели «только это», а синхронизировалось бы всё.
    if own.hi > own.lo && pats[own.lo].open {
        let text = str(text_of(pats[own.lo]));
        if gate(all_rules, text, true) == OPEN {
            format(err, "[", show(list[f].name), "]: ", text, " is synced anyway; to sync only what is named, start with !/*");
            return;
        }
    }
    for i in own.lo..own.hi {
        let p = pats[i];
        pats.push(p);
    }
    all_rules.hi = pats.len;
    all_rules.apart_lo = aparts.len;
    for &other in list { add_apart(below(list[f].root, other.root)); }
    add_apart(below(list[f].root, real(state_dir)));
    add_apart(below(list[f].root, real(versions_dir)));
    all_rules.apart_hi = aparts.len;
    list[f].rules = all_rules;
}

const NONE: u8 = 0;
const HOSTS: u8 = 1;
const IGNORE: u8 = 2;
const FOLDER: u8 = 3;

fn parse(file: const u8[:], text: const u8[:], own_name: const u8[:], c: Config&, list: Folder[>..]&, err: u8[>..]&) {
    var section = NONE;
    var hosts: Host[>..] = [];
    var common: Pat[>..] = [];
    var bad: u8[>..] = [];
    for raw, n in split(text, '\n') {
        let line = uncomment(raw);
        if line.len == 0 { continue; }
        if line.len > 1 && line[0] == '[' && last(line) == ']' {
            let head = line[1..line.len - 1];
            if head == "hosts" {
                section = HOSTS;
            } else if head == "ignore" {
                section = IGNORE;
            } else {
                section = FOLDER;
                add_folder(list, head, bad);
                if bad.len == 0 { list[list.len - 1].rules = Rules { lo: pats.len, hi: pats.len, .. }; }
            }
        } else if section == NONE {
            bad.append("line before the first section");
        } else if section == HOSTS {
            add_host(hosts, line, bad);
        } else if !add_pat(line) {
            format(bad, "unsupported rule: ", line);
        } else if section == FOLDER {
            list[list.len - 1].rules.hi = pats.len;
        } else {
            var p = pats.pop();
            if !p.open { bad.append("[ignore] lines go without !"); }
            p.open = false;
            common.push(p);
        }
        if bad.len > 0 {
            format(err, file, ":", n + 1, ": ", bad);
            return;
        }
    }

    let own = find_index(hosts) { it.name == own_name };
    if own < 0 {
        format(bad, "this machine, ", own_name, ", is not in [hosts]");
    } else if hosts.len != 2 {
        bad.append("[hosts] should have exactly two machines for now");
    } else if list.len == 0 {
        bad.append("no folders");
    }
    for f in list.len { if bad.len == 0 { finish_folder(list, f, common, bad); } }
    if bad.len > 0 {
        format(err, file, ": ", bad);
        return;
    }
    let us .= hosts[own];
    let them .= hosts[1 - own];
    c.name = us.name;
    c.ip = us.ip;
    c.port = us.port;
    c.peer = them.name;
    c.peer_ip = them.ip;
    c.peer_port = them.port;
    c.hash = xxh64(text, 0);
}

// Файл без последствий для работающей программы.
fn draft_config(file: const u8[:], own_name: const u8[:], c: Config&, list: Folder[>..]&, err: u8[>..]&) {
    var text: u8[>..] = [];
    if read_file(file, text) { parse(file, text, own_name, c, list, err); } else { format(err, file, ": cannot read"); }
}

fn active() -> u8[>..] { str(state_dir, "/config") }

// Последняя годная настройка; false, если ещё не было ни одной.
fn current_config(own_name: const u8[:], c: Config&, list: Folder[>..]&, err: u8[>..]&) -> bool {
    if !file_exists(active()) { return false; }
    draft_config(active(), own_name, c, list, err);
    return true;
}

// Читает файл и, если он годен, запоминает его.
fn load_config(file: const u8[:], own_name: const u8[:], c: Config&, list: Folder[>..]&, err: u8[>..]&) {
    var text: u8[>..] = [];
    if !read_file(file, text) {
        format(err, file, ": cannot read");
        return;
    }
    parse(file, text, own_name, c, list, err);
    if err.len == 0 && !write_file_atomic(active(), text) { format(err, active(), ": cannot write"); }
}
