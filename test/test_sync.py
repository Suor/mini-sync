import os
import re
import shutil
import signal
import struct
import subprocess
from concurrent.futures import ThreadPoolExecutor

import pytest

from conftest import BIN, Node, free_port, until

SEC = 1_000_000_000


def write(path, data, mtime=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    if mtime:
        os.utime(path, ns=(mtime, mtime))


def names(node):
    return sorted(node.tree())


def while_writing(node, cond):
    """Ждёт под непрерывную запись в незакрытый файл: пауза при ней не кончается, пока не выйдет её предел в 10 с."""
    with open(node.dir / "noise", "ab", buffering=0) as f:
        until(lambda: f.write(b".") and cond(), "без паузы", timeout=5)


def test_create_modify_delete(pair):
    a, b = pair.a.dir, pair.b.dir
    pair.start()
    write(a / "x/y/f.txt", b"one", 1_700_000_000_123_456_789)
    os.chmod(a / "x/y/f.txt", 0o750)
    os.symlink("y/f.txt", a / "x/link")
    write(b / "empty", b"")
    pair.sync(lambda: (b / "x/link").is_symlink() and (a / "empty").exists())
    assert (b / "x/y/f.txt").read_bytes() == b"one"

    write(b / "x/y/f.txt", b"two")
    os.remove(b / "x/link")
    pair.sync(lambda: not (a / "x/link").is_symlink())
    assert (a / "x/y/f.txt").read_bytes() == b"two"
    assert pair.a.archived() == [b"one"]

    shutil.rmtree(a / "x")
    pair.sync(lambda: not (b / "x").exists())
    assert names(pair.b) == ["empty"]


def test_recreated_dir_is_watched(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "ui/old", b"1")
    pair.start()
    for i in range(3):
        shutil.rmtree(a / "ui")
        (a / "ui").mkdir()
        write(a / "ui/sub/new", b"%d" % i)
        pair.sync(lambda: (b / "ui/sub/new").exists() and (b / "ui/sub/new").read_bytes() == b"%d" % i)
        # Каталог уже сверен, дальше помогает только наблюдение.
        write(a / f"ui/sub/later{i}", b"x")
        pair.sync(lambda: (b / f"ui/sub/later{i}").exists())


@pytest.mark.parametrize("kind", BIN)
def test_dir_deleted_while_scanned(tmp_path, kind):
    n = Node(kind, tmp_path / "a", "aaa", free_port(), "bbb", free_port())
    write(n.dir / "keep", b"1")
    n.start()

    def churn():
        for i in range(200):
            for j in range(30):
                (n.dir / f"d{i}/{j}").mkdir(parents=True)
            shutil.rmtree(n.dir / f"d{i}")

    with ThreadPoolExecutor(1) as pool:
        done, seen = pool.submit(churn), set()
        while not done.done():
            n.ctl("rescan")
            seen.add(re.sub(r"files=\d+ +", "", n.ctl("status").split("\n", 1)[1]))
        done.result()
    n.stop()
    assert seen == {f"{'~/work':32} {'ok':10} need=0     errors=0\n"}


def test_renamed_dir_is_watched(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "d/sub/f", b"1" * 300_000)
    pair.start()
    os.rename(a / "d", a / "e")
    (a / "d").mkdir()
    pair.sync(lambda: (b / "e/sub/f").exists() and (b / "d").exists())
    write(a / "e/sub/g", b"2")
    write(a / "d/h", b"3")
    pair.sync(lambda: (b / "e/sub/g").exists() and (b / "d/h").exists())
    assert names(pair.b) == ["d", "d/h", "e", "e/sub", "e/sub/f", "e/sub/g"]


def test_offline_changes(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "gone", b"1")
    write(a / "kept", b"1")
    pair.start()
    pair.stop()
    os.remove(a / "gone")
    write(b / "kept", b"22")
    write(b / "new", b"3")
    pair.start()
    assert names(pair.a) == ["kept", "new"]
    assert (a / "kept").read_bytes() == b"22"


def test_conflict_newer_wins(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "f.txt", b"base")
    pair.start()
    pair.stop()
    write(a / "f.txt", b"older", 1_700_000_000 * SEC + 5)
    write(b / "f.txt", b"newer!", 1_700_000_100 * SEC + 5)
    pair.start()
    pair.sync(lambda: len(names(pair.b)) == 2)
    assert (a / "f.txt").read_bytes() == b"newer!"
    copy = [n for n in names(pair.a) if n != "f.txt"]
    assert [(a / n).read_bytes() for n in copy] == [b"older"]
    assert [n.startswith("f.sync-conflict-") and n.endswith("-aaa.txt") for n in copy] == [True]


def test_unseen_local_edit_survives(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "f", b"base")
    pair.start()
    # Пока файл открыт и события идут, b откладывает сверку и о своей правке не знает.
    with open(b / "f", "wb", buffering=0) as f:
        f.write(b"mine")
        os.utime(f.fileno(), ns=(1_700_000_000 * SEC + 5,) * 2)
        write(a / "f", b"theirs", 1_700_000_100 * SEC + 5)
        while_writing(pair.b, lambda: len(names(pair.b)) == 3)
    (b / "noise").write_bytes(b"")
    pair.sync(lambda: len(names(pair.a)) == 3)
    assert (a / "f").read_bytes() == b"theirs"
    assert sorted(p.read_bytes() for p in a.iterdir() if p.is_file()) == [b"", b"mine", b"theirs"]


def test_same_edit_is_not_conflict(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "f", b"base")
    pair.start()
    pair.stop()
    write(a / "f", b"same", 1_700_000_000 * SEC + 5)
    write(b / "f", b"same", 1_700_000_100 * SEC + 5)
    pair.start()
    assert names(pair.a) == ["f"]
    assert (a / "f").stat().st_mtime_ns == 1_700_000_100 * SEC + 5


def test_edit_beats_delete(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "d/f", b"base")
    write(a / "keep", b"")
    pair.start()
    pair.stop()
    shutil.rmtree(a / "d")
    write(b / "d/f", b"edited")
    pair.start()
    assert names(pair.a) == ["d", "d/f", "keep"]
    assert (a / "d/f").read_bytes() == b"edited"


def test_first_sync_of_equal_trees(pair):
    for n in (pair.a, pair.b):
        write(n.dir / "same", b"1", 1_700_000_000 * SEC + 7)
        write(n.dir / "whole", b"2", 1_700_000_000 * SEC)
    # Те же размер и целая секунда, но другое содержимое.
    write(pair.a.dir / "tar", b"3", 1_700_000_000 * SEC)
    write(pair.b.dir / "tar", b"4", 1_700_000_000 * SEC)
    pair.start()
    pair.sync(lambda: len(names(pair.a)) == 4)
    assert sorted(p.read_bytes() for p in pair.a.dir.iterdir() if p.is_file() and p.name.startswith("tar")) == [b"3", b"4"]


def test_delta(pair):
    a, b = pair.a.dir, pair.b.dir
    data = bytearray(os.urandom(3_000_000))
    write(a / "big", bytes(data))
    pair.start()
    data[1_500_000:1_500_010] = b"0123456789"
    write(a / "big", bytes(data))
    pair.sync()
    write(b / "big", bytes(data[:2_000_000]))
    pair.sync()
    write(a / "big", bytes(data[:262_144]))
    pair.sync()
    write(a / "big", bytes(data) + b"tail")
    pair.sync()
    assert (b / "big").read_bytes() == bytes(data) + b"tail"
    assert len(pair.a.archived()) + len(pair.b.archived()) == 4


def test_rules(pair):
    a, b = pair.a.dir, pair.b.dir
    for n in (pair.a, pair.b):
        n.configure({"~/work": ["!tmp", "!*.pyc", "!/[!adls]*", "!/deep/keep/*", "/deep/keep/this", "!/logs/**/*.log"]})
    for p in ("a/tmp/x", "a/b.pyc", "a/ok", "logs/x/2.log", "deep/keep/this/f", "deep/keep/that", "zzz"):
        write(a / p, b"1")
    pair.a.start(), pair.b.start()
    until(lambda: all(n.settled() for n in (pair.a, pair.b) * 2))
    want = ["a", "a/ok", "deep", "deep/keep", "deep/keep/this", "deep/keep/this/f", "logs", "logs/x"]
    assert names(pair.b) == want
    assert sorted(l.rstrip("/") for l in pair.a.ctl("list", "work").splitlines()) == want


def test_deleted_dir_with_ignored_leftovers(pair):
    a, b = pair.a.dir, pair.b.dir
    for n in (pair.a, pair.b):
        n.configure({"~/work": ["!*.pyc"]})
    write(a / "d/sub/f", b"1")
    write(a / "keep", b"")
    pair.start()
    write(b / "d/sub/x.pyc", b"1")
    shutil.rmtree(a / "d")
    until(lambda: not (b / "d/sub/f").exists() and pair.b.settled())
    pair.b.ctl("rescan")
    until(lambda: pair.a.settled() and pair.b.settled())
    assert names(pair.a) == ["keep"]
    assert names(pair.b) == ["d", "d/sub", "d/sub/x.pyc", "keep"]
    write(b / "d/sub/g", b"2")
    until(lambda: (a / "d/sub/g").exists() and pair.a.settled())
    assert names(pair.a) == ["d", "d/sub", "d/sub/g", "keep"]


def test_file_and_dir_swap(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "x", b"file")
    write(a / "y/deep/f", b"1")
    pair.start()
    os.remove(a / "x")
    write(a / "x/in", b"2")
    shutil.rmtree(a / "y")
    write(a / "y", b"file")
    pair.sync(lambda: (b / "x").is_dir() and (b / "y").is_file())
    assert names(pair.b) == ["x", "x/in", "y"]


def test_emptied_folder_stops(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "f", b"1")
    pair.start()
    os.rename(a, pair.a.home / "away")
    a.mkdir()
    pair.a.ctl("rescan")
    until(lambda: "stopped" in pair.a.ctl("status"))
    until(lambda: pair.b.settled())
    assert names(pair.b) == ["f"]


def test_failed_write_is_retried(pair):
    a, b = pair.a.dir, pair.b.dir
    data = {f"d/{i}": os.urandom(1_000_000) for i in range(60)}
    for name, body in data.items():
        write(a / name, body)
    os.chmod(a / "d", 0o555)
    pair.a.start(), pair.b.start()

    def noisy():
        # Каждая сверка повторяет сорвавшиеся запросы.
        write(b / "noise", b"")
        return "errors=60" in pair.b.ctl("status")
    until(noisy)
    os.chmod(a / "d", 0o755)
    pair.sync(lambda: len(names(pair.b)) == 62)
    assert {n: (b / n).read_bytes() for n in data} == data


def test_symlink_conflict_keeps_both(pair):
    a, b = pair.a.dir, pair.b.dir
    os.symlink("base", a / "l")
    pair.start()
    pair.stop()
    for d, to in ((a, "one"), (b, "two")):
        os.remove(d / "l")
        os.symlink(to, d / "l")
    pair.start()
    pair.sync(lambda: len(names(pair.a)) == 2)
    assert sorted(pair.a.tree().values()) == ["->one", "->two"]


def test_file_stays_if_its_copy_cannot_be_kept(pair):
    a, b = pair.a.dir, pair.b.dir
    # С добавкой к имени не влезают ни в архив, ни в копию-конфликт.
    edited, deleted = "e" * 250, "d" * 250
    write(a / edited, b"base")
    write(a / deleted, b"base")
    pair.start()
    pair.stop()
    write(b / edited, b"older edit", 1000)
    write(a / edited, b"newer edit", 2000)
    os.remove(a / deleted)
    pair.a.start(), pair.b.start()
    until(lambda: "errors=2" in pair.b.ctl("status"))
    # При повторе ненадолго появляется временный файл.
    until(lambda: {n: v[2] for n, v in pair.b.tree().items()} == {edited: b"older edit", deleted: b"base"})


def test_killed_mid_transfer(pair):
    a, b = pair.a.dir, pair.b.dir
    pair.start()
    for i in range(300):
        write(a / f"d{i % 7}/f{i}", os.urandom(200_000))
    until(lambda: any(b.glob("d*/f*")))
    pair.b.stop(signal.SIGKILL)
    write(b / "d0/mine", b"1")
    with open(pair.b.state / "journal", "ab") as f:
        f.write(b"\x30\0\0\0torn")
    pair.b.start()
    pair.sync(lambda: len(names(pair.b)) == 308)
    assert [n for n in names(pair.b) if "mini-sync" in n or "conflict" in n] == []


def test_lost_state(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "x/f", b"1")
    write(a / "g", b"1")
    pair.start()
    pair.stop()
    shutil.rmtree(pair.b.state)
    write(a / "x/f", b"22")
    pair.start()
    assert names(pair.a) == ["g", "x", "x/f", *[n for n in names(pair.a) if "conflict" in n]]
    assert (b / "x/f").read_bytes() == b"22"


def test_live_both_ways(pair):
    a, b = pair.a.dir, pair.b.dir
    pair.start()
    for i in range(200):
        write((a, b)[i % 2] / f"d{i % 5}/{i}", b"%d" % i)
        if i % 10 == 9:
            os.remove((a, b)[i % 2] / f"d{i % 5}/{i}")
    pair.sync(lambda: len(names(pair.a)) == 185)


def test_index_bigger_than_buffer(pair):
    pair.a.start()
    for i in range(6000):
        write(pair.a.dir / f"d{i % 50}/{i:0200}", b"")
    pair.a.stop()
    pair.a.start()
    pair.b.start()
    # Только по диску: запрос status разбудил бы застрявшего отправителя.
    until(lambda: sum(1 for _ in pair.b.dir.glob("d*/0*")) == 6000, "все файлы")
    pair.sync()


def test_git_repo(pair):
    a, b = pair.a.dir, pair.b.dir
    git = lambda d, *args: subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=d,
                                          check=True, capture_output=True, text=True).stdout
    git(a, "init", "-q")
    for i in range(20):
        write(a / f"src/{i}.txt", b"%d" % i)
    git(a, "add", "src")
    git(a, "commit", "-qm", "one")
    pair.start()
    git(a, "checkout", "-qb", "side")
    write(a / "src/1.txt", b"side")
    git(a, "commit", "-qam", "two")
    git(a, "gc", "-q")
    head = git(a, "rev-parse", "HEAD")
    pair.sync(lambda: git(b, "rev-parse", "HEAD") == head)
    git(b, "fsck", "--strict")
    assert git(b, "status", "--porcelain", "src") == ""


