#!/usr/bin/env python3
"""Processes that hold memory of known kinds for the VM tests.

usage: fixtures.py NAME FACTS.json

Sets up the memory of one fixture, writes to FACTS.json the processes that hold
it and what a scan has to say about it, and waits to be stopped. check.py reads
the expectations: the rows they select, summed, must be in the ranges given; and
of the pagemap entries, how many of each kind an address range has."""

import ctypes
import json
import mmap
import os
from pathlib import Path
import re
import signal
import sys
import time

MIB = 1024 * 1024
PAGE = os.sysconf("SC_PAGE_SIZE")
LIBC = ctypes.CDLL(None, use_errno=True)
MADV_HUGEPAGE, MADV_NOHUGEPAGE, MADV_PAGEOUT, MADV_GUARD_INSTALL = 14, 15, 21, 102
MAP_HUGETLB = 0x40000
CLONE_VM = 0x100

SHMEM = ["In-memory files (tmpfs, shm)"]
ANONYMOUS = ["Process memory (anonymous)"]
FILE_DATA = ["Cached files", "File data"]
HUGE_POOL = ["Kernel", "Huge page pool"]
SWAP = ["Logical swap"]
# Logical swap is two tables: the processes that refer to it, and the services
# it is charged to.
SWAP_PROCESSES, SWAP_PLACES = "Logical swap, factor 1", "Logical swap, factor 2"

FIXTURES = {}
# What has to stay allocated while the fixture waits.
held = []


def fixture(function):
    FIXTURES[function.__name__] = function
    return function


def unit():
    """The name of this process's service."""
    return Path("/proc/self/cgroup").read_text().strip().rsplit("/", 1)[-1]


def kernel_bytes(field, pid="self", file="smaps_rollup"):
    """A size the kernel reports about a process."""
    text = Path(f"/proc/{pid}/{file}").read_text()
    return int(re.search(rf"^{field}:\s+(\d+) kB", text, re.M)[1]) * 1024


def anonymous(size, *advice):
    """A private anonymous mapping with every page written."""
    area = mmap.mmap(-1, size, mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)
    for item in advice:
        area.madvise(item)
    touch(area, write=True)
    held.append(area)
    return area


def entries(pid, start, size, **counts):
    """How many pagemap entries of each kind a dump has in an address range."""
    return dict(pid=pid, start=start, end=start + size, counts=counts)


def touch(area, write=False):
    for offset in range(0, len(area), PAGE):
        if write:
            area[offset] = 1
        else:
            area[offset]


def address(area):
    return ctypes.addressof(ctypes.c_char.from_buffer(area))


def mapped_file(path, size, write):
    """A shared mapping of a file of this size, with every page read or written."""
    descriptor = os.open(path, os.O_RDWR)
    area = mmap.mmap(descriptor, size, mmap.MAP_SHARED,
                     mmap.PROT_READ | (mmap.PROT_WRITE if write else 0))
    os.close(descriptor)
    touch(area, write)
    held.append(area)
    return area


