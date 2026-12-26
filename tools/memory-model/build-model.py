#!/usr/bin/env python3
"""Build a local ncmu mockup model from capture format 1 (x86-64)."""

import argparse
from collections import Counter, defaultdict
from datetime import timezone
import gzip
import json
import os
from pathlib import Path
import re
import resource
import sys
import time

import numpy as np

# Make the sibling module available when this script runs with python -I.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from model_schema import (
    DIMENSIONS, MODEL_FACTORS, RAM, SHMEM_TYPE, SWAP, Captured, Decorated, Generated, ancestor_at_top,
    captured, check_model, display_path, dump_model, factor_rows, generated, hierarchy,
    hierarchy_node, hierarchy_paths, intern_path, make_factor, normalize_source_json, parse_timestamp,
)


PAGE = 4096
THREAD_SIZE = 16 * 1024  # x86-64 kernel stack per thread, without KASAN.
CHUNK = 1 << 20
MASK = (1 << 55) - 1
FREE, ANON, CACHE, SHMEM, SLAB, TABLES, SWAPCACHE, OTHER = range(8)
KINDS = generated(
    "Free", "Process memory (anonymous)", "Cached files", SHMEM_TYPE,
    "Object caches (slab)", "Page tables", "Swap cache", "Unexplained",
)
ZSWAP = Generated("Zswap pool (holds compressed swap)")
# The vmallocinfo callers of copy_process(), which allocates thread stacks.
STACK_CALLERS = ("kernel_clone", "fork_idle", "create_io_thread", "vhost_task_create")
CACHED_STACKS = Generated("cached thread stacks")
CACHED_STACKS_NOTE = ("Stacks of exited threads, which the kernel keeps for reuse. "
                      "Stacks in use are counted as thread stacks.")
VMA = re.compile(
    r"^([0-9a-f]+)-([0-9a-f]+) ([^ \n]+) ([0-9a-f]+) ([0-9a-f]+):([0-9a-f]+) ([0-9]+)[ \t]*(.*)$",
    re.M,
)


def records(path, truncated=False):
    with gzip.open(path, "rb") as stream:
        try:
            for line in stream:
                if line.endswith(b"\n"):
                    yield normalize_source_json(json.loads(line.decode("utf-8")))
                elif not truncated:
                    raise ValueError(f"{path}: incomplete record")
        except EOFError:
            if not truncated:
                raise
            print(f"{path.name}: recovered complete lines before EOFError", file=sys.stderr)


def counters(text, scale=1):
    return {f[0].rstrip(":"): int(f[1]) * scale
            for line in text.splitlines() if (f := line.split())}


def merged_ranges(ranges):
    merged = []
    for start, end in sorted(ranges):
        if merged and start <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([start, end])
    return merged


