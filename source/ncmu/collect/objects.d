/**
 * Which filesystems and folders hold inodes and dentries: schedules the walks
 * over them on the workers and sums what they find by folder. It knows nothing
 * of where the objects are; a source reads and checks them.
 *
 * The source is a type with one value for each job, used through `@nogc
 * nothrow` methods only. It has a `Handle`, by which a folder is found again,
 * and three cursors, `InodeCursor`, `RootCursor` and `ChildCursor`, which are
 * kept by the caller:
 *
 * - `InodeCursor inodes(size_t filesystem)` and
 *   `WalkStep nextInode(ref InodeCursor, out ListedInode)`: the inodes of a
 *   filesystem, by its index among those given.
 * - `RootCursor roots(size_t filesystem)` and
 *   `WalkStep nextRoot(ref RootCursor, out WalkRoot!Handle)`: its main root
 *   first, then the alternate ones.
 * - `ChildCursor children(Handle folder)` and
 *   `WalkStep nextChild(ref ChildCursor, out WalkEntry!Handle)`.
 * - `bool unchanged(Handle folder, const(char)[] name)`: reads a folder once
 *   more.
 *
 * After any step but `item`, a cursor is finished.
 *
 * A handle can be made by one job, opened by another and checked by a third, in
 * later batches, so it must not point into a job's buffers. Handles are kept in
 * memory that the GC does not see, and a source must not rely on it seeing a
 * cursor either: GC data that they refer to needs a live reference elsewhere.
 *
 * A job reads one list at a time, to its end: the inodes of a filesystem, its
 * roots, or the entries of a folder. A cursor is a place in a live list, and a
 * list that changes where it is cannot be followed on, so no job leaves one
 * waiting while it reads another list. Each folder found, a root among them,
 * waits in one list that all jobs take from, the one found last first. This
 * orders the lists of one job, not those of different jobs: another job may take
 * a folder before the list it was found in has ended.
 *
 * The list of waiting folders has no bound of its own. With one job it holds no
 * more than the roots that wait, of any filesystem, as all lists of roots are
 * read first, and the subfolders of the folders on the path to the one being
 * read; with several, what one found can lie below what another finds, and wait
 * for that too, up to every folder there is. A job returns after a number of
 * steps, keeping its cursor for the next batch, and at once if there is nothing
 * to take, so it never waits for work.
 *
 * Only folders get a record. A record is finished once its own list and all of
 * its subfolders are. What a job counts in the list it reads stays in the job
 * until the list ends. The members of a record that other jobs add to are read
 * and written under the mutex, until `pending` is 0: from then on the record is
 * that of the job that brought it there.
 */
module ncmu.collect.objects;

import core.atomic : atomicLoad, atomicOp, atomicStore;
import core.stdc.stdlib : calloc, free;
import core.sys.posix.pthread : pthread_mutex_destroy, pthread_mutex_init, pthread_mutex_lock,
    pthread_mutex_t, pthread_mutex_unlock;
import ncmu.collect.assemble : FolderObjects;
import ncmu.collect.collector : Gap, WorkerJob;
import ncmu.collect.files : maxDepth;
import ncmu.collect.filesystems : unidentified;
import ncmu.collect.filetree;
import ncmu.collect.join : JobRunner;
import ncmu.model.model : Role;
import std.algorithm : any, canFind, map, max, min, sort;
import std.array : array;
import std.exception : enforce;
import std.string : representation;

/// What a step of a cursor gave.
enum WalkStep : ubyte { item, end, unreadable, changed }

struct ListedInode
{
    /// A dentry is its name.
    bool aliased;
    /// Of an inode without one, the ID of its Btrfs subvolume, or 0.
    ulong subvolume;
}

/// A dentry.
struct WalkEntry(Handle)
{
    /// Its inode counts here.
    bool counted;
    bool hasChildren;
    /// Of a dentry with children, what they are opened and it is checked with.
    Handle handle;
    /// Needed only for a dentry with children, and valid until the next step.
    const(char)[] name;
}

