#!/usr/bin/env python3
"""Summarize a model or print a subtree selected by exact child names."""

import argparse
from collections import Counter
import gzip
import json
from pathlib import Path


def human(size):
    for suffix in ("B", "KiB", "MiB", "GiB", "TiB"):
        if size < 1024 or suffix == "TiB":
            return f"{size:.3g} {suffix}"
        size /= 1024


def show(node, parent_size, depth, limit, overlap_label, indent=""):
    fraction = node["bytes"] / parent_size if parent_size else 0
    rss = f"  {overlap_label} {human(node['rss_bytes'])}" if "rss_bytes" in node else ""
    print(f"{human(node['bytes']):>11} {fraction:6.1%}  {indent}{node['name']}{rss}")
    if depth:
        children = node.get("children", [])
        for child in children[:limit]:
            show(child, node["bytes"], depth - 1, limit, overlap_label, indent + "  ")
        if len(children) > limit:
            print(f"{'':>21}{indent}  … {len(children) - limit:,} more rows")


def summarize(model):
    print(f"schema_version {model['schema_version']}")
    print(f"captured_at {model['captured_at']}")
    for source in model["provenance"]:
        print(f"provenance {source}")
    for perspective, axes in model["trees"].items():
        types = sorted({kind for root in axes.values() for kind in root["types"]})
        print(f"{perspective} types: {', '.join(types)}")
        for axis, root in axes.items():
            roles = Counter()
            pending = [root]
            while pending:
                node = pending.pop()
                roles[node.get("role", "normal")] += 1
                pending.extend(node.get("children", ()))
            counts = " ".join(f"{role}={roles[role]}" for role in (
                "normal", "remainder", "outside", "pruned"))
            print(f"{perspective}/{axis} nodes={roles.total()} {counts}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("perspective", choices=("ram", "swap", "dirty"), nargs="?")
    parser.add_argument("axis", nargs="?")
    parser.add_argument("path", nargs="*")
    parser.add_argument("--depth", type=int, default=2)
    parser.add_argument("--limit", type=int, default=15)
    args = parser.parse_intermixed_args()
    with gzip.open(args.model, "rt", encoding="ascii") as stream:
        model = json.load(stream)
    if args.perspective is None:
        summarize(model)
        return
    axes = model["trees"][args.perspective]
    if args.axis not in axes:
        parser.error(f"available axes: {', '.join(axes)}")
    selected = axes[args.axis]
    parent_size = selected["bytes"]
    for part in args.path:
        children = {child["name"]: child for child in selected.get("children", [])}
        if part not in children:
            parser.error(f"{part!r} is absent under {selected['name']!r}")
        parent_size, selected = selected["bytes"], children[part]
    overlap_label = {"ram": "RSS", "swap": "swap references", "dirty": "dirty references"}
    show(selected, parent_size, args.depth, args.limit, overlap_label[args.perspective])


if __name__ == "__main__":
    main()
