// Приём: что взять у пира и как поставить на место, не потеряв здешнее.
module;
#include <cerrno>
#include <cstdio>
#include <fcntl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
export module pull;
import std;
import sys;
import codec;
import rules;
import config;
import index;
import scan;
import wire;

export constexpr size_t BLOCK = 128 << 10;
// Файлов в одной пачке записи; каждый держит дескриптор, а их обычно не больше 1024.
export constexpr size_t BATCH = 512;
// С какого размера пачки один syncfs выгоднее отдельных fsync: на btrfs они не складываются.
constexpr size_t SYNCFS_FROM = 32;
// Одновременные fsync складываются, и syncfs обгоняет их позже.
constexpr size_t TOGETHER_MOST = 128;
// Сколько просить вперёд: .git и очередь остального. Второе меньше: свежая правка ждёт всё, что уже в пути.
constexpr u64 AHEAD = 64 << 20, AHEAD_LATE = 8 << 20;
// Дольше принятое не лежит под временным именем, даже если пачка не набралась.
constexpr i64 COMMIT_EVERY = 250;

export bool fits(string_view path) {
    if (path.empty() || path.size() >= PATH || path.contains('\0')) return false;
    return std::ranges::all_of(path | std::views::split('/'), [](auto r) {
        const string_view part(r);
        return !part.empty() && part.size() <= 255 && !dots(part) && !is_temp(part);
    });
}

export class Puller {
    enum class Stage : u8 {
        idle, asked, ready, failed, done,
        broken, // запись сорвалась, но ответ ещё идёт: повторный запрос смешался бы с его хвостом
    };
    struct Need {
        u32 id;
        bool dead, git;
        Stage stage;
        Meta m;
        Ver ver;
        u32 target, target_len; // место и длина в targets
        u32 src;                // откуда взять совпавшие блоки: старая копия или файл, который пир переименовал
        Meta src_m;             // с которой сняты хеши: только такая копия совпадёт с ответом
        bool resume;            // блоки берутся из partial
        Err err;

        bool can_wait() const { return m.kind == Kind::file && !dead && !git; }
    };
    enum class Plan { skip, adopt, take, conflict };
    struct Temp {
        u32 need;
        Fd fd;
    };

    Index &ix;
    Scanner &scan;
    Buf &out;
    const std::string own_name; // для имён копий-конфликтов

    Arena<Need> needs;
    u32 open_needs = 0;
    u32 next_need = 0; // каталоги, ссылки и .git идут по порядку, отсюда
    Arena<u32> late;   // остальные файлы — после них и с конца: там самое свежее
    Arena<u32> dels, git_dels;
    Table gone; // удалённые пиром файлы по размеру и mtime
    Buf targets;
    std::vector<u32> asked; // запрошенное, на что ответ ещё не кончился
    u64 asked_bytes = 0, ready_bytes = 0;
    Temp temp{};
    std::vector<Temp> ready;
    i64 ready_at = 0;    // с какого времени ready ждёт
    bool pushed = false; // пришло без запроса, большой файл впереди него не задержит
    struct {
        u32 id = NIL;
        Fd fd;
        std::string name;
    } partial; // файл, недокачанный до обрыва
    std::array<char, BLOCK> scratch;

    static u64 gone_hash(u64 size, i64 mtime) { return (size ^ u64(mtime)) * P1 >> 32; }
    // Сам файл мог уже измениться, но тогда open_same его не отдаст.
    auto gone_as(u64 size, i64 mtime) const {
        return [=, this](u32 id) { return ix[id].size == size && ix[id].mtime == mtime; };
    }

public:
    Puller(Index &ix, Scanner &scan, Buf &out, std::string own_name) : ix(ix), scan(scan), out(out), own_name(std::move(own_name)) {}

    struct Count {
        u32 need = 0, errors = 0;
    };
    // Незаконченное по папкам.
    std::vector<Count> counts() const {
        std::vector<Count> all(ix.folders.size());
        for (const Need &d : needs) {
            if (d.stage == Stage::done) continue;
            Count &c = all[ix.root(d.id)];
            c.need++;
            c.errors += d.stage == Stage::failed;
        }
        return all;
    }
    void each_error(u32 folder, auto visit) const {
        for (const Need &d : needs)
            if (d.stage == Stage::failed && ix.root(d.id) == folder) visit(d.id, d.err);
    }

