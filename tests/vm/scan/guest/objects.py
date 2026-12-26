#!/usr/bin/env python3
"""Folders with known inodes and dentries, inodes without a dentry, and what a
scan has to say of them.

objects.py unnamed FACTS
    Make files on ext4, on Btrfs and in a Btrfs subvolume, whose pages stay
    cached, and write their inode numbers to FACTS. Once the caller has
    dropped the dentry cache, nothing must look them up.
objects.py setup
    Make the folders on ext4, on Btrfs and in a Btrfs subvolume, with files,
    missing names that were looked up, a file linked into two folders, and a
    removed and an unnamed file that are held open, and hold memory.
objects.py compare CENSUS FACTS MODEL...
    The object caches of each MODEL below those folders, and in the
    `<not identified>` of the two filesystems, are exactly those that
    `census.py --dentries`, run through census_modes.py, counts there: no
    folder and cache is missing, and none is there beside them. Changed copies
    of the model's rows fail.
objects.py skipped FULL SKIPPED
    SKIPPED, of a scan without the walks, has its object caches by type only,
    and what is not an object is as in FULL: the names of the cached files in
    those folders and the memory of the process that holds them. Changed copies
    of SKIPPED fail."""

import json
import mmap
import os
from pathlib import Path
import runpy
import signal
import stat
import subprocess
import sys

REPO = Path(__file__).resolve().parents[4]
sys.path[:0] = [str(REPO / "tests"), str(REPO / "tools" / "memory-model")]

import compare_models as cm

TOPS = ("/ext4/objects", "/btrfs/objects", "/subvol/objects")
SLABS = "Slab, factor 2"
SLAB_TYPE = ("Kernel", "Object caches (slab)")
ANONYMOUS = "Process memory (anonymous)"
UNIT = "objects.service"
HELD_BYTES = 8 * 1024 * 1024
# The filesystems of the folders, and the files made without a dentry in each.
MOUNTS = ("/ext4", "/btrfs", "/subvol")
UNNAMED = 300
NOT_IDENTIFIED = "<not identified>"


def unnamed(facts_path):
    facts = {}
    for mount in MOUNTS:
        os.mkdir(f"{mount}/unnamed")
        root = (None if mount == "/ext4" else int(subprocess.check_output(
            ["btrfs", "inspect-internal", "rootid", mount], text=True)))
        facts[mount] = {"root": root, "inodes": []}
        for number in range(UNNAMED):
            path = Path(f"{mount}/unnamed/f{number}")
            # Too large for Btrfs to keep beside the metadata.
            path.write_bytes(b"x" * 8192)
            facts[mount]["inodes"].append(path.stat().st_ino)
    os.sync()
    Path(facts_path).write_text(json.dumps(facts))


def setup():
    held = []
    for top in TOPS:
        for folder in ("a/deep", "b", "empty"):
            os.makedirs(f"{top}/{folder}")
        for folder, files in (("a", 20), ("a/deep", 3), ("b", 7)):
            for number in range(files):
                Path(f"{top}/{folder}/f{number}").write_text("x")
        for number in range(5):
            assert not os.path.lexists(f"{top}/a/missing{number}")
        os.link(f"{top}/a/f1", f"{top}/b/link")
        Path(f"{top}/b/gone").write_text("x")
        held.append(os.open(f"{top}/b/gone", os.O_RDONLY))
        os.unlink(f"{top}/b/gone")
        held.append(os.open(f"{top}/a/deep", os.O_TMPFILE | os.O_WRONLY))
    area = mmap.mmap(-1, HELD_BYTES, mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)
    area.madvise(mmap.MADV_NOHUGEPAGE)
    area.write(b"x" * HELD_BYTES)
    os.sync()
    # What is held open lasts as long as this process.
    subprocess.run(["systemd-notify", "--ready"], check=True)
    while True:
        signal.pause()


def object_sizes():
    lines = Path("/proc/slabinfo").read_text().splitlines()[2:]
    return {fields[0]: int(fields[3]) for fields in map(str.split, lines)}


