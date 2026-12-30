// Правила папки: сначала открыто всё, строка с `!` закрывает, без него открывает, решает последнее совпавшее.
module main

enum Where as u8 {
	name  // без `/`: сравнивается с именем на любом уровне
	depth // `/a/b`: только пути этой глубины
	path  // `/a/**/b`: весь путь
}

struct Pat {
	dir   bool
	at    Where
	depth int
	text  string
mut:
	open bool
}

// apart — пути, закрытые безусловно: другие папки и своё состояние.
struct Rules {
mut:
	pats  []Pat    = growing[Pat](8)
	apart []string = growing[string](4)
}

// Ответ для пути. Не меньше нуля — каталог закрыт, но в глубину ведёт правило не раньше этого.
const gate_open = -1
const gate_shut = -2

fn in_class(set string, ch u8) bool {
	neg := set[0] == `!` || set[0] == `^`
	mut i := if neg { 1 } else { 0 }
	mut hit := false
	for i < set.len {
		if i + 2 < set.len && set[i + 1] == `-` {
			if set[i] <= ch && ch <= set[i + 2] {
				hit = true
			}
			i += 3
		} else {
			if set[i] == ch {
				hit = true
			}
			i++
		}
	}
	return hit != neg && ch != `/`
}

// `*` и `?` не переходят через `/`, `**` переходит, а `**/` может не совпасть ни с чем.
fn glob(pat string, text string) bool {
	mut p, mut s := 0, 0
	for p < pat.len {
		ch := pat[p]
		if ch == `*` {
			deep := p + 1 < pat.len && pat[p + 1] == `*`
			rest := cut(pat, if deep { p + 2 } else { p + 1 }, pat.len)
			if rest.len == 0 {
				return deep || !cut(text, s, text.len).contains_u8(`/`)
			}
			if deep && rest[0] == `/` && glob(cut(rest, 1, rest.len), cut(text, s, text.len)) {
				return true
			}
			for i in s .. text.len + 1 {
				if glob(rest, cut(text, i, text.len)) {
					return true
				}
				if !deep && i < text.len && text[i] == `/` {
					return false
				}
			}
			return false
		}
		if s == text.len {
			return false
		}
		mut end := pat.len
		if ch == `[` {
			end = p + 2
			for end < pat.len && pat[end] != `]` {
				end++
			}
		}
		if end < pat.len {
			if !in_class(cut(pat, p + 1, end), text[s]) {
				return false
			}
			p = end + 1
		} else if ch == `?` {
			if text[s] == `/` {
				return false
			}
			p++
		} else {
			if ch == `\\` && p + 1 < pat.len {
				p++
			}
			if text[s] != pat[p] {
				return false
			}
			p++
		}
		s++
	}
	return s == text.len
}

fn depth_of(path string) int {
	mut n := 1
	for ch in path {
		if ch == `/` {
			n++
		}
	}
	return n
}

// none, если такое правило не поддерживается.
fn new_pat(line string) ?Pat {
	opens := line[0] != `!`
	mut p := cut(line, if opens { 0 } else { 1 }, line.len)
	dir := p.ends_with('/')
	if dir {
		p = cut(p, 0, p.len - 1)
	}
	root := p.starts_with('/')
	if root {
		p = cut(p, 1, p.len)
	}
	// В git скобки буквальны, в Mutagen — перечисление: молча выбрать одно значило бы не закрыть нужное.
	if p.contains_u8(`{`) {
		return none
	}
	mut at := 0
	for {
		part := next_part(p, mut at, `/`) or { break }
		if part.len == 0 || part == '.' || part == '..' || (part != '**' && part.contains('**')) {
			return none
		}
	}
	return Pat{
		open:  opens
		dir:   dir
		at:    if !root && !p.contains_u8(`/`) {
			Where.name
		} else if p.contains('**') {
			Where.path
		} else {
			Where.depth
		}
		depth: depth_of(p)
		text:  p.clone()
	}
}

fn (mut r Rules) set_apart(path string) {
	if path.len > 0 {
		r.apart << path.clone()
	}
}

// Может ли по образцу text совпасть что-то внутри каталога path.
fn leads(text string, path string) bool {
	mut t, mut n := 0, 0
	for {
		part := next_part(text, mut t, `/`) or { break }
		name := next_part(path, mut n, `/`) or { break }
		if part == '**' {
			return true
		}
		if t > text.len || !glob(part, name) {
			return false
		}
		if n > path.len {
			return true
		}
	}
	return false
}

fn (r &Rules) sum(seed u64) u64 {
	mut sum := seed
	for p in r.pats {
		kind := [u8(p.open), u8(p.dir), u8(p.at == .name)]!
		sum = xxh64(p.text, xxh64(view(&kind[0], 3), sum))
	}
	for a in r.apart {
		sum = xxh64(a, sum)
	}
	return sum
}

fn (p &Pat) hits(path string, name string, level int) bool {
	return match p.at {
		.name { glob(p.text, name) }
		.path { glob(p.text, path) }
		.depth { p.depth == level && glob(p.text, path) }
	}
}

// Что с path, если с каталогом над ним — up.
fn (r &Rules) step(up int, path string, dir bool) int {
	if up == gate_shut {
		return gate_shut
	}
	for a in r.apart {
		if a == path {
			return gate_shut
		}
	}
	name := cut(path, path.last_index_u8(`/`) + 1, path.len)
	level := depth_of(path)
	mut from := if up == gate_open { 0 } else { up }
	mut opened := up == gate_open
	for i := r.pats.len - 1; i >= from; i-- {
		p := unsafe { &r.pats[i] }
		// Имя не открывает ничего в закрытом каталоге: ради него пришлось бы обходить все.
		if (p.dir && !dir) || (p.at == .name && p.open && up != gate_open) || !p.hits(path, name, level) {
			continue
		}
		if p.open {
			return gate_open
		}
		from = i + 1
		opened = false
		break
	}
	if opened {
		return gate_open
	}
	if !dir {
		return gate_shut
	}
	for k in from .. r.pats.len {
		p := unsafe { &r.pats[k] }
		if p.open && p.at != .name && leads(p.text, path) {
			return from
		}
	}
	return gate_shut
}

// То же от корня папки.
fn (r &Rules) gate(path string, dir bool) int {
	mut g := gate_open
	for i in 1 .. path.len + 1 {
		if i == path.len || path[i] == `/` {
			g = r.step(g, cut(path, 0, i), dir || i < path.len)
		}
	}
	return g
}
