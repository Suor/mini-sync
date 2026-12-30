// Соединение с пиром: приветствие, индекс, запросы файлов.
module main

import math { min }

// Очередь на отправку держится короткой, чтобы правка не ждала большой файл.
const out_high = 256 << 10
const chunk = 256 << 10
// Сколько мелкого содержимого уходит вслед за объявлением, не дожидаясь запроса: на далёкой связи он стоит дороже.
const push_max = 256 << 10
const protocol = 'mini-sync 2'

enum Msg as u8 {
	hello = 1
	entries
	synced
	request
	data
	end
	content
}

struct Peer {
mut:
	fd        int = -1
	connected bool
	incoming  bool
	epoch     u64
	// Сколько первых в changed легло туда при соединении и последний seq на тот момент.
	first      int
	since      u64
	full       bool
	acked      u64
	sent_seq   u64 // номер последнего SYNCED плюс один
	has_synced bool
	synced     u64
}

struct Serve {
	token  u32
	hashes int
	count  int
mut:
	id  u32 = nil_id
	m   Meta
	fd  int = -1
	off i64
}

struct Net {
mut:
	peer         Peer
	peer_map     []int = growing[int](16) // номер папки у пира → у нас, -1 — такой нет
	inb          []u8 // до in_head разобрано, дальше принятое
	in_head      int
	outb         []u8 = growing[u8](4096)
	out_head     int
	serves       []Serve = growing[Serve](16)
	serve_head   int
	serve_hashes []u64 = growing[u64](16)
	pushed       []u32 = growing[u32](64)
	budget       i64
	push_left    int
}

fn (mut a App) frame(kind Msg) int {
	at := a.outb.len
	put32(mut a.outb, 0)
	a.outb << u8(kind)
	return at
}

fn (mut a App) end_frame(at int) {
	set32(mut a.outb, at, u32(a.outb.len - at - 4))
}

@[inline]
fn (a &App) queued() int {
	return a.outb.len - a.out_head
}

fn (mut a App) greet() {
	a.peer.connected = true
	at := a.frame(.hello)
	put_text(mut a.outb, protocol)
	put_text(mut a.outb, a.cfg.us.name)
	put64(mut a.outb, a.j.epoch)
	put64(mut a.outb, a.j.peer_epoch)
	put64(mut a.outb, a.j.peer_seq)
	for d in a.cfg.folders {
		put_text(mut a.outb, d.name)
	}
	a.end_frame(at)
}

// keep: принятое ещё годится.
fn (mut a App) disconnect(e i64, keep bool) {
	if !keep {
		a.drop_partial()
	}
	if a.peer.fd < 0 {
		return
	}
	if a.greeted {
		a.name_buf.clear()
		put(mut a.name_buf, 'peer disconnected: ')
		put_error(mut a.name_buf, e)
		say(bytes_of(a.name_buf))
	}
	sys_close(a.peer.fd)
	for i in a.serve_head .. a.serves.len {
		if a.serves[i].fd >= 0 {
			sys_close(a.serves[i].fd)
		}
	}
	a.peer = Peer{}
	a.greeted = false
	a.peer_map.clear()
	a.inb.clear()
	a.in_head = 0
	a.outb.clear()
	a.out_head = 0
	a.clear_serves()
	a.changed.clear()
	a.changed_head = 0
	a.reset_needs(keep)
	a.j.save()
}

fn (mut a App) clear_serves() {
	a.serves.clear()
	a.serve_hashes.clear()
	a.serve_head = 0
}

fn (mut a App) receive_all() i64 {
	mut total := i64(0)
	mut end := i64(0)
	for total < 4 << 20 && end == 0 {
		if a.inb.cap == 0 {
			a.inb = growing[u8](chunk)
		}
		// Начало недочитанного двигается редко: копировать его при каждом чтении заметно.
		if a.in_head > 2 * chunk {
			drop_front(mut a.inb, a.in_head)
			a.in_head = 0
		}
		a.inb.ensure_cap(a.inb.len + chunk)
		n := sys_recv(a.peer.fd, unsafe { &u8(a.inb.data) + a.inb.len }, chunk)
		if n == eagain {
			break
		}
		if n > 0 {
			unsafe { a.inb.grow_len(int(n)) }
			total += n
		} else {
			end = if n == 0 { e_closed } else { n }
		}
		mut c := cur(tail(a.inb, a.in_head))
		mut at := 0
		for c.left() >= 4 {
			size := c.u32()
			if size == 0 || size > 256 << 20 {
				return e_torn
			}
			if size > c.left() {
				break
			}
			mut body := cur(c.get(size))
			e := a.message(body.u8(), mut body)
			if e < 0 {
				return e
			}
			at = c.at
		}
		a.in_head += at
		if a.in_head == a.inb.len {
			a.inb.clear()
			a.in_head = 0
		}
	}
	if a.inb.len == 0 && a.inb.cap > 1 << 20 {
		unsafe { a.inb.free() }
	}
	return end
}

