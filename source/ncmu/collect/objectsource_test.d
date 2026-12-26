/// `walkObjects` over made-up kernel memory.
module ncmu.collect.objectsource_test;

version (unittest):
import core.atomic : atomicLoad;
import core.stdc.errno : EFAULT;
import ncmu.collect.collector : WorkerJob;
import ncmu.collect.files : maxDepth, NamedFiles, nameFiles;
import ncmu.collect.filesystems;
import ncmu.collect.filetree;
import ncmu.collect.objects;
import ncmu.collect.objectsource;
import ncmu.kernel.data : KernelDataException;
import ncmu.kernel.image_test;
import ncmu.kernel.kcore : Reader;
import ncmu.kernel.kcore_test : Disk, Fault, FakeFile, openOn;
import ncmu.kernel.layout;
import std.algorithm : map, sum;
import std.array : array, join;
import std.format : format;
import std.random : Mt19937, uniform;

private enum inodesUnreadable = "Lists of inodes that could not be read to the end";
private enum inodesChanged = "Lists of inodes that changed while they were read";
private enum entriesUnreadable = "Lists of folder entries that could not be read to the end";
private enum entriesChanged = "Lists of folder entries that changed while they were read";
private enum lostFolder =
    "Folders not shown because they changed during the scan or their name holds a slash";
private enum tooDeep = "Folders nested too deeply to be read";
private enum moreInodes = "Lists of inodes that went on beyond the system's count of inodes";
private enum moreDentries =
    "Filesystems with more folder entries than the system counted, not read to the end";
private enum unknownCache = "Inodes of filesystems whose inode cache is not known";

private immutable long[string] sizes;

shared static this()
{
    sizes = ["dentry": 192, "inode_cache": 600, "shmem_inode_cache": 700,
        "ext4_inode_cache": 1000, "btrfs_inode": 1100];
}

/// Watches the reads: fails one, counted from 1, renames a dentry when it is
/// read the second time, or changes memory or fails as a folder is opened.
private struct Watch
{
    Disk* disk;
    size_t failing, reads;
    Fault[1] fault;
    /// Where in the core the dentry is, and its name in memory.
    ulong dentry;
    ubyte* name;
    size_t seen;
    /// Where in the core the read that opens a folder starts.
    ulong opening;
    /// Written to the words of the memory before that read.
    ulong*[] words;
    ulong[] values;
    bool failOpening;

    void before(ulong offset, size_t length) @nogc nothrow
    {
        disk.faults = null;
        if (offset == opening)
            foreach (i, word; words)
                *word = values[i];
        if (++reads == failing || (offset == opening && failOpening))
        {
            fault[0] = Fault(offset, offset + length, -EFAULT);
            disk.faults = fault[];
        }
        if (name !is null && offset == dentry && ++seen == 2)
            *name = 'z';
    }
}

private struct Run
{
    WalkedObjects walked;
    FileTree tree;
    size_t reads;

    /// The counts by cache and by the path of their node.
    long[string][string] counts()
    {
        long[string][string] result;
        foreach (cache, list; walked.objects)
            foreach (entry; list)
            {
                assert(entry.count > 0);
                immutable path = tree.path(entry.node).map!(part => part.name).join("/");
                assert(path !in result.require(cache), "A node is listed twice");
                result[cache][path] = entry.count;
            }
        return result;
    }

    long[string] gaps()
    {
        long[string] result;
        foreach (gap; walked.gaps)
        {
            assert(gap.reason !in result && gap.count);
            result[gap.reason] = gap.count;
        }
        return result;
    }

    long total(string cache)
    {
        return walked.objects.get(cache, null).map!(entry => entry.count).sum(0L);
    }
}

private struct Options
{
    ObjectCounts counts = ObjectCounts(100, 100);
    /// Runs once the filesystems are listed.
    void delegate() meanwhile;
    size_t failing;
    ulong renamed;
    /// A folder, and what happens between finding and opening it.
    ulong opened;
    ulong[2][] writes;
    bool failOpening;
}

