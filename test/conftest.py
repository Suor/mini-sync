"""Два настоящих процесса в своих HOME, соединённые через localhost."""
import ctypes
import os
import signal
import socket
import stat
import subprocess
import time
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
BIN = {"rust": Path(os.environ.get("RUST_BIN", ROOT / "rust/target/release/mini-sync")),
       "goose": Path(os.environ.get("GOOSE_BIN", ROOT / "goose/mini-sync")),
       "c": Path(os.environ.get("C_BIN", ROOT / "c/mini-sync"))}
PAIRS = [("rust", "rust"), ("goose", "goose"), ("c", "c"), ("rust", "goose"), ("goose", "rust"), ("rust", "c"), ("c", "goose")]


def until(cond, what="", timeout=30):
    end = time.monotonic() + timeout
    while not (got := cond()):
        assert time.monotonic() < end, f"не дождались: {what}"
        time.sleep(0.02)
    return got


def die_with_parent():
    ctypes.CDLL(None).prctl(1, signal.SIGKILL)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Node:
    """У Rust настройка в одном файле, у Goose и C — прежняя, с правилами в самой папке."""

    def __init__(self, kind, home, name, port, peer, peer_port, listens=True):
        self.kind, self.home, self.name, self.port = kind, home, name, port
        self.log = home / "log"
        self.proc = None
        self.dir = home / "work"
        self.dir.mkdir(parents=True)
        self.hosts = f"[hosts]\n{name} = 127.0.0.1:{port}\n{peer} = 127.0.0.1:{peer_port}\n"
        if kind == "rust":
            self.own = []
            self.conf = home / ".config/mini-sync/config"
            self.state = home / ".local/state/mini-sync"
            self.versions = home / ".local/share/mini-sync/versions"
            self.cmd = [BIN[kind], "-n", name]
            self.conf.parent.mkdir(parents=True)
        else:
            self.own = [".stfolder", ".stignore"]
            self.conf, self.state, self.versions = home / "conf", home / "state", home / "versions"
            self.cmd = [BIN[kind], "-c", self.conf]
            link = f"listen 127.0.0.1:{port}\nfrom 127.0.0.1" if listens else f"connect 127.0.0.1:{peer_port}"
            (home / "folders").write_text("work  work\n")
            self.conf.write_text(f"name {name}\npeer {peer}\n{link}\nfolders folders\nstate state\nversions versions\n")
            (self.dir / ".stfolder").mkdir()
        self.rules([], "")

    def rules(self, own, stignore):
        """Одни и те же правила: список для Rust и `.stignore` для остальных."""
        if self.kind == "rust":
            self.configure({"~/work": own})
        else:
            (self.dir / ".stignore").write_text(stignore)

    def configure(self, folders):
        lines = [line for path, rules in folders.items() for line in (f"[{path}]", *rules)]
        self.conf.write_text(self.hosts + "\n".join(lines) + "\n")

    def start(self):
        env = {**os.environ, "HOME": str(self.home)}
        self.proc = subprocess.Popen([*self.cmd, "run"], env=env, stderr=open(self.log, "a"), preexec_fn=die_with_parent)
        until(lambda: self.ctl("status"), "запуск")
        return self

    def stop(self, sig=signal.SIGTERM):
        self.proc.send_signal(sig)
        self.proc.wait()
        self.proc = None

    def ctl(self, *args):
        assert self.proc.poll() is None, self.log.read_text()
        env = {**os.environ, "HOME": str(self.home)}
        r = subprocess.run([*self.cmd, *args], env=env, capture_output=True, text=True)
        return r.stdout

    def settled(self):
        """Соединён, всё отправил, принял и не держит неразобранных событий."""
        out = self.ctl("status").splitlines()
        head = dict(kv.split("=") for kv in out[0].split())
        rows = [l for l in out[1:] if " files=" in l]
        return head["peer"] == "online" and head["pending"] == "0" and all(" need=0 " in l for l in rows)

    def tree(self):
        while True:
            try:
                return self.walk(self.dir)
            except FileNotFoundError:
                pass  # временный файл переименован посреди обхода

    def walk(self, dir):
        out = {}
        for base, dirs, files in os.walk(dir):
            for n in dirs + files:
                p = Path(base, n)
                rel = str(p.relative_to(dir))
                if n in self.own:
                    continue
                st = p.lstat()
                if stat.S_ISLNK(st.st_mode):
                    out[rel] = "->" + os.readlink(p)
                elif stat.S_ISDIR(st.st_mode):
                    out[rel] = oct(st.st_mode & 0o777)
                else:
                    out[rel] = (oct(st.st_mode & 0o777), st.st_mtime_ns, p.read_bytes())
        return out

    def archived(self):
        return sorted(p.read_bytes() for p in self.versions.rglob("*") if p.is_file())


class Pair:
    def __init__(self, tmp, kinds):
        a, b = free_port(), free_port()
        self.a = Node(kinds[0], tmp / "a", "aaa", a, "bbb", b)
        self.b = Node(kinds[1], tmp / "b", "bbb", b, "aaa", a, listens=False)

    def start(self):
        self.a.start()
        self.b.start()
        self.sync()
        return self

    def stop(self):
        for n in (self.a, self.b):
            if n.proc:
                n.stop()

    def same(self):
        # Дважды: принятое одной стороной может породить ответ другой.
        return all(n.settled() for n in (self.a, self.b) * 2) and self.a.tree() == self.b.tree()

    def sync(self, cond=lambda: True):
        until(lambda: cond() and self.same(), "деревья сошлись")


@pytest.fixture(params=PAIRS, ids="-".join)
def pair(tmp_path, request):
    p = Pair(tmp_path, request.param)
    yield p
    p.stop()
