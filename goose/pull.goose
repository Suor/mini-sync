// Приём: что взять у пира и как поставить на место, не потеряв здешнее.
import std;
import os;
import dictionary;
import sys;
import bytes;
import rules;
import config;
import index;
import scan;

const BLOCK = 128 << 10;
// Файлов в одной пачке записи; каждый держит дескриптор, а их обычно не больше 1024.
const BATCH = 512;
// Сколько просить вперёд: .git и очередь остального. Второе меньше: свежая правка ждёт всё, что уже в пути.
const AHEAD = 64 << 20;
const AHEAD_LATE = 8 << 20;
// Дольше принятое не лежит под временным именем, даже если пачка не набралась.
const COMMIT_EVERY = 250;
// С какого размера пачки один syncfs выгоднее отдельных fsync: на btrfs они не складываются.
const SYNCFS_FROM = 32;
// Одновременные fsync складываются, и syncfs обгоняет их позже.
const TOGETHER_MOST = 128;

const IDLE: u8 = 0;
const ASKED: u8 = 1;
const READY: u8 = 2;
const FAILED: u8 = 3;
const DONE: u8 = 4;
// Запись сорвалась, но ответ ещё идёт: повторный запрос смешался бы с его хвостом.
const BROKEN: u8 = 5;

struct Need {
    id: u32,
    dead: bool,
    git: bool,
    m: Meta,
    ver: u32[2],
    target: u32, // место и длина в targets
    target_len: u32,
    st: u8 = IDLE,
    err: i64 = 0,
    src: u32 = NIL, // откуда взять совпавшие блоки: старая копия или файл, который пир переименовал
    src_m: Meta = Meta { .. }, // с которой сняты хеши: только такая копия совпадёт с ответом
    resume: bool = false, // блоки берутся из partial
}
struct Temp { need: i64, fd: i32 }
// Файл, недокачанный до обрыва.
struct Partial { id: u32 = NIL, fd: i32 = -1, name: u8[>..] = [] }
struct Gone { size: u64, mtime: i64 }
fn hash(g: Gone) -> u64 { hash_combine(hash(g.size), hash(g.mtime)) }

const SKIP: u8 = 0;
const ADOPT: u8 = 1;
const TAKE: u8 = 2;
const CONFLICT: u8 = 3;

var needs: Need[>..];
var targets: u8[>..];
var open_needs = 0;
var next_need = 0; // каталоги, ссылки и .git идут по порядку, отсюда
var late: i64[>..]; // остальные файлы — после них и с конца: там самое свежее
var dels: i64[>..];
var git_dels: i64[>..];
var gone = dictionary<Gone, u32> { .. };
var asked: i64[>..]; // запрошенное, на что ответ ещё не кончился
var asked_bytes = 0;
var temp = Temp { need: -1, fd: -1 };
var ready: Temp[>..];
var ready_bytes = 0;
var ready_at = 0; // с какого времени ready ждёт
var pushed_in = false; // пришло без запроса, большой файл впереди него не задержит
var partial = Partial { .. };
var scratch: u8[BLOCK] = [0; BLOCK];

fn target(n: Need&) -> const u8[:] { targets[n.target..n.target + n.target_len] }

fn can_wait(n: Need&) -> bool { n.m.kind == FILE && !n.dead && !n.git }

// Обе стороны обязаны выбрать одного победителя.
fn newer(a: Meta, av: u32[2], b: Meta, bv: u32[2]) -> bool {
    if (a.kind == DIR) != (b.kind == DIR) { return a.kind == DIR; }
    if a.mtime != b.mtime { return a.mtime > b.mtime; }
    if a.size != b.size { return a.size > b.size; }
    if av[0] != bv[0] { return av[0] > bv[0]; }
    return av[1] > bv[1];
}

