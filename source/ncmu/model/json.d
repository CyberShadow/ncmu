module ncmu.model.json;

import ncmu.model.json_file : captureTimestamp, readGzip;
import ncmu.model.json_reader : JsonReader, Kind, Token, memberPath, readInteger, readText;
import ncmu.model.model;
import std.conv : to;
import std.exception : enforce;
import std.string : lastIndexOf;

Model loadModel(string path)
{
    return parseModel(readGzip(path));
}

Model parseModel(string input)
{
    auto loader = Loader(JsonReader(input, true).readDocument(), new Model);
    return loader.readModel();
}

private struct Loader
{
    const(Token)[] tokens;
    Model model;

    private struct Items
    {
        const(Token)[] tokens;
        size_t index;

        int opApply(scope int delegate(size_t, size_t) visit)
        {
            size_t ordinal;
            for (auto i = index + 1; i < tokens[index].next; i = tokens[i].next)
                if (auto result = visit(ordinal++, i))
                    return result;
            return 0;
        }
    }

    Items items(size_t index, Kind kind, lazy string path)
    {
        enforce(tokens[index].kind == kind, path ~ ": unexpected field type");
        return Items(tokens, index);
    }

    size_t[fields.length] select(string[] fields, size_t required)(size_t index, string path)
    {
        size_t[fields.length] selected;
        foreach (_, child; items(index, Kind.object, path))
        {
            auto field = tokens[child].key;
            bool known;
            static foreach (j, name; fields)
                if (field == name)
                {
                    enforce(selected[j] == 0, memberPath(path, field) ~ ": duplicate JSON key");
                    selected[j] = child;
                    known = true;
                }
            enforce(known, memberPath(path, field) ~ ": unknown field");
        }
        static foreach (j; 0 .. required)
            enforce(selected[j] != 0, memberPath(path, fields[j]) ~ ": missing required field");
        return selected;
    }

    static string at(string path, size_t index) { return path ~ "[" ~ index.to!string ~ "]"; }
    bool isNull(size_t i) { return tokens[i].kind == Kind.literal && tokens[i].text == "null"; }
    string str(size_t i, lazy string path) { return readText(tokens[i], path, "string"); }

    long number(size_t i, lazy string path, long minimum = 0, long maximum = long.max)
    {
        auto result = readInteger(tokens[i], path, "integer");
        enforce(result >= minimum && result <= maximum, path ~ ": integer out of range");
        return result;
    }

    ulong decimal(string value, lazy string path, ulong maximum = ulong.max)
    {
        ulong result;
        enforce(value.length && (value.length == 1 || value[0] != '0'), path ~ ": expected decimal key");
        foreach (c; value)
        {
            enforce(c >= '0' && c <= '9' && result <= (ulong.max - (c - '0')) / 10,
                path ~ ": expected decimal key");
            result = result * 10 + c - '0';
        }
        enforce(result <= maximum, path ~ ": key out of range");
        return result;
    }

    E id(E)(size_t i, lazy string path)
    {
        auto value = str(i, path);
        import std.traits : EnumMembers;
        static foreach (member; EnumMembers!E)
            if (value == member.to!string)
                return member;
        throw new Exception(path ~ ": unknown ID");
    }

