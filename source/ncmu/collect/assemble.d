/**
 * The joined tables and the system's own counters as a model, with the names
 * and rules of build-model.py. The differences are in cached files (named from
 * the kernel's memory where it can be read, small ones summed by folder),
 * processes' huge pages (rows of the huge page pool) and counters that add up
 * to more than there is. Where the object caches were walked, the row of each
 * is divided among the folders of its objects.
 */
module ncmu.collect.assemble;

import ncmu.collect.collector : Gap, ScanResult;
import ncmu.collect.common;
import ncmu.collect.counters : capWeights;
import ncmu.collect.files;
import ncmu.collect.filesystems;
import ncmu.collect.filetree;
import ncmu.collect.join;
import ncmu.collect.mapped : MappedArray;
import ncmu.collect.pages;
import ncmu.collect.system;
import ncmu.kernel.superblocks : SuperKind;
import ncmu.model.build : ModelBuilder;
import ncmu.model.model;
import ncmu.view.format : humanSize;
import std.algorithm : any, canFind, endsWith, filter, fold, map, max, min, reverse, sort, startsWith,
    sum;
import std.array : array, join;
import std.conv : to;
import std.datetime.systime : SysTime;
import std.datetime.timezone : UTC;
import std.exception : enforce;
import std.format : format;
import std.math : round;
import std.range : chain, iota;

/// The objects of one cache in a node of the File tree: a filesystem, a folder
/// or a made entry. Those of a folder are the objects in it, and in folders
/// below it that are too small to list. `count` is positive.
struct FolderObjects
{
    uint node;
    long count;
}

/// What assembly takes besides the joined tables.
struct Readings
{
    string capturedAt;
    /// When `memory` was read, as ISO-8601 with a zone.
    string memoryReadAt;
    /// /proc/meminfo, read directly before the page scan.
    Counters memory;
    ZoneInfo zones;
    SlabCache[] slabs;
    NamedBytes[] vmalloc;
    /// The cgroup tree, with the root.
    const(Cgroup)[] groups;
    /// Why services are not told apart, or null. `groups` is then `oneGroup`.
    string servicesReason;
    /// What is said of the processes that /proc does not list and of the
    /// services that the mounted cgroup tree does not, or null.
    string hiddenProcesses, hiddenServices;
    /// A later reading of the tree, for the IDs `unlistedGroups` found.
    const(Cgroup)[] laterGroups;
    /// /proc/self/mountinfo.
    string mountinfo;
    /// What remains of the maps name allowance after collection.
    size_t mappingNameBytes = size_t.max;
    ulong omittedMappingNames;
    /// The scanning process, or 0.
    ulong ownPid;
    /// The most memory it has used. Asked once the model's rows are built,
    /// which takes memory too, and only if `ownPid` has a row to say it on.
    /// Finishing the model after that can still raise the peak slightly.
    long delegate() ownPeakBytes;
    /// Entries below this size are summed under their parent.
    long pruneBelow = 1024 * 1024;
    /// The filesystems, with their nodes in `files.tree`; empty without the
    /// kernel's memory.
    Filesystems filesystems;
    /// What the kernel's memory says of the files; empty without it. Assembly
    /// adds to its tree.
    NamedFiles files;
    /// The objects of each cache that was walked, in folders of `files.tree`.
    FolderObjects[][string] objects;
    /// Why cached files are not named from the kernel's memory, or null.
    string unnamedReason;
    /// Why kernel objects are shown by type only, or null.
    string kernelObjectsReason;
}

/// The references behind the rows of one place in the joint facts, for a
/// comparison with another collector. Names are those of the model's nodes.
struct RowReferences
{
    bool swap;
    string[] type, unit, process, file;
    string state;
    long refs;
    /// For processes' huge pages, which the model keeps in the pool's row: the
    /// bytes of this part of it, and the file they are mapped from as a file
    /// row would name it, or null without one.
    bool huge;
    Bytes bytes;
    string[] mapped;
}

private Part captured(string name)
{
    return Part(name, Role.ordinary, false);
}

private Part remainder(string name)
{
    return Part(name, Role.remainder);
}

private Part outside(string name)
{
    return Part(name, Role.outside);
}

private struct Value
{
    Part[] path;
    /// The second path of a process value.
    Part[] program;
    /// Of a file value that has no `path`, its node in the tree of files: paths
    /// take much more than nodes where the tree is deep.
    uint file;
    /// The Process value of the parent, or 0 for a top-level entry.
    uint processParent;
}

private string pathKey(const Part[] path)
{
    return path.map!(part => part.name).join("\0");
}

/// The distinct values of one dimension.
private struct Values
{
    Value[] items;
    private uint[string] index;

    uint add(Part[] path, Part[] program = null, uint processParent = 0)
    {
        auto key = pathKey(path) ~ "\0\0" ~ pathKey(program);
        if (processParent)
            key ~= format("\0\0%s", processParent);
        if (auto found = key in index)
            return *found;
        enforce(items.length < uint.max, "Too many names for the model");
        auto value = cast(uint) items.length;
        items ~= Value(path, program, 0, processParent);
        index[key] = value;
        return value;
    }

    /// Of a node that has none yet.
    uint addFile(uint node)
    {
        enforce(items.length < uint.max, "Too many names for the model");
        items ~= Value(null, null, node);
        return cast(uint) items.length - 1;
    }
}

private struct Row
{
    /// One value per dimension; a factor reads those of its dimensions.
    uint[dimensionCount] values;
    Bytes bytes;
    long refs;
    /// The `Tables.files` index behind processes' huge pages.
    uint mapped = noFile;
    /// What was taken off a cache's objects in a folder to fit its cache.
    long reduced;
}

private struct Table
{
    DimensionId[] dimensions;
    Row[] rows;
    /// Rows with page or swap references but no bytes. The model has no row
    /// for them; `references` is told of them.
    Row[] empty;

    void add(Row row)
    {
        if (row.bytes[0] || row.bytes[1] || row.reduced)
            rows ~= row;
        else if (row.refs)
            empty ~= row;
    }
}

private struct Section
{
    string source;
    Table[] factors;
}

private enum jointDimensions = [DimensionId.type, DimensionId.location, DimensionId.unit,
    DimensionId.process, DimensionId.file, DimensionId.state];

private immutable unsizedReason = "Kernel objects of caches that have no listed object size";

/// The objects of a cache in a folder of the model.
private struct Folder
{
    uint file;
    long bytes;
}

private immutable anonymousLabel = "Process memory (anonymous)";
private immutable cachedLabel = "Cached files";
private immutable sharedLabel = "In-memory files (tmpfs, shm)";
private immutable slabLabel = "Object caches (slab)";
private immutable vmallocLabel = "vmalloc areas";
private immutable hugeLabel = "Huge page pool";
private immutable zswapLabel = "Zswap pool (holds compressed swap)";
private immutable swapLabel = "Logical swap";
private immutable stacksLabel = "cached thread stacks";

