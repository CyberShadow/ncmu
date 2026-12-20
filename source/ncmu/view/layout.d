module ncmu.view.layout;

import ncmu.model.v2 : Node;

enum Marker { leaf, collapsed, expanded }
enum IntervalMode { tile, leftAlign }

struct Measure
{
    long function(Node) value;
    Node[] function(Node) children;
    size_t function(Node) siblingIndex;
    IntervalMode intervals;
}

immutable Measure byteMeasure = Measure(
    node => node.bytes, node => node.children, node => node.siblingIndex, IntervalMode.tile);
immutable Measure rssMeasure = Measure(
    node => node.rss, node => node.childrenByRss, node => node.rssSiblingIndex, IntervalMode.leftAlign);

struct Expansion
{
    private struct Entry
    {
        Node node;
        bool open;
        size_t[] shown;
    }

    private Entry[string] entries;

    version (unittest)
    {
        size_t heapPushes;
        size_t nodeVisits;
        size_t rowsUsed;
    }

    void fold(string key)
    {
        entries[key].open = false;
    }

    void showPrefix(Node node, size_t limit, Measure measure = byteMeasure)
    {
        import std.algorithm : min;

        auto entry = &entries.require(node.key, Entry(node));
        assert(entry.node is node, "duplicate node key in expansion: " ~ node.key);
        auto count = measure.children(node).length;
        auto prefix = new size_t[min(limit, count)];
        foreach (i, ref index; prefix)
            index = i;
        include(*entry, prefix, count);
    }

    void reveal(Node root, Node child, Measure measure)
    {
        import std.algorithm : canFind;

        for (; child !is root; child = child.parent)
        {
            auto parent = child.parent;
            auto index = measure.siblingIndex(child);
            auto children = measure.children(parent);
            assert(children[index] is child);
            auto entry = &entries.require(parent.key, Entry(parent));
            assert(entry.node is parent, "duplicate node key in expansion: " ~ parent.key);
            entry.open = true;
            if (!entry.shown.canFind(index))
                include(*entry, [index], children.length);
        }
    }

    private static void include(ref Entry entry, size_t[] added, size_t count)
    {
        import std.algorithm : sort, uniq;
        import std.array : array;

        entry.open = true;
        entry.shown = (entry.shown ~ added).sort().uniq.array;
        if (entry.shown.length + 1 == count)
        {
            size_t missing;
            foreach (index; entry.shown)
            {
                if (index != missing)
                    break;
                ++missing;
            }
            entry.shown ~= missing;
            entry.shown.sort();
        }
    }
}

// Reserved identity suffix, using the same separator and escape conventions as the loader.
enum moreSuffix = "\x1f\x1d+more";

struct Row
{
    Node node;
    Node parent;
    int depth;
    ulong guides;
    bool lastSibling;
    Marker marker;
    long start = -1;
    long end = -1;
    long parentStart;
    long parentEnd;
    long bytes;
    const(long)[] comp;
    size_t hiddenCount;
    const(size_t)[] shownChildren; // Sorted child indexes for a paging row.

    string key() const
    {
        return node is null ? parent.key ~ moreSuffix : node.key;
    }

    string name() const
    {
        import std.format : format;

        return node is null ? format("+%s more", hiddenCount) : node.name;
    }
}

struct Layout
{
    Row[] rows;
    int[string] visible;
    version (unittest)
    {
        size_t nodeVisits;
    }
}

private struct Parent
{
    Node[] children;
    int depth;
    size_t[] shown;
    // Forced candidates enter as false and become true on acceptance.
    bool[size_t] selected;
}

private struct Candidate
{
    Parent* parent;
    size_t index;
    long value;
    bool forced;
    size_t order;
}

private bool lowerPriority(Candidate a, Candidate b)
{
    if (a.forced != b.forced)
        return a.forced < b.forced;
    if (a.value != b.value)
        return a.value < b.value;
    if (a.parent.depth != b.parent.depth)
        return a.parent.depth > b.parent.depth;
    if (a.index != b.index)
        return a.index > b.index;
    return a.order > b.order;
}

private struct AutoExpansion
{
    import std.container : Array, BinaryHeap;

    Node root;
    uint height;
    int maxAutoDepth;
    Measure measure;
    Node[Node] pinnedChild;

