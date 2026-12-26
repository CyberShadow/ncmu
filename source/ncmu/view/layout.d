module ncmu.view.layout;

import ncmu.model.engine : Engine, Node;
import ncmu.model.model : Accounting, HierarchyId;
import ncmu.model.palette : slotCount;

enum Marker { leaf, collapsed, expanded }

struct LayoutContext
{
    Engine engine;
    Accounting accounting;
    int delegate(Node) split;

    long value(Node node) { return node.bytes[accounting]; }
    const(long)[] comp(Node node) { return engine.composition(node, accounting)[]; }
    size_t siblingIndex(Node node) { return node.siblingIndex[accounting]; }

    Node[] children(Node node)
    {
        auto hierarchy = split(node);
        return hierarchy < 0 ? null : engine.children(node, cast(HierarchyId) hierarchy).order[accounting];
    }

    /// The sizeless row listed after the node's children, if it has one.
    Node mark(Node node)
    {
        auto hierarchy = split(node);
        return hierarchy < 0 ? null : engine.children(node, cast(HierarchyId) hierarchy).mark;
    }
}

struct Expansion
{
    private struct Entry
    {
        bool open;
        size_t paged;
        bool[string] extra;
    }

    private struct EntryKey
    {
        string node;
        int split;
    }

    private Entry[EntryKey] entries;

    version (unittest)
    {
        size_t heapPushes;
        size_t nodeVisits;
        size_t rowsUsed;
    }

    void discardSubtree(string key)
    {
        import std.algorithm : startsWith;

        auto prefix = key ~ '\x1f';
        foreach (entry; entries.keys)
            if (entry.node == key || entry.node.startsWith(prefix))
                entries.remove(entry);
    }

    void fold(Node node, int split)
    {
        entries[EntryKey(node.key, split)].open = false;
    }

    /// Open a row that has been open before, keeping what it showed.
    bool reopen(Node node, int split)
    {
        auto entry = EntryKey(node.key, split) in entries;
        if (entry is null)
            return false;
        entry.open = true;
        return true;
    }

    /// Take over the state of the rows that `other` has opened.
    void adopt(Expansion other)
    {
        foreach (key, entry; other.entries)
            entries[key] = entry;
    }

    void showPrefix(Node node, size_t limit, LayoutContext context)
    {
        import std.algorithm : max;

        auto entry = &entries.require(EntryKey(node.key, context.split(node)), Entry.init);
        entry.open = true;
        entry.paged = max(entry.paged, limit);
    }

    void reveal(Node root, Node child)
    {
        for (; child !is root; child = child.parent)
        {
            auto entry = &entries.require(EntryKey(child.parent.key, child.step.hierarchy), Entry.init);
            entry.open = true;
            entry.extra[child.key] = true;
        }
    }

    private static size_t[] shownIndexes(const ref Entry entry, Node parent,
        Node[] children, LayoutContext context)
    {
        import std.algorithm : min, sort;

        auto paged = min(entry.paged, children.length);
        auto shown = new size_t[paged];
        foreach (index, ref value; shown)
            value = index;
        foreach (key; entry.extra.byKey)
        {
            auto child = context.engine.resolve(key);
            if (child.key == key && child.parent is parent)
            {
                auto index = context.siblingIndex(child);
                if (index >= paged && index < children.length && children[index] is child)
                    shown ~= index;
            }
        }
        shown.sort();
        if (shown.length + 1 == children.length)
        {
            size_t missing;
            foreach (index; shown)
            {
                if (index != missing)
                    break;
                ++missing;
            }
            shown ~= missing;
            shown.sort();
        }
        return shown;
    }

    /// Visit open entries on this page's current split paths.
    package void eachOpenRow(Node root, LayoutContext context, scope void delegate(Node) visit)
    {
        foreach (key, ref entry; entries)
        {
            if (!entry.open)
                continue;
            auto node = context.engine.resolve(key.node);
            if (context.split(node) != key.split)
                continue;
            auto ancestor = node;
            while (ancestor !is root && context.split(ancestor.parent) == ancestor.step.hierarchy)
                ancestor = ancestor.parent;
            if (ancestor is root)
                visit(node);
        }
    }

