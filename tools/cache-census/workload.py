"""VM fixture for the drgn census, derived from the module census fixture."""
import ctypes
import json
import mmap
import os
import stat
import subprocess
import sys
import time

MADV_PAGEOUT = 21  # Linux UAPI. The pinned Python mmap omits it.

python, census = sys.argv[1:]
page_size = os.sysconf("SC_PAGE_SIZE")
payload = os.urandom(16 * 1024 * 1024)


def write_file(path):
    with open(path, "wb") as stream:
        stream.write(payload)


def expected_nodes(indices, chunk_size):
    # Each level contains one node for each occupied group of child slots.
    # The root must cover index zero through the highest cached index.
    nodes = 0
    while indices[-1]:
        indices = sorted({index // chunk_size for index in indices})
        nodes += len(indices)
    return nodes


def churn():
    for index in range(100_000):
        path = f"/ext4/churn-{index % 4096}"
        with open(path, "wb") as stream:
            stream.write(b"x" * page_size)
            if index % 8 == 0:
                os.fdatasync(stream.fileno())
                os.posix_fadvise(stream.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)
        if index % 3 == 0:
            try:
                os.unlink(f"/ext4/churn-{(index - 32) % 4096}")
            except FileNotFoundError:
                pass
        if index == 512:
            open("/run/churn-ready", "x").close()


def sample(name, *options):
    path = f"/tmp/{name}.json"
    command = ["ionice", "-c", "3", python, "-IB", census, *options, path]
    subprocess.run(command, check=True, timeout=180)
    with open(path) as stream:
        report = json.load(stream)
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
    if name == "baseline":
        retry = subprocess.run(command, capture_output=True, timeout=10)
        assert retry.returncode and b"output already exists" in retry.stderr, retry.stderr
    return report


if os.environ.get("CHURN"):
    churn()
    sys.exit()

paths = ("/btrfs/closed", "/ext4/closed", "/dev/shm/named", "/ext4/mapped",
         "/ext4/deleted", "/ext4/link-source", "/subvol/data")
for path in paths:
    write_file(path)
os.link("/ext4/link-source", "/ext4/link-alias")
with open("/ext4/mapped", "rb") as stream:
    mapped = mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ)
    for offset in range(0, len(mapped), page_size):
        mapped[offset]
deleted = os.open("/ext4/deleted", os.O_RDONLY)
os.unlink("/ext4/deleted")
memfd = os.memfd_create("ncmu-census")
assert os.write(memfd, payload) == len(payload)
libc = ctypes.CDLL(None, use_errno=True)
libc.shmat.restype = ctypes.c_void_p
sysv = libc.shmget(0, len(payload), 0o600)
assert sysv >= 0, ctypes.get_errno()
sysv_ptr = libc.shmat(sysv, None, 0)
assert sysv_ptr != ctypes.c_void_p(-1).value, ctypes.get_errno()
assert libc.shmctl(sysv, 0, None) == 0, ctypes.get_errno()  # IPC_RMID
ctypes.memmove(sysv_ptr, payload, len(payload))
for index in range(4096):
    with open(f"/btrfs/meta-{index}", "wb") as stream:
        stream.write(b"inlined")
os.sync()

# The VM mounts /dev/shm with huge=never so each write installs base pages.
# The existing named file supplies dense indices starting at zero.
sparse_path = "/dev/shm/sparse"
sparse_indices = range(0, 16 * 4096, 4096)
with open(sparse_path, "wb") as stream:
    for index in sparse_indices:
        stream.seek(index * page_size)
        stream.write(payload[:page_size])

# Reclaim via MADV_PAGEOUT leaves workingset shadows in the ext4 mapping.
shadow_path = "/ext4/shadow"
with open(shadow_path, "w+b", buffering=0) as stream:
    stream.write(payload)
    os.fdatasync(stream.fileno())
    shadow_inode = os.fstat(stream.fileno()).st_ino
    with mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_COPY) as mapping:
        for index in range(0, len(mapping), page_size):
            assert mapping[index] == payload[index]
        mapping.madvise(MADV_PAGEOUT)

without_xarray = sample("without-xarray")
assert "xarray" not in without_xarray
with open("/proc/slabinfo") as stream:
    slab_names = {line.split()[0] for line in stream.readlines()[2:]}
baseline = sample("baseline", "--xarray")
expected_pages = len(payload) // page_size
supers = {sb["superblock"]: sb for sb in baseline["superblocks"]}
rows = baseline["top_inodes"]
for path in paths:
    fs = "ext4" if path.startswith("/ext4/") else "tmpfs" if path.startswith("/dev/shm/") else "btrfs"
    if path == "/ext4/deleted":
        inode = os.fstat(deleted).st_ino
    else:
        inode = os.stat(path).st_ino
    if fs == "btrfs":
        # Btrfs may reuse the inode number in different subvolumes.
        found = [row for row in rows if row["path"] == path and row["inode"] == inode]
    else:
        found = [row for row in rows if row["inode"] == inode
                 and supers[row["superblock"]]["fs"] == fs]
    assert len(found) == 1, (path, found)
    row = found[0]
    assert row["pages"] == expected_pages, (path, row)
    if path == "/ext4/deleted":
        assert row["path_status"] == "deleted_or_unlinked", row
    elif path == "/ext4/link-source":
        assert row["path"] in (path, "/ext4/link-alias"), row
    else:
        assert row["path"] == path, row
memfd_rows = [row for row in rows if row["kind"] == "internal_shmem"
              and row["inode"] == os.fstat(memfd).st_ino]
