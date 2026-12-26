module ncmu.model.engine;

import ncmu.model.model;
import ncmu.model.palette : Palette, Slot, slotCount, makePalette;
import std.algorithm : canFind, filter, map, sort;
import std.array : appender, array, join;
import std.string : indexOf, lastIndexOf;

/// `changed` is the sizeless row that reports the lowered rows below its parent.
enum StepKind : char { value = 'v', direct = 'd', unknown = 'u', changed = 'c' }

/// A measured row that was lowered to fit its block, and by how much.
struct Reduction
{
    uint block, factor;
    /// Of the factor's dimensions only.
    uint[dimensionCount] values;
    long bytes;
    /// A row of type and file, of object caches: the size of each Type is measured
    /// apart, so only sizes by File were lowered.
    bool fileOnly;
}

/// What the lowered rows took off one File node.
struct LoweredEntry
{
    string name;
    long bytes;
}

struct Step
{
    HierarchyId hierarchy;
    uint node;
    StepKind kind = StepKind.value;
}

struct Constraint
{
    uint node;
    StepKind kind = StepKind.value;
}

struct Part
{
    package uint claim = absent;
    uint[] rows;
    Bytes bytes;

    bool claimed() const { return claim != absent; }
    uint factor() const
    {
        assert(claimed);
        return claim;
    }
}

struct ChildList
{
    Node[][2] order;
    /// Listed after the children. It holds no bytes and is none of them.
    Node mark;
    package Node[StepIdentity] byStep;
}

final class Node
{
    Node parent;
    private StepIdentity identity;
    private string cachedKey;
    Step step;
    string name;
    Role role;
    ulong prunedCount;
    Constraint[hierarchyCount] constraints;
    Part[] parts;
    Bytes bytes;
    private long[slotCount][2] comp;
    private size_t colourGeneration;
    long[Place.max + 1][2] places;
    size_t[2] siblingIndex;
    /// The lowered rows among this node's; on the sizeless row, those it names.
    const(Reduction)[] reductions;
    package LoweredEntry[] lowered;

    package ChildList[hierarchyCount] lists;
    package bool[hierarchyCount] grouped;
    /// Splits that would only repeat the node as its own direct child.
    package bool[hierarchyCount] redundant;

    string key()
    {
        if (cachedKey is null && parent !is null)
            cachedKey = (cast(const Node) this).key;
        return cachedKey;
    }

    string key() const
    {
        if (cachedKey !is null || parent is null)
            return cachedKey;
        const(Node)[] ancestors;
        import std.typecons : rebindable;
        auto node = rebindable(this);
        for (; node.parent !is null && node.cachedKey is null; node = node.parent)
            ancestors ~= node;
        auto text = appender!string();
        text.put(node.cachedKey);
        foreach_reverse (child; ancestors)
        {
            text.put('\x1f');
            text.put(child.segment());
        }
        return text.data;
    }

    version (unittest) bool hasCachedKey() const { return cachedKey !is null; }

    private string segment() const
    {
        return rowKeySegment(step.hierarchy, identity.kind, identity.name);
    }
}

// The total adds physical memory to data at the size it had before swapping,
// which the two top locations' names have to tell.
private string locationLabel(string name)
{
    switch (name)
    {
        case "RAM": return "RAM (physical)";
        case "Swap": return "Swap (logical size)";
        default: return name;
    }
}

private enum KeyName : char
{
    literal = 'l', pruned = 'p', program = 'g', collision = 'x'
}

private struct Identity
{
    KeyName kind = KeyName.literal;
    string name;
}

private struct StepIdentity
{
    StepKind kind;
    Identity name;
}

private char hierarchyChar(HierarchyId hierarchy)
{
    return "1234675"[hierarchy];
}

private enum keyHex = "0123456789ABCDEF";

private bool keyEscape(ubyte byteValue)
{
    return byteValue < 0x20 || byteValue >= 0x7f || byteValue == '%';
}

