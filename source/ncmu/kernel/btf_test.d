module ncmu.kernel.btf_test;

version (unittest):
import ncmu.kernel.btf;
import ncmu.kernel.data : KernelDataException;
import std.bitmanip : nativeToLittleEndian;
import std.exception : assertThrown;
import std.random : Mt19937, uniform;
import std.typecons : tuple;

package enum Kind : uint
{
    int_ = 1, pointer, array, struct_, union_, enum_, forward, typedef_, volatile_,
    const_, restrict, func, funcProto, var, dataSection, float_, declTag, typeTag, enum64
}

/// `bits` is the offset in bits, with a bitfield size on top under kind_flag.
package struct Member
{
    string name;
    uint type, bits;
}

private ubyte[] bytesOf(const uint[] words)
{
    ubyte[] result;
    foreach (word; words)
        result ~= nativeToLittleEndian(word)[];
    return result;
}

/// BTF data in the making. Ids and string offsets of split BTF follow on from
/// its base, whose strings it shares, as pahole's do.
package struct BtfBuilder
{
    private uint[] types;
    private ubyte[] strings;
    private uint[string] known;
    private uint firstString;
    uint nextId = 1;

    static BtfBuilder create()
    {
        BtfBuilder result;
        result.strings = [0];
        result.known[""] = 0;
        return result;
    }

    BtfBuilder split()
    {
        BtfBuilder result;
        result.known = known.dup;
        result.firstString = firstString + cast(uint) strings.length;
        result.nextId = nextId;
        return result;
    }

    uint text(string value)
    {
        if (auto offset = value in known)
            return *offset;
        auto offset = firstString + cast(uint) strings.length;
        strings ~= cast(const(ubyte)[]) value ~ 0;
        return known[value] = offset;
    }

    uint add(Kind kind, string name, uint sizeOrType, const uint[] extra = null,
        uint count = 0, bool flag = false)
    {
        types ~= [text(name), count | kind << 24 | uint(flag) << 31, sizeOrType] ~ extra;
        return nextId++;
    }

    uint integer(string name, uint size)
    {
        return integer(name, size, size * 8, 0);
    }

    uint integer(string name, uint size, uint bits, uint offset)
    {
        return add(Kind.int_, name, size, [bits | offset << 16]);
    }

    uint pointer(uint target)
    {
        return add(Kind.pointer, "", target);
    }

    uint array(uint element, uint count, uint index = 1)
    {
        return add(Kind.array, "", 0, [element, index, count]);
    }

    uint aggregate(Kind kind, string name, uint size, const Member[] members, bool flag = false)
    {
        uint[] extra;
        foreach (member; members)
            extra ~= [text(member.name), member.type, member.bits];
        return add(kind, name, size, extra, cast(uint) members.length, flag);
    }

    uint structure(string name, uint size, const Member[] members...)
    {
        return aggregate(Kind.struct_, name, size, members);
    }

    uint union_(string name, uint size, const Member[] members...)
    {
        return aggregate(Kind.union_, name, size, members);
    }

    ubyte[] data() const
    {
        auto typeLength = cast(uint)(types.length * 4);
        return bytesOf([0x0001_eb9f, 24, 0, typeLength, typeLength, cast(uint) strings.length])
            ~ bytesOf(types) ~ strings;
    }
}

/// Where a member that must be there is.
private Field fieldOf(const Btf btf, string name, string[] paths...)
{
    auto result = btf.field(name, paths);
    assert(!result.isNull);
    return result.get;
}

private void put(ubyte[] bytes, size_t at, uint value)
{
    bytes[at .. at + 4] = nativeToLittleEndian(value)[];
}

