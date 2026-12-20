#!/usr/bin/env python3
"""Build a local ncmu mockup model from capture format 1 (x86-64)."""

import argparse
from dataclasses import dataclass
from collections import Counter, defaultdict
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
from model_schema import check_amounts, check_generated_name, check_model, check_siblings, parse_timestamp


PAGE = 4096
PFNS = 67_498_495
CHUNK = 1 << 20
MASK = (1 << 55) - 1
FREE, ANON, CACHE, SHMEM, SLAB, TABLES, SWAPCACHE, OTHER = range(8)
KINDS = (
    "Free", "Process memory (anonymous)", "Cached files", "In-memory files (tmpfs, shm)",
    "Object caches (slab)", "Page tables", "Swap cache", "Unexplained",
)
KERNEL = "Kernel"
ZSWAP = "Compressed swap (zswap)"
RESERVED = "Reserved at boot"
HUGE = "Huge page pool"
FILE_CONTENTS = "File contents"
VMA = re.compile(
    r"^([0-9a-f]+)-([0-9a-f]+) (\S+) ([0-9a-f]+) ([0-9a-f]+):([0-9a-f]+) (\d+)[ \t]*(.*)$",
    re.M,
)


@dataclass(frozen=True)
class Generated:
    name: str
    role: str | None = None
    prune_exempt: bool = False

    def __post_init__(self):
        check_generated_name(self.name, self.role, (self.name,))


DIRECT_CHARGES = Generated("<direct charges>", prune_exempt=True)
OWN_MAPPINGS = Generated("<own mappings>", prune_exempt=True)
UNATTRIBUTED = Generated("<unattributed>", "remainder", prune_exempt=True)
MISSING = Generated("<not found by path>", "remainder", prune_exempt=True)
STACK = Generated("<not used by any process>", "outside", prune_exempt=True)
NOFILE = Generated("<not file memory>", "outside", prune_exempt=True)
MISSING_CGROUP = Generated("<cgroup ID missing>", "remainder", prune_exempt=True)


def records(path, truncated=False):
    with gzip.open(path, "rb") as stream:
        try:
            for line in stream:
                if line.endswith(b"\n"):
                    yield json.loads(line)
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


def load_words(path):
    words = np.empty(PFNS, dtype="<u8")
    view = memoryview(words).cast("B")
    with gzip.open(path, "rb") as stream:
        if stream.readinto(view) != len(view) or stream.read(1):
            raise ValueError(f"{path.name}: expected exactly {PFNS:,} entries")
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


def mount_tables(text):
    mounts = {}
    tmpfs = set()
    for line in text.splitlines():
        left, right = line.split(" - ", 1)
        fields = left.split()
        major, minor = map(int, fields[2].split(":"))
        dev = os.makedev(major, minor)
        path = re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), fields[4])
        typ, source, _ = right.split(maxsplit=2)
        key = (typ, source) if typ == "btrfs" else (typ, dev)
        mounts.setdefault(key, []).append((path, dev))
        if typ in ("tmpfs", "devtmpfs", "ramfs"):
            tmpfs.add(dev)
    by_dev = {}
    by_path = {}
    for key, paths in mounts.items():
        representative = min((p for p, _ in paths), key=lambda p: (len(p), p))
        for path, dev in paths:
            by_dev[dev] = representative
            by_path[path] = representative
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
                pfn = (pfns[valid] - skips[span[valid]]).astype(np.int32)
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


