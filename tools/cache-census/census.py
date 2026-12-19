"""Best-effort live page-cache census. Run with the pinned drgn Python."""
import argparse
from collections import Counter
from datetime import datetime, timezone
import heapq
import json
import os
import re
import sys
import time

from drgn import FaultError, Object, Program, container_of
from drgn.helpers.linux.kallsyms import load_vmlinux_kallsyms


class Changed(Exception):
    pass


def require(condition):
    if not condition:
        raise Changed


def value(obj):
    return obj.value_()


def address(obj):
    return obj.address_


def read_proc(name):
    with open("/proc/" + name, encoding="utf-8", errors="surrogateescape") as stream:
        return stream.read()


def meminfo():
    info = dict(re.findall(r"^(\w+):\s+(\d+) kB$", read_proc("meminfo"), re.M))
    return {key: int(info[key]) * 1024 for key in ("MemTotal", "Cached", "Shmem", "Buffers")}


def unescape(field):
    return re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), field)


def mountinfo():
    mounts = {}
    for line in read_proc("self/mountinfo").splitlines():
        left, right = line.split(" - ", 1)
        ident, _, dev, root, point, *_ = left.split()
        fs, source, *_ = right.split()
        mounts[int(ident)] = (dev, unescape(root), unescape(point), fs, unescape(source))
    return mounts


