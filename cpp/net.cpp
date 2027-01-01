// Соединение с пиром: приветствие, индекс, запросы файлов.
module;
#include <cerrno>
#include <cstdio>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#ifndef TCP_RTO_MAX_MS
#define TCP_RTO_MAX_MS 44
#endif
export module net;
import std;
import sys;
import codec;
import config;
import index;
import scan;
import wire;
import pull;

// Очередь на отправку держится короткой, чтобы правка не ждала большой файл.
constexpr size_t OUT_HIGH = 256 << 10;
constexpr size_t CHUNK = 256 << 10;
constexpr u32 MESSAGE_MOST = 256 << 20;
// Сколько мелкого содержимого уходит вслед за объявлением, не дожидаясь запроса: на далёкой связи он стоит дороже.
constexpr i64 PUSH = 256 << 10;

consteval auto messages() {
    return std::define_static_array(std::meta::members_of(^^msg, std::meta::access_context::unchecked()) | std::views::filter(std::meta::is_class_type));
}

export class Link {
    const Config &cfg;
    Index &ix;
    Scanner &scan;
    Buf in, out;
    size_t in_head = 0, out_head = 0;

    // То, что живёт не дольше соединения.
    struct Session {
        Fd fd;
        bool connected = false, incoming = false;
        bool full = false; // индекс нужен пиру целиком
        // Сколько первых в changed легло туда при соединении и последний seq на тот момент.
        u64 first = 0, since = 0;
        u64 epoch = 0, acked = 0;
        std::optional<u64> synced; // до какого номера индекс пира уже весь здесь
        std::optional<u64> sent;   // что объявлено последним Synced
        std::vector<u32> folders;  // номер папки у пира → у нас, NIL — такой нет
    } peer;

    struct Serve {
        u32 token;
        u32 id = NIL;
        Fd fd;
        Meta m;
        size_t hashes = 0;
        u64 count = 0, off = 0;
    };
    std::vector<Serve> serves;
    size_t serve_head = 0;
    Buf serve_hashes;
    i64 budget = 0, push_left = 0;

public:
    Puller pull;

    Link(const Config &cfg, Index &ix, Scanner &scan) : cfg(cfg), ix(ix), scan(scan), pull(ix, scan, out, cfg.name) {}

    int fd() const { return peer.fd; }
    bool connected() const { return peer.connected; }
    bool incoming() const { return peer.incoming; }
    bool queued() const { return out.size() > out_head; }
    bool more_to_send() const { return serve_head < serves.size() || index_left(); }
    // Когда ставить принятое, не дожидаясь пачки.
    std::optional<i64> next_commit() const { return peer.synced ? pull.next_commit() : std::nullopt; }
    bool all_sent() const { return peer.synced && !index_left() && out.empty(); }

