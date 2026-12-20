module ncmu.model.loader_v2_test;

version (unittest)
{
    import std.algorithm.searching : find;
    import std.file : readText;
    import std.json : JSONValue, parseJSON;

    import ncmu.model.json_v2 : loadModel, parseModel;
    import ncmu.model.v2 : Accounting, Axis, Grouping, Node, Role, Tree, TreeId;

    private enum fixturePath = "tests/fixtures/model-v2.json";

    private void assertFailure(scope void delegate() action, string expected)
    {
        try
            action();
        catch (Exception error)
        {
            assert(error.msg == expected, "Expected: " ~ expected ~ "\nActual: " ~ error.msg);
            return;
        }
        assert(false, "Expected rejection: " ~ expected);
    }

    private void assertRejected(string document, string expected)
    {
        assertFailure(() { parseModel(document); }, expected);
    }

    private void assertRejected(JSONValue document, string expected)
    {
        assertRejected(document.toString(), expected);
    }

    private JSONValue fixture()
    {
        return parseJSON(readText(fixturePath));
    }
}

unittest // Every planned tree and its capture metadata can be loaded.
{
    auto model = parseModel(readText(fixturePath));
    assert(model.perspectives == ["ram", "swap", "dirty"]);
    assert(model.capturedAt == "2000-01-01T00:00:00Z");
    assert(model.provenance == ["Synthetic fixture"]);
    assert(model.trees.length == 19);
    foreach (perspective; model.perspectives)
    {
        foreach (axis; [Axis.type, Axis.units, Axis.files])
            assert(TreeId(perspective, axis) in model.trees);
        foreach (grouping; [Grouping.parentTree, Grouping.program])
        {
            assert(TreeId(perspective, Axis.processes, grouping) in model.trees);
            if (perspective == "ram")
            {
                foreach (accounting; [Accounting.represented, Accounting.exclusive])
                {
                    auto tree = model.trees[TreeId(perspective, Axis.processes, grouping, accounting)];
                    assert(tree.hasRss);
                    assert(tree.root.rss == 45);
                }
            }
        }
    }
}

unittest // Loading preserves wide and deep branches, including escaped names.
{
    auto tree = parseModel(readText(fixturePath)).trees[TreeId("ram", Axis.files)];
    auto wide = tree.root.children[0];
    assert(wide.name == "many files");
    assert(wide.children.length == 300);
    assert(wide.children[0].name == "file-001");
    assert(wide.children[149].name == "file-299");
    assert(wide.children[150].name == "file-000");

    auto chain = tree.root.children[$ - 1];
    foreach (_; 0 .. 24)
    {
        assert(chain.children.length == 1);
        chain = chain.children[0];
    }
    assert(chain.name == "終点\x01");
}

unittest // The file loader accepts the gzip distribution format.
{
    import std.file : remove, tempDir, write;
    import std.path : buildPath;
    import std.uuid : randomUUID;
    import std.zlib : Compress, HeaderFormat;

    auto path = buildPath(tempDir(), randomUUID().toString() ~ ".json.gz");
    auto compressor = new Compress(HeaderFormat.gzip);
    auto compressed = compressor.compress(readText(fixturePath));
    compressed ~= compressor.flush();
    write(path, compressed);
    scope (exit) remove(path);
    assert(loadModel(path).trees.length == 19);
    write(path, compressed[0 .. $ - 8]);
    assertFailure(() { loadModel(path); }, "Incomplete gzip stream");

    auto next = new Compress(HeaderFormat.gzip);
    auto member = next.compress("{}") ~ next.flush();
    foreach (suffix; [cast(const(void)[]) "garbage", member, member[0 .. $ - 8]])
    {
        write(path, compressed ~ suffix);
        assertFailure(() { loadModel(path); }, "Trailing data after gzip member");
    }
    (cast(ubyte[]) compressed)[$ - 8] ^= 1;
    write(path, compressed);
    assertFailure(() { loadModel(path); }, "Invalid gzip stream");
}

unittest // Remainder hatching reaches descendants without affecting outside rows.
{
    auto tree = parseModel(readText(fixturePath)).trees[TreeId("ram", Axis.files)];
    auto remainder = tree.root.children.find!(node => node.name == "unresolved paths")[0];
    auto outside = tree.root.children.find!(node => node.name == "<not file memory>")[0];
    assert(remainder.role == Role.remainder && remainder.unresolved);
    assert(remainder.children[0].role == Role.normal && remainder.children[0].unresolved);
    assert(outside.role == Role.outside && !outside.unresolved);
}

