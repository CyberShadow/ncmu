"""Offline regression tests for the cache census's live dentry walk."""
from itertools import product
import stat
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from drgn import TypeKind

import census
from census import Census, LOCKREF_DEAD, dentry_layout


class Pointer:
    type_ = "pointer"

    def __init__(self, memory, target, trigger=None):
        self.memory = memory
        self.target = target
        self.trigger = trigger
        self.reads = 0

    def value_(self):
        self.reads += 1
        if self.trigger is not None and self.reads == self.trigger[0]:
            _, action = self.trigger
            action()
        return self.target

    def __getattr__(self, name):
        return getattr(self.memory[self.target], name)

    def __getitem__(self, index):
        assert index == 0
        return self.memory[self.target]


class Cell:
    def __init__(self, world, raw):
        self.address_ = world.allocate(self)
        self.world = world
        self.raw = raw
        self.reads = 0
        self.triggers = {}
        self.before_read = {}
        self.on_dereference = None

    def value_(self):
        self.reads += 1
        if self.reads in self.before_read:
            self.before_read.pop(self.reads)()
        raw = self.raw
        if self.reads in self.triggers:
            self.triggers.pop(self.reads)()
        return raw

    def read_(self):
        action, self.on_dereference = self.on_dereference, None
        return Pointer(self.world.memory, self.value_(), action)


class Struct(SimpleNamespace):
    def value_(self):
        return self.address_

    def read_(self):
        return self


class FakeCensus(Census):
    def __init__(self, world):
        self.prog = world
        self.child_list = "d_children" if world.hlist_children else "d_subdirs"
        self.roots_bl = world.roots_bl
        self.d_alias_member = "d_alias"
        self.dentry_cursor = 1 << (29 if world.roots_bl else 25)
        self.dentry_budget = self.dentry_remaining = 100
        self.dentry_seconds = 0
        self.dentry_progress = float("inf")
        self.lru_atomic = False
        self.top_dirs = 200
        self.dir_best = []
        self.gaps = census.Counter()
        self.slab_before = {"btrfs_inode": {"objsize": 100}, "dentry": {"objsize": 10}}
        self.supers = []

    def dentry_lru(self, sb):
        return 0