private string rowKeySegment(HierarchyId hierarchy, StepKind step, Identity identity)
{
    auto segment = appender!string();
    segment.put(hierarchyChar(hierarchy));
    segment.put(cast(char) step);
    segment.put(cast(char) identity.kind);
    foreach (ubyte byteValue; identity.name)
    {
        if (keyEscape(byteValue))
        {
            segment.put('%');
            segment.put(keyHex[byteValue >> 4]);
            segment.put(keyHex[byteValue & 15]);
        }
        else
            segment.put(cast(char) byteValue);
    }
    return segment.data;
}

private bool decodeStep(string segment, out StepIdentity identity)
{
    if (segment.length < 3)
        return false;
    identity.kind = cast(StepKind) segment[1];
    identity.name.kind = cast(KeyName) segment[2];
    auto encoded = segment[3 .. $];
    auto text = appender!string();
    for (size_t i; i < encoded.length; ++i)
    {
        auto byteValue = cast(ubyte) encoded[i];
        if (byteValue == '%')
        {
            if (i + 2 >= encoded.length)
                return false;
            auto high = keyHex.indexOf(encoded[i + 1]), low = keyHex.indexOf(encoded[i + 2]);
            if (high < 0 || low < 0)
                return false;
            byteValue = cast(ubyte)(16 * high + low);
            if (!keyEscape(byteValue))
                return false;
            i += 2;
        }
        else if (keyEscape(byteValue))
            return false;
        text.put(cast(char) byteValue);
    }
    identity.name.name = text.data;
    return true;
}

private Identity[uint][hierarchyCount] prepareIdentities(const Model model)
{
    import std.algorithm : all;

    Identity[uint][hierarchyCount] result;
    auto programs = &model.hierarchies[HierarchyId.program];
    bool[string] knownPrograms;
    foreach (ref process; model.processes)
        knownPrograms[process.program] = true;

    struct ProgramChildren
    {
        bool matches = true;
        bool identified;
        bool pruned;
    }

    ProgramChildren[uint] children;
    string[uint] candidates;
    foreach (i; 1 .. programs.roles.length)
    {
        if (programs.roles[i] != Role.ordinary || programs.terminal[i])
            continue;
        auto name = programs.names[i];
        auto suffix = name.lastIndexOf(" ×");
        if (suffix >= 0 && suffix + " ×".length < name.length &&
            (cast(const(ubyte)[]) name[suffix + " ×".length .. $]).all!(c => c >= '0' && c <= '9'))
            candidates[cast(uint) i] = name[0 .. suffix];
    }
    foreach (value, node; programs.leaf)
    {
        if (node == 0)
            continue;
        auto parent = programs.parents[node];
        if (auto base = parent in candidates)
        {
            auto summary = &children.require(parent, ProgramChildren.init);
            if (programs.roles[node] == Role.pruned)
                summary.pruned = true;
            else if (value < model.pidValues.length && model.pidValues[value])
            {
                summary.identified = true;
                summary.matches = summary.matches &&
                    model.processes[model.pidValues[value]].program == *base;
            }
        }
    }

    struct SiblingIdentity
    {
        uint parent;
        Identity identity;
    }

    foreach (i, ref h; model.hierarchies)
    {
        uint[SiblingIdentity] first;
        foreach (j, role; h.roles)
        {
            auto node = cast(uint) j;
            Identity identity;
            if (role == Role.pruned)
                identity = Identity(KeyName.pruned, "");
            else if (i == HierarchyId.program)
            {
                auto summary = node in children;
                if (summary is null)
                    continue;
                auto base = candidates[node];
                if (!(summary.identified ? summary.matches : summary.pruned && base in knownPrograms))
                    continue;
                identity = Identity(KeyName.program, base);
            }
            else
                continue;
            auto sibling = SiblingIdentity(h.parents[node], identity);
            if (auto previous = sibling in first)
            {
                result[i][*previous] = Identity(KeyName.collision, h.names[*previous]);
                result[i][node] = Identity(KeyName.collision, h.names[node]);
            }
            else
            {
                first[sibling] = node;
                result[i][node] = identity;
            }
        }
    }
    return result;
}

final class Engine
{
    const Model model;
    private Palette colours;
    private size_t colourGeneration;
    ref const(Palette) palette() const { return colours; }
    private Node rootNode;
    private Slot[] valueSlots;
    private Slot[] commonSlots;
    private Place[] commonPlaces;
    private Identity[uint][hierarchyCount] identities;

