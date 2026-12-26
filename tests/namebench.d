/**
 * A large synthetic machine through the join, the naming of cached files, the
 * walk of inodes and dentries, and assembly, with the time and peak memory of
 * each; then the splits by File that look at lowered rows.
 *
 * ncmu-namebench [--files=N] [--inodes=N] [--dentries=N] [--workers=N]
 *         [--threshold=BYTES] [--excess=FRACTION] [--no-release]
 *
 * The defaults are a million files, 3 million inodes and 2.5 million
 * dentries. --excess takes that share of the bytes of the walked objects off
 * what their caches hold, so that rows are lowered. --no-release walks without
 * first releasing what naming the files took.
 *
 * The page files are made up as they are read, like the kernel memory of
 * `machine`: what is measured is ncmu's own.
 */
module namebench;

import core.memory : GC;
import core.stdc.errno : errno;
import core.sys.posix.unistd : _exit;
import core.time : MonoTime;
import machine;
import ncmu.collect.assemble;
import ncmu.collect.collector : WorkerJob, Workers, scanWorkers;
import ncmu.collect.files;
import ncmu.collect.filesystems;
import ncmu.collect.join;
import ncmu.collect.objects;
import ncmu.collect.pages;
import ncmu.collect.system;
import ncmu.kernel.kcore : KcoreLayout, Reader, Segment;
import ncmu.kernel.layout;
import ncmu.kernel.memmap : Memmap;
import ncmu.kernel.symbols : KernelSymbols;
import ncmu.model.engine : Engine, Node;
import ncmu.model.model : HierarchyId, Model, Process;
import std.algorithm : min, startsWith;
import std.conv : to;
import std.exception : enforce, errnoEnforce;
import std.format : format;
import std.stdio : File, stderr, writefln;
import std.typecons : nullable;

private enum processCount = 200, mappedByEach = 500;

/// Twice the frames of files, as other memory is there too.
private size_t frames()
{
    return 2 * fileFrames;
}

/// Split by File, as the browser does, the object caches and then each folder
/// on the way to the one with the most entries: each child of a split is given
/// the lowered rows among its parent's.
private void splits(const Model model)
{
    auto engine = new Engine(model);
    static Node named(Node[] nodes, string name)
    {
        foreach (node; nodes)
            if (node.name == name)
                return node;
        return null;
    }
    auto kernel = named(engine.children(engine.root, HierarchyId.type).order[0], "Kernel");
    auto slabs = named(engine.children(kernel, HierarchyId.type).order[0], "Object caches (slab)");
    auto node = slabs;
    size_t[] widths;
    immutable before = MonoTime.currTime;
    while (node !is null)
    {
        auto children = engine.children(node, HierarchyId.file).order[0];
        widths ~= children.length;
        Node next;
        foreach (name; ["sda1: / (ext4)", "others"])
            if (auto found = named(children, name))
                next = found;
        node = next;
    }
    writefln("Splits by File into %s: %.3f s, with %s lowered rows", widths,
        (MonoTime.currTime - before).total!"usecs" / 1e6, slabs.reductions.length);
}

private struct BlockJob
{
    Sink* sink;
    Memmap!Synthetic memmap;
    ulong[] flags, counts, cgroups, mappings;
    PageBlock block;

    static void run(void* data) @nogc nothrow
    {
        auto job = cast(BlockJob*) data;
        auto length = job.block.flags.length;
        auto first = job.block.first;
        auto fileFrameCount = fileFrames;
        foreach (i; 0 .. length)
        {
            auto index = first + i - 1;
            bool file = index < fileFrameCount;
            job.flags[i] = file ? PageFlag.lru : PageFlag.anonymous;
            // The first frame of the files that processes map is mapped.
            job.counts[i] = file && mappedFrame(index);
            job.cgroups[i] = 1;
        }
        job.memmap.read(first, job.mappings[0 .. length]);
        job.block.mappings = job.mappings[0 .. length];
        job.sink.addBlock(job.block);
    }
}

private bool mappedFrame(size_t frame) @nogc nothrow
{
    auto file = fileOfFrame(frame);
    return frame == firstFrameOfFile(file) && file < min(files, size_t(processCount) * mappedByEach);
}

private long statusBytes(string field)
{
    foreach (line; File("/proc/self/status").byLineCopy)
        if (line.startsWith(field))
            return line[field.length .. $].kernelFields(true)[0].to!long * 1024;
    assert(false);
}