    void receive(const Rec &rec, u32 folder) {
        if (!fits(rec.path) || ix.folders[folder].rules.gate(rec.path, rec.m.kind == Kind::dir) == Gate::shut) return;
        const bool dead = rec.state == State::dead;
        const u32 id = ix.intern_path(folder, rec.path);
        Entry &e = ix[id];
        if (dead && e.state == State::absent) {
            // Удалён раньше, чем дошёл: ждать больше нечего.
            if (e.need) finish(needs[e.need - 1]);
            return;
        }
        const Plan what = plan(id, dead, rec.m, rec.ver, rec.target);
        if (what == Plan::skip) {
            // Наша сильнее, но там от неё могли отказаться ради той, которой уже нет.
            if (e.live() && !rec.ver.within(e.ver)) {
                if (e.need) finish(needs[e.need - 1]);
                ix.announce(id);
            }
            return;
        }
        if (what == Plan::adopt) {
            settle(id, rec.ver);
            return;
        }
        Need *old = e.need ? &needs[e.need - 1] : nullptr;
        // Эту версию уже просим, объявили её повторно.
        if (old && old->stage != Stage::failed && old->ver == rec.ver) return;
        if (dead && e.kind == Kind::file && e.size > 0)
            gone.put(gone_hash(e.size, e.mtime), gone_as(e.size, e.mtime), [&](u32 i) { return gone_hash(ix[i].size, ix[i].mtime); }) = id;
        Need need{};
        need.id = id;
        need.dead = dead;
        need.git = scan.in_git(id);
        need.m = rec.m;
        need.ver = rec.ver;
        need.target = u32(targets.size());
        need.target_len = u32(rec.target.size());
        need.src = NIL;
        targets.append(rec.target);
        // В .git новое значение встаёт в конец: на старом месте ветка обогнала бы свои объекты.
        if (old && !need.git && (old->stage == Stage::idle || old->stage == Stage::failed)) {
            *old = need;
            queue(e.need - 1);
            return;
        }
        if (old) finish(*old);
        needs.push(need);
        open_needs++;
        e.need = u32(needs.size());
        queue(e.need - 1);
    }

    void retry_failed() {
        for (u32 i = 0; i < needs.size(); i++) {
            if (needs[i].stage != Stage::failed) continue;
            needs[i].stage = Stage::idle;
            queue(i);
        }
    }

    // Соединения больше нет; keep — принятое ещё годится.
    void reset(bool keep) {
        if (keep) commit();
        if (keep && temp.fd && needs[temp.need].stage == Stage::asked && needs[temp.need].m.size > BLOCK) {
            drop_partial();
            const Need &d = needs[temp.need];
            partial = {d.id, std::move(temp.fd), temp_name(d)};
        }
        for (Temp &t : ready) discard(t);
        ready.clear();
        discard(temp);
        for (const Need &d : needs) ix[d.id].need = 0;
        clear_needs();
        late.clear();
        dels.clear();
        git_dels.clear();
        asked.clear();
        asked_bytes = ready_bytes = 0;
        scan.drop_dir();
    }

    void drop_partial() {
        if (!partial.fd) return;
        partial.fd.reset();
        if (const auto dir = scan.parent_dir(partial.id, false)) drop_at(*dir, partial.name);
    }

    // Доводит принятое до диска; true, когда не осталось ничего.
    bool pull() {
        const bool all = pull_all();
        if (all && !needs.empty()) clear_needs();
        scan.drop_dir();
        return all;
    }

    // Когда ставить принятое, не дожидаясь пачки.
    std::optional<i64> next_commit() const { return ready.empty() ? std::nullopt : std::optional(ready_at + COMMIT_EVERY); }

    void rest() {
        ready.shrink_to_fit();
        if (!needs.empty()) return;
        needs.rest();
        late.rest();
        dels.rest();
        git_dels.rest();
        targets.rest();
    }

    // Открывает файл, если он всё ещё тот, что в индексе.
    Result<Fd> open_same(u32 id) {
        const auto dir = scan.parent_dir(id, false);
        if (!dir) return Bad(dir.error());
        auto fd = open_at(*dir, ix.name(id), O_RDONLY | O_NONBLOCK | O_NOFOLLOW);
        if (!fd || ix[id].live() && stat_fd(*fd) == ix.meta(id)) return fd;
        scan.mark_dirty(id);
        return Bad(Err::changed);
    }

