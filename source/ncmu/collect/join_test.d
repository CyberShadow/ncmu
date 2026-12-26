module ncmu.collect.join_test;

version (unittest):
import ncmu.collect.collector : WorkerJob;
import ncmu.collect.join;
import ncmu.collect.pages;
import ncmu.collect.system : Cgroup, oneGroup, PfnRange;
import ncmu.kernel.memmap : unreadMapping;
import ncmu.model.model : Bytes, Process;
import std.algorithm : SwapStrategy, canFind, count, filter, isStrictlyMonotonic, map, max, min, sort;
import std.array : array;
import std.exception : assertThrown, collectExceptionMsg;
import std.format : format;
import std.random : Random, choice, randomShuffle, uniform;
import std.range : iota;
import std.typecons : tuple;

// A brute-force join: the 4096 bytes of every page and swap slot are dealt one
// by one to the reference positions. The generator decides what each page is
// and sets the flags to match, so nothing here classifies or divides.

private struct Mapping
{
    size_t process;
    string name;
    VmaKind vma;
    ulong device, inode;
    ulong[] words;
}

private struct Slot
{
    uint type;
    ulong offset;
}

private struct Frame
{
    ulong pfn, flags, mapcount, cgroup;
    PageKind kind;
    PageState state;
}

private struct Key
{
    ulong group;
    string who;
    PageKind kind;
    PageState state;
}

private struct Expected
{
    Amount[Key] pages;
    Amount[ulong] swap; // by PID
    long[pageKinds] physical;
    long outside, special, ignored, lateSwaps;
    long[] rss, swapRefs;
}

private alias Seen = bool[string];

/// The bits of include/uapi/linux/kernel-page-flags.h, and bit 26 for page
/// tables. Stated here again, so that the expectation does not take them from
/// what it checks.
private enum Flag : ulong
{
    dirty = 1UL << 4, lru = 1UL << 5, active = 1UL << 6, slab = 1UL << 7,
    writeback = 1UL << 8, buddy = 1UL << 10, mmap = 1UL << 11, anonymous = 1UL << 12,
    swapCache = 1UL << 13, swapBacked = 1UL << 14, compoundHead = 1UL << 15,
    compoundTail = 1UL << 16, huge = 1UL << 17, unevictable = 1UL << 18, noPage = 1UL << 20,
    pageTable = 1UL << 26,
}

private enum rootInode = 1;
private immutable string[] groupPaths = ["/", "/a", "/b", "/a/c"];
private enum window = 65_536UL;
private enum top = 1UL << 37;

private bool chance(ref Random random, int percent)
{
    return uniform(0, 100, random) < percent;
}

private PfnRange[] makeRanges(ref Random random)
{
    static immutable ulong[] anchors = [0, window, 5 * window, 31 * window, 32 * window,
        33 * window, 64 * window, top];
    PfnRange[] ranges;
    while (!ranges.length)
        foreach (anchor; anchors)
        {
            if (!random.chance(35))
                continue;
            if (anchor == top)
                ranges ~= PfnRange(top - uniform(1, 7, random), top);
            else
            {
                auto below = anchor ? uniform(0, 6, random) : 0;
                ranges ~= PfnRange(anchor - below, anchor + uniform(1, 6, random));
                if (random.chance(30))
                    ranges ~= PfnRange(anchor + 8, anchor + 8 + uniform(1, 4, random));
            }
        }
    return ranges;
}

private bool covered(const PfnRange[] ranges, ulong pfn)
{
    return ranges.canFind!(r => pfn >= r.start && pfn < r.end);
}

private Mapping makeMapping(ref Random random, size_t processes)
{
    static struct Name { string name; VmaKind vma; }
    static immutable Name[] names = [Name("", VmaKind.other), Name("[heap]", VmaKind.heap),
        Name("[stack]", VmaKind.stack), Name("[stack:12]", VmaKind.stack),
        Name("/lib/x", VmaKind.other), Name("/lib/y", VmaKind.other),
        Name("[stacked]", VmaKind.other)];
    auto name = names[uniform(0, $, random)];
    // Device 0 and inode 0 are memory of no file.
    immutable device = uniform(0, 3, random);
    return Mapping(uniform(0, processes, random), name.name, name.vma,
        device, device ? uniform(0, 3, random) : 0);
}

private ulong swapWord(uint type, ulong offset)
{
    return 1UL << 62 | offset << 5 | type;
}

