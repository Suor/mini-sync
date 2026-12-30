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
| RSS of one side, peak | 8 MB | 8 MB | 8–9 MB | 160–225 MB |

10 s of Syncthing's last times is its default pause after a change. Its rescan took 2.3 s one day and about a minute the next,
we did not find out why.

## Nine versions

2026-12-30, p1. Transfers are on the simulated networks below, near and good unless said otherwise. Seconds, medians of 12–57
interleaved runs of each version there and of 28–110 on the other three. Versions differ by a few percent, almost everywhere it
is noise. C0 is C without any libraries, with its own `_start` and raw system calls. ASM is NASM for x86-64, ported from C0 and
then optimized. C++ is C++26 with modules and reflection, built with GCC 16, its RSS includes 2 MB or so of its libraries. Zig
goes without libc and is built with `ReleaseSafe`, bounds and overflows are checked.

| | Rust | Goose | C | Blood | V | C0 | ASM | C++ | Zig |
|---|---|---|---|---|---|---|---|---|---|
| Edit of one file | 0.006 | 0.006 | 0.006 | 0.006 | 0.006 | 0.006 | 0.006 | 0.006 | 0.006 |
| Edit while 8 MB is in flight | 0.031 | 0.028 | 0.028 | 0.028 | 0.028 | 0.028 | 0.028 | 0.029 | 0.031 |
| 500 files, 4 MB | 0.13 | 0.12 | 0.12 | 0.12 | 0.12 | 0.13 | 0.12 | 0.12 | 0.13 |
| 3000 files, 14 MB | 0.40 | 0.39 | 0.38 | 0.39 | 0.40 | 0.40 | 0.40 | 0.39 | 0.40 |
| New 8 MB file | 0.26 | 0.27 | 0.26 | 0.26 | 0.26 | 0.26 | 0.26 | 0.27 | 0.26 |
| Git commit | 1.03 | 1.03 | 1.03 | 1.03 | 1.03 | 1.03 | 1.03 | 1.03 | 1.03 |
| Near, poor: edit of one file | 0.019 | 0.018 | 0.019 | 0.019 | 0.018 | 0.019 | 0.019 | 0.018 | 0.018 |
| Near, poor: new 8 MB file | 3.82 | 3.95 | 3.71 | 3.73 | 3.83 | 3.74 | 3.81 | 3.74 | 3.87 |
| Far, good: edit of one file | 0.16 | 0.16 | 0.16 | 0.16 | 0.16 | 0.16 | 0.16 | 0.16 | 0.16 |
| Far, good: new 8 MB file | 2.16 | 2.16 | 2.16 | 2.16 | 2.16 | 2.16 | 2.16 | 2.16 | 2.16 |
| Far, poor: edit of one file | 0.18 | 0.18 | 0.18 | 0.18 | 0.18 | 0.18 | 0.18 | 0.18 | 0.18 |
| Far, poor: new 8 MB file | 8.44 | 8.45 | 8.69 | 8.19 | 8.07 | 8.31 | 8.43 | 8.56 | 8.06 |
| CPU, 3000 files, 14 MB | 0.101 | 0.098 | 0.095 | 0.099 | 0.096 | 0.096 | 0.079 | 0.094 | 0.093 |
| CPU, 2000 small files, relative | 1.01 | 1.03 | 1.03 | 1.05 | 1.06 | 1.00 | 0.90 | 1.05 | 1.09 |
| RSS, empty folder | 3.0 MB | 3.4 MB | 2.2 MB | 3.0 MB | 2.8 MB | 0.3 MB | 0.2 MB | 4.4 MB | 0.4 MB |
| RSS, 10,000 files | 4.9 MB | 5.6 MB | 4.7 MB | 5.6 MB | 6.5 MB | 2.6 MB | 2.6 MB | 6.9 MB | 2.7 MB |
| RSS, 30,000 files | 6.2 MB | 6.6 MB | 5.6 MB | 6.3 MB | 6.3 MB | 3.6 MB | 3.2 MB | 7.6 MB | 3.4 MB |
| RSS right after sending 30,000 files | 7.1 MB | 7.3 MB | 6.5 MB | 7.1 MB | 7.8 MB | 4.2 MB | 4.3 MB | 8.4 MB | 4.1 MB |
| RSS a minute later | 6.1 MB | 6.4 MB | 5.8 MB | 6.0 MB | 6.1 MB | 3.5 MB | 3.3 MB | 7.7 MB | 3.5 MB |
| Binary | 682 KB | 272 KB | 105 KB | 404 KB | 233 KB | 139 KB | 126 KB | 383 KB | 245 KB |

