/**
 * The full scan: every process and every page frame, joined. It needs the
 * frame numbers in page tables and the kpage files; `nativeCollector` checks
 * that before choosing it. Where kernel memory can be read, it also names the
 * files of cached pages, and finds the filesystems and folders that hold inodes
 * and dentries.
 *
 * Services are told apart where there is a cgroup v2 tree with memory counters,
 * which is decided before the scan starts. Elsewhere the tree is `oneGroup`, the only
 * sign of it that the join and assembly get besides the reason.
 *
 * /proc may be of a PID namespace below the first, and the mounted cgroup tree
 * may be part of the whole one, as in a container. What is outside is in no
 * list: its memory is that of unknown processes and of cgroups that the tree
 * lacks, which the scan says.
 */
module ncmu.collect.full;

import ncmu.collect.assemble;
import ncmu.collect.collector;
import ncmu.collect.files;
import ncmu.collect.filesystems;
import ncmu.collect.join;
import ncmu.collect.objects;
import ncmu.collect.objectsource;
import ncmu.collect.pages;
import ncmu.collect.processes;
import ncmu.collect.readers;
import ncmu.collect.system;
import ncmu.kernel.data : KernelDataException, KernelFile, kernelPointer, word;
import ncmu.kernel.kcore : KcoreReader, ReadStatus;
import ncmu.kernel.layout : FileLayout, fileLayout, Walks;
import ncmu.kernel.memmap : Memmap;
import ncmu.kernel.probe : Access, Kernel, KernelPaths, probe;
import std.algorithm : canFind, filter, min;
import std.array : array;
import std.conv : to;
import std.datetime.systime : Clock;
import std.datetime.timezone : UTC;
import std.exception : enforce;
import std.format : format;
import std.string : toStringz;

/// What the programs that test the scan change in it.
struct ScanOptions
{
    /// Read pagemaps in full, without PAGEMAP_SCAN.
    bool fullRead;
    /// Entries below this size are summed under their parent.
    long pruneBelow = 1024 * 1024;
    /// Find the folders that hold inodes and dentries, where that can be done.
    bool kernelObjects = true;
    /// Told what `assemble` tells them.
    void delegate(ref const RowReferences) references;
    void delegate(string type, long bytes) scanned;
}

/// Which of the system's processes /proc lists.
private enum Listing { all, part, unknown }

/**
 * Told by what process 2 is: kthreadd where /proc is of the first PID
 * namespace, and no kernel thread, or nothing, in any other. `error` and
 * `second` are those of the read of its stat.
 */
private Listing processListing(int error, lazy string second)
{
    if (!error)
        return isKernelThread(second) ? Listing.all : Listing.part;
    enforceOwnResources(error, "/proc/2/stat");
    return goneOnError(error, "/proc/2/stat") ? Listing.part : Listing.unknown;
}

unittest // Only a process 2 that is read, or is not there, says anything of the rest.
{
    import core.stdc.errno : EACCES, EIO, ENOENT, EPERM, ESRCH;
    import std.exception : assertThrown;

    assert(processListing(0, "2 (kthreadd) S 0 0 0 0 -1 2097280 0") == Listing.all);
    assert(processListing(0, "2 (sh) S 1 2 2 0 -1 4194432 0") == Listing.part);
    foreach (error; [ENOENT, ESRCH])
        assert(processListing(error, assert(0)) == Listing.part);
    foreach (error; [EACCES, EPERM])
        assert(processListing(error, assert(0)) == Listing.unknown);
    assertThrown(processListing(EIO, assert(0)));
}

private enum Phase { prepare, processes, system, pages, files, objects, arrange }

/// Estimated seconds per unit of each phase's work: the whole phase, a
/// process, a cgroup, a page frame, a step of naming files (two for each), an
/// inode or dentry (0.1 to 0.3 us measured in VMs) and the whole phase.
private enum prepareCost = 0.3, processCost = 0.002, groupCost = 0.002, frameCost = 2e-7,
    fileStepCost = 5e-6, objectCost = 2e-7, arrangeCost = 1.0;

