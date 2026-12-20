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

Run the census VM tests on the configured KVM builder.

```sh
nix build --impure --no-link --print-out-paths \
  -f tools/cache-census/tests.nix lts pinnedLatest latest
```

Add `--xarray` to include radix-tree node and Btrfs extent-buffer slab
attribution. `--xa-node-budget` bounds inspected nodes across all trees,
including walks that encounter a gap. `--top-xa` bounds the inode list
ranked by node count. The JSON includes start and end slabinfo snapshots;
a missing or merged cache has null counts and no coverage fraction.

The VMs check exact node geometry with dense and sparse files on
`huge=never` tmpfs. For shadows, the fixture faults a private mapping of a
synced ext4 file, reclaims the pages with `MADV_PAGEOUT`, and checks that
the mapping retains value entries and nodes after its resident pages reach
zero. Node and value counts depend on folio size.
