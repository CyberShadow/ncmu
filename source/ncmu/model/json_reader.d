module ncmu.model.json_reader;

import ae.utils.serialization.json : JsonParser;
import std.array : appender;
import std.conv : to;
import std.algorithm.searching : canFind;
import std.exception : enforce;
import std.utf : validate;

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

    private alias Appender = typeof(appender!(Token[])());

    this(string input)
    {
        parser = JsonParser!()(input);
        tokens = appender!(Token[])();
    }

    Token[] readDocument()
    {
        parser.skipWhitespace();
        enforce(parser.peek == '{', "model: expected object");
        readValue(null, true, true);
        parser.skipWhitespace();
        enforce(parser.eof, "model: trailing data after JSON document");
        return tokens.data;
    }

    private bool take(char value)
    {
        if (parser.eof || parser.peek != value)
            return false;
        parser.skip();
        return true;
    }

    private string readString()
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

    private bool digit()
    {
        return !parser.eof && parser.peek >= '0' && parser.peek <= '9';
    }

    private void readDigits()
    {
        enforce(digit(), "model: invalid JSON number");
        do
            parser.skip();
        while (digit());
    }

    private string readNumber()
    {
        auto start = parser.mark;
        take('-');
        if (take('0'))
            enforce(!digit(), "model: leading zero in JSON number");
        else
            readDigits();
        if (take('.'))
            readDigits();
        if (take('e') || take('E'))
        {
            if (!take('+'))
                take('-');
            readDigits();
        }
        return parser.slice(start, parser.mark);
    }

    private void readValue(string key, bool retain, bool document = false)
    {
        parser.skipWhitespace();
        auto index = tokens.data.length;
        if (retain)
            tokens.put(Token(key));

        Kind kind;
        string text;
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
                bool[string] seen;
                while (true)
                {
                    parser.skipWhitespace();
                    auto field = readString();
                    parser.skipWhitespace();
                    parser.expect(':');
                    // Supporting data is scanned for valid JSON without retaining its values.
                    bool keepField = retain && (!document || field == "schema_version" ||
                        field == "captured_at" || field == "provenance" || field == "trees");
                    if (!keepField)
                    {
                        if (keyCount < firstKeys.length)
                        {
                            enforce(!firstKeys[0 .. keyCount].canFind(field),
                                "model: duplicate JSON key " ~ field);
                            firstKeys[keyCount++] = field;
                        }
                        else
                        {
                            if (seen is null)
                                foreach (first; firstKeys)
                                    seen[first] = true;
                            enforce(field !in seen, "model: duplicate JSON key " ~ field);
                            seen[field] = true;
                        }
                    }
                    readValue(field, keepField);
                    parser.skipWhitespace();
                    if (take('}'))
                        break;
                    parser.expect(',');
                }
                break;
            case '[':
                kind = Kind.array;
                parser.skip();
                parser.skipWhitespace();
                if (take(']'))
                    break;
                while (true)
                {
                    readValue(null, retain);
                    parser.skipWhitespace();
                    if (take(']'))
                        break;
                    parser.expect(',');
                }
                break;
            case '"':
                kind = Kind.string;
                text = readString();
                break;
            case '-':
            case '0': .. case '9':
                kind = Kind.number;
                text = readNumber();
                break;
            case 't', 'f', 'n':
                kind = Kind.literal;
                auto literal = parser.peek == 't' ? "true" : parser.peek == 'f' ? "false" : "null";
                foreach (c; literal)
                    parser.expect(c);
                text = literal;
                break;
            default:
                throw new Exception("model: invalid JSON value");
        }

        if (retain)
            tokens.data[index] = Token(key, text, tokens.data.length.to!uint, kind);
    }
}

package long readInteger(Token token, lazy string path, lazy string field)
{
    enforce(token.kind == Kind.number, path ~ ": invalid " ~ field);
    try
    {
        return token.text.to!long;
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
