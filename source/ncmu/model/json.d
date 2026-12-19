module ncmu.model.json;

import std.algorithm : sort;
import std.array : appender, replace;
import std.conv : to;
import std.datetime.date : DateTime;
import std.exception : enforce;
import std.stdio : File;
import std.regex : ctRegex, matchFirst;
import etc.c.zlib : inflate, inflateEnd, inflateInit2, z_stream, Z_BUF_ERROR,
    Z_NO_FLUSH, Z_OK, Z_STREAM_END;

import ncmu.model.json_reader : JsonReader, Kind, ObjectFields, Token, readInteger, readText;
import ncmu.model.model : Accounting, Axis, Grouping, Model, Node, Role, Tree, TreeId;
import ncmu.model.palette : typePalette;

private struct TreeSpec
{
    string name;
    Axis axis;
    Grouping grouping;
    Accounting accounting;
}

private immutable TreeSpec[] treeSpecs = [
    TreeSpec("type", Axis.type),
    TreeSpec("units", Axis.units),
    TreeSpec("files", Axis.files),
    TreeSpec("processes_ppid_fair", Axis.processes, Grouping.parentTree),
    TreeSpec("processes_program_fair", Axis.processes, Grouping.program),
    TreeSpec("processes_ppid_represented", Axis.processes, Grouping.parentTree, Accounting.represented),
    TreeSpec("processes_program_represented", Axis.processes, Grouping.program, Accounting.represented),
    TreeSpec("processes_ppid_exclusive", Axis.processes, Grouping.parentTree, Accounting.exclusive),
    TreeSpec("processes_program_exclusive", Axis.processes, Grouping.program, Accounting.exclusive),
];

private TreeId treeId(string perspective, string name, string path)
{
    foreach (spec; treeSpecs)
        if (spec.name == name && (spec.accounting == Accounting.fair || perspective == "ram"))
            return TreeId(perspective, spec.axis, spec.grouping, spec.accounting);
    throw new Exception(path ~ ": unknown tree");
}

private Role readRole(Token token, lazy string path)
{
    switch (readText(token, path, "role"))
    {
        case "remainder": return Role.remainder;
        case "outside": return Role.outside;
        case "pruned": return Role.pruned;
        default: throw new Exception(path ~ ": unknown role");
    }
}

private size_t required(size_t index, lazy string path, string field)
{
    enforce(index != 0, path ~ ": missing " ~ field);
    return index;
}

private string captureTimestamp(Token token)
{
    auto timestamp = readText(token, "model", "captured_at");
    enum pattern = ctRegex!(`^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]+)?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$`);
    auto match = timestamp.matchFirst(pattern);
    enforce(!match.empty && match[0] == timestamp && match[1] != "0000",
        "model: invalid captured_at");
    try
    {
        DateTime(match[1].to!int, match[2].to!int, match[3].to!int,
            match[4].to!int, match[5].to!int, match[6].to!int);
        enforce(match[6].to!int < 60, "model: invalid captured_at");
    }
    catch (Exception error)
    {
        throw new Exception("model: invalid captured_at", error);
    }
    return timestamp;
}

private bool hasAttribution(Node node)
{
    return node.role != Role.remainder && node.role != Role.outside;
}

private struct TreeReader
{
    const(Token)[] tokens;
    Tree tree;
    Axis axis;
    const size_t[string] knownTypes;
    size_t[typePalette.length] treeSlots;
    string rootPath;

    string nodePath(Node node)
    {
        if (node is null)
            return rootPath;
        return nodePath(node.parent) ~ "/" ~ node.name;
    }

