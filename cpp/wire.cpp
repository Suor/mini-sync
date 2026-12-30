// Сообщения протокола и очередь на отправку.
export module wire;
import std;
import sys;
import codec;
import index;

export constexpr string_view PROTOCOL = "mini-sync 2";

export namespace msg {
struct Hello {
    static constexpr u8 tag = 1;
    string_view protocol, name;
    Tail rest; // Meeting
};
struct Entries {
    static constexpr u8 tag = 2;
    Tail recs;
};
struct Synced {
    static constexpr u8 tag = 3;
    u64 seq;
};
struct Request {
    static constexpr u8 tag = 4;
    u32 token;
    u16 folder;
    Ver ver;
    string_view path;
    Tail hashes; // блоков, которые у просящего уже есть
};
struct Data {
    static constexpr u8 tag = 5;
    u32 token;
    u64 off;
    Tail body;
};
struct End {
    static constexpr u8 tag = 6;
    u32 token;
    u8 ok;
};
struct Content {
    static constexpr u8 tag = 7;
    u16 folder;
    Ver ver;
    string_view path;
    Tail body;
};
}
// Остаток приветствия, который разбирают, только если узнали пира.
export struct Meeting {
    u64 epoch, seen_epoch, seen_seq;
    Tail folders;
};

// Сообщение в конце очереди: длина встаёт на место в конце жизни.
export class Frame {
    Buf &out;
    size_t at;

public:
    template <class T> Frame(Buf &out, const T &m) : out(out), at(out.size()) {
        put(out, 0u);
        put(out, T::tag);
        put(out, m);
    }
    Frame(Frame &&) = delete;
    ~Frame() {
        if (at == NIL) return;
        const u32 len = u32(out.size() - at - 4);
        std::memcpy(&out[at], &len, sizeof len);
    }
    size_t size() const { return out.size() - at; }
    void cancel() {
        out.cut(at);
        at = NIL;
    }
};
export template <class T> void say(Buf &out, const T &m) { Frame(out, m); }
