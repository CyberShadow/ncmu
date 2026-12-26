module ncmu.collect.processes_test;

version (unittest):
import core.exception : AssertError;
import core.stdc.errno : EINTR, EIO, ENOMEM, ENOTTY, ESRCH;
import ncmu.collect.processes;
import ncmu.collect.system : MapsLine, makeDevice, pageBytes;
import std.algorithm : min;
import std.exception : assertThrown;

private enum present = 1UL << 63, swapped = 1UL << 62;

private struct Read
{
    ulong page, words;
}

/// An address space of page numbers, as the kernel answers for it.
private struct Space
{
    /// Words of the pages that have one.
    ulong[ulong] words;
    size_t mostWords = size_t.max;
    /// Calls until the address space is gone.
    int life = int.max;
    /// Linux 7.3 says so from PAGEMAP_SCAN; 6.18 finds nothing.
    bool scanSaysGone;
    int scanError, readError;
    size_t readErrorAfter;
    bool stuck, interrupted;
    Read[] reads;
    ulong[2][] scans;

    long scan(ref ScanArguments arguments)
    {
        scans ~= [arguments.start / pageBytes, arguments.end / pageBytes];
        if (scanError)
            return -scanError;
        auto ranges = (cast(PageRegion*) arguments.vec)[0 .. cast(size_t) arguments.vecLength];
        arguments.walkEnd = arguments.end;
        if (stuck)
        {
            arguments.walkEnd = arguments.start;
            return 0;
        }
        if (life-- <= 0)
            return scanSaysGone ? -ESRCH : 0;
        size_t count;
        ulong matched;
        foreach (page; arguments.start / pageBytes .. arguments.end / pageBytes)
        {
            if (!(words.get(page, 0) & (present | swapped)))
                continue;
            auto address = page * pageBytes;
            if (count && ranges[count - 1].end == address)
                ranges[count - 1].end += pageBytes;
            else if (count < ranges.length)
                ranges[count++] = PageRegion(address, address + pageBytes);
            else
            {
                arguments.walkEnd = address;
                break;
            }
            if (++matched == arguments.maxPages)
            {
                arguments.walkEnd = address + pageBytes;
                break;
            }
        }
        return count;
    }

    long read(ulong[] buffer, ulong page)
    {
        if (interrupted)
        {
            interrupted = false;
            return -EINTR;
        }
        if (readError && reads.length >= readErrorAfter)
            return -readError;
        if (life-- <= 0)
            return 0;
        auto count = min(buffer.length, mostWords);
        foreach (i, ref word; buffer[0 .. count])
            word = words.get(page + i, 0);
        reads ~= Read(page, count);
        return count * ulong.sizeof;
    }
}

/// The words with a page or swap slot that were given out, and the result.
private struct Seen
{
    ulong[ulong] words;
    ReadResult result;
}

private Seen readAll(ref Space space, ulong firstPage, ulong pages, bool full = false,
    size_t ranges = 8, size_t buffer = 16, ulong windowPages = 1000)
{
    auto regions = new PageRegion[ranges];
    auto words = new ulong[buffer];
    auto found = new ulong[cast(size_t) pages];
    void emit(ulong address, const(ulong)[] part) @nogc nothrow
    {
        foreach (i, word; part)
            if (word & (present | swapped))
            {
                auto page = address / pageBytes + i;
                assert(page >= firstPage && page < firstPage + pages);
                assert(!found[cast(size_t)(page - firstPage)], "A page was read twice");
                found[cast(size_t)(page - firstPage)] = word;
            }
    }
    Seen seen;
    seen.result = readPagemapRange(space, firstPage * pageBytes, (firstPage + pages) * pageBytes,
        full, regions, words, windowPages * pageBytes, &emit);
    foreach (i, word; found)
        if (word)
            seen.words[firstPage + i] = word;
    return seen;
}

private Space space(const ulong[] pages)
{
    Space result;
    foreach (page; pages)
        result.words[page] = (page % 2 ? present : swapped) | page;
    return result;
}

unittest // Windows, a full vector and an end inside a window give every entry once.
{
    // Alternating pages: each is a range of its own.
    ulong[] pages;
    foreach (page; 0 .. 100)
        pages ~= 1000 + 2 * page;
    foreach (ranges; [size_t(1), 3, 1000])
        foreach (window; [1UL, 7, 64, 1000])
            foreach (buffer; [size_t(1), 5, 4096])
            {
                auto all = space(pages);
                auto seen = readAll(all, 990, 250, false, ranges, buffer, window);
                assert(seen.result.status == ReadStatus.complete);
                assert(seen.words == all.words);
                assert(all.scans[$ - 1][1] == 1240);
                assert(all.scans[0][1] - all.scans[0][0] <= window);
            }
}

