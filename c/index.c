// Дерево всех папок в плоских массивах и его журнал на диске.
#include "ms.h"

Entry *ents;
u32 nents;
u64 last_seq;
static Buf names; // имена и цели симлинков, каждая строка с нулём на конце
static u32 *table;
static size_t slots;

bool names_have(const char *part) { return memmem(names.p, names.len, part, strlen(part)); }
const char *name_of(u32 id) { return (char *)names.p + ents[id].name; }

static const char *target_of(u32 id, size_t *len) {
    Entry *e = &ents[id];
    bool link = e->kind == K_LINK && e->state == LIVE;
    *len = link ? e->size : 0;
    return link ? (char *)names.p + e->mtime : "";
}
bool same_target(u32 id, const char *target, size_t len) {
    size_t n;
    const char *ours = target_of(id, &n);
    return n == len && !memcmp(ours, target, n);
}

static u32 add_name(const char *s, size_t len) {
    if (names.len + len >= NIL) die("too many names");
    u32 at = names.len;
    put(&names, s, len);
    put8(&names, 0);
    return at;
}

static u32 push_entry(u32 parent, const char *name, size_t len) {
    if (!ents) ents = reserve(sizeof(Entry) << 27);
    if (nents == 1 << 27) die("too many files");
    ents[nents] = (Entry){ .parent = parent, .next = NIL, .child = NIL, .name = add_name(name, len), .name_len = len, .wd = -1 };
    return nents++;
}

void add_root(void) {
    u32 id = push_entry(nents, "", 0);
    ents[id].kind = K_DIR;
    ents[id].state = LIVE;
}

static u32 *slot(u32 parent, const char *name, size_t len) {
    for (size_t i = xxh64(name, len, parent);; i++) {
        u32 *s = &table[i & (slots - 1)];
        if (*s == NIL) return s;
        Entry *e = &ents[*s];
        if (e->parent == parent && e->name_len == len && !memcmp(name_of(*s), name, len)) return s;
    }
}

// NIL, если такого имени ещё не встречалось.
u32 find_child(u32 parent, const char *name, size_t len) { return slots ? *slot(parent, name, len) : NIL; }

u32 intern(u32 parent, const char *name, size_t len) {
    if (nents * 2ull >= slots) {
        slots = slots ? slots * 2 : 1024;
        free(table);
        table = malloc(slots * sizeof *table);
        if (!table) die("out of memory");
        memset(table, 0xff, slots * sizeof *table);
        for (u32 i = 0; i < nents; i++)
            if (!is_root(i)) *slot(ents[i].parent, name_of(i), ents[i].name_len) = i;
    }
    u32 *s = slot(parent, name, len);
    if (*s != NIL) return *s;
    u32 id = *s = push_entry(parent, name, len);
    ents[id].next = ents[parent].child;
    ents[parent].child = id;
    return id;
}

u32 intern_path(u32 id, const char *path, size_t len) {
    for (const char *end = path + len;;) {
        const char *slash = memchr(path, '/', end - path);
        id = intern(id, path, (slash ? slash : end) - path);
        if (!slash) return id;
        path = slash + 1;
    }
}

u32 root_of(u32 id) {
    while (!is_root(id)) id = ents[id].parent;
    return id;
}

// Путь от корня папки; в индекс не попадают пути длиннее PATH.
size_t path_of(u32 id, char *out) {
    size_t n = 0;
    for (u32 i = id; !is_root(i); i = ents[i].parent) n += ents[i].name_len + 1;
    if (n) n--;
    char *p = out + n;
    *p = 0;
    for (u32 i = id; !is_root(i); i = ents[i].parent) {
        p -= ents[i].name_len;
        memcpy(p, name_of(i), ents[i].name_len);
        if (p > out) *--p = '/';
    }
    return n;
}

void set_entry(u32 id, u8 state, Meta m, const char *target, size_t len) {
    Entry *e = &ents[id];
    e->state = state;
    e->kind = m.kind;
    e->mode = m.mode;
    e->size = m.size;
    e->mtime = m.mtime;
    e->ino = m.ino;
    if (m.kind == K_LINK && state == LIVE) {
        e->size = len;
        e->mtime = add_name(target, len);
    }
}