    Model readModel()
    {
        auto fields = select!(["schema_version", "captured_at", "provenance", "dimensions",
            "blocks", "processes", "diagnostics"], 6)(0, "$");
        number(fields[0], "$.schema_version", 3, 3);
        model.capturedAt = captureTimestamp(tokens[fields[1]], "$.captured_at", "$.captured_at: invalid timestamp");
        foreach (i, token; items(fields[2], Kind.array, "$.provenance"))
            model.provenance ~= str(token, at("$.provenance", i));
        readProcesses(fields[5]);

        bool[dimensionCount] seen;
        foreach (i, token; items(fields[3], Kind.array, "$.dimensions"))
        {
            auto path = at("$.dimensions", i);
            auto d = select!(["id", "label", "hierarchies"], 3)(token, path);
            auto dim = id!DimensionId(d[0], memberPath(path, "id"));
            enforce(!seen[dim], memberPath(path, "id") ~ ": duplicate dimension");
            seen[dim] = true;
            auto expected = dim == DimensionId.process
                ? [HierarchyId.process, HierarchyId.program] : [cast(HierarchyId) dim];
            auto group = memberPath(path, "hierarchies");
            size_t count;
            foreach (h, entry; items(d[2], Kind.array, group))
            {
                enforce(h < expected.length, group ~ ": too many hierarchies");
                model.hierarchies[expected[h]] = readHierarchy(entry, dim, expected[h], at(group, h));
                ++count;
            }
            enforce(count == expected.length, group ~ ": missing hierarchy");
            model.dimensions[dim] = Dimension(str(d[1], memberPath(path, "label")), expected);
            if (dim == DimensionId.process)
                checkPidMapping(group);
        }
        foreach (present; seen)
            enforce(present, "$.dimensions: missing dimension");

        Bytes totals;
        foreach (i, token; items(fields[4], Kind.array, "$.blocks"))
        {
            auto path = at("$.blocks", i);
            auto block = readBlock(token, path);
            foreach (a; 0 .. totals.length)
            {
                enforce(block.totals[a] <= long.max - totals[a], memberPath(path, "totals") ~ ": model total overflow");
                totals[a] += block.totals[a];
            }
            model.blocks ~= block;
        }
        return model;
    }

    void readProcesses(size_t index)
    {
        foreach (_, token; items(index, Kind.object, "$.processes"))
        {
            auto path = memberPath("$.processes", tokens[token].key);
            auto pid = decimal(tokens[token].key, path);
            enforce(pid != 0 && pid !in model.processes, path ~ ": invalid or duplicate PID");
            auto f = select!(["program", "comm", "ppid", "uid", "unit", "rss_bytes",
                "swap_ref_bytes"], 7)(token, path);
            Process process;
            process.program = str(f[0], memberPath(path, "program"));
            process.comm = str(f[1], memberPath(path, "comm"));
            process.ppid = readInteger!ulong(tokens[f[2]], memberPath(path, "ppid"), "integer");
            process.hasUid = !isNull(f[3]);
            if (process.hasUid)
                process.uid = readInteger!ulong(tokens[f[3]], memberPath(path, "uid"), "integer");
            process.unit = str(f[4], memberPath(path, "unit"));
            process.rssBytes = number(f[5], memberPath(path, "rss_bytes"));
            process.swapRefBytes = number(f[6], memberPath(path, "swap_ref_bytes"));
            model.processes[pid] = process;
        }
    }

    bool[7] usedSplitKeys;