private ulong makeWord(ref Random random, const PfnRange[] ranges, const ulong[] frames,
    const ulong[] hot, const Slot[] slots, ref Seen seen)
{
    // Soft-dirty, exclusive and file bits say nothing about the entry's target.
    ulong noise = random.chance(20) ? 1UL << 55 : 0;
    noise |= random.chance(20) ? 1UL << 56 : 0;
    noise |= random.chance(20) ? 1UL << 61 : 0;
    auto roll = uniform(0, 100, random);
    if (roll < 50)
        return noise | 1UL << 63 | (random.chance(60) ? hot.choice(random) : frames.choice(random));
    if (roll < 60)
    {
        auto range = ranges[uniform(0, $, random)];
        auto pfn = [0UL, range.start ? range.start - 1 : 0, range.end, 1UL << 40,
            20 * window + 3].choice(random);
        return noise | 1UL << 63 | pfn;
    }
    if (roll < 78)
    {
        auto slot = slots[uniform(0, $, random)];
        return noise | swapWord(slot.type, slot.offset);
    }
    if (roll < 84)
    {
        seen["PTE marker"] = true;
        return noise | swapWord(31, uniform(0, 4, random));
    }
    if (roll < 90)
    {
        seen["special swap type"] = true;
        return noise | swapWord(uniform(23, 31, random), uniform(0, 1000, random));
    }
    return noise;
}

private Frame makeFrame(ref Random random, ulong pfn, size_t observed, ref Seen seen)
{
    Frame frame;
    frame.pfn = pfn;
    ulong m = observed;
    switch (uniform(0, 8, random))
    {
        case 0, 1: frame.mapcount = 0; break;
        case 2: frame.mapcount = m; break;
        case 3: frame.mapcount = m + uniform(1, 4, random); break;
        case 4: frame.mapcount = m > 1 ? uniform(1, m, random) : m; break;
        case 5: frame.mapcount = random.chance(20) ? uniform(4097, 9000, random) : 1; break;
        default: frame.mapcount = uniform(1, 8, random); break;
    }
    frame.cgroup = [0UL, rootInode, rootInode + 1, rootInode + 2, rootInode + 3, 999,
        1234].choice(random);
    with (Flag) switch (uniform(0, 12, random))
    {
        case 0:
            frame.kind = PageKind.free;
            frame.flags = buddy;
            break;
        case 1:
            frame.kind = PageKind.anonymous;
            frame.flags = anonymous | (random.chance(50) ? lru | swapBacked : 0);
            break;
        case 2:
            frame.kind = PageKind.cached;
            frame.flags = [lru, active, mmap, unevictable].choice(random);
            break;
        case 3:
            frame.kind = PageKind.sharedFiles;
            frame.flags = swapBacked | [lru, active, mmap, unevictable].choice(random);
            break;
        case 4:
            frame.kind = frame.mapcount ? PageKind.anonymous : PageKind.swapCache;
            frame.flags = swapCache | anonymous | swapBacked;
            break;
        case 5:
            frame.kind = PageKind.swapCache;
            frame.flags = swapCache | swapBacked | lru;
            break;
        case 6:
            frame.kind = PageKind.slab;
            frame.flags = slab | compoundHead;
            break;
        case 7:
            frame.kind = PageKind.tables;
            frame.flags = pageTable;
            break;
        case 8:
            frame.kind = PageKind.huge;
            frame.flags = huge | (random.chance(50) ? compoundHead : compoundTail);
            break;
        case 9:
            frame.kind = PageKind.other;
            frame.flags = [0UL, noPage, compoundTail].choice(random);
            break;
        default:
            // Plain pages of the kinds that rows are mostly made of.
            frame.kind = random.chance(50) ? PageKind.anonymous : PageKind.cached;
            frame.flags = frame.kind == PageKind.anonymous ? anonymous : lru;
            break;
    }
    if (frame.kind == PageKind.cached || frame.kind == PageKind.sharedFiles)
    {
        auto dirty = random.chance(30), writeback = random.chance(20);
        frame.flags |= (dirty ? Flag.dirty : 0) | (writeback ? Flag.writeback : 0);
        frame.state = writeback ? PageState.writeback : dirty ? PageState.dirty : PageState.clean;
    }
    return frame;
}

/// Summed here, not by `Amount.add`, which is under test.
private void addAmount(K)(ref Amount[K] rows, K key, long fair, long represented, long refs)
{
    auto amount = &rows.require(key);
    amount.fair += fair;
    amount.represented += represented;
    amount.refs += refs;
}

/// Deal the bytes of one page to the positions of its `n` references.
private long[] deal(ulong n, ulong number)
{
    auto bytes = new long[n];
    auto position = number % n;
    foreach (b; 0 .. 4096)
    {
        ++bytes[position];
        if (++position == n)
            position = 0;
    }
    return bytes;
}

