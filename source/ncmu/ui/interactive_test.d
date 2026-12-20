module ncmu.ui.interactive_test;

version (unittest)
{
    import std.algorithm : any;
    import std.file : readText;
    import std.string : join, strip;

    import ncmu.model.json : parseModel;
    import ncmu.model.model : Axis, Tree, TreeId;
    import ncmu.model.palette : ACTIVE, BG, Color;
    import ncmu.ui.cells : CellBuffer, initLocale;
    import ncmu.ui.render : Geometry, render;
    import ncmu.view.layout : Marker, Row;
    import ncmu.view.state : AxisState, Navigate;

    private auto fixture()
    {
        return parseModel(readText("tests/fixtures/model.json"));
    }

    private string textAt(const ref CellBuffer screen, int y, int x, int end)
    {
        import std.array : appender;

        auto text = appender!string();
        foreach (column; x .. end)
            text.put(screen.at(column, y).glyph);
        return text.data;
    }

    private struct Navigation
    {
        bool showPanel = true;
        Geometry geometry;
        Tree tree;
        AxisState state;
        Row[] rows;

        this(Tree tree, int width = 100, int height = 30)
        {
            this.tree = tree;
            state = AxisState(tree.root.key);
            state.bind(tree);
            resize(width, height);
        }

        void press(Navigate action)
        {
            if (state.navigate(action, rows, geometry.listHeight) && !geometry.tooSmall)
                rows = state.arrange(tree, geometry.listHeight, geometry.nameWidth);
        }

        void resize(int width, int terminalHeight)
        {
            geometry = Geometry(width, terminalHeight, showPanel, tree.types);
            if (!geometry.tooSmall)
                rows = state.arrange(tree, geometry.listHeight, geometry.nameWidth);
        }

        void tab()
        {
            showPanel = !showPanel;
            resize(geometry.width, geometry.height);
        }

        void selectRow(scope bool delegate(ref const Row) matches)
        {
            import std.algorithm : countUntil;

            auto position = rows.countUntil!((ref row) => matches(row));
            assert(position >= 0);
            press(Navigate.first);
            foreach (_; 0 .. position)
                press(Navigate.down);
        }

        ref const(Row) selected() const
        {
            return rows[state.selected];
        }
    }

    private Navigation navigation()
    {
        return Navigation(fixture().trees[TreeId("ram", Axis.type)]);
    }
}

unittest // The initial 100×30 frame matches the synthetic snapshot.
{
    initLocale();
    auto model = fixture();
    auto tree = model.trees[TreeId("ram", Axis.type)];
    auto state = AxisState(tree.root.key);
    auto geometry = Geometry(100, 30, true, tree.types);
    auto screen = render(model, tree, state,
        state.arrange(tree, geometry.listHeight, geometry.nameWidth), geometry);

    assert(screen.textAt(0, 0, 100).strip ==
        "ncmu  Expanded tree  RAM · fair share · Snapshot 2000-01-01T00:00:00Z");
    assert(screen.textAt(1, 0, 100).strip == "[1 Type]  2 Units  3 Processes  4 Files");
    assert(screen.textAt(3, 0, 30).strip == "RAM");
    assert(screen.textAt(3, 90, 100).strip == "6.05 KiB");
    assert(screen.textAt(6, 30, 47).strip == "SHARE OF VIEW");
    assert(screen.textAt(6, 48, 56).strip == "SIZE");
    assert(screen.textAt(6, 60, 100).strip == "NAME");
    assert(screen.textAt(8, 47, 57) == "▏4.00 KiB ");
    assert(screen.textAt(8, 57, 100).strip == "├─  Free");
    assert(screen.textAt(9, 48, 56) == "1.95 KiB");
    foreach (x; 47 .. screen.width)
        assert(screen.at(x, 8).bg == ACTIVE);
    assert(screen.at(48, 9).bg == BG);

    assert(screen.textAt(6, 0, 29).strip == "SELECTED");
    assert(screen.textAt(7, 0, 29).strip == "Free");
    assert(screen.textAt(8, 0, 29).strip == "4.00 KiB");
    assert(screen.textAt(9, 0, 29).strip == "66.1% view · 66.1% parent");
    assert(screen.textAt(10, 0, 29).strip == "BREAKDOWN");
    assert(screen.textAt(12, 0, 29).strip == "RAM currently unused.");
}

unittest // Every heading fits even at the panel cutoff and the minimum width.
{
    import ncmu.model.model : Accounting, Grouping;

    initLocale();
    auto model = fixture();
    auto tree = model.trees[TreeId("ram", Axis.type)];
    auto state = AxisState(tree.root.key);
    foreach (width; 60 .. 251)
        foreach (panel; [false, true])
            foreach (accounting; [Accounting.fair, Accounting.rss])
            {
                auto geometry = Geometry(width, 16, panel, tree.types);
                auto screen = render(model, tree, state, [], geometry, -1,
                    TreeId("ram", Axis.type, Grouping.init, accounting));
                auto y = geometry.firstRow - 2;
                assert(screen.textAt(y, geometry.listX, geometry.listX + geometry.barWidth).strip ==
                    (accounting == Accounting.rss ? "MAPPED BYTES" : "SHARE OF VIEW"));
                assert(screen.textAt(y, geometry.nameX - 9, geometry.nameX).strip == "SIZE");
                assert(screen.textAt(y, geometry.nameX + 3, width).strip == "NAME");
            }
}

