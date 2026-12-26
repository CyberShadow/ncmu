module ncmu.collect.files_test;

version (unittest):
import ncmu.collect.collector : Gap, WorkerJob;
import ncmu.collect.files;
import ncmu.collect.filesystems;
import ncmu.collect.filetree : FileTree;
import ncmu.collect.system : makeDevice;
import ncmu.kernel.data : fourLevelKernelFloor, KernelDataException;
import ncmu.kernel.dentries : aliasOf, Dentry, DentryStatus, maxName, readDentry;
import ncmu.kernel.image_test;
import ncmu.kernel.inodes : Inode, InodeStatus, readInode;
import ncmu.kernel.kcore : Reader;
import ncmu.kernel.kcore_test : Disk, elfImage, Fault, FakeFile, Load, openOn;
import ncmu.kernel.layout;
import ncmu.kernel.superblocks;
import std.algorithm : canFind, map, sort, startsWith, sum;
import std.array : array, replicate;
import std.bitmanip : nativeToLittleEndian;
import std.conv : to;
import std.exception : assertThrown;
import std.format : format;
import std.random : Mt19937, uniform;
import std.range : iota;
import std.traits : EnumMembers;
import core.stdc.errno : EFAULT, EIO;

private enum unreadable = "Cached pages whose file could not be read";
private enum changed = "Cached pages whose file changed during the scan";
private enum unnamed = "Cached pages of files the kernel holds no name of";
private enum nameUnread = "Cached pages of files whose name could not be read";
private enum unfollowed = "Cached pages of files whose path could not be followed";
private enum unplaced = "Cached pages of Btrfs files whose subvolume could not be read";
private enum incomplete = "Lists of filesystems that changed while they were read";
/// Gaps that count filesystems, not pages.
private immutable filesystemGaps = [incomplete, "Filesystems whose type could not be read",
    "Btrfs filesystems whose metadata could not be told apart"];

private enum disk81 = "sda1: / (ext4)";
private enum btrfs30 = "sdb: /data (btrfs)";
private enum shm1 = "not mounted (tmpfs) [0:1]";
private enum tmpfs40 = "not mounted (tmpfs) [0:40]";

private immutable mountinfo = "1 0 8:1 / / rw - ext4 /dev/sda1 rw\n" ~
    "2 1 8:1 / /mnt/bind rw - ext4 /dev/sda1 rw\n" ~
    "3 1 0:30 / /data rw - btrfs /dev/sdb rw\n";

/// Kernel memory and what naming its files should give.
private struct System
{
    KernelImage image;
    FileLayout layout;
    ulong[] mappings;
    long[] pages;
    string[][] paths;
    FileClass[] kinds;

    ulong add(ulong inode, string[] path, FileClass kind = FileClass.data)
    {
        mappings ~= image.mapping(inode);
        // Different for each, so that a gap's count says which it holds.
        pages ~= 1L << (mappings.length % 40);
        paths ~= path;
        kinds ~= kind;
        return inode;
    }
}

/// Every kind of file there is.
private struct Healthy
{
    System system;
    alias system this;

    ulong disk, btrfs, shm, block, xfs, other;
    ulong usr, lib;
    ulong nested, long_, linked, removed, memfd;
    ulong metadata, deviceInode;
}

private Healthy healthy()
{
    Healthy h;
    h.layout = testLayout;
    h.image = KernelImage.create();
    with (h)
    {
        disk = image.filesystem(8, 1, "sda1", "ext4");
        btrfs = image.filesystem(0, 30, "sdb", "btrfs");
        shm = image.filesystem(0, 1, "tmpfs", "tmpfs");
        other = image.filesystem(0, 40, "tmpfs", "tmpfs");
        block = image.filesystem(0, 5, "bdev", "bdev");
        xfs = image.filesystem(8, 17, "sdc1", "xfs");
        image.sharedMemory(shm);
        image.blockDevices(block);

        usr = image.dentry(image.root(disk), "usr");
        lib = image.dentry(usr, "lib");
        nested = add(image.inode(disk, 10), [disk81, "usr", "lib", "x.so [2049:10]"]);
        image.dentry(lib, "x.so", nested);
        auto longName = "n".replicate(100);
        long_ = add(image.inode(disk, 11), [disk81, "usr", longName ~ " [2049:11]"]);
        image.dentry(usr, longName, long_);
        linked = add(image.inode(disk, 12, 2), [disk81, "usr", "lib", "first [2049:12]"]);
        image.dentry(lib, "first", linked);
        image.dentry(usr, "second", linked);
        removed = add(image.inode(disk, 13, 0),
            [disk81, "<deleted, still open>", "usr", "gone [2049:13]"]);
        image.dentry(usr, "gone", removed, false);
        auto rootDirectory = add(image.inode(disk, 2), [disk81, "<root directory> [2049:2]"]);
        image.attach(image.root(disk), rootDirectory);

        memfd = add(image.inode(shm, 20, 0), [shm1, "<memfd>", "memfd:pulse [1:20]"]);
        image.detached(shm, "memfd:pulse", memfd);
        auto sysv = add(image.inode(shm, 0, 0), [shm1, "<sysv>", "SYSV0000002a [1:0]"]);
        image.detached(shm, "SYSV0000002a", sysv);
        auto zero = add(image.inode(shm, 21, 0),
            [shm1, "<other_or_unknown>", "dev/zero [1:21]"]);
        image.detached(shm, "dev/zero", zero);

        auto plain = add(image.inode(other, 30), [tmpfs40, "f [40:30]"]);
        image.dentry(image.root(other), "f", plain);

        metadata = add(image.inode(btrfs, 1, 1, 5), [btrfs30, "<metadata>"], FileClass.metadata);
        image.btreeInode(btrfs, metadata);
        auto home = image.dentry(image.root(btrfs), "home");
        auto inSubvolume = add(image.inode(btrfs, 257, 1, 256), [btrfs30, "home", "f [30:257]"]);
        image.dentry(home, "f", inSubvolume);

        deviceInode = add(image.inode(block, 8 << 20 | 2),
            ["not mounted (bdev)", "<block device 8:2>"], FileClass.buffers);

        auto elsewhere = add(image.inode(xfs, 40), ["sdc1: not mounted (xfs)", "data [2065:40]"]);
        image.dentry(image.root(xfs), "data", elsewhere);
    }
    return h;
}

/// What listing the filesystems and `nameFiles` gave, and what they took.
private struct Run
{
    Filesystems filesystems;
    NamedFiles files;
    size_t reads, steps, remaining, reports;
    alias files this;

    uint[ulong] devices() { return filesystems.devices; }
    string[uint] notes() { return filesystems.notes; }
    bool lacksBtrfsTypes() { return filesystems.lacksBtrfsTypes; }
    Gap[] gaps() { return files.gaps ~ filesystems.gaps; }

    string[] path(ulong mapping)
    {
        return files.tree.path(files.byMapping[mapping].node).map!(part => part.name).array;
    }

    long[string] counts()
    {
        long[string] result;
        foreach (gap; files.gaps)
        {
            assert(gap.reason !in result && gap.count);
            result[gap.reason] = gap.count;
        }
        return result;
    }
}

/// Name the files of `system`, reading through `faults`. `meanwhile` runs after
/// the inodes were read once and before what they lead to is. `damage` runs
/// first, on the memory with the list of filesystems linked.
private Run scan(ref System system, const(Fault)[] faults = null,
    scope void delegate(Disk*) meanwhile = null, string mounts = mountinfo, size_t workers = 2, scope void delegate() damage = null)
{
    auto disk = system.image.disk();
    if (damage !is null)
        damage();
    auto readers = new Reader!FakeFile[workers];
    foreach (ref reader; readers)
        openOn(reader, &disk);
    disk.faults = faults.dup;

    // `nameFiles` takes the addresses in ascending order.
    auto order = system.mappings.length.iota.array;
    order.sort!((a, b) => system.mappings[a] < system.mappings[b]);
    Run result;
    result.files = new NamedFiles;
    void run(WorkerJob[] jobs)
    {
        foreach_reverse (job; jobs)
            job.run(job.data);
    }
    result.filesystems = listFilesystems(readers[0], system.layout, system.image.symbols,
        mounts, result.files.tree);
    nameFiles(result.files, readers, system.layout, result.filesystems,
        order.map!(i => system.mappings[i]).array, order.map!(i => system.pages[i]).array, &run, (steps, remaining) {
            // Steps only add to the whole, and none remain at the end only.
            assert(steps > 0);
            assert(!result.reports || result.remaining > 0);
            assert(result.steps + steps + remaining >= result.steps + result.remaining);
            result.steps += steps;
            result.remaining = remaining;
            if (++result.reports == 1 && meanwhile !is null)
                meanwhile(&disk);
        });
    assert(result.remaining == 0);
    result.reads = disk.calls;
    return result;
}