    // ---- Ответы пира ----

    bool knows(u32 token) const { return std::ranges::contains(asked, token); }

    void on(const msg::Data &m) {
        Need &d = needs[m.token];
        if (d.stage != Stage::asked) return;
        const auto r = (temp.fd ? Result<>() : make_temp(d)).and_then([&] { return pwrite_all(temp.fd, m.body, i64(m.off)); });
        if (r) return;
        fail(d, r.error());
        d.stage = Stage::broken;
        discard(temp);
    }

    void on(const msg::End &m) {
        Need &d = needs[m.token];
        asked.erase(std::ranges::find(asked, m.token));
        asked_bytes -= d.m.size;
        if (d.stage == Stage::asked) attempt(d, end_file(d, m.ok == 1));
        else if (d.stage == Stage::broken) d.stage = Stage::failed;
        discard(temp);
    }

    // Содержимое, пришедшее без запроса. Что не подошло, запросит pull.
    void on_content(u32 id, const msg::Content &m) {
        const Entry &e = ix[id];
        if (!e.need) return;
        Need &d = needs[e.need - 1];
        const size_t len = m.body.size();
        if (d.stage != Stage::idle || d.dead || d.ver != m.ver || d.m.kind != Kind::file || d.m.size != len || len > BLOCK) return;
        if (ready.size() >= BATCH || !ix.folder(id).stopped.empty()) return;
        if (e.live() && e.kind == Kind::file && e.size == len) {
            if (e.mtime == d.m.mtime && !(d.m.mode & SWAPPED)) return;
            if (holds(id, m.body)) {
                // Не вышло — разберётся запрос.
                (void)restamp(d);
                return;
            }
        }
        Temp other = std::exchange(temp, {}); // большой файл мог ещё не кончиться
        d.src = NIL;
        if (make_temp(d).and_then([&] { return pwrite_all(temp.fd, m.body, 0); }).and_then([&] { return arrived(d); })) pushed = true;
        discard(temp);
        temp = std::move(other);
    }

private:
    // ---- Что брать ----

    string_view target(const Need &d) const { return targets.view().substr(d.target, d.target_len); }

    // Обе стороны обязаны выбрать одного победителя.
    static bool newer(const Meta &a, const Ver &av, const Meta &b, const Ver &bv) {
        if ((a.kind == Kind::dir) != (b.kind == Kind::dir)) return a.kind == Kind::dir;
        return std::tie(a.mtime, a.size, av.of) > std::tie(b.mtime, b.size, bv.of);
    }

    Plan plan(u32 id, bool dead, Meta m, const Ver &ver, string_view target) const {
        const Entry &e = ix[id];
        if (e.state == State::hidden || ver.within(e.ver)) return Plan::skip;
        if (e.state == State::absent) return Plan::take;
        const Meta mine = ix.meta(id);
        m.ino = mine.ino;
        const bool gone = e.state == State::dead;
        if (gone && dead) return Plan::adopt;
        // Целые секунды во mtime ставят распаковщики: у разных файлов он может совпасть, такие сверит запрос.
        if (e.live() && !dead && mine == m && ix.target(id) == target && (m.kind != Kind::file || m.mtime % SECOND)) return Plan::adopt;
        if (e.ver.within(ver) || gone) return Plan::take;
        return !dead && newer(m, ver, mine, e.ver) ? Plan::conflict : Plan::skip;
    }
    Plan plan(const Need &d) const { return plan(d.id, d.dead, d.m, d.ver, target(d)); }

    void settle(u32 id, const Ver &ver) {
        Entry &e = ix[id];
        e.ver = e.ver.with(ver);
        if (e.ver == ver) {
            e.seq = 0;
            ix.log(id);
        } else {
            ix.announce(id);
        }
    }

    void finish(Need &d) {
        d.stage = Stage::done;
        open_needs--;
        ix[d.id].need = 0;
    }
    void queue(u32 n) {
        if (needs[n].can_wait()) late.push(n);
        else next_need = std::min(next_need, n);
    }
    void fail(Need &d, Err e) {
        d.stage = Stage::failed;
        d.err = e;
    }
    void attempt(Need &d, const Result<> &r) {
        if (!r) fail(d, r.error());
    }