    /// Retain the former page's surviving children without increasing its
    /// prefix length. Resolve using each entry's split, including inactive splits.
    void rebind(Engine previous, Engine next, Accounting accounting)
    {
        import std.algorithm : min;

        LayoutContext oldContext = LayoutContext(previous, accounting);
        foreach (key; entries.keys)
        {
            auto parent = next.resolve(key.node);
            auto hierarchy = cast(HierarchyId) key.split;
            if (parent.key != key.node)
            {
                entries.remove(key);
                continue;
            }

            auto entry = &entries[key];
            bool[string] surviving;
            if (entry.open)
            {
                auto children = next.children(parent, hierarchy).order[accounting];
                auto oldParent = previous.resolve(key.node);
                auto oldChildren = previous.children(oldParent, hierarchy).order[accounting];
                auto paged = min(entry.paged, children.length);
                foreach (index; shownIndexes(*entry, oldParent, oldChildren, oldContext))
                {
                    auto oldKey = oldChildren[index].key;
                    auto child = next.resolve(oldKey);
                    if (child.key == oldKey && child.siblingIndex[accounting] >= paged)
                        surviving[oldKey] = true;
                }
            }
            else
                foreach (oldKey; entry.extra.byKey)
                    if (next.resolve(oldKey).key == oldKey)
                        surviving[oldKey] = true;
            entry.extra = surviving;
        }
    }

}

// Reserved suffix outside the row-key segment alphabet.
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
    bool marked;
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
    LayoutContext context;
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
        auto value = context.value(parent.children[index]);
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

    // The view root's Location rows only partition the total. RAM is laid out
    // like a root, and Swap starts folded.
    bool isPlace(const Node node) const
    {
        return root.parent is null && node.parent is root && node.step.hierarchy == HierarchyId.location;
    }

    void display(Node node, int depth)
    {
        import std.algorithm : max, min;

        version (unittest)
            ++result.nodeVisits;
        auto place = isPlace(node);
        if (place && node.step.node != context.engine.model.ram && node !in pinnedChild)
            return;
        auto children = context.children(node);
        if (children.length == 0)
            return;

        auto mark = context.mark(node);
        auto parent = new Parent(children, depth, mark !is null);
        parents[node] = parent;

        size_t forcedCount;
        bool autoExpand;
        // At H=1 the mandatory floor and its remainder can take two rows.
        size_t floorOf(uint rows)
        {
            return children.length <= max(1, rows / 2) ? children.length : max(1, rows / 3);
        }
        if (node is root)
        {
            // The mark takes a row of the view.
            forcedCount = floorOf(height - min(height, parent.marked));
            autoExpand = true;
        }
        else
        {
            autoExpand = depth < maxAutoDepth;
            auto places = cast(uint) context.children(root).length;
            if (place && height >= places + 2)
                forcedCount = floorOf(height - places);
        }

        foreach (i; 0 .. forcedCount)
            push(parent, i, true);
        if (auto pin = node in pinnedChild)
        {
            auto index = context.siblingIndex(*pin);
            if (index >= forcedCount && index < children.length && children[index] is *pin)
                push(parent, index, true);
            // The mark shows whenever its parent is open, so open the parent.
            else if (*pin is mark && forcedCount == 0)
                push(parent, 0, true);
        }
        if (autoExpand)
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
            cost += shown == 0 && parent.marked;
            if (!candidate.forced && cost > 0 && rowsUsed + cost > height)
                continue;

            parent.shown ~= index;
            parent.selected[index] = true;
            rowsUsed += cost;
            auto child = parent.children[index];
            display(child, isPlace(child) ? parent.depth : parent.depth + 1);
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
    LayoutContext context;
    Layout result;

    void register(string key)
    {
        assert(key !in result.visible, "duplicate visible row key: " ~ key);
        result.visible[key] = cast(int) result.rows.length;
    }

    auto expansionFor(Node node)
    {
        return Expansion.EntryKey(node.key, context.split(node)) in expansion.entries;
    }

    void emit(Node parent, int depth, const ref Expansion.Entry entry, long start, long end, ulong guides)
    {
        auto children = context.children(parent);
        auto shown = Expansion.shownIndexes(entry, parent, children, context);
        auto hidden = children.length - shown.length;
        assert(hidden != 1);
        long offset = start;
        auto mark = context.mark(parent);
        foreach (position, index; shown)
        {
            version (unittest)
                ++result.nodeVisits;
            auto node = children[index];
            register(node.key);
            auto descendants = expansionFor(node);
            auto hasChildren = context.children(node).length != 0;
            bool expanded = hasChildren && descendants !is null && descendants.open;
            auto value = context.value(node);
            Row row;
            row.node = node;
            row.parent = parent;
            row.depth = depth + 1;
            row.guides = guides;
            row.lastSibling = position + 1 == shown.length && hidden == 0 && mark is null;
            row.marker = expanded ? Marker.expanded : hasChildren ? Marker.collapsed : Marker.leaf;
            row.parentStart = start;
            row.parentEnd = end;
            row.start = offset;
            row.end = offset + value;
            row.bytes = value;
            row.comp = context.comp(node);
            result.rows ~= row;
            offset = row.end;

            ulong childGuides = guides;
            if (!row.lastSibling && depth < ulong.sizeof * 8)
                childGuides |= 1UL << depth;
            if (expanded)
                emit(node, depth + 1, *descendants, row.start, row.end, childGuides);
        }
        if (hidden > 0)
        {
            Row row;
            row.parent = parent;
            row.depth = depth + 1;
            row.guides = guides;
            row.lastSibling = mark is null;
            row.parentStart = start;
            row.parentEnd = end;
            row.start = offset;
            row.end = end;
            auto composition = new long[slotCount];
            size_t nextShown;
            foreach (i, child; children)
            {
                if (nextShown < shown.length && i == shown[nextShown])
                {
                    ++nextShown;
                    continue;
                }
                row.bytes += context.value(child);
                foreach (slot, bytes; context.comp(child))
                    composition[slot] += bytes;
            }
            row.comp = composition;
            row.hiddenCount = hidden;
            row.shownChildren = shown;
            register(row.key);
            result.rows ~= row;
        }
        if (mark !is null)
        {
            Row row;
            row.node = mark;
            row.parent = parent;
            row.depth = depth + 1;
            row.guides = guides;
            row.lastSibling = true;
            row.marker = Marker.leaf;
            row.start = row.end = row.parentEnd = end;
            row.parentStart = start;
            row.comp = context.comp(mark);
            register(mark.key);
            result.rows ~= row;
        }
    }
}

