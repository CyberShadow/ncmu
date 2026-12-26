/**
 * A synthetic machine as large as a workstation with 256 GiB of memory through
 * the whole scan, twice: the second scan runs with the model of the first one
 * loaded and split, as a rescan does. Prints phase times, memory held and
 * the process peak RSS so far. The peak carries over across phases and scans.
 *
 * ncmu-hostbench [--scale=FRACTION] [--scans=N] [--save=MODEL.json.gz]
 * ncmu-hostbench --browse
 *
 * The first form saves the model of the last scan if it is told to. The second
 * is the browser, with this scan in place of the system's, for
 * tests/pty_latency.py; the figures go to the file that NCMU_BENCH_LOG names, and
 * what `latency` says to that of NCMU_BENCH_EVENTS.
 *
 * `HostCollector.collect` follows `FullCollector.collect` in ncmu.collect.full:
 * it follows the full-data path on the same threads, with the same buffer
 * lifetimes. It skips degraded reads and the follow-up cgroup lookup because
 * the synthetic data are complete. The timed fixture has no maps text large
 * enough for the deferred pass, so its timings do not cover deferred maps.
 * All synthetic processes are read before the page scan:
 * the benchmark has no live page table to reread late to account for itself.
 * What the system says is made up as it is read, so only ncmu's work is measured.
 */
module hostbench;

import core.memory : GC;
import core.time : MonoTime;
import latency : logTo, scanFailed, scanStarted, scanTaken;
import machine;
import ncmu.collect.assemble;
import ncmu.collect.collector;
import ncmu.collect.files;
import ncmu.collect.filesystems;
import ncmu.collect.full : FullScanProgress;
import ncmu.collect.join;
import ncmu.collect.mapped : MappedArray;
import ncmu.collect.objects;
import ncmu.collect.pages;
import ncmu.collect.processes : eachMapping;
import ncmu.collect.system;
import ncmu.command : prepareStandardDescriptors, runCommand;
import ncmu.kernel.kcore : KcoreLayout, Reader, Segment;
import ncmu.kernel.memmap : Memmap;
import ncmu.kernel.symbols : KernelSymbols;
import ncmu.model.engine : Engine, Node;
import ncmu.model.model : HierarchyId, Model, Process;
import ncmu.model.writer : writeModel;
import std.algorithm : max, min, startsWith;
import std.array : appender;
import std.conv : to;
import std.exception : enforce, errnoEnforce;
import std.format : format, formattedWrite;
import std.process : environment;
import std.stdio : File, stderr, stdout;
import std.string : toStringz;

/// As in ncmu.main.
extern(C) __gshared string[] rt_options = ["gcopt=incPoolSize:0 parallel:0"];

/// A synthetic large machine.
private struct Host
{
    size_t processes = 2000, services = 500;
    /// Page frames: of files, anonymous ones and all there are.
    size_t anonymousEach = 5000, frames = 64 * 1024 * 1024;
    /// Swap entries of each process.
    size_t swappedEach = 15_000;
    size_t inodes = 3_000_000, dentries = 2_500_000;
}

private __gshared Host host;

/// Mappings of each process: of big files, of small ones, and of no file.
private enum bigMappings = 5, smallMappings = 10, anonymousMappings = 100;
/// Pages that a process has of each big file it maps. It has all of the others.
private enum bigMapped = 512;
/// Files that are mapped besides the big ones.
private enum smallMapped = 8192;
/// Entries of slabinfo.
private enum caches = 400;
/// The files of one directory in this many are those of a tmpfs, and are partly
/// dirty.
private enum sharedEvery = 16, dirtyEvery = 10;
/// Swap entries that a process shares with its neighbour.
private enum sharedSwap = 8;
private enum wordsAtOnce = 8192;
/// The size of the BTF data that the kernel reader keeps.
private enum typeBytes = 8 << 20;

private size_t mappedFile(size_t process, size_t mapping) @nogc nothrow
{
    return mapping < bigMappings ? (process * bigMappings + mapping) % bigFiles
        : bigFiles + (process * smallMappings + mapping - bigMappings) % smallMapped;
}