@pytest.mark.parametrize("noticed", [False, True])
def test_edit_in_place_keeping_mtime(pair, noticed):
    a, b = pair.a.dir, pair.b.dir
    write(a / "f", b"1" * 500_000)
    pair.start()
    was, journal = (a / "f").stat(), pair.a.state / "journal"
    size = journal.stat().st_size
    # Правку замечают или вместе с возвратом времени, или раньше, но b о ней ещё не знает.
    frozen = (pair.b if noticed else pair.a).proc
    frozen.send_signal(signal.SIGSTOP)
    with (a / "f").open("r+b") as f:
        f.write(b"2" * 1000)
    if noticed:
        until(lambda: journal.stat().st_size > size)
    os.utime(a / "f", ns=(was.st_atime_ns, was.st_mtime_ns))
    frozen.send_signal(signal.SIGCONT)
    pair.sync(lambda: (b / "f").read_bytes() == b"2" * 1000 + b"1" * 499_000)


def test_file_replaced_by_its_double(pair):
    a, b = pair.a.dir, pair.b.dir
    stamp = 1_700_000_000_123_456_789

    def put(name, text):
        (a / name).write_text(text)
        os.utime(a / name, ns=(stamp, stamp))

    for name, text in (("live", "aaaa"), ("live2", "bbbb"), ("off", "cccc"), ("off2", "dddd"), ("same", "eeee"), ("same2", "eeee")):
        put(name, text)
    pair.start()
    (a / "live2").rename(a / "live")
    (a / "same2").rename(a / "same")
    pair.sync(lambda: not (b / "live2").exists() and not (b / "same2").exists())
    pair.a.stop()
    (a / "off2").rename(a / "off")
    pair.a.start()
    pair.sync(lambda: not (b / "off2").exists())
    (a / "live").chmod(0o600)
    pair.sync(lambda: (b / "live").stat().st_mode & 0o777 == 0o600)
    assert [(b / n).read_text() for n in ("live", "off", "same")] == ["bbbb", "dddd", "eeee"]
    # Замены: live, off; остальное — удалённые по имени, same остался на месте.
    assert pair.b.archived() == [b"aaaa", b"bbbb", b"cccc", b"dddd", b"eeee"]