fn drop_front(mut b []u8, n int) {
	if n > 0 {
		unsafe { C.memmove(b.data, &u8(b.data) + n, b.len - n) }
		b.trim(b.len - n)
	}
}

fn (mut a App) on_hello(mut c Cur) i64 {
	if c.text() != protocol || c.text() != a.cfg.peer.name {
		return e_wrong
	}
	a.peer.epoch = c.u64()
	a.peer.full = c.u64() != a.j.epoch
	acked := c.u64()
	a.peer.acked = if a.peer.full { 0 } else { acked }
	for c.left() > 0 {
		a.peer_map << folder_named(a.cfg.folders, c.text())
	}
	a.queue_index()
	a.peer.sent_seq = 0
	a.push_left = push_max
	a.greeted = true
	say('peer connected')
	if a.j.bloated() {
		a.j.compact(&a.x, a.cfg.folders, a.peer.acked)
	}
	return if c.bad { e_torn } else { 0 }
}

fn (a &App) folder_here(theirs u16) int {
	return if theirs < a.peer_map.len { a.peer_map[theirs] } else { -1 }
}

fn (mut a App) on_request(mut c Cur) {
	token := c.u32()
	f := a.folder_here(c.u16())
	ver := c.ver()
	p := c.text()
	mut s := Serve{
		token:  token
		hashes: a.serve_hashes.len
		count:  c.left() / 8
	}
	hashes := c.get(s.count * 8)
	unsafe { a.serve_hashes.push_many(hashes.str, s.count) }
	if f >= 0 && fits(p) {
		id := a.x.intern_path(u32(f), p)
		e := a.x.at(id)
		if e.ver == ver && e.kind == .file {
			s.id = id
			s.m = a.x.meta_of(id)
		}
	}
	a.serves << s
}

fn (mut a App) message(kind u8, mut c Cur) i64 {
	if (kind == u8(Msg.hello)) == a.greeted {
		return e_wrong
	}
	if kind == 0 || kind > u8(Msg.content) {
		return e_torn
	}
	msg := unsafe { Msg(kind) }
	match msg {
		.hello {
			return a.on_hello(mut c)
		}
		.entries {
			for c.left() > 0 {
				r := c.rec()
				if c.bad {
					return e_torn
				}
				f := a.folder_here(r.folder)
				if f >= 0 {
					a.receive(r, u32(f))
				}
			}
			a.peer.has_synced = false
			a.j.save()
		}
		.synced {
			a.peer.synced = c.u64()
			a.peer.has_synced = true
		}
		.request {
			a.on_request(mut c)
		}
		.content {
			f := a.folder_here(c.u16())
			ver := c.ver()
			p := c.text()
			if !c.bad && f >= 0 && fits(p) {
				a.on_content(a.x.intern_path(u32(f), p), ver, c.get(c.left()))
			}
		}
		.data, .end {
			token := c.u32()
			if token >= u32(a.needs.len) {
				return e_torn
			}
			n := int(token)
			r := if msg == .data {
				off := i64(c.u64())
				a.on_data(n, off, c.get(c.left()))
			} else {
				a.on_end(n, c.u8() == 1)
			}
			if r < 0 {
				a.fail(n, r)
				if msg == .data {
					a.need(n).st = .broken
				}
				a.drop_temp()
			}
		}
	}
	return if c.bad { e_torn } else { 0 }
}

fn (mut a App) feed_entry(id u32) bool {
	e := a.x.at(id)
	if e.state !in [.live, .dead] || (!a.peer.full && e.seq <= a.peer.acked) {
		return false
	}
	a.x.encode(mut a.outb, id)
	return true
}

// Дописывает к outb содержимое файла; сколько прочиталось.
fn (mut a App) load(fd int, size int, off i64) i64 {
	at := a.outb.len
	unsafe { a.outb.grow_len(size) }
	return sys_pread(fd, unsafe { &u8(a.outb.data) + at }, size, off)
}

// Содержимое без запроса; не вышло — его запросят.
fn (mut a App) push(id u32) {
	fd := a.open_same(id)
	if fd < 0 {
		return
	}
	defer {
		sys_close(int(fd))
	}
	e := a.x.at(id)
	at := a.frame(.content)
	put16(mut a.outb, u16(a.x.root_of(id)))
	put_ver(mut a.outb, e.ver)
	put_text(mut a.outb, a.x.path_of(id))
	size := int(e.size)
	mut m := Meta{}
	if a.load(int(fd), size, 0) == size && sys_fstat(int(fd), &m) == 0 && m == a.x.meta_of(id) {
		a.end_frame(at)
	} else {
		a.outb.trim(at)
	}
}

struct Queued {
	turn u64
	id   u32
}

