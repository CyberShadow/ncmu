# Reference tools for memory models

For a scan of the running system, use [the native collector](../docs/scanning.md).
`ncmu -o FILE` produces a schema v3 snapshot directly. The Python capture,
census and model tools below remain available as a reference and for replaying
older captures. The browser can open the schema v3 models they produce.

The model builder reads the format-1 snapshots produced by
`memory-snapshot/capture.py`. It derives the number of page-frame entries from
the captured memory ranges and checks the length of each page-frame file.
For buddy-free pages, the builder uses the captured cgroup. The native scan
and native replay use the same attribution as for a free page without a
cgroup, since the separate cgroup reading can reflect later reuse.
Models assembled with these tools can contain a `<changed while measuring>`
adjustment for cached files as well as for kernel objects.

Run from the repository root on the capture host. Capture and census need
root access. Model building needs Python 3.10 or later with NumPy. The
census uses the patched drgn package from `cache-census/drgn.nix` and
requires readable live kernel memory and kernel BTF.

The snapshot, census and models contain private host data. Keep them
local, never upload or commit them, and write them under a git-ignored
directory such as `./-/`.

```sh
umask 077
mkdir -p ./-
ncmu_python="$(nix-build --no-out-link --expr '
  let pkgs = import <nixpkgs> {};
  in pkgs.python3.withPackages (ps: [
    ps.numpy
    (pkgs.callPackage ./tools/cache-census/drgn.nix {})
  ])
')"
sudo "$ncmu_python/bin/python" -I tools/memory-snapshot/capture.py "$PWD/-/ncmu-snapshot"
sudo "$ncmu_python/bin/python" -IB tools/cache-census/census.py --folios "$PWD/-/cache-census.json"
sudo "$ncmu_python/bin/python" -IB tools/memory-model/build-model.py ./-/ncmu-snapshot ./-/model-v3-before-census.json.gz
sudo "$ncmu_python/bin/python" -IB tools/merge-cache-census.py ./-/model-v3-before-census.json.gz ./-/cache-census.json ./-/model-v3.json.gz
sudo "$ncmu_python/bin/python" -IB tools/memory-model/model-summary.py ./-/model-v3.json.gz type=Kernel
```

The capture's `--skip-crawl` leaves out the file crawl, which the census
page-cache rows make unnecessary. The builder reads the manifest to learn
that. Each section of the manifest has `/proc/meminfo` and `/proc/vmstat`
readings from before and after it.

The snapshot and census represent filesystem names as byte strings in
the producer's filesystem decoding. The model tools normalize those
names to UTF-8 with surrogateescape when reading the source JSON.

