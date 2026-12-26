module ncmu.model.loader_test;

version (unittest)
{
    import std.file : readText;
    import std.json : JSONType, JSONValue, parseJSON;
    import std.string : startsWith;

    import ncmu.model.json : loadModel, parseModel;
    import ncmu.model.model : Model, HierarchyId;

    private enum fixturePath = "tests/fixtures/model.json";

    private JSONValue fixture()
    {
        return parseJSON(readText(fixturePath));
    }

    JSONValue fixtureWithReducedTotal(long secondAmount)
    {
        auto document = fixture();
        foreach (block, factorIndex; [0, 1])
        {
            auto factor = &document["blocks"].array[block]["factors"].array[factorIndex];
            auto reduced = new long[(*factor)["fair"].array.length];
            reduced[0] = block == 0 ? long.max - 1 : secondAmount;
            (*factor)["reduced"] = JSONValue(reduced);
        }
        return document;
    }

    private void assertRejected(JSONValue document, string path)
    {
        assertRawRejected(document.toString(), path);
    }

    private void assertRawRejected(string input, string path)
    {
        try
            parseModel(input);
        catch (Exception error)
        {
            assert(error.msg.startsWith(path ~ ":"), "Expected " ~ path ~ ", got " ~ error.msg);
            return;
        }
        assert(false, "Expected rejection at " ~ path);
    }

    private void assertFixture(const Model model)
    {
        assert(model.capturedAt == "2026-01-02T03:04:05Z");
        assert(model.provenance == ["invented fixture"]);
        assert(model.blocks.length == 2);
        assert(model.blocks[0].totals == [19052, 19152]);
        assert(model.blocks[1].totals == [3500, 3600]);
        assert(model.hierarchies[HierarchyId.location].names[model.ram] == "RAM");
        assert(model.processes[11].program == "editor");
    }
}

unittest // Load the uncompressed v3 fixture, including its capture metadata.
{
    assertFixture(parseModel(readText(fixturePath)));
}

unittest // Load the same fixture in the gzip distribution format.
{
    import std.exception : collectExceptionMsg;
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;
    import std.zlib : Compress, HeaderFormat;

    auto path = buildPath(tempDir(), randomUUID().toString() ~ ".json.gz");
    auto compressor = new Compress(HeaderFormat.gzip);
    auto bytes = compressor.compress(readText(fixturePath)) ~ compressor.flush();
    write(path, bytes);
    scope (exit) remove(path);
    assertFixture(loadModel(path));
    write(path, bytes ~ [cast(ubyte) 0]);
    assert(collectExceptionMsg(loadModel(path)) == "Trailing data after gzip member");
}

unittest // Supporting data has the same nesting limit as retained values.
{
    import std.array : replicate;
    import std.exception : collectExceptionMsg;
    import std.string : endsWith, stripRight;

    auto input = readText(fixturePath).stripRight()[0 .. $ - 1] ~
        `,"diagnostics":{"nested":` ~ "[".replicate(128) ~ "0" ~ "]".replicate(128) ~ "}}";
    assert(collectExceptionMsg(parseModel(input)).endsWith("JSON nesting exceeds 128 levels"));
}

unittest // A valid byte total cannot hide repeated dimension tuples.
{
    auto document = fixture();
    auto factor = &document["blocks"].array[0]["factors"].array[0];
    foreach (ref column; (*factor)["columns"].array)
        column.array[1] = column.array[0];
    assertRejected(document, "$.blocks[0].factors[0].columns");
}

unittest // Process references must fit even when several processes are selected.
{
    foreach (field; ["rss_bytes", "swap_ref_bytes"])
    {
        auto document = fixture();
        foreach (pid; ["10", "11"])
            document["processes"][pid][field] = JSONValue(long.max);
        import std.exception : collectExceptionMsg;
        import std.algorithm : canFind;
        assert(collectExceptionMsg(parseModel(document.toString())).canFind("total overflow"));
    }
}

unittest // Any hierarchy can carry node notes, keyed by an existing node.
{
    auto document = fixture();
    // Dimension 4 is File.
    auto file = &document["dimensions"].array[4]["hierarchies"].array[0];
    (*file)["notes"] = JSONValue(["1": "a note"]);
    assert(parseModel(document.toString()).hierarchies[HierarchyId.file].notes == [1u: "a note"]);
    (*file)["notes"] = JSONValue(["100000": "a note"]);
    assertRejected(document, `$.dimensions[4].hierarchies[0].notes["100000"]`);
}

