module ncmu.collect.assemble_test;

version (unittest):
import ncmu.collect.assemble;
import ncmu.collect.collector : Gap, ScanResult, WorkerJob, Workers;
import ncmu.collect.files : FileClass, NamedFile, NamedFiles, nameFiles;
import ncmu.collect.filesystems : Filesystems, listFilesystems, untoldBtrfs;
import ncmu.collect.filetree : Part;
import ncmu.collect.join;
import ncmu.collect.pages;
import ncmu.collect.system;
import ncmu.kernel.image_test : KernelImage, testLayout;
import ncmu.kernel.kcore : Reader;
import ncmu.kernel.kcore_test : FakeFile, openOn;
import ncmu.kernel.memmap : unreadMapping;
import ncmu.model.engine : Engine, Node;
import ncmu.model.engine_test : checkRandomWalks;
import ncmu.model.json : loadModel;
import ncmu.model.model;
import ncmu.model.writer : writeModel;
import ncmu.view.format : humanSize;
import std.algorithm : all, canFind, find, map, sort, splitter, startsWith, sum;
import std.array : array;
import std.conv : to;
import std.exception : assertThrown, collectExceptionMsg;
import std.file : deleteme, read, remove;
import std.format : format;
import std.string : lastIndexOf;
import std.utf : byCodeUnit;
import std.random : Random, choice, randomShuffle, uniform;
import std.stdio : File;
import std.range : front;

private enum page = 4096L;
private enum anonymousType = "Process memory (anonymous)";
private enum sharedType = "In-memory files (tmpfs, shm)";
private enum zswapType = "Zswap pool (holds compressed swap)";

private enum anonymousPage = PageFlag.anonymous;
private enum filePage = PageFlag.lru;
private enum shmemPage = PageFlag.lru | PageFlag.swapBacked;
private enum freePage = PageFlag.buddy;
private enum hugePage = PageFlag.huge;
private enum otherPage = 0UL;

private Cgroup group(string path, ulong inode, Counters stat = null)
{
    return Cgroup(path, inode, stat, 0, 0, 0, CounterState.read, CounterState.read,
        CounterState.read);
}

/// A small machine, fed through the real join.
private struct Machine
{
    static struct Mapping
    {
        ulong pid;
        string name;
        ulong inode;
        ulong[] words;
        /// The device, or 0 for the one that `readings` mounts.
        ulong device;
        bool nameOmitted;
    }

    static struct Frame
    {
        ulong flags, mapcount, cgroup;
        /// `page.mapping`, or 0 for a scan without kernel memory.
        ulong mapping;
    }

    JoinProcess[] processes;
    Mapping[] mappings;
    Frame[] frames;
    Cgroup[] groups;
    /// Whether services are told apart. If not, the join gets what the full
    /// scan gives it then: `oneGroup`, processes in it and no cgroup words.
    bool services = true;

    void process(ulong pid, string program, ulong parent = 0, string unit = "/")
    {
        processes ~= JoinProcess(pid, Process(program, program, parent, 0, true, unit), unit);
    }

    /// New page frames; returns their numbers.
    ulong[] pages(ulong flags, size_t count, ulong mapcount = 0, ulong cgroup = 0)
    {
        ulong[] numbers;
        foreach (i; 0 .. count)
        {
            frames ~= Frame(flags, mapcount, cgroup);
            numbers ~= frames.length;
        }
        return numbers;
    }

    /// Give these frames the word of the file they belong to.
    void belong(const ulong[] pfns, ulong mapping)
    {
        foreach (pfn; pfns)
            frames[pfn - 1].mapping = mapping;
    }

    void map(ulong pid, const ulong[] pfns, string name = "", ulong inode = 0,
        ulong device = 0, bool nameOmitted = false)
    {
        mappings ~= Mapping(pid, name, inode, pfns.map!(pfn => 1UL << 63 | pfn).array,
            device, nameOmitted);
    }

    void swapped(ulong pid, size_t slots, ulong from = 0)
    {
        ulong[] words;
        foreach (i; 0 .. slots)
            words ~= 1UL << 62 | (from + i) << 5;
        mappings ~= Mapping(pid, "", 0, words);
    }

    Tables join()
    {
        void run(WorkerJob[] jobs)
        {
            foreach (job; jobs)
                job.run(job.data);
        }
        auto reduction = new Reduction([PfnRange(1, frames.length + 2)], 1, &run);
        scope(exit) reduction.release();
        uint[ulong] handles;
        foreach (ref entry; processes)
        {
            auto process = entry;
            if (!services)
                process.group = "/";
            handles[entry.pid] = reduction.addProcess(process);
        }
        foreach (ref mapping; mappings)
        {
            auto source = reduction.addMapping(handles[mapping.pid],
                mapping.device ? mapping.device : mapping.inode ? makeDevice(8, 1) : 0,
                mapping.inode, mapping.name, mapping.nameOmitted);
            reduction.sink(0).addPagemap(source, mapping.words);
        }
        reduction.finishProcesses();
        reduction.setGroups(services ? groups : oneGroup());
        foreach (i, frame; frames)
        {
            ulong[1] flags = frame.flags, counts = frame.mapcount, cgroups = frame.cgroup;
            auto block = PageBlock(i + 1, flags[], counts[], services ? cgroups[] : null);
            ulong[1] mappingWords = frame.mapping;
            if (frame.mapping)
                block.mappings = mappingWords[];
            reduction.sink(0).addBlock(block);
        }
        return reduction.finish();
    }
}

private enum reservedPages = 16;
private enum totalPages = 4096;

/// Counters with nothing in them but `MemTotal`; a test sets what it needs.
private Readings readings(const Cgroup[] groups)
{
    Readings result;
    result.capturedAt = "2026-01-01T00:00:00Z";
    result.memoryReadAt = "2026-01-01T02:30:00+02:00";
    foreach (field; ["MemFree", "AnonPages", "Cached", "Buffers", "Shmem", "SwapTotal",
            "SwapFree", "Slab", "PageTables", "KernelStack", "Percpu", "VmallocUsed"])
        result.memory[field] = 0;
    result.memory["MemTotal"] = totalPages * page;
    result.zones = ZoneInfo((totalPages + reservedPages) * page, 0);
    result.groups = groups;
    result.mountinfo = "1 0 8:1 / / rw - ext4 /dev/sda1 rw\n";
    result.pruneBelow = 0;
    result.files = new NamedFiles;
    return result;
}

private Machine machine()
{
    Machine result;
    result.groups = [group("/", 1), group("/a", 101)];
    return result;
}

private long usedSwap(const Readings input)
{
    return input.memory["SwapTotal"] - input.memory["SwapFree"];
}

/// Assemble and check that both accountings add up to everything there is.
private Model build(Machine machine, Readings input,
    scope void delegate(ref const RowReferences) references = null)
{
    // Assembly adds nodes to the tree, and some tests build twice.
    input.files = input.files.dup;
    auto model = assemble(machine.join(), input, references).model;
    Bytes total;
    foreach (ref block; model.blocks)
    {
        total[] += block.totals[];
        foreach (ref factor; block.factors)
            assert([factor.fair.sum, factor.represented.sum] == block.totals[],
                format("A factor of %s does not add up to its block", block.source));
    }
    auto everything = input.zones.present + usedSwap(input);
    assert(total == [everything, everything], format("%s, expected %s", total, everything));
    return model;
}

private string[] namesOf(const Model model, HierarchyId id, uint node)
{
    auto h = &model.hierarchies[id];
    string[] names;
    for (; node; node = h.parents[node])
        names = h.names[node] ~ names;
    return names;
}

private int findNode(const Model model, HierarchyId id, string[] path...)
{
    foreach (node; 1 .. model.hierarchies[id].names.length)
        if (model.namesOf(id, cast(uint) node) == path)
            return cast(int) node;
    return -1;
}

private bool has(const Model model, HierarchyId id, string[] path...)
{
    return model.findNode(id, path) >= 0;
}

private struct Under
{
    HierarchyId hierarchy;
    string[] path;
}

private Under type(string[] path...) { return Under(HierarchyId.type, path.dup); }
private Under unit(string[] path...) { return Under(HierarchyId.unit, path.dup); }
private Under owner(string[] path...) { return Under(HierarchyId.process, path.dup); }
private Under program(string[] path...) { return Under(HierarchyId.program, path.dup); }
private Under file(string[] path...) { return Under(HierarchyId.file, path.dup); }
private Under location(string[] path...) { return Under(HierarchyId.location, path.dup); }

/// The bytes below all of the given nodes, from one factor of each block that
/// has all of their dimensions.
private Bytes measure(const Model model, Under[] wanted...)
{
    Bytes result;
    foreach (ref block; model.blocks)
        factors: foreach (ref factor; block.factors)
        {
            foreach (under; wanted)
                if (!factor.dimensions.canFind(model.hierarchies[under.hierarchy].dimension))
                    continue factors;
            rows: foreach (row; 0 .. factor.fair.length)
            {
                foreach (under; wanted)
                {
                    auto h = &model.hierarchies[under.hierarchy];
                    auto names = model.namesOf(under.hierarchy,
                        h.valueNode(factor.columns[h.dimension][row]));
                    if (!names.startsWith(under.path))
                        continue rows;
                }
                result[0] += factor.fair[row];
                result[1] += factor.represented[row];
            }
            break;
        }
    return result;
}

private Bytes pages(long count)
{
    return [count * page, count * page];
}

private string note(const Model model, HierarchyId id, string[] path...)
{
    auto node = model.findNode(id, path);
    assert(node >= 0, format("No node %s", path));
    return model.hierarchies[id].notes.get(node, null);
}

private string reducedNote(long pageCount)
{
    return "Reduced by " ~ humanSize(pageCount * page) ~
        " because the counters added up to more than the installed memory.";
}

unittest // Everything present and swapped is accounted for in both accountings.
{
    auto m = machine();
    m.process(1, "one", 0, "/a");
    m.process(2, "two");
    auto shared_ = m.pages(anonymousPage, 3, 2, 101);
    m.map(1, shared_ ~ m.pages(anonymousPage, 2, 3));
    m.map(2, shared_);
    m.map(1, m.pages(filePage, 4, 1), "/lib/x", 5);
    m.pages(filePage, 2);
    m.pages(freePage, 7);
    m.pages(otherPage, 5);
    m.swapped(1, 3);
    m.swapped(2, 3);
    auto input = readings(m.groups);
    input.zones.perCpu = 3 * page;
    input.memory["Slab"] = 10 * page;
    input.memory["PageTables"] = 4 * page;
    input.memory["SwapTotal"] = 20 * page;
    input.memory["SwapFree"] = 14 * page;

    auto model = build(m, input);
    assert(model.measure(location("Swap")) == pages(6));
    assert(model.measure(type("Reserved at boot")) == pages(reservedPages));
    assert(model.measure(type("Free", "held by per-CPU lists")) == pages(3));
    assert(model.measure(type("Free", "Buddy allocator")) == pages(7));
    assert(model.measure(type("Cached files", "<not identified>")) == pages(2));
    assert(model.measure(file("<not identified>")) == pages(2));
    // All but the 18 pages the scan tells apart, 3 on per-CPU lists and 14 of the kernel.
    assert(model.measure(type("Unexplained")) == pages(totalPages - 18 - 3 - 14));
}

private Machine overshot()
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(anonymousPage, 10, 1));
    m.pages(otherPage, 2);
    return m;
}

private Readings overshotReadings(const Cgroup[] groups, long slab, long vmalloc, long tables,
    long zswap = 0)
{
    auto input = readings(groups);
    input.memory["MemTotal"] = 200 * page;
    input.zones.present = 216 * page;
    input.memory["Slab"] = slab * page;
    input.memory["VmallocUsed"] = vmalloc * page;
    input.memory["PageTables"] = tables * page;
    input.memory["Zswap"] = zswap * page;
    return input;
}

unittest // Counters that do not fit come off the largest, with a note on that row.
{
    auto m = overshot();
    // 10 told apart by the scan and 213 of the kernel in 200: 23 too many.
    auto model = build(m, overshotReadings(m.groups, 100, 80, 33));
    assert(model.measure(type("Kernel", "Object caches (slab)")) == pages(77));
    assert(model.measure(type("Kernel", "vmalloc areas")) == pages(80));
    assert(model.measure(type("Kernel", "Page tables")) == pages(33));
    assert(model.measure(type("Unexplained")) == pages(0));
    assert(model.note(HierarchyId.type, "Kernel", "Object caches (slab)") == reducedNote(23));
    assert(model.note(HierarchyId.type, "Kernel", "vmalloc areas") is null);
    assert(model.note(HierarchyId.type, "Kernel", "Page tables") is null);
}

unittest // Where the largest counter is not enough, the next largest follows.
{
    auto m = overshot();
    // 10 told apart by the scan and 318 of the kernel in 200: 128 too many.
    auto model = build(m, overshotReadings(m.groups, 100, 80, 60, 78));
    assert(model.measure(type("Kernel", "Object caches (slab)")) == pages(0));
    assert(model.measure(type("Kernel", "vmalloc areas")) == pages(52));
    assert(model.measure(type("Kernel", "Page tables")) == pages(60));
    assert(model.measure(type(zswapType)) == pages(78));
    assert(model.note(HierarchyId.type, "Kernel", "Object caches (slab)") == reducedNote(100));
    assert(model.provenance.canFind("Object caches (slab): " ~ reducedNote(100)));
    assert(model.note(HierarchyId.type, "Kernel", "vmalloc areas") == reducedNote(28));
    assert(model.note(HierarchyId.type, "Kernel", "Page tables") is null);
    assert(model.note(HierarchyId.type, zswapType) is null);
}