/// Reads that the files of `system` can take: the list of filesystems, for each
/// file its inode twice, its dentries and its subvolume, and each dentry once.
private size_t readBound(ref const System system)
{
    enum aliases = 16;
    return 4 + 4 * system.image.superblocks.length
        + system.mappings.length * (2 + 2 * (aliases + 1) + 3) + 2 * system.image.dentries;
}

/// Every file is named as it should be, or its pages are in a gap.
private void assertAccounted(ref System system, ref Run run)
{
    long missing;
    foreach (i, mapping; system.mappings)
    {
        if (mapping !in run.byMapping || run.path(mapping)[$ - 1] == "<not identified>")
        {
            missing += system.pages[i];
            continue;
        }
        // A filesystem that goes unlisted can change the label of its twin.
        assert(run.path(mapping)[1 .. $] == system.paths[i][1 .. $],
            format("%s, expected %s", run.path(mapping), system.paths[i]));
        assert(run.byMapping[mapping].kind == system.kinds[i]);
    }
    long counted;
    foreach (gap; run.gaps)
        if (!filesystemGaps.canFind(gap.reason))
            counted += gap.count;
    assert(counted == missing, format("%s pages in gaps, %s unnamed", counted, missing));
}

unittest // Every kind of file of a healthy system is named.
{
    auto h = healthy();
    auto run = scan(h.system);
    foreach (i, mapping; h.mappings)
    {
        assert(run.path(mapping) == h.paths[i], format("%s, expected %s", run.path(mapping),
            h.paths[i]));
        assert(run.byMapping[mapping].kind == h.kinds[i]);
    }
    assert(run.byMapping.length == h.mappings.length);
    assert(run.gaps.length == 0, run.gaps.to!string);
    // usr, lib and home.
    assert(run.steps == 3 * h.mappings.length + 3, format("%s steps", run.steps));
    assert(run.reads <= readBound(h.system), format("%s reads", run.reads));
}

unittest // Each named file has the numbers that maps gives for a mapping of it.
{
    auto h = healthy();
    auto run = scan(h.system);
    void expect(ulong inode, ulong major, ulong minor, ulong number)
    {
        auto file = run.byMapping[h.image.mapping(inode)];
        assert(file.device == makeDevice(major, minor) && file.inode == number,
            format("%s:%s, expected %s:%s", file.device, file.inode,
                makeDevice(major, minor), number));
    }
    expect(h.nested, 8, 1, 10);
    expect(h.removed, 8, 1, 13);
    expect(h.memfd, 0, 1, 20);
    expect(h.metadata, 0, 30, 1);
    expect(h.deviceInode, 0, 5, 8 << 20 | 2);
}

unittest // Filesystems have a node, a device and a note each.
{
    auto h = healthy();
    auto run = scan(h.system);
    string label(ulong major, ulong minor)
    {
        return run.tree.nodes[run.devices[makeDevice(major, minor)]].part.name;
    }
    string note(ulong major, ulong minor)
    {
        return run.notes[run.devices[makeDevice(major, minor)]];
    }
    assert(run.devices.length == 6);
    assert(label(8, 1) == disk81 && label(0, 30) == btrfs30);
    assert(label(0, 1) == shm1 && label(0, 40) == tmpfs40);
    assert(label(8, 17) == "sdc1: not mounted (xfs)" && label(0, 5) == "not mounted (bdev)");
    assert(note(8, 1) ==
        "Device 8:1. Mounted at /, /mnt/bind. Paths below start at the filesystem root.");
    assert(note(8, 17) == "Device 8:17.");

    // The shortest mount points come first and no more than three are told.
    string many;
    foreach (i, point; ["/ccccc", "/a", "/bb", "/dddddd", "/eeeeeee"])
        many ~= format("%s 0 8:1 / %s rw - ext4 /dev/sda1 rw\n", i + 1, point);
    run = scan(h.system, null, null, many);
    assert(label(8, 1) == "sda1: /a (ext4)");
    assert(note(8, 1) ==
        "Device 8:1. Mounted at /a, /bb, /ccccc and 2 more. Paths below start at the filesystem root.");
}

unittest // Labels and notes take the mount points of all mounts of a filesystem.
{
    auto h = healthy();
    // Subvolumes of one Btrfs filesystem among mounts of another one and of
    // another filesystem with the same source.
    immutable mounts = "1 0 0:30 /@ /data/subvolume rw - btrfs /dev/sdb rw\n" ~
        "2 0 0:30 /@a /s rw - btrfs /dev/sdb rw\n" ~
        "3 0 0:30 /@b /longer/mount/point rw - btrfs /dev/sdb rw\n" ~
        "4 0 0:30 /@ /data/subvolume rw - btrfs /dev/sdb rw\n" ~
        "5 0 0:57 /@ /t rw - btrfs /dev/other rw\n" ~
        "6 0 8:1 / /srv rw - ext4 /dev/sdb rw\n" ~
        "7 0 8:1 / /srv rw - ext4 /dev/sdb rw\n" ~
        "8 0 8:17 / /x rw - xfs /dev/sdb rw\n";
    auto run = scan(h.system, null, null, mounts);
    string label(ulong major, ulong minor)
    {
        return run.tree.nodes[run.devices[makeDevice(major, minor)]].part.name;
    }
    string note(ulong major, ulong minor)
    {
        return run.notes[run.devices[makeDevice(major, minor)]];
    }
    assert(label(0, 30) == "sdb: /s (btrfs)", label(0, 30));
    assert(note(0, 30) == "Device 0:30. Mounted at /s, /data/subvolume, /longer/mount/point." ~
        " Paths below start at the filesystem root.", note(0, 30));
    assert(label(8, 1) == "sda1: /srv (ext4)");
    assert(note(8, 1) == "Device 8:1. Mounted at /srv. Paths below start at the filesystem root.");
    assert(label(8, 17) == "sdc1: /x (xfs)");
}

unittest // A Btrfs file without a name goes under its subvolume, if Btrfs types tell it.
{
    auto h = healthy();
    auto nameless = h.add(h.image.inode(h.btrfs, 300, 1, 259), null);
    foreach (types; [true, false])
    {
        if (!types)
            h.system.layout.btrfs.nullify();
        auto run = scan(h.system);
        auto mapping = h.image.mapping(nameless);
        assert(run.path(mapping) == (types ? [btrfs30, "<subvolume 259>", "<not identified>"]
            : [btrfs30, "<not identified>"]), run.path(mapping).to!string);
        long expected = h.pages[$ - 1];
        // Without the types, the metadata inode is one without a name, too.
        if (!types)
        {
            foreach (i, known; h.mappings)
                if (known == h.image.mapping(h.metadata))
                    expected += h.pages[i];
            assert(run.path(h.image.mapping(h.metadata)) == [btrfs30, "<not identified>"]);
        }
        assert(run.counts == [unnamed: expected], run.counts.to!string);
    }
}

unittest // Internal shared memory is filed by the bytes of its name, UTF-8 or not.
{
    auto h = healthy();
    foreach (i, name; ["SYSV\xff0000000", "SYSV0000000\xff", "memfd:\xff\xc0", "\xff\xfe"])
    {
        immutable folder = name.startsWith("memfd:") ? "<memfd>" : "<other_or_unknown>";
        auto inode = h.add(h.image.inode(h.shm, 100 + i, 0),
            [shm1, folder, format("%s [1:%s]", name, 100 + i)]);
        h.image.detached(h.shm, name, inode);
    }
    auto run = scan(h.system);
    foreach (i, mapping; h.mappings)
        assert(run.path(mapping) == h.paths[i], format("%s", run.path(mapping)));
    assert(run.gaps.length == 0);
}

unittest // Labels and notes keep any bytes of a mount point, a source and a filesystem's names.
{
    auto h = healthy();
    h.image.filesystem(8, 33, "s\xff", "x\xc0");
    auto run = scan(h.system, null, null, "1 0 8:1 / /m\xff rw - ext4 /dev/\xff rw\n" ~
        "2 0 8:33 /r\xc0 /n\xfe rw - x\xc0 \xff rw\n");
    auto label(ulong minor)
    {
        return run.tree.nodes[run.devices[makeDevice(8, minor)]].part.name;
    }
    assert(label(1) == "sda1: /m\xff (ext4)");
    assert(label(33) == "s\xff: /n\xfe (x\xc0)");
    assert(run.notes[run.devices[makeDevice(8, 33)]]
        == "Device 8:33. Mounted at /n\xfe. Paths below start at the filesystem root.");
}

