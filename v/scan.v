// Локальные изменения: события inotify и сверка каталогов с индексом.
module main

import math { max }

const in_modify = u32(0x2)
const in_attrib = u32(0x4)
const in_close_write = u32(0x8)
const in_moved_from = u32(0x40)
const in_moved_to = u32(0x80)
const in_create = u32(0x100)
const in_delete = u32(0x200)
const in_move_self = u32(0x800)
const in_q_overflow = u32(0x4000)
const in_ignored = u32(0x8000)
const in_onlydir = u32(0x1000000)
const in_excl_unlink = u32(0x4000000)
const in_isdir = u32(0x40000000)

struct Sub {
	id   u32
	gate int
}

struct Scan {
mut:
	ino         int   = -1
	wds         []u32 = growing[u32](64)
	watch_err   i64
	dirty       []u32 = growing[u32](64)
	quick       []u32 = growing[u32](16) // файлы, дописанные до конца: уходят без паузы
	first_event i64   = -1
	last_event  i64
	rescan      bool
	starting    bool = true
	// Записи, изменённые после первого прохода; шлются по порядку.
	greeted      bool
	changed      []u32 = growing[u32](64)
	changed_head int
	// Общие для всей рекурсии: у каждого уровня свой хвост.
	subs     []Sub = growing[Sub](64)
	path     []u8  = growing[u8](4096)
	dents    []u8  = []u8{len: 65536}
	events   []u8  = []u8{len: 65536}
	link_buf []u8  = []u8{len: 4096}
	dir_id   u32   = nil_id
	dir_fd   int   = -1
}

fn is_temp(name string) bool {
	return name.starts_with('.mini-sync.') || (name.ends_with('.tmp')
		&& (name.starts_with('.syncthing.') || name.starts_with('~syncthing~')))
}

fn (mut a App) stop_folder(f int, why string) {
	a.cfg.folders[f].stopped = true
	a.cfg.folders[f].err.clear()
	put(mut a.cfg.folders[f].err, why)
}

fn (mut a App) stop_folder_with(f int, e i64) {
	a.stop_folder(f, '')
	put_error(mut a.cfg.folders[f].err, e)
}

fn (mut a App) log(id u32) {
	a.j.entry(&a.x, id)
}

fn (mut a App) announce(id u32) {
	a.x.last_seq++
	a.x.at(id).seq = a.x.last_seq
	if a.greeted {
		a.changed << id
	}
	a.log(id)
}

fn (mut a App) bump(id u32) {
	mut e := a.x.at(id)
	e.ver[a.me] = max(u32(now_secs()), e.ver[a.me] + 1)
	a.announce(id)
}

fn (mut a App) watch(id u32, dir int) {
	// Через открытый каталог, а не по пути: наблюдение встаёт ровно на тот inode, который читаем.
	mask := in_modify | in_close_write | in_attrib | in_create | in_delete | in_moved_from | in_moved_to | in_move_self | in_excl_unlink | in_onlydir
	a.name_buf.clear()
	put(mut a.name_buf, '/proc/self/fd/')
	put_int(mut a.name_buf, dir)
	wd := sys_watch(a.ino, bytes_of(a.name_buf), mask)
	if wd < 0 {
		a.watch_err = wd
		return
	}
	for a.wds.len <= wd {
		a.wds << nil_id
	}
	old := a.wds[wd]
	if old != nil_id && old != id {
		a.x.at(old).wd = -1
	}
	a.wds[wd] = id
	a.x.at(id).wd = i32(wd)
}

// Снимает наблюдение со всего поддерева: уехавший каталог сохраняет старые wd.
fn (mut a App) unwatch(id u32) {
	mut e := a.x.at(id)
	wd := e.wd
	e.wd = -1
	if wd >= 0 && a.wds[wd] == id {
		a.wds[wd] = nil_id
		sys_unwatch(a.ino, wd)
	}
	mut c := e.child
	for c != nil_id {
		if a.x.at(c).kind == .dir {
			a.unwatch(c)
		}
		c = a.x.at(c).next
	}
}

fn (mut a App) bury(id u32) {
	mut e := a.x.at(id)
	if e.state == .live {
		e.state = .dead
		e.size = 0
		e.mtime = sys_now()
		a.bump(id)
	}
	if e.wd >= 0 {
		a.unwatch(id)
	}
	a.bury_children(id)
}

fn (mut a App) bury_children(id u32) {
	mut c := a.x.at(id).child
	for c != nil_id {
		a.bury(c)
		c = a.x.at(c).next
	}
}

