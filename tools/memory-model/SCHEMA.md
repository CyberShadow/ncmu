# ncmu memory model v2

The model is gzip-compressed JSON. All tree sizes and composition values
are integer bytes. The capture input is read-only. Keep the output local
because it contains host paths, unit names and process metadata.

```sh
python3 -I tools/memory-model/build-model.py /path/to/ncmu-snapshot output/model.json.gz
python3 -I tools/memory-model/model-summary.py output/model.json.gz ram type Kernel --depth 2
```

The builder uses NumPy and supports the specified interrupted format 1
capture with 4 KiB pages and little-endian records. The inspector uses
only the standard library. The default pruning threshold is 1 MiB,
configurable with `--threshold`.

## Model metadata

- `schema_version` is the integer `2`.
- `captured_at` is the ISO-8601 start timestamp of the snapshot with an
  explicit timezone. The builder reads `manifest.json`'s `start` field.
  An interrupted capture can lack the manifest, in which case the builder
  requires `--captured-at`.
- `provenance` is an array of strings, initially empty. The merge appends
  `Cache split scaled from <census date> census` with the date from the
  census's `captured_at` field. For older census files missing the
  timestamp, the merge requires `--census-date`. Both accept a date
  (`YYYY-MM-DD`) or a timestamp in the format below.

Timestamps use `YYYY-MM-DDTHH:MM:SS[.fraction](Z|±HH:MM)`. Seconds and
the timezone are required. The optional fraction uses a decimal point
followed by one or more digits. Calendar and clock values must be valid.

The merge replaces the disk-cache breakdown in `ram/type` and
`ram/files`, fitting the census to the snapshot cache budget in integer
bytes. The replacement includes `Btrfs metadata` and `Unresolved cache`
composition types when those categories have bytes after fitting. The
Units tree still reflects the snapshot's cgroup charges. The merge
rejects partial cache removal from a pruned row because the remaining
sibling count cannot be reconstructed.

## Tree shape

Model files contain only valid Unicode. The builder and census merge
process the original captured text, including non-UTF-8 bytes preserved
with Python's surrogateescape. On write, both tools encode every string
and object key. Each non-UTF-8 byte becomes an uppercase `%HH` escape,
and a literal `%` becomes `%25`. Distinct names stay distinct, and the
same text has the same spelling in snapshot and census rows. Alias
selection compares the original paths, shortest first and then
lexically. The merge decodes model text on read. Display tools use the
encoded names as written.

`trees[perspective][axis]` supplies a root. Perspectives are `ram`,
`swap` and `dirty`. Each has `type`, `units`, `files`,
`processes_program_fair` and `processes_ppid_fair`. RAM adds
`processes_{program,ppid}_{represented,exclusive}`.

Process rows are named `<program> (<pid>)`. The program grouping key is
the same program name. The builder reads the first NUL-separated field
of the captured cmdline and takes its basename. For a title of the form
`program: details`, it uses the prefix before the first `: ` if that
prefix contains no slash, so per-session sshd titles group under
`sshd`. A relative path with `: ` in its first component has the
same form as a title and is interpreted as one. Login shell names
retain their leading dash. A missing cmdline or empty basename falls
back to the captured comm, as for kernel threads.

- `name` is the row label. Select a row by its path of names from the root.
- A census filesystem row is an immediate child of the merged
  `Cached files` branch in `ram/type` and `ram/files`. It includes
  `filesystem` (type string such as `btrfs`), `device` (major:minor
  string), and `mount` (mount path string or JSON null if no mount
  was identified).
- `bytes` is the size and `types` maps type names to composition bytes.
  Byte counts are nonnegative integers, and the sum of the composition equals the size.
  When a node has children, their sizes and per-type values sum to the
  parent's corresponding totals, and sibling names are unique.
  A node with both local and descendant charges gives its local charges
  a `<direct attribution>` child.
- `rss_bytes` on resident process nodes counts eligible mapping references
  before fitting to the RAM budget. In swap and dirty process trees it
  counts swap or dirty mapping references. These totals overlap across
  processes. Values are nonnegative integers and omitted when zero. Use these as secondary
  values with separate bar semantics.
- `role` is optional. Its absence means an ordinary row.
  - `remainder` denotes bytes within the axis whose attribution is
    unresolved, such as a missing process, cgroup or path. The merge uses
    it on `Inode only` and `Smaller files · paths unresolved`.
  - `outside` denotes memory outside the axis, such as
    `<not used by any process>` or `<not file memory>`.
  - `pruned` denotes a sum of small siblings and carries a positive
    integer `count` of the immediate siblings aggregated. Its display
    name is `<N more under X>`. The root is at depth 0. At parent
    depths 3 through 17, the builder considers children in descending
    byte order, breaking ties by name. It prunes an observed child if
    its size is below the threshold or 160 children have already been
    retained. The same rules apply to generated categories. At parent
    depth 18 and deeper, every child eligible for pruning is pruned.
    The builder explicitly exempts special generated rows such as
    `<direct charges>`, `<own mappings>` and the remainder rows.
    Exempt children count toward the 160-row limit when encountered.
    The builder appends direct-attribution and pruned summary rows
    after traversal.
