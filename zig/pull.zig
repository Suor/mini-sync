//! Приём: что взять у пира и как поставить на место, не потеряв здешнее.
const std = @import("std");
const sys = @import("sys.zig");
const index = @import("index.zig");
const config = @import("config.zig");
const scan = @import("scan.zig");
const net = @import("net.zig");
const rules = @import("rules.zig");
const time = @import("time.zig");
const linux = sys.linux;
const mem = std.mem;
const at = index.at;
const nil = index.nil;
const Fail = sys.Fail;
const Fd = sys.Fd;
const Meta = sys.Meta;
const Ver = [2]u32;
const block = sys.block;
const cwd = linux.AT.FDCWD;

/// Файлов в одной пачке записи; каждый держит дескриптор, а их обычно не больше 1024.
pub const batch = 512;
/// Сколько просить вперёд: `.git` и очередь остального. Второе меньше: свежая правка ждёт всё, что уже в пути.
const ahead = 64 << 20;
const ahead_late = 8 << 20;
/// Дольше принятое не лежит под временным именем, даже если пачка не набралась.
const commit_every = 250;
/// С какого размера пачки один syncfs выгоднее отдельных fsync: на btrfs они не складываются.
const syncfs_from = 32;
/// Одновременные fsync складываются, и syncfs обгоняет их позже.
const together_most = 128;

pub const Need = struct {
    id: u32,
    dead: bool,
    git: bool,
    st: enum {
        idle,
        asked,
        ready,
        failed,
        done,
        broken, // запись сорвалась, но ответ ещё идёт: повторный запрос смешался бы с его хвостом
    } = .idle,
    m: Meta,
    ver: Ver,
    target: []const u8,
    src: u32 = nil, // откуда взять совпавшие блоки: старая копия или файл, который пир переименовал
    src_m: Meta = .{}, // с которой сняты хеши: только такая копия совпадёт с ответом
    again: bool = false, // блоки берутся из partial
    err: Fail = error.Changed,

    fn canWait(d: *const Need) bool {
        return d.m.kind == .file and !d.dead and !d.git;
    }
};
const Temp = struct { need: u32, fd: Fd };
const Plan = enum { skip, adopt, take, conflict };

var gpa: mem.Allocator = undefined;
pub var needs: sys.Table(Need) = undefined;
var targets: sys.Bytes = undefined;
var late: sys.Table(u32) = undefined; // обычные файлы — после остального и с конца: там самое свежее
var dels: sys.Table(u32) = undefined;
var git_dels: sys.Table(u32) = undefined;
var open_needs: u32 = 0;
var next_need: u32 = 0; // каталоги, ссылки и .git идут по порядку, отсюда
var gone: []u32 = &.{}; // удалённые пиром файлы по размеру и mtime
var ngone: u32 = 0;
var asked: sys.Table(u32) = undefined; // запрошенное, на что ответ ещё не кончился
var asked_bytes: u64 = 0;
var ready_bytes: u64 = 0;
var temp: ?Temp = null;
var ready: sys.Table(Temp) = undefined;
var ready_at: i64 = 0; // с какого времени ready ждёт
var pushed = false; // пришло без запроса, большой файл впереди него не задержит
var partial: ?struct { id: u32, need: u32, fd: Fd } = null; // файл, недокачанный до обрыва

pub fn init(allocator: mem.Allocator) void {
    gpa = allocator;
    needs = .init(1 << 27);
    targets = .init(1 << 34);
    late = .init(1 << 30);
    dels = .init(1 << 30);
    git_dels = .init(1 << 30);
    asked = .init(batch);
    ready = .init(2 * batch);
}

