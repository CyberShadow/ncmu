module ncmu.ui.interactive_test;

version (unittest)
{
    import std.algorithm : canFind, countUntil, endsWith;
    import std.format : format;
    import std.file : readText;
    import std.string : join, split, strip;

    import ncmu.model.build_test : emptyBuilder;
    import ncmu.model.engine_test : loweredFixture, slabFixture;
    import ncmu.model.json : parseModel;
    import ncmu.model.loader_test : fixtureWithReducedTotal;
    import ncmu.model.model : DimensionId, HierarchyId, Model, Role;
    import ncmu.model.palette : ACTIVE;
    import ncmu.ui.cells : CellBuffer, initLocale;
    import ncmu.ui.render : Frame, Geometry, render;
    import ncmu.view.layout : Marker, Row;
    import ncmu.view.state : Action, Navigate, ViewState;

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
        Model model;
        ViewState state;
        Geometry geometry;
        Row[] rows;

        this(int width, int height)
        {
            this(width, height, parseModel(readText("tests/fixtures/model.json")));
        }

        this(int width, int height, Model model)
        {
            initLocale();
            this.model = model;
            state = ViewState(model);
            geometry = Geometry(width, height, true);
            if (!geometry.tooSmall)
                arrange();
        }

        void arrange()
        {
            rows = state.arrange(geometry.listHeight, geometry.nameWidth);
        }

        void press(Navigate action)
        {
            if (state.navigate(action, rows, geometry.listHeight))
                arrange();
        }

        void selectRow(string name)
        {
            auto position = rows.countUntil!(row => row.name == name);
            assert(position >= 0, "Missing row " ~ name);
            press(Navigate.first);
            foreach (_; 0 .. position)
                press(Navigate.down);
        }

        void splitBy(HierarchyId hierarchy)
        {
            assert(state.split(rows[state.selected].node, hierarchy, geometry.listHeight));
            arrange();
        }

        Frame frame(int helpOffset = -1)
        {
            return render(model, state, rows, geometry, helpOffset);
        }

        string panelText()
        {
            auto buffer = frame().buffer;
            string[] lines;
            foreach (y; geometry.firstRow - 2 .. geometry.footerY)
                lines ~= buffer.textAt(y, 0, geometry.listX - 1).strip;
            return lines.join(" ").split.join(" ");
        }
    }
}

unittest // The initial frame highlights Location, and the File button targets the key 6 action.
{
    auto view = Navigation(100, 30);
    auto frame = view.frame();
    auto buttons = frame.buffer.textAt(1, 0, 100);
    auto splitX = cast(int) buttons.countUntil("[2 Location]");
    assert(splitX >= 0, buttons);
    foreach (x; splitX .. splitX + "[2 Location]".length)
        assert(frame.buffer.at(cast(int) x, 1).bg == ACTIVE);

    auto fileX = cast(int) buttons.countUntil("6 File");
    assert(fileX >= 0, buttons);
    foreach (x; fileX .. fileX + 6)
    {
        auto hit = frame.hits.countUntil!(hit => hit.contains(x, 1));
        assert(hit >= 0);
        assert(frame.hits[hit].action == Action.split);
        assert(frame.hits[hit].value == view.state.splitForKey('6'));
    }
}

unittest // An expanded row's split tag is a cycle target; other cells select the row.
{
    import std.utf : toUTF32;

    auto view = Navigation(100, 30);
    auto frame = view.frame();
    auto y = view.geometry.firstRow;
    auto line = frame.buffer.textAt(y, 0, 100);
    assert(line.strip.endsWith("RAM + swap ▸ by location"), line);
    auto at(int x)
    {
        return frame.hits[frame.hits.countUntil!(hit => hit.contains(x, y))];
    }
    auto tag = cast(int) line.toUTF32.countUntil("▸ by"d);
    assert(at(tag).action == Action.cycle && at(tag).value == 0);
    assert(at(view.geometry.nameX + 3).action == Action.row);
    auto closed = view.rows.countUntil!(row => row.marker != Marker.expanded);
    assert(closed > 0 && !view.frame().buffer
        .textAt(y + cast(int) closed, view.geometry.listX, 100).canFind("▸ by"));
}

