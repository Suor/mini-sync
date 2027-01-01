"""Случайные правки с двух сторон, пока процессы убивают: в конце всё совпадает и ничего своего не пропало."""
import os
import random
import shutil
import signal
import tempfile
from pathlib import Path

import pytest

EDITS = 400
SIZES = [0, 1, 3000, 131072, 131073, 500_000]


@pytest.fixture
def tmp_path():
    # Обычный tmp_path хранит последние прогоны, а здесь их сотни мегабайт.
    with tempfile.TemporaryDirectory(prefix="mini-sync-") as d:
        yield Path(d)


def written(path, side):
    # Часы у сторон общие: разные правки в один их такт иначе получат одно и то же время.
    t = path.stat().st_mtime_ns
    os.utime(path, ns=(t, t // 2 * 2 + (side == "b")))


def edit(r, top, side):
    top.mkdir(exist_ok=True)
    files = sorted(p for p in top.glob("d*/*") if p.is_file() and not p.name.startswith(".mini-sync."))
    path = top / f"d{r.randrange(6)}" / f"f{r.randrange(40)}"
    path.parent.mkdir(exist_ok=True)
    kind = "new" if len(files) < 5 else r.choices(["new", "patch", "delete", "rename", "rmtree", "chmod", "link"], [8, 4, 3, 2, 1, 1, 1])[0]
    if kind == "new":
        path.write_bytes(r.randbytes(r.choice(SIZES)))
        written(path, side)
    elif kind == "patch":
        path = r.choice(files)
        with path.open("r+b") as f:
            f.seek(r.choice([0, 1000, 200_000]))
            f.write(r.randbytes(r.choice([1, 5000])))
        written(path, side)
    elif kind == "delete":
        r.choice(files).unlink()
    elif kind == "rename":
        r.choice(files).rename(path)
    elif kind == "rmtree":
        # В общий каталог в этот миг может прийти файл с другой стороны.
        shutil.rmtree(path.parent, ignore_errors=True)
    elif kind == "chmod":
        r.choice(files).chmod(r.choice([0o600, 0o644, 0o755]))
    else:
        link = top / f"link{r.randrange(9)}"
        link.unlink(missing_ok=True)
        link.symlink_to(f"target{r.randrange(99)}")


@pytest.mark.parametrize("seed", range(2))
def test_random_edits_survive_kills(pair, seed):
    r = random.Random(seed)
    sides = {"a": pair.a, "b": pair.b}
    pair.start()
    for i in range(EDITS):
        who = r.choice("ab")
        node = sides[who]
        try:
            edit(r, node.dir / r.choice([who, who, who, "both"]), who)
        except FileNotFoundError:
            pass  # общее в этот миг убрала другая сторона
        if i % 40 == 39:
            node.stop(r.choice([signal.SIGKILL, signal.SIGTERM]))
            edit(r, node.dir / who, who)
            node.start()
        elif i % 100 == 50:
            pair.sync()

    mine = lambda node, who: {k: v for k, v in node.tree().items() if k.split("/")[0] == who}
    before = {who: mine(node, who) for who, node in sides.items()}
    pair.sync()
    assert {who: mine(node, who) for who, node in sides.items()} == before
    assert {"a": mine(pair.b, "a"), "b": mine(pair.a, "b")} == before
    assert [p for n in sides.values() for p in n.dir.rglob(".mini-sync.*")] == []
