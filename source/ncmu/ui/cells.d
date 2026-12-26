module ncmu.ui.cells;

import core.stdc.stddef : wchar_t;
import deimos.ncurses : CCHARW_MAX;
import ncmu.model.model : displayText;
import ncmu.model.palette : BG, TEXT, Color;

import ncmu.ui.text : nextGlyph, safeText, unsafeGlyph;

/// Bound the input examined in a cell, including zero-width glyphs.
package enum bytesPerColumn = 64;

package string boundedText(string text, size_t end)
{
    if (end >= text.length)
        return text;
    import std.ascii : isHexDigit;
    import std.utf : decode, UTFException;

    auto start = end;
    while (start && end - start < 3 && (cast(ubyte) text[start] & 0xC0) == 0x80)
        --start;
    if (start != end)
    {
        auto next = start;
        try
        {
            decode(text, next);
            if (next > end)
                end = start;
        }
        catch (UTFException)
        {
            // These bytes are invalid and will be escaped individually.
        }
    }
    // Keep an already encoded byte whole too.
    if (end && text[end - 1] == '%' && end + 1 < text.length
        && isHexDigit(text[end]) && isHexDigit(text[end + 1]))
        --end;
    else if (end >= 2 && text[end - 2] == '%' && isHexDigit(text[end - 1])
        && isHexDigit(text[end]))
        end -= 2;
    return text[0 .. end];
}

unittest
{
    import std.array : replicate;

    auto invalid = "abc" ~ "\x80".replicate(5000);
    assert(boundedText(invalid, 3) == "abc");
    assert(boundedText(invalid, 64) == invalid[0 .. 64]);
    foreach (glyph; ["é", "漢", "😀"])
        foreach (end; 1 .. glyph.length)
            assert(boundedText("abc" ~ glyph ~ "def", 3 + end) == "abc");
    assert(boundedText("abc😀def", 7) == "abc😀");
    assert(boundedText("abc%FFdef", 4) == "abc");
    assert(boundedText("abc%FFdef", 5) == "abc");
    assert(boundedText("abc%zzdef", 4) == "abc%");
}

extern (C) private int wcwidth(wchar_t);

void initLocale()
{
    import core.stdc.locale : LC_CTYPE, setlocale;
    import std.algorithm : all;

    foreach (locale; ["", "C.UTF-8", "en_US.UTF-8"])
        if (setlocale(LC_CTYPE, locale.ptr) !is null && wcwidth('漢') == 2 &&
            "│├└─━✓↑↓←→▾▸▏▎▍▌▋▊▉░■…›·?"d.all!(ch => wcwidth(ch) == 1))
            return;
    throw new Exception("Cannot initialize a UTF-8 locale for the UI");
}

private int glyphColumns(dchar glyph, ref bool hasBase)
{
    auto columns = unsafeGlyph(glyph) ? -1 : wcwidth(glyph);
    if (columns == 0 && hasBase)
        return 0;
    hasBase = columns > 0;
    return hasBase ? columns : 1;
}

int displayWidth(string text)
{
    int columns;
    bool hasBase;
    while (text.length)
        columns += glyphColumns(nextGlyph(text), hasBase);
    return columns;
}

/// Bytes in the leading grapheme of non-empty text, with an escaped byte kept
/// together with what follows it.
private size_t clusterLength(string text)
{
    import std.ascii : isHexDigit;
    import std.uni : graphemeStride;
    import std.utf : UTFException;

    auto escaped = text.length >= 3 && text[0] == '%' &&
        isHexDigit(text[1]) && isHexDigit(text[2]);
    auto last = escaped ? 2 : 0;
    try
        return last + graphemeStride(text, last);
    catch (UTFException)
    {
        auto tail = text[last .. $];
        nextGlyph(tail);
        return text.length - tail.length;
    }
}

/// Longest fitting prefix, with escapes and grapheme clusters kept whole.
string displayPrefix(string text, int width)
{
    auto rest = boundedText(text, width * bytesPerColumn);
    auto input = rest;
    bool hasBase;
    while (rest.length)
    {
        auto length = clusterLength(rest);
        auto cluster = rest[0 .. length];
        while (cluster.length)
        {
            auto offset = length - cluster.length;
            auto glyph = nextGlyph(cluster);
            if (unsafeGlyph(glyph))
            {
                if (offset == 0)
                    width -= glyphColumns(glyph, hasBase);
                length = offset == 0 ? length - cluster.length : offset;
                break;
            }
            width -= glyphColumns(glyph, hasBase);
        }
        if (width < 0)
            break;
        rest = rest[length .. $];
    }
    return input[0 .. input.length - rest.length];
}

