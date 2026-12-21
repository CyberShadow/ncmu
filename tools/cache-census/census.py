"""Best-effort live page-cache census. Run with the pinned drgn Python."""
import argparse
from collections import Counter, namedtuple
from datetime import datetime, timezone
import heapq
import json
import os
import re
import resource
import runpy
import stat
import sys
import time

from drgn import FaultError, Object, Program, TypeKind, container_of
from drgn.helpers.linux.kallsyms import load_vmlinux_kallsyms


# The capture runs with Python -I, so its script directory is not on sys.path.
_summary = runpy.run_path(os.path.join(os.path.dirname(__file__), "summarize.py"))
dentry_objects = _summary["dentry_objects"]
print_summary = _summary["print_summary"]


INODE_CACHES = {
    "9p": "v9fs_inode_cache",
    "aio": "aio_inode_cache",
    "bdev": "bdev_cache",
    "bpf": "bpf_fs_inode_cache",
    "btrfs": "btrfs_inode",
    "cifs": "cifs_inode_cache",
    "dax": "dax_cache",
    "debugfs": "debugfs_inode_cache",
    "erofs": "erofs_inode",
    "exfat": "exfat_inode_cache",
    "ext2": "ext2_inode_cache",
    "ext4": "ext4_inode_cache",
    "f2fs": "f2fs_inode_cache",
    "fuse": "fuse_inode",
    "fuseblk": "fuse_inode",
    "guest_memfd": "kvm_gmem_inode_cache",
    "hugetlbfs": "hugetlbfs_inode_cache",
    "iso9660": "isofs_inode_cache",
    "mqueue": "mqueue_inode_cache",
    "msdos": "fat_inode_cache",
    "nfs": "nfs_inode_cache",
    "nfs4": "nfs_inode_cache",
    "overlay": "ovl_inode",
    "proc": "proc_inode_cache",
    "shmem": "shmem_inode_cache",
    "smb3": "cifs_inode_cache",
    "sockfs": "sock_inode_cache",
    "squashfs": "squashfs_inode_cache",
    "tmpfs": "shmem_inode_cache",
    "tracefs": "tracefs_inode_cache",
    "vfat": "fat_inode_cache",
    "virtiofs": "fuse_inode",
    "xfs": "xfs_inode",
}
SLAB_CACHES = set(INODE_CACHES.values()) | {
    "inode_cache", "dentry", "radix_tree_node", "btrfs_extent_buffer",
}
DCACHE_DISCONNECTED = 1 << 5
LOCKREF_DEAD = -128
DENTRY_COUNTS = ("positive", "negative", "inodes", "cursors")
DentryState = namedtuple("DentryState", "dentry sb parent anchor seq inode")
PATH_DEPTH = 4096
XA_ZERO_ENTRY = (257 << 2) | 2
MEMCG_DATA_OBJEXTS = 1 << 0
MEMCG_DATA_KMEM = 1 << 1
# Slab-only flags extend above these two bits on some kernels. Every charge
# target is at least 8-byte aligned.
MEMCG_DATA_FLAGS = 7
CSS_ONLINE = 1 << 1
CGROUP_DEPTH = 256


class Changed(Exception):
    def __init__(self, reason="changed"):
        super().__init__(reason)
        self.reason = reason


def require(condition, reason="changed"):
    if not condition:
        raise Changed(reason)


def failure(exc):
    return "fault" if isinstance(exc, FaultError) else exc.reason


def value(obj):
    return obj.value_()


def address(obj):
    return obj.address_


def list_linked(node, key, expected=None):
    previous = node.prev.read_()
    backlink = value(previous)
    if expected is None:
        # A detached list node points to itself. An iterator's known head
        # may also point to itself when the list is empty.
        valid = backlink != key
    else:
        valid = backlink == expected
    return bool(backlink and valid and value(previous.next) == key)


def hlist_linked(node, key, expected=None, *, bitlock=False):
    previous = node.pprev.read_()
    backlink = value(previous)
    if not backlink or (expected is not None and backlink != expected):
        return False
    forward = value(previous[0])
    return (forward & ~1 if bitlock else forward) == key


def read_proc(name):
    with open("/proc/" + name, encoding="utf-8", errors="surrogateescape") as stream:
        return stream.read()


def meminfo():
    info = dict(re.findall(r"^(\w+):\s+(\d+) kB$", read_proc("meminfo"), re.M))
    return {key: int(info[key]) * 1024 for key in
            ("MemTotal", "Cached", "Shmem", "Buffers", "Dirty", "Writeback")}