    Node readNode(size_t index, Node parent, size_t position)
    {
        // Find the display name before validating fields, regardless of field order.
        string location()
        {
            return parent is null ? rootPath : nodePath(parent) ~ "/children[" ~ position.to!string ~ "]";
        }
        auto fields = ObjectFields(tokens, index, location(), "node");
        string name;
        bool named;
        foreach (i; fields)
        {
            if (tokens[i].key == "name")
            {
                name = readText(tokens[i], location(), "name");
                named = true;
                break;
            }
        }
        enforce(named, location() ~ ": missing name");
        auto node = new Node;
        node.name = name;
        node.parent = parent;
        string path()
        {
            return nodePath(node);
        }
        auto selected = fields.select!(["name", "bytes", "types", "role", "count", "rss_bytes",
            "children", "filesystem", "device", "mount"])(path());
        if (selected[3])
            node.role = readRole(tokens[selected[3]], path());
        node.unresolved = node.role == Role.remainder || (parent !is null && parent.unresolved);

        auto identity = name.replace("\x1d", "\x1d\x1d").replace("\x1f", "\x1ds");
        if (node.role == Role.pruned)
        {
            auto count = readInteger(tokens[required(selected[4], path(), "count")], path(), "count");
            enforce(count > 0 && count <= uint.max, path() ~ ": invalid pruned count");
            node.prunedCount = cast(uint) count;
            identity = "\x1d+pruned";
        }
        else
            enforce(!selected[4], path() ~ ": count on a non-pruned node");

        if (parent !is null)
            node.key = parent.key ~ '\x1f' ~ identity;
        enforce(node.key !in tree.byKey, path() ~ ": duplicate sibling identity");
        tree.byKey[node.key] = node;

        node.bytes = readInteger(tokens[required(selected[1], path(), "bytes")], path(), "bytes");
        enforce(node.bytes >= 0, path() ~ ": negative byte total");

        auto composition = ObjectFields(tokens, required(selected[2], path(), "types"), path(), "types");
        if (parent is null)
        {
            ulong rootTypes;
            foreach (i; composition)
            {
                if (auto slot = tokens[i].key in knownTypes)
                    rootTypes |= 1UL << *slot;
            }
            foreach (i, info; typePalette)
            {
                if (rootTypes & (1UL << i))
                {
                    tree.types ~= info;
                    treeSlots[i] = tree.types.length;
                }
            }
        }
        node.comp.length = tree.types.length;
        long remaining = node.bytes;
        ulong compositionKeys;
        static assert(typePalette.length <= ulong.sizeof * 8);
        foreach (i; composition)
        {
            auto type = tokens[i].key;
            auto paletteIndex = type in knownTypes;
            enforce(paletteIndex !is null, path() ~ ": unknown type " ~ type);
            ulong bit = 1UL << *paletteIndex;
            enforce((compositionKeys & bit) == 0, path() ~ ": duplicate JSON key " ~ type);
            compositionKeys |= bit;
            auto amount = readInteger(tokens[i], path(), "composition for " ~ type);
            enforce(amount >= 0, path() ~ ": negative composition for " ~ type);
            enforce(amount <= remaining, path() ~ ": composition differs from byte total");
            remaining -= amount;
            if (auto slot = treeSlots[*paletteIndex])
                node.comp[slot - 1] = amount;
            else
                enforce(amount == 0, path() ~ ": type absent from root composition: " ~ type);
        }
        enforce(remaining == 0, path() ~ ": composition differs from byte total");

        if (auto rss = selected[5])
        {
            enforce(axis == Axis.processes, path() ~ ": RSS on a non-process tree");
            enforce(node.hasAttribution, path() ~ ": RSS on a remainder or outside row");
            node.rss = readInteger(tokens[rss], path(), "rss_bytes");
            enforce(node.rss >= 0, path() ~ ": negative RSS");
            tree.hasRss = true;
        }

        foreach (i; selected[7 .. 9])
            if (i)
                readText(tokens[i], path(), tokens[i].key);
        if (auto mount = selected[9])
            if (tokens[mount].kind != Kind.literal || tokens[mount].text != "null")
                readText(tokens[mount], path(), "mount");

        if (auto children = selected[6])
        {
            enforce(tokens[children].kind == Kind.array, path() ~ ": invalid children (expected array)");
            Node pruned;
            for (auto i = children + 1; i < tokens[children].next; i = tokens[i].next)
            {
                auto child = readNode(i, node, node.children.length);
                node.children ~= child;
                if (child.role == Role.pruned)
                    pruned = child;
            }

            // Stable keys already enforce uniqueness among non-pruned siblings.
            if (pruned !is null)
                foreach (child; node.children)
                    enforce(child is pruned || child.name != pruned.name,
                        nodePath(child) ~ ": duplicate sibling name");
        }
        if (!node.children.length)
            return node;

        remaining = node.bytes;
        foreach (child; node.children)
        {
            enforce(child.bytes <= remaining, path() ~ ": child byte total differs from parent");
            remaining -= child.bytes;
        }
        enforce(remaining == 0, path() ~ ": child byte total differs from parent");

        foreach (i, amount; node.comp)
        {
            remaining = amount;
            foreach (child; node.children)
            {
                enforce(child.comp[i] <= remaining,
                    path() ~ ": child composition differs from parent for " ~ tree.types[i].name);
                remaining -= child.comp[i];
            }
            enforce(remaining == 0,
                path() ~ ": child composition differs from parent for " ~ tree.types[i].name);
        }
        node.children.sort!((a, b) => a.bytes != b.bytes ? a.bytes > b.bytes : a.name < b.name);
        foreach (i, child; node.children)
            child.siblingIndex = i;
        return node;
    }

