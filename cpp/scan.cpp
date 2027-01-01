// Локальные изменения: события inotify и сверка каталогов с индексом.
module;
#include <cerrno>
#include <dirent.h>
#include <fcntl.h>
#include <sys/inotify.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>
export module scan;
import std;
import sys;
import rules;
import config;
import index;

export constexpr string_view TEMP = ".mini-sync.";

export bool is_temp(string_view name) {
    return name.starts_with(TEMP) || name.ends_with(".tmp") && (name.starts_with(".syncthing.") || name.starts_with("~syncthing~"));
}

export class Scanner {
    Index &ix;
    Fd ino{inotify_init1(IN_NONBLOCK | IN_CLOEXEC)};
    Arena<u32> wds;          // чьё наблюдение
    Arena<u32> dirty, spare; // пока разбирается один список, новое копится в другом
    Arena<u32> quick;        // файлы, дописанные до конца: уходят без паузы
    bool starting = true;

    struct Sub {
        u32 id;
        Gate gate;
    };
    Arena<Sub> subs; // общие для всей рекурсии: у каждого уровня свой хвост
    Path path;
    alignas(8) std::array<char, 64 << 10> buf;

    // Каталог, в котором лежали последние файлы.
    u32 dir_id = NIL;
    Fd dir_fd;

public:
    std::optional<Err> watch_error;
    std::optional<i64> first_event;
    i64 last_event = 0;
    bool rescan = false;

    explicit Scanner(Index &ix) : ix(ix) {}

    int events() const { return ino; }
    u32 pending() const { return u32(dirty.size()); }
    bool has_quick() const { return !quick.empty(); }
    auto watches() const { return std::ranges::count_if(wds, [](u32 id) { return id != NIL; }); }

    void mark_dirty(u32 id) {
        last_event = mono_ms();
        if (!first_event) first_event = last_event;
        if (!std::exchange(ix[id].dirty, true)) dirty.push(id);
    }

    // Там важен порядок: ссылка не должна обогнать объекты, на которые указывает.
    bool in_git(u32 id) const {
        while (!ix.is_root(id)) {
            id = ix[id].parent;
            if (ix.name(id).ends_with(".git")) return true;
        }
        return false;
    }

    void read_events() {
        ssize_t n;
        while ((n = read(ino, buf.data(), buf.size())) > 0)
            for (ssize_t at = 0; at < n;) {
                const auto *ev = reinterpret_cast<const inotify_event *>(&buf[size_t(at)]);
                on_event(*ev, ev->len ? ev->name : "");
                at += ssize_t(sizeof *ev + ev->len);
            }
    }

    void scan_all() {
        for (u32 f = 0; f < ix.folders.size(); f++) {
            if (!usable(f)) continue;
            path.len = 0;
            const auto r = open_id(f).and_then([&](const Fd &dir) { return scan_dir(f, dir, 0, Gate::open, true); });
            if (!r) ix.folders[f].stopped = reason(r.error());
        }
        rescan = starting = false;
        ix.save();
    }

    void flush_quick() {
        const auto ok = usable_folders();
        // scan_one сюда ничего не добавляет.
        for (u32 id : quick)
            if (ok[ix.root(id)] && !scan_one(id)) mark_dirty(ix[id].parent);
        quick.clear();
        drop_dir();
        ix.save();
    }

    void flush_dirty() {
        first_event.reset();
        const auto ok = usable_folders();
        std::swap(dirty, spare);
        for (u32 id : spare) {
            Entry &e = ix[id];
            const u32 root = ix.root(id);
            e.dirty = e.hot = false;
            if (!ok[root]) continue;
            if (e.kind != Kind::dir) {
                if (!scan_one(id)) mark_dirty(e.parent);
                continue;
            }
            ix.path_of(id, path);
            const auto r = open_id(id).and_then([&](const Fd &dir) {
                return scan_dir(id, dir, path.len, ix.folders[root].rules.gate(path.z(), true), false);
            });
            if (!r && !ix.is_root(id) && e.live()) mark_dirty(e.parent);
        }
        spare.clear();
        drop_dir();
        ix.save();
    }

