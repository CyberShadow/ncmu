#!/usr/bin/env python3
"""Exercise the offline model pipeline with synthetic rows and census data."""

from contextlib import contextmanager
from copy import deepcopy
import gzip
from io import StringIO
import json
from pathlib import Path
import runpy
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

TOOLS = Path(__file__).resolve().parent
BUILDER = runpy.run_path(str(TOOLS / "memory-model" / "build-model.py"))
MERGE = runpy.run_path(str(TOOLS / "merge-cache-census.py"))
from model_schema import (
    check_tree, decode_text, dump_model, encode_model_text, encode_text, load_model,
    parse_census_date, parse_timestamp,
)

Generated = BUILDER["Generated"]
Node = BUILDER["Node"]
merge = MERGE["merge"]
CACHE = MERGE["CACHE"]


def model(disk_budget):
    buffers = {"name": "Block device buffers", "bytes": 0, "types": {CACHE: 0}}
    cache = {"name": CACHE, "bytes": disk_budget, "types": {CACHE: disk_budget},
             "children": [buffers]}
    if disk_budget:
        cache["children"].append({"name": "File contents", "bytes": disk_budget,
                                  "types": {CACHE: disk_budget}})
    return {
        "schema_version": 2, "captured_at": "2026-03-01T10:20:30Z", "provenance": [],
        "trees": {"ram": {
            "type": {"name": "ram", "bytes": disk_budget, "types": {CACHE: disk_budget},
                     "children": [cache]},
            "files": {"name": "ram", "bytes": disk_budget, "types": {CACHE: disk_budget},
                      "children": [{"name": "old file", "bytes": disk_budget,
                                    "types": {CACHE: disk_budget}}]},
        }},
    }


def census(paths=()):
    return {
        "captured_at": "2026-03-02", "page_size": 4096,
        "class_bytes": {"disk": len(paths) * 4096},
        "superblocks": [{
            "kind": "disk", "pages": len(paths), "superblock": 1,
            "btrfs_tree_pages_in_list": 0, "btrfs_roots": {},
            "mounts": [], "id": "test", "device": "0:1", "fs": "ext4",
        }],
        "top_inodes": [
            {"kind": "disk", "superblock": 1, "btrfs_root": None,
             "path_status": "resolved", "path": path, "pages": 1}
            for path in paths
        ],
    }


def write_capture(directory, name, rows):
    with gzip.open(directory / f"{name}.jsonl.gz", "wt", encoding="utf-8") as capture:
        for row in rows:
            capture.write(json.dumps(row) + "\n")


def written(model) -> dict:
    stream = StringIO()
    dump_model(model, stream)
    parsed = json.loads(stream.getvalue())
    json.dumps(parsed, ensure_ascii=False).encode("utf-8")
    return parsed


@contextmanager
def run_merge(model_dict, census_dict):
    with TemporaryDirectory() as temporary:
        directory = Path(temporary)
        source = directory / "model.json.gz"
        report = directory / "census.json"
        output = directory / "out.json.gz"
        with gzip.open(source, "wt", encoding="ascii") as stream:
            dump_model(model_dict, stream)
        with report.open("w", encoding="utf-8") as stream:
            json.dump(census_dict, stream)
        subprocess.run(
            [sys.executable, "-IB", str(TOOLS / "merge-cache-census.py"), source, report, output],
            check=True, stdout=subprocess.PIPE,
        )
        with gzip.open(output, "rt", encoding="ascii") as stream:
            parsed = json.load(stream)
        json.dumps(parsed, ensure_ascii=False).encode("utf-8")
        yield parsed, output


def census_filesystem(root):
    cache = next(child for child in root["children"] if child["name"] == CACHE)
    return next(child for child in cache["children"] if child.get("filesystem") == "ext4")


def row_path(root):
    directory, = root["children"]
    leaf, = directory["children"]
    return [directory["name"], leaf["name"]]