unittest // A fully painted row retains its colours and has a visible selection marker.
{
    import ncmu.model.palette : ACCENT, PARENT_SPAN, TRACK;

    initLocale();
    auto model = fixture();
    auto tree = model.trees[TreeId("ram", Axis.type)];
    auto state = AxisState(tree.root.key);
    auto geometry = Geometry(100, 30, false, tree.types);
    auto rows = state.arrange(tree, geometry.listHeight, geometry.nameWidth);
    rows[0].start = 0;
    rows[0].end = tree.root.bytes;
    rows[0].bytes = tree.root.bytes;
    auto comp = rows[0].comp.dup;
    foreach (ref amount; comp)
        if (amount > 0)
            amount = tree.root.bytes;
    rows[0].comp = comp;
    auto active = render(model, tree, state, rows, geometry);
    state.navigate(Navigate.down, rows, geometry.listHeight);
    auto plain = render(model, tree, state, rows, geometry);
    auto y = geometry.firstRow;
    foreach (x; geometry.listX .. geometry.listX + geometry.barWidth)
    {
        auto painted = active.at(x, y);
        assert(painted == plain.at(x, y));
        assert(painted.bg != TRACK && painted.bg != PARENT_SPAN);
    }
    auto cueX = geometry.listX + geometry.barWidth;
    auto cue = active.at(cueX, y);
    assert(cue.glyph == '▏' && cue.fg == ACCENT && cue.bg == ACTIVE);
    assert(cue.fg.indexed != cue.bg.indexed && cue.fg.ansi != cue.bg.ansi);
    assert(plain.at(cueX, y).glyph == ' ');
}

unittest // At 80×16 all selection metrics fit, with breakdown before the shortened description.
{
    initLocale();
    auto model = fixture();
    auto tree = model.trees[TreeId("ram", Axis.type)];
    auto view = Navigation(tree, 80, 16);
    view.press(Navigate.down);
    auto screen = render(model, tree, view.state, view.rows, view.geometry);
    auto top = view.geometry.firstRow - 2;
    string[] panelLines;
    foreach (y; top .. view.geometry.footerY)
        panelLines ~= screen.textAt(y, 0, view.geometry.listX - 1).strip;
    assert(panelLines == [
        "Cached files",
        "1.95 KiB",
        "32.3% view · 32.3% parent",
        "+2 more",
        "Files and filesystem…",
    ], panelLines.join("\n"));

    view.press(Navigate.last);
    screen = render(model, tree, view.state, view.rows, view.geometry);
    assert(screen.textAt(top + 3, 0, view.geometry.listX - 1).strip == "+8 more");
    assert(screen.textAt(top + 4, 0, view.geometry.listX - 1).strip == "Open this row to show…");

    view.press(Navigate.up);
    view.press(Navigate.enter);
    screen = render(model, tree, view.state, view.rows, view.geometry);
    assert(screen.textAt(top + 2, 0, view.geometry.listX - 1).strip == "100% view · 100% parent");
}

unittest // At 60×16 the subtitle gives way to all capture metadata.
{
    initLocale();
    auto model = fixture();
    auto tree = model.trees[TreeId("ram", Axis.type)];
    auto view = Navigation(tree);
    view.resize(60, 16);
    auto screen = render(model, tree, view.state, view.rows, view.geometry);
    assert(screen.textAt(0, 0, 60).strip ==
        "ncmu  RAM · fair share · Snapshot 2000-01-01T00:00:00Z");

    model.perspectives = ["dirty"];
    tree = model.trees[TreeId("dirty", Axis.type)];
    view = Navigation(tree);
    view.resize(60, 16);
    screen = render(model, tree, view.state, view.rows, view.geometry);
    assert(screen.textAt(0, 0, 60).strip ==
        "ncmu  Not yet on disk · fair share · 2000-01-01T00:00:00Z");
}

unittest // At 50×10 the renderer displays the size diagnostic.
{
    initLocale();
    auto model = fixture();
    auto tree = model.trees[TreeId("ram", Axis.type)];
    auto state = AxisState(tree.root.key);
    auto screen = render(model, tree, state, [], Geometry(50, 10, true, tree.types));
    assert(screen.textAt(0, 0, 50).strip == "Window too small");
}

unittest // Space hides children, and Right on the collapsed row opens them in place.
{
    auto view = navigation();
    view.press(Navigate.down);
    assert(view.selected.name == "Cached files" && view.selected.marker == Marker.expanded);
    assert(view.rows.any!(row => row.name == "fixture filesystem"));

    view.press(Navigate.toggle);
    assert(view.selected.name == "Cached files" && view.selected.marker == Marker.collapsed);
    assert(!view.rows.any!(row => row.name == "fixture filesystem"));

    view.press(Navigate.right);
    assert(view.state.root(view.tree).name == "RAM");
    assert(view.selected.name == "Cached files" && view.selected.marker == Marker.expanded);
    assert(view.rows.any!(row => row.name == "fixture filesystem"));
    view.press(Navigate.right);
    assert(view.state.root(view.tree) is view.tree.root);
    assert(view.selected.name == "fixture filesystem");
}

unittest // Left folds an expanded row and then selects its parent.
{
    auto view = navigation();
    view.press(Navigate.down);
    view.press(Navigate.down);
    assert(view.selected.name == "fixture filesystem" && view.selected.marker == Marker.expanded);

    view.press(Navigate.left);
    assert(view.selected.name == "fixture filesystem" && view.selected.marker == Marker.collapsed);
    assert(!view.rows.any!(row => row.name == "File data"));

    view.press(Navigate.left);
    assert(view.selected.name == "Cached files");
}

unittest // Back restores the previous rows and selection after changes in the focused root.
{
    auto view = navigation();
    view.press(Navigate.down);
    auto previous = view.rows;
    auto key = view.selected.key;
    assert(view.state.atTop());

    view.press(Navigate.enter);
    assert(!view.state.atTop());
    assert(view.state.root(view.tree).name == "Cached files");
    assert(view.selected.name == "fixture filesystem" && view.selected.marker == Marker.expanded);
    view.press(Navigate.left);
    assert(view.selected.marker == Marker.collapsed);
    view.press(Navigate.left);
    assert(view.state.root(view.tree).name == "Cached files");
    assert(view.selected.marker == Marker.collapsed);

    view.press(Navigate.back);
    assert(view.state.atTop());
    assert(view.state.root(view.tree) is view.tree.root);
    assert(view.selected.key == key);
    assert(view.rows == previous);
}

