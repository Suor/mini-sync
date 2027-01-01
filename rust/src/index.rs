//! Дерево всех папок в плоских массивах и его журнал на диске.
use crate::sys::{DIR, FILE, LINK, Meta, SWAPPED, TOUCHED};
use std::fs::File;
use std::io::{Error, Result, Write};
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use xxhash_rust::xxh64::xxh64;

/// Имя встретилось, но в индексе его нет.
pub const ABSENT: u8 = 0;
pub const LIVE: u8 = 1;
/// Удалён; хранит версию удаления.
pub const DEAD: u8 = 2;
/// Закрыт правилами на этой машине: не отправляется и не принимается.
pub const HIDDEN: u8 = 3;

pub const NIL: u32 = u32::MAX;

#[derive(Clone, Copy)]
pub struct Entry {
    /// У симлинка `size` и `mtime` — длина и место цели в `names`; у удалённого `mtime` — время удаления.
    pub size: u64,
    pub mtime: i64,
    pub ino: u64,
    /// 0 — пир уже знает эту версию.
    pub seq: u64,
    pub ver: [u32; 2],
    pub parent: u32,
    pub next: u32,
    pub child: u32,
    name: u32,
    pub wd: i32,
    /// Номер в `needs` плюс один.
    pub need: u32,
    pub mode: u16,
    name_len: u8,
    pub kind: u8,
    pub state: u8,
    pub seen: bool,
    pub dirty: bool,
    /// Уже отправлен без паузы, следующая правка ждёт тишины.
    pub hot: bool,
}

/// Запись в том виде, в каком она идёт по сети и в журнал.
#[derive(Clone, Debug)]
pub struct Record {
    pub folder: u16,
    pub state: u8,
    pub kind: u8,
    pub mode: u16,
    pub size: u64,
    pub mtime: i64,
    pub ver: [u32; 2],
    pub seq: u64,
    pub path: Vec<u8>,
    pub target: Vec<u8>,
}

pub struct Reader<'a>(pub &'a [u8]);

impl<'a> Reader<'a> {
    pub fn bytes(&mut self, n: usize) -> Result<&'a [u8]> {
        if n > self.0.len() {
            return Err(Error::other("truncated record"));
        }
        let (a, b) = self.0.split_at(n);
        self.0 = b;
        Ok(a)
    }
    pub fn u8(&mut self) -> Result<u8> {
        Ok(self.bytes(1)?[0])
    }
    pub fn u16(&mut self) -> Result<u16> {
        Ok(u16::from_le_bytes(self.bytes(2)?.try_into().unwrap()))
    }
    pub fn u32(&mut self) -> Result<u32> {
        Ok(u32::from_le_bytes(self.bytes(4)?.try_into().unwrap()))
    }
    pub fn u64(&mut self) -> Result<u64> {
        Ok(u64::from_le_bytes(self.bytes(8)?.try_into().unwrap()))
    }
    pub fn text(&mut self) -> Result<&'a [u8]> {
        let n = self.u16()?;
        self.bytes(n as usize)
    }
    pub fn record(&mut self) -> Result<Record> {
        Ok(Record {
            folder: self.u16()?,
            state: self.u8()?,
            kind: self.u8()?,
            mode: self.u16()?,
            size: self.u64()?,
            mtime: self.u64()? as i64,
            ver: [self.u32()?, self.u32()?],
            seq: self.u64()?,
            path: self.text()?.to_vec(),
            target: self.text()?.to_vec(),
        })
    }
}

pub fn put_text(out: &mut Vec<u8>, s: &[u8]) {
    out.extend((s.len() as u16).to_le_bytes());
    out.extend(s);
}

#[derive(Default)]
pub struct Index {
    pub e: Vec<Entry>,
    names: Vec<u8>,
    table: Vec<u32>,
    pub seq: u64,
}

fn slot_hash(parent: u32, name: &[u8]) -> usize {
    xxh64(name, parent as u64) as usize
}

impl Index {
    /// Есть ли такое хоть в одном имени: куда быстрее, чем спрашивать каждое.
    pub fn names_have(&self, part: &[u8]) -> bool {
        let (all, n) = (self.names.as_ptr() as *const _, self.names.len());
        !unsafe { libc::memmem(all, n, part.as_ptr() as *const _, part.len()) }.is_null()
    }

