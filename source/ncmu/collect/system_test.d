module ncmu.collect.system_test;

version (unittest):
import ncmu.collect.common : unitPath;
import ncmu.collect.readers : isKernelThread, parseProcessIds, ProcessMetadata;
import ncmu.collect.system;
import std.exception : assertThrown, collectExceptionMsg;
import std.format : format;

private string zone(string name, long start, long spanned, long present)
{
    import std.format : format;

    return format("Node 0, zone %8s\n  pages free     3\n        spanned  %s\n" ~
        "        present  %s\n  pagesets\n    cpu: 0\n              count: 7\n" ~
        "  start_pfn:           %s\n", name, spanned, present, start);
}

unittest // Ranges are the spans of the zones with present pages, merged.
{
    auto zoneinfo = zone("DMA", 1, 4095, 3998) ~ zone("DMA32", 4096, 1000, 900) ~
        zone("Normal", 100_000, 50, 50) ~ zone("Movable", 0, 0, 0) ~
        zone("Device", 200_000, 10, 0);
    assert(parseZoneRanges(zoneinfo, assert(0)) == [PfnRange(1, 5096), PfnRange(100_000, 100_050)]);
}

unittest // Without the spans, the System RAM lines of iomem give the ranges.
{
    auto zoneinfo = "Node 0, zone   Normal\n        present  10\n";
    auto iomem = "00001000-0009ffff : System RAM\n  00100000-001fffff : Kernel code\n" ~
        "00100000-3fffffff : System RAM\nfee00000-fee00fff : Local APIC\n";
    assert(parseZoneRanges(zoneinfo, iomem) == [PfnRange(1, 0xA0), PfnRange(0x100, 0x40000)]);
    // Without the privilege, the addresses read as zero.
    assertThrown(parseZoneRanges(zoneinfo, "00000000-00000000 : System RAM\n"));
}

unittest // Mapping lines, with and without a name.
{
    auto named = parseMapsLine(
        "7f00-9000 r-xp 00001000 103:02 77                 /a b (deleted)");
    assert(named == MapsLine(0x7f00, 0x9000, makeDevice(0x103, 2), 77, "/a b (deleted)"));
    assert(parseMapsLine("1000-2000 rw-p 00000000 00:00 0 ") == MapsLine(0x1000, 0x2000, 0, 0, null));
    assert(parseMapsLine("ffffffffff600000-ffffffffff601000 --xp 00000000 00:00 0     [vsyscall]").start
        == 0xffffffffff600000);
    auto device = makeDevice(0x1234, 0x56789);
    assert(deviceMajor(device) == 0x1234 && deviceMinor(device) == 0x56789);
}

unittest // A device has its mounts with their roots, the shortest point first, else as listed.
{
    auto mounts = parseDeviceMounts(
        "1 0 0:32 /@ /home rw shared:1 - btrfs /dev/sda rw\n" ~
        "2 0 0:33 /@root / rw - btrfs /dev/sda rw\n" ~
        "3 0 8:1 / /srv/big\\040data rw - ext4 /dev/sdb rw\n" ~
        "4 0 8:1 /sub\\040dir /mnt rw - ext4 /dev/sdb rw\n" ~
        "5 0 8:1 /other /mnt rw - ext4 /dev/sdb rw\n" ~
        "6 0 8:1 /x /abc rw - ext4 /dev/sdb rw\n");
    assert(mounts == [makeDevice(0, 32): [MountPoint("/home", "/@")],
        makeDevice(0, 33): [MountPoint("/", "/@root")],
        makeDevice(8, 1): [MountPoint("/abc", "/x"), MountPoint("/mnt", "/sub dir"),
            MountPoint("/mnt", "/other"), MountPoint("/srv/big data", "/")]],
        format("%s", mounts));
}