    Expansion result;
    size_t rowsUsed;
    size_t pushOrder;
    Parent*[Node] parents;
    Array!Candidate storage;
    BinaryHeap!(Array!Candidate, lowerPriority) queue;

    void push(Parent* parent, size_t index, bool forced)
    {
        if (forced)
            parent.selected[index] = false;
        auto value = measure.value(parent.children[index]);
        queue.insert(Candidate(parent, index, value, forced, pushOrder++));
        version (unittest)
            ++result.heapPushes;
    }

    void pushNext(Parent* parent, size_t index)
    {
        while (index < parent.children.length && index in parent.selected)
            ++index;
        if (index < parent.children.length)
            push(parent, index, false);
    }

    void display(Node node, int depth)
    {
        import std.algorithm : max;

        version (unittest)
            ++result.nodeVisits;
        auto children = measure.children(node);
        if (children.length == 0)
            return;

        auto parent = new Parent(children, depth);
        parents[node] = parent;

        size_t forcedCount;
        bool autoExpand;
        bool measured = measure.value(node) >= 0;
        if (node is root)
        {
            // At H=1 the mandatory floor and its remainder can take two rows.
            forcedCount = children.length <= max(1, height / 2)
                ? children.length : max(1, height / 3);
            autoExpand = true;
        }
        else
            autoExpand = depth < maxAutoDepth;

        foreach (i; 0 .. forcedCount)
            push(parent, i, true);
        if (auto pin = node in pinnedChild)
        {
            auto index = measure.siblingIndex(*pin);
            assert(children[index] is *pin);
            if (index >= forcedCount)
                push(parent, index, true);
        }
        if (measured && autoExpand)
            pushNext(parent, forcedCount);
    }

    void choose()
    {
        while (!queue.empty)
        {
            auto candidate = queue.front;
            queue.removeFront();
            auto parent = candidate.parent;
            auto index = candidate.index;
            if (parent.selected.get(index, false))
            {
                assert(!candidate.forced);
                pushNext(parent, index + 1);
                continue;
            }

            auto shown = parent.shown.length;
            auto count = parent.children.length;
            // The final child replaces the already-charged remainder row.
            size_t cost = shown == 0 && count > 1 ? 2 : shown + 1 == count && shown > 0 ? 0 : 1;
            if (!candidate.forced && cost > 0 && rowsUsed + cost > height)
                continue;

            parent.shown ~= index;
            parent.selected[index] = true;
            rowsUsed += cost;
            display(parent.children[index], parent.depth + 1);
            if (!candidate.forced)
                pushNext(parent, index + 1);
            else if (parent.shown.length + 1 == count)
            {
                size_t last;
                while (parent.selected.get(last, false))
                    ++last;
                if (last !in parent.selected)
                    push(parent, last, true);
            }
        }
    }
}

private struct Flattener
{
    const(Expansion)* expansion;
    Measure measure;
    string rootKey;
    Layout result;

    void register(string key)
    {
        assert(key != rootKey && key !in result.visible, "duplicate visible row key: " ~ key);
        result.visible[key] = cast(int) result.rows.length;
    }

    auto expansionFor(Node node)
    {
        auto entry = node.key in expansion.entries;
        assert(entry is null || entry.node is node, "duplicate node key in expansion: " ~ node.key);
        return entry;
    }

