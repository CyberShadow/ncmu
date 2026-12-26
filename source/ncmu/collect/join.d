/**
 * The exact join of the processes' page tables with the physical page scan.
 *
 * A reader drives one `Reduction` through these steps. "Coordinator" is the
 * one thread that owns it; "jobs" may run on workers, each with a `Sink` of
 * its own. No coordinator call may overlap a job.
 *
 * 1. Coordinator: `addProcess` and `addMapping` for processes and their
 *    mappings. Jobs: `Sink.addPagemap` with the pagemap words of a mapping, in
 *    any order. Steps of both kinds may alternate. The join takes mappings of a
 *    process that overlap, as those of a recorded capture can; the live reader
 *    gives each address once.
 * 2. Coordinator: `finishProcesses`.
 * 3. Coordinator, if the page table of one process is read late:
 *    `declareLateProcess`, then `addLateMapping` for each of its mappings.
 * 4. Coordinator: `setGroups` with the cgroup tree, read after the cgroup of
 *    every process.
 * 5. With a late process: jobs call `Sink.addPagemap` for its mappings, then
 *    the coordinator `finishLate`. Its pages are joined like any other; its
 *    swap entries are only counted, since the records of the others, which
 *    they would have to be matched with, are released by then.
 * 6. Jobs: `Sink.addBlock` for the page frames, in any order.
 * 7. Coordinator: `finish`.
 *
 * Where services are not told apart, the tree of step 4 is `oneGroup`, every
 * process is in its group, and the blocks have no cgroup words, so that every
 * page is that group's. A page then stands for the lowest PID that has it.
 *
 * Shares are integers. A page or swap slot with `n` references gives each
 * 4096 / n bytes, and one more byte to each of 4096 % n consecutive positions,
 * circularly, starting at position (page frame or slot number) % n. The
 * observed references take the first positions, in the order in which their
 * mappings were added (swap: their processes). References the reader did not
 * see take the rest.
 *
 * A page of a file is identified by the `mapping` of its `struct page`, which
 * the head of a compound page carries for all of it. A tail takes it from the
 * head before it in the same block. The identity is an attribute of the page:
 * whatever it is, the page is counted the same.
 *
 * The only limits on the machine are those of the encodings below and of the
 * kernel's types. A sum that they do not bound is checked where it is made.
 * Counting up one item at a time cannot overflow 64 bits.
 */
module ncmu.collect.join;

version (unittest)
    import core.atomic : atomicLoad;
import core.stdc.string : memcpy;
import ncmu.collect.collector : Gap, WorkerJob;
import ncmu.collect.mapped;
import ncmu.collect.pages;
import ncmu.collect.system : Cgroup, PfnRange, accumulate, pageBytes, pagesToBytes, systemRootGroup;
import ncmu.kernel.data : kernelPointer;
import ncmu.kernel.memmap : unreadMapping;
import ncmu.model.model : Process;
import std.algorithm : max, min, sort;
import std.exception : enforce;
import std.typecons : tuple;

/**
 * Runs a batch of jobs, on any number of threads. It returns or throws only
 * once no job is running or will run: the reduction then releases what they
 * used. After a check failed in a job, where that cannot be known, it must not
 * come back at all.
 */
alias JobRunner = void delegate(WorkerJob[] jobs);

enum EntryKind : ubyte
{
    none,        /// no page and no swap slot
    present,     /// a page frame
    swapped,     /// a swap slot
    specialSwap, /// an entry in swap format that names no slot
}

struct PagemapEntry
{
    EntryKind kind;
    ulong pfn;
    uint swapType;
    ulong swapOffset;
}

/**
 * Decode one /proc/PID/pagemap word.
 *
 * A swapped entry holds the swap type in bits 0-4 and the offset above them.
 * include/linux/swap.h takes the highest types for entries that are not swap
 * slots, counting down from 31: PTE markers (always 31), then device private
 * memory (3 types, 4 before 6.15, with CONFIG_DEVICE_PRIVATE), migration (3)
 * and hardware poison (1). Swap devices have the types below MAX_SWAPFILES,
 * which userspace cannot see: 23 or 24 with all of those configured, more
 * without some of them.
 *
 * This takes every type from 23 up as special. A swap area gets such a type
 * only if more than 23 were active at once when it was added, and keeps it when
 * others are removed. Entries for it are
 * then counted as a gap instead of going to their processes, and the bytes of
 * its slots stay in the swap that no process is named for.
 */