The commands use sudo to read the private root-owned capture and census.
Page tables and thread stacks are attributed to processes from each
`/proc/PID/status`. Other kernel memory has no owning process. Thread stacks
are left out of vmalloc areas, which meminfo counts them in as well. See
[the schema](memory-model/SCHEMA.md#kernel-memory-and-processes).

The builder emits schema-v3 factors and prunes small file, PID and vmalloc-caller values at
1 MiB by default. Change the threshold with `--threshold BYTES`.
Slab cache names survive pruning so the merge can read each cache budget.
The merge needs the census page-cache rows, so run the collector with
`--folios`. For directory-level slab attribution, also pass `--dentries`.
Without it, the merge still uses inode census totals and leaves dentry
attribution unchanged.

Page-cache rows are fitted per unit and cache state. Where the census
counted more pages than the snapshot, the excess comes off the largest row
there and the model records how much. Take the census right after the
snapshot, on a system as quiet as possible: the reductions are estimates,
and they grow with the cache that changed in between.

The census merge uses measured bytes. Directory rankings can prove
bytes whose exact placement is unknown. They appear in an
`<unresolved directory>` row, and the budget beyond measured coverage
appears as `<not identified>`. An over-budget slab superblock part is
skipped as a whole. If the surviving parts exceed a shared snapshot
budget, all parts drawing on that budget are skipped. The merge
continues with independent parts, warns on stderr and records
rejections in the model. Genuine input errors still fail the merge.
The capture tool supplies
`manifest.json` on completion. For an interrupted capture with no
manifest, pass `--captured-at` with a capture start in
`YYYY-MM-DDTHH:MM:SS[.fraction](Z|±HH:MM)` form. For an older census
with no `captured_at` field, pass `--census-date` with a date
(`YYYY-MM-DD`) or a timestamp in the same form.

The summary accepts a top-level name literally, including `file=/` and
`file=/mnt`. For nested paths or a name beginning with `[`, pass a JSON
array of names, for example `'file=["/mnt","documents"]'`. Factor lines
identify the filtered factor and the factors whose full distributions
are shown because their joint with the constraint is unknown.

Run the synthetic model checks with
`python3 -IB tools/model-self-test.py` in the same NumPy environment.

See [the model schema](memory-model/SCHEMA.md) for field definitions.

Replay the stdout summary from a saved census report with standard Python.
The report determines which optional tables appear and supplies the recorded
scan time. The summarizer needs neither drgn nor kernel access.

```sh
python3 -IB tools/cache-census/summarize.py ./-/cache-census.json
```

Run the census VM tests on the configured KVM builder.

```sh
nix build --impure --no-link --print-out-paths \
  -f tools/cache-census/tests.nix {lts,pinnedLatest,latest}.{census,folios}
```

Run the offline tests from `tools/cache-census` with
`python3 -B -m unittest test_folios test_dentry_walk` in the same environment.

Add `--xarray` to include radix-tree node and Btrfs extent-buffer slab
attribution. `--xa-node-budget` bounds inspected nodes across all trees,
including walks that encounter a gap. `--top-xa` bounds the inode list
ranked by node count.

The census always counts validated superblock inodes, including empty
mappings, and groups Btrfs inodes by root ID. The top-level `slabs` section
includes the start and end slabinfo snapshots and attribution against each
sample. Each measured Btrfs root records its inode count and attributed
inode bytes. Filesystems without a custom inode allocator use `inode_cache`.
Unrecognized custom allocators are listed by filesystem and inode count.
A missing or merged cache has null slabinfo counts and coverage.

Add `--dentries` to walk cached child dentries from each superblock root
and report alternate roots separately. `--dentry-budget` bounds inspected
dentries across all superblocks. The report includes the per-superblock
LRU count across NUMA nodes and memory cgroups as a cross-check. The LRU
only tracks reclaimable dentries, so its population differs from the tree.
Directory iteration cursors count toward slab coverage in their own category.
Positive Btrfs dentries use their inode's root ID, and negative dentries
inherit the parent directory's root ID.

`--top-dirs` bounds the number of paths resolved for the directory
leaderboard. Each row counts descendants, excluding the directory itself.
Rows without a mount in the census namespace retain their superblock
identity and report why the path is unavailable.
All observed aliases count as dentries. An inode contributes to the
subtree of the first alias on its kernel alias list, provided the walk
reaches that alias. Directory sizes use available object sizes from the
start snapshot and can omit bytes when a cache size is unavailable.
Nested directory rows overlap.

Add `--folios` to attribute every cached page jointly to its inode, the cgroup
it is charged to and its clean, dirty or writeback state. Inodes with at least
`--folio-min-bytes` of cache are listed. Smaller ones are summed by superblock
and Btrfs root. [The page-cache schema](cache-census/SCHEMA.md) defines the
rows. This option needs NumPy and x86-64.

The page scan runs first, then the inode lists, then the dentry trees. To
compare the census with a snapshot, start it as soon as the snapshot ends.
The snapshot reads `/proc/kpagecgroup` last.

```sh
out="$PWD/-/$(date +%F)-joint"
mkdir -m 700 "$out"
sudo sh -c 'umask 077
  "$1" -I tools/memory-snapshot/capture.py --skip-crawl "$2/ncmu-snapshot" &&
  "$1" -IB tools/cache-census/census.py --folios --xarray --dentries \
    "$2/cache-census.json" >"$2/census-summary.txt"
  chown -R "$SUDO_UID:$SUDO_GID" "$2"' sh "$ncmu_python/bin/python" "$out"
```

The VMs check these rows with files cached by separate systemd services,
including one file shared by two services and one service that has exited.
A suspended device-mapper target holds pages under writeback. The totals must
agree with meminfo.

The VMs check exact directory subtree counts, including cached misses,
on ext4, Btrfs and a separately mounted Btrfs subvolume. They also check
the cursor in a partially read ramfs directory and the summary's escaped
display of an ext4 directory name containing a non-UTF-8 byte.

The VMs check exact node geometry with dense and sparse files on
`huge=never` tmpfs. For shadows, the fixture faults a private mapping of a
synced ext4 file, reclaims the pages with `MADV_PAGEOUT`, and verifies
zero residency with `mincore` before checking that the mapping retains
value entries and nodes. Node and value counts depend on folio size.