/// List the filesystems of `image` and walk them. `damage` runs first, on the
/// memory with the list of filesystems linked.
private Run walk(ref KernelImage image, const FileLayout layout, Options options = Options.init,
    scope void delegate() damage = null)
{
    auto disk = image.disk();
    if (damage !is null)
        damage();
    auto readers = new Reader!FakeFile[2];
    foreach (ref reader; readers)
        openOn(reader, &disk);

    Run result;
    auto filesystems = listFilesystems(readers[0], layout, image.symbols, "", result.tree);
    if (options.meanwhile !is null)
        options.meanwhile();
    auto watch = new Watch(&disk, options.failing);
    if (options.renamed)
    {
        watch.dentry = KernelImage.fileOffset + (options.renamed - KernelImage.base);
        immutable name = image.get(options.renamed + layout.dentry.name);
        watch.name = &image.heap[cast(size_t)(name - KernelImage.base)];
    }
    if (options.opened)
    {
        // The read starts at the first member it spans, d_parent.
        watch.opening = KernelImage.fileOffset + (options.opened - KernelImage.base)
            + layout.dentry.parent;
        foreach (write; options.writes)
        {
            watch.words ~= cast(ulong*) &image.heap[cast(size_t)(write[0] - KernelImage.base)];
            watch.values ~= write[1];
        }
        watch.failOpening = options.failOpening;
    }
    disk.beforeRead = &watch.before;

    auto walked = walkedFilesystems(readers[0], layout, filesystems);
    auto sources = objectSources(readers, layout, filesystems);
    result.walked = walkObjects(sources, walked, sizes, options.counts, 0, result.tree,
        (WorkerJob[] jobs) {
            foreach_reverse (job; jobs)
                job.run(job.data);
        }, (steps, remaining) {});
    result.reads = watch.reads;
    assert(atomicLoad(heldBlocks) == 0, "Memory is still held");
    return result;
}

/// Take an inode out of the list of its filesystem.
private void unlist(ref KernelImage image, const FileLayout layout, ulong inode)
{
    immutable node = inode + layout.walks.layout.get.inodeList;
    immutable next = image.get(node), previous = image.get(node + 8);
    image.put(previous, next);
    image.put(next + 8, previous);
}

/// An ext4 with every kind of object.
private struct Ext4
{
    KernelImage image;
    FileLayout layout;
    ulong sb, root, a, b;
}

private Ext4 ext4(bool rootsLocked)
{
    Ext4 w = { image: KernelImage.create(rootsLocked), layout: testLayout(rootsLocked) };
    with (w)
    {
        sb = image.filesystem(8, 1, "sda1", "ext4");
        root = image.root(sb);
        image.attach(root, image.inode(sb, 2));
        a = image.dentry(root, "a", image.inode(sb, 10));
        b = image.dentry(root, "b", image.inode(sb, 11));
        image.dentry(a, "plain", image.inode(sb, 12));
        // One link in another folder, and two in this one.
        auto shared_ = image.inode(sb, 13, 2);
        image.dentry(a, "linked", shared_);
        image.dentry(b, "linked", shared_);
        auto twice = image.inode(sb, 14, 2);
        image.dentry(a, "one", twice);
        image.dentry(a, "other", twice);
        image.dentry(a, "negative");
        image.dentry(a, "removed", image.inode(sb, 15, 0), false);

        // An inode that no dentry is left of, and one whose dentry is in no list.
        image.inode(sb, 16);
        image.detached(sb, "socket", image.inode(sb, 17));
        auto alternate = image.alternateRoot(sb, image.inode(sb, 18));
        image.dentry(alternate, "below", image.inode(sb, 19));
        image.listRoot(root);
    }
    return w;
}

private enum fs1 = "sda1: not mounted (ext4)";

