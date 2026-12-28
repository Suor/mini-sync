#!/usr/bin/env python3
"""Клоны и изолированный Syncthing на одних данных: ./bench.py ИСТОЧНИК РАБОЧИЙ_КАТАЛОГ [rust goose c syncthing]

Источник копируется через reflink; обе стороны каждой пары — на этой машине, на одних и тех же ядрах.
"""
import json
import os
import random
import shutil
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path

from conftest import BIN, Pair, die_with_parent

TICK = os.sysconf("SC_CLK_TCK")
MISSING = 5000
CORES = {0, 1, 2, 3, 4, 5, 6, 7}


def family(pid):
    out = [pid]
    for p in out:
        for t in Path(f"/proc/{p}/task").glob("*/children"):
            out += map(int, t.read_text().split())
    return out


def cpu(node):
    total = 0
    for pid in family(node.proc.pid):
        f = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
        total += int(f[11]) + int(f[12])
    return total / TICK


def rss(node):
    total = 0
    for pid in family(node.proc.pid):
        total += int(next(l for l in open(f"/proc/{pid}/status") if l.startswith("VmRSS")).split()[1])
    return total / 1024


class Peak(threading.Thread):
    def __init__(self, nodes):
        super().__init__(daemon=True)
        self.nodes, self.max, self.on = nodes, [0] * len(nodes), True

    def run(self):
        while self.on:
            for i, n in enumerate(self.nodes):
                self.max[i] = max(self.max[i], rss(n))
            time.sleep(0.1)


class Syncthing:
    """Узел с тем же видом, что conftest.Node, и настройками, как на ноутбуках."""

    def __init__(self, home, gui, port):
        self.home, self.gui, self.port, self.proc = home, gui, port, None
        self.dir = home / "work"
        (self.dir / ".stfolder").mkdir(parents=True)
        subprocess.run(["syncthing", "generate", f"--home={home}/st"], check=True, capture_output=True)
        self.id = subprocess.check_output(["syncthing", "device-id", f"--home={home}/st"], text=True).strip()
        text = (home / "st/config.xml").read_text()
        self.key = text.split("<apikey>")[1].split("<")[0]

    def rest(self, method, path, body=None):
        req = urllib.request.Request(f"http://127.0.0.1:{self.gui}/rest{path}", method=method, headers={"X-API-Key": self.key},
                                     data=json.dumps(body).encode() if body is not None else None)
        data = urllib.request.urlopen(req).read()
        return json.loads(data) if data else None

    def configure(self, peer):
        self.launch()
        opts = self.rest("GET", "/config/options")
        opts.update(listenAddresses=[f"tcp://127.0.0.1:{self.port}"], globalAnnounceEnabled=False, localAnnounceEnabled=False,
                    relaysEnabled=False, natEnabled=False, urAccepted=-1, crashReportingEnabled=False, reconnectionIntervalS=5)
        self.rest("PUT", "/config/options", opts)
        dev = self.rest("GET", "/config/defaults/device")
        dev.update(deviceID=peer.id, addresses=[f"tcp://127.0.0.1:{peer.port}"])
        self.rest("PUT", f"/config/devices/{peer.id}", dev)
        f = self.rest("GET", "/config/defaults/folder")
        f.update(id="work", path=str(self.dir), devices=[{"deviceID": self.id}, {"deviceID": peer.id}])
        f["versioning"] = {"type": "staggered", "params": {"maxAge": str(30 * 86400)}, "cleanupIntervalS": 3600,
                           "fsPath": str(self.home / "versions"), "fsType": "basic"}
        self.rest("PUT", "/config/folders/work", f)
        self.stop()

    def launch(self):
        cmd = ["syncthing", "serve", "--no-browser", "--no-restart", "--no-upgrade", f"--home={self.home}/st", f"--gui-address=127.0.0.1:{self.gui}"]
        self.proc = subprocess.Popen(cmd, stdout=open(self.home / "log", "a"), stderr=subprocess.STDOUT, preexec_fn=die_with_parent)
        while True:
            try:
                return self.rest("GET", "/system/status")
            except OSError:
                time.sleep(0.05)

    def start(self):
        self.launch()

    def stop(self):
        self.proc.terminate()
        self.proc.wait()
        self.proc = None

    def status(self):
        return self.rest("GET", "/db/status?folder=work")

    def rescan(self):
        self.rest("POST", "/db/scan?folder=work")

    def has(self, files):
        s = self.status()
        return s["state"] == "idle" and s["needFiles"] == 0 and s["localFiles"] == files


def wait(cond, step=0.1):
    while not cond():
        time.sleep(step)


def rescan(self):
    self.ctl("rescan")
    self.ctl("status")


