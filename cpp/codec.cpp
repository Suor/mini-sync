// Двоичный вид структур — сети и журнала: поля подряд в порядке объявления, строки с длиной впереди.
export module codec;
import std;
import sys;

// Всё до конца сообщения; только последним полем.
export struct Tail : string_view {
    constexpr Tail(string_view s = {}) : string_view(s) {}
    Tail(const std::string &s) : string_view(s) {}
};

template <class T> consteval auto fields() {
    return std::define_static_array(std::meta::nonstatic_data_members_of(^^T, std::meta::access_context::unchecked())
                                    | std::views::filter([](std::meta::info f) { return std::meta::annotations_of_with_type(f, ^^Local).empty(); }));
}

export template <class T> void put(Buf &out, const T &v) {
    if constexpr (std::same_as<T, Tail>) {
        out.append(v);
    } else if constexpr (std::same_as<T, string_view>) {
        put(out, u16(v.size()));
        out.append(v);
    } else if constexpr (std::is_class_v<T>) {
        template for (constexpr auto f : fields<T>()) put(out, v.[:f:]);
    } else {
        std::memcpy(out.room(sizeof v), &v, sizeof v);
        out.grow(sizeof v);
    }
}

// Читает то, что записал put. Нехватка обнуляет недостающее и ставит bad.
export struct Reader {
    string_view rest;
    bool bad = false;

    string_view take(size_t n) {
        if (n > rest.size()) {
            bad = true;
            rest = {};
            n = 0;
        }
        const auto out = rest.substr(0, n);
        rest.remove_prefix(n);
        return out;
    }
    template <class T> void read(T &v) {
        if constexpr (std::same_as<T, Tail>) {
            v = take(rest.size());
        } else if constexpr (std::same_as<T, string_view>) {
            v = take(get<u16>());
        } else if constexpr (std::is_class_v<T>) {
            template for (constexpr auto f : fields<T>()) read(v.[:f:]);
        } else if (const auto from = take(sizeof v); !from.empty()) {
            std::memcpy(&v, from.data(), sizeof v);
        }
    }
    template <class T> T get() {
        T v{};
        read(v);
        return v;
    }
};
