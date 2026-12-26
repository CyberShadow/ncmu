/**
 * A large synthetic machine for the benchmarks: the files, inodes and dentries
 * in its kernel memory, which is made up as it is read, so that none of it is
 * held and what is measured is ncmu's own.
 */
module machine;

import core.stdc.stdio : snprintf;
import ncmu.collect.objects;
import ncmu.kernel.layout;
import std.algorithm : min;
import std.exception : enforce;
import std.format : format;

/// One file in this many has `bigPages` pages, and the others `pagesEach`. Set
/// before the machine is used.
enum bigEvery = 1000;
__gshared size_t files, bigPages = 1024, pagesEach = 4;
/// Files of one directory, and directories of one above.
enum perDirectory = 50, perUpper = 100;
/// One file in this many has a name outside its dentry.
enum longEvery = 16;

// Where things are in the made up memory.
enum ulong base = 0xffff_8000_0000_0000;
enum ulong region = 1UL << 40;
enum ulong metaRegion = base, pageRegion = base + region,
    inodeRegion = base + 2 * region, dentryRegion = base + 3 * region,
    nameRegion = base + 4 * region;
enum inodeStride = 640, dentryStride = 192, nameStride = 128;
enum inlineName = 56, inlineRoom = 40, rootDentry = 0x1000, superblock = 0x100, typeAt = 0x800,
    typeName = 0x900, listHead = 0x10, shmMount = 0x40, blockdev = 0x48;

/// Entries of the one large folder, and folders of the one deep tree.
enum bigEntries = 500_000, chainDepth = 2000;
/// Entries of a folder that has few, of which every tenth is a name that is not
/// there, and of one that has enough to be shown at the usual threshold.
enum fewEntries = 10, manyEntries = 800;
/// Object sizes of the two caches that are walked.
enum dentrySize = 192, inodeSize = 1176;
enum inodeCache = "ext4_inode_cache";

/// Sizes as of a recent kernel.
immutable FileLayout layout = FileLayout(
    PageLayout(64, 24),
    SuperLayout(1408, 0, 16, 40, 32, 72, 80, 88, 8, 16),
    InodeLayout(600, 40, 64, 72, 76, 304, 360, 360, 448),
    DentryLayout(192, 176, 24, 48, 104, 16, 40, 36));

size_t bigFiles() @nogc nothrow
{
    return files / bigEvery;
}

size_t fileFrames() @nogc nothrow
{
    return bigFiles * bigPages + (files - bigFiles) * pagesEach;
}

/// The big files are the first ones.
size_t fileOfFrame(size_t frame) @nogc nothrow
{
    auto big = bigFiles;
    return frame < big * bigPages ? frame / bigPages
        : big + (frame - big * bigPages) / pagesEach;
}

size_t firstFrameOfFile(size_t file) @nogc nothrow
{
    return file < bigFiles ? file * bigPages : bigFiles * bigPages + (file - bigFiles) * pagesEach;
}

ulong mappingOfFile(size_t file) @nogc nothrow
{
    return inodeRegion + file * inodeStride + 360;
}

// Dentries 0 to files - 1 are the files'; then var, data, the upper and the
// lower directories.
size_t lowerDirectories() @nogc nothrow
{
    return (files + perDirectory - 1) / perDirectory;
}

size_t upperDirectories() @nogc nothrow
{
    return (lowerDirectories + perUpper - 1) / perUpper;
}

ulong dentryOf(size_t number) @nogc nothrow
{
    return dentryRegion + number * dentryStride;
}

size_t formatName(char[] output, size_t number) @nogc nothrow
{
    import core.stdc.stdio : snprintf;

    size_t upper = files + 2, lower = upper + upperDirectories;
    int length;
    if (number >= lower)
        length = snprintf(output.ptr, output.length, "q%03zu", (number - lower) % perUpper);
    else if (number >= upper)
        length = snprintf(output.ptr, output.length, "p%03zu", number - upper);
    else if (number >= files)
        length = snprintf(output.ptr, output.length, number == files ? "var" : "data");
    else if (number % longEvery)
        length = snprintf(output.ptr, output.length, "file-%07zu.dat", number);
    else
        length = snprintf(output.ptr, output.length,
            "a-file-with-a-longer-name-as-caches-have-them-%07zu.bin", number);
    return length;
}

void put(T)(ubyte[] output, size_t at, T value) @nogc nothrow
{
    import core.stdc.string : memcpy;

    memcpy(output[at .. at + T.sizeof].ptr, &value, T.sizeof);
}

/// The memory of `Reader`: one segment at `base`.
struct Synthetic
{
    int open(const(char)*) @nogc nothrow
    {
        return 0;
    }