/// Without services, every page is that of the one group and stands for its
/// lowest PID, whatever the frame's cgroup and the processes' groups are.
private void expectPage(ref Expected expected, const Frame frame, const size_t[] observers,
    const Mapping[] mappings, const JoinProcess[] processes, bool services, ref Seen seen)
{
    auto kind = frame.kind;
    // What its cgroup word says it is charged to, and what it counts as.
    immutable charged = frame.cgroup ? frame.cgroup : rootInode;
    immutable group = services ? charged : rootInode;
    if (!services && frame.cgroup && kind != PageKind.slab && kind != PageKind.tables)
        seen["cgroup of a frame without services"] = true;
    ulong m = observers.length;
    ++expected.physical[kind];
    if (kind == PageKind.free || kind == PageKind.slab || kind == PageKind.tables)
    {
        expected.ignored += m;
        if (m)
            seen[format("reference to a %s page", kind)] = true;
        if (kind == PageKind.free)
            expected.pages.addAmount(Key(rootInode, "none", kind, frame.state), 4096, 4096, 0);
        return;
    }
    bool file = kind == PageKind.cached || kind == PageKind.sharedFiles;
    if (!frame.mapcount && m)
        seen[file ? "mapcount 0 with observers, file" : "mapcount 0 with observers, other"] = true;
    if (!frame.mapcount && (file || !m))
    {
        if (kind == PageKind.huge)
            seen["unused huge page"] = true;
        else
            expected.pages.addAmount(Key(group, "none", kind, frame.state), 4096, 4096, 0);
        return;
    }

    auto n = max(m, frame.mapcount);
    if (m && frame.mapcount > m)
        seen["mapcount above observed"] = true;
    if (m && frame.mapcount == m)
        seen["mapcount equal to observed"] = true;
    if (frame.mapcount && frame.mapcount < m)
        seen["mapcount below observed"] = true;
    if (n > 4096)
        seen[m > 4096 ? "more than 4096 observed" : "more than 4096 mappings"] = true;
    if (frame.pfn % n && 4096 % n)
        seen["rotating offset"] = true;
    if (kind == PageKind.huge && m)
        seen["used huge page"] = true;
    if (services && (frame.cgroup == 999 || frame.cgroup == 1234))
        seen["unlisted cgroup"] = true;

    string who(size_t mapping)
    {
        auto v = &mappings[mapping];
        auto file = v.device ? format("%s:%s:%s", v.device, v.inode, v.name) : "-";
        return format("%s %s %s", processes[v.process].pid, v.vma, file);
    }

    auto bytes = deal(n, frame.pfn);
    foreach (position; 0 .. m)
        expected.pages.addAmount(Key(group, who(observers[position]), kind, frame.state),
            bytes[position], 0, 1);
    foreach (position; m .. n)
        expected.pages.addAmount(Key(group, "unknown", kind, frame.state), bytes[position], 0, 1);
    if (!m)
    {
        expected.pages[Key(group, "unknown", kind, frame.state)].represented += 4096;
        return;
    }

    bool[size_t] holders;
    foreach (i, mapping; observers)
    {
        auto process = mappings[mapping].process;
        if (process in holders && observers[0 .. i].canFind!(o => mappings[o].process == process))
            seen["one process twice"] = true;
        holders[process] = true;
    }
    size_t chosen = size_t.max, lowest = size_t.max;
    foreach (mapping; observers)
    {
        auto process = &processes[mappings[mapping].process];
        auto own = process.group == "/" ? rootInode
            : process.group == "/a" ? rootInode + 1 : process.group == "/b" ? rootInode + 2
            : process.group == "/a/c" ? rootInode + 3 : -1;
        if (lowest == size_t.max || process.pid < processes[mappings[lowest].process].pid)
            lowest = mapping;
        if (own == charged &&
            (chosen == size_t.max || process.pid < processes[mappings[chosen].process].pid))
            chosen = mapping;
    }
    if (chosen == size_t.max)
        chosen = lowest;
    else if (processes[mappings[chosen].process].pid != processes[mappings[lowest].process].pid)
    {
        seen[services ? "own cgroup beats lower PID"
            : "lower PID without services, not the own cgroup's"] = true;
        if (!services)
            chosen = lowest;
    }
    expected.pages[Key(group, who(chosen), kind, frame.state)].represented += 4096;
}

