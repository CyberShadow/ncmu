/**
 * Memory for a scan's bulk data, outside that of the GC: a collection neither
 * looks through it nor keeps it, and it goes back to the system as soon as it is
 * released. The GC does not see what is in it, so nothing there may be the only
 * reference to GC data.
 *
 * New memory is zero, and takes no RAM until it is written to.
 */
module ncmu.collect.mapped;

version (unittest)
{
    import core.atomic : atomicLoad, atomicOp;
    import core.memory : GC;
}
import core.sys.linux.sys.mman : MAP_ANONYMOUS, mremap, MREMAP_MAYMOVE;
import core.sys.posix.sys.mman : mmap, munmap, MAP_FAILED, MAP_PRIVATE, PROT_READ, PROT_WRITE;
import std.algorithm : max;
import std.exception : enforce;

version (unittest) package shared size_t mappedBytes;

/// Null without memory.
package void* allocate(size_t bytes) @nogc nothrow
{
    auto memory = mmap(null, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (memory == MAP_FAILED)
        return null;
    version (unittest)
        atomicOp!"+="(mappedBytes, bytes);
    return memory;
}

package void deallocate(void* memory, size_t bytes) @nogc nothrow
{
    munmap(memory, bytes);
    version (unittest)
        atomicOp!"-="(mappedBytes, bytes);
}

package enum outOfMemory = "Not enough memory for the scan";

/// An array for jobs, released by its owner.
package struct Mapped(T)
{
    T[] items;

    bool create(size_t length) @nogc nothrow
    {
        assert(!items.length);
        if (!length)
            return true;
        auto memory = cast(T*) allocate(length * T.sizeof);
        if (memory is null)
            return false;
        items = memory[0 .. length];
        return true;
    }

    void release() @nogc nothrow
    {
        if (items.length)
            deallocate(items.ptr, items.length * T.sizeof);
        items = null;
    }
}

/// An array that whoever is done with it releases, and the GC if nobody does.
/// A slice of it does not keep it.
final class MappedArray(T)
{
    private Mapped!T memory;

    this(size_t length)
    {
        enforce(memory.create(length), outOfMemory);
    }

    ~this() @nogc nothrow
    {
        release();
    }

    inout(T)[] items() inout @nogc nothrow
    {
        return memory.items;
    }

    alias items this;

    void release() @nogc nothrow
    {
        memory.release();
    }
}

/// An array that grows. It can move when it does.
struct MappedList(T)
{
    private T* memory;
    private size_t used, capacity;

    @disable this(this);

    ~this() @nogc nothrow
    {
        release();
    }

    inout(T)[] items() inout @nogc nothrow
    {
        return memory[0 .. used];
    }

    void put(T item)
    {
        if (used == capacity)
            grow();
        memory[used++] = item;
    }

    private void grow()
    {
        // What is not used yet takes no RAM.
        immutable wanted = capacity ? 2 * capacity : (64 * 1024 + T.sizeof - 1) / T.sizeof;
        auto grown = memory is null ? allocate(wanted * T.sizeof)
            : mremap(memory, capacity * T.sizeof, wanted * T.sizeof, MREMAP_MAYMOVE);
        enforce(grown !is null && grown != MAP_FAILED, outOfMemory);
        version (unittest)
            atomicOp!"+="(mappedBytes, memory is null ? 0 : (wanted - capacity) * T.sizeof);
        memory = cast(T*) grown;
        capacity = wanted;
    }

    void release() @nogc nothrow
    {
        if (memory !is null)
            deallocate(memory, capacity * T.sizeof);
        memory = null;
        used = capacity = 0;
    }
}

/// Text that is kept until all of it is released.
struct Arena
{
    private static struct Chunk
    {
        Chunk* next;
        size_t size, used;
    }

    private Chunk* head;

    package enum chunkSize = 64 * 1024;
    package enum chunkCapacity = chunkSize - Chunk.sizeof;

    @disable this(this);

    ~this() @nogc nothrow
    {
        release();
    }

    /// A copy of `text`, or null without memory for it.
    const(char)[] add(scope const(char)[] text) @nogc nothrow
    {
        auto chunk = head;
        if (chunk is null || chunk.size - chunk.used < text.length)
        {
            immutable size = max(chunkSize, Chunk.sizeof + text.length);
            chunk = cast(Chunk*) allocate(size);
            if (chunk is null)
                return null;
            chunk.size = size;
            chunk.used = Chunk.sizeof;
            if (size > chunkSize && head !is null)
            {
                chunk.next = head.next;
                head.next = chunk;
            }
            else
            {
                chunk.next = head;
                head = chunk;
            }
        }
        auto result = (cast(char*) chunk)[chunk.used .. chunk.used + text.length];
        result[] = text[];
        chunk.used += text.length;
        return result;
    }

    void release() @nogc nothrow
    {
        while (head !is null)
        {
            auto next = head.next;
            deallocate(head, head.size);
            head = next;
        }
    }
}

unittest // A list keeps its items as it grows, and gives all of its memory back.
{
    // A collection would release what earlier tests left behind.
    GC.disable();
    scope(exit) GC.enable();
    immutable before = atomicLoad(mappedBytes);
    {
        MappedList!ulong list;
        foreach (i; 0 .. 100_000UL)
            list.put(i * i);
        assert(list.items.length == 100_000);
        foreach (i, item; list.items)
            assert(item == i * i);
        assert(atomicLoad(mappedBytes) > before);
    }
    assert(atomicLoad(mappedBytes) == before);
}

unittest // Text is kept as the arena grows over many chunks.
{
    import std.array : replicate;

    // A collection would release what earlier tests left behind.
    GC.disable();
    scope(exit) GC.enable();
    immutable before = atomicLoad(mappedBytes);
    {
        Arena arena;
        const(char)[][] kept;
        foreach (i; 0 .. 300)
            kept ~= arena.add("x".replicate(i * i % 65_520));
        foreach (i, text; kept)
            assert(text == "x".replicate(i * i % 65_520));
    }
    assert(atomicLoad(mappedBytes) == before);
}

unittest // Mixed short and long texts stay intact until the arena is released.
{
    import std.array : replicate;

    // A collection would release what earlier tests left behind.
    GC.disable();
    scope(exit) GC.enable();
    immutable before = atomicLoad(mappedBytes);
    Arena arena;
    immutable inputs = ["first", "a".replicate(65_521), "middle",
        "b".replicate(65_520), "c".replicate(70_000), "d".replicate(350_000), "last"];
    const(char)[][] kept;
    foreach (input; inputs)
        kept ~= arena.add(input);
    foreach (i, input; inputs)
        assert(kept[i] == input);
    assert(atomicLoad(mappedBytes) > before);
    arena.release();
    assert(atomicLoad(mappedBytes) == before);
}

unittest // An array is released once, by whoever comes first.
{
    // A collection would release what earlier tests left behind.
    GC.disable();
    scope(exit) GC.enable();
    immutable before = atomicLoad(mappedBytes);
    auto array = new MappedArray!int(5000);
    array[4999] = 1;
    assert(array[0] == 0 && array.length == 5000);
    array.release();
    destroy(array);
    assert(atomicLoad(mappedBytes) == before);
}
