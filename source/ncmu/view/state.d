/// Each node remembers its page per split.
module ncmu.view.state;

import std.algorithm : canFind, clamp, count, endsWith, find, max, min, reverse, startsWith;
import ncmu.model.engine : Engine, Node, StepKind;
import ncmu.model.model : Accounting, HierarchyId, Model, Role, displayText;
import ncmu.view.layout : Expansion, LayoutContext, Marker, Row, autoExpand, flatten, moreSuffix;

enum Navigate { up, down, pageUp, pageDown, first, last, toggle, right, enter, left, back }
enum Action { split, cycle, accounting, colour, row }

/// Lowercase a split's label for prose, keeping the hex digits of escaped bytes uppercase.
string lowerLabel(string label)
{
    import std.uni : toLower;
    import std.utf : decode, UTFException;

    string result;
    size_t start;
    for (size_t i; i < label.length;)
    {
        auto end = i;
        try
            decode(label, end);
        catch (UTFException)
        {
            result ~= label[start .. i].toLower ~ displayText(label[i .. i + 1]);
            start = end = i + 1;
        }
        i = end;
    }
    return result ~ label[start .. $].toLower;
}

immutable string[Accounting.max + 1] accountingLabels = ["fair share", "represented"];
struct ViewState
{
    // The rows an opened row's subtree gets even when the list already fills the window.
    private enum minimumSubtreeRows = 6;

    private struct ExpansionKey
    {
        Accounting accounting;
        string root;
        // A page is one focused root's layout under one split.
        int split;
    }

    Accounting accounting;
    Engine engine;
    private string[] roots;
    private string selection;
    private bool revealSelection;
    private bool revealSubtree;
    private int nameWidth;
    private int index;
    private HierarchyId[string] splits;
    private HierarchyId[7] buttons;
    private Expansion[ExpansionKey] expansions;
    private string[] wrappedHelp;
    private int helpWidth;
    private bool helpCanRescan;

    int scroll;
    string message;

    this(const Model model)
    {
        this(new Engine(model));
    }

    this(Engine engine)
    {
        foreach (i, ref hierarchy; engine.model.hierarchies)
            buttons[hierarchy.key[0] - '1'] = cast(HierarchyId) i;
        roots = [""];
        this.engine = engine;
    }

    void rebind(Engine next)
    {
        import std.algorithm : sort;

        HierarchyId[string] previousSplits;
        void remember(Node node)
        {
            for (; node !is null; node = node.parent)
            {
                if (node.key in previousSplits)
                    break;
                auto split = effectiveSplit(node);
                if (split >= 0)
                    previousSplits[node.key] = cast(HierarchyId) split;
            }
        }

        auto selectedKey = selectionNodeKey;
        auto selectedNode = engine.resolve(selectedKey);
        bool pagingSelected = selection != selectedKey;
        auto selectedSplit = pagingSelected ? effectiveSplit(selectedNode) : -1;
        foreach (key; roots)
            remember(engine.resolve(key));
        remember(pagingSelected ? selectedNode : selectedNode.parent);
        auto bound = context();
        foreach (key, ref page; expansions)
            if (key.accounting == accounting)
            {
                auto pageRoot = engine.resolve(key.root);
                if (key.split == effectiveSplit(pageRoot))
                    page.eachOpenRow(pageRoot, bound, &remember);
            }

        auto previous = engine;
        next.setPalette(previous.palette.hierarchy);
        engine = next;
        wrappedHelp = null;
        foreach (i, ref hierarchy; engine.model.hierarchies)
            buttons[hierarchy.key[0] - '1'] = cast(HierarchyId) i;

        string[] survivingRoots = [""];
        foreach (key; roots[1 .. $])
        {
            auto surviving = engine.resolve(key).key;
            if (surviving != survivingRoots[$ - 1])
                survivingRoots ~= surviving;
        }
        roots = survivingRoots;

        foreach (key; splits.keys)
            if (engine.resolve(key).key != key)
                splits.remove(key);
        // A parent's restored split may already give its descendants the right default.
        foreach (key; previousSplits.keys.sort!((a, b) => a.length < b.length))
        {
            auto node = engine.resolve(key);
            auto split = previousSplits[key];
            if (node.key == key && effectiveSplit(node) != split && !engine.exhausted(node, split))
                splits[key] = split;
        }
        foreach (key; expansions.keys)
        {
            if (engine.resolve(key.root).key != key.root)
                expansions.remove(key);
            else
                expansions[key].rebind(previous, engine, key.accounting);
        }

        auto survivingSelection = engine.resolve(selectedKey);
        if (survivingSelection.key != selectedKey ||
            (pagingSelected && effectiveSplit(survivingSelection) != selectedSplit))
            selection = survivingSelection.key;
    }

    string[] cachedHelp(int width, bool canRescan, scope string[] delegate() wrap)
    {
        if (wrappedHelp is null || helpWidth != width || helpCanRescan != canRescan)
        {
            wrappedHelp = wrap();
            helpWidth = width;
            helpCanRescan = canRescan;
        }
        return wrappedHelp;
    }

    HierarchyId splitForKey(int key) const
    {
        return buttons[key - '1'];
    }

    void toggleAccounting()
    {
        accounting = accounting == Accounting.fair ? Accounting.represented : Accounting.fair;
        revealSelection = true;
        message = null;
    }

    void cycleColour()
    {
        import std.algorithm : countUntil;
        auto next = (buttons[].countUntil(engine.palette.hierarchy) + 1) % buttons.length;
        engine.setPalette(buttons[next]);
        message = null;
    }

    private HierarchyId* overrideFor(Node node)
    {
        auto stored = node.key in splits;
        return stored !is null && !engine.exhausted(node, *stored) ? stored : null;
    }

    bool isActiveOverride(Node node)
    {
        return overrideFor(node) !is null;
    }

    int inheritedSplit(Node node)
    {
        return node.parent is null ? HierarchyId.location : effectiveSplit(node.parent);
    }

    int effectiveSplit(Node node)
    {
        if (auto overrideSplit = overrideFor(node))
            return *overrideSplit;
        return engine.defaultSplit(node, inheritedSplit(node));
    }

    private bool followsLocation(const Node node, int split) const
    {
        return node.constraints[HierarchyId.location].node != 0 && split == engine.afterLocation(node);
    }

    LayoutContext context()
    {
        return LayoutContext(engine, accounting, &effectiveSplit);
    }

