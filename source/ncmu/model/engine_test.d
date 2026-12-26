module ncmu.model.engine_test;

import ncmu.model.engine : Engine, Node, StepKind;
import ncmu.model.model : Accounting, Bytes, DimensionId, HierarchyId, Model, Role,
    dimensionCount, hierarchyCount;
import ncmu.model.palette : slotCount;
import ncmu.model.model : Place;
import std.algorithm.iteration : sum;
import std.algorithm.searching : canFind, countUntil, find;
import std.algorithm.iteration : map;
import std.array : array;
import std.format : format;
import std.file : readText;
import ncmu.model.json : parseModel;
import std.random : Mt19937, uniform;
import std.range : empty, front;

version (unittest)
{
    /// The fixture with some file rows marked as lowered to fit their block.
    Model loweredFixture(long[string] byFile = ["document-000": 10, "document-001": 20, "<1 smaller files>": 5])
    {
        auto model = parseModel(readText("tests/fixtures/model.json"));
        auto factor = &model.blocks[0].factors[0];
        factor.reduced = new long[factor.fair.length];
        foreach (row, value; factor.columns[DimensionId.file])
            if (auto bytes = model.hierarchies[HierarchyId.file].names[value] in byFile)
                factor.reduced[row] = *bytes;
        return model;
    }

    private Node childNamed(Engine engine, Node parent, HierarchyId hierarchy, string name)
    {
        auto matches = engine.children(parent, hierarchy).order[0].find!(child => child.name == name);
        assert(!matches.empty, "Missing child " ~ name);
        return matches.front;
    }

    private long loweredBytes(const Node node)
    {
        return node.reductions.map!(reduction => reduction.bytes).sum;
    }

    private long lowering(Engine engine, const Node node)
    {
        return engine.lowering(node).map!(reduction => reduction.bytes).sum;
    }

    /**
     * Cached files, a factor of all dimensions, and object caches by folder, a
     * factor of type and file, on one filesystem, with rows lowered in both.
     * The caches' rows are of two services, a third has cached files only, and
     * all of both is in RAM, beside a block of swap.
     */
    Model slabFixture()
    {
        auto builder = new ModelBuilder("2026-01-02T03:04:05Z");
        foreach (i, label; ["Type", "Location", "Unit", "Process", "File", "State", "Program"])
        {
            auto id = cast(HierarchyId) i;
            if (i < dimensionCount)
                builder.setDimensionLabel(cast(DimensionId) i, label);
            builder.setHierarchy(id, label, ["1", "2", "3", "4", "6", "7", "5"][i], "<direct>",
                id == HierarchyId.process || id == HierarchyId.program);
        }
        uint node(HierarchyId id, string[] path...)
        {
            uint result;
            foreach (name; path)
                result = builder.internNode(id, result, name);
            return result;
        }
        uint type(string[] path...) { return node(HierarchyId.type, path); }
        uint file(string[] path...) { return node(HierarchyId.file, path); }
        auto data = type("Cached files", "File data");
        auto dentry = type("Kernel", "Object caches (slab)", "dentry");
        auto inode = type("Kernel", "Object caches (slab)", "inode_cache");
        auto other = type("Kernel", "Object caches (slab)", "kmalloc-64");
        auto ram = node(HierarchyId.location, "RAM");
        auto a = node(HierarchyId.unit, "a.service"), b = node(HierarchyId.unit, "b.service"),
            c = node(HierarchyId.unit, "c.service");
        foreach (id; [HierarchyId.process, HierarchyId.program])
            builder.addLeafValue(id, builder.internNode(id, 0, "<none>", Role.outside));
        auto state = node(HierarchyId.state, "clean");

        auto cache = builder.addBlock("Measured", [170, 170]);
        auto rows = builder.addFactor(cache, [DimensionId.type, DimensionId.location,
            DimensionId.unit, DimensionId.process, DimensionId.file, DimensionId.state], true);
        builder.addRow(cache, rows, [data, ram, a, 0, file("fs", "docs", "x"), state], [100, 100], 10);
        builder.addRow(cache, rows, [data, ram, a, 0, file("fs", "etc", "y"), state], [20, 20]);
        builder.addRow(cache, rows, [data, ram, c, 0, file("fs", "empty", "z"), state], [50, 50]);

        auto slab = builder.addBlock("Slab", [100, 100]);
        auto places = builder.addFactor(slab,
            [DimensionId.location, DimensionId.unit, DimensionId.process, DimensionId.state]);
        builder.addRow(slab, places, [ram, a, 0, state], [60, 60]);
        builder.addRow(slab, places, [ram, b, 0, state], [40, 40]);
        auto caches = builder.addFactor(slab, [DimensionId.type, DimensionId.file], true);
        builder.addRow(slab, caches, [dentry, file("fs", "docs")], [30, 30], 5);
        builder.addRow(slab, caches, [inode, file("fs", "docs")], [40, 40]);
        builder.addRow(slab, caches, [inode, file("fs", "etc")], [20, 20]);
        // Lowered to nothing: beside other rows, and as the only one of a folder.
        builder.addRow(slab, caches, [dentry, file("fs", "etc")], [0, 0], 7);
        builder.addRow(slab, caches, [dentry, file("fs", "empty")], [0, 0], 3);
        builder.addRow(slab, caches, [other, file("<none>")], [10, 10]);

        auto device = node(HierarchyId.location, "Swap", "On swap device");
        auto swap = builder.addBlock("Logical swap", [8, 8]);
        auto swapped = builder.addFactor(swap, [DimensionId.type, DimensionId.location,
            DimensionId.unit, DimensionId.process, DimensionId.file, DimensionId.state]);
        builder.addRow(swap, swapped, [type("Logical swap"), device, c, 0, file("<none>"), state],
            [8, 8]);
        return builder.finish();
    }
}

