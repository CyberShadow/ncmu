#!/usr/bin/env python3
"""Exercise bytes and lengths in names set by an unprivileged service."""

import ctypes
import errno
import json
import mmap
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

NAME_MAX = 255
DIRECTORIES = 1368
PAGE = os.sysconf("SC_PAGE_SIZE")
ARG_STRING = 32 * PAGE
FILE_BYTES = 4 * 1024 ** 2
COMM = b"comm)\xff\n\x1bQ-name!"
assert len(COMM) == 15


def name(prefix, length, newline=True):
    odd = b"\xff" + (b"\n" if newline else b"") + b"\x1bQ"
    return (prefix + odd).ljust(length, b"x")


def wire(data):
    return data.decode("utf-8", errors="surrogateescape")


def membership():
    line = Path("/proc/self/cgroup").read_bytes()
    assert line.startswith(b"0::") and line.count(b"\n") == 1, line
    return line[3:-1]


def delegate():
    root = b"/sys/fs/cgroup"
    path = root + membership()
    parents = []
    # Leave space for counter filenames when opening them by absolute path.
    limit = os.pathconf(root, "PC_PATH_MAX") - 64
    while len(path) + NAME_MAX + 1 <= limit:
        parents.append(path)
        path += b"/" + name(f"group-{len(parents):02d}-".encode(), NAME_MAX, newline=False)
        os.mkdir(path)
    assert len(parents) >= 15, len(parents)
    with open(path + b"/cgroup.procs", "wb") as stream:
        stream.write(str(os.getpid()).encode())
    # The delegated service and its intermediate groups are now empty.
    for parent in parents:
        with open(parent + b"/cgroup.subtree_control", "wb") as stream:
            stream.write(b"+memory")
    assert root + membership() == path
    return membership()


def directory_chain(base, depth):
    descriptor = os.open(base, os.O_DIRECTORY)
    parts = []
    for index in range(depth):
        part = name(f"dir-{index:04d}-".encode(), NAME_MAX)
        os.mkdir(part, dir_fd=descriptor)
        child = os.open(part, os.O_DIRECTORY, dir_fd=descriptor)
        os.close(descriptor)
        descriptor = child
        parts.append(part)
    return descriptor, parts


def cached(directory, leaf, mapped, deleted=False):
    descriptor = os.open(leaf, os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o600, dir_fd=directory)
    assert os.write(descriptor, b"x" * FILE_BYTES) == FILE_BYTES
    stat = os.fstat(descriptor)
    if deleted:
        os.unlink(leaf, dir_fd=directory)
        assert not os.fstat(descriptor).st_nlink
    if not mapped:
        return descriptor, stat
    area = mmap.mmap(descriptor, FILE_BYTES, access=mmap.ACCESS_READ)
    os.close(descriptor)
    for offset in range(0, FILE_BYTES, PAGE):
        assert area[offset] == ord("x")
    return area, stat


def maps_holder(descriptor, mode, ready_path):
    maps = []
    entries = {}
    count = 40 if mode == "deleted" else 192
    for index in range(count):
        basename = b"repeat-map" if mode == "repeat" else f"distinct-map-{index:03d}".encode()
        if mode == "deleted":
            basename = b"same-deleted-map"
        fd = os.open(basename, os.O_CREAT | os.O_RDWR, 0o600, dir_fd=descriptor)
        os.ftruncate(fd, PAGE)
        assert os.pwrite(fd, b"x", 0) == 1
        area = mmap.mmap(fd, PAGE, access=mmap.ACCESS_READ)
        assert area[0] == ord("x")
        stat = os.fstat(fd)
        entries[stat.st_ino] = f"{wire(basename)} [{stat.st_dev}:{stat.st_ino}]"
        if mode == "deleted":
            os.unlink(basename, dir_fd=descriptor)
        os.close(fd)
        maps.append(area)
    prefix = basename.rsplit(b"-", 1)[0]
    long_bytes, first, last = 0, None, None
    maps_bytes, clipped = 0, 0
    with open("/proc/self/maps", "rb") as records:
        for line in records:
            maps_bytes += len(line)
            if prefix not in line:
                continue
            long_bytes += len(line)
            clipped += maps_bytes > 64 * 1024 ** 2
            last = entries[int(line.split(None, 5)[4])]
            if first is None:
                first = last
    assert long_bytes > (12 if mode == "deleted" else 64) * 1024 ** 2, (mode, long_bytes)
    save(Path(ready_path), {"pid": os.getpid(), "leaves": list(entries.values()),
                           "first": first, "last": last, "mappings": count, "clipped": clipped})
    stay()


