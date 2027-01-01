//! Тонкие обёртки над вызовами Linux, которых нет в std.
use std::ffi::{CStr, CString};
use std::io::{Error, Result};
use std::sync::atomic::{AtomicU32, Ordering};

pub const FILE: u8 = 1;
pub const DIR: u8 = 2;
pub const LINK: u8 = 3;
pub const OTHER: u8 = 4;
/// Бит в `mode`: содержимое сменилось при тех же размере и mtime, верить им нельзя.
pub const SWAPPED: u16 = 0x8000;
/// Писали после последней сверки. Не для пира и не для журнала.
pub const TOUCHED: u16 = 0x4000;

pub struct Fd(pub i32);

impl Drop for Fd {
    fn drop(&mut self) {
        unsafe { libc::close(self.0) };
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Meta {
    pub kind: u8,
    pub mode: u16,
    pub size: u64,
    pub mtime: i64,
    /// Только у файла, 0 — неизвестен.
    pub ino: u64,
}

pub fn c(p: &[u8]) -> CString {
    CString::new(p).unwrap_or_default()
}

pub fn check(r: i32) -> Result<i32> {
    if r < 0 { Err(Error::last_os_error()) } else { Ok(r) }
}

pub fn is(e: &Error, code: i32) -> bool {
    e.raw_os_error() == Some(code)
}

/// Открывает каталог `rel` внутри `root`, не проходя по симлинкам ниже корня.
pub fn open_dir(root: &[u8], rel: &[u8]) -> Result<Fd> {
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC;
    let top = Fd(check(unsafe { libc::open(c(root).as_ptr(), flags) })?);
    if rel.is_empty() {
        return Ok(top);
    }
    let mut how: libc::open_how = unsafe { std::mem::zeroed() };
    how.flags = flags as u64;
    how.resolve = libc::RESOLVE_NO_SYMLINKS | libc::RESOLVE_BENEATH;
    let fd = unsafe { libc::syscall(libc::SYS_openat2, top.0, c(rel).as_ptr(), &how, size_of_val(&how)) };
    Ok(Fd(check(fd as i32)?))
}

pub fn openat(dir: i32, name: &CStr, flags: i32, mode: u32) -> Result<Fd> {
    let flags = flags | libc::O_CLOEXEC | libc::O_NOFOLLOW;
    Ok(Fd(check(unsafe { libc::openat(dir, name.as_ptr(), flags, mode) })?))
}

fn meta(st: &libc::stat) -> Meta {
    let kind = match st.st_mode & libc::S_IFMT {
        libc::S_IFREG => FILE,
        libc::S_IFDIR => DIR,
        libc::S_IFLNK => LINK,
        _ => OTHER,
    };
    let file = kind == FILE;
    Meta {
        kind,
        mode: if kind == LINK { 0o777 } else { (st.st_mode & 0o777) as u16 },
        size: if file { st.st_size as u64 } else { 0 },
        mtime: if file { st.st_mtime * 1_000_000_000 + st.st_mtime_nsec } else { 0 },
        ino: if file { st.st_ino } else { 0 },
    }
}

pub fn statat(dir: i32, name: &CStr) -> Result<Meta> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    check(unsafe { libc::fstatat(dir, name.as_ptr(), &mut st, libc::AT_SYMLINK_NOFOLLOW) })?;
    Ok(meta(&st))
}

pub fn fstat(fd: i32) -> Result<Meta> {
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    check(unsafe { libc::fstat(fd, &mut st) })?;
    Ok(meta(&st))
}

pub fn readlinkat(dir: i32, name: &CStr) -> Result<Vec<u8>> {
    let mut buf = vec![0u8; 4096];
    let n = unsafe { libc::readlinkat(dir, name.as_ptr(), buf.as_mut_ptr() as *mut _, buf.len()) };
    buf.truncate(check(n as i32)? as usize);
    Ok(buf)
}

pub fn rename(d1: i32, from: &CStr, d2: i32, to: &CStr, flags: u32) -> Result<()> {
    check(unsafe { libc::renameat2(d1, from.as_ptr(), d2, to.as_ptr(), flags) }).map(|_| ())
}

pub fn unlinkat(dir: i32, name: &CStr, flags: i32) -> Result<()> {
    check(unsafe { libc::unlinkat(dir, name.as_ptr(), flags) }).map(|_| ())
}

pub fn mkdirat(dir: i32, name: &CStr, mode: u32) -> Result<()> {
    check(unsafe { libc::mkdirat(dir, name.as_ptr(), mode) }).map(|_| ())
}

pub fn chmodat(dir: i32, name: &CStr, mode: u16) -> Result<()> {
    check(unsafe { libc::fchmodat(dir, name.as_ptr(), mode as u32, 0) }).map(|_| ())
}

fn times(mtime: i64) -> [libc::timespec; 2] {
    // Оба времени сразу: смену одного mtime ядро выдаёт за запись в файл.
    let now = libc::timespec { tv_sec: 0, tv_nsec: libc::UTIME_NOW };
    [now, libc::timespec { tv_sec: mtime.div_euclid(1_000_000_000), tv_nsec: mtime.rem_euclid(1_000_000_000) }]
}

pub fn utimeat(dir: i32, name: &CStr, mtime: i64) -> Result<()> {
    let t = times(mtime);
    check(unsafe { libc::utimensat(dir, name.as_ptr(), t.as_ptr(), libc::AT_SYMLINK_NOFOLLOW) }).map(|_| ())
}

/// `was` — какой режим уже есть.
pub fn set_meta(fd: i32, was: u16, mode: u16, mtime: i64) -> Result<()> {
    if was != mode & 0o777 {
        check(unsafe { libc::fchmod(fd, mode as u32) })?;
    }
    check(unsafe { libc::futimens(fd, times(mtime).as_ptr()) }).map(|_| ())
}

pub fn pread(fd: i32, buf: &mut [u8], off: u64) -> Result<usize> {
    unsafe { pread_raw(fd, buf.as_mut_ptr(), buf.len(), off) }
}

unsafe fn pread_raw(fd: i32, buf: *mut u8, len: usize, off: u64) -> Result<usize> {
    let mut n = 0;
    while n < len {
        let r = unsafe { libc::pread(fd, buf.add(n) as *mut _, len - n, (off + n as u64) as i64) };
        if r < 0 {
            return Err(Error::last_os_error());
        }
        if r == 0 {
            break;
        }
        n += r as usize;
    }
    Ok(n)
}

/// Дописывает к `out` ровно `n` байт файла: сразу на место, без обнуления. `false` — столько не нашлось.
pub fn append(fd: i32, out: &mut Vec<u8>, n: usize, off: u64) -> Result<bool> {
    out.reserve(n);
    let whole = unsafe { pread_raw(fd, out.spare_capacity_mut().as_mut_ptr() as *mut u8, n, off)? } == n;
    if whole {
        unsafe { out.set_len(out.len() + n) };
    }
    Ok(whole)
}

pub fn pwrite(fd: i32, mut buf: &[u8], mut off: u64) -> Result<()> {
    while !buf.is_empty() {
        let r = unsafe { libc::pwrite(fd, buf.as_ptr() as *const _, buf.len(), off as i64) };
        if r < 0 {
            return Err(Error::last_os_error());
        }
        buf = &buf[r as usize..];
        off += r as u64;
    }
    Ok(())
}

/// Копирует начало `src` в `dst` силами ядра; на btrfs — общими экстентами.
pub fn copy(src: i32, dst: i32, mut len: u64) -> Result<()> {
    while len > 0 {
        let n = len.min(1 << 30) as usize;
        let r = unsafe { libc::copy_file_range(src, std::ptr::null_mut(), dst, std::ptr::null_mut(), n, 0) };
        if r < 0 {
            return Err(Error::last_os_error());
        }
        if r == 0 {
            break;
        }
        len -= r as u64;
    }
    Ok(())
}

/// Грубые часы втрое дешевле.
pub fn now_secs() -> u32 {
    let mut t: libc::timespec = unsafe { std::mem::zeroed() };
    unsafe { libc::clock_gettime(libc::CLOCK_REALTIME_COARSE, &mut t) };
    t.tv_sec as u32
}

pub fn now_ns() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos() as i64
}

