# Census page-cache rows

`census.py --folios` adds a top-level `folios` object. It joins three facts
about every page in the page cache: the inode that owns it, the cgroup it is
charged to, and whether it is clean, dirty or under writeback. The other
sections of the report are unchanged.

Counts are in base pages. Multiply by the report's top-level `page_size`.

```jsonc
"folios": {
  "started_at": "…", "finished_at": "…",   // UTC. The page scan only.
  "scan_seconds": 21.3,
  "meminfo_bytes": [{…}, {…}],             // Before and after the scan.
  "pfns": 67000000, "pfns_scanned": 67000000,
  "min_bytes": 1048576,                    // --folio-min-bytes
  "states": ["clean", "dirty", "writeback"],
  "cgroups": {"1": "/", "4711": "/system.slice/foo.service"},
  "pages": 12345,                          // Sum of every row below.
  "totals": [[4711, 0, 10, 90], …],
  "inodes": [{
    "superblock": 25, "inode": 270, "generation": 7, "btrfs_root": 817,
    "kind": "disk", "path": "/a/b", "path_status": "resolved",
    "pages": 100, "nrpages": 100,
    "rows": [[4711, 0, 10, 90]]
  }],
  "small": [{
    "superblock": 25, "btrfs_root": 817, "kind": "disk", "shmem_origin": null,
    "inodes": 5000, "pages": 9000, "nrpages": 9003, "rows": [[4711, 0, 0, 9000]]
  }],
  "unmatched": {"mappings": 2, "pages": 3, "rows": [[4711, 0, 0, 3]]},
  // Diagnostics
  "dirty_and_writeback_pages": 0, "recovered_inodes": 0, "offline_pages": 0,
  "uncharged_pages": 0, "slab_objexts_pages": 0, "kmem_pages": 0, "charge_words": 900,
  "charge_type": "obj_cgroup"
}
```

## Rows

Each row is `[cgroup, state, mapped, unmapped]`.

- `cgroup` is the cgroup directory's inode number. It equals the value in
  `/proc/kpagecgroup` and the `inode` field of the snapshot's `cgroups`
  records. As in `kpagecgroup`, a charge to a removed cgroup counts for its
  nearest online ancestor (`offline_pages`). `null` means that the charge
  could not be read.
- `state` indexes `states`. A page that is both dirty and under writeback
  counts as writeback. `dirty_and_writeback_pages` gives their number, to
  compare with `Dirty` in meminfo, which includes them.
- `mapped` and `unmapped` split the pages by whether any process maps them,
  with the meaning of a nonzero or zero `/proc/kpagecount`. A model that
  takes mapped pages from the snapshot should use only `unmapped`.

A `(cgroup, state)` pair occurs at most once in each `rows` list.

## Groups

`inodes`, `small` and `unmatched` do not overlap, and their rows add up to
`totals`.

- `inodes` lists every inode with at least `min_bytes` of cache, largest
  first. `superblock` indexes the report's `superblocks`. `kind`,
  `btrfs_root`, `shmem_origin`, `path_status` and `path` have the same meaning
  as in `top_inodes`. An inode number is unique only with its superblock and
  Btrfs root.
- `small` sums all other inodes by superblock, Btrfs root, kind and shmem
  origin.
- `unmatched` holds mappings that no longer belong to a known inode, for
  example after a file was deleted during the census.

Btrfs metadata has the kind `btrfs_metadata` and no root. Linux 6.18 and later
charge it to the root cgroup. Earlier versions charge the cgroup that read or
allocated the block.

Tmpfs, shared memory and ramfs pages usually carry the dirty flag because they
have no backing file. Meminfo `Dirty` excludes them. Treat the state of the
kinds `shmem` and `internal_shmem` as not applicable.

## Method and limits

The scan copies the kernel's `struct page` array from `/proc/kcore` and groups
the folios by their `mapping` pointer. The inode walk follows and gives each
mapping its inode. Reading the array in order took 5 seconds on a
256 GiB host, whereas an XArray walk would make one random read per folio.

- The scan is close to a point in time but not atomic. `pages` comes from the
  scan. `nrpages` is the inode's own count, read up to a few minutes later. A
  large difference shows that the file's cache changed in between.
- If the kernel frees an inode after the scan and reuses its memory for another
  inode before the walk, the new inode receives the old pages.
- Folios that the kernel splits while they are being copied are skipped and
  counted in `gaps` as `folio_scan.torn`.
- Pages without a charge are excluded and counted in `uncharged_pages`. The
  kernel charges every page-cache folio, if only to the root cgroup. Drivers
  also set `mapping` on their own pages: amdgpu points its buffers at the DRM
  device inode.
- Swap cache, anonymous memory and hugetlbfs pages are excluded. Meminfo
  `Cached + Buffers` covers the same pages as this scan.
- State belongs to a whole folio. One dirty byte marks all pages of a large
  folio dirty, as in meminfo.