unittest // Why kernel objects are by type only is said on the object caches, reduced or not.
{
    enum reason = "Kernel objects are shown by type only: why.";
    auto m = overshot();
    foreach (slab; [100, 50])
    {
        // 10 told apart by the scan and the rest of the kernel in 200.
        auto input = overshotReadings(m.groups, slab, 80, 33);
        input.kernelObjectsReason = reason;
        auto model = build(m, input);
        assert(model.note(HierarchyId.type, "Kernel", "Object caches (slab)")
            == (slab == 100 ? reducedNote(23) ~ " " ~ reason : reason));
        assert(model.note(HierarchyId.type, "Kernel", "vmalloc areas") is null);
    }
}

unittest // The zswap pool can be the counter that is reduced.
{
    auto m = overshot();
    auto model = build(m, overshotReadings(m.groups, 20, 30, 10, 150));
    assert(model.measure(type(zswapType)) == pages(130));
    assert(model.note(HierarchyId.type, zswapType) == reducedNote(20));

    auto empty = build(m, overshotReadings(m.groups, 80, 60, 50, 100));
    assert(empty.measure(type(zswapType)) == pages(0));
    assert(empty.provenance.canFind(zswapType ~ ": " ~ reducedNote(100)));
}

unittest // A meminfo field the kernel leaves out has no row.
{
    auto m = machine();
    auto input = readings(m.groups);
    input.memory["Slab"] = 4 * page;
    static immutable labels = ["VM guest / secondary page tables", "Graphics driver (GPU)",
        "Huge page pool"];
    auto without = build(m, input);
    foreach (label; labels)
        assert(!without.has(HierarchyId.type, "Kernel", label), label);
    assert(!without.has(HierarchyId.type, zswapType));

    foreach (field; ["SecPageTables", "GPUActive", "Hugetlb", "Zswap"])
        input.memory[field] = 2 * page;
    auto with_ = build(m, input);
    foreach (label; labels)
        assert(with_.measure(type("Kernel", label)) == pages(2), label);
    assert(with_.measure(type(zswapType)) == pages(2));
}

unittest // Without used swap there is no swap at all.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(anonymousPage, 1, 1));
    auto input = readings(m.groups);
    input.memory["SwapTotal"] = input.memory["SwapFree"] = 8 * page;
    auto model = build(m, input);
    assert(!model.has(HierarchyId.type, "Logical swap"));
    assert(!model.has(HierarchyId.location, "Swap"));
    assert(!model.blocks.canFind!(b => b.source == "Logical swap"));
}

unittest // Without zswap, all used swap is on the device.
{
    auto m = machine();
    m.process(1, "one");
    m.swapped(1, 3);
    auto input = readings(m.groups);
    input.memory["SwapTotal"] = 8 * page;
    input.memory["SwapFree"] = 3 * page;
    auto model = build(m, input);
    assert(model.measure(location("Swap", "On swap device")) == pages(5));
    assert(!model.has(HierarchyId.location, "Swap", "Compressed in RAM"));
    assert(!model.has(HierarchyId.type, zswapType));
    assert(model.measure(type("Logical swap"), owner("one (1)")) == pages(3));
    assert(model.measure(type("Logical swap"), owner("<unknown>")) == pages(2));
}

unittest // Swap counters read at other moments are clamped to the used swap.
{
    auto m = machine();
    m.process(1, "one");
    m.process(2, "two");
    m.swapped(1, 6);
    m.swapped(2, 2, 6);
    auto input = readings(m.groups);
    input.memory["SwapTotal"] = 8 * page;
    input.memory["SwapFree"] = 4 * page;
    input.memory["Zswapped"] = 7 * page;
    auto model = build(m, input);
    assert(model.measure(location("Swap", "Compressed in RAM")) == pages(4));
    assert(model.measure(location("Swap", "On swap device")) == pages(0));
    assert(model.measure(type("Logical swap")) == pages(4));
    assert(model.measure(type("Logical swap"), owner("one (1)")) == pages(3));
    assert(model.measure(type("Logical swap"), owner("two (2)")) == pages(1));
    assert(model.measure(type("Logical swap"), owner("<unknown>")) == pages(0));
}

unittest // Compressed swap comes off a charge whichever of a cgroup's figures is missing.
{
    static Model place(CounterState stat, CounterState swap)
    {
        Machine m;
        m.groups = [group("/", 1), group("/p", 101, ["zswapped": 4 * page]),
            group("/p/c", 102, ["zswapped": 2 * page])];
        m.groups[1].swapCurrent = 8 * page;
        m.groups[2].swapCurrent = 3 * page;
        m.groups[2].memoryState = stat;
        m.groups[2].swapState = swap;
        if (stat == CounterState.absent)
            m.groups[2].memoryStat = null;
        if (swap == CounterState.absent)
            m.groups[2].swapCurrent = 0;
        auto input = readings(m.groups);
        input.memory["SwapTotal"] = 20 * page;
        input.memory["SwapFree"] = 4 * page;
        input.memory["Zswapped"] = 4 * page;
        return build(m, input);
    }

    static void expect(Model model, long parentRam, long childRam, long parent, long child)
    {
        auto ram = location("Swap", "Compressed in RAM");
        auto device = location("Swap", "On swap device");
        assert(model.measure(ram, unit("p")) == pages(parentRam + childRam));
        assert(model.measure(ram, unit("p", "c")) == pages(childRam));
        assert(model.measure(device, unit("p")) == pages(parent + child));
        assert(model.measure(device, unit("p", "c")) == pages(child));
    }

    with (CounterState)
    {
        expect(place(read, read), 2, 2, 3, 1);
        expect(place(read, absent), 2, 2, 4, 0);
        expect(place(absent, read), 4, 0, 1, 3);
        expect(place(absent, absent), 4, 0, 4, 0);
        expect(place(unreadable, read), 0, 0, 0, 0);
        expect(place(unreadable, absent), 0, 0, 4, 0);
    }
}

unittest // Stack areas below KernelStack leave no cached stacks.
{
    auto m = machine();
    auto input = readings(m.groups);
    input.memory["KernelStack"] = 8 * page;
    input.memory["VmallocUsed"] = 12 * page;
    input.vmalloc = [NamedBytes("kernel_clone", 4 * page), NamedBytes("fork_idle", page),
        NamedBytes("test_alloc", page)];
    auto model = build(m, input);
    assert(!model.has(HierarchyId.type, "Kernel", "vmalloc areas", "cached thread stacks"));
    assert(model.measure(type("Kernel", "Thread stacks")) == pages(8));
    assert(model.measure(type("Kernel", "vmalloc areas", "test_alloc")) == pages(1));
    assert(model.measure(type("Kernel", "vmalloc areas", "<unknown>")) == pages(3));
}

unittest // More present memory than the system has is impossible.
{
    auto m = machine();
    auto input = readings(m.groups);
    input.zones.present = input.memory["MemTotal"] - page;
    assertThrown(assemble(m.join(), input));
}

unittest // Small files, processes and vmalloc callers are summed under their parents.
{
    auto m = machine();
    m.process(1, "init");
    m.process(2, "big", 1);
    m.process(10, "sh", 1);
    m.process(11, "sh", 1);
    m.process(20, "ncmu", 1);
    m.map(2, m.pages(filePage, 300, 1), "/d/big", 1000);
    foreach (inode; 1001 .. 1004)
        m.map(2, m.pages(filePage, 1, 1), format("/d/small%s", inode), inode);
    foreach (pid; [1, 10, 11, 20])
        m.map(pid, m.pages(anonymousPage, 1, 1));
    auto input = readings(m.groups);
    input.memory["VmallocUsed"] = 302 * page;
    input.vmalloc = [NamedBytes("large", 300 * page), NamedBytes("tiny_a", page),
        NamedBytes("tiny_b", page)];
    input.ownPid = 20;
    input.ownPeakBytes = () => 3L << 20;

    auto whole = build(m, input);
    input.pruneBelow = 1024 * 1024;
    auto model = build(m, input);

    foreach (under; [type(), type("Cached files"), type(anonymousType),
            type("Kernel", "vmalloc areas"), file("/", "d"), owner("init (1)"), program("sh ×2"),
            location("RAM")])
        assert(model.measure(under) == whole.measure(under), format("%s", under));

    void bucket(HierarchyId id, ulong count, long size, string[] path...)
    {
        auto node = model.findNode(id, path);
        assert(node >= 0, format("No node %s", path));
        assert(model.hierarchies[id].roles[node] == Role.pruned);
        assert(model.hierarchies[id].prunedCounts[node] == count);
        assert(model.measure(Under(id, path.dup)) == pages(size), format("%s", path));
    }
    bucket(HierarchyId.file, 3, 3, "/", "d", "<3 smaller files>");
    bucket(HierarchyId.process, 2, 2, "init (1)", "<2 smaller PIDs>");
    bucket(HierarchyId.program, 2, 2, "sh ×2", "<2 smaller PIDs>");
    bucket(HierarchyId.type, 2, 2, "Kernel", "vmalloc areas", "<2 smaller entries>");

    assert(model.measure(file("/", "d", "big [2049:1000]")) == pages(300));
    assert(!model.has(HierarchyId.file, "/", "d", "small1001 [2049:1001]"));
    assert(whole.has(HierarchyId.file, "/", "d", "small1001 [2049:1001]"));
    // A parent stays, and so does ncmu itself.
    assert(model.measure(owner("init (1)", "ncmu (20)")) == pages(1));
    assert(model.measure(program("init ×1", "init (1)")) == pages(1));
    assert(!model.has(HierarchyId.process, "init (1)", "sh (10)"));
}

unittest // ncmu's own process and program nodes say what it used.
{
    auto m = machine();
    m.process(1, "init");
    m.process(20, "ncmu", 1);
    m.map(20, m.pages(anonymousPage, 1, 1));
    auto input = readings(m.groups);
    input.ownPid = 20;
    long peak = 3 << 20;
    input.ownPeakBytes = () => peak;
    // The peak grows while the rows are built, which tell of themselves.
    auto model = build(m, input, (ref const RowReferences) { peak = 5 << 20; });
    auto expected = "ncmu used up to " ~ humanSize(5 << 20) ~
        " while scanning. This row shows what it held when its pages were read.";
    assert(model.note(HierarchyId.process, "init (1)", "ncmu (20)") == expected);
    assert(model.note(HierarchyId.program, "ncmu ×1", "ncmu (20)") == expected);
    assert(model.hierarchies[HierarchyId.process].notes.length == 1);
    assert(model.hierarchies[HierarchyId.program].notes.length == 1);
}

unittest // Notes, hints and kernel terms are those of build-model.py, word for word.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(anonymousPage, 1, 1));
    m.map(1, m.pages(filePage, 1, 1), "/lib/x", 5);
    m.map(1, m.pages(shmemPage, 1, 1), "/dev/shm/y", 6);
    m.pages(freePage, 1);
    m.swapped(1, 1);
    auto input = readings(m.groups);
    input.memory["MemFree"] = 1_300_000L << 30;
    input.memory["AnonPages"] = 1536L << 20;
    input.memory["Shmem"] = 2000L << 30;
    input.memory["Slab"] = 4 * page;
    input.memory["KernelStack"] = page;
    input.memory["VmallocUsed"] = 3 * page;
    input.memory["Zswap"] = page;
    input.memory["SwapTotal"] = 2 * page;
    input.memory["SwapFree"] = page;
    input.slabs = [SlabCache("dentry", 2 * page, 192)];
    input.vmalloc = [NamedBytes("kernel_clone", 2 * page)];
    auto model = build(m, input);

    enum scanned = "Sized from the physical page scan: 0.0 GiB. /proc/meminfo at 00:30 UTC said ";
    assert(model.note(HierarchyId.type, "Free") == scanned ~ "1,300,000.0 GiB (MemFree).");
    assert(model.note(HierarchyId.type, anonymousType) == scanned ~ "1.5 GiB (AnonPages).");
    assert(model.note(HierarchyId.type, "Cached files") ==
        scanned ~ "-2,000.0 GiB (Cached + Buffers - Shmem).");
    assert(model.note(HierarchyId.type, sharedType) == scanned ~ "2,000.0 GiB (Shmem).");
    assert(model.note(HierarchyId.type, "Kernel", "vmalloc areas", "cached thread stacks") ==
        "Stacks of exited threads, which the kernel keeps for reuse. " ~
        "Stacks in use are counted as thread stacks.");
    enum unowned = "The kernel records no owning process for this memory: caches, per-CPU data " ~
        "and driver buffers serve the whole system. In <unknown> and <not attributed>, an owner " ~
        "exists but was not identified.";
    assert(model.note(HierarchyId.process, "<not owned by a process>") == unowned);
    assert(model.note(HierarchyId.program, "<not owned by a process>") == unowned);
    assert(model.hierarchies[HierarchyId.type].notes.length == 5);

    HierarchyId[][string] hints;
    foreach (node, ids; model.hierarchies[HierarchyId.type].hints)
        hints[format("%-(%s/%)", model.namesOf(HierarchyId.type, node))] = ids;
    with (HierarchyId)
        assert(hints == [
            "Cached files/File data": [file, unit],
            sharedType: [file, unit],
            anonymousType: [program, unit],
            zswapType: [unit],
            "Logical swap": [program, unit],
            "Kernel/Object caches (slab)/dentry": [file],
        ], format("%s", hints));

    string[string] terms;
    foreach (node, term; model.hierarchies[HierarchyId.type].kernel)
        terms[format("%-(%s/%)", model.namesOf(HierarchyId.type, node))] = term;
    assert(terms == [
        "Kernel/Object caches (slab)": "meminfo Slab; /proc/slabinfo",
        "Kernel/vmalloc areas": "meminfo VmallocUsed less KernelStack; /proc/vmallocinfo",
    ], format("%s", terms));
}

