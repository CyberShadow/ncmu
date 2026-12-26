/**
 * The inode behind the address of a cached page's mapping.
 *
 * The mapping of a file's page is `&inode->i_data`, so the inode starts
 * `offsetof(struct inode, i_data)` before it. It is taken for one only if
 * `i_data.host` points back to it and pages are cached in it: a mapping that is
 * not embedded in its inode, and freed or reused memory, fail that. Nothing is
 * assumed of `i_ino` or `i_mode`: a SysV segment can have inode 0, and the
 * Btrfs metadata inode no mode.
 *
 * Safety rules: read-only; one read per call; the caller must still check that
 * `sb` is a superblock, and read the inode again (`sameInode`) before it
 * accepts anything found through it, as it can be freed and reused at any time.
 */
module ncmu.kernel.inodes;

import ncmu.kernel.data : kernelPointer, word;
import ncmu.kernel.kcore : Reader, ReadStatus;
import ncmu.kernel.layout : InodeLayout;

struct Inode
{
    ulong address, sb, ino;
    /// The first node of the list of its dentries, or 0.
    ulong firstAlias;
    uint generation, links;
}

enum InodeStatus : ubyte
{
    ok,
    unreadable,
    /// The memory is not, or no longer, an inode with this mapping.
    changed
}

/// Read into `buffer`, which has `layout.size` bytes.
InodeStatus readInode(File)(ref Reader!File reader, const ref InodeLayout layout, ulong mapping,
    ubyte[] buffer, out Inode inode) @nogc nothrow
{
    inode.address = mapping - layout.data;
    if (!kernelPointer(mapping) || !kernelPointer(inode.address))
        return InodeStatus.changed;
    if (reader.read(inode.address, buffer[0 .. layout.size]) != ReadStatus.ok)
        return InodeStatus.unreadable;
    if (word!ulong(buffer, layout.host) != inode.address || !word!ulong(buffer, layout.nrpages))
        return InodeStatus.changed;
    inode.sb = word!ulong(buffer, layout.sb);
    inode.ino = word!ulong(buffer, layout.ino);
    inode.firstAlias = word!ulong(buffer, layout.aliases);
    inode.generation = word!uint(buffer, layout.generation);
    inode.links = word!uint(buffer, layout.nlink);
    return InodeStatus.ok;
}

/// Whether two readings are of the same file.
bool sameInode(const ref Inode a, const ref Inode b) @nogc nothrow pure
{
    return a.address == b.address && a.sb == b.sb && a.ino == b.ino
        && a.generation == b.generation;
}