/// How many processes map the page `frame`, counted from the first of files.
private size_t mapcount(size_t frame) @nogc nothrow
{
    static size_t among(size_t mappings, size_t files, size_t file) @nogc nothrow
    {
        return file < mappings ? (mappings - file - 1) / files + 1 : 0;
    }
    auto file = fileOfFrame(frame);
    if (file < bigFiles)
        return frame - firstFrameOfFile(file) < bigMapped
            ? among(host.processes * bigMappings, bigFiles, file) : 0;
    file -= bigFiles;
    return file < smallMapped ? among(host.processes * smallMappings, smallMapped, file) : 0;
}

/// Service 0 has the inode 3: the root and its one slice come before.
private ulong serviceInode(size_t number) @nogc nothrow
{
    return 3 + number % host.services;
}

private string servicePath(size_t number)
{
    return format("/system.slice/service-%03d.service", number % host.services);
}

/// Pagemap words of a batch of processes, a mapping at a time.
private struct PieceQueue
{
    static struct Piece
    {
        uint source;
        uint process, mapping;
    }

    Piece[] pieces;
    shared size_t next;
}

private struct PieceJob
{
    PieceQueue* queue;
    Sink* sink;
    MappedArray!ulong words;

    static void run(void* data) @nogc nothrow
    {
        import core.atomic : atomicOp;

        auto job = cast(PieceJob*) data;
        while (true)
        {
            auto index = atomicOp!"+="(job.queue.next, 1) - 1;
            if (index >= job.queue.pieces.length)
                return;
            auto piece = &job.queue.pieces[index];
            size_t used;
            void put(ulong word) @nogc nothrow
            {
                job.words[used++] = word;
                if (used == job.words.length)
                {
                    job.sink.addPagemap(piece.source, job.words.items);
                    used = 0;
                }
            }
            entries(piece.process, piece.mapping, &put);
            job.sink.addPagemap(piece.source, job.words[0 .. used]);
        }
    }
}

private void entries(size_t process, size_t mapping, scope void delegate(ulong) @nogc nothrow put)
    @nogc nothrow
{
    if (mapping < bigMappings + smallMappings)
    {
        auto first = 1 + firstFrameOfFile(mappedFile(process, mapping));
        foreach (i; 0 .. mapping < bigMappings ? min(bigMapped, bigPages) : pagesEach)
            put(1UL << 63 | (first + i));
        return;
    }
    // Each mapping has an equal part of the pages in memory and in swap.
    mapping -= bigMappings + smallMappings;
    foreach (i; host.anonymousEach * mapping / anonymousMappings ..
            host.anonymousEach * (mapping + 1) / anonymousMappings)
        put(1UL << 63 | (1 + fileFrames + process + i * host.processes));
    foreach (i; host.swappedEach * mapping / anonymousMappings ..
            host.swappedEach * (mapping + 1) / anonymousMappings)
        put(1UL << 62 | ((i % sharedSwap ? process : process & ~1UL) + i * host.processes) << 5);
}

private struct BlockQueue
{
    const(Block)[] blocks;
    shared size_t next;
}

private struct BlockJob
{
    BlockQueue* queue;
    Sink* sink;
    Memmap!Synthetic memmap;
    MappedArray!ulong flags, counts, cgroups, mappings;
    /// That of `memmap`.
    MappedArray!ubyte pages;

    static void run(void* data) @nogc nothrow
    {
        import core.atomic : atomicOp;

        auto job = cast(BlockJob*) data;
        while (true)
        {
            auto index = atomicOp!"+="(job.queue.next, 1) - 1;
            if (index >= job.queue.blocks.length)
                return;
            job.read(job.queue.blocks[index]);
        }
    }

    private void read(Block block) @nogc nothrow
    {
        immutable anonymous = fileFrames + host.processes * host.anonymousEach;
        immutable slab = anonymous + slabFrames;
        foreach (i; 0 .. block.length)
        {
            auto index = block.first + i - 1;
            flags[i] = PageFlag.buddy;
            counts[i] = 0;
            cgroups[i] = 0;
            if (index < fileFrames)
            {
                immutable directory = fileOfFrame(index) / perDirectory;
                flags[i] = PageFlag.lru
                    | (directory % sharedEvery ? 0 : PageFlag.swapBacked)
                    | (directory % dirtyEvery || index % 2 ? 0 : PageFlag.dirty);
                counts[i] = mapcount(index);
                cgroups[i] = serviceInode(directory);
            }
            else if (index < anonymous)
            {
                flags[i] = PageFlag.anonymous;
                counts[i] = 1;
                cgroups[i] = serviceInode((index - fileFrames) % host.processes);
            }
            else if (index < slab)
                flags[i] = PageFlag.slab;
        }
        auto page = PageBlock(block.first, flags[0 .. block.length], counts[0 .. block.length],
            cgroups[0 .. block.length], mappings[0 .. block.length]);
        memmap.read(block.first, mappings[0 .. block.length]);
        sink.addBlock(page);
    }
}