    void emit(Node parent, int depth, const(size_t)[] shown, long start, long end, ulong guides)
    {
        auto children = measure.children(parent);
        auto hidden = children.length - shown.length;
        assert(hidden != 1);
        long offset = start;
        long remainingBytes = parent.bytes;
        auto remainingComp = hidden > 0 ? parent.comp.dup : null;
        bool tiled = measure.intervals == IntervalMode.tile;
        foreach (position, index; shown)
        {
            version (unittest)
                ++result.nodeVisits;
            auto node = children[index];
            register(node.key);
            auto descendants = expansionFor(node);
            bool expanded = descendants !is null && descendants.open;
            auto value = measure.value(node);
            Row row;
            row.node = node;
            row.parent = parent;
            row.depth = depth + 1;
            row.guides = guides;
            row.lastSibling = position + 1 == shown.length && hidden == 0;
            row.marker = expanded ? Marker.expanded : measure.children(node).length ? Marker.collapsed : Marker.leaf;
            row.parentStart = start;
            row.parentEnd = end;
            if (value >= 0)
            {
                row.start = offset;
                row.end = offset + value;
            }
            row.bytes = node.bytes;
            row.comp = node.comp;
            result.rows ~= row;

            if (tiled)
                offset = row.end;
            if (hidden > 0)
            {
                remainingBytes -= node.bytes;
                foreach (i, ref amount; remainingComp)
                    amount -= node.comp[i];
            }
            ulong childGuides = guides;
            if (!row.lastSibling && depth < ulong.sizeof * 8)
                childGuides |= 1UL << depth;
            // RSS passes the measured ancestor's start through unmeasured rows.
            if (expanded)
                emit(node, depth + 1, descendants.shown, tiled ? row.start : start, row.end, childGuides);
        }
        if (hidden > 0)
        {
            Row row;
            row.parent = parent;
            row.depth = depth + 1;
            row.guides = guides;
            row.lastSibling = true;
            row.parentStart = start;
            row.parentEnd = end;
            if (tiled)
            {
                row.start = offset;
                row.end = end;
            }
            row.bytes = remainingBytes;
            row.comp = remainingComp;
            row.hiddenCount = hidden;
            row.shownChildren = shown;
            register(row.key);
            result.rows ~= row;
        }
    }
}

/// Greedy selection requires a nonincreasing measure along edges with a value
/// at both ends. An unmeasured node admits only forced children from the root
/// floor or the pin.
Expansion autoExpand(Node root, uint height, int nameColumnWidth,
    Node pin = null, Measure measure = byteMeasure)
{
    import std.algorithm : clamp, sort;

    assert(height > 0);
    AutoExpansion builder;
    builder.root = root;
    builder.height = height;
    builder.maxAutoDepth = clamp((nameColumnWidth - 12) / 2, 2, 6);
    builder.measure = measure;
    builder.queue = typeof(builder.queue)(builder.storage);

    if (pin !is null)
        for (auto child = pin; child !is root; child = child.parent)
        {
            version (unittest)
                ++builder.result.nodeVisits;
            assert(child.parent !is null, "pin must be inside the view root");
            builder.pinnedChild[child.parent] = child;
        }

    builder.display(root, 0);
    builder.choose();
    foreach (node, parent; builder.parents)
        if (parent.shown.length)
        {
            assert(node.key !in builder.result.entries, "duplicate expanded node key: " ~ node.key);
            parent.shown.sort();
            builder.result.entries[node.key] = Expansion.Entry(node, true, parent.shown);
        }
    version (unittest)
        builder.result.rowsUsed = builder.rowsUsed;
    return builder.result;
}

Layout flatten(Node root, ref const Expansion expansion, Measure measure = byteMeasure)
{
    auto flattener = Flattener(&expansion, measure, root.key);
    if (auto entry = flattener.expansionFor(root))
        flattener.emit(root, 0, entry.shown, 0, measure.value(root), 0);
    return flattener.result;
}