/// Обе стороны обязаны выбрать одного победителя.
fn newer(a: Meta, av: Ver, b: Meta, bv: Ver) bool {
    if ((a.kind == .dir) != (b.kind == .dir)) return a.kind == .dir;
    if (a.mtime != b.mtime) return a.mtime > b.mtime;
    if (a.size != b.size) return a.size > b.size;
    if (av[0] != bv[0]) return av[0] > bv[0];
    return av[1] > bv[1];
}
/// Всё, что есть в b, есть и в a.
fn covers(a: Ver, b: Ver) bool {
    return a[0] >= b[0] and a[1] >= b[1];
}
fn join(a: Ver, b: Ver) Ver {
    return .{ @max(a[0], b[0]), @max(a[1], b[1]) };
}
/// Время не в целых секундах: им можно отличить один файл от другого.
fn fine(mtime: i64) bool {
    return @rem(mtime, sys.second) != 0;
}

fn plan(id: u32, dead: bool, theirs: Meta, ver: Ver, target: []const u8) Plan {
    const e = at(id);
    if (e.state == .hidden or covers(e.ver, ver)) return .skip;
    if (e.state == .absent) return .take;
    if (e.state == .dead and dead) return .adopt;
    const mine = index.metaOf(id);
    var m = theirs;
    m.ino = mine.ino;
    // Целые секунды во mtime ставят распаковщики: у разных файлов он может совпасть, такие сверит запрос.
    const same = e.state == .live and !dead and mine.eql(m) and mem.eql(u8, index.targetOf(id), target);
    if (same and (m.kind != .file or fine(m.mtime))) return .adopt;
    if (covers(ver, e.ver) or e.state == .dead) return .take;
    return if (!dead and newer(m, ver, mine, e.ver)) .conflict else .skip;
}
fn planNeed(d: *const Need) Plan {
    return plan(d.id, d.dead, d.m, d.ver, d.target);
}

fn settleVersion(id: u32, ver: Ver) void {
    const e = at(id);
    e.ver = join(e.ver, ver);
    if (mem.eql(u32, &e.ver, &ver)) {
        e.seq = 0;
        index.logEntry(id);
    } else {
        scan.announce(id);
    }
}

pub fn fits(path: []const u8) bool {
    if (path.len == 0 or path.len >= sys.path_max or mem.findScalar(u8, path, 0) != null) return false;
    var parts = mem.splitScalar(u8, path, '/');
    while (parts.next()) |name| {
        if (name.len == 0 or name.len > 255 or rules.isDots(name) or scan.isTemp(name)) return false;
    }
    return true;
}

fn goneSlot(size: u64, mtime: i64) *u32 {
    var i: usize = (size ^ @as(u64, @bitCast(mtime))) *% 0x9E3779B97F4A7C15 >> 32;
    while (true) : (i += 1) {
        const s = &gone[i & gone.len - 1];
        // Сам файл мог уже измениться, но тогда openSame его не отдаст.
        if (s.* == nil or at(s.*).size == size and at(s.*).mtime == mtime) return s;
    }
}
fn goneAdd(id: u32) void {
    if (ngone * 2 >= gone.len) {
        const old = gone;
        gone = gpa.alloc(u32, @max(old.len * 2, 256)) catch sys.oom();
        @memset(gone, nil);
        for (old) |one| {
            if (one != nil) goneSlot(at(one).size, at(one).mtime).* = one;
        }
        gpa.free(old);
    }
    const s = goneSlot(at(id).size, at(id).mtime);
    if (s.* == nil) ngone += 1;
    s.* = id;
}

/// Чего ждём для id.
fn needOf(id: u32) ?*Need {
    const n = at(id).need;
    return if (n == 0) null else &needs.items[n - 1];
}
fn numberOf(d: *const Need) u32 {
    return @intCast(d - &needs.items[0]);
}

fn queue(n: u32) void {
    if (needs.items[n].canWait()) late.add(n) else next_need = @min(next_need, n);
}

