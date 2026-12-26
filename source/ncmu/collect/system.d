module ncmu.collect.system;

import core.stdc.errno : errno, EACCES, EINTR, EMFILE, ENFILE, ENOENT, ENOMEM, EPERM, ESRCH;
import core.stdc.string : memchr, memcpy, strlen;
import core.sys.posix.dirent : readdir, closedir, DT_DIR;
import core.sys.linux.sys.mman : MAP_ANONYMOUS;
import ncmu.linux : fdopendir, openat;
import core.sys.posix.fcntl : O_CLOEXEC, O_DIRECTORY, O_NOFOLLOW, O_RDONLY,
    AT_FDCWD;
import core.sys.posix.sys.mman : mmap, munmap, MAP_FAILED, MAP_PRIVATE,
    PROT_READ, PROT_WRITE;
import core.sys.posix.sys.stat : fstat, stat_t;
import core.sys.posix.unistd : close, read, readlink;
import ncmu.collect.collector : WorkerJob;
import ncmu.collect.objects : ObjectCounts;
import std.algorithm : canFind, count, endsWith, map, max, min, sort, splitter, SwapStrategy, uniq;
import std.array : array;
import std.conv : to;
import std.exception : enforce, errnoEnforce;
import std.format : format;
import std.string : indexOf, lastIndexOf, replace, representation, startsWith, stripLeft;

enum pageBytes = 4096;
/// The inode of the root of the whole cgroup v2 tree, which is its cgroup ID. A
/// page that has no cgroup is counted with it; a tree of a part does not list it.
enum systemRootGroup = 1;
alias Counters = long[string];

private struct ReadBuffer
{
    char* bytes;
    size_t length, capacity;

    bool reserve(size_t need, size_t ceiling = size_t.max) @nogc nothrow
    {
        if (need <= capacity)
            return true;
        auto size = min(ceiling, max(need, capacity ? capacity * 2 : 16 * 1024));
        auto next = mmap(null, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (next == MAP_FAILED)
            return false;
        if (bytes)
        {
            memcpy(next, bytes, length);
            munmap(bytes, capacity);
        }
        bytes = cast(char*) next;
        capacity = size;
        return true;
    }

    bool append(scope const(char)[] input) @nogc nothrow
    {
        if (!reserve(length + input.length))
            return false;
        if (input.length)
            memcpy(bytes + length, input.ptr, input.length);
        length += input.length;
        return true;
    }

    ~this() @nogc nothrow
    {
        if (bytes)
            munmap(bytes, capacity);
    }

    @disable this(this);
}

/// `openat` again for as long as a signal interrupts it.
int openRetrying(int directory, const(char)* path, int flags) @nogc nothrow
{
    int fd;
    do fd = openat(directory, path, flags);
    while (fd < 0 && errno == EINTR);
    return fd;
}

struct FileRead
{
    private ReadBuffer buffer;
    private const(char)* path;
    int error;
    package bool allocationFailed;
    package bool argumentTooLong;

    /// Kernel allocation failure reading one process's record. System-wide
    /// callers still use error directly.
    int unavailableProcessRecord() const @nogc nothrow
    {
        return error == ENOMEM && !allocationFailed ? error : 0;
    }

    int processError() const @nogc nothrow
    {
        return unavailableProcessRecord ? 0 : error;
    }

    WorkerJob job(const(char)* path)
    {
        this.path = path;
        return WorkerJob(&run, &this);
    }

    // The returned view is valid only while this read owns the buffer.
    string text() const
    {
        assert(error == 0);
        return (cast(immutable(char)*) buffer.bytes)[0 .. buffer.length];
    }

    void readAt(int directory, const(char)* name, size_t argumentLimit = size_t.max) @nogc nothrow
    {
        auto fd = openRetrying(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0)
        {
            error = errno;
            return;
        }
        scope(exit) close(fd);
        immutable ceiling = argumentLimit == size_t.max ? size_t.max : argumentLimit + 1;
        for (;;)
        {
            if (!buffer.reserve(min(ceiling, buffer.length + pageBytes), ceiling))
            {
                allocationFailed = true;
                error = ENOMEM;
                return;
            }
            auto size = read(fd, buffer.bytes + buffer.length, buffer.capacity - buffer.length);
            if (size < 0 && errno == EINTR)
                continue;
            if (size <= 0)
            {
                if (size < 0)
                    error = errno;
                return;
            }
            if (argumentLimit != size_t.max)
            {
                auto end = cast(const(char)*) memchr(buffer.bytes + buffer.length, 0, size);
                if (end !is null)
                {
                    buffer.length = end - buffer.bytes;
                    return;
                }
            }
            buffer.length += size;
            if (buffer.length > argumentLimit)
            {
                argumentTooLong = true;
                buffer.length = 0;
                return;
            }
        }
    }