unittest // Without Btrfs types, a Btrfs filesystem says what is not told apart.
{
    auto h = healthy();
    foreach (types; [true, false])
    {
        if (!types)
            h.system.layout.btrfs.nullify();
        auto run = scan(h.system);
        assert(run.lacksBtrfsTypes == !types);
        auto btrfs = run.devices[makeDevice(0, 30)];
        foreach (node, note; run.notes)
            assert(note.canFind(untoldBtrfs) == (!types
                && (node == btrfs || run.tree.nodes[node].parent == btrfs)));
        if (types)
            continue;
        assert(run.notes[btrfs] == "Device 0:30. Mounted at /data." ~
            " Paths below start at the filesystem root. " ~ untoldBtrfs, run.notes[btrfs]);
        // Where the metadata went.
        auto entry = run.byMapping[h.image.mapping(h.metadata)].node;
        assert(run.tree.nodes[entry].part.name == "<not identified>");
        assert(run.notes.get(entry, null) == untoldBtrfs);
    }
}

unittest // A Btrfs file whose subvolume cannot be read is under its filesystem, and counted.
{
    // The root can also be no pointer: tagged, unaligned or zero.
    enum Damage { pointer, id, zero, tagged, unaligned, noRoot }
    foreach (damage; [EnumMembers!Damage])
    {
        auto h = healthy();
        auto nameless = h.add(h.image.inode(h.btrfs, 300, 1, 259), null);
        auto btrfs = h.layout.btrfs.get;
        auto pointer = nameless - btrfs.vfsInode + btrfs.root;
        immutable root = h.image.get(pointer);
        auto id = root + btrfs.rootId;
        Fault[] faults;
        final switch (damage)
        {
            case Damage.pointer:
                faults = [KernelImage.fault(pointer, 8, -EFAULT)];
                break;
            case Damage.id:
                faults = [KernelImage.fault(id, 8, -EFAULT)];
                break;
            case Damage.zero:
                h.image.put(id, 0UL);
                break;
            case Damage.tagged:
            case Damage.unaligned:
                // What would be read there is an ID too.
                h.image.put(id, 0x0103_0103_0103_0103UL);
                h.image.put(pointer, root + (damage == Damage.tagged ? 1 : 4));
                break;
            case Damage.noRoot:
                h.image.put(pointer, 0UL);
                break;
        }
        auto run = scan(h.system, faults);
        auto mapping = h.image.mapping(nameless);
        assert(run.path(mapping) == [btrfs30, "<not identified>"], run.path(mapping).to!string);
        assert(run.counts == [unnamed: h.pages[$ - 1], unplaced: h.pages[$ - 1]],
            run.counts.to!string);
    }
}

unittest // An inode that is reused while its subvolume is read is counted as changed.
{
    auto h = healthy();
    auto nameless = h.add(h.image.inode(h.btrfs, 300, 1, 259), null);
    auto btrfs = h.layout.btrfs.get;
    auto id = h.image.get(nameless - btrfs.vfsInode + btrfs.root) + btrfs.rootId;
    immutable offset = KernelImage.fileOffset + (id - KernelImage.base);
    size_t reused;
    auto run = scan(h.system, null, (disk) {
        disk.beforeRead = (at, length) {
            if (at <= offset && offset < at + length)
            {
                ++reused;
                h.image.put(nameless + h.layout.inode.generation, 2u);
            }
        };
    });
    assert(reused == 1);
    assert(h.image.mapping(nameless) !in run.byMapping);
    assert(run.counts == [changed: h.pages[$ - 1]], run.counts.to!string);
}

unittest // A Btrfs inode whose root changes while its subvolume is read is under no subvolume.
{
    auto h = healthy();
    auto nameless = h.add(h.image.inode(h.btrfs, 300, 1, 259), null);
    auto btrfs = h.layout.btrfs.get;
    auto pointer = nameless - btrfs.vfsInode + btrfs.root;
    auto root = h.image.get(pointer);
    auto other = h.image.get(h.image.inode(h.btrfs, 301, 1, 260) - btrfs.vfsInode + btrfs.root);
    immutable offset = KernelImage.fileOffset + (root + btrfs.rootId - KernelImage.base);
    size_t changes;
    // Only the pointer changes; the inode itself stays as it was.
    auto run = scan(h.system, null, (disk) {
        disk.beforeRead = (at, length) {
            if (at <= offset && offset < at + length)
            {
                ++changes;
                h.image.put(pointer, other);
            }
        };
    });
    assert(changes == 1);
    auto mapping = h.image.mapping(nameless);
    assert(run.path(mapping) == [btrfs30, "<not identified>"], run.path(mapping).to!string);
    assert(run.counts == [unnamed: h.pages[$ - 1], unplaced: h.pages[$ - 1]],
        run.counts.to!string);
}

unittest // A directory of one filesystem is no parent for a file of another.
{
    // Whichever of the two files is named first.
    foreach (foreignFirst; [false, true])
    {
        System system;
        system.layout = testLayout;
        system.image = KernelImage.create();
        auto first = system.image.filesystem(8, 1, "sda1", "ext4");
        auto second = system.image.filesystem(8, 17, "sdc1", "xfs");
        auto directory = system.image.dentry(system.image.root(first), "d");
        auto own = system.image.inode(first, 10);
        system.image.dentry(directory, "own", own);
        auto foreign = system.image.inode(second, 11);
        auto leaf = system.image.dentry(system.image.root(second), "foreign", foreign);
        system.image.put(leaf + system.layout.dentry.parent, directory);
        foreach (i; 0 .. 2)
            if (i == foreignFirst)
                system.add(own, [disk81, "d", "own [2049:10]"]);
            else
                system.add(foreign, null);

        auto run = scan(system);
        assert(run.path(system.image.mapping(own)) == [disk81, "d", "own [2049:10]"],
            run.path(system.image.mapping(own)).to!string);
        assert(run.path(system.image.mapping(foreign))
            == ["sdc1: not mounted (xfs)", "<not identified>"],
            run.path(system.image.mapping(foreign)).to!string);
        assert(run.counts == [unfollowed: system.pages[foreignFirst ? 0 : 1]],
            run.counts.to!string);
    }
}

unittest // Many files in many directories, taken in several passes.
{
    System system;
    system.layout = testLayout;
    system.image = KernelImage.create();
    auto fs = system.image.filesystem(8, 1, "sda1", "ext4");
    ulong[] directories = [system.image.root(fs)];
    string[][] names = [[disk81]];
    foreach (i; 1 .. 300)
    {
        auto parent = i / 7;
        directories ~= system.image.dentry(directories[parent], format("d%s", i));
        names ~= names[parent] ~ format("d%s", i);
    }
    foreach (i; 0 .. 5000)
    {
        auto directory = i % directories.length;
        auto inode = system.add(system.image.inode(fs, 1000 + i),
            names[directory] ~ format("f%s [2049:%s]", i, 1000 + i));
        system.image.dentry(directories[directory], format("f%s", i), inode);
    }
    auto run = scan(system, null, null, mountinfo, 3);
    foreach (i, mapping; system.mappings)
        assert(run.path(mapping) == system.paths[i]);
    assert(run.gaps.length == 0);
    assert(run.steps == 3 * system.mappings.length + directories.length - 1);
    assert(run.reports > 6);
    assert(run.reads <= readBound(system));
    // Each directory is read once, not once for each file in it.
    assert(run.reads < 3 * 5000 + 2 * 300 + 100, format("%s reads", run.reads));
}

unittest // Whichever word of memory cannot be read, every file is named or counted.
{
    size_t[string] seen;
    size_t thrown;
    immutable words = healthy().image.heap.length / 8;
    foreach (word; 0 .. words)
        foreach (result; [ptrdiff_t(-EFAULT), -EIO, 0])
        {
            auto h = healthy();
            auto address = KernelImage.base + 8 * word;
            Run run;
            try
                run = scan(h.system, [KernelImage.fault(address, 8, result)]);
            catch (KernelDataException)
            {
                // Only where the list of filesystems cannot be begun.
                assert(address == h.image.symbols.superBlocks, format("word %s", word));
                ++thrown;
                continue;
            }
            assertAccounted(h.system, run);
            assert(run.reads <= readBound(h.system));
            foreach (gap; run.gaps)
                ++seen[gap.reason];
        }
    assert(thrown == 3);
    foreach (reason; [unreadable, changed, unnamed, nameUnread, unfollowed, incomplete])
        assert(reason in seen, reason);
}

unittest // Each failed read is counted under the reason for it.
{
    auto h = healthy();
    long pagesOf(ulong[] inodes...)
    {
        long result;
        foreach (i, mapping; h.mappings)
            foreach (inode; inodes)
                if (mapping == h.image.mapping(inode))
                    result += h.pages[i];
        return result;
    }
    void expect(ulong address, size_t length, long[string] gaps)
    {
        auto run = scan(h.system, [KernelImage.fault(address, length, -EFAULT)]);
        assert(run.counts == gaps, format("%s, expected %s", run.counts, gaps));
        assertAccounted(h.system, run);
    }
    expect(h.nested, 8, [unreadable: pagesOf(h.nested)]);
    // The dentry of the only file in lib that has no other.
    auto aliases = h.image.get(h.nested + h.layout.inode.aliases);
    expect(aliases - h.layout.dentry.alias_, 8, [nameUnread: pagesOf(h.nested)]);
    expect(h.lib, 8, [unfollowed: pagesOf(h.nested, h.linked)]);
}