- RAM and swap roots can be shown together in a stacked summary. Their
  process trees share ancestry and PID labels. Their type trees classify
  different quantities. An exact cross-perspective pivot is unavailable.

The tools track generated rows separately from observed rows during
construction. A generated angle-bracket row must carry a role or use an
allowlisted ordinary label. An observed name such as `<notes>` is an
ordinary name. The model stores row semantics in `role` and omits the
construction markers. The allowlisted ordinary labels are
`<own mappings>`, `<direct charges>`, `<direct attribution>`,
`<root cgroup>`, `<device N:N>`, `<deleted, still open>`,
`<block device buffers>`, and `<inode N>`, where `N` denotes a decimal
number.

## Supporting data

`files["dev:inode"]` indexes files whose RAM rows meet the threshold. It
provides a `path` in the builder's snapshot tree. The merge leaves this
index as captured, so an indexed path may be absent from the merged
`ram/files` tree. It also provides cachestat counters in base pages when
available, mapped charge bytes by cgroup, mapped fair-share bytes by PID
and open FDs matched by observed path. A file can have cached bytes with no
mapping or FD evidence. FD paths are weaker identity evidence than the
VMA device and inode. `processes[pid]` holds the program, comm, parent,
user and observed cgroup. `groups[path]` holds the cgroup inode and
original controller observations. `resident_vmas["pid:start_hex"]` holds
the original numeric smaps observations in bytes and the VMA device,
inode and file offset for sufficiently large observed resident mappings.
`diagnostics` holds the physical and
process measurements before budget fitting, global counters, unit and
file coverage, and build timings.

## Attribution and uncertainty

- RAM uses MemTotal plus the zone-present gap as the root, with the gap
  shown under Reserved at boot. Meminfo establishes category budgets.
  The swap cache estimate subtracts mapped anonymous swap-cache pages
  observed in the later flags/count arrays to reduce overlap with
  AnonPages. Slabinfo supplies cache names. The physical flag classifier
  is reported separately from the reconciled tree. Free combines MemFree (buddy pages on this kernel) with the PCP
  list count from zoneinfo. Kernel subcategories are estimates from separate
  counters that may overlap driver allocations. Vmalloc caller rows come
  from entries with a `pages=` field. The model also retains tmpfs
  statvfs and driver memory counters alongside the trees.
- RAM process fair share divides a page by the larger of captured
  mappings and later kpagecount. The observed denominator floor avoids
  overcounting under churn. Later zero counts, compound averages, and
  late PFN reuse limit accuracy. Represented ownership goes to the
  lowest PID whose observed cgroup matches the later charge, or the
  lowest mapping PID otherwise. Exclusive uses denominator one.
  Processes with no matching budget appear in the remainder. RSS is
  unsplit. Type budgets can cap a process attribution group
  proportionally and are tracked in diagnostics.
- Units partition PFN charges across captured cgroup inodes, with
  separate root and missing-ID rows. Anonymous rows use represented PFNs
  inside the charged cgroup. Kernel and zswap use inclusive cgroup
  counters minus immediate children's counters, then fit positive direct
  charges to the global component totals. Below-zero direct values are
  reported as timing discrepancies.
- File trees join observed VMA and crawled identities by encoded device
  and inode, deduplicate crawl rows, and group Btrfs mounts by mountinfo
  source, including subvolume device IDs resolved by the containing
  host mount path on crawl records. For each file/type they use the larger of crawled cache and
  distinct mapped PFNs, since their overlap is unknown. A distinct PFN
  can be attributed to only the first eligible observed file identity.
  Path-level amounts are estimates. Unmapped cache supplies no file
  identity or exact file-to-unit pivot. Filesystem metadata and missed
  files both contribute to the path remainder.
- Swap counts logical bytes. Swap type/offset pairs are deduplicated
  for the process view and split among captured references. Reserved
  type 31 PTE markers are excluded. Global
  Zswapped supplies the compressed/device split. There is no per-slot
  zswap residency table, and tmpfs eviction counters do not identify
  live swap entries. The unit split uses local cgroup logical zswap and
  swap charges subject to the global budgets.
- Dirty uses the global Dirty + Writeback budget. Physical evidence uses
  a union of DIRTY and WRITEBACK flags on identified file-cache pages.
  File evidence uses the larger of mapped dirty PFNs and later cachestat
  Dirty + Writeback. The latter can include a folio in both states.
  Measurements across collection times can exceed the budget. The
  model caps overages proportionally and records raw coverage. Tree
  labels describe an estimate at capture time, with no age or writer
  identity.