    private static void run(void* data) @nogc nothrow
    {
        auto request = cast(FileRead*) data;
        request.readAt(AT_FDCWD, request.path);
    }
}

unittest // Kernel and collector allocation failures have different meanings.
{
    FileRead read;
    read.error = ENOMEM;
    assert(read.unavailableProcessRecord == ENOMEM && !read.processError);
    read.allocationFailed = true;
    assert(!read.unavailableProcessRecord && read.processError == ENOMEM);
    read.error = EMFILE;
    assert(!read.unavailableProcessRecord && read.processError == EMFILE);
}

/// Complete records before the text limit, and the leading fields of those
/// after it. The coordinator decides which of the captured names to retain.
package struct MapsRead
{
    FileRead complete;
    alias complete this;
    private ReadBuffer headers;
    bool deferred;

    string unnamedRecords() const
    {
        assert(!error && !deferred);
        return (cast(immutable(char)*) headers.bytes)[0 .. headers.length];
    }

    void readAt(int directory, const(char)* name, size_t limit = 64 * 1024 * 1024,
        bool deferLong = false, bool delegate() @nogc nothrow cancelled = null) @nogc nothrow
    {
        auto fd = openRetrying(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0)
        {
            error = errno;
            return;
        }
        scope(exit) close(fd);
        // The fixed-width numeric fields and their padding occupy less than
        // this, with room for [heap], [stack] and other short pseudo names.
        char[256] header = void;
        size_t used;
        bool discard;
        bool stripNames(scope const(char)[] bytes) @nogc nothrow
        {
            while (bytes.length)
            {
                auto next = cast(const(char)*) memchr(bytes.ptr, '\n', bytes.length);
                auto length = next is null ? bytes.length : cast(size_t)(next - bytes.ptr);
                auto kept = min(length, header.length - used);
                header[used .. used + kept] = bytes[0 .. kept];
                used += kept;
                if (next is null)
                    return true;
                if (!headers.append(header[0 .. used]) || !headers.append("\n"))
                    return false;
                used = 0;
                bytes = bytes[length + 1 .. $];
            }
            return true;
        }
        char[16 * 1024] chunk = void;
        for (;;)
        {
            if (cancelled !is null && cancelled())
                return;
            auto size = read(fd, chunk.ptr, chunk.length);
            if (size < 0 && errno == EINTR)
                continue;
            if (size < 0)
            {
                error = errno;
                return;
            }
            if (!size)
            {
                assert(!used, "Unterminated mapping");
                return;
            }
            auto bytes = chunk[0 .. size];
            if (!discard && complete.buffer.length + size <= limit)
            {
                if (complete.buffer.append(bytes))
                    continue;
                break;
            }
            if (!discard)
            {
                if (deferLong)
                {
                    deferred = true;
                    return;
                }
                // Include every complete record within the limit. The record
                // that crosses it belongs entirely to the header buffer.
                auto kept = limit - complete.buffer.length;
                if (!complete.buffer.append(bytes[0 .. kept]))
                    break;
                bytes = bytes[kept .. $];
                auto end = complete.buffer.length;
                while (end && complete.buffer.bytes[end - 1] != '\n')
                    --end;
                if (!stripNames(complete.buffer.bytes[end .. complete.buffer.length]))
                    break;
                complete.buffer.length = end;
                discard = true;
            }
            if (!stripNames(bytes))
                break;
        }
        allocationFailed = true;
        error = ENOMEM;
    }
}

struct DirectoryRead
{
    private ReadBuffer buffer;
    private const(char)* path;
    ulong inode;
    int error;

    WorkerJob job(const(char)* path)
    {
        this.path = path;
        return WorkerJob(&run, &this);
    }

