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

python, census, summary_python = sys.argv[1:]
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


fixture_dirs = 8
fixture_files = 32
fixture_misses = 13
fixture_descendants = fixture_dirs * (1 + fixture_files)
raw_path = os.fsdecode(b"/ext4/raw-\xff")
raw_fixture_files = 256
cursor_path = "/ramfs/dir-cache"
fixtures = {"/ext4/dir-cache": "ext4_inode_cache",
            "/btrfs/dir-cache": "btrfs_inode",
            "/subvol/dir-cache": "btrfs_inode"}


def populate_directory(path, files=fixture_files):
    os.mkdir(path)
    for index in range(fixture_dirs):
        child = f"{path}/dir-{index}"
        os.mkdir(child)
        os.stat(child)
        for file in range(files):
            name = f"{child}/file-{file}"
            open(name, "xb").close()
            os.stat(name)
    for index in range(fixture_misses):
        try:
            os.stat(f"{path}/absent-{index}")
        except FileNotFoundError:
            continue
        raise AssertionError(f"fixture lookup unexpectedly succeeded: {path}/absent-{index}")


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
    captured = subprocess.run(command, check=True, timeout=180, capture_output=True)
    sys.stderr.buffer.write(captured.stderr)
    summary = captured.stdout.decode("ascii")
    print(summary, end="")
    if name in ("without-xarray", "baseline", "churn"):
        summarize = os.path.join(os.path.dirname(census), "summarize.py")
        replay = subprocess.run([summary_python, "-IB", summarize, path], check=True,
                                timeout=10, capture_output=True)
        assert replay.stdout == captured.stdout, (name, captured.stdout, replay.stdout)
        # Capture also prints live progress on stderr before the timing summary.
        assert captured.stderr.endswith(replay.stderr), (name, captured.stderr, replay.stderr)
    with open(path) as stream:
        report = json.load(stream)
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
    if name == "baseline":
        retry = subprocess.run(command, capture_output=True, timeout=10)
        assert retry.returncode and b"output already exists" in retry.stderr, retry.stderr
    return report, summary


def check_dentries(report):
    dentries = report["dentries"]
    counts = dentries["counts"]
    objects = counts["positive"] + counts["negative"] + counts["cursors"]
    assert 0 < objects <= dentries["inspected"] <= dentries["budget"], dentries
    assert dentries["seconds"] > 0 and dentries["dentries_per_second"] > 0, dentries

    for sb in report["superblocks"]:
        row = sb["dentries"]
        for key in ("positive", "negative", "inodes", "cursors"):
            assert row["disconnected"][key] >= 0, row
            assert row["total"][key] == row["connected"][key] + row["disconnected"][key], row
        assert row["lru_items"] is None or row["lru_items"] >= 0, row
    for key in ("positive", "negative", "inodes", "cursors"):
        assert counts[key] == sum(sb["dentries"]["total"][key] for sb in report["superblocks"]), counts
    return objects


def check_directories(report, supers, sizes):
    for path, cache in fixtures.items():
        [row] = [row for row in report["dentries"]["top_dirs"] if row["path"] == path]
        assert row["path_status"] == "resolved", row
        assert supers[row["superblock"]]["inode_slab"]["cache"] == cache, row
        assert row["positive"] == row["inodes"] == fixture_descendants, row
        assert row["negative"] == fixture_misses, row
        assert row["cursors"] == 0, row
        assert row["attributed_bytes"] == (
            (fixture_descendants + fixture_misses) * sizes["dentry"]
            + fixture_descendants * sizes[cache]
        ), row
    [row] = [row for row in report["dentries"]["top_dirs"] if row["path"] == raw_path]
    descendants = fixture_dirs * (1 + raw_fixture_files)
    assert row["positive"] == row["inodes"] == descendants, row
    assert row["negative"] == fixture_misses and row["cursors"] == 0, row
    assert row["attributed_bytes"] == (
        (descendants + fixture_misses) * sizes["dentry"]
        + descendants * sizes["ext4_inode_cache"]
    ), row
    [row] = [row for row in report["dentries"]["top_dirs"] if row["path"] == cursor_path]
    assert row["positive"] == row["inodes"] == fixture_descendants, row
    assert row["negative"] == 0 and row["cursors"] == 1, row
    assert row["attributed_bytes"] == (
        (fixture_descendants + 1) * sizes["dentry"]
        + fixture_descendants * sizes["inode_cache"]
    ), row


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
for path in fixtures:
    populate_directory(path)