unittest // RSS ordering and byte ordering can rank the same process differently.
{
    auto tree = parseModel(readText(fixturePath)).trees[
        TreeId("ram", Axis.processes, Grouping.program)];
    auto alpha = tree.root.children.find!(node => node.name == "fixture-alpha");
    auto beta = tree.root.children.find!(node => node.name == "fixture-beta");
    assert(alpha.length > beta.length && beta.length > 0);
    assert(tree.root.childrenByRss[0].name == "fixture-beta");
    assert(tree.root.childrenByRss[0].rss == 28);
    assert(tree.root.childrenByRss[1].name == "fixture-alpha");
    assert(tree.root.childrenByRss[1].rss == 17);
}

unittest // The key index resolves every node and round-trips its parent links.
{
    size_t checkIndex(Tree tree, Node node)
    {
        assert(tree.byKey[node.key] is node);
        size_t count = 1;
        foreach (child; node.children)
        {
            assert(child.parent is node);
            count += checkIndex(tree, child);
        }
        return count;
    }

    foreach (tree; parseModel(readText(fixturePath)).trees)
        assert(checkIndex(tree, tree.root) == tree.byKey.length);
}

unittest // The same unit path has the same key across perspectives.
{
    auto model = parseModel(readText(fixturePath));
    auto ram = model.trees[TreeId("ram", Axis.units)];
    auto swap = model.trees[TreeId("swap", Axis.units)];
    assert(ram.root.key == swap.root.key);
    auto unit = ram.root.children[1];
    assert(swap.byKey[unit.key] is swap.root.children[1]);
    assert(swap.byKey[unit.key].name == "fixture.service");
}

unittest // Updating the pruned count and display name preserves its identity.
{
    auto document = fixture();
    auto id = TreeId("ram", Axis.files);
    auto before = parseModel(document.toString()).trees[id];
    auto original = before.root.children.find!(node => node.role == Role.pruned)[0];
    assert(original.name == "<7 more under RAM>" && original.prunedCount == 7);

    auto rows = document["trees"]["ram"]["files"]["children"].array;
    auto row = rows.find!(value => value["name"].str == "<7 more under RAM>");
    row[0]["name"] = JSONValue("<12 more under RAM>");
    row[0]["count"] = JSONValue(12);
    auto after = parseModel(document.toString()).trees[id];
    auto updated = after.root.children.find!(node => node.role == Role.pruned)[0];
    assert(updated.name == "<12 more under RAM>" && updated.prunedCount == 12);
    assert(after.byKey[original.key] is updated);
}

unittest // A node's composition must sum to its byte total.
{
    auto document = fixture();
    document["trees"]["ram"]["type"]["children"].array[0]["bytes"] = JSONValue(13);
    assertRejected(document, "ram/type/RAM/Btrfs metadata: composition differs from byte total");
}

unittest // Children must add up to the parent's bytes.
{
    auto document = fixture();
    auto rows = document["trees"]["ram"]["type"]["children"].array;
    rows[0]["bytes"] = JSONValue(11);
    rows[0]["types"]["Btrfs metadata"] = JSONValue(11);
    assertRejected(document, "ram/type/RAM: child byte total differs from parent");
}

unittest // Equal byte totals still require the same composition per type.
{
    auto document = fixture();
    auto rows = document["trees"]["ram"]["type"]["children"].array;
    rows[0]["types"] = rows[2]["types"];
    assertRejected(document, "ram/type/RAM: child composition differs from parent for Btrfs metadata");
}

unittest // Byte totals cannot be negative.
{
    auto document = fixture();
    document["trees"]["ram"]["type"]["children"].array[0]["bytes"] = JSONValue(-1);
    assertRejected(document, "ram/type/RAM/Btrfs metadata: negative byte total");
}

unittest // Composition cannot be negative even with a nonnegative byte total.
{
    auto document = fixture();
    document["trees"]["ram"]["type"]["children"].array[0]["types"]["Btrfs metadata"] = JSONValue(-1);
    assertRejected(document, "ram/type/RAM/Btrfs metadata: negative composition for Btrfs metadata");
}

unittest // Display names cannot collide even if role-based identities differ.
{
    auto document = fixture();
    auto rows = document["trees"]["ram"]["files"]["children"].array;
    rows[2]["name"] = rows[3]["name"];
    assertRejected(document, "ram/files/RAM/<not file memory>: duplicate sibling name");
}