/// A count with its thousands separated.
private string grouped(ulong value)
{
    auto text = value.to!string;
    for (auto at = cast(long) text.length - 3; at > 0; at -= 3)
        text = text[0 .. cast(size_t) at] ~ "," ~ text[cast(size_t) at .. $];
    return text;
}

private string gibibytes(ulong bytes)
{
    return grouped((bytes + (1UL << 29)) >> 30);
}

/// The progress of a full scan, with either system or synthetic data.
abstract class FullScanProgress : ThreadCollector
{
    protected this(ulong processes, ulong groups, ulong frames, ulong files, ulong objects)
    {
        super(["Prepare", "Processes", "System and services", "Memory pages", "Cached files",
                "Kernel objects", "Arrange"],
            [WorkEstimate(1, prepareCost), WorkEstimate(processes, processCost),
             WorkEstimate(groups, groupCost), WorkEstimate(frames, frameCost),
             WorkEstimate(files, fileStepCost), WorkEstimate(objects, objectCost),
             WorkEstimate(1, arrangeCost)]);
    }

    protected final void prepared(ulong processes, ulong frames)
    {
        expectWork(Phase.processes - Phase.prepare, processes);
        expectWork(Phase.pages - Phase.prepare, frames);
        endPhase();
    }

    protected final void processBatches(const(ulong)[] pids, ref ulong[] deferred,
        scope void delegate(const(ulong)[], bool) readBatch)
    {
        reportProcessBatches(pids, deferred, readBatch, &updateWork);
    }

    protected final void processesDone(ulong count) { endPhase(grouped(count)); }

    protected final void expectObjects(ulong count)
    {
        expectWork(Phase.objects - Phase.system, count);
    }

    protected final void servicesStarted() { updateWork(0, 1, "0 services"); }

    protected final void servicesRead(size_t batch, size_t scanned, size_t pending)
    {
        updateWork(batch, pending, serviceCount(scanned));
    }

    private static string serviceCount(ulong count)
    {
        return format("%s services", grouped(count));
    }

    protected final void systemDone(bool services, ulong count)
    {
        endPhase(services ? serviceCount(count) : "");
    }

    private static string pageCount(ulong done, ulong frames)
    {
        return format("%s of %s GiB", gibibytes(done * pageBytes),
            gibibytes(frames * pageBytes));
    }

    protected final void pagesRead(ulong batch, ulong done, ulong frames)
    {
        updateWork(batch, frames - done, pageCount(done, frames));
    }

    protected final void pagesDone(ulong done, ulong frames) { endPhase(pageCount(done, frames)); }

    protected final void countedWork(ulong batch, ulong done, ulong remaining)
    {
        updateWork(batch, remaining, format("%s of %s", grouped(done), grouped(done + remaining)));
    }

    protected final void filesDone(bool named, ulong count)
    {
        endPhase(named ? format("%s files", grouped(count)) : "");
    }

    protected final void objectsDone(bool walked, ulong count)
    {
        endPhase(walked ? format("%s objects", grouped(count)) : "");
    }

    protected enum blocksPerReport = 4;
}

private void reportProcessBatches(const(ulong)[] pids, ref ulong[] deferred,
    scope void delegate(const(ulong)[], bool) readBatch,
    scope void delegate(ulong, ulong, string) report)
{
    foreach (large; [false, true])
    {
        const ids = large ? deferred : pids;
        immutable limit = large ? largeMapsBatch : processBatch;
        for (size_t at; at < ids.length;)
        {
            auto batch = ids[at .. min(at + limit, ids.length)];
            immutable pending = large ? 0 : deferred.length;
            readBatch(batch, large);
            at += batch.length;
            immutable remaining = ids.length - at + (large ? 0 : deferred.length);
            immutable completed = batch.length + pending - (large ? 0 : deferred.length);
            report(completed, remaining,
                format("%s of %s", grouped(pids.length - remaining), grouped(pids.length)));
        }
    }
}

