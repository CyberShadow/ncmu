module ncmu.model.model;

enum DimensionId : ubyte { type, location, unit, process, file, state }
enum HierarchyId : ubyte { type, location, unit, process, file, state, program }
enum dimensionCount = DimensionId.max + 1;
enum hierarchyCount = HierarchyId.max + 1;
enum Role : ubyte { ordinary, outside, remainder, pruned }
enum Accounting : ubyte { fair, represented }
/// Which top-level Location holds some bytes.
enum Place : ubyte { ram, swap, unknown }

alias Bytes = long[2];
package enum absent = uint.max;
package enum mixed = uint.max - 1;

struct Dimension
{
    string label;
    HierarchyId[] hierarchies;
}

struct Hierarchy
{
    DimensionId dimension;
    string label;
    string key;
    string directLabel;
    uint[] parents;
    string[] names;
    Role[] roles;
    ulong[] prunedCounts;
    uint[] leaf;
    bool hasLeafMap;
    HierarchyId[][uint] hints;
    string[uint] kernel;
    string[uint] notes;

    uint[] depths;
    private uint[] jumps;
    bool[] terminal;
    uint[] soleValue;

    void prepare()
    {
        depths = new uint[parents.length];
        jumps = new uint[parents.length];
        terminal = new bool[parents.length];
        terminal[] = true;
        foreach (node, parent; parents[1 .. $])
        {
            depths[node + 1] = depths[parent] + 1;
            auto first = jumps[parent], second = jumps[first];
            // Merge adjacent jumps of equal length into the new node's jump.
            jumps[node + 1] = depths[parent] - depths[first] == depths[first] - depths[second]
                ? second : parent;
            terminal[parent] = false;
        }
        soleValue = new uint[parents.length];
        soleValue[] = absent;
        foreach (value; 0 .. valueCount)
        {
            if (!acceptsValue(cast(uint) value))
                continue;
            for (auto node = valueNode(cast(uint) value);; node = parents[node])
            {
                if (soleValue[node] == mixed)
                    break;
                soleValue[node] = soleValue[node] == absent ? cast(uint) value : mixed;
                if (node == 0)
                    break;
            }
        }
    }

    size_t valueCount() const { return hasLeafMap ? leaf.length : parents.length; }
    package bool acceptsValue(uint value) const
    {
        if (value >= valueCount)
            return false;
        // Location stores only RAM and the placements below Swap.
        return dimension != DimensionId.location ||
            (value != 0 && (parents[value] != 0 || names[value] == "RAM"));
    }

    uint valueNode(uint value) const { return hasLeafMap ? leaf[value] : value; }

    uint ancestor(uint node, uint depth) const
    {
        while (depths[node] > depth)
            node = depths[jumps[node]] >= depth ? jumps[node] : parents[node];
        return node;
    }
}

unittest // Jump lookup agrees with walking parents, for chains and branching trees.
{
    import std.random : Random, uniform;

    auto random = Random(23);
    foreach (chain; [false, true])
    {
        Hierarchy h;
        h.parents = new uint[10_001];
        foreach (uint node; 1 .. 10_001)
            h.parents[node] = chain ? node - 1 : uniform(0U, node, random);
        h.prepare();
        foreach (uint node; 1 .. 10_001)
        {
            uint depth = uniform(0U, h.depths[node] + 2, random);
            uint expected = node;
            while (h.depths[expected] > depth)
                expected = h.parents[expected];
            assert(h.ancestor(node, depth) == expected);
        }
    }
}

struct Factor
{
    DimensionId[] dimensions;
    uint[][dimensionCount] columns;
    long[] fair;
    long[] represented;
    /// Bytes taken off each row's measured size to fit the block, or empty.
    long[] reduced;

    Bytes bytes(size_t row) const { return [fair[row], represented[row]]; }
}

struct Block
{
    string source;
    Bytes totals;
    Factor[] factors;
    uint[dimensionCount] owner;
}

struct Process
{
    string program;
    string comm;
    ulong ppid;
    ulong uid;
    bool hasUid;
    string unit;
    long rssBytes;
    long swapRefBytes;
}

final class Model
{
    string capturedAt;
    string[] provenance;
    Dimension[dimensionCount] dimensions;
    Hierarchy[hierarchyCount] hierarchies;
    Block[] blocks;
    Process[ulong] processes;
    ulong[] pidValues;
    uint ram;
}

/// Format a decoded wire string for display, preserving invalid bytes as %HH.
string displayText(string text)
{
    import std.array : appender;
    import std.utf : decode, UTFException;

    auto rendered = appender!string();
    size_t copied;
    for (size_t i; i < text.length;)
    {
        if (cast(ubyte) text[i] < 0x80)
        {
            ++i;
            continue;
        }
        auto end = i;
        try
            decode(text, end);
        catch (UTFException)
        {
            enum hex = "0123456789ABCDEF";
            auto byteValue = cast(ubyte) text[i];
            rendered.put(text[copied .. i]);
            rendered.put('%');
            rendered.put(hex[byteValue >> 4]);
            rendered.put(hex[byteValue & 15]);
            copied = end = i + 1;
        }
        i = end;
    }
    if (!copied)
        return text;
    rendered.put(text[copied .. $]);
    return rendered.data;
}
