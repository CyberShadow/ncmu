module ncmu.model.json;

import ncmu.model.json_file : readGzip;
import ncmu.model.json_reader : JsonReader, Kind, Token, memberPath, readInteger, readText;
import ncmu.model.model;
import std.conv : to;
import std.exception : enforce;
import ncmu.model.validate;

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
    long reducedTotal;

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

    bool isNull(size_t i) { return tokens[i].kind == Kind.literal && tokens[i].text == "null"; }
    string str(size_t i, lazy string path) { return readText(tokens[i], path, "string"); }

    long integer(size_t i, lazy string path)
    {
        return readInteger(tokens[i], path, "integer");
    }

    long amount(size_t i, lazy string path)
    {
        return checkSize(integer(i, path), path);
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
        enforce(integer(fields[0], "$.schema_version") == 3, "$.schema_version: integer out of range");
        model.capturedAt = readText(tokens[fields[1]], "$.captured_at", "timestamp");
        checkTimestamp(model.capturedAt);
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
                checkPidMapping(model, group);
        }
        foreach (present; seen)
            enforce(present, "$.dimensions: missing dimension");

        Bytes totals;
        foreach (i, token; items(fields[4], Kind.array, "$.blocks"))
        {
            auto path = at("$.blocks", i);
            auto block = readBlock(token, path);
            addBlockTotals(totals, block.totals, memberPath(path, "totals"));
            model.blocks ~= block;
        }
        return model;
    }

    void readProcesses(size_t index)
    {
        long rss, swap;
        foreach (_, token; items(index, Kind.object, "$.processes"))
        {
            auto path = memberPath("$.processes", tokens[token].key);
            auto pid = decimal(tokens[token].key, path);
            checkProcessPid(model, pid, path);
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
            auto rssPath() { return memberPath(path, "rss_bytes"); }
            auto swapPath() { return memberPath(path, "swap_ref_bytes"); }
            process.rssBytes = amount(f[5], rssPath);
            process.swapRefBytes = amount(f[6], swapPath);
            enforce(process.rssBytes <= long.max - rss, rssPath ~ ": process RSS total overflow");
            enforce(process.swapRefBytes <= long.max - swap, swapPath ~ ": process swap reference total overflow");
            rss += process.rssBytes;
            swap += process.swapRefBytes;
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
        checkSplitKey(h.key, usedSplitKeys, keyPath);
        h.directLabel = str(f[3], memberPath(path, "direct_label"));

        foreach (i, entry; items(f[4], Kind.array, memberPath(path, "parent")))
        {
            auto where = at(memberPath(path, "parent"), i);
            auto parent = readInteger(tokens[entry], where, "integer");
            checkParent(parent, i, where);
            h.parents ~= cast(uint) parent;
        }
        Siblings names;
        foreach (i, entry; items(f[5], Kind.array, memberPath(path, "name")))
        {
            auto name = str(entry, at(memberPath(path, "name"), i));
            enforce(i < h.parents.length, at(memberPath(path, "name"), i) ~ ": missing parent");
            checkName(names, h.parents[i], name, cast(uint) i, at(memberPath(path, "name"), i));
            h.names ~= name;
        }
        checkNodeCount(h, path);
        h.roles = new Role[h.names.length];
        h.prunedCounts = new ulong[h.names.length];
        if (f[6])
            foreach (i, entry; items(f[6], Kind.array, memberPath(path, "role")))
            {
                enforce(i < h.roles.length, at(memberPath(path, "role"), i) ~ ": too many roles");
                if (isNull(entry))
                    continue;
                checkRole(Role.outside, i, at(memberPath(path, "role"), i));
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
                auto node = checkIndex(decimal(tokens[entry].key, where), h.names.length, where, ": key out of range");
                h.prunedCounts[node] = checkCount(h.roles[node], h.prunedCounts[node],
                    readInteger!ulong(tokens[entry], where, "integer"), where);
            }
        checkPrunedCounts(h, path);
        h.hasLeafMap = f[8] && !isNull(f[8]);
        checkLeafMap(dim, h.hasLeafMap, memberPath(path, "leaf"));
        if (h.hasLeafMap)
        {
            foreach (i, entry; items(f[8], Kind.array, memberPath(path, "leaf")))
            {
                auto where() { return at(memberPath(path, "leaf"), i); }
                h.leaf ~= checkIndex(cast(ulong) integer(entry, where), h.names.length, where);
            }
        }
        if (f[9])
        {
            enforce(dim == DimensionId.type, memberPath(path, "hints") ~ ": unknown field");
            foreach (_, entry; items(f[9], Kind.object, memberPath(path, "hints")))
            {
                auto where = memberPath(memberPath(path, "hints"), tokens[entry].key);
                auto node = checkIndex(decimal(tokens[entry].key, where), h.names.length, where, ": key out of range");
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
        prepareHierarchy(model, h, path);
        return h;
    }

    void readNodeTexts(size_t index, ref string[uint] texts, size_t nodes, string path)
    {
        foreach (_, entry; items(index, Kind.object, path))
        {
            auto where = memberPath(path, tokens[entry].key);
            auto node = checkIndex(decimal(tokens[entry].key, where), nodes, where, ": key out of range");
            enforce(node !in texts, where ~ ": duplicate JSON key");
            texts[node] = str(entry, where);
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
            block.totals[i] = amount(entry, at(totalsPath, i));
            ++count;
        }
        enforce(count == block.totals.length, totalsPath ~ ": expected two totals");
        block.owner[] = absent;
        foreach (i, entry; items(f[2], Kind.array, memberPath(path, "factors")))
            block.factors ~= readFactor(entry, cast(uint) i, block, at(memberPath(path, "factors"), i));
        checkOwners(block, memberPath(path, "factors"));
        return block;
    }

    Factor readFactor(size_t index, uint factorIndex, ref Block block, string path)
    {
        auto f = select!(["dimensions", "columns", "fair", "represented", "reduced"], 4)(index, path);
        Factor factor;
        foreach (i, entry; items(f[0], Kind.array, memberPath(path, "dimensions")))
        {
            auto dim = id!DimensionId(entry, at(memberPath(path, "dimensions"), i));
            claimDimension(block, factorIndex, dim, at(memberPath(path, "dimensions"), i));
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
                auto rowPath() { return at(where, row); }
                factor.columns[dim] ~= checkValue(*h, integer(entry, rowPath), rowPath);
            }
            ++count;
        }
        checkColumnCount(count, factor.dimensions.length, memberPath(path, "columns"));
        factor.fair = readAmounts(f[2], block.totals[0], memberPath(path, "fair"));
        factor.represented = readAmounts(f[3], block.totals[1], memberPath(path, "represented"));
        checkRowCount(factor.represented.length, factor.fair.length, memberPath(path, "represented"));
        foreach (i, dim; factor.dimensions)
            checkRowCount(factor.columns[dim].length, factor.fair.length, at(memberPath(path, "columns"), i));
        if (f[4])
        {
            auto where = memberPath(path, "reduced");
            checkReduced(factor, where);
            foreach (i, entry; items(f[4], Kind.array, where))
            {
                auto rowPath() { return at(where, i); }
                auto reduced = amount(entry, rowPath);
                addReducedTotal(reducedTotal, reduced, rowPath);
                factor.reduced ~= reduced;
            }
            checkRowCount(factor.reduced.length, factor.fair.length, where);
        }

        checkTuples(factor, memberPath(path, "columns"));
        return factor;
    }

    long[] readAmounts(size_t index, long total, string path)
    {
        long[] amounts;
        foreach (i, entry; items(index, Kind.array, path))
        {
            auto value = amount(entry, at(path, i));
            subtractAmount(total, value, path);
            amounts ~= value;
        }
        checkAmountSum(total, path);
        return amounts;
    }
}
