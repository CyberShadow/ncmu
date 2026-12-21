#!/usr/bin/env python3
"""Capture Linux memory accounting interfaces without reading data-file contents."""

import argparse
from collections import Counter
from contextlib import contextmanager, ExitStack
import ctypes
from datetime import datetime, timezone
import errno
import gzip
import json
import os
from pathlib import Path
import re
import resource
import stat
import struct
import sys
import time

PAGE_SIZE = os.sysconf("SC_PAGE_SIZE")
CHUNK = 1024 * 1024
DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
PIN_FLAGS = os.O_PATH | os.O_NOFOLLOW
LIBC = ctypes.CDLL(None, use_errno=True)
SYSCALLS = {"x86_64": (451, 251), "aarch64": (451, 30)}
PROC = Path("/proc")
SYS = Path("/sys")
VMA = re.compile(rb"^([0-9a-f]+)-([0-9a-f]+) [r-][w-][x-][ps] ", re.MULTILINE)
CACHE_FIELDS = ("cache", "dirty", "writeback", "evicted", "recently_evicted")
CGROUP_FILES = """
memory.current memory.stat memory.swap.current memory.zswap.current
memory.events memory.events.local memory.max memory.high memory.low memory.min
memory.swap.max memory.swap.events memory.zswap.max memory.zswap.writeback
memory.peak memory.pressure memory.numa_stat cgroup.procs cgroup.controllers cgroup.type
""".split()
GLOBAL_PROC = """
meminfo vmstat zoneinfo buddyinfo slabinfo vmallocinfo swaps stat
pressure/memory sysvipc/shm net/sockstat net/sockstat6 iomem filesystems
self/mountinfo
""".split()
# Mount types that expose kernel/control interfaces, rather than ordinary files.
PSEUDO = set("""
proc sysfs cgroup cgroup2 devtmpfs devpts securityfs debugfs tracefs configfs
pstore efivarfs bpf mqueue hugetlbfs autofs binfmt_misc rpc_pipefs fusectl
selinuxfs smackfs nsfs resctrl functionfs usbfs binder binderfs pipefs
sockfs anon_inodefs dma-buf-secretmem secretmem devfs rootfs
""".split())
# These mm trees contain knobs and counters. In particular, page_idle is excluded.
# Servers and userspace filesystem implementations can update timestamps
# independently of local O_NOATIME, especially on directory enumeration.
UNVERIFIED_NOATIME = set("nfs nfs4 cifs smb3 smbfs 9p ceph afs ncpfs vboxsf fuse fuseblk".split())
MM_TREES = ("transparent_hugepage", "hugepages", "ksm", "lru_gen", "numa", "swap")
BLOCKED_SYSFS = {"uevent", "power", "subsystem", "device", "driver", "holders",
                 "slaves", "statfs", "compact", "compact_node", "stat_refresh"}


def timestamp():
    return datetime.now(timezone.utc).isoformat()


def progress(message):
    print(message, file=sys.stderr, flush=True)


def fd_path(fd):
    return PROC / "self/fd" / str(fd)


def dump(stream, value):
    stream.write(json.dumps(value, ensure_ascii=True) + "\n")


def decode(data):
    return data.decode("utf-8", "surrogateescape")


def merged_ranges(ranges):
    merged = []
    for start, end in sorted(ranges):
        if merged and start <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], end)
        else:
            merged.append([start, end])
    return merged


def zone_ranges(data):
    ranges = []
    for section in re.split(rb"^Node .*?, zone\s+\S+\s*$", data, flags=re.MULTILINE)[1:]:
        start = re.search(rb"^\s*start_pfn:\s+(\d+)", section, re.MULTILINE)
        span = re.search(rb"^\s*spanned\s+(\d+)", section, re.MULTILINE)
        present = re.search(rb"^\s*present\s+(\d+)", section, re.MULTILINE)
        if present is not None and not int(present[1]):
            continue
        if span is None or (int(span[1]) and start is None):
            raise ValueError("zoneinfo has a zone without a usable spanned PFN range")
        if int(span[1]):
            ranges.append((int(start[1]), int(start[1]) + int(span[1])))
    return merged_ranges(ranges)