unittest // Lowered rows add a sizeless row to splits by File and by kind of cached memory only.
{
    auto engine = new Engine(loweredFixture());
    auto ram = engine.childNamed(engine.root(), HierarchyId.location, "RAM (physical)");
    auto cache = engine.childNamed(ram, HierarchyId.type, "Cached files");
    assert(engine.children(ram, HierarchyId.type).mark is null);
    foreach (hierarchy; [HierarchyId.unit, HierarchyId.process, HierarchyId.program, HierarchyId.state])
        assert(engine.children(cache, hierarchy).mark is null);

    foreach (hierarchy; [HierarchyId.type, HierarchyId.file])
    {
        auto list = engine.children(cache, hierarchy);
        auto mark = list.mark;
        assert(mark.name == "<changed while measuring>" && mark.bytes == Bytes.init);
        assert(loweredBytes(mark) == 35);
        assert(engine.resolve(mark.key) is mark);
        foreach (order; list.order)
            assert(!order.canFind(mark));
        foreach (other; 0 .. hierarchyCount)
            assert(engine.exhausted(mark, cast(HierarchyId) other));
    }
    assert(!engine.lowering(cache).length);
    assert(lowering(engine, engine.childNamed(cache, HierarchyId.type, "File data")) == 35);
}

unittest // Lowered rows leave every split an exact partition.
{
    checkRandomWalks(loweredFixture(), 1, 500);
}

unittest // The row covers the lowered rows within its parent, and no others.
{
    auto engine = new Engine(loweredFixture());
    auto root = engine.root();
    auto dirty = engine.childNamed(root, HierarchyId.state, "dirty");
    assert(!engine.lowering(dirty).length);
    assert(loweredBytes(engine.children(dirty, HierarchyId.file).mark) == 5);
    auto mount = engine.childNamed(root, HierarchyId.file, "/");
    assert(loweredBytes(engine.children(mount, HierarchyId.file).mark) == 35);
    auto documents = engine.childNamed(mount, HierarchyId.file, "documents");
    assert(loweredBytes(engine.children(documents, HierarchyId.file).mark) == 30);
    assert(lowering(engine, documents) == 30);
    auto archive = engine.childNamed(root, HierarchyId.file, "/mnt");
    assert(engine.children(archive, HierarchyId.file).mark is null);
}

unittest // Lowered object rows are told where a file tells them apart, not by cache alone.
{
    auto engine = new Engine(slabFixture());
    auto root = engine.root();
    auto fs = engine.childNamed(root, HierarchyId.file, "fs");

    // By File at the root: cached files and objects, to nothing too.
    auto list = engine.children(root, HierarchyId.file);
    assert(loweredBytes(list.mark) == 25);
    assert(!engine.lowering(root).length && !engine.children(root, HierarchyId.type).mark);
    auto names = engine.loweredEntries(engine.lowering(fs)).map!(entry => entry.name).array;
    assert(names == ["x on fs", "etc on fs", "docs on fs", "empty on fs"], format("%s", names));

    // A constraint that all rows of the block share does not claim it.
    auto ram = engine.childNamed(root, HierarchyId.location, "RAM (physical)");
    assert(loweredBytes(engine.children(ram, HierarchyId.file).mark) == 25);

    // The sizes of the caches are their own: nothing was taken off them.
    auto kernel = engine.childNamed(root, HierarchyId.type, "Kernel");
    auto caches = engine.childNamed(kernel, HierarchyId.type, "Object caches (slab)");
    auto dentry = engine.childNamed(caches, HierarchyId.type, "dentry");
    assert(dentry.bytes == [30L, 30] && loweredBytes(dentry) == 15);
    foreach (node; [kernel, caches, dentry])
        assert(!engine.lowering(node).length && !engine.children(node, HierarchyId.type).mark);
    // The list of cached files does size the types below a top-level one.
    auto cached = engine.childNamed(root, HierarchyId.type, "Cached files");
    assert(loweredBytes(engine.children(cached, HierarchyId.type).mark) == 10);
    assert(lowering(engine, engine.childNamed(cached, HierarchyId.type, "File data")) == 10);

    // A filesystem, split by Type, and then below a top-level type.
    assert(lowering(engine, fs) == 25 && !engine.children(fs, HierarchyId.type).mark);
    auto fsKernel = engine.childNamed(fs, HierarchyId.type, "Kernel");
    auto fsCaches = engine.childNamed(fsKernel, HierarchyId.type, "Object caches (slab)");
    foreach (node; [fsKernel, fsCaches])
    {
        assert(lowering(engine, node) == 15);
        assert(loweredBytes(engine.children(node, HierarchyId.type).mark) == 15);
    }
    auto fsCached = engine.childNamed(fs, HierarchyId.type, "Cached files");
    assert(loweredBytes(engine.children(fsCached, HierarchyId.type).mark) == 10);

    // Folders, one of them with rows of no bytes only.
    auto docs = engine.childNamed(fs, HierarchyId.file, "docs");
    assert(lowering(engine, docs) == 15);
    assert(loweredBytes(engine.children(docs, HierarchyId.file).mark) == 15);
    assert(lowering(engine, engine.childNamed(fs, HierarchyId.file, "etc")) == 7);
    auto empty = engine.childNamed(fs, HierarchyId.file, "empty");
    assert(empty.bytes == [50L, 50] && lowering(engine, empty) == 3);
    // Claimed by the files, the block is not told apart by service.
    auto unknown = engine.childNamed(docs, HierarchyId.unit, "<not attributed>");
    assert(unknown.bytes == [70L, 70] && lowering(engine, unknown) == 5);
    assert(lowering(engine, engine.childNamed(docs, HierarchyId.unit, "a.service")) == 10);

    // Under a service the block is not told apart by file, so no row of it is
    // the service's: with bytes of the block there, and without any.
    foreach (service, cachedFiles; ["a.service": 10, "b.service": 0, "c.service": 0])
    {
        auto unit = engine.childNamed(root, HierarchyId.unit, service);
        auto mark = engine.children(unit, HierarchyId.file).mark;
        assert(cachedFiles ? loweredBytes(mark) == cachedFiles : mark is null);
        assert(loweredBytes(unit) == cachedFiles);
    }
    auto a = engine.childNamed(root, HierarchyId.unit, "a.service");
    auto aFs = engine.childNamed(a, HierarchyId.file, "fs");
    assert(lowering(engine, aFs) == 10);
}

