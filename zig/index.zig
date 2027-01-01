//! Дерево всех папок в плоских массивах и его журнал на диске.
const std = @import("std");
const sys = @import("sys.zig");
const mem = std.mem;
const Kind = sys.Kind;
const Meta = sys.Meta;
const Folder = @import("config.zig").Folder;

pub const nil = std.math.maxInt(u32);

pub const State = enum(u8) {
    absent, // имя встретилось, но в индексе его нет
    live,
    dead, // удалён; хранит версию удаления
    hidden, // закрыт правилами на этой машине: не отправляется и не принимается
    _,
};
pub const Entry = struct {
    // У симлинка size и mtime — длина и место цели в names; у удалённого mtime — время удаления.
    size: u64 = 0,
    mtime: i64 = 0,
    ino: u64 = 0,
    seq: u64 = 0, // 0 — пир уже знает эту версию
    ver: [2]u32 = .{ 0, 0 },
    parent: u32,
    next: u32 = nil,
    child: u32 = nil,
    name: u32,
    wd: i32 = -1,
    need: u32 = 0, // номер в needs плюс один
    mode: u16 = 0,
    name_len: u8,
    kind: Kind = .none,
    state: State = .absent,
    seen: bool = false,
    dirty: bool = false,
    hot: bool = false, // уже отправлен без паузы, следующая правка ждёт тишины

    pub fn isLink(e: *const Entry) bool {
        return e.kind == .link and e.state == .live;
    }
    pub fn isFile(e: *const Entry) bool {
        return e.kind == .file and e.state == .live;
    }
};
/// Запись в том виде, в каком она идёт по сети и в журнал.
pub const Record = struct {
    folder: u16,
    state: State,
    kind: Kind,
    mode: u16,
    size: u64,
    mtime: i64,
    ver: [2]u32,
    seq: u64,
    path: []const u8,
    target: []const u8,

    pub fn meta(r: *const Record) Meta {
        return .{ .size = r.size, .mtime = r.mtime, .mode = r.mode, .kind = r.kind };
    }
};

var gpa: mem.Allocator = undefined;
var entries: sys.Table(Entry) = undefined;
var names: sys.Bytes = undefined; // имена и цели симлинков, каждая строка с нулём на конце
var table: []u32 = &.{};
pub var folders: []Folder = &.{};
pub var last_seq: u64 = 0;

/// Корень папки получает её номер.
pub fn init(allocator: mem.Allocator, all: []Folder) void {
    gpa = allocator;
    folders = all;
    entries = .init(1 << 27);
    names = .init(nil);
    jbuf = .init(1 << 34);
    for (0..all.len) |i| {
        const id = push(@intCast(i), "");
        at(id).kind = .dir;
        at(id).state = .live;
    }
}

pub fn at(id: u32) *Entry {
    return &entries.items[id];
}
/// Записи всех папок без их корней.
pub fn count() u32 {
    return @intCast(entries.items.len);
}
pub fn firstId() u32 {
    return @intCast(folders.len);
}
pub fn isRoot(id: u32) bool {
    return at(id).parent == id;
}
/// Есть ли такое хоть в одном имени: куда быстрее, чем спрашивать каждое.
pub fn namesHave(part: []const u8) bool {
    return mem.find(u8, names.items, part) != null;
}
pub fn nameOf(id: u32) [:0]const u8 {
    const e = at(id);
    return names.items[e.name..][0..e.name_len :0];
}
pub fn targetOf(id: u32) []const u8 {
    const e = at(id);
    return if (e.isLink()) names.items[@intCast(e.mtime)..][0..e.size] else "";
}

/// Дети каталога.
pub fn children(id: u32) Children {
    return .{ .id = at(id).child };
}
pub const Children = struct {
    id: u32,
    pub fn next(c: *Children) ?u32 {
        if (c.id == nil) return null;
        defer c.id = at(c.id).next;
        return c.id;
    }
};

