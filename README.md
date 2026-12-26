# ncmu

ncmu is an interactive terminal browser for Linux memory usage. It scans
the running system, or opens a saved snapshot. The
start view splits the total into RAM and Swap, and groups RAM into
categories by type. Each row starts with a bar showing
its composition and share of the current view, followed by its size and name.
A marker at the right edge of the bar identifies the selected row even when
the bar is full. The terminal must support at least eight colours.
If the terminal emulator stops reading output, ncmu can remain blocked in a
write until the emulator reads again or closes the terminal.

Build with Nix, then run the resulting binary.

```sh
nix build
result/bin/ncmu                              # scan this system and browse
result/bin/ncmu /path/to/model.json.gz       # browse a saved snapshot
result/bin/ncmu -o /path/to/model.json.gz    # scan and save, no browser
nix flake check
```

`--color=256` or `--color=8` before the file name, or with no file,
overrides colour detection.

## Scanning

A scan shows its phases and a progress bar, then opens the browser. Press
`r` to scan again. The old results stay fully browsable while the scan
runs and the title line shows its progress. The scan prepares the default
top splits before handing the result to the browser. The browser restores
the current view, selection, splits, folds and colours. A rescan that
fails leaves the old results in place and states the reason. On a saved
snapshot, `r` only says so. `q` quits without waiting for a running scan.

Scanning needs x86-64 with 4 KiB pages. The collector reads from `/proc`,
`/sys`, the cgroup filesystem and, when permitted, kernel memory. Root access
is needed for full attribution.

With full access, ncmu reads the page tables of the processes visible to it
and the flags of the system's page frames. It accounts for all of RAM and
used swap by type, service, process and file. Cached files are named whether or not a process
maps them, by their path in their filesystem; a deleted file that is still
open is filed under `<deleted, still open>`, and files under 1 MiB are summed
as `<N smaller files>`. Pages whose file cannot be found stay under
`<not identified>`. The kernel's inodes and dentries are divided, under File,
among the filesystems and folders that hold them. A folder can be summed into
its parent when cached file and kernel-object bytes across its whole subtree
total less than 1 MiB in both accountings. On a kernel whose lists of them ncmu cannot
walk they stay by type, and without `/proc/slabinfo` they are a total. Where
two files or filesystems have one name, as SysV segments with one ID in two IPC
namespaces do, all but the first have ` //2`, ` //3` and so on after it.

A live scan reads memory at different times. Under heavy file churn, inode
reuse can put cached pages under another file, and a concurrent rename can
produce a path assembled from before and after the rename. Byte totals stay
exact.

Naming the files and finding the folders takes reading kernel memory and the
kernel's symbol addresses. This requires four-level paging on x86-64. If
kernel memory is unavailable, the scan says why and shows kernel objects by
type if `/proc/slabinfo` is readable, or as a total otherwise. It names only
the files that processes map, using
`/proc/PID/maps`. Where mount information is available, these paths also start at
the filesystem root. Names from maps have the following limitations:

- A file under two hard-linked names has two entries, one for each. Two names
  of it through bind mounts can be one entry.
- Files that maps describes identically, with one device, inode and path, share
  one entry, as SysV segments with one ID in two IPC namespaces do.
- A file whose name really ends in ` (deleted)` is filed under
  `<deleted, still open>`, and a newline in a name shows as `\012`, like those
  four characters themselves.
- A name seen in another mount namespace can be placed wrongly.

With kernel memory, the same applies to the mapped pages whose file could not
be told: they join a file only if the same process, through the same maps
entry, has an identified page of it, and get an entry of their own otherwise.

Without root, or where the system hides what that needs, the view is
limited: it totals RAM by type from kernel counters, services from cgroup
counters, and processes from their memory summaries, and names no cached
files; processes of other users cannot be read and their memory stays under
`<unknown>`. The title line states that the view is limited and why, and the
help overlay lists what is missing. Root in a user namespace, as in an
unprivileged user's container, is not real root and gets this view too.

Telling services apart takes the memory controller of cgroup v2. On cgroup v1,
also beside v2, without the controller or without a cgroup v2 mount, the scan is
otherwise the same, and what it would divide by service is one
`<service not identified>` row. A page that several processes share is then
represented by the one with the lowest PID.