    bool split(Node node, HierarchyId hierarchy, uint height)
    {
        message = null;
        if (engine.exhausted(node, hierarchy))
        {
            message = engine.model.hierarchies[hierarchy].label ~ " is fully split here";
            return false;
        }
        splits[node.key] = hierarchy;
        auto prefix = node.key ~ '\x1f';
        foreach (key; splits.keys)
            if (key.startsWith(prefix))
                splits.remove(key);
        foreach (key; expansions.keys)
        {
            if (key.root == node.key || key.root.startsWith(prefix))
                expansions.remove(key);
            else
                expansions[key].discardSubtree(node.key);
        }
        fill(node, height);
        if (selection.startsWith(prefix))
            selection = node.key;
        return true;
    }

    /// Fold everything beside the row's ancestry and expand its subtree.
    void isolate(Node node, uint height)
    {
        message = null;
        auto viewRoot = root();
        Expansion expansion;
        // Each ancestor shows the child leading to the row and sums the rest.
        if (node !is viewRoot)
            expansion.reveal(viewRoot, node);
        expansions[expansionKey] = expansion;
        fill(node, height);
    }

    // Open a row of the current page and expand its subtree, largest first,
    // into the rows that the rest of the list leaves free.
    private void fill(Node node, uint height)
    {
        auto bound = context();
        auto expansion = &expansions.require(expansionKey, Expansion.init);
        expansion.discardSubtree(node.key);
        auto rows = flatten(root(), *expansion, bound).rows;
        auto prefix = node.key ~ '\x1f';
        // The row itself counts among the others.
        auto others = cast(uint) rows.count!(row => !row.key.startsWith(prefix));
        auto free = max(height, others + minimumSubtreeRows) - others;
        auto depth = rows.find!(row => row.node is node)[0].depth;
        expansion.adopt(autoExpand(node, free + 1, nameWidth - 2 * depth, bound));
        revealSubtree = true;
    }

    // Exhausted dimensions cannot split a node. A lone outside group means
    // the dimension does not apply to any of its bytes.
    private bool applies(Node node, HierarchyId hierarchy)
    {
        if (engine.exhausted(node, hierarchy))
            return false;
        auto children = engine.children(node, hierarchy).order[accounting];
        return children.length != 1 || children[0].role != Role.outside;
    }

    /// Split by the next applicable dimension in key order, or the previous one.
    bool cycleSplit(Node node, int step, uint height)
    {
        import std.algorithm : countUntil;

        message = null;
        auto current = effectiveSplit(node);
        int count = buttons.length;
        int position = current < 0 ? (step > 0 ? -1 : count)
            : cast(int) buttons[].countUntil(cast(HierarchyId) current);
        foreach (_; 0 .. count)
        {
            position = (position + step + count) % count;
            auto next = buttons[position];
            if (next != current && applies(node, next))
                return split(node, next, height);
        }
        message = "no other split applies here";
        return false;
    }

    Node root() { return engine.resolve(roots[$ - 1]); }
    int selected() const { return index; }
    Node splitTarget(Row[] rows) const { return rows[index].node; }
    bool atTop() const { return roots.length == 1; }

    string[] breadcrumbParts(Node node)
    {
        Node[] path;
        for (; node !is null; node = node.parent)
            path ~= node;
        path.reverse;
        string[] text = [path[0].name];
        auto previous = HierarchyId.location;
        foreach (child; path[1 .. $])
        {
            auto hierarchy = child.step.hierarchy;
            // The default continuation after Location is not a change of split.
            bool continued = hierarchy == previous ||
                (previous == HierarchyId.location && followsLocation(child.parent, hierarchy));
            text ~= continued ? " › " :
                " ›by " ~ lowerLabel(engine.model.hierarchies[hierarchy].label) ~ "› ";
            text ~= child.name;
            previous = hierarchy;
        }
        auto selected = path[$ - 1];
        auto split = effectiveSplit(selected);
        if (selected.key == roots[$ - 1] && split >= 0 && split != previous &&
            !(previous == HierarchyId.location && followsLocation(selected, split)))
            text ~= " ›by " ~ lowerLabel(engine.model.hierarchies[split].label) ~ "›";
        return text;
    }

    version (unittest) string breadcrumb(Node node)
    {
        import std.array : join;
        return breadcrumbParts(node).join;
    }

    private string selectionNodeKey() const
    {
        return selection.endsWith(moreSuffix)
            ? selection[0 .. $ - moreSuffix.length] : selection;
    }

    private ExpansionKey expansionKey()
    {
        return ExpansionKey(accounting, roots[$ - 1], effectiveSplit(root()));
    }

    Row[] arrange(uint height, int nameWidth)
    {
        auto viewRoot = root();
        auto key = expansionKey;
        auto expansion = key in expansions;
        auto nodeKey = selectionNodeKey;
        auto pin = revealSelection && nodeKey != viewRoot.key ? engine.resolve(nodeKey) : null;
        auto bound = context();
        if (expansion is null)
        {
            expansions[key] = autoExpand(viewRoot, height, nameWidth, bound, pin);
            expansion = key in expansions;
        }
        else if (pin !is null)
            expansion.reveal(viewRoot, pin);
        revealSelection = false;
        this.nameWidth = nameWidth;
        auto layout = flatten(viewRoot, *expansion, bound);
        int position;
        if (auto match = selection in layout.visible)
            position = *match;
        else
            for (auto node = engine.resolve(nodeKey); node !is viewRoot; node = node.parent)
                if (auto ancestor = node.key in layout.visible)
                {
                    position = *ancestor;
                    break;
                }
        select(layout.rows, position, height);
        if (revealSubtree)
        {
            // Scroll the new rows into view, as far as the opened row allows.
            auto last = index;
            while (last + 1 < layout.rows.length && layout.rows[last + 1].depth > layout.rows[index].depth)
                ++last;
            scroll = max(scroll, min(last - cast(int) height + 1, index));
            revealSubtree = false;
        }
        return layout.rows;
    }

    private void select(const(Row)[] rows, int position, uint height)
    {
        index = position;
        selection = rows[index].key;
        scroll = clamp(scroll, max(0, index - cast(int) height + 1), index);
        scroll = min(scroll, max(0, cast(int) rows.length - cast(int) height));
    }

