// Соединение с пиром: приветствие, индекс, запросы файлов.
import std;
import sys;
import bytes;
import config;
import index;
import scan;
import pull;

// Очередь на отправку держится короткой, чтобы правка не ждала большой файл.
const OUT_HIGH = 256 << 10;
const CHUNK = 256 << 10;
// Сколько мелкого содержимого уходит вслед за объявлением, не дожидаясь запроса: на далёкой связи он стоит дороже.
const PUSH = 256 << 10;

const HELLO: u8 = 1;
const ENTRIES: u8 = 2;
const SYNCED: u8 = 3;
const REQUEST: u8 = 4;
const DATA: u8 = 5;
const END: u8 = 6;
const CONTENT: u8 = 7;
const PROTOCOL = "mini-sync 2";

struct Peer {
    fd: i32 = -1,
    connected: bool = false,
    incoming: bool = false,
    epoch: u64 = 0,
    // Сколько первых в changed легло туда при соединении и последний seq на тот момент.
    first: i64 = 0,
    since: u64 = 0,
    full: bool = false,
    acked: u64 = 0,
    sent_seq: u64 = 0, // номер последнего SYNCED плюс один
    has_synced: bool = false,
    synced: u64 = 0,
}
struct Serve { token: u32, id: u32, fd: i32 = -1, m: Meta, hashes: i64, count: i64, off: i64 = 0 }

var peer = Peer { .. };
// Номер папки у пира → у нас, -1 — такой нет.
var peer_map: i64[>..];
var inb: u8[>..];
var in_head = 0;
var in_len = 0;
var outb: u8[>..];
var out_head = 0;
var serves: Serve[>..];
var serve_head = 0;
var serve_hashes: u64[>..];
var budget = 0;
var push_left = 0;

fn frame(kind: u8) -> i64 {
    let at = outb.len;
    put32(outb, 0);
    outb.push(kind);
    return at;
}
fn end_frame(at: i64) { set32(outb, at, outb.len - at - 4); }
fn queued() -> i64 { outb.len - out_head }

fn greet() {
    peer.connected = true;
    let at = frame(HELLO);
    put_text(outb, PROTOCOL);
    put_text(outb, cfg.name);
    put64(outb, epoch);
    put64(outb, peer_epoch);
    put64(outb, peer_seq);
    for &d in folders { put_text(outb, d.name); }
    end_frame(at);
}

// keep: принятое ещё годится.
fn disconnect(e: i64, keep: bool) {
    if !keep { drop_partial(); }
    if peer.fd < 0 { return; }
    if greeted {
        var why: u8[>..] = [];
        put_error(why, e);
        say(str("peer disconnected: ", why));
    }
    ms_close(peer.fd);
    for i in serve_head..serves.len { if serves[i].fd >= 0 { ms_close(serves[i].fd); } }
    peer = Peer { .. };
    greeted = false;
    peer_map.clear();
    in_head = 0;
    in_len = 0;
    outb.clear();
    out_head = 0;
    clear_serves();
    changed.clear();
    changed_head = 0;
    reset_needs(keep);
    save();
}

fn clear_serves() {
    serves.clear();
    serve_hashes.clear();
    serve_head = 0;
}

fn receive_all() -> i64 {
    var total = 0;
    var end = 0;
    while total < 4 << 20 && end == 0 {
        // Начало недочитанного двигается редко: копировать его при каждом чтении заметно.
        if in_head > 2 * CHUNK {
            inb[..in_len].move_from(inb[in_head..in_head + in_len]);
            in_head = 0;
        }
        let from = in_head + in_len;
        if inb.len < from + CHUNK { inb.resize(from + CHUNK, 0); }
        let n = ms_recv(peer.fd, inb[from..from + CHUNK]);
        if n == EAGAIN { break; }
        if n > 0 {
            in_len += n;
            total += n;
        } else {
            end = if n == 0 { E_CLOSED } else { n };
        }
        var c = Cur { b: inb[in_head..in_head + in_len] };
        var at = 0;
        while left(c) >= 4 {
            let size = get32(c);
            if size == 0 || size > 256 << 20 { return E_TORN; }
            if size > left(c) { break; }
            var body = Cur { b: get(c, size) };
            let e = message(get8(body), body);
            if e < 0 { return e; }
            at = c.at;
        }
        in_len -= at;
        in_head = if in_len > 0 { in_head + at } else { 0 };
    }
    if in_len == 0 && inb.len > 1 << 20 { inb.clear(); }
    return end;
}

