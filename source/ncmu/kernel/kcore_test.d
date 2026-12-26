module ncmu.kernel.kcore_test;

version (unittest):
import core.stdc.errno : EFAULT, EINTR, EIO, ENOMEM;
import ncmu.kernel.data : kernelAddressFloor, KernelDataException;
import ncmu.kernel.kcore;
import std.algorithm : min;
import std.array : replicate;
import std.bitmanip : nativeToLittleEndian;
import std.exception : assertThrown, collectException;
import std.random : Mt19937, uniform;

/// A program header. Type 1 is loadable.
package(ncmu) struct Load
{
    ulong address, size, offset;
    uint type = 1;
}

private void put(T)(ubyte[] bytes, size_t at, T value)
{
    bytes[at .. at + T.sizeof] = nativeToLittleEndian(value)[];
}

/// The ELF header and program header table of an x86-64 core.
package(ncmu) ubyte[] elfImage(const Load[] loads)
{
    auto image = new ubyte[64 + loads.length * 56];
    image[0 .. 6] = [0x7f, 'E', 'L', 'F', 2, 1];
    put!ushort(image, 16, 4);
    put!ushort(image, 18, 62);
    put!ulong(image, 32, 64);
    put!ushort(image, 54, 56);
    put!ushort(image, 56, cast(ushort) loads.length);
    foreach (i, load; loads)
    {
        auto at = 64 + i * 56;
        put!uint(image, at, load.type);
        put!ulong(image, at + 8, load.offset);
        put!ulong(image, at + 16, load.address);
        put!ulong(image, at + 32, load.size);
    }
    return image;
}

/// A core with the bytes of each region at its address.
private struct Region
{
    ulong address;
    ubyte[] bytes;
}

private ubyte[] coreImage(const Region[] regions)
{
    Load[] loads;
    ulong offset = 64 + regions.length * 56;
    foreach (region; regions)
    {
        loads ~= Load(region.address, region.bytes.length, offset);
        offset += region.bytes.length;
    }
    auto image = elfImage(loads);
    foreach (region; regions)
        image ~= region.bytes;
    return image;
}

/// Bytes that differ between neighbouring offsets and pages.
private ubyte[] pattern(size_t length, uint seed = 0)
{
    auto result = new ubyte[length];
    foreach (i, ref value; result)
        value = cast(ubyte)(i * 7 + (i >> 8) + seed * 101 + 1);
    return result;
}

/// Any read touching file offsets [from, to) returns `result` if negative, and
/// otherwise stops short at `from`.
package(ncmu) struct Fault
{
    ulong from, to;
    ptrdiff_t result;
}

package(ncmu) struct Disk
{
    const(ubyte)[] data;
    Fault[] faults;
    size_t chunk = size_t.max; // most bytes one call returns
    size_t interrupts;         // EINTRs before each call that gets through
    size_t interrupted, calls;
    /// Sees each read that gets through, before its bytes are taken.
    void delegate(ulong offset, size_t length) @nogc nothrow beforeRead;
}

package(ncmu) struct FakeFile
{
    Disk* disk;
    static Disk* next; // what open attaches to

    int open(const(char)*) @nogc nothrow
    {
        disk = next;
        return 0;
    }

    ptrdiff_t readAt(ubyte[] output, ulong offset) @nogc nothrow
    {
        ++disk.calls;
        if (disk.interrupted < disk.interrupts)
        {
            ++disk.interrupted;
            return -EINTR;
        }
        disk.interrupted = 0;
        if (disk.beforeRead !is null)
            disk.beforeRead(offset, output.length);
        size_t count = offset < disk.data.length
            ? min(output.length, disk.chunk, disk.data.length - offset) : 0;
        foreach (fault; disk.faults)
            if (fault.from < offset + output.length && fault.to > offset)
            {
                if (fault.result < 0)
                    return fault.result;
                count = min(count, fault.from > offset ? fault.from - offset : 0);
            }
        if (count)
            output[0 .. count] = disk.data[cast(size_t) offset .. cast(size_t) offset + count];
        return count;
    }
}

private immutable(Segment)[] parse(const(ubyte)[] image)
{
    auto disk = Disk(image);
    auto file = FakeFile(&disk);
    return parseSegments(file);
}