// То же, что вернёт stat_at, если файл на диске не трогали.
Meta meta_of(u32 id) {
    Entry *e = &ents[id];
    bool link = e->kind == K_LINK && e->state != DEAD;
    return (Meta){ link ? 0 : e->size, link ? 0 : e->mtime, e->mode & ~(SWAPPED | TOUCHED), e->kind, e->kind == K_FILE ? e->ino : 0 };
}

void encode(Buf *out, u32 id) {
    Entry *e = &ents[id];
    Meta m = meta_of(id);
    char path[PATH];
    size_t len = path_of(id, path), tlen;
    const char *target = target_of(id, &tlen);
    put16(out, root_of(id));
    put8(out, e->state);
    put8(out, e->kind);
    put16(out, e->mode & ~TOUCHED);
    put64(out, m.size);
    put64(out, m.mtime);
    put32(out, e->ver[0]);
    put32(out, e->ver[1]);
    put64(out, e->seq);
    put_text(out, path, len);
    put_text(out, target, tlen);
}

Rec get_rec(Cur *c) {
    Rec r;
    r.folder = get16(c);
    r.state = get8(c);
    r.m.kind = get8(c);
    r.m.mode = get16(c);
    r.m.size = get64(c);
    r.m.mtime = get64(c);
    r.m.ino = 0;
    r.ver[0] = get32(c);
    r.ver[1] = get32(c);
    r.seq = get64(c);
    r.path_len = get16(c);
    r.path = (char *)get(c, r.path_len);
    r.target_len = get16(c);
    r.target = (char *)get(c, r.target_len);
    return r;
}

// ---- Журнал ----
// Без fsync: порядок с переименованиями файлов держит сама ФС, она у них общая.

#define MAGIC "mini-sync journal 1\n"
#define TOMBSTONE (30 * 86400 * SECOND)

static const char *jpath;
static int jfd = -1;
Buf jbuf;
static size_t jsize, jbase; // jbase — размер после последнего сжатия
u64 epoch;
// Чей индекс и до какого номера уже применён.
u64 peer_epoch, peer_seq;
// Хеш папок и правил, при которых он применялся.
static u64 rules_hash;
// Загрузка системы, при которой журнал пишется.
static u64 boot;

static size_t seal(u8 kind) {
    size_t at = jbuf.len;
    put64(&jbuf, 0);
    put8(&jbuf, kind);
    return at;
}
static void sealed(size_t at) {
    u32 len = jbuf.len - at - 8, sum = xxh64(jbuf.p + at + 8, len, 0);
    memcpy(jbuf.p + at, &len, 4);
    memcpy(jbuf.p + at + 4, &sum, 4);
}
static void log_pair(u8 kind, u64 a, u64 b) {
    size_t at = seal(kind);
    put64(&jbuf, a);
    put64(&jbuf, b);
    sealed(at);
}
static void log_head(void) {
    size_t at = seal('H');
    put64(&jbuf, epoch);
    put64(&jbuf, rules_hash);
    put64(&jbuf, boot);
    sealed(at);
}
void log_entry(u32 id) {
    size_t at = seal('E');
    encode(&jbuf, id);
    put64(&jbuf, ents[id].ino);
    sealed(at);
}

void set_seen(u64 of, u64 seq) {
    if (of == peer_epoch && seq == peer_seq) return;
    peer_epoch = of;
    peer_seq = seq;
    log_pair('S', of, seq);
}

// При других папках или правилах индекс пира нужен заново: пропущенное раньше не хранится.
void set_rules_hash(u64 h) {
    if (h == rules_hash) return;
    rules_hash = h;
    log_head();
    set_seen(0, 0);
}

void save(void) {
    if (!jbuf.len) return;
    // Дальше индекс разошёлся бы с диском.
    if (write_all(jfd, jbuf.p, jbuf.len) < 0) die("cannot write the journal: %m");
    jsize += jbuf.len;
    clear(&jbuf);
}

