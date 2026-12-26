/// Whether kernel memory can be read, and what is needed to read it.
module ncmu.kernel.probe;

import core.stdc.errno : EACCES, EINTR, ENOENT, EPERM;
import ncmu.kernel.btf : Btf;
import ncmu.kernel.data : fourLevelKernelFloor, KernelDataException, KernelFile;
import ncmu.kernel.kcore : KcoreLayout, parseSegments;
import ncmu.kernel.symbols : KernelSymbols, kernelSymbols;
import std.algorithm : max;
import std.conv : text;
import std.string : toStringz;
import std.typecons : Nullable;

enum Access
{
    ok,
    noKcore,      /// there is no /proc/kcore, or it is masked by an empty file
    denied,       /// opening or reading one of the files is refused
    noBtf,        /// the kernel does not provide its types
    hiddenSymbols, /// the kernel does not provide its symbol addresses
    fiveLevelPaging /// the running kernel uses five-level paging
}

struct KernelPaths
{
    string kcore = "/proc/kcore";
    string kallsyms = "/proc/kallsyms";
    string btf = "/sys/kernel/btf/vmlinux";
    string btrfsBtf = "/sys/kernel/btf/btrfs";
}

struct Kernel
{
    KcoreLayout kcore;
    KernelSymbols symbols;
    Btf btf;
    /// Has the Btrfs types: `btf` itself if Btrfs is built in. Null if the
    /// kernel has no Btrfs loaded.
    Btf btrfs;
}

struct Probe
{
    Access access;
    /// Set if `access` is ok.
    Kernel kernel;
}

/// Try what reading needs, in an order that gives each failure one reason.
/// Throws KernelDataException, and no other exception, for anything that is
/// there but wrong or fails to be read.
Probe probe(KernelPaths paths = KernelPaths.init)
{
    Kernel kernel;
    kernel.kcore.path = paths.kcore.toStringz;
    auto access = withFile(paths.kcore, "kernel memory", Access.noKcore, (ref file)
    {
        kernel.kcore.segments = parseSegments(file);
    });
    if (access != Access.ok)
        return Probe(access);
    if (!kernel.kcore.segments)
        return Probe(Access.noKcore);
    // The RAM direct map stays below the four-level kernel half with
    // five-level paging, including when Linux randomizes its base.
    if (kernel.kcore.segments[0].address < fourLevelKernelFloor)
        return Probe(Access.fiveLevelPaging);

    const(ubyte)[] types;
    access = withFile(paths.btf, "BTF", Access.noBtf, (ref file) { types = readBtf(file); });
    if (access != Access.ok)
        return Probe(access);
    if (!types.length)
        return Probe(Access.noBtf);
    kernel.btf = new Btf(types);

    const(ubyte)[] moduleTypes;
    // No module is not a failure.
    access = withFile(paths.btrfsBtf, "BTF", Access.ok, (ref file)
    {
        moduleTypes = readBtf(file);
    });
    if (access != Access.ok)
        return Probe(access);
    if (moduleTypes.length)
        kernel.btrfs = new Btf(moduleTypes, kernel.btf);
    else if (!kernel.btf.structSize("btrfs_inode").isNull)
        kernel.btrfs = kernel.btf;

    Nullable!KernelSymbols symbols;
    access = withFile(paths.kallsyms, "kallsyms", Access.hiddenSymbols, (ref file)
    {
        symbols = kernelSymbols(file);
    });
    if (access != Access.ok)
        return Probe(access);
    if (symbols.isNull)
        return Probe(Access.hiddenSymbols);
    kernel.symbols = symbols.get;
    return Probe(Access.ok, kernel);
}

/// Open a file and `use` it. This is where a failure of either gets its reason:
/// `absent` if the file is not there, `denied` if it is refused. `what` names it
/// in the message of any other: these may be shown, so no path goes in them.
private Access withFile(string path, string what, Access absent,
    scope void delegate(ref KernelFile) use)
{
    try
    {
        KernelFile file;
        if (auto error = file.open(path.toStringz))
            throw new KernelDataException(text(what, ": cannot open, errno ", error), error);
        use(file);
        return Access.ok;
    }
    catch (KernelDataException failure)
    {
        if (failure.error == ENOENT)
            return absent;
        if (failure.error == EACCES || failure.error == EPERM)
            return Access.denied;
        throw failure;
    }
}

/// All of a BTF file, whose size sysfs need not tell. Public for the VM test's
/// program, which measures this read.
const(ubyte)[] readBtf(ref KernelFile file)
{
    ubyte[] data;
    size_t length;
    for (;;)
    {
        if (length == data.length)
            data.length = max(64 * 1024, 2 * length);
        auto count = file.read(data[length .. $]);
        if (count == -EINTR)
            continue;
        if (count < 0)
            throw new KernelDataException(text("BTF: read failed, errno ", -count),
                cast(int) -count);
        if (!count)
            return data[0 .. length];
        length += count;
    }
}
