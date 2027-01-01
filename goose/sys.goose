import std;
import os;

// ino — только у файла, 0 — неизвестен.
struct Meta { size: u64 = 0, mtime: i64 = 0, ino: u64 = 0, mode: u16 = 0, kind: u8 = 0 }
// Бит в mode: содержимое сменилось при тех же размере и mtime, верить им нельзя.
const SWAPPED: u16 = 0x8000;
// Писали после последней сверки. Не для пира и не для журнала.
const TOUCHED: u16 = 0x4000;
struct PollFd { fd: i32, events: i16, revents: i16 = 0 }

const FILE: u8 = 1;
const DIR: u8 = 2;
const LINK: u8 = 3;
const OTHER: u8 = 4;

const ENOENT = -2;
const EAGAIN = -11;
const EEXIST = -17;
const ENOTEMPTY = -39;
// Свои причины идут за пределами errno.
const E_CHANGED = -1001;
const E_STOPPED = -1002;
const E_PEER = -1003;
const E_WAIT = -1004;
const E_NAME = -1005;
const E_TORN = -1006;
const E_CLOSED = -1007;
const E_WRONG = -1008;
const E_CONFIG = -1009;
const E_WOKE = -1010;

const NOREPLACE: u32 = 1;
const EXCHANGE: u32 = 2;

extern fn ms_open_dir(root: const u8[:], rel: const u8[:]) -> i64;
extern fn ms_open_sub(dir: i32, name: const u8[:]) -> i64;
extern fn ms_open_file(dir: i32, name: const u8[:]) -> i64;
extern fn ms_create(dir: i32, name: const u8[:], mode: u16) -> i64;
extern fn ms_append(path: const u8[:]) -> i64;
extern fn ms_close(fd: i32);
extern fn ms_stat(dir: i32, name: const u8[:], m: Meta&) -> i64;
extern fn ms_fstat(fd: i32, m: Meta&) -> i64;
extern fn ms_readlink(dir: i32, name: const u8[:], out: u8[:]) -> i64;
extern fn ms_symlink(target: const u8[:], dir: i32, name: const u8[:]) -> i64;
extern fn ms_rename(d1: i32, from: const u8[:], d2: i32, to: const u8[:], flags: u32) -> i64;
extern fn ms_unlink(dir: i32, name: const u8[:]) -> i64;
extern fn ms_rmdir(dir: i32, name: const u8[:]) -> i64;
extern fn ms_mkdir(dir: i32, name: const u8[:]) -> i64;
extern fn ms_chmod(dir: i32, name: const u8[:], mode: u16) -> i64;
extern fn ms_utime(dir: i32, name: const u8[:], t: i64) -> i64;
extern fn ms_set_meta(fd: i32, was: u16, mode: u16, t: i64) -> i64;
extern fn ms_pread(fd: i32, b: u8[:], off: i64) -> i64;
extern fn ms_pwrite(fd: i32, b: const u8[:], off: i64) -> i64;
extern fn ms_write(fd: i32, b: const u8[:]) -> i64;
extern fn ms_read(fd: i32, b: u8[:]) -> i64;
extern fn ms_copy(src: i32, dst: i32, len: i64) -> i64;
extern fn ms_truncate(fd: i32, size: i64) -> i64;
extern fn ms_fsync(fd: i32) -> i64;
extern fn ms_syncfs(fd: i32) -> i64;
extern fn ms_dev(path: const u8[:]) -> i64;
extern fn ms_start_write(fd: i32);
extern fn ms_fsync_all(fds: const i32[:], res: i64[:]) -> bool;
extern fn ms_filled(dir: const u8[:]) -> i64;
extern fn ms_restart();
extern fn ms_getdents(fd: i32, b: u8[:]) -> i64;
extern fn ms_realpath(path: const u8[:], out: u8[:]) -> i64;
extern fn ms_lock(path: const u8[:]) -> i64;
extern fn ms_inotify() -> i64;
extern fn ms_waker() -> i64;
extern fn ms_watch(ino: i32, path: const u8[:], mask: u32) -> i64;
extern fn ms_unwatch(ino: i32, wd: i32);
extern fn ms_ip(s: const u8[:]) -> i64;
extern fn ms_listen(ip: u32, port: i32) -> i64;
extern fn ms_accept(l: i32, ip: u32&) -> i64;
extern fn ms_connect(ip: u32, port: i32) -> i64;
extern fn ms_sock_error(fd: i32) -> i64;
extern fn ms_tune(fd: i32);
extern fn ms_recv(fd: i32, b: u8[:]) -> i64;
extern fn ms_send(fd: i32, b: const u8[:]) -> i64;
extern fn ms_unix(path: const u8[:], serve: bool) -> i64;
extern fn ms_accept_unix(l: i32) -> i64;
extern fn ms_poll(fds: PollFd[:], ms: i64) -> i64;
extern fn ms_now() -> i64;
extern fn ms_now_secs() -> i64;
extern fn ms_mono() -> i64;
extern fn ms_stamp(secs: i64, out: u8[:]);
extern fn ms_parse_stamp(s: const u8[:]) -> i64;

const SECOND = 1000000000;

fn put_error(out: u8[>..]&, e: i64) {
    match e {
        E_CHANGED => out.append("changed here"),
        E_STOPPED => out.append("folder is stopped"),
        E_PEER => out.append("is changing at the peer"),
        E_WAIT => out.append("waits for its contents to be deleted"),
        E_NAME => out.append("became a directory"),
        E_TORN => out.append("corrupted stream"),
        E_CLOSED => out.append("connection closed"),
        E_WRONG => out.append("wrong peer or version"),
        E_CONFIG => out.append("new config"),
        E_WOKE => out.append("woke up"),
        _ => format(out, "errno ", -e),
    }
}

fn say(text: const u8[:]) { write_stderr(str(text, "\n")); }

fn die(text: const u8[:]) {
    say(text);
    exit(1);
}
