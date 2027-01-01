// Приём: что взять у пира и как поставить на место, не потеряв здешнее.
module main

import math { max, min }

const block = 128 << 10
// Файлов в одной пачке записи; каждый держит дескриптор, а их обычно не больше 1024.
const batch = 512
// Сколько просить вперёд: .git и очередь остального. Второе меньше: свежая правка ждёт всё, что уже в пути.
const ahead = 64 << 20
const ahead_late = 8 << 20
// Дольше принятое не лежит под временным именем, даже если пачка не набралась.
const commit_every = 250
// С какого размера пачки один syncfs выгоднее отдельных fsync: на btrfs они не складываются.
const syncfs_from = 32
// Одновременные fsync складываются, и syncfs обгоняет их позже.
const together_most = 128

enum Stage as u8 {
	idle
	asked
	ready
	failed
	done
	broken // запись сорвалась, но ответ ещё идёт: повторный запрос смешался бы с его хвостом
}

struct Need {
	id         u32
	dead       bool
	git        bool
	ver        [2]u32
	target     int // место и длина в targets
	target_len int
mut:
	m      Meta
	st     Stage
	err    i64
	src    u32 = nil_id // откуда взять совпавшие блоки: старая копия или файл, который пир переименовал
	src_m  Meta // с которой сняты хеши: только такая копия совпадёт с ответом
	resume bool // блоки берутся из partial
}

struct Temp {
	need int = -1
	fd   int = -1
}

// Файл, недокачанный до обрыва.
struct Partial {
	id   u32
	name string
mut:
	fd int = -1
}

enum Plan {
	skip
	adopt
	take
	conflict
}

struct Pull {
mut:
	needs       []Need = growing[Need](64)
	targets     []u8   = growing[u8](256)
	open_needs  int
	next_need   int // каталоги, ссылки и .git идут по порядку, отсюда
	late        []int = growing[int](64) // остальные файлы — после них и с конца: там самое свежее
	dels        []int = growing[int](64)
	git_dels    []int = growing[int](64)
	gone        map[u64]u32
	asked       []int = growing[int](batch) // запрошенное, на что ответ ещё не кончился
	asked_bytes i64
	temp        Temp
	ready       []Temp = growing[Temp](batch)
	ready_bytes i64
	ready_at    i64  // с какого времени ready ждёт
	pushed_in   bool // пришло без запроса, большой файл впереди него не задержит
	partial     Partial
	scratch     []u8  = []u8{len: block}
	hashes      []u64 = growing[u64](64)
	name_buf    []u8  = growing[u8](4096)
	tmp_buf     []u8  = growing[u8](64)
}

// Совпадение разных файлов безвредно: содержимое сверяют по хешам блоков.
fn gone_key(size u64, mtime i64) u64 {
	pair := [size, u64(mtime)]!
	return xxh64(view(&u8(&pair[0]), 16), 0)
}

@[inline]
fn (a &App) need(n int) &Need {
	return unsafe { &a.needs[n] }
}

fn (d &Need) can_wait() bool {
	return d.m.kind == .file && !d.dead && !d.git
}

fn (a &App) need_target(n int) string {
	d := a.need(n)
	return view(unsafe { &u8(a.targets.data) + d.target }, d.target_len)
}

// Обе стороны обязаны выбрать одного победителя.
fn newer(a Meta, av [2]u32, b Meta, bv [2]u32) bool {
	if (a.kind == .dir) != (b.kind == .dir) {
		return a.kind == .dir
	}
	if a.mtime != b.mtime {
		return a.mtime > b.mtime
	}
	if a.size != b.size {
		return a.size > b.size
	}
	if av[0] != bv[0] {
		return av[0] > bv[0]
	}
	return av[1] > bv[1]
}

