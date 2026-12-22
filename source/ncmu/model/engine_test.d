module ncmu.model.engine_test;

import ncmu.model.engine : Engine, Node, StepKind;
import ncmu.model.model : Accounting, Bytes, DimensionId, HierarchyId, Model, Role,
    dimensionCount, hierarchyCount;
import ncmu.model.palette : slotCount;
import ncmu.model.model : Place;
import std.algorithm.iteration : sum;
import std.algorithm.searching : canFind, countUntil, find;
import std.algorithm.iteration : map;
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
    assert(!engine.sizedByFileList(cache));
    assert(engine.sizedByFileList(engine.childNamed(cache, HierarchyId.type, "File data")));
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
    assert(!engine.sizedByFileList(dirty));
    assert(loweredBytes(engine.children(dirty, HierarchyId.file).mark) == 5);
    auto mount = engine.childNamed(root, HierarchyId.file, "/");
    assert(loweredBytes(engine.children(mount, HierarchyId.file).mark) == 35);
    auto documents = engine.childNamed(mount, HierarchyId.file, "documents");
    assert(loweredBytes(engine.children(documents, HierarchyId.file).mark) == 30);
    assert(engine.sizedByFileList(documents));
    auto archive = engine.childNamed(root, HierarchyId.file, "/mnt");
    assert(engine.children(archive, HierarchyId.file).mark is null);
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
        assert(resolved.comp == node.comp, "Replayed composition changed: " ~ node.key);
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
                checkPartition(node, list.order);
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

private void checkPartition(Node parent, Node[][2] order)
{
    foreach (account, children; order)
    {
        long bytes;
        foreach (child; children)
        {
            bytes += child.bytes[account];
            assert(child.comp[account][].sum == child.bytes[account],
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
                bytes += child.comp[account][slot];
    }
    if (sameClaims)
        assert(composition == parent.comp, "Composition changed without a claim change: " ~ parent.key);
}

version (unittest)
{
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
    assert(root.comp[Accounting.fair][kernel] == 6);
    assert(root.comp[Accounting.represented][kernel] == 11);
    assert(root.comp[Accounting.fair][Slot.unknown] == 1);
    assert(root.comp[Accounting.represented][Slot.unknown] == 3);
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
