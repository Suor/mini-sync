"""Один настоящий демон против пира, который отвечает в нужный тесту момент."""
import os
import signal
import socket
import struct
import time
from pathlib import Path

import pytest

from conftest import BIN, Node, free_port, until

HELLO, ENTRIES, SYNCED, REQUEST, DATA, END, CONTENT = range(1, 8)
SEC = 1_000_000_000
LIVE, DEAD, FILE = 1, 2, 1


def text(s):
    return struct.pack("<H", len(s)) + s


class Peer:
    def __init__(self, port):
        self.sock = until(lambda: self.dial(port), "порт")
        self.buf = b""
        self.sock.settimeout(10)
        self.send(HELLO, text(b"mini-sync 2") + text(b"bbb") + struct.pack("<QQQ", 7, 0, 0) + text(b"work"))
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

    def entry(self, path, size, mtime, ver, state=LIVE, seen=0):
        self.send(ENTRIES, struct.pack("<HBBHQqIIQ", 0, state, FILE, 0o644, size, mtime, seen, ver, 1) + text(path) + text(b""))

    def synced(self):
        self.send(SYNCED, struct.pack("<Q", 1))

    def files(self):
        """Файлы из следующего ENTRIES по порядку."""
        body, at, out = self.next(ENTRIES)[1], 0, []
        while at < len(body):
            kind = body[at + 3]
            at += struct.calcsize("<HBBHQqIIQ")
            path, target = [], []
            for s in path, target:
                n, = struct.unpack_from("<H", body, at)
                s.append(body[at + 2:at + 2 + n])
                at += 2 + n
            if kind == FILE:
                out += path
        return out

    def content(self, path, ver, body):
        self.send(CONTENT, struct.pack("<HII", 0, 0, ver) + text(path) + body)

    def token(self):
        return struct.unpack("<I", self.next(REQUEST)[1][:4])[0]

    def data(self, token, off, body):
        self.send(DATA, struct.pack("<IQ", token, off) + body)

    def end(self, token, ok=1):
        self.send(END, struct.pack("<IB", token, ok))


@pytest.fixture(params=BIN)
def node(tmp_path, request):
    port = free_port()
    n = Node(request.param, tmp_path / "a", "aaa", port, "bbb", free_port())
    n.port = port
    yield n
    if n.proc:
        n.stop()


def test_git_ref_comes_after_its_objects(node):
    git = node.dir / "repo/.git"
    git.mkdir(parents=True)
    (git / "ref").write_bytes(b"0")
    node.start()
    p = Peer(node.port)
    assert p.files() == [b"repo/.git/ref"]
    p.next(SYNCED)
    (git / "object").write_bytes(b"1")
    assert p.files() == [b"repo/.git/object"]
    (git / "ref").write_bytes(b"1")
    assert p.files() == [b"repo/.git/ref"]
    p.sock.close()
    assert Peer(node.port).files() == [b"repo/.git/object", b"repo/.git/ref"]


def asked(p):
    """Путь следующего запроса и его номер."""
    body = p.next(REQUEST)[1]
    n, = struct.unpack_from("<H", body, 14)
    return body[16:16 + n].decode(), struct.unpack_from("<I", body)[0]