// Папки, удаления и принятое от пира — по номеру; своё — как менялось, иначе ссылка в .git обгонит свои объекты.
fn (mut a App) queue_index() {
	mut queue := []Queued{}
	for id in u32(a.cfg.folders.len) .. u32(a.x.ents.len) {
		e := a.x.at(id)
		if a.peer.full || e.seq > a.peer.acked {
			ours := e.seq != 0 && e.state == .live && e.kind != .dir
			queue << Queued{if ours { u64(1) << 63 | e.seq } else { u64(id) }, id}
		}
	}
	queue.sort(a.turn < b.turn)
	a.changed.clear()
	a.changed_head = 0
	for q in queue {
		a.changed << q.id
	}
	unsafe { queue.free() }
	a.peer.first = a.changed.len
	a.peer.since = a.x.last_seq
}

fn (a &App) index_left() bool {
	return a.changed_head < a.changed.len
}

// Наполняет исходящий буфер: сначала индекс, затем файлы по запросам.
fn (mut a App) feed() {
	for a.queued() < out_high && a.index_left() {
		a.pushed.clear()
		at := a.frame(.entries)
		for a.outb.len - at < 64 << 10 && a.index_left() {
			id := a.changed[a.changed_head]
			first := a.changed_head < a.peer.first
			a.changed_head++
			// Изменённая уже после соединения стоит в очереди ещё раз, дальше.
			if first && a.x.at(id).seq > a.peer.since {
				continue
			}
			if !a.feed_entry(id) || (first && a.peer.full) {
				continue
			}
			e := a.x.at(id)
			if e.state != .live || e.kind != .file || e.size > block {
				continue
			}
			// Больше batch файлов получатель без запроса не примет.
			cost := int(e.size) + push_max / batch
			if cost > a.push_left {
				continue
			}
			a.push_left -= cost
			a.pushed << id
		}
		a.end_frame(at)
		for id in a.pushed {
			a.push(id)
		}
	}
	if !a.index_left() {
		a.changed.clear()
		a.changed_head = 0
		a.peer.first = 0
		if a.peer.sent_seq != a.x.last_seq + 1 {
			a.peer.sent_seq = a.x.last_seq + 1
			at := a.frame(.synced)
			put64(mut a.outb, a.x.last_seq)
			a.end_frame(at)
			a.push_left = push_max
		}
	}
	// Совпавшие блоки ничего не добавляют в буфер, поэтому прочитанное ограничено отдельно.
	a.budget = 32 << 20
	for a.serve_head < a.serves.len && a.queued() < out_high && a.budget > 0 {
		mut s := unsafe { &a.serves[a.serve_head] }
		r := a.serve(mut s)
		if r == 0 {
			break
		}
		if s.fd >= 0 {
			sys_close(s.fd)
		}
		s.fd = -1
		at := a.frame(.end)
		put32(mut a.outb, s.token)
		a.outb << u8(r > 0)
		a.end_frame(at)
		a.serve_head++
	}
	if a.serve_head == a.serves.len && a.serve_head > 0 {
		a.clear_serves()
	}
	a.drop_dir()
}

// Шлёт очередные блоки файла: 1 — кончился, 0 — буфер полон, меньше нуля — ошибка.
fn (mut a App) serve(mut s Serve) i64 {
	if s.id == nil_id {
		return e_changed
	}
	if s.fd < 0 {
		fd := a.open_same(s.id)
		if fd < 0 {
			return fd
		}
		s.fd = int(fd)
	}
	size := i64(s.m.size)
	for s.off < size {
		if a.queued() >= out_high || a.budget <= 0 {
			return 0
		}
		n := int(min(size - s.off, i64(block)))
		a.budget -= n
		at := a.frame(.data)
		put32(mut a.outb, s.token)
		put64(mut a.outb, u64(s.off))
		body := a.outb.len
		got := a.load(s.fd, n, s.off)
		i := s.off / block
		same := got == n && i < s.count
			&& a.serve_hashes[s.hashes + int(i)] == xxh64(tail(a.outb, body), 0)
		if same || got != n {
			a.outb.trim(at)
		} else {
			a.end_frame(at)
		}
		if got != n {
			break
		}
		s.off += n
	}
	mut m := Meta{}
	// Недочитанное из-за ошибки диска целым не назвать.
	if s.off < size || sys_fstat(s.fd, &m) < 0 || m != s.m {
		a.mark_dirty(s.id)
		return e_changed
	}
	return 1
}

fn (mut a App) send_all() i64 {
	for a.out_head < a.outb.len {
		n := sys_send(a.peer.fd, tail(a.outb, a.out_head))
		if n == eagain {
			break
		}
		if n < 0 {
			return n
		}
		a.out_head += int(n)
	}
	if a.out_head == a.outb.len || a.out_head > out_high {
		drop_front(mut a.outb, a.out_head)
		a.out_head = 0
	}
	return 0
}
