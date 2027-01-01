// Соединение с пиром: приветствие, индекс, запросы файлов.
#include "ms.h"
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>

// Очередь на отправку держится короткой, чтобы правка не ждала большой файл.
#define OUT_HIGH (256 << 10)
#define CHUNK (256 << 10)
#define PROTOCOL "mini-sync 2"
// Сколько мелкого содержимого уходит вслед за объявлением, не дожидаясь запроса: на далёкой связи он стоит дороже.
#define PUSH (256 << 10)
#ifndef TCP_RTO_MAX_MS
#define TCP_RTO_MAX_MS 44
#endif

typedef struct { u32 token, id; int fd; Meta m; size_t hashes; u64 count, off; } Serve;

Peer peer = { .fd = -1 };
// Номер папки у пира → у нас, -1 — такой нет.
static int peer_map[1 << 16];
static u32 nmap;
static u8 *inb;
static size_t in_head, in_len;
Buf outb;
static size_t out_head;
static Serve *serves;
static size_t serve_head, nserves;
static Buf serve_hashes;
static i64 budget;
static u64 push_left;

void init_net(void) {
    inb = reserve(1ull << 30);
    serves = reserve(1ull << 34);
}

size_t frame(u8 kind) {
    size_t at = outb.len;
    put32(&outb, 0);
    put8(&outb, kind);
    return at;
}
void end_frame(size_t at) {
    u32 len = outb.len - at - 4;
    memcpy(outb.p + at, &len, 4);
}
size_t queued(void) { return outb.len - out_head; }

static bool index_left(void) { return changed_head < nchanged; }
bool more_to_send(void) { return serve_head < nserves || index_left(); }
bool all_sent(void) { return peer.has_synced && !index_left() && !outb.len; }

void tune(int fd) {
    int opts[][3] = { { IPPROTO_TCP, TCP_NODELAY, 1 }, { SOL_SOCKET, SO_KEEPALIVE, 1 }, { IPPROTO_TCP, TCP_KEEPIDLE, 60 },
                      { IPPROTO_TCP, TCP_KEEPINTVL, 15 }, { IPPROTO_TCP, TCP_KEEPCNT, 4 }, { IPPROTO_TCP, TCP_USER_TIMEOUT, 300000 },
                      { IPPROTO_TCP, TCP_NOTSENT_LOWAT, 128 << 10 },
                      // Иначе после пропажи сети следующая попытка будет через столько же, сколько её не было.
                      { IPPROTO_TCP, TCP_RTO_MAX_MS, 2000 } };
    for (size_t i = 0; i < sizeof opts / sizeof *opts; i++) setsockopt(fd, opts[i][0], opts[i][1], &opts[i][2], sizeof(int));
    // cubic принимает потери и дрожь задержки за затор. Без модуля tcp_bbr останется он.
    setsockopt(fd, IPPROTO_TCP, TCP_CONGESTION, "bbr", 3);
}

void greet(void) {
    peer.connected = true;
    size_t at = frame(HELLO);
    put_text(&outb, PROTOCOL, strlen(PROTOCOL));
    put_text(&outb, cfg.name, strlen(cfg.name));
    put64(&outb, epoch);
    put64(&outb, peer_epoch);
    put64(&outb, peer_seq);
    for (u32 f = 0; f < nfolders; f++) put_text(&outb, folders[f].name, strlen(folders[f].name));
    end_frame(at);
}

static void clear_serves(void) {
    release(serves, nserves * sizeof *serves);
    clear(&serve_hashes);
    serve_head = nserves = 0;
}
static void clear_changed(void) {
    release(changed, nchanged * sizeof *changed);
    changed_head = nchanged = peer.first = 0;
}

void disconnect(i64 e, bool keep) {
    if (!keep) drop_partial();
    if (peer.fd < 0) return;
    if (greeted) fprintf(stderr, "peer disconnected: %s\n", reason(e));
    close(peer.fd);
    for (size_t i = serve_head; i < nserves; i++)
        if (serves[i].fd >= 0) close(serves[i].fd);
    peer = (Peer){ .fd = -1 };
    greeted = false;
    nmap = 0;
    release(inb, in_head + in_len);
    in_head = in_len = 0;
    clear(&outb);
    out_head = 0;
    clear_serves();
    clear_changed();
    reset_needs(keep);
    save();
}

static bool take_text(Cur *c, const char *want) {
    size_t n = get16(c);
    const u8 *p = get(c, n);
    return n == strlen(want) && !memcmp(p, want, n);
}

// Папки, удаления и принятое от пира — по номеру; своё — как менялось, иначе ссылка в .git обгонит свои объекты.
static u64 turn(u32 id) {
    const Entry *e = &ents[id];
    return e->seq && e->state == LIVE && e->kind != K_DIR ? 1ull << 63 | e->seq : id;
}
static int by_turn(const void *a, const void *b) {
    u64 x = turn(*(const u32 *)a), y = turn(*(const u32 *)b);
    return (x > y) - (x < y);
}