PagemapEntry decodePagemap(ulong word) @nogc nothrow pure
{
    enum present = 1UL << 63, swapped = 1UL << 62, payload = (1UL << 55) - 1;
    enum pteMarker = 31, firstSpecial = 23;
    if (word & present)
        return PagemapEntry(EntryKind.present, word & payload);
    if (!(word & swapped))
        return PagemapEntry.init;
    auto type = cast(uint)(word & 31);
    if (type == pteMarker)
        return PagemapEntry.init;
    return PagemapEntry(type >= firstSpecial ? EntryKind.specialSwap : EntryKind.swapped,
        0, type, (word & payload) >> 5);
}

/// What a mapping's name says about the anonymous memory in it.
enum VmaKind : ubyte { other, heap, stack }

VmaKind vmaKind(string name) @nogc nothrow pure
{
    if (name == "[heap]")
        return VmaKind.heap;
    if (name == "[stack]" || (name.length >= 7 && name[0 .. 7] == "[stack:"))
        return VmaKind.stack;
    return VmaKind.other;
}

struct JoinProcess
{
    ulong pid;
    /// `rssBytes` and `swapRefBytes` count the captured references.
    Process process;
    /// The process's cgroup as a path in the cgroup tree, or null.
    string group;
    long pageTableBytes, stackBytes;
    ulong startTicks;
}

enum noFile = uint.max;

/// What a mapping contributes to the rows of its pages.
struct Attribution
{
    uint process;
    VmaKind vma;
    /// Index into `Tables.files`, or `noFile`.
    uint file;
}

struct MappedFile
{
    ulong device, inode;
    /// As the mapping was declared, which places the file and does not say
    /// which one it is.
    string name;
    bool nameOmitted;
}

/// `RowKey.who` of the pages that no attribution names.
enum : uint
{
    noOwner = uint.max,      /// no process has the page
    unknownOwner = uint.max - 1, /// references that were not observed
}

/// `RowKey.identity` of pages that are not of a file, or of one that is not known.
enum ulong noIdentity = 0;

/// In place of the mapping of a tail whose head is not in its block, which is
/// only so for 1 GiB pages. No pointer, as `unreadMapping`.
private enum ulong noHead = unreadMapping - 1;
/// In place of the mapping where the block has none, which is not counted: the
/// scan says once what it lacks without kernel memory.
private enum ulong notAsked = unreadMapping - 2;

/// Why pages of files have no identity.
private enum Unidentified { unread, noMapping, noHead }

struct RowKey
{
    /// Cgroup ID as /proc/kpagecgroup gives it, but `systemRootGroup` for 0.
    ulong group;
    /// Index into `Tables.attributions`, `noOwner` or `unknownOwner`.
    uint who;
    /// The address of the file's mapping, or `noIdentity`.
    ulong identity;
    PageKind kind;
    PageState state;
}

struct Amount
{
    long fair, represented;
    /// Page or slot references behind the bytes, observed or not.
    long refs;

    /**
     * False if the references do not fit. Bytes do: a row has at most
     * `pageBytes` of each frame or swap slot, and both are bounded by their
     * encodings.
     */
    bool add(Amount other) @nogc nothrow pure
    {
        fair += other.fair;
        represented += other.represented;
        return accumulate(refs, other.refs);
    }
}

struct PageRow
{
    RowKey key;
    Amount amount;
}

struct SwapRow
{
    uint process;
    Amount amount;
}

/// What `Reduction.finish` gives.
struct Tables
{
    JoinProcess[] processes;
    Attribution[] attributions;
    MappedFile[] files;
    /// Sorted by key. They are in `rows`, and gone once that is released.
    PageRow[] pages;
    private MappedArray!PageRow rows;
    /// Sorted by process.
    SwapRow[] swap;
    long[pageKinds] physicalPages;
    /// Pagemap entries in swap format that name no slot; also in `gaps`.
    long specialSwapEntries;
    Gap[] gaps;

    /// Release `pages`, which can take much.
    void releasePages() @nogc nothrow
    {
        pages = null;
        rows.release();
    }
}

/**
 * The cgroup IDs of rows that the tree does not list. The other pages' IDs
 * place nothing: slab, page tables and the huge page pool are divided among
 * the services by the cgroups' own counters.
 */
ulong[] unlistedGroups(const ref Tables tables, const Cgroup[] groups)
{
    bool[ulong] listed, missing;
    foreach (ref group; groups)
        listed[group.inode] = true;
    foreach (ref row; tables.pages)
        if (row.key.group !in listed)
            missing[row.key.group] = true;
    auto result = missing.keys;
    result.sort;
    return result;
}