unittest // Enter on a leaf and Back at the original root explain why the view stays put.
{
    auto view = navigation();
    assert(view.selected.name == "Free");
    view.press(Navigate.enter);
    assert(view.state.message == "no children");
    assert(view.state.root(view.tree).name == "RAM" && view.selected.name == "Free");

    view.press(Navigate.back);
    assert(view.state.atTop());
    assert(view.state.root(view.tree).name == "RAM" && view.selected.name == "Free");
}

unittest // More pages in hidden children and selects the first new one.
{
    foreach (action; [Navigate.enter, Navigate.toggle, Navigate.right])
    {
        auto view = navigation();
        view.selectRow((ref row) => row.name == "File data");
        if (view.selected.marker == Marker.collapsed)
            view.press(Navigate.right);
        view.selectRow((ref row) => row.node is null && row.parent.name == "File data");
        view.press(action);
        assert(view.state.atTop());
        assert(view.selected.name == "fixture extent 003");
    }
}

unittest // Resize retains the paging row and scrolls to keep it selected.
{
    auto view = navigation();
    view.selectRow((ref row) => row.node is null && row.parent.name == "File data");
    auto rows = view.rows;
    auto key = view.selected.key;

    view.resize(70, 16);
    assert(view.rows == rows && view.selected.key == key);
    assert(view.rows.length > view.geometry.listHeight);
    assert(view.state.scroll > 0);
    assert(view.state.scroll <= view.state.selected);
    assert(view.state.selected < view.state.scroll + view.geometry.listHeight);

    view.resize(100, 50);
    assert(view.rows == rows && view.selected.key == key);
}

unittest // Back uses only the root stack when the window cannot show rows.
{
    auto view = navigation();
    view.selectRow((ref row) => row.name == "Cached files");
    auto key = view.selected.key;
    view.press(Navigate.enter);
    auto small = Geometry(50, 10, true, view.tree.types);
    assert(small.tooSmall && small.listHeight == 0);
    assert(!view.state.navigate(Navigate.down, [], small.listHeight));
    assert(view.state.root(view.tree).name == "Cached files");
    assert(view.state.navigate(Navigate.back, [], small.listHeight));
    assert(view.state.root(view.tree) is view.tree.root);
    view.rows = view.state.arrange(view.tree, 17, 43);
    assert(view.selected.key == key);
}

unittest // A page also includes the last child when it would leave a singleton remainder.
{
    import std.algorithm : count;

    auto view = navigation();
    view.selectRow((ref row) => row.name == "File data");
    view.resize(100, 17);
    view.press(Navigate.enter);
    assert(view.geometry.listHeight == 4);
    foreach (_; 0 .. 5)
    {
        view.selectRow((ref row) => row.node is null);
        view.press(Navigate.enter);
    }
    view.selectRow((ref row) => row.node is null);
    assert(view.selected.hiddenCount == 17);
    auto before = view.rows.count!(row => row.node !is null);
    view.press(Navigate.enter);
    assert(view.rows.count!(row => row.node !is null) - before == 17);
    assert(!view.rows.any!(row => row.node is null));
}


unittest // Moving the selection changes the bar backgrounds and preserves the painted segments.
{
    initLocale();
    auto model = fixture();
    auto view = Navigation(model.trees[TreeId("ram", Axis.type)]);
    enum free = Color(103, 7);
    enum track = Color(234, 0);
    enum parentSpan = Color(239, 2);
    enum selectedParentSpan = Color(240, 0);

    auto freeSelected = render(model, view.tree, view.state, view.rows, view.geometry);
    view.press(Navigate.down);
    auto cacheSelected = render(model, view.tree, view.state, view.rows, view.geometry);

    assert(freeSelected.textAt(8, 30, 47) == "           ▎     ");
    assert(cacheSelected.textAt(8, 30, 47) == freeSelected.textAt(8, 30, 47));
    foreach (x; 30 .. 41)
    {
        assert(freeSelected.at(x, 8).fg == track && freeSelected.at(x, 8).bg == free);
        assert(cacheSelected.at(x, 8).fg == track && cacheSelected.at(x, 8).bg == free);
    }
    assert(freeSelected.at(41, 8).fg == free && freeSelected.at(41, 8).bg == selectedParentSpan);
    assert(cacheSelected.at(41, 8).fg == free && cacheSelected.at(41, 8).bg == parentSpan);
    foreach (x; 42 .. 47)
    {
        assert(freeSelected.at(x, 8).bg == selectedParentSpan);
        assert(cacheSelected.at(x, 8).bg == parentSpan);
    }
    // Cached files starts in a partial cell with the parent tint on the left.
    assert(freeSelected.at(41, 9).fg == parentSpan);
    assert(cacheSelected.at(41, 9).fg == selectedParentSpan);
    assert(cacheSelected.at(41, 9).bg == freeSelected.at(41, 9).bg);
    assert(cacheSelected.at(59, 9).glyph == '▾' && cacheSelected.at(59, 9).bg == ACTIVE);
}


unittest // A paging row inherits hatching from its unresolved parent.
{
    import std.algorithm : countUntil;
    import std.json : JSONValue, parseJSON;

    auto input = parseJSON(readText("tests/fixtures/model.json"));
    input["trees"]["ram"]["type"]["children"].array[1]["children"].array[0]
        ["children"].array[1]["role"] = JSONValue("remainder");
    auto model = parseModel(input.toString());
    auto tree = model.trees[TreeId("ram", Axis.type)];
    auto view = Navigation(tree);
    view.selectRow((ref row) => row.name == "File data");
    view.press(Navigate.enter);
    auto geometry = Geometry(100, 30, true, tree.types);
    auto position = view.rows.countUntil!(row => row.node is null);
    assert(position >= 0);
    assert(view.rows[position].parent.unresolved);
    auto screen = render(model, tree, view.state, view.rows, geometry);
    auto row = geometry.firstRow + cast(int) position;
    auto barStart = geometry.listX;
    assert(screen.textAt(row, barStart, barStart + geometry.barWidth).any!(ch => ch == '░'));
}


