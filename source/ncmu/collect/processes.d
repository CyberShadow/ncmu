/**
 * Processes and their page tables, read into a `Reduction`.
 *
 * A worker opens a process's directory once and reads everything about the
 * process through that descriptor, so a reused process ID cannot mix two
 * processes. It opens pagemap and maps before reading either, and each stays
 * with the address space the process had when it was opened. An exec between
 * the two opens would pair one program's mappings with another's page table,
 * and the old address space can live on (vfork, CLONE_VM), so neither file
 * need read empty. The worker therefore reads stat again after both opens: if
 * what it says of the address space has changed since the first reading, the
 * pair is discarded and counted. Without address space randomization, a
 * program that replaces itself with the same arguments and environment while
 * another process keeps its old address space would pass. After an exit or an
 * exec that destroys the address space, its files read empty, which is counted
 * as well.
 *
 * Processes that share one address space (vfork, CLONE_VM) each list all of it,
 * and each counts as an observer of its pages, as in build-model.py. Their
 * shares are split between them; page frames and swap slots are still counted
 * once.
 *
 * The kernel can give a range twice in one reading of maps, when mappings merge
 * meanwhile. Each address is read once.
 *
 * Only PAGEMAP_SCAN, without flags, says where to read the pagemap. What an
 * entry is comes from the words read alone.
 */
module ncmu.collect.processes;

import core.atomic : atomicLoad, atomicOp, atomicStore;
import core.stdc.errno : ECANCELED, EINTR, ENOMEM, ENOTTY, ESRCH, errno;
import core.sys.linux.sys.mman : MAP_ANONYMOUS;
import core.sys.posix.fcntl : AT_FDCWD, O_CLOEXEC, O_DIRECTORY, O_NOFOLLOW, O_RDONLY;
import core.sys.posix.sys.ioctl : ioctl;
import core.sys.posix.sys.mman : mmap, munmap, MAP_FAILED, MAP_PRIVATE, PROT_READ, PROT_WRITE;
import core.sys.posix.unistd : close, pread;
import ncmu.collect.collector : Gap, WorkerJob;
import ncmu.collect.join;
import ncmu.collect.readers;
import ncmu.collect.system;
import std.algorithm : all, max, min;
import std.conv : to;
import std.exception : enforce, errnoEnforce;
import std.format : format;
import std.string : toStringz;

version (unittest)
{
    import core.sys.linux.sched : clone;
    import core.sys.posix.fcntl : fcntl, F_SETFD, FD_CLOEXEC;
    import ncmu.collect.system : Cgroup, PfnRange;
    import std.file : readText;
    import core.sys.posix.unistd : dup2;
}

/// Initial address range for a PAGEMAP_SCAN call.
enum scanWindow = 64UL << 20;
/// Ranges with fewer unpopulated pages between them are read in one call.
private enum joinedGap = 64;
private enum maximumScanWindow = 1UL << 40;
/// Words read from pagemap at once.
private enum bufferWords = 8192;
/// Ranges one PAGEMAP_SCAN call can return.
private enum bufferRanges = 2048;
/// Processes read together.
enum processBatch = 32;
package enum largeMapsBatch = 4;
private enum ordinaryMapsLimit = 4 * 1024 * 1024;
private enum largeMapsLimit = 64 * 1024 * 1024;

/**
 * Half of the 256 MiB name allowance is reserved in equal PID shares.
 * The rest is available in grants of up to 8 MiB per PID. Sixteen processes
 * can exhaust the common part, but cannot take another process's share.
 * Existing file keys are free. The first PID listing sets the shares.
 */
private struct MapNames
{
    struct Share { size_t reserved, common; }

    private string[MappedFile] kept;
    private size_t reserved, common, perProcess;
    size_t unused;

    this(size_t processes, size_t limit = 256 * 1024 * 1024)
    {
        unused = limit;
        reserved = limit / 2 / max(1, processes);
        common = limit - limit / 2;
        perProcess = common / 16;
    }

    Share share() const { return Share(reserved, perProcess); }

    string keep(ulong device, ulong inode, scope string name, ref Share share)
    {
        auto key = MappedFile(device, inode, name);
        if (auto existing = key in kept)
            return *existing;
        auto own = min(share.reserved, name.length);
        auto extra = name.length - own;
        if (extra > min(share.common, common))
            return null;
        share.reserved -= own;
        share.common -= extra;
        common -= extra;
        unused -= name.length;
        auto copy = name.idup;
        key.name = copy;
        kept[key] = copy;
        return copy;
    }
}

unittest // Names share the pool without borrowing from another process's guarantee.
{
    import std.array : replicate;

    MapNames names = MapNames(16, 3200);
    foreach (char letter; 'a' .. 'q')
    {
        auto share = names.share;
        assert(names.keep(1, 1, [letter].idup.replicate(201), share) is null);
        auto name = [letter].idup.replicate(200);
        assert(names.keep(1, 1, name, share) == name);
        assert(names.keep(1, 1, name, share) == name);
        assert(names.keep(1, 1, "one more", share) is null);
    }
    auto later = names.share;
    assert(names.keep(1, 1, "z".replicate(101), later) is null);
    assert(names.keep(1, 1, "z".replicate(100), later).length == 100);
}

unittest // Equal text on separate inodes is charged for each rendered identity.
{
    import std.array : replicate;

    auto names = MapNames(1, 3200);
    auto share = names.share;
    auto name = "/".replicate(170);
    foreach (inode; 1UL .. 11)
    {
        auto kept = names.keep(1, inode, name, share);
        assert(kept == name && kept.ptr != name.ptr);
        assert(names.keep(1, inode, name, share).ptr == kept.ptr);
    }
    assert(names.keep(1, 11, name, share) is null);
}

private enum PAGEMAP_SCAN = 0xc0606610u; // _IOWR('f', 16, struct pm_scan_arg)
private enum pagePresent = 1UL << 3, pageSwapped = 1UL << 4;

/// struct pm_scan_arg of include/uapi/linux/fs.h.
struct ScanArguments
{
    ulong size = ScanArguments.sizeof;
    ulong flags;
    ulong start, end, walkEnd;
    ulong vec, vecLength, maxPages;
    ulong categoryInverted, categoryMask;
    ulong categoryAnyOf = pagePresent | pageSwapped;
    ulong returnMask = pagePresent | pageSwapped;
}

