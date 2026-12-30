//! Настройка: один файл на все машины. Копия последнего годного лежит в state_dir на случай ошибки в нём.
const std = @import("std");
const sys = @import("sys.zig");
const rules = @import("rules.zig");
const linux = sys.linux;
const mem = std.mem;
const Allocator = mem.Allocator;
const Rules = rules.Rules;

const usual_port = 22100;

/// name — путь от домашнего каталога, у самого домашнего пуст: по нему папку узнают обе стороны.
pub const Folder = struct {
    name: []const u8,
    root: [:0]const u8,
    rules: Rules = .{},
    /// Почему остановлена.
    stopped: ?[]const u8 = null,
};
const Host = struct { name: []const u8, addr: linux.sockaddr.in };
pub const Config = struct {
    us: Host,
    peer: Host,
    folders: []Folder,
    hash: u64,
};

pub var home: []const u8 = "";
pub var state_dir: [:0]const u8 = "";
pub var versions_dir: [:0]const u8 = "";

pub fn initDirs(arena: Allocator, environ: std.process.Environ) Allocator.Error!void {
    home = environ.getPosix("HOME") orelse "";
    state_dir = try mem.concatWithSentinel(arena, u8, &.{ home, "/.local/state/mini-sync" }, 0);
    versions_dir = try mem.concatWithSentinel(arena, u8, &.{ home, "/.local/share/mini-sync/versions" }, 0);
}

/// Имя папки для человека; живёт до следующего вызова.
pub fn show(name: []const u8) []const u8 {
    const static = struct {
        var out: [sys.path_max + 2]u8 = undefined;
    };
    const lead = if (name.len == 0) "~" else if (name[0] == '/') "" else "~/";
    return std.fmt.bufPrint(&static.out, "{s}{s}", .{ lead, name }) catch name;
}

/// Часть path ниже каталога dir; null — он не внутри.
pub fn below(dir: []const u8, path: []const u8) ?[]const u8 {
    const rest = mem.cutPrefix(u8, path, mem.cutSuffix(u8, dir, "/") orelse dir) orelse return null;
    return if (rest.len > 1 and rest[0] == '/') rest[1..] else null;
}

fn real(arena: Allocator, path: [:0]const u8) Allocator.Error![:0]const u8 {
    var out: [sys.path_max]u8 = undefined;
    return arena.dupeSentinel(u8, sys.realPath(path, &out), 0);
}

/// `#` начинает примечание в начале строки и после пробела, `\#` — просто знак.
fn uncomment(line: []const u8) []const u8 {
    const end = for (line, 0..) |c, i| {
        if (c == '#' and (i == 0 or std.ascii.isWhitespace(line[i - 1]))) break i;
    } else line.len;
    return trim(line[0..end]);
}
fn trim(text: []const u8) []const u8 {
    return mem.trim(u8, text, &std.ascii.whitespace);
}

/// Порт указывают, только если он не обычный.
fn parseAddr(text: []const u8) ?linux.sockaddr.in {
    var ip = text;
    var port: u16 = usual_port;
    if (mem.cutScalar(u8, text, ':')) |parts| {
        ip, const digits = parts;
        for (digits) |c| if (!std.ascii.isDigit(c)) return null;
        if (digits.len > 5) return null;
        port = std.fmt.parseInt(u16, digits, 10) catch return null;
    }
    const addr = std.Io.net.Ip4Address.parse(ip, port) catch return null;
    return .{ .port = mem.nativeToBig(u16, port), .addr = @bitCast(addr.bytes) };
}

const Error = error{Unfit} || Allocator.Error;