private enum shardCount = 32;

/// The kernel counts the mappings of a page or folio in an `int`.
private enum maxMapcount = int.max;
private enum referencesOverflow = "More page references than fit in 64 bits";

/// The part of a page frame number that orders the records of one shard: the
/// shards take the aligned windows of `blockPages` in turn, so a block's
/// records are consecutive.
private ulong shardKey(ulong pfn) @nogc nothrow pure
{
    return (pfn / blockPages / shardCount) * blockPages + pfn % blockPages;
}

private size_t shardOf(ulong pfn) @nogc nothrow pure
{
    return pfn / blockPages % shardCount;
}

/// The first page frame number whose key does not fit in 32 bits.
private enum pfnLimit = (1UL << 32) * shardCount;

/// The shares of `n` references; see the module documentation.
private struct Shares
{
    ulong n, start, quotient, remainder;

    this(ulong n, ulong number) @nogc nothrow pure
    {
        this.n = n;
        start = number % n;
        quotient = pageBytes / n;
        remainder = pageBytes % n;
    }

    long at(ulong position) const @nogc nothrow pure
    {
        return quotient + ((position + n - start) % n < remainder);
    }

    /// The sum of the shares at positions [low, high).
    long between(ulong low, ulong high) const @nogc nothrow pure
    {
        static ulong overlap(ulong a, ulong b, ulong c, ulong d)
        {
            auto from = max(a, c), to = min(b, d);
            return to > from ? to - from : 0;
        }
        auto end = start + remainder;
        auto extra = overlap(low, high, start, min(end, n)) +
            (end > n ? overlap(low, high, 0, end - n) : 0);
        return (high - low) * quotient + extra;
    }
}

private struct Chunk
{
    Chunk* next;
    size_t length;
    enum capacity = (32 * 1024 - 2 * size_t.sizeof) / ulong.sizeof;
    ulong[capacity] words;
}

/// Records as they arrive, in blocks that never move.
private struct RecordList
{
    Chunk* head, tail;
    size_t length;

    bool add(ulong record) @nogc nothrow
    {
        if (tail is null || tail.length == Chunk.capacity)
        {
            auto chunk = cast(Chunk*) allocate(Chunk.sizeof);
            if (chunk is null)
                return false;
            if (tail is null)
                head = chunk;
            else
                tail.next = chunk;
            tail = chunk;
        }
        tail.words[tail.length++] = record;
        ++length;
        return true;
    }

    /// Copy the records to `output` and release them.
    void drain(ulong[] output) @nogc nothrow
    {
        assert(output.length == length);
        while (head !is null)
        {
            auto chunk = head;
            memcpy(output.ptr, chunk.words.ptr, chunk.length * ulong.sizeof);
            output = output[chunk.length .. $];
            head = chunk.next;
            deallocate(chunk, Chunk.sizeof);
        }
        tail = null;
        length = 0;
    }

    void release() @nogc nothrow
    {
        while (head !is null)
        {
            auto next = head.next;
            deallocate(head, Chunk.sizeof);
            head = next;
        }
        tail = null;
        length = 0;
    }
}

/// Sums by row key, with open addressing.
private struct RowTable
{
    private struct Slot
    {
        PageRow row;
        bool full;
    }

    private Mapped!Slot slots;
    private size_t used;

    /// Returns why the row could not be added to, or null.
    string add(RowKey key, Amount amount) @nogc nothrow
    {
        if (used * 10 >= slots.items.length * 7 && !grow())
            return outOfMemory;
        auto slot = find(slots.items, key);
        if (!slot.full)
        {
            slot.full = true;
            slot.row.key = key;
            ++used;
        }
        return slot.row.amount.add(amount) ? null : referencesOverflow;
    }

    private static Slot* find(Slot[] slots, RowKey key) @nogc nothrow
    {
        auto hash = key.group * 0x9E3779B97F4A7C15UL;
        hash ^= (cast(ulong) key.who << 20 | key.kind << 2 | key.state) * 0xC2B2AE3D27D4EB4FUL;
        hash ^= key.identity * 0xFF51AFD7ED558CCDUL;
        auto index = cast(size_t)(hash >> 32 ^ hash) & (slots.length - 1);
        while (slots[index].full && slots[index].row.key != key)
            index = (index + 1) & (slots.length - 1);
        return &slots[index];
    }