private immutable unownedNote = "The kernel records no owning process for this memory: caches, " ~
    "per-CPU data and driver buffers serve the whole system. In <unknown> and <not attributed>, " ~
    "an owner exists but was not identified.";
private immutable stacksNote = "Stacks of exited threads, which the kernel keeps for reuse. " ~
    "Stacks in use are counted as thread stacks.";

private Part[] kernelType(string label)
{
    return [Part("Kernel"), Part(label)];
}

/// What a cached page is known to be of.
private enum CachedAs : ubyte { data, metadata, buffers, unidentified }

private Part[] typePath(PageKind kind, VmaKind vma = VmaKind.other, CachedAs as = CachedAs.data)
{
    final switch (kind)
    {
        case PageKind.free: return [Part("Free"), Part("Buddy allocator")];
        case PageKind.anonymous:
            static immutable names = ["other anonymous", "heap", "stack"];
            return [Part(anonymousLabel), Part(names[vma])];
        case PageKind.swapCache: return [Part(anonymousLabel), Part("Swap cache")];
        case PageKind.cached:
            static immutable kinds = [Part("File data"), Part("Btrfs metadata"),
                Part("Block device buffers"), Part("<not identified>", Role.remainder)];
            return [Part(cachedLabel), kinds[as]];
        case PageKind.sharedFiles: return [Part(sharedLabel)];
        case PageKind.huge: return kernelType(hugeLabel);
        case PageKind.other: return [Part("Unexplained")];
        case PageKind.slab, PageKind.tables: assert(0);
    }
}

/// `value` in GiB with one decimal and grouped thousands.
private string gibibytes(long value)
{
    auto text = format("%.1f", value / double(1L << 30));
    auto point = text.length - 2;
    for (auto at = cast(long) point - 3; at > (text[0] == '-'); at -= 3)
        text = text[0 .. at] ~ "," ~ text[at .. $];
    return text ~ " GiB";
}

private struct Assembly
{
    Tables tables;
    Readings readings;

    Values[dimensionCount] values;
    Row blank;

    GroupTree tree;
    /// Indices of the groups by inode, the order of build-model.py's marginals.
    size_t[] byInode;
    uint[] groupUnits;
    uint[ulong] unitByInode;
    uint unknownUnit, noUnit, missingUnit;
    uint noProcess, unownedProcess, unknownProcess;
    uint[] processValues;
    uint noFileValue, unknownFile, unidentifiedFile;
    uint ram;
    uint[PageState.max + 1] states;

    Table joint;
    /// The File value of each of `tables.pages` that names a file.
    MappedArray!uint rowFiles;
    /// The sized objects of each walked cache that slabinfo lists, by the
    /// cache's name, in the order of the folders' paths.
    Folder[][string] folders;
    /// The objects of caches that have no listed object size.
    long unsized;
    MountPoint[][ulong] mounts;
    /// The node made from each of `tables.files` for pages without an address,
    /// or 0 before it is asked for.
    uint[] mapped;
    /// What tells the nodes made from maps entries apart: the address of the
    /// file, if it is known, and what the entry says, with the name translated.
    static struct Own
    {
        ulong address, device, inode;
        string name;
        bool nameOmitted;
    }
    uint[Own] own;
    bool[uint] usedMappingName;
    /// One more than the Type value of each kind of page, or 0 before it is
    /// asked for.
    uint[CachedAs.max + 1][VmaKind.max + 1][pageKinds] pageTypes;
    /// The node of each filesystem that is known by maps alone, by its device.
    uint[ulong] roots;

    uint type(Part[] path)
    {
        return values[DimensionId.type].add(path);
    }

    uint location(Part[] path)
    {
        return values[DimensionId.location].add(path);
    }

    uint unit(Part[] path)
    {
        return values[DimensionId.unit].add(path);
    }

    private uint process(Part[] path, Part[] program)
    {
        return values[DimensionId.process].add(path, program);
    }

    Row row(uint typ, uint where, uint who, uint file, uint state, Bytes bytes, long refs = 0)
    {
        uint[dimensionCount] tuple;
        tuple[DimensionId.type] = typ;
        tuple[DimensionId.location] = ram;
        tuple[DimensionId.unit] = where;
        tuple[DimensionId.process] = who;
        tuple[DimensionId.file] = file;
        tuple[DimensionId.state] = state;
        return Row(tuple, bytes, refs);
    }

    private static Part[] groupPath(string path)
    {
        return path == "/" ? [Part("<root>")]
            : unitPath(path).map!(name => captured(name)).array;
    }

    void prepare()
    {
        ram = location([Part("RAM")]);
        immutable services = readings.servicesReason is null;
        if (services)
        {
            noUnit = unit([outside("<n/a>")]);
            unknownUnit = unit([remainder("<unknown>")]);
            missingUnit = unit([remainder("<cgroup ID missing>")]);
        }
        else
            // The whole dimension is one row.
            noUnit = unknownUnit = missingUnit = unit([remainder("<service not identified>")]);
        Part[] single(Part part) { return [part]; }
        noProcess = process(single(outside("<none>")), single(outside("<none>")));
        unownedProcess = process(single(outside("<not owned by a process>")),
            single(outside("<not owned by a process>")));
        unknownProcess = process(single(remainder("<unknown>")), single(remainder("<unknown>")));
        noFileValue = values[DimensionId.file].add([outside("<none>")]);
        unknownFile = values[DimensionId.file].add([remainder("<unknown>")]);
        unidentifiedFile = values[DimensionId.file].add([remainder("<not identified>")]);
        states[PageState.none] = values[DimensionId.state].add([outside("<n/a>")]);
        states[PageState.clean] = values[DimensionId.state].add([Part("clean")]);
        states[PageState.dirty] = values[DimensionId.state].add([Part("dirty")]);
        states[PageState.writeback] = values[DimensionId.state].add([Part("writeback")]);
        joint = Table(jointDimensions);

        tree = GroupTree(readings.groups);
        byInode = readings.groups.length.iota.array;
        byInode.sort!((a, b) => readings.groups[a].inode < readings.groups[b].inode);
        enforce("/" in tree.byPath, "The cgroup tree has no root");
        foreach (ref group; readings.laterGroups)
            unitByInode[group.inode] = unit(groupPath(group.path));
        foreach (ref group; tree.groups)
        {
            auto value = services ? unit(groupPath(group.path)) : unknownUnit;
            groupUnits ~= value;
            unitByInode[group.inode] = value;
        }

        prepareProcesses();
        prepareFiles();
    }