    ptrdiff_t readAt(ubyte[] output, ulong offset) @nogc nothrow
    {
        auto address = base + offset;
        output[] = 0;
        switch ((address - base) / region)
        {
            case 0: meta(address - metaRegion, output); break;
            case 1: pages(address - pageRegion, output); break;
            case 2: inode((address - inodeRegion) / inodeStride, output); break;
            case 3: dentry((address - dentryRegion) / dentryStride, output); break;
            case 4:
            {
                char[nameStride] name = 0;
                formatName(name[], (address - nameRegion) / nameStride);
                output[] = cast(ubyte[]) name[0 .. output.length];
                break;
            }
            default: return -14;
        }
        return output.length;
    }

    /// The list of one filesystem, its root dentry and type.
    private static void meta(ulong at, ubyte[] output) @nogc nothrow
    {
        ubyte[0x2000] image = 0;
        auto bytes = image[];
        auto list = metaRegion + superblock + layout.super_.list;
        put(bytes, listHead, list);
        put(bytes, superblock + layout.super_.list, metaRegion + listHead);
        put(bytes, superblock + layout.super_.list + 8, metaRegion + listHead);
        put(bytes, superblock + layout.super_.dev, 8u << 20 | 1);
        bytes[superblock + layout.super_.id .. superblock + layout.super_.id + 4]
            = cast(const(ubyte)[]) "sda1";
        put(bytes, superblock + layout.super_.type, metaRegion + typeAt);
        put(bytes, typeAt + layout.super_.typeName, metaRegion + typeName);
        bytes[typeName .. typeName + 4] = cast(const(ubyte)[]) "ext4";
        put(bytes, superblock + layout.super_.root, metaRegion + rootDentry);
        put(bytes, rootDentry + layout.dentry.parent, metaRegion + rootDentry);
        output[] = bytes[cast(size_t) at .. cast(size_t) at + output.length];
    }

    private static void pages(ulong at, ubyte[] output) @nogc nothrow
    {
        auto frame = at / layout.page.size;
        for (size_t i; i < output.length; i += layout.page.size, ++frame)
        {
            // Frame 0 is not of the scan's range.
            auto index = frame - 1;
            if (frame && index < fileFrames)
                put(output, i + layout.page.mapping, mappingOfFile(fileOfFrame(index)));
        }
    }

    private static void inode(size_t number, ubyte[] output) @nogc nothrow
    {
        auto address = inodeRegion + number * inodeStride;
        put(output, layout.inode.sb, metaRegion + superblock);
        put(output, layout.inode.ino, ulong(number + 100));
        put(output, layout.inode.nlink, 1u);
        put(output, layout.inode.generation, 7u);
        put(output, layout.inode.aliases, dentryOf(number) + layout.dentry.alias_);
        put(output, layout.inode.host, address);
        put(output, layout.inode.nrpages, 1UL);
    }

    private static void dentry(size_t number, ubyte[] output) @nogc nothrow
    {
        size_t upper = files + 2, lower = upper + upperDirectories;
        auto address = dentryOf(number);
        ulong parent = number >= lower ? dentryOf(upper + (number - lower) / perUpper)
            : number >= upper ? dentryOf(files + 1)
            : number == files + 1 ? dentryOf(files)
            : number == files ? metaRegion + rootDentry
            : dentryOf(lower + number / perDirectory);
        put(output, layout.dentry.parent, parent);
        put(output, layout.dentry.sb, metaRegion + superblock);
        put(output, layout.dentry.hashPprev, address);
        if (number < files)
        {
            put(output, layout.dentry.inode, inodeRegion + number * inodeStride);
            put(output, layout.dentry.alias_ + 8,
                inodeRegion + number * inodeStride + layout.inode.aliases);
        }
        char[nameStride] name = 0;
        auto length = formatName(name[], number);
        put(output, layout.dentry.nameLength, cast(uint) length);
        if (length < inlineRoom)
        {
            put(output, layout.dentry.name, address + inlineName);
            output[inlineName .. inlineName + length] = cast(ubyte[]) name[0 .. length];
        }
        else
            put(output, layout.dentry.name, nameRegion + number * nameStride);
    }
}

/// The made-up folders: the ones the files are in, one large folder, one deep
/// tree, and others that make up the number of dentries.
enum Kind : ubyte { root, var, data, upper, lower, big, chain, others, few, many }

struct Handle
{
    Kind kind;
    uint index;
}

/// Folders of each of the two sizes among the others.
struct Others
{
    size_t few, many;
}

/// As many as it takes to come to `dentries`: half of what is left after the
/// rest in folders of each size.
Others othersFor(size_t dentries)
{
    immutable fixed = 4 + 1 + upperDirectories + lowerDirectories + files + bigEntries
        + 2 * chainDepth;
    enforce(dentries > fixed, format("At least %s dentries are needed", fixed));
    immutable half = (dentries - fixed) / 2;
    return Others(half / (fewEntries + 1), half / (manyEntries + 1));
}

