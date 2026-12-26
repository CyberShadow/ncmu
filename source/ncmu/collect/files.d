/**
 * Which files cached pages belong to, from the addresses of their mappings:
 * each mapping's inode, its filesystem and its path.
 *
 * Workers make the reads of kernel memory, with the safety rules of the
 * modules under `ncmu.kernel`. They read each mapping's inode and one of its
 * dentries, then the directories above, one level at a time and each directory
 * once, and then each inode again: what was found through one that has changed
 * is not used. A failure names fewer pages and is counted; it never fails the
 * scan.
 */
module ncmu.collect.files;

import core.atomic : atomicOp, atomicStore;
import ncmu.collect.collector : Gap, WorkerJob;
import ncmu.collect.filesystems;
import ncmu.collect.filetree;
import ncmu.collect.join : JobRunner, PageRow;
import ncmu.collect.mapped;
import ncmu.collect.system : makeDevice, pageBytes;
import ncmu.kernel.data : kernelPointer, word;
import ncmu.kernel.dentries;
import ncmu.kernel.inodes;
import ncmu.kernel.kcore : Reader, ReadStatus;
import ncmu.kernel.layout;
import ncmu.kernel.superblocks;
import ncmu.model.model : Role;
import std.algorithm : all, canFind, min, sort, startsWith;
import std.array : appender;
import std.ascii : isHexDigit;
import std.exception : enforce;
import std.format : format, formattedWrite;
import std.string : representation;

/// What the pages of a file are, for the Type hierarchy.
enum FileClass : ubyte { data, metadata, buffers }

struct NamedFile
{
    uint node;
    FileClass kind;
    /// The numbers that maps gives for a mapping of the file.
    ulong device, inode;
}

/// The files that were identified, by the address of their mapping.
struct FileIndex
{
    private static struct Entry
    {
        ulong mapping;
        NamedFile file;
    }

    /// Ascending.
    private MappedList!Entry entries;

    /// Addresses are added in ascending order.
    void add(ulong mapping, NamedFile file)
    {
        assert(!length || entries.items[$ - 1].mapping < mapping);
        entries.put(Entry(mapping, file));
    }

    size_t length() const @nogc nothrow
    {
        return entries.items.length;
    }

    /// The file, which is valid until another is added, or null.
    const(NamedFile)* opBinaryRight(string op : "in")(ulong mapping) const @nogc nothrow
    {
        auto items = entries.items;
        size_t low, high = items.length;
        while (low < high)
        {
            immutable middle = (low + high) / 2;
            if (items[middle].mapping < mapping)
                low = middle + 1;
            else
                high = middle;
        }
        return low < items.length && items[low].mapping == mapping ? &items[low].file : null;
    }

    const(NamedFile) opIndex(ulong mapping) const @nogc nothrow
    {
        auto file = mapping in this;
        assert(file !is null, "Not an identified file");
        return *file;
    }

    void release() @nogc nothrow
    {
        entries.release();
    }
}

/// Takes much memory, which its owner releases.
final class NamedFiles
{
    FileTree tree;
    FileIndex byMapping;
    /// Pages of mappings that could not be named, by reason.
    Gap[] gaps;

    void release() @nogc nothrow
    {
        tree.release();
        byMapping.release();
    }

    version (unittest) NamedFiles dup() const
    {
        auto result = new NamedFiles;
        tree.copyTo(result.tree);
        foreach (ref entry; byMapping.entries.items)
            result.byMapping.entries.put(entry);
        result.gaps = gaps.dup;
        return result;
    }
}

/// The files that have cached pages.
struct CachedFiles
{
    /// The addresses of their mappings, ascending.
    MappedArray!ulong mappings;
    /// How many pages each has.
    MappedArray!long pages;

    void release() @nogc nothrow
    {
        mappings.release();
        pages.release();
    }
}

/// Those whose pages `rows` has the identity of.
CachedFiles cachedFiles(const PageRow[] rows)
{
    static struct Part
    {
        ulong mapping;
        long bytes;
    }
    size_t length;
    foreach (ref row; rows)
        length += row.key.identity != 0;
    auto parts = new MappedArray!Part(length);
    scope(exit) parts.release();
    size_t filled;
    foreach (ref row; rows)
        if (row.key.identity)
            parts[filled++] = Part(row.key.identity, row.amount.represented);
    parts.items.sort!((a, b) => a.mapping < b.mapping);

    size_t count;
    foreach (i, ref part; parts.items)
        count += !i || parts[i - 1].mapping != part.mapping;
    auto result = CachedFiles(new MappedArray!ulong(count), new MappedArray!long(count));
    size_t at;
    foreach (i, ref part; parts.items)
    {
        if (i && parts[i - 1].mapping != part.mapping)
            ++at;
        result.mappings[at] = part.mapping;
        result.pages[at] += part.bytes;
    }
    // Each file page stands for itself once.
    foreach (ref pages; result.pages.items)
        pages /= pageBytes;
    return result;
}

