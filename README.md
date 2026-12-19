# ncmu

ncmu is a terminal memory usage browser in development. It currently
loads and validates a memory model snapshot, prints a summary, and exits.

Build with Nix and run the resulting binary against a schema v2 model
produced by the [data preparation tools](tools/README.md).

```sh
nix build
result/bin/ncmu /path/to/model.json.gz
nix flake check
```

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
