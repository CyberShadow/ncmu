/**
 * The dentries of a filesystem: its roots, and the entries of its folders.
 *
 * A folder lists its entries with the `struct hlist_head` `d_children`, through
 * `d_sib`, in which each node's `pprev` points to the pointer to it. Among them
 * are positive and negative dentries and the cursors of open folders. A dentry's
 * inode is counted where the dentry is the first of the inode's aliases, which
 * it is if its `d_alias.pprev` points to `i_dentry` of that inode; the inode is
 * not read for this.
 *
 * The root of a filesystem, `s_root`, is its own parent. So are the alternate
 * roots, such as of the subvolumes of a Btrfs that are mounted, which are in
 * `s_roots`: a `struct hlist_head` list through `d_sib`, or, on older kernels,
 * a `struct hlist_bl_head` list through `d_hash`, whose first pointer has a lock
 * in bit 0. The main root can be among them.
 *
 * Safety rules: read-only; the lists are read without a lock, so each entry must
 * name the parent and superblock it was found by and be linked back to the
 * pointer it was reached by, and at the first that does not, or cannot be read,
 * the list ends. A folder can wait long to be opened, so its first entry is not
 * kept from when it was found: opening reads the folder again, and follows its
 * list only if the parent and superblock are still those it was found with. One
 * freed and reused under the same parent and superblock cannot be told so until
 * `unchanged`, which compares the name of a folder that is shown.
 *
 * One read per dentry, one more for a name that is not in it, which is made only
 * for one with entries of its own, and one when such a folder is opened; names
 * are bounded, and hold no 0. A list that changes under the walk can have no
 * end, and a folder can be found below itself, so the caller bounds how many
 * entries and how many levels it takes.
 */
module ncmu.kernel.dentrylists;

import ncmu.kernel.data : kernelPointer, Step, word;
import ncmu.kernel.dentries : DentryStatus, readName;
import ncmu.kernel.inodelist : Subvolumes;
import ncmu.kernel.kcore : Reader, ReadStatus;
import ncmu.kernel.layout : FileLayout, WalkLayout;
import ncmu.kernel.superblocks : Superblock;
import ncmu.kernel.superchecks : checkSuperblock;
import std.algorithm : max, min;

/// A dentry with entries, as plain values: one job can find it, another list it
/// and a third check it.
struct Folder
{
    ulong address, parent;
    /// The index of its superblock, among those of the walk.
    uint superblock;
}

/// A dentry.
struct Listed
{
    /// Its inode counts here.
    bool counted;
    bool hasChildren;
    ulong inode;
    /// Of one with entries of its own.
    Folder folder;
}

/// A place in the entries of a folder.
struct ChildList
{
    ulong folder, superblock;
    /// Where the pointer to the next node is, and what it says.
    ulong link, node;
    uint index;
    /// Why the list cannot be begun, or `item`.
    Step state;
}

/// Open the entries of `folder`, which is of the superblock at `superblock`.
/// `buffer` has `layout.dentry.size` bytes.
ChildList childList(File)(ref Reader!File reader, const ref FileLayout layout,
    const ref WalkLayout walk, Folder folder, ulong superblock, ubyte[] buffer) @nogc nothrow
{
    auto at = layout.dentry;
    ChildList list;
    immutable start = min(at.parent, at.sb, walk.children);
    immutable end = max(at.parent, at.sb, walk.children) + 8;
    if (reader.read(folder.address + start, buffer[0 .. end - start]) != ReadStatus.ok)
        list.state = Step.unreadable;
    else if (word!ulong(buffer, at.parent - start) != folder.parent
        || word!ulong(buffer, at.sb - start) != superblock)
        list.state = Step.changed;
    else
        list = ChildList(folder.address, superblock, folder.address + walk.children,
            word!ulong(buffer, walk.children - start), folder.superblock);
    return list;
}

/// What the dentry at `address`, whose bytes are in `buffer`, says.
private Listed listed(const ref FileLayout layout, const ref WalkLayout walk, ulong address,
    const(ubyte)[] buffer, uint superblock) @nogc nothrow
{
    auto at = layout.dentry;
    Listed result;
    result.inode = word!ulong(buffer, at.inode);
    immutable link = word!ulong(buffer, at.alias_ + 8);
    result.counted = kernelPointer(result.inode) && kernelPointer(link)
        && link == result.inode + layout.inode.aliases;
    result.hasChildren = word!ulong(buffer, walk.children) != 0;
    result.folder = Folder(address, word!ulong(buffer, at.parent), superblock);
    return result;
}

