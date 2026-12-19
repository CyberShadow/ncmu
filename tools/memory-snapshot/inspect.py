#!/usr/bin/env python3
"""Print a compact summary of a capture.py output directory."""

import argparse
from collections import Counter
import gzip
from heapq import nlargest
import json
from pathlib import Path
import re
import struct


def rows(path):
    if path.exists():
        with gzip.open(path, "rt") as source:
            yield from map(json.loads, source)


def top(title, unit, entries, count):
    print(f"\n{title} ({unit})")
    for value, label in nlargest(count, entries):
        print(f"  {value:>12,}  {label!r}")


def process_pss(directory):
    for row in rows(directory / "processes.jsonl.gz"):
        pss = re.search(r"^Pss:\s+(\d+)", row.get("smaps_rollup", ""), re.MULTILINE)
        if pss:
            yield int(pss[1]), f"{row['pid']} {row.get('comm', '').rstrip()}"


def flag_histogram(path, byte_order):
    word = struct.Struct("<Q" if byte_order == "little" else ">Q")
    combinations = Counter()
    with gzip.open(path, "rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            combinations.update(flags for (flags,) in word.iter_unpack(chunk))
    bits = Counter()
    for flags, count in combinations.items():
        while flags:
            bit = flags & -flags
            bits[bit.bit_length() - 1] += count
            flags ^= bit
    return combinations.total(), bits


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("outdir", type=Path)
    parser.add_argument("--top", type=int, default=10)
    args = parser.parse_args()
    directory = args.outdir
    with (directory / "manifest.json").open() as source:
        manifest = json.load(source)
    if manifest["format"] != 1:
        parser.error("unsupported snapshot format")
    sections = manifest["sections"]
    print(f"Kernel {manifest['kernel']}, {manifest['memtotal_kib']} KiB RAM, "
          f"{manifest['peak_rss_kib']:,} KiB capture peak RSS, "
          f"{manifest['error_count']:,} logged errors")
    top("Cgroups by memory.current", "bytes", (
        (int(row["files"]["memory.current"]), row["path"])
        for row in rows(directory / "cgroups.jsonl.gz") if "memory.current" in row["files"]
    ), args.top)
    top("Processes by Pss", "KiB", process_pss(directory), args.top)
    top("Files by cached pages", "pages", (
        (row["cache"], row["path"]) for row in rows(directory / "files.jsonl.gz") if row["cache"]
    ), args.top)

    print("\nPage-flag histogram")
    flags = directory / "kpageflags.bin.gz"
    if flags.exists():
        total, bits = flag_histogram(flags, manifest["byte_order"])
        expected = sum(end - start for start, end in sections["physical"]["kpageflags"])
        if total != expected:
            raise ValueError(f"kpageflags has {total} entries, expected {expected}")
        names = """
        LOCKED ERROR REFERENCED UPTODATE DIRTY LRU ACTIVE SLAB WRITEBACK RECLAIM
        BUDDY MMAP ANON SWAPCACHE SWAPBACKED COMPOUND_HEAD COMPOUND_TAIL HUGE
        UNEVICTABLE HWPOISON NOPAGE KSM THP OFFLINE ZERO_PAGE IDLE PGTABLE
        """.split()
        print(f"  {total:,} PFNs. Flags can overlap.")
        for bit, count in sorted(bits.items()):
            name = names[bit] if bit < len(names) else f"bit {bit}"
            print(f"  {count:>12,}  {name}")
    else:
        print("  kpageflags unavailable")

    print("\nTimings (seconds)")
    for name, stats in sections.items():
        print(f"  {name:16s} {stats['wall_seconds']:9.3f} wall {stats['cpu_seconds']:9.3f} CPU")


if __name__ == "__main__":
    main()
