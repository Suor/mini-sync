// Настройка: один файл на все машины. Копия последнего годного лежит в state_dir на случай ошибки в нём.
#include "ms.h"

#define PORT 22100

const char *home;
char state_dir[PATH], versions_dir[PATH];

void init_dirs(void) {
    home = getenv("HOME") ?: "";
    text(state_dir, sizeof state_dir, "%s/.local/state/mini-sync", home);
    text(versions_dir, sizeof versions_dir, "%s/.local/share/mini-sync/versions", home);
}

const char *show(const char *name) {
    static char out[PATH + 2];
    text(out, sizeof out, "%s%s", *name == '/' ? "" : *name ? "~/" : "~", name);
    return out;
}

// Часть path ниже каталога dir; 0 — он не внутри.
const char *below(const char *dir, const char *path) {
    size_t n = strlen(dir);
    if (n && dir[n - 1] == '/') n--;
    return strlen(path) > n && !memcmp(path, dir, n) && path[n] == '/' && path[n + 1] ? path + n + 1 : 0;
}

static char *real(const char *path) {
    char out[PATH];
    if (real_path(path, out)) path = out;
    return copy_text(path, strlen(path));
}

static bool space(char c) { return c == ' ' || c >= '\t' && c <= '\r'; }
static size_t trim(const char **p, const char *end) {
    while (*p < end && space(**p)) ++*p;
    while (end > *p && space(end[-1])) end--;
    return end - *p;
}

// `#` начинает примечание в начале строки и после пробела, `\#` — просто знак.
static size_t uncomment(const char **line, const char *end) {
    for (const char *p = *line; p < end; p++)
        if (*p == '#' && (p == *line || space(p[-1]))) end = p;
    return trim(line, end);
}

static bool add_folder(Config *c, const char *head, int len, Buf *err) {
    char path[len + 1], full[2 * PATH];
    size_t n = 0;
    for (int i = 0; i < len; i++)
        if (head[i] != '\\' || i + 1 == len || head[i + 1] != '#') path[n++] = head[i];
    path[n] = 0;
    char *name = path;
    if (*path == '~' && (!path[1] || path[1] == '/')) {
        while (*++name == '/');
    } else if (*path != '/' || !path[1]) {
        print(err, "unknown section: [%s]", path);
        return false;
    }
    for (n = strlen(name); n && name[n - 1] == '/';) name[--n] = 0;
    for (const char *p = name, *end; p; p = *end ? end + 1 : 0) {
        end = p + upto(p, '/');
        if (end - p == 1 && *p == '.' || end - p == 2 && !memcmp(p, "..", 2)) {
            print(err, "folder path has . or .. in it");
            return false;
        }
    }
    text(full, sizeof full, "%s%s%s", *name == '/' ? "" : home, *name && *name != '/' ? "/" : "", name);
    char *root = real(full);
    for (Folder *f = c->folders; f < c->folders + c->nfolders; f++) {
        if (strcmp(f->root, root)) continue;
        print(err, "duplicate folder %.*s", len, head);
        return false;
    }
    if (c->nfolders == 1 << 16) die("too many folders");
    c->folders = grow(c->folders, c->nfolders, sizeof *c->folders);
    c->folders[c->nfolders++] = (Folder){ .name = copy_text(name, strlen(name)), .root = root };
    return true;
}

typedef struct { char *name; struct sockaddr_in addr; } Host;

// Конец числа, 0 — это не оно.
static const char *number(const char *s, int *out) {
    int len = 0;
    for (*out = 0; s[len] >= '0' && s[len] <= '9'; len++) {
        if (len == 5) return 0;
        *out = *out * 10 + s[len] - '0';
    }
    return len ? s + len : 0;
}

// Порт указывают, только если он не обычный.
static bool parse_addr(const char *s, struct sockaddr_in *a) {
    int part, port = PORT;
    u32 ip = 0;
    for (int i = 0; i < 4; i++) {
        const char *end = number(s, &part);
        if (!end || part > 255 || *s == '0' && end > s + 1 || i < 3 && *end != '.') return false;
        ip |= (u32)part << 8 * i;
        s = end + (i < 3);
    }
    if (*s == ':') s = number(s + 1, &port);
    if (!s || *s || port > 65535) return false;
    *a = (struct sockaddr_in){ .sin_family = AF_INET, .sin_port = __builtin_bswap16(port), .sin_addr.s_addr = ip };
    return true;
}

static bool add_host(Host **hosts, u32 *n, const char *line, size_t len, Buf *err) {
    const char *eq = find(line, '=', len), *val = eq + 1;
    if (!eq) {
        print(err, "expected: name = address");
        return false;
    }
    size_t rest = trim(&val, line + len), n_name = trim(&line, eq);
    Host h = { .name = copy_text(line, n_name) };
    char *addr = copy_text(val, rest);
    for (u32 i = 0; i < *n; i++) {
        if (strcmp((*hosts)[i].name, h.name)) continue;
        print(err, "duplicate host %s", h.name);
        return false;
    }
    if (!parse_addr(addr, &h.addr)) {
        print(err, "expected an IPv4 address, not %s", addr);
        return false;
    }
    *hosts = grow(*hosts, *n, sizeof h);
    (*hosts)[(*n)++] = h;
    return true;
}