    // True when the next navigation action needs freshly arranged rows.
    bool navigate(Navigate action, Row[] rows, uint height)
    {
        message = null;
        if (action == Navigate.back)
            return back();
        if (height == 0 || !rows.length)
            return false;

        auto row = rows[index];
        auto node = row.node;
        auto parent = row.parent;
        int target = index;
        final switch (action)
        {
            case Navigate.up: --target; break;
            case Navigate.down: ++target; break;
            case Navigate.pageUp: target -= cast(int) height; break;
            case Navigate.pageDown: target += cast(int) height; break;
            case Navigate.first: target = 0; break;
            case Navigate.last: target = cast(int) rows.length - 1; break;
            case Navigate.back: assert(0);
            case Navigate.left:
                if (row.marker == Marker.expanded)
                {
                    expansions[expansionKey].fold(node, effectiveSplit(node));
                    return true;
                }
                if (parent is null)
                    return false;
                while (rows[--target].node !is parent) {}
                break;
            case Navigate.toggle, Navigate.right, Navigate.enter:
                if (node is null)
                {
                    size_t first;
                    size_t limit = min(row.hiddenCount, 4 * height);
                    // Every already-visible index inside the page extends the prefix by one.
                    foreach (shown; row.shownChildren)
                    {
                        if (shown >= limit)
                            break;
                        if (shown == first)
                            ++first;
                        ++limit;
                    }
                    expansions[expansionKey].showPrefix(parent, limit, context);
                    selection = context.children(parent)[first].key;
                    return true;
                }
                // The mark holds no bytes to open as a view.
                if (row.marker == Marker.leaf && (action != Navigate.enter || node.step.kind == StepKind.changed))
                {
                    message = "no children";
                    return false;
                }
                if (action != Navigate.enter)
                {
                    if (row.marker == Marker.collapsed)
                    {
                        if (!expansions[expansionKey].reopen(node, effectiveSplit(node)))
                            fill(node, height);
                        return true;
                    }
                    if (action == Navigate.toggle)
                    {
                        expansions[expansionKey].fold(node, effectiveSplit(node));
                        return true;
                    }
                    ++target;
                    break;
                }
                if (node.key == roots[$ - 1])
                    return false;
                roots ~= node.key;
                selection = node.key;
                index = scroll = 0;
                return true;
        }
        select(rows, clamp(target, 0, cast(int) rows.length - 1), height);
        return false;
    }

    private bool back()
    {
        if (atTop)
        {
            message = "already at the top";
            return false;
        }
        selection = roots[$ - 1];
        roots.length--;
        revealSelection = true;
        scroll = 0;
        return true;
    }
}

unittest // Wrapped help is reused until the width or snapshot changes.
{
    auto view = TestView.fixture();
    int calls;
    string[] wrap() { return [++calls == 1 ? "first" : "updated"]; }
    auto first = view.state.cachedHelp(100, false, &wrap);
    assert(view.state.cachedHelp(100, false, &wrap) is first && calls == 1);
    assert(view.state.cachedHelp(90, false, &wrap) == ["updated"] && calls == 2);
    assert(view.state.cachedHelp(90, true, &wrap) == ["updated"] && calls == 3);
    auto replacement = TestView.fixture();
    view.state.rebind(Engine.prepareBrowser(replacement.state.engine.model));
    assert(view.state.cachedHelp(90, true, &wrap) == ["updated"] && calls == 4);
}

version (unittest)
{
    private struct TestView
    {
        enum height = 16;
        enum width = 43;
        ViewState state;
        Row[] rows;

        static TestView fixture(HierarchyId[] hints = null)
        {
            import ncmu.model.json : parseModel;
            import std.algorithm : countUntil;
            import std.file : readText;

            auto model = parseModel(readText("tests/fixtures/model.json"));
            if (hints !is null)
            {
                auto type = &model.hierarchies[HierarchyId.type];
                auto fileData = cast(uint) type.names.countUntil("File data");
                type.hints[fileData] = hints;
            }
            auto view = TestView(ViewState(model));
            view.arrange();
            return view;
        }

        void arrange()
        {
            rows = state.arrange(height, width);
        }

        void press(Navigate action)
        {
            if (state.navigate(action, rows, height))
                arrange();
        }

        Node select(string name)
        {
            import std.algorithm : countUntil;

            auto position = rows.countUntil!(row => row.name == name);
            assert(position >= 0, "Missing row " ~ name);
            press(Navigate.first);
            foreach (_; 0 .. position)
                press(Navigate.down);
            return selected;
        }

        Node selected()
        {
            return rows[state.selected].node;
        }

        void split(Node node, HierarchyId hierarchy)
        {
            assert(state.split(node, hierarchy, height));
            arrange();
        }
    }
}

unittest // Accounting and colour changes preserve the selected process and its expansion.
{
    import std.algorithm : count;

    auto view = TestView.fixture();
    view.split(view.state.root(), HierarchyId.process);
    auto key = view.select("shell (10)").key;
    foreach (_; 0 .. 2)
    {
        view.state.toggleAccounting();
        view.arrange();
        assert(view.selected.key == key);
        view.state.cycleColour();
        view.arrange();
        assert(view.selected.key == key);
    }
}

unittest // The start view splits by Location, opens RAM by Type and leaves Swap folded.
{
    import std.algorithm : filter, map;
    import std.array : array;

    auto view = TestView.fixture();
    auto root = view.state.root();
    assert(view.state.effectiveSplit(root) == HierarchyId.location);
    string[] under(Node parent)
    {
        return view.rows.filter!(row => row.parent is parent).map!(row => row.name).array;
    }
    assert(under(root) == ["RAM (physical)", "Swap (logical size)"]);
    auto ram = view.select("RAM (physical)");
    assert(view.state.effectiveSplit(ram) == HierarchyId.type);
    assert(under(ram)[0] == "Cached files");
    auto swap = view.select("Swap (logical size)");
    assert(view.rows[view.state.selected].marker == Marker.collapsed);

    view.press(Navigate.right);
    assert(view.state.effectiveSplit(swap) == HierarchyId.location);
    assert(under(swap) == ["Compressed in RAM", "On swap device"]);
    auto compressed = view.select("Compressed in RAM");
    assert(view.state.effectiveSplit(compressed) == HierarchyId.unit);
}

unittest // The breadcrumb does not mark the default continuation after Location.
{
    auto view = TestView.fixture();
    auto cache = view.select("Cached files");
    assert(view.state.breadcrumb(cache) == "RAM + swap › RAM (physical) › Cached files");
}

unittest // A Unit split is inherited through a nested unit.
{
    auto view = TestView.fixture();
    view.split(view.state.root(), HierarchyId.unit);
    auto user = view.select("user.slice");
    assert(view.state.effectiveSplit(user) == HierarchyId.unit);
    view.press(Navigate.right);
    assert(view.select("editor.scope").parent is user);
}