RSS with 10,000 files, 263 MB, is right after they were received, of the larger side. CPU is of both sides together, folders in
memory. The relative one is of 13 interleaved runs on a busy machine: each run is compared to its own average, then medians are.
Almost all of it is spent in the kernel, so the language hardly shows. C0 was 8–24% ahead until its tricks were ported to the
rest: fewer system calls for each file, no extra copies, buffers returned when idle. Rust gained the most, it also used to open
the directory anew for each received file.

A batch of 30 new files, 3 KB each, on a real disk with btrfs takes 60–87 ms in all versions, medians of 32 interleaved batches,
and took 260 ms before. All files of a batch are synced to the disk at once through `io_uring`, not one after another. ASM did
it first. It also asks for up to 2048 files at a time and creates them without a temporary name, this is not ported: 3000 files
cost its receiver 467 ms of CPU against 770 ms in Rust and 885 ms in C0, medians of 7 runs.

Code without comments and blank lines. Statements are counted approximately, model tokens are an estimate for the whole source.

| | Rust | Goose | C | Blood | V | C0 | ASM | C++ | Zig |
|---|---|---|---|---|---|---|---|---|---|
| Lines | 2969 | 3014 | 2857 | 3024 | 4486 | 3495 | 9685 | 2812 | 3200 |
| Words | 12,143 | 15,835 | 14,764 | 16,446 | 16,650 | 19,770 | 29,652 | 12,779 | 16,389 |
| Characters | 85,603 | 86,221 | 87,965 | 96,291 | 95,686 | 115,465 | 165,213 | 88,550 | 109,780 |
| Functions | 175 | 230 | 226 | 271 | 323 | 333 | — | 307 | 292 |
| Statements | 1941 | 2559 | 2327 | 2527 | 2877 | 2826 | — | 2089 | 1950 |
| Model tokens, with comments | 53,000 | 51,000 | 54,000 | 61,000 | 60,000 | 73,000 | 121,000 | 52,000 | 64,000 |

Goose, Blood and V include a layer of system calls in C, 300 lines or so. `v fmt` puts every short `if` on three lines.

Writing each with Claude Opus 5.6, until the tests passed for the first time:

| | Rust | Goose | C | Blood | V | ASM | C++ | Zig |
|---|---|---|---|---|---|---|---|---|
| Minutes | 10 | 10 | 6 | 11 | 10 | 26 | 13 | 21 |
| Tokens written | 72,000 | 62,000 | 52,000 | 85,000 | 74,000 | 189,000 | 82,000 | 121,000 |

Rust was the first, the design took another 10 minutes and 31,000 tokens. The rest are ports, with learning the language
included for Goose, Blood, V and Zig. C0 grew out of C step by step, in 50 minutes and 101,000 tokens along with its own
optimizations and measurements. ASM is a port of C0. Optimizing it took another 110 minutes, mostly of tests and
measurements, and 148,000 tokens, and added 468 lines.

## Four simulated networks

2026-12-29, p1: both sides behind simulated delay, loss and a narrow channel, folders in memory, with `tcp_bbr`. Runs of our
versions were interleaved, Syncthing and Mutagen were run separately. Seconds, medians and their 95% confidence intervals.
Syncthing's pause is 1 s.

Near, good: 3 ± 2 ms round trip, 300 Mbit/s, no loss. 21–99 runs of ours, 10–32 of the other two, commits aside.

| | Rust | Goose | C | Syncthing | Mutagen |
|---|---|---|---|---|---|
| Edit of one file | 0.006 (0.006) | 0.006 (0.006) | 0.006 (0.006) | 2.27 (2.27) | 5.95 (5.81–6.23) |
| Edit while 8 MB is in flight | 0.028 (0.028–0.031) | 0.028 (0.028–0.031) | 0.028 (0.028–0.031) | 2.27 (2.27) | 9.96 (9.96–9.97) |
| 500 files, 4 MB | 0.12 (0.12–0.13) | 0.12 (0.12–0.13) | 0.13 (0.12–0.13) | 2.58 (2.53–2.62) | 6.26 (6.12–6.51) |
| 3000 files, 14 MB | 0.40 (0.39–0.40) | 0.40 (0.39–0.40) | 0.40 (0.39–0.40) | 3.38 (3.33–3.53) | 6.58 (6.23–6.79) |
| New 8 MB file | 0.27 (0.27) | 0.27 (0.27) | 0.27 (0.27) | 2.52 (2.52) | 6.22 (6.00–6.58) |
| Git commit | 1.01 (1.01) | 1.01 (1.01–1.02) | 1.01 (1.01–1.03) | 2.31 (2.28–2.32) | 5.24 (3.90–6.61) |

Near, poor: 15 ± 15 ms, 20 Mbit/s, 1% of packets lost. 27–213 runs of ours, 12–30 of the other two.