    this(const Model model, HierarchyId palette = HierarchyId.type)
    {
        this.model = model;
        this.identities = prepareIdentities(model);
        auto initial = new Node;
        initial.parts.length = model.blocks.length;
        foreach (i, ref block; model.blocks)
        {
            initial.parts[i].bytes = block.totals;
            foreach (a; 0 .. block.totals.length)
                initial.bytes[a] += block.totals[a];
        }

        rootNode = initial;
        rootNode.name = "RAM + swap";
        rootNode.reductions = reductionsOf(model);
        preparePlaces();
        summarizePlaces(rootNode);
        setPalette(palette);
    }

    /// Prepare the default split of the root and of each immediate child.
    static Engine prepareBrowser(const Model model)
    {
        auto engine = new Engine(model);
        auto root = engine.root();
        auto split = engine.defaultSplit(root, HierarchyId.location);
        if (split >= 0)
            foreach (child; engine.children(root, cast(HierarchyId) split).order[Accounting.fair])
                engine.defaultSplit(child, split);
        return engine;
    }

    package(ncmu) int defaultSplit(Node node, int inherited)
    {
        if (inherited >= 0 && !exhausted(node, cast(HierarchyId) inherited))
            return inherited;
        if (inherited == HierarchyId.location)
        {
            auto next = afterLocation(node);
            if (!exhausted(node, next))
                return next;
        }
        auto type = &model.hierarchies[HierarchyId.type];
        for (auto ancestor = node.constraints[HierarchyId.type].node;; ancestor = type.parents[ancestor])
        {
            if (auto hints = ancestor in type.hints)
            {
                foreach (hint; *hints)
                    if (!exhausted(node, hint))
                        return hint;
                return -1;
            }
            if (ancestor == 0)
                return -1;
        }
    }

    // Where a Location split ends, RAM continues by Type and swapped data by
    // Unit, which is measured jointly with the placement.
    package(ncmu) HierarchyId afterLocation(const Node node) const
    {
        auto placement = node.constraints[HierarchyId.location].node;
        return placement == 0 || placement == model.ram ? HierarchyId.type : HierarchyId.unit;
    }

    Node root() { return rootNode; }

    package(ncmu) void setPalette(HierarchyId hierarchy)
    {
        if (colourGeneration && palette.hierarchy == hierarchy)
            return;
        Node[] ranked;
        if (hierarchy != HierarchyId.type)
            ranked = pinned(rootNode, hierarchy) ? group(rootNode, hierarchy)
                : children(rootNode, hierarchy).order[Accounting.fair].dup;
        colours = makePalette(model.hierarchies[hierarchy], hierarchy, ranked);
        prepareColours();
        ++colourGeneration;
    }

    ref const(long[slotCount]) composition(Node node, Accounting accounting)
    {
        if (node.colourGeneration != colourGeneration)
        {
            node.comp = typeof(node.comp).init;
            summarizeColours(node);
            node.colourGeneration = colourGeneration;
        }
        return node.comp[accounting];
    }

    private static Reduction[] reductionsOf(const Model model)
    {
        Reduction[] result;
        foreach (i, ref block; model.blocks)
            foreach (j, ref factor; block.factors)
                foreach (row, bytes; factor.reduced)
                    if (bytes)
                    {
                        auto reduction = Reduction(cast(uint) i, cast(uint) j);
                        reduction.bytes = bytes;
                        reduction.fileOnly = factor.dimensions.length != dimensionCount;
                        foreach (dimension; factor.dimensions)
                            reduction.values[dimension] = factor.columns[dimension][row];
                        result ~= reduction;
                    }
        return result;
    }

    /// The reductions by which the node's size is below what was measured. By
    /// File that is all of them. The list of cached files also sizes the types
    /// below a top-level one; other sizes come from totals that none changes.
    const(Reduction)[] lowering(const Node node) const
    {
        auto type = node.constraints[HierarchyId.type];
        immutable byFile = fileConstrained(node);
        immutable byType = model.hierarchies[HierarchyId.type].depths[type.node] > 1;
        return node.reductions.filter!(reduction => byFile || byType && !reduction.fileOnly).array;
    }

