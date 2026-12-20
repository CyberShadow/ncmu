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


SLAB_CACHES = ("radix_tree_node", "btrfs_inode", "inode_cache", "dentry",
               "btrfs_extent_buffer")
XA_ZERO_ENTRY = (257 << 2) | 2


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


def slabinfo():
    caches = {name: dict(active_objs=None, objsize=None, status="missing_or_merged")
              for name in SLAB_CACHES}
    for line in read_proc("slabinfo").splitlines()[2:]:
        name, active, _, size, *_ = line.split()
        if name in SLAB_CACHES or name.endswith("_inode_cache"):
            caches[name] = dict(active_objs=int(active), objsize=int(size))
    return caches


def slab_coverage(snapshots, attributed):
    coverage = {}
    for name, count in attributed.items():
        rows = []
        for snapshot in snapshots:
            cache = snapshot[name]
            if cache["active_objs"] is None:
                rows.append(None)
                continue
            active, size = cache["active_objs"], cache["objsize"]
            rows.append(dict(attributed_bytes=count * size, active_bytes=active * size,
                             unexplained_bytes=(active - count) * size,
                             fraction=count / active if active else None))
        coverage[name] = dict(attributed_objs=count, start=rows[0], end=rows[1])
    return coverage


def xa_is_node(entry):
    return entry > 4096 and entry & 3 == 2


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
    def __init__(self, xa_budget=None):
        self.gaps = Counter()
        self.visited = 0
        self.skipped = 0
        self.started = self.progress = time.monotonic()
        self.page_size = os.sysconf("SC_PAGE_SIZE")
        self.before = meminfo()
        self.xa_budget = xa_budget
        if xa_budget is not None:
            self.slab_before = slabinfo()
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

    def read_inode(self, inode, sb, tree, kind):
        require(value(inode.i_sb) == sb)
        mapping = inode.i_data
        pages = value(mapping.nrpages)
        require(pages <= self.max_pages)
        if not pages and self.xa_budget is None:
            return None
        ino, generation = value(inode.i_ino), value(inode.i_generation)
        xa = None
        if self.xa_budget is not None and self.xa_remaining:
            limit = min(1_000_000, 4096 + pages * self.xa_levels)
            xa = self.walk_xarray(mapping.i_pages, limit, "inode_xarray", nodes_only=True)
        if not pages and xa is None:
            return None
        require(value(mapping.host) == value(inode))
        root = None
        if tree and value(inode) == tree:
            kind = "btrfs_metadata"
        elif tree is not None:
            btrfs = container_of(inode, "struct btrfs_inode", "vfs_inode")
            root = value(btrfs.root.root_key.objectid)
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
            if result is not None:
                row, xa = result
                row["superblock"] = report["superblock"]
                if xa is not None:
                    counts = report["xarray"]
                    counts["nodes"] += xa["nodes"]
                    counts["values"] += xa["values"]
                    counts["kinds"][row["kind"]] += xa["nodes"]
                    if row["btrfs_root"] is not None:
                        counts["btrfs_roots"][row["btrfs_root"]] += xa["nodes"]
                    self.keep_top(self.xa_best, top_xa, xa["nodes"], inode, key, roots,
                                  dict(row, **xa))
            if result is not None and row["pages"]:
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
        return report

    def keep_top(self, best, top, count, inode, sb, roots, row):
        item = (count, self.visited, inode, sb, roots, row)
        if len(best) < top:
            heapq.heappush(best, item)
        elif item[:2] > best[0][:2]:
            heapq.heapreplace(best, item)

    def resolve_top(self, best):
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

        return top_rows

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
        snapshots = [self.slab_before, slabinfo()]
        seconds = walk_seconds + time.monotonic() - started
        inspected = self.xa_budget - self.xa_remaining
        if not self.xa_remaining:
            self.gap("xarray", "global_budget_exhausted")
        return dict(nodes=nodes, nodes_inspected=inspected, node_budget=self.xa_budget,
                    chunk_size=self.xa_slots, kinds=kinds, swap_cache=swap, top_inodes=top,
                    seconds=seconds, nodes_per_second=inspected / seconds,
                    slabinfo=snapshots,
                    slab_coverage=slab_coverage(snapshots, {"radix_tree_node": nodes,
                                                           "btrfs_extent_buffer": buffers}))

    def run(self, top, top_xa):
        self.supers = []
        best = []
        print("Walking superblocks and inode lists", file=sys.stderr, flush=True)
        for node in self.list(self.global_("super_blocks", "struct list_head"),
                              self.super_limit, "superblocks"):
            sb = container_of(node, "struct super_block", "s_list")
            try:
                self.supers.append(self.visit_super(sb, best, top, top_xa))
            except (FaultError, Changed) as exc:
                self.gap("superblock", "fault" if isinstance(exc, FaultError) else "changed")
        top_rows = self.resolve_top(best)
        xarray = self.xarray_report() if self.xa_budget is not None else None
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
                    inodes_per_second=self.visited / elapsed, gaps=self.gaps)
        if xarray is not None:
            report["xarray"] = xarray
        return report


