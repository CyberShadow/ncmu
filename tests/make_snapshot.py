#!/usr/bin/env python3
"""Write a small synthetic capture in the format of tools/memory-snapshot/capture.py.

Everything is made up from a fixed seed. It is for comparing the replay of the
full scan with build-model.py, so it has sharing, swap, files and counters, but
no special swap entries, which the two treat differently."""

import argparse
import gzip
import json
from pathlib import Path
import random
import struct

PAGE = 4096
BLOCK = 65536
# The second range crosses a block boundary, the third the last of the 32 blocks
# that have shards of their own.
RANGES = ((1, 5000), (BLOCK - 700, BLOCK + 900), (32 * BLOCK - 400, 32 * BLOCK + 600))

LRU, SLAB, WRITEBACK, BUDDY, MMAP, ANON, SWAPCACHE, SWAPBACKED = (
    1 << 5, 1 << 7, 1 << 8, 1 << 10, 1 << 11, 1 << 12, 1 << 13, 1 << 14)
DIRTY, HEAD, HUGE, NOPAGE, PGTABLE = 1 << 4, 1 << 15, 1 << 17, 1 << 20, 1 << 26

GROUPS = (
    # path, inode, has a memory controller
    ("/", 1, True),
    ("/system.slice", 40, True),
    ("/system.slice/web.service", 25, True),
    ("/system.slice/db.service", 90, True),
    ("/user.slice", 12, True),
    ("/user.slice/session.scope", 70, False),
    ("/user.slice/editor.scope", 55, True),
)
UNLISTED = 999

# device, mount point as mountinfo spells it, type, source
MOUNTS = (
    ((0, 32), "/", "btrfs", "/dev/disk"),
    ((0, 33), "/home", "btrfs", "/dev/other"),
    ((0, 40), "/tmp", "tmpfs", "tmpfs"),
    ((8, 1), "/srv/big\\040data", "ext4", "/dev/sda1"),
    ((0, 50), "/dev/hugepages", "hugetlbfs", "hugetlbfs"),
)

# Files of the huge page pool: the one a private MAP_HUGETLB mapping is of, and
# one on hugetlbfs that is mapped shared.
HUGE_FILES = {
    "hugeprivate": ((0, 1), 120, "/anon_hugepage (deleted)"),
    "hugeshared": ((0, 50), 121, "/dev/hugepages/shared"),
}

# device, inode, mapped name, whether its pages are swap backed
FILES = (
    ((0, 32), 101, "/usr/lib/libshared.so", False),
    ((0, 32), 102, "/usr/bin/worker", False),
    ((0, 32), 103, "/usr/share/locale\\012archive", False),
    ((0, 33), 104, "/home/me/notes <draft>", False),
    ((0, 33), 105, "/home/<unknown>/data", False),
    ((0, 40), 106, "/tmp/scratch (deleted)", True),
    ((0, 40), 107, "/tmp/ring", True),
    ((8, 1), 108, "/srv/big data/table\udcff", False),
    ((0, 1), 109, "/dev/zero (deleted)", True),
    ((0, 99), 110, "/opt/elsewhere", False),
    ((0, 14), 111, "anon_inode:[perf_event]", False),
    ((0, 1), 112, "/memfd:cache (deleted)", True),
)


def write_lines(directory, name, rows):
    with gzip.open(directory / f"{name}.jsonl.gz", "wt", encoding="utf-8", compresslevel=1) as out:
        for row in rows:
            out.write(json.dumps(row) + "\n")


def write_words(directory, name, words):
    with gzip.open(directory / f"{name}.bin.gz", "wb", compresslevel=1) as out:
        out.write(struct.pack(f"<{len(words)}Q", *words))


def kib(pages):
    return pages * PAGE // 1024