def test_closed_file_goes_without_pause(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "d/known", b"1")
    write(a / "d/replaced", b"1")
    write(a / "old", b"5")
    pair.start()
    write(a / "d/known", b"22")
    write(a / "d/new", b"333")
    write(a / "draft", b"55555")
    os.rename(a / "draft", a / "d/replaced")
    size = lambda n: (b / n).exists() and (b / n).stat().st_size
    while_writing(pair.a, lambda: [size("d/known"), size("d/new"), size("d/replaced")] == [2, 3, 5])

    # Повторная правка ждёт тишины, иначе частая перезапись забила бы канал; новое имя — удаления старого.
    write(a / "d/known", b"4444")
    os.rename(a / "old", a / "d/renamed")
    write(a / "d/other", b"")
    while_writing(pair.a, lambda: (b / "d/other").exists())
    assert ((b / "d/known").read_bytes(), (b / "old").exists(), (b / "d/renamed").exists()) == (b"22", True, False)
    pair.sync(lambda: (b / "d/known").read_bytes() == b"4444" and (b / "d/renamed").exists())


def test_git_dir_keeps_the_pause(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "r/.git/refs/main", b"old")
    pair.start()
    write(a / "r/.git/refs/main", b"new")
    write(a / "r/code", b"")
    while_writing(pair.a, lambda: (b / "r/code").exists())
    assert (b / "r/.git/refs/main").read_bytes() == b"old"
    pair.sync(lambda: (b / "r/.git/refs/main").read_bytes() == b"new")


