module ncmu.ui.render;

import std.algorithm : clamp, max, min, reverse;
import std.format : format;
import std.range : walkLength;
import std.string : join, replace, splitLines, wrap;
import std.utf : byDchar;

import ncmu.model.model : Accounting, Axis, Model, Node, Role, Tree, TreeId, TypeInfo, perspectiveLabel;
import ncmu.model.palette;
import ncmu.ui.cells : Attr, Cell, CellBuffer;
import ncmu.view.bars : alignedRuns, renderRuns, rssRuns;
import ncmu.view.format : humanSize, percent;
import ncmu.view.layout : Marker, Row;
import ncmu.view.state : AxisState, ViewState, accountingLabels, groupingLabels;

private enum shareHeading = "SHARE OF VIEW";
private enum rssHeading = "MAPPED BYTES";

struct Geometry
{
    private struct Swatch
    {
        int x, line;
    }

    private Swatch[] swatches;
    int width, height, listX, barWidth, nameX, firstRow, footerY;
    uint listHeight;
    bool tooSmall;

    this(int width, int height, bool showPanel, const(TypeInfo)[] types)
    {
        this.width = width;
        this.height = height;
        tooSmall = width < 60 || height < 16;
        if (tooSmall)
            return;
        if (showPanel && width >= 80)
            listX = clamp(width * 3 / 10, 28, 44);
        barWidth = clamp((width - listX - 12) * 3 / 10,
            cast(int) max(shareHeading.length, rssHeading.length), 40);
        nameX = listX + 10 + barWidth;
        int x = 1;
        int line;
        foreach (type; types)
        {
            int length = cast(int) type.legend.length + 2;
            if (x + length > width)
            {
                x = 1;
                ++line;
            }
            swatches ~= Swatch(x, line);
            x += length + 2;
        }
        footerY = height - 3 - max(2, line + 1);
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

CellBuffer render(Model model, Tree tree, ref AxisState state,
    Row[] rows, Geometry geometry, int helpOffset = -1, TreeId id = TreeId.init)
{
    auto screen = CellBuffer(geometry.width, geometry.height);
    int width = geometry.width;
    int height = geometry.height;
    if (geometry.tooSmall)
    {
        screen.put(0, 0, width, "Window too small");
        return screen;
    }

    if (helpOffset >= 0)
    {
        drawHelp(screen, helpOffset);
        return screen;
    }

    auto perspective = perspectiveLabel(id.perspective.length ? id.perspective : model.perspectives[0]);
    bool rss = id.accounting == Accounting.rss;
    screen.fill(0, 0, width, title);
    auto mode = perspective ~ " · " ~ accountingLabels[id.accounting];
    auto metadata = mode ~ " · Snapshot " ~ model.capturedAt;
    enum fullTitle = "ncmu  Expanded tree  ";
    enum shortTitle = "ncmu  ";
    auto branding = 1 + fullTitle.length + metadata.byDchar.walkLength <= width
        ? fullTitle : shortTitle;
    if (1 + branding.length + metadata.byDchar.walkLength > width)
        metadata = mode ~ " · " ~ model.capturedAt;
    screen.put(1, 0, width - 1, branding ~ metadata, title);
    int tabX = 1;
    immutable string[Axis.max + 1] tabs = ["1 Type", "2 Units", "3 Processes", "4 Files"];
    foreach (axis, label; tabs)
    {
        bool active = axis == id.axis;
        auto tab = active ? "[" ~ label ~ "]" : label;
        screen.put(tabX, 1, cast(int) tab.length, tab, active ? activeTab : muted);
        tabX += cast(int) tab.length + 2;
    }
    if (id.axis == Axis.processes)
        screen.put(tabX, 1, width - tabX, groupingLabels[id.grouping], muted);
    if (rss)
        screen.put(1, 2, width - 2, "overlapping, don't add up", muted);

    auto viewRoot = state.root(tree);
    string[] path;
    for (auto node = viewRoot; node !is null; node = node.parent)
        path ~= node.name;
    path.reverse;
    path[0] = perspective;
    auto size = humanSize(viewRoot.bytes);
    int sizeX = width - cast(int) size.length - 1;
    screen.put(1, 3, sizeX - 2, path.join(" › "));
    screen.put(sizeX, 3, cast(int) size.length, size);
    if (geometry.firstRow > 6)
        screen.fill(0, 4, width, rule);

    int listX = geometry.listX;
    int headings = geometry.firstRow - 2;
    int sizeEnd = geometry.nameX - 1;
    screen.put(listX, headings, geometry.barWidth, rss ? rssHeading : shareHeading, muted);
    screen.put(sizeEnd - 8, headings, 8, "SIZE", muted);
    screen.put(geometry.nameX + 3, headings, geometry.nameWidth - 3, "NAME", muted);
    screen.fill(listX, headings + 1, width - listX, rule);

    long scale = viewRoot.bytes;
    if (rss)
        foreach (ref row; rows)
            scale = max(scale, row.end);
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
        long value = rss ? row.end - row.start : row.bytes;
        size = rss && row.start < 0 ? "–" : humanSize(value);
        int sizeWidth = cast(int) size.byDchar.walkLength;
        screen.put(sizeEnd - sizeWidth, y, sizeWidth, size, style);
        auto bar = renderRuns(rss ? rssRuns(geometry.barWidth, scale, row.start, row.end) :
            alignedRuns(geometry.barWidth, scale,
            row.start, row.end, row.parentStart, row.parentEnd, row.comp, tree.types,
            (row.node is null ? row.parent : row.node).unresolved), selected);
        foreach (j, cell; bar)
            screen.at(listX + cast(int) j, y) = Cell(cell.glyph, cell.fg, cell.bg);

        auto treeStyle = muted;
        treeStyle.bg = style.bg;
        int x = geometry.nameX;
        int indent = min(row.depth - 1, (geometry.nameWidth - 6) / 2);
        foreach (level; 0 .. indent)
        {
            bool guide = level < 64 && (row.guides & (1UL << level)) != 0;
            screen.put(x, y, 2, guide ? "│ " : "  ", treeStyle);
            x += 2;
        }
        screen.put(x, y, 2, indent < row.depth - 1 ? "… " : row.lastSibling ? "└─" : "├─", treeStyle);
        x += 2;
        immutable string[3] markers = ["  ", "▸ ", "▾ "];
        screen.put(x, y, 2, markers[row.marker], treeStyle);
        x += 2;
        if (!selected && row.node !is null &&
            (row.node.role == Role.pruned || row.node.role == Role.outside))
            style.fg = MUTED;
        screen.fill(x, y, width - x, style);
        screen.put(x, y, width - x, row.name, style);
    }
    if (listX > 0 && rows.length)
        drawPanel(screen, listX, headings, geometry.footerY, rows[state.selected], viewRoot, tree, model, id);

    screen.fill(0, geometry.footerY, width, rule);
    foreach (i, ref type; rss ? null : tree.types)
    {
        auto slot = geometry.swatches[i];
        int y = geometry.footerY + 1 + slot.line;
        screen.put(slot.x, y, 1, type.hatched ? "░" : "■", Cell(' ', type.color));
        screen.put(slot.x + 2, y, width - slot.x - 2, type.legend, muted);
    }
    screen.put(1, height - 2, width - 1, model.provenance.join(" · "), muted);
    auto actions = state.atTop ? "? Help  q Quit" : "? Help  q Back";
    int actionX = width - cast(int) actions.length - 1;
    auto hints = id.axis == Axis.processes
        ? "↑↓ Move  Space Fold  m View  a Mode  t Group"
        : "↑↓ Move  Space Fold  m View  Enter Open";
    screen.put(1, height - 1, actionX - 2, state.message.length ? state.message : hints);
    screen.put(actionX, height - 1, cast(int) actions.length, actions);
    return screen;
}

private void drawPanel(ref CellBuffer screen, int width, int top, int bottom,
    Row row, Node root, Tree tree, Model model, TreeId id)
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
        screen.put(1, y++, content, text, style);
    }

    bool process = id.axis == Axis.processes && row.node !is null;
    enum accountingRows = Accounting.max + 1;
    int detailsEnd = process ? bottom - accountingRows : bottom;
    // At short heights use the selected name as the header to keep a content row.
    if (bottom - top >= 7 && detailsEnd - top >= 4)
        line("SELECTED", panelTitle);
    line(row.name, panelTitle);
    if (y < detailsEnd)
        line(humanSize(row.bytes));
    if (y < detailsEnd)
    {
        auto shares = percent(row.bytes, root.bytes) ~ " view · " ~
            percent(row.bytes, row.parent.bytes) ~ " parent";
        if (shares.byDchar.walkLength > content)
            shares = shares.replace("100.0%", "100%");
        line(shares);
    }

    if (process)
    {
        assert(bottom - y >= accountingRows);
        immutable string[Accounting.max + 1] labels =
            ["Fair share", "Represented", "Only theirs", "Mapped bytes"];
        foreach (accounting, label; labels)
        {
            id.accounting = cast(Accounting) accounting;
            long value = -1;
            if (auto sibling = ViewState.accountingTree(model, id))
                if (auto match = row.key in (*sibling).byKey)
                    value = id.accounting == Accounting.rss ? (*match).rss : (*match).bytes;
            auto size = value < 0 ? "–" : humanSize(value);
            int sizeWidth = cast(int) size.byDchar.walkLength;
            screen.put(1, y, content - sizeWidth - 1, label, panel);
            screen.put(1 + content - sizeWidth, y++, sizeWidth, size, panel);
        }
    }

    auto category = row.node is null ? row.parent : row.node;
    while (category.parent !is null && category.parent !is tree.root)
        category = category.parent;
    string description;
    switch (category.name)
    {
        case "Cached files": description = "Files and filesystem metadata kept in RAM to speed up access."; break;
        case "Process memory (anonymous)": description = "Process memory without a backing file, including stacks and heaps."; break;
        case "Kernel": description = "Memory used by the kernel for its own data and structures."; break;
        case "Compressed swap (zswap)": description = "Swapped pages compressed and kept in RAM."; break;
        case "In-memory files (tmpfs, shm)": description = "Temporary files and shared memory stored in RAM."; break;
        case "Free": description = "RAM currently unused."; break;
        case "Reserved at boot": description = "RAM reserved at boot and unavailable for normal allocations."; break;
        case "Unexplained": description = "RAM the snapshot could not account for."; break;
        default: break;
    }
    if (row.node !is null)
        final switch (row.node.role)
        {
            case Role.normal: break;
            case Role.remainder: description ~= " The snapshot could not attribute these bytes more precisely."; break;
            case Role.outside: description ~= " These bytes fall outside the named groups."; break;
            case Role.pruned: description ~= format!" The snapshot summed %s items under 1 MiB."(row.node.prunedCount); break;
        }
    else
        description ~= " Open this row to show more children.";

    auto descriptionLines = description.wrap(content).splitLines;
    size_t[] entries;
    foreach (i, amount; row.comp)
        if (amount > 0)
            entries ~= i;

    // Give breakdown entries priority while reserving one row to signal
    // whether the description continues.
    int breakdownRoom = max(0, bottom - y - (descriptionLines.length ? 1 : 0));
    if (entries.length && entries.length < breakdownRoom)
    {
        line("BREAKDOWN", panelTitle);
        --breakdownRoom;
    }
    auto shown = entries.length <= breakdownRoom ? entries.length : max(0, breakdownRoom - 1);
    foreach (i; entries[0 .. shown])
    {
        auto type = tree.types[i];
        screen.put(1, y, 1, type.hatched ? "░" : "■", Cell(' ', type.color, PANEL));
        auto size = humanSize(row.comp[i]);
        int sizeX = width - 2 - cast(int) size.length;
        screen.put(3, y, sizeX - 4, type.legend, panel);
        screen.put(sizeX, y++, cast(int) size.length, size, panel);
    }
    if (shown < entries.length && breakdownRoom > 0)
        line(format!"+%s more"(entries.length - shown), panelTitle);

    auto descriptionShown = min(descriptionLines.length, bottom - y);
    foreach (i, part; descriptionLines[0 .. descriptionShown])
        line(i + 1 == descriptionShown && descriptionShown < descriptionLines.length
            ? part ~ "…" : part);
}