unittest // Either accounting column may disagree with the block totals.
{
    foreach (column; ["fair", "represented"])
    {
        auto document = fixture();
        auto factor = &document["blocks"].array[1]["factors"].array[1];
        auto first = &(*factor)[column].array[0];
        *first = JSONValue(first.integer - 1);
        assertRejected(document, "$.blocks[1].factors[1]." ~ column);
    }
}

unittest // Lowered bytes need one value per row of a factor of all dimensions, or of type and file.
{
    import std.algorithm : canFind, filter;
    import std.array : array;

    auto document = fixture();
    auto factor = &document["blocks"].array[0]["factors"].array[0];
    auto reduced = new JSONValue[(*factor)["fair"].array.length];
    reduced[] = JSONValue(7);
    (*factor)["reduced"] = JSONValue(reduced);
    auto loaded = parseModel(document.toString()).blocks[0].factors[0];
    assert(loaded.reduced.length == loaded.fair.length && loaded.reduced[0] == 7);
    (*factor)["reduced"] = JSONValue(reduced[1 .. $]);
    assertRejected(document, "$.blocks[0].factors[0].reduced");

    document = fixture();
    auto block = &document["blocks"].array[1];
    auto ram = (*block)["factors"].array[0]["columns"].array[0].array[0];
    static immutable names = ["type", "location", "unit", "process", "file", "state"];

    // One row of each block total in every factor, so that any set of dimensions fits.
    void refactor(const string[] dimensions, long[] reduced)
    {
        JSONValue oneRow(const string[] group)
        {
            JSONValue[] columns;
            foreach (name; group)
                columns ~= JSONValue([name == "location" ? ram : JSONValue(0)]);
            return JSONValue(["dimensions": JSONValue(group.dup), "columns": JSONValue(columns),
                "fair": JSONValue([(*block)["totals"].array[0]]),
                "represented": JSONValue([(*block)["totals"].array[1]])]);
        }
        auto first = oneRow(dimensions);
        first["reduced"] = JSONValue(reduced);
        JSONValue[] factors = [first];
        auto rest = names.filter!(name => !dimensions.canFind(name)).array;
        if (rest.length)
            factors ~= oneRow(rest);
        (*block)["factors"] = JSONValue(factors);
    }

    enum path = "$.blocks[1].factors[0].reduced";
    foreach (dimensions; [["type", "file"], ["file", "type"]])
    {
        refactor(dimensions, [7]);
        assert(parseModel(document.toString()).blocks[1].factors[0].reduced == [7L]);
        refactor(dimensions, [-1]);
        assertRejected(document, path ~ "[0]");
        foreach (wrong; [cast(long[]) [], [7L, 7]])
        {
            refactor(dimensions, wrong);
            assertRejected(document, path);
        }
    }
    foreach (dimensions; [["type"], ["file"], names[0 .. $ - 1].dup, ["type", "location"]])
    {
        refactor(dimensions, [7]);
        assertRejected(document, path);
    }
}

unittest // The File split reports the largest model-wide reduction.
{
    import ncmu.model.engine : Engine;
    import std.algorithm : map, sum;

    auto engine = new Engine(parseModel(fixtureWithReducedTotal(1).toString()));
    auto mark = engine.children(engine.root(), HierarchyId.file).mark;
    assert(mark !is null);
    assert(mark.reductions.map!(reduction => reduction.bytes).sum == long.max);
}

unittest // A reduced row at the root of File has a label.
{
    import ncmu.model.engine : Engine;

    auto document = fixture();
    auto factor = &document["blocks"].array[1]["factors"].array[1];
    (*factor)["columns"].array[1].array[0] = JSONValue(0);
    (*factor)["reduced"] = parseJSON("[7,0]");
    auto engine = new Engine(parseModel(document.toString()));
    auto mark = engine.children(engine.root(), HierarchyId.file).mark;
    auto entries = engine.loweredEntries(mark);
    assert(entries.length == 1 && entries[0].name == "<direct>");
}

