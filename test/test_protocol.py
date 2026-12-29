"""Один настоящий демон против пира, который отвечает в нужный тесту момент."""
import os
import socket
import struct
import time

import pytest

from conftest import BIN, Node, until

HELLO, ENTRIES, SYNCED, REQUEST, DATA, END = range(1, 7)
SEC = 1_000_000_000
LIVE, DEAD, FILE = 1, 2, 1


def text(s):
    return struct.pack("<H", len(s)) + s


class Peer:
    def __init__(self, port):
        self.sock = until(lambda: self.dial(port), "порт")
        self.buf = b""
        self.sock.settimeout(10)
        self.send(HELLO, text(b"mini-sync 1") + text(b"bbb") + struct.pack("<QQQ", 7, 0, 0) + text(b"work"))
        assert self.next()[0] == HELLO

    @staticmethod
    def dial(port):
        try:
            return socket.create_connection(("127.0.0.1", port))
        except ConnectionRefusedError:
            return None

    def send(self, kind, body):
        self.sock.sendall(struct.pack("<IB", len(body) + 1, kind) + body)

    def next(self, *kinds):
        """Следующее сообщение; с kinds — следующее из этих видов."""
        while True:
            while len(self.buf) < 4 or len(self.buf) < 4 + struct.unpack("<I", self.buf[:4])[0]:
                got = self.sock.recv(1 << 20)
                if not got:
                    raise ConnectionError("демон закрыл соединение")
                self.buf += got
            n = struct.unpack("<I", self.buf[:4])[0]
            kind, body, self.buf = self.buf[4], self.buf[5:4 + n], self.buf[4 + n:]
            if not kinds or kind in kinds:
                return kind, body

    def file(self, *entry):
        self.entry(*entry)
        self.synced()

    def entry(self, path, size, mtime, ver, state=LIVE):
        self.send(ENTRIES, struct.pack("<HBBHQqIIQ", 0, state, FILE, 0o644, size, mtime, 0, ver, 1) + text(path) + text(b""))

    def synced(self):
        self.send(SYNCED, struct.pack("<Q", 1))

    def token(self):
        return struct.unpack("<I", self.next(REQUEST)[1][:4])[0]

    def data(self, token, off, body):
        self.send(DATA, struct.pack("<IQ", token, off) + body)

    def end(self, token, ok=1):
        self.send(END, struct.pack("<IB", token, ok))


@pytest.fixture(params=["rust", "goose", "c"])
def node(tmp_path, request):
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    n = Node(BIN[request.param], tmp_path / "a", "aaa", "bbb", f"listen 127.0.0.1:{port}\nfrom 127.0.0.1")
    n.port = port
    yield n
    if n.proc:
        n.stop()


def test_retry_waits_for_the_old_answer(node):
    (node.dir / "d").mkdir(mode=0o555)
    node.start()
    p = Peer(node.port)
    block, body = 128 << 10, os.urandom(200_000)
    p.file(b"d/f", len(body), 5 * SEC + 1, 9)
    t = p.token()
    p.data(t, 0, body[:block])
    until(lambda: "need=1 " in node.ctl("status"))
    os.chmod(node.dir / "d", 0o755)
    (node.dir / "noise").write_bytes(b"")
    # Запись noise пришла — значит, сверка прошла и сорвавшееся уже повторяли бы.
    while b"noise" not in p.next(ENTRIES)[1]:
        pass
    p.data(t, block, body[block:])
    p.end(t)
    (node.dir / "noise").write_bytes(b"1")
    t = p.token()
    p.data(t, 0, body[:block])
    p.data(t, block, body[block:])
    p.end(t)
    until(lambda: (node.dir / "d/f").exists())
    assert (node.dir / "d/f").read_bytes() == body


def test_paths_do_not_escape(node):
    out = node.home / "out"
    out.mkdir()
    os.symlink(out, node.dir / "link")
    node.start()
    p = Peer(node.port)
    for path in (b"../evil", b"/evil", b"a/../../evil", b"link/evil", b".stignore", b"a//b", b""):
        p.file(path, 0, 5 * SEC + 1, 9)
    p.file(b"good", 0, 5 * SEC + 1, 9)
    end = time.monotonic() + 10
    while not (node.dir / "good").exists() and time.monotonic() < end:
        p.end(p.token())
    until(lambda: node.ctl("status"))
    assert sorted(x.name for x in node.home.iterdir()) == ["conf", "folders", "log", "out", "state", "versions", "work"]
    assert list(out.iterdir()) == []
    assert sorted(x.name for x in node.dir.iterdir()) == [".stfolder", ".stignore", "good", "link"]


def test_garbage_closes_only_the_connection(node):
    node.start()
    p = Peer(node.port)
    p.send(ENTRIES, b"\x01\x02\x03")
    until(lambda: "peer=offline" in node.ctl("status"))
    p = Peer(node.port)
    p.file(b"x", 0, 1, 1)
    until(lambda: "need=1 " in node.ctl("status"))


def test_deleted_before_it_arrived(node):
    node.start()
    p = Peer(node.port)
    p.file(b"f", 1, 5 * SEC + 1, 9)
    p.end(p.token(), 0)
    until(lambda: "need=1 " in node.ctl("status"))
    p.file(b"f", 0, 6 * SEC + 1, 10, DEAD)
    until(lambda: "need=0 " in node.ctl("status"), timeout=5)
