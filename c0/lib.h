// То немногое от libc, что нужно программе, в том виде, в каком нужно ей.
#pragma once

// ---- Байты и строки ----

void *memcpy(void *restrict d, const void *restrict s, size_t n);
void *memmove(void *d, const void *s, size_t n);
void *memset(void *d, int c, size_t n);
int memcmp(const void *a, const void *b, size_t n);
size_t strlen(const char *s);
int strcmp(const char *a, const char *b);
// 0, если не нашлось.
const char *find(const char *s, char c, size_t n);
const char *find_last(const char *s, char c, size_t n);
bool has(const char *s, size_t n, const char *part);
// Сколько байт до c или до конца строки.
size_t upto(const char *s, char c);
const char *error_text(int e);

// ---- Текст ----

// Как vsnprintf, но понимает только %s %.*s %c %d %u %lu %m и ширину с `-` или `0`.
size_t textv(char *out, size_t size, const char *fmt, va_list args);
size_t text(char *out, size_t size, const char *fmt, ...) __attribute__((format(printf, 3, 4)));

// ---- Каталоги ----

typedef struct { u64 ino; i64 off; u16 len; u8 type; char name[]; } Dent;
// Сколько байт записей легло в out, 0 — каталог кончился.
i64 read_dir(int fd, void *out, size_t size);
static inline bool is_dot(const char *s) { return *s == '.' && (!s[1] || s[1] == '.' && !s[2]); }

enum { DT_DIR = 4 };
typedef struct { const char *name; u8 type; } Name;
// Имена каталога, кроме `.` и `..`, по порядку.
typedef struct { Name *list; size_t n; Buf names, text; } Names;
bool open_names(const char *dir, Names *out);
void close_names(Names *n);

void sort(void *base, size_t n, size_t size, int (*cmp)(const void *, const void *));
// Путь без симлинков; false — такого нет.
bool real_path(const char *path, char out[PATH]);