private size_t slabFrames() @nogc nothrow
{
    return host.frames / 16;
}

/// Touched memory outside the GC, as the readers' buffers.
private MappedArray!T buffer(T)(size_t length)
{
    auto result = new MappedArray!T(length);
    result.items[] = 0;
    return result;
}

/// What maps says of a process, in `output`.
private string mapsText(size_t process, char[] output)
{
    import core.stdc.stdio : snprintf;

    size_t length;
    foreach (mapping; 0 .. bigMappings + smallMappings + anonymousMappings)
    {
        auto start = 0x5500_0000_0000 + mapping * 0x1000_0000UL;
        auto rest = output[length .. $];
        if (mapping < bigMappings + smallMappings)
        {
            char[nameStride] name = 0;
            auto file = mappedFile(process, mapping);
            formatName(name[], file);
            length += snprintf(rest.ptr, rest.length,
                "%lx-%lx r--p 00000000 08:01 %zu   /var/data/mapped/%s\n", start,
                start + 0x100_0000, file + 100, name.ptr);
        }
        else
            length += snprintf(rest.ptr, rest.length, "%lx-%lx rw-p 00000000 00:00 0 %s\n", start,
                start + 0x100_0000, mapping == bigMappings + smallMappings ? "  [heap]".ptr
                    : mapping == bigMappings + smallMappings + 1 ? "  [stack]".ptr : "".ptr);
        enforce(length < output.length, "Too many mappings");
    }
    return cast(string) output[0 .. length];
}

private Cgroup[] readTree(scope void delegate(size_t, size_t, size_t) progress)
{
    Cgroup[] groups;
    void add(string path, ulong share)
    {
        auto text = appender!string;
        foreach (name; ["anon", "file", "shmem", "active_anon", "inactive_anon", "slab",
                "pagetables", "kernel_stack", "percpu", "vmalloc", "zswapped"])
            text.formattedWrite("%s %s\n", name, share * 65_536);
        foreach (i; 0 .. 50)
            text.formattedWrite("counter_%s %s\n", i, share);
        Cgroup group = { path: path, inode: groups.length + 1, memoryStat: parseMemoryStat(text.data),
            memoryCurrent: share << 20, swapCurrent: share << 20, zswapCurrent: 0,
            memoryState: CounterState.read, swapState: CounterState.read,
            zswapState: CounterState.read };
        groups ~= group;
    }
    add("/", host.services);
    progress(1, 1, 1);
    add("/system.slice", host.services);
    progress(1, 2, host.services);
    foreach (i; 0 .. host.services)
    {
        add(servicePath(i), 1);
        if (i % 16 == 15 || i + 1 == host.services)
            progress(i % 16 + 1, i + 3, host.services - i - 1);
    }
    return groups;
}

/// Where the memory is.
private struct Held
{
    long resident, collected, unused, allocated, other;

    static Held now()
    {
        auto heap = GC.stats();
        auto native = mallinfo2();
        Held result = { resident: statusBytes("VmRSS:"), collected: heap.usedSize,
            unused: heap.freeSize, allocated: native.uordblks + native.hblkhd };
        result.other = result.resident - result.collected - result.unused - result.allocated;
        return result;
    }
}

private struct mallinfo2_t
{
    size_t arena, ordblks, smblks, hblks, hblkhd, usmblks, fsmblks, uordblks, fordblks, keepcost;
}

private extern (C) mallinfo2_t mallinfo2() @nogc nothrow;

private long statusBytes(string field)
{
    foreach (line; File("/proc/self/status").byLineCopy)
        if (line.startsWith(field))
            return line[field.length .. $].kernelFields(true)[0].to!long * 1024;
    assert(false);
}

/// Phase timings and memory readings, including the process peak RSS so far.
private struct Report
{
    __gshared File output;
    private __gshared long peakSoFar;
    private MonoTime last;
    private GC.ProfileStats collections;