// Папки, удаления и принятое от пира — по номеру; своё — как менялось, иначе ссылка в .git обгонит свои объекты.
fn turn(id: u32) -> u64 {
    let e .= ents[id];
    return if e.seq != 0 && e.state == LIVE && e.kind != DIR { (1 as! u64) << 63 | e.seq } else { id };
}

fn on_hello(c: Cur&) -> i64 {
    if get_text(c) != PROTOCOL || get_text(c) != cfg.peer { return E_WRONG; }
    peer.epoch = get64(c);
    peer.full = get64(c) != epoch;
    let acked = get64(c);
    peer.acked = if peer.full { 0 } else { acked };
    while left(c) > 0 {
        let name = get_text(c);
        var f = -1;
        for &d, i in folders { if d.name == name { f = i; } }
        peer_map.push(f);
    }
    changed.clear();
    changed_head = 0;
    for id in folders.len..ents.len {
        if peer.full || ents[id].seq > peer.acked { changed.push(id as! u32); }
    }
    sort(changed[..]) { a, b => turn(a) < turn(b) };
    peer.first = changed.len;
    peer.since = last_seq;
    peer.sent_seq = 0;
    push_left = PUSH;
    greeted = true;
    say("peer connected");
    if bloated() { compact_all(peer.acked); }
    return if c.bad { E_TORN } else { 0 };
}

fn compact_all(acked: u64) {
    var roots: const u8[:][>..] = [];
    for &d in folders { roots.push(d.name); }
    compact(roots, acked);
}

fn folder_here(theirs: u16) -> i64 { if theirs < peer_map.len { peer_map[theirs] } else { -1 } }

fn on_request(c: Cur&) {
    let token = get32(c);
    let f = folder_here(get16(c));
    let v0 = get32(c);
    let v1 = get32(c);
    let p = get_text(c);
    var s = Serve { token: token, id: NIL, m: Meta { .. }, hashes: serve_hashes.len, count: left(c) / 8 };
    for i in s.count { serve_hashes.push(get64(c)); }
    if f >= 0 && fits(p) {
        let id = intern_path(f as! u32, p);
        let e .= ents[id];
        if e.ver[0] == v0 && e.ver[1] == v1 && e.kind == FILE {
            s.id = id;
            s.m = meta_of(id);
        }
    }
    serves.push(s);
}

fn message(kind: u8, c: Cur&) -> i64 {
    if (kind == HELLO) == greeted { return E_WRONG; }
    match kind {
        HELLO => { return on_hello(c); },
        ENTRIES => {
            while left(c) > 0 {
                let r = get_rec(c);
                if c.bad { return E_TORN; }
                let f = folder_here(r.folder);
                if f >= 0 { receive(r, f as! u32); }
            }
            peer.has_synced = false;
            save();
        },
        SYNCED => {
            peer.synced = get64(c);
            peer.has_synced = true;
        },
        REQUEST => { on_request(c); },
        CONTENT => {
            let f = folder_here(get16(c));
            let v0 = get32(c);
            let v1 = get32(c);
            let p = get_text(c);
            if !c.bad && f >= 0 && fits(p) { on_content(intern_path(f as! u32, p), v0, v1, get(c, left(c))); }
        },
        DATA, END => {
            let n: i64 = get32(c);
            if !contains(asked, n) { return E_TORN; }
            var r = 0;
            if kind == DATA {
                let off = get64(c) as! i64;
                r = on_data(n, off, get(c, left(c)));
            } else {
                r = on_end(n, get8(c) == 1);
            }
            if r < 0 {
                fail(n, r);
                if kind == DATA { needs[n].st = BROKEN; }
                drop_temp();
            }
        },
        _ => { return E_TORN; },
    }
    return if c.bad { E_TORN } else { 0 };
}

fn feed_entry(id: i64) -> bool {
    let e .= ents[id];
    if e.state != LIVE && e.state != DEAD || !peer.full && e.seq <= peer.acked { return false; }
    encode(outb, id as! u32);
    return true;
}