def xxh64(data):
    """Только для записей короче 32 байт и длиной 8n + 1."""
    mask, p1, p2, p3, p4, p5 = 2**64 - 1, 0x9E3779B185EBCA87, 0xC2B2AE3D27D4EB4F, 0x165667B19E3779F9, 0x85EBCA77C2B2AE63, 0x27D4EB2F165667C5
    rot = lambda x, n: (x << n | x >> 64 - n) & mask
    h = p5 + len(data)
    for (k,) in struct.iter_unpack("<Q", data[:-1]):
        h = (rot(h ^ rot(k * p2 & mask, 31) * p1 & mask, 27) * p1 + p4) & mask
    h = rot(h ^ data[-1] * p5 & mask, 11) * p1 & mask
    h = (h ^ h >> 33) * p2 & mask
    h = (h ^ h >> 29) * p3 & mask
    return h ^ h >> 32


def of_another_boot(journal):
    """Журнал, записанный при другой загрузке: она в третьем числе записи `H`."""
    at = journal.index(b"\n") + 1
    out = journal[:at]
    while at < len(journal):
        size = struct.unpack("<I", journal[at:at + 4])[0]
        record, at = journal[at:at + 8 + size], at + 8 + size
        if record[8:9] == b"H":
            body = record[8:25] + bytes(8)
            record = struct.pack("<II", len(body), xxh64(body) & 0xFFFFFFFF) + body
        out += record
    return out


