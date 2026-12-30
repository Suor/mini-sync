//! Правила папки: сначала открыто всё, строка с `!` закрывает, без него открывает, решает последнее совпавшее.
const std = @import("std");
const sys = @import("sys.zig");
const mem = std.mem;

/// Что с каталогом. Номер — закрыт, но в глубину ведёт правило не раньше этого по счёту.
pub const Gate = enum(u32) {
    open = std.math.maxInt(u32),
    shut = std.math.maxInt(u32) - 1,
    _,
};

pub const Pat = struct {
    open: bool,
    dir: bool,
    at: enum {
        name, // без `/`: сравнивается с именем на любом уровне
        depth, // `/a/b`: только пути этой глубины
        path, // `/a/**/b`: весь путь
    },
    depth: u32,
    text: []const u8,

    pub fn parse(line: []const u8) ?Pat {
        var text = line;
        const open = text[0] != '!';
        if (!open) text = text[1..];
        const dir = mem.endsWith(u8, text, "/");
        if (dir) text.len -= 1;
        const root = mem.startsWith(u8, text, "/");
        const deep = mem.find(u8, text, "**") != null;
        if (root) text = text[1..];
        // В git скобки буквальны, в Mutagen — перечисление: молча выбрать одно значило бы не закрыть нужное.
        if (mem.findScalar(u8, text, '{') != null) return null;
        var parts = mem.splitScalar(u8, text, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or isDots(part) or part.len != 2 and mem.find(u8, part, "**") != null) return null;
        }
        const depth = depthOf(text);
        return .{ .open = open, .dir = dir, .at = if (!root and depth == 1) .name else if (deep) .path else .depth, .depth = depth, .text = text };
    }

    /// Может ли совпасть что-то внутри каталога path.
    fn leads(p: Pat, path: []const u8) bool {
        var parts = mem.splitScalar(u8, p.text, '/');
        var names = mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (mem.eql(u8, part, "**")) return true;
            if (parts.peek() == null) return false;
            if (!glob(part, names.next().?)) return false;
            if (names.peek() == null) return true;
        }
        return false;
    }
};

pub fn isDots(name: []const u8) bool {
    return mem.eql(u8, name, ".") or mem.eql(u8, name, "..");
}

fn depthOf(path: []const u8) u32 {
    return @intCast(1 + mem.countScalar(u8, path, '/'));
}

/// Класс `[...]` в начале pat; null — это не класс.
fn class(pat: []const u8, c: u8) ?struct { len: usize, hit: bool } {
    const end = mem.findScalarPos(u8, pat, 2, ']') orelse return null;
    const neg = pat[1] == '!' or pat[1] == '^';
    var in = false;
    var i: usize = if (neg) 2 else 1;
    while (i < end) {
        if (i + 2 < end and pat[i + 1] == '-') {
            in = in or pat[i] <= c and c <= pat[i + 2];
            i += 3;
        } else {
            in = in or pat[i] == c;
            i += 1;
        }
    }
    return .{ .len = end + 1, .hit = in != neg and c != '/' };
}

/// `*` и `?` не переходят через `/`, `**` переходит, а `**/` может не совпасть ни с чем.
fn glob(pat: []const u8, str: []const u8) bool {
    var p = pat;
    var s = str;
    while (p.len > 0) {
        if (p[0] == '*') {
            const deep = p.len > 1 and p[1] == '*';
            p = p[if (deep) 2 else 1..];
            if (p.len == 0) return deep or mem.findScalar(u8, s, '/') == null;
            if (deep and p[0] == '/' and glob(p[1..], s)) return true;
            while (true) : (s = s[1..]) {
                if (glob(p, s)) return true;
                if (s.len == 0 or !deep and s[0] == '/') return false;
            }
        }
        if (s.len == 0) return false;
        const set = if (p[0] == '[') class(p, s[0]) else null;
        const quoted = p[0] == '\\' and p.len > 1;
        const hit = if (set) |found| found.hit else if (p[0] == '?') s[0] != '/' else p[@intFromBool(quoted)] == s[0];
        if (!hit) return false;
        p = p[if (set) |found| found.len else if (quoted) 2 else 1..];
        s = s[1..];
    }
    return s.len == 0;
}

/// apart — пути, закрытые безусловно: другие папки и своё состояние.
pub const Rules = struct {
    pats: []const Pat = &.{},
    apart: []const []const u8 = &.{},

    pub fn sum(r: Rules, seed: u64) u64 {
        var all = seed;
        for (r.pats) |p| {
            const kind = [_]u8{ @intFromBool(p.open), @intFromBool(p.dir), @intFromBool(p.at == .name) };
            all = sys.hash(sys.hash(all, &kind), p.text);
        }
        for (r.apart) |path| all = sys.hash(all, path);
        return all;
    }

    /// Что с path, если с каталогом над ним — above.
    pub fn step(r: Rules, above: Gate, path: []const u8, dir: bool) Gate {
        if (above == .shut) return .shut;
        for (r.apart) |other| if (mem.eql(u8, other, path)) return .shut;
        const name = if (mem.findScalarLast(u8, path, '/')) |slash| path[slash + 1 ..] else path;
        const level = depthOf(path);
        var up = above;
        var from: u32 = if (up == .open) 0 else @backingInt(up);
        var i = r.pats.len;
        while (i > from) {
            i -= 1;
            const p = r.pats[i];
            if (p.dir and !dir) continue;
            const hit = switch (p.at) {
                // Имя не открывает ничего в закрытом каталоге: ради него пришлось бы обходить все.
                .name => (up == .open or !p.open) and glob(p.text, name),
                .depth => p.depth == level and glob(p.text, path),
                .path => glob(p.text, path),
            };
            if (!hit) continue;
            if (p.open) return .open;
            from = @intCast(i + 1);
            up = .shut;
            break;
        }
        if (up == .open) return .open;
        if (dir) for (r.pats[from..]) |p| {
            if (p.open and p.at != .name and p.leads(path)) return @fromBackingInt(from);
        };
        return .shut;
    }

    /// То же от корня папки.
    pub fn gate(r: Rules, path: []const u8, dir: bool) Gate {
        var g: Gate = .open;
        for (1..path.len + 1) |i| {
            if (i == path.len or path[i] == '/') g = r.step(g, path[0..i], dir or i < path.len);
        }
        return g;
    }
};
