#!/usr/bin/env python3
"""Compare a model of the full scan with one of build-model.py for the same data.

usage: compare_models.py REFERENCE.json.gz NATIVE.json.gz [--refs FILE] [--show N]

REFERENCE is build-model.py's model, without a census merge. --refs is the
file ncmu-replay wrote: represented bytes must be equal, and fair bytes may
differ by one byte per page reference in the row. Without it, fair differences
are only reported. Notes, hints, kernel terms and the totals of the model and of
each block must be equal. The rows of unexplained memory and of the huge page
pool are left out and listed with their sizes. Pagemap entries that name no swap
slot, which the reference counts as slots, are listed when there are any.

build-model.py takes processes' mapped huge pages for anonymous or cached
memory, so with --refs its rows of those types may hold exactly that much more,
by service and process: in cached and in-memory rows of a file no more than the
huge pages of that file, and in anonymous rows what the files leave. The notes'
sizes from the page scan differ by the same bytes.

Two things about these pages are not recorded natively, so some moves of bytes
go unnoticed, up to the huge pages of one file: which part of them is anonymous,
so between a process's anonymous row and its row of such a file; and whether a
file's are clean, dirty or under writeback, so between those rows of the file.

The reference also counts those pages again in the huge page pool. If they come
to more than its unexplained memory, it reduces kernel counters instead, which
is reported as differences: compare data with more unexplained memory than that.

Models with mapped huge pages must be made at threshold 0: the reference
collapses small nodes by their size with the huge pages added, so it collapses
others than the native model, and the collapsed rows name no file or process.

The reference sums small files by folder only. The full scan also sums a whole
folder below the top level, a filesystem, that holds less than the threshold
into the entry of the folder above; that rule is applied to the reference's rows
here before they are compared. The reference buddy-free rows are assigned to
<root>, since a later cgroup reading cannot charge a buddy-free page.

Prints aggregates; --show prints the names of the N largest differences. Fails
if a compared row differs by more than allowed.

The model_schema module must be importable."""

import argparse
from collections import defaultdict
import gzip
import json
from pathlib import Path
import re
import sys

sys.path.append(str(Path(__file__).resolve().parent.parent / "tools" / "memory-model"))
from model_schema import check_model, decode_text, factor_rows, hierarchy_node, hierarchy_paths, load_model

SHMEM = ("In-memory files (tmpfs, shm)",)
ANONYMOUS = "Process memory (anonymous)"
# The types the reference gives mapped huge pages.
HUGE_TYPES = (ANONYMOUS, "Cached files", SHMEM[0])
UNEXPLAINED = ("Unexplained",)
HUGE_POOL = ("Kernel", "Huge page pool")
NONE, UNKNOWN, UNIDENTIFIED = ("<none>",), ("<unknown>",), ("<not identified>",)
# The columns of a row. A table of a block with separate factors has some of them.
COLUMNS = ("type", "location", "unit", "process", "file", "state")


def read(path):
    with gzip.open(path, "rt", encoding="utf-8") as stream:
        model = load_model(stream)
    check_model(model)
    return model


def factor_table(model, factor):
    """Rows as {column: path} dictionaries with their bytes."""
    trees = {tree["id"]: tree for dimension in model["dimensions"] for tree in dimension["hierarchies"]}
    paths = {name: {node: path for path, node in hierarchy_paths(tree).items()}
             for name, tree in trees.items()}
    for key, fair, represented in factor_rows(factor):
        row = {dim: paths[dim][hierarchy_node(trees[dim], value)]
               for dim, value in zip(factor["dimensions"], key)}
        yield row, fair, represented