pub fn receive(r: *const index.Record, root: u32) void {
    if (!fits(r.path) or index.folders[root].rules.gate(r.path, r.kind == .dir) == .shut) return;
    const dead = r.state == .dead;
    const id = index.internPath(root, r.path);
    const e = at(id);
    if (dead and e.state == .absent) {
        // Удалён раньше, чем дошёл: ждать больше нечего.
        if (needOf(id)) |d| finish(d);
        return;
    }
    switch (plan(id, dead, r.meta(), r.ver, r.target)) {
        .skip => {
            // Наша сильнее, но там от неё могли отказаться ради той, которой уже нет.
            if (e.state == .live and !covers(e.ver, r.ver)) {
                if (needOf(id)) |d| finish(d);
                scan.announce(id);
            }
            return;
        },
        .adopt => return settleVersion(id, r.ver),
        .take, .conflict => {},
    }
    const waiting = needOf(id);
    // Эту версию уже просим, объявили её повторно.
    if (waiting) |d| if (d.st != .failed and mem.eql(u32, &d.ver, &r.ver)) return;
    if (dead and e.kind == .file and e.size > 0) goneAdd(id);
    const target_at = targets.items.len;
    targets.addSlice(r.target);
    const need: Need = .{ .id = id, .dead = dead, .git = scan.inGit(id), .m = r.meta(), .ver = r.ver, .target = targets.items[target_at..] };
    if (waiting) |old| {
        // В .git новое значение встаёт в конец: на старом месте ветка обогнала бы свои объекты.
        if (!need.git and (old.st == .idle or old.st == .failed)) {
            old.* = need;
            return queue(numberOf(old));
        }
        old.st = .done;
        open_needs -= 1;
    }
    needs.add(need);
    open_needs += 1;
    e.need = @intCast(needs.items.len);
    queue(e.need - 1);
}

fn finish(d: *Need) void {
    d.st = .done;
    open_needs -= 1;
    at(d.id).need = 0;
}
fn fail(d: *Need, e: Fail) void {
    d.st = .failed;
    d.err = e;
}

pub fn retryFailed() void {
    for (needs.items, 0..) |*d, i| {
        if (d.st != .failed) continue;
        d.st = .idle;
        queue(@intCast(i));
    }
}

fn clearNeeds() void {
    needs.clear();
    late.clear();
    dels.clear();
    git_dels.clear();
    targets.clear();
    gpa.free(gone);
    gone = &.{};
    ngone = 0;
    open_needs = 0;
    next_need = 0;
}

fn landed(d: *Need) void {
    index.set(d.id, if (d.dead) .dead else .live, d.m, d.target);
    settleVersion(d.id, d.ver);
    finish(d);
}

const TempName = [48]u8;
fn tempName(out: *TempName, need: u32, id: u32) [:0]const u8 {
    return sys.print(out, ".mini-sync.{d}.{d}", .{ need, id }) catch unreachable;
}
fn dropFile(need: u32, id: u32) void {
    var buf: TempName = undefined;
    const dir = scan.parentDir(id, .existing) catch return;
    sys.unlink(dir, tempName(&buf, need, id)) catch {};
}
fn discard(t: Temp) void {
    sys.close(t.fd);
    dropFile(t.need, needs.items[t.need].id);
}
fn dropTemp() void {
    if (temp) |t| discard(t);
    temp = null;
}
pub fn dropPartial() void {
    const p = partial orelse return;
    partial = null;
    sys.close(p.fd);
    dropFile(p.need, p.id);
}

/// keep: принятое ещё годится.
pub fn resetNeeds(keep: bool) void {
    if (keep) commit();
    if (temp) |t| {
        const d = &needs.items[t.need];
        if (keep and d.st == .asked and d.m.size > block) {
            dropPartial();
            partial = .{ .id = d.id, .need = t.need, .fd = t.fd };
            temp = null;
        }
    }
    for (ready.items) |t| discard(t);
    ready.items.len = 0;
    dropTemp();
    for (needs.items) |d| at(d.id).need = 0;
    clearNeeds();
    asked.items.len = 0;
    asked_bytes = 0;
    ready_bytes = 0;
    scan.dropDir();
}