    private bool fileConstrained(const Node node) const
    {
        auto file = node.constraints[HierarchyId.file];
        return file.node != 0 || file.kind != StepKind.value;
    }

    // Whether the node, which a split just made, has the reduced row. A block
    // claimed by another factor has no rows of this one.
    private bool reaches(const Node node, HierarchyId hierarchy, ref const Reduction reduction) const
    {
        auto block = &model.blocks[reduction.block];
        auto dimensions = block.factors[reduction.factor].dimensions;
        auto dimension = model.hierarchies[hierarchy].dimension;
        if (dimensions.canFind(dimension) &&
            !within(hierarchy, node.constraints[hierarchy], reduction.values[dimension]))
            return false;
        auto part = &node.parts[reduction.block];
        if (part.bytes != Bytes.init)
            return !part.claimed || part.factor == reduction.factor;
        // A part without bytes has no claim: the node has the row if every
        // constraint beside the factor's dimensions admits the block's rows. Those
        // that hold bytes decide, and in a block without bytes all of them.
        immutable empty = block.totals == Bytes.init;
        foreach (i, constraint; node.constraints)
        {
            auto other = model.hierarchies[i].dimension;
            if (dimensions.canFind(other))
                continue;
            auto factor = &block.factors[block.owner[other]];
            // An empty companion factor supplies no value for a constrained dimension.
            if (!factor.fair.length && (constraint.node || constraint.kind != StepKind.value))
                return false;
            foreach (row, value; factor.columns[other])
                if ((empty || factor.bytes(row) != Bytes.init) && !within(cast(HierarchyId) i, constraint, value))
                    return false;
        }
        return true;
    }

    /**
     * What the reductions took off each File node, the largest first and those
     * of one size by path. An entry is named after its node and filesystem, and
     * by the node's path below the filesystem if that name is another's too.
     */
    LoweredEntry[] loweredEntries(const(Reduction)[] reductions) const
    {
        auto file = &model.hierarchies[HierarchyId.file];
        long[uint] bytes;
        foreach (reduction; reductions)
            bytes[file.valueNode(reduction.values[DimensionId.file])] += reduction.bytes;

        string[] path(uint node)
        {
            uint depth = file.depths[node];
            auto names = new string[depth];
            for (; node; node = file.parents[node])
                names[--depth] = file.names[node];
            return names;
        }
        string shortName(uint node)
        {
            if (!node)
                return "<direct>";
            auto filesystem = file.ancestor(node, 1);
            return node == filesystem ? file.names[node]
                : file.names[node] ~ " on " ~ file.names[filesystem];
        }

        size_t[string] named;
        foreach (node; bytes.byKey)
            ++named[shortName(node)];
        string name(uint node)
        {
            auto label = shortName(node);
            if (named[label] == 1 || file.depths[node] <= 1)
                return label;
            auto names = path(node);
            return names[1 .. $].join("/") ~ " on " ~ names[0];
        }

        auto nodes = bytes.keys;
        nodes.sort!((a, b) => bytes[a] != bytes[b] ? bytes[a] > bytes[b] : path(a) < path(b));
        return nodes.map!(node => LoweredEntry(name(node), bytes[node])).array;
    }

    LoweredEntry[] loweredEntries(Node node) const
    {
        if (node.lowered is null)
            node.lowered = loweredEntries(node.reductions);
        return node.lowered;
    }

    private bool within(HierarchyId hierarchy, Constraint constraint, uint value) const
    {
        auto h = &model.hierarchies[hierarchy];
        auto mapped = h.valueNode(value);
        final switch (constraint.kind)
        {
            case StepKind.direct: return mapped == constraint.node;
            case StepKind.value:
                return h.ancestor(mapped, h.depths[constraint.node]) == constraint.node;
            case StepKind.unknown: return false;
            case StepKind.changed: assert(0);
        }
    }

    /// Whether splitting the node by the hierarchy would tell nothing more.
    bool exhausted(Node node, HierarchyId hierarchy)
    {
        if (pinned(node, hierarchy))
            return true;
        children(node, hierarchy);
        return node.redundant[hierarchy];
    }