version (unittest)
{
    private Node testLeaf(string name, long first, long second = 0)
    {
        auto node = new Node;
        node.name = node.key = name;
        node.bytes = first + second;
        node.comp = [first, second];
        return node;
    }

    private Node testParent(string name, Node[] children...)
    {
        import std.algorithm : sort;

        auto node = testLeaf(name, 0);
        node.children = children.dup;
        node.children.sort!((a, b) => a.bytes != b.bytes ? a.bytes > b.bytes : a.name < b.name);
        foreach (i, child; node.children)
        {
            child.parent = node;
            child.siblingIndex = i;
            node.bytes += child.bytes;
            foreach (slot, amount; child.comp)
                node.comp[slot] += amount;
        }
        return node;
    }

    private Layout autoLayout(Node root, uint height, int width, Node pin = null,
        Measure measure = byteMeasure)
    {
        auto expansion = autoExpand(root, height, width, pin, measure);
        auto result = flatten(root, expansion, measure);
        assert(expansion.rowsUsed == result.rows.length);
        return result;
    }

    private void checkTiling(Node root, Layout result)
    {
        import ncmu.model.palette : typePalette;
        import ncmu.view.bars : alignedRuns, mapPosition, renderRuns;

        long[Node] starts;
        long[Node] ends;
        long[Node] nextStart;
        int[Node] nextEighth;
        starts[root] = 0;
        ends[root] = root.bytes;
        auto type = typePalette[0];
        enum width = 13;
        foreach (row; result.rows)
        {
            assert(row.parentStart == starts[row.parent]);
            assert(row.parentEnd == ends[row.parent]);
            assert(row.start == nextStart.get(row.parent, row.parentStart));
            assert(row.end == row.start + row.bytes);

            auto left = mapPosition(row.start, width * 8, root.bytes);
            auto right = mapPosition(row.end, width * 8, root.bytes);
            auto runs = alignedRuns(width, root.bytes, row.start, row.end, row.parentStart,
                row.parentEnd, [row.bytes], [type], false);
            int position;
            bool painted;
            foreach (run; runs)
            {
                if (run.color == type.color)
                {
                    painted = true;
                    if (left != right)
                    {
                        assert(position == nextEighth.get(row.parent, cast(int) left));
                        assert(run.end == right);
                    }
                    else
                        assert(run.end == position + 1);
                }
                position = run.end;
            }
            assert(painted == (row.bytes > 0));
            bool cellPainted;
            foreach (cell; renderRuns(runs))
                if (cell.bg == type.color || (cell.glyph != ' ' && cell.fg == type.color))
                    cellPainted = true;
            assert(cellPainted == (row.bytes > 0));
            nextEighth[row.parent] = cast(int) right;
            nextStart[row.parent] = row.end;

            if (row.marker == Marker.expanded)
            {
                starts[row.node] = row.start;
                ends[row.node] = row.end;
            }
            if (row.lastSibling)
                assert(row.end == row.parentEnd);
        }
    }
}

unittest
{
    import std.algorithm : max, min;
    import std.conv : to;
    import std.random : Mt19937, uniform;

    auto random = Mt19937(139);
    size_t names;
    Node makeTree(int depth)
    {
        auto name = to!string(names++);
        if (depth == 5 || (depth > 0 && uniform(0, 3, random) == 0))
            return testLeaf(name, uniform(0, 45, random), uniform(0, 25, random));

        Node[] children;
        foreach (i; 0 .. uniform(1, 7, random))
            children ~= makeTree(depth + 1);
        return testParent(name, children);
    }

    bool sawAuto, sawHidden, sawCostTwoException;
    foreach (sample; 0 .. 16)
    {
        auto root = makeTree(0);
        foreach (height; 2U .. 36)
        {
            int width = sample % 2 == 0 ? 16 : 20;
            int depthLimit = (width - 12) / 2;
            auto expansion = autoExpand(root, height, width);
            auto result = flatten(root, expansion);
            assert(expansion.rowsUsed == result.rows.length);
            assert(result.rows.length <= height);
            checkTiling(root, result);

            int[Node] depths;
            depths[root] = 0;
            size_t[Node] shown;
            size_t floor = root.children.length <= max(1U, height / 2)
                ? root.children.length : max(1U, height / 3);
            long smallestAuto = long.max;
            foreach (row; result.rows)
            {
                if (row.node is null)
                {
                    assert(row.hiddenCount >= 2);
                    continue;
                }

                assert(row.depth <= depthLimit);
                depths[row.node] = row.depth;
                assert(row.node is row.parent.children[shown[row.parent]++]);
                // A last child admitted for zero rows does not compete for
                // the row budget, including when the floor forces it in.
                auto siblings = row.parent.children.length;
                bool replacesRemainder = siblings > 1 && row.node.siblingIndex == siblings - 1;
                if (!replacesRemainder && (row.parent !is root || row.node.siblingIndex >= floor))
                {
                    sawAuto = true;
                    smallestAuto = min(smallestAuto, row.bytes);
                }
            }
            assert(shown.get(root, 0) >= floor);

            foreach (parent, depth; depths)
            {
                auto count = shown.get(parent, 0);
                if (byteMeasure.value(parent) < 0 || depth >= depthLimit || count == parent.children.length)
                    continue;

                sawHidden = true;
                auto candidate = parent.children[count];
                if (candidate.bytes > smallestAuto)
                {
                    sawCostTwoException = true;
                    assert(count == 0 && parent.children.length > 1);
                    assert(expansion.rowsUsed >= height - 1);
                }
            }
        }
    }
    assert(sawAuto && sawHidden && sawCostTwoException);
}