private Amount[Key] described(const ref Tables tables)
{
    Amount[Key] rows;
    foreach (ref row; tables.pages)
    {
        string who;
        if (row.key.who == noOwner)
            who = "none";
        else if (row.key.who == unknownOwner)
            who = "unknown";
        else
        {
            auto a = &tables.attributions[row.key.who];
            auto file = "-";
            if (a.file != noFile)
            {
                auto f = &tables.files[a.file];
                file = format("%s:%s:%s", f.device, f.inode, f.name);
            }
            who = format("%s %s %s", tables.processes[a.process].pid, a.vma, file);
        }
        auto key = Key(row.key.group, who, row.key.kind, row.key.state);
        // Pages of one owner have rows by their identity.
        rows.addAmount(key, row.amount.fair, row.amount.represented, row.amount.refs);
    }
    return rows;
}

private string differences(K)(Amount[K] actual, Amount[K] expected)
{
    string result;
    foreach (key, amount; expected)
        if (key !in actual)
            result ~= format("\nmissing %s %s", key, amount);
        else if (actual[key] != amount)
            result ~= format("\n%s: got %s, expected %s", key, actual[key], amount);
    foreach (key, amount; actual)
        if (key !in expected)
            result ~= format("\nextra %s %s", key, amount);
    return result;
}

private enum kernelAddress = 0xffff_8880_0000_0000;

/// What the pages of files should have for identities, and why some have none.
private struct Identities
{
    /// Frames of files by identity; 0 is unknown.
    long[ulong] frames;
    long unread, noMapping, noHead;
}

/**
 * Give most blocks mappings and some frames of files the bits of compound
 * pages, and say what follows: a tail has the word of the head it follows in
 * its block, every other frame its own.
 */
private Identities addMappings(ref Random random, PageBlock[] blocks,
    const Frame[] made, ref Seen seen)
{
    size_t[ulong] byPfn;
    foreach (i, ref frame; made)
        byPfn[frame.pfn] = i;
    Identities result;
    foreach (ref block; blocks)
    {
        auto flags = block.flags.dup;
        bool[] files;
        foreach (i, ref word; flags)
        {
            auto kind = made[byPfn[block.first + i]].kind;
            files ~= kind == PageKind.cached || kind == PageKind.sharedFiles;
            if (files[$ - 1] && random.chance(60))
                word |= random.chance(40) ? Flag.compoundHead : Flag.compoundTail;
            else if (!files[$ - 1] && random.chance(30))
                word |= Flag.compoundHead;
        }
        block.flags = flags;
        ulong[] mappings;
        if (random.chance(85))
            foreach (i; 0 .. flags.length)
                mappings ~= [kernelAddress + 8, kernelAddress + 64, kernelAddress + 128,
                    uniform(0, 1000, random) * 8 + kernelAddress, unreadMapping, 0,
                    kernelAddress + 9, kernelAddress + 10, 0x7fff_0000_0000UL].choice(random);
        block.mappings = mappings;

        foreach (i; 0 .. flags.length)
        {
            if (!files[i])
                continue;
            ulong identity;
            if (mappings.length)
            {
                ptrdiff_t from = i;
                while (from >= 0 && flags[from] & Flag.compoundTail)
                    --from;
                bool headless = from != i && (from < 0 || !(flags[from] & Flag.compoundHead));
                if (headless)
                {
                    ++result.noHead;
                    seen[from < 0 ? "tail at the start of a block" : "tail after no head"] = true;
                }
                else if (from != i && !files[from])
                {
                    ++result.noMapping;
                    seen["tail of a head that is no file"] = true;
                }
                else if (mappings[from] == unreadMapping)
                    ++result.unread;
                else if (mappings[from] < kernelAddress || mappings[from] % 8)
                    ++result.noMapping;
                else
                {
                    identity = mappings[from];
                    if (from != i)
                        seen["tail with its head's identity"] = true;
                }
            }
            else
                seen["file page in a block without mappings"] = true;
            if (identity in result.frames && identity)
                seen["several pages of one file"] = true;
            ++result.frames[identity];
        }
    }
    return result;
}

/// Every page of a file has all of its bytes under its identity.
private void checkIdentities(const ref Tables tables, const Identities expected, string context)
{
    Bytes[ulong] got, wanted;
    foreach (ref row; tables.pages)
    {
        if (row.key.kind != PageKind.cached && row.key.kind != PageKind.sharedFiles)
        {
            assert(row.key.identity == noIdentity, context);
            continue;
        }
        got.require(row.key.identity, [0L, 0L])[] += [row.amount.fair,
            row.amount.represented][];
    }
    foreach (identity, frames; expected.frames)
        wanted[identity] = [frames * 4096, frames * 4096];
    assert(got == wanted, format("%s: %s, expected %s", context, got, wanted));
}

