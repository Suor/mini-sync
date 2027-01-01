// Системные вызовы и коды ошибок. Строка — вид на байты: имена файлов бывают не в UTF-8.
module main

#flag -D_GNU_SOURCE
#include "@DIR/sys.c"

enum Kind as u8 {
	unknown
	file
	dir
	link
	other
}

// ino — только у файла, 0 — неизвестен.
struct Meta {
mut:
	size  u64
	mtime i64
	ino   u64
	mode  u16
	kind  Kind
}

struct PollFd {
	fd     i32
	events i16
mut:
	revents i16
}

// Бит в mode: содержимое сменилось при тех же размере и mtime, верить им нельзя.
const swapped = u16(0x8000)
// Писали после последней сверки. Не для пира и не для журнала.
const touched = u16(0x4000)

const enoent = i64(-2)
const eagain = i64(-11)
const eexist = i64(-17)
const enotempty = i64(-39)
// Свои причины идут за пределами errno.
const e_changed = i64(-1001)
const e_stopped = i64(-1002)
const e_peer = i64(-1003)
const e_wait = i64(-1004)
const e_torn = i64(-1006)
const e_closed = i64(-1007)
const e_wrong = i64(-1008)
const e_config = i64(-1009)
const e_woke = i64(-1010)

const noreplace = u32(1)
const exchange = u32(2)
// Вместо дескриптора каталога: путь полный.
const cwd = -100

const second = i64(1000000000)

fn C.ms_open_dir(root &u8, root_len int, rel &u8, rel_len int) i64
fn C.ms_open_sub(dir int, name &u8, name_len int) i64
fn C.ms_open_file(dir int, name &u8, name_len int) i64
fn C.ms_open(path &u8, path_len int) i64
fn C.ms_create(dir int, name &u8, name_len int, mode u16) i64
fn C.ms_append(path &u8, path_len int) i64
fn C.ms_close(fd int)
fn C.ms_stat(dir int, name &u8, name_len int, m voidptr) i64
fn C.ms_fstat(fd int, m voidptr) i64
fn C.ms_readlink(dir int, name &u8, name_len int, out &u8, n int) i64
fn C.ms_symlink(target &u8, target_len int, dir int, name &u8, name_len int) i64
fn C.ms_rename(d1 int, from &u8, from_len int, d2 int, to &u8, to_len int, flags u32) i64
fn C.ms_unlink(dir int, name &u8, name_len int) i64
fn C.ms_rmdir(dir int, name &u8, name_len int) i64
fn C.ms_mkdir(dir int, name &u8, name_len int) i64
fn C.ms_chmod(dir int, name &u8, name_len int, mode u16) i64
fn C.ms_utime(dir int, name &u8, name_len int, t i64) i64
fn C.ms_set_meta(fd int, was u16, mode u16, t i64) i64
fn C.ms_pread(fd int, b &u8, n int, off i64) i64
fn C.ms_pwrite(fd int, b &u8, b_len int, off i64) i64
fn C.ms_write(fd int, b &u8, b_len int) i64
fn C.ms_read(fd int, b &u8, n int) i64
fn C.ms_copy(src int, dst int, len i64) i64
fn C.ms_truncate(fd int, size i64) i64
fn C.ms_fsync(fd int) i64
fn C.ms_syncfs(fd int) i64
fn C.ms_dev(path &u8, path_len int) i64
fn C.ms_start_write(fd int)
fn C.ms_fsync_all(fds &int, res &i64, n int) bool
fn C.ms_filled(dir &u8, dir_len int) i64
fn C.ms_restart()
fn C.ms_getdents(fd int, b &u8, n int) i64
fn C.ms_realpath(path &u8, path_len int, out &u8, n int) i64
fn C.ms_lock(path &u8, path_len int) i64
fn C.ms_inotify() i64