unittest // Huge pages that processes use are rows of the pool and come out of its figure.
{
    auto m = machine();
    m.groups = [group("/", 1, ["hugetlb": 5 * page]), group("/a", 101, ["hugetlb": 5 * page])];
    m.process(1, "one", 0, "/a");
    m.map(1, m.pages(hugePage, 3, 1, 101));
    m.pages(hugePage, 2);
    auto input = readings(m.groups);
    input.memory["Hugetlb"] = 10 * page;
    auto model = build(m, input);

    enum pool = ["Kernel", "Huge page pool"];
    assert(model.measure(type(pool)) == pages(10));
    assert(model.measure(type(pool), owner("one (1)")) == pages(3));
    assert(model.measure(type(pool), owner("<not owned by a process>")) == pages(7));
    // /a is charged 5 pages, 3 of them already in the process's rows.
    assert(model.measure(type(pool), unit("a")) == pages(5));
    assert(model.measure(type(pool), unit("a"), owner("<not owned by a process>")) == pages(2));
    assert(model.measure(type(pool), unit("<unknown>")) == pages(5));
    assert(model.measure(type("Unexplained")) == pages(totalPages - 10));
}

unittest // Huge pages the scan saw in use stand against a smaller pool figure.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(hugePage, 3, 1, 101));
    auto input = readings(m.groups);
    input.memory["Hugetlb"] = 2 * page;
    auto model = build(m, input);

    enum pool = ["Kernel", "Huge page pool"];
    assert(model.measure(type(pool)) == pages(3));
    assert(model.measure(type(pool), owner("one (1)")) == pages(3));
}

unittest // 24 TiB of memory and 80 TiB of used swap are accounted for.
{
    auto m = machine();
    m.process(1, "one");
    m.swapped(1, 3);
    auto input = readings(m.groups);
    input.memory["MemTotal"] = 24L << 40;
    input.zones.present = (24L << 40) + reservedPages * page;
    input.memory["SwapTotal"] = 80L << 40;
    auto model = build(m, input);
    assert(model.measure(type("Logical swap"), owner("one (1)")) == pages(3));
}

unittest // Processes' huge pages are told with their files and the scan's exact sizes.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(hugePage, 2, 1), "/pool/file", 5);
    m.map(1, m.pages(hugePage, 1, 1));
    m.pages(anonymousPage, 3, 1);
    Bytes[string] huge;
    long[string] sized;
    assemble(m.join(), readings(m.groups), (ref const RowReferences row) {
        assert(row.huge == (row.type == ["Kernel", "Huge page pool"]));
        if (row.huge)
        {
            auto name = row.mapped.length ? row.mapped[$ - 1] : "";
            huge.require(name)[] += row.bytes[];
        }
    }, (string type, long bytes) { sized[type] = bytes; });

    auto name = format("file [%s:5]", makeDevice(8, 1));
    assert(huge.length == 2 && huge[name] == [2 * page, 2 * page] && huge[""] == [page, page]);
    assert(sized == ["Free": 0L, anonymousType: 3 * page, "Cached files": 0L, sharedType: 0L]);
}

unittest // References whose share is zero bytes are still told.
{
    auto m = machine();
    // The first position of frame 1 and of slot 1 gets none of the 4096 bytes
    // among 5000 references, and the lower PID represents.
    m.process(2, "two");
    m.process(1, "one");
    auto pfn = m.pages(anonymousPage, 1, 5000);
    m.map(2, pfn);
    m.map(1, pfn);
    m.swapped(2, 1, 1);
    foreach (i; 0 .. 4999)
        m.swapped(1, 1, 1);
    auto input = readings(m.groups);
    input.memory["SwapTotal"] = 4 * page;
    input.memory["SwapFree"] = 3 * page;
    long[2] told;
    auto model = assemble(m.join(), input, (ref const RowReferences row) {
        if (row.process == ["two (2)"])
            told[row.swap] += row.refs;
    }).model;

    assert(told == [1, 1]);
    assert(!model.has(HierarchyId.process, "two (2)"));
}

unittest // A cgroup ID the first tree lacks is named by the second, or stays missing.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(anonymousPage, 2, 1, 777));
    m.map(1, m.pages(anonymousPage, 3, 1, 888));
    auto input = readings(m.groups);
    auto tables = m.join();
    assert(unlistedGroups(tables, input.groups) == [777, 888]);
    input.laterGroups = [group("/", 1), group("/late.service", 777)];
    auto model = build(m, input);
    assert(model.measure(type(anonymousType), unit("late.service")) == pages(2));
    assert(model.measure(type(anonymousType), unit("<cgroup ID missing>")) == pages(3));
}

// One machine for every number of workers.

private enum blockCount = 6;

private struct Feed
{
    Sink* sink;
    uint[] sources;
    const(ulong)[][] words;
    PageBlock[] blocks;

    static void run(void* data) @nogc nothrow
    {
        auto feed = cast(Feed*) data;
        foreach (i, source; feed.sources)
            feed.sink.addPagemap(source, feed.words[i]);
        foreach (ref block; feed.blocks)
            feed.sink.addBlock(block);
    }
}

/// The model file of a generated machine scanned with `workers` workers. What
/// is read is the same every time; which sink gets it, and when, is not.
private ubyte[] scanned(size_t workers)
{
    import core.sys.posix.unistd : _exit;
    import std.stdio : stderr;

    auto content = Random(1);
    auto order = Random(cast(uint) workers);

    // Ranges around window and shard boundaries, with full blocks among them.
    immutable ranges = [PfnRange(0, 3 * blockPages), PfnRange(32 * blockPages - 100,
        32 * blockPages + 70_000)];
    ulong[] frames;
    foreach (range; ranges)
        foreach (pfn; range.start .. range.end)
            frames ~= pfn;

    shared bool cancelled;
    Workers pool;
    pool.start(&cancelled, workers);
    scope(exit) pool.finish();
    void run(WorkerJob[] jobs)
    {
        pool.run(jobs);
        if (pool.hasFailed)
        {
            scope(exit) _exit(1);
            stderr.writeln(pool.failure);
        }
    }
    auto reduction = new Reduction(ranges, workers, &run);
    scope(exit) reduction.release();

    auto feeds = new Feed[workers];
    WorkerJob[] batch;
    foreach (i, ref feed; feeds)
    {
        feed.sink = reduction.sink(i);
        batch ~= WorkerJob(&Feed.run, &feed);
    }

    static struct Piece { uint source; ulong[] words; }
    Piece[] pieces;
    auto groups = [group("/", 1), group("/a", 101, ["slab": 500 * page]),
        group("/b", 102, ["slab": 300 * page, "pagetables": 40 * page])];
    foreach (i; 0 .. 60)
    {
        auto unit = ["/", "/a", "/b"].choice(content);
        auto process = reduction.addProcess(JoinProcess(1000 - i,
            Process(["sh", "db", "web"].choice(content), "c", i % 7 ? 1000 : 0, 0, true, unit),
            unit, uniform(0, 8, content) * page, uniform(0, 4, content) * page));
        foreach (j; 0 .. 8)
        {
            auto inode = uniform(0, 60, content);
            auto source = reduction.addMapping(process, makeDevice(8, 1), inode,
                inode ? format("/lib/%s/%s", inode % 5, inode) : "[heap]");
            ulong[] words;
            foreach (k; 0 .. uniform(0, 800, content))
                words ~= uniform(0, 10, content)
                    // Half of the references go to frames that others map too.
                    ? 1UL << 63 | frames[uniform(0, uniform(0, 2, content) ? 5000 : $, content)]
                    : 1UL << 62 | uniform(0UL, 3000, content) << 5 | uniform(0, 3, content);
            for (size_t at; at < words.length; at += 100)
                pieces ~= Piece(source, words[at .. at + 100 < words.length ? at + 100 : $]);
        }
    }
    pieces.randomShuffle(order);
    foreach (i, piece; pieces)
    {
        auto feed = &feeds[uniform(0, workers, order)];
        feed.sources ~= piece.source;
        feed.words ~= piece.words;
    }
    run(batch);
    foreach (ref feed; feeds)
    {
        feed.sources = null;
        feed.words = null;
    }
    reduction.finishProcesses();
    reduction.setGroups(groups);

    PageBlock[] blocks;
    long used;
    for (size_t first; first < frames.length;)
    {
        auto end = first + 1;
        while (end < frames.length && frames[end] == frames[end - 1] + 1 &&
            frames[end] % blockPages)
            ++end;
        auto flags = new ulong[end - first];
        auto counts = new ulong[end - first];
        auto cgroups = new ulong[end - first];
        foreach (i; 0 .. end - first)
        {
            flags[i] = [freePage, anonymousPage, filePage, filePage | PageFlag.dirty, shmemPage,
                otherPage].choice(content);
            counts[i] = uniform(0, 5, content);
            cgroups[i] = [1UL, 101, 102, 999].choice(content);
        }
        blocks ~= PageBlock(frames[first], flags, counts, cgroups);
        used += end - first;
        first = end;
    }
    assert(blocks.length == blockCount);
    blocks.randomShuffle(order);
    // Deal the blocks so that every worker reads pages at the same time.
    foreach (i, block; blocks)
        feeds[i % workers].blocks ~= block;
    run(batch);

    auto input = readings(groups);
    input.memory["MemTotal"] = (used + 10_000) * page;
    input.zones.present = input.memory["MemTotal"] + reservedPages * page;
    input.memory["Slab"] = 1000 * page;
    input.memory["PageTables"] = 500 * page;
    input.memory["KernelStack"] = 100 * page;
    input.memory["SwapTotal"] = 10_000 * page;
    input.memory["SwapFree"] = 1000 * page;
    input.pruneBelow = 64 * 1024;
    auto result = assemble(reduction.finish(), input);

    auto path = deleteme ~ ".model" ~ workers.to!string;
    auto output = File(path, "wb");
    scope(exit) remove(path);
    writeModel(result.model, output);
    return cast(ubyte[]) read(path);
}

unittest // The number of workers does not change a byte of the model.
{
    auto first = scanned(1);
    foreach (workers; 2 .. 5)
        assert(scanned(workers) == first, format("%s workers give another model", workers));
}

private enum kernelAddress = 0xffff_8880_0000_0000;
private enum cachedType = "Cached files";
private enum disk = "disk: / (ext4)";

/// Files as `nameFiles` would give them, of the filesystem that `readings`
/// mounts.
private struct Named
{
    Filesystems filesystems;
    NamedFiles files;
    uint filesystem;

    static Named create()
    {
        Named result;
        result.files = new NamedFiles;
        result.filesystem = result.files.tree.child(0, Part(disk, Role.ordinary, false));
        result.filesystems.devices[makeDevice(8, 1)] = result.filesystem;
        result.filesystems.notes[result.filesystem] = "Device 8:1.";
        return result;
    }

    /// The mapping of a file that was identified and has no path, so that it
    /// shares the entry of all such.
    ulong unplaced(ulong inode)
    {
        auto node = files.tree.child(filesystem, Part("<not identified>", Role.remainder, true));
        auto mapping = kernelAddress + 64 * (files.byMapping.length + 1);
        files.byMapping.add(mapping, NamedFile(node, FileClass.data, makeDevice(8, 1), inode));
        return mapping;
    }

    /// The mapping of a file at `path` below the filesystem.
    ulong file(string[] path, FileClass kind = FileClass.data, ulong inode = 0)
    {
        auto node = filesystem;
        foreach (name; path[0 .. $ - 1])
            node = files.tree.child(node, Part(name, Role.ordinary, false));
        node = files.tree.distinct(node, Part(path[$ - 1], Role.ordinary, false));
        auto mapping = kernelAddress + 64 * (files.byMapping.length + 1);
        files.byMapping.add(mapping, NamedFile(node, kind, makeDevice(8, 1), inode));
        return mapping;
    }
}

private string inodeName(string name, ulong inode)
{
    return format("%s [%s:%s]", name, makeDevice(8, 1), inode);
}

/// The names of the nodes of the File hierarchy, without the built-in values.
private string[] fileNodes(const Model model)
{
    string[] result;
    foreach (node; 1 .. model.hierarchies[HierarchyId.file].names.length)
    {
        auto path = model.namesOf(HierarchyId.file, cast(uint) node);
        if (!path[0].startsWith("<"))
            result ~= format("%-(%s|%)", path);
    }
    return result;
}

unittest // A file partly mapped, with an identity, is one node for all its pages.
{
    auto named = Named.create();
    // The kernel's name is not the one that the process maps the file by.
    auto file = named.file(["d", inodeName("kernel", 5)], FileClass.data, 5);
    auto m = machine();
    m.process(1, "one");
    auto mapped = m.pages(filePage, 2, 1);
    m.map(1, mapped, "/other/name", 5);
    auto unmapped = m.pages(filePage, 3);
    m.belong(mapped ~ unmapped, file);
    auto input = readings(m.groups);
    input.files = named.files;
    input.filesystems = named.filesystems;
    auto model = build(m, input);

    assert(model.fileNodes == [disk, disk ~ "|d", disk ~ "|d|" ~ inodeName("kernel", 5)],
        format("%s", model.fileNodes));
    assert(model.measure(.file(disk, "d", inodeName("kernel", 5))) == pages(5));
    assert(model.measure(type(cachedType, "File data")) == pages(5));
    assert(!model.has(HierarchyId.type, cachedType, "<not identified>"));
    assert(model.measure(.file("<not identified>")) == pages(0));
    assert(model.measure(.file(disk, "d"), owner("one (1)")) == pages(2));
    assert(model.measure(.file(disk, "d"), owner("<none>")) == pages(3));
    assert(model.note(HierarchyId.file, disk) == "Device 8:1.");
}