fn plan(id: u32, dead: bool, m: Meta, r: u32[2], target: const u8[:]) -> u8 {
    let e .= ents[id];
    let l = e.ver;
    if e.state == HIDDEN || r[0] <= l[0] && r[1] <= l[1] { return SKIP; }
    if e.state == ABSENT { return TAKE; }
    var mine = meta_of(id);
    mine.ino = m.ino;
    if e.state == DEAD && dead { return ADOPT; }
    // Целые секунды во mtime ставят распаковщики: у разных файлов он может совпасть, такие сверит запрос.
    if e.state == LIVE && !dead && mine == m && target_of(id) == target && (m.kind != FILE || m.mtime % SECOND != 0) {
        return ADOPT;
    }
    if l[0] <= r[0] && l[1] <= r[1] || e.state == DEAD { return TAKE; }
    return if !dead && newer(m, r, mine, l) { CONFLICT } else { SKIP };
}

fn plan_need(n: i64) -> u8 {
    let d .= needs[n];
    return plan(d.id, d.dead, d.m, d.ver, target(d));
}

fn settle_version(id: u32, ver: u32[2]) {
    let e .= ents[id];
    e.ver = [max(e.ver[0], ver[0]), max(e.ver[1], ver[1])];
    if e.ver == ver {
        e.seq = 0;
        log_entry(id);
    } else {
        announce(id);
    }
}

fn fits(p: const u8[:]) -> bool {
    if p.len == 0 || p.len >= 4096 || contains(p, 0) { return false; }
    var ok = true;
    each_split(p, '/') { if it.len == 0 || it.len > 255 || it == "." || it == ".." || is_temp(it) { ok = false; } };
    return ok;
}

fn receive(rec: Rec, root: u32) {
    if !fits(rec.path) || gate(folders[root].rules, rec.path, rec.m.kind == DIR) == SHUT { return; }
    let dead = rec.state == DEAD;
    let id = intern_path(root, rec.path);
    let e .= ents[id];
    if dead && e.state == ABSENT {
        // Удалён раньше, чем дошёл: ждать больше нечего.
        if e.need > 0 { finish(e.need as i64 - 1); }
        return;
    }
    let what = plan(id, dead, rec.m, rec.ver, rec.target);
    if what == SKIP {
        // Наша сильнее, но там от неё могли отказаться ради той, которой уже нет.
        if e.state == LIVE && (rec.ver[0] > e.ver[0] || rec.ver[1] > e.ver[1]) {
            if e.need > 0 { finish(e.need as i64 - 1); }
            announce(id);
        }
        return;
    }
    if what == ADOPT {
        settle_version(id, rec.ver);
        return;
    }
    // Эту версию уже просим, объявили её повторно.
    if e.need > 0 && needs[e.need as i64 - 1].st != FAILED && needs[e.need as i64 - 1].ver == rec.ver { return; }
    if dead && e.kind == FILE && e.size > 0 { gone.insert(Gone { e.size, e.mtime }, id); }
    let need = Need { id: id, dead: dead, git: in_git(id), m: rec.m, ver: rec.ver, target: targets.len as! u32, target_len: rec.target.len as! u32 };
    targets.append(rec.target);
    if e.need > 0 {
        let at = e.need as i64 - 1;
        let old .= needs[at];
        // В .git новое значение встаёт в конец: на старом месте ветка обогнала бы свои объекты.
        if (old.st == IDLE || old.st == FAILED) && !need.git {
            needs[at] = need;
            queue(at);
            return;
        }
        old.st = DONE;
        open_needs -= 1;
    }
    needs.push(need);
    open_needs += 1;
    e.need = needs.len as! u32;
    queue(needs.len - 1);
}

fn queue(n: i64) {
    if can_wait(needs[n]) { late.push(n); } else { next_need = min(next_need, n); }
}

fn finish(n: i64) {
    needs[n].st = DONE;
    open_needs -= 1;
    ents[needs[n].id].need = 0;
}

fn fail(n: i64, e: i64) {
    needs[n].st = FAILED;
    needs[n].err = e;
}

fn retry_failed() {
    for &n, i in needs {
        if n.st == FAILED {
            n.st = IDLE;
            queue(i);
        }
    }
}

fn drop_partial() {
    if partial.fd < 0 { return; }
    ms_close(partial.fd);
    partial.fd = -1;
    let dir = parent_dir(partial.id, false);
    if dir >= 0 { ms_unlink(dir as! i32, partial.name); }
}

