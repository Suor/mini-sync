// Дерево всех папок в плоских массивах и его журнал на диске.
module main

enum State as u8 {
	absent // имя встретилось, но в индексе его нет
	live
	dead   // удалён; хранит версию удаления
	hidden // закрыт правилами на этой машине: не отправляется и не принимается
}

const nil_id = u32(0xffffffff)

struct Entry {
mut:
	// У симлинка size и mtime — длина и место цели в names; у удалённого mtime — время удаления.
	size     u64
	mtime    i64
	ino      u64
	seq      u64 // 0 — пир уже знает эту версию
	ver      [2]u32
	parent   u32
	next     u32 = nil_id
	child    u32 = nil_id
	name     u32
	wd       i32 = -1
	need     u32 // номер в needs плюс один
	mode     u16
	name_len u8
	kind     Kind
	state    State
	seen     bool
	dirty    bool
	hot      bool // уже отправлен без паузы, следующая правка ждёт тишины
}

// Запись в том виде, в каком она идёт по сети и в журнал.
struct Rec {
	folder u16
	state  State
	m      Meta
	ver    [2]u32
	seq    u64
	path   string
	target string
}

// Папки — первые записи, их номера совпадают с номерами в Config.
struct Index {
mut:
	ents     []Entry
	names    []u8
	table    []u32
	last_seq u64
	path_buf []u8
}

fn new_index() Index {
	return Index{
		ents:     growing[Entry](1024)
		names:    growing[u8](16 << 10)
		path_buf: growing[u8](4096)
	}
}

// Указатель живёт до следующего intern.
@[inline]
fn (x &Index) at(id u32) &Entry {
	return unsafe { &x.ents[id] }
}

// Есть ли такое хоть в одном имени: куда быстрее, чем спрашивать каждое.
fn (x &Index) names_have(part string) bool {
	return C.memmem(x.names.data, uint(x.names.len), part.str, uint(part.len)) != unsafe { nil }
}

@[inline]
fn (x &Index) name_of(id u32) string {
	e := x.at(id)
	return view(unsafe { &u8(x.names.data) + e.name }, e.name_len)
}

fn (x &Index) target_of(id u32) string {
	e := x.at(id)
	if e.kind != .link || e.state != .live {
		return ''
	}
	return view(unsafe { &u8(x.names.data) + e.mtime }, int(e.size))
}

fn (mut x Index) push(parent u32, name string) u32 {
	id := u32(x.ents.len)
	x.ents << Entry{
		parent:   parent
		name:     u32(x.names.len)
		name_len: u8(name.len)
	}
	put(mut x.names, name)
	return id
}

fn (mut x Index) add_root() {
	id := x.push(u32(x.ents.len), '')
	x.ents[id].kind = .dir
	x.ents[id].state = .live
}

@[direct_array_access]
fn (x &Index) slot(parent u32, name string) int {
	mask := x.table.len - 1
	mut i := int(xxh64(name, parent) & u64(mask))
	for {
		id := x.table[i]
		if id == nil_id || (x.ents[id].parent == parent && x.name_of(id) == name) {
			break
		}
		i = (i + 1) & mask
	}
	return i
}

// nil_id, если такого имени ещё не встречалось.
fn (x &Index) find_child(parent u32, name string) u32 {
	return if x.table.len == 0 { nil_id } else { x.table[x.slot(parent, name)] }
}

fn (mut x Index) intern(parent u32, name string) u32 {
	if x.ents.len * 2 >= x.table.len {
		n := if x.table.len == 0 { 1024 } else { x.table.len * 2 }
		unsafe { x.table.free() }
		x.table = []u32{len: n, init: nil_id}
		for i, e in x.ents {
			if e.parent != u32(i) {
				x.table[x.slot(e.parent, x.name_of(u32(i)))] = u32(i)
			}
		}
	}
	s := x.slot(parent, name)
	if x.table[s] != nil_id {
		return x.table[s]
	}
	id := x.push(parent, name)
	x.table[s] = id
	x.ents[id].next = x.ents[parent].child
	x.ents[parent].child = id
	return id
}

fn (mut x Index) intern_path(root u32, path string) u32 {
	mut id := root
	mut at := 0
	for {
		name := next_part(path, mut at, `/`) or { break }
		id = x.intern(id, name)
	}
	return id
}

fn (x &Index) root_of(start u32) u32 {
	mut id := start
	for x.at(id).parent != id {
		id = x.at(id).parent
	}
	return id
}

// Путь от корня папки.
fn (x &Index) put_path(mut out []u8, id u32) {
	p := x.at(id).parent
	if p == id {
		return
	}
	x.put_path(mut out, p)
	if x.at(p).parent != p {
		out << `/`
	}
	put(mut out, x.name_of(id))
}

