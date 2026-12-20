module ncmu.ui.cells;

import core.stdc.stddef : wchar_t;
import deimos.ncurses : CCHARW_MAX;
import ncmu.model.palette : BG, TEXT, Color;

extern (C) private int wcwidth(wchar_t);

void initLocale()
{
    import core.stdc.locale : LC_CTYPE, setlocale;
    import std.algorithm : all;

    foreach (locale; ["", "C.UTF-8", "en_US.UTF-8"])
        if (setlocale(LC_CTYPE, locale.ptr) !is null && wcwidth('漢') == 2 &&
            "│├└─↑↓←→▾▸▏▎▍▌▋▊▉░■…›·?"d.all!(ch => wcwidth(ch) == 1))
            return;
    throw new Exception("Cannot initialize a UTF-8 locale for the UI");
}

private dchar nextGlyph(ref string text)
{
    import std.utf : UTFException, decodeFront;

    auto encoded = text;
    try
        return text.decodeFront;
    catch (UTFException)
    {
        // Resume at the next byte so a malformed lead cannot
        // consume the first byte of a valid character.
        text = encoded[1 .. $];
        return 0;
    }
}

private int glyphColumns(dchar glyph, ref bool hasBase)
{
    auto columns = wcwidth(glyph);
    if (columns == 0 && glyph != 0 && hasBase)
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

/// Longest fitting prefix, with escapes and grapheme clusters kept whole.
string displayPrefix(string text, int width)
{
    import std.ascii : isHexDigit;
    import std.uni : graphemeStride;
    import std.utf : UTFException;

    auto rest = text;
    bool hasBase;
    while (rest.length)
    {
        size_t length;
        auto escaped = rest.length >= 3 && rest[0] == '%' &&
            isHexDigit(rest[1]) && isHexDigit(rest[2]);
        auto last = escaped ? 2 : 0;
        try
            length = last + graphemeStride(rest, last);
        catch (UTFException)
        {
            auto tail = rest[last .. $];
            nextGlyph(tail);
            length = rest.length - tail.length;
        }
        auto cluster = rest[0 .. length];
        while (cluster.length)
            width -= glyphColumns(nextGlyph(cluster), hasBase);
        if (width < 0)
            break;
        rest = rest[length .. $];
    }
    return text[0 .. text.length - rest.length];
}

string[] wrapText(string text, int width)
{
    import std.string : split;

    string[] lines;
    string line;
    int used;
    foreach (word; text.split)
    {
        auto columns = displayWidth(word);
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
        assert(x >= 0 && count >= 0 && x + count <= width);
        int start = x;
        auto prefix = displayPrefix(text, count);
        bool clipped = prefix.length != text.length;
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