fn reset_needs(keep: bool) {
    if keep { commit(); }
    if keep && temp.fd >= 0 && needs[temp.need].st == ASKED && needs[temp.need].m.size > BLOCK {
        drop_partial();
        partial = Partial { id: needs[temp.need].id, fd: temp.fd, name: temp_name(temp.need) };
        temp = Temp { need: -1, fd: -1 };
    }
    for t in ready { discard(t); }
    if temp.fd >= 0 { discard(temp); }
    for &n in needs { ents[n.id].need = 0; }
    clear_needs();
    ready.clear();
    late.clear();
    dels.clear();
    git_dels.clear();
    temp = Temp { need: -1, fd: -1 };
    asked.clear();
    asked_bytes = 0;
    ready_bytes = 0;
    drop_dir();
}

fn clear_needs() {
    let big = needs.len > 1000;
    needs.clear();
    targets.clear();
    gone.clear();
    open_needs = 0;
    next_need = 0;
    if big { trim_memory(); }
}

fn landed(n: i64) -> i64 {
    let d .= needs[n];
    set_entry(d.id, if d.dead { DEAD } else { LIVE }, d.m, target(d));
    settle_version(d.id, d.ver);
    finish(n);
    return 0;
}

fn temp_name(n: i64) -> u8[>..] { str(".mini-sync.", n, ".", needs[n].id) }

fn discard(t: Temp) {
    ms_close(t.fd);
    let dir = parent_dir(needs[t.need].id, false);
    if dir >= 0 { ms_unlink(dir as! i32, temp_name(t.need)); }
}

// Ошибка, если name не тот, что в индексе: тогда это несканированная правка, терять её нельзя.
fn untouched(id: u32, dir: i32, name: const u8[:]) -> i64 {
    var m = Meta { .. };
    var same = ms_stat(dir, name, m) == 0 && m == meta_of(id);
    if same && m.kind == LINK { same = link_buf[..max(ms_readlink(dir, name, link_buf), 0)] == target_of(id); }
    if same { return 0; }
    mark_dirty(id);
    return E_CHANGED;
}

// a/b.txt → a/b<mid>.txt
fn tagged(name: const u8[:], mid: const u8[:]) -> u8[>..] {
    let base = rfind(name, "/") + 1;
    let dot = rfind(name[base..], ".");
    let at = if dot < 0 { name.len } else { base + dot };
    return str(name[..at], mid, name[at..]);
}

fn make_dirs(p: const u8[:]) {
    for ch, i in p { if ch == '/' && i > 0 { make_dir(p[..i]); } }
}

fn archive(id: u32, dir: i32, tmp: const u8[:], now: const u8[:]) -> i64 {
    let rel = tagged(path_of(id), str("~", now));
    let to = str(versions_dir, "/", folders[root_of(id)].name, "/", rel);
    let r = ms_rename(dir, tmp, -100, to, 0);
    if r != ENOENT { return r; }
    make_dirs(to);
    return ms_rename(dir, tmp, -100, to, 0);
}

// Старая версия из tmp уходит в копию-конфликт или в архив версий.
fn retire(id: u32, dir: i32, tmp: const u8[:], conflict: bool) -> i64 {
    if ents[id].kind == LINK && !conflict { return ms_unlink(dir, tmp); }
    let name = name_of(id);
    var now: u8[15] = [0; 15];
    ms_stamp(ms_now_secs(), now);
    let again = find(name, ".sync-conflict-") >= 0;
    if (!conflict || again) && archive(id, dir, tmp, now) == 0 { return 0; }
    let copy_name = tagged(name, str(".sync-conflict-", now, "-", cfg.name));
    return ms_rename(dir, tmp, dir, copy_name, NOREPLACE);
}

// Убирает наш файл с места, проверив уже снятый.
fn take_out(n: i64, dir: i32, conflict: bool) -> i64 {
    let id = needs[n].id;
    let tmp = temp_name(n);
    let r = ms_rename(dir, name_of(id), dir, tmp, NOREPLACE);
    if r == ENOENT { return 0; }
    if r < 0 { return r; }
    var e = untouched(id, dir, tmp);
    if e == 0 { e = retire(id, dir, tmp, conflict); }
    if e < 0 { ms_rename(dir, tmp, dir, name_of(id), NOREPLACE); }
    return e;
}

