// Локальные изменения: события inotify и сверка каталогов с индексом.
#include "ms.h"
#include <sys/inotify.h>
#include <sys/syscall.h>

Config cfg;
Folder *folders;
u32 nfolders;
int me, ino, watch_err;
u32 *wds, nwds;
static u32 *dirty, *spare; // пока разбирается один список, новое копится в другом
u32 ndirty;
static u32 *quick; // файлы, дописанные до конца: уходят без паузы
u32 nquick;
i64 first_event = -1, last_event;
bool rescan, greeted;
static bool starting = true;
u32 *changed;
size_t changed_head, nchanged;

typedef struct { u32 id, rule; } Sub;
// Общие для всей рекурсии: у каждого уровня свой хвост.
static Sub *subs;
static size_t nsubs;
static char path[PATH];
static char dents[64 << 10] __attribute__((aligned(8)));

void init_scan(void) {
    wds = reserve(1ull << 32);
    dirty = reserve(1ull << 32);
    spare = reserve(1ull << 32);
    quick = reserve(1ull << 32);
    changed = reserve(1ull << 34);
    subs = reserve(1ull << 32);
}

static bool starts(const char *s, size_t len, const char *with) { return len >= strlen(with) && !memcmp(s, with, strlen(with)); }
static bool equals(const char *s, size_t len, const char *to) { return len == strlen(to) && !memcmp(s, to, len); }

bool is_temp(const char *name, size_t len) {
    return starts(name, len, ".mini-sync.")
        || len > 4 && !memcmp(name + len - 4, ".tmp", 4) && (starts(name, len, ".syncthing.") || starts(name, len, "~syncthing~"));
}
bool is_internal(const char *name, size_t len) {
    return equals(name, len, ".stignore") || equals(name, len, ".stfolder") || equals(name, len, ".stversions");
}

static void stop_folder(Folder *f, const char *why) {
    f->stopped = true;
    if (why != f->err) snprintf(f->err, sizeof f->err, "%s", why);
}

void announce(u32 id) {
    ents[id].seq = ++last_seq;
    if (greeted) changed[nchanged++] = id;
    log_entry(id);
}

void bump(u32 id) {
    u32 *v = &ents[id].ver[me];
    *v = max((u32)(now_ns() / SECOND), *v + 1);
    announce(id);
}

static void watch(u32 id, int dir) {
    // Через открытый каталог, а не по пути: наблюдение встаёт ровно на тот inode, который читаем.
    char self[32];
    snprintf(self, sizeof self, "/proc/self/fd/%d", dir);
    int wd = R(inotify_add_watch(ino, self, IN_MODIFY | IN_CLOSE_WRITE | IN_ATTRIB | IN_CREATE | IN_DELETE | IN_MOVED_FROM
                                                | IN_MOVED_TO | IN_MOVE_SELF | IN_EXCL_UNLINK | IN_ONLYDIR));
    if (wd < 0) {
        watch_err = wd;
        return;
    }
    while (nwds <= (u32)wd) wds[nwds++] = NIL;
    u32 old = wds[wd];
    if (old != NIL && old != id) ents[old].wd = -1;
    wds[wd] = id;
    ents[id].wd = wd;
}

// Снимает наблюдение со всего поддерева: уехавший каталог сохраняет старые wd.
static void unwatch(u32 id) {
    int wd = ents[id].wd;
    ents[id].wd = -1;
    if (wd >= 0 && wds[wd] == id) {
        wds[wd] = NIL;
        inotify_rm_watch(ino, wd);
    }
    for (u32 c = ents[id].child; c != NIL; c = ents[c].next)
        if (ents[c].kind == K_DIR) unwatch(c);
}

static void bury(u32 id);
static void bury_children(u32 id) {
    for (u32 c = ents[id].child; c != NIL; c = ents[c].next) bury(c);
}
static void bury(u32 id) {
    Entry *e = &ents[id];
    if (e->state == LIVE) {
        e->state = DEAD;
        e->size = 0;
        e->mtime = now_ns();
        bump(id);
    }
    if (e->wd >= 0) unwatch(id);
    bury_children(id);
}

static void hide(u32 id, bool deep) {
    if (ents[id].state == LIVE) {
        ents[id].state = HIDDEN;
        log_entry(id);
    }
    if (!deep) return;
    unwatch(id);
    for (u32 c = ents[id].child; c != NIL; c = ents[c].next) hide(c, true);
}