/// The width must hold the widest single character, two columns.
string[] wrapText(string text, int width)
{
    import std.string : split;

    assert(width >= 2);
    string[] lines;
    string line;
    int used;
    foreach (word; safeText(text).split)
    {
        auto columns = displayWidth(word);
        if (columns > width)
        {
            // A word wider than the line, such as a path, is broken into
            // pieces in one pass, each piece a slice of it.
            if (used)
                lines ~= line;
            used = 0;
            size_t start, end;
            void take(size_t length, int size)
            {
                if (used + size > width)
                {
                    lines ~= word[start .. end];
                    start = end;
                    used = 0;
                }
                used += size;
                end += length;
            }

            while (end < word.length)
            {
                auto cluster = word[end .. end + clusterLength(word[end .. $])];
                auto size = displayWidth(cluster);
                if (size <= width)
                    take(cluster.length, size);
                else
                {
                    // A grapheme wider than the line is broken between its characters.
                    bool hasBase;
                    while (cluster.length)
                    {
                        auto rest = cluster;
                        auto glyph = glyphColumns(nextGlyph(rest), hasBase);
                        take(cluster.length - rest.length, glyph);
                        cluster = rest;
                    }
                }
            }
            line = word[start .. $];
            continue;
        }
        if (used && used + 1 + columns > width)
        {
            lines ~= line;
            line = null;
            used = 0;
        }
        if (used)
        {
            line ~= ' ';
            ++used;
        }
        line ~= word;
        used += columns;
    }
    if (used)
        lines ~= line;
    return lines;
}

enum Attr : ubyte { normal, bold }

struct Cell
{
    dchar glyph = ' ';
    Color fg = TEXT;
    Color bg = BG;
    Attr attr;
    dchar[CCHARW_MAX - 1] marks = 0;
    // A zero glyph marks the second column of a wide character.
}

struct CellBuffer
{
    int width, height;
    Cell[] cells;

    this(int width, int height)
    {
        this.width = width;
        this.height = height;
        cells = new Cell[cast(size_t) width * height];
    }

    ref inout(Cell) at(int x, int y) inout
    {
        assert(x >= 0 && x < width && y >= 0 && y < height);
        return cells[cast(size_t) y * width + x];
    }

    void fill(int x, int y, int count, Cell cell)
    {
        assert(x >= 0 && count >= 0 && x + count <= width);
        foreach (column; x .. x + count)
            at(column, y) = cell;
    }

    int put(int x, int y, int count, string text, Cell style = Cell.init)
    {
        return putText(x, y, count, text, false, style);
    }

    int putDecoded(int x, int y, int count, string text, Cell style = Cell.init)
    {
        auto prefix = boundedText(text, count * bytesPerColumn);
        return putText(x, y, count, displayText(prefix), prefix.length != text.length, style);
    }

    void putJoinedDecoded(Range)(int x, int y, int count, Range pieces, string separator,
        Cell style = Cell.init)
    {
        import std.array : appender;
        auto prefix = appender!string();
        bool clipped, first = true;
        foreach (piece; pieces)
        {
            string[2] parts = [first ? "" : separator, piece];
            foreach (part; parts)
            {
                auto consumed = prefix.data.length;
                auto available = count * bytesPerColumn - consumed;
                auto kept = boundedText(part, available);
                prefix.put(kept);
                clipped = kept.length != part.length;
                if (clipped)
                    break;
            }
            if (clipped)
                break;
            first = false;
        }
        putText(x, y, count, displayText(prefix.data), clipped, style);
    }

