module ncmu.kernel.probe_test;

version (unittest):
import core.stdc.errno : EISDIR, ELOOP;
import core.sys.posix.stdlib : mkdtemp;
import core.sys.posix.unistd : getuid;
import ncmu.kernel.btf_test : BtfBuilder, Member;
import ncmu.kernel.data : fourLevelKernelFloor, kernelAddressFloor, KernelDataException;
import ncmu.kernel.kcore : KcoreReader, ReadStatus;
import ncmu.kernel.kcore_test : elfImage, Load;
import ncmu.kernel.probe;
import ncmu.kernel.symbols : KernelSymbols;
import std.algorithm : canFind, startsWith;
import std.exception : assertThrown, collectException, enforce;
import std.file : mkdir, remove, rmdir, rmdirRecurse, setAttributes, symlink,
    tempDir, write;
import std.format : format;
import std.path : buildPath;
import std.string : fromStringz;
import std.uni : toLower;

private string symbolLines(ulong address)
{
    string result;
    foreach (i, name; ["vmemmap_base", "super_blocks", "shm_mnt", "blockdev_superblock"])
        result ~= format!"%016x D %s\n"(address ? address + i : 0, name);
    return result;
}

private BtfBuilder baseTypes(bool btrfsBuiltIn)
{
    auto b = BtfBuilder.create();
    immutable int_ = b.integer("int", 4);
    b.structure("super_block", 8, Member("s_dev", int_, 0));
    if (btrfsBuiltIn)
        b.structure("btrfs_inode", 16, Member("flags", int_, 0));
    return b;
}

private ubyte[] btrfsTypes()
{
    auto base = baseTypes(false);
    auto b = base.split();
    b.structure("btrfs_inode", 32, Member("flags", 1, 64));
    return b.data;
}

/// A kernel in a temporary directory, with no file yet.
private struct Files
{
    string directory;
    KernelPaths paths;

    static Files create()
    {
        auto name = (buildPath(tempDir, "ncmu-probe-XXXXXX") ~ '\0').dup;
        enforce(mkdtemp(name.ptr), "mkdtemp failed");
        Files result;
        result.directory = name[0 .. $ - 1].idup;
        result.paths = KernelPaths(buildPath(result.directory, "kcore"),
            buildPath(result.directory, "kallsyms"), buildPath(result.directory, "vmlinux"),
            buildPath(result.directory, "btrfs"));
        return result;
    }

    /// All that a kernel with the Btrfs module loaded has.
    void fill()
    {
        auto core = elfImage([Load(0xffff_8880_0000_1000UL, 4, 64 + 56)]) ~ cast(ubyte[])[1, 2, 3, 4];
        write(paths.kcore, core);
        write(paths.kallsyms, symbolLines(0xffffffff_81000000));
        write(paths.btf, baseTypes(false).data);
        write(paths.btrfsBtf, btrfsTypes);
    }
}

unittest // With everything there, what reading needs is returned.
{
    auto files = Files.create();
    scope(exit) rmdirRecurse(files.directory);
    files.fill();

    auto result = probe(files.paths);
    assert(result.access == Access.ok);
    auto kernel = result.kernel;
    assert(kernel.kcore.path.fromStringz == files.paths.kcore);
    assert(kernel.symbols == KernelSymbols(0xffffffff_81000000, 0xffffffff_81000001,
        0xffffffff_81000002, 0xffffffff_81000003));
    assert(kernel.btf.structSize("super_block").get == 8);
    assert(kernel.btf.structSize("btrfs_inode").isNull);

    // The layout opens a real reader.
    KcoreReader reader;
    assert(reader.open(kernel.kcore) == 0);
    ubyte[4] value;
    assert(reader.read(0xffff_8880_0000_1000UL, value[]) == ReadStatus.ok);
    assert(value == [1, 2, 3, 4]);
}

unittest // The Btrfs types are a module's, the kernel's own, or absent.
{
    auto files = Files.create();
    scope(exit) rmdirRecurse(files.directory);
    files.fill();

    auto kernel = probe(files.paths).kernel;
    assert(kernel.btrfs !is kernel.btf);
    assert(kernel.btrfs.structSize("btrfs_inode").get == 32);
    assert(kernel.btrfs.field("btrfs_inode", "flags").get.offset == 8);
    assert(kernel.btrfs.structSize("super_block").get == 8);

    remove(files.paths.btrfsBtf);
    auto result = probe(files.paths);
    assert(result.access == Access.ok);
    assert(result.kernel.btrfs is null);

    write(files.paths.btf, baseTypes(true).data);
    kernel = probe(files.paths).kernel;
    assert(kernel.btrfs is kernel.btf);
    assert(kernel.btrfs.structSize("btrfs_inode").get == 16);
}

