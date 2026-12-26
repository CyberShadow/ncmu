module ncmu.kernel.symbols_test;

version (unittest):
import core.stdc.errno : EINTR, EIO;
import ncmu.kernel.data : KernelDataException;
import ncmu.kernel.symbols;
import std.algorithm : min;
import std.array : array, join, replicate;
import std.exception : assertThrown, collectException;
import std.format : format;
import std.random : Mt19937, uniform;
import std.string : lineSplitter;
import std.typecons : Yes;

/// Serves `data` in chunks of the given sizes, in turn.
private struct FakeFile
{
    const(ubyte)[] data;
    size_t[] chunks = [size_t.max];
    size_t interrupts; // EINTRs before each call that gets through
    ptrdiff_t end;     // what follows the data: 0 or -errno
    size_t interrupted, turn;

    ptrdiff_t read(ubyte[] output) @nogc nothrow
    {
        if (interrupted < interrupts)
        {
            ++interrupted;
            return -EINTR;
        }
        interrupted = 0;
        if (!data.length)
            return end;
        auto count = min(output.length, data.length, chunks[turn++ % $]);
        output[0 .. count] = data[0 .. count];
        data = data[count .. $];
        return count;
    }
}

private FakeFile file(string text)
{
    return FakeFile(cast(const(ubyte)[]) text);
}

private string line(ulong address, string name, char type = 'D')
{
    return format!"%016x %s %s\n"(address, type, name);
}

private immutable wanted = line(0xffffffff_81000010, "vmemmap_base")
    ~ line(0xffffffff_81000020, "super_blocks", 'd')
    ~ line(0xffffffff_81000030, "shm_mnt", 'b')
    ~ line(0xffffffff_8100abcf, "blockdev_superblock", 'B');

private immutable expected = KernelSymbols(0xffffffff_81000010, 0xffffffff_81000020,
    0xffffffff_81000030, 0xffffffff_8100abcf);

/// More than the reader's buffer, with the wanted symbols spread through it.
private string large()
{
    string[] lines;
    foreach (i; 0 .. 400)
    {
        lines ~= line(0x1000 + i, "filler_" ~ replicate("x", i % 37), 't');
        if (i % 90 == 50)
            lines ~= wanted.splitLines[i / 90];
    }
    // Look-alikes, and module symbols of the wanted names.
    lines ~= line(1, "super_blocks_2") ~ line(2, "shm_mn") ~ line(3, "xshm_mnt")
        ~ line(4, "shm_mnt\t[module]") ~ line(0, "super_blocks\t[other]");
    return lines.join;
}

private string[] splitLines(string text)
{
    return text.lineSplitter!(Yes.keepTerminator).array;
}

unittest // The four symbols are found wherever reads cut the lines.
{
    auto text = large;
    assert(text.length > 2 * 4096);
    foreach (chunk; 1 .. 130)
    {
        auto source = file(text);
        source.chunks = [chunk];
        assert(kernelSymbols(source).get == expected);
    }
    foreach (chunk; [511, 1000, 4094, 4095, 4096, 4097, 100_000])
    {
        auto source = file(text);
        source.chunks = [chunk];
        assert(kernelSymbols(source).get == expected);
    }
    auto random = Mt19937(4);
    foreach (trial; 0 .. 100)
    {
        auto source = file(text);
        source.chunks = null;
        foreach (i; 0 .. 31)
            source.chunks ~= uniform(1, uniform(0, 2, random) ? 40 : 5000, random);
        assert(kernelSymbols(source).get == expected);
    }
}

unittest // Module symbols are not the kernel's.
{
    auto source = file(line(5, "a\t[m]") ~ line(6, "a") ~ line(7, "b\t[m]"));
    ulong[1] address;
    assert(findSymbols(source, ["a"], address[]));
    assert(address[0] == 6);
    source = file(line(7, "b\t[m]"));
    assertThrown!KernelDataException(findSymbols(source, ["b"], address[]));
}

