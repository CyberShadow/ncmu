/// Exercises ncmu.kernel on a running kernel, as root, for the VM test. No
/// package installs it.
module kernel_probe;

import core.sys.posix.stdlib : realpath;
import core.sys.posix.sys.stat : stat, stat_t;
import core.stdc.stdlib : abort;
import core.thread : Thread;
import core.time : Duration, MonoTime;
import ncmu.collect.collector : Gap, scanWorkers, WorkerJob, Workers;
import ncmu.collect.filesystems;
import ncmu.collect.filetree;
import ncmu.collect.objects;
import ncmu.collect.objectsource;
import ncmu.collect.system : makeDevice, parseDeviceMounts, parseObjectCounts,
    parseSlabList;
import ncmu.kernel.btf : Btf, Field;
import ncmu.kernel.data : KernelFile, word;
import ncmu.kernel.kcore : KcoreReader, ReadStatus;
import ncmu.kernel.layout : fileLayout;
import ncmu.kernel.probe;
import ncmu.kernel.symbols : findSymbols, kernelSymbols;
import std.algorithm : canFind, sort, startsWith;
import std.array : join, split;
import std.conv : text, to;
import std.exception : enforce;
import std.file : isDir, readText;
import std.stdio : stderr, stdout, writefln, writeln;
import std.string : fromStringz, lineSplitter, strip, toStringz;

private struct Wanted
{
    string structure;
    uint size; // of the member; 0 if it depends on the kernel
    string[] paths;
}

// The kernel data contract of the page and file phases.
private immutable Wanted[] baseFields = [
    Wanted("page", 8, ["mapping"]),
    Wanted("super_block", 16, ["s_list"]),
    Wanted("super_block", 8, ["s_root"]),
    Wanted("super_block", 16, ["s_inodes"]),
    Wanted("super_block", 8, ["s_type"]),
    Wanted("super_block", 8, ["s_fs_info"]),
    Wanted("super_block", 4, ["s_dev"]),
    Wanted("file_system_type", 8, ["name"]),
    Wanted("inode", 8, ["i_sb"]),
    Wanted("inode", 0, ["i_ino"]),
    Wanted("inode", 4, ["i_nlink"]),
    Wanted("inode", 4, ["i_generation"]),
    Wanted("inode", 2, ["i_mode"]),
    Wanted("inode", 8, ["i_dentry.first"]),
    Wanted("inode", 0, ["i_data"]),
    Wanted("inode", 16, ["i_sb_list"]),
    Wanted("address_space", 8, ["host"]),
    Wanted("address_space", 0, ["nrpages"]),
    Wanted("dentry", 16, ["d_alias", "d_u.d_alias"]),
    Wanted("dentry", 8, ["d_parent"]),
    Wanted("dentry", 8, ["d_inode"]),
    Wanted("dentry", 8, ["d_sb"]),
    Wanted("dentry", 8, ["d_hash.pprev"]),
    Wanted("dentry", 4, ["d_seq.seqcount.sequence"]),
    Wanted("dentry", 8, ["d_name.name"]),
    Wanted("dentry", 4, ["d_name.len"]),
    Wanted("dentry", 8, ["d_children.first"]),
    Wanted("dentry", 16, ["d_sib"]),
];

private immutable Wanted[] btrfsFields = [
    Wanted("btrfs_inode", 0, ["vfs_inode"]),
    Wanted("btrfs_inode", 8, ["root"]),
    Wanted("btrfs_root", 8, ["root_key.objectid"]),
    Wanted("btrfs_fs_info", 8, ["btree_inode"]),
];

private Field resolve(const Btf btf, const Wanted wanted)
{
    auto field = btf.field(wanted.structure, wanted.paths);
    enforce(!field.isNull, text("unresolved ", wanted.structure, " ", wanted.paths));
    enforce(!wanted.size || field.get.size == wanted.size,
        text("size of ", wanted.structure, " ", wanted.paths, " is ", field.get.size));
    return field.get;
}

private uint structSize(const Btf btf, string name)
{
    auto size = btf.structSize(name);
    enforce(!size.isNull, "no struct " ~ name);
    return size.get;
}