unittest // The panel gives both ownership sizes and the overlapping RSS for a PID.
{
    auto view = Navigation(100, 30);
    view.splitBy(HierarchyId.process);
    view.selectRow("shell (10)");
    view.press(Navigate.right);
    view.selectRow("editor (11)");
    auto panel = view.panelText();
    assert(panel.canFind("In RAM: 13.2 KiB Swapped: 500 B"), panel);
    assert(panel.canFind("Fair: 13.7 KiB"), panel);
    assert(panel.canFind("Represented: 12.8 KiB"), panel);
    assert(panel.canFind("RSS: 1.56 KiB"), panel);
}

unittest // The panel says which sizes are physical and which are logical.
{
    auto view = Navigation(120, 40);
    assert(view.panelText().canFind("RAM (physical) + swapped-out data (logical size)."));
    view.selectRow("Swap (logical size)");
    assert(view.panelText().canFind("Swapped data at its logical size"));
    view.press(Navigate.right);
    view.selectRow("Compressed in RAM");
    auto compressed = view.panelText();
    assert(compressed.canFind("Its physical cost is under RAM > Zswap pool (5.0:1 compression)."), compressed);
    view.selectRow("Zswap pool (holds compressed swap)");
    auto pool = view.panelText();
    assert(pool.canFind("Its logical size is under Swap > Compressed in RAM (5.0:1 compression)."), pool);
}

unittest // A Type hint is reported as a continuation in the selected row's panel.
{
    auto view = Navigation(100, 30);
    view.selectRow("File data");
    auto panel = view.panelText();
    assert(panel.canFind("Split by: File (continued from Type)"), panel);
}

unittest // A node's model note is loaded and shown in the panel.
{
    auto parsed = parseModel(readText("tests/fixtures/model.json"));
    auto hierarchy = &parsed.hierarchies[HierarchyId.file];
    auto mount = cast(uint) hierarchy.names.countUntil("/");
    hierarchy.notes[mount] = "Superblock 25, device 0:35.";

    auto view = Navigation(100, 30, parsed);
    view.selectRow("/");
    assert(view.panelText().canFind("Superblock 25, device 0:35."), view.panelText());
}

unittest // Unattributed rows are hatched and explain which observations are separate.
{
    auto view = Navigation(100, 30);
    view.selectRow("Cached files");
    view.splitBy(HierarchyId.unit);
    view.selectRow("user.slice");
    view.press(Navigate.enter);
    view.splitBy(HierarchyId.file);
    view.selectRow("<not attributed>");
    auto panel = view.panelText();
    assert(panel.canFind("This source records Location, Unit, Process, State separately from File."),
        panel);
    auto buffer = view.frame().buffer;
    auto y = view.geometry.firstRow + view.state.selected - view.state.scroll;
    auto x = view.geometry.listX;
    auto bar = buffer.textAt(y, x, x + view.geometry.barWidth);
    assert(bar.canFind("░"), bar);
}

unittest // The headings fit at the panel cutoff and the minimum width.
{
    foreach (width; [80, 60])
    {
        auto view = Navigation(width, 16);
        auto geometry = view.geometry;
        auto buffer = view.frame().buffer;
        auto headings = geometry.firstRow - 2;
        assert(buffer.textAt(headings, geometry.listX, geometry.listX + geometry.barWidth).strip ==
            "SHARE OF VIEW");
        assert(buffer.textAt(headings, geometry.nameX - 9, geometry.nameX).strip == "SIZE");
        assert(buffer.textAt(headings, geometry.nameX + 3, width).strip == "NAME");
        assert(buffer.textAt(1, 0, width).canFind("7 State"));
    }
}