unittest // All-zero memory is no list of filesystems, and no inode.
{
    auto h = healthy();
    assertThrown!KernelDataException(scan(h.system, null, null, mountinfo, 2, {
        h.image.heap[] = 0;
    }));

    // With the list left, every inode is not what it should be.
    auto inodesGone = healthy();
    foreach (mapping; inodesGone.mappings)
    {
        auto inode = mapping - inodesGone.layout.inode.data;
        inodesGone.image.heap[cast(size_t)(inode - KernelImage.base)
            .. cast(size_t)(inode - KernelImage.base) + inodesGone.layout.inode.size] = 0;
    }
    auto run = scan(inodesGone.system);
    assert(run.counts == [changed: inodesGone.pages.sum]);
    assert(run.byMapping.length == 0);
}

unittest // Words that are no pointer to an inode are counted as changed.
{
    auto h = healthy();
    immutable good = h.image.mapping(h.nested);
    // Null, a user address, tagged, unmapped and in the middle of something.
    ulong[] garbage = [0, 0x7fff_f000_0000, good | 1, good | 3, 0xffff_ffff_ffff_f000, good + 8];
    foreach (word; garbage)
    {
        h.system.mappings ~= word;
        h.system.pages ~= 1;
        h.system.paths ~= null;
        h.system.kinds ~= FileClass.data;
    }
    auto run = scan(h.system);
    // What is in no segment cannot be read; the rest is no inode.
    assert(run.counts == [changed: long(garbage.length) - 1, unreadable: 1L], run.counts.to!string);
    foreach (word; garbage)
        assert(word !in run.byMapping);
    assertAccounted(h.system, run);
}

unittest // An inode that does not hold up is not used.
{
    static struct Damage
    {
        uint offset;
        ulong value;
    }
    auto layout = testLayout.inode;
    foreach (damage; [Damage(layout.host, 0), Damage(layout.host, KernelImage.base),
            Damage(layout.nrpages, 0), Damage(layout.sb, 0),
            Damage(layout.sb, KernelImage.base + 64), Damage(layout.sb, 0xdead_beef)])
    {
        auto h = healthy();
        h.image.put(h.nested + damage.offset, damage.value);
        auto run = scan(h.system);
        assert(run.counts == [changed: h.pages[0]], format("%s: %s", damage, run.counts));
        assert(h.image.mapping(h.nested) !in run.byMapping);
    }
}

unittest // An inode that is reused while its file is named is not.
{
    auto layout = testLayout.inode;
    foreach (offset; [layout.ino, layout.generation, layout.sb, layout.nrpages, layout.host])
    {
        auto h = healthy();
        auto run = scan(h.system, null, (disk) {
            // Another superblock that there is, for `sb`.
            h.image.put(h.nested + offset,
                offset == layout.sb ? h.other : h.image.get(h.nested + offset) + 8);
            if (offset == layout.nrpages)
                h.image.put(h.nested + offset, 0UL);
        });
        assert(run.counts == [changed: h.pages[0]], format("offset %s: %s", offset, run.counts));
        assert(h.image.mapping(h.nested) !in run.byMapping);
        assertAccounted(h.system, run);
    }

    // It can also become unreadable, and a change of what is no identity is none.
    auto h = healthy();
    auto run = scan(h.system, null, (disk) {
        disk.faults = [KernelImage.fault(h.nested, 8, -EFAULT)];
    });
    assert(run.counts == [unreadable: h.pages[0]]);
    run = scan(h.system, null, (disk) { h.image.put(h.nested + layout.nrpages, 2UL); });
    assert(run.gaps.length == 0);
}

unittest // A dentry or name that does not hold up is a name that could not be read.
{
    auto layout = testLayout.dentry;
    static struct Damage
    {
        uint offset;
        ulong value;
        uint width;
    }
    foreach (damage; [
        Damage(layout.name, 0, 8), Damage(layout.name, 0x1000, 8),
        Damage(layout.name, KernelImage.base + (1 << 30), 8),
        Damage(layout.nameLength, 0, 4), Damage(layout.nameLength, 3, 4),
        Damage(layout.nameLength, 5, 4), Damage(layout.nameLength, maxNameLength + 1, 4),
        Damage(layout.nameLength, uint.max, 4), Damage(layout.inode, 0, 8),
        Damage(layout.sb, 0, 8), Damage(layout.alias_ + 8, KernelImage.base, 8)])
    {
        auto h = healthy();
        auto dentry = h.image.get(h.nested + h.layout.inode.aliases) - layout.alias_;
        if (damage.width == 4)
            h.image.put(dentry + damage.offset, cast(uint) damage.value);
        else
            h.image.put(dentry + damage.offset, damage.value);
        auto run = scan(h.system);
        assert(run.counts == [nameUnread: h.pages[0]], format("%s: %s", damage, run.counts));
        assert(run.path(h.image.mapping(h.nested)) == [disk81, "<not identified>"]);
        assert(run.reads <= readBound(h.system));
    }
}

private enum maxNameLength = 4096;

unittest // A file that the kernel holds no name of is told apart from an unread name.
{
    auto h = healthy();
    h.image.put(h.nested + h.layout.inode.aliases, 0UL);
    auto run = scan(h.system);
    assert(run.counts == [unnamed: h.pages[0]], run.counts.to!string);
    assert(run.path(h.image.mapping(h.nested)) == [disk81, "<not identified>"]);

    // An unread name is still only of the file if the inode has not changed.
    auto other = healthy();
    auto aliases = other.image.get(other.nested + other.layout.inode.aliases);
    run = scan(other.system,
        [KernelImage.fault(aliases - other.layout.dentry.alias_, 8, -EFAULT)], (disk) {
            other.image.put(other.nested + other.layout.inode.ino, 99UL);
        });
    assert(run.counts == [changed: other.pages[0]], run.counts.to!string);
}

unittest // Names of the longest length and every byte but 0 and slash are kept.
{
    auto h = healthy();
    auto longest = "a".replicate(maxNameLength);
    auto odd = "x\x1b[31m\ny\xff\xc0\u202e%41 \\";
    foreach (i, name; [longest, odd])
    {
        auto inode = h.add(h.image.inode(h.disk, 100 + i),
            [disk81, "usr", format("%s [2049:%s]", name, 100 + i)]);
        h.image.dentry(h.usr, name, inode);
    }
    auto run = scan(h.system);
    foreach (i, mapping; h.mappings)
        assert(run.path(mapping) == h.paths[i]);
    assert(run.gaps.length == 0);
}

unittest // A directory named as an entry that is made here is told apart from it.
{
    auto h = healthy();
    foreach (i, name; ["<metadata>", "<deleted, still open>", "<3 smaller files>",
            "<not identified>", "<name not kept>", "<subvolume 5>", "<none>",
            "<block device 8:2>", "<memfd>", "<sysv>", "<other_or_unknown>", "x [2049:10]"])
    {
        auto directory = h.image.dentry(h.image.root(h.disk), name);
        auto inode = h.add(h.image.inode(h.disk, 100 + i), [disk81,
            name.startsWith("<") ? "/" ~ name : name ~ "/", format("f [2049:%s]", 100 + i)]);
        h.image.dentry(directory, "f", inode);
    }
    auto run = scan(h.system);
    foreach (i, mapping; h.mappings)
        assert(run.path(mapping) == h.paths[i]);
}

unittest // A list of dentries is followed for a bounded number of them.
{
    auto layout = testLayout;
    foreach (count; [2, 15, 16, 17, 40])
    {
        auto h = healthy();
        auto inode = h.add(h.image.inode(h.disk, 100), [disk81, "usr", "live [2049:100]"]);
        // All removed but the last: the one that lookups find is the one to take.
        foreach (i; 0 .. count - 1)
            h.image.dentry(h.usr, format("old%s", i), inode, false);
        h.image.dentry(h.usr, "live", inode);
        auto run = scan(h.system);
        auto path = run.path(h.image.mapping(inode));
        if (count <= 16)
        {
            assert(path == h.paths[$ - 1], format("%s: %s", count, path));
            assert(run.gaps.length == 0);
        }
        else
        {
            // Past the bound, only removed ones were seen, of a file that is not.
            assert(path == [disk81, "<not identified>"], format("%s: %s", count, path));
            assert(run.counts == [unfollowed: h.pages[$ - 1]]);
        }
        assert(run.reads <= readBound(h.system));
    }
}