unittest // Pruned rows with different labels still share one stable identity.
{
    auto document = fixture();
    auto rows = document["trees"]["ram"]["files"]["children"].array;
    rows[3]["role"] = JSONValue("pruned");
    rows[3]["count"] = JSONValue(1);
    assertRejected(document, "ram/files/RAM/<not file memory>: duplicate sibling identity");
}

unittest // Missing RSS is zero for ordinary rows in a process tree that has RSS.
{
    auto tree = parseModel(readText(fixturePath)).trees[
        TreeId("ram", Axis.processes, Grouping.program)];
    auto rows = tree.root.childrenByRss;
    assert(rows[2].name == "fixture-zero-rss" && rows[2].rss == 0);
    assert(rows[3].rss == -1 && rows[4].rss == -1);
}

unittest // RSS cannot appear on a remainder row.
{
    auto document = fixture();
    auto rows = document["trees"]["ram"]["processes_program_fair"]["children"].array;
    auto row = rows.find!(value => value["name"].str == "<unattributed>");
    row[0]["rss_bytes"] = JSONValue(1);
    assertRejected(document, "ram/processes_program_fair/RAM/<unattributed>: RSS on a remainder or outside row");
}

unittest // RSS cannot appear on non-process trees.
{
    auto document = fixture();
    document["trees"]["ram"]["type"]["children"].array[0]["rss_bytes"] = JSONValue(1);
    assertRejected(document, "ram/type/RAM/Btrfs metadata: RSS on a non-process tree");
}

unittest // RSS cannot be negative.
{
    auto document = fixture();
    auto rows = document["trees"]["ram"]["processes_program_fair"]["children"].array;
    rows[0]["rss_bytes"] = JSONValue(-1);
    assertRejected(document, "ram/processes_program_fair/RAM/fixture-beta: negative RSS");
}

unittest // A child cannot exceed the RSS of its attributed parent.
{
    auto document = fixture();
    document["trees"]["ram"]["processes_ppid_fair"] = parseJSON(`{
        "name": "root", "bytes": 3, "types": {"Kernel": 3}, "rss_bytes": 4,
        "children": [{
            "name": "anchor", "bytes": 3, "types": {"Kernel": 3}, "rss_bytes": 3,
            "children": [{
                "name": "branch", "bytes": 2, "types": {"Kernel": 2}, "rss_bytes": 1,
                "children": [{
                    "name": "large", "bytes": 2, "types": {"Kernel": 2}, "rss_bytes": 100
                }]
            }, {
                "name": "sibling", "bytes": 1, "types": {"Kernel": 1}
            }]
        }]
    }`);
    enum path = "ram/processes_ppid_fair/root/anchor/branch/large";
    assertRejected(document, path ~ ": RSS exceeds parent RSS");

    auto branch = &document["trees"]["ram"]["processes_ppid_fair"]["children"].array[0]["children"].array[0];
    branch.object.remove("rss_bytes");
    assertRejected(document, path ~ ": RSS exceeds parent RSS");
}

unittest // Unknown composition types cannot be loaded.
{
    auto document = fixture();
    auto rows = document["trees"]["ram"]["type"]["children"].array;
    rows[0]["types"] = parseJSON(`{"invented type":12}`);
    assertRejected(document, "ram/type/RAM/Btrfs metadata: unknown type invented type");
}

unittest // Unknown perspectives cannot be loaded.
{
    auto document = fixture();
    document["trees"]["invented-perspective"] = document["trees"]["ram"];
    assertRejected(document, "invented-perspective: unknown perspective");
}

unittest // Unknown axis names cannot be loaded.
{
    auto document = fixture();
    document["trees"]["ram"]["invented-axis"] = document["trees"]["ram"]["type"];
    assertRejected(document, "ram/invented-axis: unknown tree");
}

unittest // Old schema versions get a diagnostic that identifies their version.
{
    auto document = fixture();
    document["schema_version"] = JSONValue(1);
    assertRejected(document, "Unsupported schema version 1; expected version 2.");
}

unittest // Required fields cannot use defaults or null values.
{
    foreach (field, path; [
        "name": "ram/type/RAM/children[0]",
        "bytes": "ram/type/RAM/Btrfs metadata",
        "types": "ram/type/RAM/Btrfs metadata",
    ])
    {
        auto document = fixture();
        document["trees"]["ram"]["type"]["children"].array[0].object.remove(field);
        assertRejected(document, path ~ ": missing " ~ field);
    }
    foreach (field; ["schema_version", "captured_at", "provenance", "trees"])
    {
        auto document = fixture();
        document.object.remove(field);
        assertRejected(document, "model: missing " ~ field);
    }
    auto document = fixture();
    document["trees"] = parseJSON("null");
    assertRejected(document, "model: invalid trees (expected object)");
    document = fixture();
    document["trees"]["ram"]["type"]["children"].array[0]["types"] = parseJSON("null");
    assertRejected(document, "ram/type/RAM/Btrfs metadata: invalid types (expected object)");
    document = fixture();
    document["trees"]["ram"]["type"]["children"] = parseJSON("null");
    assertRejected(document, "ram/type/RAM: invalid children (expected array)");
}

