module ncmu.collect.counters;

import core.int128 : Cent, mul, udiv;
import ncmu.collect.collector : Gap, ScanResult;
import ncmu.collect.common;
import ncmu.collect.system : Cgroup, Counters, CounterState, ZoneInfo, mountMembership, plus, splitBytes, stackCallers;
import ncmu.model.build : ModelBuilder;
import ncmu.model.model;
import ncmu.view.format : humanSize;
import std.algorithm : clamp, fold, max, min, sort, sum;
import std.conv : to;
import std.exception : enforce;
import std.format : format;

struct ProcessReading
{
    ulong pid;
    Process process;
    Counters memory;
    ulong startTicks;
}

struct CounterSnapshot
{
    string capturedAt;
    bool root;
    /// Why root gets this view and not the full scan.
    string obstacle;
    Counters memory;
    ZoneInfo zones;
    Counters slabs, vmalloc;
    Cgroup[] groups;
    string mountRoot = "/";
    string serviceLimitation;
    ProcessReading[] processes;
    string[] limitations;
    Gap[] gaps;
}

private enum Kind
{
    free, anonymous, cached, sharedFiles, swapCache, slab, tables, secondaryTables,
    stacks, perCpu, vmalloc, gpu, huge, zswap, pageLists, boot, unexplained
}

private struct Category
{
    string parent, label, stat, term;
    long bytes;
}

private Category[Kind.max + 1] categories(const CounterSnapshot scan)
{
    auto m = scan.memory;
    alias K = Kind;
    Category[K.max + 1] kinds;
    kinds[K.free] = Category("Free", "Buddy allocator", "", "meminfo MemFree", m["MemFree"]);
    kinds[K.anonymous] = Category("", "Process memory (anonymous)", "anon",
        "meminfo AnonPages", m["AnonPages"]);
    kinds[K.cached] = Category("Cached files", "File data", "file",
        "meminfo Cached + Buffers - Shmem", max(0, plus(m["Cached"], m["Buffers"]) - m["Shmem"]));
    kinds[K.sharedFiles] = Category("", "In-memory files (tmpfs, shm)", "shmem",
        "meminfo Shmem", m["Shmem"]);
    kinds[K.swapCache] = Category(kinds[K.anonymous].label, "Swap cache", "swapcached",
        "meminfo Active(anon) + Inactive(anon) - AnonPages - Shmem, between 0 and SwapCached",
        clamp(plus(plus(m["Active(anon)"], m["Inactive(anon)"]) - m["AnonPages"], -m["Shmem"]),
            0L, m["SwapCached"]));
    kinds[K.slab] = Category("Kernel", "Object caches (slab)", "slab",
        "meminfo Slab; /proc/slabinfo", m["Slab"]);
    kinds[K.tables] = Category("Kernel", "Page tables", "pagetables", "meminfo PageTables", m["PageTables"]);
    kinds[K.secondaryTables] = Category("Kernel", "VM guest / secondary page tables", "sec_pagetables",
        "meminfo SecPageTables", m.get("SecPageTables", 0));
    kinds[K.stacks] = Category("Kernel", "Thread stacks", "kernel_stack", "meminfo KernelStack", m["KernelStack"]);
    kinds[K.perCpu] = Category("Kernel", "Per-CPU data", "percpu", "meminfo Percpu", m["Percpu"]);
    kinds[K.vmalloc] = Category("Kernel", "vmalloc areas", "vmalloc",
        "meminfo VmallocUsed less KernelStack; /proc/vmallocinfo", max(0, m["VmallocUsed"] - m["KernelStack"]));
    kinds[K.gpu] = Category("Kernel", "Graphics driver (GPU)", "gpu", "meminfo GPUActive", m.get("GPUActive", 0));
    kinds[K.huge] = Category("Kernel", "Huge page pool", "hugetlb", "meminfo Hugetlb", m.get("Hugetlb", 0));
    kinds[K.zswap] = Category("", "Zswap pool (holds compressed swap)", "", "meminfo Zswap", m.get("Zswap", 0));
    kinds[K.pageLists] = Category("Free", "held by per-CPU lists", "", "/proc/zoneinfo count", scan.zones.perCpu);
    kinds[K.boot] = Category("", "Reserved at boot", "", "/proc/zoneinfo present less meminfo MemTotal",
        scan.zones.present - m["MemTotal"]);
    kinds[K.unexplained] = Category("", "Unexplained");
    enforce(kinds[K.boot].bytes >= 0, "Present memory is smaller than MemTotal");
    return kinds;
}

