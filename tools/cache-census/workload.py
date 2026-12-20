"""VM fixture for the drgn census, derived from the module census fixture."""
import ctypes
import json
import mmap
import os
import stat
import subprocess
import sys
import time

python, census = sys.argv[1:]
page_size = os.sysconf("SC_PAGE_SIZE")
payload = os.urandom(16 * 1024 * 1024)


def write_file(path):
    with open(path, "wb") as stream:
        stream.write(payload)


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


def sample(name):
    path = f"/tmp/{name}.json"
    command = ["ionice", "-c", "3", python, "-IB", census, path]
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

baseline = sample("baseline")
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

with subprocess.Popen([python, "-IB", __file__, *sys.argv[1:]],
                      env={**os.environ, "CHURN": "1"}) as worker:
    try:
        for _ in range(200):
            if os.path.exists("/run/churn-ready"):
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("churn workload did not start")
        changed = sample("churn")
        assert worker.poll() is None
        assert changed["inodes_visited"] > baseline["inodes_visited"]
    finally:
        worker.terminate()

with open("/tmp/metrics.json", "x") as stream:
    keys = ("kernel", "coverage", "scan_seconds", "inodes_visited",
            "inode_rows_skipped", "inodes_per_second", "gaps")
    json.dump([{key: result[key] for key in keys} for result in (baseline, changed)], stream)
