#include "ms.h"
#include "errors.h"

typedef u8 V16 __attribute__((vector_size(16), aligned(1), may_alias));
typedef u64 A8 __attribute__((may_alias));
typedef u64 W8 __attribute__((aligned(1), may_alias));
typedef u32 W4 __attribute__((aligned(1), may_alias));
typedef u16 W2 __attribute__((aligned(1), may_alias));
// Обращения к ним компилятор вставляет сам, уже после того как LTO выбросил лишнее.
#define KEEP __attribute__((used))

// Два куска по T, с начала и с конца, могут перекрываться.
#define ENDS(T) { T a = *(const T *)s, b = *(const T *)(s + n - sizeof(T)); *(T *)d = a; *(T *)(d + n - sizeof(T)) = b; return to; }

KEEP void *memcpy(void *restrict to, const void *restrict from, size_t n) {
    u8 *d = to;
    const u8 *s = from;
    if (n > 32) {
        if (n >= LONG) return copy_long(to, from, n);
        for (size_t i = 0; i < n - 16; i += 16) *(V16 *)(d + i) = *(const V16 *)(s + i);
        *(V16 *)(d + n - 16) = *(const V16 *)(s + n - 16);
        return to;
    }
    if (n >= 16) ENDS(V16)
    if (n >= 8) ENDS(W8)
    if (n >= 4) ENDS(W4)
    if (n >= 2) ENDS(W2)
    if (n) *d = *s;
    return to;
}

KEEP void *memmove(void *to, const void *from, size_t n) {
    u8 *d = to;
    const u8 *s = from;
    if (d + n <= s || s + n <= d) return memcpy(to, from, n);
    size_t i = 0;
    if (d < s) {
        for (; n - i >= 16; i += 16) *(V16 *)(d + i) = *(const V16 *)(s + i);
        for (; i < n; i++) d[i] = s[i];
    } else {
        while (n--) d[n] = s[n];
    }
    return to;
}

KEEP void *memset(void *to, int c, size_t n) {
    u8 *d = to;
    if (n >= LONG) return fill_long(to, c, n);
    if (n >= 16) {
        V16 v = (V16){ 0 } + (u8)c;
        for (size_t i = 0; i < n - 16; i += 16) *(V16 *)(d + i) = v;
        *(V16 *)(d + n - 16) = v;
    } else {
        for (size_t i = 0; i < n; i++) d[i] = c;
    }
    return to;
}

KEEP int memcmp(const void *x, const void *y, size_t n) {
    const u8 *a = x, *b = y;
    size_t i = 0;
    while (n - i >= 8 && *(const W8 *)(a + i) == *(const W8 *)(b + i)) i += 8;
    for (; i < n; i++)
        if (a[i] != b[i]) return a[i] - b[i];
    return 0;
}

// Старший бит стоит у первого нулевого байта слова (little-endian).
static inline u64 zeros(u64 w) { return (w - 0x0101010101010101) & ~w & 0x8080808080808080; }

KEEP size_t strlen(const char *s) {
    // Выровненное слово не переходит на следующую страницу, а лишнее в начале заполняется единицами.
    const A8 *p = (void *)((uintptr_t)s & -8);
    int skip = ((uintptr_t)s & 7) * 8;
    u64 z = zeros(*p | ((1ull << skip) - 1));
    while (!z) z = zeros(*++p);
    return (const char *)p + __builtin_ctzll(z) / 8 - s;
}
int strcmp(const char *a, const char *b) {
    while (*a && *a == *b) a++, b++;
    return (u8)*a - (u8)*b;
}
const char *find(const char *s, char c, size_t n) {
    for (; n >= 8; s += 8, n -= 8) {
        u64 z = zeros(*(const W8 *)s ^ 0x0101010101010101 * (u8)c);
        if (z) return s + __builtin_ctzll(z) / 8;
    }
    for (; n--; s++)
        if (*s == c) return s;
    return 0;
}
const char *find_last(const char *s, char c, size_t n) {
    while (n--)
        if (s[n] == c) return s + n;
    return 0;
}
bool has(const char *s, size_t n, const char *part) {
    size_t len = strlen(part), i = 0;
    // По 16 мест сразу: где совпали и первый знак, и последний, проверяется целиком.
    V16 first = (V16){ 0 } + (u8)*part, last = (V16){ 0 } + (u8)part[len - 1];
    for (; i + len + 15 <= n; i += 16) {
        typedef u64 Half __attribute__((vector_size(16)));
        Half hit = (Half)((*(const V16 *)(s + i) == first) & (*(const V16 *)(s + i + len - 1) == last));
        if (!(hit[0] | hit[1])) continue;
        for (size_t j = i; j < i + 16; j++)
            if (!memcmp(s + j, part, len)) return true;
    }
    for (; i + len <= n; i++)
        if (s[i] == *part && !memcmp(s + i, part, len)) return true;
    return false;
}
size_t upto(const char *s, char c) {
    size_t n = 0;
    while (s[n] && s[n] != c) n++;
    return n;
}