def make_pages(rng, mapped_huge):
    """Flags, mapcounts and cgroups by frame, and the frames by what maps them."""
    ids = [inode for _, inode, _ in GROUPS] + [0, UNLISTED]
    frames = [pfn for start, end in RANGES for pfn in range(start, end)]
    flags, counts, cgroups = {}, {}, {}
    pools = {"anonymous": [], "swapcache": [], "huge": [], "hugeprivate": [], "hugeshared": [],
             "hugefree": [], "zero": [], "other": [], "stale": [],
             **{index: [] for index in range(len(FILES))}}
    kinds = ("free", "anonymous", "file", "swapcache", "slab", "tables", "huge", "other", "nopage")
    weights = (10, 30, 30, 4, 8, 3, 2, 12, 2)
    for pfn in frames:
        kind = rng.choices(kinds, weights)[0]
        cgroup = rng.choice(ids)
        state = rng.choice((0, 0, 0, DIRTY, WRITEBACK, DIRTY | WRITEBACK))
        count = 0
        if kind == "free":
            flag = BUDDY
            pools["stale"].append(pfn)
        elif kind == "anonymous":
            flag = ANON | LRU | SWAPBACKED | rng.choice((0, 0, SWAPCACHE))
            count = rng.choice((0, 1, 1, 1, 2, 3, 5))
            pools["anonymous"].append(pfn)
        elif kind == "file":
            index = rng.randrange(len(FILES))
            flag = (LRU if rng.random() < 0.9 else MMAP) | state | (SWAPBACKED if FILES[index][3] else 0)
            count = rng.choice((0, 0, 1, 1, 2, 3, 7))
            pools[index].append(pfn)
        elif kind == "swapcache":
            flag = SWAPCACHE | SWAPBACKED | rng.choice((0, ANON))
            count = 0 if flag & ANON else rng.choice((0, 1))
            pools["swapcache"].append(pfn)
        elif kind == "slab":
            flag = SLAB
            pools["stale"].append(pfn)
        elif kind == "tables":
            flag = PGTABLE
        elif kind == "huge":
            flag = HUGE | HEAD
            count = rng.choice((0, 0, 1, 2))
            use = rng.choice(("huge", "hugeprivate", "hugeshared"))
            # The kernel flags every mapped page. Unmapped ones of the pool have
            # no flag, and no pagemap names them.
            if not mapped_huge:
                count = 0
            if count:
                flag |= MMAP | (0 if use == "hugeshared" else ANON)
                pools[use].append(pfn)
            else:
                pools["hugefree"].append(pfn)
        elif kind == "nopage":
            flag, cgroup = NOPAGE, 0
        else:
            flag = 0
            count = rng.choice((0, 0, 0, 1))
            pools["other"].append(pfn)
        flags[pfn], counts[pfn], cgroups[pfn] = flag, count, cgroup
    # A page like the zero page: many references, no mapcount.
    pools["zero"] = pools["other"][:3]
    for pfn in pools["zero"]:
        counts[pfn] = 0
    return frames, flags, counts, cgroups, pools


def make_processes(rng):
    processes = []
    pids = sorted(rng.sample(range(2, 5000), 44))
    units = [path for path, _, _ in GROUPS]
    programs = ("worker", "database", "editor", "shell", "server", "<unknown>")
    for i, pid in enumerate(pids):
        program = rng.choice(programs)
        parent = rng.choice(pids[:i]) if i and rng.random() < 0.7 else 0
        unit = rng.choice(units)
        status = (f"Name:\t{program}\nUid:\t{rng.choice((0, 1000))}\t0\t0\t0\n"
                  f"VmPTE:\t{rng.randrange(0, 40, 4)} kB\nVmPMD:\t4 kB\nThreads:\t{rng.randrange(1, 4)}\n")
        row = dict(pid=pid, comm=program + "\n", cmdline=f"/usr/bin/{program}\0-x\0", status=status,
                   cgroup=f"0::{unit}\n", ppid=parent, uid=1000)
        if program == "shell":
            row["cmdline"] = "shell: waiting/for input\0"
        processes.append(row)
    # A kernel thread: no command line, no memory.
    processes.append(dict(pid=5001, comm="kworker/0:1\n", cmdline="", cgroup="0::/\n",
                          status="Name:\tkworker\nUid:\t0\t0\t0\t0\nThreads:\t1\n", ppid=0, uid=0))
    return processes


