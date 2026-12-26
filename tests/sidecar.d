/// The file that says which page references are behind the rows of a model, for
/// compare_models.py.
module sidecar;

import ncmu.collect.assemble : RowReferences;
import ncmu.model.writer : encodeText;
import std.json : JSONValue;
import std.stdio : File;

struct Sidecar
{
    private File file;

    /// `threshold` and `specialSwapEntries` are those of the model.
    void open(string path, long threshold, long specialSwapEntries)
    {
        file.open(path, "w");
        file.writeln(JSONValue(["threshold": threshold]).toString());
        file.writeln(JSONValue(["special": JSONValue(specialSwapEntries)]).toString());
    }

    void reference(ref const RowReferences row)
    {
        JSONValue[] path(const string[] names)
        {
            JSONValue[] result;
            foreach (name; names)
                result ~= JSONValue(encodeText(name));
            return result;
        }
        auto entry = JSONValue([
            "swap": JSONValue(row.swap),
            "type": JSONValue(path(row.type)),
            "unit": JSONValue(path(row.unit)),
            "process": JSONValue(path(row.process)),
            "file": JSONValue(path(row.file)),
            "state": JSONValue(row.state),
            "refs": JSONValue(row.refs),
        ]);
        if (row.huge)
        {
            entry["huge"] = JSONValue(true);
            entry["fair"] = JSONValue(row.bytes[0]);
            entry["represented"] = JSONValue(row.bytes[1]);
            entry["mapped"] = row.mapped.length ? JSONValue(path(row.mapped)) : JSONValue(null);
        }
        file.writeln(entry.toString());
    }

    void scanned(string type, long bytes)
    {
        file.writeln(JSONValue(["scanned": JSONValue(type), "bytes": JSONValue(bytes)])
            .toString());
    }
}
