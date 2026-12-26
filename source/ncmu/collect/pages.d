/**
 * What one page frame is, from /proc/kpageflags and /proc/kpagecount, and the
 * reading of those, /proc/kpagecgroup and, where kernel memory can be read, the
 * `mapping` of its `struct page` into a `Reduction`.
 *
 * The three files are read back to back for one block of frames, the
 * `struct page`s directly after them, and the block is classified frame by
 * frame, from the files alone. Where services are not told apart, kpagecgroup
 * is not read: its IDs would name none, and a kernel without the memory
 * controller does not have it. A compound page's
 * head and tails are in one block, unless the page is larger than a block: of
 * the sizes of x86-64, only 1 GiB huge pages are. Nothing here needs the head
 * of a tail. What does, such as an identity that only heads carry, cannot
 * take it from the same block for those.
 */
module ncmu.collect.pages;

import core.atomic : atomicOp, atomicStore;
import core.stdc.errno : errno, EINTR;
import core.sys.linux.sys.mman : MAP_ANONYMOUS;
import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDONLY;
import core.sys.posix.sys.mman : mmap, munmap, MAP_FAILED, MAP_PRIVATE, PROT_READ, PROT_WRITE;
import core.sys.posix.unistd : close, pread;
import ncmu.collect.collector : WorkerJob;
import ncmu.collect.join : JobRunner, Reduction, Sink;
import ncmu.collect.system : PfnRange;
import ncmu.kernel.data : KernelFile;
import ncmu.kernel.memmap : Memmap;
import std.algorithm : min;
import std.exception : enforce, errnoEnforce;
import std.format : format;
import std.string : toStringz;

/// Bits of include/uapi/linux/kernel-page-flags.h.
enum PageFlag : ulong
{
    dirty = 1UL << 4,
    lru = 1UL << 5,
    active = 1UL << 6,
    slab = 1UL << 7,
    writeback = 1UL << 8,
    buddy = 1UL << 10,
    mmap = 1UL << 11,
    anonymous = 1UL << 12,
    swapCache = 1UL << 13,
    swapBacked = 1UL << 14,
    compoundHead = 1UL << 15,
    compoundTail = 1UL << 16,
    huge = 1UL << 17,
    unevictable = 1UL << 18,
    noPage = 1UL << 20,
    pageTable = 1UL << 26,
}

/// `huge` is a page of the huge page pool; the others are as in `classify`
/// of build-model.py.
enum PageKind : ubyte
{
    free, anonymous, cached, sharedFiles, swapCache, slab, tables, huge, other
}

enum pageKinds = PageKind.max + 1;

/// Only pages of files have a state.
enum PageState : ubyte { none, clean, dirty, writeback }

bool isFile(PageKind kind) @nogc nothrow pure
{
    return kind == PageKind.cached || kind == PageKind.sharedFiles;
}

PageKind classify(ulong flags, ulong mapcount) @nogc nothrow pure
{
    with (PageFlag)
    {
        if (flags & huge)
            return PageKind.huge;
        if (flags & buddy)
            return PageKind.free;
        if (flags & slab)
            return PageKind.slab;
        if (flags & pageTable)
            return PageKind.tables;
        // Anonymous memory that also has a swap copy is in use as memory
        // while a process maps it.
        if (flags & swapCache)
            return flags & anonymous && mapcount ? PageKind.anonymous : PageKind.swapCache;
        if (flags & anonymous)
            return PageKind.anonymous;
        // These are positive evidence of page cache residency.
        if (flags & (lru | active | mmap | unevictable))
            return flags & swapBacked ? PageKind.sharedFiles : PageKind.cached;
    }
    return PageKind.other;
}

PageState pageState(PageKind kind, ulong flags) @nogc nothrow pure
{
    if (!isFile(kind))
        return PageState.none;
    return flags & PageFlag.writeback ? PageState.writeback
        : flags & PageFlag.dirty ? PageState.dirty : PageState.clean;
}

/// Page frames are delivered in aligned windows of this size.
enum blockPages = 65_536;

/// The /proc/kpageflags, kpagecount and kpagecgroup words of consecutive page
/// frames within one aligned window of `blockPages`.
struct PageBlock
{
    ulong first;
    const(ulong)[] flags, counts;
    /// Empty where services are not told apart.
    const(ulong)[] cgroups;
    /// `page.mapping` or `unreadMapping`, or empty without kernel memory.
    const(ulong)[] mappings;
}

/// Frames that one job reads at once: the part of one aligned window that is
/// within a zone.
struct Block
{
    ulong first;
    uint length;
}

/// The blocks of ascending, disjoint ranges.
Block[] blocksOf(const PfnRange[] ranges)
{
    Block[] blocks;
    foreach (range; ranges)
        for (ulong first = range.start; first < range.end;)
        {
            auto length = min(range.end, (first / blockPages + 1) * blockPages) - first;
            blocks ~= Block(first, cast(uint) length);
            first += length;
        }
    return blocks;
}

/// The files read for each block, in the order they are read. The last is
/// left out where services are not told apart.
private enum pageFiles = ["kpageflags", "kpagecount", "kpagecgroup"];

/// The kernel's frames of one memory section on x86-64. It cuts a read short
/// only where the last section with memory ends.
private enum sectionPages = 32_768;

private struct BlockQueue
{
    const(Block)[] blocks;
    shared size_t next;
    int[pageFiles.length] files = -1;
    /// How many of `files` are read.
    size_t count;
}

private struct BlockJob
{
    BlockQueue* queue;
    Sink* sink;
    ulong[][pageFiles.length] words;
    /// Null without kernel memory.
    Memmap!KernelFile* memmap;
    ulong[] mappings;
    /// The file whose read failed, with the errno or the number of frames read.
    int failedFile = -1, error;
    ulong failedFrame;