class ModelTests(unittest.TestCase):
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

    def test_load_processes_uses_argv0_or_comm(self):
        cases = (
            ("path", {"cmdline": "/usr/local/bin/claude\0--resume\0"}, "claude"),
            ("empty", {"cmdline": ""}, "kworker"),
            ("missing", {}, "kworker"),
            ("empty argv0", {"cmdline": "\0/usr/bin/ignored\0"}, "kworker"),
            ("empty basename", {"cmdline": "/usr/local/bin/\0"}, "kworker"),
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
                dict(pid=pid, comm=" kworker\n", exe="/opt/versioned/2.1.352", **fields)
                for pid, (_, fields, _) in enumerate(cases, 1)
            ))
            processes = BUILDER["load_processes"](directory)

        for pid, (case, _, program) in enumerate(cases, 1):
            with self.subTest(case=case):
                self.assertEqual(processes[pid]["program"], program)

    def test_model_labels_escape_non_utf8_capture_bytes(self):
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            write_capture(directory, "processes", [
                {"pid": 7, "cmdline": "/usr/bin/worker-\udcff\0", "comm": "old\udcff"},
            ])
            write_capture(directory, "files", [
                {"dev": 1, "inode": 2, "path": "/mnt/data-\udcfe"},
            ])
            processes = BUILDER["load_processes"](directory)
            files, file_paths, _ = BUILDER["load_files"](directory, {1: "/mnt"}, {})

        self.assertEqual(processes[7]["program"], "worker-\udcff")
        self.assertEqual(processes[7]["comm"], "old\udcff")
        self.assertEqual(files[1, 2]["path"], "/mnt/data-\udcfe")
        self.assertEqual(file_paths[1, 2], ("/mnt", "data-\udcfe"))
        program_path, _ = BUILDER["process_paths"](processes)[7]
        root = Node(Generated("ram", "normal"))
        root.add(program_path, "Test", 1)
        root.add(file_paths[1, 2], "Test", 1)
        result = written({"processes": processes, "tree": root.export(0, ("ram", "test"))})

        self.assertEqual(result["processes"]["7"]["program"], "worker-%FF")
        self.assertEqual(result["processes"]["7"]["comm"], "old%FF")
        labels = {row["name"]: row["children"][0]["name"] for row in result["tree"]["children"]}
        self.assertEqual(labels, {"worker-%FF ×1": "worker-%FF (7)", "/mnt": "data-%FE"})

    def test_merge_encodes_census_file_and_mount(self):
        report = census(("/mnt-\udcff/doc-\udcfe",))
        report["superblocks"][0]["mounts"] = [{"point": "/mnt-\udcff"}]
        with run_merge(model(1), report) as (result, _):
            for axis, root in result["trees"]["ram"].items():
                with self.subTest(axis=axis):
                    fs = census_filesystem(root)
                    self.assertEqual(fs["name"], "test  /mnt-%FF")
                    self.assertEqual(fs["mount"], "/mnt-%FF")
                    data, = fs["children"]
                    self.assertEqual(row_path(data), ["mnt-%FF", "doc-%FE"])

    def test_literal_percent_matches_across_snapshot_and_census(self):
        path = "/m%/doc%FE"
        with TemporaryDirectory() as temporary:
            directory = Path(temporary)
            write_capture(directory, "files", [{"dev": 1, "inode": 2, "path": path}])
            _, file_paths, _ = BUILDER["load_files"](directory, {1: "/m%"}, {})

        dirty = Node(Generated("dirty", "normal"))
        dirty.add(file_paths[1, 2], CACHE, 1)
        base = model(1)
        base["trees"]["dirty"] = {"files": dirty.export(0, ("dirty", "files"))}
        report = census((path,))
        report["superblocks"][0]["mounts"] = [{"point": "/m%"}]
        with run_merge(base, report) as (result, output):
            self.assertEqual(row_path(result["trees"]["dirty"]["files"]), ["/m%25", "doc%25FE"])
            fs = census_filesystem(result["trees"]["ram"]["files"])
            self.assertEqual(fs["name"], "test  /m%25")
            data, = fs["children"]
            self.assertEqual(row_path(data), ["m%25", "doc%25FE"])
            with gzip.open(output, "rt", encoding="ascii") as stream:
                faithful = load_model(stream)

        self.assertEqual(row_path(faithful["trees"]["dirty"]["files"]), ["/m%", "doc%FE"])
        fs = census_filesystem(faithful["trees"]["ram"]["files"])
        data, = fs["children"]
        self.assertEqual(row_path(data), ["m%", "doc%FE"])

    def test_alias_selection_uses_original_text(self):
        with self.subTest(source="snapshot files"), TemporaryDirectory() as temporary:
            directory = Path(temporary)
            write_capture(directory, "files", [
                {"dev": 1, "inode": 2, "path": "/abc"},
                {"dev": 1, "inode": 2, "path": "/a%"},
                {"dev": 1, "inode": 3, "path": "/m/bb"},
                {"dev": 1, "inode": 3, "path": "/m/\udcff"},
            ])
            files, _, _ = BUILDER["load_files"](directory, {1: "/"}, {})
            self.assertEqual(files[1, 2]["path"], "/a%")
            self.assertEqual(files[1, 3]["path"], "/m/\udcff")

        with self.subTest(source="snapshot mounts"), TemporaryDirectory() as temporary:
            directory = Path(temporary)
            write_capture(directory, "global", [{
                "path": "/proc/self/mountinfo",
                "text": "10 1 0:1 / /mnt rw - btrfs /dev/test rw\n"
                        "11 1 0:2 / /m% rw - btrfs /dev/test rw\n",
            }])
            mountinfo, = BUILDER["records"](directory / "global.jsonl.gz")
            by_dev, by_path, _ = BUILDER["mount_tables"](mountinfo["text"])
            self.assertEqual(by_dev, {1: "/m%", 2: "/m%"})
            self.assertEqual(by_path, {"/mnt": "/m%", "/m%": "/m%"})

        with self.subTest(source="census mounts"):
            report = census(("/m%/doc",))
            report["superblocks"][0]["mounts"] = [{"point": "/mnt"}, {"point": "/m%"}]
            with run_merge(model(1), report) as (result, _):
                fs = census_filesystem(result["trees"]["ram"]["files"])
                self.assertEqual(fs["name"], "test  /m%25")
                self.assertEqual(fs["mount"], "/m%25")

    def test_process_paths_use_program_for_groups_and_labels(self):
        processes = {
            10: {"program": "-bash", "comm": "bash", "ppid": 0},
            20: {"program": "claude", "comm": "2.1.352", "ppid": 10},
            21: {"program": "claude", "comm": "2.1.353", "ppid": 10},
        }
        paths = BUILDER["process_paths"](processes)
        self.assertEqual(paths[20], (("claude ×2", "claude (20)"),
                                     ("-bash (10)", "claude (20)")))

    def test_generated_decision_before_pruning(self):
        root = Node(Generated("ram", "normal"))
        prefix = ("a", "b", "parent")
        with self.assertRaisesRegex(AssertionError, "unclassified generated name"):
            root.add((*prefix, Generated("<new remainder>")), "Test", 1)
        with self.assertRaisesRegex(AssertionError, "unclassified generated name"):
            check_tree({"name": "<new remainder>", "bytes": 1, "types": {"Test": 1},
                        "_generated": None})

    def test_export_checks_even_pruned_siblings(self):
        prefix = ("a", "b", "parent")
        for label in ("<direct attribution>", "<1 more under parent>"):
            with self.subTest(label=label):
                root = Node(Generated("ram", "normal"))
                root.add((*prefix, label), "Test", 1)
                root.add(prefix, "Test", 1)
                with self.assertRaisesRegex(AssertionError, "duplicate sibling name"):
                    root.export(2, ("ram", "test"))

    def test_census_checks_even_zero_byte_siblings(self):
        for label in ("Inode only", "Smaller files · paths unresolved", "Subvolume 5"):
            with self.subTest(label=label):
                report = census((f"/{label}",))
                if label == "Subvolume 5":
                    report["superblocks"][0]["btrfs_roots"]["5"] = 0
                with self.assertRaisesRegex(AssertionError, "duplicate sibling name"):
                    merge(model(1), report)

    def test_merge_validates_input_before_replacing_rows(self):
        base = model(1)
        report = census(("/file",))
        invalid_timestamp = dict(base, captured_at="2026-03-01T10:20:30")
        with self.assertRaises(ValueError):
            merge(invalid_timestamp, report)
        for field, value, error in (
            ("schema_version", 2.0, "schema_version"),
            ("provenance", ["source", 1], "provenance"),
        ):
            with self.subTest(field=field):
                with self.assertRaisesRegex(AssertionError, error):
                    merge(dict(base, **{field: value}), report)
        for field, value, error in (
            ("bytes", 1.5, "invalid byte total"),
            ("types", {CACHE: 1.5}, "invalid composition"),
            ("rss_bytes", 1.5, "invalid RSS"),
        ):
            with self.subTest(field=field):
                candidate = deepcopy(base)
                candidate["trees"]["ram"]["type"]["children"][0]["children"][1][field] = value
                with self.assertRaisesRegex(AssertionError, error):
                    merge(candidate, report)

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

    def test_empty_disk_census_fits_zero_budget(self):
        for disk_stats in ({"disk": 0}, {}):
            with self.subTest(disk_stats=disk_stats):
                report = dict(census(), class_bytes=disk_stats)
                result = merge(model(0), report)
                for root in result["trees"]["ram"].values():
                    self.assertEqual(root["bytes"], 0)
                    self.assertEqual(root["children"], [])
                with self.assertRaisesRegex(ValueError, "nonzero disk-cache budget"):
                    merge(model(1), report)

    def test_btrfs_merge_marks_unresolved_rows(self):
        report = census(("/known", "/unresolved"))
        fs, = report["superblocks"]
        fs.update(fs="btrfs", pages=3, btrfs_roots={"5": 3})
        report["class_bytes"]["disk"] = 3 * report["page_size"]
        known, unresolved = report["top_inodes"]
        known["btrfs_root"] = 5
        unresolved.update(btrfs_root=5, path_status="unresolved", inode=42)

        result = merge(model(3), report)
        for root in result["trees"]["ram"].values():
            cache, = root["children"]
            filesystem, = cache["children"]
            data, = filesystem["children"]
            subvolume, = data["children"]
            roles = {child["name"]: child.get("role") for child in subvolume["children"]}
            self.assertEqual(roles["Inode only"], "remainder")
            self.assertEqual(roles["Smaller files · paths unresolved"], "remainder")

    def test_ext4_merge_retains_observed_angle_bracket_name(self):
        result = merge(model(2), census(("/<notes>",)))
        for root in result["trees"]["ram"].values():
            cache, = root["children"]
            fs, = cache["children"]
            data, = fs["children"]
            notes, = data["children"]
            self.assertEqual((notes["name"], notes["bytes"]), ("<notes>", 2))
            self.assertEqual(root["types"], {CACHE: 2})
            self.assertNotIn("role", notes)


if __name__ == "__main__":
    unittest.main()