def make_mappings(rng, processes, frames, counts, pools):
    smaps, index, words = [], [], []
    offset = 0
    swap_slots = [(kind, rng.randrange(1, 1 << 20)) for kind in (0, 1) for _ in range(60)]

    def present(pfns):
        return 1 << 63 | rng.choice(pfns)

    for process in processes:
        pid = process["pid"]
        if pid == 5001:
            smaps.append(dict(pid=pid, text=""))
            continue
        areas = [("[heap]", None), ("[stack]", None), ("", None), ("[anon:arena]", None)]
        areas += [(FILES[i][2], i) for i in rng.sample(range(len(FILES)), rng.randrange(1, 7))]
        # A second mapping of one file.
        areas.append(areas[-1])
        areas += [(HUGE_FILES[use][2], use) for use in HUGE_FILES if pools[use] and rng.random() < 0.4]
        rng.shuffle(areas)
        text = []
        address = 0x10000
        for name, file in areas:
            length = rng.randrange(1, 14)
            entries = []
            for _ in range(length):
                roll = rng.random()
                if file in HUGE_FILES:
                    entries.append(present(pools[file]) if roll < 0.8 else 0)
                elif file is None:
                    if roll < 0.55:
                        entries.append(present(pools["anonymous"]))
                    elif roll < 0.72:
                        kind, slot = rng.choice(swap_slots)
                        entries.append(1 << 62 | kind | slot << 5)
                    elif roll < 0.76:
                        entries.append(1 << 62 | 31 | 1 << 5)
                    elif roll < 0.82:
                        entries.append(present(pools[rng.choice(
                            [name for name in ("zero", "huge", "swapcache", "other") if pools[name]])]))
                    elif roll < 0.86:
                        entries.append(present(rng.choice((pools["stale"], [0, 10_000, 1 << 30]))))
                    else:
                        entries.append(0)
                elif roll < 0.75:
                    # Also private copies of file pages, which are anonymous.
                    entries.append(present(pools[file] or pools["anonymous"]))
                elif roll < 0.8:
                    entries.append(present(pools["anonymous"]))
                else:
                    entries.append(0)
            start, end = address, address + length * PAGE
            address = end + PAGE
            if file is None:
                device, inode = (0, 0), 0
            elif file in HUGE_FILES:
                device, inode = HUGE_FILES[file][:2]
            else:
                device, inode = FILES[file][:2]
            spelled = name.replace("\n", "\\012")
            text.append(f"{start:x}-{end:x} rw-p 00000000 {device[0]:02x}:{device[1]:02x} {inode}"
                        f"{' ' * 20 if spelled else ' '}{spelled}\n"
                        f"Rss: {4 * sum(e >> 63 for e in entries)} kB\n"
                        f"Swap: {4 * sum(e >> 62 & 1 for e in entries)} kB\n"
                        "Private_Hugetlb: 0 kB\nShared_Hugetlb: 0 kB\nVmFlags: rd wr\n")
            index.append(dict(pid=pid, start=start, end=end, offset=offset, entries=length))
            offset += 8 * length
            words.extend(entries)
        # The kernel's page at the top of the address space, never present.
        start = 0xffffffffff600000
        text.append(f"{start:x}-{start + PAGE:x} --xp 00000000 00:00 0{' ' * 20}[vsyscall]\n"
                    "Rss: 0 kB\nSwap: 0 kB\nPrivate_Hugetlb: 0 kB\nShared_Hugetlb: 0 kB\nVmFlags: ex\n")
        index.append(dict(pid=pid, start=start, end=start + PAGE, offset=offset, entries=1))
        offset += 8
        words.append(0)
        smaps.append(dict(pid=pid, text="".join(text)))
    return smaps, index, words


def make_cgroups(rng):
    rows = []
    for path, inode, controller in GROUPS:
        files = {}
        if controller:
            # A parent's figures include its children's.
            scale = 1 + sum(other.startswith(path.rstrip("/") + "/") for other, _, c in GROUPS if c)
            stat = dict(anon=40, file=60, shmem=8, active_anon=30, inactive_anon=20, slab=5, pagetables=3,
                        sec_pagetables=1, kernel_stack=4, percpu=1, vmalloc=3, gpu=1, hugetlb=2,
                        zswapped=4)
            files["memory.stat"] = "".join(f"{key} {value * PAGE * scale}\n" for key, value in stat.items())
            if path != "/":
                files["memory.current"] = f"{200 * PAGE * scale}\n"
                files["memory.swap.current"] = f"{30 * PAGE * scale}\n"
                files["memory.zswap.current"] = f"{2 * PAGE * scale}\n"
        rows.append(dict(path=path, inode=inode, files=files))
    rng.shuffle(rows)
    return rows