unittest // An empty companion factor places no lowered rows under any location.
{
    import ncmu.model.engine : Engine;

    auto document = fixture();
    auto block = document["blocks"].array[1];
    block["totals"] = parseJSON("[0,0]");
    auto companion = &block["factors"].array[0];
    foreach (ref column; (*companion)["columns"].array)
        column = parseJSON("[]");
    (*companion)["fair"] = parseJSON("[]");
    (*companion)["represented"] = parseJSON("[]");
    auto reduced = &block["factors"].array[1];
    (*reduced)["fair"] = parseJSON("[0,0]");
    (*reduced)["represented"] = parseJSON("[0,0]");
    (*reduced)["reduced"] = parseJSON("[7,0]");
    document["blocks"].array[1] = block;
    auto engine = new Engine(parseModel(document.toString()));
    auto root = engine.root();
    assert(engine.children(root, HierarchyId.file).mark !is null);
    foreach (child; engine.children(root, HierarchyId.location).order[0])
        assert(engine.children(child, HierarchyId.file).mark is null);
}

unittest // Individually valid reductions can overflow across blocks.
{
    import std.exception : collectException;

    auto error = collectException(parseModel(fixtureWithReducedTotal(2).toString()));
    enum expected = "$.blocks[1].factors[1].reduced[0]: model reduced total overflow";
    assert(error !is null, "Expected rejection: " ~ expected);
    assert(error.msg == expected, error.msg);
}

unittest // A dimension missing from a block is rejected.
{
    auto document = fixture();
    auto factor = &document["blocks"].array[1]["factors"].array[0];
    (*factor)["dimensions"] = JSONValue((*factor)["dimensions"].array[0 .. $ - 1]);
    (*factor)["columns"] = JSONValue((*factor)["columns"].array[0 .. $ - 1]);
    assertRejected(document, "$.blocks[1].factors");
}

unittest // A dimension cannot be owned by two factors in a block.
{
    auto document = fixture();
    auto factor = &document["blocks"].array[1]["factors"].array[1];
    (*factor)["dimensions"] = JSONValue((*factor)["dimensions"].array ~ JSONValue("unit"));
    (*factor)["columns"] = JSONValue((*factor)["columns"].array ~ parseJSON("[1,4]"));
    assertRejected(document, "$.blocks[1].factors[1].dimensions[2]");
}

unittest // Every non-root parent must precede its child.
{
    auto document = fixture();
    document["dimensions"].array[0]["hierarchies"].array[0]["parent"].array[1] = JSONValue(2);
    assertRejected(document, "$.dimensions[0].hierarchies[0].parent[1]");
}

unittest // Sibling names must be distinct.
{
    auto document = fixture();
    auto names = document["dimensions"].array[0]["hierarchies"].array[0]["name"].array;
    names[3] = names[2];
    assertRejected(document, "$.dimensions[0].hierarchies[0].name[3]");
}

unittest // Column values must address an existing hierarchy value.
{
    auto document = fixture();
    document["blocks"].array[0]["factors"].array[0]["columns"].array[0].array[0] = JSONValue(1000);
    assertRejected(document, "$.blocks[0].factors[0].columns[0][0]");
}

unittest // Roles must use the schema's vocabulary.
{
    auto document = fixture();
    document["dimensions"].array[0]["hierarchies"].array[0]["role"].array[1] = JSONValue("mystery");
    assertRejected(document, "$.dimensions[0].hierarchies[0].role[1]");
}

unittest // Negative bytes are invalid even if the factor balances.
{
    auto document = fixture();
    auto fair = document["blocks"].array[1]["factors"].array[0]["fair"].array;
    fair[0] = JSONValue(-1);
    fair[1] = JSONValue(3501);
    assertRejected(document, "$.blocks[1].factors[0].fair[0]");
}

unittest // Diagnostics may contain opaque fields.
{
    auto document = fixture();
    document["diagnostics"] = parseJSON(`{"future_counter":{"rows":[1,2,3]}}`);
    assertFixture(parseModel(document.toString()));
}

unittest // Unknown top-level fields are rejected.
{
    auto document = fixture();
    document["future_counter"] = JSONValue(42);
    assertRejected(document, "$.future_counter");
}

