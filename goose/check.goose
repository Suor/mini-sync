// Что начнёт и что перестанет синхронизироваться с новой настройкой.
import std;
import os;
import sys;
import rules;
import config;
import scan;

struct At { rules: Rules, gate: i64 }
// Общий для всей рекурсии: у каждого уровня свой хвост. Путь от корня папки лежит в path.
var listing: u8[>..];

fn step_to(at: At, dir: bool) -> At { At { at.rules, step(at.rules, at.gate, path, dir) } }
fn list_here(root: const u8[:]) { list_dir(str(root, "/", path), listing); }
fn stat_here(root: const u8[:], m: Meta&) -> bool { ms_stat(-100, str(root, "/", path), m) >= 0 }

// Переходит к следующему имени; возвращает, где искать дальше.
fn next_name(base: i64, at: i64) -> i64 {
    let end = at + position(listing[at..], '\n');
    enter_path(base, listing[at..end]);
    return end + 1;
}

recursive fn total(root: const u8[:], at: At, files: i64&, size: u64&) {
    let base = path.len;
    let mark = listing.len;
    list_here(root);
    let end = listing.len;
    var i = mark;
    while i < end {
        i = next_name(base, i);
        var m = Meta { .. };
        if !stat_here(root, m) { continue; }
        let inner = step_to(at, m.kind == DIR);
        if inner.gate == SHUT { continue; }
        if m.kind == DIR {
            total(root, inner, files, size);
        } else {
            files += 1;
            size += m.size;
        }
    }
    path.resize(base);
    listing.resize(mark);
}

recursive fn walk(root: const u8[:], old: At, new: At, out: u8[>..]&, removed: bool&) {
    let base = path.len;
    let mark = listing.len;
    list_here(root);
    let end = listing.len;
    var i = mark;
    while i < end {
        i = next_name(base, i);
        var m = Meta { .. };
        if !stat_here(root, m) { continue; }
        let dir = m.kind == DIR;
        let was = step_to(old, dir);
        let now = step_to(new, dir);
        if (was.gate == SHUT) == (now.gate == SHUT) {
            if dir && now.gate != SHUT { walk(root, was, now, out, removed); }
            continue;
        }
        let gone = now.gate == SHUT;
        if gone { removed = true; }
        format(out, "    ", if gone { "- " } else { "+ " }, path);
        if dir {
            var files = 0;
            var size: u64 = 0;
            total(root, if gone { was } else { now }, files, size);
            format(out, "/  (files: ", files, ", MB: ", (size + 999999) / 1000000, ")");
        }
        out.push('\n');
    }
    path.resize(base);
    listing.resize(mark);
}

// Список old пуст, если действующей настройки ещё нет.
fn check(old: Folder[>..]&, new: Folder[>..]&) {
    var out: u8[>..] = [];
    var same = true;
    var removed = false;
    for &f in new {
        let k = find_index(old) { it.name == f.name };
        let was = if k < 0 { At { Rules { .. }, SHUT } } else { At { old[k].rules, OPEN } };
        var lines: u8[>..] = [];
        path.clear();
        walk(f.root, was, At { f.rules, OPEN }, lines, removed);
        if k >= 0 && lines.len == 0 { continue; }
        same = false;
        let note = if k >= 0 { "" } else if is_dir(f.root) { "  new" } else { "  new, no such directory here, it will be created" };
        format(out, show(f.name), note, "\n", lines);
    }
    for &f in old {
        let kept = find_index(new) { it.name == f.name };
        if kept >= 0 { continue; }
        same = false;
        removed = true;
        format(out, show(f.name), "  is not synced anymore\n");
    }
    if same { out.append("same files\n"); }
    if removed { out.append("What stops syncing stays on both machines.\n"); }
    write_stdout(out);
}
