//! Соединение с пиром: приветствие, индекс, запросы файлов.
const std = @import("std");
const sys = @import("sys.zig");
const index = @import("index.zig");
const config = @import("config.zig");
const scan = @import("scan.zig");
const pull = @import("pull.zig");
const linux = sys.linux;
const mem = std.mem;
const at = index.at;
const nil = index.nil;
const Fail = sys.Fail;
const Meta = sys.Meta;

/// Очередь на отправку держится короткой, чтобы правка не ждала большой файл.
const out_high = 256 << 10;
const chunk = 256 << 10;
const protocol = "mini-sync 2";
/// Сколько мелкого содержимого уходит вслед за объявлением, не дожидаясь запроса: на далёкой связи он стоит дороже.
const push_most = 256 << 10;

const Kind = enum(u8) { hello = 1, entries, synced, request, data, end, content, _ };
/// Дальше до конца — имена папок.
const Hello = struct { protocol: []const u8, name: []const u8, epoch: u64, seen: index.Seen };
/// Дальше до конца — хеши блоков, которые у просящего уже есть.
pub const Request = struct { token: u32, folder: u16, ver: [2]u32, path: []const u8 };
// За этими до конца — содержимое.
const Data = struct { token: u32, off: u64 };
const Content = struct { folder: u16, ver: [2]u32, path: []const u8 };
const End = struct { token: u32, ok: u8 };

pub const Peer = struct {
    fd: sys.Fd = -1,
    connected: bool = false,
    incoming: bool = false,
    /// Наш индекс нужен ему весь.
    full: bool = false,
    /// Сколько первых в changed легло туда при соединении.
    first: usize = 0,
    /// Последний seq на тот момент.
    since: u64 = 0,
    epoch: u64 = 0,
    acked: u64 = 0,
    /// Номер, до которого его объявления дошли до нас все.
    synced: ?u64 = null,
    /// Номер в последнем нашем SYNCED.
    told: ?u64 = null,
};
const Serve = struct {
    token: u32,
    id: u32 = nil,
    fd: ?sys.Fd = null,
    m: Meta = .{},
    off: u64 = 0,
    hashes: []const u8, // по 8 байт
};

pub var cfg: config.Config = undefined;
pub var peer: Peer = .{};
/// Номер папки у пира → у нас, nil — такой нет.
var folder_map: [1 << 16]u32 = undefined;
var nmap: usize = 0;
var in: []u8 = undefined;
var in_head: usize = 0;
var in_len: usize = 0;
pub var out: sys.Bytes = undefined;
var out_head: usize = 0;
var serves: sys.Table(Serve) = undefined;
var serve_head: usize = 0;
var hashes: sys.Bytes = undefined;
var changed_head: usize = 0;
var push_left: u64 = 0;

pub fn init(c: config.Config) void {
    cfg = c;
    in = sys.reserve(1 << 30);
    out = .init(1 << 34);
    serves = .init(1 << 28);
    hashes = .init(1 << 34);
}

/// Начинает сообщение; тело дописывают в out, потом зовут end.
pub fn begin(kind: Kind) usize {
    const start = out.items.len;
    sys.put(&out, .{ @as(u32, 0), kind });
    return start;
}
pub fn end(start: usize) void {
    mem.writeInt(u32, out.items[start..][0..4], @intCast(out.items.len - start - 4), .little);
}
fn send(kind: Kind, body: anytype) void {
    const start = begin(kind);
    sys.put(&out, body);
    end(start);
}
pub fn queued() usize {
    return out.items.len - out_head;
}

fn indexLeft() bool {
    return changed_head < scan.changed.items.len;
}
pub fn moreToSend() bool {
    return serve_head < serves.items.len or indexLeft();
}
pub fn allSent() bool {
    return peer.synced != null and !indexLeft() and out.items.len == 0;
}