unittest // Without an identity, a mapped file joins the one it is seen to be, or goes by name.
{
    auto named = Named.create();
    auto known = named.file(["lib", inodeName("x", 5)], FileClass.data, 5);
    auto m = machine();
    m.process(1, "one");
    auto identified = m.pages(filePage, 1, 1);
    m.belong(identified, known);
    // A page of the same file whose word could not be read, and another file.
    auto unread = m.pages(filePage, 2, 1);
    m.belong(unread, unreadMapping);
    m.map(1, identified ~ unread, "/lib/x", 5);
    m.map(1, m.pages(filePage, 4, 1), "/lib/y", 6);
    // Unmapped pages that nothing identifies.
    m.belong(m.pages(filePage, 8), ulong.max);
    m.pages(filePage, 16);
    auto input = readings(m.groups);
    input.files = named.files;
    input.filesystems = named.filesystems;
    auto model = build(m, input);

    assert(model.measure(file(disk, "lib", inodeName("x", 5))) == pages(3));
    assert(model.measure(file(disk, "lib", inodeName("y", 6))) == pages(4));
    assert(!model.has(HierarchyId.file, "/"));
    assert(model.measure(file("<not identified>")) == pages(24));
    assert(model.measure(type(cachedType, "<not identified>")) == pages(24));
    assert(model.measure(type(cachedType, "File data")) == pages(7));

    // A device that no filesystem was listed for keeps its mount point, and
    // the pages of the identified file stay with it.
    input.filesystems.devices = null;
    model = build(m, input);
    assert(model.measure(file("/", "lib", inodeName("y", 6))) == pages(4));
    assert(model.measure(file(disk, "lib", inodeName("x", 5))) == pages(3));
    assert(!model.has(HierarchyId.file, "/", "lib", inodeName("x", 5)));
}

unittest // Btrfs metadata and block device buffers have rows of their own type.
{
    auto named = Named.create();
    auto metadata = named.file(["<metadata>"], FileClass.metadata);
    auto buffers = named.file(["<block device 8:2>"], FileClass.buffers);
    auto shared_ = named.file(["<memfd>", "memfd:a [1:2]"]);
    auto m = machine();
    m.belong(m.pages(filePage, 3), metadata);
    m.belong(m.pages(filePage, 5), buffers);
    m.belong(m.pages(shmemPage, 7), shared_);
    auto input = readings(m.groups);
    input.files = named.files;
    input.filesystems = named.filesystems;
    auto model = build(m, input);

    assert(model.measure(type(cachedType, "Btrfs metadata")) == pages(3));
    assert(model.measure(type(cachedType, "Block device buffers")) == pages(5));
    assert(model.measure(type(cachedType, "File data")) == pages(0));
    assert(model.measure(type(sharedType)) == pages(7));
    assert(model.measure(file(disk, "<metadata>")) == pages(3));
    assert(model.measure(file(disk, "<block device 8:2>")) == pages(5));
    assert(model.measure(file(disk, "<memfd>", "memfd:a [1:2]")) == pages(7));
    auto node = model.findNode(HierarchyId.type, cachedType, "Btrfs metadata");
    assert(model.hierarchies[HierarchyId.type].hints[node] == [HierarchyId.file]);
}

unittest // Resident coverage follows the assembled rows, excluding logical swap.
{
    import ncmu.kernel.superblocks : Superblock, SuperKind;

    auto named = Named.create();
    auto data = named.file(["folder", "small [1:4]"]);
    import ncmu.collect.filetree : deletedStillOpen;
    auto removed = named.files.tree.child(named.filesystem, Part(deletedStillOpen, Role.remainder));
    auto diskRoot = named.filesystem;
    named.filesystem = removed;
    auto deleted = named.file(["removed [1:5]"]);
    named.filesystem = diskRoot;
    auto metadata = named.file(["<metadata>"], FileClass.metadata);
    auto buffers = named.file(["<block device 8:2>"], FileClass.buffers);
    auto diskNode = named.filesystem;
    named.filesystem = named.files.tree.child(0, Part("internal", Role.ordinary, false));
    auto shmem = named.file(["<memfd>", "memfd:a [1:2]"]);
    named.filesystems.nodes = [diskNode, named.filesystem];
    Superblock internal;
    internal.kind = SuperKind.sharedMemory;
    named.filesystems.superblocks = [Superblock.init, internal];
    auto m = machine();
    m.belong(m.pages(filePage, 3), data);
    m.belong(m.pages(filePage, 1), deleted);
    m.belong(m.pages(filePage, 1), metadata);
    m.belong(m.pages(filePage, 2), buffers);
    m.belong(m.pages(shmemPage, 3), shmem);
    m.pages(shmemPage, 2);
    m.process(11, "holder");
    m.swapped(11, 4);
    m.mappings[$ - 1].name = "/memfd:a (deleted)";
    m.mappings[$ - 1].inode = 2;
    auto input = readings(m.groups);
    input.memory["SwapTotal"] = 4 * page;
    input.files = named.files;
    input.filesystems = named.filesystems;
    input.pruneBelow = 1024 * 1024;
    auto tables = m.join();
    scope(exit) tables.releasePages();
    tables.gaps = [Gap("A measured gap", 1)];
    auto pristine = input.files;
    input.files = pristine.dup;
    auto result = assemble(tables, input);
    enum expected = "Resident cached files and shared memory: 49152 bytes total, " ~
        "with a path: 12288 bytes (25.0%), identified without a path: 16384 bytes (33.3%), " ~
        "filesystem metadata: 12288 bytes (25.0%), <not identified>: 8192 bytes (16.7%)";
    assert(result.coverage == expected, result.coverage);
    assert(result.model.provenance == ["A measured gap: 1", expected]);
    assert(result.model.has(HierarchyId.file, disk, deletedStillOpen, "<1 smaller files>"));

    void omitted()
    {
        input.files = pristine.dup;
        auto limited = assemble(tables, input);
        assert(limited.coverage is null);
        assert(!limited.model.provenance.canFind(expected));
    }

    input.unnamedReason = "could not read kernel memory";
    omitted();
    input.unnamedReason = null;
    input.filesystems.lacksBtrfsTypes = true;
    omitted();
    input.filesystems.lacksBtrfsTypes = false;
    foreach (reason; ["Lists of filesystems that changed while they were read",
                      "Filesystems whose type could not be read",
                      "Btrfs filesystems whose metadata could not be told apart"])
    {
        input.filesystems.gaps = [Gap(reason, 1)];
        omitted();
    }
}

unittest // Small identified files and folders are summed; filesystems stay.
{
    auto named = Named.create();
    auto m = machine();
    void add(size_t count, string[] path...)
    {
        m.belong(m.pages(filePage, count), named.file(path.dup));
    }
    add(300, "big", "file");
    add(1, "big", "a");
    add(2, "big", "b");
    add(3, "tiny", "c");
    add(4, "tiny", "deep", "d");
    auto input = readings(m.groups);
    input.files = named.files;
    input.filesystems = named.filesystems;
    input.pruneBelow = 1024 * 1024;
    auto model = build(m, input);

    assert(model.measure(file(disk)) == pages(310));
    assert(model.measure(file(disk, "big", "file")) == pages(300));
    assert(model.measure(file(disk, "big", "<2 smaller files>")) == pages(3));
    assert(model.measure(file(disk, "<2 smaller files>")) == pages(7));
    assert(!model.has(HierarchyId.file, disk, "tiny"));

    input.pruneBelow = 0x7fff_ffff;
    model = build(m, input);
    assert(model.measure(file(disk, "<5 smaller files>")) == pages(310));
    assert(model.note(HierarchyId.file, disk) == "Device 8:1.");
}

unittest // A file that has references only is not counted among the smaller files.
{
    // In a folder that stays, and in one that is summed.
    foreach (big; [true, false])
    {
        auto m = machine();
        // The first position of frame 1 gets none of the 4096 bytes among 5000
        // references, and the lower PID represents.
        m.process(2, "two");
        m.process(1, "one");
        auto frame = m.pages(filePage, 1, 5000);
        m.map(2, frame, "/d/a", 5);
        m.map(1, frame, "/d/b", 6);
        if (big)
            m.map(1, m.pages(filePage, 300, 1), "/d/big", 7);
        auto input = readings(m.groups);
        input.pruneBelow = 1024 * 1024;
        auto model = build(m, input);
        auto path = big ? ["/", "d", "<1 smaller files>"] : ["/", "<1 smaller files>"];
        // What the other observed reference has of the page.
        assert(model.measure(file(path)) == [1L, page], format("%s", model.fileRows));
    }
}

unittest // Any bytes in names come through a saved model unchanged.
{
    // Escapes, line ends, bytes that are no UTF-8, bidirectional controls and
    // what the file format spells a byte with.
    enum hostile = "a\x1b]666;Z\x07\x1b[31337m\nb\r\t\xff\xfe\xc0c"
        ~ "\u202e\u2066\u2069\u200f\u061c\u2028%41%%FF\"\\";
    auto named = Named.create();
    auto identified = named.file(["d" ~ hostile, "f" ~ hostile]);
    auto m = machine();
    m.process(1, "one");
    m.belong(m.pages(filePage, 1), identified);
    m.map(1, m.pages(filePage, 2, 1), "/d" ~ hostile ~ "/m" ~ hostile, 9);
    auto input = readings(m.groups);
    input.files = named.files;
    input.filesystems = named.filesystems;
    input.filesystems.notes[named.filesystem] = "Mounted at " ~ hostile;
    auto model = build(m, input);

    auto path = deleteme ~ ".names.json.gz";
    auto output = File(path, "wb");
    scope(exit) remove(path);
    writeModel(model, output);
    auto loaded = loadModel(path);

    assert(loaded.hierarchies[HierarchyId.file] == model.hierarchies[HierarchyId.file]);
    assert(loaded.measure(file(disk, "d" ~ hostile, "f" ~ hostile)) == pages(1));
    assert(loaded.measure(file(disk, "d" ~ hostile, inodeName("m" ~ hostile, 9))) == pages(2));
    assert(loaded.note(HierarchyId.file, disk) == "Mounted at " ~ hostile);
}

/// Name the files of `image` for `input`, as the full scan does.
private void named(ref Readings input, ref KernelImage image, const ulong[] mappings)
{
    auto disk = image.disk();
    auto readers = new Reader!FakeFile[1];
    openOn(readers[0], &disk);
    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    auto pages = new long[mappings.length];
    pages[] = 1;
    input.files = new NamedFiles;
    input.filesystems = listFilesystems(readers[0], testLayout, image.symbols, input.mountinfo,
        input.files.tree);
    nameFiles(input.files, readers, testLayout, input.filesystems, mappings, pages, &run,
        (steps, remaining) {});
    assert(input.files.gaps.length == 0 && input.filesystems.gaps.length == 0);
}

/// The model as it comes back from a saved file.
private Model reopened(const Model model)
{
    auto path = deleteme ~ ".reopened.json.gz";
    auto output = File(path, "wb");
    scope(exit) remove(path);
    writeModel(model, output);
    return loadModel(path);
}

unittest // Large file names survive assembly, save/load and the first File view.
{
    import ncmu.ui.cells : initLocale;
    import ncmu.ui.render : Geometry, render;
    import ncmu.view.state : ViewState;
    import std.array : appender, replicate;

    auto m = machine();
    m.process(1, "one");
    auto named = Named.create();
    string[] names, prefixes;
    foreach (length; [65520, 65521, 70000, 350000])
    {
        auto prefix = format("file-%s-", length);
        auto start = prefix ~ "\xff\n\x1b%41-";
        auto name = start ~ "a".replicate(length - start.length);
        assert(name.length == length);
        names ~= name;
        prefixes ~= prefix ~ "%FF??%41-";
        m.belong(m.pages(filePage, 1), named.file([name]));
    }
    auto input = readings(m.groups);
    input.files = named.files;
    input.filesystems = named.filesystems;
    auto model = build(m, input);
    auto loaded = reopened(model);
    assert(loaded.capturedAt == model.capturedAt && loaded.provenance == model.provenance);
    assert(loaded.dimensions == model.dimensions && loaded.hierarchies == model.hierarchies);
    assert(loaded.blocks == model.blocks && loaded.processes == model.processes);
    assert(loaded.pidValues == model.pidValues && loaded.ram == model.ram);
    foreach (name; names)
        assert(loaded.measure(file(disk, name)) == pages(1));

    initLocale();
    auto geometry = Geometry(100, 40, true);
    auto state = ViewState(loaded);
    state.arrange(geometry.listHeight, geometry.nameWidth);
    assert(state.split(state.root(), HierarchyId.file, geometry.listHeight));
    auto rows = state.arrange(geometry.listHeight, geometry.nameWidth);
    auto frame = render(loaded, state, rows, geometry);
    string[] lines;
    foreach (y; geometry.firstRow .. geometry.footerY)
    {
        auto line = appender!string();
        foreach (x; geometry.nameX .. geometry.width)
        {
            auto glyph = frame.buffer.at(x, y).glyph;
            assert(glyph == 0 || (glyph >= 0x20 && (glyph < 0x7f || glyph > 0x9f)));
            line.put(glyph);
        }
        lines ~= line.data;
    }
    foreach (prefix; prefixes)
        assert(lines.canFind!(line => line.canFind(prefix) && line.canFind("…")), prefix);
}

unittest // A deep process lineage survives save/load and the Process view can open a page.
{
    import ncmu.ui.cells : initLocale;
    import ncmu.ui.render : Geometry, render;
    import ncmu.view.state : Navigate, ViewState;
    import std.algorithm : countUntil;

    enum depth = 8192;
    auto m = machine();
    // The ancestry of the first PID reaches through all the later PIDs.
    foreach (pid; 1 .. depth)
        m.process(pid, "x", pid + 1);
    m.process(depth, "x (123)");
    m.map(1, m.pages(anonymousPage, 2, 1));
    // Other top-level processes give the Process view a paging row.
    foreach (pid; depth + 1 .. depth + 33)
    {
        m.process(pid, "peer");
        m.map(pid, m.pages(anonymousPage, 1, 1));
    }
    auto model = build(m, readings(m.groups));
    auto loaded = reopened(model);
    auto tree = &loaded.hierarchies[HierarchyId.process];
    auto leaf = tree.names.countUntil("x (1)");
    assert(leaf > 0);
    auto node = cast(uint) leaf;
    foreach (pid; 1 .. depth)
    {
        assert(tree.names[node] == format("x (%s)", pid));
        node = tree.parents[node];
    }
    assert(tree.names[node] == format("x (123) (%s)", depth) && tree.parents[node] == 0);
    assert(loaded.processes[depth].program == "x (123)" && loaded.processes[123].program == "x");

    initLocale();
    auto geometry = Geometry(100, 24, true);
    auto state = ViewState(loaded);
    auto rows = state.arrange(geometry.listHeight, geometry.nameWidth);
    assert(render(loaded, state, rows, geometry).buffer.at(1, 0).glyph == 'n');

    assert(state.split(state.root(), HierarchyId.process, geometry.listHeight));
    rows = state.arrange(geometry.listHeight, geometry.nameWidth);
    auto root = state.root();
    assert(rows.canFind!(row => row.name == tree.names[node]));
    auto more = rows.countUntil!(row => row.node is null && row.parent is root);
    assert(more > 0);
    auto before = rows;
    state.navigate(Navigate.first, rows, geometry.listHeight);
    foreach (_; 0 .. more)
        state.navigate(Navigate.down, rows, geometry.listHeight);
    assert(state.selected == more);
    assert(state.navigate(Navigate.enter, rows, geometry.listHeight));
    rows = state.arrange(geometry.listHeight, geometry.nameWidth);
    auto revealed = rows[state.selected];
    assert(revealed.node !is null && revealed.name.startsWith("peer ("));
    assert(!before.canFind!(row => row.name == revealed.name));
    auto frame = render(loaded, state, rows, geometry);
    auto y = geometry.firstRow + state.selected - state.scroll;
    auto line = frame.buffer.cells[y * geometry.width .. (y + 1) * geometry.width];
    assert(line.map!(cell => cell.glyph).canFind(revealed.name.to!dstring));
}