static i64 on_hello(Cur *c) {
    if (!take_text(c, PROTOCOL) || !take_text(c, cfg.peer)) return E_WRONG;
    peer.epoch = get64(c);
    peer.full = get64(c) != epoch;
    u64 acked = get64(c);
    peer.acked = peer.full ? 0 : acked;
    while (left(c) && nmap < sizeof peer_map / sizeof *peer_map) {
        size_t n = get16(c);
        const u8 *name = get(c, n);
        int f = nfolders - 1;
        while (f >= 0 && (strlen(folders[f].name) != n || memcmp(folders[f].name, name, n))) f--;
        peer_map[nmap++] = f;
    }
    if (c->bad) return E_TORN;
    clear_changed();
    for (u32 id = nfolders; id < nents; id++) {
        if (peer.full || ents[id].seq > peer.acked) changed[nchanged++] = id;
    }
    qsort(changed, nchanged, sizeof *changed, by_turn);
    peer.first = nchanged;
    peer.since = last_seq;
    peer.sent_seq = 0;
    push_left = PUSH;
    greeted = true;
    fprintf(stderr, "peer connected\n");
    if (bloated()) compact(peer.acked);
    return 0;
}

static int folder_here(u16 theirs) { return theirs < nmap ? peer_map[theirs] : -1; }

static void on_request(Cur *c) {
    Serve s = { .token = get32(c), .id = NIL, .fd = -1 };
    int f = folder_here(get16(c));
    u32 v0 = get32(c), v1 = get32(c);
    size_t len = get16(c);
    const char *path = (char *)get(c, len);
    s.count = left(c) / 8;
    s.hashes = serve_hashes.len;
    put(&serve_hashes, get(c, s.count * 8), s.count * 8);
    if (f >= 0 && fits(path, len)) {
        u32 id = intern_path(f, path, len);
        Entry *e = &ents[id];
        if (e->ver[0] == v0 && e->ver[1] == v1 && e->kind == K_FILE) {
            s.id = id;
            s.m = meta_of(id);
        }
    }
    serves[nserves++] = s;
}

static i64 message(u8 kind, Cur *c) {
    if ((kind == HELLO) == greeted) return E_WRONG;
    switch (kind) {
    case HELLO: return on_hello(c);
    case ENTRIES:
        while (left(c)) {
            Rec r = get_rec(c);
            if (c->bad) return E_TORN;
            int f = folder_here(r.folder);
            if (f >= 0) receive(&r, f);
        }
        peer.has_synced = false;
        save();
        return 0;
    case SYNCED:
        peer.synced = get64(c);
        peer.has_synced = true;
        break;
    case REQUEST: on_request(c); break;
    case CONTENT: {
        int f = folder_here(get16(c));
        u32 v0 = get32(c), v1 = get32(c);
        size_t len = get16(c);
        const char *path = (char *)get(c, len);
        if (!c->bad && f >= 0 && fits(path, len)) on_content(intern_path(f, path, len), v0, v1, c->p, left(c));
        break;
    }
    case DATA:
    case END: {
        u32 n = get32(c);
        u64 off = kind == DATA ? get64(c) : 0;
        if (c->bad || !is_asked(n)) return E_TORN;
        if (kind == DATA) on_data(n, off, c->p, left(c));
        else on_end(n, get8(c) == 1);
        break;
    }
    default: return E_TORN;
    }
    return c->bad ? E_TORN : 0;
}

i64 receive_all(void) {
    i64 end = 0;
    size_t top = 0;
    for (size_t total = 0; total < 4 << 20 && !end;) {
        // Начало недочитанного двигается редко: копировать его при каждом чтении заметно.
        if (in_head > 2 * CHUNK) {
            memmove(inb, inb + in_head, in_len);
            in_head = 0;
        }
        i64 n = R(recv(peer.fd, inb + in_head + in_len, CHUNK, 0));
        if (n == -EAGAIN) break;
        if (n <= 0) {
            end = n ? n : E_CLOSED;
            break;
        }
        in_len += n;
        total += n;
        top = max(top, in_head + in_len);
        Cur c = { inb + in_head, inb + in_head + in_len, false };
        const u8 *done = c.p;
        while (left(&c) >= 4) {
            u32 size = get32(&c);
            if (!size || size > 256 << 20) return E_TORN;
            if (size > left(&c)) break;
            Cur body = { c.p, c.p + size, false };
            i64 e = message(get8(&body), &body);
            if (e < 0) return e;
            done = c.p += size;
        }
        in_len = c.end - done;
        in_head = in_len ? done - inb : 0;
    }
    if (!in_len) release(inb, top);
    return end;
}

static bool feed_entry(u32 id) {
    Entry *e = &ents[id];
    if (e->state != LIVE && e->state != DEAD || !peer.full && e->seq <= peer.acked) return false;
    encode(&outb, id);
    return true;
}