    // The constraints alone leave nothing to split.
    private bool pinned(const Node node, HierarchyId hierarchy) const
    {
        if (node.step.kind == StepKind.changed)
            return true;
        auto constraint = node.constraints[hierarchy];
        auto h = &model.hierarchies[hierarchy];
        return constraint.kind != StepKind.value || h.terminal[constraint.node] ||
            h.soleValue[constraint.node] != mixed ||
            (model.dimensions[h.dimension].hierarchies.length > 1 &&
                dimensionValue(node, h.dimension) != mixed);
    }

    ulong pid(const Node node) const
    {
        auto value = dimensionValue(node, DimensionId.process);
        return value >= mixed ? 0 : model.pidValues[value];
    }

    const(HierarchyId)[] hints(const Node node) const
    {
        return model.hierarchies[HierarchyId.type].hints.get(node.constraints[HierarchyId.type].node, null);
    }

    string kernel(const Node node) const
    {
        return model.hierarchies[HierarchyId.type].kernel.get(node.constraints[HierarchyId.type].node, null);
    }

    /// The model's note on the hierarchy node this row stands for.
    string note(const Node node) const
    {
        return node.step.kind == StepKind.value
            ? model.hierarchies[node.step.hierarchy].notes.get(node.step.node, null) : null;
    }

    private uint dimensionValue(const Node node, DimensionId dimension) const
    {
        auto hierarchies = model.dimensions[dimension].hierarchies;
        auto domain = &model.hierarchies[hierarchies[0]];
        uint candidate = mixed;
        size_t active;
        bool exact;
        foreach (hierarchy; hierarchies)
        {
            auto c = node.constraints[hierarchy];
            if (c.kind == StepKind.unknown)
                return absent;
            if (c.node == 0 && c.kind == StepKind.value)
                continue;
            ++active;
            if (c.kind == StepKind.direct)
                exact = true;
            else
            {
                auto value = model.hierarchies[hierarchy].soleValue[c.node];
                if (value == absent || (candidate != mixed && value != mixed && candidate != value))
                    return absent;
                if (value != mixed)
                    candidate = value;
            }
        }

        if (active == 0)
            return domain.soleValue[0];
        if (active == 1 && !exact)
            return candidate;

        bool matches(uint value)
        {
            foreach (hierarchy; hierarchies)
                if (!within(hierarchy, node.constraints[hierarchy], value))
                    return false;
            return true;
        }

        if (candidate != mixed)
            return matches(candidate) ? candidate : absent;

        uint result = absent;
        foreach (i; 0 .. domain.valueCount)
        {
            auto value = cast(uint) i;
            if (!domain.acceptsValue(value) || !matches(value))
                continue;
            if (result != absent)
                return mixed;
            result = value;
        }
        return result;
    }

    ChildList children(Node node, HierarchyId hierarchy)
    {
        if (node.grouped[hierarchy])
            return node.lists[hierarchy];
        if (pinned(node, hierarchy))
            return ChildList.init;
        return cacheChildren(node, hierarchy, group(node, hierarchy));
    }

    private ChildList cacheChildren(Node node, HierarchyId hierarchy, Node[] grouped)
    {
        node.grouped[hierarchy] = true;
        ChildList result;
        if (grouped.length == 1 && grouped[0].step.kind == StepKind.direct)
        {
            node.redundant[hierarchy] = true;
            return node.lists[hierarchy] = result;
        }
        foreach (child; grouped)
        {
            summarizePlaces(child);
            result.byStep[child.identity] = child;
        }
        foreach (account; 0 .. result.order.length)
        {
            auto ordered = grouped.dup;
            ordered.sort!((a, b) => a.bytes[account] != b.bytes[account]
                ? a.bytes[account] > b.bytes[account]
                : a.name != b.name ? a.name < b.name : a.segment() < b.segment());
            foreach (i, child; ordered)
                child.siblingIndex[account] = i;
            result.order[account] = ordered;
        }
        auto reductions = grouped.length ? listed(node, hierarchy) : null;
        if (reductions.length)
        {
            result.mark = changedMark(node, hierarchy, reductions);
            result.byStep[result.mark.identity] = result.mark;
        }
        return node.lists[hierarchy] = result;
    }

