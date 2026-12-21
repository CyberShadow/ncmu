"""VM fixture for page-cache attribution by cgroup and state."""
import ctypes
import json
import mmap
import os
import stat
import subprocess
import sys
import time

python, census, summary_python = sys.argv[1:]
page_size = os.sysconf("SC_PAGE_SIZE")
payload = os.urandom(16 * 1024 * 1024)
libc = ctypes.CDLL(None, use_errno=True)


def sample(name, *options):
    path = f"/tmp/{name}.json"
    captured = subprocess.run(["ionice", "-c", "3", python, "-IB", census, *options, path],
                              check=True, timeout=180, stdout=subprocess.PIPE)
    summary = captured.stdout.decode("ascii")
    print(summary, end="")
    summarize = os.path.join(os.path.dirname(census), "summarize.py")
    replay = subprocess.run([summary_python, "-IB", summarize, path], check=True, timeout=10,
                            capture_output=True)
    assert replay.stdout == captured.stdout, (captured.stdout, replay.stdout)
    assert stat.S_IMODE(os.stat(path).st_mode) == 0o600
    with open(path) as stream:
        return json.load(stream), summary


def churn():
    """Dirty, sync, drop and unlink small files until terminated."""
    index = 0
    while True:
        path = f"/ext4/churn-{index % 4096}"
        with open(path, "wb") as stream:
            stream.write(payload[:page_size * (1 + index % 5)])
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
        index += 1


joint_size = 4 * 1024 * 1024
joint_pages = joint_size // page_size


def cache_pages(path, offset):
    """Bring exactly this range into the cache, charged to the caller."""
    fd = os.open(path, os.O_RDONLY)
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_RANDOM)
    for index in range(joint_pages):
        assert len(os.pread(fd, page_size, offset + index * page_size)) == page_size
    os.close(fd)


def dirty_pages(path):
    with open(path, "r+b" if os.path.exists(path) else "xb", buffering=0) as stream:
        assert stream.write(payload[:joint_size]) == joint_size


def unit_id(name):
    return os.stat(f"/sys/fs/cgroup/system.slice/{name}").st_ino


def run_unit(name, *actions, hold=True):
    """Run cache actions in a service. A held service keeps its cgroup alive."""
    ready = f"/run/{name}.ready"
    plan = json.dumps(dict(actions=actions, ready=ready, hold=hold))
    subprocess.run(["systemd-run", "--quiet", f"--unit={name}", f"--setenv=UNIT_PLAN={plan}",
                    python, "-IB", os.path.abspath(__file__), *sys.argv[1:]], check=True)
    for _ in range(400):
        if os.path.exists(ready):
            break
        time.sleep(0.05)
    else:
        raise AssertionError(subprocess.run(["systemctl", "status", name], capture_output=True).stdout)
    if not hold:
        for _ in range(400):
            if not os.path.exists(f"/sys/fs/cgroup/system.slice/{name}.service"):
                return None
            time.sleep(0.05)
        raise AssertionError(f"{name} kept its cgroup")
    return unit_id(f"{name}.service")


def dropped_file(path, size):
    with open(path, "xb") as stream:
        stream.write(payload[:size])
        stream.flush()
        os.fsync(stream.fileno())
        os.posix_fadvise(stream.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)


