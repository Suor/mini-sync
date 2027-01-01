//! Локальные изменения: события inotify и сверка каталогов с индексом.
const std = @import("std");
const sys = @import("sys.zig");
const index = @import("index.zig");
const config = @import("config.zig");
const rules = @import("rules.zig");
const linux = sys.linux;
const IN = linux.IN;
const mem = std.mem;
const at = index.at;
const nil = index.nil;
const Folder = config.Folder;
const Gate = rules.Gate;

/// Какая из двух версий наша; у пира наоборот.
pub var me: u1 = 0;
pub var ino: sys.Fd = -1;
pub var watch_err: ?sys.Errno = null;
/// Каталог по номеру наблюдения.
pub var wds: sys.Table(u32) = undefined;
pub var dirty: sys.Table(u32) = undefined;
var spare: sys.Table(u32) = undefined; // пока разбирается один список, новое копится в другом
pub var quick: sys.Table(u32) = undefined; // файлы, дописанные до конца: уходят без паузы
pub var first_event: ?i64 = null;
pub var last_event: i64 = 0;
pub var rescan = false;
/// Пир поздоровался, изменения копятся для него в changed.
pub var greeted = false;
var starting = true;
/// Что объявить пиру, по порядку.
pub var changed: sys.Table(u32) = undefined;

const Sub = struct { id: u32, gate: Gate };
/// Общие для всей рекурсии: у каждого уровня свой хвост.
var subs: sys.Table(Sub) = undefined;
var path_buf: index.PathBuf = undefined;

pub fn init(ours: u1) sys.Errno!void {
    me = ours;
    ino = @intCast(try sys.check(linux.inotify_init1(IN.NONBLOCK | IN.CLOEXEC)));
    inline for (.{ &wds, &dirty, &spare, &quick }) |list| list.* = .init(1 << 30);
    changed = .init(1 << 32);
    subs = .init(1 << 29);
}

pub fn isTemp(name: []const u8) bool {
    return mem.startsWith(u8, name, ".mini-sync.") or
        mem.endsWith(u8, name, ".tmp") and (mem.startsWith(u8, name, ".syncthing.") or mem.startsWith(u8, name, "~syncthing~"));
}

pub fn announce(id: u32) void {
    index.last_seq += 1;
    at(id).seq = index.last_seq;
    if (greeted) changed.add(id);
    index.logEntry(id);
}
pub fn bump(id: u32) void {
    const v = &at(id).ver[me];
    v.* = @max(sys.nowSecs(), v.* +% 1);
    announce(id);
}

fn watch(id: u32, dir: sys.Fd) void {
    // Через открытый каталог, а не по пути: наблюдение встаёт ровно на тот inode, который читаем.
    var link: [32]u8 = undefined;
    const mask = IN.MODIFY | IN.CLOSE_WRITE | IN.ATTRIB | IN.CREATE | IN.DELETE | IN.MOVED_FROM | IN.MOVED_TO | IN.MOVE_SELF | IN.EXCL_UNLINK | IN.ONLYDIR;
    const wd = sys.check(linux.inotify_add_watch(ino, sys.procFd(&link, dir), mask)) catch |e| {
        watch_err = e;
        return;
    };
    while (wds.items.len <= wd) wds.add(nil);
    const old = wds.items[wd];
    if (old != nil and old != id) at(old).wd = -1;
    wds.items[wd] = id;
    at(id).wd = @intCast(wd);
}

/// Снимает наблюдение со всего поддерева: уехавший каталог сохраняет старые wd.
fn unwatch(id: u32) void {
    const wd = at(id).wd;
    at(id).wd = -1;
    if (wd >= 0 and wds.items[@intCast(wd)] == id) {
        wds.items[@intCast(wd)] = nil;
        _ = linux.inotify_rm_watch(ino, wd);
    }
    var kids = index.children(id);
    while (kids.next()) |kid| if (at(kid).kind == .dir) unwatch(kid);
}

fn buryChildren(id: u32) void {
    var kids = index.children(id);
    while (kids.next()) |kid| bury(kid);
}
fn bury(id: u32) void {
    const e = at(id);
    if (e.state == .live) {
        e.state = .dead;
        e.size = 0;
        e.mtime = sys.nowNs();
        bump(id);
    }
    if (e.wd >= 0) unwatch(id);
    buryChildren(id);
}

