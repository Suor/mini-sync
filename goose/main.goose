// mini-sync: один поток, poll на события ФС, пира и управляющий сокет.
import std;
import os;
import dictionary;
import sys;
import bytes;
import rules;
import index;
import scan;
import pull;
import net;

const SETTLE = 1000;
const SETTLE_MAX = 10000;
// Очередь inotify читается не чаще: ядро склеивает повторы, пока её не читают. После затишья шаг растёт от малого.
const EVENTS_EVERY = 250;
const EVENTS_FIRST = 10;
const RECONNECT = 15000;
const TICK = 60000;
const RESCAN = 3600000;
const CLEANUP = 86400000;

const POLLIN: i16 = 1;
const POLLOUT: i16 = 4;

fn column(out: u8[>..]&, s: const u8[:], width: i64) {
    out.append(s);
    for i in s.len..width { out.push(' '); }
}

fn put_status(out: u8[>..]&) {
    var watches = 0;
    for w in wds { if w != NIL { watches += 1; } }
    let quiet = peer.has_synced && peer.cursor >= peer.end && changed.len == 0 && outb.len == 0;
    format(out, "peer=", if !greeted { "offline" } else if quiet { "online" } else { "syncing" },
           " watches=", watches, " pending=", dirty.len, "\n");
    if watch_err < 0 { format(out, "    inotify: errno ", -watch_err, "\n"); }
    var files: i64[>..] = [];
    var waits: i64[>..] = [];
    var errors: i64[>..] = [];
    var conflicts: i64[>..] = [];
    var copies: u32[>..] = [];
    for &d in folders { files.push(0); waits.push(0); errors.push(0); conflicts.push(0); }
    for id in folders.len..ents.len {
        let e .= ents[id];
        if e.state != LIVE || e.kind == DIR { continue; }
        let f = root_of(id as! u32);
        files[f] += 1;
        if find(name_of(id as! u32), ".sync-conflict-") >= 0 {
            conflicts[f] += 1;
            copies.push(id as! u32);
        }
    }
    for &n in needs {
        if n.st == DONE { continue; }
        waits[root_of(n.id)] += 1;
        if n.st == FAILED { errors[root_of(n.id)] += 1; }
    }
    for &d, f in folders {
        column(out, d.name, 18);
        column(out, if d.stopped { " stopped" } else { " ok" }, 11);
        out.append(" files=");
        column(out, str(files[f]), 7);
        out.append(" need=");
        column(out, str(waits[f]), 5);
        format(out, " errors=", errors[f]);
        if conflicts[f] > 0 { format(out, "  conflicts=", conflicts[f], " ⚠ RESOLVE"); }
        out.push('\n');
        if d.stopped { format(out, "    ", d.err, "\n"); }
        for id in copies { if root_of(id) == f { format(out, "    ", path_of(id), "\n"); } }
        for &n in needs {
            if n.st != FAILED || root_of(n.id) != f { continue; }
            format(out, "    ", path_of(n.id), ": ");
            put_error(out, n.err);
            out.push('\n');
        }
    }
}

fn control(fd: i32) {
    var buf: u8[1024] = [0; 1024];
    var len = 0;
    while len < buf.len && !contains(buf[..len], '\n') {
        let n = ms_read(fd, buf[len..]);
        if n <= 0 { break; }
        len += n;
    }
    let cmd, arg, _ = split_once(trim(buf[..len]), ' ');
    var out: u8[>..] = [];
    if cmd == "status" {
        put_status(out);
    } else if cmd == "rescan" {
        rescan = true;
        out.append("ok\n");
    } else if cmd == "list" {
        for i in folders.len..ents.len {
            let id = i as! u32;
            if ents[id].state != LIVE || folders[root_of(id)].name != arg { continue; }
            put_path(out, id);
            out.append(if ents[id].kind == DIR { "/\n" } else { "\n" });
        }
    } else {
        out.append("?\n");
    }
    ms_write(fd, out);
    ms_close(fd);
}

// Прореживает архив: первый час — по версии на 30 с, сутки — на час, месяц — на день, старше — ничего.
fn clean_dir(dir: const u8[:], dirs: u8[>..]&) {
    var list: u8[>..] = [];
    list_dir(dir, list);
    let now = now_secs();
    // Список отсортирован, поэтому версии одного файла идут от старых к новым.
    var kept = dictionary<u64, i64> { .. };
    for name in split(list, '\n') {
        if name.len == 0 { continue; }
        let full = str(dir, "/", name);
        if is_dir(full) {
            format(dirs, full, "\n");
            continue;
        }
        let i = rfind(name, "~");
        if i < 0 || name.len < i + 16 { continue; }
        let at = ms_parse_stamp(name[i + 1..i + 16]);
        if at < 0 { continue; }
        let key = xxh64(name[i + 16..], xxh64(name[..i], 0));
        let age = now - at;
        let step = if age < 3600 { 30 } else if age < 86400 { 3600 } else { 86400 };
        let last = kept.get(key);
        let close = if last { at - last < step } else { false };
        if age > 30 * 86400 || close { delete_file(full); } else { kept.insert(key, at); }
    }
}

