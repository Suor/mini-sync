// mini-sync: один поток, poll на события ФС, пира и управляющий сокет.
#include "ms.h"
#include <arpa/inet.h>
#include <poll.h>
#include <sys/file.h>
#include <sys/inotify.h>
#include <sys/socket.h>
#include <sys/un.h>

#define SETTLE 1000
#define SETTLE_MAX 10000
// Очередь inotify читается не чаще: ядро склеивает повторы, пока её не читают. После затишья шаг растёт от малого.
#define EVENTS_EVERY 250
#define EVENTS_FIRST 10
#define RECONNECT 15000
#define TICK 60000
#define RESCAN 3600000
#define CLEANUP 86400000

static void put_status(Buf *out) {
    u32 watches = 0;
    for (u32 i = 0; i < nwds; i++) watches += wds[i] != NIL;
    print(out, "peer=%s watches=%u pending=%u\n", !greeted ? "offline" : all_sent() ? "online" : "syncing", watches, ndirty);
    if (watch_err) print(out, "    inotify: %s\n", strerror(-watch_err));
    struct { u32 files, need, errors, conflicts; } rows[nfolders];
    memset(rows, 0, sizeof rows);
    Buf copies = { 0 };
    for (u32 id = nfolders; id < nents; id++) {
        if (ents[id].state != LIVE || ents[id].kind == K_DIR) continue;
        u32 f = root_of(id);
        rows[f].files++;
        if (!strstr(name_of(id), ".sync-conflict-")) continue;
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
        print(out, "%-18s %-10s files=%-7u need=%-5u errors=%u", folders[f].name, folders[f].stopped ? "stopped" : "ok", rows[f].files, rows[f].need, rows[f].errors);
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
    while (!strchr(line, '\n') && len < sizeof line - 1 && (n = read(fd, line + len, sizeof line - 1 - len)) > 0) line[len += n] = 0;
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

// Относительный путь — от $HOME.
static char *full_path(const char *s) {
    char out[2 * PATH];
    if (!strncmp(s, "~/", 2)) s += 2;
    snprintf(out, sizeof out, "%s%s%s", *s == '/' ? "" : getenv("HOME"), *s == '/' ? "" : "/", s);
    return strdup(out);
}

// Следующая строка «ключ значение»; пустые и комментарии пропускает.
static bool next_setting(char **text, char **key, char **val) {
    for (char *line; (line = strsep(text, "\n"));) {
        line += strspn(line, " \t\r");
        size_t len = strlen(line);
        while (len && strchr(" \t\r", line[len - 1])) line[--len] = 0;
        if (!len || *line == '#') continue;
        *key = line;
        *val = line + strcspn(line, " \t");
        if (**val) *(*val)++ = 0;
        *val += strspn(*val, " \t");
        return true;
    }
    return false;
}

static char *read_text(const char *path) {
    Buf b = { 0 };
    if (!read_file(path, &b)) die("%s: cannot read", path);
    put8(&b, 0);
    return (char *)b.p;
}

static bool parse_addr(char *val, u32 *ip, u16 *port) {
    char *host = strsep(&val, ":"), *end;
    long n = val && *val ? strtol(val, &end, 10) : 0;
    *port = n;
    return n > 0 && n < 65536 && !*end && inet_pton(AF_INET, host, ip) == 1;
}

static void load_config(const char *file) {
    bool connect = false;
    folders = calloc(1 << 16, sizeof *folders);
    for (char *text = read_text(file), *key, *val; next_setting(&text, &key, &val);) {
        bool ok = true;
        if (!strcmp(key, "name")) cfg.name = val;
        else if (!strcmp(key, "peer")) cfg.peer = val;
        else if (!strcmp(key, "listen")) ok = !connect && (cfg.listen = parse_addr(val, &cfg.ip, &cfg.port));
        else if (!strcmp(key, "connect")) ok = !cfg.listen && (connect = parse_addr(val, &cfg.ip, &cfg.port));
        else if (!strcmp(key, "from")) ok = inet_pton(AF_INET, val, &cfg.from) == 1;
        else if (!strcmp(key, "state")) cfg.state = full_path(val);
        else if (!strcmp(key, "versions")) cfg.versions = full_path(val);
        else if (!strcmp(key, "folders")) {
            for (char *list = read_text(full_path(val)), *name, *rel; next_setting(&list, &name, &rel);) {
                if (nfolders == 1 << 16) die("too many folders");
                char *path = full_path(rel), *real = realpath(path, 0);
                folders[nfolders++] = (Folder){ .name = name, .root = real ? real : path };
            }
        } else ok = false;
        if (!ok) die("%s: %s %s", file, key, val);
    }
    if (!cfg.name || !cfg.peer || !*cfg.name || !*cfg.peer || !strcmp(cfg.name, cfg.peer) || !nfolders) die("%s: needs different name and peer, and folders", file);
    if (cfg.listen == connect || cfg.listen != (cfg.from != 0)) die("%s: needs either listen with from, or connect", file);
    if (!cfg.state || !cfg.versions) die("%s: needs state and versions", file);
}

static struct sockaddr_un unix_addr(void) {
    struct sockaddr_un a = { .sun_family = AF_UNIX };
    if (snprintf(a.sun_path, sizeof a.sun_path, "%s/sock", cfg.state) >= (int)sizeof a.sun_path) die("%s: path is too long for a socket", cfg.state);
    return a;
}

static void ask_daemon(char **args) {
    struct sockaddr_un a = unix_addr();
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (connect(fd, (void *)&a, sizeof a) < 0) die("daemon does not respond: %m");
    Buf line = { 0 };
    for (; *args; args++) print(&line, "%s%s", *args, args[1] ? " " : "\n");
    write_all(fd, line.p, line.len);
    char buf[64 << 10];
    for (ssize_t n; (n = read(fd, buf, sizeof buf)) > 0;) fwrite(buf, 1, n, stdout);
}

static struct sockaddr_in peer_addr(void) {
    return (struct sockaddr_in){ .sin_family = AF_INET, .sin_port = htons(cfg.port), .sin_addr.s_addr = cfg.ip };
}

static void dial(void) {
    struct sockaddr_in a = peer_addr();
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return;
    tune(fd);
    if (connect(fd, (void *)&a, sizeof a) < 0 && errno != EINPROGRESS) close(fd);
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
        if (a.sin_addr.s_addr != cfg.from) {
            close(fd);
            continue;
        }
        // Старое соединение могло остаться от уснувшего ноутбука.
        disconnect(E_CLOSED, true);
        tune(fd);
        peer.fd = fd;
        greet();
    }
}

static _Noreturn void run(int ctl) {
    int listener = -1;
    if (cfg.listen) {
        struct sockaddr_in a = peer_addr();
        listener = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &(int){ 1 }, sizeof(int));
        if (bind(listener, (void *)&a, sizeof a) < 0 || listen(listener, 8) < 0) die("listen: %m");
    }
    reload_rules();
    scan_all();
    i64 now = mono_ms(), tick = now + TICK, next_scan = now + RESCAN, cleanup = now, next_dial = now, next_events = now, pace = EVENTS_FIRST;
    for (;;) {
        now = mono_ms();
        if (now >= tick) {
            tick = now + TICK;
            if (reload_rules()) disconnect(E_CLOSED, false);
            retry_failed();
        }
        if (now >= next_scan || rescan) {
            next_scan = now + RESCAN;
            scan_all();
        }
        if (now >= cleanup) {
            cleanup = now + CLEANUP;
            clean_versions(cfg.versions);
        }
        if (nquick) flush_quick();
        if (first_event >= 0 && now >= min(last_event + SETTLE, first_event + SETTLE_MAX)) {
            flush_dirty();
            retry_failed();
        }
        if (peer.fd < 0 && !cfg.listen && now >= next_dial) {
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
        if (peer.fd < 0 && !cfg.listen) due = min(due, next_dial);
        bool calm = now >= next_events;
        if (!calm) due = min(due, next_events);
        // Буфер ушёл весь, а слать ещё есть что: сокет об этом не разбудит.
        if (rescan || greeted && !queued() && more_to_send()) due = now;
        struct pollfd fds[] = {
            { calm ? ino : -1, POLLIN, 0 },
            { ctl, POLLIN, 0 },
            { listener, POLLIN, 0 },
            { peer.fd, !peer.connected ? POLLOUT : queued() ? POLLIN | POLLOUT : POLLIN, 0 },
        };
        poll(fds, 4, max(due - mono_ms(), 0));

        if (fds[0].revents) {
            read_events();
            i64 t = mono_ms();
            pace = t > next_events + EVENTS_EVERY ? EVENTS_FIRST : min(pace * 2, EVENTS_EVERY);
            next_events = t + pace;
        }
        if (fds[1].revents) {
            int fd = accept4(ctl, 0, 0, SOCK_CLOEXEC);
            if (fd >= 0) control(fd);
        }
        if (fds[3].revents) {
            i64 e = on_socket(fds[3].revents);
            if (e < 0) {
                next_dial = mono_ms() + (greeted ? 1000 : RECONNECT);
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
    char *file = 0;
    argv++;
    if (argc > 2 && !strcmp(*argv, "-c")) {
        file = argv[1];
        argv += 2;
    }
    if (!*argv) {
        fprintf(stderr, "mini-sync [-c FILE] run | status | list FOLDER | rescan\n");
        return 2;
    }
    load_config(file ? file : full_path(".config/mini-sync.conf"));
    if (strcmp(*argv, "run")) {
        ask_daemon(argv);
        return 0;
    }
    make_all(cfg.state);
    make_all(cfg.versions);
    char lock[2 * PATH], journal[2 * PATH];
    snprintf(lock, sizeof lock, "%s/lock", cfg.state);
    snprintf(journal, sizeof journal, "%s/journal", cfg.state);
    if (flock(open(lock, O_RDWR | O_CREAT | O_CLOEXEC, 0644), LOCK_EX | LOCK_NB) < 0) die("already running");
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
