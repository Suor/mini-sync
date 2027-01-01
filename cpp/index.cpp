// Дерево всех папок в плоских массивах и его журнал на диске.
module;
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>
export module index;
import std;
import sys;
import codec;
import config;

export enum class State : u8 {
    absent, // имя встретилось, но в индексе его нет
    live,
    dead,   // удалён; хранит версию удаления
    hidden, // закрыт правилами на этой машине: не отправляется и не принимается
};

// По счётчику на машину.
export struct Ver {
    std::array<u32, 2> of{};
    bool operator==(const Ver &) const = default;
    bool within(const Ver &o) const { return of[0] <= o.of[0] && of[1] <= o.of[1]; }
    Ver with(const Ver &o) const { return {{std::max(of[0], o.of[0]), std::max(of[1], o.of[1])}}; }
};

export struct Entry {
    // У симлинка size и mtime — длина и место цели в names; у удалённого mtime — время удаления.
    u64 size;
    i64 mtime;
    u64 ino;
    u64 seq; // 0 — пир уже знает эту версию
    Ver ver;
    u32 parent, next, child, name;
    int wd;
    u32 need; // номер в needs плюс один
    u16 mode;
    u8 name_len;
    Kind kind;
    State state;
    bool seen, dirty;
    bool hot; // уже отправлен без паузы, следующая правка ждёт тишины

    bool live() const { return state == State::live; }
};

// Запись в том виде, в каком она идёт по сети и в журнал.
export struct Rec {
    u16 folder;
    State state;
    Meta m;
    Ver ver;
    u64 seq;
    string_view path, target;
};

// Открытая адресация: в таблице только номера, ключи — у того, на что они указывают.
export class Table {
    std::vector<u32> slots;
    size_t used = 0;

    // Место номера, для которого верно same, или пустое, где ему быть.
    template <class Same> u32 &slot(u64 hash, Same same) {
        for (size_t i = hash;; i++)
            if (u32 &s = slots[i & (slots.size() - 1)]; s == NIL || same(s)) return s;
    }

public:
    template <class Same> u32 find(u64 hash, Same same) { return slots.empty() ? NIL : slot(hash, same); }
    // То же место на запись: в пустое обязательно что-то кладут. hash_of нужен при росте.
    template <class Same, class HashOf> u32 &put(u64 hash, Same same, HashOf hash_of) {
        if (used * 2 >= slots.size()) {
            const auto old = std::exchange(slots, std::vector<u32>(std::max(slots.size() * 2, 256uz), NIL));
            for (u32 id : old)
                if (id != NIL) slot(hash_of(id), [](u32) { return false; }) = id;
        }
        u32 &s = slot(hash, same);
        used += s == NIL;
        return s;
    }
    void clear() { *this = {}; }
};

// Соседи по списку, начиная с id.
class Children : public std::ranges::view_interface<Children> {
    const Arena<Entry> *ents;
    u32 id;

public:
    using value_type = u32;
    using difference_type = std::ptrdiff_t;

    Children(const Arena<Entry> &ents, u32 id) : ents(&ents), id(id) {}
    u32 operator*() const { return id; }
    Children &operator++() {
        id = (*ents)[id].next;
        return *this;
    }
    void operator++(int) { ++*this; }
    bool operator==(std::default_sentinel_t) const { return id == NIL; }

    Children begin() const { return *this; }
    std::default_sentinel_t end() const { return {}; }
};

namespace journal {
struct Head {
    static constexpr char tag = 'H';
    u64 epoch;
    u64 rules; // хеш папок и правил, при которых применялся индекс пира
    u64 boot;  // загрузка системы, при которой журнал пишется
};
struct Seen {
    static constexpr char tag = 'S';
    u64 epoch, seq;
};
struct Named {
    static constexpr char tag = 'F';
    Tail name;
};
struct Change {
    static constexpr char tag = 'E';
    Rec rec;
    u64 ino;
};
constexpr string_view MAGIC = "mini-sync journal 1\n";
constexpr i64 TOMBSTONE = 30 * 86400 * SECOND;
}

// Журнал без fsync: порядок с переименованиями файлов держит сама ФС, она у них общая.
export class Index {
    Arena<Entry> ents;
    Buf names; // имена и цели симлинков, каждая строка с нулём на конце
    Table table;

    std::string path;
    Fd file;
    Buf pending;
    size_t size = 0, base = 0; // base — размер после последнего сжатия
    journal::Head head{};
    journal::Seen seen{};

    auto named(u32 parent, string_view name) const {
        return [=, this](u32 id) { return ents[id].parent == parent && this->name(id) == name; };
    }

public:
    const std::span<Folder> folders;
    const int me; // которая из двух машин
    u64 last_seq = 0;
    bool greeted = false;
    // Что объявить пиру, по порядку.
    Arena<u32> changed;
    size_t changed_head = 0;

    Index(std::span<Folder> folders, int me) : folders(folders), me(me) {
        for (u32 f = 0; f < folders.size(); f++) {
            Entry &e = ents[push(f, "")];
            e.kind = Kind::dir;
            e.state = State::live;
        }
    }