/// struct page_region.
struct PageRegion
{
    ulong start, end, categories;
}

/// The two ways of asking one open pagemap.
struct Pagemap
{
    int descriptor;
    version (unittest)
        long delegate(ulong[], ulong) @nogc nothrow testRead;

    /// The number of ranges, or a negated errno.
    long scan(ref ScanArguments arguments) @nogc nothrow
    {
        auto count = ioctl(descriptor, PAGEMAP_SCAN, &arguments);
        return count < 0 ? -errno : count;
    }

    /// The number of bytes, or a negated errno.
    long read(ulong[] words, ulong page) @nogc nothrow
    {
        version (unittest)
            if (testRead !is null)
                return testRead(words, page);
        auto count = pread(descriptor, words.ptr, words.length * ulong.sizeof, page * ulong.sizeof);
        return count < 0 ? -errno : count;
    }
}

enum ReadStatus : ubyte
{
    complete,
    gone,   /// the address space is no longer there
    failed,
}

struct ReadResult
{
    ReadStatus status;
    int error; /// of `failed`
}

/**
 * Give `emit` the pagemap words of [start, end), which is page aligned, of the
 * mapping's pages that are present or swapped, and of some others between them.
 * `fullRead` reads every word instead of asking PAGEMAP_SCAN first; kernels
 * before 6.7 have no such call, and are read that way too.
 */
ReadResult readPagemapRange(Source)(ref Source source, ulong start, ulong end, bool fullRead,
    PageRegion[] ranges, ulong[] words, ulong window,
    scope void delegate(ulong address, const(ulong)[] words) @nogc nothrow emit,
    bool delegate() @nogc nothrow cancelled = null)
{
    ReadResult read(ulong low, ulong high)
    {
        while (low < high)
        {
            if (cancelled !is null && cancelled())
                return ReadResult(ReadStatus.failed, ECANCELED);
            auto wanted = cast(size_t) min((high - low) / pageBytes, words.length);
            auto count = source.read(words[0 .. wanted], low / pageBytes);
            if (count == -EINTR)
                continue;
            // The pagemap of an address space that has gone is empty.
            if (!count || count == -ESRCH)
                return ReadResult(ReadStatus.gone);
            if (count < 0)
                return ReadResult(ReadStatus.failed, cast(int) -count);
            assert(count % ulong.sizeof == 0 && count <= wanted * ulong.sizeof);
            emit(low, words[0 .. cast(size_t)(count / ulong.sizeof)]);
            low += count / ulong.sizeof * pageBytes;
        }
        return ReadResult.init;
    }

    if (fullRead)
        return read(start, end);
    auto span = window;
    for (auto at = start; at < end;)
    {
        if (cancelled !is null && cancelled())
            return ReadResult(ReadStatus.failed, ECANCELED);
        ScanArguments arguments;
        arguments.start = at;
        arguments.end = at + min(end - at, span);
        arguments.vec = cast(ulong) ranges.ptr;
        arguments.vecLength = ranges.length;
        arguments.maxPages = window / pageBytes;
        auto count = source.scan(arguments);
        if (count == -EINTR)
            continue;
        if (count == -ENOTTY)
            return read(at, end);
        if (count == -ESRCH)
            return ReadResult(ReadStatus.gone);
        if (count < 0)
            return ReadResult(ReadStatus.failed, cast(int) -count);
        // Where a full vector or the window stopped the walk, it resumes.
        assert(arguments.walkEnd > at && arguments.walkEnd <= arguments.end,
            "PAGEMAP_SCAN made no progress");

        ulong low, high;
        foreach (ref range; ranges[0 .. cast(size_t) count])
        {
            if (high && range.start - high > joinedGap * pageBytes)
            {
                auto result = read(low, high);
                if (result.status != ReadStatus.complete)
                    return result;
                high = 0;
            }
            if (!high)
                low = range.start;
            high = range.end;
        }
        if (high)
        {
            auto result = read(low, high);
            if (result.status != ReadStatus.complete)
                return result;
        }
        at = arguments.walkEnd;
        span = count ? window : min(maximumScanWindow, span * 2);
    }
    return ReadResult.init;
}

private struct Buffers
{
    ulong[] words;
    PageRegion[] ranges;

    void create()
    {
        words = mapped!ulong(bufferWords);
        ranges = mapped!PageRegion(bufferRanges);
    }

    private static T[] mapped(T)(size_t length)
    {
        auto memory = mmap(null, length * T.sizeof, PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        errnoEnforce(memory != MAP_FAILED, "Cannot allocate scan buffers");
        // Touched, so that they are ncmu's when it reads its own page table.
        auto result = (cast(T*) memory)[0 .. length];
        result[] = T.init;
        return result;
    }

    void release() @nogc nothrow
    {
        if (words.length)
            munmap(words.ptr, words.length * ulong.sizeof);
        if (ranges.length)
            munmap(ranges.ptr, ranges.length * PageRegion.sizeof);
        words = null;
        ranges = null;
    }
}

/// One process's files.
private struct ProcessFiles
{
    const(char)* path;
    /// Only the files that describe the process.
    bool metadataOnly;
    /// Only the address space.
    bool memoryOnly;
    /// Whether the cgroup of the process is read.
    bool membership;
    int error;
    ProcessMetadata metadata;
    MapsRead maps;
    bool largeMaps;
    bool delegate() @nogc nothrow cancelled;
    size_t programLimit;
    int pagemap = -1, pagemapError;
    /// stat, read again once both are open.
    FileRead again;
    version (unittest)
    {
        /// Called between the two opens.
        void delegate() @nogc nothrow between;
    }

    @disable this(this);

    ~this() @nogc nothrow
    {
        if (pagemap >= 0)
            close(pagemap);
    }

    WorkerJob job(const(char)* path)
    {
        this.path = path;
        return WorkerJob(&run, &this);
    }

    void enforceOwnResources(lazy string directory) const
    {
        .enforceOwnResources(error == ENOMEM ? 0 : error, directory);
        metadata.enforceOwnResources(directory);
        .enforceOwnResources(pagemapError == ENOMEM ? 0 : pagemapError, directory ~ "/pagemap");
        .enforceOwnResources(maps.processError, directory ~ "/maps");
        .enforceOwnResources(again.processError, directory ~ "/stat");
    }