    Hierarchy readHierarchy(size_t index, DimensionId dim, HierarchyId hierarchyId, string path)
    {
        auto f = select!(["id", "label", "key", "direct_label", "parent", "name",
            "role", "count", "leaf", "hints", "kernel", "notes"], 6)(index, path);
        enforce(id!HierarchyId(f[0], memberPath(path, "id")) == hierarchyId, memberPath(path, "id") ~ ": unexpected hierarchy");
        Hierarchy h;
        h.dimension = dim;
        h.label = str(f[1], memberPath(path, "label"));
        auto keyPath = memberPath(path, "key");
        h.key = str(f[2], keyPath);
        enforce(h.key.length == 1 && h.key[0] >= '1' && h.key[0] <= '7',
            keyPath ~ ": expected a split key from 1 to 7");
        auto keyIndex = h.key[0] - '1';
        enforce(!usedSplitKeys[keyIndex], keyPath ~ ": duplicate split key");
        usedSplitKeys[keyIndex] = true;
        h.directLabel = str(f[3], memberPath(path, "direct_label"));

        foreach (i, entry; items(f[4], Kind.array, memberPath(path, "parent")))
        {
            auto parent = number(entry, at(memberPath(path, "parent"), i), i ? 0 : -1,
                cast(long) i - 1);
            h.parents ~= cast(uint) parent;
        }
        bool[string][uint] names;
        foreach (i, entry; items(f[5], Kind.array, memberPath(path, "name")))
        {
            auto name = str(entry, at(memberPath(path, "name"), i));
            enforce(i < h.parents.length, at(memberPath(path, "name"), i) ~ ": missing parent");
            enforce(i != 0 || name.length == 0, at(memberPath(path, "name"), 0) ~ ": expected empty root name");
            auto siblings = h.parents[i] in names;
            enforce(siblings is null || name !in *siblings, at(memberPath(path, "name"), i) ~ ": duplicate sibling name");
            names[h.parents[i]][name] = true;
            h.names ~= name;
        }
        enforce(h.names.length && h.names.length == h.parents.length, memberPath(path, "name") ~ ": expected one name per node");
        h.roles = new Role[h.names.length];
        h.prunedCounts = new ulong[h.names.length];
        if (f[6])
            foreach (i, entry; items(f[6], Kind.array, memberPath(path, "role")))
            {
                enforce(i < h.roles.length, at(memberPath(path, "role"), i) ~ ": too many roles");
                if (isNull(entry))
                    continue;
                enforce(i != 0, at(memberPath(path, "role"), 0) ~ ": expected null root role");
                switch (str(entry, at(memberPath(path, "role"), i)))
                {
                    case "outside": h.roles[i] = Role.outside; break;
                    case "remainder": h.roles[i] = Role.remainder; break;
                    case "pruned": h.roles[i] = Role.pruned; break;
                    default: throw new Exception(at(memberPath(path, "role"), i) ~ ": unknown role");
                }
            }
        if (f[7])
            foreach (_, entry; items(f[7], Kind.object, memberPath(path, "count")))
            {
                auto where = memberPath(memberPath(path, "count"), tokens[entry].key);
                auto node = decimal(tokens[entry].key, where, h.names.length - 1);
                enforce(h.roles[node] == Role.pruned && !h.prunedCounts[node], where ~ ": unexpected or duplicate count");
                auto count = readInteger!ulong(tokens[entry], where, "integer");
                enforce(count > 0, where ~ ": expected positive pruned count");
                h.prunedCounts[node] = count;
            }
        foreach (node, role; h.roles)
            enforce(role != Role.pruned || h.prunedCounts[node], memberPath(memberPath(path, "count"), node.to!string) ~ ": missing pruned count");
        if (f[8] && !isNull(f[8]))
        {
            enforce(dim != DimensionId.location, memberPath(path, "leaf") ~ ": expected identity mapping");
            h.hasLeafMap = true;
            foreach (i, entry; items(f[8], Kind.array, memberPath(path, "leaf")))
                h.leaf ~= cast(uint) number(entry, at(memberPath(path, "leaf"), i), 0, h.names.length - 1);
        }
        enforce(dim != DimensionId.process || h.hasLeafMap, memberPath(path, "leaf") ~ ": expected explicit PID mapping");
        if (f[9])
        {
            enforce(dim == DimensionId.type, memberPath(path, "hints") ~ ": unknown field");
            foreach (_, entry; items(f[9], Kind.object, memberPath(path, "hints")))
            {
                auto where = memberPath(memberPath(path, "hints"), tokens[entry].key);
                auto node = cast(uint) decimal(tokens[entry].key, where, h.names.length - 1);
                enforce(node !in h.hints, where ~ ": duplicate JSON key");
                HierarchyId[] hints;
                foreach (i, hint; items(entry, Kind.array, where))
                    hints ~= id!HierarchyId(hint, at(where, i));
                h.hints[node] = hints;
            }
        }
        if (f[10])
        {
            enforce(dim == DimensionId.type, memberPath(path, "kernel") ~ ": unknown field");
            readNodeTexts(f[10], h.kernel, h.names.length, memberPath(path, "kernel"));
        }
        if (f[11])
            readNodeTexts(f[11], h.notes, h.names.length, memberPath(path, "notes"));
        h.prepare();
        if (dim == DimensionId.location)
            checkLocation(h, path);
        return h;
    }

