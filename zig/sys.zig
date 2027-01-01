//! Вызовы ядра, память, разбор и запись байтов.
const std = @import("std");
const builtin = @import("builtin");
pub const linux = std.os.linux;
const mem = std.mem;
const E = linux.E;
const O = linux.O;
const AT = linux.AT;
pub const Fd = linux.fd_t;

pub const path_max = 4096;
pub const second = std.time.ns_per_s;
/// Содержимое файлов сверяется и передаётся такими кусками.
pub const block = 128 << 10;
/// Общий буфер для чтения; живёт до следующего вызова.
pub var scratch: [block]u8 align(4096) = undefined;

// ---- Ошибки ----

/// Тексты ошибок ядра по их номерам.
const texts = [_][]const u8{
    "Success",                                     "Operation not permitted",                 "No such file or directory",                       "No such process",                               "Interrupted system call",
    "Input/output error",                          "No such device or address",               "Argument list too long",                          "Exec format error",                             "Bad file descriptor",
    "No child processes",                          "Resource temporarily unavailable",        "Cannot allocate memory",                          "Permission denied",                             "Bad address",
    "Block device required",                       "Device or resource busy",                 "File exists",                                     "Invalid cross-device link",                     "No such device",
    "Not a directory",                             "Is a directory",                          "Invalid argument",                                "Too many open files in system",                 "Too many open files",
    "Inappropriate ioctl for device",              "Text file busy",                          "File too large",                                  "No space left on device",                       "Illegal seek",
    "Read-only file system",                       "Too many links",                          "Broken pipe",                                     "Numerical argument out of domain",              "Numerical result out of range",
    "Resource deadlock avoided",                   "File name too long",                      "No locks available",                              "Function not implemented",                      "Directory not empty",
    "Too many levels of symbolic links",           "",                                        "No message of desired type",                      "Identifier removed",                            "Channel number out of range",
    "Level 2 not synchronized",                    "Level 3 halted",                          "Level 3 reset",                                   "Link number out of range",                      "Protocol driver not attached",
    "No CSI structure available",                  "Level 2 halted",                          "Invalid exchange",                                "Invalid request descriptor",                    "Exchange full",
    "No anode",                                    "Invalid request code",                    "Invalid slot",                                    "",                                              "Bad font file format",
    "Device not a stream",                         "No data available",                       "Timer expired",                                   "Out of streams resources",                      "Machine is not on the network",
    "Package not installed",                       "Object is remote",                        "Link has been severed",                           "Advertise error",                               "Srmount error",
    "Communication error on send",                 "Protocol error",                          "Multihop attempted",                              "RFS specific error",                            "Bad message",
    "Value too large for defined data type",       "Name not unique on network",              "File descriptor in bad state",                    "Remote address changed",                        "Can not access a needed shared library",
    "Accessing a corrupted shared library",        ".lib section in a.out corrupted",         "Attempting to link in too many shared libraries", "Cannot exec a shared library directly",         "Invalid or incomplete multibyte or wide character",
    "Interrupted system call should be restarted", "Streams pipe error",                      "Too many users",                                  "Socket operation on non-socket",                "Destination address required",
    "Message too long",                            "Protocol wrong type for socket",          "Protocol not available",                          "Protocol not supported",                        "Socket type not supported",
    "Operation not supported",                     "Protocol family not supported",           "Address family not supported by protocol",        "Address already in use",                        "Cannot assign requested address",
    "Network is down",                             "Network is unreachable",                  "Network dropped connection on reset",             "Software caused connection abort",              "Connection reset by peer",
    "No buffer space available",                   "Transport endpoint is already connected", "Transport endpoint is not connected",             "Cannot send after transport endpoint shutdown", "Too many references: cannot splice",
    "Connection timed out",                        "Connection refused",                      "Host is down",                                    "No route to host",                              "Operation already in progress",
    "Operation now in progress",                   "Stale file handle",                       "Structure needs cleaning",                        "Not a XENIX named type file",                   "No XENIX semaphores available",
    "Is a named type file",                        "Remote I/O error",                        "Disk quota exceeded",                             "No medium found",                               "Wrong medium type",
    "Operation canceled",                          "Required key not available",              "Key has expired",                                 "Key has been revoked",                          "Key was rejected by service",
    "Owner died",                                  "State not recoverable",                   "Operation not possible due to RF-kill",           "Memory page has hardware error",
};

