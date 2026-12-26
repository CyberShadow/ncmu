module ncmu.model.json_reader;

import ae.utils.serialization.json : JsonParser;
import std.array : appender;
import std.conv : to;
import std.algorithm.searching : canFind;
import std.exception : enforce;
import std.utf : decode, validate, UTFException;

package enum Kind : ubyte { object, array, string, number, literal }

package struct Token
{
    string key;
    string text;
    uint next;
    Kind kind;
}

package struct JsonReader
{
    private JsonParser!() parser;
    private Appender tokens;
    private bool version3;
    private size_t skippedKeys;

    private enum maxTokens = 16_000_000;
    private enum maxSkippedKeys = 1_000_000;

    private alias Appender = typeof(appender!(Token[])());

    this(string input, bool version3 = false)
    {
        parser = JsonParser!()(input);
        this.version3 = version3;
        tokens = appender!(Token[])();
    }

    Token[] readDocument()
    {
        parser.skipWhitespace();
        requireSyntax(!parser.eof && parser.peek == '{', "$", "expected object");
        readValue(null, true, () => "$", 0);
        parser.skipWhitespace();
        requireSyntax(parser.eof, "$", "trailing data after JSON document");
        return tokens.data;
    }

    private void requireSyntax(bool condition, lazy string path, lazy string message)
    {
        enforce(condition, (version3 ? path : "model") ~ ": " ~ message);
    }

    private void expect(char value, lazy string path)
    {
        if (version3)
            requireSyntax(take(value), path, "expected '" ~ value ~ "'");
        else
            parser.expect(value);
    }

    private bool take(char value)
    {
        if (parser.eof || parser.peek != value)
            return false;
        parser.skip();
        return true;
    }

    private string readString(lazy string path)
    {
        try
        {
            auto start = parser.mark;
            parser.expect('"');
            auto result = parser.readWholeString();
            ubyte highBytes;
            foreach (ubyte c; parser.slice(start + 1, parser.mark - 1))
            {
                enforce(c >= ' ', "model: unescaped control character in JSON string");
                highBytes |= c;
            }
            if (highBytes >= 0x80)
                validate(result);
            return result;
        }
        catch (Exception error)
        {
            if (version3)
                throw new Exception(path ~ ": " ~ error.msg, error);
            throw error;
        }
    }

    private bool digit()
    {
        return !parser.eof && parser.peek >= '0' && parser.peek <= '9';
    }

    private void readDigits(lazy string path)
    {
        requireSyntax(digit(), path, "invalid JSON number");
        do
            parser.skip();
        while (digit());
    }

    private string readNumber(lazy string path)
    {
        auto start = parser.mark;
        take('-');
        if (take('0'))
            requireSyntax(!digit(), path, "leading zero in JSON number");
        else
            readDigits(path);
        if (take('.'))
            readDigits(path);
        if (take('e') || take('E'))
        {
            if (!take('+'))
                take('-');
            readDigits(path);
        }
        return parser.slice(start, parser.mark);
    }

    private void appendToken(Token token)
    {
        enforce(tokens.data.length < maxTokens, "Model exceeds 16 million JSON tokens");
        tokens.put(token);
    }

    private void readValue(string key, bool retain, scope string delegate() path, uint depth)
    {
        requireSyntax(depth < 128, path(), "JSON nesting exceeds 128 levels");
        immutable document = depth == 0;
        parser.skipWhitespace();
        auto index = tokens.data.length;
        if (retain)
            appendToken(Token(key));

        Kind kind;
        string text;
        requireSyntax(!parser.eof, path(), "expected JSON value");
        switch (parser.peek)
        {
            case '{':
                kind = Kind.object;
                parser.skip();
                parser.skipWhitespace();
                if (take('}'))
                    break;
                string[8] firstKeys = void;
                size_t keyCount;
                // Only open objects need their keys for duplicate detection.
                scope(exit) skippedKeys -= keyCount;
                bool[string] seen;
                while (true)
                {
                    parser.skipWhitespace();
                    auto field = readString(path());
                    string fieldPath() { return memberPath(path(), field); }
                    // Canonical wire spelling uniquely identifies each decoded key.
                    // Keep it in the token so read-time and loader diagnostics agree.
                    if (version3)
                        decodeWireText(field, fieldPath());
                    parser.skipWhitespace();
                    expect(':', fieldPath());
                    // Supporting data is scanned for valid JSON without retaining its values.
                    bool keepField = retain && (version3 || !document || field == "schema_version" ||
                        field == "captured_at" || field == "provenance" || field == "trees");
                    bool skipDiagnostics = version3 && document && field == "diagnostics";
                    if (skipDiagnostics)
                    {
                        parser.skipWhitespace();
                        requireSyntax(!parser.eof && parser.peek == '{', fieldPath(), "expected object");
                    }
                    if (!keepField)
                    {
                        enforce(skippedKeys < maxSkippedKeys,
                            "Model exceeds 1 million keys in open skipped JSON objects");
                        if (keyCount < firstKeys.length)
                        {
                            enforce(!firstKeys[0 .. keyCount].canFind(field),
                                version3 ? fieldPath() ~ ": duplicate JSON key" : "model: duplicate JSON key " ~ field);
                            firstKeys[keyCount] = field;
                        }
                        else
                        {
                            if (seen is null)
                                foreach (first; firstKeys)
                                    seen[first] = true;
                            enforce(field !in seen, version3 ? fieldPath() ~ ": duplicate JSON key" : "model: duplicate JSON key " ~ field);
                            seen[field] = true;
                        }
                        ++keyCount;
                        ++skippedKeys;
                    }
                    if (skipDiagnostics)
                    {
                        auto position = tokens.data.length;
                        readValue(field, false, &fieldPath, depth + 1);
                        appendToken(Token(field, null, cast(uint)(position + 1), Kind.object));
                    }
                    else
                        readValue(field, keepField, &fieldPath, depth + 1);
                    parser.skipWhitespace();
                    if (take('}'))
                        break;
                    expect(',', fieldPath());
                }
                break;
            case '[':
                kind = Kind.array;
                parser.skip();
                parser.skipWhitespace();
                if (take(']'))
                    break;
                size_t item;
                while (true)
                {
                    string itemPath() { return path() ~ "[" ~ item.to!string ~ "]"; }
                    readValue(null, retain, &itemPath, depth + 1);
                    parser.skipWhitespace();
                    if (take(']'))
                        break;
                    expect(',', itemPath());
                    ++item;
                }
                break;
            case '"':
                kind = Kind.string;
                text = readString(path());
                if (version3)
                    text = decodeWireText(text, path());
                break;
            case '-':
            case '0': .. case '9':
                kind = Kind.number;
                text = readNumber(path());
                break;
            case 't', 'f', 'n':
                kind = Kind.literal;
                auto literal = parser.peek == 't' ? "true" : parser.peek == 'f' ? "false" : "null";
                foreach (c; literal)
                    expect(c, path());
                text = literal;
                break;
            default:
                requireSyntax(false, path(), "invalid JSON value");
                break;
        }

        if (retain)
            tokens.data[index] = Token(key, text, tokens.data.length.to!uint, kind);
    }
}

