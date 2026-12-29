// Что начнёт и что перестанет синхронизироваться с новой настройкой.
#include "ms.h"

typedef struct { const Rules *rules; Gate gate; } At;
static char path[2 * PATH];
static char *rel; // часть path от корня папки

static At step_to(At at, bool dir) {
    if (at.gate != SHUT) at.gate = step(at.rules, at.gate, rel, strlen(rel), dir);
    return at;
}

// Дописывает имя к пути; false — его уже нет или путь слишком длинный.
static bool enter(size_t len, const char *name, struct stat *st) {
    size_t n = strlen(name);
    if (path + len + n + 2 > rel + PATH) return false;
    path[len] = '/';
    memcpy(path + len + 1, name, n + 1);
    return !lstat(path, st);
}

static int real_names(const struct dirent *d) { return strcmp(d->d_name, ".") && strcmp(d->d_name, ".."); }
static int by_name(const struct dirent **a, const struct dirent **b) { return strcmp((*a)->d_name, (*b)->d_name); }

static void total(At at, const struct stat *m, u64 *files, u64 *size) {
    if (!S_ISDIR(m->st_mode)) {
        ++*files;
        *size += S_ISREG(m->st_mode) ? m->st_size : 0;
        return;
    }
    struct dirent **list;
    size_t len = strlen(path);
    int n = scandir(path, &list, real_names, by_name);
    for (int i = 0; i < n; i++) {
        struct stat st;
        if (enter(len, list[i]->d_name, &st)) {
            At in = step_to(at, S_ISDIR(st.st_mode));
            if (in.gate != SHUT) total(in, &st, files, size);
        }
        free(list[i]);
    }
    if (n >= 0) free(list);
    path[len] = 0;
}

static void walk(At old, At new, Buf *out, bool *removed) {
    struct dirent **list;
    size_t len = strlen(path);
    int n = scandir(path, &list, real_names, by_name);
    for (int i = 0; i < n; i++) {
        struct stat st;
        if (enter(len, list[i]->d_name, &st)) {
            bool dir = S_ISDIR(st.st_mode);
            At was = step_to(old, dir), now = step_to(new, dir);
            if ((was.gate == SHUT) != (now.gate == SHUT)) {
                bool gone = now.gate == SHUT;
                *removed |= gone;
                print(out, "    %c %s", gone ? '-' : '+', rel);
                u64 files = 0, size = 0;
                if (dir) {
                    total(gone ? was : now, &st, &files, &size);
                    print(out, "/  (files: %lu, MB: %lu)", files, (size + 999999) / 1000000);
                }
                print(out, "\n");
            } else if (dir && was.gate != SHUT) {
                walk(was, now, out, removed);
            }
        }
        free(list[i]);
    }
    if (n >= 0) free(list);
    path[len] = 0;
}

static const Folder *named(const Config *c, const char *name) {
    for (const Folder *f = c->folders; f < c->folders + c->nfolders; f++)
        if (!strcmp(f->name, name)) return f;
    return 0;
}

// У old нет папок, если действующей настройки ещё нет.
void check(const Config *old, const Config *new) {
    Buf out = { 0 };
    bool same = true, removed = false;
    for (const Folder *f = new->folders; f < new->folders + new->nfolders; f++) {
        const Folder *was = named(old, f->name);
        Buf lines = { 0 };
        // Корень `/` уже кончается на `/`.
        size_t len = snprintf(path, PATH, "%s", strcmp(f->root, "/") ? f->root : "");
        rel = path + len + 1;
        struct stat st;
        bool here = !stat(f->root, &st) && S_ISDIR(st.st_mode);
        walk((At){ was ? &was->rules : 0, was ? OPEN : SHUT }, (At){ &f->rules, OPEN }, &lines, &removed);
        if (!was || lines.len) {
            same = false;
            print(&out, "%s%s\n", show(f->name), was ? "" : here ? "  new" : "  new, no such directory here, it will be created");
            if (lines.len) put(&out, lines.p, lines.len);
        }
        free_buf(&lines);
    }
    for (const Folder *f = old->folders; f < old->folders + old->nfolders; f++) {
        if (named(new, f->name)) continue;
        same = false;
        removed = true;
        print(&out, "%s  is not synced anymore\n", show(f->name));
    }
    if (same) print(&out, "same files\n");
    if (removed) print(&out, "What stops syncing stays on both machines.\n");
    fwrite(out.p, 1, out.len, stdout);
}