/// Feed one random machine through the reduction and compare every table.
private void scenario(uint seed, ref Seen seen)
{
    auto random = Random(seed);
    auto ranges = makeRanges(random);
    ulong[] frames;
    foreach (range; ranges)
        foreach (pfn; range.start .. range.end)
            frames ~= pfn;
    ulong[] hot;
    foreach (i; 0 .. 4)
        hot ~= frames.choice(random);

    Slot[] slots;
    foreach (i; 0 .. uniform(1, 7, random))
        slots ~= Slot([0u, 1, 5, 22].choice(random), [0UL, 1, 31, 32, 33, 64, 1UL << 27,
            uint.max, uniform(0, uint.max, random)].choice(random));

    JoinProcess[] processes;
    bool[ulong] pids;
    immutable count = uniform(1, 6, random);
    while (processes.length < count)
    {
        ulong pid = uniform(1, 40, random);
        if (pid in pids)
            continue;
        pids[pid] = true;
        processes ~= JoinProcess(pid, Process("p", "p"),
            (groupPaths ~ "/gone" ~ cast(string) null).choice(random));
    }
    Mapping[] mappings;
    foreach (i; 0 .. uniform(1, 12, random))
    {
        auto mapping = makeMapping(random, processes.length);
        foreach (j; 0 .. uniform(0, 14, random))
            mapping.words ~= makeWord(random, ranges, frames, hot, slots, seen);
        mappings ~= mapping;
    }
    // Now and then one reference repeated past the bytes of a page.
    if (seed % 250 == 0)
    {
        auto pfn = hot[0] ? hot[0] : frames[$ - 1];
        foreach (j; 0 .. uniform(4097, 4600, random))
        {
            mappings[0].words ~= 1UL << 63 | pfn;
            mappings[$ - 1].words ~= swapWord(slots[0].type, slots[0].offset);
        }
    }

    // Now and then the page table of one process is read after the others':
    // its mappings are added last.
    size_t late = size_t.max;
    if (random.chance(50))
    {
        late = uniform(0, processes.length, random);
        mappings = mappings.filter!(m => m.process != late).array ~
            mappings.filter!(m => m.process == late).array;
    }
    immutable early = mappings.count!(m => m.process != late);

    // Some machines cannot tell services apart. Drawn apart, so that the
    // machines of the other seeds are the same as if none did.
    auto serviceRandom = Random(seed * 2_654_435_761u);
    immutable services = !serviceRandom.chance(25);
    if (!services)
        seen["no services"] = true;

    // What the machine should come to.
    Expected expected;
    expected.rss = new long[processes.length];
    expected.swapRefs = new long[processes.length];
    size_t[][ulong] observers;
    size_t[][Slot] holders;
    foreach (i, ref mapping; mappings)
        foreach (word; mapping.words)
        {
            auto payload = word & ((1UL << 55) - 1);
            if (word >> 63)
            {
                if (payload && ranges.covered(payload))
                {
                    observers[payload] ~= i;
                    expected.rss[mapping.process] += 4096;
                }
                else
                {
                    ++expected.outside;
                    seen[payload ? "PFN outside the ranges" : "PFN 0"] = true;
                }
            }
            else if (word >> 62 & 1)
            {
                auto type = cast(uint)(payload & 31);
                if (type >= 23 && type != 31)
                    ++expected.special;
                else if (type < 23)
                {
                    // The late process's entries are counted, not joined.
                    if (mapping.process == late)
                        ++expected.lateSwaps;
                    else
                        holders[Slot(type, payload >> 5)] ~= mapping.process;
                    expected.swapRefs[mapping.process] += 4096;
                }
            }
        }

    bool[uint] types;
    foreach (slot, list; holders)
    {
        types[slot.type] = true;
        list.sort; // positions follow the order in which processes were added
        ulong n = list.length;
        auto bytes = deal(n, slot.offset);
        size_t lowest = list[0];
        foreach (position, process; list)
        {
            expected.swap.addAmount(processes[process].pid, bytes[position], 0, 1);
            if (processes[process].pid < processes[lowest].pid)
                lowest = process;
            if (process != list[0])
                seen["swap slot shared between processes"] = true;
        }
        expected.swap[processes[lowest].pid].represented += 4096;
        if (n > 4096)
            seen["swap slot with more than 4096 references"] = true;
        if (slot.offset % n && 4096 % n)
            seen["rotating swap offset"] = true;
    }
    if (types.length > 1)
        seen["several swap devices"] = true;

    Frame[] made;
    foreach (pfn; frames)
        made ~= makeFrame(random, pfn, observers.get(pfn, null).length, seen);
    foreach (i, pfn; frames)
    {
        auto list = observers.get(pfn, null);
        expected.expectPage(made[i], list, mappings, processes, services, seen);
        if (list.length && pfn % window == 0)
            seen["record at the start of a window"] = true;
        if (list.length && pfn % window == window - 1)
            seen["record at the end of a window"] = true;
        if (list.length && pfn == top - 1)
            seen["record with the largest key"] = true;
    }
    foreach (a; ranges)
        foreach (b; ranges)
            if (a.start / window != b.start / window &&
                a.start / window % 32 == b.start / window % 32)
                seen["two windows in one shard"] = true;

    // Drive the reduction as a reader does.
    bool shuffleJobs = random.chance(50);
    void run(WorkerJob[] jobs)
    {
        if (shuffleJobs)
            jobs.randomShuffle(random);
        foreach (job; jobs)
            job.run(job.data);
    }
    immutable sinks = uniform(1, 5, random);
    auto reduction = new Reduction(ranges, sinks, &run);
    scope(exit) reduction.release();

    static struct Piece { uint source; const(ulong)[] words; }
    Piece[] pending;
    void feed(size_t keep)
    {
        pending.randomShuffle(random);
        while (pending.length > keep)
        {
            reduction.sink(uniform(0, sinks, random)).addPagemap(pending[$ - 1].source,
                pending[$ - 1].words);
            pending = pending[0 .. $ - 1];
        }
    }
    uint[] handles;
    void addProcesses(size_t wanted)
    {
        while (handles.length < wanted)
        {
            auto process = processes[handles.length];
            if (!services)
                process.group = "/";
            handles ~= reduction.addProcess(process);
        }
    }
    void cut(uint source, const ulong[] words)
    {
        for (size_t at; at < words.length;)
        {
            auto length = min(words.length - at, uniform(1, 9, random));
            pending ~= Piece(source, words[at .. at + length]);
            at += length;
        }
    }
    foreach (ref mapping; mappings[0 .. early])
    {
        addProcesses(mapping.process + 1);
        cut(reduction.addMapping(handles[mapping.process], mapping.device, mapping.inode,
            mapping.name), mapping.words);
        if (random.chance(30))
            feed(uniform(0, pending.length + 1, random));
    }
    addProcesses(processes.length);
    feed(0);
    reduction.finishProcesses();
    uint[] lateSources;
    if (early < mappings.length)
        reduction.declareLateProcess(handles[mappings[early].process]);
    foreach (ref mapping; mappings[early .. $])
        lateSources ~= reduction.addLateMapping(mapping.device, mapping.inode, mapping.name);

    Cgroup[] groups;
    foreach (i, path; groupPaths)
        groups ~= Cgroup(path, rootInode + i);
    groups.randomShuffle(random);
    if (!services)
        groups = oneGroup();
    reduction.setGroups(groups);
    if (lateSources.length)
    {
        foreach (i, source; lateSources)
            cut(source, mappings[early + i].words);
        feed(0);
        reduction.finishLate();
        foreach (ref mapping; mappings[early .. $])
            foreach (word; mapping.words)
                if (!(word >> 63) && (word >> 62 & 1) && (word & 31) < 23 &&
                    Slot(cast(uint) word & 31, (word & ((1UL << 55) - 1)) >> 5) in holders)
                    seen["late swap slot also held early"] = true;
        foreach (pfn, list; observers)
            if (list.canFind!(i => i >= early) && list.canFind!(i => i < early))
                seen["page of the late process and another"] = true;
    }

    PageBlock[] blocks;
    for (size_t first; first < made.length;)
    {
        auto end = first + 1;
        while (end < made.length && made[end].pfn == made[end - 1].pfn + 1 &&
            made[end].pfn % window && !random.chance(15))
            ++end;
        auto part = made[first .. end];
        blocks ~= PageBlock(part[0].pfn, part.map!(f => f.flags).array,
            part.map!(f => f.mapcount).array,
            services ? part.map!(f => f.cgroup).array : null);
        if (first && part[0].pfn != made[first - 1].pfn + 1)
            seen["hole between blocks"] = true;
        first = end;
    }
    // Drawn apart, so that the machine of a seed is the same without them.
    auto kernelRandom = Random(~seed);
    auto identities = addMappings(kernelRandom, blocks, made, seen);
    blocks.randomShuffle(random);
    foreach (ref block; blocks)
        reduction.sink(uniform(0, sinks, random)).addBlock(block);

    auto tables = reduction.finish();

    auto context = format("seed %s", seed);
    // Identities change no total.
    auto pages = tables.described;
    assert(pages == expected.pages, context ~ differences(pages, expected.pages));
    checkIdentities(tables, identities, context);
    Amount[ulong] swap;
    foreach (ref row; tables.swap)
        swap[tables.processes[row.process].pid] = row.amount;
    assert(swap.length == tables.swap.length, context);
    assert(swap == expected.swap, context ~ differences(swap, expected.swap));
    assert(tables.pages.isStrictlyMonotonic!((a, b) =>
        tuple(a.key.tupleof) < tuple(b.key.tupleof)), context);
    assert(tables.swap.isStrictlyMonotonic!((a, b) => a.process < b.process), context);
    assert(tables.physicalPages == expected.physical,
        format("%s: %s, expected %s", context, tables.physicalPages, expected.physical));
    assert(tables.processes.length == processes.length, context);
    foreach (i, ref entry; tables.processes)
    {
        assert(entry.pid == processes[i].pid, context);
        assert(entry.process.rssBytes == expected.rss[i], context);
        assert(entry.process.swapRefBytes == expected.swapRefs[i], context);
    }

    long[string] gaps;
    foreach (gap; tables.gaps)
        gaps[gap.reason] = gap.count;
    long[string] wanted;
    void gap(string reason, long amount)
    {
        if (amount)
            wanted[reason] = amount;
    }
    gap("Process pages outside the installed memory", expected.outside);
    gap("Entries for pages being migrated, in device memory or with memory errors",
        expected.special);
    gap("Process references to pages that were free or kernel memory by the page scan",
        expected.ignored);
    gap("Swapped pages of ncmu itself, read too late to be matched with those of other processes",
        expected.lateSwaps);
    gap("Cached pages whose file reference could not be read", identities.unread);
    gap("Cached pages without a reference to a file", identities.noMapping);
    gap("Cached pages whose huge page starts in another part of the scan", identities.noHead);
    assert(gaps == wanted, format("%s: %s, expected %s", context, gaps, wanted));

    bool[ulong] unlisted;
    foreach (key; expected.pages.byKey)
        if (services && (key.group < rootInode || key.group >= rootInode + groupPaths.length))
            unlisted[key.group] = true;
    auto ids = unlisted.keys;
    ids.sort;
    assert(unlistedGroups(tables, groups) == ids, context);
}