    private void prepareProcesses()
    {
        size_t[string] programs;
        foreach (ref entry; tables.processes)
            ++programs[entry.process.program];
        foreach (ref entry; tables.processes)
        {
            auto program = entry.process.program;
            auto name = captured(format("%s (%s)", program, entry.pid));
            processValues ~= process([name], [captured(format("%s ×%s",
                program, programs[program])), name]);
        }
        auto ancestry = ProcessAncestry(tables.processes);
        foreach (i, parent; ancestry.parents)
            if (parent != size_t.max)
                values[DimensionId.process].items[processValues[i]].processParent = processValues[parent];
    }

    /**
     * The values of the files that have rows. A name from maps places a file
     * and never says which one it is:
     *
     * 1. A page whose file was identified belongs to that file.
     * 2. A page without an identity belongs to the file that the same process,
     *    through the same maps entry, also has an identified page of, if the
     *    file has the entry's device and inode and no other one does.
     * 3. Any other mapped page gets a node made from its maps entry, which is
     *    never that of an identified file.
     * 4. A page with neither has no node.
     */
    private void prepareFiles()
    {
        mounts = parseDeviceMounts(readings.mountinfo);
        auto tree = &readings.files.tree;
        mapped = new uint[tables.files.length];
        auto seen = seenWith();
        // The node of each row's file, and then its value.
        auto nodes = new MappedArray!uint(tables.pages.length);
        foreach (i, ref entry; tables.pages)
        {
            if (!isFile(entry.key.kind))
                continue;
            uint node;
            immutable who = entry.key.who;
            immutable index = who < unknownOwner ? tables.attributions[who].file : noFile;
            immutable omitted = index != noFile && tables.files[index].nameOmitted;
            bool usable(const(NamedFile)* named)
            {
                if (named is null)
                    return false;
                auto part = &tree.nodes[named.node].part;
                return !omitted || !part.generated || part.name != notIdentified;
            }
            auto named = entry.key.identity in readings.files.byMapping;
            if (usable(named))
                node = named.node;
            else
            {
                if (who >= unknownOwner)
                    continue;
                // A page that has an address is of the object there, which is
                // not one that was identified.
                auto found = entry.key.identity ? null : who in seen;
                named = found is null || !*found ? null : *found in readings.files.byMapping;
                if (usable(named))
                    node = named.node;
                else if (index != noFile)
                    node = ownNode(entry.key.identity, index);
                else
                    continue;
            }
            nodes[i] = node;
        }
        auto totals = NodeSizes(tree.nodes.length);
        scope(exit) totals.release();
        foreach (i, node; nodes.items)
            if (node)
                totals.add(node, [tables.pages[i].amount.fair, tables.pages[i].amount.represented]);

        // The bytes of each cache's objects, by node, and those of all caches.
        long[uint][string] caches;
        long[uint] objects;
        long[string] sizes;
        foreach (cache; readings.slabs)
            sizes[cache.name] = cache.objectSize;
        foreach (name, list; readings.objects)
        {
            auto size = name in sizes;
            // A listed cache was walked, whether or not its objects have a size.
            auto cache = size is null ? null : &caches.require(name);
            foreach (entry; list)
            {
                assert(entry.count > 0, "An object count is not positive");
                if (size is null || !*size)
                {
                    unsized = plus(unsized, entry.count);
                    continue;
                }
                immutable bytes = times(entry.count, *size);
                auto inCache = &(*cache).require(entry.node, 0);
                *inCache = plus(*inCache, bytes);
                auto inAll = &objects.require(entry.node, 0);
                *inAll = plus(*inAll, bytes);
            }
        }

        auto moves = collapse(*tree, totals, objects, readings.pruneBelow);
        scope(exit) moves.release();
        uint[uint] valueOf;
        uint value(uint node)
        {
            if (auto found = node in valueOf)
                return *found;
            return valueOf[node] = values[DimensionId.file].addFile(node);
        }
        foreach (ref node; nodes.items)
            if (node)
                node = value(moves.files[node] ? moves.files[node] : node);
        rowFiles = nodes;

        foreach (cache; readings.slabs)
        {
            auto own = cache.name in caches;
            if (own is null)
                continue;
            long[uint] shown;
            foreach (node, bytes; *own)
            {
                auto sum_ = &shown.require(moves.objects[node] ? moves.objects[node] : node, 0);
                *sum_ = plus(*sum_, bytes);
            }
            auto order = shown.keys;
            // By path, so that neither the values nor which of two equal rows is
            // lowered depends on the order of the objects.
            order.sort!((a, b) => tree.comparePaths(a, b) < 0);
            folders[cache.name] = order.map!(node => Folder(value(node), shown[node])).array;
        }
    }

    /// By attribution, which stands for a process and a maps entry: the address
    /// of the identified file that the entry is seen to be of, or 0 if it is
    /// seen to be of more than one.
    private ulong[uint] seenWith()
    {
        ulong[uint] seen;
        foreach (ref entry; tables.pages)
        {
            immutable who = entry.key.who;
            if (!isFile(entry.key.kind) || who >= unknownOwner)
                continue;
            auto named = entry.key.identity in readings.files.byMapping;
            immutable index = tables.attributions[who].file;
            if (named is null || index == noFile)
                continue;
            // A page can be of another file than the entry read before it.
            if (tables.files[index].device != named.device
                || tables.files[index].inode != named.inode)
                continue;
            if (auto found = who in seen)
            {
                if (*found != entry.key.identity)
                    *found = 0;
            }
            else
                seen[who] = entry.key.identity;
        }
        return seen;
    }

    /// The node made from the maps entry `index` of `tables.files`, for pages
    /// whose file has the address `address`, or 0 without one.
    private uint ownNode(ulong address, uint index)
    {
        if (!address && mapped[index])
            return mapped[index];
        auto file = &tables.files[index];
        auto device = file.device;
        auto name = file.name;
        auto omittedKey = Own(address, device, file.inode, name, true);
        if (auto omitted = omittedKey in own)
            return *omitted;
        auto tree = &readings.files.tree;
        auto points = device in mounts;
        // maps cannot tell this mark from a name that ends so, nor a newline,
        // which it writes as \012, from those characters. Names found by the
        // identity of cached pages are exact.
        immutable removed = name.endsWith(" (deleted)");
        if (!removed && name.startsWith("/") && points !is null)
            name = filesystemPath(*points, name);
        auto key = Own(address, device, file.inode, name, file.nameOmitted);
        auto known = key in own;
        if (known is null)
        {
            uint node;
            if (auto identified = device in readings.filesystems.devices)
                node = *identified;
            else if (auto root = device in roots)
                node = *root;
            else
                // Filesystems mounted over one another have one mount point.
                node = roots[device] = tree.distinct(0, points !is null
                    ? captured(directoryName((*points)[0].point))
                    : remainder(format("<device %s:%s>", deviceMajor(device),
                        deviceMinor(device))));
            bool omitted = file.nameOmitted;
            if (!omitted && name.length && index in usedMappingName)
            {
                omitted = name.length > readings.mappingNameBytes;
                if (omitted)
                    ++readings.omittedMappingNames;
                else
                    readings.mappingNameBytes -= name.length;
            }
            if (omitted)
            {
                auto fallback = tree.child(node, remainder(nameNotKept));
                own[omittedKey] = fallback;
                if (!address)
                    mapped[index] = fallback;
                return fallback;
            }
            if (name.length)
                usedMappingName[index] = true;
            Part leaf;
            if (removed)
            {
                node = tree.child(node, remainder(deletedStillOpen));
                leaf = captured(name);
            }
            else if (!name.startsWith("/"))
                leaf = name.length ? captured(name)
                    : remainder(format("<inode %s>", file.inode));
            else
            {
                auto names = name.splitBytes('/').filter!(part => part.length).array;
                if (names.length)
                {
                    foreach (part; names[0 .. $ - 1])
                        node = tree.child(node, captured(directoryName(part)));
                    leaf = captured(names[$ - 1]);
                }
                else
                    leaf = remainder("<root>");
            }
            leaf.name ~= format(" [%s:%s]", device, file.inode);
            own[key] = tree.distinct(node, leaf);
            known = key in own;
        }
        if (!address)
            mapped[index] = *known;
        return *known;
    }