fn hide(id: u32) void {
    if (at(id).state == .live) {
        at(id).state = .hidden;
        index.logEntry(id);
    }
    unwatch(id);
    var kids = index.children(id);
    while (kids.next()) |kid| hide(kid);
}

fn revive(from: u32) void {
    var id = from;
    while (at(id).state == .dead) : (id = at(id).parent) {
        index.set(id, .live, .{ .mode = at(id).mode, .kind = .dir }, "");
        bump(id);
    }
}

fn observe(id: u32, seen: sys.Meta, dir: sys.Fd, name: [:0]const u8) void {
    const e = at(id);
    var m = seen;
    if (m.kind == .dir and e.kind == .dir and e.state == .dead) {
        // Удалённый пиром каталог остаётся на диске из-за игнорируемого внутри; оживит его только новое содержимое.
        e.mode = m.mode;
        return;
    }
    var buf: index.PathBuf = undefined;
    const target: []const u8 = if (m.kind == .link) sys.readLink(dir, name, &buf) catch "" else "";
    if (e.state == .live) {
        var was = index.metaOf(id);
        const new = was.ino == 0 and m.ino != 0;
        if (new) was.ino = m.ino;
        // Время ядро меняет раньше данных: прочитанное между ними — ещё старое.
        if (e.mode & sys.touched == 0 and was.eql(m) and mem.eql(u8, index.targetOf(id), target)) {
            if (new) {
                e.ino = m.ino;
                index.logEntry(id);
            }
            return;
        }
        // Время вернули назад: под ним у пира ещё прежнее содержимое.
        const back = m.mtime < was.mtime;
        const same = was.size == m.size and was.mtime == m.mtime;
        if (m.kind == .file and (back or same and (was.ino != m.ino or e.mode & (sys.swapped | sys.touched) != 0))) m.mode |= sys.swapped;
        if (e.kind == .dir and m.kind != .dir) {
            buryChildren(id);
            unwatch(id);
        }
    }
    index.set(id, .live, m, target);
    bump(id);
}

/// Дописывает имя к каталогу, путь которого — первые base байт path_buf; null — путь слишком длинный.
fn enter(base: usize, name: []const u8) ?[]const u8 {
    if (base + name.len + 2 > path_buf.len) return null;
    var len = base;
    if (len > 0) {
        path_buf[len] = '/';
        len += 1;
    }
    @memcpy(path_buf[len..][0..name.len], name);
    return path_buf[0 .. len + name.len];
}

fn hasLiveChild(id: u32) bool {
    var kids = index.children(id);
    while (kids.next()) |kid| if (at(kid).state == .live) return true;
    return false;
}

/// Разбирает одно имя каталога, подкаталоги складывает в subs.
fn scanName(r: rules.Rules, id: u32, dir: sys.Fd, one: sys.Name, path: []const u8, up: Gate) void {
    const gate = r.step(up, path, one.dir);
    if (gate == .shut) {
        if (index.findChild(id, one.name)) |known| hide(known);
        return;
    }
    const m = sys.metaAt(dir, one.name) catch return;
    if (m.kind == .other) return;
    const kid = index.intern(id, one.name);
    at(kid).seen = true;
    observe(kid, m, dir, one.name);
    if (m.kind == .dir) subs.add(.{ .id = kid, .gate = gate });
}

