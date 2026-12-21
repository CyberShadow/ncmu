"""Reduce raw struct page arrays to page-cache rows. Needs NumPy, not drgn."""
from collections import namedtuple

import numpy as np

# Folios are naturally aligned, so a chunk aligned to the largest order this
# scan accepts (1 GiB with 4 KiB pages) never splits one.
MAX_ORDER = 18
CHUNK_PAGES = 1 << MAX_ORDER
STATES = ("clean", "dirty", "writeback")
CLEAN, DIRTY, WRITEBACK = range(3)
# page_type shares its word with _mapcount and keeps the type in the top byte,
# so every typed page (slab, page table, buddy, hugetlb) reads far below -1.
UNMAPPED = -1

# Byte offsets into struct page, or into struct folio for the last three,
# followed by page flag bit numbers.
Layout = namedtuple("Layout", "size flags compound mapping mapcount memcg "
                              "large_order large_mapcount entire_mapcount head dirty writeback")
# One row per distinct key. "pages" includes "mapped"; "both" counts pages
# whose folio is dirty and under writeback, which the state calls writeback.
Rows = namedtuple("Rows", "mapping charge state pages mapped both")


def merge(parts):
    """Sum rows with equal (mapping, charge, state) and sort by that key."""
    columns = [np.concatenate(column) for column in zip(*parts, strict=True)]
    if not columns[0].size:
        return Rows(*columns)
    order = np.lexsort(columns[2::-1])
    keys = [column[order] for column in columns[:3]]
    changed = np.zeros(order.size, dtype=bool)
    changed[0] = True
    for key in keys:
        changed[1:] |= key[1:] != key[:-1]
    first = np.flatnonzero(changed)
    return Rows(*(key[first] for key in keys),
                *(np.add.reduceat(column[order], first) for column in columns[3:]))


def reduce_pages(raw, layout, first_pfn):
    """Return (rows, torn) for the folios in a contiguous struct page array.

    A folio qualifies when its mapping is an untagged kernel pointer, which
    excludes anonymous memory, and when it has no page type. Torn counts heads
    whose order is impossible for their position: the kernel split or freed
    them while the array was being copied.
    """
    words = np.frombuffer(raw, dtype=np.uint64).reshape(-1, layout.size // 8)
    ints = np.frombuffer(raw, dtype=np.int32).reshape(-1, layout.size // 4)
    count = len(words)
    mapping = words[:, layout.mapping // 8]
    mapcount = ints[:, layout.mapcount // 4]
    # Bit 0 of the compound word marks a tail page in every encoding.
    heads = np.flatnonzero((mapping >> np.uint64(63) == 1) & (mapping & np.uint64(3) == 0)
                           & (words[:, layout.compound // 8] & np.uint64(1) == 0)
                           & (mapcount >= UNMAPPED))
    flags = words[heads, layout.flags // 8]

    def flag(bit):
        return flags >> np.uint64(bit) & np.uint64(1) == 1

    large = flag(layout.head)
    # The fields of the first tail page follow the head. A head in the last
    # slot of an array has none and is torn.
    tailed = heads + 1 < count
    pages = np.ones(heads.size, dtype=np.int64)
    readable = large & tailed
    order = words.reshape(-1)[heads[readable] * words.shape[1] + layout.large_order // 8]
    order = (order & np.uint64(0xff)).astype(np.int64)
    possible = (order > 0) & (order <= MAX_ORDER)
    pages[readable] = np.where(possible, 1 << np.minimum(order, MAX_ORDER), 0)
    pages[large & ~tailed] = 0
    valid = ((pages > 0) & ((heads + first_pfn) % np.maximum(pages, 1) == 0)
             & (heads + pages <= count))
    torn = int(heads.size - valid.sum())
    heads, pages, large, flags = (column[valid] for column in (heads, pages, large, flags))

    mapped = (mapcount[heads] > UNMAPPED).astype(np.int64)
    if large.any():
        starts, sizes = heads[large], pages[large]
        offsets = np.concatenate(([0], np.cumsum(sizes)[:-1]))
        members = np.repeat(starts - offsets, sizes) + np.arange(sizes.sum())
        each = np.add.reduceat((mapcount[members] > UNMAPPED).astype(np.int64), offsets)
        base = starts * ints.shape[1]
        entire = ints.reshape(-1)[base + layout.entire_mapcount // 4] > UNMAPPED
        # CONFIG_NO_PAGE_MAPCOUNT keeps only the folio-wide count. The kernel
        # then reports every page of a mapped folio as mapped in kpagecount.
        anywhere = ints.reshape(-1)[base + layout.large_mapcount // 4] > UNMAPPED
        mapped[large] = np.where(entire | (anywhere & (each == 0)), sizes, each)

    dirty, writeback = flag(layout.dirty), flag(layout.writeback)
    state = np.where(writeback, WRITEBACK, np.where(dirty, DIRTY, CLEAN)).astype(np.int8)
    return merge([Rows(mapping[heads], words[heads, layout.memcg // 8], state, pages, mapped,
                       pages * (dirty & writeback))]), torn


def cached(rows):
    """Split off uncharged pages. Return (page-cache rows, uncharged pages).

    The kernel charges a folio, if only to the root cgroup, before inserting it
    in the page cache. Drivers such as amdgpu set the mapping of private,
    uncharged pages to their device inode.
    """
    charged = rows.charge != 0
    return Rows(*(column[charged] for column in rows)), int(rows.pages[~charged].sum())


class Accumulator:
    """Merge chunk results, keeping pending rows proportional to merged rows."""

    def __init__(self):
        self.parts = []
        self.merged = 0
        self.pending = 0

    def add(self, rows):
        self.parts.append(rows)
        self.pending += rows.pages.size
        if self.pending > self.merged + 4_000_000:
            self.result()

    def result(self):
        rows = merge(self.parts)
        self.parts = [rows]
        self.merged, self.pending = rows.pages.size, 0
        return rows
