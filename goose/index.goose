// Дерево всех папок в плоских массивах и его журнал на диске.
import std;
import os;
import sys;
import bytes;

const ABSENT: u8 = 0; // имя встретилось, но в индексе его нет
const LIVE: u8 = 1;
const DEAD: u8 = 2;   // удалён; хранит версию удаления
const HIDDEN: u8 = 3; // закрыт правилами на этой машине: не отправляется и не принимается

const NIL: u32 = 0xffffffff;

struct Entry {
    // У симлинка size и mtime — длина и место цели в names; у удалённого mtime — время удаления.
    size: u64 = 0,
    mtime: i64 = 0,
    ino: u64 = 0,
    seq: u64 = 0, // 0 — пир уже знает эту версию
    ver: u32[2] = [0, 0],
    parent: u32,
    next: u32 = NIL,
    child: u32 = NIL,
    name: u32,
    wd: i32 = -1,
    need: u32 = 0, // номер в needs плюс один
    mode: u16 = 0,
    name_len: u8,
    kind: u8 = 0,
    state: u8 = ABSENT,
    seen: bool = false,
    dirty: bool = false,
    hot: bool = false, // уже отправлен без паузы, следующая правка ждёт тишины
}

// Запись в том виде, в каком она идёт по сети и в журнал.
struct Rec { folder: u16, state: u8, m: Meta, ver: u32[2], seq: u64, path: const u8[:], target: const u8[:] }

var ents: Entry[>..];
var names: u8[>..];
var table: u32[>..];
var last_seq: u64 = 0;

// Есть ли такое хоть в одном имени: куда быстрее, чем спрашивать каждое.
fn names_have(part: const u8[:]) -> bool { find(names, part) >= 0 }
fn name_of(id: u32) -> const u8[:] {
    let e .= ents[id];
    return names[e.name..e.name + e.name_len];
}

fn target_of(id: u32) -> const u8[:] {
    let e .= ents[id];
    if e.kind != LINK || e.state != LIVE { return names[..0]; }
    return names[e.mtime..e.mtime + e.size as! i64];
}

fn push_entry(parent: u32, name: const u8[:]) {
    let at = names.len as! u32;
    names.append(name);
    ents.push(Entry { parent: parent, name: at, name_len: name.len as! u8, .. });
}

fn add_root() {
    let id = ents.len as! u32;
    push_entry(id, "");
    ents[id].kind = DIR;
    ents[id].state = LIVE;
}

fn slot(parent: u32, name: const u8[:]) -> i64 {
    let mask = table.len - 1;
    var i = (xxh64(name, parent) as! i64) & mask;
    loop {
        let id = table[i];
        if id == NIL { return i; }
        if ents[id].parent == parent && name_of(id) == name { return i; }
        i = (i + 1) & mask;
    }
}

// NIL, если такого имени ещё не встречалось.
fn find_child(parent: u32, name: const u8[:]) -> u32 {
    if table.len == 0 { return NIL; }
    return table[slot(parent, name)];
}

fn intern(parent: u32, name: const u8[:]) -> u32 {
    if ents.len * 2 >= table.len {
        let n = max(table.len * 2, 1024);
        table.clear();
        table.resize(n, NIL);
        for &e, i in ents {
            let id = i as! u32;
            if e.parent != id { table[slot(e.parent, name_of(id))] = id; }
        }
    }
    let s = slot(parent, name);
    if table[s] != NIL { return table[s]; }
    let id = ents.len as! u32;
    table[s] = id;
    push_entry(parent, name);
    ents[id].next = ents[parent].child;
    ents[parent].child = id;
    return id;
}

fn intern_path(root: u32, path: const u8[:]) -> u32 {
    var id = root;
    each_split(path, '/') { id = intern(id, it); };
    return id;
}

fn root_of(start: u32) -> u32 {
    var id = start;
    while ents[id].parent != id { id = ents[id].parent; }
    return id;
}