/// Cap the weights proportionally, preserving input order for cumulative rounding.
long[] capWeights(const long[] weights, long size)
{
    // The weights are nonnegative, so no partial sum below exceeds the total.
    auto total = fold!plus(weights, 0L);
    auto result = weights.dup;
    if (total <= size)
        return result;
    ulong previous, cumulative;
    Cent share = { lo: cast(ulong) size };
    Cent divisor = { lo: cast(ulong) total };
    foreach (i, weight; weights)
    {
        cumulative += weight;
        Cent prefix = { lo: cumulative };
        auto fitted = udiv(mul(prefix, share), divisor).lo;
        result[i] = cast(long)(fitted - previous);
        previous = fitted;
    }
    return result;
}

private struct Cell
{
    uint unit, state;
    long bytes;
}

private struct Claim
{
    uint process;
    Bytes bytes;
}

private enum dims = [DimensionId.type, DimensionId.location, DimensionId.unit,
    DimensionId.process, DimensionId.file, DimensionId.state];

private struct Assembly
{
    ModelBuilder builder;
    uint ram, unitUnknown, unitOutside, processUnknown, processOutside, unowned;
    uint fileUnknown, fileOutside, stateOutside;
    uint[3] cachedStates;
    uint[] processValues;
    uint[] units;
    GroupTree tree;
    long omittedFair, omittedPrivate;

    uint node(HierarchyId id, string name, Role role = Role.ordinary, uint parent = 0)
    {
        return builder.internNode(id, parent, name, role);
    }

    uint processValue(uint process, uint program)
    {
        auto a = builder.addLeafValue(HierarchyId.process, process);
        auto b = builder.addLeafValue(HierarchyId.program, program);
        assert(a == b);
        return a;
    }

    uint processRemainder(string name, Role role)
    {
        return processValue(node(HierarchyId.process, name, role), node(HierarchyId.program, name, role));
    }

    void init(const CounterSnapshot scan)
    {
        setUpHierarchies(builder);

        ram = node(HierarchyId.location, "RAM");
        unitOutside = node(HierarchyId.unit, "<n/a>", Role.outside);
        unitUnknown = scan.serviceLimitation.length
            ? node(HierarchyId.unit, "<service not identified>", Role.remainder)
            : node(HierarchyId.unit, "<unknown>", Role.remainder);
        builder.setNote(HierarchyId.unit, unitUnknown, scan.serviceLimitation.length
            ? scan.serviceLimitation
            : "The cgroup counters do not say which service this memory belongs to.");
        processOutside = processRemainder("<none>", Role.outside);
        unowned = processRemainder("<not owned by a process>", Role.outside);
        foreach (id; [HierarchyId.process, HierarchyId.program])
        {
            auto idNode = node(id, "<not owned by a process>", Role.outside);
            builder.setNote(id, idNode, "The kernel records no owning process for this memory.");
        }
        processUnknown = processRemainder("<unknown>", Role.remainder);
        immutable unread = "The limited view could not tell which process this memory belongs to." ~
            (scan.root ? "" : " Without root, other users' processes cannot be read.");
        foreach (id; [HierarchyId.process, HierarchyId.program])
            builder.setNote(id, node(id, "<unknown>", Role.remainder), unread);
        fileOutside = node(HierarchyId.file, "<none>", Role.outside);
        fileUnknown = node(HierarchyId.file, "<not identified>", Role.remainder);
        builder.setNote(HierarchyId.file, fileUnknown,
            "The limited view cannot tell which files hold this memory.");
        stateOutside = node(HierarchyId.state, "<n/a>", Role.outside);
        foreach (i, state; ["clean", "dirty", "writeback"])
            cachedStates[i] = node(HierarchyId.state, state);
        builder.setNote(HierarchyId.state, cachedStates[2],
            "Data being written out. This can include data being swapped out.");


        tree = GroupTree(scan.groups);
        foreach (ref group; scan.groups)
        {
            uint unit;
            foreach (part; unitPath(group.path))
                unit = node(HierarchyId.unit, part, Role.ordinary, unit);
            units ~= unit;
        }

        // Collect the names before constructing the two projections of the same PIDs.
        size_t[string] programCounts;
        foreach (ref reading; scan.processes)
        {
            ++programCounts[reading.process.program];
            builder.addProcess(reading.pid, reading.process);
        }
        uint[] processNodes = new uint[scan.processes.length];
        string pidName(size_t index)
        {
            auto reading = &scan.processes[index];
            return format("%s (%s)", reading.process.program, reading.pid);
        }
        auto ancestry = ProcessAncestry(scan.processes);
        foreach (index; ancestry.order)
        {
            auto parent = ancestry.parents[index];
            processNodes[index] = node(HierarchyId.process, pidName(index), Role.ordinary,
                parent == size_t.max ? 0 : processNodes[parent]);
        }
        foreach (i, ref reading; scan.processes)
        {
            auto program = reading.process.program;
            auto group = node(HierarchyId.program, format("%s ×%s", program, programCounts[program]));
            processValues ~= processValue(processNodes[i],
                node(HierarchyId.program, pidName(i), Role.ordinary, group));
        }
    }

