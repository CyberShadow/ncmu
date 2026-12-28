# ncmu

<p align="center">
  <img src="https://files.thecybershadow.net/ncmu/docs/screenshots/1798361579.832544795.png">
</p>

ncmu is a terminal browser for Linux memory usage, in the manner of ncdu. It
shows where all of RAM and used swap went, by type, service, process and file.

```sh
sudo ncmu
```

This scans the system and opens the result. Press `r` to scan again, and `?`
for help. To save a scan and open it later:

```sh
sudo ncmu -o scan.json.gz
sudo chown "$USER" scan.json.gz
ncmu scan.json.gz
```

Root is needed for a full scan. Without it, ncmu shows a limited view and says
what is missing. Saved scans are private: they can contain process names, user
IDs, service names and file paths. See [scanning](docs/scanning.md) for
privileges, known limits and the messages about what a scan missed.

## Installing

ncmu runs on x86-64 Linux, in a terminal with at least eight colours.

To try it from a checkout, with Nix flakes:

```sh
nix build
sudo result/bin/ncmu
```

To install it for your user:

```sh
nix profile install .
```

If `sudo` does not find `ncmu` then, run `sudo "$(command -v ncmu)"`.

To build without Nix, install DUB, LDC 1.41 or newer (or DMD), and the
ncursesw and zlib development libraries (for example, `libncurses-dev` and
`zlib1g-dev` on Debian):

```sh
dub build -b checked
sudo ./ncmu
```

`--color=256` or `--color=8`, before the file name or with no file, overrides
colour detection.

## Browsing

The start view splits the total into RAM and Swap, and groups RAM into
categories by type. Each row starts with a bar showing its composition and
share of the current view, followed by its size and name. A marker at the right
edge of the bar identifies the selected row even when the bar is full.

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

A rescan runs in the background, with its progress in the title line, and the
old results stay browsable. The new ones keep the current view, selection,
splits, folds and colours. A rescan that fails leaves the old results in place
and states the reason. A saved scan cannot be rescanned.

Cached files are named whether or not a process maps them, by their path in
their filesystem. A deleted file that is still open is filed under
`<deleted, still open>`, files under 1 MiB are summed as `<N smaller files>`,
and pages whose file cannot be found stay under `<not identified>`. Under File,
the kernel's inodes and dentries are divided among the filesystems and folders
that hold them. A folder whose whole subtree holds less than 1 MiB of cached
files and kernel objects, in both accountings, can be summed into its parent.
Where two files or filesystems have one name, all but the first have ` //2`,
` //3` and so on after it.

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

A zero-size `<changed while measuring>` row shows bytes that were taken off
other rows because memory changed during the scan. Its details panel lists the
affected entries and how much was subtracted from each.

Each view starts with an automatic expansion that fits the window.
Splitting a row or opening it for the first time expands its subtree the
same way, largest rows first, into the space the other rows leave, with a
few rows at least. Other rows stay as they are. A row you fold reopens as
you left it. The tree keeps its expansion and scrolls as you move through
longer lists.

## Development

See [development notes](docs/development.md).

Licensed under GPL-2.0-only. See [LICENSE](LICENSE).