// Ставит готовый временный файл на место, если за это время ничего не поменялось.
fn place(n: i64) -> i64 {
    let id = needs[n].id;
    let got = parent_dir(id, false);
    if got < 0 { return got; }
    let dir = got as! i32;
    let tmp = temp_name(n);
    let what = plan_need(n);
    if what == SKIP {
        finish(n);
        return ms_unlink(dir, tmp);
    }
    let e .= ents[id];
    let name = name_of(id);
    if e.state == LIVE && e.kind == DIR {
        let r = ms_rmdir(dir, name);
        if r < 0 && r != ENOENT { return r; }
    } else if e.state == LIVE {
        let r = ms_rename(dir, tmp, dir, name, EXCHANGE);
        if r < 0 {
            mark_dirty(id);
            return r;
        }
        var u = untouched(id, dir, tmp);
        if u == 0 { u = retire(id, dir, tmp, what == CONFLICT); }
        if u < 0 {
            // В tmp теперь здешний файл, а после ошибки tmp удаляют.
            ms_rename(dir, tmp, dir, name, EXCHANGE);
            return u;
        }
        return landed(n);
    }
    let r = ms_rename(dir, tmp, dir, name, NOREPLACE);
    if r < 0 {
        mark_dirty(e.parent);
        return r;
    }
    return landed(n);
}

fn place_or_drop(n: i64) -> i64 {
    let r = place(n);
    if r < 0 {
        let dir = parent_dir(needs[n].id, false);
        if dir >= 0 { ms_unlink(dir as! i32, temp_name(n)); }
    }
    return r;
}

fn put_dir(n: i64, conflict: bool) -> i64 {
    let id = needs[n].id;
    let got = parent_dir(id, true);
    if got < 0 { return got; }
    let dir = got as! i32;
    let e .= ents[id];
    let name = name_of(id);
    if e.state == LIVE && e.kind != DIR {
        let r = take_out(n, dir, conflict);
        if r < 0 { return r; }
    }
    let r = ms_mkdir(dir, name);
    var m = Meta { .. };
    if r < 0 && !(r == EEXIST && ms_stat(dir, name, m) == 0 && m.kind == DIR) {
        mark_dirty(e.parent);
        return r;
    }
    let c = ms_chmod(dir, name, needs[n].m.mode);
    return if c < 0 { c } else { landed(n) };
}

fn put_link(n: i64) -> i64 {
    let dir = parent_dir(needs[n].id, true);
    if dir < 0 { return dir; }
    let r = ms_symlink(target(needs[n]), dir as! i32, temp_name(n));
    return if r < 0 { r } else { place_or_drop(n) };
}

// Содержимое уже то же, меняются только mtime и права.
fn restamp(n: i64) -> i64 {
    let d .= needs[n];
    let got = parent_dir(d.id, false);
    if got < 0 { return got; }
    let dir = got as! i32;
    let name = name_of(d.id);
    var r = untouched(d.id, dir, name);
    if r == 0 { r = ms_chmod(dir, name, d.m.mode); }
    if r == 0 { r = ms_utime(dir, name, d.m.mtime); }
    d.m.ino = ents[d.id].ino;
    return if r < 0 { r } else { landed(n) };
}

fn start(n: i64) -> i64 {
    let d .= needs[n];
    if folders[root_of(d.id)].stopped { return E_STOPPED; }
    let what = plan_need(n);
    if what == SKIP {
        finish(n);
        return 0;
    }
    if d.m.kind == DIR { return put_dir(n, what == CONFLICT); }
    if d.m.kind == LINK { return put_link(n); }
    let e .= ents[d.id];
    if e.state == LIVE && e.kind == FILE && e.size == d.m.size && e.mtime == d.m.mtime && d.m.mtime % SECOND != 0 && d.m.mode & SWAPPED == 0 {
        return restamp(n);
    }
    ask(n);
    return 0;
}

