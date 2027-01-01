// Локальные изменения: события inotify и сверка каталогов с индексом.
import std;
import os;
import sys;
import bytes;
import rules;
import config;
import index;

var me = 0;

const IN_MODIFY: u32 = 0x2;
const IN_ATTRIB: u32 = 0x4;
const IN_CLOSE_WRITE: u32 = 0x8;
const IN_MOVED_FROM: u32 = 0x40;
const IN_MOVED_TO: u32 = 0x80;
const IN_CREATE: u32 = 0x100;
const IN_DELETE: u32 = 0x200;
const IN_MOVE_SELF: u32 = 0x800;
const IN_Q_OVERFLOW: u32 = 0x4000;
const IN_IGNORED: u32 = 0x8000;
const IN_ONLYDIR: u32 = 0x1000000;
const IN_EXCL_UNLINK: u32 = 0x4000000;
const IN_ISDIR: u32 = 0x40000000;

var ino: i32 = -1;
var wds: u32[>..];
var watch_err = 0;
var dirty: u32[>..];
var quick: u32[>..]; // файлы, дописанные до конца: уходят без паузы
var first_event = -1;
var last_event = 0;
var rescan = false;
var starting = true;
// Записи, изменённые после первого прохода; шлются по порядку.
var greeted = false;
var changed: u32[>..];
var changed_head = 0;

struct Sub { id: u32, gate: i64 }
// Общие для всей рекурсии: у каждого уровня свой хвост.
var subs: Sub[>..<];
var path: u8[>..];
var dents: u8[65536] = [0; 65536];
var events: u8[65536] = [0; 65536];
var link_buf: u8[4096] = [0; 4096];

fn is_temp(name: const u8[:]) -> bool {
    starts_with(name, ".mini-sync.")
        || ends_with(name, ".tmp") && (starts_with(name, ".syncthing.") || starts_with(name, "~syncthing~"))
}

fn stop_folder(f: i64, why: const u8[:]) {
    let d .= folders[f];
    d.stopped = true;
    d.err.clear();
    d.err.append(why[..min(why.len, d.err.cap)]);
}
fn stop_folder_with(f: i64, e: i64) {
    var why: u8[>..] = [];
    put_error(why, e);
    stop_folder(f, why);
}

fn announce(id: u32) {
    last_seq += 1;
    ents[id].seq = last_seq;
    if greeted { changed.push(id); }
    log_entry(id);
}

fn bump(id: u32) {
    let e .= ents[id];
    e.ver[me] = max(ms_now_secs() as! u32, e.ver[me] + 1);
    announce(id);
}

fn watch(id: u32, dir: i32) {
    // Через открытый каталог, а не по пути: наблюдение встаёт ровно на тот inode, который читаем.
    let mask = IN_MODIFY | IN_CLOSE_WRITE | IN_ATTRIB | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO
        | IN_MOVE_SELF | IN_EXCL_UNLINK | IN_ONLYDIR;
    let wd = ms_watch(ino, str("/proc/self/fd/", dir), mask);
    if wd < 0 {
        watch_err = wd;
        return;
    }
    while wds.len <= wd { wds.push(NIL); }
    let old = wds[wd];
    if old != NIL && old != id { ents[old].wd = -1; }
    wds[wd] = id;
    ents[id].wd = wd as! i32;
}

// Снимает наблюдение со всего поддерева: уехавший каталог сохраняет старые wd.
recursive fn unwatch(id: u32) {
    let wd = ents[id].wd;
    ents[id].wd = -1;
    if wd >= 0 && wds[wd] == id {
        wds[wd] = NIL;
        ms_unwatch(ino, wd);
    }
    var c = ents[id].child;
    while c != NIL {
        if ents[c].kind == DIR { unwatch(c); }
        c = ents[c].next;
    }
}

recursive fn bury(id: u32) {
    let e .= ents[id];
    if e.state == LIVE {
        e.state = DEAD;
        e.size = 0;
        e.mtime = ms_now();
        bump(id);
    }
    if e.wd >= 0 { unwatch(id); }
    bury_children(id);
}
recursive fn bury_children(id: u32) {
    var c = ents[id].child;
    while c != NIL {
        bury(c);
        c = ents[c].next;
    }
}

