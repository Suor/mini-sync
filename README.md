# mini-sync

**Linux only**, kernel 5.6 or newer.

Folder sync between two laptops: the part of Syncthing we actually use, written three times — in Rust, in
[Goose](https://aardappel.github.io/goose/) and in C. All three do the same, share the config and the protocol, and any two
can be paired. The Rust one is released, the other two are kept for comparison.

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

1. Network compatibility with Syncthing: both sides have to switch at once.
2. Encryption: run it over a VPN, such as WireGuard or tailscale, or over a network you trust.
3. More than two devices (for now), a web page, file owners and xattrs.
4. `{a,b}` rules: a configuration with them is rejected.
5. A free space reserve: Syncthing stops at the last 1%, this one keeps receiving until `ENOSPC`.
6. Writing to directories without the `w` permission: the file waits in `status` as an error.
7. Replacing and deleting files with names longer than ~210 bytes: there is nowhere to put the old version, so the file
   stays as it was, with an error in `status`.

`.git` is synced file by file, as in Syncthing: working in one repository on both sides at the same time gives conflicts in
`.git/index`.

## Tests

`test/run` runs the scenarios on seven pairs of versions, `test/bench.py` compares with an isolated Syncthing.

## Measurements

Two laptops over Wi-Fi; seconds, medians. Syncthing waits 10 s after a change by default, here it is cut to 10 ms.

| | Rust | Goose | C | Syncthing | Mutagen |
|---|---|---|---|---|---|
| Edit of one file | 0.03 | 0.03 | 0.03 | 1.30 | 7.3 |
| 300 edits | 0.13 | 0.13 | 0.13 | 2.17 | 9.0 |
| New 50 MB file | 1.9 | 1.9 | 2.1 | 4.4 | 9.3 |
| First sync, 1500 files of 10,000 missing | 3.0 | 3.5 | 3.7 | 47.8 | 3.0 |
| CPU spent on it, both sides | 0.6–0.7 | 0.5 | 0.5–0.7 | 46.4 | 2.5–2.7 |
| RSS, the larger side | 7 MB | 7 MB | 7 MB | 155 MB | 92 MB |

Far away and lossy: 320 ms round trip, 10 Mbit/s, 2% of packets lost.

| | mini-sync | Syncthing | Mutagen |
|---|---|---|---|
| Edit of one file | 0.18 | 2.7 | 1.8 |
| Edit while 8 MB is in flight | 0.80 | 46 | 65 |
| 500 files, 4 MB | 4.4 | 35 | 54 |

The rest, with ranges and conditions, is in [BENCHMARKS.md](BENCHMARKS.md).