/// The File rows of a model that have bytes, by their names.
private Bytes[immutable(string)[]] fileRows(const Model model)
{
    Bytes[immutable(string)[]] result;
    foreach (ref block; model.blocks)
        foreach (ref factor; block.factors)
        {
            auto h = &model.hierarchies[HierarchyId.file];
            if (!factor.dimensions.canFind(h.dimension))
                continue;
            foreach (row; 0 .. factor.fair.length)
            {
                auto names = model.namesOf(HierarchyId.file,
                    h.valueNode(factor.columns[h.dimension][row]));
                if (!names[0].startsWith("<"))
                    result.require(names.idup, [0L, 0L])[] +=
                        [factor.fair[row], factor.represented[row]][];
            }
            break;
        }
    return result;
}

unittest // A file and a directory named like its entry stay apart.
{
    immutable directory = inodeName("x", 5);
    // Named from the kernel's memory, by the maps names, and both.
    foreach (route; ["kernel", "maps", "both"])
    {
        auto image = KernelImage.create();
        auto fs = image.filesystem(8, 1, "disk", "ext4");
        auto x = image.inode(fs, 5);
        image.dentry(image.root(fs), "x", x);
        auto y = image.inode(fs, 6);
        image.dentry(image.dentry(image.root(fs), directory), "y", y);

        auto m = machine();
        m.process(1, "one");
        auto first = m.pages(filePage, 255, 1);
        auto second = m.pages(filePage, 256, 1);
        if (route != "kernel")
        {
            m.map(1, first, "/x", 5);
            m.map(1, second, "/" ~ directory ~ "/y", 6);
        }
        if (route != "maps")
        {
            // With both, half of each file has no identity.
            immutable both = route == "both";
            m.belong(both ? first[0 .. 128] : first, image.mapping(x));
            m.belong(both ? second[0 .. 128] : second, image.mapping(y));
        }
        auto input = readings(m.groups);
        named(input, image, route == "maps" ? null
            : [image.mapping(x), image.mapping(y)]);

        immutable xName = inodeName("x", 5), yName = inodeName("y", 6);
        auto whole = reopened(build(m, input));
        assert(whole.fileRows == [[disk, xName].idup: pages(255),
            [disk, directory ~ "/", yName].idup: pages(256)], format("%s: %s", route,
            whole.fileRows));

        input.pruneBelow = 1024 * 1024;
        named(input, image, route == "maps" ? null
            : [image.mapping(x), image.mapping(y)]);
        auto summed = reopened(build(m, input));
        assert(summed.fileRows == [[disk, "<1 smaller files>"].idup: pages(255),
            [disk, directory ~ "/", yName].idup: pages(256)], format("%s: %s", route,
            summed.fileRows));
    }
}

unittest // No name of the system is that of another object or of a made entry.
{
    static immutable string[] directories = ["<none>", "<metadata>", "<not identified>",
        "<1 smaller files>", "<deleted, still open>", "<subvolume 5>", "<memfd>",
        "f [2049:100]", "a%FF", "a\xff"];
    auto image = KernelImage.create();
    // Its label is also where another filesystem is mounted.
    auto fs = image.filesystem(8, 1, "ext4", "ext4");
    auto m = machine();
    m.process(1, "one");
    ulong[] mappings;
    Bytes[immutable(string)[]] expected;
    enum label = "/mnt (ext4)";
    auto file = image.inode(fs, 100);
    image.dentry(image.root(fs), "f", file);
    mappings ~= image.mapping(file);
    m.belong(m.pages(filePage, 1), mappings[$ - 1]);
    expected[[label, inodeName("f", 100)].idup] = pages(1);
    foreach (i, name; directories)
    {
        immutable ino = 200 + i;
        auto inside = image.inode(fs, ino);
        image.dentry(image.dentry(image.root(fs), name), "g", inside);
        mappings ~= image.mapping(inside);
        // One page is identified, and one only mapped by its name.
        auto identified = m.pages(filePage, 1, 1), mapped = m.pages(filePage, 1, 1);
        m.belong(identified, mappings[$ - 1]);
        m.map(1, identified ~ mapped, "/mnt/" ~ name ~ "/g", ino);
        // Which of them could be taken for another entry, and how they are told apart.
        immutable shown = name == "f [2049:100]" ? name ~ "/"
            : name == "a%FF" || name == "a\xff" ? name : "/" ~ name;
        expected[[label, shown, inodeName("g", ino)].idup] = pages(2);
    }
    // A file of a filesystem that is not listed, mounted at that text.
    m.map(1, m.pages(filePage, 4, 1), "/mnt (ext4)/f", 100, makeDevice(8, 33));
    expected[[label ~ " //2", format("f [%s:100]", makeDevice(8, 33))].idup] = pages(4);

    auto input = readings(m.groups);
    input.mountinfo = "1 0 8:1 / /mnt rw - ext4 /dev/sda1 rw\n" ~
        "2 0 8:33 / /mnt\\040(ext4) rw - ext4 /dev/sdc1 rw\n";
    named(input, image, mappings);
    auto model = build(m, input);
    foreach (saved; [model, reopened(model)])
        assert(saved.fileRows == expected, format("%s, expected %s", saved.fileRows, expected));
}

unittest // Rows that summing has made alike are one, with their references.
{
    auto named = Named.create();
    auto m = machine();
    m.process(1, "one");
    foreach (i; 0 .. 3)
    {
        auto file = named.file(["d", inodeName("f" ~ i.to!string, i + 1)]);
        auto frames = m.pages(filePage, 2, 1);
        m.map(1, frames, "/d/f" ~ i.to!string, i + 1);
        m.belong(frames, file);
    }
    auto input = readings(m.groups);
    input.files = named.files;
    input.filesystems = named.filesystems;
    input.pruneBelow = 1024 * 1024;
    size_t rows;
    long references;
    auto model = build(m, input, (ref const RowReferences row) {
        if (row.file.length && row.file[$ - 1] == "<3 smaller files>")
        {
            ++rows;
            references += row.refs;
        }
    });
    assert(rows == 1, format("%s rows", rows));
    assert(references == 6, format("%s references", references));
    assert(model.measure(.file(disk, "<3 smaller files>")) == pages(6));
}

unittest // SysV segments with one ID, as in two IPC namespaces, are two files.
{
    foreach (ino; [0, 32])
    {
        auto image = KernelImage.create();
        auto shm = image.filesystem(0, 1, "tmpfs", "tmpfs");
        image.sharedMemory(shm);
        ulong[] mappings;
        auto m = machine();
        foreach (size; [1, 2])
        {
            auto inode = image.inode(shm, ino, 0);
            image.detached(shm, "SYSV0000002a", inode);
            mappings ~= image.mapping(inode);
            m.belong(m.pages(shmemPage, size), mappings[$ - 1]);
        }
        auto input = readings(m.groups);
        named(input, image, mappings);
        immutable fs = "not mounted (tmpfs)";
        immutable name = format("SYSV0000002a [1:%s]", ino);
        auto whole = reopened(build(m, input));
        assert(whole.fileRows == [[fs, "<sysv>", name].idup: pages(1),
            [fs, "<sysv>", name ~ " //2"].idup: pages(2)], format("%s", whole.fileRows));

        input.pruneBelow = 1024 * 1024;
        named(input, image, mappings);
        auto summed = reopened(build(m, input));
        assert(summed.fileRows == [[fs, "<2 smaller files>"].idup: pages(3)],
            format("%s", summed.fileRows));
    }
}

unittest // A mapped page of a file that this process has no identified page of has its own node.
{
    auto image = KernelImage.create();
    auto fs = image.filesystem(8, 1, "disk", "ext4");
    auto inode = image.inode(fs, 9);
    image.dentry(image.root(fs), "f", inode);
    auto m = machine();
    m.process(1, "one");
    m.process(2, "two");
    auto identified = m.pages(filePage, 1, 1);
    m.belong(identified, image.mapping(inode));
    // Another process saw the file, through an entry that says the same.
    m.map(1, identified, "/f", 9);
    m.map(2, m.pages(filePage, 4, 1), "/f", 9);
    auto input = readings(m.groups);
    named(input, image, [image.mapping(inode)]);
    immutable name = inodeName("f", 9);
    auto model = reopened(build(m, input));
    assert(model.fileRows == [[disk, name].idup: pages(1),
        [disk, name ~ " //2"].idup: pages(4)], format("%s", model.fileRows));
}

unittest // An omitted maps name preserves process attribution and the other PID's name.
{
    auto image = KernelImage.create();
    auto fs = image.filesystem(8, 1, "disk", "ext4");
    auto inode = image.inode(fs, 9);
    image.dentry(image.root(fs), "known", inode);
    auto m = machine();
    m.process(1, "one");
    m.process(2, "two");
    auto identified = m.pages(filePage, 1, 1);
    m.belong(identified, image.mapping(inode));
    m.map(1, identified, "/prefix", 9, 0, true);
    m.map(1, m.pages(filePage, 2, 1), "/prefix", 10, 0, true);
    m.map(2, m.pages(filePage, 4, 1), "/<name not kept>/named", 10);
    auto input = readings(m.groups);
    named(input, image, [image.mapping(inode)]);
    auto model = reopened(build(m, input));
    assert(model.fileRows == [[disk, inodeName("known", 9)].idup: pages(1),
        [disk, "<name not kept>"].idup: pages(2),
        [disk, "/<name not kept>", inodeName("named", 10)].idup: pages(4)]);
    assert(model.measure(Under(HierarchyId.process, ["one (1)"])) == pages(3));
    assert(model.measure(Under(HierarchyId.process, ["two (2)"])) == pages(4));
}

unittest // An omitted name has its own row even below the normal threshold.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(filePage, 2, 1), "/prefix", 10, 0, true);
    m.map(1, m.pages(filePage, 4, 1), "/ordinary", 11);
    auto input = readings(m.groups);
    input.pruneBelow = 1024 * 1024;
    auto model = reopened(build(m, input));
    assert(model.measure(file("/", "<name not kept>")) == pages(2));
    assert(model.measure(file("/", "<1 smaller files>")) == pages(4));
}

unittest // Filesystems mounted over one another, known by maps alone, stay apart.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(filePage, 1, 1), "/stack/d/a", 5);
    m.map(1, m.pages(filePage, 2, 1), "/stack/d/b", 6, makeDevice(8, 33));
    auto input = readings(m.groups);
    input.mountinfo = "1 0 8:1 / /stack rw - ext4 /dev/sda1 rw\n" ~
        "2 1 8:33 / /stack rw - ext4 /dev/sdc1 rw\n";
    immutable a = inodeName("a", 5), b = format("b [%s:6]", makeDevice(8, 33));
    auto whole = reopened(build(m, input));
    assert(whole.fileRows == [["/stack", "d", a].idup: pages(1),
        ["/stack //2", "d", b].idup: pages(2)], format("%s", whole.fileRows));

    input.pruneBelow = 1024 * 1024;
    auto summed = reopened(build(m, input));
    assert(summed.fileRows == [["/stack", "<1 smaller files>"].idup: pages(1),
        ["/stack //2", "<1 smaller files>"].idup: pages(2)], format("%s", summed.fileRows));
}

unittest // A mapped file may be named by the root of its mount.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(filePage, 1, 1), "/", 9);
    auto input = readings(m.groups);
    input.mountinfo = "1 0 8:1 /@root / rw - btrfs /dev/sda1 rw\n";
    auto model = build(m, input);
    assert(model.fileRows == [["/", inodeName("<root>", 9)].idup: pages(1)],
        format("%s", model.fileRows));
}

unittest // A name from elsewhere that is a mount point here still names a file.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(filePage, 1, 1), "/srv", 9);
    auto input = readings(m.groups);
    input.mountinfo = "1 0 8:1 / /srv rw - ext4 /dev/sda1 rw\n";
    auto model = build(m, input);
    assert(model.fileRows == [["/srv", inodeName("srv", 9)].idup: pages(1)],
        format("%s", model.fileRows));
}

unittest // A SysV segment with the ID 0 is a file; memory with no device and inode is none.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(shmemPage, 3, 1), "/SYSV00000000 (deleted)", 0, makeDevice(0, 1));
    m.map(1, m.pages(anonymousPage, 2, 1), "[anon:x]");
    auto files = m.join().files;
    assert(files == [MappedFile(makeDevice(0, 1), 0, "/SYSV00000000 (deleted)")],
        format("%s", files));
    auto model = build(m, readings(m.groups));
    assert(model.measure(file("<device 0:1>", "<deleted, still open>",
        "/SYSV00000000 (deleted) [1:0]")) == pages(3));
}