version (unittest)
private Tree wideTree(bool deep = false)
{
    import std.format : format;
    import ncmu.model.model : Node;
    import ncmu.model.palette : typePalette;

    auto tree = new Tree;
    tree.types = [typePalette[0]];
    tree.root = new Node;
    tree.byKey[""] = tree.root;
    foreach (i; 0 .. 50)
    {
        auto child = new Node;
        child.name = format!"item-%02d"(i);
        child.key = "\x1f" ~ child.name;
        child.bytes = 100 - i;
        child.comp = [child.bytes];
        child.parent = tree.root;
        child.siblingIndex = i;
        tree.root.children ~= child;
        tree.root.bytes += child.bytes;
        tree.byKey[child.key] = child;
    }
    tree.root.comp = [tree.root.bytes];
    auto subtree = tree.root.children[30];
    auto inside = new Node;
    inside.name = "inside";
    inside.key = subtree.key ~ "\x1finside";
    inside.bytes = subtree.bytes;
    inside.comp = [inside.bytes];
    inside.parent = subtree;
    subtree.children = [inside];
    tree.byKey[inside.key] = inside;

    if (deep)
    {
        foreach (index; [0, 3, 10, 30, 45])
        {
            auto branch = tree.root.children[index];
            auto parent = index == 30 ? inside : branch;
            foreach (i; 0 .. 64)
            {
                auto child = new Node;
                child.name = format!"part-%02d"(i);
                child.key = parent.key ~ '\x1f' ~ child.name;
                child.bytes = parent.bytes / 64 + (i < parent.bytes % 64);
                child.comp = [child.bytes];
                child.parent = parent;
                child.siblingIndex = i;
                parent.children ~= child;
                tree.byKey[child.key] = child;
            }
        }
    }
    return tree;
}

unittest // First expansion is capped, and folding preserves paging across resize.
{
    import std.algorithm : filter;
    import std.array : array;

    auto view = Navigation(wideTree(true), 60, 16);
    auto branch = view.tree.root.children[0];
    assert(view.selected.node is branch && view.selected.marker == Marker.collapsed);
    auto siblings = view.rows[1 .. $];
    view.press(Navigate.right);
    assert(view.selected.node is branch && view.selected.marker == Marker.expanded);
    auto page = view.rows[1 .. $].filter!(row => row.parent is branch).array;
    assert(page.length == 4 * view.geometry.listHeight + 1);
    assert(page[$ - 1].hiddenCount == branch.children.length - 4 * view.geometry.listHeight);
    assert(view.rows[1 + page.length .. $] == siblings);
    view.selectRow((ref row) => row.node is null && row.parent is branch);
    view.press(Navigate.right);
    auto paged = view.rows;

    view.selectRow((ref row) => row.node is branch);
    view.press(Navigate.toggle);
    assert(view.rows[1 .. $] == siblings);
    view.resize(100, 18);
    view.press(Navigate.toggle);
    assert(view.rows == paged);
}

unittest // Opening a branch leaves its grandchildren collapsed until opened explicitly.
{
    auto view = Navigation(wideTree(true));
    auto nested = view.tree.root.children[30];
    view.press(Navigate.last);
    view.press(Navigate.enter);
    view.selectRow((ref row) => row.node is nested);
    view.press(Navigate.right);
    assert(view.selected.node is nested && view.selected.marker == Marker.expanded);
    view.press(Navigate.right);
    assert(view.selected.name == "inside" && view.selected.marker == Marker.collapsed);
    view.press(Navigate.right);
    assert(view.selected.marker == Marker.expanded);
    auto expanded = view.rows;
    view.selectRow((ref row) => row.node is nested);
    view.press(Navigate.left);
    assert(!view.rows.any!(row => row.name == "inside"));
    view.press(Navigate.right);
    assert(view.rows == expanded);
}

unittest // Every palette swatch fits above the footer at the minimum size.
{
    import ncmu.model.palette : typePalette;

    initLocale();
    auto model = fixture();
    auto tree = model.trees[TreeId("ram", Axis.type)];
    tree.types = typePalette.dup;
    // Keep the real layout and compositional indexes consistent with the new palette.
    import ncmu.model.model : Node;
    void remap(Node node)
    {
        node.comp.length = tree.types.length;
        foreach (child; node.children)
            remap(child);
    }
    remap(tree.root);

    auto geometry = Geometry(60, 16, true, tree.types);
    assert(geometry.listHeight > 0);
    auto state = AxisState(tree.root.key);
    auto rows = state.arrange(tree, geometry.listHeight, geometry.nameWidth);
    auto screen = render(model, tree, state, rows, geometry);
    string legend;
    foreach (y; geometry.footerY + 1 .. geometry.height - 2)
        legend ~= screen.textAt(y, 0, geometry.width) ~ "\n";
    import std.algorithm : canFind, count;
    assert(legend.count('■') + legend.count('░') == tree.types.length);
    foreach (type; tree.types)
        assert(legend.canFind(type.legend), type.legend);
}