/// Directories above a file that are followed. Also ends a cycle.
enum maxDepth = 2048;
/// Mappings or directories one worker takes at a time.
private enum batchItems = 128;
/// Items between two reports of progress, for each worker.
private enum batchesPerReport = 8;

private enum Outcome : ubyte
{
    /// Not read, as after a failed job.
    unread,
    found,
    /// The inode is known and the kernel holds no name of it.
    unnamed,
    /// The inode is known and its name could not be read.
    nameUnread,
    unreadable,
    changed
}

private struct FileRecord
{
    Outcome outcome;
    uint superblock;
    Inode inode;
    /// Of a Btrfs file where Btrfs types are known, the ID of its subvolume,
    /// or 0 if that could not be read.
    ulong subvolume;
    /// Of files that are named by a dentry. The name is in a worker's arena.
    Dentry leaf;
}

private struct Directory
{
    DentryStatus status;
    Dentry dentry;
}

private enum Pass : ubyte { files, directories, verify }

static assert(maxName <= Arena.chunkCapacity);

/// What the workers share. Written by the coordinator between batches only.
private struct Work
{
    Pass pass;
    FileLayout layout;
    /// Sorted by address.
    const(Superblock)[] superblocks;
    const(ulong)[] mappings;
    FileRecord[] records;
    const(ulong)[] dentries;
    Directory[] directories;
    shared size_t next;
    size_t end;

    /// The index of the superblock at `address`, or -1.
    ptrdiff_t superblock(ulong address) const @nogc nothrow
    {
        size_t low, high = superblocks.length;
        while (low < high)
        {
            auto middle = (low + high) / 2;
            if (superblocks[middle].address < address)
                low = middle + 1;
            else
                high = middle;
        }
        return low < superblocks.length && superblocks[low].address == address ? low : -1;
    }
}

private struct FileJob(File)
{
    Work* work;
    Reader!File* reader;
    /// The names that this worker found.
    Arena arena;
    bool failed;
    ubyte[maxStructBytes] buffer;
    ubyte[maxName + 1] name;

    static void run(void* data) @nogc nothrow
    {
        auto job = cast(FileJob*) data;
        while (true)
        {
            auto start = atomicOp!"+="(job.work.next, batchItems) - batchItems;
            if (start >= job.work.end || job.failed)
                return;
            foreach (i; start .. min(start + batchItems, job.work.end))
                final switch (job.work.pass)
                {
                    case Pass.files:
                        job.file(job.work.mappings[i], job.work.records[i]);
                        break;
                    case Pass.directories:
                        job.directory(job.work.dentries[i], job.work.directories[i]);
                        break;
                    case Pass.verify:
                        job.verify(job.work.mappings[i], job.work.records[i]);
                        break;
                }
        }
    }

    private bool keep(ref Dentry dentry) @nogc nothrow
    {
        dentry.name = arena.add(dentry.name);
        if (dentry.name !is null)
            return true;
        failed = true;
        return false;
    }

    private void file(ulong mapping, ref FileRecord record) @nogc nothrow
    {
        final switch (readInode(*reader, work.layout.inode, mapping, buffer[], record.inode))
        {
            case InodeStatus.ok:
                break;
            case InodeStatus.unreadable:
                record.outcome = Outcome.unreadable;
                return;
            case InodeStatus.changed:
                record.outcome = Outcome.changed;
                return;
        }
        auto index = work.superblock(record.inode.sb);
        if (index < 0)
        {
            record.outcome = Outcome.changed;
            return;
        }
        record.superblock = cast(uint) index;
        record.outcome = Outcome.found;
        auto superblock = &work.superblocks[index];
        // Neither has a name.
        if (superblock.kind == SuperKind.blockDevices
            || record.inode.address == superblock.btreeInode)
            return;
        auto status = aliasOf(*reader, work.layout.inode, work.layout.dentry, record.inode,
            buffer[], name[], record.leaf);
        if (status == DentryStatus.ok)
        {
            keep(record.leaf);
            return;
        }
        record.outcome = status == DentryStatus.none ? Outcome.unnamed : Outcome.nameUnread;
        record.leaf = Dentry.init;
    }