def tables(model, reference):
    """{table name: {row key: [fair, represented]}}, in the names of the full scan."""
    result = defaultdict(lambda: defaultdict(lambda: [0, 0]))

    def add(table, row, fair, represented):
        if fair or represented:
            values = result[table][tuple(row.get(column) for column in COLUMNS)]
            values[0] += fair
            values[1] += represented

    for block in model["blocks"]:
        source = block["source"]
        factors = block["factors"]
        if source == "Unmapped disk cache":
            # The reference keeps unmapped cache apart, with its names in a
            # factor of their own, which without a census says nothing.
            if not reference:
                raise ValueError("the native model has an unmapped cache block")
            for row, _, _ in factor_table(model, factors[1]):
                if (row["type"], row["file"]) != (("Cached files", "File data"), UNKNOWN):
                    raise ValueError("the reference has file detail for unmapped cache; merge no census")
            for row, fair, represented in factor_table(model, factors[0]):
                if row["process"] == NONE:
                    row["type"], row["file"] = ("Cached files", "<not identified>"), UNIDENTIFIED
                else:
                    row["type"], row["file"] = ("Cached files", "File data"), row["process"]
                    assert row["process"] == UNKNOWN
                    row["file"] = UNIDENTIFIED
                add("Measured", row, fair, represented)
            continue
        for number, factor in enumerate(factors):
            name = source if len(factors) == 1 else f"{source}, factor {number + 1}"
            for row, fair, represented in factor_table(model, factor):
                if reference and source == "Measured" and row["type"] == SHMEM and row["process"] == NONE:
                    assert row["file"] == UNKNOWN
                    row["file"] = UNIDENTIFIED
                # The full scan keeps <unknown> for swap: a file that pages in
                # memory do not tell is not identified.
                if reference and source == "Measured" and row["file"] == UNKNOWN:
                    row["file"] = UNIDENTIFIED
                if reference and source == "Measured" and row["type"] == ("Free", "Buddy allocator"):
                    row["unit"] = ("<root>",)
                add(name, row, fair, represented)
    return result


def by_number(path):
    """A file by the device and inode that end its name."""
    number = path and re.search(r" (\[\d+:\d+\])(?: //\d+)?$", path[-1])
    return (number[1],) if number else path


def numbered(rows):
    """The rows of a table with each file by its number."""
    result = defaultdict(lambda: [0, 0])
    for key, sizes in rows.items():
        total = result[(*key[:4], by_number(key[4]), key[5])]
        total[0] += sizes[0]
        total[1] += sizes[1]
    return result


def collapse_folders(rows, threshold):
    """The rows of a table with every folder below the top level that holds less
    than `threshold` in both accountings summed into the folder above it: its
    files into the entry of smaller files there, and the bytes no file was found
    for into the entry without identity. The group of deleted files is never
    summed itself."""
    def files(path):
        counted = re.fullmatch(r"<(\d+) smaller files>", path[-1])
        return int(counted[1]) if counted else 1

    def unidentified(path):
        return path[-1] == "<not identified>"

    def whole(folder):
        return (folder in folders and folder[-1] != "<deleted, still open>"
                and max(folders[folder]) < threshold)

    folders = defaultdict(lambda: [0, 0])
    for key, sizes in rows.items():
        for length in range(2, len(key[4])):
            total = folders[key[4][:length]]
            total[0] += sizes[0]
            total[1] += sizes[1]
    parents, counts = {}, defaultdict(int)
    for path in {key[4] for key in rows}:
        summed = next((path[:length] for length in range(2, len(path) + 1) if whole(path[:length])), None)
        if summed is not None:
            parents[path] = summed[:-1]
            if not unidentified(path):
                counts[summed[:-1]] += files(path)
    # A folder that receives also has an entry of its own to add.
    for path in {key[4] for key in rows}:
        if path not in parents and path[:-1] in counts and path[-1].endswith(" smaller files>"):
            parents[path] = path[:-1]
            counts[path[:-1]] += files(path)
    result = defaultdict(lambda: [0, 0])
    for key, sizes in rows.items():
        path = key[4]
        if path in parents:
            parent = parents[path]
            path = parent + ("<not identified>" if unidentified(path)
                             else f"<{counts[parent]} smaller files>",)
        total = result[(*key[:4], path, key[5])]
        total[0] += sizes[0]
        total[1] += sizes[1]
    return result


