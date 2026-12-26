/// Reading kernel memory through /proc/kcore.
///
/// The kernel fills with zeros what it lists but cannot read, so a successful
/// read does not show that the data is meaningful.
module ncmu.kernel.kcore;

import core.stdc.errno : EFAULT, EINTR;
import ncmu.kernel.data : kernelAddressFloor, KernelDataException, KernelFile, word;
import std.algorithm : min, sort;
import std.conv : text;
import std.exception : enforce;

enum ReadStatus : ubyte
{
    ok,
    unmapped,  /// no segment holds the address
    fault,     /// EFAULT
    shortRead, /// pread returned fewer bytes than asked for
    failed     /// any other errno; see Reader.error
}

/// `size` bytes of memory at `address` are at `offset` of the file.
struct Segment
{
    ulong address, size, offset;
}

/// What every worker needs to open its own reader.
///
/// `path` and `segments` are GC memory, and the collector does not scan the
/// stacks of workers, threads it does not know: a Reader held only by one does
/// not keep them alive. The coordinator must keep the layout referenced until
/// the workers have finished.
struct KcoreLayout
{
    immutable(char)* path;
    immutable(Segment)[] segments;
}

/// The loadable segments of an ELF core, ordered by address with ends
/// increasing, so that the last segment starting at or before an address is the
/// one that holds it and reaches furthest. Null for an empty file, which is how
/// containers mask /proc/kcore.
immutable(Segment)[] parseSegments(File)(ref File file)
{
    enum headerBytes = 64, entryBytes = 56, loadType = 1;

    ubyte[headerBytes] header;
    auto length = readFully(file, header[], 0);
    if (!length)
        return null;
    enforce!KernelDataException(length == header.length, "kernel memory: short ELF header");
    static immutable ubyte[6] identity = [0x7f, 'E', 'L', 'F', 2, 1];
    enforce!KernelDataException(header[0 .. 6] == identity
        && word!ushort(header[], 16) == 4 && word!ushort(header[], 18) == 62,
        "kernel memory: not an x86-64 ELF core");
    auto count = word!ushort(header[], 56);
    enforce!KernelDataException(word!ushort(header[], 54) == entryBytes && count != ushort.max,
        "kernel memory: unsupported program header table");

    auto table = new ubyte[count * entryBytes];
    auto tableOffset = word!ulong(header[], 32);
    enforce!KernelDataException(tableOffset <= long.max - table.length
        && readFully(file, table, tableOffset) == table.length,
        "kernel memory: short program header table");

    Segment[] loads;
    foreach (i; 0 .. count)
    {
        auto entry = table[i * entryBytes .. (i + 1) * entryBytes];
        if (word!uint(entry, 0) != loadType)
            continue;
        auto segment = Segment(word!ulong(entry, 16), word!ulong(entry, 32), word!ulong(entry, 8));
        if (!segment.size)
            continue;
        // Linux maps its text, modules, vmalloc, direct map and vmemmap here.
        // Small offsets wrapping past ulong.max cannot reach these segments.
        enforce!KernelDataException(segment.address >= kernelAddressFloor,
            "kernel memory: segment outside the kernel address space");
        enforce!KernelDataException(segment.size - 1 <= ulong.max - segment.address,
            "kernel memory: segment passes the end of the address space");
        enforce!KernelDataException(segment.offset <= long.max
            && segment.size <= long.max - segment.offset,
            "kernel memory: segment passes the largest file offset");
        loads ~= segment;
    }
    enforce!KernelDataException(loads.length, "kernel memory: no loadable segments");

    loads.sort!((a, b) => a.address != b.address ? a.address < b.address : a.size > b.size);
    static ulong last(Segment segment) { return segment.address + (segment.size - 1); }
    size_t kept = 1;
    foreach (segment; loads[1 .. $])
        if (last(segment) > last(loads[kept - 1]))
            loads[kept++] = segment;
    return loads[0 .. kept].idup;
}

private size_t readFully(File)(ref File file, ubyte[] output, ulong offset)
{
    size_t done;
    while (done < output.length)
    {
        auto count = file.readAt(output[done .. $], offset + done);
        if (count == -EINTR)
            continue;
        if (count < 0)
            throw new KernelDataException(text("kernel memory: read failed, errno ", -count),
                cast(int) -count);
        if (!count)
            break;
        done += count;
    }
    return done;
}