unittest // A name from maps is translated to the path from the filesystem's root.
{
    static void expect(const MountPoint[] mounts, string name, string path)
    {
        auto found = filesystemPath(mounts, name);
        assert(found == path, format("%s is at %s, expected %s", name, found, path));
    }
    // A subvolume as the root.
    expect([MountPoint("/", "/@")], "/", "/");
    expect([MountPoint("/", "/@")], "/usr/lib/x", "/@/usr/lib/x");
    expect([MountPoint("/", "/")], "/usr/lib/x", "/usr/lib/x");
    // A bind mount, and one of the whole filesystem elsewhere.
    expect([MountPoint("/bind", "/data/dir")], "/bind/sub/f", "/data/dir/sub/f");
    expect([MountPoint("/srv", "/")], "/srv/f", "/f");
    // A file as a mount point.
    expect([MountPoint("/etc/hosts", "/run/hosts")], "/etc/hosts", "/run/hosts");
    // The longest point that holds the name, however the mounts are listed.
    auto nested = [MountPoint("/", "/@sample-root"), MountPoint("/example-tree", "/@sample-tree"),
        MountPoint("/example-tree/nested", "/@sample-nested")];
    foreach (mounts; [nested, [nested[2], nested[0], nested[1]]])
    {
        expect(mounts, "/example-tree/nested/x", "/@sample-nested/x");
        expect(mounts, "/example-tree/var/x", "/@sample-tree/var/x");
        expect(mounts, "/example-trees", "/@sample-root/example-trees");
    }
    // A directory mounted at its point is no file of that name. Then a shorter
    // point holds it, under the same rule, or none does.
    expect([MountPoint("/srv", "/")], "/srv", "/srv");
    expect([MountPoint("/", "/@"), MountPoint("/srv", "/")], "/srv", "/@/srv");
    expect([MountPoint("/a", "/sub"), MountPoint("/a/b", "/")], "/a/b", "/sub/b");
    // A point holds what is below it and no other name that begins so.
    expect([MountPoint("/z", "/sub")], "/zz/f", "/zz/f");
    expect([MountPoint("/", "/@"), MountPoint("/z", "/sub")], "/zz/f", "/@/zz/f");
    // maps writes a newline as \012, in the point and in what is mounted there.
    expect([MountPoint("/a\nb", "/c\nd")], `/a\012b/f`, `/c\012d/f`);
    // Of two mounts on one point, the later covers the earlier.
    expect([MountPoint("/m", "/first"), MountPoint("/m", "/second")], "/m/f", "/second/f");
    // Without a mount that holds it, the name stays.
    expect([], "/usr/lib/x", "/usr/lib/x");
    expect([MountPoint("/mnt", "/sub")], "/usr/lib/x", "/usr/lib/x");
}

unittest // Names in what /proc says are bytes, whether they are UTF-8 or not.
{
    enum bad = "\xff\xc0";
    assert(parseProcessIds("12\0" ~ bad ~ "\0" ~ "3\0") == [3, 12]);
    assert(collectExceptionMsg(parseCurrent("1\xff\n")) == "Malformed counter");

    assert(parseDeviceMounts("1 0 8:1 /r" ~ bad ~ " /p" ~ bad ~ " rw - ext4 " ~ bad ~ " rw\n")
        == [makeDevice(8, 1): [MountPoint("/p" ~ bad, "/r" ~ bad)]]);
    assert(filesystemPath([MountPoint("/p" ~ bad, "/r" ~ bad)], "/p" ~ bad ~ "/" ~ bad)
        == "/r" ~ bad ~ "/" ~ bad);
    assert(parseMapsLine("1000-2000 r--p 00000000 08:01 9   /" ~ bad).name == "/" ~ bad);
    auto cgroups = parseCgroupMount("1 0 0:1 /" ~ bad ~ " /c" ~ bad ~ " rw - cgroup2 " ~ bad
        ~ " rw\n");
    assert(cgroups.root == "/" ~ bad && cgroups.path == "/c" ~ bad);
    assert(parseProcessCgroup("0::/" ~ bad ~ "\n") == "/" ~ bad);
    assert(mountMembership("/" ~ bad, "/" ~ bad ~ "/a") == "/a");
    assert(unitPath("/" ~ bad ~ "/a") == [bad, "a"]);

    assert(programName("/usr/" ~ bad ~ "\0-x", "comm") == bad);
    assert(programName(bad ~ ": worker", "comm") == bad);
    assert(ProcessMetadata.statFields("1 (" ~ bad ~ ") S 2") == ["S", "2"]);
    ulong uid;
    assert(parseProcessUid("Name:\t" ~ bad ~ "\nUid:\t5\t5\t5\t5\n", uid) && uid == 5);
    assert(parseProcessKernelBytes("Name:\t" ~ bad ~ "\nVmPTE:\t4 kB\nThreads:\t1\n").pageTables
        == 4096);

    assert(parseSwaps("Filename Type Size Used Priority\n/" ~ bad ~ " file 4 0 -2\n")[0].path
        == "/" ~ bad);
    assert(parseVmallocList("0x0-0x1 4096 " ~ bad ~ "+0x1/0x2 pages=1 vmalloc\n")[0].name == bad);
}