unittest // Objects are counted where they are, and hard links once.
{
    foreach (locked; [false, true])
    {
        auto w = ext4(locked);
        auto run = walk(w.image, w.layout);
        assert(run.counts == [
            "dentry": [fs1: 3L, fs1 ~ "/a": 6, fs1 ~ "/b": 1, fs1 ~ "/<not identified>": 2],
            "ext4_inode_cache": [fs1: 3L, fs1 ~ "/a": 4, fs1 ~ "/<not identified>": 4]],
            format("%s", run.counts));
        assert(run.gaps is null || !run.gaps.length, format("%s", run.gaps));
        // Every inode of the list and every dentry of the trees.
        assert(run.total("ext4_inode_cache") == 11 && run.total("dentry") == 12);
    }
}

unittest // Inodes of the trees that the list does not have add nothing to it.
{
    auto w = ext4(false);
    // Two that have a name, and the one that no list of dentries leads to.
    auto first = w.image.get(w.a + w.layout.dentry.inode);
    auto second = w.image.get(w.b + w.layout.dentry.inode);
    foreach (inode; [first, second])
        unlist(w.image, w.layout, inode);
    auto run = walk(w.image, w.layout);
    // Nine inodes are counted in the trees and eight in the list have an alias, so
    // none is added for the list, and those of the trees count where they are.
    assert(run.counts["ext4_inode_cache"]
        == [fs1: 3L, fs1 ~ "/a": 4, fs1 ~ "/<not identified>": 3], format("%s", run.counts));
    assert(!run.gaps.length);
}

unittest // Each inode and dentry takes one read, and a few more for each filesystem.
{
    auto w = ext4(false);
    auto run = walk(w.image, w.layout);
    // The allocator: 2. The inodes: a check of 3 and 11 reads. The roots: a
    // check, the main root, the alternate one, the main one again in s_roots.
    // The entries: of the root 2, of a 6, of b 1, of the alternate root 1, and
    // one to open each of the four. Then a and b are read once more.
    assert(run.reads == 2 + (3 + 11) + (3 + 3) + (10 + 4) + 2, format("%s reads", run.reads));
}

/// A Btrfs with a subvolume in the tree and two roots of mounted subvolumes.
private Run btrfs(bool rootsLocked)
{
    auto layout = testLayout(rootsLocked);
    auto image = KernelImage.create(rootsLocked);
    immutable sb = image.filesystem(0, 30, "sdb", "btrfs");
    immutable root = image.root(sb);
    image.attach(root, image.inode(sb, 256, 1, 5));
    immutable home = image.dentry(root, "home", image.inode(sb, 256, 1, 256));
    image.dentry(home, "f", image.inode(sb, 257, 1, 256));
    foreach (subvolume; [256u, 257u])
    {
        immutable alternate = image.alternateRoot(sb, image.inode(sb, 256, 1, subvolume));
        foreach (i; 0 .. subvolume - 254)
            image.dentry(alternate, "f", image.inode(sb, 300 + i, 1, subvolume));
    }
    // Without a name: of two subvolumes, and the metadata of the filesystem.
    image.inode(sb, 400, 1, 257);
    foreach (i; 0 .. 2)
        image.inode(sb, 401 + i, 1, 258);
    image.btreeInode(sb, image.inode(sb, 1, 1, 1));
    return walk(image, layout);
}

unittest // Objects without a path are under their Btrfs subvolume.
{
    enum fs = "sdb: not mounted (btrfs)";
    foreach (locked; [false, true])
    {
        auto run = btrfs(locked);
        assert(run.counts == [
            "dentry": [fs: 2L, fs ~ "/home": 1, fs ~ "/<subvolume 256>/<not identified>": 3,
                fs ~ "/<subvolume 257>/<not identified>": 4],
            "btrfs_inode": [fs: 2L, fs ~ "/home": 1, fs ~ "/<subvolume 256>/<not identified>": 3,
                fs ~ "/<subvolume 257>/<not identified>": 5,
                fs ~ "/<subvolume 258>/<not identified>": 2, fs ~ "/<not identified>": 1]],
            format("%s", run.counts));
        assert(!run.gaps.length);
    }
}