const char *error_text(int e) {
    const char *s = ERRORS;
    while (e-- > 0 && s < ERRORS + sizeof ERRORS - 1) s += strlen(s) + 1;
    return *s ? s : "Unknown error";
}

size_t textv(char *out, size_t size, const char *fmt, va_list args) {
    size_t n = 0;
    #define OUT(ch) ({ if (n < size) out[n] = ch; n++; })
    for (const char *p = fmt; *p; p++) {
        if (*p != '%') {
            OUT(*p);
            continue;
        }
        bool left = p[1] == '-', zero = p[1] == '0', wide = false;
        size_t width = 0, len, most = -1;
        for (p += 1 + (left || zero); *p >= '0' && *p <= '9'; p++) width = width * 10 + *p - '0';
        if (*p == '.') most = va_arg(args, int), p += 2;
        if (*p == 'l') wide = true, p++;
        char digits[24], *s = digits + sizeof digits;
        if (*p == 's' || *p == 'm') {
            s = *p == 's' ? va_arg(args, char *) : (char *)error_text(errno);
            for (len = 0; len < most && s[len];) len++;
        } else if (*p == 'c') {
            *--s = va_arg(args, int);
            len = 1;
        } else {
            i64 v = wide ? va_arg(args, i64) : *p == 'd' ? (i64)va_arg(args, int) : va_arg(args, u32);
            bool minus = *p == 'd' && v < 0;
            u64 u = minus ? -v : v;
            do *--s = '0' + u % 10; while (u /= 10);
            if (minus) *--s = '-';
            len = digits + sizeof digits - s;
        }
        for (size_t i = len; !left && i < width; i++) OUT(zero ? '0' : ' ');
        for (size_t i = 0; i < len; i++) OUT(s[i]);
        for (size_t i = len; left && i < width; i++) OUT(' ');
    }
    if (size) out[min(n, size - 1)] = 0;
    return n;
}

size_t text(char *out, size_t size, const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    size_t n = textv(out, size, fmt, args);
    va_end(args);
    return n;
}

i64 read_dir(int fd, void *out, size_t size) { return R(getdents64(fd, out, size)); }

static int by_name(const void *a, const void *b) { return strcmp(((Name *)a)->name, ((Name *)b)->name); }

bool open_names(const char *dir, Names *out) {
    *out = (Names){ 0 };
    int fd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0);
    if (fd < 0) return false;
    i64 n;
    u8 *buf = scratch;
    while ((n = read_dir(fd, buf, sizeof scratch)) > 0)
        for (i64 at = 0; at < n; at += ((Dent *)(buf + at))->len) {
            Dent *d = (Dent *)(buf + at);
            if (is_dot(d->name)) continue;
            size_t len = strlen(d->name) + 1;
            // Текст растёт на месте, указатели в него не портятся.
            put(&out->text, d->name, len);
            put(&out->names, &(Name){ (char *)out->text.p + out->text.len - len, d->type }, sizeof(Name));
        }
    close(fd);
    out->list = (Name *)out->names.p;
    out->n = out->names.len / sizeof(Name);
    sort(out->list, out->n, sizeof(Name), by_name);
    return true;
}
void close_names(Names *n) {
    free_buf(&n->names);
    free_buf(&n->text);
}

// Пирамидой: без памяти и без худшего случая.
void sort(void *base, size_t n, size_t size, int (*cmp)(const void *, const void *)) {
    u8 *a = base, t[size];
    for (size_t top = n / 2, end = n; end > 1;) {
        if (top) {
            top--;
        } else {
            end--;
            memcpy(t, a, size), memcpy(a, a + end * size, size), memcpy(a + end * size, t, size);
        }
        for (size_t i = top, kid; (kid = 2 * i + 1) < end; i = kid) {
            if (kid + 1 < end && cmp(a + kid * size, a + (kid + 1) * size) < 0) kid++;
            if (cmp(a + i * size, a + kid * size) >= 0) break;
            memcpy(t, a + i * size, size), memcpy(a + i * size, a + kid * size, size), memcpy(a + kid * size, t, size);
        }
    }
}

bool real_path(const char *path, char out[PATH]) {
    int fd = open(path, O_PATH | O_CLOEXEC, 0);
    if (fd < 0) return false;
    char self[32];
    text(self, sizeof self, "/proc/self/fd/%d", fd);
    ssize_t n = readlinkat(AT_FDCWD, self, out, PATH - 1);
    close(fd);
    if (n < 0) return false;
    out[n] = 0;
    return true;
}
