/// What the limited view and the full scan share in building their models.
module ncmu.collect.common;

import ncmu.collect.system : Cgroup, CounterState, plus, splitBytes;
import ncmu.model.build : ModelBuilder;
import ncmu.model.model;
import ncmu.view.format : humanSize;
import std.algorithm : canFind, max, min;
import std.exception : enforce;
import std.format : format;
import std.string : lastIndexOf;

/// Declare the dimensions and hierarchies every collected model has.
void setUpHierarchies(ModelBuilder builder)
{
    immutable labels = ["Type", "Location", "Unit", "Process", "File", "State", "Program"];
    immutable keys = ["1", "2", "3", "4", "6", "7", "5"];
    foreach (i; 0 .. dimensionCount)
        builder.setDimensionLabel(cast(DimensionId) i, labels[i]);
    foreach (i; 0 .. hierarchyCount)
    {
        auto id = cast(HierarchyId) i;
        builder.setHierarchy(id, labels[i], keys[i],
            id == HierarchyId.process ? "<own memory>" : "<direct>",
            id == HierarchyId.process || id == HierarchyId.program);
    }
}

/**
 * The names under Unit of a cgroup path. A cgroup directly below the root
 * must not be taken for one of the generated entries beside it.
 */
string[] unitPath(string path)
{
    if (path == "/")
        return ["<root>"];
    static immutable generated = ["<root>", "<n/a>", "<unknown>",
        "<service not identified>", "<cgroup ID missing>"];
    string[] parts;
    foreach (part; path[1 .. $].splitBytes('/'))
        parts ~= !parts.length && generated.canFind(part) ? "/" ~ part : part;
    return parts;
}

enum noGroup = size_t.max;

/// Parent links from a non-atomic reading of /proc, and a parents-first order.
package struct ProcessAncestry
{
    size_t[] parents, order;

    this(T)(const(T)[] processes)
    {
        enum none = size_t.max;
        size_t[ulong] byPid;
        foreach (i, ref entry; processes)
            byPid[entry.pid] = i;
        parents = new size_t[processes.length];
        parents[] = none;
        foreach (i, ref entry; processes)
            if (auto parent = entry.process.ppid in byPid)
                if (!entry.startTicks || processes[*parent].startTicks <= entry.startTicks)
                    parents[i] = *parent;

        enum Visit : ubyte { unseen, pending, done }
        auto visits = new Visit[processes.length];
        size_t[] pending;
        foreach (i; 0 .. processes.length)
        {
            for (auto index = i; index != none && visits[index] == Visit.unseen;
                index = parents[index])
            {
                visits[index] = Visit.pending;
                pending ~= index;
                auto parent = parents[index];
                // Equal clock ticks can still leave a cycle after PID reuse.
                if (parent != none && visits[parent] == Visit.pending)
                    parents[index] = none;
            }
            foreach_reverse (index; pending)
            {
                visits[index] = Visit.done;
                order ~= index;
            }
            pending.length = 0;
            pending.assumeSafeAppend();
        }
    }
}

unittest // Reject a reused parent's PID and break a cycle within one clock tick.
{
    struct Reading
    {
        ulong pid;
        Process process;
        ulong startTicks;
    }
    auto processes = [Reading(2, Process("a", "a", 3), 4),
        Reading(3, Process("b", "b", 2), 5), Reading(4, Process("c", "c", 5), 6),
        Reading(5, Process("d", "d", 4), 6)];
    auto ancestry = ProcessAncestry(processes);
    assert(ancestry.parents == [size_t.max, 0, 3, size_t.max]);
    assert(ancestry.order == [0, 1, 3, 2]);
}

/// A cgroup tree, in any order in which each group's parent may come anywhere.
struct GroupTree
{
    const(Cgroup)[] groups;
    size_t[] parents;
    size_t[string] byPath;
    /// Indices of the groups, parents first.
    private size_t[] topDown;

    this(const(Cgroup)[] groups)
    {
        import std.algorithm : sort;
        import std.array : array;
        import std.range : iota;

        this.groups = groups;
        foreach (i, ref group; groups)
            byPath[group.path] = i;
        parents = new size_t[groups.length];
        foreach (i, ref group; groups)
            parents[i] = group.path == "/" ? noGroup
                : byPath.get(group.path[0 .. max(1, group.path.lastIndexOf('/'))], noGroup);
        topDown = groups.length.iota.array;
        topDown.sort!((a, b) => groups[a].path < groups[b].path);
    }

