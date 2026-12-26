module ncmu.collect.pages_test;

version (unittest):
import core.sys.posix.unistd : getpid;
import ncmu.collect.collector : WorkerJob;
import ncmu.collect.join;
import ncmu.collect.pages;
import ncmu.collect.system : Cgroup, oneGroup, PfnRange;
import ncmu.kernel.data : KernelFile;
import ncmu.kernel.kcore : KcoreLayout, KcoreReader, Segment;
import ncmu.kernel.layout : PageLayout;
import ncmu.kernel.memmap : Memmap;
import std.exception : collectExceptionMsg;
import std.file : mkdir, rmdirRecurse, tempDir, write;
import std.format : format;
import std.string : toStringz;

unittest // Blocks are the parts of aligned windows within the ranges.
{
    assert(blocksOf([PfnRange(1, 100), PfnRange(200, 2 * blockPages + 5)]) == [Block(1, 99),
        Block(200, blockPages - 200), Block(blockPages, blockPages), Block(2 * blockPages, 5)]);
}

/// Read files of free frames, of the given lengths, into a reduction.
private string readFiles(const size_t[3] frames, ulong end, out long free)
{
    auto directory = format("%s/ncmu-pages-test-%s", tempDir, getpid());
    mkdir(directory);
    scope(exit) rmdirRecurse(directory);
    foreach (i, name; ["kpageflags", "kpagecount", "kpagecgroup"])
    {
        auto words = new ulong[frames[i]];
        if (!i)
            words[] = PageFlag.buddy;
        write(directory ~ "/" ~ name, words);
    }
    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    auto ranges = [PfnRange(0, end)];
    auto reduction = new Reduction(ranges, 1, &run);
    scope(exit) reduction.release();
    reduction.finishProcesses();
    reduction.setGroups([Cgroup("/", 1)]);
    PageReader reader;
    reader.start(reduction, 1, &run, true, directory);
    scope(exit) reader.release();
    auto message = collectExceptionMsg(reader.read(blocksOf(ranges)));
    free = reduction.finish().physicalPages[PageKind.free];
    return message;
}

unittest // A read is cut short only at the end of a memory section.
{
    long free;
    assert(readFiles([1000, 1000, 1000], 1000, free) is null && free == 1000);
    // The last section ends within the range.
    foreach (end; [2 * blockPages, blockPages + 40_000])
    {
        assert(readFiles([32_768, 32_768, 32_768], end, free) is null);
        assert(free == 32_768);
    }
    assert(readFiles([1000, 1000, 1000], 2000, free) ==
        "/proc/kpageflags ended unexpectedly at page frame 1000");
    // The files have to agree.
    assert(readFiles([65_536, 32_768, 65_536], 65_536, free) ==
        "/proc/kpagecount ended unexpectedly at page frame 32768");
}

unittest // With kernel memory, each frame's word is read along with its flags.
{
    auto directory = format("%s/ncmu-pages-memmap-test-%s", tempDir, getpid());
    mkdir(directory);
    scope(exit) rmdirRecurse(directory);
    // Two windows of file pages, of two files that alternate.
    enum frames = blockPages + 1000, described = blockPages + 600;
    enum ulong first = 0xffff_8880_0000_0000, second = first + 64;
    auto words = new ulong[frames];
    words[] = PageFlag.lru;
    write(directory ~ "/kpageflags", words);
    words[] = 0;
    write(directory ~ "/kpagecount", words);
    write(directory ~ "/kpagecgroup", words);
    // struct page, of 64 bytes with `mapping` at 24, for all but the last frames.
    enum vmemmap = 0xffff_ea00_0000_0000;
    auto pages = new ulong[described * 8];
    foreach (frame; 0 .. described)
        pages[frame * 8 + 3] = frame % 2 ? second : first;
    auto core = directory ~ "/kcore";
    write(core, pages);

    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    auto ranges = [PfnRange(0, frames)];
    auto reduction = new Reduction(ranges, 2, &run);
    scope(exit) reduction.release();
    reduction.finishProcesses();
    reduction.setGroups([Cgroup("/", 1)]);

    auto layout = KcoreLayout(core.toStringz,
        [Segment(vmemmap, described * 64, 0)].idup);
    auto readers = new KcoreReader[2];
    Memmap!KernelFile[] memmaps;
    foreach (ref reader; readers)
    {
        assert(reader.open(layout) == 0);
        memmaps ~= Memmap!KernelFile(&reader, vmemmap, PageLayout(64, 24));
    }
    scope(exit)
        foreach (ref reader; readers)
            destroy(reader);
    PageReader reader;
    reader.start(reduction, 2, &run, true, directory, memmaps);
    scope(exit) reader.release();
    reader.read(blocksOf(ranges));
    auto tables = reduction.finish();

    long[ulong] counted;
    foreach (ref row; tables.pages)
        counted[row.key.identity] += row.amount.represented / 4096;
    assert(counted == [first: described / 2L, second: described / 2L,
        noIdentity: long(frames - described)], format("%s", counted));
    assert(tables.gaps.length == 1 && tables.gaps[0].count == frames - described);
    assert(tables.gaps[0].reason == "Cached pages whose file reference could not be read");
}

unittest // Without services kpagecgroup is not read, and need not exist.
{
    auto directory = format("%s/ncmu-pages-services-test-%s", tempDir, getpid());
    mkdir(directory);
    scope(exit) rmdirRecurse(directory);
    enum frames = 1000;
    auto words = new ulong[frames];
    words[] = PageFlag.buddy;
    write(directory ~ "/kpageflags", words);
    words[] = 0;
    write(directory ~ "/kpagecount", words);
    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    auto ranges = [PfnRange(0, frames)];

    Tables scan(bool services)
    {
        auto reduction = new Reduction(ranges, 1, &run);
        scope(exit) reduction.release();
        reduction.finishProcesses();
        reduction.setGroups(oneGroup());
        PageReader reader;
        reader.start(reduction, 1, &run, services, directory);
        scope(exit) reader.release();
        reader.read(blocksOf(ranges));
        return reduction.finish();
    }
    static void allInTheOneGroup(const Tables tables)
    {
        assert(tables.physicalPages[PageKind.free] == frames);
        assert(tables.pages.length == 1 && tables.pages[0].key.group == 1);
        assert(tables.pages[0].amount.represented == frames * 4096);
    }

    allInTheOneGroup(scan(false));
    assert(collectExceptionMsg(scan(true)) !is null);
    // A cgroup sample does not change the attribution of free pages.
    words[] = 777;
    write(directory ~ "/kpagecgroup", words);
    allInTheOneGroup(scan(false));
    allInTheOneGroup(scan(true));
}