/// The next entry. `buffer` has `layout.dentry.size` bytes and `name`
/// `maxName + 1`; `entryName` is in one of them, and is read only for an entry
/// with entries of its own.
Step nextChild(File)(ref Reader!File reader, const ref FileLayout layout,
    const ref WalkLayout walk, ref ChildList list, ubyte[] buffer, ubyte[] name, out Listed entry,
    out const(char)[] entryName) @nogc nothrow
{
    if (list.state != Step.item)
        return list.state;
    if (!list.node)
        return Step.end;
    auto at = layout.dentry;
    immutable address = list.node - walk.sibling;
    if (!kernelPointer(list.node) || !kernelPointer(address))
        return Step.changed;
    if (reader.read(address, buffer[0 .. at.size]) != ReadStatus.ok)
        return Step.unreadable;
    if (word!ulong(buffer, at.parent) != list.folder || word!ulong(buffer, at.sb) != list.superblock
        || word!ulong(buffer, walk.sibling + 8) != list.link)
        return Step.changed;
    entry = listed(layout, walk, address, buffer, list.index);
    if (entry.hasChildren)
    {
        final switch (readName(reader, at, address, buffer[0 .. at.size], name, entryName))
        {
            case DentryStatus.ok:
                break;
            case DentryStatus.unreadable:
                return Step.unreadable;
            case DentryStatus.changed:
                return Step.changed;
            case DentryStatus.none:
                assert(false);
        }
    }
    list.link = list.node;
    list.node = word!ulong(buffer, walk.sibling);
    return Step.item;
}

/// A place in the roots of a filesystem.
struct RootList
{
    ulong superblock, mainRoot;
    /// Where the pointer to the next node of `s_roots` is, and what it says.
    ulong link, node;
    uint index;
    /// The main root was not given yet, or was found in `s_roots`.
    bool atMain, passedMain;
    /// Whether the subvolume of a root is told.
    bool btrfs;
    /// Why the list cannot be begun, or `item`.
    Step state;
}

/// The roots of a filesystem, which is number `index` of the walk. `buffer` has
/// `layout.super_.size` bytes. One without a main root has none.
RootList rootList(File)(ref Reader!File reader, const ref FileLayout layout,
    const ref WalkLayout walk, const ref Superblock superblock, uint index, ubyte[] buffer)
    @nogc nothrow
{
    RootList list;
    list.state = checkSuperblock(reader, layout, superblock, buffer);
    if (list.state != Step.item)
        return list;
    if (!superblock.root)
    {
        list.state = Step.end;
        return list;
    }
    list.superblock = superblock.address;
    list.mainRoot = superblock.root;
    list.index = index;
    list.link = superblock.address + walk.superRoots;
    list.node = word!ulong(buffer, walk.superRoots);
    if (walk.rootsLocked)
        list.node &= ~1UL;
    list.atMain = true;
    list.btrfs = superblock.type == "btrfs" && !layout.btrfs.isNull;
    return list;
}

/// The next root: the main one first, then the alternate ones, of which the
/// subvolume is told on a Btrfs, or 0. `buffer` has `layout.dentry.size` bytes.
Step nextRoot(File)(ref Reader!File reader, const ref FileLayout layout,
    const ref WalkLayout walk, ref RootList list, ref Subvolumes subvolumes, ubyte[] buffer,
    out Listed entry, out ulong subvolume) @nogc nothrow
{
    if (list.state != Step.item)
        return list.state;
    auto at = layout.dentry;
    // The dentry at `address`, which must be its own parent.
    Step read(ulong address)
    {
        if (!kernelPointer(address))
            return Step.changed;
        if (reader.read(address, buffer[0 .. at.size]) != ReadStatus.ok)
            return Step.unreadable;
        if (word!ulong(buffer, at.parent) != address
            || word!ulong(buffer, at.sb) != list.superblock)
            return Step.changed;
        return Step.item;
    }

    if (list.atMain)
    {
        list.atMain = false;
        immutable step = read(list.mainRoot);
        if (step == Step.item)
            entry = listed(layout, walk, list.mainRoot, buffer, list.index);
        return step;
    }
    while (list.node)
    {
        if (!kernelPointer(list.node))
            return Step.changed;
        immutable address = list.node - walk.rootNode;
        immutable step = read(address);
        if (step != Step.item)
            return step;
        if (word!ulong(buffer, walk.rootNode + 8) != list.link)
            return Step.changed;
        list.link = list.node;
        list.node = word!ulong(buffer, walk.rootNode);
        if (address == list.mainRoot)
        {
            // It is in the list once; a list that changes can give it again.
            if (list.passedMain)
                return Step.changed;
            list.passedMain = true;
            continue;
        }
        entry = listed(layout, walk, address, buffer, list.index);
        if (list.btrfs)
            subvolume = subvolumes.ofInode(reader, layout.btrfs.get, entry.inode);
        return Step.item;
    }
    return Step.end;
}

/// Whether `folder` still has its parent, superblock, at `superblock`, and
/// `name`. The buffers are as for `nextChild`.
bool unchanged(File)(ref Reader!File reader, const ref FileLayout layout, Folder folder,
    ulong superblock, const(char)[] name, ubyte[] buffer, ubyte[] nameBuffer) @nogc nothrow
{
    auto at = layout.dentry;
    const(char)[] now;
    return reader.read(folder.address, buffer[0 .. at.size]) == ReadStatus.ok
        && word!ulong(buffer, at.parent) == folder.parent
        && word!ulong(buffer, at.sb) == superblock
        && readName(reader, at, folder.address, buffer[0 .. at.size], nameBuffer, now)
            == DentryStatus.ok
        && now == name;
}