    // ---- Дерево ----

    Entry &operator[](u32 id) { return ents[id]; }
    const Entry &operator[](u32 id) const { return ents[id]; }
    u32 size_all() const { return u32(ents.size()); }
    // Всё, кроме корней папок.
    auto ids() const { return std::views::iota(u32(folders.size()), size_all()); }
    auto children(u32 id) const { return Children(ents, ents[id].child); }

    bool is_root(u32 id) const { return ents[id].parent == id; }
    Folder &folder(u32 id) const { return folders[root(id)]; }
    u32 root(u32 id) const {
        while (!is_root(id)) id = ents[id].parent;
        return id;
    }

    Zstr name(u32 id) const { return {names.data() + ents[id].name, ents[id].name_len}; }
    // Есть ли такое хоть в одном имени: куда быстрее, чем спрашивать каждое.
    bool names_have(string_view part) const { return memmem(names.data(), names.size(), part.data(), part.size()); }
    string_view target(u32 id) const {
        const Entry &e = ents[id];
        return e.kind == Kind::link && e.live() ? names.view().substr(size_t(e.mtime), e.size) : "";
    }

    u32 find(u32 parent, string_view name) { return table.find(xxh64(name, parent), named(parent, name)); }
    u32 intern(u32 parent, string_view name) {
        u32 &s = table.put(xxh64(name, parent), named(parent, name), [&](u32 id) { return xxh64(this->name(id), ents[id].parent); });
        if (s != NIL) return s;
        const u32 id = s = push(parent, name);
        ents[id].next = std::exchange(ents[parent].child, id);
        return id;
    }
    u32 intern_path(u32 id, string_view path) {
        for (;;) {
            const size_t slash = path.find('/');
            id = intern(id, path.substr(0, slash));
            if (slash == path.npos) return id;
            path.remove_prefix(slash + 1);
        }
    }

    // Путь от корня папки; в индекс не попадают пути длиннее PATH.
    void path_of(u32 id, Path &out) const {
        size_t n = 0;
        for (u32 i = id; !is_root(i); i = ents[i].parent) n += ents[i].name_len + 1uz;
        out.len = n ? n - 1 : 0;
        char *p = &std::span(out.at)[out.len];
        *p = 0;
        for (u32 i = id; !is_root(i); i = ents[i].parent) {
            const auto part = name(i);
            p -= part.size();
            std::memcpy(p, part.data(), part.size());
            if (p > out.at) *--p = '/';
        }
    }
    Path path_of(u32 id) const {
        Path out;
        path_of(id, out);
        return out;
    }

    void set(u32 id, State state, const Meta &m, string_view target = {}) {
        Entry &e = ents[id];
        e.state = state;
        e.kind = m.kind;
        e.mode = m.mode;
        e.size = m.size;
        e.mtime = m.mtime;
        e.ino = m.ino;
        if (m.kind == Kind::link && e.live()) {
            e.size = target.size();
            e.mtime = add_name(target);
        }
    }

    // То же, что вернёт stat_at, если файл на диске не трогали.
    Meta meta(u32 id) const {
        const Entry &e = ents[id];
        const bool link = e.kind == Kind::link && e.state != State::dead;
        return {e.kind, u16(e.mode & ~(SWAPPED | TOUCHED)), link ? 0 : e.size, link ? 0 : e.mtime, e.kind == Kind::file ? e.ino : 0};
    }

    // path — где держать путь, пока запись не закодирована.
    Rec rec(u32 id, Path &path) const {
        const Entry &e = ents[id];
        path_of(id, path);
        Rec r{u16(root(id)), e.state, meta(id), e.ver, e.seq, path.z(), target(id)};
        r.m.mode = u16(e.mode & ~TOUCHED);
        return r;
    }

    void announce(u32 id) {
        ents[id].seq = ++last_seq;
        if (greeted) changed.push(id);
        log(id);
    }
    void bump(u32 id) {
        u32 &v = ents[id].ver.of[size_t(me)];
        v = std::max(now_secs(), v + 1);
        announce(id);
    }

    // ---- Журнал ----

    u64 epoch() const { return head.epoch; }
    // Чей индекс и до какого номера уже применён.
    u64 peer_epoch() const { return seen.epoch; }
    u64 peer_seq() const { return seen.seq; }

    void log(u32 id) {
        Path path;
        write(journal::Change{rec(id, path), ents[id].ino});
    }

    void set_seen(u64 of, u64 seq) {
        if (of == seen.epoch && seq == seen.seq) return;
        seen = {of, seq};
        write(seen);
    }

    // При других папках или правилах индекс пира нужен заново: пропущенное раньше не хранится.
    void set_rules_hash(u64 h) {
        if (h == head.rules) return;
        head.rules = h;
        write(head);
        set_seen(0, 0);
    }

