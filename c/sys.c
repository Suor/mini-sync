#include "ms.h"
#include <linux/io_uring.h>
#include <linux/io_uring.h>
#include <linux/openat2.h>
#include <stdarg.h>
#include <sys/mman.h>
#include <sys/syscall.h>

#define LIMIT (1ull << 34)

void *reserve(size_t size) {
    void *p = mmap(0, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (p == MAP_FAILED) die("out of memory");
    // Ядро отдаёт большую страницу целиком, а таблицы заняты далеко не полностью.
    madvise(p, size, MADV_NOHUGEPAGE);
    return p;
}

// Большое отдаёт системе, малое оставляет: оно скоро понадобится снова.
void release(void *p, size_t used) {
    if (used > 1 << 20) madvise(p, used, MADV_DONTNEED);
}

// Возвращает системе всё, что занято из зарезервированного; дальше там нули.
void give_back(void *p) {
    if (p) madvise(p, 1 << 30, MADV_DONTNEED);
}

void clear(Buf *b) {
    release(b->p, b->len);
    b->len = 0;
}

void free_buf(Buf *b) {
    if (b->p) munmap(b->p, LIMIT);
    *b = (Buf){ 0 };
}

u8 *room(Buf *b, size_t n) {
    if (!b->p) b->p = reserve(LIMIT);
    if (b->len + n > LIMIT) die("buffer overflow");
    return b->p + b->len;
}
void put(Buf *b, const void *p, size_t n) {
    memcpy(room(b, n), p, n);
    b->len += n;
}

void print(Buf *b, const char *fmt, ...) {
    put(b, "", 0);
    va_list args;
    va_start(args, fmt);
    b->len += vsnprintf((char *)b->p + b->len, LIMIT - b->len, fmt, args);
    va_end(args);
}

bool read_file(const char *path, Buf *out) {
    put(out, "", 0);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    ssize_t n;
    while ((n = read(fd, out->p + out->len, 1 << 20)) > 0) out->len += n;
    close(fd);
    return n == 0;
}

void die(const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    vfprintf(stderr, fmt, args);
    fputc('\n', stderr);
    exit(1);
}

#define P1 0x9E3779B185EBCA87ull
#define P2 0xC2B2AE3D27D4EB4Full
#define P3 0x165667B19E3779F9ull
#define P4 0x85EBCA77C2B2AE63ull
#define P5 0x27D4EB2F165667C5ull
static inline u64 rotl(u64 x, int n) { return x << n | x >> (64 - n); }
static inline u64 word(const u8 *p) { u64 w; memcpy(&w, p, 8); return w; }
static inline u64 mix(u64 acc, u64 w) { return rotl(acc + w * P2, 31) * P1; }
static inline u64 merge(u64 h, u64 v) { return (h ^ mix(0, v)) * P1 + P4; }

u64 xxh64(const void *data, size_t n, u64 seed) {
    const u8 *p = data, *end = p + n;
    u64 h = seed + P5;
    if (n >= 32) {
        u64 a = seed + P1 + P2, b = seed + P2, c = seed, d = seed - P1;
        for (; end - p >= 32; p += 32) a = mix(a, word(p)), b = mix(b, word(p + 8)), c = mix(c, word(p + 16)), d = mix(d, word(p + 24));
        h = rotl(a, 1) + rotl(b, 7) + rotl(c, 12) + rotl(d, 18);
        h = merge(merge(merge(merge(h, a), b), c), d);
    }
    h += n;
    for (; end - p >= 8; p += 8) h = rotl(h ^ mix(0, word(p)), 27) * P1 + P4;
    if (end - p >= 4) {
        u32 w;
        memcpy(&w, p, 4);
        h = rotl(h ^ w * P1, 23) * P2 + P3;
        p += 4;
    }
    for (; p < end; p++) h = rotl(h ^ *p * P5, 11) * P1;
    h = (h ^ h >> 33) * P2;
    h = (h ^ h >> 29) * P3;
    return h ^ h >> 32;
}

// Грубые часы втрое дешевле.
u32 now_secs(void) { struct timespec t; clock_gettime(CLOCK_REALTIME_COARSE, &t); return t.tv_sec; }
i64 now_ns(void) { struct timespec t; clock_gettime(CLOCK_REALTIME, &t); return t.tv_sec * SECOND + t.tv_nsec; }
i64 mono_ms(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000 + t.tv_nsec / 1000000; }

const char *reason(i64 e) {
    switch (e) {
    case E_CHANGED: return "changed here";
    case E_STOPPED: return "folder is stopped";
    case E_PEER: return "is changing at the peer";
    case E_WAIT: return "waits for its contents to be deleted";
    case E_NAME: return "became a directory";
    case E_TORN: return "corrupted stream";
    case E_CLOSED: return "connection closed";
    case E_WRONG: return "wrong peer or version";
    case E_CONFIG: return "new config";
    case E_WOKE: return "woke up";
    }
    return strerror(-e);
}

bool same_meta(Meta a, Meta b) { return a.kind == b.kind && a.mode == b.mode && a.size == b.size && a.mtime == b.mtime && a.ino == b.ino; }

static Meta to_meta(const struct stat *st) {
    mode_t t = st->st_mode & S_IFMT;
    if (t == S_IFREG) return (Meta){ st->st_size, st->st_mtim.tv_sec * SECOND + st->st_mtim.tv_nsec, st->st_mode & 0777, K_FILE, st->st_ino };
    if (t == S_IFLNK) return (Meta){ .mode = 0777, .kind = K_LINK };
    return (Meta){ .mode = st->st_mode & 0777, .kind = t == S_IFDIR ? K_DIR : K_OTHER };
}

// Открывает каталог rel внутри root, не проходя по симлинкам ниже корня.
int open_under(const char *root, const char *rel) {
    int top = R(open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC));
    if (top < 0 || !*rel) return top;
    struct open_how how = { .flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC, .resolve = RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH };
    int fd = R(syscall(SYS_openat2, top, rel, &how, sizeof how));
    close(top);
    return fd;
}