recursive fn hide(id: u32) {
    let e .= ents[id];
    if e.state == LIVE {
        e.state = HIDDEN;
        log_entry(id);
    }
    unwatch(id);
    var c = e.child;
    while c != NIL {
        hide(c);
        c = ents[c].next;
    }
}

fn revive(start: u32) {
    var id = start;
    while ents[id].state == DEAD {
        set_entry(id, LIVE, Meta { mode: ents[id].mode, kind: DIR, .. }, "");
        bump(id);
        id = ents[id].parent;
    }
}

fn observe(id: u32, m: Meta, dir: i32, name: const u8[:]) {
    let e .= ents[id];
    if m.kind == DIR && e.kind == DIR && e.state == DEAD {
        // Удалённый пиром каталог остаётся на диске из-за игнорируемого внутри; оживит его только новое содержимое.
        e.mode = m.mode;
        return;
    }
    let n = if m.kind == LINK { max(ms_readlink(dir, name, link_buf), 0) } else { 0 };
    var swapped = false;
    if e.state == LIVE {
        var was = meta_of(id);
        let new = was.ino == 0 && m.ino != 0;
        if new { was.ino = m.ino; }
        // Время ядро меняет раньше данных: прочитанное между ними — ещё старое.
        if e.mode & TOUCHED == 0 && was == m && target_of(id) == link_buf[..n] {
            if new {
                e.ino = m.ino;
                log_entry(id);
            }
            return;
        }
        // Время вернули назад: под ним у пира ещё прежнее содержимое.
        let back = m.mtime < was.mtime;
        let same = was.size == m.size && was.mtime == m.mtime;
        swapped = m.kind == FILE && (back || same && (was.ino != m.ino || e.mode & (SWAPPED | TOUCHED) != 0));
        if e.kind == DIR && m.kind != DIR {
            bury_children(id);
            unwatch(id);
        }
    }
    set_entry(id, LIVE, m, link_buf[..n]);
    if swapped { e.mode |= SWAPPED; }
    bump(id);
}

fn enter_path(base: i64, name: const u8[:]) {
    path.resize(base);
    if base > 0 { path.push('/'); }
    path.append(name);
}

fn has_live_child(id: u32) -> bool {
    var c = ents[id].child;
    while c != NIL {
        if ents[c].state == LIVE { return true; }
        c = ents[c].next;
    }
    return false;
}

// Разбирает одно имя каталога; его путь — в path, подкаталоги складывает в subs.
fn scan_name(f: i64, id: u32, dir: i32, name: const u8[:], is_dir: bool, up: i64) {
    let g = step(folders[f].rules, up, path, is_dir);
    if g == SHUT {
        let known = find_child(id, name);
        if known != NIL { hide(known); }
        return;
    }
    var m = Meta { .. };
    if ms_stat(dir, name, m) < 0 || m.kind == OTHER { return; }
    let c = intern(id, name);
    ents[c].seen = true;
    observe(c, m, dir, name);
    if m.kind == DIR { subs.push(Sub { c, g }); }
}