    private static void run(void* data) @nogc nothrow
    {
        auto files = cast(ProcessFiles*) data;
        auto directory = openRetrying(AT_FDCWD, files.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (directory < 0)
        {
            files.error = errno;
            return;
        }
        scope(exit) close(directory);
        if (!files.memoryOnly)
        {
            files.metadata.readStat(directory);
            files.metadata.readRest(directory, files.membership, files.programLimit);
        }
        if (files.metadataOnly)
            return;
        files.pagemap = openRetrying(directory, "pagemap", O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
        if (files.pagemap < 0)
            files.pagemapError = errno;
        version (unittest)
            if (files.between !is null)
                files.between();
        files.maps.readAt(directory, "maps", files.largeMaps ? largeMapsLimit : ordinaryMapsLimit,
            !files.largeMaps, files.cancelled);
        if (!files.memoryOnly && !files.maps.deferred)
            files.again.readAt(directory, "stat");
    }
}

/// One range of one mapping, to be read by a worker.
private struct Piece
{
    uint source;
    /// Index of the process's files in its batch.
    uint files;
    int pagemap;
    ulong start, end;
    ReadResult result;
}

private struct PieceQueue
{
    private enum gibibyte = 1UL << 30;
    private enum extraPiecesPerProcess = 1024UL;

    Piece[] pieces;
    shared size_t next;
    shared bool[processBatch] unavailable;
    bool fullRead;
    bool delegate() @nogc nothrow cancelled;
    version (unittest)
        long delegate(ulong[], ulong) @nogc nothrow testRead;

    /// Expand the mappings of the last process in place, preserving their
    /// order and source IDs. Their spans are disjoint, so the sum of the
    /// extra pieces is at most `extraPiecesPerProcess`.
    void splitFrom(size_t first, ulong span)
    {
        immutable unit = gibibyte * extraPiecesPerProcess;
        immutable size = span > unit ? (1 + (span - 1) / unit) * gibibyte : gibibyte;
        size_t extra;
        foreach (ref mapping; pieces[first .. $])
            extra += (mapping.end - mapping.start - 1) / size;
        if (!extra)
            return;

        immutable end = pieces.length;
        pieces.length += extra;
        auto outIndex = pieces.length;
        foreach_reverse (i; first .. end)
        {
            auto mapping = pieces[i];
            auto offset = (mapping.end - mapping.start - 1) / size * size;
            auto high = mapping.end;
            for (;; offset -= size)
            {
                auto low = mapping.start + offset;
                pieces[--outIndex] = Piece(mapping.source, mapping.files, mapping.pagemap, low, high);
                if (!offset)
                    break;
                high = low;
            }
        }
        assert(outIndex == first);
    }
}

unittest // Piece counts and coverage around the point where pieces grow.
{
    enum gibibyte = 1UL << 30;
    enum tebibyte = 1UL << 40;
    foreach (i, span; [tebibyte - pageBytes, tebibyte, tebibyte + pageBytes])
    {
        immutable start = 3UL * pageBytes;
        immutable end = start + span;
        PieceQueue queue;
        queue.pieces ~= Piece(7, 2, 11, start, end);
        queue.splitFrom(0, span);

        assert(queue.pieces.length == [1024, 1024, 513][i]);
        immutable size = i == 2 ? 2 * gibibyte : gibibyte;
        foreach (j, ref piece; queue.pieces)
        {
            assert(piece == Piece(7, 2, 11, start + j * size,
                min(end, start + (j + 1) * size)));
        }
    }
}

unittest // Ordinary mappings keep the original 1 GiB splits in queue order.
{
    enum gibibyte = 1UL << 30;
    PieceQueue queue;
    queue.pieces ~= Piece(1, 0, 10, pageBytes, pageBytes + 2 * gibibyte);
    auto expected = queue.pieces.dup;
    ulong span;
    ulong start = 5 * gibibyte + pageBytes;
    foreach (i; 0U .. 8_192)
    {
        immutable length = [pageBytes, gibibyte - pageBytes, gibibyte,
            gibibyte + pageBytes, 3 * gibibyte + pageBytes][i % 5];
        immutable end = start + (i < 25 ? length : pageBytes);
        queue.pieces ~= Piece(i + 2, 1, 11, start, end);
        span += end - start;
        // The original splitter appended each mapping's pieces from low to high.
        for (auto low = start; low < end; low += gibibyte)
            expected ~= Piece(i + 2, 1, 11, low, min(end, low + gibibyte));
        start = end + pageBytes;
    }
    queue.splitFrom(1, span);
    assert(queue.pieces == expected);
}

version (unittest)
package ulong[2][] splitTestMapping(ulong start, ulong end)
{
    PieceQueue queue;
    queue.pieces ~= Piece(0, 0, -1, start, end);
    queue.splitFrom(0, end - start);
    ulong[2][] bounds;
    foreach (ref piece; queue.pieces)
        bounds ~= [piece.start, piece.end];
    return bounds;
}

private struct PieceJob
{
    PieceQueue* queue;
    Sink* sink;
    Buffers buffers;

    static void run(void* data) @nogc nothrow
    {
        auto job = cast(PieceJob*) data;
        while (true)
        {
            auto index = atomicOp!"+="(job.queue.next, 1) - 1;
            if (index >= job.queue.pieces.length)
                return;
            auto piece = &job.queue.pieces[index];
            if (atomicLoad(job.queue.unavailable[piece.files]))
                continue;
            auto pagemap = Pagemap(piece.pagemap);
            version (unittest)
                pagemap.testRead = job.queue.testRead;
            void emit(ulong, const(ulong)[] words) @nogc nothrow
            {
                job.sink.addPagemap(piece.source, words);
            }
            piece.result = readPagemapRange(pagemap, piece.start, piece.end, job.queue.fullRead,
                job.buffers.ranges, job.buffers.words, scanWindow, &emit, job.queue.cancelled);
            if (piece.result.error == ENOMEM)
                atomicStore(job.queue.unavailable[piece.files], true);
        }
    }
}

/// What the status of a process says of its address space: kernel threads and
/// zombies have none.
private bool hasAddressSpace(string status)
{
    foreach (line; status.splitBytes('\n'))
        if (line.length > 7 && line[0 .. 7] == "VmSize:")
            return true;
    return false;
}

/**
 * Whether two readings of one process's stat describe the same address space:
 * where its code, data, heap, stack, arguments and environment are, and
 * whether it has replaced its program since it was forked.
 */
bool sameAddressSpace(string before, string after)
{
    enum forkedNoExec = 0x40; // PF_FORKNOEXEC
    // Positions after the command name, which field 3 of proc(5) starts.
    static immutable places = [26, 27, 28, 45, 46, 47, 48, 49, 50, 51];
    auto a = ProcessMetadata.statFields(before), b = ProcessMetadata.statFields(after);
    enforce(a.length > places[$ - 1] - 3 && b.length == a.length, "Invalid process stat");
    if ((a[9 - 3].to!ulong ^ b[9 - 3].to!ulong) & forkedNoExec)
        return false;
    return places.all!(field => a[field - 3] == b[field - 3]);
}

/**
 * The mappings of /proc/PID/maps that a page table has, ascending. An address
 * that an earlier line covered is left out of a later one.
 */
void eachMapping(string maps, scope void delegate(ref const MapsLine) mapping,
    string headers = null, bool borrowName = false)
{
    ulong covered;
    foreach (clipped, records; [maps, headers])
        foreach (line; records.splitBytes('\n'))
        {
            if (!line.length)
                continue;
            auto parsed = parseMapsLine(line, borrowName);
            // The gate page of the kernel, in no process's page table.
            if (parsed.name == "[vsyscall]" || parsed.end <= covered)
                continue;
            parsed.start = max(parsed.start, covered);
            covered = parsed.end;
            parsed.nameOmitted = clipped != 0;
            mapping(parsed);
        }
}

/// Reads processes into a reduction. The reduction and this are driven by one
/// thread, which gives `run` the work of the others.
struct ProcessReader
{
    private Reduction reduction;
    private JobRunner run;
    /// Null where services are not told apart.
    private string mountRoot;
    private string proc = "/proc";
    private bool fullRead;
    private PieceJob[] jobs;
    private PieceQueue queue;

    private ulong self;
    private uint selfHandle;
    private bool selfFound;
    private ProcessFiles selfFiles;
    version (unittest)
    {
        /// Given to the files of every process `read` reads.
        private void delegate() @nogc nothrow between;
    }

    private ulong disappeared, left, denied;
    private ProcessReadGaps unavailable;
    private MapNames names;
    ulong omittedNames;
    private ulong omittedPrograms;
    private bool delegate() @nogc nothrow cancelled;
    private size_t programLimit;
    ulong[] deferred;
    /// Processes added.
    size_t count;

    @disable this(this);

    /**
     * `slots` jobs, each with its own sink of `reduction`, read page tables.
     * `mountRoot` is that of the cgroup mount, or null where services are not
     * told apart, and `self` the ID of this process.
     */
    void start(Reduction reduction, size_t slots, JobRunner run, string mountRoot, bool fullRead,
        ulong self, size_t processCount = 1, bool delegate() @nogc nothrow cancelled = null)
    {
        this.reduction = reduction;
        this.run = run;
        this.mountRoot = mountRoot;
        this.self = self;
        this.cancelled = cancelled;
        names = MapNames(processCount);
        programLimit = programReadLimit(processCount);
        queue.fullRead = fullRead;
        queue.cancelled = cancelled;
        jobs = new PieceJob[slots];
        foreach (i, ref job; jobs)
        {
            job.queue = &queue;
            job.sink = reduction.sink(i);
            job.buffers.create();
        }
    }

    /// For a scan that is abandoned or done with this.
    void release() @nogc nothrow
    {
        foreach (ref job; jobs)
            job.buffers.release();
    }

    /// Read up to `processBatch` processes. This process is added without its
    /// memory, which `declareOwn` and `readOwn` read later.
    void read(const(ulong)[] pids, bool largeMaps = false)
    {
        assert(pids.length <= (largeMaps ? largeMapsBatch : processBatch));
        ProcessFiles[processBatch] files;
        WorkerJob[] batch;
        foreach (i, pid; pids)
        {
            files[i].metadataOnly = pid == self;
            files[i].membership = mountRoot !is null;
            files[i].largeMaps = largeMaps;
            files[i].cancelled = cancelled;
            files[i].programLimit = programLimit;
            version (unittest)
                files[i].between = between;
            batch ~= files[i].job(format("%s/%s", proc, pid).toStringz);
        }
        run(batch);
        foreach (i, pid; pids)
            files[i].enforceOwnResources(format("/proc/%s", pid));

        queue.pieces.length = 0;
        queue.pieces.assumeSafeAppend();
        bool[processBatch] gone, refused, unavailablePagemap;
        foreach (i, pid; pids)
            if (files[i].maps.deferred)
                deferred ~= pid;
            else
                gone[i] = add(cast(uint) i, pid, files[i]);
        readPieces();
        void judge(ReadResult result, uint index)
        {
            final switch (result.status)
            {
                case ReadStatus.complete:
                    break;
                case ReadStatus.gone:
                    gone[index] = true;
                    break;
                case ReadStatus.failed:
                    if (result.error == ENOMEM)
                    {
                        if (!unavailablePagemap[index])
                            unavailable.add("pagemap", result.error);
                        unavailablePagemap[index] = true;
                        break;
                    }
                    (goneOnError(result.error, format("/proc/%s/pagemap", pids[index]))
                        ? gone : refused)[index] = true;
                    break;
            }
        }
        foreach (ref piece; queue.pieces)
            judge(piece.result, piece.files);
        // A scan of an address space that has gone may only find nothing;
        // a read says so.
        bool[processBatch] asked;
        void ignore(ulong, const(ulong)[]) @nogc nothrow {}
        foreach (ref piece; queue.pieces)
            if (!asked[piece.files] && !unavailablePagemap[piece.files])
            {
                asked[piece.files] = true;
                ulong[1] word;
                auto pagemap = Pagemap(piece.pagemap);
                judge(readPagemapRange(pagemap, piece.start, piece.start + pageBytes, true, null,
                    word[], pageBytes, &ignore), piece.files);
            }
        foreach (i; 0 .. pids.length)
            if (gone[i])
                ++left;
            else if (refused[i])
                ++denied;
    }

    /// Add the process whose files were read, and queue its mappings. True if
    /// its memory is already known to be lost.
    private bool add(uint index, ulong pid, ref ProcessFiles files)
    {
        string path(string name)
        {
            return format("/proc/%s/%s", pid, name);
        }
        bool missing, refused;
        void judge(int error, string name)
        {
            if (error)
                (goneOnError(error, path(name)) ? missing : refused) = true;
        }

        if (files.error == ENOMEM)
        {
            unavailable.add("directory", ENOMEM);
            if (files.metadataOnly)
            {
                JoinProcess process;
                process.pid = pid;
                process.process.program = "<unknown>";
                selfHandle = reduction.addProcess(process);
                selfFound = true;
                ++count;
            }
            return false;
        }
        judge(files.error, "");
        if (!files.error)
            foreach (i, error; files.metadata.errors)
                judge(error, ProcessMetadata.names[i]);
        if (missing)
            ++disappeared;
        else if (refused)
            ++denied;
        if (missing || refused)
            return false;

        files.metadata.recordUnavailable(unavailable);
        omittedPrograms += files.metadata.cmdline.argumentTooLong;
        JoinProcess process;
        process.pid = pid;
        process.process = files.metadata.parse(process.startTicks);
        // Without services, every process is in the one group of `oneGroup`.
        process.group = mountRoot is null ? "/"
            : mountMembership(mountRoot, process.process.unit);
        if (!files.metadata.status.error)
        {
            auto kernel = parseProcessKernelBytes(files.metadata.status.text);
            process.pageTableBytes = kernel.pageTables;
            process.stackBytes = kernel.stacks;
        }
        auto handle = reduction.addProcess(process);
        ++count;
        if (files.metadataOnly)
        {
            selfFound = true;
            selfHandle = handle;
            return false;
        }

        auto live = files.metadata.status.error || hasAddressSpace(files.metadata.status.text);
        if (files.pagemapError == ENOMEM)
            unavailable.add("pagemap", ENOMEM);
        else
            judge(files.pagemapError, "pagemap");
        judge(files.maps.processError, "maps");
        judge(files.again.processError, "stat");
        if (refused)
        {
            ++denied;
            return false;
        }
        if (missing)
            return live;
        if (auto error = files.maps.unavailableProcessRecord)
            unavailable.add("maps", error);
        if (auto error = files.again.unavailableProcessRecord)
            unavailable.add("stat", error);
        if (files.pagemapError || files.maps.error || files.again.error || files.metadata.stat.error)
            return false;
        if (!sameAddressSpace(files.metadata.stat.text, files.again.text))
            return true;
        if (!files.maps.text.length && !files.maps.unnamedRecords.length)
            return live;
        addMappings(files, handle, index);
        return false;
    }

    private void addMappings(ref ProcessFiles files, uint handle, uint index)
    {
        auto share = names.share;
        immutable first = queue.pieces.length;
        ulong span;
        eachMapping(files.maps.text, (ref const MapsLine mapping) {
            string name = mapping.name;
            bool omitted;
            if ((mapping.device || mapping.inode) && name.length)
            {
                auto kept = mapping.nameOmitted ? null : names.keep(mapping.device, mapping.inode, name, share);
                omitted = kept is null;
                if (omitted)
                    ++omittedNames;
                else
                    name = kept;
            }
            auto source = files.memoryOnly
                ? reduction.addLateMapping(mapping.device, mapping.inode, name, omitted)
                : reduction.addMapping(handle, mapping.device, mapping.inode, name, omitted);
            queue.pieces ~= Piece(source, index, files.pagemap, mapping.start, mapping.end);
            span += mapping.end - mapping.start;
        }, files.maps.unnamedRecords, true);
        queue.splitFrom(first, span);
    }

    private void readPieces()
    {
        if (!queue.pieces.length)
            return;
        foreach (ref unavailable; queue.unavailable)
            atomicStore(unavailable, false);
        atomicStore(queue.next, 0);
        WorkerJob[] batch;
        foreach (ref job; jobs)
            batch ~= WorkerJob(&PieceJob.run, &job);
        run(batch);
    }

    /// Declare this process's own mappings, after `finishProcesses`.
    void declareOwn()
    {
        enforce(selfFound, "Cannot find ncmu among the processes");
        reduction.declareLateProcess(selfHandle);
        selfFiles.memoryOnly = true;
        selfFiles.largeMaps = true;
        selfFiles.cancelled = cancelled;
        run([selfFiles.job(format("%s/%s", proc, self).toStringz)]);
        selfFiles.enforceOwnResources(format("/proc/%s", self));
        queue.pieces.length = 0;
        queue.pieces.assumeSafeAppend();
        foreach (error; [
            selfFiles.error == ENOMEM ? 0 : selfFiles.error,
            selfFiles.pagemapError == ENOMEM ? 0 : selfFiles.pagemapError,
            selfFiles.maps.processError,
        ])
            enforce(!error, format("Cannot read ncmu's own memory: error %s", error));
        if (selfFiles.error == ENOMEM)
            unavailable.add("directory", ENOMEM);
        else if (selfFiles.pagemapError == ENOMEM)
            unavailable.add("pagemap", ENOMEM);
        else if (selfFiles.maps.unavailableProcessRecord)
            unavailable.add("maps", ENOMEM);
        else
            addMappings(selfFiles, selfHandle, 0);
    }

    /**
     * Read this process's own page table, after `declareOwn` and `setGroups`.
     *
     * What holds the records of this read is allocated during it, and their
     * sorted copy by `finishLate` after it, so neither shows as this process's:
     * 8 bytes per 4 KiB it holds, for each copy. Sizing them beforehand is not
     * worth a second path. The row tables of the page pass stay unowned too,
     * and grow with the number of rows, not with this process's size.
     *
     * `declareOwn` read the maps before `Reduction.setGroups` allocated what it
     * keeps by mapping and by process. Where that extends the address space,
     * the new addresses have page table entries, but lie outside the maps
     * reading that bounds the read of pagemap, and are missed: 1 byte for each
     * mapping declared to the reduction, for each sink, plus what is per
     * process added to the reduction. This grows with the system's mappings and
     * processes, not with this process's size.
     */
    void readOwn()
    {
        readPieces();
        bool missingPagemap;
        foreach (ref piece; queue.pieces)
            if (piece.result.error == ENOMEM)
                missingPagemap = true;
            else
                enforce(piece.result.status == ReadStatus.complete,
                    format("Cannot read ncmu's own memory: error %s", piece.result.error));
        if (missingPagemap)
            unavailable.add("pagemap", ENOMEM);
    }

    /// What was not read, and whether permissions were why.
    Gap[] gaps(out bool refused) const
    {
        Gap[] result;
        if (disappeared)
            result ~= Gap("Processes that disappeared during the scan", disappeared);
        if (left)
            result ~= Gap("Processes that exited or replaced their program while their memory was read",
                left);
        if (denied)
            result ~= Gap("Processes whose memory or metadata could not be read", denied);
        if (omittedPrograms)
            result ~= Gap(longProgramNames, omittedPrograms);
        auto readGaps = unavailable.entries;
        refused = denied != 0 || readGaps.length != 0;
        result ~= readGaps;
        return result;
    }

    size_t unusedMappingNameBytes() const { return names.unused; }
}

unittest // Without services, a process needs no cgroup file.
{
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import core.sys.posix.unistd : getpid;

    // As on a kernel without cgroups.
    auto directory = format("%s/ncmu-processes-test-%s", tempDir, getpid());
    mkdirRecurse(directory ~ "/7");
    scope(exit) rmdirRecurse(directory);
    foreach (name; ["stat", "comm", "cmdline", "status"])
        write(directory ~ "/7/" ~ name, readText("/proc/self/" ~ name));

    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    // Where services are told apart, a process without the file has gone.
    foreach (mountRoot; [null, "/"])
    {
        auto reduction = new Reduction([PfnRange(1, 2)], 1, &run);
        scope(exit) reduction.release();
        ProcessReader reader;
        scope(exit) reader.release();
        reader.start(reduction, 1, &run, mountRoot, false, 7);
        reader.proc = directory;
        reader.read([7UL]);
        assert(reader.count == (mountRoot is null) && reader.selfFound == (mountRoot is null));
        bool denied;
        assert(reader.gaps(denied) == (mountRoot is null ? null
            : [Gap("Processes that disappeared during the scan", 1)]));
    }
}

unittest // A partial kernel maps read keeps the PID but adds none of its mappings.
{
    import core.stdc.errno : EMFILE;
    import std.exception : assertThrown;

    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }

    foreach (route; ["maps syscall", "maps buffer", "pagemap open", "descriptor limit"])
    {
        auto reduction = new Reduction([PfnRange(1, 2)], 1, &run);
        scope(exit) reduction.release();
        ProcessReader reader;
        scope(exit) reader.release();
        reader.start(reduction, 1, &run, null, false, 0);
        auto directory = openRetrying(AT_FDCWD, "/proc/self", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        assert(directory >= 0);
        scope(exit) close(directory);
        ProcessFiles files;
        files.metadata.readStat(directory);
        files.metadata.readRest(directory, false);
        files.again.readAt(directory, "stat");
        files.maps.readAt(directory, "maps");
        assert(files.maps.text.length);
        if (route == "pagemap open" || route == "descriptor limit")
            files.pagemapError = route == "pagemap open" ? ENOMEM : EMFILE;
        else
        {
            files.maps.error = ENOMEM;
            files.maps.allocationFailed = route == "maps buffer";
        }
        if (route == "maps buffer" || route == "descriptor limit")
        {
            assertThrown(files.enforceOwnResources("/proc/7"));
            continue;
        }
        files.enforceOwnResources("/proc/7");
        assert(!reader.add(0, 7, files));
        reduction.finishProcesses();
        reduction.setGroups([Cgroup("/", 1)]);
        auto tables = reduction.finish();
        assert(tables.processes.length == 1 && tables.processes[0].pid == 7);
        assert(!tables.attributions.length);
        bool refused;
        auto file = route == "pagemap open" ? "pagemap" : "maps";
        assert(reader.gaps(refused) == [Gap(format("Process %s could not be read (error %s)", file, ENOMEM), 1)]);
        assert(refused);
    }
}

unittest // First stat ENOENT must not hide a later resource failure.
{
    import core.stdc.errno : EMFILE, ENOENT;
    import std.exception : collectException;

    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }

    foreach (file; ["pagemap", "maps", "stat"])
        foreach (kernelFailure; [false, true])
        {
            auto reduction = new Reduction([PfnRange(1, 2)], 1, &run);
            scope(exit) reduction.release();
            ProcessReader reader;
            scope(exit) reader.release();
            void inject(WorkerJob[] jobs)
            {
                assert(jobs.length == 1 && jobs[0].run == &ProcessFiles.run);
                auto files = cast(ProcessFiles*) jobs[0].data;
                files.metadata.stat.error = ENOENT;
                auto error = kernelFailure || file == "maps" ? ENOMEM : EMFILE;
                switch (file)
                {
                    case "pagemap": files.pagemapError = error; break;
                    case "maps":
                        files.maps.error = error;
                        files.maps.allocationFailed = !kernelFailure;
                        break;
                    case "stat": files.again.error = error; break;
                    default: assert(0);
                }
            }
            reader.start(reduction, 1, &inject, null, false, 0);
            if (kernelFailure)
            {
                reader.read([7UL]);
                bool refused;
                assert(reader.count == 0);
                assert(reader.gaps(refused) == [Gap("Processes that disappeared during the scan", 1)]);
                assert(!refused);
            }
            else
            {
                auto failure = collectException(reader.read([7UL]));
                auto error = file == "maps" ? ENOMEM : EMFILE;
                assert(failure !is null && failure.msg == format("Cannot read /proc/7/%s: error %s", file, error),
                    file);
            }
        }
}

unittest // The late process still finishes when ENOMEM leaves it without mappings.
{
    import core.sys.posix.unistd : getpid;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;

    enum pid = 7UL;
    auto directory = format("%s/ncmu-own-enomem-%s", tempDir, getpid());
    auto processPath = directory ~ "/7";
    mkdirRecurse(processPath);
    scope(exit) rmdirRecurse(directory);
    write(processPath ~ "/stat", "7 (ncmu) R 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1 0 42 0\n");
    write(processPath ~ "/comm", "ncmu\n");
    write(processPath ~ "/cmdline", "ncmu\0");
    write(processPath ~ "/status", "VmPTE:\t4 kB\nThreads:\t1\n");

    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }

