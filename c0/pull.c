// Приём: что взять у пира и как поставить на место, не потеряв здешнее.
#include "ms.h"

// С какого размера пачки один syncfs выгоднее отдельных fsync: на btrfs они не складываются.
#define SYNCFS_FROM 32
// Одновременные fsync складываются, и syncfs обгоняет их позже.
#define TOGETHER_MOST 128

// Сколько просить вперёд: .git и очередь остального. Второе меньше: свежая правка ждёт всё, что уже в пути.
#define AHEAD (64 << 20)
#define AHEAD_LATE (8 << 20)
// Дольше принятое не лежит под временным именем, даже если пачка не набралась.
#define COMMIT_EVERY 250

enum { SKIP, ADOPT, TAKE, CONFLICT };
typedef struct { u32 need; int fd; } Temp;

Need *needs;
u32 nneeds;
static u32 open_needs;
static u32 next_need; // каталоги, ссылки и .git идут по порядку, отсюда
static u32 *late, nlate; // остальные файлы — после них и с конца: там самое свежее
static u32 *dels, ndels, *git_dels, ngit_dels;
static u32 *gone, ngone, gone_slots; // удалённые пиром файлы по размеру и mtime
static Buf targets;
static u32 asked[BATCH], nasked; // запрошенное, на что ответ ещё не кончился
static u64 asked_bytes, ready_bytes;
static Temp temp = { .fd = -1 }, ready[2 * BATCH];
static u32 nready;
static i64 ready_at; // с какого времени ready ждёт
static bool pushed; // пришло без запроса, большой файл впереди него не задержит
static struct { u32 id; int fd; char name[48]; } partial = { .fd = -1 }; // файл, недокачанный до обрыва

void init_pull(void) {
    needs = reserve(1ull << 34);
    late = reserve(1ull << 32);
    dels = reserve(1ull << 32);
    git_dels = reserve(1ull << 32);
}

static const char *target(const Need *d) { return d->target_len ? (char *)targets.p + d->target : ""; }

// Обе стороны обязаны выбрать одного победителя.
static bool newer(Meta a, const u32 *av, Meta b, const u32 *bv) {
    if ((a.kind == K_DIR) != (b.kind == K_DIR)) return a.kind == K_DIR;
    if (a.mtime != b.mtime) return a.mtime > b.mtime;
    if (a.size != b.size) return a.size > b.size;
    if (av[0] != bv[0]) return av[0] > bv[0];
    return av[1] > bv[1];
}

static int plan(u32 id, bool dead, Meta m, const u32 *r, const char *target, size_t len) {
    Entry *e = &ents[id];
    u32 *l = e->ver;
    if (e->state == HIDDEN || r[0] <= l[0] && r[1] <= l[1]) return SKIP;
    if (e->state == ABSENT) return TAKE;
    Meta mine = meta_of(id);
    m.ino = mine.ino;
    if (e->state == DEAD && dead) return ADOPT;
    // Целые секунды во mtime ставят распаковщики: у разных файлов он может совпасть, такие сверит запрос.
    if (e->state == LIVE && !dead && same_meta(mine, m) && same_target(id, target, len) && (m.kind != K_FILE || m.mtime % SECOND)) return ADOPT;
    if (l[0] <= r[0] && l[1] <= r[1] || e->state == DEAD) return TAKE;
    return !dead && newer(m, r, mine, l) ? CONFLICT : SKIP;
}
static int plan_need(const Need *d) { return plan(d->id, d->dead, d->m, d->ver, target(d), d->target_len); }

static void settle_version(u32 id, const u32 *ver) {
    Entry *e = &ents[id];
    for (int i = 0; i < 2; i++) e->ver[i] = max(e->ver[i], ver[i]);
    if (!memcmp(e->ver, ver, sizeof e->ver)) {
        e->seq = 0;
        log_entry(id);
    } else {
        announce(id);
    }
}

bool fits(const char *p, size_t len) {
    if (!len || len >= PATH || find(p, 0, len)) return false;
    for (const char *end = p + len;; p++) {
        const char *slash = find(p, '/', end - p);
        size_t n = (slash ? slash : end) - p;
        if (!n || n > 255 || n == 1 && *p == '.' || n == 2 && !memcmp(p, "..", 2) || is_temp(p, n)) return false;
        if (!slash) return true;
        p = slash;
    }
}