unittest // At 50×10 the renderer displays the size diagnostic.
{
    auto view = Navigation(50, 10);
    auto screen = view.frame().buffer;
    assert(screen.textAt(0, 0, 50).strip == "Window too small");
}

unittest // The breadcrumb displays the selected path and its size.
{
    auto view = Navigation(100, 30);
    view.selectRow("File data");
    auto buffer = view.frame().buffer;
    assert(buffer.textAt(3, 0, 100).canFind("File data"));
    assert(buffer.textAt(3, 0, 100).strip.endsWith("15.2 KiB"));
    view.selectRow("Cached files");
    view.press(Navigate.enter);
    view.splitBy(HierarchyId.unit);
    buffer = view.frame().buffer;
    assert(buffer.textAt(3, 0, 100).canFind("RAM (physical) › Cached files ›by unit›"));
}

unittest // Model keys control both dispatch and the fitted split buttons.
{
    auto model = parseModel(readText("tests/fixtures/model.json"));
    model.hierarchies[HierarchyId.unit].key = "6";
    model.hierarchies[HierarchyId.file].key = "3";
    model.hierarchies[HierarchyId.unit].label = "Long 界界界界 unit label";
    foreach (width; [80, 60])
    {
        auto view = Navigation(width, 16, model);
        auto frame = view.frame();
        size_t buttons;
        foreach (hit; frame.hits)
            if (hit.action == Action.split)
            {
                ++buttons;
                assert(hit.x >= 0 && hit.x + hit.width <= width);
                if (hit.value == view.state.splitForKey('3'))
                    assert(frame.buffer.textAt(1, hit.x, hit.x + hit.width) == "3 File");
                if (hit.value == view.state.splitForKey('6'))
                    assert(frame.buffer.textAt(1, hit.x, hit.x + hit.width) == (width == 60 ? "6 Lon" : "6 Lon…"));
            }
        assert(buttons == 7);
        assert(view.state.splitForKey('3') == HierarchyId.file);
        assert(view.state.splitForKey('6') == HierarchyId.unit);
        auto help = view.frame(0).buffer;
        string[] helpLines;
        foreach (y; 1 .. help.height - 1)
            helpLines ~= help.textAt(y, 0, help.width).strip;
        auto text = helpLines.join(" ");
        assert(text.canFind("3 File") && text.canFind("6 Long"));
    }
}

unittest // Focusing changes the view denominator while keeping the real parent.
{
    auto view = Navigation(100, 30);
    view.selectRow("Cached files");
    assert(view.panelText().canFind("69.0% view · 71.5% parent"));
    view.press(Navigate.enter);
    assert(view.panelText().canFind("100.0% view · 71.5% parent"));
}

unittest // Breadcrumbs and colour controls escape invalid model label bytes.
{
    auto model = parseModel(readText("tests/fixtures/model.json"));
    model.hierarchies[HierarchyId.unit].label = "U\xFF";
    auto view = Navigation(100, 30, model);
    view.splitBy(HierarchyId.unit);
    view.state.cycleColour();
    view.state.cycleColour();
    view.arrange();

    auto buffer = view.frame().buffer;
    assert(buffer.textAt(2, 0, 100).canFind("Colour: U%FF"));
    assert(buffer.textAt(3, 0, 100).canFind("›by u%FF›"));
}

unittest // The colour control allocates enough cells for wide glyphs.
{
    import ncmu.ui.cells : displayWidth;

    auto model = parseModel(readText("tests/fixtures/model.json"));
    enum label = "Long 界界界界 unit label";
    model.hierarchies[HierarchyId.unit].label = label;
    auto view = Navigation(80, 16, model);
    view.state.cycleColour();
    view.state.cycleColour();
    view.arrange();

    auto frame = view.frame();
    auto hit = frame.hits[frame.hits.countUntil!(hit => hit.action == Action.colour)];
    assert(hit.width == displayWidth("c Colour: " ~ label) && hit.x + hit.width <= 80);
    auto cells = frame.buffer.textAt(2, hit.x, hit.x + hit.width);
    assert(cells.canFind("界\0界\0界\0界\0 unit label"), cells);
}