unittest // A lowered object row directly at the File root is constrained by File.
{
    auto model = slabFixture();
    // The docs row of dentry, lowered by 5.
    model.blocks[1].factors[1].columns[DimensionId.file][0] = 0;
    auto engine = new Engine(model);
    auto direct = engine.children(engine.root(), HierarchyId.file).order[0]
        .find!(child => child.step.kind == StepKind.direct);
    assert(lowering(engine, direct.front) == 5);
}

unittest // Lowered object rows leave every split an exact partition.
{
    checkRandomWalks(slabFixture(), 2, 500);
}

unittest // A block without bytes keeps its lowered rows where its own rows are.
{
    auto model = slabFixture();
    auto slab = &model.blocks[1];
    slab.totals = [0, 0];
    foreach (ref factor; slab.factors)
    {
        factor.fair[] = 0;
        factor.represented[] = 0;
    }
    auto engine = new Engine(model);
    auto root = engine.root();
    auto ram = engine.childNamed(root, HierarchyId.location, "RAM (physical)");
    auto swap = engine.childNamed(root, HierarchyId.location, "Swap (logical size)");
    assert(loweredBytes(engine.children(root, HierarchyId.file).mark) == 25);
    assert(loweredBytes(engine.children(ram, HierarchyId.file).mark) == 25);
    assert(!loweredBytes(swap) && !engine.children(swap, HierarchyId.file).mark);
    // Its rows are of two services, so a service has its cached files only.
    assert(loweredBytes(engine.childNamed(root, HierarchyId.unit, "a.service")) == 10);
    checkRandomWalks(model, 4, 500);
}

unittest // In a block with bytes, a row without them does not say where the block is.
{
    auto model = slabFixture();
    auto places = &model.blocks[1].factors[0];
    foreach (dimension; places.dimensions)
        places.columns[dimension] ~= places.columns[dimension][0];
    places.columns[DimensionId.location][$ - 1] =
        model.blocks[2].factors[0].columns[DimensionId.location][0];
    places.fair ~= 0;
    places.represented ~= 0;

    auto engine = new Engine(model);
    auto ram = engine.childNamed(engine.root(), HierarchyId.location, "RAM (physical)");
    auto fs = engine.childNamed(ram, HierarchyId.file, "fs");
    // Lowered to nothing, and still said of its folder.
    assert(lowering(engine, engine.childNamed(fs, HierarchyId.file, "empty")) == 3);
}

/// A manual driver can pass a loaded model directly.
void checkRandomWalks(const Model model, uint seed = 0xC0FFEE, size_t walks = 2_000,
    HierarchyId colour = HierarchyId.type)
{
    auto random = Mt19937(seed);
    auto engine = new Engine(model, colour);
    auto replay = new Engine(model, colour);

    void checkReplay(Node node)
    {
        auto resolved = replay.resolve(node.key);
        assert(resolved.key == node.key, "Replay stopped early: " ~ node.key);
        assert(resolved.bytes == node.bytes, "Replayed bytes changed: " ~ node.key);
        foreach (accounting; [Accounting.fair, Accounting.represented])
            assert(replay.composition(resolved, accounting) == engine.composition(node, accounting),
                "Replayed composition changed: " ~ node.key);
        assert(resolved.places == node.places, "Replayed places changed: " ~ node.key);
    }

    checkReplay(engine.root());
    foreach (_; 0 .. walks)
    {
        auto node = engine.root();
        foreach (depth; 0 .. 8)
        {
            auto first = uniform(0, hierarchyCount, random);
            Node next;
            foreach (offset; 0 .. hierarchyCount)
            {
                auto hierarchy = cast(HierarchyId) ((first + offset) % hierarchyCount);
                auto list = engine.children(node, hierarchy);
                if (engine.exhausted(node, hierarchy) || node.bytes == Bytes.init)
                {
                    foreach (order; list.order)
                        assert(order.length == 0);
                    continue;
                }
                checkPartition(engine, node, list.order);
                auto account = uniform(0, 2, random);
                auto order = list.order[account];
                next = order[uniform(0, order.length, random)];
                break;
            }
            if (next is null)
                break;
            checkReplay(next);
            node = next;
        }
    }
}

private void checkPartition(Engine engine, Node parent, Node[][2] order)
{
    foreach (account, children; order)
    {
        long bytes;
        foreach (child; children)
        {
            bytes += child.bytes[account];
            assert(engine.composition(child, cast(Accounting) account)[].sum == child.bytes[account],
                "Composition did not account for every byte: " ~ child.key);
            assert(child.places[account][].sum == child.bytes[account],
                "Places did not account for every byte: " ~ child.key);
        }
        assert(bytes == parent.bytes[account], "Children failed to partition bytes: " ~ parent.key);
    }

    long[slotCount][2] composition;
    bool sameClaims = true;
    foreach (child; order[Accounting.fair])
    {
        foreach (i, ref part; child.parts)
            if (part.bytes != Bytes.init)
            {
                auto original = &parent.parts[i];
                sameClaims &= part.claimed == original.claimed &&
                    (!part.claimed || part.factor == original.factor);
            }
        foreach (account, ref slots; composition)
            foreach (slot, ref bytes; slots)
                bytes += engine.composition(child, cast(Accounting) account)[slot];
    }
    if (sameClaims)
        foreach (account, ref slots; composition)
            assert(slots == engine.composition(parent, cast(Accounting) account),
                "Composition changed without a claim change: " ~ parent.key);
}

