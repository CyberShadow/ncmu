module ncmu.view.state;

import std.algorithm : clamp, endsWith, max, min, startsWith;
import ncmu.model.model : Tree;
import ncmu.view.layout : Fold, Marker, Row, layout, moreSuffix;

enum Navigate { up, down, pageUp, pageDown, first, last, toggle, right, enter, left, back }

struct AxisState
{
    private struct LayoutInputs
    {
        string rootKey;
        uint height;
        int nameWidth;
    }

    private LayoutInputs arranged;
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

    Row[] arrange(Tree tree, uint height, int nameWidth)
    {
        auto viewRoot = root(tree);
        auto inputs = LayoutInputs(viewRoot.key, height, nameWidth);
        if (inputs != arranged)
        {
            pin = selectionNodeKey;
            if (pin == viewRoot.key)
                pin = null;
            arranged = inputs;
        }
        auto pinnedNode = pin.length ? tree.byKey[pin] : null;
        auto rows = layout(viewRoot, height, nameWidth, folds, pinnedNode).rows;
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
            assert(selection.endsWith(moreSuffix), "selected node is hidden: " ~ selection);
            auto parentKey = selectionNodeKey;
            select(rows, parentKey == viewRoot.key ? 0 : visible[parentKey], height);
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
                    selection = parent.children[first].key;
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