unittest // File data continues by File when the Type split runs out.
{
    auto view = TestView.fixture();
    auto data = view.select("File data");
    assert(view.state.engine.exhausted(data, HierarchyId.type));
    assert(view.state.effectiveSplit(data) == HierarchyId.file);
    assert(view.select("/").parent is data);
}

unittest // A local override leaves its sibling alone and an ancestor re-split clears it.
{
    auto view = TestView.fixture();
    auto cache = view.select("Cached files");
    auto kernel = view.select("Kernel");
    auto kernelSplit = view.state.effectiveSplit(kernel);
    view.split(cache, HierarchyId.unit);
    assert(view.state.effectiveSplit(cache) == HierarchyId.unit);
    assert(view.state.effectiveSplit(kernel) == kernelSplit);

    view.split(view.state.root(), HierarchyId.unit);
    view.split(view.state.root(), HierarchyId.type);
    assert(view.state.effectiveSplit(view.select("Cached files")) == HierarchyId.type);
}

unittest // Re-splitting an ancestor falls back to it even when the old path can be replayed.
{
    auto view = TestView.fixture();
    auto cache = view.select("Cached files");
    auto data = view.select("File data");
    view.split(cache, HierarchyId.unit);
    assert(view.state.engine.resolve(data.key) is data);
    assert(view.selected is cache);
}

unittest // Back selects the node that was focused, in the previous root's view.
{
    auto view = TestView.fixture();
    auto cached = view.select("Cached files");
    view.press(Navigate.enter);
    assert(view.state.root() is cached && view.selected is cached);
    auto data = view.select("File data");
    view.press(Navigate.enter);
    assert(view.state.root() is data && view.selected is data);
    view.press(Navigate.back);
    assert(view.state.root() is cached && view.selected is data);
    view.press(Navigate.back);
    assert(view.state.root().key == "" && view.selected is cached);
}

unittest // Back reveals a focused node hidden behind a page and a collapsed parent.
{
    auto view = TestView.fixture();
    view.select("File data");
    view.press(Navigate.enter);
    view.select("/");
    view.press(Navigate.enter);
    view.select("documents");
    view.press(Navigate.enter);
    auto more = view.rows[$ - 1];
    assert(more.node is null);
    view.select(more.name);
    view.press(Navigate.enter);
    auto document = view.selected;
    view.press(Navigate.enter);
    view.press(Navigate.back);
    assert(view.selected is document);
    view.press(Navigate.back);
    assert(view.selected.name == "documents");
}

unittest // The breadcrumb marks the switch to File but omits successive Type and File splits.
{
    auto view = TestView.fixture();
    view.select("File data");
    view.press(Navigate.enter);
    auto mount = view.select("/");
    view.press(Navigate.right);
    auto documents = view.select("documents");
    assert(documents.parent is mount);
    assert(view.state.breadcrumb(documents) == "RAM + swap › RAM (physical) › Cached files › File data ›by file› / › documents");
}

unittest // An exhausted split reports why and leaves other splits available.
{
    auto view = TestView.fixture();
    auto ram = view.select("RAM (physical)");
    assert(!view.state.split(ram, HierarchyId.location, TestView.height));
    assert(view.state.message == "Location is fully split here");
    assert(view.state.effectiveSplit(ram) == HierarchyId.type);
}

unittest // Cycling steps through applicable splits in key order, keeping the row selected.
{
    auto view = TestView.fixture();
    auto cache = view.select("Cached files");
    HierarchyId[] cycle(int step)
    {
        HierarchyId[] seen;
        foreach (_; 0 .. 6)
        {
            assert(view.state.cycleSplit(view.selected, step, TestView.height));
            view.arrange();
            assert(view.selected is cache && view.rows[view.state.selected].marker == Marker.expanded);
            seen ~= cast(HierarchyId) view.state.effectiveSplit(cache);
        }
        return seen;
    }

    // Location is exhausted below RAM.
    with (HierarchyId)
    {
        assert(cycle(1) == [unit, process, program, file, state, type]);
        assert(cycle(-1) == [state, file, program, process, unit, type]);
    }
}

unittest // Cycling skips a dimension that applies to none of a row's bytes.
{
    import std.algorithm : canFind;

    auto view = TestView.fixture();
    auto free = view.select("Free");
    foreach (_; 0 .. 7)
        if (view.state.cycleSplit(free, 1, TestView.height))
        {
            auto split = cast(HierarchyId) view.state.effectiveSplit(free);
            assert(![HierarchyId.process, HierarchyId.program, HierarchyId.file, HierarchyId.state]
                .canFind(split));
            view.arrange();
        }
}

unittest // Opening a paging row selects the first newly shown file.
{
    import std.algorithm : countUntil;

    auto view = TestView.fixture();
    view.select("File data");
    view.press(Navigate.enter);
    view.select("/");
    view.press(Navigate.enter);
    view.select("documents");
    view.press(Navigate.enter);
    auto more = view.rows.countUntil!(row => row.node is null);
    assert(more > 1);
    auto previous = view.rows[more - 1].node;
    view.select(view.rows[more].name);
    view.press(Navigate.enter);
    assert(view.rows[view.state.selected - 1].node is previous);
    assert(view.selected.name.startsWith("document-"));
    assert(view.state.root().name == "documents");
}


unittest // A re-split or newly opened row expands into the free rows, leaving other rows as they were.
{
    import std.algorithm : any, filter, map;
    import std.array : array;

    auto view = TestView.fixture();
    auto root = view.state.root();
    view.split(view.select("Kernel"), HierarchyId.unit);
    auto cache = view.select("Cached files");
    auto others = view.rows.map!(row => row.key)
        .filter!(key => !key.startsWith(cache.key ~ '\x1f')).array;
    view.split(cache, HierarchyId.file);
    auto mount = view.rows.find!(row => row.name == "/" && row.parent is cache)[0];
    assert(mount.marker == Marker.expanded);
    auto current = view.rows.map!(row => row.key).array;
    foreach (key; others)
        assert(current.canFind(key), key);
}

unittest // Opening a row on a full screen still gives its subtree a few rows, in view.
{
    import std.algorithm : count;

    auto view = TestView.fixture();
    view.split(view.state.root(), HierarchyId.unit);
    auto user = view.select("user.slice");
    view.split(user, HierarchyId.file);
    auto mount = view.select("/");
    view.press(Navigate.right);
    auto documents = view.select("documents");
    view.state.expansions[view.state.expansionKey].discardSubtree(documents.key);
    view.arrange();
    assert(view.rows[view.state.selected].marker == Marker.collapsed);
    enum height = 4;
    view.rows = view.state.arrange(height, TestView.width);
    assert(view.rows.length > height);
    assert(view.state.navigate(Navigate.right, view.rows, height));
    view.rows = view.state.arrange(height, TestView.width);
    assert(view.rows.count!(row => row.parent is documents) == ViewState.minimumSubtreeRows);
    assert(view.state.selected == view.state.scroll);
}

