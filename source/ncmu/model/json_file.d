module ncmu.model.json_file;

import std.array : appender;
import std.exception : enforce;
import std.stdio : File;
import etc.c.zlib : inflate, inflateEnd, inflateInit2, z_stream, Z_BUF_ERROR,
    Z_NO_FLUSH, Z_OK, Z_STREAM_END;

private enum maxModelBytes = 256 * 1024 * 1024;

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
        auto produced = outputBuffer.length - stream.avail_out;
        enforce(produced <= maxModelBytes - output.data.length,
            "Decompressed model exceeds 256 MiB");
        output.put(outputBuffer[0 .. produced]);
        if (status == Z_STREAM_END)
            break;
    }
    enforce(stream.avail_in == 0 && file.rawRead(inputBuffer[0 .. 1]).length == 0,
        "Trailing data after gzip member");
    return cast(string) output.data;
}

unittest
{
    import std.exception : collectExceptionMsg;
    import std.file : remove, tempDir;
    import std.path : buildPath;
    import std.uuid : randomUUID;
    import std.zlib : Compress, HeaderFormat;

    auto path = buildPath(tempDir(), randomUUID().toString() ~ ".json.gz");
    scope(exit) remove(path);
    auto compressor = new Compress(HeaderFormat.gzip);
    {
        auto file = File(path, "wb");
        auto chunk = new ubyte[1024 * 1024];
        foreach (_; 0 .. maxModelBytes / chunk.length)
            file.rawWrite(compressor.compress(chunk));
        file.rawWrite(compressor.compress(chunk[0 .. 1]));
        file.rawWrite(compressor.flush());
    }
    assert(collectExceptionMsg(readGzip(path)) == "Decompressed model exceeds 256 MiB");
}