unittest // Random machines against the byte-by-byte join.
{
    Seen seen;
    foreach (seed; 1 .. 3001)
        scenario(seed, seen);
    foreach (wanted; ["rotating offset", "mapcount above observed", "mapcount equal to observed",
            "mapcount below observed", "mapcount 0 with observers, file",
            "mapcount 0 with observers, other", "more than 4096 observed",
            "more than 4096 mappings", "one process twice", "own cgroup beats lower PID",
            "swap slot shared between processes", "swap slot with more than 4096 references",
            "rotating swap offset", "several swap devices", "PTE marker", "special swap type",
            "record at the start of a window", "record at the end of a window",
            "record with the largest key", "two windows in one shard", "hole between blocks",
            "PFN 0", "PFN outside the ranges", "reference to a free page",
            "reference to a slab page", "reference to a tables page", "used huge page",
            "unused huge page", "unlisted cgroup",
            "late swap slot also held early", "tail at the start of a block",
            "tail after no head", "tail with its head's identity",
            "tail of a head that is no file",
            "file page in a block without mappings", "several pages of one file",
            "page of the late process and another", "no services",
            "cgroup of a frame without services",
            "lower PID without services, not the own cgroup's"])
        assert(wanted in seen, "The generator never produced: " ~ wanted);
}