def annotations(model):
    """The notes, hints and kernel terms by hierarchy and node path."""
    result = {}
    for dimension in model["dimensions"]:
        for tree in dimension["hierarchies"]:
            paths = {node: path for path, node in hierarchy_paths(tree).items()}
            for field in ("notes", "hints", "kernel"):
                for node, value in tree.get(field, {}).items():
                    result[tree["id"], field, paths[int(node)]] = value
    return result


def excluded(key):
    kind = key[0]
    if kind is None:
        return None
    if kind[:1] == UNEXPLAINED:
        return "Unexplained"
    if kind[:2] == HUGE_POOL:
        return "Huge page pool"
    return None


def block_totals(model):
    """[fair, represented] by block, with the reference's unmapped cache in Measured."""
    result = defaultdict(lambda: [0, 0])
    for block in model["blocks"]:
        source = "Measured" if block["source"] == "Unmapped disk cache" else block["source"]
        for i in range(2):
            result[source][i] += block["totals"][i]
    return dict(result)


def references(path):
    """What the sidecar of ncmu-replay says: the page or swap references behind
    each row by table and key, the huge pages of each (service, process) by the
    file they are mapped from, the exact sizes behind the notes, and the number
    of special swap entries and the threshold of the replay.

    The swap remainder row has no references: every reference to a slot is
    observed, so the process rows take exactly 4096 bytes of each slot in both
    models."""
    bounds = defaultdict(int)
    huge = defaultdict(lambda: defaultdict(lambda: [0, 0, 0]))
    scanned = {}
    special = threshold = 0
    with open(path, encoding="utf-8") as stream:
        for line in stream:
            row = json.loads(line)
            if "special" in row:
                special = row["special"]
                continue
            if "threshold" in row:
                threshold = row["threshold"]
                continue
            if "scanned" in row:
                scanned[row["scanned"]] = row["bytes"]
                continue
            names = {column: tuple(decode_text(name) for name in row[column])
                     for column in ("type", "unit", "process", "file")}
            names["state"] = (row["state"],)
            if row.get("huge"):
                mapped = row["mapped"] and tuple(decode_text(name) for name in row["mapped"])
                sizes = huge[names["unit"], names["process"]][mapped]
                for i, field in enumerate(("fair", "represented", "refs")):
                    sizes[i] += row[field]
                continue
            if row["swap"]:
                names.pop("unit")
                table = "Logical swap, factor 1"
            else:
                names["location"] = ("RAM",)
                table = "Measured"
            bounds[table, tuple(names.get(column) for column in COLUMNS)] += row["refs"]
    return bounds, huge, scanned, special, threshold


