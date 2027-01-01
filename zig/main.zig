//! mini-sync: один поток, poll на события ФС, пира и управляющий сокет.
const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const config = @import("config.zig");
const check = @import("check.zig").check;
const index = @import("index.zig");
const scan = @import("scan.zig");
const pull = @import("pull.zig");
const net = @import("net.zig");
const time = @import("time.zig");
const linux = sys.linux;
const SOCK = linux.SOCK;
const POLL = linux.POLL;
const mem = std.mem;
const at = index.at;
const cwd = linux.AT.FDCWD;

const debug = builtin.mode == .debug;
pub const std_options: std.Options = .{ .enable_segfault_handler = debug, .signal_stack_size = null };
pub const panic = std.debug.FullPanic(if (debug) std.debug.defaultPanic else panicked);
fn panicked(what: []const u8, _: ?usize) noreturn {
    sys.die("panic: {s}", .{what});
}

const settle = 1000;
const settle_max = 10_000;
/// Очередь inotify читается не чаще: ядро склеивает повторы, пока её не читают. После затишья шаг растёт от нуля.
const events_every = 250;
const reconnect = 15_000;
const tick_every = 60_000;
const rescan_every = 3_600_000;
const cleanup_every = 86_400_000;

const gpa = std.heap.page_allocator;
var process: std.process.Init.Minimal = undefined;
var file: [:0]const u8 = "";
/// Чем нехорош нынешний файл настройки.
var config_err: []const u8 = "";

fn putStatus(out: *std.Io.Writer) (mem.Allocator.Error || std.Io.Writer.Error)!void {
    const online = if (!scan.greeted) "offline" else if (net.allSent()) "online" else "syncing";
    const watches = scan.wds.items.len - mem.countScalar(u32, scan.wds.items, index.nil);
    try out.print("peer={s} watches={d} pending={d}\n", .{ online, watches, scan.dirty.items.len });
    if (config_err.len > 0) try out.print("    previous config stays in force: {s}\n", .{config_err});
    if (scan.watch_err) |e| try out.print("    inotify: {s}\n", .{sys.reason(e)});

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const Row = struct { files: u32 = 0, need: u32 = 0, errors: u32 = 0, conflicts: u32 = 0 };
    const rows = try arena.allocator().alloc(Row, index.folders.len);
    @memset(rows, .{});
    var copies: std.ArrayList(u32) = .empty;
    const mark = ".sync-conflict-";
    const conflicts = index.namesHave(mark);
    // Соседи обычно из одного каталога.
    var up: u32 = index.nil;
    var f: u32 = 0;
    for (index.firstId()..index.count()) |i| {
        const id: u32 = @intCast(i);
        const e = at(id);
        if (e.state != .live or e.kind == .dir) continue;
        if (e.parent != up) {
            up = e.parent;
            f = index.rootOf(id);
        }
        rows[f].files += 1;
        if (!conflicts or mem.find(u8, index.nameOf(id), mark) == null) continue;
        rows[f].conflicts += 1;
        try copies.append(arena.allocator(), id);
    }
    for (pull.needs.items) |*d| {
        if (d.st == .done) continue;
        const row = &rows[index.rootOf(d.id)];
        row.need += 1;
        if (d.st == .failed) row.errors += 1;
    }
    var path: index.PathBuf = undefined;
    for (index.folders, rows, 0..) |folder, row, root| {
        try out.print("{s:<32} {s:<10} files={d:<7} need={d:<5} errors={d}", .{ config.show(folder.name), if (folder.stopped == null) "ok" else "stopped", row.files, row.need, row.errors });
        if (row.conflicts > 0) try out.print("  conflicts={d} ⚠ RESOLVE", .{row.conflicts});
        try out.writeByte('\n');
        if (folder.stopped) |why| try out.print("    {s}\n", .{why});
        for (copies.items) |id| {
            if (index.rootOf(id) == root) try out.print("    {s}\n", .{index.pathOf(id, &path)});
        }
        for (pull.needs.items) |*d| {
            if (d.st == .failed and index.rootOf(d.id) == root) try out.print("    {s}: {s}\n", .{ index.pathOf(d.id, &path), sys.reason(d.err) });
        }
    }
}