    private bool grow() @nogc nothrow
    {
        Mapped!Slot next;
        if (!next.create(slots.items.length ? slots.items.length * 2 : 1024))
            return false;
        foreach (ref slot; slots.items)
            if (slot.full)
                *find(next.items, slot.row.key) = slot;
        slots.release();
        slots = next;
        return true;
    }

    void release() @nogc nothrow
    {
        slots.release();
        used = 0;
    }
}

/// The records of a sorted shard from one block on.
private struct BlockRecords
{
    private const(ulong)[] records;

    this(const(ulong)[] shard, ulong firstKey) @nogc nothrow pure
    {
        size_t low, high = shard.length;
        auto wanted = firstKey << 32;
        while (low < high)
        {
            auto middle = (low + high) / 2;
            if (shard[middle] < wanted)
                low = middle + 1;
            else
                high = middle;
        }
        records = shard[low .. $];
    }

    /// The records of the frame with this key; keys are asked for ascending.
    const(ulong)[] take(ulong key) @nogc nothrow pure
    {
        size_t end;
        while (end < records.length && records[end] >> 32 == key)
            ++end;
        auto result = records[0 .. end];
        records = records[end .. $];
        return result;
    }
}

/// The references to one page frame. Those of the late process come last, as
/// their mappings were added last.
private struct References
{
    const(ulong)[] early, late;

    size_t length() const @nogc nothrow pure
    {
        return early.length + late.length;
    }

    ulong opIndex(size_t i) const @nogc nothrow pure
    {
        return i < early.length ? early[i] : late[i - early.length];
    }
}

/// What one job at a time feeds into the join.
struct Sink
{
    private Reduction owner;
    private RecordList[shardCount] pages, swaps;
    private RowTable rows;
    private long[pageKinds] physicalPages;
    private long outsideMemory, specialEntries, ignoredReferences;
    private long[Unidentified.max + 1] unidentified;
    /// Swap entries of the late process.
    private long lateSwaps;
    private string failure;

    @disable this(this);

    /// Pagemap words of the mapping `source`, or of any part of it.
    void addPagemap(uint source, scope const(ulong)[] words) @nogc nothrow
    {
        auto process = owner.sources[source].process;
        foreach (word; words)
        {
            auto entry = decodePagemap(word);
            final switch (entry.kind)
            {
                case EntryKind.none:
                    break;
                case EntryKind.present:
                    if (!owner.scanned(entry.pfn))
                        ++outsideMemory;
                    else if (!pages[shardOf(entry.pfn)].add(shardKey(entry.pfn) << 32 | source))
                        failure = outOfMemory;
                    break;
                case EntryKind.swapped:
                    if (owner.processesFinished)
                        ++lateSwaps;
                    // Type (5 bits) and offset (27) in one 32-bit key, with the
                    // shard taking the low offset bits: 16 TiB per device.
                    else if (entry.swapOffset >> 32)
                        failure = "A swap offset is too large for the scan";
                    else if (!swaps[entry.swapOffset % shardCount].add(
                        cast(ulong)(entry.swapType << 27 | cast(uint) entry.swapOffset / shardCount)
                        << 32 | process))
                        failure = outOfMemory;
                    break;
                case EntryKind.specialSwap:
                    ++specialEntries;
                    break;
            }
        }
    }

    private void add(ulong group, uint who, ulong identity, PageKind kind, PageState state,
        long fair, long represented, long refs) @nogc nothrow
    {
        if (auto reason = rows.add(RowKey(group, who, identity, kind, state),
                Amount(fair, represented, refs)))
            failure = reason;
    }

    void addBlock(scope const ref PageBlock block) @nogc nothrow
    {
        assert(block.flags.length == block.counts.length &&
            (!block.cgroups.length || block.flags.length == block.cgroups.length) &&
            (!block.mappings.length || block.flags.length == block.mappings.length));
        assert(block.first % blockPages + block.flags.length <= blockPages);
        auto shard = shardOf(block.first);
        auto early = BlockRecords(owner.shards[shard].items, shardKey(block.first));
        auto late = BlockRecords(owner.lateShards[shard].items, shardKey(block.first));

        // The frames of a block have consecutive keys.
        ulong head = noHead;
        foreach (i, flags; block.flags)
        {
            auto pfn = block.first + i;
            auto key = shardKey(pfn);
            ulong mapping = notAsked;
            if (block.mappings.length)
            {
                if (flags & PageFlag.compoundTail)
                    mapping = head;
                else
                {
                    mapping = block.mappings[i];
                    // The word of a head of another kind is no reference.
                    head = !(flags & PageFlag.compoundHead) ? noHead
                        : isFile(classify(flags, block.counts[i])) ? mapping : 0;
                }
            }
            addPage(pfn, flags, block.counts[i], block.cgroups.length ? block.cgroups[i] : 0,
                References(early.take(key), late.take(key)), mapping);
        }
    }