    static void tune(int fd) {
        constexpr int opts[][3]{{IPPROTO_TCP, TCP_NODELAY, 1}, {SOL_SOCKET, SO_KEEPALIVE, 1}, {IPPROTO_TCP, TCP_KEEPIDLE, 60},
                                {IPPROTO_TCP, TCP_KEEPINTVL, 15}, {IPPROTO_TCP, TCP_KEEPCNT, 4}, {IPPROTO_TCP, TCP_USER_TIMEOUT, 300'000},
                                {IPPROTO_TCP, TCP_NOTSENT_LOWAT, 128 << 10},
                                // Иначе после пропажи сети следующая попытка будет через столько же, сколько её не было.
                                {IPPROTO_TCP, TCP_RTO_MAX_MS, 2000}};
        for (const auto &[level, name, value] : opts) setsockopt(fd, level, name, &value, sizeof value);
        // cubic принимает потери и дрожь задержки за затор. Без модуля tcp_bbr останется он.
        setsockopt(fd, IPPROTO_TCP, TCP_CONGESTION, "bbr", 3);
    }

    // Соединение начато, но ещё не установлено.
    void adopt(Fd fd, bool incoming) {
        peer.fd = std::move(fd);
        peer.incoming = incoming;
    }

    void greet() {
        peer.connected = true;
        const Frame frame(out, msg::Hello{PROTOCOL, cfg.name, {}});
        put(out, Meeting{ix.epoch(), ix.peer_epoch(), ix.peer_seq(), {}});
        for (const Folder &f : ix.folders) put(out, string_view(f.name));
    }

    // keep: принятое ещё годится.
    void disconnect(Err e, bool keep) {
        if (!keep) pull.drop_partial();
        if (!peer.fd) return;
        if (ix.greeted) std::println(stderr, "peer disconnected: {}", reason(e));
        peer = {};
        ix.greeted = false;
        in.clear();
        in_head = 0;
        out.clear();
        out_head = 0;
        clear_serves();
        clear_changed();
        pull.reset(keep);
        ix.save();
    }

    // Принятое от пира доводит до диска.
    void land() {
        if (!peer.synced) return;
        if (pull.pull()) ix.set_seen(peer.epoch, *peer.synced);
        ix.save();
    }

    Result<> receive_all() {
        Result<> end;
        size_t top = 0;
        for (size_t total = 0; total < 4 << 20 && end;) {
            // Начало недочитанного двигается редко: копировать его при каждом чтении заметно.
            if (in_head > 2 * CHUNK) {
                in.shift(in_head);
                in_head = 0;
            }
            const ssize_t n = recv(peer.fd, in.room(CHUNK), CHUNK, 0);
            if (n < 0 && errno == EAGAIN) break;
            if (n <= 0) {
                end = Bad(n ? last_error() : Err::closed);
                break;
            }
            in.grow(size_t(n));
            total += size_t(n);
            top = std::max(top, in.size());
            Reader r{in.view(in_head)};
            while (r.rest.size() >= 4) {
                const u32 size = load<u32>(r.rest.data());
                if (!size || size > MESSAGE_MOST) return Bad(Err::torn);
                if (size > r.rest.size() - 4) break;
                r.take(4);
                if (const auto done = message(r.take(size)); !done) return done;
            }
            in_head = in.size() - r.rest.size();
            if (r.rest.empty()) {
                in.cut(0);
                in_head = 0;
            }
        }
        if (in.empty()) in.clear(top);
        return end;
    }

    // Наполняет исходящий буфер: сначала индекс, затем файлы по запросам.
    void feed() {
        while (out.size() - out_head < OUT_HIGH && index_left()) feed_index();
        if (!index_left()) {
            clear_changed();
            if (peer.sent != ix.last_seq) {
                peer.sent = ix.last_seq;
                say(out, msg::Synced{ix.last_seq});
                push_left = PUSH;
            }
        }
        // Совпавшие блоки ничего не добавляют в буфер, поэтому прочитанное ограничено отдельно.
        budget = 32 << 20;
        while (serve_head < serves.size() && room()) {
            Serve &s = serves[serve_head];
            const auto over = serve(s);
            if (over && !*over) break;
            s.fd.reset();
            say(out, msg::End{s.token, over.has_value()});
            serve_head++;
        }
        if (serve_head == serves.size() && serve_head) clear_serves();
        scan.drop_dir();
    }

    Result<> send_all() {
        while (queued()) {
            const ssize_t n = ::send(peer.fd, out.data() + out_head, out.size() - out_head, MSG_NOSIGNAL);
            if (n < 0 && errno == EAGAIN) break;
            if (n < 0) return Bad(last_error());
            out_head += size_t(n);
        }
        if (!queued()) out.cut(0);
        else if (out_head > OUT_HIGH) out.shift(out_head);
        else return {};
        out_head = 0;
        return {};
    }

    void rest() {
        in.rest();
        out.rest();
        if (!serves.empty()) return;
        serves.shrink_to_fit();
        serve_hashes.rest();
    }

private:
    bool index_left() const { return ix.changed_head < ix.changed.size(); }
    bool room() const { return out.size() - out_head < OUT_HIGH && budget > 0; }

    void clear_serves() {
        serves.clear();
        serve_hashes.clear();
        serve_head = 0;
    }
    void clear_changed() {
        ix.changed.clear();
        ix.changed_head = 0;
        peer.first = 0;
    }

    // ---- Приём ----

    Result<> message(string_view frame) {
        const u8 tag = u8(frame[0]);
        if ((tag == msg::Hello::tag) == ix.greeted) return Bad(Err::wrong);
        Reader r{frame.substr(1)};
        template for (constexpr auto type : messages()) {
            using T = [:type:];
            if (tag != T::tag) continue;
            const T m = r.get<T>();
            // Чужое приветствие может быть и непохожим на наше.
            return r.bad && !std::same_as<T, msg::Hello> ? Bad(Err::torn) : on(m);
        }
        return Bad(Err::torn);
    }

    Result<> on(const msg::Hello &m) {
        if (m.protocol != PROTOCOL || m.name != cfg.peer) return Bad(Err::wrong);
        Reader r{m.rest};
        const auto met = r.get<Meeting>();
        for (Reader names{met.folders}; !names.rest.empty() && peer.folders.size() <= 0xffff; r.bad |= names.bad) {
            const auto f = std::ranges::find(ix.folders, names.get<string_view>(), &Folder::name);
            peer.folders.push_back(f == ix.folders.end() ? NIL : u32(f - ix.folders.begin()));
        }
        if (r.bad) return Bad(Err::torn);
        peer.epoch = met.epoch;
        peer.full = met.seen_epoch != ix.epoch();
        peer.acked = peer.full ? 0 : met.seen_seq;
        clear_changed();
        for (u32 id : ix.ids()) {
            if (peer.full || ix[id].seq > peer.acked) ix.changed.push(id);
        }
        // Папки, удаления и принятое от пира — по номеру; своё — как менялось, иначе ссылка в .git обгонит свои объекты.
        std::ranges::sort(ix.changed, {}, [&](u32 id) {
            const Entry &e = ix[id];
            return e.seq && e.live() && e.kind != Kind::dir ? 1ull << 63 | e.seq : id;
        });
        peer.first = ix.changed.size();
        peer.since = ix.last_seq;
        peer.sent.reset();
        push_left = PUSH;
        ix.greeted = true;
        std::println(stderr, "peer connected");
        if (ix.bloated()) ix.compact(peer.acked);
        return {};
    }

    u32 folder_here(u16 theirs) const { return theirs < peer.folders.size() ? peer.folders[theirs] : NIL; }

    Result<> on(const msg::Entries &m) {
        for (Reader r{m.recs}; !r.rest.empty();) {
            const Rec rec = r.get<Rec>();
            if (r.bad) return Bad(Err::torn);
            if (const u32 f = folder_here(rec.folder); f != NIL) pull.receive(rec, f);
        }
        peer.synced.reset();
        ix.save();
        return {};
    }

    Result<> on(const msg::Synced &m) {
        peer.synced = m.seq;
        return {};
    }

    Result<> on(const msg::Request &m) {
        Serve s{.token = m.token, .fd = {}, .m = {}, .hashes = serve_hashes.size(), .count = m.hashes.size() / 8};
        serve_hashes.append(m.hashes.substr(0, s.count * 8));
        if (const u32 f = folder_here(m.folder); f != NIL && fits(m.path)) {
            const u32 id = ix.intern_path(f, m.path);
            if (ix[id].ver == m.ver && ix[id].kind == Kind::file) {
                s.id = id;
                s.m = ix.meta(id);
            }
        }
        serves.push_back(std::move(s));
        return {};
    }

    Result<> on(const msg::Content &m) {
        if (const u32 f = folder_here(m.folder); f != NIL && fits(m.path)) pull.on_content(ix.intern_path(f, m.path), m);
        return {};
    }

    template <class T> requires std::same_as<T, msg::Data> || std::same_as<T, msg::End> Result<> on(const T &m) {
        if (!pull.knows(m.token)) return Bad(Err::torn);
        pull.on(m);
        return {};
    }

    // ---- Отправка ----

    void feed_index() {
        // Больше BATCH файлов получатель без запроса не примет.
        std::inplace_vector<u32, BATCH> pushed;
        {
            const Frame frame(out, msg::Entries{});
            while (frame.size() < 64 << 10 && index_left()) {
                const u32 id = ix.changed[ix.changed_head];
                const bool first = ix.changed_head++ < peer.first;
                const Entry &e = ix[id];
                // Изменённая уже после соединения стоит в очереди ещё раз, дальше.
                if (first && e.seq > peer.since) continue;
                if (!e.live() && e.state != State::dead || !peer.full && e.seq <= peer.acked) continue;
                Path path;
                put(out, ix.rec(id, path));
                const i64 cost = i64(e.size) + PUSH / i64(BATCH);
                if (first && peer.full || !e.live() || e.kind != Kind::file || e.size > BLOCK || cost > push_left) continue;
                push_left -= cost;
                pushed.push_back(id);
            }
        }
        for (u32 id : pushed) push(id);
    }

    // Содержимое без запроса; не вышло — его запросят.
    void push(u32 id) {
        const auto fd = pull.open_same(id);
        if (!fd) return;
        const Entry &e = ix[id];
        const Path path = ix.path_of(id);
        Frame frame(out, msg::Content{u16(ix.root(id)), e.ver, path.z(), {}});
        // Сразу на место, лишнее копирование заметно.
        if (pread_all(*fd, out.room(e.size), e.size, 0) == e.size && stat_fd(*fd) == ix.meta(id)) out.grow(e.size);
        else frame.cancel();
    }

    // Шлёт очередные блоки файла; true — он кончился, false — буфер полон.
    Result<bool> serve(Serve &s) {
        if (s.id == NIL) return Bad(Err::changed);
        if (!s.fd) {
            auto fd = pull.open_same(s.id);
            if (!fd) return Bad(fd.error());
            s.fd = std::move(*fd);
        }
        while (s.off < s.m.size) {
            if (!room()) return false;
            const size_t n = std::min(s.m.size - s.off, BLOCK);
            const u64 i = s.off / BLOCK;
            budget -= i64(n);
            Frame frame(out, msg::Data{s.token, s.off, {}});
            char *p = out.room(n);
            const bool whole = pread_all(s.fd, p, n, i64(s.off)) == n;
            if (whole && (i >= s.count || load<u64>(&serve_hashes[s.hashes + i * 8]) != xxh64({p, n}))) out.grow(n);
            else frame.cancel();
            if (!whole) break;
            s.off += n;
        }
        // Недочитанное из-за ошибки диска целым не назвать.
        if (s.off == s.m.size && stat_fd(s.fd) == s.m) return true;
        scan.mark_dirty(s.id);
        return Bad(Err::changed);
    }
};