    void clear_needs() {
        needs.clear();
        targets.clear();
        gone.clear();
        open_needs = next_need = 0;
    }

    Result<> landed(Need &d) {
        ix.set(d.id, d.dead ? State::dead : State::live, d.m, target(d));
        settle(d.id, d.ver);
        finish(d);
        return {};
    }

    // ---- На диске ----

    std::string temp_name(const Need &d) const { return TEMP + std::to_string(&d - needs.data()) + "." + std::to_string(d.id); }

    void drop_file(const Need &d) {
        if (const auto dir = scan.parent_dir(d.id, false)) drop_at(*dir, temp_name(d));
    }
    void discard(Temp &t) {
        if (!t.fd) return;
        t.fd.reset();
        drop_file(needs[t.need]);
    }

    // Ошибка, если name не тот, что в индексе: тогда это несканированная правка, терять её нельзя.
    Result<> untouched(u32 id, int dir, Zstr name) {
        const auto m = stat_at(dir, name);
        char to[PATH];
        if (m == ix.meta(id) && (m->kind != Kind::link || ix.target(id) == read_link(dir, name, to))) return {};
        scan.mark_dirty(id);
        return Bad(Err::changed);
    }

    // a/b.txt → a/b<mid>.txt
    static std::string tagged(string_view path, string_view mid) {
        const size_t base = path.rfind('/') + 1, dot = path.rfind('.');
        const size_t at = dot == path.npos || dot < base ? path.size() : dot;
        return std::format("{}{}{}", path.substr(0, at), mid, path.substr(at));
    }

    Result<> archive(u32 id, int dir, Zstr tmp, string_view now) {
        string_view folder = ix.folder(id).name;
        folder.remove_prefix(std::min(folder.find_first_not_of('/'), folder.size()));
        const std::string to = std::format("{}/{}/{}", versions_dir, folder, tagged(ix.path_of(id).z(), std::format("~{}", now)));
        const auto go = [&] { return done(renameat(dir, tmp.c(), AT_FDCWD, to.c_str())); };
        const auto r = go();
        if (!is(r, ENOENT)) return r;
        make_parents(to);
        return go();
    }

    // Старая версия из tmp уходит в копию-конфликт или в архив версий.
    Result<> retire(u32 id, int dir, Zstr tmp, bool conflict) {
        if (ix[id].kind == Kind::link && !conflict) return unlink_at(dir, tmp);
        char now[16];
        const time_t t = time(nullptr);
        strftime(now, sizeof now, "%Y%m%d-%H%M%S", localtime(&t));
        const bool again = ix.name(id).contains(".sync-conflict-");
        if ((!conflict || again) && archive(id, dir, tmp, now)) return {};
        return move(dir, tmp, tagged(ix.name(id), std::format(".sync-conflict-{}-{}", now, own_name)), RENAME_NOREPLACE);
    }

    // Убирает наш файл с места, проверив уже снятый.
    Result<> take_out(const Need &d, int dir, bool conflict) {
        const Zstr name = ix.name(d.id);
        const auto tmp = temp_name(d);
        if (const auto r = move(dir, name, tmp, RENAME_NOREPLACE); !r) return is(r, ENOENT) ? Result<>() : r;
        const auto r = untouched(d.id, dir, tmp).and_then([&] { return retire(d.id, dir, tmp, conflict); });
        if (!r) (void)move(dir, tmp, name, RENAME_NOREPLACE);
        return r;
    }

    // Ставит готовый временный файл на место, если за это время ничего не поменялось.
    Result<> place(Need &d) {
        const auto at = scan.parent_dir(d.id, false);
        if (!at) return Bad(at.error());
        const int dir = *at;
        const Zstr name = ix.name(d.id);
        const auto tmp = temp_name(d);
        const Plan what = plan(d);
        if (what == Plan::skip) {
            finish(d);
            return unlink_at(dir, tmp);
        }
        const Entry &e = ix[d.id];
        if (e.live() && e.kind == Kind::dir) {
            if (const auto r = unlink_at(dir, name, AT_REMOVEDIR); !r && !is(r, ENOENT)) return r;
        } else if (e.live()) {
            if (const auto r = move(dir, tmp, name, RENAME_EXCHANGE); !r) {
                scan.mark_dirty(d.id);
                return r;
            }
            const auto r = untouched(d.id, dir, tmp).and_then([&] { return retire(d.id, dir, tmp, what == Plan::conflict); });
            if (r) return landed(d);
            // В tmp теперь здешний файл, а после ошибки tmp удаляют.
            (void)move(dir, tmp, name, RENAME_EXCHANGE);
            return r;
        }
        const auto r = move(dir, tmp, name, RENAME_NOREPLACE);
        if (r) return landed(d);
        scan.mark_dirty(e.parent);
        return r;
    }
    Result<> place_or_drop(Need &d) {
        const auto r = place(d);
        if (!r) drop_file(d);
        return r;
    }