unittest
{
    auto branch = testParent("branch", testLeaf("a", 9, 5), testLeaf("b", 7, 4),
        testLeaf("c", 2, 6), testLeaf("d", 3, 1));
    auto root = testParent("root", branch);

    auto expansion = autoExpand(root, 2, 20);
    auto folded = flatten(root, expansion);
    assert(folded.rows.length == 1 && folded.rows[0].marker == Marker.collapsed);
    checkTiling(root, folded);

    expansion.showPrefix(branch, 1);
    auto opened = flatten(root, expansion);
    assert(opened.rows.length == 3 && opened.rows[0].marker == Marker.expanded);
    assert(opened.rows[1].node is branch.children[0]);
    auto more = opened.rows[2];
    assert(more.parent is branch && more.node is null && more.hiddenCount == 3);
    assert(more.name == "+3 more" && more.key == branch.key ~ moreSuffix);
    assert(more.bytes == 23 && more.comp == [12L, 11L]);
    checkTiling(root, opened);

    expansion.showPrefix(branch, 2);
    auto extended = flatten(root, expansion);
    assert(extended.rows.length == 4 && extended.rows[2].node is branch.children[1]);
    assert(extended.rows[3].hiddenCount == 2 && extended.rows[3].key == more.key);
    checkTiling(root, extended);

    expansion.showPrefix(branch, 3);
    auto promoted = flatten(root, expansion);
    assert(promoted.rows.length == 5 && promoted.rows[$ - 1].node is branch.children[3]);
    assert(promoted.rows[$ - 1].lastSibling);
    checkTiling(root, promoted);

    expansion.fold(branch.key);
    assert(flatten(root, expansion).rows == folded.rows);
    expansion.showPrefix(branch, 1);
    assert(flatten(root, expansion).rows == promoted.rows);

    import std.conv : to;

    Node[] categories;
    foreach (i; 0 .. 8)
        categories ~= testLeaf("category" ~ to!string(i), 8 - i);
    auto top = testParent("top", categories);
    Expansion topExpansion;
    topExpansion.showPrefix(top, 4);
    auto paged = flatten(top, topExpansion);
    assert(paged.rows.length == 5 && paged.rows[$ - 1].hiddenCount == 4);
    foreach (i; 0 .. 4)
        assert(paged.rows[i].node is top.children[i]);
    checkTiling(top, paged);
}

unittest
{
    import std.conv : to;

    auto grandchild = testLeaf("grandchild", 1);
    auto last = testParent("last", grandchild);
    Node[] children;
    foreach (i; 0 .. 8)
        children ~= testLeaf("sibling" ~ to!string(i), 9 - i);
    auto branch = testParent("branch", children ~ last);
    auto root = testParent("root", branch);

    auto expansion = autoExpand(root, 2, 20);
    expansion.showPrefix(branch, 8);
    expansion.showPrefix(last, 1);
    auto opened = flatten(root, expansion);
    assert(opened.rows.length == 11);
    assert(opened.rows[$ - 2].node is last && opened.rows[$ - 2].marker == Marker.expanded);
    assert(opened.rows[$ - 1].node is grandchild);
    checkTiling(root, opened);
}

unittest // Equal values favor smaller depth over insertion order and sibling index.
{
    import std.algorithm : map;
    import std.array : array;

    auto deeper = testLeaf("deeper", 10);
    auto a = testParent("a", deeper);
    auto b = testLeaf("b", 10);
    auto c = testLeaf("c", 1);
    auto shallowWins = autoLayout(testParent("root", a, b, c), 3, 20);
    assert(shallowWins.rows.map!(row => row.node).array == [a, b, c]);
}

unittest // Equal values at equal depth favor smaller sibling index over insertion order.
{
    import std.algorithm : map;
    import std.array : array;

    auto a0 = testLeaf("a0", 11);
    auto a1 = testLeaf("a1", 10);
    auto b0 = testLeaf("b0", 10);
    auto a = testParent("a", a0, a1, testLeaf("a2", 1));
    auto b = testParent("b", b0);
    auto c = testLeaf("c", 1);
    auto anchor = testParent("anchor", a, b, c);
    // a0 queues a1 before b is accepted and queues its lower-index child b0.
    auto lowerIndexWins = autoLayout(testParent("root", anchor), 7, 20);
    assert(lowerIndexWins.rows.map!(row => row.node).array == [anchor, a, a0, null, b, b0, c]);
    assert(lowerIndexWins.rows[3].hiddenCount == 2);
}

