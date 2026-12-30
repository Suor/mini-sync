// Правила папки: сначала открыто всё, строка с `!` закрывает, без него открывает, решает последнее совпавшее.
export module rules;
import std;
import sys;

// Длина класса `[...]` в начале p, 0 — это не класс.
static size_t char_class(string_view p, char ch, bool &hit) {
    const size_t end = p.find(']', 2);
    if (end == p.npos) return 0;
    const bool neg = p[1] == '!' || p[1] == '^';
    bool in = false;
    for (size_t i = 1 + neg; i < end;) {
        if (i + 2 < end && p[i + 1] == '-') {
            in |= u8(p[i]) <= u8(ch) && u8(ch) <= u8(p[i + 2]);
            i += 3;
        } else {
            in |= p[i++] == ch;
        }
    }
    hit = in != neg && ch != '/';
    return end + 1;
}

// `*` и `?` не переходят через `/`, `**` переходит, а `**/` может не совпасть ни с чем.
static bool glob(string_view p, string_view s) {
    while (!p.empty()) {
        if (p[0] == '*') {
            const bool deep = p.starts_with("**");
            p.remove_prefix(deep ? 2 : 1);
            if (p.empty()) return deep || !s.contains('/');
            if (deep && p[0] == '/' && glob(p.substr(1), s)) return true;
            for (;; s.remove_prefix(1)) {
                if (glob(p, s)) return true;
                if (s.empty() || !deep && s[0] == '/') return false;
            }
        }
        if (s.empty()) return false;
        bool hit = false;
        size_t n = p[0] == '[' ? char_class(p, s[0], hit) : 0;
        if (!n && p[0] == '?') {
            hit = s[0] != '/';
            n = 1;
        } else if (!n) {
            const bool quoted = p[0] == '\\' && p.size() > 1;
            hit = p[quoted] == s[0];
            n = 1 + quoted;
        }
        if (!hit) return false;
        p.remove_prefix(n);
        s.remove_prefix(1);
    }
    return s.empty();
}

static u32 depth_of(string_view path) { return u32(1 + std::ranges::count(path, '/')); }

// Отрезает от path первую часть.
static string_view next_part(string_view &path) {
    const size_t at = path.find('/');
    const auto part = path.substr(0, at);
    path.remove_prefix(at == path.npos ? path.size() : at + 1);
    return part;
}

export struct Pat {
    enum class At : u8 {
        name,  // без `/`: сравнивается с именем на любом уровне
        depth, // `/a/b`: только пути этой глубины
        path,  // `/a/**/b`: весь путь
    };
    bool open, dir;
    At at;
    u32 depth;
    std::string text;

    static std::optional<Pat> parse(string_view p) {
        const bool open = !p.starts_with('!');
        p.remove_prefix(!open);
        const bool dir = p.ends_with('/');
        p.remove_suffix(dir);
        const bool root = p.starts_with('/');
        p.remove_prefix(root);
        // В git скобки буквальны, в Mutagen — перечисление: молча выбрать одно значило бы не закрыть нужное.
        if (p.empty() || p.contains('{')) return {};
        for (const auto part : p | std::views::split('/') | std::views::transform([](auto r) { return string_view(r); }))
            if (part.empty() || dots(part) || part != "**" && part.contains("**")) return {};
        const At at = !root && !p.contains('/') ? At::name : p.contains("**") ? At::path : At::depth;
        return Pat{open, dir, at, depth_of(p), std::string(p)};
    }

    // Может ли совпасть что-то внутри каталога path.
    bool leads(string_view path) const {
        for (string_view rest = text;;) {
            const auto part = next_part(rest);
            if (part == "**") return true;
            if (rest.empty() || !glob(part, next_part(path))) return false;
            if (path.empty()) return true;
        }
    }
};

// Меньшее — каталог закрыт, но в глубину ведёт правило не раньше этого по счёту.
export enum class Gate : u32 { shut = NIL - 1, open = NIL };

export struct Rules {
    std::vector<Pat> pats;
    std::vector<std::string> apart; // пути, закрытые безусловно: другие папки и своё состояние

    u64 sum(u64 sum) const {
        for (const Pat &p : pats) {
            const char kind[]{p.open, p.dir, p.at == Pat::At::name};
            sum = xxh64(p.text, xxh64({kind, sizeof kind}, sum));
        }
        for (const auto &path : apart) sum = xxh64(path, sum);
        return sum;
    }

    // Что с path, если с каталогом над ним — up.
    Gate step(Gate up, string_view path, bool dir) const {
        if (up == Gate::shut || std::ranges::contains(apart, path)) return Gate::shut;
        const auto name = path.substr(path.rfind('/') + 1);
        const u32 level = depth_of(path);
        size_t from = up == Gate::open ? 0 : size_t(up);
        for (size_t i = pats.size(); i-- > from;) {
            const Pat &p = pats[i];
            if (p.dir && !dir) continue;
            // Имя не открывает ничего в закрытом каталоге: ради него пришлось бы обходить все.
            if (p.at == Pat::At::name ? up != Gate::open && p.open || !glob(p.text, name)
                                      : p.at == Pat::At::depth && p.depth != level || !glob(p.text, path)) continue;
            if (p.open) return Gate::open;
            from = i + 1;
            up = Gate::shut;
            break;
        }
        if (up == Gate::open) return up;
        for (size_t i = from; dir && i < pats.size(); i++)
            if (pats[i].open && pats[i].at != Pat::At::name && pats[i].leads(path)) return Gate(from);
        return Gate::shut;
    }

    // То же от корня папки.
    Gate gate(string_view path, bool dir) const {
        Gate g = Gate::open;
        for (size_t at = 0; at < path.size() && at != path.npos;) {
            at = path.find('/', at + 1);
            g = step(g, path.substr(0, at), dir || at != path.npos);
        }
        return g;
    }
};
