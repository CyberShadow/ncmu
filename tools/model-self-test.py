#!/usr/bin/env python3
"""Exercise the offline model pipeline with synthetic captures and census data."""

from collections import Counter
from contextlib import redirect_stderr, redirect_stdout
import random
from copy import deepcopy
import gzip
from itertools import permutations, product
from io import StringIO
import json
import mmap
import os
from pathlib import Path
import re
import runpy
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import numpy as np

TOOLS = Path(__file__).resolve().parent
FIXTURES = TOOLS.parent / "tests" / "fixtures"
BUILDER = runpy.run_path(str(TOOLS / "memory-model" / "build-model.py"))
MERGE = runpy.run_path(str(TOOLS / "merge-cache-census.py"))
from model_schema import (
    Captured, Decorated, Generated, captured, check_model, decode_text, dump_model,
    encode_model_text, encode_text, generated, hierarchy, intern_path, load_model,
    parse_census_date, parse_timestamp,
)

PAGE = 4096
ACCOUNTS = ("fair", "represented")
SLAB = ("Kernel", "Object caches (slab)")
DISK = ("Cached files", "File data")
METADATA = ("Cached files", "Btrfs metadata")
UNKNOWN_CACHE = ("Cached files", "<not identified>")
SHMEM = ("In-memory files (tmpfs, shm)",)
REMAINDER = "<not identified>"


def write_capture(directory, name, rows):
    with gzip.open(directory / f"{name}.jsonl.gz", "wt", encoding="utf-8") as capture:
        for row in rows:
            capture.write(json.dumps(row) + "\n")


def write_words(directory, name, words):
    with gzip.open(directory / f"{name}.bin.gz", "wb") as stream:
        stream.write(struct.pack(f"<{len(words)}Q", *words))


def synthetic_capture(directory, meminfo=(), cgroups=None, status=(), present=13, vmallocinfo=""):
    # Four anonymous pages (one shared), five unmapped file pages and four
    # free PFNs. The meminfo budget includes a slab allocation and boot reserve.
    mem = dict(MemTotal=48, MemFree=4, AnonPages=16, Cached=20, Slab=8,
               Shmem=0, SwapCached=0, Buffers=0, PageTables=0, SecPageTables=0,
               KernelStack=0, Percpu=0, VmallocUsed=0, GPUActive=0, Hugetlb=0,
               Zswap=0, Zswapped=0, SwapTotal=12, SwapFree=4) | dict(meminfo)
    globals_ = {
        "/proc/meminfo": "\n".join(f"{key}: {value} kB" for key, value in mem.items()),
        "/proc/zoneinfo": f"Node 0, zone Normal\n  start_pfn: 0\n  spanned 13\n  present {present}\n",
        "/proc/iomem": "",
        "/proc/self/mountinfo": "1 0 0:1 / /mnt rw - ext4 /dev/test rw\n",
        "/proc/slabinfo": "slabinfo - version: 2.1\n# name\n"
                          "dentry 1 1 64 64 1 : tunables 0 0 0 : slabdata 1 1 0\n"
                          "inode_cache 1 1 128 32 1 : tunables 0 0 0 : slabdata 1 1 0\n",
        "/proc/vmallocinfo": vmallocinfo,
    }
    write_capture(directory, "global", [dict(path=path, text=data) for path, data in globals_.items()])
    write_capture(directory, "cgroups",
                  cgroups or [dict(path="/", inode=1, files={"memory.stat": ""})])
    write_capture(directory, "fds", [])
    write_capture(directory, "files", [
        dict(dev=1, inode=inode, path=f"/mnt/{name}", cache=pages)
        for inode, name, pages in ((1, "large", 3), (2, "small%", 1), (3, "bad\udcff", 1))
    ])
    status = dict(status)
    write_capture(directory, "processes", [
        row | status.get(row["pid"], {}) for row in (
            dict(pid=10, comm="shell", ppid=0), dict(pid=11, comm="launcher", ppid=0),
            dict(pid=20, comm="worker", ppid=10), dict(pid=21, comm="worker", ppid=11),
        )
    ])
    offset = 0
    maps, index, words = [], [], []
    for pid, pfns, swap, name in ((10, (1, 2, 3), (32,), "[heap]"),
                                   (20, (4,), (), "[stack]"),
                                   (21, (4,), (), "[stack]")):
        end = PAGE * (1 + len(pfns) + len(swap))
        maps.append(dict(pid=pid, text=(
            f"1000-{end:x} rw-p 00000000 00:00 0 {name}\n"
            f"Rss: {4 * len(pfns)} kB\nSwap: {4 * len(swap)} kB\n"
            "Private_Hugetlb: 0 kB\nShared_Hugetlb: 0 kB\n"
        )))
        entries = len(pfns) + len(swap)
        index.append(dict(pid=pid, start=PAGE, end=end, entries=entries, offset=offset))
        offset += 8 * entries
        words.extend((1 << 63) | pfn for pfn in pfns)
        words.extend((1 << 62) | entry for entry in swap)
    write_capture(directory, "smaps", maps)
    write_capture(directory, "pagemap", index)
    write_words(directory, "pagemap", words)
    # Anonymous, cached, slab and one unclassified page after the free one.
    write_words(directory, "kpageflags", [1 << 10] + [1 << 12] * 4 + [1 << 5] * 5 + [1 << 7] * 2 + [0])
    write_words(directory, "kpagecount", [0, 1, 1, 1, 2] + [0] * 8)
    write_words(directory, "kpagecgroup", [1] * 13)


def vmalloc_areas(*areas):
    return "".join(f"0x1000-0x2000    4096 {caller}+0x0/0x1 pages={pages} vmalloc\n" for caller, pages in areas)


def build(directory, threshold):
    builder = BUILDER["build"]
    with patch.dict(builder.__globals__, CHUNK=5), redirect_stderr(StringIO()):
        return builder(directory, threshold, "2026-03-01T10:20:30Z")


def add_reductions(blocks, second_amount):
    for factor, amount in ((blocks[0]["factors"][0], (1 << 63) - 2),
                           (blocks[1]["factors"][1], second_amount)):
        factor["reduced"] = [0] * len(factor["fair"])
        factor["reduced"][0] = amount


REDUCED_OVERFLOW = "$.blocks[1].factors[1].reduced[0]: model reduced total overflow"


def folio_inode(inode, path, *rows, superblock=1, btrfs_root=5, kind="disk", generation=2):
    """A census inode. Each row is (cgroup, state, mapped pages, unmapped pages)."""
    return dict(superblock=superblock, inode=inode, generation=generation, btrfs_root=btrfs_root, kind=kind,
                path=path, rows=[list(row) for row in rows])


def census():
    def directory(path, positive, inodes):
        return dict(path=path, path_status="resolved", superblock=1, positive=positive,
                    negative=0, cursors=0, inodes=inodes, attributed_bytes=positive * 64 + inodes * 128)

    return dict(
        captured_at="2026-03-02", page_size=PAGE,
        superblocks=[dict(
            kind="disk", pages=3, superblock=1, fs="btrfs", id="sda1", device="0:35",
            btrfs_tree_pages_in_list=1,
            btrfs_roots={"5": 2}, mounts=[dict(point="/mnt", root="/volume")],
            inode_slab=dict(cache="inode_cache", attributed_bytes=5 * 128),
            dentries=dict(total=dict(positive=10, negative=0, cursors=0)),
        )],
        folios=dict(
            started_at="2026-03-02T00:00:00+00:00", states=["clean", "dirty", "writeback"], cgroups={"1": "/"},
            inodes=[
                folio_inode(17, "/mnt/doc-\udcfe%", (1, 0, 0, 1)),
                folio_inode(1, None, (1, 0, 0, 1), btrfs_root=None, kind="btrfs_metadata", generation=0),
            ],
            small=[dict(superblock=1, btrfs_root=5, kind="disk", shmem_origin=None, inodes=1,
                        rows=[[1, 0, 0, 1]])],
        ),
        slabs=dict(slabinfo=[dict(dentry=dict(objsize=64), inode_cache=dict(objsize=128))]),
        dentries=dict(top_dirs=[
            directory("/mnt/dir", 8, 4), directory("/mnt/dir/sub", 5, 3),
            directory("/mnt/dir/sub/deep", 2, 1),
        ]),
    )


def blocks(model):
    return {block["source"]: block for block in model["blocks"]}


def hierarchies(model):
    return {dim["id"]: dim["hierarchies"] for dim in model["dimensions"]}


def node_paths(tree):
    paths = [()]
    for node in range(1, len(tree["name"])):
        paths.append((*paths[tree["parent"][node]], tree["name"][node]))
    return paths


def column_paths(tree):
    paths = node_paths(tree)
    return paths if tree["leaf"] is None else [paths[node] for node in tree["leaf"]]


def named_rows(model, factor):
    trees = hierarchies(model)
    paths = [column_paths(trees[dim][0]) for dim in factor["dimensions"]]
    return {
        tuple(path[value] for path, value in zip(paths, key)): amounts
        for key, amounts in zip(zip(*factor["columns"]), zip(*(factor[a] for a in ACCOUNTS)))
    }


def disk_rows(model):
    """The unmapped disk cache by (type, file), over all units and states."""
    block = blocks(model)["Unmapped disk cache"]
    factor, = block["factors"]
    result = {}
    for (typ, _, _, _, file, _), (fair, represented) in named_rows(model, factor).items():
        old = result.get((typ, file), (0, 0))
        result[typ, file] = old[0] + fair, old[1] + represented
    return result


def marginals(model, replacements):
    result = {}
    trees = hierarchies(model)
    for block in model["blocks"]:
        for factor in block["factors"]:
            for dim, column in zip(factor["dimensions"], factor["columns"]):
                for tree in trees[dim]:
                    label = tree["id"]
                    paths = column_paths(tree)
                    counts = result[block["source"], label] = (Counter(), Counter())
                    for value, *amounts in zip(column, *(factor[a] for a in ACCOUNTS)):
                        path = paths[value]
                        path = replacements.get(label, {}).get(path, path)
                        for count, amount in zip(counts, amounts):
                            count[path] += amount
    return result