assert len(memfd_rows) == 1 and memfd_rows[0]["pages"] == expected_pages, memfd_rows
[btrfs] = [sb for sb in supers.values() if sb["fs"] == "btrfs"]
assert btrfs["btrfs_tree_pages"] > 0, btrfs
assert btrfs["btrfs_tree_pages"] == btrfs["btrfs_tree_pages_in_list"], btrfs
root_rows = {row["path"]: row["btrfs_root"] for row in rows
             if row["path"] in ("/btrfs/closed", "/subvol/data")}
assert root_rows["/btrfs/closed"] == 5 and root_rows["/subvol/data"] != 5, root_rows
assert expected_pages <= btrfs["btrfs_roots"]["5"] <= expected_pages + 4096, btrfs
assert btrfs["btrfs_roots"][str(root_rows["/subvol/data"])] == expected_pages, btrfs
[internal] = [sb for sb in supers.values() if sb["kind"] == "internal_shmem"]
assert internal["internal_shmem_pages"]["memfd"] >= expected_pages, internal
assert internal["internal_shmem_pages"]["sysv"] == expected_pages, internal
assert baseline["class_bytes"]["buffers"] > 0, baseline["class_bytes"]

xa = baseline["xarray"]
chunk_size = xa["chunk_size"]
assert chunk_size > 1 and chunk_size & (chunk_size - 1) == 0, chunk_size
for path, indices in (("/dev/shm/named", range(expected_pages)),
                      (sparse_path, sparse_indices)):
    [row] = [row for row in xa["top_inodes"] if row["path"] == path]
    assert row["pages"] == len(indices) and row["values"] == 0, row
    assert row["nodes"] == expected_nodes(indices, chunk_size), row

shadow_rows = [row for row in xa["top_inodes"] if row["path"] == shadow_path]
# A walk that encounters a gap produces no XArray row for that inode.
assert len(shadow_rows) == 1, (shadow_path, shadow_rows, baseline["gaps"])
[shadow] = shadow_rows
assert shadow["inode"] == shadow_inode, shadow
assert shadow["pages"] == 0 and shadow["values"] > 0 and shadow["nodes"] >= 1, shadow

trees = btrfs["xarray"]["other_trees"]
extent_buffers = trees["extent_buffers"]
assert extent_buffers["member"] in ("buffer_radix", "buffer_tree"), extent_buffers
buffers = extent_buffers["counts"]
assert buffers is not None, ("extent buffer tree walk stopped", baseline["gaps"])
assert buffers["nodes"] > 0 and 0 < buffers["entries"] <= buffers["nodes"] * chunk_size, buffers
fs_roots = trees["fs_roots"]
assert fs_roots["member"] in ("fs_roots_radix", "fs_roots"), fs_roots
roots = fs_roots["counts"]
assert roots is not None, ("Btrfs root tree walk stopped", baseline["gaps"])
assert roots["entries"] > 0, fs_roots
assert 0 < xa["nodes"] <= xa["nodes_inspected"] <= xa["node_budget"], xa
assert xa["seconds"] > 0 and xa["nodes_per_second"] > 0, xa

for cache, attributed in (("radix_tree_node", xa["nodes"]),
                          ("btrfs_extent_buffer", buffers["entries"])):
    coverage = xa["slab_coverage"][cache]
    assert coverage["attributed_objs"] == attributed, coverage
    for phase, snapshot in zip(("start", "end"), xa["slabinfo"], strict=True):
        slab = snapshot[cache]
        active, size = slab["active_objs"], slab["objsize"]
        if cache == "btrfs_extent_buffer" and cache not in slab_names:
            assert slab == dict(active_objs=None, objsize=None, status="missing_or_merged"), slab
            assert coverage[phase] is None, coverage
            print(f"{cache} {phase}: missing or merged in /proc/slabinfo")
            continue
        assert type(active) is int and active > 0, (cache, phase, slab)
        assert type(size) is int and size > 0, (cache, phase, slab)
        assert coverage[phase] == {
            "attributed_bytes": attributed * size,
            "active_bytes": active * size,
            "unexplained_bytes": (active - attributed) * size,
            "fraction": attributed / active,
        }, coverage
# Allow a few extent buffers to move into or out of the slab between snapshots.
if "btrfs_extent_buffer" in slab_names:
    active_buffers = max(s["btrfs_extent_buffer"]["active_objs"] for s in xa["slabinfo"])
    assert buffers["entries"] <= active_buffers + 16, buffers

with subprocess.Popen([python, "-IB", __file__, *sys.argv[1:]],
                      env={**os.environ, "CHURN": "1"}) as worker:
    try:
        for _ in range(200):
            if os.path.exists("/run/churn-ready"):
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("churn workload did not start")
        changed = sample("churn", "--xarray")
        assert worker.poll() is None
        assert changed["inodes_visited"] > baseline["inodes_visited"]
        churn_xa = changed["xarray"]
        assert 0 < churn_xa["nodes"] <= churn_xa["nodes_inspected"], churn_xa
    finally:
        worker.terminate()

with open("/tmp/metrics.json", "x") as stream:
    keys = ("kernel", "coverage", "scan_seconds", "inodes_visited",
            "inode_rows_skipped", "inodes_per_second", "gaps")
    metrics = {}
    for name, result in (("without-xarray", without_xarray), ("baseline", baseline),
                         ("churn", changed)):
        row = {key: result[key] for key in keys}
        row["report"] = f"{name}.json"
        if "xarray" in result:
            row["xarray"] = {key: result["xarray"][key] for key in
                             ("nodes", "nodes_inspected", "seconds", "nodes_per_second",
                              "slabinfo", "slab_coverage")}
        metrics[name] = row
    json.dump(metrics, stream)