// Сверяет каталог, путь которого лежит в path; вниз идёт при full и туда, где ещё нет наблюдения.
recursive fn scan_dir(f: i64, id: u32, dir: i32, up: i64, full: bool) -> i64 {
    // Наблюдение раньше чтения, иначе созданное между ними потеряется.
    watch(id, dir);
    let mark = subs.len;
    let base = path.len;
    var empty = true;
    loop {
        let n = ms_getdents(dir, dents);
        if n < 0 {
            subs.resize(mark);
            return n;
        }
        if n == 0 { break; }
        var at = 0;
        while at < n {
            let rec = dents[at..];
            let size = rec[16] + (rec[17] as i64) * 256;
            let name = rec[19..19 + position(rec[19..size], 0)];
            at += size;
            if name == "." || name == ".." { continue; }
            empty = false;
            if is_temp(name) {
                if starting && starts_with(name, ".mini-sync.") { ms_unlink(dir, name); }
                continue;
            }
            enter_path(base, name);
            scan_name(f, id, dir, name, rec[18] == 4, up);
        }
    }
    var c = ents[id].child;
    while c != NIL {
        let e .= ents[c];
        if e.seen { e.seen = false; } else { bury(c); }
        c = e.next;
    }
    for i in mark..subs.len {
        let s = subs[i];
        if !full && ents[s.id].wd >= 0 { continue; }
        let sub = ms_open_sub(dir, name_of(s.id));
        if sub < 0 { continue; }
        enter_path(base, name_of(s.id));
        let e = scan_dir(f, s.id, sub as! i32, s.gate, full);
        ms_close(sub as! i32);
        // Удалён посреди обхода: об этом скажет событие от родителя.
        if e < 0 && e != ENOENT { stop_folder_with(f, e); }
    }
    // Порциями, пока они в кэше: иначе журнал всей папки копился бы в памяти.
    if jbuf.len > 64 << 10 { save(); }
    subs.resize(mark);
    path.resize(base);
    if ents[id].state == DEAD && (empty || has_live_child(id)) { revive(id); }
    return 0;
}

fn open_id(id: u32) -> i64 { ms_open_dir(folders[root_of(id)].root, path_of(id)) }

var dir_id: u32 = NIL;
var dir_fd: i32 = -1;

fn drop_dir() {
    if dir_fd >= 0 { ms_close(dir_fd); }
    dir_id = NIL;
    dir_fd = -1;
}

// Каталог, в котором лежит id; подряд идущие соседи открывают его один раз. Живёт до следующего вызова.
recursive fn parent_dir(id: u32, create: bool) -> i64 {
    let p = ents[id].parent;
    if dir_id == p { return dir_fd; }
    var fd = open_id(p);
    if fd == ENOENT && create && ents[p].parent != p {
        let above = parent_dir(p, true);
        if above < 0 { return above; }
        let r = ms_mkdir(above as! i32, name_of(p));
        if r < 0 && r != EEXIST { return r; }
        fd = open_id(p);
    }
    if fd < 0 { return fd; }
    drop_dir();
    dir_id = p;
    dir_fd = fd as! i32;
    return fd;
}

fn has_files(root: i64) -> bool {
    for id in folders.len..ents.len {
        if ents[id].state == LIVE && root_of(id as! u32) == root { return true; }
    }
    return false;
}

// Пустой или пропавший корень, в котором были файлы, скорее не подключён, чем очищен.
fn alive(f: i64) -> bool {
    let root = folders[f].root[..];
    var full = ms_filled(root);
    if full == ENOENT && !has_files(f) {
        for ch, i in root { if ch == '/' && i > 0 { make_dir(root[..i]); } }
        make_dir(root);
        full = ms_filled(root);
    }
    if full == 0 && has_files(f) {
        stop_folder(f, "folder became empty: not telling the peer to delete everything");
    } else if full == ENOENT {
        stop_folder(f, "folder disappeared");
    } else if full < 0 {
        stop_folder_with(f, full);
    } else if ms_dev(root) != ms_dev(versions_dir) {
        // Переименование в архив, syncfs пачки и порядок записи журнала верны в пределах одной ФС.
        stop_folder(f, "not on the same filesystem as old versions");
    } else {
        return true;
    }
    return false;
}

fn scan_all() {
    for &d, f in folders {
        if d.stopped || !alive(f) { continue; }
        let dir = open_id(f as! u32);
        path.clear();
        let e = if dir < 0 { dir } else { scan_dir(f, f as! u32, dir as! i32, OPEN, true) };
        if dir >= 0 { ms_close(dir as! i32); }
        if e < 0 { stop_folder_with(f, e); }
    }
    rescan = false;
    starting = false;
    save();
}

fn mark_dirty(id: u32) {
    last_event = ms_mono();
    if first_event < 0 { first_event = last_event; }
    let e .= ents[id];
    if e.dirty { return; }
    e.dirty = true;
    dirty.push(id);
}

// Там важен порядок: ссылка не должна обогнать объекты, на которые указывает.
fn in_git(id: u32) -> bool {
    var up = id;
    while ents[up].parent != up {
        up = ents[up].parent;
        if ends_with(name_of(up), ".git") { return true; }
    }
    return false;
}