unittest // Notes on what the kernel's memory could not tell are on the rows concerned.
{
    enum reason = "Cached files are not named, except by the processes that map them: why.";
    auto named = Named.create();
    auto known = named.file(["f"]);
    // The entry of a filesystem for what is not told apart.
    auto entry = named.files.tree.child(named.filesystem,
        Part("<not identified>", Role.remainder, true));
    named.filesystems.notes[entry] = untoldBtrfs;
    immutable unnamed = known + 64;
    named.files.byMapping.add(unnamed, NamedFile(entry, FileClass.data));
    auto m = machine();
    m.belong(m.pages(filePage, 1), known);
    m.belong(m.pages(filePage, 2), unnamed);
    m.pages(filePage, 4);
    foreach (told; [true, false])
    {
        auto input = readings(m.groups);
        input.files = named.files;
        input.filesystems = named.filesystems;
        input.filesystems.lacksBtrfsTypes = told;
        input.unnamedReason = told ? reason : null;
        auto built = build(m, input);
        foreach (model; [built, reopened(built)])
        {
            assert(model.note(HierarchyId.type, cachedType, "File data")
                == (told ? untoldBtrfs : null));
            assert(model.note(HierarchyId.type, cachedType, "<not identified>")
                == (told ? reason : null));
            assert(model.note(HierarchyId.file, "<not identified>") == (told ? reason : null));
            assert(model.note(HierarchyId.file, disk, "<not identified>") == untoldBtrfs);
        }
    }
}

/// The mount of a whole Btrfs filesystem and one of a subvolume of it.
private enum wholeMount = "1 0 0:30 / /longer rw - btrfs /dev/sda rw\n";
private enum subvolumeMount = "2 0 0:30 /subvol /z rw - btrfs /dev/sda rw\n";

unittest // Files of one inode number in two subvolumes stay apart, whichever is identified.
{
    foreach (mounts; [wholeMount ~ subvolumeMount, subvolumeMount ~ wholeMount])
        foreach (first; [true, false])
        {
            auto image = KernelImage.create();
            auto fs = image.filesystem(0, 30, "sda", "btrfs");
            auto whole = image.inode(fs, 257, 1, 5);
            image.dentry(image.root(fs), "f", whole);
            auto below = image.inode(fs, 257, 1, 256);
            image.dentry(image.dentry(image.root(fs), "subvol"), "f", below);
            image.btreeInode(fs, image.inode(fs, 1, 1, 5));
            immutable mapping = image.mapping(first ? whole : below);

            auto m = machine();
            m.process(1, "one");
            m.process(2, "two");
            auto one = m.pages(filePage, 1, 1), two = m.pages(filePage, 2, 1);
            m.map(1, one, "/longer/f", 257, makeDevice(0, 30));
            m.map(2, two, "/z/f", 257, makeDevice(0, 30));
            m.belong(first ? one : two, mapping);
            auto input = readings(m.groups);
            input.mountinfo = mounts;
            named(input, image, [mapping]);
            immutable fsName = "sda: /z (btrfs)";
            immutable name = format("f [%s:257]", makeDevice(0, 30));
            auto model = reopened(build(m, input));
            assert(model.fileRows == [[fsName, name].idup: pages(1),
                [fsName, "subvol", name].idup: pages(2)], format("%s %s: %s", mounts, first,
                model.fileRows));
        }
}

unittest // Files that maps describes alike are apart where one of them is identified.
{
    // As a container on a snapshot of the host's subvolume has them.
    auto image = KernelImage.create();
    auto fs = image.filesystem(8, 1, "disk", "ext4");
    auto inode = image.inode(fs, 9);
    image.dentry(image.root(fs), "f", inode);
    auto m = machine();
    m.process(1, "one");
    m.process(2, "two");
    auto one = m.pages(filePage, 1, 1), two = m.pages(filePage, 2, 1);
    m.map(1, one, "/f", 9);
    m.map(2, two, "/f", 9);
    m.belong(one, image.mapping(inode));
    auto input = readings(m.groups);
    named(input, image, [image.mapping(inode)]);
    immutable name = inodeName("f", 9);
    auto model = reopened(build(m, input));
    assert(model.fileRows == [[disk, name].idup: pages(1),
        [disk, name ~ " //2"].idup: pages(2)], format("%s", model.fileRows));
}

unittest // Pages of an entry through a bind mount join the file that the entry is seen to be of.
{
    auto image = KernelImage.create();
    auto fs = image.filesystem(8, 1, "disk", "ext4");
    auto inode = image.inode(fs, 9);
    image.dentry(image.dentry(image.dentry(image.root(fs), "data"), "dir"), "f", inode);
    auto m = machine();
    m.process(1, "one");
    auto identified = m.pages(filePage, 1, 1), leftover = m.pages(filePage, 2, 1);
    m.map(1, identified ~ leftover, "/bind/f", 9);
    m.belong(identified, image.mapping(inode));
    auto input = readings(m.groups);
    input.mountinfo ~= "2 1 8:1 /data/dir /bind rw - ext4 /dev/sda1 rw\n";
    named(input, image, [image.mapping(inode)]);
    auto model = reopened(build(m, input));
    assert(model.fileRows == [[disk, "data", "dir", inodeName("f", 9)].idup: pages(3)],
        format("%s", model.fileRows));
}

unittest // SysV segments with one ID each keep the pages that have no identity.
{
    auto image = KernelImage.create();
    auto shm = image.filesystem(0, 1, "tmpfs", "tmpfs");
    image.sharedMemory(shm);
    ulong[] mappings;
    auto m = machine();
    foreach (pid; [1, 2])
    {
        auto inode = image.inode(shm, 32, 0);
        image.detached(shm, "SYSV0000002a", inode);
        mappings ~= image.mapping(inode);
        m.process(pid, "one");
        auto identified = m.pages(shmemPage, pid, 1), leftover = m.pages(shmemPage, pid, 1);
        m.map(pid, identified ~ leftover, "/SYSV0000002a (deleted)", 32, makeDevice(0, 1));
        m.belong(identified, mappings[$ - 1]);
    }
    auto input = readings(m.groups);
    named(input, image, mappings);
    immutable fs = "not mounted (tmpfs)", name = "SYSV0000002a [1:32]";
    auto model = reopened(build(m, input));
    assert(model.fileRows == [[fs, "<sysv>", name].idup: pages(2),
        [fs, "<sysv>", name ~ " //2"].idup: pages(4)], format("%s", model.fileRows));

    // Without kernel memory, maps says the same of both.
    input.files = new NamedFiles;
    input.filesystems = Filesystems.init;
    foreach (ref frame; m.frames)
        frame.mapping = 0;
    model = build(m, input);
    assert(model.measure(file("<device 0:1>", "<deleted, still open>",
        "/SYSV0000002a (deleted) [1:32]")) == pages(6));
}

unittest // Each object at an address that was not named has a node of its own.
{
    auto image = KernelImage.create();
    auto fs = image.filesystem(8, 1, "disk", "ext4");
    ulong[] inodes;
    foreach (i; 0 .. 3)
    {
        inodes ~= image.inode(fs, 9);
        image.dentry(image.root(fs), "f", inodes[$ - 1]);
    }
    auto m = machine();
    m.process(1, "one");
    ulong[] all;
    foreach (i, inode; inodes)
    {
        auto frames = m.pages(filePage, 1 << i, 1);
        m.belong(frames, image.mapping(inode));
        all ~= frames;
    }
    m.map(1, all, "/f", 9);
    auto input = readings(m.groups);
    // Only the first of them was named.
    named(input, image, [image.mapping(inodes[0])]);
    immutable name = inodeName("f", 9);
    auto model = reopened(build(m, input));
    Bytes[] apart;
    foreach (path; [[disk, name], [disk, name ~ " //2"], [disk, name ~ " //3"]])
        apart ~= model.measure(file(path.dup));
    assert(apart[0] == pages(1), format("%s", model.fileRows));
    assert(apart[1 .. $] == [pages(2), pages(4)] || apart[1 .. $] == [pages(4), pages(2)],
        format("%s", model.fileRows));
}

unittest // Additional unnamed addresses consume the remaining maps name bytes.
{
    import std.array : replicate;

    auto image = KernelImage.create();
    auto fs = image.filesystem(8, 1, "disk", "ext4");
    auto m = machine();
    m.process(1, "one");
    ulong[] all;
    foreach (i; 0 .. 10)
    {
        auto frames = m.pages(filePage, 1, 1);
        auto inode = image.inode(fs, 9);
        m.belong(frames, image.mapping(inode));
        all ~= frames;
    }
    auto raw = "/" ~ "a".replicate(350_000) ~ " (deleted)";
    m.map(1, all, raw, 9);
    auto input = readings(m.groups);
    input.mappingNameBytes = raw.length;
    input.omittedMappingNames = 1;
    auto result = assemble(m.join(), input);
    auto label = inodeName(raw, 9);
    assert(result.model.measure(file("/", "<deleted, still open>", label)) == pages(1));
    assert(result.model.measure(file("/", "<deleted, still open>", label ~ " //2")) == pages(1));
    assert(result.model.measure(file("/", "<name not kept>")) == pages(8));
    assert(result.gaps.canFind(Gap("Mapping names beyond the scan's text allowance", 9)));
    auto total = input.zones.present;
    assert(result.model.blocks.map!(block => block.totals[0]).sum == total);
    assert(result.model.blocks.map!(block => block.totals[1]).sum == total);
}

unittest // The first spelling survives a longer bind-mount translation.
{
    auto image = KernelImage.create();
    auto fs = image.filesystem(8, 1, "disk", "ext4");
    auto m = machine();
    m.process(1, "one");
    ulong[] all;
    foreach (i; 0 .. 2)
    {
        auto frames = m.pages(filePage, 1, 1);
        m.belong(frames, image.mapping(image.inode(fs, 9)));
        all ~= frames;
    }
    m.map(1, all, "/b/f", 9);
    auto input = readings(m.groups);
    input.mountinfo = "2 0 8:1 /longer-root /b rw - ext4 /dev/sda1 rw\n";
    input.mappingNameBytes = 0;
    auto result = assemble(m.join(), input);
    assert(result.model.measure(file("/b", "longer-root", inodeName("f", 9))) == pages(1),
        format("%s", result.model.fileRows));
    assert(result.model.measure(file("/b", "<name not kept>")) == pages(1));
    assert(result.gaps.canFind(Gap("Mapping names beyond the scan's text allowance", 1)));
}

unittest // An identified page of a file with other numbers says nothing of a maps entry.
{
    // The other file has another inode number, or is on another device.
    foreach (otherDevice; [false, true])
    {
        auto image = KernelImage.create();
        auto fs = image.filesystem(8, 1, "disk", "ext4");
        auto second = image.filesystem(8, 17, "sdc", "ext4");
        auto other = image.inode(otherDevice ? second : fs, otherDevice ? 9 : 5);
        image.dentry(image.root(otherDevice ? second : fs), "x", other);
        auto m = machine();
        m.process(1, "one");
        auto stale = m.pages(filePage, 1, 1), rest = m.pages(filePage, 2, 1);
        m.map(1, stale ~ rest, "/drv", 9);
        m.belong(stale, image.mapping(other));
        auto input = readings(m.groups);
        named(input, image, [image.mapping(other)]);
        auto model = reopened(build(m, input));
        immutable otherFs = otherDevice ? "sdc: not mounted (ext4)" : disk;
        immutable otherName = format("x [%s:%s]", makeDevice(8, otherDevice ? 17 : 1),
            otherDevice ? 9 : 5);
        assert(model.fileRows == [[otherFs, otherName].idup: pages(1),
            [disk, inodeName("drv", 9)].idup: pages(2)], format("%s", model.fileRows));
    }
}

unittest // A page of an entry that is seen to be of two files joins neither.
{
    auto image = KernelImage.create();
    auto fs = image.filesystem(8, 1, "disk", "ext4");
    ulong[] mappings;
    auto m = machine();
    m.process(1, "one");
    ulong[] all;
    foreach (i; 0 .. 2)
    {
        auto inode = image.inode(fs, 9);
        image.dentry(image.root(fs), "f", inode);
        mappings ~= image.mapping(inode);
        auto frames = m.pages(filePage, 1 << i, 1);
        m.belong(frames, mappings[$ - 1]);
        all ~= frames;
    }
    m.map(1, all ~ m.pages(filePage, 4, 1), "/f", 9);
    auto input = readings(m.groups);
    named(input, image, mappings);
    immutable name = inodeName("f", 9);
    auto model = reopened(build(m, input));
    assert(model.fileRows == [[disk, name].idup: pages(1),
        [disk, name ~ " //2"].idup: pages(2), [disk, name ~ " //3"].idup: pages(4)],
        format("%s", model.fileRows));
}

unittest // Two identified files without a path are two files, though one entry holds both.
{
    auto named = Named.create();
    auto first = named.unplaced(9), second = named.unplaced(9);
    auto m = machine();
    m.process(1, "one");
    auto a = m.pages(filePage, 1, 1), b = m.pages(filePage, 2, 1);
    m.belong(a, first);
    m.belong(b, second);
    m.map(1, a ~ b ~ m.pages(filePage, 4, 1), "/f", 9);
    auto input = readings(m.groups);
    input.files = named.files;
    input.filesystems = named.filesystems;
    auto model = build(m, input);
    assert(model.fileRows == [[disk, "<not identified>"].idup: pages(3),
        [disk, inodeName("f", 9)].idup: pages(4)], format("%s", model.fileRows));
}

unittest // A cached page without identity or observed mapper is not identified, not unknown.
{
    // The word of the file cannot be read, or leads to what was not named.
    foreach (word; [0, kernelAddress])
    {
        auto m = machine();
        m.process(1, "one");
        auto seen = m.pages(filePage, 3, 3), unseen = m.pages(filePage, 2, 3);
        m.belong(seen ~ unseen, word);
        m.map(1, seen, "/f", 9);
        auto model = build(m, readings(m.groups));

        assert(model.measure(file("<unknown>")) == pages(0));
        // Of the five pages, one process took a third of three.
        auto unknown = model.measure(type(cachedType), owner("<unknown>"));
        assert(unknown[0] > 3 * page && unknown[0] < 5 * page, format("%s", unknown));
        assert(model.measure(type(cachedType), owner("<unknown>"), file("<not identified>"))
            == unknown);
        assert(model.measure(type(cachedType), file("<not identified>")) == unknown);
    }
}

