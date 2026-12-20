"""Fit the later disk census to the snapshot cache budget, in integer bytes."""
import argparse
from collections import Counter, defaultdict
import gzip
import json
from pathlib import Path
import sys

# Make the shared schema module available when this script runs with python -I.
sys.path.insert(0, str(Path(__file__).resolve().parent / "memory-model"))
from model_schema import (
    check_amounts, check_generated_name, check_model, check_siblings, check_tree, parse_census_date,
    dump_model, load_model,
)

CACHE = "Cached files"
META = "Btrfs metadata"
UNKNOWN = "Unresolved cache"


def set_generated_role(name, fields):
    if "_generated" in fields:
        role = fields["_generated"]
        assert role is not None, ("missing generated role", name)
        check_generated_name(name, role, (name,))
        if role != "normal":
            fields["role"] = role


def leaf(name, size, kind, **fields):
    set_generated_role(name, fields)
    node = dict(fields, name=name, bytes=size, types={kind: size})
    check_amounts(node, (name,))
    return node


def branch(name, children, /, **fields):
    set_generated_role(name, fields)
    check_siblings((child["name"] for child in children), (name,))
    children = sorted((c for c in children if c["bytes"]), key=lambda c: -c["bytes"])
    types = Counter()
    for child in children:
        types.update(child["types"])
    return dict(fields, name=name, bytes=sum(types.values()), types=dict(types), children=children)


def disk_tree(census):
    top = defaultdict(list)
    for inode in census["top_inodes"]:
        if inode["kind"] == "disk":
            top[inode["superblock"], inode["btrfs_root"]].append(inode)

    def contents(pages, inodes):
        paths = {}
        unresolved = []
        for inode in inodes:
            if inode["path_status"] == "resolved":
                *dirs, filename = inode["path"].strip("/").split("/")
                directory = paths
                for part in dirs:
                    directory = directory.setdefault((part, "dir"), {})
                key = filename, "file"
                directory[key] = directory.get(key, 0) + inode["pages"]
            else:
                unresolved.append(leaf(f"Inode {inode['inode']} ({inode['path_status']})",
                                       inode["pages"], UNKNOWN, _generated="normal"))

        def rows(directory):
            return [branch(name, rows(value)) if kind == "dir" else leaf(name, value, CACHE)
                    for (name, kind), value in directory.items()]

        smaller = pages - sum(i["pages"] for i in inodes)
        assert smaller >= 0
        return [*rows(paths), branch("Inode only", unresolved, _generated="remainder"),
                leaf("Smaller files · paths unresolved", smaller, UNKNOWN,
                     _generated="remainder")]

    filesystems = []
    for fs in census["superblocks"]:
        if fs["kind"] != "disk":
            continue
        sb = fs["superblock"]
        meta = fs["btrfs_tree_pages_in_list"]
        roots = fs["btrfs_roots"]
        data = fs["pages"] - meta
        assert data >= sum(roots.values())
        files = [branch(f"Subvolume {root}", contents(pages, top[sb, int(root)]), _generated="normal")
                 for root, pages in roots.items()]
        files.extend(contents(data - sum(roots.values()), top[sb, None]))
        mount = min((m["point"] for m in fs["mounts"]), key=lambda p: (len(p), p),
                    default=None)
        name = f"{fs['id']}  {mount}" if mount else f"{fs['id']}  ({fs['device']})"
        metadata = leaf(META, meta, META, _generated="normal")
        file_data = branch("File data", files, _generated="normal")
        filesystems.append(branch(name, [metadata, file_data], _generated="normal",
                                  filesystem=fs["fs"], device=fs["device"], mount=mount))
    result = branch(CACHE, filesystems, _generated="normal")
    check_tree(result, ("census",))
    assert result["bytes"] * census["page_size"] == census["class_bytes"].get("disk", 0)
    return result


def fit(tree, size):
    """Allocate successive cumulative page intervals in the target byte budget."""
    pages = tree["bytes"]
    if not pages:
        if size:
            raise ValueError("cannot fit an empty disk census to a nonzero disk-cache budget")
        return tree
    offset = 0

    def walk(node):
        nonlocal offset
        if node.get("children"):
            return branch(node["name"], [walk(c) for c in node["children"]], **node)
        start = offset * size // pages
        offset += node["bytes"]
        fitted = offset * size // pages - start
        return dict(node, bytes=fitted, types={next(iter(node["types"])): fitted})

    return walk(tree)


def remove_cache(node, parent_path=()):
    cache_bytes = node["types"].get(CACHE, 0)
    if not cache_bytes:
        return node
    path = (*parent_path, node["name"])
    if node.get("role") == "pruned" and cache_bytes < node["bytes"]:
        raise ValueError(f"cannot remove part of a pruned row: {path!r}")
    if node.get("children"):
        return branch(node["name"], [remove_cache(c, path) for c in node["children"]], **node)
    types = {kind: size for kind, size in node["types"].items() if kind != CACHE}
    return dict(node, bytes=sum(types.values()), types=types)


def merge(model, census, census_date=None):
    check_model(model)
    date = parse_census_date(census_date) if census_date is not None else None
    if "captured_at" in census:
        date = parse_census_date(census["captured_at"])
    if date is None:
        raise ValueError("census has no captured_at; supply --census-date")
    ram = model["trees"]["ram"]
    original = ram["type"]
    cache = next(c for c in original["children"] if c["name"] == CACHE)
    buffers = next(c for c in cache["children"] if c["name"] == "Block device buffers")
    disk = fit(disk_tree(census), cache["bytes"] - buffers["bytes"])
    replacement = branch(CACHE, [*disk["children"], buffers], _generated="normal")
    ram["type"] = branch(original["name"], [replacement, *(
        c for c in original["children"] if c is not cache)], _generated="normal")
    files = ram["files"]
    file_children = [remove_cache(child, ("ram", "files", files["name"]))
                     for child in files.get("children", ())]
    ram["files"] = branch(files["name"], [*file_children, replacement], _generated="normal")
    for axis in ("type", "files"):
        root = ram[axis]
        assert root["bytes"] == original["bytes"]
        expected = Counter(original["types"])
        replacements = {kind: root["types"].get(kind, 0) for kind in (META, UNKNOWN)}
        expected[CACHE] -= sum(replacements.values())
        expected.update(replacements)
        assert Counter(root["types"]) == expected
    model["provenance"].append(f"Cache split scaled from {date} census")
    check_model(model, finalize=True)
    return model


def read(model, census, census_date=None):
    with gzip.open(model, "rt", encoding="ascii") as source, open(census) as later:
        return merge(load_model(source), json.load(later), census_date)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model")
    parser.add_argument("census")
    parser.add_argument("output")
    parser.add_argument("--census-date", help="ISO-8601 date or zoned datetime for a census without captured_at")
    args = parser.parse_args()
    try:
        model = read(args.model, args.census, args.census_date)
    except ValueError as exc:
        parser.error(str(exc))
    with gzip.open(args.output, "xt", encoding="ascii") as output:
        dump_model(model, output)
    print("Census disk totals, RAM merge accounting, and full model invariants passed")


if __name__ == "__main__":
    main()