unittest // An empty mount source still occupies a field.
{
    assert(parseDeviceMounts("4 1 0:9 / /tmp rw - tmpfs  rw\n")
        == [makeDevice(0, 9): [MountPoint("/tmp", "/")]]);
    auto group = parseCgroupMount("4 1 0:9 / /group rw - cgroup  rw,memory\n"
        ~ "5 1 0:10 / /unified rw - cgroup2  rw\n");
    assert(group.v1 && group.v1Memory && group.path == "/unified" && group.root == "/");
}

unittest // stat delimits the comm from the right, and status escapes its newline.
{
    assert(ProcessMetadata.statFields("12 (odd) \n\xff) S 8") == ["S", "8"]);
    ulong uid;
    assert(parseProcessUid("Name:\todd) \\n\xff\nState:\tS\nUid:\t8\t9\t10\t11\n", uid));
    assert(uid == 8);
}

unittest // Maps keep complete lines at the boundary and compact a crossing line.
{
    import core.sys.posix.fcntl : AT_FDCWD;
    import std.array : replicate;
    import std.file : deleteme, remove, write;
    import std.string : toStringz;

    auto path = (deleteme ~ ".maps").toStringz;
    scope(exit) remove(deleteme ~ ".maps");
    enum first = "1000-2000 r--p 00000000 08:01 9 /a\n";
    enum second = "2000-3000 r--p 00000000 08:01 10 /";
    auto full = first ~ second ~ "b".replicate(350_000) ~ "\n"
        ~ "3000-4000 r--p 00000000 00:00 0 [stack]\n";
    write(deleteme ~ ".maps", full);

    foreach (limit; [full.length - 1, full.length, full.length + 1])
    {
        MapsRead ordinary;
        ordinary.readAt(AT_FDCWD, path, limit, true);
        assert(!ordinary.error && ordinary.deferred == (limit < full.length));
        if (!ordinary.deferred)
            assert(ordinary.text == full);
    }

    MapsRead bounded;
    bounded.readAt(AT_FDCWD, path, first.length + second.length, false);
    assert(!bounded.error && bounded.text == first);
    auto tail = bounded.unnamedRecords.splitBytes('\n');
    auto mapping = parseMapsLine(tail.front);
    assert(mapping.inode == 10 && mapping.start == 0x2000 && mapping.end == 0x3000);
    assert(tail.front.length == 256);
    tail.popFront();
    assert(parseMapsLine(tail.front).name == "[stack]");
}

unittest // Maps can stop before and after the long read limit while the source stays open.
{
    import core.sync.semaphore : Semaphore;
    import core.sys.posix.fcntl : AT_FDCWD, O_CLOEXEC, O_RDWR, open;
    import core.sys.posix.sys.stat : mkfifo;
    import core.sys.posix.unistd : close, write;
    import core.thread : Thread;
    import core.time : seconds;
    import std.file : deleteme, remove;
    import std.string : toStringz;

    auto fifo = deleteme ~ ".maps-fifo";
    auto path = fifo.toStringz;
    assert(mkfifo(path, 0x180) == 0); // Owner read and write.
    scope(exit) remove(fifo);

    enum record = "1000-2000 r--p 00000000 08:01 9 /a\n";
    foreach (limit; [record.length + 1, size_t(0)])
    {
        // Opening both ends lets us queue the record before starting the reader.
        auto writer = open(path, O_RDWR | O_CLOEXEC);
        assert(writer >= 0);
        assert(write(writer, record.ptr, record.length) == record.length);

        MapsRead maps;
        auto finished = new Semaphore;
        auto reader = new Thread({
            bool checkedBeforeRead;
            maps.readAt(AT_FDCWD, path, limit, false, () @nogc nothrow {
                if (checkedBeforeRead)
                    return true;
                checkedBeforeRead = true;
                return false;
            });
            finished.notify();
        });
        reader.start();
        auto stopped = finished.wait(2.seconds);
        // Release a reader blocked on the next read even if cancellation broke.
        close(writer);
        reader.join();

        assert(stopped, limit ? "Maps did not stop before the limit"
                              : "Maps did not stop after the limit");
        assert(!maps.error && !maps.deferred);
        assert(limit ? maps.text == record : maps.unnamedRecords == record);
    }
}

