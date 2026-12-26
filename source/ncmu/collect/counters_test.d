module ncmu.collect.counters_test;

version (unittest):
import ncmu.collect.collector : ScanResult;
import ncmu.collect.counters;
import ncmu.collect.system;
import ncmu.model.model;
import ncmu.view.format : humanSize;
import std.algorithm : canFind, countUntil, startsWith;
import std.exception : assertThrown;
import std.format : format;
import std.string : replace;
import std.typecons : Tuple;

private enum kiB = 1024;
private enum anonymous = "Process memory (anonymous)";
private enum cached = "File data";
private enum sharedFiles = "In-memory files (tmpfs, shm)";
private enum unknown = "<unknown>";

private enum meminfo = "MemTotal: 128 kB\nMemFree: 16 kB\nAnonPages: 32 kB\n" ~
    "Active(anon): 20 kB\nInactive(anon): 24 kB\nCached: 24 kB\nBuffers: 4 kB\nShmem: 8 kB\nSwapCached: 4 kB\n" ~
    "SwapTotal: 20 kB\nSwapFree: 8 kB\nSlab: 12 kB\nPageTables: 4 kB\n" ~
    "KernelStack: 4 kB\nPercpu: 0 kB\nVmallocUsed: 12 kB\n";

private CounterSnapshot snapshot(string memory = meminfo)
{
    CounterSnapshot scan;
    scan.capturedAt = "2026-01-01T00:00:00Z";
    scan.memory = parseMeminfo(memory);
    scan.zones = parseZoneinfo("Node 0, zone DMA\n present 3\n" ~
        "Node 0, zone Normal\n present 30\n pagesets\n count: 1\n");
    scan.slabs = parseSlabinfo("slabinfo - version: 2.1\n# name ...\n" ~
        "dentry 1 32 128 32 1 : tunables 0 0 0 : slabdata 1 2 0\n");
    scan.vmalloc = parseVmallocinfo("0x10-0x20 16384 kernel_clone+0x1/0x2 pages=2\n" ~
        "0x20-0x30 8192 test_alloc+0x1/0x2 pages=1 vmalloc\n" ~
        "0x30-0x40 4096 unbacked ioremap\n");
    scan.groups = [
        Cgroup("/", 100, parseMemoryStat("anon 24576\nfile 24576\nshmem 4096\n" ~
            "swapcached 4096\nactive_anon 16384\ninactive_anon 16384\nfile_dirty 2048\nfile_writeback 1024\n"),
            parseCurrent("53248\n"), parseCurrent("12288\n"), 0, CounterState.read, CounterState.read, CounterState.read),
        Cgroup("/work", 101, parseMemoryStat("anon 12288\nfile 16384\nshmem 4096\n" ~
            "swapcached 4096\nactive_anon 8192\ninactive_anon 8192\nfile_dirty 1024\nfile_writeback 1024\n"),
            parseCurrent("28672\n"), parseCurrent("8192\n"), 0, CounterState.read, CounterState.read, CounterState.read)
    ];
    return scan;
}

private ProcessReading process(ulong pid, string unit, int anon, int file, int shmem,
    int privateClean, int privateDirty = 0, int swap = 0, int swapPss = 0)
{
    auto memory = parseSmapsRollup(format("001-002 ---p 0000 00:00 0 [rollup]\n" ~
        "Rss: 64 kB\nPss_Anon: %s kB\nPss_File: %s kB\nPss_Shmem: %s kB\n" ~
        "Private_Clean: %s kB\nPrivate_Dirty: %s kB\nSwap: %s kB\nSwapPss: %s kB\n",
        anon, file, shmem, privateClean, privateDirty, swap, swapPss));
    auto metadata = Process("worker", "worker", 0, 1000, true, unit,
        memory["Rss"], memory["Swap"]);
    return ProcessReading(pid, metadata, memory);
}

private ScanResult build(CounterSnapshot scan, long expectedKiB)
{
    auto result = buildLimitedModel(scan);
    Bytes totals;
    foreach (block; result.model.blocks)
        foreach (account; 0 .. 2)
            totals[account] += block.totals[account];
    assert(totals == [expectedKiB * kiB, expectedKiB * kiB], format("%s", totals));
    return result;
}

private alias Match = Tuple!(DimensionId, "dimension", string, "name");