// Открывает файл, если он всё ещё тот, что в индексе.
fn open_same(id: u32) -> i64 {
    let dir = parent_dir(id, false);
    if dir < 0 { return dir; }
    let fd = ms_open_file(dir as! i32, name_of(id));
    if fd < 0 { return fd; }
    var m = Meta { .. };
    if ents[id].state == LIVE && ms_fstat(fd as! i32, m) == 0 && m == meta_of(id) { return fd; }
    ms_close(fd as! i32);
    mark_dirty(id);
    return E_CHANGED;
}

fn hash_file(id: u32, out: u64[>..]&) -> bool {
    let fd = open_same(id);
    if fd < 0 { return false; }
    defer ms_close(fd as! i32);
    return hash_blocks(fd as! i32, ents[id].size as! i64, out);
}

fn hash_blocks(fd: i32, size: i64, out: u64[>..]&) -> bool {
    var off = 0;
    while off < size {
        let n = ms_pread(fd, scratch, off);
        if n < 0 { return false; }
        out.push(xxh64(scratch[..n], 0));
        off += BLOCK;
    }
    return true;
}

fn ask(n: i64) {
    let d .= needs[n];
    let e .= ents[d.id];
    var src = NIL;
    if e.state == LIVE && e.kind == FILE {
        src = d.id;
    } else {
        let g = gone.get(Gone { d.m.size, d.m.mtime });
        if g { src = g; }
    }
    var hashes: u64[>..] = [];
    d.src = NIL;
    d.resume = partial.fd >= 0 && partial.id == d.id && hash_blocks(partial.fd, d.m.size as! i64, hashes);
    if !d.resume && src != NIL {
        let size = ents[src].size;
        if (size == d.m.size || min(size, d.m.size) > BLOCK) && hash_file(src, hashes) {
            d.src = src;
            d.src_m = meta_of(src);
        }
    }
    let at = frame(REQUEST);
    put32(outb, n as! u32);
    put16(outb, root_of(d.id) as! u16);
    put32(outb, d.ver[0]);
    put32(outb, d.ver[1]);
    put_text(outb, path_of(d.id));
    if d.resume || d.src != NIL { for h in hashes { put64(outb, h); } }
    end_frame(at);
    d.st = ASKED;
    asked.push(n);
    asked_bytes += d.m.size as! i64;
}

fn fill_temp(fd: i32, d: Need&) -> i64 {
    let old = open_same(d.src);
    if old < 0 { return old; }
    defer ms_close(old as! i32);
    let r = ms_copy(old as! i32, fd, min(d.src_m.size, d.m.size) as! i64);
    if r < 0 { return r; }
    var m = Meta { .. };
    if ms_fstat(old as! i32, m) < 0 || m != d.src_m {
        mark_dirty(d.src);
        return E_CHANGED;
    }
    return ms_truncate(fd, d.m.size as! i64);
}

fn make_temp(n: i64) -> i64 {
    let d .= needs[n];
    let dir = parent_dir(d.id, true);
    if dir < 0 { return dir; }
    if d.resume {
        d.resume = false;
        if partial.fd < 0 { return E_CHANGED; }
        temp = Temp { need: n, fd: partial.fd };
        partial.fd = -1;
        let r = ms_rename(dir as! i32, partial.name, dir as! i32, temp_name(n), 0);
        return if r < 0 { r } else { ms_truncate(temp.fd, d.m.size as! i64) };
    }
    let fd = ms_create(dir as! i32, temp_name(n), d.m.mode);
    if fd < 0 { return fd; }
    let t = Temp { need: n, fd: fd as! i32 };
    // Без старой копии содержимое придёт целиком.
    let r = if d.src == NIL { 0 } else { fill_temp(t.fd, d) };
    if r < 0 { discard(t); } else { temp = t; }
    return r;
}

fn on_data(n: i64, off: i64, bytes: const u8[:]) -> i64 {
    if needs[n].st != ASKED { return 0; }
    if temp.fd < 0 {
        let r = make_temp(n);
        if r < 0 { return r; }
    }
    return ms_pwrite(temp.fd, bytes, off);
}