    static void run(void* data) @nogc nothrow
    {
        auto job = cast(BlockJob*) data;
        while (true)
        {
            auto index = atomicOp!"+="(job.queue.next, 1) - 1;
            if (index >= job.queue.blocks.length || job.failedFile >= 0)
                return;
            job.read(job.queue.blocks[index]);
        }
    }

    private void read(Block block) @nogc nothrow
    {
        size_t[pageFiles.length] lengths;
        foreach (i, file; queue.files[0 .. queue.count])
        {
            long count;
            do count = pread(file, words[i].ptr, block.length * ulong.sizeof,
                block.first * ulong.sizeof);
            while (count < 0 && errno == EINTR);
            if (count < 0)
            {
                fail(i, errno, block.first);
                return;
            }
            lengths[i] = cast(size_t)(count / ulong.sizeof);
            if (count % ulong.sizeof || lengths[i] != lengths[0] ||
                (lengths[i] != block.length && (block.first + lengths[i]) % sectionPages))
            {
                fail(i, 0, block.first + lengths[i]);
                return;
            }
        }
        if (lengths[0])
        {
            auto frames = PageBlock(block.first, words[0][0 .. lengths[0]],
                words[1][0 .. lengths[0]]);
            if (queue.count == pageFiles.length)
                frames.cgroups = words[2][0 .. lengths[0]];
            if (memmap !is null)
            {
                memmap.read(block.first, mappings[0 .. lengths[0]]);
                frames.mappings = mappings[0 .. lengths[0]];
            }
            sink.addBlock(frames);
        }
    }

    private void fail(size_t file, int code, ulong frame) @nogc nothrow
    {
        failedFile = cast(int) file;
        error = code;
        failedFrame = frame;
    }
}

/// Reads the page frames of a machine into a reduction.
struct PageReader
{
    private BlockQueue queue;
    private BlockJob[] jobs;
    private JobRunner run;
    private Memmap!KernelFile[] memmaps;

    @disable this(this);

    /// Open the files of `proc` and allocate a buffer set for each of `slots`
    /// jobs, each with its own sink of `reduction`. `services` says whether
    /// they are told apart. `memmaps`, if given, has one for each job, without
    /// a buffer.
    void start(Reduction reduction, size_t slots, JobRunner run, bool services,
        string proc = "/proc", Memmap!KernelFile[] memmaps = null)
    {
        this.run = run;
        queue.count = services ? pageFiles.length : pageFiles.length - 1;
        foreach (i, name; pageFiles[0 .. queue.count])
        {
            auto path = proc ~ "/" ~ name;
            queue.files[i] = open(path.toStringz, O_RDONLY | O_CLOEXEC);
            errnoEnforce(queue.files[i] >= 0, "Cannot open " ~ path);
        }
        jobs = new BlockJob[slots];
        this.memmaps = memmaps;
        assert(!memmaps.length || memmaps.length == slots);
        foreach (i, ref job; jobs)
        {
            job.queue = &queue;
            job.sink = reduction.sink(i);
            foreach (ref words; job.words[0 .. queue.count])
                words = buffer!ulong(blockPages);
            if (memmaps.length)
            {
                job.memmap = &memmaps[i];
                job.memmap.buffer = buffer!ubyte(blockPages * size_t(job.memmap.layout.size));
                job.mappings = buffer!ulong(blockPages);
            }
        }
    }

    private static T[] buffer(T)(size_t length)
    {
        auto memory = mmap(null, length * T.sizeof, PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        errnoEnforce(memory != MAP_FAILED, "Cannot allocate scan buffers");
        // Touched, so that they are ncmu's when it reads its own page table.
        auto result = (cast(T*) memory)[0 .. length];
        result[] = 0;
        return result;
    }

    void release() @nogc nothrow
    {
        foreach (ref file; queue.files)
            if (file >= 0)
            {
                close(file);
                file = -1;
            }
        void unmap(T)(ref T[] items) @nogc nothrow
        {
            if (items.length)
                munmap(items.ptr, items.length * T.sizeof);
            items = null;
        }
        foreach (ref job; jobs)
        {
            foreach (ref words; job.words)
                unmap(words);
            unmap(job.mappings);
        }
        foreach (ref memmap; memmaps)
            unmap(memmap.buffer);
    }

    /// Read these blocks, and add them to the reduction.
    void read(const(Block)[] blocks)
    {
        queue.blocks = blocks;
        atomicStore(queue.next, 0);
        WorkerJob[] batch;
        foreach (ref job; jobs)
            batch ~= WorkerJob(&BlockJob.run, &job);
        run(batch);
        foreach (ref job; jobs)
            if (job.failedFile >= 0)
                throw new Exception(job.error
                    ? format("Cannot read /proc/%s: error %s", pageFiles[job.failedFile], job.error)
                    : format("/proc/%s ended unexpectedly at page frame %s",
                        pageFiles[job.failedFile], job.failedFrame));
    }
}

unittest // Releasing a reader that never started closes no descriptor.
{
    import core.sys.posix.fcntl : fcntl, F_GETFD;
    import core.sys.posix.unistd : dup, dup2;

    // Something to lose at descriptor 0, whatever the test was started with.
    auto saved = dup(0);
    auto other = open("/dev/null", O_RDONLY);
    assert(other >= 0 && dup2(other, 0) == 0);
    scope(exit)
    {
        if (saved >= 0)
        {
            dup2(saved, 0);
            close(saved);
        }
        else
            close(0);
        if (other != 0)
            close(other);
    }
    PageReader reader;
    reader.release();
    assert(fcntl(0, F_GETFD) >= 0);
}