private Match type(string name) { return Match(DimensionId.type, name); }
private Match unit(string name) { return Match(DimensionId.unit, name); }
private Match owner(string name) { return Match(DimensionId.process, name); }

/// Project named values without assuming block order, node IDs or row layout.
/// A type may be constant in a companion factor for marginal projections.
private Bytes measure(Model model, Match[] matches...)
{
    string nameAt(const ref Factor factor, size_t row, DimensionId dimension)
    {
        auto ref hierarchy = model.hierarchies[dimension];
        return hierarchy.names[hierarchy.valueNode(factor.columns[dimension][row])];
    }

    Bytes result;
    foreach (ref block; model.blocks)
    {
        const(Factor)* projection;
        foreach (ref factor; block.factors)
            if (factor.dimensions.canFind(matches[$ - 1].dimension))
                projection = &factor;
        if (projection is null)
            continue;

        bool matchesRow(size_t row, Match match)
        {
            if (projection.dimensions.canFind(match.dimension))
                return nameAt(*projection, row, match.dimension) == match.name;
            foreach (ref factor; block.factors)
                if (factor.dimensions.canFind(match.dimension))
                {
                    foreach (other; 0 .. factor.fair.length)
                        if (nameAt(factor, other, match.dimension) != match.name)
                            return false;
                    return true;
                }
            return false;
        }
        foreach (row; 0 .. projection.fair.length)
        {
            import std.algorithm : all;

            if (matches.all!(match => matchesRow(row, match)))
            {
                result[0] += projection.fair[row];
                result[1] += projection.represented[row];
            }
        }
    }
    return result;
}

private Bytes kb(long fair, long represented)
{
    return [fair * kiB, represented * kiB];
}

private void assertOmitted(ScanResult result, long fair = 0, long represented = 0)
{
    import std.algorithm : filter;
    import std.array : array;

    auto messages = result.limitations.filter!(s => s.startsWith("Some process memory could not be assigned ")).array;
    if (fair || represented)
    {
        assert(messages.length == 1, format("%s", messages));
        assert(messages[0].canFind(format(": %s by fair share, %s as represented.",
            humanSize(fair * kiB), humanSize(represented * kiB))), messages[0]);
        assert(result.model.provenance.canFind(messages[0]));
    }
    else
        assert(messages.length == 0);
}

unittest // Normal counters without optional fields.
{
    auto scan = snapshot();
    scan.processes = [process(7, "/work", 8, 6, 4, 9, 3, 5, 3)];
    auto result = build(scan, 144);
    auto model = result.model;
    assert(measure(model, type("Reserved at boot")) == kb(4, 4));
    assert(measure(model, type("held by per-CPU lists")) == kb(4, 4));
    assert(measure(model, type("Unexplained")) == kb(16, 16));
    assert(measure(model, type("dentry")) == kb(8, 8));
    assert(measure(model, type("cached thread stacks")) == kb(4, 4));
    assert(measure(model, type("test_alloc")) == kb(4, 4));
    assert(measure(model, type(anonymous), unit("<root>")) == kb(12, 12));
    assert(measure(model, type(anonymous), unit("work"), owner("worker (7)")) == kb(8, 8));
    assert(measure(model, type(anonymous), unit("work"), owner(unknown)) == kb(4, 4));
    assert(measure(model, type(cached), unit("work"), Match(DimensionId.state, "clean")) == kb(10, 10));
    assert(measure(model, type(cached), unit("work"), Match(DimensionId.state, "dirty")) == kb(1, 1));
    assert(measure(model, type(cached), unit("work"), Match(DimensionId.state, "writeback")) == kb(1, 1));
    assert(measure(model, type(cached), owner("worker (7)")) == kb(6, 4));
    assert(measure(model, type(sharedFiles), owner("worker (7)")) == kb(4, 0));
    assert(measure(model, type("Logical swap"), owner("worker (7)")) == kb(3, 1));
    assert(measure(model, type("Logical swap"), owner(unknown)) == kb(9, 11));
    assertOmitted(result);
}

