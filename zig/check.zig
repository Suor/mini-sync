//! Что начнёт и что перестанет синхронизироваться с новой настройкой.
const std = @import("std");
const sys = @import("sys.zig");
const config = @import("config.zig");
const rules = @import("rules.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Folder = config.Folder;

const At = struct {
    rules: rules.Rules,
    gate: rules.Gate,

    fn step(at: At, path: []const u8, dir: bool) At {
        return .{ .rules = at.rules, .gate = at.rules.step(at.gate, path, dir) };
    }
};
const Total = struct { files: u64 = 0, size: u64 = 0 };

/// Обход папки; путь до текущего места — в path.
const Walk = struct {
    gpa: Allocator,
    path: [2 * sys.path_max:0]u8 = undefined,
    rel: usize, // откуда в path начинается путь от корня папки
    out: *Writer,
    removed: *bool,

    const Item = struct { len: usize, rel: []const u8, st: sys.linux.Statx };

    /// Дописывает имя к пути; null — его уже нет или путь слишком длинный.
    fn enter(w: *Walk, len: usize, name: []const u8) ?Item {
        const end = len + 1 + name.len;
        if (end + 1 > w.rel + sys.path_max) return null;
        w.path[len] = '/';
        @memcpy(w.path[len + 1 .. end], name);
        const st = sys.stat(sys.linux.AT.FDCWD, w.at(end), sys.linux.AT.SYMLINK_NOFOLLOW) catch return null;
        return .{ .len = end, .rel = w.path[w.rel..end], .st = st };
    }
    fn at(w: *Walk, len: usize) [:0]const u8 {
        w.path[len] = 0;
        return w.path[0..len :0];
    }

    fn total(w: *Walk, up: At, len: usize, st: *const sys.linux.Statx, sum: *Total) Allocator.Error!void {
        if (!sys.isDir(st)) {
            sum.files += 1;
            if (st.mode & sys.linux.S.IFMT == sys.linux.S.IFREG) sum.size += st.size;
            return;
        }
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        for (try sys.sortedNames(arena.allocator(), w.at(len))) |one| {
            const in = w.enter(len, one.name) orelse continue;
            const here = up.step(in.rel, sys.isDir(&in.st));
            if (here.gate != .shut) try w.total(here, in.len, &in.st, sum);
        }
    }

    fn compare(w: *Walk, old: At, new: At, len: usize) (Allocator.Error || Writer.Error)!void {
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        defer arena.deinit();
        for (try sys.sortedNames(arena.allocator(), w.at(len))) |one| {
            const in = w.enter(len, one.name) orelse continue;
            const dir = sys.isDir(&in.st);
            const was, const now = .{ old.step(in.rel, dir), new.step(in.rel, dir) };
            if ((was.gate == .shut) == (now.gate == .shut)) {
                if (dir and was.gate != .shut) try w.compare(was, now, in.len);
                continue;
            }
            const gone = now.gate == .shut;
            if (gone) w.removed.* = true;
            try w.out.print("    {c} {s}", .{ @as(u8, if (gone) '-' else '+'), in.rel });
            if (dir) {
                var sum: Total = .{};
                try w.total(if (gone) was else now, in.len, &in.st, &sum);
                try w.out.print("/  (files: {d}, MB: {d})", .{ sum.files, @divCeil(sum.size, 1_000_000) });
            }
            try w.out.writeByte('\n');
        }
    }
};

fn named(folders: []const Folder, name: []const u8) ?*const Folder {
    for (folders) |*f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

/// У old нет папок, если действующей настройки ещё нет.
pub fn check(gpa: Allocator, out: *Writer, old: []const Folder, new: []const Folder) (Allocator.Error || Writer.Error)!void {
    var same = true;
    var removed = false;
    for (new) |*f| {
        const was = named(old, f.name);
        var lines: Writer.Allocating = .init(gpa);
        defer lines.deinit();
        // Корень `/` уже кончается на `/`.
        const root = if (std.mem.eql(u8, f.root, "/")) "" else f.root;
        var walk: Walk = .{ .gpa = gpa, .rel = root.len + 1, .out = &lines.writer, .removed = &removed };
        @memcpy(walk.path[0..root.len], root);
        try walk.compare(if (was) |w| .{ .rules = w.rules, .gate = .open } else .{ .rules = .{}, .gate = .shut }, .{ .rules = f.rules, .gate = .open }, root.len);
        const changes = lines.written();
        if (was != null and changes.len == 0) continue;
        same = false;
        const st = sys.stat(sys.linux.AT.FDCWD, f.root, 0) catch null;
        const here = if (st) |s| sys.isDir(&s) else false;
        const note = if (was != null) "" else if (here) "  new" else "  new, no such directory here, it will be created";
        try out.print("{s}{s}\n{s}", .{ config.show(f.name), note, changes });
    }
    for (old) |*f| {
        if (named(new, f.name) != null) continue;
        same = false;
        removed = true;
        try out.print("{s}  is not synced anymore\n", .{config.show(f.name)});
    }
    if (same) try out.writeAll("same files\n");
    if (removed) try out.writeAll("What stops syncing stays on both machines.\n");
}