static u32 *gone_slot(u64 size, i64 mtime) {
    for (u32 i = (size ^ mtime) * 0x9E3779B97F4A7C15ull >> 32;; i++) {
        u32 *s = &gone[i & (gone_slots - 1)];
        // Сам файл мог уже измениться, но тогда open_same его не отдаст.
        if (*s == NIL || ents[*s].size == size && ents[*s].mtime == mtime) return s;
    }
}
static void gone_add(u32 id) {
    if (ngone * 2 >= gone_slots) {
        u32 n = gone_slots, *old = gone;
        gone_slots = max(n * 2, 256u);
        gone = reserve(gone_slots * sizeof *gone);
        memset(gone, 0xff, gone_slots * sizeof *gone);
        for (u32 i = 0; i < n; i++)
            if (old[i] != NIL) *gone_slot(ents[old[i]].size, ents[old[i]].mtime) = old[i];
        unreserve(old, n * sizeof *old);
    }
    u32 *s = gone_slot(ents[id].size, ents[id].mtime);
    ngone += *s == NIL;
    *s = id;
}

static void finish(Need *d);

static bool can_wait(const Need *d) { return d->m.kind == K_FILE && !d->dead && !d->git; }

static void queue(u32 n) {
    if (can_wait(&needs[n])) late[nlate++] = n;
    else next_need = min(next_need, n);
}

void receive(const Rec *rec, u32 root) {
    if (!fits(rec->path, rec->path_len) || gate(&folders[root].rules, rec->path, rec->path_len, rec->m.kind == K_DIR) == SHUT) return;
    bool dead = rec->state == DEAD;
    u32 id = intern_path(root, rec->path, rec->path_len);
    Entry *e = &ents[id];
    if (dead && e->state == ABSENT) {
        // Удалён раньше, чем дошёл: ждать больше нечего.
        if (e->need) finish(&needs[e->need - 1]);
        return;
    }
    int what = plan(id, dead, rec->m, rec->ver, rec->target, rec->target_len);
    if (what == SKIP) {
        // Наша сильнее, но там от неё могли отказаться ради той, которой уже нет.
        if (e->state == LIVE && (rec->ver[0] > e->ver[0] || rec->ver[1] > e->ver[1])) {
            if (e->need) finish(&needs[e->need - 1]);
            announce(id);
        }
        return;
    }
    if (what == ADOPT) {
        settle_version(id, rec->ver);
        return;
    }
    // Эту версию уже просим, объявили её повторно.
    if (e->need && needs[e->need - 1].st != FAILED && !memcmp(needs[e->need - 1].ver, rec->ver, sizeof rec->ver)) return;
    if (dead && e->kind == K_FILE && e->size > 0) gone_add(id);
    Need need = { .id = id, .dead = dead, .git = in_git(id), .m = rec->m, .ver = { rec->ver[0], rec->ver[1] }, .target = targets.len, .target_len = rec->target_len, .src = NIL };
    put(&targets, rec->target, rec->target_len);
    if (e->need) {
        Need *old = &needs[e->need - 1];
        // В .git новое значение встаёт в конец: на старом месте ветка обогнала бы свои объекты.
        if (!need.git && (old->st == IDLE || old->st == FAILED)) {
            *old = need;
            queue(e->need - 1);
            return;
        }
        old->st = DONE;
        open_needs--;
    }
    needs[nneeds++] = need;
    open_needs++;
    e->need = nneeds;
    queue(nneeds - 1);
}

static void finish(Need *d) {
    d->st = DONE;
    open_needs--;
    ents[d->id].need = 0;
}

static void fail(Need *d, i64 e) {
    d->st = FAILED;
    d->err = e;
}

void retry_failed(void) {
    for (u32 i = 0; i < nneeds; i++) {
        if (needs[i].st != FAILED) continue;
        needs[i].st = IDLE;
        queue(i);
    }
}

static void clear_needs(void) {
    release(needs, nneeds * sizeof *needs);
    release(late, nlate * sizeof *late);
    release(dels, nneeds * sizeof *dels);
    release(git_dels, nneeds * sizeof *git_dels);
    nneeds = nlate = 0;
    clear(&targets);
    unreserve(gone, gone_slots * sizeof *gone);
    gone = 0;
    ngone = gone_slots = 0;
    open_needs = next_need = 0;
}