unittest // Both ends of the wrapped help remain readable at 60×16.
{
    import std.algorithm : canFind;
    import ncmu.ui.render : helpScrollLimit;

    initLocale();
    auto model = fixture();
    auto tree = model.trees[TreeId("ram", Axis.type)];
    auto state = AxisState(tree.root.key);
    auto geometry = Geometry(60, 16, true, tree.types);
    auto limit = helpScrollLimit(geometry.width, geometry.height);
    assert(limit > 0);
    auto first = render(model, tree, state, [], geometry, 0);
    auto last = render(model, tree, state, [], geometry, limit);
    assert(first.textAt(1, 0, geometry.width).canFind("Select a row"));
    string tail;
    foreach (y; 1 .. geometry.height - 1)
        tail ~= last.textAt(y, 0, geometry.width).strip ~ " ";
    assert(tail.canFind("Represented assigns each page wholly to one selected mapping process."));
    assert(tail.canFind("Everything they use counts mapped bytes, including shared bytes."));
    assert(!tail.canFind("…"));
}

unittest // Changing panel visibility leaves the expanded rows unchanged.
{
    auto view = navigation();
    view.press(Navigate.last);
    auto rows = view.rows;
    auto key = view.selected.key;
    view.tab();
    assert(view.rows == rows && view.selected.key == key);
}

version (unittest)
private struct Lifecycle
{
    import std.algorithm : all, canFind, clamp, count, endsWith, max, startsWith;
    import ncmu.view.layout : moreSuffix;

    enum resize = Navigate.max + 1;
    enum tab = resize + 1;

    Navigation view;
    string[] roots;
    string selection;

    this(Tree tree)
    {
        view = Navigation(tree);
        roots = [tree.root.key];
        selection = view.selected.key;
    }

    void check(int input, const int[2] size, string context)
    {
        auto oldRows = view.rows;
        auto oldRoot = roots[$ - 1];
        int height = view.geometry.listHeight;
        bool movement, expanding, folding, paging;
        Row row;
        if (input < resize)
        {
            auto action = cast(Navigate) input;
            bool backing = action == Navigate.back;
            if (height)
            {
                int position = view.state.selected;
                row = oldRows[position];
                auto opens = action == Navigate.toggle || action == Navigate.right ||
                    action == Navigate.enter;
                paging = opens && row.node is null;
                expanding = opens && action != Navigate.enter && row.marker == Marker.collapsed;
                folding = row.marker == Marker.expanded &&
                    (action == Navigate.toggle || action == Navigate.left);

                if (paging)
                {
                    size_t first;
                    while (row.shownChildren.canFind(first))
                        ++first;
                    selection = row.parent.children[first].key;
                }
                else if (action == Navigate.enter && row.marker != Marker.leaf)
                {
                    roots ~= row.key;
                    selection = null;
                }
                movement = action <= Navigate.last;
                if (movement)
                {
                    immutable int[6] deltas = [-1, 1, -height, height,
                        -position, cast(int) oldRows.length - 1 - position];
                    selection = oldRows[clamp(position + deltas[action],
                        0, cast(int) oldRows.length - 1)].key;
                }
                if (action == Navigate.left && !folding && row.parent.key != oldRoot)
                    selection = row.parent.key;
                if (action == Navigate.right && row.marker == Marker.expanded)
                    selection = oldRows[position + 1].key;
            }
            if (backing && roots.length > 1)
            {
                selection = oldRoot;
                roots.length--;
            }
            view.press(action);
        }
        else if (input == tab)
            view.tab();
        else
            view.resize(size[0], size[1]);

        auto root = roots[$ - 1];
        assert(view.state.root(view.tree).key == root, context);
        height = view.geometry.listHeight;
        if (!height)
            return;
        auto rows = view.rows;
        if (!selection.length)
            selection = rows[0].key;
        if (selection.endsWith(moreSuffix) && !rows.any!(r => r.key == selection))
        {
            auto parentKey = selection[0 .. $ - moreSuffix.length];
            selection = parentKey == root ? rows[0].key : parentKey;
        }

        assert(view.selected.key == selection, context ~ " selection");
        assert(!movement || rows == oldRows, context ~ " movement changed rows");
        assert(view.state.atTop() == (roots.length == 1), context ~ " stack depth");
        if (paging)
        {
            assert(row.shownChildren.all!(i => rows.any!(r => r.node is row.parent.children[i])),
                context ~ " page removed a previously visible child");
            auto added = rows.count!(r => r.parent is row.parent && r.node !is null) -
                row.shownChildren.length;
            auto expected = row.hiddenCount <= 4 * height + 1 ? row.hiddenCount : 4 * height;
            assert(added == expected, context ~ " page size");
        }
        assert(!folding || !rows.any!(r => r.key.startsWith(row.key ~ '')),
            context ~ " folded row shows descendants");
        assert(!expanding || view.selected.marker == Marker.expanded, context ~ " collapsed after opening");
        auto scroll = view.state.scroll;
        auto selected = view.state.selected;
        assert(0 <= scroll && scroll <= selected && selected < scroll + height &&
            scroll <= max(0, cast(int) rows.length - height), context ~ " scroll bounds");
    }
}

unittest // Exercise the same transition oracle on both trees, 300 fixed seeds each.
{
    import std.format : format;
    import std.random : Mt19937, uniform;

    immutable int[2][] sizes = [[50, 10], [60, 16], [70, 16], [80, 24],
        [100, 17], [100, 30], [100, 50], [250, 70]];

    foreach (name, tree; ["fixture": fixture().trees[TreeId("ram", Axis.type)], "wide": wideTree(true)])
        foreach (seed; 0 .. 300)
        {
            auto random = Mt19937(seed);
            auto view = Lifecycle(tree);
            foreach (step; 0 .. 80)
            {
                auto input = uniform(0, Lifecycle.tab + 1, random);
                auto size = sizes[uniform(0, sizes.length, random)];
                view.check(input, size, format!"%s seed %s step %s input %s size %s"(
                    name, seed, step, input, size));
            }
        }
}

