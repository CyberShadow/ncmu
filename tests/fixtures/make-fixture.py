#!/usr/bin/env python3
"""Regenerate model.json using only fixed, invented data."""

from collections import Counter
import json
from pathlib import Path


RAM = (
    "Btrfs metadata", "Cached files", "Compressed swap (zswap)", "Free",
    "In-memory files (tmpfs, shm)", "Kernel", "Process memory (anonymous)",
    "Reserved at boot", "Unexplained", "Unresolved cache",
)
SWAP = ("Compressed in RAM (logical)", "Observed swap entries", "On swap device", "Swap")
DIRTY = ("Cached files",)


def leaf(name, kind, size, **fields):
    return {"name": name, "bytes": size, "types": {kind: size}, **fields}


def branch(name, children, **fields):
    types = Counter()
    for child in children:
        types.update(child["types"])
    return {"name": name, "bytes": sum(types.values()), "types": dict(types),
            "children": children, **fields}


def process_tree(root, kinds, grouping, accounting):
    sizes = {"fair": (9, 4), "represented": (10, 5), "exclusive": (7, 3)}
    larger, smaller = sizes[accounting]
    names = ("fixture-alpha", "fixture-beta") if grouping == "program" else (
        "fixture-alpha (101)", "fixture-beta (102)",
    )
    return branch(root, [
        leaf(names[1], kinds[0], smaller, rss_bytes=28),
        leaf(names[0], kinds[0], larger, rss_bytes=17),
        leaf("fixture-zero-rss", kinds[0], 1),
        leaf("<unattributed>", kinds[0], 23 - larger - smaller, role="remainder"),
        leaf("<not used by any process>", kinds[-1], 6, role="outside"),
    ], rss_bytes=45)


def make_model():
    trees = {}
    for perspective, root, kinds in (
        ("ram", "RAM", RAM), ("swap", "Swap", SWAP), ("dirty", "Dirty", DIRTY),
    ):
        axes = {
            "type": branch(root, [leaf(kind, kind, 12) for kind in kinds]),
            "units": branch(root, [
                leaf("fixture.service", kinds[0], 12),
                leaf("fixture-main.service", kinds[0], 24),
            ]),
            "files": branch(root, [leaf("fixture.txt", kinds[-1], 3)]),
        }
        for grouping in ("program", "ppid"):
            for accounting in (("fair", "represented", "exclusive")
                               if perspective == "ram" else ("fair",)):
                axes[f"processes_{grouping}_{accounting}"] = process_tree(
                    root, kinds, grouping, accounting)
        trees[perspective] = axes

    cached = "Cached files"
    type_rows = trees["ram"]["type"]["children"]
    file_data = branch("File data", [
        leaf(f"fixture extent {index:03}", cached, 4)
        for index in range(100)
    ])
    type_rows[1] = branch(cached, [branch("fixture filesystem", [
        leaf("Btrfs metadata", "Btrfs metadata", 1600), file_data,
    ])])
    type_rows[3] = leaf("Free", "Free", 4096)
    trees["ram"]["type"] = branch("RAM", type_rows)
    chain = leaf("終点\x01", cached, 4)
    for depth in reversed(range(24)):
        chain = branch(f"level-{depth:02}", [chain])
    trees["ram"]["files"] = branch("RAM", [
        branch("many files", [
            leaf(f"file-{index:03}", cached, 1 + index % 2)
            for index in reversed(range(300))
        ]),
        branch("unresolved paths", [leaf("unknown inode", "Unresolved cache", 5)],
               role="remainder"),
        leaf("<7 more under RAM>", cached, 7, role="pruned", count=7),
        leaf("<not file memory>", "Free", 8, role="outside"),
        leaf("metadata", "Btrfs metadata", 6),
        chain,
    ])
    return {
        "schema_version": 2,
        "captured_at": "2000-01-01T00:00:00Z",
        "provenance": ["Synthetic fixture"],
        "trees": trees,
    }


if __name__ == "__main__":
    Path(__file__).with_name("model.json").write_text(
        json.dumps(make_model(), ensure_ascii=False, indent=1) + "\n",
        encoding="utf-8",
    )