fn clean_versions() {
    var dirs: u8[>..] = [];
    var ends: i64[>..] = [];
    format(dirs, cfg.versions, "\n");
    var at = 0;
    while at < dirs.len {
        let end = at + position(dirs[at..], '\n');
        ends.push(at);
        clean_dir(str(dirs[at..end]), dirs);
        at = end + 1;
    }
    // Глубокие каталоги найдены позже, пустые убираются с них.
    while ends.len > 1 {
        let from = ends.pop();
        delete_dir(dirs[from..from + position(dirs[from..], '\n')]);
    }
}

// Относительный путь — от $HOME.
fn full_path(s: const u8[:]) -> u8[>..] {
    var out: u8[>..] = [];
    let tail = if starts_with(s, "~/") { s[2..] } else { s };
    if !starts_with(tail, "/") {
        home_dir(out);
        out.push('/');
    }
    out.append(tail);
    return out;
}

fn each_setting<F>(text: const u8[:]) {
    for raw in split(text, '\n') {
        let line = trim(raw);
        if line.len == 0 || line[0] == '#' { continue; }
        var n = 0;
        while n < line.len && line[n] != ' ' && line[n] != '\t' { n += 1; }
        F(line[..n], trim(line[n..]));
    }
}

fn load_config(file: const u8[:]) {
    var text: u8[>..] = [];
    if !read_file(file, text) { die(str(file, ": cannot read")); }
    var connect = false;
    each_setting(text) { key, val =>
        var ok = true;
        if key == "name" {
            cfg.name.append(val);
        } else if key == "peer" {
            cfg.peer.append(val);
        } else if key == "listen" || key == "connect" {
            let host, port_text, _ = split_once(val, ':');
            let ip = ms_ip(host);
            let port, good = parse_int(port_text);
            ok = ip >= 0 && good && !cfg.listen && !connect;
            cfg.ip = ip as! u32;
            cfg.port = port as! i32;
            if key == "listen" { cfg.listen = true; } else { connect = true; }
        } else if key == "from" {
            ok = ms_ip(val) >= 0;
            cfg.from = ms_ip(val) as! u32;
        } else if key == "state" {
            cfg.state.append(full_path(val));
        } else if key == "versions" {
            cfg.versions.append(full_path(val));
        } else if key == "folders" {
            var list: u8[>..] = [];
            ok = read_file(full_path(val), list);
            each_setting(list) { name, rel => add_folder(name, full_path(rel)); };
        } else {
            ok = false;
        }
        if !ok { die(str(file, ": ", key, " ", val)); }
    };
    if cfg.name.len == 0 || cfg.peer.len == 0 || cfg.name == cfg.peer || folders.len == 0 {
        die(str(file, ": needs different name and peer, and folders"));
    }
    if cfg.listen == connect || cfg.listen != (cfg.from != 0) { die(str(file, ": needs either listen with from, or connect")); }
    if cfg.state.len == 0 || cfg.versions.len == 0 { die(str(file, ": needs state and versions")); }
}

fn add_folder(name: const u8[:], root: const u8[:]) {
    let n = ms_realpath(root, scratch);
    folders.push(Folder { name: name, root: if n < 0 { root } else { scratch[..n] } });
}

fn make_all(dir: const u8[:]) {
    make_dirs(dir);
    if !make_dir(dir) { die(str(dir, ": cannot create")); }
}

fn ask_daemon(sock: const u8[:], line: const u8[:]) {
    let fd = ms_unix(sock, false);
    if fd < 0 { die("daemon does not respond"); }
    ms_write(fd as! i32, line);
    loop {
        let n = ms_read(fd as! i32, scratch);
        if n <= 0 { break; }
        write_stdout(scratch[..n]);
    }
}

fn on_socket(revents: i16) -> i64 {
    if peer.connected { return if revents & ~POLLOUT != 0 { receive_all() } else { 0 }; }
    let e = ms_sock_error(peer.fd);
    if e == 0 { greet(); }
    return e;
}

fn accept_peer(listener: i32) {
    loop {
        var ip: u32 = 0;
        let fd = ms_accept(listener, ip);
        if fd < 0 { return; }
        if ip != cfg.from {
            ms_close(fd as! i32);
            continue;
        }
        // Старое соединение могло остаться от уснувшего ноутбука.
        disconnect(E_CLOSED, true);
        ms_tune(fd as! i32);
        peer.fd = fd as! i32;
        greet();
    }
}