    private int putText(int x, int y, int count, string text, bool clipped, Cell style)
    {
        assert(x >= 0 && count >= 0 && x + count <= width);
        int start = x;
        auto prefix = displayPrefix(text, count);
        clipped |= prefix.length != text.length;
        if (clipped && count)
            prefix = displayPrefix(prefix, count - 1);
        text = prefix;
        int last = x;
        size_t marks;
        bool hasBase;
        style.marks[] = 0;
        while (text.length)
        {
            auto ch = nextGlyph(text);
            auto columns = glyphColumns(ch, hasBase);
            if (columns == 0)
            {
                if (marks < style.marks.length)
                    at(last, y).marks[marks++] = ch;
                continue;
            }
            if (!hasBase)
                ch = '?';
            last = x;
            marks = 0;
            style.glyph = ch;
            at(x++, y) = style;
            if (columns == 2)
            {
                style.glyph = 0;
                at(x++, y) = style;
            }
        }
        if (clipped && count)
        {
            style.glyph = '…';
            at(x++, y) = style;
            style.glyph = ' ';
            fill(x, y, start + count - x, style);
            return count;
        }
        return x - start;
    }
}

unittest // Width bounds the work even when a name has a very long grapheme.
{
    import std.array : replicate;

    initLocale();
    auto screen = CellBuffer(12, 1);
    auto name = "e" ~ "\u0301".replicate(350_000) ~ "z";
    assert(boundedText(name, screen.width * bytesPerColumn).length <= screen.width * bytesPerColumn);
    assert(screen.putDecoded(0, 0, screen.width, name) == screen.width);
    assert(screen.at(0, 0).glyph == 'e' && screen.at(1, 0).glyph == '…');
    foreach (ordinary; ["cafe\u0301", "⾨\U0001f600", "x\xff%0A\n",
        "\U0001f3f3\ufe0f\u200d\U0001f308"])
    {
        auto expected = CellBuffer(12, 1);
        expected.put(0, 0, 12, displayText(ordinary));
        auto actual = CellBuffer(12, 1);
        actual.putDecoded(0, 0, 12, ordinary);
        assert(actual.cells == expected.cells);
    }
}


unittest // Precomposed and decomposed filenames keep their distinct encodings.
{
    initLocale();
    auto screen = CellBuffer(12, 3);
    assert(screen.put(0, 0, 12, "caf\u00e9.log") == 8);
    assert(screen.put(0, 1, 12, "cafe\u0301.log") == 8);
    assert(screen.put(0, 2, 12, "cafe?.log") == 9);
    assert(screen.at(3, 0).glyph == 'é' && screen.at(3, 0).marks[0] == 0);
    assert(screen.at(3, 1).glyph == 'e' && screen.at(3, 1).marks[0] == '\u0301');
    assert(screen.at(4, 1).glyph == '.' && screen.at(4, 2).glyph == '?');
}

unittest // A leading mark is replaced without modifying text from an earlier put.
{
    initLocale();
    auto screen = CellBuffer(8, 1);
    screen.put(0, 0, 1, "x");
    assert(screen.put(1, 0, 7, "\u0301a\xff\uFFFD\x00") == 5);
    assert(screen.at(0, 0).marks[0] == 0);
    assert(screen.at(1, 0).glyph == '?' && screen.at(2, 0).glyph == 'a');
    assert(screen.at(3, 0).glyph == '?' && screen.at(4, 0).glyph == '\uFFFD');
    assert(screen.at(5, 0).glyph == '?');
}

unittest // Surplus marks do not consume cells or start another cluster.
{
    initLocale();
    auto screen = CellBuffer(3, 1);
    assert(screen.put(0, 0, 3, "a\u0300\u0301\u0302\u0303\u0304b") == 2);
    assert(screen.at(0, 0).glyph == 'a');
    assert(screen.at(0, 0).marks[] == "\u0300\u0301\u0302\u0303"d);
    assert(screen.at(1, 0).glyph == 'b' && screen.at(1, 0).marks[0] == 0);
}

unittest // Truncation keeps or replaces a base and its marks together.
{
    initLocale();
    auto screen = CellBuffer(3, 3);
    screen.put(0, 0, 2, "e\u0301");
    assert(screen.at(0, 0).glyph == 'e' && screen.at(0, 0).marks[0] == '\u0301');
    screen.put(0, 1, 2, "e\u0301xy");
    assert(screen.at(0, 1).marks[0] == '\u0301' && screen.at(1, 1).glyph == '…');
    screen.put(0, 2, 3, "x漢\u0301y");
    assert(screen.at(1, 2).glyph == '…' && screen.at(1, 2).marks[0] == 0);
    assert(screen.at(2, 2).glyph == ' ');
}


