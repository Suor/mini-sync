// mini-sync: один поток, poll на события ФС, пира и управляющий сокет.
#include <cerrno>
#include <cstdio>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/inotify.h>
#include <sys/timerfd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
import std;
import sys;
import config;
import check;
import index;
import scan;
import net;

constexpr i64 SETTLE = 1000;
constexpr i64 SETTLE_MAX = 10'000;
// Очередь inotify читается не чаще: ядро склеивает повторы, пока её не читают. После затишья шаг растёт от нуля.
constexpr i64 EVENTS_EVERY = 250;
constexpr i64 RECONNECT = 15'000;
constexpr i64 TICK = 60'000;
constexpr i64 RESCAN = 3'600'000;
constexpr i64 CLEANUP = 86'400'000;
constexpr string_view CONFLICT = ".sync-conflict-";

static sockaddr_un control_address() {
    sockaddr_un a{};
    a.sun_family = AF_UNIX;
    const auto path = state_dir + "/sock";
    if (path.size() >= sizeof a.sun_path) die("{}: path is too long for a socket", state_dir);
    path.copy(a.sun_path, path.size());
    return a;
}
template <class T> static const sockaddr *plain(const T &a) { return reinterpret_cast<const sockaddr *>(&a); }

static void ask_daemon(string_view request) {
    const auto a = control_address();
    const Fd fd(socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0));
    if (connect(fd, plain(a), sizeof a) < 0) die("daemon does not respond: {}", reason(last_error()));
    (void)write_all(fd, std::format("{}\n", request));
    std::array<char, 64 << 10> buf;
    for (ssize_t n; (n = read(fd, buf.data(), buf.size())) > 0;) fwrite(buf.data(), 1, size_t(n), stdout);
}