/// Разбор одного файла. Всё, на что ссылается настройка, живёт в arena.
const Parser = struct {
    arena: Allocator,
    file: []const u8,
    line: u32 = 0, // 0 — ошибка не в строке, а в файле целиком
    err: *[]const u8,
    hosts: std.ArrayList(Host) = .empty,
    folders: std.ArrayList(Folder) = .empty,
    common: std.ArrayList(rules.Pat) = .empty,
    own: std.ArrayList(std.ArrayList(rules.Pat)) = .empty,

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        const what = try p.arena.print(fmt, args);
        p.err.* = if (p.line > 0) try p.arena.print("{s}:{d}: {s}", .{ p.file, p.line, what }) else try p.arena.print("{s}: {s}", .{ p.file, what });
        return error.Unfit;
    }

    fn addFolder(p: *Parser, head: []const u8) Error!void {
        const path = try mem.replaceOwned(u8, p.arena, head, "\\#", "#");
        var name: []const u8 = path;
        if (mem.eql(u8, path, "~") or mem.startsWith(u8, path, "~/")) {
            name = mem.trimStart(u8, path[1..], "/");
        } else if (path.len < 2 or path[0] != '/') {
            return p.fail("unknown section: [{s}]", .{path});
        }
        name = mem.trimEnd(u8, name, "/");
        var parts = mem.splitScalar(u8, name, '/');
        while (parts.next()) |part| if (rules.isDots(part)) return p.fail("folder path has . or .. in it", .{});
        const absolute = mem.startsWith(u8, name, "/");
        const root = try real(p.arena, try mem.concatWithSentinel(p.arena, u8, &.{ if (absolute) "" else home, if (absolute or name.len == 0) "" else "/", name }, 0));
        for (p.folders.items) |f| if (mem.eql(u8, f.root, root)) return p.fail("duplicate folder {s}", .{head});
        if (p.folders.items.len == 1 << 16) return p.fail("too many folders", .{});
        try p.folders.append(p.arena, .{ .name = name, .root = root });
        try p.own.append(p.arena, .empty);
    }

    fn addHost(p: *Parser, line: []const u8) Error!void {
        const left, const right = mem.cutScalar(u8, line, '=') orelse return p.fail("expected: name = address", .{});
        const name, const addr = .{ trim(left), trim(right) };
        for (p.hosts.items) |h| if (mem.eql(u8, h.name, name)) return p.fail("duplicate host {s}", .{name});
        try p.hosts.append(p.arena, .{ .name = name, .addr = parseAddr(addr) orelse return p.fail("expected an IPv4 address, not {s}", .{addr}) });
    }

    /// Правила общие, затем свои; закрыты и другие папки внутри этой.
    fn finishFolder(p: *Parser, f: *Folder, own: []const rules.Pat) Error!void {
        const common: Rules = .{ .pats = p.common.items };
        // Скорее всего, хотели «только это», а синхронизировалось бы всё.
        if (own.len > 0 and own[0].open and common.gate(own[0].text, true) == .open)
            return p.fail("[{s}]: {s} is synced anyway; to sync only what is named, start with !/*", .{ show(f.name), own[0].text });
        var apart: std.ArrayList([]const u8) = .empty;
        for (p.folders.items) |other| if (below(f.root, other.root)) |path| try apart.append(p.arena, path);
        for ([_][:0]const u8{ state_dir, versions_dir }) |dir| if (below(f.root, try real(p.arena, dir))) |path| try apart.append(p.arena, path);
        f.rules = .{ .pats = try mem.concat(p.arena, rules.Pat, &.{ common.pats, own }), .apart = apart.items };
    }

    fn parse(p: *Parser, text: []const u8, name: []const u8) Error!Config {
        var section: enum { none, hosts, ignore, folder } = .none;
        var lines = mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            p.line += 1;
            const line = uncomment(raw);
            if (line.len == 0) continue;
            if (line.len > 1 and line[0] == '[' and line[line.len - 1] == ']') {
                const head = line[1 .. line.len - 1];
                section = if (mem.eql(u8, head, "hosts")) .hosts else if (mem.eql(u8, head, "ignore")) .ignore else .folder;
                if (section == .folder) try p.addFolder(head);
                continue;
            }
            switch (section) {
                .none => return p.fail("line before the first section", .{}),
                .hosts => try p.addHost(line),
                .ignore => {
                    var pat = rules.Pat.parse(line) orelse return p.fail("unsupported rule: {s}", .{line});
                    if (!pat.open) return p.fail("[ignore] lines go without !", .{});
                    pat.open = false;
                    try p.common.append(p.arena, pat);
                },
                .folder => try p.own.items[p.own.items.len - 1].append(p.arena, rules.Pat.parse(line) orelse return p.fail("unsupported rule: {s}", .{line})),
            }
        }
        p.line = 0;
        const hosts = p.hosts.items;
        const us = for (hosts, 0..) |h, i| {
            if (mem.eql(u8, h.name, name)) break i;
        } else return p.fail("this machine, {s}, is not in [hosts]", .{name});
        if (hosts.len != 2) return p.fail("[hosts] should have exactly two machines for now", .{});
        if (p.folders.items.len == 0) return p.fail("no folders", .{});
        for (p.folders.items, p.own.items) |*f, own| try p.finishFolder(f, own.items);
        return .{ .us = hosts[us], .peer = hosts[1 - us], .folders = p.folders.items, .hash = sys.hash(0, text) };
    }
};

fn readText(arena: Allocator, file: [:0]const u8, err: *[]const u8) Error![]const u8 {
    var text: sys.Bytes = .init(1 << 34);
    defer text.deinit();
    sys.readFile(file, &text) catch |e| {
        err.* = try arena.print("{s}: {s}", .{ file, sys.reason(e) });
        return error.Unfit;
    };
    return arena.dupe(u8, text.items);
}
fn parseFile(arena: Allocator, file: []const u8, text: []const u8, name: []const u8, err: *[]const u8) Error!Config {
    var p: Parser = .{ .arena = arena, .file = file, .err = err };
    return p.parse(text, name);
}

/// Файл без последствий для работающей программы.
pub fn draft(arena: Allocator, file: [:0]const u8, name: []const u8, err: *[]const u8) Error!Config {
    return parseFile(arena, file, try readText(arena, file, err), name, err);
}

/// Последняя годная настройка; null, если ещё не было ни одной.
pub fn current(arena: Allocator, name: []const u8, err: *[]const u8) Error!?Config {
    const path = try mem.concatWithSentinel(arena, u8, &.{ state_dir, "/config" }, 0);
    _ = sys.stat(linux.AT.FDCWD, path, 0) catch return null;
    return try draft(arena, path, name, err);
}

/// Читает файл и, если он годен, запоминает его.
pub fn load(arena: Allocator, file: [:0]const u8, name: []const u8, err: *[]const u8) Error!Config {
    const text = try readText(arena, file, err);
    const config = try parseFile(arena, file, text, name, err);
    const path = try mem.concatWithSentinel(arena, u8, &.{ state_dir, "/config" }, 0);
    remember(text, path, try mem.concatWithSentinel(arena, u8, &.{ path, ".new" }, 0)) catch |e| {
        err.* = try arena.print("{s}: {s}", .{ path, sys.reason(e) });
        return error.Unfit;
    };
    return config;
}
fn remember(text: []const u8, path: [:0]const u8, tmp: [:0]const u8) sys.Errno!void {
    const cwd = linux.AT.FDCWD;
    const fd = try sys.openAt(cwd, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, text);
    _ = try sys.check(linux.fsync(fd));
    try sys.rename(cwd, tmp, cwd, path, .{});
}