    /// The group whose memory counters include those of the tasks in `path`.
    size_t chargedGroup(string path) const
    {
        size_t index = byPath.get(path, noGroup);
        while (index != noGroup)
        {
            final switch (groups[index].memoryState)
            {
                case CounterState.read: return index;
                case CounterState.unreadable: return noGroup;
                case CounterState.absent: index = parents[index]; break;
            }
        }
        return noGroup;
    }

    /// Each group's own part of a counter that includes its descendants'.
    long[] exclusive(scope long delegate(const ref Cgroup) read,
        scope CounterState delegate(const ref Cgroup) state = null) const
    {
        long[] children = new long[groups.length];
        long[] result = new long[groups.length];
        bool[] incomplete = new bool[groups.length];
        // Carry known charges through absent controllers and propagate
        // unreadable descendants to every affected ancestor.
        foreach_reverse (i; topDown)
        {
            auto group = &groups[i];
            auto status = state is null ? group.memoryState : state(*group);
            auto inclusive = children[i];
            if (status == CounterState.read)
            {
                inclusive = read(*group);
                if (!incomplete[i])
                    result[i] = max(0, inclusive - children[i]);
            }
            auto parent = parents[i];
            if (parent != noGroup)
            {
                children[parent] = plus(children[parent], inclusive);
                incomplete[parent] |= incomplete[i] || status == CounterState.unreadable;
            }
        }
        return result;
    }
}

/// Where the used swap is, and how the cgroups' own counters divide it.
struct SwapPlacement
{
    /// Indices of both arrays: compressed in RAM, and on a swap device.
    long[2] sizes;
    long[][2] weights;
}

SwapPlacement swapPlacement(const ref GroupTree tree, long used, long zswapped)
{
    // A device charge can be separated from its compressed part only where
    // both counters are available.
    CounterState deviceState(const ref Cgroup group)
    {
        return group.swapState == CounterState.read && group.memoryState == CounterState.unreadable
            ? CounterState.unreadable : group.swapState;
    }
    long zswappedBytes(const ref Cgroup group)
    {
        return group.memoryStat.get("zswapped", 0);
    }
    auto logical = tree.exclusive(&zswappedBytes);
    auto charged = tree.exclusive((const ref Cgroup group) => group.swapCurrent, &deviceState);
    auto compressed = tree.exclusive(&zswappedBytes, &deviceState);
    auto device = new long[charged.length];
    foreach (i, ref value; device)
        value = max(0, charged[i] - compressed[i]);
    // Zswapped is read at another moment than the used swap.
    auto inRam = min(used, zswapped);
    return SwapPlacement([inRam, used - inRam], [logical, device]);
}

/**
 * How much to take off each size to remove `excess`: from the largest, and
 * from the next largest where that is not enough. Ties go to the first.
 */
long[] takeFromLargest(const long[] sizes, long excess)
{
    auto reductions = new long[sizes.length];
    while (excess > 0)
    {
        size_t largest;
        foreach (i, size; sizes)
            if (size - reductions[i] > sizes[largest] - reductions[largest])
                largest = i;
        auto left = sizes[largest] - reductions[largest];
        enforce(left > 0, "Memory counters exceed present memory");
        auto reduced = min(excess, left);
        reductions[largest] += reduced;
        excess -= reduced;
    }
    return reductions;
}

string overshootNote(long bytes)
{
    return format("Reduced by %s because the counters added up to more than the installed memory.",
        humanSize(bytes));
}

unittest // A host with more cgroups than 16 bits count, and a sum that does not fit.
{
    import std.exception : collectExceptionMsg;

    static Cgroup group(string path, ulong inode, long anon)
    {
        Cgroup result = { path: path, inode: inode, memoryStat: ["anon": anon],
            memoryState: CounterState.read };
        return result;
    }
    auto groups = [group("/", 1, 70_000 * 4096L)];
    foreach (i; 0 .. 70_000)
        groups ~= group(format("/c%s", i), i + 2, 4096);
    auto weights = GroupTree(groups).exclusive((const ref Cgroup g) => g.memoryStat["anon"]);
    assert(weights.length == 70_001 && weights[0] == 0 && weights[$ - 1] == 4096);

    groups = [group("/", 1, 0), group("/a", 2, 0), group("/b", 3, 0)];
    assert(collectExceptionMsg(GroupTree(groups).exclusive((const ref Cgroup g) => long.max)) ==
        "The memory figures add up to more than fits in 64 bits");
}
