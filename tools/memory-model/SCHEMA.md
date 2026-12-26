# Memory model schema v3

The model is a gzip-compressed JSON object. The test fixture uses the same
JSON without gzip. The text encoding escapes literal percent signs as
`%25` and invalid UTF-8 bytes 0x80–0xFF as uppercase `%HH`. Decode these
escapes in a single pass so `%25FF` means the literal text `%FF`.

## Object layout

- `schema_version` is the integer 3. `captured_at` is a zoned ISO-8601
  timestamp. `provenance` is an array of source notes.
- `dimensions` is an array of objects with `id`, `label` and `hierarchies`.
  The six dimension IDs are `type`, `location`, `unit`, `process`, `file`
  and `state`. The process dimension has two hierarchies, `process` and
  `program`. Every other dimension has one hierarchy with its dimension ID.
- `blocks` is an array of objects with a `source` string, `totals`
  `[fair, represented]` in bytes and a `factors` array. The snapshot
  builder uses the source names `Measured`, `Unmapped disk cache`, `Slab`,
  `vmalloc` and `Logical swap`.
- Each factor has `dimensions` and a parallel `columns` array containing
  one integer array per dimension. The same row index addresses every
  column and the `fair` and `represented` byte arrays. Within one factor,
  each tuple of dimension column values occurs at most once. Each dimension appears
  in exactly one factor per block. Every factor sums to its block totals
  independently in both accountings. All byte counts are nonnegative
  integers. The location column determines the RAM and logical swap totals.
  The builder checks both against the snapshot budgets.
