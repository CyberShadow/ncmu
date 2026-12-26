/**
 * Dentries: the names the kernel holds in memory.
 *
 * `d_parent` leads from a dentry to the root of its filesystem, whose dentry is
 * its own parent, as is a dentry that was never connected (a memfd). The name
 * is `d_name`: `len` bytes and a 0 at `name`, which points into the dentry for
 * a short name and to memory of its own for a long one. The dentries of an
 * inode are a `struct hlist_head` list through `d_alias` from `i_dentry`, in
 * which each node's `pprev` points to the pointer to it. A dentry with no
 * `d_hash.pprev` is not found by lookups: its file was removed, or it is a
 * root.
 *
 * Safety rules: read-only; one read per dentry and one more for a name that is
 * not in it; names are bounded, and hold no 0; the list of an inode is followed
 * for a bounded number of nodes, each linked back and naming the same inode.
 * A read is not under a lock, so a dentry can be renamed or freed meanwhile:
 * what it says can be wrong, but not beyond these bounds.
 */
module ncmu.kernel.dentries;

import ncmu.kernel.data : kernelPointer, word;
import ncmu.kernel.inodes : Inode;
import ncmu.kernel.kcore : Reader, ReadStatus;
import ncmu.kernel.layout : DentryLayout, InodeLayout;

/// Longer than any filesystem's names.
enum maxName = 4096;
/// Dentries of one inode that are looked at: hard links.
private enum maxAliases = 16;

struct Dentry
{
    ulong address, parent, inode, sb;
    ulong aliasNext, aliasPrevious;
    bool hashed;
    /// In the buffers that were read into.
    const(char)[] name;
}

enum DentryStatus : ubyte
{
    ok,
    unreadable,
    /// What was read is no dentry, or one that has changed.
    changed,
    /// The inode has no dentry.
    none
}

/// Read into `buffer`, which has `layout.size` bytes, and for a name outside the
/// dentry into `name`, which has `maxName + 1`.
DentryStatus readDentry(File)(ref Reader!File reader, const ref DentryLayout layout, ulong address,
    ubyte[] buffer, ubyte[] name, out Dentry dentry) @nogc nothrow
{
    if (!kernelPointer(address))
        return DentryStatus.changed;
    if (reader.read(address, buffer[0 .. layout.size]) != ReadStatus.ok)
        return DentryStatus.unreadable;
    dentry.address = address;
    dentry.parent = word!ulong(buffer, layout.parent);
    dentry.inode = word!ulong(buffer, layout.inode);
    dentry.sb = word!ulong(buffer, layout.sb);
    dentry.aliasNext = word!ulong(buffer, layout.alias_);
    dentry.aliasPrevious = word!ulong(buffer, layout.alias_ + 8);
    dentry.hashed = word!ulong(buffer, layout.hashPprev) != 0;
    return readName(reader, layout, address, buffer, name, dentry.name);
}

/**
 * The name of the dentry at `address`, whose bytes are in `buffer`: of them if
 * it is in the dentry, and else read into `name`, which has `maxName + 1`.
 */
DentryStatus readName(File)(ref Reader!File reader, const ref DentryLayout layout, ulong address,
    const(ubyte)[] buffer, ubyte[] name, out const(char)[] result) @nogc nothrow
{
    auto start = word!ulong(buffer, layout.name);
    auto length = word!uint(buffer, layout.nameLength);
    if (!length || length > maxName || !kernelPointer(start & ~7UL))
        return DentryStatus.changed;
    const(ubyte)[] bytes;
    auto inside = start - address;
    if (start >= address && inside + length < layout.size)
        bytes = buffer[cast(size_t) inside .. cast(size_t)(inside + length + 1)];
    else
    {
        if (reader.read(start, name[0 .. length + 1]) != ReadStatus.ok)
            return DentryStatus.unreadable;
        bytes = name[0 .. length + 1];
    }
    foreach (i, value; bytes)
        if ((value == 0) != (i == length))
            return DentryStatus.changed;
    result = cast(const(char)[]) bytes[0 .. length];
    return DentryStatus.ok;
}

/**
 * The dentry to name a file by: the first that is found by lookups or is a
 * root, and else the first, which is that of a removed file.
 */
DentryStatus aliasOf(File)(ref Reader!File reader, const ref InodeLayout inodeLayout,
    const ref DentryLayout layout, const ref Inode inode, ubyte[] buffer, ubyte[] name,
    out Dentry dentry) @nogc nothrow
{
    ulong previous = inode.address + inodeLayout.aliases;
    ulong node = inode.firstAlias;
    ulong unhashed;
    foreach (i; 0 .. maxAliases)
    {
        if (!node)
            break;
        if (!kernelPointer(node))
            return DentryStatus.changed;
        auto status = readDentry(reader, layout, node - layout.alias_, buffer, name, dentry);
        if (status != DentryStatus.ok)
            return status;
        if (dentry.aliasPrevious != previous || dentry.inode != inode.address
            || dentry.sb != inode.sb)
            return DentryStatus.changed;
        if (dentry.hashed || dentry.parent == dentry.address)
            return DentryStatus.ok;
        if (!unhashed)
            unhashed = dentry.address;
        previous = node;
        node = dentry.aliasNext;
    }
    if (!unhashed)
        return DentryStatus.none;
    // Read again, as the buffers hold a later one.
    auto status = readDentry(reader, layout, unhashed, buffer, name, dentry);
    if (status == DentryStatus.ok && (dentry.inode != inode.address || dentry.sb != inode.sb))
        return DentryStatus.changed;
    return status;
}