def match_huge(reference, native, bounds, huge):
    """Take the huge pages out of the reference's anonymous and cached rows,
    where they fit them exactly. Returns the bytes matched as anonymous and as
    file-backed, those matched by top-level type (represented), and by category
    the huge pages that the rows do not cover and what they hold beyond them."""
    matched = {"anonymous": [0, 0], "file-backed": [0, 0]}
    by_type = defaultdict(int)
    problems = defaultdict(lambda: [0, 0])
    groups = defaultdict(list)
    for key in set(reference) | set(native):
        kind, _, unit, process, _, _ = key
        if kind[0] in HUGE_TYPES:
            groups[unit, process].append(key)
    for group, files in huge.items():
        # A row without a file says so in one of two ways.
        of_files = {(UNIDENTIFIED if file is None or file == UNKNOWN else file): sizes
                    for file, sizes in files.items()}
        anonymous, backed = [], defaultdict(list)
        for key in groups[group]:
            if key[0][0] == ANONYMOUS:
                anonymous.append(key)
            elif key[4] in of_files:
                backed[key[4]].append(key)
        excess, slack = {}, {}
        for key in anonymous + [key for keys in backed.values() for key in keys]:
            old, new = reference.get(key, [0, 0]), native.get(key, [0, 0])
            excess[key] = [old[0] - new[0], old[1] - new[1]]
            slack[key] = bounds.get(("Measured", key), 0)
        huge_refs = sum(sizes[2] for sizes in of_files.values())
        found = []
        fits = all(extra[1] >= 0 and extra[0] >= -slack[key] for key, extra in excess.items())
        total = [sum(sizes[i] for sizes in of_files.values()) for i in range(2)]
        taken = [sum(extra[i] for extra in excess.values()) for i in range(2)]
        for file, keys in backed.items():
            sizes = of_files[file]
            part = [sum(excess[key][i] for key in keys) for i in range(2)]
            if part[1] > sizes[1] or part[0] > sizes[0] + sizes[2] + sum(slack[key] for key in keys):
                found.append(("beyond them in cached rows", part[0] - sizes[0], part[1] - sizes[1]))
        short = [total[i] - taken[i] for i in range(2)]
        if short[1] > 0 or short[0] > sum(slack.values()) + huge_refs:
            found.append(("not covered", max(short[0], 0), max(short[1], 0)))
        if short[1] < 0 or -short[0] > sum(slack.values()) + huge_refs:
            found.append(("beyond them", max(-short[0], 0), max(-short[1], 0)))
        if found or not fits:
            for category, fair, represented in found or [("less than native in a row", 0, 0)]:
                problems[category][0] += fair
                problems[category][1] += represented
            continue
        for key, extra in excess.items():
            sizes = matched["anonymous" if key[0][0] == ANONYMOUS else "file-backed"]
            sizes[0] += extra[0]
            sizes[1] += extra[1]
            by_type[key[0][0]] += extra[1]
            reference.pop(key, None)
            if key in native:
                reference[key] = list(native[key])
    return matched, by_type, problems


def gib(bytes_):
    return f"{bytes_ / 2 ** 30:,.1f} GiB"