unittest // Deferred processes count as done only when their large maps are read.
{
    import std.range : iota;
    import std.typecons : Tuple, tuple;

    const pids = iota(1UL, processBatch + 4UL).array;
    ulong[] deferred;
    ulong[] largeReads;
    Tuple!(ulong, ulong, string)[] reports;
    reportProcessBatches(pids, deferred, (batch, large) {
        if (large)
            largeReads ~= batch;
        else
            deferred ~= batch[0 .. (batch[0] == 1 ? 3 : 2)];
    }, (done, remaining, message) {
        reports ~= tuple(done, remaining, message);
    });

    assert(largeReads == [1UL, 2, 3, 33, 34]);
    assert(reports == [
        tuple(29UL, 6UL, "29 of 35"),
        tuple(1UL, 5UL, "30 of 35"),
        tuple(4UL, 1UL, "34 of 35"),
        tuple(1UL, 0UL, "35 of 35"),
    ]);
}

/// Whether inodes and dentries are walked, as far as is known. That takes
/// kernel memory, which is to list the filesystems, the layout of the kernel's
/// lists, and the object sizes of slabinfo.
private bool walksObjects(bool wanted, bool kernelMemory, const Walks walks, size_t caches)
{
    return wanted && kernelMemory && !walks.layout.isNull && caches;
}

/// What a scan says of the files it cannot name and the kernel objects it
/// cannot divide among folders. Null where there is nothing to say.
private struct Shortfalls
{
    /// Why cached files are not named from kernel memory.
    string unnamed;
    /// Why the walks alone cannot be made.
    string walks;
    /// Whichever of the two says that kernel objects are by type only.
    string objects;
}

/// `failure` is why kernel memory could not be read, or null; `listed` is
/// whether it has given the filesystems.
private Shortfalls shortfalls(string failure, bool listed, const Walks walks, bool wanted,
    size_t caches)
{
    // Without slabinfo the object caches are a total, and where no walk is
    // wanted there is nothing to explain.
    immutable byType = wanted && caches && !walksObjects(wanted, listed, walks, caches);
    Shortfalls result;
    if (failure !is null)
        result.unnamed = "Cached files are not named, except by the processes that map them" ~
            (byType && !listed ? ", and kernel objects are shown by type only" : "") ~ ": " ~
            failure ~ ".";
    if (byType && listed)
        result.walks = "Kernel objects are shown by type only: " ~ walks.reason ~ ".";
    if (byType)
        result.objects = listed ? result.walks : result.unnamed;
    return result;
}

/// `limitations` with what `before` said replaced by what `now` says.
private string[] revised(string[] limitations, Shortfalls before, Shortfalls now)
{
    auto result = limitations.dup;
    foreach (said; [before.unnamed, before.walks])
        if (said !is null && said != now.unnamed && said != now.walks)
            result = result.filter!(message => message != said).array;
    foreach (say; [now.unnamed, now.walks])
        if (say !is null && !result.canFind(say))
            result ~= say;
    return result;
}

unittest // A later failure replaces what was said of the walks.
{
    auto noWalks = Walks(typeof(Walks.layout).init, "walks");
    // Kernel memory opened, and then did not list the filesystems.
    auto early = shortfalls(null, true, noWalks, true, 1);
    auto last = shortfalls("memory", false, noWalks, true, 1);
    assert(revised(["a", early.walks, "b"], early, last) == ["a", "b", last.unnamed]);
    // It failed in naming files: what was said of the walks still holds.
    last = shortfalls("memory", true, noWalks, true, 1);
    assert(revised([early.walks], early, last) == [early.walks, last.unnamed]);
    // Nothing changed.
    assert(revised([early.walks], early, early) == [early.walks]);
    assert(revised(null, Shortfalls.init, Shortfalls.init) is null);
}

unittest // The walks take all of what they need.
{
    import ncmu.kernel.layout : WalkLayout;
    import std.typecons : nullable;

    auto walks = Walks(nullable(WalkLayout.init));
    assert(walksObjects(true, true, walks, 1));
    assert(!walksObjects(false, true, walks, 1));
    assert(!walksObjects(true, false, walks, 1));
    assert(!walksObjects(true, true, Walks(typeof(Walks.layout).init, "why"), 1));
    assert(!walksObjects(true, true, walks, 0));
}