// Путь от корня папки.
recursive fn put_path(out: u8[>..]&, id: u32) {
    let p = ents[id].parent;
    if p == id { return; }
    put_path(out, p);
    if ents[p].parent != p { out.push('/'); }
    out.append(name_of(id));
}
fn path_of(id: u32) -> u8[>..] {
    var out: u8[>..] = [];
    put_path(out, id);
    return out;
}

fn set_entry(id: u32, state: u8, m: Meta, target: const u8[:]) {
    let e .= ents[id];
    e.state = state;
    e.kind = m.kind;
    e.mode = m.mode;
    e.size = m.size;
    e.mtime = m.mtime;
    e.ino = m.ino;
    if m.kind == LINK && state == LIVE {
        e.size = target.len as! u64;
        e.mtime = names.len;
        names.append(target);
    }
}

// То же, что вернёт ms_stat, если файл на диске не трогали.
fn meta_of(id: u32) -> Meta {
    let e .= ents[id];
    let link = e.kind == LINK && e.state != DEAD;
    return Meta { size: if link { 0 } else { e.size }, mtime: if link { 0 } else { e.mtime },
                  ino: if e.kind == FILE { e.ino } else { 0 }, mode: e.mode & ~(SWAPPED | TOUCHED), kind: e.kind };
}

fn encode(out: u8[>..]&, id: u32) {
    let e .= ents[id];
    let m = meta_of(id);
    put16(out, root_of(id) as! u16);
    out.push(e.state);
    out.push(e.kind);
    put16(out, e.mode & ~TOUCHED);
    put64(out, m.size);
    put64(out, m.mtime as! u64);
    put32(out, e.ver[0]);
    put32(out, e.ver[1]);
    put64(out, e.seq);
    // Длина пути известна только после него.
    let at = out.len;
    put16(out, 0);
    put_path(out, id);
    let n = out.len - at - 2;
    out[at] = n as! u8;
    out[at + 1] = (n >> 8) as! u8;
    put_text(out, target_of(id));
}

fn get_rec(c: Cur&) -> Rec {
    let folder = get16(c);
    let state = get8(c);
    let kind = get8(c);
    let mode = get16(c);
    let size = get64(c);
    let mtime = get64(c) as! i64;
    let v0 = get32(c);
    let v1 = get32(c);
    let seq = get64(c);
    let path = get_text(c);
    let target = get_text(c);
    return Rec { folder: folder, state: state, m: Meta { size: size, mtime: mtime, mode: mode, kind: kind, .. },
                 ver: [v0, v1], seq: seq, path: path, target: target };
}

// ---- Журнал ----
// Без fsync: порядок с переименованиями файлов держит сама ФС, она у них общая.

const MAGIC = "mini-sync journal 1\n";
const TOMBSTONE = 30 * 86400 * SECOND;

var jpath: u8[>..];
var jfd: i32 = -1;
var jbuf: u8[>..];
var jsize = 0;
var jbase = 0; // размер после последнего сжатия
var epoch: u64 = 0;
// Чей индекс и до какого номера уже применён.
var peer_epoch: u64 = 0;
var peer_seq: u64 = 0;
// Хеш папок и правил, при которых он применялся.
var rules_hash: u64 = 0;
// Загрузка системы, при которой журнал пишется.
var boot: u64 = 0;

fn seal<F>(kind: u8) {
    let at = jbuf.len;
    put64(jbuf, 0);
    jbuf.push(kind);
    F();
    let sum = xxh64(jbuf[at + 8..], 0) & 0xffffffff;
    set32(jbuf, at, jbuf.len - at - 8);
    set32(jbuf, at + 4, sum as! i64);
}

fn log_entry(id: u32) { seal('E') { encode(jbuf, id); put64(jbuf, ents[id].ino); }; }
fn log_head() { seal('H') { put64(jbuf, epoch); put64(jbuf, rules_hash); put64(jbuf, boot); }; }
fn log_mark() { seal('S') { put64(jbuf, peer_epoch); put64(jbuf, peer_seq); }; }

fn set_seen(of: u64, seq: u64) {
    if of == peer_epoch && seq == peer_seq { return; }
    peer_epoch = of;
    peer_seq = seq;
    log_mark();
}

