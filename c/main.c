// mini-sync: один поток, poll на события ФС, пира и управляющий сокет.
#include "ms.h"
#include <libgen.h>
#include <poll.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/inotify.h>
#include <sys/timerfd.h>
#include <sys/socket.h>
#include <sys/un.h>

#define SETTLE 1000
#define SETTLE_MAX 10000
// Очередь inotify читается не чаще: ядро склеивает повторы, пока её не читают. После затишья шаг растёт от нуля.
#define EVENTS_EVERY 250
#define RECONNECT 15000
#define TICK 60000
#define RESCAN 3600000
#define CLEANUP 86400000

static char **self;
static const char *file;
static Buf config_err;

static void put_status(Buf *out) {
    u32 watches = 0;
    for (u32 i = 0; i < nwds; i++) watches += wds[i] != NIL;
    print(out, "peer=%s watches=%u pending=%u\n", !greeted ? "offline" : all_sent() ? "online" : "syncing", watches, ndirty);
    if (config_err.len) print(out, "    previous config stays in force: %s\n", (char *)config_err.p);
    if (watch_err) print(out, "    inotify: %s\n", strerror(-watch_err));
    struct { u32 files, need, errors, conflicts; } rows[nfolders];
    memset(rows, 0, sizeof rows);
    Buf copies = { 0 };
    bool conflicts = names_have(".sync-conflict-");
    // Соседи обычно из одного каталога.
    for (u32 id = nfolders, up = NIL, f = 0; id < nents; id++) {
        if (ents[id].state != LIVE || ents[id].kind == K_DIR) continue;
        if (ents[id].parent != up) up = ents[id].parent, f = root_of(id);
        rows[f].files++;
        if (!conflicts || !strstr(name_of(id), ".sync-conflict-")) continue;
        rows[f].conflicts++;
        put32(&copies, id);
    }
    for (Need *d = needs; d < needs + nneeds; d++) {
        if (d->st == DONE) continue;
        rows[root_of(d->id)].need++;
        rows[root_of(d->id)].errors += d->st == FAILED;
    }
    char path[PATH];
    for (u32 f = 0; f < nfolders; f++) {
        print(out, "%-32s %-10s files=%-7u need=%-5u errors=%u", show(folders[f].name), folders[f].stopped ? "stopped" : "ok", rows[f].files, rows[f].need, rows[f].errors);
        if (rows[f].conflicts) print(out, "  conflicts=%u ⚠ RESOLVE", rows[f].conflicts);
        print(out, "\n");
        if (folders[f].stopped) print(out, "    %s\n", folders[f].err);
        for (u32 *id = (u32 *)copies.p; (u8 *)id < copies.p + copies.len; id++) {
            if (root_of(*id) != f) continue;
            path_of(*id, path);
            print(out, "    %s\n", path);
        }
        for (Need *d = needs; d < needs + nneeds; d++) {
            if (d->st != FAILED || root_of(d->id) != f) continue;
            path_of(d->id, path);
            print(out, "    %s: %s\n", path, reason(d->err));
        }
    }
    free_buf(&copies);
}

static void control(int fd) {
    struct timeval wait = { 1, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, sizeof wait);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, sizeof wait);
    char line[1024] = "";
    size_t len = 0;
    ssize_t n;
    // Ожидание сокета прерывает и ядро: сном ноутбука, закрытием io_uring.
    while (!strchr(line, '\n') && len < sizeof line - 1 && (n = TEMP_FAILURE_RETRY(read(fd, line + len, sizeof line - 1 - len))) > 0) line[len += n] = 0;
    line[strcspn(line, "\n")] = 0;
    char *arg = line, *cmd = strsep(&arg, " ");
    Buf out = { 0 };
    if (!strcmp(cmd, "status")) {
        put_status(&out);
    } else if (!strcmp(cmd, "rescan")) {
        rescan = true;
        print(&out, "ok\n");
    } else if (!strcmp(cmd, "list") && arg) {
        char path[PATH];
        for (u32 id = nfolders; id < nents; id++) {
            if (ents[id].state != LIVE || strcmp(folders[root_of(id)].name, arg)) continue;
            put(&out, path, path_of(id, path));
            print(&out, ents[id].kind == K_DIR ? "/\n" : "\n");
        }
    } else {
        print(&out, "?\n");
    }
    write_all(fd, out.p, out.len);
    free_buf(&out);
    close(fd);
}

