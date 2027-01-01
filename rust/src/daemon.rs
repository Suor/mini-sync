//! Один поток: события ФС, сканирование, обмен с пиром.
use crate::config::{self, Config};
use crate::index::*;
use crate::rules::{Gate, Rules};
use crate::sys::{self, DIR, FILE, Fd, LINK, Meta, OTHER, SWAPPED, TOUCHED, c, is};
use std::collections::{HashMap, VecDeque};
use std::ffi::{CStr, CString};
use std::io::{BufRead, BufReader, Error, ErrorKind, Read, Result, Write};
use std::net::{TcpListener, TcpStream};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::{Duration, Instant};
use xxhash_rust::xxh64::xxh64;

const BLOCK: usize = 128 << 10;
const CHUNK: usize = 256 << 10;
/// Очередь на отправку держится короткой, чтобы правка не ждала большой файл.
const OUT_HIGH: usize = 256 << 10;
/// Файлов в одной пачке записи; каждый держит дескриптор, а их обычно не больше 1024.
const BATCH: usize = 512;
/// Сколько просить вперёд: `.git` и очередь остального. Второе меньше: свежая правка ждёт всё, что уже в пути.
const AHEAD: u64 = 64 << 20;
const AHEAD_LATE: u64 = 8 << 20;
/// Дольше принятое не лежит под временным именем, даже если пачка не набралась.
const COMMIT_EVERY: Duration = Duration::from_millis(250);
/// С какого размера пачки один syncfs выгоднее отдельных fsync: на btrfs они не складываются.
const SYNCFS_FROM: usize = 32;
/// Одновременные fsync складываются, и syncfs обгоняет их позже.
const TOGETHER_MOST: usize = 128;
const SETTLE: Duration = Duration::from_secs(1);
const SETTLE_MAX: Duration = Duration::from_secs(10);
/// Очередь inotify читается не чаще: ядро склеивает повторы, пока её не читают. После затишья шаг растёт от нуля.
const EVENTS_EVERY: Duration = Duration::from_millis(250);
const RECONNECT: Duration = Duration::from_secs(15);
/// Сколько мелкого содержимого уходит вслед за объявлением, не дожидаясь запроса: на далёкой связи он стоит дороже.
const PUSH: u64 = 256 << 10;
const TICK: Duration = Duration::from_secs(60);
const RESCAN: Duration = Duration::from_secs(3600);
const CLEANUP: Duration = Duration::from_secs(86400);

const TCP_RTO_MAX_MS: i32 = 44;

const HELLO: u8 = 1;
const ENTRIES: u8 = 2;
const SYNCED: u8 = 3;
const REQUEST: u8 = 4;
const DATA: u8 = 5;
const END: u8 = 6;
const CONTENT: u8 = 7;
const PROTOCOL: &[u8] = b"mini-sync 2";

struct Folder {
    name: String,
    root: PathBuf,
    rules: Rules,
    err: Option<String>,
}

#[derive(Clone, Copy, PartialEq)]
enum St {
    Idle,
    Asked,
    /// Запись сорвалась, но ответ ещё идёт: повторный запрос смешался бы с его хвостом.
    Broken,
    Ready,
    Failed,
    Done,
}

struct Need {
    id: u32,
    dead: bool,
    git: bool,
    m: Meta,
    ver: [u32; 2],
    target: Vec<u8>,
    st: St,
    err: String,
    /// Откуда взять совпавшие блоки: старая копия или файл, который пир переименовал.
    /// `Meta` — с которой сняты хеши: только такая копия совпадёт с ответом.
    src: Option<(u32, Meta)>,
    /// Блоки берутся из `partial`.
    resume: bool,
}

impl Need {
    fn can_wait(&self) -> bool {
        self.m.kind == FILE && !self.dead && !self.git
    }
}

enum Plan {
    Skip,
    Adopt,
    Take,
    Conflict,
}

struct Temp {
    need: usize,
    file: Fd,
}

/// Файл, недокачанный до обрыва.
/// Начинает запись на диск, не дожидаясь её.
fn write_out(t: &Temp) {
    unsafe { libc::sync_file_range(t.file.0, 0, 0, libc::SYNC_FILE_RANGE_WRITE) };
}

struct Partial {
    id: u32,
    name: CString,
    file: Fd,
}

struct Serve {
    token: u32,
    id: u32,
    file: Option<Fd>,
    m: Meta,
    hashes: Vec<u64>,
    off: u64,
}

struct Peer {
    sock: TcpStream,
    connected: bool,
    incoming: bool,
    hello: bool,
    /// Длина держится отдельно: укороченный буфер пришлось бы обнулять перед каждым чтением.
    inb: Vec<u8>,
    in_head: usize,
    in_len: usize,
    out: Vec<u8>,
    head: usize,
    epoch: u64,
    /// Номер папки у пира → у нас.
    map: Vec<Option<u32>>,
    /// Сколько первых в `changed` легло туда при соединении и последний seq на тот момент.
    first: usize,
    since: u64,
    full: bool,
    acked: u64,
    synced: Option<u64>,
    serve: VecDeque<Serve>,
    push: u64,
}

impl Peer {
    fn new(sock: TcpStream, connected: bool) -> Peer {
        Peer {
            sock,
            connected,
            incoming: connected,
            hello: false,
            inb: vec![],
            in_head: 0,
            in_len: 0,
            out: vec![],
            head: 0,
            epoch: 0,
            map: vec![],
            first: 0,
            since: 0,
            full: false,
            acked: 0,
            synced: None,
            serve: VecDeque::new(),
            push: PUSH,
        }
    }

    fn frame(&mut self, kind: u8, body: impl FnOnce(&mut Vec<u8>)) {
        let at = self.out.len();
        self.out.extend([0, 0, 0, 0, kind]);
        body(&mut self.out);
        let len = (self.out.len() - at - 4) as u32;
        self.out[at..at + 4].copy_from_slice(&len.to_le_bytes());
    }

    fn queued(&self) -> usize {
        self.out.len() - self.head
    }
}

pub struct Daemon {
    cfg: Config,
    me: usize,
    ix: Index,
    journal: Journal,
    folders: Vec<Folder>,
    names: Vec<String>,
    /// Записи, изменённые после первого прохода; шлются по порядку.
    changed: VecDeque<u32>,
    sent_seq: u64,

    /// Следит за файлом настройки; отдельно, потому что его каталог может быть и синхронизируемым.
    cfg_ino: Fd,
    cfg_due: Option<Instant>,
    cfg_err: Option<String>,

    ino: Fd,
    wds: Vec<u32>,
    watch_err: Option<String>,
    dirty: Vec<u32>,
    /// Файлы, дописанные до конца: уходят без паузы.
    quick: Vec<u32>,
    first_event: Option<Instant>,
    last_event: Instant,
    rescan: bool,
    starting: bool,
    dents: Vec<u8>,

    peer: Option<Peer>,
    needs: Vec<Need>,
    open: usize,
    /// Каталоги, ссылки и .git идут по порядку, отсюда.
    next: usize,
    /// Остальные файлы — после них и с конца: там самое свежее.
    late: Vec<usize>,
    dels: Vec<usize>,
    git_dels: Vec<usize>,
    gone: HashMap<(u64, i64), u32>,
    /// Запрошенное, на что ответ ещё не кончился.
    asked: Vec<usize>,
    asked_bytes: u64,
    temp: Option<Temp>,
    partial: Option<Partial>,
    ready: Vec<Temp>,
    ready_bytes: u64,
    /// С какого времени `ready` ждёт.
    ready_at: Instant,
    /// Пришло без запроса, большой файл впереди него не задержит.
    pushed: bool,
    dir_cache: Option<(u32, Rc<Fd>)>,
}

fn tune(fd: i32) {
    for (level, opt, val) in [
        (libc::IPPROTO_TCP, libc::TCP_NODELAY, 1),
        (libc::SOL_SOCKET, libc::SO_KEEPALIVE, 1),
        (libc::IPPROTO_TCP, libc::TCP_KEEPIDLE, 60),
        (libc::IPPROTO_TCP, libc::TCP_KEEPINTVL, 15),
        (libc::IPPROTO_TCP, libc::TCP_KEEPCNT, 4),
        (libc::IPPROTO_TCP, libc::TCP_USER_TIMEOUT, 300_000),
        (libc::IPPROTO_TCP, libc::TCP_NOTSENT_LOWAT, 128 << 10),
        // Иначе после пропажи сети следующая попытка будет через столько же, сколько её не было.
        (libc::IPPROTO_TCP, TCP_RTO_MAX_MS, 2000),
    ] {
        unsafe { libc::setsockopt(fd, level, opt, &val as *const i32 as *const _, 4) };
    }
    // cubic принимает потери и дрожь задержки за затор. Без модуля tcp_bbr останется он.
    unsafe { libc::setsockopt(fd, libc::IPPROTO_TCP, libc::TCP_CONGESTION, c"bbr".as_ptr() as *const _, 3) };
}

/// Готов к чтению, когда машина проснулась или часы перевели.
fn waker() -> Result<Fd> {
    let fd = Fd(sys::check(unsafe { libc::timerfd_create(libc::CLOCK_REALTIME, libc::TFD_NONBLOCK | libc::TFD_CLOEXEC) })?);
    let never = libc::itimerspec { it_interval: libc::timespec { tv_sec: 0, tv_nsec: 0 }, it_value: libc::timespec { tv_sec: 1 << 33, tv_nsec: 0 } };
    let flags = libc::TFD_TIMER_ABSTIME | libc::TFD_TIMER_CANCEL_ON_SET;
    sys::check(unsafe { libc::timerfd_settime(fd.0, flags, &never, std::ptr::null_mut()) })?;
    Ok(fd)
}

fn is_temp(name: &[u8]) -> bool {
    name.starts_with(b".mini-sync.") || name.ends_with(b".tmp") && (name.starts_with(b".syncthing.") || name.starts_with(b"~syncthing~"))
}

fn fits(path: &[u8]) -> bool {
    path.len() < 4096
        && path.split(|&b| b == b'/').all(|n| !n.is_empty() && n.len() < 256 && n != b"." && n != b".." && !is_temp(n) && !n.contains(&0))
}

/// `a/b.txt` → `a/b<mid>.txt`.
fn tagged(name: &[u8], mid: &str) -> Vec<u8> {
    let base = name.iter().rposition(|&b| b == b'/').map_or(0, |i| i + 1);
    let dot = name[base..].iter().rposition(|&b| b == b'.').map_or(name.len(), |i| base + i);
    [&name[..dot], mid.as_bytes(), &name[dot..]].concat()
}