unittest // Empty virtual space grows the window without growing the buffers.
{
    struct Empty
    {
        size_t calls;

        long scan(ref ScanArguments arguments)
        {
            ++calls;
            arguments.walkEnd = arguments.end;
            return 0;
        }

        long read(ulong[], ulong)
        {
            assert(false, "An empty scan must not read pagemap words");
        }
    }

    Empty empty;
    PageRegion[1] region;
    ulong[1] word;
    void emit(ulong, const(ulong)[]) @nogc nothrow {}
    enum span = 64UL << 50;
    assert(readPagemapRange(empty, 0, span, false, region[], word[], scanWindow,
        &emit).status == ReadStatus.complete);
    assert(empty.calls < 66_000);

    empty.calls = 0;
    bool cancel() @nogc nothrow { return empty.calls == 2; }
    assert(readPagemapRange(empty, 0, span, false, region[], word[], scanWindow,
        &emit, &cancel).status == ReadStatus.failed);
    assert(empty.calls == 2);
}

unittest // A grown window resumes after the last page returned at maxPages.
{
    auto all = space([4, 5, 6, 7, 10, 11]);
    auto seen = readAll(all, 0, 24, false, 8, 16, 4);
    assert(seen.result.status == ReadStatus.complete && seen.words == all.words);
    assert(all.scans == [[0UL, 4], [4UL, 12], [8UL, 12], [12UL, 16], [16UL, 24]]);
}

unittest // Near ranges are read in one call, far ones are not.
{
    auto two = space([10, 20, 200]);
    auto seen = readAll(two, 0, 300, false, 8, 4096);
    assert(seen.words == two.words);
    assert(two.reads == [Read(10, 11), Read(200, 1)]);
    // The words between them were read, and name nothing.
    assert(two.scans == [[0UL, 300]]);
}

unittest // Scanning across actual piece cuts finds the same words as a full read.
{
    import std.random : Mt19937, uniform;

    enum piecePages = (1UL << 30) / pageBytes;
    auto random = Mt19937(0x73962);
    foreach (i; 0 .. 4)
    {
        immutable first = uniform(1UL, 1024UL, random);
        immutable pages = 2 * piecePages + uniform(2UL, 256UL, random);
        ulong[] populated = [first, first + pages - 1];
        foreach (cut; [first + piecePages, first + 2 * piecePages])
            populated ~= [cut - 1, cut];
        foreach (j; 0 .. 512)
            populated ~= uniform(first, first + pages, random);

        auto full = space(populated);
        auto expected = readAll(full, first, pages, true, 8, 8192);
        assert(expected.result.status == ReadStatus.complete);
        assert(expected.words == full.words);

        auto scanned = space(populated);
        ulong[ulong] words;
        auto pieces = splitTestMapping(first * pageBytes, (first + pages) * pageBytes);
        assert(pieces.length == 3);
        foreach (bounds; pieces)
        {
            auto seen = readAll(scanned, bounds[0] / pageBytes, (bounds[1] - bounds[0]) / pageBytes,
                false, 8, 8192);
            assert(seen.result.status == ReadStatus.complete);
            foreach (page, word; seen.words)
            {
                assert(!(page in words), "A page was read by two pieces");
                words[page] = word;
            }
        }
        assert(words == expected.words);
    }
}

unittest // Nothing populated means no read.
{
    auto empty = space([]);
    auto seen = readAll(empty, 0, 5000);
    assert(seen.result.status == ReadStatus.complete && !empty.reads.length);
    assert(empty.scans.length == 3);
}

unittest // Short and interrupted reads are continued.
{
    auto all = space([1, 2, 3, 4, 5, 6, 7]);
    all.mostWords = 2;
    all.interrupted = true;
    auto seen = readAll(all, 0, 10);
    assert(seen.result.status == ReadStatus.complete && seen.words == all.words);
    assert(all.reads.length == 4);
}

unittest // A walk that makes no progress is a failed check.
{
    auto all = space([1]);
    all.stuck = true;
    assertThrown!AssertError(readAll(all, 0, 10));
}

unittest // An exit or exec while reading ends the range as gone.
{
    // In a read: the pagemap is at its end.
    foreach (life; 1 .. 4)
    {
        auto all = space([1, 2, 200, 400]);
        all.life = life;
        all.mostWords = 1;
        assert(readAll(all, 0, 500).result.status == ReadStatus.gone);
    }
    // Before the first call: kernels differ in what the scan then says.
    foreach (says; [false, true])
    {
        auto all = space([1]);
        all.life = 0;
        all.scanSaysGone = says;
        auto seen = readAll(all, 0, 10);
        // Where the scan only finds nothing, the reader asks by reading.
        assert(seen.result.status == (says ? ReadStatus.gone : ReadStatus.complete));
        assert(!seen.words.length);
    }
    auto all = space([1]);
    all.life = 0;
    assert(readAll(all, 0, 10, true).result.status == ReadStatus.gone);
}

