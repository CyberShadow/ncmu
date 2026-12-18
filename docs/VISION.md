# Vision

ncmu is an ncdu-like tool for understanding Linux memory usage.

The goal is to provide an extremely detailed, multi-axis view of what exactly
is using memory. The tool should offer a live top-down view, like htop, as well
as the ability to drill down and understand exact usage to full granularity.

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

- When regular Linux kernel APIs are insufficient to obtain the necessary level
  of detail, the tool should use whatever is necessary (eBPF, custom modules,
  stopping short of kernel patches) to obtain this information, with
  progressive enhancement or graceful degradation when not available.

The tool's philosophy is to leave no stone unturned as far as memory accounting
goes, with the goal to be able to map every byte of RAM, ideally to the level of
explaining every page or kernel allocation.

References: [ncdu](https://dev.yorhel.nl/ncdu),
[btdu](https://github.com/CyberShadow/btdu).