unittest // An explicitly empty zero-byte node is valid.
{
    auto document = fixture();
    document["trees"]["swap"]["units"] = parseJSON(`{"name":"Swap","bytes":0,"types":{}}`);
    auto root = parseModel(document.toString()).trees[TreeId("swap", Axis.units)].root;
    assert(root.bytes == 0 && root.comp.length == 0);
}

unittest // All schema v2 perspectives and their expected trees are required.
{
    auto document = fixture();
    document["trees"]["swap"].object.remove("units");
    assertRejected(document, "swap/units: missing tree");
    document = fixture();
    document["trees"]["swap"] = parseJSON("null");
    assertRejected(document, "swap: invalid trees (expected object)");
    document = fixture();
    document["trees"].object.remove("swap");
    assertRejected(document, "swap: missing perspective");
}

unittest // Fractional and overflowing numbers keep their descendant path.
{
    foreach (number; [parseJSON("12.5"), parseJSON("9223372036854775808")])
    {
        auto document = fixture();
        document["trees"]["ram"]["type"]["children"].array[0]["bytes"] = number;
        assertRejected(document, "ram/type/RAM/Btrfs metadata: invalid bytes");

        document = fixture();
        document["trees"]["ram"]["type"]["children"].array[0]["types"]["Btrfs metadata"] = number;
        assertRejected(document, "ram/type/RAM/Btrfs metadata: invalid composition for Btrfs metadata");

        document = fixture();
        document["trees"]["ram"]["processes_program_fair"]["children"].array[0]["rss_bytes"] = number;
        assertRejected(document, "ram/processes_program_fair/RAM/fixture-beta: invalid rss_bytes");
    }
}

unittest // Each duplicate is an otherwise valid field from the fixture.
{
    import std.array : replaceFirst;

    string duplicate(JSONValue object, string field, string spelling = null)
    {
        auto key = spelling is null ? JSONValue(field).toString() : spelling;
        return "{" ~ key ~ ":" ~ object[field].toString() ~ "," ~ object.toString()[1 .. $];
    }

    auto document = fixture();
    auto input = document.toString();
    auto trees = document["trees"];
    auto ram = trees["ram"];
    auto node = ram["type"];
    auto leaf = node["children"].array[0];
    auto types = leaf["types"];

    assertRejected(input.replaceFirst(trees.toString(), duplicate(trees, "ram", `"\u0072am"`)),
        "trees: duplicate JSON key ram");
    assertRejected(input.replaceFirst(ram.toString(), duplicate(ram, "type")),
        "ram: duplicate JSON key type");
    assertRejected(input.replaceFirst(node.toString(), duplicate(node, "bytes")),
        "ram/type/RAM: duplicate JSON key bytes");
    auto duplicateType = leaf.toString().replaceFirst(types.toString(),
        duplicate(types, "Btrfs metadata"));
    assertRejected(input.replaceFirst(leaf.toString(), duplicateType),
        "ram/type/RAM/Btrfs metadata: duplicate JSON key Btrfs metadata");
    assertRejected(duplicate(document, "schema_version"), "model: duplicate JSON key schema_version");

    document["diagnostics"] = parseJSON(`{"counter":1}`);
    auto diagnostics = document["diagnostics"];
    assertRejected(document.toString().replaceFirst(diagnostics.toString(),
        duplicate(diagnostics, "counter")), "model: duplicate JSON key counter");
    document["diagnostics"] = parseJSON(
        `{"a":1,"b":1,"c":1,"d":1,"e":1,"f":1,"g":1,"h":1,"i":1}`);
    const wide = document["diagnostics"].toString();
    assertRejected(document.toString().replaceFirst(wide, wide[0 .. $ - 1] ~ `,"a":1}`),
        "model: duplicate JSON key a");

    document["trees"]["ram"]["type"]["detail"] = parseJSON(`{"counter":1}`);
    node = document["trees"]["ram"]["type"];
    input = document.toString();
    assertRejected(input.replaceFirst(node.toString(), duplicate(node, "detail")),
        "ram/type/RAM: duplicate JSON key detail");
    assertRejected(input.replaceFirst(node.toString(),
        node.toString().replaceFirst(diagnostics.toString(), duplicate(diagnostics, "counter"))),
        "ram/type/RAM: duplicate JSON key counter");
}

