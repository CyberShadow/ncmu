# Development

```sh
nix develop -c dub test
nix flake check
```

`nix flake check` may only evaluate the checks. To run them, build
`.#checks.x86_64-linux.unittests`, `pty` and `replay`. The `pty` check times
the browser, so run it on an otherwise idle machine.

The VM tests of the full scan are described at the top of
[`tests/vm/scan.nix`](../tests/vm/scan.nix), and the reference tools in
[`tools/README.md`](../tools/README.md).

## Measuring

[`tests/hostbench.d`](../tests/hostbench.d) runs the scan of a synthetic
256 GiB machine, and [`tests/pty_latency.py`](../tests/pty_latency.py) times
the browser during one.

A rough upper figure for the Processes phase with very long paths, from a VM on
a shared builder: dividing the whole phase by at least 128 MiB of maps text gave
1.85 seconds per GiB of maps text in that VM.