fn putList(out: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    var path: index.PathBuf = undefined;
    for (index.firstId()..index.count()) |i| {
        const id: u32 = @intCast(i);
        if (at(id).state != .live or !mem.eql(u8, index.folderOf(id).name, name)) continue;
        try out.print("{s}{s}\n", .{ index.pathOf(id, &path), if (at(id).kind == .dir) "/" else "" });
    }
}

fn control(fd: sys.Fd) void {
    defer sys.close(fd);
    const wait: linux.timeval = .{ .sec = 1, .usec = 0 };
    for ([_]u32{ linux.SO.RCVTIMEO, linux.SO.SNDTIMEO }) |side| _ = linux.setsockopt(fd, linux.SOL.SOCKET, side, mem.asBytes(&wait), @sizeOf(linux.timeval));
    var buf: [1023]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len and mem.findScalar(u8, buf[0..len], '\n') == null) {
        const n = sys.read(fd, buf[len..]) catch break;
        if (n == 0) break;
        len += n;
    }
    const line = mem.sliceTo(buf[0..len], '\n');
    const cmd, const arg = mem.cutScalar(u8, line, ' ') orelse .{ line, null };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    answer(&out.writer, cmd, arg) catch sys.oom();
    sys.writeAll(fd, out.written()) catch {};
}
fn answer(out: *std.Io.Writer, cmd: []const u8, arg: ?[]const u8) !void {
    if (mem.eql(u8, cmd, "status")) return putStatus(out);
    if (mem.eql(u8, cmd, "rescan")) {
        scan.rescan = true;
        return out.writeAll("ok\n");
    }
    if (mem.eql(u8, cmd, "list")) if (arg) |name| return putList(out, name);
    try out.writeAll("?\n");
}

const Version = struct {
    key: u64,
    time: i64,
    name: [:0]const u8,

    fn before(_: void, a: Version, b: Version) bool {
        return if (a.key != b.key) a.key < b.key else a.time < b.time;
    }
};

/// Прореживает архив: первый час — по версии на 30 с, сутки — на час, месяц — на день, старше — ничего.
fn cleanVersions(dir: [:0]const u8) mem.Allocator.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fd = sys.openDir(dir) catch return;
    defer sys.close(fd);
    var versions: std.ArrayList(Version) = .empty;
    for (try sys.sortedNames(arena, dir)) |one| {
        if (one.dir) {
            try cleanVersions(try mem.concatWithSentinel(arena, u8, &.{ dir, "/", one.name }, 0));
            sys.rmdir(fd, one.name) catch {};
            continue;
        }
        const base, const tag = mem.cutScalarLast(u8, one.name, '~') orelse continue;
        if (tag.len < 15) continue;
        const when = time.parseStamp(tag[0..15]) orelse continue;
        try versions.append(arena, .{ .key = sys.hash(sys.hash(0, base), tag[15..]), .time = when, .name = one.name });
    }
    mem.sortUnstable(Version, versions.items, {}, Version.before);
    const now = @divFloor(sys.nowNs(), sys.second);
    var kept: ?Version = null;
    for (versions.items) |v| {
        const age = now - v.time;
        const step: i64 = if (age < 3600) 30 else if (age < 86400) 3600 else 86400;
        const crowded = if (kept) |k| k.key == v.key and v.time - k.time < step else false;
        if (age > 30 * 86400 or crowded) sys.unlink(fd, v.name) catch {} else kept = v;
    }
}