def unescape_mountinfo(field):
    # The kernel's mountinfo escapes space, tab, newline and backslash.
    for raw, escaped in ((b" ", b"040"), (b"\t", b"011"), (b"\n", b"012"), (b"\\", b"134")):
        field = field.replace(b"\\" + escaped, raw)
    return field


def save(path, data):
    temporary = path.with_suffix(".partial")
    temporary.write_text(json.dumps(data))
    temporary.rename(path)


def stay():
    while True:
        signal.pause()


def mount_holder(base):
    # This process is root only in the user namespace created by unshare.
    mount_base = os.fsencode(base) + b"/namespace"
    os.mkdir(mount_base)
    directory, parts = directory_chain(mount_base, 18)
    os.fchdir(directory)
    os.close(directory)
    mountpoint = name(b"mount-", NAME_MAX)
    os.mkdir(mountpoint)
    libc = ctypes.CDLL(None, use_errno=True)
    assert libc.mount(b"", mountpoint, b"tmpfs", 0, None) == 0, os.strerror(ctypes.get_errno())
    target = b"/".join([mount_base, *parts, mountpoint])
    assert len(target) > 4096
    with open("/proc/self/mountinfo", "rb") as stream:
        [record] = [line for line in stream if unescape_mountinfo(line.split()[4]) == target]
    assert record.split(b" - ", 1)[1].startswith(b"tmpfs  "), record

    directory = os.open(mountpoint, os.O_DIRECTORY)
    leaf = name(b"namespace-file-", NAME_MAX)
    area, stat = cached(directory, leaf, mapped=True)
    os.close(directory)
    save(Path(base, "mount.json"), {
        "pid": os.getpid(), "leaf": wire(leaf), "dev": stat.st_dev, "ino": stat.st_ino,
        "namespace": os.readlink("/proc/self/ns/mnt"),
    })
    stay()


def ready(path, process):
    deadline = time.monotonic() + 120
    while not path.exists():
        assert process.poll() is None, (path, process.returncode)
        assert time.monotonic() < deadline, path
        time.sleep(0.1)
    return json.loads(path.read_text())