Expansion autoExpand(Node root, uint height, int nameColumnWidth,
    LayoutContext context, Node pin = null)
{
    import std.algorithm : clamp;

    assert(height > 0);
    if (height == 1 && pin is null)
    {
        Expansion result;
        version (unittest) result.rowsUsed = 1;
        return result;
    }
    AutoExpansion builder;
    builder.root = root;
    builder.height = height - 1;
    builder.maxAutoDepth = clamp((nameColumnWidth - 12) / 2, 2, 6);
    builder.context = context;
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
            auto entry = &builder.result.entries.require(Expansion.EntryKey(node.key, context.split(node)),
                Expansion.Entry.init);
            entry.open = true;
            import std.algorithm : sort;
            parent.shown.sort();
            foreach (index; parent.shown)
                if (index == entry.paged)
                    ++entry.paged;
                else
                    entry.extra[parent.children[index].key] = true;
        }
    version (unittest)
        builder.result.rowsUsed = builder.rowsUsed + 1;
    return builder.result;
}

Layout flatten(Node root, ref const Expansion expansion, LayoutContext context)
{
    auto flattener = Flattener(&expansion, context);
    auto entry = flattener.expansionFor(root);
    auto hasChildren = context.children(root).length != 0;
    bool open = hasChildren && entry !is null && entry.open;
    auto bytes = context.value(root);
    flattener.register(root.key);
    Row row;
    row.node = root;
    row.marker = open ? Marker.expanded : hasChildren ? Marker.collapsed : Marker.leaf;
    row.start = 0;
    row.end = row.parentEnd = row.bytes = bytes;
    row.comp = context.comp(root);
    flattener.result.rows ~= row;
    if (open)
        flattener.emit(root, 0, *entry, 0, bytes, 0);
    return flattener.result;
}