/// One open file: the kernel keeps a bounce buffer in it, so each worker needs
/// its own.
struct Reader(File)
{
    private File file;
    private immutable(Segment)[] segments;
    private int lastError;

    @disable this(this);

    /// Returns 0 or errno.
    int open(KcoreLayout layout) @nogc nothrow
    {
        segments = layout.segments;
        return file.open(layout.path);
    }

    /// errno of the last read that was `failed`.
    int error() const @nogc nothrow
    {
        return lastError;
    }

    /// Fill `output` from `address`, with at most one pread per segment used
    /// (apart from EINTR). After any other status than ok the contents of
    /// `output` are unspecified.
    ReadStatus read(ulong address, ubyte[] output) @nogc nothrow
    {
        for (size_t done; done < output.length;)
        {
            if (done > ulong.max - address)
                return ReadStatus.unmapped;
            auto extent = extentAt(address + done, output.length - done);
            if (!extent.mapped)
                return ReadStatus.unmapped;
            auto status = transfer(output[done .. done + extent.length], extent.offset);
            if (status != ReadStatus.ok)
                return status;
            done += extent.length;
        }
        return ReadStatus.ok;
    }

    /// Read as much of a range as can be read: what fails is split at multiples
    /// of `piece` until a part lies between two of them. `lost` receives each
    /// part that stays unread, in order; it is zeroed in `output`. Returns their
    /// total length.
    ///
    /// Apart from EINTR, makes at most 2 * (output.length / piece + 2 + n)
    /// preads, n being the number of segment boundaries inside the range.
    size_t readPieces(ulong address, ubyte[] output, size_t piece,
        scope void delegate(size_t offset, size_t length, ReadStatus) @nogc nothrow lost)
        @nogc nothrow
    {
        assert(piece);
        size_t total;
        for (size_t done; done < output.length;)
        {
            auto extent = done > ulong.max - address
                ? Extent(output.length - done) : extentAt(address + done, output.length - done);
            auto part = output[done .. done + extent.length];
            if (extent.mapped)
                total += subdivide(address + done, part, extent.offset, done, piece, lost);
            else
            {
                part[] = 0;
                lost(done, part.length, ReadStatus.unmapped);
                total += part.length;
            }
            done += extent.length;
        }
        return total;
    }

    private static struct Extent
    {
        size_t length;
        bool mapped;
        ulong offset;
    }

    /// The run from `address`, at most `wanted` long, that is in one segment or
    /// in a hole.
    private Extent extentAt(ulong address, size_t wanted) const @nogc nothrow
    {
        size_t low, high = segments.length;
        while (low < high)
        {
            auto middle = low + (high - low) / 2;
            if (segments[middle].address <= address)
                low = middle + 1;
            else
                high = middle;
        }
        if (low)
        {
            auto segment = segments[low - 1];
            auto inside = address - segment.address;
            if (inside < segment.size)
                return Extent(min(wanted, segment.size - inside), true, segment.offset + inside);
        }
        if (low < segments.length)
            return Extent(min(wanted, segments[low].address - address));
        return Extent(wanted);
    }

    private ReadStatus transfer(ubyte[] output, ulong offset) @nogc nothrow
    {
        for (;;)
        {
            auto count = file.readAt(output, offset);
            if (count == -EINTR)
                continue;
            if (count == -EFAULT)
                return ReadStatus.fault;
            if (count < 0)
            {
                lastError = cast(int) -count;
                return ReadStatus.failed;
            }
            return count == output.length ? ReadStatus.ok : ReadStatus.shortRead;
        }
    }

    /// `output` lies in one segment, so no address in it wraps around.
    private size_t subdivide(ulong address, ubyte[] output, ulong offset, size_t position,
        size_t piece, scope void delegate(size_t, size_t, ReadStatus) @nogc nothrow lost)
        @nogc nothrow
    {
        auto status = transfer(output, offset);
        if (status == ReadStatus.ok)
            return 0;
        auto first = piece - address % piece;
        if (first >= output.length)
        {
            output[] = 0;
            lost(position, output.length, status);
            return output.length;
        }
        // The boundary nearest below the middle, or else the first.
        auto half = output.length / 2;
        auto split = half > first ? first + (half - first) / piece * piece : first;
        return subdivide(address, output[0 .. split], offset, position, piece, lost)
            + subdivide(address + split, output[split .. $], offset + split, position + split,
                piece, lost);
    }
}

alias KcoreReader = Reader!KernelFile;