unittest // A list of dentries that goes round, or astray, ends.
{
    auto layout = testLayout;
    foreach (next; ["itself", "back", "nowhere", "garbage"])
    {
        auto h = healthy();
        auto inode = h.add(h.image.inode(h.disk, 100), null);
        auto first = h.image.dentry(h.usr, "one", inode, false) + layout.dentry.alias_;
        auto second = h.image.dentry(h.usr, "two", inode, false) + layout.dentry.alias_;
        h.image.put(second, next == "itself" ? second : next == "back" ? first
            : next == "nowhere" ? KernelImage.base + (1 << 30) : 0x1234UL);
        auto run = scan(h.system);
        assert(run.counts == [nameUnread: h.pages[$ - 1]], format("%s: %s", next, run.counts));
        assert(run.reads <= readBound(h.system));
    }
}

/// A file below `depth` directories of the first filesystem.
private ulong below(ref Healthy h, size_t depth, ref ulong[] directories, ref string[] names)
{
    auto at = h.image.root(h.disk);
    names = [disk81];
    foreach (i; 0 .. depth)
    {
        at = h.image.dentry(at, "d");
        directories ~= at;
        names ~= "d";
    }
    auto inode = h.add(h.image.inode(h.disk, 100), null);
    h.image.dentry(at, "deep", inode);
    names ~= "deep [2049:100]";
    return inode;
}

unittest // Paths are followed to a bounded depth.
{
    foreach (depth; [2048, 2049])
    {
        auto h = healthy();
        ulong[] directories;
        string[] names;
        auto inode = below(h, depth, directories, names);
        auto run = scan(h.system);
        auto path = run.path(h.image.mapping(inode));
        if (depth <= maxDepth)
        {
            assert(path == names);
            assert(run.gaps.length == 0);
        }
        else
        {
            assert(path == [disk81, "<not identified>"]);
            assert(run.counts == [unfollowed: h.pages[$ - 1]]);
        }
        assert(run.reads <= readBound(h.system));
    }
}

unittest // The limit on depth does not depend on which file is named first.
{
    // The ancestor at the limit, or well within it, of a directory beyond it.
    foreach (shallowDepth; [100, maxDepth])
        foreach (deepDepth; [maxDepth + 1, maxDepth + 50])
            foreach (deepFirst; [true, false])
            {
                auto h = healthy();
                auto at = h.image.root(h.disk);
                ulong shallow;
                string[] names;
                foreach (i; 0 .. deepDepth)
                {
                    at = h.image.dentry(at, "d");
                    if (i < shallowDepth)
                    {
                        shallow = at;
                        names ~= "d";
                    }
                }
                ulong deep, inode;
                void addDeep()
                {
                    deep = h.add(h.image.inode(h.disk, 100), null);
                    h.image.dentry(at, "deep", deep);
                }
                void addShallow()
                {
                    inode = h.add(h.image.inode(h.disk, 101),
                        disk81 ~ names ~ "f [2049:101]");
                    h.image.dentry(shallow, "f", inode);
                }
                // Files are named in the order they are added in.
                if (deepFirst)
                {
                    addDeep();
                    addShallow();
                }
                else
                {
                    addShallow();
                    addDeep();
                }
                auto context = format("%s %s %s", shallowDepth, deepDepth, deepFirst);
                auto run = scan(h.system);
                assert(run.path(h.image.mapping(deep)) == [disk81, "<not identified>"], context);
                assert(run.path(h.image.mapping(inode)) == h.paths[$ - (deepFirst ? 1 : 2)],
                    context);
                assert(run.counts == [unfollowed: h.pages[$ - (deepFirst ? 2 : 1)]], context);
            }
}

unittest // A chain of parents that does not lead to the root is not followed.
{
    auto layout = testLayout.dentry;
    static immutable cases = ["cycle", "itself", "not found by lookups", "other filesystem",
        "slash", "unreadable", "garbage", "too long a name"];
    foreach (damage; cases)
    {
        auto h = healthy();
        ulong[] directories;
        string[] names;
        auto inode = below(h, 4, directories, names);
        auto directory = directories[1];
        switch (damage)
        {
            case "cycle": h.image.put(directories[0] + layout.parent, directories[3]); break;
            case "itself": h.image.put(directory + layout.parent, directory); break;
            case "not found by lookups": h.image.put(directory + layout.hashPprev, 0UL); break;
            case "other filesystem": h.image.put(directory + layout.sb, h.other); break;
            case "slash": h.image.text(h.image.get(directory + layout.name), "/"); break;
            case "unreadable": h.image.put(directory + layout.parent, KernelImage.base + (1 << 30));
                break;
            case "garbage": h.image.put(directory + layout.parent, 0x5555UL); break;
            case "too long a name": h.image.put(directory + layout.nameLength, 100_000u); break;
            default: assert(false);
        }
        auto run = scan(h.system);
        assert(run.path(h.image.mapping(inode)) == [disk81, "<not identified>"], damage);
        assert(run.counts == [unfollowed: h.pages[$ - 1]], format("%s: %s", damage, run.counts));
        assert(run.reads <= readBound(h.system), damage);
    }
}

unittest // An invalid filesystem root cannot complete a path.
{
    foreach (test; 0 .. 3)
    {
        auto system = System(KernelImage.create(), testLayout);
        auto fs = system.image.filesystem(8, 1, "sda1", "ext4");
        auto root = system.image.root(fs);
        auto parent = test == 1 ? system.image.dentry(root, "dir") : root;
        auto inode = system.add(system.image.inode(fs, 10), [disk81, "<not identified>"]);
        auto leaf = system.image.dentry(parent, "file", inode);
        immutable badRoot = test == 2 ? 0xdead_beefUL : 0UL;
        system.image.put(fs + system.layout.super_.root, badRoot);
        system.image.put((test == 1 ? parent : leaf) + system.layout.dentry.parent, badRoot);

        auto run = scan(system);
        assert(run.path(system.image.mapping(inode)) == system.paths[0]);
        assert(run.counts == [unfollowed: system.pages[0]]);
    }
}

unittest // A removed file is named through removed directories.
{
    auto h = healthy();
    auto directory = h.image.dentry(h.usr, "old", 0, false);
    auto inode = h.add(h.image.inode(h.disk, 100, 0),
        [disk81, "<deleted, still open>", "usr", "old", "f [2049:100]"]);
    h.image.dentry(directory, "f", inode, false);
    auto run = scan(h.system);
    assert(run.path(h.image.mapping(inode)) == h.paths[$ - 1]);
    assert(run.gaps.length == 0);
}

unittest // Random memory is counted or refused, within a bounded number of reads.
{
    auto random = Mt19937(20261223);
    size_t named, lost, refused;
    foreach (trial; 0 .. 3000)
    {
        auto h = healthy();
        immutable words = h.image.heap.length / 8;
        void damage()
        {
            foreach (i; 0 .. uniform(1, 12, random))
            {
                auto at = KernelImage.base + 8 * uniform(0, words, random);
                auto within = KernelImage.base + 8 * uniform(0, words, random);
                h.image.put(at, [0UL, 1, ulong.max, within, within + 1, KernelImage.base + 8 * words,
                    h.image.get(within), uniform!ulong(random), 0xffff_ffff_ffff_fff8,
                    h.image.get(at) + 8][uniform(0, 10, random)]);
            }
        }
        Run run;
        try
            run = scan(h.system, null, null, mountinfo, 2, &damage);
        catch (KernelDataException)
        {
            ++refused;
            continue;
        }
        long missing, counted;
        foreach (i, mapping; h.mappings)
            if (mapping !in run.byMapping || run.path(mapping)[$ - 1] == "<not identified>")
                missing += h.pages[i];
        foreach (gap; run.gaps)
            // Lost subvolumes are of pages that another gap holds.
            if (!filesystemGaps.canFind(gap.reason) && gap.reason != unplaced)
                counted += gap.count;
        assert(run.counts.get(unplaced, 0) <= missing, format("trial %s", trial));
        assert(counted == missing, format("trial %s", trial));
        assert(run.steps >= 3 * h.mappings.length);
        // At most: every file's chain of parents, and a list of 64 superblocks.
        assert(run.reads <= 4 + 4 * 64 + h.mappings.length * (38 + 2 * maxDepth),
            format("trial %s: %s reads", trial, run.reads));
        named += run.byMapping.length;
        lost += missing != 0;
    }
    assert(named > 10_000 && lost > 1000 && refused > 10,
        format("%s %s %s", named, lost, refused));
}

/// The superblocks as `readSuperblocks` lists them.
private Superblocks listed(ref KernelImage image, out size_t reads, Fault[] faults = null)
{
    auto disk = image.disk();
    Reader!FakeFile reader;
    openOn(reader, &disk);
    disk.faults = faults;
    auto result = readSuperblocks(reader, testLayout, image.symbols);
    reads = disk.calls;
    return result;
}

