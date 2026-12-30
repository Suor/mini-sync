//! Местное время: правила пояса из файла TZif или из строки POSIX.
const std = @import("std");
const sys = @import("sys.zig");
const mem = std.mem;
const epoch = std.time.epoch;

const day = std.time.s_per_day;

pub var environ: std.process.Environ = .empty;

const Rule = struct {
    when: union(enum) {
        week: struct { month: u32, week: u32, day: u32 },
        of_year: u32, // с нуля
        julian: u32, // с единицы и без 29 февраля
    },
    time: i64 = 7200,
};
const Zone = struct { off: i64, summer: ?struct { off: i64, on: Rule, back: Rule } = null };

/// Дней от 1970 года.
fn daysTo(year: i64, month: i64, d: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const of_era = y - era * 400;
    const of_year = @divTrunc(153 * (if (month > 2) month - 3 else month + 9) + 2, 5) + d - 1;
    return era * 146097 + of_era * 365 + @divTrunc(of_era, 4) - @divTrunc(of_era, 100) + of_year - 719468;
}
fn yearOf(t: i64) epoch.YearAndDay {
    return (epoch.EpochSeconds{ .secs = @intCast(@max(t, 0)) }).getEpochDay().calculateYearDay();
}

/// Разбор строки POSIX вроде `CET-1CEST,M3.5.0,M10.5.0/3`.
const Text = struct {
    left: []const u8,

    fn eat(p: *Text, c: u8) bool {
        const hit = p.left.len > 0 and p.left[0] == c;
        if (hit) p.left = p.left[1..];
        return hit;
    }
    fn number(p: *Text) error{Bad}!i64 {
        const n = for (p.left, 0..) |c, i| {
            if (!std.ascii.isDigit(c)) break i;
        } else p.left.len;
        defer p.left = p.left[n..];
        return std.fmt.parseInt(u16, p.left[0..n], 10) catch error.Bad;
    }
    /// [+-]ч[:мм[:сс]]
    fn hours(p: *Text) error{Bad}!i64 {
        const minus = p.eat('-');
        if (!minus) _ = p.eat('+');
        var t = try p.number() * 3600;
        if (p.eat(':')) t += try p.number() * 60;
        if (p.eat(':')) t += try p.number();
        return if (minus) -t else t;
    }
    fn skipName(p: *Text) error{Bad}!void {
        const n = if (p.eat('<'))
            (mem.findScalar(u8, p.left, '>') orelse return error.Bad) + 1
        else for (p.left, 0..) |c, i| {
            if (!std.ascii.isAlphabetic(c)) break i;
        } else p.left.len;
        if (n < 3) return error.Bad;
        p.left = p.left[n..];
    }
    fn rule(p: *Text) error{Bad}!Rule {
        if (!p.eat(',')) return error.Bad;
        var r: Rule = .{ .when = undefined };
        if (p.eat('M')) {
            const month = try p.number();
            if (!p.eat('.')) return error.Bad;
            const week = try p.number();
            if (!p.eat('.')) return error.Bad;
            const d = try p.number();
            if (month < 1 or month > 12 or week < 1 or week > 5 or d > 6) return error.Bad;
            r.when = .{ .week = .{ .month = @intCast(month), .week = @intCast(week), .day = @intCast(d) } };
        } else if (p.eat('J')) {
            r.when = .{ .julian = @intCast(try p.number()) };
        } else {
            r.when = .{ .of_year = @intCast(try p.number()) };
        }
        if (p.eat('/')) r.time = try p.hours();
        return r;
    }
    /// Смещения в строке — к западу, у нас — к востоку.
    fn zone(p: *Text) error{Bad}!Zone {
        try p.skipName();
        const off = -try p.hours();
        if (p.left.len == 0) return .{ .off = off };
        try p.skipName();
        const summer = if (p.left.len > 0 and p.left[0] != ',') -try p.hours() else off + 3600;
        if (p.left.len == 0) p.left = ",M3.2.0,M11.1.0";
        return .{ .off = off, .summer = .{ .off = summer, .on = try p.rule(), .back = try p.rule() } };
    }
};