unittest // Isolating a row folds everything beside its ancestry and expands its subtree.
{
    import std.algorithm : filter, map;
    import std.array : array;

    import std.string : join;

    auto view = TestView.fixture();
    auto ram = view.select("RAM (physical)");
    auto cache = view.select("Cached files");
    view.press(Navigate.toggle);
    view.state.isolate(cache, TestView.height);
    view.arrange();
    assert(view.selected is cache && view.rows[view.state.selected].marker == Marker.expanded);
    string[] outside;
    foreach (row; view.rows)
        if (row.node !is cache && !row.key.startsWith(cache.key ~ '\x1f'))
        {
            outside ~= row.name;
            assert(row.node is ram || row.marker != Marker.expanded || row.parent is null);
        }
    // Swap is the only other child of the root, so no summary row can stand for it.
    assert(outside == ["RAM + swap", "RAM (physical)", "+4 more", "Swap (logical size)"], outside.join(", "));
    assert(view.rows.length > outside.length + 1);

    // At the view root this is the initial layout.
    auto initial = TestView.fixture();
    view.state.isolate(view.state.root(), TestView.height);
    view.arrange();
    assert(view.rows.map!(row => row.key).array == initial.rows.map!(row => row.key).array);
}

version (unittest)
{
    private TestView documentsView()
    {
        auto view = TestView.fixture();
        view.select("File data");
        view.press(Navigate.enter);
        view.select("/");
        view.press(Navigate.enter);
        view.select("documents");
        view.press(Navigate.enter);
        return view;
    }

    private Model rescanFixture()
    {
        import ncmu.model.json : parseModel;
        import std.file : readText;

        return parseModel(readText("tests/fixtures/model.json"));
    }

    private void swapFixtureFiles(Model model, string first, string second)
    {
        import ncmu.model.model : DimensionId;
        import std.algorithm : countUntil, swap;

        auto hierarchy = &model.hierarchies[HierarchyId.file];
        auto a = cast(uint) hierarchy.names.countUntil(first);
        auto b = cast(uint) hierarchy.names.countUntil(second);
        assert(hierarchy.parents[a] == hierarchy.parents[b] && hierarchy.terminal[a] && hierarchy.terminal[b]);
        swap(hierarchy.names[a], hierarchy.names[b]);
        swap(hierarchy.roles[a], hierarchy.roles[b]);
        swap(hierarchy.prunedCounts[a], hierarchy.prunedCounts[b]);
        foreach (ref block; model.blocks)
            foreach (ref factor; block.factors)
                foreach (ref value; factor.columns[DimensionId.file])
                    value = value == a ? b : value == b ? a : value;
        hierarchy.prepare();
    }

    private void renameFixtureFile(Model model, string oldName, string newName)
    {
        import std.algorithm : countUntil;

        auto hierarchy = &model.hierarchies[HierarchyId.file];
        hierarchy.names[hierarchy.names.countUntil(oldName)] = newName;
    }
}

unittest // An unchanged model preserves the complete paged layout, selection and scroll.
{
    import std.typecons : tuple;

    auto view = documentsView();
    view.press(Navigate.last);
    assert(view.rows[view.state.selected].node is null);
    view.press(Navigate.enter);
    view.press(Navigate.last);
    assert(view.state.scroll > 0 && view.rows[view.state.selected].node is null);

    // Compare each row including its byte span, composition, marker and paging state.
    auto snapshot(Row row)
    {
        auto identity = tuple(row.key, row.name, row.parent is null ? "" : row.parent.key);
        row.node = row.parent = null;
        return tuple(identity, row);
    }

    auto oldRows = view.rows;
    auto oldIndex = view.state.selected;
    auto oldScroll = view.state.scroll;
    view.state.rebind(Engine.prepareBrowser(rescanFixture()));
    view.arrange();
    assert(view.state.selected == oldIndex && view.state.scroll == oldScroll);
    assert(view.rows.length == oldRows.length);
    foreach (i, row; view.rows)
        assert(snapshot(row) == snapshot(oldRows[i]), row.name);
}

unittest // Shuffled file IDs preserve the view stack, selection, split, accounting, colour and scroll.
{
    auto view = documentsView();
    view.state.toggleAccounting();
    view.state.cycleColour();
    view.split(view.state.root(), HierarchyId.file);
    view.press(Navigate.last);
    view.press(Navigate.enter);
    view.press(Navigate.down);
    auto selected = view.selected;
    assert(view.state.scroll > 0);
    auto scroll = view.state.scroll;
    auto colour = view.state.engine.palette.hierarchy;
    assert(colour != TestView.fixture().state.engine.palette.hierarchy);
    auto replacement = rescanFixture();
    swapFixtureFiles(replacement, selected.name, "document-299");

    view.state.rebind(Engine.prepareBrowser(replacement));
    view.arrange();
    assert(view.state.root().name == "documents" && view.selected.key == selected.key);
    assert(view.selected.step.node != selected.step.node);
    assert(view.state.scroll == scroll);
    assert(view.state.accounting == Accounting.represented);
    assert(view.state.engine.palette.hierarchy == colour);
    assert(view.state.isActiveOverride(view.state.root()));
    assert(view.state.effectiveSplit(view.state.root()) == HierarchyId.file);

    view.press(Navigate.back);
    assert(view.state.root().name == "/" && view.selected.name == "documents");
    view.press(Navigate.back);
    assert(view.state.root().name == "File data" && view.selected.name == "/");
}

unittest // A pruned file keeps selection after its count changes and a neighboring branch stays folded.
{
    import std.algorithm : countUntil;

    auto view = TestView.fixture();
    view.select("File data");
    view.press(Navigate.enter);
    view.select("/");
    view.press(Navigate.enter);
    auto docs = view.select("documents");
    if (view.rows[view.state.selected].marker == Marker.collapsed)
        view.press(Navigate.right);
    assert(view.rows[view.state.selected].marker == Marker.expanded);
    view.press(Navigate.toggle);
    assert(view.rows[view.state.selected].marker == Marker.collapsed);
    view.select("small");
    if (view.rows[view.state.selected].marker == Marker.collapsed)
        view.press(Navigate.right);
    auto key = view.select("<1 smaller files>").key;

    auto replacement = rescanFixture();
    auto hierarchy = &replacement.hierarchies[HierarchyId.file];
    auto pruned = hierarchy.names.countUntil("<1 smaller files>");
    hierarchy.prunedCounts[pruned] = 37;
    renameFixtureFile(replacement, "<1 smaller files>", "<37 smaller files>");
    view.state.rebind(Engine.prepareBrowser(replacement));
    view.arrange();
    assert(view.state.root().name == "/" && view.selected.key == key);
    assert(view.selected.name == "<37 smaller files>" && view.selected.prunedCount == 37);
    assert(view.rows.find!(row => row.key == docs.key)[0].marker == Marker.collapsed);
}

