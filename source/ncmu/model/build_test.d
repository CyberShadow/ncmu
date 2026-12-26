module ncmu.model.build_test;

version (unittest)
{
    import ncmu.model.build : ModelBuilder;
    import ncmu.model.model : Bytes, DimensionId, HierarchyId, Model, Process, Role;
    import ncmu.model.validate : checkTimestamp;
    import std.algorithm : canFind;
    import std.conv : to;

    private alias H = HierarchyId;
    private alias D = DimensionId;
    private enum dimensions = [D.type, D.location, D.unit, D.process, D.file, D.state];

    // Every hierarchy has its compulsory root. Callers supply any Location and PID values.
    ModelBuilder emptyBuilder(bool locationMap = false, bool processMap = true,
        bool programMap = true)
    {
        auto builder = new ModelBuilder("2026-01-02T03:04:05Z");
        foreach (dim; dimensions)
            builder.setDimensionLabel(dim, dim.to!string);
        foreach (id; 0 .. H.max + 1)
        {
            auto hierarchy = cast(H) id;
            builder.setHierarchy(hierarchy, hierarchy.to!string, (id + 1).to!string,
                "<direct>", hierarchy == H.process ? processMap :
                hierarchy == H.program ? programMap : hierarchy == H.location && locationMap);
        }
        return builder;
    }

    private ModelBuilder withRam()
    {
        auto builder = emptyBuilder();
        builder.internNode(H.location, 0, "RAM");
        return builder;
    }

    private void rejects(string reason, lazy void action)
    {
        try
            action();
        catch (Exception error)
        {
            assert(error.msg.canFind(reason), "Expected " ~ reason ~ ", got " ~ error.msg);
            return;
        }
        assert(false, "Expected rejection: " ~ reason);
    }

    private void addPid(ModelBuilder builder, ulong pid, string name, uint programParent = 0)
    {
        builder.addProcess(pid, Process(name));
        auto label = name ~ " (" ~ pid.to!string ~ ")";
        builder.addLeafValue(H.process, builder.internNode(H.process, 0, label));
        builder.addLeafValue(H.program, builder.internNode(H.program, programParent, label));
    }

    private auto rowBuilder(Bytes totals, bool reduced = false)
    {
        auto builder = withRam();
        addPid(builder, 10, "shell");
        builder.addFactor(builder.addBlock("sample", totals), dimensions, reduced);
        return builder;
    }

    private enum values = [0u, 1, 0, 0, 0, 0];

    private ModelBuilder twoReducedFactors()
    {
        auto builder = rowBuilder([1, 1], true);
        auto block = builder.addBlock("type and file", [1, 1]);
        builder.addFactor(block, [D.type, D.file], true);
        auto placement = builder.addFactor(block, [D.location, D.unit, D.process, D.state]);
        builder.addRow(0, 0, values, [1, 1], long.max - 2);
        builder.addRow(block, 0, [0, 0], [1, 1], 1);
        builder.addRow(block, placement, [1, 0, 0, 0], [1, 1]);
        return builder;
    }
}

unittest // Rebuild every field and row from the parsed model, including optional columns.
{
    import ncmu.model.json : parseModel;
    import std.file : readText;
    import std.json : JSONValue, parseJSON;

    auto document = parseJSON(readText("tests/fixtures/model.json"));
    document["dimensions"].array[4]["hierarchies"].array[0]["notes"] =
        JSONValue(["0": "100%25 of cache"]);
    auto factor = &document["blocks"].array[0]["factors"].array[0];
    auto reduced = new long[(*factor)["fair"].array.length];
    reduced[0] = 7;
    (*factor)["reduced"] = JSONValue(reduced);
    auto expected = parseModel(document.toString());

    auto builder = new ModelBuilder(expected.capturedAt, expected.provenance);
    foreach (id, ref dimension; expected.dimensions)
        builder.setDimensionLabel(cast(D) id, dimension.label);
    foreach (id, ref hierarchy; expected.hierarchies)
    {
        auto h = cast(H) id;
        builder.setHierarchy(h, hierarchy.label, hierarchy.key, hierarchy.directLabel,
            hierarchy.hasLeafMap);
        foreach (node; 1 .. hierarchy.names.length)
            assert(builder.internNode(h, hierarchy.parents[node], hierarchy.names[node],
                hierarchy.roles[node], hierarchy.prunedCounts[node]) == node);
        foreach (node, note; hierarchy.notes)
            builder.setNote(h, node, note);
        foreach (node, hints; hierarchy.hints)
            builder.setHints(node, hints);
        foreach (node, term; hierarchy.kernel)
            builder.setKernelTerm(node, term);
        foreach (value, node; hierarchy.leaf)
            assert(builder.addLeafValue(h, node) == value);
    }
    foreach (pid, process; expected.processes)
        builder.addProcess(pid, process);
    foreach (ref block; expected.blocks)
    {
        auto b = builder.addBlock(block.source, block.totals);
        foreach (ref f; block.factors)
        {
            auto index = builder.addFactor(b, f.dimensions, f.reduced.length != 0);
            auto tuple = new uint[f.dimensions.length];
            foreach (row; 0 .. f.fair.length)
            {
                foreach (i, dim; f.dimensions)
                    tuple[i] = f.columns[dim][row];
                builder.addRow(b, index, tuple, f.bytes(row), f.reduced.length ? f.reduced[row] : 0);
            }
        }
    }

    auto actual = builder.finish();
    assert(actual.capturedAt == expected.capturedAt);
    assert(actual.provenance == expected.provenance);
    assert(actual.dimensions[] == expected.dimensions[]);
    assert(actual.hierarchies[] == expected.hierarchies[]);
    assert(actual.blocks == expected.blocks);
    assert(actual.processes == expected.processes);
    assert(actual.pidValues == expected.pidValues);
    assert(actual.ram == expected.ram);
}