    /// The identity of a page of a file, from its mapping or that of its head.
    private ulong identify(ulong mapping) @nogc nothrow
    {
        if (mapping == notAsked)
            return noIdentity;
        if (kernelPointer(mapping))
            return mapping;
        ++unidentified[mapping == unreadMapping ? Unidentified.unread
            : mapping == noHead ? Unidentified.noHead : Unidentified.noMapping];
        return noIdentity;
    }

    private void addPage(ulong pfn, ulong flags, ulong mapcount, ulong cgroup,
        References references, ulong mapping) @nogc nothrow
    {
        if (mapcount > maxMapcount)
        {
            failure = "A page is mapped too many times for the scan";
            return;
        }
        auto kind = classify(flags, mapcount);
        auto state = pageState(kind, flags);
        auto group = cgroup ? cgroup : systemRootGroup;
        ++physicalPages[kind];
        auto identity = isFile(kind) ? identify(mapping) : noIdentity;
        ulong observed = references.length;

        if (kind == PageKind.free || kind == PageKind.slab || kind == PageKind.tables)
        {
            // Such a reference is older than the page's present use.
            ignoredReferences += observed;
            if (kind == PageKind.free)
                // A later cgroup sample says nothing about a buddy-free page.
                add(systemRootGroup, noOwner, identity, kind, state, pageBytes, pageBytes, 0);
            return;
        }
        // A file page that no process maps at the page scan is unmapped,
        // whatever the pagemap read saw earlier.
        if (!mapcount && (isFile(kind) || !observed))
        {
            // An unused page of the huge page pool is part of the pool's figure.
            if (kind != PageKind.huge)
                add(group, noOwner, identity, kind, state, pageBytes, pageBytes, 0);
            return;
        }

        auto shares = Shares(max(observed, mapcount), pfn);
        // The page represents the lowest PID in its own cgroup, else the lowest.
        size_t represented;
        bool charged;
        ulong lowest;
        foreach (i; 0 .. references.length)
        {
            auto record = references[i];
            auto process = owner.sources[cast(uint) record].process;
            auto own = owner.processGroups[process] == group;
            auto pid = owner.processes[process].pid;
            if (!i || (own && !charged) || (own == charged && pid < lowest))
            {
                represented = i;
                charged = own;
                lowest = pid;
            }
        }
        foreach (i; 0 .. references.length)
        {
            auto record = references[i];
            add(group, owner.sources[cast(uint) record].attribution, identity, kind, state,
                shares.at(i), i == represented ? pageBytes : 0, 1);
        }
        if (shares.n > observed)
            add(group, unknownOwner, identity, kind, state, shares.between(observed, shares.n),
                observed ? 0 : pageBytes, shares.n - observed);
    }

    private void release() @nogc nothrow
    {
        foreach (ref list; pages)
            list.release();
        foreach (ref list; swaps)
            list.release();
        rows.release();
    }
}

private struct Source
{
    uint process, attribution;
}

/// One shard's work after the process phase.
private struct ShardJob
{
    Reduction owner;
    size_t shard;
    /// Per process: fair bytes, represented bytes and references of swap, or
    /// the number of page references.
    Mapped!long totals;
    /// Where `sortPages` puts the shard's records.
    Mapped!ulong* sorted;
    string failure;

    /// Gather the records of this shard from all sinks into one sorted array.
    private bool gather(bool swap, ref Mapped!ulong records) @nogc nothrow
    {
        size_t length;
        foreach (ref sink; owner.sinks)
            length += swap ? sink.swaps[shard].length : sink.pages[shard].length;
        if (!records.create(length))
            return false;
        size_t offset;
        foreach (ref sink; owner.sinks)
        {
            auto list = swap ? &sink.swaps[shard] : &sink.pages[shard];
            auto count = list.length;
            list.drain(records.items[offset .. offset + count]);
            offset += count;
        }
        sort(records.items);
        return true;
    }

