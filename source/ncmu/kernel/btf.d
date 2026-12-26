/// Struct layouts from the kernel's BPF Type Format data.
module ncmu.kernel.btf;

import ncmu.kernel.data : KernelDataException, word;
import std.algorithm : canFind, splitter;
import std.conv : text;
import std.exception : enforce;
import std.string : representation;
import std.typecons : Nullable;

/// Where a member is in its struct, in bytes.
struct Field
{
    uint offset, size;
}

private enum Kind : uint
{
    int_ = 1, pointer, array, struct_, union_, enum_, forward, typedef_, volatile_,
    const_, restrict, func, funcProto, var, dataSection, float_, declTag, typeTag, enum64
}

private enum headerBytes = 24, typeBytes = 12, memberBytes = 12;
private enum maxDepth = 32;
// Real module BTF has a handful; this bounds the work on a corrupt one.
private enum maxDefinitions = 64;

/// Base BTF, or split BTF of a module on top of its base. The data is kept,
/// not copied.
final class Btf
{
    private const Btf base;
    private const(ubyte)[] types, strings;
    private uint[] records; // where each type starts in `types`
    private uint firstId = 1, firstString;

    this(const(ubyte)[] data, const Btf base = null)
    {
        this.base = base;
        if (base)
        {
            firstId = base.firstId + cast(uint) base.records.length;
            firstString = base.firstString + cast(uint) base.strings.length;
        }
        enforce!KernelDataException(data.length >= headerBytes, "BTF: short header");
        enforce!KernelDataException(word!ushort(data, 0) == 0xeb9f && data[2] == 1,
            "BTF: unsupported magic or version");
        auto headerLength = word!uint(data, 4);
        enforce!KernelDataException(headerLength >= headerBytes && headerLength <= data.length,
            "BTF: bad header length");
        auto rest = data[headerLength .. $];
        const(ubyte)[] section(size_t at)
        {
            ulong offset = word!uint(data, at), length = word!uint(data, at + 4);
            enforce!KernelDataException(offset + length <= rest.length,
                "BTF: section passes the end of the data");
            return rest[cast(size_t) offset .. cast(size_t)(offset + length)];
        }
        types = section(8);
        strings = section(16);
        enforce!KernelDataException(!strings.length || strings[$ - 1] == 0,
            "BTF: unterminated string section");
        indexTypes();
    }

    private void indexTypes()
    {
        for (size_t at; at < types.length;)
        {
            enforce!KernelDataException(types.length - at >= typeBytes, "BTF: short type");
            auto info = word!uint(types, at + 4);
            auto length = typeBytes + extraBytes(info >> 24 & 0x7f, info & 0xffffff);
            enforce!KernelDataException(length <= types.length - at, "BTF: short type");
            records ~= cast(uint) at;
            at += length;
        }
    }

    private static size_t extraBytes(uint kind, size_t count)
    {
        switch (kind) with (Kind)
        {
            case int_, var, declTag: return 4;
            case array: return 12;
            case struct_, union_: return count * memberBytes;
            case dataSection, enum64: return count * 12;
            case enum_, funcProto: return count * 8;
            case pointer, forward, typedef_, volatile_, const_, restrict, func, float_, typeTag:
                return 0;
            default: throw new KernelDataException(text("BTF: unsupported kind ", kind));
        }
    }

    private static struct Type
    {
        uint kind, count, name, sizeOrType;
        bool flag;
        const(ubyte)[] extra;
    }

    private Type type(uint id) const
    {
        if (id < firstId)
        {
            enforce!KernelDataException(id && base, "BTF: reference to void");
            return base.type(id);
        }
        enforce!KernelDataException(id - firstId < records.length, "BTF: type id out of range");
        auto record = types[records[id - firstId] .. $];
        auto info = word!uint(record, 4);
        Type result = {
            kind: info >> 24 & 0x7f, count: info & 0xffffff, flag: info >> 31 != 0,
            name: word!uint(record, 0), sizeOrType: word!uint(record, 8)
        };
        result.extra = record[typeBytes .. typeBytes + extraBytes(result.kind, result.count)];
        return result;
    }

    private bool nameIs(uint offset, const(char)[] wanted) const
    {
        if (offset < firstString)
            return base.nameIs(offset, wanted);
        enforce!KernelDataException(offset - firstString < strings.length,
            "BTF: string offset out of range");
        auto tail = strings[offset - firstString .. $];
        return tail.length > wanted.length && tail[0 .. wanted.length] == wanted.representation
            && tail[wanted.length] == 0;
    }

    /// The ids of the structs of this name. A module's BTF can repeat types,
    /// its base's too: callers require what they ask to be the same in all.
    private uint[] definitions(string name) const
    {
        uint[] found;
        void search(const Btf btf)
        {
            if (btf.base)
                search(btf.base);
            foreach (i; 0 .. btf.records.length)
            {
                auto id = btf.firstId + cast(uint) i;
                auto candidate = btf.type(id);
                if (candidate.kind != Kind.struct_ || !btf.nameIs(candidate.name, name))
                    continue;
                enforce!KernelDataException(found.length < maxDefinitions,
                    "BTF: too many definitions of struct " ~ name);
                found ~= id;
            }
        }
        search(this);
        return found;
    }

    Nullable!uint structSize(string name) const
    {
        Nullable!uint result;
        foreach (id; definitions(name))
        {
            auto size = type(id).sizeOrType;
            enforce!KernelDataException(result.isNull || result.get == size,
                "BTF: definitions differ in size of struct " ~ name);
            result = size;
        }
        return result;
    }