    // The reductions that a split of the node shows: by File all of them; by
    // Type below a top-level type those of cached files, and those of object
    // caches only where a file already tells them apart.
    private const(Reduction)[] listed(const Node node, HierarchyId hierarchy) const
    {
        if (hierarchy == HierarchyId.file)
            return node.reductions;
        if (hierarchy != HierarchyId.type ||
            model.hierarchies[hierarchy].depths[node.constraints[hierarchy].node] == 0)
            return null;
        immutable byFile = fileConstrained(node);
        return node.reductions.filter!(reduction => byFile || !reduction.fileOnly).array;
    }

    private Node changedMark(Node parent, HierarchyId hierarchy, const(Reduction)[] reductions)
    {
        auto mark = new Node;
        auto id = parent.constraints[hierarchy].node;
        mark.parent = parent;
        mark.step = Step(hierarchy, id, StepKind.changed);
        mark.name = "<changed while measuring>";
        mark.identity = childIdentity(mark);
        mark.constraints = parent.constraints;
        mark.reductions = reductions;
        return mark;
    }

    private StepIdentity childIdentity(const Node node) const
    {
        auto step = node.step;
        auto h = &model.hierarchies[step.hierarchy];
        auto identity = step.kind == StepKind.value
            ? identities[step.hierarchy].get(step.node, Identity(KeyName.literal, h.names[step.node]))
            : Identity(KeyName.literal, node.name);
        return StepIdentity(step.kind, identity);
    }

    Node resolve(string key)
    {
        auto node = rootNode;
        while (key.length && key[0] == '\x1f')
        {
            key = key[1 .. $];
            auto separator = key.indexOf('\x1f');
            auto end = separator < 0 ? key.length : cast(size_t) separator;
            auto segment = key[0 .. end];
            StepIdentity step;
            if (!decodeStep(segment, step))
                break;
            Node next;
            foreach (i; 0 .. hierarchyCount)
                if (segment[0] == hierarchyChar(cast(HierarchyId) i))
                {
                    next = children(node, cast(HierarchyId) i).byStep.get(step, null);
                    break;
                }
            if (next is null)
                break;
            node = next;
            key = key[end .. $];
        }
        return node;
    }