fn addName(name: []const u8) u32 {
    const start: u32 = @intCast(names.items.len);
    names.addSlice(name);
    names.add(0);
    return start;
}

fn push(parent: u32, name: []const u8) u32 {
    const id = count();
    entries.add(.{ .parent = parent, .name = addName(name), .name_len = @intCast(name.len) });
    return id;
}

fn slot(parent: u32, name: []const u8) *u32 {
    var i: usize = @truncate(sys.hash(parent, name));
    while (true) : (i +%= 1) {
        const s = &table[i & table.len - 1];
        if (s.* == nil) return s;
        const e = at(s.*);
        if (e.parent == parent and e.name_len == name.len and mem.eql(u8, nameOf(s.*), name)) return s;
    }
}

/// null, если такого имени ещё не встречалось.
pub fn findChild(parent: u32, name: []const u8) ?u32 {
    if (table.len == 0) return null;
    const id = slot(parent, name).*;
    return if (id == nil) null else id;
}

pub fn intern(parent: u32, name: []const u8) u32 {
    if (entries.items.len * 2 >= table.len) {
        const size = @max(table.len * 2, 1024);
        gpa.free(table);
        table = gpa.alloc(u32, size) catch sys.oom();
        @memset(table, nil);
        for (firstId()..count()) |i| {
            const id: u32 = @intCast(i);
            slot(at(id).parent, nameOf(id)).* = id;
        }
    }
    const s = slot(parent, name);
    if (s.* != nil) return s.*;
    const id = push(parent, name);
    s.* = id;
    at(id).next = at(parent).child;
    at(parent).child = id;
    return id;
}
pub fn internPath(root: u32, path: []const u8) u32 {
    var id = root;
    var parts = mem.splitScalar(u8, path, '/');
    while (parts.next()) |name| id = intern(id, name);
    return id;
}

pub fn rootOf(id: u32) u32 {
    var up = id;
    while (!isRoot(up)) up = at(up).parent;
    return up;
}
pub fn folderOf(id: u32) *Folder {
    return &folders[rootOf(id)];
}

pub const PathBuf = [sys.path_max]u8;
/// Путь от корня папки; в индекс не попадают пути длиннее path_max.
pub fn pathOf(id: u32, out: *PathBuf) [:0]u8 {
    var len: usize = 0;
    var up = id;
    while (!isRoot(up)) : (up = at(up).parent) len += @as(usize, at(up).name_len) + 1;
    if (len > 0) len -= 1;
    out[len] = 0;
    var end = len;
    up = id;
    while (!isRoot(up)) : (up = at(up).parent) {
        const name = nameOf(up);
        @memcpy(out[end - name.len ..][0..name.len], name);
        end -= name.len;
        if (end > 0) {
            end -= 1;
            out[end] = '/';
        }
    }
    return out[0..len :0];
}

pub fn set(id: u32, state: State, m: Meta, target: []const u8) void {
    const e = at(id);
    e.state = state;
    e.kind = m.kind;
    e.mode = m.mode;
    e.size = m.size;
    e.mtime = m.mtime;
    e.ino = m.ino;
    if (e.isLink()) {
        e.size = target.len;
        e.mtime = addName(target);
    }
}

/// То же, что вернёт metaAt, если файл на диске не трогали.
pub fn metaOf(id: u32) Meta {
    const e = at(id);
    const link = e.kind == .link and e.state != .dead;
    return .{
        .size = if (link) 0 else e.size,
        .mtime = if (link) 0 else e.mtime,
        .mode = e.mode & ~@as(u16, sys.swapped | sys.touched),
        .kind = e.kind,
        .ino = if (e.kind == .file) e.ino else 0,
    };
}

pub fn encode(out: *sys.Bytes, id: u32) void {
    const e = at(id);
    const m = metaOf(id);
    var path: PathBuf = undefined;
    sys.put(out, Record{
        .folder = @intCast(rootOf(id)),
        .state = e.state,
        .kind = e.kind,
        .mode = e.mode & ~@as(u16, sys.touched),
        .size = m.size,
        .mtime = m.mtime,
        .ver = e.ver,
        .seq = e.seq,
        .path = pathOf(id, &path),
        .target = targetOf(id),
    });
}

