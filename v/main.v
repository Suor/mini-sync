// mini-sync: один поток, poll на события ФС, пира и управляющий сокет.
module main

import math { max, min }
import os

const settle = 1000
const settle_max = 10000
// Очередь inotify читается не чаще: ядро склеивает повторы, пока её не читают. После затишья шаг растёт от нуля.
const events_every = i64(250)
const reconnect = i64(15000)
const tick_every = 60000
const rescan_every = 3600000
const cleanup_every = 86400000

const pollin = i16(1)
const pollout = i16(4)

// Массивы, живущие дольше вызова, создаёт growing, остальное освобождается там же, где получено.
struct App {
	Scan
	Pull
	Net
mut:
	cfg        Config
	dirs       Dirs
	x          Index = new_index()
	j          Journal
	me         int
	config_err string
}

fn column(mut out []u8, s string, width int) {
	put(mut out, s)
	for _ in s.len .. width {
		out << ` `
	}
}

fn column_int(mut out []u8, n int, width int) {
	at := out.len
	put_int(mut out, n)
	for out.len < at + width {
		out << ` `
	}
}

struct Count {
mut:
	files     int
	waits     int
	errors    int
	conflicts int
}

fn (mut a App) put_status(mut out []u8) {
	mut watches := 0
	for w in a.wds {
		if w != nil_id {
			watches++
		}
	}
	quiet := a.peer.has_synced && a.changed.len == 0
		&& a.outb.len == 0
	put(mut out, 'peer=')
	put(mut out, if !a.greeted {
		'offline'
	} else if quiet {
		'online'
	} else {
		'syncing'
	})
	put(mut out, ' watches=')
	put_int(mut out, watches)
	put(mut out, ' pending=')
	put_int(mut out, a.dirty.len)
	out << `\n`
	if a.config_err.len > 0 {
		put(mut out, '    previous config stays in force: ')
		put(mut out, a.config_err)
		out << `\n`
	}
	if a.watch_err < 0 {
		put(mut out, '    inotify: errno ')
		put_int(mut out, -a.watch_err)
		out << `\n`
	}
	mut counts := []Count{len: a.cfg.folders.len}
	mut copies := growing[u32](16)
	defer {
		unsafe {
			counts.free()
			copies.free()
		}
	}
	any := a.x.names_have('.sync-conflict-')
	// Соседи обычно из одного каталога.
	mut up, mut root := nil_id, u32(0)
	for i in a.cfg.folders.len .. a.x.ents.len {
		id := u32(i)
		e := a.x.at(id)
		if e.state != .live || e.kind == .dir {
			continue
		}
		if e.parent != up {
			up, root = e.parent, a.x.root_of(id)
		}
		counts[root].files++
		if any && a.x.name_of(id).contains('.sync-conflict-') {
			counts[root].conflicts++
			copies << id
		}
	}
	for n in a.needs {
		if n.st != .done {
			counts[a.x.root_of(n.id)].waits++
		}
		if n.st == .failed {
			counts[a.x.root_of(n.id)].errors++
		}
	}
	for f, d in a.cfg.folders {
		name := show(d.name)
		column(mut out, name, 32)
		unsafe { name.free() }
		column(mut out, if d.stopped { ' stopped' } else { ' ok' }, 11)
		put(mut out, ' files=')
		column_int(mut out, counts[f].files, 7)
		put(mut out, ' need=')
		column_int(mut out, counts[f].waits, 5)
		put(mut out, ' errors=')
		put_int(mut out, counts[f].errors)
		if counts[f].conflicts > 0 {
			put(mut out, '  conflicts=')
			put_int(mut out, counts[f].conflicts)
			put(mut out, ' ⚠ RESOLVE')
		}
		out << `\n`
		if d.stopped {
			put(mut out, '    ')
			put(mut out, bytes_of(d.err))
			out << `\n`
		}
		for id in copies {
			if a.x.root_of(id) == u32(f) {
				put(mut out, '    ')
				a.x.put_path(mut out, id)
				out << `\n`
			}
		}
		for n in a.needs {
			if n.st != .failed || a.x.root_of(n.id) != u32(f) {
				continue
			}
			put(mut out, '    ')
			a.x.put_path(mut out, n.id)
			put(mut out, ': ')
			put_error(mut out, n.err)
			out << `\n`
		}
	}
}