unittest // Known PID membership survives a split that cannot attribute bytes to each member.
{
    import ncmu.model.model : Accounting, DimensionId;
    import ncmu.model.engine : StepKind;

    auto model = parseModel(readText("tests/fixtures/model.json"));
    auto block = &model.blocks[1];
    // Kernel claims the Type/File factor. The other factor knows both
    // observed PIDs, which share a process subtree and a Program group.
    block.factors[0].columns[DimensionId.process] = [0, 1];
    block.factors[1].columns[DimensionId.type][0] = 8; // dentry
    auto program = &model.hierarchies[HierarchyId.program];
    program.parents[program.leaf[1]] = program.parents[program.leaf[0]];
    program.names[program.parents[program.leaf[0]]] = "shell ×2";
    program.prepare();

    foreach (hierarchy; [HierarchyId.process, HierarchyId.program])
    {
        auto view = Navigation(100, 30, model);
        view.selectRow("Kernel");
        view.press(Navigate.enter);
        view.splitBy(hierarchy);
        view.selectRow(hierarchy == HierarchyId.process ? "shell (10)" : "shell ×2");
        auto group = view.rows[view.state.selected].node;
        auto children = view.state.engine.children(group, hierarchy).order[Accounting.fair];
        assert(children.length == 1 && children[0].step.kind == StepKind.unknown);
        auto panel = view.panelText();
        assert(panel.canFind("RSS: 5.27 KiB"), panel);
        assert(panel.canFind("Swap refs: 300 B"), panel);
    }
}

unittest // Long breakdown labels leave room for their amounts.
{
    auto view = Navigation(100, 30);
    auto buffer = view.frame().buffer;
    string[] panelLines;
    foreach (y; view.geometry.firstRow - 2 .. view.geometry.footerY)
        panelLines ~= buffer.textAt(y, 0, view.geometry.listX - 1).strip;
    assert(panelLines.canFind!(line => line.canFind("Process memory") && line.endsWith("3.81 KiB")),
        panelLines.join("\n"));
}

unittest // Narrow shares show both percentages and a recognizable parent label.
{
    auto view = Navigation(80, 30);
    auto panel = view.panelText();
    assert(panel.canFind("100.0% view · 100.0% par."), panel);
}

unittest // Structural attribution remains explained when only represented bytes contribute.
{
    import ncmu.model.model : Accounting;

    auto model = parseModel(readText("tests/fixtures/model.json"));
    auto block = &model.blocks[1];
    assert(block.source == "Unmapped disk cache");
    block.totals[Accounting.fair] = 0;
    foreach (ref factor; block.factors)
        factor.fair[] = 0;

    auto view = Navigation(100, 30, model);
    view.selectRow("Cached files");
    view.splitBy(HierarchyId.unit);
    view.selectRow("user.slice");
    view.press(Navigate.enter);
    view.splitBy(HierarchyId.file);
    view.selectRow("<not attributed>");
    auto panel = view.panelText();
    assert(panel.canFind("Fair: 0 B"), panel);
    assert(panel.canFind("Represented: 2.05 KiB"), panel);
    assert(panel.canFind("This source records Location, Unit, Process, State separately from File."),
        panel);
}

unittest // Paging rows offer no split via the toolbar, hit list, or dispatch target.
{
    auto view = Navigation(100, 30);
    foreach (name; ["File data", "/", "documents"])
    {
        view.selectRow(name);
        view.press(Navigate.enter);
    }
    auto more = view.rows.countUntil!(row => row.node is null);
    assert(more > 0);
    view.selectRow(view.rows[more].name);
    assert(view.state.splitTarget(view.rows) is null);
    auto frame = view.frame();
    assert(frame.buffer.textAt(1, 0, frame.buffer.width).strip.length == 0);
    assert(!frame.hits.canFind!(hit => hit.action == Action.split));
    assert(frame.hits.canFind!(hit => hit.action == Action.row && hit.value == more));
}