unittest // Each thing missing has its reason, checked in a fixed order.
{
    auto files = Files.create();
    scope(exit) rmdirRecurse(files.directory);

    // Nothing at all.
    assert(probe(files.paths).access == Access.noKcore);
    // Everything but kcore.
    files.fill();
    remove(files.paths.kcore);
    assert(probe(files.paths).access == Access.noKcore);
    // Masked by an empty file.
    write(files.paths.kcore, "");
    assert(probe(files.paths).access == Access.noKcore);

    // No BTF, whether or not there are symbols.
    files.fill();
    remove(files.paths.btf);
    assert(probe(files.paths).access == Access.noBtf);
    remove(files.paths.kallsyms);
    assert(probe(files.paths).access == Access.noBtf);
    write(files.paths.btf, "");
    assert(probe(files.paths).access == Access.noBtf);

    // Only the symbols are missing or hidden.
    files.fill();
    remove(files.paths.kallsyms);
    assert(probe(files.paths).access == Access.hiddenSymbols);
    write(files.paths.kallsyms, symbolLines(0));
    assert(probe(files.paths).access == Access.hiddenSymbols);
}

unittest // A kcore that may not be opened is denied, before anything else.
{
    if (getuid() == 0)
        return; // root opens it anyway
    auto files = Files.create();
    scope(exit) rmdirRecurse(files.directory);
    write(files.paths.kcore, "");
    setAttributes(files.paths.kcore, 0x8000); // a regular file of mode 000
    assert(probe(files.paths).access == Access.denied);
}

unittest // A refusal of any of the files is `denied`.
{
    if (getuid() == 0)
        return; // root opens them anyway
    auto files = Files.create();
    scope(exit) rmdirRecurse(files.directory);

    foreach (path; [files.paths.btf, files.paths.btrfsBtf, files.paths.kallsyms])
    {
        files.fill();
        setAttributes(path, 0x8000); // a regular file of mode 000
        assert(probe(files.paths).access == Access.denied);
        remove(path);
    }
}

unittest // Any other failure to read one of the files is an error.
{
    auto files = Files.create();
    scope(exit) rmdirRecurse(files.directory);

    foreach (path; [files.paths.kcore, files.paths.btf, files.paths.btrfsBtf,
            files.paths.kallsyms])
    {
        files.fill();
        remove(path);
        mkdir(path); // opens, and reading it fails with EISDIR
        assert(collectException!KernelDataException(probe(files.paths)).error == EISDIR);
        rmdir(path);
    }
}

unittest // Messages may be shown, so they name no path and no banned word.
{
    auto files = Files.create();
    scope(exit) rmdirRecurse(files.directory);

    void check(string path, string prefix, void delegate(string) spoil, int error)
    {
        files.fill();
        remove(path);
        spoil(path);
        auto failure = collectException!KernelDataException(probe(files.paths));
        assert(failure.error == error);
        assert(failure.msg.startsWith(prefix), failure.msg);
        foreach (word; ["census", "budget", "kcore", "pfn"])
            assert(!failure.msg.toLower.canFind(word), failure.msg);
        remove(path);
    }

    foreach (path, prefix; [files.paths.kcore : "kernel memory: ", files.paths.btf : "BTF: ",
            files.paths.btrfsBtf : "BTF: ", files.paths.kallsyms : "kallsyms: "])
        check(path, prefix, (p) { symlink(p, p); }, ELOOP);
}

unittest // What is there but wrong is an error, not a reason.
{
    auto files = Files.create();
    scope(exit) rmdirRecurse(files.directory);

    foreach (path; [files.paths.kcore, files.paths.btf, files.paths.btrfsBtf,
            files.paths.kallsyms])
    {
        files.fill();
        write(path, "garbage\n");
        assertThrown!KernelDataException(probe(files.paths));
    }
    files.fill();
    write(files.paths.kallsyms, "");
    assertThrown!KernelDataException(probe(files.paths));
}

unittest // Five-level paging is reported from the segment addresses; four-level is not.
{
    auto files = Files.create();
    scope(exit) rmdirRecurse(files.directory);
    files.fill();

    // Five-level paging puts the direct map and vmemmap below the four-level half.
    foreach (low; [kernelAddressFloor, 0xff11_0000_0000_0000UL, 0xffd4_0000_0000_0000UL,
            fourLevelKernelFloor - 0x1000])
    {
        auto core = elfImage([
            Load(low, 4, 64 + 2 * 56),
            Load(0xffff_ffff_8100_0000UL, 4, 64 + 2 * 56 + 4)
        ]) ~ cast(ubyte[])[1, 2, 3, 4, 5, 6, 7, 8];
        write(files.paths.kcore, core);
        assert(probe(files.paths).access == Access.fiveLevelPaging);
    }

    // Segment order in the ELF header does not matter.
    auto reversed = elfImage([
        Load(0xffff_ffff_8100_0000UL, 4, 64 + 2 * 56),
        Load(0xff11_0000_0000_0000UL, 4, 64 + 2 * 56 + 4)
    ]) ~ cast(ubyte[])[1, 2, 3, 4, 5, 6, 7, 8];
    write(files.paths.kcore, reversed);
    assert(probe(files.paths).access == Access.fiveLevelPaging);

    // Segments starting at or above the four-level kernel half are accepted.
    foreach (high; [fourLevelKernelFloor, 0xffff_8880_0000_0000UL])
    {
        auto core = elfImage([
            Load(high, 4, 64 + 2 * 56),
            Load(0xffff_ffff_8100_0000UL, 4, 64 + 2 * 56 + 4)
        ]) ~ cast(ubyte[])[1, 2, 3, 4, 5, 6, 7, 8];
        write(files.paths.kcore, core);
        assert(probe(files.paths).access == Access.ok);
    }
}
