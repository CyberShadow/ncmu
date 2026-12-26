module ncmu.ui.render;

import std.algorithm : clamp, max, min, any, count, filter, map, sort;
import std.array : array, replicate;
import std.format : format;
import std.exception : enforce;
import std.string : join, startsWith;

import ncmu.collect.collector : PhaseState, Progress, currentPhase;
import ncmu.model.engine : Node, StepKind;
import ncmu.model.model : Accounting, Bytes, DimensionId, HierarchyId, Model, Place, Role, displayText;
import ncmu.model.palette;
import ncmu.model.palette : TypeInfo;
import ncmu.ui.cells : Attr, Cell, CellBuffer, boundedText, bytesPerColumn, displayPrefix,
    displayWidth, wrapText;
import ncmu.view.bars : alignedRuns, renderRuns;
import ncmu.view.format : humanSize, humanSizeUnsigned, percent;
import ncmu.view.layout : Marker, Row;
import ncmu.view.state : Action, ViewState, accountingLabels, lowerLabel;

private enum shareHeading = "SHARE OF VIEW";


struct Geometry
{
    int width, height, listX, barWidth, nameX, firstRow, footerY;
    uint listHeight;
    bool tooSmall;

    this(int width, int height, bool showPanel)
    {
        this.width = width;
        this.height = height;
        tooSmall = width < 60 || height < 16;
        if (tooSmall)
            return;
        if (showPanel && width >= 80)
            listX = clamp(width * 3 / 10, 28, 44);
        barWidth = clamp((width - listX - 12) * 3 / 10,
            displayWidth(shareHeading), 40);
        nameX = listX + 10 + barWidth;
        footerY = height - 6;
        // Reclaim blank header rows when wrapping the legend crowds the list.
        firstRow = clamp(footerY - 3, 6, 8);
        listHeight = footerY - firstRow;
    }

    int nameWidth() const
    {
        return width - nameX;
    }
}

private enum title = Cell(' ', ACCENT, HEADER, Attr.bold);
private enum muted = Cell(' ', MUTED);
private enum rule = Cell('─', RULE);
private enum panel = Cell(' ', TEXT, PANEL);
private enum panelTitle = Cell(' ', ACCENT, PANEL, Attr.bold);
private enum activeTab = Cell(' ', ACCENT, ACTIVE, Attr.bold);
private enum selectedRow = Cell(' ', TEXT, ACTIVE);

unittest // Every fixed text and chrome style retains ANSI contrast.
{
    foreach (style; [Cell.init, title, muted, rule, panel, panelTitle, activeTab, selectedRow])
        assert(style.fg.ansi != style.bg.ansi);
}

struct Hit
{
    int x, y, width, height;
    Action action;
    int value;

    bool contains(int x, int y) const
    {
        return x >= this.x && x < this.x + width && y >= this.y && y < this.y + height;
    }
}

struct Frame
{
    CellBuffer buffer;
    Hit[] hits;
}

private string[7] compactSplitLabels(const Model model, int width)
{
    string[7] labels, compact;
    foreach (i, ref label; labels)
        label = displayText(boundedText(model.hierarchies[i].label, width * bytesPerColumn));

    // Each button has a key and a gap. Leave room for [ ] and the override dot.
    enum chrome = 7 * 2 + 6 + 3 + 1;
    auto budget = width - chrome;
    int used;
    foreach (i, label; labels)
    {
        if (labels[].count(label) > 1)
            continue;
        auto columns = displayWidth(label);
        if (columns <= 5)
            compact[i] = label;
        else
            foreach (limit; 3 .. min(columns, budget) + 1)
            {
                auto prefix = displayPrefix(label, limit);
                if (displayWidth(prefix) >= 3 &&
                    !labels[].any!(other => other != label && other.startsWith(prefix)))
                {
                    compact[i] = prefix;
                    break;
                }
            }
        used += displayWidth(compact[i]);
    }
    return used <= budget ? compact : typeof(compact).init;
}

private void putProgressBar(ref CellBuffer screen, int x, int y, int width, double fraction,
    Cell style)
{
    auto filled = cast(int) (fraction * width);
    style.fg = ACCENT;
    screen.put(x, y, filled, "━".replicate(filled), style);
    style.fg = RULE;
    screen.put(x + filled, y, width - filled, "─".replicate(width - filled), style);
}