fn (a &App) plan(id u32, dead bool, m Meta, r [2]u32, target string) Plan {
	e := a.x.at(id)
	l := e.ver
	if e.state == .hidden || (r[0] <= l[0] && r[1] <= l[1]) {
		return .skip
	}
	if e.state == .absent {
		return .take
	}
	mut mine := a.x.meta_of(id)
	mine.ino = m.ino
	if e.state == .dead && dead {
		return .adopt
	}
	// Целые секунды во mtime ставят распаковщики: у разных файлов он может совпасть, такие сверит запрос.
	if e.state == .live && !dead && mine == m && a.x.target_of(id) == target
		&& (m.kind != .file || m.mtime % second != 0) {
		return .adopt
	}
	if (l[0] <= r[0] && l[1] <= r[1]) || e.state == .dead {
		return .take
	}
	return if !dead && newer(m, r, mine, l) { .conflict } else { .skip }
}

fn (a &App) plan_need(n int) Plan {
	d := a.need(n)
	return a.plan(d.id, d.dead, d.m, d.ver, a.need_target(n))
}

fn (mut a App) settle_version(id u32, ver [2]u32) {
	mut e := a.x.at(id)
	e.ver = [max(e.ver[0], ver[0]), max(e.ver[1], ver[1])]!
	if e.ver == ver {
		e.seq = 0
		a.log(id)
	} else {
		a.announce(id)
	}
}

fn fits(p string) bool {
	if p.len == 0 || p.len >= 4096 || p.contains_u8(0) {
		return false
	}
	mut at := 0
	for {
		name := next_part(p, mut at, `/`) or { return true }
		if name.len == 0 || name.len > 255 || name == '.' || name == '..' || is_temp(name) {
			return false
		}
	}
	return true
}

fn (mut a App) receive(rec Rec, root u32) {
	if !fits(rec.path)
		|| a.cfg.folders[root].rules.gate(rec.path, rec.m.kind == .dir) == gate_shut {
		return
	}
	dead := rec.state == .dead
	id := a.x.intern_path(root, rec.path)
	mut e := a.x.at(id)
	if dead && e.state == .absent {
		// Удалён раньше, чем дошёл: ждать больше нечего.
		if e.need > 0 {
			a.finish(int(e.need) - 1)
		}
		return
	}
	what := a.plan(id, dead, rec.m, rec.ver, rec.target)
	if what == .skip {
		// Наша сильнее, но там от неё могли отказаться ради той, которой уже нет.
		if e.state == .live && (rec.ver[0] > e.ver[0] || rec.ver[1] > e.ver[1]) {
			if e.need > 0 {
				a.finish(int(e.need) - 1)
			}
			a.announce(id)
		}
		return
	}
	if what == .adopt {
		a.settle_version(id, rec.ver)
		return
	}
	if e.need > 0 {
		asked := a.need(int(e.need) - 1)
		// Эту версию уже просим, объявили её повторно.
		if asked.st != .failed && asked.ver == rec.ver {
			return
		}
	}
	if dead && e.kind == .file && e.size > 0 {
		a.gone[gone_key(e.size, e.mtime)] = id
	}
	need := Need{
		id:         id
		dead:       dead
		git:        a.in_git(id)
		m:          rec.m
		ver:        rec.ver
		target:     a.targets.len
		target_len: rec.target.len
	}
	put(mut a.targets, rec.target)
	if e.need > 0 {
		at := int(e.need) - 1
		mut old := a.need(at)
		// В .git новое значение встаёт в конец: на старом месте ветка обогнала бы свои объекты.
		if old.st in [.idle, .failed] && !need.git {
			a.needs[at] = need
			a.queue(at)
			return
		}
		old.st = .done
		a.open_needs--
	}
	a.needs << need
	a.open_needs++
	e.need = u32(a.needs.len)
	a.queue(a.needs.len - 1)
}

fn (mut a App) queue(n int) {
	if a.need(n).can_wait() {
		a.late << n
	} else {
		a.next_need = min(a.next_need, n)
	}
}

