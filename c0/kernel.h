// Вызовы ядра под привычными именами: при ошибке -1 и errno.
#pragma once
#include <asm/fcntl.h>
#include <asm/poll.h>
#include <asm/stat.h>
#include <linux/errno.h>
#include <linux/fcntl.h>
#include <linux/fs.h>
#include <linux/in.h>
#include <linux/io_uring.h>
#include <linux/inotify.h>
#include <linux/timerfd.h>
#include <linux/mman.h>
#include <linux/openat2.h>
#include <linux/socket.h>
#include <linux/stat.h>
#include <linux/tcp.h>
#include <linux/time.h>
#include <linux/un.h>
#include <linux/utsname.h>
#include <asm/socket.h>

typedef long ssize_t;

// Этого в заголовках ядра для программ нет.
enum { AF_UNIX = 1, AF_INET = 2, SOCK_STREAM = 1, SOCK_NONBLOCK = O_NONBLOCK, SOCK_CLOEXEC = O_CLOEXEC, MSG_NOSIGNAL = 0x4000, SIGPIPE = 13 };
#define UTIME_NOW ((1l << 30) - 1)
#ifndef TCP_RTO_MAX_MS
#define TCP_RTO_MAX_MS 44
#endif

extern int errno;

static inline long result(long r) {
    if (r >= 0 || r < -4095) return r;
    errno = -r;
    return -1;
}
#define A(x) ((long)(x))
#define CALL6(n, a, b, c, d, e, f, ...) result(syscall6(__NR_##n, A(a), A(b), A(c), A(d), A(e), A(f)))
#define CALL(n, ...) CALL6(n, __VA_ARGS__, 0, 0, 0, 0, 0, 0)