fn C.ms_waker() i64
fn C.ms_watch(ino int, path &u8, path_len int, mask u32) i64
fn C.ms_unwatch(ino int, wd int)
fn C.ms_ip(s &u8, s_len int) i64
fn C.ms_listen(ip u32, port int) i64
fn C.ms_accept(l int, ip &u32) i64
fn C.ms_connect(ip u32, port int) i64
fn C.ms_sock_error(fd int) i64
fn C.ms_tune(fd int)
fn C.ms_recv(fd int, b &u8, n int) i64
fn C.ms_send(fd int, b &u8, b_len int) i64
fn C.ms_unix(path &u8, path_len int, serve bool) i64
fn C.ms_accept_unix(l int) i64
fn C.ms_poll(fds voidptr, n int, ms i64) i64
fn C.ms_now() i64
fn C.ms_now_secs() i64
fn C.memmem(s voidptr, n uint, part voidptr, part_len uint) voidptr
fn C.ms_mono() i64
fn C.ms_stamp(secs i64, out &u8, n int)
fn C.ms_parse_stamp(s &u8, s_len int) i64
fn C.ms_trim()

@[inline]
fn sys_open_dir(root string, rel string) i64 {
	return C.ms_open_dir(root.str, root.len, rel.str, rel.len)
}

@[inline]
fn sys_open_sub(dir int, name string) i64 {
	return C.ms_open_sub(dir, name.str, name.len)
}

@[inline]
fn sys_open_file(dir int, name string) i64 {
	return C.ms_open_file(dir, name.str, name.len)
}

@[inline]
fn sys_open(path string) i64 {
	return C.ms_open(path.str, path.len)
}

@[inline]
fn sys_create(dir int, name string, mode u16) i64 {
	return C.ms_create(dir, name.str, name.len, mode)
}

@[inline]
fn sys_append(path string) i64 {
	return C.ms_append(path.str, path.len)
}

@[inline]
fn sys_close(fd int) {
	C.ms_close(fd)
}

@[inline]
fn sys_stat(dir int, name string, m &Meta) i64 {
	return C.ms_stat(dir, name.str, name.len, m)
}

@[inline]
fn sys_fstat(fd int, m &Meta) i64 {
	return C.ms_fstat(fd, m)
}

@[inline]
fn sys_readlink(dir int, name string, out &u8, n int) i64 {
	return C.ms_readlink(dir, name.str, name.len, out, n)
}

@[inline]
fn sys_symlink(target string, dir int, name string) i64 {
	return C.ms_symlink(target.str, target.len, dir, name.str, name.len)
}

@[inline]
fn sys_rename(d1 int, from string, d2 int, to string, flags u32) i64 {
	return C.ms_rename(d1, from.str, from.len, d2, to.str, to.len, flags)
}

@[inline]
fn sys_unlink(dir int, name string) i64 {
	return C.ms_unlink(dir, name.str, name.len)
}

@[inline]
fn sys_rmdir(dir int, name string) i64 {
	return C.ms_rmdir(dir, name.str, name.len)
}

@[inline]
fn sys_mkdir(dir int, name string) i64 {
	return C.ms_mkdir(dir, name.str, name.len)
}

@[inline]
fn sys_chmod(dir int, name string, mode u16) i64 {
	return C.ms_chmod(dir, name.str, name.len, mode)
}

@[inline]
fn sys_utime(dir int, name string, t i64) i64 {
	return C.ms_utime(dir, name.str, name.len, t)
}

@[inline]
fn sys_set_meta(fd int, was u16, mode u16, t i64) i64 {
	return C.ms_set_meta(fd, was, mode, t)
}

@[inline]
fn sys_pread(fd int, b &u8, n int, off i64) i64 {
	return C.ms_pread(fd, b, n, off)
}

@[inline]
fn sys_pwrite(fd int, b string, off i64) i64 {
	return C.ms_pwrite(fd, b.str, b.len, off)
}

@[inline]
fn sys_write(fd int, b string) i64 {
	return C.ms_write(fd, b.str, b.len)
}

@[inline]
fn sys_read(fd int, b &u8, n int) i64 {
	return C.ms_read(fd, b, n)
}

@[inline]
fn sys_copy(src int, dst int, len i64) i64 {
	return C.ms_copy(src, dst, len)
}

@[inline]
fn sys_truncate(fd int, size i64) i64 {
	return C.ms_truncate(fd, size)
}