fn (mut a App) control(fd int) {
	mut buf := [1024]u8{}
	mut len := 0
	for len < buf.len && !view(&buf[0], len).contains_u8(`\n`) {
		n := sys_read(fd, unsafe { &buf[0] + len }, buf.len - len)
		if n <= 0 {
			break
		}
		len += int(n)
	}
	line := trim(view(&buf[0], len))
	mut at := 0
	cmd := next_part(line, mut at, ` `) or { '' }
	arg := cut(line, min(at, line.len), line.len)
	mut out := growing[u8](4096)
	match cmd {
		'status' {
			a.put_status(mut out)
		}
		'rescan' {
			a.rescan = true
			put(mut out, 'ok\n')
		}
		'list' {
			for i in a.cfg.folders.len .. a.x.ents.len {
				id := u32(i)
				if a.x.at(id).state != .live || a.cfg.folders[a.x.root_of(id)].name != arg {
					continue
				}
				a.x.put_path(mut out, id)
				put(mut out, if a.x.at(id).kind == .dir { '/\n' } else { '\n' })
			}
		}
		else {
			put(mut out, '?\n')
		}
	}
	sys_write(fd, bytes_of(out))
	sys_close(fd)
	unsafe { out.free() }
}

// Прореживает архив: первый час — по версии на 30 с, сутки — на час, месяц — на день, старше — ничего.
fn clean_versions(dir string) {
	now := now_secs()
	// Список отсортирован, поэтому версии одного файла идут от старых к новым.
	list := names_in(dir)
	mut kept := map[u64]i64{}
	for name in list {
		full := '${dir}/${name}'
		defer {
			unsafe { full.free() }
		}
		if is_dir(full) {
			clean_versions(full)
			sys_rmdir(cwd, full)
			continue
		}
		i := name.last_index_u8(`~`)
		if i < 0 || name.len < i + 16 {
			continue
		}
		at := sys_parse_stamp(cut(name, i + 1, i + 16))
		if at < 0 {
			continue
		}
		key := xxh64(cut(name, i + 16, name.len), xxh64(cut(name, 0, i), 0))
		age := now - at
		step := if age < 3600 {
			30
		} else if age < 86400 {
			3600
		} else {
			86400
		}
		last := kept[key] or { i64(min_i64 / 2) }
		if age > 30 * 86400 || at - last < step {
			sys_unlink(cwd, full)
		} else {
			kept[key] = at
		}
	}
	unsafe {
		list.free()
		kept.free()
	}
}

// Начинает заново с новой настройкой; негодная не меняет ничего.
fn (mut a App) reload() {
	mut new := &Config{}
	err := new.draft(a.dirs.file, a.cfg.us.name, a.dirs, false)
	if err.len == 0 && new.hash != a.cfg.hash {
		a.disconnect(e_config, true)
		a.j.save()
		sys_restart()
		die('restart failed')
	}
	new.release()
	unsafe { free(new) }
	if err.len > 0 && err != a.config_err {
		sys_write(2, 'previous config stays in force: ')
		say(err)
	}
	unsafe { a.config_err.free() }
	a.config_err = err
}

fn make_all(dir string) {
	make_dirs(dir)
	sys_mkdir(cwd, dir)
	if !is_dir(dir) {
		die('${dir}: cannot create')
	}
}

fn ask_daemon(sock string, line string) {
	fd := sys_unix(sock, false)
	if fd < 0 {
		die('daemon does not respond')
	}
	sys_write(int(fd), line)
	mut buf := [4096]u8{}
	for {
		n := sys_read(int(fd), &buf[0], buf.len)
		if n <= 0 {
			break
		}
		sys_write(1, view(&buf[0], int(n)))
	}
}

fn (mut a App) on_socket(revents i16) i64 {
	if a.peer.connected {
		return if revents & ~pollout != 0 { a.receive_all() } else { 0 }
	}
	e := sys_sock_error(a.peer.fd)
	if e == 0 {
		a.greet()
	}
	return e
}

fn (mut a App) accept_peer(listener int) {
	for {
		mut ip := u32(0)
		fd := int(sys_accept(listener, &ip))
		if fd < 0 {
			return
		}
		// Встречные вызовы: обе стороны должны оставить один и тот же, звонок старшего по имени.
		crossed := a.me == 1 && a.peer.connected && !a.greeted && !a.peer.incoming
		if ip != a.cfg.peer.ip || crossed {
			sys_close(fd)
			continue
		}
		// Старое соединение могло остаться от уснувшего ноутбука.
		a.disconnect(e_closed, true)
		sys_tune(fd)
		a.peer.fd = fd
		a.peer.incoming = true
		a.greet()
	}
}