class Node:
    def __init__(self, row):
        self.row = row
        self.generated = isinstance(row, Generated)
        self.name = row.name if self.generated else row
        self.prune_exempt = self.generated and row.prune_exempt
        self.children = {}
        self.composition = Counter()
        self.rss = 0

    def add(self, path, kind, size, rss=0):
        self.composition[kind] += size
        self.rss += rss
        if path:
            part = path[0]
            child = self.children.get(part)
            if child is None:
                child = self.children[part] = Node(part)
            child.add(path[1:], kind, size, rss)

    @property
    def size(self):
        return sum(self.composition.values())

    def check_source(self, parent_path):
        path = (*parent_path, self.name)
        check_amounts({"bytes": self.size, "types": self.composition, "rss_bytes": self.rss}, path)
        check_siblings((child.name for child in self.children.values()), path)
        for child in self.children.values():
            child.check_source(path)

    def export(self, threshold, parent_path, *, count=None):
        path = (*parent_path, self.name)
        depth = len(parent_path) - 2
        result = {"name": self.name, "bytes": self.size, "types": dict(self.composition)}
        if self.generated:
            result["_generated"] = self.row.role
            if self.row.role not in (None, "normal"):
                result["role"] = self.row.role
        if count is not None:
            result["count"] = count
        if self.rss:
            result["rss_bytes"] = self.rss
        if self.children:
            children = sorted(self.children.values(), key=lambda child: (-child.size, child.name))
            pruned = []
            retained = []
            direct = self.composition.copy()
            direct_rss = self.rss
            for child in children:
                if depth >= 3 and not child.prune_exempt and (
                    child.size < threshold or len(retained) >= 160 or depth >= 18
                ):
                    pruned.append(child)
                else:
                    retained.append(child)
                direct.subtract(child.composition)
                direct_rss -= child.rss
            direct_size = direct.total()
            check_amounts({"bytes": direct_size, "types": direct, "rss_bytes": direct_rss}, path)
            synthesized = []
            if direct_size or direct_rss:
                own = Node(Generated("<direct attribution>"))
                own.composition = +direct
                own.rss = direct_rss
                synthesized.append((own, None))
            if pruned:
                count = len(pruned)
                other = Node(Generated(f"<{count} more under {self.name}>", "pruned"))
                for child in pruned:
                    other.composition.update(child.composition)
                    other.rss += child.rss
                synthesized.append((other, count))
            check_siblings([child.name for child in children]
                           + [child.name for child, _ in synthesized], path)
            output = [child.export(threshold, path) for child in retained]
            output.extend(child.export(threshold, path, count=count)
                          for child, count in synthesized)
            result["children"] = output
        return result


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


def install_type(tree, label, breakdown):
    for path, size in breakdown.items():
        tree.add((Generated(label, "normal"), *path), label, size)


def file_path(identity, name, mounts):
    dev, inode = identity
    mount = mounts.get(dev)
    if mount is None:
        mount = Generated(f"<device {os.major(dev)}:{os.minor(dev)}>", prune_exempt=True)
    if name.endswith(" (deleted)"):
        return mount, Generated("<deleted, still open>", prune_exempt=True), name
    if not name.startswith("/"):
        return mount, name or Generated(f"<inode {inode}>", prune_exempt=True)
    if isinstance(mount, str) and mount.startswith("/") and (
        mount == "/" or name.startswith(mount + "/")
    ):
        name = name[len(mount):]
    return (mount, *[part for part in name.split("/") if part])


def load_processes(directory):
    processes = {}
    for row in records(directory / "processes.jsonl.gz"):
        pid = row["pid"]
        comm = row.get("comm", str(pid)).strip()
        argv0 = row.get("cmdline", "").partition("\0")[0]
        prefix = argv0.partition(": ")[0]
        if "/" not in prefix:
            argv0 = prefix
        program = os.path.basename(argv0) or comm
        processes[pid] = dict(comm=comm, program=program, ppid=row.get("ppid", 0),
                              uid=row.get("uid"),
                              unit=row.get("cgroup", "::").strip().split("::", 1)[-1],
                              rollup=row.get("smaps_rollup", ""))
    return processes


def process_paths(processes):
    programs = Counter(p["program"] for p in processes.values())
    names = {pid: f'{p["program"]} ({pid})' for pid, p in processes.items()}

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
        pid: ((f'{p["program"]} ×{programs[p["program"]]}', names[pid]), parents(pid))
        for pid, p in processes.items()
    }


def load_files(directory, mounts, mount_paths):
    files = {}
    repeated = 0
    for row in records(directory / "files.jsonl.gz", truncated=True):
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


def unit_path(path):
    return tuple(path[1:].split("/")) if path != "/" else (Generated("<root cgroup>", prune_exempt=True),)


def first_level(trees):
    return {name: {n["name"]: n["bytes"] for n in tree.get("children", [])}
            for name, tree in trees.items()}