def system_ram(page_size):
    """Return sorted, disjoint [start, end) PFN ranges of System RAM."""
    ranges = []
    for low, high in re.findall(r"^\s*([0-9a-f]+)-([0-9a-f]+) : System RAM$", read_proc("iomem"), re.M):
        start, end = -(-int(low, 16) // page_size), (int(high, 16) + 1) // page_size
        if start < end:
            require(not ranges or ranges[-1][1] <= start)
            ranges.append((start, end))
    require(ranges, "no_system_ram")
    return ranges


def slabinfo():
    caches = {name: dict(active_objs=None, objsize=None, status="missing_or_merged")
              for name in sorted(SLAB_CACHES)}
    for line in read_proc("slabinfo").splitlines()[2:]:
        name, active, _, size, *_ = line.split()
        if name in SLAB_CACHES:
            caches[name] = dict(active_objs=int(active), objsize=int(size))
    return caches


def slab_coverage(snapshots, attributed):
    coverage = {}
    for name, count in attributed.items():
        rows = []
        for snapshot in snapshots:
            cache = snapshot[name]
            if count is None or cache["active_objs"] is None:
                rows.append(None)
                continue
            active, size = cache["active_objs"], cache["objsize"]
            rows.append(dict(attributed_bytes=count * size, active_bytes=active * size,
                             unexplained_bytes=(active - count) * size,
                             fraction=count / active if active else None))
        coverage[name] = dict(attributed_objs=count, start=rows[0], end=rows[1])
    return coverage


def dentry_layout(prog, dentry):
    singly_linked = (dentry.has_member("d_children") and dentry.has_member("d_sib")
                     and not dentry.has_member("d_subdirs") and not dentry.has_member("d_child"))
    doubly_linked = (dentry.has_member("d_subdirs") and dentry.has_member("d_child")
                     and not dentry.has_member("d_children") and not dentry.has_member("d_sib"))
    if not (singly_linked or doubly_linked):
        raise RuntimeError("Unsupported dentry child-list layout in kernel BTF")
    try:
        flags = prog.type("enum dentry_flags")
    except LookupError:
        # Upstream used bit 29 through 6.14, including d_subdirs before 6.8.
        # In 6.15, 9748cb2dc393 repacked it to bit 25 and b2b4483b5d05
        # converted macros to an enum. BTF may omit that enum. The dentry
        # layout itself did not change at the repack, but 88d5baf69082
        # changed the mkdir return type at the same upstream release.
        result = prog.type("struct inode_operations").member("mkdir").type.type.type
        if result.kind == TypeKind.INT and result.name == "int" and not dentry.has_member("__d_name"):
            cursor = 1 << 29
        elif (singly_linked and result.kind == TypeKind.POINTER
              and result.type.kind == TypeKind.STRUCT and result.type.tag == "dentry"):
            cursor = 1 << 25
        else:
            raise RuntimeError("Cannot determine DCACHE_DENTRY_CURSOR from kernel BTF")
    else:
        cursor = next(entry.value for entry in flags.enumerators
                      if entry.name == "DCACHE_DENTRY_CURSOR")
    return ("d_children" if singly_linked else "d_subdirs"), cursor


def keep_ranked(heap, limit, item):
    if len(heap) < limit:
        heapq.heappush(heap, item)
    elif item[:2] > heap[0][:2]:
        heapq.heapreplace(heap, item)


class DentrySubtree:
    """Accumulate ancestry-dependent results until an entire edge validates."""

    def __init__(self):
        self.counts = Counter(dict.fromkeys(DENTRY_COUNTS, 0))
        self.btrfs_roots = {}
        self.best = []

    def add(self, root, own):
        root_counts = self.btrfs_roots.setdefault(root, Counter()) if root is not None else None
        for key, count in zip(DENTRY_COUNTS, own, strict=True):
            self.counts[key] += count
            if root_counts is not None:
                root_counts[key] += count

    def merge(self, child, top):
        self.counts.update(child.counts)
        if len(self.btrfs_roots) < len(child.btrfs_roots):
            self.btrfs_roots, child.btrfs_roots = child.btrfs_roots, self.btrfs_roots
        for root, counts in child.btrfs_roots.items():
            if root in self.btrfs_roots:
                self.btrfs_roots[root].update(counts)
            else:
                self.btrfs_roots[root] = counts
        if len(self.best) < len(child.best):
            self.best, child.best = child.best, self.best
        for item in child.best:
            keep_ranked(self.best, top, item)


def xa_is_node(entry):
    return entry > 4096 and entry & 3 == 2


def timestamp():
    return datetime.now(timezone.utc).isoformat()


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
    def __init__(self, xa_budget, dentry_budget, top_dirs, folio_min_bytes):
        self.gaps = Counter()
        self.visited = 0
        self.skipped = 0
        self.started = self.progress = time.monotonic()
        self.page_size = os.sysconf("SC_PAGE_SIZE")
        self.before = meminfo()
        self.slab_before = slabinfo()
        self.xa_budget = xa_budget
        self.dentry_budget = dentry_budget
        self.dentry_remaining = dentry_budget
        self.dentry_seconds = 0.0
        self.dentry_progress = self.started
        self.top_dirs = top_dirs
        self.dir_best = []
        if xa_budget is not None:
            self.xa_remaining = xa_budget
            self.xa_seconds = 0.0
            self.xa_best = []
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
        if xa_budget is not None:
            node_type = self.prog.type("struct xa_node")
            self.xa_slots = node_type.member("slots").type.length
            self.xa_bits = self.xa_slots.bit_length() - 1
            require(self.xa_slots > 1 and self.xa_slots == 1 << self.xa_bits)
            self.xa_index_bits = 8 * self.prog.type("unsigned long").size
            self.xa_levels = (self.xa_index_bits + self.xa_bits - 1) // self.xa_bits
        self.intrusive_mounts = self.prog.type("struct mount").has_member("mnt_instance")
        dentry = self.prog.type("struct dentry")
        self.d_alias_member = "d_alias" if dentry.has_member("d_alias") else "d_u.d_alias"
        if dentry_budget is not None:
            self.child_list, self.dentry_cursor = dentry_layout(self.prog, dentry)
            super_type = self.prog.type("struct super_block")
            self.roots_bl = super_type.member("s_roots").type.tag == "hlist_bl_head"
            lru_node = self.prog.type("struct list_lru_node")
            self.lru_atomic = lru_node.member("nr_items").type.kind == TypeKind.TYPEDEF
            try:
                self.lru_nodes = value(self.global_("nr_node_ids", "unsigned int"))
            except LookupError:
                # Non-NUMA builds use a constant one instead of the symbol.
                self.lru_nodes = 1
            require(0 < self.lru_nodes <= 65536)
        self.folio_min_bytes = folio_min_bytes
        self.contexts = {}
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
        """Validate each backlink after sampling the associated forward link."""
        try:
            previous = address(head)
            node = head.next.read_()
            for _ in range(limit):
                key = value(node)
                require(key)
                if key == address(head):
                    require(list_linked(node, key, previous), "detached")
                    return
                following = node.next.read_()
                require(value(following) != key and list_linked(node, key, previous), "detached")
                yield node
                previous, node = key, following
            self.gap(where, "limit_or_cycle")
        except FaultError:
            self.gap(where, "fault")
        except Changed as exc:
            self.gap(where, "changed_or_cycle" if exc.reason == "changed" else exc.reason)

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
            path = self.dentry_path(alias, sb, roots)
            if path is not None:
                require(value(alias.d_inode) == value(inode))
                return "resolved", path
            previous, node = address(node.next), node.next.read_()
        self.gap("aliases", "limit")
        return "alias_limit", None

    def dentry_path(self, dentry, sb, roots):
        parts = []
        seen = set()
        for _ in range(PATH_DEPTH):
            key = value(dentry)
            require(key and key not in seen and value(dentry.d_sb) == sb)
            seen.add(key)
            if key in roots:
                path = "/".join([roots[key].rstrip("/"), *reversed(parts)])
                return path or "/"
            parent = dentry.d_parent.read_()
            if value(parent) == key or not value(dentry.d_hash.pprev):
                return None
            name = dentry.d_name.read_()
            length = value(name.len)
            require(0 < length <= 4096)
            raw = self.prog.read(value(name.name), length)
            require(b"/" not in raw and b"\0" not in raw)
            require(value(dentry.d_parent) == value(parent)
                    and value(dentry.d_name.name) == value(name.name))
            parts.append(os.fsdecode(raw))
            dentry = parent
        self.gap("path_depth", "limit")
        return None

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

    def walk_xarray(self, array, limit, where, *, nodes_only=False):
        started = time.monotonic()
        try:
            head = value(array.xa_head)
            if not xa_is_node(head):
                require(head & 3 != 2 or head == XA_ZERO_ENTRY)
                if nodes_only:
                    return None
                return dict(nodes=0, entries=int(bool(head) and head & 3 != 2),
                            values=head & 1)

            nodes = entries = values = 0
            pending = [(head - 2, 0, 0, None)]
            while pending:
                if not self.xa_remaining or nodes == limit:
                    self.gap(where, "global_budget" if not self.xa_remaining else "tree_limit")
                    return None
                self.xa_remaining -= 1
                ptr, parent, offset, expected_shift = pending.pop()
                node = Object(self.prog, "struct xa_node", address=ptr).read_()
                shift = value(node.shift)
                require(value(node.parent) == parent and value(node.array) == address(array))
                if expected_shift is None:
                    # XArray initializes offset only for nodes with a parent.
                    require(shift < self.xa_index_bits and shift % self.xa_bits == 0)
                else:
                    require(value(node.offset) == offset and shift == expected_shift)
                slots = value(node.slots)
                require(value(node.count) == sum(map(bool, slots)))
                nodes += 1
                for index, entry in enumerate(slots):
                    if not entry:
                        continue
                    if xa_is_node(entry):
                        require(shift >= self.xa_bits)
                        pending.append((entry - 2, ptr, index, shift - self.xa_bits))
                    elif entry & 3 == 2:
                        sibling = entry >> 2
                        if entry != XA_ZERO_ENTRY:
                            require(sibling < index and slots[sibling] and slots[sibling] & 3 != 2)
                    else:
                        entries += 1
                        values += entry & 1
            require(value(array.xa_head) == head)
            return dict(nodes=nodes, entries=entries, values=values)
        except (FaultError, Changed) as exc:
            self.gap(where, "fault" if isinstance(exc, FaultError) else "changed")
            return None
        finally:
            self.xa_seconds += time.monotonic() - started

    def swap_xarrays(self):
        try:
            spaces = self.global_("swapper_spaces", "struct address_space *")
        except LookupError:
            return dict(status="unavailable")
        counts = self.global_("nr_swapper_spaces", "unsigned int")
        spaces = spaces.address_of_()
        counts = counts.address_of_()
        total = Counter(nodes=0, entries=0, values=0)
        scanned = 0
        try:
            types = value(self.global_("nr_swapfiles", "unsigned int"))
            require(types <= 32)  # MAX_SWAPFILES_SHIFT is 5.
            for index in range(types):
                count = value(counts[index])
                base = spaces[index].read_()
                require(count <= 65536 and (not count or value(base)))
                subtotal = Counter()
                for offset in range(count):
                    result = self.walk_xarray(base[offset].i_pages, 1_000_000, "swap_cache")
                    if result is not None:
                        subtotal.update(result)
                require(value(spaces[index]) == value(base) and value(counts[index]) == count)
                total.update(subtotal)
                scanned += count
        except (FaultError, Changed) as exc:
            self.gap("swap_cache", "fault" if isinstance(exc, FaultError) else "changed")
        return dict(status="available", address_spaces=scanned, **total)

    def btrfs_root_id(self, inode):
        btrfs = container_of(inode, "struct btrfs_inode", "vfs_inode")
        root = btrfs.root.read_()
        require(value(root))
        ident = value(root.root_key.objectid)
        require(value(btrfs.root) == value(root))
        return ident

    def inode_cache(self, sb, fs):
        allocator = value(sb.s_op.alloc_inode)
        if not allocator:
            return "inode_cache"
        if fs in ("devtmpfs", "rootfs") and allocator == self.symbol("shmem_alloc_inode"):
            return "shmem_inode_cache"
        return INODE_CACHES.get(fs)

    def read_inode(self, inode, sb, tree, kind, *, walk=True):
        require(value(inode.i_sb) == sb)
        mapping = inode.i_data
        pages = value(mapping.nrpages)
        require(pages <= self.max_pages)
        ino, generation = value(inode.i_ino), value(inode.i_generation)
        xa = None
        if walk and self.xa_budget is not None and self.xa_remaining:
            limit = min(1_000_000, 4096 + pages * self.xa_levels)
            xa = self.walk_xarray(mapping.i_pages, limit, "inode_xarray", nodes_only=True)
        if pages or xa is not None:
            require(value(mapping.host) == value(inode))
        root = None
        if tree and value(inode) == tree:
            kind = "btrfs_metadata"
        elif tree is not None:
            root = self.btrfs_root_id(inode)
        require(value(inode.i_ino) == ino and value(inode.i_generation) == generation
                and value(inode.i_sb) == sb)
        row = dict(inode=ino, generation=generation, btrfs_root=root, pages=pages, kind=kind)
        return row, xa

    def visit_super(self, sb, best, top, top_xa):
        key = value(sb)
        name = self.prog.read_c_string(value(sb.s_type.name), max_size=64)
        require(0 < len(name) < 64)
        fs = os.fsdecode(name)
        device = value(sb.s_dev)
        kind = ("buffers" if key == self.bdev else "internal_shmem" if key == self.shm
                else "shmem" if fs == "tmpfs" else "disk")
        tree = None
        tree_pages = None
        other_trees = {}
        if fs == "btrfs":
            self.load_btrfs()
            try:
                info = Object(self.prog, "struct btrfs_fs_info *", value=value(sb.s_fs_info))
                tree_inode = info.btree_inode.read_()
                tree = value(tree_inode)
                require(tree and value(tree_inode.i_sb) == key)
                tree_pages = value(tree_inode.i_mapping.nrpages)
                require(tree_pages <= self.max_pages)
                if self.xa_budget is not None:
                    info_type = info.type_.type
                    for label, newer, older in (
                        ("extent_buffers", "buffer_tree", "buffer_radix"),
                        ("fs_roots", "fs_roots", "fs_roots_radix"),
                    ):
                        member = newer if info_type.has_member(newer) else older
                        result = self.walk_xarray(info.member_(member), 1_000_000, label)
                        other_trees[label] = dict(member=member, counts=result)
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
        cache = self.inode_cache(sb, fs)
        report["inode_slab"] = dict(cache=cache, inodes=0, btrfs_roots=Counter())
        if self.xa_budget is not None:
            report["xarray"] = dict(nodes=0, values=0, btrfs_roots=Counter(),
                                    kinds=Counter(), other_trees=other_trees)
        limit = max(0, self.inode_limit - self.visited)
        for node in self.list(sb.s_inodes, limit, "inodes"):
            inode = container_of(node, "struct inode", "i_sb_list")
            self.visited += 1
            report["inodes_visited"] += 1
            try:
                result = self.read_inode(inode, key, tree, kind)
            except (FaultError, Changed) as exc:
                self.gap("inode", "fault" if isinstance(exc, FaultError) else "changed")
                self.skipped += 1
                report["inodes_skipped"] += 1
                continue
            row, xa = result
            row["superblock"] = report["superblock"]
            report["inode_slab"]["inodes"] += 1
            if row["btrfs_root"] is not None:
                report["inode_slab"]["btrfs_roots"][row["btrfs_root"]] += 1
            if xa is not None:
                counts = report["xarray"]
                counts["nodes"] += xa["nodes"]
                counts["values"] += xa["values"]
                counts["kinds"][row["kind"]] += xa["nodes"]
                if row["btrfs_root"] is not None:
                    counts["btrfs_roots"][row["btrfs_root"]] += xa["nodes"]
                self.keep_top(self.xa_best, top_xa, xa["nodes"], inode, key, roots,
                              dict(row, **xa))
            if self.folio_min_bytes is not None:
                rows = self.folio_index.pop(address(inode.i_data), None)
                if rows is not None:
                    self.add_folios(inode, key, roots, row, rows)
            if row["pages"]:
                report["pages"] += row["pages"]
                if row["kind"] == "btrfs_metadata":
                    report["btrfs_tree_pages_in_list"] += row["pages"]
                if row["btrfs_root"] is not None:
                    report["btrfs_roots"][row["btrfs_root"]] += row["pages"]
                if kind == "internal_shmem":
                    row["shmem_origin"] = self.shmem_origin(inode)
                    report["internal_shmem_pages"][row["shmem_origin"]] += row["pages"]
                self.keep_top(best, top, row["pages"], inode, key, roots, row)
            now = time.monotonic()
            if now - self.progress >= 5:
                nodes = (f", {self.xa_budget - self.xa_remaining:,} XArray nodes inspected"
                         if self.xa_budget is not None else "")
                print(f"{self.visited:,} inodes visited in {now - self.started:.1f}s{nodes}",
                      file=sys.stderr, flush=True)
                self.progress = now
        self.contexts[key] = (sb, tree, kind, roots, report)
        return report

    def scan_folios(self):
        """Copy the struct page array and reduce it to page-cache rows.

        Every cache folio names its mapping, so grouping the array by mapping
        gives the same bytes as walking each inode's XArray. One sequential
        copy also observes all charges and states within seconds.
        """
        folios = runpy.run_path(os.path.join(os.path.dirname(__file__), "folios.py"))
        self.states = folios["STATES"]
        chunk, reduce_pages = folios["CHUNK_PAGES"], folios["reduce_pages"]
        page, folio = self.prog.type("struct page"), self.prog.type("struct folio")

        def offset(type_, name):
            bits = type_.member(name).bit_offset
            require(bits % 8 == 0)
            return bits // 8

        compound = "compound_info" if page.has_member("compound_info") else "compound_head"
        flag = {entry.name: entry.value for entry in self.prog.type("enum pageflags").enumerators}
        layout = folios["Layout"](
            size=page.size, flags=offset(page, "flags"), compound=offset(page, compound),
            mapping=offset(page, "mapping"), mapcount=offset(page, "_mapcount"),
            memcg=offset(page, "memcg_data"), large_order=offset(folio, "_flags_1"),
            large_mapcount=offset(folio, "_large_mapcount"),
            entire_mapcount=offset(folio, "_entire_mapcount"),
            head=flag["PG_head"], dirty=flag["PG_dirty"], writeback=flag["PG_writeback"])
        require(page.size % 8 == 0)
        vmemmap = value(self.global_("vmemmap_base", "unsigned long"))
        rows = folios["Accumulator"]()
        scanned = torn = 0
        before, started_at, started = meminfo(), timestamp(), time.monotonic()
        ranges = system_ram(self.page_size)
        for low, high in ranges:
            while low < high:
                end = min(high, (low // chunk + 1) * chunk)
                try:
                    raw = self.prog.read(vmemmap + low * page.size, (end - low) * page.size)
                except FaultError:
                    self.gap("folio_scan", "fault")
                else:
                    part, damaged = reduce_pages(raw, layout, low)
                    rows.add(part)
                    scanned += end - low
                    torn += damaged
                low = end
        rows, uncharged = folios["cached"](rows.result())
        if not rows.pages.size:
            raise RuntimeError("No charged page cache. Is the memory cgroup controller disabled?")
        seconds = time.monotonic() - started
        if torn:
            self.gaps["folio_scan.torn"] += torn
        self.folio_report = dict(
            started_at=started_at, finished_at=timestamp(), scan_seconds=seconds,
            meminfo_bytes=[before, meminfo()], pfns=sum(high - low for low, high in ranges),
            pfns_scanned=scanned, min_bytes=self.folio_min_bytes, states=self.states,
            uncharged_pages=uncharged, dirty_and_writeback_pages=int(rows.both.sum()))
        charges = self.resolve_charges(rows)
        # Distinct charge words can name one cgroup: 7.1 and later use one
        # objcg per node, and offline cgroups resolve to an online ancestor.
        columns = [column.tolist() for column in (rows.mapping, rows.charge, rows.state,
                                                  rows.pages, rows.mapped)]
        self.folio_index = {}
        self.folio_total = Counter()
        for mapping, charge, state, pages, mapped in zip(*columns, strict=True):
            tally = self.folio_index.setdefault(mapping, Counter())
            for target in (tally, self.folio_total):
                target[charges[charge], state, True] += mapped
                target[charges[charge], state, False] += pages - mapped
        self.folio_best = []
        self.folio_small = {}
        print(f"Scanned {scanned:,} struct pages in {seconds:.1f}s, "
              f"{len(self.folio_index):,} mappings", file=sys.stderr, flush=True)

    def resolve_charges(self, rows):
        """Map each charge word to the cgroup inode number kpagecgroup reports."""
        words = Counter()
        for charge, pages in zip(rows.charge.tolist(), rows.pages.tolist(), strict=True):
            words[charge] += pages
        # 7.1 charges LRU folios to an objcg, so that reparenting its memcg
        # moves them. The same series introduced obj_cgroup.is_root. Earlier
        # kernels store the memcg, except in kmem folios.
        self.lru_objcg = self.prog.type("struct obj_cgroup").has_member("is_root")
        self.memcg_ss = self.symbol("memory_cgrp_subsys")
        self.cgroups = {}
        flags = Counter(slab_objexts_pages=0, kmem_pages=0, offline_pages=0)
        charges = {}
        for charge, pages in words.items():
            if charge & MEMCG_DATA_OBJEXTS:
                # An objexts vector carries no charge. kpagecgroup reports zero.
                flags["slab_objexts_pages"] += pages
                charges[charge] = 0
                continue
            if charge & MEMCG_DATA_KMEM:
                flags["kmem_pages"] += pages
            pointer = charge & ~MEMCG_DATA_FLAGS
            try:
                charges[charge], offline = self.resolve_charge(
                    pointer, self.lru_objcg or bool(charge & MEMCG_DATA_KMEM))
                flags["offline_pages"] += pages * offline
            except (FaultError, Changed) as exc:
                self.gap("folio_cgroup", failure(exc))
                charges[charge] = None
        self.folio_report.update(flags, charge_words=len(words),
                                 charge_type="obj_cgroup" if self.lru_objcg else "mem_cgroup")
        return charges

    def resolve_charge(self, pointer, is_objcg):
        """Follow page_cgroup_ino(), including its walk to an online ancestor."""
        if is_objcg:
            pointer = value(Object(self.prog, "struct obj_cgroup *", value=pointer).memcg)
            require(pointer)
        css = Object(self.prog, "struct mem_cgroup *", value=pointer).css
        offline = False
        for _ in range(CGROUP_DEPTH):
            require(value(css.ss) == self.memcg_ss)
            if value(css.flags) & CSS_ONLINE:
                break
            offline = True
            parent = css.parent.read_()
            require(value(parent))
            css = parent[0]
        else:
            raise Changed("limit")
        node = css.cgroup.kn.read_()
        ident = value(node.id)
        require(ident)
        if ident not in self.cgroups:
            self.cgroups[ident] = self.cgroup_path(node)
        return ident, offline

    def cgroup_path(self, node):
        parent = "__parent" if node.type_.type.has_member("__parent") else "parent"
        parts = []
        for _ in range(CGROUP_DEPTH):
            above = node.member_(parent).read_()
            if not value(above):
                return "/" + "/".join(reversed(parts))
            name = self.prog.read_c_string(value(node.name), max_size=256)
            require(0 < len(name) < 256 and b"/" not in name)
            parts.append(os.fsdecode(name))
            node = above
        raise Changed("limit")

    def add_folios(self, inode, sb, roots, row, tally):
        """Keep a large inode with its path and sum small ones by owner."""
        if row["kind"] == "internal_shmem" and "shmem_origin" not in row:
            row["shmem_origin"] = self.shmem_origin(inode)
        pages = sum(tally.values())
        if pages * self.page_size >= self.folio_min_bytes:
            item = dict(row, nrpages=row["pages"], pages=pages, rows=self.folio_rows(tally))
            self.folio_best.append((inode, sb, roots, item))
            return
        key = row["superblock"], row["btrfs_root"], row["kind"], row.get("shmem_origin")
        small = self.folio_small.setdefault(key, dict(inodes=0, nrpages=0, tally=Counter()))
        small["inodes"] += 1
        small["nrpages"] += row["pages"]
        small["tally"].update(tally)

    @staticmethod
    def folio_rows(tally):
        """Encode as [cgroup, state index, mapped pages, unmapped pages]."""
        keys = sorted({key[:2] for key in tally}, key=lambda key: (key[0] is None, key))
        return [[cgroup, state, tally[cgroup, state, True], tally[cgroup, state, False]]
                for cgroup, state in keys]

    def finish_folios(self):
        """Attribute mappings the inode lists missed, then resolve paths."""
        unmatched = Counter()
        mappings = recovered = 0
        for mapping, tally in self.folio_index.items():
            try:
                # Deleted since the scan, or behind a break in an inode list.
                # Freed inodes usually keep their identity until reuse.
                inode = Object(self.prog, "struct address_space *", value=mapping).host.read_()
                require(value(inode) and address(inode.i_data) == mapping)
                sb = value(inode.i_sb)
                require(sb in self.contexts)
                _, tree, kind, roots, report = self.contexts[sb]
                row, _ = self.read_inode(inode, sb, tree, kind, walk=False)
                row["superblock"] = report["superblock"]
                self.add_folios(inode, sb, roots, row, tally)
                recovered += 1
            except (FaultError, Changed):
                unmatched.update(tally)
                mappings += 1
        inodes = []
        for inode, sb, roots, row in sorted(self.folio_best, key=lambda item: -item[-1]["pages"]):
            self.resolve_path(inode, sb, roots, row)
            inodes.append(row)
        small = [dict(zip(("superblock", "btrfs_root", "kind", "shmem_origin"), key, strict=True),
                      inodes=group["inodes"], nrpages=group["nrpages"],
                      pages=sum(group["tally"].values()), rows=self.folio_rows(group["tally"]))
                 for key, group in self.folio_small.items()]
        small.sort(key=lambda row: -row["pages"])
        report = self.folio_report
        report.update(
            cgroups={str(ident): path for ident, path in sorted(self.cgroups.items())},
            pages=sum(self.folio_total.values()), totals=self.folio_rows(self.folio_total),
            inodes=inodes, small=small, recovered_inodes=recovered,
            unmatched=dict(mappings=mappings, pages=sum(unmatched.values()),
                           rows=self.folio_rows(unmatched)))
        attributed = sum(row["pages"] for row in (*inodes, *small, report["unmatched"]))
        assert attributed == report["pages"], (attributed, report["pages"])

    def hlist(self, head, member, where, *, bitlock=False):
        try:
            previous = address(head.first)
            node = head.first.read_()
            if bitlock:
                node = Object(self.prog, node.type_, value=value(node) & ~1)
            while value(node) and self.dentry_remaining:
                self.dentry_remaining -= 1
                following = node.next.read_()
                require(hlist_linked(node, value(node), previous, bitlock=bitlock), "detached")
                yield container_of(node, "struct dentry", member)
                previous, node = address(node.next), following
        except (FaultError, Changed) as exc:
            self.gap(where, failure(exc))

    def dentry_children(self, parent):
        if not self.dentry_remaining:
            return
        if self.child_list == "d_children":
            yield from self.hlist(parent.d_children, "d_sib", "dentry_children")
        else:
            for node in self.list(parent.d_subdirs, self.dentry_remaining + 1, "dentry_children"):
                self.dentry_remaining -= 1
                yield container_of(node, "struct dentry", "d_child")
                if not self.dentry_remaining:
                    return

    def dentry_lru(self, sb):
        try:
            node = sb.s_dentry_lru.node.read_()
            if not value(node):
                return None
            # The per-node total already includes all memcg lists.
            count = 0
            for index in range(self.lru_nodes):
                items = node[index].nr_items
                count += value(items.counter if self.lru_atomic else items)
            require(count >= 0 and value(sb.s_dentry_lru.node) == value(node))
            return count
        except (FaultError, Changed) as exc:
            self.gap("dentry_lru", failure(exc))
            return None

    def attached(self, dentry, sb, anchor):
        """Check that the dentry's root pointer or reciprocal list link is live."""
        if anchor is None:
            if self.child_list == "d_children":
                link = dentry.d_sib
                return hlist_linked(link, address(link))
            link = dentry.d_child
            return list_linked(link, address(link))
        if anchor == "primary":
            return value(sb.s_root) == value(dentry)
        assert anchor == "alternate"
        link = dentry.d_hash if self.roots_bl else dentry.d_sib
        return hlist_linked(link, address(link), bitlock=self.roots_bl)

    def observe(self, dentry, sb, parent, anchor, btrfs, inherited_root):
        """G1: classify a live, owned, attached dentry within an even seqcount bracket.

        R3: death after observation is allowed. R5: sequential kcore reads
        assume kernel store ordering. R6: inode alias, mode and root fields
        and the disconnected bit have weaker guarantees than dentry fields.
        R7: cursors are separately counted, and in-lookup entries are negative.
        A counted child's reciprocal link is checked after its observation
        bracket. Cursors can move without changing the seqcount, so a cursor
        that leaves and rejoins between checks can still go undetected.
        """
        seq = value(dentry.d_seq.seqcount.sequence)
        require(not seq & 1)
        require(value(dentry.d_lockref.count) != LOCKREF_DEAD, "dead")
        flags = value(dentry.d_flags)
        observed_parent = value(dentry.d_parent)
        owner = value(dentry.d_sb)
        inode = dentry.d_inode.read_()
        cursor = bool(flags & self.dentry_cursor)
        root = inherited_root
        directory = first_alias = False
        positive = int(bool(value(inode)))
        if positive:
            inode_owner = value(inode.i_sb)
            directory = stat.S_ISDIR(value(inode.i_mode))
            alias = dentry.d_alias if self.d_alias_member == "d_alias" else dentry.d_u.d_alias
            first_alias = value(inode.i_dentry.first) == address(alias)
            if btrfs:
                root = self.btrfs_root_id(inode)
        require(owner == value(sb) and observed_parent == parent
                and (not positive or inode_owner == owner))
        require(not (positive and cursor))
        if anchor is not None:
            require(self.attached(dentry, sb, anchor), "detached")
        require(value(dentry.d_seq.seqcount.sequence) == seq)
        if anchor is None:
            require(self.attached(dentry, sb, None), "detached")
        state = DentryState(dentry, sb, parent, anchor, seq, value(inode))
        counts = (positive, int(not positive and not cursor), int(first_alias), int(cursor))
        return state, counts, root, directory, bool(flags & DCACHE_DISCONNECTED)

    def revalidate(self, state):
        """G2/G5: recheck the observed lifetime, edge, inode and attachment."""
        dentry, sb, parent, anchor, seq, inode = state
        require(value(dentry.d_lockref.count) != LOCKREF_DEAD, "dead")
        require(value(dentry.d_parent) == parent and value(dentry.d_sb) == value(sb)
                and value(dentry.d_inode) == inode)
        require(self.attached(dentry, sb, anchor), "detached")
        require(value(dentry.d_seq.seqcount.sequence) == seq)

    def walk_dentry_tree(self, root, sb, anchor, roots, report, sizes):
        """G1–G4: observe every entry, validate ancestry at unwind, and merge
        only accepted subtrees. Record rejected observations, abandoned
        lists, discarded subtrees and traversal limits as gaps.

        R1: this is not a point-in-time census. R2: cross-iterator renames
        can double-count or miss a dentry. R4: ABA through object reuse or
        seqcount wrap can go undetected. See observe() for R3 and R5–R7.
        """
        stack = []
        siblings = iter((root,))
        parent = value(root)
        inherited_root = None
        subtotal = DentrySubtree()
        root_disconnected = None
        while True:
            dentry = next(siblings, None)
            if dentry is None:
                if not stack:
                    return root_disconnected, subtotal
                (state, serial, own, root_id, siblings, parent,
                 inherited_root, outer) = stack.pop()
                descendants, subtotal = subtotal, outer
                try:
                    self.revalidate(state)
                except (FaultError, Changed) as exc:
                    self.gap("dentry_unwind", failure(exc))
                    descendants.add(root_id, own)
                    for key, count in descendants.counts.items():
                        if count:
                            self.gaps[f"dentry_unwind.discarded_{key}"] += count
                    siblings = iter(())
                    continue
                byte_count = (dentry_objects(descendants.counts) * sizes[0]
                              + descendants.counts["inodes"] * sizes[1])
                if byte_count:
                    row = dict(descendants.counts,
                               superblock=report["superblock"], attributed_bytes=byte_count)
                    keep_ranked(descendants.best, self.top_dirs,
                                (byte_count, serial, state, roots, row))
                descendants.add(root_id, own)
                subtotal.merge(descendants, self.top_dirs)
                continue
            sequence = self.dentry_budget - self.dentry_remaining
            now = time.monotonic()
            if now - self.dentry_progress >= 5:
                print(f"{sequence:,} dentries inspected", file=sys.stderr, flush=True)
                self.dentry_progress = now
            try:
                state, own, root_id, directory, disconnected = self.observe(
                    dentry, sb, parent, anchor, report["fs"] == "btrfs", inherited_root)
            except (FaultError, Changed) as exc:
                self.gap("dentry", failure(exc))
                # The remaining sibling links may refer to a different parent.
                siblings = iter(())
                continue
            if anchor is not None:
                root_disconnected = disconnected
                anchor = None
            if directory and len(stack) < PATH_DEPTH:
                stack.append((state, sequence, own, root_id, siblings, parent,
                              inherited_root, subtotal))
                siblings = self.dentry_children(dentry)
                parent, inherited_root, subtotal = value(dentry), root_id, DentrySubtree()
            else:
                if directory:
                    self.gap("dentry_depth", "limit")
                subtotal.add(root_id, own)

    def visit_dentries(self, sb, roots, report):
        started = time.monotonic()
        result = dict(connected=Counter(dict.fromkeys(DENTRY_COUNTS, 0)),
                      disconnected=Counter(dict.fromkeys(DENTRY_COUNTS, 0)),
                      btrfs_roots={}, lru_items=self.dentry_lru(sb))
        report["dentries"] = result
        cache = report["inode_slab"]["cache"]
        inode_size = self.slab_before[cache]["objsize"] if cache else None
        sizes = (self.slab_before["dentry"]["objsize"] or 0, inode_size or 0)
        accepted = DentrySubtree()
        try:
            # The filesystem may have been unmounted since its inode walk.
            require(list_linked(sb.s_list, address(sb.s_list)), "detached")
            root = sb.s_root.read_()
            if value(root) and self.dentry_remaining:
                self.dentry_remaining -= 1
                disconnected, tree = self.walk_dentry_tree(root, sb, "primary", roots, report, sizes)
                if disconnected is not None:
                    bucket = "disconnected" if disconnected else "connected"
                    result[bucket].update(tree.counts)
                    accepted.merge(tree, self.top_dirs)
            member = "d_hash" if self.roots_bl else "d_sib"
            for alternate in self.hlist(sb.s_roots, member, "dentry_roots", bitlock=self.roots_bl):
                if value(root) == value(alternate):
                    continue
                _, tree = self.walk_dentry_tree(alternate, sb, "alternate", roots, report, sizes)
                if not dentry_objects(tree.counts):
                    break
                result["disconnected"].update(tree.counts)
                accepted.merge(tree, self.top_dirs)
        except (FaultError, Changed) as exc:
            self.gap("dentry_roots", failure(exc))
        result["btrfs_roots"] = accepted.btrfs_roots
        for item in accepted.best:
            keep_ranked(self.dir_best, self.top_dirs, item)
        self.dentry_seconds += time.monotonic() - started

    def dentry_report(self):
        """G5: resolve paths between two revalidations of the observed state."""
        started = time.monotonic()
        top = []
        for item in sorted(self.dir_best, reverse=True):
            _, _, state, roots, row = item
            try:
                self.revalidate(state)
                if roots:
                    path = self.dentry_path(state.dentry, value(state.sb), roots)
                    status = "resolved" if path is not None else "no_connected_path"
                else:
                    path, status = None, "no_mount_in_namespace"
                self.revalidate(state)
            except (FaultError, Changed) as exc:
                status, path = failure(exc), None
                self.gap("directory_path", status)
            top.append(dict(row, path=path, path_status=status))
        counts = Counter(dict.fromkeys(DENTRY_COUNTS, 0))
        for sb in self.supers:
            for key in ("connected", "disconnected"):
                counts.update(sb["dentries"][key])
        inspected = self.dentry_budget - self.dentry_remaining
        if not self.dentry_remaining:
            self.gap("dentry", "global_budget_exhausted")
        seconds = self.dentry_seconds + time.monotonic() - started
        return dict(counts=counts, inspected=inspected, budget=self.dentry_budget,
                    seconds=seconds, dentries_per_second=inspected / seconds, top_dirs=top,
                    child_list=self.child_list,
                    alternate_roots="hlist_bl" if self.roots_bl else "hlist",
                    lru_count="atomic_long_t" if self.lru_atomic else "long")

    def slabs_report(self, xarray, dentries):
        after = slabinfo()
        attributed = Counter({cache: 0 for cache in self.slab_before})
        unmapped = Counter()
        for sb in self.supers:
            inode = sb["inode_slab"]
            cache, count = inode["cache"], inode["inodes"]
            size = self.slab_before[cache]["objsize"] if cache else None
            inode["attributed_bytes"] = count * size if size is not None else None
            inode["btrfs_roots"] = {
                root: dict(inodes=count, attributed_bytes=count * size if size is not None else None)
                for root, count in inode["btrfs_roots"].items()
            }
            if cache is None:
                unmapped[sb["fs"]] += count
            else:
                attributed[cache] += count
            if dentries is not None:
                row = sb["dentries"]
                row["total"] = {key: row["connected"][key] + row["disconnected"][key]
                                for key in DENTRY_COUNTS}
        attributed["radix_tree_node"] = xarray["nodes"] if xarray is not None else None
        attributed["btrfs_extent_buffer"] = xarray["extent_buffers"] if xarray is not None else None
        attributed["dentry"] = dentry_objects(dentries["counts"]) if dentries is not None else None
        snapshots = [self.slab_before, after]
        return dict(slabinfo=snapshots, coverage=slab_coverage(snapshots, attributed),
                    unmapped_inode_fs=unmapped)

    def keep_top(self, best, top, count, inode, sb, roots, row):
        item = (count, self.visited, inode, sb, roots, row)
        keep_ranked(best, top, item)

    def resolve_top(self, best):
        top_rows = []
        for _, _, inode, sb, roots, row in sorted(best, reverse=True):
            self.resolve_path(inode, sb, roots, row)
            top_rows.append(row)

        return top_rows

    def resolve_path(self, inode, sb, roots, row):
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

    def xarray_report(self):
        started = time.monotonic()
        walk_seconds = self.xa_seconds
        swap = self.swap_xarrays()
        top = self.resolve_top(self.xa_best)
        kinds = Counter()
        other_nodes = swap.get("nodes", 0)
        buffers = 0
        for sb in self.supers:
            kinds.update(sb["xarray"]["kinds"])
            for label, tree in sb["xarray"]["other_trees"].items():
                counts = tree["counts"]
                if counts is not None:
                    other_nodes += counts["nodes"]
                    if label == "extent_buffers":
                        buffers += counts["entries"]
        nodes = sum(kinds.values()) + other_nodes
        seconds = walk_seconds + time.monotonic() - started
        inspected = self.xa_budget - self.xa_remaining
        if not self.xa_remaining:
            self.gap("xarray", "global_budget_exhausted")
        return dict(nodes=nodes, nodes_inspected=inspected, node_budget=self.xa_budget,
                    chunk_size=self.xa_slots, kinds=kinds, swap_cache=swap, top_inodes=top,
                    seconds=seconds, nodes_per_second=inspected / seconds,
                    extent_buffers=buffers)

    def run(self, top, top_xa):
        self.supers = []
        best = []
        if self.folio_min_bytes is not None:
            print("Scanning the struct page array", file=sys.stderr, flush=True)
            self.scan_folios()
        print("Walking superblocks and inode lists", file=sys.stderr, flush=True)
        for node in self.list(self.global_("super_blocks", "struct list_head"),
                              self.super_limit, "superblocks"):
            sb = container_of(node, "struct super_block", "s_list")
            try:
                self.supers.append(self.visit_super(sb, best, top, top_xa))
            except (FaultError, Changed) as exc:
                self.gap("superblock", "fault" if isinstance(exc, FaultError) else "changed")
        if self.folio_min_bytes is not None:
            self.finish_folios()
        top_rows = self.resolve_top(best)
        if self.dentry_budget is not None:
            # The dentry walk takes minutes. Finish the inode lists first so
            # that they stay close to the page scan and to each other.
            for sb, _, _, roots, report in self.contexts.values():
                self.visit_dentries(sb, roots, report)
        xarray = self.xarray_report() if self.xa_budget is not None else None
        dentries = self.dentry_report() if self.dentry_budget is not None else None
        slabs = self.slabs_report(xarray, dentries)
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
        report = dict(kernel=os.uname().release, page_size=self.page_size,
                    meminfo_bytes=[self.before, after], coverage=coverage,
                    superblocks=self.supers, top_inodes=top_rows, top_requested=top,
                    class_bytes=census, inode_bytes=sum(census.values()),
                    top_path_bytes=sum(named.values()), scan_seconds=elapsed,
                    inodes_visited=self.visited, inode_rows_skipped=self.skipped,
                    inodes_per_second=self.visited / elapsed, gaps=self.gaps, slabs=slabs,
                    peak_rss_kib=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss)
        if dentries is not None:
            report["dentries"] = dentries
        if xarray is not None:
            report["xarray"] = xarray
        if self.folio_min_bytes is not None:
            report["folios"] = self.folio_report
        return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output")
    parser.add_argument("--top", type=int, default=2000)
    parser.add_argument("--xarray", action="store_true", help="attribute XArray nodes")
    parser.add_argument("--xa-node-budget", type=int, default=32_000_000,
                        help="maximum number of XArray nodes inspected (default: %(default)s)")
    parser.add_argument("--top-xa", type=int, default=2000,
                        help="maximum number of XArray inode paths to resolve (default: %(default)s)")
    parser.add_argument("--dentries", action="store_true", help="walk cached dentry trees")
    parser.add_argument("--dentry-budget", type=int, default=32_000_000,
                        help="maximum number of dentries inspected (default: %(default)s)")
    parser.add_argument("--top-dirs", type=int, default=200,
                        help="maximum number of directory paths to resolve (default: %(default)s)")
    parser.add_argument("--folios", action="store_true",
                        help="attribute cached pages by inode, cgroup and state")
    parser.add_argument("--folio-min-bytes", type=int, default=1024**2,
                        help="list inodes with at least this much cache (default: %(default)s)")
    args = parser.parse_args()
    if args.folio_min_bytes < 1:
        parser.error("--folio-min-bytes must be positive")
    if args.dentry_budget < 1:
        parser.error("--dentry-budget must be positive")
    if not 1 <= args.top_dirs <= 100_000:
        parser.error("--top-dirs must be in [1, 100000]")
    if args.xa_node_budget < 1:
        parser.error("--xa-node-budget must be positive")
    if not 1 <= args.top_xa <= 100_000:
        parser.error("--top-xa must be in [1, 100000]")
    if not 1 <= args.top <= 100_000:
        parser.error("--top must be in [1, 100000]")
    if os.path.lexists(args.output):
        parser.error(f"output already exists: {args.output}")
    os.environ.pop("DRGN_PLUGINS", None)
    os.environ["DRGN_DISABLE_PLUGINS"] = "*"
    os.setpriority(os.PRIO_PROCESS, 0, 19)
    captured_at = timestamp()
    budget = args.xa_node_budget if args.xarray else None
    dentry_budget = args.dentry_budget if args.dentries else None
    folio_min_bytes = args.folio_min_bytes if args.folios else None
    # NumPy only sums and sorts here. Extra BLAS threads would sit idle.
    os.environ["OPENBLAS_NUM_THREADS"] = "1"
    report = Census(budget, dentry_budget, args.top_dirs, folio_min_bytes).run(args.top, args.top_xa)
    report["captured_at"] = captured_at
    with os.fdopen(os.open(args.output, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600),
                   "w", encoding="utf-8") as stream:
        json.dump(report, stream, indent=2)
        stream.write("\n")
    print_summary(report)


if __name__ == "__main__":
    main()