private struct Listed
{
    /// `count` filesystems; `damage` changes their linked list.
    static void check(size_t count, scope void delegate(ref KernelImage) damage,
        size_t expected, bool complete)
    {
        auto image = KernelImage.create();
        foreach (i; 0 .. count)
            image.filesystem(0, cast(uint) i + 1, "tmpfs", "tmpfs");
        auto disk = image.disk();
        damage(image);
        Reader!FakeFile reader;
        openOn(reader, &disk);
        auto result = readSuperblocks(reader, testLayout, image.symbols);
        assert(result.list.length == expected, format("%s, expected %s", result.list.length,
            expected));
        assert(result.complete == complete);
        foreach (i, ref entry; result.list)
            assert(entry.address == image.superblocks[i]);
        // For each: the superblock, its type and the type's name.
        assert(disk.calls <= 4 + 3 * (expected + 1), format("%s reads", disk.calls));
    }
}

unittest // The list of filesystems ends at the first node that does not fit.
{
    auto list = testLayout.super_.list;
    ulong node(ref KernelImage image, size_t i)
    {
        return image.superblocks[i] + list;
    }
    Listed.check(4, (ref image) {}, 4, true);
    Listed.check(0, (ref image) {
        image.put(image.symbols.superBlocks, image.symbols.superBlocks);
    }, 0, true);
    // Round to an earlier node, to itself, astray, and not linked back.
    Listed.check(4, (ref image) { image.put(node(image, 3), node(image, 1)); }, 4, false);
    Listed.check(4, (ref image) { image.put(node(image, 2), node(image, 2)); }, 3, false);
    Listed.check(4, (ref image) { image.put(node(image, 2), 0x1001UL); }, 3, false);
    Listed.check(4, (ref image) { image.put(node(image, 2), 0UL); }, 3, false);
    Listed.check(4, (ref image) { image.put(node(image, 2), KernelImage.base + (1 << 30)); },
        3, false);
    Listed.check(4, (ref image) { image.put(node(image, 2) + 8, node(image, 0)); }, 2, false);
}

unittest // The list of filesystems is followed for a bounded number of nodes.
{
    enum limit = 65_536;
    Listed.check(limit, (ref image) {}, limit, true);
    Listed.check(limit + 5, (ref image) {}, limit, false);
}

unittest // Filesystems whose type cannot be told count to the bound, too.
{
    enum limit = 65_536;
    auto image = KernelImage.create();
    foreach (i; 0 .. limit + 100)
        image.filesystem(0, i + 1, "tmpfs", "tmpfs");
    foreach (sb; image.superblocks)
        image.put(sb + testLayout.super_.type, 0UL);
    size_t reads;
    auto result = listed(image, reads);
    assert(result.list.length == 0);
    assert(!result.complete);
    assert(reads <= limit + 4, format("%s reads", reads));
}

unittest // A list that cannot be begun throws.
{
    auto image = KernelImage.create();
    image.filesystem(8, 1, "sda1", "ext4");
    size_t reads;
    assertThrown!KernelDataException(listed(image, reads,
        [KernelImage.fault(image.symbols.superBlocks, 8, -EFAULT)]));
}

/// Where the reads of a superblock's type go.
private Fault typePointerFault(ref KernelImage image, ulong sb)
{
    auto type = image.get(sb + testLayout.super_.type);
    return KernelImage.fault(type + testLayout.super_.typeName, 8, -EFAULT);
}

private Fault typeNameFault(ref KernelImage image, ulong sb)
{
    auto type = image.get(sb + testLayout.super_.type);
    return KernelImage.fault(image.get(type + testLayout.super_.typeName), 32, -EFAULT);
}

unittest // A filesystem whose type name cannot be read is left out and counted.
{
    foreach (i, fault; [&typePointerFault, &typeNameFault])
    {
        auto image = KernelImage.create();
        auto first = image.filesystem(8, 1, "sda1", "ext4");
        auto lost = image.filesystem(8, 17, "sdb1", "xfs");
        auto last = image.filesystem(0, 40, "tmpfs", "tmpfs");
        size_t reads;
        auto result = listed(image, reads, [fault(image, lost)]);
        assert(result.list.map!(s => s.address).array == [first, last], format("%s", i));
        assert(result.complete && result.untyped == 1 && !result.unlocatedMetadata);
    }
    // No pointer to a type, and two of one type that share what cannot be read.
    auto image = KernelImage.create();
    auto bare = image.filesystem(8, 1, "sda1", "ext4");
    auto one = image.filesystem(8, 17, "sdb1", "xfs");
    image.filesystem(8, 33, "sdc1", "xfs");
    image.put(bare + testLayout.super_.type, 0x1000UL);
    size_t reads;
    auto result = listed(image, reads, [typeNameFault(image, one)]);
    assert(result.list.length == 0 && result.complete && result.untyped == 3);
}

/// A Btrfs of an image, damaged by `damage`, and the faults that it gives.
private Superblocks listedBtrfs(FileLayout layout,
    scope Fault[] function(ref KernelImage image, ulong sb) damage, string type = "btrfs")
{
    auto image = KernelImage.create();
    auto sb = image.filesystem(0, 30, "sdb", type);
    image.btreeInode(sb, image.inode(sb, 1));
    auto disk = image.disk();
    auto faults = damage(image, sb);
    Reader!FakeFile reader;
    openOn(reader, &disk);
    disk.faults = faults;
    return readSuperblocks(reader, layout, image.symbols);
}

unittest // A Btrfs whose metadata inode cannot be found is listed, without one, and counted.
{
    static ulong info(ref KernelImage image, ulong sb)
    {
        return image.get(sb + testLayout.super_.fsInfo);
    }
    static ulong at(ref KernelImage image, ulong sb)
    {
        return info(image, sb) + testLayout.btrfs.get.btreeInode;
    }
    auto damages = [
        // The read of the inode's address fails.
        (ref KernelImage image, ulong sb) => [KernelImage.fault(at(image, sb), 8, -EFAULT)],
        // s_fs_info, then the inode's address, is no pointer of the kernel.
        (ref KernelImage image, ulong sb) {
            image.put(sb + testLayout.super_.fsInfo, 0UL);
            return (Fault[]).init;
        },
        (ref KernelImage image, ulong sb) {
            image.put(sb + testLayout.super_.fsInfo, 0x1000UL);
            return (Fault[]).init;
        },
        (ref KernelImage image, ulong sb) {
            image.put(at(image, sb), 0UL);
            return (Fault[]).init;
        },
        (ref KernelImage image, ulong sb) {
            image.put(at(image, sb), 0x1000UL);
            return (Fault[]).init;
        },
    ];
    foreach (i, damage; damages)
    {
        auto result = listedBtrfs(testLayout, damage);
        assert(result.complete && result.list.length == 1 && !result.list[0].btreeInode,
            format("%s", i));
        assert(result.unlocatedMetadata == 1 && !result.untyped, format("%s", i));
        // Nothing is looked for without Btrfs types, or in another filesystem.
        auto untold = testLayout;
        untold.btrfs.nullify();
        foreach (other; [listedBtrfs(untold, damage), listedBtrfs(testLayout, damage, "ext4")])
            assert(other.list.length == 1 && !other.list[0].btreeInode
                && !other.unlocatedMetadata, format("%s", i));
    }
    auto sound = listedBtrfs(testLayout, function(ref KernelImage image, ulong sb) => (Fault[]).init);
    assert(sound.list[0].btreeInode && !sound.unlocatedMetadata && !sound.untyped);
}

unittest // Filesystems left out, and Btrfs ones without their metadata, are gaps.
{
    auto image = KernelImage.create();
    auto lost = image.filesystem(8, 17, "sdc1", "xfs");
    image.filesystem(8, 18, "sdc2", "xfs");
    // Two Btrfs without s_fs_info, and one with.
    image.filesystem(0, 30, "sdb", "btrfs");
    image.filesystem(0, 31, "sdd", "btrfs");
    auto sound = image.filesystem(0, 32, "sde", "btrfs");
    image.btreeInode(sound, image.inode(sound, 1));

    Gap[] gaps(Fault[] faults)
    {
        auto disk = image.disk();
        Reader!FakeFile reader;
        openOn(reader, &disk);
        disk.faults = faults;
        FileTree tree;
        return listFilesystems(reader, testLayout, image.symbols, "", tree).gaps;
    }
    auto found = gaps([typeNameFault(image, lost)]);
    assert(found == [Gap("Filesystems whose type could not be read", 2),
        Gap("Btrfs filesystems whose metadata could not be told apart", 2)],
        format("%s", found));
}