version (unittest)
{
    import ncmu.model.build : ModelBuilder;
    import ncmu.model.json : parseModel;
    import ncmu.model.model : Block, Factor;
    import std.file : readText;
    import std.random : randomShuffle;

    private Model fixture()
    {
        return parseModel(readText("tests/fixtures/model.json"));
    }

    private Model syntheticModel()
    {
        // Reuse the fixture's hierarchy and PID metadata with independent fact rows.
        auto model = fixture();
        model.blocks = null;
        Mt19937 random = Mt19937(0x5EED);
        DimensionId[dimensionCount] dimensions = [DimensionId.type, DimensionId.location,
            DimensionId.unit, DimensionId.process, DimensionId.file, DimensionId.state];
        uint[][dimensionCount] values = [[2u, 3u, 5u], [model.ram, model.ram, model.ram],
            [1u, 2u, 4u], [0u, 1u, 2u], [1u, 2u, 5u], [1u, 2u, 3u]];

        foreach (_; 0 .. 3)
        {
            Block block;
            block.source = "Synthetic";
            long[] fair = [0, uniform(1L, 100L, random), uniform(1L, 100L, random)];
            long[] represented = [uniform(1L, 100L, random), 0, uniform(1L, 100L, random)];
            foreach (row; 0 .. fair.length)
            {
                block.totals[0] += fair[row];
                block.totals[1] += represented[row];
            }
            randomShuffle(dimensions[], random);
            foreach (i; 0 .. 3)
            {
                Factor factor;
                factor.dimensions = dimensions[2 * i .. 2 * i + 2].dup;
                foreach (dim; factor.dimensions)
                {
                    block.owner[dim] = cast(uint) i;
                    factor.columns[dim] = values[dim].dup;
                    randomShuffle(factor.columns[dim], random);
                }
                factor.fair = fair.dup;
                factor.represented = represented.dup;
                // Keep the fair and represented zeroes on distinct rows.
                auto zero = uniform(0, fair.length, random);
                if (zero != 0)
                {
                    import std.algorithm.mutation : swap;

                    swap(factor.fair[0], factor.fair[zero]);
                    swap(factor.represented[0], factor.represented[zero]);
                }
                block.factors ~= factor;
            }
            model.blocks ~= block;
        }
        return model;
    }

    private Node namedChild(Engine engine, Node node, HierarchyId hierarchy, string name)
    {
        auto children = engine.children(node, hierarchy).order[Accounting.fair];
        auto match = children.find!(child => child.name == name);
        assert(!match.empty, "Missing child " ~ name ~ " under " ~ node.name);
        return match.front;
    }

    private void assertExhausted(Engine engine, Node node, HierarchyId hierarchy)
    {
        assert(engine.exhausted(node, hierarchy));
        foreach (order; engine.children(node, hierarchy).order)
            assert(order.length == 0);
    }
}

unittest // Both accountings partition and keys replay through the fixture.
{
    checkRandomWalks(fixture());
}

unittest // Independent factors and rows in only one accounting also partition.
{
    checkRandomWalks(syntheticModel(), 0xFAC7, 2_000, HierarchyId.unit);
}

unittest // Unit claims the cache factor and File reports its unknown attribution.
{
    auto engine = new Engine(fixture());
    auto cached = namedChild(engine, engine.root(), HierarchyId.type, "Cached files");
    auto unit = namedChild(engine, cached, HierarchyId.unit, "user.slice");
    auto unknown = namedChild(engine, unit, HierarchyId.file, "<not attributed>");
    assert(unknown.role == Role.remainder);
    assert(unknown.bytes == [2000, 2100]);
    assertExhausted(engine, unknown, HierarchyId.file);
}

unittest // An undiscriminating Type split leaves cache mass available to Unit.
{
    auto engine = new Engine(fixture());
    auto cached = namedChild(engine, engine.root(), HierarchyId.type, "Cached files");
    auto data = namedChild(engine, cached, HierarchyId.type, "File data");
    auto unit = namedChild(engine, data, HierarchyId.unit, "system.slice");
    assert(unit.bytes == [1500, 1500]);
}

unittest // Splitting the Type hierarchy stops after a leaf.
{
    auto engine = new Engine(fixture());
    auto cached = namedChild(engine, engine.root(), HierarchyId.type, "Cached files");
    auto data = namedChild(engine, cached, HierarchyId.type, "File data");
    assertExhausted(engine, data, HierarchyId.type);
}

unittest // A PID pinned by Program also exhausts Process.
{
    auto engine = new Engine(fixture());
    // The single-PID program group already pins the shared PID value.
    auto shell = namedChild(engine, engine.root(), HierarchyId.program, "shell ×1");
    assert(engine.pid(shell) == 10);
    assertExhausted(engine, shell, HierarchyId.process);
}

unittest // The root splits into RAM and Swap, and RAM pins Location.
{
    auto engine = new Engine(fixture());
    auto ram = namedChild(engine, engine.root(), HierarchyId.location, "RAM (physical)");
    auto swap = namedChild(engine, engine.root(), HierarchyId.location, "Swap (logical size)");
    assertExhausted(engine, ram, HierarchyId.location);
    assert(engine.root().places[Accounting.fair] == [ram.bytes[0], swap.bytes[0], 0]);
    assert(ram.places[Accounting.fair] == [ram.bytes[0], 0, 0]);
    assert(swap.places[Accounting.fair] == [0, swap.bytes[0], 0]);
    auto user = namedChild(engine, engine.root(), HierarchyId.unit, "user.slice");
    assert(user.places[Accounting.fair][Place.ram] > 0);
    assert(user.places[Accounting.fair][Place.swap] == 300 && swap.bytes[0] == 800);
}

unittest // A node holding only its own bytes has no level of its own in that dimension.
{
    auto engine = new Engine(fixture());
    // user.slice has a child unit, but none of its cached bytes are in it.
    auto user = namedChild(engine, engine.root(), HierarchyId.unit, "user.slice");
    assert(!engine.exhausted(user, HierarchyId.unit));
    auto cached = namedChild(engine, engine.root(), HierarchyId.type, "Cached files");
    auto cachedUser = namedChild(engine, cached, HierarchyId.unit, "user.slice");
    assertExhausted(engine, cachedUser, HierarchyId.unit);
    // The same for a process whose children hold none of the heap.
    auto memory = namedChild(engine, engine.root(), HierarchyId.type, "Process memory (anonymous)");
    auto heap = namedChild(engine, memory, HierarchyId.type, "heap");
    auto shell = namedChild(engine, heap, HierarchyId.process, "shell (10)");
    assertExhausted(engine, shell, HierarchyId.process);
}