    // Порциями, пока они в кэше: иначе журнал всей папки копился бы в памяти.
    void save_portion(size_t portion = 64 << 10) {
        if (pending.size() > portion) save();
    }
    void save() {
        if (pending.empty()) return;
        // Дальше индекс разошёлся бы с диском.
        if (const auto r = write_all(file, pending.view()); !r) die("cannot write the journal: {}", reason(r.error()));
        size += pending.size();
        pending.clear();
    }
    void rest() { pending.rest(); }

    bool bloated() const { return size > base * 2 + (16 << 20); }

    // acked — до какого номера наш индекс применил пир: старые удаления, о которых он знает, не нужны.
    void compact(u64 acked) {
        const auto tmp = path + ".new";
        unlink(tmp.c_str());
        file = append_to(tmp);
        pending.cut(0);
        size = 0;
        pending.append(journal::MAGIC);
        write(head);
        write(seen);
        for (const Folder &f : folders) write(journal::Named{f.name});
        const i64 old = now_ns() - journal::TOMBSTONE;
        for (u32 id : ids()) {
            const Entry &e = ents[id];
            const bool forget = e.state == State::dead && e.mtime < old && e.seq <= acked;
            if (e.ver != Ver{} && !forget) log(id);
            save_portion(1 << 20);
        }
        save();
        // Имена всего, что в журнале, должны попасть на диск раньше него: иначе после обрыва пропажа сошла бы за удаление.
        if (syncfs(file) < 0 || rename(tmp.c_str(), path.c_str()) < 0) die("cannot write the journal: {}", reason(last_error()));
        base = size;
    }

    void open_journal(std::string at) {
        path = std::move(at);
        const auto id = read_file("/proc/sys/kernel/random/boot_id");
        const u64 boot = xxh64(id ? id->view() : "");
        const bool resumed = replay();
        // Обрыв питания мог забрать хвост журнала: номера пошли бы заново, а пир такие уже видел.
        const bool same_boot = std::exchange(head.boot, boot) == boot;
        if (!same_boot) head.epoch = u64(now_ns());
        if (resumed) file = append_to(path);
        else compact(0);
        if (!same_boot) write(head);
    }

private:
    u32 add_name(string_view s) {
        if (names.size() + s.size() >= NIL) die("too many names");
        const u32 at = u32(names.size());
        names.append(s);
        names.push(0);
        return at;
    }
    u32 push(u32 parent, string_view name) {
        if (size_all() == 1 << 27) die("too many files");
        Entry e{};
        e.parent = parent;
        e.next = e.child = NIL;
        e.name = add_name(name);
        e.name_len = u8(name.size());
        e.wd = -1;
        ents.push(e);
        return size_all() - 1;
    }

    static Fd append_to(const std::string &path) {
        auto fd = open_at(AT_FDCWD, path, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (!fd) die("{}: {}", path, reason(fd.error()));
        return std::move(*fd);
    }

    // Длина тела, половина его хеша, вид, само тело.
    template <class T> void write(const T &v) {
        const size_t at = pending.size();
        put(pending, 0ul);
        put(pending, T::tag);
        put(pending, v);
        const auto body = pending.view(at + 8);
        const u32 frame[]{u32(body.size()), u32(xxh64(body))};
        std::memcpy(&pending[at], frame, sizeof frame);
    }

    // Читает журнал; false — его надо переписать, дописывать поверх нельзя.
    bool replay() {
        const auto data = read_file(path);
        Reader r{data ? data->view() : ""};
        size = base = r.rest.size();
        if (r.take(journal::MAGIC.size()) != journal::MAGIC) r.rest = {};
        std::vector<u32> map; // номера папок в журнале — от того запуска, который его писал
        size_t live = 0;
        bool same = true;
        while (!r.rest.empty()) {
            const u32 len = r.get<u32>(), sum = r.get<u32>();
            const auto body = r.take(len);
            if (r.bad || body.empty() || u32(xxh64(body)) != sum) return false;
            Reader b{body.substr(1)};
            switch (body[0]) {
            case journal::Head::tag: head = b.get<journal::Head>(); break;
            case journal::Seen::tag: seen = b.get<journal::Seen>(); break;
            case journal::Named::tag: {
                const auto f = std::ranges::find(folders, b.rest, &Folder::name);
                same &= f - folders.begin() == std::ssize(map);
                map.push_back(f == folders.end() ? NIL : u32(f - folders.begin()));
                break;
            }
            default: {
                const auto [rec, ino] = b.get<journal::Change>();
                last_seq = std::max(last_seq, rec.seq);
                const u32 root = rec.folder < map.size() ? map[rec.folder] : NIL;
                if (root == NIL || rec.path.size() >= PATH) continue;
                const u32 id = intern_path(root, rec.path);
                if (ents[id].state == State::absent) live += len;
                Meta m = rec.m;
                m.ino = ino;
                set(id, rec.state, m, rec.target);
                ents[id].ver = rec.ver;
                ents[id].seq = rec.seq;
            }
            }
        }
        return same && map.size() == folders.size() && live * 2 >= size;
    }
};