static void revive(u32 id) {
    for (; ents[id].state == DEAD; id = ents[id].parent) {
        set_entry(id, LIVE, (Meta){ .mode = ents[id].mode, .kind = K_DIR }, "", 0);
        bump(id);
    }
}

static void observe(u32 id, Meta m, int dir, const char *name) {
    Entry *e = &ents[id];
    if (m.kind == K_DIR && e->kind == K_DIR && e->state == DEAD) {
        // Удалённый пиром каталог остаётся на диске из-за игнорируемого внутри; оживит его только новое содержимое.
        e->mode = m.mode;
        return;
    }
    char target[PATH] = "";
    ssize_t n = m.kind == K_LINK ? max(readlinkat(dir, name, target, sizeof target), 0) : 0;
    if (e->state == LIVE) {
        Meta was = meta_of(id);
        bool new = !was.ino && m.ino;
        if (new) was.ino = m.ino;
        if (same_meta(was, m) && same_target(id, target, n)) {
            if (new) {
                e->ino = m.ino;
                log_entry(id);
            }
            return;
        }
        if (m.kind == K_FILE && was.size == m.size && was.mtime == m.mtime && (was.ino != m.ino || e->mode & SWAPPED)) m.mode |= SWAPPED;
        if (e->kind == K_DIR && m.kind != K_DIR) {
            bury_children(id);
            unwatch(id);
        }
    }
    set_entry(id, LIVE, m, target, n);
    bump(id);
}

// Дописывает имя к каталогу длиной base; 0 — путь слишком длинный.
static size_t enter_path(size_t base, const char *name, size_t len) {
    if (base + len + 2 > PATH) return 0;
    if (base) path[base++] = '/';
    memcpy(path + base, name, len + 1);
    return base + len;
}

static bool has_live_child(u32 id) {
    for (u32 c = ents[id].child; c != NIL; c = ents[c].next)
        if (ents[c].state == LIVE) return true;
    return false;
}

// Разбирает одно имя каталога; его путь — в path, подкаталоги складывает в subs.
static void scan_name(Rules r, u32 id, int dir, const char *name, size_t len, size_t plen, bool is_dir, u32 above) {
    u32 k = first_rule(r, path, plen, above);
    if (ignored(r, k)) {
        bool enter = is_dir && can_reenter(r, path, plen, k);
        u32 known = find_child(id, name, len);
        if (known != NIL) hide(known, !enter);
        if (enter) {
            u32 c = intern(id, name, len);
            Entry *e = &ents[c];
            e->kind = K_DIR;
            e->seen = true;
            if (e->state == ABSENT) e->state = HIDDEN;
            subs[nsubs++] = (Sub){ c, k };
        }
        return;
    }
    Meta m;
    if (stat_at(dir, name, &m) < 0 || m.kind == K_OTHER) return;
    u32 c = intern(id, name, len);
    ents[c].seen = true;
    observe(c, m, dir, name);
    if (m.kind == K_DIR) subs[nsubs++] = (Sub){ c, k };
}