unittest // Without PAGEMAP_SCAN, or when asked, every word is read.
{
    foreach (full; [false, true])
    {
        auto all = space([3, 500, 2999]);
        all.scanError = full ? 0 : ENOTTY;
        auto seen = readAll(all, 0, 3000, full, 8, 100);
        assert(seen.result.status == ReadStatus.complete && seen.words == all.words);
        assert(all.reads.length == 30 && all.scans.length == !full);
    }
}

unittest // Other errors are reported.
{
    foreach (error; [EIO, ENOMEM])
    {
        auto all = space([1]);
        all.scanError = error;
        assert(readAll(all, 0, 10).result == ReadResult(ReadStatus.failed, error));
        all.scanError = 0;
        all.readError = error;
        assert(readAll(all, 0, 10).result == ReadResult(ReadStatus.failed, error));
        assert(readAll(all, 0, 1, true).result == ReadResult(ReadStatus.failed, error));
    }
    auto partial = space([1, 150]);
    partial.readError = ENOMEM;
    partial.readErrorAfter = 1;
    auto seen = readAll(partial, 0, 200);
    assert(seen.result == ReadResult(ReadStatus.failed, ENOMEM));
    assert(seen.words == [1UL: partial.words[1]]);
}

unittest // Mapping names are taken as they are; the gate page is no mapping.
{
    auto maps = "00400000-00452000 r-xp 00000000 08:02 173521      /usr/bin/my program (deleted)\n" ~
        "00600000-00601000 rw-p 00000000 00:00 0 \n" ~
        "00700000-00701000 rw-p 00000000 00:00 0                   [heap]\n" ~
        "7f0000000000-7f0000001000 r--s 00000000 103:05 7    /tmp/a\\012b \x1b[2J\xff\n" ~
        "7ffd00000000-7ffd00021000 rw-p 00000000 00:00 0           [stack]\n" ~
        "ffffffffff600000-ffffffffff601000 --xp 00000000 00:00 0   [vsyscall]\n";
    MapsLine[] seen;
    eachMapping(maps, (ref const MapsLine mapping) { seen ~= mapping; });
    assert(seen.length == 5);
    assert(seen[0] == MapsLine(0x400000, 0x452000, makeDevice(8, 2), 173521,
        "/usr/bin/my program (deleted)"));
    assert(seen[1] == MapsLine(0x600000, 0x601000, 0, 0, ""));
    assert(seen[2].name == "[heap]" && seen[4].name == "[stack]");
    assert(seen[3] == MapsLine(0x7f0000000000, 0x7f0000001000, makeDevice(0x103, 5), 7,
        "/tmp/a\\012b \x1b[2J\xff"));
}

unittest // An address that maps gives twice is taken once.
{
    // As when two mappings merge while the file is read.
    auto maps = "1000-3000 rw-p 00000000 00:00 0 \n" ~
        "2000-5000 rw-p 00000000 00:00 0 \n" ~
        "4000-5000 rw-p 00000000 00:00 0 \n" ~
        "1000-6000 rw-p 00000000 00:00 0 \n";
    ulong[2][] seen;
    eachMapping(maps, (ref const MapsLine mapping) { seen ~= [mapping.start, mapping.end]; });
    assert(seen == [[0x1000UL, 0x3000UL], [0x3000UL, 0x5000UL], [0x5000UL, 0x6000UL]]);
}

unittest // What tells an exec apart in stat.
{
    import std.array : join, replicate;
    import std.conv : to;

    string stat(size_t changed = 0, string value = "1")
    {
        auto fields = ["S"] ~ replicate(["1"], 49);
        if (changed)
            fields[changed - 3] = value;
        return "7 (a) b) " ~ fields.join(" ");
    }
    assert(sameAddressSpace(stat, stat));
    foreach (field; [26, 27, 28, 45, 46, 47, 48, 49, 50, 51])
        assert(!sameAddressSpace(stat, stat(field, "2")), field.to!string);
    // Of the flags only the one that an exec clears counts.
    assert(!sameAddressSpace(stat, stat(9, "65")));
    assert(sameAddressSpace(stat, stat(9, "5")));
    // The state and the times change all the time.
    assert(sameAddressSpace(stat, stat(14, "900")));
}