// Содержимое без запроса; не вышло — его запросят.
static void push(u32 id) {
    int fd = open_same(id);
    if (fd < 0) return;
    Entry *e = &ents[id];
    Meta m;
    char path[PATH];
    size_t len = path_of(id, path), at = frame(CONTENT);
    put16(&outb, root_of(id));
    put32(&outb, e->ver[0]);
    put32(&outb, e->ver[1]);
    put_text(&outb, path, len);
    // Сразу на место, лишнее копирование заметно.
    if (pread_all(fd, room(&outb, e->size), e->size, 0) == (i64)e->size && !stat_fd(fd, &m) && same_meta(m, meta_of(id))) {
        outb.len += e->size;
        end_frame(at);
    } else {
        outb.len = at;
    }
    close(fd);
}

// Шлёт очередные блоки файла: 1 — кончился, 0 — буфер полон, меньше нуля — ошибка.
static i64 serve(Serve *s) {
    if (s->id == NIL) return E_CHANGED;
    if (s->fd < 0) {
        i64 fd = open_same(s->id);
        if (fd < 0) return fd;
        s->fd = fd;
    }
    while (s->off < s->m.size) {
        if (queued() >= OUT_HIGH || budget <= 0) return 0;
        size_t n = min(s->m.size - s->off, (u64)BLOCK);
        budget -= n;
        size_t at = frame(DATA);
        put32(&outb, s->token);
        put64(&outb, s->off);
        u8 *p = room(&outb, n);
        u64 i = s->off / BLOCK, theirs = 0;
        bool whole = pread_all(s->fd, p, n, s->off) == (i64)n;
        if (whole && i < s->count) memcpy(&theirs, serve_hashes.p + s->hashes + i * 8, 8);
        if (whole && (i >= s->count || theirs != xxh64(p, n, 0))) {
            outb.len += n;
            end_frame(at);
        } else {
            outb.len = at;
        }
        if (!whole) break;
        s->off += n;
    }
    Meta m;
    // Недочитанное из-за ошибки диска целым не назвать.
    if (s->off < s->m.size || stat_fd(s->fd, &m) || !same_meta(m, s->m)) {
        mark_dirty(s->id);
        return E_CHANGED;
    }
    return 1;
}

// Наполняет исходящий буфер: сначала индекс, затем файлы по запросам.
void feed(void) {
    while (queued() < OUT_HIGH && index_left()) {
        // Больше BATCH файлов получатель без запроса не примет.
        u32 pushed[BATCH], n = 0;
        size_t at = frame(ENTRIES);
        while (outb.len - at < 64 << 10 && index_left()) {
            u32 id = changed[changed_head];
            bool first = changed_head++ < peer.first;
            // Изменённая уже после соединения стоит в очереди ещё раз, дальше.
            if (first && ents[id].seq > peer.since) continue;
            if (!feed_entry(id) || first && peer.full) continue;
            Entry *e = &ents[id];
            u64 cost = e->size + PUSH / BATCH;
            if (e->state != LIVE || e->kind != K_FILE || e->size > BLOCK || cost > push_left) continue;
            push_left -= cost;
            pushed[n++] = id;
        }
        end_frame(at);
        for (u32 i = 0; i < n; i++) push(pushed[i]);
    }
    if (!index_left()) {
        clear_changed();
        if (peer.sent_seq != last_seq + 1) {
            peer.sent_seq = last_seq + 1;
            size_t at = frame(SYNCED);
            put64(&outb, last_seq);
            end_frame(at);
            push_left = PUSH;
        }
    }
    // Совпавшие блоки ничего не добавляют в буфер, поэтому прочитанное ограничено отдельно.
    budget = 32 << 20;
    while (serve_head < nserves && queued() < OUT_HIGH && budget > 0) {
        Serve *s = &serves[serve_head];
        i64 r = serve(s);
        if (!r) break;
        if (s->fd >= 0) close(s->fd);
        size_t at = frame(END);
        put32(&outb, s->token);
        put8(&outb, r > 0);
        end_frame(at);
        serve_head++;
    }
    if (serve_head == nserves && nserves) clear_serves();
    drop_dir();
}

void rest_net(void) {
    if (!in_len) give_back(inb);
    if (!outb.len) give_back(outb.p);
    if (nserves) return;
    give_back(serves);
    give_back(serve_hashes.p);
}

i64 send_all(void) {
    while (out_head < outb.len) {
        i64 n = R(send(peer.fd, outb.p + out_head, outb.len - out_head, MSG_NOSIGNAL));
        if (n == -EAGAIN) break;
        if (n < 0) return n;
        out_head += n;
    }
    if (out_head == outb.len) {
        outb.len = out_head = 0;
    } else if (out_head > OUT_HIGH) {
        outb.len -= out_head;
        memmove(outb.p, outb.p + out_head, outb.len);
        out_head = 0;
    }
    return 0;
}