pub fn tune(fd: sys.Fd) void {
    const tcp = linux.IPPROTO.TCP;
    const TCP = linux.TCP;
    const rto_max_ms = 44;
    const options = [_]struct { i32, u32, u32 }{
        .{ tcp, TCP.NODELAY, 1 },
        .{ linux.SOL.SOCKET, linux.SO.KEEPALIVE, 1 },
        .{ tcp, TCP.KEEPIDLE, 60 },
        .{ tcp, TCP.KEEPINTVL, 15 },
        .{ tcp, TCP.KEEPCNT, 4 },
        .{ tcp, TCP.USER_TIMEOUT, 300_000 },
        .{ tcp, TCP.NOTSENT_LOWAT, 128 << 10 },
        // Иначе после пропажи сети следующая попытка будет через столько же, сколько её не было.
        .{ tcp, rto_max_ms, 2000 },
    };
    for (&options) |*o| _ = linux.setsockopt(fd, o[0], o[1], mem.asBytes(&o[2]), 4);
    // cubic принимает потери и дрожь задержки за затор. Без модуля tcp_bbr останется он.
    _ = linux.setsockopt(fd, tcp, TCP.CONGESTION, "bbr", 3);
}

pub fn greet() void {
    peer.connected = true;
    const start = begin(.hello);
    sys.put(&out, Hello{ .protocol = protocol, .name = cfg.us.name, .epoch = index.head.epoch, .seen = index.seen });
    for (index.folders) |f| sys.put(&out, f.name);
    end(start);
}

fn clearServes() void {
    serves.clear();
    hashes.clear();
    serve_head = 0;
}
fn clearChanged() void {
    scan.changed.clear();
    changed_head = 0;
    peer.first = 0;
}

/// keep: принятое ещё годится.
pub fn disconnect(e: Fail, keep: bool) void {
    if (!keep) pull.dropPartial();
    if (peer.fd < 0) return;
    if (scan.greeted) sys.say("peer disconnected: {s}", .{sys.reason(e)});
    sys.close(peer.fd);
    for (serves.items[serve_head..]) |s| if (s.fd) |fd| sys.close(fd);
    peer = .{};
    scan.greeted = false;
    nmap = 0;
    sys.release(in[0 .. in_head + in_len]);
    in_head = 0;
    in_len = 0;
    out.clear();
    out_head = 0;
    clearServes();
    clearChanged();
    pull.resetNeeds(keep);
    index.save();
}

/// Папки и удаления — родители раньше детей; файлы — как менялись, иначе ссылка в .git обгонит свои объекты.
fn turn(id: u32) u64 {
    const e = at(id);
    return if (e.seq > 0 and e.state == .live and e.kind != .dir) 1 << 63 | e.seq else id;
}
fn earlier(_: void, a: u32, b: u32) bool {
    return turn(a) < turn(b);
}

fn onHello(c: *sys.Cursor) Fail!void {
    const hello = try c.take(Hello);
    if (!mem.eql(u8, hello.protocol, protocol) or !mem.eql(u8, hello.name, cfg.peer.name)) return error.Wrong;
    peer.epoch = hello.epoch;
    peer.full = hello.seen.epoch != index.head.epoch;
    peer.acked = if (peer.full) 0 else hello.seen.seq;
    while (c.left.len > 0 and nmap < folder_map.len) : (nmap += 1) {
        const name = try c.take([]const u8);
        folder_map[nmap] = for (index.folders, 0..) |f, i| {
            if (mem.eql(u8, f.name, name)) break @intCast(i);
        } else nil;
    }
    clearChanged();
    for (index.firstId()..index.count()) |i| {
        const id: u32 = @intCast(i);
        // У принятого от пира номера нет, но всё потерявшему нужно и оно.
        if (peer.full or at(id).seq > peer.acked) scan.changed.add(id);
    }
    mem.sortUnstable(u32, scan.changed.items, {}, earlier);
    peer.first = scan.changed.items.len;
    peer.since = index.last_seq;
    push_left = push_most;
    scan.greeted = true;
    sys.say("peer connected", .{});
    if (index.bloated()) index.compact(peer.acked);
}

fn folderHere(theirs: u16) ?u32 {
    return if (theirs < nmap and folder_map[theirs] != nil) folder_map[theirs] else null;
}