class FixtureTests(unittest.TestCase):
    def setUp(self):
        with (FIXTURES / "model.json").open() as stream:
            self.model = load_model(stream)

    def test_fixture_is_valid(self):
        check_model(self.model)

    def test_largest_reduced_total_is_valid(self):
        add_reductions(self.model["blocks"], 1)
        check_model(self.model)

    def test_reduced_total_overflow_across_blocks(self):
        add_reductions(self.model["blocks"], 2)
        with self.assertRaisesRegex(ValueError, "^" + re.escape(REDUCED_OVERFLOW) + "$"):
            check_model(self.model)

    def test_process_reference_totals_overflow(self):
        for field in ("rss_bytes", "swap_ref_bytes"):
            with self.subTest(field=field):
                processes = list(self.model["processes"].values())
                saved = processes[1][field]
                processes[1][field] = (1 << 63) - 1
                try:
                    with self.assertRaisesRegex(ValueError, field):
                        check_model(self.model)
                finally:
                    processes[1][field] = saved

    def test_fixture_regenerates_byte_for_byte(self):
        # The generator writes beside itself and loads tools relative to that location.
        with TemporaryDirectory() as temporary:
            root = Path(temporary)
            fixture_dir = root / "tests" / "fixtures"
            fixture_dir.mkdir(parents=True)
            (root / "tools").symlink_to(TOOLS, target_is_directory=True)
            generator = fixture_dir / "make-fixture.py"
            generator.write_bytes((FIXTURES / generator.name).read_bytes())
            subprocess.run([sys.executable, "-IB", generator], check=True, capture_output=True)
            self.assertEqual((fixture_dir / "model.json").read_bytes(),
                             (FIXTURES / "model.json").read_bytes())

    def assert_invalid(self, path, message):
        with self.assertRaisesRegex(ValueError, "^" + re.escape(path + ": " + message)):
            check_model(self.model)

    def test_duplicate_factor_tuple_names_both_rows(self):
        factor = self.model["blocks"][1]["factors"][1]
        duplicate = len(factor["fair"])
        for column in factor["columns"]:
            column.append(column[0])
        for account in ACCOUNTS:
            factor[account][0] -= 1
            factor[account].append(1)
        self.assert_invalid("$.blocks[1].factors[1].columns",
                            f"duplicate dimension tuple at rows 0 and {duplicate}")

    def test_factor_fair_sum(self):
        self.model["blocks"][0]["factors"][0]["fair"][0] += 1
        self.assert_invalid("$.blocks[0].factors[0].fair", "sum differs from block total")

    def test_factor_represented_sum(self):
        self.model["blocks"][0]["factors"][0]["represented"][0] += 1
        self.assert_invalid("$.blocks[0].factors[0].represented", "sum differs from block total")

    def test_missing_dimension(self):
        factor = self.model["blocks"][0]["factors"][0]
        factor["dimensions"].pop()
        factor["columns"].pop()
        self.assert_invalid("$.blocks[0].factors", "missing dimensions")

    def test_dimension_in_two_factors(self):
        first, second = self.model["blocks"][1]["factors"]
        second["dimensions"].append(first["dimensions"][0])
        second["columns"].append([first["columns"][0][0]] * len(second["fair"]))
        self.assert_invalid("$.blocks[1].factors[1].dimensions[2]", "unknown or repeated dimension")

    def test_non_topological_parent(self):
        self.model["dimensions"][0]["hierarchies"][0]["parent"][1] = 1
        self.assert_invalid("$.dimensions[0].hierarchies[0].parent[1]", "parent must precede child")

    def test_duplicate_sibling_name(self):
        tree = self.model["dimensions"][0]["hierarchies"][0]
        first, second, *_ = [i for i, parent in enumerate(tree["parent"]) if parent == 0]
        tree["name"][second] = tree["name"][first]
        self.assert_invalid(f"$.dimensions[0].hierarchies[0].name[{second}]", "duplicate sibling name")

    def test_out_of_range_column_value(self):
        dim = self.model["dimensions"][0]
        self.model["blocks"][0]["factors"][0]["columns"][0][0] = len(dim["hierarchies"][0]["name"])
        self.assert_invalid("$.blocks[0].factors[0].columns[0][0]", "value out of range")

    def test_unknown_role(self):
        self.model["dimensions"][0]["hierarchies"][0]["role"][1] = "unknown"
        self.assert_invalid("$.dimensions[0].hierarchies[0].role[1]", "unknown role")

    def test_negative_bytes(self):
        fair = self.model["blocks"][0]["factors"][0]["fair"]
        fair[1] += fair[0] + 1
        fair[0] = -1
        self.assert_invalid("$.blocks[0].factors[0].fair[0]", "expected nonnegative integer bytes")


    def test_required_metadata_and_exact_version(self):
        for key, value, message in (
            ("schema_version", 3.0, "unexpected field type"),
            ("captured_at", "tomorrow", "expected YYYY"),
            ("provenance", [7], "expected string"),
            ("processes", None, "missing required field"),
        ):
            with self.subTest(key=key):
                original = self.model[key]
                if value is None:
                    del self.model[key]
                else:
                    self.model[key] = value
                suffix = "[0]" if key == "provenance" else ""
                self.assert_invalid(f"$.{key}{suffix}", message)
                self.model[key] = original

    def test_hierarchy_root_and_hints(self):
        tree = self.model["dimensions"][0]["hierarchies"][0]
        path = "$.dimensions[0].hierarchies[0]"
        tree["name"][0] = "root"
        self.assert_invalid(path + ".name[0]", "expected empty root name")
        tree["name"][0] = ""
        tree["hints"]["999"] = ["type"]
        self.assert_invalid(path + ".hints[999]", "node ID out of range")
        del tree["hints"]["999"]
        tree["hints"]["0"] = ["unknown"]
        self.assert_invalid(path + ".hints[0][0]", "unknown hierarchy")

    def test_process_uid_is_nullable(self):
        process = self.model["processes"]["10"]
        process["uid"] = None
        check_model(self.model)
        process["uid"] = True
        self.assert_invalid("$.processes['10'].uid", "unexpected field type")

    def test_program_leaf_map_must_name_same_pid_as_process(self):
        tree, program = hierarchies(self.model)["process"]
        ordinary = [i for i, node in enumerate(tree["leaf"]) if tree["role"][node] is None]
        first, second = ordinary
        program["leaf"][first], program["leaf"][second] = program["leaf"][second], program["leaf"][first]
        self.assert_invalid(f"$.dimensions[3].hierarchies[1].leaf[{first}]",
                            "PID identity disagrees with Process leaf map")

    def test_pid_suffix_and_special_roles_match(self):
        tree, program = hierarchies(self.model)["process"]
        ordinary = next(i for i, node in enumerate(tree["leaf"]) if tree["role"][node] is None)
        special = next(i for i, node in enumerate(tree["leaf"]) if tree["role"][node] == "outside")
        self.model["processes"]["10"]["program"] = "changed"
        self.assert_invalid(f"$.dimensions[3].hierarchies[0].leaf[{ordinary}]",
                            "PID name disagrees with processes")
        self.model["processes"]["10"]["program"] = "shell"
        program["role"][program["leaf"][special]] = "remainder"
        self.assert_invalid(f"$.dimensions[3].hierarchies[1].leaf[{special}]",
                            "PID identity disagrees with Process leaf map")

    def test_one_column_value_per_ordinary_pid(self):
        tree, program = hierarchies(self.model)["process"]
        editor = tree["leaf"].index(tree["name"].index("editor (11)"))
        duplicate = len(tree["leaf"])
        tree["parent"].append(0)
        tree["name"].append("editor (11)")
        tree["role"].append(None)
        tree["leaf"].append(len(tree["name"]) - 1)
        program["leaf"].append(program["leaf"][editor])
        factor = self.model["blocks"][0]["factors"][0]
        column = factor["columns"][factor["dimensions"].index("process")]
        column[column.index(editor)] = duplicate
        self.assert_invalid(f"$.dimensions[3].hierarchies[0].leaf[{duplicate}]",
                            f"PID 11 already has column value {editor}")

    def test_zero_total_block(self):
        block = self.model["blocks"][1]
        block["totals"] = [0, 0]
        for factor in block["factors"]:
            factor["fair"] = []
            factor["represented"] = []
            factor["columns"] = [[] for _ in factor["columns"]]
        check_model(self.model)

    def test_first_discriminating_factor_on_fixture(self):
        block = blocks(self.model)["Unmapped disk cache"]

        def split(dim, depth, claimed=None):
            index, factor = next((i, f) for i, f in enumerate(block["factors"])
                                 if dim in f["dimensions"])
            column = factor["dimensions"].index(dim)
            paths = column_paths(hierarchies(self.model)[dim][0])
            groups = {paths[value][:depth] for value in factor["columns"][column]}
            if claimed is not None and claimed != index:
                return groups if len(groups) == 1 else {("<not attributed>",)}, claimed
            return groups, index if len(groups) > 1 else claimed

        self.assertEqual(split("type", 1), ({("Cached files",)}, None))
        self.assertEqual(split("type", 2), ({("Cached files", "File data")}, None))
        units, claim = split("unit", 1)
        self.assertEqual(units, {("user.slice",), ("system.slice",)})
        self.assertEqual(split("file", 1, claim), ({("<not attributed>",)}, claim))
        _, file_claim = split("file", 1)
        self.assertEqual(split("unit", 1, file_claim), ({("<not attributed>",)}, file_claim))

    def test_summary_literal_and_nested_slash_paths_with_scopes(self):
        for constraint in ("file=/", "file=/mnt", 'file=["/","documents"]'):
            with self.subTest(constraint=constraint):
                result = subprocess.run(
                    [sys.executable, "-IB", TOOLS / "memory-model" / "model-summary.py",
                     FIXTURES / "model.json", constraint], check=True,
                    capture_output=True, text=True,
                )
                self.assertIn("type, file (filtered)", result.stdout)
                self.assertIn("location, unit, process, state (whole block)", result.stdout)


    def test_location_contract_and_zero_ram(self):
        tree = hierarchies(self.model)["location"][0]
        tree["name"][1] = "Elsewhere"
        self.assert_invalid("$.dimensions[1].hierarchies[0].name", "missing RAM location")
        tree["name"][1] = "RAM"
        factor = self.model["blocks"][0]["factors"][0]
        factor["columns"][factor["dimensions"].index("location")][0] = 0
        self.assert_invalid("$.blocks[0].factors[0].columns[1][0]", "expected RAM or a Swap placement")
        self.model["blocks"] = []
        check_model(self.model)

    def test_huge_hint_key_reports_json_path(self):
        tree = hierarchies(self.model)["type"][0]
        key = "9" * 5000
        tree["hints"][key] = ["file"]
        self.assert_invalid(f"$.dimensions[0].hierarchies[0].hints[{key}]", "node ID out of range")

    def test_summary_stdout_is_utf8_under_ascii_locale(self):
        result = subprocess.run(
            [sys.executable, "-IB", "-X", "utf8=0", TOOLS / "memory-model" / "model-summary.py",
             FIXTURES / "model.json"], env=dict(os.environ, LC_ALL="C"),
            check=True, capture_output=True,
        )
        self.assertIn("editor ×1", result.stdout.decode("utf-8"))

    def test_summary_matches_raw_constraint_bytes_under_ascii_locale(self):
        tree, = hierarchies(self.model)["file"]
        tree["name"][tree["name"].index("/mnt")] = "/mnt/bad\udcff"
        with TemporaryDirectory() as temporary:
            model_path = Path(temporary) / "model.json"
            with model_path.open("w", encoding="utf-8") as stream:
                dump_model(self.model, stream)
            for raw, expected in (
                ("program=editor ×1".encode(), "editor ×1"),
                (b"file=/mnt/bad\xff", "/mnt/bad%FF: 1,400 / 1,400"),
            ):
                with self.subTest(constraint=raw):
                    result = subprocess.run(
                        [sys.executable, "-IB", "-X", "utf8=0", TOOLS / "memory-model" / "model-summary.py",
                         model_path, raw], env=dict(os.environ, LC_ALL="C"),
                        check=True, capture_output=True,
                    )
                    self.assertIn(expected, result.stdout.decode("utf-8"))

    def test_summary_labels_root_facts_and_checks_collisions(self):
        summary = runpy.run_path(str(TOOLS / "memory-model" / "model-summary.py"))["summarize"]
        factor = self.model["blocks"][1]["factors"][1]
        file = factor["columns"][factor["dimensions"].index("file")]
        file[0] = 0
        check_model(self.model)
        with redirect_stdout(output := StringIO()):
            summary(self.model)
        self.assertIn("<direct>: 2,100 / 2,200", output.getvalue().split("\nfile\n")[1])

        file_tree, = hierarchies(self.model)["file"]
        file_tree["name"][file_tree["name"].index("/mnt")] = file_tree["direct_label"]
        with redirect_stdout(StringIO()):
            with self.assertRaisesRegex(ValueError, "file: conflicting captured/generated identities"):
                summary(self.model)
        file_tree["name"][file_tree["name"].index(file_tree["direct_label"])] = "/mnt"

        file[1] = 0
        type_tree, = hierarchies(self.model)["type"]
        factor["columns"][factor["dimensions"].index("type")][1] = type_tree["name"].index("Free")
        check_model(self.model)
        with redirect_stdout(output := StringIO()):
            summary(self.model, "unit=system.slice")
        self.assertIn("<direct>: 1,500 / 1,500", output.getvalue().split("\nfile\n")[1])

    def test_summary_zero_rows_do_not_claim_or_supply_ancestors(self):
        block = self.model["blocks"][1]
        factor = block["factors"][1]
        for account in ACCOUNTS:
            factor[account][0] += factor[account][1]
            factor[account][1] = 0
        with TemporaryDirectory() as temporary:
            model_path = Path(temporary) / "model.json"
            with model_path.open("w") as stream:
                dump_model(self.model, stream)
            for constraint, dimension, expected in (
                ("unit=system.slice", "file", "  /: 1,500 / 1,500"),
                ("file=/", "unit", "  system.slice: 1,500 / 1,500"),
            ):
                result = subprocess.run(
                    [sys.executable, "-IB", TOOLS / "memory-model" / "model-summary.py",
                     model_path, constraint], check=True, capture_output=True, text=True,
                )
                part = result.stdout.split(f"\n{dimension}\n")[1].split("\n\n")[0]
                self.assertIn(expected, part)
                self.assertNotIn("<not attributed>", part)

    def test_summary_displays_invalid_utf8_byte_as_escape(self):
        tree = hierarchies(self.model)["file"][0]
        tree["name"][tree["name"].index("/mnt")] = "/mnt/bad\udcff"
        with TemporaryDirectory() as temporary:
            model_path = Path(temporary) / "model.json"
            with model_path.open("w") as stream:
                dump_model(self.model, stream)
            result = subprocess.run(
                [sys.executable, "-IB", TOOLS / "memory-model" / "model-summary.py", model_path],
                check=True, capture_output=True,
            )
        self.assertIn("/mnt/bad%FF: 1,400 / 1,400", result.stdout.decode("utf-8"))


def indexed_labels(superblocks):
    return {sb["superblock"]: f"{sb['fs']} [{sb['superblock']}]" for sb in superblocks}


