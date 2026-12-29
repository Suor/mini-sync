# Benchmarks

## On one machine

2026-12-29, p1, btrfs, both sides over localhost on P-cores, the machine is lightly loaded; 30,000 files, 730 MB. Ranges of
two runs, Syncthing 2.1.7 also has one of the day before. CPU is seconds of the sender plus the receiver.

| | Rust | Goose | C | Syncthing |
|---|---|---|---|---|
| First index | 0.08–0.09 s | 0.09 s | 0.09 s | 6.3–7.1 s |
| First sync, 5000 files missing | 2.7–2.8 s; CPU 1.1–1.4 | 2.3–2.7 s; CPU 0.9–1.0 | 2.4–2.7 s; CPU 0.9 | 57–166 s; CPU 63–98 |
| Full rescan | 0.05–0.06 s | 0.06 s | 0.05–0.06 s | 2.3–62 s |
| 1000 edits | 2.3–2.4 s; CPU 0.3–0.4 | 2.4–2.5 s; CPU 0.3 | 2.3–2.6 s; CPU 0.3–0.4 | 13–20 s; CPU 7–23 |
| Delay of a single edit | 0.02 s | 0.02–0.03 s | 0.01–0.03 s | 10 s |
| New 512 MB file | 1.4–1.5 s; CPU 0.2 | 1.4–1.5 s; CPU 0.2 | 1.4 s; CPU 0.2 | 11 s; CPU 2.4–3.3 |
| RSS of one side, peak | 8 MB | 8 MB | 9–23 MB | 160–225 MB |

10 s of Syncthing's last times is its default pause after a change. Its rescan took 2.3 s one day and about a minute the next,
we did not find out why.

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
by time (both edits stay where they were made until the extra one is deleted by hand).