typedef struct { u64 key; i64 at; char *name; } Version;
static int by_age(const void *a, const void *b) {
    const Version *x = a, *y = b;
    return x->key != y->key ? (x->key > y->key ? 1 : -1) : (x->at > y->at) - (x->at < y->at);
}

// Прореживает архив: первый час — по версии на 30 с, сутки — на час, месяц — на день, старше — ничего.
static void clean_versions(const char *dir) {
    struct dirent **list;
    int n = scandir(dir, &list, 0, 0), nv = 0;
    if (n < 0) return;
    Version *vs = malloc((n + 1) * sizeof *vs);
    if (!vs) die("out of memory");
    char path[2 * PATH];
    for (int i = 0; i < n; i++) {
        char *name = list[i]->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
        if (list[i]->d_type == DT_DIR) {
            if (snprintf(path, sizeof path, "%s/%s", dir, name) >= (int)sizeof path) continue;
            clean_versions(path);
            rmdir(path);
            continue;
        }
        char *tag = strrchr(name, '~');
        struct tm tm = { .tm_isdst = -1 };
        if (!tag || strlen(tag) < 16) continue;
        char stamp[16] = "", *end;
        memcpy(stamp, tag + 1, 15);
        end = strptime(stamp, "%Y%m%d-%H%M%S", &tm);
        if (!end || *end) continue;
        vs[nv++] = (Version){ xxh64(tag + 16, strlen(tag + 16), xxh64(name, tag - name, 0)), mktime(&tm), name };
    }
    qsort(vs, nv, sizeof *vs, by_age);
    Version *kept = 0;
    for (Version *v = vs; v < vs + nv; v++) {
        i64 age = now_ns() / SECOND - v->at, step = age < 3600 ? 30 : age < 86400 ? 3600 : 86400;
        if (age > 30 * 86400 || kept && kept->key == v->key && v->at - kept->at < step) {
            if (snprintf(path, sizeof path, "%s/%s", dir, v->name) < (int)sizeof path) unlink(path);
        } else {
            kept = v;
        }
    }
    free(vs);
    for (int i = 0; i < n; i++) free(list[i]);
    free(list);
}

// Начинает заново с новой настройкой; негодная не меняет ничего.
static void reload(void) {
    Config new;
    Buf err = { 0 };
    if (draft_config(file, cfg.name, &new, &err) && new.hash != cfg.hash) {
        disconnect(E_CONFIG, true);
        save();
        execvp(*self, self);
        die("restart: %m");
    }
    if (err.len && (err.len != config_err.len || memcmp(err.p, config_err.p, err.len)))
        fprintf(stderr, "previous config stays in force: %s\n", (char *)err.p);
    free_buf(&config_err);
    config_err = err;
}

static struct sockaddr_un unix_addr(void) {
    struct sockaddr_un a = { .sun_family = AF_UNIX };
    if (snprintf(a.sun_path, sizeof a.sun_path, "%s/sock", state_dir) >= (int)sizeof a.sun_path) die("%s: path is too long for a socket", state_dir);
    return a;
}

static void ask_daemon(const char *cmd, const char *arg) {
    struct sockaddr_un a = unix_addr();
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (connect(fd, (void *)&a, sizeof a) < 0) die("daemon does not respond: %m");
    Buf line = { 0 };
    print(&line, "%s%s%s\n", cmd, arg ? " " : "", arg ?: "");
    write_all(fd, line.p, line.len);
    char buf[64 << 10];
    for (ssize_t n; (n = read(fd, buf, sizeof buf)) > 0;) fwrite(buf, 1, n, stdout);
}

static void dial(void) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return;
    tune(fd);
    if (connect(fd, (void *)&cfg.peer_addr, sizeof cfg.peer_addr) < 0 && errno != EINPROGRESS) close(fd);
    else peer.fd = fd;
}

static i64 on_socket(int revents) {
    if (peer.connected) return revents & ~POLLOUT ? receive_all() : 0;
    int e = 0;
    socklen_t n = sizeof e;
    getsockopt(peer.fd, SOL_SOCKET, SO_ERROR, &e, &n);
    if (!e) greet();
    return -e;
}

static void accept_peer(int listener) {
    struct sockaddr_in a;
    for (int fd; (fd = accept4(listener, (void *)&a, &(socklen_t){ sizeof a }, SOCK_NONBLOCK | SOCK_CLOEXEC)) >= 0;) {
        // Встречные вызовы: обе стороны должны оставить один и тот же, звонок старшего по имени.
        bool crossed = me && peer.connected && !greeted && !peer.incoming;
        if (a.sin_addr.s_addr != cfg.peer_addr.sin_addr.s_addr || crossed) {
            close(fd);
            continue;
        }
        // Старое соединение могло остаться от уснувшего ноутбука.
        disconnect(E_CLOSED, true);
        tune(fd);
        peer.fd = fd;
        peer.incoming = true;
        greet();
    }
}