static i64 landed(Need *d) {
    set_entry(d->id, d->dead ? DEAD : LIVE, d->m, target(d), d->target_len);
    settle_version(d->id, d->ver);
    finish(d);
    return 0;
}

// Имя временного файла; живёт до следующего вызова.
static const char *temp_name(const Need *d) {
    static char name[48];
    text(name, sizeof name, ".mini-sync.%u.%u", (u32)(d - needs), d->id);
    return name;
}

static void drop_file(const Need *d) {
    int dir = parent_dir(d->id, false);
    if (dir >= 0) unlinkat(dir, temp_name(d), 0);
}
static void discard(Temp t) {
    close(t.fd);
    drop_file(&needs[t.need]);
}
static void drop_temp(void) {
    if (temp.fd >= 0) discard(temp);
    temp.fd = -1;
}

void drop_partial(void) {
    if (partial.fd < 0) return;
    close(partial.fd);
    partial.fd = -1;
    int dir = parent_dir(partial.id, false);
    if (dir >= 0) unlinkat(dir, partial.name, 0);
}

static void commit(void);

void reset_needs(bool keep) {
    if (keep) commit();
    if (keep && temp.fd >= 0 && needs[temp.need].st == ASKED && needs[temp.need].m.size > BLOCK) {
        const Need *d = &needs[temp.need];
        drop_partial();
        partial.id = d->id;
        partial.fd = temp.fd;
        memcpy(partial.name, temp_name(d), sizeof partial.name);
        temp.fd = -1;
    }
    for (u32 i = 0; i < nready; i++) discard(ready[i]);
    drop_temp();
    for (u32 i = 0; i < nneeds; i++) ents[needs[i].id].need = 0;
    clear_needs();
    nready = ndels = ngit_dels = nasked = 0;
    asked_bytes = ready_bytes = 0;
    drop_dir();
}

// Ошибка, если name не тот, что в индексе: тогда это несканированная правка, терять её нельзя.
static i64 untouched(u32 id, int dir, const char *name) {
    Meta m;
    bool same = !stat_at(dir, name, &m) && same_meta(m, meta_of(id));
    if (same && m.kind == K_LINK) {
        char to[PATH];
        same = same_target(id, to, max(readlinkat(dir, name, to, sizeof to), 0));
    }
    if (same) return 0;
    mark_dirty(id);
    return E_CHANGED;
}

// a/b.txt → a/b<mid>.txt
static void tagged(char *out, size_t size, const char *name, const char *mid) {
    const char *end = name + strlen(name), *slash = find_last(name, '/', end - name), *base = slash ? slash + 1 : name;
    const char *dot = find_last(base, '.', end - base) ?: end;
    text(out, size, "%.*s%s%s", (int)(dot - name), name, mid, dot);
}

static i64 archive(u32 id, int dir, const char *tmp, const char *now) {
    char path[PATH], mid[32], rel[PATH + 32], to[2 * PATH];
    path_of(id, path);
    text(mid, sizeof mid, "~%s", now);
    tagged(rel, sizeof rel, path, mid);
    const char *folder = folders[root_of(id)].name;
    while (*folder == '/') folder++;
    if (text(to, sizeof to, "%s/%s/%s", versions_dir, folder, rel) >= sizeof to) return -ENAMETOOLONG;
    i64 r = R(renameat(dir, tmp, AT_FDCWD, to));
    if (r != -ENOENT) return r;
    make_parents(to);
    return R(renameat(dir, tmp, AT_FDCWD, to));
}

// Старая версия из tmp уходит в копию-конфликт или в архив версий.
static i64 retire(u32 id, int dir, const char *tmp, bool conflict) {
    if (ents[id].kind == K_LINK && !conflict) return R(unlinkat(dir, tmp, 0));
    char now[16], mid[256], copy[1024];
    put_stamp(now, now_ns() / SECOND);
    bool again = has(name_of(id), ents[id].name_len, ".sync-conflict-");
    if ((!conflict || again) && !archive(id, dir, tmp, now)) return 0;
    text(mid, sizeof mid, ".sync-conflict-%s-%s", now, cfg.name);
    tagged(copy, sizeof copy, name_of(id), mid);
    return R(renameat2(dir, tmp, dir, copy, RENAME_NOREPLACE));
}