private void layouts(const Kernel kernel)
{
    foreach (name; ["page", "super_block", "inode", "dentry", "address_space"])
        writefln!"sizeof %s = %s"(name, structSize(kernel.btf, name));
    foreach (wanted; baseFields)
    {
        auto field = resolve(kernel.btf, wanted);
        writefln!"%s %-(%s|%): offset %s size %s"(wanted.structure, wanted.paths, field.offset,
            field.size);
    }
    writeln("d_alias is ", kernel.btf.field("dentry", "d_alias").isNull ? "d_u.d_alias" : "d_alias");

    enforce(kernel.btrfs !is null, "no Btrfs types");
    writeln("Btrfs types are ", kernel.btrfs is kernel.btf ? "built in" : "a module's");
    foreach (wanted; btrfsFields)
    {
        auto field = resolve(kernel.btrfs, wanted);
        writefln!"%s %-(%s|%): offset %s size %s"(wanted.structure, wanted.paths, field.offset,
            field.size);
    }
}

private ubyte[] mustRead(ref KcoreReader reader, ulong address, size_t length)
{
    auto result = new ubyte[length];
    auto status = reader.read(address, result);
    enforce(status == ReadStatus.ok,
        text("read of ", length, " bytes at ", address, ": ", status));
    return result;
}

private ulong pointerAt(ref KcoreReader reader, ulong address)
{
    return word!ulong(mustRead(reader, address, 8), 0);
}

/// Find the superblock of the filesystem mounted at `path`.
private void walk(const Kernel kernel, ref KcoreReader reader, string path)
{
    stat_t status;
    enforce(stat(path.toStringz, &status) == 0, "cannot stat " ~ path);
    ulong device = status.st_dev;
    auto major = (device >> 8 & 0xfff) | (device >> 32 & ~0xfffUL);
    auto minor = (device & 0xff) | (device >> 12 & ~0xffUL);
    auto wanted = major << 20 | minor; // the kernel's dev_t

    auto btf = kernel.btf;
    auto list = btf.field("super_block", "s_list").get.offset;
    auto dev = btf.field("super_block", "s_dev").get.offset;
    auto type = btf.field("super_block", "s_type").get.offset;
    auto name = btf.field("file_system_type", "name").get.offset;
    auto size = structSize(btf, "super_block");
    enforce(size <= 64 * 1024, "super_block is implausibly large");

    ulong head = kernel.symbols.superBlocks;
    ulong previous = head;
    auto node = pointerAt(reader, head);
    size_t count, matches;
    for (; node != head; ++count)
    {
        enforce(count < 65536, "superblock list does not end");
        auto block = mustRead(reader, node - list, size);
        enforce(word!ulong(block, list + 8) == previous, "superblock list changed");
        if (word!uint(block, dev) == wanted)
        {
            auto typeName = pointerAt(reader, word!ulong(block, type) + name);
            auto bytes = mustRead(reader, typeName, 5);
            enforce(bytes == cast(const(ubyte)[]) "ext4\0", "the fixture is not ext4");
            ++matches;
        }
        previous = node;
        node = word!ulong(block, list);
    }
    enforce(matches == 1, text("superblocks with the fixture's device: ", matches));
    writeln("found the superblock of ", path, " among ", count);
}