fn (mut a App) finish(n int) {
	mut d := a.need(n)
	d.st = .done
	a.open_needs--
	a.x.at(d.id).need = 0
}

fn (mut a App) fail(n int, e i64) {
	mut d := a.need(n)
	d.st = .failed
	d.err = e
}

fn (mut a App) retry_failed() {
	for i, mut n in a.needs {
		if n.st == .failed {
			n.st = .idle
			a.queue(i)
		}
	}
}

fn (mut a App) drop_partial() {
	if a.partial.fd < 0 {
		return
	}
	sys_close(a.partial.fd)
	a.partial.fd = -1
	dir := a.parent_dir(a.partial.id, false)
	if dir >= 0 {
		sys_unlink(int(dir), a.partial.name)
	}
}

fn (mut a App) reset_needs(keep bool) {
	if keep {
		a.commit()
	}
	if keep && a.temp.fd >= 0 && a.need(a.temp.need).st == .asked
		&& a.need(a.temp.need).m.size > block {
		a.drop_partial()
		unsafe { a.partial.name.free() }
		a.partial = Partial{
			id:   a.need(a.temp.need).id
			fd:   a.temp.fd
			name: a.temp_name(a.temp.need).clone()
		}
		a.temp = Temp{}
	}
	for t in a.ready {
		a.discard(t)
	}
	a.drop_temp()
	for n in a.needs {
		a.x.at(n.id).need = 0
	}
	a.clear_needs()
	a.ready.clear()
	a.late.clear()
	a.dels.clear()
	a.git_dels.clear()
	a.asked.clear()
	a.asked_bytes = 0
	a.ready_bytes = 0
	a.drop_dir()
}

fn (mut a App) clear_needs() {
	if a.needs.len > 1000 {
		unsafe {
			a.needs.free()
			a.targets.free()
			a.gone.free()
		}
		a.needs = growing[Need](64)
		a.targets = growing[u8](256)
		a.gone = map[u64]u32{}
		sys_trim()
	}
	a.needs.clear()
	a.targets.clear()
	if a.gone.len > 0 {
		a.gone.clear()
	}
	a.open_needs = 0
	a.next_need = 0
}

fn (mut a App) landed(n int) i64 {
	d := a.need(n)
	a.x.set(d.id, if d.dead { .dead } else { .live }, d.m, a.need_target(n))
	a.settle_version(d.id, d.ver)
	a.finish(n)
	return 0
}

// Живёт до следующего вызова.
fn (mut a App) temp_name(n int) string {
	a.tmp_buf.clear()
	put(mut a.tmp_buf, '.mini-sync.')
	put_int(mut a.tmp_buf, n)
	a.tmp_buf << `.`
	put_int(mut a.tmp_buf, a.need(n).id)
	return bytes_of(a.tmp_buf)
}

fn (mut a App) discard(t Temp) {
	sys_close(t.fd)
	dir := a.parent_dir(a.need(t.need).id, false)
	if dir >= 0 {
		sys_unlink(int(dir), a.temp_name(t.need))
	}
}

// Ошибка, если name не тот, что в индексе: тогда это несканированная правка, терять её нельзя.
fn (mut a App) untouched(id u32, dir int, name string) i64 {
	mut m := Meta{}
	mut same := sys_stat(dir, name, &m) == 0 && m == a.x.meta_of(id)
	if same && m.kind == .link {
		same = a.read_link(dir, name) == a.x.target_of(id)
	}
	if same {
		return 0
	}
	a.mark_dirty(id)
	return e_changed
}

// a/b.txt → a/b<mid>.txt
fn put_tagged(mut out []u8, name string, mid string) {
	base := name.last_index_u8(`/`) + 1
	dot := cut(name, base, name.len).last_index_u8(`.`)
	at := if dot < 0 { name.len } else { base + dot }
	put(mut out, cut(name, 0, at))
	put(mut out, mid)
	put(mut out, cut(name, at, name.len))
}