unittest // Rows that the limited view cannot resolve say why.
{
    auto scan = snapshot();
    scan.processes = [process(7, "/work", 8, 6, 4, 9, 3, 5, 3)];
    auto model = build(scan, 144).model;
    string note(HierarchyId id, string name)
    {
        auto hierarchy = &model.hierarchies[id];
        return hierarchy.notes.get(cast(uint) hierarchy.names.countUntil(name), null);
    }

    foreach (id; [HierarchyId.process, HierarchyId.program])
        assert(note(id, unknown).canFind("Without root"));
    assert(note(HierarchyId.unit, unknown).canFind("cgroup"));
    assert(note(HierarchyId.file, "<not identified>").canFind("files"));
    foreach (name; [anonymous, cached, sharedFiles])
        assert(note(HierarchyId.type, name).canFind("estimate"));
    assert(note(HierarchyId.state, "writeback").canFind("swapped out"));

    scan.root = true;
    scan.processes = null;
    model = build(scan, 144).model;
    assert(!note(HierarchyId.process, unknown).canFind("Without root"));
    assert(!note(HierarchyId.type, anonymous).length);
}

unittest // With no swap, there is no logical swap attribution.
{
    auto result = build(snapshot(meminfo.replace("SwapTotal: 20", "SwapTotal: 0")
        .replace("SwapFree: 8", "SwapFree: 0").replace("SwapCached: 4", "SwapCached: 0")), 132);
    assert(!result.model.hierarchies[HierarchyId.type].names.canFind("Logical swap"));
    assert(parseSwaps("Filename Type Size Used Priority\n").length == 0);
}

unittest // Physical zswap pool is distinct from compressed logical swap.
{
    auto scan = snapshot(meminfo ~ "Zswap: 2 kB\nZswapped: 6 kB\n");
    scan.groups[0].zswapCurrent = parseCurrent("2048\n");
    scan.groups[0].memoryStat["zswapped"] = 6 * kiB;
    scan.groups[1].zswapCurrent = parseCurrent("1024\n");
    scan.groups[1].memoryStat["zswapped"] = 4 * kiB;
    auto model = build(scan, 144).model;
    assert(measure(model, type("Zswap pool (holds compressed swap)"), unit("work")) == kb(1, 1));
    assert(measure(model, Match(DimensionId.location, "Compressed in RAM"), unit("work")) == kb(4, 4));
    assert(measure(model, Match(DimensionId.location, "On swap device"), unit("work")) == kb(4, 4));
    assert(measure(model, Match(DimensionId.location, "Compressed in RAM")) == kb(6, 6));
    assert(measure(model, Match(DimensionId.location, "On swap device")) == kb(6, 6));
}

unittest // Zswap participates in overshoot deductions even when its row vanishes.
{
    import ncmu.collect.common : overshootNote;

    enum label = "Zswap pool (holds compressed swap)";
    auto scan = snapshot(meminfo.replace("MemTotal: 128", "MemTotal: 112") ~ "Zswap: 512 kB\n");
    auto model = build(scan, 144).model;
    assert(measure(model, type(label)) == kb(0, 0));
    assert(model.provenance.canFind(label ~ ": " ~ overshootNote(512 * kiB)));
}

unittest // Missing services keep the type totals and explain the remainder.
{
    auto v1 = parseCgroupMount("1 0 0:1 / /sys/fs/cgroup rw - cgroup cgroup rw\n");
    auto absent = parseCgroupMount("1 0 0:1 / /proc rw - proc proc rw\n");
    assert(v1.v1 && v1.path.length == 0);
    assert(!absent.v1 && absent.path.length == 0);
    foreach (reason; ["Services are not identified: the system uses cgroup v1.",
            "Services are not identified: no cgroup v2 mount was found.",
            "Services are not identified: the cgroup v2 tree has no memory counters."])
    {
        auto scan = snapshot();
        scan.groups = [];
        scan.serviceLimitation = reason;
        scan.processes = [process(7, "/missing", 8, 0, 0, 6)];
        auto result = build(scan, 144);
        assert(result.limitations.canFind(reason));
        assert(measure(result.model, type(anonymous), unit("<service not identified>")) == kb(32, 32));
        assert(measure(result.model, type(anonymous), unit("<service not identified>"),
            owner("worker (7)")) == kb(8, 6));
    }
}

