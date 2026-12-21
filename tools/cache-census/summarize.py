#!/usr/bin/env python3
"""Print the summary of a saved cache census JSON report."""
import argparse
from collections import Counter
import heapq
import json
import sys


def dentry_objects(counts):
    return counts["positive"] + counts["negative"] + counts["cursors"]


def display(text):
    return ascii(text)[1:-1]


def print_slabs(report):
    slabs = report["slabs"]
    print(f"{'Slab':26} {'Objects':>12} {'Start bytes':>14} {'Start %':>10} "
          f"{'End bytes':>14} {'End %':>10}")
    for name, row in slabs["coverage"].items():
        count = row["attributed_objs"]
        fields = [f"{display(name):26}", f"{count:12,}" if count is not None else f"{'disabled':>12}"]
        for when in ("start", "end"):
            sample = row[when]
            if sample is None:
                fields.extend((f"{'-':>14}", f"{'-':>10}"))
            else:
                fraction = sample["fraction"]
                fields.extend((f"{sample['attributed_bytes']:14,}",
                               f"{fraction:10.2%}" if fraction is not None else f"{'-':>10}"))
        print(" ".join(fields))
    if slabs["unmapped_inode_fs"]:
        print(f"Unmapped inode filesystems {dict(slabs['unmapped_inode_fs'])!a}")

    dentry_size = slabs["slabinfo"][0]["dentry"]["objsize"] or 0
    supers = []
    roots = []
    for sb in report["superblocks"]:
        ident = sb["superblock"]
        inode = sb["inode_slab"]
        dentry = sb.get("dentries")
        total = dentry["total"] if dentry is not None else Counter()
        dentry_bytes = dentry_objects(total) * dentry_size
        supers.append((dentry_bytes + (inode["attributed_bytes"] or 0), ident, sb["fs"], sb["id"]))
        dentry_roots = dentry["btrfs_roots"] if dentry is not None else {}
        for root in inode["btrfs_roots"].keys() | dentry_roots.keys():
            counts = dentry_roots.get(root, Counter())
            size = dentry_objects(counts) * dentry_size
            size += inode["btrfs_roots"].get(root, {}).get("attributed_bytes") or 0
            roots.append((size, ident, int(root)))
    for size, ident, fs, name in heapq.nlargest(10, supers):
        print(f"VFS superblock {ident} {display(fs)} {name!a}: {size:,} attributed bytes")
    for size, ident, root in heapq.nlargest(10, roots):
        print(f"VFS superblock {ident} Btrfs root {root}: {size:,} attributed bytes")


def print_dentries(report):
    dentries = report["dentries"]
    for row in dentries["top_dirs"][:10]:
        label = (display(row["path"]) if row["path"] is not None
                 else f"superblock {row['superblock']} ({row['path_status']})")
        print(f"Directory {label}: {row['attributed_bytes']:,} bytes, "
              f"{row['positive']:,} positive and {row['negative']:,} negative dentries, "
              f"{row['cursors']:,} cursors, {row['inodes']:,} inodes")
    print(f"Examined {dentries['inspected']:,} dentries in {dentries['seconds']:.3f}s "
          f"({dentries['dentries_per_second']:,.0f} dentries/s)", file=sys.stderr)