unittest // Without kernel memory, layers of an overlay that reuse an inode number stay apart.
{
    auto m = machine();
    m.process(1, "one");
    m.process(2, "two");
    m.map(1, m.pages(filePage, 1, 1), "/o/a", 5, makeDevice(0, 50));
    m.map(2, m.pages(filePage, 2, 1), "/o/b", 5, makeDevice(0, 50));
    auto input = readings(m.groups);
    input.mountinfo ~= "2 1 0:50 / /o rw - overlay overlay rw\n";
    auto model = reopened(build(m, input));
    assert(model.fileRows == [["/o", format("a [%s:5]", makeDevice(0, 50))].idup: pages(1),
        ["/o", format("b [%s:5]", makeDevice(0, 50))].idup: pages(2)],
        format("%s", model.fileRows));
}

unittest // Without kernel memory, a file under two names has an entry for each.
{
    // Btrfs, where these can also be two files of one number, is no exception.
    foreach (type; ["ext4", "btrfs"])
    {
        auto m = machine();
        m.process(1, "one");
        m.map(1, m.pages(filePage, 1, 1), "/d/a", 5);
        m.map(1, m.pages(filePage, 2, 1), "/d/b", 5);
        auto input = readings(m.groups);
        input.mountinfo = "1 0 8:1 / / rw - " ~ type ~ " /dev/sda1 rw\n";
        auto model = build(m, input);
        assert(model.fileRows == [["/", "d", inodeName("a", 5)].idup: pages(1),
            ["/", "d", inodeName("b", 5)].idup: pages(2)], format("%s", model.fileRows));
    }
}

unittest // Without kernel memory, one file through two mounts is one entry, at its own path.
{
    auto m = machine();
    m.process(1, "one");
    m.process(2, "two");
    m.map(1, m.pages(filePage, 1, 1), "/data/dir/f", 5);
    m.map(2, m.pages(filePage, 2, 1), "/bind/f", 5);
    auto input = readings(m.groups);
    input.mountinfo ~= "2 1 8:1 /data/dir /bind rw - ext4 /dev/sda1 rw\n";
    auto model = build(m, input);
    assert(model.fileRows == [["/", "data", "dir", inodeName("f", 5)].idup: pages(3)],
        format("%s", model.fileRows));
}

unittest // Without kernel memory, two Btrfs filesystems of one source text have a root each.
{
    auto m = machine();
    m.process(1, "one");
    m.map(1, m.pages(filePage, 1, 1), "/a/f", 257, makeDevice(0, 30));
    m.map(1, m.pages(filePage, 2, 1), "/b/g", 257, makeDevice(0, 40));
    auto input = readings(m.groups);
    input.mountinfo = "1 0 0:30 / /a rw - btrfs /dev/x rw\n" ~
        "2 0 0:40 / /b rw - btrfs /dev/x rw\n";
    auto model = build(m, input);
    assert(model.fileRows == [["/a", format("f [%s:257]", makeDevice(0, 30))].idup: pages(1),
        ["/b", format("g [%s:257]", makeDevice(0, 40))].idup: pages(2)],
        format("%s", model.fileRows));
}

/// The bytes of each entry of the File hierarchy that holds cached files, the
/// numbers that tell equal names apart left off, in order.
private string[] entries(const Bytes[immutable(string)[]] rows)
{
    string[] result;
    foreach (names, bytes; rows)
    {
        auto path = names.map!(name => name.byCodeUnit.stripNumber).array;
        result ~= format("%-(%s|%) %s", path, bytes);
    }
    sort(result);
    return result;
}

private string stripNumber(R)(R name)
{
    auto text = name.source;
    auto at = text.lastIndexOf(" //");
    return at < 0 ? text : text[0 .. at];
}

unittest // Random machines against the rule, applied a row at a time.
{
    // Entry names, and where they are on the filesystem that holds them.
    static immutable string[2][] names = [["/a", "a"], ["/b", "b"], ["/data/a", "data|a"],
        ["/bind/a", "data|a"], ["/a (deleted)", "<deleted, still open>|/a (deleted)"]];
    bool[string] seen;
    foreach (seed; 1 .. 301)
    {
        auto random = Random(seed);
        auto named = Named.create();
        immutable shared_ = disk ~ "|<not identified>";
        ulong[] mappings;
        string[ulong] paths;
        foreach (i; 0 .. uniform(1, 5, random))
        {
            immutable ino = uniform(5, 7, random);
            if (uniform(0, 3, random) == 0)
            {
                mappings ~= named.unplaced(ino);
                paths[mappings[$ - 1]] = shared_;
                continue;
            }
            auto name = inodeName(["a", "b"].choice(random), ino);
            mappings ~= named.file([name], FileClass.data, ino);
            paths[mappings[$ - 1]] = disk ~ "|" ~ name;
        }
        // Two addresses that were not named, and no address at all.
        auto words = mappings ~ [kernelAddress - 64, kernelAddress - 128, 0, 0, 0];

        auto m = machine();
        immutable processes = uniform(1, 4, random);
        foreach (pid; 1 .. processes + 1)
            m.process(pid, "one");
        ulong[] frames;
        foreach (i; 0 .. uniform(1, 12, random))
        {
            auto added = m.pages(filePage, uniform(1, 3, random), uniform(1, 4, random));
            m.belong(added, words.choice(random));
            frames ~= added;
        }
        foreach (i; 0 .. uniform(1, 6, random))
        {
            ulong[] mapped;
            foreach (frame; frames)
                if (uniform(0, 3, random) == 0)
                    mapped ~= frame;
            m.map(uniform(1, processes + 1, random), mapped, names.choice(random)[0],
                uniform(5, 7, random), [makeDevice(8, 1), makeDevice(8, 33)].choice(random));
        }
        auto input = readings(m.groups);
        input.mountinfo ~= "2 1 8:1 /data /bind rw - ext4 /dev/sda1 rw\n";
        input.files = named.files;
        input.filesystems = named.filesystems;
        auto tables = m.join();

        Bytes[string] objects;
        string[string] objectPaths;
        // The entry of a file: its own, or the one of all without a path.
        string entryOf(ulong mapping)
        {
            return paths[mapping] == shared_ ? "shared" : format("file %s", mapping);
        }
        void count(string object_, string path, Amount amount)
        {
            objectPaths[object_] = path;
            objects.require(object_, [0L, 0L])[] += [amount.fair, amount.represented][];
        }
        long total;
        foreach (ref row; tables.pages)
        {
            if (row.key.kind != PageKind.cached)
                continue;
            total += row.amount.fair;
            immutable who = row.key.who, word = row.key.identity;
            if (auto path = word in paths)
            {
                count(entryOf(word), *path, row.amount);
                continue;
            }
            immutable index = who < unknownOwner ? tables.attributions[who].file : noFile;
            if (index == noFile)
            {
                seen["not identified"] = true;
                count("none", "<not identified>", row.amount);
                continue;
            }
            auto entry = tables.files[index];
            // The files that this process, by this entry, is seen to have.
            bool[ulong] fitting;
            bool misfit;
            foreach (ref other; tables.pages)
                if (other.key.who == who && other.key.identity in paths)
                {
                    auto file = input.files.byMapping[other.key.identity];
                    if (file.device == entry.device && file.inode == entry.inode)
                        fitting[other.key.identity] = true;
                    else
                        misfit = true;
                }
            if (misfit)
                seen["an identified file of other numbers"] = true;
            if (fitting.length > 1)
            {
                seen["undecided"] = true;
                if (fitting.keys.all!(mapping => paths[mapping] == shared_))
                    seen["undecided between files of one entry"] = true;
            }
            if (!word && fitting.length == 1)
            {
                seen["joined"] = true;
                count(entryOf(fitting.keys[0]), paths[fitting.keys[0]], row.amount);
                continue;
            }
            seen[word ? "unnamed address" : "own"] = true;
            string place = entry.name;
            foreach (name; names)
                if (name[0] == entry.name)
                    place = name[1];
            // On a device without a mount the name stays as it is.
            immutable listed = entry.device == makeDevice(8, 1);
            if (!listed && entry.name == "/bind/a")
                place = "bind|a";
            immutable root = listed ? disk
                : format("<device %s:%s>", deviceMajor(entry.device), deviceMinor(entry.device));
            auto path = format("%s|%s [%s:%s]", root, place, entry.device, entry.inode);
            count(format("entry %s %s %s", word, path, entry.inode), path, row.amount);
        }
        string[] expected;
        foreach (object_, bytes; objects)
            expected ~= format("%s %s", objectPaths[object_], bytes);
        sort(expected);

        auto model = build(m, input);
        Bytes[immutable(string)[]] rows;
        long found;
        foreach (node; 1 .. model.hierarchies[HierarchyId.file].names.length)
        {
            auto path = model.namesOf(HierarchyId.file, cast(uint) node);
            auto bytes = model.measure(file(path.dup));
            // Entries without any below them.
            if (model.hierarchies[HierarchyId.file].parents.canFind(node)
                    || path[0] == "<none>" || path[0] == "<unknown>" || bytes == pages(0))
                continue;
            rows[path.idup] = bytes;
            found += bytes[0];
        }
        assert(found == total, format("seed %s: %s of %s bytes", seed, found, total));
        assert(rows.entries == expected, format("seed %s: %s, expected %s", seed,
            rows.entries, expected));
    }
    foreach (wanted; ["not identified", "an identified file of other numbers", "undecided",
            "undecided between files of one entry", "joined", "unnamed address", "own"])
        assert(wanted in seen, "The generator never produced: " ~ wanted);
}

/// Object caches of one object size on a `disk` with folders, and on a second
/// filesystem.
private struct Cached
{
    enum objectSize = page / 4;

    Named named;
    Machine machine;
    uint[string] folders;
    SlabCache[] slabs;
    FolderObjects[][string] objects;
    long pruneBelow;

    static Cached create(string[] order = ["a", "b", "c"])
    {
        Cached result;
        result.named = Named.create();
        result.machine = .machine();
        result.folders["other"] = result.named.files.tree.child(0,
            Part("other", Role.ordinary, false));
        foreach (path; order)
            result.folder(path);
        return result;
    }

    /// The node of a folder on `disk`, by its path below it.
    uint folder(string path)
    {
        auto node = named.filesystem;
        foreach (name; path.splitter('/'))
            node = named.files.tree.child(node, Part(name, Role.ordinary, false));
        return folders[path] = node;
    }

    void cache(string name, long pages)
    {
        slabs ~= SlabCache(name, pages * page, objectSize);
    }

    /// As many objects of a cache as fill `pages` pages, in a folder.
    void put(string name, string path, long pages)
    {
        auto node = path == "disk" ? named.filesystem : folders[path];
        objects.require(name) ~= FolderObjects(node, pages * page / objectSize);
    }

    Readings input(long slabPages)
    {
        auto result = readings(machine.groups);
        result.memory["Slab"] = slabPages * page;
        result.slabs = slabs;
        result.files = named.files;
        result.filesystems = named.filesystems;
        result.objects = objects;
        result.pruneBelow = pruneBelow;
        return result;
    }
}

private enum slabType = "Object caches (slab)";

/// The rows of the slab's type/file factor: what each holds and what was taken
/// off it, in pages, by cache and File path.
private long[][string] slabRows(const Model model)
{
    long[][string] result;
    foreach (ref block; model.blocks)
    {
        if (block.source != "Slab")
            continue;
        assert(block.totals[0] == block.totals[1]);
        auto factor = &block.factors[1];
        assert(factor.dimensions == [DimensionId.type, DimensionId.file]);
        foreach (row; 0 .. factor.fair.length)
        {
            assert(factor.fair[row] == factor.represented[row]);
            auto cache = model.namesOf(HierarchyId.type, factor.columns[DimensionId.type][row]);
            auto path = model.namesOf(HierarchyId.file, factor.columns[DimensionId.file][row]);
            immutable reduced = factor.reduced.length ? factor.reduced[row] : 0;
            assert(factor.fair[row] % page == 0 && reduced % page == 0);
            result[format("%s: %-(%s|%)", cache[$ - 1], path)] =
                [factor.fair[row] / page, reduced / page];
        }
    }
    return result;
}

private enum disked = disk ~ "|";

unittest // Objects below, equal to and above their cache divide its row among their folders.
{
    auto c = Cached.create();
    c.cache("below", 4);
    c.cache("equal", 2);
    c.cache("over", 2);
    c.cache("unwalked", 3);
    c.cache("unreached", 1);
    c.put("below", "a", 1);
    c.put("below", "b", 1);
    c.put("equal", "a", 2);
    c.put("over", "a", 3);
    c.put("over", "b", 1);
    c.objects["unreached"] = null;
    auto model = build(c.machine, c.input(12));

    assert(model.measure(type("Kernel", slabType)) == pages(12));
    assert(model.slabRows == [
        "below: " ~ disked ~ "a": [1L, 0],
        "below: " ~ disked ~ "b": [1L, 0],
        "below: <not identified>": [2L, 0],
        "equal: " ~ disked ~ "a": [2L, 0],
        "over: " ~ disked ~ "a": [1L, 2],
        "over: " ~ disked ~ "b": [1L, 0],
        "unwalked: <none>": [3L, 0],
        "unreached: <not identified>": [1L, 0],
    ], format("%s", model.slabRows));
    assert(model.measure(file(disk, "a")) == pages(4));
    assert(model.measure(file("<not identified>")) == pages(3));
    checkRandomWalks(model, 3, 300);

    // A walked cache continues by File.
    auto hints = &model.hierarchies[HierarchyId.type].hints;
    foreach (name; ["below", "equal", "over", "unreached"])
        assert((*hints)[model.findNode(HierarchyId.type, "Kernel", slabType, name)] ==
            [HierarchyId.file], name);
    assert(model.findNode(HierarchyId.type, "Kernel", slabType, "unwalked") !in *hints);
}