A scan lists what `/proc` and the mounted cgroup tree list, which in a container
is often a part. Processes that `/proc` of a PID namespace below the first does
not list have their memory under `<unknown>`. Where services are told apart and
only part of the cgroup tree is mounted, what belongs to services outside that
part, and memory charged to no service, is under `<cgroup ID missing>` or
`<unknown>`. The scan screen, the title row or footer and the affected rows say
which of these applies.

`ncmu -o` writes a schema v3 snapshot that only its owner can read. It
refuses to replace an existing file, and prints progress and a summary of
each phase to stderr. The snapshot can contain private data: process names,
user IDs, service and cgroup names, and, in full models, file paths.

## Browsing

Use ↑/↓ or `j`/`k` to select a row. Space toggles expansion.
→ or `l` expands a row or selects its first child. ← or `h` folds a
row or selects its parent. `*` folds everything beside the selected row and
its ancestors, summing their siblings into `+N more`, and expands the row's
subtree into the window. Enter opens the selected subtree as the new
view root. Esc, Backspace, and `q` return to the previous root and
select the row that was opened. At the top, `q` quits.
Use `i` to toggle the details panel and `?` for help.

Press `1`–`7` to split the selected row by Type, Location, Unit,
Process (parent tree), Program (program then PID), File, or State (clean,
dirty, or writeback). Children inherit the split. When it runs out of levels,
a Type hint can continue in another dimension. The first row is the current
view root and can be split like any other row.

Each expanded row ends in a tag such as `▸ by unit`, naming the dimension
that groups its children. Tab splits the selected row by the next
dimension in `1`–`7` order, and Shift-Tab by the previous one. Both skip
dimensions that are used up or do not apply to the row.

The total is `RAM (physical)` plus `Swap (logical size)`, much like a
disk tool that adds physical and logical sizes. Swapped data is counted at
the size the processes see, not at what it costs to store. Swap starts
folded; opening it shows the data compressed in RAM (zswap) and the data on
the swap device, each by unit. The compressed copies themselves occupy the
`Zswap pool` row under RAM, so RAM adds up on its own and the total counts
that data once as stored and once at its original size. The details panel
gives the compression ratio on both rows. When
the root is split by another dimension, rows mix RAM and swapped data: the
details panel shows each row's share of both, and colouring by Location
shows it in the bars. Press `a` to switch
between fair share, which divides shared pages among their users, and
represented, which assigns a page to one selected mapping process. Each
accounting adds up within the view. RSS and swap references in the details
panel can overlap across processes.

Press `c` to cycle the colouring dimension. The legend names the colours.
Hatching marks unknown attribution. A `<not attributed>` row appears when
the source measured the requested dimension separately from an earlier
split and cannot assign the bytes to a single group. The row preserves those
bytes in the total.

The native scan can count more kernel objects than fit in the slab cache
size it read earlier. It subtracts the excess from the largest folder entries.
Models assembled with the Python reference tools can contain a similar
adjustment for cached files. The zero-size `<changed while measuring>` row
shows these adjustments. Its details panel lists the affected entries and
how much was subtracted from each.

The native scan puts buddy-free pages in the same row as free pages without
a cgroup. The Python reference uses the cgroup from its separate reading,
which can reflect reuse after the page was seen as free. Both count the
same bytes for those pages.

Each view starts with an automatic expansion that fits the window.
Splitting a row or opening it for the first time expands its subtree the
same way, largest rows first, into the space the other rows leave, with a
few rows at least. Other rows stay as they are. A row you fold reopens as
you left it. The tree keeps its expansion and scrolls as you move through
longer lists.

## Building without Nix

To build without Nix, install DUB, LDC 1.41 or newer (or DMD), and the
ncursesw and zlib development libraries (for example, `libncurses-dev`
and `zlib1g-dev` on Debian).

```sh
dub build -b checked
./ncmu
dub test
```

Models can contain host paths, unit names, and process metadata. Keep
them local.

Licensed under GPL-2.0-only. See [LICENSE](LICENSE).