unittest // Each filesystem is counted in the cache of its inodes.
{
    auto layout = testLayout;
    auto image = KernelImage.create();
    ulong add(uint minor, string type, ulong allocator)
    {
        immutable sb = image.filesystem(0, minor, type, type);
        if (allocator != ulong.max)
            image.allocator(sb, allocator);
        image.attach(image.root(sb), image.inode(sb, 1));
        return sb;
    }
    immutable shm = add(1, "tmpfs", ulong.max);
    image.sharedMemory(shm);
    add(2, "devtmpfs", image.get(image.get(shm + layout.walks.layout.get.superOps)
        + layout.walks.layout.get.allocInode));
    add(3, "rootfs", 0);
    add(4, "newfs", ulong.max);
    auto run = walk(image, layout);
    assert(run.counts["shmem_inode_cache"] == ["not mounted (tmpfs)": 1L,
        "not mounted (devtmpfs)": 1], format("%s", run.counts));
    assert(run.counts["inode_cache"] == ["not mounted (rootfs)": 1L]);
    assert(run.total("dentry") == 4);
    assert(run.gaps == [unknownCache: 1L], format("%s", run.gaps));
}

unittest // A filesystem that changed since it was listed is not walked.
{
    auto w = ext4(false);
    Options options = { meanwhile: {
        w.image.put(w.sb + w.layout.super_.dev, 9u << 20);
    } };
    auto run = walk(w.image, w.layout, options);
    assert(run.total("dentry") == 0 && run.total("ext4_inode_cache") == 0);
    assert(run.gaps == [inodesChanged: 1L, entriesChanged: 1], format("%s", run.gaps));
}

unittest // A folder that was renamed during the walk is not shown.
{
    auto w = ext4(false);
    Options options = { renamed: w.a };
    auto run = walk(w.image, w.layout, options);
    assert(run.gaps == [lostFolder: 1L], format("%s", run.gaps));
    assert(run.counts["dentry"]
        == [fs1: 3L, fs1 ~ "/b": 1, fs1 ~ "/<not identified>": 8], format("%s", run.counts));
}

unittest // Entries that come or go before a folder is opened do not lose the others.
{
    Run opened(ref Ext4 w, Options options)
    {
        options.opened = w.a;
        return walk(w.image, w.layout, options);
    }
    foreach (locked; [false, true])
    {
        auto w = ext4(locked);
        auto at = w.layout.walks.layout.get;
        immutable head = w.a + at.children;
        immutable first = w.image.get(head), second = w.image.get(first);

        // One more at the head, which was not there when a was found.
        immutable added = w.image.dentry(w.a, "added") + at.sibling;
        immutable last = w.image.get(added + 8);
        w.image.put(last, 0UL);
        Options insert = { writes: [[added, first], [added + 8, head], [first + 8, added],
            [head, added]] };
        auto run = opened(w, insert);
        assert(run.counts["dentry"][fs1 ~ "/a"] == 7, format("%s", run.counts));
        assert(!run.gaps.length, format("%s", run.gaps));

        auto other = ext4(locked);
        Options remove = { writes: [[head, second], [second + 8, head]] };
        run = opened(other, remove);
        assert(run.counts["dentry"][fs1 ~ "/a"] == 5, format("%s", run.counts));
        assert(!run.gaps.length, format("%s", run.gaps));

        auto emptied = ext4(locked);
        Options empty = { writes: [[head, 0]] };
        run = opened(emptied, empty);
        assert(fs1 ~ "/a" !in run.counts["dentry"] && run.counts["dentry"][fs1] == 3,
            format("%s", run.counts));
        assert(!run.gaps.length, format("%s", run.gaps));
    }
}

