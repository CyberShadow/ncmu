/**
 * Turn a recorded snapshot (tools/memory-snapshot/capture.py) into a model
 * with the reduction of the full scan, to compare with build-model.py. Times
 * and peak memory per phase go to standard error.
 *
 * ncmu-replay [--threshold=BYTES] [--workers=N] [--refs=FILE] SNAPSHOT MODEL.json.gz
 *
 * --refs writes the page references behind the rows, for compare_models.py.
 */
module replay;

import core.stdc.errno : errno, EINTR;
import core.sys.posix.sys.resource : getrusage, rusage, RUSAGE_SELF;
import core.sys.posix.sys.stat : umask;
import core.sys.posix.unistd : _exit;
import core.time : MonoTime;
import etc.c.zlib : gzclose, gzFile, gzopen, gzread, gzbuffer, Z_OK;
import ncmu.collect.assemble;
import ncmu.collect.collector : WorkerJob, Workers, scanWorkers;
import ncmu.collect.files : NamedFiles;
import ncmu.collect.join;
import ncmu.collect.pages;
import ncmu.collect.system;
import ncmu.model.model : Process;
import ncmu.model.writer : writeModel;
import sidecar : Sidecar;
import std.algorithm : min, startsWith;
import std.array : appender;
import std.conv : to;
import std.exception : enforce, errnoEnforce;
import std.file : read, readText, exists;
import std.format : format;
import std.stdio : File, stderr;
import std.string : indexOf, lastIndexOf, toStringz;

/// A gzip file read as it is needed.
struct Gzip
{
    private gzFile file;
    private string path;

    this(string path)
    {
        this.path = path;
        file = gzopen(path.toStringz, "rb");
        errnoEnforce(file !is null, "Cannot open " ~ path);
        gzbuffer(file, 1 << 18);
    }

    @disable this(this);

    ~this()
    {
        if (file !is null)
            gzclose(file);
    }

    /// Fill `output` unless the data ends first; returns the length read.
    size_t fill(ubyte[] output)
    {
        size_t length;
        while (length < output.length)
        {
            auto count = gzread(file, output.ptr + length,
                cast(uint) min(output.length - length, 1 << 30));
            enforce(count >= 0, "Cannot decompress " ~ path);
            if (!count)
                break;
            length += count;
        }
        return length;
    }

    void exact(void[] output)
    {
        enforce(fill(cast(ubyte[]) output) == output.length, path ~ " ends early");
    }

    /// Check that all data was read and that the stream was complete.
    void finish()
    {
        ubyte[1] extra;
        enforce(!fill(extra), path ~ " has trailing data");
        auto status = gzclose(file);
        file = null;
        enforce(status == Z_OK, "Incomplete gzip stream in " ~ path);
    }
}

/// The lines of a gzip file, without their newlines.
struct Lines
{
    private Gzip input;
    private ubyte[] buffer;
    private size_t start, end;
    string front;
    bool empty;

    this(string path)
    {
        input = Gzip(path);
        buffer = new ubyte[1 << 20];
        popFront();
    }

    void popFront()
    {
        auto line = appender!(char[])();
        for (;;)
        {
            if (start == end)
            {
                start = 0;
                end = input.fill(buffer);
                if (!end)
                {
                    enforce(!line.data.length, "Incomplete record");
                    input.finish();
                    empty = true;
                    return;
                }
            }
            auto rest = cast(char[]) buffer[start .. end];
            auto newline = rest.indexOf('\n');
            if (newline >= 0)
            {
                line.put(rest[0 .. newline]);
                start += newline + 1;
                break;
            }
            line.put(rest);
            start = end;
        }
        front = line.data.idup;
    }
}

/**
 * A JSON value of the snapshot. Its strings are bytes of the captured system,
 * with those that are not UTF-8 written as lone surrogates (Python's
 * surrogateescape), which std.json does not decode.
 */
struct Json
{
    string text;
    Json[string] object;
    Json[] array;

    /// Addresses take all 64 bits, so numbers are read where they are used.
    ulong number() const
    {
        return text.to!ulong;
    }