    static Report begin(string title)
    {
        output.writefln("%s\n%-22s %8s %11s %7s | %7s %7s %7s %7s | %5s %8s %8s", title, "MiB",
            "s", "peak so far", "held", "GC", "GC free", "malloc", "other", "GCs", "paused ms", "at ms");
        peakSoFar = 0;
        return Report(MonoTime.currTime, GC.profileStats());
    }

    void end(string name)
    {
        immutable now = MonoTime.currTime;
        immutable peak = statusBytes("VmHWM:");
        immutable held = Held.now();
        immutable after = GC.profileStats();
        peakSoFar = max(peakSoFar, peak);
        static double mebibytes(long bytes) { return bytes / 1_048_576.0; }
        output.writefln("%-22s %8.3f %11.1f %7.1f | %7.1f %7.1f %7.1f %7.1f | %5s %8.1f %8.1f", name,
            (now - last).total!"usecs" / 1e6, mebibytes(peak), mebibytes(held.resident),
            mebibytes(held.collected), mebibytes(held.unused), mebibytes(held.allocated),
            mebibytes(held.other), after.numCollections - collections.numCollections,
            (after.totalPauseTime - collections.totalPauseTime).total!"usecs" / 1e3,
            now.ticks * 1e3 / now.ticksPerSecond);
        output.flush();
        collections = after;
        last = MonoTime.currTime;
    }

    void finish()
    {
        output.writefln("Process peak RSS so far: %.1f MiB", peakSoFar / 1_048_576.0);
        output.flush();
    }
}

private final class HostCollector : FullScanProgress
{
    this()
    {
        super(1000, 100, 1 << 22, 1 << 16, 0);
    }