fn (mut a App) archive(id u32, dir int, tmp string, now string) i64 {
	mid := '~${now}'
	defer {
		unsafe { mid.free() }
	}
	a.name_buf.clear()
	put(mut a.name_buf, a.dirs.versions)
	a.name_buf << `/`
	put(mut a.name_buf, a.cfg.folders[a.x.root_of(id)].name)
	a.name_buf << `/`
	put_tagged(mut a.name_buf, a.x.path_of(id), mid)
	to := bytes_of(a.name_buf)
	r := sys_rename(dir, tmp, cwd, to, 0)
	if r != enoent {
		return r
	}
	make_dirs(to)
	return sys_rename(dir, tmp, cwd, to, 0)
}

// Старая версия из tmp уходит в копию-конфликт или в архив версий.
fn (mut a App) retire(id u32, dir int, tmp string, conflict bool) i64 {
	if a.x.at(id).kind == .link && !conflict {
		return sys_unlink(dir, tmp)
	}
	name := a.x.name_of(id)
	mut stamp := [15]u8{}
	sys_stamp(now_secs(), &stamp[0], stamp.len)
	now := view(&stamp[0], stamp.len)
	again := name.contains('.sync-conflict-')
	if (!conflict || again) && a.archive(id, dir, tmp, now) == 0 {
		return 0
	}
	mid := '.sync-conflict-${now}-${a.cfg.us.name}'
	defer {
		unsafe { mid.free() }
	}
	a.name_buf.clear()
	put_tagged(mut a.name_buf, name, mid)
	return sys_rename(dir, tmp, dir, bytes_of(a.name_buf), noreplace)
}

// Убирает наш файл с места, проверив уже снятый.
fn (mut a App) take_out(n int, dir int, conflict bool) i64 {
	id := a.need(n).id
	tmp := a.temp_name(n)
	r := sys_rename(dir, a.x.name_of(id), dir, tmp, noreplace)
	if r == enoent {
		return 0
	}
	if r < 0 {
		return r
	}
	mut e := a.untouched(id, dir, tmp)
	if e == 0 {
		e = a.retire(id, dir, tmp, conflict)
	}
	if e < 0 {
		sys_rename(dir, tmp, dir, a.x.name_of(id), noreplace)
	}
	return e
}

// Ставит готовый временный файл на место, если за это время ничего не поменялось.
fn (mut a App) place(n int) i64 {
	id := a.need(n).id
	got := a.parent_dir(id, false)
	if got < 0 {
		return got
	}
	dir := int(got)
	tmp := a.temp_name(n)
	what := a.plan_need(n)
	if what == .skip {
		a.finish(n)
		return sys_unlink(dir, tmp)
	}
	e := a.x.at(id)
	name := a.x.name_of(id)
	if e.state == .live && e.kind == .dir {
		r := sys_rmdir(dir, name)
		if r < 0 && r != enoent {
			return r
		}
	} else if e.state == .live {
		r := sys_rename(dir, tmp, dir, name, exchange)
		if r < 0 {
			a.mark_dirty(id)
			return r
		}
		mut u := a.untouched(id, dir, tmp)
		if u == 0 {
			u = a.retire(id, dir, tmp, what == .conflict)
		}
		if u < 0 {
			// В tmp теперь здешний файл, а после ошибки tmp удаляют.
			sys_rename(dir, tmp, dir, name, exchange)
			return u
		}
		return a.landed(n)
	}
	r := sys_rename(dir, tmp, dir, name, noreplace)
	if r < 0 {
		a.mark_dirty(e.parent)
		return r
	}
	return a.landed(n)
}

fn (mut a App) place_or_drop(n int) i64 {
	r := a.place(n)
	if r < 0 {
		dir := a.parent_dir(a.need(n).id, false)
		if dir >= 0 {
			sys_unlink(int(dir), a.temp_name(n))
		}
	}
	return r
}