unittest // An unaligned parent cannot reuse the cached path of a removed file's directory.
{
    auto h = healthy();
    auto directory = h.image.dentry(h.usr, "old");
    auto removed = h.add(h.image.inode(h.disk, 100, 0), []);
    h.image.dentry(directory, "removed", removed, false);

    // Live file with leaf.parent = directory | 1.
    auto live = h.add(h.image.inode(h.disk, 101), []);
    auto liveLeaf = h.image.dentry(directory, "live", live);
    h.image.put(liveLeaf + h.layout.dentry.parent, directory | 1);

    // Deleted file with leaf.parent = directory | 1.
    auto deletedCorrupt = h.add(h.image.inode(h.disk, 102, 0), []);
    auto deletedLeaf = h.image.dentry(directory, "gone", deletedCorrupt, false);
    h.image.put(deletedLeaf + h.layout.dentry.parent, directory | 1);

    // Directory with d_parent = directory | 1, holding a live file.
    auto sub = h.image.dentry(h.usr, "sub");
    h.image.put(sub + h.layout.dentry.parent, directory | 1);
    auto inSub = h.add(h.image.inode(h.disk, 103), []);
    h.image.dentry(sub, "child", inSub);

    auto run = scan(h.system);
    assert(run.path(h.image.mapping(removed))
        == [disk81, "<deleted, still open>", "usr", "old", "removed [2049:100]"]);
    foreach (inode; [live, deletedCorrupt, inSub])
        assert(run.path(h.image.mapping(inode)) == [disk81, "<not identified>"]);
    assert(run.counts == [unfollowed: h.pages[$ - 3] + h.pages[$ - 2] + h.pages[$ - 1]]);
}

unittest // Container lookups in aliasOf, readInode, readSuperblocks and Btrfs subvolume reject boundary pointers without reading.
{
    enum belowBase = fourLevelKernelFloor - 0x1000;
    enum topBase = ulong.max - 0xfff;

    static void putWord(ubyte[] mem, ulong base, ulong address, ulong value)
    {
        auto at = cast(size_t)(address - base);
        mem[at .. at + 8] = nativeToLittleEndian(value)[];
    }

    static void putU32(ubyte[] mem, ulong base, ulong address, uint value)
    {
        auto at = cast(size_t)(address - base);
        mem[at .. at + 4] = nativeToLittleEndian(value)[];
    }

    auto layout = testLayout;
    auto btrfs = layout.btrfs.get;

    // 1. aliasOf and readInode with member pointer < offset and at fourLevelKernelFloor.
    {
        auto customLayout = layout;
        customLayout.dentry.alias_ = 16;
        auto belowMem = new ubyte[0x2000];
        auto topMem = new ubyte[0x1000];
        auto image = KernelImage.create();
        auto sb = image.filesystem(8, 1, "sda1", "ext4");
        auto ino = image.inode(sb, 10);
        image.link();
        ulong off0 = 64 + 3 * 56;
        ulong off1 = off0 + belowMem.length;
        ulong off2 = off1 + image.heap.length;
        auto core = elfImage([
            Load(belowBase, belowMem.length, off0),
            Load(KernelImage.base, image.heap.length, off1),
            Load(topBase, topMem.length, off2)
        ]) ~ belowMem ~ image.heap ~ topMem;
        auto disk = Disk(core);
        Reader!FakeFile reader;
        openOn(reader, &disk);

        ubyte[maxStructBytes] buf;
        ubyte[maxName + 1] nameBuf;
        Dentry d;
        foreach (bad; [8UL, fourLevelKernelFloor])
        {
            Inode inode = { address: ino, sb: sb, ino: 10, firstAlias: bad };
            disk.calls = 0;
            assert(aliasOf(reader, customLayout.inode, customLayout.dentry, inode, buf[],
                nameBuf[], d) == DentryStatus.changed);
            assert(disk.calls == 0);
        }
        Inode readOut;
        foreach (bad; [8UL, fourLevelKernelFloor])
        {
            disk.calls = 0;
            assert(readInode(reader, layout.inode, bad, buf[], readOut) == InodeStatus.changed);
            assert(disk.calls == 0);
        }
    }

    // 2. readSuperblocks with node < at.list and node == fourLevelKernelFloor.
    foreach (bad; [8UL, fourLevelKernelFloor])
    {
        auto belowMem = new ubyte[0x2000];
        auto topMem = new ubyte[0x1000];
        auto image = KernelImage.create();
        auto sb = image.filesystem(8, 1, "sda1", "ext4");
        auto at = layout.super_;
        auto sbNode = sb + at.list;
        // Put a fake superblock at fourLevelKernelFloor - at.list with valid back-link and type.
        auto fakeSb = fourLevelKernelFloor - at.list;
        putWord(belowMem, belowBase, fakeSb + at.list, image.symbols.superBlocks);
        putWord(belowMem, belowBase, fakeSb + at.list + 8, sbNode);
        putWord(belowMem, belowBase, fakeSb + at.type, image.get(sb + at.type));
        image.link();
        image.put(sbNode, bad);

        ulong off0 = 64 + 3 * 56;
        ulong off1 = off0 + belowMem.length;
        ulong off2 = off1 + image.heap.length;
        auto core = elfImage([
            Load(belowBase, belowMem.length, off0),
            Load(KernelImage.base, image.heap.length, off1),
            Load(topBase, topMem.length, off2)
        ]) ~ belowMem ~ image.heap ~ topMem;
        auto disk = Disk(core);
        Reader!FakeFile reader;
        openOn(reader, &disk);

        auto result = readSuperblocks(reader, layout, image.symbols);
        assert(!result.complete && result.list.length == 1 && result.list[0].address == sb);
        // 3 globals (shm_mnt, blockdev_superblock, super_blocks) + 3 reads for sb; 0 for bad.
        assert(disk.calls == 6, format("%s: %s calls", bad, disk.calls));
    }

    // 3. files.d subvolume: Btrfs inode at fourLevelKernelFloor must not read below the floor.
    {
        auto belowMem = new ubyte[0x2000];
        auto image = KernelImage.create();
        auto fs = image.filesystem(0, 30, "sdb", "btrfs");
        auto rootAddr = image.allocate(24);
        image.put(rootAddr + btrfs.rootId, 256UL);
        // Valid unnamed Btrfs inode at fourLevelKernelFloor, with a valid root below the floor.
        auto at = layout.inode;
        putWord(belowMem, belowBase, fourLevelKernelFloor + at.sb, fs);
        putWord(belowMem, belowBase, fourLevelKernelFloor + at.ino, 500UL);
        putU32(belowMem, belowBase, fourLevelKernelFloor + at.nlink, 1u);
        putU32(belowMem, belowBase, fourLevelKernelFloor + at.generation, 1u);
        putWord(belowMem, belowBase, fourLevelKernelFloor + at.host, fourLevelKernelFloor);
        putWord(belowMem, belowBase, fourLevelKernelFloor + at.nrpages, 1UL);
        putWord(belowMem, belowBase, fourLevelKernelFloor - btrfs.vfsInode + btrfs.root, rootAddr);
        image.link();

        ulong off0 = 64 + 2 * 56;
        ulong off1 = off0 + belowMem.length;
        auto core = elfImage([
            Load(belowBase, belowMem.length, off0),
            Load(KernelImage.base, image.heap.length, off1)
        ]) ~ belowMem ~ image.heap;
        auto disk = Disk(core);
        auto readers = new Reader!FakeFile[1];
        openOn(readers[0], &disk);

        auto named = new NamedFiles;
        scope(exit) named.release();
        auto filesystems = listFilesystems(readers[0], layout, image.symbols, mountinfo,
            named.tree);
        disk.calls = 0;
        immutable mapping = fourLevelKernelFloor + at.data;
        nameFiles(named, readers, layout, filesystems, [mapping], [7L], (WorkerJob[] jobs) {
            foreach (job; jobs)
                job.run(job.data);
        }, (steps, remaining) {});
        assert(named.tree.path(named.byMapping[mapping].node).map!(p => p.name).array
            == [btrfs30, "<not identified>"]);
        long[string] got;
        foreach (gap; named.gaps)
            got[gap.reason] = gap.count;
        assert(got == [unnamed: 7L, unplaced: 7L], format("%s", got));
        // Only the two readInode calls (Pass.files and Pass.verify); zero reads in subvolume.
        assert(disk.calls == 2, format("%s calls", disk.calls));
    }
}