unittest
{
    auto grandchild = testLeaf("grandchild", 6);
    auto last = testParent("last", grandchild);
    auto branch = testParent("branch", testLeaf("first", 10), last);
    auto root = testParent("root", branch);

    auto result = autoLayout(root, 4, 20);
    assert(result.rows.length == 4 && result.rows[$ - 1].node is grandchild);
    assert(result.rows[2].node is last && result.rows[2].marker == Marker.expanded);
    assert(result.rows[2].lastSibling && result.rows[$ - 1].guides == 0);
    checkTiling(root, result);
}

unittest
{
    auto grandchild = testLeaf("grandchild", 6);
    auto last = testParent("last", grandchild);
    auto branch = testParent("branch", testLeaf("first", 10), last);
    auto root = testParent("root", branch, testLeaf("larger hidden", 8),
        testLeaf("another hidden", 7));

    // The branch's first child fills the budget. The larger root sibling
    // costs one more row, while last can replace the branch's remainder.
    auto expansion = autoExpand(root, 4, 20);
    auto result = flatten(root, expansion);
    assert(result.rows.length == 4 && result.rows[2].node is last);
    assert(result.rows[3].parent is root && result.rows[3].hiddenCount == 2);
    checkTiling(root, result);

    expansion.showPrefix(last, 1);
    auto opened = flatten(root, expansion);
    assert(opened.rows.length == 5 && opened.rows[3].node is grandchild);
    assert(opened.rows[4].parent is root && opened.rows[4].hiddenCount == 2);
    checkTiling(root, opened);
}

unittest
{
    auto target = testLeaf("target", 1);
    auto branch = testParent("branch", testLeaf("other", 2), target);
    auto ancestor = testParent("ancestor", branch);
    auto root = testParent("root", testLeaf("largest", 10), testLeaf("middle", 5), ancestor);
    auto result = autoLayout(root, 2, 16, target);
    assert(result.rows.length == 6);
    assert(result.rows[2].node is ancestor && result.rows[2].marker == Marker.expanded);
    assert(result.rows[3].node is branch && result.rows[3].marker == Marker.expanded);
    assert(result.rows[5].node is target && result.rows[5].depth == 3);
    checkTiling(root, result);

    // A pin can end at a collapsed node without opening it.
    auto folded = autoLayout(root, 2, 16, ancestor);
    assert(folded.rows.length == 3);
    assert(folded.rows[2].node is ancestor && folded.rows[2].marker == Marker.collapsed);
    checkTiling(root, folded);
}

unittest
{
    auto root = testParent("root", testLeaf("a", 10), testLeaf("b", 9), testLeaf("c", 8));
    auto result = autoLayout(root, 1, 16);
    assert(result.rows.length == 2);
    assert(result.rows[0].node is root.children[0] && result.rows[1].hiddenCount == 2);
    checkTiling(root, result);
}

unittest
{
    auto a = testLeaf("a", 19, 1);
    auto b = testLeaf("b", 3, 7);
    auto missing = testLeaf("missing", 2, 3);
    auto other = testLeaf("other", 1, 3);
    auto branch = testParent("branch", a, b, missing, other);
    auto root = testParent("root", branch);
    a.rss = 21;
    b.rss = 26;
    branch.rss = root.rss = 35;
    branch.childrenByRss = [b, a, missing, other];
    root.childrenByRss = [branch];
    foreach (i, child; branch.childrenByRss)
        child.rssSiblingIndex = i;

    auto result = autoLayout(root, 4, 20, null, rssMeasure);
    assert(result.rows.length == 4);
    assert(result.rows[1].node is b && result.rows[1].start == 0 && result.rows[1].end == 26);
    assert(result.rows[2].node is a && result.rows[2].start == 0 && result.rows[2].end == 21);
    auto more = result.rows[3];
    assert(more.hiddenCount == 2 && more.start == -1 && more.end == -1);
    assert(more.bytes == 9 && more.comp == [3L, 6L]);

    auto full = autoLayout(root, 5, 20, null, rssMeasure);
    assert(full.rows.length == 5);
    assert(full.rows[3].node is missing && full.rows[3].start == -1 && full.rows[3].end == -1);

    auto pinned = autoLayout(root, 2, 20, a, rssMeasure);
    assert(pinned.rows.length == 3 && pinned.rows[1].node is a && pinned.rows[2].hiddenCount == 3);
}