/// Ошибки ядра под их обычными именами.
pub const Errno = set: {
    @setEvalBranchQuota(10_000);
    var all = error{};
    for (@typeInfo(E).@"enum".field_names) |name| all = all || @TypeOf(@field(anyerror, name));
    break :set all;
};
const errors = list: {
    @setEvalBranchQuota(10_000);
    const known = @typeInfo(E).@"enum";
    var all: [texts.len]Errno = @splat(error.INVAL);
    for (known.field_names, known.field_values) |name, number| {
        if (number < all.len) all[number] = @field(anyerror, name);
    }
    break :list all;
};

pub const Fail = error{ Changed, Stopped, Peer, Waiting, Torn, Closed, Wrong, NewConfig, Woke } || Errno;

pub fn reason(e: Fail) []const u8 {
    return switch (e) {
        error.Changed => "changed here",
        error.Stopped => "folder is stopped",
        error.Peer => "is changing at the peer",
        error.Waiting => "waits for its contents to be deleted",
        error.Torn => "corrupted stream",
        error.Closed => "connection closed",
        error.Wrong => "wrong peer or version",
        error.NewConfig => "new config",
        error.Woke => "woke up",
        else => for (errors, texts) |known, text| {
            if (known == e) break text;
        } else "Unknown error",
    };
}

pub fn check(r: usize) Errno!usize {
    const e = @backingInt(linux.errno(r));
    if (e == 0) return r;
    return if (e < errors.len) errors[e] else error.INVAL;
}
pub fn done(r: usize) Errno!void {
    _ = try check(r);
}
/// Для вызовов, которые может прервать и само ядро: сном ноутбука, закрытием io_uring.
fn retry(call: anytype, args: anytype) Errno!usize {
    while (true) return check(@call(.auto, call, args)) catch |e| if (e == error.INTR) continue else e;
}

pub fn say(comptime fmt: []const u8, args: anytype) void {
    var line: [2 * path_max]u8 = undefined;
    var w: std.Io.Writer = .fixed(line[0 .. line.len - 1]);
    w.print(fmt, args) catch {};
    line[w.end] = '\n';
    writeAll(2, line[0 .. w.end + 1]) catch {};
}
pub fn die(comptime fmt: []const u8, args: anytype) noreturn {
    say(fmt, args);
    linux.exit_group(1);
}
pub fn oom() noreturn {
    die("out of memory", .{});
}

// ---- Память ----

pub fn reserve(size: usize) []align(4096) u8 {
    const p = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    _ = check(p) catch oom();
    const all = @as([*]align(4096) u8, @ptrFromInt(p))[0..size];
    // Ядро отдаёт большую страницу целиком, а таблицы заняты далеко не полностью.
    _ = linux.madvise(all.ptr, size, linux.MADV.NOHUGEPAGE);
    return all;
}
/// Возвращает память системе; дальше там нули.
pub fn giveBack(p: []u8) void {
    _ = linux.madvise(p.ptr, p.len, linux.MADV.DONTNEED);
}
/// Большое отдаёт системе, малое оставляет: оно скоро понадобится снова.
pub fn release(used: []u8) void {
    if (used.len > 1 << 20) giveBack(used);
}

/// Растущий массив: адреса зарезервированы сразу, поэтому указатели внутрь не портятся, а память занимает только записанное.
pub fn Table(comptime T: type) type {
    return struct {
        const Self = @This();
        items: []T,
        max: usize,

        pub fn init(max: usize) Self {
            const all: [*]T = @ptrCast(@alignCast(reserve(max * @sizeOf(T)).ptr));
            return .{ .items = all[0..0], .max = max };
        }
        pub fn deinit(t: *Self) void {
            _ = linux.munmap(@ptrCast(t.items.ptr), t.max * @sizeOf(T));
            t.* = undefined;
        }
        /// Место под n элементов в конце; занято оно, только когда прибавят длину.
        pub fn room(t: *Self, n: usize) []T {
            if (n > t.max - t.items.len) die("buffer overflow", .{});
            return t.items.ptr[t.items.len..][0..n];
        }
        pub fn add(t: *Self, item: T) void {
            t.room(1)[0] = item;
            t.items.len += 1;
        }
        pub fn addSlice(t: *Self, items: []const T) void {
            @memcpy(t.room(items.len), items);
            t.items.len += items.len;
        }
        pub fn clear(t: *Self) void {
            release(@ptrCast(t.items));
            t.items.len = 0;
        }
        /// После затишья отдаёт и малое.
        pub fn rest(t: *Self) void {
            if (t.items.len == 0) giveBack(@ptrCast(t.items.ptr[0..t.max]));
        }
    };
}

// ---- Байты сети и журнала ----

pub const Bytes = Table(u8);