unittest // What is said, for each combination of what is missing.
{
    import ncmu.kernel.layout : WalkLayout;
    import std.typecons : nullable;

    auto walks = Walks(nullable(WalkLayout.init));
    auto noWalks = Walks(typeof(Walks.layout).init, "walks");
    enum files = "Cached files are not named, except by the processes that map them: memory.";
    enum both = "Cached files are not named, except by the processes that map them, and " ~
        "kernel objects are shown by type only: memory.";
    enum objects = "Kernel objects are shown by type only: walks.";

    // Kernel memory reads, and has listed the filesystems.
    assert(shortfalls(null, true, walks, true, 1) == Shortfalls.init);
    assert(shortfalls(null, true, noWalks, true, 1) == Shortfalls(null, objects, objects));
    // It fails before that: at open, when the layout of the walks is not known
    // either, or in listing them.
    foreach (layout; [Walks.init, walks, noWalks])
        assert(shortfalls("memory", false, layout, true, 1) == Shortfalls(both, null, both));
    // It fails in naming files, with the filesystems listed.
    assert(shortfalls("memory", true, walks, true, 1) == Shortfalls(files));
    assert(shortfalls("memory", true, noWalks, true, 1) == Shortfalls(files, objects, objects));
    // Without slabinfo the object caches are a total, and a scan that is not
    // to walk says nothing of them.
    foreach (wanted; [false, true])
        foreach (caches; [0, 1])
        {
            if (wanted && caches)
                continue;
            foreach (layout; [walks, noWalks])
            {
                assert(shortfalls(null, true, layout, wanted, caches) == Shortfalls.init);
                foreach (listed; [false, true])
                    assert(shortfalls("memory", listed, layout, wanted, caches)
                        == Shortfalls(files));
            }
        }
}

/// Complete the result with readings made outside assembly.
package void finishFullResult(ref ScanResult result, ScanResult assembled, Gap[] processes,
    Gap[] files, ref WalkedObjects walked)
{
    result.model = assembled.model;
    result.limitations ~= assembled.limitations;
    result.gaps = processes ~ assembled.gaps ~ files ~ walked.gaps;
    result.coverage = assembled.coverage;
    result.model.provenance = result.attributionNotes();
}

final class FullCollector : FullScanProgress
{
    private ScanOptions options;
    private CgroupMount cgroup;
    private string unknownServices;

    this(CgroupMount cgroup, bool counted, ScanOptions options = ScanOptions.init)
    {
        // The counts are set once they are known.
        super(1000, 100, 1 << 22, 1 << 16, 0);
        this.options = options;
        this.cgroup = cgroup;
        unknownServices = servicesUnknownReason(cgroup, counted);
    }

    private static string read(ref FileRead file, string path)
    {
        enforce(!file.error, format("Cannot read %s: error %s", path, file.error));
        return file.text.idup;
    }

    /// What reading kernel memory takes.
    private static struct KernelAccess
    {
        /// Holds what the readers refer to.
        Kernel kernel;
        FileLayout layout;
        /// One for each job that may run at once.
        KcoreReader[] readers;
        /// Where `struct page` of frame 0 is.
        ulong vmemmap;
    }

    /// Why the files of cached pages cannot be named here, or null.
    private static string openKernel(ref KernelAccess access, size_t slots,
        KernelPaths paths = KernelPaths.init)
    {
        try
        {
            auto probed = probe(paths);
            final switch (probed.access)
            {
                case Access.ok:
                    break;
                case Access.noKcore:
                    return "this system shows no kernel memory";
                case Access.denied:
                    return "reading kernel memory is not permitted";
                case Access.noBtf:
                    return "the kernel does not describe its types";
                case Access.hiddenSymbols:
                    return "the kernel hides its symbol addresses";
                case Access.fiveLevelPaging:
                    return "the kernel uses five-level paging, which ncmu cannot read";
            }
            access.kernel = probed.kernel;
            access.layout = fileLayout(access.kernel.btf, access.kernel.btrfs);
            access.readers = new KcoreReader[slots];
            foreach (ref reader; access.readers)
                if (auto error = reader.open(access.kernel.kcore))
                    throw new KernelDataException(format(
                        "kernel memory: cannot open, errno %s", error), error);
            ubyte[8] bytes;
            if (access.readers[0].read(access.kernel.symbols.vmemmapBase, bytes[])
                    != ReadStatus.ok)
                throw new KernelDataException(
                    "kernel memory: the address of the page array cannot be read");
            access.vmemmap = word!ulong(bytes[], 0);
            if (!kernelPointer(access.vmemmap))
                throw new KernelDataException(
                    "kernel memory: the address of the page array is not one");
            return null;
        }
        catch (KernelDataException error)
        {
            enforceOwnResources(error.error, "kernel memory");
            return error.msg;
        }
    }