unittest // Identical sibling identities reuse their ID, while another parent gets its own node.
{
    auto builder = withRam();
    auto first = builder.internNode(H.file, 0, "first");
    auto second = builder.internNode(H.file, 0, "second");
    auto pruned = builder.internNode(H.file, first, "small", Role.pruned, 4);
    assert(builder.internNode(H.file, first, "small", Role.pruned, 4) == pruned);
    assert(builder.internNode(H.file, second, "small", Role.pruned, 4) != pruned);
    assert(builder.finish().hierarchies[H.file].names == ["", "first", "second", "small", "small"]);
}

unittest // Repeated tuples accumulate independently of intervening distinct tuples.
{
    foreach (reduced; [false, true])
    {
        auto builder = rowBuilder([9, 15], reduced);
        auto distinct = values.dup;
        distinct[0] = builder.internNode(H.type, 0, "Other");
        builder.addRow(0, 0, values, [2, 4], reduced ? 3 : 0);
        builder.addRow(0, 0, distinct, [1, 5], reduced ? 7 : 0);
        builder.addRow(0, 0, values, [6, 6], reduced ? 8 : 0);
        auto factor = builder.finish().blocks[0].factors[0];
        assert(factor.columns[D.type] == [0u, distinct[0]]);
        assert(factor.fair == [8L, 1]);
        assert(factor.represented == [10L, 5]);
        assert(factor.reduced == (reduced ? [11L, 7] : null));
    }
}

unittest // A factor of type and file takes lowered rows in either order of its dimensions.
{
    foreach (order; [[D.type, D.file], [D.file, D.type]])
    {
        auto builder = withRam();
        addPid(builder, 10, "shell");
        auto block = builder.addBlock("sample", [3, 4]);
        auto factor = builder.addFactor(block, order, true);
        builder.addFactor(block, [D.location, D.unit, D.process, D.state]);
        builder.addRow(block, factor, [0, 0], [3, 4], 7);
        rejects("Invalid reduced size", builder.addRow(block, factor, [0, 0], [0, 0], -1));
        builder.addRow(block, 1, [1, 0, 0, 0], [3, 4]);
        assert(builder.finish().blocks[0].factors[0].reduced == [7L]);
    }
}

unittest // Hierarchy construction rejects invalid IDs, metadata and tree shape.
{
    auto builder = withRam();
    rejects("integer out of range", builder.internNode(H.file, 1, "future parent"));
    rejects("unknown role", builder.internNode(H.file, 0, "bad role", cast(Role) 255));
    rejects("unexpected or duplicate count", builder.internNode(H.file, 0, "ordinary", Role.ordinary, 1));
    auto node = builder.internNode(H.file, 0, "small", Role.pruned, 2);
    rejects("Conflicting sibling metadata", builder.internNode(H.file, 0, "small", Role.pruned, 3));
    rejects("Conflicting sibling metadata", builder.internNode(H.file, 0, "small"));
    rejects("Invalid or duplicate note node", builder.setNote(H.file, node + 1, "missing"));
    builder.setNote(H.file, node, "note");
    rejects("Invalid or duplicate note node", builder.setNote(H.file, node, "again"));
    rejects("Invalid or duplicate hint node", builder.setHints(1, [H.file]));
    rejects(": unknown ID", builder.setHints(0, [cast(H) 255]));
    rejects("Invalid or duplicate kernel node", builder.setKernelTerm(1, "missing"));
    rejects("Invalid leaf mapping", builder.addLeafValue(H.file, 0));
    rejects("Invalid leaf mapping", builder.addLeafValue(H.program, 1));
    rejects("Hierarchy already initialized", builder.setHierarchy(H.file, "", "5", ""));
    builder.internNode(H.file, 0, "count absent", Role.pruned);
    rejects("missing pruned count", builder.finish());
}