    pub fn name(&self, id: u32) -> &[u8] {
        let e = &self.e[id as usize];
        &self.names[e.name as usize..][..e.name_len as usize]
    }

    pub fn target(&self, id: u32) -> &[u8] {
        let e = &self.e[id as usize];
        if e.kind == LINK && e.state == LIVE { &self.names[e.mtime as usize..][..e.size as usize] } else { b"" }
    }

    pub fn add_root(&mut self) -> u32 {
        let id = self.e.len() as u32;
        self.push(id, b"");
        let e = &mut self.e[id as usize];
        (e.kind, e.state) = (DIR, LIVE);
        id
    }

    fn push(&mut self, parent: u32, name: &[u8]) {
        let at = self.names.len() as u32;
        self.names.extend(name);
        self.e.push(Entry {
            size: 0,
            mtime: 0,
            ino: 0,
            seq: 0,
            ver: [0, 0],
            parent,
            next: NIL,
            child: NIL,
            name: at,
            wd: -1,
            need: 0,
            mode: 0,
            name_len: name.len() as u8,
            kind: 0,
            state: ABSENT,
            seen: false,
            dirty: false,
            hot: false,
        });
    }

    fn slot(&self, parent: u32, name: &[u8]) -> usize {
        let mask = self.table.len() - 1;
        let mut i = slot_hash(parent, name) & mask;
        loop {
            let id = self.table[i];
            if id == NIL || (self.e[id as usize].parent == parent && self.name(id) == name) {
                return i;
            }
            i = (i + 1) & mask;
        }
    }

    pub fn find(&self, parent: u32, name: &[u8]) -> Option<u32> {
        if self.table.is_empty() {
            return None;
        }
        Some(self.table[self.slot(parent, name)]).filter(|&id| id != NIL)
    }

    pub fn intern(&mut self, parent: u32, name: &[u8]) -> u32 {
        if self.e.len() * 2 >= self.table.len() {
            self.table = vec![NIL; (self.table.len() * 2).max(1024)];
            for id in 0..self.e.len() as u32 {
                let p = self.e[id as usize].parent;
                if p != id {
                    let s = self.slot(p, self.name(id));
                    self.table[s] = id;
                }
            }
        }
        let s = self.slot(parent, name);
        if self.table[s] != NIL {
            return self.table[s];
        }
        let id = self.e.len() as u32;
        self.table[s] = id;
        self.push(parent, name);
        self.e[id as usize].next = self.e[parent as usize].child;
        self.e[parent as usize].child = id;
        id
    }

    pub fn intern_path(&mut self, root: u32, path: &[u8]) -> u32 {
        path.split(|&b| b == b'/').fold(root, |id, name| self.intern(id, name))
    }

    pub fn root(&self, mut id: u32) -> u32 {
        while self.e[id as usize].parent != id {
            id = self.e[id as usize].parent;
        }
        id
    }

    /// Путь от корня папки.
    pub fn path(&self, mut id: u32) -> Vec<u8> {
        let mut chain = Vec::with_capacity(16);
        while self.e[id as usize].parent != id {
            chain.push(id);
            id = self.e[id as usize].parent;
        }
        let mut out = Vec::with_capacity(128);
        for id in chain.into_iter().rev() {
            if !out.is_empty() {
                out.push(b'/');
            }
            out.extend(self.name(id));
        }
        out
    }

    pub fn children(&self, id: u32) -> Vec<u32> {
        let mut out = vec![];
        let mut c = self.e[id as usize].child;
        while c != NIL {
            out.push(c);
            c = self.e[c as usize].next;
        }
        out
    }

    pub fn set(&mut self, id: u32, state: u8, m: Meta, target: &[u8]) {
        let (mut size, mut mtime) = (m.size, m.mtime);
        if m.kind == LINK && state == LIVE {
            (size, mtime) = (target.len() as u64, self.names.len() as i64);
            self.names.extend(target);
        }
        let e = &mut self.e[id as usize];
        (e.state, e.kind, e.mode, e.size, e.mtime, e.ino) = (state, m.kind, m.mode, size, mtime, m.ino);
    }