    private ObjectCounts objectCounts()
    {
        FileRead inodes, dentries;
        runJobs([inodes.job("/proc/sys/fs/inode-nr"),
            dentries.job("/proc/sys/fs/dentry-state")]);
        return parseObjectCounts(read(inodes, "/proc/sys/fs/inode-nr"),
            read(dentries, "/proc/sys/fs/dentry-state"));
    }

    private CgroupReading readServiceTree(scope void delegate(WorkerJob[]) run,
        scope void delegate(size_t batch, size_t scanned, size_t pending) progress)
    {
        if (unknownServices !is null)
            return CgroupReading.init;
        auto tree = readCgroups(cgroup, run, progress);
        // readCgroups reports a vanished root. A root that lost its counters
        // also fails, since fullScanObstacle found them readable.
        enforce(tree.groups[0].memoryState == CounterState.read,
            format("Cannot read the cgroup tree at %s, which could be read before", cgroup.path));
        return tree;
    }

    protected override ScanResult collect()
    {
        ScanResult result;
        void limit(string message)
        {
            result.limitations ~= message;
            addLimitation(message);
        }

        beginPhase();
        DirectoryRead proc;
        FileRead mountinfo, zoneinfo, iomem, second;
        runJobs([proc.job("/proc"), mountinfo.job("/proc/self/mountinfo"),
            zoneinfo.job("/proc/zoneinfo"), iomem.job("/proc/iomem"),
            second.job("/proc/2/stat")]);
        enforce(!proc.error, format("Cannot read /proc: error %s", proc.error));
        auto pids = parseProcessIds(proc.names);
        auto mounts = read(mountinfo, "/proc/self/mountinfo");
        immutable services = unknownServices is null;
        if (!services)
            limit(servicesNotIdentified(unknownServices));
        auto ranges = parseZoneRanges(read(zoneinfo, "/proc/zoneinfo"),
            read(iomem, "/proc/iomem"));
        auto blocks = blocksOf(ranges);
        ulong frames;
        foreach (block; blocks)
            frames += block.length;

        immutable slots = scanWorkers();
        auto reduction = new Reduction(ranges, slots, &runJobs);
        ProcessReader processes;
        PageReader pages;
        KernelAccess kernel;
        // Not reached while jobs that use any of this can still run.
        scope(exit)
        {
            processes.release();
            pages.release();
            reduction.release();
            foreach (ref reader; kernel.readers)
                destroy(reader);
        }
        Readings readings;
        immutable listing = processListing(second.error, second.text);
        if (listing == Listing.unknown)
            limit("Could not read /proc/2/stat. Whether /proc lists every process is not known.");
        else if (listing == Listing.part)
        {
            readings.hiddenProcesses = "Processes outside this container are not listed: " ~
                "their memory is under <unknown>.";
            limit(readings.hiddenProcesses);
        }
        immutable self = procSelf();
        processes.start(reduction, slots, &runJobs, services ? cgroup.root : null,
            options.fullRead, self, pids.length, &cancellationRequested);
        // Why kernel memory could not be read, or null.
        string failure;
        readings.files = new NamedFiles;
        scope(exit) readings.files.release();
        Shortfalls said()
        {
            return shortfalls(failure, readings.filesystems.superblocks.length != 0,
                kernel.layout.walks, options.kernelObjects, readings.slabs.length);
        }
        Memmap!KernelFile[] memmaps;
        if (auto reason = openKernel(kernel, slots))
            // Said once it is known what slabinfo shows.
            failure = reason;
        else
            foreach (ref reader; kernel.readers)
                memmaps ~= Memmap!KernelFile(&reader, kernel.vmemmap, kernel.layout.page);
        pages.start(reduction, slots, &runJobs, services, "/proc", memmaps);
        prepared(pids.length, frames);

        beginPhase();
        processBatches(pids, processes.deferred, &processes.read);
        reduction.finishProcesses();
        processesDone(processes.count);

        beginPhase();
        FileRead slabinfo, vmallocinfo, perCpu;
        runJobs([perCpu.job("/proc/zoneinfo"), slabinfo.job("/proc/slabinfo"),
            vmallocinfo.job("/proc/vmallocinfo")]);
        enforceOwnResources(slabinfo.error, "/proc/slabinfo");
        enforceOwnResources(vmallocinfo.error, "/proc/vmallocinfo");
        readings.capturedAt = Clock.currTime(UTC()).toISOExtString();
        readings.pruneBelow = options.pruneBelow;
        readings.mountinfo = mounts;
        readings.zones = parseZoneinfo(read(perCpu, "/proc/zoneinfo"));
        if (!slabinfo.error)
            readings.slabs = parseSlabList(slabinfo.text);
        // Kernel memory that has opened is taken to list the filesystems, so
        // that what the walks lack is said while the scan has far to go.
        immutable early = shortfalls(failure, failure is null, kernel.layout.walks,
            options.kernelObjects, readings.slabs.length);
        if (early.unnamed !is null)
            limit(early.unnamed);
        if (early.walks !is null)
            limit(early.walks);
        if (slabinfo.error)
            limit("Could not read /proc/slabinfo. Object caches are shown as a total.");
        if (vmallocinfo.error)
            limit("Could not read /proc/vmallocinfo. Vmalloc areas are shown as a total.");
        else
            readings.vmalloc = parseVmallocList(vmallocinfo.text);
        // An estimate, so that the bar does not jump when the walk begins.
        if (walksObjects(options.kernelObjects, memmaps.length != 0, kernel.layout.walks,
                readings.slabs.length))
        {
            auto counts = objectCounts();
            expectObjects(counts.inodes + counts.dentries);
        }
        if (services)
            servicesStarted();
        auto tree = readServiceTree(&runJobs, &servicesRead);
        if (services)
        {
            readings.groups = tree.groups;
            // What the mounted tree lists, whatever namespace mounted it.
            if (tree.groups[0].inode != systemRootGroup)
            {
                readings.hiddenServices = "Services outside the mounted part of the cgroup " ~
                    "tree are not listed: their memory, and memory charged to no service, is " ~
                    "under <cgroup ID missing> or <unknown>.";
                limit(readings.hiddenServices);
            }
            if (tree.unreadable)
                limit("Some cgroup memory counters could not be read. Unidentified service charges remain under <unknown>.");
        }
        else
        {
            readings.groups = oneGroup();
            readings.servicesReason = servicesNotIdentified(unknownServices);
        }
        systemDone(services, readings.groups.length);

        beginPhase();
        pagesRead(0, 0, frames);
        // meminfo sizes what the page scan does not tell apart, so it is read
        // as near to that as can be; then this process's own page table, which
        // has to show what it holds while the frames are read.
        FileRead meminfo;
        runJobs([meminfo.job("/proc/meminfo")]);
        readings.memoryReadAt = Clock.currTime(UTC()).toISOExtString();
        readings.memory = parseMeminfo(read(meminfo, "/proc/meminfo"));
        processes.declareOwn();
        reduction.setGroups(readings.groups);
        processes.readOwn();
        reduction.finishLate();
        ulong done;
        for (size_t at; at < blocks.length;)
        {
            auto batch = blocks[at .. min(at + slots * blocksPerReport, blocks.length)];
            pages.read(batch);
            at += batch.length;
            ulong batchFrames;
            foreach (block; batch)
                batchFrames += block.length;
            done += batchFrames;
            pagesRead(batchFrames, done, frames);
        }
        auto tables = reduction.finish();
        scope(exit) tables.releasePages();
        pagesDone(done, frames);
        // Their buffers are not needed while the files are named.
        pages.release();

        beginPhase();
        Gap[] unnamedPages;
        size_t fileCount;
        if (memmaps.length)
        {
            auto cached = cachedFiles(tables.pages);
            scope(exit) cached.release();
            fileCount = cached.mappings.length;
            size_t stepsDone;
            countedWork(0, 0, 3 * fileCount);
            try
            {
                readings.filesystems = listFilesystems(kernel.readers[0], kernel.layout,
                    kernel.kernel.symbols, mounts, readings.files.tree);
                nameFiles(readings.files, kernel.readers, kernel.layout, readings.filesystems,
                    cached.mappings, cached.pages, &runJobs, (more, remaining) {
                        stepsDone += more;
                        countedWork(more, stepsDone, remaining);
                    });
                unnamedPages = readings.files.gaps ~ readings.filesystems.gaps;
                if (readings.filesystems.lacksBtrfsTypes)
                    limit(untoldBtrfs);
            }
            catch (KernelDataException error)
            {
                failure = error.msg;
                result.limitations = revised(result.limitations, early, said());
                setLimitations(result.limitations);
            }
        }
        // After the files are named, and before anything that takes long: what
        // a page gave of its file has to be followed as soon as can be.
        if (unlistedGroups(tables, readings.groups).length)
            readings.laterGroups = readCgroups(cgroup, &runJobs, (batch, scanned, pending) {
                checkCancelled();
            }).groups;
        filesDone(memmaps.length != 0, fileCount);

        beginPhase();
        WalkedObjects found;
        ulong walked;
        immutable explained = said();
        immutable walking = walksObjects(options.kernelObjects,
            readings.filesystems.superblocks.length != 0, kernel.layout.walks,
            readings.slabs.length);
        if (walking)
        {
            long[string] objectSizes;
            foreach (cache; readings.slabs)
                objectSizes[cache.name] = cache.objectSize;
            auto counts = objectCounts();
            auto filesystems = walkedFilesystems(kernel.readers[0], kernel.layout,
                readings.filesystems);
            auto sources = objectSources(kernel.readers, kernel.layout, readings.filesystems);
            found = walkObjects(sources, filesystems, objectSizes, counts,
                readings.pruneBelow, readings.files.tree, &runJobs, (more, remaining) {
                    walked += more;
                    countedWork(more, walked, remaining);
                });
            readings.objects = found.objects;
        }
        objectsDone(walking, walked);

        beginPhase();
        readings.ownPid = self;
        readings.ownPeakBytes = &peakBytes;
        readings.mappingNameBytes = processes.unusedMappingNameBytes;
        readings.omittedMappingNames = processes.omittedNames;
        bool refused;
        auto gaps = processes.gaps(refused);
        if (refused)
            limit("Some processes could not be read. Their memory remains under <unknown>.");
        readings.unnamedReason = explained.unnamed;
        readings.kernelObjectsReason = explained.objects;
        auto assembled = assemble(tables, readings, options.references, options.scanned);
        finishFullResult(result, assembled, gaps, unnamedPages, found);
        endPhase();
        return result;
    }