    Cell[] fitUnits(long size, const long[] weights, uint state)
    {
        Cell[] cells;
        auto fitted = capWeights(weights, size);
        foreach (i, value; fitted)
            if (value)
                cells ~= Cell(units[i], state, value);
        auto rest = size - fitted.sum;
        if (rest)
            cells ~= Cell(unitUnknown, state, rest);
        return cells;
    }

    Cell[] cellsFor(Kind kind, const Category category)
    {
        alias K = Kind;
        if (kind == K.free || kind == K.pageLists || kind == K.boot || kind == K.unexplained)
            return [Cell(unitOutside, stateOutside, category.bytes)];
        if (kind == K.cached)
        {
            auto clean = new long[units.length];
            auto dirty = new long[units.length];
            auto writeback = new long[units.length];

            // __swap_cache_add_folio updates NR_FILE_PAGES only on the node.
            auto cache = tree.exclusive((const ref Cgroup g) =>
                max(0, g.memoryStat.get("file", 0) - g.memoryStat.get("shmem", 0)));
            auto rawDirty = tree.exclusive((const ref Cgroup g) => g.memoryStat.get("file_dirty", 0));
            auto rawWriteback = tree.exclusive((const ref Cgroup g) => g.memoryStat.get("file_writeback", 0));
            long[] weights;
            foreach (i, bytes; cache)
            {
                writeback[i] = min(bytes, rawWriteback[i]);
                dirty[i] = min(bytes - writeback[i], rawDirty[i]);
                clean[i] = bytes - writeback[i] - dirty[i];
                weights ~= [clean[i], dirty[i], writeback[i]];
            }
            auto capped = capWeights(weights, category.bytes);
            Cell[] cells;
            foreach (i, bytes; capped)
                if (bytes)
                    cells ~= Cell(units[i / 3], cachedStates[i % 3], bytes);
            auto rest = category.bytes - capped.sum;
            if (rest)
                cells ~= Cell(unitUnknown, stateOutside, rest);
            return cells;
        }
        long[] weights;
        if (kind == K.zswap)
            weights = tree.exclusive((const ref Cgroup g) => g.zswapCurrent,
                (const ref Cgroup g) => g.zswapState);
        else if (kind == K.swapCache)
            weights = tree.exclusive((const ref Cgroup g) => clamp(
                plus(plus(g.memoryStat.get("active_anon", 0),
                    g.memoryStat.get("inactive_anon", 0)) - g.memoryStat.get("anon", 0),
                    -g.memoryStat.get("shmem", 0)),
                0L, g.memoryStat.get("swapcached", 0)));
        else
            weights = tree.exclusive((const ref Cgroup g) => g.memoryStat.get(category.stat, 0));
        return fitUnits(category.bytes, weights, stateOutside);
    }