unittest // Excess is deducted from the largest kernel figure and explained.
{
    auto result = build(snapshot(meminfo.replace("Slab: 12", "Slab: 100")), 144);
    auto ref hierarchy = result.model.hierarchies[HierarchyId.type];
    import std.algorithm : countUntil;
    auto node = hierarchy.names.countUntil("Object caches (slab)");
    assert(node >= 0);
    assert(hierarchy.notes[cast(uint) node].canFind("72.0 KiB"));
    assert(measure(result.model, type("dentry")) == kb(8, 8));
    assert(measure(result.model, type(anonymous)) == kb(32, 32));
    assert(!hierarchy.names.canFind("Unexplained"));
}

unittest // Private bytes are assigned in order and cannot exceed summed PSS.
{
    auto scan = snapshot();
    scan.processes = [process(7, "/work", 3, 4, 2, 8, 4)];
    auto result = build(scan, 144);
    assert(measure(result.model, type(anonymous), owner("worker (7)")) == kb(3, 3));
    assert(measure(result.model, type(cached), owner("worker (7)")) == kb(4, 4));
    assert(measure(result.model, type(sharedFiles), owner("worker (7)")) == kb(2, 2));
    assertOmitted(result, 0, 3);
}

unittest // One process cannot borrow anonymous capacity from another service.
{
    auto scan = snapshot();
    scan.processes = [process(7, "/work", 20, 0, 0, 4), process(8, "/", 4, 0, 0, 4)];
    auto result = build(scan, 144);
    assert(measure(result.model, type(anonymous)) == kb(32, 32));
    assert(measure(result.model, type(anonymous), unit("work")) == kb(12, 12));
    assert(measure(result.model, type(anonymous), unit("work"), owner("worker (7)")) == kb(12, 4));
    assert(measure(result.model, type(anonymous), unit("work"), owner(unknown)) == kb(0, 8));
    assert(measure(result.model, type(anonymous), unit("<root>"), owner("worker (8)")) == kb(4, 4));
    assert(measure(result.model, type(anonymous), unit("<root>"), owner(unknown)) == kb(8, 8));
    assertOmitted(result, 8, 0);
}

unittest // Individually fitting claims can jointly exceed an anonymous cell.
{
    auto scan = snapshot();
    scan.processes = [process(8, "/work", 8, 0, 0, 8), process(7, "/work", 8, 0, 0, 6)];
    auto result = build(scan, 144);
    assert(measure(result.model, type(anonymous), unit("work")) == kb(12, 12));
    assert(measure(result.model, type(anonymous), unit("work"), owner("worker (7)")) == [6144, 5266]);
    assert(measure(result.model, type(anonymous), unit("work"), owner("worker (8)")) == [6144, 7022]);
    assert(measure(result.model, type(anonymous), unit("<root>"), owner(unknown)) == kb(12, 12));
    assertOmitted(result, 4, 2);
}

unittest // File and shared attribution are capped independently of service charges.
{
    auto scan = snapshot();
    scan.processes = [process(7, "/unreadable", 0, 20, 8, 28),
        process(8, "/unreadable", 0, 20, 8, 24)];
    auto result = build(scan, 144);
    auto model = result.model;
    assert(measure(model, type(cached)) == kb(20, 20));
    assert(measure(model, type(sharedFiles)) == kb(8, 8));
    assert(measure(model, type(cached), unit("work")) == kb(12, 12));
    assert(measure(model, type(sharedFiles), unit("work")) == kb(4, 4));
    assert(measure(model, type(cached), owner("worker (7)")) == kb(10, 10));
    assert(measure(model, type(cached), owner("worker (8)")) == kb(10, 10));
    assert(measure(model, type(sharedFiles), owner("worker (7)")) == [4096, 5461]);
    assert(measure(model, type(sharedFiles), owner("worker (8)")) == [4096, 2731]);
    assert(measure(model, type(cached), owner(unknown)) == kb(0, 0));
    assert(measure(model, type(sharedFiles), owner(unknown)) == kb(0, 0));
    assertOmitted(result, 28, 24);
}

unittest // Parsers preserve escaped paths and signed swap priorities.
{
    auto mount = parseCgroupMount("1 0 0:1 /slice /nested rw - cgroup2 cgroup rw\n" ~
        "2 0 0:1 / /sys/fs/my\\040groups rw - cgroup2 cgroup rw\n");
    assert(mount.path == "/sys/fs/my groups" && mount.root == "/" && !mount.v1);
    assert(parseProcessCgroup("1:name=/legacy\n0::/work\n") == "/work");
    auto swap = parseSwaps("Filename Type Size Used Priority\n/swap\\040file file 20 12 -2\n");
    assert(swap == [SwapDevice("/swap file", "file", 20 * kiB, 12 * kiB, -2)]);
}

