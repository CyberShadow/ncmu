# Vision

ncmu is an ncdu-like tool for understanding Linux memory usage.

The goal is to provide an extremely detailed, multi-axis view of what exactly
is using memory. The tool should offer a top-down view of the system at the
moment of the scan, as well as the ability to drill down and understand exact
usage to full granularity. ncmu scans once at start and again on request,
keeping the view.

The tool should be able to attribute memory usage to code (programs, daemons,
services) which allocated / owns it:

- For private memory, the tool should identify the owning process.

- For shared memory, the tool should identify the processes which have it
  mapped.

- For the cached files from the filesystem, the tool should show the exact file
  paths, as well as who uses these files.

- The tool should allow pivoting the view by expected axes, e.g. type, owning
  process, associated filesystem paths.

- The tool should allow viewing usage from multiple perspectives if applicable,
  e.g. physical RAM vs. virtual memory (thus including swap / paged-out pages).

- When Linux counters and process data are insufficient, ncmu can read kernel
  memory for more detail. It uses read-only access to `/proc`, `/sys`, the
  cgroup filesystem and kernel memory. When access is restricted, ncmu shows
  the available detail and describes what it could not attribute.

The tool's philosophy is to leave no stone unturned as far as memory accounting
goes, with the goal to be able to map every byte of RAM, ideally to the level of
explaining every page or kernel allocation.

References: [ncdu](https://dev.yorhel.nl/ncdu),
[btdu](https://github.com/CyberShadow/btdu).

## Questions the tool should answer

The design is driven by concrete questions users ask about memory. Each
should be answerable in a few keystrokes from the top-level view.

Where is memory going?

- Why is my RAM full? What does the whole of RAM consist of?
- What has been slowly eating more and more memory, comparing what is there
  after a rescan with what was there before?

Processes, services and users:

- How much memory does this process / service really cost: private, its share
  of shared memory, and swap?
- How much of this process's private memory is in RAM, and how much in swap?
- How much memory is this user using now?

Files and filesystems:

- Which files are cached in RAM, and who is using them?
- Which files haven't been written to disk yet (dirty / under writeback)?
- How much memory are tmpfs filesystems using now?
- What, if anything, uses this file in `/tmp`? Who is using these big
  `/dev/shm` files?
- Which filesystem's metadata is being cached in RAM, and how much?

Swap:

- Why was this swapped out? Why is this not being swapped out?

Kernel and devices:

- What's in kernel memory (slab, page tables, vmalloc, ...), and how much
  remains unexplained? How prominent this is depends on how large a share of
  RAM it takes on the system being examined.
- How much host memory did the GPU driver reserve?