    void rest() {
        for (auto *list : {&dirty, &spare, &quick}) list->rest();
        subs.rest();
    }

    void drop_dir() {
        dir_id = NIL;
        dir_fd.reset();
    }

    // Каталог, в котором лежит id; подряд идущие соседи открывают его один раз. Живёт до следующего вызова.
    Result<int> parent_dir(u32 id, bool create) {
        const u32 p = ix[id].parent;
        if (dir_id == p) return int(dir_fd);
        auto fd = open_id(p);
        if (is(fd, ENOENT) && create && !ix.is_root(p)) {
            const auto above = parent_dir(p, true);
            if (!above) return above;
            if (mkdirat(*above, ix.name(p).c(), 0755) < 0 && errno != EEXIST) return Bad(last_error());
            fd = open_id(p);
        }
        if (!fd) return Bad(fd.error());
        dir_id = p;
        dir_fd = std::move(*fd);
        return int(dir_fd);
    }

private:
    Result<Fd> open_id(u32 id) const { return open_under(ix.folder(id).root, ix.path_of(id)); }

    // ---- Наблюдения ----

    void watch(u32 id, int dir) {
        // Через открытый каталог, а не по пути: наблюдение встаёт ровно на тот inode, который читаем.
        char self[32];
        *std::format_to_n(self, sizeof self - 1, "/proc/self/fd/{}", dir).out = 0;
        const int wd = inotify_add_watch(ino, self, IN_MODIFY | IN_CLOSE_WRITE | IN_ATTRIB | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO
                                                        | IN_MOVE_SELF | IN_EXCL_UNLINK | IN_ONLYDIR);
        if (wd < 0) {
            watch_error = last_error();
            return;
        }
        while (wds.size() <= size_t(wd)) wds.push(NIL);
        const u32 old = std::exchange(wds[size_t(wd)], id);
        if (old != NIL && old != id) ix[old].wd = -1;
        ix[id].wd = wd;
    }

    // Снимает наблюдение со всего поддерева: уехавший каталог сохраняет старые wd.
    void unwatch(u32 id) {
        const int wd = std::exchange(ix[id].wd, -1);
        if (wd >= 0 && wds[size_t(wd)] == id) {
            wds[size_t(wd)] = NIL;
            inotify_rm_watch(ino, wd);
        }
        for (u32 c : ix.children(id))
            if (ix[c].kind == Kind::dir) unwatch(c);
    }

    void on_event(const inotify_event &ev, string_view name) {
        if (ev.mask & IN_Q_OVERFLOW) {
            rescan = true;
            return;
        }
        const u32 id = size_t(ev.wd) < wds.size() ? wds[size_t(ev.wd)] : NIL;
        if (id == NIL) return;
        if (ev.mask & IN_IGNORED) {
            wds[size_t(ev.wd)] = NIL;
            ix[id].wd = -1;
            mark_dirty(ix[id].parent);
            return;
        }
        if (ev.mask & IN_MOVE_SELF && ix.is_root(id)) {
            unwatch(id);
            mark_dirty(id);
            return;
        }
        if (name.empty() || is_temp(name)) return;
        const u32 known = ix.find(id, name);
        const bool is_dir = ev.mask & IN_ISDIR, closed = !is_dir && ev.mask & IN_CLOSE_WRITE;
        if (known != NIL) {
            if (is_dir && ev.mask & IN_MOVED_FROM) unwatch(known);
            if (!is_dir && ix[known].live()) {
                mark_dirty(known);
                if (ev.mask & IN_MODIFY) ix[known].mode |= TOUCHED;
                if (closed || ev.mask & IN_MOVED_TO) hurry(known);
                return;
            }
        } else if (ev.mask & (IN_DELETE | IN_MOVED_FROM)) {
            return;
        }
        ix.path_of(id, path);
        if (!enter(path.len, name) || ix.folder(id).rules.gate(path.z(), is_dir) == Gate::shut) return;
        mark_dirty(id);
        // Новое имя ждёт удаления старого: вместе с ним получатель возьмёт содержимое у себя.
        if (closed) hurry(ix.intern(id, name));
    }