fn (mut a App) hide(id u32) {
	mut e := a.x.at(id)
	if e.state == .live {
		e.state = .hidden
		a.log(id)
	}
	a.unwatch(id)
	mut c := e.child
	for c != nil_id {
		a.hide(c)
		c = a.x.at(c).next
	}
}

fn (mut a App) revive(start u32) {
	mut id := start
	for a.x.at(id).state == .dead {
		a.x.set(id, .live, Meta{ mode: a.x.at(id).mode, kind: .dir }, '')
		a.bump(id)
		id = a.x.at(id).parent
	}
}

// Цель симлинка; живёт до следующего вызова.
fn (mut a App) read_link(dir int, name string) string {
	n := sys_readlink(dir, name, a.link_buf.data, a.link_buf.len)
	return view(a.link_buf.data, int(max(n, 0)))
}

fn (mut a App) observe(id u32, m Meta, dir int, name string) {
	mut e := a.x.at(id)
	if m.kind == .dir && e.kind == .dir && e.state == .dead {
		// Удалённый пиром каталог остаётся на диске из-за игнорируемого внутри; оживит его только новое содержимое.
		e.mode = m.mode
		return
	}
	target := if m.kind == .link { a.read_link(dir, name) } else { '' }
	mut other := false
	if e.state == .live {
		mut was := a.x.meta_of(id)
		fresh := was.ino == 0 && m.ino != 0
		if fresh {
			was.ino = m.ino
		}
		// Время ядро меняет раньше данных: прочитанное между ними — ещё старое.
		if e.mode & touched == 0 && was == m && a.x.target_of(id) == target {
			if fresh {
				e.ino = m.ino
				a.log(id)
			}
			return
		}
		// Время вернули назад: под ним у пира ещё прежнее содержимое.
		back := m.mtime < was.mtime
		same := was.size == m.size && was.mtime == m.mtime
		other = m.kind == .file
			&& (back || (same && (was.ino != m.ino || e.mode & (swapped | touched) != 0)))
		if e.kind == .dir && m.kind != .dir {
			a.bury_children(id)
			a.unwatch(id)
		}
	}
	a.x.set(id, .live, m, target)
	if other {
		e.mode |= swapped
	}
	a.bump(id)
}

fn enter_path(mut path []u8, base int, name string) {
	path.trim(base)
	if base > 0 {
		path << `/`
	}
	put(mut path, name)
}

fn (a &App) has_live_child(id u32) bool {
	mut c := a.x.at(id).child
	for c != nil_id {
		if a.x.at(c).state == .live {
			return true
		}
		c = a.x.at(c).next
	}
	return false
}

// Разбирает одно имя каталога; его путь — в path, подкаталоги складывает в subs.
fn (mut a App) scan_name(f int, id u32, dir int, name string, isdir bool, up int) {
	g := a.cfg.folders[f].rules.step(up, bytes_of(a.path), isdir)
	if g == gate_shut {
		known := a.x.find_child(id, name)
		if known != nil_id {
			a.hide(known)
		}
		return
	}
	mut m := Meta{}
	if sys_stat(dir, name, &m) < 0 || m.kind == .other {
		return
	}
	c := a.x.intern(id, name)
	a.x.at(c).seen = true
	a.observe(c, m, dir, name)
	if m.kind == .dir {
		a.subs << Sub{c, g}
	}
}

// Сверяет каталог, путь которого лежит в path; вниз идёт при full и туда, где ещё нет наблюдения.
fn (mut a App) scan_dir(f int, id u32, dir int, up int, full bool) i64 {
	// Наблюдение раньше чтения, иначе созданное между ними потеряется.
	a.watch(id, dir)
	mark := a.subs.len
	base := a.path.len
	mut empty := true
	for {
		n := sys_getdents(dir, a.dents.data, a.dents.len)
		if n < 0 {
			a.subs.trim(mark)
			return n
		}
		if n == 0 {
			break
		}
		mut at := 0
		for at < n {
			rec := unsafe { &u8(a.dents.data) + at }
			name := unsafe { view(rec + 19, vstrlen(rec + 19)) }
			kind := unsafe { rec[18] }
			at += int(unsafe { rec[16] }) + int(unsafe { rec[17] }) * 256
			if name == '.' || name == '..' {
				continue
			}
			empty = false
			if is_temp(name) {
				if a.starting && name.starts_with('.mini-sync.') {
					sys_unlink(dir, name)
				}
				continue
			}
			enter_path(mut a.path, base, name)
			a.scan_name(f, id, dir, name, kind == 4, up)
		}
	}
	mut c := a.x.at(id).child
	for c != nil_id {
		mut e := a.x.at(c)
		if e.seen {
			e.seen = false
		} else {
			a.bury(c)
		}
		c = e.next
	}
	for i in mark .. a.subs.len {
		s := a.subs[i]
		if !full && a.x.at(s.id).wd >= 0 {
			continue
		}
		sub := sys_open_sub(dir, a.x.name_of(s.id))
		if sub < 0 {
			continue
		}
		enter_path(mut a.path, base, a.x.name_of(s.id))
		e := a.scan_dir(f, s.id, int(sub), s.gate, full)
		sys_close(int(sub))
		// Удалён посреди обхода: об этом скажет событие от родителя.
		if e < 0 && e != enoent {
			a.stop_folder_with(f, e)
		}
	}
	// Порциями, пока они в кэше: иначе журнал всей папки копился бы в памяти.
	if a.j.buf.len > 64 << 10 {
		a.j.save()
	}
	a.subs.trim(mark)
	a.path.trim(base)
	if a.x.at(id).state == .dead && (empty || a.has_live_child(id)) {
		a.revive(id)
	}
	return 0
}