unittest // A directory holding only its own File bytes is a leaf.
{
    auto model = fixture();
    auto file = &model.hierarchies[HierarchyId.file];
    auto directory = cast(uint) file.names.countUntil("documents");
    foreach (ref value; model.blocks[0].factors[0].columns[DimensionId.file])
        if (file.parents[value] == directory)
            value = directory;

    auto engine = new Engine(model);
    auto mount = namedChild(engine, engine.root(), HierarchyId.file, "/");
    assertExhausted(engine, namedChild(engine, mount, HierarchyId.file, "documents"), HierarchyId.file);
}

unittest // The direct child uses the hierarchy's configured display label.
{
    auto model = fixture();
    enum label = "Bytes owned by this process";
    model.hierarchies[HierarchyId.process].directLabel = label;
    auto engine = new Engine(model);
    auto shell = namedChild(engine, engine.root(), HierarchyId.process, "shell (10)");
    auto direct = namedChild(engine, shell, HierarchyId.process, label);
    assert(direct.step.kind == StepKind.direct);
    assertExhausted(engine, direct, HierarchyId.process);
}

unittest // A direct File child and a captured subdirectory may share a label.
{
    auto model = fixture();
    auto file = &model.hierarchies[HierarchyId.file];
    auto mount = cast(uint) file.names.countUntil("/");
    auto directory = cast(uint) file.names.countUntil("documents");
    file.directLabel = "documents";
    auto measured = &model.blocks[0].factors[0];
    foreach (ref value; measured.columns[DimensionId.file])
        if (file.parents[value] == directory)
        {
            value = mount;
            break;
        }

    auto engine = new Engine(model);
    auto root = namedChild(engine, engine.root(), HierarchyId.file, "/");
    assertCollidingChildren(engine, root, HierarchyId.file, "documents", StepKind.direct);
}

unittest // An unresolved split and a captured Swap placement may share a label.
{
    auto model = fixture();
    auto location = &model.hierarchies[HierarchyId.location];
    auto device = cast(uint) location.names.countUntil("On swap device");
    auto unresolved = cast(uint) location.names.length;
    location.parents ~= location.parents[device];
    location.names ~= "<not attributed>";
    location.roles ~= Role.remainder;
    location.prunedCounts ~= 0;
    location.prepare();

    auto measured = &model.blocks[0].factors[0];
    foreach (ref value; measured.columns[DimensionId.location])
        if (value == device)
            value = unresolved;

    auto unit = &model.hierarchies[HierarchyId.unit];
    auto user = cast(uint) unit.names.countUntil("user.slice");
    auto system = cast(uint) unit.names.countUntil("system.slice");
    Block block;
    block.totals = [3, 3];
    Factor charge, placement;
    foreach (dim; measured.dimensions)
    {
        if (dim == DimensionId.location)
            continue;
        charge.dimensions ~= dim;
        charge.columns[dim] = dim == DimensionId.unit
            ? [user, system] : [measured.columns[dim][0], measured.columns[dim][0]];
    }
    charge.fair = charge.represented = [1L, 2L];
    placement.dimensions = [DimensionId.location];
    placement.columns[DimensionId.location] = [device, unresolved];
    placement.fair = placement.represented = [1L, 2L];
    block.owner[DimensionId.location] = 1;
    block.factors = [charge, placement];
    model.blocks ~= block;

    auto engine = new Engine(model);
    auto charged = namedChild(engine, engine.root(), HierarchyId.unit, "user.slice");
    auto swap = namedChild(engine, charged, HierarchyId.location, "Swap (logical size)");
    assertCollidingChildren(engine, swap, HierarchyId.location, "<not attributed>", StepKind.unknown);
    foreach (placed; engine.children(swap, HierarchyId.location).order[Accounting.fair])
    {
        assertExhausted(engine, placed, HierarchyId.location);
        // Both PID hierarchies remain available after an unrelated Location constraint.
        foreach (hierarchy; pidHierarchies)
            assert(!engine.exhausted(placed, hierarchy));
    }
}

version (unittest)
{
    private void assertCollidingChildren(Engine engine, Node parent, HierarchyId hierarchy,
        string label, StepKind generatedKind)
    {
        Node captured, generated;
        auto replay = new Engine(engine.model);
        foreach (child; engine.children(parent, hierarchy).order[Accounting.fair])
        {
            if (child.name != label)
                continue;
            auto resolved = replay.resolve(child.key);
            assert(resolved.key == child.key && resolved.step == child.step);
            assert(resolved.bytes == child.bytes);
            if (child.step.kind == StepKind.value)
                captured = child;
            else if (child.step.kind == generatedKind)
                generated = child;
        }
        assert(captured !is null && generated !is null);
        assert(captured.key != generated.key);
    }
}

unittest // An empty Unit domain exhausts the hierarchy at a zero-total root.
{
    import std.json : parseJSON;

    auto input = parseJSON(readText("tests/fixtures/model.json"));
    input["blocks"] = parseJSON("[]");
    input["dimensions"].array[2]["hierarchies"].array[0]["leaf"] = parseJSON("[]");
    auto model = parseModel(input.toString());
    auto engine = new Engine(model);
    assert(engine.root().bytes == Bytes.init);
    assertExhausted(engine, engine.root(), HierarchyId.unit);
}

unittest // Swap splits into its placements, each with one legal column value.
{
    auto engine = new Engine(fixture());
    auto swap = namedChild(engine, engine.root(), HierarchyId.location, "Swap (logical size)");
    assert(swap.bytes == [800, 800]);
    auto device = namedChild(engine, swap, HierarchyId.location, "On swap device");
    assert(device.bytes == [300, 300]);
    assertExhausted(engine, device, HierarchyId.location);
}

unittest // A root whose only legal location is RAM cannot split by Location.
{
    auto model = syntheticModel();
    auto location = &model.hierarchies[HierarchyId.location];
    auto end = model.ram + 1;
    location.parents.length = end;
    location.names.length = end;
    location.roles.length = end;
    location.prunedCounts.length = end;
    location.prepare();
    auto engine = new Engine(model);
    assert(engine.root().bytes[0] > 0 && engine.root().bytes[1] > 0);
    assertExhausted(engine, engine.root(), HierarchyId.location);
}