// Следит за каталогом файла настройки; отдельно, потому что он может быть и синхронизируемым.
fn watch_config(file string) int {
	fd := int(sys_inotify())
	path := real(file)
	slash := path.last_index_u8(`/`)
	sys_watch(fd, if slash < 0 { '.' } else { cut(path, 0, slash + 1) }, in_close_write | in_moved_to)
	unsafe { path.free() }
	return fd
}

// Возвращает системе память, занятую под работу, которой сейчас нет.
fn (mut a App) rest() {
	give_back(mut a.inb)
	give_back(mut a.outb)
	give_back(mut a.serves)
	give_back(mut a.serve_hashes)
	give_back(mut a.changed)
	give_back(mut a.dirty)
	give_back(mut a.quick)
	give_back(mut a.subs)
	give_back(mut a.needs)
	give_back(mut a.late)
	give_back(mut a.dels)
	give_back(mut a.git_dels)
	give_back(mut a.j.buf)
	sys_trim()
}

fn (mut a App) run(ctl int) {
	mut listener := -1
	config_ino := watch_config(a.dirs.file)
	mut sum := u64(0)
	for d in a.cfg.folders {
		sum = d.rules.sum(xxh64(d.name, sum))
	}
	a.j.set_rules_hash(sum)
	a.scan_all()
	sys_trim()
	mut now := sys_mono()
	mut tick := now + tick_every
	mut next_scan := now + rescan_every
	mut cleanup := now
	mut dial := now
	mut next_events := now
	mut pace := i64(0)
	mut next_bind := now
	mut config_due := now
	// Разные сроки, чтобы встречные вызовы не сталкивались раз за разом.
	first_redial := if a.me == 1 { i64(1000) } else { i64(2000) }
	mut redial := first_redial
	waker := int(sys_waker())
	for {
		now = sys_mono()
		// Адрес может появиться позже программы: сеть при включении поднимается не сразу.
		if listener < 0 && now >= next_bind {
			next_bind = now + reconnect
			listener = int(max(sys_listen(a.cfg.us.ip, a.cfg.us.port), -1))
		}
		if now >= tick {
			tick = now + tick_every
			for mut d in a.cfg.folders {
				if d.stopped {
					a.rescan = true
				}
				d.stopped = false
			}
			a.retry_failed()
			a.rest()
		}
		if now >= next_scan || a.rescan {
			next_scan = now + rescan_every
			a.scan_all()
		}
		if now >= cleanup {
			cleanup = now + cleanup_every
			clean_versions(a.dirs.versions)
		}
		if config_due >= 0 && now >= config_due {
			config_due = -1
			a.reload()
		}
		if a.quick.len > 0 {
			a.flush_quick()
		}
		if a.first_event >= 0 && now >= min(a.last_event + settle, a.first_event + settle_max) {
			a.flush_dirty()
			a.retry_failed()
		}
		if a.peer.fd < 0 && now >= dial {
			dial = now + reconnect
			a.peer.fd = int(max(sys_connect(a.cfg.peer.ip, a.cfg.peer.port), -1))
		}
		if a.greeted {
			a.pull()
			a.feed()
		}
		if a.peer.connected && a.queued() > 0 {
			e := a.send_all()
			if e < 0 {
				a.disconnect(e, true)
			}
		}

		mut due := min(min(tick, next_scan), cleanup)
		if a.first_event >= 0 {
			due = min(due, min(a.last_event + settle, a.first_event + settle_max))
		}
		if a.peer.fd < 0 {
			due = min(due, dial)
		}
		if a.ready.len > 0 && a.peer.has_synced {
			due = min(due, a.ready_at + commit_every)
		}
		if listener < 0 {
			due = min(due, next_bind)
		}
		if config_due >= 0 {
			due = min(due, config_due)
		}
		calm := now >= next_events
		if !calm {
			due = min(due, next_events)
		}
		// Буфер ушёл весь, а слать ещё есть что: сокет об этом не разбудит.
		more := a.serve_head < a.serves.len || a.index_left()
		if a.rescan || (a.greeted && a.queued() == 0 && more) {
			due = now
		}
		want := if !a.peer.connected {
			pollout
		} else if a.queued() > 0 {
			pollin | pollout
		} else {
			pollin
		}
		fds := [
			PollFd{ fd: i32(if calm { a.ino } else { -1 }), events: pollin },
			PollFd{ fd: i32(ctl), events: pollin },
			PollFd{ fd: i32(listener), events: pollin },
			PollFd{ fd: i32(a.peer.fd), events: want },
			PollFd{ fd: i32(config_ino), events: pollin },
			PollFd{ fd: i32(waker), events: pollin },
		]!
		sys_poll(&fds[0], fds.len, max(due - sys_mono(), 0))

		if fds[5].revents != 0 {
			sys_read(waker, a.scratch.data, a.scratch.len)
			// Во сне часы соединения стоят: сам ноутбук ещё долго считал бы его живым.
			a.disconnect(e_woke, true)
			dial = sys_mono()
			redial = first_redial
			continue
		}
		if fds[0].revents != 0 {
			a.read_events()
			t := sys_mono()
			pace = if t > next_events + events_every { 0 } else { min(pace * 2 + 1, events_every) }
			next_events = t + pace
		}
		if fds[4].revents != 0 {
			for sys_read(config_ino, a.scratch.data, a.scratch.len) > 0 {
			}
			config_due = sys_mono() + settle
		}
		if fds[1].revents != 0 {
			c := sys_accept_unix(ctl)
			if c >= 0 {
				a.control(int(c))
			}
		}
		if fds[3].revents != 0 {
			e := a.on_socket(fds[3].revents)
			if e < 0 {
				if a.greeted || a.peer.incoming {
					redial = first_redial
				}
				dial = sys_mono() + redial
				redial = min(redial * 2, reconnect)
				a.disconnect(e, true)
			}
		}
		if fds[2].revents != 0 {
			a.accept_peer(listener)
		}
	}
}