unittest // Dense retained values cannot grow the token table beyond its limit.
{
    import std.array : replicate;
    import std.exception : collectExceptionMsg;

    auto reader = JsonReader(`{"values":[` ~ "0,".replicate(JsonReader.maxTokens) ~ "0]}", true);
    assert(reader.readDocument().collectExceptionMsg == "Model exceeds 16 million JSON tokens");
}

unittest // Finished objects release their allowance, even if another object follows.
{
    import std.exception : collectExceptionMsg;
    import std.format : formattedWrite;

    auto members = appender!string();
    foreach (key; 1 .. JsonReader.maxSkippedKeys / 2)
        members.formattedWrite!`"%s":0,`(key);
    auto object = "{" ~ members.data ~ `"last":0}`;
    auto reader = JsonReader(`{"diagnostics":{"values":[` ~ object ~ "," ~ object ~ "]}}", true);
    assert(reader.readDocument().length == 2);

    auto parent = object[0 .. $ - 1] ~ `,"nested":` ~ object ~ "}";
    auto nested = JsonReader(`{"diagnostics":` ~ parent ~ "}", true);
    assert(nested.readDocument().collectExceptionMsg ==
        "Model exceeds 1 million keys in open skipped JSON objects");
}

package T readInteger(T = long)(Token token, lazy string path, lazy string field)
{
    enforce(token.kind == Kind.number, path ~ ": invalid " ~ field);
    try
    {
        static if (is(T == ulong))
            if (token.text == "-0")
                return 0;
        return token.text.to!T;
    }
    catch (Exception error)
    {
        throw new Exception(path ~ ": invalid " ~ field, error);
    }
}

package string readText(Token token, lazy string path, string field)
{
    enforce(token.kind == Kind.string, path ~ ": invalid " ~ field);
    return token.text;
}