    void inject(WorkerJob[] jobs, string failure)
    {
        if (jobs[0].run == &ProcessFiles.run)
        {
            assert(jobs.length == 1);
            auto files = cast(ProcessFiles*) jobs[0].data;
            if (files.memoryOnly)
            {
                switch (failure)
                {
                    case "directory": files.error = ENOMEM; break;
                    case "maps": files.maps.error = ENOMEM; break;
                    case "pagemap": files.pagemapError = ENOMEM; break;
                    default: assert(0);
                }
                return;
            }
        }
        run(jobs);
    }

    foreach (failure; ["directory", "maps", "pagemap"])
    {
        auto reduction = new Reduction([PfnRange(1, 2)], 1, &run);
        scope(exit) reduction.release();
        ProcessReader reader;
        scope(exit) reader.release();
        reader.start(reduction, 1, jobs => inject(jobs, failure), null, false, pid);
        reader.proc = directory;
        reader.read([pid]);
        reduction.finishProcesses();
        reader.declareOwn();
        reduction.setGroups([Cgroup("/", 1)]);
        reader.readOwn();
        reduction.finishLate();
        auto tables = reduction.finish();
        scope(exit) tables.releasePages();

        assert(!tables.pages.length && !tables.swap.length);
        assert(tables.processes.length == 1 && tables.processes[0].pid == pid);
        auto own = tables.processes[0];
        assert(own.process.rssBytes == 0 && own.process.swapRefBytes == 0);
        assert(own.pageTableBytes == 4096 && own.stackBytes == threadStackBytes);
        bool refused;
        assert(reader.gaps(refused) == [Gap(format(
            "Process %s could not be read (error %s)", failure, ENOMEM), 1)]);
        assert(refused);
    }
}

unittest // Pagemap ENOMEM skips later pieces of the affected process.
{
    import core.sys.posix.unistd : getpid, pipe, read, write;
    import core.thread : Thread;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, writeFile = write;

    auto directory = format("%s/ncmu-pagemap-enomem-%s", tempDir, getpid());
    scope(exit) rmdirRecurse(directory);
    foreach (id; ["7", "8"])
    {
        auto path = directory ~ "/" ~ id;
        mkdirRecurse(path);
        foreach (name; ["stat", "comm", "cmdline", "status"])
            writeFile(path ~ "/" ~ name, readText("/proc/self/" ~ name));
        writeFile(path ~ "/pagemap", new ulong[3]);
    }

    enum first = 16UL, piecePages = (1UL << 30) / pageBytes;
    enum second = first + piecePages;
    writeFile(directory ~ "/7/maps", format("%x-%x rw-p 0 00:00 0\n",
        first * pageBytes, (first + 4 * piecePages) * pageBytes));
    writeFile(directory ~ "/8/maps", "1000-2000 rw-p 0 00:00 0\n" ~
        "2000-3000 rw-p 0 00:00 0\n");

    int[2] secondReading, firstFailed;
    assert(pipe(secondReading) == 0 && pipe(firstFailed) == 0);
    scope(exit)
        foreach (fd; secondReading ~ firstFailed)
            close(fd);
    static void signal(int fd) @nogc nothrow
    {
        char byte_;
        assert(write(fd, &byte_, 1) == 1);
    }
    static void waitFor(int fd) @nogc nothrow
    {
        char byte_;
        assert(read(fd, &byte_, 1) == 1);
    }

    long readWords(ulong[] words, ulong page) @nogc nothrow
    {
        switch (page)
        {
            case first + 1:
                // Both workers have recorded a reference before either fails.
                waitFor(secondReading[0]);
                return -ENOMEM;
            case second + 1:
                signal(secondReading[1]);
                // Keep this piece in flight until the other worker has
                // passed the two pieces that must be skipped.
                waitFor(firstFailed[0]);
                return -ENOMEM;
            case 1:
                signal(firstFailed[1]);
                goto case;
            case 2, first, second:
                words[0] = (1UL << 62) | page << 5;
                return ulong.sizeof;
            default:
                assert(false, "A later piece of the failed process read pagemap");
        }
    }

    void run(WorkerJob[] jobs)
    {
        if (jobs[0].run == &PieceJob.run)
        {
            assert(jobs.length == 2);
            auto firstWorker = new Thread(() { jobs[0].run(jobs[0].data); });
            firstWorker.start();
            jobs[1].run(jobs[1].data);
            firstWorker.join();
        }
        else
            foreach (job; jobs)
                job.run(job.data);
    }

    auto reduction = new Reduction([PfnRange(1, 2)], 2, &run);
    scope(exit) reduction.release();
    ProcessReader reader;
    scope(exit) reader.release();
    reader.start(reduction, 2, &run, null, true, 0, 2);
    reader.proc = directory;
    reader.queue.testRead = &readWords;
    reader.read([7UL, 8UL]);
    assert(reader.count == 2);
    bool refused;
    assert(reader.gaps(refused) == [Gap(format(
        "Process pagemap could not be read (error %s)", ENOMEM), 1)]);
    assert(refused);

    reduction.finishProcesses();
    reduction.setGroups([Cgroup("/", 1)]);
    auto tables = reduction.finish();
    ulong[ulong] references;
    foreach (ref row; tables.swap)
        references[tables.processes[row.process].pid] += row.amount.refs;
    assert(references == [7UL: 2UL, 8UL: 2UL]);
}

unittest // A deferred PID is committed once, including a PID that vanishes.
{
    import std.array : join, replicate;
    import std.exception : assertThrown;
    import std.file : mkdirRecurse, rmdirRecurse, tempDir, write;
    import std.string : lastIndexOf;
    import core.sys.posix.unistd : getpid;

    auto directory = format("%s/ncmu-deferred-maps-%s", tempDir, getpid());
    scope(exit) rmdirRecurse(directory);
    foreach (id; ["7", "8", "9"])
    {
        auto path = directory ~ "/" ~ id;
        mkdirRecurse(path);
        foreach (name; ["stat", "comm", "cmdline", "status"])
            write(path ~ "/" ~ name, readText("/proc/self/" ~ name));
        enum header = "1000-2000 r--p 00000000 08:01 9 /";
        auto length = ordinaryMapsLimit - header.length - (id == "7" ? 2 : 0);
        write(path ~ "/maps", header ~ "x".replicate(length) ~ "\n");
        write(path ~ "/pagemap", new ubyte[16]);
    }

    bool inject;
    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
        if (inject)
        {
            auto files = cast(ProcessFiles*) jobs[0].data;
            assert(files.maps.deferred);
            files.metadata.status.error = ENOMEM;
            files.metadata.status.allocationFailed = true;
            inject = false;
        }
    }
    auto reduction = new Reduction([PfnRange(1, 2)], 1, &run);
    scope(exit) reduction.release();
    ProcessReader reader;
    scope(exit) reader.release();
    reader.start(reduction, 1, &run, null, true, 0, 3);
    reader.proc = directory;
    inject = true;
    assertThrown(reader.read([8UL]));
    assert(reader.count == 0 && !reader.deferred.length);
    reader.read([7UL, 8UL, 9UL]);
    assert(reader.count == 1 && reader.deferred == [8UL, 9UL]);
    rmdirRecurse(directory ~ "/9");
    auto stat = readText(directory ~ "/8/stat");
    auto end = stat.lastIndexOf(')') + 1;
    auto fields = stat[end .. $].kernelFields;
    fields[26 - 3] = fields[26 - 3] == "1" ? "2" : "1";
    write(directory ~ "/8/stat", stat[0 .. end] ~ " " ~ fields.join(" "));
    write(directory ~ "/8/cmdline", "replacement\0");
    reader.read(reader.deferred, true);
    assert(reader.count == 2);
    reduction.finishProcesses();
    reduction.setGroups([Cgroup("/", 1)]);
    auto tables = reduction.finish();
    assert(tables.processes.length == 2 && tables.files.length == 2);
    assert(tables.processes[1].process.program == "replacement");
    assert(tables.files[0].name.length + 2 == tables.files[1].name.length);
    bool refused;
    assert(reader.gaps(refused) == [Gap("Processes that disappeared during the scan", 1)]);
    assert(!refused);
}