unittest // A tail has its head's identity; a word that is no pointer is none.
{
    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    enum a = kernelAddress + 64, b = kernelAddress + 128, c = kernelAddress + 192;
    enum file = Flag.lru, head = Flag.lru | Flag.compoundHead,
        tail = Flag.lru | Flag.compoundTail;
    Tables scan(const PageBlock[] blocks)
    {
        auto reduction = new Reduction([PfnRange(1, 40)], 1, &run);
        scope(exit) reduction.release();
        reduction.finishProcesses();
        reduction.setGroups([Cgroup("/", 1)]);
        foreach (block; blocks)
            reduction.sink(0).addBlock(block);
        return reduction.finish();
    }
    PageBlock block(ulong first, ulong[] flags, ulong[] mappings)
    {
        auto zeros = new ulong[flags.length];
        return PageBlock(first, flags, zeros, zeros, mappings);
    }
    static long[ulong] pagesByIdentity(const Tables tables)
    {
        long[ulong] result;
        foreach (ref row; tables.pages)
            result[row.key.identity] += row.amount.represented / 4096;
        return result;
    }
    static long[string] gapsOf(const Tables tables)
    {
        long[string] result;
        foreach (gap; tables.gaps)
            result[gap.reason] = gap.count;
        return result;
    }

    // A tail's own word, here the pointer `c`, says nothing.
    auto blocks = [
        block(1, [head, tail, tail, file], [a, c, c, b]),
        // The head of these is in the block before.
        block(5, [tail, tail], [c, c]),
        // A plain page is no head for a tail after it.
        block(7, [file, tail], [a, c]),
        // Neither is zero a pointer, nor a tagged or a user address.
        block(9, [file, file, file, file], [0, a | 1, 0x1000, unreadMapping]),
        block(13, [head, tail], [unreadMapping, c]),
        block(15, [head, tail], [a | 1, c]),
        // Only a head of a file has a reference to one.
        block(17, [Flag.anonymous | Flag.compoundHead, tail], [a, c]),
    ];
    auto tables = scan(blocks);
    assert(pagesByIdentity(tables) == [0UL: 13L, a: 4, b: 1]);
    assert(gapsOf(tables) == [
        "Cached pages whose file reference could not be read": 3L,
        "Cached pages without a reference to a file": 6,
        "Cached pages whose huge page starts in another part of the scan": 3,
    ], format("%s", gapsOf(tables)));

    // Without kernel memory there is nothing to say about any page.
    foreach (ref each; blocks)
        each.mappings = null;
    auto bare = scan(blocks);
    assert(pagesByIdentity(bare) == [0UL: 18L]);
    assert(bare.gaps.length == 0);
    assert(bare.physicalPages == tables.physicalPages);
}