unittest // A replacement is never a base for a combining mark.
{
    initLocale();
    auto screen = CellBuffer(5, 4);
    foreach (int y, input; ["\t\u0301b", "\xE2\u0301b", "\u0301\u0300b"])
    {
        assert(screen.put(0, y, screen.width, input) == 3);
        assert(screen.at(0, y).glyph == '?' && screen.at(0, y).marks[0] == 0);
        assert(screen.at(1, y).glyph == '?' && screen.at(1, y).marks[0] == 0);
        assert(screen.at(2, y).glyph == 'b');
    }
    assert(screen.put(0, 3, screen.width, "?\u0301b") == 2);
    assert(screen.at(0, 3).glyph == '?' && screen.at(0, 3).marks[0] == '\u0301');
}

unittest // Ellipsizing keeps escaped bytes and grapheme clusters whole.
{
    initLocale();
    auto screen = CellBuffer(5, 3);
    screen.put(0, 0, 4, "U%FF 界界");
    assert(screen.at(0, 0).glyph == 'U' && screen.at(1, 0).glyph == '…');
    screen.put(0, 1, 5, "U%FF 界界");
    assert(screen.at(1, 1).glyph == '%' && screen.at(3, 1).glyph == 'F');
    assert(screen.at(4, 1).glyph == '…');
    assert(displayPrefix("U%FF 界界", 3) == "U");
    assert(displayPrefix("🇬🇧!", displayWidth("🇬")) == "");
    assert(displayPrefix("e\u0301x", 1) == "e\u0301");
}

unittest // Hostile characters render as individual replacement cells.
{
    initLocale();
    foreach (hostile; ["\x1b", "\n", "\x7f", "\u009b", "\u202e", "\u2066",
            "\u200d", "\u200c", "\u2028", "\u2029"])
    {
        auto input = "a" ~ hostile ~ "z";
        assert(displayWidth(input) == 3, input);
        assert(displayPrefix(input, 1) == "a", input);
        assert(displayPrefix(input, 2) == "a" ~ hostile, input);
        auto screen = CellBuffer(3, 1);
        assert(screen.put(0, 0, 3, input) == 3, input);
        assert(screen.at(0, 0).glyph == 'a' && screen.at(1, 0).glyph == '?' &&
            screen.at(2, 0).glyph == 'z', input);
        foreach (cell; screen.cells)
            foreach (mark; cell.marks)
                assert(mark == 0, input);
    }
}

unittest // An overlong word wraps instead of losing its end.
{
    initLocale();
    assert(wrapText("at /a/very/long/path now", 8) == ["at", "/a/very/", "long/pat", "h now"]);
}

unittest // A grapheme wider than the line is broken, not dropped or looped over.
{
    import std.array : join, replace, replicate;

    initLocale();
    // Leading Hangul consonants join into one grapheme, two columns each.
    auto wide = "\u1100".replicate(9);
    assert(displayPrefix(wide, 8) == "");
    foreach (width; 2 .. 12)
    {
        auto lines = wrapText("a " ~ wide ~ " z", width);
        foreach (line; lines)
            assert(displayWidth(line) <= width, line);
        assert(lines.join.replace(" ", "") == "a" ~ wide ~ "z", lines.join("|"));
    }
    assert(wrapText(wide, 7) == ["\u1100".replicate(3), "\u1100".replicate(3),
        "\u1100".replicate(3)]);
}

unittest // Wrapping takes time linear in the length of the text.
{
    import core.time : ClockType, MonoTimeImpl, seconds;
    import std.array : join, replace, replicate;

    initLocale();
    alias CpuTime = MonoTimeImpl!(ClockType.threadCPUTime);
    // A plain word, one grapheme far wider than the line, and one far longer
    // than it. Rescanning the rest for every line takes minutes at this size.
    foreach (word; ["x".replicate(1 << 20), "\u1100".replicate(1 << 18),
            "a" ~ "\u0301".replicate(1 << 19)])
    {
        auto start = CpuTime.currTime;
        auto lines = wrapText("before " ~ word ~ " after", 60);
        assert(CpuTime.currTime - start < 10.seconds);
        assert(lines.join.replace(" ", "") == "before" ~ word ~ "after");
        foreach (line; lines)
            assert(displayWidth(line) <= 60);
    }
}