unittest // Literal percent text and invalid UTF-8 bytes keep distinct identities.
{
    import ncmu.model.model : displayText;

    auto document = fixture();
    document["provenance"] = parseJSON(`["%25FF","%FF","é"]`);
    auto provenance = parseModel(document.toString()).provenance;
    assert(provenance == ["%FF", "\xFF", "é"]);
    assert(displayText(provenance[0]) == "%FF");
    assert(displayText(provenance[1]) == "%FF");
    assert(displayText(provenance[2]) == "é");

    foreach (escape; ["%", "%ff", "%41", "%C3%A9"])
    {
        document["provenance"] = JSONValue([JSONValue(escape)]);
        assertRejected(document, "$.provenance[0]");
    }
}

unittest // Decoded wire bytes that cannot form a timestamp retain the field path.
{
    auto document = fixture();
    document["captured_at"] = JSONValue("%FF");
    assertRejected(document, "$.captured_at");
}

unittest // Malformed nested tokens and delimiters identify their JSON location.
{
    import std.string : replace;

    auto input = readText(fixturePath);
    enum blockPath = "$.blocks[0].totals";
    foreach (mutation; [
        [`19052,19152`, `@,19152`, blockPath ~ "[0]"],
        [`19052,19152`, `019052,19152`, blockPath ~ "[0]"],
        [`19052,19152`, `19052,01`, blockPath ~ "[1]"],
        [`19052,19152`, `19052,truX`, blockPath ~ "[1]"],
        [`19052,19152`, `19052 19152`, blockPath ~ "[0]"],
        [`"totals":[19052,19152]`, `"totals" [19052,19152]`, blockPath],
    ])
    {
        auto malformed = input.replace(mutation[0], mutation[1]);
        assert(malformed != input);
        try
            parseModel(malformed);
        catch (Exception error)
        {
            assert(error.msg.startsWith(mutation[2] ~ ":"), error.msg);
            continue;
        }
        assert(false, "Expected rejection at " ~ mutation[2]);
    }
}

unittest // An explicit empty leaf map provides no valid column values.
{
    auto document = fixture();
    document["dimensions"].array[2]["hierarchies"].array[0]["leaf"] = parseJSON("[]");
    assertRejected(document, "$.blocks[0].factors[0].columns[2][0]");
}

version (unittest)
{
    private JSONValue emptyFacts()
    {
        auto document = fixture();
        foreach (ref block; document["blocks"].array)
        {
            block["totals"] = parseJSON("[0,0]");
            foreach (ref factor; block["factors"].array)
            {
                foreach (ref column; factor["columns"].array)
                    column = parseJSON("[]");
                factor["fair"] = parseJSON("[]");
                factor["represented"] = parseJSON("[]");
            }
        }
        return document;
    }
}

unittest // Empty Unit maps remain empty when no rows use them.
{
    auto document = emptyFacts();
    document["dimensions"].array[2]["hierarchies"].array[0]["leaf"] = parseJSON("[]");
    auto model = parseModel(document.toString());
    auto unit = &model.hierarchies[HierarchyId.unit];
    assert(unit.hasLeafMap && unit.valueCount == 0);
}

unittest // Empty Process and Program maps are valid without process metadata.
{
    auto document = emptyFacts();
    document["processes"] = parseJSON("{}");
    foreach (ref hierarchy; document["dimensions"].array[3]["hierarchies"].array)
        hierarchy["leaf"] = parseJSON("[]");
    auto model = parseModel(document.toString());
    assert(model.processes.length == 0 && model.pidValues.length == 0);
    foreach (id; [HierarchyId.process, HierarchyId.program])
        assert(model.hierarchies[id].hasLeafMap && model.hierarchies[id].valueCount == 0);
}

unittest // Diagnostics paths distinguish nested keys from literal punctuation and bytes.
{
    auto document = fixture();
    foreach (example; [
        [`{"a":{"b":"%C3%A9"}}`, "$.diagnostics.a.b"],
        [`{"a.b":"%C3%A9"}`, `$.diagnostics["a.b"]`],
        [`{"":"%C3%A9"}`, `$.diagnostics[""]`],
        [`{"a\u000Ab":"%C3%A9"}`, `$.diagnostics["a\u000Ab"]`],
        [`{"%FF":"%C3%A9"}`, `$.diagnostics["%FF"]`],
        [`{"\\xFF":"%C3%A9"}`, `$.diagnostics["\\xFF"]`],
        [`{"\"":"%C3%A9"}`, `$.diagnostics["\""]`],
    ])
    {
        document["diagnostics"] = parseJSON(example[0]);
        assertRejected(document, example[1]);
    }
}