/// Rounded down, so that 100% means a complete scan.
private string percentText(double fraction)
{
    return format("%3d%%", cast(int) (fraction * 100));
}

/// The screen shown while the first scan runs.
CellBuffer renderScan(const Progress scan, Geometry geometry)
{
    auto screen = CellBuffer(geometry.width, geometry.height);
    int width = geometry.width;
    if (geometry.tooSmall)
    {
        screen.put(0, 0, width, "Window too small");
        return screen;
    }

    enum quit = "q Quit";
    int quitX = width - displayWidth(quit) - 1;
    screen.fill(0, 0, width, title);
    screen.put(1, 0, quitX - 2, "ncmu  Scanning this system", title);
    screen.put(quitX, 0, displayWidth(quit), quit, title);

    auto barWidth = min(52, width - 12);
    putProgressBar(screen, 3, 2, barWidth, scan.fraction, Cell.init);
    screen.put(5 + barWidth, 2, 4, percentText(scan.fraction));

    int labelWidth;
    foreach (phase; scan.phases)
        labelWidth = max(labelWidth, displayWidth(phase.label));
    int y = 4;
    int countX = 5 + labelWidth + 3;
    foreach (phase; scan.phases)
    {
        immutable string[3] marks = ["  ", "▸ ", "✓ "];
        auto style = phase.state == PhaseState.pending ? muted : Cell.init;
        screen.put(3, y, 2, marks[phase.state], style);
        screen.put(5, y, labelWidth, phase.label, style);
        screen.put(countX, y, width - countX - 1, displayText(phase.count), style);
        ++y;
    }

    ++y;
    string[] lines;
    foreach (limitation; scan.limitations)
        lines ~= wrapText(displayText(limitation), width - 6);
    auto room = geometry.height - y;
    // Every limitation is in the provenance of the result, which help lists.
    if (lines.length > room)
        lines = lines[0 .. room - 1] ~ "More limitations: help lists them all after the scan.";
    foreach (line; lines)
        screen.put(3, y++, width - 6, line, muted);
    return screen;
}