    /// There are few types and many rows.
    private uint pageType(PageKind kind, VmaKind vma, CachedAs as)
    {
        auto known = &pageTypes[kind][vma][as];
        if (!*known)
            *known = 1 + type(typePath(kind, vma, as));
        return *known - 1;
    }

    private uint unitOf(ulong inode)
    {
        return unitByInode.get(inode, missingUnit);
    }

    /// The rows the page scan and the join measured. Unexplained pages are
    /// returned apart, to be fitted to what remains.
    Row[] pageRows()
    {
        Row[] unexplained;
        // Summed files share their values: one row for each such tuple.
        static struct RowValues
        {
            uint[dimensionCount] values;
            uint mapped;
        }
        size_t[RowValues] summedAt;
        Row[] summedRows;
        foreach (index, ref entry; tables.pages)
        {
            auto kind = entry.key.kind;
            auto who = entry.key.who;
            auto vma = VmaKind.other;
            uint process = noProcess, file = noFileValue;
            auto named = entry.key.identity in readings.files.byMapping;
            if (who == unknownOwner)
                process = unknownProcess;
            else if (who != noOwner)
            {
                process = processValues[tables.attributions[who].process];
                vma = tables.attributions[who].vma;
            }
            if (isFile(kind))
            {
                file = rowFiles[index] ? rowFiles[index] : unidentifiedFile;
            }
            auto as = CachedAs.data;
            if (kind == PageKind.cached)
            {
                if (named !is null && named.kind == FileClass.metadata)
                    as = CachedAs.metadata;
                else if (named !is null && named.kind == FileClass.buffers)
                    as = CachedAs.buffers;
                else if (named is null && who == noOwner)
                    as = CachedAs.unidentified;
            }
            auto measured = row(pageType(kind, vma, as), unitOf(entry.key.group), process, file,
                states[entry.key.state], [entry.amount.fair, entry.amount.represented],
                entry.amount.refs);
            if (kind == PageKind.huge && who < unknownOwner)
                measured.mapped = tables.attributions[who].file;
            if (kind == PageKind.other)
            {
                unexplained ~= measured;
                continue;
            }
            auto tuple = RowValues(measured.values, measured.mapped);
            if (auto same = tuple in summedAt)
            {
                auto sum_ = &summedRows[*same];
                sum_.bytes[] += measured.bytes[];
                sum_.refs += measured.refs;
            }
            else
            {
                summedAt[tuple] = summedRows.length;
                summedRows ~= measured;
            }
        }
        rowFiles.release();
        foreach (ref measured; summedRows)
            joint.add(measured);
        return unexplained;
    }

    /// Fit both accountings of `rows` to `size` and put what is left in `rest`.
    static void fit(ref Table table, Row[] rows, long size, Row rest)
    {
        long[][2] fitted;
        foreach (account; 0 .. 2)
        {
            fitted[account] = capWeights(rows.map!(r => r.bytes[account]).array, size);
            rest.bytes[account] = size - fitted[account].sum;
        }
        foreach (i, r; rows)
        {
            r.bytes = [fitted[0][i], fitted[1][i]];
            table.add(r);
        }
        table.add(rest);
    }

    /**
     * Divide the row of each walked cache among the folders of its objects.
     * What they leave of it, which is free space and objects that were not
     * reached, is `<not identified>`. Objects that exceed it are taken off the
     * largest rows.
     */
    Table byFolder(Table caches)
    {
        uint cacheType(string name)
        {
            return type(kernelType(slabLabel) ~ captured(name));
        }
        // What the Type of each walked cache holds, which can be more than one
        // row; a cache without a row holds nothing.
        long[uint] rooms;
        foreach (name; folders.byKey)
            rooms[cacheType(name)] = 0;
        auto result = Table(caches.dimensions);
        foreach (r; caches.rows)
            if (auto room = r.values[DimensionId.type] in rooms)
                *room += r.bytes[0];
            else
                result.add(r);

        foreach (cache; readings.slabs)
        {
            auto own = cache.name in folders;
            if (own is null)
                continue;
            immutable typ = cacheType(cache.name);
            immutable room = rooms[typ];
            auto bytes = (*own).map!(folder => folder.bytes).array;
            immutable measured = fold!plus(bytes, 0L);
            auto reductions = takeFromLargest(bytes, max(0, measured - room));
            void add(uint file, long size, long reduced)
            {
                auto r = row(typ, noUnit, noProcess, file, states[PageState.none], [size, size]);
                r.reduced = reduced;
                result.add(r);
            }
            foreach (i, folder; *own)
                add(folder.file, folder.bytes - reductions[i], reductions[i]);
            add(unidentifiedFile, max(0, room - measured), 0);
        }
        return result;
    }

    /// Split a counter by service, as the cgroups' own counters divide it.
    Row[] unitMarginal(const long[] weights, uint typ, long size, uint who)
    {
        Table result;
        Row[] rows;
        foreach (i; byInode)
            if (weights[i] > 0)
                rows ~= row(typ, groupUnits[i], who, noFileValue, states[PageState.none],
                    [weights[i], weights[i]]);
        fit(result, rows, size, row(typ, unknownUnit, who, noFileValue, states[PageState.none],
            [0, 0]));
        return result.rows;
    }

    long[] statWeights(string key)
    {
        return tree.exclusive((const ref Cgroup g) => g.memoryStat.get(key, 0));
    }

