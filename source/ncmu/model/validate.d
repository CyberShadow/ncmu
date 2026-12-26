module ncmu.model.validate;

import ncmu.model.json_reader : memberPath;
import ncmu.model.model;
import std.algorithm : canFind;
import std.conv : to;
import std.exception : enforce;
import std.string : lastIndexOf;

/**
 * `YYYY-MM-DDTHH:MM:SS[.fraction](Z|±HH:MM)` and a date that exists.
 *
 * Not with std.regex, which keeps a matcher per thread that is never freed,
 * and every scan builds its model on a thread of its own.
 */
package void checkTimestamp(string timestamp)
{
    import std.ascii : isDigit;
    import std.datetime.date : DateTime;

    enum errorMessage = "$.captured_at: invalid timestamp";
    string rest = timestamp;
    // Takes what `shape` describes off the front, where a 0 stands for any digit.
    bool take(string shape)
    {
        if (rest.length < shape.length)
            return false;
        foreach (i, char expected; shape)
            if (expected == '0' ? !isDigit(rest[i]) : rest[i] != expected)
                return false;
        rest = rest[shape.length .. $];
        return true;
    }

    enforce(take("0000-00-00T00:00:00"), errorMessage);
    if (take("."))
    {
        enforce(take("0"), errorMessage);
        while (take("0")) {}
    }
    if (!take("Z"))
    {
        immutable zone = rest;
        enforce((take("+00:00") || take("-00:00"))
            && zone[1 .. 3] <= "23" && zone[4 .. 6] <= "59", errorMessage);
    }
    enforce(!rest.length && timestamp[0 .. 4] != "0000", errorMessage);
    try
        DateTime(timestamp[0 .. 4].to!int, timestamp[5 .. 7].to!int, timestamp[8 .. 10].to!int,
            timestamp[11 .. 13].to!int, timestamp[14 .. 16].to!int, timestamp[17 .. 19].to!int);
    catch (Exception error)
        throw new Exception(errorMessage, error);
}

package string at(string path, size_t index) { return path ~ "[" ~ index.to!string ~ "]"; }

package ulong decimal(string value, lazy string path)
{
    ulong result;
    enforce(value.length && (value.length == 1 || value[0] != '0'), path ~ ": expected decimal key");
    foreach (c; value)
    {
        enforce(c >= '0' && c <= '9' && result <= (ulong.max - (c - '0')) / 10,
            path ~ ": expected decimal key");
        result = result * 10 + c - '0';
    }
    return result;
}

package void checkLocation(Model model, ref const Hierarchy h, string path)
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

package void checkPidMapping(Model model, string path)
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

package struct Sibling
{
    uint parent;
    string name;
}

package alias Siblings = uint[Sibling];

package void checkParent(long parent, size_t node, lazy string path)
{
    enforce(parent >= (node ? 0 : -1) && parent < cast(long) node,
        path ~ ": integer out of range");
}

package void checkName(ref Siblings siblings, uint parent, string name, uint node,
    lazy string path)
{
    enforce(node != 0 || !name.length, path ~ ": expected empty root name");
    auto sibling = Sibling(parent, name);
    enforce(sibling !in siblings, path ~ ": duplicate sibling name");
    siblings[sibling] = node;
}

package void checkRole(Role role, size_t node, lazy string path)
{
    enforce(node || role == Role.ordinary, path ~ ": expected null root role");
    enforce(role <= Role.max, path ~ ": unknown role");
}

package ulong checkCount(Role role, ulong previous, lazy ulong count, lazy string path)
{
    enforce(role == Role.pruned && !previous, path ~ ": unexpected or duplicate count");
    auto value = count;
    enforce(value > 0, path ~ ": expected positive pruned count");
    return value;
}

package void checkNodeCount(ref const Hierarchy h, lazy string path)
{
    enforce(h.names.length && h.names.length == h.parents.length,
        memberPath(path, "name") ~ ": expected one name per node");
}

package void checkPrunedCounts(ref const Hierarchy h, string path)
{
    foreach (node, role; h.roles)
        enforce(role != Role.pruned || h.prunedCounts[node],
            memberPath(memberPath(path, "count"), node.to!string) ~ ": missing pruned count");
}