    private void directory(ulong address, ref Directory result) @nogc nothrow
    {
        result.status = readDentry(*reader, work.layout.dentry, address, buffer[], name[],
            result.dentry);
        if (result.status == DentryStatus.ok)
            keep(result.dentry);
        else
            result.dentry = Dentry.init;
    }

    private void verify(ulong mapping, ref FileRecord record) @nogc nothrow
    {
        if (record.outcome == Outcome.unreadable || record.outcome == Outcome.changed)
            return;
        // Before the check, as what it leads to is of the file only if the
        // inode still is.
        if (work.superblocks[record.superblock].type == "btrfs" && !work.layout.btrfs.isNull)
            record.subvolume = subvolume(record.inode.address);
        Inode again;
        auto status = readInode(*reader, work.layout.inode, mapping, buffer[], again);
        if (status == InodeStatus.unreadable)
            record.outcome = Outcome.unreadable;
        else if (status != InodeStatus.ok || !sameInode(record.inode, again))
            record.outcome = Outcome.changed;
    }

    /// The ID of the tree that the Btrfs inode at `inode` is in, or 0 if it
    /// cannot be read, its root is no pointer or its root changes meanwhile.
    private ulong subvolume(ulong inode) @nogc nothrow
    {
        auto btrfs = work.layout.btrfs.get;
        immutable address = inode - btrfs.vfsInode;
        immutable pointer = address + btrfs.root;
        ubyte[8] root, id, again;
        if (!kernelPointer(address) || reader.read(pointer, root[]) != ReadStatus.ok
            || !kernelPointer(word!ulong(root[], 0))
            || reader.read(word!ulong(root[], 0) + btrfs.rootId, id[]) != ReadStatus.ok
            || reader.read(pointer, again[]) != ReadStatus.ok || again != root)
            return 0;
        return word!ulong(id[], 0);
    }
}

/// Runs passes over arrays, a batch of jobs at a time.
private struct Pool(File)
{
    Work* work;
    FileJob!File[] jobs;
    JobRunner run;

    void pass(Pass pass, size_t length, scope void delegate(size_t done) progress)
    {
        work.pass = pass;
        immutable step = jobs.length * batchItems * batchesPerReport;
        for (size_t at; at < length; at += step)
        {
            work.end = min(length, at + step);
            atomicStore(work.next, at);
            WorkerJob[] batch;
            foreach (ref job; jobs)
                batch ~= WorkerJob(&FileJob!File.run, &job);
            run(batch);
            foreach (ref job; jobs)
                enforce(!job.failed, "Not enough memory for the scan");
            if (progress !is null)
                progress(work.end - at);
        }
    }

    /// Not to be reached while a job can still run.
    void release()
    {
        foreach (ref job; jobs)
            job.arena.release();
    }
}

/// The folder for a file of the shared memory the kernel keeps to itself, by
/// the name of its dentry.
private string sharedMemoryFolder(const(char)[] name)
{
    if (name.startsWith("memfd:"))
        return memfdName;
    if (name.length == 12 && name.startsWith("SYSV") && name[4 .. $].representation.all!isHexDigit)
        return sysvName;
    return otherSharedMemoryName;
}

private struct Naming
{
    NamedFiles result;
    const(Work)* work;
    const(uint)[] filesystems;
    size_t[ulong] directoryIndex;
    Directory[] directories;
    private static struct CachedDirectory
    {
        /// The address of the superblock that the way up was checked against.
        ulong filesystem;
        ulong directory;
        bool removed;
    }

    /// The node of each directory.
    private Placed[CachedDirectory] nodes;

    private static struct Placed
    {
        /// `failed` for a directory that has no path.
        uint node;
        /// How many directories its path has.
        uint depth;
    }

    private enum failed = uint.max;

    /// The name of the file being named. There are many, and the tree keeps a
    /// copy, so they share one buffer.
    private char[] name_;

    /// `name` and then the device and inode numbers of the file, until the next
    /// call.
    private string fileName(scope const(char)[] name, const ref FileRecord record)
    {
        auto superblock = &work.superblocks[record.superblock];
        name_.length = 0;
        name_.assumeSafeAppend();
        auto output = appender(&name_);
        output.put(name);
        output.formattedWrite!" [%s:%s]"(makeDevice(superblock.major, superblock.minor),
            record.inode.ino);
        return cast(string) name_;
    }

    /// A folder, or the entry that files without a name share.
    private uint child(uint parent, string name, Role role = Role.ordinary, bool generated = false)
    {
        return result.tree.child(parent, Part(name, role, generated));
    }