unittest // An argument exactly at the limit is complete only at NUL or EOF.
{
    import core.sys.posix.fcntl : AT_FDCWD;
    import std.array : replicate;
    import std.file : deleteme, remove, write;
    import std.string : toStringz;

    auto filename = deleteme ~ ".cmdline";
    auto path = filename.toStringz;
    scope(exit) remove(filename);
    foreach (limit; [4, 1024 * 1024])
        foreach (length; [limit - 1, limit, limit + 1])
        {
            auto name = "x".replicate(length);
            write(filename, name ~ "\0other arguments");
            FileRead argument;
            argument.readAt(AT_FDCWD, path, limit);
            assert(!argument.error && argument.argumentTooLong == (length > limit));
            assert(argument.text == (length > limit ? "" : name));
        }
    write(filename, "x".replicate(3 * 1024 * 1024));
    FileRead overlong;
    overlong.readAt(AT_FDCWD, path, 1024 * 1024);
    assert(overlong.argumentTooLong && !overlong.text.length);
}

unittest // Page tables and stacks of one process.
{
    auto bytes = parseProcessKernelBytes("Name:\tx\nVmPTE:\t      48 kB\nVmPMD:\t 8 kB\nThreads:\t3\n");
    assert(bytes == ProcessKernelBytes(56 * 1024, 3 * 16 * 1024));
    assert(parseProcessKernelBytes("Name:\tkworker\nThreads:\t1\n") == ProcessKernelBytes(0, 16 * 1024));
}

unittest // Repeated kernel names keep their place in file order.
{
    auto slabs = parseSlabList("slabinfo - version: 2.1\n# name\n" ~
        "b 11 12 192 21 2 : tunables 13 14 15 : slabdata 16 3 17\n" ~
        "a 31 32 576 7 1 : tunables 33 34 35 : slabdata 36 9 37\n" ~
        "b 41 42 53 44 1 : tunables 45 46 47 : slabdata 48 5 49\n");
    assert(slabs == [SlabCache("b", 5 * 4096, 53), SlabCache("a", 9 * 4096, 576)]);
    auto areas = parseVmallocList("0x0-0x1 4096 z+0x1/0x2 pages=1 vmalloc\n" ~
        "0x0-0x1 4096 a+0x1/0x2 pages=2 vmalloc\n0x0-0x1 4096 z+0x9/0x2 pages=4 vmalloc\n");
    assert(areas == [NamedBytes("z", 5 * 4096), NamedBytes("a", 2 * 4096)]);
}

unittest // What assembly takes from meminfo is required by name.
{
    import std.algorithm : canFind, filter, map;
    import std.array : array, join;
    import std.exception : collectExceptionMsg;

    immutable names = ["MemTotal", "MemFree", "AnonPages", "Cached", "Buffers", "Shmem",
        "Active(anon)", "Inactive(anon)", "SwapCached", "SwapTotal", "SwapFree", "Slab",
        "PageTables", "KernelStack", "Percpu", "VmallocUsed"];
    foreach (missing; names)
    {
        auto text = names.filter!(name => name != missing).map!(name => name ~ ": 1 kB\n").join;
        assert(collectExceptionMsg(parseMeminfo(text)) == "Missing counter " ~ missing);
    }
}

unittest // Large machines are read; a sum that does not fit is reported.
{
    import std.algorithm : map;
    import std.array : join, replace;
    import std.exception : collectExceptionMsg;
    import std.format : format;
    import std.range : iota;

    immutable meminfo = "MemTotal: 1 kB\nMemFree: 1 kB\nAnonPages: 1 kB\nCached: 1 kB\n" ~
        "Buffers: 1 kB\nShmem: 1 kB\nActive(anon): 1 kB\nInactive(anon): 1 kB\n" ~
        "SwapCached: 1 kB\nSwapTotal: 1 kB\nSwapFree: 1 kB\nSlab: 1 kB\nPageTables: 1 kB\n" ~
        "KernelStack: 1 kB\nPercpu: 1 kB\nVmallocUsed: 1 kB\n";
    // 80 TiB of swap.
    auto large = parseMeminfo(meminfo.replace("SwapTotal: 1 kB", format("SwapTotal: %s kB",
        80UL << 30)));
    assert(large["SwapTotal"] == 80L << 40);

    enum half = long.max / 4096 / 2 + 1;
    enum message = "The memory figures add up to more than fits in 64 bits";
    assert(collectExceptionMsg(parseZoneinfo(format("present %s\npresent %s\n", half, half))) ==
        message);
    assert(collectExceptionMsg(parseVmallocList(format(
        "0x0-0x1 4096 a+0x1/0x2 pages=%s vmalloc\n", half) ~
        format("0x0-0x1 4096 a+0x1/0x2 pages=%s vmalloc\n", half))) == message);
    assert(collectExceptionMsg(parseProcessKernelBytes(format("VmPTE:\t%s kB\nVmPMD:\t%s kB\n",
        long.max / 1024, long.max / 1024))) == message);
    assert(collectExceptionMsg(pagesToBytes(long.max / 4096 + 1)) == message);
    assert(pagesToBytes(long.max / 4096) == long.max / 4096 * 4096);
    assertThrown(parseMapsLine("2000-1000 rw-p 00000000 00:00 0 "));
    assertThrown(parseMapsLine("2000-2000 rw-p 00000000 00:00 0 "));
    assertThrown(parseZoneRanges("", "2000-1000 : System RAM\n"));
}