/// A reader of `disk`, which holds a core. The call count starts after parsing.
package(ncmu) void openOn(ref Reader!FakeFile reader, Disk* disk)
{
    auto file = FakeFile(disk);
    auto segments = parseSegments(file);
    disk.calls = 0;
    FakeFile.next = disk;
    assert(reader.open(KcoreLayout("core", segments)) == 0);
}

private struct Lost
{
    size_t offset, length;
    ReadStatus status;
}

private Lost[] readPieces(ref Reader!FakeFile reader, ulong address, ubyte[] output,
    size_t piece)
{
    static Lost[1024] parts;
    size_t count, total, reported;
    total = reader.readPieces(address, output, piece, (offset, length, status) {
        parts[count++] = Lost(offset, length, status);
    });
    foreach (part; parts[0 .. count])
        reported += part.length;
    assert(total == reported);
    return parts[0 .. count].dup;
}

private enum base = 0xffff_8880_0000_0000UL;

unittest // The loadable segments are listed by address; other entries are not.
{
    auto segments = parse(elfImage([Load(base + 0x3000, 0x100, 0x500), Load(base + 0x9000, 0x100, 0x900, 4),
        Load(base + 0x2000, 0, 0x800), Load(base + 0x1000, 0x200, 0x600)]));
    assert(segments == [Segment(base + 0x1000, 0x200, 0x600), Segment(base + 0x3000, 0x100, 0x500)]);
}

unittest // An empty file is a masked kcore, not a malformed one.
{
    assert(parse(null) is null);
}

unittest // Every truncation of the header and program header table is rejected.
{
    auto image = elfImage([Load(base + 0x1000, 0x100, 0x500), Load(base + 0x2000, 0x100, 0x600),
        Load(base + 0x3000, 0x100, 0x700)]);
    assert(parse(image).length == 3);
    assert(parse(image[0 .. 0]) is null);
    foreach (length; 1 .. image.length)
        assertThrown!KernelDataException(parse(image[0 .. length]));
}

unittest // Parsing continues after EINTR and short reads; a read error ends it.
{
    auto image = elfImage([Load(base + 0x1000, 0x100, 0x500)]);
    foreach (chunk; [1, 3, 17, 63, 64])
    {
        auto disk = Disk(image);
        disk.chunk = chunk;
        disk.interrupts = 2;
        auto file = FakeFile(&disk);
        assert(parseSegments(file) == [Segment(base + 0x1000, 0x100, 0x500)]);
    }
    foreach (from; [0, 64])
    {
        auto disk = Disk(image, [Fault(from, from + 1, -EIO)]);
        auto file = FakeFile(&disk);
        assert(collectException!KernelDataException(parseSegments(file)).error == EIO);
    }
}

unittest // Corrupted header fields are rejected.
{
    auto image = elfImage([Load(base + 0x1000, 0x100, 0x500)]);
    void rejected(T)(size_t at, T value)
    {
        auto bad = image.dup;
        put!T(bad, at, value);
        assertThrown!KernelDataException(parse(bad));
    }

    foreach (at; 0 .. 6)
        rejected!ubyte(at, 9);
    rejected!ushort(16, 2);
    rejected!ushort(18, 3);
    foreach (ushort size; [ushort(0), ushort(55), ushort(57), ushort.max])
        rejected!ushort(54, size);
    foreach (ushort count; [ushort(0), ushort(2), ushort(1000), ushort(0xfffe), ushort.max])
        rejected!ushort(56, count);
    foreach (offset; [ulong(65), ulong(1) << 32, long.max - 56UL, long.max - 55UL,
            cast(ulong) long.max, 1UL << 63, ulong.max - 55, ulong.max - 8, ulong.max])
        rejected!ulong(32, offset);
}

unittest // An out-of-range program header table offset is never read.
{
    auto image = elfImage([Load(base, 0x1000, 0)]);
    put!ulong(image, 32, long.max - 55UL);
    auto disk = Disk(image);
    auto file = FakeFile(&disk);
    assertThrown!KernelDataException(parseSegments(file));
    assert(disk.calls == 1);
}