fn onRequest(c: *sys.Cursor) Fail!void {
    const r = try c.take(Request);
    const start = hashes.items.len;
    hashes.addSlice(c.left[0 .. c.left.len / 8 * 8]);
    var s: Serve = .{ .token = r.token, .hashes = hashes.items[start..] };
    if (folderHere(r.folder)) |root| if (pull.fits(r.path)) {
        const id = index.internPath(root, r.path);
        if (mem.eql(u32, &at(id).ver, &r.ver) and at(id).kind == .file) {
            s.id = id;
            s.m = index.metaOf(id);
        }
    };
    serves.add(s);
}

fn message(kind: Kind, c: *sys.Cursor) Fail!void {
    if ((kind == .hello) == scan.greeted) return error.Wrong;
    switch (kind) {
        .hello => try onHello(c),
        .entries => {
            while (c.left.len > 0) {
                const r = try c.take(index.Record);
                if (folderHere(r.folder)) |root| pull.receive(&r, root);
            }
            peer.synced = null;
            index.save();
        },
        .synced => peer.synced = try c.take(u64),
        .request => try onRequest(c),
        .content => {
            const head = try c.take(Content);
            const root = folderHere(head.folder) orelse return;
            if (pull.fits(head.path)) pull.onContent(index.internPath(root, head.path), head.ver, c.left);
        },
        .data => {
            const head = try c.take(Data);
            if (head.token >= pull.needs.items.len) return error.Torn;
            pull.onData(head.token, head.off, c.left);
        },
        .end => {
            const head = try c.take(End);
            if (head.token >= pull.needs.items.len) return error.Torn;
            try pull.onEnd(head.token, head.ok == 1);
        },
        _ => return error.Torn,
    }
}

/// Разбирает целые сообщения из принятого.
fn parse() Fail!void {
    var c: sys.Cursor = .{ .left = in[in_head..][0..in_len] };
    while (c.left.len >= 4) {
        const size = mem.readInt(u32, c.left[0..4], .little);
        if (size == 0 or size > 256 << 20) return error.Torn;
        if (size > c.left.len - 4) break;
        var body: sys.Cursor = .{ .left = c.left[4..][0..size] };
        try message(try body.take(Kind), &body);
        c.left = c.left[4 + size ..];
    }
    in_head = if (c.left.len > 0) in_head + in_len - c.left.len else 0;
    in_len = c.left.len;
}

/// При ошибке буфер освободит разрыв соединения.
pub fn receiveAll() Fail!void {
    var top: usize = 0;
    var total: usize = 0;
    while (total < 4 << 20) {
        // Начало недочитанного двигается редко: копировать его при каждом чтении заметно.
        if (in_head > 2 * chunk) {
            @memmove(in[0..in_len], in[in_head..][0..in_len]);
            in_head = 0;
        }
        const place = in[in_head + in_len ..][0..chunk];
        const n = sys.check(linux.recvfrom(peer.fd, place.ptr, place.len, 0, null, null)) catch |e| if (e == error.AGAIN) break else return e;
        if (n == 0) return error.Closed;
        in_len += n;
        total += n;
        top = @max(top, in_head + in_len);
        try parse();
    }
    if (in_len == 0) sys.release(in[0..top]);
}

/// Содержимое без запроса; не вышло — его запросят.
fn push(id: u32) void {
    const fd = pull.openSame(id) catch return;
    defer sys.close(fd);
    const e = at(id);
    var path: index.PathBuf = undefined;
    const start = begin(.content);
    sys.put(&out, Content{ .folder = @intCast(index.rootOf(id)), .ver = e.ver, .path = index.pathOf(id, &path) });
    // Сразу на место, лишнее копирование заметно.
    const data: []const u8 = sys.readAt(fd, out.room(e.size), 0) catch "";
    const m: Meta = sys.metaOf(fd) catch .{};
    if (data.len == e.size and m.eql(index.metaOf(id))) {
        out.items.len += e.size;
        end(start);
    } else {
        out.items.len = start;
    }
}