// Убирает наш файл с места, проверив уже снятый.
static i64 take_out(const Need *d, int dir, bool conflict) {
    const char *name = name_of(d->id), *tmp = temp_name(d);
    if (renameat2(dir, name, dir, tmp, RENAME_NOREPLACE) < 0) return errno == ENOENT ? 0 : -errno;
    i64 e = untouched(d->id, dir, tmp);
    if (!e) e = retire(d->id, dir, tmp, conflict);
    if (e < 0) renameat2(dir, tmp, dir, name, RENAME_NOREPLACE);
    return e;
}

// Ставит готовый временный файл на место, если за это время ничего не поменялось.
static i64 place(Need *d) {
    int dir = parent_dir(d->id, false);
    if (dir < 0) return dir;
    const char *name = name_of(d->id), *tmp = temp_name(d);
    int what = plan_need(d);
    if (what == SKIP) {
        finish(d);
        return R(unlinkat(dir, tmp, 0));
    }
    Entry *e = &ents[d->id];
    if (e->state == LIVE && e->kind == K_DIR) {
        if (unlinkat(dir, name, AT_REMOVEDIR) < 0 && errno != ENOENT) return -errno;
    } else if (e->state == LIVE) {
        i64 r = R(renameat2(dir, tmp, dir, name, RENAME_EXCHANGE));
        if (r < 0) {
            mark_dirty(d->id);
            return r;
        }
        r = untouched(d->id, dir, tmp);
        if (!r) r = retire(d->id, dir, tmp, what == CONFLICT);
        if (!r) return landed(d);
        // В tmp теперь здешний файл, а после ошибки tmp удаляют.
        renameat2(dir, tmp, dir, name, RENAME_EXCHANGE);
        return r;
    }
    i64 r = R(renameat2(dir, tmp, dir, name, RENAME_NOREPLACE));
    if (!r) return landed(d);
    mark_dirty(e->parent);
    return r;
}

static i64 place_or_drop(Need *d) {
    i64 r = place(d);
    if (r < 0) drop_file(d);
    return r;
}

static i64 put_dir(Need *d, bool conflict) {
    int dir = parent_dir(d->id, true);
    if (dir < 0) return dir;
    Entry *e = &ents[d->id];
    const char *name = name_of(d->id);
    if (e->state == LIVE && e->kind != K_DIR) {
        i64 r = take_out(d, dir, conflict);
        if (r < 0) return r;
    }
    i64 r = R(mkdirat(dir, name, 0755));
    Meta m;
    if (r < 0 && !(r == -EEXIST && !stat_at(dir, name, &m) && m.kind == K_DIR)) {
        mark_dirty(e->parent);
        return r;
    }
    r = R(fchmodat(dir, name, d->m.mode));
    return r < 0 ? r : landed(d);
}

static i64 put_link(Need *d) {
    int dir = parent_dir(d->id, true);
    if (dir < 0) return dir;
    char to[PATH];
    if (text(to, sizeof to, "%.*s", (int)d->target_len, target(d)) >= PATH) return -ENAMETOOLONG;
    i64 r = R(symlinkat(to, dir, temp_name(d)));
    return r < 0 ? r : place_or_drop(d);
}

// Содержимое уже то же, меняются только mtime и права.
static i64 restamp(Need *d) {
    int dir = parent_dir(d->id, false);
    if (dir < 0) return dir;
    const char *name = name_of(d->id);
    i64 r = untouched(d->id, dir, name);
    if (!r) r = R(fchmodat(dir, name, d->m.mode));
    if (!r) r = set_mtime(dir, name, d->m.mtime);
    d->m.ino = ents[d->id].ino;
    return r ? r : landed(d);
}

// Открывает файл, если он всё ещё тот, что в индексе.
i64 open_same(u32 id) {
    int dir = parent_dir(id, false);
    if (dir < 0) return dir;
    int fd = R(openat(dir, name_of(id), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0));
    if (fd < 0) return fd;
    Meta m;
    if (ents[id].state == LIVE && !stat_fd(fd, &m) && same_meta(m, meta_of(id))) return fd;
    close(fd);
    mark_dirty(id);
    return E_CHANGED;
}

// Дописывает в out хеши блоков файла; при ошибке out остаётся как был.
static bool hash_blocks(int fd, u64 size, Buf *out) {
    size_t was = out->len;
    i64 n = 0;
    for (u64 off = 0; off < size && n >= 0; off += BLOCK)
        if ((n = pread_all(fd, scratch, BLOCK, off)) >= 0) put64(out, xxh64(scratch, n, 0));
    if (n < 0) out->len = was;
    return n >= 0;
}
static bool hash_file(u32 id, Buf *out) {
    int fd = open_same(id);
    if (fd < 0) return false;
    bool ok = hash_blocks(fd, ents[id].size, out);
    close(fd);
    return ok;
}

