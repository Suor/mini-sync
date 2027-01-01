// Системные вызовы для V: строка приходит указателем и длиной, ошибка возвращается как -errno.
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/io_uring.h>
#include <linux/openat2.h>
#include <malloc.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/inotify.h>
#include <sys/timerfd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

typedef struct { uint64_t size; int64_t mtime; uint64_t ino; uint16_t mode; uint8_t kind; } MsMeta;

#define NS 1000000000LL
#define R(x) ({ int64_t r_ = (x); r_ < 0 ? -(int64_t)errno : r_; })
#define S(s) const uint8_t *s, int s##_len
#define OUT(s) uint8_t *s, int s##_len
#define Z(z, s) char z[4096]; if (s##_len >= 4096) return -ENAMETOOLONG; if (s##_len) memcpy(z, s, s##_len); z[s##_len] = 0

static void meta(const struct stat *st, MsMeta *m) {
    mode_t t = st->st_mode & S_IFMT;
    m->kind = t == S_IFREG ? 1 : t == S_IFDIR ? 2 : t == S_IFLNK ? 3 : 4;
    m->mode = m->kind == 3 ? 0777 : st->st_mode & 0777;
    m->size = m->kind == 1 ? st->st_size : 0;
    m->mtime = m->kind == 1 ? st->st_mtim.tv_sec * NS + st->st_mtim.tv_nsec : 0;
    m->ino = m->kind == 1 ? st->st_ino : 0;
}

