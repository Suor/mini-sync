# mini-sync

**Linux only**, kernel 5.6 or newer.

Folder sync between two laptops, written nine times — in Rust, [Goose](https://aardappel.github.io/goose/), C, C++26,
[Zig](https://ziglang.org/), [Blood](https://blood-lang.org/), [V](https://vlang.io/), in C without any libraries, not even libc,
and in x86-64 assembly. All nine do the same, share the config and the protocol, and any two can be paired. The Rust one is
released, the others are kept for comparison.

An edited file arrives 10 or more times faster than with Syncthing or Mutagen, on a good network hundreds of times. It takes
18 to 30 times less memory. With many files it takes 20 to 70 times less CPU than Syncthing and 3 to 5 times less than
Mutagen, see [Measurements](#measurements).

## Installing

A static binary from the [latest release](https://github.com/Suor/mini-sync/releases/latest), `aarch64` for ARM:

```sh
curl -L https://github.com/Suor/mini-sync/releases/latest/download/mini-sync-x86_64-linux.tar.gz | tar xz -C ~/.local/bin mini-sync
```

## Building

```sh
cd rust && cargo build --release                  # rust/target/release/mini-sync
cd goose && goose build main.goose                # goose/mini-sync, Goose v2026.6 or newer
make -C c                                         # c/mini-sync
make -C cpp                                       # cpp/mini-sync, C++26, GCC 16
make -C zig                                       # zig/mini-sync, Zig 0.17
make -C c0                                        # c0/mini-sync, C without libraries
make -C asm                                       # asm/mini-sync, NASM, x86-64 only
cd blood && blood build -o mini-sync              # blood/mini-sync, Blood 0.0.26 with Clang 21
cd v && v -prod -cc gcc -gc none -o mini-sync .   # v/mini-sync, V 0.5.3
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

[~]                     # selected dot-files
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

1. Encryption: run it over a VPN, such as WireGuard or tailscale, or over a network you trust.
2. More than two devices (for now), a web page, file owners and xattrs.
3. `{a,b}` rules: a configuration with them is rejected.
4. A free space reserve: it keeps receiving until `ENOSPC`.
5. Writing to directories without the `w` permission: the file waits in `status` as an error.
6. Replacing and deleting files with names longer than ~210 bytes: there is nowhere to put the old version, so the file
   stays as it was, with an error in `status`.

`.git` is synced file by file: working in one repository on both sides at the same time gives conflicts in
`.git/index`.

## Tests

`test/run` runs the scenarios on twenty-five pairs of versions, `KINDS="rust c"` leaves only some of them. `test/bench.py`
measures speed, CPU and memory.

## Measurements

Simulated networks, seconds, medians; CPU is seconds of both sides. Syncthing waits 10 s after a change by default, here it is
cut to 1 s.

| | Edit, near good | Edit, far good | Edit, far poor | 8&nbsp;MB, near good | 8&nbsp;MB, near poor | 8&nbsp;MB, far good | 8&nbsp;MB, far poor | Git commit | CPU, 3000 files | RSS, MB, 10k files |
|---|---|---|---|---|---|---|---|---|---|---|
| Rust | 0.006 | 0.16 | 0.18 | 0.26 | 3.82 | 2.16 | 8.44 | 1.03 | 0.10 | 4.9 |
| Goose | 0.006 | 0.16 | 0.18 | 0.27 | 3.95 | 2.16 | 8.45 | 1.03 | 0.10 | 5.6 |
| C | 0.006 | 0.16 | 0.18 | 0.26 | 3.71 | 2.16 | 8.69 | 1.03 | 0.10 | 4.7 |
| C++26 | 0.006 | 0.16 | 0.18 | 0.27 | 3.74 | 2.16 | 8.56 | 1.03 | 0.09 | 6.9 |
| Zig | 0.006 | 0.16 | 0.18 | 0.26 | 3.87 | 2.16 | 8.06 | 1.03 | 0.09 | 2.7 |
| Blood | 0.006 | 0.16 | 0.18 | 0.26 | 3.73 | 2.16 | 8.19 | 1.03 | 0.10 | 5.6 |
| V | 0.006 | 0.16 | 0.18 | 0.26 | 3.83 | 2.16 | 8.07 | 1.03 | 0.10 | 6.5 |
| C, no libraries | 0.006 | 0.16 | 0.18 | 0.26 | 3.74 | 2.16 | 8.31 | 1.03 | 0.10 | 2.6 |
| Assembly | 0.006 | 0.16 | 0.18 | 0.26 | 3.81 | 2.16 | 8.43 | 1.03 | 0.08 | 2.6 |
| Syncthing | 2.27 | 2.72 | 2.76 | 2.52 | 7.26 | 6.18 | 58.5 | 2.31 | 4.59 | 155 |
| Mutagen | 5.95 | 6.01 | 2.50 | 6.22 | 12.2 | 10.8 | 102 | 5.24 | 0.38 | 92 |

Good is 300 Mbit/s near and 50 far with no loss, poor is 20 and 10 Mbit/s with 1% and 2% of packets lost; far is 300 ms away.
All versions are equally fast, see [Nine versions](BENCHMARKS.md#nine-versions) for what differs.

Changes inside `.git` wait for a second of silence on purpose, so that a ref does not arrive before its objects. The commit
above is to a repo not touched lately, right after another one Mutagen takes 0.08 s.

Confidence intervals, conditions and measurements on real Wi-Fi are in [BENCHMARKS.md](BENCHMARKS.md).