def page_cgroup(address):
    with open("/proc/self/pagemap", "rb") as stream:
        stream.seek(address // page_size * 8)
        entry = int.from_bytes(stream.read(8), sys.byteorder)
    assert entry >> 63, hex(entry)
    with open("/proc/kpagecgroup", "rb") as stream:
        stream.seek((entry & (1 << 55) - 1) * 8)
        return int.from_bytes(stream.read(8), sys.byteorder)


def check_folios(report):
    """Check the accounting identities that hold for any run."""
    folios = report["folios"]
    groups = (*folios["inodes"], *folios["small"], folios["unmatched"])
    combined = {}
    for group in groups:
        assert group["pages"] == sum(row[2] + row[3] for row in group["rows"]), group
        for cgroup, state, mapped, unmapped in group["rows"]:
            assert mapped >= 0 and unmapped >= 0, group
            assert cgroup is None or str(cgroup) in folios["cgroups"], group
            total = combined.setdefault((cgroup, state), [0, 0])
            total[0] += mapped
            total[1] += unmapped
    assert combined == {(row[0], row[1]): row[2:] for row in folios["totals"]}, folios["totals"]
    assert folios["pages"] == sum(group["pages"] for group in groups)
    assert 0 < folios["pages"] < folios["pfns_scanned"] == folios["pfns"], folios["pfns_scanned"]
    assert folios["slab_objexts_pages"] == folios["kmem_pages"] == 0, folios
    assert all(row["pages"] * page_size >= folios["min_bytes"] for row in folios["inodes"])
    return folios


def check_joint():
    """Cache known pages from several services in known states and check each row."""
    # A zero interval would start writeback as soon as an inode is dirtied.
    for name, value in (("dirty_writeback_centisecs", 360_000), ("dirty_expire_centisecs", 360_000),
                        ("dirty_background_ratio", 90), ("dirty_ratio", 95)):
        with open(f"/proc/sys/vm/{name}", "w") as stream:
            stream.write(str(value))
    # Btrfs keeps file data this small in metadata blocks.
    for index in range(4096):
        with open(f"/btrfs/meta-{index}", "wb") as stream:
            stream.write(b"inlined")
    with open("/ext4/mapped", "xb") as stream:
        stream.write(payload)
    with open("/ext4/mapped", "rb") as stream:
        mapped = mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ)
    assert sum(mapped[offset] for offset in range(0, len(mapped), page_size))
    dropped_file("/ext4/cg-split", 2 * joint_size)
    for path in ("/btrfs/cg-file", "/subvol/cg-file", "/ext4/cg-offline", "/stall/cg-writeback"):
        dropped_file(path, joint_size)
    os.sync()
    unit_a = run_unit("census-a", ["cache", "/ext4/cg-split", 0], ["dirty", "/dev/shm/cg-shm"],
                      ["dirty", "/ext4/cg-dirty"], ["dirty", "/huge/cg-huge"])
    unit_b = run_unit("census-b", ["cache", "/ext4/cg-split", joint_size],
                      ["cache", "/btrfs/cg-file", 0], ["dirty", "/stall/cg-writeback"])
    unit_c = run_unit("census-c", ["cache", "/subvol/cg-file", 0])
    run_unit("census-offline", ["cache", "/ext4/cg-offline", 0], hold=False)
    # Page tables map single pages of a huge folio through a one-page VMA.
    with open("/huge/cg-huge", "rb") as stream:
        huge = mmap.mmap(stream.fileno(), page_size, access=mmap.ACCESS_READ, offset=9 * page_size)
    with open("/huge/cg-huge", "rb") as stream:
        assert huge[0] == os.pread(stream.fileno(), 1, 9 * page_size)[0]
    with open("/proc/meminfo") as stream:
        info = dict(line.split()[:2] for line in stream)
    assert int(info["ShmemHugePages:"]) * 1024 >= joint_size, info

    # A suspended target queues writes, so their pages stay under writeback.
    stalled = os.open("/stall/cg-writeback", os.O_RDWR)
    subprocess.run(["dmsetup", "suspend", "--nolockfs", "--noflush", "stall"], check=True, timeout=20)
    try:
        assert libc.sync_file_range(stalled, ctypes.c_long(0), ctypes.c_long(0), 2) == 0, ctypes.get_errno()
        # Dirty state belongs to a folio of any size, so redirty the whole file.
        assert os.pwrite(stalled, payload[:joint_size], 0) == joint_size
        report, summary = sample("joint", "--folios")
    finally:
        subprocess.run(["dmsetup", "resume", "stall"], check=True, timeout=20)
        os.close(stalled)

    folios = check_folios(report)
    clean, dirty, writeback = (folios["states"].index(name) for name in ("clean", "dirty", "writeback"))
    slice_id = unit_id("")
    huge_mapped = [unit_a, dirty, 1, joint_pages - 1]
    expected = {
        "/ext4/cg-split": [[unit_a, clean, 0, joint_pages], [unit_b, clean, 0, joint_pages]],
        "/btrfs/cg-file": [[unit_b, clean, 0, joint_pages]],
        "/subvol/cg-file": [[unit_c, clean, 0, joint_pages]],
        "/ext4/cg-offline": [[slice_id, clean, 0, joint_pages]],
        "/ext4/cg-dirty": [[unit_a, dirty, 0, joint_pages]],
        "/dev/shm/cg-shm": [[unit_a, dirty, 0, joint_pages]],
        "/huge/cg-huge": [huge_mapped],
        "/stall/cg-writeback": [[unit_b, writeback, 0, joint_pages]],
    }
    listed = {row["path"]: row for row in folios["inodes"] if row["path"] is not None}
    for path, rows in expected.items():
        assert path in listed, (path, sorted(listed), report["gaps"])
        row = listed[path]
        assert row["path_status"] == "resolved" and row["inode"] == os.stat(path).st_ino, row
        assert sorted(row["rows"]) == sorted(rows), (path, row, rows)
        assert row["nrpages"] == row["pages"], row
    assert listed["/btrfs/cg-file"]["btrfs_root"] == 5
    assert listed["/subvol/cg-file"]["btrfs_root"] not in (None, 5)
    names = folios["cgroups"]
    for ident, name in ((unit_a, "census-a.service"), (unit_b, "census-b.service"), (slice_id, "")):
        assert names[str(ident)] == f"/system.slice/{name}".rstrip("/"), names
    assert folios["dirty_and_writeback_pages"] == joint_pages, folios["dirty_and_writeback_pages"]

    # The mapped fixture has one charge. Compare it with kpagecgroup.
    row = listed["/ext4/mapped"]
    with open("/ext4/mapped", "rb") as stream:
        with mmap.mmap(stream.fileno(), page_size, access=mmap.ACCESS_COPY) as private:
            assert private[0] == payload[0]
            address = ctypes.addressof(ctypes.c_char.from_buffer(private))
            charge = page_cgroup(address)
    assert row["rows"] == [[charge, clean, row["pages"], 0]], (row, charge)

    [btrfs_sb] = [sb for sb in report["superblocks"] if sb["fs"] == "btrfs"]
    metadata = [row for row in (*folios["inodes"], *folios["small"]) if row["kind"] == "btrfs_metadata"]
    pages = sum(row["pages"] for row in metadata)
    assert abs(pages - btrfs_sb["btrfs_tree_pages"]) <= 64, (pages, btrfs_sb["btrfs_tree_pages"])
    root = os.stat("/sys/fs/cgroup").st_ino
    charged = {row[0] for group in metadata for row in group["rows"]}
    # Linux 6.18 charges the Btrfs btree inode to the root cgroup.
    if tuple(map(int, report["kernel"].split(".")[:2])) >= (6, 18):
        assert charged == {root}, (charged, root)
        assert "Btrfs metadata cgroup /:" in summary, summary
    else:
        assert charged - {root}, (charged, root)

    # NR_FILE_DIRTY and NR_WRITEBACK count writable filesystems, not tmpfs.
    # Per-CPU batching lets meminfo lag by a few hundred pages.
    states = dict.fromkeys((clean, dirty, writeback), 0)
    for group in (*folios["inodes"], *folios["small"]):
        if group["kind"] not in ("shmem", "internal_shmem"):
            for _, state, *counts in group["rows"]:
                states[state] += sum(counts) if report["superblocks"][group["superblock"]]["fs"] not in (
                    "ramfs", "devtmpfs", "rootfs") else 0
    for info in folios["meminfo_bytes"]:
        both = folios["dirty_and_writeback_pages"]
        assert abs((states[dirty] + both) * page_size - info["Dirty"]) <= 2 * 1024**2, (states, info)
        assert abs(states[writeback] * page_size - info["Writeback"]) <= 2 * 1024**2, (states, info)
    cached = [info["Cached"] + info["Buffers"] for info in folios["meminfo_bytes"]]
    assert abs(folios["pages"] * page_size - cached[0]) <= 8 * 1024**2, (folios["pages"] * page_size, cached)
    huge.close()
    mapped.close()
    return report