/// A base with one type of every kind, and lists, unions and arrays like the
/// kernel's.
private BtfBuilder sample()
{
    auto b = BtfBuilder.create();
    immutable int_ = b.integer("int", 4);
    immutable char_ = b.integer("char", 1);
    immutable long_ = b.integer("long", 8);
    immutable link = b.nextId + 1; // the pointer that follows
    immutable list = b.structure("list_head", 16, Member("next", link, 0),
        Member("prev", link, 64));
    immutable pointer = b.pointer(list);
    b.add(Kind.enum_, "color", 4, [b.text("red"), 0], 1);
    b.add(Kind.enum64, "big", 8, [b.text("one"), 1, 0], 1);
    b.add(Kind.forward, "task", 0);
    immutable proto = b.add(Kind.funcProto, "", int_, [b.text("x"), int_], 1);
    b.add(Kind.func, "f", proto);
    immutable variable = b.add(Kind.var, "v", int_, [1]);
    b.add(Kind.dataSection, ".data", 4, [variable, 0, 4], 1);
    b.add(Kind.float_, "double", 8);
    b.add(Kind.declTag, "tag", variable, [uint.max]);
    immutable alias_ = b.add(Kind.typedef_, "u64", long_);
    immutable constant = b.add(Kind.const_, "", alias_);
    immutable unstable = b.add(Kind.volatile_, "", constant);
    immutable restricted = b.add(Kind.restrict, "", unstable);
    immutable tagged = b.add(Kind.typeTag, "rcu", restricted);
    immutable name = b.array(char_, 16);
    immutable grid = b.array(b.array(int_, 3), 4);
    immutable anonymous = b.union_("", 16, Member("lru", list, 0), Member("word", tagged, 0));
    immutable wrapped = b.add(Kind.typedef_, "wrapped_t", anonymous);
    b.structure("task", 128, Member("pid", int_, 0), Member("comm", name, 32),
        Member("", wrapped, 192), Member("grid", grid, 320), Member("total", tagged, 704),
        Member("self", pointer, 768), Member("tail", b.array(char_, 0), 1024));
    b.aggregate(Kind.struct_, "flags", 8, [Member("a", int_, 3 << 24),
        Member("b", int_, 5 << 24 | 3), Member("plain", int_, 32)], true);
    return b;
}

private immutable string[][] sampleLookups = [
    ["task", "pid"], ["task", "comm"], ["task", "lru.next"], ["task", "lru.prev"],
    ["task", "word"], ["task", "grid"], ["task", "total"], ["task", "tail"],
    ["task", "none", "lru"], ["flags", "plain"], ["flags", "a"], ["list_head", "next"],
    ["inode", "i_list.next"], ["inode", "vfs.pid"], ["inode", "key"],
];

/// A module on top of `sample`: ids and names from both.
private BtfBuilder sampleModule(ref BtfBuilder base, uint list, uint task, uint int_)
{
    auto b = base.split();
    immutable key = b.structure("btrfs_key", 16, Member("objectid", int_, 0),
        Member("offset", int_, 64));
    b.structure("inode", 256, Member("i_list", list, 0), Member("vfs", task, 128),
        Member("", b.union_("", 16, Member("key", key, 0)), 1152));
    return b;
}

private enum sampleInt = 1, sampleList = 4;

/// The id of the struct "task" in `sample`.
private uint sampleTask()
{
    auto base = sample();
    return base.nextId - 2; // the last but one
}

unittest // Members are found past every kind of type, anonymous ones included.
{
    auto builder = sample();
    auto btf = new Btf(builder.data);
    assert(btf.structSize("task").get == 128);
    assert(btf.structSize("list_head").get == 16);
    assert(fieldOf(btf, "task", "pid") == Field(0, 4));
    assert(fieldOf(btf, "task", "comm") == Field(4, 16));
    assert(fieldOf(btf, "task", "lru") == Field(24, 16));
    assert(fieldOf(btf, "task", "lru.prev") == Field(32, 8));
    assert(fieldOf(btf, "task", "word") == Field(24, 8));
    assert(fieldOf(btf, "task", "grid") == Field(40, 48));
    assert(fieldOf(btf, "task", "total") == Field(88, 8));
    assert(fieldOf(btf, "task", "self") == Field(96, 8));
    assert(fieldOf(btf, "task", "tail") == Field(128, 0));
}

unittest // Split BTF takes type ids and strings from the base and from itself.
{
    auto base = sample();
    immutable task = sampleTask;
    auto split = sampleModule(base, sampleList, task, sampleInt);
    auto baseBtf = new Btf(base.data);
    auto btf = new Btf(split.data, baseBtf);
    assert(btf.structSize("inode").get == 256);
    assert(btf.structSize("btrfs_key").get == 16);
    assert(btf.structSize("task").get == 128);
    assert(fieldOf(btf, "inode", "i_list.prev") == Field(8, 8));
    assert(fieldOf(btf, "inode", "vfs.pid") == Field(16, 4));
    assert(fieldOf(btf, "inode", "vfs.comm") == Field(20, 16));
    assert(fieldOf(btf, "inode", "key.offset") == Field(152, 4));
    assert(fieldOf(btf, "task", "pid") == Field(0, 4));
    assert(baseBtf.structSize("inode").isNull);
}