unittest // A huge mapping is covered by a bounded number of pieces.
{
    import std.file : deleteme, remove, write;

    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }

    auto reduction = new Reduction([PfnRange(1, 2)], 1, &run);
    scope(exit) reduction.release();
    ProcessReader reader;
    scope(exit) reader.release();
    reader.start(reduction, 1, &run, null, false, 0);
    auto process = reduction.addProcess(JoinProcess(7));
    ProcessFiles files;
    auto path = deleteme ~ ".sparse-maps";
    enum span = 64UL << 50;
    write(path, format("%x-%x ---p 00000000 00:00 0\n", pageBytes, span + pageBytes));
    scope(exit) remove(path);
    files.maps.readAt(AT_FDCWD, path.toStringz);
    assert(!files.maps.error);
    reader.addMappings(files, process, 0);
    auto pieces = reader.queue.pieces;
    assert(pieces.length == 1024);
    foreach (i, ref piece; pieces)
    {
        assert(piece.start == pageBytes + i * (span / 1024));
        assert(piece.end - piece.start == span / 1024);
        assert(piece.source == pieces[0].source);
    }
}

unittest // An exec between the two opens is seen while the old address space lives on.
{
    import core.stdc.errno : ECHILD;
    import core.sys.posix.signal : kill, SIGCHLD, SIGKILL;
    import core.sys.posix.sys.wait : waitpid;
    import core.sys.posix.unistd : execv, fork, getpid, pause, pipe, read, write, _exit;

    enum cloneVm = 0x100, cloexec = 0x80000;
    static extern(C) int pauser(void* readyWriter) @nogc nothrow
    {
        // Or its copy would keep the pipe open past the exec.
        close(*cast(int*) readyWriter);
        for (;;)
            pause();
    }

    // The child: a second process on its address space, then another program.
    int[2] ready, proceed, input;
    assert(pipe(ready) == 0 && pipe(proceed) == 0 && pipe(input) == 0);
    foreach (descriptor; [ready[0], ready[1], proceed[0], proceed[1], input[1]])
        assert(fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0);
    auto stack = Buffers.mapped!ubyte(64 * 1024);
    scope(exit) munmap(stack.ptr, stack.length);
    static immutable char*[] arguments = ["sh".ptr, "-c".ptr, "read line".ptr, null];
    auto child = fork();
    assert(child >= 0);
    if (child == 0)
    {
        int sharer = clone(&pauser, stack.ptr + stack.length, cloneVm | SIGCHLD, &ready[1]);
        char go;
        if (write(ready[1], &sharer, sharer.sizeof) != sharer.sizeof ||
            read(proceed[0], &go, 1) != 1)
            _exit(1);
        dup2(input[0], 0);
        execv("/bin/sh", cast(char**) arguments.ptr);
        _exit(2);
    }
    close(ready[1]);
    close(input[0]);
    int sharer;
    scope(exit)
    {
        kill(child, SIGKILL);
        waitpid(child, null, 0);
        if (sharer > 0)
            kill(sharer, SIGKILL);
        foreach (descriptor; [ready[0], proceed[0], proceed[1], input[1]])
            close(descriptor);
    }
    assert(read(ready[0], &sharer, sharer.sizeof) == sharer.sizeof && sharer > 0);

    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    auto reduction = new Reduction([PfnRange(1, 2)], 1, &run);
    scope(exit) reduction.release();
    ProcessReader reader;
    scope(exit) reader.release();
    reader.start(reduction, 1, &run, "/", false, 0);
    bool execed;
    reader.between = () {
        // The exec closes the last writer of `ready`.
        char go, end;
        if (write(proceed[1], &go, 1) != 1 || read(ready[0], &end, 1) != 0)
            assert(0);
        execed = true;
    };
    reader.read([cast(ulong) child]);
    assert(execed);

    // The old address space is still there, so nothing read empty.
    assert(readText(format("/proc/%s/maps", sharer)).length);
    // The process is added, with no mapping of either program, and counted.
    reduction.finishProcesses();
    reduction.setGroups([Cgroup("/", 1)]);
    auto tables = reduction.finish();
    assert(reader.count == 1 && tables.processes.length == 1);
    assert(tables.processes[0].pid == child);
    assert(!tables.attributions.length);
    bool denied;
    assert(reader.gaps(denied) == [Gap(
        "Processes that exited or replaced their program while their memory was read", 1)]);
    assert(!denied);
}