unittest // Every hierarchy is required and its split key must be unique and in range.
{
    auto builder = new ModelBuilder("2026-01-02T03:04:05Z");
    rejects("expected one name per node", builder.finish());
    rejects("expected a split key", builder.setHierarchy(H.type, "", "8", ""));
    builder.setHierarchy(H.type, "", "1", "");
    rejects("duplicate split key", builder.setHierarchy(H.file, "", "1", ""));
}

unittest // Capture timestamps require valid syntax, calendar dates and zones in ASCII.
{
    foreach (timestamp; [
        "2026-01-02 03:04:05Z",
        "2026-02-29T03:04:05Z",
        "2026-01-02T03:04:05+24:00",
        "2026-01-02T03:04:05\uFF3A",
        "0000-01-02T03:04:05Z",
        "2026-01-02T23:59:60Z",
        "2026-01-02T03:04:05",
        "2026-01-02T03:04:05.Z",
        "2026-01-02T03:04:05Z\n",
        "2026-01-02T03:04:05+03:60",
        "2026-01-02T03:04:05+0300",
    ])
        rejects("$.captured_at: invalid timestamp", new ModelBuilder(timestamp).finish());
    foreach (timestamp; [
        "2026-01-02T03:04:05Z",
        "2024-02-29T23:59:59.123456789+23:59",
        "2026-01-02T03:04:05.1-00:00",
    ])
        checkTimestamp(timestamp);
}

private struct Mallinfo
{
    size_t arena, ordblks, smblks, hblks, hblkhd, usmblks, fsmblks, uordblks, fordblks, keepcost;
}

private extern (C) Mallinfo mallinfo2() @nogc nothrow;

unittest // A thread that builds a model, as every scan's does, leaves no memory behind.
{
    import core.thread : Thread;

    static void build()
    {
        auto thread = new Thread({ withRam().finish(); });
        thread.start();
        thread.join();
    }

    static size_t allocated()
    {
        immutable info = mallinfo2();
        return info.uordblks + info.hblkhd;
    }

    // The first threads allocate what later ones reuse.
    foreach (i; 0 .. 4)
        build();
    immutable before = allocated();
    foreach (i; 0 .. 16)
        build();
    immutable after = allocated();
    assert(after < before + (1 << 20), "memory left behind by threads");
}

unittest // Builder methods reject unknown dimension and hierarchy IDs before indexing.
{
    auto builder = withRam();
    enum dim = cast(D) (D.max + 1);
    enum hierarchy = cast(H) (H.max + 1);
    rejects("dimension: unknown ID", builder.setDimensionLabel(dim, "invalid"));
    rejects("hierarchy: unknown ID", builder.setHierarchy(hierarchy, "", "1", ""));
    rejects("hierarchy: unknown ID", builder.internNode(hierarchy, 0, "invalid"));
    rejects("hierarchy: unknown ID", builder.setNote(hierarchy, 0, "invalid"));
    rejects("hierarchy: unknown ID", builder.addLeafValue(hierarchy, 0));
}

unittest // Location only permits RAM and Swap with the documented placement names and roles.
{
    auto builder = emptyBuilder();
    rejects("missing RAM", builder.finish());
    builder = emptyBuilder(true);
    builder.internNode(H.location, 0, "RAM");
    rejects("expected identity mapping", builder.finish());

    builder = withRam();
    builder.internNode(H.location, 0, "zram");
    rejects("unknown location", builder.finish());

    builder = withRam();
    builder.internNode(H.location, 1, "On swap device");
    rejects("only Swap has placement children", builder.finish());

    foreach (entry; ["unlisted", "nested", "wrong role", "wrong remainder"])
    {
        builder = withRam();
        auto swap = builder.internNode(H.location, 0, "Swap");
        switch (entry)
        {
            case "unlisted":
                builder.internNode(H.location, swap, "Elsewhere");
                rejects("unknown swap placement", builder.finish());
                break;
            case "nested":
                auto device = builder.internNode(H.location, swap, "On swap device");
                builder.internNode(H.location, device, "<not attributed>", Role.remainder);
                rejects("only Swap has placement children", builder.finish());
                break;
            default:
                if (entry == "wrong role")
                    builder.internNode(H.location, swap, "On swap device", Role.remainder);
                else
                    builder.internNode(H.location, swap, "<not attributed>");
                rejects("invalid location role", builder.finish());
                break;
        }
    }
}