def print_xarray(report):
    xa = report["xarray"]
    ranked = sorted(report["superblocks"], key=lambda sb: sb["xarray"]["nodes"], reverse=True)
    for sb in ranked[:10]:
        if sb["xarray"]["nodes"]:
            print(f"XArray {display(sb['fs'])} {sb['id']!a}: {sb['xarray']['nodes']:,} mapping nodes")
    roots = ((nodes, sb["superblock"], int(root))
             for sb in report["superblocks"]
             for root, nodes in sb["xarray"]["btrfs_roots"].items())
    for nodes, sb, root in heapq.nlargest(10, roots):
        print(f"XArray superblock {sb} Btrfs root {root}: {nodes:,} nodes")
    for sb in ranked:
        for label, tree in sb["xarray"]["other_trees"].items():
            print(f"XArray {sb['id']!a} {label} ({tree['member']}): {tree['counts']}")
    print(f"XArray swap cache: {xa['swap_cache']}")
    for row in xa["top_inodes"][:10]:
        print(f"XArray superblock {row['superblock']} inode {row['inode']}: "
              f"{row['nodes']:,} nodes, {display(row['path'] or row['path_status'])}")
    print(f"XArray walked {xa['nodes_inspected']:,} nodes in {xa['seconds']:.3f}s "
          f"({xa['nodes_per_second']:,.0f} nodes/s)", file=sys.stderr)


def print_folios(report):
    folios = report["folios"]
    page_size = report["page_size"]
    names = folios["cgroups"]

    def label(cgroup):
        if cgroup is None:
            return "<unresolved>"
        return display(names[str(cgroup)]) if cgroup else "<uncharged>"

    states = Counter()
    cgroups = Counter()
    for cgroup, state, mapped, unmapped in folios["totals"]:
        states[folios["states"][state]] += mapped + unmapped
        cgroups[cgroup] += mapped + unmapped
    for name in folios["states"]:
        print(f"Page cache {name}: {states[name] * page_size / 2**20:,.1f} MiB")
    for cgroup, pages in cgroups.most_common(10):
        print(f"Page cache cgroup {label(cgroup)}: {pages * page_size / 2**20:,.1f} MiB")
    metadata = Counter()
    for row in (*folios["inodes"], *folios["small"]):
        if row["kind"] == "btrfs_metadata":
            for cgroup, _, mapped, unmapped in row["rows"]:
                metadata[cgroup] += mapped + unmapped
    for cgroup, pages in metadata.most_common(10):
        print(f"Btrfs metadata cgroup {label(cgroup)}: {pages * page_size / 2**20:,.1f} MiB")
    listed = sum(row["pages"] for row in folios["inodes"])
    print(f"Page cache listed for {len(folios['inodes']):,} inodes: "
          f"{listed * page_size / 2**20:,.1f} of {folios['pages'] * page_size / 2**20:,.1f} MiB, "
          f"{folios['unmatched']['pages'] * page_size / 2**20:,.1f} MiB unmatched")
    print(f"Scanned {folios['pfns_scanned']:,} struct pages in {folios['scan_seconds']:.3f}s",
          file=sys.stderr)


def print_summary(report):
    for key, row in report["coverage"].items():
        print(f"{key:7} {row['inode_bytes'] / 2**30:9.3f} GiB inode-backed, "
              f"{row['top_path_bytes'] / 2**30:9.3f} GiB with a top-inode path; "
              f"inode coverage start/end {row['inode_percent']}")
    for sb in report["superblocks"]:
        if sb["fs"] == "btrfs":
            pages = sb["btrfs_tree_pages"]
            size = f"{pages * report['page_size'] / 2**20:.1f} MiB" if pages is not None else "unknown"
            print(f"Btrfs {sb['id']!a} ({sb['device']}) tree cache {size}")
        if sb["kind"] == "internal_shmem":
            for origin, pages in sb["internal_shmem_pages"].items():
                print(f"Internal shmem {origin}: {pages * report['page_size'] / 2**20:.1f} MiB")
    if "folios" in report:
        print_folios(report)
    if "slabs" in report:
        print_slabs(report)
    if "dentries" in report:
        print_dentries(report)
    if "xarray" in report:
        print_xarray(report)
    print(f"{report['inodes_visited']:,} inodes, {report['inodes_per_second']:,.0f}/s, "
          f"{report['scan_seconds']:.2f}s scan, gaps {dict(report['gaps'])}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report")
    args = parser.parse_args()
    with open(args.report, encoding="utf-8") as stream:
        print_summary(json.load(stream))


if __name__ == "__main__":
    main()