struct WalkRoot(Handle)
{
    WalkEntry!Handle entry;
    /// Of an alternate root, the ID of its Btrfs subvolume, or 0.
    ulong subvolume;
}

struct WalkedFilesystem
{
    uint node;
    /// The cache of its inodes, or null if that is not known.
    string inodeCache;
}

/// The system's counts when the walk begins.
struct ObjectCounts
{
    long inodes, dentries;
}

struct WalkLimits
{
    /// Steps a job takes in a batch: 20 ms at 5 us each.
    size_t batchSteps = 4096;
}

struct WalkedObjects
{
    /// What `Readings.objects` takes.
    FolderObjects[][string] objects;
    Gap[] gaps;
    /// The most folder records held at once.
    size_t peakRecords;
}

/// How far the objects of a filesystem may go beyond the system's counts, which
/// are of all filesystems, but of an earlier moment. A list of inodes ends there.
/// Dentries within it are all walked; a walk that goes on ends at most
/// `reserveStep` for each job beyond it.
private long bound(long counted) pure nothrow @nogc
{
    return counted + counted / 8 + 65_536;
}

/// Dentries a job takes of a filesystem's bound at a time.
private enum reserveStep = 256;

private enum Cause
{
    inodesUnreadable,
    inodesChanged,
    entriesUnreadable,
    entriesChanged,
    lostFolder,
    tooDeep,
    moreInodes,
    moreDentries,
    unknownCache
}

private immutable string[Cause.max + 1] causes = [
    "Lists of inodes that could not be read to the end",
    "Lists of inodes that changed while they were read",
    "Lists of folder entries that could not be read to the end",
    "Lists of folder entries that changed while they were read",
    "Folders not shown because they changed during the scan or their name holds a slash",
    "Folders nested too deeply to be read",
    "Lists of inodes that went on beyond the system's count of inodes",
    "Filesystems with more folder entries than the system counted, not read to the end",
    "Inodes of filesystems whose inode cache is not known"
];

version (unittest)
{
    package(ncmu) shared long heldBlocks;
    /// If not negative, how many allocations succeed before one fails.
    package(ncmu) shared long allocationsLeft = -1;
}

/// Zeroed memory outside the GC, or null.
private void* allocate(size_t size) @nogc nothrow
{
    version (unittest)
        if (atomicOp!"-="(allocationsLeft, 1) == -1)
            return null;
    auto memory = calloc(1, size);
    version (unittest)
        if (memory !is null)
            atomicOp!"+="(heldBlocks, 1);
    return memory;
}

private void deallocate(void* memory) @nogc nothrow
{
    version (unittest)
        if (memory !is null)
            atomicOp!"-="(heldBlocks, 1);
    free(memory);
}

/// A folder, or a root with children. Its name follows it in memory.
private struct Record(Handle)
{
    /// Null for a root.
    Record* parent;
    /// Among all records there are.
    Record* previous, next;
    /// The subfolders that will be shown.
    Record* firstKept;
    union
    {
        /// Of a folder that will be shown, the next one in the folder above.
        Record* nextKept;
        /// Of one that waits to be listed, the next such.
        Record* nextWaiting;
    }
    Handle handle;
    /// Counted in this folder, or in folders below it that are not shown.
    long dentries, inodes;
    /// The size of all that was counted in it and below it.
    long bytes;
    /// Of an alternate root, its subvolume.
    ulong subvolume;
    /// Its own list, until that ends, and its unfinished subfolders.
    uint pending;
    uint filesystem;
    uint depth;
    /// Under an alternate root, and so never shown.
    bool alternate;
    size_t nameLength;

    const(char)[] name() const @nogc nothrow
    {
        return (cast(const(char)*)(&this + 1))[0 .. nameLength];
    }
}

/// Counts that belong to a filesystem's node or to an entry below it that is not
/// a folder, one set for each. In memory of one job.
private struct Tally
{
    static struct Entry
    {
        ulong subvolume;
        uint filesystem;
        /// Of the `<not identified>` of the filesystem or subvolume, not of the
        /// filesystem's node.
        bool unidentified;
        bool used;
        long dentries, inodes;
    }