    void hurry(u32 id) {
        if (in_git(id)) return;
        mark_dirty(id);
        if (!std::exchange(ix[id].hot, true)) quick.push(id);
    }

    // ---- Сверка с индексом ----

    void bury_children(u32 id) {
        for (u32 c : ix.children(id)) bury(c);
    }
    void bury(u32 id) {
        Entry &e = ix[id];
        if (e.live()) {
            e.state = State::dead;
            e.size = 0;
            e.mtime = now_ns();
            ix.bump(id);
        }
        if (e.wd >= 0) unwatch(id);
        bury_children(id);
    }

    void hide(u32 id) {
        if (ix[id].live()) {
            ix[id].state = State::hidden;
            ix.log(id);
        }
        unwatch(id);
        for (u32 c : ix.children(id)) hide(c);
    }

    void revive(u32 id) {
        for (; ix[id].state == State::dead; id = ix[id].parent) {
            ix.set(id, State::live, {Kind::dir, ix[id].mode});
            ix.bump(id);
        }
    }

    void observe(u32 id, Meta m, int dir, Zstr name) {
        Entry &e = ix[id];
        if (m.kind == Kind::dir && e.kind == Kind::dir && e.state == State::dead) {
            // Удалённый пиром каталог остаётся на диске из-за игнорируемого внутри; оживит его только новое содержимое.
            e.mode = m.mode;
            return;
        }
        char to[PATH];
        const string_view target = m.kind == Kind::link ? read_link(dir, name, to) : "";
        if (e.live()) {
            Meta was = ix.meta(id);
            const bool fresh = !was.ino && m.ino;
            if (fresh) was.ino = m.ino;
            // Время ядро меняет раньше данных: прочитанное между ними — ещё старое.
            if (!(e.mode & TOUCHED) && was == m && ix.target(id) == target) {
                if (fresh) {
                    e.ino = m.ino;
                    ix.log(id);
                }
                return;
            }
            // Время вернули назад: под ним у пира ещё прежнее содержимое.
            const bool back = m.mtime < was.mtime, same = was.size == m.size && was.mtime == m.mtime;
            if (m.kind == Kind::file && (back || same && (was.ino != m.ino || e.mode & (SWAPPED | TOUCHED)))) m.mode |= SWAPPED;
            if (e.kind == Kind::dir && m.kind != Kind::dir) {
                bury_children(id);
                unwatch(id);
            }
        }
        ix.set(id, State::live, m, target);
        ix.bump(id);
    }

    // Дописывает имя к каталогу — первым base байтам path; false — путь слишком длинный.
    bool enter(size_t base, string_view name) {
        if (base + name.size() + 2 > PATH) return false;
        if (base) path.at[base++] = '/';
        std::memcpy(path.at + base, name.data(), name.size());
        path.len = base + name.size();
        path.at[path.len] = 0;
        return true;
    }

    // Разбирает одно имя каталога; его путь — в path, подкаталоги складывает в subs.
    void scan_name(const Rules &rules, u32 id, int dir, Zstr name, bool is_dir, Gate up) {
        const Gate g = rules.step(up, path.z(), is_dir);
        if (g == Gate::shut) {
            if (const u32 known = ix.find(id, name); known != NIL) hide(known);
            return;
        }
        const auto m = stat_at(dir, name);
        if (!m || m->kind == Kind::other) return;
        const u32 c = ix.intern(id, name);
        ix[c].seen = true;
        observe(c, *m, dir, name);
        if (m->kind == Kind::dir) subs.push({c, g});
    }

