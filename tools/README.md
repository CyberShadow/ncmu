# Prepare a memory model

The model builder accepts the specific format-1 snapshot profile it was
written for. It requires exactly 67,498,495 PFN entries and the meminfo
counters used by that capture. General Linux snapshots may require a
different builder.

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
sudo "$ncmu_python/bin/python" -IB tools/cache-census/census.py "$PWD/-/cache-census.json"
sudo "$ncmu_python/bin/python" -IB tools/memory-model/build-model.py ./-/ncmu-snapshot ./-/model-before-census.json.gz
sudo "$ncmu_python/bin/python" -IB tools/merge-cache-census.py ./-/model-before-census.json.gz ./-/cache-census.json ./-/model.json.gz
sudo "$ncmu_python/bin/python" -IB tools/memory-model/model-summary.py ./-/model.json.gz
```

The last three commands can run without `sudo` when the current account
has read access to their inputs. The capture tool supplies
`manifest.json` on completion. For an interrupted capture with no
manifest, pass `--captured-at` with a capture start in
`YYYY-MM-DDTHH:MM:SS[.fraction](Z|±HH:MM)` form. For an older census
with no `captured_at` field, pass `--census-date` with a date
(`YYYY-MM-DD`) or a timestamp in the same form.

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