int helpScrollLimit(int width, int height)
{

    return max(0, cast(int) helpLines(width).length - (height - 2));
}

private string[] helpLines(int width)
{
    immutable string[] paragraphs = [
        "↑↓ / j k / PgUp / PgDn / Home / End    Select a row",
        "Space    Expand or fold",
        "→ / l    Expand or select the first child",
        "Enter    Open the selected row as the view root",
        "← / h    Fold or select the parent",
        "Esc / Backspace / q    Return to the last root",
        "1–4    Select Type, Units, Processes or Files",
        "m    Cycle RAM, Swap and Not yet on disk",
        "a    Cycle accounting on Processes",
        "t    Toggle parent tree or program grouping on Processes",
        "Tab    Toggle panel       Ctrl-L    Redraw       q    Quit at the top",
        "? / F1    Open help",
        "",
        "Bars share the view root's scale. Grey marks the parent span in 256-colour mode.",
        "Colours show type composition. Hatching marks uncertain bytes.",
        "+N more hides children. Space, Enter or → shows more.",
        "Pruned rows sum small items omitted by the snapshot.",
        "Fair share divides shared memory among its users.",
        "Represented assigns each page wholly to one selected mapping process.",
        "Only theirs counts exclusive bytes.",
        "Everything they use counts mapped bytes, including shared bytes.",
    ];
    string[] lines;
    foreach (paragraph; paragraphs)
        lines ~= paragraph.length ? paragraph.wrap(width - 2).splitLines : [""];
    return lines;
}

private void drawHelp(ref CellBuffer screen, int offset)
{
    auto lines = helpLines(screen.width);
    screen.put(1, 0, screen.width - 2, "ncmu Help", title);
    foreach (y, line; lines[offset .. min(lines.length, offset + screen.height - 2)])
        screen.put(1, cast(int) y + 1, screen.width - 2, line);
    auto hint = lines.length > screen.height - 2
        ? "↑↓ PgUp PgDn Scroll   Other keys Close"
        : "Any key closes help";
    screen.put(1, screen.height - 1, screen.width - 2, hint, muted);
}