unittest // A module's BTF may repeat structs: definitions that agree are one.
{
    auto base = BtfBuilder.create();
    immutable int_ = base.integer("int", 4);
    base.structure("twice", 8, Member("a", int_, 32));
    auto split = base.split();
    split.structure("twice", 8, Member("a", int_, 32));
    split.structure("twice", 8, Member("a", int_, 32));
    auto btf = new Btf(split.data, new Btf(base.data));
    assert(btf.structSize("twice").get == 8);
    assert(btf.field("twice", "a").get == Field(4, 4));
    assert(btf.field("twice", "b").isNull);
}

unittest // Definitions that disagree about what is asked are an error.
{
    foreach (other; [tuple(16, 32, "a"), tuple(8, 0, "a"), tuple(8, 32, "b")])
    {
        immutable size = other[0];
        auto base = BtfBuilder.create();
        immutable int_ = base.integer("int", 4);
        base.structure("twice", 8, Member("a", int_, 32));
        auto split = base.split();
        split.structure("twice", size, Member(other[2], int_, other[1]));
        auto btf = new Btf(split.data, new Btf(base.data));
        if (size != 8)
            assertThrown!KernelDataException(btf.structSize("twice"));
        else
            assertThrown!KernelDataException(btf.field("twice", "a"));
    }
}

unittest // The work for one name is bounded.
{
    auto b = BtfBuilder.create();
    foreach (i; 0 .. 64)
        b.structure("many", 8);
    assert(new Btf(b.data).structSize("many").get == 8);
    b.structure("many", 8);
    assertThrown!KernelDataException(new Btf(b.data).structSize("many"));
}

unittest // What is not there is null, which is not an error.
{
    auto b = sample();
    b.union_("only_union", 8);
    b.add(Kind.forward, "only_forward", 0);
    auto btf = new Btf(b.data);
    foreach (name; ["absent", "tas", "tasks", "only_union", "only_forward"])
    {
        assert(btf.structSize(name).isNull);
        assert(btf.field(name, "pid").isNull);
    }
    foreach (path; ["absent", "pi", "pids", "pid.x", "comm.x", "lru.absent", "self.pid"])
        assert(btf.field("task", path).isNull);
}

unittest // A path goes on through a member whose type is behind typedefs and qualifiers.
{
    auto b = BtfBuilder.create();
    immutable int_ = b.integer("int", 4);
    immutable inner = b.structure("", 8, Member("x", int_, 32));
    immutable alias_ = b.add(Kind.typedef_, "inner_t", inner);
    immutable tagged = b.add(Kind.typeTag, "rcu", b.add(Kind.const_, "", alias_));
    b.structure("s", 16, Member("aliased", tagged, 64));
    assert(fieldOf(new Btf(b.data), "s", "aliased.x") == Field(12, 4));
}

unittest // The first of the alternative paths that exists is used.
{
    Btf build(bool direct, bool nested)
    {
        auto b = BtfBuilder.create();
        immutable int_ = b.integer("int", 4);
        immutable inner = b.union_("", 4, Member(nested ? "d_alias" : "d_rcu", int_, 0));
        Member[] members = [Member("d_u", inner, 64)];
        if (direct)
            members ~= Member("d_alias", int_, 32);
        b.structure("dentry", 16, members);
        return new Btf(b.data);
    }

    auto lookup = (Btf btf) => btf.field("dentry", "d_alias", "d_u.d_alias");
    assert(lookup(build(true, false)).get == Field(4, 4));
    assert(lookup(build(false, true)).get == Field(8, 4));
    assert(lookup(build(true, true)).get == Field(4, 4));
    assert(lookup(build(false, false)).isNull);
}

