// Обёртки над Linux: владение, ошибки, память, время.
module;
#include <cerrno>
#include <cstdio>
#include <dirent.h>
#include <fcntl.h>
#include <linux/io_uring.h>
#include <linux/openat2.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
export module sys;
import std;

export {

using u8 = std::uint8_t;
using u16 = std::uint16_t;
using u32 = std::uint32_t;
using u64 = std::uint64_t;
using i64 = std::int64_t;
using std::size_t;
using std::string_view;

constexpr i64 SECOND = 1'000'000'000;
constexpr u32 NIL = ~0u;
constexpr size_t PATH = 4096;

template <class... A> [[noreturn]] void die(std::format_string<A...> fmt, A &&...args) {
    std::println(stderr, fmt, std::forward<A>(args)...);
    std::exit(1);
}

// ---- Ошибки ----

// Номер errno или своя причина за их пределами.
enum class Err : int { changed = 1001, stopped, peer, wait, torn, closed, wrong, config, woke };
template <class T = void> using Result = std::expected<T, Err>;
using Bad = std::unexpected<Err>;

Err last_error() { return Err{errno}; }
std::string reason(Err e) {
    switch (e) {
    case Err::changed: return "changed here";
    case Err::stopped: return "folder is stopped";
    case Err::peer: return "is changing at the peer";
    case Err::wait: return "waits for its contents to be deleted";
    case Err::torn: return "corrupted stream";
    case Err::closed: return "connection closed";
    case Err::wrong: return "wrong peer or version";
    case Err::config: return "new config";
    case Err::woke: return "woke up";
    }
    return std::strerror(int(e));
}

// Итог вызова, от которого нужен только успех.
Result<> done(long r) {
    if (r < 0) return Bad(last_error());
    return {};
}
template <class T> bool is(const Result<T> &r, int code) { return !r && r.error() == Err{code}; }

// Повторяет прерванный вызов.
template <class F> auto retry(F call) {
    for (;;)
        if (auto r = call(); r >= 0 || errno != EINTR) return r;
}

// ---- Память ----

// Растущий массив: адреса зарезервированы сразу, поэтому ссылки внутрь не портятся, а память занимает только записанное.
template <class T> requires std::is_trivially_copyable_v<T> class Arena {
    static constexpr size_t SPACE = 1uz << 34;
    T *p = nullptr;
    size_t n = 0;

    [[gnu::cold]] void reserve() {
        void *at = mmap(nullptr, SPACE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
        if (at == MAP_FAILED) die("out of memory");
        // Ядро отдаёт большую страницу целиком, а таблицы заняты далеко не полностью.
        madvise(at, SPACE, MADV_NOHUGEPAGE);
        p = static_cast<T *>(at);
    }
    void release(size_t bytes) { madvise(static_cast<void *>(p), bytes, MADV_DONTNEED); }

public:
    Arena() = default;
    Arena(Arena &&o) noexcept : p(std::exchange(o.p, nullptr)), n(std::exchange(o.n, 0)) {}
    Arena &operator=(Arena &&o) noexcept {
        std::swap(p, o.p);
        std::swap(n, o.n);
        return *this;
    }
    ~Arena() {
        if (p) munmap(static_cast<void *>(p), SPACE);
    }

    // Через span: он проверяет границы.
    T &operator[](size_t i) { return std::span(p, n)[i]; }
    const T &operator[](size_t i) const { return std::span(p, n)[i]; }
    T *data() const { return p; }
    size_t size() const { return n; }
    bool empty() const { return !n; }
    T *begin() const { return p; }
    T *end() const { return p + n; }

    // Место ещё под k; занято оно, только когда позовут grow.
    T *room(size_t k) {
        if (!p) [[unlikely]] reserve();
        if (k > SPACE / sizeof(T) - n) [[unlikely]] die("out of memory");
        return p + n;
    }
    void grow(size_t k) { n += k; }
    void push(const T &v) {
        *room(1) = v;
        n++;
    }
    void append(const T *from, size_t k) {
        std::copy_n(from, k, room(k));
        n += k;
    }
    void append(string_view s) requires std::same_as<T, char> { append(s.data(), s.size()); }
    string_view view(size_t from = 0) const requires std::same_as<T, char> { return {p + from, n - from}; }

    void cut(size_t to) { n = to; }
    // Убирает первые k.
    void shift(size_t k) {
        n -= k;
        std::memmove(p, p + k, n * sizeof(T));
    }
    // Большое отдаёт системе, малое оставляет: оно скоро понадобится снова. used — сколько было занято.
    void clear(size_t used) {
        if (used * sizeof(T) > 1 << 20) release(used * sizeof(T));
        n = 0;
    }
    void clear() { clear(n); }
    // Пустой возвращает системе всё.
    void rest() {
        if (p && !n) release(1 << 30);
    }
};
using Buf = Arena<char>;

// Строка с нулём на конце: её можно отдать ядру.
struct Zstr : string_view {
    constexpr Zstr(const char *s) : string_view(s) {}
    constexpr Zstr(const char *s, size_t len) : string_view(s, len) {}
    Zstr(const std::string &s) : string_view(s) {}
    const char *c() const { return data(); }
};

// Путь без выделения памяти; не обнуляется.
struct Path {
    char at[PATH];
    size_t len;
    operator Zstr() const { return {at, len}; }
    Zstr z() const { return {at, len}; }
};

// ---- Числа ----

constexpr u64 P1 = 0x9E3779B185EBCA87, P2 = 0xC2B2AE3D27D4EB4F, P3 = 0x165667B19E3779F9, P4 = 0x85EBCA77C2B2AE63, P5 = 0x27D4EB2F165667C5;

template <class T> T load(const char *p) {
    T v;
    std::memcpy(&v, p, sizeof v);
    return v;
}

u64 xxh64(string_view s, u64 seed = 0) {
    constexpr auto mix = [](u64 acc, u64 w) { return std::rotl(acc + w * P2, 31) * P1; };
    const char *p = s.data(), *end = p + s.size();
    u64 h = seed + P5;
    if (s.size() >= 32) {
        u64 a = seed + P1 + P2, b = seed + P2, c = seed, d = seed - P1;
        for (; end - p >= 32; p += 32) {
            a = mix(a, load<u64>(p));
            b = mix(b, load<u64>(p + 8));
            c = mix(c, load<u64>(p + 16));
            d = mix(d, load<u64>(p + 24));
        }
        h = std::rotl(a, 1) + std::rotl(b, 7) + std::rotl(c, 12) + std::rotl(d, 18);
        for (u64 v : {a, b, c, d}) h = (h ^ mix(0, v)) * P1 + P4;
    }
    h += s.size();
    for (; end - p >= 8; p += 8) h = std::rotl(h ^ mix(0, load<u64>(p)), 27) * P1 + P4;
    if (end - p >= 4) {
        h = std::rotl(h ^ load<u32>(p) * P1, 23) * P2 + P3;
        p += 4;
    }
    for (; p < end; p++) h = std::rotl(h ^ u8(*p) * P5, 11) * P1;
    h = (h ^ h >> 33) * P2;
    h = (h ^ h >> 29) * P3;
    return h ^ h >> 32;
}

i64 clock_ns(clockid_t which) {
    timespec t;
    clock_gettime(which, &t);
    return t.tv_sec * SECOND + t.tv_nsec;
}
// Грубые часы втрое дешевле.
u32 now_secs() { return u32(clock_ns(CLOCK_REALTIME_COARSE) / SECOND); }
i64 now_ns() { return clock_ns(CLOCK_REALTIME); }
i64 mono_ms() { return clock_ns(CLOCK_MONOTONIC) / 1'000'000; }

// ---- Файлы ----

class Fd {
    int fd = -1;

public:
    Fd() = default;
    explicit Fd(int fd) : fd(fd) {}
    Fd(Fd &&o) noexcept : fd(std::exchange(o.fd, -1)) {}
    Fd &operator=(Fd &&o) noexcept {
        std::swap(fd, o.fd);
        return *this;
    }
    ~Fd() { reset(); }
    void reset() {
        if (fd >= 0) close(fd);
        fd = -1;
    }
    explicit operator bool() const { return fd >= 0; }
    operator int() const { return fd; }
};
Result<Fd> own(long fd) {
    if (fd < 0) return Bad(last_error());
    return Fd(int(fd));
}

enum class Kind : u8 { none, file, dir, link, other };
// Бит в mode: содержимое сменилось при тех же размере и mtime, верить им нельзя.
constexpr u16 SWAPPED = 0x8000;
// Писали после последней сверки. Не для пира и не для журнала.
constexpr u16 TOUCHED = 0x4000;
// Пометка поля, которого нет в общем виде записи.
struct Local {};
struct Meta {
    Kind kind{};
    u16 mode = 0;
    u64 size = 0;
    i64 mtime = 0;
    [[=Local{}]] u64 ino = 0; // только у файла, 0 — неизвестен
    bool operator==(const Meta &) const = default;
};

Meta to_meta(const struct stat &st) {
    const u16 mode = st.st_mode & 0777;
    switch (st.st_mode & S_IFMT) {
    case S_IFREG: return {Kind::file, mode, u64(st.st_size), st.st_mtim.tv_sec * SECOND + st.st_mtim.tv_nsec, st.st_ino};
    case S_IFLNK: return {Kind::link, 0777};
    case S_IFDIR: return {Kind::dir, mode};
    }
    return {Kind::other, mode};
}
Result<Meta> stat_at(int dir, Zstr name) {
    struct stat st;
    return done(fstatat(dir, name.c(), &st, AT_SYMLINK_NOFOLLOW)).transform([&] { return to_meta(st); });
}
Result<Meta> stat_fd(int fd) {
    struct stat st;
    return done(fstat(fd, &st)).transform([&] { return to_meta(st); });
}

Result<Fd> open_at(int dir, Zstr name, int flags, mode_t mode = 0) { return own(openat(dir, name.c(), flags | O_CLOEXEC, mode)); }

// Открывает каталог rel внутри root, не проходя по симлинкам ниже корня.
Result<Fd> open_under(Zstr root, Zstr rel) {
    auto top = open_at(AT_FDCWD, root, O_RDONLY | O_DIRECTORY);
    if (!top || rel.empty()) return top;
    open_how how{.flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC, .mode = 0, .resolve = RESOLVE_NO_SYMLINKS | RESOLVE_BENEATH};
    return own(syscall(SYS_openat2, int(*top), rel.c(), &how, sizeof how));
}

Result<> move(int dir, Zstr from, Zstr to, unsigned flags) { return done(renameat2(dir, from.c(), dir, to.c(), flags)); }
Result<> unlink_at(int dir, Zstr name, int flags = 0) { return done(unlinkat(dir, name.c(), flags)); }
// Временный файл: останется — уберёт первый проход следующего запуска.
void drop_at(int dir, Zstr name) { unlinkat(dir, name.c(), 0); }

string_view read_link(int dir, Zstr name, std::span<char> to) {
    const ssize_t n = readlinkat(dir, name.c(), to.data(), to.size());
    return {to.data(), size_t(std::max<ssize_t>(n, 0))};
}

std::array<timespec, 2> times(i64 t) {
    const i64 ns = (t % SECOND + SECOND) % SECOND;
    // Оба времени сразу: смену одного mtime ядро выдаёт за запись в файл.
    return {timespec{0, UTIME_NOW}, timespec{(t - ns) / SECOND, ns}};
}
// was — какие права уже есть.
Result<> set_meta(int fd, u16 was, const Meta &m) {
    if (was != (m.mode & 0777) && fchmod(fd, m.mode) < 0) return Bad(last_error());
    return done(futimens(fd, times(m.mtime).data()));
}
Result<> set_mtime(int dir, Zstr name, i64 t) { return done(utimensat(dir, name.c(), times(t).data(), AT_SYMLINK_NOFOLLOW)); }

// Сколько прочитано: меньше n — файл кончился.
Result<size_t> pread_all(int fd, char *p, size_t n, i64 off) {
    size_t at = 0;
    while (at < n) {
        const ssize_t r = pread(fd, p + at, n - at, off + i64(at));
        if (r < 0) return Bad(last_error());
        if (r == 0) break;
        at += size_t(r);
    }
    return at;
}
Result<> pwrite_all(int fd, string_view s, i64 off) {
    while (!s.empty()) {
        const ssize_t r = pwrite(fd, s.data(), s.size(), off);
        if (r < 0) return Bad(last_error());
        s.remove_prefix(size_t(r));
        off += r;
    }
    return {};
}
Result<> write_all(int fd, string_view s) {
    while (!s.empty()) {
        const ssize_t r = retry([&] { return write(fd, s.data(), s.size()); });
        if (r < 0) return Bad(last_error());
        s.remove_prefix(size_t(r));
    }
    return {};
}
// Копирует начало src в dst силами ядра; на btrfs — общими экстентами.
Result<> copy_data(int src, int dst, u64 n) {
    while (n > 0) {
        const ssize_t r = copy_file_range(src, nullptr, dst, nullptr, std::min(n, 1ul << 30), 0);
        if (r < 0) return Bad(last_error());
        if (r == 0) break;
        n -= u64(r);
    }
    return {};
}

Result<Buf> read_file(Zstr path) {
    auto fd = open_at(AT_FDCWD, path, O_RDONLY);
    if (!fd) return Bad(fd.error());
    Buf out;
    for (;;) {
        const ssize_t n = read(*fd, out.room(1 << 20), 1 << 20);
        if (n < 0) return Bad(last_error());
        if (n == 0) return out;
        out.grow(size_t(n));
    }
}

void make_parents(std::string path) {
    for (size_t at = 1; (at = path.find('/', at)) != path.npos; path[at++] = '/') {
        path[at] = 0;
        mkdir(path.c_str(), 0755);
    }
}

bool dots(string_view name) { return name == "." || name == ".."; }

struct Listed {
    std::string name;
    bool dir;
};
// Содержимое каталога; недоступный пуст.
std::vector<Listed> list_dir(Zstr path) {
    std::vector<Listed> out;
    const std::unique_ptr<DIR, decltype([](DIR *d) { closedir(d); })> d(opendir(path.c()));
    while (const dirent *e = d ? readdir(d.get()) : nullptr)
        if (!dots(e->d_name)) out.emplace_back(e->d_name, e->d_type == DT_DIR);
    return out;
}

struct Mapped {
    void *p;
    size_t size;
    Mapped(int fd, size_t size, i64 off) : p(mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, off)), size(size) {}
    Mapped(Mapped &&) = delete;
    ~Mapped() {
        if (*this) munmap(p, size);
    }
    explicit operator bool() const { return p != MAP_FAILED; }
    template <class T> T *at(size_t off) const { return reinterpret_cast<T *>(static_cast<char *>(p) + off); }
};

// fsync всех сразу: одновременные ФС складывает. Пусто — ядро io_uring не даёт.
std::vector<Result<>> fsync_all(std::span<const int> fds) {
    const u32 n = u32(fds.size());
    io_uring_params p{};
    const Fd ring(int(syscall(SYS_io_uring_setup, n, &p)));
    if (!ring) return {};
    const Mapped q(ring, std::max(p.sq_off.array + p.sq_entries * sizeof(u32), p.cq_off.cqes + p.cq_entries * sizeof(io_uring_cqe)), IORING_OFF_SQ_RING);
    const Mapped calls(ring, p.sq_entries * sizeof(io_uring_sqe), IORING_OFF_SQES);
    if (!q || !calls) return {};
    for (u32 i = 0; i < n; i++) {
        io_uring_sqe ask{};
        ask.opcode = IORING_OP_FSYNC;
        ask.fd = fds[i];
        ask.user_data = i;
        calls.at<io_uring_sqe>(0)[i] = ask;
        q.at<u32>(p.sq_off.array)[i] = i;
    }
    std::atomic_ref(*q.at<u32>(p.sq_off.tail)).store(n, std::memory_order_release);
    for (u32 left = n; std::atomic_ref(*q.at<u32>(p.cq_off.tail)).load(std::memory_order_acquire) < n;) {
        const long r = retry([&] { return syscall(SYS_io_uring_enter, int(ring), left, n, IORING_ENTER_GETEVENTS, nullptr, 0); });
        if (r < 0) return {};
        left -= u32(r);
    }
    std::vector<Result<>> out(n);
    for (const auto &a : std::span(q.at<const io_uring_cqe>(p.cq_off.cqes), n))
        if (a.res < 0) out[a.user_data] = Bad(Err{-a.res});
    return out;
}

}