class World:
    def __init__(self, hlist_children, roots_bl):
        self.hlist_children = hlist_children
        self.roots_bl = roots_bl
        self.memory = {}
        self.containers = {}
        self.on_container = {}
        self.sb = self.struct(s_root=self.cell(0), s_roots=self.struct(first=self.cell(0)))
        self.sb.s_list = self.linked_list_node()
        self.census = FakeCensus(self)
        self.report = {"fs": "btrfs", "superblock": 0, "inode_slab": {"cache": "btrfs_inode"}}
        self.roots = {}

    def allocate(self, obj):
        addr = (len(self.memory) + 1) * 8
        self.memory[addr] = obj
        return addr

    def cell(self, value):
        return Cell(self, value)

    def struct(self, **fields):
        obj = Struct(**fields)
        obj.address_ = self.allocate(obj)
        return obj

    def linked_list_node(self):
        node, neighbour = (self.struct(next=self.cell(0), prev=self.cell(0)) for _ in range(2))
        for link, other in ((node, neighbour), (neighbour, node)):
            link.next.raw = link.prev.raw = other.address_
        return node

    def read(self, address, length):
        return self.memory[address][:length]

    def object(self, prog, type_, *, value):
        self.assert_world(prog)
        assert type_ == "pointer"
        return Pointer(self.memory, value)

    def assert_world(self, world):
        assert world is self

    def container_of(self, obj, type_, member):
        obj_address = obj.value_()
        item = self.containers[(obj_address, type_, member)]
        if obj_address in self.on_container:
            self.on_container.pop(obj_address)()
        return item

    def inode(self, root, *, directory):
        mode = stat.S_IFDIR if directory else stat.S_IFREG
        inode = self.struct(i_sb=self.cell(self.sb.address_), i_mode=self.cell(mode),
                            i_dentry=self.struct(first=self.cell(0)))
        btrfs_root = self.struct(root_key=self.struct(objectid=self.cell(root)))
        self.containers[(inode.address_, "struct btrfs_inode", "vfs_inode")] = self.struct(
            root=self.cell(btrfs_root.address_))
        return inode

    def dentry(self, name, *, kind="dir", root=5, inode=None):
        name_bytes = name.encode()
        cursor = kind == "cursor"
        node = self.struct(name=name, children=[], d_parent=self.cell(0), d_sb=self.cell(self.sb.address_),
                           d_inode=self.cell(0), d_flags=self.cell(self.census.dentry_cursor if cursor else 0),
                           d_lockref=self.struct(count=self.cell(1)),
                           d_seq=self.struct(seqcount=self.struct(sequence=self.cell(0))),
                           d_name=self.struct(len=self.cell(len(name_bytes)),
                                              name=self.cell(self.allocate(name_bytes))),
                           d_alias=self.struct(), d_children=self.struct(first=self.cell(0)),
                           d_subdirs=self.struct(next=self.cell(0), prev=self.cell(0)))
        node.d_parent.raw = node.address_
        for member in ("d_sib", "d_hash"):
            link = self.struct(next=self.cell(0), pprev=self.cell(0))
            setattr(node, member, link)
            self.containers[(link.address_, "struct dentry", member)] = node
        node.d_hash.pprev.raw = 1  # Ordinary children are hashed for path resolution.
        node.d_child = self.struct(next=self.cell(0), prev=self.cell(0))
        self.containers[(node.d_child.address_, "struct dentry", "d_child")] = node
        if kind in ("dir", "file"):
            self.instantiate(node, inode or self.inode(root, directory=kind == "dir"))
        self.link_children(node)
        return node

    def set_inode(self, node, inode):
        seq = node.d_seq.seqcount.sequence
        seq.raw += 1
        node.d_inode.raw = inode.address_ if inode is not None else 0
        if inode is not None and not inode.i_dentry.first.raw:
            inode.i_dentry.first.raw = node.d_alias.address_
        seq.raw += 1

    def instantiate(self, node, inode):
        self.set_inode(node, inode)

    def link_hlist(self, head, links, *, bitlock=False):
        previous = head.first
        for link in links:
            previous.raw = link.address_ | int(bitlock and previous is head.first)
            link.pprev.raw = previous.address_
            previous = link.next
        previous.raw = 0

    def link_children(self, parent, *children):
        parent.children = list(children)
        for child in children:
            child.d_parent.raw = parent.address_
        if self.hlist_children:
            self.link_hlist(parent.d_children, [child.d_sib for child in children])
        else:
            head = parent.d_subdirs
            previous = head
            for child in children:
                link = child.d_child
                previous.next.raw = link.address_
                link.prev.raw = previous.address_
                previous = link
            previous.next.raw = head.address_
            head.prev.raw = previous.address_

    def after_children(self, parent, action):
        if self.hlist_children:
            field = parent.children[-1].d_sib.next if parent.children else parent.d_children.first
        else:
            field = parent.children[-1].d_child.next if parent.children else parent.d_subdirs.next
        # A doubly linked iterator first compares the sampled next pointer
        # against the current node to reject a self-link before yielding.
        check = 2 if not self.hlist_children and parent.children else 1
        field.on_dereference = (check, action)

    def primary(self, root):
        self.sb.s_root.raw = root.address_
        self.roots[root.address_] = "/"

    def alternates(self, *roots):
        member = "d_hash" if self.roots_bl else "d_sib"
        self.link_hlist(self.sb.s_roots, [getattr(node, member) for node in roots],
                        bitlock=self.roots_bl)
        for root in roots:
            self.roots.setdefault(root.address_, f"/{root.name}")

    def kill(self, node):
        node.d_lockref.count.raw = LOCKREF_DEAD
        if node.d_hash.pprev.raw:
            node.d_hash.pprev.raw = 0
            node.d_seq.seqcount.sequence.raw += 2
        if node.d_inode.raw:
            self.set_inode(node, None)

    def move(self, node, destination):
        seq = node.d_seq.seqcount.sequence
        seq.raw += 1
        old = self.memory[node.d_parent.raw]
        self.link_children(old, *(child for child in old.children if child is not node))
        self.link_children(destination, *destination.children, node)
        seq.raw += 1

    def umount(self):
        self.sb.s_root.raw = 0

    def unlink_alternate(self, node):
        link = node.d_hash if self.roots_bl else node.d_sib
        previous = self.memory[link.pprev.raw]
        previous.raw = link.next.raw | (previous.raw & 1)
        if link.next.raw:
            self.memory[link.next.raw].pprev.raw = previous.address_
        link.pprev.raw = link.next.raw = 0
        if self.roots_bl:
            node.d_seq.seqcount.sequence.raw += 2

    def unlink_cursor(self, parent, cursor, *, clear_backlink=True):
        self.link_children(parent, *(child for child in parent.children if child is not cursor))
        if self.hlist_children:
            cursor.d_sib.next.raw = 0
            if clear_backlink:
                cursor.d_sib.pprev.raw = 0
        else:
            cursor.d_child.next.raw = cursor.d_child.address_
            if clear_backlink:
                cursor.d_child.prev.raw = cursor.d_child.address_

    def visit(self):
        with patch.object(census, "container_of", self.container_of), patch.object(census, "Object", self.object):
            self.census.visit_dentries(self.sb, self.roots, self.report)
        self.census.supers.append(self.report)

    def final(self):
        return self.census.dentry_report()


