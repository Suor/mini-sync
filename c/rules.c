// Правила .stignore: решает первое совпавшее, правило каталога покрывает и содержимое.
#include "ms.h"

enum {
    AT_NAME,  // без `/`: сравнивается с именем на любом уровне
    AT_DEPTH, // `/a/b`: только пути этой глубины
    AT_PATH,  // `/a/**/b`: весь путь
    AT_TAIL,  // `a/b`: весь путь или его хвост
};
typedef struct { bool neg; u8 at; u32 depth, text, len; } Pat;

static Pat *pats;
static u32 npats;
static Buf pat_text;
// Текст правил разбираемой папки вместе со включёнными файлами.
Buf rule_src;

void drop_rules(void) {
    if (!pats) pats = reserve(sizeof(Pat) << 20);
    npats = 0;
    pat_text.len = 0;
}

// Длина класса `[...]` в начале p, 0 — это не класс.
static size_t class(const char *p, const char *pe, char ch, bool *hit) {
    const char *end = pe - p > 2 ? memchr(p + 2, ']', pe - p - 2) : 0;
    if (!end) return 0;
    bool neg = p[1] == '!' || p[1] == '^', in = false;
    for (const char *i = p + 1 + neg; i < end;) {
        if (i + 2 < end && i[1] == '-') {
            in |= (u8)i[0] <= (u8)ch && (u8)ch <= (u8)i[2];
            i += 3;
        } else {
            in |= *i++ == ch;
        }
    }
    *hit = in != neg && ch != '/';
    return end + 1 - p;
}

// `*` и `?` не переходят через `/`, `**` переходит.
static bool glob(const char *p, const char *pe, const char *s, const char *se) {
    while (p < pe) {
        if (*p == '*') {
            bool deep = p + 1 < pe && p[1] == '*';
            p += deep ? 2 : 1;
            if (p == pe) return deep || !memchr(s, '/', se - s);
            for (;; s++) {
                if (glob(p, pe, s, se)) return true;
                if (s == se || !deep && *s == '/') return false;
            }
        }
        if (s == se) return false;
        bool hit;
        size_t n = *p == '[' ? class(p, pe, *s, &hit) : 0;
        if (!n && *p == '?') {
            hit = *s != '/';
            n = 1;
        } else if (!n) {
            bool quoted = *p == '\\' && p + 1 < pe;
            hit = p[quoted] == *s;
            n = 1 + quoted;
        }
        if (!hit) return false;
        p += n;
        s++;
    }
    return s == se;
}

static u32 depth_of(const char *p, size_t len) {
    u32 n = 1;
    for (size_t i = 0; i < len; i++) n += p[i] == '/';
    return n;
}

static bool add_rule(const char *p, size_t len) {
    bool neg = *p == '!';
    p += neg, len -= neg;
    if (!len || *p == '#' || len > 1 && !memcmp(p, "(?", 2) || memchr(p, '{', len) || p[len - 1] == '/') return false;
    bool deep = memmem(p, len, "**", 2);
    u8 at = deep || memchr(p, '/', len) ? AT_TAIL : AT_NAME;
    if (*p == '/') p++, len--, at = deep ? AT_PATH : AT_DEPTH;
    if (npats == 1 << 20) return false;
    pats[npats++] = (Pat){ neg, at, depth_of(p, len), pat_text.len, len };
    put(&pat_text, p, len);
    return true;
}

static bool space(char c) { return c == ' ' || c >= '\t' && c <= '\r'; }
static size_t trim(const char **p, const char *end) {
    while (*p < end && space(**p)) ++*p;
    while (end > *p && space(end[-1])) end--;
    return end - *p;
}

static bool include(const char *root, const char *name, char *err, size_t size) {
    char path[2 * PATH];
    snprintf(path, sizeof path, "%s/%s", root, name);
    size_t at = rule_src.len;
    if (!read_file(path, &rule_src)) {
        snprintf(err, size, "%s: не читается", name);
        return false;
    }
    const char *p = (char *)rule_src.p + at, *hi = (char *)rule_src.p + rule_src.len;
    while (p < hi) {
        const char *end = memchr(p, '\n', hi - p), *line = p;
        if (!end) end = hi;
        p = end + 1;
        size_t len = trim(&line, end);
        if (!len || len > 1 && !memcmp(line, "//", 2)) continue;
        if (len > 9 && !memcmp(line, "#include ", 9)) {
            const char *file = line + 9;
            char other[PATH];
            snprintf(other, sizeof other, "%.*s", (int)trim(&file, line + len), file);
            if (!include(root, other, err, size)) return false;
        } else if (!add_rule(line, len)) {
            snprintf(err, size, "%s: правило не поддерживается: %.*s", name, (int)len, line);
            return false;
        }
    }
    return true;
}

bool load_rules(const char *root, Rules *r, char *err, size_t size) {
    rule_src.len = 0;
    r->lo = npats;
    bool ok = include(root, ".stignore", err, size);
    r->n = npats - r->lo;
    return ok;
}

bool ignored(Rules r, u32 first) { return first < r.n && !pats[r.lo + first].neg; }

static bool hits(const Pat *p, const char *path, const char *name, const char *end, u32 level) {
    const char *t = (char *)pat_text.p + p->text, *te = t + p->len;
    if (p->at == AT_NAME) return glob(t, te, name, end);
    if (p->at == AT_DEPTH) return p->depth == level && glob(t, te, path, end);
    if (glob(t, te, path, end)) return true;
    if (p->at == AT_TAIL)
        for (const char *s = path; (s = memchr(s, '/', end - s));)
            if (glob(t, te, ++s, end)) return true;
    return false;
}

// Номер первого правила для path; above — ответ для его каталога, у корня r.n.
u32 first_rule(Rules r, const char *path, size_t len, u32 above) {
    const char *slash = memrchr(path, '/', len), *name = slash ? slash + 1 : path;
    u32 level = depth_of(path, len);
    for (u32 i = 0; i < above; i++)
        if (hits(&pats[r.lo + i], path, name, path + len, level)) return i;
    return above;
}

// first_rule для пути целиком, от корня папки.
u32 first_deep(Rules r, const char *path, size_t len) {
    u32 best = r.n;
    for (size_t i = 1; i <= len; i++)
        if (i == len || path[i] == '/') best = first_rule(r, path, i, best);
    return best;
}

// Может ли внутри игнорируемого каталога найтись то, что вернул `!`.
bool can_reenter(Rules r, const char *path, size_t len, u32 first) {
    u32 level = depth_of(path, len);
    for (u32 i = 0; i < first; i++) {
        Pat *p = &pats[r.lo + i];
        if (!p->neg) continue;
        if (p->at != AT_DEPTH) return true;
        if (p->depth <= level) continue;
        const char *t = (char *)pat_text.p + p->text, *cut = t;
        for (u32 seen = 0; seen < level;) seen += *cut++ == '/';
        if (glob(t, cut - 1, path, path + len)) return true;
    }
    return false;
}