// The root token is followed by its fields. Each field's next index skips its subtree.
package struct ObjectFields
{
    const(Token)[] tokens;
    size_t index;

    this(const(Token)[] tokens, size_t index, lazy string path, string field)
    {
        enforce(tokens[index].kind == Kind.object, path ~ ": invalid " ~ field ~ " (expected object)");
        this.tokens = tokens;
        this.index = index;
    }

    size_t[fields.length] select(string[] fields)(lazy string path)
    {
        size_t[fields.length] selected;
        foreach (i; this)
        {
            bool known;
            static foreach (j, field; fields)
            {
                if (tokens[i].key == field)
                {
                    enforce(selected[j] == 0, path ~ ": duplicate JSON key " ~ field);
                    selected[j] = i;
                    known = true;
                }
            }
            if (!known)
            {
                validateExtra(tokens, i, path);
                foreach (previous; this)
                {
                    if (previous == i)
                        break;
                    enforce(tokens[previous].key != tokens[i].key,
                        path ~ ": duplicate JSON key " ~ tokens[i].key);
                }
            }
        }
        return selected;
    }

    int opApply(scope int delegate(size_t) visit)
    {
        for (auto i = index + 1; i < tokens[index].next; i = tokens[i].next)
        {
            if (auto result = visit(i))
                return result;
        }
        return 0;
    }
}

private void validateExtra(const(Token)[] tokens, size_t index, string path)
{
    if (tokens[index].kind == Kind.object)
    {
        bool[string] keys;
        foreach (i; ObjectFields(tokens, index, path, tokens[index].key))
        {
            auto key = tokens[i].key;
            enforce(key !in keys, path ~ ": duplicate JSON key " ~ key);
            keys[key] = true;
            validateExtra(tokens, i, path);
        }
    }
    else if (tokens[index].kind == Kind.array)
    {
        for (auto i = index + 1; i < tokens[index].next; i = tokens[i].next)
            validateExtra(tokens, i, path);
    }
}

private string decodeWireText(string text, lazy string path)
{
    size_t first;
    while (first < text.length && text[first] != '%')
        ++first;
    if (first == text.length)
        return text;

    auto decoded = appender!string();
    decoded.put(text[0 .. first]);
    auto escaped = appender!(bool[])();
    escaped.put(new bool[first]);
    enum hex = "0123456789ABCDEF";
    import std.algorithm.searching : countUntil;
    for (size_t i = first; i < text.length; ++i)
    {
        if (text[i] != '%')
        {
            decoded.put(text[i]);
            escaped.put(false);
            continue;
        }
        enforce(i + 2 < text.length, path ~ ": incomplete percent escape");
        auto high = hex.countUntil(text[i + 1]);
        auto low = hex.countUntil(text[i + 2]);
        enforce(high >= 0 && low >= 0, path ~ ": invalid percent escape");
        auto value = cast(ubyte)(16 * high + low);
        enforce(value == '%' || value >= 0x80, path ~ ": invalid percent escape");
        decoded.put(cast(char) value);
        escaped.put(value >= 0x80);
        i += 2;
    }
    for (size_t i = first; i < decoded.data.length; ++i)
    {
        if (!escaped.data[i])
            continue;
        size_t end = i;
        try
            decode(decoded.data, end);
        catch (UTFException)
            continue;
        throw new Exception(path ~ ": percent escape encodes valid UTF-8");
    }
    return decoded.data;
}

package string memberPath(string path, string key)
{
    import std.ascii : isAlpha, isAlphaNum;

    if (key.length && (isAlpha(key[0]) || key[0] == '_'))
    {
        size_t end = 1;
        while (end < key.length && (isAlphaNum(key[end]) || key[end] == '_'))
            ++end;
        if (end == key.length)
            return path ~ "." ~ key;
    }

    auto result = appender!string();
    result.put(path);
    result.put(`["`);
    enum hex = "0123456789ABCDEF";
    void putHex(ubyte value)
    {
        result.put(hex[value >> 4]);
        result.put(hex[value & 15]);
    }

    for (size_t i; i < key.length;)
    {
        auto begin = i;
        dchar value;
        try
            value = decode(key, i);
        catch (UTFException)
        {
            // Invalid UTF-8 bytes use a byte escape distinct from Unicode escapes.
            result.put(`\x`);
            putHex(cast(ubyte) key[begin]);
            i = begin + 1;
            continue;
        }
        if (value == '"' || value == '\\')
        {
            result.put('\\');
            result.put(cast(char) value);
        }
        else if (value < 0x20 || (value >= 0x7F && value <= 0x9F))
        {
            result.put(`\u00`);
            putHex(cast(ubyte) value);
        }
        else
            result.put(key[begin .. i]);
    }
    result.put(`"]`);
    return result.data;
}