unittest // A folder that was freed and reused before it is opened is not walked.
{
    void check(Options options, string reason)
    {
        auto w = ext4(false);
        options.opened = w.a;
        auto run = walk(w.image, w.layout, options);
        assert(run.gaps == [reason: 1L], format("%s", run.gaps));
        // Its own dentry and inode count in the folder above, and nothing else.
        assert(fs1 ~ "/a" !in run.counts["dentry"], format("%s", run.counts));
        assert(run.total("dentry") == 6, format("%s", run.counts));
    }
    auto w = ext4(false);
    Options parent = { writes: [[w.a + w.layout.dentry.parent, w.b]] };
    check(parent, entriesChanged);
    Options superblock = { writes: [[w.a + w.layout.dentry.sb, w.sb + 8]] };
    check(superblock, entriesChanged);
    Options fault = { failOpening: true };
    check(fault, entriesUnreadable);
}

unittest // A folder that is its own ancestor ends at the deepest level.
{
    auto w = ext4(false);
    auto walkAt = w.layout.walks.layout.get;
    immutable head = w.root + walkAt.children, node = w.root + walkAt.sibling;
    immutable first = w.image.get(head);
    w.image.put(node, first);
    w.image.put(first + 8, node);
    w.image.put(head, node);
    w.image.put(node + 8, head);
    auto run = walk(w.image, w.layout);
    // At the deepest level the root, a and b are not opened. Every level above
    // is the root again, whose name holds a slash. And the root's d_sib is no
    // longer its node in s_roots.
    assert(run.gaps == [tooDeep: 3L, lostFolder: maxDepth, entriesChanged: 1],
        format("%s", run.gaps));
    // The entries of the root once for each level, and each folder in them.
    assert(run.reads < 20 * (maxDepth + 2), format("%s reads", run.reads));
}

unittest // Lists that go on beyond the system's counts end at the bound.
{
    auto layout = testLayout;
    auto image = KernelImage.create();
    immutable sb = image.filesystem(8, 1, "sda1", "ext4");
    immutable folder = image.dentry(image.root(sb), "folder");
    enum bound = 65_536, extra = 2000;
    foreach (i; 0 .. bound + extra)
    {
        image.inode(sb, i + 1);
        image.dentry(folder, "f");
    }
    Options options = { counts: ObjectCounts(0, 0) };
    auto run = walk(image, layout, options);
    assert(run.gaps == [moreInodes: 1L, moreDentries: 1], format("%s", run.gaps));
    assert(run.total("ext4_inode_cache") == bound);
    assert(run.total("dentry") <= bound + 2 * 256 * 2, format("%s", run.total("dentry")));
    assert(run.reads <= 2 * bound + 4 * 256 + 20, format("%s reads", run.reads));
}

unittest // Any one read that fails is counted or costs only what it told.
{
    foreach (locked; [false, true])
    {
        auto sound = ext4(locked);
        immutable reads = walk(sound.image, sound.layout).reads;
        foreach (failing; 1 .. reads + 1)
        {
            auto w = ext4(locked);
            Options options = { failing: failing };
            auto run = walk(w.image, w.layout, options);
            assert(run.total("dentry") <= 12 && run.total("ext4_inode_cache") <= 11,
                format("read %s", failing));
            // The two reads of the allocator lose the cache of the filesystem,
            // those of a main root that is read again lose what follows it.
            assert(run.gaps.length, format("read %s: %s", failing, run.counts));
            assert(run.reads <= reads, format("read %s: %s reads", failing, run.reads));
        }
    }
}