    void fitClaims(long size, const Claim[] claims, void delegate(uint, Bytes) row)
    {
        Bytes[] fitted = new Bytes[claims.length];
        Bytes rest;
        foreach (account; 0 .. 2)
        {
            long[] weights = new long[claims.length];
            foreach (i, ref claim; claims)
                weights[i] = claim.bytes[account];
            auto values = capWeights(weights, size);
            auto attributed = values.sum;
            rest[account] = size - attributed;
            auto omitted = account == Accounting.fair ? &omittedFair : &omittedPrivate;
            *omitted = plus(*omitted, weights.sum - attributed);
            foreach (i, amount; values)
                fitted[i][account] = amount;
        }
        foreach (i, bytes; fitted)
            if (bytes[0] || bytes[1])
                row(claims[i].process, bytes);
        if (rest[0] || rest[1])
            row(processUnknown, rest);
    }

    void addDetail(string source, uint type, long size, const Cell[] cells,
        const Counters detail, bool slab)
    {
        auto block = builder.addBlock(source, [size, size]);
        auto place = builder.addFactor(block, slab
            ? [DimensionId.location, DimensionId.unit, DimensionId.process, DimensionId.state]
            : [DimensionId.location, DimensionId.unit, DimensionId.process, DimensionId.state, DimensionId.file]);
        auto types = builder.addFactor(block, slab
            ? [DimensionId.type, DimensionId.file] : [DimensionId.type]);
        foreach (cell; cells)
        {
            uint[] tuple = [ram, cell.unit, unowned, cell.state];
            if (!slab)
                tuple ~= fileOutside;
            builder.addRow(block, place, tuple, [cell.bytes, cell.bytes]);
        }
        auto names = detail.keys;
        names.sort;
        long[] weights;
        foreach (name; names)
            weights ~= detail[name];
        auto fitted = capWeights(weights, size);
        void row(uint typ, long bytes)
        {
            builder.addRow(block, types, slab ? [typ, fileOutside] : [typ], [bytes, bytes]);
        }
        foreach (i, name; names)
            if (fitted[i])
            {
                auto child = node(HierarchyId.type, name, Role.ordinary, type);
                if (slab && name == "dentry")
                    builder.setHints(child, [HierarchyId.file]);
                if (!slab && name == "cached thread stacks")
                    builder.setNote(HierarchyId.type, child,
                        "Stacks of exited threads the kernel keeps for reuse. Stacks in use are counted as thread stacks.");
                row(child, fitted[i]);
            }
        auto rest = size - fitted.sum;
        if (rest)
            row(node(HierarchyId.type, "<unknown>", Role.remainder, type), rest);
    }
}

/// The first line of what a scan of counters cannot show: `obstacle` is why
/// root gets one.
string limitedHeadline(bool root, string obstacle)
{
    return root
        ? "Limited view: " ~ obstacle
        : "Limited view: run with sudo for files and all processes";
}