    ref inout(Json) opIndex(string key) inout
    {
        auto value = key in object;
        enforce(value !is null, "Missing " ~ key);
        return *value;
    }

    const(Json)* opBinaryRight(string op : "in")(string key) const
    {
        return key in object;
    }

    string get(string key, string fallback) const
    {
        auto value = key in object;
        return value is null ? fallback : value.text;
    }
}

private struct Parser
{
    string input;
    size_t at;

    void space()
    {
        while (at < input.length && (input[at] == ' ' || input[at] == '\n' ||
            input[at] == '\r' || input[at] == '\t'))
            ++at;
    }

    bool take(char c)
    {
        space();
        if (at < input.length && input[at] == c)
        {
            ++at;
            return true;
        }
        return false;
    }

    void expect(char c)
    {
        enforce(take(c), "Malformed record");
    }

    uint hex4()
    {
        enforce(at + 4 <= input.length, "Malformed escape");
        auto value = input[at .. at + 4].to!uint(16);
        at += 4;
        return value;
    }

    string text()
    {
        import std.utf : encode;

        expect('"');
        auto result = appender!string();
        for (;;)
        {
            enforce(at < input.length, "Unterminated string");
            auto c = input[at++];
            if (c == '"')
                return result.data;
            if (c != '\\')
            {
                result.put(c);
                continue;
            }
            enforce(at < input.length, "Unterminated string");
            switch (input[at++])
            {
                case '"': result.put('"'); break;
                case '\\': result.put('\\'); break;
                case '/': result.put('/'); break;
                case 'b': result.put('\b'); break;
                case 'f': result.put('\f'); break;
                case 'n': result.put('\n'); break;
                case 'r': result.put('\r'); break;
                case 't': result.put('\t'); break;
                case 'u':
                    auto code = hex4();
                    if (code >= 0xDC80 && code <= 0xDCFF)
                    {
                        result.put(cast(char)(code & 0xFF));
                        break;
                    }
                    if (code >= 0xD800 && code <= 0xDBFF)
                    {
                        enforce(input[at .. $].startsWith(`\u`), "Lone surrogate");
                        at += 2;
                        auto low = hex4();
                        enforce(low >= 0xDC00 && low <= 0xDFFF, "Lone surrogate");
                        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
                    }
                    char[4] bytes;
                    auto length = encode(bytes, cast(dchar) code);
                    result.put(bytes[0 .. length]);
                    break;
                default:
                    enforce(false, "Unknown escape");
            }
        }
    }

    Json value()
    {
        Json result;
        space();
        enforce(at < input.length, "Missing value");
        if (input[at] == '"')
            result.text = text();
        else if (take('{'))
        {
            if (!take('}'))
            {
                do
                {
                    auto key = text();
                    expect(':');
                    result.object[key] = value();
                }
                while (take(','));
                expect('}');
            }
        }
        else if (take('['))
        {
            if (!take(']'))
            {
                do
                    result.array ~= value();
                while (take(','));
                expect(']');
            }
        }
        else if (input[at .. $].startsWith("null") || input[at .. $].startsWith("true"))
            at += 4;
        else if (input[at .. $].startsWith("false"))
            at += 5;
        else
        {
            auto from = at;
            while (at < input.length && (input[at] == '-' || input[at] == '+' || input[at] == '.' ||
                input[at] == 'e' || input[at] == 'E' || (input[at] >= '0' && input[at] <= '9')))
                ++at;
            enforce(at > from, "Malformed value");
            result.text = input[from .. at];
        }
        return result;
    }
}

Json parseRecord(string line)
{
    auto parser = Parser(line);
    auto result = parser.value();
    parser.space();
    enforce(parser.at == line.length, "Trailing data in a record");
    return result;
}