unittest // What does not fit the join's records fails the scan with its reason.
{
    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    assertThrown(new Reduction([PfnRange(0, top + 1)], 1, &run));

    auto reduction = new Reduction([PfnRange(0, 16)], 1, &run);
    scope(exit) reduction.release();
    auto process = reduction.addProcess(JoinProcess(1));
    auto source = reduction.addMapping(process, 0, 0, "");
    reduction.sink(0).addPagemap(source, [swapWord(0, 1UL << 32)]);
    assert(collectExceptionMsg(reduction.finishProcesses()) ==
        "A swap offset is too large for the scan");
}

unittest // The limits are those of the encodings and of the kernel's types.
{
    void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    // 24 TiB of memory, and the last frame a shard's 32-bit keys reach.
    immutable frames = 24UL << 28;
    new Reduction([PfnRange(1, frames + 1)], 1, &run).release();
    new Reduction([PfnRange(0, top)], 1, &run).release();
    assertThrown(new Reduction([PfnRange(0, top + 1)], 1, &run));
    // Each range is taken as it is, not only the last one's end.
    foreach (ranges; [[PfnRange(5, 5)], [PfnRange(9, 5)], [PfnRange(1, 9), PfnRange(8, 10)],
            [PfnRange(20, 30), PfnRange(1, 9)]])
        assertThrown(new Reduction(ranges, 1, &run));

    Tables scan(ulong offset, ulong mapcount)
    {
        auto reduction = new Reduction([PfnRange(1, 2)], 1, &run);
        scope(exit) reduction.release();
        auto process = reduction.addProcess(JoinProcess(1));
        auto source = reduction.addMapping(process, 0, 0, "");
        reduction.sink(0).addPagemap(source, [1UL << 63 | 1, swapWord(30 - 8, offset)]);
        reduction.finishProcesses();
        reduction.setGroups([Cgroup("/", 1)]);
        ulong[1] flags = 0, counts = mapcount, cgroups = 0;
        auto block = PageBlock(1, flags[], counts[], cgroups[]);
        reduction.sink(0).addBlock(block);
        return reduction.finish();
    }

    auto tables = scan(uint.max, int.max);
    assert(tables.swap[0].amount == Amount(4096, 4096, 1));
    long references;
    foreach (ref row; tables.pages)
        references += row.amount.refs;
    assert(references == int.max);
    assert(collectExceptionMsg(scan(1UL << 32, 1)) == "A swap offset is too large for the scan");
    foreach (mapcount; [int.max + 1UL, ulong.max])
        assert(collectExceptionMsg(scan(0, mapcount)) ==
            "A page is mapped too many times for the scan");
}

unittest // A sum of references that does not fit is reported.
{
    auto amount = Amount(1, 1, long.max - 1);
    assert(amount.add(Amount(1, 1, 1)));
    assert(!amount.add(Amount(0, 0, 1)));
    assert(amount.refs == long.max);
}