fn hash_blocks(fd: i32, size: u64) -> Result<Vec<u64>> {
    let mut buf = vec![0; BLOCK];
    let mut out = vec![];
    for off in (0..size).step_by(BLOCK) {
        let n = sys::pread(fd, &mut buf, off)?;
        out.push(xxh64(&buf[..n], 0));
    }
    Ok(out)
}

fn retry(why: &str) -> Error {
    Error::other(why)
}

impl Daemon {
    pub fn new(mut cfg: Config) -> Result<Daemon> {
        let mut ix = Index::default();
        let names: Vec<String> = cfg.folders.iter().map(|f| f.name.clone()).collect();
        for _ in &names {
            ix.add_root();
        }
        let journal = Journal::open(config::state().join("journal"), &names, &mut ix)?;
        let inotify = || Ok::<_, Error>(Fd(sys::check(unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) })?));
        let (ino, cfg_ino) = (inotify()?, inotify()?);
        let file = cfg.file.canonicalize().unwrap_or_else(|_| cfg.file.clone());
        let dir = c(file.parent().unwrap().as_os_str().as_bytes());
        unsafe { libc::inotify_add_watch(cfg_ino.0, dir.as_ptr(), libc::IN_CLOSE_WRITE | libc::IN_MOVED_TO) };
        let folders = std::mem::take(&mut cfg.folders).into_iter();
        let folders = folders.map(|f| Folder { name: f.name, root: f.root, rules: f.rules, err: None });
        Ok(Daemon {
            me: (cfg.name > cfg.peer) as usize,
            folders: folders.collect(),
            cfg,
            ix,
            journal,
            names,
            changed: VecDeque::new(),
            sent_seq: 0,
            cfg_ino,
            cfg_due: Some(Instant::now()),
            cfg_err: None,
            ino,
            wds: vec![],
            watch_err: None,
            dirty: vec![],
            quick: vec![],
            first_event: None,
            last_event: Instant::now(),
            rescan: false,
            starting: true,
            dents: vec![0; 64 << 10],
            peer: None,
            needs: vec![],
            open: 0,
            next: 0,
            late: vec![],
            dels: vec![],
            git_dels: vec![],
            gone: HashMap::new(),
            asked: vec![],
            asked_bytes: 0,
            temp: None,
            partial: None,
            ready: vec![],
            ready_bytes: 0,
            ready_at: Instant::now(),
            pushed: false,
            dir_cache: None,
        })
    }

    // ---- Локальные изменения ----

    fn bump(&mut self, id: u32) {
        let e = &mut self.ix.e[id as usize];
        e.ver[self.me] = sys::now_secs().max(e.ver[self.me] + 1);
        self.announce(id);
    }

    fn announce(&mut self, id: u32) {
        self.ix.seq += 1;
        self.ix.e[id as usize].seq = self.ix.seq;
        if self.peer.as_ref().is_some_and(|p| p.hello) {
            self.changed.push_back(id);
        }
        self.journal.entry(&self.ix, id);
    }

    fn watch(&mut self, id: u32, dir: i32) {
        // Через открытый каталог, а не по пути: наблюдение встаёт ровно на тот inode, который читаем.
        let path = c(format!("/proc/self/fd/{dir}").as_bytes());
        let mask = libc::IN_MODIFY
            | libc::IN_CLOSE_WRITE
            | libc::IN_ATTRIB
            | libc::IN_CREATE
            | libc::IN_DELETE
            | libc::IN_MOVED_FROM
            | libc::IN_MOVED_TO
            | libc::IN_MOVE_SELF
            | libc::IN_EXCL_UNLINK
            | libc::IN_ONLYDIR;
        match sys::check(unsafe { libc::inotify_add_watch(self.ino.0, path.as_ptr(), mask) }) {
            Err(e) => self.watch_err = Some(e.to_string()),
            Ok(wd) => {
                if self.wds.len() <= wd as usize {
                    self.wds.resize(wd as usize + 1, NIL);
                }
                let old = std::mem::replace(&mut self.wds[wd as usize], id);
                if old != NIL && old != id {
                    self.ix.e[old as usize].wd = -1;
                }
                self.ix.e[id as usize].wd = wd;
            }
        }
    }

    /// Снимает наблюдение со всего поддерева: уехавший каталог сохраняет старые wd.
    fn unwatch(&mut self, id: u32) {
        let wd = std::mem::replace(&mut self.ix.e[id as usize].wd, -1);
        if wd >= 0 && self.wds[wd as usize] == id {
            self.wds[wd as usize] = NIL;
            unsafe { libc::inotify_rm_watch(self.ino.0, wd) };
        }
        for c in self.ix.children(id) {
            if self.ix.e[c as usize].kind == DIR {
                self.unwatch(c);
            }
        }
    }

    fn bury(&mut self, id: u32) {
        let e = &mut self.ix.e[id as usize];
        if e.state == LIVE {
            (e.state, e.size, e.mtime) = (DEAD, 0, sys::now_ns());
            self.bump(id);
        }
        let wd = self.ix.e[id as usize].wd;
        if wd >= 0 {
            self.unwatch(id);
        }
        for c in self.ix.children(id) {
            self.bury(c);
        }
    }

    fn hide(&mut self, id: u32) {
        let e = &mut self.ix.e[id as usize];
        if e.state == LIVE {
            e.state = HIDDEN;
            self.journal.entry(&self.ix, id);
        }
        self.unwatch(id);
        for c in self.ix.children(id) {
            self.hide(c);
        }
    }

    fn revive(&mut self, mut id: u32) {
        while self.ix.e[id as usize].state == DEAD {
            let m = Meta { kind: DIR, size: 0, mtime: 0, ..self.ix.meta(id) };
            self.ix.set(id, LIVE, m, b"");
            self.bump(id);
            id = self.ix.e[id as usize].parent;
        }
    }

    fn observe(&mut self, id: u32, mut m: Meta, dir: i32, name: &CStr) {
        let e = self.ix.e[id as usize];
        if m.kind == DIR && e.kind == DIR && e.state == DEAD {
            // Удалённый пиром каталог остаётся на диске из-за игнорируемого внутри; оживит его только новое содержимое.
            self.ix.e[id as usize].mode = m.mode;
            return;
        }
        let target = if m.kind == LINK { sys::readlinkat(dir, name).unwrap_or_default() } else { vec![] };
        if e.state == LIVE {
            let was = self.ix.meta(id);
            let new = was.ino == 0 && m.ino != 0;
            // Время ядро меняет раньше данных: прочитанное между ними — ещё старое.
            if e.mode & TOUCHED == 0 && (Meta { ino: if new { m.ino } else { was.ino }, ..was }) == m && self.ix.target(id) == target {
                if new {
                    self.ix.e[id as usize].ino = m.ino;
                    self.journal.entry(&self.ix, id);
                }
                return;
            }
            // Время вернули назад: под ним у пира ещё прежнее содержимое.
            let back = m.mtime < was.mtime;
            let same = (was.size, was.mtime) == (m.size, m.mtime);
            if m.kind == FILE && (back || same && (was.ino != m.ino || e.mode & (SWAPPED | TOUCHED) != 0)) {
                m.mode |= SWAPPED;
            }
            if e.kind == DIR && m.kind != DIR {
                for c in self.ix.children(id) {
                    self.bury(c);
                }
                self.unwatch(id);
            }
        }
        self.ix.set(id, LIVE, m, &target);
        self.bump(id);
    }

    /// Сверяет один каталог; вниз идёт при `full` и туда, где ещё нет наблюдения.
    fn scan_dir(&mut self, f: usize, id: u32, dir: &Fd, path: &mut Vec<u8>, gate: Gate, full: bool) -> Result<()> {
        // Наблюдение раньше чтения, иначе созданное между ними потеряется.
        self.watch(id, dir.0);
        let mut subs: Vec<(u32, Gate)> = vec![];
        let mut empty = true;
        let base = path.len();
        let mut dents = std::mem::take(&mut self.dents);
        loop {
            let n = unsafe { libc::syscall(libc::SYS_getdents64, dir.0, dents.as_mut_ptr(), dents.len()) };
            if n < 0 {
                self.dents = dents;
                return Err(Error::last_os_error());
            }
            if n == 0 {
                break;
            }
            let mut at = 0;
            while at < n as usize {
                let rec = &dents[at..];
                at += u16::from_ne_bytes([rec[16], rec[17]]) as usize;
                let is_dir = rec[18] == libc::DT_DIR;
                let cname = CStr::from_bytes_until_nul(&rec[19..]).unwrap();
                let name = cname.to_bytes();
                if name == b"." || name == b".." {
                    continue;
                }
                empty = false;
                if is_temp(name) {
                    if self.starting && name.starts_with(b".mini-sync.") {
                        let _ = sys::unlinkat(dir.0, cname, 0);
                    }
                    continue;
                }
                path.truncate(base);
                if base > 0 {
                    path.push(b'/');
                }
                path.extend(name);
                let gate = self.folders[f].rules.step(gate, path, is_dir);
                if gate == Gate::Shut {
                    if let Some(c) = self.ix.find(id, name) {
                        self.hide(c);
                    }
                    continue;
                }
                let m = match sys::statat(dir.0, cname) {
                    Ok(m) if m.kind != OTHER => m,
                    _ => continue,
                };
                let c = self.ix.intern(id, name);
                self.ix.e[c as usize].seen = true;
                self.observe(c, m, dir.0, cname);
                if m.kind == DIR {
                    subs.push((c, gate));
                }
            }
        }
        self.dents = dents;
        for c in self.ix.children(id) {
            if !std::mem::replace(&mut self.ix.e[c as usize].seen, false) {
                self.bury(c);
            }
        }
        for (c, gate) in subs {
            if !full && self.ix.e[c as usize].wd >= 0 {
                continue;
            }
            let name = CString::new(self.ix.name(c)).unwrap();
            let Ok(sub) = sys::openat(dir.0, &name, libc::O_RDONLY | libc::O_DIRECTORY, 0) else { continue };
            path.truncate(base);
            if base > 0 {
                path.push(b'/');
            }
            path.extend(name.to_bytes());
            // Удалён посреди обхода: об этом скажет событие от родителя.
            if let Err(e) = self.scan_dir(f, c, &sub, path, gate, full)
                && !is(&e, libc::ENOENT)
            {
                self.folders[f].err = Some(format!("{}: {e}", String::from_utf8_lossy(path)));
            }
        }
        // Порциями, пока они в кэше: иначе журнал всей папки копился бы в памяти.
        if self.journal.pending() > 64 << 10 {
            self.save();
        }
        if self.ix.e[id as usize].state == DEAD
            && (empty || self.ix.children(id).iter().any(|&c| self.ix.e[c as usize].state == LIVE))
        {
            self.revive(id);
        }
        Ok(())
    }

    fn open(&self, id: u32) -> Result<Fd> {
        let f = &self.folders[self.ix.root(id) as usize];
        sys::open_dir(f.root.as_os_str().as_bytes(), &self.ix.path(id))
    }

    /// Каталог, в котором лежит `id`; подряд идущие соседи открывают его один раз.
    fn parent_dir(&mut self, id: u32, create: bool) -> Result<Rc<Fd>> {
        let p = self.ix.e[id as usize].parent;
        if let Some((_, fd)) = self.dir_cache.as_ref().filter(|(d, _)| *d == p) {
            return Ok(fd.clone());
        }
        let fd = match self.open(p) {
            Err(e) if create && is(&e, libc::ENOENT) && p != self.ix.e[p as usize].parent => {
                let above = self.parent_dir(p, true)?;
                match sys::mkdirat(above.0, &c(self.ix.name(p)), 0o755) {
                    Err(e) if !is(&e, libc::EEXIST) => return Err(e),
                    _ => self.open(p)?,
                }
            }
            r => r?,
        };
        let fd = Rc::new(fd);
        self.dir_cache = Some((p, fd.clone()));
        Ok(fd)
    }

    /// Пустой или пропавший корень, в котором были файлы, скорее не подключён, чем очищен.
    fn alive(&mut self, f: usize) -> bool {
        let root = self.folders[f].root.clone();
        let known = |ix: &Index| ix.e.iter().enumerate().skip(self.names.len()).any(|(id, e)| e.state == LIVE && ix.root(id as u32) == f as u32);
        let dev = |p: &Path| std::fs::metadata(p).map(|m| m.dev()).ok();
        let err = match std::fs::read_dir(&root).map(|mut d| d.next().is_none()) {
            Ok(true) if known(&self.ix) => "folder became empty: not telling the peer to delete everything".into(),
            Err(e) if e.kind() == ErrorKind::NotFound && known(&self.ix) => "folder disappeared".into(),
            Err(e) if e.kind() == ErrorKind::NotFound => match std::fs::create_dir_all(&root) {
                Ok(()) => return self.alive(f),
                Err(e) => e.to_string(),
            },
            Err(e) => e.to_string(),
            // Переименование в архив, syncfs пачки и порядок записи журнала верны в пределах одной ФС.
            Ok(_) if dev(&root) != dev(&config::versions()) => "not on the same filesystem as old versions".into(),
            Ok(_) => return true,
        };
        self.folders[f].err = Some(err);
        false
    }

    /// Начинает заново с новой настройкой; негодная не меняет ничего.
    fn reload(&mut self) {
        self.cfg_due = None;
        let err = match config::draft(&self.cfg.file, &self.cfg.name) {
            Ok(new) if new.hash == self.cfg.hash => None,
            Ok(_) => {
                self.disconnect("new config", true);
                self.save();
                let mut args = std::env::args_os();
                let e = std::process::Command::new(args.next().unwrap()).args(args).exec();
                eprintln!("restart: {e}");
                std::process::exit(1);
            }
            Err(e) => Some(e.to_string()),
        };
        if let Some(e) = err.as_ref().filter(|_| err != self.cfg_err) {
            eprintln!("previous config stays in force: {e}");
        }
        self.cfg_err = err;
    }

    fn scan_all(&mut self) {
        for f in 0..self.folders.len() {
            if self.folders[f].err.is_some() || !self.alive(f) {
                continue;
            }
            let r = self.open(f as u32).and_then(|d| self.scan_dir(f, f as u32, &d, &mut vec![], Gate::Open, true));
            if let Err(e) = r {
                self.folders[f].err = Some(e.to_string());
            }
        }
        self.rescan = false;
        self.starting = false;
        self.save();
    }

    fn save(&mut self) {
        if let Err(e) = self.journal.flush() {
            // Дальше индекс разошёлся бы с диском.
            eprintln!("journal: {e}");
            std::process::exit(1);
        }
    }

    fn mark(&mut self, id: u32) {
        self.last_event = Instant::now();
        self.first_event.get_or_insert(self.last_event);
        if !std::mem::replace(&mut self.ix.e[id as usize].dirty, true) {
            self.dirty.push(id);
        }
    }

    /// Там важен порядок: ссылка не должна обогнать объекты, на которые указывает.
    fn in_git(&self, id: u32) -> bool {
        let mut up = id;
        while self.ix.e[up as usize].parent != up {
            up = self.ix.e[up as usize].parent;
            if self.ix.name(up).ends_with(b".git") {
                return true;
            }
        }
        false
    }

    fn hurry(&mut self, id: u32) {
        if self.in_git(id) {
            return;
        }
        self.mark(id);
        if !std::mem::replace(&mut self.ix.e[id as usize].hot, true) {
            self.quick.push(id);
        }
    }

    fn read_events(&mut self) {
        let mut buf = vec![0u8; 64 << 10];
        loop {
            let n = unsafe { libc::read(self.ino.0, buf.as_mut_ptr() as *mut _, buf.len()) };
            if n <= 0 {
                break;
            }
            let mut r = Reader(&buf[..n as usize]);
            while !r.0.is_empty() {
                let (wd, mask, _, len) = (r.u32().unwrap(), r.u32().unwrap(), r.u32(), r.u32().unwrap());
                let name = r.bytes(len as usize).unwrap();
                let end = name.iter().position(|&b| b == 0).unwrap_or(0);
                self.event(wd, mask, &name[..end]);
            }
        }
    }

    fn event(&mut self, wd: u32, mask: u32, name: &[u8]) {
        if mask & libc::IN_Q_OVERFLOW != 0 {
            self.rescan = true;
            return;
        }
        let Some(&id) = self.wds.get(wd as usize).filter(|&&id| id != NIL) else { return };
        if mask & libc::IN_IGNORED != 0 {
            self.wds[wd as usize] = NIL;
            self.ix.e[id as usize].wd = -1;
            self.mark(self.ix.e[id as usize].parent);
            return;
        }
        if mask & libc::IN_MOVE_SELF != 0 && self.ix.e[id as usize].parent == id {
            self.unwatch(id);
            self.mark(id);
            return;
        }
        if name.is_empty() || is_temp(name) {
            return;
        }
        let known = self.ix.find(id, name);
        let left = mask & (libc::IN_DELETE | libc::IN_MOVED_FROM) != 0;
        let is_dir = mask & libc::IN_ISDIR != 0;
        let closed = !is_dir && mask & libc::IN_CLOSE_WRITE != 0;
        if let Some(c) = known {
            if is_dir && mask & libc::IN_MOVED_FROM != 0 {
                self.unwatch(c);
            }
            if !is_dir && self.ix.e[c as usize].state == LIVE {
                self.mark(c);
                if mask & libc::IN_MODIFY != 0 {
                    self.ix.e[c as usize].mode |= TOUCHED;
                }
                if closed || mask & libc::IN_MOVED_TO != 0 {
                    self.hurry(c);
                }
                return;
            }
        } else if left {
            return;
        }
        let mut path = self.ix.path(id);
        if !path.is_empty() {
            path.push(b'/');
        }
        path.extend(name);
        if self.folders[self.ix.root(id) as usize].rules.gate(&path, is_dir) != Gate::Shut {
            self.mark(id);
            // Новое имя ждёт удаления старого: вместе с ним получатель возьмёт содержимое у себя.
            if closed {
                let c = self.ix.intern(id, name);
                self.hurry(c);
            }
        }
    }

    fn alive_folders(&mut self) -> Vec<bool> {
        (0..self.folders.len()).map(|f| self.folders[f].err.is_none() && self.alive(f)).collect()
    }

    fn flush_quick(&mut self) {
        let ok = self.alive_folders();
        for id in std::mem::take(&mut self.quick) {
            if ok[self.ix.root(id) as usize] && self.scan_one(id).is_err() {
                self.mark(self.ix.e[id as usize].parent);
            }
        }
        self.dir_cache = None;
        self.save();
    }

    fn flush_dirty(&mut self) {
        self.first_event = None;
        let ok = self.alive_folders();
        for id in std::mem::take(&mut self.dirty) {
            (self.ix.e[id as usize].dirty, self.ix.e[id as usize].hot) = (false, false);
            let f = self.ix.root(id) as usize;
            if !ok[f] {
                continue;
            }
            let e = self.ix.e[id as usize];
            if e.kind == DIR {
                let mut path = self.ix.path(id);
                let gate = self.folders[f].rules.gate(&path, true);
                let r = self.open(id).and_then(|d| self.scan_dir(f, id, &d, &mut path, gate, false));
                if r.is_err() && e.parent != id && e.state == LIVE {
                    self.mark(e.parent);
                }
            } else if self.scan_one(id).is_err() {
                self.mark(e.parent);
            }
        }
        self.dir_cache = None;
        self.save();
        self.retry_failed();
    }

    fn scan_one(&mut self, id: u32) -> Result<()> {
        let dir = self.parent_dir(id, false)?;
        let name = c(self.ix.name(id));
        match sys::statat(dir.0, &name) {
            Ok(m) if m.kind == DIR => return Err(retry("became a directory")),
            Ok(m) if m.kind != OTHER => {
                self.observe(id, m, dir.0, &name);
                self.revive(self.ix.e[id as usize].parent);
            }
            Err(e) if !is(&e, libc::ENOENT) => return Err(e),
            _ => self.bury(id),
        }
        Ok(())
    }

    // ---- Приём ----

    fn plan(&self, id: u32, dead: bool, m: Meta, ver: [u32; 2], target: &[u8]) -> Plan {
        let e = &self.ix.e[id as usize];
        let (l, r) = (e.ver, ver);
        if e.state == HIDDEN || r[0] <= l[0] && r[1] <= l[1] {
            return Plan::Skip;
        }
        if e.state == ABSENT {
            return Plan::Take;
        }
        let mine = self.ix.meta(id);
        // Целые секунды во mtime ставят распаковщики: у разных файлов он может совпасть, такие сверит запрос.
        let same = match (e.state == DEAD, dead) {
            (true, true) => true,
            (false, false) => mine == Meta { ino: mine.ino, ..m } && self.ix.target(id) == target && (m.kind != FILE || m.mtime % 1_000_000_000 != 0),
            _ => false,
        };
        if same {
            return Plan::Adopt;
        }
        if l[0] <= r[0] && l[1] <= r[1] || e.state == DEAD {
            return Plan::Take;
        }
        // Обе стороны обязаны выбрать одного победителя.
        let theirs = !dead && (m.kind == DIR, m.mtime, m.size, r) > (mine.kind == DIR, mine.mtime, mine.size, l);
        if theirs { Plan::Conflict } else { Plan::Skip }
    }

    fn settle_version(&mut self, id: u32, ver: [u32; 2]) {
        let e = &mut self.ix.e[id as usize];
        e.ver = [e.ver[0].max(ver[0]), e.ver[1].max(ver[1])];
        if e.ver == ver {
            e.seq = 0;
            self.journal.entry(&self.ix, id);
        } else {
            self.announce(id);
        }
    }

    fn receive(&mut self, rec: Record) {
        let Some(root) = self.peer.as_ref().unwrap().map.get(rec.folder as usize).copied().flatten() else { return };
        let rules = &self.folders[root as usize].rules;
        if !fits(&rec.path) || rules.gate(&rec.path, rec.kind == DIR) == Gate::Shut {
            return;
        }
        let dead = rec.state == DEAD;
        let id = self.ix.intern_path(root, &rec.path);
        let e = self.ix.e[id as usize];
        if dead && e.state == ABSENT {
            // Удалён раньше, чем дошёл: ждать больше нечего.
            if e.need > 0 {
                self.finish(e.need as usize - 1);
            }
            return;
        }
        match self.plan(id, dead, rec.meta(), rec.ver, &rec.target) {
            Plan::Skip => {
                // Наша сильнее, но там от неё могли отказаться ради той, которой уже нет.
                if e.state == LIVE && (rec.ver[0] > e.ver[0] || rec.ver[1] > e.ver[1]) {
                    if e.need > 0 {
                        self.finish(e.need as usize - 1);
                    }
                    self.announce(id);
                }
                return;
            }
            Plan::Adopt => return self.settle_version(id, rec.ver),
            _ => {}
        }
        // Эту версию уже просим, объявили её повторно.
        if e.need > 0 && matches!(&self.needs[e.need as usize - 1], n if n.ver == rec.ver && !matches!(n.st, St::Failed)) {
            return;
        }
        if dead && e.kind == FILE && e.size > 0 {
            self.gone.insert((e.size, e.mtime), id);
        }
        let git = self.in_git(id);
        let need = Need { id, dead, git, m: rec.meta(), ver: rec.ver, target: rec.target, st: St::Idle, err: String::new(), src: None, resume: false };
        if e.need > 0 {
            let n = e.need as usize - 1;
            let old = &mut self.needs[n];
            // В .git новое значение встаёт в конец: на старом месте ветка обогнала бы свои объекты.
            if matches!(old.st, St::Idle | St::Failed) && !git {
                *old = need;
                return self.queue(n);
            }
            old.st = St::Done;
            self.open -= 1;
        }
        self.needs.push(need);
        self.open += 1;
        self.ix.e[id as usize].need = self.needs.len() as u32;
        self.queue(self.needs.len() - 1);
    }

    fn queue(&mut self, n: usize) {
        if self.needs[n].can_wait() {
            self.late.push(n);
        } else {
            self.next = self.next.min(n);
        }
    }

    fn finish(&mut self, n: usize) {
        self.needs[n].st = St::Done;
        self.open -= 1;
        self.ix.e[self.needs[n].id as usize].need = 0;
    }

    fn fail(&mut self, n: usize, e: Error) {
        self.needs[n].st = St::Failed;
        self.needs[n].err = e.to_string();
    }

    fn retry_failed(&mut self) {
        for n in 0..self.needs.len() {
            if self.needs[n].st == St::Failed {
                self.needs[n].st = St::Idle;
                self.queue(n);
            }
        }
    }

    fn landed(&mut self, n: usize) {
        let need = &mut self.needs[n];
        let (id, ver, target) = (need.id, need.ver, std::mem::take(&mut need.target));
        self.ix.set(id, if need.dead { DEAD } else { LIVE }, need.m, &target);
        self.settle_version(id, ver);
        self.finish(n);
    }

    fn pull(&mut self) {
        let Some(seq) = self.peer.as_ref().and_then(|p| p.synced) else { return };
        while self.asked.len() < BATCH {
            let n = if self.next < self.needs.len() {
                if self.asked_bytes >= AHEAD {
                    break;
                }
                self.next += 1;
                if self.needs[self.next - 1].can_wait() {
                    continue;
                }
                self.next - 1
            } else if self.asked_bytes < AHEAD_LATE && let Some(n) = self.late.pop() {
                n
            } else {
                break;
            };
            if self.needs[n].st != St::Idle {
                continue;
            }
            if self.needs[n].dead {
                if self.needs[n].git { &mut self.git_dels } else { &mut self.dels }.push(n);
            } else if let Err(e) = self.start(n) {
                self.fail(n, e);
            }
        }
        if self.asked.is_empty() || self.pushed || self.ready.len() >= BATCH || self.ready_bytes > 64 << 20
            || !self.ready.is_empty() && self.ready_at.elapsed() >= COMMIT_EVERY
        {
            self.commit();
        }
        // Удалять — только когда с удаляемых всё скопировано.
        let in_order = self.next == self.needs.len();
        if in_order && !self.git_dels.is_empty() && !self.asked.iter().chain(self.ready.iter().map(|t| &t.need)).any(|&n| self.needs[n].git) {
            let dels = std::mem::take(&mut self.git_dels);
            self.delete_all(dels);
        }
        if self.asked.is_empty() && in_order && self.late.is_empty() {
            self.drop_partial();
            let dels = std::mem::take(&mut self.dels);
            self.delete_all(dels);
            if self.open == 0 {
                self.needs = vec![];
                self.next = 0;
                self.gone.clear();
                let epoch = self.peer.as_ref().unwrap().epoch;
                self.journal.seen(epoch, seq);
            }
        }
        self.dir_cache = None;
        self.save();
    }

    fn plan_need(&self, n: usize) -> Plan {
        let need = &self.needs[n];
        self.plan(need.id, need.dead, need.m, need.ver, &need.target)
    }

    fn start(&mut self, n: usize) -> Result<()> {
        let (id, m) = (self.needs[n].id, self.needs[n].m);
        if self.folders[self.ix.root(id) as usize].err.is_some() {
            return Err(retry("folder is stopped"));
        }
        let conflict = match self.plan_need(n) {
            Plan::Skip => {
                self.finish(n);
                return Ok(());
            }
            Plan::Conflict => true,
            _ => false,
        };
        let e = self.ix.e[id as usize];
        match m.kind {
            DIR => self.make_dir(n, conflict),
            LINK => {
                let dir = self.parent_dir(id, true)?;
                let tmp = self.temp_name(n);
                let to = c(&self.needs[n].target);
                sys::check(unsafe { libc::symlinkat(to.as_ptr(), dir.0, tmp.as_ptr()) })?;
                self.place(n, &dir, &tmp).inspect_err(|_| drop(sys::unlinkat(dir.0, &tmp, 0)))
            }
            _ if e.state == LIVE && e.kind == FILE && (e.size, e.mtime) == (m.size, m.mtime) && m.mtime % 1_000_000_000 != 0 && m.mode & SWAPPED == 0 => {
                self.restamp(n)
            }
            _ => self.ask(n),
        }
    }

    fn temp_name(&self, n: usize) -> CString {
        c(format!(".mini-sync.{n}.{}", self.needs[n].id).as_bytes())
    }

    /// Содержимое уже то же, меняются только mtime и права.
    fn restamp(&mut self, n: usize) -> Result<()> {
        let (id, m) = (self.needs[n].id, self.needs[n].m);
        let dir = self.parent_dir(id, false)?;
        let name = c(self.ix.name(id));
        self.untouched(id, dir.0, &name)?;
        sys::chmodat(dir.0, &name, m.mode)?;
        sys::utimeat(dir.0, &name, m.mtime)?;
        self.needs[n].m.ino = self.ix.meta(id).ino;
        self.landed(n);
        Ok(())
    }

    /// Ошибка, если `name` не тот, что в индексе: тогда это несканированная правка, терять её нельзя.
    fn untouched(&mut self, id: u32, dir: i32, name: &CStr) -> Result<()> {
        let same = sys::statat(dir, name).is_ok_and(|m| m == self.ix.meta(id))
            && (self.ix.e[id as usize].kind != LINK || sys::readlinkat(dir, name).is_ok_and(|t| t == self.ix.target(id)));
        if same {
            return Ok(());
        }
        self.mark(id);
        Err(retry("changed here"))
    }

    fn make_dir(&mut self, n: usize, conflict: bool) -> Result<()> {
        let (id, mode) = (self.needs[n].id, self.needs[n].m.mode);
        let dir = self.parent_dir(id, true)?;
        let name = c(self.ix.name(id));
        let e = self.ix.e[id as usize];
        if e.state == LIVE && e.kind != DIR {
            self.take_out(n, &dir, conflict)?;
        }
        match sys::mkdirat(dir.0, &name, 0o755) {
            Err(e) if is(&e, libc::EEXIST) && sys::statat(dir.0, &name)?.kind == DIR => {}
            Err(e) => {
                self.mark(self.ix.e[id as usize].parent);
                return Err(e);
            }
            _ => {}
        }
        sys::chmodat(dir.0, &name, mode)?;
        self.landed(n);
        Ok(())
    }

    /// Убирает наш файл с места, проверив уже снятый.
    fn take_out(&mut self, n: usize, dir: &Fd, conflict: bool) -> Result<()> {
        let id = self.needs[n].id;
        let (name, tmp) = (c(self.ix.name(id)), self.temp_name(n));
        match sys::rename(dir.0, &name, dir.0, &tmp, libc::RENAME_NOREPLACE) {
            Err(e) if is(&e, libc::ENOENT) => return Ok(()),
            r => r?,
        }
        let r = self.untouched(id, dir.0, &tmp).and_then(|_| self.retire(id, dir, &tmp, conflict));
        if r.is_err() {
            sys::rename(dir.0, &tmp, dir.0, &name, libc::RENAME_NOREPLACE)?;
        }
        r
    }

    /// Старая версия из `tmp` уходит в копию-конфликт или в архив версий.
    fn retire(&mut self, id: u32, dir: &Fd, tmp: &CStr, conflict: bool) -> Result<()> {
        if self.ix.e[id as usize].kind == LINK && !conflict {
            return sys::unlinkat(dir.0, tmp, 0);
        }
        let name = self.ix.name(id).to_vec();
        let now = sys::stamp(sys::now_ns() / 1_000_000_000);
        let again = name.windows(15).any(|w| w == b".sync-conflict-");
        if (!conflict || again) && self.archive(id, dir, tmp, &now).is_ok() {
            return Ok(());
        }
        let copy = tagged(&name, &format!(".sync-conflict-{now}-{}", self.cfg.name));
        sys::rename(dir.0, tmp, dir.0, &c(&copy), libc::RENAME_NOREPLACE)
    }

    fn archive(&self, id: u32, dir: &Fd, tmp: &CStr, now: &str) -> Result<()> {
        let rel = tagged(&self.ix.path(id), &format!("~{now}"));
        let to = config::versions().join(self.folders[self.ix.root(id) as usize].name.trim_start_matches('/')).join(std::ffi::OsStr::from_bytes(&rel));
        std::fs::create_dir_all(to.parent().unwrap())?;
        sys::rename(dir.0, tmp, libc::AT_FDCWD, &c(to.as_os_str().as_bytes()), 0)
    }

    /// Ставит готовый `tmp` на место, если за это время ничего не поменялось.
    fn place(&mut self, n: usize, dir: &Fd, tmp: &CStr) -> Result<()> {
        let id = self.needs[n].id;
        let conflict = match self.plan_need(n) {
            Plan::Skip => {
                self.finish(n);
                return sys::unlinkat(dir.0, tmp, 0);
            }
            Plan::Conflict => true,
            _ => false,
        };
        let e = self.ix.e[id as usize];
        let name = c(self.ix.name(id));
        if e.state == LIVE && e.kind == DIR {
            match sys::unlinkat(dir.0, &name, libc::AT_REMOVEDIR) {
                Err(e) if !is(&e, libc::ENOENT) => return Err(e),
                _ => {}
            }
        } else if e.state == LIVE {
            if let Err(e) = sys::rename(dir.0, tmp, dir.0, &name, libc::RENAME_EXCHANGE) {
                self.mark(id);
                return Err(e);
            }
            // В tmp теперь здешний файл, а после ошибки tmp удаляют.
            if let Err(e) = self.untouched(id, dir.0, tmp).and_then(|_| self.retire(id, dir, tmp, conflict)) {
                sys::rename(dir.0, tmp, dir.0, &name, libc::RENAME_EXCHANGE)?;
                return Err(e);
            }
            self.landed(n);
            return Ok(());
        }
        if let Err(e) = sys::rename(dir.0, tmp, dir.0, &name, libc::RENAME_NOREPLACE) {
            self.mark(self.ix.e[id as usize].parent);
            return Err(e);
        }
        self.landed(n);
        Ok(())
    }

    fn delete(&mut self, n: usize) -> Result<()> {
        let id = self.needs[n].id;
        if self.folders[self.ix.root(id) as usize].err.is_some() {
            return Err(retry("folder is stopped"));
        }
        if let Plan::Skip = self.plan_need(n) {
            self.finish(n);
            return Ok(());
        }
        let e = self.ix.e[id as usize];
        if e.state != LIVE {
            self.landed(n);
            return Ok(());
        }
        let dir = match self.parent_dir(id, false) {
            Err(e) if is(&e, libc::ENOENT) => {
                self.landed(n);
                return Ok(());
            }
            r => r?,
        };
        if e.kind != DIR {
            self.take_out(n, &dir, false)?;
            self.landed(n);
            return Ok(());
        }
        let live = self.ix.children(id).into_iter().filter(|&c| self.ix.e[c as usize].state == LIVE);
        let (waiting, ours): (Vec<u32>, Vec<u32>) = live.partition(|&c| self.ix.e[c as usize].need > 0);
        if !ours.is_empty() {
            // Внутри появилось наше: каталог остаётся и возвращается пиру.
            let ver = self.needs[n].ver;
            let e = &mut self.ix.e[id as usize];
            e.ver = [e.ver[0].max(ver[0]), e.ver[1].max(ver[1])];
            self.bump(id);
            self.finish(n);
            return Ok(());
        }
        if !waiting.is_empty() {
            return Err(retry("waits for its contents to be deleted"));
        }
        match sys::unlinkat(dir.0, &c(self.ix.name(id)), libc::AT_REMOVEDIR) {
            Err(e) if !is(&e, libc::ENOTEMPTY) && !is(&e, libc::ENOENT) => return Err(e),
            _ => {}
        }
        self.landed(n);
        Ok(())
    }

    fn ask(&mut self, n: usize) -> Result<()> {
        let (id, m, ver) = (self.needs[n].id, self.needs[n].m, self.needs[n].ver);
        let e = self.ix.e[id as usize];
        let own = (e.state == LIVE && e.kind == FILE).then_some(id);
        let src = own.or_else(|| self.gone.get(&(m.size, m.mtime)).copied());
        let mut hashes = vec![];
        (self.needs[n].src, self.needs[n].resume) = (None, false);
        if let Some(p) = self.partial.as_ref().filter(|p| p.id == id)
            && let Ok(h) = hash_blocks(p.file.0, m.size)
        {
            hashes = h;
            self.needs[n].resume = true;
        } else if let Some(s) = src {
            let size = self.ix.e[s as usize].size;
            if (size == m.size || size.min(m.size) > BLOCK as u64) && let Ok(h) = self.hash_file(s) {
                hashes = h;
                self.needs[n].src = Some((s, self.ix.meta(s)));
            }
        }
        let (root, path) = (self.ix.root(id) as u16, self.ix.path(id));
        self.peer.as_mut().unwrap().frame(REQUEST, |b| {
            b.extend((n as u32).to_le_bytes());
            b.extend(root.to_le_bytes());
            b.extend(ver[0].to_le_bytes());
            b.extend(ver[1].to_le_bytes());
            put_text(b, &path);
            for h in &hashes {
                b.extend(h.to_le_bytes());
            }
        });
        self.needs[n].st = St::Asked;
        self.asked.push(n);
        self.asked_bytes += m.size;
        Ok(())
    }

    fn open_file(&mut self, id: u32) -> Result<Fd> {
        let dir = self.parent_dir(id, false)?;
        let file = sys::openat(dir.0, &c(self.ix.name(id)), libc::O_RDONLY | libc::O_NONBLOCK, 0)?;
        if self.ix.e[id as usize].state != LIVE || sys::fstat(file.0)? != self.ix.meta(id) {
            self.mark(id);
            return Err(retry("changed"));
        }
        Ok(file)
    }

    fn hash_file(&mut self, id: u32) -> Result<Vec<u64>> {
        let file = self.open_file(id)?;
        hash_blocks(file.0, self.ix.e[id as usize].size)
    }

    fn drop_partial(&mut self) {
        let Some(p) = self.partial.take() else { return };
        if let Ok(dir) = self.parent_dir(p.id, false) {
            let _ = sys::unlinkat(dir.0, &p.name, 0);
        }
    }

    fn make_temp(&mut self, n: usize) -> Result<Temp> {
        let Need { id, m: Meta { size, mode, .. }, src, .. } = self.needs[n];
        let dir = self.parent_dir(id, true)?;
        let name = self.temp_name(n);
        if std::mem::take(&mut self.needs[n].resume) {
            let p = self.partial.take().ok_or_else(|| retry("no partial file"))?;
            sys::rename(dir.0, &p.name, dir.0, &name, 0)?;
            sys::check(unsafe { libc::ftruncate(p.file.0, size as i64) })?;
            return Ok(Temp { need: n, file: p.file });
        }
        // Режим сразу нужный: пока файл не готов, секретнее, чем потом, он не будет.
        let make = || sys::openat(dir.0, &name, libc::O_RDWR | libc::O_CREAT | libc::O_EXCL, mode as u32 & 0o777);
        let file = match make() {
            Err(e) if is(&e, libc::EEXIST) => {
                let _ = sys::unlinkat(dir.0, &name, 0);
                make()?
            }
            r => r?,
        };
        let t = Temp { need: n, file };
        // Без старой копии содержимое придёт целиком.
        let Some((s, was)) = src else { return Ok(t) };
        let r = (|| {
            let old = self.open_file(s)?;
            sys::copy(old.0, t.file.0, was.size.min(size))?;
            if sys::fstat(old.0)? != was {
                self.mark(s);
                return Err(retry("changed"));
            }
            sys::check(unsafe { libc::ftruncate(t.file.0, size as i64) })
        })();
        if let Err(e) = r {
            self.discard(t);
            return Err(e);
        }
        Ok(t)
    }

    fn discard(&mut self, t: Temp) {
        if let Ok(dir) = self.parent_dir(self.needs[t.need].id, false) {
            let _ = sys::unlinkat(dir.0, &self.temp_name(t.need), 0);
        }
    }

    fn data(&mut self, n: usize, off: u64, bytes: &[u8]) -> Result<()> {
        if self.needs[n].st != St::Asked {
            return Ok(());
        }
        if self.temp.is_none() {
            self.temp = Some(self.make_temp(n)?);
        }
        sys::pwrite(self.temp.as_ref().unwrap().file.0, bytes, off)
    }

    fn end(&mut self, n: usize, ok: bool) -> Result<()> {
        let temp = self.temp.take();
        self.asked.retain(|&a| a != n);
        self.asked_bytes -= self.needs[n].m.size;
        if self.needs[n].st != St::Asked || !ok {
            if let Some(t) = temp {
                self.discard(t);
            }
            match self.needs[n].st {
                St::Asked => return Err(retry("is changing at the peer")),
                St::Broken => self.needs[n].st = St::Failed,
                _ => {}
            }
            return Ok(());
        }
        let m = self.needs[n].m;
        let id = self.needs[n].id;
        if temp.is_none() && self.needs[n].src == Some((id, self.ix.meta(id))) && self.ix.e[id as usize].size == m.size {
            return self.restamp(n);
        }
        let t = match temp {
            Some(t) => t,
            None => self.make_temp(n)?,
        };
        self.arrived(t)
    }

    fn arrived(&mut self, t: Temp) -> Result<()> {
        let m = self.needs[t.need].m;
        let now = sys::fstat(t.file.0)?;
        // Содержимое пришло не всё.
        if now.size != m.size {
            self.discard(t);
            return Err(retry("is changing at the peer"));
        }
        sys::set_meta(t.file.0, now.mode, m.mode, m.mtime)?;
        self.needs[t.need].m.ino = now.ino;
        // Большому запись начинаем сразу, пока идут остальные.
        if m.size > BLOCK as u64 {
            write_out(&t);
        }
        self.needs[t.need].st = St::Ready;
        if self.ready.is_empty() {
            self.ready_at = Instant::now();
        }
        self.ready_bytes += m.size;
        self.ready.push(t);
        Ok(())
    }

    /// Содержимое, пришедшее без запроса. Что не подошло, запросит `pull`.
    fn content(&mut self, id: u32, ver: [u32; 2], bytes: &[u8]) -> Result<()> {
        let e = self.ix.e[id as usize];
        let Some(n) = (e.need as usize).checked_sub(1) else { return Ok(()) };
        let need = &self.needs[n];
        let m = need.m;
        if need.st != St::Idle || need.dead || need.ver != ver || m.kind != FILE || m.size != bytes.len() as u64
            || bytes.len() > BLOCK
            || self.ready.len() >= BATCH || self.folders[self.ix.root(id) as usize].err.is_some()
        {
            return Ok(());
        }
        if e.state == LIVE && e.kind == FILE && e.size == m.size {
            if e.mtime == m.mtime && m.mode & SWAPPED == 0 {
                return Ok(());
            }
            if self.hash_file(id)?.first().is_none_or(|&h| h == xxh64(bytes, 0)) {
                return self.restamp(n);
            }
        }
        self.needs[n].src = None;
        let t = self.make_temp(n)?;
        if let Err(e) = sys::pwrite(t.file.0, bytes, 0) {
            self.discard(t);
            return Err(e);
        }
        self.pushed = true;
        self.arrived(t)
    }

    fn delete_all(&mut self, dels: Vec<usize>) {
        // Дети идут после родителей, удалять надо наоборот.
        for n in dels.into_iter().rev() {
            if self.needs[n].st == St::Idle && let Err(e) = self.delete(n) {
                self.fail(n, e);
            }
        }
    }

    /// Ставит принятое на место; внутри git — только то, перед чем в .git уже ничего не ждут.
    fn commit(&mut self) {
        if self.ready.is_empty() {
            return;
        }
        self.pushed = false;
        let asked = self.asked.iter().map(|&n| (n, &self.needs[n]));
        // Первое, чего ещё ждёт .git.
        let first = asked.clone().filter(|(_, n)| n.git && n.st != St::Done).map(|(n, _)| n).min().unwrap_or(self.next).min(self.next);
        // Содержимое, обещанное запросам, которые ещё ждут ответа.
        let used: Vec<u32> = asked.filter(|(_, n)| n.st == St::Asked).filter_map(|(_, n)| n.src).map(|(s, _)| s).collect();
        let (ready, rest) = std::mem::take(&mut self.ready).into_iter().partition(|t: &Temp| {
            let need = &self.needs[t.need];
            !used.contains(&need.id) && (t.need < first || !need.git)
        });
        self.ready_at = Instant::now();
        let ready: Vec<Temp> = ready;
        self.ready = rest;
        if ready.is_empty() {
            return;
        }
        self.ready_bytes = self.ready.iter().map(|t| self.needs[t.need].m.size).sum();
        // Без fsync после сбоя питания пустышка выглядела бы свежей правкой и уехала бы пиру.
        let sync = |t: &Temp| sys::check(unsafe { libc::fsync(t.file.0) });
        // Иначе fsync ждал бы каждый файл отдельно.
        if ready.len() > 1 && ready.len() < TOGETHER_MOST {
            ready.iter().for_each(write_out);
        }
        let fds: Vec<i32> = ready.iter().map(|t| t.file.0).collect();
        // После fsync btrfs хранит и новое имя, после syncfs — нет: ветка git обогнала бы уже поставленные объекты.
        let git = ready.iter().any(|t| self.needs[t.need].git);
        let together = if !git && fds.len() > 2 && fds.len() < TOGETHER_MOST { sys::fsync_all(&fds) } else { None };
        let failed: Vec<Option<Error>> = together.unwrap_or_else(|| {
            let all = (git || ready.len() >= SYNCFS_FROM) && sys::check(unsafe { libc::syncfs(fds[0]) }).is_ok();
            ready.iter().map(|t| if all { None } else { sync(t).err() }).collect()
        });
        for (t, e) in ready.into_iter().zip(failed) {
            let n = t.need;
            if self.needs[n].st != St::Ready {
                self.discard(t);
            } else if let Some(e) = e {
                self.discard(t);
                self.fail(n, e);
            } else {
                let tmp = self.temp_name(n);
                let r = self.parent_dir(self.needs[n].id, false).and_then(|dir| self.place(n, &dir, &tmp));
                if let Err(e) = r {
                    self.discard(t);
                    self.fail(n, e);
                }
            }
        }
    }

    // ---- Сеть ----

    fn greet(&mut self) {
        let (j, names) = (&self.journal, &self.names);
        let p = self.peer.as_mut().unwrap();
        p.connected = true;
        p.frame(HELLO, |b| {
            put_text(b, PROTOCOL);
            put_text(b, self.cfg.name.as_bytes());
            for n in [j.epoch, j.peer_epoch, j.peer_seq] {
                b.extend(n.to_le_bytes());
            }
            for n in names {
                put_text(b, n.as_bytes());
            }
        });
    }

    /// `keep`: принятое ещё годится.
    fn disconnect(&mut self, why: &str, keep: bool) {
        if self.peer.as_ref().is_some_and(|p| p.hello) {
            eprintln!("peer disconnected: {why}");
        }
        if keep {
            self.commit();
        } else {
            self.drop_partial();
        }
        if let Some(t) = self.temp.take_if(|t| keep && self.needs[t.need].st == St::Asked && self.needs[t.need].m.size > BLOCK as u64) {
            self.drop_partial();
            self.partial = Some(Partial { id: self.needs[t.need].id, name: self.temp_name(t.need), file: t.file });
        }
        self.peer = None;
        let temps: Vec<Temp> = std::mem::take(&mut self.ready).into_iter().chain(self.temp.take()).collect();
        for t in temps {
            self.discard(t);
        }
        for n in std::mem::take(&mut self.needs) {
            self.ix.e[n.id as usize].need = 0;
        }
        (self.open, self.next, self.asked_bytes, self.ready_bytes) = (0, 0, 0, 0);
        self.late.clear();
        self.asked.clear();
        self.dels.clear();
        self.git_dels.clear();
        self.gone.clear();
        self.changed.clear();
        self.dir_cache = None;
        self.save();
    }

    /// Чей вызов остаётся, когда позвонили оба.
    fn leads(&self) -> bool {
        self.cfg.name > self.cfg.peer
    }

    fn dial(&mut self) {
        let addr = self.cfg.peer_addr;
        let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_STREAM | libc::SOCK_NONBLOCK | libc::SOCK_CLOEXEC, 0) };
        let sa = libc::sockaddr_in {
            sin_family: libc::AF_INET as u16,
            sin_port: addr.port().to_be(),
            sin_addr: libc::in_addr { s_addr: u32::from(*addr.ip()).to_be() },
            sin_zero: [0; 8],
        };
        let sock = unsafe { TcpStream::from_raw_fd(fd) };
        tune(fd);
        let r = unsafe { libc::connect(fd, &sa as *const _ as *const _, size_of_val(&sa) as u32) };
        if r == 0 || is(&Error::last_os_error(), libc::EINPROGRESS) {
            self.peer = Some(Peer::new(sock, false));
        }
    }

    fn accept(&mut self, l: &TcpListener) {
        while let Ok((sock, from)) = l.accept() {
            if from.ip() != *self.cfg.peer_addr.ip() || sock.set_nonblocking(true).is_err() {
                continue;
            }
            // Встречные вызовы: обе стороны должны оставить один и тот же.
            if self.leads() && self.peer.as_ref().is_some_and(|p| p.connected && !p.hello && !p.incoming) {
                continue;
            }
            // Старое соединение могло остаться от уснувшего ноутбука.
            self.disconnect("reconnected", true);
            tune(sock.as_raw_fd());
            self.peer = Some(Peer::new(sock, true));
            self.greet();
        }
    }

    fn receive_all(&mut self) -> Result<()> {
        let p = self.peer.as_mut().unwrap();
        let (mut inb, mut head, mut len) = (std::mem::take(&mut p.inb), p.in_head, p.in_len);
        let mut total = 0;
        let mut eof = None;
        while total < 4 << 20 && eof.is_none() {
            // Начало недочитанного двигается редко: копировать его при каждом чтении заметно.
            if head > 2 * CHUNK {
                inb.copy_within(head..head + len, 0);
                head = 0;
            }
            let end = head + len;
            if inb.len() < end + CHUNK {
                inb.resize(end + CHUNK, 0);
            }
            match self.peer.as_mut().unwrap().sock.read(&mut inb[end..end + CHUNK]) {
                Ok(0) => eof = Some(Error::from(ErrorKind::UnexpectedEof)),
                Ok(n) => {
                    len += n;
                    total += n;
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                Err(e) => eof = Some(e),
            }
            let (mut at, end) = (head, head + len);
            while end - at >= 4 {
                let n = u32::from_le_bytes(inb[at..at + 4].try_into().unwrap()) as usize;
                if n == 0 || n > 256 << 20 {
                    return Err(Error::other("corrupted stream"));
                }
                if end - at - 4 < n {
                    break;
                }
                self.message(inb[at + 4], Reader(&inb[at + 5..at + 4 + n]))?;
                at += 4 + n;
            }
            len = end - at;
            head = if len > 0 { at } else { 0 };
        }
        if len == 0 && inb.len() > 1 << 20 {
            inb = vec![];
        }
        if let Some(e) = eof {
            return Err(e);
        }
        let p = self.peer.as_mut().unwrap();
        (p.inb, p.in_head, p.in_len) = (inb, head, len);
        Ok(())
    }

    fn message(&mut self, kind: u8, mut r: Reader) -> Result<()> {
        if kind != HELLO && !self.peer.as_ref().unwrap().hello {
            return Err(Error::other("no hello"));
        }
        match kind {
            HELLO => {
                if r.text()? != PROTOCOL || r.text()? != self.cfg.peer.as_bytes() {
                    return Err(Error::other("wrong peer or version"));
                }
                let p = self.peer.as_mut().unwrap();
                p.hello = true;
                p.epoch = r.u64()?;
                p.full = r.u64()? != self.journal.epoch;
                p.acked = r.u64()?;
                while !r.0.is_empty() {
                    let name = r.text()?;
                    p.map.push(self.names.iter().position(|n| n.as_bytes() == name).map(|i| i as u32));
                }
                if p.full {
                    p.acked = 0;
                }
                let e = &self.ix.e;
                let mut ids: Vec<u32> = (self.names.len()..e.len()).filter(|&id| p.full || e[id].seq > p.acked).map(|id| id as u32).collect();
                // Папки, удаления и принятое от пира — по номеру; своё — как менялось, иначе ссылка в .git обгонит свои объекты.
                ids.sort_unstable_by_key(|&id| {
                    let e = &e[id as usize];
                    if e.seq != 0 && e.state == LIVE && e.kind != DIR { 1 << 63 | e.seq } else { id as u64 }
                });
                (p.first, p.since) = (ids.len(), self.ix.seq);
                self.changed = ids.into();
                self.sent_seq = 0;
                eprintln!("peer connected");
                if self.journal.bloated() {
                    self.journal.compact(&self.ix, &self.names, self.peer.as_ref().unwrap().acked)?;
                }
            }
            ENTRIES => {
                while !r.0.is_empty() {
                    self.receive(r.record()?);
                }
                self.peer.as_mut().unwrap().synced = None;
                self.save();
            }
            CONTENT => {
                let folder = r.u16()? as usize;
                let ver = [r.u32()?, r.u32()?];
                let path = r.text()?;
                let root = self.peer.as_ref().unwrap().map.get(folder).copied().flatten();
                if let Some(root) = root.filter(|_| fits(path)) {
                    let id = self.ix.intern_path(root, path);
                    let _ = self.content(id, ver, r.0);
                }
            }
            SYNCED => self.peer.as_mut().unwrap().synced = Some(r.u64()?),
            REQUEST => {
                let token = r.u32()?;
                let folder = r.u16()? as usize;
                let ver = [r.u32()?, r.u32()?];
                let path = r.text()?;
                let hashes = r.0.chunks_exact(8).map(|h| u64::from_le_bytes(h.try_into().unwrap())).collect();
                let root = self.peer.as_ref().unwrap().map.get(folder).copied().flatten();
                let id = root.filter(|_| fits(path)).map(|root| self.ix.intern_path(root, path));
                let id = id.filter(|&id| self.ix.e[id as usize].ver == ver && self.ix.e[id as usize].kind == FILE);
                let (id, m) = id.map_or((NIL, self.ix.meta(0)), |id| (id, self.ix.meta(id)));
                let s = Serve { token, id, file: None, m, hashes, off: 0 };
                self.peer.as_mut().unwrap().serve.push_back(s);
            }
            DATA | END => {
                let n = r.u32()? as usize;
                if !self.asked.contains(&n) {
                    return Err(Error::other("unrequested reply"));
                }
                let res = if kind == DATA { r.u64().and_then(|off| self.data(n, off, r.0)) } else { r.u8().and_then(|ok| self.end(n, ok == 1)) };
                if let Err(e) = res {
                    self.fail(n, e);
                    if kind == DATA {
                        self.needs[n].st = St::Broken;
                    }
                    if let Some(t) = self.temp.take() {
                        self.discard(t);
                    }
                }
            }
            _ => return Err(Error::other("unknown message")),
        }
        Ok(())
    }

    /// Наполняет исходящий буфер: сначала индекс, затем файлы по запросам.
    fn feed(&mut self) {
        let Some(mut p) = self.peer.take_if(|p| p.hello) else { return };
        while p.queued() < OUT_HIGH && !self.changed.is_empty() {
            let (mut left, since, full, acked) = (p.first, p.since, p.full, p.acked);
            let (mut push, mut budget) = (vec![], p.push);
            p.frame(ENTRIES, |b| {
                let start = b.len();
                while b.len() - start < 64 << 10 {
                    let Some(id) = self.changed.pop_front() else { break };
                    let first = left > 0;
                    left -= first as usize;
                    let e = &self.ix.e[id as usize];
                    // Изменённая уже после соединения стоит в очереди ещё раз, дальше.
                    if (e.state == LIVE || e.state == DEAD) && (full || e.seq > acked) && !(first && e.seq > since) {
                        self.ix.encode(b, id);
                        if !(first && full) && e.state == LIVE && e.kind == FILE && e.size <= BLOCK as u64 && e.size + PUSH / BATCH as u64 <= budget {
                            // Больше BATCH файлов получатель без запроса не примет.
                            budget -= e.size + PUSH / BATCH as u64;
                            push.push(id);
                        }
                    }
                }
            });
            (p.first, p.push) = (left, budget);
            for id in push {
                self.push(&mut p, id);
            }
        }
        if self.changed.is_empty() && self.sent_seq != self.ix.seq + 1 {
            self.sent_seq = self.ix.seq + 1;
            let seq = self.ix.seq;
            p.frame(SYNCED, |b| b.extend(seq.to_le_bytes()));
            p.push = PUSH;
        }
        // Совпавшие блоки ничего не добавляют в буфер, поэтому прочитанное ограничено отдельно.
        let mut budget = 32 << 20;
        while p.queued() < OUT_HIGH && budget > 0 {
            let Some(mut s) = p.serve.pop_front() else { break };
            match self.serve(&mut p, &mut s, &mut budget) {
                Ok(false) => p.serve.push_front(s),
                r => p.frame(END, |b| {
                    b.extend(s.token.to_le_bytes());
                    b.push(r.is_ok() as u8);
                }),
            }
        }
        self.dir_cache = None;
        self.peer = Some(p);
    }

    /// Содержимое без запроса; не вышло — его запросят.
    fn push(&mut self, p: &mut Peer, id: u32) {
        let Ok(f) = self.open_file(id) else { return };
        let (m, ver) = (self.ix.meta(id), self.ix.e[id as usize].ver);
        let (at, mut ok) = (p.out.len(), false);
        p.frame(CONTENT, |b| {
            b.extend((self.ix.root(id) as u16).to_le_bytes());
            b.extend(ver[0].to_le_bytes());
            b.extend(ver[1].to_le_bytes());
            put_text(b, &self.ix.path(id));
            ok = sys::append(f.0, b, m.size as usize, 0).unwrap_or(false) && sys::fstat(f.0).is_ok_and(|now| now == m);
        });
        if !ok {
            p.out.truncate(at);
        }
    }

    /// Шлёт очередные блоки файла; `true`, когда он кончился.
    fn serve(&mut self, p: &mut Peer, s: &mut Serve, budget: &mut i64) -> Result<bool> {
        if s.id == NIL {
            return Err(retry("no such file"));
        }
        if s.file.is_none() {
            s.file = Some(self.open_file(s.id)?);
        }
        let fd = s.file.as_ref().unwrap().0;
        while s.off < s.m.size {
            if p.queued() >= OUT_HIGH || *budget <= 0 {
                return Ok(false);
            }
            let n = (s.m.size - s.off).min(BLOCK as u64) as usize;
            *budget -= n as i64;
            let at = p.out.len();
            p.out.extend(((n + 13) as u32).to_le_bytes());
            p.out.push(DATA);
            p.out.extend(s.token.to_le_bytes());
            p.out.extend(s.off.to_le_bytes());
            let body = p.out.len();
            if !sys::append(fd, &mut p.out, n, s.off).unwrap_or(false) {
                p.out.truncate(at);
                break;
            }
            let theirs = s.hashes.get((s.off / BLOCK as u64) as usize);
            if theirs.is_some_and(|&h| h == xxh64(&p.out[body..], 0)) {
                p.out.truncate(at);
            }
            s.off += n as u64;
        }
        // Недочитанное из-за ошибки диска целым не назвать.
        if s.off < s.m.size || sys::fstat(fd)? != s.m {
            self.mark(s.id);
            return Err(retry("changed"));
        }
        Ok(true)
    }

    fn send(&mut self) -> Result<()> {
        let p = self.peer.as_mut().unwrap();
        while p.head < p.out.len() {
            match p.sock.write(&p.out[p.head..]) {
                Ok(n) => p.head += n,
                Err(e) if e.kind() == ErrorKind::WouldBlock => break,
                Err(e) => return Err(e),
            }
        }
        if p.head == p.out.len() {
            p.out.clear();
            p.head = 0;
        } else if p.head > OUT_HIGH {
            p.out.drain(..p.head);
            p.head = 0;
        }
        Ok(())
    }

    // ---- Управление ----

    fn control(&mut self, s: UnixStream) -> Result<()> {
        s.set_read_timeout(Some(Duration::from_secs(1)))?;
        s.set_write_timeout(Some(Duration::from_secs(1)))?;
        let mut line = String::new();
        BufReader::new(&s).read_line(&mut line)?;
        let mut out = vec![];
        match line.trim().split_once(' ').unwrap_or((line.trim(), "")) {
            ("status", _) => self.status(&mut out),
            ("rescan", _) => {
                self.rescan = true;
                out.extend(b"ok\n");
            }
            ("list", name) => {
                for id in self.names.len() as u32..self.ix.e.len() as u32 {
                    let e = &self.ix.e[id as usize];
                    if e.state == LIVE && self.names[self.ix.root(id) as usize] == name {
                        out.extend(self.ix.path(id));
                        out.extend(if e.kind == DIR { &b"/\n"[..] } else { b"\n" });
                    }
                }
            }
            _ => out.extend(b"?\n"),
        }
        (&s).write_all(&out)
    }

    fn status(&self, out: &mut Vec<u8>) {
        let peer = match &self.peer {
            Some(p) if p.hello && p.synced.is_some() && self.changed.is_empty() && p.out.is_empty() => "online",
            Some(p) if p.hello => "syncing",
            _ => "offline",
        };
        let watches = self.wds.iter().filter(|&&w| w != NIL).count();
        let _ = writeln!(out, "peer={peer} watches={watches} pending={}", self.dirty.len());
        if let Some(e) = &self.cfg_err {
            let _ = writeln!(out, "    previous config stays in force: {e}");
        }
        if let Some(e) = &self.watch_err {
            let _ = writeln!(out, "    inotify: {e}");
        }
        let mut rows = vec![(0, 0, vec![], vec![]); self.folders.len()];
        let conflicts = self.ix.names_have(b".sync-conflict-");
        // Соседи обычно из одного каталога.
        let (mut up, mut root) = (NIL, 0);
        for id in self.names.len() as u32..self.ix.e.len() as u32 {
            let e = &self.ix.e[id as usize];
            if e.state == LIVE && e.kind != DIR {
                if e.parent != up {
                    (up, root) = (e.parent, self.ix.root(id) as usize);
                }
                let row = &mut rows[root];
                row.0 += 1;
                if conflicts && self.ix.name(id).windows(15).any(|w| w == b".sync-conflict-") {
                    row.2.push(id);
                }
            }
        }
        for n in self.needs.iter().filter(|n| n.st != St::Done) {
            let row = &mut rows[self.ix.root(n.id) as usize];
            row.1 += 1;
            if n.st == St::Failed {
                row.3.push((n.id, &n.err));
            }
        }
        for (f, (files, need, conflicts, errors)) in self.folders.iter().zip(rows) {
            let state = if f.err.is_some() { "stopped" } else { "ok" };
            let _ = write!(out, "{:32} {state:10} files={files:<7} need={need:<5} errors={}", config::show(&f.name), errors.len());
            if !conflicts.is_empty() {
                let _ = write!(out, "  conflicts={} ⚠ RESOLVE", conflicts.len());
            }
            let _ = writeln!(out);
            if let Some(e) = &f.err {
                let _ = writeln!(out, "    {e}");
            }
            for id in conflicts {
                let _ = writeln!(out, "    {}", String::from_utf8_lossy(&self.ix.path(id)));
            }
            for (id, e) in errors {
                let _ = writeln!(out, "    {}: {e}", String::from_utf8_lossy(&self.ix.path(id)));
            }
        }
    }

    /// Возвращает системе память, занятую под работу, которой сейчас нет.
    fn rest(&mut self) {
        self.needs.shrink_to_fit();
        self.late.shrink_to_fit();
        self.asked.shrink_to_fit();
        self.git_dels.shrink_to_fit();
        self.dels.shrink_to_fit();
        self.dirty.shrink_to_fit();
        self.quick.shrink_to_fit();
        self.changed.shrink_to_fit();
        if let Some(p) = &mut self.peer {
            if p.in_len == 0 {
                p.inb = vec![];
            }
            p.out.shrink_to_fit();
            p.serve.shrink_to_fit();
        }
        self.journal.rest();
        unsafe { libc::malloc_trim(0) };
    }

    pub fn run(mut self, control: UnixListener) -> Result<()> {
        control.set_nonblocking(true)?;
        let mut listen: Option<TcpListener> = None;
        let waker = waker()?;
        let rules = self.folders.iter().fold(0, |sum, f| xxh64(&f.rules.sum().to_le_bytes(), xxh64(f.name.as_bytes(), sum)));
        self.journal.set_rules(rules);
        self.scan_all();
        let now = Instant::now();
        let (mut tick, mut rescan, mut cleanup, mut dial, mut events) = (now + TICK, now + RESCAN, now, now, now);
        let mut bind = now;
        // Разные сроки, чтобы встречные вызовы не сталкивались раз за разом.
        let first_redial = Duration::from_secs(if self.leads() { 1 } else { 2 });
        let mut redial = first_redial;
        let mut pace = Duration::ZERO;
        loop {
            let now = Instant::now();
            // Адрес может появиться позже программы: сеть при включении поднимается не сразу.
            if listen.is_none() && now >= bind {
                bind = now + RECONNECT;
                listen = TcpListener::bind(self.cfg.addr).ok().filter(|l| l.set_nonblocking(true).is_ok());
            }
            if now >= tick {
                tick = now + TICK;
                for f in &mut self.folders {
                    self.rescan |= f.err.take().is_some();
                }
                self.retry_failed();
                self.rest();
            }
            if now >= rescan || self.rescan {
                rescan = now + RESCAN;
                self.scan_all();
            }
            if now >= cleanup {
                cleanup = now + CLEANUP;
                clean_versions(&config::versions());
            }
            if self.cfg_due.is_some_and(|t| now >= t) {
                self.reload();
            }
            if !self.quick.is_empty() {
                self.flush_quick();
            }
            let flush = self.first_event.map(|first| (self.last_event + SETTLE).min(first + SETTLE_MAX));
            if flush.is_some_and(|t| now >= t) {
                self.flush_dirty();
            }
            if self.peer.is_none() && now >= dial {
                dial = now + RECONNECT;
                self.dial();
            }
            if self.peer.as_ref().is_some_and(|p| p.hello) {
                self.pull();
                self.feed();
            }
            if self.peer.as_ref().is_some_and(|p| p.connected && p.head < p.out.len())
                && let Err(e) = self.send()
            {
                self.disconnect(&e.to_string(), true);
            }

            let mut due = tick.min(rescan).min(cleanup);
            if self.first_event.is_some() {
                due = due.min((self.last_event + SETTLE).min(self.first_event.unwrap() + SETTLE_MAX));
            }
            if listen.is_none() {
                due = due.min(bind);
            }
            if self.peer.is_none() {
                due = due.min(dial);
            }
            if !self.ready.is_empty() && self.peer.as_ref().is_some_and(|p| p.synced.is_some()) {
                due = due.min(self.ready_at + COMMIT_EVERY);
            }
            due = due.min(self.cfg_due.unwrap_or(due));
            let calm = now >= events;
            if !calm {
                due = due.min(events);
            }
            // Буфер ушёл весь, а слать ещё есть что: сокет об этом не разбудит.
            let more = |p: &Peer| p.hello && p.queued() == 0 && (!p.serve.is_empty() || !self.changed.is_empty());
            if self.rescan || self.peer.as_ref().is_some_and(more) {
                due = now;
            }
            let pfd = |fd, on, ev| libc::pollfd { fd: if on { fd } else { -1 }, events: ev, revents: 0 };
            let (sock, want) = match &self.peer {
                Some(p) if !p.connected => (p.sock.as_raw_fd(), libc::POLLOUT),
                Some(p) => (p.sock.as_raw_fd(), libc::POLLIN | if p.queued() > 0 { libc::POLLOUT } else { 0 }),
                None => (-1, 0),
            };
            let mut fds = [
                pfd(self.ino.0, calm, libc::POLLIN),
                pfd(control.as_raw_fd(), true, libc::POLLIN),
                pfd(listen.as_ref().map_or(-1, |l| l.as_raw_fd()), true, libc::POLLIN),
                pfd(sock, true, want),
                pfd(self.cfg_ino.0, true, libc::POLLIN),
                pfd(waker.0, true, libc::POLLIN),
            ];
            let wait = due.saturating_duration_since(Instant::now());
            let ms = wait.as_millis() as i32 + (wait.subsec_nanos() % 1_000_000 > 0) as i32;
            unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as u64, ms) };

            if fds[5].revents != 0 {
                let mut buf = [0u8; 8];
                unsafe { libc::read(waker.0, buf.as_mut_ptr() as *mut _, buf.len()) };
                // Во сне часы соединения стоят: сам ноутбук ещё долго считал бы его живым.
                self.disconnect("woke up", true);
                (dial, redial) = (Instant::now(), first_redial);
                continue;
            }
            if fds[0].revents != 0 {
                self.read_events();
                let now = Instant::now();
                pace = if now > events + EVENTS_EVERY { Duration::ZERO } else { (pace * 2 + Duration::from_millis(1)).min(EVENTS_EVERY) };
                events = now + pace;
            }
            if fds[4].revents != 0 {
                let mut buf = [0u8; 4096];
                while unsafe { libc::read(self.cfg_ino.0, buf.as_mut_ptr() as *mut _, buf.len()) } > 0 {}
                self.cfg_due = Some(Instant::now() + SETTLE);
            }
            if fds[1].revents != 0 && let Ok((s, _)) = control.accept() {
                let _ = self.control(s);
            }
            if fds[3].revents != 0 {
                let p = self.peer.as_ref().unwrap();
                let r = if p.connected {
                    if fds[3].revents & !libc::POLLOUT != 0 { self.receive_all() } else { Ok(()) }
                } else {
                    match p.sock.take_error() {
                        Ok(None) => {
                            self.greet();
                            Ok(())
                        }
                        Ok(Some(e)) | Err(e) => Err(e),
                    }
                };
                if let Err(e) = r {
                    let worked = self.peer.as_ref().is_some_and(|p| p.hello || p.incoming);
                    self.disconnect(&e.to_string(), true);
                    if worked {
                        redial = first_redial;
                    }
                    dial = Instant::now() + redial;
                    redial = (redial * 2).min(RECONNECT);
                }
            }
            if fds[2].revents != 0 {
                self.accept(listen.as_ref().unwrap());
            }
        }
    }
}

