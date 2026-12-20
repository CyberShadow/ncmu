module ncmu.view.bars;

import ncmu.model.model : TypeInfo;
import ncmu.model.palette : Color, MUTED, PARENT_SPAN, SELECTED_PARENT_SPAN, SELECTED_TRACK, TRACK;

struct BarCell
{
    dchar glyph;
    Color fg;
    Color bg;
}

struct BarRun
{
    int end;
    Color color;
    bool hatched;
}

long mapPosition(long position, int eighths, long scale)
{
    import core.int128 : Cent, add, mul, udiv;

    assert(position >= 0 && position <= scale && eighths >= 0);
    if (scale == 0)
        return 0;
    Cent offset = {lo: cast(ulong) position};
    Cent resolution = {lo: cast(ulong) eighths};
    Cent rounding = {lo: cast(ulong) (scale / 2)};
    Cent denominator = {lo: cast(ulong) scale};
    return cast(long) udiv(add(mul(offset, resolution), rounding), denominator).lo;
}

private void appendRun(ref BarRun[] runs, int end, Color color, bool hatched = false)
{
    if (runs.length == 0)
    {
        if (end > 0)
            runs ~= BarRun(end, color, hatched);
        return;
    }
    auto last = &runs[$ - 1];
    assert(end >= last.end);
    if (end == last.end)
        return;
    if (last.color == color && last.hatched == hatched)
        last.end = end;
    else
        runs ~= BarRun(end, color, hatched);
}

BarRun[] alignedRuns(int width, long scale, long start, long end, long parentStart,
    long parentEnd, const(long)[] comp, const(TypeInfo)[] types, bool unresolved)
{
    import std.algorithm : max, min;

    assert(width >= 0 && 0 <= parentStart && parentStart <= start &&
        start <= end && end <= parentEnd && parentEnd <= scale);
    assert(comp.length == types.length);
    int eighths = 8 * width;
    int mapped(long position)
    {
        return cast(int) mapPosition(position, eighths, scale);
    }

    BarRun[] runs;
    int left = mapped(start);
    int right = mapped(end);
    if (width > 0 && end > start && left == right)
    {
        size_t dominant;
        foreach (i, amount; comp)
            if (amount > comp[dominant])
                dominant = i;
        left = min(left, eighths - 1);
        right = left + 1;
        runs.appendRun(min(mapped(parentStart), left), TRACK);
        runs.appendRun(left, PARENT_SPAN);
        runs.appendRun(right, types[dominant].color, types[dominant].hatched || unresolved);
    }
    else
    {
        runs.appendRun(mapped(parentStart), TRACK);
        runs.appendRun(left, PARENT_SPAN);
        long position = start;
        foreach (i, amount; comp)
        {
            position += amount;
            runs.appendRun(mapped(position), types[i].color, types[i].hatched || unresolved);
        }
        assert(position == end);
    }
    runs.appendRun(max(right, mapped(parentEnd)), PARENT_SPAN);
    runs.appendRun(eighths, TRACK);
    return runs;
}

BarRun[] rssRuns(int width, long scale, long start, long end)
{
    import std.algorithm : min;

    assert(width >= 0);
    BarRun[] runs;
    int eighths = 8 * width;
    if (start < 0)
    {
        runs.appendRun(eighths, TRACK);
        return runs;
    }
    int left = cast(int) mapPosition(start, eighths, scale);
    int right = cast(int) mapPosition(end, eighths, scale);
    if (width > 0 && end > start && left == right)
    {
        left = min(left, eighths - 1);
        right = left + 1;
    }
    runs.appendRun(left, TRACK);
    runs.appendRun(right, MUTED);
    runs.appendRun(eighths, TRACK);
    return runs;
}

BarCell[] renderRuns(const(BarRun)[] runs, bool selected = false)
{
    import std.algorithm : any, min;

    if (runs.length == 0)
        return [];
    assert(runs[$ - 1].end % 8 == 0);
    auto cells = new BarCell[runs[$ - 1].end / 8];
    size_t index;
    size_t fallbackCell;
    Color fallbackColor;
    int fallbackCoverage;
    foreach (i, ref cell; cells)
    {
        int start = cast(int) i * 8;
        int end = start + 8;
        while (runs[index].end <= start)
            ++index;
        auto left = runs[index];
        if (left.end >= end)
        {
            cell = left.hatched ? BarCell('░', left.color, TRACK) : BarCell(' ', TRACK, left.color);
            continue;
        }

        size_t right = index + 1;
        int greatest;
        int position = left.end;
        for (size_t j = right; position < end; ++j)
        {
            int coverage = min(end, runs[j].end) - position;
            if (coverage > greatest)
            {
                greatest = coverage;
                right = j;
            }
            if (coverage > fallbackCoverage && isPainted(runs[j].color))
            {
                fallbackCoverage = coverage;
                fallbackCell = i;
                fallbackColor = runs[j].color;
            }
            position += coverage;
        }
        static immutable dstring blocks = "▏▎▍▌▋▊▉";
        cell = BarCell(blocks[left.end - start - 1], left.color, runs[right].color);
    }
    if (fallbackCoverage > 0 &&
        !cells.any!(cell => isPainted(cell.bg) || (cell.glyph != ' ' && isPainted(cell.fg))))
        cells[fallbackCell].bg = fallbackColor;
    if (selected)
        foreach (ref cell; cells)
        {
            if (cell.glyph != ' ' || !isPainted(cell.bg))
                cell.fg = selectedColor(cell.fg);
            cell.bg = selectedColor(cell.bg);
        }
    return cells;
}

private Color selectedColor(Color color)
{
    if (color == TRACK)
        return SELECTED_TRACK;
    if (color == PARENT_SPAN)
        return SELECTED_PARENT_SPAN;
    return color;
}