unittest // Segments may end at, but not pass, the last address and file offset.
{
    assert(parse(elfImage([Load(ulong.max - 0xfff, 0x1000, 0)])).length == 1);
    assert(parse(elfImage([Load(base, 0x1000, long.max - 0x1000UL)])).length == 1);
    assert(parse(elfImage([Load(base, 1, long.max - 1UL)])).length == 1);
    foreach (load; [Load(ulong.max - 0xfff, 0x1001, 0), Load(ulong.max, 2, 0),
            Load(base, ulong.max, 0), Load(0, ulong.max, 0), Load(0, 1UL << 63, 0),
            Load(base, 1, ulong(long.max)), Load(base, 2, long.max - 1UL),
            Load(base, 1, ulong.max), Load(base, 0x1000, ulong.max - 0xfff)])
        assertThrown!KernelDataException(parse(elfImage([load])));
    assertThrown!KernelDataException(parse(elfImage([Load(0, 0, 0)])));
    assertThrown!KernelDataException(parse(elfImage([Load(0, 1, 0, 4)])));
}

unittest // Segments below the kernel half of the address space are refused.
{
    foreach (address; [0UL, 0x1000, 0x7fff_ffff_f000UL, 0x8000_0000_0000_0000UL,
            kernelAddressFloor - 0x1000, kernelAddressFloor - 1])
        assertThrown!KernelDataException(parse(elfImage([Load(address, 0x1000, 0)])));
    // Five-level paging segments start at kernelAddressFloor and parse so probe can report them.
    assert(parse(elfImage([Load(kernelAddressFloor, 0x1000, 0)]))
        == [Segment(kernelAddressFloor, 0x1000, 0)]);
}

unittest // Where segments overlap, the one reaching furthest is used.
{
    // Each region has its own byte; the nested and the shorter one are never used.
    auto image = coreImage([
        Region(base + 0x2000, replicate([ubyte(2)], 0x3000)),
        Region(base + 0x1100, replicate([ubyte(3)], 0x100)),
        Region(base + 0x1000, replicate([ubyte(4)], 0x800)),
        Region(base + 0x1000, replicate([ubyte(1)], 0x2000))]);
    auto disk = Disk(image);
    Reader!FakeFile reader;
    openOn(reader, &disk);

    ubyte at(ulong address)
    {
        ubyte[1] value;
        assert(reader.read(address, value[]) == ReadStatus.ok);
        return value[0];
    }

    assert(at(base + 0x1000) == 1);
    assert(at(base + 0x1100) == 1);
    assert(at(base + 0x1fff) == 1);
    assert(at(base + 0x2000) == 2);
    assert(at(base + 0x2fff) == 2);
    assert(at(base + 0x4fff) == 2);
    ubyte[1] beyond;
    assert(reader.read(base + 0x5000, beyond[]) == ReadStatus.unmapped);
    assert(reader.read(base + 0xfff, beyond[]) == ReadStatus.unmapped);
}

unittest // Segment edges, adjacent segments and holes.
{
    auto first = pattern(0x100, 1), second = pattern(0x100, 2), third = pattern(0x100, 3);
    auto disk = Disk(coreImage([Region(base + 0x1000, first), Region(base + 0x1100, second),
        Region(base + 0x1300, third)]));
    Reader!FakeFile reader;
    openOn(reader, &disk);

    ubyte[0x200] both;
    assert(reader.read(base + 0x1000, both[]) == ReadStatus.ok);
    assert(both[] == first ~ second);
    assert(disk.calls == 2);
    ubyte[2] edge;
    assert(reader.read(base + 0x10ff, edge[]) == ReadStatus.ok);
    assert(edge[] == [first[$ - 1], second[0]]);
    assert(reader.read(base + 0x11fe, edge[]) == ReadStatus.ok);
    assert(edge[] == second[$ - 2 .. $]);
    assert(reader.read(base + 0x1300, edge[]) == ReadStatus.ok);
    assert(edge[] == third[0 .. 2]);
    assert(reader.read(base + 0x13fe, edge[]) == ReadStatus.ok);
    foreach (address; [0UL, base + 0xfff, base + 0x11ff, base + 0x1200,
            base + 0x12ff, base + 0x13ff, base + 0x1400, ulong.max])
        assert(reader.read(address, edge[]) == ReadStatus.unmapped);
    assert(reader.read(base + 0x5000, edge[0 .. 0]) == ReadStatus.ok);
}

