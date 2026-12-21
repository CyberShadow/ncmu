#!/usr/bin/env python3
"""Regenerate the deterministic schema-v3 fixture."""
from pathlib import Path
import runpy
import sys

TOOLS = Path(__file__).resolve().parents[2] / "tools" / "memory-model"
sys.path.insert(0, str(TOOLS))
from model_schema import Captured, captured, check_model, dump_model, generated

builder = runpy.run_path(str(TOOLS / "build-model.py"))
DIMS = builder["DIMS"]
RAM, NONE, NA, UNKNOWN = (builder[name] for name in ("RAM", "NONE", "NA", "UNKNOWN"))

processes = {
    10: dict(program="shell", comm="shell", ppid=1, uid=1000, unit="/user.slice",
             rss_bytes=3800, swap_ref_bytes=300),
    11: dict(program="editor", comm="editor", ppid=10, uid=1000, unit="/user.slice",
             rss_bytes=1600, swap_ref_bytes=0),
}
measured = {
    (generated("Process memory (anonymous)", "heap"), RAM, captured("user.slice"), captured("10"), NONE, NA): (2400, 3400),
    (generated("Process memory (anonymous)", "stack"), RAM, captured("user.slice", "editor.scope"),
     captured("11"), NONE, NA): (1500, 600),
    (generated("Free", "Buddy allocator"), RAM, NA, NONE, NONE, NA): (1400, 1400),
    ((*generated("Kernel", "Object caches (slab)"), Captured("dentry")), RAM, NA, NONE, UNKNOWN, NA): (800, 800),
    (generated("Logical swap"), generated("Swap", "On swap device"), captured("user.slice"), captured("10"), UNKNOWN, NA): (300, 300),
    (generated("Logical swap"), generated("Swap", "Compressed in RAM"), captured("system.slice"), captured("11"),
     UNKNOWN, NA): (500, 500),
    ((builder["ZSWAP"],), RAM, captured("system.slice"), NONE, NONE, NA): (100, 100),
}
for i in range(300):
    name = f"document-{i:03}"
    measured[(generated("Cached files", "File data"), RAM, captured("user.slice"), captured("11"),
              captured("/", "documents", name), generated("clean"))] = (40, 40)
measured[(generated("Cached files", "File data"), RAM, captured("user.slice"), captured("11"),
          captured("/", *(f"level-{i:02}" for i in range(23)), "bad\udcff"), generated("dirty"))] = (50, 50)
measured[(generated("Cached files", "File data"), RAM, captured("user.slice"), captured("11"),
          captured("/", "small", "tiny"), generated("dirty"))] = (2, 2)

cache = [
    (("location", "unit", "process", "state"), {
        (RAM, captured("user.slice"), NONE, generated("clean")): (2000, 2100),
        (RAM, captured("system.slice"), NONE, generated("dirty")): (1500, 1500),
    }),
    (("type", "file"), {
        (generated("Cached files", "File data"), captured("/", "archive")): (2100, 2200),
        (generated("Cached files", "File data"), captured("/mnt", "logs")): (1400, 1400),
    }),
]
dimensions, blocks = builder["encode_blocks"](
    [("Measured", [(DIMS, measured)]), ("Unmapped disk cache", cache)], processes, 4)
model = dict(schema_version=3, captured_at="2026-01-02T03:04:05Z", provenance=["invented fixture"],
             dimensions=dimensions, blocks=blocks, processes={str(pid): data for pid, data in processes.items()}, diagnostics={})
check_model(model)
with Path(__file__).with_name("model.json").open("w", encoding="utf-8") as output:
    dump_model(model, output)
    output.write("\n")
