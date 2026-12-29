// Правила папки: сначала открыто всё, строка с `!` закрывает, без него открывает, решает последнее совпавшее.
#include "ms.h"

enum {
    AT_NAME,  // без `/`: сравнивается с именем на любом уровне
    AT_DEPTH, // `/a/b`: только пути этой глубины
    AT_PATH,  // `/a/**/b`: весь путь
};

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

// `*` и `?` не переходят через `/`, `**` переходит, а `**/` может не совпасть ни с чем.
static bool glob(const char *p, const char *pe, const char *s, const char *se) {
    while (p < pe) {
        if (*p == '*') {
            bool deep = p + 1 < pe && p[1] == '*';
            p += deep ? 2 : 1;
            if (p == pe) return deep || !memchr(s, '/', se - s);
            if (deep && *p == '/' && glob(p + 1, pe, s, se)) return true;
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

bool parse_pat(const char *p, size_t len, Pat *out) {
    bool open = *p != '!';
    p += !open, len -= !open;
    bool dir = len && p[len - 1] == '/';
    len -= dir;
    bool root = len && *p == '/', deep = memmem(p, len, "**", 2);
    p += root, len -= root;
    // В git скобки буквальны, в Mutagen — перечисление: молча выбрать одно значило бы не закрыть нужное.
    if (memchr(p, '{', len)) return false;
    for (const char *s = p, *end = p + len, *e; s; s = e < end ? e + 1 : 0) {
        e = memchr(s, '/', end - s) ?: end;
        size_t n = e - s;
        if (!n || n == 1 && *s == '.' || n == 2 && !memcmp(s, "..", 2) || n != 2 && memmem(s, n, "**", 2)) return false;
    }
    u8 at = !root && !memchr(p, '/', len) ? AT_NAME : deep ? AT_PATH : AT_DEPTH;
    *out = (Pat){ open, dir, at, depth_of(p, len), len, strndup(p, len) };
    return true;
}

// Может ли совпасть что-то внутри каталога path.
static bool leads(const Pat *p, const char *path, const char *end) {
    const char *t = p->text, *te = t + p->len;
    for (;;) {
        const char *part = memchr(t, '/', te - t), *name = memchr(path, '/', end - path);
        if ((part ?: te) - t == 2 && !memcmp(t, "**", 2)) return true;
        if (!part || !glob(t, part, path, name ?: end)) return false;
        if (!name) return true;
        t = part + 1;
        path = name + 1;
    }
}

u64 sum_rules(const Rules *r, u64 sum) {
    for (Pat *p = r->pats; p < r->pats + r->n; p++) {
        u8 kind[] = { p->open, p->dir, p->at == AT_NAME };
        sum = xxh64(p->text, p->len, xxh64(kind, sizeof kind, sum));
    }
    for (u32 i = 0; i < r->napart; i++) sum = xxh64(r->apart[i], strlen(r->apart[i]), sum);
    return sum;
}

// Что с path, если с каталогом над ним — up.
Gate step(const Rules *r, Gate up, const char *path, size_t len, bool dir) {
    if (up == SHUT) return SHUT;
    for (u32 i = 0; i < r->napart; i++)
        if (strlen(r->apart[i]) == len && !memcmp(r->apart[i], path, len)) return SHUT;
    const char *end = path + len, *slash = memrchr(path, '/', len), *name = slash ? slash + 1 : path;
    u32 level = depth_of(path, len), from = up == OPEN ? 0 : up, i = r->n;
    while (i-- > from) {
        const Pat *p = &r->pats[i];
        if (p->dir && !dir) continue;
        // Имя не открывает ничего в закрытом каталоге: ради него пришлось бы обходить все.
        if (p->at == AT_NAME ? (up != OPEN && p->open || !glob(p->text, p->text + p->len, name, end))
                             : (p->at == AT_DEPTH && p->depth != level || !glob(p->text, p->text + p->len, path, end))) continue;
        if (p->open) return OPEN;
        from = i + 1;
        up = SHUT;
        break;
    }
    if (up == OPEN) return OPEN;
    for (i = from; dir && i < r->n; i++)
        if (r->pats[i].open && r->pats[i].at != AT_NAME && leads(&r->pats[i], path, end)) return from;
    return SHUT;
}

// То же от корня папки.
Gate gate(const Rules *r, const char *path, size_t len, bool dir) {
    Gate g = OPEN;
    for (size_t i = 1; i <= len; i++)
        if (i == len || path[i] == '/') g = step(r, g, path, i, dir || i < len);
    return g;
}