// Живёт до следующего вызова.
fn (mut x Index) path_of(id u32) string {
	x.path_buf.clear()
	x.put_path(mut x.path_buf, id)
	return bytes_of(x.path_buf)
}

fn (mut x Index) set(id u32, state State, m Meta, target string) {
	mut e := x.at(id)
	e.state = state
	e.kind = m.kind
	e.mode = m.mode
	e.size = m.size
	e.mtime = m.mtime
	e.ino = m.ino
	if m.kind == .link && state == .live {
		e.size = u64(target.len)
		e.mtime = x.names.len
		put(mut x.names, target)
	}
}

// То же, что вернёт sys_stat, если файл на диске не трогали.
fn (x &Index) meta_of(id u32) Meta {
	e := x.at(id)
	link := e.kind == .link && e.state != .dead
	return Meta{
		size:  if link { 0 } else { e.size }
		mtime: if link { 0 } else { e.mtime }
		ino:   if e.kind == .file { e.ino } else { 0 }
		mode:  e.mode & ~(swapped | touched)
		kind:  e.kind
	}
}

fn put_ver(mut out []u8, v [2]u32) {
	put32(mut out, v[0])
	put32(mut out, v[1])
}

fn (x &Index) encode(mut out []u8, id u32) {
	e := x.at(id)
	m := x.meta_of(id)
	put16(mut out, u16(x.root_of(id)))
	out << u8(e.state)
	out << u8(e.kind)
	put16(mut out, e.mode & ~touched)
	put64(mut out, m.size)
	put64(mut out, u64(m.mtime))
	put_ver(mut out, e.ver)
	put64(mut out, e.seq)
	// Длина пути известна только после него.
	at := out.len
	put16(mut out, 0)
	x.put_path(mut out, id)
	n := out.len - at - 2
	out[at] = u8(n)
	out[at + 1] = u8(n >> 8)
	put_text(mut out, x.target_of(id))
}

fn (mut c Cur) ver() [2]u32 {
	a := c.u32()
	b := c.u32()
	return [a, b]!
}

fn (mut c Cur) rec() Rec {
	folder := c.u16()
	state := c.u8()
	kind := c.u8()
	mode := c.u16()
	size := c.u64()
	mtime := i64(c.u64())
	ver := c.ver()
	seq := c.u64()
	path := c.text()
	target := c.text()
	return Rec{
		folder: folder
		state:  unsafe { State(state) }
		m:      Meta{
			size:  size
			mtime: mtime
			mode:  mode
			kind:  unsafe { Kind(kind) }
		}
		ver:    ver
		seq:    seq
		path:   path
		target: target
	}
}

// ---- Журнал ----
// Без fsync: порядок с переименованиями файлов держит сама ФС, она у них общая.

const magic = 'mini-sync journal 1\n'
const tombstone = 30 * 86400 * second

struct Journal {
mut:
	path       string
	fd         int  = -1
	buf        []u8 = growing[u8](4096)
	size       i64
	base       i64 // размер после последнего сжатия
	epoch      u64
	peer_epoch u64 // чей индекс и до какого номера уже применён
	peer_seq   u64
	rules_hash u64 // хеш папок и правил, при которых он применялся
	boot       u64 // загрузка системы, при которой журнал пишется
}

fn (mut j Journal) open_rec(kind u8) int {
	at := j.buf.len
	put64(mut j.buf, 0)
	j.buf << kind
	return at
}

fn (mut j Journal) close_rec(at int) {
	sum := xxh64(tail(j.buf, at + 8), 0)
	set32(mut j.buf, at, u32(j.buf.len - at - 8))
	set32(mut j.buf, at + 4, u32(sum))
}

fn (mut j Journal) entry(x &Index, id u32) {
	at := j.open_rec(`E`)
	x.encode(mut j.buf, id)
	put64(mut j.buf, x.at(id).ino)
	j.close_rec(at)
}

fn (mut j Journal) pair(kind u8, a u64, b u64) {
	at := j.open_rec(kind)
	put64(mut j.buf, a)
	put64(mut j.buf, b)
	j.close_rec(at)
}

fn (mut j Journal) head() {
	at := j.open_rec(`H`)
	put64(mut j.buf, j.epoch)
	put64(mut j.buf, j.rules_hash)
	put64(mut j.buf, j.boot)
	j.close_rec(at)
}

fn (mut j Journal) mark() {
	j.pair(`S`, j.peer_epoch, j.peer_seq)
}

fn (mut j Journal) set_seen(of u64, seq u64) {
	if of == j.peer_epoch && seq == j.peer_seq {
		return
	}
	j.peer_epoch = of
	j.peer_seq = seq
	j.mark()
}