static int start_listening(void) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &(int){ 1 }, sizeof(int));
    if (!bind(fd, (void *)&cfg.addr, sizeof cfg.addr) && !listen(fd, 8)) return fd;
    close(fd);
    return -1;
}

// Следит за каталогом файла настройки; отдельно, потому что он может быть и синхронизируемым.
static int watch_config(void) {
    char *path = realpath(file, 0) ?: strdup(file);
    int fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    inotify_add_watch(fd, dirname(path), IN_CLOSE_WRITE | IN_MOVED_TO);
    free(path);
    return fd;
}

// Готов к чтению, когда машина проснулась или часы перевели.
static int watch_wakes(void) {
    int fd = timerfd_create(CLOCK_REALTIME, TFD_NONBLOCK | TFD_CLOEXEC);
    timerfd_settime(fd, TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET, &(struct itimerspec){ .it_value.tv_sec = 1L << 33 }, 0);
    return fd;
}

static _Noreturn void run(int ctl) {
    int listener = -1, config_ino = watch_config(), waker = watch_wakes();
    u64 sum = 0;
    for (Folder *f = folders; f < folders + nfolders; f++) sum = sum_rules(&f->rules, xxh64(f->name, strlen(f->name), sum));
    set_rules_hash(sum);
    scan_all();
    i64 now = mono_ms(), tick = now + TICK, next_scan = now + RESCAN, cleanup = now, next_dial = now, next_events = now, pace = 0;
    i64 next_bind = now, config_due = now;
    // Разные сроки, чтобы встречные вызовы не сталкивались раз за разом.
    i64 first_redial = me ? 1000 : 2000, redial = first_redial;
    for (;;) {
        now = mono_ms();
        // Адрес может появиться позже программы: сеть при включении поднимается не сразу.
        if (listener < 0 && now >= next_bind) {
            next_bind = now + RECONNECT;
            listener = start_listening();
        }
        if (now >= tick) {
            tick = now + TICK;
            for (Folder *f = folders; f < folders + nfolders; f++) {
                rescan |= f->stopped;
                f->stopped = false;
            }
            retry_failed();
            rest_scan();
            rest_pull();
            rest_net();
            if (!jbuf.len) give_back(jbuf.p);
        }
        if (now >= next_scan || rescan) {
            next_scan = now + RESCAN;
            scan_all();
        }
        if (now >= cleanup) {
            cleanup = now + CLEANUP;
            clean_versions(versions_dir);
        }
        if (config_due >= 0 && now >= config_due) {
            config_due = -1;
            reload();
        }
        if (nquick) flush_quick();
        if (first_event >= 0 && now >= min(last_event + SETTLE, first_event + SETTLE_MAX)) {
            flush_dirty();
            retry_failed();
        }
        if (peer.fd < 0 && now >= next_dial) {
            next_dial = now + RECONNECT;
            dial();
        }
        if (greeted) {
            pull();
            feed();
        }
        if (peer.connected && queued()) {
            i64 e = send_all();
            if (e < 0) disconnect(e, true);
        }

        i64 due = min(min(tick, next_scan), cleanup);
        if (first_event >= 0) due = min(due, min(last_event + SETTLE, first_event + SETTLE_MAX));
        if (peer.fd < 0) due = min(due, next_dial);
        if (listener < 0) due = min(due, next_bind);
        if (config_due >= 0) due = min(due, config_due);
        if (next_commit() >= 0) due = min(due, next_commit());
        bool calm = now >= next_events;
        if (!calm) due = min(due, next_events);
        // Буфер ушёл весь, а слать ещё есть что: сокет об этом не разбудит.
        if (rescan || greeted && !queued() && more_to_send()) due = now;
        struct pollfd fds[] = {
            { calm ? ino : -1, POLLIN, 0 },
            { ctl, POLLIN, 0 },
            { listener, POLLIN, 0 },
            { peer.fd, !peer.connected ? POLLOUT : queued() ? POLLIN | POLLOUT : POLLIN, 0 },
            { config_ino, POLLIN, 0 },
            { waker, POLLIN, 0 },
        };
        poll(fds, sizeof fds / sizeof *fds, max(due - mono_ms(), 0));

        if (fds[5].revents) {
            u64 n;
            read(waker, &n, sizeof n);
            // Во сне часы соединения стоят: сам ноутбук ещё долго считал бы его живым.
            disconnect(E_WOKE, true);
            next_dial = mono_ms(), redial = first_redial;
            continue;
        }
        if (fds[0].revents) {
            read_events();
            i64 t = mono_ms();
            pace = t > next_events + EVENTS_EVERY ? 0 : min(pace * 2 + 1, EVENTS_EVERY);
            next_events = t + pace;
        }
        if (fds[4].revents) {
            char buf[PATH];
            while (read(config_ino, buf, sizeof buf) > 0);
            config_due = mono_ms() + SETTLE;
        }
        if (fds[1].revents) {
            int fd = accept4(ctl, 0, 0, SOCK_CLOEXEC);
            if (fd >= 0) control(fd);
        }
        if (fds[3].revents) {
            i64 e = on_socket(fds[3].revents);
            if (e < 0) {
                if (greeted || peer.incoming) redial = first_redial;
                next_dial = mono_ms() + redial;
                redial = min(redial * 2, RECONNECT);
                disconnect(e, true);
            }
        }
        if (fds[2].revents) accept_peer(listener);
    }
}