unittest // Random memory is walked without a failed check, with bounded reads.
{
    auto random = Mt19937(20261223);
    size_t refused, gapped, sound;
    foreach (trial; 0 .. 4000)
    {
        immutable locked = trial % 2 == 1;
        auto w = ext4(locked);
        // A second filesystem, a Btrfs with subvolumes.
        immutable other = w.image.filesystem(0, 30, "sdb", "btrfs");
        immutable home = w.image.dentry(w.image.root(other), "a folder with a name too long for it",
            w.image.inode(other, 256, 1, 256));
        w.image.dentry(home, "f", w.image.inode(other, 257, 1, 256));
        w.image.alternateRoot(other, w.image.inode(other, 258, 1, 257));
        w.image.inode(other, 259, 1, 257);
        immutable words = w.image.heap.length / 8;
        void damage()
        {
            foreach (i; 0 .. uniform(1, 12, random))
            {
                immutable at = KernelImage.base + 8 * uniform(0, words, random);
                immutable within = KernelImage.base + 8 * uniform(0, words, random);
                w.image.put(at, [0UL, 1, ulong.max, within, within + 1, at,
                    KernelImage.base + 8 * words, w.image.get(within), uniform!ulong(random),
                    0xffff_ffff_ffff_fff8, w.image.get(at) + 8][uniform(0, 11, random)]);
            }
        }
        Run run;
        try
            run = walk(w.image, w.layout, Options.init, &damage);
        catch (KernelDataException)
        {
            ++refused;
            continue;
        }
        // At most every dentry once for each level, and opened each time.
        assert(run.reads <= 2 * w.image.dentries * (maxDepth + 2) + 200,
            format("trial %s: %s reads", trial, run.reads));
        if (run.gaps.length)
            ++gapped;
        else
            ++sound;
    }
    assert(refused > 10 && gapped > 1000 && sound > 100,
        format("%s %s %s", refused, gapped, sound));
}

unittest // Kernel directories named like made entries neither crash nor merge with them.
{
    auto layout = testLayout;
    auto image = KernelImage.create();
    auto bdev = image.filesystem(0, 5, "bdev", "bdev");
    image.blockDevices(bdev);
    auto devInode = image.inode(bdev, 8UL << 20 | 2);
    auto blockDir = image.dentry(image.root(bdev), "<block device 8:2>");
    image.dentry(blockDir, "child");

    auto shm = image.filesystem(0, 1, "tmpfs", "tmpfs");
    image.sharedMemory(shm);
    auto memfd = image.inode(shm, 20, 0);
    image.detached(shm, "memfd:pulse", memfd);
    auto memfdDir = image.dentry(image.root(shm), "<memfd>");
    image.dentry(memfdDir, "child");

    auto disk = image.disk();
    auto readers = new Reader!FakeFile[2];
    foreach (ref reader; readers)
        openOn(reader, &disk);

    auto named = new NamedFiles;
    scope(exit) named.release();
    auto filesystems = listFilesystems(readers[0], layout, image.symbols, "", named.tree);
    void runSerial(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    nameFiles(named, readers, layout, filesystems,
        [image.mapping(devInode), image.mapping(memfd)], [1L, 1L], &runSerial,
        (steps, remaining) {});

    assert(named.tree.path(named.byMapping[image.mapping(devInode)].node).map!(p => p.name).array
        == ["not mounted (bdev)", "<block device 8:2>"]);
    assert(named.tree.path(named.byMapping[image.mapping(memfd)].node).map!(p => p.name).array
        == ["not mounted (tmpfs)", "<memfd>", "memfd:pulse [1:20]"]);

    auto walked = walkedFilesystems(readers[0], layout, filesystems);
    auto sources = objectSources(readers, layout, filesystems);
    long[string] objectSizes = ["dentry": 192, "bdev_cache": 800, "shmem_inode_cache": 700];
    auto objects = walkObjects(sources, walked, objectSizes, ObjectCounts(100, 100), 0,
        named.tree, &runSerial, (steps, remaining) {});
    assert(!objects.gaps.length, format("%s", objects.gaps));

    long[string] dentries;
    foreach (entry; objects.objects["dentry"])
        dentries[named.tree.path(entry.node).map!(p => p.name).join("|")] = entry.count;
    assert(dentries["not mounted (bdev)|/<block device 8:2>"] == 1, format("%s", dentries));
    assert("not mounted (bdev)|<block device 8:2>" !in dentries, format("%s", dentries));
    assert(dentries["not mounted (tmpfs)|/<memfd>"] == 1, format("%s", dentries));
    assert("not mounted (tmpfs)|<memfd>" !in dentries, format("%s", dentries));
}