private struct Phases
{
    MonoTime last;
    long highest;

    static Phases begin()
    {
        reset();
        return Phases(MonoTime.currTime);
    }

    /// Set the peak back to what is held now.
    static void reset()
    {
        File("/proc/self/clear_refs", "w").write("5");
    }

    void end(string name)
    {
        auto now = MonoTime.currTime;
        auto peak = statusBytes("VmHWM:");
        highest = peak > highest ? peak : highest;
        writefln("%-12s %8.3f s   peak %7.1f MiB   then held %7.1f MiB", name,
            (now - last).total!"usecs" / 1e6, peak / 1048576.0,
            statusBytes("VmRSS:") / 1048576.0);
        reset();
        last = MonoTime.currTime;
    }
}

int main(string[] args)
{
    files = 1_000_000;
    long threshold = 1024 * 1024;
    size_t inodes = 3_000_000, dentries = 2_500_000;
    size_t slots = scanWorkers();
    double excess = 0;
    bool release = true;
    foreach (argument; args[1 .. $])
    {
        if (argument.startsWith("--files="))
            files = argument["--files=".length .. $].to!size_t;
        else if (argument.startsWith("--threshold="))
            threshold = argument["--threshold=".length .. $].to!long;
        else if (argument.startsWith("--inodes="))
            inodes = argument["--inodes=".length .. $].to!size_t;
        else if (argument.startsWith("--dentries="))
            dentries = argument["--dentries=".length .. $].to!size_t;
        else if (argument.startsWith("--workers="))
            slots = argument["--workers=".length .. $].to!size_t;
        else if (argument.startsWith("--excess="))
            excess = argument["--excess=".length .. $].to!double;
        else if (argument == "--no-release")
            release = false;
        else
        {
            stderr.writeln("usage: ncmu-namebench [--files=N] [--inodes=N] [--dentries=N] " ~
                "[--workers=N] [--threshold=BYTES] [--excess=FRACTION] [--no-release]");
            return 2;
        }
    }
    enforce(files >= bigEvery, "Too few files");
    enforce(slots >= 1 && slots <= Workers.limit, "No such number of workers");
    immutable others = othersFor(dentries);
    immutable totals = totalsOf(others);
    enforce(inodes >= totals.positive,
        format("At least %s inodes are needed", totals.positive));

    shared bool cancelled;
    Workers pool;
    pool.start(&cancelled, slots);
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

    writefln("%s files, %s page frames of which %s are theirs, %s workers", files, frames,
        fileFrames, slots);
    writefln("At the start: %.1f MiB held", statusBytes("VmRSS:") / 1048576.0);
    auto phases = Phases.begin();

    auto segments = [Segment(base, 5 * region, 0)].idup;
    auto readers = new Reader!Synthetic[slots];
    foreach (ref reader; readers)
        errnoEnforce(reader.open(KcoreLayout(null, segments)) == 0);

    auto ranges = [PfnRange(1, frames + 1)];
    auto reduction = new Reduction(ranges, slots, &run);
    scope(exit) reduction.release();
    {
        foreach (p; 0 .. processCount)
        {
            auto handle = reduction.addProcess(JoinProcess(p + 1,
                Process("program", "program", 0, 0, true, "/"), "/"));
            foreach (m; 0 .. mappedByEach)
            {
                auto file = (p * mappedByEach + m) % files;
                char[nameStride] name = void;
                auto length = formatName(name[], file);
                auto source = reduction.addMapping(handle, makeDevice(8, 1), file + 100,
                    "/var/data/mapped/" ~ name[0 .. length].idup);
                ulong[1] word = 1UL << 63 | (1 + firstFrameOfFile(file));
                reduction.sink(0).addPagemap(source, word[]);
            }
        }
        reduction.finishProcesses();
        reduction.setGroups([Cgroup("/", 1)]);

        auto jobs = new BlockJob[slots];
        foreach (i, ref job; jobs)
        {
            job.sink = reduction.sink(i);
            job.memmap = Memmap!Synthetic(&readers[i], pageRegion, layout.page,
                new ubyte[blockPages * layout.page.size]);
            job.flags = new ulong[blockPages];
            job.counts = new ulong[blockPages];
            job.cgroups = new ulong[blockPages];
            job.mappings = new ulong[blockPages];
        }
        for (size_t first = 1; first < frames + 1;)
        {
            WorkerJob[] batch;
            foreach (ref job; jobs)
            {
                if (first >= frames + 1)
                    break;
                auto end = min(frames + 1, (first / blockPages + 1) * blockPages);
                job.block = PageBlock(first, job.flags[0 .. end - first],
                    job.counts[0 .. end - first], job.cgroups[0 .. end - first]);
                batch ~= WorkerJob(&BlockJob.run, &job);
                first = end;
            }
            run(batch);
        }
    }
    auto tables = reduction.finish();
    enforce(!tables.gaps.length, format("%s", tables.gaps));
    phases.end("Join");

    // As the full scan hands the mappings to the naming.
    auto cached = cachedFiles(tables.pages);
    enforce(cached.mappings.length == files, format("%s mappings", cached.mappings.length));
    phases.end("Mappings");

    auto symbols = KernelSymbols(0, metaRegion + listHead, metaRegion + shmMount,
        metaRegion + blockdev);
    Readings readings;
    readings.files = new NamedFiles;
    scope(exit) readings.files.release();
    readings.mountinfo = "1 0 8:1 / / rw - ext4 /dev/sda1 rw\n";
    size_t left = 1;
    readings.filesystems = listFilesystems(readers[0], layout, symbols, readings.mountinfo,
        readings.files.tree);
    nameFiles(readings.files, readers, layout, readings.filesystems, cached.mappings,
        cached.pages, &run, (steps, remaining) { left = remaining; });
    enforce(!left, "Steps of naming remain");
    enforce(!readings.files.gaps.length && !readings.filesystems.gaps.length,
        format("%s", readings.files.gaps ~ readings.filesystems.gaps));
    enforce(readings.files.byMapping.length == files, "Not all files were named");
    immutable named = readings.files.tree.nodes.length;
    phases.end("Name files");

    // As the full scan does, which holds none of these any more.
    cached.release();
    if (release)
    {
        GC.collect();
        GC.minimize();
        phases.end("Release");
    }

    long[string] objectSizes = ["dentry": dentrySize, inodeCache: inodeSize];
    auto sources = new Objects[slots];
    foreach (ref source; sources)
    {
        source.others = others;
        source.inodeCount = inodes;
        source.positive = totals.positive;
    }
    auto walked = walkObjects(sources,
        [WalkedFilesystem(readings.filesystems.nodes[0], inodeCache)], objectSizes,
        ObjectCounts(inodes, totals.dentries), threshold, readings.files.tree, &run,
        (steps, remaining) {});
    enforce(!walked.gaps.length, format("%s", walked.gaps));
    long[string] found;
    foreach (cache, entries; walked.objects)
        foreach (entry; entries)
            found[cache] += entry.count;
    enforce(found["dentry"] == totals.dentries && found[inodeCache] == inodes,
        format("Walked %s, not %s dentries and %s inodes", found, totals.dentries, inodes));
    readings.objects = walked.objects;
    immutable folders = walked.objects["dentry"].length;
    immutable records = walked.peakRecords;
    phases.end("Walk objects");

    long slabBytes;
    foreach (cache, size; objectSizes)
    {
        immutable bytes = cast(long)(found[cache] * size * (1 - excess));
        readings.slabs ~= SlabCache(cache, bytes, size);
        slabBytes += bytes;
    }

    readings.capturedAt = "2026-01-01T00:00:00Z";
    readings.memoryReadAt = readings.capturedAt;
    readings.pruneBelow = threshold;
    readings.groups = [Cgroup("/", 1, null, 0, 0, 0, CounterState.read, CounterState.read,
        CounterState.read)];
    foreach (field; ["MemFree", "AnonPages", "Cached", "Buffers", "Shmem", "SwapTotal",
            "SwapFree", "Slab", "PageTables", "KernelStack", "Percpu", "VmallocUsed"])
        readings.memory[field] = 0;
    readings.memory["Slab"] = slabBytes;
    readings.memory["MemTotal"] = frames * pageBytes + slabBytes;
    readings.zones = ZoneInfo(frames * pageBytes + slabBytes, 0);
    auto model = assemble(tables, readings).model;
    phases.end("Assemble");

    writefln("Highest peak: %.1f MiB", phases.highest / 1048576.0);
    writefln("%s nodes of named files, %s in the model's File hierarchy", named,
        model.hierarchies[HierarchyId.file].names.length);
    writefln("%s dentries and %s inodes: %s nodes hold dentries, %s folder records at most",
        totals.dentries, inodes, folders, records);
    splits(model);
    return 0;
}