unittest // Measured zero outranks a shallower unmeasured candidate.
{
    auto zero = testLeaf("measured zero", 1);
    auto anchor = testParent("anchor", zero);
    auto absent = testLeaf("absent", 1);
    auto other = testLeaf("other", 1);
    auto root = testParent("root", anchor, absent, other);
    root.rss = anchor.rss = 10;
    zero.rss = 0;
    root.childrenByRss = [anchor, absent, other];
    anchor.childrenByRss = [zero];

    auto result = autoLayout(root, 3, 50, null, rssMeasure);
    assert(result.rows.length == 3);
    assert(result.rows[0].node is anchor && result.rows[1].node is zero);
    assert(result.rows[2].parent is root && result.rows[2].hiddenCount == 2);
}

unittest // An unmeasured root keeps its floor but never starts an auto chain.
{
    import std.conv : to;

    Node[] children;
    foreach (i; 0 .. 8)
    {
        auto child = testLeaf("child", 8 - i);
        child.key = child.name ~ i.to!string;
        child.rss = child.bytes;
        children ~= child;
    }
    foreach (count; [6, 7])
    {
        auto root = testParent("root", children[0 .. count]);
        root.childrenByRss = root.children;
        auto result = autoLayout(root, 12, 50, null, rssMeasure);
        auto shown = count == 6 ? 6 : 4;
        assert(result.rows.length == (count == 6 ? 6 : 5));
        foreach (i; 0 .. shown)
            assert(result.rows[i].node is children[i]);
        if (count == 7)
            assert(result.rows[4].parent is root && result.rows[4].hiddenCount == 3);
    }
}

unittest // Reopening an auto-expanded partial branch adds a manual page and keeps descendants open.
{
    import std.algorithm : any, count;
    import std.conv : to;

    auto grandchild = testLeaf("grandchild", 100);
    auto nested = testParent("nested", grandchild);
    Node[] children = [nested];
    foreach (i; 0 .. 20)
        children ~= testLeaf("leaf-" ~ i.to!string, 1);
    auto branch = testParent("branch", children);
    auto root = testParent("root", branch);
    enum height = 4;
    auto expansion = autoExpand(root, height, 24);
    auto rows = flatten(root, expansion).rows;
    assert(rows.any!(row => row.parent is branch && row.hiddenCount > 0));
    assert(rows.any!(row => row.node is grandchild));

    expansion.fold(branch.key);
    assert(!flatten(root, expansion).rows.any!(row => row.parent is branch));
    expansion.showPrefix(branch, 4 * height);
    rows = flatten(root, expansion).rows;
    assert(rows.count!(row => row.parent is branch && row.node !is null) >= 4 * height);
    assert(rows.any!(row => row.node is grandchild));
}

unittest // Duplicate visible keys are diagnosed even when the expansion owner comes later.
{
    import core.exception : AssertError;

    void check(Node root, string diagnostic)
    {
        auto expansion = autoExpand(root, 8, 24);
        string message;
        try
            flatten(root, expansion);
        catch (AssertError error)
            message = error.msg;
        assert(message == diagnostic, message);
    }

    check(testParent("root", testLeaf("shared", 10), testLeaf("shared", 2)),
        "duplicate visible row key: shared");
    check(testParent("root", testLeaf("shared", 10), testParent("shared", testLeaf("child", 2))),
        "duplicate node key in expansion: shared");
}

