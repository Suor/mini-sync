// mini-sync: один поток, poll на события ФС, пира и управляющий сокет.
import std;
import os;
import dictionary;
import sys;
import bytes;
import rules;
import config;
import check;
import index;
import scan;
import pull;
import net;

const SETTLE = 1000;
const SETTLE_MAX = 10000;
// Очередь inotify читается не чаще: ядро склеивает повторы, пока её не читают. После затишья шаг растёт от нуля.
const EVENTS_EVERY = 250;
const RECONNECT = 15000;
const TICK = 60000;
const RESCAN = 3600000;
const CLEANUP = 86400000;

var file: u8[>..];
var config_err: u8[>..];

const POLLIN: i16 = 1;
const POLLOUT: i16 = 4;

fn column(out: u8[>..]&, s: const u8[:], width: i64) {
    out.append(s);
    for i in s.len..width { out.push(' '); }
}

fn put_status(out: u8[>..]&) {
    var watches = 0;
    for w in wds { if w != NIL { watches += 1; } }
    let quiet = peer.has_synced && changed.len == 0 && outb.len == 0;
    format(out, "peer=", if !greeted { "offline" } else if quiet { "online" } else { "syncing" },
           " watches=", watches, " pending=", dirty.len, "\n");
    if config_err.len > 0 { format(out, "    previous config stays in force: ", config_err, "\n"); }
    if watch_err < 0 { format(out, "    inotify: errno ", -watch_err, "\n"); }
    var files: i64[>..] = [];
    var waits: i64[>..] = [];
    var errors: i64[>..] = [];
    var conflicts: i64[>..] = [];
    var copies: u32[>..] = [];
    for &d in folders { files.push(0); waits.push(0); errors.push(0); conflicts.push(0); }
    let any = names_have(".sync-conflict-");
    // Соседи обычно из одного каталога.
    var up = NIL;
    var f = 0;
    for id in folders.len..ents.len {
        let e .= ents[id];
        if e.state != LIVE || e.kind == DIR { continue; }
        if e.parent != up {
            up = e.parent;
            f = root_of(id as! u32);
        }
        files[f] += 1;
        if any && find(name_of(id as! u32), ".sync-conflict-") >= 0 {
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
        column(out, show(d.name), 32);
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
    let now = ms_now_secs();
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
    format(dirs, versions_dir, "\n");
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

// Начинает заново с новой настройкой; негодная не меняет ничего.
fn reload() {
    var new = Config { .. };
    var list: Folder[>..] = [];
    var err: u8[>..] = [];
    let mark = pats.len;
    draft_config(file, cfg.name, new, list, err);
    if err.len == 0 && new.hash != cfg.hash {
        disconnect(E_CONFIG, true);
        save();
        ms_restart();
        die("restart failed");
    }
    pats.resize(mark);
    if err.len > 0 && err != config_err { say(str("previous config stays in force: ", err)); }
    config_err.clear();
    config_err.append(err);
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
        // Встречные вызовы: обе стороны должны оставить один и тот же, звонок старшего по имени.
        let crossed = me == 1 && peer.connected && !greeted && !peer.incoming;
        if ip != cfg.peer_ip || crossed {
            ms_close(fd as! i32);
            continue;
        }
        // Старое соединение могло остаться от уснувшего ноутбука.
        disconnect(E_CLOSED, true);
        ms_tune(fd as! i32);
        peer.fd = fd as! i32;
        peer.incoming = true;
        greet();
    }
}

// Следит за каталогом файла настройки; отдельно, потому что он может быть и синхронизируемым.
fn watch_config() -> i32 {
    let fd = ms_inotify() as! i32;
    let path = real(file);
    let slash = rfind(path, "/");
    ms_watch(fd, if slash < 0 { "." } else { path[..slash + 1] }, IN_CLOSE_WRITE | IN_MOVED_TO);
    return fd;
}

// Возвращает системе память, занятую под работу, которой сейчас нет.
fn rest() {
    if in_len == 0 { inb.clear(); }
    trim_memory();
}

fn run(ctl: i32) {
    var listener: i32 = -1;
    let config_ino = watch_config();
    var sum: u64 = 0;
    for &d in folders { sum = sum_rules(d.rules, xxh64(d.name, sum)); }
    set_rules_hash(sum);
    scan_all();
    trim_memory();
    var now = ms_mono();
    var tick = now + TICK;
    var next_scan = now + RESCAN;
    var cleanup = now;
    var dial = now;
    var next_events = now;
    var pace = 0;
    var next_bind = now;
    var config_due = now;
    // Разные сроки, чтобы встречные вызовы не сталкивались раз за разом.
    let first_redial = if me == 1 { 1000 } else { 2000 };
    var redial = first_redial;
    let waker = ms_waker() as! i32;
    loop {
        now = ms_mono();
        // Адрес может появиться позже программы: сеть при включении поднимается не сразу.
        if listener < 0 && now >= next_bind {
            next_bind = now + RECONNECT;
            listener = max(ms_listen(cfg.ip, cfg.port), -1) as! i32;
        }
        if now >= tick {
            tick = now + TICK;
            for &d in folders {
                if d.stopped { rescan = true; }
                d.stopped = false;
            }
            retry_failed();
            rest();
        }
        if now >= next_scan || rescan {
            next_scan = now + RESCAN;
            scan_all();
        }
        if now >= cleanup {
            cleanup = now + CLEANUP;
            clean_versions();
        }
        if config_due >= 0 && now >= config_due {
            config_due = -1;
            reload();
        }
        if quick.len > 0 { flush_quick(); }
        if first_event >= 0 && now >= min(last_event + SETTLE, first_event + SETTLE_MAX) {
            flush_dirty();
            retry_failed();
        }
        if peer.fd < 0 && now >= dial {
            dial = now + RECONNECT;
            peer.fd = max(ms_connect(cfg.peer_ip, cfg.peer_port), -1) as! i32;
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
        if peer.fd < 0 { due = min(due, dial); }
        if ready.len > 0 && peer.has_synced { due = min(due, ready_at + COMMIT_EVERY); }
        if listener < 0 { due = min(due, next_bind); }
        if config_due >= 0 { due = min(due, config_due); }
        let calm = now >= next_events;
        if !calm { due = min(due, next_events); }
        // Буфер ушёл весь, а слать ещё есть что: сокет об этом не разбудит.
        let more = serve_head < serves.len || changed_head < changed.len;
        if rescan || greeted && queued() == 0 && more { due = now; }
        let want = if !peer.connected { POLLOUT } else if queued() > 0 { POLLIN | POLLOUT } else { POLLIN };
        var fds: PollFd[6] = [
            PollFd { fd: if calm { ino } else { -1 }, events: POLLIN },
            PollFd { fd: ctl, events: POLLIN },
            PollFd { fd: listener, events: POLLIN },
            PollFd { fd: peer.fd, events: want },
            PollFd { fd: config_ino, events: POLLIN },
            PollFd { fd: waker, events: POLLIN },
        ];
        ms_poll(fds, max(due - ms_mono(), 0));

        if fds[5].revents != 0 {
            ms_read(waker, scratch);
            // Во сне часы соединения стоят: сам ноутбук ещё долго считал бы его живым.
            disconnect(E_WOKE, true);
            dial = ms_mono();
            redial = first_redial;
            continue;
        }
        if fds[0].revents != 0 {
            read_events();
            let t = ms_mono();
            pace = if t > next_events + EVENTS_EVERY { 0 } else { min(pace * 2 + 1, EVENTS_EVERY) };
            next_events = t + pace;
        }
        if fds[4].revents != 0 {
            while ms_read(config_ino, scratch) > 0 {}
            config_due = ms_mono() + SETTLE;
        }
        if fds[1].revents != 0 {
            let c = ms_accept_unix(ctl);
            if c >= 0 { control(c as! i32); }
        }
        if fds[3].revents != 0 {
            let e = on_socket(fds[3].revents);
            if e < 0 {
                if greeted || peer.incoming { redial = first_redial; }
                dial = ms_mono() + redial;
                redial = min(redial * 2, RECONNECT);
                disconnect(e, true);
            }
        }
        if fds[2].revents != 0 { accept_peer(listener); }
    }
}

fn main() {
    let argv = args();
    init_dirs();
    format(file, home, "/.config/mini-sync/config");
    var host: u8[>..] = [];
    read_file("/proc/sys/kernel/hostname", host);
    let short, _, _ = split_once(trim(host), '.');
    var name: u8[>..] = [];
    name.append(short);
    var first = 1;
    while argv.len > first + 2 && (argv[first] == "-c" || argv[first] == "-n") {
        let value = argv[first + 1];
        if argv[first] == "-c" {
            file.clear();
            file.append(value);
        } else {
            name.clear();
            name.append(value);
        }
        first += 2;
    }
    let count = argv.len - first;
    let cmd = if count > 0 { argv[first] } else { "" };
    let sock = str(state_dir, "/sock");
    var err: u8[>..] = [];
    if count == 1 && cmd == "check" {
        var old: Folder[>..] = [];
        var new: Folder[>..] = [];
        var unused = Config { .. };
        current_config(name, unused, old, err);
        if err.len == 0 { draft_config(file, name, unused, new, err); }
        if err.len > 0 { die(err); }
        check(old, new);
        return;
    }
    if count == 1 && (cmd == "status" || cmd == "rescan") {
        ask_daemon(sock, str(cmd, "\n"));
        return;
    }
    if count == 2 && cmd == "list" {
        // Оболочка раскрывает `~/` сама.
        let folder = trim_slashes(argv[first + 1]);
        let inner = below(home, folder);
        ask_daemon(sock, str("list ", if folder == home || inner.len > 0 { inner } else { folder }, "\n"));
        return;
    }
    if count != 1 || cmd != "run" {
        say("mini-sync [-c FILE] [-n HOSTNAME] run | check | status | list FOLDER | rescan");
        exit(2);
    }
    make_all(state_dir);
    make_all(versions_dir);
    if ms_lock(str(state_dir, "/lock")) < 0 { die("already running"); }
    // О негодном файле скажет `status`: из-за опечатки синхронизация не встаёт.
    load_config(file, name, cfg, folders, err);
    if err.len > 0 {
        folders.clear();
        var old_err: u8[>..] = [];
        if !current_config(name, cfg, folders, old_err) || old_err.len > 0 { die(err); }
    }
    let ctl = ms_unix(sock, true);
    if ctl < 0 { die("cannot create the control socket"); }
    me = if compare(cfg.name, cfg.peer) > 0 { 1 } else { 0 };
    ino = ms_inotify() as! i32;
    var roots: const u8[:][>..] = [];
    for &d in folders {
        add_root();
        roots.push(d.name);
    }
    jpath.append(str(state_dir, "/journal"));
    open_journal(roots);
    run(ctl as! i32);
}