def folders():
    """The folders under TOPS, each as (path, label of the census, path of the
    model below its filesystem)."""
    result = []
    for top in TOPS:
        mount = "/" + top.split("/")[1]
        # The subvolume is below the root of its filesystem.
        below = ("subvol",) if mount == "/subvol" else ()
        for directory, _, _ in os.walk(top):
            parts = tuple(directory.split("/")[2:])
            result.append((directory, mount, (*below, *parts)))
    return result


def mismatches(expected, found):
    """Where two tables differ, as (key, expected, found); None where a table
    has nothing."""
    return sorted(((key, expected.get(key), found.get(key))
                   for key in expected.keys() | found.keys()
                   if expected.get(key) != found.get(key)), key=str)


def object_table(rows, tops, filesystems):
    """Of the rows of the object caches, those below `tops` and those of what is
    not identified on `filesystems`, as bytes by (path, cache)."""
    result = {}
    for key, value in rows:
        kind, path = key[0], key[4]
        if (any(path[:len(top)] == top for top in tops)
                or path[0] in filesystems and path[-1] == NOT_IDENTIFIED):
            assert kind[:2] == SLAB_TYPE, key
            sums = result.setdefault((path, kind[-1]), [0, 0])
            for i in range(2):
                sums[i] += value[i]
    return result


def without_dentry(report, number, made):
    """Of superblock `number` of the census, by Btrfs subvolume, or None for
    what has none: the inodes that have no dentry, those in `made` among them.
    On ext4, which has no subvolumes, all are under None."""
    superblock = report["superblocks"][number]
    inodes = superblock["inode_slab"]
    tree = superblock["dentries"]
    # Nothing here is reached only from a root that no name leads to.
    assert not any(tree["disconnected"].values()), tree["disconnected"]

    result = {}
    for row in report["unaliased_inodes"]:
        if row["superblock"] == number:
            result.setdefault(row["btrfs_root"], []).append(row)

    # What the census lists less what it finds in the trees comes to the same:
    # every inode with a dentry was reached.
    listed = {int(root): count["inodes"] for root, count in inodes["btrfs_roots"].items()}
    reached = {int(root): count["inodes"] for root, count in tree["btrfs_roots"].items()}
    for root in (*listed, None):
        if root is None:
            count = (inodes["inodes"] - sum(listed.values())
                     - tree["connected"]["inodes"] + sum(reached.values()))
        else:
            count = listed[root] - reached.get(root, 0)
        assert count == len(result.get(root, [])), (superblock["fs"], root, count,
                                                    result.get(root))

    for root, rows in sorted(result.items(), key=str):
        ours = [row for row in rows if (root, row["inode"]) in made]
        others = sorted((row["inode"], stat.filemode(row["mode"]), row["pages"])
                        for row in rows if (root, row["inode"]) not in made)
        uncached = sum(not pages for _, _, pages in others)
        print(f"{superblock['fs']} subvolume {root}: {len(rows)} inodes without a dentry, "
              f"{len(ours)} made here, {len(others)} others, {uncached} of them without cached "
              f"pages; the first as (inode, mode, pages): {others[:3]}")
    return result