/// Сверяет каталог, путь которого — первые base байт path_buf; вниз идёт при full и туда, где ещё нет наблюдения.
fn scanDir(f: *Folder, id: u32, dir: sys.Fd, base: usize, up: Gate, full: bool) sys.Errno!void {
    // Наблюдение раньше чтения, иначе созданное между ними потеряется.
    watch(id, dir);
    const mark = subs.items.len;
    defer subs.items.len = mark;
    var empty = true;
    var names: sys.Names = .{ .fd = dir };
    while (try names.next()) |one| {
        empty = false;
        if (isTemp(one.name)) {
            if (starting and mem.startsWith(u8, one.name, ".mini-sync.")) sys.unlink(dir, one.name) catch {};
        } else if (enter(base, one.name)) |path| {
            scanName(f.rules, id, dir, one, path, up);
        }
    }
    var kids = index.children(id);
    while (kids.next()) |kid| {
        if (!at(kid).seen) bury(kid);
        at(kid).seen = false;
    }
    const end = subs.items.len;
    for (mark..end) |i| {
        const s = subs.items[i];
        if (!full and at(s.id).wd >= 0) continue;
        const name = index.nameOf(s.id);
        const sub = sys.openAt(dir, name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch continue;
        defer sys.close(sub);
        // Удалён посреди обхода: об этом скажет событие от родителя.
        scanDir(f, s.id, sub, enter(base, name).?.len, s.gate, full) catch |e| if (e != error.NOENT) {
            f.stopped = sys.reason(e);
        };
    }
    // Порциями, пока они в кэше: иначе журнал всей папки копился бы в памяти.
    if (index.jbuf.items.len > 64 << 10) index.save();
    if (at(id).state == .dead and (empty or hasLiveChild(id))) revive(id);
}

fn openId(id: u32) sys.Errno!sys.Fd {
    var rel: index.PathBuf = undefined;
    return sys.openUnder(index.folderOf(id).root, index.pathOf(id, &rel));
}

var open_dir: ?struct { id: u32, fd: sys.Fd } = null;

pub fn dropDir() void {
    if (open_dir) |d| sys.close(d.fd);
    open_dir = null;
}

/// Каталог, в котором лежит id; подряд идущие соседи открывают его один раз. Живёт до следующего вызова.
pub fn parentDir(id: u32, how: enum { create, existing }) sys.Errno!sys.Fd {
    const up = at(id).parent;
    if (open_dir) |d| if (d.id == up) return d.fd;
    const fd = openId(up) catch |e| fd: {
        if (e != error.NOENT or how == .existing or index.isRoot(up)) return e;
        const above = try parentDir(up, .create);
        sys.mkdir(above, index.nameOf(up)) catch |bad| if (bad != error.EXIST) return bad;
        break :fd try openId(up);
    };
    dropDir();
    open_dir = .{ .id = up, .fd = fd };
    return fd;
}

fn hasFiles(root: usize) bool {
    for (index.firstId()..index.count()) |i| {
        const id: u32 = @intCast(i);
        if (at(id).state == .live and index.rootOf(id) == root) return true;
    }
    return false;
}

fn isEmpty(dir: [:0]const u8) sys.Errno!bool {
    const fd = try sys.openDir(dir);
    defer sys.close(fd);
    // Двух точек и ещё одного имени достаточно.
    var buf: [400]u8 align(8) = undefined;
    var names: sys.Names = .{ .fd = fd, .buf = &buf };
    return try names.next() == null;
}

/// Почему папку нельзя сверять. Пустой или пропавший корень, в котором были файлы, скорее не подключён, чем очищен.
fn trouble(f: *Folder, root: usize) ?[]const u8 {
    const cwd = linux.AT.FDCWD;
    const empty = isEmpty(f.root) catch |e| empty: {
        if (e != error.NOENT) return sys.reason(e);
        if (hasFiles(root)) return "folder disappeared";
        sys.makeParents(f.root);
        sys.mkdir(cwd, f.root) catch |bad| return if (bad == error.NOENT) "folder disappeared" else sys.reason(bad);
        break :empty true;
    };
    if (empty and hasFiles(root)) return "folder became empty: not telling the peer to delete everything";
    // Переименование в архив, syncfs пачки и порядок записи журнала верны в пределах одной ФС.
    const apart = "not on the same filesystem as old versions";
    const here = sys.stat(cwd, f.root, 0) catch return apart;
    const versions = sys.stat(cwd, config.versions_dir, 0) catch return apart;
    return if (here.dev_major != versions.dev_major or here.dev_minor != versions.dev_minor) apart else null;
}
fn alive(f: *Folder, root: usize) bool {
    if (f.stopped == null) f.stopped = trouble(f, root);
    return f.stopped == null;
}

pub fn rest() void {
    inline for (.{ &subs, &dirty, &spare, &quick }) |list| list.rest();
}

pub fn scanAll() void {
    for (index.folders, 0..) |*f, i| {
        if (!alive(f, i)) continue;
        const root: u32 = @intCast(i);
        scanRoot(f, root) catch |e| {
            f.stopped = sys.reason(e);
        };
    }
    rescan = false;
    starting = false;
    index.save();
}
fn scanRoot(f: *Folder, root: u32) sys.Errno!void {
    const dir = try openId(root);
    defer sys.close(dir);
    try scanDir(f, root, dir, 0, .open, true);
}

pub fn markDirty(id: u32) void {
    last_event = sys.monoMs();
    if (first_event == null) first_event = last_event;
    if (at(id).dirty) return;
    at(id).dirty = true;
    dirty.add(id);
}

/// Там важен порядок: ссылка не должна обогнать объекты, на которые указывает.
pub fn inGit(id: u32) bool {
    var up = id;
    while (!index.isRoot(up)) {
        up = at(up).parent;
        if (mem.endsWith(u8, index.nameOf(up), ".git")) return true;
    }
    return false;
}

fn hurry(id: u32) void {
    if (inGit(id)) return;
    markDirty(id);
    if (at(id).hot) return;
    at(id).hot = true;
    quick.add(id);
}

fn onEvent(ev: *const linux.inotify_event) void {
    if (ev.mask & IN.Q_OVERFLOW != 0) {
        rescan = true;
        return;
    }
    if (ev.wd < 0 or ev.wd >= wds.items.len) return;
    const id = wds.items[@intCast(ev.wd)];
    if (id == nil) return;
    if (ev.mask & IN.IGNORED != 0) {
        wds.items[@intCast(ev.wd)] = nil;
        at(id).wd = -1;
        return markDirty(at(id).parent);
    }
    if (ev.mask & IN.MOVE_SELF != 0 and index.isRoot(id)) {
        unwatch(id);
        return markDirty(id);
    }
    const name = ev.getName() orelse return;
    if (name.len == 0 or isTemp(name)) return;
    const is_dir = ev.mask & IN.ISDIR != 0;
    const closed = !is_dir and ev.mask & IN.CLOSE_WRITE != 0;
    if (index.findChild(id, name)) |known| {
        if (is_dir and ev.mask & IN.MOVED_FROM != 0) unwatch(known);
        if (!is_dir and at(known).state == .live) {
            markDirty(known);
            if (ev.mask & IN.MODIFY != 0) at(known).mode |= sys.touched;
            if (closed or ev.mask & IN.MOVED_TO != 0) hurry(known);
            return;
        }
    } else if (ev.mask & (IN.DELETE | IN.MOVED_FROM) != 0) {
        return;
    }
    const path = enter(index.pathOf(id, &path_buf).len, name) orelse return;
    if (index.folderOf(id).rules.gate(path, is_dir) == .shut) return;
    markDirty(id);
    // Новое имя ждёт удаления старого: вместе с ним получатель возьмёт содержимое у себя.
    if (closed) hurry(index.intern(id, name));
}

pub fn readEvents() void {
    while (true) {
        const n = sys.read(ino, &sys.scratch) catch return;
        if (n == 0) return;
        var i: usize = 0;
        while (i < n) {
            const ev: *const linux.inotify_event = @ptrCast(@alignCast(&sys.scratch[i]));
            onEvent(ev);
            i += @sizeOf(linux.inotify_event) + ev.len;
        }
    }
}

/// false — разбираться надо со всем каталогом.
fn scanOne(id: u32) bool {
    const dir = parentDir(id, .existing) catch return false;
    const name = index.nameOf(id);
    const m: sys.Meta = sys.metaAt(dir, name) catch |e| if (e == error.NOENT) .{ .kind = .other } else return false;
    if (m.kind == .dir) return false;
    if (m.kind == .other) {
        bury(id);
    } else {
        observe(id, m, dir, name);
        revive(at(id).parent);
    }
    return true;
}

fn checkFolders() void {
    for (index.folders, 0..) |*f, i| _ = alive(f, i);
}

pub fn flushQuick() void {
    checkFolders();
    // scanOne сюда ничего не добавляет.
    for (quick.items) |id| {
        if (index.folderOf(id).stopped == null and !scanOne(id)) markDirty(at(id).parent);
    }
    quick.clear();
    dropDir();
    index.save();
}

pub fn flushDirty() void {
    first_event = null;
    checkFolders();
    mem.swap(sys.Table(u32), &dirty, &spare);
    for (spare.items) |id| {
        const e = at(id);
        e.dirty = false;
        e.hot = false;
        const f = index.folderOf(id);
        if (f.stopped != null) continue;
        if (e.kind != .dir) {
            if (!scanOne(id)) markDirty(e.parent);
        } else scanAgain(f, id) catch {
            if (!index.isRoot(id) and e.state == .live) markDirty(e.parent);
        };
    }
    spare.clear();
    dropDir();
    index.save();
}
fn scanAgain(f: *Folder, id: u32) sys.Errno!void {
    const dir = try openId(id);
    defer sys.close(dir);
    const path = index.pathOf(id, &path_buf);
    try scanDir(f, id, dir, path.len, f.rules.gate(path, true), false);
}
