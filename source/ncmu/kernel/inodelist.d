/**
 * The inodes of a filesystem.
 *
 * `super_block.s_inodes` is the head of a `struct list_head` list through
 * `inode.i_sb_list`. The dentries of an inode are a `struct hlist_head` list from
 * `i_dentry`, so it has a name if `i_dentry.first` is not 0. A Btrfs inode is
 * `btrfs_inode.vfs_inode`, and its subvolume is `root_key.objectid` of
 * `btrfs_inode.root`; that of the metadata inode of the filesystem is no
 * subvolume.
 *
 * Safety rules: read-only; the list is read without a lock, so every inode must
 * name the superblock and be linked back to the node before it, and at the first
 * that does not, or cannot be read, the list ends. A list that does not return
 * to its head fails that, unless it changes under the walk, so the caller bounds
 * how many inodes it takes. One read per inode, which spans only the members
 * that are used, and two for a Btrfs root that is not among the last seen.
 */
module ncmu.kernel.inodelist;

import ncmu.kernel.data : kernelPointer, Step, word;
import ncmu.kernel.kcore : Reader, ReadStatus;
import ncmu.kernel.layout : BtrfsLayout, FileLayout, maxStructBytes, WalkLayout;
import ncmu.kernel.superblocks : Superblock;
import ncmu.kernel.superchecks : checkSuperblock;
import std.algorithm : max, min;

/// The largest run of bytes read for one inode: an inode, with the part of its
/// btrfs_inode up to its root.
enum maxInodeSpan = 3 * maxStructBytes;

/// The IDs of the Btrfs roots seen last, by their addresses.
struct Subvolumes
{
    private static struct Root
    {
        ulong address, id;
    }

    private Root[64] roots;

    /// The ID of the root at `address`, or 0 if it cannot be read.
    ulong ofRoot(File)(ref Reader!File reader, const BtrfsLayout layout, ulong address)
        @nogc nothrow
    {
        if (!kernelPointer(address))
            return 0;
        auto entry = &roots[(address * 0x9e37_79b9_7f4a_7c15 >> 58)];
        if (entry.address != address)
        {
            ubyte[8] id;
            if (reader.read(address + layout.rootId, id[]) != ReadStatus.ok)
                return 0;
            *entry = Root(address, word!ulong(id[], 0));
        }
        return entry.id;
    }

    /// That of the root of the Btrfs inode at `inode`, or 0.
    ulong ofInode(File)(ref Reader!File reader, const BtrfsLayout layout, ulong inode)
        @nogc nothrow
    {
        ubyte[8] root;
        immutable address = inode - layout.vfsInode;
        if (!kernelPointer(inode) || !kernelPointer(address)
            || reader.read(address + layout.root, root[]) != ReadStatus.ok)
            return 0;
        return ofRoot(reader, layout, word!ulong(root[], 0));
    }
}

/// A place in the list of a filesystem.
struct InodeList
{
    ulong superblock, head;
    /// The node gone past and the one that it leads to.
    ulong previous, node;
    /// The inode of the metadata of a Btrfs, or 0.
    ulong btreeInode;
    /// Whether the subvolume of an inode is told.
    bool btrfs;
    /// Why the list cannot be begun, or `item`.
    Step state;
}

/// The list of a filesystem. `buffer` has `layout.super_.size` bytes.
InodeList inodeList(File)(ref Reader!File reader, const ref FileLayout layout,
    const ref WalkLayout walk, const ref Superblock superblock, ubyte[] buffer) @nogc nothrow
{
    InodeList list;
    list.state = checkSuperblock(reader, layout, superblock, buffer);
    if (list.state != Step.item)
        return list;
    list.superblock = superblock.address;
    list.head = superblock.address + walk.superInodes;
    list.previous = list.head;
    list.node = word!ulong(buffer, walk.superInodes);
    list.btreeInode = superblock.btreeInode;
    list.btrfs = superblock.type == "btrfs" && !layout.btrfs.isNull;
    return list;
}

/// Whether the next inode has a name, and, of a Btrfs one that has none, the ID
/// of its subvolume or 0. `buffer` has `maxInodeSpan` bytes.
Step nextInode(File)(ref Reader!File reader, const ref FileLayout layout,
    const ref WalkLayout walk, ref InodeList list, ref Subvolumes subvolumes, ubyte[] buffer,
    out bool aliased, out ulong subvolume) @nogc nothrow
{
    if (list.state != Step.item)
        return list.state;
    if (list.node == list.head)
        return Step.end;
    immutable inode = list.node - walk.inodeList;
    if (!kernelPointer(list.node) || !kernelPointer(inode))
        return Step.changed;

    // Where the members are from the start of the inode: the root of a
    // btrfs_inode is before it.
    long start = min(layout.inode.sb, walk.inodeList, layout.inode.aliases);
    long end = max(layout.inode.sb + 8, walk.inodeList + 16, layout.inode.aliases + 8);
    long root;
    if (list.btrfs)
    {
        auto btrfs = layout.btrfs.get;
        if (!kernelPointer(inode - btrfs.vfsInode))
            return Step.changed;
        root = cast(long) btrfs.root - btrfs.vfsInode;
        start = min(start, root);
        end = max(end, root + 8);
    }
    auto bytes = buffer[0 .. cast(size_t)(end - start)];
    if (reader.read(inode + start, bytes) != ReadStatus.ok)
        return Step.unreadable;
    size_t at(long offset)
    {
        return cast(size_t)(offset - start);
    }
    if (word!ulong(bytes, at(layout.inode.sb)) != list.superblock
        || word!ulong(bytes, at(walk.inodeList + 8)) != list.previous)
        return Step.changed;
    list.previous = list.node;
    list.node = word!ulong(bytes, at(walk.inodeList));
    aliased = word!ulong(bytes, at(layout.inode.aliases)) != 0;
    if (!aliased && list.btrfs && inode != list.btreeInode)
        subvolume = subvolumes.ofRoot(reader, layout.btrfs.get, word!ulong(bytes, at(root)));
    return Step.item;
}