int stat_at(int dir, const char *name, Meta *m) {
    struct stat st;
    if (fstatat(dir, name, &st, AT_SYMLINK_NOFOLLOW) < 0) return -errno;
    *m = to_meta(&st);
    return 0;
}
int stat_fd(int fd, Meta *m) {
    struct stat st;
    if (fstat(fd, &st) < 0) return -errno;
    *m = to_meta(&st);
    return 0;
}

static struct timespec to_time(i64 t) {
    i64 ns = t % SECOND;
    return ns < 0 ? (struct timespec){ t / SECOND - 1, ns + SECOND } : (struct timespec){ t / SECOND, ns };
}
// mode — какой уже есть.
int set_meta(int fd, u16 mode, Meta m) {
    struct timespec ts[2] = { { 0, UTIME_OMIT }, to_time(m.mtime) };
    return mode != (m.mode & 0777) && fchmod(fd, m.mode) < 0 ? -errno : R(futimens(fd, ts));
}
int set_mtime(int dir, const char *name, i64 t) {
    // Оба времени сразу: смену одного mtime ядро выдаёт за запись в файл.
    struct timespec ts[2] = { { 0, UTIME_NOW }, to_time(t) };
    return R(utimensat(dir, name, ts, AT_SYMLINK_NOFOLLOW));
}

i64 pread_all(int fd, void *p, size_t n, i64 off) {
    size_t at = 0;
    while (at < n) {
        ssize_t r = pread(fd, (u8 *)p + at, n - at, off + at);
        if (r < 0) return -errno;
        if (r == 0) break;
        at += r;
    }
    return at;
}
int pwrite_all(int fd, const void *p, size_t n, i64 off) {
    for (size_t at = 0; at < n;) {
        ssize_t r = pwrite(fd, (const u8 *)p + at, n - at, off + at);
        if (r < 0) return -errno;
        at += r;
    }
    return 0;
}
int write_all(int fd, const void *p, size_t n) {
    for (size_t at = 0; at < n;) {
        ssize_t r = TEMP_FAILURE_RETRY(write(fd, (const u8 *)p + at, n - at));
        if (r < 0) return -errno;
        at += r;
    }
    return 0;
}
// Копирует начало src в dst силами ядра; на btrfs — общими экстентами.
int copy_data(int src, int dst, i64 n) {
    while (n > 0) {
        ssize_t r = copy_file_range(src, 0, dst, 0, min(n, 1ll << 30), 0);
        if (r < 0) return -errno;
        if (r == 0) break;
        n -= r;
    }
    return 0;
}

void make_parents(const char *path) {
    char p[2 * PATH];
    snprintf(p, sizeof p, "%s", path);
    for (char *s = p + 1; (s = strchr(s, '/')); *s++ = '/') {
        *s = 0;
        mkdir(p, 0755);
    }
}

// fsync всех сразу: одновременные ФС складывает. false — ядро io_uring не даёт.
bool fsync_all(const int *fds, i64 *res, u32 n) {
    struct io_uring_params p = { 0 };
    int ring = syscall(SYS_io_uring_setup, n, &p);
    if (ring < 0) return false;
    size_t asks = p.sq_off.array + p.sq_entries * sizeof(u32), answers = p.cq_off.cqes + p.cq_entries * sizeof(struct io_uring_cqe);
    size_t size = asks > answers ? asks : answers, calls_size = p.sq_entries * sizeof(struct io_uring_sqe);
    char *q = mmap(0, size, PROT_READ | PROT_WRITE, MAP_SHARED, ring, IORING_OFF_SQ_RING);
    struct io_uring_sqe *calls = mmap(0, calls_size, PROT_READ | PROT_WRITE, MAP_SHARED, ring, IORING_OFF_SQES);
    bool ok = q != MAP_FAILED && calls != MAP_FAILED;
    for (u32 i = 0; ok && i < n; i++) {
        calls[i] = (struct io_uring_sqe){ .opcode = IORING_OP_FSYNC, .fd = fds[i], .user_data = i };
        ((u32 *)(q + p.sq_off.array))[i] = i;
    }
    if (ok) __atomic_store_n((u32 *)(q + p.sq_off.tail), n, __ATOMIC_RELEASE);
    for (u32 left = n; ok && __atomic_load_n((u32 *)(q + p.cq_off.tail), __ATOMIC_ACQUIRE) < n;) {
        long r = syscall(SYS_io_uring_enter, ring, left, n, IORING_ENTER_GETEVENTS, 0, 0);
        if (r >= 0) left -= r;
        else ok = errno == EINTR;
    }
    const struct io_uring_cqe *done = (void *)(q + p.cq_off.cqes);
    for (u32 i = 0; ok && i < n; i++) res[done[i].user_data] = done[i].res;
    if (q != MAP_FAILED) munmap(q, size);
    if (calls != MAP_FAILED) munmap(calls, calls_size);
    close(ring);
    return ok;
}