    /// То же, что вернёт `statat`, если файл на диске не трогали.
    pub fn meta(&self, id: u32) -> Meta {
        let e = &self.e[id as usize];
        let link = e.kind == LINK && e.state != DEAD;
        Meta {
            kind: e.kind,
            mode: e.mode & !(SWAPPED | TOUCHED),
            size: if link { 0 } else { e.size },
            mtime: if link { 0 } else { e.mtime },
            ino: if e.kind == FILE { e.ino } else { 0 },
        }
    }

    pub fn encode(&self, out: &mut Vec<u8>, id: u32) {
        let e = &self.e[id as usize];
        let m = self.meta(id);
        out.extend((self.root(id) as u16).to_le_bytes());
        out.extend([e.state, e.kind]);
        out.extend((e.mode & !TOUCHED).to_le_bytes());
        out.extend(m.size.to_le_bytes());
        out.extend(m.mtime.to_le_bytes());
        out.extend(e.ver[0].to_le_bytes());
        out.extend(e.ver[1].to_le_bytes());
        out.extend(e.seq.to_le_bytes());
        put_text(out, &self.path(id));
        put_text(out, self.target(id));
    }
}

const MAGIC: &[u8] = b"mini-sync journal 1\n";
const TOMBSTONE_NS: i64 = 30 * 86400 * 1_000_000_000;

/// Журнал без fsync: порядок с переименованиями файлов держит сама ФС, она у них общая.
pub struct Journal {
    path: PathBuf,
    file: File,
    buf: Vec<u8>,
    size: usize,
    /// Размер после последнего сжатия.
    base: usize,
    pub epoch: u64,
    /// Чей индекс и до какого номера уже применён.
    pub peer_epoch: u64,
    pub peer_seq: u64,
    /// Хеш папок и правил, при которых он применялся.
    pub rules: u64,
    /// Загрузка системы, при которой журнал пишется.
    boot: u64,
}

fn seal(buf: &mut Vec<u8>, kind: u8, body: impl FnOnce(&mut Vec<u8>)) {
    let at = buf.len();
    buf.extend([0; 8]);
    buf.push(kind);
    body(buf);
    let sum = xxh64(&buf[at + 8..], 0) as u32;
    let len = (buf.len() - at - 8) as u32;
    buf[at..at + 4].copy_from_slice(&len.to_le_bytes());
    buf[at + 4..at + 8].copy_from_slice(&sum.to_le_bytes());
}

impl Journal {
    /// Сколько ещё не записано.
    pub fn pending(&self) -> usize {
        self.buf.len()
    }

    pub fn rest(&mut self) {
        self.buf.shrink_to_fit();
    }

    pub fn open(path: PathBuf, folders: &[String], ix: &mut Index) -> Result<Journal> {
        let data = std::fs::read(&path).unwrap_or_default();
        let file = File::options().create(true).append(true).open(&path)?;
        let boot = xxh64(&std::fs::read("/proc/sys/kernel/random/boot_id").unwrap_or_default(), 0);
        let mut j = Journal { path, file, buf: vec![], size: 0, base: data.len(), epoch: 0, peer_epoch: 0, peer_seq: 0, rules: 0, boot };
        let mut written = 0;
        // Номера папок в журнале — от того запуска, который его писал.
        let mut names: Vec<Option<u32>> = vec![];
        let mut r = Reader(data.strip_prefix(MAGIC).unwrap_or(b""));
        let mut live = 0;
        while let Ok(len) = r.u32() {
            let (Ok(sum), Ok(body)) = (r.u32(), r.bytes(len as usize)) else { break };
            if sum != xxh64(body, 0) as u32 {
                break;
            }
            let mut b = Reader(&body[1..]);
            match body[0] {
                b'H' => (j.epoch, j.rules, written) = (b.u64()?, b.u64()?, b.u64().unwrap_or(0)),
                b'S' => (j.peer_epoch, j.peer_seq) = (b.u64()?, b.u64()?),
                b'F' => names.push(folders.iter().position(|f| f.as_bytes() == b.0).map(|i| i as u32)),
                _ => {
                    let rec = b.record()?;
                    ix.seq = ix.seq.max(rec.seq);
                    let Some(root) = names[rec.folder as usize] else { continue };
                    let id = ix.intern_path(root, &rec.path);
                    live += (ix.e[id as usize].state == ABSENT) as usize * body.len();
                    // Журнал прежних версий кончается раньше.
                    ix.set(id, rec.state, Meta { ino: b.u64().unwrap_or(0), ..rec.meta() }, &rec.target);
                    let e = &mut ix.e[id as usize];
                    (e.ver, e.seq) = (rec.ver, rec.seq);
                }
            }
        }
        // Обрыв питания мог забрать хвост журнала: номера пошли бы заново, а пир такие уже видел.
        if written != boot {
            j.epoch = crate::sys::now_ns() as u64;
            j.head();
        }
        // Номера папок и обрыв в хвосте чинит перезапись, дописывать поверх нельзя.
        j.size = data.len();
        if live * 2 < data.len() || names.len() != folders.len() || names.iter().zip(0..).any(|(n, i)| *n != Some(i)) || !r.0.is_empty() {
            j.compact(ix, folders, 0)?;
        }
        Ok(j)
    }