def filled(path, size):
    with open(path, "wb") as stream:
        for _ in range(size // MIB):
            stream.write(os.urandom(MIB))


def rows(type_, size, *, pid="any", unit="any", file=None, state=None, table="Measured",
         fair=None, represented=None):
    """An expectation: both accountings hold `size` bytes unless given as ranges."""
    def span(value):
        value = size if value is None else value
        return list(value) if isinstance(value, (list, tuple)) else [value, value]

    return dict(table=table, type=type_, pid=pid, unit=unit, file=file, state=state,
                fair=span(fair), represented=span(represented))


def near(size, slack=256 * 1024):
    return [size - slack, size + slack]


def charged(size):
    """The expectation that this service is charged for `size` bytes of swap."""
    span = [size, size + MIB]
    return rows(None, size, unit=unit(), table=SWAP_PLACES, fair=span, represented=span)


def swap_out(area):
    """Move a whole mapping to swap."""
    for _ in range(100):
        area.madvise(MADV_PAGEOUT)
        if kernel_bytes("Swap") >= len(area):
            return
        time.sleep(0.1)
    raise AssertionError(f"Only {kernel_bytes('Swap')} bytes went to swap")


def forked(function):
    """Run `function` in a child that then waits; returns once it has."""
    reading, writing = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(reading)
        function()
        os.write(writing, b"x")
        while True:
            signal.pause()
    os.close(writing)
    assert os.read(reading, 1) == b"x", "A child of the fixture failed"
    os.close(reading)
    return pid


@fixture
def private():
    anonymous(64 * MIB, MADV_NOHUGEPAGE)
    size = kernel_bytes("Anonymous")
    assert size >= 64 * MIB
    return [os.getpid()], [rows(ANONYMOUS, near(size), pid=os.getpid(), unit=unit(), state="<n/a>")]


@fixture
def shared_a():
    filled("/dev/shm/fix-shared", 16 * MIB)
    mapped_file("/dev/shm/fix-shared", 16 * MIB, write=False)
    return [os.getpid()], []


@fixture
def shared_b():
    mapped_file("/dev/shm/fix-shared", 16 * MIB, write=False)
    other, = json.loads(Path("/run/fixtures/shared_a.json").read_text())["pids"]
    # The page is charged to the service that wrote it.
    common = dict(unit="fix-shared_a.service", file="fix-shared", state="dirty")
    # Represented bytes go to the lowest PID in the page's service, which holds
    # one of the two.
    shared = [rows(SHMEM, 8 * MIB, pid=other, represented=16 * MIB, **common),
              rows(SHMEM, 8 * MIB, pid=os.getpid(), represented=0, **common)]
    return [os.getpid()], shared + [rows(SHMEM, 16 * MIB, **common)]


@fixture
def files():
    filled("/ext4/fix-clean", 16 * MIB)
    descriptor = os.open("/ext4/fix-clean", os.O_RDONLY)
    os.fsync(descriptor)
    os.posix_fadvise(descriptor, 0, 0, os.POSIX_FADV_DONTNEED)
    os.close(descriptor)
    mapped_file("/ext4/fix-clean", 16 * MIB, write=False)
    with open("/ext4/fix-dirty", "wb") as stream:
        stream.truncate(16 * MIB)
    mapped_file("/ext4/fix-dirty", 16 * MIB, write=True)
    return [os.getpid()], [
        rows(FILE_DATA, 16 * MIB, pid=os.getpid(), unit=unit(), file=f"fix-{state}", state=state)
        for state in ("clean", "dirty")]


@fixture
def btrfs():
    """A file on Btrfs that is mapped, and one that no process maps."""
    for name in ("fix-btrfs", "fix-btrfs-lone"):
        filled(f"/btrfs/{name}", 8 * MIB)
        descriptor = os.open(f"/btrfs/{name}", os.O_RDONLY)
        os.fsync(descriptor)
        os.close(descriptor)
    # Pages just written wait in per-CPU batches, and count as no file's until
    # they are on an LRU list; compaction drains the batches. It also takes
    # pages out of mappings (smaps shows it), so that it comes before any.
    Path("/proc/sys/vm/compact_memory").write_text("1")
    mapped_file("/btrfs/fix-btrfs", 8 * MIB, write=False)
    return [os.getpid()], [
        rows(FILE_DATA, 8 * MIB, pid=pid, unit=unit(), file=file, state="clean")
        for pid, file in ((os.getpid(), "fix-btrfs"), ("<none>", "fix-btrfs-lone"))]


@fixture
def inner():
    """A process of a container: anonymous memory and a file of its own."""
    filled("/ext4/fix-inner", 8 * MIB)
    descriptor = os.open("/ext4/fix-inner", os.O_RDONLY)
    os.fsync(descriptor)
    os.close(descriptor)
    mapped_file("/ext4/fix-inner", 8 * MIB, write=False)
    anonymous(32 * MIB, MADV_NOHUGEPAGE)
    size = kernel_bytes("Anonymous")
    return [os.getpid()], [
        rows(ANONYMOUS, near(size), pid=os.getpid(), unit=unit(), state="<n/a>"),
        rows(FILE_DATA, 8 * MIB, pid=os.getpid(), unit=unit(), file="fix-inner", state="clean")]


@fixture
def objects():
    """A folder with enough inodes and dentries to be listed."""
    os.mkdir("/ext4/fix-objects")
    for number in range(3000):
        os.close(os.open(f"/ext4/fix-objects/{number}", os.O_WRONLY | os.O_CREAT, 0o600))
    return [os.getpid()], []


@fixture
def swapped():
    swap_out(anonymous(32 * MIB, MADV_NOHUGEPAGE))
    size = kernel_bytes("Swap")
    return ([os.getpid()],
            [rows(SWAP, size, pid=os.getpid(), table=SWAP_PROCESSES, state="<n/a>"), charged(size)],
            [entries(os.getpid(), address(held[-1]), 32 * MIB, swapped=32 * MIB // PAGE)])


@fixture
def swapfork():
    area = anonymous(32 * MIB, MADV_NOHUGEPAGE)
    swap_out(area)
    size = kernel_bytes("Swap")
    pids = [os.getpid(), forked(lambda: None)]
    # A slot is represented by the lowest PID that refers to it.
    shares = [rows(SWAP, size // 2, pid=pid, table=SWAP_PROCESSES, state="<n/a>",
                   represented=size if pid == min(pids) else 0) for pid in pids]
    return (pids,
            shares + [rows(SWAP, size, pid=pids, table=SWAP_PROCESSES, state="<n/a>"), charged(size)],
            [entries(pid, address(area), 32 * MIB, swapped=32 * MIB // PAGE) for pid in pids])


@fixture
def unmapped():
    return unmapped_shmem("fix-unmapped", 16 * MIB)


@fixture
def late_group():
    # Only attribution is under test. The live scan can omit some frames.
    return unmapped_shmem("fix-late_group", MIB)


def unmapped_shmem(name, minimum):
    size = 16 * MIB
    filled(f"/dev/shm/{name}", size)
    # The service has a page or so of tmpfs besides the file.
    span = [minimum, size + 64 * 1024]
    return [os.getpid()], [rows(SHMEM, size, pid="<none>", unit=unit(), file=name,
                                state="dirty", fair=span, represented=span)]


@fixture
def thp():
    huge = 2 * MIB
    area = mmap.mmap(-1, 64 * MIB + huge, mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)
    held.append(area)
    start = -address(area) % huge
    area.madvise(MADV_HUGEPAGE)
    for offset in range(start, start + 64 * MIB, PAGE):
        area[offset] = 1
    assert kernel_bytes("AnonHugePages") >= 64 * MIB, "No transparent huge pages"
    size = kernel_bytes("Anonymous")
    return ([os.getpid()], [rows(ANONYMOUS, near(size), pid=os.getpid(), unit=unit(), state="<n/a>")],
            [entries(os.getpid(), address(area) + start, 64 * MIB, present=64 * MIB // PAGE)])


def hugetlb_unit():
    """Huge pages of the pool are charged to a service only if cgroup2 is
    mounted to account them."""
    mounts = Path("/proc/self/mountinfo").read_text()
    return unit() if "memory_hugetlb_accounting" in mounts else "<root>"


def huge_rows(size):
    return [rows(HUGE_POOL, size, pid=os.getpid(), unit=hugetlb_unit(), file="<none>",
                 state="<n/a>")]


@fixture
def hugeanon():
    area = mmap.mmap(-1, 32 * MIB, mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS | MAP_HUGETLB)
    touch(area, write=True)
    held.append(area)
    assert kernel_bytes("Private_Hugetlb") == 32 * MIB
    return ([os.getpid()], huge_rows(32 * MIB),
            [entries(os.getpid(), address(area), 32 * MIB, present=32 * MIB // PAGE)])


@fixture
def hugefile():
    # The pages of a file left by an earlier run stay charged to what was then.
    Path("/hugetlb/fix-huge").unlink(missing_ok=True)
    descriptor = os.open("/hugetlb/fix-huge", os.O_RDWR | os.O_CREAT, 0o600)
    os.ftruncate(descriptor, 16 * MIB)
    os.close(descriptor)
    area = mapped_file("/hugetlb/fix-huge", 16 * MIB, write=True)
    return ([os.getpid()], huge_rows(16 * MIB),
            [entries(os.getpid(), address(area), 16 * MIB, present=16 * MIB // PAGE)])


@fixture
def clonevm():
    anonymous(32 * MIB, MADV_NOHUGEPAGE)
    stack = ctypes.create_string_buffer(64 * 1024)
    held.append(stack)
    top = ctypes.c_void_p((ctypes.addressof(stack) + len(stack)) & ~15)
    child = LIBC.clone(ctypes.cast(LIBC.pause, ctypes.c_void_p), top,
                       CLONE_VM | signal.SIGCHLD, None)
    assert child > 0, os.strerror(ctypes.get_errno())
    pids = [os.getpid(), child]
    size = kernel_bytes("Anonymous")
    # Each process that observes the address space shares its pages.
    # Both are in one service, so the lower PID represents every page.
    shares = [rows(ANONYMOUS, near(size // 2), pid=pid, unit=unit(), state="<n/a>",
                   represented=near(size) if pid == min(pids) else 0) for pid in pids]
    return pids, shares + [rows(ANONYMOUS, near(size), pid=pids, unit=unit(), state="<n/a>")]


@fixture
def special():
    """Entries that only comparing the ways to read pagemap looks at: the zero
    page, a guard region and a mapping that is partly swapped."""
    zero = mmap.mmap(-1, 4 * MIB, mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)
    zero.madvise(MADV_NOHUGEPAGE)
    touch(zero)
    held.append(zero)
    guarded = anonymous(MIB, MADV_NOHUGEPAGE)
    start = ctypes.c_void_p(address(guarded) + MIB // 2)
    half = ctypes.c_size_t(MIB // 2)
    # Guard regions came with Linux 6.13; before that, no access is the nearest
    # thing, and the pages stay.
    kind = "present"
    if tuple(map(int, os.uname().release.split(".")[:2])) >= (6, 13):
        assert LIBC.madvise(start, half, MADV_GUARD_INSTALL) == 0, os.strerror(ctypes.get_errno())
        kind = "guard"
    else:
        assert LIBC.mprotect(start, half, 0) == 0
    mixed = anonymous(4 * MIB, MADV_NOHUGEPAGE)
    chunks = range(0, 4 * MIB, 128 * 1024)
    for _ in range(100):
        for offset in chunks:
            mixed.madvise(MADV_PAGEOUT, offset, 64 * 1024)
        if kernel_bytes("Swap") == 2 * MIB:
            break
        time.sleep(0.1)
    assert kernel_bytes("Swap") == 2 * MIB, kernel_bytes("Swap")
    pid = os.getpid()
    return [pid], [], [
        entries(pid, address(zero), 4 * MIB, zero=4 * MIB // PAGE),
        entries(pid, address(guarded) + MIB // 2, MIB // 2, **{kind: MIB // 2 // PAGE}),
        entries(pid, address(mixed), 4 * MIB, swapped=2 * MIB // PAGE, present=2 * MIB // PAGE)]


@fixture
def later():
    """Memory that appears between two scans."""
    anonymous(256 * MIB, MADV_NOHUGEPAGE)
    return [os.getpid()], []


@fixture
def large():
    """Memory that many processes map, so that the scan has many references."""
    size, processes = 512 * MIB, 48
    filled("/dev/shm/fix-large", size)

    def map_all():
        descriptor = os.open("/dev/shm/fix-large", os.O_RDONLY)
        held.append(mmap.mmap(descriptor, size, mmap.MAP_SHARED | mmap.MAP_POPULATE,
                              mmap.PROT_READ))
        os.close(descriptor)

    return [forked(map_all) for _ in range(processes)], []


def main():
    name, output = sys.argv[1:]
    # What a fixture says of pagemap entries is optional.
    pids, expectations, *counted = FIXTURES[name]()
    facts = Path(output)
    partial = facts.with_suffix(".partial")
    partial.write_text(json.dumps(dict(pids=pids, expect=expectations,
                                  entries=counted[0] if counted else [])))
    partial.rename(facts)
    while True:
        signal.pause()


if __name__ == "__main__":
    main()
