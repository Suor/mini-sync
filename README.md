# mini-sync

**Linux only**, kernel 5.6 or newer.

Folder sync between two laptops: the part of Syncthing we actually use, written three times — in Rust, in
[Goose](https://aardappel.github.io/goose/) and in C. The Rust one is the main one, the other two are kept for comparison:
they speak the same protocol but are configured [the old way](#configuring-the-goose-and-c-versions).

## Installing

A static binary from the [latest release](https://github.com/Suor/mini-sync/releases/latest), `aarch64` for ARM:

```sh
curl -L https://github.com/Suor/mini-sync/releases/latest/download/mini-sync-x86_64-linux.tar.gz | tar xz -C ~/.local/bin mini-sync
```

## Building

```sh
cd rust && cargo build --release                  # rust/target/release/mini-sync
git clone https://github.com/aardappel/goose ~/.cache/goose-src   # tested at 55c1b44, build it by its README
cd goose && ~/.cache/goose-src/build/goose build main.goose       # goose/mini-sync
make -C c                                         # c/mini-sync
```

## Configuration

One file for both machines, `~/.config/mini-sync/config`:

```ini
[hosts]
p1 = 100.64.0.2
x1 = 100.64.0.1

[ignore]
__pycache__
node_modules
tmp

[~/.config/mini-sync]

[~/work]                # only portal and world, but not world/bin
!/*
/portal
/world
!/world/bin

[~/projects/love]       # everything but build, though with build/icons
!/build
/build/icons

[~]
!/*
/.zshrc
/.gitconfig
/.config/nvim
```

1. **`[hosts]`** — machine names, as in `hostname`, and their addresses. The port is 22100, put another one after a colon.
   Both sides listen and both call, so it is enough for one of them to accept connections.
2. **`[~/folder]`** — everything in it is synced to begin with. A line with `!` excludes, a line without it brings back, the
   last match wins. To sync only what is named, start with `!/*`. A name without `/` matches at any level, a path is
   counted from the folder's root; `*`, `?`, `[a-z]`, `**` and a trailing `/` work as in `.gitignore`, `*` matches dotfiles
   too.
3. **`[ignore]`** — what is not synced anywhere, written without `!`. A folder brings its own back with the same line: `tmp`.
4. An excluded directory is neither entered nor watched, unless a path leads into it, like `/build/icons`.
5. A nested folder belongs only to itself: `~` never enters `~/projects/love`, whatever the rules say.
6. `#` starts a comment at the beginning of a line and after a space, so `a#b` is written as is, while `\#1` and `c \#2` need
   a `\`. So does `\!name`.

The file is applied by itself, a second after it is saved. If it is synced too, as above, add a folder on one machine and it
shows up on the other along with its contents. While the file has an error, the previous configuration stays in force and
`status` says what is wrong. A folder that suddenly became empty or disappeared is stopped, so that an unmounted disk is not
taken for deleting everything.

Folders should be on the same filesystem as `~/.local/share/mini-sync/versions`, where old versions are kept.

On a distant or poor link the `tcp_bbr` kernel module helps a lot, having it on the sending side is enough. Everything works
without it, but over the usual `cubic`:

```sh
sudo modprobe tcp_bbr && echo tcp_bbr | sudo tee /etc/modules-load.d/bbr.conf
```

Commands: `run`, `status`, `list FOLDER`, `rescan`, and `check`, which shows what files will start and stop syncing:
`mini-sync -c draft check`.

## How it works

1. A file closed after writing and a file replaced by a rename are sent at once. The rest waits for a second of silence:
   files still open, repeated edits, deletions, new directories, renames and everything inside `*.git`, so that a ref does
   not outrun its objects. There is a full rescan once an hour.
2. The newer version wins; if both sides made edits, the one with the later mtime does, and the loser stays next to it as
   `*.sync-conflict-*`. An edit beats a deletion.
3. What the peer replaced or deleted is kept in `versions` for up to 30 days, the older the sparser.
4. Small contents (up to 256 KiB at a time) are sent along with the news of the edit, large ones on request. Then only the
   blocks (128 KiB) the receiver lacks go over the network.
5. A file is put in place with a single rename once it is written to disk; a local edit not noticed yet is not lost by that.
6. After a lost connection a partly received file continues from where it stopped, and those received in full are already in
   place.

## What is missing

1. Network compatibility with Syncthing: both sides have to switch at once.
2. Encryption: the connection is meant to run over tailscale.
3. More than two devices (for now), a web page, file owners and xattrs.
4. `{a,b}` rules: a configuration with them is rejected.
5. A free space reserve: Syncthing stops at the last 1%, this one keeps receiving until `ENOSPC`.
6. Writing to directories without the `w` permission: the file waits in `status` as an error.
7. Replacing and deleting files with names longer than ~210 bytes: there is nowhere to put the old version, so the file
   stays as it was, with an error in `status`.

`.git` is synced file by file, as in Syncthing: working in one repository on both sides at the same time gives conflicts in
`.git/index`.

## Configuring the Goose and C versions

`~/.config/mini-sync.conf` or `-c file`; relative paths start from `$HOME`:

```
name     x1                     # letters and digits, used in the names of conflict copies
peer     p1
listen   100.64.0.1:22100       # on the side that accepts connections; only lets `from` in
from     100.64.0.2
# connect 100.64.0.1:22100      # on the other side instead of listen and from
folders  projects/conf/syncthing/folders
state    .local/state/mini-sync
versions .local/share/mini-sync/versions
```

`folders` holds "name path" lines. The root of each folder needs a `.stignore` (may be empty) and a `.stfolder` or `.git`
marker; without them the folder is stopped, so as not to send away what is excluded and not to take an unmounted disk for
deleting everything. `versions` and `state` should be on the same filesystem as the folders. The rules are those of
Syncthing: the first match wins.

## Tests

`test/run` runs the scenarios on seven pairs of versions, `test/bench.py` compares with an isolated Syncthing.

## Measurements

2026-12-28, p1, btrfs, both sides over localhost on P-cores; 30,000 files, 727 MB. Syncthing 2.1.7, a single run. CPU is
seconds of the sender plus the receiver.

| | Rust | Goose | Syncthing |
|---|---|---|---|
| First index | 0.08 s | 0.08 s | 6.5 s |
| First sync, 5000 files missing | 2.4 s; CPU 0.8 | 2.7 s; CPU 0.9 | 166 s; CPU 63 |
| Full rescan | 0.05 s | 0.05–0.08 s | 2.3 s |
| RSS of one side, peak | 9 MB | 9 MB | 160–186 MB |

The C version is within the noise of the Rust one, its RSS is 11–15 MB; the two were compared on a busy machine.

## On a distant and poor link

The night of 2026-12-29, p1: both sides behind simulated delay, loss and a narrow channel, folders in memory, with `tcp_bbr`.
Runs of different programs were interleaved. Seconds, medians and the range of 80% of the runs; our three versions are taken
together, the difference between them is within the spread. Syncthing's pause is 1 s.

Far away, no loss: 300 ± 20 ms round trip, 50 Mbit/s.

| | mini-sync | mini-sync without bbr | Syncthing | Mutagen |
|---|---|---|---|---|
| Edit of one file | 0.16 (0.16–0.17) | 0.16 (0.15–0.17) | 2.7 (2.7) | 3.0 (2.1–5.9) |
| Edit while 8 MB is in flight | 0.25 (0.21–0.26) | 0.31 (0.27–0.37) | 2.1 (1.9–8.0) | 8.1 (8.1–8.2) |
| Git commit | 1.2 (1.2) | 1.2 (1.2) | 2.9 (2.2–3.6) | 1.8 (1.8–1.9) |
| 500 files, 4 MB | 1.3 (1.2–1.4) | 1.5 (1.3–2.8) | 5.8 (5.7–10.6) | 8.7 (5.5–10.3) |
| 3000 files, 14 MB | 2.8 (2.7–3.4) | 4.2 (3.5–5.3) | 14.3 (9.0–16.0) | 12.9 (9.0–16.3) |
| New 8 MB file | 2.2 (2.2–2.7) | 2.7 (2.3–4.1) | 6.2 (6.0–12.0) | 9.5 (6.3–11.5) |
| Same, connection reset twice | 9.8 (9.7–11.6) | 11.2 (9.5–15.6) | 23 (16.8–54) | 53 (39–56) |
| Same, network gone for 20 s (not counted) | 3.7 (3.4–5.7) | 5.7 (3.3–10.7) | 29 (16.6–34) | 26 (20–30) |

Far away and lossy: 320 ± 40 ms, 10 Mbit/s, 2% of packets lost. Apart from commits, Syncthing and Mutagen have only 3–7 runs
here: none was waited for longer than 150 s.

| | mini-sync | mini-sync without bbr | Syncthing | Mutagen |
|---|---|---|---|---|
| Edit of one file | 0.18 (0.17–0.19) | 0.18 (0.17–0.19) | 2.7 (2.7–2.8) | 1.8 (1.2–2.1) |
| Edit while 8 MB is in flight | 0.80 (0.54–1.0) | 2.3 (1.1–4.6) | 46 (35–61) | 65 (63–> 150) |
| Git commit | 1.2 (1.2) | 1.2 (1.2) | 3.1 (2.6–3.9) | 2.0 (2.0–7.3) |
| 500 files, 4 MB | 4.4 (4.0–5.8) | 50 (43–53) | 35 (28–58) | 54 (45–76) |
| 3000 files, 14 MB | 13.1 (12.7–14.8) | — | 108 (105–125) | > 150 (111–> 150) |
| New 8 MB file | 8.4 (7.9–9.8) | 93 (84–113) | 69 (46–82) | 148 (75–> 150) |
| Same, connection reset twice | 17.5 (16.3–20) | 84 (53–101) | 72 (59–86) | 132 (126–> 150) |
| Same, network gone for 20 s (not counted) | 11.1 (9.1–13.7) | 98 (68–130) | 100 (81–> 150) | > 150 (> 150) |

Without `tcp_bbr` edits and commits are just as fast, but with loss large transfers are many times slower.

On a good network, 1 ms and 1 Gbit/s, CPU is seconds of both sides.

| | mini-sync | Syncthing | Mutagen |
|---|---|---|---|
| 500 files, 4 MB | 0.057; CPU 0.011 (0.011–0.013) | 2.4; CPU 0.40 (0.38–0.52) | 6.4; CPU 0.075 (0.052–0.082) |
| 3000 files, 14 MB | 0.19; CPU 0.057 (0.054–0.070) | 3.6; CPU 4.1 (2.5–4.2) | 6.0; CPU 0.27 (0.26–0.29) |
| 256 MB file | 3.1; CPU 0.25 (0.20–0.28) | 5.7; CPU 1.2 (1.1–2.0) | 8.9; CPU 1.7 (1.6–1.7) |

## Over a network, next to Syncthing and Mutagen

2026-12-28, p1 ↔ x1 over Wi-Fi through tailscale; 10,000 files, 276 MB.

Edits: medians and ranges in seconds, p1 → x1. 20 edits, 6 large files for our versions; 6 edits, 3 of everything else for
Syncthing and Mutagen, in a separate run. The pause is how long Syncthing waits after the last change before sending, 10 s by
default. Bare TCP takes 2.2 s (2.2–3.0) to send 50 MB.

| | Rust | Goose | C | Syncthing, 10 ms pause | Syncthing, 1 s pause | Mutagen |
|---|---|---|---|---|---|---|
| Edit of one file | 0.03 (0.02–0.04) | 0.03 (0.02–0.04) | 0.03 (0.02–0.10) | 1.30 | 2.30 | 7.3 (0.5–9.7) |
| 300 edits | 0.13 (0.12–0.34) | 0.13 (0.11–0.15) | 0.13 (0.12–0.28) | 2.17 | 3.36 | 9.0 (7.3–10.4) |
| New 50 MB file | 1.9 (1.8–2.7) | 1.9 (1.8–2.3) | 2.1 (1.9–2.6) | 4.4 (4.2–4.8) | 5.2 (4.8–5.5) | 9.3 (7.0–15.5) |

Mutagen sends another edit of a file it already watches in 0.21 s.

First sync and resources. CPU is seconds of p1 + x1, for Mutagen together with its ssh.

| | Rust | Goose | C | Syncthing | Mutagen | Mutagen, fanotify on x1 |
|---|---|---|---|---|---|---|
| First sync, 1500 files missing | 3.0 s (2.5–4.7) | 3.5 s (3.3–5.0) | 3.7 s (2.8–4.7) | 47.8 s | 2.9–3.1 s | 2.6 s |
| CPU spent on it | 0.6–0.7 | 0.5 | 0.5–0.7 | 46.4 | 2.5–2.7 | 2.2 |
| CPU over 30 s idle, p1 / x1 | 0.00 / 0.00 | 0.00 / 0.00 | 0.00 / 0.00 | 0.04 / 0.08 | 0.18 / 0.41–0.48 | 0.21 / 0.04 |
| RSS, p1 / x1 | 7 / 7 MB | 7 / 5 MB | 6 / 7 MB | 155 / 130 MB | 92 / 74 MB | 94 / 67 MB |
| mtime kept | 500 of 500 | 500 of 500 | 500 of 500 | 500 of 500 | 0 of 500 | 0 of 500 |

First sync for our versions is the median and range of 12 runs. The spread comes mostly from Wi-Fi: bare TCP takes 1.9 to
3.1 s to send the same 38 MB. `syncfs` on x1 takes ~0.02 s per batch, exchanging indexes and the first requests ~0.5 s.
Mutagen compresses the stream, we do not; zlib takes 20% off these 38 MB.

Mutagen 0.18.1, permissions 0644/0755, everything else by default. On Linux it watches no more than 50 recently changed paths
through inotify, and finds the rest by a scan every 10 s. Its first column is the official build, one run as an ordinary user
and one as root: there is no difference, since fanotify is not built in.

The second column is our own build with `mutagenfanotify`, run as root. Mutagen's fanotify is meant for a sidecar container,
outside of one it took `MUTAGEN_SIDECAR=1` and a fix to the mount point lookup. On p1 it does not start even so: `/home` is a
btrfs subvolume there, and the kernel refuses to mark a whole filesystem on a subvolume (`EXDEV`), so p1 stays with scanning.

What we need and Mutagen lacks: mtimes, old versions of files, writing to disk with fsync, choosing the winner of a conflict
by time (both edits stay where they were made until the extra one is deleted by hand). It does not read `.stignore`.