static void ask(Need *d) {
    Entry *e = &ents[d->id];
    u32 src = e->state == LIVE && e->kind == K_FILE ? d->id : gone_slots ? *gone_slot(d->m.size, d->m.mtime) : NIL;
    char path[PATH];
    size_t len = path_of(d->id, path), at = frame(REQUEST);
    put32(&outb, d - needs);
    put16(&outb, root_of(d->id));
    put32(&outb, d->ver[0]);
    put32(&outb, d->ver[1]);
    put_text(&outb, path, len);
    d->src = NIL;
    d->resume = partial.fd >= 0 && partial.id == d->id && hash_blocks(partial.fd, d->m.size, &outb);
    if (!d->resume && src != NIL) {
        u64 size = ents[src].size;
        if ((size == d->m.size || min(size, d->m.size) > BLOCK) && hash_file(src, &outb)) {
            d->src = src;
            d->src_m = meta_of(src);
        }
    }
    end_frame(at);
    d->st = ASKED;
    asked[nasked++] = d - needs;
    asked_bytes += d->m.size;
}

static i64 start(Need *d) {
    if (folders[root_of(d->id)].stopped) return E_STOPPED;
    int what = plan_need(d);
    if (what == SKIP) {
        finish(d);
        return 0;
    }
    if (d->m.kind == K_DIR) return put_dir(d, what == CONFLICT);
    if (d->m.kind == K_LINK) return put_link(d);
    Entry *e = &ents[d->id];
    if (e->state == LIVE && e->kind == K_FILE && e->size == d->m.size && e->mtime == d->m.mtime && d->m.mtime % SECOND && !(d->m.mode & SWAPPED)) return restamp(d);
    ask(d);
    return 0;
}

static i64 fill_temp(int fd, const Need *d) {
    int old = open_same(d->src);
    if (old < 0) return old;
    i64 r = copy_data(old, fd, min(d->src_m.size, d->m.size));
    Meta m;
    if (!r && (stat_fd(old, &m) || !same_meta(m, d->src_m))) {
        mark_dirty(d->src);
        r = E_CHANGED;
    }
    close(old);
    return r ? r : R(ftruncate(fd, d->m.size));
}

static i64 make_temp(Need *d) {
    int dir = parent_dir(d->id, true);
    if (dir < 0) return dir;
    const char *name = temp_name(d);
    if (d->resume) {
        d->resume = false;
        if (partial.fd < 0) return E_CHANGED;
        temp = (Temp){ d - needs, partial.fd };
        partial.fd = -1;
        return renameat(dir, partial.name, dir, name) < 0 ? -errno : R(ftruncate(temp.fd, d->m.size));
    }
    // Режим сразу нужный: пока файл не готов, секретнее, чем потом, он не будет.
    int flags = O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, fd = R(openat(dir, name, flags, d->m.mode & 0777));
    if (fd == -EEXIST) {
        unlinkat(dir, name, 0);
        fd = R(openat(dir, name, flags, d->m.mode & 0777));
    }
    if (fd < 0) return fd;
    temp = (Temp){ d - needs, fd };
    // Без старой копии содержимое придёт целиком.
    return d->src == NIL ? 0 : fill_temp(fd, d);
}

void on_data(u32 n, i64 off, const u8 *p, size_t len) {
    Need *d = &needs[n];
    if (d->st != ASKED) return;
    i64 r = temp.fd < 0 ? make_temp(d) : 0;
    if (!r) r = pwrite_all(temp.fd, p, len, off);
    if (!r) return;
    fail(d, r);
    d->st = BROKEN;
    drop_temp();
}

static i64 arrived(Need *d) {
    Meta m = { 0 };
    i64 r = stat_fd(temp.fd, &m);
    // Содержимое пришло не всё.
    if (!r && m.size != d->m.size) r = E_PEER;
    if (!r && m.mode != (d->m.mode & 0777)) r = R(fchmod(temp.fd, d->m.mode));
    if (!r) r = set_mtime(temp.fd, 0, d->m.mtime);
    if (r) return r;
    d->m.ino = m.ino;
    // Большому запись начинаем сразу, пока идут остальные.
    if (d->m.size > BLOCK) sync_file_range(temp.fd, 0, 0, SYNC_FILE_RANGE_WRITE);
    d->st = READY;
    if (!nready) ready_at = mono_ms();
    ready_bytes += d->m.size;
    ready[nready++] = temp;
    temp.fd = -1;
    return 0;
}