unittest // Outside and pruned names are muted until selected.
{
    import std.algorithm : countUntil;
    import ncmu.model.palette : MUTED, TEXT;

    initLocale();
    auto model = fixture();
    auto tree = model.trees[TreeId("ram", Axis.files)];
    auto view = Navigation(tree);
    auto screen = render(model, tree, view.state, view.rows, view.geometry);
    auto nameX = view.geometry.nameX + 4;
    foreach (name, foreground; ["metadata": TEXT, "<7 more under RAM>": MUTED, "<not file memory>": MUTED])
    {
        auto position = view.rows.countUntil!(row => row.name == name);
        assert(position >= 0);
        auto y = view.geometry.firstRow + cast(int) position;
        assert(screen.textAt(y, nameX, screen.width).strip == name);
        assert(screen.at(nameX, y).fg == foreground);
    }

    foreach (name; ["<7 more under RAM>", "<not file memory>"])
    {
        view.selectRow((ref row) => row.name == name);
        screen = render(model, tree, view.state, view.rows, view.geometry);
        auto y = view.geometry.firstRow + view.state.selected - view.state.scroll;
        assert(screen.at(nameX, y).fg == TEXT && screen.at(nameX, y).bg == ACTIVE);
    }
}

version (unittest)
{
    import std.algorithm : countUntil;
    import ncmu.model.model : Accounting, Grouping;
    import ncmu.model.palette : MUTED;
    import ncmu.view.state : ViewState;
}

unittest // Returning to an axis restores its root stack, folded row and selection.
{
    auto model = fixture();
    ViewState view;
    auto tree = view.tree(model);
    view.current.bind(tree);
    enum height = 17;
    enum width = 43;
    auto rows = view.current.arrange(tree, height, width);
    assert(view.current.selected == 0 && rows[0].name == "Free");
    view.current.navigate(Navigate.down, rows, height);
    assert(rows[view.current.selected].name == "Cached files");
    assert(view.current.navigate(Navigate.enter, rows, height));
    rows = view.current.arrange(tree, height, width);
    assert(rows[view.current.selected].name == "fixture filesystem");
    assert(view.current.navigate(Navigate.toggle, rows, height));

    view.axis = Axis.units;
    auto units = view.tree(model);
    view.current.bind(units);
    rows = view.current.arrange(units, height, width);
    assert(view.current.root(units) is units.root);
    assert(rows[view.current.selected].name == "fixture-main.service");

    view.axis = Axis.type;
    view.current.bind(tree);
    rows = view.current.arrange(tree, height, width);
    assert(view.current.root(tree).name == "Cached files");
    assert(rows[view.current.selected].name == "fixture filesystem");
    assert(rows[view.current.selected].marker == Marker.collapsed);
    assert(!rows.any!(row => row.name == "File data"));
    assert(view.current.navigate(Navigate.back, rows, height));
    rows = view.current.arrange(tree, height, width);
    assert(view.current.root(tree) is tree.root);
    assert(rows[view.current.selected].name == "Cached files");
}

unittest // Returning to an axis restores its pages, selection and scroll.
{
    auto model = fixture();
    auto tree = wideTree();
    model.trees[TreeId("ram", Axis.type)] = tree;
    ViewState view;
    view.current.bind(tree);
    auto rows = view.current.arrange(tree, 50, 43);
    auto position = rows.countUntil!(row => row.name == "item-30");
    assert(position > 0);
    foreach (_; 0 .. position)
        view.current.navigate(Navigate.down, rows, 50);
    rows = view.current.arrange(tree, 3, 43);
    assert(rows[view.current.selected].name == "item-30");
    view.current.navigate(Navigate.last, rows, 3);
    assert(view.current.navigate(Navigate.enter, rows, 3));
    rows = view.current.arrange(tree, 3, 43);
    view.current.navigate(Navigate.last, rows, 3);
    assert(rows.any!(row => row.name == "item-30"));
    auto scroll = view.current.scroll;
    auto selection = rows[view.current.selected].key;
    auto previous = rows;
    assert(scroll > 0);

    view.axis = Axis.files;
    auto files = view.tree(model);
    view.current.bind(files);
    view.current.arrange(files, 3, 43);
    view.axis = Axis.type;
    view.current.bind(tree);
    rows = view.current.arrange(tree, 3, 43);
    assert(rows == previous);
    assert(view.current.scroll == scroll);
    assert(rows[view.current.selected].key == selection);
}

unittest // Perspective changes resolve a shared unit by path and pin it outside the new page.
{
    auto model = fixture();
    auto ram = model.trees[TreeId("ram", Axis.units)];
    // Give Swap more visible candidates than fit in a short list.
    auto swap = wideTree();
    auto service = swap.root.children[$ - 1];
    swap.byKey.remove(service.key);
    service.name = ram.root.children[1].name;
    service.key = ram.root.children[1].key;
    swap.byKey[service.key] = service;
    model.trees[TreeId("swap", Axis.units)] = swap;

    ViewState view;
    view.axis = Axis.units;
    view.current.bind(ram);
    auto rows = view.current.arrange(ram, 5, 43);
    view.current.navigate(Navigate.down, rows, 5);
    assert(rows[view.current.selected].name == "fixture.service");

    view.nextPerspective(model);
    assert(view.tree(model) is swap);
    view.current.bind(swap);
    rows = view.current.arrange(swap, 5, 43);
    assert(rows[0].node !is service);
    assert(rows[view.current.selected].node is service);
}