unittest // The compact toolbar preserves distinct Process and Program labels.
{
    auto view = Navigation(60, 16);
    auto buffer = view.frame().buffer;
    assert(buffer.textAt(1, 0, 60).strip ==
        "1 Type [2 Loc] 3 Unit 4 Proc 5 Prog 6 File 7 State");
}

unittest // A valid model label can shorten immediately after an escaped byte.
{
    auto model = parseModel(readText("tests/fixtures/model.json"));
    model.hierarchies[HierarchyId.unit].label = "U\xFF 界界";
    auto view = Navigation(60, 16, model);
    auto buffer = view.frame().buffer;
    assert(buffer.textAt(1, 0, 60).canFind("3 U%FF"));
}

unittest // An unresolved row still hatches when its span rounds to a sliver.
{
    import ncmu.model.model : DimensionId;
    import ncmu.view.bars : mapPosition;

    auto model = parseModel(readText("tests/fixtures/model.json"));
    auto block = &model.blocks[0];
    auto factor = &block.factors[0];
    auto type = &model.hierarchies[HierarchyId.type];
    auto buddy = cast(uint) type.names.countUntil("Buddy allocator");
    auto freeRow = factor.columns[DimensionId.type].countUntil(buddy);
    factor.fair[freeRow] += 10_000_000;
    factor.represented[freeRow] += 10_000_000;
    block.totals[0] += 10_000_000;
    block.totals[1] += 10_000_000;

    auto view = Navigation(100, 30, model);
    view.selectRow("Cached files");
    view.splitBy(HierarchyId.unit);
    view.selectRow("user.slice");
    view.splitBy(HierarchyId.file);
    view.selectRow("<not attributed>");
    auto row = view.rows[view.state.selected];
    auto scale = view.rows[0].bytes;
    auto eighths = view.geometry.barWidth * 8;
    assert(mapPosition(row.end, eighths, scale) - mapPosition(row.start, eighths, scale) < 8);
    auto y = view.geometry.firstRow + view.state.selected - view.state.scroll;
    auto x = view.geometry.listX;
    auto buffer = view.frame().buffer;
    assert(buffer.textAt(y, x, x + view.geometry.barWidth).canFind("░"));
}

version (unittest) private enum changed = "<changed while measuring>";

unittest // The sizeless row closes its parent's list, after +N more, at any height.
{
    import ncmu.view.layout : autoExpand, flatten;

    auto view = Navigation(100, 30, loweredFixture());
    view.selectRow("File data");
    view.press(Navigate.enter);
    view.selectRow("/");
    view.press(Navigate.enter);
    auto root = view.state.root();
    auto context = view.state.context();
    bool sawBoth;
    foreach (height; 3U .. 60)
    {
        auto expansion = autoExpand(root, height, view.geometry.nameWidth, context);
        auto rows = flatten(root, expansion, context).rows;
        assert(expansion.rowsUsed == rows.length);
        foreach (i, row; rows)
            if (row.marker == Marker.expanded && context.mark(row.node) !is null)
            {
                auto below = rows[i + 1 .. $];
                auto end = below.countUntil!(other => other.depth <= row.depth);
                auto children = below[0 .. end < 0 ? below.length : end];
                assert(children[$ - 1].name == changed && children[$ - 1].lastSibling);
                assert(children[$ - 1].bytes == 0);
                sawBoth |= children.length > 1 && children[$ - 2].node is null;
            }
    }
    assert(sawBoth);
}