    void orderByRss(Node node)
    {
        // SCHEMA.md describes rss_bytes; build-model.py omits it when the value is zero.
        if (node.rss < 0 && node.hasAttribution)
            node.rss = 0;
        if (node.parent !is null && node.parent.rss >= 0)
            enforce(node.rss <= node.parent.rss, nodePath(node) ~ ": RSS exceeds parent RSS");
        foreach (child; node.children)
            orderByRss(child);
        node.childrenByRss = node.children.dup;
        node.childrenByRss.sort!((a, b) => a.rss != b.rss ? a.rss > b.rss : a.name < b.name);
        foreach (i, child; node.childrenByRss)
            child.rssSiblingIndex = i;
    }
}

Model parseModel(string input)
{
    auto tokens = JsonReader(input).readDocument();
    auto fields = ObjectFields(tokens, 0, "model", "document")
        .select!(["schema_version", "captured_at", "provenance", "trees"])("model");
    auto versionNumber = readInteger(tokens[required(fields[0], "model", "schema_version")],
        "model", "schema_version");
    enforce(versionNumber == 2,
        "Unsupported schema version " ~ versionNumber.to!string ~ "; expected version 2.");

    auto model = new Model;
    model.capturedAt = captureTimestamp(tokens[required(fields[1], "model", "captured_at")]);
    auto provenance = required(fields[2], "model", "provenance");
    enforce(tokens[provenance].kind == Kind.array, "model: invalid provenance (expected array)");
    for (auto i = provenance + 1; i < tokens[provenance].next; i = tokens[i].next)
        model.provenance ~= readText(tokens[i], "model", "provenance entry");

    size_t[string] knownTypes;
    foreach (i, info; typePalette)
        knownTypes[info.name] = i;

    bool[string] seenPerspectives;
    foreach (p; ObjectFields(tokens, required(fields[3], "model", "trees"), "model", "trees"))
    {
        auto perspective = tokens[p].key;
        enforce(perspective !in seenPerspectives, "trees: duplicate JSON key " ~ perspective);
        enforce(perspective == "ram" || perspective == "swap" || perspective == "dirty",
            perspective ~ ": unknown perspective");
        seenPerspectives[perspective] = true;
        model.perspectives ~= perspective;

        bool[string] seenTrees;
        foreach (root; ObjectFields(tokens, p, perspective, "trees"))
        {
            auto name = tokens[root].key;
            auto path = perspective ~ "/" ~ name;
            enforce(name !in seenTrees, perspective ~ ": duplicate JSON key " ~ name);
            seenTrees[name] = true;
            auto id = treeId(perspective, name, path);
            auto tree = new Tree;
            auto reader = TreeReader(tokens, tree, id.axis, knownTypes);
            reader.rootPath = path;
            tree.root = reader.readNode(root, null, 0);
            if (tree.hasRss)
                reader.orderByRss(tree.root);
            model.trees[id] = tree;
        }

        foreach (spec; treeSpecs)
            if (spec.accounting == Accounting.fair || perspective == "ram")
                enforce(spec.name in seenTrees, perspective ~ "/" ~ spec.name ~ ": missing tree");
    }
    foreach (perspective; ["ram", "swap", "dirty"])
        enforce(perspective in seenPerspectives, perspective ~ ": missing perspective");
    return model;
}

Model loadModel(string path)
{
    auto file = File(path, "rb");
    z_stream stream;
    enum gzipWindowBits = 15 + 16;
    enforce(inflateInit2(&stream, gzipWindowBits) == Z_OK, "Could not initialize gzip inflater");
    scope (exit) inflateEnd(&stream);

    auto output = appender!(ubyte[])();
    ubyte[64 * 1024] inputBuffer = void;
    ubyte[128 * 1024] outputBuffer = void;
    for (;;)
    {
        if (stream.avail_in == 0)
        {
            auto input = file.rawRead(inputBuffer[]);
            stream.next_in = input.ptr;
            stream.avail_in = cast(uint) input.length;
        }
        stream.next_out = outputBuffer.ptr;
        stream.avail_out = outputBuffer.length;
        auto status = inflate(&stream, Z_NO_FLUSH);
        enforce(status != Z_BUF_ERROR, "Incomplete gzip stream");
        enforce(status == Z_OK || status == Z_STREAM_END, "Invalid gzip stream");
        output.put(outputBuffer[0 .. $ - stream.avail_out]);
        if (status == Z_STREAM_END)
            break;
    }
    enforce(stream.avail_in == 0 && file.rawRead(inputBuffer[0 .. 1]).length == 0,
        "Trailing data after gzip member");
    return parseModel(cast(string) output.data);
}