class SuperblockLabelTests(unittest.TestCase):
    def superblock(self, index, fs, id_, *points):
        return dict(superblock=index, fs=fs, id=id_, device=f"0:{index}",
                    mounts=[dict(point=point, root="/") for point in points])

    def test_labels_name_device_shortest_mount_and_type(self):
        labels = MERGE["superblock_labels"]([
            self.superblock(1, "btrfs", "nvme1n1p2", "/nix/store", "/", "/home"),
            self.superblock(2, "tmpfs", "tmpfs", "/tmp"),
            self.superblock(3, "ext4", "sdb1"),
            self.superblock(4, "proc", "proc"),
            self.superblock(5, "proc", "proc"),
        ])
        self.assertEqual(labels, {
            1: "nvme1n1p2 — / (btrfs)", 2: "/tmp (tmpfs)", 3: "sdb1 — not mounted (ext4)",
            4: "not mounted (proc) [0:4]", 5: "not mounted (proc) [0:5]",
        })

    def test_merge_notes_superblock_numbers_on_its_file_node(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            model = MERGE["merge"](build(directory, 0), census())
        tree = hierarchies(model)["file"][0]
        node = node_paths(tree).index(("sda1 — /mnt (btrfs)",))
        self.assertEqual(tree["notes"][str(node)],
                         "Device 0:35. Mounted at /mnt. Paths below start at the filesystem root.")


class CaptureTests(unittest.TestCase):
    """Placement tests name superblocks by index, independently of their mounts."""

    def setUp(self):
        stub = patch.dict(MERGE["census_rows"].__globals__, superblock_labels=indexed_labels)
        stub.start()
        self.addCleanup(stub.stop)

    @classmethod
    def setUpClass(cls):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            cls.model = build(directory, 0)
            cls.pruned = build(directory, 3 * PAGE)

    def test_kernel_memory_is_split_by_process_only_where_measured(self):
        def process(cgroup, table_kb, threads):
            return dict(cgroup=f"0::{cgroup}\n", status=f"VmPTE:\t{table_kb} kB\nThreads:\t{threads}\n")

        def group(path, inode, tables, stacks):
            return dict(path=path, inode=inode, files={
                "memory.stat": f"pagetables {tables * 1024}\nkernel_stack {stacks * 1024}"})

        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(
                directory, meminfo=dict(MemTotal=200, AnonPages=8, PageTables=12, KernelStack=64, Percpu=4,
                                        VmallocUsed=64),
                vmallocinfo=vmalloc_areas(("kernel_clone", 4)) * 4,
                cgroups=[group("/", 1, 12, 64), group("/a", 2, 8, 48),
                         dict(path="/a/no-controller", inode=3, files={})],
                # PID 10 claims more page tables than the root unit holds.
                present=50, status={10: process("/", 100, 1), 20: process("/a", 2, 1),
                        21: process("/a/no-controller", 3, 1)})
            model = build(directory, 0)
        rows = named_rows(model, blocks(model)["Measured"]["factors"][0])
        found = {}
        for (typ, _, unit, process_path, _, _), (fair, represented) in rows.items():
            if typ[0] == "Kernel":
                self.assertEqual(fair, represented)
                found[typ[1], unit, process_path[-1]] = fair // 1024
        self.assertEqual(found, {
            ("Page tables", ("<root>",), "shell (10)"): 4,
            ("Page tables", ("a",), "worker (20)"): 2,
            ("Page tables", ("a",), "worker (21)"): 3,
            ("Page tables", ("a",), "<unknown>"): 3,
            ("Thread stacks", ("<root>",), "shell (10)"): 16,
            ("Thread stacks", ("a",), "worker (20)"): 16,
            ("Thread stacks", ("a",), "worker (21)"): 16,
            ("Thread stacks", ("a",), "<unknown>"): 16,
            ("Per-CPU data", ("<unknown>",), "<not owned by a process>"): 4,
        })
        for tree in hierarchies(model)["process"]:
            node = tree["name"].index("<not owned by a process>")
            self.assertIn("no owning process", tree["notes"][str(node)])

    def test_thread_stacks_are_not_counted_again_as_vmalloc(self):
        # Three stacks are in use, one is cached, and vmalloc has one other area.
        areas = vmalloc_areas(("kernel_clone", 4), ("kernel_clone", 4), ("fork_idle", 4),
                              ("vhost_task_create", 4), ("execmem_alloc", 2))
        meminfo = dict(MemTotal=200, KernelStack=48, VmallocUsed=72)
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory, meminfo=meminfo, vmallocinfo=areas, present=50)
            model = build(directory, 0)
            synthetic_capture(directory, meminfo=meminfo | dict(KernelStack=68), vmallocinfo=areas, present=50)
            with self.assertRaisesRegex(ValueError, "less than KernelStack"):
                build(directory, 0)
        vmalloc = blocks(model)["vmalloc"]
        self.assertEqual({path[-1]: fair // 1024 for (path,), (fair, _) in
                          named_rows(model, vmalloc["factors"][1]).items()},
                         {"cached thread stacks": 16, "execmem_alloc": 8})
        self.assertEqual(vmalloc["totals"], [24 * 1024] * 2)
        tree, = hierarchies(model)["type"]
        node = tree["name"].index("cached thread stacks")
        self.assertIn("exited threads", tree["notes"][str(node)])

    def test_each_factor_sums_to_block_totals(self):
        self.assertEqual(set(blocks(self.model)),
                         {"Measured", "Unmapped disk cache", "Slab", "vmalloc", "Logical swap"})
        for block in self.model["blocks"]:
            for factor in block["factors"]:
                with self.subTest(block=block["source"], dimensions=factor["dimensions"]):
                    self.assertEqual([sum(factor[a]) for a in ACCOUNTS], block["totals"])

    def test_ram_location_budget(self):
        totals = marginals(self.model, {})
        for account in range(2):
            # MemTotal is 48 KiB, plus one present page reserved at boot.
            self.assertEqual(sum(sum(n for path, n in values[account].items() if path[0] == "RAM")
                                 for (_, dim), values in totals.items() if dim == "location"),
                             48 * 1024 + PAGE)

    def test_swap_location_budget(self):
        totals = marginals(self.model, {})
        for account in range(2):
            self.assertEqual(sum(sum(n for path, n in values[account].items() if path[0] == "Swap")
                                 for (_, dim), values in totals.items() if dim == "location"),
                             (12 - 4) * 1024)

    def test_swap_device_charge_carries_through_a_group_without_a_counter(self):
        groups = [
            {"path": "/", "files": {"memory.swap.current": "32768", "memory.stat": "zswapped 16384\n"}},
            {"path": "/parent", "files": {"memory.stat": "zswapped 8192\n"}},
            {"path": "/parent/child", "files": {
                "memory.swap.current": "12288", "memory.stat": "zswapped 4096\n"}},
        ]
        self.assertEqual(BUILDER["swap_device_weights"](groups),
                         {"/": 8192, "/parent/child": 8192})

    def test_pruning_preserves_each_marginal_in_both_accountings(self):
        replacements = {
            "file": {("/mnt", leaf): ("/mnt", "<2 smaller files>")
                     for leaf in ("small% [1:2]", "bad\udcff [1:3]")},
            "process": {
                ("shell (10)", "worker (20)"): ("shell (10)", "<1 smaller PIDs>"),
                ("launcher (11)", "worker (21)"): ("launcher (11)", "<1 smaller PIDs>"),
            },
            "program": {("worker ×2", f"worker ({pid})"): ("worker ×2", "<2 smaller PIDs>")
                        for pid in (20, 21)},
        }
        before = marginals(self.model, replacements)
        after = marginals(self.pruned, {})
        self.assertEqual(before.keys(), after.keys())
        for key in before:
            with self.subTest(block=key[0], hierarchy=key[1]):
                self.assertEqual(before[key], after[key])
        fair, represented = after["Measured", "program"]
        bucket = ("worker ×2", "<2 smaller PIDs>")
        self.assertEqual((fair[bucket], represented[bucket]), (PAGE, PAGE))

    def test_generated_bucket_cannot_replace_a_captured_directory(self):
        rows = {
            (generated("Cached files", "File data"), BUILDER["RAM"], BUILDER["NA"], BUILDER["NONE"],
             captured("/mnt", "<1 smaller files>", "large"), BUILDER["NA"]): (20, 20),
            (generated("Cached files", "File data"), BUILDER["RAM"], BUILDER["NA"], BUILDER["NONE"],
             captured("/mnt", "tiny"), BUILDER["NA"]): (1, 1),
        }
        with self.assertRaisesRegex(ValueError, "conflicting captured/generated identities"):
            BUILDER["encode_blocks"]([("Measured", [(BUILDER["DIMS"], rows)])], {}, 4)

    def test_cgroup_names_remain_captured(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            write_capture(directory, "cgroups", [
                dict(path="/", inode=1, files={}),
                dict(path="/user.slice", inode=2, files={}),
                dict(path="/user.slice/<unknown>", inode=3, files={}),
            ])
            write_words(directory, "kpagecgroup", [1] * 5 + [3] + [1] * 7)
            model = build(directory, 0)
            tree = hierarchies(model)["unit"][0]
            paths = node_paths(tree)
            captured = paths.index(("user.slice", "<unknown>"))
            self.assertIsNone(tree["role"][captured])
            write_capture(directory, "cgroups", [
                dict(path="/", inode=1, files={}),
                dict(path="/<root>", inode=3, files={}),
            ])
            with self.assertRaisesRegex(ValueError, "unit hierarchy: conflicting captured/generated identities"):
                build(directory, 0)

    def test_merge_at_default_threshold(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            model = build(directory, 1024 * 1024)
        merged = MERGE["merge"](model, census())
        baseline = self.merge_census(census())
        self.assertEqual(named_rows(merged, blocks(merged)["Slab"]["factors"][1]),
                         named_rows(baseline, blocks(baseline)["Slab"]["factors"][1]))

    def merge_census(self, report):
        return MERGE["merge"](deepcopy(self.model), report)

    def test_merge_without_dentry_sections(self):
        report = census()
        del report["dentries"]
        del report["superblocks"][0]["dentries"]
        merged = self.merge_census(report)
        rows = named_rows(merged, blocks(merged)["Slab"]["factors"][1])
        self.assertEqual(rows[(*SLAB, "dentry"), ("<none>",)], (PAGE, PAGE))
        self.assertEqual(rows[(*SLAB, "inode_cache"), ("btrfs [1]", REMAINDER)], (640, 640))

    def test_merge_unknown_dentry_size_leaves_budget_unplaced(self):
        report = census()
        report["slabs"]["slabinfo"][0]["dentry"]["objsize"] = None
        merged = self.merge_census(report)
        rows = named_rows(merged, blocks(merged)["Slab"]["factors"][1])
        self.assertEqual(rows[(*SLAB, "dentry"), (REMAINDER,)], (PAGE, PAGE))
        self.assertEqual(rows[(*SLAB, "inode_cache"), ("btrfs [1]", "volume", "dir")],
                         (128, 128))
        self.assertIn("unknown kernel object sizes: dentry", merged["provenance"][-1])

    def test_merge_unknown_inode_size_leaves_budget_unplaced(self):
        report = census()
        report["superblocks"][0]["inode_slab"].update(inodes=5, attributed_bytes=None)
        report["slabs"]["slabinfo"][0]["inode_cache"]["objsize"] = None
        merged = self.merge_census(report)
        rows = named_rows(merged, blocks(merged)["Slab"]["factors"][1])
        self.assertEqual(rows[(*SLAB, "inode_cache"), (REMAINDER,)], (PAGE, PAGE))
        self.assertEqual(rows[(*SLAB, "dentry"), ("btrfs [1]", "volume", "dir")],
                         (192, 192))
        self.assertIn("unknown kernel object sizes: inode_cache", merged["provenance"][-1])

    def ranking_report(self, mounts, inode, rankings):
        report = census()
        report["superblocks"][0]["mounts"] = [
            dict(id=i, point=point, root=root) for i, (point, root) in enumerate(mounts, 1)
        ]
        report["folios"]["inodes"][0]["path"] = inode
        report["dentries"]["top_dirs"] = [
            dict(superblock=1, path=path, path_status="resolved" if path is not None else "no_connected_path",
                 positive=positive, negative=0, cursors=0, inodes=inodes,
                 attributed_bytes=positive * 64 + inodes * 128)
            for path, positive, inodes in rankings
        ]
        return report

    def assert_slab_placement(self, merged, cache, expected, budget):
        rows = named_rows(merged, blocks(merged)["Slab"]["factors"][1])
        actual = {path[1:]: amounts for (typ, path), amounts in rows.items()
                  if typ == (*SLAB, cache) and path[0] == "btrfs [1]"}
        self.assertEqual(actual, {path: (n, n) for path, n in expected.items() if n})
        self.assertEqual(tuple(map(sum, zip(*actual.values()))), (budget, budget))

    def test_single_disjoint_and_equivalent_mounts(self):
        for mounts, inode, ranking, file_parent in (
            ([("/mnt", "/A")], "/mnt/keep/doc", "/mnt/keep", ("A", "keep")),
            ([("/mnt", "/A"), ("/mnt-too", "/B")], "/mnt-too/keep/doc", "/mnt-too/keep", ("B", "keep")),
            ([("/mnt", "/A"), ("/mnt/sub", "/A/sub")], "/mnt/sub/doc", "/mnt/sub", ("A", "sub")),
        ):
            for order in permutations(mounts):
                with self.subTest(mounts=order):
                    merged = self.merge_census(self.ranking_report(order, inode, [(ranking, 5, 2)]))
                    rows = disk_rows(merged)
                    self.assertEqual(rows[DISK, ("btrfs [1]", *file_parent, "doc [17:2]")],
                                     (PAGE, PAGE))
                    self.assert_slab_placement(merged, "dentry", {file_parent: 320, (REMAINDER,): 320}, 640)
                    self.assert_slab_placement(merged, "inode_cache", {file_parent: 256, (REMAINDER,): 384}, 640)
                    self.assertNotIn("unresolved mount paths", merged["provenance"][-1])

    def test_same_root_alias_listed_after(self):
        report = self.ranking_report([("/mnt", "/"), ("/mnt/bind", "/")],
                                     "/mnt/bind/file", [("/mnt/bind", 5, 2)])
        merged = self.merge_census(report)
        rows = disk_rows(merged)
        self.assertEqual(rows[DISK, ("btrfs [1]", "bind", "file [17:2]")], (PAGE, PAGE))
        self.assert_slab_placement(merged, "dentry", {("bind",): 320, (REMAINDER,): 320}, 640)
        self.assert_slab_placement(merged, "inode_cache", {("bind",): 256, (REMAINDER,): 384}, 640)
        self.assertNotIn("unresolved mount paths", merged["provenance"][-1])

    def test_same_root_alias_listed_first(self):
        report = self.ranking_report([("/mnt/bind", "/"), ("/mnt", "/")],
                                     "/mnt/bind/file", [("/mnt/bind", 5, 2)])
        merged = self.merge_census(report)
        rows = disk_rows(merged)
        self.assertEqual(rows[DISK, ("btrfs [1]", "file [17:2]")], (PAGE, PAGE))
        self.assert_slab_placement(merged, "dentry", {(): 320, (REMAINDER,): 320}, 640)
        self.assert_slab_placement(merged, "inode_cache", {(): 256, (REMAINDER,): 384}, 640)
        report = self.ranking_report([("/canonical", "/volume"), ("/alias", "/volume")],
                                     "/alias/doc", [("/alias/subdir", 8, 4)])
        merged = self.merge_census(report)
        rows = disk_rows(merged)
        self.assertEqual(rows[DISK, ("btrfs [1]", "Subvolume 5", "<unresolved path> [17:2]")],
                         (PAGE, PAGE))
        for cache in ("dentry", "inode_cache"):
            self.assert_slab_placement(merged, cache, {
                ("<unresolved directory>",): 512, (REMAINDER,): 128,
            }, 640)
        self.assertIn("paths that changed while being read: btrfs [1] (2)", merged["provenance"][-1])

    def test_missing_mount_prefix_still_fails(self):
        report = self.ranking_report([("/mnt", "/A")], "/mnt/doc", [("/mntextra/x", 8, 4)])
        with self.assertRaisesRegex(ValueError, "matches no recorded mount root"):
            self.merge_census(report)

    def test_noncanonical_recorded_alias_for_both_census_sources(self):
        report = self.ranking_report([("/mnt", "/A"), ("/alias//deleted", "/A")],
                                     "/alias//deleted/doc", [("/alias//deleted", 8, 4)])
        merged = self.merge_census(report)
        rows = disk_rows(merged)
        self.assertEqual(rows[DISK, ("btrfs [1]", "Subvolume 5", "<unresolved path> [17:2]")],
                         (PAGE, PAGE))
        for cache in ("dentry", "inode_cache"):
            self.assert_slab_placement(merged, cache, {
                ("<unresolved directory>",): 512, (REMAINDER,): 128,
            }, 640)
        self.assertIn("unusual mounts", merged["provenance"][-1])

    def test_noncanonical_candidate_obeys_depth_for_both_census_sources(self):
        mounts = [("/m", "/old//deleted"), ("/m/n", "/B")]
        top_dir = "/m/n" + "/x" * 4095
        report = self.ranking_report(mounts, top_dir, [(top_dir, 8, 4)])
        merged = self.merge_census(report)
        path = ("B",) + ("x",) * 4095
        rows = disk_rows(merged)
        self.assertEqual(rows[DISK, ("btrfs [1]", *path[:-1], "x [17:2]")], (PAGE, PAGE))
        for cache in ("dentry", "inode_cache"):
            self.assert_slab_placement(merged, cache, {path: 512, (REMAINDER,): 128}, 640)
        self.assertNotIn("unresolved mount paths", merged["provenance"][-1])

    def test_in_depth_noncanonical_candidate_blocks_exact_placement(self):
        mounts = [("/m", "/old//deleted"), ("/m/n", "/B")]
        report = self.ranking_report(mounts, "/m/n/doc", [("/m/n/dir", 8, 4)])
        merged = self.merge_census(report)
        rows = disk_rows(merged)
        self.assertEqual(rows[DISK, ("btrfs [1]", "Subvolume 5", "<unresolved path> [17:2]")],
                         (PAGE, PAGE))
        for cache in ("dentry", "inode_cache"):
            self.assert_slab_placement(merged, cache, {
                ("<unresolved directory>",): 512, (REMAINDER,): 128,
            }, 640)

    def test_mount_inverse_respects_collector_visit_limit(self):
        mounts = [dict(point="/m", root="/A"), dict(point="/m/n", root="/B")]
        roots, unusable = MERGE["recorded_roots"](mounts, "test", set())
        path = "/m/n" + "/x" * 4095
        self.assertEqual(MERGE["placements"](path, roots, "test", unusable),
                         {("B",) + ("x",) * 4095})
        self.assertIsNone(MERGE["placements"](path + "/x", roots, "test", unusable))

    def test_nearer_recorded_root_excludes_candidate(self):
        mounts = [("/mnt", "/"), ("/mnt/other", "/sub"), ("/elsewhere", "/other")]
        report = self.ranking_report(mounts, "/mnt/other/x", [("/mnt/other", 5, 2)])
        merged = self.merge_census(report)
        disk = disk_rows(merged)
        self.assertEqual(disk[DISK, ("btrfs [1]", "sub", "x [17:2]")], (PAGE, PAGE))
        self.assert_slab_placement(merged, "dentry", {("sub",): 320, (REMAINDER,): 320}, 640)
        self.assert_slab_placement(merged, "inode_cache", {("sub",): 256, (REMAINDER,): 384}, 640)
        report["superblocks"][0]["mounts"].pop()
        merged = self.merge_census(report)
        disk = disk_rows(merged)
        self.assertEqual(disk[DISK, ("btrfs [1]", "Subvolume 5", "<unresolved path> [17:2]")],
                         (PAGE, PAGE))
        self.assert_slab_placement(merged, "dentry", {("<unresolved directory>",): 320, (REMAINDER,): 320}, 640)
        self.assert_slab_placement(merged, "inode_cache",
                                   {("<unresolved directory>",): 256, (REMAINDER,): 384}, 640)

    def test_genuine_ambiguity_rows(self):
        for mounts, prefix in (
            ([("/mnt", "/A"), ("/mnt/sub", "/B")], ("A",)),
            ([("/mnt", "/"), ("/mnt/sub", "/elsewhere")], ()),
        ):
            for order in permutations(mounts):
                with self.subTest(mounts=order):
                    report = self.ranking_report(order, "/mnt/sub/doc", [
                        ("/mnt/sub", 5, 2), ("/mnt/keep", 5, 3), ("/mnt/keep/child", 2, 1),
                    ])
                    merged = self.merge_census(report)
                    keep = (*prefix, "keep")
                    self.assert_slab_placement(merged, "dentry", {
                        keep: 192, (*keep, "child"): 128, ("<unresolved directory>",): 320,
                    }, 640)
                    self.assert_slab_placement(merged, "inode_cache", {
                        keep: 256, (*keep, "child"): 128, ("<unresolved directory>",): 256,
                    }, 640)
                    disk = disk_rows(merged)
                    self.assertEqual(disk[DISK, ("btrfs [1]", "Subvolume 5", "<unresolved path> [17:2]")],
                                     (PAGE, PAGE))

    def test_ambiguous_and_exact_must_fit_jointly(self):
        report = self.ranking_report([("/mnt", "/A"), ("/mnt/sub", "/B")],
                                     "/mnt/sub/doc", [("/mnt/sub", 7, 2), ("/mnt/keep", 5, 3)])
        self.assert_rejection(report, "btrfs [1] dentry", "btrfs [1] dentry superblock", 640, 768)

    def test_ambiguous_candidate_inside_exact_uses_minimum(self):
        mounts = [("/mnt", "/A"), ("/mnt/sub", "/B")]
        for count, unresolved in ((3, 0), (9, 64)):
            report = self.ranking_report(mounts, "/mnt/sub/doc", [("/mnt", 8, 4), ("/mnt/sub", count, 1)])
            merged = self.merge_census(report)
            self.assert_slab_placement(merged, "dentry", {
                ("A",): 512, ("<unresolved directory>",): unresolved, (REMAINDER,): 128 - unresolved,
            }, 640)
            self.assert_slab_placement(merged, "inode_cache", {("A",): 512, (REMAINDER,): 128}, 640)

        report = self.ranking_report(mounts, "/mnt/sub/doc", [
            ("/mnt", 8, 4), ("/mnt/sub", 3, 1), ("/mnt/keep", 5, 3), ("/mnt/keep/child", 2, 1),
        ])
        merged = self.merge_census(report)
        self.assert_slab_placement(merged, "dentry", {
            ("A",): 192, ("A", "keep"): 192, ("A", "keep", "child"): 128, (REMAINDER,): 128,
        }, 640)
        self.assert_slab_placement(merged, "inode_cache", {
            ("A",): 128, ("A", "keep"): 256, ("A", "keep", "child"): 128, (REMAINDER,): 128,
        }, 640)

    def test_ambiguous_candidate_containing_exact(self):
        report = self.ranking_report([("/m", "/A"), ("/m", "/B"), ("/n", "/A/keep")],
                                     "/m/doc", [("/m", 10, 5), ("/n", 5, 2)])
        merged = self.merge_census(report)
        self.assert_slab_placement(merged, "dentry", {("A", "keep"): 320, ("<unresolved directory>",): 320}, 640)
        self.assert_slab_placement(merged, "inode_cache",
                                   {("A", "keep"): 256, ("<unresolved directory>",): 384}, 640)

    def test_pathless_ranking_counts_toward_budget(self):
        for count in (9, 11):
            report = self.ranking_report([("/mnt", "/A")], "/mnt/doc",
                                         [("/mnt", 8, 4), (None, count, 3)])
            if count == 11:
                self.assert_rejection(report, "btrfs [1] dentry", "btrfs [1] dentry superblock", 640, 704)
            else:
                merged = self.merge_census(report)
                self.assert_slab_placement(merged, "dentry",
                                           {("A",): 512, ("<unresolved directory>",): 64, (REMAINDER,): 64}, 640)
                self.assert_slab_placement(merged, "inode_cache", {("A",): 512, (REMAINDER,): 128}, 640)
                self.assertIn("folders: 1 (64 B)", merged["provenance"][-1])

    def test_duplicate_rankings_keep_location_for_budget_bound(self):
        report = self.ranking_report([("/mnt", "/volume")], "/mnt/doc", [
            ("/mnt/keep", 5, 1), ("/mnt/duplicate", 7, 1), ("/mnt/duplicate", 6, 1),
        ])
        self.assert_rejection(report, "btrfs [1] dentry", "btrfs [1] dentry superblock", 640, 768)

    def test_unplaceable_mount_keeps_known_location_and_unknown_alternative(self):
        for root, unresolved, remainder in (("/B", 320, 0), ("/B//deleted", 0, 320)):
            with self.subTest(root=root):
                report = self.ranking_report([("/m", "/A"), ("/m/n/", root)], "/m/n/doc", [
                    ("/m/keep", 5, 2), ("/m/n", 5, 2),
                ])
                merged = self.merge_census(report)
                self.assert_slab_placement(merged, "dentry", {
                    ("A", "keep"): 320, ("<unresolved directory>",): unresolved,
                    (REMAINDER,): remainder,
                }, 640)
                self.assertIn("folders: 1 (", merged["provenance"][-1])
                rows = disk_rows(merged)
                self.assertEqual(rows[DISK, ("btrfs [1]", "Subvolume 5", "<unresolved path> [17:2]")],
                                 (PAGE, PAGE))

    def test_duplicate_live_rankings_are_unplaced(self):
        report = self.ranking_report([("/mnt", "/A")], "/mnt/doc",
                                     [("/mnt/dir", 8, 4), ("/mnt/dir", 6, 3), ("/mnt/dir/sub", 5, 3)])
        merged = self.merge_census(report)
        self.assert_slab_placement(merged, "dentry", {
            ("A", "dir", "sub"): 320, ("<unresolved directory>",): 192, (REMAINDER,): 128,
        }, 640)
        self.assert_slab_placement(merged, "inode_cache", {
            ("A", "dir", "sub"): 384, ("<unresolved directory>",): 128, (REMAINDER,): 128,
        }, 640)
        self.assertIn("folders listed twice: btrfs [1] (2)", merged["provenance"][-1])

    def test_noncanonical_mounts_leave_paths_unplaced(self):
        for point, root in (("/mnt", "/foo//deleted"), ("/mnt//deleted", "/A")):
            with self.subTest(mount=(point, root)):
                report = self.ranking_report([(point, root)], point + "/doc", [(point, 8, 4)])
                merged = self.merge_census(report)
                self.assert_slab_placement(merged, "dentry", {
                    ("<unresolved directory>",): 512, (REMAINDER,): 128,
                }, 640)
                self.assert_slab_placement(merged, "inode_cache", {
                    ("<unresolved directory>",): 512, (REMAINDER,): 128,
                }, 640)
                disk = disk_rows(merged)
                self.assertEqual(disk[DISK, ("btrfs [1]", "Subvolume 5", "<unresolved path> [17:2]")],
                                 (PAGE, PAGE))
                self.assertIn(f"unusual mounts: btrfs [1] mount 1 ({point!r} from {root!r})",
                              merged["provenance"][-1])

    def test_noninvertible_live_mount_roots_leave_paths_unplaced(self):
        report = self.ranking_report([("/mnt", "/A"), ("/other", "/A/sub")],
                                     "/mnt/sub/doc", [("/mnt/sub", 8, 4)])
        merged = self.merge_census(report)
        self.assert_slab_placement(merged, "dentry", {
            ("<unresolved directory>",): 512, (REMAINDER,): 128,
        }, 640)
        self.assert_slab_placement(merged, "inode_cache", {
            ("<unresolved directory>",): 512, (REMAINDER,): 128,
        }, 640)
        self.assertIn("paths that changed while being read: btrfs [1] (2)", merged["provenance"][-1])

    def test_builder_file_label_cannot_alias_directory(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            files = list(BUILDER["records"](directory / "files.jsonl.gz"))
            files.append(dict(dev=1, inode=4, path="/mnt/large [1:1]/nested", cache=2))
            write_capture(directory, "files", files)
            with self.assertRaisesRegex(ValueError, r"file hierarchy: conflicting captured/generated identities"):
                build(directory, 0)

    def test_merge_inode_label_cannot_alias_directory(self):
        report = self.ranking_report([("/mnt", "/A")], "/mnt/doc", [("/mnt/doc [17:2]", 1, 0)])
        with self.assertRaisesRegex(ValueError, r"file hierarchy: conflicting captured/generated identities"):
            self.merge_census(report)

    def test_directory_node_identity_and_generated_subvolume_collision(self):
        report = census()
        report["dentries"]["top_dirs"][1]["path"] = "/mnt/dir/<directory>"
        report["dentries"]["top_dirs"][2]["path"] = "/mnt/dir/<directory>/deep"
        merged = self.merge_census(report)
        rows = named_rows(merged, blocks(merged)["Slab"]["factors"][1])
        parent = ("btrfs [1]", "volume", "dir")
        self.assertEqual(rows[(*SLAB, "dentry"), parent], (192, 192))
        self.assertEqual(rows[(*SLAB, "dentry"), (*parent, "<directory>")], (192, 192))
        report["superblocks"][0]["mounts"][0]["root"] = "/Subvolume 5"
        with self.assertRaisesRegex(ValueError, "conflicting captured/generated identities"):
            self.merge_census(report)

    def test_merge_rejects_non_builder_shape(self):
        model = deepcopy(self.model)
        model["blocks"].reverse()
        with self.assertRaisesRegex(ValueError, r"^\$\.blocks: census merge"):
            MERGE["merge"](model, census())
        model = deepcopy(self.model)
        blocks(model)["Slab"]["factors"].reverse()
        with self.assertRaisesRegex(ValueError, r"^\$\.blocks\[2\]\.factors"):
            MERGE["merge"](model, census())
        model = deepcopy(self.model)
        tree = hierarchies(model)["file"][0]
        tree["leaf"] = list(range(len(tree["name"])))
        with self.assertRaisesRegex(ValueError, r"\.leaf: census merge requires identity mapping"):
            MERGE["merge"](model, census())

    def test_merge_null_inode_cache_without_mounts(self):
        report = census()
        sb = report["superblocks"][0]
        sb["inode_slab"] = dict(cache=None, inodes=5, attributed_bytes=None)
        sb["mounts"] = []
        report["folios"]["inodes"][0]["path"] = None
        for row in report["dentries"]["top_dirs"]:
            row.update(path=None, path_status="no_mount_in_namespace")
        merged = self.merge_census(report)
        slab = named_rows(merged, blocks(merged)["Slab"]["factors"][1])
        self.assertEqual(slab[(*SLAB, "inode_cache"), ("<none>",)], (PAGE, PAGE))
        rows = disk_rows(merged)
        prefix = ("btrfs [1]", "Subvolume 5")
        unresolved = (*prefix, "<unresolved path> [17:2]")
        self.assertEqual(rows[DISK, unresolved], (PAGE, PAGE))
        self.assertEqual(rows[DISK, (*prefix, "<1 smaller files>")], (PAGE, PAGE))
        tree, = hierarchies(merged)["file"]
        self.assertEqual(tree["role"][node_paths(tree).index(unresolved)], "remainder")

    def test_merge_top_inode_and_directory_share_mount_coordinates(self):
        report = census()
        report["folios"]["inodes"][0].update(path="/mnt/dir/doc", btrfs_root=None)
        report["superblocks"][0]["btrfs_roots"] = {}
        merged = self.merge_census(report)
        tree, = hierarchies(merged)["file"]
        paths = node_paths(tree)
        parent = ("btrfs [1]", "volume", "dir")
        self.assertIn((*parent, "doc [17:2]"), paths)
        rows = named_rows(merged, blocks(merged)["Slab"]["factors"][1])
        self.assertEqual(rows[(*SLAB, "dentry"), parent], (192, 192))

    def test_merge_captured_directory_cannot_share_a_remainder_path(self):
        report = census()
        report["folios"]["inodes"][0]["path"] = "/mnt/dir/doc"
        report["superblocks"][0]["mounts"][0]["root"] = "/<not identified>"
        with self.assertRaisesRegex(ValueError, "file hierarchy: conflicting captured/generated identities"):
            self.merge_census(report)

    def test_merge_older_census_date_override(self):
        report = census()
        del report["captured_at"]
        with self.assertRaisesRegex(ValueError, "supply --census-date"):
            self.merge_census(report)
        merged = MERGE["merge"](deepcopy(self.model), report, "2026-03-02")
        self.assertIn("2026-03-02", merged["provenance"][-1])

    def test_mountinfo_preserves_filename_whitespace_and_escapes(self):
        for text, wire in (("\u0085", "\u0085"), ("\u2028", "\u2028"), ("\u00a0", "\u00a0"),
                           (" ", r"\040"), ("\t", r"\011"), ("\n", r"\012"), ("\\", r"\134")):
            with self.subTest(delimiter=wire), TemporaryDirectory() as temporary:
                directory = Path(temporary)
                synthetic_capture(directory)
                globals_ = list(BUILDER["records"](directory / "global.jsonl.gz"))
                for row in globals_:
                    if row["path"] == "/proc/self/mountinfo":
                        row["text"] = row["text"].replace("/mnt", f"/mnt/a{wire}b")
                write_capture(directory, "global", globals_)
                mount = f"/mnt/a{text}b"
                files = list(BUILDER["records"](directory / "files.jsonl.gz"))
                for row in files:
                    row["path"] = row["path"].replace("/mnt", mount)
                write_capture(directory, "files", files)
                model = build(directory, 0)
                tree, = hierarchies(model)["file"]
                self.assertIn((mount, "large [1:1]"), node_paths(tree))

    def test_uncrawled_smaps_file_matches_mount_in_kernel_spelling(self):
        for mount in ("/mnt\nreal", r"/mnt\012real", "/mnt space\ttab"):
            with self.subTest(mount=mount), TemporaryDirectory() as temporary:
                directory = Path(temporary)
                synthetic_capture(directory)
                mountinfo = (mount.replace("\\", r"\134").replace(" ", r"\040")
                             .replace("\t", r"\011").replace("\n", r"\012"))
                globals_ = list(BUILDER["records"](directory / "global.jsonl.gz"))
                for row in globals_:
                    if row["path"] == "/proc/self/mountinfo":
                        row["text"] += f"2 0 0:2 / {mountinfo} rw - ext4 /dev/mapped rw\n"
                    elif row["path"] == "/proc/meminfo":
                        row["text"] = row["text"].replace("AnonPages: 16", "AnonPages: 12").replace(
                            "Cached: 20", "Cached: 24",
                        )
                write_capture(directory, "global", globals_)
                maps = list(BUILDER["records"](directory / "smaps.jsonl.gz"))
                tail = r"doc\012printed"
                name = mount.replace("\n", r"\012") + "/" + tail
                maps[0]["text"] = maps[0]["text"].replace("00:00 0 [heap]", f"00:02 91 {name}", 1)
                write_capture(directory, "smaps", maps)
                write_words(directory, "kpageflags", [1 << 10, 1 << 5] + [1 << 12] * 3 +
                            [1 << 5] * 5 + [1 << 7] * 2 + [0])
                model = build(directory, 0)
                _, represented = marginals(model, {})["Measured", "file"]
                self.assertEqual(represented[mount, tail + " [2:91]"], PAGE)
                self.assertEqual(model["diagnostics"]["files"]["2:91"]["path"], [mount, tail])

    def test_process_cgroup_whitespace_preserves_pfn_owner(self):
        for suffix in (" ", "\u00a0"):
            with self.subTest(suffix=suffix), TemporaryDirectory() as temporary:
                directory = Path(temporary)
                synthetic_capture(directory)
                write_capture(directory, "cgroups", [
                    dict(path=path, inode=inode, files={})
                    for inode, path in enumerate(("/", "/unit", "/unit" + suffix), 1)
                ])
                processes = list(BUILDER["records"](directory / "processes.jsonl.gz"))
                for row in processes:
                    if row["pid"] in (20, 21):
                        path = "/unit" if row["pid"] == 20 else "/unit" + suffix
                        row["cgroup"] = f"0::{path}\n"
                write_capture(directory, "processes", processes)
                write_words(directory, "kpagecgroup", [1] * 4 + [3] + [1] * 8)
                model = build(directory, 0)
                self.assertEqual(model["processes"]["21"]["unit"], "/unit" + suffix)
                _, represented = marginals(model, {})["Measured", "process"]
                self.assertEqual(represented[("launcher (11)", "worker (21)")], PAGE)
                self.assertEqual(represented[("shell (10)", "worker (20)")], 0)

    def test_slab_and_vmalloc_keep_name_delimiter_bytes(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            globals_ = list(BUILDER["records"](directory / "global.jsonl.gz"))
            for row in globals_:
                if row["path"] == "/proc/slabinfo":
                    row["text"] = row["text"].replace("dentry", "dentry\u00a0cache")
                elif row["path"] == "/proc/vmallocinfo":
                    row["text"] = "0x1000-0x2000    4096 caller\u0085symbol+0x0/0x1 pages=1 vmalloc\n"
                elif row["path"] == "/proc/meminfo":
                    row["text"] = row["text"].replace("Slab: 8", "Slab: 4").replace(
                        "VmallocUsed: 0", "VmallocUsed: 4",
                    )
            write_capture(directory, "global", globals_)
            model = build(directory, 0)
            tree, = hierarchies(model)["type"]
            self.assertIn((*SLAB, "dentry\u00a0cache"), node_paths(tree))
            self.assertIn(("Kernel", "vmalloc areas", "caller\u0085symbol"), node_paths(tree))

    def test_builder_normalizes_crawled_filename_bytes(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            files = list(BUILDER["records"](directory / "files.jsonl.gz"))
            files[0]["path"] = "/mnt/\udcc3\udca9"
            write_capture(directory, "files", files)
            model = build(directory, 0)
        output = StringIO()
        dump_model(model, output)
        output.seek(0)
        restored = load_model(output)
        tree, = hierarchies(restored)["file"]
        self.assertIn(("/mnt", "é [1:1]"), node_paths(tree))

    def test_merge_normalizes_inode_and_ranking_bytes(self):
        for source in ("inode", "directory"):
            with self.subTest(source=source):
                report = census()
                if source == "inode":
                    report["folios"]["inodes"][0]["path"] = "/mnt/\udcc3\udca9"
                    expected = ("btrfs [1]", "volume", "é [17:2]")
                else:
                    for row in report["dentries"]["top_dirs"]:
                        row["path"] = row["path"].replace("/mnt/dir", "/mnt/\udcc3\udca9", 1)
                    expected = ("btrfs [1]", "volume", "é")
                merged = self.merge_census(report)
                output = StringIO()
                dump_model(merged, output)
                output.seek(0)
                tree, = hierarchies(load_model(output))["file"]
                self.assertIn(expected, node_paths(tree))

    def test_merge_normalizes_mount_points_and_roots_before_comparison(self):
        report = self.ranking_report([
            ("/m\udcc3\udca9", "/vol\udcc3\udca9"), ("/alias", "/volé"),
        ], "/mé/doc", [("/mé/dir", 8, 4)])
        merged = self.merge_census(report)
        rows = disk_rows(merged)
        self.assertEqual(rows[DISK, ("btrfs [1]", "volé", "doc [17:2]")], (PAGE, PAGE))
        self.assert_slab_placement(merged, "dentry", {("volé", "dir"): 512, (REMAINDER,): 128}, 640)

    def test_builder_reads_utf8_manifest_under_ascii_locale(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            stamp = "2026-03-01T10:20:30Z"
            (directory / "manifest.json").write_text(
                json.dumps(dict(start=stamp, hostname="café", sections=dict(
                    file_cache=dict(skipped=False), physical=dict())), ensure_ascii=False), encoding="utf-8",
            )
            output = directory / "model.json.gz"
            launcher = ("import runpy, sys; "
                        "main = runpy.run_path(sys.argv.pop(1))['main']; "
                        "main.__globals__.update(CHUNK=5); main()")
            subprocess.run(
                [sys.executable, "-IB", "-X", "utf8=0", "-c", launcher,
                 TOOLS / "memory-model" / "build-model.py", directory, output],
                env=dict(os.environ, LC_ALL="C"), check=True, capture_output=True,
            )
            with gzip.open(output, "rt", encoding="utf-8") as stream:
                model = load_model(stream)
            self.assertEqual(model["captured_at"], stamp)
            self.assertEqual(blocks(model)["Unmapped disk cache"]["totals"], [5 * PAGE] * 2)

    def test_clis_read_literal_utf8_model_and_census(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            model_path = directory / "model.json.gz"
            census_path = directory / "census.json"
            merged_path = directory / "merged.json.gz"
            wire = StringIO()
            dump_model(self.model, wire)
            utf8_model = json.dumps(json.loads(wire.getvalue()), ensure_ascii=False)
            self.assertIn("×", utf8_model)
            with gzip.open(model_path, "wt", encoding="utf-8") as stream:
                stream.write(utf8_model)
            report = census()
            report["folios"]["inodes"][0]["path"] = "/mnt/café"
            census_path.write_text(json.dumps(report, ensure_ascii=False), encoding="utf-8")
            env = dict(os.environ, LC_ALL="C")
            for tool, arguments in (
                ("memory-model/model-summary.py", (model_path,)),
                ("merge-cache-census.py", (model_path, census_path, merged_path)),
            ):
                subprocess.run([sys.executable, "-IB", "-X", "utf8=0", TOOLS / tool, *map(str, arguments)],
                               check=True, capture_output=True, env=env)
            with gzip.open(merged_path, "rt", encoding="utf-8") as stream:
                merged = load_model(stream)
            rows = disk_rows(merged)
            self.assertEqual(rows[DISK, ("sda1 — /mnt (btrfs)", "volume", "café [17:2]")], (PAGE, PAGE))

    def test_merge_adds_btrfs_metadata_file_hint(self):
        before, = hierarchies(self.model)["type"]
        self.assertNotIn("Btrfs metadata", before["name"])
        tree, = hierarchies(self.merge_census(census()))["type"]
        node = node_paths(tree).index(("Cached files", "Btrfs metadata"))
        self.assertEqual(tree["hints"][str(node)], ["file"])

    def test_merge_keeps_block_totals(self):
        merged = MERGE["merge"](deepcopy(self.model), census())
        self.assertEqual({name: block["totals"] for name, block in blocks(merged).items()},
                         {name: block["totals"] for name, block in blocks(self.model).items()})

    def test_merge_measures_disk_rows_and_marks_remainder(self):
        merged = MERGE["merge"](deepcopy(self.model), census())
        block = blocks(merged)["Unmapped disk cache"]
        filesystem = ("btrfs [1]",)
        self.assertEqual(disk_rows(merged), {
            (DISK, (*filesystem, "volume", "doc-\udcfe% [17:2]")): (PAGE, PAGE),
            (DISK, (*filesystem, "Subvolume 5", "<1 smaller files>")): (PAGE, PAGE),
            (METADATA, (*filesystem, "<metadata>")): (PAGE, PAGE),
            (UNKNOWN_CACHE, (REMAINDER,)): (2 * PAGE, 2 * PAGE),
        })
        tree, = hierarchies(merged)["file"]
        self.assertEqual(tree["role"][node_paths(tree).index((REMAINDER,))], "remainder")
        factor, = block["factors"]
        self.assertEqual([sum(factor[a]) for a in ACCOUNTS], block["totals"])
        # Every row is one joint fact.
        for typ, location, unit, process, file, state in named_rows(merged, factor):
            self.assertEqual((location, unit, process, state), (("RAM",), ("<root>",), ("<none>",), ("clean",)))

    def test_merge_uses_exclusive_directory_counts(self):
        merged = MERGE["merge"](deepcopy(self.model), census())
        slab = blocks(merged)["Slab"]
        rows = named_rows(merged, slab["factors"][1])
        for cache, size, counts, total in (("dentry", 64, (3, 3, 2), 10),
                                           ("inode_cache", 128, (1, 2, 1), 5)):
            with self.subTest(cache=cache):
                prefix = ("btrfs [1]", "volume", "dir")
                paths = [prefix, (*prefix, "sub"), (*prefix, "sub", "deep")]
                typ = (*SLAB, cache)
                self.assertEqual([rows[typ, path] for path in paths],
                                 [(count * size,) * 2 for count in counts])
                self.assertEqual(rows[typ, ("btrfs [1]", REMAINDER)],
                                 ((total - sum(counts)) * size,) * 2)
                self.assertEqual(rows[typ, (REMAINDER,)], (PAGE - total * size,) * 2)
        self.assertEqual([sum(slab["factors"][1][a]) for a in ACCOUNTS], slab["totals"])

    def merge_with_rejections(self, report):
        with redirect_stderr(warnings := StringIO()):
            merged = self.merge_census(report)
        rejected = merged["diagnostics"].get("census_rejections", [])
        self.assertTrue(rejected)
        for item in rejected:
            self.assertEqual(item["reason"], "census inconsistent with snapshot")
            self.assertIn(f"warning: {item['part']}: {item['reason']}", warnings.getvalue())
            self.assertIn(f"budget {item['budget']}, census sum {item['census_sum']}, "
                          f"excess {item['excess']}", warnings.getvalue())
        self.assertIn(f"ignored as inconsistent: {len(rejected)}", merged["provenance"][-1])
        for before, after in zip(self.model["blocks"], merged["blocks"], strict=True):
            self.assertEqual(before["totals"], after["totals"])
            for factor in after["factors"]:
                self.assertEqual([sum(factor[a]) for a in ACCOUNTS], after["totals"])
        return merged, rejected

    def assert_rejection(self, report, part, check, budget, measured):
        merged, rejected = self.merge_with_rejections(report)
        self.assertEqual(len(rejected), 1)
        self.assertEqual({key: rejected[0][key] for key in ("part", "check", "budget", "census_sum", "excess")},
                         dict(part=part, check=check, budget=budget, census_sum=measured,
                              excess=measured - budget))
        return merged, rejected[0]

    def test_merge_rejects_all_parts_over_one_shared_slab_cache_budget(self):
        report = census()
        first = report["superblocks"][0]
        first["dentries"]["total"]["positive"] = 60
        second = deepcopy(first)
        second.update(superblock=2, fs="tmpfs", kind="shmem", device="0:36")
        report["superblocks"].append(second)
        merged, rejected = self.merge_with_rejections(report)
        self.assertEqual({r["part"] for r in rejected}, {"btrfs [1] dentry", "tmpfs [2] dentry"})
        self.assertTrue(all(r["budget"] == PAGE and r["census_sum"] == 7680 for r in rejected))
        slab = named_rows(merged, blocks(merged)["Slab"]["factors"][1])
        self.assertEqual({path: amounts for (typ, path), amounts in slab.items()
                          if typ == (*SLAB, "dentry")}, {(REMAINDER,): (PAGE, PAGE)})
        self.assertIn(((*SLAB, "inode_cache"), ("btrfs [1]", "volume", "dir")), slab)
        self.assertEqual(slab[(*SLAB, "inode_cache"), ("tmpfs [2]", REMAINDER)], (640, 640))
        disk = disk_rows(merged)
        self.assertEqual(disk[METADATA, ("btrfs [1]", "<metadata>")],
                         (PAGE, PAGE))

    def test_merge_rejects_slab_cache_over_budget(self):
        report = census()
        report["superblocks"][0]["inode_slab"]["attributed_bytes"] = PAGE + 128
        merged, _ = self.assert_rejection(report, "btrfs [1] inode_cache", "Slab inode_cache", 4096, 4224)
        rows = named_rows(merged, blocks(merged)["Slab"]["factors"][1])
        self.assertEqual({path: amounts for (typ, path), amounts in rows.items()
                          if typ == (*SLAB, "inode_cache")}, {(REMAINDER,): (PAGE, PAGE)})
        self.assertIn(((*SLAB, "dentry"), ("btrfs [1]", "volume", "dir")), rows)

    def test_merge_rejects_negative_exclusive_directory_count(self):
        report = census()
        report["dentries"]["top_dirs"][0]["positive"] = 4
        merged, rejection = self.assert_rejection(
            report, "btrfs [1] dentry", "btrfs [1] dentry directory /volume/dir (positive count)", 4, 5,
        )
        self.assertEqual(rejection["units"], "objects")
        rows = named_rows(merged, blocks(merged)["Slab"]["factors"][1])
        self.assertEqual({path: amounts for (typ, path), amounts in rows.items()
                          if typ == (*SLAB, "dentry")}, {(REMAINDER,): (PAGE, PAGE)})
        self.assertIn(((*SLAB, "inode_cache"), ("btrfs [1]", "volume", "dir")), rows)

    def test_merge_rejects_directory_sum_above_superblock_total(self):
        report = census()
        report["superblocks"][0]["dentries"]["total"]["positive"] = 7
        self.assert_rejection(report, "btrfs [1] dentry", "btrfs [1] dentry superblock", 448, 512)

    def test_merge_appends_provenance(self):
        base = dict(deepcopy(self.model), provenance=["snapshot source"])
        merged = MERGE["merge"](base, census())
        self.assertEqual(merged["provenance"],
                         ["snapshot source", "Cached files listed 2026-03-02 at 00:00"])


def rewrite(directory, name, change):
    rows = list(BUILDER["records"](directory / f"{name}.jsonl.gz"))
    change(rows)
    write_capture(directory, name, rows)


class ScanTests(unittest.TestCase):
    """The page scan sizes the classes it tells apart, whatever meminfo said earlier."""

    STALE = dict(MemTotal=48, MemFree=12, AnonPages=32, Cached=4)

    def test_builder_rejects_reduced_total_overflow(self):
        builder = BUILDER["build"]
        encode_blocks = builder.__globals__["encode_blocks"]

        def encode_with_overflow(*args):
            dimensions, blocks = encode_blocks(*args)
            add_reductions(blocks, 2)
            return dimensions, blocks

        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            with patch.dict(builder.__globals__, encode_blocks=encode_with_overflow):
                with self.assertRaisesRegex(ValueError, "^" + re.escape(REDUCED_OVERFLOW) + "$"):
                    build(directory, 0)

    def test_scanned_classes_keep_their_scan_size_and_report_meminfo(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory, meminfo=self.STALE)
            model = build(directory, 0)
        sizes = Counter()
        for block in model["blocks"]:
            for factor in block["factors"]:
                if "type" in factor["dimensions"]:
                    for key, (fair, _) in named_rows(model, factor).items():
                        sizes[key[factor["dimensions"].index("type")][0]] += fair
        self.assertEqual({name: sizes[name] for name in ("Free", "Process memory (anonymous)", "Cached files")},
                         {"Free": PAGE, "Process memory (anonymous)": 4 * PAGE, "Cached files": 5 * PAGE})
        anon = model["diagnostics"]["scan_vs_meminfo"]["Process memory (anonymous)"]
        self.assertEqual(anon, dict(scan_bytes=4 * PAGE, meminfo_bytes=8 * PAGE, meminfo_fields="AnonPages"))
        tree, = hierarchies(model)["type"]
        node = node_paths(tree).index(("Cached files",))
        self.assertEqual(tree["notes"][str(node)],
                         "Sized from the physical page scan: 0.0 GiB. /proc/meminfo at 10:20 UTC said "
                         "0.0 GiB (Cached + Buffers - Shmem).")

    def test_file_page_unmapped_at_the_scan_is_not_its_earlier_readers(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            rewrite(directory, "smaps", lambda rows: rows[1].update(
                text=rows[1]["text"].replace("00:00 0 [stack]", "00:01 91 /mnt/lib")))
            rewrite(directory, "smaps", lambda rows: rows[2].update(
                text=rows[2]["text"].replace("00:00 0 [stack]", "00:01 91 /mnt/lib")))
            write_words(directory, "kpageflags",
                        [1 << 10] + [1 << 12] * 3 + [1 << 5] * 6 + [1 << 7] * 2 + [0])
            write_words(directory, "kpagecount", [0, 1, 1, 1] + [0] * 9)
            model = build(directory, 0)
        unmapped = blocks(model)["Unmapped disk cache"]
        self.assertEqual(unmapped["totals"], [6 * PAGE] * 2)
        mapped = [key for key in named_rows(model, blocks(model)["Measured"]["factors"][0])
                  if key[0][0] == "Cached files"]
        self.assertEqual(mapped, [])

    def test_page_indices_beyond_31_bits(self):
        def untouched(dtype, length):
            # Address space only: the test writes a few pages of it.
            flags = mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS | 0x4000  # MAP_NORESERVE
            return np.frombuffer(mmap.mmap(-1, length * dtype(0).itemsize, flags=flags), dtype=dtype)

        pages = 2**31 + 16
        pfn = 2**31 + 5
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            for name, row in (
                    ("smaps", dict(pid=7, text="1000-2000 rw-p 00000000 00:00 0\nRss: 4 kB\nSwap: 0 kB\n"
                                              "Private_Hugetlb: 0 kB\nShared_Hugetlb: 0 kB\n")),
                    ("pagemap", dict(pid=7, start=0x1000, end=0x2000, offset=0, entries=1))):
                with gzip.open(directory / f"{name}.jsonl.gz", "wt") as out:
                    out.write(json.dumps(row) + "\n")
            with gzip.open(directory / "pagemap.bin.gz", "wb") as out:
                out.write(struct.pack("<Q", 1 << 63 | pfn))
            observed = untouched(np.uint32, pages)
            owners = untouched(np.uint32, pages)
            charge = untouched(np.int32, pages)
            resident, _, _ = BUILDER["read_pagemap"](
                directory, [[0, pages]], observed, owners, charge, {7: {"unit": "/"}}, {"/": 0})
            self.assertEqual(observed[pfn], 1)
            self.assertEqual(resident[0][-1].tolist(), [pfn])

    def test_reading_taken_at_the_scan_replaces_the_start_meminfo(self):
        builder = BUILDER["build"]
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            synthetic_capture(directory)
            meminfo, = (row["text"] for row in BUILDER["records"](directory / "global.jsonl.gz")
                        if row["path"] == "/proc/meminfo")
            reading = dict(time="2026-03-01T10:25:00+00:00", meminfo=meminfo.replace("Slab: 8", "Slab: 4"))
            with patch.dict(builder.__globals__, CHUNK=5), redirect_stderr(StringIO()):
                model = builder(directory, 0, "2026-03-01T10:20:30Z", True, reading)
        self.assertEqual(blocks(model)["Slab"]["totals"], [PAGE] * 2)
        self.assertEqual(model["diagnostics"]["meminfo_read_at"], reading["time"])

    def test_capture_sections_record_readings_at_both_edges(self):
        capture = runpy.run_path(str(TOOLS / "memory-snapshot" / "capture.py"))
        with TemporaryDirectory() as temporary, redirect_stderr(StringIO()):
            directory = Path(temporary)
            target = capture["Capture"](directory, directory.stat(), StringIO())
            with target.part("physical"):
                pass
        readings = target.sections["physical"]
        for edge in ("before", "after"):
            parse_timestamp(readings[edge]["time"])
            self.assertIn("MemTotal:", readings[edge]["meminfo"])
            self.assertIn("nr_free_pages", readings[edge]["vmstat"])


class FolioMergeTests(unittest.TestCase):
    """Page-cache rows of the census, joined to the snapshot's units, states and mapped files."""

    def setUp(self):
        stub = patch.dict(MERGE["census_rows"].__globals__, superblock_labels=indexed_labels)
        stub.start()
        self.addCleanup(stub.stop)
        self.temporary = TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = Path(self.temporary.name)

    def report(self, *inodes, **folios):
        report = census()
        del report["dentries"]
        del report["superblocks"][0]["dentries"]
        report["folios"].update(inodes=list(inodes), small=[], **folios)
        return report

    def merge(self, model, report):
        with redirect_stderr(StringIO()):
            merged = MERGE["merge"](model, report)
        check_model(merged)
        return merged

    def cell(self, *inodes, **folios):
        """Merge the given census inodes into the root cgroup's five unmapped clean pages."""
        synthetic_capture(self.directory)
        return self.merge(build(self.directory, 0), self.report(*inodes, **folios))

    def lowered(self, merged, block="Unmapped disk cache"):
        """(file name, unit, state) to (pages kept, pages taken off) of each census row."""
        factor, = blocks(merged)[block]["factors"]
        keys = named_rows(merged, factor)
        return {(file[-1], unit[-1], state[-1]): (fair // PAGE, reduced // PAGE)
                for (_, _, unit, _, file, state), (fair, _), reduced
                in zip(keys, keys.values(), factor.get("reduced", [0] * len(keys)), strict=True)}

    def inodes(self, *pages):
        return [folio_inode(17 + i, f"/mnt/f{i}", (1, 0, 0, count)) for i, count in enumerate(pages)]

    def test_a_cell_under_its_count_is_left_as_measured(self):
        merged = self.cell(*self.inodes(2, 1))
        self.assertEqual(self.lowered(merged), {
            ("f0 [17:2]", "<root>", "clean"): (2, 0), ("f1 [18:2]", "<root>", "clean"): (1, 0),
            (REMAINDER, "<root>", "clean"): (2, 0),
        })
        factor, = blocks(merged)["Unmapped disk cache"]["factors"]
        self.assertNotIn("reduced", factor)
        self.assertNotIn("census_reductions", merged["diagnostics"])

    def test_the_excess_comes_off_the_largest_row_alone(self):
        merged = self.cell(*self.inodes(2, 4, 1))
        self.assertEqual(self.lowered(merged), {
            ("f0 [17:2]", "<root>", "clean"): (2, 0), ("f1 [18:2]", "<root>", "clean"): (2, 2),
            ("f2 [19:2]", "<root>", "clean"): (1, 0),
        })
        block = blocks(merged)["Unmapped disk cache"]
        self.assertEqual([sum(block["factors"][0][a]) for a in ACCOUNTS], [5 * PAGE] * 2)
        self.assertEqual(merged["diagnostics"]["census_reductions"], [
            dict(part="disk cache, unit /, clean", budget=5 * PAGE, census_sum=7 * PAGE, excess=2 * PAGE)])
        self.assertNotIn("census_rejections", merged["diagnostics"])

    def test_one_row_larger_than_the_count_is_cut_to_it(self):
        merged = self.cell(*self.inodes(9))
        self.assertEqual(self.lowered(merged), {("f0 [17:2]", "<root>", "clean"): (5, 4)})

    def test_an_excess_over_the_largest_row_continues_with_the_next(self):
        merged = self.cell(*self.inodes(5, 7, 6))
        self.assertEqual(self.lowered(merged), {
            ("f1 [18:2]", "<root>", "clean"): (0, 7), ("f2 [19:2]", "<root>", "clean"): (0, 6),
            ("f0 [17:2]", "<root>", "clean"): (5, 0),
        })

    def test_equal_rows_are_lowered_in_file_name_order(self):
        for order in permutations(self.inodes(4, 4)):
            with self.subTest(order=[inode["path"] for inode in order]):
                merged = self.cell(*order)
                self.assertEqual(self.lowered(merged), {
                    ("f0 [17:2]", "<root>", "clean"): (1, 3), ("f1 [18:2]", "<root>", "clean"): (4, 0),
                })

    def test_cells_are_fitted_by_unit_and_state(self):
        synthetic_capture(self.directory, cgroups=[dict(path="/", inode=1, files={"memory.stat": ""}),
                                                   dict(path="/a", inode=2, files={"memory.stat": ""})])
        dirty = 1 << 5 | 1 << 4
        write_words(self.directory, "kpageflags",
                    [1 << 10] + [1 << 12] * 4 + [dirty] + [1 << 5] * 4 + [1 << 7] * 2 + [0])
        write_words(self.directory, "kpagecgroup", [1] * 6 + [2] + [1] * 6)
        report = self.report(folio_inode(17, "/mnt/doc", (1, 0, 0, 4), (1, 1, 0, 1), (2, 0, 3, 1), (7, 0, 0, 2)),
                             cgroups={"1": "/", "2": "/a", "7": "/gone/new"})
        merged = self.merge(build(self.directory, 0), report)
        self.assertEqual(self.lowered(merged), {
            ("doc [17:2]", "<root>", "clean"): (3, 1), ("doc [17:2]", "<root>", "dirty"): (1, 0),
            ("doc [17:2]", "a", "clean"): (1, 0),
            # A cgroup the snapshot never saw has nothing to fit into.
            ("doc [17:2]", "new", "clean"): (0, 2),
        })
        self.assertEqual({(r["part"], r["budget"], r["excess"]) for r in
                          merged["diagnostics"]["census_reductions"]},
                         {("disk cache, unit /, clean", 3 * PAGE, PAGE),
                          ("disk cache, unit /gone/new, clean", 0, 2 * PAGE)})

    def test_a_lowered_row_is_of_every_dimension_or_of_type_and_file(self):
        merged = self.cell(*self.inodes(9))
        factor, = blocks(merged)["Unmapped disk cache"]["factors"]
        short = deepcopy(merged)
        blocks(short)["Unmapped disk cache"]["factors"][0]["reduced"].append(0)
        with self.assertRaisesRegex(ValueError, "reduced: wrong row count"):
            check_model(short)
        # One row of each block total in every factor, so that any set of dimensions fits.
        block = blocks(merged)["Slab"]
        location = next(f for f in block["factors"] if "location" in f["dimensions"])
        ram = location["columns"][location["dimensions"].index("location")][0]
        names = ["type", "location", "unit", "process", "file", "state"]

        def lowered(dimensions, reduced):
            rest = [name for name in names if name not in dimensions]
            block["factors"] = [
                dict(dimensions=group, columns=[[ram if name == "location" else 0] for name in group],
                     fair=[block["totals"][0]], represented=[block["totals"][1]])
                for group in (dimensions, rest) if group]
            block["factors"][0]["reduced"] = reduced
            check_model(merged)

        for dimensions in (["type", "file"], ["file", "type"], names):
            lowered(dimensions, [7])
            with self.assertRaisesRegex(ValueError, "expected nonnegative integer bytes"):
                lowered(dimensions, [-1])
            for wrong in ([], [7, 7]):
                with self.assertRaisesRegex(ValueError, "reduced: wrong row count"):
                    lowered(dimensions, wrong)
        for dimensions in (["type"], ["file"], names[:-1], ["type", "location"]):
            with self.assertRaisesRegex(ValueError,
                                        "reduced: expected a factor of all dimensions, or of type and file"):
                lowered(dimensions, [7])

    def test_unmapped_in_memory_files_are_attributed(self):
        synthetic_capture(self.directory, meminfo=dict(Shmem=4))
        write_words(self.directory, "kpageflags",
                    [1 << 10] + [1 << 12] * 4 + [1 << 5] * 4 + [1 << 5 | 1 << 14] + [1 << 7] * 2 + [0])
        report = self.report(folio_inode(3, "/tmp/x", (1, 0, 0, 1), superblock=2, btrfs_root=None, kind="shmem"))
        report["superblocks"].append(dict(superblock=2, fs="tmpfs", id="tmpfs", device="0:9", kind="shmem",
                                          mounts=[dict(point="/tmp", root="/")], btrfs_roots={},
                                          inode_slab=dict(cache=None, inodes=0, attributed_bytes=None)))
        merged = self.merge(build(self.directory, 0), report)
        factor, = blocks(merged)["Measured"]["factors"]
        self.assertEqual({(file, process): fair for (typ, _, _, process, file, _), (fair, _)
                          in named_rows(merged, factor).items() if typ == SHMEM},
                         {(("tmpfs [2]", "x [3:2]"), ("<none>",)): PAGE})

    def mapped_capture(self, name, inode=91, threshold=0):
        """A snapshot in which two processes map one cached page of a file."""
        synthetic_capture(self.directory)

        def smaps(rows):
            for row in rows[1:]:
                row["text"] = row["text"].replace("00:00 0 [stack]", f"00:01 {inode} {name}")

        rewrite(self.directory, "smaps", smaps)
        write_words(self.directory, "kpageflags",
                    [1 << 10] + [1 << 12] * 3 + [1 << 5] * 6 + [1 << 7] * 2 + [0])
        return build(self.directory, threshold)

    def mapped_files(self, model, report):
        report["superblocks"][0].update(device="0:1")
        merged = self.merge(model, report)
        tree, = hierarchies(merged)["file"]
        self.assertNotIn(("/mnt",), node_paths(tree))
        factor, = blocks(merged)["Measured"]["factors"]
        return {file for (typ, _, _, _, file, _), (fair, _) in named_rows(merged, factor).items()
                if typ == DISK and fair}, merged

    def test_mapped_and_unmapped_pages_of_one_file_share_its_node(self):
        files, merged = self.mapped_files(self.mapped_capture("/mnt/dir/lib"),
                                          self.report(folio_inode(91, "/mnt/dir/lib", (1, 0, 1, 2))))
        lib = ("btrfs [1]", "volume", "dir", "lib [91:2]")
        self.assertEqual(files, {lib})
        self.assertEqual(disk_rows(merged)[DISK, lib], (2 * PAGE, 2 * PAGE))

    def test_mapped_file_the_census_does_not_list_moves_under_its_filesystem(self):
        for name, path in (
            ("/mnt/dir/lib", ("volume", "dir", "lib [91]")),
            ("/mnt/dir/lib (deleted)", ("<deleted, still open>", "/mnt/dir/lib (deleted) [1:91]")),
        ):
            with self.subTest(name=name):
                files, _ = self.mapped_files(self.mapped_capture(name), self.report())
                self.assertEqual(files, {("btrfs [1]", *path)})

    def test_inode_match_needs_the_same_file_name(self):
        # Btrfs subvolumes can reuse an inode number.
        files, _ = self.mapped_files(self.mapped_capture("/mnt/dir/lib"),
                                     self.report(folio_inode(91, "/mnt/other", (1, 0, 0, 1))))
        self.assertEqual(files, {("btrfs [1]", "volume", "dir", "lib [91]")})

    def test_bucket_of_mapped_files_moves_with_its_directory(self):
        files, _ = self.mapped_files(self.mapped_capture("/mnt/dir/lib", threshold=1 << 20), self.report())
        self.assertEqual(files, {("btrfs [1]", "volume", "dir", "<1 smaller files>")})

    def test_census_without_page_rows_is_refused(self):
        synthetic_capture(self.directory)
        report = census()
        del report["folios"]
        with self.assertRaisesRegex(ValueError, "run census.py with --folios"):
            MERGE["merge"](build(self.directory, 0), report)


class CaptureMetadataTests(unittest.TestCase):
    def test_text_codec(self):
        faithful = "a\udcff%FF%"
        encoded = "a%FF%25FF%25"
        self.assertEqual(encode_text(faithful), encoded)
        self.assertEqual(decode_text(encoded), faithful)
        self.assertEqual(encode_text("é"), "é")
        self.assertEqual(decode_text("é"), "é")
        for invalid in ("%", "%2", "%41", "%ff"):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                decode_text(invalid)
        with self.assertRaises(UnicodeEncodeError):
            encode_text("\ud800")
        self.assertEqual(
            encode_model_text({"key%": {7: ("\udc80", "é", None, True, 1, 2.5)}}),
            {"key%25": {7: ["%80", "é", None, True, 1, 2.5]}},
        )
        with self.assertRaises(TypeError):
            encode_model_text(object())

    def test_wire_keys_and_values_report_invalid_paths(self):
        for wire, path, message in (
            ('{"provenance":["%ZZ"]}', r"\$\.provenance\[0\]", "invalid model text escape"),
            ('{"diagnostics":{"nested":{"key%":1}}}', r'\$\.diagnostics\.nested\["key%"\]',
             "invalid model text escape"),
            ('{"diagnostics":{"nested":{"same":1,"same":2}}}', r"\$\.diagnostics\.nested\.same",
             "duplicate JSON key"),
        ):
            with self.subTest(wire=wire), self.assertRaisesRegex(ValueError, rf"^{path}: {message}"):
                load_model(StringIO(wire))
        data = load_model(StringIO('{"%25FF":"literal","%FF":"byte"}'))
        self.assertEqual(data, {"%FF": "literal", "\udcff": "byte"})

    def test_wire_rejects_escaping_valid_utf8_in_names_and_keys(self):
        wire = json.loads((FIXTURES / "model.json").read_text(encoding="utf-8"))
        tree, = hierarchies(wire)["file"]
        index = len(tree["name"]) + 1
        tree["parent"].extend((0, 0))
        tree["name"].extend(("é", "%C3%A9"))
        with self.assertRaisesRegex(ValueError, rf"^\$\.dimensions\[4\]\.hierarchies\[0\]\.name\[{index}\]: non-canonical"):
            load_model(StringIO(json.dumps(wire)))
        with self.assertRaisesRegex(ValueError, r'^\$\.diagnostics\["%C3%A9"\]: non-canonical'):
            load_model(StringIO('{"diagnostics":{"é":1,"%C3%A9":2}}'))
        with self.assertRaisesRegex(ValueError, "non-canonical"):
            encode_text("\udcc3\udca9")

    def test_intern_rejects_untyped_parts(self):
        with self.assertRaisesRegex(TypeError, "expected a typed path component"):
            intern_path(hierarchy("file", "File", "6"), {}, ("x",))

    def test_identity_kinds_never_merge(self):
        markers = [
            *(BUILDER[k][0] for k in ("ROOT", "MISSING", "NONE", "UNKNOWN", "NA", "CACHE_RESIDUAL")),
            MERGE["UNIDENTIFIED"], MERGE["UNRESOLVED_DIRECTORY"],
            Generated("<1 smaller files>", "pruned", 1), Generated("<1 smaller PIDs>", "pruned", 1),
            Generated("<1 smaller entries>", "pruned", 1),
            Generated("Subvolume 5"), Generated("<metadata>"), Generated("btrfs [1]"),
            Generated("<unresolved path> [17:2]", "remainder"),
            Generated("<device 1:2>", "remainder"), Generated("<deleted, still open>", "remainder"),
            Generated("<inode 3>", "remainder"),
        ]
        pairs = [(Captured(part.name), part) for part in markers]
        pairs.extend(((Captured("x!"), Decorated("x", "!")), (Generated("x!"), Decorated("x", "!"))))
        for pair in pairs:
            for first, second in permutations(pair):
                with self.subTest(name=first.name, first=first):
                    tree, index = hierarchy("file", "File", "6"), {}
                    path = (Captured("parent"), first)
                    node = intern_path(tree, index, path)
                    self.assertEqual(intern_path(tree, index, path), node)
                    with self.assertRaisesRegex(ValueError, "conflicting captured/generated identities"):
                        intern_path(tree, index, (Captured("parent"), second))
                    self.assertNotEqual(intern_path(tree, index, (Captured("other"), second)), node)

    def test_decorated_leaves_are_prunable_generated_are_not(self):
        paths = (Decorated("file", " [1:2]"), Captured("<plain>"),
                 Generated("<inode 3> [1:3]", "remainder"))
        rows = {
            (generated("Cached files", "File data"), BUILDER["RAM"], BUILDER["NA"],
             BUILDER["NONE"], (Captured("/mnt"), part), BUILDER["NA"]): (1, 1)
            for part in paths
        }
        dims, encoded = BUILDER["encode_blocks"]([("Measured", [(BUILDER["DIMS"], rows)])], {}, 4)
        counts = {key[4]: size for key, size in named_rows(dict(dimensions=dims), encoded[0]["factors"][0]).items()}
        self.assertEqual(counts, {("/mnt", "<2 smaller files>"): (2, 2),
                                  ("/mnt", "<inode 3> [1:3]"): (1, 1)})

    def test_process_labels_are_decorated(self):
        processes = {10: dict(program="shell", ppid=0), 11: dict(program="shell (10)", ppid=10)}
        paths = BUILDER["process_paths"](processes)
        for program, parent in paths.values():
            self.assertTrue(all(type(part) is Decorated for part in (*program, *parent)))
        rows = {
            (generated("Anonymous"), BUILDER["RAM"], BUILDER["NA"], captured(str(pid)),
             BUILDER["NONE"], BUILDER["NA"]): (1, 1)
            for pid in processes
        }
        dims, _ = BUILDER["encode_blocks"]([("Measured", [(BUILDER["DIMS"], rows)])], processes, 0)
        tree, program = hierarchies(dict(dimensions=dims))["process"]
        self.assertIn(("shell (10)", "shell (10) (11)"), node_paths(tree))
        self.assertIn(("shell (10) ×1", "shell (10) (11)"), node_paths(program))

    def test_reversal_is_exact_inverse(self):
        roots_for, invert = MERGE["recorded_roots"], MERGE["placements"]
        universe = [()] + [path for depth in (1, 2, 3) for path in product("ab", repeat=depth)]
        names = {path: "/" + "/".join(path) for path in universe}
        options = list(product(universe[:7], repeat=2))

        def emit(source, roots):
            for i in range(len(source), -1, -1):
                if source[:i] in roots:
                    return roots[source[:i]] + source[i:]
            return None

        for count in (1, 2, 3):
            for mounts in product(options, repeat=count):
                reference = {}
                for point, root in mounts:
                    reference.setdefault(root, point)
                recorded = [dict(point=names[point], root=names[root]) for point, root in mounts]
                roots, unusable = roots_for(recorded, "test", set())
                self.assertFalse(unusable)
                reported = {}
                for source in universe:
                    path = emit(source, reference)
                    if path is not None:
                        reported.setdefault(path, set()).add(source)
                for path, sources in reported.items():
                    candidates = invert("/" + "/".join(path), roots, "test")
                    self.assertLessEqual(sources, candidates)
                    self.assertTrue(all(emit(candidate, reference) == path for candidate in candidates))

    def test_lower_bound_is_sound(self):
        lower_bound = MERGE["lower_bound"]
        rng = random.Random(1)
        for _ in range(3000):
            nodes = [()]
            for i in range(rng.randint(1, 12)):
                nodes.append((*rng.choice(nodes), f"n{i}"))
            own = {path: rng.randint(0, 3) for path in nodes}
            ranked = rng.sample(nodes, rng.randint(1, len(nodes)))
            exact, unplaced = {}, []
            for path in ranked:
                size = sum(n for other, n in own.items()
                           if len(other) > len(path) and other[:len(path)] == path)
                roll = rng.random()
                if roll < 0.5:
                    exact[path] = size
                else:
                    decoys = rng.sample(nodes, rng.randint(0, 2)) if roll < 0.8 else None
                    unplaced.append((None if decoys is None else {path, *decoys}, size))
            union = sum(n for other, n in own.items()
                        if any(len(other) > len(path) and other[:len(path)] == path for path in ranked))
            self.assertLessEqual(lower_bound(exact, unplaced), union)

    def test_captured_angle_brackets_are_eligible_for_pruning(self):
        rows = {
            (generated("Cached files", "File data"), BUILDER["RAM"], BUILDER["NA"], BUILDER["NONE"],
             captured("/mnt", name), BUILDER["NA"]): (1, 1)
            for name in ("<unknown>", "<plain>")
        }
        dims, encoded = BUILDER["encode_blocks"]([("Measured", [(BUILDER["DIMS"], rows)])], {}, 4)
        factor = encoded[0]["factors"][0]
        names = named_rows(dict(dimensions=dims), factor)
        key, = names
        self.assertEqual(key[4], ("/mnt", "<2 smaller files>"))
        self.assertEqual(names[key], (2, 2))

    def test_load_processes_uses_argv0_or_comm(self):
        cases = (
            ("path", {"cmdline": "/usr/local/bin/claude\0--resume\0"}, "claude"),
            ("empty", {"cmdline": ""}, " kworker "),
            ("missing", {}, " kworker "),
            ("empty argv0", {"cmdline": "\0/usr/bin/ignored\0"}, " kworker "),
            ("empty basename", {"cmdline": "/usr/local/bin/\0"}, " kworker "),
            ("login shell", {"cmdline": "-bash\0"}, "-bash"),
            ("literal escape", {"cmdline": "/usr/bin/worker-%FF\0"}, "worker-%FF"),
            ("sshd title", {"cmdline": "sshd: user@pts/0\0"}, "sshd"),
            ("colon in directory", {"cmdline": "/opt/releases: old/bin/claude\0"}, "claude"),
            ("colon in absolute filename", {"cmdline": "/usr/bin/task: runner\0"}, "task: runner"),
            ("colon in relative filename", {"cmdline": "./task: runner\0"}, "task: runner"),
            ("ambiguous relative path", {"cmdline": "team: blue/bin/worker\0"}, "team"),
        )
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            write_capture(directory, "processes", (
                dict(pid=pid, comm=" kworker \n", exe="/opt/versioned/2.1.352", **fields)
                for pid, (_, fields, _) in enumerate(cases, 1)
            ))
            processes = BUILDER["load_processes"](directory)

        for pid, (case, _, program) in enumerate(cases, 1):
            with self.subTest(case=case):
                self.assertEqual(processes[pid]["program"], program)
                self.assertEqual(processes[pid]["comm"], " kworker ")

    def test_timestamp_grammar(self):
        self.assertEqual(parse_timestamp("2026-03-01T10:20:24.1Z").microsecond, 100000)
        self.assertEqual(parse_timestamp("2026-03-01T10:20:24-07:00").utcoffset().total_seconds(),
                         -7 * 3600)
        self.assertEqual(str(parse_census_date("2026-03-01")), "2026-03-01")
        for text in ("2026-03-01T10:20:24-0700", "2026-03-01T10:20Z",
                     "2026-03-01T10:20:24,1Z", "2026-03-01T10:20:24",
                     "2026-02-30T10:20:24Z", "2026-03-01T24:20:24Z"):
            with self.subTest(text=text):
                with self.assertRaises(ValueError):
                    parse_timestamp(text)
                with self.assertRaises(ValueError):
                    parse_census_date(text)


if __name__ == "__main__":
    unittest.main()
