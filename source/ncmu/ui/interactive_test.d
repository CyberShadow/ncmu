module ncmu.ui.interactive_test;

version (unittest)
{
    import std.algorithm : any;
    import std.file : readText;
    import std.string : join, strip;

    import ncmu.model.json : parseModel;
    import ncmu.model.model : Axis, Tree, TreeId;
    import ncmu.model.palette : ACTIVE, BG, PARENT_SPAN, TRACK, Color;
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

        this(Tree tree)
        {
            this.tree = tree;
            state = AxisState(tree.root.key);
            resize(100, 30);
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
    assert(screen.textAt(8, 30, 38) == "4.00 KiB");
    assert(screen.textAt(8, 60, 100).strip == "Free");
    assert(screen.textAt(9, 30, 38) == "1.95 KiB");
    assert(screen.at(30, 8).bg == ACTIVE && screen.at(61, 8).bg == ACTIVE);
    assert(screen.at(30, 9).bg == BG);

    enum free = Color(103, 7);
    assert(screen.textAt(8, 39, 56) == "           ▎     ");
    foreach (x; 39 .. 50)
        assert(screen.at(x, 8).fg == TRACK && screen.at(x, 8).bg == free);
    assert(screen.at(50, 8).fg == free && screen.at(50, 8).bg == PARENT_SPAN);
    foreach (x; 51 .. 56)
        assert(screen.at(x, 8).bg == PARENT_SPAN);

    assert(screen.textAt(6, 0, 29).strip == "SELECTED");
    assert(screen.textAt(7, 0, 29).strip == "Free");
    assert(screen.textAt(8, 0, 29).strip == "4.00 KiB");
    assert(screen.textAt(9, 0, 29).strip == "66.1% view · 66.1% parent");
    assert(screen.textAt(10, 0, 29).strip == "BREAKDOWN");
    assert(screen.textAt(12, 0, 29).strip == "RAM currently unused.");
}

unittest // At 80×16 all selection metrics fit, with breakdown before the shortened description.
{
    initLocale();
    auto model = fixture();
    auto tree = model.trees[TreeId("ram", Axis.type)];
    auto view = Navigation(tree);
    view.resize(80, 16);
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

unittest // Returning from a re-root restores the row that was opened.
{
    foreach (open; [Navigate.enter, Navigate.right])
        foreach (back; [Navigate.left, Navigate.back])
        {
            auto view = navigation();
            view.press(Navigate.down);
            assert(view.selected.marker == Marker.expanded);
            if (back == Navigate.left)
            {
                view.press(Navigate.down);
                view.press(Navigate.left);
                view.press(Navigate.left);
            }
            auto key = view.selected.key;
            view.press(open);
            assert(view.state.root(view.tree).name == "Cached files");
            assert(view.selected.name == "fixture filesystem");
            if (back == Navigate.back)
                assert(view.selected.marker == Marker.expanded);
            else
                assert(view.selected.marker == Marker.collapsed);

            view.press(back);
            assert(view.state.root(view.tree).name == "RAM");
            assert(view.selected.key == key);
        }
}

unittest // Enter on a leaf and Back at the original root explain why the view stays put.
{
    auto view = navigation();
    assert(view.selected.name == "Free");
    view.press(Navigate.enter);
    assert(view.state.message == "no children");
    assert(view.state.root(view.tree).name == "RAM" && view.selected.name == "Free");

    view.press(Navigate.back);
    assert(view.state.message == "already at the top");
    assert(view.state.root(view.tree).name == "RAM" && view.selected.name == "Free");
}

unittest // More pages in hidden children and selects the first new one.
{
    import std.algorithm : countUntil;

    auto view = navigation();
    auto row = view.rows.countUntil!(row => row.name == "File data");
    assert(row >= 0);
    foreach (_; 0 .. row)
        view.press(Navigate.down);
    if (view.selected.marker == Marker.collapsed)
        view.press(Navigate.right);
    auto more = view.rows[view.state.selected + 1 .. $]
        .countUntil!(row => row.node is null && row.parent.name == "File data");
    assert(more >= 0);
    foreach (_; 0 .. more + 1)
        view.press(Navigate.down);
    auto page = view.selected;
    assert(page.parent.name == "File data" && page.hiddenCount > 0);
    view.press(Navigate.enter);
    assert(view.selected.name == "fixture extent 003");
}

unittest // A disappearing paging row falls back to its visible parent.
{
    auto view = navigation();
    view.selectRow((ref row) => row.node is null && row.parent.name == "File data");
    auto parent = view.selected.parent;
    view.resize(70, 16);
    assert(!view.rows.any!(row => row.node is null && row.parent is parent));
    assert(view.selected.node is parent);
}

unittest // The first row is selected when the disappearing paging row belongs to the root.
{
    auto view = navigation();
    view.resize(70, 16);
    view.selectRow((ref row) => row.node is null && row.parent is view.tree.root);
    view.resize(100, 50);
    assert(!view.rows.any!(row => row.node is null && row.parent is view.tree.root));
    assert(view.state.selected == 0 && view.selected.node is view.tree.root.children[0]);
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

unittest // A pin outside the visible prefix does not consume any of the next page.
{
    import std.algorithm : all, canFind, count, filter, map;
    import std.array : array;

    foreach (action; [Navigate.toggle, Navigate.enter, Navigate.right])
    {
        auto view = navigation();
        view.selectRow((ref row) => row.name == "File data");
        view.press(Navigate.enter);
        view.selectRow((ref row) => row.name == "fixture extent 015");
        view.resize(70, 16);
        auto visible = view.rows.filter!(row => row.node !is null).map!(row => row.name).array;
        assert(visible == ["fixture extent 000", "fixture extent 015"]);
        view.selectRow((ref row) => row.node is null);
        assert(view.selected.hiddenCount == 98);

        view.press(action);
        assert(view.selected.name == "fixture extent 001");
        assert(view.rows.count!(row => row.node !is null && !visible.canFind(row.name)) == 12);
        assert(visible.all!(name => view.rows.any!(row => row.name == name)));
    }
}

unittest // A page also includes the last child when it would leave a singleton remainder.
{
    import std.algorithm : count;

    auto view = navigation();
    view.selectRow((ref row) => row.name == "File data");
    view.press(Navigate.enter);
    view.selectRow((ref row) => row.name == "fixture extent 015");
    view.resize(100, 17);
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
    auto barStart = geometry.listX + 9;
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

unittest // Returning to a pinned non-leaf keeps it visible in subsequent pages.
{
    import std.algorithm : count;

    auto tree = wideTree();
    auto subtree = tree.root.children[30];
    auto view = Navigation(tree);
    view.resize(100, 50);
    view.selectRow((ref row) => row.node is subtree);
    view.resize(60, 16);
    view.press(Navigate.enter);
    view.press(Navigate.back);
    assert(view.selected.node is subtree);
    assert(view.rows[$ - 1].hiddenCount == 48);

    view.press(Navigate.last);
    view.press(Navigate.enter);
    assert(view.selected.name == "item-01");
    assert(view.rows.any!(row => row.node is subtree));
    assert(view.rows.count!(row => row.parent is tree.root && row.node !is null) == 14);
    assert(view.rows[$ - 1].hiddenCount == 36);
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

unittest // Folding at or above the pin retains the folded row and hides its children.
{
    foreach (fromChild; [false, true])
        foreach (fold; [Navigate.toggle, Navigate.left])
        {
            auto view = Navigation(wideTree());
            auto item = view.tree.root.children[30];
            view.resize(100, 50);
            view.selectRow((ref row) => row.node is item);
            if (fromChild)
            {
                if (view.selected.marker == Marker.collapsed)
                    view.press(Navigate.right);
                view.press(Navigate.down);
                assert(view.selected.name == "inside");
            }
            view.resize(60, 16);
            view.press(fromChild ? Navigate.left : Navigate.right);
            assert(view.selected.node is item && view.selected.marker == Marker.expanded);
            view.press(fold);
            assert(view.selected.node is item && view.selected.marker == Marker.collapsed);
            assert(view.rows.any!(row => row.name == "item-00"));
            assert(!view.rows.any!(row => row.name == "inside"));
        }
}

unittest // Repeated resize or Tab with no panel leaves the existing pin in place.
{
    auto view = navigation();
    view.press(Navigate.last);
    assert(view.selected.name == "Unresolved cache");
    view.resize(60, 16);
    view.press(Navigate.down);
    assert(view.selected.name != "Unresolved cache");
    auto rows = view.rows;
    view.resize(60, 16);
    assert(view.rows == rows);
    view.tab();
    assert(view.rows == rows);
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
    string selection, pin;
    string arrangedRoot;
    int arrangedHeight, arrangedWidth;

    this(Tree tree)
    {
        view = Navigation(tree);
        roots = [tree.root.key];
        arrangedRoot = tree.root.key;
        arrangedHeight = view.geometry.listHeight;
        arrangedWidth = view.geometry.nameWidth;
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
                else if (opens && row.marker != Marker.leaf && !folding && !expanding)
                {
                    roots ~= row.key;
                    selection = null;
                }
                else if (folding && (pin == row.key || pin.startsWith(row.key ~ '')))
                    pin = row.key;

                movement = action <= Navigate.last;
                if (movement)
                {
                    immutable int[6] deltas = [-1, 1, -height, height,
                        -position, cast(int) oldRows.length - 1 - position];
                    selection = oldRows[clamp(position + deltas[action],
                        0, cast(int) oldRows.length - 1)].key;
                }
                if (action == Navigate.left && !folding)
                {
                    backing = row.parent.key == oldRoot;
                    if (!backing)
                        selection = row.parent.key;
                }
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
        if (root != arrangedRoot || height != arrangedHeight ||
            view.geometry.nameWidth != arrangedWidth)
        {
            pin = selection.endsWith(moreSuffix) ? selection[0 .. $ - moreSuffix.length] : selection;
            if (pin == root)
                pin = null;
            arrangedRoot = root;
            arrangedHeight = height;
            arrangedWidth = view.geometry.nameWidth;
        }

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
        assert(!pin.length || rows.any!(r => r.key == pin), context ~ " hidden pin");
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

unittest // Returning to an axis keeps the pin beyond the auto page and restores scroll.
{
    auto model = fixture();
    auto tree = wideTree();
    model.trees[TreeId("ram", Axis.type)] = tree;
    ViewState view;
    view.current.bind(tree);
    auto rows = view.current.arrange(tree, 50, 43);
    foreach (_; 0 .. rows.countUntil!(row => row.name == "item-30"))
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
    assert(scroll > 0);

    view.axis = Axis.files;
    auto files = view.tree(model);
    view.current.bind(files);
    view.current.arrange(files, 3, 43);
    view.axis = Axis.type;
    view.current.bind(tree);
    rows = view.current.arrange(tree, 3, 43);
    assert(rows.any!(row => row.name == "item-30"));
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

unittest // Accounting and grouping changes resolve shared process rows by path.
{
    auto model = fixture();
    ViewState view;
    view.axis = Axis.processes;
    auto tree = view.tree(model);
    view.current.bind(tree);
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
    view.current.bind(represented);
    rows = view.current.arrange(represented, 17, 43, view.measure);
    assert(rows[view.current.selected].node is represented.byKey[key]);

    view.toggleGrouping(model);
    assert(view.id(model).grouping == Grouping.program);
    auto program = view.tree(model);
    assert(program !is represented && program.byKey[key] !is represented.byKey[key]);
    view.current.bind(program);
    rows = view.current.arrange(program, 17, 43, view.measure);
    assert(rows[view.current.selected].node is program.byKey[key]);
}

unittest // A missing path falls back to its deepest ancestor, despite a stale fold.
{
    auto original = wideTree(true);
    auto replacement = wideTree(true);
    auto branch = original.root.children[30];
    auto surviving = replacement.root.children[30].children[0];
    auto vanished = branch.children[0].children[0];
    foreach (child; surviving.children)
        assert(replacement.byKey.remove(child.key));
    surviving.children = [];
    auto renamed = replacement.root.children[3];
    assert(replacement.byKey.remove(renamed.key));
    renamed.name = "renamed item";
    renamed.key = "\x1f" ~ renamed.name;
    replacement.byKey[renamed.key] = renamed;
    foreach (child; renamed.children)
    {
        assert(replacement.byKey.remove(child.key));
        child.key = renamed.key ~ '\x1f' ~ child.name;
        replacement.byKey[child.key] = child;
    }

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

    auto stale = rows.countUntil!(row => row.node is renamed);
    assert(stale >= 0 && rows[stale].marker == Marker.expanded);
    assert(rows.any!(row => row.node is renamed.children[0]));
}

unittest // RSS draws a neutral overlapping bar for a process and omits unavailable RSS.
{
    initLocale();
    auto model = fixture();
    ViewState view;
    view.axis = Axis.processes;
    foreach (_; 0 .. 3)
        view.nextAccounting(model);
    auto tree = view.tree(model);
    view.current.bind(tree);
    auto geometry = Geometry(100, 30, true, tree.types);
    auto rows = view.current.arrange(tree, geometry.listHeight, geometry.nameWidth, view.measure);
    auto screen = render(model, tree, view.current, rows, geometry, -1, view.id(model));

    assert(screen.textAt(0, 0, 100).strip ==
        "ncmu  Expanded tree  RAM · everything they use · Snapshot 2000-01-01T00:00:00Z");
    assert(screen.textAt(2, 0, 100).strip == "overlapping, don't add up");
    assert(screen.textAt(6, 39, 56).strip == "MAPPED BYTES");
    assert(screen.textAt(8, 30, 38).strip == "28 B");
    assert(screen.textAt(8, 57, 100).strip == "├─  fixture-beta (102)");
    assert(screen.textAt(8, 39, 56) == "               ▉ ");
    foreach (x; 39 .. 54)
        assert(screen.at(x, 8).bg == MUTED);
    assert(screen.at(54, 8).fg == MUTED && screen.at(54, 8).bg == TRACK);
    assert(screen.at(55, 8).bg == TRACK);

    auto missing = rows.countUntil!(row => row.name == "<not used by any process>");
    assert(missing >= 0);
    auto y = geometry.firstRow + cast(int) missing;
    assert(screen.textAt(y, 30, 38).strip == "–");
    foreach (x; 39 .. 56)
        assert(screen.at(x, y).bg == BG);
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
    import ncmu.view.layout : byteMeasure, layout, rssMeasure;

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
    view.current.bind(view.tree(model));
    auto rows = view.current.arrange(tree, height, width, view.measure);

    foreach (newMeasure; [rssMeasure, byteMeasure])
    {
        view.current.navigate(Navigate.first, rows, height, view.measure);
        auto selected = rows[view.current.selected].node;
        assert(!layout(tree.root, height, width, null, null, newMeasure)
            .rows.any!(row => row.node is selected));

        view.nextAccounting(model);
        assert(view.tree(model) is tree && view.measure == newMeasure);
        view.current.bind(view.tree(model));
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