// Открывает каталог rel внутри root, не проходя по симлинкам ниже корня.
static int64_t ms_open_dir(S(root), S(rel)) {
    Z(r, root);
    int64_t top = R(open(r, O_RDONLY | O_DIRECTORY | O_CLOEXEC));
    if (top < 0 || rel_len == 0) return top;
    char p[4096];
    int64_t fd = -ENAMETOOLONG;
    if (rel_len < 4096) {
        memcpy(p, rel, rel_len);
        p[rel_len] = 0;
        struct open_how how = { .flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC, .resolve = RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH };
        fd = R(syscall(SYS_openat2, (int)top, p, &how, sizeof how));
    }
    close(top);
    return fd;
}
static int64_t ms_open_sub(int32_t dir, S(name)) { Z(n, name); return R(openat(dir, n, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)); }
static int64_t ms_open_file(int32_t dir, S(name)) { Z(n, name); return R(openat(dir, n, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)); }
// Режим сразу нужный: пока файл не готов, секретнее, чем потом, он не будет.
static int64_t ms_create(int32_t dir, S(name), uint16_t mode) {
    Z(n, name);
    int flags = O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC;
    int64_t fd = R(openat(dir, n, flags, mode & 0777));
    if (fd != -EEXIST) return fd;
    unlinkat(dir, n, 0);
    return R(openat(dir, n, flags, mode & 0777));
}
static int64_t ms_open(S(path)) { Z(p, path); return R(open(p, O_RDONLY | O_CLOEXEC)); }
static int64_t ms_append(S(path)) { Z(p, path); return R(open(p, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644)); }
static void ms_close(int32_t fd) { close(fd); }
static int64_t ms_stat(int32_t dir, S(name), void *m) {
    Z(n, name);
    struct stat st;
    if (fstatat(dir, n, &st, AT_SYMLINK_NOFOLLOW) < 0) return -errno;
    meta(&st, m);
    return 0;
}
static int64_t ms_fstat(int32_t fd, void *m) {
    struct stat st;
    if (fstat(fd, &st) < 0) return -errno;
    meta(&st, m);
    return 0;
}
static int64_t ms_readlink(int32_t dir, S(name), OUT(out)) { Z(n, name); return R(readlinkat(dir, n, (char *)out, out_len)); }
static int64_t ms_symlink(S(target), int32_t dir, S(name)) { Z(t, target); Z(n, name); return R(symlinkat(t, dir, n)); }
static int64_t ms_rename(int32_t d1, S(from), int32_t d2, S(to), uint32_t flags) { Z(a, from); Z(b, to); return R(renameat2(d1, a, d2, b, flags)); }
static int64_t ms_unlink(int32_t dir, S(name)) { Z(n, name); return R(unlinkat(dir, n, 0)); }
static int64_t ms_rmdir(int32_t dir, S(name)) { Z(n, name); return R(unlinkat(dir, n, AT_REMOVEDIR)); }
static int64_t ms_mkdir(int32_t dir, S(name)) { Z(n, name); return R(mkdirat(dir, n, 0755)); }
static int64_t ms_chmod(int32_t dir, S(name), uint16_t mode) { Z(n, name); return R(fchmodat(dir, n, mode, 0)); }
static int64_t ms_utime(int32_t dir, S(name), int64_t t) {
    Z(n, name);
    // Оба времени сразу: смену одного mtime ядро выдаёт за запись в файл.
    struct timespec ts[2] = { { 0, UTIME_NOW }, { t / NS, t % NS } };
    if (ts[1].tv_nsec < 0) ts[1].tv_nsec += NS, ts[1].tv_sec--;
    return R(utimensat(dir, n, ts, AT_SYMLINK_NOFOLLOW));
}
// was — какой режим уже есть.
static int64_t ms_set_meta(int32_t fd, uint16_t was, uint16_t mode, int64_t t) {
    struct timespec ts[2] = { { 0, UTIME_OMIT }, { t / NS, t % NS } };
    if (ts[1].tv_nsec < 0) ts[1].tv_nsec += NS, ts[1].tv_sec--;
    if (was != (mode & 0777) && fchmod(fd, mode) < 0) return -errno;
    return R(futimens(fd, ts));
}
static int64_t ms_pread(int32_t fd, OUT(b), int64_t off) {
    int64_t n = 0;
    while (n < b_len) {
        ssize_t r = pread(fd, b + n, b_len - n, off + n);
        if (r < 0) return -errno;
        if (r == 0) break;
        n += r;
    }
    return n;
}
static int64_t ms_pwrite(int32_t fd, S(b), int64_t off) {
    for (int64_t n = 0; n < b_len;) {
        ssize_t r = pwrite(fd, b + n, b_len - n, off + n);
        if (r < 0) return -errno;
        n += r;
    }
    return 0;
}
static int64_t ms_write(int32_t fd, S(b)) {
    for (int64_t n = 0; n < b_len;) {
        ssize_t r = TEMP_FAILURE_RETRY(write(fd, b + n, b_len - n));
        if (r < 0) return -errno;
        n += r;
    }
    return 0;
}
// Ожидание сокета прерывает и ядро: сном ноутбука, закрытием io_uring.
static int64_t ms_read(int32_t fd, OUT(b)) { return R(TEMP_FAILURE_RETRY(read(fd, b, b_len))); }
// Копирует начало src в dst силами ядра; на btrfs — общими экстентами.
static int64_t ms_copy(int32_t src, int32_t dst, int64_t len) {
    while (len > 0) {
        ssize_t r = copy_file_range(src, 0, dst, 0, len < 1 << 30 ? len : 1 << 30, 0);
        if (r < 0) return -errno;
        if (r == 0) break;
        len -= r;
    }
    return 0;
}
static int64_t ms_truncate(int32_t fd, int64_t size) { return R(ftruncate(fd, size)); }
static int64_t ms_fsync(int32_t fd) { return R(fsync(fd)); }
static int64_t ms_syncfs(int32_t fd) { return R(syncfs(fd)); }
static int64_t ms_dev(S(path)) { Z(p, path); struct stat st; return stat(p, &st) < 0 ? -errno : (int64_t)st.st_dev; }
static void ms_start_write(int32_t fd) { sync_file_range(fd, 0, 0, SYNC_FILE_RANGE_WRITE); }
// fsync всех сразу: одновременные ФС складывает. false — ядро io_uring не даёт.
static bool ms_fsync_all(const int *fds, int64_t *res, int n) {
    struct io_uring_params p = { 0 };
    int ring = syscall(SYS_io_uring_setup, n, &p);
    if (ring < 0) return false;
    size_t asks = p.sq_off.array + p.sq_entries * sizeof(uint32_t), answers = p.cq_off.cqes + p.cq_entries * sizeof(struct io_uring_cqe);
    size_t size = asks > answers ? asks : answers, calls_size = p.sq_entries * sizeof(struct io_uring_sqe);
    char *q = mmap(0, size, PROT_READ | PROT_WRITE, MAP_SHARED, ring, IORING_OFF_SQ_RING);
    struct io_uring_sqe *calls = mmap(0, calls_size, PROT_READ | PROT_WRITE, MAP_SHARED, ring, IORING_OFF_SQES);
    bool ok = q != MAP_FAILED && calls != MAP_FAILED;
    for (uint32_t i = 0; ok && i < (uint32_t)n; i++) {
        calls[i] = (struct io_uring_sqe){ .opcode = IORING_OP_FSYNC, .fd = fds[i], .user_data = i };
        ((uint32_t *)(q + p.sq_off.array))[i] = i;
    }
    if (ok) __atomic_store_n((uint32_t *)(q + p.sq_off.tail), n, __ATOMIC_RELEASE);
    for (uint32_t left = n; ok && __atomic_load_n((uint32_t *)(q + p.cq_off.tail), __ATOMIC_ACQUIRE) < (uint32_t)n;) {
        long r = syscall(SYS_io_uring_enter, ring, left, n, IORING_ENTER_GETEVENTS, 0, 0);
        if (r >= 0) left -= r;
        else ok = errno == EINTR;
    }
    const struct io_uring_cqe *done = (void *)(q + p.cq_off.cqes);
    for (uint32_t i = 0; ok && i < (uint32_t)n; i++) res[done[i].user_data] = done[i].res;
    if (q != MAP_FAILED) munmap(q, size);
    if (calls != MAP_FAILED) munmap(calls, calls_size);
    close(ring);
    return ok;
}
// 1 — в каталоге что-то есть, 0 — пуст.
static int64_t ms_filled(S(path)) {
    Z(p, path);
    DIR *d = opendir(p);
    if (!d) return -errno;
    struct dirent *e;
    while ((e = readdir(d)) && (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")));
    closedir(d);
    return !!e;
}
// Запускает программу заново с теми же аргументами.
static void ms_restart(void) {
    static char line[128 << 10], *args[64];
    int fd = open("/proc/self/cmdline", O_RDONLY | O_CLOEXEC);
    ssize_t n = read(fd, line, sizeof line - 1);
    char *p = line;
    for (int i = 0; p < line + n && i < 63; p += strlen(p) + 1) args[i++] = p;
    execvp(*args, args);
}
static int64_t ms_getdents(int32_t fd, OUT(b)) { return R(syscall(SYS_getdents64, fd, b, b_len)); }
static int64_t ms_realpath(S(path), OUT(out)) {
    Z(p, path);
    char b[4096];
    if (!realpath(p, b)) return -errno;
    int64_t n = strlen(b);
    if (n > out_len) return -ENAMETOOLONG;
    memcpy(out, b, n);
    return n;
}
static int64_t ms_lock(S(path)) {
    Z(p, path);
    int64_t fd = R(open(p, O_RDWR | O_CREAT | O_CLOEXEC, 0644));
    return fd < 0 ? fd : R(flock(fd, LOCK_EX | LOCK_NB));
}

static int64_t ms_inotify(void) { return R(inotify_init1(IN_NONBLOCK | IN_CLOEXEC)); }
// Готов к чтению, когда машина проснулась или часы перевели.
static int64_t ms_waker(void) {
    int fd = timerfd_create(CLOCK_REALTIME, TFD_NONBLOCK | TFD_CLOEXEC);
    timerfd_settime(fd, TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET, &(struct itimerspec){ .it_value.tv_sec = 1L << 33 }, 0);
    return R(fd);
}
static int64_t ms_watch(int32_t ino, S(path), uint32_t mask) { Z(p, path); return R(inotify_add_watch(ino, p, mask)); }
static void ms_unwatch(int32_t ino, int32_t wd) { inotify_rm_watch(ino, wd); }

static int64_t ms_ip(S(s)) { Z(z, s); struct in_addr a; return inet_pton(AF_INET, z, &a) == 1 ? (int64_t)a.s_addr : -EINVAL; }
static struct sockaddr_in addr(uint32_t ip, int32_t port) {
    return (struct sockaddr_in){ .sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = ip };
}
static int64_t ms_listen(uint32_t ip, int32_t port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0), on = 1;
    struct sockaddr_in a = addr(ip, port);
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    if (!bind(fd, (void *)&a, sizeof a) && !listen(fd, 8)) return fd;
    int e = errno;
    close(fd);
    return -e;
}
static int64_t ms_accept(int32_t l, uint32_t *ip) {
    struct sockaddr_in a = { 0 };
    socklen_t n = sizeof a;
    int64_t fd = R(accept4(l, (void *)&a, &n, SOCK_NONBLOCK | SOCK_CLOEXEC));
    *ip = a.sin_addr.s_addr;
    return fd;
}
#ifndef TCP_RTO_MAX_MS
#define TCP_RTO_MAX_MS 44
#endif
static void ms_tune(int32_t fd) {
    int opts[][3] = { { IPPROTO_TCP, TCP_NODELAY, 1 }, { SOL_SOCKET, SO_KEEPALIVE, 1 }, { IPPROTO_TCP, TCP_KEEPIDLE, 60 },
                      { IPPROTO_TCP, TCP_KEEPINTVL, 15 }, { IPPROTO_TCP, TCP_KEEPCNT, 4 }, { IPPROTO_TCP, TCP_USER_TIMEOUT, 300000 },
                      { IPPROTO_TCP, TCP_NOTSENT_LOWAT, 128 << 10 },
                      // Иначе после пропажи сети следующая попытка будет через столько же, сколько её не было.
                      { IPPROTO_TCP, TCP_RTO_MAX_MS, 2000 } };
    for (size_t i = 0; i < sizeof opts / sizeof *opts; i++) setsockopt(fd, opts[i][0], opts[i][1], &opts[i][2], sizeof(int));
    // cubic принимает потери и дрожь задержки за затор. Без модуля tcp_bbr останется он.
    setsockopt(fd, IPPROTO_TCP, TCP_CONGESTION, "bbr", 3);
}
static int64_t ms_connect(uint32_t ip, int32_t port) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    struct sockaddr_in a = addr(ip, port);
    ms_tune(fd);
    if (connect(fd, (void *)&a, sizeof a) == 0 || errno == EINPROGRESS) return fd;
    int e = errno;
    close(fd);
    return -e;
}
static int64_t ms_sock_error(int32_t fd) {
    int e = 0;
    socklen_t n = sizeof e;
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &e, &n);
    return -e;
}
static int64_t ms_recv(int32_t fd, OUT(b)) { return R(recv(fd, b, b_len, 0)); }
static int64_t ms_send(int32_t fd, S(b)) { return R(send(fd, b, b_len, MSG_NOSIGNAL)); }
static int64_t ms_unix(S(path), bool serve) {
    struct sockaddr_un a = { .sun_family = AF_UNIX };
    if (path_len >= (int)sizeof a.sun_path) return -ENAMETOOLONG;
    memcpy(a.sun_path, path, path_len);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | (serve ? SOCK_NONBLOCK : 0), 0);
    if (!serve) return connect(fd, (void *)&a, sizeof a) < 0 ? -errno : fd;
    unlink(a.sun_path);
    return bind(fd, (void *)&a, sizeof a) < 0 || listen(fd, 8) < 0 ? -errno : fd;
}
static int64_t ms_accept_unix(int32_t l) {
    int64_t fd = R(accept4(l, 0, 0, SOCK_CLOEXEC));
    struct timeval t = { 1, 0 };
    if (fd >= 0) setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, sizeof t), setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &t, sizeof t);
    return fd;
}
static int64_t ms_poll(void *fds, int n, int64_t ms) { return R(poll(fds, n, ms)); }