    /// Split each service's part among its processes by what each one reports.
    Row[] byProcess(Row[] rows, scope long delegate(ref const JoinProcess) read)
    {
        static struct Claim
        {
            uint process;
            long bytes;
        }
        Claim[][uint] claims;
        auto order = tables.processes.length.iota.array;
        order.sort!((a, b) => tables.processes[a].pid < tables.processes[b].pid);
        foreach (i; order)
        {
            auto entry = &tables.processes[i];
            auto bytes = read(*entry);
            auto path = entry.group;
            if (!bytes || !path.startsWith("/"))
                continue;
            // A task is charged to its nearest cgroup with a memory controller.
            while (path !in tree.byPath)
                path = parentGroup(path);
            auto group = tree.chargedGroup(path);
            if (group != noGroup)
                claims[groupUnits[group]] ~= Claim(processValues[i], bytes);
        }
        Table result;
        foreach (r; rows)
        {
            auto own = claims.get(r.values[DimensionId.unit], null);
            auto shares = capWeights(own.map!(c => c.bytes).array, r.bytes[0]);
            foreach (i, claim; own)
            {
                auto part = r;
                part.values[DimensionId.process] = claim.process;
                part.bytes = [shares[i], shares[i]];
                result.add(part);
            }
            auto rest = r;
            rest.values[DimensionId.process] = unknownProcess;
            rest.bytes[] = r.bytes[0] - shares.sum;
            result.add(rest);
        }
        return result.rows;
    }

    private static string parentGroup(string path)
    {
        import std.string : lastIndexOf;

        return path[0 .. max(1, path.lastIndexOf('/'))];
    }

    /// A counter's types by name, under `label` in Kernel.
    Table details(string label, const NamedBytes[] named, long size, Part[] extra, long extraBytes)
    {
        Table result = Table([DimensionId.type, DimensionId.file]);
        Row[] rows;
        void add(Part leaf, long bytes)
        {
            if (bytes)
                rows ~= row(type(kernelType(label) ~ leaf), noUnit, noProcess, noFileValue,
                    states[PageState.none], [bytes, bytes]);
        }
        foreach (entry; named)
            add(captured(entry.name), entry.bytes);
        foreach (leaf; extra)
            add(leaf, extraBytes);
        fit(result, rows, size, row(type(kernelType(label) ~ remainder("<unknown>")), noUnit,
            noProcess, noFileValue, states[PageState.none], [0, 0]));
        return result;
    }
}

private enum CacheCoverage { path, withoutPath, metadata, unidentified }

/// Coverage of the resident cache rows, after small files have been summed.
private string cacheCoverage(ref const Assembly a)
{
    uint internalShared;
    foreach (i, ref superblock; a.readings.filesystems.superblocks)
        if (superblock.kind == SuperKind.sharedMemory)
            internalShared = a.readings.filesystems.nodes[i];
    auto tree = a.readings.files.tree.nodes;
    long[CacheCoverage.max + 1] sizes;
    long total;
    foreach (ref row; a.joint.rows)
    {
        auto type = a.values[DimensionId.type].items[row.values[DimensionId.type]].path;
        if (type[0].name != cachedLabel && type[0].name != sharedLabel)
            continue;
        assert(row.values[DimensionId.location] == a.ram);
        auto file = &a.values[DimensionId.file].items[row.values[DimensionId.file]];
        CacheCoverage part;
        if (type[0].name == cachedLabel &&
            (type[1].name == "Btrfs metadata" || type[1].name == "Block device buffers"))
            part = CacheCoverage.metadata;
        else if (file.file == 0 || tree[file.file].part.name == notIdentified)
        {
            assert(file.file != 0 || file.path[0].name == notIdentified);
            part = CacheCoverage.unidentified;
        }
        else if (tree[file.file].part.generated && tree[file.file].part.name == nameNotKept)
            part = CacheCoverage.withoutPath;
        else
        {
            for (uint node = file.file; node; node = tree[node].parent)
                if (node == internalShared ||
                    (tree[node].part.generated && tree[node].part.name == deletedStillOpen))
                {
                    part = CacheCoverage.withoutPath;
                    break;
                }
        }
        total = plus(total, row.bytes[1]);
        sizes[part] = plus(sizes[part], row.bytes[1]);
    }
    assert(sizes[].sum == total);
    return coverageLine(sizes, total);
}

private string coverageLine(long[CacheCoverage.max + 1] sizes, long total)
{
    static immutable names = ["with a path", "identified without a path",
        "filesystem metadata", notIdentified];
    auto line = format("Resident cached files and shared memory: %s bytes total", total);
    long measured, previous;
    foreach (i, size; sizes)
    {
        measured += size;
        // Round successive cumulative shares so the displayed parts add up.
        auto rounded = total ? cast(long) round(1000.0L * measured / total) : 0;
        auto share = rounded - previous;
        line ~= format(", %s: %s bytes (%s.%s%%)", names[i], size, share / 10, share % 10);
        previous = rounded;
    }
    return line;
}

private struct Kernel
{
    Part[] path;
    string stat;
    long bytes;
    long reduced;
}

private struct Emitter
{
    ModelBuilder builder;
    Values* values;
    const(FileTree)* files;
    /// By node of `files`.
    uint[uint] fileNodes;
    /// Nodes by hierarchy and names.
    uint[string][hierarchyCount] nodes;
    uint[uint] processColumns;
    uint[uint] processNodes;

    uint node(HierarchyId id, const Part[] path)
    {
        if (!path.length)
            return 0;
        auto key = pathKey(path);
        if (auto found = key in nodes[id])
            return *found;
        // The folder above has most often been made, so that the keys of its
        // prefixes are not made again.
        immutable above = node(id, path[0 .. $ - 1]);
        auto part = &path[$ - 1];
        return nodes[id][key] = builder.internNode(id, above, part.name, part.role, part.count);
    }

    /// The node of a file or folder and those above it, by its node in `files`.
    uint fileNode(uint node)
    {
        uint[] pending;
        uint above;
        for (; node; node = files.nodes[node].parent)
        {
            if (auto found = node in fileNodes)
            {
                above = *found;
                break;
            }
            pending ~= node;
        }
        foreach_reverse (child; pending)
        {
            auto part = &files.nodes[child].part;
            above = fileNodes[child] = builder.internNode(HierarchyId.file, above,
                part.name.idup, part.role, part.count);
        }
        return above;
    }

    uint column(DimensionId dimension, uint value)
    {
        auto item = &values[dimension].items[value];
        if (item.file)
            return fileNode(item.file);
        if (dimension != DimensionId.process)
            return node(cast(HierarchyId) dimension, item.path);
        if (auto found = value in processColumns)
            return *found;
        auto first = builder.addLeafValue(HierarchyId.process, processNode(value));
        auto second = builder.addLeafValue(HierarchyId.program,
            node(HierarchyId.program, item.program));
        assert(first == second);
        return processColumns[value] = first;
    }

