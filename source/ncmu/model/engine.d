module ncmu.model.engine;

import ncmu.model.model;
import ncmu.model.palette : Palette, Slot, slotCount, makePalette;
import std.algorithm : filter, sort;
import std.array : array;
import std.conv : to;
import std.string : indexOf;

/// `changed` is the sizeless row that reports the lowered rows below its parent.
enum StepKind : char { value = 'v', direct = 'd', unknown = 'u', changed = 'c' }

/// A measured row that was lowered to fit its block, and by how much.
struct Reduction
{
    uint[dimensionCount] values;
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
    package Node[string] byStep;
}

final class Node
{
    Node parent;
    string key;
    Step step;
    string name;
    Role role;
    ulong prunedCount;
    Constraint[hierarchyCount] constraints;
    Part[] parts;
    Bytes bytes;
    long[slotCount][2] comp;
    long[Place.max + 1][2] places;
    size_t[2] siblingIndex;
    /// The lowered rows among this node's.
    const(Reduction)[] reductions;

    package ChildList[hierarchyCount] lists;
    package bool[hierarchyCount] grouped;
    /// Splits that would only repeat the node as its own direct child.
    package bool[hierarchyCount] redundant;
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

final class Engine
{
    const Model model;
    Palette palette;
    private Node rootNode;
    private Slot[] valueSlots;
    private Slot[] commonSlots;
    private Place[] commonPlaces;

    this(const Model model, HierarchyId palette = HierarchyId.type)
    {
        this.model = model;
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
        Node[] ranked;
        if (palette != HierarchyId.type)
            ranked = group(rootNode, palette);
        this.palette = makePalette(model.hierarchies[palette], palette, ranked);
        prepareColours();
        preparePlaces();
        summarize(rootNode);
        if (ranked.length && !pinned(rootNode, palette))
            cacheChildren(rootNode, palette, ranked);
    }

    Node root() { return rootNode; }

    private static Reduction[] reductionsOf(const Model model)
    {
        Reduction[] result;
        foreach (ref block; model.blocks)
            foreach (ref factor; block.factors)
                foreach (row, bytes; factor.reduced)
                    if (bytes)
                    {
                        Reduction reduction;
                        reduction.bytes = bytes;
                        foreach (dimension; factor.dimensions)
                            reduction.values[dimension] = factor.columns[dimension][row];
                        result ~= reduction;
                    }
        return result;
    }

    /// Whether the node's size comes from the list of cached files, so that
    /// lowering its rows lowered it. Other splits come from the page totals.
    bool sizedByFileList(const Node node) const
    {
        auto file = node.constraints[HierarchyId.file];
        auto type = node.constraints[HierarchyId.type];
        return file.node != 0 || file.kind != StepKind.value ||
            model.hierarchies[HierarchyId.type].depths[type.node] > 1;
    }

    /// A lowered row's file or group of files, and the filesystem holding it.
    string entryName(Reduction reduction) const
    {
        auto file = &model.hierarchies[HierarchyId.file];
        auto node = file.valueNode(reduction.values[DimensionId.file]);
        auto filesystem = file.ancestor(node, 1);
        return node == filesystem ? file.names[node]
            : file.names[node] ~ " on " ~ file.names[filesystem];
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
            summarize(child);
            result.byStep[child.key[node.key.length + 1 .. $]] = child;
        }
        foreach (account; 0 .. result.order.length)
        {
            auto ordered = grouped.dup;
            ordered.sort!((a, b) => a.bytes[account] != b.bytes[account]
                ? a.bytes[account] > b.bytes[account]
                : a.name != b.name ? a.name < b.name : a.key < b.key);
            foreach (i, child; ordered)
                child.siblingIndex[account] = i;
            result.order[account] = ordered;
        }
        if (grouped.length && node.reductions.length && listsFiles(node, hierarchy))
        {
            result.mark = changedMark(node, hierarchy);
            result.byStep[result.mark.key[node.key.length + 1 .. $]] = result.mark;
        }
        return node.lists[hierarchy] = result;
    }

    // By File, or by the kinds of cached memory that the file list tells apart.
    private bool listsFiles(const Node node, HierarchyId hierarchy) const
    {
        return hierarchy == HierarchyId.file || hierarchy == HierarchyId.type &&
            model.hierarchies[hierarchy].depths[node.constraints[hierarchy].node] > 0;
    }

    private Node changedMark(Node parent, HierarchyId hierarchy)
    {
        auto mark = new Node;
        auto id = parent.constraints[hierarchy].node;
        mark.parent = parent;
        mark.step = Step(hierarchy, id, StepKind.changed);
        mark.key = childKey(parent, mark.step);
        mark.name = "<changed while measuring>";
        mark.constraints = parent.constraints;
        mark.reductions = parent.reductions;
        return mark;
    }

    private string childKey(const Node parent, Step step) const
    {
        return parent.key ~ '\x1f' ~ hierarchyChar(step.hierarchy) ~ step.node.to!string ~ cast(char) step.kind;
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
            if (segment.length == 0)
                break;
            Node next;
            foreach (i, ref h; model.hierarchies)
                if (segment[0] == hierarchyChar(cast(HierarchyId) i))
                {
                    next = children(node, cast(HierarchyId) i).byStep.get(segment, null);
                    break;
                }
            if (next is null)
                break;
            node = next;
            key = key[end .. $];
        }
        return node;
    }

    private char hierarchyChar(HierarchyId hierarchy) const
    {
        return "1234675"[hierarchy];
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
                child.key = childKey(node, child.step);
                child.name = kind == StepKind.direct ? h.directLabel
                    : kind == StepKind.unknown ? "<not attributed>"
                    : hierarchy == HierarchyId.location ? locationLabel(h.names[id]) : h.names[id];
                child.role = kind == StepKind.unknown ? Role.remainder : h.roles[id];
                child.prunedCount = kind == StepKind.unknown ? 0 : h.prunedCounts[id];
                child.constraints = node.constraints;
                child.constraints[hierarchy] = Constraint(id, kind);
                child.reductions = node.reductions.filter!(reduction =>
                    within(hierarchy, child.constraints[hierarchy], reduction.values[h.dimension])).array;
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

            Part[uint] partitions;
            void add(uint row)
            {
                auto bytes = factor.bytes(row);
                if (bytes == Bytes.init)
                    return;
                auto bucket = groupKey(values[row]);
                auto target = bucket in partitions;
                if (target is null)
                {
                    partitions[bucket] = Part(owner);
                    target = bucket in partitions;
                }
                target.rows ~= row;
                foreach (a; 0 .. bytes.length)
                    target.bytes[a] += bytes[a];
            }

            if (part.claimed)
                foreach (row; part.rows)
                    add(row);
            else
                foreach (row; 0 .. values.length)
                    add(cast(uint) row);

            foreach (group, subset; partitions)
                attach(group, i, !part.claimed && partitions.length == 1 ? part : subset);
        }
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

    private void summarize(Node node)
    {
        summarizePlaces(node);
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
