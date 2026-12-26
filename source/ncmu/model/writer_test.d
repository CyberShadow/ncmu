module ncmu.model.writer_test;

unittest // Round-trip the schema v3 fixture, including optional model data.
{
    import std.algorithm : canFind;
    import std.file : readText, remove, tempDir;
    import std.path : buildPath;
    import std.stdio : File;
    import std.uuid : randomUUID;

    import ncmu.model.json : loadModel, parseModel;
    import ncmu.model.model : HierarchyId;
    import ncmu.model.writer : writeModel;

    auto expected = parseModel(readText("tests/fixtures/model.json"));
    assert(expected.hierarchies[HierarchyId.file].names.canFind("bad\xFF"));

    // The fixture has neither notes nor a reduced column.
    expected.hierarchies[HierarchyId.file].notes[0] = "100% of cache";
    auto factor = &expected.blocks[0].factors[0];
    factor.reduced = new long[factor.fair.length];
    factor.reduced[0] = 7;

    auto path = buildPath(tempDir(), randomUUID().toString() ~ ".json.gz");
    auto file = File(path, "wb");
    scope (exit) remove(path);
    writeModel(expected, file);
    assert(!file.isOpen);

    auto actual = loadModel(path);
    assert(actual.capturedAt == expected.capturedAt);
    assert(actual.provenance == expected.provenance);
    assert(actual.dimensions[] == expected.dimensions[]);
    assert(actual.hierarchies[] == expected.hierarchies[]);
    assert(actual.blocks == expected.blocks);
    assert(actual.processes == expected.processes);
    assert(actual.pidValues == expected.pidValues);
    assert(actual.ram == expected.ram);
}

unittest // Lowered rows of type and file survive a round trip, in either order.
{
    import std.algorithm : reverse;
    import std.file : readText, remove, tempDir;
    import std.path : buildPath;
    import std.stdio : File;
    import std.uuid : randomUUID;

    import ncmu.model.json : loadModel, parseModel;
    import ncmu.model.model : DimensionId;
    import ncmu.model.writer : writeModel;

    foreach (backwards; [false, true])
    {
        auto expected = parseModel(readText("tests/fixtures/model.json"));
        auto factor = &expected.blocks[1].factors[1];
        assert(factor.dimensions == [DimensionId.type, DimensionId.file]);
        if (backwards)
            factor.dimensions.reverse();
        factor.reduced = new long[factor.fair.length];
        factor.reduced[0] = 7;

        auto path = buildPath(tempDir(), randomUUID().toString() ~ ".json.gz");
        auto file = File(path, "wb");
        scope (exit) remove(path);
        writeModel(expected, file);
        assert(loadModel(path).blocks == expected.blocks);
    }
}

unittest // Report an output error, even if stdio buffers the entire gzip member.
{
    import std.exception : assertThrown, ErrnoException;
    import std.file : readText;
    import std.stdio : File;

    import ncmu.model.json : parseModel;
    import ncmu.model.writer : writeModel;

    auto model = parseModel(readText("tests/fixtures/model.json"));
    auto file = File("/dev/full", "wb");
    assertThrown!ErrnoException(writeModel(model, file));
}