fn (mut a App) put_dir(n int, conflict bool) i64 {
	id := a.need(n).id
	got := a.parent_dir(id, true)
	if got < 0 {
		return got
	}
	dir := int(got)
	e := a.x.at(id)
	name := a.x.name_of(id)
	if e.state == .live && e.kind != .dir {
		r := a.take_out(n, dir, conflict)
		if r < 0 {
			return r
		}
	}
	r := sys_mkdir(dir, name)
	mut m := Meta{}
	if r < 0 && !(r == eexist && sys_stat(dir, name, &m) == 0 && m.kind == .dir) {
		a.mark_dirty(e.parent)
		return r
	}
	c := sys_chmod(dir, name, a.need(n).m.mode)
	return if c < 0 { c } else { a.landed(n) }
}

fn (mut a App) put_link(n int) i64 {
	dir := a.parent_dir(a.need(n).id, true)
	if dir < 0 {
		return dir
	}
	r := sys_symlink(a.need_target(n), int(dir), a.temp_name(n))
	return if r < 0 { r } else { a.place_or_drop(n) }
}

// Содержимое уже то же, меняются только mtime и права.
fn (mut a App) restamp(n int) i64 {
	mut d := a.need(n)
	got := a.parent_dir(d.id, false)
	if got < 0 {
		return got
	}
	dir := int(got)
	name := a.x.name_of(d.id)
	mut r := a.untouched(d.id, dir, name)
	if r == 0 {
		r = sys_chmod(dir, name, d.m.mode)
	}
	if r == 0 {
		r = sys_utime(dir, name, d.m.mtime)
	}
	d.m.ino = a.x.at(d.id).ino
	return if r < 0 { r } else { a.landed(n) }
}

fn (mut a App) start(n int) i64 {
	d := a.need(n)
	if a.cfg.folders[a.x.root_of(d.id)].stopped {
		return e_stopped
	}
	what := a.plan_need(n)
	if what == .skip {
		a.finish(n)
		return 0
	}
	if d.m.kind == .dir {
		return a.put_dir(n, what == .conflict)
	}
	if d.m.kind == .link {
		return a.put_link(n)
	}
	e := a.x.at(d.id)
	if e.state == .live && e.kind == .file && e.size == d.m.size && e.mtime == d.m.mtime
		&& d.m.mtime % second != 0 && d.m.mode & swapped == 0 {
		return a.restamp(n)
	}
	a.ask(n)
	return 0
}

// Открывает файл, если он всё ещё тот, что в индексе.
fn (mut a App) open_same(id u32) i64 {
	dir := a.parent_dir(id, false)
	if dir < 0 {
		return dir
	}
	fd := sys_open_file(int(dir), a.x.name_of(id))
	if fd < 0 {
		return fd
	}
	mut m := Meta{}
	if a.x.at(id).state == .live && sys_fstat(int(fd), &m) == 0 && m == a.x.meta_of(id) {
		return fd
	}
	sys_close(int(fd))
	a.mark_dirty(id)
	return e_changed
}

fn (mut a App) hash_file(id u32) bool {
	fd := a.open_same(id)
	if fd < 0 {
		return false
	}
	defer {
		sys_close(int(fd))
	}
	return a.hash_blocks(int(fd), i64(a.x.at(id).size))
}

// Хеши блоков — в hashes.
fn (mut a App) hash_blocks(fd int, size i64) bool {
	a.hashes.clear()
	for off := i64(0); off < size; off += block {
		n := sys_pread(fd, a.scratch.data, block, off)
		if n < 0 {
			return false
		}
		a.hashes << xxh64(view(a.scratch.data, int(n)), 0)
	}
	return true
}