Frame render(const Model model, ref ViewState state, Row[] rows, Geometry geometry, int helpOffset = -1,
    string headline = null, const(Progress)* rescan = null, bool canRescan = false)
{
    Frame frame;
    frame.buffer = CellBuffer(geometry.width, geometry.height);
    ref CellBuffer screen() { return frame.buffer; }
    int width = geometry.width;
    int height = geometry.height;
    if (geometry.tooSmall)
    {
        screen.put(0, 0, width, "Window too small");
        return frame;
    }

    if (helpOffset >= 0)
    {
        drawHelp(screen, helpOffset, state, model, canRescan);
        return frame;
    }

    auto viewRoot = state.root();
    auto root = state.engine.root();
    auto selectedRowData = rows[state.selected];
    auto selectedNode = selectedRowData.node is null ? selectedRowData.parent : selectedRowData.node;
    auto palette = state.engine.palette;
    TypeInfo[slotCount] slots;
    foreach (i, ref slot; slots)
        slot = TypeInfo(palette.labels[i], palette.colours[i], i == Slot.unknown, palette.labels[i]);

    screen.fill(0, 0, width, title);
    auto mode = root.name ~ " · " ~ accountingLabels[state.accounting];
    auto lead = headline.length ? displayText(headline) ~ " · " : null;
    int titleWidth = width - 1;
    if (rescan !is null)
    {
        enum barWidth = 10;
        auto percentage = " " ~ percentText(rescan.fraction);
        auto phase = currentPhase(rescan.phases);
        auto label = phase is null ? null : " " ~ phase.label;
        // The phase goes before any of the headline does.
        auto keep = "ncmu  " ~ (headline.length ? displayText(headline) : mode);
        if (1 + displayWidth(keep) + 2 + barWidth + displayWidth(percentage ~ label) + 1 > width)
            label = null;
        auto text = percentage ~ label;
        int x = width - 1 - barWidth - displayWidth(text);
        putProgressBar(screen, x, 0, barWidth, rescan.fraction, title);
        screen.put(x + barWidth, 0, displayWidth(text), text, title);
        titleWidth = x - 2;
    }
    screen.put(1, 0, titleWidth, "ncmu  " ~ lead ~ mode ~ " · Snapshot " ~
        displayText(model.capturedAt), title);
    if (auto splitNode = state.splitTarget(rows))
    {
        int tabX = 1;
        auto split = state.effectiveSplit(splitNode);
        auto compact = width < 80 ? compactSplitLabels(model, width) : string[7].init;
        immutable int[] labelWidths = [4, 8, 4, 7, 4, 5, 7];
        if (width >= 80)
        {
            screen.put(tabX, 1, 5, "Split", muted);
            tabX += 7;
        }
        foreach (key; '1' .. '8')
        {
            auto hierarchy = state.splitForKey(key);
            auto dimension = model.hierarchies[hierarchy];
            auto label = width < 80 ? compact[hierarchy] : dimension.label;
            auto labelWidth = width < 80 ? displayWidth(label) : labelWidths[hierarchy];
            bool active = split == hierarchy;
            auto style = active ? activeTab : state.engine.exhausted(splitNode, hierarchy) ? muted : Cell.init;
            int x = tabX;
            if (active)
                x += screen.put(x, 1, 1, "[", style);
            if (label.length)
            {
                x += screen.put(x, 1, 2, dimension.key ~ " ", style);
                x += width < 80 ? screen.put(x, 1, labelWidth, label, style)
                    : screen.putDecoded(x, 1, labelWidth, label, style);
            }
            else
                x += screen.put(x, 1, 1, dimension.key, style);
            if (active)
                x += screen.put(x, 1, 2, state.isActiveOverride(splitNode) ? "]•" : "]", style);
            frame.hits ~= Hit(tabX, 1, x - tabX, 1, Action.split, hierarchy);
            tabX = x + (width < 80 ? 1 : 2);
        }
    }

    int tabX = 1;
    void toggle(string label, Action action)
    {
        auto length = min(width - tabX, displayWidth(label));
        screen.put(tabX, 2, length, label, activeTab);
        frame.hits ~= Hit(tabX, 2, length, 1, action);
        tabX = min(width, tabX + length + 2);
    }
    toggle(state.accounting == Accounting.fair ? "a [Fair] Represented" :
        "a Fair [Represented]", Action.accounting);
    auto colourLabel = model.hierarchies[palette.hierarchy].label;
    toggle("c Colour: " ~ displayText(boundedText(colourLabel, width * bytesPerColumn)), Action.colour);

    auto size = humanSize(selectedNode.bytes[state.accounting]);
    int sizeX = width - displayWidth(size) - 1;
    screen.putJoinedDecoded(1, 3, sizeX - 2, state.breadcrumbParts(selectedNode), "");
    screen.put(sizeX, 3, displayWidth(size), size);
    if (geometry.firstRow > 6)
        screen.fill(0, 4, width, rule);

    int listX = geometry.listX;
    int headings = geometry.firstRow - 2;
    int sizeEnd = geometry.nameX - 1;
    screen.put(listX, headings, geometry.barWidth, shareHeading, muted);
    screen.put(sizeEnd - 8, headings, 8, "SIZE", muted);
    screen.put(geometry.nameX + 3, headings, geometry.nameWidth - 3, "NAME", muted);
    screen.fill(listX, headings + 1, width - listX, rule);

    long scale = viewRoot.bytes[state.accounting];
    foreach (i; state.scroll .. min(cast(int) rows.length, state.scroll + cast(int) geometry.listHeight))
    {
        auto row = rows[i];
        int y = geometry.firstRow + i - state.scroll;
        bool selected = i == state.selected;
        auto style = selected ? selectedRow : Cell.init;
        int barCueX = listX + geometry.barWidth;
        screen.fill(barCueX, y, geometry.nameX - barCueX, style);
        if (selected)
            screen.at(barCueX, y) = Cell('▏', ACCENT, ACTIVE);
        size = humanSize(row.bytes);
        int sizeWidth = displayWidth(size);
        screen.put(sizeEnd - sizeWidth, y, sizeWidth, size, style);
        auto bar = renderRuns(alignedRuns(geometry.barWidth, scale, row.start, row.end,
            row.parentStart, row.parentEnd, row.comp, slots,
            row.node !is null && row.node.role == Role.remainder), selected);
        foreach (j, cell; bar)
            screen.at(listX + cast(int) j, y) = Cell(cell.glyph, cell.fg, cell.bg);

        auto treeStyle = muted;
        treeStyle.bg = style.bg;
        int x = geometry.nameX;
        int indent = clamp(row.depth - 1, 0, (geometry.nameWidth - 6) / 2);
        foreach (level; 0 .. indent)
        {
            bool guide = level < 64 && (row.guides & (1UL << level)) != 0;
            screen.put(x, y, 2, guide ? "│ " : "  ", treeStyle);
            x += 2;
        }
        if (row.depth)
        {
            screen.put(x, y, 2, indent < row.depth - 1 ? "… " : row.lastSibling ? "└─" : "├─", treeStyle);
            x += 2;
        }
        immutable string[3] markers = ["  ", "▸ ", "▾ "];
        screen.put(x, y, 2, markers[row.marker], treeStyle);
        x += 2;
        if (!selected && row.node !is null &&
            (row.node.role == Role.pruned || row.node.role == Role.outside))
            style.fg = MUTED;
        screen.fill(x, y, width - x, style);
        // An expanded row names the dimension that groups its children.
        string tag;
        if (row.marker == Marker.expanded)
        {
            auto splitLabel = model.hierarchies[state.effectiveSplit(row.node)].label;
            tag = " ▸ by " ~ lowerLabel(boundedText(splitLabel, width * bytesPerColumn));
        }
        int tagWidth = displayWidth(tag);
        // Deep indentation can leave no room beside a legible name.
        if (width - x - tagWidth < 8)
            tag = null, tagWidth = 0;
        int nameEnd = x + screen.putDecoded(x, y, width - x - tagWidth, row.name, style);
        if (tag.length)
        {
            auto tagStyle = muted;
            tagStyle.bg = style.bg;
            screen.put(nameEnd, y, tagWidth, tag, tagStyle);
            // Listed before the row's own target, which covers the same cells.
            frame.hits ~= Hit(nameEnd, y, tagWidth, 1, Action.cycle, i);
        }
        frame.hits ~= Hit(listX, y, width - listX, 1, Action.row, i);
    }
    if (listX > 0)
        drawPanel(screen, listX, headings, geometry.footerY, selectedRowData, viewRoot, state, model, slots);

    screen.fill(0, geometry.footerY, width, rule);
    int columnWidth = (width - 1) / 4;
    int entry;
    foreach (type; slots)
    {
        if (!type.legend.length)
            continue;
        int x = 1 + (entry % 4) * columnWidth;
        int y = geometry.footerY + 1 + entry / 4;
        screen.put(x, y, 1, type.hatched ? "░" : "■", Cell(' ', type.color));
        screen.putDecoded(x + 2, y, columnWidth - 3, type.legend, muted);
        ++entry;
    }
    // The title already carries the headline.
    screen.putJoinedDecoded(1, height - 2, width - 1,
        model.provenance.filter!(line => line != headline), " · ", muted);
    auto actions = state.atTop ? "? Help  q Quit" : "? Help  q Back";
    int actionX = width - displayWidth(actions) - 1;
    auto hints = "↑↓ Move  Tab Split  Enter Open  i Info  Space Fold";
    screen.putDecoded(1, height - 1, actionX - 2, state.message.length ? state.message : hints);
    screen.put(actionX, height - 1, displayWidth(actions), actions);
    return frame;
}

