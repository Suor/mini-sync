// Что начнёт и что перестанет синхронизироваться с новой настройкой.
module;
#include <stdio.h>
#include <sys/stat.h>
export module check;
import std;
import sys;
import rules;
import config;

struct At {
    const Rules *rules;
    Gate gate;

    At step(string_view rel, bool dir) const { return {rules, gate == Gate::shut ? gate : rules->step(gate, rel, dir)}; }
    bool shut() const { return gate == Gate::shut; }
};

struct Walk {
    std::string path; // нынешнее место
    size_t base;      // где в нём начинается путь от корня папки
    std::string out;
    bool removed = false;

    string_view rel() const { return string_view(path).substr(base); }

    template <class F> void each(F visit) {
        auto list = list_dir(path);
        std::ranges::sort(list, {}, &Listed::name);
        const size_t len = path.size();
        for (const auto &e : list) {
            struct stat st;
            path.append("/").append(e.name);
            if (path.size() - base < PATH && !lstat(path.c_str(), &st)) visit(st, S_ISDIR(st.st_mode));
            path.resize(len);
        }
    }

    void total(At at, const struct stat &m, u64 &files, u64 &size) {
        if (!S_ISDIR(m.st_mode)) {
            files++;
            size += S_ISREG(m.st_mode) ? u64(m.st_size) : 0;
            return;
        }
        each([&](const struct stat &st, bool dir) {
            const At in = at.step(rel(), dir);
            if (!in.shut()) total(in, st, files, size);
        });
    }

    void walk(At old, At now) {
        each([&](const struct stat &st, bool dir) {
            const At was = old.step(rel(), dir), is = now.step(rel(), dir);
            if (was.shut() != is.shut()) {
                removed |= is.shut();
                out += std::format("    {} {}", is.shut() ? '-' : '+', rel());
                if (dir) {
                    u64 files = 0, size = 0;
                    total(is.shut() ? was : is, st, files, size);
                    out += std::format("/  (files: {}, MB: {})", files, (size + 999'999) / 1'000'000);
                }
                out += '\n';
            } else if (dir && !was.shut()) {
                walk(was, is);
            }
        });
    }
};

// У old нет папок, если действующей настройки ещё нет.
export void check(const Config &old, const Config &now) {
    const auto named = [](const Config &c, string_view name) { return std::ranges::find(c.folders, name, &Folder::name); };
    std::string out;
    bool removed = false;
    for (const Folder &f : now.folders) {
        const auto was = named(old, f.name);
        const bool fresh = was == old.folders.end();
        struct stat st;
        const bool here = !stat(f.root.c_str(), &st) && S_ISDIR(st.st_mode);
        // Корень `/` уже кончается на `/`.
        const auto root = f.root == "/" ? "" : f.root;
        Walk w{root, root.size() + 1, {}};
        w.walk(fresh ? At{nullptr, Gate::shut} : At{&was->rules, Gate::open}, {&f.rules, Gate::open});
        removed |= w.removed;
        if (fresh || !w.out.empty())
            out += std::format("{}{}\n{}", show(f.name), !fresh ? "" : here ? "  new" : "  new, no such directory here, it will be created", w.out);
    }
    for (const Folder &f : old.folders) {
        if (named(now, f.name) != now.folders.end()) continue;
        removed = true;
        out += std::format("{}  is not synced anymore\n", show(f.name));
    }
    std::print("{}{}", out.empty() ? "same files\n" : out, removed ? "What stops syncing stays on both machines.\n" : "");
}
