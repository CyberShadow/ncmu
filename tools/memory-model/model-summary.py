#!/usr/bin/env python3
"""Summarize factor blocks and dimension totals in a schema-v3 model."""
import argparse
from collections import Counter
import gzip
import json
import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))

from model_schema import (
    Generated, ancestor_at_top, check_model, display_text, factor_rows, hierarchy_node,
    hierarchy_paths, load_model,
)


NOT_ATTRIBUTED = Generated("<not attributed>", "remainder")


def contributing_rows(factor):
    return [row for row in factor_rows(factor) if row[1] or row[2]]


def summarize(model, constraint=None, limit=10):
    views = {h["id"]: (d["id"], h) for d in model["dimensions"] for h in d["hierarchies"]}
    totals = {name: Counter() for name in views}
    if constraint:
        name, _, value = constraint.partition("=")
        if name not in views or not value:
            raise ValueError("constraint must be HIERARCHY=NAME or HIERARCHY=[JSON path components]")
        dim, tree = views[name]
        paths = hierarchy_paths(tree)
        if value.startswith("["):
            components = json.loads(value)
            if not isinstance(components, list) or not components or not all(
                isinstance(part, str) for part in components
            ):
                raise ValueError("constraint path must be a nonempty JSON array of strings")
            path = tuple(components)
        else:
            path = (value,)
        if path not in paths:
            raise ValueError(f"{name}: unknown path {value!r}")
        allowed = {node for parts, node in paths.items() if parts[:len(path)] == path}

    for block in model["blocks"]:
        chosen = selected = None
        mass = tuple(block["totals"])
        if constraint:
            selected = chosen = next(f for f in block["factors"] if dim in f["dimensions"])
            i = chosen["dimensions"].index(dim)
            contributing = contributing_rows(chosen)
            subset = [row for row in contributing if hierarchy_node(tree, row[0][i]) in allowed]
            mass = sum(r[1] for r in subset), sum(r[2] for r in subset)
            if len(subset) == len(contributing):
                chosen = None
        print(f"{display_text(block['source'])}: {mass[0]:,} fair / {mass[1]:,} represented")
        for factor in block["factors"]:
            factor_mass = block["totals"]
            count = len(factor["fair"])
            scope = "whole block"
            if factor is selected:
                factor_mass, count = mass, len(subset)
                scope = "filtered"
            columns = ", ".join(factor["dimensions"])
            print(f"  {columns} ({scope}): {count:,} rows, {factor_mass[0]:,} / {factor_mass[1]:,}")
        if not any(mass):
            continue
        for view, (dimension, hierarchy) in views.items():
            direct = Generated(hierarchy["direct_label"])
            factor = next(f for f in block["factors"] if dimension in f["dimensions"])
            i = factor["dimensions"].index(dimension)
            rows = subset if factor is chosen else contributing_rows(factor)
            values = Counter()
            for key, fair, represented in rows:
                node = ancestor_at_top(hierarchy, hierarchy_node(hierarchy, key[i]))
                label = hierarchy["name"][node] if node else direct
                values[label, 0] += fair
                values[label, 1] += represented
            if chosen is not None and factor is not chosen:
                labels = {label for label, _ in values}
                label = next(iter(labels)) if len(labels) == 1 else NOT_ATTRIBUTED
                values = Counter({(label, i): n for i, n in enumerate(mass)})
            totals[view].update(values)
    for view, values in totals.items():
        print(f"\n{view}")
        labels = {label for label, _ in values}
        names = {}
        for label in labels:
            name = label.name if isinstance(label, Generated) else label
            if name in names:
                raise ValueError(f"{view}: conflicting captured/generated identities for {name!r}")
            names[name] = label
        for name in sorted(names, key=lambda name: (-values[names[name], 0], name))[:limit]:
            label = names[name]
            if values[label, 0] or values[label, 1]:
                print(f"  {display_text(name)}: {values[label, 0]:,} / {values[label, 1]:,}")


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model")
    parser.add_argument("constraint", nargs="?",
                        type=lambda value: os.fsencode(value).decode("utf-8", "surrogateescape"))
    parser.add_argument("--limit", type=int, default=10)
    args = parser.parse_args()
    opener = gzip.open if args.model.endswith(".gz") else open
    try:
        with opener(args.model, "rt", encoding="utf-8") as stream:
            model = load_model(stream)
        check_model(model)
        summarize(model, args.constraint, args.limit)
    except ValueError as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