unittest // Bitfields are rejected in both encodings; other members are not.
{
    auto b = BtfBuilder.create();
    immutable int_ = b.integer("int", 4);
    b.aggregate(Kind.struct_, "flagged", 16, [Member("whole", int_, 32),
        Member("sized", int_, 1 << 24 | 64), Member("wide", int_, 32U << 24 | 96),
        Member("odd", int_, 3)], true);

    immutable narrow = b.integer("narrow", 4, 3, 0);
    immutable shifted = b.integer("shifted", 4, 32, 4);
    immutable hidden = b.add(Kind.typedef_, "narrow_t", narrow);
    b.structure("old", 16, Member("narrow", narrow, 0), Member("shifted", shifted, 32),
        Member("aliased", hidden, 64), Member("whole", int_, 96), Member("odd", int_, 12));
    auto btf = new Btf(b.data);

    assert(fieldOf(btf, "flagged", "whole") == Field(4, 4));
    assert(fieldOf(btf, "old", "whole") == Field(12, 4));
    foreach (name; ["sized", "wide", "odd"])
        assertThrown!KernelDataException(btf.field("flagged", name));
    foreach (name; ["narrow", "shifted", "aliased", "odd"])
        assertThrown!KernelDataException(btf.field("old", name));
}

unittest // Typedef cycles and chains without end are rejected.
{
    auto b = BtfBuilder.create();
    immutable int_ = b.integer("int", 4);
    immutable self = b.nextId;
    b.add(Kind.typedef_, "self", self);
    immutable first = b.nextId;
    b.add(Kind.const_, "", first + 1);
    b.add(Kind.volatile_, "", first);
    uint chain = int_;
    foreach (i; 0 .. 100)
        chain = b.add(Kind.typedef_, "link", chain);
    immutable arrayOfSelf = b.array(self, 2);
    immutable recursive = b.nextId;
    b.array(recursive, 1);
    b.structure("s", 64, Member("self", self, 0), Member("pair", first, 0),
        Member("long_", chain, 0), Member("elements", arrayOfSelf, 0),
        Member("recursive", recursive, 0));
    b.structure("anonymous", 64, Member("", self, 0));
    auto btf = new Btf(b.data);
    foreach (path; ["self", "self.x", "pair", "long_", "elements", "recursive"])
        assertThrown!KernelDataException(btf.field("s", path));
    assertThrown!KernelDataException(btf.field("anonymous", "x"));
}

unittest // Anonymous aggregates that contain themselves are rejected.
{
    auto b = BtfBuilder.create();
    immutable first = b.nextId;
    b.structure("direct", 8, Member("", first, 0));
    b.structure("", 8, Member("", first + 2, 0));
    b.union_("", 8, Member("", first + 1, 0));
    b.structure("mutual", 8, Member("", first + 1, 0));
    immutable alias_ = b.nextId;
    b.add(Kind.typedef_, "alias", alias_ + 1);
    b.structure("through_alias", 8, Member("", alias_, 0));
    auto btf = new Btf(b.data);
    foreach (name; ["direct", "mutual", "through_alias"])
        assertThrown!KernelDataException(btf.field(name, "x"));
}

/// `levels` aggregates, each with two anonymous members of the next.
private Btf diamond(size_t levels)
{
    auto b = BtfBuilder.create();
    immutable int_ = b.integer("int", 4);
    uint inner = b.structure("", 4, Member("leaf", int_, 0));
    foreach (i; 0 .. levels - 2)
        inner = b.structure("", 4, Member("", inner, 0), Member("", inner, 0));
    b.structure("top", 4, Member("", inner, 0), Member("", inner, 0));
    return new Btf(b.data);
}

unittest // Each shared anonymous aggregate is searched once.
{
    // 2^31 paths lead to the innermost one.
    auto btf = diamond(32);
    assert(btf.field("top", "absent").isNull);
    assert(fieldOf(btf, "top", "leaf") == Field(0, 4));
}

unittest // Nesting beyond any kernel's is rejected, however many paths it has.
{
    auto btf = diamond(40);
    assertThrown!KernelDataException(btf.field("top", "absent"));
}

