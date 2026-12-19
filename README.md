# ncmu

ncmu is an interactive terminal browser for memory usage snapshots. The
Type view groups memory into categories and shows each row's size,
composition, and share of the current view. It requires a terminal
with at least eight colours for the memory bars and selection.

Build with Nix and run the resulting binary against a schema v2 model
produced by the [data preparation tools](tools/README.md).

```sh
nix build
result/bin/ncmu /path/to/model.json.gz
nix flake check
```

Use ↑/↓ or `j`/`k` to select a row. Space toggles expansion and
Enter opens the selected subtree. → expands a collapsed row or opens
an expanded subtree. ← folds a row, moves to its parent, or returns
to the previous root. Backspace always returns to the previous root.
Use Tab to toggle the details panel, `?` for help, and `q` to quit.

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
