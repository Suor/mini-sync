// Чтение и запись little-endian и XXH64.
import std;
import binary;

struct Cur { b: const u8[:], at: i64 = 0, bad: bool = false }

fn left(c: Cur&) -> i64 { c.b.len - c.at }

fn get(c: Cur&, n: i64) -> const u8[:] {
    if n > left(c) {
        c.bad = true;
        c.at = c.b.len;
        return c.b[..0];
    }
    c.at += n;
    return c.b[c.at - n..c.at];
}
fn get8(c: Cur&) -> u8 {
    let v, ok = binary::read_u8(c.b, c.at);
    if ok { c.at += 1; } else { c.bad = true; }
    v
}
fn get16(c: Cur&) -> u16 {
    let v, ok = binary::read_u16le(c.b, c.at);
    if ok { c.at += 2; } else { c.bad = true; }
    v
}
fn get32(c: Cur&) -> u32 {
    let v, ok = binary::read_u32le(c.b, c.at);
    if ok { c.at += 4; } else { c.bad = true; }
    v
}
fn get64(c: Cur&) -> u64 {
    let v, ok = binary::read_u64le(c.b, c.at);
    if ok { c.at += 8; } else { c.bad = true; }
    v
}
fn get_text(c: Cur&) -> const u8[:] { get(c, get16(c)) }

fn put16(out: u8[>..]&, v: u16) { binary::write_u16le(out, v); }
fn put32(out: u8[>..]&, v: u32) { binary::write_u32le(out, v); }
fn put64(out: u8[>..]&, v: u64) { binary::write_u64le(out, v); }
fn put_text(out: u8[>..]&, s: const u8[:]) {
    put16(out, s.len as! u16);
    out.append(s);
}
fn set32(out: u8[>..]&, at: i64, v: i64) {
    for i in 4 { out[at + i] = (v >> (i * 8)) as! u8; }
}

const P1: u64 = 0x9E3779B185EBCA87;
const P2: u64 = 0xC2B2AE3D27D4EB4F;
const P3: u64 = 0x165667B19E3779F9;
const P4: u64 = 0x85EBCA77C2B2AE63;
const P5: u64 = 0x27D4EB2F165667C5;

// Сборка из байтов: gcc сводит её к одной загрузке.
fn word(s: const u8[:], at: i64) -> u64 {
    let b = s[at..at + 8];
    let lo = b[0] | (b[1] as u64) << 8 | (b[2] as u64) << 16 | (b[3] as u64) << 24;
    lo | (b[4] as u64) << 32 | (b[5] as u64) << 40 | (b[6] as u64) << 48 | (b[7] as u64) << 56
}
fn xx_round(acc: u64, w: u64) -> u64 { rotl(acc + w * P2, 31) * P1 }
fn xx_merge(h: u64, v: u64) -> u64 { (h ^ xx_round(0, v)) * P1 + P4 }

fn xxh64(s: const u8[:], seed: u64) -> u64 {
    var i = 0;
    var h = seed + P5;
    if s.len >= 32 {
        var a = seed + P1 + P2;
        var b = seed + P2;
        var c = seed;
        var d = seed - P1;
        while i + 32 <= s.len {
            a = xx_round(a, word(s, i));
            b = xx_round(b, word(s, i + 8));
            c = xx_round(c, word(s, i + 16));
            d = xx_round(d, word(s, i + 24));
            i += 32;
        }
        h = rotl(a, 1) + rotl(b, 7) + rotl(c, 12) + rotl(d, 18);
        h = xx_merge(xx_merge(xx_merge(xx_merge(h, a), b), c), d);
    }
    h += s.len as! u64;
    while i + 8 <= s.len {
        h = rotl(h ^ xx_round(0, word(s, i)), 27) * P1 + P4;
        i += 8;
    }
    if i + 4 <= s.len {
        let w, _ = binary::read_u32le(s, i);
        h = rotl(h ^ (w * P1), 23) * P2 + P3;
        i += 4;
    }
    while i < s.len {
        h = rotl(h ^ (s[i] * P5), 11) * P1;
        i += 1;
    }
    h = (h ^ (h >> 33)) * P2;
    h = (h ^ (h >> 29)) * P3;
    h ^ (h >> 32)
}