unittest // Sizes of members of each kind, and of types that have none.
{
    auto b = BtfBuilder.create();
    immutable int_ = b.integer("int", 4);
    immutable huge = b.array(int_, uint.max);
    immutable overflowing = b.array(b.array(int_, 0x10000), 0x10000);
    // 2^30 bytes, times 2^28, times 256: zero in 64 bits.
    immutable wrapping = b.array(b.array(b.array(int_, 1 << 28), 1 << 28), 256);
    immutable forward = b.add(Kind.forward, "opaque", 0);
    immutable proto = b.add(Kind.funcProto, "", int_);
    immutable enumeration = b.add(Kind.enum_, "e", 4);
    immutable wide = b.add(Kind.enum64, "w", 8);
    immutable floating = b.add(Kind.float_, "double", 8);
    b.structure("s", 64, Member("huge", huge, 0), Member("overflowing", overflowing, 0),
        Member("forward", forward, 0), Member("proto", proto, 0), Member("nothing", 0, 0),
        Member("e", enumeration, 0), Member("w", wide, 64), Member("f", floating, 128),
        Member("pointer", b.pointer(0), 192), Member("wrapping", wrapping, 0));
    auto btf = new Btf(b.data);
    assert(fieldOf(btf, "s", "e") == Field(0, 4));
    assert(fieldOf(btf, "s", "w") == Field(8, 8));
    assert(fieldOf(btf, "s", "f") == Field(16, 8));
    assert(fieldOf(btf, "s", "pointer") == Field(24, 8));
    foreach (path; ["huge", "overflowing", "wrapping", "forward", "proto", "nothing"])
        assertThrown!KernelDataException(btf.field("s", path));
}

unittest // Which struct a member is, behind typedefs.
{
    auto b = BtfBuilder.create();
    immutable ptr = b.pointer(0);
    immutable head = b.structure("hlist_head", 8, Member("first", ptr, 0));
    immutable other = b.structure("hlist_bl_head", 8, Member("first", ptr, 0));
    b.structure("s", 24, Member("a", head, 0), Member("b", b.add(Kind.typedef_, "alias", other), 64),
        Member("c", ptr, 128));
    auto btf = new Btf(b.data);
    assert(btf.isStruct("s", "a", "hlist_head"));
    assert(!btf.isStruct("s", "a", "hlist_bl_head"));
    assert(btf.isStruct("s", "b", "hlist_bl_head"));
    assert(!btf.isStruct("s", "c", "hlist_head"));
    assert(!btf.isStruct("s", "d", "hlist_head"));
    assert(!btf.isStruct("t", "a", "hlist_head"));
}

unittest // A member must lie inside the struct that is asked about.
{
    auto b = BtfBuilder.create();
    immutable int_ = b.integer("int", 4);
    immutable giant = b.integer("giant", uint.max);
    immutable inner = b.structure("inner", 4, Member("far", int_, 64));
    b.structure("s", 8, Member("last", int_, 32), Member("straddling", int_, 40),
        Member("beyond", int_, 64), Member("farthest", int_, 0xffff_fff8),
        Member("giant", giant, 8), Member("nested", inner, 0));
    auto btf = new Btf(b.data);
    assert(fieldOf(btf, "s", "last") == Field(4, 4));
    foreach (path; ["straddling", "beyond", "farthest", "giant", "nested.far"])
        assertThrown!KernelDataException(btf.field("s", path));
}

unittest // Dangling type ids and string offsets are rejected.
{
    foreach (id; [0u, 3u, 1000u, 0x7fff_ffffu, uint.max])
    {
        auto b = BtfBuilder.create();
        b.structure("s", 8, Member("m", id, 0));
        b.add(Kind.typedef_, "t", id);
        auto btf = new Btf(b.data);
        assertThrown!KernelDataException(btf.field("s", "m"));
    }

    auto b = BtfBuilder.create();
    b.structure("s", 8, Member("m", 1, 0));
    auto data = b.data;
    foreach (offset; [100u, 0x7fff_ffffu, uint.max])
    {
        auto bad = data.dup;
        put(bad, 24, offset); // the struct's name
        assertThrown!KernelDataException(new Btf(bad).structSize("s"));
        bad = data.dup;
        put(bad, 36, offset); // the member's name
        assertThrown!KernelDataException(new Btf(bad).field("s", "m"));
        auto split = b.split();
        split.structure("module", 8);
        bad = split.data;
        put(bad, 24, offset);
        assertThrown!KernelDataException(new Btf(bad, new Btf(data)).structSize("module"));
    }
}

