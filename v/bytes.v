// Виды на байты, чтение и запись little-endian, XXH64.
module main

// Вид на чужие байты без копии: живёт, пока их буфер не вырос. Освобождать его нельзя.
@[inline]
fn view(p &u8, n int) string {
	return unsafe {
		string{
			str: p
			len: n
		}
	}
}

@[inline]
fn cut(s string, from int, to int) string {
	return view(unsafe { s.str + from }, to - from)
}

fn trim(s string) string {
	mut a, mut b := 0, s.len
	for a < b && s[a].is_space() {
		a++
	}
	for b > a && s[b - 1].is_space() {
		b--
	}
	return cut(s, a, b)
}

// Следующая часть s до sep, начиная с at; у пустой строки часть одна, пустая.
fn next_part(s string, mut at &int, sep u8) ?string {
	from := *at
	if from > s.len {
		return none
	}
	mut end := from
	for end < s.len && s[end] != sep {
		end++
	}
	unsafe {
		*at = end + 1
	}
	return cut(s, from, end)
}

// Буфер, который при росте сразу отдаёт старое место: срезов `[a..b]` от него брать нельзя.
fn growing[T](cap int) []T {
	mut b := []T{cap: cap}
	unsafe { b.flags |= .noslices }
	return b
}

// Пустому и большому возвращает начальный размер.
fn give_back[T](mut b []T) {
	if b.len == 0 && b.cap * int(sizeof(T)) > 4096 {
		unsafe { b.free() }
		b = growing[T](16)
	}
}

@[inline]
fn bytes_of(b []u8) string {
	return view(b.data, b.len)
}

@[inline]
fn tail(b []u8, from int) string {
	return view(unsafe { &u8(b.data) + from }, b.len - from)
}

@[inline]
fn put(mut out []u8, s string) {
	unsafe { out.push_many(s.str, s.len) }
}

@[inline]
fn put16(mut out []u8, v u16) {
	unsafe { out.push_many(&v, 2) }
}

@[inline]
fn put32(mut out []u8, v u32) {
	unsafe { out.push_many(&v, 4) }
}

@[inline]
fn put64(mut out []u8, v u64) {
	unsafe { out.push_many(&v, 8) }
}

fn put_text(mut out []u8, s string) {
	put16(mut out, u16(s.len))
	put(mut out, s)
}

fn put_int(mut out []u8, v i64) {
	mut b := [24]u8{}
	mut i := b.len
	mut n := if v < 0 { u64(-v) } else { u64(v) }
	for {
		i--
		b[i] = u8(`0` + n % 10)
		n /= 10
		if n == 0 {
			break
		}
	}
	if v < 0 {
		i--
		b[i] = `-`
	}
	unsafe { out.push_many(&b[i], b.len - i) }
}

fn set32(mut out []u8, at int, v u32) {
	unsafe { C.memcpy(&u8(out.data) + at, &v, 4) }
}

struct Cur {
	p &u8 = unsafe { nil }
	n int
mut:
	at  int
	bad bool
}

fn cur(s string) Cur {
	return Cur{
		p: s.str
		n: s.len
	}
}

@[inline]
fn (c &Cur) left() int {
	return c.n - c.at
}

// Нехватка байтов не прерывает разбор, а ставит bad.
fn (mut c Cur) get(n i64) string {
	if n > c.left() {
		c.bad = true
		c.at = c.n
		return ''
	}
	c.at += int(n)
	return view(unsafe { c.p + c.at - int(n) }, int(n))
}

@[inline]
fn (mut c Cur) num(p voidptr, n int) {
	if n > c.left() {
		c.bad = true
		return
	}
	unsafe { C.memcpy(p, c.p + c.at, n) }
	c.at += n
}

fn (mut c Cur) u8() u8 {
	mut v := u8(0)
	c.num(&v, 1)
	return v
}

fn (mut c Cur) u16() u16 {
	mut v := u16(0)
	c.num(&v, 2)
	return v
}

fn (mut c Cur) u32() u32 {
	mut v := u32(0)
	c.num(&v, 4)
	return v
}

fn (mut c Cur) u64() u64 {
	mut v := u64(0)
	c.num(&v, 8)
	return v
}

fn (mut c Cur) text() string {
	return c.get(c.u16())
}

const p1 = u64(0x9E3779B185EBCA87)
const p2 = u64(0xC2B2AE3D27D4EB4F)
const p3 = u64(0x165667B19E3779F9)
const p4 = u64(0x85EBCA77C2B2AE63)
const p5 = u64(0x27D4EB2F165667C5)

@[inline]
fn rotl(v u64, n int) u64 {
	return (v << n) | (v >> (64 - n))
}

@[inline]
fn word(p &u8) u64 {
	mut v := u64(0)
	unsafe { C.memcpy(&v, p, 8) }
	return v
}

@[inline]
fn xx_round(acc u64, w u64) u64 {
	return rotl(acc + w * p2, 31) * p1
}

@[inline]
fn xx_merge(h u64, v u64) u64 {
	return (h ^ xx_round(0, v)) * p1 + p4
}

@[direct_array_access]
fn xxh64(s string, seed u64) u64 {
	mut i := 0
	mut h := seed + p5
	if s.len >= 32 {
		mut a := seed + p1 + p2
		mut b := seed + p2
		mut c := seed
		mut d := seed - p1
		for i + 32 <= s.len {
			p := unsafe { s.str + i }
			unsafe {
				a = xx_round(a, word(p))
				b = xx_round(b, word(p + 8))
				c = xx_round(c, word(p + 16))
				d = xx_round(d, word(p + 24))
			}
			i += 32
		}
		h = rotl(a, 1) + rotl(b, 7) + rotl(c, 12) + rotl(d, 18)
		h = xx_merge(xx_merge(xx_merge(xx_merge(h, a), b), c), d)
	}
	h += u64(s.len)
	for i + 8 <= s.len {
		h = rotl(h ^ xx_round(0, word(unsafe { s.str + i })), 27) * p1 + p4
		i += 8
	}
	if i + 4 <= s.len {
		mut w := u32(0)
		unsafe { C.memcpy(&w, s.str + i, 4) }
		h = rotl(h ^ (u64(w) * p1), 23) * p2 + p3
		i += 4
	}
	for i < s.len {
		h = rotl(h ^ (u64(s[i]) * p5), 11) * p1
		i++
	}
	h = (h ^ (h >> 33)) * p2
	h = (h ^ (h >> 29)) * p3
	return h ^ (h >> 32)
}