// ---- Журнал ----
// Без fsync: порядок с переименованиями файлов держит сама ФС, она у них общая.

const magic = "mini-sync journal 1\n";
const tombstone = 30 * std.time.s_per_day * sys.second;

const Head = struct { epoch: u64 = 0, rules_hash: u64 = 0 };
pub const Seen = struct { epoch: u64 = 0, seq: u64 = 0 };
const Tag = enum(u8) { head = 'H', seen = 'S', folder = 'F', entry = 'E', _ };

var jpath: [:0]const u8 = "";
var jfd: sys.Fd = -1;
pub var jbuf: sys.Bytes = undefined;
var jsize: usize = 0;
var jbase: usize = 0; // размер после последнего сжатия
/// Чей это индекс и хеш папок и правил, при которых он применялся.
pub var head: Head = .{};
/// Чей индекс и до какого номера уже применён.
pub var seen: Seen = .{};
/// Загрузка системы, при которой журнал пишется.
var boot: u64 = 0;

const Frame = struct { len: u32, sum: u32 };

/// Начинает запись журнала; тело дописывают в jbuf, потом зовут sealed.
fn seal(tag: Tag) usize {
    const start = jbuf.items.len;
    sys.put(&jbuf, .{ Frame{ .len = 0, .sum = 0 }, tag });
    return start;
}
fn sealed(start: usize) void {
    const body = jbuf.items[start + @sizeOf(Frame) ..];
    mem.writeInt(u32, jbuf.items[start..][0..4], @intCast(body.len), .little);
    mem.writeInt(u32, jbuf.items[start + 4 ..][0..4], @truncate(sys.hash(0, body)), .little);
}
fn log(tag: Tag, body: anytype) void {
    const start = seal(tag);
    sys.put(&jbuf, body);
    sealed(start);
}
fn logHead() void {
    log(.head, .{ head, boot });
}
pub fn logEntry(id: u32) void {
    const start = seal(.entry);
    encode(&jbuf, id);
    sys.put(&jbuf, at(id).ino);
    sealed(start);
}

pub fn setSeen(new: Seen) void {
    if (std.meta.eql(new, seen)) return;
    seen = new;
    log(.seen, new);
}

/// При других папках или правилах индекс пира нужен заново: пропущенное раньше не хранится.
pub fn setRulesHash(hash: u64) void {
    if (hash == head.rules_hash) return;
    head.rules_hash = hash;
    logHead();
    setSeen(.{});
}

pub fn save() void {
    if (jbuf.items.len == 0) return;
    // Дальше индекс разошёлся бы с диском.
    sys.writeAll(jfd, jbuf.items) catch |e| cannotWrite(e);
    jsize += jbuf.items.len;
    jbuf.clear();
}
fn cannotWrite(e: sys.Errno) noreturn {
    sys.die("cannot write the journal: {s}", .{sys.reason(e)});
}

fn appendTo(path: [:0]const u8) sys.Fd {
    return sys.openAt(sys.linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o644) catch |e|
        sys.die("{s}: {s}", .{ path, sys.reason(e) });
}