fn drop_temp() {
    if temp.fd >= 0 { discard(temp); }
    temp = Temp { need: -1, fd: -1 };
}

fn on_end(n: i64, ok: bool) -> i64 {
    let d .= needs[n];
    swap_remove(asked, position(asked, n));
    asked_bytes -= d.m.size as! i64;
    if d.st != ASKED || !ok {
        drop_temp();
        if d.st == ASKED { return E_PEER; }
        if d.st == BROKEN { d.st = FAILED; }
        return 0;
    }
    if temp.fd < 0 {
        if d.src == d.id && meta_of(d.id) == d.src_m && d.src_m.size == d.m.size { return restamp(n); }
        let r = make_temp(n);
        if r < 0 { return r; }
    }
    return arrived(n);
}

fn arrived(n: i64) -> i64 {
    let d .= needs[n];
    var m = Meta { .. };
    var r = ms_fstat(temp.fd, m);
    // Содержимое пришло не всё.
    if r == 0 && m.size != d.m.size { r = E_PEER; }
    if r == 0 { r = ms_set_meta(temp.fd, m.mode, d.m.mode, d.m.mtime); }
    if r < 0 { return r; }
    d.m.ino = m.ino;
    // Большому запись начинаем сразу, пока идут остальные.
    if d.m.size > BLOCK { ms_start_write(temp.fd); }
    d.st = READY;
    if ready.len == 0 { ready_at = ms_mono(); }
    ready_bytes += d.m.size as! i64;
    ready.push(temp);
    temp = Temp { need: -1, fd: -1 };
    return 0;
}

fn holds(id: u32, bytes: const u8[:]) -> bool {
    let fd = open_same(id);
    if fd < 0 { return false; }
    defer ms_close(fd as! i32);
    return ms_pread(fd as! i32, scratch[..bytes.len], 0) == bytes.len && scratch[..bytes.len] == bytes;
}

// Содержимое, пришедшее без запроса. Что не подошло, запросит pull.
fn on_content(id: u32, v0: u32, v1: u32, bytes: const u8[:]) {
    let e .= ents[id];
    if e.need == 0 { return; }
    let n = e.need as i64 - 1;
    let d .= needs[n];
    if d.st != IDLE || d.dead || d.ver[0] != v0 || d.ver[1] != v1 || d.m.kind != FILE || d.m.size != bytes.len || bytes.len > BLOCK { return; }
    if ready.len >= BATCH || folders[root_of(id)].stopped { return; }
    if e.state == LIVE && e.kind == FILE && e.size == bytes.len {
        if e.mtime == d.m.mtime && d.m.mode & SWAPPED == 0 { return; }
        if holds(id, bytes) {
            restamp(n);
            return;
        }
    }
    let other = temp; // большой файл мог ещё не кончиться
    temp = Temp { need: -1, fd: -1 };
    d.src = NIL;
    var r = make_temp(n);
    if r == 0 { r = min(ms_pwrite(temp.fd, bytes, 0), 0); }
    if r == 0 { r = arrived(n); }
    if r == 0 { pushed_in = true; }
    drop_temp();
    temp = other;
}

// Содержимое id обещано запросу, который ещё ждёт ответа.
fn used(id: u32) -> bool { any(asked) { needs[it].st == ASKED && needs[it].src == id } }