    static void joinSwap(void* data) @nogc nothrow
    {
        auto job = cast(ShardJob*) data;
        Mapped!ulong records;
        scope(exit) records.release();
        if (!job.totals.create(job.owner.processes.length * 3) || !job.gather(true, records))
        {
            job.failure = outOfMemory;
            return;
        }
        auto items = records.items;
        auto totals = job.totals.items;
        for (size_t first; first < items.length;)
        {
            auto key = items[first] >> 32;
            auto end = first + 1;
            while (end < items.length && items[end] >> 32 == key)
                ++end;
            auto offset = (key & ((1 << 27) - 1)) * shardCount + job.shard;
            auto shares = Shares(end - first, offset);
            auto owner = cast(uint) items[first];
            foreach (i, record; items[first .. end])
            {
                auto process = cast(uint) record;
                // At most `pageBytes` per slot, of 2^37 slots.
                totals[size_t(process) * 3] += shares.at(i);
                ++totals[size_t(process) * 3 + 2];
                if (job.owner.processes[process].pid < job.owner.processes[owner].pid)
                    owner = process;
            }
            totals[size_t(owner) * 3 + 1] += pageBytes;
            first = end;
        }
    }

    static void sortPages(void* data) @nogc nothrow
    {
        auto job = cast(ShardJob*) data;
        auto records = job.sorted;
        if (!job.totals.create(job.owner.processes.length) || !job.gather(false, *records))
        {
            job.failure = outOfMemory;
            return;
        }
        foreach (record; records.items)
            ++job.totals.items[job.owner.sources[cast(uint) record].process];
    }
}

final class Reduction
{
    private PfnRange[] ranges;
    private JobRunner run;
    private Sink[] sinks;
    private JoinProcess[] processes;
    private ulong[] processGroups;
    private Source[] sources;
    private Attribution[] attributions;
    private uint[Attribution] attributionIndex;
    private MappedFile[] files;
    private uint[MappedFile] fileIndex;
    private SwapRow[] swapRows;
    /// The page records, and those of the late process.
    private Mapped!ulong[shardCount] shards, lateShards;
    private uint lateProcess;
    private bool processesFinished, hasLate, grouped, lateFinished;

    /**
     * `ranges` are the page frames the page scan will cover, ascending.
     * `sinkCount` is the number of jobs that may feed the join at once.
     */
    this(const PfnRange[] ranges, size_t sinkCount, JobRunner run)
    {
        ulong after;
        foreach (range; ranges)
        {
            enforce(range.start >= after && range.start < range.end,
                "The page frame ranges are not ascending");
            after = range.end;
        }
        // A frame's key within its shard has 32 bits.
        enforce(ranges.length && after <= pfnLimit,
            "The installed memory is too large for the scan");
        this.ranges = ranges.dup;
        this.run = run;
        sinks = new Sink[sinkCount];
        foreach (ref sink; sinks)
            sink.owner = this;
    }

    /// For a reduction that is abandoned or finished.
    void release() @nogc nothrow
    {
        foreach (ref sink; sinks)
            sink.release();
        foreach (ref shard; shards)
            shard.release();
        foreach (ref shard; lateShards)
            shard.release();
    }

    Sink* sink(size_t index)
    {
        return &sinks[index];
    }

    /// Returns the handle for `addMapping`. Every process is added, also one
    /// without mappings.
    uint addProcess(JoinProcess process)
    {
        assert(!processesFinished);
        // A swap record holds its process in 32 bits.
        enforce(processes.length < uint.max, "Too many processes for the scan");
        processes ~= process;
        return cast(uint)(processes.length - 1);
    }

    /// Returns the handle for `Sink.addPagemap`. A process's mappings are
    /// added in address order.
    uint addMapping(uint process, ulong device, ulong inode, string name, bool nameOmitted = false)
    {
        assert(!processesFinished);
        return declare(process, device, inode, name, nameOmitted);
    }

    /// Identify the process read after `finishProcesses`. It must have had no
    /// mappings added before, and can have none if its page table is unavailable.
    void declareLateProcess(uint process)
    {
        assert(processesFinished && !grouped && !hasLate && process < processes.length);
        hasLate = true;
        lateProcess = process;
    }

    /// `addMapping` for the declared late process.
    uint addLateMapping(ulong device, ulong inode, string name, bool nameOmitted = false)
    {
        assert(hasLate && !grouped);
        return declare(lateProcess, device, inode, name, nameOmitted);
    }