// Прореживает архив: первый час — по версии на 30 с, сутки — на час, месяц — на день, старше — ничего.
static void clean_versions(const std::string &dir) {
    struct Version {
        u64 key;
        i64 at;
        std::string name;
        auto operator<=>(const Version &) const = default;
    };
    std::vector<Version> all;
    for (auto &[name, is_dir] : list_dir(dir)) {
        if (is_dir) {
            const auto path = std::format("{}/{}", dir, name);
            clean_versions(path);
            rmdir(path.c_str());
            continue;
        }
        const size_t tag = name.rfind('~');
        if (tag == name.npos || name.size() < tag + 16) continue;
        tm t{};
        t.tm_isdst = -1;
        const std::string stamp = name.substr(tag + 1, 15);
        if (const char *end = strptime(stamp.c_str(), "%Y%m%d-%H%M%S", &t); !end || *end) continue;
        const string_view whole = name;
        const u64 key = xxh64(whole.substr(tag + 16), xxh64(whole.substr(0, tag)));
        all.emplace_back(key, mktime(&t), std::move(name));
    }
    std::ranges::sort(all);
    const Version *kept = nullptr;
    for (const i64 now = now_ns() / SECOND; const Version &v : all) {
        const i64 age = now - v.at, step = age < 3600 ? 30 : age < 86'400 ? 3600 : 86'400;
        if (age > 30 * 86'400 || kept && kept->key == v.key && v.at - kept->at < step) unlink(std::format("{}/{}", dir, v.name).c_str());
        else kept = &v;
    }
}

class Daemon {
    char **const args;
    const std::string file;
    Config cfg;
    std::string config_error;
    Index ix{cfg.folders, cfg.name > cfg.peer};
    Scanner scan{ix};
    Link link{cfg, ix, scan};
    Fd control = listen_control(), listener;

public:
    Daemon(char **args, std::string file, Config with) : args(args), file(std::move(file)), cfg(std::move(with)) { ix.open_journal(state_dir + "/journal"); }

    [[noreturn]] void run() {
        const Fd config_events = watch_config(), waker = watch_wakes();
        u64 sum = 0;
        for (const Folder &f : cfg.folders) sum = f.rules.sum(xxh64(f.name, sum));
        ix.set_rules_hash(sum);
        scan.scan_all();
        i64 now = mono_ms(), tick = now + TICK, next_scan = now + RESCAN, cleanup = now, next_dial = now, next_events = now, pace = 0, next_bind = now;
        std::optional<i64> config_due = now;
        // Разные сроки, чтобы встречные вызовы не сталкивались раз за разом.
        const i64 first_redial = ix.me ? 1000 : 2000;
        i64 redial = first_redial;
        const auto settled = [&] { return std::min(scan.last_event + SETTLE, *scan.first_event + SETTLE_MAX); };
        for (;;) {
            now = mono_ms();
            // Адрес может появиться позже программы: сеть при включении поднимается не сразу.
            if (!listener && now >= next_bind) {
                next_bind = now + RECONNECT;
                start_listening();
            }
            if (now >= tick) {
                tick = now + TICK;
                for (Folder &f : cfg.folders) {
                    scan.rescan |= !f.stopped.empty();
                    f.stopped.clear();
                }
                link.pull.retry_failed();
                scan.rest();
                link.pull.rest();
                link.rest();
                ix.rest();
            }
            if (now >= next_scan || scan.rescan) {
                next_scan = now + RESCAN;
                scan.scan_all();
            }
            if (now >= cleanup) {
                cleanup = now + CLEANUP;
                clean_versions(versions_dir);
            }
            if (config_due && now >= *config_due) {
                config_due.reset();
                reload();
            }
            if (scan.has_quick()) scan.flush_quick();
            if (scan.first_event && now >= settled()) {
                scan.flush_dirty();
                link.pull.retry_failed();
            }
            if (link.fd() < 0 && now >= next_dial) {
                next_dial = now + RECONNECT;
                dial();
            }
            if (ix.greeted) {
                link.land();
                link.feed();
            }
            if (link.connected() && link.queued())
                if (const auto r = link.send_all(); !r) link.disconnect(r.error(), true);

            const bool calm = now >= next_events;
            i64 due = std::min({tick, next_scan, cleanup});
            if (scan.first_event) due = std::min(due, settled());
            if (link.fd() < 0) due = std::min(due, next_dial);
            if (!listener) due = std::min(due, next_bind);
            if (config_due) due = std::min(due, *config_due);
            if (const auto t = link.next_commit()) due = std::min(due, *t);
            if (!calm) due = std::min(due, next_events);
            // Буфер ушёл весь, а слать ещё есть что: сокет об этом не разбудит.
            if (scan.rescan || ix.greeted && !link.queued() && link.more_to_send()) due = now;
            pollfd fds[]{
                {calm ? scan.events() : -1, POLLIN, 0},
                {control, POLLIN, 0},
                {listener, POLLIN, 0},
                {link.fd(), short(!link.connected() ? POLLOUT : link.queued() ? POLLIN | POLLOUT : POLLIN), 0},
                {config_events, POLLIN, 0},
                {waker, POLLIN, 0},
            };
            poll(fds, std::size(fds), int(std::max(due - mono_ms(), i64(0))));
            const auto &[events, asked, calls, peer, config, wake] = fds;
            if (wake.revents) {
                u64 n;
                read(waker, &n, sizeof n);
                // Во сне часы соединения стоят: сам ноутбук ещё долго считал бы его живым.
                link.disconnect(Err::woke, true);
                next_dial = mono_ms(), redial = first_redial;
                continue;
            }

            if (events.revents) {
                scan.read_events();
                const i64 t = mono_ms();
                pace = t > next_events + EVENTS_EVERY ? 0 : std::min(pace * 2 + 1, EVENTS_EVERY);
                next_events = t + pace;
            }
            if (config.revents) {
                std::array<char, PATH> buf;
                while (read(config_events, buf.data(), buf.size()) > 0);
                config_due = mono_ms() + SETTLE;
            }
            if (asked.revents)
                if (const Fd fd(accept4(control, nullptr, nullptr, SOCK_CLOEXEC)); fd) answer(fd);
            if (peer.revents)
                if (const auto r = on_socket(peer.revents); !r) {
                    if (ix.greeted || link.incoming()) redial = first_redial;
                    next_dial = mono_ms() + redial;
                    redial = std::min(redial * 2, RECONNECT);
                    link.disconnect(r.error(), true);
                }
            if (calls.revents) accept_peer();
        }
    }

private:
    // ---- Управление ----

    static Fd listen_control() {
        const auto a = control_address();
        unlink(a.sun_path);
        Fd fd(socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0));
        if (bind(fd, plain(a), sizeof a) < 0 || listen(fd, 8) < 0) die("{}: {}", a.sun_path, reason(last_error()));
        return fd;
    }

    void answer(int fd) {
        const timeval wait{1, 0};
        for (int way : {SO_RCVTIMEO, SO_SNDTIMEO}) setsockopt(fd, SOL_SOCKET, way, &wait, sizeof wait);
        std::array<char, 1024> buf;
        size_t len = 0;
        // Ожидание сокета прерывает и ядро: сном ноутбука, закрытием io_uring.
        while (!string_view(buf.data(), len).contains('\n') && len < buf.size()) {
            const ssize_t n = retry([&] { return read(fd, &buf[len], buf.size() - len); });
            if (n <= 0) break;
            len += size_t(n);
        }
        string_view line(buf.data(), len);
        line = line.substr(0, line.find('\n'));
        std::string out;
        if (line.starts_with("list ")) {
            out = list(line.substr(5));
        } else if (line == "status") {
            out = status();
        } else if (line == "rescan") {
            scan.rescan = true;
            out = "ok\n";
        } else {
            out = "?\n";
        }
        (void)write_all(fd, out);
    }

    std::string list(string_view folder) const {
        std::string out;
        Path path;
        for (u32 id : ix.ids()) {
            if (!ix[id].live() || ix.folder(id).name != folder) continue;
            ix.path_of(id, path);
            out.append(path.z()).append(ix[id].kind == Kind::dir ? "/\n" : "\n");
        }
        return out;
    }

    std::string status() const {
        std::string out = std::format("peer={} watches={} pending={}\n", !ix.greeted ? "offline" : link.all_sent() ? "online" : "syncing", scan.watches(), scan.pending());
        if (!config_error.empty()) out += std::format("    previous config stays in force: {}\n", config_error);
        if (scan.watch_error) out += std::format("    inotify: {}\n", reason(*scan.watch_error));
        struct Row {
            u32 files = 0;
            std::vector<u32> copies;
        };
        std::vector<Row> rows(cfg.folders.size());
        const bool conflicts = ix.names_have(CONFLICT);
        // Соседи обычно из одного каталога.
        for (u32 up = NIL, f = 0; const u32 id : ix.ids()) {
            const Entry &e = ix[id];
            if (!e.live() || e.kind == Kind::dir) continue;
            if (e.parent != up) f = ix.root(up = e.parent);
            rows[f].files++;
            if (conflicts && ix.name(id).contains(CONFLICT)) rows[f].copies.push_back(id);
        }
        for (u32 f = 0; const auto &[folder, row, count] : std::views::zip(cfg.folders, rows, link.pull.counts())) {
            const bool ok = folder.stopped.empty();
            out += std::format("{:<32} {:<10} files={:<7} need={:<5} errors={}", show(folder.name), ok ? "ok" : "stopped", row.files, count.need, count.errors);
            if (!row.copies.empty()) out += std::format("  conflicts={} ⚠ RESOLVE", row.copies.size());
            out += '\n';
            if (!ok) out += std::format("    {}\n", folder.stopped);
            for (u32 id : row.copies) out += std::format("    {}\n", string_view(ix.path_of(id).z()));
            link.pull.each_error(f++, [&](u32 id, Err e) { out += std::format("    {}: {}\n", string_view(ix.path_of(id).z()), reason(e)); });
        }
        return out;
    }

    // ---- Настройка ----

    // Начинает заново с новой настройкой; негодная не меняет ничего.
    void reload() {
        const auto now = draft_config(file, cfg.name);
        if (now && now->hash != cfg.hash) {
            link.disconnect(Err::config, true);
            ix.save();
            execvp(*args, args);
            die("restart: {}", reason(last_error()));
        }
        const auto why = now ? "" : now.error();
        if (!why.empty() && why != config_error) std::println(stderr, "previous config stays in force: {}", why);
        config_error = why;
    }

    // Готов к чтению, когда машина проснулась или часы перевели.
    static Fd watch_wakes() {
        Fd fd(timerfd_create(CLOCK_REALTIME, TFD_NONBLOCK | TFD_CLOEXEC));
        const itimerspec never{{}, {1L << 33, 0}};
        timerfd_settime(fd, TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET, &never, nullptr);
        return fd;
    }

    // Следит за каталогом файла настройки; отдельно, потому что он может быть и синхронизируемым.
    Fd watch_config() const {
        Fd fd(inotify_init1(IN_NONBLOCK | IN_CLOEXEC));
        const auto path = real(file);
        const size_t slash = path.rfind('/');
        inotify_add_watch(fd, slash == path.npos ? "." : path.substr(0, slash + 1).c_str(), IN_CLOSE_WRITE | IN_MOVED_TO);
        return fd;
    }

    // ---- Соединение ----

    void start_listening() {
        Fd fd(socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0));
        const int on = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
        if (!bind(fd, plain(cfg.addr), sizeof cfg.addr) && !listen(fd, 8)) listener = std::move(fd);
    }

    void dial() {
        Fd fd(socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0));
        if (!fd) return;
        Link::tune(fd);
        if (!connect(fd, plain(cfg.peer_addr), sizeof cfg.peer_addr) || errno == EINPROGRESS) link.adopt(std::move(fd), false);
    }

    Result<> on_socket(int revents) {
        if (link.connected()) return revents & ~POLLOUT ? link.receive_all() : Result<>();
        int e = 0;
        socklen_t n = sizeof e;
        getsockopt(link.fd(), SOL_SOCKET, SO_ERROR, &e, &n);
        if (e) return Bad(Err{e});
        link.greet();
        return {};
    }

    void accept_peer() {
        for (;;) {
            sockaddr_in a{};
            socklen_t n = sizeof a;
            Fd fd(accept4(listener, reinterpret_cast<sockaddr *>(&a), &n, SOCK_NONBLOCK | SOCK_CLOEXEC));
            if (!fd) return;
            // Встречные вызовы: обе стороны должны оставить один и тот же, звонок старшего по имени.
            const bool crossed = ix.me && link.connected() && !ix.greeted && !link.incoming();
            if (a.sin_addr.s_addr != cfg.peer_addr.sin_addr.s_addr || crossed) continue;
            // Старое соединение могло остаться от уснувшего ноутбука.
            link.disconnect(Err::closed, true);
            Link::tune(fd);
            link.adopt(std::move(fd), true);
            link.greet();
        }
    }
};