unittest // The sizeless row keeps the selection, and cannot be opened.
{
    auto view = Navigation(100, 30, loweredFixture());
    view.selectRow(changed);
    auto root = view.state.root();
    view.press(Navigate.enter);
    assert(view.state.root() is root && view.state.message == "no children");
    view.state.toggleAccounting();
    view.arrange();
    assert(view.rows[view.state.selected].name == changed);
}

unittest // The measured size can exceed the signed range after restoring a reduction.
{
    auto model = parseModel(fixtureWithReducedTotal(1).toString());
    auto view = Navigation(100, 30, model);
    view.splitBy(HierarchyId.file);
    view.selectRow("<none>");
    assert(view.rows[view.state.selected].bytes > 1);
    auto panel = view.panelText();
    assert(panel.canFind("Size lowered by 8.00 EiB from the 8.00 EiB measured."), panel);
}

unittest // The panel of the sizeless row adds up what was taken off the entries it names.
{
    auto view = Navigation(100, 30, loweredFixture());
    view.selectRow(changed);
    auto panel = view.panelText();
    assert(panel.canFind("0 B Memory kept changing while ncmu was measuring it."), panel);
    assert(panel.canFind("by then it had grown by 35 B."), panel);
    assert(panel.canFind("taken off the largest entries: 20 B from document-001 on / " ~
        "10 B from document-000 on / 5 B from <1 smaller files> on /"), panel);

    auto single = Navigation(100, 30, loweredFixture(["document-000": 10]));
    single.selectRow(changed);
    panel = single.panelText();
    assert(panel.canFind("To keep the total correct, that amount was taken off the largest entry, " ~
        "document-000 on /."), panel);

    long[string] many;
    foreach (i; 0 .. 300)
        many[format!"document-%03d"(i)] = 1;
    auto crowded = Navigation(100, 30, loweredFixture(many));
    crowded.selectRow(changed);
    panel = crowded.panelText();
    assert(panel.canFind("grown by 300 B."), panel);
    auto named = panel.split(" from ").length - 1;
    assert(named > 0 && panel.endsWith(format!"and %s more, %s B in all"(300 - named, 300 - named)), panel);
}

unittest // A lowered row says so; a total that comes from the page totals does not.
{
    auto view = Navigation(100, 30, loweredFixture());
    view.selectRow("Cached files");
    assert(!view.panelText().canFind("Size lowered"));
    view.selectRow("File data");
    assert(view.panelText().canFind("Size lowered by 35 B from the"), view.panelText());
    view.press(Navigate.enter);
    view.selectRow("/");
    view.press(Navigate.enter);
    view.selectRow("documents");
    view.press(Navigate.enter);
    view.selectRow("document-001");
    assert(view.panelText().canFind("Size lowered by 20 B from the 60 B measured."), view.panelText());
}

unittest // The panel of the sizeless row names what was measured after what, by the rows it holds.
{
    enum lead = "Memory kept changing while ncmu was measuring it. ";
    enum both = lead ~ "The cached files and kernel objects were listed a little after the " ~
        "totals were read, and by then they took up 25 B more than that.";
    enum objects = lead ~ "Kernel objects were counted a little after the sizes of their caches " ~
        "were read, and by then they took up 15 B more than that.";
    enum files = lead ~ "The list of cached files was read a little after the page totals, and " ~
        "by then it had grown by 10 B.";

    // The panel of the sizeless row in the split of the root's descendant at `path`.
    string panel(HierarchyId split, HierarchyId[] hierarchies, string[] path)
    {
        auto view = Navigation(160, 40, slabFixture());
        auto node = view.rows[view.state.selected].node;
        view.splitBy(hierarchies.length ? hierarchies[0] : split);
        foreach (i, name; path)
        {
            view.selectRow(name);
            node = view.rows[view.state.selected].node;
            view.splitBy(i + 1 < hierarchies.length ? hierarchies[i + 1] : split);
        }
        // Rows expanded further down have marks of their own.
        auto position = view.rows.countUntil!(row => row.name == changed && row.node.parent is node);
        assert(position >= 0);
        view.press(Navigate.first);
        foreach (_; 0 .. position)
            view.press(Navigate.down);
        return view.panelText();
    }

    with (HierarchyId)
    {
        auto text = panel(file, null, null);
        assert(text.canFind(both), text);
        assert(text.canFind("docs on fs") && text.canFind("x on fs"), text);
        text = panel(type, [file, type, type], ["fs", "Kernel"]);
        assert(text.canFind(objects), text);
        text = panel(type, [file, type, type], ["fs", "Cached files"]);
        assert(text.canFind(files), text);
    }
}