unittest // The loader and tokenizer share the member path format.
{
    auto document = fixture();
    document["a.b"] = JSONValue(1);
    assertRejected(document, `$["a.b"]`);
    document = fixture();
    document["processes"]["1.2"] = parseJSON("{}");
    assertRejected(document, `$.processes["1.2"]`);
    document = fixture();
    document["dimensions"].array[0]["hierarchies"].array[0]["hints"]["x.y"] = parseJSON("[]");
    assertRejected(document, `$.dimensions[0].hierarchies[0].hints["x.y"]`);
}

unittest // A malformed percent key and a malformed value under a valid key have distinct wire paths.
{
    import std.string : replace;

    auto input = readText(fixturePath);
    assertRawRejected(input.replace(`"diagnostics":{}`, `"diagnostics":{"%25":0,"%":0}`),
        `$.diagnostics["%"]`);
    assertRawRejected(input.replace(`"diagnostics":{}`, `"diagnostics":{"%25":"%","%":0}`),
        `$.diagnostics["%25"]`);
    auto document = fixture();
    document["%25"] = JSONValue(0);
    assertRejected(document, `$["%25"]`);
}

unittest // Process metadata and pruned counts use the full unsigned integer range.
{
    import std.conv : to;
    import std.string : replace;

    import std.algorithm.searching : countUntil;

    auto document = fixture();
    auto file = &document["dimensions"].array[4]["hierarchies"].array[0];
    auto node = (*file)["role"].array.countUntil!(
        role => role.type == JSONType.string && role.str == "pruned");
    assert(node >= 0, "Fixture requires a pruned file");
    auto key = node.to!string;
    auto countPath = `$.dimensions[4].hierarchies[0].count["` ~ key ~ `"]`;

    foreach (value; [cast(ulong) long.max + 1, ulong.max])
    {
        document["processes"]["10"]["ppid"] = JSONValue(value);
        document["processes"]["10"]["uid"] = JSONValue(value);
        (*file)["count"][key] = JSONValue(value);
        auto model = parseModel(document.toString());
        assert(model.processes[10].ppid == value);
        assert(model.processes[10].hasUid && model.processes[10].uid == value);
        assert(model.hierarchies[HierarchyId.file].prunedCounts[node] == value);
    }

    (*file)["count"][key] = JSONValue(0);
    assertRejected(document, countPath);
    (*file)["count"][key] = JSONValue(ulong.max);
    document["processes"]["10"]["ppid"] = JSONValue(0);
    document["processes"]["10"]["uid"] = JSONValue(0);
    enum largest = "18446744073709551615";
    enum overflow = "18446744073709551616";
    assertRawRejected(document.toString().replace(largest, overflow), countPath);

    (*file)["count"][key] = JSONValue(1);
    foreach (field; ["ppid", "uid"])
    {
        auto path = `$.processes["10"].` ~ field;
        document["processes"]["10"][field] = JSONValue(-1);
        assertRejected(document, path);
        document["processes"]["10"][field] = JSONValue(ulong.max);
        assertRawRejected(document.toString().replace(largest, overflow), path);
        document["processes"]["10"][field] = JSONValue(0);
    }
}

unittest // Split keys must form a unique permutation of 1 through 7.
{
    foreach (key; ["", "8", "12", "1"])
    {
        auto document = fixture();
        document["dimensions"].array[1]["hierarchies"].array[0]["key"] = JSONValue(key);
        assertRejected(document, "$.dimensions[1].hierarchies[0].key");
    }

    auto document = fixture();
    document["dimensions"].array[2]["hierarchies"].array[0]["key"] = JSONValue("6");
    document["dimensions"].array[4]["hierarchies"].array[0]["key"] = JSONValue("3");
    auto model = parseModel(document.toString());
    assert(model.hierarchies[HierarchyId.file].key == "3");
    assert(model.hierarchies[HierarchyId.unit].key == "6");
}
