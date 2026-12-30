// Что начнёт и что перестанет синхронизироваться с новой настройкой.
module main

import os

struct At {
	rules &Rules
	gate  int
}

struct Walk {
	root string
mut:
	path    []u8 // от корня папки, общий для всей рекурсии
	out     []u8
	removed bool
	files   i64
	size    u64
}

fn (at At) step(path string, dir bool) At {
	return At{at.rules, at.rules.step(at.gate, path, dir)}
}

fn names_in(dir string) []string {
	mut list := os.ls(dir) or { return [] }
	list.sort()
	return list
}

fn (w &Walk) names() []string {
	return names_in('${w.root}/${bytes_of(w.path)}')
}

// Переходит к имени; none, если его уже нет.
fn (mut w Walk) enter(base int, name string) ?Meta {
	enter_path(mut w.path, base, name)
	mut m := Meta{}
	if sys_stat(cwd, '${w.root}/${bytes_of(w.path)}', &m) < 0 {
		return none
	}
	return m
}

fn (mut w Walk) total(at At) {
	base := w.path.len
	for name in w.names() {
		m := w.enter(base, name) or { continue }
		inner := at.step(bytes_of(w.path), m.kind == .dir)
		if inner.gate == gate_shut {
			continue
		}
		if m.kind == .dir {
			w.total(inner)
		} else {
			w.files++
			w.size += m.size
		}
	}
	w.path.trim(base)
}

fn (mut w Walk) walk(old At, new At) {
	base := w.path.len
	for name in w.names() {
		m := w.enter(base, name) or { continue }
		dir := m.kind == .dir
		was := old.step(bytes_of(w.path), dir)
		now := new.step(bytes_of(w.path), dir)
		gone := now.gate == gate_shut
		if (was.gate == gate_shut) == gone {
			if dir && !gone {
				w.walk(was, now)
			}
			continue
		}
		if gone {
			w.removed = true
		}
		put(mut w.out, if gone { '    - ' } else { '    + ' })
		put(mut w.out, bytes_of(w.path))
		if dir {
			w.files = 0
			w.size = 0
			w.total(if gone { was } else { now })
			put(mut w.out, '/  (files: ${w.files}, MB: ${(w.size + 999999) / 1000000})')
		}
		w.out << `\n`
	}
	w.path.trim(base)
}

// Список old пуст, если действующей настройки ещё нет.
fn check(old []Folder, new []Folder) {
	nothing := Rules{}
	mut same := true
	mut removed := false
	for f in new {
		k := folder_named(old, f.name)
		was := if k < 0 { At{&nothing, gate_shut} } else { At{&old[k].rules, gate_open} }
		mut w := Walk{
			root: f.root
		}
		w.walk(was, At{&f.rules, gate_open})
		removed = removed || w.removed
		if k >= 0 && w.out.len == 0 {
			continue
		}
		same = false
		note := if k >= 0 {
			''
		} else if is_dir(f.root) {
			'  new'
		} else {
			'  new, no such directory here, it will be created'
		}
		sys_write(1, '${show(f.name)}${note}\n')
		sys_write(1, bytes_of(w.out))
	}
	for f in old {
		if folder_named(new, f.name) < 0 {
			same = false
			removed = true
			sys_write(1, '${show(f.name)}  is not synced anymore\n')
		}
	}
	if same {
		sys_write(1, 'same files\n')
	}
	if removed {
		sys_write(1, 'What stops syncing stays on both machines.\n')
	}
}