unittest // A vanished selection and then a vanished view root fall back to their own ancestors.
{
    auto view = documentsView();
    view.press(Navigate.back);
    assert(view.state.root().name == "/" && view.selected.name == "documents");
    if (view.rows[view.state.selected].marker == Marker.collapsed)
        view.press(Navigate.right);
    auto selected = view.select("document-000");
    auto replacement = rescanFixture();
    renameFixtureFile(replacement, selected.name, "replacement");

    view.state.rebind(Engine.prepareBrowser(replacement));
    view.arrange();
    assert(view.state.root().name == "/" && view.selected.name == "documents");
    view.press(Navigate.enter);
    view.split(view.state.root(), HierarchyId.file);
    assert(view.state.isActiveOverride(view.state.root()));

    replacement = rescanFixture();
    renameFixtureFile(replacement, "documents", "replacement directory");
    view.state.rebind(Engine.prepareBrowser(replacement));
    view.arrange();
    assert(view.state.root().name == "/" && view.selected is view.state.root());
    view.state.rebind(Engine.prepareBrowser(rescanFixture()));
    view.arrange();
    auto returned = view.select("documents");
    assert(!view.state.isActiveOverride(returned));
    view.press(Navigate.back);
    assert(view.state.root().name == "File data" && view.selected.name == "/");
}

version (unittest)
{
    private Model rescanAttribution(bool namedFile, bool namedUnits = true)
    {
        import ncmu.model.build : ModelBuilder;
        import ncmu.model.model : DimensionId, hierarchyCount;
        import std.conv : to;

        auto builder = new ModelBuilder("2024-01-02T03:04:05Z");
        foreach (i; 0 .. hierarchyCount)
        {
            auto hierarchy = cast(HierarchyId) i;
            builder.setHierarchy(hierarchy, hierarchy.to!string, (i + 1).to!string, "<direct>",
                hierarchy == HierarchyId.process || hierarchy == HierarchyId.program);
        }

        auto ram = builder.internNode(HierarchyId.location, 0, "RAM");
        auto category = builder.internNode(HierarchyId.type, 0, "category");
        auto a = builder.internNode(HierarchyId.unit, 0, "unit-a");
        auto z = builder.internNode(HierarchyId.unit, 0, "unit-z");
        auto file = builder.internNode(HierarchyId.file, 0, "file");
        builder.setHints(category, [HierarchyId.file, HierarchyId.unit]);
        foreach (hierarchy; [HierarchyId.process, HierarchyId.program])
            builder.addLeafValue(hierarchy, builder.internNode(hierarchy, 0, "outside", Role.outside));

        auto block = builder.addBlock("synthetic", [12, 12]);
        auto factor = builder.addFactor(block, [DimensionId.type, DimensionId.location,
            DimensionId.unit, DimensionId.process, DimensionId.file, DimensionId.state]);
        builder.addRow(block, factor, [category, ram, namedUnits ? a : 0, 0, 0, 0], [8, 8]);
        builder.addRow(block, factor, [category, ram, namedUnits ? z : 0, 0, namedFile ? file : 0, 0], [4, 4]);
        return builder.finish();
    }

    private Model rescanWithFileDataSubtype()
    {
        import ncmu.model.model : DimensionId;
        import std.algorithm : countUntil;

        auto model = rescanFixture();
        auto type = &model.hierarchies[HierarchyId.type];
        auto fileData = cast(uint) type.names.countUntil("File data");
        auto subtype = cast(uint) type.names.length;
        type.parents ~= fileData;
        type.names ~= "New file subtype";
        type.roles ~= Role.ordinary;
        type.prunedCounts ~= 0;
        type.prepare();

        foreach (ref block; model.blocks)
            foreach (ref factor; block.factors)
            {
                auto row = factor.columns[DimensionId.type].countUntil(fileData);
                if (row >= 0)
                {
                    factor.columns[DimensionId.type][row] = subtype;
                    return model;
                }
            }
        assert(0, "Fixture has no File data row");
    }
}

unittest // Newly available File attribution does not replace Unit along the selected path.
{
    auto view = TestView(ViewState(rescanAttribution(false)));
    view.arrange();
    auto unit = view.select("unit-a");
    assert(view.state.engine.exhausted(unit.parent, HierarchyId.file));
    assert(view.state.effectiveSplit(unit.parent) == HierarchyId.unit);

    auto unchanged = view.state.engine.model;
    view.state.rebind(Engine.prepareBrowser(unchanged));
    view.arrange();
    assert(view.state.splits.length == 0);
    assert(view.selected.key == unit.key);

    auto replacement = rescanAttribution(true);
    foreach (_; 0 .. 3)
    {
        view.state.rebind(Engine.prepareBrowser(replacement));
        view.arrange();
        assert(view.selected.key == unit.key);
        assert(!view.state.engine.exhausted(view.selected.parent, HierarchyId.file));
        assert(view.state.effectiveSplit(view.selected.parent) == HierarchyId.unit);
        assert(view.state.splits.length == 1);
    }
}

unittest // The earlier split cannot keep a selection whose Unit rows have disappeared.
{
    auto view = TestView(ViewState(rescanAttribution(false)));
    view.arrange();
    auto category = view.select("unit-a").parent;

    view.state.rebind(Engine.prepareBrowser(rescanAttribution(true, false)));
    view.arrange();
    assert(view.selected.key == category.key);
    assert(view.state.engine.exhausted(view.selected, HierarchyId.unit));
    assert(view.state.effectiveSplit(view.selected) == HierarchyId.file);
    assert(view.state.splits.length == 0);
}

unittest // A focused File data page keeps its File child when a Type child is added.
{
    auto view = TestView.fixture();
    auto data = view.select("File data");
    assert(view.state.engine.exhausted(data, HierarchyId.type));
    view.press(Navigate.enter);
    auto mount = view.select("/");

    view.state.rebind(Engine.prepareBrowser(rescanWithFileDataSubtype()));
    view.arrange();
    assert(view.state.root().key == data.key);
    assert(!view.state.engine.exhausted(view.state.root(), HierarchyId.type));
    assert(view.state.effectiveSplit(view.state.root()) == HierarchyId.file);
    assert(view.selected.key == mount.key);
}