fn isUntouched(id: u32, dir: Fd, name: [:0]const u8) sys.Errno!bool {
    const m = try sys.metaAt(dir, name);
    if (!m.eql(index.metaOf(id))) return false;
    if (m.kind != .link) return true;
    var buf: index.PathBuf = undefined;
    return mem.eql(u8, try sys.readLink(dir, name, &buf), index.targetOf(id));
}
/// Ошибка, если name не тот, что в индексе: тогда это несканированная правка, терять её нельзя.
fn untouched(id: u32, dir: Fd, name: [:0]const u8) Fail!void {
    if (isUntouched(id, dir, name) catch false) return;
    scan.markDirty(id);
    return error.Changed;
}

/// a/b.txt → a/b<mid>.txt
fn tagged(out: []u8, name: []const u8, mid: []const u8) Fail![:0]u8 {
    const base = if (mem.findScalarLast(u8, name, '/')) |slash| slash + 1 else 0;
    const dot = if (mem.findScalarLast(u8, name[base..], '.')) |i| base + i else name.len;
    return sys.print(out, "{s}{s}{s}", .{ name[0..dot], mid, name[dot..] });
}

fn archive(id: u32, dir: Fd, tmp: [:0]const u8, now: []const u8) Fail!void {
    var path: index.PathBuf = undefined;
    var rel: [sys.path_max + 32]u8 = undefined;
    var buf: [2 * sys.path_max]u8 = undefined;
    var mid: [17]u8 = undefined;
    const old = try tagged(&rel, index.pathOf(id, &path), try sys.print(&mid, "~{s}", .{now}));
    const to = try sys.print(&buf, "{s}/{s}/{s}", .{ config.versions_dir, mem.trimStart(u8, index.folderOf(id).name, "/"), old });
    sys.rename(dir, tmp, cwd, to, .{}) catch |e| {
        if (e != error.NOENT) return e;
        sys.makeParents(to);
        try sys.rename(dir, tmp, cwd, to, .{});
    };
}

/// Старая версия из tmp уходит в копию-конфликт или в архив версий.
fn retire(id: u32, dir: Fd, tmp: [:0]const u8, conflict: bool) Fail!void {
    if (at(id).kind == .link and !conflict) return sys.unlink(dir, tmp);
    var buf: [15]u8 = undefined;
    const now = time.stamp(&buf, @divFloor(sys.nowNs(), sys.second));
    if (!conflict or mem.find(u8, index.nameOf(id), ".sync-conflict-") != null) {
        if (archive(id, dir, tmp, now)) return else |_| {}
    }
    var mid: [256]u8 = undefined;
    var copy: [1024]u8 = undefined;
    const name = try tagged(&copy, index.nameOf(id), try sys.print(&mid, ".sync-conflict-{s}-{s}", .{ now, net.cfg.us.name }));
    try sys.rename(dir, tmp, dir, name, .{ .NOREPLACE = true });
}

/// Убирает наш файл с места, проверив уже снятый.
fn takeOut(d: *const Need, dir: Fd, conflict: bool) Fail!void {
    var buf: TempName = undefined;
    const tmp = tempName(&buf, numberOf(d), d.id);
    const name = index.nameOf(d.id);
    sys.rename(dir, name, dir, tmp, .{ .NOREPLACE = true }) catch |e| return if (e == error.NOENT) {} else e;
    errdefer sys.rename(dir, tmp, dir, name, .{ .NOREPLACE = true }) catch {};
    try untouched(d.id, dir, tmp);
    try retire(d.id, dir, tmp, conflict);
}