unittest // Zero addresses mean that the kernel hides them.
{
    auto source = file(line(0, "vmemmap_base") ~ line(0, "super_blocks") ~ line(0, "shm_mnt")
        ~ line(0, "blockdev_superblock"));
    assert(kernelSymbols(source).isNull);
    // One is enough.
    source = file(wanted.splitLines[0 .. 3].join ~ line(0, "blockdev_superblock"));
    assert(kernelSymbols(source).isNull);
}

unittest // Each symbol must be there exactly once.
{
    foreach (i; 0 .. 4)
    {
        auto lines = wanted.splitLines;
        auto source = file((lines ~ lines[i]).join);
        assertThrown!KernelDataException(kernelSymbols(source));
        source = file((lines[0 .. i] ~ lines[i + 1 .. $]).join);
        assertThrown!KernelDataException(kernelSymbols(source));
    }
    auto source = file("");
    assertThrown!KernelDataException(kernelSymbols(source));
}

unittest // Lines that are not of the kallsyms form are rejected.
{
    foreach (bad; ["\n", "0123456789abcdef\n", "0123456789abcdef T\n", "0123456789abcdef T \n",
            "123456789abcdef T name\n", "00123456789abcdef T name\n",
            "0123456789ABCDEF T name\n", "0123456789abcdeg T name\n",
            " 123456789abcdef T name\n", "0123456789abcdef_T name\n",
            "0123456789abcdef T_name\n", "0x23456789abcdef T name\n",
            "0123456789abcde/ T name\n", "0123456789abcde: T name\n",
            "0123456789abcde` T name\n"])
    {
        auto source = file(wanted ~ bad);
        assertThrown!KernelDataException(kernelSymbols(source));
    }
}

unittest // The last line must end, and no line may be longer than the buffer.
{
    auto source = file(wanted[0 .. $ - 1]);
    assertThrown!KernelDataException(kernelSymbols(source));
    source = file(wanted ~ "0");
    assertThrown!KernelDataException(kernelSymbols(source));

    auto longName = line(1, replicate("n", 600));
    source = file(longName ~ wanted);
    assert(kernelSymbols(source).get == expected);
    foreach (chunk; [size_t(1000), size_t.max])
    {
        source = file(wanted ~ line(1, replicate("n", 5000)));
        source.chunks = [chunk];
        assertThrown!KernelDataException(kernelSymbols(source));
    }
}

unittest // EINTR is retried; another error ends the reading.
{
    auto source = file(large);
    source.chunks = [100];
    source.interrupts = 3;
    assert(kernelSymbols(source).get == expected);
    foreach (text; [string.init, wanted, wanted ~ "partial"])
    {
        source = file(text);
        source.end = -EIO;
        assert(collectException!KernelDataException(kernelSymbols(source)).error == EIO);
    }
}

unittest // Mutated text gives an answer or KernelDataException.
{
    auto original = cast(const(ubyte)[])(line(1, "start") ~ wanted ~ line(2, "a\t[m]")
        ~ line(3, "end"));
    static immutable string pieces = "\n\t 0af9Fgz_[]\0\xff";
    auto random = Mt19937(5);
    size_t values, errors;
    foreach (trial; 0 .. 4000)
    {
        auto text = original.dup;
        foreach (i; 0 .. uniform(1, 4, random))
        {
            immutable at = uniform(0, text.length, random);
            immutable other = uniform(at, text.length, random);
            switch (uniform(0, 6, random))
            {
                case 0:
                    text[at] = pieces[uniform(0, $, random)];
                    break;
                case 1:
                    text[at] ^= 1 << uniform(0, 8, random);
                    break;
                case 2:
                    text = text[0 .. at] ~ text[other .. $];
                    break;
                case 3:
                    text = text[0 .. other] ~ text[at .. $];
                    break;
                case 4:
                    text = text[0 .. at] ~ replicate([ubyte('q')], uniform(0, 5000, random))
                        ~ text[at .. $];
                    break;
                default:
                    text = text[0 .. at + 1];
                    break;
            }
            if (!text.length)
                text = [ubyte('\n')];
        }
        auto source = FakeFile(text, [uniform(1, 200, random)]);
        try
        {
            kernelSymbols(source);
            ++values;
        }
        catch (KernelDataException)
            ++errors;
    }
    assert(values > 200 && errors > 1000);
}