unittest // Header length must be in bounds even when both sections are empty.
{
    auto data = new ubyte[24];
    put(data, 0, 0x0001_eb9fu);
    put(data, 4, 24u);
    assert(new Btf(data).structSize("missing").isNull);
    foreach (length; [0u, 23u, 25u])
    {
        put(data, 4, length);
        assertThrown!KernelDataException(new Btf(data));
    }
}

unittest // Corrupted header fields and type records are rejected.
{
    auto b = BtfBuilder.create();
    b.structure("s", 8, Member("m", 1, 0));
    auto data = b.data;
    void rejected(size_t at, uint value)
    {
        auto bad = data.dup;
        put(bad, at, value);
        assertThrown!KernelDataException(new Btf(bad));
    }

    rejected(0, 0x0001_9feb);
    rejected(0, 0x0002_eb9f);
    foreach (length; [0u, 23u, cast(uint) data.length + 1, 0x8000_0000u, uint.max])
        rejected(4, length);
    // Offsets and lengths of the type and string sections.
    foreach (at; [8, 12, 16, 20])
        foreach (value; [cast(uint) data.length, 0x7fff_ffffu, 0x8000_0000u, uint.max - 23,
                uint.max])
            rejected(at, value);
    // Sums that would wrap 32 bits to something inside the data.
    foreach (at; [8, 16])
    {
        auto bad = data.dup;
        put(bad, at, uint.max - 1);
        put(bad, at + 4, 3);
        assertThrown!KernelDataException(new Btf(bad));
    }
    auto unterminated = data.dup;
    unterminated[$ - 1] = 'x';
    assertThrown!KernelDataException(new Btf(unterminated));
    // The record's kind and count.
    foreach (uint kind; [0, 20, 31, 127])
        rejected(28, kind << 24);
    foreach (count; [2u, 0xffffu, 0x00ff_ffffu])
        rejected(28, Kind.struct_ << 24 | count);
    foreach (kind; [Kind.enum_, Kind.funcProto, Kind.dataSection, Kind.enum64])
        rejected(28, kind << 24 | 0xff_ffff);
}

unittest // Every truncation of the header, types and strings is rejected.
{
    auto data = sample().data;
    new Btf(data);
    foreach (length; 0 .. data.length)
        assertThrown!KernelDataException(new Btf(data[0 .. length]));
}

private void lookUp(const Btf btf, ref size_t values, ref size_t errors)
{
    foreach (name; ["task", "inode", "flags", "list_head", "btrfs_key"])
        try
        {
            btf.structSize(name);
            ++values;
        }
        catch (KernelDataException)
            ++errors;
    foreach (lookup; sampleLookups)
        try
        {
            btf.field(lookup[0], lookup[1 .. $]);
            ++values;
        }
        catch (KernelDataException)
            ++errors;
}

unittest // Shorter declared sections give rejections or answers, never an Error.
{
    auto base = sample();
    auto data = base.data;
    size_t accepted, values, errors;
    foreach (at; [12, 20])
    {
        immutable full = data[at] | data[at + 1] << 8 | data[at + 2] << 16 | data[at + 3] << 24;
        foreach (length; 0 .. full)
        {
            auto bad = data.dup;
            put(bad, at, length);
            try
            {
                lookUp(new Btf(bad), values, errors);
                ++accepted;
            }
            catch (KernelDataException)
            {
            }
        }
    }
    // Those cut between two types, or after a string.
    assert(accepted > 20 && values && errors);
}

private ubyte[] mutated(ref Mt19937 random, const(ubyte)[] original)
{
    static immutable uint[] values = [0, 1, 2, 3, 8, 23, 24, 0xffff, 0x00ff_ffff, 0x7fff_ffff,
        0x8000_0000, 0xffff_fff0, uint.max];
    auto result = original.dup;
    foreach (i; 0 .. uniform(1, 4, random))
    {
        if (result.length < 4)
            break;
        immutable word = uniform(0, result.length / 4, random) * 4;
        switch (uniform(0, 12, random))
        {
            case 0: .. case 2:
                result[uniform(0, $, random)] ^= 1 << uniform(0, 8, random);
                break;
            case 3: .. case 4:
                put(result, word, values[uniform(0, $, random)]);
                break;
            case 5: .. case 6:
                put(result, word, uniform(0, 40, random)); // ids, counts, offsets
                break;
            case 7: .. case 8:
                put(result, word, uniform(1u, 20u, random) << 24 | uniform(0, 4, random)
                    | uint(uniform(0, 2, random)) << 31); // a record's info
                break;
            case 9: .. case 10:
                auto other = uniform(0, result.length / 4, random) * 4;
                result[word .. word + 4] = result[other .. other + 4].dup[];
                break;
            default:
                result = result[0 .. uniform(0, $ + 1, random)];
                break;
        }
    }
    return result;
}