/// Шлёт очередные блоки файла: true — кончился, false — буфер полон.
fn serve(s: *Serve, budget: *i64) Fail!bool {
    if (s.id == nil) return error.Changed;
    const fd = s.fd orelse try pull.openSame(s.id);
    s.fd = fd;
    while (s.off < s.m.size) {
        if (queued() >= out_high or budget.* <= 0) return false;
        const n: usize = @min(s.m.size - s.off, sys.block);
        budget.* -= @intCast(n);
        const start = begin(.data);
        sys.put(&out, Data{ .token = s.token, .off = s.off });
        const data: []const u8 = sys.readAt(fd, out.room(n), s.off) catch "";
        if (data.len < n) {
            out.items.len = start;
            break;
        }
        const theirs = s.off / sys.block * 8;
        if (theirs < s.hashes.len and mem.readInt(u64, s.hashes[theirs..][0..8], .little) == sys.hash(0, data)) {
            out.items.len = start;
        } else {
            out.items.len += n;
            end(start);
        }
        s.off += n;
    }
    const m: Meta = sys.metaOf(fd) catch .{};
    // Недочитанное из-за ошибки диска целым не назвать.
    if (s.off < s.m.size or !m.eql(s.m)) {
        scan.markDirty(s.id);
        return error.Changed;
    }
    return true;
}

fn feedIndex() void {
    // Больше batch файлов получатель без запроса не примет.
    var pushed: [pull.batch]u32 = undefined;
    var n: usize = 0;
    const start = begin(.entries);
    while (out.items.len - start < 64 << 10 and indexLeft()) {
        const id = scan.changed.items[changed_head];
        const first = changed_head < peer.first;
        changed_head += 1;
        const e = at(id);
        // Изменённая уже после соединения стоит в очереди ещё раз, дальше.
        if (first and e.seq > peer.since) continue;
        // И пока стояла, она могла прийти от самого пира.
        if (!peer.full and e.seq <= peer.acked) continue;
        if (e.state != .live and e.state != .dead) continue;
        index.encode(&out, id);
        if (first and peer.full or !e.isFile() or e.size > sys.block) continue;
        const cost = e.size + push_most / pull.batch;
        if (cost > push_left) continue;
        push_left -= cost;
        pushed[n] = id;
        n += 1;
    }
    end(start);
    for (pushed[0..n]) |id| push(id);
}

/// Наполняет исходящий буфер: сначала индекс, затем файлы по запросам.
pub fn feed() void {
    while (queued() < out_high and indexLeft()) feedIndex();
    if (!indexLeft()) {
        clearChanged();
        if (peer.told != index.last_seq) {
            peer.told = index.last_seq;
            send(.synced, index.last_seq);
            push_left = push_most;
        }
    }
    // Совпавшие блоки ничего не добавляют в буфер, поэтому прочитанное ограничено отдельно.
    var budget: i64 = 32 << 20;
    while (serve_head < serves.items.len and queued() < out_high and budget > 0) {
        const s = &serves.items[serve_head];
        const whole = if (serve(s, &budget)) |done| if (done) true else break else |_| false;
        if (s.fd) |fd| sys.close(fd);
        send(.end, End{ .token = s.token, .ok = @intFromBool(whole) });
        serve_head += 1;
    }
    if (serve_head == serves.items.len and serve_head > 0) clearServes();
    scan.dropDir();
}

pub fn rest() void {
    if (in_len == 0) sys.giveBack(in);
    out.rest();
    serves.rest();
    hashes.rest();
}

pub fn sendAll() Fail!void {
    while (queued() > 0) {
        const left = out.items[out_head..];
        out_head += sys.check(linux.sendto(peer.fd, left.ptr, left.len, linux.MSG.NOSIGNAL, null, 0)) catch |e| if (e == error.AGAIN) break else return e;
    }
    const left = queued();
    if (left == 0) {
        out_head = 0;
        out.items.len = 0;
    } else if (out_head > out_high) {
        @memmove(out.items[0..left], out.items[out_head..]);
        out_head = 0;
        out.items.len = left;
    }
}