fn (mut a App) ask(n int) {
	mut d := a.need(n)
	e := a.x.at(d.id)
	src := if e.state == .live && e.kind == .file {
		d.id
	} else {
		a.gone[gone_key(d.m.size, d.m.mtime)] or { nil_id }
	}
	d.src = nil_id
	d.resume = a.partial.fd >= 0 && a.partial.id == d.id
		&& a.hash_blocks(a.partial.fd, i64(d.m.size))
	if !d.resume && src != nil_id {
		size := a.x.at(src).size
		if (size == d.m.size || min(size, d.m.size) > block) && a.hash_file(src) {
			d.src = src
			d.src_m = a.x.meta_of(src)
		}
	}
	at := a.frame(.request)
	put32(mut a.outb, u32(n))
	put16(mut a.outb, u16(a.x.root_of(d.id)))
	put_ver(mut a.outb, d.ver)
	put_text(mut a.outb, a.x.path_of(d.id))
	if d.resume || d.src != nil_id {
		put(mut a.outb, view(a.hashes.data, a.hashes.len * 8))
	}
	a.end_frame(at)
	d.st = .asked
	a.asked << n
	a.asked_bytes += i64(d.m.size)
}

fn (mut a App) fill_temp(fd int, n int) i64 {
	d := a.need(n)
	old := a.open_same(d.src)
	if old < 0 {
		return old
	}
	defer {
		sys_close(int(old))
	}
	r := sys_copy(int(old), fd, i64(min(d.src_m.size, d.m.size)))
	if r < 0 {
		return r
	}
	mut m := Meta{}
	if sys_fstat(int(old), &m) < 0 || m != d.src_m {
		a.mark_dirty(d.src)
		return e_changed
	}
	return sys_truncate(fd, i64(d.m.size))
}

fn (mut a App) make_temp(n int) i64 {
	mut d := a.need(n)
	dir := a.parent_dir(d.id, true)
	if dir < 0 {
		return dir
	}
	name := a.temp_name(n)
	if d.resume {
		d.resume = false
		if a.partial.fd < 0 {
			return e_changed
		}
		a.temp = Temp{n, a.partial.fd}
		a.partial.fd = -1
		r := sys_rename(int(dir), a.partial.name, int(dir), name, 0)
		return if r < 0 { r } else { sys_truncate(a.temp.fd, i64(d.m.size)) }
	}
	fd := sys_create(int(dir), name, d.m.mode)
	if fd < 0 {
		return fd
	}
	t := Temp{n, int(fd)}
	// Без старой копии содержимое придёт целиком.
	r := if d.src == nil_id { i64(0) } else { a.fill_temp(t.fd, n) }
	if r < 0 {
		a.discard(t)
	} else {
		a.temp = t
	}
	return r
}

fn (mut a App) on_data(n int, off i64, bytes string) i64 {
	if a.need(n).st != .asked {
		return 0
	}
	if a.temp.fd < 0 {
		r := a.make_temp(n)
		if r < 0 {
			return r
		}
	}
	return sys_pwrite(a.temp.fd, bytes, off)
}

fn (mut a App) drop_temp() {
	if a.temp.fd >= 0 {
		a.discard(a.temp)
	}
	a.temp = Temp{}
}

fn (mut a App) on_end(n int, ok bool) i64 {
	mut d := a.need(n)
	a.asked.delete(a.asked.index(n))
	a.asked_bytes -= i64(d.m.size)
	if d.st != .asked || !ok {
		a.drop_temp()
		if d.st == .asked {
			return e_peer
		}
		if d.st == .broken {
			d.st = .failed
		}
		return 0
	}
	if a.temp.fd < 0 {
		if d.src == d.id && a.x.meta_of(d.id) == d.src_m && d.src_m.size == d.m.size {
			return a.restamp(n)
		}
		r := a.make_temp(n)
		if r < 0 {
			return r
		}
	}
	return a.arrived(n)
}