// Правила общие, затем свои; закрыты и другие папки внутри этой.
static bool finish_folder(Config *c, Folder *f, const Rules *common, Buf *err) {
    Rules own = f->rules;
    // Скорее всего, хотели «только это», а синхронизировалось бы всё.
    if (own.n && own.pats[0].open && gate(common, own.pats[0].text, own.pats[0].len, true) == OPEN) {
        print(err, "[%s]: %s is synced anyway; to sync only what is named, start with !/*", show(f->name), own.pats[0].text);
        return false;
    }
    Rules *r = &f->rules;
    *r = (Rules){ .n = common->n + own.n };
    r->pats = alloc(r->n * sizeof *r->pats);
    if (common->n) memcpy(r->pats, common->pats, common->n * sizeof *r->pats);
    if (own.n) memcpy(r->pats + common->n, own.pats, own.n * sizeof *r->pats);
    r->apart = alloc((c->nfolders + 2) * sizeof *r->apart);
    for (u32 i = 0; i < c->nfolders + 2; i++) {
        const char *path = i < c->nfolders ? c->folders[i].root : real(i == c->nfolders ? state_dir : versions_dir);
        if ((path = below(f->root, path))) r->apart[r->napart++] = path;
    }
    return true;
}

static bool parse(const char *file, const Buf *text, const char *me, Config *c, Buf *err) {
    enum { NONE, HOSTS, IGNORE, FOLDER } section = NONE;
    *c = (Config){ .hash = xxh64(text->p, text->len, 0) };
    Host *hosts = 0;
    Rules common = { 0 };
    u32 nhosts = 0, n = 0;
    for (const char *p = (char *)text->p, *hi = p + text->len; p < hi;) {
        const char *line = p, *end = find(p, '\n', hi - p);
        if (!end) end = hi;
        p = end + 1;
        n++;
        size_t len = uncomment(&line, end);
        if (!len) continue;
        size_t at = err->len;
        print(err, "%s:%u: ", file, n);
        bool ok = true;
        if (len > 1 && *line == '[' && line[len - 1] == ']') {
            const char *head = line + 1;
            len -= 2;
            if (len == 5 && !memcmp(head, "hosts", 5)) section = HOSTS;
            else if (len == 6 && !memcmp(head, "ignore", 6)) section = IGNORE;
            else ok = add_folder(c, head, len, err), section = FOLDER;
        } else if (section == NONE) {
            print(err, "line before the first section");
            ok = false;
        } else if (section == HOSTS) {
            ok = add_host(&hosts, &nhosts, line, len, err);
        } else {
            Rules *r = section == IGNORE ? &common : &c->folders[c->nfolders - 1].rules;
            r->pats = grow(r->pats, r->n, sizeof *r->pats);
            Pat *pat = &r->pats[r->n++];
            ok = parse_pat(line, len, pat);
            if (!ok) print(err, "unsupported rule: %.*s", (int)len, line);
            if (ok && section == IGNORE) {
                ok = pat->open;
                pat->open = false;
                if (!ok) print(err, "[ignore] lines go without !");
            }
        }
        if (!ok) return false;
        err->len = at;
    }

    size_t at = err->len;
    print(err, "%s: ", file);
    u32 own = 0;
    while (own < nhosts && strcmp(hosts[own].name, me)) own++;
    if (own == nhosts) {
        print(err, "this machine, %s, is not in [hosts]", me);
        return false;
    }
    if (nhosts != 2) {
        print(err, "[hosts] should have exactly two machines for now");
        return false;
    }
    c->name = hosts[own].name, c->addr = hosts[own].addr;
    c->peer = hosts[!own].name, c->peer_addr = hosts[!own].addr;
    if (!c->nfolders) {
        print(err, "no folders");
        return false;
    }
    for (Folder *f = c->folders; f < c->folders + c->nfolders; f++)
        if (!finish_folder(c, f, &common, err)) return false;
    err->len = at;
    return true;
}

static bool read_text(const char *file, Buf *text, Buf *err) {
    if (read_file(file, text)) return true;
    print(err, "%s: %m", file);
    return false;
}

static void active(char *out, const char *suffix) { text(out, PATH + 16, "%s/config%s", state_dir, suffix); }

// Файл без последствий для работающей программы.
bool draft_config(const char *file, const char *me, Config *c, Buf *err) {
    Buf text = { 0 };
    bool ok = read_text(file, &text, err) && parse(file, &text, me, c, err);
    free_buf(&text);
    return ok;
}

// Последняя годная настройка; false с пустым err, если ещё не было ни одной.
bool current_config(const char *me, Config *c, Buf *err) {
    char path[PATH + 16];
    active(path, "");
    return !stat(path, &(struct stat){ 0 }) && draft_config(path, me, c, err);
}

// Читает файл и, если он годен, запоминает его.
bool load_config(const char *file, const char *me, Config *c, Buf *err) {
    Buf text = { 0 };
    bool ok = read_text(file, &text, err) && parse(file, &text, me, c, err);
    if (ok) {
        char path[PATH + 16], tmp[PATH + 16];
        active(path, "");
        active(tmp, ".new");
        int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        ok = fd >= 0 && !write_all(fd, text.p, text.len) && !fsync(fd) && !rename(tmp, path);
        if (!ok) print(err, "%s: %m", path);
        if (fd >= 0) close(fd);
    }
    free_buf(&text);
    return ok;
}
