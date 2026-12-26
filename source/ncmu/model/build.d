module ncmu.model.build;

import ncmu.model.model;
import ncmu.model.validate;

import std.exception : enforce;

/// Build a model once. Hierarchies and value maps are populated before factor rows.
/// Producers should give each parent at most one pruned node and one group
/// per program so that rows keep their view state across scans.
final class ModelBuilder
{
    private Model model;
    private Siblings[hierarchyCount] nodes;
    private bool[7] usedKeys;
    private TupleIndex[][] indexes;
    private Bytes totals;
    private long reducedTotal;

    private struct TupleIndex
    {
        size_t[Tuple] rows;
        bool reduced;
    }

    this(string capturedAt, string[] provenance = null)
    {
        model = new Model;
        model.capturedAt = capturedAt;
        model.provenance = provenance.dup;
        foreach (i, ref dim; model.dimensions)
            dim.hierarchies = i == DimensionId.process
                ? [HierarchyId.process, HierarchyId.program] : [cast(HierarchyId) i];
    }

    void setDimensionLabel(DimensionId dimension, string label)
    {
        model.dimensions[checkId(dimension, "dimension")].label = label;
    }

    /// Initialize a hierarchy and its implicit empty root.
    void setHierarchy(HierarchyId id, string label, string key, string directLabel,
        bool hasLeafMap = false)
    {
        auto h = &model.hierarchies[checkId(id, "hierarchy")];
        enforce(!h.parents.length, "Hierarchy already initialized");
        checkSplitKey(key, usedKeys, "key");
        auto dim = id == HierarchyId.program ? DimensionId.process : cast(DimensionId) id;
        *h = Hierarchy(dim, label, key, directLabel, [absent], [""], [Role.ordinary], [0]);
        h.hasLeafMap = hasLeafMap;
    }

    /// Intern by parent and name. Repeating an identity requires identical metadata.
    uint internNode(HierarchyId id, uint parent, string name, Role role = Role.ordinary,
        ulong count = 0)
    {
        auto h = &model.hierarchies[checkId(id, "hierarchy")];
        checkParent(parent, h.parents.length, "parent");
        if (auto existing = Sibling(parent, name) in nodes[id])
        {
            enforce(h.roles[*existing] == role && h.prunedCounts[*existing] == count,
                "Conflicting sibling metadata");
            return *existing;
        }
        auto node = cast(uint) h.parents.length;
        checkRole(role, node, "role");
        if (count)
            checkCount(role, 0, count, "count");
        checkName(nodes[id], parent, name, node, "name");
        h.parents ~= parent;
        h.names ~= name;
        h.roles ~= role;
        h.prunedCounts ~= count;
        return node;
    }

    void setNote(HierarchyId id, uint node, string note)
    {
        auto h = &model.hierarchies[checkId(id, "hierarchy")];
        checkIndex(node, h.names.length, "", "Invalid or duplicate note node");
        enforce(node !in h.notes, "Invalid or duplicate note node");
        h.notes[node] = note;
    }

    void setHints(uint node, HierarchyId[] hints)
    {
        auto h = &model.hierarchies[HierarchyId.type];
        checkIndex(node, h.names.length, "", "Invalid or duplicate hint node");
        enforce(node !in h.hints, "Invalid or duplicate hint node");
        foreach (hint; hints)
            checkId(hint, "hints");
        h.hints[node] = hints.dup;
    }

    void setKernelTerm(uint node, string term)
    {
        auto h = &model.hierarchies[HierarchyId.type];
        checkIndex(node, h.names.length, "", "Invalid or duplicate kernel node");
        enforce(node !in h.kernel, "Invalid or duplicate kernel node");
        h.kernel[node] = term;
    }

    /// Append to an explicit value domain, including either half of a pruned PID pair.
    uint addLeafValue(HierarchyId id, uint node)
    {
        auto h = &model.hierarchies[checkId(id, "hierarchy")];
        enforce(h.hasLeafMap, "Invalid leaf mapping");
        checkIndex(node, h.names.length, "", "Invalid leaf mapping");
        checkLeafMap(h.dimension, h.hasLeafMap, "leaf");
        auto value = cast(uint) h.leaf.length;
        h.leaf ~= node;
        return value;
    }

    void addProcess(ulong pid, Process process)
    {
        checkProcessPid(model, pid, "processes");
        checkSize(process.rssBytes, "", "Negative process size");
        checkSize(process.swapRefBytes, "", "Negative process size");
        enforce(process.hasUid || process.uid == 0, "UID requires hasUid");
        model.processes[pid] = process;
    }

    size_t addBlock(string source, Bytes bytes)
    {
        foreach (size; bytes)
            checkSize(size, "totals");
        addBlockTotals(totals, bytes, "totals");
        Block block;
        block.source = source;
        block.totals = bytes;
        block.owner[] = absent;
        auto index = model.blocks.length;
        model.blocks ~= block;
        indexes ~= cast(TupleIndex[]) null;
        return index;
    }