fn (mut a App) arrived(n int) i64 {
	mut d := a.need(n)
	mut m := Meta{}
	mut r := sys_fstat(a.temp.fd, &m)
	// Содержимое пришло не всё.
	if r == 0 && m.size != d.m.size {
		r = e_peer
	}
	if r == 0 {
		r = sys_set_meta(a.temp.fd, m.mode, d.m.mode, d.m.mtime)
	}
	if r < 0 {
		return r
	}
	d.m.ino = m.ino
	// Большому запись начинаем сразу, пока идут остальные.
	if d.m.size > block {
		sys_start_write(a.temp.fd)
	}
	d.st = .ready
	if a.ready.len == 0 {
		a.ready_at = sys_mono()
	}
	a.ready_bytes += i64(d.m.size)
	a.ready << a.temp
	a.temp = Temp{}
	return 0
}

fn (mut a App) holds(id u32, bytes string) bool {
	fd := a.open_same(id)
	if fd < 0 {
		return false
	}
	defer {
		sys_close(int(fd))
	}
	n := sys_pread(int(fd), a.scratch.data, bytes.len, 0)
	return n == bytes.len && view(a.scratch.data, bytes.len) == bytes
}

// Содержимое, пришедшее без запроса. Что не подошло, запросит pull.
fn (mut a App) on_content(id u32, ver [2]u32, bytes string) {
	e := a.x.at(id)
	if e.need == 0 {
		return
	}
	n := int(e.need) - 1
	mut d := a.need(n)
	if d.st != .idle || d.dead || d.ver != ver || d.m.kind != .file || d.m.size != u64(bytes.len)
		|| bytes.len > block {
		return
	}
	if a.ready.len >= batch || a.cfg.folders[a.x.root_of(id)].stopped {
		return
	}
	if e.state == .live && e.kind == .file && e.size == u64(bytes.len) {
		if e.mtime == d.m.mtime && d.m.mode & swapped == 0 {
			return
		}
		if a.holds(id, bytes) {
			a.restamp(n)
			return
		}
	}
	other := a.temp // большой файл мог ещё не кончиться
	a.temp = Temp{}
	d.src = nil_id
	mut r := a.make_temp(n)
	if r == 0 {
		r = sys_pwrite(a.temp.fd, bytes, 0)
	}
	if r == 0 {
		r = a.arrived(n)
	}
	if r == 0 {
		a.pushed_in = true
	}
	a.drop_temp()
	a.temp = other
}

// Содержимое id обещано запросу, который ещё ждёт ответа.
fn (a &App) used(id u32) bool {
	return a.asked.any(a.need(it).st == .asked && a.need(it).src == id)
}

// Ставит принятое на место; внутри git — только то, перед чем в .git уже ничего не ждут.
fn (mut a App) commit() {
	if a.ready.len == 0 {
		return
	}
	a.pushed_in = false
	// Первое, чего ещё ждёт .git.
	mut first := a.next_need
	for n in a.asked {
		if a.need(n).git && a.need(n).st != .done {
			first = min(first, n)
		}
	}
	mut now := growing[Temp](a.ready.len)
	mut rest := 0
	a.ready_bytes = 0
	a.ready_at = sys_mono()
	for t in a.ready {
		if !a.used(a.need(t.need).id) && (t.need < first || !a.need(t.need).git) {
			now << t
		} else {
			a.ready[rest] = t
			rest++
			a.ready_bytes += i64(a.need(t.need).m.size)
		}
	}
	a.ready.trim(rest)
	// Без fsync после сбоя питания пустышка выглядела бы свежей правкой и уехала бы пиру.
	fds := []int{len: now.len, init: now[index].fd}
	// Иначе fsync ждал бы каждый файл отдельно.
	if now.len > 1 && now.len < together_most {
		for fd in fds {
			sys_start_write(fd)
		}
	}
	// После fsync btrfs хранит и новое имя, после syncfs — нет: ветка git обогнала бы уже поставленные объекты.
	git := now.any(a.need(it.need).git)
	mut synced := []i64{len: now.len}
	together := !git && now.len > 2 && now.len < together_most && sys_fsync_all(fds, mut synced)
	all := !together && (git || now.len >= syncfs_from) && sys_syncfs(now[0].fd) == 0
	if !together && !all {
		for i, fd in fds {
			synced[i] = sys_fsync(fd)
		}
	}
	for i, t in now {
		if a.need(t.need).st != .ready {
			a.discard(t)
			continue
		}
		if synced[i] < 0 {
			a.discard(t)
			a.fail(t.need, synced[i])
			continue
		}
		sys_close(t.fd)
		r := a.place_or_drop(t.need)
		if r < 0 {
			a.fail(t.need, r)
		}
	}
	unsafe {
		synced.free()
		now.free()
	}
}