/// Several threads, each with its own reader, read the same constant data.
private void concurrentReads(const Kernel kernel)
{
    ulong[1] banner;
    KernelFile kallsyms;
    enforce(kallsyms.open("/proc/kallsyms") == 0, "cannot open kallsyms");
    enforce(findSymbols(kallsyms, ["linux_banner"], banner[]), "hidden symbols");

    enum length = 64 * 1024, threads = 4, rounds = 500;
    KcoreReader reader;
    enforce(reader.open(kernel.kcore) == 0, "cannot open kcore");
    auto reference = mustRead(reader, banner[0], length);
    auto expected = readText("/proc/version").strip;
    enforce(reference.startsWith(cast(const(ubyte)[]) expected),
        "the banner differs from /proc/version");

    ubyte[1] byte_;
    enforce(reader.read(0x1000, byte_[]) == ReadStatus.unmapped, "a user address was read");

    auto failures = new string[threads];
    Thread start(size_t index)
    {
        return new Thread(
        {
            KcoreReader own;
            if (own.open(kernel.kcore) != 0)
            {
                failures[index] = "cannot open kcore";
                return;
            }
            auto buffer = new ubyte[length];
            foreach (round; 0 .. rounds)
            {
                buffer[] = 0;
                bool ok;
                if (round % 2)
                    ok = own.read(banner[0], buffer) == ReadStatus.ok;
                else
                    ok = own.readPieces(banner[0], buffer, 4096, (offset, length, status) {}) == 0;
                if (!ok || buffer != reference)
                {
                    failures[index] = text("round ", round, " differs");
                    return;
                }
            }
        }).start();
    }
    Thread[] running;
    foreach (i; 0 .. threads)
        running ~= start(i);
    foreach (thread; running)
        thread.join();
    foreach (failure; failures)
        enforce(!failure, failure);
    writeln(threads, " threads agreed over ", rounds, " reads of ", length, " bytes each");
}

private ulong peakKiB()
{
    foreach (line; readText("/proc/self/status").lineSplitter)
        if (line.startsWith("VmHWM:"))
        {
            return line.split[1].to!ulong;
        }
    throw new Exception("no VmHWM");
}

private const(ubyte)[] btfFile(string path)
{
    KernelFile file;
    enforce(file.open(path.toStringz) == 0, "cannot open " ~ path);
    return readBtf(file);
}

/// One process per measurement, so that each peak is its own.
private void measure(string what)
{
    auto paths = KernelPaths.init;
    Btf base, btrfs;
    void parseBase()
    {
        base = new Btf(btfFile(paths.btf));
        foreach (wanted; baseFields)
            resolve(base, wanted);
    }
    if (what == "btrfs")
        parseBase();

    auto before = MonoTime.currTime;
    switch (what)
    {
        case "none":
            break;
        case "btf":
            parseBase();
            break;
        case "btrfs":
            btrfs = new Btf(btfFile(paths.btrfsBtf), base);
            foreach (wanted; btrfsFields)
                resolve(btrfs, wanted);
            break;
        case "symbols":
            KernelFile file;
            enforce(file.open(paths.kallsyms.toStringz) == 0, "cannot open kallsyms");
            enforce(!kernelSymbols(file).isNull, "hidden symbols");
            break;
        default:
            throw new Exception("unknown measurement " ~ what);
    }
    auto micros = (MonoTime.currTime - before).total!"usecs";
    writefln!"%s %s %s"(what, micros, peakKiB());
}

/// The node below the root that has this parent and name, or 0.
private uint childNode(const ref FileTree tree, uint parent, string name)
{
    foreach (i, ref node; tree.nodes)
        if (i && node.parent == parent && node.part.name == name)
            return cast(uint) i;
    return 0;
}

/// The kernel's counts of the inodes and dentries there are, pseudo ones
/// included, in memory that no free slot of a slab is part of.
private ObjectCounts objectCounts()
{
    return parseObjectCounts(readText("/proc/sys/fs/inode-nr"),
        readText("/proc/sys/fs/dentry-state"));
}

/// Read each filesystem's list of inodes by itself, and print the time of the
/// longest: one job of a walk reads all of it. The system has to be quiet.
private void largestInodeList(const Kernel kernel)
{
    auto layout = fileLayout(kernel.btf, kernel.btrfs);
    enforce(!layout.walks.layout.isNull, layout.walks.reason);
    auto readers = new KcoreReader[1];
    enforce(readers[0].open(kernel.kcore) == 0, "cannot open kcore");
    FileTree tree;
    auto filesystems = listFilesystems(readers[0], layout, kernel.symbols,
        readText("/proc/self/mountinfo"), tree);
    auto source = objectSources(readers, layout, filesystems)[0];

    size_t most;
    Duration time;
    foreach (i; 0 .. filesystems.superblocks.length)
    {
        size_t count;
        immutable before = MonoTime.currTime;
        auto cursor = source.inodes(i);
        ListedInode inode;
        WalkStep step;
        while ((step = source.nextInode(cursor, inode)) == WalkStep.item)
            ++count;
        immutable elapsed = MonoTime.currTime - before;
        enforce(step == WalkStep.end, text("a list of inodes ended with ", step));
        if (count > most)
        {
            most = count;
            time = elapsed;
        }
    }
    immutable micros = time.total!"usecs";
    writefln!"largest inode list: %s inodes in %.1f ms, %.2f us each"(most, micros / 1e3,
        cast(double) micros / most);
}