| | Rust | Goose | C | Syncthing | Mutagen |
|---|---|---|---|---|---|
| Edit of one file | 0.018 (0.016–0.019) | 0.019 (0.018–0.019) | 0.019 (0.018–0.019) | 2.29 (2.29–2.30) | 5.84 (2.92–6.33) |
| Edit while 8 MB is in flight | 0.20 (0.20–0.24) | 0.21 (0.20–0.23) | 0.23 (0.21–0.26) | 4.49 (4.00–5.36) | 9.20 (8.96–9.33) |
| 500 files, 4 MB | 1.90 (1.84–1.94) | 1.84 (1.79–1.87) | 1.90 (1.84–1.94) | 5.19 (4.93–5.67) | 9.91 (9.40–10.8) |
| 3000 files, 14 MB | 6.19 (6.12–6.35) | 6.15 (6.07–6.24) | 6.18 (6.11–6.30) | 11.5 (11.1–13.6) | 19.0 (18.0–20.4) |
| New 8 MB file | 3.74 (3.68–3.83) | 3.71 (3.67–3.82) | 3.79 (3.70–3.87) | 7.26 (6.89–7.62) | 12.2 (10.7–13.1) |

Far, good: 300 ± 20 ms, 50 Mbit/s, no loss. 32–314 runs of ours, 11–29 of the other two.

| | Rust | Goose | C | Syncthing | Mutagen |
|---|---|---|---|---|---|
| Edit of one file | 0.16 (0.16) | 0.16 (0.16) | 0.16 (0.16) | 2.72 (2.71–2.73) | 6.01 (3.18–6.28) |
| Edit while 8 MB is in flight | 0.24 (0.23–0.24) | 0.24 (0.23–0.24) | 0.24 (0.24) | 2.20 (2.01–5.90) | 8.10 (8.08–8.12) |
| 500 files, 4 MB | 1.25 (1.25–1.27) | 1.26 (1.25–1.26) | 1.25 (1.24–1.26) | 5.85 (5.76–5.99) | 9.03 (8.38–9.40) |
| 3000 files, 14 MB | 2.83 (2.81–2.87) | 2.81 (2.79–2.84) | 2.82 (2.80–2.85) | 10.2 (9.05–12.1) | 10.7 (10.2–11.2) |
| New 8 MB file | 2.18 (2.18) | 2.18 (2.18) | 2.18 (2.18) | 6.18 (6.00–8.99) | 10.8 (9.62–14.5) |

Far, poor: 320 ± 40 ms, 10 Mbit/s, 2% lost. 32–202 runs of ours, 2–9 of the other two.

| | Rust | Goose | C | Syncthing | Mutagen |
|---|---|---|---|---|---|
| Edit of one file | 0.18 (0.17–0.18) | 0.18 (0.17–0.18) | 0.18 (0.18) | 2.76 (2.74–2.77) | 2.50 (1.90–10.7) |
| Edit while 8 MB is in flight | 0.80 (0.64–0.83) | 0.77 (0.66–0.85) | 0.81 (0.72–0.86) | 60.7 (38.9–60.9) | 76.0 (67.1–106) |
| 500 files, 4 MB | 4.56 (4.48–4.70) | 4.57 (4.46–4.64) | 4.50 (4.42–4.55) | 44.8 (44.0–54.8) | 55.0 (36.1–73.9) |
| 3000 files, 14 MB | 13.2 (13.1–13.3) | 13.3 (13.2–13.4) | 13.2 (13.1–13.3) | 90.5 (64.0–93.8) | 129 (118–> 150) |
| New 8 MB file | 8.53 (8.40–8.62) | 8.38 (8.17–8.51) | 8.35 (8.12–8.56) | 58.5 (46.5–94.6) | 102 (82.9–105) |

Commits are to a repo not touched while 60 other files changed, 31–33 runs of ours, 23 of Syncthing and 40 of Mutagen. Changes
inside `.git` wait for a second of silence in our versions, that is all of their 1.01 s. It keeps a ref from arriving before
its objects, with Syncthing it did in 6 commits of 23. Mutagen watches only what changed recently and finds the rest by a scan
every 10 s, so its commit takes 0.4 to 9.9 s here, and 0.08 s right after another one in the same repo.

CPU, seconds of both sides, near and good:

| | Rust | Goose | C | Syncthing | Mutagen |
|---|---|---|---|---|---|
| 500 files, 4 MB | 0.025 | 0.026 | 0.026 | 1.143 | 0.125 |
| 3000 files, 14 MB | 0.112 | 0.119 | 0.132 | 4.594 | 0.382 |
| New 8 MB file | 0.027 | 0.028 | 0.027 | 0.141 | 0.130 |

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