fn (mut a App) delete(n int) i64 {
	d := a.need(n)
	if a.cfg.folders[a.x.root_of(d.id)].stopped {
		return e_stopped
	}
	if a.plan_need(n) == .skip {
		a.finish(n)
		return 0
	}
	mut e := a.x.at(d.id)
	if e.state != .live {
		return a.landed(n)
	}
	got := a.parent_dir(d.id, false)
	if got == enoent {
		return a.landed(n)
	}
	if got < 0 {
		return got
	}
	dir := int(got)
	if e.kind != .dir {
		r := a.take_out(n, dir, false)
		return if r < 0 { r } else { a.landed(n) }
	}
	mut waiting := false
	mut ours := false
	mut c := e.child
	for c != nil_id {
		child := a.x.at(c)
		if child.state == .live {
			if child.need > 0 {
				waiting = true
			} else {
				ours = true
			}
		}
		c = child.next
	}
	if ours {
		// Внутри появилось наше: каталог остаётся и возвращается пиру.
		e.ver = [max(e.ver[0], d.ver[0]), max(e.ver[1], d.ver[1])]!
		a.bump(d.id)
		a.finish(n)
		return 0
	}
	if waiting {
		return e_wait
	}
	r := sys_rmdir(dir, a.x.name_of(d.id))
	if r < 0 && r != enotempty && r != enoent {
		return r
	}
	return a.landed(n)
}

fn (mut a App) delete_all(mut dels []int) {
	// Дети идут после родителей, удалять надо наоборот.
	for dels.len > 0 {
		n := dels.pop()
		if a.need(n).st != .idle {
			continue
		}
		r := a.delete(n)
		if r < 0 {
			a.fail(n, r)
		}
	}
}

fn (mut a App) pull() {
	if !a.peer.has_synced {
		return
	}
	for a.asked.len < batch {
		mut n := a.next_need
		if n < a.needs.len {
			if a.asked_bytes >= ahead {
				break
			}
			a.next_need++
			if a.need(n).can_wait() {
				continue
			}
		} else if a.asked_bytes < ahead_late && a.late.len > 0 {
			n = a.late.pop()
		} else {
			break
		}
		if a.need(n).st != .idle {
			continue
		}
		if a.need(n).dead {
			if a.need(n).git {
				a.git_dels << n
			} else {
				a.dels << n
			}
			continue
		}
		r := a.start(n)
		if r < 0 {
			a.fail(n, r)
		}
	}
	waited := a.ready.len > 0 && sys_mono() >= a.ready_at + commit_every
	if a.asked.len == 0 || a.pushed_in || a.ready.len >= batch || a.ready_bytes > 64 << 20 || waited {
		a.commit()
	}
	// Удалять — только когда с удаляемых всё скопировано.
	in_order := a.next_need == a.needs.len
	if in_order && !a.asked.any(a.need(it).git) && !a.ready.any(a.need(it.need).git) {
		a.delete_all(mut a.git_dels)
	}
	if a.asked.len == 0 && in_order && a.late.len == 0 {
		a.drop_partial()
		a.delete_all(mut a.dels)
		if a.open_needs == 0 {
			if a.needs.len > 0 {
				a.clear_needs()
			}
			a.j.set_seen(a.peer.epoch, a.peer.synced)
		}
	}
	a.drop_dir()
	a.j.save()
}