static void make_all(const std::string &dir) {
    make_parents(dir);
    if (mkdir(dir.c_str(), 0755) < 0 && errno != EEXIST) die("{}: {}", dir, reason(last_error()));
}

static std::string host_name() {
    std::array<char, 256> host{};
    gethostname(host.data(), host.size() - 1);
    const string_view name = host.data();
    return std::string(name.substr(0, name.find('.')));
}

int main(int argc, char **argv) {
    std::string file = home + "/.config/mini-sync/config", name = host_name();
    std::span<char *> args(argv + 1, size_t(std::max(argc - 1, 0)));
    for (; args.size() > 1 && (args[0] == string_view("-c") || args[0] == string_view("-n")); args = args.subspan(2)) (args[0][1] == 'c' ? file : name) = args[1];
    const string_view cmd = args.empty() ? "" : args[0];
    if (args.size() == 1 && cmd == "check") {
        const auto old = current_config(name).value_or(Config{});
        const auto now = old ? draft_config(file, name) : old;
        if (!now) die("{}", now.error());
        check(*old, *now);
        return 0;
    }
    if (args.size() == 1 && (cmd == "status" || cmd == "rescan")) {
        ask_daemon(cmd);
        return 0;
    }
    if (args.size() == 2 && cmd == "list") {
        // Оболочка раскрывает `~/` сама.
        string_view folder = args[1];
        while (folder.ends_with('/')) folder.remove_suffix(1);
        ask_daemon(std::format("list {}", folder == home ? "" : below(home, folder).value_or(folder)));
        return 0;
    }
    if (args.size() != 1 || cmd != "run") {
        std::println(stderr, "mini-sync [-c FILE] [-n HOSTNAME] run | check | status | list FOLDER | rescan");
        return 2;
    }
    make_all(state_dir);
    make_all(versions_dir);
    const auto lock = open_at(AT_FDCWD, state_dir + "/lock", O_RDWR | O_CREAT, 0644);
    if (!lock || flock(*lock, LOCK_EX | LOCK_NB) < 0) die("already running");
    // О негодном файле скажет `status`: из-за опечатки синхронизация не встаёт.
    auto cfg = load_config(file, name);
    if (!cfg)
        if (auto last = current_config(name); last && *last) cfg = std::move(*last);
    if (!cfg) die("{}", cfg.error());
    // Клиент мог уйти, не дочитав ответ.
    signal(SIGPIPE, SIG_IGN);
    std::make_unique<Daemon>(argv, file, std::move(*cfg))->run();
}
