#pragma once
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef int64_t i64;

#include "arch.h"
#include "kernel.h"

#define SECOND 1000000000LL
#define NIL 0xffffffffu
#define PATH 4096
#define min(a, b) ({ __auto_type a_ = (a); __auto_type b_ = (b); a_ < b_ ? a_ : b_; })
#define max(a, b) ({ __auto_type a_ = (a); __auto_type b_ = (b); a_ > b_ ? a_ : b_; })
// Ошибка вызова становится отрицательным errno.
#define R(x) ({ i64 r_ = (x); r_ < 0 ? -(i64)errno : r_; })

// Свои причины идут за пределами errno.
enum { E_CHANGED = -1001, E_STOPPED = -1002, E_PEER = -1003, E_WAIT = -1004, E_NAME = -1005, E_TORN = -1006, E_CLOSED = -1007, E_WRONG = -1008, E_CONFIG = -1009, E_WOKE = -1010 };

// ---- sys.c ----

enum { K_FILE = 1, K_DIR, K_LINK, K_OTHER };
// Бит в mode: содержимое сменилось при тех же размере и mtime, верить им нельзя.
#define SWAPPED 0x8000
// Писали после последней сверки. Не для пира и не для журнала.
#define TOUCHED 0x4000
typedef struct {
    u64 size;
    i64 mtime;
    u16 mode;
    u8 kind;
    u64 ino; // только у файла, 0 — неизвестен
} Meta;

// Растущий массив: адреса зарезервированы сразу, поэтому указатели внутрь не портятся, а память занимает только записанное.
typedef struct { u8 *p; size_t len; } Buf;

#include "lib.h"

// Общий: его содержимое нужно, только пока не вызвано ничего своего.
#define BLOCK (128 << 10)
extern u8 scratch[BLOCK];