unittest // Two broad PID constraints can intersect in exactly one column value.
{
    auto model = fixture();
    auto process = &model.hierarchies[HierarchyId.process];
    process.parents = [uint.max, 0, 0, 2];
    process.names = ["", "<Process pruned>", "shell (10)", "<Other pruned>"];
    process.roles = [Role.ordinary, Role.pruned, Role.ordinary, Role.pruned];
    process.prunedCounts = [0, 2, 0, 2];
    process.leaf = [1, 1, 3, 3];
    process.prepare();
    auto program = &model.hierarchies[HierarchyId.program];
    program.parents = [uint.max, 0, 1, 0, 3];
    program.names = ["", "Program Y", "<Y pruned>", "Program Z", "<Z pruned>"];
    program.roles = [Role.ordinary, Role.ordinary, Role.pruned, Role.ordinary, Role.pruned];
    program.prunedCounts = [0, 0, 2, 0, 2];
    program.leaf = [2, 4, 2, 4];
    program.prepare();
    model.pidValues = [0, 0, 0, 0];

    auto factor = model.blocks[0].factors[0];
    foreach (dim; factor.dimensions)
        factor.columns[dim] = dim == DimensionId.process ? [0u, 1u, 2u, 3u]
            : [factor.columns[dim][0], factor.columns[dim][0],
                factor.columns[dim][0], factor.columns[dim][0]];
    factor.fair = factor.represented = [1, 2, 3, 4];
    model.blocks = [Block("PID intersection", [10, 10], [factor])];

    auto engine = new Engine(model);
    auto bucket = namedChild(engine, engine.root(), HierarchyId.process, "<Process pruned>");
    auto programY = namedChild(engine, bucket, HierarchyId.program, "Program Y");
    assert(bucket.bytes == [3, 3]);
    assert(programY.bytes == [1, 1]);
    assertExhausted(engine, programY, HierarchyId.program);
    assertExhausted(engine, programY, HierarchyId.process);
    assert(engine.pid(programY) == 0);
    assert(!engine.exhausted(bucket, HierarchyId.program));
    auto firstProgram = namedChild(engine, engine.root(), HierarchyId.program, "Program Y");
    assert(firstProgram.bytes == [4, 4]);
    assert(!engine.exhausted(firstProgram, HierarchyId.process));
    auto secondBucket = namedChild(engine, firstProgram, HierarchyId.process, "<Process pruned>");
    assert(secondBucket.role == Role.pruned && secondBucket.bytes == [1, 1]);
    assertExhausted(engine, secondBucket, HierarchyId.process);
    assertExhausted(engine, secondBucket, HierarchyId.program);
}

unittest // A named Type palette entry overrides an inherited remainder colour.
{
    import ncmu.model.palette : Slot;

    auto model = fixture();
    auto type = &model.hierarchies[HierarchyId.type];
    type.parents = [uint.max, 0, 1, 2];
    type.names = ["", "Remainder parent", "Kernel", "Nested kernel detail"];
    type.roles = [Role.ordinary, Role.remainder, Role.ordinary, Role.ordinary];
    type.prunedCounts = [0, 0, 0, 0];
    type.prepare();

    auto factor = model.blocks[0].factors[0];
    foreach (dim; factor.dimensions)
        factor.columns[dim] = dim == DimensionId.type ? [1u, 2u, 3u]
            : [factor.columns[dim][0], factor.columns[dim][0], factor.columns[dim][0]];
    factor.fair = [1, 2, 4];
    factor.represented = [3, 5, 6];
    model.blocks = [Block("Palette inheritance", [7, 14], [factor])];

    auto engine = new Engine(model);
    auto kernel = engine.palette.byNode[2];
    auto root = engine.root();
    assert(engine.composition(root, Accounting.fair)[kernel] == 6);
    assert(engine.composition(root, Accounting.represented)[kernel] == 11);
    assert(engine.composition(root, Accounting.fair)[Slot.unknown] == 1);
    assert(engine.composition(root, Accounting.represented)[Slot.unknown] == 3);
}

version (unittest)
{
    private enum pidHierarchies = [HierarchyId.process, HierarchyId.program];
}

unittest // An unresolved split exhausts both PID hierarchies in either order.
{
    auto model = fixture();
    auto process = &model.hierarchies[HierarchyId.process];
    auto editor = cast(uint) process.names.countUntil("editor (11)");
    process.parents[editor] = 0;
    process.prepare();

    auto user = cast(uint) model.hierarchies[HierarchyId.unit].names.countUntil("user.slice");
    auto system = cast(uint) model.hierarchies[HierarchyId.unit].names.countUntil("system.slice");
    Factor charge, pids;
    charge.dimensions = [DimensionId.type, DimensionId.location, DimensionId.unit,
        DimensionId.file, DimensionId.state];
    foreach (dim; charge.dimensions)
        charge.columns[dim] = [0, 0];
    charge.columns[DimensionId.location] = [model.ram, model.ram];
    charge.columns[DimensionId.unit] = [user, system];
    charge.fair = [7, 4];
    charge.represented = [8, 5];
    pids.dimensions = [DimensionId.process];
    foreach (pid; [10, 11])
        pids.columns[DimensionId.process] ~= cast(uint) model.pidValues.countUntil(pid);
    pids.fair = [2, 9];
    pids.represented = [7, 6];
    Block independent = Block("Independent unit and PID distributions", [11, 13], [charge, pids]);
    independent.owner[DimensionId.process] = 1;
    model.blocks = [independent];

    auto engine = new Engine(model);
    auto charged = namedChild(engine, engine.root(), HierarchyId.unit, "user.slice");
    foreach (first; pidHierarchies)
    {
        auto unknown = namedChild(engine, charged, first, "<not attributed>");
        assert(unknown.step.kind == StepKind.unknown);
        assert(unknown.bytes == [7, 8]);
        assert(engine.pid(unknown) == 0);
        foreach (hierarchy; pidHierarchies)
            assertExhausted(engine, unknown, hierarchy);
    }
}