static i64 end_file(Need *d, bool ok) {
    if (!ok) return E_PEER;
    if (temp.fd < 0) {
        if (d->src == d->id && same_meta(meta_of(d->id), d->src_m) && d->src_m.size == d->m.size) return restamp(d);
        i64 r = make_temp(d);
        if (r) return r;
    }
    return arrived(d);
}

bool is_asked(u32 n) {
    for (u32 i = 0; i < nasked; i++)
        if (asked[i] == n) return true;
    return false;
}

void on_end(u32 n, bool ok) {
    Need *d = &needs[n];
    u32 at = 0;
    while (asked[at] != n) at++;
    for (nasked--; at < nasked; at++) asked[at] = asked[at + 1];
    asked_bytes -= d->m.size;
    if (d->st == ASKED) {
        i64 r = end_file(d, ok);
        if (r) fail(d, r);
    } else if (d->st == BROKEN) {
        d->st = FAILED;
    }
    drop_temp();
}

static bool holds(u32 id, const u8 *p, size_t len) {
    int fd = open_same(id);
    if (fd < 0) return false;
    bool same = pread_all(fd, scratch, len, 0) == (i64)len && !memcmp(scratch, p, len);
    close(fd);
    return same;
}

// Содержимое, пришедшее без запроса. Что не подошло, запросит pull.
void on_content(u32 id, u32 v0, u32 v1, const u8 *p, size_t len) {
    Entry *e = &ents[id];
    if (!e->need) return;
    Need *d = &needs[e->need - 1];
    if (d->st != IDLE || d->dead || d->ver[0] != v0 || d->ver[1] != v1 || d->m.kind != K_FILE || d->m.size != len || len > BLOCK) return;
    if (nready >= BATCH || folders[root_of(id)].stopped) return;
    if (e->state == LIVE && e->kind == K_FILE && e->size == len) {
        if (e->mtime == d->m.mtime && !(d->m.mode & SWAPPED)) return;
        if (holds(id, p, len)) {
            restamp(d);
            return;
        }
    }
    Temp other = temp; // большой файл мог ещё не кончиться
    temp.fd = -1;
    d->src = NIL;
    i64 r = make_temp(d);
    if (!r) r = pwrite_all(temp.fd, p, len, 0);
    if (!r) r = arrived(d);
    if (!r) pushed = true;
    drop_temp();
    temp = other;
}

// Содержимое id обещано запросу, который ещё ждёт ответа.
static bool used(u32 id) {
    for (u32 i = 0; i < nasked; i++)
        if (needs[asked[i]].st == ASKED && needs[asked[i]].src == id) return true;
    return false;
}

// Ставит принятое на место; внутри git — только то, перед чем в .git уже ничего не ждут.
static void commit(void) {
    if (!nready) return;
    pushed = false;
    ready_at = mono_ms();
    // Первое, чего ещё ждёт .git.
    u32 first = next_need, n = 0, nrest = 0;
    for (u32 i = 0; i < nasked; i++)
        if (needs[asked[i]].git && needs[asked[i]].st != DONE) first = min(first, asked[i]);
    Temp rest[nready];
    ready_bytes = 0;
    for (u32 i = 0; i < nready; i++) {
        const Need *d = &needs[ready[i].need];
        if (!used(d->id) && (ready[i].need < first || !d->git)) {
            ready[n++] = ready[i];
        } else {
            rest[nrest++] = ready[i];
            ready_bytes += d->m.size;
        }
    }
    // Без fsync после сбоя питания пустышка выглядела бы свежей правкой и уехала бы пиру.
    i64 synced[n + 1];
    int fds[n + 1];
    // После fsync btrfs хранит и новое имя, после syncfs — нет: ветка git обогнала бы уже поставленные объекты.
    bool git = false;
    for (u32 i = 0; i < n; i++) {
        fds[i] = ready[i].fd;
        git = git || needs[ready[i].need].git;
        // Иначе fsync ждал бы каждый файл отдельно.
        if (n > 1 && n < TOGETHER_MOST) sync_file_range(fds[i], 0, 0, SYNC_FILE_RANGE_WRITE);
    }
    bool done = !git && n > 2 && n < TOGETHER_MOST && fsync_all(fds, synced, n), all = !done && (git || n >= SYNCFS_FROM) && !syncfs(fds[0]);
    for (u32 i = 0; i < n && !done; i++) synced[i] = all ? 0 : R(fsync(fds[i]));
    for (u32 i = 0; i < n; i++) {
        Need *d = &needs[ready[i].need];
        if (d->st != READY || synced[i] < 0) {
            discard(ready[i]);
            if (d->st == READY) fail(d, synced[i]);
            continue;
        }
        close(ready[i].fd);
        i64 r = place_or_drop(d);
        if (r < 0) fail(d, r);
    }
    memcpy(ready, rest, nrest * sizeof *rest);
    nready = nrest;
}