    /// The node of one file. Its name may be another's too, as those of two
    /// SysV segments with one ID in two IPC namespaces are.
    private uint file(uint parent, string name, Role role = Role.ordinary, bool generated = false)
    {
        return result.tree.distinct(parent, Part(name, role, generated));
    }

    /// The node of the directory at `address`, below `base`, which is that of
    /// the filesystem or of its removed files.
    private uint directory(ulong address, const ref Superblock superblock, uint base, bool removed)
    {
        ulong[] chain;
        auto above = Placed(base);
        for (auto at = address; at != superblock.root;)
        {
            if (auto known = CachedDirectory(superblock.address, at, removed) in nodes)
            {
                above = *known;
                break;
            }
            if (chain.length == maxDepth)
            {
                // The directories on the way can be within the limit, so only
                // the one asked for is marked, which is this deep for any file.
                nodes[CachedDirectory(superblock.address, address, removed)] = Placed(failed);
                return failed;
            }
            auto index = at in directoryIndex;
            auto found = index is null ? null : &directories[*index];
            // A removed file can be in a removed directory. A dentry that is
            // its own parent without being the root is connected to nothing.
            if (found is null || found.status != DentryStatus.ok
                || found.dentry.sb != superblock.address || (!removed && !found.dentry.hashed)
                || found.dentry.parent == at || found.dentry.name.canFind('/'))
            {
                above = Placed(failed);
                break;
            }
            chain ~= at;
            at = found.dentry.parent;
        }
        foreach_reverse (at; chain)
        {
            // The limit is on the whole path, however much of it was known.
            if (above.depth == maxDepth)
                above = Placed(failed);
            if (above.node != failed)
                above = Placed(child(above.node,
                    directoryName(directories[directoryIndex[at]].dentry.name.idup)),
                    above.depth + 1);
            nodes[CachedDirectory(superblock.address, at, removed)] = above;
        }
        return above.node;
    }

    /// The path below its filesystem of a file named by dentries, or `failed`.
    private uint path(const ref FileRecord record, const ref Superblock superblock)
    {
        if (!kernelPointer(superblock.root))
            return failed;
        auto fs = filesystems[record.superblock];
        auto leaf = &record.leaf;
        auto removed = !record.inode.links;
        auto base = removed ? child(fs, deletedStillOpen, Role.remainder, true) : fs;
        // Such as a directory whose pages are in its own inode, at the root.
        if (leaf.address == superblock.root)
            return file(base, fileName("<root directory>", record), Role.remainder, true);
        if ((!removed && !leaf.hashed) || leaf.parent == leaf.address || leaf.name.canFind('/'))
            return failed;
        auto above = directory(leaf.parent, superblock, base, removed);
        return above == failed ? failed : file(above, fileName(leaf.name, record));
    }

    /// Whether the subvolume of a file of this filesystem is told.
    private bool hasSubvolumes(const ref Superblock superblock)
    {
        return superblock.type == "btrfs" && !work.layout.btrfs.isNull;
    }

    /// Whether a file without a path cannot be put under its subvolume.
    bool lostSubvolume(const ref FileRecord record)
    {
        return hasSubvolumes(work.superblocks[record.superblock]) && !record.subvolume;
    }

    /// Where a file without a path goes. Only one of a filesystem whose
    /// subvolumes are told has one.
    private uint unnamed(const ref FileRecord record)
    {
        return unidentified(result.tree, filesystems[record.superblock], record.subvolume);
    }

    /// Returns false for a file that has no path although its inode was read.
    private bool name(ulong mapping, const ref FileRecord record)
    {
        auto superblock = &work.superblocks[record.superblock];
        auto fs = filesystems[record.superblock];
        NamedFile found = { node: failed };
        if (record.inode.address == superblock.btreeInode)
            found = NamedFile(file(fs, metadataName, Role.ordinary, true), FileClass.metadata);
        else if (superblock.kind == SuperKind.blockDevices)
            // The inode of a block device has its device number.
            found = NamedFile(file(fs, format(blockDevicePrefix ~ "%s:%s>",
                record.inode.ino >> 20, record.inode.ino & 0xfffff)), FileClass.buffers);
        else if (record.outcome == Outcome.found)
        {
            if (superblock.kind == SuperKind.sharedMemory)
                found.node = file(child(fs, sharedMemoryFolder(record.leaf.name), Role.ordinary,
                    true), fileName(record.leaf.name, record));
            else
                found.node = path(record, *superblock);
        }
        auto named = found.node != failed;
        if (!named)
            found.node = unnamed(record);
        found.device = makeDevice(superblock.major, superblock.minor);
        found.inode = record.inode.ino;
        result.byMapping.add(mapping, found);
        return named;
    }
}