/// Прореживает архив: первый час — по версии на 30 с, сутки — на час, месяц — на день, старше — ничего.
fn clean_versions(dir: &Path) {
    let Ok(list) = std::fs::read_dir(dir) else { return };
    let now = sys::now_ns() / 1_000_000_000;
    let mut files: Vec<(Vec<u8>, i64, PathBuf)> = vec![];
    for e in list.flatten() {
        if e.file_type().is_ok_and(|t| t.is_dir()) {
            clean_versions(&e.path());
            let _ = std::fs::remove_dir(e.path());
            continue;
        }
        let name = e.file_name().as_bytes().to_vec();
        let tag = name.iter().rposition(|&b| b == b'~').filter(|&i| name.len() >= i + 16);
        if let Some(i) = tag
            && let Some(at) = sys::parse_stamp(&name[i + 1..i + 16])
        {
            files.push(([&name[..i], &name[i + 16..]].concat(), at, e.path()));
        }
    }
    files.sort();
    let mut kept: Option<(&[u8], i64)> = None;
    for (base, at, path) in &files {
        let age = now - at;
        let step = if age < 3600 { 30 } else if age < 86400 { 3600 } else { 86400 };
        if age > 30 * 86400 || kept.is_some_and(|(b, t)| b == base && at - t < step) {
            let _ = std::fs::remove_file(path);
        } else {
            kept = Some((base, *at));
        }
    }
}