/// acked — до какого номера наш индекс применил пир: старые удаления, о которых он знает, не нужны.
pub fn compact(acked: u64) void {
    const cwd = sys.linux.AT.FDCWD;
    var buf: [2 * sys.path_max]u8 = undefined;
    const tmp = sys.print(&buf, "{s}.new", .{jpath}) catch |e| cannotWrite(e);
    sys.unlink(cwd, tmp) catch {};
    if (jfd >= 0) sys.close(jfd);
    jfd = appendTo(tmp);
    jbuf.items.len = 0;
    jsize = 0;
    jbuf.addSlice(magic);
    logHead();
    log(.seen, seen);
    for (folders) |f| {
        const start = seal(.folder);
        jbuf.addSlice(f.name);
        sealed(start);
    }
    const old = sys.nowNs() - tombstone;
    for (firstId()..count()) |i| {
        const id: u32 = @intCast(i);
        const e = at(id);
        const forget = e.state == .dead and e.mtime < old and e.seq <= acked;
        if ((e.ver[0] != 0 or e.ver[1] != 0) and !forget) logEntry(id);
        if (jbuf.items.len > 1 << 20) save();
    }
    save();
    // Имена всего, что в журнале, должны попасть на диск раньше него: иначе после обрыва пропажа сошла бы за удаление.
    sys.done(sys.linux.syncfs(jfd)) catch |e| cannotWrite(e);
    sys.rename(cwd, tmp, cwd, jpath, .{}) catch |e| cannotWrite(e);
    jbase = jsize;
}

pub fn bloated() bool {
    return jsize > jbase * 2 + (16 << 20);
}

/// Что нашлось в журнале, кроме самих записей.
const Found = struct {
    boot: u64 = 0,
    folders: std.ArrayList(u32) = .empty, // номер папки у того запуска, который его писал, → у нас
    same: bool = true, // номера не изменились
    live: usize = 0, // сколько места занимают записи, которых ещё не было
};

fn replay(c: *sys.Cursor, found: *Found) (error{Torn} || mem.Allocator.Error)!void {
    if (!mem.eql(u8, try c.bytes(magic.len), magic)) return error.Torn;
    while (c.left.len > 0) {
        const frame = try c.take(Frame);
        const body = try c.bytes(frame.len);
        if (body.len == 0 or @as(u32, @truncate(sys.hash(0, body))) != frame.sum) return error.Torn;
        var b: sys.Cursor = .{ .left = body };
        switch (try b.take(Tag)) {
            .head => {
                head = try b.take(Head);
                found.boot = b.take(u64) catch 0;
            },
            .seen => seen = try b.take(Seen),
            .folder => {
                const ours: u32 = for (folders, 0..) |f, i| {
                    if (mem.eql(u8, f.name, b.left)) break @intCast(i);
                } else nil;
                if (ours != found.folders.items.len) found.same = false;
                try found.folders.append(gpa, ours);
            },
            else => {
                const r = try b.take(Record);
                last_seq = @max(last_seq, r.seq);
                if (r.folder >= found.folders.items.len or r.path.len >= sys.path_max) continue;
                const root = found.folders.items[r.folder];
                if (root == nil) continue;
                const id = internPath(root, r.path);
                if (at(id).state == .absent) found.live += body.len;
                var m = r.meta();
                m.ino = b.take(u64) catch 0; // журнал прежних версий кончается раньше
                set(id, r.state, m, r.target);
                at(id).ver = r.ver;
                at(id).seq = r.seq;
            },
        }
    }
}

pub fn openJournal(path: [:0]const u8) void {
    jpath = path;
    var data: sys.Bytes = .init(1 << 34);
    sys.readFile("/proc/sys/kernel/random/boot_id", &data) catch {};
    boot = sys.hash(0, data.items);
    data.items.len = 0;
    sys.readFile(path, &data) catch {};
    var found: Found = .{};
    defer found.folders.deinit(gpa);
    var c: sys.Cursor = .{ .left = data.items };
    var torn = false;
    replay(&c, &found) catch |e| switch (e) {
        error.Torn => torn = true,
        error.OutOfMemory => sys.oom(),
    };
    jsize = data.items.len;
    jbase = jsize;
    data.deinit();
    // Обрыв питания мог забрать хвост журнала: номера пошли бы заново, а пир такие уже видел.
    if (found.boot != boot) head.epoch = @bitCast(sys.nowNs());
    // Номера папок и обрыв в хвосте чинит перезапись, дописывать поверх нельзя.
    if (torn or !found.same or found.folders.items.len != folders.len or found.live * 2 < jsize) compact(0) else jfd = appendTo(path);
    if (found.boot != boot) logHead();
}