/// Местное время как `YYYYMMDD-HHMMSS`.
pub fn stamp(secs: i64) -> String {
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    unsafe { libc::localtime_r(&secs, &mut tm) };
    format!(
        "{:04}{:02}{:02}-{:02}{:02}{:02}",
        tm.tm_year + 1900,
        tm.tm_mon + 1,
        tm.tm_mday,
        tm.tm_hour,
        tm.tm_min,
        tm.tm_sec
    )
}

pub fn parse_stamp(s: &[u8]) -> Option<i64> {
    if s.len() != 15 || s[8] != b'-' {
        return None;
    }
    let num = |a: usize, b: usize| std::str::from_utf8(&s[a..b]).ok()?.parse::<i32>().ok();
    let mut tm: libc::tm = unsafe { std::mem::zeroed() };
    tm.tm_year = num(0, 4)? - 1900;
    tm.tm_mon = num(4, 6)? - 1;
    tm.tm_mday = num(6, 8)?;
    tm.tm_hour = num(9, 11)?;
    tm.tm_min = num(11, 13)?;
    tm.tm_sec = num(13, 15)?;
    tm.tm_isdst = -1;
    Some(unsafe { libc::mktime(&mut tm) })
}

#[repr(C)]
#[derive(Clone, Copy)]
struct RingCall {
    op: u8,
    flags: u8,
    priority: u16,
    fd: i32,
    unused: [u64; 3],
    user: u64,
    unused_too: [u64; 3],
}