    // Сверяет каталог, путь которого — первые base байт path; вниз идёт при full и туда, где ещё нет наблюдения.
    Result<> scan_dir(u32 id, int dir, size_t base, Gate up, bool full) {
        // Наблюдение раньше чтения, иначе созданное между ними потеряется.
        watch(id, dir);
        Folder &f = ix.folder(id);
        const size_t mark = subs.size();
        bool empty = true;
        long n;
        while ((n = syscall(SYS_getdents64, dir, buf.data(), buf.size())) > 0) {
            for (size_t at = 0; at < size_t(n);) {
                const auto *d = reinterpret_cast<const dirent64 *>(&buf[at]);
                at += d->d_reclen;
                const Zstr name = d->d_name;
                if (dots(name)) continue;
                empty = false;
                if (is_temp(name)) {
                    if (starting && name.starts_with(TEMP)) drop_at(dir, name);
                    continue;
                }
                if (enter(base, name)) scan_name(f.rules, id, dir, name, d->d_type == DT_DIR, up);
            }
        }
        if (n < 0) {
            const Err e = last_error();
            subs.cut(mark);
            return Bad(e);
        }
        for (u32 c : ix.children(id))
            if (!std::exchange(ix[c].seen, false)) bury(c);
        for (size_t i = mark, end = subs.size(); i < end; i++) {
            const Sub s = subs[i];
            if (!full && ix[s.id].wd >= 0) continue;
            const auto sub = open_at(dir, ix.name(s.id), O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
            if (!sub) continue;
            enter(base, ix.name(s.id));
            // Удалён посреди обхода: об этом скажет событие от родителя.
            if (const auto r = scan_dir(s.id, *sub, path.len, s.gate, full); !r && !is(r, ENOENT)) f.stopped = reason(r.error());
        }
        ix.save_portion();
        subs.cut(mark);
        if (ix[id].state == State::dead && (empty || std::ranges::any_of(ix.children(id), [&](u32 c) { return ix[c].live(); }))) revive(id);
        return {};
    }

    // false — разбираться надо с каталогом.
    bool scan_one(u32 id) {
        const auto dir = parent_dir(id, false);
        if (!dir) return false;
        const auto m = stat_at(*dir, ix.name(id));
        if (m ? m->kind == Kind::dir : !is(m, ENOENT)) return false;
        if (!m || m->kind == Kind::other) {
            bury(id);
            return true;
        }
        observe(id, *m, *dir, ix.name(id));
        revive(ix[id].parent);
        return true;
    }

    // ---- Папки ----

    bool has_files(u32 root) const {
        return std::ranges::any_of(ix.ids(), [&](u32 id) { return ix[id].live() && ix.root(id) == root; });
    }

    // Пустой или пропавший корень, в котором были файлы, скорее не подключён, чем очищен.
    bool usable(u32 root) {
        Folder &f = ix.folders[root];
        if (!f.stopped.empty()) return false;
        auto full = filled(f.root);
        if (is(full, ENOENT) && !has_files(root)) {
            make_parents(f.root);
            full = done(mkdir(f.root.c_str(), 0755)).transform([] { return false; });
        }
        struct stat here, versions;
        if (full && !*full && has_files(root)) f.stopped = "folder became empty: not telling the peer to delete everything";
        else if (is(full, ENOENT)) f.stopped = "folder disappeared";
        else if (!full) f.stopped = reason(full.error());
        // Переименование в архив, syncfs пачки и порядок записи журнала верны в пределах одной ФС.
        else if (stat(f.root.c_str(), &here) || stat(versions_dir.c_str(), &versions) || here.st_dev != versions.st_dev)
            f.stopped = "not on the same filesystem as old versions";
        return f.stopped.empty();
    }
    std::vector<bool> usable_folders() {
        return std::views::iota(0uz, ix.folders.size()) | std::views::transform([&](size_t f) { return usable(u32(f)); }) | std::ranges::to<std::vector<bool>>();
    }

    // Есть ли в каталоге хоть что-то.
    Result<bool> filled(const std::string &dir) {
        const auto fd = open_at(AT_FDCWD, dir, O_RDONLY | O_DIRECTORY);
        if (!fd) return Bad(fd.error());
        // Первыми могут прийти только «.» и «..», поэтому до первого чужого имени.
        for (long n; (n = syscall(SYS_getdents64, int(*fd), buf.data(), 1024)) != 0;) {
            if (n < 0) return Bad(last_error());
            for (size_t at = 0; at < size_t(n);) {
                const auto *d = reinterpret_cast<const dirent64 *>(&buf[at]);
                if (!dots(d->d_name)) return true;
                at += d->d_reclen;
            }
        }
        return false;
    }
};