@[inline]
fn sys_fsync(fd int) i64 {
	return C.ms_fsync(fd)
}

@[inline]
fn sys_syncfs(fd int) i64 {
	return C.ms_syncfs(fd)
}

@[inline]
fn sys_dev(path string) i64 {
	return C.ms_dev(path.str, path.len)
}

@[inline]
fn sys_fsync_all(fds []int, mut res []i64) bool {
	return C.ms_fsync_all(fds.data, res.data, fds.len)
}

@[inline]
fn sys_start_write(fd int) {
	C.ms_start_write(fd)
}

@[inline]
fn sys_filled(dir string) i64 {
	return C.ms_filled(dir.str, dir.len)
}

@[inline]
fn sys_restart() {
	C.ms_restart()
}

@[inline]
fn sys_getdents(fd int, b &u8, n int) i64 {
	return C.ms_getdents(fd, b, n)
}

@[inline]
fn sys_realpath(path string, out &u8, n int) i64 {
	return C.ms_realpath(path.str, path.len, out, n)
}

@[inline]
fn sys_lock(path string) i64 {
	return C.ms_lock(path.str, path.len)
}

@[inline]
fn sys_inotify() i64 {
	return C.ms_inotify()
}

@[inline]
fn sys_waker() i64 {
	return C.ms_waker()
}

@[inline]
fn sys_watch(ino int, path string, mask u32) i64 {
	return C.ms_watch(ino, path.str, path.len, mask)
}

@[inline]
fn sys_unwatch(ino int, wd int) {
	C.ms_unwatch(ino, wd)
}

@[inline]
fn sys_ip(s string) i64 {
	return C.ms_ip(s.str, s.len)
}

@[inline]
fn sys_listen(ip u32, port int) i64 {
	return C.ms_listen(ip, port)
}

@[inline]
fn sys_accept(l int, ip &u32) i64 {
	return C.ms_accept(l, ip)
}

@[inline]
fn sys_connect(ip u32, port int) i64 {
	return C.ms_connect(ip, port)
}

@[inline]
fn sys_sock_error(fd int) i64 {
	return C.ms_sock_error(fd)
}

@[inline]
fn sys_tune(fd int) {
	C.ms_tune(fd)
}

@[inline]
fn sys_recv(fd int, b &u8, n int) i64 {
	return C.ms_recv(fd, b, n)
}

@[inline]
fn sys_send(fd int, b string) i64 {
	return C.ms_send(fd, b.str, b.len)
}

@[inline]
fn sys_unix(path string, serve bool) i64 {
	return C.ms_unix(path.str, path.len, serve)
}

@[inline]
fn sys_accept_unix(l int) i64 {
	return C.ms_accept_unix(l)
}

@[inline]
fn sys_poll(fds &PollFd, n int, ms i64) i64 {
	return C.ms_poll(fds, n, ms)
}

@[inline]
fn sys_now() i64 {
	return C.ms_now()
}

@[inline]
fn sys_mono() i64 {
	return C.ms_mono()
}

@[inline]
fn sys_stamp(secs i64, out &u8, n int) {
	C.ms_stamp(secs, out, n)
}

@[inline]
fn sys_parse_stamp(s string) i64 {
	return C.ms_parse_stamp(s.str, s.len)
}

@[inline]
fn sys_trim() {
	C.ms_trim()
}

fn now_secs() i64 {
	return C.ms_now_secs()
}

fn put_error(mut out []u8, e i64) {
	put(mut out, match e {
		e_changed { 'changed here' }
		e_stopped { 'folder is stopped' }
		e_peer { 'is changing at the peer' }
		e_wait { 'waits for its contents to be deleted' }
		e_torn { 'corrupted stream' }
		e_closed { 'connection closed' }
		e_wrong { 'wrong peer or version' }
		e_config { 'new config' }
		e_woke { 'woke up' }
		else { 'errno ' }
	})
	if e > e_changed {
		put_int(mut out, -e)
	}
}

fn say(text string) {
	sys_write(2, text)
	sys_write(2, '\n')
}

@[noreturn]
fn die(text string) {
	say(text)
	exit(1)
}