def mount_string(value):
    return os.fsdecode(re.sub(rb"\\([0-7]{3})", lambda m: bytes([int(m[1], 8)]), value))


def parse_mounts(data):
    for line in data.splitlines():
        left, right = line.split(b" - ", 1)
        fields = left.split()
        yield {
            "id": int(fields[0]),
            "device": tuple(map(int, fields[2].split(b":"))),
            "root": mount_string(fields[3]),
            "path": mount_string(fields[4]),
            "type": decode(right.split()[0]),
        }


def mount_id(fd):
    with open(PROC / "self/fdinfo" / str(fd), "rb") as source:
        for line in source:
            if line.startswith(b"mnt_id:"):
                return int(line.split()[1])
    raise OSError(errno.ENODATA, "mnt_id missing from fdinfo")


def cachestat(syscall, fd):
    interval = (ctypes.c_uint64 * 2)(0, 0)
    counters = (ctypes.c_uint64 * 5)()
    if LIBC.syscall(syscall, fd, ctypes.byref(interval), ctypes.byref(counters), 0) < 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))
    return dict(zip(CACHE_FIELDS, counters))


class Capture:
    def __init__(self, out, out_stat, errors):
        self.out = out
        self.out_identity = (out_stat.st_dev, out_stat.st_ino)
        self.errors = errors
        self.sections = {}
        self.section = "setup"
        self.counts = Counter()
        self.manifest = {
            "format": 1, "start": timestamp(), "kernel": os.uname().release,
            "architecture": os.uname().machine, "page_size": PAGE_SIZE,
            "byte_order": sys.byteorder, "cpu_count": os.cpu_count(),
            "euid": os.geteuid(), "sections": self.sections,
        }

    def error(self, operation, path, exc):
        code = getattr(exc, "errno", None)
        self.counts[(self.section, operation, errno.errorcode.get(code, "other"))] += 1
        dump(self.errors, {
            "section": self.section, "operation": operation, "path": str(path),
            "errno": code, "error": str(exc),
        })

    def reading(self):
        """Memory counters at one edge of a section, to date the other sources by."""
        values = {"time": timestamp()}
        for name in ("meminfo", "vmstat"):
            data = self.read(PROC / name)
            if data is not None:
                values[name] = decode(data)
        return values

    @contextmanager
    def part(self, name):
        previous_section = self.section
        self.section = name
        progress(f"Starting {name}")
        start, cpu = time.monotonic(), time.process_time()
        stats = {"before": self.reading()}
        self.sections[name] = stats
        try:
            yield stats
        finally:
            stats["after"] = self.reading()
            self.section = previous_section
            stats.update(wall_seconds=round(time.monotonic() - start, 3),
                         cpu_seconds=round(time.process_time() - cpu, 3))
            progress(f"Finished {name} in {stats['wall_seconds']:.3f} s "
                     f"({stats['cpu_seconds']:.3f} s CPU)")

    @contextmanager
    def compressed(self, name, binary=False):
        with (self.out / (name + ".gz")).open("xb") as target:
            with gzip.open(target, "wb" if binary else "wt", compresslevel=1) as stream:
                yield stream

    def read(self, path, *, dir_fd=None, label=None):
        try:
            with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dir_fd), "rb") as source:
                return source.read()
        except OSError as exc:
            self.error("read", label or path, exc)
            return None

    def entries(self, path, label=None):
        try:
            return sorted(os.listdir(path))
        except OSError as exc:
            self.error("list", label or path, exc)
            return []

    def priority(self):
        try:
            os.setpriority(os.PRIO_PROCESS, 0, 19)
        except OSError as exc:
            self.error("nice", "self", exc)
        syscall = SYSCALLS.get(os.uname().machine)
        if syscall is None:
            self.error("ioprio_set", "self", OSError(errno.ENOSYS, "unknown syscall number"))
        elif LIBC.syscall(syscall[1], 1, 0, 3 << 13) < 0:
            code = ctypes.get_errno()
            self.error("ioprio_set", "self", OSError(code, os.strerror(code)))

    def sys_tree(self, path, save, depth):
        for name in self.entries(path):
            if name in BLOCKED_SYSFS:
                continue
            item = path / name
            try:
                mode = item.lstat().st_mode
            except OSError as exc:
                self.error("lstat", item, exc)
                continue
            if stat.S_ISDIR(mode) and depth:
                self.sys_tree(item, save, depth - 1)
            elif stat.S_ISREG(mode) and mode & 0o444:
                save(item)

    def global_data(self):
        selected = {}
        with self.compressed("global.jsonl") as stream:
            def save(path):
                data = self.read(path)
                if data is not None:
                    dump(stream, {"path": str(path), "text": decode(data)})
                return data

            for name in GLOBAL_PROC:
                data = save(PROC / name)
                if name in {"meminfo", "zoneinfo", "iomem", "self/mountinfo"}:
                    selected[name] = data
            boot_args = self.read(PROC / "cmdline")
            # With page_owner enabled, pagetypeinfo drains per-CPU free pages.
            if boot_args is not None:
                if re.search(rb'(?:^|[\s"])page_owner(?:[\s="]|$)', boot_args):
                    self.error("skip", PROC / "pagetypeinfo",
                               ValueError("page_owner boot option may make this read drain free pages"))
                else:
                    save(PROC / "pagetypeinfo")
            self.sys_tree(PROC / "sys/vm", save, 0)
            for mount in parse_mounts(selected["self/mountinfo"] or b""):
                if mount["type"] == "tmpfs":
                    path = mount["path"]
                    try:
                        fd = os.open(path, PIN_FLAGS)
                        try:
                            if mount_id(fd) != mount["id"]:
                                raise OSError(errno.EXDEV, "mount hidden or changed since mountinfo")
                            fs = os.fstatvfs(fd)
                        finally:
                            os.close(fd)
                    except OSError as exc:
                        self.error("statvfs", path, exc)
                        continue
                    dump(stream, {"path": path, "mount_id": mount["id"], "statvfs": {
                        name: getattr(fs, name) for name in
                        ("f_blocks", "f_bfree", "f_bavail", "f_frsize", "f_files", "f_ffree")
                    }})
            for path in [SYS / "module/zswap/parameters", *(SYS / "kernel/mm" / n for n in MM_TREES)]:
                self.sys_tree(path, save, 4)
            for name in self.entries(SYS / "fs/btrfs"):
                if re.fullmatch(r"[a-f0-9-]{36}", name):
                    self.sys_tree(SYS / "fs/btrfs" / name, save, 3)
            for name in self.entries(SYS / "devices/system/node"):
                if re.fullmatch(r"node\d+", name):
                    for entry in ("meminfo", "vmstat", "numastat", "cpulist", "distance"):
                        save(SYS / "devices/system/node" / name / entry)
            for name in self.entries(SYS / "class/drm"):
                if re.fullmatch(r"card\d+", name):
                    card = SYS / "class/drm" / name
                    save(card / "dev")
                    device = card / "device"
                    for attr in self.entries(device):
                        if attr.startswith("mem_info_") or attr in {"vendor", "device", "class", "numa_node"}:
                            save(device / attr)
        memtotal = re.search(rb"^MemTotal:\s+(\d+)", selected["meminfo"] or b"", re.MULTILINE)
        self.manifest["memtotal_kib"] = int(memtotal[1]) if memtotal else None
        return selected

    def cgroups(self, stats):
        root = SYS / "fs/cgroup"
        pending = [root]
        stats["groups"] = 0
        with self.compressed("cgroups.jsonl") as stream:
            while pending:
                path = pending.pop()
                try:
                    directory = os.open(path, DIR_FLAGS)
                except OSError as exc:
                    self.error("open", path, exc)
                    continue
                try:
                    row = {"path": "/" + "/".join(path.relative_to(root).parts),
                           "inode": os.fstat(directory).st_ino, "files": {}}
                    try:
                        with os.scandir(directory) as entries:
                            for item in entries:
                                if item.is_dir(follow_symlinks=False):
                                    pending.append(path / item.name)
                    except OSError as exc:
                        self.error("scandir", path, exc)
                    for name in CGROUP_FILES:
                        data = self.read(name, dir_fd=directory, label=path / name)
                        if data is not None:
                            row["files"][name] = decode(data)
                    dump(stream, row)
                    stats["groups"] += 1
                finally:
                    os.close(directory)

    def pagemap(self, directory, label, smaps, index, pages, stats):
        mappings = list(VMA.finditer(smaps))
        if not mappings:
            return
        try:
            fd = os.open("pagemap", os.O_RDONLY, dir_fd=directory)
        except OSError as exc:
            self.error("open", label / "pagemap", exc)
            return
        try:
            for mapping in mappings:
                start, end = (int(value, 16) for value in mapping.groups())
                count = (end - start) // PAGE_SIZE
                index_offset = stats["bytes_read"]
                offset = start // PAGE_SIZE * 8
                left = count * 8
                while left:
                    try:
                        data = os.pread(fd, min(CHUNK, left), offset)
                        if not data:
                            raise OSError(errno.ENODATA, f"short pagemap at virtual page {offset // 8:#x}")
                    except OSError as exc:
                        self.error("pread", label / "pagemap", exc)
                        break
                    pages.write(data)
                    offset += len(data)
                    left -= len(data)
                    stats["bytes_read"] += len(data)
                    if time.monotonic() >= stats["next_progress"]:
                        progress(f"Pagemap: {stats['bytes_read']:,} bytes, reading PID {label.name}")
                        stats["next_progress"] = time.monotonic() + 10
                dump(index, {"pid": int(label.name), "start": start, "end": end,
                             "offset": index_offset, "entries": count - left // 8})
        finally:
            os.close(fd)

    def processes(self, stats):
        # A known resident word lets us detect PFN masking even inside a user namespace.
        word = ctypes.c_uint64(1)
        try:
            with (PROC / "self/pagemap").open("rb", buffering=0) as source:
                entry = os.pread(source.fileno(), 8, ctypes.addressof(word) // PAGE_SIZE * 8)
            stats["pfn_visible"] = bool(struct.unpack("=Q", entry)[0] & ((1 << 55) - 1))
            if not stats["pfn_visible"]:
                self.error("probe_pfn", PROC / "self/pagemap",
                           OSError(errno.EACCES, "kernel masked the PFN of a resident page"))
        except (OSError, struct.error) as exc:
            self.error("probe_pfn", PROC / "self/pagemap", exc)
            stats["pfn_visible"] = None
        pids = sorted(int(pid) for pid in self.entries(PROC) if pid.isdecimal())
        stats.update(processes=0, pids_listed=len(pids), bytes_read=0,
                     next_progress=time.monotonic() + 10)
        with ExitStack() as stack:
            records = stack.enter_context(self.compressed("processes.jsonl"))
            descriptors = stack.enter_context(self.compressed("fds.jsonl"))
            mappings = stack.enter_context(self.compressed("smaps.jsonl"))
            index = stack.enter_context(self.compressed("pagemap.jsonl"))
            pages = stack.enter_context(self.compressed("pagemap.bin", binary=True))
            for pid in pids:
                path = PROC / str(pid)
                try:
                    directory = os.open(path, DIR_FLAGS)
                except OSError as exc:
                    self.error("open", path, exc)
                    continue
                try:
                    self.process(pid, path, directory, records, descriptors, mappings, index, pages, stats)
                finally:
                    os.close(directory)
        del stats["next_progress"]

    def process(self, pid, path, directory, records, descriptors, mappings, index, pages, stats):
        row = {"pid": pid}
        for name in ("stat", "status", "comm", "cmdline", "cgroup", "smaps_rollup"):
            data = self.read(name, dir_fd=directory, label=path / name)
            if data is not None:
                row[name] = decode(data)
        if "stat" in row:
            fields = row["stat"].rsplit(")", 1)[1].split()
            row["ppid"] = int(fields[1])
            row["start_ticks"] = int(fields[19])
        if "status" in row:
            uid = re.search(r"^Uid:\s+(\d+)", row["status"], re.MULTILINE)
            if uid:
                row["uid"] = int(uid[1])
        try:
            row["exe"] = os.readlink("exe", dir_fd=directory)
        except OSError as exc:
            self.error("readlink", path / "exe", exc)
        smaps = self.read("smaps", dir_fd=directory, label=path / "smaps")
        if smaps is not None:
            row["vmas"] = sum(1 for _ in VMA.finditer(smaps))
            dump(mappings, {"pid": pid, "text": decode(smaps)})
        dump(records, row)
        stats["processes"] += 1
        for num in self.entries(fd_path(directory) / "fd", path / "fd"):
            entry = {"pid": pid, "fd": int(num)}
            try:
                entry["target"] = os.readlink("fd/" + num, dir_fd=directory)
            except OSError as exc:
                self.error("readlink", path / "fd" / num, exc)
            data = self.read("fdinfo/" + num, dir_fd=directory, label=path / "fdinfo" / num)
            if data is not None:
                entry["info"] = decode(data)
            dump(descriptors, entry)
        if smaps:
            self.pagemap(directory, path, smaps, index, pages, stats)

    def physical(self, selected, stats):
        spans = []
        try:
            spans = zone_ranges(selected["zoneinfo"] or b"")
        except ValueError as exc:
            self.error("parse", PROC / "zoneinfo", exc)
        if not spans:
            # iomem may be redacted. A zero-zero entry cannot bound RAM.
            for lo, hi in re.findall(rb"^\s*([0-9a-f]+)-([0-9a-f]+) : System RAM$",
                                     selected["iomem"] or b"", re.MULTILINE):
                start, end = int(lo, 16), int(hi, 16)
                if end:
                    spans.append((start // PAGE_SIZE, end // PAGE_SIZE + 1))
            spans = merged_ranges(spans)
        stats["requested_pfn_ranges"] = spans
        if not spans:
            self.error("bound_pfns", PROC, OSError(errno.ENODATA, "no visible RAM ranges"))
            return
        for name in ("kpageflags", "kpagecount", "kpagecgroup"):
            total = sum(end - start for start, end in spans)
            progress(f"Reading /proc/{name} across {total:,} PFNs")
            next_progress = time.monotonic() + 10
            pages_read = 0
            try:
                fd = os.open(PROC / name, os.O_RDONLY)
            except OSError as exc:
                self.error("open", PROC / name, exc)
                continue
            copied = stats[name] = []
            try:
                with self.compressed(name + ".bin", binary=True) as stream:
                    for start, end in spans:
                        current = start
                        while current < end:
                            try:
                                data = os.pread(fd, min(CHUNK, (end - current) * 8), current * 8)
                                if not data:
                                    raise OSError(errno.ENODATA, f"short {name} at PFN {current:#x}")
                            except OSError as exc:
                                self.error("pread", PROC / name, exc)
                                break
                            stream.write(data)
                            current += len(data) // 8
                            pages_read += len(data) // 8
                            if time.monotonic() >= next_progress:
                                progress(f"{name}: {pages_read:,}/{total:,} PFNs read")
                                next_progress = time.monotonic() + 10
                        if current > start:
                            copied.append([start, current])
            finally:
                os.close(fd)

    def impact(self, name):
        with self.compressed(name + ".jsonl") as stream:
            for name in ("meminfo", "slabinfo", "sys/fs/dentry-state",
                         "sys/fs/inode-state", "self/status", "self/io"):
                path = PROC / name
                data = self.read(path)
                if data is not None:
                    dump(stream, {"path": str(path), "text": decode(data)})

    def file_cache(self, mountinfo, limit, stats):
        syscall = SYSCALLS.get(os.uname().machine)
        if syscall is None or not mountinfo:
            self.error("cachestat", limit or "/", OSError(errno.ENOSYS, "unknown syscall or mount table unavailable"))
            return
        mounts = list(parse_mounts(mountinfo))
        by_id = {mount["id"]: mount for mount in mounts}
        mount_paths = {mount["path"] for mount in mounts}
        mount_ancestors = {str(parent) for path in mount_paths for parent in Path(path).parents}
        # Test syscall availability on a file we own. Successful queries on this
        # empty file do not warm any data pages.
        try:
            fd = os.open(self.out / "README", os.O_RDONLY | os.O_NOATIME)
            try:
                cachestat(syscall[0], fd)
            finally:
                os.close(fd)
        except OSError as exc:
            self.error("probe_cachestat", "capture README", exc)
            if exc.errno == errno.ENOSYS:
                return

        counters = Counter()
        cache_totals = Counter(dict.fromkeys(CACHE_FIELDS, 0))
        seen_dirs = set()
        seen_mounts = set()
        next_progress = time.monotonic() + 10

        def query(pin, path, info, stream):
            counters["regular_files"] += 1
            try:
                fd = os.open(fd_path(pin), os.O_RDONLY | os.O_NOATIME | os.O_NONBLOCK)
                try:
                    values = cachestat(syscall[0], fd)
                finally:
                    os.close(fd)
            except OSError as exc:
                self.error("cachestat", path, exc)
                counters["failed_files"] += 1
                return
            counters["queried_files"] += 1
            cache_totals.update(values)
            if any(values.values()):
                dump(stream, {"path": path, "dev": info.st_dev, "inode": info.st_ino,
                              "size": info.st_size, **values})
                counters["retained_files"] += 1

        def walk(pin, path, info, mount, stream):
            nonlocal next_progress
            if time.monotonic() >= next_progress:
                progress(f"File cache: {counters['regular_files']:,} files seen, "
                         f"{counters['queried_files']:,} queried; {path!r}")
                next_progress = time.monotonic() + 10
            identity = (info.st_dev, info.st_ino)
            if identity == self.out_identity:
                return
            if stat.S_ISREG(info.st_mode):
                query(pin, path, info, stream)
            elif stat.S_ISDIR(info.st_mode):
                # A second bind view can expose entries hidden by child
                # mounts in the first view. Remember only unobscured directories.
                if path not in mount_ancestors and identity in seen_dirs:
                    counters["duplicate_dirs"] += 1
                    return
                try:
                    directory = os.open(fd_path(pin), os.O_RDONLY | os.O_DIRECTORY | os.O_NOATIME)
                    try:
                        with os.scandir(directory) as entries:
                            for entry in entries:
                                child = os.path.join(path, entry.name)
                                if child in mount_paths:
                                    continue
                                try:
                                    child_fd = os.open(entry.name, PIN_FLAGS, dir_fd=directory)
                                    try:
                                        child_info = os.fstat(child_fd)
                                        # A Btrfs subvolume may report a different
                                        # st_dev without having a separate mount.
                                        if (child_info.st_dev != info.st_dev
                                                and mount_id(child_fd) != mount["id"]):
                                            raise OSError(errno.EXDEV, "mount changed during crawl")
                                        walk(child_fd, child, child_info, mount, stream)
                                    finally:
                                        os.close(child_fd)
                                except OSError as exc:
                                    self.error("visit", child, exc)
                    finally:
                        os.close(directory)
                except OSError as exc:
                    self.error("scandir_noatime", path, exc)
                    return
                counters["directories"] += 1
                if path not in mount_ancestors:
                    seen_dirs.add(identity)

        # Prefer broad filesystem views so aliases usually have no work left.
        if limit is None:
            ordered = sorted(mounts, key=lambda mount: (len(Path(mount["root"]).parts), mount["id"]))
            roots = [(mount["path"], mount) for mount in ordered if mount["type"] not in PSEUDO]
        else:
            roots = [(limit, None)]
        stats["mounts"] = []
        with self.compressed("files.jsonl") as stream:
            for path, expected in roots:
                try:
                    pin = os.open(path, PIN_FLAGS)
                    try:
                        mount = by_id.get(mount_id(pin))
                        if mount is None or (expected is not None and mount != expected):
                            raise OSError(errno.EXDEV, "mount hidden or changed since mountinfo")
                        if mount["type"] in PSEUDO:
                            raise OSError(errno.EINVAL, "crawl root is on an excluded filesystem")
                        fs_type = mount["type"]
                        if fs_type in UNVERIFIED_NOATIME or fs_type.startswith("fuse."):
                            raise OSError(errno.EOPNOTSUPP, "filesystem has no verified no-atime crawl")
                        info = os.fstat(pin)
                        if limit is not None and not stat.S_ISDIR(info.st_mode):
                            raise OSError(errno.ENOTDIR, "crawl root must be a directory")
                        key = (info.st_dev, mount["root"])
                        if limit is None and path not in mount_ancestors and key in seen_mounts:
                            counters["duplicate_mounts"] += 1
                            continue
                        before = counters.copy()
                        progress(f"Crawling {path!r} ({mount['type']})")
                        walk(pin, path, info, mount, stream)
                        if path not in mount_ancestors and counters["directories"] > before["directories"]:
                            seen_mounts.add(key)
                        stats["mounts"].append({**mount, "crawl_path": path,
                                                "counts": dict(counters - before)})
                    finally:
                        os.close(pin)
                except OSError as exc:
                    self.error("crawl_root", path, exc)
        stats["counts"] = dict(counters)
        stats["page_totals_including_hardlink_aliases"] = dict(cache_totals)


README = """Linux memory capture, format 1
================================

manifest.json records host details, coverage, timings, error counts and peak RSS
(in KiB). Each of its sections has before and after readings of /proc/meminfo
and /proc/vmstat with their times. This is a sequence of live observations and may contain races across
sources. Source bytes in JSON strings use UTF-8 with surrogateescape on decode
(and can be recovered with the same error handler on encode).

*.jsonl.gz are gzip-compressed JSON Lines. global and crawl-{before,after} are
path/text records, with statvfs records for tmpfs in global. cgroups holds path, directory inode and raw controller files.
processes has one record per captured PID, including stat (start_ticks in units
of clock_ticks_per_second since boot), status, cmdline with NUL separators and
smaps_rollup. fds holds proc fd links and raw fdinfo. smaps holds full text by PID.
Missing fields are logged in errors.jsonl.gz. An empty smaps is a zero-VMA record.
Environment is never collected. Paths, command lines and mount options may
contain sensitive information.

pagemap.bin.gz concatenates raw u64 pagemap entries in host byte order.
Each pagemap.jsonl.gz row identifies a PID and VMA [start,end), uncompressed byte
offset and the actual number of entries read. Present PFN or swap payload is in
bits 0-54 (swap type bits 0-4 and swap offset 5-54). Flags are soft-dirty 55,
exclusive 56, uffd-wp 57, guard 58, file/shared-anonymous 61, swapped 62 and
present 63. Keep masked PFNs distinct from real PFN 0 using the manifest probe.

kpage{flags,count,cgroup}.bin.gz concatenate raw host-order u64 entries.
Each array's actual [start,end) PFN ranges are in manifest sections.physical.
PFN gaps between ranges are omitted. Holes inside zone spans remain observable.
Join kpagecgroup IDs against cgroup directory inodes in the same capture.

files.jsonl.gz contains nonzero cachestat rows. Counters are in base pages.
Join by (dev,inode) within this snapshot. Several paths may name a hardlinked
file. The crawl observes mounts visible to the caller. It can warm metadata
and change memory accounting. See the before/after records for its footprint.
"""


def open_output(path):
    # Check the containing mount before creating anything. Pin the directory
    # so the output cannot be redirected by a later rename.
    path = path.resolve()
    mounts = {m["id"]: m for m in parse_mounts((PROC / "self/mountinfo").read_bytes())}
    try:
        fd = os.open(path, DIR_FLAGS | os.O_NOATIME)
    except FileNotFoundError:
        parent = os.open(path.parent, os.O_PATH | os.O_DIRECTORY)
        try:
            if mounts[mount_id(parent)]["type"] in PSEUDO:
                raise ValueError("OUTDIR must be on a data filesystem")
            os.mkdir(path.name, mode=0o700, dir_fd=parent)
            fd = os.open(path.name, DIR_FLAGS | os.O_NOATIME, dir_fd=parent)
        finally:
            os.close(parent)
    try:
        mount = mounts.get(mount_id(fd))
        if mount is None or mount["type"] in PSEUDO:
            raise ValueError("OUTDIR must be on a data filesystem")
        if os.listdir(fd):
            raise ValueError("OUTDIR exists and is non-empty")
    except BaseException:
        os.close(fd)
        raise
    return fd


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("outdir", type=Path)
    crawl = parser.add_mutually_exclusive_group()
    crawl.add_argument("--skip-crawl", action="store_true")
    crawl.add_argument("--crawl-root", type=Path, help="limit the crawl to one directory")
    args = parser.parse_args()
    os.umask(0o077)
    limit = str(args.crawl_root.resolve()) if args.crawl_root else None
    try:
        output = open_output(args.outdir)
    except (OSError, ValueError) as exc:
        parser.exit(2, f"{args.outdir}: {exc}\n")
    try:
        out = fd_path(output)
        with (out / "README").open("x") as stream:
            stream.write(README)
        with (out / "errors.jsonl.gz").open("xb") as target, gzip.open(
                target, "wt", compresslevel=1) as errors:
            capture = Capture(out, os.fstat(output), errors)
            capture.manifest["clock_ticks_per_second"] = os.sysconf("SC_CLK_TCK")
            capture.priority()
            with capture.part("global"):
                selected = capture.global_data()
            with capture.part("cgroups") as stats:
                capture.cgroups(stats)
            with capture.part("processes") as stats:
                capture.processes(stats)
            with capture.part("physical") as stats:
                capture.physical(selected, stats)
            with capture.part("file_cache") as stats:
                stats.update(skipped=args.skip_crawl, crawl_root=limit)
                if not args.skip_crawl:
                    with capture.part("crawl_before"):
                        capture.impact("crawl-before")
                    capture.file_cache(selected["self/mountinfo"], limit, stats)
                    with capture.part("crawl_after"):
                        capture.impact("crawl-after")
            capture.manifest.update(end=timestamp(), peak_rss_kib=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
                                    error_count=sum(capture.counts.values()),
                                    errors=[{"section": section, "operation": op, "errno": code, "count": n}
                                            for (section, op, code), n in sorted(capture.counts.items())])
        with (out / "manifest.json").open("x") as stream:
            json.dump(capture.manifest, stream, indent=2)
            stream.write("\n")
        progress(f"Capture written to {args.outdir} with {capture.manifest['error_count']:,} logged errors")
    finally:
        os.close(output)


if __name__ == "__main__":
    main()