/// Ставит готовый временный файл на место, если за это время ничего не поменялось.
fn place(d: *Need) Fail!void {
    const dir = try scan.parentDir(d.id, .existing);
    var buf: TempName = undefined;
    const tmp = tempName(&buf, numberOf(d), d.id);
    errdefer sys.unlink(dir, tmp) catch {};
    const name = index.nameOf(d.id);
    const what = planNeed(d);
    if (what == .skip) {
        finish(d);
        sys.unlink(dir, tmp) catch {};
        return;
    }
    const e = at(d.id);
    if (e.state == .live and e.kind != .dir) {
        sys.rename(dir, tmp, dir, name, .{ .EXCHANGE = true }) catch |bad| {
            scan.markDirty(d.id);
            return bad;
        };
        // В tmp теперь здешний файл, а после ошибки tmp удаляют.
        errdefer sys.rename(dir, tmp, dir, name, .{ .EXCHANGE = true }) catch {};
        try untouched(d.id, dir, tmp);
        try retire(d.id, dir, tmp, what == .conflict);
        return landed(d);
    }
    if (e.state == .live) sys.rmdir(dir, name) catch |bad| if (bad != error.NOENT) return bad;
    sys.rename(dir, tmp, dir, name, .{ .NOREPLACE = true }) catch |bad| {
        scan.markDirty(e.parent);
        return bad;
    };
    landed(d);
}

fn putDir(d: *Need, conflict: bool) Fail!void {
    const dir = try scan.parentDir(d.id, .create);
    const e = at(d.id);
    const name = index.nameOf(d.id);
    if (e.state == .live and e.kind != .dir) try takeOut(d, dir, conflict);
    sys.mkdir(dir, name) catch |bad| {
        const m: Meta = sys.metaAt(dir, name) catch .{};
        if (bad != error.EXIST or m.kind != .dir) {
            scan.markDirty(e.parent);
            return bad;
        }
    };
    try sys.chmodAt(dir, name, d.m.mode);
    landed(d);
}

fn putLink(d: *Need) Fail!void {
    const dir = try scan.parentDir(d.id, .create);
    var to: index.PathBuf = undefined;
    var buf: TempName = undefined;
    _ = try sys.check(linux.symlinkat(try sys.print(&to, "{s}", .{d.target}), dir, tempName(&buf, numberOf(d), d.id)));
    try place(d);
}

/// Содержимое уже то же, меняются только mtime и права.
fn restamp(d: *Need) Fail!void {
    const dir = try scan.parentDir(d.id, .existing);
    const name = index.nameOf(d.id);
    try untouched(d.id, dir, name);
    try sys.chmodAt(dir, name, d.m.mode);
    try sys.setTimeAt(dir, name, d.m.mtime);
    d.m.ino = at(d.id).ino;
    landed(d);
}