unittest // One complete JSON document is required.
{
    assertRejected(readText(fixturePath) ~ "{}",
        "model: trailing data after JSON document");
}

unittest // Capture timestamps require a valid calendar date, clock and timezone.
{
    foreach (timestamp; ["2000-02-31T00:00:00Z", "2000-01-01T24:00:00Z",
            "2000-01-01T00:00:60Z", "2000-01-01T00:00:00+24:00",
            "2000-01-01T00:00:00", "0000-01-01T00:00:00Z",
            "2000-01-01T00:00:00.Z", "2000-01-01T00:00:00Z\n"])
    {
        auto document = fixture();
        document["captured_at"] = JSONValue(timestamp);
        assertRejected(document, "model: invalid captured_at");
    }
    auto document = fixture();
    document["captured_at"] = JSONValue("2000-02-29T23:59:59.123456789-02:30");
    assert(parseModel(document.toString()).capturedAt == document["captured_at"].str);
}

unittest // Roles and counts have their own schema constraints.
{
    auto document = fixture();
    document["trees"]["ram"]["files"]["children"].array[2]["role"] = JSONValue("invented");
    assertRejected(document, "ram/files/RAM/<7 more under RAM>: unknown role");

    document = fixture();
    document["trees"]["ram"]["files"]["children"].array[2].object.remove("count");
    assertRejected(document, "ram/files/RAM/<7 more under RAM>: missing count");
    foreach (count; [0L, -1L, uint.max + 1L])
    {
        document = fixture();
        document["trees"]["ram"]["files"]["children"].array[2]["count"] = JSONValue(count);
        assertRejected(document, "ram/files/RAM/<7 more under RAM>: invalid pruned count");
    }

    document = fixture();
    document["trees"]["ram"]["type"]["children"].array[0]["count"] = JSONValue(1);
    assertRejected(document, "ram/type/RAM/Btrfs metadata: count on a non-pruned node");
}

unittest // Excess composition and excess child totals report their own level.
{
    auto document = fixture();
    document["trees"]["ram"]["type"]["children"].array[0]["bytes"] = JSONValue(11);
    assertRejected(document, "ram/type/RAM/Btrfs metadata: composition differs from byte total");

    document = fixture();
    auto rows = document["trees"]["ram"]["type"]["children"].array;
    rows[0]["bytes"] = JSONValue(13);
    rows[0]["types"]["Btrfs metadata"] = JSONValue(13);
    assertRejected(document, "ram/type/RAM: child byte total differs from parent");

    document = fixture();
    rows = document["trees"]["ram"]["type"]["children"].array;
    rows[2]["types"] = rows[0]["types"];
    assertRejected(document, "ram/type/RAM: child composition differs from parent for Btrfs metadata");

    document = fixture();
    document["trees"]["swap"]["units"]["children"].array[0]["types"] =
        parseJSON(`{"Free":12}`);
    assertRejected(document, "swap/units/Swap/fixture.service: type absent from root composition: Free");
}

unittest // Wrong JSON value types are rejected even when the fields are present.
{
    auto document = fixture();
    document["trees"]["ram"]["type"]["children"].array[0]["name"] = JSONValue(1);
    assertRejected(document, "ram/type/RAM/children[0]: invalid name");

    document = fixture();
    document["trees"]["ram"]["type"]["children"].array[0]["bytes"] = JSONValue("12");
    assertRejected(document, "ram/type/RAM/Btrfs metadata: invalid bytes");

    document = fixture();
    document["provenance"] = JSONValue("Synthetic fixture");
    assertRejected(document, "model: invalid provenance (expected array)");

    document = fixture();
    document["provenance"].array[0] = JSONValue(1);
    assertRejected(document, "model: invalid provenance entry");
}

unittest // Malformed tokens in an otherwise valid document are rejected.
{
    auto input = fixture().toString();
    foreach (value, reason; [
        "-": "model: invalid JSON number",
        "01": "model: leading zero in JSON number",
        "?": "model: invalid JSON value",
        "\"\x01\"": "model: unescaped control character in JSON string",
    ])
        assertRejected("{\"diagnostics\":" ~ value ~ "," ~ input[1 .. $], reason);
    assertRejected("[" ~ input ~ "]", "model: expected object");
}