version (unittest)
{
    private struct PathMass
    {
        string[] path;
        long[2] comp;
    }

    private auto modelFromPaths(PathMass[] paths)
    {
        import ncmu.model.model : Block, DimensionId, Factor, Model;

        auto model = new Model;
        auto type = &model.hierarchies[HierarchyId.type];
        auto location = &model.hierarchies[HierarchyId.location];
        auto file = &model.hierarchies[HierarchyId.file];
        foreach (i, ref hierarchy; model.hierarchies)
            hierarchy.dimension = i == HierarchyId.program ? DimensionId.process : cast(DimensionId) i;
        type.parents = [uint.max];
        type.names = [""];
        location.parents = [uint.max, 0];
        location.names = ["", "RAM"];
        file.parents = [uint.max, 0, 0];
        file.names = ["", "First", "Second"];
        model.ram = 1;

        uint[string] ids;
        Factor factor;
        factor.dimensions = [DimensionId.type, DimensionId.location, DimensionId.file];
        Block block;
        foreach (entry; paths)
        {
            uint parent;
            string key;
            foreach (name; entry.path)
            {
                key ~= "\x1f" ~ name;
                auto id = ids.require(key, cast(uint) type.parents.length);
                if (id == type.parents.length)
                {
                    type.parents ~= parent;
                    type.names ~= name;
                }
                parent = id;
            }
            foreach (slot, bytes; entry.comp)
            {
                if (bytes == 0)
                    continue;
                factor.columns[DimensionId.type] ~= parent;
                factor.columns[DimensionId.location] ~= model.ram;
                factor.columns[DimensionId.file] ~= cast(uint) slot + 1;
                factor.fair ~= bytes;
                factor.represented ~= bytes;
                block.totals[Accounting.fair] += bytes;
                block.totals[Accounting.represented] += bytes;
            }
        }
        foreach (hierarchy; [type, location, file])
        {
            hierarchy.roles.length = hierarchy.parents.length;
            hierarchy.prunedCounts.length = hierarchy.parents.length;
            hierarchy.prepare();
        }
        block.factors = [factor];
        model.blocks = [block];
        return model;
    }

    private LayoutContext pathContext(PathMass[] paths)
    {
        auto engine = new Engine(modelFromPaths(paths), HierarchyId.file);
        return LayoutContext(engine, Accounting.fair, (Node) => HierarchyId.type);
    }

    private void checkTiling(Node root, Layout layout)
    {
        import ncmu.model.palette : typePalette;
        import ncmu.view.bars : alignedRuns, mapPosition, renderRuns;

        auto rootRow = layout.rows[0];
        assert(rootRow.node is root && rootRow.depth == 0 && rootRow.parent is null);
        assert(rootRow.start == 0 && rootRow.end == root.bytes[Accounting.fair]);
        assert(rootRow.parentStart == rootRow.start && rootRow.parentEnd == rootRow.end);

        long[Node] starts, ends, nextStart;
        starts[root] = rootRow.start;
        ends[root] = rootRow.end;
        auto type = typePalette[0];
        enum width = 13;
        foreach (row; layout.rows[1 .. $])
        {
            assert(row.parentStart == starts[row.parent]);
            assert(row.parentEnd == ends[row.parent]);
            assert(row.start == nextStart.get(row.parent, row.parentStart));
            assert(row.end == row.start + row.bytes);
            if (row.lastSibling)
                assert(row.end == row.parentEnd);

            auto left = mapPosition(row.start, width * 8, rootRow.bytes);
            auto right = mapPosition(row.end, width * 8, rootRow.bytes);
            auto runs = alignedRuns(width, rootRow.bytes, row.start, row.end, row.parentStart,
                row.parentEnd, [row.bytes], [type], false);
            int position;
            bool painted;
            foreach (run; runs)
            {
                if (run.color == type.color)
                {
                    painted = true;
                    if (left != right)
                        assert(position == left && run.end == right);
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

            nextStart[row.parent] = row.end;
            if (row.marker == Marker.expanded)
            {
                starts[row.node] = row.start;
                ends[row.node] = row.end;
            }
        }
    }
}

unittest // Auto-expansion's row count matches the flattened tiling at varying budgets.
{
    import std.conv : to;
    import std.random : Mt19937, uniform;

    auto random = Mt19937(139);
    size_t names;
    PathMass[] paths;
    void makePaths(string[] path)
    {
        if (path.length == 5 || (path.length > 0 && uniform(0, 3, random) == 0))
        {
            paths ~= PathMass(path, [uniform(1L, 45L, random), uniform(0L, 25L, random)]);
            return;
        }
        foreach (_; 0 .. uniform(1, 7, random))
            makePaths(path ~ to!string(names++));
    }

    bool sawHidden;
    foreach (sample; 0 .. 16)
    {
        paths = null;
        makePaths([]);
        auto context = pathContext(paths);
        auto root = context.engine.root();
        foreach (height; 3U .. 36)
        {
            auto width = sample % 2 == 0 ? 16 : 20;
            auto expansion = autoExpand(root, height, width, context);
            auto layout = flatten(root, expansion, context);
            assert(expansion.rowsUsed == layout.rows.length);
            assert(layout.rows.length <= height);
            checkTiling(root, layout);
            foreach (row; layout.rows[1 .. $])
                if (row.node is null)
                {
                    assert(row.hiddenCount >= 2);
                    sawHidden = true;
                }
                else
                    assert(row.depth <= (width - 12) / 2);
        }
    }
    assert(sawHidden);
}

unittest // Paging replaces a singleton remainder and folding preserves the loaded page.
{
    auto context = pathContext([
        PathMass(["branch", "a"], [9, 5]), PathMass(["branch", "b"], [7, 4]),
        PathMass(["branch", "c"], [2, 6]), PathMass(["branch", "d"], [3, 1]),
    ]);
    auto root = context.engine.root();
    auto branch = context.children(root)[0];
    auto expansion = autoExpand(root, 2, 20, context);
    auto folded = flatten(root, expansion, context);
    assert(folded.rows.length == 2 && folded.rows[1].marker == Marker.collapsed);
    checkTiling(root, folded);

    expansion.showPrefix(branch, 1, context);
    auto opened = flatten(root, expansion, context);
    assert(opened.rows.length == 4 && opened.rows[1].marker == Marker.expanded);
    assert(opened.rows[2].name == "a");
    auto more = opened.rows[3];
    assert(more.parent is branch && more.node is null && more.hiddenCount == 3);
    assert(more.name == "+3 more" && more.bytes == 23);
    checkTiling(root, opened);

    expansion.showPrefix(branch, 2, context);
    auto extended = flatten(root, expansion, context);
    assert(extended.rows[3].name == "b");
    assert(extended.rows[4].hiddenCount == 2 && extended.rows[4].key == more.key);
    checkTiling(root, extended);

    expansion.showPrefix(branch, 3, context);
    auto promoted = flatten(root, expansion, context);
    assert(promoted.rows.length == 6 && promoted.rows[$ - 1].name == "d");
    assert(promoted.rows[$ - 1].lastSibling);
    checkTiling(root, promoted);

    expansion.fold(branch, context.split(branch));
    assert(flatten(root, expansion, context).rows == folded.rows);
    expansion.showPrefix(branch, 1, context);
    assert(flatten(root, expansion, context).rows == promoted.rows);
}

unittest // A pin outside the initial page reveals its ancestors without opening the pin.
{
    auto context = pathContext([
        PathMass(["largest"], [10, 0]), PathMass(["middle"], [5, 0]),
        PathMass(["ancestor", "branch", "other"], [2, 0]),
        PathMass(["ancestor", "branch", "target", "inside"], [1, 0]),
    ]);
    auto root = context.engine.root();
    auto ancestor = context.children(root)[$ - 1];
    auto branch = context.children(ancestor)[0];
    auto target = context.children(branch)[$ - 1];
    auto expansion = autoExpand(root, 2, 16, context);
    auto initial = flatten(root, expansion, context);
    assert(target.key !in initial.visible);
    expansion.reveal(root, target);
    auto revealed = flatten(root, expansion, context);
    auto row = revealed.rows[revealed.visible[target.key]];
    assert(row.node is target && row.depth == 3 && row.marker == Marker.collapsed);
    checkTiling(root, revealed);

    auto pinned = autoExpand(root, 2, 16, context, target);
    auto automatic = flatten(root, pinned, context);
    assert(pinned.rowsUsed == automatic.rows.length);
    assert(automatic.rows == revealed.rows);
}

unittest // A wide branch builds full keys only for the rows that are opened.
{
    import std.array : replicate;
    import std.conv : to;

    auto wideName = "\xff%".replicate(30_000);
    PathMass[] paths;
    foreach (i; 0 .. 256)
        paths ~= PathMass([wideName, "child-" ~ i.to!string], [1, 1]);
    auto context = pathContext(paths);
    auto root = context.engine.root();
    auto branch = context.children(root)[0];
    auto children = context.children(branch);
    assert(children.length == 256 && !branch.hasCachedKey);
    foreach (child; children)
        assert(!child.hasCachedKey);

    auto expansion = autoExpand(root, 12, 72, context);
    auto layout = flatten(root, expansion, context);
    size_t cached;
    foreach (child; children)
        cached += child.hasCachedKey;
    assert(cached > 0 && cached <= layout.rows.length && cached < children.length);
    assert(branch.hasCachedKey);
    foreach (row; layout.rows)
        if (row.node !is null)
            assert(context.engine.resolve(row.key) is row.node);
}

unittest // Hidden composition comes from the children when the split changes attribution.
{
    import std.file : readText;
    import ncmu.model.json : parseModel;

    auto model = parseModel(readText("tests/fixtures/model.json"));
    auto engine = new Engine(model, HierarchyId.file);
    auto root = engine.root();
    auto context = LayoutContext(engine, Accounting.fair, (Node) => HierarchyId.unit);
    auto children = context.children(root);
    assert(children.length >= 3);
    Expansion expansion;
    expansion.showPrefix(root, 1, context);
    auto layout = flatten(root, expansion, context);
    auto more = layout.rows[$ - 1];
    assert(more.hiddenCount == children.length - 1);

    long[slotCount] hidden;
    foreach (child; children[1 .. $])
        foreach (slot, bytes; context.comp(child))
            hidden[slot] += bytes;
    bool different;
    foreach (slot, bytes; more.comp)
    {
        different |= context.comp(root)[slot] != context.comp(children[0])[slot] + hidden[slot];
        assert(bytes >= 0);
    }
    assert(different, "The fixture must exercise a change in composition");
    assert(more.comp == hidden[]);
}

unittest // Equal values favor the shallower candidate when only one more row fits.
{
    import std.algorithm : map;
    import std.array : array;

    auto context = pathContext([
        PathMass(["a", "deeper"], [10, 0]), PathMass(["b"], [10, 0]),
        PathMass(["c"], [1, 0]),
    ]);
    auto root = context.engine.root();
    auto expansion = autoExpand(root, 4, 20, context);
    auto layout = flatten(root, expansion, context);
    assert(layout.rows[1 .. $].map!(row => row.name).array == ["a", "b", "c"]);
}

unittest // A final child can replace the paging row after the budget is used.
{
    import std.algorithm : map;
    import std.array : array;

    auto context = pathContext([
        PathMass(["branch", "first"], [10, 0]),
        PathMass(["branch", "last", "grandchild"], [6, 0]),
        PathMass(["larger hidden"], [8, 0]), PathMass(["another hidden"], [7, 0]),
    ]);
    auto root = context.engine.root();
    auto expansion = autoExpand(root, 5, 20, context);
    auto layout = flatten(root, expansion, context);
    assert(layout.rows[1 .. $].map!(row => row.name).array == ["branch", "first", "last", "+2 more"]);
    checkTiling(root, layout);

    expansion.showPrefix(layout.rows[3].node, 1, context);
    auto opened = flatten(root, expansion, context);
    assert(opened.rows[4].name == "grandchild" && opened.rows[5].hiddenCount == 2);
    checkTiling(root, opened);
}

unittest // Reopening a partially paged branch preserves expansions inside it.
{
    import std.algorithm : any, count;
    import std.conv : to;

    PathMass[] paths = [PathMass(["branch", "nested", "grandchild"], [100, 0])];
    foreach (i; 0 .. 20)
        paths ~= PathMass(["branch", "leaf-" ~ i.to!string], [1, 0]);
    auto context = pathContext(paths);
    auto root = context.engine.root();
    auto branch = context.children(root)[0];
    enum height = 5;
    auto expansion = autoExpand(root, height, 24, context);
    auto rows = flatten(root, expansion, context).rows;
    assert(rows.any!(row => row.parent is branch && row.hiddenCount > 0));
    assert(rows.any!(row => row.name == "grandchild"));

    expansion.fold(branch, context.split(branch));
    assert(!flatten(root, expansion, context).rows.any!(row => row.parent is branch));
    expansion.showPrefix(branch, 4 * (height - 1), context);
    rows = flatten(root, expansion, context).rows;
    assert(rows.count!(row => row.parent is branch && row.node !is null) == 4 * (height - 1));
    assert(rows.any!(row => row.name == "grandchild"));
}

unittest // Equal values at the same depth favor the smaller sibling index.
{
    import std.algorithm : map;
    import std.array : array;

    auto context = pathContext([
        PathMass(["anchor", "a", "a0"], [11, 0]),
        PathMass(["anchor", "a", "a1"], [10, 0]),
        PathMass(["anchor", "a", "a2"], [1, 0]),
        PathMass(["anchor", "b", "b0"], [10, 0]),
        PathMass(["anchor", "c"], [1, 0]),
    ]);
    auto root = context.engine.root();
    auto expansion = autoExpand(root, 8, 20, context);
    auto layout = flatten(root, expansion, context);
    assert(layout.rows[1 .. $].map!(row => row.name).array ==
        ["anchor", "a", "a0", "+2 more", "b", "b0", "c"]);
}

unittest // At a one-row budget the only row is the full-span root.
{
    auto context = pathContext([
        PathMass(["a"], [10, 0]), PathMass(["b"], [9, 0]), PathMass(["c"], [8, 0]),
    ]);
    auto root = context.engine.root();
    auto expansion = autoExpand(root, 1, 16, context);
    auto layout = flatten(root, expansion, context);
    assert(expansion.rowsUsed == 1 && layout.rows.length == 1);
    assert(layout.rows[0].marker == Marker.collapsed);
    checkTiling(root, layout);
}

unittest // Automatic layout does bounded row work on a wide fact model.
{
    import std.conv : to;

    PathMass[] paths;
    foreach (branch; 0 .. 10)
        foreach (leaf; 0 .. 410 - branch)
            paths ~= PathMass([branch.to!string, leaf.to!string], [1, 0]);
    auto context = pathContext(paths);
    auto root = context.engine.root();
    enum height = 40;
    auto expansion = autoExpand(root, height, 50, context);
    auto layout = flatten(root, expansion, context);
    assert(expansion.rowsUsed == height && layout.rows.length == height);
    assert(expansion.heapPushes <= 3 * height);
    assert(expansion.nodeVisits <= 3 * height);
    assert(layout.nodeVisits <= 3 * height);
}

unittest // Switching the active child list preserves its independent expansion.
{
    import ncmu.model.json : parseModel;
    import std.algorithm : canFind;
    import std.file : readText;

    auto engine = new Engine(parseModel(readText("tests/fixtures/model.json")));
    auto root = engine.root();
    auto cache = engine.children(root, HierarchyId.type).order[Accounting.fair][0];
    assert(cache.name == "Cached files");
    auto alternate = false;
    auto context = LayoutContext(engine, Accounting.fair,
        (Node node) => alternate && node is cache ? HierarchyId.unit : HierarchyId.type);
    Expansion expansion;
    expansion.showPrefix(root, 1, context);
    expansion.showPrefix(cache, 1, context);
    auto typeRows = flatten(root, expansion, context).rows;
    assert(typeRows[1].marker == Marker.expanded);

    alternate = true;
    auto collapsed = flatten(root, expansion, context).rows;
    assert(collapsed[1].marker == Marker.collapsed);
    assert(!collapsed.canFind!(row => row.parent is cache));
    expansion.showPrefix(cache, 1, context);
    assert(flatten(root, expansion, context).rows[1].marker == Marker.expanded);

    alternate = false;
    assert(flatten(root, expansion, context).rows == typeRows);
    expansion.discardSubtree(cache.key);
    assert(flatten(root, expansion, context).rows[1].marker == Marker.collapsed);
    alternate = true;
    assert(flatten(root, expansion, context).rows[1].marker == Marker.collapsed);
}

unittest // Rebinding a page keeps survivors plus the original number of largest children.
{
    import std.algorithm : map;
    import std.array : array;

    auto before = pathContext([
        PathMass(["branch", "a"], [90, 0]), PathMass(["branch", "b"], [80, 0]),
        PathMass(["branch", "c"], [30, 0]), PathMass(["branch", "d"], [20, 0]),
        PathMass(["branch", "e"], [10, 0]),
    ]);
    auto branch = before.children(before.engine.root())[0];
    auto expansion = autoExpand(before.engine.root(), 2, 20, before);
    expansion.showPrefix(branch, 2, before);

    void checkPage(LayoutContext context, string[] names, long hiddenBytes)
    {
        auto layout = flatten(context.engine.root(), expansion, context);
        assert(layout.rows[2 .. $].map!(row => row.name).array == names);
        auto more = layout.rows[$ - 1];
        assert(more.node is null && more.parent.name == "branch" && more.bytes == hiddenBytes);
        checkTiling(context.engine.root(), layout);
    }

    checkPage(before, ["a", "b", "+3 more"], 60);
    auto next = pathContext([
        PathMass(["branch", "e"], [10, 0]), PathMass(["branch", "c"], [30, 0]),
        PathMass(["branch", "new"], [100, 0]), PathMass(["branch", "b"], [80, 0]),
        PathMass(["branch", "d"], [20, 0]), PathMass(["branch", "a"], [90, 0]),
    ]);
    expansion.rebind(before.engine, next.engine, Accounting.fair);
    checkPage(next, ["new", "a", "b", "+3 more"], 60);

    // Remove the retained extra b. A larger child now displaces a from the top two.
    auto later = pathContext([
        PathMass(["branch", "d"], [20, 0]), PathMass(["branch", "newer"], [110, 0]),
        PathMass(["branch", "a"], [90, 0]), PathMass(["branch", "new"], [100, 0]),
        PathMass(["branch", "c"], [30, 0]), PathMass(["branch", "e"], [10, 0]),
    ]);
    expansion.rebind(next.engine, later.engine, Accounting.fair);
    checkPage(later, ["newer", "new", "a", "+3 more"], 60);

    // b returns below the original page size and must remain hidden.
    auto returned = pathContext([
        PathMass(["branch", "e"], [10, 0]), PathMass(["branch", "b"], [95, 0]),
        PathMass(["branch", "newer"], [110, 0]), PathMass(["branch", "new"], [100, 0]),
        PathMass(["branch", "a"], [90, 0]), PathMass(["branch", "c"], [30, 0]),
        PathMass(["branch", "d"], [20, 0]),
    ]);
    expansion.rebind(later.engine, returned.engine, Accounting.fair);
    checkPage(returned, ["newer", "new", "a", "+4 more"], 155);
}

unittest // An open page survives a live directory temporarily losing all children.
{
    import std.algorithm : map;
    import std.array : array;

    auto before = pathContext([
        PathMass(["dir", "a"], [40, 0]), PathMass(["dir", "b"], [30, 0]),
        PathMass(["dir", "c"], [20, 0]), PathMass(["dir", "d"], [10, 0]),
    ]);
    auto root = before.engine.root();
    auto dir = before.children(root)[0];
    auto expansion = autoExpand(root, 2, 20, before);
    expansion.showPrefix(dir, 2, before);
    assert(flatten(root, expansion, before).rows[2 .. $].map!(row => row.name).array ==
        ["a", "b", "+2 more"]);

    auto empty = pathContext([PathMass(["dir"], [100, 0])]);
    expansion.rebind(before.engine, empty.engine, Accounting.fair);
    root = empty.engine.root();
    auto layout = flatten(root, expansion, empty);
    assert(layout.rows.length == 2 && layout.rows[1].key == dir.key);
    assert(layout.rows[1].marker == Marker.leaf && layout.rows[1].bytes == 100);
    checkTiling(root, layout);

    auto returned = pathContext([
        PathMass(["dir", "a"], [10, 0]), PathMass(["dir", "b"], [20, 0]),
        PathMass(["dir", "c"], [30, 0]), PathMass(["dir", "d"], [40, 0]),
    ]);
    expansion.rebind(empty.engine, returned.engine, Accounting.fair);
    root = returned.engine.root();
    layout = flatten(root, expansion, returned);
    assert(layout.rows[1].marker == Marker.expanded);
    assert(layout.rows[2 .. $].map!(row => row.name).array == ["d", "c", "+2 more"]);
    checkTiling(root, layout);
}

unittest // A folded page keeps live extras but does not retain its former prefix as extras.
{
    import std.algorithm : map;
    import std.array : array;

    auto before = pathContext([
        PathMass(["dir", "a"], [50, 0]), PathMass(["dir", "b"], [40, 0]),
        PathMass(["dir", "c"], [30, 0]), PathMass(["dir", "d"], [20, 0]),
        PathMass(["dir", "extra"], [10, 0]),
    ]);
    auto root = before.engine.root();
    auto dir = before.children(root)[0];
    auto expansion = autoExpand(root, 2, 20, before);
    expansion.showPrefix(dir, 2, before);
    expansion.reveal(root, before.children(dir)[$ - 1]);
    expansion.fold(dir, before.split(dir));

    auto next = pathContext([
        PathMass(["dir", "new"], [60, 0]), PathMass(["dir", "a"], [50, 0]),
        PathMass(["dir", "b"], [40, 0]), PathMass(["dir", "c"], [30, 0]),
        PathMass(["dir", "d"], [20, 0]), PathMass(["dir", "extra"], [10, 0]),
    ]);
    expansion.rebind(before.engine, next.engine, Accounting.fair);
    root = next.engine.root();
    dir = next.children(root)[0];
    auto folded = flatten(root, expansion, next);
    assert(folded.rows.length == 2 && folded.rows[1].marker == Marker.collapsed);

    assert(expansion.reopen(dir, next.split(dir)));
    auto opened = flatten(root, expansion, next);
    assert(opened.rows[2 .. $].map!(row => row.name).array ==
        ["new", "a", "extra", "+3 more"]);
    checkTiling(root, opened);

    expansion.fold(dir, next.split(dir));
    assert(flatten(root, expansion, next).rows == folded.rows);
    assert(expansion.reopen(dir, next.split(dir)));
    assert(flatten(root, expansion, next).rows == opened.rows);
}

unittest // Rebinding an open page still promotes a single remaining child.
{
    import std.algorithm : map;
    import std.array : array;

    auto before = pathContext([
        PathMass(["dir", "a"], [40, 0]), PathMass(["dir", "b"], [30, 0]),
        PathMass(["dir", "c"], [20, 0]), PathMass(["dir", "gone"], [10, 0]),
    ]);
    auto root = before.engine.root();
    auto dir = before.children(root)[0];
    auto expansion = autoExpand(root, 2, 20, before);
    expansion.showPrefix(dir, 2, before);

    auto next = pathContext([
        PathMass(["dir", "new"], [50, 0]), PathMass(["dir", "a"], [40, 0]),
        PathMass(["dir", "b"], [30, 0]), PathMass(["dir", "c"], [20, 0]),
    ]);
    expansion.rebind(before.engine, next.engine, Accounting.fair);
    root = next.engine.root();
    auto layout = flatten(root, expansion, next);
    assert(layout.rows[2 .. $].map!(row => row.name).array == ["new", "a", "b", "c"]);
    checkTiling(root, layout);
}
