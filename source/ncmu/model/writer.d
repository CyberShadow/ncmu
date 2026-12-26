module ncmu.model.writer;

import etc.c.zlib : deflate, deflateEnd, deflateInit2, z_stream, Z_DEFAULT_COMPRESSION,
    Z_DEFAULT_STRATEGY, Z_DEFLATED, Z_FINISH, Z_NO_FLUSH, Z_OK, Z_STREAM_END;
import std.algorithm : map, min;
import std.array : appender, array;
import std.conv : to;
import std.exception : enforce;
import std.json : JSONValue;
import std.stdio : File;
import std.utf : decode, UTFException;

import ncmu.model.model;

/// Write one gzip member and close the caller's file, reporting either failure.
void writeModel(const Model model, ref File file)
{
    scope (failure)
        if (file.isOpen)
            file.close();

    z_stream stream;
    enum gzipWindowBits = 15 + 16;
    enforce(deflateInit2(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, gzipWindowBits,
        8, Z_DEFAULT_STRATEGY) == Z_OK, "Could not initialize gzip writer");
    scope (exit) deflateEnd(&stream);

    ubyte[64 * 1024] buffer = void;
    int pump(int flush)
    {
        stream.next_out = buffer.ptr;
        stream.avail_out = buffer.length;
        auto status = deflate(&stream, flush);
        enforce(status == Z_OK || status == Z_STREAM_END, "Could not compress model");
        file.rawWrite(buffer[0 .. $ - stream.avail_out]);
        return status;
    }

    auto json = modelJson(model).toString();
    while (json.length)
    {
        auto chunk = min(json.length, uint.max);
        stream.next_in = cast(ubyte*) json.ptr;
        stream.avail_in = cast(uint) chunk;
        while (stream.avail_in)
            pump(Z_NO_FLUSH);
        json = json[chunk .. $];
    }
    while (pump(Z_FINISH) != Z_STREAM_END) {}
    file.close();
}

/// A decoded string in the wire spelling of the model format.
string encodeText(string text)
{
    auto encoded = appender!string();
    for (size_t i; i < text.length;)
    {
        auto start = i;
        auto byteValue = cast(ubyte) text[i];
        if (byteValue >= 0x80)
        {
            try
            {
                decode(text, i);
                encoded.put(text[start .. i]);
                continue;
            }
            catch (UTFException)
            {
                i = start;
            }
        }
        if (byteValue >= 0x80 || byteValue == '%')
        {
            enum hex = "0123456789ABCDEF";
            encoded.put('%');
            encoded.put(hex[byteValue >> 4]);
            encoded.put(hex[byteValue & 15]);
        }
        else
            encoded.put(text[i]);
        ++i;
    }
    return encoded.data;
}

private JSONValue textMap(const string[uint] values)
{
    JSONValue[string] fields;
    foreach (node, value; values)
        fields[node.to!string] = JSONValue(encodeText(value));
    return JSONValue(fields);
}

private JSONValue hierarchyJson(const ref Hierarchy h, HierarchyId id)
{
    auto parent = h.parents.map!(value => cast(long) value).array;
    parent[0] = -1;
    auto result = JSONValue([
        "id": JSONValue(id.to!string),
        "label": JSONValue(encodeText(h.label)),
        "key": JSONValue(encodeText(h.key)),
        "direct_label": JSONValue(encodeText(h.directLabel)),
        "parent": JSONValue(parent),
        "name": JSONValue(h.names.map!encodeText.array),
        "role": JSONValue(h.roles.map!(role => role == Role.ordinary
            ? JSONValue(null) : JSONValue(role.to!string)).array)
    ]);
    if (h.hasLeafMap)
        result["leaf"] = JSONValue(h.leaf);
    JSONValue[string] counts;
    foreach (node, count; h.prunedCounts)
        if (count)
            counts[node.to!string] = JSONValue(count);
    if (counts.length)
        result["count"] = JSONValue(counts);
    if (h.notes.length)
        result["notes"] = textMap(h.notes);
    if (h.kernel.length)
        result["kernel"] = textMap(h.kernel);
    if (h.hints.length)
    {
        JSONValue[string] hints;
        foreach (node, ids; h.hints)
            hints[node.to!string] = JSONValue(ids.map!(id => id.to!string).array);
        result["hints"] = JSONValue(hints);
    }
    return result;
}

private JSONValue modelJson(const Model model)
{
    JSONValue[] dimensions;
    foreach (i, ref dim; model.dimensions)
    {
        JSONValue[] hierarchies;
        foreach (id; dim.hierarchies)
            hierarchies ~= hierarchyJson(model.hierarchies[id], id);
        dimensions ~= JSONValue([
            "id": JSONValue((cast(DimensionId) i).to!string),
            "label": JSONValue(encodeText(dim.label)),
            "hierarchies": JSONValue(hierarchies)
        ]);
    }

    JSONValue[] blocks;
    foreach (ref block; model.blocks)
    {
        JSONValue[] factors;
        foreach (ref factor; block.factors)
        {
            auto value = JSONValue([
                "dimensions": JSONValue(factor.dimensions.map!(dim => dim.to!string).array),
                "columns": JSONValue(factor.dimensions.map!(dim => JSONValue(factor.columns[dim])).array),
                "fair": JSONValue(factor.fair),
                "represented": JSONValue(factor.represented)
            ]);
            if (factor.reduced.length)
                value["reduced"] = JSONValue(factor.reduced);
            factors ~= value;
        }
        blocks ~= JSONValue([
            "source": JSONValue(encodeText(block.source)),
            "totals": JSONValue(block.totals[]),
            "factors": JSONValue(factors)
        ]);
    }

    JSONValue[string] processes;
    foreach (pid, ref process; model.processes)
        processes[pid.to!string] = JSONValue([
            "program": JSONValue(encodeText(process.program)),
            "comm": JSONValue(encodeText(process.comm)),
            "ppid": JSONValue(process.ppid),
            "uid": process.hasUid ? JSONValue(process.uid) : JSONValue(null),
            "unit": JSONValue(encodeText(process.unit)),
            "rss_bytes": JSONValue(process.rssBytes),
            "swap_ref_bytes": JSONValue(process.swapRefBytes)
        ]);

    return JSONValue([
        "schema_version": JSONValue(3),
        "captured_at": JSONValue(encodeText(model.capturedAt)),
        "provenance": JSONValue(model.provenance.map!encodeText.array),
        "dimensions": JSONValue(dimensions),
        "blocks": JSONValue(blocks),
        "processes": JSONValue(processes)
    ]);
}