unittest // Unclaimed and captured internal PID nodes stay open, and exact or captured single values close both hierarchies.
{
    auto model = fixture();
    auto process = &model.hierarchies[HierarchyId.process];
    auto program = &model.hierarchies[HierarchyId.program];
    // Give both hierarchies an internal node with its own value and a child value.
    program.parents = process.parents;
    program.names = process.names;
    program.roles = process.roles;
    program.prunedCounts = process.prunedCounts;
    program.leaf = process.leaf;
    program.prepare();

    auto factor = model.blocks[0].factors[0];
    foreach (dim; factor.dimensions)
        factor.columns[dim] = [0, 0];
    factor.columns[DimensionId.location] = [model.ram, model.ram];
    foreach (row, pid; [10, 11])
        factor.columns[DimensionId.process][row] = cast(uint) model.pidValues.countUntil(pid);
    factor.fair = [1, 2];
    factor.represented = [3, 5];
    model.blocks = [Block("Internal PID", [3, 8], [factor])];

    auto engine = new Engine(model);
    foreach (i, first; pidHierarchies)
    {
        auto alternate = pidHierarchies[1 - i];
        auto shell = namedChild(engine, engine.root(), first, "shell (10)");
        assert(shell.step.kind == StepKind.value && !shell.parts[0].claimed);
        assert(engine.pid(shell) == 0);
        assert(!engine.exhausted(shell, first) && !engine.exhausted(shell, alternate));

        auto otherShell = namedChild(engine, shell, alternate, "shell (10)");
        assert(!otherShell.parts[0].claimed && otherShell.bytes == [3, 8]);
        auto direct = namedChild(engine, otherShell, first, model.hierarchies[first].directLabel);
        assert(direct.step.kind == StepKind.direct && engine.pid(direct) == 10);
        auto captured = namedChild(engine, otherShell, first, "editor (11)");
        assert(captured.step.kind == StepKind.value && engine.pid(captured) == 11);
        foreach (hierarchy; pidHierarchies)
        {
            assertExhausted(engine, direct, hierarchy);
            assertExhausted(engine, captured, hierarchy);
        }
    }
}

version (unittest)
{
    private struct ProgramGroup
    {
        string name;
        string program;
        ulong pid;
        bool pruned;
    }

    private Model programModel(ProgramGroup[] groups)
    {
        import ncmu.model.build_test : emptyBuilder;
        import ncmu.model.model : Process;
        import std.conv : to;

        auto builder = emptyBuilder();
        auto ram = builder.internNode(HierarchyId.location, 0, "RAM");
        foreach (group; groups)
        {
            auto program = builder.internNode(HierarchyId.program, 0, group.name);
            uint process;
            if (group.pruned)
            {
                if (group.pid != 0)
                    builder.addProcess(group.pid, Process(group.program));
                process = builder.internNode(HierarchyId.process, 0, "<smaller>", Role.pruned, 2);
                program = builder.internNode(HierarchyId.program, program, "<smaller>", Role.pruned, 2);
            }
            else
            {
                auto name = group.program ~ " (" ~ group.pid.to!string ~ ")";
                builder.addProcess(group.pid, Process(group.program));
                process = builder.internNode(HierarchyId.process, 0, name);
                program = builder.internNode(HierarchyId.program, program, name);
            }
            builder.addLeafValue(HierarchyId.process, process);
            builder.addLeafValue(HierarchyId.program, program);
        }
        // A literal internal sibling can share the normalized group's name.
        builder.addProcess(99, Process("literal"));
        auto process = builder.internNode(HierarchyId.process, 0, "literal (99)");
        auto parent = builder.internNode(HierarchyId.program, 0, "a");
        auto program = builder.internNode(HierarchyId.program, parent, "literal (99)");
        auto literal = builder.addLeafValue(HierarchyId.process, process);
        builder.addLeafValue(HierarchyId.program, program);

        auto count = cast(long) groups.length + 1;
        auto block = builder.addBlock("Programs", [count, count]);
        auto factor = builder.addFactor(block, [DimensionId.type, DimensionId.location,
            DimensionId.unit, DimensionId.process, DimensionId.file, DimensionId.state]);
        foreach (value; 0 .. literal + 1)
            builder.addRow(block, factor, [0, ram, 0, value, 0, 0], [1, 1]);
        return builder.finish();
    }

    private Node programRow(Engine engine, string name)
    {
        return namedChild(engine, engine.root(), HierarchyId.program, name);
    }

    private string programKey(Engine engine, string name)
    {
        auto row = programRow(engine, name);
        assert(engine.resolve(row.key) is row);
        return row.key;
    }
}

unittest // Program identity strips only the final count and leaves a literal sibling distinct.
{
    auto before = new Engine(programModel([ProgramGroup("a ×2", "a", 10),
        ProgramGroup("a ×2 ×3", "a ×2", 20)]));
    auto after = new Engine(programModel([ProgramGroup("a ×2 ×7", "a ×2", 20),
        ProgramGroup("a ×5", "a", 10)]));
    auto plain = before.programKey("a ×2");
    auto counted = before.programKey("a ×2 ×3");
    auto literal = before.programKey("a");
    assert(plain != counted && plain != literal && counted != literal);
    assert(after.resolve(plain) is after.programRow("a ×5"));
    assert(after.resolve(counted) is after.programRow("a ×2 ×7"));
    assert(after.resolve(literal) is after.programRow("a"));
}

unittest // Normalization collisions preserve both full names regardless of node numbering.
{
    auto a = ProgramGroup("a ×2", "a", 10);
    auto b = ProgramGroup("a ×3", "a", 20);
    auto before = new Engine(programModel([a, b]));
    auto after = new Engine(programModel([b, a]));
    foreach (group; [a, b])
    {
        assert(before.programRow(group.name).step.node != after.programRow(group.name).step.node);
        assert(after.resolve(before.programKey(group.name)) is after.programRow(group.name));
    }
    assert(before.programKey(a.name) != before.programKey(b.name));

    auto renamed = new Engine(programModel([a, ProgramGroup("a ×4", "a", 20)]));
    assert(renamed.resolve(before.programKey(a.name)) is renamed.programRow(a.name));
    assert(renamed.resolve(before.programKey(b.name)) is renamed.root());
}