def counts(positive=0, negative=0, inodes=0, cursors=0):
    return dict(positive=positive, negative=negative, inodes=inodes, cursors=cursors)


def row(path, descendants, *, status="resolved"):
    size = census.dentry_objects(descendants) * 10 + descendants["inodes"] * 100
    return dict(descendants, superblock=0, attributed_bytes=size, path=path, path_status=status)


class DentryWalkTest(unittest.TestCase):
    def worlds(self, *, roots_bl=None):
        for hlist, bitlock in product((False, True), (False, True) if roots_bl is None else (roots_bl,)):
            with self.subTest(hlist_children=hlist, roots_bl=bitlock):
                yield World(hlist, bitlock)

    def check(self, world, *, connected=None, disconnected=None, btrfs=None, rows=(), gaps=None,
              discarded=None, observed=None, after_walk=None):
        world.visit()
        if after_walk:
            after_walk()
        report = world.final()
        published = world.report["dentries"]
        self.assertEqual(published["connected"], connected or counts())
        self.assertEqual(published["disconnected"], disconnected or counts())
        self.assertEqual(published["btrfs_roots"], btrfs or {})
        self.assertCountEqual(report["top_dirs"], rows)
        self.assertCountEqual([item[-1]["attributed_bytes"] for item in world.census.dir_best],
                              [item["attributed_bytes"] for item in rows])
        summed = census.Counter(published["connected"])
        summed.update(published["disconnected"])
        self.assertEqual(report["counts"], summed)
        self.assertEqual(dict(world.census.gaps), {
            **(gaps or {}),
            **{f"dentry_unwind.discarded_{key}": count
               for key, count in (discarded or {}).items() if count},
        })
        if discarded is not None:
            summed.update(discarded)
            self.assertEqual(summed, observed)

    def test_00_quiet_alias_negative_cursor_and_alternate(self):
        for world in self.worlds():
            root = world.dentry("root")
            branch = world.dentry("branch")
            inode = world.inode(5, directory=False)
            first = world.dentry("first", kind="file", inode=inode)
            second = world.dentry("second", kind="file", inode=inode)
            negative = world.dentry("negative", kind="negative")
            cursor = world.dentry("cursor", kind="cursor")
            alternate = world.dentry("alternate", root=256)
            world.link_children(root, branch)
            world.link_children(branch, first, second, negative, cursor)
            world.link_children(alternate, world.dentry("child", kind="file", root=256))
            world.primary(root)
            world.alternates(alternate)
            primary, secondary = counts(4, 1, 3, 1), counts(2, 0, 2)
            self.check(world, connected=primary, disconnected=secondary, btrfs={5: primary, 256: secondary},
                       rows=[row("/", counts(3, 1, 2, 1)), row("/branch", counts(2, 1, 1, 1)),
                             row("/alternate", counts(1, 0, 1))])

    def moved_branch(self, root_id):
        for world in self.worlds():
            root = world.dentry("root")
            moving = world.dentry("moving", root=root_id)
            nested = world.dentry("nested", root=root_id)
            destination = world.dentry("destination")
            world.link_children(root, destination, moving, world.dentry("later"))
            world.link_children(moving, nested)
            world.link_children(nested, world.dentry("negative", kind="negative"))
            world.primary(root)
            world.after_children(moving, lambda: world.move(moving, destination))
            published = counts(2, 0, 2)
            self.check(world, connected=published, btrfs={5: published},
                       rows=[row("/", counts(1, 0, 1))],
                       gaps={"dentry_unwind.changed": 1}, discarded=counts(2, 1, 2),
                       observed=counts(4, 1, 4))

    def test_01_move_discards_whole_branch(self):
        self.moved_branch(5)

    def test_02_cursor_and_positive_cursor_rejection(self):
        for world in self.worlds():
            root = world.dentry("root")
            cursor = world.dentry("cursor", kind="cursor")
            invalid = world.dentry("invalid", kind="cursor")
            world.instantiate(invalid, world.inode(5, directory=False))
            world.link_children(root, cursor, invalid, world.dentry("unreached"))
            world.primary(root)
            published = counts(1, 0, 1, 1)
            self.check(world, connected=published, btrfs={5: published}, rows=[row("/", counts(cursors=1))],
                       gaps={"dentry.changed": 1})

    def test_03_discarded_branch_in_another_btrfs_root(self):
        self.moved_branch(256)

    def test_04_cursor_fallback_uses_child_links_and_mkdir_type(self):
        class TypeReader:
            def __init__(self, result):
                self.result = result

            def type(self, name):
                if name == "enum dentry_flags":
                    raise LookupError(name)
                assert name == "struct inode_operations"
                return SimpleNamespace(member=lambda name: SimpleNamespace(
                    type=SimpleNamespace(type=SimpleNamespace(type=self.result))))

        old = SimpleNamespace(has_member={"d_subdirs", "d_child"}.__contains__)
        new = SimpleNamespace(has_member={"d_children", "d_sib"}.__contains__)
        named_union = SimpleNamespace(has_member={"d_children", "d_sib", "__d_name"}.__contains__)
        integer = TypeReader(SimpleNamespace(kind=TypeKind.INT, name="int"))
        pointer = TypeReader(SimpleNamespace(kind=TypeKind.POINTER, type=SimpleNamespace(
            kind=TypeKind.STRUCT, tag="dentry")))
        self.assertEqual(dentry_layout(integer, old), ("d_subdirs", 1 << 29))
        self.assertEqual(dentry_layout(integer, new), ("d_children", 1 << 29))
        self.assertEqual(dentry_layout(pointer, new), ("d_children", 1 << 25))
        with self.assertRaises(RuntimeError):
            dentry_layout(pointer, old)
        with self.assertRaises(RuntimeError):
            dentry_layout(integer, named_union)

    def rejected_child(self, kind, mutation, reason):
        for world in self.worlds():
            root = world.dentry("root")
            child = world.dentry("child", kind=kind)
            if kind == "dir":
                world.link_children(child, world.dentry("unreached-descendant"))
            world.link_children(root, child, world.dentry("unreached-sibling"))
            world.primary(root)
            mutation(world, child)
            published = counts(1, 0, 1)
            self.check(world, connected=published, btrfs={5: published}, gaps={f"dentry.{reason}": 1})

    def test_05_dead_leaf(self):
        self.rejected_child("file", World.kill, "dead")

    def test_06_dead_directory(self):
        self.rejected_child("dir", World.kill, "dead")

    def test_07_odd_seq(self):
        def make_odd(world, child):
            child.d_seq.seqcount.sequence.raw += 1

        for kind in ("file", "dir"):
            with self.subTest(kind=kind):
                self.rejected_child(kind, make_odd, "changed")

    def test_08_mid_bracket_unlink(self):
        def unlink(world, child):
            child.d_seq.seqcount.sequence.triggers[1] = lambda: world.set_inode(child, None)

        self.rejected_child("file", unlink, "changed")

    def test_09_mid_bracket_instantiate(self):
        def instantiate(world, child):
            inode = world.inode(5, directory=False)
            child.d_seq.seqcount.sequence.triggers[1] = lambda: world.instantiate(child, inode)

        self.rejected_child("negative", instantiate, "changed")

    def test_10_death_during_descent(self):
        for world in self.worlds():
            root = world.dentry("root")
            branch = world.dentry("branch")
            world.link_children(root, branch, world.dentry("later"))
            world.link_children(branch, world.dentry("negative", kind="negative"))
            world.primary(root)
            world.after_children(branch, lambda: world.kill(branch))
            published = counts(1, 0, 1)
            self.check(world, connected=published, btrfs={5: published},
                       gaps={"dentry_unwind.dead": 1}, discarded=counts(1, 1, 1),
                       observed=counts(2, 1, 2))

    def test_11_primary_root_detached_during_descent(self):
        for world in self.worlds():
            root = world.dentry("root")
            branch = world.dentry("branch")
            world.primary(root)
            world.link_children(root, branch)
            world.link_children(branch, world.dentry("file", kind="file"))
            world.after_children(root, world.umount)
            self.check(world, gaps={"dentry_unwind.detached": 1},
                       discarded=counts(3, 0, 3), observed=counts(3, 0, 3))

    def alternate_detachment(self, roots_bl):
        for world in self.worlds(roots_bl=roots_bl):
            root = world.dentry("root")
            world.alternates(root, world.dentry("unreached-alternate"))
            world.link_children(root, world.dentry("file", kind="file"))
            world.after_children(root, lambda: world.unlink_alternate(root))
            self.check(world, gaps={"dentry_unwind.detached": 1},
                       discarded=counts(2, 0, 2), observed=counts(2, 0, 2))

    def test_12_plain_alternate_detached_during_descent(self):
        self.alternate_detachment(False)

    def test_13_bitlocked_alternate_detached_during_descent(self):
        self.alternate_detachment(True)

    def test_14_alternate_detached_at_observation(self):
        for world in self.worlds():
            root = world.dentry("root")
            world.alternates(root, world.dentry("unreached-alternate"))
            member = root.d_hash if world.roots_bl else root.d_sib
            world.on_container[member.address_] = lambda: world.unlink_alternate(root)
            self.check(world, gaps={"dentry.detached": 1})

    def test_15_primary_root_also_on_alternate_list(self):
        for world in self.worlds():
            root = world.dentry("root")
            alternate = world.dentry("alternate", root=256)
            world.primary(root)
            world.alternates(root, alternate)
            published = counts(1, 0, 1)
            self.check(world, connected=published, disconnected=published,
                       btrfs={5: published, 256: published})

    def test_16_detachment_before_and_during_path_resolution(self):
        for world in self.worlds():
            root = world.dentry("root")
            world.primary(root)
            world.link_children(root, world.dentry("negative", kind="negative"))
            published = counts(1, 1, 1)
            self.check(world, connected=published, btrfs={5: published},
                       rows=[row(None, counts(0, 1), status="detached")],
                       gaps={"directory_path.detached": 1}, after_walk=world.umount)

        for world in self.worlds():
            root = world.dentry("root")
            world.primary(root)
            world.link_children(root, world.dentry("negative", kind="negative"))
            # Observe and unwind read s_root after the initial pointer read.
            # Detach after the first report revalidation reads the live root.
            world.sb.s_root.triggers[4] = world.umount
            published = counts(1, 1, 1)
            self.check(world, connected=published, btrfs={5: published},
                       rows=[row(None, counts(0, 1), status="detached")],
                       gaps={"directory_path.detached": 1})

    def cursor_unlinked_before_next_read(self, hlist):
        for clear_backlink in (False, True):
            with self.subTest(hlist_children=hlist, clear_backlink=clear_backlink):
                world = World(hlist, roots_bl=True)
                root = world.dentry("root")
                prior = world.dentry("prior", kind="file")
                cursor = world.dentry("cursor", kind="cursor")
                world.link_children(root, prior, cursor, world.dentry("later"))
                world.primary(root)
                link = cursor.d_sib if hlist else cursor.d_child
                link.next.before_read[1] = lambda: world.unlink_cursor(
                    root, cursor, clear_backlink=clear_backlink)
                published = counts(2, 0, 2)
                self.check(world, connected=published, btrfs={5: published},
                           rows=[row("/", counts(1, 0, 1))],
                           gaps={"dentry_children.detached": 1})

    def test_17_hlist_cursor_unlinked_before_next_read(self):
        self.cursor_unlinked_before_next_read(True)

    def test_18_list_cursor_unlinked_before_next_read(self):
        self.cursor_unlinked_before_next_read(False)

    def test_19_cursor_unlinked_between_yield_and_observe(self):
        for world in self.worlds():
            root = world.dentry("root")
            cursor = world.dentry("cursor", kind="cursor")
            world.link_children(root, cursor, world.dentry("later"))
            world.primary(root)
            link = cursor.d_sib if world.hlist_children else cursor.d_child
            world.on_container[link.address_] = lambda: world.unlink_cursor(root, cursor)
            published = counts(1, 0, 1)
            self.check(world, connected=published, btrfs={5: published},
                       gaps={"dentry.detached": 1})

    def test_20_unmounted_before_dentry_walk(self):
        for world in self.worlds():
            node = world.sb.s_list
            node.next.raw = node.prev.raw = node.address_
            world.census.visit_dentries(world.sb, world.roots, world.report)
            self.assertEqual(world.census.gaps, {"dentry_roots.detached": 1})
            self.assertFalse(any(world.report["dentries"]["connected"].values()))


if __name__ == "__main__":
    unittest.main()