    /// The most memory this process has held.
    private long peakBytes()
    {
        FileRead status;
        runJobs([status.job("/proc/self/status")]);
        foreach (line; read(status, "/proc/self/status").splitBytes('\n'))
        {
            auto fields = line.kernelFields(true);
            if (fields.length == 3 && fields[0] == "VmHWM:")
                return fields[1].to!long * 1024;
        }
        throw new Exception("Cannot read ncmu's own memory use");
    }
}

unittest // The full scan uses the service decision even if the counters change.
{
    import ncmu.collect.native : cgroupObstacle;
    import std.exception : collectExceptionMsg;
    import std.file : mkdir, remove, rmdir, rmdirRecurse, tempDir, write;
    import std.process : thisProcessID;

    auto directory = format("%s/ncmu-full-test-%s", tempDir, thisProcessID);
    mkdir(directory);
    scope(exit) rmdirRecurse(directory);
    auto root = directory ~ "/root";
    mkdir(root);
    auto stat = root ~ "/memory.stat";
    CgroupMount mount = { path: root, root: "/" };
    bool counted;
    assert(cgroupObstacle(root, counted) is null);
    auto uncounted = new FullCollector(mount, counted);
    write(stat, "anon 0\n");
    assert(cgroupObstacle(root, counted) is null);
    auto withCounters = new FullCollector(mount, counted);

    CgroupReading readTree(FullCollector collector)
    {
        return collector.readServiceTree((jobs) {
            foreach (job; jobs)
                job.run(job.data);
        }, (batch, scanned, pending) {});
    }

    remove(stat);
    assert(collectExceptionMsg(readTree(withCounters))
        == "Cannot read the cgroup tree at " ~ root ~ ", which could be read before");
    write(stat, "anon 0\n");
    assert(readTree(uncounted).groups.length == 0);
    assert(servicesNotIdentified(uncounted.unknownServices)
        == "Services are not identified: the cgroup v2 tree has no memory counters.");
    remove(stat);
    rmdir(root);
    assert(collectExceptionMsg(readTree(withCounters))
        == "The cgroup tree at " ~ root ~ " disappeared during the scan");
}