def zone_ranges(zoneinfo, iomem):
    # Same zone parser and System RAM fallback as capture.py.
    ranges = []
    for section in re.split(r"^Node .*?, zone\s+\S+\s*$", zoneinfo, flags=re.M)[1:]:
        start = re.search(r"^\s*start_pfn:\s+(\d+)", section, re.M)
        span = re.search(r"^\s*spanned\s+(\d+)", section, re.M)
        present = re.search(r"^\s*present\s+(\d+)", section, re.M)
        if present and not int(present[1]):
            continue
        if span is None or (int(span[1]) and start is None):
            ranges.clear()
            break
        if int(span[1]):
            ranges.append((int(start[1]), int(start[1]) + int(span[1])))
    return merged_ranges(ranges or [
        (int(lo, 16) // PAGE, int(hi, 16) // PAGE + 1)
        for lo, hi in re.findall(r"^\s*([0-9a-f]+)-([0-9a-f]+) : System RAM$", iomem, re.M)
        if int(hi, 16)
    ])


def load_words(path, pfns):
    words = np.empty(pfns, dtype="<u8")
    view = memoryview(words).cast("B")
    with gzip.open(path, "rb") as stream:
        if stream.readinto(view) != len(view) or stream.read(1):
            raise ValueError(f"{path.name}: expected exactly {pfns:,} entries")
    return words


def flag(words, *bits):
    return (words & sum(1 << bit for bit in bits)) != 0


def classify(words):
    # LRU/active/reclaim/unevictable/mapped flags are positive evidence of
    # page-cache residency for non-anonymous, non-kernel pages.
    kind = np.full(words.size, OTHER, dtype=np.uint8)
    kind[flag(words, 5, 6, 11, 18)] = CACHE
    kind[(kind == CACHE) & flag(words, 14)] = SHMEM
    kind[flag(words, 12)] = ANON
    kind[flag(words, 13)] = SWAPCACHE
    kind[flag(words, 26)] = TABLES
    kind[flag(words, 7)] = SLAB
    kind[flag(words, 10)] = FREE
    return kind


def mount_field(field):
    return re.sub(r"\\(040|011|012|134)", lambda match: chr(int(match[1], 8)), field)


def mount_tables(text):
    mounts = {}
    tmpfs = set()
    for line in text.removesuffix("\n").split("\n"):
        left, right = line.split(" - ", 1)
        fields = left.split(" ")
        major, minor = map(int, fields[2].split(":"))
        dev = os.makedev(major, minor)
        path = mount_field(fields[4])
        typ, source, _ = right.split(" ", 2)
        source = mount_field(source)
        key = (typ, source) if typ == "btrfs" else (typ, dev)
        mounts.setdefault(key, []).append((path, dev))
        if typ in ("tmpfs", "devtmpfs", "ramfs"):
            tmpfs.add(dev)
    by_dev = {}
    by_path = {}
    for key, paths in mounts.items():
        representative = min((p for p, _ in paths), key=lambda p: (len(p), p))
        for path, dev in paths:
            by_dev[dev] = Captured(representative)
            by_path[path] = Captured(representative)
    return by_dev, by_path, tmpfs


def smaps_by_pid(directory):
    for row in records(directory / "smaps.jsonl.gz"):
        data = row["text"]
        headers = list(VMA.finditer(data))
        maps = {}
        for header, end in zip(headers, [m.start() for m in headers[1:]] + [len(data)]):
            lo, hi, perms, offset, major, minor, inode, path = header.groups()
            values = counters(data[header.end():end].split("VmFlags:", 1)[0], 1024)
            maps[int(lo, 16), int(hi, 16)] = (
                path, (os.makedev(int(major, 16), int(minor, 16)), int(inode)),
                values, perms, int(offset, 16),
            )
        yield row["pid"], maps


def read_pagemap(directory, ranges, observed, owners, charge, processes, unit_by_path):
    starts = np.array([a for a, _ in ranges], dtype=np.uint64)
    ends = np.array([b for _, b in ranges], dtype=np.uint64)
    skips = starts - np.array([0] + list(np.cumsum(ends - starts)[:-1]), dtype=np.uint64)
    map_rows = iter(smaps_by_pid(directory))
    pid, maps = next(map_rows)
    diagnostics = Counter()
    resident = []
    swaps = []
    group = None
    with gzip.open(directory / "pagemap.bin.gz", "rb") as stream:
        for index in records(directory / "pagemap.jsonl.gz"):
            size = index["entries"] * 8
            if index["offset"] != diagnostics["pagemap_bytes"]:
                raise ValueError("Noncontiguous pagemap index")
            diagnostics["pagemap_bytes"] += size
            if pid != index["pid"]:
                while pid != index["pid"]:
                    pid, maps = next(map_rows)
                group = None
            if group is None:
                group = unit_by_path.get(processes[pid]["unit"], -1)
            lo, hi = index["start"], index["end"]
            name, identity, smaps, perms, offset = maps[lo, hi]
            empty = smaps["Rss"] + smaps["Swap"] == 0
            huge = smaps["Private_Hugetlb"] + smaps["Shared_Hugetlb"] > 0
            if empty:
                diagnostics["zero_rss_swap_bytes"] += size
                if huge:
                    diagnostics["zero_rss_swap_hugetlb_bytes"] += size
            diagnostics["short_vma_bytes"] += (hi - lo) // PAGE * 8 - size
            physical_parts = []
            swap_vma = []
            while size:
                part = min(size, CHUNK * 8)
                data = stream.read(part)
                if len(data) != part:
                    raise ValueError("Short pagemap payload")
                size -= part
                words = np.frombuffer(data, dtype="<u8")
                live = words >> 63 != 0
                pfns = words[live] & MASK
                span = np.searchsorted(starts, pfns, side="right") - 1
                valid = (span >= 0) & (pfns < ends[span]) & (pfns != 0)
                diagnostics["masked_or_out_of_range_entries"] += int((~valid).sum())
                pfn = (pfns[valid] - skips[span[valid]]).astype(np.int64)
                if pfn.size:
                    np.add.at(observed, pfn, 1)
                    # A matching charge takes precedence over PID order.
                    rank = np.where(charge[pfn] == group, pid, pid | (1 << 31)).astype(np.uint32)
                    np.minimum.at(owners, pfn, rank)
                    physical_parts.append(pfn)
                swapped = words[(~live) & flag(words, 62)] & MASK
                # The highest swap type is reserved for PTE markers.
                marker = swapped & 31 == 31
                diagnostics["pte_marker_entries"] += int(marker.sum())
                if swapped.size and not marker.all():
                    swap_vma.append(swapped[~marker])
                if empty:
                    diagnostics["zero_rss_swap_present_entries"] += int(live.sum())
                    diagnostics["zero_rss_swap_swapped_entries"] += swapped.size
            if physical_parts:
                resident.append((pid, name, identity, lo, offset, smaps, np.concatenate(physical_parts)))
            if swap_vma:
                keys = np.concatenate(swap_vma)
                swaps.append((pid, name, identity, lo, smaps, keys))
        if stream.read(1):
            raise ValueError("Unindexed pagemap payload")
    if not resident:
        raise ValueError("No visible PFNs in pagemap")
    return resident, swaps, diagnostics


def distribute(weights, budget):
    """Integer allocation with exact total, using cumulative rounding."""
    total = sum(weights.values())
    if not total:
        return {}
    cumulative = previous = 0
    result = {}
    for key, value in weights.items():
        cumulative += value
        limit = cumulative * budget // total
        result[key] = limit - previous
        previous = limit
    return result


def capped(weights, budget):
    return distribute(weights, min(sum(weights.values()), budget))


def file_path(identity, name, mounts, *, smaps=False):
    dev, inode = identity
    mount = mounts.get(dev)
    if mount is None:
        mount = Generated(f"<device {os.major(dev)}:{os.minor(dev)}>", "remainder")
    if name.endswith(" (deleted)"):
        return mount, Generated("<deleted, still open>", "remainder"), Captured(name)
    if not name.startswith("/"):
        return mount, Captured(name) if name else Generated(f"<inode {inode}>", "remainder")
    if type(mount) is Captured and mount.text.startswith("/"):
        # smaps escapes newlines but leaves backslashes literal. Match in
        # that spelling and keep the tail, where \012 is ambiguous.
        prefix = mount.text.replace("\n", r"\012") if smaps else mount.text
        if prefix == "/" or name.startswith(prefix + "/"):
            name = name[len(prefix):]
    return (mount, *captured(*(part for part in name.split("/") if part)))


def load_processes(directory):
    processes = {}
    for row in records(directory / "processes.jsonl.gz"):
        pid = row["pid"]
        comm = row.get("comm", str(pid)).removesuffix("\n")
        argv0 = row.get("cmdline", "").partition("\0")[0]
        prefix = argv0.partition(": ")[0]
        if "/" not in prefix:
            argv0 = prefix
        program = os.path.basename(argv0) or comm
        # status is absent for a process that exited during capture. Kernel
        # threads have no VmPTE. VmPMD predates its inclusion in VmPTE.
        status = dict(re.findall(r"^(VmPTE|VmPMD|Threads):\s+(\d+)", row.get("status", ""), re.M))
        processes[pid] = dict(comm=comm, program=program, ppid=row.get("ppid", 0),
                              page_table_bytes=(int(status.get("VmPTE", 0)) + int(status.get("VmPMD", 0))) * 1024,
                              stack_bytes=int(status.get("Threads", 0)) * THREAD_SIZE,
                              uid=row.get("uid"),
                              unit=row.get("cgroup", "::").removesuffix("\n").split("::", 1)[-1],
                              rollup=row.get("smaps_rollup", ""))
    return processes


def process_paths(processes):
    programs = Counter(p["program"] for p in processes.values())
    names = {pid: Decorated(p["program"], f" ({pid})") for pid, p in processes.items()}

    def parents(pid):
        seen = set()
        path = []
        while pid in processes:
            if pid in seen:
                raise ValueError("Cycle in captured parent relationships")
            seen.add(pid)
            path.append(names[pid])
            pid = processes[pid]["ppid"]
        return tuple(reversed(path))

    return {
        pid: ((Decorated(p["program"], f' ×{programs[p["program"]]}'), names[pid]), parents(pid))
        for pid, p in processes.items()
    }


def load_files(directory, mounts, mount_paths, crawled):
    files = {}
    repeated = 0
    for row in records(directory / "files.jsonl.gz", truncated=True) if crawled else ():
        key = row["dev"], row["inode"]
        old = files.get(key)
        if old is not None:
            repeated += 1
        if old is None or (len(row["path"]), row["path"]) < (len(old["path"]), old["path"]):
            files[key] = row
    # Btrfs subvolume st_dev can differ from the containing mount's
    # device in mountinfo. Learn the filesystem from crawled host paths.
    for dev, inode in files:
        if dev not in mounts:
            path = files[dev, inode]["path"]
            while path not in mount_paths:
                path = os.path.dirname(path)
            mounts[dev] = mount_paths[path]
    paths = {key: file_path(key, row["path"], mounts) for key, row in files.items()}
    return files, paths, repeated


def unit_weights(groups, field, metric):
    inclusive = {row["path"]: metric(row["files"].get(field, "")) for row in groups}
    direct = inclusive.copy()
    for path, value in inclusive.items():
        if path != "/":
            parent = path.rpartition("/")[0] or "/"
            direct[parent] -= value
    return direct


def swap_device_weights(groups):
    # Subtract compressed bytes from the same ancestor that carries their
    # swap charge when an intermediate group has no swap counter.
    inclusive = {row["path"]: (int(files["memory.swap.current"]),
                              counters(files.get("memory.stat", "")).get("zswapped", 0))
                 for row in groups if "memory.swap.current" in (files := row["files"])}
    direct = {path: list(amounts) for path, amounts in inclusive.items()}
    for path, (charge, compressed) in inclusive.items():
        while path != "/":
            path = path.rpartition("/")[0] or "/"
            if path in direct:
                direct[path][0] -= charge
                direct[path][1] -= compressed
                break
    return {path: max(0, charge - max(0, compressed))
            for path, (charge, compressed) in direct.items()}


NONE = (Generated("<none>", "outside"),)
UNOWNED = (Generated("<not owned by a process>", "outside"),)
UNOWNED_NOTE = ("The kernel records no owning process for this memory: caches, per-CPU data and "
                "driver buffers serve the whole system. In <unknown> and <not attributed>, an owner "
                "exists but was not identified.")
UNKNOWN = (Generated("<unknown>", "remainder"),)
NA = (Generated("<n/a>", "outside"),)
ROOT = (Generated("<root>"),)
MISSING = (Generated("<cgroup ID missing>", "remainder"),)
CACHE_RESIDUAL = (Generated("<residual>"),)
SLAB_TYPE = generated("Kernel", "Object caches (slab)")
VMALLOC = generated("Kernel", "vmalloc areas")
DIMS = tuple(dim for dim, _ in DIMENSIONS)
STATES = (NA, generated("clean"), generated("dirty"), generated("writeback"))


def add(rows, key, fair, represented):
    if fair or represented:
        old_fair, old_represented = rows.get(key, (0, 0))
        rows[key] = old_fair + fair, old_represented + represented


def summarize(rows):
    return [len(rows), *[round(sum(v[i] for v in rows.values())) for i in range(2)]]


def fit(rows, budget, remainder):
    """Round aggregate weights, cap to each budget and fill any shortfall."""
    result = {}
    for i in range(2):
        cumulative = previous = 0
        weights = {}
        for key, values in rows.items():
            cumulative += values[i]
            rounded = round(cumulative)
            weights[key] = rounded - previous
            previous = rounded
        fitted = capped(weights, budget)
        for key, value in fitted.items():
            add(result, key, *((value, 0) if i == 0 else (0, value)))
        missing = budget - sum(fitted.values())
        add(result, remainder, *((missing, 0) if i == 0 else (0, missing)))
    return result


def scale_crawl(rows, budgets):
    result = {}
    for i, budget in enumerate(budgets):
        for key, value in distribute({key: n[i] for key, n in rows.items()}, budget).items():
            add(result, key, *((value, 0) if i == 0 else (0, value)))
    if not result:
        add(result, (generated("Cached files", "File data"), UNKNOWN), *budgets)
    return result


def pack(values, stride):
    return np.bincount(values, minlength=stride)


def vma_kind(name):
    if name == "[heap]":
        return Generated("heap")
    if name == "[stack]" or name.startswith("[stack:"):
        return Generated("stack")
    return Generated("other anonymous")


def snapshot(directory, threshold, stats, stage, crawled, reading):
    kinds = KINDS
    labels = [(name,) for name in kinds]
    labels[FREE] += generated("Buddy allocator")
    labels[CACHE] += generated("File data")
    labels[SWAPCACHE] = (kinds[ANON], Generated("Swap cache"))
    labels[SLAB] = SLAB_TYPE
    labels[TABLES] = generated("Kernel", "Page tables")
    file_types = {CACHE, SHMEM}
    eligible = {ANON, CACHE, SHMEM, SWAPCACHE, OTHER}
    globals_ = {r["path"]: r["text"] for r in records(directory / "global.jsonl.gz") if "text" in r}
    mem = counters(reading["meminfo"] if reading else globals_["/proc/meminfo"], 1024)
    zone = globals_["/proc/zoneinfo"]
    ranges = zone_ranges(zone, globals_["/proc/iomem"])
    pfns = sum(b - a for a, b in ranges)
    chunk = CHUNK
    groups = sorted(records(directory / "cgroups.jsonl.gz"), key=lambda r: r["inode"])
    unit_by_path = {r["path"]: i for i, r in enumerate(groups)}
    root = unit_by_path["/"]
    units = [ROOT if r["path"] == "/" else captured(*r["path"][1:].split("/")) for r in groups] + [MISSING]
    inodes = np.array([r["inode"] for r in groups], dtype=np.uint64)
    cell_count = len(units) * len(STATES)
    def cell_key(cell):
        unit, state = divmod(int(cell), len(STATES))
        return units[unit], STATES[state]

    mounts, mount_paths, tmpfs = mount_tables(globals_["/proc/self/mountinfo"])
    files, file_paths, repeats = load_files(directory, mounts, mount_paths, crawled)
    processes = load_processes(directory)
    procs = {pid: captured(str(pid)) for pid in processes}
    rss = Counter()
    swap_refs = Counter()
    vmas = {}
    mapped_paths = {}
    mapped_devices = {}

    def file_value(identity, name):
        if identity not in file_paths:
            # Files seen by the crawl already have paths from load_files().
            file_paths[identity] = file_path(identity, name, mounts, smaps=True)
        path = file_paths[identity]
        suffix = f" [{identity[0]}:{identity[1]}]"
        leaf = path[-1]
        leaf = Generated(leaf.name + suffix, leaf.role) if isinstance(leaf, Generated) else Decorated(leaf.text, suffix)
        return (*path[:-1], leaf)

    stage("metadata")
    flags = load_words(directory / "kpageflags.bin.gz", pfns)
    count = load_words(directory / "kpagecount.bin.gz", pfns).astype(np.uint32)
    raw_charge = load_words(directory / "kpagecgroup.bin.gz", pfns)
    charge = np.empty(pfns, dtype=np.int32)
    kind = np.empty(pfns, dtype=np.uint8)
    state = np.zeros(pfns, dtype=np.uint8)
    for start in range(0, pfns, chunk):
        s = slice(start, start + chunk)
        w, ids = flags[s], raw_charge[s]
        index = inodes.searchsorted(ids).clip(max=len(groups) - 1)
        index[inodes[index] != ids] = len(groups)
        index[ids == 0] = root
        charge[s] = index
        k = classify(w)
        anon_swap = (k == SWAPCACHE) & flag(w, 12) & (count[s] > 0)
        k[anon_swap] = ANON
        kind[s] = k
        is_file = (k == CACHE) | (k == SHMEM)
        state[s] = np.where(is_file, 1 + np.where(flag(w, 8), 2, flag(w, 4)), 0)
    del flags, raw_charge
    stage("physical_arrays")

    observed = np.zeros(pfns, dtype=np.uint32)
    owners = np.full(pfns, 2**32 - 1, dtype=np.uint32)
    resident, swaps, diag = read_pagemap(directory, ranges, observed, owners, charge, processes, unit_by_path)
    stage("pagemap")
    seen = np.zeros(pfns, dtype=bool)
    file_seen = np.zeros(pfns, dtype=bool)
    mapped_files = Counter()
    mapped_units = defaultdict(Counter)
    mapped_users = defaultdict(Counter)
    mapped = defaultdict(dict)
    rejected = Counter()
    for pid, name, identity, lo, offset, smaps, pfn in resident:
        rss[pid] += pfn.size * PAGE
        if pfn.size * PAGE >= threshold:
            vmas[f"{pid}:{lo:x}"] = {"path": name, "dev_inode": identity,
                                     "file_offset_bytes": offset, "smaps_bytes": smaps}
        # A file page no process mapped at the page scan is unmapped, whatever
        # pagemap saw of it earlier.
        pfn = pfn[(count[pfn] > 0) | ~np.isin(kind[pfn], (CACHE, SHMEM))]
        unique, first = np.unique(pfn, return_index=True)
        owned = (owners[unique] & 0x7fffffff == pid) & ~seen[unique]
        seen[unique[owned]] = True
        represented = np.zeros(pfn.size, dtype=bool)
        represented[first[owned]] = True
        share = PAGE / np.maximum(count[pfn], observed[pfn])
        pkind = kind[pfn]
        cells = charge[pfn] * len(STATES) + state[pfn]
        for k in np.unique(pkind):
            mask = pkind == k
            if k not in eligible:
                rejected[kinds[k].name] += int(mask.sum())
                continue
            typ = (kinds[ANON], vma_kind(name)) if k == ANON else labels[k]
            file = NONE
            if k in file_types:
                file = UNKNOWN
                if identity[1]:
                    file = file_value(identity, name)
                    device = f"{os.major(identity[0])}:{os.minor(identity[0])}"
                    mapped_paths[display_path(file)] = [device, identity[1], name]
                    mapped_devices[file[0].name] = device
                    fresh = unique[(kind[unique] == k) & ~file_seen[unique]]
                    file_seen[fresh] = True
                    mapped_files[k, identity] += fresh.size * PAGE
                    indices, counts = np.unique(charge[fresh], return_counts=True)
                    for index, pages in zip(indices.tolist(), counts.tolist()):
                        label = groups[index]["path"] if index < len(groups) else MISSING[0].name
                        mapped_units[identity][label] += pages * PAGE
                    mapped_users[identity][pid] += round(float(share[mask].sum()))
            local_cells, inverse = np.unique(cells[mask], return_inverse=True)
            fair = np.bincount(inverse, weights=share[mask])
            rep = np.bincount(inverse[represented[mask]], minlength=len(local_cells))
            for cell, fair_bytes, pages in zip(local_cells, fair.tolist(), rep.tolist()):
                unit, status = cell_key(cell)
                add(mapped[k], (typ, RAM, unit, procs[pid], file, status), fair_bytes, pages * PAGE)
    del resident, owners, seen, file_seen
    stage("mapped_aggregation")

    shape = (len(kinds), cell_count)
    physical = np.zeros(shape, dtype=np.int64)
    unmapped = np.zeros(shape, dtype=np.int64)
    unknown = np.zeros(shape, dtype=float)
    for start in range(0, pfns, chunk):
        s = slice(start, start + chunk)
        obs, later = observed[s], count[s]
        cells = kind[s].astype(np.int32) * cell_count + charge[s] * len(STATES) + state[s]
        physical += pack(cells, physical.size).reshape(shape)
        none = (later == 0) & ((obs == 0) | np.isin(kind[s], (CACHE, SHMEM)))
        unmapped += pack(cells[none], physical.size).reshape(shape)
        missing = later > obs
        unseen = PAGE * (1 - obs[missing] / later[missing])
        unknown += np.bincount(cells[missing], weights=unseen, minlength=physical.size).reshape(shape)
    del observed, count, charge, state, kind
    residual = defaultdict(dict)
    for k in sorted(eligible):
        typ = (kinds[ANON], Generated("other anonymous")) if k == ANON else labels[k]
        file = UNKNOWN if k in file_types else NONE
        for cell, n in enumerate(unmapped[k].tolist()):
            unit, status = cell_key(cell)
            add(residual[k], (typ, RAM, unit, NONE, file, status), n * PAGE, n * PAGE)
        for cell, n in enumerate(unknown[k].tolist()):
            unit, status = cell_key(cell)
            # If no references were seen, neither measure gets a process.
            # Otherwise represented bytes already belong to the chosen owner.
            add(residual[k], (typ, RAM, unit, UNKNOWN, file, status), n, 0)
    rep_by_cell = Counter()
    for k, rows in mapped.items():
        for (_, _, unit, _, _, status), (_, rep) in rows.items():
            rep_by_cell[k, unit, status] += rep
    for k in sorted(eligible):
        for cell, n in enumerate(physical[k].tolist()):
            unit, status = cell_key(cell)
            rep = n * PAGE - int(unmapped[k, cell]) * PAGE - rep_by_cell[k, unit, status]
            assert rep >= 0
            typ = (kinds[ANON], Generated("other anonymous")) if k == ANON else labels[k]
            add(residual[k], (typ, RAM, unit, UNKNOWN, UNKNOWN if k in file_types else NONE, status), 0, rep)
    # Free pages seen in pagemap have stale mapping evidence. Treat as free.
    for i, n in enumerate(physical[FREE].tolist()):
        unit, status = cell_key(i)
        add(residual[FREE], (labels[FREE], RAM, unit, NONE, NONE, status), n * PAGE, n * PAGE)
    cache_cells = {(key[2], key[5]) for key in residual[CACHE]}
    stats["physical"] = {
        "mapped": summarize({key: v for rows in mapped.values() for key, v in rows.items()}),
        "residual_used": summarize({key: v for k in eligible | {FREE} for key, v in residual[k].items()}),
        "residual_cells": len(cache_cells),
        "cache_residual": summarize(residual[CACHE]),
        "skipped_mapping_references": rejected,
        "pagemap_bytes": diag["pagemap_bytes"],
    }
    stage("residual")

    reserve = sum(map(int, re.findall(r"^\s*present\s+(\d+)", zone, re.M))) * PAGE - mem["MemTotal"]
    pcp = sum(map(int, re.findall(r"^\s*count:\s+(\d+)", zone, re.M))) * PAGE
    # Each kernel category's RAM budget and memory.stat key. Thread stacks are
    # vmalloc pages, so VmallocUsed includes KernelStack.
    kernel = {
        SLAB_TYPE: (mem["Slab"], "slab"), labels[TABLES]: (mem["PageTables"], "pagetables"),
        generated("Kernel", "VM guest / secondary page tables"): (mem.get("SecPageTables"), "sec_pagetables"),
        generated("Kernel", "Thread stacks"): (mem["KernelStack"], "kernel_stack"),
        generated("Kernel", "Per-CPU data"): (mem["Percpu"], "percpu"),
        VMALLOC: (mem["VmallocUsed"] - mem["KernelStack"], "vmalloc"),
        generated("Kernel", "Graphics driver (GPU)"): (mem.get("GPUActive"), "gpu"),
        generated("Kernel", "Huge page pool"): (mem.get("Hugetlb"), "hugetlb"),
    }
    # Absent where the kernel's version or configuration has no such figure.
    kernel = {typ: figure for typ, figure in kernel.items() if figure[0] is not None}
    zswap_pool = mem.get("Zswap", 0)
    # The page scan is one near-instant inventory, and the census and pagemap
    # join onto it. It sizes the classes it tells apart, and meminfo the rest.
    budgets = {k: int(physical[k].sum()) * PAGE for k in (FREE, ANON, CACHE, SHMEM, SWAPCACHE)}
    # meminfo's figure for a scanned class, to show how far the two disagree.
    claims = {FREE: ("MemFree", mem["MemFree"]), ANON: ("AnonPages", mem["AnonPages"]),
              CACHE: ("Cached + Buffers - Shmem", mem["Cached"] + mem["Buffers"] - mem["Shmem"]),
              SHMEM: ("Shmem", mem["Shmem"])}
    stats["scan_vs_meminfo"] = {
        kinds[k].name: dict(scan_bytes=budgets[k], meminfo_bytes=claimed, meminfo_fields=fields)
        for k, (fields, claimed) in claims.items()
    }
    extras = {
        (kinds[FREE], Generated("held by per-CPU lists")): pcp,
        generated("Reserved at boot"): reserve,
    }
    budgets[OTHER] = mem["MemTotal"] + reserve - (
        sum(budgets.values()) + sum(extras.values()) + zswap_pool + sum(n for n, _ in kernel.values()))
    if min(*budgets.values(), *extras.values(), zswap_pool, *(n for n, _ in kernel.values())) < 0:
        raise ValueError(f"Inconsistent RAM budgets: {budgets}, {extras}")
    main = {}
    cache_residual = {}
    stats["budget_fitting"] = {}
    for k, budget in budgets.items():
        combined = mapped[k].copy()
        for key, values in residual[k].items():
            if k == CACHE:
                key = (*key[:4], CACHE_RESIDUAL, key[5])
            add(combined, key, *values)
        raw = summarize(combined)
        assert raw[1:] == [int(physical[k].sum()) * PAGE] * 2, (k, raw)
        typ = (kinds[ANON], Generated("other anonymous")) if k == ANON else labels[k]
        remainder = (typ, RAM, UNKNOWN, UNKNOWN, UNKNOWN if k in file_types else NONE, NA)
        fitted = fit(combined, budget, remainder)
        stats["budget_fitting"][" / ".join(display_path(labels[k]))] = [raw, summarize(fitted)]
        if k == CACHE:
            for key, values in fitted.items():
                (cache_residual if key[4] == CACHE_RESIDUAL or key == remainder else main)[key] = values
        else:
            main.update(fitted)
    for typ, n in extras.items():
        add(main, (typ, RAM, NA, NONE, NONE, NA), n, n)

    def unit_marginal(weights, typ, location, budget, process=NONE):
        rows = {}
        for path, n in weights.items():
            if n > 0:
                add(rows, (typ, location, units[unit_by_path[path]], process, NONE, NA), n, n)
        fitted = fit(rows, budget, (typ, location, UNKNOWN, process, NONE, NA))
        return fitted, [summarize(rows), summarize(fitted), sum(n for n in weights.values() if n < 0)]

    # A task is charged to its nearest cgroup with a memory controller.
    def charged_unit(path):
        while path not in unit_by_path or "memory.stat" not in groups[unit_by_path[path]]["files"]:
            path = os.path.dirname(path)
        return units[unit_by_path[path]]

    def by_process(rows, field):
        """Split each unit's bytes among its processes, leaving the rest unknown."""
        claims = defaultdict(dict)
        for pid, process in processes.items():
            if process[field]:
                claims[charged_unit(process["unit"])][procs[pid]] = process[field]
        result = {}
        for (typ, location, unit, _, file, status), (size, _) in rows.items():
            shares = capped(claims.get(unit, {}), size)
            for process, n in shares.items():
                add(result, (typ, location, unit, process, file, status), n, n)
            rest = size - sum(shares.values())
            add(result, (typ, location, unit, UNKNOWN, file, status), rest, rest)
        return result

    per_process = {labels[TABLES]: "page_table_bytes", generated("Kernel", "Thread stacks"): "stack_bytes"}
    kernel_units = {}
    stats["kernel_unit_marginals"] = {}
    for typ, (budget, stat_key) in kernel.items():
        weights = unit_weights(groups, "memory.stat", lambda s: counters(s).get(stat_key, 0))
        fitted, sizes = unit_marginal(weights, typ, RAM, budget, UNOWNED)
        stats["kernel_unit_marginals"][typ[-1].name] = sizes
        if typ in per_process:
            fitted = by_process(fitted, per_process[typ])
        (kernel_units if typ in (SLAB_TYPE, VMALLOC) else main).update(fitted)

    zswap = (ZSWAP,)
    weights = unit_weights(groups, "memory.zswap.current", lambda s: int(s or 0))
    fitted, stats["zswap_ram_units"] = unit_marginal(weights, zswap, RAM, zswap_pool)
    main.update(fitted)
    slab = {}
    for line in globals_["/proc/slabinfo"].removesuffix("\n").split("\n")[2:]:
        f = [field for field in line.split(" ") if field]
        slab[Captured(f[0])] = int(f[5]) * int(f[14]) * PAGE
    vmalloc = Counter()
    for line in globals_["/proc/vmallocinfo"].split("\n"):
        if pages := re.search(r"(?:^| )pages=([0-9]+)(?= |$)", line):
            fields = [field for field in line.split(" ") if field]
            vmalloc[Captured(fields[2].split("+", 1)[0])] += int(pages[1]) * PAGE
    # Stacks in use are thread stacks. The other stack areas are cached ones.
    stacks = sum(vmalloc.pop(Captured(caller), 0) for caller in STACK_CALLERS)
    if stacks < mem["KernelStack"]:
        raise ValueError(f"vmallocinfo lists {stacks:,} bytes of thread stacks, "
                         f"less than KernelStack ({mem['KernelStack']:,} bytes)")
    vmalloc[CACHED_STACKS] = stacks - mem["KernelStack"]
    stats["kernel_details"] = {}
    for typ, detail in ((SLAB_TYPE, slab), (VMALLOC, vmalloc)):
        rows = {((*typ, leaf), RAM, UNKNOWN, NONE, NONE, NA): (n, n) for leaf, n in detail.items() if n}
        fitted = fit(rows, kernel[typ][0], ((*typ, *UNKNOWN), RAM, UNKNOWN, NONE, NONE, NA))
        stats["kernel_details"][typ[-1].name] = [summarize(rows), summarize(fitted)]
        main.update(fitted)

    swap_type = generated("Logical swap")
    swap_total = mem["SwapTotal"] - mem["SwapFree"]
    swap_rows = {}
    entries = np.concatenate([r[-1] for r in swaps]) if swaps else np.empty(0, dtype=np.uint64)
    keys, uses = np.unique(entries, return_counts=True)
    swap_seen = np.zeros(len(keys), dtype=bool)
    for pid, _, _, _, _, entries in sorted(swaps, key=lambda r: r[0]):
        swap_refs[pid] += entries.size * PAGE
        index = keys.searchsorted(entries)
        distinct = np.unique(index)
        owned = np.count_nonzero(~swap_seen[distinct])
        swap_seen[distinct] = True
        add(swap_rows, (swap_type, SWAP, UNKNOWN, procs[pid], UNKNOWN, NA),
            float((PAGE / uses[index]).sum()), owned * PAGE)
    stats["swap_process"] = [summarize(swap_rows)]
    fitted = fit(swap_rows, swap_total, (swap_type, SWAP, UNKNOWN, UNKNOWN, UNKNOWN, NA))
    stats["swap_process"].append(summarize(fitted))
    main.update(fitted)
    logical = unit_weights(groups, "memory.stat", lambda s: counters(s).get("zswapped", 0))
    device = swap_device_weights(groups)
    swap_units = {}
    stats["swap_unit_marginals"] = {}
    zswapped = mem.get("Zswapped", 0)
    for leaf, weights, budget in (("Compressed in RAM", logical, zswapped),
                                  ("On swap device", device, swap_total - zswapped)):
        fitted, sizes = unit_marginal(weights, (swap_type[0], Generated(leaf)), SWAP, budget)
        stats["swap_unit_marginals"][leaf] = sizes
        swap_units.update(fitted)
    assert [a + b for a, b in zip(summarize(main)[1:], summarize(cache_residual)[1:])] == [mem["MemTotal"] + reserve + swap_total] * 2
    stage("fitted_and_swap")

    crawl = {}
    positive = Counter()
    for identity, row in files.items():
        if row["cache"]:
            k = SHMEM if identity[0] in tmpfs else CACHE
            positive[kinds[k].name] += 1
            n = row["cache"] * PAGE - mapped_files[k, identity]
            add(crawl, (labels[k], RAM, UNKNOWN, UNKNOWN, file_value(identity, row["path"]), NA),
                max(0, n), max(0, n))
    stats["crawl_positive_deduped"] = positive
    stats["crawl_duplicate_records"] = repeats
    file_metadata = {}
    for k in sorted(file_types):
        identities = {key for key, row in files.items() if row["cache"] and
                      (key[0] in tmpfs) == (k == SHMEM)}
        identities.update(identity for kind_, identity in mapped_files if kind_ == k)
        weights = {key: max(files.get(key, {}).get("cache", 0) * PAGE, mapped_files[k, key])
                   for key in sorted(identities)}
        for key, size in capped(weights, budgets[k]).items():
            if size < threshold or not size:
                continue
            row = files.get(key)
            meta = file_metadata.setdefault(f"{key[0]}:{key[1]}", {
                "path": list(display_path(file_paths[key])),
                "source_path": row["path"] if row else None,
                "cachestat_pages": {field: row.get(field, 0) for field in
                                    ("cache", "dirty", "writeback", "evicted", "recently_evicted")}
                if row else None,
                "mapped_charges_bytes": dict(mapped_units[key]),
                "mapped_process_fair_bytes": dict(mapped_users[key]),
            })
            meta[kinds[k].name] = size
    by_source = {meta["source_path"]: meta for meta in file_metadata.values() if meta["source_path"]}
    for fd in records(directory / "fds.jsonl.gz"):
        if fd.get("target") in by_source:
            by_source[fd["target"]].setdefault("open_fds_by_path", []).append([fd["pid"], fd["fd"]])
    stats.update({
        "ram_budget_bytes": mem["MemTotal"] + reserve,
        "swap_budget_bytes": swap_total,
        "files": file_metadata,
        "groups": {r["path"]: {"inode": r["inode"], "counters": r["files"]} for r in groups},
        "resident_vmas": vmas,
    })
    stats["mapped_paths"] = mapped_paths
    stats["mapped_devices"] = mapped_devices
    for pid, process in processes.items():
        del process["rollup"], process["page_table_bytes"], process["stack_bytes"]
        process.update(rss_bytes=rss[pid], swap_ref_bytes=swap_refs[pid])
    return {"processes": processes, "main": main, "cache_residual": cache_residual, "kernel_units_overlap": kernel_units, "swap_units_overlap": swap_units,
            "crawl_overlap": crawl}


def project(rows, dimensions):
    result = {}
    indices = [DIMS.index(dim) for dim in dimensions]
    for key, amounts in rows.items():
        add(result, tuple(key[i] for i in indices), *amounts)
    return dimensions, result


def make_blocks(tables):
    main = tables["main"]
    cache = tables["cache_residual"]
    units = tables["kernel_units_overlap"]
    logical = generated("Logical swap")

    def take(prefix):
        selected = {key: values for key, values in main.items() if key[0][:len(prefix)] == prefix}
        for key in selected:
            del main[key]
        return selected

    slab = take(SLAB_TYPE)
    vmalloc = take(VMALLOC)
    swap = take(logical)
    placement = {
        (key[0], (*SWAP, key[0][-1]), *key[2:]): amounts
        for key, amounts in tables["swap_units_overlap"].items()
    }
    cache_a, cache_b = MODEL_FACTORS["Unmapped disk cache"]
    cache_detail = project(
        {key: values for key, values in tables["crawl_overlap"].items() if key[0][0] == KINDS[CACHE]},
        cache_b,
    )[1]
    cache_detail = scale_crawl(cache_detail, summarize(cache)[1:])
    return [
        ("Measured", [(DIMS, main)]),
        ("Unmapped disk cache", [project(cache, cache_a), (cache_b, cache_detail)]),
        ("Slab", [project({k: v for k, v in units.items() if k[0] == SLAB_TYPE}, cache_a),
                  project(slab, cache_b)]),
        ("vmalloc", [project({k: v for k, v in units.items() if k[0] == VMALLOC}, MODEL_FACTORS["vmalloc"][0]),
                     project(vmalloc, ("type",))]),
        ("Logical swap", [project(swap, MODEL_FACTORS["Logical swap"][0]),
                          project(placement, MODEL_FACTORS["Logical swap"][1])]),
    ]


def prune(blocks, paths, threshold):
    """Return column replacements tagged with each hierarchy's bucket count."""
    amounts = {dim: defaultdict(Counter) for dim in ("type", "file", "process")}
    for _, factors in blocks:
        for dimensions, rows in factors:
            for i, dim in enumerate(dimensions):
                if dim in amounts:
                    for key, (fair, represented) in rows.items():
                        amounts[dim][key[i]].update(fair=fair, represented=represented)
    replacement = {}
    for dim, totals in amounts.items():
        hierarchies = paths[dim]
        ancestry = [
            {path[:i] for value in totals for path in (by_value.get(value, value),)
             for i in range(len(path))} | {path[:-1] for path in by_value.values()}
            for by_value in hierarchies.values()
        ]
        small = []
        groups = {name: Counter() for name in hierarchies}
        for value, sizes in totals.items():
            value_paths = [by_value.get(value, value) for by_value in hierarchies.values()]
            if (max(sizes.values()) >= threshold or type(value[-1]) is Generated
                or any(path in parents for path, parents in zip(value_paths, ancestry))
                or (dim == "type" and (len(value) != 3 or value[:2] != VMALLOC))):
                continue
            small.append((value, value_paths))
            for name, path in zip(hierarchies, value_paths):
                groups[name][path[:-1]] += 1
        buckets = replacement[dim] = {}
        for value, value_paths in small:
            bucket_paths = []
            for name, path in zip(hierarchies, value_paths):
                count = groups[name][path[:-1]]
                label = {"file": "files", "process": "PIDs", "type": "entries"}[dim]
                part = Generated(f"<{count} smaller {label}>", "pruned", count)
                bucket_paths.append((*path[:-1], part))
            buckets[value] = tuple(bucket_paths) if dim == "process" else bucket_paths[0]
    return replacement


def scan_notes(comparison, time):
    """Explain each scanned class by what meminfo said about it."""
    def size(bytes_):
        return f"{bytes_ / 2 ** 30:,.1f} GiB"

    when = parse_timestamp(time).astimezone(timezone.utc)
    return {
        (name,): (f"Sized from the physical page scan: {size(row['scan_bytes'])}. /proc/meminfo at "
                  f"{when:%H:%M} UTC said {size(row['meminfo_bytes'])} ({row['meminfo_fields']}).")
        for name, row in comparison.items()
    }


def encode_blocks(blocks, processes, threshold, notes={}):
    names = process_paths(processes)
    paths = {dim: {dim: {}} for dim in ("type", "file")}
    paths["process"] = {
        "process": {captured(str(pid)): parent for pid, (_, parent) in names.items()},
        "program": {captured(str(pid)): program for pid, (program, _) in names.items()},
    }
    replacement = prune(blocks, paths, threshold)
    labels = dict(DIMENSIONS, program="Program")
    ids = ("type", "location", "unit", "process", "program", "file", "state")
    trees = {dim: hierarchy(dim, labels[dim], str(i), "<own memory>" if dim == "process" else "<direct>")
             for i, dim in enumerate(ids, 1)}
    nodes = {name: {} for name in trees}
    intern_path(trees["location"], nodes["location"], RAM)
    pids = {}
    for name in paths["process"]:
        trees[name]["leaf"] = []

    def node(name, path):
        return intern_path(trees[name], nodes[name], path)

    def column_value(dim, value):
        bucket = replacement.get(dim, {}).get(value)
        if dim != "process":
            return node(dim, bucket if bucket is not None else value)
        if value not in pids and bucket not in pids:
            resolved = bucket if bucket is not None else tuple(
                by_value.get(value, value) for by_value in paths[dim].values())
            pids[bucket if bucket is not None else value] = len(pids)
            for name, path in zip(paths[dim], resolved):
                trees[name]["leaf"].append(node(name, path))
        return pids[bucket if bucket is not None else value]

    dimensions = [
        dict(id=dim, label=labels[dim],
             hierarchies=[trees[name] for name in (("process", "program") if dim == "process" else (dim,))])
        for dim in DIMS
    ]
    encoded = []
    for source, factors in blocks:
        result = []
        for dims, rows in factors:
            combined = {}
            for key, values in rows.items():
                add(combined, tuple(column_value(d, v) for d, v in zip(dims, key)), *values)
            result.append(make_factor(dims, combined))
        encoded.append(dict(source=source, totals=summarize(factors[0][1])[1:], factors=result))
    for name in paths["process"]:
        if unowned := nodes[name].get((0, UNOWNED[0].name)):
            trees[name]["notes"] = {str(unowned[1]): UNOWNED_NOTE}
    type_nodes = hierarchy_paths(trees["type"])
    notes = notes | {display_path((*VMALLOC, CACHED_STACKS)): CACHED_STACKS_NOTE}
    if present := {str(type_nodes[path]): note for path, note in notes.items() if path in type_nodes}:
        trees["type"]["notes"] = present
    trees["type"]["hints"] = {str(type_nodes[display_path(path)]): hints for path, hints in (
        ((KINDS[CACHE], Generated("File data")), ["file", "unit"]),
        ((KINDS[CACHE], Generated("Btrfs metadata")), ["file"]),
        ((KINDS[SHMEM],), ["file", "unit"]),
        ((KINDS[ANON],), ["program", "unit"]),
        ((ZSWAP,), ["unit"]),
        (generated("Logical swap"), ["program", "unit"]),
        ((*SLAB_TYPE, Captured("dentry")), ["file"]),
    ) if display_path(path) in type_nodes}
    trees["type"]["kernel"] = {str(type_nodes[display_path(path)]): terms for path, terms in (
        (SLAB_TYPE, "meminfo Slab; /proc/slabinfo"),
        (VMALLOC, "meminfo VmallocUsed less KernelStack; /proc/vmallocinfo"),
    ) if display_path(path) in type_nodes}
    return dimensions, encoded


def build(directory, threshold, captured_at, crawled=True, reading=None):
    """``reading`` holds the meminfo taken nearest the page scan, where the capture has one."""
    diagnostics = {}
    last = time.monotonic()

    def stage(name):
        nonlocal last
        now = time.monotonic()
        print(f"{name}: {now - last:.3f}s", file=sys.stderr, flush=True)
        last = now

    tables = snapshot(directory, threshold, diagnostics, stage, crawled, reading)
    diagnostics["meminfo_read_at"] = reading["time"] if reading else captured_at
    dimensions, blocks = encode_blocks(make_blocks(tables), tables["processes"], threshold,
                                       scan_notes(diagnostics["scan_vs_meminfo"], diagnostics["meminfo_read_at"]))
    file_nodes = hierarchy_paths(next(d["hierarchies"][0] for d in dimensions if d["id"] == "file"))
    # The census merge renames mapped files by their filesystem and inode.
    diagnostics["mapped_paths"] = {str(file_nodes[path]): identity
                                   for path, identity in diagnostics["mapped_paths"].items() if path in file_nodes}
    location = next(d["hierarchies"][0] for d in dimensions if d["id"] == "location")
    totals = defaultdict(Counter)
    for block in blocks:
        factor = next(f for f in block["factors"] if "location" in f["dimensions"])
        i = factor["dimensions"].index("location")
        for key, fair, represented in factor_rows(factor):
            name = location["name"][ancestor_at_top(location, hierarchy_node(location, key[i]))]
            totals[name].update(fair=fair, represented=represented)
    for name, budget in (("RAM", diagnostics["ram_budget_bytes"]),
                         ("Swap", diagnostics["swap_budget_bytes"])):
        assert all(totals[name][account] == budget for account in ("fair", "represented"))
    model = dict(schema_version=3, captured_at=captured_at, provenance=[],
                 dimensions=dimensions, blocks=blocks, processes={str(pid): data for pid, data in tables["processes"].items()},
                 diagnostics=diagnostics)
    check_model(model)
    stage("blocks")
    return model


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--threshold", type=int, default=1024 * 1024, help="prune eligible values below this many bytes")
    parser.add_argument("--captured-at", help="ISO-8601 capture start for a snapshot without a manifest")
    args = parser.parse_args()
    manifest = args.snapshot / "manifest.json"
    try:
        if args.captured_at is not None:
            parse_timestamp(args.captured_at)
        crawled = True
        reading = None
        if manifest.exists():
            with manifest.open(encoding="utf-8") as stream:
                recorded = normalize_source_json(json.load(stream))
            captured_at = recorded.get("start")
            parse_timestamp(captured_at)
            # Only a capture run with --skip-crawl has no files.jsonl.gz.
            crawled = not recorded["sections"]["file_cache"]["skipped"]
            # Captures made before sections recorded their readings have only
            # the meminfo taken at the start.
            reading = recorded["sections"]["physical"].get("before")
        elif args.captured_at is not None:
            captured_at = args.captured_at
        else:
            parser.error("snapshot has no manifest.json; supply --captured-at")
    except ValueError as exc:
        parser.error(f"invalid capture start: {exc}")
    model = build(args.snapshot, args.threshold, captured_at, crawled, reading)
    start = time.monotonic()
    with gzip.open(args.output, "wt", encoding="utf-8", compresslevel=4) as stream:
        dump_model(model, stream)
    print(f"gzip export: {time.monotonic() - start:.3f}s, {args.output.stat().st_size:,} bytes, "
          f"peak {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss:,} KiB", file=sys.stderr)


if __name__ == "__main__":
    main()
