// Настройка: один файл на все машины. Копия последнего годного лежит в dirs.state на случай ошибки в нём.
module main

const port = 22100

// name — путь от домашнего каталога, у самого домашнего пуст: по нему папку узнают обе стороны.
struct Folder {
	name string
	root string
mut:
	rules   Rules
	stopped bool
	err     []u8 = growing[u8](64)
}

struct Host {
	name string
	ip   u32
	port int
}

struct Config {
mut:
	us      Host
	peer    Host
	hash    u64
	folders []Folder = growing[Folder](8)
}

// Где что лежит на этой машине.
struct Dirs {
	home     string
	state    string
	versions string
mut:
	file string
}

fn (mut c Config) release() {
	unsafe {
		c.us.name.free()
		c.peer.name.free()
		for mut f in c.folders {
			f.name.free()
			f.root.free()
			for p in f.rules.pats {
				p.text.free()
			}
			f.rules.pats.free()
			f.rules.apart.free()
			f.err.free()
		}
		c.folders.free()
	}
}

fn show(name string) string {
	return if name.starts_with('/') {
		name.clone()
	} else if name.len > 0 {
		'~/${name}'
	} else {
		'~'
	}
}

fn trim_slashes(s string) string {
	mut n := s.len
	for n > 0 && s[n - 1] == `/` {
		n--
	}
	return cut(s, 0, n)
}

// Часть path ниже каталога dir; пусто, если он не внутри.
fn below(dir string, path string) string {
	n := if dir.ends_with('/') { dir.len - 1 } else { dir.len }
	inside := path.len > n + 1 && path[n] == `/` && cut(path, 0, n) == cut(dir, 0, n)
	return cut(path, if inside { n + 1 } else { path.len }, path.len)
}

fn real(path string) string {
	mut buf := [4096]u8{}
	n := sys_realpath(path, &buf[0], buf.len)
	return if n < 0 { path.clone() } else { view(&buf[0], int(n)).clone() }
}

// `#` начинает примечание в начале строки и после пробела, `\#` — просто знак.
fn uncomment(line string) string {
	for i in 0 .. line.len {
		if line[i] == `#` && (i == 0 || line[i - 1].is_space()) {
			return trim(cut(line, 0, i))
		}
	}
	return trim(line)
}

fn folder_named(list []Folder, name string) int {
	for i, f in list {
		if f.name == name {
			return i
		}
	}
	return -1
}

// Дальше пустая строка в ответе — успех, иначе текст ошибки.

fn (mut c Config) add_folder(home string, head string) string {
	mut path := growing[u8](head.len + 1)
	defer {
		unsafe { path.free() }
	}
	for i in 0 .. head.len {
		if head[i] != `\\` || i + 1 == head.len || head[i + 1] != `#` {
			path << head[i]
		}
	}
	p := bytes_of(path)
	mut from := 0
	if p == '~' || p.starts_with('~/') {
		from = 1
		for from < p.len && p[from] == `/` {
			from++
		}
	} else if p.len < 2 || p[0] != `/` {
		return 'unknown section: [${p}]'
	}
	name := trim_slashes(cut(p, from, p.len))
	mut at := 0
	for {
		part := next_part(name, mut at, `/`) or { break }
		if part == '.' || part == '..' {
			return 'folder path has . or .. in it'
		}
	}
	full := if name.starts_with('/') {
		name.clone()
	} else if name.len == 0 {
		home.clone()
	} else {
		'${home}/${name}'
	}
	root := real(full)
	unsafe { full.free() }
	for f in c.folders {
		if f.root == root {
			unsafe { root.free() }
			return 'duplicate folder ${head}'
		}
	}
	c.folders << Folder{
		name: name.clone()
		root: root
	}
	return ''
}

fn port_of(s string) int {
	mut n := 0
	for ch in s {
		if !ch.is_digit() {
			return -1
		}
		n = n * 10 + int(ch - `0`)
		if n > 65535 {
			return -1
		}
	}
	return if s.len == 0 { -1 } else { n }
}

// Порт указывают, только если он не обычный.
fn add_host(mut hosts []Host, line string) string {
	eq := line.index_u8(`=`)
	if eq < 0 {
		return 'expected: name = address'
	}
	name := trim(cut(line, 0, eq))
	addr := trim(cut(line, eq + 1, line.len))
	for h in hosts {
		if h.name == name {
			return 'duplicate host ${name}'
		}
	}
	colon := addr.index_u8(`:`)
	ip := sys_ip(cut(addr, 0, if colon < 0 { addr.len } else { colon }))
	num := if colon < 0 { port } else { port_of(cut(addr, colon + 1, addr.len)) }
	if ip < 0 || num < 0 {
		return 'expected an IPv4 address, not ${addr}'
	}
	hosts << Host{
		name: name.clone()
		ip:   u32(ip)
		port: num
	}
	return ''
}