/// Пишет поля подряд, младшим байтом вперёд; срез — длина в u16 и байты.
pub fn put(out: *Bytes, value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => out.addSlice(mem.asBytes(&mem.nativeToLittle(T, value))),
        .@"enum" => put(out, @backingInt(value)),
        .bool => put(out, @as(u8, @intFromBool(value))),
        .array => for (value) |one| put(out, one),
        .@"struct" => |s| inline for (s.field_names) |name| put(out, @field(value, name)),
        .pointer => {
            put(out, @as(u16, @intCast(value.len)));
            out.addSlice(value);
        },
        else => comptime unreachable,
    }
}

/// Читает то, что записал put.
pub const Cursor = struct {
    left: []const u8,

    pub fn bytes(c: *Cursor, n: usize) error{Torn}![]const u8 {
        if (n > c.left.len) return error.Torn;
        defer c.left = c.left[n..];
        return c.left[0..n];
    }
    pub fn take(c: *Cursor, comptime T: type) error{Torn}!T {
        switch (@typeInfo(T)) {
            .int => return mem.readInt(T, (try c.bytes(@sizeOf(T)))[0..@sizeOf(T)], .little),
            .@"enum" => return @fromBackingInt(try c.take(std.meta.BackingInt(T))),
            .pointer => return c.bytes(try c.take(u16)),
            .array => |a| {
                var all: T = undefined;
                for (&all) |*one| one.* = try c.take(a.child);
                return all;
            },
            .@"struct" => |s| {
                var all: T = undefined;
                inline for (s.field_names, s.field_types) |name, Field| @field(all, name) = try c.take(Field);
                return all;
            },
            else => comptime unreachable,
        }
    }
};

pub fn hash(seed: u64, data: []const u8) u64 {
    return std.hash.XxHash64.hash(seed, data);
}

// ---- Часы ----

fn clock(id: linux.clockid_t) linux.timespec {
    var t: linux.timespec = undefined;
    _ = linux.clock_gettime(id, &t);
    return t;
}
/// Грубые часы втрое дешевле.
pub fn nowSecs() u32 {
    return @truncate(@as(u64, @bitCast(clock(.REALTIME_COARSE).sec)));
}
pub fn nowNs() i64 {
    const t = clock(.REALTIME);
    return t.sec * second + t.nsec;
}
pub fn monoMs() i64 {
    const t = clock(.MONOTONIC);
    return t.sec * 1000 + @divTrunc(t.nsec, 1_000_000);
}

// ---- Файлы ----

pub const Kind = enum(u8) { none, file, dir, link, other, _ };
/// Бит в mode: содержимое сменилось при тех же размере и mtime, верить им нельзя.
pub const swapped = 0x8000;
/// Писали после последней сверки. Не для пира и не для журнала.
pub const touched = 0x4000;
pub const Meta = struct {
    size: u64 = 0,
    mtime: i64 = 0,
    mode: u16 = 0,
    kind: Kind = .none,
    ino: u64 = 0, // только у файла, 0 — неизвестен

    pub fn eql(a: Meta, b: Meta) bool {
        return a.kind == b.kind and a.mode == b.mode and a.size == b.size and a.mtime == b.mtime and a.ino == b.ino;
    }
};