    void readNodeTexts(size_t index, ref string[uint] texts, size_t nodes, string path)
    {
        foreach (_, entry; items(index, Kind.object, path))
        {
            auto where = memberPath(path, tokens[entry].key);
            auto node = cast(uint) decimal(tokens[entry].key, where, nodes - 1);
            enforce(node !in texts, where ~ ": duplicate JSON key");
            texts[node] = str(entry, where);
        }
    }

    void checkLocation(ref const Hierarchy h, string path)
    {
        uint swap;
        foreach (i; 1 .. h.names.length)
            if (h.parents[i] == 0 && h.names[i] == "Swap")
                swap = cast(uint) i;
        foreach (i; 1 .. h.names.length)
        {
            auto name = h.names[i];
            auto parent = h.parents[i];
            enforce(parent == 0 || parent == swap, at(memberPath(path, "parent"), i) ~ ": only Swap has placement children");
            if (parent == 0)
            {
                enforce(name == "RAM" || name == "Swap", at(memberPath(path, "name"), i) ~ ": unknown location");
                if (name == "RAM")
                    model.ram = cast(uint) i;
            }
            else
                enforce(name == "Compressed in RAM" || name == "On swap device" || name == "<not attributed>",
                    at(memberPath(path, "name"), i) ~ ": unknown swap placement");
            auto role = parent != 0 && name == "<not attributed>" ? Role.remainder : Role.ordinary;
            enforce(h.roles[i] == role, at(memberPath(path, "role"), i) ~ ": invalid location role");
        }
        enforce(model.ram != 0, memberPath(path, "name") ~ ": missing RAM");
    }

    void checkPidMapping(string path)
    {
        auto process = &model.hierarchies[HierarchyId.process];
        auto program = &model.hierarchies[HierarchyId.program];
        enforce(process.leaf.length == program.leaf.length, memberPath(at(path, 1), "leaf") ~ ": mismatched PID column domain");
        model.pidValues = new ulong[process.leaf.length];
        bool[ulong] pids;
        foreach (i, h; [process, program])
        {
            auto prefix = memberPath(at(path, i), "leaf");
            auto used = new bool[h.names.length];
            foreach (value, node; h.leaf)
            {
                auto where = at(prefix, value);
                auto role = h.roles[node];
                auto name = h.names[node];
                enforce(role == Role.pruned || !used[node], where ~ ": duplicate non-pruned node");
                used[node] = true;
                if (role == Role.ordinary)
                {
                    auto start = name.lastIndexOf(" (");
                    enforce(start >= 0 && name[$ - 1] == ')', where ~ ": expected PID name");
                    auto pid = decimal(name[start + 2 .. $ - 1], where);
                    auto metadata = pid in model.processes;
                    enforce(metadata !is null && name[0 .. start] == metadata.program,
                        where ~ ": PID name disagrees with processes");
                    if (i == 0)
                    {
                        enforce(pid !in pids, where ~ ": duplicate PID");
                        pids[pid] = true;
                        model.pidValues[value] = pid;
                    }
                    else
                        enforce(model.pidValues[value] == pid, where ~ ": PID identity disagrees with Process leaf map");
                }
                if (i != 0)
                {
                    auto other = process.leaf[value];
                    enforce(role == process.roles[other] &&
                        (role == Role.pruned || name == process.names[other]),
                        where ~ ": identity disagrees with Process leaf map");
                }
            }
        }
    }