/// Walk the inodes and dentries of the whole system with `workers` threads, and
/// print what was found, with the counts below each of the folders at `paths`.
private void walkSystem(const Kernel kernel, size_t workerCount, string[] paths)
{
    auto layout = fileLayout(kernel.btf, kernel.btrfs);
    enforce(!layout.walks.layout.isNull, layout.walks.reason);
    enforce(workerCount >= 1 && workerCount <= Workers.limit, "no such number of workers");
    auto readers = new KcoreReader[workerCount];
    foreach (ref reader; readers)
        enforce(reader.open(kernel.kcore) == 0, "cannot open kcore");

    long[string] objectSizes, active;
    immutable slabinfo = readText("/proc/slabinfo");
    foreach (slab; parseSlabList(slabinfo))
        objectSizes[slab.name] = slab.objectSize;
    foreach (line; slabinfo.lineSplitter)
    {
        auto fields = line.split;
        if (fields.length > 2 && fields[0] in objectSizes)
            active[fields[0].idup] = fields[1].to!long;
    }
    immutable mountinfo = readText("/proc/self/mountinfo");
    immutable peakBefore = peakKiB();

    FileTree tree;
    auto filesystems = listFilesystems(readers[0], layout, kernel.symbols, mountinfo, tree);
    shared bool cancelled;
    Workers workers;
    workers.start(&cancelled, readers.length);
    scope(exit) workers.finish();
    size_t steps;
    immutable counts = objectCounts();
    immutable before = MonoTime.currTime;
    auto walked = walkedFilesystems(readers[0], layout, filesystems);
    auto sources = objectSources(readers, layout, filesystems);
    auto result = walkObjects(sources, walked, objectSizes, counts, 0, tree,
        (WorkerJob[] jobs) {
            workers.run(jobs);
            if (workers.hasFailed)
            {
                // Other workers may still use the jobs.
                scope(exit) abort();
                stderr.writeln(workers.failure);
            }
        }, (more, remaining) { steps += more; });
    immutable micros = (MonoTime.currTime - before).total!"usecs";
    immutable after = objectCounts();

    /// Objects of each cache at and below each node.
    long[string][uint] below;
    long[string] found;
    foreach (cache, entries; result.objects)
    {
        // A walked cache is shown even if nothing of it was found.
        found.require(cache);
        foreach (entry; entries)
        {
            found[cache] += entry.count;
            for (auto node = entry.node; node; node = tree.nodes[node].parent)
                below[node][cache] += entry.count;
        }
    }

    foreach (i, ref filesystem; walked)
    {
        auto label = tree.nodes[filesystem.node].part.name;
        auto counted = filesystem.node in below;
        writefln!"filesystem %s, inodes in %s: %s"(label,
            filesystem.inodeCache is null ? "an unknown cache" : filesystem.inodeCache,
            counted is null ? "nothing" : (*counted).to!string);
        auto unidentifiedNode = childNode(tree, filesystem.node, notIdentified);
        if (unidentifiedNode && unidentifiedNode in below)
            writefln!"  not identified: %s"(below[unidentifiedNode].to!string);
    }
    foreach (cache; found.keys.sort)
        writefln!"cache %s: walked %s, slabinfo active %s"(cache, found[cache],
            active.get(cache, 0));
    long allInodes;
    foreach (cache, count; found)
        if (cache != "dentry")
            allInodes += count;
    // All that makes the result partial: the walk's gaps and those of the list of
    // filesystems.
    auto gaps = filesystems.gaps ~ result.gaps;
    if (filesystems.lacksBtrfsTypes)
        gaps ~= Gap(untoldBtrfs, 1);
    foreach (gap; gaps)
    {
        writefln!"gap %s: %s"(gap.count, gap.reason);
        // These were found, though they are in no cache.
        if (gap.reason == "Inodes of filesystems whose inode cache is not known")
            allInodes += gap.count;
    }
    writefln!"total dentries: walked %s, counted by the kernel %s before and %s after"(
        found.get("dentry", 0), counts.dentries, after.dentries);
    writefln!"total inodes: walked %s, counted by the kernel %s before and %s after"(
        allInodes, counts.inodes, after.inodes);
    writefln!"walked %s objects with %s workers in %.1f ms, %.2f us each, %s folder records at most"(
        steps, readers.length, micros / 1000.0, cast(double) micros / steps, result.peakRecords);
    writefln!"peak memory %s KiB, %s KiB before the walk"(peakKiB(), peakBefore);

    auto mounts = parseDeviceMounts(mountinfo);
    foreach (path; paths)
    {
        // Through a link or "..", the names on the way would be those of
        // another folder.
        enforce(isDir(path) && realpath(path.toStringz, null).fromStringz == path,
            path ~ " is not the plain path of a folder");
        ulong device;
        string point, root;
        size_t holding;
        foreach (number, list; mounts)
            foreach (mount; list)
            {
                immutable prefix = mount.point == "/" ? "/" : mount.point ~ "/";
                if ((path != mount.point && !path.startsWith(prefix))
                    || mount.point.length < point.length)
                    continue;
                holding = mount.point.length > point.length ? 1 : holding + 1;
                device = number;
                point = mount.point;
                root = mount.root;
            }
        enforce(holding == 1, text(holding, " mounts hold ", path));
        // Its node also has the root dentry and what the filesystem has no
        // folder for.
        enforce(path != point, path ~ " is a mount point");
        auto node = filesystems.devices[device];
        enforce(node, "the filesystem of " ~ path ~ " was not walked");
        foreach (part; (root ~ path[point.length .. $]).split("/"))
            if (part.length && node)
                node = childNode(tree, node, directoryName(part));
        // Only a folder with entries in memory has a node, and one that changed
        // during the walk has none either.
        if (!node)
        {
            writefln!"folder %s: not in the tree"(path);
            continue;
        }
        long dentries, inodes;
        if (node in below)
            foreach (cache, count; below[node])
                (cache == "dentry" ? dentries : inodes) += count;
        writefln!"folder %s: %s dentries, %s inodes"(path, dentries, inodes);
    }
}