private Cgroup cgroup(const Json record)
{
    Cgroup group;
    group.path = record["path"].text;
    group.inode = record["inode"].number;
    auto files = &record["files"];
    auto stat = "memory.stat" in *files;
    auto current = "memory.current" in *files;
    auto swap = "memory.swap.current" in *files;
    auto zswap = "memory.zswap.current" in *files;
    static CounterState state(const Json* file)
    {
        return file is null ? CounterState.absent : CounterState.read;
    }
    group.memoryState = state(stat);
    group.swapState = state(swap);
    group.zswapState = state(zswap);
    if (stat !is null)
        group.memoryStat = parseMemoryStat(stat.text);
    if (current !is null)
        group.memoryCurrent = parseCurrent(current.text);
    if (swap !is null)
        group.swapCurrent = parseCurrent(swap.text);
    if (zswap !is null)
        group.zswapCurrent = parseCurrent(zswap.text);
    return group;
}

private JoinProcess process(const Json record)
{
    JoinProcess result;
    result.pid = record["pid"].number;
    auto comm = record.get("comm", result.pid.to!string);
    if (comm.length && comm[$ - 1] == '\n')
        comm = comm[0 .. $ - 1];
    result.process.comm = comm;
    result.process.program = programName(record.get("cmdline", ""), comm);
    if (auto ppid = "ppid" in record)
        result.process.ppid = ppid.number;
    if (auto uid = "uid" in record)
    {
        result.process.hasUid = true;
        result.process.uid = uid.number;
    }
    auto membership = parseProcessCgroup(record.get("cgroup", ""));
    result.process.unit = membership;
    result.group = membership;
    auto kernel = parseProcessKernelBytes(record.get("status", ""));
    result.pageTableBytes = kernel.pageTables;
    result.stackBytes = kernel.stacks;
    return result;
}

/// Pagemap words on their way to one sink.
private struct PagemapJob
{
    static struct Part
    {
        uint source;
        size_t start, end;
    }

    Sink* sink;
    ulong[] words;
    size_t used;
    Part[] parts;

    static void run(void* data) @nogc nothrow
    {
        auto job = cast(PagemapJob*) data;
        foreach (ref part; job.parts)
            job.sink.addPagemap(part.source, job.words[part.start .. part.end]);
    }
}

private struct BlockJob
{
    Sink* sink;
    ulong[] flags, counts, cgroups;
    PageBlock block;

    static void run(void* data) @nogc nothrow
    {
        auto job = cast(BlockJob*) data;
        job.sink.addBlock(job.block);
    }
}

private struct Phases
{
    MonoTime last;

    void end(string name)
    {
        auto now = MonoTime.currTime;
        rusage usage;
        errnoEnforce(getrusage(RUSAGE_SELF, &usage) == 0);
        long resident;
        foreach (line; File("/proc/self/status").byLineCopy)
            if (line.startsWith("VmRSS:"))
                resident = line.kernelFields(true)[1].to!long;
        stderr.writefln("%s: %.3f s, peak memory so far %.1f MiB, now %.1f MiB", name,
            (now - last).total!"usecs" / 1e6, usage.ru_maxrss / 1024.0, resident / 1024.0);
        last = now;
    }
}