    Entry[] entries;
    private size_t count;

    /// Returns false without memory.
    bool add(uint filesystem, bool unidentified, ulong subvolume, long dentries, long inodes)
        @nogc nothrow
    {
        if (10 * (count + 1) > 7 * entries.length && !grow())
            return false;
        auto entry = find(filesystem, unidentified, subvolume);
        if (!entry.used)
        {
            *entry = Entry(subvolume, filesystem, unidentified, true);
            ++count;
        }
        entry.dentries += dentries;
        entry.inodes += inodes;
        return true;
    }

    /// The entry of this key, or the unused one where it goes.
    private Entry* find(uint filesystem, bool unidentified, ulong subvolume) @nogc nothrow
    {
        auto hash = (subvolume * 0x9e37_79b9_7f4a_7c15 >> 32) + 2 * filesystem + unidentified;
        for (auto at = hash & (entries.length - 1);; at = (at + 1) & (entries.length - 1))
        {
            auto entry = &entries[at];
            if (!entry.used || (entry.filesystem == filesystem
                    && entry.unidentified == unidentified && entry.subvolume == subvolume))
                return entry;
        }
    }

    private bool grow() @nogc nothrow
    {
        immutable length = max(16, 2 * entries.length);
        auto memory = cast(Entry*) allocate(length * Entry.sizeof);
        if (memory is null)
            return false;
        auto old = entries;
        entries = memory[0 .. length];
        foreach (ref entry; old)
            if (entry.used)
                *find(entry.filesystem, entry.unidentified, entry.subvolume) = entry;
        deallocate(old.ptr);
        return true;
    }

    void release() @nogc nothrow
    {
        deallocate(entries.ptr);
        entries = null;
    }
}

private struct FilesystemState(Handle)
{
    bool knownCache;
    long inodeSize;
    /// Dentries of its bound that jobs have taken, and whether one found none.
    shared long reservedDentries;
    shared bool overBound;
    /// The record of its main root, once that is finished.
    Record!Handle* root;
}

private enum Kind : ubyte { inodes, roots, folder }

/// An item that is there from the start.
private struct Item
{
    Kind kind;
    uint filesystem;
}

/// What the jobs share.
private struct Work(Handle)
{
    pthread_mutex_t mutex;

    // Under the mutex.
    Record!Handle* records;
    size_t live, peak;
    Item[] items;
    size_t nextItem;
    /// The folders whose lists no job has begun, the last found first.
    Record!Handle* waiting;

    // Set before the first batch.
    FilesystemState!Handle[] filesystems;
    long inodeBound, dentryBound;
    long dentrySize;
    long pruneBelow;
    size_t batchSteps;

    void lock() @nogc nothrow
    {
        immutable status = pthread_mutex_lock(&mutex);
        assert(status == 0);
    }

    void unlock() @nogc nothrow
    {
        immutable status = pthread_mutex_unlock(&mutex);
        assert(status == 0);
    }

    /// Under the mutex.
    void release(Record!Handle* record) @nogc nothrow
    {
        if (record.previous is null)
            records = record.next;
        else
            record.previous.next = record.next;
        if (record.next !is null)
            record.next.previous = record.previous;
        --live;
        deallocate(record);
    }
}

private struct Job(Source)
{
    alias Handle = Source.Handle;

    /// The list that a job reads.
    static struct List
    {
        Kind kind;
        uint filesystem;
        /// Items the list of inodes or of roots has given.
        long given;
        /// Of a folder, its record and what was counted in its list.
        Record!Handle* folder;
        long dentries, inodes;
        union
        {
            Source.InodeCursor inodeCursor;
            Source.RootCursor rootCursor;
            Source.ChildCursor childCursor;
        }
    }