fn run(ctl: i32) {
    var listener: i32 = -1;
    if cfg.listen {
        let l = ms_listen(cfg.ip, cfg.port);
        if l < 0 { die(str("listen: errno ", -l)); }
        listener = l as! i32;
    }
    reload_rules();
    scan_all();
    trim_memory();
    var now = ms_mono();
    var tick = now + TICK;
    var next_scan = now + RESCAN;
    var cleanup = now;
    var dial = now;
    var next_events = now;
    var pace = EVENTS_FIRST;
    loop {
        now = ms_mono();
        if now >= tick {
            tick = now + TICK;
            if reload_rules() { disconnect(E_CLOSED, false); }
            retry_failed();
        }
        if now >= next_scan || rescan {
            next_scan = now + RESCAN;
            scan_all();
        }
        if now >= cleanup {
            cleanup = now + CLEANUP;
            clean_versions();
        }
        if quick.len > 0 { flush_quick(); }
        if first_event >= 0 && now >= min(last_event + SETTLE, first_event + SETTLE_MAX) {
            flush_dirty();
            retry_failed();
        }
        if peer.fd < 0 && !cfg.listen && now >= dial {
            dial = now + RECONNECT;
            peer.fd = max(ms_connect(cfg.ip, cfg.port), -1) as! i32;
        }
        if greeted {
            pull();
            feed();
        }
        if peer.connected && queued() > 0 {
            let e = send_all();
            if e < 0 { disconnect(e, true); }
        }

        var due = min(min(tick, next_scan), cleanup);
        if first_event >= 0 { due = min(due, min(last_event + SETTLE, first_event + SETTLE_MAX)); }
        if peer.fd < 0 && !cfg.listen { due = min(due, dial); }
        let calm = now >= next_events;
        if !calm { due = min(due, next_events); }
        // Буфер ушёл весь, а слать ещё есть что: сокет об этом не разбудит.
        let more = serve_head < serves.len || peer.cursor < peer.end || changed_head < changed.len;
        if rescan || greeted && queued() == 0 && more { due = now; }
        let want = if !peer.connected { POLLOUT } else if queued() > 0 { POLLIN | POLLOUT } else { POLLIN };
        var fds: PollFd[4] = [
            PollFd { fd: if calm { ino } else { -1 }, events: POLLIN },
            PollFd { fd: ctl, events: POLLIN },
            PollFd { fd: listener, events: POLLIN },
            PollFd { fd: peer.fd, events: want },
        ];
        ms_poll(fds, max(due - ms_mono(), 0));

        if fds[0].revents != 0 {
            read_events();
            let t = ms_mono();
            pace = if t > next_events + EVENTS_EVERY { EVENTS_FIRST } else { min(pace * 2, EVENTS_EVERY) };
            next_events = t + pace;
        }
        if fds[1].revents != 0 {
            let c = ms_accept_unix(ctl);
            if c >= 0 { control(c as! i32); }
        }
        if fds[3].revents != 0 {
            let e = on_socket(fds[3].revents);
            if e < 0 {
                dial = ms_mono() + (if greeted { 1000 } else { RECONNECT });
                disconnect(e, true);
            }
        }
        if fds[2].revents != 0 { accept_peer(listener); }
    }
}

fn main() {
    let argv = args();
    var first = 1;
    var file: u8[>..] = [];
    if argv.len > 2 && argv[1] == "-c" {
        file.append(argv[2]);
        first = 3;
    } else {
        file.append(full_path(".config/mini-sync.conf"));
    }
    if argv.len <= first {
        say("mini-sync [-c FILE] run | status | list FOLDER | rescan");
        exit(2);
    }
    load_config(file);
    let sock = str(cfg.state, "/sock");
    if argv[first] != "run" {
        var line: u8[>..] = [];
        line.join(argv[first..], " ");
        line.push('\n');
        ask_daemon(sock, line);
        return;
    }
    make_all(cfg.state);
    make_all(cfg.versions);
    if ms_lock(str(cfg.state, "/lock")) < 0 { die("already running"); }
    let ctl = ms_unix(sock, true);
    if ctl < 0 { die("cannot create the control socket"); }
    me = if compare(cfg.name, cfg.peer) > 0 { 1 } else { 0 };
    ino = ms_inotify() as! i32;
    var roots: const u8[:][>..] = [];
    for &d in folders {
        add_root();
        roots.push(d.name);
    }
    jpath.append(str(cfg.state, "/journal"));
    open_journal(roots);
    run(ctl as! i32);
}