def print_xarray(report):
    xa = report["xarray"]
    for name, row in xa["slab_coverage"].items():
        print(f"{name}: {row['attributed_objs']:,} attributed objects")
        for when in ("start", "end"):
            sample = row[when]
            if sample is not None:
                fraction = sample["fraction"]
                percent = f"{fraction:.2%}" if fraction is not None else "unavailable"
                print(f"  {when} {sample['attributed_bytes']:,} of {sample['active_bytes']:,} "
                      f"active bytes ({percent}), {sample['unexplained_bytes']:,} bytes unexplained")
            else:
                print(f"  {when} cache missing or merged in /proc/slabinfo")
    ranked = sorted(report["superblocks"], key=lambda sb: sb["xarray"]["nodes"], reverse=True)
    for sb in ranked[:10]:
        if sb["xarray"]["nodes"]:
            print(f"XArray {sb['fs']} {sb['id']!r}: {sb['xarray']['nodes']:,} mapping nodes")
    roots = ((nodes, sb["superblock"], root)
             for sb in report["superblocks"]
             for root, nodes in sb["xarray"]["btrfs_roots"].items())
    for nodes, sb, root in heapq.nlargest(10, roots):
        print(f"XArray superblock {sb} Btrfs root {root}: {nodes:,} nodes")
    for sb in ranked:
        for label, tree in sb["xarray"]["other_trees"].items():
            print(f"XArray {sb['id']!r} {label} ({tree['member']}): {tree['counts']}")
    print(f"XArray swap cache: {xa['swap_cache']}")
    for row in xa["top_inodes"][:10]:
        print(f"XArray superblock {row['superblock']} inode {row['inode']}: "
              f"{row['nodes']:,} nodes, {row['path'] or row['path_status']}")
    print(f"XArray walked {xa['nodes_inspected']:,} nodes in {xa['seconds']:.3f}s "
          f"({xa['nodes_per_second']:,.0f} nodes/s)", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output")
    parser.add_argument("--top", type=int, default=2000)
    parser.add_argument("--xarray", action="store_true", help="attribute XArray nodes and sample slabinfo")
    parser.add_argument("--xa-node-budget", type=int, default=32_000_000,
                        help="maximum number of XArray nodes inspected (default: %(default)s)")
    parser.add_argument("--top-xa", type=int, default=2000,
                        help="maximum number of XArray inode paths to resolve (default: %(default)s)")
    args = parser.parse_args()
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
    started = time.monotonic()
    captured_at = datetime.now(timezone.utc).isoformat()
    budget = args.xa_node_budget if args.xarray else None
    report = Census(budget).run(args.top, args.top_xa)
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
    if args.xarray:
        print_xarray(report)
    print(f"{report['inodes_visited']:,} inodes, {report['inodes_per_second']:,.0f}/s, "
          f"{time.monotonic() - started:.2f}s wall, gaps {dict(report['gaps'])}")


if __name__ == "__main__":
    main()