    private uint declare(uint process, ulong device, ulong inode, string name, bool nameOmitted)
    {
        // Both count up to below the values that `RowKey.who` reserves.
        enforce(sources.length < unknownOwner, "Too many mappings for the scan");
        uint file = noFile;
        // Memory of no file has neither; a SysV segment can have the ID 0.
        if (device || inode)
        {
            auto key = MappedFile(device, inode, nameOmitted ? null : name, nameOmitted);
            if (auto found = key in fileIndex)
                file = *found;
            else
            {
                file = cast(uint) files.length;
                files ~= key;
                fileIndex[key] = file;
            }
        }
        auto key = Attribution(process, vmaKind(name), file);
        uint attribution;
        if (auto found = key in attributionIndex)
            attribution = *found;
        else
        {
            attribution = cast(uint) attributions.length;
            attributions ~= key;
            attributionIndex[key] = attribution;
        }
        sources ~= Source(process, attribution);
        return cast(uint)(sources.length - 1);
    }

    private bool scanned(ulong pfn) const @nogc nothrow pure
    {
        // Frame 0 stands for an entry whose frame number is hidden.
        foreach (range; ranges)
            if (pfn >= range.start && pfn < range.end)
                return pfn != 0;
        return false;
    }

    private void checkSinks()
    {
        foreach (ref sink; sinks)
            enforce(!sink.failure.length, sink.failure);
    }

    /// Join the swap slots and put the page references in order. The swap
    /// records are released before the page records are copied.
    void finishProcesses()
    {
        assert(!processesFinished);
        checkSinks();
        processesFinished = true;

        auto totals = new long[processes.length * 3];
        runShards(&ShardJob.joinSwap, totals);
        foreach (i; 0 .. processes.length)
        {
            processes[i].process.swapRefBytes = pagesToBytes(totals[i * 3 + 2]);
            if (totals[i * 3 + 2])
                swapRows ~= SwapRow(cast(uint) i,
                    Amount(totals[i * 3], totals[i * 3 + 1], totals[i * 3 + 2]));
        }

        auto resident = new long[processes.length];
        runShards(&ShardJob.sortPages, resident, shards[]);
        foreach (i, count; resident)
            processes[i].process.rssBytes = pagesToBytes(count);
    }

    /**
     * `finishProcesses` for the late process, without touching what that has
     * sorted: its records are few. Its swap entries are references it was seen
     * to have, but get no rows: matching them exactly needs the released
     * records of the other processes, and a slot shared with one of those, or
     * freed by one and used again by it, would count twice.
     *
     * Its own page table does not show everything it holds here: the record
     * lists of the sinks grow while that is read, and the sorted late shards
     * are allocated here, after it. Sizing either beforehand is not worth a
     * second path. Each of the two copies takes 8 bytes per 4 KiB that the
     * process holds. The row tables of the page pass stay unowned as well; they
     * grow with the number of rows, not with the process's size.
     *
     * Its maps are read before `setGroups` allocates `processGroups`. Where
     * that extends the address space, the new addresses have page table
     * entries, but lie outside the maps reading that bounds the read of
     * pagemap, and are missed: what is per process added to the reduction.
     * This grows with the system's processes, not with ncmu's size.
     */
    void finishLate()
    {
        assert(hasLate && grouped && !lateFinished);
        checkSinks();
        lateFinished = true;

        long swaps;
        foreach (ref sink; sinks)
            swaps += sink.lateSwaps;
        processes[lateProcess].process.swapRefBytes = pagesToBytes(swaps);

        auto resident = new long[processes.length];
        runShards(&ShardJob.sortPages, resident, lateShards[]);
        processes[lateProcess].process.rssBytes = pagesToBytes(resident[lateProcess]);
    }

    private void runShards(WorkerJob.Run work, long[] totals, Mapped!ulong[] sorted = null)
    {
        auto jobs = new ShardJob[shardCount];
        WorkerJob[] batch;
        foreach (i, ref job; jobs)
        {
            job.owner = this;
            job.shard = i;
            if (sorted.length)
                job.sorted = &sorted[i];
            batch ~= WorkerJob(work, &job);
        }
        scope(exit)
            foreach (ref job; jobs)
                job.totals.release();
        run(batch);
        foreach (ref job; jobs)
        {
            enforce(!job.failure.length, job.failure);
            foreach (i, value; job.totals.items)
                totals[i] += value;
        }
    }

