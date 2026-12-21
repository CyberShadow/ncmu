"""Offline tests for the reduction of struct page arrays to page-cache rows."""
import unittest

import numpy as np

from folios import (Accumulator, cached, CLEAN, DIRTY, Layout, MAX_ORDER, WRITEBACK, merge, reduce_pages)

LAYOUT = Layout(size=64, flags=0, compound=8, mapping=24, mapcount=48, memcg=56,
                large_order=64, large_mapcount=80, entire_mapcount=88,
                head=6, dirty=4, writeback=1)
A, B = 0xffff888000001000, 0xffff888000002000
CG1, CG2 = 0xffff888000100000, 0xffff888000200000


class Pages:
    def __init__(self, count, first_pfn=0):
        self.raw = np.zeros(count * 64, dtype=np.uint8)
        self.words = self.raw.view(np.uint64).reshape(count, 8)
        self.ints = self.raw.view(np.int32).reshape(count, 16)
        self.ints[:, 12] = -1
        self.first_pfn = first_pfn

    def folio(self, index, mapping, charge, *, order=0, dirty=False, writeback=False,
              mapped=(), entire=False):
        self.words[index, 0] = dirty << 4 | writeback << 1 | bool(order) << 6
        self.words[index, 3] = mapping
        self.words[index, 7] = charge
        if order:
            self.words[index + 1:index + (1 << order), 1] = 1
            self.words[index + 1, 0] = order | 0xff00  # Flags share the word.
            # Tail mappings are poisoned or reused. Only the head's counts.
            self.words[index + 1:index + (1 << order), 3] = B
            self.ints[index + 1, 4] = len(mapped) + entire - 1
            self.ints[index + 1, 6] = entire - 1
        for page in mapped:
            self.ints[index + page, 12] = 0

    def reduce(self):
        rows, torn = reduce_pages(self.raw.tobytes(), LAYOUT, self.first_pfn)
        return list(zip(*(column.tolist() for column in rows))), torn


class ReduceTest(unittest.TestCase):
    def test_groups_by_mapping_charge_and_state(self):
        pages = Pages(16)
        pages.folio(0, A, CG1)
        pages.folio(1, A, CG1, mapped=(0,))
        pages.folio(2, A, CG2)
        pages.folio(3, A, CG1, dirty=True)
        pages.folio(4, A, CG1, writeback=True)
        pages.folio(5, A, CG1, dirty=True, writeback=True)
        pages.folio(6, B, 0)
        self.assertEqual(pages.reduce(), ([
            (A, CG1, CLEAN, 2, 1, 0), (A, CG1, DIRTY, 1, 0, 0), (A, CG1, WRITEBACK, 2, 0, 1),
            (A, CG2, CLEAN, 1, 0, 0), (B, 0, CLEAN, 1, 0, 0)], 0))

    def test_ignores_anonymous_typed_tail_and_user_pointers(self):
        pages = Pages(8)
        pages.folio(0, A | 1, CG1)
        pages.folio(1, A | 3, CG1)
        pages.folio(2, A, CG1 | 1)
        pages.ints[2, 12] = np.uint32(0xf5000000).astype(np.int32)  # Slab.
        pages.folio(3, 0x400, CG1)
        pages.folio(4, A, CG1)
        pages.words[4, 1] = 1
        self.assertEqual(pages.reduce(), ([], 0))

    def test_splits_off_uncharged_driver_pages(self):
        pages = Pages(8)
        pages.folio(0, A, CG1)
        pages.folio(1, B, 0)
        pages.folio(4, B, 0, order=2)
        rows, driver = cached(reduce_pages(pages.raw.tobytes(), LAYOUT, 0)[0])
        self.assertEqual((rows.mapping.tolist(), rows.pages.tolist(), driver), ([A], [1], 5))

    def test_large_folio_mapcounts(self):
        pages = Pages(32)
        pages.folio(0, A, CG1, order=2, dirty=True)
        pages.folio(4, A, CG1, order=2, mapped=(1, 3))
        pages.folio(8, A, CG2, order=3, entire=True)
        pages.folio(16, B, CG2, order=4)
        pages.ints[17, 4] = 5  # Folio-wide count without per-page counts.
        self.assertEqual(pages.reduce(), ([
            (A, CG1, CLEAN, 4, 2, 0), (A, CG1, DIRTY, 4, 0, 0),
            (A, CG2, CLEAN, 8, 8, 0), (B, CG2, CLEAN, 16, 16, 0)], 0))

    def test_rejects_impossible_orders(self):
        pages = Pages(8)
        pages.folio(1, A, CG1, order=1)  # Misaligned.
        pages.folio(4, A, CG1, order=2)
        pages.words[5, 0] = MAX_ORDER + 1
        pages.folio(7, A, CG1)
        pages.words[7, 1] = 0
        pages.words[7, 0] |= 1 << 6  # A head whose tail is outside the array.
        self.assertEqual(pages.reduce(), ([], 3))

    def test_alignment_uses_the_absolute_pfn(self):
        for first, expected in ((3, []), (4, [(A, CG1, CLEAN, 4, 0, 0)])):
            pages = Pages(4, first)
            pages.folio(0, A, CG1, order=2)
            self.assertEqual(pages.reduce(), (expected, int(not expected)))

    def test_accumulator_matches_one_merge(self):
        parts = []
        for offset in range(5):
            pages = Pages(8)
            for index in range(8):
                pages.folio(index, A if (index + offset) % 3 else B, CG1 if index % 2 else CG2)
            parts.append(reduce_pages(pages.raw.tobytes(), LAYOUT, 0)[0])
        total = Accumulator()
        for part in parts:
            total.add(part)
            total.result()
        self.assertEqual([c.tolist() for c in total.result()], [c.tolist() for c in merge(parts)])
        self.assertEqual(int(total.result().pages.sum()), 40)


if __name__ == "__main__":
    unittest.main()