unittest // Bad required counters must fail rather than becoming zero.
{
    foreach (invalid; ["", "MemTotal: abc kB\n", "MemTotal: 128\n",
            "MemTotal: 128 MB\n", "MemTotal: 9223372036854775807 kB\n"])
        assertThrown(parseMeminfo(meminfo.replace("MemTotal: 128 kB\n", invalid)));
    assertThrown(parseZoneinfo("Node 0, zone DMA\n present 5 pages\n"));
    assertThrown(parseSmapsRollup("001-002 ---p 0000 00:00 0 [rollup]\nRss: 3 kB\n"));
    assertThrown(parseMemoryStat("anon -4\n"));
    assertThrown(parseCurrent("4 kB\n"));
}

unittest // Proc path bytes cannot create extra fields or records.
{
    foreach (bytes; ["\r", "\u2028", "\u00a0", "\xff"])
    {
        auto path = "/test" ~ bytes ~ "name";
        ulong uid;
        assert(parseProcessUid("Name:\tname" ~ bytes ~ "Uid:\t42\nUid:\t7\t7\t7\t7\n", uid));
        assert(uid == 7);
        assert(parseProcessCgroup("0::" ~ path ~ "\n") == path);
        auto mount = parseCgroupMount("1 0 0:1 " ~ path ~ " " ~ path ~ " rw - cgroup2 cgroup rw\n");
        assert(mount.path == path && mount.root == path);
        auto swaps = parseSwaps("Filename Type Size Used Priority\n" ~ path ~
            "\tfile\t8\t4\t-2\n");
        assert(swaps.length == 1 && swaps[0].path == path);
        auto slabs = parseSlabinfo("slabinfo - version: 2.1\n# name ...\n" ~ path ~
            " 1 32 128 32 1 : tunables 0 0 0 : slabdata 1 2 0\n");
        assert(slabs[path] == 8192);
        auto vmalloc = parseVmallocinfo("0x10-0x20 8192 " ~ path ~ "+0x1/0x2 pages=1 vmalloc\n");
        assert(vmalloc[path] == 4096);
        auto scan = snapshot();
        scan.groups[1].path = path;
        scan.processes = [process(7, path, 4, 0, 0, 4)];
        auto result = build(scan, 144);
        assert(measure(result.model, type(anonymous), unit(path[1 .. $]),
            owner("worker (7)")) == kb(4, 4));
    }
}

private void assertAnonServices(Model baseline, Model actual)
{
    const names = baseline.hierarchies[HierarchyId.unit].names;
    assert(actual.hierarchies[HierarchyId.unit].names == names);
    foreach (name; names[1 .. $])
        assert(measure(baseline, type(anonymous), unit(name)) ==
            measure(actual, type(anonymous), unit(name)), name);
}

unittest // Unresolved memberships can use only the counter-derived unknown cell.
{
    enum limitation = "Services of some processes could not be identified.";
    foreach (root, path; ["/": "/../other", "/../..": "/"])
    {
        auto scan = snapshot();
        scan.mountRoot = root;
        scan.groups[0].memoryStat["anon"] = 20 * kiB;
        auto baseline = build(scan, 144);
        assert(!baseline.limitations.canFind(limitation));

        foreach (claim, fitted; [0: 0, 4: 4, 14: 12])
        {
            scan.processes = [process(7, path, claim, 0, 0, claim)];
            auto result = build(scan, 144);
            assert(7UL in result.model.processes);
            assertAnonServices(baseline.model, result.model);
            if (claim == 0)
                assert(baseline.model.blocks == result.model.blocks);
            assert(measure(result.model, type(anonymous), unit(unknown),
                owner("worker (7)")) == kb(fitted, fitted));
            assert(measure(result.model, type(anonymous), unit("<root>"),
                owner(unknown)) == kb(8, 8));
            assert(measure(result.model, type(anonymous), unit(unknown),
                owner(unknown)) == kb(12 - fitted, 12 - fitted));
            assert(result.limitations.canFind(limitation));
            assertOmitted(result, claim - fitted, claim - fitted);
        }
    }
}