pub fn openAt(dir: Fd, name: [*:0]const u8, flags: O, mode: linux.mode_t) Errno!Fd {
    return @intCast(try check(linux.openat(dir, name, flags, mode)));
}
pub fn openDir(path: [*:0]const u8) Errno!Fd {
    return openAt(AT.FDCWD, path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
}
pub fn close(fd: Fd) void {
    _ = linux.close(fd);
}
pub fn unlink(dir: Fd, name: [*:0]const u8) Errno!void {
    return done(linux.unlinkat(dir, name, 0));
}
pub fn rmdir(dir: Fd, name: [*:0]const u8) Errno!void {
    return done(linux.unlinkat(dir, name, AT.REMOVEDIR));
}
pub fn mkdir(dir: Fd, name: [*:0]const u8) Errno!void {
    return done(linux.mkdirat(dir, name, 0o755));
}
pub fn rename(dir: Fd, from: [*:0]const u8, to_dir: Fd, to: [*:0]const u8, how: linux.RENAME) Errno!void {
    return done(linux.renameat2(dir, from, to_dir, to, how));
}
pub fn truncate(fd: Fd, size: u64) Errno!void {
    return done(linux.ftruncate(fd, @bitCast(size)));
}
pub fn chmodAt(dir: Fd, name: [*:0]const u8, mode: u16) Errno!void {
    return done(linux.fchmodat(dir, name, mode));
}
pub fn readLink(dir: Fd, name: [*:0]const u8, out: *[path_max]u8) Errno![]u8 {
    return out[0..try check(linux.readlinkat(dir, name, out, out.len))];
}
/// Начинает запись на диск, не дожидаясь её конца.
pub fn startWriting(fd: Fd) void {
    const write = 2;
    _ = linux.syscall4(.sync_file_range, @as(u32, @bitCast(fd)), 0, 0, write);
}

/// Открывает каталог rel внутри root, не проходя по симлинкам ниже корня.
pub fn openUnder(root: [*:0]const u8, rel: [:0]const u8) Errno!Fd {
    const top = try openDir(root);
    if (rel.len == 0) return top;
    defer close(top);
    const how: extern struct { flags: u64, mode: u64 = 0, resolve: u64 } = .{
        .flags = @as(u32, @bitCast(O{ .DIRECTORY = true, .CLOEXEC = true })),
        .resolve = 0x04 | 0x08, // RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH
    };
    return @intCast(try check(linux.syscall4(.openat2, @as(u32, @bitCast(top)), @intFromPtr(rel.ptr), @intFromPtr(&how), @sizeOf(@TypeOf(how)))));
}

pub fn stat(dir: Fd, name: [*:0]const u8, flags: u32) Errno!linux.Statx {
    var st: linux.Statx = undefined;
    _ = try check(linux.statx(dir, name, flags, .{ .TYPE = true, .MODE = true, .INO = true, .SIZE = true, .MTIME = true }, &st));
    return st;
}
pub fn isDir(st: *const linux.Statx) bool {
    return st.mode & linux.S.IFMT == linux.S.IFDIR;
}
fn toMeta(st: linux.Statx) Meta {
    const mode = st.mode & 0o777;
    return switch (st.mode & linux.S.IFMT) {
        // Время у файла может быть любым, в том числе не вмещаться.
        linux.S.IFREG => .{ .size = st.size, .mtime = st.mtime.sec *% second +% st.mtime.nsec, .mode = mode, .kind = .file, .ino = st.ino },
        linux.S.IFLNK => .{ .mode = 0o777, .kind = .link },
        linux.S.IFDIR => .{ .mode = mode, .kind = .dir },
        else => .{ .mode = mode, .kind = .other },
    };
}
pub fn metaAt(dir: Fd, name: [*:0]const u8) Errno!Meta {
    return toMeta(try stat(dir, name, AT.SYMLINK_NOFOLLOW));
}
pub fn metaOf(fd: Fd) Errno!Meta {
    return toMeta(try stat(fd, "", AT.EMPTY_PATH));
}

fn setTime(dir: Fd, name: ?[*:0]const u8, t: i64, flags: u32) Errno!void {
    // Оба времени сразу: смену одного mtime ядро выдаёт за запись в файл.
    const times: [2]linux.timespec = .{ linux.UTIME.NOW, .{ .sec = @divFloor(t, second), .nsec = @mod(t, second) } };
    _ = try check(linux.utimensat(dir, name, &times, flags));
}
pub fn setTimeAt(dir: Fd, name: [*:0]const u8, t: i64) Errno!void {
    return setTime(dir, name, t, AT.SYMLINK_NOFOLLOW);
}
/// mode — какой уже есть.
pub fn setMeta(fd: Fd, mode: u16, m: Meta) Errno!void {
    if (mode != m.mode & 0o777) _ = try check(linux.fchmod(fd, m.mode));
    return setTime(fd, null, m.mtime, 0);
}

/// Читает, пока хватает места; прочитанное короче, только если кончился файл.
pub fn readAt(fd: Fd, out: []u8, off: u64) Errno![]u8 {
    var n: usize = 0;
    while (n < out.len) {
        const got = try check(linux.pread(fd, out[n..].ptr, out.len - n, @bitCast(off + n)));
        if (got == 0) break;
        n += got;
    }
    return out[0..n];
}
pub fn writeAt(fd: Fd, data: []const u8, off: u64) Errno!void {
    var n: usize = 0;
    while (n < data.len) n += try check(linux.pwrite(fd, data[n..].ptr, data.len - n, @bitCast(off +% n)));
}
pub fn read(fd: Fd, out: []u8) Errno!usize {
    return retry(linux.read, .{ fd, out.ptr, out.len });
}
pub fn writeAll(fd: Fd, data: []const u8) Errno!void {
    var n: usize = 0;
    while (n < data.len) n += try retry(linux.write, .{ fd, data[n..].ptr, data.len - n });
}
/// Копирует начало src в dst силами ядра; на btrfs — общими экстентами.
pub fn copyData(src: Fd, dst: Fd, size: u64) Errno!void {
    var left = size;
    while (left > 0) {
        const n = try check(linux.copy_file_range(src, null, dst, null, @min(left, 1 << 30), 0));
        if (n == 0) break;
        left -= n;
    }
}
/// Дописывает файл к out.
pub fn readFile(path: [*:0]const u8, out: *Bytes) Errno!void {
    const fd = try openAt(AT.FDCWD, path, .{ .CLOEXEC = true }, 0);
    defer close(fd);
    while (true) {
        const n = try read(fd, out.room(1 << 20));
        if (n == 0) return;
        out.items.len += n;
    }
}

pub fn makeParents(path: []const u8) void {
    var part: [2 * path_max:0]u8 = undefined;
    for (path, 0..) |c, i| {
        if (c == '/' and i > 0) {
            part[i] = 0;
            _ = linux.mkdirat(AT.FDCWD, part[0..i :0], 0o755);
        }
        part[i] = c;
    }
}

/// fsync всех сразу: одновременные ФС складывает. false — ядро io_uring не даёт.
pub fn fsyncAll(fds: []const Fd, results: []Errno!void) bool {
    var ring = linux.IoUring.init(std.math.ceilPowerOfTwoAssert(u16, @intCast(fds.len)), 0) catch return false;
    defer ring.deinit();
    for (fds, 0..) |fd, i| _ = ring.fsync(i, fd, 0) catch return false;
    var left: u32 = @intCast(fds.len);
    while (left > 0) {
        _ = ring.submit_and_wait(left) catch |e| if (e != error.SignalInterrupt) return false;
        var ready: [16]linux.io_uring_cqe = undefined;
        while (true) {
            const n = ring.copy_cqes(&ready, 0) catch return false;
            if (n == 0) break;
            for (ready[0..n]) |c| results[c.user_data] = done(@bitCast(@as(isize, c.res)));
            left -= n;
        }
    }
    return true;
}

// ---- Каталоги ----

pub const Name = struct {
    name: [:0]const u8,
    dir: bool,

    fn before(_: void, a: Name, b: Name) bool {
        return mem.lessThan(u8, a.name, b.name);
    }
};

/// Имена каталога, кроме `.` и `..`; живут до следующего чтения.
pub const Names = struct {
    fd: Fd,
    buf: []align(8) u8 = &scratch,
    left: []align(8) const u8 = &.{},

    pub fn next(d: *Names) Errno!?Name {
        while (true) {
            if (d.left.len == 0) d.left = d.buf[0..try check(linux.getdents64(d.fd, d.buf.ptr, @intCast(d.buf.len)))];
            if (d.left.len == 0) return null;
            const head: *const linux.dirent64 = @ptrCast(d.left.ptr);
            const name = mem.span(@as([*:0]const u8, @ptrCast(d.left.ptr + @offsetOf(linux.dirent64, "name"))));
            d.left = @alignCast(d.left[head.reclen..]);
            if (!mem.eql(u8, name, ".") and !mem.eql(u8, name, "..")) return .{ .name = name, .dir = head.type == linux.DT.DIR };
        }
    }
};
/// То же сразу всё и по порядку; прочитать не вышло — сколько успело.
pub fn sortedNames(arena: mem.Allocator, path: [*:0]const u8) mem.Allocator.Error![]Name {
    const fd = openDir(path) catch return &.{};
    defer close(fd);
    var all: std.ArrayList(Name) = .empty;
    var names: Names = .{ .fd = fd };
    while (names.next() catch null) |one| try all.append(arena, .{ .name = try arena.dupeSentinel(u8, one.name, 0), .dir = one.dir });
    mem.sortUnstable(Name, all.items, {}, Name.before);
    return all.items;
}

/// Путь без симлинков; если такого нет, то какой был.
pub fn realPath(path: [:0]const u8, out: *[path_max]u8) []const u8 {
    const fd = openAt(AT.FDCWD, path, .{ .PATH = true, .CLOEXEC = true }, 0) catch return path;
    defer close(fd);
    var link: [32]u8 = undefined;
    return readLink(AT.FDCWD, procFd(&link, fd), out) catch path;
}
pub fn procFd(out: *[32]u8, fd: Fd) [:0]const u8 {
    return print(out, "/proc/self/fd/{d}", .{fd}) catch unreachable;
}

/// Строка с нулём на конце.
pub fn print(out: []u8, comptime fmt: []const u8, args: anytype) error{NAMETOOLONG}![:0]u8 {
    return std.fmt.bufPrintSentinel(out, fmt, args, 0) catch error.NAMETOOLONG;
}