    string names() const
    {
        return (cast(immutable(char)*) buffer.bytes)[0 .. buffer.length];
    }

    private static void run(void* data) @nogc nothrow
    {
        auto request = cast(DirectoryRead*) data;
        auto fd = openRetrying(AT_FDCWD, request.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0)
        {
            request.error = errno;
            return;
        }
        request.readOwnedDirectory(fd);
    }

    void readOwnedDirectory(int fd) @nogc nothrow
    {
        stat_t stat;
        if (fstat(fd, &stat) != 0)
        {
            error = errno;
            close(fd);
            return;
        }
        inode = stat.st_ino;
        auto directory = fdopendir(fd);
        if (directory is null)
        {
            error = errno;
            close(fd);
            return;
        }
        scope(exit) closedir(directory);
        for (;;)
        {
            errno = 0;
            auto entry = readdir(directory);
            if (entry is null)
            {
                error = errno;
                return;
            }
            if (entry.d_type != DT_DIR)
                continue;
            auto name = entry.d_name.ptr;
            if (name[0] == '.' && (name[1] == 0 || (name[1] == '.' && name[2] == 0)))
                continue;
            auto length = strlen(name) + 1;
            auto buffer = &this.buffer;
            if (!buffer.reserve(buffer.length + length))
            {
                error = ENOMEM;
                return;
            }
            memcpy(buffer.bytes + buffer.length, name, length);
            buffer.length += length;
        }
    }
}

/**
 * The ID that /proc has for this process. getpid gives another where /proc is
 * of a PID namespace above this process's.
 */
ulong procSelf()
{
    char[20] target = void;
    auto length = readlink("/proc/self", target.ptr, target.length);
    errnoEnforce(length > 0, "Cannot read /proc/self");
    return target[0 .. length].to!ulong;
}

bool vanished(int error) @nogc nothrow
{
    return error == ENOENT || error == ESRCH;
}

private string cannotRead(string path, int error)
{
    return format("Cannot read %s: error %s", path, error);
}

/**
 * Fail the scan if a read failed for lack of descriptors or memory of this
 * process or the system: that says nothing about what was to be read.
 */
void enforceOwnResources(int error, lazy string path)
{
    enforce(error != EMFILE && error != ENFILE && error != ENOMEM, cannotRead(path, error));
}

/**
 * Whether the file that a read with this error was of exists: it does if it was
 * read, and does not only if it was said not to. Any other error fails the scan.
 */
bool presentOnError(int error, lazy string path)
{
    enforceOwnResources(error, path);
    if (!error)
        return true;
    enforce(error == ENOENT, cannotRead(path, error));
    return false;
}

/**
 * What the error of a read of a process means to the full scan: true if the
 * process has gone, false if reading it is not permitted. Anything else fails
 * the scan.
 */
bool goneOnError(int error, lazy string path)
{
    if (vanished(error))
        return true;
    enforce(error == EACCES || error == EPERM, cannotRead(path, error));
    return false;
}

// Proc and sysfs paths are byte strings, including inside text records.
auto splitBytes(string text, ubyte separator)
{
    return (cast(immutable(ubyte)[]) text).splitter(separator)
        .map!(field => cast(string) field);
}

string[] kernelFields(string line, bool tabs = false)
{
    bool separator(char ch) { return ch == ' ' || (tabs && ch == '\t'); }

    string[] fields;
    size_t i;
    while (i < line.length)
    {
        if (separator(line[i]))
        {
            ++i;
            continue;
        }
        auto start = i++;
        while (i < line.length && !separator(line[i]))
            ++i;
        fields ~= line[start .. i];
    }
    return fields;
}

private auto records(string text)
{
    if (text.length && text[$ - 1] == '\n')
        text = text[0 .. $ - 1];
    return text.splitBytes('\n');
}

bool parseProcessUid(string text, out ulong uid)
{
    foreach (line; text.records)
        if (line.startsWith("Uid:"))
        {
            auto fields = line[4 .. $].splitBytes('\t').array;
            enforce(fields.length == 5 && fields[0].length == 0, "Invalid process UID");
            uid = fields[1].to!ulong;
            return true;
        }
    return false;
}

/// Resolve a namespace membership to a path relative to the selected mount.
string mountMembership(string root, string membership)
{
    if (!root.startsWith("/") || !membership.startsWith("/") ||
        root.splitBytes('/').canFind("..") || membership.splitBytes('/').canFind(".."))
        return null;
    if (root == "/")
        return membership;
    if (membership == root)
        return "/";
    if (membership.startsWith(root ~ "/"))
        return membership[root.length .. $];
    return null;
}

private enum tooLarge = "The memory figures add up to more than fits in 64 bits";

/**
 * Add to `total`, for a sum that no encoding or kernel type bounds; false, with
 * `total` unchanged, if it does not fit.
 */
bool accumulate(ref long total, long value) @nogc nothrow pure
{
    import core.checkedint : adds;

    bool overflow;
    auto sum = adds(total, value, overflow);
    if (!overflow)
        total = sum;
    return !overflow;
}

/// The sum of two such figures.
long plus(long a, long b) pure
{
    enforce(accumulate(a, b), tooLarge);
    return a;
}

/// The size of so many objects of one size.
long times(long count, long size) pure
{
    import core.checkedint : muls;

    bool overflow;
    immutable bytes = muls(count, size, overflow);
    enforce(!overflow, tooLarge);
    return bytes;
}

/// The size of so many pages.
long pagesToBytes(ulong pages) pure
{
    enforce(pages <= long.max / pageBytes, tooLarge);
    return pages * pageBytes;
}

private long quantity(string value, long scale = 1)
{
    import std.ascii : isDigit;
    import std.algorithm : all;

    enforce(value.length && value.representation.all!isDigit && scale > 0, "Malformed counter");
    auto number = value.to!long;
    enforce(number <= long.max / scale, "Counter is too large");
    return number * scale;
}

private Counters parseCounters(string text, bool procUnits, string[] required = null)
{
    Counters result;
    foreach (line; text.records)
    {
        auto fields = line.kernelFields;
        if (!fields.length)
            continue;
        enforce(fields.length >= 2 && fields.length <= (procUnits ? 3 : 2),
            "Malformed counter line");
        auto key = fields[0];
        if (procUnits)
        {
            enforce(key[$ - 1] == ':' && (fields.length == 2 || fields[2] == "kB"),
                "Malformed counter line");
            key = key[0 .. $ - 1];
            enforce(fields.length == 3 || !required.canFind(key), "Missing counter unit");
        }
        enforce(key.length && key !in result, "Invalid counter name");
        result[key.idup] = quantity(fields[1], fields.length == 3 ? 1024 : 1);
    }
    foreach (key; required)
        enforce(key in result, "Missing counter " ~ key);
    return result;
}

Counters parseMeminfo(string text)
{
    // The anonymous LRU counts and SwapCached are needed to separate unmapped swap cache.
    return parseCounters(text, true, ["MemTotal", "MemFree", "AnonPages", "Cached",
        "Buffers", "Shmem", "Active(anon)", "Inactive(anon)", "SwapCached",
        "SwapTotal", "SwapFree", "Slab", "PageTables",
        "KernelStack", "Percpu", "VmallocUsed"]);
}

/// The system's counts of inodes and dentries, from the texts of
/// /proc/sys/fs/inode-nr and /proc/sys/fs/dentry-state, whose first numbers
/// they are.
ObjectCounts parseObjectCounts(string inodeNr, string dentryState)
{
    static long first(string text)
    {
        auto fields = text.kernelFields(true);
        enforce(fields.length > 1, "Malformed count of kernel objects");
        return fields[0].to!long;
    }
    return ObjectCounts(first(inodeNr), first(dentryState));
}

struct ZoneInfo
{
    long present;
    long perCpu;
}

ZoneInfo parseZoneinfo(string text)
{
    ZoneInfo zones;
    foreach (line; text.records)
    {
        auto fields = line.kernelFields(true);
        if (fields.length && fields[0] == "present")
        {
            enforce(fields.length == 2, "Malformed zone present count");
            zones.present = plus(zones.present, quantity(fields[1], pageBytes));
        }
        if (fields.length && fields[0] == "count:")
        {
            enforce(fields.length == 2, "Malformed per-CPU page count");
            zones.perCpu = plus(zones.perCpu, quantity(fields[1], pageBytes));
        }
    }
    enforce(zones.present > 0, "Missing zone present counts");
    return zones;
}

/// A size under a kernel name, in the order the kernel lists them.
struct NamedBytes
{
    string name;
    long bytes;
}

/// An object cache of slabinfo: the memory of its pages and the size of one object.
struct SlabCache
{
    string name;
    long bytes;
    long objectSize;
}

/// Object caches in file order. A repeated name keeps its first place and its last sizes.
SlabCache[] parseSlabList(string text)
{
    auto lines = text.records;
    enforce(!lines.empty && lines.front.startsWith("slabinfo - version: 2."), "Invalid slabinfo header");
    lines.popFront();
    enforce(!lines.empty && lines.front.startsWith("#"), "Missing slabinfo columns");
    lines.popFront();
    SlabCache[] slabs;
    size_t[string] places;
    foreach (line; lines)
    {
        auto fields = line.kernelFields;
        enforce(fields.length >= 15, "Malformed slabinfo entry");
        auto bytes = quantity(fields[14], quantity(fields[5], pageBytes));
        auto cache = SlabCache(fields[0].idup, bytes, quantity(fields[3]));
        if (auto place = fields[0] in places)
            slabs[*place] = cache;
        else
        {
            places[cache.name] = slabs.length;
            slabs ~= cache;
        }
    }
    return slabs;
}

private Counters byName(T)(const T[] list)
{
    Counters result;
    foreach (entry; list)
        result[entry.name] = entry.bytes;
    return result;
}

Counters parseSlabinfo(string text)
{
    return text.parseSlabList.byName;
}

enum stackCallers = ["kernel_clone", "fork_idle", "create_io_thread", "vhost_task_create"];

/// vmalloc pages by caller, in the order the callers first appear.
NamedBytes[] parseVmallocList(string text)
{
    NamedBytes[] callers;
    size_t[string] places;
    foreach (line; text.records)
    {
        auto fields = line.kernelFields;
        foreach (field; fields)
            if (field.startsWith("pages="))
            {
                enforce(fields.length >= 3, "Missing vmalloc caller");
                auto caller = fields[2].splitBytes('+').front;
                auto bytes = quantity(field["pages=".length .. $], pageBytes);
                if (auto place = caller in places)
                    callers[*place].bytes = plus(callers[*place].bytes, bytes);
                else
                {
                    places[caller] = callers.length;
                    callers ~= NamedBytes(caller.idup, bytes);
                }
                break;
            }
    }
    return callers;
}

Counters parseVmallocinfo(string text)
{
    return text.parseVmallocList.byName;
}

/// Page frames [start, end).
struct PfnRange
{
    ulong start, end;
}

/**
 * The page frames to scan, as `zone_ranges` of the Python tools finds them: the
 * spans of the zones with present pages, or the System RAM lines of
 * /proc/iomem where zoneinfo does not give the spans.
 */
PfnRange[] parseZoneRanges(string zoneinfo, lazy string iomem)
{
    PfnRange[] ranges;
    long start = -1, span = -1, present = -1;
    bool inZone, usable = true;
    void closeZone()
    {
        if (!inZone || present == 0 || !usable)
            return;
        if (span < 0 || (span && start < 0))
            usable = false;
        else if (span)
            ranges ~= PfnRange(start, plus(start, span));
    }
    foreach (line; zoneinfo.records)
    {
        auto fields = line.kernelFields(true);
        if (line.startsWith("Node ") && fields.length >= 4 && fields[2] == "zone")
        {
            closeZone();
            inZone = true;
            start = span = present = -1;
        }
        else if (inZone && fields.length == 2)
        {
            if (fields[0] == "start_pfn:")
                start = quantity(fields[1]);
            else if (fields[0] == "spanned")
                span = quantity(fields[1]);
            else if (fields[0] == "present")
                present = quantity(fields[1]);
        }
    }
    closeZone();
    if (!usable || !ranges.length)
    {
        ranges = null;
        foreach (line; iomem.records)
        {
            enum suffix = " : System RAM";
            auto entry = line.stripLeft;
            if (!entry.endsWith(suffix))
                continue;
            auto bounds = entry[0 .. $ - suffix.length].splitBytes('-').array;
            enforce(bounds.length == 2, "Malformed memory map");
            auto low = bounds[0].to!ulong(16);
            auto high = bounds[1].to!ulong(16);
            if (high)
            {
                enforce(low < high, "Malformed memory map");
                ranges ~= PfnRange(low / pageBytes, high / pageBytes + 1);
            }
        }
    }
    enforce(ranges.length, "Cannot find the installed memory ranges");
    ranges.sort!((a, b) => a.start != b.start ? a.start < b.start : a.end < b.end);
    PfnRange[] merged;
    foreach (range; ranges)
        if (merged.length && range.start <= merged[$ - 1].end)
            merged[$ - 1].end = max(merged[$ - 1].end, range.end);
        else
            merged ~= range;
    return merged;
}

/// One line of /proc/PID/maps, or a header line of smaps.
struct MapsLine
{
    ulong start, end;
    /// Zero for a mapping of no file.
    ulong device, inode;
    string name;
    bool nameOmitted;
}

MapsLine parseMapsLine(string line, bool borrowName = false)
{
    auto rest = line;
    string field()
    {
        auto end = rest.indexOf(' ');
        enforce(end > 0, "Malformed mapping");
        auto result = rest[0 .. end];
        rest = rest[end + 1 .. $];
        return result;
    }
    MapsLine mapping;
    auto bounds = field.splitBytes('-').array;
    enforce(bounds.length == 2, "Malformed mapping");
    mapping.start = bounds[0].to!ulong(16);
    mapping.end = bounds[1].to!ulong(16);
    enforce(mapping.end > mapping.start, "Malformed mapping");
    field(); // permissions
    field(); // offset
    auto device = field.splitBytes(':').array;
    enforce(device.length == 2, "Malformed mapping");
    mapping.device = makeDevice(device[0].to!uint(16), device[1].to!uint(16));
    auto end = rest.indexOf(' ');
    mapping.inode = (end < 0 ? rest : rest[0 .. end]).to!ulong;
    if (end >= 0)
    {
        rest = rest[end .. $];
        while (rest.length && (rest[0] == ' ' || rest[0] == '\t'))
            rest = rest[1 .. $];
        mapping.name = borrowName ? rest : rest.idup;
    }
    return mapping;
}

/// A device number as stat reports it.
ulong makeDevice(ulong major, ulong minor) @nogc nothrow pure
{
    return ((major & 0xfff) << 8) | (minor & 0xff) | ((minor & ~0xffUL) << 12) |
        ((major & ~0xfffUL) << 32);
}

uint deviceMajor(ulong device) @nogc nothrow pure
{
    return cast(uint)(((device >> 8) & 0xfff) | ((device >> 32) & ~0xfffUL));
}

uint deviceMinor(ulong device) @nogc nothrow pure
{
    return cast(uint)((device & 0xff) | ((device >> 12) & ~0xffUL));
}

/// The name a process is grouped under: that of the program in its command line.
string programName(string cmdline, string comm)
{
    auto command = cmdline;
    auto terminator = command.indexOf('\0');
    if (terminator >= 0)
        command = command[0 .. terminator];
    auto separator = command.indexOf(": ");
    auto prefix = separator >= 0 ? command[0 .. separator] : command;
    if (prefix.lastIndexOf('/') < 0)
        command = prefix;
    command = command[command.lastIndexOf('/') + 1 .. $];
    return command.length ? command.idup : comm;
}

/// The kernel memory /proc/PID/status gives for one process.
struct ProcessKernelBytes
{
    long pageTables, stacks;
}

enum threadStackBytes = 16 * 1024; // x86-64 kernel stack, without KASAN.

/// Kernel threads have no VmPTE. VmPMD predates its inclusion in VmPTE.
ProcessKernelBytes parseProcessKernelBytes(string status)
{
    ProcessKernelBytes result;
    foreach (line; status.records)
    {
        auto fields = line.kernelFields(true);
        if (fields.length < 2)
            continue;
        if (fields[0] == "VmPTE:" || fields[0] == "VmPMD:")
            result.pageTables = plus(result.pageTables, quantity(fields[1], 1024));
        else if (fields[0] == "Threads:")
            result.stacks = quantity(fields[1], threadStackBytes);
    }
    return result;
}

struct SwapDevice
{
    string path, kind;
    long size, used, priority;
}

SwapDevice[] parseSwaps(string text)
{
    auto lines = text.records;
    enforce(!lines.empty && lines.front.startsWith("Filename"), "Invalid swaps header");
    lines.popFront();
    SwapDevice[] swaps;
    foreach (line; lines)
    {
        auto fields = line.kernelFields(true);
        enforce(fields.length == 5, "Malformed swap entry");
        swaps ~= SwapDevice(unescapePath(fields[0]), fields[1].idup, quantity(fields[2], 1024),
            quantity(fields[3], 1024), fields[4].to!long);
    }
    return swaps;
}

private string unescapePath(string path)
{
    import std.array : appender;

    auto decoded = appender!string();
    for (size_t i; i < path.length; ++i)
    {
        if (path[i] == '\\' && i + 3 < path.length &&
            path[i + 1] >= '0' && path[i + 1] <= '3' &&
            path[i + 2] >= '0' && path[i + 2] <= '7' &&
            path[i + 3] >= '0' && path[i + 3] <= '7')
        {
            decoded.put(cast(char)((path[i + 1] - '0') * 64 +
                (path[i + 2] - '0') * 8 + path[i + 3] - '0'));
            i += 3;
        }
        else
            decoded.put(path[i]);
    }
    return decoded.data;
}

private size_t characters(string path)
{
    return path.representation.count!(c => (c & 0xC0) != 0x80);
}

/// The order of mount points by which one names a filesystem.
bool shorterMountPoint(string a, string b)
{
    return characters(a) < characters(b) || (characters(a) == characters(b) && a < b);
}

private struct Mount
{
    ulong device;
    MountPoint mount;
}

/// Where part of a filesystem is mounted.
struct MountPoint
{
    string point;
    /// The path of what is mounted there, from the filesystem's root.
    string root;
}

private string[3] mountFilesystemFields(string text)
{
    auto typeEnd = text.indexOf(' ');
    enforce(typeEnd > 0, "Malformed mount information");
    auto sourceAndOptions = text[typeEnd + 1 .. $];
    auto sourceEnd = sourceAndOptions.indexOf(' ');
    enforce(sourceEnd >= 0 && sourceEnd + 1 < sourceAndOptions.length,
        "Malformed mount information");
    // The kernel puts a delimiter on each side of the source even if it is empty.
    return [text[0 .. typeEnd], sourceAndOptions[0 .. sourceEnd],
        sourceAndOptions[sourceEnd + 1 .. $]];
}

private Mount[] parseMounts(string text)
{
    Mount[] mounts;
    foreach (line; text.records)
    {
        auto splitAt = line.indexOf(" - ");
        enforce(splitAt >= 0, "Malformed mount information");
        auto fields = line[0 .. splitAt].kernelFields;
        mountFilesystemFields(line[splitAt + 3 .. $]);
        enforce(fields.length >= 6, "Malformed mount information");
        auto device = fields[2].splitBytes(':').array;
        enforce(device.length == 2, "Malformed mount information");
        mounts ~= Mount(makeDevice(device[0].to!uint, device[1].to!uint),
            MountPoint(unescapePath(fields[4]), unescapePath(fields[3])));
    }
    return mounts;
}

/// For each device, its mounts, the shortest point first and those of one point
/// in the order they are listed.
MountPoint[][ulong] parseDeviceMounts(string text)
{
    MountPoint[][ulong] mounts;
    foreach (ref line; parseMounts(text))
        mounts[line.device] ~= line.mount;
    foreach (ref list; mounts)
        list.sort!((a, b) => shorterMountPoint(a.point, b.point), SwapStrategy.stable);
    return mounts;
}

/**
 * The path from the filesystem's root of a file that /proc/PID/maps names
 * `name`, by the mounts of its device; `name` if none of them holds it. A mount
 * holds a name that is below its point, or that is its point if a file is
 * mounted there: the mounted root is then not "/", which is a directory. So a
 * translated path ends in the name of the file. maps
 * writes a newline as \012, so the result does too. A name seen in another
 * mount namespace can be translated wrongly.
 */
string filesystemPath(const MountPoint[] mounts, string name)
{
    static string mapped(string path)
    {
        return path.replace("\n", `\012`);
    }
    string root;
    size_t length;
    bool held;
    foreach (mount; mounts)
    {
        auto prefix = mapped(mount.point);
        bool matches;
        if (prefix == "/")
        {
            matches = name.length > 1 && name.startsWith("/");
            prefix = null;
        }
        else
            matches = name.startsWith(prefix ~ "/") || name == prefix && mount.root != "/";
        // The last one listed of one point covers those before it.
        if (matches && prefix.length >= length)
        {
            held = true;
            root = mapped(mount.root);
            length = prefix.length;
        }
    }
    if (!held)
        return name;
    auto below = name[length .. $];
    return root == "/" ? (below.length ? below : "/") : root ~ below;
}

struct CgroupMount
{
    string path, root;
    /// Whether any cgroup v1 hierarchy is mounted, and one with the memory
    /// controller.
    bool v1, v1Memory;
}

CgroupMount parseCgroupMount(string text)
{
    CgroupMount result;
    foreach (line; text.records)
    {
        auto splitAt = line.indexOf(" - ");
        enforce(splitAt >= 0, "Malformed mount information");
        auto filesystems = mountFilesystemFields(line[splitAt + 3 .. $]);
        if (filesystems[0] == "cgroup")
        {
            result.v1 = true;
            result.v1Memory |= filesystems[2].splitBytes(',').canFind("memory");
        }
        if (filesystems[0] == "cgroup2")
        {
            auto fields = line[0 .. splitAt].kernelFields;
            enforce(fields.length >= 6, "Malformed cgroup mount");
            auto root = unescapePath(fields[3]);
            if (result.path.length == 0 || root.length < result.root.length)
            {
                result.root = root;
                result.path = unescapePath(fields[4]);
            }
        }
    }
    return result;
}

/**
 * Why services cannot be told apart, in words for users, or null. `counted`
 * says whether the cgroup v2 tree at `mount` has memory counters.
 */
string servicesUnknownReason(const CgroupMount mount, bool counted)
{
    if (mount.path.length && counted)
        return null;
    // Also a hybrid system, whose cgroup v2 tree lacks what v1 counts.
    if (mount.v1Memory || !mount.path.length && mount.v1)
        return "the system uses cgroup v1";
    return mount.path.length ? "the cgroup v2 tree has no memory counters"
        : "no cgroup v2 mount was found";
}

/// What both views say for `servicesUnknownReason`.
string servicesNotIdentified(string reason)
{
    return "Services are not identified: " ~ reason ~ ".";
}

enum CounterState { absent, read, unreadable }

struct Cgroup
{
    string path;
    ulong inode;
    Counters memoryStat;
    long memoryCurrent, swapCurrent, zswapCurrent;
    CounterState memoryState, swapState, zswapState;
}

/**
 * The tree where services are not told apart: one group, which every process
 * is in and which every page without a cgroup word is charged to.
 */
Cgroup[] oneGroup()
{
    Cgroup root = { path: "/", inode: systemRootGroup, memoryState: CounterState.read };
    return [root];
}

Counters parseMemoryStat(string text)
{
    // swapcached, zswapped and other configuration-dependent counters are optional.
    return parseCounters(text, false, ["anon", "file", "shmem", "active_anon", "inactive_anon"]);
}

long parseCurrent(string text)
{
    if (text.length && text[$ - 1] == '\n')
        text = text[0 .. $ - 1];
    return quantity(text);
}

string parseProcessCgroup(string text)
{
    // The kernel forbids newlines in cgroup names.
    foreach (line; text.records)
        if (line.startsWith("0::"))
            return line[3 .. $].idup;
    return null;
}

Counters parseSmapsRollup(string text)
{
    auto end = text.indexOf('\n');
    enforce(end >= 0, "Invalid process memory summary");
    auto header = text[0 .. end].kernelFields;
    enforce(header.length == 6 && header[$ - 1] == "[rollup]", "Invalid process memory summary");
    return parseCounters(text[end + 1 .. $], true, ["Rss", "Pss_Anon", "Pss_File",
        "Pss_Shmem", "Private_Clean", "Private_Dirty", "Swap", "SwapPss"]);
}
