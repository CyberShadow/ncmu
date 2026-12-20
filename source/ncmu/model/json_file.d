module ncmu.model.json_file;

import std.array : appender;
import std.conv : to;
import std.datetime.date : DateTime;
import std.exception : enforce;
import std.regex : ctRegex, matchFirst;
import std.stdio : File;
import etc.c.zlib : inflate, inflateEnd, inflateInit2, z_stream, Z_BUF_ERROR,
    Z_NO_FLUSH, Z_OK, Z_STREAM_END;

import ncmu.model.json_reader : Token, readText;

package string captureTimestamp(Token token, string path, string errorMessage)
{
    auto timestamp = readText(token, path, "timestamp");
    enum pattern = ctRegex!(`^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]+)?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$`);
    foreach (ubyte byteValue; timestamp)
        enforce(byteValue < 0x80, errorMessage);
    auto match = timestamp.matchFirst(pattern);
    enforce(!match.empty && match[0] == timestamp && match[1] != "0000",
        errorMessage);
    try
    {
        DateTime(match[1].to!int, match[2].to!int, match[3].to!int,
            match[4].to!int, match[5].to!int, match[6].to!int);
        enforce(match[6].to!int < 60, errorMessage);
    }
    catch (Exception error)
    {
        throw new Exception(errorMessage, error);
    }
    return timestamp;
}

package string readGzip(string path)
{
    auto file = File(path, "rb");
    z_stream stream;
    enum gzipWindowBits = 15 + 16;
    enforce(inflateInit2(&stream, gzipWindowBits) == Z_OK, "Could not initialize gzip inflater");
    scope (exit) inflateEnd(&stream);

    auto output = appender!(ubyte[])();
    ubyte[64 * 1024] inputBuffer = void;
    ubyte[128 * 1024] outputBuffer = void;
    for (;;)
    {
        if (stream.avail_in == 0)
        {
            auto input = file.rawRead(inputBuffer[]);
            stream.next_in = input.ptr;
            stream.avail_in = cast(uint) input.length;
        }
        stream.next_out = outputBuffer.ptr;
        stream.avail_out = outputBuffer.length;
        auto status = inflate(&stream, Z_NO_FLUSH);
        enforce(status != Z_BUF_ERROR, "Incomplete gzip stream");
        enforce(status == Z_OK || status == Z_STREAM_END, "Invalid gzip stream");
        output.put(outputBuffer[0 .. $ - stream.avail_out]);
        if (status == Z_STREAM_END)
            break;
    }
    enforce(stream.avail_in == 0 && file.rawRead(inputBuffer[0 .. 1]).length == 0,
        "Trailing data after gzip member");
    return cast(string) output.data;
}
