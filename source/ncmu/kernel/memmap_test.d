module ncmu.kernel.memmap_test;

version (unittest):
import core.stdc.errno : EFAULT, EIO;
import ncmu.kernel.image_test : KernelImage;
import ncmu.kernel.kcore : Reader;
import ncmu.kernel.kcore_test : Fault, FakeFile, openOn;
import ncmu.kernel.layout : PageLayout;
import ncmu.kernel.memmap;
import std.algorithm : max, min;
import std.format : format;
import std.random : Mt19937, uniform;

private ulong mappingOf(ulong frame)
{
    return 0xffff_8881_0000_0000 + 8 * frame;
}

unittest // Words are those of struct page, or say that they could not be read.
{
    auto random = Mt19937(3);
    size_t unread, read;
    foreach (trial; 0 .. 400)
    {
        // Sizes that do and do not divide the pieces that reads are cut into.
        immutable layout = PageLayout([64u, 72, 80][trial % 3], 24);
        enum frames = 700;
        auto image = KernelImage.create();
        auto vmemmap = image.allocate(frames * layout.size);
        foreach (frame; 0 .. frames)
            image.put(vmemmap + frame * layout.size + layout.mapping, mappingOf(frame));
        auto disk = image.disk();
        Reader!FakeFile reader;
        openOn(reader, &disk);

        ulong[2][] bad;
        foreach (i; 0 .. uniform(0, 4, random))
        {
            auto at = vmemmap + uniform(0, frames * layout.size, random);
            auto length = uniform(1, 9000, random);
            disk.faults ~= KernelImage.fault(at, length,
                [ptrdiff_t(-EFAULT), -EIO][uniform(0, 2, random)]);
            bad ~= [at, at + length];
        }
        auto memmap = Memmap!FakeFile(&reader, vmemmap, layout,
            new ubyte[frames * layout.size]);
        immutable first = uniform(0, frames - 1, random);
        auto words = new ulong[uniform(1, frames - first, random)];
        memmap.read(first, words);
        /// Whether a fault touches what is read of the aligned piece that holds
        /// `address`.
        bool lost(ulong address)
        {
            auto piece = address & ~4095UL;
            auto from = max(piece, vmemmap + first * layout.size);
            auto to = min(piece + 4096, vmemmap + (first + words.length) * layout.size);
            foreach (range; bad)
                if (range[0] < to && range[1] > from)
                    return true;
            return false;
        }
        foreach (i, word; words)
        {
            auto start = vmemmap + (first + i) * layout.size;
            auto context = format("trial %s frame %s", trial, first + i);
            assert(word == unreadMapping || word == mappingOf(first + i), context);
            if (lost(start + layout.mapping))
                assert(word == unreadMapping, context);
            else if (!lost(start) && !lost(start + layout.size - 1))
                assert(word == mappingOf(first + i), context);
            ++(word == unreadMapping ? unread : read);
        }
        assert(disk.calls <= 2 * (words.length * layout.size / 4096 + 2), context(disk.calls));
    }
    assert(unread > 1000 && read > 1000);
}

private string context(size_t calls)
{
    return format("%s reads", calls);
}

unittest // Frames without a struct page in memory are unread.
{
    auto image = KernelImage.create();
    immutable layout = PageLayout(64, 24);
    auto vmemmap = image.allocate(4 * layout.size);
    auto disk = image.disk();
    Reader!FakeFile reader;
    openOn(reader, &disk);
    auto memmap = Memmap!FakeFile(&reader, vmemmap, layout, new ubyte[8 * layout.size]);
    auto words = new ulong[8];
    words[] = 1;
    // The first four have one, of zeros; the rest of the range is in no segment.
    memmap.read(0, words);
    foreach (word; words[0 .. 4])
        assert(word == 0);
    assert(words[4 .. 8] == [unreadMapping, unreadMapping, unreadMapping, unreadMapping]);

    words[] = 1;
    memmap.read(1 << 20, words);
    foreach (word; words)
        assert(word == unreadMapping);
}