unittest // Both PID maps must be explicit, with the same number of values.
{
    foreach (maps; [[false, true], [true, false]])
    {
        auto builder = emptyBuilder(false, maps[0], maps[1]);
        builder.internNode(H.location, 0, "RAM");
        rejects("expected explicit PID mapping", builder.finish());
    }
    auto builder = withRam();
    builder.addLeafValue(H.process, builder.internNode(H.process, 0, "small", Role.pruned, 1));
    rejects("mismatched PID column domain", builder.finish());
}

unittest // Process records require nonzero unique PIDs and nonnegative sizes.
{
    auto builder = withRam();
    rejects("invalid or duplicate PID", builder.addProcess(0, Process("shell")));
    builder.addProcess(10, Process("shell"));
    rejects("invalid or duplicate PID", builder.addProcess(10, Process("shell")));
    auto process = Process("editor");
    process.rssBytes = -1;
    rejects("Negative process size", builder.addProcess(11, process));
    process.rssBytes = 0;
    process.swapRefBytes = -1;
    rejects("Negative process size", builder.addProcess(11, process));
}

unittest // A nonzero UID requires an explicit UID field.
{
    auto builder = withRam();
    auto process = Process("shell");
    process.uid = 1000;
    rejects("UID requires hasUid", builder.addProcess(10, process));
}

unittest // Identified PID leaves need a valid name agreeing with the process record.
{
    foreach (example; [
        ["shell", "expected PID name"], ["shell (01)", "expected decimal key"],
        ["shell (11)", "PID name disagrees with processes"],
        ["editor (10)", "PID name disagrees with processes"],
    ])
    {
        auto builder = withRam();
        builder.addProcess(10, Process("shell"));
        foreach (h; [H.process, H.program])
            builder.addLeafValue(h, builder.internNode(h, 0, example[0]));
        rejects(example[1], builder.finish());
    }
}

unittest // PID values cannot repeat an identified node or PID, even under different parents.
{
    foreach (sameNode; [true, false])
    {
        auto builder = withRam();
        addPid(builder, 10, "shell");
        auto parent = sameNode ? 0 : builder.internNode(H.process, 0, "another parent");
        builder.addLeafValue(H.process, builder.internNode(H.process, parent, "shell (10)"));
        builder.addLeafValue(H.program, builder.internNode(H.program, 0, "shell (10)"));
        rejects(sameNode ? "duplicate non-pruned node" : "duplicate PID", builder.finish());
    }
}

unittest // Each PID value must refer to the same identity in both hierarchies.
{
    auto builder = withRam();
    foreach (pid; [10u, 11u])
        builder.addProcess(pid, Process("shell"));
    foreach (h; [H.process, H.program])
        foreach (name; h == H.process ? ["shell (10)", "shell (11)"] : ["shell (11)", "shell (10)"])
            builder.addLeafValue(h, builder.internNode(h, 0, name));
    rejects("PID identity disagrees", builder.finish());

    foreach (name; ["other", "small"])
    {
        builder = withRam();
        builder.addLeafValue(H.process, builder.internNode(H.process, 0, "other", Role.remainder));
        builder.addLeafValue(H.program, builder.internNode(H.program, 0, name,
            name == "other" ? Role.outside : Role.remainder));
        rejects("identity disagrees", builder.finish());
    }
}

unittest // Each factor has columns, owns its dimensions exclusively, and covers reductions legally.
{
    rejects("expected a column per dimension", withRam().addFactorForTest([]));
    rejects("unknown ID", withRam().addFactorForTest([cast(D) 255]));
    rejects("repeated dimension", withRam().addFactorForTest([D.file, D.file]));
    foreach (lowered; [[D.type, D.file], [D.file, D.type], dimensions.dup])
        withRam().addFactorForTest(lowered, true);
    foreach (lowered; [[D.type], [D.file], dimensions[0 .. $ - 1].dup, [D.type, D.location]])
        rejects("expected a factor of all dimensions, or of type and file",
            withRam().addFactorForTest(lowered, true));
    auto builder = withRam();
    builder.addFactorForTest([D.file]);
    rejects("repeated dimension", builder.addFactor(0, [D.file]));
    rejects("missing dimensions", builder.finish());
}