    uint processNode(uint value)
    {
        auto items = values[DimensionId.process].items;
        if (auto existing = value in processNodes)
            return *existing;
        uint[] pending;
        uint parent;
        for (;; value = items[value].processParent)
        {
            if (auto existing = value in processNodes)
            {
                parent = *existing;
                break;
            }
            if (!items[value].processParent)
            {
                parent = processNodes[value] = node(HierarchyId.process, items[value].path);
                break;
            }
            pending ~= value;
        }
        foreach_reverse (child; pending)
        {
            auto part = &items[child].path[0];
            parent = processNodes[child] = builder.internNode(HierarchyId.process, parent,
                part.name, part.role, part.count);
        }
        return parent;
    }

    /// The node of a path of generated names, if any row has it.
    uint* find(HierarchyId id, string[] names...)
    {
        return names.join("\0") in nodes[id];
    }
}

/**
 * Sum small processes and vmalloc callers under their parents, with the rules
 * of `prune` in build-model.py. Files are summed by `collapse`. `keep` is a
 * process value that stays.
 */
private void prune(Section[] sections, ref Values[dimensionCount] values, long threshold,
    const uint[] processValues, uint keep)
{
    static immutable dimensions = [DimensionId.type, DimensionId.process];
    foreach (dimension; dimensions)
    {
        Bytes[uint] totals;
        foreach (ref section; sections)
            foreach (ref factor; section.factors)
            {
                if (!factor.dimensions.canFind(dimension))
                    continue;
                foreach (ref row; factor.rows)
                {
                    auto value = row.values[dimension];
                    if (auto sum_ = value in totals)
                        (*sum_)[] += row.bytes[];
                    else
                        totals[value] = row.bytes;
                }
            }

        auto items = values[dimension].items;
        bool process = dimension == DimensionId.process;
        const(Part)[][] pathsOf(uint value)
        {
            const(Part)[][] paths = [items[value].path];
            if (process)
                paths ~= items[value].program;
            return paths;
        }
        bool[string][2] parents;
        string parentKey(uint value, size_t h, const(Part)[] path)
        {
            return process && h == 0 ? items[value].processParent.to!string
                : pathKey(path[0 .. $ - 1]);
        }
        if (process)
            foreach (value; processValues)
                foreach (h, path; pathsOf(value))
                    parents[h][parentKey(value, h, path)] = true;
        else
            foreach (value, unused; totals)
                foreach (length; 0 .. items[value].path.length)
                    parents[0][pathKey(items[value].path[0 .. length])] = true;

        auto present = totals.keys;
        present.sort;
        uint[] small;
        long[string][2] counts;
        foreach (value; present)
        {
            auto bytes = totals[value];
            auto path = items[value].path;
            if (max(bytes[0], bytes[1]) >= threshold || path[$ - 1].generated ||
                (process && value == keep))
                continue;
            if (dimension == DimensionId.type && (path.length != 3 || path[1].name != vmallocLabel))
                continue;
            auto paths = pathsOf(value);
            bool parent;
            foreach (h, p; paths)
                parent |= ((process && h == 0 ? value.to!string : pathKey(p)) in parents[h]) !is null;
            if (parent)
                continue;
            small ~= value;
            foreach (h, p; paths)
                ++counts[h][parentKey(value, h, p)];
        }

        uint[uint] replacement;
        foreach (value; small)
        {
            Part[][2] bucket;
            foreach (h, p; pathsOf(value))
            {
                auto count = counts[h][parentKey(value, h, p)];
                auto label = process ? "PIDs" : "entries";
                bucket[h] = p[0 .. $ - 1].dup ~
                    Part(format("<%s smaller %s>", count, label), Role.pruned, true, count);
            }
            replacement[value] = values[dimension].add(bucket[0], bucket[1],
                items[value].processParent);
        }
        foreach (ref section; sections)
            foreach (ref factor; section.factors)
                foreach (rows; [factor.rows, factor.empty])
                    foreach (ref row; rows)
                        if (auto other = row.values[dimension] in replacement)
                            row.values[dimension] = *other;
    }
}

/**
 * `references`, if given, is told the page and swap references behind rows, and
 * `scanned` the exact size behind each note about what the page scan sized.
 */