static i64 delete(Need *d) {
    if (folders[root_of(d->id)].stopped) return E_STOPPED;
    if (plan_need(d) == SKIP) {
        finish(d);
        return 0;
    }
    Entry *e = &ents[d->id];
    if (e->state != LIVE) return landed(d);
    int dir = parent_dir(d->id, false);
    if (dir == -ENOENT) return landed(d);
    if (dir < 0) return dir;
    if (e->kind != K_DIR) {
        i64 r = take_out(d, dir, false);
        return r < 0 ? r : landed(d);
    }
    bool waiting = false, ours = false;
    for (u32 c = e->child; c != NIL; c = ents[c].next)
        if (ents[c].state == LIVE) *(ents[c].need ? &waiting : &ours) = true;
    if (ours) {
        // Внутри появилось наше: каталог остаётся и возвращается пиру.
        for (int i = 0; i < 2; i++) e->ver[i] = max(e->ver[i], d->ver[i]);
        bump(d->id);
        finish(d);
        return 0;
    }
    if (waiting) return E_WAIT;
    if (unlinkat(dir, name_of(d->id), AT_REMOVEDIR) < 0 && errno != ENOTEMPTY && errno != ENOENT) return -errno;
    return landed(d);
}

void rest_pull(void) {
    if (nneeds) return;
    give_back(needs);
    give_back(late);
    give_back(dels);
    give_back(git_dels);
    give_back(targets.p);
}

static void delete_all(const u32 *list, u32 *n) {
    // Дети идут после родителей, удалять надо наоборот.
    while (*n) {
        Need *d = &needs[list[--*n]];
        if (d->st != IDLE) continue;
        i64 r = delete(d);
        if (r < 0) fail(d, r);
    }
}

static bool git_waits(void) {
    for (u32 i = 0; i < nasked; i++)
        if (needs[asked[i]].git) return true;
    for (u32 i = 0; i < nready; i++)
        if (needs[ready[i].need].git) return true;
    return next_need < nneeds;
}

// Когда ставить принятое, не дожидаясь пачки; -1, если нечего.
i64 next_commit(void) { return nready && peer.has_synced ? ready_at + COMMIT_EVERY : -1; }

// Доводит принятое до диска; true, когда не осталось ничего.
static bool pull_all(void) {
    while (nasked < BATCH) {
        u32 i;
        if (next_need < nneeds) {
            if (asked_bytes >= AHEAD) break;
            i = next_need++;
            if (can_wait(&needs[i])) continue;
        } else if (nlate && asked_bytes < AHEAD_LATE) {
            i = late[--nlate];
        } else {
            break;
        }
        Need *d = &needs[i];
        if (d->st != IDLE) continue;
        if (d->dead) {
            if (d->git) git_dels[ngit_dels++] = i;
            else dels[ndels++] = i;
            continue;
        }
        i64 r = start(d);
        if (r < 0) fail(d, r);
    }
    if (!nasked || pushed || nready >= BATCH || ready_bytes > 64 << 20 || nready && mono_ms() >= next_commit()) commit();
    // Удалять — только когда с удаляемых всё скопировано.
    if (ngit_dels && !git_waits()) delete_all(git_dels, &ngit_dels);
    if (nasked || nlate || next_need < nneeds) return false;
    drop_partial();
    delete_all(dels, &ndels);
    return !open_needs;
}

void pull(void) {
    if (!peer.has_synced) return;
    if (pull_all()) {
        if (nneeds) clear_needs();
        set_seen(peer.epoch, peer.synced);
    }
    drop_dir();
    save();
}