unittest // An excess larger than the largest row continues with the next.
{
    auto c = Cached.create();
    c.cache("over", 1);
    c.put("over", "a", 3);
    c.put("over", "b", 2);
    auto model = build(c.machine, c.input(1));
    assert(model.slabRows == ["over: " ~ disked ~ "a": [0L, 3], "over: " ~ disked ~ "b": [1L, 1]],
        format("%s", model.slabRows));
}

unittest // Equal rows are lowered in the order of their paths, whatever order they come in.
{
    import std.algorithm : permutations;

    // By their own names alone they would be in another order.
    static immutable paths = ["a/z", "b/a", "c/m"];
    foreach (nodes; paths.dup.permutations)
        foreach (objects; paths.dup.permutations)
        {
            auto c = Cached.create(nodes.array);
            c.cache("over", 1);
            foreach (path; objects)
                c.put("over", path, 1);
            auto model = build(c.machine, c.input(1));
            assert(model.slabRows == ["over: " ~ disked ~ "a|z": [0L, 1],
                "over: " ~ disked ~ "b|a": [0L, 1], "over: " ~ disked ~ "c|m": [1L, 0]],
                format("%s", model.slabRows));
        }
}

unittest // Filesystems share a cache, and a folder has its cached files and objects in one entry.
{
    auto c = Cached.create();
    c.cache("shared", 4);
    c.put("shared", "a", 1);
    c.put("shared", "other", 2);
    auto mapping = c.named.file(["a", "f"]);
    c.machine.process(1, "one");
    auto cached = c.machine.pages(filePage, 1, 1);
    c.machine.map(1, cached, "/a/f", 5);
    c.machine.belong(cached, mapping);
    auto model = build(c.machine, c.input(4));

    assert(model.slabRows == ["shared: " ~ disked ~ "a": [1L, 0], "shared: other": [2L, 0],
        "shared: <not identified>": [1L, 0]], format("%s", model.slabRows));
    assert(model.measure(file(disk, "a")) == pages(2));
    assert(model.fileNodes == [disk, disked ~ "a", disked ~ "a|f", "other"],
        format("%s", model.fileNodes));
}

unittest // Objects of caches without an object size add no bytes, and are counted.
{
    auto c = Cached.create();
    c.cache("listed", 2);
    c.slabs ~= SlabCache("sizeless", page, 0);
    c.slabs ~= SlabCache("sizeless-empty", page, 0);
    c.put("listed", "a", 1);
    c.objects["sizeless-empty"] = null;
    c.objects["missing"] = [FolderObjects(c.folders["b"], 5)];
    c.objects["sizeless"] = [FolderObjects(c.folders["b"], 4), FolderObjects(c.folders["c"], 3)];
    auto result = assemble(c.machine.join(), c.input(4));

    enum reason = "Kernel objects of caches that have no listed object size";
    assert(result.gaps.canFind(Gap(reason, 12)), format("%s", result.gaps));
    assert(result.model.provenance.canFind(reason ~ ": 12"));
    assert(result.model.slabRows == ["listed: " ~ disked ~ "a": [1L, 0],
        "listed: <not identified>": [1L, 0], "sizeless: <not identified>": [1L, 0],
        "sizeless-empty: <not identified>": [1L, 0]], format("%s", result.model.slabRows));
    assert(result.model.fileNodes == [disk, disked ~ "a"], format("%s", result.model.fileNodes));
}

unittest // A cache of the name of the rest has the room of both.
{
    auto c = Cached.create();
    c.cache("<unknown>", 1);
    c.put("<unknown>", "a", 1);
    auto model = build(c.machine, c.input(3));
    assert(model.slabRows == ["<unknown>: " ~ disked ~ "a": [1L, 0],
        "<unknown>: <not identified>": [2L, 0]], format("%s", model.slabRows));
}

unittest // A cache capped by meminfo's Slab has that much room.
{
    auto c = Cached.create();
    c.cache("large", 8);
    c.cache("small", 2);
    c.put("large", "a", 8);
    c.put("small", "a", 1);
    auto model = build(c.machine, c.input(5));
    assert(model.slabRows == ["large: " ~ disked ~ "a": [4L, 4], "small: " ~ disked ~ "a": [1L, 0]],
        format("%s", model.slabRows));
}

unittest // Small folders are summed before the excess is taken off the rows.
{
    auto c = Cached.create();
    foreach (path; ["d", "e", "f", "kept"])
        c.folder(path);
    c.pruneBelow = 3 * page;
    c.cache("over", 6);
    foreach (path; ["d", "e", "f"])
        c.put("over", path, 2);
    c.put("over", "kept", 4);
    auto model = build(c.machine, c.input(6));
    // The three folders below the threshold are on the filesystem, whose row
    // is then the largest.
    assert(model.slabRows == ["over: " ~ disk: [2L, 4], "over: " ~ disked ~ "kept": [4L, 0]],
        format("%s", model.slabRows));
}

unittest // A block lowered to nothing stays, with its rows in RAM.
{
    // meminfo's Slab is 0, or the fit leaves it nothing of the memory there is.
    foreach (fitted; [false, true])
    {
        auto c = Cached.create();
        c.cache("dentry", 1);
        c.put("dentry", "a", 1);
        c.machine.process(1, "one");
        c.machine.swapped(1, 1);
        if (fitted)
            c.machine.pages(freePage, 1);
        auto input = c.input(fitted ? 1 : 0);
        input.memory["SwapTotal"] = page;
        if (fitted)
        {
            input.memory["MemTotal"] = page;
            input.zones.present = (reservedPages + 1) * page;
        }
        auto model = build(c.machine, input);

        assert(model.slabRows == ["dentry: " ~ disked ~ "a": [0L, 1]],
            format("%s", model.slabRows));
        auto block = model.blocks.find!(b => b.source == "Slab").front;
        assert(block.totals == [0L, 0L]);
        checkRandomWalks(model, 5, 300);

        auto engine = new Engine(model);
        Node child(Node node, HierarchyId hierarchy, string name)
        {
            return engine.children(node, hierarchy).order[0].find!(c => c.name == name).front;
        }
        auto ram = child(engine.root(), HierarchyId.location, "RAM (physical)");
        auto swap = child(engine.root(), HierarchyId.location, "Swap (logical size)");
        assert(engine.children(ram, HierarchyId.file).mark.reductions.length == 1);
        assert(!engine.children(swap, HierarchyId.file).mark && !swap.reductions.length);
    }
}

unittest // A count whose size does not fit fails the scan.
{
    auto c = Cached.create();
    c.cache("huge", 1);
    c.objects["huge"] = [FolderObjects(c.folders["a"], long.max / 2)];
    assert(collectExceptionMsg(assemble(c.machine.join(), c.input(1))) ==
        "The memory figures add up to more than fits in 64 bits");
}

// Where services are not told apart.

private enum noService = "<service not identified>";

/// `input` as the full scan fills it where services cannot be told apart.
private Readings withoutServices(Readings input)
{
    input.groups = oneGroup();
    input.servicesReason = servicesNotIdentified("the system uses cgroup v1");
    return input;
}

/// The bytes of every node of a hierarchy, by path.
private Bytes[string] sums(const Model model, HierarchyId id)
{
    Bytes[string] result;
    foreach (node; 1 .. model.hierarchies[id].names.length)
    {
        auto path = model.namesOf(id, cast(uint) node);
        auto bytes = model.measure(Under(id, path));
        if (bytes != [0L, 0L])
            result[format("%-(%s|%)", path)] = bytes;
    }
    return result;
}

/// Every dimension but Unit has the same sums in both.
private void assertSameButUnit(const Model told, const Model untold, string context = null)
{
    with (HierarchyId)
        foreach (id; [type, location, process, program, file, state])
            assert(sums(told, id) == sums(untold, id), format("%s %s: %s, without services %s",
                context, id, sums(told, id), sums(untold, id)));
}

/// The tree of a system with no group but the root, whose counters hold all
/// the page tables and thread stacks, so that its processes can be told them.
private Cgroup[] rootOnly()
{
    return [group("/", 1, ["pagetables": 1L << 40, "kernel_stack": 1L << 40])];
}

unittest // Without services, the Unit dimension is one row with the reason, and the rest is as with them.
{
    auto m = machine();
    m.groups = rootOnly();
    m.processes = [JoinProcess(1, Process("one", "one"), "/", 3 * page, 2 * page),
        JoinProcess(2, Process("two", "two"), "/", 1 * page, 1 * page)];
    // Cgroup words that the frames have say nothing without services.
    auto shared_ = m.pages(anonymousPage, 3, 2);
    m.map(1, shared_ ~ m.pages(anonymousPage, 2, 1));
    m.map(2, shared_);
    m.map(1, m.pages(filePage, 4, 1), "/lib/x", 5);
    m.pages(filePage, 2);
    m.pages(freePage, 7);
    m.pages(otherPage, 5);
    m.pages(hugePage, 2);
    m.swapped(1, 3);
    m.swapped(2, 2, 3);
    auto input = readings(m.groups);
    input.zones.perCpu = 3 * page;
    input.memory["Slab"] = 10 * page;
    input.memory["PageTables"] = 6 * page;
    input.memory["KernelStack"] = 5 * page;
    input.memory["VmallocUsed"] = 12 * page;
    input.memory["Percpu"] = 2 * page;
    input.memory["Hugetlb"] = 4 * page;
    input.memory["Zswap"] = 2 * page;
    input.memory["Zswapped"] = 3 * page;
    input.memory["SwapTotal"] = 20 * page;
    input.memory["SwapFree"] = 14 * page;
    input.slabs = [SlabCache("dentry", 4 * page, 192)];
    input.vmalloc = [NamedBytes("test_alloc", 3 * page)];
    auto told = build(m, input);

    m.services = false;
    // Without services, what these say is of no group.
    foreach (ref frame; m.frames)
        frame.cgroup = 101;
    auto untold = build(m, withoutServices(input));
    assertSameButUnit(told, untold);

    assert(untold.hierarchies[HierarchyId.unit].names.length == 2);
    assert(untold.measure(unit(noService)) == untold.measure(type()));
    assert(untold.note(HierarchyId.unit, noService) ==
        "Services are not identified: the system uses cgroup v1.");
    foreach (label; ["Page tables", "Thread stacks"])
    {
        long first = label == "Page tables" ? 3 : 2;
        assert(untold.measure(type("Kernel", label), owner("one (1)")) == pages(first));
        assert(untold.measure(type("Kernel", label), owner("two (2)")) == pages(1));
    }
}

unittest // What a container does not list is said on the rows that hold it.
{
    auto m = machine();
    m.process(1, "one", 0, "/a");
    m.map(1, m.pages(anonymousPage, 1, 2, 101));
    // A page of a cgroup that the tree lacks, and one of none.
    m.pages(filePage, 1, 0, 999);
    auto input = readings(m.groups);
    input.hiddenProcesses = "processes";
    input.hiddenServices = "services";
    auto model = build(m, input);
    foreach (id; [HierarchyId.process, HierarchyId.program])
        assert(model.note(id, "<unknown>") == "processes");
    // The service sentence names both.
    foreach (name; ["<cgroup ID missing>", "<unknown>"])
    {
        assert(model.measure(unit(name))[0] > 0);
        assert(model.note(HierarchyId.unit, name) == "services");
    }
}

/// A random machine whose pages are all charged to the root, as its processes are.
private Machine randomRootMachine(ref Random random)
{
    Machine m;
    m.groups = rootOnly();
    immutable processes = uniform(1, 5, random);
    foreach (i; 0 .. processes)
        m.processes ~= JoinProcess(10 + i, Process(["sh", "db"].choice(random), "c",
            i && uniform(0, 2, random) ? 10 : 0), "/", uniform(0, 8, random) * page,
            uniform(0, 8, random) * page);
    ulong[] numbers;
    foreach (i; 0 .. uniform(1, 60, random))
        numbers ~= m.pages([anonymousPage, filePage, shmemPage, hugePage, otherPage, freePage]
            .choice(random), 1, uniform(0, 4, random));
    foreach (i; 0 .. uniform(1, 8, random))
    {
        auto pid = 10 + uniform(0, processes, random);
        ulong[] mapped;
        foreach (j; 0 .. uniform(1, 20, random))
            mapped ~= numbers.choice(random);
        immutable inode = uniform(0, 4, random);
        m.map(pid, mapped, inode ? format("/lib/%s", inode) : "[heap]", inode);
    }
    foreach (i; 0 .. uniform(0, 4, random))
        m.swapped(10 + uniform(0, processes, random), uniform(1, 6, random),
            uniform(0, 4, random));
    return m;
}

unittest // On random machines with all pages of the root, only the Unit dimension depends on services.
{
    foreach (seed; 1 .. 201)
    {
        auto random = Random(seed);
        auto m = randomRootMachine(random);
        auto input = readings(m.groups);
        foreach (field; ["Slab", "PageTables", "KernelStack", "Percpu", "VmallocUsed",
                "Hugetlb", "Zswap", "Zswapped"])
            // At times more than what is installed, so that figures are reduced.
            input.memory[field] = uniform(0, seed % 4 ? 40 : 3000, random) * page;
        input.zones.perCpu = uniform(0, 5, random) * page;
        input.memory["SwapTotal"] = 40 * page;
        input.memory["SwapFree"] = uniform(0, 20, random) * page;
        input.slabs = [SlabCache("a", uniform(0, 30, random) * page, 64)];
        input.vmalloc = [NamedBytes("caller", uniform(0, 30, random) * page)];
        auto told = build(m, input);
        m.services = false;
        auto untold = build(m, withoutServices(input));
        assertSameButUnit(told, untold, format("seed %s", seed));
        assert(untold.measure(unit(noService)) == untold.measure(type()),
            format("seed %s", seed));
    }
}