void main(string[] args)
{
    enforce(args.length >= 2,
        "usage: ncmu-kernel-probe access|check DIR|walk WORKERS DIR...|inode-list|measure WHAT");
    if (args[1] == "measure")
        return measure(args[2]);

    auto result = probe();
    writeln("access: ", result.access);
    if (args[1] == "access")
        return;
    enforce(args[1] == "check" || args[1] == "walk" || args[1] == "inode-list",
        "unknown command");
    enforce(result.access == Access.ok, "kernel memory is not readable");
    auto kernel = result.kernel;
    if (args[1] == "walk")
        return walkSystem(kernel, args[2].to!size_t, args[3 .. $]);
    if (args[1] == "inode-list")
        return largestInodeList(kernel);
    auto symbols = kernel.symbols;
    enforce(symbols.vmemmapBase && symbols.superBlocks && symbols.shmMnt
        && symbols.blockdevSuperblock, "a symbol is missing");
    writefln!"symbols: %(%#x %)"([symbols.vmemmapBase, symbols.superBlocks, symbols.shmMnt,
        symbols.blockdevSuperblock]);
    writeln("kcore segments: ", kernel.kcore.segments.length);
    layouts(kernel);
    KcoreReader reader;
    enforce(reader.open(kernel.kcore) == 0, "cannot open kcore");
    walk(kernel, reader, args[2]);
    concurrentReads(kernel);
}