def reference_annotations(annotated, rows, scanned, moved):
    """The reference's annotations in the terms of the native model."""
    result = {}
    for key, value in annotated.items():
        tree, field, path = key
        if tree == "type":
            # Mapping the unmapped cache and taking the huge pages out can leave
            # a node without rows, and the native model then has no such node.
            if not any(row[0] is not None and row[0][:len(path)] == path
                       for table in rows.values() for row in table):
                continue
            if field == "notes" and len(path) == 1 and path[0] in scanned:
                exact = scanned[path[0]]
                value = value.replace(f"scan: {gib(exact + moved.get(path[0], 0))}.", f"scan: {gib(exact)}.", 1)
        result[key] = value
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("reference")
    parser.add_argument("native")
    parser.add_argument("--refs")
    parser.add_argument("--by-number", action="store_true",
        help="compare files by device and inode alone, at threshold 0: a capture with Btrfs "
        "subvolumes or two names of one file has other paths in the reference")
    parser.add_argument("--show", type=int, default=0)
    args = parser.parse_args()
    models = read(args.reference), read(args.native)
    sides = tables(models[0], True), tables(models[1], False)
    bounds, huge, scanned, special, threshold = (
        (None, {}, {}, 0, 0) if args.refs is None else references(args.refs))
    if huge and threshold:
        sys.exit("Processes map huge pages, which can only be matched in models that collapse "
                 "nothing: compare at threshold 0.")

    if args.by_number:
        if threshold:
            sys.exit("Files can be compared by number only where none are summed.")
        sides = tuple({name: numbered(rows) for name, rows in side.items()} for side in sides)
        # The references behind rows that become one add up.
        if bounds is not None:
            summed = defaultdict(int)
            for (table, key), refs in bounds.items():
                summed[table, (*key[:4], by_number(key[4]), key[5])] += refs
            bounds = summed
        for files in huge.values():
            for file in list(files):
                if file:
                    sizes = files.pop(file)
                    total = files[by_number(file)]
                    for i in range(3):
                        total[i] += sizes[i]
    if threshold and "Measured" in sides[0]:
        sides[0]["Measured"] = collapse_folders(sides[0]["Measured"], threshold)

    failed = False
    blocks = list(map(block_totals, models))
    for name, totals in zip(("reference", "native"), blocks):
        fair, represented = (sum(sizes[i] for sizes in totals.values()) for i in range(2))
        print(f"{name}: {fair:,} fair, {represented:,} represented bytes")
    for source in sorted(set(blocks[0]) | set(blocks[1])):
        reference, native = (side.get(source, [0, 0]) for side in blocks)
        if reference != native:
            failed = True
            print(f"totals of {source} differ: reference {reference}, native {native}")
    if special:
        print(f"special swap entries, counted as slots by the reference: {special:,} "
              f"({special * 4096:,} bytes)")
    matched = {}
    moved = {}
    if huge:
        rows = sides[0]["Measured"]
        matched, moved, problems = match_huge(rows, sides[1].get("Measured", {}), bounds, huge)
        for name, (fair, represented) in matched.items():
            print(f"huge pages matched as {name}: {fair:,} fair, {represented:,} represented")
        for category, (fair, represented) in sorted(problems.items()):
            failed = True
            print(f"huge pages, {category}: {fair:,} fair, {represented:,} represented")
    expected, found = map(annotations, models)
    expected = reference_annotations(expected, sides[0], scanned, moved)
    differing = [key for key in expected.keys() | found.keys() if expected.get(key) != found.get(key)]
    print(f"notes, hints and kernel terms: {len(expected)} in the reference, {len(differing)} differ")
    if differing:
        failed = True
        for key in sorted(differing)[:args.show]:
            print(f"  {key}: reference {expected.get(key)!r}, native {found.get(key)!r}")
    left_out = defaultdict(lambda: [[0, 0, 0], [0, 0, 0]])
    worst = []
    for table in sorted(set(sides[0]) | set(sides[1])):
        rows = [side.get(table, {}) for side in sides]
        compared = represented_rows = represented_bytes = fair_rows = over = largest = allowance = 0
        for key in set(rows[0]) | set(rows[1]):
            reference, native = (side.get(key, [0, 0]) for side in rows)
            category = excluded(key)
            if category:
                for i, side in enumerate(rows):
                    if key in side:
                        sizes = left_out[category][i]
                        sizes[0] += 1
                        sizes[1] += side[key][0]
                        sizes[2] += side[key][1]
                continue
            compared += 1
            fair = native[0] - reference[0]
            represented = native[1] - reference[1]
            bound = bounds.get((table, key), 0) if bounds is not None else None
            if represented:
                represented_rows += 1
                represented_bytes += abs(represented)
            if fair:
                fair_rows += 1
                largest = max(largest, abs(fair))
                if bound is not None and abs(fair) > bound:
                    over += 1
                    allowance = max(allowance, abs(fair) - bound)
            if represented or (bound is not None and abs(fair) > bound):
                failed = True
                worst.append((max(abs(fair), abs(represented)), table, key, reference, native, bound))
        judged = ("not judged without --refs" if bounds is None
                  else f"{over} over the bound, by at most {allowance:,}")
        print(f"{table}: {compared} rows; represented differs in {represented_rows} "
              f"({represented_bytes:,} bytes); fair differs in {fair_rows} "
              f"(largest {largest:,} bytes), {judged}")
    for category, sizes in sorted(left_out.items()):
        for name, (count, fair, represented) in zip(("reference", "native"), sizes):
            print(f"left out, {category}, {name}: {count} rows, {fair:,} fair, {represented:,} represented")
    for _, table, key, reference, native, bound in sorted(worst, key=lambda r: -r[0])[:args.show]:
        names = {column: value for column, value in zip(COLUMNS, key) if value is not None}
        print(f"{table}: {names}: reference {reference}, native {native}, bound {bound}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
