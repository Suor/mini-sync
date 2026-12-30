// Настройка: один файл на все машины. Копия последнего годного лежит в state_dir на случай ошибки в нём.
module;
#include <arpa/inet.h>
#include <cstdio>
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>
export module config;
import std;
import sys;
import rules;

constexpr unsigned PORT = 22100;

static std::string home_dir() {
    const char *at = getenv("HOME");
    return at ? at : "";
}
export const std::string home = home_dir(), state_dir = home + "/.local/state/mini-sync", versions_dir = home + "/.local/share/mini-sync/versions";

export struct Folder {
    std::string name; // путь от домашнего каталога, у самого домашнего пуст: по нему папку узнают обе стороны
    std::string root;
    Rules rules;
    std::string stopped; // почему не синхронизируется
};
export struct Config {
    std::string name, peer;
    sockaddr_in addr, peer_addr;
    std::vector<Folder> folders;
    u64 hash;
};
using Parsed = std::expected<Config, std::string>;

export std::string show(string_view name) { return std::format("{}{}", name.starts_with('/') ? "" : name.empty() ? "~" : "~/", name); }

// Часть path ниже каталога dir.
export std::optional<string_view> below(string_view dir, string_view path) {
    if (dir.ends_with('/')) dir.remove_suffix(1);
    if (!path.starts_with(dir) || path.size() < dir.size() + 2 || path[dir.size()] != '/') return {};
    return path.substr(dir.size() + 1);
}

export std::string real(const std::string &path) {
    const std::unique_ptr<char, decltype([](char *p) { free(p); })> at(realpath(path.c_str(), nullptr));
    return at ? at.get() : path;
}

static bool space(char c) { return c == ' ' || c >= '\t' && c <= '\r'; }
static string_view trim(string_view s) {
    while (!s.empty() && space(s.front())) s.remove_prefix(1);
    while (!s.empty() && space(s.back())) s.remove_suffix(1);
    return s;
}

// `#` начинает примечание в начале строки и после пробела, `\#` — просто знак.
static string_view uncomment(string_view line) {
    for (size_t i = 0; i < line.size(); i++)
        if (line[i] == '#' && (!i || space(line[i - 1]))) line = line.substr(0, i);
    return trim(line);
}

// Порт указывают, только если он не обычный.
static std::optional<sockaddr_in> parse_addr(string_view s) {
    const size_t colon = s.find(':');
    unsigned port = PORT;
    if (colon != s.npos) {
        const auto digits = s.substr(colon + 1);
        const auto [end, e] = std::from_chars(digits.begin(), digits.end(), port);
        if (e != std::errc() || end != digits.end() || digits.size() > 5 || port > 65535) return {};
    }
    sockaddr_in a{};
    a.sin_family = AF_INET;
    a.sin_port = htons(u16(port));
    if (inet_pton(AF_INET, std::string(s.substr(0, colon)).c_str(), &a.sin_addr) != 1) return {};
    return a;
}

static std::expected<Folder, std::string> parse_folder(string_view head) {
    std::string path;
    for (size_t i = 0; i < head.size(); i++)
        if (!head.substr(i).starts_with("\\#")) path += head[i];
    string_view name = path;
    if (name == "~" || name.starts_with("~/")) name.remove_prefix(std::min(name.find_first_not_of('/', 1), name.size()));
    else if (!name.starts_with('/') || name.size() == 1) return std::unexpected(std::format("unknown section: [{}]", path));
    while (name.ends_with('/')) name.remove_suffix(1);
    if (std::ranges::any_of(name | std::views::split('/'), [](auto part) { return dots(string_view(part)); }))
        return std::unexpected("folder path has . or .. in it");
    return Folder{std::string(name), real(name.starts_with('/') ? std::string(name) : name.empty() ? home : std::format("{}/{}", home, name)), {}, {}};
}