def test_journal_tail_lost_with_power(pair):
    a, b = pair.a.dir, pair.b.dir
    write(b / "f", b"0")
    pair.start()
    pair.sync(lambda: names(pair.a) == ["f"])
    journal = pair.b.state / "journal"
    old = journal.read_bytes()
    for i in b"123":
        write(b / "f", bytes([i]))
        pair.sync(lambda: (a / "f").read_bytes() == bytes([i]))
    pair.b.stop(signal.SIGKILL)
    journal.write_bytes(of_another_boot(old))
    write(b / "new", b"new")
    pair.b.start()
    pair.sync(lambda: names(pair.a) == ["f", "new"])
    assert (a / "f").read_bytes() == b"3"


def test_lost_journal_and_files_come_back(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / "from-a", b"a")
    write(b / "from-b", b"b")
    pair.start()
    pair.sync(lambda: names(pair.a) == names(pair.b) == ["from-a", "from-b"])
    pair.a.stop()
    (pair.a.state / "journal").unlink()
    (a / "from-a").unlink()
    (a / "from-b").unlink()
    write(a / "new", b"new")
    pair.a.start()
    pair.sync(lambda: "new" in names(pair.b))
    assert names(pair.a) == ["from-a", "from-b", "new"]


def test_longest_names(pair):
    a, b = pair.a.dir, pair.b.dir
    write(a / ("d" * 255) / ("f" * 255), b"1")
    (a / ("l" * 255)).symlink_to("f" * 255)
    pair.start()
    pair.sync(lambda: names(pair.b) == ["d" * 255, "d" * 255 + "/" + "f" * 255, "l" * 255])
    assert (b / ("d" * 255) / ("f" * 255)).read_bytes() == b"1"