static int append_to(const char *path) {
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0) die("%s: %m", path);
    return fd;
}

// acked — до какого номера наш индекс применил пир: старые удаления, о которых он знает, не нужны.
void compact(u64 acked) {
    char tmp[2 * PATH];
    snprintf(tmp, sizeof tmp, "%s.new", jpath);
    unlink(tmp);
    if (jfd >= 0) close(jfd);
    jfd = append_to(tmp);
    jbuf.len = 0;
    jsize = 0;
    put(&jbuf, MAGIC, strlen(MAGIC));
    log_head();
    log_pair('S', peer_epoch, peer_seq);
    for (u32 f = 0; f < nfolders; f++) {
        size_t at = seal('F');
        put(&jbuf, folders[f].name, strlen(folders[f].name));
        sealed(at);
    }
    i64 old = now_ns() - TOMBSTONE;
    for (u32 id = nfolders; id < nents; id++) {
        Entry *e = &ents[id];
        bool forget = e->state == DEAD && e->mtime < old && e->seq <= acked;
        if ((e->ver[0] || e->ver[1]) && !forget) log_entry(id);
        if (jbuf.len > 1 << 20) save();
    }
    save();
    // Имена всего, что в журнале, должны попасть на диск раньше него: иначе после обрыва пропажа сошла бы за удаление.
    if (syncfs(jfd) < 0 || rename(tmp, jpath) < 0) die("cannot write the journal: %m");
    jbase = jsize;
}

bool bloated(void) { return jsize > jbase * 2 + (16 << 20); }

void open_journal(const char *path) {
    jpath = path;
    Buf data = { 0 };
    read_file("/proc/sys/kernel/random/boot_id", &data);
    boot = xxh64(data.p, data.len, 0);
    data.len = 0;
    read_file(path, &data);
    u64 written = 0;
    // Номера папок в журнале — от того запуска, который его писал.
    static i64 map[1 << 16];
    u32 nmap = 0;
    size_t live = 0, head = strlen(MAGIC);
    bool torn = false, same = true;
    Cur c = { data.p, data.p + data.len, false };
    if (data.len < head || memcmp(get(&c, head), MAGIC, head)) c.p = c.end;
    while (left(&c)) {
        u32 len = get32(&c), sum = get32(&c);
        const u8 *body = get(&c, len);
        if (c.bad || !len || (u32)xxh64(body, len, 0) != sum) { torn = true; break; }
        Cur b = { body + 1, body + len, false };
        if (*body == 'H') {
            epoch = get64(&b);
            rules_hash = get64(&b);
            written = left(&b) ? get64(&b) : 0;
        } else if (*body == 'S') {
            peer_epoch = get64(&b);
            peer_seq = get64(&b);
        } else if (*body == 'F') {
            i64 f = nfolders - 1;
            while (f >= 0 && (strlen(folders[f].name) != left(&b) || memcmp(folders[f].name, b.p, left(&b)))) f--;
            same &= f == nmap;
            map[nmap++] = f;
        } else {
            Rec r = get_rec(&b);
            if (left(&b)) r.m.ino = get64(&b); // журнал прежних версий кончается раньше
            last_seq = max(last_seq, r.seq);
            i64 root = r.folder < nmap ? map[r.folder] : -1;
            if (root < 0 || r.path_len >= PATH) continue;
            u32 id = intern_path(root, r.path, r.path_len);
            if (ents[id].state == ABSENT) live += len;
            set_entry(id, r.state, r.m, r.target, r.target_len);
            memcpy(ents[id].ver, r.ver, sizeof r.ver);
            ents[id].seq = r.seq;
        }
    }
    jsize = jbase = data.len;
    free_buf(&data);
    // Обрыв питания мог забрать хвост журнала: номера пошли бы заново, а пир такие уже видел.
    if (written != boot) epoch = now_ns();
    // Номера папок и обрыв в хвосте чинит перезапись, дописывать поверх нельзя.
    if (torn || !same || nmap != nfolders || live * 2 < jsize) compact(0);
    else jfd = append_to(path);
    if (written != boot) log_head();
}