unittest // A cached tree reveals a new selection through its folded ancestor.
{
    import std.algorithm : filter;
    import std.array : array;

    auto a = wideTree(true);
    auto b = wideTree(true);
    auto view = Navigation(b, 60, 16);
    auto branch = b.root.children[0];

    view.press(Navigate.last);
    view.press(Navigate.enter);
    view.selectRow((ref row) => row.node is b.root.children[3]);
    assert(view.selected.marker == Marker.collapsed);
    view.press(Navigate.right);
    view.selectRow((ref row) => row.node is branch);
    assert(view.selected.marker == Marker.collapsed);
    view.press(Navigate.right);
    auto shown = view.rows.filter!(row => row.parent is branch && row.node !is null).array;
    auto target = branch.children[20];
    assert(!shown.any!(row => row.node is target));
    view.press(Navigate.left);
    auto folded = view.rows;
    assert(!folded.any!(row => row.parent is branch));

    view.tree = a;
    view.state.bind(a);
    view.resize(60, 16);
    assert(view.selected.key == branch.key);
    if (view.selected.marker == Marker.collapsed)
        view.press(Navigate.right);
    foreach (_; 0 .. 2)
    {
        if (view.rows.any!(row => row.key == target.key))
            break;
        view.selectRow((ref row) => row.parent is a.root.children[0] && row.node is null);
        view.press(Navigate.right);
    }
    view.selectRow((ref row) => row.key == target.key);

    view.tree = b;
    view.state.bind(b);
    view.resize(60, 16);
    assert(view.selected.node is target);
    assert(view.rows.any!(row => row.node is branch && row.marker == Marker.expanded));
    auto revealed = view.rows.filter!(row => row.parent is branch && row.node !is null).array;
    assert(revealed.length == shown.length + 1);
    assert(revealed.filter!(row => row.node !is target).array == shown);
    assert(view.rows.filter!(row => row.node !is branch && row.parent !is branch).array
        == folded.filter!(row => row.node !is branch).array);

    view.selectRow((ref row) => row.parent is branch && row.node is null);
    view.press(Navigate.right);
    assert(view.selected.node is branch.children[shown.length]);
    auto paged = view.rows.filter!(row => row.parent is branch && row.node !is null).array;
    assert(paged.length - revealed.length == 4 * view.geometry.listHeight);
    assert(paged.any!(row => row.node is target));
}

unittest // Back after a tree switch restores the saved page and selects the visible ancestor.
{
    auto a = wideTree(true);
    auto b = wideTree(true);
    auto view = Navigation(b, 60, 16);
    auto branch = b.root.children[30];
    auto target = branch.children[0];
    while (!view.rows.any!(row => row.node is branch))
    {
        assert(view.rows[$ - 1].node is null && view.rows[$ - 1].parent is b.root);
        view.press(Navigate.last);
        view.press(Navigate.enter);
    }
    view.selectRow((ref row) => row.node is branch);
    assert(view.selected.marker == Marker.collapsed);
    view.press(Navigate.right);
    view.press(Navigate.left);
    assert(view.selected.marker == Marker.collapsed);
    assert(view.rows.any!(row => row.hiddenCount > 0));
    auto saved = view.rows;

    view.tree = a;
    view.resize(60, 16);
    assert(view.selected.key == branch.key && view.selected.marker == Marker.collapsed);
    view.press(Navigate.right);
    view.selectRow((ref row) => row.key == target.key);
    assert(view.selected.node.children.length > 0);
    view.press(Navigate.enter);
    assert(view.state.root(a).key == target.key);

    view.tree = b;
    view.resize(60, 16);
    assert(view.state.root(b) is target);
    view.press(Navigate.back);
    assert(view.state.root(b) is b.root);
    assert(view.rows == saved);
    assert(view.selected.node is branch);
}

unittest // Accounting and grouping changes resolve shared process rows by path.
{
    auto model = fixture();
    ViewState view;
    view.axis = Axis.processes;
    auto tree = view.tree(model);
    view.current.bind(tree, view.measure);
    auto rows = view.current.arrange(tree, 17, 43, view.measure);
    auto position = rows.countUntil!(row => row.name == "<not used by any process>");
    assert(position > 0);
    foreach (_; 0 .. position)
        view.current.navigate(Navigate.down, rows, 17, view.measure);
    auto key = rows[view.current.selected].key;

    view.nextAccounting(model);
    assert(view.id(model).accounting == Accounting.represented);
    auto represented = view.tree(model);
    assert(represented !is tree);
    view.current.bind(represented, view.measure);
    rows = view.current.arrange(represented, 17, 43, view.measure);
    assert(rows[view.current.selected].node is represented.byKey[key]);

    view.toggleGrouping(model);
    assert(view.id(model).grouping == Grouping.program);
    auto program = view.tree(model);
    assert(program !is represented && program.byKey[key] !is represented.byKey[key]);
    view.current.bind(program, view.measure);
    rows = view.current.arrange(program, 17, 43, view.measure);
    assert(rows[view.current.selected].node is program.byKey[key]);
}

unittest // A missing path falls back to its deepest surviving ancestor.
{
    auto original = wideTree(true);
    auto replacement = wideTree(true);
    auto branch = original.root.children[30];
    auto surviving = replacement.root.children[30].children[0];
    auto vanished = branch.children[0].children[0];
    foreach (child; surviving.children)
        assert(replacement.byKey.remove(child.key));
    surviving.children = [];
    enum height = 350;
    AxisState state;
    state.bind(original);
    auto rows = state.arrange(original, height, 43);
    auto position = rows.countUntil!(row => row.node is original.root.children[3]);
    assert(position > 0);
    assert(rows[position].marker == Marker.expanded);
    foreach (_; 0 .. position)
        state.navigate(Navigate.down, rows, height);
    assert(state.navigate(Navigate.toggle, rows, height));
    rows = state.arrange(original, height, 43);
    assert(rows[state.selected].marker == Marker.collapsed);

    auto target = rows.countUntil!(row => row.node is vanished);
    assert(target > 0);
    state.navigate(Navigate.first, rows, height);
    foreach (_; 0 .. target)
        state.navigate(Navigate.down, rows, height);
    state.bind(replacement);
    rows = state.arrange(replacement, height, 43);
    assert(rows[0].node !is surviving);
    assert(rows[state.selected].node is surviving);

    auto independent = replacement.root.children[3];
    auto index = rows.countUntil!(row => row.node is independent);
    assert(index >= 0 && rows[index].marker == Marker.expanded);
}