// При других папках или правилах индекс пира нужен заново: пропущенное раньше не хранится.
fn set_rules_hash(h: u64) {
    if h == rules_hash { return; }
    rules_hash = h;
    log_head();
    set_seen(0, 0);
}

fn save() {
    if jbuf.len == 0 { return; }
    // Дальше индекс разошёлся бы с диском.
    if ms_write(jfd, jbuf) < 0 { die("cannot write the journal"); }
    jsize += jbuf.len;
    jbuf.clear();
}

// acked — до какого номера наш индекс применил пир: старые удаления, о которых он знает, не нужны.
fn compact(roots: const u8[:][:], acked: u64) {
    let tmp = str(jpath, ".new");
    delete_file(tmp);
    if jfd >= 0 { ms_close(jfd); }
    let fd = ms_append(tmp);
    if fd < 0 { die("cannot create the journal"); }
    jfd = fd as! i32;
    jbuf.clear();
    jsize = 0;
    jbuf.append(MAGIC);
    log_head();
    log_mark();
    for name in roots { seal('F') { jbuf.append(name); }; }
    let old = ms_now() - TOMBSTONE;
    for &e, id in ents {
        let forget = e.state == DEAD && e.mtime < old && e.seq <= acked;
        if id >= roots.len && (e.ver[0] != 0 || e.ver[1] != 0) && !forget { log_entry(id as! u32); }
        if jbuf.len > 1 << 20 { save(); }
    }
    save();
    // Имена всего, что в журнале, должны попасть на диск раньше него: иначе после обрыва пропажа сошла бы за удаление.
    if ms_syncfs(jfd) < 0 || !rename_file(tmp, jpath) { die("cannot write the journal"); }
    jbase = jsize;
}

fn bloated() -> bool { jsize > jbase * 2 + (16 << 20) }

fn open_journal(roots: const u8[:][:]) {
    var data: u8[>..] = [];
    read_file("/proc/sys/kernel/random/boot_id", data);
    boot = xxh64(data, 0);
    data.clear();
    read_file(jpath, data);
    var written: u64 = 0;
    // Номера папок в журнале — от того запуска, который его писал.
    var map: i64[>..] = [];
    var live = 0;
    var c = Cur { b: if starts_with(data, MAGIC) { data[MAGIC.len..] } else { data[..0] } };
    var torn = false;
    while left(c) > 0 {
        let len = get32(c);
        let sum = get32(c);
        let body = get(c, len);
        if c.bad || len == 0 || xxh64(body, 0) & 0xffffffff != sum { torn = true; break; }
        var b = Cur { b: body[1..] };
        match body[0] {
            'H' => { epoch = get64(b); rules_hash = get64(b); written = if left(b) > 0 { get64(b) } else { 0 }; },
            'S' => { peer_epoch = get64(b); peer_seq = get64(b); },
            'F' => { map.push(position(roots, body[1..])); },
            _ => {
                let r = get_rec(b);
                last_seq = max(last_seq, r.seq);
                let root = map[r.folder];
                if root >= 0 {
                    let id = intern_path(root as! u32, r.path);
                    if ents[id].state == ABSENT { live += body.len; }
                    set_entry(id, r.state, r.m, r.target);
                    if left(b) > 0 { ents[id].ino = get64(b); } // журнал прежних версий кончается раньше
                    ents[id].ver = r.ver;
                    ents[id].seq = r.seq;
                }
            },
        }
    }
    jsize = data.len;
    jbase = data.len;
    var same = map.len == roots.len;
    for r, i in map { if r != i { same = false; } }
    // Обрыв питания мог забрать хвост журнала: номера пошли бы заново, а пир такие уже видел.
    if written != boot { epoch = ms_now() as! u64; }
    // Номера папок и обрыв в хвосте чинит перезапись, дописывать поверх нельзя.
    if torn || !same || live * 2 < data.len { compact(roots, 0); return; }
    let fd = ms_append(jpath);
    if fd < 0 { die("cannot open the journal"); }
    jfd = fd as! i32;
    if written != boot { log_head(); }
}