/// How far zswap shrank the data, where the model has both of its sizes.
private string compression(const Model model, ref ViewState state)
{
    long size(Node parent, HierarchyId hierarchy, string name, out Node child)
    {
        foreach (node; state.engine.children(parent, hierarchy).order[state.accounting])
            if (model.hierarchies[hierarchy].names[node.step.node] == name)
            {
                child = node;
                return node.bytes[state.accounting];
            }
        return 0;
    }

    Node swap, stored, pool;
    if (!size(state.engine.root(), HierarchyId.location, "Swap", swap))
        return null;
    auto logical = size(swap, HierarchyId.location, "Compressed in RAM", stored);
    auto physical = size(state.engine.root(), HierarchyId.type, "Zswap pool (holds compressed swap)", pool);
    return logical && physical ? format!" (%.1f:1 compression)"(cast(double) logical / physical) : null;
}

private void drawPanel(ref CellBuffer screen, int width, int top, int bottom, Row row,
    Node root, ref ViewState state, const Model model, const(TypeInfo)[] slots)
{
    foreach (y; top .. bottom)
    {
        screen.fill(0, y, width - 1, panel);
        auto divider = rule;
        divider.glyph = '│';
        screen.at(width - 1, y) = divider;
    }
    int y = top;
    int content = width - 3;
    void line(string text, Cell style = panel)
    {
        if (y < bottom)
            screen.putDecoded(1, y++, content, text, style);
    }
    string detailPrefix(string text)
    {
        auto prefix = boundedText(text, max(0, bottom - y) * content * bytesPerColumn);
        return prefix.length != text.length ? prefix ~ "…" : prefix;
    }
    string[] paragraphLines(string text)
    {
        if (y >= bottom)
            return null;
        return wrapText(displayText(detailPrefix(text)), content);
    }
    void paragraph(string text)
    {
        foreach (part; paragraphLines(text))
            line(part);
    }

    void metric(string label, long bytes)
    {
        if (y >= bottom)
            return;
        auto amount = humanSize(bytes);
        auto amountWidth = displayWidth(amount);
        screen.putDecoded(1, y, content - amountWidth - 1, label, panel);
        screen.put(1 + content - amountWidth, y++, amountWidth, amount, panel);
    }

    line(row.name, panelTitle);
    auto node = row.node;
    if (node !is null && node.step.kind == StepKind.changed)
    {
        line(humanSize(row.bytes));
        auto entries = state.engine.loweredEntries(node);
        long total;
        foreach (entry; entries)
            total += entry.bytes;
        immutable objects = node.reductions.any!(reduction => reduction.fileOnly);
        immutable files = node.reductions.any!(reduction => !reduction.fileOnly);
        auto cause = objects && files
            ? "The cached files and kernel objects were listed a little after the totals were " ~
                "read, and by then they took up " ~ humanSize(total) ~ " more than that. "
            : objects
            ? "Kernel objects were counted a little after the sizes of their caches were read, " ~
                "and by then they took up " ~ humanSize(total) ~ " more than that. "
            : "The list of cached files was read a little after the page totals, and by then it " ~
                "had grown by " ~ humanSize(total) ~ ". ";
        auto story = "Memory kept changing while ncmu was measuring it. " ~ cause;
        if (entries.length == 1)
        {
            paragraph(story ~ "To keep the total correct, that amount was taken off the largest " ~
                "entry, " ~ detailPrefix(entries[0].name) ~ ".");
            return;
        }
        paragraph(story ~ "To keep the totals correct, that amount was taken off the largest entries:");
        foreach (i, entry; entries)
        {
            auto text = humanSize(entry.bytes) ~ " from " ~ detailPrefix(entry.name);
            // Keep two lines for the sum of what does not fit.
            auto reserve = i + 1 == entries.length ? 0 : 2;
            auto lines = paragraphLines(text);
            if (y + lines.length + reserve > bottom)
            {
                long rest;
                foreach (other; entries[i .. $])
                    rest += other.bytes;
                paragraph(format!"and %s more, %s in all"(entries.length - i, humanSize(rest)));
                break;
            }
            foreach (part; lines)
                line(part);
        }
        return;
    }
    auto parent = node is null ? row.parent : node.parent;
    if (parent is null)
        parent = root;
    auto viewShare = percent(row.bytes, root.bytes[state.accounting]);
    auto parentShare = percent(row.bytes, parent.bytes[state.accounting]);
    auto shares = viewShare ~ " view · " ~ parentShare;
    line(humanSize(row.bytes));
    line(shares ~ (displayWidth(shares ~ " parent") <= content ? " parent" : " par."));
    if (node !is null)
    {
        if (auto lowering = state.engine.lowering(node))
        {
            long lowered;
            foreach (reduction; lowering)
                lowered += reduction.bytes;
            auto measured = cast(ulong) row.bytes + cast(ulong) lowered;
            paragraph("Size lowered by " ~ humanSize(lowered) ~ " from the " ~
                humanSizeUnsigned(measured) ~ " measured. An estimate: memory grew while ncmu " ~
                "was measuring, and it cannot tell which entry really grew.");
        }
        auto places = node.places[state.accounting];
        metric("In RAM:", places[Place.ram]);
        metric("Swapped:", places[Place.swap]);
        if (places[Place.unknown])
            metric("Unplaced:", places[Place.unknown]);
        auto placement = node.constraints[HierarchyId.location].node;
        if (node.parent is null)
            paragraph("RAM (physical) + swapped-out data (logical size).");
        else if (model.hierarchies[HierarchyId.location].names[placement] == "Compressed in RAM")
            paragraph("Logical size. Its physical cost is under RAM > Zswap pool" ~
                compression(model, state) ~ ".");
        else if (placement != 0 && placement != model.ram)
            paragraph("Swapped data at its logical size, before compression.");

        metric("Fair:", node.bytes[Accounting.fair]);
        metric("Represented:", node.bytes[Accounting.represented]);

        long rss, swap;
        bool hasProcesses;
        void addProcess(ulong pid)
        {
            auto process = model.processes[pid];
            hasProcesses = true;
            enforce(process.rssBytes <= long.max - rss, "Process RSS total overflow");
            enforce(process.swapRefBytes <= long.max - swap, "Process swap reference total overflow");
            rss += process.rssBytes;
            swap += process.swapRefBytes;
        }
        if (auto pid = state.engine.pid(node))
            addProcess(pid);
        else if (node.parent !is null &&
            model.hierarchies[node.step.hierarchy].dimension == DimensionId.process)
        {
            // Membership comes from both views of the PID column. Byte
            // attribution can stop at a common ancestor of these members.
            bool belongs(size_t value, HierarchyId id)
            {
                auto constraint = node.constraints[id];
                auto hierarchy = &model.hierarchies[id];
                auto member = hierarchy.leaf[value];
                final switch (constraint.kind)
                {
                    case StepKind.changed: assert(0);
                    case StepKind.unknown: return false;
                    case StepKind.direct: return member == constraint.node;
                    case StepKind.value:
                        return hierarchy.ancestor(member, hierarchy.depths[constraint.node]) == constraint.node;
                }
            }

            foreach (value, pid; model.pidValues)
                if (pid && belongs(value, HierarchyId.process) && belongs(value, HierarchyId.program))
                    addProcess(pid);
        }
        if (hasProcesses)
        {
            metric("RSS:", rss);
            metric("Swap refs:", swap);
            paragraph("Overlapping, not additive.");
        }

        auto split = state.effectiveSplit(node);
        auto inherited = state.inheritedSplit(node);
        if (split < 0)
            paragraph(inherited >= 0 ? "Exhausted: " ~ model.hierarchies[inherited].label ~
                " · press 1–7" : "No continuation · press 1–7");
        else
        {
            auto text = "Split by: " ~ model.hierarchies[split].label;
            if (state.isActiveOverride(node))
                text ~= " (set here)";
            else if (split != inherited)
                text ~= inherited == HierarchyId.location
                    ? " (follows Location)" : " (continued from Type)";
            paragraph(text);
        }

        if (node.step.kind == StepKind.unknown)
        {
            foreach (i, part; node.parts)
            {
                if (part.bytes == Bytes.init)
                    continue;
                string[] dimensions;
                foreach (dimension; model.blocks[i].factors[part.factor].dimensions)
                    dimensions ~= model.dimensions[dimension].label;
                paragraph("This source records " ~ dimensions.join(", ") ~ " separately from " ~
                    model.hierarchies[node.step.hierarchy].label ~ ".");
            }
        }
        else if (auto note = state.engine.note(node))
            paragraph(note);
        else
            final switch (node.role)
            {
                case Role.ordinary: break;
                case Role.remainder: paragraph("The snapshot could not attribute these bytes more precisely."); break;
                case Role.outside: paragraph("These bytes fall outside the named groups."); break;
                case Role.pruned: paragraph(format!"The snapshot summed %s smaller items."(node.prunedCount)); break;
            }
        if (auto kernel = state.engine.kernel(node))
            paragraph("Kernel: " ~ kernel);

        auto type = &model.hierarchies[HierarchyId.type];
        auto category = type.ancestor(node.constraints[HierarchyId.type].node, 1);
        switch (type.names[category])
        {
            case "Cached files": paragraph("Files and filesystem metadata kept in RAM to speed up access."); break;
            case "Process memory (anonymous)": paragraph("Process memory without a backing file, including stacks and heaps."); break;
            case "Kernel": paragraph("Memory used by the kernel for its own data and structures."); break;
            case "Zswap pool (holds compressed swap)":
                paragraph("Physical RAM holding compressed swap. Its logical size is under Swap > " ~
                    "Compressed in RAM" ~ compression(model, state) ~ ".");
                break;
            case "In-memory files (tmpfs, shm)": paragraph("Temporary files and shared memory stored in RAM."); break;
            case "Free": paragraph("RAM currently unused."); break;
            case "Reserved at boot": paragraph("RAM reserved at boot and unavailable for normal allocations."); break;
            case "Unexplained": paragraph("RAM the snapshot could not account for."); break;
            default: break;
        }
    }
    else
        line("Open to show more children.");

    if (y + 1 < bottom)
        line("BREAKDOWN", panelTitle);
    foreach (i, amount; row.comp)
        if (amount)
            metric(slots[i].legend, amount);

    if (node !is null)
    {
        size_t sources;
        foreach (part; node.parts)
            sources += part.bytes[state.accounting] > 0;
        if (sources > 1)
        {
            line("SOURCES", panelTitle);
            foreach (i, part; node.parts)
                if (auto bytes = part.bytes[state.accounting])
                    metric(model.blocks[i].source, bytes);
        }
    }
}

