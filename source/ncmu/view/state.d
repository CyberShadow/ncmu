/// A total round trip with the focused row selected restores its previous
/// split and page. A dormant override is replaced only where the selected
/// path requires a different split. Each node remembers its page per split.
module ncmu.view.state;

import std.algorithm : clamp, endsWith, max, min, reverse, startsWith;
import ncmu.model.engine : Engine, Node;
import ncmu.model.model : Accounting, HierarchyId, Model, Role, Total, displayText;
import ncmu.view.layout : Expansion, LayoutContext, Marker, Row, autoExpand, flatten, moreSuffix;

enum Navigate { up, down, pageUp, pageDown, first, last, toggle, right, enter, left, back }
enum Action { split, cycle, total, accounting, colour, row }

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
    private struct ExpansionKey
    {
        Accounting accounting;
        string root;
        // A page is one focused root's layout under one split.
        int split;
    }

    private const Model model;
    private Total total;
    Accounting accounting;
    Engine engine;
    private string[] roots;
    private string selection;
    private bool revealSelection;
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
        engine = new Engine(model, total);
    }

    private void changeTotal()
    {
        engine = new Engine(model, total, engine.palette.hierarchy);
        size_t length = 1;
        foreach (key; roots[1 .. $])
        {
            auto surviving = engine.resolve(key).key;
            if (surviving != roots[length - 1])
                roots[length++] = surviving;
        }
        roots.length = length;
        reconcileSelection();
        revealSelection = true;
        message = null;
    }

    private void reconcileSelection()
    {
        auto focus = root();
        auto selectedKey = selectionNodeKey;
        // Resolution stops at the first missing step and returns the exact
        // parent chain up to that point.
        Node[] path;
        for (auto node = engine.resolve(selectedKey); node !is focus; node = node.parent)
            path ~= node;

        auto parent = focus;
        foreach_reverse (child; path)
        {
            auto hierarchy = child.step.hierarchy;
            if (engine.exhausted(parent, hierarchy))
                break;
            if (effectiveSplit(parent) != hierarchy)
                splits[parent.key] = hierarchy;
            parent = child;
        }
        if (parent.key != selectedKey)
            selection = parent.key;
    }

    HierarchyId splitForKey(int key) const
    {
        return buttons[key - '1'];
    }

    void toggleTotal()
    {
        total = total == Total.ram ? Total.ramAndSwap : Total.ram;
        changeTotal();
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
        engine = new Engine(model, total, buttons[next]);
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
        return node.parent is null ? HierarchyId.type : effectiveSplit(node.parent);
    }

    int effectiveSplit(Node node)
    {
        if (auto overrideSplit = overrideFor(node))
            return *overrideSplit;
        auto inherited = inheritedSplit(node);
        if (inherited >= 0 && !engine.exhausted(node, cast(HierarchyId) inherited))
            return inherited;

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
        expansions.require(expansionKey, Expansion.init).showPrefix(node, 4 * height, context);
        if (selection.startsWith(prefix))
            selection = node.key;
        return true;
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
        auto previous = HierarchyId.type;
        foreach (child; path[1 .. $])
        {
            auto hierarchy = child.step.hierarchy;
            text ~= hierarchy == previous ? " › " :
                " ›by " ~ lowerLabel(model.hierarchies[hierarchy].label) ~ "› ";
            text ~= child.name;
            previous = hierarchy;
        }
        auto selected = path[$ - 1];
        auto split = effectiveSplit(selected);
        if (selected.key == roots[$ - 1] && split >= 0 && split != previous)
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
                if (row.marker == Marker.leaf && action != Navigate.enter)
                {
                    message = "no children";
                    return false;
                }
                if (action != Navigate.enter)
                {
                    if (row.marker == Marker.collapsed)
                    {
                        expansions[expansionKey].showPrefix(node, 4 * height, context);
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
        // Splits may have changed eligibility while focused (e.g. a total
        // toggle), so make the path to the restored node visible again.
        reconcileSelection();
        revealSelection = true;
        scroll = 0;
        return true;
    }
}

version (unittest)
{
    private struct ChildRow
    {
        string key;
        string name;
    }

    private enum cachedFiles = "\x1f110v";
    private enum fileDataKey = cachedFiles ~ "\x1f111v";
    private enum mountKey = fileDataKey ~ "\x1f63v";
    private enum ramTypes = [
        ChildRow(cachedFiles, "Cached files"),
        ChildRow("\x1f11v", "Process memory (anonymous)"),
        ChildRow("\x1f14v", "Free"),
        ChildRow("\x1f16v", "Kernel"),
    ];
    private enum swapTypes = ramTypes ~ ChildRow("\x1f19v", "Logical swap");
    private enum rootLocations = [ChildRow("\x1f21v", "RAM"), ChildRow("\x1f22v", "Swap")];
    private enum cacheLocations = [ChildRow(cachedFiles ~ "\x1f21v", "RAM")];
    private enum cacheTypes = [ChildRow(fileDataKey, "File data")];
    private enum dataLocations = [ChildRow(fileDataKey ~ "\x1f21v", "RAM")];
    private enum dataFiles = [ChildRow(mountKey, "/"), ChildRow(fileDataKey ~ "\x1f6332v", "/mnt")];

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

        void toggleTotal()
        {
            state.toggleTotal();
            arrange();
        }

        void check(string label, string selectedKey, string nodeKey, int hierarchy, bool active,
            const(ChildRow)[] expected)
        {
            auto node = state.engine.resolve(nodeKey);
            assert(node.key == nodeKey, label);
            assert(rows[state.selected].key == selectedKey, label);
            assert(state.effectiveSplit(node) == hierarchy, label);
            assert(state.isActiveOverride(node) == active, label);

            ChildRow[] children;
            foreach (row; rows)
                if (row.parent is node)
                    children ~= ChildRow(row.key, row.name);
            assert(children == expected, label);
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

unittest // All mode toggles preserve the selected process key.
{
    auto view = TestView.fixture();
    view.split(view.state.root(), HierarchyId.process);
    auto key = view.select("shell (10)").key;
    foreach (_; 0 .. 2)
    {
        view.state.toggleTotal();
        view.arrange();
        assert(view.selected.key == key);
        view.state.toggleAccounting();
        view.arrange();
        assert(view.selected.key == key);
        view.state.cycleColour();
        view.arrange();
        assert(view.selected.key == key);
    }
}

unittest // Returning to RAM selects the deepest surviving ancestor of a vanished swap row.
{
    auto view = TestView.fixture();
    view.state.toggleTotal();
    view.arrange();
    view.split(view.state.root(), HierarchyId.unit);
    auto user = view.select("user.slice");
    view.split(user, HierarchyId.location);
    auto swap = view.select("Swap");
    assert(swap.parent is user);
    auto key = user.key;
    view.state.toggleTotal();
    view.arrange();
    assert(view.selected.key == key);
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
    assert(view.state.breadcrumb(documents) == "RAM › Cached files › File data ›by file› / › documents");
}

unittest // An exhausted split reports why and leaves other splits available.
{
    auto view = TestView.fixture();
    auto root = view.state.root();
    assert(!view.state.split(root, HierarchyId.location, TestView.height));
    assert(view.state.message == "Location is fully split here");
    assert(view.state.effectiveSplit(root) == HierarchyId.type);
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

    // Location is exhausted in the RAM total.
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

unittest // Manual expansion survives a palette rebuild and a round trip through RAM + swap.
{
    import std.algorithm : count;
    auto view = TestView.fixture();
    auto cache = view.select("Cached files");
    view.split(cache, HierarchyId.unit);
    auto key = cache.key;
    size_t children()
    {
        return view.rows.count!(row => row.parent !is null && row.parent.key == key && row.node !is null);
    }
    auto original = children();
    assert(original > 1);

    view.state.cycleColour();
    view.arrange();
    assert(view.selected.key == key && children() == original);

    view.state.toggleTotal();
    view.arrange();
    view.state.toggleTotal();
    view.arrange();
    assert(view.selected.key == key && children() == original);
}

unittest // A. A selected File path survives a change in eligible hints.
{
    auto view = TestView.fixture([HierarchyId.location, HierarchyId.file, HierarchyId.unit]);
    auto data = view.select("File data").key;
    view.press(Navigate.enter);
    view.select("/");
    view.toggleTotal();
    view.check("A swap", mountKey, data, HierarchyId.file, true, dataFiles);
    view.press(Navigate.first);
    view.toggleTotal();
    view.check("A RAM", fileDataKey, data, HierarchyId.file, true, dataFiles);
    view.toggleTotal();
    view.check("A swap again", fileDataKey, data, HierarchyId.file, true, dataFiles);
}

unittest // B. Location is dormant in RAM and takes effect again with swap.
{
    auto view = TestView.fixture();
    view.toggleTotal();
    view.check("B initial swap", "", "", HierarchyId.type, false, swapTypes);
    view.split(view.state.root(), HierarchyId.location);
    view.select("Swap");
    view.toggleTotal();
    view.check("B RAM", "", "", HierarchyId.type, false, ramTypes);
    view.toggleTotal();
    view.check("B swap again", "", "", HierarchyId.location, true, rootLocations);
}

unittest // C. A selected Type path replaces the now-eligible Location override.
{
    auto view = TestView.fixture();
    view.toggleTotal();
    view.check("C initial swap", "", "", HierarchyId.type, false, swapTypes);
    view.split(view.state.root(), HierarchyId.location);
    view.toggleTotal();
    view.check("C RAM", "", "", HierarchyId.type, false, ramTypes);
    view.select("Cached files");
    view.toggleTotal();
    view.check("C swap again", cachedFiles, "", HierarchyId.type, true, swapTypes);
    view.press(Navigate.first);
    view.state.cycleColour();
    view.arrange();
    view.check("C colour", "", "", HierarchyId.type, true, swapTypes);
}

unittest // Saved paths from an inactive focus or accounting do not pin splits.
{
    foreach (differentFocus; [false, true])
    {
        auto view = TestView.fixture([HierarchyId.location, HierarchyId.file]);
        auto data = view.select("File data");
        auto key = data.key;
        auto inactive = differentFocus
            ? ViewState.ExpansionKey(Accounting.fair, key, HierarchyId.file)
            : ViewState.ExpansionKey(Accounting.represented, "", HierarchyId.type);
        view.state.expansions = null;
        view.state.expansions.require(inactive, Expansion.init).showPrefix(data, 10, view.state.context);
        view.press(Navigate.first);

        view.state.toggleTotal();
        view.arrange();
        view.check(differentFocus ? "D focus" : "D accounting", "", key, HierarchyId.location, false, dataLocations);
    }
}


unittest // E. A focused root uses its eligible hints and restores its Location page.
{
    auto view = TestView.fixture([HierarchyId.location, HierarchyId.file]);
    view.toggleTotal();
    view.check("E initial swap", "", "", HierarchyId.type, false, swapTypes);
    view.split(view.state.root(), HierarchyId.type);
    view.select("Cached files");
    view.press(Navigate.right);
    auto data = view.select("File data").key;
    view.press(Navigate.enter);
    view.check("E focused", fileDataKey, data, HierarchyId.location, false, dataLocations);
    view.toggleTotal();
    view.check("E RAM", fileDataKey, data, HierarchyId.file, false, dataFiles);
    view.press(Navigate.toggle);
    view.toggleTotal();
    view.check("E swap again", fileDataKey, data, HierarchyId.location, false, dataLocations);
    view.toggleTotal();
    view.check("E saved File page", fileDataKey, data, HierarchyId.file, false, []);
    assert(view.rows[view.state.selected].marker == Marker.collapsed);
    view.toggleTotal();
    assert(data !in view.state.splits);
    view.split(view.selected, HierarchyId.file);
    view.check("E explicit File", fileDataKey, data, HierarchyId.file, true, dataFiles);
}

unittest // F. A focused Location override survives a dormant interval.
{
    auto view = TestView.fixture();
    view.toggleTotal();
    view.check("F initial swap", "", "", HierarchyId.type, false, swapTypes);
    auto data = view.select("File data").key;
    view.press(Navigate.enter);
    view.split(view.selected, HierarchyId.location);
    view.check("F focused", fileDataKey, data, HierarchyId.location, true, dataLocations);
    view.toggleTotal();
    view.check("F RAM", fileDataKey, data, HierarchyId.file, false, dataFiles);
    view.toggleTotal();
    view.check("F swap again", fileDataKey, data, HierarchyId.location, true, dataLocations);
}

unittest // G. Returning to swap reconciles the selected Type path.
{
    auto view = TestView.fixture();
    view.toggleTotal();
    view.check("G initial swap", "", "", HierarchyId.type, false, swapTypes);
    auto cache = view.select("Cached files").key;
    view.split(view.selected, HierarchyId.location);
    view.check("G explicit Location", cachedFiles, cache, HierarchyId.location, true, cacheLocations);
    view.toggleTotal();
    view.check("G RAM", cachedFiles, cache, HierarchyId.type, false, []);
    assert(view.rows[view.state.selected].marker == Marker.collapsed);
    view.press(Navigate.right);
    view.press(Navigate.toggle);
    view.press(Navigate.right);
    view.select("File data");
    view.toggleTotal();
    view.check("G swap again", fileDataKey, cache, HierarchyId.type, true, cacheTypes);
    view.press(Navigate.first);
    import std.algorithm : map;
    import std.array : array;

    auto overrides = view.state.splits.dup;
    auto keys = view.rows.map!(row => row.key).array;
    auto activeSplits = view.rows.map!(row => row.node is null ? -1 :
        view.state.effectiveSplit(row.node)).array;
    view.state.cycleColour();
    view.arrange();
    view.check("G colour", "", cache, HierarchyId.type, true, cacheTypes);
    assert(view.state.splits == overrides);
    assert(view.rows.map!(row => row.key).array == keys);
    assert(view.rows.map!(row => row.node is null ? -1 :
        view.state.effectiveSplit(row.node)).array == activeSplits);
}

unittest // H. A nested expansion belongs to the specific child list.
{
    auto view = TestView.fixture([HierarchyId.location, HierarchyId.file]);
    view.toggleTotal();
    view.check("H initial swap", "", "", HierarchyId.type, false, swapTypes);
    view.split(view.state.root(), HierarchyId.type);
    view.select("Cached files");
    assert(view.rows[view.state.selected].marker == Marker.collapsed);
    view.press(Navigate.right);
    auto data = view.select("File data").key;
    assert(view.rows[view.state.selected].marker == Marker.collapsed);
    view.press(Navigate.right);
    view.check("H expanded", fileDataKey, data, HierarchyId.location, false, dataLocations);
    view.press(Navigate.first);
    view.toggleTotal();
    view.check("H RAM", "", data, HierarchyId.file, false, []);
    view.select("File data");
    assert(view.rows[view.state.selected].marker == Marker.collapsed);
    view.press(Navigate.first);
    view.toggleTotal();
    view.check("H swap again", "", data, HierarchyId.location, false, dataLocations);
    view.select("File data");
    assert(view.rows[view.state.selected].marker == Marker.expanded);
}
