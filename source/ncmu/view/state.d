module ncmu.view.state;

import std.algorithm : clamp, endsWith, max, min;
import std.string : lastIndexOf;
import ncmu.model.model : Accounting, Axis, Grouping, Model, Tree, TreeId;
import ncmu.view.layout : Expansion, Marker, Measure, Row, autoExpand, byteMeasure, flatten, moreSuffix, rssMeasure;

enum Navigate { up, down, pageUp, pageDown, first, last, toggle, right, enter, left, back }

immutable string[Accounting.max + 1] accountingLabels = [
    "fair share", "represented", "only theirs", "everything they use",
];
immutable string[Grouping.max + 1] groupingLabels = ["parent tree", "program grouping"];

struct ViewState
{
    Axis axis;
    Grouping grouping;
    Accounting accounting;
    private size_t perspective;
    private AxisState[Axis.max + 1] axes;

    ref AxisState current() return
    {
        return axes[axis];
    }

    TreeId id(Model model) const
    {
        auto name = model.perspectives[perspective];
        if (axis != Axis.processes)
            return TreeId(name, axis);
        return TreeId(name, axis, grouping, accounting);
    }

    static Tree* accountingTree(Model model, TreeId id)
    {
        bool rss = id.accounting == Accounting.rss;
        if (rss)
            id.accounting = Accounting.fair;
        auto tree = id in model.trees;
        return rss && (tree is null || !(*tree).hasRss) ? null : tree;
    }

    Tree tree(Model model) const
    {
        return *accountingTree(model, id(model));
    }

    Measure measure() const
    {
        return axis == Axis.processes && accounting == Accounting.rss ? rssMeasure : byteMeasure;
    }

    void nextPerspective(Model model)
    {
        perspective = (perspective + 1) % model.perspectives.length;
        keepAvailableAccounting(model);
    }

    void toggleGrouping(Model model)
    {
        grouping = grouping == Grouping.parentTree ? Grouping.program : Grouping.parentTree;
        keepAvailableAccounting(model);
    }

    void nextAccounting(Model model)
    {
        do
            accounting = cast(Accounting)((accounting + 1) % (Accounting.max + 1));
        while (accountingTree(model, id(model)) is null);
    }

    private void keepAvailableAccounting(Model model)
    {
        if (accountingTree(model, TreeId(model.perspectives[perspective],
            Axis.processes, grouping, accounting)) is null)
            accounting = Accounting.fair;
    }
}

struct AxisState
{
    private struct ExpansionKey
    {
        Tree tree;
        Measure measure;
        string rootKey;
    }

    private Tree boundTree;
    private Measure boundMeasure;
    private string[] roots;
    private Expansion[ExpansionKey] expansions;
    private bool revealSelection;
    private string selection;
    private int index;

    int scroll;
    string message;

    this(string rootKey)
    {
        roots = [rootKey];
    }

    void bind(Tree tree, Measure measure = byteMeasure)
    {
        if (tree is boundTree && measure == boundMeasure)
            return;
        if (!roots.length)
            roots = [tree.root.key];
        else
        {
            size_t length = 1;
            foreach (key; roots[1 .. $])
            {
                auto surviving = deepestKey(tree, key);
                if (surviving != roots[length - 1])
                    roots[length++] = surviving;
            }
            roots.length = length;
            auto nodeKey = selectionNodeKey;
            auto surviving = deepestKey(tree, nodeKey);
            if (surviving != nodeKey || !selection.endsWith(moreSuffix))
                selection = surviving == roots[$ - 1] ? null : surviving;
        }
        boundTree = tree;
        boundMeasure = measure;
        revealSelection = true;
        message = null;
    }

    private static string deepestKey(Tree tree, string key)
    {
        while (key !in tree.byKey)
            key = key[0 .. key.lastIndexOf('\x1f')];
        return key;
    }

    auto root(Tree tree) const
    {
        return tree.byKey[roots[$ - 1]];
    }

    int selected() const
    {
        return index;
    }

    private string selectionNodeKey() const
    {
        return selection.endsWith(moreSuffix)
            ? selection[0 .. $ - moreSuffix.length] : selection;
    }

    Row[] arrange(Tree tree, uint height, int nameWidth, Measure measure = byteMeasure)
    {
        bind(tree, measure);
        auto viewRoot = root(tree);
        auto key = expansionKey;
        auto expansion = key in expansions;
        auto nodeKey = selectionNodeKey;
        auto pin = nodeKey.length && nodeKey != viewRoot.key ? tree.byKey[nodeKey] : null;
        if (expansion is null)
        {
            expansions[key] = autoExpand(viewRoot, height, nameWidth, pin, measure);
            expansion = key in expansions;
        }
        // A carried selection can be behind a fold or outside a saved page.
        // Reveal only its path, retaining every unrelated expansion and page.
        else if (revealSelection && pin !is null)
            expansion.reveal(viewRoot, pin, measure);
        revealSelection = false;
        auto rows = flatten(viewRoot, *expansion, measure).rows;
        if (!rows.length)
            return rows;

        int[string] visible;
        foreach (i, ref row; rows)
            visible[row.key] = cast(int) i;
        if (auto match = selection in visible)
            select(rows, *match, height);
        else if (!selection.length)
            select(rows, 0, height);
        else
        {
            if (!selection.endsWith(moreSuffix))
                assert(0, "selected node is hidden: " ~ selection);
            auto parentKey = selectionNodeKey;
            if (parentKey == viewRoot.key)
                select(rows, 0, height);
            else if (auto parent = parentKey in visible)
                select(rows, *parent, height);
            else
                assert(0, "selected paging row's parent is hidden: " ~ parentKey);
        }
        return rows;
    }

    private ExpansionKey expansionKey()
    {
        return ExpansionKey(boundTree, boundMeasure, roots[$ - 1]);
    }

    bool atTop() const
    {
        return roots.length <= 1;
    }

    private void select(const(Row)[] rows, int position, uint height)
    {
        index = position;
        selection = rows[index].key;
        scroll = clamp(scroll, max(0, index - cast(int) height + 1), index);
        scroll = min(scroll, max(0, cast(int) rows.length - cast(int) height));
    }

    // True when the next navigation action needs freshly arranged rows.
    bool navigate(Navigate action, Row[] rows, uint height, Measure measure = byteMeasure)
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
                    expansions[expansionKey].fold(node.key);
                    return true;
                }
                if (parent.key == roots[$ - 1])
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
                    expansions[expansionKey].showPrefix(parent, limit, measure);
                    selection = measure.children(parent)[first].key;
                    return true;
                }
                if (row.marker == Marker.leaf)
                {
                    message = "no children";
                    return false;
                }
                if (action != Navigate.enter)
                {
                    if (row.marker == Marker.collapsed)
                    {
                        expansions[expansionKey].showPrefix(node, 4 * height, measure);
                        return true;
                    }
                    if (action == Navigate.toggle)
                    {
                        expansions[expansionKey].fold(node.key);
                        return true;
                    }
                    ++target;
                    break;
                }
                roots ~= node.key;
                selection = null;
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
        return true;
    }
}