    protected override ScanResult collect()
    {
        ScanResult result;
        auto report = Report.begin("Scan");
        beginPhase();
        auto ranges = [PfnRange(1, host.frames + 1)];
        auto blocks = blocksOf(ranges);
        immutable slots = scanWorkers();
        auto reduction = new Reduction(ranges, slots, &runJobs);
        scope(exit) reduction.release();
        auto pieces = new PieceJob[slots];
        PieceQueue pieceQueue;
        size_t piecesReady;
        scope(exit)
            foreach (ref job; pieces[0 .. piecesReady])
                job.words.release();
        for (; piecesReady < slots; ++piecesReady)
            pieces[piecesReady] = PieceJob(&pieceQueue, reduction.sink(piecesReady),
                buffer!ulong(wordsAtOnce));

        auto blockJobs = new BlockJob[slots];
        BlockQueue blockQueue;
        size_t blocksReady;
        void releasePages()
        {
            foreach (ref job; blockJobs[0 .. blocksReady])
            {
                foreach (words; [job.flags, job.counts, job.cgroups, job.mappings])
                    words.release();
                job.pages.release();
            }
            blocksReady = 0;
        }
        scope(exit) releasePages();
        // The types of the kernel, read as `readBtf` does, and their index.
        ubyte[] types;
        while (types.length < typeBytes)
            types.length = max(64 * 1024, 2 * types.length);
        uint[] typeIndex;
        foreach (i; 0 .. typeBytes / 32)
            typeIndex ~= i;
        auto segments = [Segment(base, 5 * region, 0)].idup;
        auto readers = new Reader!Synthetic[slots];
        foreach (ref reader; readers)
            errnoEnforce(reader.open(KcoreLayout(null, segments)) == 0);
        for (; blocksReady < slots; ++blocksReady)
        {
            auto pages = buffer!ubyte(blockPages * layout.page.size);
            scope(failure) pages.release();
            auto flags = buffer!ulong(blockPages);
            scope(failure) flags.release();
            auto counts = buffer!ulong(blockPages);
            scope(failure) counts.release();
            auto cgroups = buffer!ulong(blockPages);
            scope(failure) cgroups.release();
            auto mappings = buffer!ulong(blockPages);
            scope(failure) mappings.release();
            blockJobs[blocksReady] = BlockJob(&blockQueue, reduction.sink(blocksReady),
                Memmap!Synthetic(&readers[blocksReady], pageRegion, layout.page, pages.items),
                flags, counts, cgroups, mappings, pages);
        }
        prepared(host.processes, host.frames);
        report.end("Prepare");

        beginPhase();
        // Read outside the GC's heap, as FileRead does.
        auto maps = buffer!char(64 * 1024);
        scope(exit) maps.release();
        import std.range : iota;
        import std.array : array;

        ulong[] deferred;
        auto pids = iota(0UL, cast(ulong) host.processes).array;
        processBatches(pids, deferred, (batch, large) {
            assert(!large);
            pieceQueue.pieces.length = 0;
            pieceQueue.pieces.assumeSafeAppend();
            foreach (p; batch)
            {
                auto program = format("program-%s", p / 4);
                auto process = JoinProcess(1000 + p, Process(program, program, p ? 1000 + p / 8 : 0,
                    0, true, servicePath(p)), servicePath(p), 4 << 20, 1 << 16);
                auto handle = reduction.addProcess(process);
                uint mapping;
                eachMapping(mapsText(p, maps.items), (ref const MapsLine line) {
                    pieceQueue.pieces ~= PieceQueue.Piece(reduction.addMapping(handle, line.device,
                        line.inode, line.name), cast(uint) p, mapping++);
                });
            }
            pieceQueue.next = 0;
            WorkerJob[] jobs;
            foreach (ref job; pieces)
                jobs ~= WorkerJob(&PieceJob.run, &job);
            runJobs(jobs);
        });
        report.end("Processes: read");
        reduction.finishProcesses();
        processesDone(host.processes);
        report.end("Processes: join");

        beginPhase();
        Readings readings;
        readings.files = new NamedFiles;
        scope(exit) readings.files.release();
        readings.mountinfo = "1 0 8:1 / / rw - ext4 /dev/sda1 rw\n";
        readings.capturedAt = "2026-01-01T00:00:00Z";
        immutable total = host.frames * pageBytes;
        foreach (i; 0 .. caches)
            readings.slabs ~= SlabCache(format("cache-%s", i), 24 << 20, 256);
        // More than their objects take, as slabs are never full.
        readings.slabs ~= SlabCache(inodeCache, host.inodes * inodeSize * 5 / 4, inodeSize);
        readings.slabs ~= SlabCache("dentry", host.dentries * dentrySize * 5 / 4, dentrySize);
        foreach (i; 0 .. 16)
            readings.vmalloc ~= NamedBytes(format("caller_%s", i), 8 << 20);
        expectObjects(host.inodes + host.dentries);
        servicesStarted();
        readings.groups = readTree(&servicesRead);
        systemDone(true, readings.groups.length);
        report.end("System and services");

        beginPhase();
        pagesRead(0, 0, host.frames);
        readings.memoryReadAt = readings.capturedAt;
        foreach (field; ["MemFree", "AnonPages", "Cached", "Buffers", "Shmem", "KernelStack",
                "Percpu", "SwapFree"])
            readings.memory[field] = 0;
        readings.memory["Slab"] = slabFrames * pageBytes;
        readings.memory["PageTables"] = host.processes * (4L << 20);
        readings.memory["VmallocUsed"] = 200 << 20;
        readings.memory["SwapTotal"] = host.processes * host.swappedEach * pageBytes;
        // The figures that the pages of no kind stand for.
        readings.memory["MemTotal"] = total + readings.memory["PageTables"]
            + readings.memory["VmallocUsed"];
        readings.zones = ZoneInfo(readings.memory["MemTotal"], 0);
        reduction.setGroups(readings.groups);
        ulong done;
        for (size_t at; at < blocks.length;)
        {
            immutable end = min(at + slots * blocksPerReport, blocks.length);
            blockQueue.blocks = blocks[at .. end];
            blockQueue.next = 0;
            WorkerJob[] batch;
            foreach (ref job; blockJobs)
                batch ~= WorkerJob(&BlockJob.run, &job);
            runJobs(batch);
            at = end;
            ulong batchFrames;
            foreach (block; blockQueue.blocks)
                batchFrames += block.length;
            done += batchFrames;
            pagesRead(batchFrames, done, host.frames);
        }
        report.end("Memory pages: read");
        auto tables = reduction.finish();
        scope(exit) tables.releasePages();
        enforce(!tables.gaps.length, format("%s", tables.gaps));
        checkReferences(tables);
        pagesDone(done, host.frames);
        report.end("Memory pages: rows");
        releasePages();

        beginPhase();
        size_t fileCount;
        {
            auto cached = cachedFiles(tables.pages);
            scope(exit) cached.release();
            fileCount = cached.mappings.length;
            report.end("Cached files: list");
            ulong stepsDone;
            countedWork(0, 0, 3 * fileCount);
            auto symbols = KernelSymbols(0, metaRegion + listHead, metaRegion + shmMount,
                metaRegion + blockdev);
            readings.filesystems = listFilesystems(readers[0], layout, symbols, readings.mountinfo,
                readings.files.tree);
            nameFiles(readings.files, readers, layout, readings.filesystems, cached.mappings,
                cached.pages, &runJobs, (more, remaining) {
                    stepsDone += more;
                    countedWork(more, stepsDone, remaining);
                });
            auto fileGaps = readings.files.gaps ~ readings.filesystems.gaps;
            enforce(!fileGaps.length, format("%s", fileGaps));
        }
        enforce(!unlistedGroups(tables, readings.groups).length);
        enforce(fileCount == files, format("%s files", fileCount));
        filesDone(true, fileCount);
        report.end("Cached files: name");

        beginPhase();
        ulong walked;
        {
            immutable others = othersFor(host.dentries);
            immutable totals = totalsOf(others);
            long[string] objectSizes;
            foreach (cache; readings.slabs)
                objectSizes[cache.name] = cache.objectSize;
            auto sources = new Objects[slots];
            foreach (ref source; sources)
            {
                source.others = others;
                source.inodeCount = host.inodes;
                source.positive = totals.positive;
            }
            auto found = walkObjects(sources,
                [WalkedFilesystem(readings.filesystems.nodes[0], inodeCache)], objectSizes,
                ObjectCounts(host.inodes, totals.dentries), readings.pruneBelow,
                readings.files.tree, &runJobs, (more, remaining) {
                    walked += more;
                    countedWork(more, walked, remaining);
                });
            enforce(!found.gaps.length, format("%s", found.gaps));
            readings.objects = found.objects;
        }
        objectsDone(true, walked);
        report.end("Kernel objects");

        beginPhase();
        readings.ownPid = 1000;
        readings.ownPeakBytes = () => statusBytes("VmHWM:");
        auto assembled = assemble(tables, readings);
        result.model = assembled.model;
        endPhase();
        report.end("Arrange");
        report.finish();
        return result;
    }
}