unittest // An all-pruned group with a known program keeps the identified group's key.
{
    import ncmu.view.state : Navigate, ViewState;
    import std.algorithm : countUntil;

    auto other = ProgramGroup("editor ×1", "editor", 20);
    auto view = ViewState(programModel([ProgramGroup("a ×1", "a", 10), other]));
    enum height = 16;
    enum width = 43;
    assert(view.split(view.root(), HierarchyId.program, height));
    auto rows = view.arrange(height, width);
    auto position = rows.countUntil!(row => row.name == "a ×1");
    assert(position > 0);
    foreach (_; 0 .. position)
        view.navigate(Navigate.down, rows, height);
    auto before = rows[view.selected].node;
    assert(view.navigate(Navigate.enter, rows, height));
    assert(view.root() is before);

    view.rebind(Engine.prepareBrowser(programModel([other, ProgramGroup("a ×8", "a", 10, true)])));
    rows = view.arrange(height, width);
    assert(view.root().key == before.key && view.root().step.node != before.step.node);
    assert(view.root().name == "a ×8" && rows[view.selected].node is view.root());
    assert(view.navigate(Navigate.back, rows, height));
    rows = view.arrange(height, width);
    assert(view.atTop && rows[view.selected].name == "a ×8");
}

unittest // Count-like internal names stay literal when PID evidence does not establish a group.
{
    foreach (entry; [
        [ProgramGroup("a ×2", "a", 10), ProgramGroup("a ×2", "other", 20)],
        [ProgramGroup("a ×2", "", 0, true)],
    ])
    {
        auto before = new Engine(programModel(entry));
        auto oldKey = before.programKey("a ×2");
        foreach (ref group; entry)
            group.name = "a ×3";
        auto after = new Engine(programModel(entry));
        assert(after.programKey("a ×3") != oldKey);
        assert(after.resolve(oldKey) is after.root());
    }
}

version (unittest)
{
    private struct FileRow
    {
        string name;
        ulong pruned;
    }

    private Model fileKeyModel(FileRow[] files)
    {
        import ncmu.model.build_test : emptyBuilder;

        auto builder = emptyBuilder();
        auto ram = builder.internNode(HierarchyId.location, 0, "RAM");
        foreach (hierarchy; [HierarchyId.process, HierarchyId.program])
            builder.addLeafValue(hierarchy, builder.internNode(hierarchy, 0, "<none>", Role.outside));
        auto count = cast(long) files.length;
        auto block = builder.addBlock("Files", [count, count]);
        auto factor = builder.addFactor(block, [DimensionId.type, DimensionId.location,
            DimensionId.unit, DimensionId.process, DimensionId.file, DimensionId.state]);
        foreach (file; files)
        {
            auto node = builder.internNode(HierarchyId.file, 0, file.name,
                file.pruned ? Role.pruned : Role.ordinary, file.pruned);
            builder.addRow(block, factor, [0, ram, 0, 0, node, 0], [1, 1]);
        }
        return builder.finish();
    }
}

unittest // Raw separator, control and invalid bytes replay distinctly from their escaped spellings.
{
    auto files = [
        FileRow("a\x1f" ~ "b"), FileRow("a%1Fb"), FileRow("a\x01" ~ "b"), FileRow("a%01b"),
        FileRow("bad\xFF"), FileRow("bad%FF"),
    ];
    auto engine = new Engine(fileKeyModel(files));
    auto replay = new Engine(fileKeyModel([files[5], files[4], files[3], files[2], files[1], files[0]]));
    bool[string] keys;
    foreach (file; files)
    {
        auto row = namedChild(engine, engine.root(), HierarchyId.file, file.name);
        assert(row.key[1 .. $].countUntil('\x1f') == -1);
        assert(row.key !in keys);
        keys[row.key] = true;
        assert(replay.resolve(row.key) is namedChild(replay, replay.root(), HierarchyId.file, file.name));
    }
}

unittest // Ordinary files resembling counted rows keep their names while a pruned count changes.
{
    auto before = new Engine(fileKeyModel([FileRow("<2 smaller files>", 2),
        FileRow("<3 smaller files>"), FileRow("a ×2")]));
    auto after = new Engine(fileKeyModel([FileRow("a ×2"), FileRow("<3 smaller files>", 3),
        FileRow("<2 smaller files>")]));
    auto oldPruned = namedChild(before, before.root(), HierarchyId.file, "<2 smaller files>");
    auto oldLiteral = namedChild(before, before.root(), HierarchyId.file, "<3 smaller files>");
    auto newPruned = namedChild(after, after.root(), HierarchyId.file, "<3 smaller files>");
    auto newLiteral = namedChild(after, after.root(), HierarchyId.file, "<2 smaller files>");
    assert(after.resolve(oldPruned.key) is newPruned);
    assert(oldLiteral.key != newPruned.key && oldPruned.key != newLiteral.key);
    assert(after.resolve(oldLiteral.key) is after.root());
    auto ordinary = namedChild(before, before.root(), HierarchyId.file, "a ×2");
    assert(after.resolve(ordinary.key) is namedChild(after, after.root(), HierarchyId.file, "a ×2"));
}

unittest // All pruned siblings in a normalization collision keep their full names.
{
    auto first = FileRow("<2 smaller files>", 2);
    auto second = FileRow("<3 smaller files>", 3);
    auto third = FileRow("<4 smaller files>", 4);
    auto before = new Engine(fileKeyModel([first, second, third]));
    auto after = new Engine(fileKeyModel([third, first, second]));
    foreach (file; [first, second, third])
    {
        auto old = namedChild(before, before.root(), HierarchyId.file, file.name);
        auto moved = namedChild(after, after.root(), HierarchyId.file, file.name);
        assert(old.step.node != moved.step.node);
        assert(after.resolve(old.key) is moved);
    }

    auto renamed = new Engine(fileKeyModel([first, FileRow("<5 smaller files>", 5), third]));
    auto vanished = namedChild(before, before.root(), HierarchyId.file, second.name);
    assert(renamed.resolve(vanished.key) is renamed.root());
}