/// Начинает заново с новой настройкой; негодная не меняет ничего.
fn reload() void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var err: []const u8 = "";
    if (config.draft(arena.allocator(), file, net.cfg.us.name, &err)) |new| {
        if (new.hash != net.cfg.hash) {
            net.disconnect(error.NewConfig, true);
            index.save();
            restart();
        }
    } else |e| if (e == error.OutOfMemory) sys.oom();
    if (mem.eql(u8, err, config_err)) return;
    if (err.len > 0) sys.say("previous config stays in force: {s}", .{err});
    gpa.free(config_err);
    config_err = gpa.dupe(u8, err) catch sys.oom();
}
/// Ищет себя в PATH, как оболочка.
fn restart() noreturn {
    const argv = process.args.vector;
    const name = mem.span(argv[0]);
    const env = process.environ.block.slice.ptr;
    // Ядро кладёт за аргументами нуль.
    const args: [*:null]const ?[*:0]const u8 = @ptrCast(argv.ptr);
    var why = sys.done(linux.execve(name, args, env));
    if (mem.findScalar(u8, name, '/') == null) {
        var buf: [sys.path_max]u8 = undefined;
        var dirs = mem.splitScalar(u8, process.environ.getPosix("PATH") orelse "", ':');
        while (dirs.next()) |dir| why = sys.done(linux.execve(sys.print(&buf, "{s}/{s}", .{ dir, name }) catch continue, args, env));
    }
    sys.die("restart: {s}", .{if (why) "" else |e| sys.reason(e)});
}

fn unixAddr() linux.sockaddr.un {
    var a: linux.sockaddr.un = .{ .path = @splat(0) };
    _ = sys.print(&a.path, "{s}/sock", .{config.state_dir}) catch sys.die("{s}: path is too long for a socket", .{config.state_dir});
    return a;
}
fn socket(family: u32, flags: u32) sys.Errno!sys.Fd {
    return @intCast(try sys.check(linux.socket(family, SOCK.STREAM | SOCK.CLOEXEC | flags, 0)));
}

fn askDaemon(cmd: []const u8, arg: ?[]const u8) !void {
    const a = unixAddr();
    const fd = try socket(linux.AF.UNIX, 0);
    sys.done(linux.connect(fd, &a, @sizeOf(@TypeOf(a)))) catch |e| sys.die("daemon does not respond: {s}", .{sys.reason(e)});
    var line: [2 * sys.path_max]u8 = undefined;
    try sys.writeAll(fd, try sys.print(&line, "{s}{s}{s}\n", .{ cmd, if (arg == null) "" else " ", arg orelse "" }));
    while (true) {
        const n = try sys.read(fd, &sys.scratch);
        if (n == 0) return;
        try sys.writeAll(1, sys.scratch[0..n]);
    }
}

fn dial() void {
    const fd = socket(linux.AF.INET, SOCK.NONBLOCK) catch return;
    net.tune(fd);
    const addr = &net.cfg.peer.addr;
    sys.done(linux.connect(fd, addr, @sizeOf(@TypeOf(addr.*)))) catch |e| if (e != error.INPROGRESS) return sys.close(fd);
    net.peer.fd = fd;
}

fn onSocket(events: i16) sys.Fail!void {
    if (net.peer.connected) return if (events & ~@as(i16, POLL.OUT) != 0) net.receiveAll();
    var e: i32 = 0;
    var len: linux.socklen_t = @sizeOf(i32);
    try sys.done(linux.getsockopt(net.peer.fd, linux.SOL.SOCKET, linux.SO.ERROR, mem.asBytes(&e), &len));
    try sys.done(@bitCast(-@as(isize, e)));
    net.greet();
}

fn acceptPeer(listener: sys.Fd) void {
    while (true) {
        var a: linux.sockaddr.in = undefined;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        const fd: sys.Fd = @intCast(sys.check(linux.accept4(listener, @ptrCast(&a), &len, SOCK.NONBLOCK | SOCK.CLOEXEC)) catch return);
        const peer = &net.peer;
        // Встречные вызовы: обе стороны должны оставить один и тот же, звонок старшего по имени.
        const crossed = scan.me == 1 and peer.connected and !scan.greeted and !peer.incoming;
        if (a.addr != net.cfg.peer.addr.addr or crossed) {
            sys.close(fd);
            continue;
        }
        // Старое соединение могло остаться от уснувшего ноутбука.
        net.disconnect(error.Closed, true);
        net.tune(fd);
        peer.fd = fd;
        peer.incoming = true;
        net.greet();
    }
}