// Содержимое без запроса; не вышло — его запросят.
fn push(id: u32) {
    let fd = open_same(id);
    if fd < 0 { return; }
    defer ms_close(fd as! i32);
    let e .= ents[id];
    let at = frame(CONTENT);
    put16(outb, root_of(id) as! u16);
    put32(outb, e.ver[0]);
    put32(outb, e.ver[1]);
    put_text(outb, path_of(id));
    let body = outb.len;
    let size = e.size as! i64;
    outb.resize(body + size, 0);
    var m = Meta { .. };
    let same = ms_pread(fd as! i32, outb[body..], 0) == size && ms_fstat(fd as! i32, m) == 0 && m == meta_of(id);
    if same { end_frame(at); } else { outb.resize(at); }
}

// Наполняет исходящий буфер: сначала индекс, затем файлы по запросам.
fn feed() {
    while queued() < OUT_HIGH && changed_head < changed.len {
        var pushed: u32[>..] = [];
        let at = frame(ENTRIES);
        while outb.len - at < 64 << 10 && changed_head < changed.len {
            let id = changed[changed_head];
            let first = changed_head < peer.first;
            changed_head += 1;
            // Изменённая уже после соединения стоит в очереди ещё раз, дальше.
            if first && ents[id].seq > peer.since { continue; }
            if !feed_entry(id) || first && peer.full { continue; }
            let e .= ents[id];
            // Больше BATCH файлов получатель без запроса не примет.
            let cost = e.size as! i64 + PUSH / BATCH;
            if e.state != LIVE || e.kind != FILE || e.size > BLOCK || cost > push_left { continue; }
            push_left -= cost;
            pushed.push(id);
        }
        end_frame(at);
        for id in pushed { push(id); }
    }
    if changed_head == changed.len {
        changed.clear();
        changed_head = 0;
        peer.first = 0;
        if peer.sent_seq != last_seq + 1 {
            peer.sent_seq = last_seq + 1;
            let at = frame(SYNCED);
            put64(outb, last_seq);
            end_frame(at);
            push_left = PUSH;
        }
    }
    // Совпавшие блоки ничего не добавляют в буфер, поэтому прочитанное ограничено отдельно.
    budget = 32 << 20;
    while serve_head < serves.len && queued() < OUT_HIGH && budget > 0 {
        let s .= serves[serve_head];
        let r = serve(s);
        if r == 0 { break; }
        if s.fd >= 0 { ms_close(s.fd); }
        s.fd = -1;
        let at = frame(END);
        put32(outb, s.token);
        outb.push(if r > 0 { 1 } else { 0 });
        end_frame(at);
        serve_head += 1;
    }
    if serve_head == serves.len && serve_head > 0 { clear_serves(); }
    drop_dir();
}

// Шлёт очередные блоки файла: 1 — кончился, 0 — буфер полон, меньше нуля — ошибка.
fn serve(s: Serve&) -> i64 {
    if s.id == NIL { return E_CHANGED; }
    if s.fd < 0 {
        let fd = open_same(s.id);
        if fd < 0 { return fd; }
        s.fd = fd as! i32;
    }
    let size = s.m.size as! i64;
    while s.off < size {
        if queued() >= OUT_HIGH || budget <= 0 { return 0; }
        let n = min(size - s.off, BLOCK);
        budget -= n;
        let at = frame(DATA);
        put32(outb, s.token);
        put64(outb, s.off as! u64);
        let body = outb.len;
        outb.resize(body + n, 0);
        let got = ms_pread(s.fd, outb[body..], s.off);
        let i = s.off / BLOCK;
        let same = got == n && i < s.count && serve_hashes[s.hashes + i] == xxh64(outb[body..], 0);
        if same || got != n { outb.resize(at); } else { end_frame(at); }
        if got != n { break; }
        s.off += n;
    }
    var m = Meta { .. };
    // Недочитанное из-за ошибки диска целым не назвать.
    if s.off < size || ms_fstat(s.fd, m) < 0 || m != s.m {
        mark_dirty(s.id);
        return E_CHANGED;
    }
    return 1;
}

fn send_all() -> i64 {
    while out_head < outb.len {
        let n = ms_send(peer.fd, outb[out_head..]);
        if n == EAGAIN { break; }
        if n < 0 { return n; }
        out_head += n;
    }
    if out_head == outb.len {
        outb.clear();
        out_head = 0;
    } else if out_head > OUT_HIGH {
        let rest = outb.len - out_head;
        outb[..rest].move_from(outb[out_head..]);
        outb.resize(rest);
        out_head = 0;
    }
    return 0;
}