// Правила общие, затем свои; закрыты и другие папки внутри этой.
fn (mut c Config) finish_folder(i int, common []Pat, own_dirs []string) string {
	mut f := unsafe { &c.folders[i] }
	mut all := Rules{}
	for p in common {
		all.pats << Pat{
			...p
			text: p.text.clone()
		}
	}
	own := f.rules.pats
	// Скорее всего, хотели «только это», а синхронизировалось бы всё.
	wrong := own.len > 0 && own[0].open && all.gate(own[0].text, true) == gate_open
	for p in own {
		all.pats << p
	}
	for other in c.folders {
		all.set_apart(below(f.root, other.root))
	}
	for dir in own_dirs {
		all.set_apart(below(f.root, dir))
	}
	unsafe {
		own.free()
		f.rules.apart.free()
	}
	f.rules = all
	if !wrong {
		return ''
	}
	shown := show(f.name)
	defer {
		unsafe { shown.free() }
	}
	return '[${shown}]: ${all.pats[common.len].text} is synced anyway; to sync only what is named, start with !/*'
}

enum Section {
	none
	hosts
	ignore
	folder
}

fn (mut c Config) add_line(line string, mut section &Section, mut hosts []Host, mut common []Pat, home string) string {
	if line.len > 1 && line[0] == `[` && line[line.len - 1] == `]` {
		head := cut(line, 1, line.len - 1)
		next := match head {
			'hosts' { Section.hosts }
			'ignore' { Section.ignore }
			else { Section.folder }
		}
		unsafe {
			*section = next
		}
		return if next == .folder { c.add_folder(home, head) } else { '' }
	}
	match *section {
		.none {
			return 'line before the first section'
		}
		.hosts {
			return add_host(mut hosts, line)
		}
		.ignore, .folder {
			mut p := new_pat(line) or { return 'unsupported rule: ${line}' }
			if *section == .folder {
				c.folders[c.folders.len - 1].rules.pats << p
				return ''
			}
			opens := p.open
			p.open = false
			common << p
			return if opens { '' } else { '[ignore] lines go without !' }
		}
	}
}

fn (mut c Config) parse(file string, text string, own_name string, dirs &Dirs) string {
	mut section := Section.none
	mut hosts := growing[Host](2)
	mut common := growing[Pat](8)
	defer {
		unsafe {
			for h in hosts {
				h.name.free()
			}
			hosts.free()
			for p in common {
				p.text.free()
			}
			common.free()
		}
	}
	mut at, mut n := 0, 0
	for {
		raw := next_part(text, mut at, `\n`) or { break }
		n++
		line := uncomment(raw)
		if line.len == 0 {
			continue
		}
		bad := c.add_line(line, mut &section, mut hosts, mut common, dirs.home)
		if bad.len > 0 {
			defer {
				unsafe { bad.free() }
			}
			return '${file}:${n}: ${bad}'
		}
	}
	mut own := -1
	for i, h in hosts {
		if h.name == own_name {
			own = i
		}
	}
	if own < 0 {
		return '${file}: this machine, ${own_name}, is not in [hosts]'
	}
	if hosts.len != 2 {
		return '${file}: [hosts] should have exactly two machines for now'
	}
	if c.folders.len == 0 {
		return '${file}: no folders'
	}
	own_dirs := [real(dirs.state), real(dirs.versions)]
	defer {
		unsafe { own_dirs.free() }
	}
	for f in 0 .. c.folders.len {
		bad := c.finish_folder(f, common, own_dirs)
		if bad.len > 0 {
			defer {
				unsafe { bad.free() }
			}
			return '${file}: ${bad}'
		}
	}
	c.us = Host{
		...hosts[own]
		name: hosts[own].name.clone()
	}
	c.peer = Host{
		...hosts[1 - own]
		name: hosts[1 - own].name.clone()
	}
	c.hash = xxh64(text, 0)
	return ''
}

// Дописывает к out весь файл.
fn read_file(path string, mut out []u8) i64 {
	fd := sys_open(path)
	if fd < 0 {
		return fd
	}
	defer {
		sys_close(int(fd))
	}
	for {
		out.ensure_cap(out.len + 65536)
		n := sys_read(int(fd), unsafe { &u8(out.data) + out.len }, out.cap - out.len)
		if n <= 0 {
			return n
		}
		unsafe { out.grow_len(int(n)) }
	}
	return 0
}

fn write_atomic(path string, text string) i64 {
	tmp := '${path}.new'
	defer {
		unsafe { tmp.free() }
	}
	sys_unlink(cwd, tmp)
	fd := sys_create(cwd, tmp, 0o600)
	if fd < 0 {
		return fd
	}
	r := sys_write(int(fd), text)
	sys_close(int(fd))
	return if r < 0 { r } else { sys_rename(cwd, tmp, cwd, path, 0) }
}

// Файл без последствий для работающей программы.
fn (mut c Config) draft(file string, own_name string, dirs &Dirs, keep bool) string {
	mut text := growing[u8](4096)
	defer {
		unsafe { text.free() }
	}
	if read_file(file, mut text) < 0 {
		return '${file}: cannot read'
	}
	bad := c.parse(file, bytes_of(text), own_name, dirs)
	if bad.len == 0 && keep && write_atomic(dirs.active(), bytes_of(text)) < 0 {
		return '${dirs.active()}: cannot write'
	}
	return bad
}

fn (d &Dirs) active() string {
	return '${d.state}/config'
}

fn exists(path string) bool {
	mut m := Meta{}
	return sys_stat(cwd, path, &m) >= 0
}

fn is_dir(path string) bool {
	mut m := Meta{}
	return sys_stat(cwd, path, &m) >= 0 && m.kind == .dir
}
