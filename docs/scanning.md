# Scanning

## Running a scan

Scan this system and browse the result:

```sh
sudo ncmu
```

Press `r` to scan again. Until ncmu is installed, run it from the repository
root:

```sh
nix build
sudo result/bin/ncmu
```

To save a scan and browse it as your own user:

```sh
sudo ncmu -o scan.json.gz
sudo chown "$USER" scan.json.gz
ncmu scan.json.gz
```

`sudo ncmu -o` creates a file that only root can read, hence the `chown`. It
never replaces an existing file. It prints the progress, the time and peak
memory of each phase, and then what the scan could not do or attribute.
Ctrl-C stops it and removes the unfinished file.

## Privileges

A full scan needs real root, x86-64 with 4 KiB pages, and visible page frame
numbers. It reads the page tables of the processes and the flags of the
page frames.

Naming cached files and finding the folders that hold inodes and dentries also
needs readable kernel memory, symbol addresses and type information, and
four-level paging. Without these, the scan says why. Only the files that
processes map are named, and kernel objects are shown by type, or as a total
without `/proc/slabinfo`.

Without root, or where the system hides page frame numbers, the view is
limited. RAM is totalled by type from kernel counters, services from cgroup
counters and processes from their memory summaries. No cached files are
named, and the memory of other users' processes stays under `<unknown>`. Root
in a user namespace, as in an unprivileged container, is not real root. The
title line states that the view is limited and why, and `?` lists what is
missing.

Telling services apart needs the memory controller of cgroup v2. Without it,
including on cgroup v1, what would be divided by service is one
`<service not identified>` row, and a page that several processes share is
represented by the one with the lowest PID.

In a container, `/proc` and the cgroup tree can list only part of the system.
The memory of processes and services that are not listed is under `<unknown>`
or `<cgroup ID missing>`, and the scan says so.

## Privacy

A saved scan, and what `ncmu -o` prints, can contain process names, user IDs,
service and cgroup names and file paths. Keep them private. ncmu creates saved
scans with mode 0600.

## Known limits

- A live scan reads memory at different times. Under heavy file churn, cached
  pages can appear under another file, and a file renamed during the scan can
  get a path made of the old and new names. Byte totals stay exact.
- Kernel objects created during the scan can exceed the slab size read before
  them. The excess is taken from the largest folder entries, and a zero-size
  `<changed while measuring>` row lists the adjustments.
- Where the kernel does not supply a mapped file's path, the name comes from
  `/proc/PID/maps`, within a budget. Names can be lost beyond the first 64 MiB
  of a process's maps text, or when a process's share of 128 MiB and the common
  128 MiB pool (at most 8 MiB per process) are used up. They show as
  `<name not kept>`. With 100,000 processes, each is guaranteed about 1,300
  bytes of names.
- A command line's first argument longer than the process's share of 64 MiB
  (at most 1 MiB) is replaced by the process's short name.
- Names taken from `/proc/PID/maps` have these further limits:
  - A file with two hard links has two entries. Two names of it through bind
    mounts can be one entry.
  - Files with the same device, inode and path, such as SysV segments with one
    ID in two IPC namespaces, share one entry.
  - A name ending in ` (deleted)` is filed under `<deleted, still open>`, and
    a newline shows as `\012`, the same as those four characters.
  - A name seen in another mount namespace can be placed wrongly.
- With kernel memory available, a mapped page whose file cannot be identified
  joins a file only if the same process has an identified page of it through
  the same maps entry. Otherwise it gets an entry of its own.
- A saved scan cannot be opened if it exceeds 256 MiB of decompressed JSON,
  128 levels of nesting, 16 million JSON tokens or 1 million object keys in
  skipped supporting data. Ordinary scans are far below these.

## Time and memory

A scan can take tens of seconds or longer, depending on the installed memory,
the number of page references that processes hold and the number of cached
files and kernel objects. Many mappings of files with very long paths make the
Processes phase slow. Peak memory grows by about 8 bytes per mapped page or
swap reference of each process, plus storage for file rows, read buffers and
kernel type and symbol data.

## Stopping

`q` quits without waiting for a running scan. ncmu only reads the system, so
it is safe to kill at any point.

If the terminal stays open but stops reading output, ncmu can block in a write,
and a termination signal takes effect only when the terminal reads again or
closes. SIGKILL ends it at once. SIGKILL also leaves the unfinished file of
`ncmu -o` behind. `ncmu -o` can likewise block on a full standard error pipe
that nothing reads.

## Messages about what was missed

After a full scan, `ncmu -o` and the help screen (`?`) can list counts of what
could not be attributed precisely. The bytes are still in the totals. A saved
scan keeps these messages.

A line starting `Resident cached files and shared memory:` divides those bytes
into files with a path, files identified without one, filesystem metadata
(including block-device buffers) and unidentified. It is omitted where that
division would be unreliable.

| Message | Meaning |
|---|---|
| Processes that disappeared during the scan | They exited before they could be read, and may be absent. |
| Processes that exited or replaced their program while their memory was read | Their attribution is incomplete. |
| Processes whose memory or metadata could not be read | Some memory has no known owner. |
| Process … could not be read (error N) | A read of that process file failed. |
| Mapping names beyond the scan's text allowance | Files can appear under `<name not kept>`. |
| Program names beyond the scan's text allowance | These processes appear under their short names. |
| Process pages outside the installed memory | References that match no page of RAM. |
| Entries for pages being migrated, in device memory or with memory errors | Page table entries with no ordinary RAM or swap page. |
| Process references to pages that were free or kernel memory by the page scan | The pages count as free or kernel memory, not as the process's. |
| Swapped pages of ncmu itself, read too late to be matched with those of other processes | Their sharing detail is incomplete. |
| Cached pages whose file reference could not be read | The page's link to a file could not be read. |
| Cached pages without a reference to a file | The page had no link to a file. |
| Cached pages whose huge page starts in another part of the scan | The file of the huge page's first page was not available. |
| Cached pages whose file could not be read | The file's data could not be read. |
| Cached pages whose file changed during the scan | The path could not be verified. |
| Cached pages of files the kernel holds no name of | The kernel dropped the name but kept the pages. This can be much of the unidentified cache on a system with many files. |
| Cached pages of files whose name could not be read | The cached name could not be read. |
| Cached pages of files whose path could not be followed | The folders up to the filesystem root could not be followed. |
| Cached pages of Btrfs files whose subvolume could not be read | The subvolume of the file is unknown. |
| Lists of filesystems that changed while they were read | Some filesystems and their cached pages may lack attribution. |
| Filesystems whose type could not be read | These filesystems were skipped. |
| Btrfs filesystems whose metadata could not be told apart | Some metadata may be in other cache rows. |
| Lists of inodes that could not be read to the end | Folder detail is incomplete. |
| Lists of inodes that changed while they were read | Folder detail is incomplete. |
| Lists of folder entries that could not be read to the end | Folder detail is incomplete. |
| Lists of folder entries that changed while they were read | Folder detail is incomplete. |
| Folders not shown because they changed during the scan or their name holds a slash | They could not be placed in the tree. |
| Folders nested too deeply to be read | Deeper folders have no detail of their own. |
| Lists of inodes that went on beyond the system's count of inodes | The walk was stopped, and the rest has no folder detail. |
| Filesystems with more folder entries than the system counted, not read to the end | The walk was stopped, and the rest has no folder detail. |
| Inodes of filesystems whose inode cache is not known | Their size could not be attributed. |
| Kernel objects of caches that have no listed object size | Their size could not be attributed to folders. |