unittest
{
    import std.algorithm : map;
    import std.array : array;
    import std.file : readText;
    import std.json : JSONValue, parseJSON;
    import ncmu.model.json_v2 : parseModel;
    import ncmu.model.v2 : Axis, TreeId;
    import ncmu.model.palette : MUTED, TRACK;
    import ncmu.view.bars : BarCell, renderRuns, rssRuns;

    auto document = parseJSON(readText("tests/fixtures/model-v2.json"));
    document["trees"]["ram"]["processes_ppid_fair"] = parseJSON(`{
        "name": "root", "bytes": 3, "types": {"Kernel": 3}, "rss_bytes": 4,
        "children": [{
            "name": "anchor", "bytes": 3, "types": {"Kernel": 3}, "rss_bytes": 3,
            "children": [{
                "name": "branch", "bytes": 2, "types": {"Kernel": 2}, "rss_bytes": 1,
                "children": [{
                    "name": "gap", "bytes": 2, "types": {"Kernel": 2},
                    "children": [{
                        "name": "large", "bytes": 2, "types": {"Kernel": 2}, "rss_bytes": 100
                    }]
                }]
            }, {
                "name": "sibling", "bytes": 1, "types": {"Kernel": 1}, "role": "outside"
            }]
        }]
    }`);

    auto anchor = &document["trees"]["ram"]["processes_ppid_fair"]["children"].array[0];
    auto gap = &(*anchor)["children"].array[0]["children"].array[0];
    foreach (role; ["remainder", "outside"])
    {
        (*gap)["role"] = JSONValue(role);
        auto root = parseModel(document.toString()).trees[TreeId("ram", Axis.processes)].root;
        auto expansion = autoExpand(root, 5, 50, null, rssMeasure);
        auto collapsed = flatten(root, expansion, rssMeasure);
        assert(collapsed.rows.map!(row => row.name).array == ["anchor", "branch", "gap", "sibling"]);
        auto gapRow = collapsed.rows[2];
        assert(gapRow.marker == Marker.collapsed && gapRow.start == -1 && gapRow.end == -1);
        assert(renderRuns(rssRuns(1, 100, gapRow.start, gapRow.end)) == [BarCell(' ', TRACK, TRACK)]);

        expansion.showPrefix(gapRow.node, 1, rssMeasure);
        auto opened = flatten(root, expansion, rssMeasure);
        assert(opened.rows.map!(row => row.name).array == ["anchor", "branch", "gap", "large", "sibling"]);
        auto large = opened.rows[3];
        assert(large.start == opened.rows[1].start && large.end == large.start + 100);
        assert(large.parentEnd == -1 && renderRuns(rssRuns(1, 100, large.start, large.end))[0].bg == MUTED);

        auto pinned = autoLayout(root, 5, 50, large.node, rssMeasure);
        assert(pinned.rows == opened.rows);
    }
}

unittest
{
    import std.file : readText;
    import ncmu.model.json_v2 : parseModel;
    import ncmu.model.v2 : Accounting, Axis, Grouping, TreeId;

    auto model = parseModel(readText("tests/fixtures/model-v2.json"));
    auto root = model.trees[TreeId("ram", Axis.type, Grouping.parentTree, Accounting.fair)].root;
    auto first = autoLayout(root, 4, 50);
    auto second = autoLayout(root, 4, 50);
    assert(first.rows == second.rows);
    assert(first.rows.length == 4 && first.rows[0].name == "Free");
    assert(first.rows[2].name == "fixture filesystem"
        && first.rows[$ - 1].hiddenCount == 8 && first.rows[$ - 1].bytes == 96);
    checkTiling(root, first);
}

unittest
{
    import std.conv : to;
    import std.stdio : writeln;

    enum uint height = 40;
    auto root = new Node;
    root.children = new Node[10];
    long[] leafComp = [1L];
    size_t nodes = 1;
    foreach (i, ref branch; root.children)
    {
        branch = new Node;
        branch.parent = root;
        branch.key = "\x1f" ~ i.to!string;
        branch.siblingIndex = i;
        branch.children = new Node[i == 9 ? 99_989 : 100_000];
        branch.bytes = branch.children.length;
        branch.comp = [branch.bytes];
        root.bytes += branch.bytes;
        ++nodes;
        foreach (j, ref leaf; branch.children)
        {
            leaf = new Node;
            leaf.parent = branch;
            leaf.key = branch.key ~ '\x1f' ~ j.to!string;
            leaf.siblingIndex = j;
            leaf.bytes = 1;
            leaf.comp = leafComp;
            ++nodes;
        }
    }
    root.comp = [root.bytes];
    assert(nodes == 1_000_000 && root.children[0].children.length == 100_000);

    auto expansion = autoExpand(root, height, 50);
    auto result = flatten(root, expansion);
    writeln("1M-node layout at H=", height, ": ", expansion.heapPushes, " heap pushes, ",
        expansion.nodeVisits, " auto-expansion node visits, ", result.nodeVisits, " flatten node visits");
    assert(expansion.rowsUsed == result.rows.length && result.rows.length == height);
    assert(expansion.heapPushes <= 3 * height);
    assert(expansion.nodeVisits <= 3 * height);
    assert(result.nodeVisits <= 3 * height);
}