package void checkLeafMap(DimensionId dim, bool explicitMap, lazy string path)
{
    enforce(dim != DimensionId.location || !explicitMap, path ~ ": expected identity mapping");
    enforce(dim != DimensionId.process || explicitMap, path ~ ": expected explicit PID mapping");
}

package void prepareHierarchy(Model model, ref Hierarchy h, string path)
{
    h.prepare();
    if (h.dimension == DimensionId.location)
        checkLocation(model, h, path);
}

package void checkSplitKey(string key, ref bool[7] used, string path)
{
    enforce(key.length == 1 && key[0] >= '1' && key[0] <= '7',
        path ~ ": expected a split key from 1 to 7");
    auto index = key[0] - '1';
    enforce(!used[index], path ~ ": duplicate split key");
    used[index] = true;
}

package void checkProcessPid(const Model model, ulong pid, lazy string path)
{
    enforce(pid != 0 && pid !in model.processes, path ~ ": invalid or duplicate PID");
}

package void claimDimension(ref Block block, uint index, DimensionId dim, lazy string path)
{
    checkId(dim, path);
    enforce(block.owner[dim] == absent, path ~ ": repeated dimension");
    block.owner[dim] = index;
}

package void checkOwners(ref const Block block, lazy string path)
{
    foreach (owner; block.owner)
        enforce(owner != absent, path ~ ": missing dimensions");
}

package void checkColumnCount(size_t columns, size_t dimensions, lazy string path)
{
    enforce(columns != 0 && columns == dimensions, path ~ ": expected a column per dimension");
}

package uint checkIndex(ulong value, size_t length, lazy string path,
    string message = ": integer out of range")
{
    enforce(value < length, path ~ message);
    return cast(uint) value;
}

package uint checkValue(ref const Hierarchy h, long value, lazy string path)
{
    auto index = checkIndex(cast(ulong) value, h.valueCount, path);
    if (h.dimension == DimensionId.location)
        enforce(h.acceptsValue(index), path ~ ": expected RAM or a Swap placement");
    return index;
}

package E checkId(E)(E id, lazy string path)
{
    enforce(id <= E.max, path ~ ": unknown ID");
    return id;
}

package long checkSize(long size, lazy string path, string message = ": integer out of range")
{
    enforce(size >= 0, path ~ message);
    return size;
}

// A lowered row has to be locatable in every hierarchy, or be a file of an
// object cache, whose size by Type the cache itself gives.
package void checkReduced(ref const Factor factor, lazy string path)
{
    auto dimensions = factor.dimensions;
    enforce(dimensions.length == dimensionCount || dimensions.length == 2 &&
        dimensions.canFind(DimensionId.type) && dimensions.canFind(DimensionId.file),
        path ~ ": expected a factor of all dimensions, or of type and file");
}

package void checkRowCount(size_t actual, size_t expected, lazy string path)
{
    enforce(actual == expected, path ~ ": wrong row count");
}

package alias Tuple = uint[dimensionCount];

package void checkTuples(ref const Factor factor, string path)
{
    bool[Tuple] seen;
    foreach (row; 0 .. factor.fair.length)
    {
        Tuple tuple;
        foreach (dim; factor.dimensions)
            tuple[dim] = factor.columns[dim][row];
        enforce(tuple !in seen, path ~ ": duplicate dimension tuple at row " ~ row.to!string);
        seen[tuple] = true;
    }
}

package void subtractAmount(ref long total, long amount, lazy string path)
{
    enforce(amount <= total, path ~ ": sum differs from block total");
    total -= amount;
}

package void checkAmountSum(long remaining, lazy string path)
{
    enforce(remaining == 0, path ~ ": sum differs from block total");
}

package void addBlockTotals(ref Bytes totals, Bytes block, lazy string path)
{
    foreach (a; 0 .. totals.length)
    {
        enforce(block[a] <= long.max - totals[a], path ~ ": model total overflow");
    }
    totals[] += block[];
}

package void addReducedTotal(ref long total, long amount, lazy string path)
{
    enforce(amount <= long.max - total, path ~ ": model reduced total overflow");
    total += amount;
}