fn hurry(id: u32) {
    if in_git(id) { return; }
    mark_dirty(id);
    let e .= ents[id];
    if e.hot { return; }
    e.hot = true;
    quick.push(id);
}

fn read_events() {
    loop {
        let n = ms_read(ino, events);
        if n <= 0 { return; }
        var c = Cur { b: events[..n] };
        while left(c) > 0 {
            let wd = get32(c);
            let mask = get32(c);
            get32(c);
            let name = get(c, get32(c));
            on_event(wd, mask, name[..max(position(name, 0), 0)]);
        }
    }
}

fn on_event(wd: u32, mask: u32, name: const u8[:]) {
    if mask & IN_Q_OVERFLOW != 0 {
        rescan = true;
        return;
    }
    let id = if wd < wds.len { wds[wd] } else { NIL };
    if id == NIL { return; }
    let e .= ents[id];
    if mask & IN_IGNORED != 0 {
        wds[wd] = NIL;
        e.wd = -1;
        mark_dirty(e.parent);
        return;
    }
    if mask & IN_MOVE_SELF != 0 && e.parent == id {
        unwatch(id);
        mark_dirty(id);
        return;
    }
    if name.len == 0 || is_temp(name) { return; }
    let known = find_child(id, name);
    let is_dir = mask & IN_ISDIR != 0;
    let closed = !is_dir && mask & IN_CLOSE_WRITE != 0;
    if known != NIL {
        if is_dir && mask & IN_MOVED_FROM != 0 { unwatch(known); }
        if !is_dir && ents[known].state == LIVE {
            mark_dirty(known);
            if mask & IN_MODIFY != 0 { ents[known].mode |= TOUCHED; }
            if closed || mask & IN_MOVED_TO != 0 { hurry(known); }
            return;
        }
    } else if mask & (IN_DELETE | IN_MOVED_FROM) != 0 {
        return;
    }
    path.clear();
    put_path(path, id);
    enter_path(path.len, name);
    if gate(folders[root_of(id)].rules, path, is_dir) == SHUT { return; }
    mark_dirty(id);
    // Новое имя ждёт удаления старого: вместе с ним получатель возьмёт содержимое у себя.
    if closed { hurry(intern(id, name)); }
}

fn scan_one(id: u32) -> bool {
    let dir = parent_dir(id, false);
    if dir < 0 { return false; }
    let name = name_of(id);
    var m = Meta { .. };
    let r = ms_stat(dir as! i32, name, m);
    if r < 0 && r != ENOENT || r == 0 && m.kind == DIR { return false; }
    if r < 0 || m.kind == OTHER {
        bury(id);
        return true;
    }
    observe(id, m, dir as! i32, name);
    revive(ents[id].parent);
    return true;
}

fn alive_folders() -> bool[>..] {
    var ok: bool[>..] = [];
    for &d, f in folders { ok.push(!d.stopped && alive(f)); }
    return ok;
}

fn flush_quick() {
    let ok = alive_folders();
    let list: u32[] = copy(quick);
    quick.clear();
    for id in list {
        if ok[root_of(id)] && !scan_one(id) { mark_dirty(ents[id].parent); }
    }
    drop_dir();
    save();
}

fn flush_dirty() {
    first_event = -1;
    let ok = alive_folders();
    let list: u32[] = copy(dirty);
    dirty.clear();
    for id in list {
        let e .= ents[id];
        e.dirty = false;
        e.hot = false;
        let f: i64 = root_of(id);
        if !ok[f] { continue; }
        if e.kind != DIR {
            if !scan_one(id) { mark_dirty(e.parent); }
            continue;
        }
        path.clear();
        put_path(path, id);
        let dir = open_id(id);
        let res = if dir < 0 { dir } else { scan_dir(f, id, dir as! i32, gate(folders[f].rules, path, true), false) };
        if dir >= 0 { ms_close(dir as! i32); }
        if res < 0 && e.parent != id && e.state == LIVE { mark_dirty(e.parent); }
    }
    drop_dir();
    save();
}