unittest // A folder of object caches says it was lowered; the caches themselves do not.
{
    auto view = Navigation(160, 40, slabFixture());
    view.splitBy(HierarchyId.file);
    view.selectRow("fs");
    view.splitBy(HierarchyId.file);
    view.selectRow("docs");
    assert(view.panelText().canFind("Size lowered by 15 B from the 185 B measured."),
        view.panelText());
}

version (unittest)
{
    /// The panel of the root's sizeless row in its split by File, over object
    /// caches in folders of `fs`, each lowered by so much, and by so much more in
    /// a second cache.
    private string loweredPanel(long[string] lowered, long[string] more = null)
    {
        auto builder = emptyBuilder();
        builder.internNode(HierarchyId.location, 0, "RAM");
        foreach (id; [HierarchyId.process, HierarchyId.program])
            builder.addLeafValue(id, builder.internNode(id, 0, "<none>", Role.outside));
        auto dentry = builder.internNode(HierarchyId.type, 0, "dentry");
        auto inode = builder.internNode(HierarchyId.type, 0, "inode_cache");
        immutable long size = 10 * (lowered.length + more.length);
        auto block = builder.addBlock("Slab", [size, size]);
        auto places = builder.addFactor(block,
            [DimensionId.location, DimensionId.unit, DimensionId.process, DimensionId.state]);
        builder.addRow(block, places, [1, 0, 0, 0], [size, size]);
        auto caches = builder.addFactor(block, [DimensionId.type, DimensionId.file], true);
        foreach (type, rows; [dentry: lowered, inode: more])
            foreach (path, bytes; rows)
            {
                uint node;
                foreach (name; ["fs"] ~ path.split('/'))
                    node = builder.internNode(HierarchyId.file, node, name);
                builder.addRow(block, caches, [type, node], [10, 10], bytes);
            }

        auto view = Navigation(160, 40, builder.finish());
        auto root = view.rows[view.state.selected].node;
        view.splitBy(HierarchyId.file);
        auto position = view.rows.countUntil!(row => row.name == changed && row.node.parent is root);
        assert(position >= 0);
        view.press(Navigate.first);
        foreach (_; 0 .. position)
            view.press(Navigate.down);
        return view.panelText();
    }
}

unittest // The panel has an entry for each File node, told apart by path where names are equal.
{
    auto text = loweredPanel(["left/src": 5, "right/src": 7, "docs": 3,
        "a/<3 smaller files>": 2, "b/<3 smaller files>": 2,
        // Of one size, and in another order by name than by path.
        "p/z": 1, "y/b": 1], ["docs": 1]);
    assert(text.canFind("taken off the largest entries: 7 B from right/src on fs " ~
        "5 B from left/src on fs 4 B from docs on fs 2 B from a/<3 smaller files> on fs " ~
        "2 B from b/<3 smaller files> on fs 1 B from z on fs 1 B from b on fs"), text);

    // Two caches in one folder are one entry.
    text = loweredPanel(["left/src": 3], ["left/src": 2]);
    assert(text.canFind("that amount was taken off the largest entry, src on fs."), text);
    text = loweredPanel(["left/src": 5, "right/src": 7]);
    assert(text.canFind("taken off the largest entries: 7 B from right/src on fs " ~
        "5 B from left/src on fs"), text);
}
