/// Lines on standard error.
module ncmu.diagnostics;

import core.stdc.errno : EINTR, errno;
import core.stdc.stdio : snprintf;
import core.sys.posix.unistd : write, STDERR_FILENO;
import ncmu.ui.text : sanitize;
import std.algorithm : min;
import std.exception : errnoEnforce;

private bool writeDiagnostic(int fd, string message, bool inPlace, string prefix) @nogc nothrow
{
    char[512] buffer;
    size_t used;

    bool flush() @nogc nothrow
    {
        size_t offset;
        while (offset < used)
        {
            auto count = write(fd, buffer.ptr + offset, used - offset);
            if (count < 0 && errno == EINTR)
                continue;
            if (count < 0)
                return false;
            offset += count;
        }
        used = 0;
        return true;
    }

    bool append(string bytes) @nogc nothrow
    {
        if (bytes.length > buffer.length - used && !flush())
            return false;
        buffer[used .. used + bytes.length] = bytes;
        used += bytes.length;
        return true;
    }

    return (!inPlace || append("\r\x1b[K")) && sanitize(prefix, &append) &&
        sanitize(message, &append) && (inPlace || append("\n")) && flush();
}

void report(string message, bool inPlace = false)
{
    errnoEnforce(writeDiagnostic(STDERR_FILENO, message, inPlace, null),
        "Cannot write diagnostics");
}

/// For a message that must not change how the process ends: standard error
/// may be a terminal that has gone or a pipe that nobody reads.
void reportIfPossible(string message, string prefix = null) @nogc nothrow
{
    writeDiagnostic(STDERR_FILENO, message, false, prefix);
}

private enum errorDescriptionSize = 4096;

/// Format the original location and message while the Throwable is still live.
/// Drop leading path bytes to make room for the reason, bounded by the buffer.
private string describe(const Throwable error, char[] buffer) @nogc nothrow
{
    char[32] location;
    auto length = snprintf(location.ptr, location.length, "(%zu): ", error.line);
    auto remaining = buffer.length - length - 1; // Reserve space for the location and '@'.
    auto type = typeid(error).name;
    type = type[0 .. min(type.length, remaining)];
    remaining -= type.length;
    auto message = error.msg[0 .. min(error.msg.length, remaining)];
    auto fileLength = min(error.file.length, remaining - message.length);

    size_t used;
    foreach (part; [type, "@", error.file[$ - fileLength .. $], location[0 .. length], message])
    {
        buffer[used .. used + part.length] = part;
        used += part.length;
    }
    return cast(string) buffer[0 .. used];
}

/// A scan thread's druntime Error and message can be thread-local. Copy the
/// description before the thread returns, into storage reserved before scanning.
final class FailedCheck : Error
{
    private char[errorDescriptionSize] description;

    this() @nogc nothrow
    {
        super(null);
    }

    void copy(const Throwable error) @nogc nothrow
    {
        msg = describe(error, description);
    }
}

/// For use by the foreground immediately before exiting.
string describeError(Error error) @nogc nothrow
{
    if (auto check = cast(FailedCheck) error)
        return check.msg;
    static char[errorDescriptionSize] buffer;
    return describe(error, buffer);
}

unittest
{
    import ncmu.ui.text : safeText;
    import std.array : replicate;
    import std.stdio : File;

    // The first glyph after the ASCII prefix cannot fit at the buffer's end.
    auto chunk = "a".replicate(511) ~ "水\xff\u2028\x1b\ufffd";
    auto message = chunk.replicate(600);
    auto file = File.tmpfile();
    assert(writeDiagnostic(file.fileno, message, true, null));
    assert(writeDiagnostic(file.fileno, message, false, "ncmu: "));
    auto clean = safeText(message);
    auto expected = "\r\x1b[K" ~ clean ~ "ncmu: " ~ clean ~ "\n";
    file.seek(0);
    auto bytes = new char[expected.length + 1];
    assert(file.rawRead(bytes) == expected);
    assert(!writeDiagnostic(-1, message, false, null));
}

unittest
{
    import std.algorithm : endsWith, startsWith;
    import std.array : replicate;

    auto path = "a".replicate(errorDescriptionSize) ~ "/scan.d";
    auto error = new Error("the check failed", path, 123);
    auto check = new FailedCheck;
    check.copy(error);
    auto description = describeError(check);
    assert(description == describeError(error));
    assert(description.length == errorDescriptionSize);
    assert(description.startsWith("object.Error@"));
    assert(description.endsWith("/scan.d(123): the check failed"));
}
