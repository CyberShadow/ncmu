#!/usr/bin/env python3
"""Processes that keep starting, forking, replacing their programs, remapping
their memory and exiting, and files that keep being made, renamed and removed.

usage: churn.py COUNTFILE

Writes to COUNTFILE how many processes have started, how many have ended and,
for each of /ext4, /btrfs and /dev/shm, how many files were made there.
The last two counts are cgroups created and removed."""

import mmap
import os
from pathlib import Path
import random
import signal
import subprocess
import sys

MIB = 1024 * 1024
PAGE = os.sysconf("SC_PAGE_SIZE")
SPAWNERS = 6
SERVICE_WORKERS = 3
# A service's PATH does not name the system's programs.
SLEEP = "/run/current-system/sw/bin/sleep"
# Where files are made.
ROOTS = ("/ext4", "/btrfs", "/dev/shm")
COLUMNS = 7
WORKERS = len(ROOTS) + SERVICE_WORKERS + SPAWNERS
COUNTER_BYTES = WORKERS * COLUMNS * 8


def totals(counters):
    assert len(counters) == COUNTER_BYTES
    # Native Q accesses copy each aligned word in one piece on x86-64.
    with memoryview(counters).cast("Q") as words:
        return [sum(words[column::COLUMNS]) for column in range(COLUMNS)]


def scan(count, output, log):
    with open(count, "rb") as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as counters:
        with open(log, "w") as stderr:
            before = totals(counters)
            subprocess.run(["timeout", "--kill-after=5s", "240s", "ncmu", "-o", output],
                           stdout=stderr, stderr=stderr, check=True)
            after = totals(counters)
        print(*(end - start for start, end in zip(before, after)))
    print(Path(log).read_text(), end="")


def remap():
    area = mmap.mmap(-1, random.randrange(1, 8) * MIB, mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)
    for _ in range(4):
        for offset in range(0, len(area), PAGE):
            area[offset] = 1
        area.resize(random.randrange(1, 16) * MIB)
    area.close()


def short_life():
    child = os.fork()
    if child:
        return child
    remap()
    if random.random() < 0.5:
        os.execv(SLEEP, ["sleep", "0.02"])
    os._exit(0)


def files(root, increment, column, stopping):
    """Directories of cached files that are made, moved and removed, some while
    they are open. Each file that went through this is told on `events`."""
    number = 0
    held = []
    while not stopping[0]:
        number += 1
        directory = Path(root, f"churn-{number % 7}", "below")
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / f"file-{number % 101}"
        path.write_bytes(os.urandom(random.randrange(1, 64) * PAGE))
        increment(column)
        held.append(path.open("rb"))
        if len(held) > 8:
            held.pop(0).close()
        moved = path.with_name(f"moved-{number % 13}")
        path.rename(moved)
        if number % 2:
            moved.unlink()
        if number % 5 == 0:
            for old in directory.iterdir():
                old.unlink()
            directory.rmdir()
            directory.parent.rmdir()


def services(subtree, worker, increment, stopping):
    cgroup = subtree / f"service-{worker}"
    path = Path("/ext4", f"churn-service-{worker}")
    cached = 2 * MIB
    remove_first = False
    while not stopping[0]:
        cgroup.mkdir()
        increment(5)
        ready, charged = os.pipe()
        release, checked = os.pipe()
        child = os.fork()
        if child == 0:
            os.close(ready)
            os.close(checked)
            (cgroup / "cgroup.procs").write_text(f"{os.getpid()}\n")
            memory = os.urandom(cached)
            path.write_bytes(memory)
            os.write(charged, b"1")
            assert os.read(release, 1) == b"1"
            os._exit(0)

        os.close(charged)
        os.close(release)
        assert os.read(ready, 1) == b"1", cgroup
        os.close(ready)
        assert int((cgroup / "memory.current").read_text()) >= 2 * cached, cgroup
        os.write(checked, b"1")
        os.close(checked)
        assert os.waitpid(child, 0)[1] == 0, cgroup
        if not remove_first:
            path.unlink()
        cgroup.rmdir()
        increment(6)
        if remove_first:
            path.unlink()
        remove_first = not remove_first


def main():
    count = Path(sys.argv[1])
    unified, = Path("/proc/self/cgroup").read_text().splitlines()
    tree = Path("/sys/fs/cgroup") / unified.removeprefix("0::/")
    workers = tree / "workers"
    workers.mkdir()
    (workers / "cgroup.procs").write_text(f"{os.getpid()}\n")
    (tree / "cgroup.subtree_control").write_text("+memory\n")

    # KillMode=mixed sends SIGTERM to the supervisor alone. Let each worker
    # finish its current operation, including the children it is waiting for.
    stopping = mmap.mmap(-1, 1)
    inherited_mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM})
    signal.signal(signal.SIGTERM, lambda *_: stopping.__setitem__(0, 1))
    with count.open("w+b") as file:
        file.truncate(COUNTER_BYTES)
        with mmap.mmap(file.fileno(), 0) as counters, memoryview(counters).cast("Q") as words:
            for worker in range(WORKERS):
                if os.fork() != 0:
                    continue
                signal.signal(signal.SIGTERM, signal.SIG_DFL)
                signal.pthread_sigmask(signal.SIG_SETMASK, inherited_mask)

                def increment(column):
                    words[worker * COLUMNS + column] += 1

                if worker < len(ROOTS):
                    files(ROOTS[worker], increment, 2 + worker, stopping)
                elif worker < len(ROOTS) + SERVICE_WORKERS:
                    services(tree, worker, increment, stopping)
                else:
                    random.seed()
                    while not stopping[0]:
                        children = random.randrange(1, 4)
                        for _ in range(children):
                            short_life()
                            increment(0)
                        for _ in range(children):
                            assert os.wait()[1] == 0, "A short life ended badly"
                            increment(1)
                        remap()
                os._exit(0)
            signal.pthread_sigmask(signal.SIG_SETMASK, inherited_mask)
            for _ in range(WORKERS):
                child, status = os.wait()
                if status != 0 or not stopping[0]:
                    raise RuntimeError(f"Churn worker {child} exited: {status}")
    print("All churn workers finished", flush=True)


if __name__ == "__main__":
    if sys.argv[1] == "scan":
        scan(*sys.argv[2:])
    elif sys.argv[1] == "ready":
        with open(sys.argv[2], "rb") as file:
            data = file.read()
        sys.exit(not (len(data) == COUNTER_BYTES and all(totals(data))))
    else:
        main()