    Work!Handle* work;
    Source* source;
    List list;
    /// Whether `list` has more to give.
    bool reading;
    /// By filesystem: dentries taken of the bound and not walked yet, inodes
    /// that the trees counted, and inodes of the list that have a name.
    long[] allowance, treeInodes, listedAliased;
    Tally tally;
    long[Cause.max + 1] gaps;
    /// Objects walked in the batch.
    size_t walked;
    bool failed;

    static void run(void* data) @nogc nothrow
    {
        auto job = cast(Job*) data;
        job.walked = 0;
        foreach (step; 0 .. job.work.batchSteps)
        {
            if (job.failed || (!job.reading && !job.take()))
                return;
            job.step();
        }
    }

    /// Begin a list. Returns false if there is none to take.
    private bool take() @nogc nothrow
    {
        Record!Handle* folder;
        Item item;
        work.lock();
        immutable initial = work.nextItem < work.items.length;
        if (initial)
            item = work.items[work.nextItem++];
        else if (work.waiting !is null)
        {
            folder = work.waiting;
            work.waiting = folder.nextWaiting;
        }
        work.unlock();
        if (folder !is null)
        {
            list = List(Kind.folder, folder.filesystem);
            list.folder = folder;
            list.childCursor = source.children(folder.handle);
        }
        else if (!initial)
            return false;
        else
        {
            list = List(item.kind, item.filesystem);
            if (item.kind == Kind.inodes)
                list.inodeCursor = source.inodes(item.filesystem);
            else
                list.rootCursor = source.roots(item.filesystem);
        }
        reading = true;
        return true;
    }

    private void step() @nogc nothrow
    {
        final switch (list.kind)
        {
            case Kind.inodes:
                nextInode();
                break;
            case Kind.roots:
                nextRoot();
                break;
            case Kind.folder:
                nextChild();
                break;
        }
    }

    /// Count the failure that ended a list, if one did.
    private void ended(WalkStep step, Cause unreadable, Cause changed) @nogc nothrow
    {
        final switch (step)
        {
            case WalkStep.item:
                assert(false);
            case WalkStep.end:
                break;
            case WalkStep.unreadable:
                ++gaps[unreadable];
                break;
            case WalkStep.changed:
                ++gaps[changed];
                break;
        }
    }

    private void add(uint filesystem, bool unidentified, ulong subvolume, long dentries,
        long inodes) @nogc nothrow
    {
        if (!tally.add(filesystem, unidentified, subvolume, dentries, inodes))
            failed = true;
    }

    private void nextInode() @nogc nothrow
    {
        immutable fs = list.filesystem;
        if (list.given == work.inodeBound)
        {
            ++gaps[Cause.moreInodes];
            reading = false;
            return;
        }
        ListedInode inode;
        immutable step = source.nextInode(list.inodeCursor, inode);
        if (step != WalkStep.item)
        {
            ended(step, Cause.inodesUnreadable, Cause.inodesChanged);
            reading = false;
            return;
        }
        ++list.given;
        ++walked;
        if (inode.aliased)
            ++listedAliased[fs];
        else if (work.filesystems[fs].knownCache)
            add(fs, true, inode.subvolume, 0, 1);
        else
            ++gaps[Cause.unknownCache];
    }

    /// Whether the bound of the filesystem lets one more dentry be taken.
    private bool allowed(uint fs) @nogc nothrow
    {
        if (allowance[fs])
            return true;
        auto state = &work.filesystems[fs];
        immutable before = atomicOp!"+="(state.reservedDentries, reserveStep) - reserveStep;
        if (before >= work.dentryBound)
        {
            atomicStore(state.overBound, true);
            return false;
        }
        allowance[fs] = min(reserveStep, work.dentryBound - before);
        return true;
    }

    /// Note a dentry that the source gave. Returns the number of inodes it
    /// counts in its folder, which is none without a known cache.
    private long count(uint fs, const ref WalkEntry!Handle entry) @nogc nothrow
    {
        --allowance[fs];
        ++walked;
        treeInodes[fs] += entry.counted;
        return entry.counted && work.filesystems[fs].knownCache;
    }