unittest // A counter-derived unknown cell of size zero has no row for a claim.
{
    foreach (anonKiB; [32, 0])
    {
        auto scan = snapshot();
        scan.memory["AnonPages"] = anonKiB * kiB;
        scan.groups[0].memoryStat["anon"] = 32 * kiB;
        auto baseline = build(scan, 144);
        scan.processes = [process(7, "/../other", 4, 0, 0, 4)];
        auto result = build(scan, 144);
        assertAnonServices(baseline.model, result.model);
        assert(measure(result.model, type(anonymous), unit(unknown)) == kb(0, 0));
        assert(measure(result.model, type(anonymous), owner("worker (7)")) == kb(0, 0));
        assertOmitted(result, 4, 4);
    }
}

unittest // Subdirectory mounts resolve only visible memberships; known subgroups can inherit.
{
    auto scan = snapshot();
    scan.mountRoot = "/scope";
    scan.groups ~= Cgroup("/work/inherited");
    auto baseline = build(scan, 144);
    scan.processes = [process(7, "/scope/work/inherited", 4, 0, 0, 4),
        process(8, "/scope/work/gone", 4, 0, 0, 4),
        process(9, "/scope-other/work", 4, 0, 0, 4),
        process(10, "/scope", 4, 0, 0, 4)];
    auto result = build(scan, 144);
    assertAnonServices(baseline.model, result.model);
    assert(measure(result.model, type(anonymous), unit("work"), owner("worker (7)")) == kb(4, 4));
    assert(measure(result.model, type(anonymous), unit("<root>"), owner("worker (10)")) == kb(4, 4));
    foreach (name; ["worker (8)", "worker (9)"])
        assert(measure(result.model, type(anonymous), unit(unknown), owner(name)) == kb(4, 4));
    assert(result.limitations.canFind("Services of some processes could not be identified."));
    assertOmitted(result);
}

unittest // Reducing active stacks does not manufacture cached stacks.
{
    auto scan = snapshot(meminfo.replace("KernelStack: 4", "KernelStack: 40")
        .replace("VmallocUsed: 12", "VmallocUsed: 48"));
    scan.vmalloc["kernel_clone"] = 40 * kiB;
    auto model = build(scan, 144).model;
    assert(measure(model, type("Thread stacks")) == kb(20, 20));
    assert(!model.hierarchies[HierarchyId.type].names.canFind("cached thread stacks"));
    assert(measure(model, type("test_alloc")) == kb(4, 4));
}

unittest // Swap cache accounts only for anonymous-list pages beyond mapped anonymous and shared pages.
{
    foreach (activeKiB, expectedKiB; [12: 0, 18: 2, 28: 4])
    {
        auto scan = snapshot();
        scan.memory["Active(anon)"] = activeKiB * kiB;
        auto model = build(scan, 144).model;
        assert(measure(model, type(anonymous)) == kb(32, 32));
        assert(measure(model, type("Swap cache")) == kb(expectedKiB, expectedKiB));
        assert(measure(model, type("Swap cache"), unit("work")) == kb(0, 0));
        assert(measure(model, type("Swap cache"), unit("<root>")) == kb(expectedKiB, expectedKiB));
        assert(measure(model, type(cached), unit("work")) == kb(12, 12));
        assert(measure(model, type("Unexplained")) == kb(20 - expectedKiB, 20 - expectedKiB));
    }

    auto scan = snapshot();
    scan.groups[1].memoryStat["active_anon"] += 8 * kiB;
    auto model = build(scan, 144).model;
    assert(measure(model, type("Swap cache"), unit("work")) == kb(4, 4));
    assert(measure(model, type("Swap cache"), unit("<root>")) == kb(0, 0));
}