// Сверяет каталог, путь которого — первые base байт path; вниз идёт при full и туда, где ещё нет наблюдения.
static int scan_dir(Folder *f, u32 id, int dir, size_t base, u32 above, bool full) {
    // Наблюдение раньше чтения, иначе созданное между ними потеряется.
    watch(id, dir);
    size_t mark = nsubs;
    bool empty = true;
    int n;
    while ((n = R(syscall(SYS_getdents64, dir, dents, sizeof dents))) > 0) {
        for (int at = 0; at < n;) {
            struct dirent64 *d = (void *)(dents + at);
            at += d->d_reclen;
            const char *name = d->d_name;
            size_t len = strlen(name);
            if (equals(name, len, ".") || equals(name, len, "..")) continue;
            empty = false;
            if (is_temp(name, len)) {
                if (starting && starts(name, len, ".mini-sync.")) unlinkat(dir, name, 0);
                continue;
            }
            if (!base && is_internal(name, len)) continue;
            size_t plen = enter_path(base, name, len);
            if (plen) scan_name(f->rules, id, dir, name, len, plen, d->d_type == DT_DIR, above);
        }
    }
    if (n < 0) {
        nsubs = mark;
        return n;
    }
    for (u32 c = ents[id].child; c != NIL; c = ents[c].next) {
        if (!ents[c].seen) bury(c);
        ents[c].seen = false;
    }
    size_t end = nsubs;
    for (size_t i = mark; i < end; i++) {
        Sub s = subs[i];
        if (!full && ents[s.id].wd >= 0) continue;
        int sub = openat(dir, name_of(s.id), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (sub < 0) continue;
        int e = scan_dir(f, s.id, sub, enter_path(base, name_of(s.id), ents[s.id].name_len), s.rule, full);
        close(sub);
        if (e < 0) stop_folder(f, reason(e));
    }
    nsubs = mark;
    if (ents[id].state == DEAD && (empty || has_live_child(id))) revive(id);
    return 0;
}

static int open_id(u32 id) {
    char rel[PATH];
    path_of(id, rel);
    return open_under(folders[root_of(id)].root, rel);
}

static u32 dir_id = NIL;
static int dir_fd = -1;

void drop_dir(void) {
    if (dir_fd >= 0) close(dir_fd);
    dir_id = NIL;
    dir_fd = -1;
}

// Каталог, в котором лежит id; подряд идущие соседи открывают его один раз. Живёт до следующего вызова.
int parent_dir(u32 id, bool create) {
    u32 p = ents[id].parent;
    if (dir_id == p) return dir_fd;
    int fd = open_id(p);
    if (fd == -ENOENT && create && !is_root(p)) {
        int above = parent_dir(p, true);
        if (above < 0) return above;
        if (mkdirat(above, name_of(p), 0755) < 0 && errno != EEXIST) return -errno;
        fd = open_id(p);
    }
    if (fd < 0) return fd;
    drop_dir();
    dir_id = p;
    return dir_fd = fd;
}

// Без маркера пустой корень выглядел бы как удаление всего.
static bool alive(Folder *f) {
    char a[2 * PATH], b[2 * PATH];
    snprintf(a, sizeof a, "%s/.stfolder", f->root);
    snprintf(b, sizeof b, "%s/.git", f->root);
    struct stat root, versions;
    // Переименование в архив, syncfs пачки и порядок записи журнала верны в пределах одной ФС.
    if (access(a, F_OK) && access(b, F_OK)) stop_folder(f, "no .stfolder or .git marker");
    else if (stat(f->root, &root) || stat(cfg.versions, &versions) || root.st_dev != versions.st_dev) stop_folder(f, "not on the same filesystem as versions");
    else return true;
    return false;
}

// Перечитывает правила; true, если они поменялись хоть где-то.
bool reload_rules(void) {
    drop_rules();
    u64 sum = 0;
    for (Folder *f = folders; f < folders + nfolders; f++) {
        // Без правил уехало бы и то, что они закрывают.
        if (!load_rules(f->root, &f->rules, f->err, sizeof f->err)) {
            stop_folder(f, f->err);
            continue;
        }
        u64 h = xxh64(rule_src.p, rule_src.len, 0);
        if (f->stopped || h != f->hash) rescan = true;
        f->hash = h;
        f->stopped = false;
        sum = xxh64(rule_src.p, rule_src.len, xxh64(f->name, strlen(f->name), sum));
    }
    return set_rules_hash(sum);
}

void scan_all(void) {
    for (u32 i = 0; i < nfolders; i++) {
        Folder *f = &folders[i];
        if (f->stopped || !alive(f)) continue;
        int dir = open_id(i), e = dir < 0 ? dir : scan_dir(f, i, dir, 0, f->rules.n, true);
        if (dir >= 0) close(dir);
        if (e < 0) stop_folder(f, reason(e));
    }
    rescan = false;
    starting = false;
    save();
}

void mark_dirty(u32 id) {
    last_event = mono_ms();
    if (first_event < 0) first_event = last_event;
    if (ents[id].dirty) return;
    ents[id].dirty = true;
    dirty[ndirty++] = id;
}

// Там важен порядок: ссылка не должна обогнать объекты, на которые указывает.
bool in_git(u32 id) {
    for (u32 up = id; !is_root(up);) {
        up = ents[up].parent;
        size_t len = ents[up].name_len;
        if (len >= 4 && !memcmp(name_of(up) + len - 4, ".git", 4)) return true;
    }
    return false;
}

static void hurry(u32 id) {
    if (in_git(id)) return;
    mark_dirty(id);
    if (ents[id].hot) return;
    ents[id].hot = true;
    quick[nquick++] = id;
}

static void on_event(const struct inotify_event *ev) {
    if (ev->mask & IN_Q_OVERFLOW) {
        rescan = true;
        return;
    }
    u32 id = (u32)ev->wd < nwds ? wds[ev->wd] : NIL;
    if (id == NIL) return;
    if (ev->mask & IN_IGNORED) {
        wds[ev->wd] = NIL;
        ents[id].wd = -1;
        mark_dirty(ents[id].parent);
        return;
    }
    if (ev->mask & IN_MOVE_SELF && is_root(id)) {
        unwatch(id);
        mark_dirty(id);
        return;
    }
    size_t len = ev->len ? strlen(ev->name) : 0;
    if (!len || is_temp(ev->name, len)) return;
    u32 known = find_child(id, ev->name, len);
    bool is_dir = ev->mask & IN_ISDIR;
    bool closed = !is_dir && ev->mask & IN_CLOSE_WRITE;
    if (known != NIL) {
        if (is_dir && ev->mask & IN_MOVED_FROM) unwatch(known);
        if (!is_dir && ents[known].state == LIVE) {
            mark_dirty(known);
            if (closed || ev->mask & IN_MOVED_TO) hurry(known);
            return;
        }
    } else if (ev->mask & (IN_DELETE | IN_MOVED_FROM)) {
        return;
    }
    size_t plen = enter_path(path_of(id, path), ev->name, len);
    if (!plen) return;
    Rules r = folders[root_of(id)].rules;
    u32 k = first_deep(r, path, plen);
    if (ignored(r, k) && !(is_dir && can_reenter(r, path, plen, k))) return;
    mark_dirty(id);
    // Новое имя ждёт удаления старого: вместе с ним получатель возьмёт содержимое у себя.
    if (closed && !(is_root(id) && is_internal(ev->name, len))) hurry(intern(id, ev->name, len));
}

void read_events(void) {
    static char buf[64 << 10] __attribute__((aligned(8)));
    ssize_t n;
    while ((n = read(ino, buf, sizeof buf)) > 0)
        for (char *p = buf; p < buf + n; p += sizeof(struct inotify_event) + ((struct inotify_event *)p)->len) on_event((void *)p);
}

static bool scan_one(u32 id) {
    int dir = parent_dir(id, false);
    if (dir < 0) return false;
    const char *name = name_of(id);
    Meta m = { 0 };
    int r = stat_at(dir, name, &m);
    if (r < 0 && r != -ENOENT || m.kind == K_DIR) return false;
    if (r < 0 || m.kind == K_OTHER) {
        bury(id);
        return true;
    }
    observe(id, m, dir, name);
    revive(ents[id].parent);
    return true;
}

static void alive_folders(bool *ok) {
    for (u32 f = 0; f < nfolders; f++) ok[f] = !folders[f].stopped && alive(&folders[f]);
}

void flush_quick(void) {
    bool ok[nfolders];
    alive_folders(ok);
    u32 n = nquick;
    nquick = 0; // scan_one сюда ничего не добавляет
    for (u32 i = 0; i < n; i++)
        if (ok[root_of(quick[i])] && !scan_one(quick[i])) mark_dirty(ents[quick[i]].parent);
    release(quick, n * sizeof *quick);
    drop_dir();
    save();
}

void flush_dirty(void) {
    first_event = -1;
    bool ok[nfolders];
    alive_folders(ok);
    u32 *list = dirty, n = ndirty;
    dirty = spare;
    spare = list;
    ndirty = 0;
    for (u32 i = 0; i < n; i++) {
        u32 id = list[i], root = root_of(id);
        Entry *e = &ents[id];
        e->dirty = e->hot = false;
        if (!ok[root]) continue;
        if (e->kind != K_DIR) {
            if (!scan_one(id)) mark_dirty(e->parent);
            continue;
        }
        Folder *f = &folders[root];
        size_t len = path_of(id, path);
        u32 above = len ? first_deep(f->rules, path, len) : f->rules.n;
        int dir = open_id(id), r = dir < 0 ? dir : scan_dir(f, id, dir, len, above, false);
        if (dir >= 0) close(dir);
        if (r < 0 && !is_root(id) && e->state == LIVE) mark_dirty(e->parent);
    }
    release(list, n * sizeof *list);
    drop_dir();
    save();
}