class Census:
    def __init__(self):
        self.gaps = Counter()
        self.visited = 0
        self.skipped = 0
        self.started = self.progress = time.monotonic()
        self.page_size = os.sysconf("SC_PAGE_SIZE")
        self.before = meminfo()
        self.max_pages = self.before["MemTotal"] // self.page_size
        self.mountinfo = mountinfo()
        inode_count = int(read_proc("sys/fs/inode-nr").split()[0])
        self.inode_limit = 2 * inode_count + 4096
        self.mount_limit = 2 * int(read_proc("sys/fs/mount-max")) + 4096
        self.super_limit = self.mount_limit
        self.prog = Program()
        self.prog.set_kernel()
        self.prog.register_symbol_finder("kallsyms", load_vmlinux_kallsyms(self.prog),
                                         enable_index=0)
        start = self.symbol("__start_BTF")
        size = self.symbol("__stop_BTF") - start
        require(0 < size <= 128 * 1024**2)
        self.prog.main_module("kernel", create=True).add_btf("main", self.prog.read(start, size))
        self.intrusive_mounts = self.prog.type("struct mount").has_member("mnt_instance")
        dentry = self.prog.type("struct dentry")
        self.d_alias_member = "d_alias" if dentry.has_member("d_alias") else "d_u.d_alias"
        self.btrfs_loaded = False
        self.shm = value(self.global_("shm_mnt", "struct vfsmount *").mnt_sb)
        self.bdev = value(self.global_("blockdev_superblock", "struct super_block *"))

    def symbol(self, name):
        return self.prog.symbol(name).address

    def global_(self, name, type_name):
        return Object(self.prog, type_name, address=self.symbol(name))

    def gap(self, where, reason):
        self.gaps[f"{where}.{reason}"] += 1

    def list(self, head, limit, where):
        """Check each backward link before following the associated forward link."""
        try:
            previous = address(head)
            node = head.next.read_()
            for _ in range(limit):
                require(value(node) and value(node.prev) == previous)
                if value(node) == address(head):
                    return
                following = node.next.read_()
                yield node
                previous, node = value(node), following
            self.gap(where, "limit_or_cycle")
        except FaultError:
            self.gap(where, "fault")
        except Changed:
            self.gap(where, "changed_or_cycle")

    def load_btrfs(self):
        if self.btrfs_loaded:
            return
        try:
            self.prog.type("struct btrfs_fs_info")
        except LookupError:
            count = len(read_proc("modules").splitlines())
            for node in self.list(self.global_("btf_modules", "struct list_head"),
                                  2 * count + 32, "btf_modules"):
                entry = container_of(node, "struct btf_module", "list")
                module = entry.module.read_()
                if module.name.string_() == b"btrfs":
                    btf = entry.btf.read_()
                    size = value(btf.data_size)
                    require(0 < size <= 128 * 1024**2)
                    data = self.prog.read(value(btf.data), size)
                    self.prog.relocatable_module("btrfs", value(module), create=True).add_btf("main", data)
                    break
        for name in ("btrfs_fs_info", "btrfs_inode", "btrfs_root"):
            self.prog.type("struct " + name)
        self.btrfs_loaded = True

    def super_mounts(self, sb):
        if self.intrusive_mounts:
            for node in self.list(sb.s_mounts, self.mount_limit, "mounts"):
                yield container_of(node, "struct mount", "mnt_instance")
            return
        previous = address(sb.s_mounts)
        mnt = sb.s_mounts.read_()
        for _ in range(self.mount_limit):
            if not value(mnt):
                return
            require(value(mnt.mnt_pprev_for_sb) == previous)
            following = mnt.mnt_next_for_sb.read_()
            yield mnt
            previous, mnt = address(mnt.mnt_next_for_sb), following
        self.gap("mounts", "limit_or_cycle")

    def mounts(self, sb, fs):
        roots = {}
        rows = []
        try:
            for mnt in self.super_mounts(sb):
                require(value(mnt.mnt.mnt_sb) == value(sb))
                ident = value(mnt.mnt_id)
                record = self.mountinfo.get(ident)
                if record is None:
                    continue
                dev, root, point, mount_fs, source = record
                require(fs == mount_fs.split(".", 1)[0])
                root_address = value(mnt.mnt.mnt_root)
                require(root_address != 0 and value(mnt.mnt_id) == ident)
                rows.append(dict(id=ident, point=point, root=root, device=dev, source=source))
                roots.setdefault(root_address, point)
        except FaultError:
            self.gap("mounts", "fault")
        except Changed:
            self.gap("mounts", "changed_or_cycle")
        return rows, roots

    def path(self, inode, sb, roots, row):
        if row["kind"] == "btrfs_metadata":
            return "metadata", None
        if row["kind"] == "internal_shmem":
            return "internal_shmem", None
        if not value(inode.i_nlink):
            return "deleted_or_unlinked", None
        head = inode.i_dentry
        node = head.first.read_()
        if not value(node):
            return "no_alias", None
        if not roots:
            return "no_mount_in_namespace", None
        previous = address(head.first)
        aliases = min(65536, 2 * value(inode.i_nlink) + 32)
        for _ in range(aliases):
            if not value(node):
                return "no_connected_alias", None
            require(value(node.pprev) == previous)
            alias = container_of(node, "struct dentry", self.d_alias_member)
            require(value(alias.d_inode) == value(inode))
            dentry = alias
            parts = []
            seen = set()
            for _ in range(4096):
                key = value(dentry)
                require(key not in seen and value(dentry.d_sb) == sb)
                seen.add(key)
                if key in roots:
                    require(value(alias.d_inode) == value(inode))
                    path = "/".join([roots[key].rstrip("/"), *reversed(parts)])
                    return "resolved", path or "/"
                parent = dentry.d_parent.read_()
                if value(parent) == key or not value(dentry.d_hash.pprev):
                    break
                name = dentry.d_name.read_()
                length = value(name.len)
                require(0 < length <= 4096)
                raw = self.prog.read(value(name.name), length)
                require(b"/" not in raw and b"\0" not in raw)
                require(value(dentry.d_parent) == value(parent)
                        and value(dentry.d_name.name) == value(name.name))
                parts.append(os.fsdecode(raw))
                dentry = parent
            else:
                self.gap("path_depth", "limit")
            previous, node = address(node.next), node.next.read_()
        self.gap("aliases", "limit")
        return "alias_limit", None

    def shmem_origin(self, inode):
        """Classify by the kernel's pseudo-dentry label, when present."""
        try:
            alias = inode.i_dentry.first.read_()
            if not value(alias):
                return "other_or_unknown"
            dentry = container_of(alias, "struct dentry", self.d_alias_member)
            require(value(dentry.d_inode) == value(inode))
            name = dentry.d_name.read_()
            prefix = self.prog.read(value(name.name), min(12, value(name.len)))
            require(value(dentry.d_inode) == value(inode))
        except (FaultError, Changed) as exc:
            self.gap("shmem_origin", "fault" if isinstance(exc, FaultError) else "changed")
            return "other_or_unknown"
        if prefix.startswith(b"memfd:"):
            return "memfd"
        if re.fullmatch(rb"SYSV[0-9a-f]{8}", prefix):
            return "sysv"
        return "other_or_unknown"

    def read_inode(self, inode, sb, tree, kind):
        require(value(inode.i_sb) == sb)
        mapping = inode.i_data
        pages = value(mapping.nrpages)
        require(pages <= self.max_pages)
        if not pages:
            return None
        ino, generation = value(inode.i_ino), value(inode.i_generation)
        require(value(mapping.host) == value(inode))
        root = None
        if tree and value(inode) == tree:
            kind = "btrfs_metadata"
        elif tree is not None:
            btrfs = container_of(inode, "struct btrfs_inode", "vfs_inode")
            root = value(btrfs.root.root_key.objectid)
        require(value(inode.i_ino) == ino and value(inode.i_generation) == generation
                and value(inode.i_sb) == sb)
        return dict(inode=ino, generation=generation, btrfs_root=root, pages=pages, kind=kind)

    def visit_super(self, sb, best, top):
        key = value(sb)
        name = self.prog.read_c_string(value(sb.s_type.name), max_size=64)
        require(0 < len(name) < 64)
        fs = os.fsdecode(name)
        device = value(sb.s_dev)
        kind = ("buffers" if key == self.bdev else "internal_shmem" if key == self.shm
                else "shmem" if fs == "tmpfs" else "disk")
        tree = None
        tree_pages = None
        if fs == "btrfs":
            self.load_btrfs()
            try:
                info = Object(self.prog, "struct btrfs_fs_info *", value=value(sb.s_fs_info))
                tree_inode = info.btree_inode.read_()
                tree = value(tree_inode)
                require(tree and value(tree_inode.i_sb) == key)
                tree_pages = value(tree_inode.i_mapping.nrpages)
                require(tree_pages <= self.max_pages)
            except FaultError:
                self.gap("btrfs_tree", "fault")
                tree = 0
            except Changed:
                self.gap("btrfs_tree", "changed")
                tree = 0
        mounts, roots = self.mounts(sb, fs)
        report = dict(superblock=len(self.supers), fs=fs, id=os.fsdecode(sb.s_id.string_()),
                      device=f"{device >> 20}:{device & ((1 << 20) - 1)}", mounts=mounts,
                      kind=kind, inodes_visited=0, inodes_skipped=0, pages=0,
                      btrfs_tree_pages=tree_pages, btrfs_tree_pages_in_list=0,
                      btrfs_roots=Counter(), internal_shmem_pages=Counter())
        limit = max(0, self.inode_limit - self.visited)
        for node in self.list(sb.s_inodes, limit, "inodes"):
            inode = container_of(node, "struct inode", "i_sb_list")
            self.visited += 1
            report["inodes_visited"] += 1
            try:
                row = self.read_inode(inode, key, tree, kind)
            except (FaultError, Changed) as exc:
                self.gap("inode", "fault" if isinstance(exc, FaultError) else "changed")
                self.skipped += 1
                report["inodes_skipped"] += 1
                continue
            if row:
                report["pages"] += row["pages"]
                if row["kind"] == "btrfs_metadata":
                    report["btrfs_tree_pages_in_list"] += row["pages"]
                if row["btrfs_root"] is not None:
                    report["btrfs_roots"][row["btrfs_root"]] += row["pages"]
                if kind == "internal_shmem":
                    row["shmem_origin"] = self.shmem_origin(inode)
                    report["internal_shmem_pages"][row["shmem_origin"]] += row["pages"]
                row["superblock"] = report["superblock"]
                item = (row["pages"], self.visited, inode, key, roots, row)
                if len(best) < top:
                    heapq.heappush(best, item)
                elif item[:2] > best[0][:2]:
                    heapq.heapreplace(best, item)
            now = time.monotonic()
            if now - self.progress >= 5:
                print(f"{self.visited:,} inodes visited in {now - self.started:.1f}s",
                      file=sys.stderr, flush=True)
                self.progress = now
        return report

    def run(self, top):
        self.supers = []
        best = []
        print("Walking superblocks and inode lists", file=sys.stderr, flush=True)
        for node in self.list(self.global_("super_blocks", "struct list_head"),
                              self.super_limit, "superblocks"):
            sb = container_of(node, "struct super_block", "s_list")
            try:
                self.supers.append(self.visit_super(sb, best, top))
            except (FaultError, Changed) as exc:
                self.gap("superblock", "fault" if isinstance(exc, FaultError) else "changed")
        top_rows = []
        for _, _, inode, sb, roots, row in sorted(best, reverse=True):
            try:
                require(value(inode.i_sb) == sb and value(inode.i_ino) == row["inode"]
                        and value(inode.i_generation) == row["generation"])
                status, path = self.path(inode, sb, roots, row)
                require(value(inode.i_sb) == sb and value(inode.i_ino) == row["inode"]
                        and value(inode.i_generation) == row["generation"])
            except (FaultError, Changed) as exc:
                status, path = ("fault" if isinstance(exc, FaultError) else "changed"), None
                self.gap("path", status)
            row.update(path_status=status, path=path)
            top_rows.append(row)

        after = meminfo()
        elapsed = time.monotonic() - self.started
        census = Counter()
        named = Counter()
        for sb in self.supers:
            census[sb["kind"]] += sb["pages"] * self.page_size
        for row in top_rows:
            if row["path"] is not None:
                named[self.supers[row["superblock"]]["kind"]] += row["pages"] * self.page_size
        coverage = {}
        for label, amount, named_bytes, denoms in (
            ("disk", census["disk"], named["disk"],
             [snap["Cached"] - snap["Shmem"] for snap in (self.before, after)]),
            ("shmem", census["shmem"] + census["internal_shmem"], named["shmem"],
             [snap["Shmem"] for snap in (self.before, after)]),
            ("buffers", census["buffers"], named["buffers"],
             [snap["Buffers"] for snap in (self.before, after)]),
        ):
            coverage[label] = dict(inode_bytes=amount, top_path_bytes=named_bytes,
                                   denominator_bytes=denoms,
                                   inode_percent=[100 * amount / d if d > 0 else None for d in denoms],
                                   top_path_percent=[100 * named_bytes / d if d > 0 else None for d in denoms])
        return dict(kernel=os.uname().release, page_size=self.page_size,
                    meminfo_bytes=[self.before, after], coverage=coverage,
                    superblocks=self.supers, top_inodes=top_rows, top_requested=top,
                    class_bytes=census, inode_bytes=sum(census.values()),
                    top_path_bytes=sum(named.values()), scan_seconds=elapsed,
                    inodes_visited=self.visited, inode_rows_skipped=self.skipped,
                    inodes_per_second=self.visited / elapsed, gaps=self.gaps)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output")
    parser.add_argument("--top", type=int, default=2000)
    args = parser.parse_args()
    if not 1 <= args.top <= 100_000:
        parser.error("--top must be in [1, 100000]")
    if os.path.lexists(args.output):
        parser.error(f"output already exists: {args.output}")
    os.environ.pop("DRGN_PLUGINS", None)
    os.environ["DRGN_DISABLE_PLUGINS"] = "*"
    os.setpriority(os.PRIO_PROCESS, 0, 19)
    started = time.monotonic()
    captured_at = datetime.now(timezone.utc).isoformat()
    report = Census().run(args.top)
    report["captured_at"] = captured_at
    with os.fdopen(os.open(args.output, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600),
                   "w", encoding="utf-8") as stream:
        json.dump(report, stream, indent=2)
        stream.write("\n")
    for key, row in report["coverage"].items():
        print(f"{key:7} {row['inode_bytes'] / 2**30:9.3f} GiB inode-backed, "
              f"{row['top_path_bytes'] / 2**30:9.3f} GiB with a top-inode path; "
              f"inode coverage start/end {row['inode_percent']}")
    for sb in report["superblocks"]:
        if sb["fs"] == "btrfs":
            pages = sb["btrfs_tree_pages"]
            size = f"{pages * report['page_size'] / 2**20:.1f} MiB" if pages is not None else "unknown"
            print(f"Btrfs {sb['id']!r} ({sb['device']}) tree cache {size}")
        if sb["kind"] == "internal_shmem":
            for origin, pages in sb["internal_shmem_pages"].items():
                print(f"Internal shmem {origin}: {pages * report['page_size'] / 2**20:.1f} MiB")
    print(f"{report['inodes_visited']:,} inodes, {report['inodes_per_second']:,.0f}/s, "
          f"{time.monotonic() - started:.2f}s wall, gaps {dict(report['gaps'])}")


if __name__ == "__main__":
    main()
