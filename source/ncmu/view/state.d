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

    private const Model model;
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

    int scroll;
    string message;

    this(const Model model)
    {
        this.model = model;
        foreach (i, ref hierarchy; model.hierarchies)
            buttons[hierarchy.key[0] - '1'] = cast(HierarchyId) i;
        roots = [""];
        engine = new Engine(model);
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
        engine = new Engine(model, buttons[next]);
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
        auto inherited = inheritedSplit(node);
        if (inherited >= 0 && !engine.exhausted(node, cast(HierarchyId) inherited))
            return inherited;
        if (inherited == HierarchyId.location)
        {
            auto next = afterLocation(node);
            if (!engine.exhausted(node, next))
                return next;
        }

        auto type = &model.hierarchies[HierarchyId.type];
        for (auto ancestor = node.constraints[HierarchyId.type].node;; ancestor = type.parents[ancestor])
        {
            if (auto hints = ancestor in type.hints)
            {
                foreach (hint; *hints)
                    if (!engine.exhausted(node, hint))
                        return hint;
                return -1;
            }
            if (ancestor == 0)
                return -1;
        }
    }

    // Where a Location split ends, RAM continues by Type and swapped data by
    // Unit, which is measured jointly with the placement.
    private HierarchyId afterLocation(const Node node) const
    {
        auto placement = node.constraints[HierarchyId.location].node;
        return placement == 0 || placement == model.ram ? HierarchyId.type : HierarchyId.unit;
    }

    private bool followsLocation(const Node node, int split) const
    {
        return node.constraints[HierarchyId.location].node != 0 && split == afterLocation(node);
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
            message = model.hierarchies[hierarchy].label ~ " is fully split here";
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

    string breadcrumb(Node node)
    {
        Node[] path;
        for (; node !is null; node = node.parent)
            path ~= node;
        path.reverse;
        string text = path[0].name;
        auto previous = HierarchyId.location;
        foreach (child; path[1 .. $])
        {
            auto hierarchy = child.step.hierarchy;
            // The default continuation after Location is not a change of split.
            bool continued = hierarchy == previous ||
                (previous == HierarchyId.location && followsLocation(child.parent, hierarchy));
            text ~= continued ? " › " :
                " ›by " ~ lowerLabel(model.hierarchies[hierarchy].label) ~ "› ";
            text ~= child.name;
            previous = hierarchy;
        }
        auto selected = path[$ - 1];
        auto split = effectiveSplit(selected);
        if (selected.key == roots[$ - 1] && split >= 0 && split != previous &&
            !(previous == HierarchyId.location && followsLocation(selected, split)))
            text ~= " ›by " ~ lowerLabel(model.hierarchies[split].label) ~ "›";
        return text;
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