def build(directory, threshold, captured_at):
    timings = {}
    last = time.monotonic()

    def stage(name):
        nonlocal last
        now = time.monotonic()
        timings[name] = {"seconds": round(now - last, 3),
                         "peak_rss_kib": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss}
        print(name, timings[name], file=sys.stderr, flush=True)
        last = now

    global_rows = list(records(directory / "global.jsonl.gz"))
    globals_ = {r["path"]: r["text"] for r in global_rows if "text" in r}
    tmpfs_stats = [r for r in global_rows if "statvfs" in r]
    drm = {path: int(value) for path, value in globals_.items() if "/drm/" in path
           and re.search(r"/mem_info_.*_(total|used)$", path)}
    mem = counters(globals_["/proc/meminfo"], 1024)
    vmstat = counters(globals_["/proc/vmstat"])
    zone = globals_["/proc/zoneinfo"]
    ranges = zone_ranges(zone, globals_["/proc/iomem"])
    assert sum(b - a for a, b in ranges) == PFNS, ranges
    reserved = sum(map(int, re.findall(r"^\s*present\s+(\d+)", zone, re.M))) * PAGE - mem["MemTotal"]
    mounts, mount_paths, tmpfs = mount_tables(globals_["/proc/self/mountinfo"])
    groups = sorted(records(directory / "cgroups.jsonl.gz"), key=lambda row: row["inode"])
    group_count = len(groups)
    group_names = [r["path"] for r in groups] + [MISSING_CGROUP.name]
    unit_by_path = {r["path"]: i for i, r in enumerate(groups)}
    inodes = np.array([r["inode"] for r in groups], dtype=np.uint64)
    processes = load_processes(directory)
    paths = process_paths(processes)
    files, file_paths, repeats = load_files(directory, mounts, mount_paths)
    errors = Counter(r.get("operation", next(iter(r))) for r in
                     records(directory / "errors.jsonl.gz", truncated=True))
    stage("metadata_and_file_crawl")

    flags = load_words(directory / "kpageflags.bin.gz")
    count = load_words(directory / "kpagecount.bin.gz").astype(np.uint32)
    raw_charge = load_words(directory / "kpagecgroup.bin.gz")
    charge = np.empty(PFNS, dtype=np.int32)
    kind = np.empty(PFNS, dtype=np.uint8)
    dirty = np.empty(PFNS, dtype=bool)
    physical = np.zeros((len(KINDS), group_count + 1), dtype=np.int64)
    dirty_charged = np.zeros(group_count + 1, dtype=np.int64)
    evidence = Counter()
    for start in range(0, PFNS, CHUNK):
        s = slice(start, start + CHUNK)
        w = flags[s]
        ids = raw_charge[s]
        index = inodes.searchsorted(ids).clip(max=group_count - 1)
        index[inodes[index] != ids] = group_count
        index[ids == 0] = unit_by_path["/"]
        charge[s] = index
        k = classify(w)
        mapped_swapcache = (k == SWAPCACHE) & flag(w, 12) & (count[s] > 0)
        evidence["mapped_anon_swapcache_pages"] += int(mapped_swapcache.sum())
        k[mapped_swapcache] = ANON
        kind[s] = k
        dirty[s] = flag(w, 4, 8) & (k == CACHE)
        evidence["dirty_file_pages"] += int((flag(w, 4) & (k == CACHE)).sum())
        evidence["writeback_file_pages"] += int((flag(w, 8) & (k == CACHE)).sum())
        evidence["nopage_pages"] += int(flag(w, 20).sum())
        evidence["cache_pages_without_mapcount"] += int(((k == CACHE) & (count[s] == 0)).sum())
        evidence["cache_pages_without_charge"] += int(((k == CACHE) & (ids == 0)).sum())
        physical += np.bincount(k.astype(np.int32) * (group_count + 1) + index,
                                minlength=physical.size).reshape(physical.shape)
        dirty_charged += np.bincount(index[dirty[s]], minlength=group_count + 1)
    del flags, raw_charge
    stage("physical_arrays")

    observed = np.zeros(PFNS, dtype=np.uint32)
    owners = np.full(PFNS, (1 << 32) - 1, dtype=np.uint32)
    resident, swaps, diagnostics = read_pagemap(
        directory, ranges, observed, owners, charge, processes, unit_by_path)
    stage("pagemap_and_smaps")
    # Recover a unique first mapping per PFN (including same-PID aliases).
    represented_seen = np.zeros(PFNS, dtype=bool)
    file_seen = np.zeros(PFNS, dtype=bool)
    free_pcp = sum(map(int, re.findall(r"^\s*count:\s+(\d+)", zone, re.M))) * PAGE
    budgets = {
        KINDS[FREE]: mem["MemFree"] + free_pcp,
        KINDS[ANON]: mem["AnonPages"] + max(0, mem["SwapCached"] - evidence["mapped_anon_swapcache_pages"] * PAGE),
        KINDS[CACHE]: mem["Cached"] - mem["Shmem"] + mem["Buffers"],
        KINDS[SHMEM]: mem["Shmem"],
        KERNEL: sum(mem[k] for k in ("Slab", "PageTables", "SecPageTables", "KernelStack", "Percpu", "VmallocUsed", "GPUActive", "Hugetlb")),
        ZSWAP: mem["Zswap"],
        RESERVED: reserved,
    }
    budgets[KINDS[OTHER]] = mem["MemTotal"] + reserved - sum(budgets.values())
    if min(budgets.values()) < 0:
        raise ValueError(f"Inconsistent RAM budgets: {budgets}")
    swap_used = mem["SwapTotal"] - mem["SwapFree"]
    dirty_used = mem["Dirty"] + mem["Writeback"]
    kinds = {ANON: KINDS[ANON], CACHE: KINDS[CACHE], SHMEM: KINDS[SHMEM],
             SWAPCACHE: KINDS[ANON], OTHER: KINDS[OTHER],
             TABLES: KERNEL, SLAB: KERNEL, FREE: KINDS[FREE]}
    ram_process = [Counter() for _ in range(3)]
    rss = Counter()
    dirty_process = Counter()
    dirty_rss = Counter()
    mapped_files = Counter()
    mapped_dirty = Counter()
    mapped_units = defaultdict(Counter)
    vma_smaps = {}
    mapped_users = defaultdict(Counter)
    anon_units = defaultdict(Counter)
    process_anon = Counter()
    for pid, name, identity, lo, offset, smaps, pfn in resident:
        mapping = f"{name or '[anonymous]'} @ {lo:x}"
        if pfn.size * PAGE >= threshold:
            vma_smaps[f"{pid}:{lo:x}"] = {"path": name, "dev_inode": identity,
                                         "file_offset_bytes": offset, "smaps_bytes": smaps}
        other = kind[pfn] == OTHER
        # smaps VMA pathname gives no proof of backing for anonymous COW.
        # Unknown PFNs remain unknown when the later observation lacks flags.
        diagnostics["rss_entries"] += pfn.size
        diagnostics["later_free_mapping_entries"] += int((kind[pfn] == FREE).sum())
        diagnostics["later_unknown_mapping_entries"] += int(other.sum())
        diagnostics["later_count_zero_entries"] += int((count[pfn] == 0).sum())
        denom = np.maximum(count[pfn], observed[pfn])
        share = PAGE / denom
        unique, first = np.unique(pfn, return_index=True)
        owner = (owners[unique] & 0x7fffffff) == pid
        represented = np.zeros(pfn.size, dtype=bool)
        selected = unique[owner & ~represented_seen[unique]]
        represented[first[owner & ~represented_seen[unique]]] = True
        represented_seen[selected] = True
        dirty_mask = dirty[pfn]
        if dirty_mask.any():
            dkey = KINDS[CACHE], pid, mapping
            dirty_process[dkey] += int(np.rint(share[dirty_mask].sum()))
            dirty_rss[dkey] += int(dirty_mask.sum()) * PAGE
        pkind = kind[pfn]
        for k in (ANON, CACHE, SHMEM, SWAPCACHE, OTHER):
            mask = pkind == k
            if not mask.any():
                continue
            label = kinds[k]
            sub = "Swap cache" if k == SWAPCACHE else label
            key = label, pid, f"{sub}: {mapping}" if k == SWAPCACHE else mapping
            rss[key] += int(mask.sum()) * PAGE
            fair = int(np.rint(share[mask].sum()))
            ram_process[0][key] += fair
            ram_process[1][key] += int((represented & mask).sum()) * PAGE
            ram_process[2][key] += int(((denom == 1) & mask).sum()) * PAGE
            if k == ANON:
                process_anon[pid, mapping] += fair
                cg, pages = np.unique(charge[pfn[represented & mask]], return_counts=True)
                for unit, pages_ in zip(cg.tolist(), pages.tolist()):
                    anon_units[unit][pid] += pages_ * PAGE
            if k in (CACHE, SHMEM) and identity[1]:
                mapped_users[identity][pid] += fair
                candidates = unique[(kind[unique] == k) & ~file_seen[unique]]
                file_seen[candidates] = True
                mapped_files[k, identity] += candidates.size * PAGE
                mapped_dirty[identity] += int(dirty[candidates].sum()) * PAGE
                indices, pages = np.unique(charge[candidates], return_counts=True)
                mapped_units[identity].update(dict(zip(indices.tolist(), (pages * PAGE).tolist())))
                if identity not in file_paths:
                    file_paths[identity] = file_path(identity, name, mounts)
    del resident, count, owners, charge, observed, kind, dirty, file_seen, represented_seen
    stage("resident_attribution")

    observed_keys, uses = np.unique(np.concatenate([row[-1] for row in swaps]), return_counts=True)
    diagnostics["swap_reference_entries"] = int(uses.sum())
    diagnostics["unique_swap_entries"] = observed_keys.size
    diagnostics["swap_types"] = dict(zip(*[a.tolist() for a in np.unique(observed_keys & 31, return_counts=True)]))
    swap_process = Counter()
    swap_rss = Counter()
    for pid, name, identity, lo, smaps, keys in swaps:
        key = "Observed swap entries", pid, f"{name or '[anonymous]'} @ {lo:x}"
        swap_process[key] += int(np.rint((PAGE / uses[observed_keys.searchsorted(keys)]).sum()))
        swap_rss[key] += keys.size * PAGE
    del swaps, observed_keys, uses
    stage("swap_attribution")

    ram_type, ram_units, ram_files = (Node(Generated("ram", "normal")) for _ in range(3))
    swap_type, swap_units, swap_files = (Node(Generated("swap", "normal")) for _ in range(3))
    dirty_type, dirty_units, dirty_files = (Node(Generated("dirty", "normal")) for _ in range(3))
    ram_extra = {}
    slab = {}
    for line in globals_["/proc/slabinfo"].splitlines()[2:]:
        f = line.split()
        slab[(f[0],)] = int(f[5]) * int(f[14]) * PAGE
    kernel = {
        "Object caches (slab)": mem["Slab"], "Page tables": mem["PageTables"],
        "VM guest / secondary page tables": mem["SecPageTables"],
        "Thread stacks": mem["KernelStack"], "Per-CPU data": mem["Percpu"],
        "vmalloc areas": mem["VmallocUsed"], "Graphics driver (GPU)": mem["GPUActive"],
        HUGE: mem["Hugetlb"],
    }
    kernel_detail = {(Generated(key, "normal"),): value for key, value in kernel.items()
                     if key not in ("Object caches (slab)", "vmalloc areas")}
    vmalloc = Counter()
    for line in globals_["/proc/vmallocinfo"].splitlines():
        if pages := re.search(r"\bpages=(\d+)", line):
            vmalloc[line.split()[2].split("+", 1)[0],] += int(pages[1]) * PAGE
    vmalloc_fit = capped(vmalloc, mem["VmallocUsed"])
    kernel_detail.update({(Generated("vmalloc areas", "normal"), *path): n for path, n in vmalloc_fit.items()})
    kernel_detail[Generated("vmalloc areas", "normal"), Generated("<unattributed vmalloc>", "remainder", prune_exempt=True)] = (
        mem["VmallocUsed"] - sum(vmalloc_fit.values()))
    slab_fit = capped(slab, mem["Slab"])
    kernel_detail.update({(Generated("Object caches (slab)", "normal"), *path): n for path, n in slab_fit.items()})
    kernel_detail[Generated("Object caches (slab)", "normal"), Generated("<unattributed slab>", "remainder", prune_exempt=True)] = (
        mem["Slab"] - sum(slab_fit.values()))
    anon_fit = capped(process_anon, mem["AnonPages"])
    anon_detail = {(*paths[pid][0], mapping): n for (pid, mapping), n in anon_fit.items()}
    anon_detail[Generated("<anonymous owner not observed>", "remainder", prune_exempt=True),] = (
        mem["AnonPages"] - sum(anon_fit.values()))
    anon_detail[Generated("Swap cache outside mapped anonymous estimate", "normal"),] = budgets[KINDS[ANON]] - mem["AnonPages"]
    ram_extra[KERNEL] = kernel_detail
    ram_extra[KINDS[ANON]] = anon_detail
    ram_extra[KINDS[FREE]] = {
        (Generated("held by per-CPU lists", "normal"),): free_pcp,
        (Generated("Buddy allocator", "normal"),): mem["MemFree"],
    }
    boot_remainder = Generated("<boot reservation breakdown unavailable>", "remainder", prune_exempt=True)
    ram_extra[RESERVED] = {(boot_remainder,): reserved}
    allocation_remainder = Generated("<allocated without a reconciled type>", "remainder", prune_exempt=True)
    ram_extra[KINDS[OTHER]] = {(allocation_remainder,): budgets[KINDS[OTHER]]}
    for label, detail in ram_extra.items():
        install_type(ram_type, label, detail)
        ram_files.add((NOFILE, Generated(label, "normal")), label, budgets[label])
    # Positive observed process evidence is apportioned inside each type.
    # Per-view excess and missing bytes are reported explicitly.
    def processes_tree(perspective, weights, rss_weights, totals, grouping):
        tree = Node(Generated(perspective, "normal"))
        for label, budget in totals.items():
            local = {key: value for key, value in weights.items() if key[0] == label}
            fitted = capped(local, budget)
            keys = set(local) | {key for key in rss_weights if key[0] == label}
            for key in sorted(keys):
                _, pid, mapping = key
                tree.add((*paths[pid][grouping], OWN_MAPPINGS, Generated(label, "normal"), mapping),
                         label, fitted.get(key, 0), rss_weights.get(key, 0))
            tree.add((STACK, Generated(label, "normal")), label, budget - sum(fitted.values()))
        return tree

    swap_type.add((Generated("Compressed in RAM (logical)", "normal"),), "Compressed in RAM (logical)", mem["Zswapped"])
    swap_type.add((Generated("On swap device", "normal"),), "On swap device", swap_used - mem["Zswapped"])

    unit_diagnostics = {}

    def add_counter_units(tree, label, weights, budget, row_name):
        positive = {path: n for path, n in weights.items() if n > 0}
        billed = capped(positive, budget)
        unit_diagnostics[label + "/" + row_name] = {
            "raw_positive": sum(positive.values()), "negative": sum(n for n in weights.values() if n < 0),
            "root_budget": budget, "shown": sum(billed.values()),
        }
        for path, value in billed.items():
            tree.add((*unit_path(path), Generated(row_name, "normal")), label, value)
        tree.add((UNATTRIBUTED, Generated(row_name, "normal")), label, budget - sum(billed.values()))
        return billed

    zswap_units = add_counter_units(ram_units, ZSWAP,
        unit_weights(groups, "memory.zswap.current", lambda s: int(s or 0)),
        mem["Zswap"], ZSWAP)
    install_type(ram_type, ZSWAP, {unit_path(path): value for path, value in zswap_units.items()})
    ram_type.add((Generated(ZSWAP, "normal"), Generated("<unit not identified>", "remainder", prune_exempt=True)),
                 ZSWAP, mem["Zswap"] - sum(zswap_units.values()))
    ram_files.add((NOFILE, Generated(ZSWAP, "normal")), ZSWAP, mem["Zswap"])
    for k in (ANON, CACHE, SHMEM, SWAPCACHE):
        label = kinds[k]
        budget = {
            ANON: mem["AnonPages"], CACHE: budgets[KINDS[CACHE]], SHMEM: mem["Shmem"],
            SWAPCACHE: budgets[KINDS[ANON]] - mem["AnonPages"],
        }[k]
        weights = {i: int(n) * PAGE for i, n in enumerate(physical[k]) if n}
        billed = capped(weights, budget)
        group_label = "Swap cache" if k == SWAPCACHE else label
        for i, n in billed.items():
            prefix = unit_path(group_names[i]) if i < group_count else (MISSING_CGROUP,)
            if k == ANON:
                unit_anon = capped(anon_units[i], n)
                for pid, value in unit_anon.items():
                    ram_units.add((*prefix, DIRECT_CHARGES, Generated(label, "normal"), paths[pid][0][-1]), label, value)
                unresolved = Generated("<process not identified>", "remainder", prune_exempt=True)
                ram_units.add((*prefix, DIRECT_CHARGES, Generated(label, "normal"), unresolved),
                              label, n - sum(unit_anon.values()))
            else:
                ram_units.add((*prefix, DIRECT_CHARGES, Generated(group_label, "normal")), label, n)
        ram_units.add((UNATTRIBUTED, Generated(group_label, "normal")), label, budget - sum(billed.values()))
    for component, stat_key in {
        "Object caches (slab)": "slab", "Page tables": "pagetables",
        "VM guest / secondary page tables": "sec_pagetables",
        "Thread stacks": "kernel_stack", "Per-CPU data": "percpu", "vmalloc areas": "vmalloc",
        "Graphics driver (GPU)": "gpu", HUGE: "hugetlb",
    }.items():
        add_counter_units(ram_units, KERNEL, unit_weights(groups, "memory.stat",
            lambda s, key=stat_key: counters(s).get(key, 0)), kernel[component], component)
    for label in (KINDS[FREE], RESERVED, KINDS[OTHER]):
        ram_units.add((Generated(label, "normal"),), label, budgets[label])

    # The swap charge and zswap logical charge are different counters.
    zlogical = unit_weights(groups, "memory.stat", lambda s: counters(s).get("zswapped", 0))
    swaps_by_unit = unit_weights(groups, "memory.swap.current", lambda s: int(s or 0))
    device_weights = {path: max(0, n - max(0, zlogical[path])) for path, n in swaps_by_unit.items()}
    add_counter_units(swap_units, "Compressed in RAM (logical)", zlogical, mem["Zswapped"], "Compressed in RAM (logical)")
    add_counter_units(swap_units, "On swap device", device_weights, swap_used - mem["Zswapped"], "On swap device")
    swap_files.add((Generated("<backing file unavailable>", "remainder", prune_exempt=True),), "Swap", swap_used)

    dirty_weights = {i: int(n) * PAGE for i, n in enumerate(dirty_charged) if n}
    attributed_dirty = capped(dirty_weights, dirty_used)
    for i, n in attributed_dirty.items():
        prefix = unit_path(group_names[i]) if i < group_count else (MISSING_CGROUP,)
        dirty_units.add((*prefix, DIRECT_CHARGES, Generated("Dirty / under writeback", "normal")), KINDS[CACHE], n)
    dirty_units.add((UNATTRIBUTED,), KINDS[CACHE], dirty_used - sum(attributed_dirty.values()))

    file_diagnostics = {}
    identities = {
        CACHE: {key for key, row in files.items() if key[0] not in tmpfs and row["cache"]},
        SHMEM: {key for key, row in files.items() if key[0] in tmpfs and row["cache"]},
    }
    for k, identity in mapped_files:
        identities[k].add(identity)
    file_metadata = {}
    for k in (CACHE, SHMEM):
        label = kinds[k]
        totals = {}
        for identity in sorted(identities[k]):
            crawl = files.get(identity, {}).get("cache", 0) * PAGE
            mapped = mapped_files[k, identity]
            # Both observations can contain the same pages.
            totals[identity] = max(crawl, mapped)
        budget = budgets[label] - (mem["Buffers"] if k == CACHE else 0)
        fitted = capped(totals, budget)
        file_diagnostics[label] = {
            "unique_crawl_cache_bytes": sum(files.get(key, {}).get("cache", 0) * PAGE
                                            for key in identities[k]),
            "mapped_unique_bytes": sum(mapped_files[k, key] for key in identities[k]),
            "combined_before_capping_bytes": sum(totals.values()),
            "path_attributed_bytes": sum(fitted.values()),
            "unattributed_bytes": budget - sum(fitted.values()),
        }
        prefix = (Generated(FILE_CONTENTS, "normal"),) if k == CACHE else ()
        for key, value in fitted.items():
            path = file_paths[key]
            if not value:
                continue
            ram_type.add((Generated(label, "normal"), *prefix, *path), label, value)
            ram_files.add(path, label, value)
            if value >= threshold:
                meta = file_metadata.setdefault(f"{key[0]}:{key[1]}", {
                    "path": [part.name if isinstance(part, Generated) else part for part in path],
                    "source_path": files.get(key, {}).get("path"),
                    "cachestat_pages": {field: files[key][field] for field in
                                        ("cache", "dirty", "writeback", "evicted", "recently_evicted")}
                    if key in files else None,
                    "mapped_charges_bytes": {group_names[i]: n for i, n in mapped_units[key].items()},
                    "mapped_process_fair_bytes": dict(mapped_users[key]),
                })
                meta[label] = value
        ram_files.add((MISSING, Generated(label, "normal")), label, budget - sum(fitted.values()))
        ram_type.add((Generated(label, "normal"), *prefix, MISSING), label, budget - sum(fitted.values()))
    ram_type.add((Generated(KINDS[CACHE], "normal"), Generated("Block device buffers", "normal")), KINDS[CACHE], mem["Buffers"])
    ram_files.add((Generated("<block device buffers>", prune_exempt=True),), KINDS[CACHE], mem["Buffers"])
    dirty_files_raw = {
        key: max(mapped_dirty[key], (row.get("dirty", 0) + row.get("writeback", 0)) * PAGE)
        for key in sorted(files.keys() | mapped_dirty.keys())
        if key[0] not in tmpfs
        and ((row := files.get(key, {})).get("dirty", 0) or row.get("writeback", 0) or mapped_dirty[key])
    }
    dirty_fit = capped(dirty_files_raw, dirty_used)
    for key, value in dirty_fit.items():
        dirty_files.add(file_paths[key], KINDS[CACHE], value)
        dirty_type.add((Generated("Dirty / under writeback", "normal"), *file_paths[key]), KINDS[CACHE], value)
    dirty_files.add((MISSING,), KINDS[CACHE], dirty_used - sum(dirty_fit.values()))
    dirty_type.add((Generated("Dirty / under writeback", "normal"), MISSING), KINDS[CACHE], dirty_used - sum(dirty_fit.values()))

    roots = {
        "ram": {"type": ram_type, "units": ram_units, "files": ram_files},
        "swap": {"type": swap_type, "units": swap_units, "files": swap_files},
        "dirty": {"type": dirty_type, "units": dirty_units, "files": dirty_files},
    }
    raw_process = {}
    for group_index, group_name in enumerate(("program", "ppid")):
        for i, mode in enumerate(("fair", "represented", "exclusive")):
            roots["ram"][f"processes_{group_name}_{mode}"] = processes_tree(
                "ram", ram_process[i], rss, budgets, group_index)
            raw_process[mode] = dict(Counter({
                label: sum(n for key, n in ram_process[i].items() if key[0] == label)
                for label in budgets}))
        roots["swap"][f"processes_{group_name}_fair"] = processes_tree(
            "swap", swap_process, swap_rss, {"Observed swap entries": swap_used}, group_index)
        roots["dirty"][f"processes_{group_name}_fair"] = processes_tree(
            "dirty", dirty_process, dirty_rss, {KINDS[CACHE]: dirty_used}, group_index)

    model_trees = {}
    for perspective, axes in roots.items():
        total = {"ram": sum(budgets.values()), "swap": swap_used, "dirty": dirty_used}[perspective]
        for name, root in axes.items():
            assert root.size == total, (perspective, name, root.size, total)
            root.check_source((perspective, name))
        model_trees[perspective] = {
            name: root.export(threshold, (perspective, name)) for name, root in axes.items()
        }
    fd_links = defaultdict(list)
    by_source = {meta["source_path"]: key for key, meta in file_metadata.items() if meta["source_path"]}
    for fd in records(directory / "fds.jsonl.gz"):
        key = by_source.get(fd.get("target"))
        if key:
            fd_links[key].append([fd["pid"], fd["fd"]])
    for key, links in fd_links.items():
        file_metadata[key]["open_fds_by_path"] = links
    stage("trees_and_export")

    model = {
        "schema_version": 2,
        "captured_at": captured_at,
        "provenance": [],
        "trees": model_trees,
        "files": file_metadata,
        "resident_vmas": vma_smaps,
        "processes": {pid: {k: v for k, v in p.items() if k != "rollup"}
                      for pid, p in processes.items()},
        "groups": {r["path"]: {"inode": r["inode"], "counters": r["files"]}
                   for r in groups},
        "diagnostics": {
            "stages": timings, "pfn_ranges": ranges, "pfn_entries": PFNS,
            "meminfo_bytes": mem, "vmstat": vmstat, "reserved_bytes": reserved,
            "pcp_free_bytes": free_pcp,
            "zones": [{key: int(value) for key, value in re.findall(
                r"^\s*(start_pfn:|spanned|present|managed)\s+(\d+)", section, re.M)}
                for section in re.split(r"^Node .*?, zone\s+\S+\s*$", zone, flags=re.M)[1:]],
            "physical_pages_by_type": dict(zip(KINDS, physical.sum(axis=1).tolist())),
            "physical_evidence": evidence, "ram_budgets": budgets, "kernel_components": kernel,
            "tmpfs_statvfs": tmpfs_stats, "drm_driver_bytes": drm,
            "vmalloc_caller_bytes": {key[0]: value for key, value in vmalloc.items()},
            "slabinfo_bytes": {key[0]: value for key, value in slab.items()},
            "pagemap": diagnostics, "rss_bytes_by_mappings": sum(rss.values()),
            "smaps_rollup_pss_bytes": sum(int(m[1]) * 1024 for p in processes.values()
                if (m := re.search(r"^Pss:\s+(\d+)", p["rollup"], re.M))),
            "raw_process_attribution_bytes": raw_process,
            "units": unit_diagnostics, "file_crawl_rows": len(files), "file_crawl_duplicate_rows": repeats,
            "file_coverage": file_diagnostics, "capture_errors": errors,
            "dirty_file_raw_bytes": sum(dirty_files_raw.values()),
            "dirty_file_shown_bytes": sum(dirty_fit.values()),
            "top": {p: first_level(t) for p, t in model_trees.items()},
        },
    }
    check_model(model, finalize=True)
    return model


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("snapshot", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--threshold", type=int, default=1024 * 1024, help="prune deeper siblings below this many bytes")
    parser.add_argument("--captured-at", help="ISO-8601 capture start for a snapshot without a manifest")
    args = parser.parse_args()
    manifest = args.snapshot / "manifest.json"
    try:
        if args.captured_at is not None:
            parse_timestamp(args.captured_at)
        if manifest.exists():
            with manifest.open() as stream:
                captured_at = json.load(stream).get("start")
            parse_timestamp(captured_at)
        elif args.captured_at is not None:
            captured_at = args.captured_at
        else:
            parser.error("snapshot has no manifest.json; supply --captured-at")
    except ValueError as exc:
        parser.error(f"invalid capture start: {exc}")
    model = build(args.snapshot, args.threshold, captured_at)
    start = time.monotonic()
    with gzip.open(args.output, "wt", encoding="ascii", compresslevel=4) as stream:
        json.dump(model, stream, separators=(",", ":"), ensure_ascii=True)
    print(f"gzip export: {time.monotonic() - start:.3f}s, {args.output.stat().st_size:,} bytes, "
          f"peak {resource.getrusage(resource.RUSAGE_SELF).ru_maxrss:,} KiB", file=sys.stderr)


if __name__ == "__main__":
    main()
