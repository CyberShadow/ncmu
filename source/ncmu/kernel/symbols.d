/// Addresses of kernel variables from /proc/kallsyms.
module ncmu.kernel.symbols;

import core.stdc.errno : EINTR;
import core.stdc.string : memmove;
import ncmu.kernel.data : KernelDataException;
import std.algorithm : countUntil;
import std.conv : text;
import std.exception : enforce;
import std.typecons : Nullable;

struct KernelSymbols
{
    ulong vmemmapBase, superBlocks, shmMnt, blockdevSuperblock;
}

/// Null if the kernel hides the addresses.
Nullable!KernelSymbols kernelSymbols(File)(ref File file)
{
    static immutable string[4] names =
        ["vmemmap_base", "super_blocks", "shm_mnt", "blockdev_superblock"];
    ulong[names.length] addresses;
    if (!findSymbols(file, names[], addresses[]))
        return Nullable!KernelSymbols.init;
    return Nullable!KernelSymbols(KernelSymbols(addresses[0], addresses[1], addresses[2],
        addresses[3]));
}

/// Set `addresses` to those of the symbols of the kernel itself that have these
/// names, each of which must be there once. Returns false if one is shown as
/// zero, which is how the kernel hides them.
bool findSymbols(File)(ref File file, scope const string[] names, ulong[] addresses)
{
    assert(names.length == addresses.length);
    auto counts = new size_t[names.length];
    bool hidden;

    void take(const(char)[] line)
    {
        // "0123456789abcdef T name", then "\t[module]" for a module's symbol.
        enforce!KernelDataException(line.length > 19 && line[16] == ' ' && line[18] == ' ',
            "kallsyms: malformed line");
        ulong address;
        foreach (digit; line[0 .. 16])
        {
            enforce!KernelDataException(digit >= '0' && digit <= '9' || digit >= 'a' && digit <= 'f',
                "kallsyms: malformed address");
            address = address << 4 | (digit <= '9' ? digit - '0' : digit - 'a' + 10);
        }
        auto name = line[19 .. $];
        auto index = names.countUntil(name);
        if (index < 0)
            return;
        ++counts[index];
        addresses[index] = address;
        hidden |= !address;
    }

    // Longer than any line: names are limited to 511 bytes, modules to 55.
    ubyte[4096] buffer;
    size_t used;
    for (;;)
    {
        auto count = file.read(buffer[used .. $]);
        if (count == -EINTR)
            continue;
        if (count < 0)
            throw new KernelDataException(text("kallsyms: read failed, errno ", -count),
                cast(int) -count);
        if (!count)
            break;
        size_t start;
        foreach (i; used .. used + count)
            if (buffer[i] == '\n')
            {
                take(cast(const(char)[]) buffer[start .. i]);
                start = i + 1;
            }
        used += count - start;
        memmove(buffer.ptr, buffer.ptr + start, used);
    }
    enforce!KernelDataException(!used, "kallsyms: unterminated last line");

    if (hidden)
        return false;
    foreach (i, name; names)
        enforce!KernelDataException(counts[i] == 1,
            text("kallsyms: symbol ", name, counts[i] ? " is ambiguous" : " is missing"));
    return true;
}