unittest // Each memory type retains its own counter-derived size.
{
    auto scan = snapshot(meminfo.replace("Percpu: 0 kB", "Percpu: 1 kB") ~ "SecPageTables: 2 kB\n" ~
        "GPUActive: 2 kB\nHugetlb: 3 kB\nZswap: 2 kB\n");
    auto model = build(scan, 144).model;
    immutable direct = [
        "Buddy allocator": 16, anonymous: 32, cached: 20, sharedFiles: 8, "Swap cache": 4,
        "Page tables": 4, "VM guest / secondary page tables": 2, "Thread stacks": 4,
        "Per-CPU data": 1, "Graphics driver (GPU)": 2, "Huge page pool": 3,
        "Zswap pool (holds compressed swap)": 2, "held by per-CPU lists": 4,
        "Reserved at boot": 4, "Unexplained": 6, "Logical swap": 12,
    ];
    foreach (name, amount; direct)
        assert(measure(model, type(name)) == kb(amount, amount), name);

    auto ref hierarchy = model.hierarchies[HierarchyId.type];
    foreach (name, amount; ["Object caches (slab)": 12, "vmalloc areas": 8])
    {
        auto node = hierarchy.names.countUntil(name);
        assert(node >= 0);
        Bytes total;
        foreach (ref block; model.blocks)
            foreach (ref factor; block.factors)
                if (factor.dimensions.canFind(DimensionId.type))
                    foreach (row, value; factor.columns[DimensionId.type])
                        if (hierarchy.parents[value] == node)
                        {
                            total[0] += factor.fair[row];
                            total[1] += factor.represented[row];
                        }
        assert(total == kb(amount, amount), name);
    }
}

unittest // Unreadable stat and directories poison ancestors without poisoning siblings.
{
    foreach (directoryUnreadable; [false, true])
    {
        auto scan = snapshot();
        scan.groups[1].memoryState = CounterState.unreadable;
        if (directoryUnreadable)
            scan.groups[1].swapState = scan.groups[1].zswapState = CounterState.unreadable;
        auto sibling = Cgroup("/sibling");
        sibling.memoryState = CounterState.read;
        sibling.memoryStat = ["anon": 4L * kiB];
        scan.groups ~= sibling;
        scan.groups ~= Cgroup("/work/inherited");
        scan.processes = [process(7, "/work/inherited", 4, 0, 0, 4)];
        auto result = build(scan, 144);
        assert(measure(result.model, type(anonymous), unit("<root>")) == kb(0, 0));
        assert(measure(result.model, type(anonymous), unit("sibling")) == kb(4, 4));
        assert(measure(result.model, type(anonymous), unit(unknown)) == kb(28, 28));
        assert(measure(result.model, type(anonymous), unit(unknown),
            owner("worker (7)")) == kb(4, 4));
        assert(result.limitations.canFind("Services of some processes could not be identified."));
    }
}

unittest // Each unreadable swap counter affects only its own attribution.
{
    auto scan = snapshot(meminfo ~ "Zswap: 2 kB\nZswapped: 6 kB\n");
    scan.groups[0].zswapCurrent = 2 * kiB;
    scan.groups[0].memoryStat["zswapped"] = 6 * kiB;
    scan.groups[1].memoryStat["zswapped"] = 4 * kiB;
    scan.groups[1].zswapState = CounterState.unreadable;
    scan.groups[1].swapState = CounterState.unreadable;
    auto model = build(scan, 144).model;
    assert(measure(model, type("Zswap pool (holds compressed swap)"), unit(unknown)) == kb(2, 2));
    assert(measure(model, Match(DimensionId.location, "On swap device"), unit(unknown)) == kb(6, 6));
    assert(measure(model, Match(DimensionId.location, "Compressed in RAM"), unit("work")) == kb(4, 4));
    assert(measure(model, type(anonymous), unit("<root>")) == kb(12, 12));
}

unittest // An absent controller can inherit; a vanished child has no counter to subtract.
{
    foreach (absent; [true, false])
    {
        auto scan = snapshot();
        scan.groups = scan.groups[0 .. 1];
        if (absent)
            scan.groups ~= Cgroup("/work");
        scan.processes = [process(7, "/work", 4, 0, 0, 4)];
        auto result = build(scan, 144);
        assert(measure(result.model, type(anonymous), unit("<root>")) == kb(24, 24));
        assert(measure(result.model, type(anonymous), unit("<root>"),
            owner("worker (7)")) == (absent ? kb(4, 4) : kb(0, 0)));
        assert(measure(result.model, type(anonymous), unit(unknown),
            owner("worker (7)")) == (absent ? kb(0, 0) : kb(4, 4)));
    }
}
