#!/usr/bin/env python3
"""Run ncmu-replay and compare_models.py on altered synthetic snapshots.

usage: replay_cases.py NCMU_REPLAY BUILD_MODEL

Snapshots that contradict themselves must be rejected, legitimate oddities must
replay as build-model.py reads them, and compare_models.py must report the
differences put into a model. The model_schema module must be importable."""

import gzip
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

from make_snapshot import ANON, HUGE, MMAP, PAGE, RANGES, write_lines, write_snapshot, write_words

REPLAY, BUILD_MODEL = sys.argv[1:]
COMPARE = str(Path(__file__).resolve().parent / "compare_models.py")


def lines(snapshot, name):
    with gzip.open(snapshot / f"{name}.jsonl.gz", "rt", encoding="utf-8") as stream:
        return [json.loads(line) for line in stream]


def words(snapshot, name):
    with gzip.open(snapshot / f"{name}.bin.gz", "rb") as stream:
        data = stream.read()
    return list(struct.unpack(f"<{len(data) // 8}Q", data))


def pagemap(snapshot):
    """The index rows, each with its words."""
    payload = words(snapshot, "pagemap")
    return [(row, payload[row["offset"] // 8:][:row["entries"]]) for row in lines(snapshot, "pagemap")]


def write_pagemap(snapshot, mappings, keep_entries=False):
    index, payload = [], []
    for row, entries in mappings:
        row = dict(row, offset=8 * len(payload))
        if not keep_entries:
            row["entries"] = len(entries)
        index.append(row)
        payload.extend(entries)
    write_lines(snapshot, "pagemap", index)
    write_words(snapshot, "pagemap", payload)


HEADER = re.compile(r"^([0-9a-f]+)-([0-9a-f]+) .*$", re.M)


def first_mapping(snapshot):
    """The first process's smaps record and the text of its first mapping."""
    smaps = lines(snapshot, "smaps")
    record = next(row for row in smaps if row["text"])
    headers = list(HEADER.finditer(record["text"]))
    return smaps, record, record["text"][headers[0].start():headers[1].start()]


def change(snapshot, name, edit):
    rows = lines(snapshot, name)
    edit(rows)
    write_lines(snapshot, name, rows)


def meminfo(snapshot, edit):
    change(snapshot, "global", lambda rows: rows[0].update(text=edit(rows[0]["text"])))
    path = snapshot / "manifest.json"
    manifest = json.loads(path.read_text())
    before = manifest["sections"]["physical"]["before"]
    before["meminfo"] = edit(before["meminfo"])
    path.write_text(json.dumps(manifest))


def format_999(snapshot):
    path = snapshot / "manifest.json"
    path.write_text(json.dumps(dict(json.loads(path.read_text()), format=999)))


def end_moved(snapshot):
    change(snapshot, "pagemap", lambda rows: rows[0].update(end=rows[0]["end"] + PAGE))


def end_zero(snapshot):
    change(snapshot, "pagemap", lambda rows: rows[0].update(end=0))


def too_many_entries(snapshot):
    mappings = pagemap(snapshot)
    mappings[0][1].append(0)
    write_pagemap(snapshot, mappings)


def repeated_header(snapshot):
    smaps, record, block = first_mapping(snapshot)
    record["text"] += block.split("\n", 1)[0].split()[0] + " rw-p 00000000 00:00 0 [heap]\n"
    write_lines(snapshot, "smaps", smaps)


def repeated_pagemap(snapshot):
    mappings = pagemap(snapshot)
    write_pagemap(snapshot, mappings[:1] + mappings)


def no_percpu(snapshot):
    meminfo(snapshot, lambda text: re.sub(r"^Percpu:.*\n", "", text, flags=re.M))


def shared_start_and_short_reads(snapshot):
    """Two mappings that start at one address, one read of no entries and one
    cut short."""
    smaps, record, block = first_mapping(snapshot)
    mappings = pagemap(snapshot)
    row, entries = mappings[0]
    assert record["pid"] == row["pid"]
    end = row["end"] + PAGE
    header = block.split("\n", 1)[0]
    # The mapping there later is another one.
    name = "[heap]" if header.endswith("[stack]") else "[stack]"
    record["text"] += block.replace(header, f"{row['start']:x}-{end:x} rw-p 00000000 00:00 0 {name}", 1)
    write_lines(snapshot, "smaps", smaps)
    mappings.insert(1, (dict(row, end=end), entries + [0]))
    long = [i for i, (_, words_) in enumerate(mappings) if i > 1 and sum(map(bool, words_)) > 3]
    mappings[long[0]] = mappings[long[0]][0], []
    mappings[long[1]] = mappings[long[1]][0], mappings[long[1]][1][:3]
    write_pagemap(snapshot, mappings)


def rows_of_no_bytes(snapshot):
    """Pages and a swap slot with so many references that some observed ones
    get none of the bytes."""
    mappings = pagemap(snapshot)
    frames = []
    for start, end in ((1, 5000), (65536 - 700, 65536 + 900), (32 * 65536 - 400, 32 * 65536 + 600)):
        frames.extend(range(start, end))
    counts = words(snapshot, "kpagecount")
    observed = {entry & ((1 << 55) - 1) for _, entries in mappings for entry in entries if entry >> 63}
    for i, pfn in enumerate(frames):
        if pfn in observed and counts[i] and 10 < pfn % 5000 <= 904:
            counts[i] = 5000
    write_words(snapshot, "kpagecount", counts)

    # One reference of one process to slot 1, after 5000 of a process before it.
    slot = 1 << 62 | 1 << 5
    first = next(i for i, (_, entries) in enumerate(mappings) if entries)
    pid = mappings[first][0]["pid"]
    other = next(i for i, (row, entries) in enumerate(mappings) if entries and row["pid"] > pid)
    start = 0x7000_0000_0000
    end = start + 5000 * PAGE
    change(snapshot, "smaps", lambda rows: next(r for r in rows if r["pid"] == pid).update(
        text=next(r for r in rows if r["pid"] == pid)["text"]
        + f"{start:x}-{end:x} rw-p 00000000 00:00 0 \nRss: 0 kB\nSwap: 20000 kB\n"
        "Private_Hugetlb: 0 kB\nShared_Hugetlb: 0 kB\nVmFlags: rd wr\n"))
    mappings[other][1][0] = slot
    last = max(i for i, (row, _) in enumerate(mappings) if row["pid"] == pid)
    mappings.insert(last + 1, (dict(pid=pid, start=start, end=end), [slot] * 5000))
    write_pagemap(snapshot, mappings)


def special_entry(snapshot):
    mappings = pagemap(snapshot)
    entries = next(entries for _, entries in mappings if 0 in entries)
    entries[entries.index(0)] = 1 << 62 | 30 | 7 << 5
    write_pagemap(snapshot, mappings)


def remove_group_files(snapshot, *names):
    """A service below another is without some of its cgroup's files."""
    def edit(rows):
        files = next(row for row in rows if row["path"] == "/system.slice/web.service")["files"]
        for name in names:
            del files[name]
    change(snapshot, "cgroups", edit)


def no_swap_current(snapshot):
    remove_group_files(snapshot, "memory.swap.current")


def no_memory_stat(snapshot):
    remove_group_files(snapshot, "memory.stat")


def no_memory_stat_or_swap_current(snapshot):
    remove_group_files(snapshot, "memory.stat", "memory.swap.current")


def run(command):
    return subprocess.run(command, capture_output=True, text=True)


def altered(work, base, edit):
    snapshot = work / edit.__name__
    shutil.copytree(base, snapshot)
    edit(snapshot)
    return snapshot


def replay(snapshot):
    model = snapshot / "native.json.gz"
    return run([REPLAY, "--threshold=0", f"--refs={snapshot / 'refs.jsonl'}",
                str(snapshot), str(model)]), model


def models(snapshot):
    """Replay a snapshot and build its reference; returns both."""
    result, native = replay(snapshot)
    assert result.returncode == 0, result.stderr
    reference = snapshot / "reference.json.gz"
    built = run([sys.executable, "-B", BUILD_MODEL, "--threshold", "0", str(snapshot), str(reference)])
    assert built.returncode == 0, built.stderr
    return reference, native, result


def compare(snapshot, reference, native):
    return run([sys.executable, "-B", COMPARE, str(reference), str(native),
                "--refs", str(snapshot / "refs.jsonl")])


def expect(comparison, status, text=""):
    assert comparison.returncode == status and text in comparison.stdout, comparison.stdout + comparison.stderr


def edited_model(path, edit):
    with gzip.open(path, "rt", encoding="utf-8") as stream:
        model = json.load(stream)
    edit(model)
    result = path.with_name("edited.json.gz")
    with gzip.open(result, "wt", encoding="utf-8") as stream:
        json.dump(model, stream)
    return result


def block(model, source):
    return next(b for b in model["blocks"] if b["source"] == source)


def paths(model, hierarchy):
    """The path of each value of a dimension."""
    tree = next(tree for dimension in model["dimensions"] for tree in dimension["hierarchies"]
                if tree["id"] == hierarchy)
    sys.path.append(str(Path(BUILD_MODEL).parent))
    from model_schema import hierarchy_node, hierarchy_paths
    names = {node: path for path, node in hierarchy_paths(tree).items()}
    return lambda value: names[hierarchy_node(tree, value)]


def type_names(model):
    """The top-level name of each type value."""
    path = paths(model, "type")
    return lambda value: path(value)[0]


def more_unexplained(model):
    """An excluded row grows, and its block's totals with it."""
    measured = block(model, "Measured")
    factor = measured["factors"][0]
    name = type_names(model)
    row = next(i for i, value in enumerate(factor["columns"][0]) if name(value) == "Unexplained")
    for i, account in enumerate(("fair", "represented")):
        factor[account][row] += PAGE
        measured["totals"][i] += PAGE


def byte_to_swap_remainder(model):
    """One fair byte moves from a process's swap to the swap no process has."""
    factor = block(model, "Logical swap")["factors"][0]
    process = factor["dimensions"].index("process")
    path = paths(model, "process")
    unknown = [path(value) == ("<unknown>",) for value in factor["columns"][process]]
    factor["fair"][unknown.index(True)] += 1
    factor["fair"][unknown.index(False)] -= 1


def numbered_name(model):
    """A file gets the number that sets equal names apart."""
    tree = next(tree for dimension in model["dimensions"] for tree in dimension["hierarchies"]
                if tree["id"] == "file")
    node = next(i for i, name in enumerate(tree["name"]) if re.search(r" \[\d+:\d+\]$", name))
    tree["name"][node] += " //2"


def drop_huge_row(snapshot):
    """One row of mapped huge pages goes missing from the sidecar."""
    path = snapshot / "refs.jsonl"
    rows = path.read_text().splitlines(True)
    rows.remove(next(row for row in rows if '"huge"' in row and json.loads(row)["represented"]))
    path.write_text("".join(rows))


def byte_to_huge_row(model):
    """One represented byte moves from unexplained memory into a cached row of a
    file that processes map with huge pages, which leaves the totals as they
    are."""
    measured = block(model, "Measured")
    factor = measured["factors"][0]
    top = type_names(model)
    types = factor["columns"][factor["dimensions"].index("type")]
    file = paths(model, "file")
    files = factor["columns"][factor["dimensions"].index("file")]
    target = next(i for i, value in enumerate(types)
                  if top(value) == "Cached files" and file(files[i])[-1].startswith("shared "))
    source = next(i for i, value in enumerate(types) if top(value) == "Unexplained")
    factor["represented"][target] += 1
    factor["represented"][source] -= 1


def only_unmapped_cache(snapshot):
    """Disk cache of which no process maps anything."""
    flags = words(snapshot, "kpageflags")
    write_words(snapshot, "kpageflags",
                [flag if flag & (ANON | HUGE) else flag & ~MMAP for flag in flags])
    anonymous = {pfn for pfn, flag in zip((pfn for r in RANGES for pfn in range(*r)), flags)
                 if flag & ANON}
    write_words(snapshot, "kpagecount",
                [count if flag & (ANON | HUGE) else 0
                 for count, flag in zip(words(snapshot, "kpagecount"), flags)])
    write_pagemap(snapshot, [
        (row, [entry if not entry >> 63 or entry & ((1 << 55) - 1) in anonymous else 0
               for entry in entries])
        for row, entries in pagemap(snapshot)])


def main():
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory)
        base = work / "base"
        base.mkdir()
        write_snapshot(base)

        for edit, message in (
                (format_999, "Unsupported capture format"),
                (end_moved, "Pagemap of an unknown mapping"),
                (end_zero, "Pagemap of an unknown mapping"),
                (too_many_entries, "More pagemap entries than the mapping has pages"),
                (repeated_header, "Repeated mapping of one address range"),
                (repeated_pagemap, "Repeated pagemap of one address range"),
                (no_percpu, "Missing counter Percpu")):
            result, model = replay(altered(work, base, edit))
            assert result.returncode and message in result.stderr, (edit.__name__, result.stderr)
            assert not model.exists(), edit.__name__

        for edit in (shared_start_and_short_reads, rows_of_no_bytes, no_swap_current,
                     no_memory_stat, no_memory_stat_or_swap_current):
            snapshot = altered(work, base, edit)
            reference, native, result = models(snapshot)
            expect(compare(snapshot, reference, native), 0)
            if edit is shared_start_and_short_reads:
                assert "Short pagemap reads: 2\n" in result.stderr, result.stderr

        reference, native, _ = models(base)
        expect(compare(base, reference, native), 0)
        numbered = run([sys.executable, "-B", COMPARE, str(reference),
                        str(edited_model(native, numbered_name)), "--by-number",
                        "--refs", str(base / "refs.jsonl")])
        expect(numbered, 0)
        expect(compare(base, reference, edited_model(native, more_unexplained)), 1,
               "totals of Measured differ")
        expect(compare(base, reference, edited_model(native, byte_to_swap_remainder)), 1,
               "1 over the bound, by at most 1")

        expect(compare(base, edited_model(reference, byte_to_huge_row), native), 1, "huge pages, ")
        rows = (base / "refs.jsonl").read_text()
        drop_huge_row(base)
        # What the reference holds for it is then left as a difference.
        expect(compare(base, reference, native), 1)
        (base / "refs.jsonl").write_text(rows)
        # Huge pages of a process of which the reference has no row at all.
        row = dict(huge=True, swap=False, type=["Kernel", "Huge page pool"], unit=["nowhere"],
                   process=["nobody"], file=["<none>"], state="<n/a>", refs=1, fair=PAGE,
                   represented=PAGE, mapped=None)
        (base / "refs.jsonl").write_text(rows + json.dumps(row) + "\n")
        expect(compare(base, reference, native), 1, "huge pages, not covered: 4,096 fair")
        (base / "refs.jsonl").write_text(rows)

        above = run([REPLAY, f"--refs={base / 'refs.jsonl'}", str(base), str(base / "collapsed.json.gz")])
        assert above.returncode == 0, above.stderr
        refused = compare(base, reference, native)
        assert refused.returncode and "compare at threshold 0" in refused.stderr, refused.stderr

        unmapped = work / "unmapped"
        unmapped.mkdir()
        write_snapshot(unmapped, mapped_huge=False)
        only_unmapped_cache(unmapped)
        reference, native, _ = models(unmapped)
        expect(compare(unmapped, reference, native), 0)

        snapshot = altered(work, base, special_entry)
        reference, native, _ = models(snapshot)
        expect(compare(snapshot, reference, native), 1,
               "special swap entries, counted as slots by the reference: 1 (4,096 bytes)")


if __name__ == "__main__":
    main()