    /// The first of the dot-separated member paths that the struct has. Null if
    /// there is no such struct or it has none of them.
    Nullable!Field field(string name, scope const string[] paths...) const
    {
        Nullable!Field result;
        foreach (i, id; definitions(name))
        {
            auto found = fieldOf(id, name, paths);
            enforce!KernelDataException(!i || found == result,
                text("BTF: definitions of struct ", name, " differ in ", paths));
            result = found;
        }
        return result;
    }

    private Nullable!Field fieldOf(uint root, string name, scope const string[] paths) const
    {
        auto rootSize = type(root).sizeOrType;
        foreach (path; paths)
        {
            uint id;
            ulong bits;
            if (!walkPath(root, path, id, bits))
                continue;
            auto offset = bits / 8;
            auto size = sizeOf(id, 0);
            enforce!KernelDataException(offset + size <= rootSize,
                text("BTF: ", name, ".", path, " is outside the struct"));
            return Nullable!Field(Field(cast(uint) offset, cast(uint) size));
        }
        return Nullable!Field.init;
    }

    /// The type of the member at the dot-separated `path` of the struct `root`,
    /// and its offset in bits. Returns false if it has none.
    private bool walkPath(uint root, string path, out uint id, out ulong bits) const
    {
        id = root;
        foreach (part; path.splitter('.'))
        {
            Lookup lookup = { name: part };
            if (!member(resolve(id), lookup, 0))
                return false;
            id = lookup.type;
            bits += lookup.bits;
        }
        return true;
    }

    /// Whether the member at `path` of the struct `name` is a struct named
    /// `wanted`, in every definition of `name`, of which there is at least one.
    bool isStruct(string name, string path, string wanted) const
    {
        auto found = definitions(name);
        foreach (root; found)
        {
            uint id;
            ulong bits;
            if (!walkPath(root, path, id, bits))
                return false;
            auto target = type(resolve(id));
            if (target.kind != Kind.struct_ || !nameIs(target.name, wanted))
                return false;
        }
        return found.length > 0;
    }

    /// The type behind typedefs and qualifiers.
    private uint resolve(uint id) const
    {
        foreach (depth; 0 .. maxDepth)
        {
            auto current = type(id);
            switch (current.kind) with (Kind)
            {
                case typedef_, volatile_, const_, restrict, typeTag:
                    id = current.sizeOrType;
                    break;
                default:
                    return id;
            }
        }
        throw new KernelDataException("BTF: typedef chain too long or cyclic");
    }

    private static struct Lookup
    {
        const(char)[] name;
        uint type;
        ulong bits;
        uint[] active;       // aggregates being searched
        bool[uint] searched; // aggregates known not to have the member
    }

    /// Search an aggregate and the anonymous ones inside it.
    private bool member(uint id, ref Lookup lookup, ulong start) const
    {
        auto aggregate = type(id);
        if (aggregate.kind != Kind.struct_ && aggregate.kind != Kind.union_)
            return false;
        enforce!KernelDataException(lookup.active.length < maxDepth, "BTF: nesting too deep");
        lookup.active ~= id;
        scope(exit) lookup.active = lookup.active[0 .. $ - 1];
        foreach (i; 0 .. aggregate.count)
        {
            auto entry = aggregate.extra[i * memberBytes .. (i + 1) * memberBytes];
            auto label = word!uint(entry, 0);
            auto target = word!uint(entry, 4);
            auto position = word!uint(entry, 8);
            // With the kind flag, the top byte is the size of a bitfield.
            auto bits = start + (aggregate.flag ? position & 0xffffff : position);
            if (nameIs(label, ""))
            {
                auto nested = resolve(target);
                enforce!KernelDataException(!lookup.active.canFind(nested),
                    "BTF: cyclic anonymous aggregate");
                if (nested in lookup.searched)
                    continue;
                if (member(nested, lookup, bits))
                    return true;
                lookup.searched[nested] = true;
            }
            else if (nameIs(label, lookup.name))
            {
                enforce!KernelDataException(bits % 8 == 0
                    && !(aggregate.flag ? position >> 24 != 0 : isIntBitfield(target)),
                    text("BTF: member ", lookup.name, " is a bitfield"));
                lookup.type = target;
                lookup.bits = bits;
                return true;
            }
        }
        return false;
    }

    /// The older encoding of a bitfield: an int narrower than its size, or
    /// shifted.
    private bool isIntBitfield(uint id) const
    {
        auto target = type(resolve(id));
        if (target.kind != Kind.int_)
            return false;
        auto encoding = word!uint(target.extra, 0);
        return (encoding >> 16 & 0xff) != 0 || (encoding & 0xff) != 8UL * target.sizeOrType;
    }

    private ulong sizeOf(uint id, uint depth) const
    {
        auto target = type(resolve(id));
        switch (target.kind) with (Kind)
        {
            case int_, struct_, union_, enum_, float_, enum64:
                return target.sizeOrType;
            case pointer:
                return 8;
            case array:
                enforce!KernelDataException(depth < maxDepth, "BTF: array nesting too deep");
                auto element = sizeOf(word!uint(target.extra, 0), depth + 1);
                auto count = word!uint(target.extra, 8);
                enforce!KernelDataException(!count || element <= uint.max / count,
                    "BTF: array too large");
                return element * count;
            default:
                throw new KernelDataException("BTF: member of a type without a size");
        }
    }
}