- A factor covering all six dimensions, or exactly `type` and `file` in
  either order, can have a `reduced` array parallel to `fair`: the bytes
  taken off each row because its source measured more than the block has
  room for. A row's measured size is its size plus this value. A row can be
  reduced to zero. `reduced` is separate from the accounting totals.
  The sum of all `reduced` values across the model is at most 2^63 - 1.
  See [lowered rows](#lowered-rows) and [page cache](#page-cache).
- `processes` is keyed by decimal PID. Records contain `program`, `comm`,
  `ppid`, `uid`, `unit`, `rss_bytes` and `swap_ref_bytes`. These counts
  describe captured references. Each reference column sums to at most 2^63 - 1.
- `diagnostics` is opaque to the D loader. It holds the builder's
  `files`, `resident_vmas`, `groups` and other capture diagnostics.

Each hierarchy has an `id`, a display `label`, a keyboard `key` and a
`direct_label` for the child containing facts exactly at a split constraint.
Node indices address the parallel `parent` and `name` arrays. Node 0 has
parent −1 and an empty name. Every other parent precedes its child and
siblings have unique names. `role` is a node-indexed array of nulls or the
strings `outside`, `remainder` and `pruned`. Missing trailing entries also
mean null. A pruned node has a positive integer in `count`, keyed by its
decimal node index. Outside values indicate that the dimension does not
apply. Remainder values indicate that part of the attribution is unknown.

`leaf` maps column values to nodes. An omitted or null array means the
column directly stores node indices.
The process and program leaf arrays cover the same column domain, and
they may map several column values to the same hierarchy node. A pruned
PID column value represents a pair of parents in the process and program
hierarchies. Each hierarchy maps that value to its own per-parent
`<N smaller PIDs>` node. The display label, role and count live on that
node. Internal PIDs can own facts and stay unpruned. Both PID
hierarchies require explicit leaf maps. At each ordinary column value
both maps must name the same decimal PID. Its node name must be the
corresponding `processes` record's `program` followed by ` (PID)`.
Each ordinary PID represented in the column has exactly one value.
Only a pruned bucket may receive more than one column value in either
hierarchy. Pruned values pair with pruned values, with counts and
labels local to each hierarchy. Outside and remainder values pair by
role and name. Report mismatches at the offending leaf-map entry.

Any hierarchy can have a `notes` map from decimal node indices to text
explaining that node. The details panel shows it on rows standing for the
node, in place of the generic explanation of the node's role.

The Type hierarchy can have a `hints` map from decimal node indices to
ordered continuation hierarchy IDs and a `kernel` map from decimal node
indices to kernel terminology. Hints apply after Type is exhausted.

## Grouping

A block with one factor measures the joint distribution of its dimensions.
A block with multiple factors gives separate distributions over the same
byte total. The first discriminating factor claims each block along a path.

To split a node by a hierarchy, use the level immediately below its
constraint in that hierarchy:

1. For an unclaimed block, examine all rows of the requested dimension's
   factor. For a block already claimed by that factor, use its retained
   rows. Group by the ancestor at the requested level. Rows exactly at
   the constraint go to a child with the hierarchy's `direct_label`.
   If an unclaimed block produces a single group, it stays unclaimed.
   Otherwise each child retains the factor and just that group's rows.
2. For a block claimed by another factor, examine all rows in the
   requested dimension's factor. If they share a single ancestor at the
   requested level, route the block's entire retained mass there. If
   they do not, route it to a remainder child named `<not attributed>`
   under the current constraint. That child exhausts the dimension.

Both accountings partition exactly at each split. Composition follows
the same rules at the current node, with unresolved composition in the
hatched unknown slot. A split can change the claim and therefore the
composition. Sum hidden children directly for the `+N more` row.

The total is physical RAM, including the zswap pool, plus logical swap.
The logical swap rows use Swap location children to distinguish
compressed and on-device backing. The browser splits the root by Location
first. Where that split ends, RAM continues by Type and Swap placements
continue by Unit, the dimension measured jointly with the placement.

The D reader limits gzip models to 256 MiB of decompressed JSON, 128
levels of JSON nesting, 16 million retained JSON tokens, and 1 million
object keys across currently open objects in skipped supporting data. The retained tokens use at most
about 610 MiB before allocator overhead on x86-64. The reader also needs
memory for the decompressed text, validation, and the model it builds.

## Lowered rows

For each node the browser gathers the rows with a nonzero `reduced` that it
has. It has such a row if its constraints on the dimensions of the row's
factor admit the row's values, and it has the block for that factor:

- A node with bytes of the block has it if its part of the block is unclaimed
  or claimed by that factor. A `<not attributed>` child of a split by another
  dimension keeps the claim and with it the rows.
- A node without bytes of the block has it if each of its constraints on a
  dimension outside the row's factor admits every deciding row of the block's
  factor for that dimension. The deciding rows are those that hold bytes, or,
  in a block whose totals are zero, all rows of that factor. An empty
  companion factor supplies no value for a constrained dimension.

What such a row lowered depends on its factor. A row of a factor of all
dimensions comes from the list of cached files, which sizes files and the
types below a top-level type. A row of a `type` and `file` factor is of an
object cache: the size of each type is the cache's own, whatever was taken off
its rows, so only sizes by File were lowered. A node is constrained by File if
a split by File led to it: it stands for a node below the File root, or it is
the `<direct>` or `<not attributed>` child of such a split, also at the root.

A split lists a `<changed while measuring>` row after the node's children if
the node has rows that it shows:

- A split by File shows all of them.
- A split by Type below a top-level type shows those of factors of all
  dimensions, and those of `type` and `file` factors only under a node
  constrained by File.
- Other splits show none.

The row holds no bytes, is not one of the children and has no splits of its
own. It is shown whenever its parent is open and is never counted in
`+N more`. Its panel sums the reductions it shows by File node, the largest
first and those of one size by path, and tells nodes of one name apart by their
path within the filesystem. A row
constrained by File states in its panel how much its size was lowered, and
its measured size, from all the lowered rows it has. So does a row
constrained by a Type below the top level, from those of factors of all
dimensions. Other rows take their sizes from totals that no reduction
changes.

## RAM budgets

The physical page scan (`kpageflags`, `kpagecount` and `kpagecgroup`) is
the inventory of record for the classes it tells apart: free, anonymous,
cached, in-memory file and swap-cache pages. Their sizes are the scan's,
and a file page that no process mapped at the scan is unmapped, whatever
pagemap saw of it earlier. Kernel memory and the zswap pool take their
`/proc/meminfo` totals, from the reading taken nearest the scan. Older
captures only have the reading made at their start. What those leave of
total RAM is the `Unexplained` row. Nothing is scaled to close a gap
between the two sources.

The pagemap walk takes minutes, so the scan and a meminfo reading can
disagree widely. The details panel states meminfo's figure on each scanned
category. `diagnostics.scan_vs_meminfo` records both, and
`diagnostics.meminfo_read_at` the time of the reading.

## Kernel memory and processes

The snapshot builder gives two kinds of kernel memory to processes.
Page tables come from `VmPTE` (plus `VmPMD` where present) in
`/proc/PID/status`. Thread stacks are the `Threads` count times the 16 KiB
x86-64 kernel stack size, since `status` and `smaps` report no per-process
stack size. A process's bytes count against the nearest enclosing cgroup
with a `memory.stat`. Each cgroup's existing page-table and stack budget is
split among its processes, scaled down where their claims exceed it, and
the rest goes to `<unknown>`. Type and Unit totals do not change.

Each RAM byte lands in one category. x86-64 thread stacks are vmalloc
pages, so meminfo counts them in both `VmallocUsed` and `KernelStack`. The
builder keeps `KernelStack` as Thread stacks and takes it out of the vmalloc
budget. The vmallocinfo areas of the `copy_process` callers are stacks:
what they hold beyond `KernelStack` is the kernel's cache of exited threads'
stacks, shown as `cached thread stacks` under vmalloc areas. The other
vmallocinfo callers, such as BPF programs and maps, module text and driver
buffers, are not counted by another meminfo counter.

All other kernel memory (slab, vmalloc, per-CPU data, secondary page
tables, GPU memory and huge pages) takes the Process value
`<not owned by a process>`, with role `outside` and a note saying why.
`<none>` remains the value for memory outside the kernel that no process
uses, and `<unknown>` and `<not attributed>` mean an owner was not
identified.

## Census enrichment

The census merge takes page-cache rows from the census `folios` section,
which `census.py --folios` writes, and directory and inode slab bytes from
its dentry and inode counts. The measured bytes enter both accountings
unchanged.

### Page cache

The snapshot's pagemap join already covers mapped pages, so only the
`unmapped` column of each census row is used. The census cgroup inode
numbers become units through the paths the census records, which must
match cgroups of the snapshot.

The census rows are fitted by cell: disk cache or in-memory files, one
unit and one cache state. Its budget is the snapshot's count of unmapped
pages there. A cell with fewer census bytes keeps its rows as measured, and
the rest of its budget becomes a remainder.

The census is read after the page scan, and the cache can grow in between.
A cell with more census bytes than its budget has the excess taken off its
largest row, so that it sums to the budget exactly. If the excess is larger
than that row, the row is reduced to zero and the rest comes off the next
largest. Equal rows are taken in file name, then type order. No other row
changes. Which row grew is not known, so the reduction is an estimate: the
factor's `reduced` column keeps it, and `diagnostics.census_reductions`
lists each such cell's budget, census sum and excess. A cgroup or cache
state the snapshot never counted has a budget of zero, so all its rows are
reduced to zero and its unit or state node holds no bytes.

Census rows and remainders are joint facts, so the unmapped disk cache
block has a single factor after the merge. Unmapped in-memory files in the
`Measured` block are replaced in the same way. Remainders have the File
value `<not identified>`, and those of the disk cache also have the Type
`Cached files` > `<not identified>`, because they can hold file data or
Btrfs metadata. Inodes below the census size threshold are grouped by
superblock and Btrfs root as `<N smaller files>`.

Every census filesystem appears once under File. The builder records the
device, inode and path of each mapped file in `diagnostics.mapped_paths`
and the device of each mount it names in `diagnostics.mapped_devices`.
The merge uses them to move mapped files under their filesystem's name. A
mapped file shares the node of a census inode with the same superblock,
inode number and file name. Otherwise its namespace path is reversed
through the census mounts, and a path that cannot be reversed goes under
`<unresolved path>`. Filesystems unknown to the census keep their names.
The merged model drops both records.

### Slab

The merge replaces the dentry and inode cache rows in the slab type/file
factor. Each remaining budget is recorded under a `<not identified>`
remainder in its own accounting. Filesystem-relative directory paths
account for mount roots. Directory rows subtract their nearest reported
descendants before consuming their superblock budget. A budget violation
rejects the affected census part as described below.

## Field types

All listed fields are required unless marked optional. JSON null is valid
only where explicitly listed. Objects reject extra fields except inside
`diagnostics`. Byte counts and indices are JSON integers. Integer-looking
floating-point numbers and booleans are invalid for these fields.

| Object | Field | Type |
|---|---|---|
| Model | `schema_version` | Integer, exactly 3 |
| | `captured_at` | String, ISO-8601 timestamp with seconds and a zone |
| | `provenance` | Array of strings |
| | `dimensions` | Array containing the six dimension objects |
| | `blocks` | Array of block objects |
| | `processes` | Object keyed by canonical positive decimal PID |
| | `diagnostics` | Optional object with arbitrary JSON contents |
| Dimension | `id`, `label` | Strings |
| | `hierarchies` | Array of hierarchy objects, in the order specified above |
| Hierarchy | `id`, `label`, `key`, `direct_label` | Strings |
| | `parent` | Array of integers |
| | `name` | Array of strings |
| | `role` | Optional array of role strings or null entries |
| | `count` | Optional object mapping decimal node IDs to positive integers |
| | `leaf` | Optional array of node IDs, or null |
| | `notes` | Optional object mapping decimal node IDs to strings |
| Type hierarchy only | `hints` | Optional object mapping decimal node IDs to arrays of known hierarchy IDs |
| | `kernel` | Optional object mapping decimal node IDs to strings |
| Block | `source` | String |
| | `totals` | Array of two nonnegative integer byte counts |
| | `factors` | Array of factor objects |
| Factor | `dimensions` | Nonempty array of dimension ID strings |
| | `columns` | Array of integer arrays |
| | `fair`, `represented` | Arrays of nonnegative integer byte counts |
| | `reduced` | Optional array of nonnegative integer byte counts |
| Process | `program`, `comm`, `unit` | Strings |
| | `ppid` | Nonnegative integer, with zero used when unknown |
| | `uid` | Nonnegative integer or null when unavailable |
| | `rss_bytes`, `swap_ref_bytes` | Nonnegative integers |

A zero-total block still declares all dimensions and can have zero rows in
each factor. A factor can only have zero rows when both block totals are
zero. A row can have zero bytes in one or both accountings. Ignore rows
with zero bytes in both accountings and skip zero-total blocks for
grouping, composition and claims. Rows with bytes in just one
accounting participate in grouping so that the two accountings share
paths.

Node 0 has a null role. Node ID object keys are canonical decimal
strings. Producers distinguish captured text, generated names and
decorated captured text with a disambiguating suffix as three kinds of
path component. Display names derive from those identities. A generated
kind carries its role and count and is ineligible for pruning.
Captured and decorated leaves are eligible where the dimension allows
pruning. Producers reject distinct identities with equal display names
under one parent. Loaded trees have only display names. An existing
node can be explicitly referenced by its unique display path, but a
new identity cannot reuse a loaded sibling with the same name.
A loader must preserve exact name identity while decoding text.
When displaying an invalid UTF-8 byte, use its uppercase `%HH` escape.
A literal percent in decoded text is displayed as a percent sign.

The snapshot builder preserves every slab cache Type value during
pruning because census refinement needs the cache's byte budget.

## Location and split termination

The Location hierarchy uses identity column values. The empty root has
a mandatory `RAM` child, including when its byte total is zero, and an
optional `Swap` child. These are the only top-level locations and both
have null roles. `RAM` is terminal. `Swap` may have the terminal children
`Compressed in RAM`, `On swap device` and `<not attributed>`. The last
has a remainder role. The other placement nodes have null roles.
Location column values point to `RAM` or to a Swap placement child.

A direct child exhausts its hierarchy because its constraint is exact.
A node whose only child would be its direct child is exhausted as well,
since that level would only repeat it.
A terminal node also exhausts its hierarchy, even if it is a pruned
bucket covering several column values. There is no direct child under a
terminal node. A hierarchy also exhausts a constraint whose subtree
covers at most one column value. When a constraint pins a single underlying
column value, all hierarchies sharing that dimension are exhausted.
An alternate hierarchy can still split a terminal bucket that contains
several column values unless another constraint exhausts it. A common
group supplied by a different factor takes the direct child if all
contributing rows are exactly at the constraint. Direct and unresolved
children are distinct from captured children even if their labels
match. A duplicate display name under the same parent is an error.

## Wire text and census input profile

Snapshot and census JSON source strings carrying filesystem names
represent byte strings in the producer's filesystem decoding. On
read, recover those bytes with UTF-8 and surrogateescape, then decode
them with UTF-8 and surrogateescape before comparing names, identities
or path prefixes. This also applies to recorded mount points and roots.
This source step is distinct from model-wire decoding.

For a mapped file absent from the crawl, compare its raw smaps name
with the decoded mount point rendered as smaps would print it:
a newline becomes `\012`, and backslashes stay literal. Match at a
path-component boundary. File hierarchy names below that mount retain
the smaps spelling because `\012` there could represent either a
newline or the literal characters.

JSON input uses UTF-8. Unicode characters may appear literally or as
JSON escapes, which represent the same characters. The percent codec
applies after JSON decoding to every string and object key, including
those in diagnostics.

To encode bytes, decode valid UTF-8 sequences to their Unicode
characters. Encode a literal percent as `%25` and each byte that cannot
be decoded as UTF-8 as uppercase `%HH` in the range 0x80–0xFF. Leave
other characters unchanged. Decode percent escapes only once. Reject
invalid escapes and any percent-encoded byte sequence that would be
valid UTF-8, such as `%C3%A9` for `é`. Reject duplicate JSON keys after
decoding. These failures name the offending JSON path. Literal text
`%FF` is stored as `%25FF` and remains distinct from byte 0xFF, stored
as `%FF`.

The census merger accepts builder-shaped models with these sources and
ordered factors. Type and File must use identity column values.

| Source | Factor A dimensions | Factor B dimensions |
|---|---|---|
| Measured | type, location, unit, process, file, state | |
| Unmapped disk cache | location, unit, process, state | type, file |
| Slab | location, unit, process, state | type, file |
| vmalloc | location, unit, process, state, file | type |
| Logical swap | type, process, file, state | location, unit |

Each census superblock is named `device — mount (type)`, using the
kernel's superblock ID as the device and the shortest mount point, e.g.
`nvme1n1p2 — / (btrfs)`. The device is left out where the ID repeats the
filesystem type, and an unmounted superblock reads `not mounted (type)`.
Superblocks sharing a name get their device number appended. The name's
File node carries a note with the superblock index, device number and
mount points. Paths below it are relative to the filesystem root.

To reverse a reported namespace path, match raw mount-point prefixes
at component boundaries before checking path syntax. Only the first
recorded mount for each distinct root supplies a candidate, including
when that mount is noncanonical. A candidate appends the remaining
components to the mount's superblock root. Discard a candidate if a
nearer recorded root would have stopped the upward walk earlier or
the walk would need more than 4,096 visits to reach the mount root.

A candidate through a noncanonical mount is unplaceable. A path is
exact when there is one placeable candidate and no unplaceable one.
Otherwise retain it as unresolved. Provenance names noncanonical mounts.
Raise an error only if the path matches no recorded mount-point
prefix. When at least one recorded prefix matches but all candidates
are eliminated, keep the path unresolved and record it in provenance.
This includes a later alias with no surviving inverse, a nearer root
that blocks every matching candidate, and exhaustion of the 4,096-visit
limit for every candidate. Mounts and ancestry can change during the
live walk, so a recorded prefix does not guarantee an invertible path.
Keep repeated exact rankings unplaced and record them in provenance.

Directory rankings are inclusive counts of descendants, excluding the
ranked directory itself. For every exact directory, subtract its
nearest exact descendants and put the result on its directory node.
A negative exclusive count rejects the affected slab cache part.
Valid exact rows contribute
`E` bytes independently of where unplaced rankings lie.

Compute the lower bound `LB` on covered bytes by combining the exact
rankings with each unplaced ranking individually. For one candidate
path, replace the exact subtree's coverage with the larger of that
coverage and the ranking, then propagate increases through enclosing
exact ancestors. Use the smallest union over an unplaced ranking's
possible locations. A demoted duplicate keeps its known location.
An unplaceable candidate also keeps its coordinate if the root and
suffix determine one. Include a location-free alternative if any
candidate's coordinate is unknown or none survive. A location-free
alternative proves at least the larger of the ranking's own size and
`E`. Take the maximum of these bounds and `E`. If `LB` exceeds
the superblock's measured budget `B`, reject that slab cache part.
For an accepted part, the `<unresolved directory>` row holds
`LB − E` and the `<not identified>` row holds `B − LB`.

A slab part is one cache on one superblock. It includes all exact
directory rows, the unresolved directory row and the census remainder.
Dentry and inode-cache parts are independent. A count or byte budget
failure in one excludes all its rows and leaves the other cache eligible.

After local checks, compare the sum of all surviving parts of each named
slab cache to both accountings. If either is exceeded, reject every part
drawing on that cache. The result is independent of report order. A
rejection emits no census rows. Its unused allocation remains in the
snapshot-level `<not identified>` remainder. Accepted measurements retain
their bytes.

Each rejected slab part is listed in
`diagnostics.census_rejections` and warned on stderr with the part,
budget, census sum, excess, units and reason
`census inconsistent with snapshot`. Shared-budget rejections also record
the limiting accounting and every exceeded accounting. The provenance
records the rejection count. Genuine input errors such as a path matching
no recorded mount point still fail the merge.

A missing object size leaves that cache's directory bytes unplaced and
is recorded in provenance. Other caches can still be placed. An already
measured inode aggregate remains usable. Any unused snapshot cache budget
stays under `<not identified>`.