    pub fn entry(&mut self, ix: &Index, id: u32) {
        seal(&mut self.buf, b'E', |b| {
            ix.encode(b, id);
            b.extend(ix.e[id as usize].ino.to_le_bytes());
        });
    }

    fn head(&mut self) {
        let (epoch, rules, boot) = (self.epoch, self.rules, self.boot);
        seal(&mut self.buf, b'H', |b| {
            b.extend(epoch.to_le_bytes());
            b.extend(rules.to_le_bytes());
            b.extend(boot.to_le_bytes());
        });
    }

    fn mark(&mut self) {
        let (epoch, seq) = (self.peer_epoch, self.peer_seq);
        seal(&mut self.buf, b'S', |b| {
            b.extend(epoch.to_le_bytes());
            b.extend(seq.to_le_bytes());
        });
    }

    pub fn seen(&mut self, epoch: u64, seq: u64) {
        if (epoch, seq) != (self.peer_epoch, self.peer_seq) {
            (self.peer_epoch, self.peer_seq) = (epoch, seq);
            self.mark();
        }
    }

    /// При других папках или правилах индекс пира нужен заново: пропущенное раньше не хранится.
    pub fn set_rules(&mut self, rules: u64) {
        if self.rules != rules {
            self.rules = rules;
            self.head();
            self.seen(0, 0);
        }
    }

    pub fn flush(&mut self) -> Result<()> {
        self.file.write_all(&self.buf)?;
        self.size += self.buf.len();
        self.buf.clear();
        self.buf.shrink_to(1 << 17);
        Ok(())
    }

    /// `acked` — до какого номера наш индекс применил пир: старые удаления, о которых он знает, не нужны.
    pub fn compact(&mut self, ix: &Index, folders: &[String], acked: u64) -> Result<()> {
        let tmp = self.path.with_extension("new");
        self.buf.clear();
        self.buf.extend(MAGIC);
        self.head();
        self.mark();
        for f in folders {
            seal(&mut self.buf, b'F', |b| b.extend(f.as_bytes()));
        }
        self.file = File::options().create(true).append(true).open(&tmp)?;
        self.file.set_len(0)?;
        self.size = 0;
        let old = crate::sys::now_ns() - TOMBSTONE_NS;
        for (id, e) in ix.e.iter().enumerate().skip(folders.len()) {
            let forget = e.state == DEAD && e.mtime < old && e.seq <= acked;
            if e.ver != [0, 0] && !forget {
                self.entry(ix, id as u32);
            }
            if self.buf.len() > 1 << 20 {
                self.flush()?;
            }
        }
        self.flush()?;
        // Имена всего, что в журнале, должны попасть на диск раньше него: иначе после обрыва пропажа сошла бы за удаление.
        crate::sys::check(unsafe { libc::syncfs(self.file.as_raw_fd()) })?;
        self.base = self.size;
        std::fs::rename(&tmp, &self.path)
    }

    pub fn bloated(&self) -> bool {
        self.size > self.base * 2 + (16 << 20)
    }
}

impl Record {
    pub fn meta(&self) -> Meta {
        Meta { kind: self.kind, mode: self.mode, size: self.size, mtime: self.mtime, ino: 0 }
    }
}
