"""Offline checks for dentry attribution with a synthetic kernel reader."""
from collections import Counter
import stat
from types import SimpleNamespace
import unittest

from drgn import TypeKind

from census import Census, dentry_layout


class Pointer(SimpleNamespace):
    def value_(self):
        return self.address

    def read_(self):
        return self


def node(address, parent, root, *, children=(), inode=True):
    return Pointer(address=address, d_parent=Pointer(address=parent), d_sb=Pointer(address=1),
                   d_seq=SimpleNamespace(seqcount=SimpleNamespace(sequence=Pointer(address=0))),
                   d_flags=Pointer(address=0), root=root, children=children,
                   d_inode=Pointer(address=address + 100 if inode else 0,
                                   i_sb=Pointer(address=1), i_mode=Pointer(address=stat.S_IFDIR)))


class FakeCensus(Census):
    def __init__(self, moved, alternates):
        self.moved = moved
        self.alternates = alternates
        self.dentry_budget = self.dentry_remaining = 100
        self.dentry_seconds = 0
        self.dentry_progress = float("inf")
        self.roots_bl = True
        self.top_dirs = 200
        self.dir_best = []
        self.gaps = Counter()
        self.slab_before = {"btrfs_inode": {"objsize": 100}, "dentry": {"objsize": 10}}

    def dentry_lru(self, sb):
        return 0

    def hlist(self, head, member, where, *, bitlock=False):
        for root in self.alternates:
            self.dentry_remaining -= 1
            yield root

    def dentry_children(self, parent):
        for child in parent.children:
            self.dentry_remaining -= 1
            yield child
        if parent.address in self.moved:
            parent.d_parent = Pointer(address=99)

    def dentry_counts(self, dentry, sb, parent, btrfs, inherited_root):
        positive = int(bool(dentry.d_inode.address))
        root = dentry.root if positive else inherited_root
        return (positive, 1 - positive, positive, 0), root, bool(positive), dentry.d_inode.address


class DentryWalkTest(unittest.TestCase):
    def test_move_discards_whole_branch(self):
        stable = node(10, 10, 5, children=(node(11, 10, 5, inode=False),))
        nested = node(22, 21, 256, children=(node(23, 22, 256, inode=False),))
        moving = node(21, 20, 256, children=(nested,))
        connected = node(20, 20, 5, children=(node(24, 20, 5), moving))
        alternate = node(30, 30, 257, children=(node(31, 30, 257, inode=False),))
        census = FakeCensus({21, 30}, [alternate, stable])
        sb = Pointer(address=1, s_root=connected, s_roots=None)
        report = {"fs": "btrfs", "superblock": 0, "inode_slab": {"cache": "btrfs_inode"}}

        census.visit_dentries(sb, {}, report)

        dentries = report["dentries"]
        self.assertEqual(dentries["connected"], dict(positive=2, negative=0, inodes=2, cursors=0))
        self.assertEqual(dentries["disconnected"], dict(positive=1, negative=1, inodes=1, cursors=0))
        self.assertEqual(dentries["btrfs_roots"], {
            5: dict(positive=3, negative=1, inodes=3, cursors=0)
        })
        rows = {item[2].address: item[-1] for item in census.dir_best}
        self.assertEqual(set(rows), {10, 20})
        self.assertEqual(rows[20]["positive"], 1)
        self.assertEqual(rows[20]["negative"], 0)
        self.assertEqual(rows[10]["negative"], 1)
        self.assertEqual(census.gaps, {
            "dentry_unwind.changed": 2,
            "dentry_unwind.discarded_positive": 3,
            "dentry_unwind.discarded_negative": 2,
            "dentry_unwind.discarded_inodes": 3,
        })

    def test_cursor_fallback_uses_child_links_and_mkdir_type(self):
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


if __name__ == "__main__":
    unittest.main()