fn ruleTime(r: Rule, year: epoch.Year) i64 {
    const first = daysTo(year, 1, 1);
    const on = switch (r.when) {
        .of_year => |d| first + d,
        .julian => |d| first + d - @intFromBool(!epoch.isLeapYear(year) or d < 60),
        .week => |w| on: {
            const month = daysTo(year, w.month, 1);
            const next = if (w.month == 12) daysTo(@as(i64, year) + 1, 1, 1) else daysTo(year, w.month + 1, 1);
            // 1 января 1970 — четверг.
            var d = month + @mod(w.day - @mod(month + 4, 7), 7) + (w.week - 1) * 7;
            while (d >= next) d -= 7;
            break :on d;
        },
    };
    return on * day + r.time;
}
fn zoneOffset(z: Zone, t: i64) i64 {
    const s = z.summer orelse return z.off;
    const year = yearOf(t + z.off).year;
    const on = ruleTime(s.on, year) - z.off;
    const back = ruleTime(s.back, year) - s.off;
    const summer = if (on < back) t >= on and t < back else t >= on or t < back;
    return if (summer) s.off else z.off;
}

fn fileOffset(path: [:0]const u8, t: i64) !i64 {
    var data: sys.Bytes = .init(1 << 30);
    defer data.deinit();
    try sys.readFile(path, &data);
    var reader: std.Io.Reader = .fixed(data.items);
    var fixed: std.heap.FixedBufferAllocator = .init(&sys.scratch);
    const tz: std.Tz = try .parse(fixed.allocator(), &reader);
    var n = tz.transitions.len;
    while (n > 0 and tz.transitions[n - 1].ts > t) n -= 1;
    // После последнего перехода действует строка в конце файла.
    if (n == tz.transitions.len) if (tz.footer) |footer| {
        var text: Text = .{ .left = footer };
        if (text.zone()) |z| return zoneOffset(z, t) else |_| {}
    };
    return if (n > 0) tz.transitions[n - 1].timetype.offset else tz.timetypes[0].offset;
}

/// Файл читается каждый раз: ноутбук мог переехать в другой пояс.
fn localOffset(t: i64) i64 {
    const name = environ.getPosix("TZ") orelse return fileOffset("/etc/localtime", t) catch 0;
    const tz = if (mem.startsWith(u8, name, ":")) name[1..] else name;
    if (tz.len == 0) return 0;
    var buf: [sys.path_max]u8 = undefined;
    const path = sys.print(&buf, "{s}{s}", .{ if (tz[0] == '/') "" else "/usr/share/zoneinfo/", tz }) catch return 0;
    return fileOffset(path, t) catch {
        var text: Text = .{ .left = tz };
        return zoneOffset(text.zone() catch return 0, t);
    };
}

/// ГГГГММДД-ЧЧММСС
pub fn stamp(out: *[15]u8, t: i64) []const u8 {
    const local = t + localOffset(t);
    const year = yearOf(local);
    const month = year.calculateMonthDay();
    const s: u32 = @intCast(@mod(local, day));
    return std.fmt.bufPrint(out, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{ year.year, month.month.numeric(), month.day_index + 1, s / 3600, s / 60 % 60, s % 60 }) catch unreachable;
}
/// null — это не метка.
pub fn parseStamp(text: *const [15]u8) ?i64 {
    if (text[8] != '-') return null;
    var v: [6]i64 = undefined;
    for ([_][]const u8{ text[0..4], text[4..6], text[6..8], text[9..11], text[11..13], text[13..15] }, &v) |digits, *n| {
        for (digits) |c| if (!std.ascii.isDigit(c)) return null;
        n.* = std.fmt.parseInt(i64, digits, 10) catch return null;
    }
    if (v[1] < 1 or v[1] > 12 or v[2] < 1 or v[2] > 31 or v[3] > 23 or v[4] > 59 or v[5] > 60) return null;
    const local = daysTo(v[0], v[1], v[2]) * day + v[3] * 3600 + v[4] * 60 + v[5];
    return local - localOffset(local - localOffset(local));
}