    private long size(uint fs, long dentries, long inodes) @nogc nothrow
    {
        return dentries * work.dentrySize + inodes * work.filesystems[fs].inodeSize;
    }

    private void nextRoot() @nogc nothrow
    {
        immutable fs = list.filesystem;
        if (!allowed(fs))
        {
            reading = false;
            return;
        }
        WalkRoot!Handle root;
        immutable step = source.nextRoot(list.rootCursor, root);
        if (step != WalkStep.item)
        {
            ended(step, Cause.entriesUnreadable, Cause.entriesChanged);
            reading = false;
            return;
        }
        immutable alternate = list.given++ > 0;
        immutable subvolume = alternate ? root.subvolume : 0;
        immutable inodes = count(fs, root.entry);
        if (!root.entry.hasChildren)
        {
            add(fs, alternate, subvolume, 1, inodes);
            return;
        }
        Record!Handle record = { handle: root.entry.handle, dentries: 1, inodes: inodes,
            bytes: size(fs, 1, inodes), subvolume: subvolume, filesystem: fs,
            alternate: alternate };
        create(record, null);
    }

    private void nextChild() @nogc nothrow
    {
        immutable fs = list.filesystem;
        if (!allowed(fs))
        {
            endList();
            return;
        }
        WalkEntry!Handle entry;
        immutable step = source.nextChild(list.childCursor, entry);
        if (step != WalkStep.item)
        {
            ended(step, Cause.entriesUnreadable, Cause.entriesChanged);
            endList();
            return;
        }
        ++list.dentries;
        list.inodes += count(fs, entry);
        if (!entry.hasChildren)
            return;
        auto folder = list.folder;
        if (folder.depth == maxDepth)
        {
            ++gaps[Cause.tooDeep];
            return;
        }
        Record!Handle record = { parent: folder, handle: entry.handle, filesystem: fs,
            depth: folder.depth + 1, alternate: folder.alternate };
        create(record, entry.name);
    }

    /// Make a record, and let it wait to be listed.
    private void create(ref Record!Handle value, const(char)[] name) @nogc nothrow
    {
        auto record = cast(Record!Handle*) allocate(value.sizeof + name.length);
        if (record is null)
        {
            failed = true;
            return;
        }
        *record = value;
        record.pending = 1;
        record.nameLength = name.length;
        (cast(char*)(record + 1))[0 .. name.length] = name[];

        work.lock();
        record.next = work.records;
        if (work.records !is null)
            work.records.previous = record;
        work.records = record;
        work.peak = max(work.peak, ++work.live);
        if (record.parent !is null)
            ++record.parent.pending;
        record.nextWaiting = work.waiting;
        work.waiting = record;
        work.unlock();
    }

    /// End the list of a folder.
    private void endList() @nogc nothrow
    {
        auto folder = list.folder;
        immutable bytes = size(list.filesystem, list.dentries, list.inodes);
        work.lock();
        folder.dentries += list.dentries;
        folder.inodes += list.inodes;
        folder.bytes += bytes;
        immutable last = --folder.pending == 0;
        work.unlock();
        reading = false;
        if (last)
            finish(folder);
    }

    /// Settle a record that nothing is added to any more, and each folder above
    /// that this finishes.
    private void finish(Record!Handle* record) @nogc nothrow
    {
        while (true)
        {
            auto parent = record.parent;
            if (parent is null)
            {
                if (!record.alternate)
                {
                    work.filesystems[record.filesystem].root = record;
                    return;
                }
                add(record.filesystem, true, record.subvolume, record.dentries, record.inodes);
                work.lock();
                work.release(record);
                work.unlock();
                return;
            }
            immutable keep = !record.alternate && record.dentries
                && record.bytes >= work.pruneBelow;
            // Reads memory, so before the mutex is taken.
            immutable lost = keep && (record.name.representation.canFind('/')
                || !source.unchanged(record.handle, record.name));
            work.lock();
            // Also of a folder that is not shown, whose counts go elsewhere.
            parent.bytes += record.bytes;
            if (lost)
                discard(record);
            else
            {
                if (keep)
                {
                    record.nextKept = parent.firstKept;
                    parent.firstKept = record;
                }
                else
                {
                    parent.dentries += record.dentries;
                    parent.inodes += record.inodes;
                    work.release(record);
                }
            }
            immutable last = --parent.pending == 0;
            work.unlock();
            if (!last)
                return;
            record = parent;
        }
    }