def compare(census_path, facts_path, model_paths):
    report = json.loads(Path(census_path).read_text())
    facts = json.loads(Path(facts_path).read_text())
    supers = report["superblocks"]
    merge = runpy.run_path(str(REPO / "tools" / "merge-cache-census.py"))
    # The model writes a colon where the census tool has a dash.
    labels = {number: label.replace(" \u2014 ", ": ", 1)
              for number, label in merge["superblock_labels"](supers).items()}
    rows_of = {row["path"]: row for row in report["dentries"]["top_dirs"] if row["path"]}
    sizes = object_sizes()

    # The filesystem that each mount point holds, by the row of its folder.
    mounted = {}
    for top in TOPS:
        row = rows_of[top]
        mounted["/" + top.split("/")[1]] = row["superblock"]

    # The census counts all there is below a folder and not the folder itself,
    # which the model counts in the folder above. What is in a folder itself,
    # where the model puts it, is that less the same of each folder in it.
    paths, counted = {}, {}
    for directory, mount, path in folders():
        row = rows_of.get(directory, {})
        paths[directory] = (labels[mounted[mount]], *path)
        counted[directory] = (
            sum(row.get(name, 0) for name in ("positive", "negative", "cursors")),
            row.get("inodes", 0))
    expected = {}

    def expect(path, cache, count):
        assert count >= 0, (path, cache, count)
        if count:
            expected[path, cache] = [count * sizes[cache]] * 2

    for directory, (dentries, inodes) in counted.items():
        below = [counted[child] for child in counted if os.path.dirname(child) == directory]
        cache = supers[mounted["/" + directory.split("/")[1]]]["inode_slab"]["cache"]
        expect(paths[directory], "dentry", dentries - sum(child[0] for child in below))
        expect(paths[directory], cache, inodes - sum(child[1] for child in below))
    # What the folders were made to hold: 20 files, deep with the unnamed file
    # and 3 files, and 5 names that are not there.
    for top in TOPS:
        assert counted[f"{top}/a"][0] >= 20 + 1 + 3 + 1 + 5, (top, counted)
        assert counted[f"{top}/a/deep"] == (4, 4), (top, counted)
        # 7 files, the link and the removed file. The linked inode counts in
        # one of its two folders.
        assert counted[f"{top}/b"][0] == 9, (top, counted)
        assert counted[f"{top}/a"][1] + counted[f"{top}/b"][1] == 20 + 1 + 4 + 8, (top, counted)
        assert counted[f"{top}/empty"] == (0, 0), (top, counted)

    # The files whose dentries were dropped: still without one, and cached.
    assert not any(path.startswith(f"{mount}/unnamed/") for path in rows_of
                   for mount in MOUNTS), sorted(rows_of)
    where = {}
    for number in sorted(set(mounted.values())):
        here = [mount for mount in MOUNTS if mounted[mount] == number]
        made = {(facts[mount]["root"], inode) for mount in here for inode in facts[mount]["inodes"]}
        found = without_dentry(report, number, made)
        cache = supers[number]["inode_slab"]["cache"]
        for root, rows in found.items():
            below = () if root is None else (f"<subvolume {root}>",)
            path = (labels[number], *below, NOT_IDENTIFIED)
            expect(path, cache, len(rows))
            for mount in here:
                if root != facts[mount]["root"]:
                    continue
                ours = {row["inode"] for row in rows if row["pages"]} & set(facts[mount]["inodes"])
                if len(ours) == UNNAMED:
                    assert mount not in where, (mount, where[mount], path)
                    where[mount] = path, cache
    assert set(where) == set(MOUNTS) and len({path for path, _ in where.values()}) == 3, where

    tops = [paths[top] for top in TOPS]
    filesystems = {labels[number] for number in mounted.values()}
    for model_path in model_paths:
        model = cm.read(model_path)
        assert not any(any(factor.get("reduced", [])) for block in model["blocks"]
                       if block["source"] == "Slab" for factor in block["factors"]), model_path
        rows = list(cm.tables(model, False)[SLABS].items())
        failed = mismatches(expected, object_table(rows, tops, filesystems))
        for difference in failed:
            print("FAILED (folder and cache, census bytes, model bytes):", difference)
        assert not failed, model_path
        for directory, (dentries, inodes) in counted.items():
            print(f"ok {model_path} {directory}: {dentries} dentries, {inodes} inodes")
        for mount, (path, cache) in where.items():
            count = expected[path, cache][0] // sizes[cache]
            print(f"ok {model_path} {'/'.join(path)} {cache}: census {count} inodes, "
                  f"model {count}, {UNNAMED} of them made in {mount}/unnamed")

        # The comparison has to see each of these wrong attributions.
        def under(path, cache):
            return lambda key: key[0] == (*SLAB_TYPE, cache) and key[4] == path

        def changed(select, change):
            result = [(change(key), value) if select(key) else (key, value) for key, value in rows]
            assert result != rows
            return result

        def moved(path):
            return lambda key: (*key[:4], path, *key[5:])

        a, b, deep = (paths[f"/ext4/objects/{name}"] for name in ("a", "b", "a/deep"))
        ext4_cache = where["/ext4"][1]
        mutations = []
        for top in TOPS:
            there = paths[f"{top}/b"]
            mutations.append((f"{top}/b's dentries in a folder that is not there",
                              changed(under(there, "dentry"), moved((*there, "never-existed")))))
        missing = [(key, value) for key, value in rows if key[4] != b]
        extra = [(moved((*b, "never-existed"))(key), value) for key, value in rows
                 if under(deep, "dentry")(key)]
        assert len(missing) < len(rows) and extra
        subvolume, btrfs_cache = where["/subvol"]
        mutations += [
            ("folder's dentries in the folder above",
             changed(under(deep, "dentry"), moved(deep[:-1]))),
            ("folder's inodes in a sibling folder",
             changed(under(deep, ext4_cache), moved(b))),
            ("folder on another filesystem",
             changed(under(deep, "dentry"), moved(("elsewhere", *deep[1:])))),
            ("dentries shown as inodes",
             changed(under(deep, "dentry"), lambda key: ((*SLAB_TYPE, ext4_cache), *key[1:]))),
            ("cache that is not of the folder",
             changed(lambda key: key[0] == (*SLAB_TYPE, "shmem_inode_cache")
                     and key[4][-1] == NOT_IDENTIFIED, moved(a))),
            ("missing folder", missing),
            ("extra folder", rows + extra),
            ("subvolume's inodes without a dentry in another subvolume",
             changed(under(subvolume, btrfs_cache), moved(where["/btrfs"][0]))),
        ]
        for mutation, mutated in mutations:
            found = mismatches(expected, object_table(mutated, tops, filesystems))
            assert found, mutation
            print(f"ok the comparison sees: {mutation}: {found[:2]}")