    Block readBlock(size_t index, string path)
    {
        auto f = select!(["source", "totals", "factors"], 3)(index, path);
        Block block;
        block.source = str(f[0], memberPath(path, "source"));
        auto totalsPath = memberPath(path, "totals");
        size_t count;
        foreach (i, entry; items(f[1], Kind.array, totalsPath))
        {
            enforce(i < block.totals.length, totalsPath ~ ": expected two totals");
            block.totals[i] = number(entry, at(totalsPath, i));
            ++count;
        }
        enforce(count == block.totals.length, totalsPath ~ ": expected two totals");
        block.owner[] = absent;
        foreach (i, entry; items(f[2], Kind.array, memberPath(path, "factors")))
            block.factors ~= readFactor(entry, cast(uint) i, block, at(memberPath(path, "factors"), i));
        foreach (owner; block.owner)
            enforce(owner != absent, memberPath(path, "factors") ~ ": missing dimensions");
        return block;
    }

    Factor readFactor(size_t index, uint factorIndex, ref Block block, string path)
    {
        auto f = select!(["dimensions", "columns", "fair", "represented", "reduced"], 4)(index, path);
        Factor factor;
        foreach (i, entry; items(f[0], Kind.array, memberPath(path, "dimensions")))
        {
            auto dim = id!DimensionId(entry, at(memberPath(path, "dimensions"), i));
            enforce(block.owner[dim] == absent, at(memberPath(path, "dimensions"), i) ~ ": repeated dimension");
            block.owner[dim] = factorIndex;
            factor.dimensions ~= dim;
        }
        size_t count;
        foreach (i, column; items(f[1], Kind.array, memberPath(path, "columns")))
        {
            auto where = at(memberPath(path, "columns"), i);
            enforce(i < factor.dimensions.length, where ~ ": column has no dimension");
            auto dim = factor.dimensions[i];
            auto h = &model.hierarchies[cast(HierarchyId) dim];
            foreach (row, entry; items(column, Kind.array, where))
            {
                auto value = cast(uint) number(entry, at(where, row), 0, cast(long) h.valueCount - 1);
                if (dim == DimensionId.location)
                    enforce(h.acceptsValue(value),
                        at(where, row) ~ ": expected RAM or a Swap placement");
                factor.columns[dim] ~= value;
            }
            ++count;
        }
        enforce(count != 0 && count == factor.dimensions.length, memberPath(path, "columns") ~ ": expected a column per dimension");
        factor.fair = readAmounts(f[2], block.totals[0], memberPath(path, "fair"));
        factor.represented = readAmounts(f[3], block.totals[1], memberPath(path, "represented"));
        enforce(factor.represented.length == factor.fair.length, memberPath(path, "represented") ~ ": wrong row count");
        foreach (i, dim; factor.dimensions)
            enforce(factor.columns[dim].length == factor.fair.length, at(memberPath(path, "columns"), i) ~ ": wrong row count");
        if (f[4])
        {
            auto where = memberPath(path, "reduced");
            // A lowered row has to be locatable in every hierarchy.
            enforce(factor.dimensions.length == dimensionCount, where ~ ": expected a factor of all dimensions");
            foreach (i, entry; items(f[4], Kind.array, where))
                factor.reduced ~= number(entry, at(where, i));
            enforce(factor.reduced.length == factor.fair.length, where ~ ": wrong row count");
        }

        bool[uint[dimensionCount]] seen;
        foreach (row; 0 .. factor.fair.length)
        {
            uint[dimensionCount] tuple;
            foreach (dim; factor.dimensions)
                tuple[dim] = factor.columns[dim][row];
            enforce(tuple !in seen, memberPath(path, "columns") ~ ": duplicate dimension tuple at row " ~ row.to!string);
            seen[tuple] = true;
        }
        return factor;
    }

    long[] readAmounts(size_t index, long total, string path)
    {
        long[] amounts;
        foreach (i, entry; items(index, Kind.array, path))
        {
            auto value = number(entry, at(path, i));
            enforce(value <= total, path ~ ": sum differs from block total");
            total -= value;
            amounts ~= value;
        }
        enforce(total == 0, path ~ ": sum differs from block total");
        return amounts;
    }
}