unittest // openKernel validates the page array address and reports five-level paging.
{
    import ncmu.kernel.kcore_test : elfImage, Load;
    import ncmu.kernel.layout_test : kernelLayoutBtf;
    import std.bitmanip : nativeToLittleEndian;
    import std.file : mkdir, rmdirRecurse, tempDir, write;
    import std.process : thisProcessID;

    auto directory = format("%s/ncmu-openkernel-test-%s", tempDir, thisProcessID);
    mkdir(directory);
    scope(exit) rmdirRecurse(directory);

    auto paths = KernelPaths(directory ~ "/core", directory ~ "/kallsyms",
        directory ~ "/vmlinux", directory ~ "/btrfs");
    enum symbolBase = 0xffff_ffff_8100_0000UL;
    string symbols;
    foreach (i, name; ["vmemmap_base", "super_blocks", "shm_mnt", "blockdev_superblock"])
        symbols ~= format!"%016x D %s\n"(symbolBase + i * 8, name);
    write(paths.kallsyms, symbols);
    write(paths.btf, kernelLayoutBtf());

    string openWith(const Load[] loads, const(ubyte)[] payload, out ulong vmemmap, out size_t count)
    {
        write(paths.kcore, elfImage(loads) ~ payload);
        FullCollector.KernelAccess access;
        scope(exit)
            foreach (ref reader; access.readers)
                destroy(reader);
        auto reason = FullCollector.openKernel(access, 2, paths);
        vmemmap = access.vmemmap;
        count = access.readers.length;
        return reason;
    }

    ulong vmemmap;
    size_t count;

    // A valid four-level kernel pointer opens all reader slots.
    enum good = 0xffff_ea00_0000_0000UL;
    assert(openWith([Load(symbolBase, 8, 64 + 56)], nativeToLittleEndian(good)[], vmemmap, count)
        is null);
    assert(vmemmap == good && count == 2);

    // Non-kernel, unaligned and five-level page array addresses are rejected.
    foreach (bad; [0UL, 0x1000UL, good + 4, 0xffd4_0000_0000_0000UL])
        assert(openWith([Load(symbolBase, 8, 64 + 56)], nativeToLittleEndian(bad)[], vmemmap, count)
            == "kernel memory: the address of the page array is not one");

    // An unmapped vmemmap_base symbol cannot be read.
    assert(openWith([Load(symbolBase + 0x1000, 8, 64 + 56)], nativeToLittleEndian(good)[],
        vmemmap, count) == "kernel memory: the address of the page array cannot be read");

    // A kernel with five-level paging segments is reported as unreadable.
    assert(openWith([Load(0xff11_0000_0000_0000UL, 8, 64 + 56)], nativeToLittleEndian(good)[],
        vmemmap, count) == "the kernel uses five-level paging, which ncmu cannot read");
}