#[repr(C)]
struct RingDone {
    user: u64,
    res: i32,
    flags: u32,
}

struct Mapped(*mut u8, usize);

impl Mapped {
    fn new(size: usize, fd: &Fd, off: i64) -> Option<Mapped> {
        let p = unsafe { libc::mmap(std::ptr::null_mut(), size, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_SHARED, fd.0, off) };
        (p != libc::MAP_FAILED).then_some(Mapped(p.cast(), size))
    }
}

impl Drop for Mapped {
    fn drop(&mut self) {
        unsafe { libc::munmap(self.0.cast(), self.1) };
    }
}

/// fsync всех сразу: одновременные ФС складывает. None — ядро io_uring не даёт.
pub fn fsync_all(fds: &[i32]) -> Option<Vec<Option<Error>>> {
    const OP_FSYNC: u8 = 3;
    const GETEVENTS: u32 = 1;
    const OFF_CALLS: i64 = 0x1000_0000;
    let n = fds.len() as u32;
    // struct io_uring_params: числа очередей, затем смещения в очереди вопросов с 10-го слова и ответов с 20-го.
    let mut p = [0u32; 30];
    let ring = Fd(check(unsafe { libc::syscall(libc::SYS_io_uring_setup, n, p.as_mut_ptr()) } as i32).ok()?);
    let [asks, answers] = [p[0] as usize, p[1] as usize];
    let [ask_tail, ask_array, done_tail, done_array] = [p[11], p[16], p[21], p[25]].map(|x| x as usize);
    let q = Mapped::new((ask_array + asks * 4).max(done_array + answers * size_of::<RingDone>()), &ring, 0)?;
    let calls = Mapped::new(asks * size_of::<RingCall>(), &ring, OFF_CALLS)?;
    let word = |off: usize| unsafe { &*q.0.add(off).cast::<AtomicU32>() };
    for (i, &fd) in fds.iter().enumerate() {
        let call = RingCall { op: OP_FSYNC, flags: 0, priority: 0, fd, unused: [0; 3], user: i as u64, unused_too: [0; 3] };
        unsafe { calls.0.cast::<RingCall>().add(i).write(call) };
        word(ask_array + i * 4).store(i as u32, Ordering::Relaxed);
    }
    word(ask_tail).store(n, Ordering::Release);
    let mut left = n;
    while word(done_tail).load(Ordering::Acquire) < n {
        let r = unsafe { libc::syscall(libc::SYS_io_uring_enter, ring.0, left, n, GETEVENTS, 0usize, 0usize) };
        match r {
            0.. => left -= r as u32,
            _ if Error::last_os_error().raw_os_error() == Some(libc::EINTR) => {}
            _ => return None,
        }
    }
    let mut failed: Vec<Option<Error>> = fds.iter().map(|_| None).collect();
    for i in 0..fds.len() {
        let d = unsafe { &*q.0.add(done_array).cast::<RingDone>().add(i) };
        failed[d.user as usize] = (d.res < 0).then(|| Error::from_raw_os_error(-d.res));
    }
    Some(failed)
}