size_t entriesOf(Handle folder, Others others) @nogc nothrow
{
    final switch (folder.kind)
    {
        case Kind.root: return 4;
        case Kind.var: return 1;
        case Kind.data: return upperDirectories;
        case Kind.upper:
            return min(size_t(perUpper), lowerDirectories - folder.index * perUpper);
        case Kind.lower:
            return min(size_t(perDirectory), files - folder.index * perDirectory);
        case Kind.big: return bigEntries;
        case Kind.chain: return folder.index + 1 < chainDepth ? 2 : 1;
        case Kind.others: return others.few + others.many;
        case Kind.few: return fewEntries;
        case Kind.many: return manyEntries;
    }
}

/// The dentries, and those of them that count an inode.
struct Totals
{
    size_t dentries, positive;
}

Totals totalsOf(Others others)
{
    Totals result = Totals(1, 1);
    void add(Handle folder)
    {
        immutable entries = entriesOf(folder, others);
        immutable negative = folder.kind == Kind.few ? entries / 10 : 0;
        result.dentries += entries;
        result.positive += entries - negative;
    }
    add(Handle(Kind.root));
    add(Handle(Kind.var));
    add(Handle(Kind.data));
    add(Handle(Kind.big));
    add(Handle(Kind.others));
    foreach (i; 0 .. upperDirectories)
        add(Handle(Kind.upper, cast(uint) i));
    foreach (i; 0 .. lowerDirectories)
        add(Handle(Kind.lower, cast(uint) i));
    foreach (i; 0 .. chainDepth)
        add(Handle(Kind.chain, i));
    foreach (i; 0 .. others.few)
        add(Handle(Kind.few, cast(uint) i));
    foreach (i; 0 .. others.many)
        add(Handle(Kind.many, cast(uint) i));
    return result;
}

/// The made-up lists of one filesystem, as `walkObjects` takes them.
struct Objects
{
    alias Handle = .Handle;
    struct InodeCursor
    {
        size_t at;
    }
    struct RootCursor
    {
        bool given;
    }
    struct ChildCursor
    {
        Handle folder;
        size_t at;
    }

    Others others;
    size_t inodeCount, positive;
    private char[16] name;

    InodeCursor inodes(size_t) @nogc nothrow
    {
        return InodeCursor();
    }

    WalkStep nextInode(ref InodeCursor cursor, out ListedInode inode) @nogc nothrow
    {
        if (cursor.at == inodeCount)
            return WalkStep.end;
        inode.aliased = cursor.at++ < positive;
        return WalkStep.item;
    }

    RootCursor roots(size_t) @nogc nothrow
    {
        return RootCursor();
    }

    WalkStep nextRoot(ref RootCursor cursor, out WalkRoot!Handle root) @nogc nothrow
    {
        if (cursor.given)
            return WalkStep.end;
        cursor.given = true;
        root.entry = WalkEntry!Handle(true, true, Handle(Kind.root));
        return WalkStep.item;
    }

    ChildCursor children(Handle folder) @nogc nothrow
    {
        return ChildCursor(folder);
    }

    WalkStep nextChild(ref ChildCursor cursor, out WalkEntry!Handle entry) @nogc nothrow
    {
        immutable folder = cursor.folder;
        if (cursor.at == entriesOf(folder, others))
            return WalkStep.end;
        immutable at = cursor.at++;
        entry.counted = true;
        // A leaf, unless a folder is named below.
        void below(Kind kind, size_t index, const(char)* pattern, size_t number)
        {
            entry.hasChildren = true;
            entry.handle = Handle(kind, cast(uint) index);
            entry.name = name[0 .. snprintf(name.ptr, name.length, pattern, number)];
        }
        final switch (folder.kind)
        {
            case Kind.root:
                static immutable kinds = [Kind.var, Kind.big, Kind.chain, Kind.others];
                static immutable patterns = ["var", "big", "deep", "others"];
                below(kinds[at], 0, patterns[at].ptr, 0);
                break;
            case Kind.var:
                below(Kind.data, 0, "data", 0);
                break;
            case Kind.data:
                below(Kind.upper, at, "p%03zu", at);
                break;
            case Kind.upper:
                below(Kind.lower, folder.index * perUpper + at, "q%03zu", at);
                break;
            case Kind.chain:
                if (at == 1)
                    below(Kind.chain, folder.index + 1, "d", 0);
                break;
            case Kind.others:
                if (at < others.few)
                    below(Kind.few, at, "few%zu", at);
                else
                    below(Kind.many, at - others.few, "many%zu", at - others.few);
                break;
            case Kind.few:
                entry.counted = at % 10 != 9;
                break;
            case Kind.lower, Kind.big, Kind.many:
                break;
        }
        return WalkStep.item;
    }

    bool unchanged(Handle, const(char)[]) @nogc nothrow
    {
        return true;
    }
}