/// Check that every reference the processes were given came through.
private void checkReferences(const ref Tables tables)
{
    long resident, swapped;
    foreach (ref entry; tables.processes)
    {
        resident += entry.process.rssBytes / pageBytes;
        swapped += entry.process.swapRefBytes / pageBytes;
    }
    immutable each = bigMappings * min(bigMapped, bigPages) + smallMappings * pagesEach;
    enforce(resident == host.processes * (each + host.anonymousEach),
        format("%s resident references", resident));
    enforce(swapped == host.processes * host.swappedEach, format("%s swap references", swapped));
    Report.output.writefln("%s mapped entries, %s resident and %s swap references, %s rows",
        tables.attributions.length, resident, swapped, tables.pages.length);
}

/// Observe the interactive hand-over without changing the collector or browser.
private final class ObservedCollector : Collector
{
    import std.traits : Parameters;

    private ThreadCollector collector;

    this()
    {
        collector = new HostCollector;
    }

    this(ThreadCollector collector)
    {
        this.collector = collector;
    }

    override void start(Parameters!(Collector.start) args)
    {
        scanStarted();
        try
            collector.start(args);
        catch (Throwable error)
        {
            scanFailed(error.msg);
            throw error;
        }
    }

    override int descriptor() { return collector.descriptor(); }
    override Progress progress() { return collector.progress(); }
    override void stop() { collector.stop(); }

    override ScanResult takeResult()
    {
        try
        {
            auto result = collector.takeResult();
            scanTaken();
            return result;
        }
        catch (Throwable error)
        {
            scanFailed(error.msg);
            throw error;
        }
    }
}

/// The collector factory can fail before the observer has a collector.
private ObservedCollector observeCreation(lazy ObservedCollector collector)
{
    try
        return collector;
    catch (Throwable error)
    {
        scanFailed(error.msg);
        throw error;
    }
}

/// Exercise the benchmark's PTY protocol with a small model.
private final class FaultCollector : ThreadCollector
{
    private string fixture, fault;