    Result<> put_dir(Need &d, bool conflict) {
        const auto dir = scan.parent_dir(d.id, true);
        if (!dir) return Bad(dir.error());
        const Entry &e = ix[d.id];
        const Zstr name = ix.name(d.id);
        if (e.live() && e.kind != Kind::dir)
            if (const auto r = take_out(d, *dir, conflict); !r) return r;
        const auto r = done(mkdirat(*dir, name.c(), 0755));
        if (!r && !(is(r, EEXIST) && stat_at(*dir, name).value_or({}).kind == Kind::dir)) {
            scan.mark_dirty(e.parent);
            return r;
        }
        return done(fchmodat(*dir, name.c(), d.m.mode, 0)).and_then([&] { return landed(d); });
    }

    Result<> put_link(Need &d) {
        const auto dir = scan.parent_dir(d.id, true);
        if (!dir) return Bad(dir.error());
        if (d.target_len >= PATH) return Bad(Err{ENAMETOOLONG});
        return done(symlinkat(std::string(target(d)).c_str(), *dir, temp_name(d).c_str())).and_then([&] { return place_or_drop(d); });
    }

    // Содержимое уже то же, меняются только mtime и права.
    Result<> restamp(Need &d) {
        const auto dir = scan.parent_dir(d.id, false);
        if (!dir) return Bad(dir.error());
        const Zstr name = ix.name(d.id);
        d.m.ino = ix[d.id].ino;
        return untouched(d.id, *dir, name)
            .and_then([&] { return done(fchmodat(*dir, name.c(), d.m.mode, 0)); })
            .and_then([&] { return set_mtime(*dir, name, d.m.mtime); })
            .and_then([&] { return landed(d); });
    }

    // ---- Содержимое ----

    // Дописывает в out хеши блоков файла; при ошибке out остаётся как был.
    bool hash_blocks(int fd, u64 size) {
        const size_t was = out.size();
        for (u64 off = 0; off < size; off += BLOCK) {
            const auto n = pread_all(fd, scratch.data(), BLOCK, i64(off));
            if (!n) {
                out.cut(was);
                return false;
            }
            put(out, xxh64({scratch.data(), *n}));
        }
        return true;
    }

    void ask(Need &d) {
        const Entry &e = ix[d.id];
        const u32 src = e.live() && e.kind == Kind::file ? d.id : gone.find(gone_hash(d.m.size, d.m.mtime), gone_as(d.m.size, d.m.mtime));
        const Path path = ix.path_of(d.id);
        const Frame frame(out, msg::Request{u32(&d - needs.data()), u16(ix.root(d.id)), d.ver, path.z(), {}});
        d.src = NIL;
        d.resume = partial.fd && partial.id == d.id && hash_blocks(partial.fd, d.m.size);
        if (!d.resume && src != NIL) {
            const u64 size = ix[src].size;
            if (size == d.m.size || std::min(size, d.m.size) > BLOCK)
                if (const auto fd = open_same(src); fd && hash_blocks(*fd, size)) {
                    d.src = src;
                    d.src_m = ix.meta(src);
                }
        }
        d.stage = Stage::asked;
        asked.push_back(u32(&d - needs.data()));
        asked_bytes += d.m.size;
    }

    Result<> start(Need &d) {
        if (!ix.folder(d.id).stopped.empty()) return Bad(Err::stopped);
        const Plan what = plan(d);
        if (what == Plan::skip) {
            finish(d);
            return {};
        }
        if (d.m.kind == Kind::dir) return put_dir(d, what == Plan::conflict);
        if (d.m.kind == Kind::link) return put_link(d);
        const Entry &e = ix[d.id];
        if (e.live() && e.kind == Kind::file && e.size == d.m.size && e.mtime == d.m.mtime && d.m.mtime % SECOND && !(d.m.mode & SWAPPED)) return restamp(d);
        ask(d);
        return {};
    }

