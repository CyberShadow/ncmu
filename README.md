# ncmu

ncmu is an interactive terminal browser for memory usage snapshots. The
start view splits the total into RAM and Swap, and groups RAM into
categories by type. Each row starts with a bar showing
its composition and share of the current view, followed by its size and name.
A marker at the right edge of the bar identifies the selected row even when
the bar is full. The terminal must support at least eight colours.

Build with Nix and run the resulting binary against a schema v3 model
produced by the [data preparation tools](tools/README.md).

```sh
nix build
result/bin/ncmu /path/to/model.json.gz
nix flake check
```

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

The list of cached files is read a little after the page totals, and memory
keeps changing in between. Where the files listed add up to more than the
total, the excess is taken off the largest entry. A `<changed while
measuring>` row then appears in splits by File and by kind of cached memory.
Its size is zero: the details panel says how much was taken off and from
which entries, and each of those entries shows its measured size.

Each view starts with an automatic expansion that fits the window.
Splitting a row or opening it for the first time expands its subtree the
same way, largest rows first, into the space the other rows leave, with a
few rows at least. Other rows stay as they are. A row you fold reopens as
you left it. The tree keeps its expansion and scrolls as you move through
longer lists.

To build without Nix, install DUB, LDC 1.41 or newer (or DMD), and the
ncursesw and zlib development libraries (for example, `libncurses-dev`
and `zlib1g-dev` on Debian).

```sh
dub build -b release
./ncmu /path/to/model.json.gz
dub test
```

Models can contain host paths, unit names, and process metadata. Keep
them local.

Licensed under GPL-2.0-only. See [LICENSE](LICENSE).