unittest // Back returns to the retained File data page after a Type child is added.
{
    auto view = TestView.fixture();
    auto data = view.select("File data");
    view.press(Navigate.enter);
    auto mount = view.select("/");
    view.press(Navigate.enter);
    assert(view.state.root() is mount);

    view.state.rebind(Engine.prepareBrowser(rescanWithFileDataSubtype()));
    view.arrange();
    assert(view.state.root().key == mount.key);
    view.press(Navigate.back);
    assert(view.state.root().key == data.key);
    assert(view.selected.key == mount.key);
}

unittest // An open row outside the selected path keeps its children when its default changes.
{
    auto view = TestView(ViewState(rescanAttribution(false)));
    view.arrange();
    auto unit = view.select("unit-a");
    view.press(Navigate.first);
    auto selected = view.selected.key;

    view.state.rebind(Engine.prepareBrowser(rescanAttribution(true)));
    view.arrange();
    assert(view.selected.key == selected);
    assert(view.select("unit-a").key == unit.key);
}

unittest // A page open only in the other accounting does not force its split.
{
    auto view = TestView(ViewState(rescanAttribution(false)));
    view.state.toggleAccounting();
    view.arrange();
    auto category = view.select("unit-a").parent;
    view.press(Navigate.first);
    view.state.toggleAccounting();
    view.arrange();
    view.select("category");
    assert(view.rows[view.state.selected].marker == Marker.expanded);
    view.press(Navigate.toggle);
    assert(view.rows[view.state.selected].marker == Marker.collapsed);
    view.press(Navigate.first);

    view.state.rebind(Engine.prepareBrowser(rescanAttribution(true)));
    view.arrange();
    assert(view.state.effectiveSplit(view.state.engine.resolve(category.key)) == HierarchyId.file);
    assert(view.state.splits.length == 0);
}

unittest // Changing only the default preserves the scrolled File layout and selection.
{
    import std.algorithm : map;
    import std.array : array;

    auto view = TestView.fixture();
    view.select("File data");
    view.press(Navigate.enter);
    view.select("/");
    view.press(Navigate.right);
    auto documents = view.select("documents");
    view.press(Navigate.right);
    auto more = view.rows.find!(row => row.node is null && row.parent is documents);
    assert(more.length);
    view.select(more[0].name);
    view.press(Navigate.enter);
    view.press(Navigate.last);
    auto oldKey = view.rows[view.state.selected].key;
    auto oldScroll = view.state.scroll;
    assert(oldScroll > 0);
    auto oldKeys = view.rows.map!(row => row.key).array;

    view.state.rebind(Engine.prepareBrowser(rescanWithFileDataSubtype()));
    view.arrange();
    assert(view.rows[view.state.selected].key == oldKey);
    assert(view.state.scroll == oldScroll);
    assert(view.rows.map!(row => row.key).array == oldKeys);
}

unittest // A page cached under an inactive root split does not pin its open rows.
{
    auto view = TestView(ViewState(rescanAttribution(false)));
    view.arrange();
    auto category = view.select("unit-a").parent;
    auto active = view.state.expansionKey;
    assert(active.split != HierarchyId.unit);
    auto inactive = ViewState.ExpansionKey(active.accounting, active.root, HierarchyId.unit);
    view.state.expansions.require(inactive, Expansion.init).adopt(view.state.expansions[active]);

    view.select("category");
    view.press(Navigate.toggle);
    assert(view.rows[view.state.selected].marker == Marker.collapsed);
    view.press(Navigate.first);

    view.state.rebind(Engine.prepareBrowser(rescanAttribution(true)));
    view.arrange();
    assert(view.state.effectiveSplit(view.state.engine.resolve(category.key)) == HierarchyId.file);
    assert(view.state.splits.length == 0);
}

version (unittest)
{
    private Model rescanPagedCategory(uint names, bool namedFiles = true)
    {
        import ncmu.model.build : ModelBuilder;
        import ncmu.model.model : DimensionId, hierarchyCount;
        import std.conv : to;

        auto builder = new ModelBuilder("2024-01-02T03:04:05Z");
        foreach (i; 0 .. hierarchyCount)
        {
            auto hierarchy = cast(HierarchyId) i;
            builder.setHierarchy(hierarchy, hierarchy.to!string, (i + 1).to!string, "<direct>",
                hierarchy == HierarchyId.process || hierarchy == HierarchyId.program);
        }

        auto ram = builder.internNode(HierarchyId.location, 0, "RAM");
        auto category = builder.internNode(HierarchyId.type, 0, "category");
        builder.setHints(category, [HierarchyId.file, HierarchyId.unit]);
        foreach (hierarchy; [HierarchyId.process, HierarchyId.program])
            builder.addLeafValue(hierarchy, builder.internNode(hierarchy, 0, "outside", Role.outside));

        // Give added names fewer bytes so they sort after the existing page.
        enum firstBytes = TestView.height + 2;
        auto total = cast(ulong) names * (2 * firstBytes - names + 1) / 2;
        auto block = builder.addBlock("synthetic", [total, total]);
        auto factor = builder.addFactor(block, [DimensionId.type, DimensionId.location,
            DimensionId.unit, DimensionId.process, DimensionId.file, DimensionId.state]);
        foreach (i; 0 .. names)
        {
            auto unit = builder.internNode(HierarchyId.unit, 0, "unit-" ~ i.to!string);
            auto file = namedFiles ? builder.internNode(HierarchyId.file, 0, "file-" ~ i.to!string) : 0;
            auto bytes = firstBytes - i;
            builder.addRow(block, factor, [category, ram, unit, 0, file, 0], [bytes, bytes]);
        }
        return builder.finish();
    }

    private TestView selectedFilePage()
    {
        auto view = TestView(ViewState(rescanPagedCategory(TestView.height + 1)));
        view.arrange();
        auto category = view.select("category");
        view.press(Navigate.enter);
        view.press(Navigate.last);
        auto more = view.rows[view.state.selected];
        assert(more.node is null && more.parent is category);
        assert(view.state.effectiveSplit(category) == HierarchyId.file);
        return view;
    }
}