    Result<> fill_temp(const Need &d) {
        const auto old = open_same(d.src);
        if (!old) return Bad(old.error());
        return copy_data(*old, temp.fd, std::min(d.src_m.size, d.m.size))
            .and_then([&] -> Result<> {
                if (stat_fd(*old) == d.src_m) return {};
                scan.mark_dirty(d.src);
                return Bad(Err::changed);
            })
            .and_then([&] { return done(ftruncate(temp.fd, i64(d.m.size))); });
    }

    Result<> make_temp(Need &d) {
        const auto dir = scan.parent_dir(d.id, true);
        if (!dir) return Bad(dir.error());
        const auto name = temp_name(d);
        temp.need = u32(&d - needs.data());
        if (std::exchange(d.resume, false)) {
            if (!partial.fd) return Bad(Err::changed);
            temp.fd = std::move(partial.fd);
            return move(*dir, partial.name, name, 0).and_then([&] { return done(ftruncate(temp.fd, i64(d.m.size))); });
        }
        // Режим сразу нужный: пока файл не готов, секретнее, чем потом, он не будет.
        const auto create = [&] { return open_at(*dir, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, d.m.mode & 0777); };
        auto fd = create();
        if (is(fd, EEXIST)) {
            drop_at(*dir, name);
            fd = create();
        }
        if (!fd) return Bad(fd.error());
        temp.fd = std::move(*fd);
        // Без старой копии содержимое придёт целиком.
        return d.src == NIL ? Result<>() : fill_temp(d);
    }

    Result<> arrived(Need &d) {
        const auto m = stat_fd(temp.fd);
        if (!m) return Bad(m.error());
        // Содержимое пришло не всё.
        if (m->size != d.m.size) return Bad(Err::peer);
        if (const auto r = set_meta(temp.fd, m->mode, d.m); !r) return r;
        d.m.ino = m->ino;
        // Большому запись начинаем сразу, пока идут остальные.
        if (d.m.size > BLOCK) sync_file_range(temp.fd, 0, 0, SYNC_FILE_RANGE_WRITE);
        d.stage = Stage::ready;
        if (ready.empty()) ready_at = mono_ms();
        ready_bytes += d.m.size;
        ready.push_back(std::exchange(temp, {}));
        return {};
    }

    Result<> end_file(Need &d, bool ok) {
        if (!ok) return Bad(Err::peer);
        if (!temp.fd) {
            if (d.src == d.id && ix.meta(d.id) == d.src_m && d.src_m.size == d.m.size) return restamp(d);
            if (const auto r = make_temp(d); !r) return r;
        }
        return arrived(d);
    }

    bool holds(u32 id, string_view body) {
        const auto fd = open_same(id);
        return fd && pread_all(*fd, scratch.data(), body.size(), 0) == body.size() && string_view(scratch.data(), body.size()) == body;
    }

    // ---- Пачка ----

    // Содержимое id обещано запросу, который ещё ждёт ответа.
    bool used(u32 id) const {
        return std::ranges::any_of(asked, [&](u32 n) { return needs[n].stage == Stage::asked && needs[n].src == id; });
    }

    static std::vector<Result<>> sync(std::span<const int> fds, bool git) {
        const size_t n = fds.size();
        if (n > 1 && n < TOGETHER_MOST) {
            // Иначе fsync ждал бы каждый файл отдельно.
            for (int fd : fds) sync_file_range(fd, 0, 0, SYNC_FILE_RANGE_WRITE);
            if (!git && n > 2)
                if (auto all = fsync_all(fds); !all.empty()) return all;
        }
        if ((git || n >= SYNCFS_FROM) && !syncfs(fds[0])) return std::vector<Result<>>(n);
        return fds | std::views::transform([](int fd) { return done(fsync(fd)); }) | std::ranges::to<std::vector>();
    }