static Parsed parse(string_view file, string_view text, string_view me) {
    enum { NONE, HOSTS, IGNORE, FOLDER } section = NONE;
    struct Host {
        string_view name;
        sockaddr_in addr;
    };
    std::vector<Host> hosts;
    Rules common;
    Config c{};
    c.hash = xxh64(text);
    for (int n = 0; const auto raw : text | std::views::split('\n')) {
        n++;
        const auto bad = [&](string_view why) { return std::unexpected(std::format("{}:{}: {}", file, n, why)); };
        const auto line = uncomment(string_view(raw));
        if (line.empty()) continue;
        if (line.size() > 1 && line.starts_with('[') && line.ends_with(']')) {
            const auto head = line.substr(1, line.size() - 2);
            section = head == "hosts" ? HOSTS : head == "ignore" ? IGNORE : FOLDER;
            if (section != FOLDER) continue;
            auto f = parse_folder(head);
            if (!f) return bad(f.error());
            if (std::ranges::contains(c.folders, f->root, &Folder::root)) return bad(std::format("duplicate folder {}", head));
            if (c.folders.size() == 1 << 16) die("too many folders");
            c.folders.push_back(std::move(*f));
        } else if (section == NONE) {
            return bad("line before the first section");
        } else if (section == HOSTS) {
            const size_t eq = line.find('=');
            if (eq == line.npos) return bad("expected: name = address");
            const auto name = trim(line.substr(0, eq)), at = trim(line.substr(eq + 1));
            if (std::ranges::contains(hosts, name, &Host::name)) return bad(std::format("duplicate host {}", name));
            const auto addr = parse_addr(at);
            if (!addr) return bad(std::format("expected an IPv4 address, not {}", at));
            hosts.emplace_back(name, *addr);
        } else {
            auto pat = Pat::parse(line);
            if (!pat) return bad(std::format("unsupported rule: {}", line));
            if (section == IGNORE && !std::exchange(pat->open, false)) return bad("[ignore] lines go without !");
            (section == IGNORE ? common : c.folders.back().rules).pats.push_back(std::move(*pat));
        }
    }

    const auto bad = [&](string_view why) { return std::unexpected(std::format("{}: {}", file, why)); };
    const auto own = std::ranges::find(hosts, me, &Host::name);
    if (own == hosts.end()) return bad(std::format("this machine, {}, is not in [hosts]", me));
    if (hosts.size() != 2) return bad("[hosts] should have exactly two machines for now");
    if (c.folders.empty()) return bad("no folders");
    const Host &peer = hosts[own == hosts.begin()];
    c.name = own->name;
    c.addr = own->addr;
    c.peer = peer.name;
    c.peer_addr = peer.addr;

    std::vector<std::string> taken;
    for (const Folder &f : c.folders) taken.push_back(f.root);
    taken.append_range(std::array{real(state_dir), real(versions_dir)});
    for (Folder &f : c.folders) {
        // Скорее всего, хотели «только это», а синхронизировалось бы всё.
        if (const auto &pats = f.rules.pats; !pats.empty() && pats[0].open && common.gate(pats[0].text, true) == Gate::open)
            return bad(std::format("[{}]: {} is synced anyway; to sync only what is named, start with !/*", show(f.name), pats[0].text));
        // Правила общие, затем свои; закрыты и другие папки внутри этой.
        f.rules.pats.insert_range(f.rules.pats.begin(), common.pats);
        for (const auto &path : taken)
            if (const auto in = below(f.root, path)) f.rules.apart.emplace_back(*in);
    }
    return c;
}

static std::expected<Buf, std::string> read_text(const std::string &file) {
    return read_file(file).transform_error([&](Err e) { return std::format("{}: {}", file, reason(e)); });
}

// Файл без последствий для работающей программы.
export Parsed draft_config(const std::string &file, string_view me) {
    return read_text(file).and_then([&](const Buf &text) { return parse(file, text.view(), me); });
}

// Последняя годная настройка, если уже была хоть одна.
export std::optional<Parsed> current_config(string_view me) {
    const auto path = state_dir + "/config";
    if (access(path.c_str(), F_OK) < 0) return {};
    return draft_config(path, me);
}

// Читает файл и, если он годен, запоминает его.
export Parsed load_config(const std::string &file, string_view me) {
    const auto text = read_text(file);
    if (!text) return std::unexpected(text.error());
    auto c = parse(file, text->view(), me);
    if (!c) return c;
    const auto path = state_dir + "/config", tmp = path + ".new";
    const auto fd = open_at(AT_FDCWD, tmp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (!fd || !write_all(*fd, text->view()) || fsync(*fd) || rename(tmp.c_str(), path.c_str())) return std::unexpected(std::format("{}: {}", path, reason(last_error())));
    return c;
}