if os.environ.get("UNIT_PLAN"):
    plan = json.loads(os.environ["UNIT_PLAN"])
    for action, *action_args in plan["actions"]:
        {"cache": cache_pages, "dirty": dirty_pages}[action](*action_args)
    open(plan["ready"], "x").close()
    if plan["hold"]:
        time.sleep(3600)
    sys.exit()

if os.environ.get("CHURN"):
    churn()

joint = check_joint()
with subprocess.Popen([python, "-IB", os.path.abspath(__file__), *sys.argv[1:]],
                      env={**os.environ, "CHURN": "1"}) as worker:
    try:
        for _ in range(200):
            if os.path.exists("/run/churn-ready"):
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("churn workload did not start")
        changed, _ = sample("folio-churn", "--folios")
        assert worker.poll() is None
        check_folios(changed)
    finally:
        worker.terminate()

for name, report in (("joint", joint), ("folio-churn", changed)):
    folios = report["folios"]
    print(name, report["kernel"], report["gaps"], {
        key: folios[key] for key in ("pages", "pfns_scanned", "scan_seconds", "charge_type",
                                     "charge_words", "offline_pages", "uncharged_pages", "recovered_inodes",
                                     "dirty_and_writeback_pages")},
          "unmatched pages", folios["unmatched"]["pages"])