def has(self, files):
    return self.settled() and f" files={files} " in self.ctl("status")


def make(kind, tmp):
    if kind != "syncthing":
        p = Pair(tmp, (kind, kind))
        for n in (p.a, p.b):
            (n.dir / ".stignore").write_text("")
            type(n).rescan, type(n).has = rescan, has
        return p.a, p.b
    a, b = Syncthing(tmp / "a", 28384, 28400), Syncthing(tmp / "b", 28385, 28401)
    a.configure(b), b.configure(a)
    return a, b


def bench(kind, src, tmp):
    out = {}
    a, b = make(kind, tmp)
    subprocess.run(["cp", "-a", "--reflink=always", f"{src}/.", a.dir], check=True)
    files = [p for p in a.dir.rglob("*") if p.is_file() and p.name not in (".stignore", ".stfolder")]
    total = len(files)
    random.seed(1)
    # У получателя уже есть всё, кроме MISSING файлов: так выглядит подключение второго ноутбука.
    subprocess.run(["cp", "-a", "--reflink=always", f"{src}/.", b.dir], check=True)
    for p in random.sample(files, MISSING):
        (b.dir / p.relative_to(a.dir)).unlink()

    def step(name, act, done):
        c, t = [cpu(n) if n.proc else 0 for n in (a, b)], time.monotonic()
        act()
        wait(done)
        took = time.monotonic() - t
        out[name] = [took, *(cpu(n) - x if n.proc else 0 for n, x in zip((a, b), c))]
        print(f"{kind} {name}: {out[name][0]:.2f} с", file=sys.stderr, flush=True)

    try:
        step("первый индекс", a.start, lambda: a.has(total) if kind == "syncthing" else a.ctl("status"))
        step("первый синк", b.start, lambda: b.has(total))
        peak = Peak((a, b))
        peak.start()
        diff = subprocess.run(["rsync", "-nac", "--delete", "--out-format=%n", "--exclude=/.st*", f"{a.dir}/", f"{b.dir}/"],
                              capture_output=True, text=True).stdout.split("\n")
        assert [d for d in diff if d and not d.endswith("/")] == []
        time.sleep(3)
        step("покой 15 с", lambda: time.sleep(15), lambda: True)
        out["RSS в покое, МБ"] = [0, rss(a), rss(b)]
        step("полный рескан", a.rescan, lambda: True)

        def edit():
            for p in random.sample(files, 1000):
                p.chmod(0o644)
                with open(p, "ab") as f:
                    f.write(b"x")
        probe = files[7]
        step("1000 правок", edit, lambda: same(files, a, b) and b.has(total))
        times = []
        for i in range(3):
            t = time.monotonic()
            (a.dir / "probe").write_bytes(b"%d" % i)
            wait(lambda: (b.dir / "probe").exists() and (b.dir / "probe").read_bytes() == b"%d" % i, 0.01)
            times.append(time.monotonic() - t)
        out["задержка правки"] = [sorted(times)[1], 0, 0]
        big = a.dir / "big"
        step("файл 512 МБ", lambda: big.write_bytes(random.randbytes(1 << 20) * 512), lambda: b.has(total + 2))

        def poke():
            with open(big, "r+b") as f:
                f.seek(200 << 20)
                f.write(random.randbytes(1 << 20))
        step("1 МБ внутри него", poke, lambda: (b.dir / "big").stat().st_mtime_ns == big.stat().st_mtime_ns)
        peak.on = False
        out["RSS пик, МБ"] = [0, *peak.max]
        a.stop()
        step("повторный старт", a.start, lambda: a.has(total + 2) if kind == "syncthing" else a.ctl("status"))
    finally:
        for n in (a, b):
            if n.proc:
                n.stop()
    return out


def same(files, a, b):
    return all((b.dir / p.relative_to(a.dir)).stat().st_mtime_ns == p.stat().st_mtime_ns for p in files)


def main(src, work, kinds):
    os.sched_setaffinity(0, CORES)
    res = {}
    for kind in kinds:
        tmp = Path(work) / kind
        shutil.rmtree(tmp, ignore_errors=True)
        tmp.mkdir(parents=True)
        t = time.monotonic()
        res[kind] = bench(kind, src, tmp)
        shutil.rmtree(tmp)
        print(f"{kind}: {time.monotonic() - t:.0f} с, нагрузка {os.getloadavg()[0]:.1f}", file=sys.stderr)
    for name in res[kinds[0]]:
        print(f"{name:18}", " | ".join(f"{k}: {v[0]:6.2f} с, {v[1]:7.2f} / {v[2]:7.2f}" for k, v in ((k, res[k][name]) for k in kinds)))


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2], sys.argv[3:] or ["rust", "goose", "c", "syncthing"])