// При других папках или правилах индекс пира нужен заново: пропущенное раньше не хранится.
fn (mut j Journal) set_rules_hash(h u64) {
	if h == j.rules_hash {
		return
	}
	j.rules_hash = h
	j.head()
	j.set_seen(0, 0)
}

fn (mut j Journal) save() {
	if j.buf.len == 0 {
		return
	}
	// Дальше индекс разошёлся бы с диском.
	if sys_write(j.fd, bytes_of(j.buf)) < 0 {
		die('cannot write the journal')
	}
	j.size += j.buf.len
	j.buf.clear()
}

// acked — до какого номера наш индекс применил пир: старые удаления, о которых он знает, не нужны.
fn (mut j Journal) compact(x &Index, folders []Folder, acked u64) {
	tmp := '${j.path}.new'
	sys_unlink(cwd, tmp)
	if j.fd >= 0 {
		sys_close(j.fd)
	}
	fd := sys_append(tmp)
	if fd < 0 {
		die('cannot create the journal')
	}
	j.fd = int(fd)
	j.buf.clear()
	j.size = 0
	put(mut j.buf, magic)
	j.head()
	j.mark()
	for f in folders {
		at := j.open_rec(`F`)
		put(mut j.buf, f.name)
		j.close_rec(at)
	}
	old := sys_now() - tombstone
	for i in folders.len .. x.ents.len {
		e := x.at(u32(i))
		forget := e.state == .dead && e.mtime < old && e.seq <= acked
		if (e.ver[0] != 0 || e.ver[1] != 0) && !forget {
			j.entry(x, u32(i))
		}
		if j.buf.len > 1 << 20 {
			j.save()
		}
	}
	j.save()
	// Имена всего, что в журнале, должны попасть на диск раньше него: иначе после обрыва пропажа сошла бы за удаление.
	if sys_syncfs(j.fd) < 0 || sys_rename(cwd, tmp, cwd, j.path, 0) < 0 {
		die('cannot write the journal')
	}
	unsafe { tmp.free() }
	j.base = j.size
}

fn (j &Journal) bloated() bool {
	return j.size > j.base * 2 + (16 << 20)
}

fn (mut j Journal) open(mut x Index, folders []Folder) {
	mut data := growing[u8](65536)
	defer {
		unsafe { data.free() }
	}
	read_file('/proc/sys/kernel/random/boot_id', mut data)
	j.boot = xxh64(bytes_of(data), 0)
	data.clear()
	read_file(j.path, mut data)
	text := bytes_of(data)
	mut written := u64(0)
	// Номера папок в журнале — от того запуска, который его писал.
	mut map_ := growing[int](16)
	defer {
		unsafe { map_.free() }
	}
	mut live := i64(0)
	mut c := cur(cut(text, if text.starts_with(magic) { magic.len } else { text.len }, text.len))
	mut torn := false
	for c.left() > 0 {
		len := c.u32()
		sum := c.u32()
		body := c.get(len)
		if c.bad || len == 0 || u32(xxh64(body, 0)) != sum {
			torn = true
			break
		}
		mut b := cur(cut(body, 1, body.len))
		match body[0] {
			`H` {
				j.epoch = b.u64()
				j.rules_hash = b.u64()
				written = if b.left() > 0 { b.u64() } else { 0 }
			}
			`S` {
				j.peer_epoch = b.u64()
				j.peer_seq = b.u64()
			}
			`F` {
				map_ << folder_named(folders, cut(body, 1, body.len))
			}
			else {
				r := b.rec()
				if r.seq > x.last_seq {
					x.last_seq = r.seq
				}
				root := map_[r.folder]
				if root >= 0 {
					id := x.intern_path(u32(root), r.path)
					if x.at(id).state == .absent {
						live += body.len
					}
					x.set(id, r.state, r.m, r.target)
					mut e := x.at(id)
					// Журнал прежних версий кончается раньше.
					if b.left() > 0 {
						e.ino = b.u64()
					}
					e.ver = r.ver
					e.seq = r.seq
				}
			}
		}
	}
	j.size = data.len
	j.base = data.len
	mut same := map_.len == folders.len
	for i, r in map_ {
		if r != i {
			same = false
		}
	}
	// Обрыв питания мог забрать хвост журнала: номера пошли бы заново, а пир такие уже видел.
	if written != j.boot {
		j.epoch = u64(sys_now())
	}
	// Номера папок и обрыв в хвосте чинит перезапись, дописывать поверх нельзя.
	if torn || !same || live * 2 < data.len {
		j.compact(x, folders, 0)
		return
	}
	fd := sys_append(j.path)
	if fd < 0 {
		die('cannot open the journal')
	}
	j.fd = int(fd)
	if written != j.boot {
		j.head()
	}
}