// Грубые часы втрое дешевле.
static int64_t ms_now_secs(void) { struct timespec t; clock_gettime(CLOCK_REALTIME_COARSE, &t); return t.tv_sec; }
static int64_t ms_now(void) { struct timespec t; clock_gettime(CLOCK_REALTIME, &t); return t.tv_sec * NS + t.tv_nsec; }
static int64_t ms_mono(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec * 1000 + t.tv_nsec / 1000000; }
// Местное время как YYYYMMDD-HHMMSS; out — ровно 15 байт.
static void ms_stamp(int64_t secs, OUT(out)) {
    struct tm tm;
    char b[16];
    localtime_r(&secs, &tm);
    strftime(b, sizeof b, "%Y%m%d-%H%M%S", &tm);
    memcpy(out, b, out_len);
}
static int64_t ms_parse_stamp(S(s)) {
    char b[16] = { 0 };
    struct tm tm = { .tm_isdst = -1 };
    if (s_len != 15) return -1;
    memcpy(b, s, 15);
    const char *end = strptime(b, "%Y%m%d-%H%M%S", &tm);
    return end && !*end ? mktime(&tm) : -1;
}
static void ms_trim(void) { malloc_trim(0); }

#undef S
#undef OUT
#undef R
#undef Z
#undef NS