unittest // An exhausted File paging row falls back to its category even when Unit also has a paging row.
{
    auto view = selectedFilePage();
    auto oldMore = view.rows[view.state.selected];

    view.state.rebind(Engine.prepareBrowser(rescanPagedCategory(TestView.height + 1, false)));
    view.arrange();

    auto category = view.state.root();
    assert(view.state.engine.exhausted(category, HierarchyId.file));
    assert(view.state.effectiveSplit(category) == HierarchyId.unit);
    assert(view.rows.canFind!(row => row.node is null && row.key == oldMore.key));
    assert(view.selected is category);
}

unittest // A File paging row stays selected when the number of hidden names changes.
{
    auto view = selectedFilePage();
    auto oldMore = view.rows[view.state.selected];

    view.state.rebind(Engine.prepareBrowser(rescanPagedCategory(TestView.height + 2)));
    view.arrange();

    auto more = view.rows[view.state.selected];
    assert(more.node is null && more.key == oldMore.key);
    assert(view.state.effectiveSplit(more.parent) == HierarchyId.file);
    assert(more.hiddenCount == oldMore.hiddenCount + 1);
}

unittest // Cycling colours keeps the open view and matches a fresh engine for every palette.
{
    import std.algorithm : countUntil, find;
    import std.typecons : tuple;

    auto model = rescanPagedCategory(TestView.height + 1);
    TestView openView(HierarchyId colour, Accounting accounting)
    {
        auto view = TestView(ViewState(model));
        view.state.engine = new Engine(model, colour);
        if (accounting == Accounting.represented)
            view.state.toggleAccounting();
        view.arrange();
        view.split(view.select("category"), HierarchyId.unit);
        view.press(Navigate.enter);
        assert(view.rows[view.state.selected].marker == Marker.expanded);
        return view;
    }

    auto snapshot(Row row)
    {
        auto keys = tuple(row.key, row.name, row.parent is null ? "" : row.parent.key);
        row.node = row.parent = null;
        return tuple(keys, row);
    }

    foreach (accounting; [Accounting.fair, Accounting.represented])
    {
        auto cached = openView(HierarchyId.type, accounting);
        auto engine = cached.state.engine;
        auto root = cached.state.root();
        auto selected = cached.selected;
        auto initialRows = cached.rows;
        auto initialMore = initialRows.find!(row => row.hiddenCount != 0);
        assert(initialMore.length, "The view must have a paging row");
        auto initialComposition = initialMore[0].comp.dup;
        bool pagingColourChanged;
        auto initialIndex = cached.state.selected;
        auto initialScroll = cached.state.scroll;
        auto buttons = cached.state.buttons;
        auto first = buttons[].countUntil(HierarchyId.type);

        foreach (step; 1 .. 2 * buttons.length + 1)
        {
            auto colour = buttons[(first + step) % buttons.length];
            auto fresh = openView(colour, accounting);
            cached.state.cycleColour();
            cached.arrange();

            assert(cached.state.engine is engine);
            assert(cached.state.engine.palette.hierarchy == colour);
            assert(cached.state.root() is root);
            assert(root.bytes == fresh.state.root().bytes);
            assert(engine.composition(root, accounting) ==
                fresh.state.engine.composition(fresh.state.root(), accounting));
            assert(cached.selected is selected && cached.selected.key == fresh.selected.key);
            assert(cached.state.selected == initialIndex && initialIndex == fresh.state.selected);
            assert(cached.state.scroll == initialScroll && initialScroll == fresh.state.scroll);
            assert(cached.state.effectiveSplit(selected) == HierarchyId.unit);
            assert(cached.rows.length == initialRows.length && cached.rows.length == fresh.rows.length);
            foreach (i, row; cached.rows)
            {
                assert(row.node is initialRows[i].node && row.parent is initialRows[i].parent, row.name);
                assert(row.marker == initialRows[i].marker, row.name);
                assert(snapshot(row) == snapshot(fresh.rows[i]), row.name);
                if (row.hiddenCount)
                    pagingColourChanged |= row.comp != initialComposition;
            }
        }
        assert(pagingColourChanged, "The paging row must change colour");
    }
}

unittest // A prepared replacement matches the same open view built fresh in every palette.
{
    import std.typecons : tuple;

    auto original = rescanFixture();
    auto replacement = rescanFixture();
    foreach (ref block; replacement.blocks)
    {
        foreach (ref size; block.totals)
            size *= 2;
        foreach (ref factor; block.factors)
        {
            foreach (ref size; factor.fair)
                size *= 2;
            foreach (ref size; factor.represented)
                size *= 2;
            foreach (ref size; factor.reduced)
                size *= 2;
        }
    }

    TestView openView(Engine engine, Accounting accounting)
    {
        auto view = TestView(ViewState(engine));
        if (accounting == Accounting.represented)
            view.state.toggleAccounting();
        view.arrange();
        auto cachedFiles = view.select("Cached files");
        assert(view.state.effectiveSplit(cachedFiles) != HierarchyId.unit);
        view.split(cachedFiles, HierarchyId.unit);
        assert(view.rows[view.state.selected].marker == Marker.expanded);
        view.press(Navigate.down);
        assert(view.selected.parent is cachedFiles);
        return view;
    }

    auto snapshot(Row row)
    {
        auto identity = tuple(row.key, row.name, row.parent is null ? "" : row.parent.key);
        row.node = row.parent = null;
        return tuple(identity, row);
    }

    foreach (accounting; [Accounting.fair, Accounting.represented])
        foreach (colour; TestView(ViewState(original)).state.buttons)
        {
            auto view = openView(new Engine(original, colour), accounting);
            auto fresh = openView(new Engine(replacement, colour), accounting);
            auto oldBytes = view.state.root().bytes;
            auto prepared = Engine.prepareBrowser(replacement);

            view.state.rebind(prepared);
            view.arrange();

            assert(view.state.engine is prepared);
            assert(view.state.engine.palette.hierarchy == colour);
            assert(view.state.accounting == accounting);
            auto root = view.state.root();
            auto freshRoot = fresh.state.root();
            assert(root.bytes != oldBytes && root.bytes == freshRoot.bytes);
            assert(prepared.composition(root, accounting) ==
                fresh.state.engine.composition(freshRoot, accounting));
            assert(view.selected.key == fresh.selected.key);
            assert(view.state.selected == fresh.state.selected && view.state.scroll == fresh.state.scroll);
            assert(view.state.effectiveSplit(view.selected.parent) == HierarchyId.unit);
            assert(view.rows.length == fresh.rows.length);
            foreach (i, row; view.rows)
                assert(snapshot(row) == snapshot(fresh.rows[i]), row.name);
        }
}