fn main() {
	home := os.getenv('HOME')
	mut dirs := Dirs{
		home:     home
		state:    '${home}/.local/state/mini-sync'
		versions: '${home}/.local/share/mini-sync/versions'
		file:     '${home}/.config/mini-sync/config'
	}
	mut host := []u8{}
	read_file('/proc/sys/kernel/hostname', mut host)
	mut at := 0
	mut name := next_part(trim(bytes_of(host)), mut at, `.`) or { '' }
	mut args := os.args[1..].clone()
	for args.len > 2 && args[0] in ['-c', '-n'] {
		if args[0] == '-c' {
			dirs.file = args[1]
		} else {
			name = args[1]
		}
		args = args[2..].clone()
	}
	cmd := if args.len > 0 { args[0] } else { '' }
	sock := '${dirs.state}/sock'
	if args.len == 1 && cmd == 'check' {
		mut old, mut new := Config{}, Config{}
		mut err := ''
		if exists(dirs.active()) {
			err = old.draft(dirs.active(), name, dirs, false)
		}
		if err.len == 0 {
			err = new.draft(dirs.file, name, dirs, false)
		}
		if err.len > 0 {
			die(err)
		}
		check(old.folders, new.folders)
		return
	}
	if args.len == 1 && cmd in ['status', 'rescan'] {
		ask_daemon(sock, '${cmd}\n')
		return
	}
	if args.len == 2 && cmd == 'list' {
		// Оболочка раскрывает `~/` сама.
		folder := trim_slashes(args[1])
		inner := below(home, folder)
		ask_daemon(sock, 'list ${if folder == home || inner.len > 0 { inner } else { folder }}\n')
		return
	}
	if args.len != 1 || cmd != 'run' {
		say('mini-sync [-c FILE] [-n HOSTNAME] run | check | status | list FOLDER | rescan')
		exit(2)
	}
	// Клиент может уйти, не дочитав ответ.
	os.signal_ignore(.pipe)
	make_all(dirs.state)
	make_all(dirs.versions)
	if sys_lock('${dirs.state}/lock') < 0 {
		die('already running')
	}
	mut a := &App{
		dirs: dirs
	}
	// О негодном файле скажет `status`: из-за опечатки синхронизация не встаёт.
	err := a.cfg.draft(dirs.file, name, dirs, true)
	if err.len > 0 {
		a.cfg = Config{}
		if !exists(dirs.active()) || a.cfg.draft(dirs.active(), name, dirs, false).len > 0 {
			die(err)
		}
	}
	ctl := sys_unix(sock, true)
	if ctl < 0 {
		die('cannot create the control socket')
	}
	a.me = int(a.cfg.us.name > a.cfg.peer.name)
	a.ino = int(sys_inotify())
	for _ in a.cfg.folders {
		a.x.add_root()
	}
	a.j.path = '${dirs.state}/journal'
	a.j.open(mut a.x, a.cfg.folders)
	a.run(int(ctl))
}