    private Node[] group(Node node, HierarchyId hierarchy)
    {
        auto h = &model.hierarchies[hierarchy];
        auto parent = node.constraints[hierarchy].node;
        auto level = h.depths[parent] + 1;
        Node[uint] groups;

        uint groupKey(uint value)
        {
            auto grouped = h.ancestor(h.valueNode(value), level);
            return grouped == parent ? absent : grouped;
        }

        void attach(uint group, size_t i, Part part)
        {
            auto child = groups.get(group, null);
            if (child is null)
            {
                child = new Node;
                auto kind = group == absent ? StepKind.direct
                    : group == mixed ? StepKind.unknown : StepKind.value;
                auto id = kind == StepKind.value ? group : parent;
                child.parent = node;
                child.step = Step(hierarchy, id, kind);
                child.name = kind == StepKind.direct ? h.directLabel
                    : kind == StepKind.unknown ? "<not attributed>"
                    : hierarchy == HierarchyId.location ? locationLabel(h.names[id]) : h.names[id];
                child.identity = childIdentity(child);
                child.role = kind == StepKind.unknown ? Role.remainder : h.roles[id];
                child.prunedCount = kind == StepKind.unknown ? 0 : h.prunedCounts[id];
                child.constraints = node.constraints;
                child.constraints[hierarchy] = Constraint(id, kind);
                child.parts.length = model.blocks.length;
                groups[group] = child;
            }
            child.parts[i] = part;
            foreach (a; 0 .. child.bytes.length)
                child.bytes[a] += part.bytes[a];
        }

        foreach (i, part; node.parts)
        {
            if (part.bytes == Bytes.init)
                continue;
            auto block = &model.blocks[i];
            auto owner = block.owner[h.dimension];
            auto factor = &block.factors[owner];
            auto values = factor.columns[h.dimension];

            if (part.claimed && part.factor != owner)
            {
                uint key;
                bool first = true;
                foreach (row, value; values)
                {
                    if (factor.bytes(row) == Bytes.init)
                        continue;
                    auto candidate = groupKey(value);
                    if (first)
                    {
                        key = candidate;
                        first = false;
                    }
                    else if (candidate != key)
                    {
                        key = mixed;
                        break;
                    }
                }
                attach(key, i, part);
                continue;
            }

            // Counted before the rows are listed, so that no list grows a row at
            // a time: a large group would leave its size many times over.
            struct Partition
            {
                uint group;
                Part part;
                size_t count;
            }
            enum none = uint.max;
            Partition[] partitions;
            uint[uint] byGroup;
            auto chosen = new uint[part.claimed ? part.rows.length : values.length];
            foreach (position, ref choice; chosen)
            {
                auto row = part.claimed ? part.rows[position] : position;
                auto bytes = factor.bytes(row);
                if (bytes == Bytes.init)
                {
                    choice = none;
                    continue;
                }
                auto group = groupKey(values[row]);
                choice = byGroup.require(group, cast(uint) partitions.length);
                if (choice == partitions.length)
                    partitions ~= Partition(group, Part(owner));
                auto target = &partitions[choice];
                ++target.count;
                foreach (a; 0 .. bytes.length)
                    target.part.bytes[a] += bytes[a];
            }
            foreach (ref partition; partitions)
            {
                partition.part.rows = new uint[partition.count];
                partition.count = 0;
            }
            foreach (position, choice; chosen)
                if (choice != none)
                {
                    auto target = &partitions[choice];
                    target.part.rows[target.count++] = part.claimed ? part.rows[position]
                        : cast(uint) position;
                }

            foreach (ref partition; partitions)
                attach(partition.group, i, !part.claimed && partitions.length == 1 ? part
                    : partition.part);
        }
        foreach (child; groups)
            child.reductions = node.reductions.filter!(reduction =>
                reaches(child, hierarchy, reduction)).array;
        return groups.values;
    }

    private void prepareColours()
    {
        auto h = &model.hierarchies[palette.hierarchy];
        auto groupByNode = new uint[h.names.length];
        auto slotByNode = new Slot[h.names.length];
        groupByNode[0] = 0;
        slotByNode[0] = Slot.other;
        foreach (i; 1 .. h.names.length)
        {
            auto parent = h.parents[i];
            auto mapped = cast(uint) i in palette.byNode;
            if (mapped !is null)
            {
                groupByNode[i] = cast(uint) i;
                slotByNode[i] = *mapped;
            }
            else if (h.roles[i] == Role.remainder || slotByNode[parent] == Slot.unknown)
            {
                groupByNode[i] = mixed;
                slotByNode[i] = Slot.unknown;
            }
            else if (parent == 0)
            {
                groupByNode[i] = cast(uint) i;
                slotByNode[i] = Slot.other;
            }
            else
            {
                groupByNode[i] = groupByNode[parent];
                slotByNode[i] = slotByNode[parent];
            }
        }

        auto colourGroups = new uint[h.valueCount];
        valueSlots.length = h.valueCount;
        foreach (i; 0 .. h.valueCount)
        {
            auto node = h.valueNode(cast(uint) i);
            colourGroups[i] = groupByNode[node];
            valueSlots[i] = slotByNode[node];
        }

        commonSlots.length = model.blocks.length;
        foreach (i, ref block; model.blocks)
        {
            auto factor = &block.factors[block.owner[h.dimension]];
            uint group = absent;
            commonSlots[i] = Slot.unknown;
            foreach (row, value; factor.columns[h.dimension])
            {
                if (factor.bytes(row) == Bytes.init)
                    continue;
                if (group == absent)
                {
                    group = colourGroups[value];
                    commonSlots[i] = valueSlots[value];
                }
                else if (group != colourGroups[value])
                {
                    commonSlots[i] = Slot.unknown;
                    break;
                }
            }
        }
    }