def test_git_and_fresh_files_go_before_the_backlog(node):
    git = node.dir / "repo/.git"
    git.mkdir(parents=True)
    (git / "MERGE_HEAD").write_bytes(b"1")
    node.start()
    p = Peer(node.port)
    p.next(SYNCED)
    log, mtime = os.urandom(5_000_000), 5 * SEC + 1
    p.entry(b"repo/.git/ref", 200_000, mtime, 9)
    for i in range(4):
        p.entry(b"log%d" % i, len(log), mtime, 9)
    p.entry(b"repo/.git/object", 200_001, mtime, 9)
    p.entry(b"repo/.git/ref", 200_002, mtime, 10)
    p.entry(b"repo/.git/MERGE_HEAD", 0, mtime, 9, DEAD, 1 << 31)
    p.synced()

    def answer(path, body):
        got, t = asked(p)
        assert got == path
        for off in range(0, len(body), 128 << 10):
            p.data(t, off, body[off:off + (128 << 10)])
        p.end(t)

    answer("repo/.git/object", b"o" * 200_001)
    answer("repo/.git/ref", b"r" * 200_002)
    # Журналы ещё в пути, а в .git всё уже на месте.
    until(lambda: sorted(x.name for x in git.iterdir()) == ["object", "ref"])
    assert (git / "ref").read_bytes() == b"r" * 200_002

    last = [asked(p) for _ in range(2)]
    assert [path for path, _ in last] == ["log3", "log2"]
    p.file(b"fresh", 300_000, mtime, 9)
    p.file(b"repo/.git/late", 300_000, mtime, 9)
    for _, t in last:
        for off in range(0, len(log), 128 << 10):
            p.data(t, off, log[off:off + (128 << 10)])
        p.end(t)
    answer("repo/.git/late", b"l" * 300_000)
    answer("fresh", b"f" * 300_000)
    assert [asked(p)[0] for _ in range(2)] == ["log1", "log0"]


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
    for path in (b"../evil", b"/evil", b"a/../../evil", b"link/evil", b"a//b", b""):
        p.file(path, 0, 5 * SEC + 1, 9)
    p.file(b"good", 0, 5 * SEC + 1, 9)
    end = time.monotonic() + 10
    while not (node.dir / "good").exists() and time.monotonic() < end:
        p.end(p.token())
    until(lambda: node.ctl("status"))
    assert sorted(x.name for x in node.home.iterdir()) == [".config", ".local", "log", "out", "work"]
    assert list(out.iterdir()) == []
    assert sorted(x.name for x in node.dir.iterdir()) == ["good", "link"]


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


def test_interrupted_file_is_continued(node):
    node.start()
    p = Peer(node.port)
    block, body = 128 << 10, os.urandom(300_000)
    p.file(b"f", len(body), 5 * SEC + 1, 9)
    t = p.token()
    p.data(t, 0, body[:block])
    p.data(t, block, body[block:2 * block])
    p.sock.close()
    until(lambda: "peer=offline" in node.ctl("status"))
    p = Peer(node.port)
    p.file(b"f", len(body), 5 * SEC + 1, 9)
    t, = struct.unpack("<I", (ask := p.next(REQUEST)[1])[:4])
    assert len(ask) == 4 + 2 + 8 + 2 + 1 + 3 * 8
    p.data(t, 2 * block, body[2 * block:])
    p.end(t)
    until(lambda: (node.dir / "f").exists())
    assert (node.dir / "f").read_bytes() == body
    assert sorted(x.name for x in node.dir.iterdir()) == ["f"]


def test_received_is_placed_on_disconnect(node):
    node.start()
    p = Peer(node.port)
    for name in (b"a", b"b", b"c"):
        p.file(name, 1, 5 * SEC + 1, 9)
    (first, t), *_ = [asked(p) for _ in range(3)]
    p.data(t, 0, b"1")
    p.end(t)
    p.sock.close()
    until(lambda: "peer=offline" in node.ctl("status"))
    assert sorted(x.name for x in node.dir.iterdir()) == [first]


def test_content_without_request(node):
    (node.dir / "touched").write_bytes(b"same")
    node.start()
    p = Peer(node.port)
    p.entry(b"r/.git/object", 1, 5 * SEC + 1, 9)
    p.entry(b"r/.git/ref", 3, 5 * SEC + 1, 9)
    p.content(b"r/.git/ref", 9, b"new")
    p.entry(b"r/code", 3, 5 * SEC + 1, 9)
    p.content(b"r/code", 8, b"old")
    p.content(b"r/code", 9, b"new")
    p.entry(b"touched", 4, 4_000_000_000 * SEC + 1, 9)
    p.content(b"touched", 9, b"same")
    p.synced()
    t = p.token()
    # Большой файл впереди не задерживает обычные, но ссылка git ждёт свой объект.
    until(lambda: (node.dir / "r/code").exists())
    assert ((node.dir / "r/code").read_bytes(), (node.dir / "r/.git/ref").exists()) == (b"new", False)
    p.data(t, 0, b"1")
    p.end(t)
    until(lambda: (node.dir / "r/.git/ref").exists())
    assert (node.dir / "r/.git/ref").read_bytes() == b"new"
    assert (node.dir / "touched").stat().st_mtime_ns == 4_000_000_000 * SEC + 1
    assert node.archived() == []
    assert sorted(x.name for x in node.dir.iterdir()) == ["r", "touched"]

    (node.dir / "mine").write_bytes(b"here")
    while (got := p.next(CONTENT)[1])[10:16] != text(b"mine"):
        pass
    assert got[16:] == b"here"