private bool isPainted(Color color)
{
    return color != TRACK && color != PARENT_SPAN;
}

unittest
{
    import ncmu.model.palette : typePalette;

    auto a = typePalette[0].color;
    auto b = typePalette[1].color;
    auto runs = alignedRuns(10, 1000, 125, 600, 0, 1000, [300L, 175L], typePalette[0 .. 2], false);
    assert(runs == [BarRun(10, PARENT_SPAN), BarRun(34, a), BarRun(48, b), BarRun(80, PARENT_SPAN)]);

    auto tint = BarCell(' ', TRACK, PARENT_SPAN);
    auto solidA = BarCell(' ', TRACK, a);
    assert(renderRuns(runs) == [
        tint, BarCell('▎', PARENT_SPAN, a), solidA, solidA,
        BarCell('▎', a, b), BarCell(' ', TRACK, b), tint, tint, tint, tint,
    ]);
}

unittest
{
    foreach (width; 0 .. 21)
    {
        int eighths = width * 8;
        assert(mapPosition(0, eighths, 113) == 0);
        assert(mapPosition(113, eighths, 113) == eighths);
        foreach (p; 1 .. 114)
            assert(mapPosition(p - 1, eighths, 113) <= mapPosition(p, eighths, 113));
    }
    assert(mapPosition(1, 8, 16) == 1); // Round a half eighth up.
    assert(mapPosition(0, 8, 0) == 0);
    enum long largeScale = 128L << 40;
    assert(mapPosition(largeScale / 2, 2000, largeScale) == 1000);
    assert(mapPosition(largeScale, 2000, largeScale) == 2000);
    assert(mapPosition(long.max, int.max, long.max) == int.max);
    assert(mapPosition(long.max / 2, int.max, long.max) == int.max / 2);
    assert(mapPosition(long.max / 2 + 1, int.max, long.max) == int.max / 2 + 1);
}

unittest
{
    import ncmu.model.palette : typePalette;

    auto types = typePalette[0 .. 2];
    auto color = types[1].color;
    assert(alignedRuns(1, 1000, 997, 1000, 0, 1000, [1L, 2L], types, false) ==
        [BarRun(7, PARENT_SPAN), BarRun(8, color)]);
    auto narrow = alignedRuns(1, 1000, 500, 503, 0, 1000, [1L, 2L], types, false);
    assert(narrow == [BarRun(4, PARENT_SPAN), BarRun(5, color), BarRun(8, PARENT_SPAN)]);
    assert(renderRuns(narrow) == [BarCell('▌', PARENT_SPAN, color)]);
    auto wide = alignedRuns(10, 1000, 550, 553, 0, 1000, [1L, 2L], types, false);
    assert(renderRuns(wide)[5] == BarCell('▌', PARENT_SPAN, color));
    auto alreadyVisible = alignedRuns(2, 16, 7, 16, 1, 16, [9L], [types[1]], false);
    assert(renderRuns(alreadyVisible) ==
        [BarCell('▏', TRACK, PARENT_SPAN), BarCell(' ', TRACK, color)]);
    assert(alignedRuns(1, 1000, 500, 500, 0, 1000, [0L, 0L], types, false) ==
        [BarRun(8, PARENT_SPAN)]);
}

unittest
{
    import ncmu.model.palette : typePalette;

    auto a = typePalette[0];
    auto b = typePalette[1];
    // The zero-length middle run disappears and the matching runs coalesce.
    assert(alignedRuns(1, 8, 0, 8, 0, 8, [3L, 0L, 5L], [a, b, a], false) ==
        [BarRun(8, a.color)]);
}

unittest
{
    import ncmu.model.palette : typePalette;

    auto plain = typePalette[0];
    auto hatched = typePalette[8];
    foreach (source; [false, true])
    {
        auto type = source ? plain : hatched;
        auto runs = alignedRuns(2, 16, 0, 12, 0, 16, [12L], [type], source);
        assert(renderRuns(runs) ==
            [BarCell('░', type.color, TRACK), BarCell('▌', type.color, PARENT_SPAN)]);
    }
}

unittest
{
    auto shortBar = rssRuns(4, 32, 8, 16);
    auto longBar = rssRuns(4, 32, 8, 24);
    assert(shortBar == [BarRun(8, TRACK), BarRun(16, MUTED), BarRun(32, TRACK)]);
    assert(longBar == [BarRun(8, TRACK), BarRun(24, MUTED), BarRun(32, TRACK)]);
    auto missing = rssRuns(4, 32, -1, -1);
    assert(missing == [BarRun(32, TRACK)]);
    assert(renderRuns(missing, true) ==
        [BarCell(' ', SELECTED_TRACK, SELECTED_TRACK), BarCell(' ', SELECTED_TRACK, SELECTED_TRACK),
         BarCell(' ', SELECTED_TRACK, SELECTED_TRACK), BarCell(' ', SELECTED_TRACK, SELECTED_TRACK)]);
    assert(renderRuns(rssRuns(1, 1000, 500, 503)) == [BarCell('▌', TRACK, MUTED)]);
    assert(rssRuns(40, long.max, 0, long.max) == [BarRun(320, MUTED)]);
}

unittest
{
    import ncmu.model.palette : typePalette;

    auto a = typePalette[0].color;
    auto b = typePalette[1].color;
    auto c = typePalette[2].color;
    assert(renderRuns([BarRun(2, a), BarRun(4, b), BarRun(8, c)]) == [BarCell('▎', a, c)]);
    assert(renderRuns([BarRun(2, a), BarRun(5, b), BarRun(8, c)]) == [BarCell('▎', a, b)]);
}