ScanResult buildLimitedModel(CounterSnapshot scan)
{
    alias K = Kind;
    ScanResult result;
    result.headline = limitedHeadline(scan.root, scan.obstacle);
    result.limitations = scan.limitations.dup;
    if (scan.serviceLimitation.length)
        result.limitations ~= scan.serviceLimitation;
    result.gaps = scan.gaps.dup;

    auto kinds = categories(scan);
    long ramSize;
    foreach (category; kinds)
        ramSize = plus(ramSize, category.bytes);
    long[] kernel;
    foreach (i; K.slab .. K.zswap + 1)
        kernel ~= kinds[i].bytes;
    long[K.max + 1] reductions;
    foreach (i, reduced; takeFromLargest(kernel, max(0, ramSize - scan.zones.present)))
    {
        kinds[K.slab + i].bytes -= reduced;
        reductions[K.slab + i] = reduced;
    }
    kinds[K.unexplained].bytes = max(0, scan.zones.present - ramSize);

    enum processEstimate = "Private memory is split by type using proportional set size (PSS); its split is an estimate.";
    if (scan.processes.length)
        result.limitations ~= processEstimate;

    // Sampling order is independent of directory iteration and worker completion order.
    scan.groups = scan.serviceLimitation.length ? null : scan.groups.dup;
    scan.groups.sort!((a, b) => a.path < b.path);
    scan.processes = scan.processes.dup;
    scan.processes.sort!((a, b) => a.pid < b.pid);

    Assembly model;
    model.builder = new ModelBuilder(scan.capturedAt);
    model.init(scan);
    auto builder = model.builder;

    Claim[][uint] anonymous;
    Claim[] files, sharedFiles, swap;
    bool unresolvedService;
    foreach (i, ref reading; scan.processes)
    {
        const c = reading.memory;
        if (c is null)
            continue;
        long privateBytes = plus(c["Private_Clean"], c["Private_Dirty"]);
        auto value = model.processValues[i];
        auto path = mountMembership(scan.mountRoot, reading.process.unit);
        auto group = model.tree.chargedGroup(path);
        Claim claim(string field)
        {
            auto fair = c[field];
            auto represented = min(privateBytes, fair);
            privateBytes -= represented;
            return Claim(value, [fair, represented]);
        }
        auto unit = group == noGroup ? model.unitUnknown : model.units[group];
        anonymous[unit] ~= claim("Pss_Anon");
        unresolvedService |= group == noGroup;
        files ~= claim("Pss_File");
        sharedFiles ~= claim("Pss_Shmem");
        model.omittedPrivate = plus(model.omittedPrivate, privateBytes);
        auto swapPss = c["SwapPss"];
        swap ~= Claim(value, [swapPss, max(0, plus(swapPss, swapPss - c["Swap"]))]);
    }

    if (unresolvedService)
        result.limitations ~= "Services of some processes could not be identified.";

    foreach (i, category; kinds)
    {
        if (!category.bytes && !reductions[i])
            continue;
        auto kind = cast(K) i;
        auto parent = category.parent.length ? model.node(HierarchyId.type, category.parent) : 0;
        auto type = model.node(HierarchyId.type, category.label, Role.ordinary, parent);
        if (category.term.length)
            builder.setKernelTerm(type, category.term);
        if (!category.bytes)
        {
            result.limitations ~= category.label ~ ": " ~ overshootNote(reductions[i]);
            continue;
        }
        if (reductions[i])
            builder.setNote(HierarchyId.type, type, overshootNote(reductions[i]));
        // Only these kinds take their process attribution from the private memory split.
        if (scan.processes.length && (kind == K.anonymous || kind == K.cached || kind == K.sharedFiles))
            builder.setNote(HierarchyId.type, type,
                "How the private memory of processes divides between memory types is an estimate, " ~
                "made from their proportional set sizes (PSS).");
        if (kind == K.anonymous)
            builder.setHints(type, [HierarchyId.program, HierarchyId.unit]);
        if (kind == K.cached || kind == K.sharedFiles)
            builder.setHints(type, [HierarchyId.file, HierarchyId.unit]);
        if (kind == K.zswap)
            builder.setHints(type, [HierarchyId.unit]);

        auto cells = model.cellsFor(kind, category);
        if (kind == K.slab)
        {
            model.addDetail("Slab", type, category.bytes, cells, scan.slabs, true);
            continue;
        }
        if (kind == K.vmalloc)
        {
            auto detail = scan.vmalloc.dup;
            long stacks;
            foreach (caller; stackCallers)
            {
                stacks = plus(stacks, detail.get(caller, 0));
                detail.remove(caller);
            }
            auto activeStacks = scan.memory["KernelStack"];
            if (stacks > activeStacks)
                detail["cached thread stacks"] = stacks - activeStacks;
            model.addDetail("vmalloc", type, category.bytes, cells, detail, false);
            continue;
        }

        auto marginal = kind == K.cached || kind == K.sharedFiles;
        auto block = builder.addBlock(marginal ? category.label : "Measured", [category.bytes, category.bytes]);
        if (marginal)
        {
            auto sizes = builder.addFactor(block, [DimensionId.type, DimensionId.location,
                DimensionId.unit, DimensionId.file, DimensionId.state]);
            auto processes = builder.addFactor(block, [DimensionId.process]);
            foreach (cell; cells)
                builder.addRow(block, sizes, [type, model.ram, cell.unit, model.fileUnknown, cell.state],
                    [cell.bytes, cell.bytes]);
            model.fitClaims(category.bytes, kind == K.cached ? files : sharedFiles,
                (process, bytes) => builder.addRow(block, processes, [process], bytes));
        }
        else
        {
            auto joint = builder.addFactor(block, dims);
            foreach (cell; cells)
            {
                void row(uint process, Bytes bytes)
                {
                    builder.addRow(block, joint, [type, model.ram, cell.unit, process, model.fileOutside, cell.state],
                        bytes);
                }
                if (kind == K.anonymous)
                {
                    model.fitClaims(cell.bytes, anonymous.get(cell.unit, null), &row);
                    anonymous.remove(cell.unit);
                }
                else
                {
                    auto process = model.processOutside;
                    if (kind == K.tables || kind == K.stacks || kind == K.swapCache || kind == K.unexplained)
                        process = model.processUnknown;
                    else if (kind >= K.slab && kind <= K.huge)
                        process = model.unowned;
                    row(process, [cell.bytes, cell.bytes]);
                }
            }
        }
    }

    foreach (claims; anonymous)
        foreach (claim; claims)
        {
            model.omittedFair = plus(model.omittedFair, claim.bytes[0]);
            model.omittedPrivate = plus(model.omittedPrivate, claim.bytes[1]);
        }
    if (!kinds[K.cached].bytes)
        model.fitClaims(0, files, null);
    if (!kinds[K.sharedFiles].bytes)
        model.fitClaims(0, sharedFiles, null);

    auto used = scan.memory["SwapTotal"] - scan.memory["SwapFree"];
    enforce(used >= 0, "Free swap exceeds total swap");
    if (used)
    {
        auto type = model.node(HierarchyId.type, "Logical swap");
        builder.setHints(type, [HierarchyId.program, HierarchyId.unit]);
        auto place = model.node(HierarchyId.location, "Swap");
        auto block = builder.addBlock("Logical swap", [used, used]);
        auto processes = builder.addFactor(block, [DimensionId.type, DimensionId.process,
            DimensionId.file, DimensionId.state]);
        auto units = builder.addFactor(block, [DimensionId.location, DimensionId.unit]);
        model.fitClaims(used, swap, (process, bytes) =>
            builder.addRow(block, processes, [type, process, model.fileUnknown, model.stateOutside], bytes));

        auto swapped = swapPlacement(model.tree, used, scan.memory.get("Zswapped", 0));
        foreach (placement; 0 .. 2)
        {
            auto size = swapped.sizes[placement];
            if (!size)
                continue;
            auto label = placement == 0 ? "Compressed in RAM" : "On swap device";
            auto location = model.node(HierarchyId.location, label, Role.ordinary, place);
            foreach (cell; model.fitUnits(size, swapped.weights[placement], model.stateOutside))
                builder.addRow(block, units, [location, cell.unit], [cell.bytes, cell.bytes]);
        }
    }
    else
        model.fitClaims(0, swap, null);

    if (model.omittedFair || model.omittedPrivate)
        result.limitations ~= format("Some process memory could not be assigned to a process: " ~
            "%s by fair share, %s as represented. " ~
            "It may have changed during the scan or be charged to another service.",
            humanSize(model.omittedFair), humanSize(model.omittedPrivate));

    result.model = builder.finish();
    result.model.provenance = [result.headline] ~ result.limitations;
    foreach (gap; result.gaps)
        result.model.provenance ~= format("%s: %s", gap.reason, gap.count);
    return result;
}