def stable(rows):
    """Of the rows of a model, what two scans have to agree on: by type, unit,
    process and file, the cached pages of the files in the folders and the
    anonymous memory of the service that holds them."""
    result = {}
    for key, value in rows:
        kind, unit, process, file = key[0], key[2], key[3], key[4]
        held = kind[0] == ANONYMOUS and unit[-1] == UNIT
        named = file is not None and ("objects",) in (file[1:2], file[2:3])
        if held or named:
            sums = result.setdefault((kind, unit, process, file), [0, 0])
            for i in range(2):
                sums[i] += value[i]
    return result


def skipped(full_path, skipped_path):
    model = cm.read(skipped_path)
    slabs = cm.tables(model, False)[SLABS]
    files = {key[4] for key in slabs}
    assert slabs and files == {("<none>",)}, (skipped_path, sorted(files)[:10])
    print(f"ok {skipped_path}: {len(slabs)} object caches by type only")

    full = stable(cm.tables(cm.read(full_path), False)["Measured"].items())
    rows = list(cm.tables(model, False)["Measured"].items())
    found = stable(rows)
    assert found == full, mismatches(full, found)[:10]
    names = {file for kind, _, _, file in found if kind[0] != ANONYMOUS}
    held = sum(value[0] for (kind, *_), value in found.items() if kind[0] == ANONYMOUS)
    # 30 files with data in each of the folders, the linked one once.
    assert len(names) >= 3 * 30 and held >= HELD_BYTES, (len(names), held)
    print(f"ok {skipped_path}: {len(names)} files and {held} anonymous bytes of {UNIT} "
          "as with the walks")

    for mutation, change in (
            ("lost file names",
             lambda key: (*key[:4], ("<not identified>",), *key[5:])),
            ("process in another service",
             lambda key: (*key[:2], ("<unknown>",), *key[3:]))):
        changed = stable((change(key), value) if stable([(key, value)]) else (key, value)
                         for key, value in rows)
        differences = mismatches(full, changed)
        assert differences, mutation
        print(f"ok the comparison sees {mutation}: {differences[0]}")


def main():
    command, *arguments = sys.argv[1:]
    if command == "unnamed":
        unnamed(*arguments)
    elif command == "setup":
        setup()
    elif command == "compare":
        compare(arguments[0], arguments[1], arguments[2:])
    else:
        assert command == "skipped", command
        skipped(*arguments)


if __name__ == "__main__":
    main()