unittest // Mutated base BTF gives answers or KernelDataException.
{
    auto data = sample().data;
    auto random = Mt19937(2);
    size_t values, errors;
    foreach (trial; 0 .. 4000)
        try
            lookUp(new Btf(mutated(random, data)), values, errors);
        catch (KernelDataException)
            ++errors;
    assert(values > 5000 && errors > 1000);
}

unittest // Mutated split BTF, or a mutated base under it, does the same.
{
    auto base = sample();
    auto split = sampleModule(base, sampleList, sampleTask, sampleInt);
    auto baseData = base.data, splitData = split.data;
    auto intact = new Btf(baseData);
    auto random = Mt19937(3);
    size_t values, errors;
    foreach (trial; 0 .. 4000)
        try
        {
            auto btf = trial % 4
                ? new Btf(mutated(random, splitData), intact)
                : new Btf(splitData, new Btf(mutated(random, baseData)));
            lookUp(btf, values, errors);
        }
        catch (KernelDataException)
            ++errors;
    assert(values > 5000 && errors > 1000);
}

unittest // Section offsets are relative to the end of an extended 32-byte BTF header.
{
    auto bytes = sample().data;
    auto extended = bytes[0 .. 24] ~ cast(ubyte[])[0xff, 1, 2, 3, 4, 5, 6, 7] ~ bytes[24 .. $];
    put(extended, 4, 32);
    auto btf = new Btf(extended);
    auto plain = new Btf(bytes);
    assert(btf.field("list_head", "next").get == plain.field("list_head", "next").get);
    assert(btf.structSize("task").get == plain.structSize("task").get);
    assert(btf.isStruct("task", "lru", "list_head"));
}

unittest // Disagreeing duplicate definitions in base or split BTF fail isStruct.
{
    auto base = BtfBuilder.create();
    auto pointer = base.pointer(0);
    auto plain = base.structure("hlist_head", 8, Member("first", pointer, 0));
    auto locked = base.structure("hlist_bl_head", 8, Member("first", pointer, 0));
    base.structure("super_block", 8, Member("s_roots", plain, 0));

    // Split BTF with a disagreeing definition.
    auto disagree = base.split();
    disagree.structure("super_block", 8, Member("s_roots", locked, 0));
    auto kernel = new Btf(base.data);
    auto splitDisagree = new Btf(disagree.data, kernel);
    assert(kernel.isStruct("super_block", "s_roots", "hlist_head"));
    assert(!splitDisagree.isStruct("super_block", "s_roots", "hlist_head"));
    assert(!splitDisagree.isStruct("super_block", "s_roots", "hlist_bl_head"));

    // Split BTF with an agreeing definition still succeeds.
    auto agree = base.split();
    agree.structure("super_block", 8, Member("s_roots", plain, 0));
    auto splitAgree = new Btf(agree.data, kernel);
    assert(splitAgree.isStruct("super_block", "s_roots", "hlist_head"));
    assert(!splitAgree.isStruct("super_block", "s_roots", "hlist_bl_head"));

    // Split BTF where one definition lacks the member.
    auto missing = base.split();
    missing.structure("super_block", 8, Member("other", plain, 0));
    auto splitMissing = new Btf(missing.data, kernel);
    assert(!splitMissing.isStruct("super_block", "s_roots", "hlist_head"));

    // Disagreeing duplicate definitions inside base BTF itself.
    base.structure("super_block", 8, Member("s_roots", locked, 0));
    auto dupBase = new Btf(base.data);
    assert(!dupBase.isStruct("super_block", "s_roots", "hlist_head"));
    assert(!dupBase.isStruct("super_block", "s_roots", "hlist_bl_head"));
}