private void replay(string directory, string output, long threshold, size_t workers,
    string references)
{
    auto phases = Phases(MonoTime.currTime);
    shared bool cancelled;
    Workers pool;
    pool.start(&cancelled, workers);
    scope(exit) pool.finish();
    void run(WorkerJob[] jobs)
    {
        pool.run(jobs);
        if (pool.hasFailed)
        {
            // Nothing may be released while jobs run, even if printing fails.
            scope(exit) _exit(1);
            stderr.writeln(pool.failure);
        }
    }

    auto manifest = parseRecord(readText(directory ~ "/manifest.json"));
    enforce(manifest.get("format", "") == "1", "Unsupported capture format");
    Readings readings;
    readings.files = new NamedFiles;
    scope(exit) readings.files.release();
    readings.pruneBelow = threshold;
    readings.capturedAt = manifest["start"].text;
    string zoneinfo, iomem, meminfo;
    foreach (line; Lines(directory ~ "/global.jsonl.gz"))
    {
        auto record = parseRecord(line);
        auto text = "text" in record;
        if (text is null)
            continue;
        switch (record["path"].text)
        {
            case "/proc/meminfo": meminfo = text.text; break;
            case "/proc/zoneinfo": zoneinfo = text.text; break;
            case "/proc/iomem": iomem = text.text; break;
            case "/proc/self/mountinfo": readings.mountinfo = text.text; break;
            case "/proc/slabinfo": readings.slabs = parseSlabList(text.text); break;
            case "/proc/vmallocinfo": readings.vmalloc = parseVmallocList(text.text); break;
            default: break;
        }
    }
    readings.memoryReadAt = readings.capturedAt;
    // The reading nearest the page scan, where the capture has one.
    if (auto before = "before" in manifest["sections"]["physical"])
    {
        meminfo = (*before)["meminfo"].text;
        readings.memoryReadAt = (*before)["time"].text;
    }
    readings.memory = parseMeminfo(meminfo);
    readings.zones = parseZoneinfo(zoneinfo);
    auto ranges = parseZoneRanges(zoneinfo, iomem);

    // One job per worker may feed the join at once.
    auto reduction = new Reduction(ranges, workers, &run);
    scope(exit) reduction.release();
    phases.end("Prepare");

    {
        uint[ulong] processes;
        foreach (line; Lines(directory ~ "/processes.jsonl.gz"))
        {
            auto entry = process(parseRecord(line));
            enforce(entry.pid !in processes, "Repeated process");
            processes[entry.pid] = reduction.addProcess(entry);
        }

        enum words = 1 << 20;
        auto jobs = new PagemapJob[workers];
        WorkerJob[] batch;
        foreach (i, ref job; jobs)
        {
            job.sink = reduction.sink(i);
            job.words = new ulong[words];
            batch ~= WorkerJob(&PagemapJob.run, &job);
        }
        size_t filling;
        void dispatch()
        {
            run(batch);
            foreach (ref job; jobs)
            {
                job.used = 0;
                job.parts.length = 0;
                job.parts.assumeSafeAppend();
            }
            filling = 0;
        }

        auto index = Lines(directory ~ "/pagemap.jsonl.gz");
        auto payload = Gzip(directory ~ "/pagemap.bin.gz");
        long offset;
        size_t shortReads;
        Json next;
        if (!index.empty)
            next = parseRecord(index.front);
        // A mapping is known by its range: the address space may change while
        // smaps is read, and then two mappings can start at one address.
        static struct Range
        {
            ulong start, end;
        }
        static struct Declared
        {
            uint source;
            bool read;
        }
        bool[ulong] mapped;
        foreach (line; Lines(directory ~ "/smaps.jsonl.gz"))
        {
            auto record = parseRecord(line);
            auto pid = record["pid"].number;
            auto handle = pid in processes;
            enforce(handle !is null, "Mappings of an unknown process");
            enforce(pid !in mapped, "Repeated mappings of a process");
            mapped[pid] = true;
            Declared[Range] sources;
            foreach (text; record["text"].text.splitBytes('\n'))
            {
                // Field lines start with a capital letter.
                if (!text.length || (text[0] >= 'A' && text[0] <= 'Z'))
                    continue;
                auto mapping = parseMapsLine(text);
                auto range = Range(mapping.start, mapping.end);
                enforce(range !in sources, "Repeated mapping of one address range");
                sources[range] = Declared(reduction.addMapping(*handle, mapping.device,
                    mapping.inode, mapping.name));
            }
            while (!index.empty && next["pid"].number == pid)
            {
                enforce(next["offset"].number == offset, "Noncontiguous pagemap index");
                auto range = Range(next["start"].number, next["end"].number);
                auto declared = range in sources;
                enforce(declared !is null, "Pagemap of an unknown mapping");
                enforce(!declared.read, "Repeated pagemap of one address range");
                declared.read = true;
                ulong entries = next["entries"].number;
                auto pages = (range.end - range.start) / pageBytes;
                enforce(entries <= pages, "More pagemap entries than the mapping has pages");
                // The capture records how many entries it could read.
                shortReads += entries < pages;
                while (entries)
                {
                    auto job = &jobs[filling];
                    auto length = min(entries, words - job.used);
                    payload.exact(job.words[job.used .. job.used + length]);
                    offset = plus(offset, length * 8);
                    job.parts ~= PagemapJob.Part(declared.source, job.used, job.used + length);
                    job.used += length;
                    entries -= length;
                    if (job.used == words && ++filling == workers)
                        dispatch();
                }
                index.popFront();
                if (!index.empty)
                    next = parseRecord(index.front);
            }
        }
        stderr.writefln("Short pagemap reads: %s", shortReads);
        enforce(index.empty, "Unused pagemap index entries");
        payload.finish();
        dispatch();
    }
    phases.end("Processes");

    reduction.finishProcesses();
    phases.end("Swap join and sort");

    Cgroup[] groups;
    foreach (line; Lines(directory ~ "/cgroups.jsonl.gz"))
        groups ~= cgroup(parseRecord(line));
    readings.groups = groups;
    reduction.setGroups(groups);
    phases.end("System and services");

    {
        auto flags = Gzip(directory ~ "/kpageflags.bin.gz");
        auto counts = Gzip(directory ~ "/kpagecount.bin.gz");
        auto cgroups = Gzip(directory ~ "/kpagecgroup.bin.gz");
        auto jobs = new BlockJob[workers];
        WorkerJob[] batch;
        foreach (i, ref job; jobs)
        {
            job.sink = reduction.sink(i);
            job.flags = new ulong[blockPages];
            job.counts = new ulong[blockPages];
            job.cgroups = new ulong[blockPages];
            batch ~= WorkerJob(&BlockJob.run, &job);
        }
        size_t filled;
        foreach (range; ranges)
            for (auto first = range.start; first < range.end;)
            {
                auto length = min(range.end, (first / blockPages + 1) * blockPages) - first;
                auto job = &jobs[filled];
                flags.exact(job.flags[0 .. length]);
                counts.exact(job.counts[0 .. length]);
                cgroups.exact(job.cgroups[0 .. length]);
                job.block = PageBlock(first, job.flags[0 .. length], job.counts[0 .. length],
                    job.cgroups[0 .. length]);
                first += length;
                if (++filled == workers)
                {
                    run(batch);
                    filled = 0;
                }
            }
        run(batch[0 .. filled]);
        flags.finish();
        counts.finish();
        cgroups.finish();
    }
    phases.end("Memory pages");

    auto tables = reduction.finish();
    auto missing = unlistedGroups(tables, groups).length;
    Sidecar sidecar;
    if (references.length)
        sidecar.open(references, threshold, tables.specialSwapEntries);
    auto result = assemble(tables, readings, references.length ? &sidecar.reference : null,
        references.length ? &sidecar.scanned : null);
    phases.end("Arrange");

    auto file = File(output, "wb");
    writeModel(result.model, file);
    phases.end("Save");

    foreach (gap; result.gaps)
        stderr.writefln("%s: %s", gap.reason, gap.count);
    stderr.writefln("Cgroup IDs on pages that the tree does not list: %s", missing);
    size_t rows;
    foreach (ref block; result.model.blocks)
        foreach (ref factor; block.factors)
        {
            rows += factor.fair.length;
            stderr.writefln("%s: %s rows", block.source, factor.fair.length);
        }
    stderr.writefln("%s rows in all, %s processes", rows, result.model.processes.length);
}

int main(string[] args)
{
    import std.getopt : getopt;

    long threshold = 1024 * 1024;
    size_t workers = scanWorkers();
    string references;
    getopt(args, "threshold", &threshold, "workers", &workers, "refs", &references);
    enforce(args.length == 3 && workers >= 1 && workers <= Workers.limit,
        "Usage: ncmu-replay [--threshold=BYTES] [--workers=1..4] [--refs=FILE] SNAPSHOT MODEL.json.gz");
    // The outputs name the captured system's processes and files.
    umask(0x3F);
    replay(args[1], args[2], threshold, workers, references);
    return 0;
}