/// Открывает файл, если он всё ещё тот, что в индексе.
pub fn openSame(id: u32) Fail!Fd {
    const dir = try scan.parentDir(id, .existing);
    const fd = try sys.openAt(dir, index.nameOf(id), .{ .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    errdefer sys.close(fd);
    const m: Meta = sys.metaOf(fd) catch .{};
    if (at(id).state == .live and m.eql(index.metaOf(id))) return fd;
    scan.markDirty(id);
    return error.Changed;
}

/// Дописывает в out хеши блоков файла; при ошибке out остаётся как был.
fn hashBlocks(fd: Fd, size: u64, out: *sys.Bytes) sys.Errno!void {
    const was = out.items.len;
    errdefer out.items.len = was;
    var off: u64 = 0;
    while (off < size) : (off +|= block) sys.put(out, sys.hash(0, try sys.readAt(fd, &sys.scratch, off)));
}
fn hashFile(id: u32, out: *sys.Bytes) Fail!void {
    const fd = try openSame(id);
    defer sys.close(fd);
    try hashBlocks(fd, at(id).size, out);
}

fn ask(d: *Need) void {
    const src = if (at(d.id).isFile()) d.id else if (gone.len > 0) goneSlot(d.m.size, d.m.mtime).* else nil;
    var path: index.PathBuf = undefined;
    const start_at = net.begin(.request);
    sys.put(&net.out, net.Request{ .token = numberOf(d), .folder = @intCast(index.rootOf(d.id)), .ver = d.ver, .path = index.pathOf(d.id, &path) });
    d.src = nil;
    d.again = false;
    if (partial) |p| if (p.id == d.id) {
        d.again = if (hashBlocks(p.fd, d.m.size, &net.out)) true else |_| false;
    };
    if (!d.again and src != nil) {
        const size = at(src).size;
        if (size == d.m.size or @min(size, d.m.size) > block) {
            if (hashFile(src, &net.out)) {
                d.src = src;
                d.src_m = index.metaOf(src);
            } else |_| {}
        }
    }
    net.end(start_at);
    d.st = .asked;
    asked.add(numberOf(d));
    asked_bytes +%= d.m.size;
}

fn start(d: *Need) Fail!void {
    if (index.folderOf(d.id).stopped != null) return error.Stopped;
    const what = planNeed(d);
    if (what == .skip) return finish(d);
    if (d.m.kind == .dir) return putDir(d, what == .conflict);
    if (d.m.kind == .link) return putLink(d);
    const e = at(d.id);
    if (e.isFile() and e.size == d.m.size and e.mtime == d.m.mtime and fine(d.m.mtime) and d.m.mode & sys.swapped == 0) return restamp(d);
    ask(d);
}

fn fillTemp(fd: Fd, d: *const Need) Fail!void {
    const old = try openSame(d.src);
    defer sys.close(old);
    try sys.copyData(old, fd, @min(d.src_m.size, d.m.size));
    const m: Meta = sys.metaOf(old) catch .{};
    if (!m.eql(d.src_m)) {
        scan.markDirty(d.src);
        return error.Changed;
    }
    try sys.truncate(fd, d.m.size);
}

fn makeTemp(d: *Need) Fail!Fd {
    const dir = try scan.parentDir(d.id, .create);
    var buf: TempName = undefined;
    const name = tempName(&buf, numberOf(d), d.id);
    if (d.again) {
        d.again = false;
        const p = partial orelse return error.Changed;
        partial = null;
        temp = .{ .need = numberOf(d), .fd = p.fd };
        var was: TempName = undefined;
        try sys.rename(dir, tempName(&was, p.need, p.id), dir, name, .{});
        try sys.truncate(p.fd, d.m.size);
        return p.fd;
    }
    const flags: linux.O = .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
    // Режим сразу нужный: пока файл не готов, секретнее, чем потом, он не будет.
    const mode = d.m.mode & 0o777;
    const fd = sys.openAt(dir, name, flags, mode) catch |e| fd: {
        if (e != error.EXIST) return e;
        sys.unlink(dir, name) catch {};
        break :fd try sys.openAt(dir, name, flags, mode);
    };
    temp = .{ .need = numberOf(d), .fd = fd };
    // Без старой копии содержимое придёт целиком.
    if (d.src != nil) try fillTemp(fd, d);
    return fd;
}

fn write(d: *Need, data: []const u8, off: u64) Fail!void {
    try sys.writeAt(if (temp) |t| t.fd else try makeTemp(d), data, off);
}
pub fn onData(n: u32, off: u64, data: []const u8) void {
    const d = &needs.items[n];
    if (d.st != .asked) return;
    write(d, data, off) catch |e| {
        fail(d, e);
        d.st = .broken;
        dropTemp();
    };
}

fn arrived(d: *Need) Fail!void {
    const t = temp.?;
    const m = try sys.metaOf(t.fd);
    // Содержимое пришло не всё.
    if (m.size != d.m.size) return error.Peer;
    try sys.setMeta(t.fd, m.mode, d.m);
    d.m.ino = m.ino;
    // Большому запись начинаем сразу, пока идут остальные.
    if (d.m.size > block) sys.startWriting(t.fd);
    d.st = .ready;
    if (ready.items.len == 0) ready_at = sys.monoMs();
    ready_bytes +%= d.m.size;
    ready.add(t);
    temp = null;
}

fn endFile(d: *Need, ok: bool) Fail!void {
    if (!ok) return error.Peer;
    if (temp == null) {
        if (d.src == d.id and index.metaOf(d.id).eql(d.src_m) and d.src_m.size == d.m.size) return restamp(d);
        _ = try makeTemp(d);
    }
    try arrived(d);
}
/// Лишний ответ пира счёт испортить не должен.
pub fn isAsked(n: u32) bool {
    return mem.findScalar(u32, asked.items, n) != null;
}

pub fn onEnd(n: u32, ok: bool) void {
    const d = &needs.items[n];
    const i = mem.findScalar(u32, asked.items, n).?;
    @memmove(asked.items[i .. asked.items.len - 1], asked.items[i + 1 ..]);
    asked.items.len -= 1;
    asked_bytes -%= d.m.size;
    switch (d.st) {
        .asked => endFile(d, ok) catch |e| fail(d, e),
        .broken => d.st = .failed,
        else => {},
    }
    dropTemp();
}

fn holds(id: u32, data: []const u8) bool {
    const fd = openSame(id) catch return false;
    defer sys.close(fd);
    return mem.eql(u8, sys.readAt(fd, sys.scratch[0..data.len], 0) catch return false, data);
}

fn placePushed(d: *Need, data: []const u8) Fail!void {
    try write(d, data, 0);
    try arrived(d);
    pushed = true;
}
/// Содержимое, пришедшее без запроса. Что не подошло, запросит pull.
pub fn onContent(id: u32, ver: Ver, data: []const u8) void {
    const e = at(id);
    const d = needOf(id) orelse return;
    if (d.st != .idle or d.dead or !mem.eql(u32, &d.ver, &ver) or d.m.kind != .file or d.m.size != data.len or data.len > block) return;
    if (ready.items.len >= batch or index.folderOf(id).stopped != null) return;
    if (e.isFile() and e.size == data.len) {
        if (e.mtime == d.m.mtime and d.m.mode & sys.swapped == 0) return;
        if (holds(id, data)) return restamp(d) catch {};
    }
    const other = temp; // большой файл мог ещё не кончиться
    temp = null;
    d.src = nil;
    placePushed(d, data) catch {};
    dropTemp();
    temp = other;
}

/// Содержимое id обещано запросу, который ещё ждёт ответа.
fn used(id: u32) bool {
    for (asked.items) |n| if (needs.items[n].st == .asked and needs.items[n].src == id) return true;
    return false;
}

fn syncAll(fds: []const Fd, synced: []sys.Errno!void, git: bool) void {
    const together = fds.len < together_most;
    // Иначе fsync ждал бы каждый файл отдельно.
    if (fds.len > 1 and together) for (fds) |fd| sys.startWriting(fd);
    if (!git and fds.len > 2 and together and sys.fsyncAll(fds, synced)) return;
    if (git or fds.len >= syncfs_from) {
        if (sys.done(linux.syncfs(fds[0]))) return @memset(synced, {}) else |_| {}
    }
    for (fds, synced) |fd, *result| result.* = sys.done(linux.fsync(fd));
}

/// Ставит принятое на место; внутри git — только то, перед чем в .git уже ничего не ждут.
fn commit() void {
    if (ready.items.len == 0) return;
    pushed = false;
    ready_at = sys.monoMs();
    // Первое, чего ещё ждёт .git.
    var first = next_need;
    for (asked.items) |n| if (needs.items[n].git and needs.items[n].st != .done) {
        first = @min(first, n);
    };
    var now: [2 * batch]Temp = undefined;
    var fds: [2 * batch]Fd = undefined;
    var synced: [2 * batch]sys.Errno!void = undefined;
    var n: usize = 0;
    var left: usize = 0;
    // После fsync btrfs хранит и новое имя, после syncfs — нет: ветка git обогнала бы уже поставленные объекты.
    var git = false;
    ready_bytes = 0;
    for (ready.items) |t| {
        const d = &needs.items[t.need];
        if (!used(d.id) and (t.need < first or !d.git)) {
            now[n] = t;
            fds[n] = t.fd;
            git = git or d.git;
            n += 1;
        } else {
            ready.items[left] = t;
            left += 1;
            ready_bytes +%= d.m.size;
        }
    }
    ready.items.len = left;
    // Без fsync после сбоя питания пустышка выглядела бы свежей правкой и уехала бы пиру.
    syncAll(fds[0..n], synced[0..n], git);
    for (now[0..n], synced[0..n]) |t, result| {
        const d = &needs.items[t.need];
        if (d.st != .ready) {
            discard(t);
        } else if (result) {
            sys.close(t.fd);
            place(d) catch |e| fail(d, e);
        } else |e| {
            discard(t);
            fail(d, e);
        }
    }
}

fn delete(d: *Need) Fail!void {
    if (index.folderOf(d.id).stopped != null) return error.Stopped;
    if (planNeed(d) == .skip) return finish(d);
    const e = at(d.id);
    if (e.state != .live) return landed(d);
    const dir = scan.parentDir(d.id, .existing) catch |bad| return if (bad == error.NOENT) landed(d) else bad;
    if (e.kind != .dir) {
        try takeOut(d, dir, false);
        return landed(d);
    }
    var waiting = false;
    var ours = false;
    var kids = index.children(d.id);
    while (kids.next()) |kid| {
        if (at(kid).state == .live) (if (at(kid).need != 0) &waiting else &ours).* = true;
    }
    if (ours) {
        // Внутри появилось наше: каталог остаётся и возвращается пиру.
        e.ver = join(e.ver, d.ver);
        scan.bump(d.id);
        return finish(d);
    }
    if (waiting) return error.Waiting;
    sys.rmdir(dir, index.nameOf(d.id)) catch |bad| if (bad != error.NOTEMPTY and bad != error.NOENT) return bad;
    landed(d);
}

pub fn rest() void {
    needs.rest();
    late.rest();
    dels.rest();
    git_dels.rest();
    targets.rest();
}

fn deleteAll(list: *sys.Table(u32)) void {
    // Дети идут после родителей, удалять надо наоборот.
    while (list.items.len > 0) {
        const d = &needs.items[list.items[list.items.len - 1]];
        list.items.len -= 1;
        if (d.st == .idle) delete(d) catch |e| fail(d, e);
    }
}

fn gitWaits() bool {
    for (asked.items) |n| if (needs.items[n].git) return true;
    for (ready.items) |t| if (needs.items[t.need].git) return true;
    return next_need < needs.items.len;
}

/// Когда ставить принятое, не дожидаясь пачки.
pub fn nextCommit() ?i64 {
    return if (ready.items.len > 0 and net.peer.synced != null) ready_at + commit_every else null;
}

/// Доводит принятое до диска; true, когда не осталось ничего.
fn pullAll() bool {
    while (asked.items.len < batch) {
        var i = next_need;
        if (i < needs.items.len) {
            if (asked_bytes >= ahead) break;
            next_need += 1;
            if (needs.items[i].canWait()) continue;
        } else if (late.items.len > 0 and asked_bytes < ahead_late) {
            i = late.items[late.items.len - 1];
            late.items.len -= 1;
        } else break;
        const d = &needs.items[i];
        if (d.st != .idle) continue;
        if (d.dead) (if (d.git) &git_dels else &dels).add(i) else start(d) catch |e| fail(d, e);
    }
    const due = if (nextCommit()) |t| sys.monoMs() >= t else false;
    if (asked.items.len == 0 or pushed or ready.items.len >= batch or ready_bytes > 64 << 20 or due) commit();
    // Удалять — только когда с удаляемых всё скопировано.
    if (git_dels.items.len > 0 and !gitWaits()) deleteAll(&git_dels);
    if (asked.items.len > 0 or late.items.len > 0 or next_need < needs.items.len) return false;
    dropPartial();
    deleteAll(&dels);
    return open_needs == 0;
}

pub fn pull() void {
    const synced = net.peer.synced orelse return;
    if (pullAll()) {
        if (needs.items.len > 0) clearNeeds();
        index.setSeen(.{ .epoch = net.peer.epoch, .seq = synced });
    }
    scan.dropDir();
    index.save();
}