unittest // Reads at the top of the address space do not wrap to address 0.
{
    auto high = pattern(0x1000, 2);
    auto disk = Disk(coreImage([Region(ulong.max - 0xfff, high)]));
    Reader!FakeFile reader;
    openOn(reader, &disk);

    ubyte[8] value;
    assert(reader.read(ulong.max - 7, value[]) == ReadStatus.ok);
    assert(value[] == high[$ - 8 .. $]);
    ubyte[16] past;
    assert(reader.read(ulong.max - 7, past[]) == ReadStatus.unmapped);
    assert(reader.read(ulong.max, past[0 .. 2]) == ReadStatus.unmapped);

    past[] = 0xaa;
    disk.calls = 0;
    assert(readPieces(reader, ulong.max - 7, past[], 4096)
        == [Lost(8, 8, ReadStatus.unmapped)]);
    assert(past[0 .. 8] == high[$ - 8 .. $]);
    assert(past[8 .. $] == new ubyte[8]);
    assert(disk.calls == 1);
}

unittest // Each way a pread can end has its status.
{
    auto bytes = pattern(0x100);
    auto disk = Disk(coreImage([Region(base + 0x1000, bytes)]));
    immutable start = disk.data.length - bytes.length;
    Reader!FakeFile reader;
    openOn(reader, &disk);
    ubyte[16] value;

    disk.interrupts = 3;
    assert(reader.read(base + 0x1000, value[]) == ReadStatus.ok);
    assert(value[] == bytes[0 .. 16]);
    assert(disk.calls == 4);
    disk.interrupts = 0;

    disk.faults = [Fault(start, start + 1, -EFAULT)];
    assert(reader.read(base + 0x1000, value[]) == ReadStatus.fault);
    disk.faults = [Fault(start + 8, start + 9, 0)];
    assert(reader.read(base + 0x1000, value[]) == ReadStatus.shortRead);
    disk.faults = [Fault(start, start + 1, 0)];
    assert(reader.read(base + 0x1000, value[]) == ReadStatus.shortRead);
    foreach (error; [EIO, ENOMEM])
    {
        disk.faults = [Fault(start, start + 1, -error)];
        disk.calls = 0;
        assert(reader.read(base + 0x1000, value[]) == ReadStatus.failed);
        assert(reader.error == error);
        assert(disk.calls == 1);
        assert(readPieces(reader, base + 0x1000, value[], 4096) == [Lost(0, 16, ReadStatus.failed)]);
    }
}

unittest // readPieces loses exactly the pieces with bad bytes, and zeroes them.
{
    auto bytes = pattern(0x400);
    auto disk = Disk(coreImage([Region(base + 0x1000, bytes)]));
    immutable start = disk.data.length - bytes.length;
    // Bad bytes at addresses 0x1045 and 0x1100 .. 0x1140.
    disk.faults = [Fault(start + 0x45, start + 0x46, -EFAULT),
        Fault(start + 0x100, start + 0x140, -EFAULT)];
    Reader!FakeFile reader;
    openOn(reader, &disk);

    auto output = new ubyte[0x200];
    output[] = 0xaa;
    // Starts inside a piece: the parts are cut at multiples of 64 of the address.
    assert(readPieces(reader, base + 0x1010, output, 64) == [Lost(0x30, 0x40, ReadStatus.fault),
        Lost(0xf0, 0x40, ReadStatus.fault)]);
    auto expected = bytes[0x10 .. 0x210].dup;
    expected[0x30 .. 0x70] = 0;
    expected[0xf0 .. 0x130] = 0;
    assert(output == expected);

    // The first part is what there is up to the first multiple.
    output[] = 0xaa;
    assert(readPieces(reader, base + 0x1044, output[0 .. 0x50], 64)
        == [Lost(0, 0x3c, ReadStatus.fault)]);
    assert(output[0 .. 0x3c] == new ubyte[0x3c]);
    assert(output[0x3c .. 0x50] == bytes[0x80 .. 0x94]);
}