def hold(base, unshare, process_name):
    assert os.getuid() != 0
    libc = ctypes.CDLL(None, use_errno=True)
    libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                          ctypes.c_int, ctypes.c_int, ctypes.c_long]
    libc.mmap.restype = ctypes.c_void_p
    reservation = 16 * 1024 ** 3
    # PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE.
    address = libc.mmap(None, reservation, 0, 0x4022, -1, 0)
    assert address != ctypes.c_void_p(-1).value, os.strerror(ctypes.get_errno())
    bounds = f"{address:x}-{address + reservation:x}".encode()
    assert any(line.startswith(bounds + b" ---p")
               for line in Path("/proc/self/maps").read_bytes().splitlines())
    with open("/proc/self/pagemap", "rb", buffering=0) as pagemap:
        begin = address // PAGE * 8
        end = begin + reservation // PAGE * 8
        started = time.monotonic()
        for offset in range(begin, end, 64 * 1024):
            assert len(os.pread(pagemap.fileno(), 64 * 1024, offset)) == 64 * 1024
        full_read_seconds = time.monotonic() - started
    unit = delegate()
    # PATH_MAX limits one syscall argument. Descriptor-relative creation can
    # go much farther. Stay below the collector's 2,048-directory limit.
    directory, parts = directory_chain(os.fsencode(base), DIRECTORIES)
    assert len(b"/".join([os.fsencode(base), *parts])) > 350_000
    held = []
    files = []
    for label, mapped, deleted in (("linked", True, False), ("mapped-deleted", True, True),
                                    ("open-deleted", False, True)):
        leaf = name(label.encode() + b"-", NAME_MAX)
        handle, stat = cached(directory, leaf, mapped, deleted)
        held.append(handle)
        if mapped:
            path = b"/".join([os.fsencode(base), *parts, leaf]).replace(b"\n", rb"\012")
            maps = Path("/proc/self/maps").read_bytes()
            suffix = b" (deleted)" if deleted else b""
            assert path + suffix + b"\n" in maps, label
        elif deleted:
            try:
                os.readlink(f"/proc/self/fd/{handle}")
            except OSError as error:
                assert error.errno == errno.ENAMETOOLONG, error
            else:
                raise AssertionError("The fd link unexpectedly stored the full path")
        files.append({
            "parts": list(map(wire, [os.fsencode(Path(base).name), *parts])),
            "leaf": wire(leaf), "dev": stat.st_dev, "ino": stat.st_ino,
            "mapped": mapped, "deleted": deleted,
        })
    large_maps = {}
    for kind in ("repeat", "distinct", "deleted"):
        result = Path(base, f"maps-{kind}.json")
        worker = subprocess.Popen([sys.executable, "-B", __file__, "maps", str(directory),
                                   kind, str(result)], pass_fds=(directory,))
        large_maps[kind] = ready(result, worker)
    os.close(directory)

    holder = subprocess.Popen([unshare, "--user", "--map-root-user", "--mount",
                               sys.executable, "-B", __file__, "mount", base])
    mount = ready(Path(base, "mount.json"), holder)
    assert mount["namespace"] != os.readlink("/proc/self/ns/mnt")

    # Use relative ready filenames so the joined argument has no slash.
    os.chdir(base)
    pids = {}
    workers = []
    for kind, argv0 in (
        ("max", name(b"max-argv-", ARG_STRING - 1)),
        ("comm", b"comm-probe"),
        ("aggregate", name(b"all-argv-", ARG_STRING - 1)),
    ):
        result = Path(kind + ".json")
        args = [argv0, os.fsencode(result), kind.encode()]
        if kind == "aggregate":
            # Stay under the aggregate limit with room for exec's pointers and
            # executable name. The empty environment applies only to this worker.
            budget = os.sysconf("SC_ARG_MAX") - sum(len(arg) + 1 for arg in args) - 16 * 1024
            while budget > 0:
                length = min(budget, ARG_STRING)
                args.append(b"x" * (length - 1))
                budget -= length
        process = subprocess.Popen(args, executable=process_name,
                                   env={} if kind == "aggregate" else None)
        workers.append(process)
        pids[kind] = ready(result, process)
        proc = Path("/proc", str(process.pid))
        assert (proc / "comm").read_bytes() == COMM + b"\n"
        command = (proc / "cmdline").read_bytes()
        if kind == "aggregate":
            expected = b"_".join(args) + b"\0"
            assert len(expected) > 1024 * 1024 and command == expected
        elif kind == "max":
            assert command.split(b"\0", 1)[0] == argv0 and len(argv0) == ARG_STRING - 1
        else:
            assert command.startswith(b"\0")
    save(Path("ready.json"), {"pid": os.getpid(), "unit": wire(unit), "files": files,
                             "mount": mount, "processes": pids, "large_maps": large_maps,
                             "full_read_seconds": full_read_seconds})
    stay()


def check_file(rows, fact, unit, pid):
    from check import pid_of

    leaf = f'{fact["leaf"]} [{fact["dev"]}:{fact["ino"]}]'
    matches = [(key, sizes) for key, sizes in rows.items() if key[4] and key[4][-1] == leaf]
    assert matches, (leaf, "missing file bytes")
    assert [sum(sizes[i] for _, sizes in matches) for i in range(2)] == [FILE_BYTES] * 2, leaf
    for key, _ in matches:
        assert key[2] == unit, (leaf, key[2])
        assert pid_of(key) == pid, (leaf, key[3])
        if "parts" in fact:
            parents = (["<deleted, still open>"] if fact["deleted"] else []) + fact["parts"]
            assert key[4][1:-1] == tuple(parents), (leaf, len(key[4]), len(parents))
            assert key[4][0].endswith("/ext4 (ext4)"), key[4][0]
        else:
            assert "not mounted (tmpfs)" in key[4][0], key[4][0]