def test_source_replaced_while_asked(node):
    node.start()
    p = Peer(node.port)
    body = os.urandom(200_000)
    p.file(b"log", len(body), 5 * SEC + 1, 9)
    t = p.token()
    p.data(t, 0, body)
    p.end(t)
    until(lambda: (node.dir / "log").exists())
    # log → log.1, и сразу новый log.
    p.entry(b"log", 0, 6 * SEC + 1, 10, DEAD)
    p.entry(b"log", 3, 6 * SEC + 1, 11)
    p.entry(b"log.1", len(body), 5 * SEC + 1, 9)
    p.content(b"log", 11, b"new")
    p.synced()
    p.end(p.token())
    until(lambda: (node.dir / "log.1").exists() and (node.dir / "log").stat().st_size == 3)
    assert (node.dir / "log.1").read_bytes() == body
    assert (node.dir / "log").read_bytes() == b"new"


@pytest.mark.parametrize("last_block", [False, True])
def test_source_edited_while_asked(node, last_block):
    node.start()
    p = Peer(node.port)
    block, old, mine, theirs = 128 << 10, *(os.urandom(200_000) for _ in range(3))
    p.file(b"f", len(old), 5 * SEC + 1, 9)
    t = p.token()
    p.data(t, 0, old)
    p.end(t)
    until(lambda: (node.dir / "f").exists())
    p.file(b"f", len(theirs), 4_000_000_000 * SEC + 1, 10)
    t = p.token()
    (node.dir / "f").write_bytes(mine)
    p.next(ENTRIES)
    # Ответ на хеши прежнего содержимого.
    if last_block:
        p.data(t, block, theirs[block:])
    p.end(t)
    t = p.token()
    p.data(t, 0, theirs[:block])
    p.data(t, block, theirs[block:])
    p.end(t)
    until(lambda: len(list(node.dir.glob("f*"))) == 2)
    assert (node.dir / "f").read_bytes() == theirs
    assert [x.read_bytes() for x in node.dir.glob("f.sync-conflict-*")] == [mine]


@pytest.mark.parametrize("state", [DEAD, LIVE])
def test_winner_is_announced_again(node, state):
    (node.dir / "f").write_bytes(b"mine")
    node.start()
    p = Peer(node.port)
    ours = p.next(ENTRIES)[1]
    # Пир отказался от нашей правки ради своей новее, но отдать её не успел: на её месте уже то, что слабее нашей.
    p.file(b"f", 200_001, time.time_ns() + 100 * SEC, 9)
    p.end(p.token(), 0)
    until(lambda: "need=1 " in node.ctl("status"))
    p.file(b"f", 1, 5 * SEC + 1, 10, state)
    seq = slice(-8 - len(text(b"f") + text(b"")), -len(text(b"f") + text(b"")))
    again = p.next(ENTRIES)[1]
    assert [ours[:seq.start], ours[seq.stop:]] == [again[:seq.start], again[seq.stop:]]
    until(lambda: "need=0 " in node.ctl("status"), timeout=5)
    assert (node.dir / "f").read_bytes() == b"mine"


def test_client_that_leaves_early(node):
    # Ответ больше буфера сокета, иначе запись удалась бы и без читателя.
    for i in range(3000):
        (node.dir / f"{i:0240}").touch()
    node.start()
    with socket.socket(socket.AF_UNIX) as s:
        s.connect(str(node.state / "sock"))
        s.sendall(b"list work\n")
    until(lambda: node.ctl("status"), "ответ")


def test_interrupted_command(node):
    node.start()
    pid = node.proc.pid
    state = lambda: Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0]
    before = len(os.listdir(f"/proc/{pid}/fd"))
    with socket.socket(socket.AF_UNIX) as s:
        s.connect(str(node.state / "sock"))
        until(lambda: len(os.listdir(f"/proc/{pid}/fd")) > before and state() == "S", "чтение команды")
        # Ожидание с тайм-аутом такая остановка обрывает с EINTR.
        node.proc.send_signal(signal.SIGSTOP)
        until(lambda: state() == "T")
        node.proc.send_signal(signal.SIGCONT)
        s.sendall(b"status\n")
        assert s.recv(5) == b"peer="