fn listen(fd: sys.Fd, addr: anytype) sys.Errno!void {
    try sys.done(linux.bind(fd, @ptrCast(addr), @sizeOf(@TypeOf(addr.*))));
    try sys.done(linux.listen(fd, 8));
}
fn startListening() sys.Errno!sys.Fd {
    const fd = try socket(linux.AF.INET, SOCK.NONBLOCK);
    errdefer sys.close(fd);
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, mem.asBytes(&@as(i32, 1)), 4);
    try listen(fd, &net.cfg.us.addr);
    return fd;
}

/// Следит за каталогом файла настройки; отдельно, потому что он может быть и синхронизируемым.
fn watchConfig() sys.Errno!sys.Fd {
    const IN = linux.IN;
    var real: [sys.path_max]u8 = undefined;
    var dir: [sys.path_max + 2]u8 = undefined;
    const path = sys.realPath(file, &real);
    const end = if (mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else 0;
    const fd: sys.Fd = @intCast(try sys.check(linux.inotify_init1(IN.NONBLOCK | IN.CLOEXEC)));
    sys.done(linux.inotify_add_watch(fd, try sys.print(&dir, "{s}.", .{path[0..end]}), IN.CLOSE_WRITE | IN.MOVED_TO)) catch {};
    return fd;
}

/// Готов к чтению, когда машина проснулась или часы перевели.
fn watchWakes() sys.Errno!sys.Fd {
    const fd: sys.Fd = @intCast(try sys.check(linux.timerfd_create(.REALTIME, .{ .NONBLOCK = true, .CLOEXEC = true })));
    const never: linux.itimerspec = .{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = .{ .sec = 1 << 33, .nsec = 0 } };
    try sys.done(linux.timerfd_settime(fd, .{ .ABSTIME = true, .CANCEL_ON_SET = true }, &never, null));
    return fd;
}

fn settled() ?i64 {
    return @min(scan.last_event + settle, (scan.first_event orelse return null) + settle_max);
}

fn run(ctl: sys.Fd) !noreturn {
    const config_ino = try watchConfig();
    const waker = try watchWakes();
    var listener: sys.Fd = -1;
    var sum: u64 = 0;
    for (index.folders) |f| sum = f.rules.sum(sys.hash(sum, f.name));
    index.setRulesHash(sum);
    scan.scanAll();
    const begun = sys.monoMs();
    var tick = begun + tick_every;
    var next_scan = begun + rescan_every;
    var cleanup = begun;
    var next_dial = begun;
    var next_bind = begun;
    var config_due: ?i64 = begun;
    var next_events = begun;
    var pace: i64 = 0;
    // Разные сроки, чтобы встречные вызовы не сталкивались раз за разом.
    const first_redial: i64 = if (scan.me == 1) 1000 else 2000;
    var redial = first_redial;
    const peer = &net.peer;
    while (true) {
        const now = sys.monoMs();
        // Адрес может появиться позже программы: сеть при включении поднимается не сразу.
        if (listener < 0 and now >= next_bind) {
            next_bind = now + reconnect;
            listener = startListening() catch -1;
        }
        if (now >= tick) {
            tick = now + tick_every;
            for (index.folders) |*f| {
                if (f.stopped != null) scan.rescan = true;
                f.stopped = null;
            }
            pull.retryFailed();
            scan.rest();
            pull.rest();
            net.rest();
            index.jbuf.rest();
            sys.giveBack(&sys.scratch);
        }
        if (now >= next_scan or scan.rescan) {
            next_scan = now + rescan_every;
            scan.scanAll();
        }
        if (now >= cleanup) {
            cleanup = now + cleanup_every;
            cleanVersions(config.versions_dir) catch sys.oom();
        }
        if (config_due) |due| if (now >= due) {
            config_due = null;
            reload();
        };
        if (scan.quick.items.len > 0) scan.flushQuick();
        if (settled()) |due| if (now >= due) {
            scan.flushDirty();
            pull.retryFailed();
        };
        if (peer.fd < 0 and now >= next_dial) {
            next_dial = now + reconnect;
            dial();
        }
        if (scan.greeted) {
            pull.pull();
            net.feed();
        }
        if (peer.connected and net.queued() > 0) net.sendAll() catch |e| net.disconnect(e, true);

        var due = @min(tick, next_scan, cleanup);
        if (settled()) |t| due = @min(due, t);
        if (peer.fd < 0) due = @min(due, next_dial);
        if (listener < 0) due = @min(due, next_bind);
        if (config_due) |t| due = @min(due, t);
        if (pull.nextCommit()) |t| due = @min(due, t);
        const calm = now >= next_events;
        if (!calm) due = @min(due, next_events);
        // Буфер ушёл весь, а слать ещё есть что: сокет об этом не разбудит.
        if (scan.rescan or scan.greeted and net.queued() == 0 and net.moreToSend()) due = now;
        const peer_events: i16 = if (!peer.connected) POLL.OUT else if (net.queued() > 0) POLL.IN | POLL.OUT else POLL.IN;
        var fds = [_]linux.pollfd{
            .{ .fd = if (calm) scan.ino else -1, .events = POLL.IN, .revents = 0 },
            .{ .fd = ctl, .events = POLL.IN, .revents = 0 },
            .{ .fd = listener, .events = POLL.IN, .revents = 0 },
            .{ .fd = peer.fd, .events = peer_events, .revents = 0 },
            .{ .fd = config_ino, .events = POLL.IN, .revents = 0 },
            .{ .fd = waker, .events = POLL.IN, .revents = 0 },
        };
        _ = linux.poll(&fds, fds.len, @intCast(@max(due - sys.monoMs(), 0)));

        if (fds[5].revents != 0) {
            if (sys.read(waker, &sys.scratch)) |_| {} else |_| {}
            // Во сне часы соединения стоят: сам ноутбук ещё долго считал бы его живым.
            net.disconnect(error.Woke, true);
            next_dial = sys.monoMs();
            redial = first_redial;
            continue;
        }
        if (fds[0].revents != 0) {
            scan.readEvents();
            const t = sys.monoMs();
            pace = if (t > next_events + events_every) 0 else @min(pace * 2 + 1, events_every);
            next_events = t + pace;
        }
        if (fds[4].revents != 0) {
            while (sys.read(config_ino, &sys.scratch)) |_| {} else |_| {}
            config_due = sys.monoMs() + settle;
        }
        if (fds[1].revents != 0) {
            if (sys.check(linux.accept4(ctl, null, null, SOCK.CLOEXEC))) |fd| control(@intCast(fd)) else |_| {}
        }
        if (fds[3].revents != 0) onSocket(fds[3].revents) catch |e| {
            if (scan.greeted or peer.incoming) redial = first_redial;
            next_dial = sys.monoMs() + redial;
            redial = @min(redial * 2, reconnect);
            net.disconnect(e, true);
        };
        if (fds[2].revents != 0) acceptPeer(listener);
    }
}

fn makeAll(dir: [:0]const u8) void {
    sys.makeParents(dir);
    sys.mkdir(cwd, dir) catch |e| if (e != error.EXIST) sys.die("{s}: {s}", .{ dir, sys.reason(e) });
}

fn serve(arena: mem.Allocator, name: []const u8) !noreturn {
    const LOCK = std.posix.LOCK;
    const IGN = @as(?linux.Sigaction.handler_fn, @ptrFromInt(1));
    makeAll(config.state_dir);
    makeAll(config.versions_dir);
    const lock = try sys.openAt(cwd, try arena.printSentinel("{s}/lock", .{config.state_dir}, 0), .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o644);
    sys.done(linux.flock(lock, LOCK.EX | LOCK.NB)) catch sys.die("already running", .{});
    // О негодном файле скажет `status`: из-за опечатки синхронизация не встаёт.
    var err: []const u8 = "";
    var old_err: []const u8 = "";
    const cfg = config.load(arena, file, name, &err) catch (config.current(arena, name, &old_err) catch null) orelse sys.die("{s}", .{err});
    // Клиент мог уйти, не дочитав ответ.
    try sys.done(linux.sigaction(.PIPE, &.{ .handler = .{ .handler = IGN }, .mask = mem.zeroes(linux.sigset_t), .flags = 0 }, null));
    const a = unixAddr();
    const path = mem.sliceTo(&a.path, 0);
    sys.unlink(cwd, @ptrCast(&a.path)) catch {};
    const ctl = try socket(linux.AF.UNIX, SOCK.NONBLOCK);
    listen(ctl, &a) catch |e| sys.die("{s}: {s}", .{ path, sys.reason(e) });
    try scan.init(@intFromBool(mem.lessThan(u8, cfg.peer.name, cfg.us.name)));
    pull.init(gpa);
    net.init(cfg);
    index.init(gpa, cfg.folders);
    index.openJournal(try arena.printSentinel("{s}/journal", .{config.state_dir}, 0));
    try run(ctl);
}

fn checkConfig(arena: mem.Allocator, name: []const u8) !void {
    var err: []const u8 = "";
    const old = config.current(arena, name, &err) catch sys.die("{s}", .{err});
    const new = config.draft(arena, file, name, &err) catch sys.die("{s}", .{err});
    var out: std.Io.Writer.Allocating = .init(arena);
    try check(gpa, &out.writer, if (old) |c| c.folders else &.{}, new.folders);
    try sys.writeAll(1, out.written());
}

pub fn main(init: std.process.Init.Minimal) u8 {
    process = init;
    return start() catch |e| switch (e) {
        error.OutOfMemory => sys.oom(),
        else => |bad| sys.die("{s}", .{sys.reason(@errorCast(bad))}),
    };
}
fn start() !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    const arena = arena_state.allocator();
    time.environ = process.environ;
    try config.initDirs(arena, process.environ);
    file = try arena.printSentinel("{s}/.config/mini-sync/config", .{config.home}, 0);
    var host: linux.utsname = undefined;
    try sys.done(linux.uname(&host));
    var name: []const u8 = mem.sliceTo(mem.sliceTo(&host.nodename, 0), '.');
    var args = try process.args.toSlice(arena);
    args = args[@min(args.len, 1)..];
    while (args.len > 1) : (args = args[2..]) {
        if (mem.eql(u8, args[0], "-c")) file = args[1] else if (mem.eql(u8, args[0], "-n")) name = args[1] else break;
    }
    const cmd = if (args.len > 0) args[0] else "";
    if (args.len == 1 and mem.eql(u8, cmd, "check")) {
        try checkConfig(arena, name);
    } else if (args.len == 1 and (mem.eql(u8, cmd, "status") or mem.eql(u8, cmd, "rescan"))) {
        try askDaemon(cmd, null);
    } else if (args.len == 2 and mem.eql(u8, cmd, "list")) {
        // Оболочка раскрывает `~/` сама.
        const folder = mem.trimEnd(u8, args[1], "/");
        try askDaemon(cmd, if (mem.eql(u8, folder, config.home)) "" else config.below(config.home, folder) orelse folder);
    } else if (args.len == 1 and mem.eql(u8, cmd, "run")) {
        try serve(arena, name);
    } else {
        sys.say("mini-sync [-c FILE] [-n HOSTNAME] run | check | status | list FOLDER | rescan", .{});
        return 2;
    }
    return 0;
}