unittest // A file_system_type.name pointer below the four-level half is not read; unaligned valid ones are.
{
    enum belowBase = fourLevelKernelFloor - 0x1000;
    auto belowMem = new ubyte[0x1000];
    belowMem[0 .. 5] = cast(const(ubyte)[]) "ext4\0";
    belowMem[3 .. 8] = cast(const(ubyte)[]) "ext4\0";

    foreach (badName; [belowBase, belowBase + 3])
    {
        auto image = KernelImage.create();
        auto sb = image.filesystem(8, 1, "sda1", "ext4");
        auto at = testLayout.super_;
        auto type = image.get(sb + at.type);
        image.put(type + at.typeName, badName);
        image.link();

        ulong off0 = 64 + 2 * 56;
        ulong off1 = off0 + belowMem.length;
        auto core = elfImage([
            Load(belowBase, belowMem.length, off0),
            Load(KernelImage.base, image.heap.length, off1)
        ]) ~ belowMem ~ image.heap;
        auto disk = Disk(core);
        Reader!FakeFile reader;
        openOn(reader, &disk);

        auto result = readSuperblocks(reader, testLayout, image.symbols);
        assert(result.complete && result.list.length == 0 && result.untyped == 1);
        // 3 globals + sb + typeName word; name string itself is never read.
        assert(disk.calls == 5, format("%s calls", disk.calls));
    }

    // An unaligned string pointer in the four-level kernel half is accepted.
    auto image = KernelImage.create();
    auto sb = image.filesystem(8, 1, "sda1", "ext4");
    auto at = testLayout.super_;
    auto unaligned = image.allocate(40) + 1;
    image.text(unaligned, "xfs\0");
    auto type = image.get(sb + at.type);
    image.put(type + at.typeName, unaligned);
    size_t reads;
    auto result = listed(image, reads);
    assert(result.complete && result.list.length == 1 && result.list[0].type == "xfs");
}

unittest // A repeated superblock address with valid back-links ends the walk as incomplete and lists it once.
{
    // Listed superblock revisited with matching back-links.
    {
        auto image = KernelImage.create();
        auto sb1 = image.filesystem(8, 1, "sda1", "ext4");
        auto sb2 = image.filesystem(8, 2, "sda2", "xfs");
        auto at = testLayout.super_;
        immutable node1 = sb1 + at.list, node2 = sb2 + at.list;
        auto disk = image.disk();
        immutable off1 = KernelImage.fileOffset + sb1 - KernelImage.base;
        immutable off2 = KernelImage.fileOffset + sb2 - KernelImage.base;
        size_t readsOf1;
        disk.beforeRead = (off, length) {
            if (off == off1)
                ++readsOf1;
            if (off == off2)
            {
                // Re-append sb1 after sb2 with consistent back-links.
                image.put(node2, node1);
                image.put(node1 + 8, node2);
                image.put(node1, image.symbols.superBlocks);
            }
        };
        Reader!FakeFile reader;
        openOn(reader, &disk);
        auto result = readSuperblocks(reader, testLayout, image.symbols);
        assert(!result.complete && result.list.map!(s => s.address).array == [sb1, sb2]);
        assert(readsOf1 == 1, format("%s reads of sb1", readsOf1));
    }

    // Untyped superblock revisited with matching back-links.
    {
        auto image = KernelImage.create();
        auto sb = image.filesystem(8, 1, "sda1", "ext4");
        auto at = testLayout.super_;
        immutable node = sb + at.list;
        auto disk = image.disk();
        image.put(sb + at.type, 0UL);
        image.put(node, node);
        immutable offset = KernelImage.fileOffset + sb - KernelImage.base;
        size_t visits;
        disk.beforeRead = (off, length) {
            if (off == offset && ++visits == 2)
            {
                image.put(node + 8, node);
                image.put(node, image.symbols.superBlocks);
            }
        };
        Reader!FakeFile reader;
        openOn(reader, &disk);
        auto result = readSuperblocks(reader, testLayout, image.symbols);
        assert(!result.complete && result.untyped == 1 && result.list.length == 0);
        assert(visits == 1, format("%s visits", visits));
    }
}

unittest // A mapped but unaligned filesystem type is not accepted or read.
{
    auto image = KernelImage.create();
    auto sb = image.filesystem(8, 1, "sda1", "ext4");
    auto at = testLayout.super_;
    auto name = image.get(image.get(sb + at.type) + at.typeName);
    auto unaligned = image.allocate(32);
    image.put(unaligned + 4 + at.typeName, name);
    image.put(sb + at.type, unaligned + 4);

    size_t reads;
    auto result = listed(image, reads);
    assert(result.complete && result.list.length == 0 && result.untyped == 1);
    assert(reads == 4, format("%s reads", reads));
}

unittest // A mapped but unaligned shared memory mount is not accepted or read.
{
    auto image = KernelImage.create();
    auto sb = image.filesystem(0, 1, "tmpfs", "tmpfs");
    auto mount = image.allocate(32) + 4;
    image.put(mount + testLayout.super_.mountSuper, sb);
    image.put(image.symbols.shmMnt, mount);

    size_t reads;
    auto result = listed(image, reads);
    assert(result.complete && result.list.length == 1);
    assert(result.list[0].kind == SuperKind.ordinary);
    assert(reads == 6, format("%s reads", reads));
}

unittest // readDentry rejects misaligned mapped addresses and non-kernel addresses as changed.
{
    auto layout = testLayout.dentry;
    auto image = KernelImage.create();
    auto sb = image.filesystem(8, 1, "sda1", "ext4");
    auto valid = image.dentry(image.root(sb), "ok");
    auto shifted = image.allocate(layout.size + 8);
    // Copy the valid dentry bytes at +4 so reading it would succeed if not rejected.
    auto srcOff = cast(size_t)(valid - KernelImage.base);
    auto dstOff = cast(size_t)(shifted + 4 - KernelImage.base);
    image.heap[dstOff .. dstOff + layout.size] = image.heap[srcOff .. srcOff + layout.size];
    auto disk = image.disk();
    Reader!FakeFile reader;
    openOn(reader, &disk);

    ubyte[maxStructBytes] buf;
    ubyte[maxName + 1] nameBuf;
    Dentry d;
    foreach (bad; [shifted + 4, 0x1000UL])
    {
        disk.calls = 0;
        assert(readDentry(reader, layout, bad, buf[], nameBuf[], d) == DentryStatus.changed);
        assert(disk.calls == 0);
    }
}

unittest // aliasOf re-validates inode and superblock when re-reading the first unhashed alias.
{
    auto layout = testLayout;
    foreach (mutated; ["none", "inode", "sb"])
    {
        auto image = KernelImage.create();
        auto sb = image.filesystem(8, 1, "sda1", "ext4");
        auto other = image.filesystem(8, 2, "sda2", "ext4");
        auto ino = image.inode(sb, 10, 0);
        auto first = image.dentry(image.root(sb), "first", ino, false);
        image.dentry(image.root(sb), "second", ino, false);
        auto disk = image.disk();
        immutable firstOff = KernelImage.fileOffset + first - KernelImage.base;
        size_t readsOfFirst;
        disk.beforeRead = (off, length) {
            if (off == firstOff && ++readsOfFirst == 2)
            {
                if (mutated == "inode")
                    image.put(first + layout.dentry.inode, ino + 8);
                else if (mutated == "sb")
                    image.put(first + layout.dentry.sb, other);
            }
        };
        Reader!FakeFile reader;
        openOn(reader, &disk);

        Inode inode = { address: ino, sb: sb, ino: 10,
            firstAlias: image.get(ino + layout.inode.aliases) };
        ubyte[maxStructBytes] buf;
        ubyte[maxName + 1] nameBuf;
        Dentry d;
        auto status = aliasOf(reader, layout.inode, layout.dentry, inode, buf[], nameBuf[], d);
        if (mutated == "none")
            assert(status == DentryStatus.ok && d.name == "first");
        else
            assert(status == DentryStatus.changed, format("%s: %s", mutated, status));
        assert(readsOfFirst == 2);
    }
}

unittest // A slash in a leaf file name is rejected.
{
    auto h = healthy();
    auto inode = h.add(h.image.inode(h.disk, 100), []);
    h.image.dentry(h.usr, "a/b", inode);
    auto run = scan(h.system);
    assert(run.path(h.image.mapping(inode)) == [disk81, "<not identified>"]);
    assert(run.counts == [unfollowed: h.pages[$ - 1]]);
}

unittest // A self-parented leaf is rejected even if a later directory read looks valid.
{
    auto h = healthy();
    auto inode = h.add(h.image.inode(h.disk, 100), []);
    auto leaf = h.image.dentry(h.usr, "leaf", inode);
    immutable parent = leaf + h.layout.dentry.parent;
    h.image.put(parent, leaf);
    auto image = &h.image;
    immutable offset = KernelImage.fileOffset + leaf - KernelImage.base;
    size_t reads;
    auto run = scan(h.system, null, (disk) {
        disk.beforeRead = (at, length) {
            if (at == offset && ++reads == 1)
                image.put(parent, h.usr);
        };
    });
    assert(reads == 1);
    assert(run.path(h.image.mapping(inode)) == [disk81, "<not identified>"]);
    assert(run.counts == [unfollowed: h.pages[$ - 1]]);
}