static void make_all(const char *dir) {
    make_parents(dir);
    if (mkdir(dir, 0755) < 0 && errno != EEXIST) die("%s: %m", dir);
}

int main(int argc, char **argv) {
    self = argv;
    init_dirs();
    char default_file[2 * PATH], host[256] = "";
    snprintf(default_file, sizeof default_file, "%s/.config/mini-sync/config", home);
    file = default_file;
    gethostname(host, sizeof host - 1);
    host[strcspn(host, ".")] = 0;
    const char *name = host;
    for (argv++; argc > 2 && (!strcmp(*argv, "-c") || !strcmp(*argv, "-n")); argv += 2, argc -= 2) *(argv[0][1] == 'c' ? &file : &name) = argv[1];
    const char *cmd = argc > 1 ? *argv : "";
    Buf err = { 0 };
    if (argc == 2 && !strcmp(cmd, "check")) {
        Config old = { 0 }, new;
        if (!current_config(name, &old, &err) && err.len || !draft_config(file, name, &new, &err)) die("%s", (char *)err.p);
        check(&old, &new);
        return 0;
    }
    if (argc == 2 && (!strcmp(cmd, "status") || !strcmp(cmd, "rescan"))) {
        ask_daemon(cmd, 0);
        return 0;
    }
    if (argc == 3 && !strcmp(cmd, "list")) {
        // Оболочка раскрывает `~/` сама.
        char *folder = argv[1];
        for (size_t n = strlen(folder); n && folder[n - 1] == '/';) folder[--n] = 0;
        ask_daemon(cmd, strcmp(folder, home) ? below(home, folder) ?: folder : "");
        return 0;
    }
    if (argc != 2 || strcmp(cmd, "run")) {
        fprintf(stderr, "mini-sync [-c FILE] [-n HOSTNAME] run | check | status | list FOLDER | rescan\n");
        return 2;
    }
    make_all(state_dir);
    make_all(versions_dir);
    char lock[2 * PATH], journal[2 * PATH];
    snprintf(lock, sizeof lock, "%s/lock", state_dir);
    snprintf(journal, sizeof journal, "%s/journal", state_dir);
    if (flock(open(lock, O_RDWR | O_CREAT | O_CLOEXEC, 0644), LOCK_EX | LOCK_NB) < 0) die("already running");
    // О негодном файле скажет `status`: из-за опечатки синхронизация не встаёт.
    if (!load_config(file, name, &cfg, &err) && !current_config(name, &cfg, &(Buf){ 0 })) die("%s", (char *)err.p);
    folders = cfg.folders;
    nfolders = cfg.nfolders;
    // Клиент мог уйти, не дочитав ответ.
    signal(SIGPIPE, SIG_IGN);
    struct sockaddr_un a = unix_addr();
    unlink(a.sun_path);
    int ctl = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (bind(ctl, (void *)&a, sizeof a) < 0 || listen(ctl, 8) < 0) die("%s: %m", a.sun_path);
    me = strcmp(cfg.name, cfg.peer) > 0;
    ino = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    init_scan();
    init_pull();
    init_net();
    for (u32 f = 0; f < nfolders; f++) add_root();
    open_journal(journal);
    run(ctl);
}