version (unittest)
{
    private void addFactorForTest(ModelBuilder builder, D[] columns, bool reduced = false)
    {
        builder.addFactor(builder.addBlock("sample", [0, 0]), columns, reduced);
    }
}

unittest // Rows require one valid value per column and nonnegative sizes.
{
    auto builder = rowBuilder([0, 0]);
    rejects("expected a column per dimension", builder.addRow(0, 0, values[0 .. $ - 1], [0, 0]));
    rejects("expected a column per dimension", builder.addRow(0, 0, values ~ 0u, [0, 0]));
    rejects("integer out of range", builder.addRow(0, 0, [1, 1, 0, 0, 0, 0], [0, 0]));
    rejects("integer out of range", builder.addRow(0, 0, [0, 1, 0, 1, 0, 0], [0, 0]));
    auto swap = builder.internNode(H.location, 0, "Swap");
    foreach (location; [0u, swap])
        rejects("expected RAM or a Swap placement",
            builder.addRow(0, 0, [0, location, 0, 0, 0, 0], [0, 0]));
    rejects("Negative row size", builder.addRow(0, 0, values, [-1, 0]));
    rejects("Negative row size", builder.addRow(0, 0, values, [0, -1]));
    rejects("Invalid reduced size", builder.addRow(0, 0, values, [0, 0], 1));
    rejects("Invalid reduced size", rowBuilder([0, 0], true).addRow(0, 0, values, [0, 0], -1));
}

unittest // Both row sums must equal their block total and cannot overflow it.
{
    foreach (account, reason; ["fair: sum differs", "represented: sum differs"])
        foreach (bytes; [0L, 2L])
        {
            auto builder = rowBuilder([1, 1]);
            Bytes rowBytes = [1, 1];
            rowBytes[account] = bytes;
            builder.addRow(0, 0, values, rowBytes);
            rejects(reason, builder.finish());
        }

    auto builder = rowBuilder([long.max, long.max]);
    auto otherType = builder.internNode(H.type, 0, "Other");
    builder.addRow(0, 0, values, [long.max, long.max]);
    builder.addRow(0, 0, [otherType, 1, 0, 0, 0, 0], [1, 1]);
    rejects("fair: sum differs", builder.finish());
}

unittest // A repeated tuple can bring two factors to the largest valid reduction.
{
    auto builder = twoReducedFactors();
    builder.addRow(1, 0, [0, 0], [0, 0], 1);
    auto model = builder.finish();
    assert(model.blocks[0].factors[0].reduced == [long.max - 2]);
    assert(model.blocks[1].factors[0].reduced == [2L]);
}

unittest // A repeated tuple can overflow the model total while its own row still fits.
{
    import std.exception : collectException;

    auto builder = twoReducedFactors();
    auto error = collectException(builder.addRow(1, 0, [0, 0], [0, 0], 2));
    enum expected = "reduced: model reduced total overflow";
    assert(error !is null, "Expected rejection: " ~ expected);
    assert(error.msg == expected, error.msg);
}

unittest // Repeated tuples cannot overflow either accounting or the reduction.
{
    auto builder = rowBuilder([long.max, long.max], true);
    builder.addRow(0, 0, values, [long.max, long.max], long.max);
    rejects("Row size overflow", builder.addRow(0, 0, values, [1, 0]));
    rejects("Row size overflow", builder.addRow(0, 0, values, [0, 1]));
    rejects("model reduced total overflow", builder.addRow(0, 0, values, [0, 0], 1));
}

unittest // Block sizes are nonnegative and their model-wide total cannot overflow.
{
    foreach (account; 0 .. Bytes.length)
    {
        auto builder = withRam();
        Bytes amount;
        amount[account] = -1;
        rejects("integer out of range", builder.addBlock("negative", amount));
        amount[account] = long.max;
        builder.addBlock("maximum", amount);
        amount[account] = 1;
        rejects("model total overflow", builder.addBlock("overflow", amount));
    }
}

unittest // Several distinct values may map to the same pruned nodes in both PID hierarchies.
{
    auto builder = withRam();
    addPid(builder, 10, "shell");
    foreach (h; [H.process, H.program])
    {
        auto pruned = builder.internNode(h, 0, "<smaller>", Role.pruned, 2);
        foreach (value; [1u, 2u])
            assert(builder.addLeafValue(h, pruned) == value);
    }
    auto model = builder.finish();
    assert(model.pidValues == [10UL, 0, 0]);
    foreach (h; [H.process, H.program])
        assert(model.hierarchies[h].leaf == [1u, 2, 2]);
}