fn (mut a App) open_id(id u32) i64 {
	return sys_open_dir(a.cfg.folders[a.x.root_of(id)].root, a.x.path_of(id))
}

fn (mut a App) drop_dir() {
	if a.dir_fd >= 0 {
		sys_close(a.dir_fd)
	}
	a.dir_id = nil_id
	a.dir_fd = -1
}

// Каталог, в котором лежит id; подряд идущие соседи открывают его один раз. Живёт до следующего вызова.
fn (mut a App) parent_dir(id u32, create bool) i64 {
	p := a.x.at(id).parent
	if a.dir_id == p {
		return a.dir_fd
	}
	mut fd := a.open_id(p)
	if fd == enoent && create && a.x.at(p).parent != p {
		above := a.parent_dir(p, true)
		if above < 0 {
			return above
		}
		r := sys_mkdir(int(above), a.x.name_of(p))
		if r < 0 && r != eexist {
			return r
		}
		fd = a.open_id(p)
	}
	if fd < 0 {
		return fd
	}
	a.drop_dir()
	a.dir_id = p
	a.dir_fd = int(fd)
	return fd
}

fn (a &App) has_files(root int) bool {
	for id in a.cfg.folders.len .. a.x.ents.len {
		if a.x.at(u32(id)).state == .live && a.x.root_of(u32(id)) == u32(root) {
			return true
		}
	}
	return false
}

fn make_dirs(p string) {
	for i in 1 .. p.len {
		if p[i] == `/` {
			sys_mkdir(cwd, cut(p, 0, i))
		}
	}
}

// Пустой или пропавший корень, в котором были файлы, скорее не подключён, чем очищен.
fn (mut a App) alive(f int) bool {
	root := a.cfg.folders[f].root
	mut full := sys_filled(root)
	if full == enoent && !a.has_files(f) {
		make_dirs(root)
		sys_mkdir(cwd, root)
		full = sys_filled(root)
	}
	if full == 0 && a.has_files(f) {
		a.stop_folder(f, 'folder became empty: not telling the peer to delete everything')
	} else if full == enoent {
		a.stop_folder(f, 'folder disappeared')
	} else if full < 0 {
		a.stop_folder_with(f, full)
	} else if sys_dev(root) != sys_dev(a.dirs.versions) {
		// Переименование в архив, syncfs пачки и порядок записи журнала верны в пределах одной ФС.
		a.stop_folder(f, 'not on the same filesystem as old versions')
	} else {
		return true
	}
	return false
}

fn (mut a App) scan_all() {
	for f in 0 .. a.cfg.folders.len {
		if a.cfg.folders[f].stopped || !a.alive(f) {
			continue
		}
		dir := a.open_id(u32(f))
		a.path.clear()
		e := if dir < 0 { dir } else { a.scan_dir(f, u32(f), int(dir), gate_open, true) }
		if dir >= 0 {
			sys_close(int(dir))
		}
		if e < 0 {
			a.stop_folder_with(f, e)
		}
	}
	a.rescan = false
	a.starting = false
	a.j.save()
}

fn (mut a App) mark_dirty(id u32) {
	a.last_event = sys_mono()
	if a.first_event < 0 {
		a.first_event = a.last_event
	}
	mut e := a.x.at(id)
	if e.dirty {
		return
	}
	e.dirty = true
	a.dirty << id
}

// Там важен порядок: ссылка не должна обогнать объекты, на которые указывает.
fn (a &App) in_git(id u32) bool {
	mut up := id
	for a.x.at(up).parent != up {
		up = a.x.at(up).parent
		if a.x.name_of(up).ends_with('.git') {
			return true
		}
	}
	return false
}