def write_snapshot(directory, seed=1, mapped_huge=True):
    rng = random.Random(seed)
    frames, flags, counts, cgroups, pools = make_pages(rng, mapped_huge)
    processes = make_processes(rng)
    smaps, index, words = make_mappings(rng, processes, frames, counts, pools)

    present = len(frames)
    reserved = 40
    per_cpu = 30
    kernel = dict(Slab=120, PageTables=60, SecPageTables=10, KernelStack=48, Percpu=16,
                  VmallocUsed=90, GPUActive=24, Zswap=12)
    pool = 3 * sum(len(pools[use]) for use in ("huge", "hugefree", *HUGE_FILES)) // 2
    total = present - reserved
    meminfo = dict(
        MemTotal=total, MemFree=300, AnonPages=900, Cached=1200, Buffers=10, Shmem=200,
        SwapCached=5, **{"Active(anon)": 700, "Inactive(anon)": 400}, **kernel, Hugetlb=pool,
        Zswapped=40, SwapTotal=4000, SwapFree=4000 - 900)
    text = "".join(f"{key}: {kib(value)} kB\n" for key, value in meminfo.items())
    zones = "".join(
        f"Node 0, zone Zone{i}\n  pages free 0\n        spanned  {end - start}\n"
        f"        present  {end - start}\n  pagesets\n    cpu: 0\n              count: {per_cpu if not i else 0}\n"
        f"  start_pfn:           {start}\n"
        for i, (start, end) in enumerate(RANGES))
    zones += "Node 0, zone  Movable\n  pages free 0\n        spanned  0\n        present  0\n"
    mounts = "".join(
        f"{i + 20} 1 {major}:{minor} / {point} rw - {kind} {source} rw\n"
        for i, ((major, minor), point, kind, source) in enumerate(MOUNTS))
    slabs = "slabinfo - version: 2.1\n# name <active_objs>\n" + "".join(
        f"{name} 1 1 64 64 {pages} : tunables 0 0 0 : slabdata {slabs_} {slabs_} 0\n"
        for name, pages, slabs_ in (("dentry", 1, 30), ("inode_cache", 2, 20), ("kmalloc-8", 1, 0),
                                    ("task_struct", 8, 7), ("small", 1, 1)))
    vmalloc = "".join(
        f"0x0000000000001000-0x0000000000002000    8192 {caller}+0x0/0x10 pages={pages} vmalloc\n"
        for caller, pages in (("load_module", 9), ("kernel_clone", 40), ("bpf_prog_alloc", 3),
                              ("fork_idle", 20), ("drm_driver", 14), ("load_module", 2)))
    write_lines(directory, "global", [
        dict(path=path, text=data) for path, data in (
            ("/proc/meminfo", text), ("/proc/zoneinfo", zones), ("/proc/iomem", ""),
            ("/proc/self/mountinfo", mounts), ("/proc/slabinfo", slabs), ("/proc/vmallocinfo", vmalloc))
    ])
    write_lines(directory, "cgroups", make_cgroups(rng))
    write_lines(directory, "processes", processes)
    write_lines(directory, "smaps", smaps)
    write_lines(directory, "pagemap", index)
    write_words(directory, "pagemap", words)
    write_lines(directory, "fds", [])
    write_words(directory, "kpageflags", [flags[pfn] for pfn in frames])
    write_words(directory, "kpagecount", [counts[pfn] for pfn in frames])
    write_words(directory, "kpagecgroup", [cgroups[pfn] for pfn in frames])
    manifest = dict(format=1, start="2026-03-01T10:20:30.500000+00:00", sections=dict(
        physical=dict(before=dict(time="2026-03-01T11:42:00.250000+01:00", meminfo=text)),
        file_cache=dict(skipped=True)))
    (directory / "manifest.json").write_text(json.dumps(manifest))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--no-mapped-huge", action="store_true",
                        help="huge pages no process maps, for comparisons above threshold 0")
    args = parser.parse_args()
    args.directory.mkdir()
    write_snapshot(args.directory, args.seed, not args.no_mapped_huge)


if __name__ == "__main__":
    main()