    size_t addFactor(size_t blockIndex, const(DimensionId)[] dimensions, bool reduced = false)
    {
        auto block = model.blocks[blockIndex];
        auto index = block.factors.length;
        Factor factor;
        checkColumnCount(dimensions.length, dimensions.length, "columns");
        foreach (dim; dimensions)
            claimDimension(block, cast(uint) index, dim, "dimensions");
        factor.dimensions = dimensions.dup;
        if (reduced)
            checkReduced(factor, "reduced");
        block.factors ~= factor;
        model.blocks[blockIndex] = block;
        indexes[blockIndex] ~= TupleIndex(null, reduced);
        return index;
    }

    /// Values are supplied in the factor's dimension order. Repeated tuples sum in place.
    void addRow(size_t block, size_t factorIndex, const(uint)[] values, Bytes bytes,
        long reduced = 0)
    {
        auto factor = &model.blocks[block].factors[factorIndex];
        auto index = &indexes[block][factorIndex];
        checkColumnCount(values.length, factor.dimensions.length, "columns");
        foreach (size; bytes)
            checkSize(size, "", "Negative row size");
        checkSize(reduced, "", "Invalid reduced size");
        enforce(index.reduced || reduced == 0, "Invalid reduced size");
        Tuple tuple;
        foreach (i, dim; factor.dimensions)
        {
            checkValue(model.hierarchies[cast(HierarchyId) dim], values[i], "columns");
            tuple[dim] = values[i];
        }
        auto row = tuple in index.rows;
        enforce(!row || (bytes[0] <= long.max - factor.fair[*row] &&
            bytes[1] <= long.max - factor.represented[*row]), "Row size overflow");
        addReducedTotal(reducedTotal, reduced, "reduced");
        if (row)
        {
            if (index.reduced)
                factor.reduced[*row] += reduced;
            factor.fair[*row] += bytes[0];
            factor.represented[*row] += bytes[1];
            return;
        }

        index.rows[tuple] = factor.fair.length;
        foreach (dim; factor.dimensions)
            factor.columns[dim] ~= tuple[dim];
        factor.fair ~= bytes[0];
        factor.represented ~= bytes[1];
        if (index.reduced)
            factor.reduced ~= reduced;
    }

    /// Copy what grew a piece at a time, or came from all over a scan, to arrays
    /// of just its size. A model stays much longer than what was allocated
    /// between its pieces, and would keep the memory of all that from being
    /// returned.
    private static void pack(Model model)
    {
        foreach (ref h; model.hierarchies)
        {
            Text text;
            foreach (name; h.names)
                text.length += name.length;
            auto names = new string[h.names.length];
            foreach (i, name; h.names)
                names[i] = text.add(name);
            h.names = names;
            h.parents = h.parents.dup;
            h.roles = h.roles.dup;
            h.prunedCounts = h.prunedCounts.dup;
            h.leaf = h.leaf.dup;
        }
        Text text;
        foreach (ref process; model.processes)
            text.length += process.program.length + process.comm.length + process.unit.length;
        foreach (ref process; model.processes)
        {
            process.program = text.add(process.program);
            process.comm = text.add(process.comm);
            process.unit = text.add(process.unit);
        }
        foreach (ref block; model.blocks)
            foreach (ref factor; block.factors)
            {
                foreach (ref column; factor.columns)
                    column = column.dup;
                factor.fair = factor.fair.dup;
                factor.represented = factor.represented.dup;
                factor.reduced = factor.reduced.dup;
            }
    }

    /// Strings in one array, whose length is summed up before the first is added.
    private static struct Text
    {
        size_t length;
        private char[] rest;

        string add(string item)
        {
            if (rest is null)
                rest = new char[length];
            auto copy = rest[0 .. item.length];
            rest = rest[item.length .. $];
            copy[] = item[];
            // Nothing writes to it again.
            return cast(string) copy;
        }
    }

    Model finish()
    {
        checkTimestamp(model.capturedAt);
        foreach (ref h; model.hierarchies)
        {
            checkNodeCount(h, "hierarchy");
            checkPrunedCounts(h, "hierarchy");
            checkLeafMap(h.dimension, h.hasLeafMap, "leaf");
            prepareHierarchy(model, h, "hierarchy");
        }
        checkPidMapping(model, "hierarchies");
        foreach (ref block; model.blocks)
        {
            checkOwners(block, "factors");
            foreach (ref factor; block.factors)
            {
                auto remaining = block.totals;
                foreach (row, fair; factor.fair)
                {
                    subtractAmount(remaining[0], fair, "fair");
                    subtractAmount(remaining[1], factor.represented[row], "represented");
                }
                checkAmountSum(remaining[0], "fair");
                checkAmountSum(remaining[1], "represented");
            }
        }
        pack(model);
        auto result = model;
        model = null;
        nodes[] = null;
        indexes = null;
        return result;
    }
}