def verify(facts_path, model_path):
    from check import cm, pid_of
    from interactive import completed, finished, launch

    facts = json.loads(Path(facts_path).read_text())
    print(f"16 GiB empty pagemap payload read in {facts['full_read_seconds']:.4f} s")
    model = cm.read(model_path)
    rows = cm.tables(model, False)["Measured"]
    unit = tuple(facts["unit"].strip("/").split("/"))
    for fact in facts["files"]:
        check_file(rows, fact, unit, facts["pid"] if fact["mapped"] else None)
    mount = facts["mount"]
    assert os.readlink("/proc/self/ns/mnt") != mount["namespace"]
    check_file(rows, mount, unit, mount["pid"])
    for kind, pid in facts["processes"].items():
        process = model["processes"][str(pid)]
        command = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0", 1)[0]
        # The guest is small enough for its plain maximum argument to fit
        # the per-PID share. The rewritten argument exceeds the 1 MiB read cap.
        expected = wire(COMM if kind == "aggregate" else command or COMM)
        actual = process["program"]
        assert actual == expected, (kind, len(actual), len(expected), actual[:30])
        assert process["comm"] == wire(COMM), kind
        assert process["unit"] == facts["unit"], (kind, process["unit"])
        process_rows = {key[3][-1] for key in rows if pid_of(key) == pid}
        assert process_rows == {f"{expected} ({pid})"}, (kind, len(process_rows))

    terminal = launch(("ncmu", model_path), width=180)
    completed(terminal)
    terminal.key(b"5")
    # Include the bytes on both sides of the controls in the displayed prefix.
    screen = "\n".join(terminal.screen.display)
    for prefix in ("max-argv-", "comm)"):
        assert prefix + "%FF??Q" in screen, (prefix, screen)
    os.write(terminal.master, b"q")
    finished(terminal)
    # ESC starts valid terminal sequences too. Check the fixture's own ESC+Q
    # pair and line breaks following its distinctive byte prefixes.
    assert b"\x1bQ" not in terminal.output
    for prefix in (b"max-argv-", b"comm)"):
        assert all(prefix + odd + end not in terminal.output
                   for odd in (b"", b"\xff", b"%FF", b"%ff", "\uFFFD".encode())
                   for end in (b"\n", b"\r\n")), prefix
    terminal.output.decode("utf-8")
    print("ok: full fixture names and byte attribution; saved scan opened on a PTY")


def verify_maps(facts_path, model_path, mode):
    from check import cm, pid_of

    facts = json.loads(Path(facts_path).read_text())
    rows = cm.tables(cm.read(model_path), False)["Measured"]
    for kind, fixture in facts["large_maps"].items():
        expected = set(fixture["leaves"])
        kept = {}
        omitted = [0, 0]
        for key, sizes in rows.items():
            path = key[4]
            if pid_of(key) != fixture["pid"] or not path or "/ext4" not in path[0]:
                continue
            leaf = path[-1]
            if leaf == "<name not kept>":
                omitted = [a + b for a, b in zip(omitted, sizes)]
                continue
            matches = [name for name in expected if leaf == name or leaf.endswith("/" + name)
                       or leaf.endswith("/" + name.replace(" [", " (deleted) ["))]
            assert len(matches) == 1, (kind, leaf[-300:])
            kept[matches[0]] = [a + b for a, b in zip(kept.get(matches[0], [0, 0]), sizes)]
        if mode == "kernel":
            assert kept.keys() == expected, kind
        if kind == "repeat" and mode == "maps":
            # One inode is mapped on both sides of the cutoff. Its fair share
            # is divided by reference, with residual bytes rotated by PFN.
            actual = kept[fixture["first"]]
            assert [a + b for a, b in zip(actual, omitted)] == [PAGE, PAGE], (actual, omitted)
            count, clipped = fixture["mappings"], fixture["clipped"]
            assert 0 < clipped < count, fixture
            quotient, residual = divmod(PAGE, count)
            low = clipped * quotient + max(0, residual - (count - clipped))
            high = clipped * quotient + min(clipped, residual)
            assert low <= omitted[0] <= high, (omitted, low, high, fixture)
        else:
            assert all(size == [PAGE, PAGE] for size in kept.values()), kind
            assert omitted == [PAGE * (len(expected) - len(kept))] * 2, (kind, omitted, len(kept))
            if mode == "maps":
                assert kept.get(fixture["first"]) == [PAGE, PAGE], kind
                assert fixture["last"] not in kept and any(omitted), (kind, len(kept), omitted)
    print(f"ok: exact mapping fixture labels and bytes ({mode})")


if __name__ == "__main__":
    command, *args = sys.argv[1:]
    {"hold": hold, "mount": mount_holder, "maps": lambda fd, *rest: maps_holder(int(fd), *rest),
     "verify": verify, "verify-maps": verify_maps}[command](*args)