unittest // RSS draws a neutral overlapping bar and leaves a full track when RSS is unavailable.
{
    initLocale();
    auto model = fixture();
    ViewState view;
    view.axis = Axis.processes;
    foreach (_; 0 .. 3)
        view.nextAccounting(model);
    auto tree = view.tree(model);
    view.current.bind(tree, view.measure);
    auto geometry = Geometry(100, 30, true, tree.types);
    auto rows = view.current.arrange(tree, geometry.listHeight, geometry.nameWidth, view.measure);
    auto screen = render(model, tree, view.current, rows, geometry, -1, view.id(model));

    assert(screen.textAt(0, 0, 100).strip ==
        "ncmu  Expanded tree  RAM · everything they use · Snapshot 2000-01-01T00:00:00Z");
    assert(screen.textAt(2, 0, 100).strip == "overlapping, don't add up");
    assert(screen.textAt(6, 30, 47).strip == "MAPPED BYTES");
    assert(screen.textAt(8, 48, 56) == "    28 B");
    assert(screen.textAt(8, 57, 100).strip == "├─  fixture-beta (102)");
    assert(screen.textAt(8, 30, 47) == "               ▉ ");
    foreach (x; 30 .. 45)
        assert(screen.at(x, 8).bg == MUTED);
    assert(screen.at(45, 8).fg == MUTED && screen.at(45, 8).bg == Color(237, 2));
    assert(screen.at(46, 8).bg == Color(237, 2));

    auto missing = rows.countUntil!(row => row.name == "<not used by any process>");
    assert(missing >= 0);
    auto y = geometry.firstRow + cast(int) missing;
    assert(screen.textAt(y, 48, 56) == "       –");
    foreach (x; 30 .. 47)
        assert(screen.at(x, y).glyph == ' ' && screen.at(x, y).bg == Color(234, 0));
}

unittest // A selected process shows each accounting's value in the left panel.
{
    initLocale();
    auto model = fixture();
    auto id = TreeId("ram", Axis.processes);
    auto tree = model.trees[id];
    auto view = Navigation(tree);
    view.selectRow((ref row) => row.name == "fixture-beta (102)");
    auto screen = render(model, tree, view.state, view.rows, view.geometry, -1, id);
    string[] panelLines;
    foreach (y; 6 .. 17)
        panelLines ~= screen.textAt(y, 0, 29).strip;
    assert(panelLines == [
        "SELECTED",
        "fixture-beta (102)",
        "4 B",
        "13.3% view · 13.3% parent",
        "Fair share              4 B",
        "Represented             5 B",
        "Only theirs             3 B",
        "Mapped bytes           28 B",
        "BREAKDOWN",
        "■ Btrfs metadata        4 B",
        "",
    ], panelLines.join("\n"));

    view.resize(80, 16);
    screen = render(model, tree, view.state, view.rows, view.geometry, -1, id);
    auto headings = view.geometry.firstRow - 2;
    assert(screen.textAt(headings, 0, 27).strip == "fixture-beta (102)");
    assert(screen.textAt(headings + 1, 0, 27).strip == "Fair share            4 B");
    assert(screen.textAt(headings + 2, 0, 27).strip == "Represented           5 B");
    assert(screen.textAt(headings + 3, 0, 27).strip == "Only theirs           3 B");
    assert(screen.textAt(headings + 4, 0, 27).strip == "Mapped bytes         28 B");
}

unittest // Changing measures pins a process that the new default page would omit.
{
    import ncmu.view.layout : autoExpand, byteMeasure, flatten, rssMeasure;

    auto tree = wideTree();
    tree.hasRss = true;
    tree.root.rss = 50;
    foreach_reverse (child; tree.root.children)
    {
        child.rssSiblingIndex = tree.root.childrenByRss.length;
        tree.root.childrenByRss ~= child;
        child.rss = child.siblingIndex + 1;
    }

    auto model = fixture();
    model.trees[TreeId("swap", Axis.processes)] = tree;
    ViewState view;
    view.axis = Axis.processes;
    view.nextPerspective(model);
    enum height = 5;
    enum width = 43;
    view.current.bind(view.tree(model), view.measure);
    auto rows = view.current.arrange(tree, height, width, view.measure);

    foreach (newMeasure; [rssMeasure, byteMeasure])
    {
        view.current.navigate(Navigate.first, rows, height, view.measure);
        auto selected = rows[view.current.selected].node;
        auto expansion = autoExpand(tree.root, height, width, null, newMeasure);
        assert(!flatten(tree.root, expansion, newMeasure).rows.any!(row => row.node is selected));

        view.nextAccounting(model);
        assert(view.tree(model) is tree && view.measure == newMeasure);
        view.current.bind(view.tree(model), view.measure);
        rows = view.current.arrange(tree, height, width, view.measure);
        assert(rows[view.current.selected].node is selected);
    }
}

unittest // A top-level paging row survives a perspective switch.
{
    import ncmu.view.layout : moreSuffix;

    auto model = fixture();
    model.trees[TreeId("ram", Axis.units)] = wideTree();
    model.trees[TreeId("swap", Axis.units)] = wideTree();
    ViewState view;
    view.axis = Axis.units;
    enum height = 5;
    enum width = 43;
    auto tree = view.tree(model);
    view.current.bind(tree);
    auto rows = view.current.arrange(tree, height, width);
    view.current.navigate(Navigate.last, rows, height);
    assert(rows[view.current.selected].key == moreSuffix);

    view.nextPerspective(model);
    auto swap = view.tree(model);
    assert(swap !is tree);
    view.current.bind(swap);
    rows = view.current.arrange(swap, height, width);
    assert(rows[view.current.selected].key == moreSuffix);
}
