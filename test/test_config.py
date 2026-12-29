"""Настройка одним файлом: только у версии на Rust."""
import os
import subprocess

import pytest

from conftest import BIN, free_port, until

RUST = pytest.mark.parametrize("pair", [("rust", "rust")], indirect=True, ids="-".join)
CONFIG = {"~/.config/mini-sync": []}


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def files(dir):
    return sorted(str(p.relative_to(dir)) for p in dir.rglob("*") if p.is_file())


@RUST
def test_folder_added_in_one_place(pair):
    a, b = pair.a, pair.b
    b.hosts = a.hosts
    for n in (a, b):
        n.configure(CONFIG)
    pair.start()
    write(a.home / "new/dir/f", "1")
    write(a.home / "new/tmp/f", "1")
    a.configure({**CONFIG, "~/new": ["!tmp"]})
    until(lambda: (b.home / "new/dir/f").exists())
    write(b.home / "new/back", "2")
    until(lambda: (a.home / "new/back").exists())
    until(lambda: a.settled() and b.settled())
    assert b.conf.read_text() == a.conf.read_text()
    assert files(b.home / "new") == ["back", "dir/f"]


@RUST
def test_broken_config_changes_nothing(pair):
    a, b = pair.a, pair.b
    pair.start()
    good = a.conf.read_text()
    warnings = lambda: a.ctl("status").count("действует прежняя настройка")
    a.conf.write_text(good + "[oops]\n")
    until(lambda: warnings() == 1)
    a.stop()
    a.start()
    write(a.dir / "f", "1")
    pair.sync(lambda: (b.dir / "f").exists())
    a.conf.write_text(good)
    until(lambda: warnings() == 0)


@RUST
def test_closed_dirs_are_entered_only_by_path(pair):
    a = pair.a
    a.configure({
        "~/work": ["tmp", "!/tmp", "/tmp/tales", "!/build/", "!/repos/*", "/repos/mine/src", "!/repos/mine/src/old", "!/logs/**/*.log"],
        "~": ["!/*", "work", ".rc", ".conf/nvim"],
    })
    a.conf.write_text(a.conf.read_text() + "[ignore]\ntmp\nnode_modules\n")
    for p in ("tmp/x", "tmp/tales/f", "tmp/other/tales/f", "node_modules/x/tmp/f", "build/tmp/f", "src/build/f", "src/tmp/f",
              "repos/mine/f", "repos/mine/src/f", "repos/mine/src/old/f", "repos/mine/src/node_modules/f", "repos/other/tmp/f",
              "logs/1.log", "logs/x/2.log", "logs/x/2"):
        write(a.dir / p, "1")
    for p in (".rc", ".other", ".conf/.rc", ".conf/nvim/f"):
        write(a.home / p, "1")
    a.start()
    listed = lambda name: sorted(l for l in a.ctl("list", name).splitlines() if not l.endswith("/"))
    assert listed("work") == ["logs/x/2", "repos/mine/src/f", "src/build/f", "src/tmp/f", "tmp/tales/f"]
    assert listed("") == [".conf/nvim/f", ".rc"]
    # work: корень, tmp, tmp/tales, src, src/build, src/tmp, repos, repos/mine, repos/mine/src, logs, logs/x.
    # Домашний: корень, .conf, .conf/nvim.
    assert a.ctl("status").split()[1] == "watches=14"


@RUST
def test_later_rule_closes_what_earlier_opened(pair):
    a = pair.a
    a.configure({"~/work": ["!/*", "/a/b", "/c", "!/c/d", "/c/d/e", "!/a"]})
    for p in ("a/b/f", "c/f", "c/d/f", "c/d/e/f", "x"):
        write(a.dir / p, "1")
    a.start()
    assert sorted(a.ctl("list", "work").splitlines()) == ["c/", "c/d/", "c/d/e/", "c/d/e/f", "c/f"]


@RUST
def test_check_shows_what_changes(pair):
    a = pair.a
    write(a.dir / "keep", "1")
    write(a.dir / "logs/1", "1")
    a.start()
    write(a.home / "more/f", "1")
    active = a.conf.read_text()
    a.configure({"~/work": ["!/logs"], "~/more": []})
    draft = a.conf.rename(a.home / "draft")
    a.conf.write_text(active)
    env = {**os.environ, "HOME": str(a.home)}
    r = subprocess.run([BIN["rust"], "-n", "aaa", "-c", draft, "check"], env=env, capture_output=True, text=True)
    assert r.stdout.splitlines() == [
        "~/work", "    - logs/  (файлов: 1, МБ: 1)", "~/more  новая", "    + f",
        "То, что перестанет синхронизироваться, останется на обеих машинах."]


@RUST
def test_hash_and_other_signs_in_names(pair):
    a = pair.a
    a.configure({"~/work": ["# примечание", "!/*", r"\#1  # и ещё", "a#b", "with space", r"c \#2", r"\!d", "[xy]z", "", "/#e"]})
    for p in ("#1", "a#b", "with space", "c #2", "!d", "xz", "#e", "c", "other"):
        write(a.dir / p, "1")
    a.start()
    assert sorted(a.ctl("list", "work").splitlines()) == ["!d", "#1", "#e", "a#b", "c #2", "with space", "xz"]


HOSTS = "[hosts]\naaa = 1.1.1.1\nbbb = 1.1.1.2\n"


@pytest.mark.parametrize("text, error", [
    ("[hosts]\naaa = x", ":2: нужен адрес IPv4, а не x"),
    ("[hosts]\naaa = 1.1.1.1\naaa = 1.1.1.2", ":3: машина aaa уже есть"),
    ("[hosts]\nbbb = 1.1.1.1\n[~/a]", ": в [hosts] нет этой машины, aaa"),
    (HOSTS + "[a]", ":4: непонятный раздел: [a]"),
    (HOSTS + "[~/a]\n{x,y}", ":5: правило не поддерживается: {x,y}"),
    (HOSTS + "[~/a]\n[~/a/]", ":5: папка ~/a/ уже есть"),
    (HOSTS + "[ignore]\n!tmp", ":5: в [ignore] пишут без !"),
    ("tmp", ":1: строка до первого раздела"),
    (HOSTS + "[~]\n.zshrc", ": [~]: .zshrc и так синхронизируется; если нужно только это, первой строкой — !/*"),
], ids=["address", "host-twice", "host", "section", "rule", "twice", "ignore", "no-section", "no-op"])
def test_config_errors(tmp_path, text, error):
    conf = tmp_path / "config"
    conf.write_text(text)
    r = subprocess.run([BIN["rust"], "-n", "aaa", "-c", conf, "check"], env={"HOME": str(tmp_path)}, capture_output=True, text=True)
    assert r.stderr == f"{conf}{error}\n"


@RUST
def test_restarted_peer_is_found_soon(pair):
    a, b = pair.a, pair.b
    # Позвонить может только a: по адресу, который знает b, никого нет.
    b.hosts = f"[hosts]\nbbb = 127.0.0.1:{b.port}\naaa = 127.0.0.1:{free_port()}\n"
    b.configure({"~/work": []})
    a.start(), b.start()
    until(lambda: a.settled() and b.settled(), "соединились", timeout=10)


@RUST
def test_both_call_at_once(pair):
    for _ in range(10):
        pair.a.start(), pair.b.start()
        until(lambda: pair.a.settled() and pair.b.settled(), "соединились", timeout=10)
        pair.stop()