// Ставит принятое на место; внутри git — только то, перед чем в .git уже ничего не ждут.
fn commit() {
    if ready.len == 0 { return; }
    pushed_in = false;
    // Первое, чего ещё ждёт .git.
    var first = next_need;
    for n in asked { if needs[n].git && needs[n].st != DONE { first = min(first, n); } }
    var now: Temp[>..] = [];
    var rest: Temp[>..] = [];
    ready_bytes = 0;
    ready_at = ms_mono();
    for t in ready {
        if !used(needs[t.need].id) && (t.need < first || !needs[t.need].git) {
            now.push(t);
        } else {
            rest.push(t);
            ready_bytes += needs[t.need].m.size as! i64;
        }
    }
    // Без fsync после сбоя питания пустышка выглядела бы свежей правкой и уехала бы пиру.
    var synced: i64[>..] = [];
    var fds: i32[>..] = [];
    // После fsync btrfs хранит и новое имя, после syncfs — нет: ветка git обогнала бы уже поставленные объекты.
    var git = false;
    for t in now {
        git = git || needs[t.need].git;
        fds.push(t.fd);
        synced.push(0);
        // Иначе fsync ждал бы каждый файл отдельно.
        if now.len > 1 && now.len < TOGETHER_MOST { ms_start_write(t.fd); }
    }
    let done = !git && now.len > 2 && now.len < TOGETHER_MOST && ms_fsync_all(fds, synced);
    let all = !done && (git || now.len >= SYNCFS_FROM) && ms_syncfs(now[0].fd) == 0;
    if !done && !all { for t, i in now { synced[i] = ms_fsync(t.fd); } }
    for t, i in now {
        if needs[t.need].st != READY {
            discard(t);
            continue;
        }
        if synced[i] < 0 {
            discard(t);
            fail(t.need, synced[i]);
            continue;
        }
        ms_close(t.fd);
        let r = place_or_drop(t.need);
        if r < 0 { fail(t.need, r); }
    }
    ready.clear();
    ready.append(rest);
}

fn delete(n: i64) -> i64 {
    let d .= needs[n];
    if folders[root_of(d.id)].stopped { return E_STOPPED; }
    if plan_need(n) == SKIP {
        finish(n);
        return 0;
    }
    let e .= ents[d.id];
    if e.state != LIVE { return landed(n); }
    let got = parent_dir(d.id, false);
    if got == ENOENT { return landed(n); }
    if got < 0 { return got; }
    let dir = got as! i32;
    if e.kind != DIR {
        let r = take_out(n, dir, false);
        return if r < 0 { r } else { landed(n) };
    }
    var waiting = false;
    var ours = false;
    var c = e.child;
    while c != NIL {
        if ents[c].state == LIVE { if ents[c].need > 0 { waiting = true; } else { ours = true; } }
        c = ents[c].next;
    }
    if ours {
        // Внутри появилось наше: каталог остаётся и возвращается пиру.
        e.ver = [max(e.ver[0], d.ver[0]), max(e.ver[1], d.ver[1])];
        bump(d.id);
        finish(n);
        return 0;
    }
    if waiting { return E_WAIT; }
    let r = ms_rmdir(dir, name_of(d.id));
    if r < 0 && r != ENOTEMPTY && r != ENOENT { return r; }
    return landed(n);
}

fn delete_all(list: i64[>..]&) {
    // Дети идут после родителей, удалять надо наоборот.
    while list.len > 0 {
        let n = list.pop();
        if needs[n].st != IDLE { continue; }
        let r = delete(n);
        if r < 0 { fail(n, r); }
    }
}

fn pull() {
    if !peer.has_synced { return; }
    while asked.len < BATCH {
        var n = next_need;
        if n < needs.len {
            if asked_bytes >= AHEAD { break; }
            next_need += 1;
            if can_wait(needs[n]) { continue; }
        } else if asked_bytes < AHEAD_LATE && late.len > 0 {
            n = late.pop();
        } else {
            break;
        }
        if needs[n].st != IDLE { continue; }
        if needs[n].dead {
            if needs[n].git { git_dels.push(n); } else { dels.push(n); }
            continue;
        }
        let r = start(n);
        if r < 0 { fail(n, r); }
    }
    let waited = ready.len > 0 && ms_mono() >= ready_at + COMMIT_EVERY;
    if asked.len == 0 || pushed_in || ready.len >= BATCH || ready_bytes > 64 << 20 || waited { commit(); }
    // Удалять — только когда с удаляемых всё скопировано.
    let in_order = next_need == needs.len;
    let git_busy = (any(asked) { needs[it].git }) || (any(ready) { needs[it.need].git });
    if in_order && !git_busy { delete_all(git_dels); }
    if asked.len == 0 && in_order && late.len == 0 {
        drop_partial();
        delete_all(dels);
        if open_needs == 0 {
            if needs.len > 0 { clear_needs(); }
            set_seen(peer.epoch, peer.synced);
        }
    }
    drop_dir();
    save();
}