    /// Count a folder that is not shown, and those kept below it, as not
    /// identified on the filesystem. Under the mutex.
    private void discard(Record!Handle* record) @nogc nothrow
    {
        record.nextKept = null;
        for (auto rest = record; rest !is null;)
        {
            auto folder = rest;
            rest = folder.nextKept;
            for (auto child = folder.firstKept; child !is null;)
            {
                auto next = child.nextKept;
                child.nextKept = rest;
                rest = child;
                child = next;
            }
            add(folder.filesystem, true, 0, folder.dentries, folder.inodes);
            work.release(folder);
        }
        ++gaps[Cause.lostFolder];
    }
}

/**
 * Walk the objects of `filesystems`, with one source in `sources` for each job
 * that may run at once. `objectSizes` has the size of each cache's objects, and
 * folders whose objects take fewer bytes than `pruneBelow` are summed into the
 * folder above. The nodes of the others are added to `tree`.
 *
 * Where a tree has nothing but these objects, the result is that of `collapse`
 * on the result with `pruneBelow` 0, but for the cases below, by design. With
 * cached files in it too, a folder is still summed by its objects alone, while
 * `collapse` adds the sizes of both.
 *
 * - Folders of one name in one folder, as a removed one and a new one, are
 *   summed up or kept each by its own size, not by that of their node.
 * - A folder below `pruneBelow` is not read again, so one that has changed or
 *   whose name holds a slash is summed into the folder above like any other.
 * - The bytes of a folder that is not shown still count for the size of the
 *   folders above, which can be kept although what is shown in them is below
 *   `pruneBelow`.
 * - Objects of a cache that `objectSizes` does not have, or has as 0, take no
 *   bytes, so a folder with only such objects is summed into the folder above,
 *   while `collapse` leaves a subtree of no bytes where it is. `assemble` shows
 *   them as one gap, whichever folder they are in.
 *
 * `progress` is told how many more objects were walked and how many remain,
 * which is a guess: from the system's counts, and at least what a batch can
 * walk. It is called before the first batch and after each; none remain only at
 * the end.
 */