unittest // readPieces on holes, and on a range that can be read in one call.
{
    auto first = pattern(0x80, 1), second = pattern(0x80, 2);
    auto disk = Disk(coreImage([Region(base + 0x1000, first), Region(base + 0x1100, second)]));
    Reader!FakeFile reader;
    openOn(reader, &disk);

    ubyte[0x80] whole;
    assert(readPieces(reader, base + 0x1000, whole[], 16) == []);
    assert(whole[] == first);
    assert(disk.calls == 1);

    auto output = new ubyte[0x200];
    output[] = 0xaa;
    assert(readPieces(reader, base + 0xfc0, output, 16) == [Lost(0, 0x40, ReadStatus.unmapped),
        Lost(0xc0, 0x80, ReadStatus.unmapped), Lost(0x1c0, 0x40, ReadStatus.unmapped)]);
    assert(output == new ubyte[0x40] ~ first ~ new ubyte[0x80] ~ second ~ new ubyte[0x40]);
}

unittest // Random layouts and faults: exact lost parts, within the pread bound.
{
    auto random = Mt19937(20261222);
    size_t losses;
    foreach (trial; 0 .. 1500)
    {
        Region[] regions;
        ulong end = base + 0x10000;
        foreach (i; 0 .. uniform(1, 6, random))
        {
            end += uniform(0, 2, random) ? uniform(1, 40, random) : 0;
            regions ~= Region(end, pattern(uniform(1, 120, random), i));
            end += regions[$ - 1].bytes.length;
        }
        auto disk = Disk(coreImage(regions));
        immutable result = [ptrdiff_t(-EFAULT), -EIO, 0][uniform(0, 3, random)];
        immutable all = uniform(0, 8, random) == 0;
        if (all)
            disk.faults = [Fault(0, ulong.max, result)];
        else
            foreach (i; 0 .. uniform(0, 4, random))
            {
                auto from = uniform(64 + regions.length * 56, disk.data.length, random);
                disk.faults ~= Fault(from, from + uniform(1, 20, random), result);
            }
        Reader!FakeFile reader;
        // Parse without the faults, which may cover the headers.
        auto faults = disk.faults;
        disk.faults = null;
        openOn(reader, &disk);
        disk.faults = faults;

        ulong address = base + 0x10000 - 20 + uniform(0, cast(uint)(end - base - 0x10000) + 20, random);
        immutable piece = uniform(1, 70, random);
        auto output = new ubyte[uniform(0, 300, random)];
        output[] = 0xaa;

        // Model: parts are the runs in one segment (also cut at multiples of
        // `piece`) or in one hole.
        Lost[] expected;
        auto content = new ubyte[output.length];
        size_t boundaries, partStart;
        ptrdiff_t previous = -2;
        bool bad;
        void finish(size_t stop)
        {
            if (stop == partStart || !bad)
                return;
            auto status = previous < 0 ? ReadStatus.unmapped : result == -EFAULT ? ReadStatus.fault
                : result ? ReadStatus.failed : ReadStatus.shortRead;
            expected ~= Lost(partStart, stop - partStart, status);
            content[partStart .. stop] = 0;
        }

        foreach (i; 0 .. output.length)
        {
            auto at = address + i;
            ptrdiff_t segment = -1;
            ulong offset = 64 + regions.length * 56;
            foreach (index, region; regions)
            {
                if (at >= region.address && at - region.address < region.bytes.length)
                {
                    segment = index;
                    offset += at - region.address;
                    content[i] = region.bytes[cast(size_t)(at - region.address)];
                    break;
                }
                offset += region.bytes.length;
            }
            if (i && segment != previous)
                ++boundaries;
            if (segment != previous || segment >= 0 && at % piece == 0)
            {
                finish(i);
                partStart = i;
                bad = segment < 0;
                previous = segment;
            }
            if (segment >= 0)
                foreach (fault; faults)
                    bad |= offset >= fault.from && offset < fault.to;
        }
        finish(output.length);

        assert(readPieces(reader, address, output, piece) == expected);
        assert(output == content);
        assert(disk.calls <= 2 * (output.length / piece + 2 + boundaries));
        losses += expected.length;
    }
    assert(losses > 1000);
}

