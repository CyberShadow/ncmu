/// What the readers of kernel files share.
module ncmu.kernel.data;

import core.stdc.errno : errno;
import core.stdc.string : memcpy;
import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDONLY;
import core.sys.posix.unistd : close, pread, read;

/// Data from the running kernel that cannot be what it claims to be, or a
/// failure to read it that no caller can act on.
final class KernelDataException : Exception
{
    /// errno if opening or reading a file failed, else 0.
    int error;

    this(string message, string file = __FILE__, size_t line = __LINE__) @nogc nothrow pure @safe
    {
        super(message, file, line);
    }

    this(string message, int error, string file = __FILE__, size_t line = __LINE__)
        @nogc nothrow pure @safe
    {
        super(message, file, line);
        this.error = error;
    }
}

/// A little-endian value of x86-64. The caller has checked the length.
T word(T)(const(ubyte)[] bytes, size_t offset) @nogc nothrow pure
{
    T result;
    memcpy(&result, bytes[offset .. offset + T.sizeof].ptr, T.sizeof);
    return result;
}

/// What a step of a cursor over a list of the kernel gave. After any but `item`
/// the cursor is finished.
enum Step : ubyte
{
    item,
    end,
    /// What comes next cannot be read.
    unreadable,
    /// What comes next is not, or no longer, what the list said.
    changed
}

/// The lower bounds of the kernel halves of the two x86-64 paging modes.
enum kernelAddressFloor = 0xff00_0000_0000_0000UL;
enum fourLevelKernelFloor = 0xffff_8000_0000_0000UL;

/// Whether a word can address a struct with a pointer in it. The probe
/// excludes kernels running with five-level paging before structs are read.
bool kernelPointer(ulong value) @nogc nothrow pure
{
    return value >= fourLevelKernelFloor && !(value & 7);
}

/// A file opened for reading. Reads return the number of bytes or -errno.
struct KernelFile
{
    private int fd = -1;

    @disable this(this);

    ~this() @nogc nothrow
    {
        if (fd >= 0)
            close(fd);
    }

    /// Returns 0 or errno.
    int open(const(char)* path) @nogc nothrow
    {
        assert(fd < 0);
        fd = .open(path, O_RDONLY | O_CLOEXEC);
        return fd < 0 ? errno : 0;
    }

    ptrdiff_t readAt(ubyte[] output, ulong offset) @nogc nothrow
    {
        auto count = pread(fd, output.ptr, output.length, cast(long) offset);
        return count < 0 ? -errno : count;
    }

    ptrdiff_t read(ubyte[] output) @nogc nothrow
    {
        auto count = .read(fd, output.ptr, output.length);
        return count < 0 ? -errno : count;
    }
}