    private Place placeOf(uint value) const
    {
        auto location = &model.hierarchies[HierarchyId.location];
        return location.ancestor(location.valueNode(value), 1) == model.ram ? Place.ram : Place.swap;
    }

    // A block claimed by another factor has a known place only if all its rows share it.
    private void preparePlaces()
    {
        commonPlaces.length = model.blocks.length;
        foreach (i, ref block; model.blocks)
        {
            auto factor = &block.factors[block.owner[DimensionId.location]];
            bool[2] seen;
            foreach (row, value; factor.columns[DimensionId.location])
                if (factor.bytes(row) != Bytes.init)
                    seen[placeOf(value)] = true;
            commonPlaces[i] = seen[Place.ram] == seen[Place.swap] ? Place.unknown
                : seen[Place.ram] ? Place.ram : Place.swap;
        }
    }

    private void summarizePlaces(Node node)
    {
        foreach (i, part; node.parts)
        {
            if (part.bytes == Bytes.init)
                continue;
            auto block = &model.blocks[i];
            auto owner = block.owner[DimensionId.location];
            auto factor = &block.factors[owner];
            if (part.claimed && part.factor != owner)
            {
                foreach (a; 0 .. part.bytes.length)
                    node.places[a][commonPlaces[i]] += part.bytes[a];
                continue;
            }
            void add(size_t row)
            {
                if (factor.bytes(row) == Bytes.init)
                    return;
                auto place = placeOf(factor.columns[DimensionId.location][row]);
                node.places[Accounting.fair][place] += factor.fair[row];
                node.places[Accounting.represented][place] += factor.represented[row];
            }
            if (part.claimed)
                foreach (row; part.rows)
                    add(row);
            else
                foreach (row; 0 .. factor.fair.length)
                    add(row);
        }
    }

    private void summarizeColours(Node node)
    {
        auto dim = model.hierarchies[palette.hierarchy].dimension;
        foreach (i, part; node.parts)
        {
            if (part.bytes == Bytes.init)
                continue;
            auto block = &model.blocks[i];
            auto owner = block.owner[dim];
            auto factor = &block.factors[owner];
            auto values = factor.columns[dim];
            if (part.claimed && part.factor != owner)
            {
                foreach (a; 0 .. part.bytes.length)
                    node.comp[a][commonSlots[i]] += part.bytes[a];
                continue;
            }
            void add(size_t row)
            {
                auto slot = valueSlots[values[row]];
                node.comp[Accounting.fair][slot] += factor.fair[row];
                node.comp[Accounting.represented][slot] += factor.represented[row];
            }
            if (part.claimed)
                foreach (row; part.rows)
                    add(row);
            else
                foreach (row; 0 .. values.length)
                    add(row);
        }
    }
}

unittest // The coordinator hands over cached default splits before the view uses the engine.
{
    import core.sys.posix.poll : pollfd, POLLIN;
    import ncmu.collect.collector : pollTest, ScanResult, ScanState, ThreadCollector, WorkEstimate;
    import ncmu.model.json : parseModel;
    import std.file : readText;

    static final class TestCollector : ThreadCollector
    {
        this()
        {
            super(["Collect"], [WorkEstimate(1, 1)]);
        }

        override ScanResult collect()
        {
            return ScanResult(parseModel(readText("tests/fixtures/model.json")));
        }
    }

    auto collector = new TestCollector;
    collector.start(&Engine.prepareBrowser);
    pollfd ready = { fd: collector.descriptor(), events: POLLIN };
    assert(pollTest(ready, 5000) == 1);
    assert(collector.progress().state == ScanState.finished);
    auto engine = collector.takeResult().engine;
    auto root = engine.root();
    // Read the cache directly. Calling children() would fill missing entries.
    assert(root.grouped[HierarchyId.location], "Default root split was not prepared");
    auto top = root.lists[HierarchyId.location].order[Accounting.fair];
    assert(top.length == 2);
    foreach (child; top)
    {
        auto split = child.constraints[HierarchyId.location].node == engine.model.ram
            ? HierarchyId.type : HierarchyId.location;
        assert(child.grouped[split], "Default child split was not prepared: " ~ child.name);
        assert(child.lists[split].order[Accounting.fair].length);
    }
}