ScanResult assemble(Tables tables, Readings readings,
    scope void delegate(ref const RowReferences) references = null,
    scope void delegate(string type, long bytes) scanned = null)
{
    Assembly a;
    a.tables = tables;
    a.readings = readings;
    a.prepare();

    auto memory = readings.memory;
    long optional(string key)
    {
        return memory.get(key, 0);
    }
    auto reserve = readings.zones.present - memory["MemTotal"];
    enforce(reserve >= 0, "Present memory is smaller than MemTotal");
    auto used = memory["SwapTotal"] - memory["SwapFree"];
    enforce(used >= 0, "Free swap exceeds total swap");
    // What both accountings add up to; no sum of rows below can exceed it.
    auto everything = plus(readings.zones.present, used);

    auto unexplained = a.pageRows();
    long[PageKind.swapCache + 1] sized;
    foreach (kind, ref bytes; sized)
        bytes = pagesToBytes(tables.physicalPages[kind]);

    // What processes use of the huge page pool, and by service.
    long usedHuge;
    long[uint] usedByUnit;
    auto hugeType = a.type(kernelType(hugeLabel));
    foreach (ref row; a.joint.rows)
        if (row.values[DimensionId.type] == hugeType)
        {
            usedHuge += row.bytes[0];
            usedByUnit.require(row.values[DimensionId.unit]) += row.bytes[0];
        }

    // The kernel's own figures, in the order of build-model.py. A field that
    // the running kernel's configuration or version leaves out has no row.
    Kernel[] kernel;
    void figure(string label, string stat, long bytes)
    {
        kernel ~= Kernel(kernelType(label), stat, bytes);
    }
    figure(slabLabel, "slab", memory["Slab"]);
    figure("Page tables", "pagetables", memory["PageTables"]);
    if ("SecPageTables" in memory) // Linux 6.1
        figure("VM guest / secondary page tables", "sec_pagetables", memory["SecPageTables"]);
    figure("Thread stacks", "kernel_stack", memory["KernelStack"]);
    figure("Per-CPU data", "percpu", memory["Percpu"]);
    // Thread stacks are vmalloc pages, so VmallocUsed includes KernelStack.
    figure(vmallocLabel, "vmalloc", max(0, memory["VmallocUsed"] - memory["KernelStack"]));
    if ("GPUActive" in memory) // Linux 7.1
        figure("Graphics driver (GPU)", "gpu", memory["GPUActive"]);
    if ("Hugetlb" in memory || usedHuge) // CONFIG_HUGETLB_PAGE
        // Hugetlb is read apart from the page scan. If the scan saw more in use,
        // what it saw stands, and nothing of the pool is left over.
        figure(hugeLabel, "hugetlb", max(0, optional("Hugetlb") - usedHuge));
    // The pool is not under Kernel, but a figure like the others. CONFIG_ZSWAP
    kernel ~= Kernel([Part(zswapLabel)], null, optional("Zswap"));

    // The page scan sizes what it tells apart and meminfo the rest; what both
    // leave of total RAM is unexplained. Figures that do not fit are reduced.
    auto rest = memory["MemTotal"] - fold!plus(sized[].chain(
        [readings.zones.perCpu, usedHuge], kernel.map!(k => k.bytes)), 0L);
    if (rest < 0)
    {
        foreach (i, reduced; takeFromLargest(kernel.map!(k => k.bytes).array, -rest))
        {
            kernel[i].bytes -= reduced;
            kernel[i].reduced = reduced;
        }
        rest = 0;
    }
    auto none = a.states[PageState.none];
    Assembly.fit(a.joint, unexplained, rest, a.row(a.type(typePath(PageKind.other)), a.unknownUnit,
        a.unknownProcess, a.noFileValue, none, [0, 0]));

    void extra(Part[] path, long bytes)
    {
        a.joint.add(a.row(a.type(path), a.noUnit, a.noProcess, a.noFileValue, none, [bytes, bytes]));
    }
    extra([Part("Free"), Part("held by per-CPU lists")], readings.zones.perCpu);
    extra([Part("Reserved at boot")], reserve);

    Section slab = Section("Slab"), vmalloc = Section("vmalloc"), swap = Section(swapLabel);
    foreach (ref k; kernel[0 .. $ - 1])
    {
        auto typ = a.type(k.path);
        auto weights = a.statWeights(k.stat);
        if (k.stat == "hugetlb")
            foreach (i, unit; a.groupUnits)
                weights[i] = max(0, weights[i] - usedByUnit.get(unit, 0));
        auto rows = a.unitMarginal(weights, typ, k.bytes, a.unownedProcess);
        if (k.stat == "pagetables")
            rows = a.byProcess(rows, (ref const JoinProcess p) => p.pageTableBytes);
        if (k.stat == "kernel_stack")
            rows = a.byProcess(rows, (ref const JoinProcess p) => p.stackBytes);
        if (k.stat == "slab")
            slab.factors = [Table([DimensionId.location, DimensionId.unit, DimensionId.process,
                DimensionId.state], rows)];
        else if (k.stat == "vmalloc")
            vmalloc.factors = [Table([DimensionId.location, DimensionId.unit,
                DimensionId.process, DimensionId.state, DimensionId.file], rows)];
        else
            foreach (row; rows)
                a.joint.add(row);
    }
    auto zswapType = a.type(kernel[$ - 1].path);
    foreach (row; a.unitMarginal(a.tree.exclusive((const ref Cgroup g) => g.zswapCurrent,
            (const ref Cgroup g) => g.zswapState), zswapType, kernel[$ - 1].bytes, a.noProcess))
        a.joint.add(row);

    long figureBytes(string stat)
    {
        foreach (ref k; kernel)
            if (k.stat == stat)
                return k.bytes;
        assert(0);
    }
    slab.factors ~= a.byFolder(a.details(slabLabel,
        readings.slabs.map!(cache => NamedBytes(cache.name, cache.bytes)).array,
        figureBytes("slab"), null, 0));
    // A block whose rows were all lowered to nothing still says where it is:
    // the row left for the rest, with no bytes.
    if (!slab.factors[0].rows.length && slab.factors[1].rows.length)
        slab.factors[0].rows ~= a.row(a.type(kernelType(slabLabel)), a.unknownUnit,
            a.unownedProcess, a.noFileValue, a.states[PageState.none], [0, 0]);
    {
        // Stacks in use are thread stacks; the other stack areas are cached ones.
        NamedBytes[] callers;
        long stacks;
        foreach (entry; readings.vmalloc)
        {
            if (stackCallers.canFind(entry.name))
                stacks = plus(stacks, entry.bytes);
            else
                callers ~= entry;
        }
        auto types = a.details(vmallocLabel, callers, figureBytes("vmalloc"),
            [Part(stacksLabel)], max(0, stacks - memory["KernelStack"]));
        types.dimensions = [DimensionId.type];
        vmalloc.factors ~= types;
    }

    if (used)
    {
        auto typ = a.type([Part(swapLabel)]);
        auto processes = Table([DimensionId.type, DimensionId.process, DimensionId.file,
            DimensionId.state]);
        Row[] rows;
        foreach (ref entry; tables.swap)
            rows ~= a.row(typ, a.unknownUnit, a.processValues[entry.process], a.unknownFile, none,
                [entry.amount.fair, entry.amount.represented], entry.amount.refs);
        Assembly.fit(processes, rows, used,
            a.row(typ, a.unknownUnit, a.unknownProcess, a.unknownFile, none, [0, 0]));

        auto places = Table([DimensionId.location, DimensionId.unit]);
        auto swapped = swapPlacement(a.tree, used, optional("Zswapped"));
        foreach (place; 0 .. 2)
        {
            auto label = place == 0 ? "Compressed in RAM" : "On swap device";
            auto where = a.location([Part("Swap"), Part(label)]);
            foreach (row; a.unitMarginal(swapped.weights[place],
                    a.type([Part(swapLabel), Part(label)]), swapped.sizes[place], a.noProcess))
            {
                row.values[DimensionId.location] = where;
                places.add(row);
            }
        }
        swap.factors = [processes, places];
    }

    auto sections = [Section("Measured", [a.joint]), slab, vmalloc, swap];
    uint own = uint.max;
    foreach (i, ref entry; tables.processes)
        if (entry.pid == readings.ownPid)
            own = a.processValues[i];
    prune(sections, a.values, readings.pruneBelow, a.processValues, own);

    ScanResult result;
    result.gaps = tables.gaps;
    foreach (ref k; kernel)
        if (!k.bytes && k.reduced)
            result.limitations ~= k.path[$ - 1].name ~ ": " ~ overshootNote(k.reduced);
    if (a.unsized)
        result.gaps ~= Gap(unsizedReason, a.unsized);
    // A missing filesystem, type or metadata inode can put metadata in another
    // bucket. Other naming gaps are represented by the unidentified bucket.
    if (readings.filesystems.superblocks.length && readings.unnamedReason is null &&
        !readings.filesystems.lacksBtrfsTypes && !readings.filesystems.gaps.length)
        result.coverage = cacheCoverage(a);

    Emitter e;
    e.builder = new ModelBuilder(readings.capturedAt, result.attributionNotes());
    e.values = a.values.ptr;
    e.files = &a.readings.files.tree;
    setUpHierarchies(e.builder);
    e.node(HierarchyId.location, [Part("RAM")]);
    foreach (ref entry; tables.processes)
        e.builder.addProcess(entry.pid, entry.process);

    void tell(ref const Section section, ref const Row row)
    {
        if (references is null || !row.refs)
            return;
        string[] names(DimensionId dimension)
        {
            auto items = a.values[dimension].items;
            auto value = &items[row.values[dimension]];
            if (dimension == DimensionId.process)
            {
                string[] path;
                for (;; value = &items[value.processParent])
                {
                    path ~= value.path[0].name;
                    if (!value.processParent)
                        break;
                }
                path.reverse();
                return path;
            }
            return (value.file ? a.readings.files.tree.path(value.file) : value.path)
                .map!(part => part.name).array;
        }
        auto entry = RowReferences(section.source == swapLabel,
            names(DimensionId.type), names(DimensionId.unit), names(DimensionId.process),
            names(DimensionId.file), names(DimensionId.state)[0], row.refs);
        if (row.values[DimensionId.type] == hugeType)
        {
            entry.huge = true;
            entry.bytes = row.bytes;
            if (row.mapped != noFile)
            {
                entry.mapped = a.readings.files.tree.path(a.ownNode(0, row.mapped))
                    .map!(part => part.name).array;
            }
        }
        references(entry);
    }

    Bytes total;
    foreach (ref section; sections)
    {
        if (!section.factors.length)
            continue;
        Bytes size;
        foreach (ref row; section.factors[0].rows)
            size[] += row.bytes[];
        // Without rows it has neither bytes nor lowered bytes.
        if (!section.factors[0].rows.length)
            continue;
        total[] += size[];
        auto block = e.builder.addBlock(section.source, size);
        foreach (ref table; section.factors)
        {
            auto factor = e.builder.addFactor(block, table.dimensions,
                table.rows.any!(row => row.reduced != 0));
            auto tuple = new uint[table.dimensions.length];
            foreach (ref row; table.rows)
            {
                foreach (i, dimension; table.dimensions)
                    tuple[i] = e.column(dimension, row.values[dimension]);
                e.builder.addRow(block, factor, tuple, row.bytes, row.reduced);
                tell(section, row);
            }
            foreach (ref row; table.empty)
                tell(section, row);
        }
    }
    assert(total[0] == everything && total[1] == everything);

    // Notes, hints and kernel terms, on the rows there are.
    auto builder = e.builder;
    static struct Claim
    {
        string label, fields;
        long meminfo;
        PageKind kind;
    }
    auto read = SysTime.fromISOExtString(readings.memoryReadAt).toOtherTZ(UTC());
    foreach (claim; [
        Claim("Free", "MemFree", memory["MemFree"], PageKind.free),
        Claim(anonymousLabel, "AnonPages", memory["AnonPages"], PageKind.anonymous),
        Claim(cachedLabel, "Cached + Buffers - Shmem",
            plus(memory["Cached"], memory["Buffers"]) - memory["Shmem"], PageKind.cached),
        Claim(sharedLabel, "Shmem", memory["Shmem"], PageKind.sharedFiles)])
    {
        if (scanned !is null)
            scanned(claim.label, sized[claim.kind]);
        if (auto node = e.find(HierarchyId.type, claim.label))
            builder.setNote(HierarchyId.type, *node, format(
                "Sized from the physical page scan: %s. /proc/meminfo at %02d:%02d UTC said %s (%s).",
                gibibytes(sized[claim.kind]), read.hour, read.minute,
                gibibytes(claim.meminfo), claim.fields));
    }
    foreach (ref k; kernel)
    {
        // A node takes one note.
        string[] notes;
        if (k.reduced)
            notes ~= overshootNote(k.reduced);
        if (k.stat == "slab" && readings.kernelObjectsReason !is null)
            notes ~= readings.kernelObjectsReason;
        if (notes.length)
            builder.setNote(HierarchyId.type, e.node(HierarchyId.type, k.path), notes.join(" "));
    }
    if (auto node = e.find(HierarchyId.type, "Kernel", vmallocLabel, stacksLabel))
        builder.setNote(HierarchyId.type, *node, stacksNote);
    foreach (id; [HierarchyId.process, HierarchyId.program])
        if (auto node = e.find(id, "<not owned by a process>"))
            builder.setNote(id, *node, unownedNote);
    if (own != uint.max)
        if (own in e.processColumns)
        {
            auto note = format("ncmu used up to %s while scanning. This row shows what it held " ~
                "when its pages were read.", humanSize(readings.ownPeakBytes()));
            auto value = &a.values[DimensionId.process].items[own];
            builder.setNote(HierarchyId.process, e.processNode(own), note);
            builder.setNote(HierarchyId.program, e.node(HierarchyId.program, value.program), note);
        }

    void hint(HierarchyId[] hints, string[] names...)
    {
        if (auto node = e.find(HierarchyId.type, names))
            builder.setHints(*node, hints);
    }
    with (HierarchyId)
    {
        hint([file, unit], cachedLabel, "File data");
        hint([file], cachedLabel, "Btrfs metadata");
        hint([file, unit], sharedLabel);
        hint([program, unit], anonymousLabel);
        hint([unit], zswapLabel);
        hint([program, unit], swapLabel);
        hint([file], "Kernel", slabLabel, "dentry");
        foreach (name; a.folders.byKey)
            if (name != "dentry")
                hint([file], "Kernel", slabLabel, name);
    }
    void term(string label, string text)
    {
        if (auto node = e.find(HierarchyId.type, "Kernel", label))
            builder.setKernelTerm(*node, text);
    }
    void explain(HierarchyId id, string note, string[] names...)
    {
        if (auto node = e.find(id, names))
            builder.setNote(id, *node, note);
    }
    foreach (node, note; readings.filesystems.notes)
        if (auto shown = node in e.fileNodes)
            builder.setNote(HierarchyId.file, *shown, note);
    if (readings.servicesReason !is null)
        explain(HierarchyId.unit, readings.servicesReason, "<service not identified>");
    if (readings.hiddenProcesses !is null)
        foreach (id; [HierarchyId.process, HierarchyId.program])
            explain(id, readings.hiddenProcesses, "<unknown>");
    if (readings.hiddenServices !is null)
        foreach (name; ["<cgroup ID missing>", "<unknown>"])
            explain(HierarchyId.unit, readings.hiddenServices, name);
    if (readings.unnamedReason !is null)
    {
        explain(HierarchyId.type, readings.unnamedReason, cachedLabel, "<not identified>");
        explain(HierarchyId.file, readings.unnamedReason, "<not identified>");
    }
    if (readings.filesystems.lacksBtrfsTypes)
        explain(HierarchyId.type, untoldBtrfs, cachedLabel, "File data");
    term(slabLabel, "meminfo Slab; /proc/slabinfo");
    term(vmallocLabel, "meminfo VmallocUsed less KernelStack; /proc/vmallocinfo");

    result.model = builder.finish();
    if (a.readings.omittedMappingNames)
    {
        result.gaps ~= Gap("Mapping names beyond the scan's text allowance",
            a.readings.omittedMappingNames);
        result.model.provenance = result.attributionNotes();
    }
    return result;
}