WalkedObjects walkObjects(Source)(Source[] sources, const WalkedFilesystem[] filesystems,
    const long[string] objectSizes, ObjectCounts counts, long pruneBelow, ref FileTree tree,
    JobRunner run, scope void delegate(size_t steps, size_t remaining) progress,
    WalkLimits limits = WalkLimits.init)
{
    alias Handle = Source.Handle;
    enum noMemory = "Not enough memory for the scan";
    assert(sources.length && limits.batchSteps);

    auto work = new Work!Handle;
    work.inodeBound = bound(counts.inodes);
    // Each job may hold dentries it has taken and not walked while another one
    // finds none left.
    work.dentryBound = bound(counts.dentries) + sources.length * reserveStep;
    work.dentrySize = objectSizes.get("dentry", 0);
    work.pruneBelow = pruneBelow;
    work.batchSteps = limits.batchSteps;
    work.filesystems = new FilesystemState!Handle[filesystems.length];
    foreach (i, ref filesystem; filesystems)
    {
        auto state = &work.filesystems[i];
        state.knownCache = filesystem.inodeCache !is null;
        if (state.knownCache)
            state.inodeSize = objectSizes.get(filesystem.inodeCache, 0);
        work.items ~= Item(Kind.inodes, cast(uint) i);
        work.items ~= Item(Kind.roots, cast(uint) i);
    }

    auto jobs = new Job!Source[sources.length];
    enforce(pthread_mutex_init(&work.mutex, null) == 0, "Cannot create a mutex");
    // After a failed check in a job, `run` does not return.
    scope(exit)
    {
        foreach (ref job; jobs)
            job.tally.release();
        while (work.records !is null)
            work.release(work.records);
        pthread_mutex_destroy(&work.mutex);
    }
    WorkerJob[] batch;
    foreach (i, ref job; jobs)
    {
        job.work = work;
        job.source = &sources[i];
        job.allowance = new long[filesystems.length];
        job.treeInodes = new long[filesystems.length];
        job.listedAliased = new long[filesystems.length];
        batch ~= WorkerJob(&Job!Source.run, &job);
    }

    immutable estimate = counts.inodes + counts.dentries;
    immutable long atOnce = sources.length * limits.batchSteps;
    long done;
    bool more = filesystems.length > 0;
    progress(0, more ? max(estimate, atOnce) : 0);
    while (more)
    {
        run(batch);
        size_t walked;
        foreach (ref job; jobs)
        {
            enforce(!job.failed, noMemory);
            walked += job.walked;
        }
        done += walked;
        more = work.nextItem < work.items.length || work.waiting !is null
            || jobs.any!(job => job.reading);
        progress(walked, more ? max(estimate - done, atOnce) : 0);
    }

    WalkedObjects result;
    result.peakRecords = work.peak;
    /// The counts, by cache and node. A walked cache has an entry even without.
    long[uint][string] found;
    found.require("dentry");
    foreach (ref filesystem; filesystems)
        if (filesystem.inodeCache !is null)
            found.require(filesystem.inodeCache);
    void put(uint fs, uint node, long dentries, long inodes)
    {
        if (dentries)
            found["dentry"].require(node) += dentries;
        if (inodes)
            found[filesystems[fs].inodeCache].require(node) += inodes;
    }

    // Parents before the folders in them.
    static struct Shown
    {
        Record!Handle* record;
        uint node;
    }
    foreach (i, ref state; work.filesystems)
    {
        if (state.root is null)
            continue;
        auto pending = [Shown(state.root, filesystems[i].node)];
        while (pending.length)
        {
            auto shown = pending[$ - 1];
            pending = pending[0 .. $ - 1];
            pending.assumeSafeAppend();
            put(cast(uint) i, shown.node, shown.record.dentries, shown.record.inodes);
            for (auto child = shown.record.firstKept; child !is null; child = child.nextKept)
                pending ~= Shown(child, tree.child(shown.node,
                    Part(directoryName(child.name.idup), Role.ordinary, false)));
            work.release(shown.record);
        }
    }
    assert(work.records is null, "A folder was not finished");

    long[Cause.max + 1] gaps;
    foreach (ref job; jobs)
    {
        gaps[] += job.gaps[];
        foreach (ref entry; job.tally.entries)
            if (entry.used)
            {
                immutable node = filesystems[entry.filesystem].node;
                put(entry.filesystem, entry.unidentified
                    ? unidentified(tree, node, entry.subvolume) : node, entry.dentries,
                    entry.inodes);
            }
    }
    foreach (i, ref filesystem; filesystems)
    {
        long listed, counted;
        foreach (ref job; jobs)
        {
            listed += job.listedAliased[i];
            counted += job.treeInodes[i];
        }
        // Inodes with a name that no tree led to.
        immutable unreached = max(0, listed - counted);
        if (filesystem.inodeCache is null)
            // Those of the trees are in no folder either.
            gaps[Cause.unknownCache] += counted + unreached;
        else if (unreached)
            put(cast(uint) i, unidentified(tree, filesystem.node, 0), 0, unreached);
    }
    foreach (ref state; work.filesystems)
        gaps[Cause.moreDentries] += atomicLoad(state.overBound);

    foreach (cache, nodes; found)
        result.objects[cache] = nodes.keys.sort.map!(node => FolderObjects(node, nodes[node]))
            .array;
    foreach (cause, count; gaps)
        if (count)
            result.gaps ~= Gap(causes[cause], count);
    return result;
}
