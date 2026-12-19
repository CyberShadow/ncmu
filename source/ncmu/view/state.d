module ncmu.view.state;

import std.algorithm : clamp, endsWith, max, min, startsWith;
import std.string : lastIndexOf;
import ncmu.model.model : Accounting, Axis, Grouping, Model, Tree, TreeId;
import ncmu.view.layout : Fold, Marker, Measure, Row, byteMeasure, layout, moreSuffix, rssMeasure;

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
    private struct LayoutInputs
    {
        Tree tree;
        string rootKey;
        uint height;
        int nameWidth;
        Measure measure;
    }

    private LayoutInputs arranged;
    private Tree boundTree;
    private string[] roots;
    private Fold[string] folds;
    // A selected node must be visible. Only a missing paging row can fall
    // back to its parent. The pin is a visible descendant whose path never
    // crosses a fold. Refresh it on changed layout inputs, or move it up to
    // the row being folded. Cursor movement leaves it alone.
    private string pin;
    private string selection;
    private int index;

    int scroll;
    string message;

    this(string rootKey)
    {
        roots = [rootKey];
    }

    void bind(Tree tree)
    {
        if (tree is boundTree)
            return;
        boundTree = tree;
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
        arranged = LayoutInputs.init;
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
        auto viewRoot = root(tree);
        auto inputs = LayoutInputs(tree, viewRoot.key, height, nameWidth, measure);
        if (inputs != arranged)
        {
            pin = selectionNodeKey;
            if (pin == viewRoot.key)
                pin = null;
            arranged = inputs;
        }
        auto pinnedNode = pin.length ? tree.byKey[pin] : null;
        auto rows = layout(viewRoot, height, nameWidth, folds, pinnedNode, measure).rows;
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
                    return fold(node.key);
                if (parent.key == roots[$ - 1])
                    return back();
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
                    folds[parent.key] = Fold.open(cast(uint) limit);
                    selection = measure.children(parent)[first].key;
                    return true;
                }
                if (row.marker == Marker.leaf)
                {
                    message = "no children";
                    return false;
                }
                if (action == Navigate.toggle && row.marker == Marker.expanded)
                    return fold(node.key);
                if (action != Navigate.enter && row.marker == Marker.collapsed)
                {
                    folds[node.key] = Fold.open(4 * height);
                    return true;
                }
                roots ~= node.key;
                selection = null;
                index = scroll = 0;
                return true;
        }
        select(rows, clamp(target, 0, cast(int) rows.length - 1), height);
        return false;
    }

    private bool fold(string key)
    {
        folds[key] = Fold.folded;
        if (pin == key || pin.startsWith(key ~ '\x1f'))
            pin = key;
        return true;
    }

    private bool back()
    {
        if (roots.length == 1)
        {
            message = "already at the top";
            return false;
        }
        selection = roots[$ - 1];
        roots.length--;
        return true;
    }
}