    // Ставит принятое на место; внутри git — только то, перед чем в .git уже ничего не ждут.
    void commit() {
        if (ready.empty()) return;
        pushed = false;
        ready_at = mono_ms();
        // Первое, чего ещё ждёт .git.
        u32 first = next_need;
        for (u32 n : asked)
            if (needs[n].git && needs[n].stage != Stage::done) first = std::min(first, n);
        const auto later = std::ranges::stable_partition(ready, [&](const Temp &t) {
            const Need &d = needs[t.need];
            return !used(d.id) && (t.need < first || !d.git);
        });
        ready_bytes = 0;
        for (const Temp &t : later) ready_bytes += needs[t.need].m.size;
        // Без fsync после сбоя питания пустышка выглядела бы свежей правкой и уехала бы пиру.
        const std::span batch(ready.begin(), later.begin());
        if (batch.empty()) return;
        // После fsync btrfs хранит и новое имя, после syncfs — нет: ветка git обогнала бы уже поставленные объекты.
        const bool git = std::ranges::any_of(batch, [&](const Temp &t) { return needs[t.need].git; });
        const auto synced = sync(batch | std::views::transform([](const Temp &t) { return int(t.fd); }) | std::ranges::to<std::vector>(), git);
        for (const auto [t, r] : std::views::zip(batch, synced)) {
            Need &d = needs[t.need];
            if (d.stage != Stage::ready || !r) {
                discard(t);
                if (d.stage == Stage::ready) attempt(d, r);
                continue;
            }
            t.fd.reset();
            attempt(d, place_or_drop(d));
        }
        ready.erase(ready.begin(), later.begin());
    }

    Result<> erase(Need &d) {
        if (!ix.folder(d.id).stopped.empty()) return Bad(Err::stopped);
        if (plan(d) == Plan::skip) {
            finish(d);
            return {};
        }
        Entry &e = ix[d.id];
        if (!e.live()) return landed(d);
        const auto dir = scan.parent_dir(d.id, false);
        if (is(dir, ENOENT)) return landed(d);
        if (!dir) return Bad(dir.error());
        if (e.kind != Kind::dir) return take_out(d, *dir, false).and_then([&] { return landed(d); });
        bool waiting = false, ours = false;
        for (u32 c : ix.children(d.id))
            if (ix[c].live()) (ix[c].need ? waiting : ours) = true;
        if (ours) {
            // Внутри появилось наше: каталог остаётся и возвращается пиру.
            e.ver = e.ver.with(d.ver);
            ix.bump(d.id);
            finish(d);
            return {};
        }
        if (waiting) return Bad(Err::wait);
        if (const auto r = unlink_at(*dir, ix.name(d.id), AT_REMOVEDIR); !r && !is(r, ENOTEMPTY) && !is(r, ENOENT)) return r;
        return landed(d);
    }

    void erase_all(Arena<u32> &list) {
        // Дети идут после родителей, удалять надо наоборот.
        while (!list.empty()) {
            Need &d = needs[pop(list)];
            if (d.stage == Stage::idle) attempt(d, erase(d));
        }
    }
    static u32 pop(Arena<u32> &list) {
        const u32 n = list[list.size() - 1];
        list.cut(list.size() - 1);
        return n;
    }

    bool git_waits() const {
        return next_need < needs.size() || std::ranges::any_of(asked, [&](u32 n) { return needs[n].git; })
            || std::ranges::any_of(ready, [&](const Temp &t) { return needs[t.need].git; });
    }

    bool pull_all() {
        while (asked.size() < BATCH) {
            u32 n;
            if (next_need < needs.size()) {
                if (asked_bytes >= AHEAD) break;
                n = next_need++;
                if (needs[n].can_wait()) continue;
            } else if (!late.empty() && asked_bytes < AHEAD_LATE) {
                n = pop(late);
            } else {
                break;
            }
            Need &d = needs[n];
            if (d.stage != Stage::idle) continue;
            if (d.dead) (d.git ? git_dels : dels).push(n);
            else attempt(d, start(d));
        }
        if (asked.empty() || pushed || ready.size() >= BATCH || ready_bytes > 64 << 20 || !ready.empty() && mono_ms() >= *next_commit()) commit();
        // Удалять — только когда с удаляемых всё скопировано.
        if (!git_dels.empty() && !git_waits()) erase_all(git_dels);
        if (!asked.empty() || !late.empty() || next_need < needs.size()) return false;
        drop_partial();
        erase_all(dels);
        return !open_needs;
    }
};