// Ожидание сокета прерывает и ядро: сном ноутбука, закрытием io_uring.
#define RETRY(call) ({ long r; do r = call; while (r < 0 && errno == EINTR); r; })
static inline ssize_t read(int fd, void *p, size_t n) { return RETRY(CALL(read, fd, p, n)); }
static inline ssize_t write(int fd, const void *p, size_t n) { return RETRY(CALL(write, fd, p, n)); }
static inline ssize_t pread(int fd, void *p, size_t n, long off) { return CALL(pread64, fd, p, n, off); }
static inline ssize_t pwrite(int fd, const void *p, size_t n, long off) { return CALL(pwrite64, fd, p, n, off); }
static inline int openat(int dir, const char *name, int flags, int mode) { return CALL(openat, dir, name, flags, mode); }
static inline int open(const char *path, int flags, int mode) { return openat(AT_FDCWD, path, flags, mode); }
static inline int openat2(int dir, const char *name, const struct open_how *how) { return CALL(openat2, dir, name, how, sizeof *how); }
static inline int close(int fd) { return CALL(close, fd); }
static inline long getdents64(int fd, void *p, size_t n) { return CALL(getdents64, fd, p, n); }
static inline int fstatat(int dir, const char *name, struct stat *st, int flags) { return CALL(newfstatat, dir, name, st, flags); }
static inline int stat(const char *path, struct stat *st) { return fstatat(AT_FDCWD, path, st, 0); }
static inline int lstat(const char *path, struct stat *st) { return fstatat(AT_FDCWD, path, st, AT_SYMLINK_NOFOLLOW); }
static inline int fstat(int fd, struct stat *st) { return CALL(fstat, fd, st); }
static inline ssize_t readlinkat(int dir, const char *name, char *out, size_t n) { return CALL(readlinkat, dir, name, out, n); }
static inline int symlinkat(const char *to, int dir, const char *name) { return CALL(symlinkat, to, dir, name); }
static inline int mkdirat(int dir, const char *name, int mode) { return CALL(mkdirat, dir, name, mode); }
static inline int mkdir(const char *path, int mode) { return mkdirat(AT_FDCWD, path, mode); }
static inline int unlinkat(int dir, const char *name, int flags) { return CALL(unlinkat, dir, name, flags); }
static inline int unlink(const char *path) { return unlinkat(AT_FDCWD, path, 0); }
static inline int rmdir(const char *path) { return unlinkat(AT_FDCWD, path, AT_REMOVEDIR); }
static inline int renameat2(int d1, const char *from, int d2, const char *to, unsigned flags) { return CALL(renameat2, d1, from, d2, to, flags); }
static inline int renameat(int d1, const char *from, int d2, const char *to) { return renameat2(d1, from, d2, to, 0); }
static inline int rename(const char *from, const char *to) { return renameat(AT_FDCWD, from, AT_FDCWD, to); }
static inline int fchmod(int fd, int mode) { return CALL(fchmod, fd, mode); }
static inline int fchmodat(int dir, const char *name, int mode) { return CALL(fchmodat, dir, name, mode); }
// Без имени — сам fd.
static inline int utimensat(int dir, const char *name, const struct timespec ts[2], int flags) { return CALL(utimensat, dir, name, ts, flags); }
static inline int ftruncate(int fd, long n) { return CALL(ftruncate, fd, n); }
static inline int fsync(int fd) { return CALL(fsync, fd); }
static inline int syncfs(int fd) { return CALL(syncfs, fd); }
static inline int io_uring_setup(unsigned n, struct io_uring_params *p) { return CALL(io_uring_setup, n, p); }
static inline int io_uring_enter(int ring, unsigned ask, unsigned wait, unsigned flags) { return CALL(io_uring_enter, ring, ask, wait, flags); }
static inline int flock(int fd, int how) { return CALL(flock, fd, how); }
static inline int sync_file_range(int fd, long off, long n, unsigned flags) { return CALL(sync_file_range, fd, off, n, flags); }
static inline ssize_t copy_file_range(int src, int dst, size_t n) { return CALL(copy_file_range, src, 0, dst, 0, n, 0); }
static inline int inotify_init(int flags) { return CALL(inotify_init1, flags); }
static inline int inotify_add_watch(int fd, const char *path, u32 mask) { return CALL(inotify_add_watch, fd, path, mask); }
static inline int inotify_rm_watch(int fd, int wd) { return CALL(inotify_rm_watch, fd, wd); }
static inline int timerfd_create(int clock, int flags) { return CALL(timerfd_create, clock, flags); }
static inline int timerfd_settime(int fd, int flags, const struct itimerspec *t, struct itimerspec *old) { return CALL(timerfd_settime, fd, flags, t, old); }
static inline int poll(struct pollfd *fds, size_t n, long ms) {
    struct timespec t = { ms / 1000, ms % 1000 * 1000000 };
    return CALL(ppoll, fds, n, &t, 0, 0);
}
static inline int socket(int family, int type) { return CALL(socket, family, type, 0); }
static inline int bind(int fd, const void *a, size_t n) { return CALL(bind, fd, a, n); }
static inline int listen(int fd, int n) { return CALL(listen, fd, n); }
static inline int connect(int fd, const void *a, size_t n) { return CALL(connect, fd, a, n); }
static inline int accept4(int fd, void *a, int *n, int flags) { return CALL(accept4, fd, a, n, flags); }
static inline ssize_t recv(int fd, void *p, size_t n) { return CALL(recvfrom, fd, p, n, 0, 0, 0); }
static inline ssize_t send(int fd, const void *p, size_t n) { return CALL(sendto, fd, p, n, MSG_NOSIGNAL, 0, 0); }
static inline int setsockopt(int fd, int level, int name, const void *p, int n) { return CALL(setsockopt, fd, level, name, p, n); }
static inline int getsockopt(int fd, int level, int name, void *p, int *n) { return CALL(getsockopt, fd, level, name, p, n); }
static inline void *mmap_anon(size_t n) { return (void *)CALL(mmap, 0, n, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0); }
#define MAP_FAILED ((void *)-1)
static inline void *mmap_shared(size_t n, int fd, long off) { return (void *)CALL(mmap, 0, n, PROT_READ | PROT_WRITE, MAP_SHARED, fd, off); }
static inline int munmap(void *p, size_t n) { return CALL(munmap, p, n); }
static inline int madvise(void *p, size_t n, int how) { return CALL(madvise, p, n, how); }
static inline int uname(struct new_utsname *u) { return CALL(uname, u); }
static inline int execve(const char *path, char *const *argv, char *const *env) { return CALL(execve, path, argv, env); }
_Noreturn static inline void exit(int code) { for (;;) CALL(exit_group, code); }
// Обработчика нет, поэтому и возвращаться из него не надо.
static inline void ignore_signal(int sig) { CALL(rt_sigaction, sig, (long[4]){ 1 }, 0, 8); }