    this(string fixture, string fault)
    {
        super(["Arrange"], [WorkEstimate(1, 1)]);
        if (fault == "first-create" || fault == "rescan-create")
            throw new Exception("The benchmark collector could not be created");
        this.fixture = fixture;
        this.fault = fault;
    }

    override ScanResult collect()
    {
        import core.thread : Thread;
        import core.time : seconds;
        import ncmu.model.json : parseModel;
        import std.file : readText;

        if (fault == "fail")
            throw new Exception("The benchmark collector failed its rescan");
        auto report = Report.begin("Scan");
        beginPhase();
        auto model = parseModel(readText(fixture));
        endPhase();
        report.end("Arrange");
        if (fault == "stall")
            Thread.sleep(60.seconds);
        return ScanResult(model);
    }
}

private int testBrowser(string[] args, string fault)
{
    import core.sys.posix.unistd : getpid;
    import std.file : write;

    auto fixture = environment["NCMU_BENCH_TEST_FIXTURE"];
    write(environment["NCMU_BENCH_TEST_PID"], getpid().to!string);
    bool started;
    return runCommand(args, {
        auto nextFault = started || fault == "first-create" ? fault : null;
        auto collector = observeCreation(new ObservedCollector(new FaultCollector(fixture, nextFault)));
        started = true;
        return collector;
    });
}

/// Run a scan to its end, as `ncmu -o` does.
private Model scan()
{
    import core.sys.posix.poll : poll, pollfd, POLLIN;

    auto collector = new HostCollector;
    collector.start();
    while (collector.progress().state == ScanState.running)
    {
        pollfd ready = { fd: collector.descriptor(), events: POLLIN };
        poll(&ready, 1, -1);
        drainProgress(collector.descriptor());
    }
    return collector.takeResult().model;
}

/// What the browser holds of a model: the engine with some of its rows split.
private Engine open(Model model)
{
    auto engine = new Engine(model);
    foreach (top; engine.children(engine.root, HierarchyId.location).order[0])
        foreach (type; engine.children(top, HierarchyId.type).order[0])
            foreach (hierarchy; [HierarchyId.type, HierarchyId.program, HierarchyId.unit])
                engine.children(type, hierarchy);
    return engine;
}

private size_t rows(const Model model)
{
    size_t result;
    foreach (ref block; model.blocks)
        foreach (ref factor; block.factors)
            result += factor.fair.length;
    return result;
}

int main(string[] args)
{
    double scale = 1;
    size_t scans = 2;
    string save;
    bool browse;
    foreach (argument; args[1 .. $])
        if (argument.startsWith("--scale="))
            scale = argument["--scale=".length .. $].to!double;
        else if (argument.startsWith("--scans="))
            scans = argument["--scans=".length .. $].to!size_t;
        else if (argument.startsWith("--save="))
            save = argument["--save=".length .. $];
        else if (argument == "--browse")
            browse = true;
        else
        {
            stderr.writeln("usage: ncmu-hostbench [--scale=FRACTION] [--scans=N] " ~
                "[--save=MODEL.json.gz] | --browse");
            return 2;
        }
    // The number of files stays: they are what the scale is not about.
    host.anonymousEach = cast(size_t)(host.anonymousEach * scale);
    host.swappedEach = cast(size_t)(host.swappedEach * scale);
    files = 1_000_000;
    bigPages = 1536;
    pagesEach = 12;

    if (browse)
    {
        Report.output = File(environment["NCMU_BENCH_LOG"], "w");
        prepareStandardDescriptors();
        logTo(environment["NCMU_BENCH_EVENTS"].toStringz);
        if (auto fault = environment.get("NCMU_BENCH_TEST_FAULT"))
            return testBrowser(args[0 .. 1], fault);
        return runCommand(args[0 .. 1], () => observeCreation(new ObservedCollector));
    }
    Report.output = stdout;
    Engine engine;
    foreach (i; 0 .. scans)
    {
        auto model = scan();
        engine = open(model);
        // As the browser does once it shows the new model.
        GC.collect();
        GC.minimize();
        auto report = Report.begin("After it");
        report.end("As it is");
        stdout.writefln("%s rows, %s names of files", rows(model),
            model.hierarchies[HierarchyId.file].names.length);
        if (save.length && i + 1 == scans)
        {
            auto file = File(save, "wb");
            writeModel(model, file);
        }
    }
    enforce(engine.root !is null);
    return 0;
}