void *reserve(size_t size);
void unreserve(void *p, size_t size);
void release(void *p, size_t used);
bool fsync_all(const int *fds, i64 *res, u32 n);
void give_back(void *p);
void clear(Buf *b);
void free_buf(Buf *b);
// Память настройки: растёт подряд, освобождается только возвратом к прежней длине.
extern Buf arena;
void *alloc(size_t size);
void *grow(void *p, size_t n, size_t size);
char *copy_text(const char *s, size_t n);
void put(Buf *b, const void *p, size_t n);
// Место под n байт в конце; занято оно, только когда прибавят len.
u8 *room(Buf *b, size_t n);
void print(Buf *b, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
bool read_file(const char *path, Buf *out);
void say(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
_Noreturn void die(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

u64 xxh64(const void *p, size_t n, u64 seed);
i64 now_ns(void);
i64 mono_ms(void);
const char *reason(i64 e);

bool same_meta(Meta a, Meta b);
int open_under(const char *root, const char *rel);
int stat_at(int dir, const char *name, Meta *m);
int stat_fd(int fd, Meta *m);
int set_mtime(int dir, const char *name, i64 t);
i64 pread_all(int fd, void *p, size_t n, i64 off);
int pwrite_all(int fd, const void *p, size_t n, i64 off);
int write_all(int fd, const void *p, size_t n);
int copy_data(int src, int dst, i64 n);
void make_parents(const char *path);

typedef struct { const u8 *p, *end; bool bad; } Cur;
static inline size_t left(Cur *c) { return c->end - c->p; }
static inline const u8 *get(Cur *c, size_t n) {
    if (n > left(c)) c->bad = true, c->p = c->end, n = 0;
    c->p += n;
    return c->p - n;
}
#define GET(name, T) static inline T name(Cur *c) { T v = 0; const u8 *p = get(c, sizeof v); if (!c->bad) memcpy(&v, p, sizeof v); return v; }
GET(get8, u8) GET(get16, u16) GET(get32, u32) GET(get64, u64)
#define PUT(name, T) static inline void name(Buf *b, T v) { put(b, &v, sizeof v); }
PUT(put8, u8) PUT(put16, u16) PUT(put32, u32) PUT(put64, u64)
static inline void put_text(Buf *b, const char *s, size_t n) { put16(b, n); put(b, s, n); }

// ---- start.c ----

extern char **env;
const char *getenv(const char *name);
struct timespec clock_now(int which);
void restart(char **argv);
int run_program(int argc, char **argv);

// ---- time.c ----

void put_stamp(char out[16], i64 t);
i64 parse_stamp(const char *s);

// ---- rules.c ----

typedef struct { bool open, dir; u8 at; u32 depth, len; char *text; } Pat;
// apart — пути, закрытые безусловно: другие папки и своё состояние.
typedef struct { Pat *pats; const char **apart; u32 n, napart; } Rules;
// Меньшее — каталог закрыт, но в глубину ведёт правило не раньше этого по счёту.
typedef u32 Gate;
#define OPEN NIL
#define SHUT (NIL - 1)
bool parse_pat(const char *p, size_t len, Pat *out);
u64 sum_rules(const Rules *r, u64 sum);
Gate step(const Rules *r, Gate up, const char *path, size_t len, bool dir);
Gate gate(const Rules *r, const char *path, size_t len, bool dir);

// ---- config.c ----

// name — путь от домашнего каталога, у самого домашнего пуст: по нему папку узнают обе стороны.
typedef struct { char *name, *root; Rules rules; bool stopped; char err[512]; } Folder;
typedef struct { char *name, *peer; struct sockaddr_in addr, peer_addr; Folder *folders; u32 nfolders; u64 hash; } Config;
extern const char *home;
extern char state_dir[PATH], versions_dir[PATH];
void init_dirs(void);
const char *show(const char *name);
const char *below(const char *dir, const char *path);
bool draft_config(const char *file, const char *me, Config *c, Buf *err);
bool current_config(const char *me, Config *c, Buf *err);
bool load_config(const char *file, const char *me, Config *c, Buf *err);

// ---- check.c ----

void check(const Config *old, const Config *new);

// ---- index.c ----

enum {
    ABSENT, // имя встретилось, но в индексе его нет
    LIVE,
    DEAD,   // удалён; хранит версию удаления
    HIDDEN, // закрыт правилами на этой машине: не отправляется и не принимается
};
typedef struct {
    // У симлинка size и mtime — длина и место цели в names; у удалённого mtime — время удаления.
    u64 size;
    i64 mtime;
    u64 ino;
    u64 seq; // 0 — пир уже знает эту версию
    u32 ver[2];
    u32 parent, next, child, name;
    int wd;
    u32 need; // номер в needs плюс один
    u16 mode;
    u8 name_len, kind, state;
    bool seen, dirty;
    bool hot; // уже отправлен без паузы, следующая правка ждёт тишины
} Entry;
// Запись в том виде, в каком она идёт по сети и в журнал.
typedef struct { u16 folder; u8 state; Meta m; u32 ver[2]; u64 seq; const char *path, *target; u16 path_len, target_len; } Rec;

extern Entry *ents;
extern u32 nents;
extern u64 last_seq, epoch, peer_epoch, peer_seq;
void add_root(void);
static inline bool is_root(u32 id) { return ents[id].parent == id; }
const char *name_of(u32 id);
// Есть ли такое хоть в одном имени: куда быстрее, чем спрашивать каждое.
bool names_have(const char *part);
bool same_target(u32 id, const char *target, size_t len);
u32 find_child(u32 parent, const char *name, size_t len);
u32 intern(u32 parent, const char *name, size_t len);
u32 intern_path(u32 root, const char *path, size_t len);
u32 root_of(u32 id);
size_t path_of(u32 id, char *out);
void set_entry(u32 id, u8 state, Meta m, const char *target, size_t len);
Meta meta_of(u32 id);
void encode(Buf *out, u32 id);
Rec get_rec(Cur *c);
void open_journal(const char *path);
void log_entry(u32 id);
void set_seen(u64 of, u64 seq);
void set_rules_hash(u64 h);
extern Buf jbuf;
void save(void);
void compact(u64 acked);
bool bloated(void);

// ---- scan.c ----

extern Config cfg;
extern Folder *folders;
extern u32 nfolders;
extern int me, ino, watch_err;
extern u32 *wds, nwds, ndirty, nquick;
extern i64 first_event, last_event;
extern bool rescan, greeted;
extern u32 *changed; // что объявить пиру, по порядку
extern size_t changed_head, nchanged;
void init_scan(void);
bool is_temp(const char *name, size_t len);
void bump(u32 id);
void announce(u32 id);
void mark_dirty(u32 id);
bool in_git(u32 id);
void read_events(void);
void flush_quick(void);
void flush_dirty(void);
void scan_all(void);
void rest_scan(void);
int parent_dir(u32 id, bool create);
void drop_dir(void);

// ---- pull.c ----

// Файлов в одной пачке записи; каждый держит дескриптор, а их обычно не больше 1024.
#define BATCH 512
enum {
    IDLE, ASKED, READY, FAILED, DONE,
    BROKEN, // запись сорвалась, но ответ ещё идёт: повторный запрос смешался бы с его хвостом
};
typedef struct {
    u32 id;
    bool dead, git;
    u8 st;
    Meta m;
    u32 ver[2];
    u32 target, target_len; // место и длина в targets
    u32 src; // откуда взять совпавшие блоки: старая копия или файл, который пир переименовал
    Meta src_m; // с которой сняты хеши: только такая копия совпадёт с ответом
    bool resume; // блоки берутся из partial
    i64 err;
} Need;
extern Need *needs;
extern u32 nneeds;
void init_pull(void);
bool fits(const char *p, size_t len);
void receive(const Rec *r, u32 root);
void retry_failed(void);
void reset_needs(bool keep);
void drop_partial(void);
void pull(void);
void rest_pull(void);
i64 open_same(u32 id);
void on_data(u32 n, i64 off, const u8 *p, size_t len);
void on_end(u32 n, bool ok);
bool is_asked(u32 n);
i64 next_commit(void);
void on_content(u32 id, u32 v0, u32 v1, const u8 *p, size_t len);

// ---- net.c ----

enum { HELLO = 1, ENTRIES, SYNCED, REQUEST, DATA, END, CONTENT };
typedef struct {
    int fd;
    bool connected, incoming, full, has_synced;
    // Сколько первых в changed легло туда при соединении и последний seq на тот момент.
    u64 first, since;
    u64 epoch, acked, synced;
    u64 sent_seq; // номер последнего SYNCED плюс один
} Peer;
extern Peer peer;
extern Buf outb;
void init_net(void);
size_t frame(u8 kind);
void end_frame(size_t at);
size_t queued(void);
bool more_to_send(void);
bool all_sent(void);
void tune(int fd);
void greet(void);
// keep: принятое ещё годится.
void disconnect(i64 e, bool keep);
i64 receive_all(void);
void feed(void);
i64 send_all(void);
void rest_net(void);