int helpScrollLimit(int width, int height, ref ViewState state, const Model model, bool canRescan)
{
    auto lines = state.cachedHelp(width, canRescan, () => helpLines(width, state, model, canRescan));
    return max(0, cast(int) lines.length - (height - 2));
}

private string[] helpLines(int width, ref const ViewState state, const Model model, bool canRescan)
{
    string[] splitButtons;
    foreach (key; '1' .. '8')
    {
        auto hierarchy = &model.hierarchies[state.splitForKey(key)];
        splitButtons ~= hierarchy.key ~ " " ~ displayText(hierarchy.label);
    }
    string[] paragraphs = [
        "↑↓ / j k / PgUp / PgDn / Home / End    Select a row",
        "Space    Expand or fold",
        "*    Fold everything else and expand the selected row",
        "→ / l    Expand or select the first child",
        "Enter    Open the selected row as the view root",
        "← / h    Fold or select the parent",
        "Esc / Backspace / q    Return to the last root",
        "1–7    Split by " ~ splitButtons.join(" · "),
        "Tab / Shift-Tab    Next or previous split of the selected row",
        "a    Toggle fair share / represented",
        "c    Cycle colouring dimension",
        "i    Toggle panel       Ctrl-L    Redraw       q    Quit at the top",
    ];
    if (canRescan)
        paragraphs ~= "r    Scan this system again, keeping the view";
    paragraphs ~= [
        "? / F1    Open help",
        "",
        "The total is RAM (physical) + swapped-out data (logical size). " ~
            "Data compressed in RAM counts twice: its logical size under Swap, " ~
            "and its physical cost under RAM as the zswap pool.",
        "Bars share the view root's scale. Grey marks the parent span in 256-colour mode.",
        "Colours show composition in the colouring dimension. Hatching marks uncertain bytes.",
        "▸ by … on an expanded row names how its children are grouped.",
        "+N more hides children. Space, Enter or → shows more.",
        "Pruned rows sum small items omitted by the snapshot.",
        "Fair share divides shared memory among its users.",
        "Represented assigns each page wholly to one selected mapping process.",
        "<not attributed> means the source measured the dimensions separately.",
        "<changed while measuring> reports memory that grew while ncmu was measuring it. " ~
            "Its size is zero: the growth was taken off the largest entries it names.",
    ];
    // The footer has room for one truncated line; list them all here.
    if (model.provenance.length)
        paragraphs ~= ["", "About this snapshot:"] ~ model.provenance.map!displayText.array;
    string[] lines;
    foreach (paragraph; paragraphs)
        lines ~= paragraph.length ? wrapText(paragraph, width - 2) : [""];
    return lines;
}

private void drawHelp(ref CellBuffer screen, int offset, ref ViewState state, const Model model,
    bool canRescan)
{
    auto width = screen.width;
    auto lines = state.cachedHelp(width, canRescan, () => helpLines(width, state, model, canRescan));
    screen.put(1, 0, screen.width - 2, "ncmu Help", title);
    foreach (y, line; lines[offset .. min(lines.length, offset + screen.height - 2)])
        screen.put(1, cast(int) y + 1, screen.width - 2, line);
    auto hint = lines.length > screen.height - 2
        ? "↑↓ PgUp PgDn Scroll   Other keys Close"
        : "Any key closes help";
    screen.put(1, screen.height - 1, screen.width - 2, hint, muted);
}