/**
 * Name the files of the pages with these mappings; `pages` says how many each
 * has; the addresses ascend. There is one reader in `readers` for each job that may run at once.
 * `progress` is told how many more steps were done and how many remain: three
 * for each mapping, to read, verify and name it, and one for each directory,
 * which count once they are found. None remain only at the end.
 *
 * `result.tree` holds the nodes of `filesystems`; the nodes of the files are
 * added to it.
 */
void nameFiles(File)(NamedFiles result, Reader!File[] readers, const FileLayout layout,
    const Filesystems filesystems, const(ulong)[] mappings, const(long)[] pages,
    JobRunner run, scope void delegate(size_t steps, size_t remaining) progress)
{
    assert(mappings.length == pages.length);
    auto work = new Work;
    work.layout = layout;
    work.superblocks = filesystems.superblocks;
    work.mappings = mappings;
    // What the records refer to is in the arenas of the jobs.
    auto records = new MappedArray!FileRecord(mappings.length);
    scope(exit) records.release();
    work.records = records.items;
    auto pool = Pool!File(work, new FileJob!File[readers.length], run);
    foreach (i, ref job; pool.jobs)
    {
        job.work = work;
        job.reader = &readers[i];
    }
    // After a failed check in a job, `run` does not return.
    scope(exit) pool.release();

    auto naming = Naming(result, work, filesystems.nodes);

    size_t done, total = 3 * mappings.length;
    void advance(size_t steps)
    {
        done += steps;
        progress(steps, total - done);
    }
    pool.pass(Pass.files, mappings.length, &advance);

    // The directories above, level by level, each read once.
    ulong[] wanted;
    bool[ulong] asked;
    void want(ulong address, ulong superblock)
    {
        auto index = work.superblock(superblock);
        if (index >= 0 && address != work.superblocks[index].root && address !in asked)
        {
            asked[address] = true;
            wanted ~= address;
        }
    }
    foreach (ref record; work.records)
        if (record.outcome == Outcome.found && record.leaf.address &&
            work.superblocks[record.superblock].kind == SuperKind.ordinary &&
            record.leaf.address != work.superblocks[record.superblock].root)
            want(record.leaf.parent, record.inode.sb);
    foreach (depth; 0 .. maxDepth)
    {
        if (!wanted.length)
            break;
        auto level = wanted;
        wanted = null;
        work.dentries = level;
        work.directories = new Directory[level.length];
        total += level.length;
        pool.pass(Pass.directories, level.length, &advance);
        foreach (i, address; level)
        {
            auto found = work.directories[i];
            naming.directoryIndex[address] = naming.directories.length;
            naming.directories ~= found;
            if (found.status == DentryStatus.ok && found.dentry.parent != address)
                want(found.dentry.parent, found.dentry.sb);
        }
    }

    pool.pass(Pass.verify, mappings.length, &advance);

    long unreadable, changed, unnamed, nameUnread, unfollowed, unplaced;
    foreach (i, ref record; work.records)
    {
        bool identified = true;
        final switch (record.outcome)
        {
            case Outcome.unread:
                assert(false);
            case Outcome.unreadable:
                unreadable += pages[i];
                identified = false;
                break;
            case Outcome.changed:
                changed += pages[i];
                identified = false;
                break;
            case Outcome.unnamed:
                unnamed += pages[i];
                break;
            case Outcome.nameUnread:
                nameUnread += pages[i];
                break;
            case Outcome.found:
                break;
        }
        if (identified && !naming.name(mappings[i], record))
        {
            if (record.outcome == Outcome.found)
                unfollowed += pages[i];
            if (naming.lostSubvolume(record))
                unplaced += pages[i];
        }
        if ((i + 1) % (batchItems * batchesPerReport) == 0 || i + 1 == work.records.length)
            advance(i % (batchItems * batchesPerReport) + 1);
    }

    void gap(string reason, long count)
    {
        if (count)
            result.gaps ~= Gap(reason, count);
    }
    gap("Cached pages whose file could not be read", unreadable);
    gap("Cached pages whose file changed during the scan", changed);
    gap("Cached pages of files the kernel holds no name of", unnamed);
    gap("Cached pages of files whose name could not be read", nameUnread);
    gap("Cached pages of files whose path could not be followed", unfollowed);
    gap("Cached pages of Btrfs files whose subvolume could not be read", unplaced);
}