unittest // The counts of inodes and dentries are the first numbers of their files.
{
    auto counts = parseObjectCounts("3000000\t1200\n", "2500000\t900000\t45\t0\t70000\t0\n");
    assert(counts.inodes == 3_000_000 && counts.dentries == 2_500_000);
    assertThrown(parseObjectCounts("", "1\t0\n"));
    assertThrown(parseObjectCounts("1\t0\n", "many\t0\n"));
}

unittest // Why services are not told apart follows from the cgroup mounts and their counters.
{
    enum other = "1 0 0:1 / /proc rw - proc proc rw\n",
        unified = "2 1 0:2 / /sys/fs/cgroup rw - cgroup2 cgroup2 rw,memory_recursiveprot\n",
        hybrid = "2 1 0:2 / /sys/fs/cgroup/unified rw - cgroup2 cgroup2 rw\n",
        memory = "3 1 0:3 / /sys/fs/cgroup/memory rw - cgroup cgroup rw,memory\n",
        joined = "3 1 0:3 / /sys/fs/cgroup/cpu rw - cgroup cgroup rw,cpu,memory\n",
        named = "4 1 0:4 / /sys/fs/cgroup/systemd rw - cgroup cgroup rw,xattr,name=systemd\n";
    enum v1 = "the system uses cgroup v1", none = "no cgroup v2 mount was found",
        uncounted = "the cgroup v2 tree has no memory counters";

    static void expect(string mounts, bool counted, string reason, size_t line = __LINE__)
    {
        auto found = servicesUnknownReason(parseCgroupMount(mounts), counted);
        assert(found == reason, format("line %s: %s, expected %s", line, found, reason));
    }
    // A tree with counters tells services apart, whatever else is mounted.
    expect(other ~ unified, true, null);
    expect(named ~ unified, true, null);
    // A hybrid system, in either order of the mounts.
    expect(other ~ hybrid ~ memory, false, v1);
    expect(joined ~ hybrid ~ named, false, v1);
    // Without the memory controller, a v1 hierarchy is not what takes the counters.
    expect(named ~ hybrid, false, uncounted);
    expect(other ~ unified, false, uncounted);
    // Without cgroup v2, any v1 hierarchy says what the system uses.
    expect(other ~ memory, false, v1);
    expect(other ~ named, false, v1);
    expect(other, false, none);
}

unittest // The one group of a system without services is a root whose counters are read, and empty.
{
    auto groups = oneGroup();
    assert(groups.length == 1 && groups[0].path == "/");
    assert(groups[0].memoryState == CounterState.read && !groups[0].memoryStat.length);
}

unittest // Kernel threads are told by the flag in their stat.
{
    enum kthreadd = "2 (kthreadd) S 0 0 0 0 -1 2097280 0 0 0 0 0 0";
    enum other = "2 (sleep) S 1 2 2 0 -1 4194432 0 0 0 0 0 0";
    assert(isKernelThread(kthreadd));
    assert(!isKernelThread(other));
}

unittest // Only an error that says so means that a file is missing.
{
    import core.stdc.errno : EACCES, EIO, ENOENT, ENOMEM, EPERM;
    import ncmu.collect.system : presentOnError;

    assert(presentOnError(0, "file"));
    assert(!presentOnError(ENOENT, "file"));
    foreach (error; [EACCES, EPERM, EIO, ENOMEM])
        assertThrown(presentOnError(error, "file"));
}