    /**
     * The tree that says which cgroup each process is in. It must have been
     * read after every process's cgroup: the owner of a page's represented
     * bytes is chosen from this tree alone, which is right only if a group it
     * does not list cannot be the group a process was recorded in.
     */
    void setGroups(const Cgroup[] groups)
    {
        assert(processesFinished && !grouped);
        grouped = true;
        ulong[string] inodes;
        foreach (ref group; groups)
            inodes[group.path] = group.inode;
        processGroups = new ulong[processes.length];
        foreach (i, ref process; processes)
            processGroups[i] = inodes.get(process.group, ulong.max);
    }

    Tables finish()
    {
        assert(grouped && hasLate == lateFinished);
        checkSinks();
        Tables tables;
        tables.processes = processes;
        tables.attributions = attributions;
        tables.files = files;
        tables.swap = swapRows;

        long[4 + Unidentified.max + 1] gaps;
        size_t length;
        foreach (ref sink; sinks)
            length += sink.rows.used;
        tables.rows = new MappedArray!PageRow(length);
        auto rows = tables.rows.items;
        size_t filled;
        foreach (ref sink; sinks)
        {
            foreach (ref slot; sink.rows.slots.items)
                if (slot.full)
                    rows[filled++] = slot.row;
            sink.rows.release();
            foreach (kind, count; sink.physicalPages)
                tables.physicalPages[kind] += count;
            gaps[0] += sink.outsideMemory;
            gaps[1] += sink.specialEntries;
            gaps[2] += sink.ignoredReferences;
            gaps[3] += sink.lateSwaps;
            foreach (reason, count; sink.unidentified)
                gaps[4 + reason] += count;
        }
        rows.sort!((a, b) => tuple(a.key.tupleof) < tuple(b.key.tupleof));
        // Rows of one key from different sinks are one row.
        size_t kept;
        foreach (i, ref row; rows)
            if (i && rows[kept - 1].key == row.key)
                enforce(rows[kept - 1].amount.add(row.amount), referencesOverflow);
            else
                rows[kept++] = row;
        tables.pages = rows[0 .. kept];

        immutable reasons = [
            "Process pages outside the installed memory",
            "Entries for pages being migrated, in device memory or with memory errors",
            "Process references to pages that were free or kernel memory by the page scan",
            "Swapped pages of ncmu itself, read too late to be matched with those of other processes",
            "Cached pages whose file reference could not be read",
            "Cached pages without a reference to a file",
            "Cached pages whose huge page starts in another part of the scan",
        ];
        tables.specialSwapEntries = gaps[1];
        foreach (i, count; gaps)
            if (count)
                tables.gaps ~= Gap(reasons[i], count);
        release();
        return tables;
    }
}

unittest // A batch's arrays are released however the batch ends.
{
    import core.memory : GC;
    import std.exception : collectExceptionMsg;

    enum Ending { succeeds, jobFails, runnerThrows, runnerThrowsFirst }
    foreach (ending; [Ending.succeeds, Ending.jobFails, Ending.runnerThrows,
            Ending.runnerThrowsFirst])
        // The swap batch, the sort batch, then the sort batch of the late process.
        foreach (failing; 0 .. 3)
        {
            size_t batches;
            void run(WorkerJob[] jobs)
            {
                auto now = batches++ == failing;
                if (now && ending == Ending.runnerThrowsFirst)
                    throw new Exception("stopped");
                foreach (job; jobs)
                    job.run(job.data);
                if (now && ending == Ending.jobFails)
                    (cast(ShardJob*) jobs[7].data).failure = "stopped";
                if (now && ending == Ending.runnerThrows)
                    throw new Exception("stopped");
            }
            // A collection would release what earlier tests left behind.
            GC.disable();
            scope(exit) GC.enable();
            immutable before = atomicLoad(mappedBytes);
            auto reduction = new Reduction([PfnRange(1, 100)], 1, &run);
            auto process = reduction.addProcess(JoinProcess(1));
            auto source = reduction.addMapping(process, 0, 0, "");
            auto own = reduction.addProcess(JoinProcess(2));
            ulong[] words;
            foreach (i; 1 .. 100)
                words ~= [1UL << 63 | i, 1UL << 62 | i << 5];
            reduction.sink(0).addPagemap(source, words);
            void late()
            {
                reduction.finishProcesses();
                reduction.declareLateProcess(own);
                auto source = reduction.addLateMapping(0, 0, "");
                reduction.setGroups([Cgroup("/", 1)]);
                reduction.sink(0).addPagemap(source, words);
                reduction.finishLate();
            }
            auto message = collectExceptionMsg(late());
            assert(message == (ending == Ending.succeeds ? null : "stopped"));
            reduction.release();
            assert(atomicLoad(mappedBytes) == before);
        }
}