unittest // The pread bound holds when nothing can be read, however it is cut.
{
    Region[] adjacent;
    foreach (i; 0 .. 8)
        adjacent ~= Region(base + 0x1000 + i * 100, pattern(100));
    auto disk = Disk(coreImage(adjacent));
    Reader!FakeFile reader;
    openOn(reader, &disk);
    disk.faults = [Fault(0, ulong.max, -EFAULT)];
    auto output = new ubyte[799];
    foreach (piece; [1, 2, 3, 7, 16, 99, 100, 101, 4096])
    {
        disk.calls = 0;
        readPieces(reader, base + 0x1001, output, piece);
        assert(disk.calls <= 2 * (output.length / piece + 2 + 7));
    }
}

private ubyte[] mutated(ref Mt19937 random, const(ubyte)[] original)
{
    static immutable ulong[] values = [0, 1, 2, 55, 56, 64, 0xffff, 0x7fff_ffff, 0xffff_ffff,
        1UL << 32, long.max - 1UL, long.max, 1UL << 63, ulong.max - 0xfff, ulong.max];
    auto result = original.dup;
    foreach (i; 0 .. uniform(1, 4, random))
        final switch (uniform(0, 4, random))
        {
            case 0:
                if (result.length)
                    result[uniform(0, $, random)] ^= 1 << uniform(0, 8, random);
                break;
            case 1:
                if (result.length >= 8)
                    put!ulong(result, uniform(0, result.length / 8, random) * 8,
                        values[uniform(0, $, random)]);
                break;
            case 2:
                if (result.length >= 2)
                    put!ushort(result, uniform(0, result.length / 2, random) * 2,
                        cast(ushort) values[uniform(0, $, random)]);
                break;
            case 3:
                if (uniform(0, 4, random) == 0)
                    result = result[0 .. uniform(0, $ + 1, random)];
                break;
        }
    return result;
}

unittest // Mutated cores give segments or KernelDataException, and safe reads.
{
    auto image = coreImage([Region(base + 0x1000, pattern(0x200, 1)), Region(base + 0x1200, pattern(0x80, 2)),
        Region(base + 0x1100, pattern(0x200, 3)), Region(ulong.max - 0xff, pattern(0x100, 4))]);
    enum headers = 64 + 4 * 56;
    auto random = Mt19937(1);
    size_t parsed, rejected;
    foreach (trial; 0 .. 3000)
    {
        // Mutate the headers: the rest is not parsed.
        auto disk = Disk(mutated(random, image[0 .. headers]) ~ image[headers .. $]);
        Reader!FakeFile reader;
        try
            openOn(reader, &disk);
        catch (KernelDataException)
        {
            ++rejected;
            continue;
        }
        auto file = FakeFile(&disk);
        auto segments = parseSegments(file);
        if (!segments)
            continue;
        ++parsed;
        ubyte[600] output;
        foreach (segment; segments)
            foreach (address; [segment.address - 3, segment.address,
                    segment.address + segment.size - 3])
            {
                reader.read(address, output[]);
                disk.calls = 0;
                readPieces(reader, address, output[], 64);
                assert(disk.calls <= 2 * (output.length / 64 + 2 + 2 * segments.length));
            }
        reader.read(uniform!ulong(random), output[]);
    }
    assert(parsed > 300 && rejected > 300);
}

// A reader belongs to one thread and one owner, and is usable where neither the
// GC nor exceptions are.
static assert(__traits(compiles, () @nogc nothrow {
    KcoreReader reader;
    ubyte[1] output;
    reader.open(KcoreLayout.init);
    reader.read(0, output[]);
    reader.readPieces(0, output[], 4096, (offset, length, status) {});
    auto error = reader.error;
}));
static assert(!__traits(compiles, () { KcoreReader reader; auto copy = reader; }));
static assert(!__traits(compiles, () { KcoreReader reader, other; other = reader; }));
static assert(!__traits(compiles, () { shared KcoreReader reader; reader.open(KcoreLayout.init); }));
static assert(!__traits(compiles, () { shared KcoreReader reader; reader.read(0, null); }));
static assert(!__traits(compiles, () {
    shared KcoreReader reader;
    reader.readPieces(0, null, 4096, (offset, length, status) {});
}));
static assert(!__traits(compiles, () { shared KcoreReader reader; auto error = reader.error; }));