fn (mut a App) hurry(id u32) {
	if a.in_git(id) {
		return
	}
	a.mark_dirty(id)
	mut e := a.x.at(id)
	if e.hot {
		return
	}
	e.hot = true
	a.quick << id
}

fn (mut a App) read_events() {
	for {
		n := sys_read(a.ino, a.events.data, a.events.len)
		if n <= 0 {
			return
		}
		mut c := cur(view(a.events.data, int(n)))
		for c.left() > 0 {
			wd := c.u32()
			mask := c.u32()
			c.u32()
			name := c.get(c.u32())
			a.on_event(wd, mask, cut(name, 0, max(name.index_u8(0), 0)))
		}
	}
}

fn (mut a App) on_event(wd u32, mask u32, name string) {
	if mask & in_q_overflow != 0 {
		a.rescan = true
		return
	}
	id := if wd < u32(a.wds.len) { a.wds[wd] } else { nil_id }
	if id == nil_id {
		return
	}
	mut e := a.x.at(id)
	if mask & in_ignored != 0 {
		a.wds[wd] = nil_id
		e.wd = -1
		a.mark_dirty(e.parent)
		return
	}
	if mask & in_move_self != 0 && e.parent == id {
		a.unwatch(id)
		a.mark_dirty(id)
		return
	}
	if name.len == 0 || is_temp(name) {
		return
	}
	known := a.x.find_child(id, name)
	isdir := mask & in_isdir != 0
	closed := !isdir && mask & in_close_write != 0
	if known != nil_id {
		if isdir && mask & in_moved_from != 0 {
			a.unwatch(known)
		}
		if !isdir && a.x.at(known).state == .live {
			a.mark_dirty(known)
			if mask & in_modify != 0 {
				a.x.at(known).mode |= touched
			}
			if closed || mask & in_moved_to != 0 {
				a.hurry(known)
			}
			return
		}
	} else if mask & (in_delete | in_moved_from) != 0 {
		return
	}
	a.path.clear()
	a.x.put_path(mut a.path, id)
	enter_path(mut a.path, a.path.len, name)
	if a.cfg.folders[a.x.root_of(id)].rules.gate(bytes_of(a.path), isdir) == gate_shut {
		return
	}
	a.mark_dirty(id)
	// Новое имя ждёт удаления старого: вместе с ним получатель возьмёт содержимое у себя.
	if closed {
		a.hurry(a.x.intern(id, name))
	}
}

fn (mut a App) scan_one(id u32) bool {
	dir := a.parent_dir(id, false)
	if dir < 0 {
		return false
	}
	name := a.x.name_of(id)
	mut m := Meta{}
	r := sys_stat(int(dir), name, &m)
	if (r < 0 && r != enoent) || (r == 0 && m.kind == .dir) {
		return false
	}
	if r < 0 || m.kind == .other {
		a.bury(id)
		return true
	}
	a.observe(id, m, int(dir), name)
	a.revive(a.x.at(id).parent)
	return true
}

fn (mut a App) alive_folders() []bool {
	return []bool{len: a.cfg.folders.len, init: !a.cfg.folders[index].stopped && a.alive(index)}
}

fn (mut a App) flush_quick() {
	ok := a.alive_folders()
	list := a.quick.clone()
	a.quick.clear()
	for id in list {
		if ok[a.x.root_of(id)] && !a.scan_one(id) {
			a.mark_dirty(a.x.at(id).parent)
		}
	}
	unsafe {
		ok.free()
		list.free()
	}
	a.drop_dir()
	a.j.save()
}

fn (mut a App) flush_dirty() {
	a.first_event = -1
	ok := a.alive_folders()
	list := a.dirty.clone()
	a.dirty.clear()
	for id in list {
		mut e := a.x.at(id)
		e.dirty = false
		e.hot = false
		f := int(a.x.root_of(id))
		if !ok[f] {
			continue
		}
		if e.kind != .dir {
			if !a.scan_one(id) {
				a.mark_dirty(e.parent)
			}
			continue
		}
		a.path.clear()
		a.x.put_path(mut a.path, id)
		dir := a.open_id(id)
		mut res := dir
		if dir >= 0 {
			res = a.scan_dir(f, id, int(dir), a.cfg.folders[f].rules.gate(bytes_of(a.path), true), false)
			sys_close(int(dir))
			// Обход мог завести новые записи, и старый указатель уже не годится.
			e = a.x.at(id)
		}
		if res < 0 && e.parent != id && e.state == .live {
			a.mark_dirty(e.parent)
		}
	}
	unsafe {
		ok.free()
		list.free()
	}
	a.drop_dir()
	a.j.save()
}