populate_directory(raw_path, raw_fixture_files)
populate_directory(cursor_path)
# A short getdents64 leaves the ramfs cursor linked before the next entry.
# Ramfs drops the negative dentries from the fixture's unsuccessful lookups.
cursor_fd = os.open(cursor_path, os.O_RDONLY | os.O_DIRECTORY)
cursor_buffer = ctypes.create_string_buffer(96)
assert libc.getdents64(cursor_fd, cursor_buffer, ctypes.c_size_t(len(cursor_buffer))) > 0
assert 2 < os.lseek(cursor_fd, 0, os.SEEK_CUR) < fixture_dirs + 2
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
        mapping.madvise(mmap.MADV_RANDOM)
        for index in range(0, len(mapping), page_size):
            assert mapping[index] == payload[index]
        addr = ctypes.c_void_p(ctypes.addressof(ctypes.c_char.from_buffer(mapping)))
        residency = (ctypes.c_ubyte * (len(mapping) // page_size))()
        for _ in range(20):
            mapping.madvise(MADV_PAGEOUT)
            assert libc.mincore(addr, ctypes.c_size_t(len(mapping)), residency) == 0, ctypes.get_errno()
            resident = sum(entry & 1 for entry in residency)
            if not resident:
                break
            time.sleep(0.02)
        else:
            raise AssertionError(f"{shadow_path} still has {resident} resident pages after MADV_PAGEOUT")

flags_off, _ = sample("without-xarray")
xarray_only, _ = sample("xarray-only", "--xarray")
for report in (flags_off, xarray_only):
    assert "dentries" not in report
    assert all("dentries" not in sb for sb in report["superblocks"])
    assert report["slabs"]["coverage"]["dentry"]["attributed_objs"] is None
    assert report["slabs"]["coverage"]["ext4_inode_cache"]["attributed_objs"] >= fixture_descendants
assert "xarray" not in flags_off
assert flags_off["slabs"]["coverage"]["radix_tree_node"]["attributed_objs"] is None
assert xarray_only["xarray"]["nodes"] > 0
with open("/proc/slabinfo") as stream:
    slab_names = {line.split()[0] for line in stream.readlines()[2:]}
baseline, summary = sample("baseline", "--xarray", "--dentries")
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

dentry_total = check_dentries(baseline)
slabs = baseline["slabs"]
sizes = {name: slab["objsize"] or 0 for name, slab in slabs["slabinfo"][0].items()}
check_directories(baseline, supers, sizes)

subvol_root = str(root_rows["/subvol/data"])
# The mounted subvolume has the tree descendants, the fixture directory,
# the subvolume root directory and the pre-existing /subvol/data file.
subvol_counts = btrfs["inode_slab"]["btrfs_roots"]
assert subvol_counts[subvol_root]["inodes"] >= fixture_descendants + 3, subvol_counts
assert subvol_counts["5"]["inodes"] >= fixture_descendants + 1, subvol_counts
for row in subvol_counts.values():
    size = slabs["slabinfo"][0]["btrfs_inode"]["objsize"]
    assert row["attributed_bytes"] == (row["inodes"] * size if size is not None else None), row
subvol_dentries = btrfs["dentries"]["btrfs_roots"][subvol_root]
assert subvol_dentries["positive"] >= fixture_descendants + 3, subvol_dentries
assert subvol_dentries["negative"] >= fixture_misses, subvol_dentries
assert subvol_dentries["inodes"] >= fixture_descendants + 3, subvol_dentries

assert xa["extent_buffers"] == buffers["entries"], xa
inode_caches = ("ext4_inode_cache", "btrfs_inode", "shmem_inode_cache")
expected_objects = {"radix_tree_node": xa["nodes"],
                    "btrfs_extent_buffer": buffers["entries"],
                    "dentry": dentry_total}
for cache in inode_caches:
    expected_objects[cache] = sum(sb["inode_slab"]["inodes"] for sb in supers.values()
                                  if sb["inode_slab"]["cache"] == cache)

for cache, attributed in expected_objects.items():
    assert attributed > 0, (cache, attributed)
    coverage = slabs["coverage"][cache]
    assert coverage["attributed_objs"] == attributed, coverage
    for phase, snapshot in zip(("start", "end"), slabs["slabinfo"], strict=True):
        slab = snapshot[cache]
        active, size = slab["active_objs"], slab["objsize"]
        if cache not in slab_names:
            assert slab == dict(active_objs=None, objsize=None, status="missing_or_merged"), slab
            assert coverage[phase] is None, coverage
            continue
        assert type(active) is int and active > 0, (cache, phase, slab)
        assert type(size) is int and size > 0, (cache, phase, slab)
        assert coverage[phase] == {
            "attributed_bytes": attributed * size,
            "active_bytes": active * size,
            "unexplained_bytes": (active - attributed) * size,
            "fraction": attributed / active,
        }, coverage
        if cache == "dentry" or cache in inode_caches:
            # Slab counters are sampled separately from the live VFS walk.
            assert attributed <= active + 32, (cache, phase, slab, coverage)
        if cache in ("dentry", "ext4_inode_cache", "btrfs_inode"):
            assert coverage[phase]["fraction"] >= 0.5, (cache, phase, coverage)
# Allow a few extent buffers to move into or out of the slab between snapshots.
if "btrfs_extent_buffer" in slab_names:
    active_buffers = max(s["btrfs_extent_buffer"]["active_objs"] for s in slabs["slabinfo"])
    assert buffers["entries"] <= active_buffers + 16, buffers

# Check the printed bytes and fractions against the JSON for every slab row.
summary_lines = summary.splitlines()
assert any(line.startswith(r"Directory /ext4/raw-\udcff:") for line in summary_lines), summary
summary_rows = {}
for line in summary_lines:
    fields = line.split()
    if fields and fields[0] in slabs["coverage"]:
        summary_rows[fields[0]] = fields[1:]
assert summary_rows.keys() == slabs["coverage"].keys(), summary_rows
for cache, coverage in slabs["coverage"].items():
    expected = [f'{coverage["attributed_objs"]:,}']
    for phase in ("start", "end"):
        row = coverage[phase]
        if row is None:
            expected.extend(("-", "-"))
        else:
            fraction = row["fraction"]
            expected.extend((f'{row["attributed_bytes"]:,}',
                             f"{fraction:.2%}" if fraction is not None else "-"))
    assert summary_rows[cache] == expected, (cache, summary_rows[cache], expected)

assert any(line.startswith("VFS superblock ") and " Btrfs root " not in line
           and line.endswith(" attributed bytes") for line in summary_lines), summary
assert f" Btrfs root {subvol_root}:" in summary, summary
assert any(line.startswith("Directory ") and "negative dentries" in line
           for line in summary_lines), summary
assert any(line.startswith("XArray superblock ") and " inode " in line
           and " nodes," in line for line in summary_lines), summary

with subprocess.Popen([python, "-IB", __file__, *sys.argv[1:]],
                      env={**os.environ, "CHURN": "1"}) as worker:
    try:
        for _ in range(200):
            if os.path.exists("/run/churn-ready"):
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("churn workload did not start")
        changed, _ = sample("churn", "--xarray", "--dentries")
        assert worker.poll() is None
        check_dentries(changed)
        # Deleting the inode under the cursor ends that superblock's list walk.
        assert (changed["inodes_visited"] > baseline["inodes_visited"]
                or "inodes.detached" in changed["gaps"]), changed["gaps"]
        churn_xa = changed["xarray"]
        assert 0 < churn_xa["nodes"] <= churn_xa["nodes_inspected"], churn_xa
    finally:
        worker.terminate()
os.close(cursor_fd)

with open("/tmp/metrics.json", "x") as stream:
    keys = ("kernel", "coverage", "scan_seconds", "inodes_visited",
            "inode_rows_skipped", "inodes_per_second", "peak_rss_kib", "gaps", "slabs")
    metrics = {}
    for name, result in (("without-xarray", flags_off), ("xarray-only", xarray_only),
                         ("baseline", baseline),
                         ("churn", changed)):
        row = {key: result[key] for key in keys}
        row["report"] = f"{name}.json"
        if "xarray" in result:
            row["xarray"] = {key: result["xarray"][key] for key in
                             ("nodes", "nodes_inspected", "seconds", "nodes_per_second",
                              "extent_buffers")}
        if "dentries" in result:
            row["dentries"] = {key: result["dentries"][key] for key in
                               ("counts", "inspected", "budget", "seconds", "dentries_per_second",
                                "child_list", "alternate_roots", "lru_count")}
        metrics[name] = row
    json.dump(metrics, stream)
