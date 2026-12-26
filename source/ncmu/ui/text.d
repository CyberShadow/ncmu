module ncmu.ui.text;

import std.array : array;
import std.uni : unicode;

// Materialize the intervals at compile time. Accessing unicode.Cf et al.
// in the rendering loop constructs their inversion lists per glyph.
private immutable formatIntervals = (unicode.Cf | unicode.Zl | unicode.Zp).byInterval.array;

bool unsafeGlyph(dchar glyph) @nogc nothrow
{
    if (glyph <= 0x9f)
        return glyph < 0x20 || glyph >= 0x7f;

    foreach (interval; formatIntervals)
    {
        if (glyph < interval[0])
            return false;
        if (glyph < interval[1])
            return true;
    }
    return false;
}

dchar nextGlyph(ref string text) @nogc nothrow
{
    import std.typecons : Yes;
    import std.utf : decode, replacementDchar;

    size_t length;
    auto glyph = decode!(Yes.useReplacementDchar)(text, length);
    if (glyph == replacementDchar && text[0 .. length] != "\uFFFD")
    {
        // Resume at the next byte so a malformed lead cannot
        // consume the first byte of a valid character.
        text = text[1 .. $];
        return 0;
    }
    text = text[length .. $];
    return glyph;
}

/// Pass one complete, safe UTF-8 glyph at a time to the sink.
bool sanitize(Sink)(string text, scope Sink emit)
{
    while (text.length)
    {
        auto encoded = text;
        auto glyph = nextGlyph(text);
        if (!emit(unsafeGlyph(glyph) ? "?" : encoded[0 .. $ - text.length]))
            return false;
    }
    return true;
}

string safeText(string text)
{
    import std.array : appender;

    auto clean = appender!string();
    sanitize(text, (string bytes) {
        clean.put(bytes);
        return true;
    });
    return clean.data;
}

unittest
{
    import std.array : appender;
    import std.utf : UTFException, decodeFront;

    auto text = "a\xff\xe2\x82" ~ "b\xc0\xaf\xed\xa0\x80\xf4\x90\x80\x80" ~
        "\x00\x1b\x7f\u0085\u202e\u2028\u2029\ufffdé水😀";
    auto previous = appender!string();
    for (auto rest = text; rest.length;)
    {
        auto encoded = rest;
        dchar glyph;
        try
            glyph = rest.decodeFront;
        catch (UTFException)
        {
            rest = encoded[1 .. $];
            glyph = 0;
        }
        previous.put(unsafeGlyph(glyph) ? '?' : glyph);
    }
    assert(safeText(text) == previous.data);
}

unittest // Check the materialized intervals against Phobos across Unicode.
{
    auto format = unicode.Cf;
    auto line = unicode.Zl;
    auto paragraph = unicode.Zp;
    foreach (dchar glyph; 0 .. 0x110000)
        assert(unsafeGlyph(glyph) ==
            (glyph < 0x20 || (glyph >= 0x7f && glyph <= 0x9f) ||
             glyph in format || glyph in line || glyph in paragraph));
}
