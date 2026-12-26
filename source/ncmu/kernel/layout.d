/**
 * Where the members that naming cached files needs are in the kernel's structs,
 * resolved once from its BTF.
 *
 * Offsets are in bytes from the start of the named struct. A member that is
 * missing or has another size than assumed here is a KernelDataException: a
 * kernel with another layout is not read by guessing. Btrfs types are the one
 * exception, as Btrfs need not be loaded: without them there is no `btrfs`.
 *
 * What the walks over inode lists and dentry trees need is a part of its own,
 * `walks`, which is missing with a reason on a kernel that lists them otherwise,
 * such as through `d_subdirs` (before Linux 6.8). Naming files does not need it.
 *
 * Assumed of x86-64: pointers and `unsigned long` have 8 bytes, a `dev_t` 4,
 * a `struct list_head` is (next, prev), a `struct hlist_head` and a
 * `struct hlist_bl_head` are (first) and a `struct hlist_node` and a
 * `struct hlist_bl_node` are (next, pprev).
 */
module ncmu.kernel.layout;

import ncmu.kernel.btf : Btf;
import ncmu.kernel.data : KernelDataException;
import std.conv : text;
import std.exception : enforce;
import std.typecons : Nullable;

/// struct page.
struct PageLayout
{
    uint size, mapping;
}

/// struct super_block, and what hangs off it and names it.
struct SuperLayout
{
    uint size, list, dev, id, idSize, type, root, fsInfo;
    /// file_system_type.name and vfsmount.mnt_sb.
    uint typeName, mountSuper;
}

/// struct inode. `data` is the embedded address_space, `host` and `nrpages`
/// are members of that, at their offsets in the inode.
struct InodeLayout
{
    uint size, sb, ino, nlink, generation, aliases, data, host, nrpages;
}

/// struct dentry.
struct DentryLayout
{
    uint size, alias_, parent, inode, sb, hashPprev, name, nameLength;
}

/// struct btrfs_inode (`vfsInode`, `root`), btrfs_root (`rootId`, not aligned)
/// and btrfs_fs_info (`btreeInode`).
struct BtrfsLayout
{
    uint vfsInode, root, rootId, btreeInode;
}

/// Where the kernel's lists of inodes and dentries are.
struct WalkLayout
{
    /// inode.i_sb_list.
    uint inodeList;
    /// dentry.d_children and d_sib.
    uint children, sibling;
    /// super_block.s_inodes, s_roots and s_op, and super_operations.alloc_inode.
    uint superInodes, superRoots, superOps, allocInode;
    /// The node by which a dentry is in s_roots: d_sib, or d_hash.
    uint rootNode;
    /// Whether the first pointer of s_roots has a lock in bit 0.
    bool rootsLocked;
}

struct Walks
{
    Nullable!WalkLayout layout;
    /// Why `layout` is missing, in words for users.
    string reason;
}

struct FileLayout
{
    PageLayout page;
    SuperLayout super_;
    InodeLayout inode;
    DentryLayout dentry;
    Nullable!BtrfsLayout btrfs;
    Walks walks;
}

/// The largest struct that is read whole.
enum maxStructBytes = 4096;
/// super_block is larger than the others.
enum maxSuperBytes = 64 * 1024;

private uint member(const Btf btf, string structure, uint size, string[] paths...)
{
    auto field = btf.field(structure, paths);
    enforce!KernelDataException(!field.isNull,
        text("BTF: struct ", structure, " has no member ", paths[0]));
    enforce!KernelDataException(!size || field.get.size == size,
        text("BTF: member ", paths[0], " of struct ", structure, " has ", field.get.size,
            " bytes, not ", size));
    return field.get.offset;
}

private uint wholeSize(const Btf btf, string structure, uint limit)
{
    auto size = btf.structSize(structure);
    enforce!KernelDataException(!size.isNull, "BTF: no struct " ~ structure);
    enforce!KernelDataException(size.get <= limit,
        text("BTF: struct ", structure, " is implausibly large"));
    return size.get;
}

private Walks walkLayout(const Btf btf, const Nullable!BtrfsLayout btrfs)
{
    Walks result;
    if (btf.field("dentry", "d_children").isNull || btf.field("dentry", "d_sib").isNull)
    {
        result.reason = "the kernel lists the entries of folders in a way that is not read";
        return result;
    }
    immutable otherwise = "the kernel lists its inodes and folders in a way that is not read";
    // The read of a Btrfs inode spans from the root of its btrfs_inode.
    if (!btrfs.isNull
        && (btrfs.get.vfsInode > maxStructBytes || btrfs.get.root > maxStructBytes))
    {
        result.reason = otherwise;
        return result;
    }
    try
    {
        WalkLayout walk;
        with (walk)
        {
            inodeList = member(btf, "inode", 16, "i_sb_list");
            children = member(btf, "dentry", 8, "d_children");
            sibling = member(btf, "dentry", 16, "d_sib");
            superInodes = member(btf, "super_block", 16, "s_inodes");
            superRoots = member(btf, "super_block", 8, "s_roots");
            superOps = member(btf, "super_block", 8, "s_op");
            allocInode = member(btf, "super_operations", 8, "alloc_inode");
            rootsLocked = btf.isStruct("super_block", "s_roots", "hlist_bl_head");
            if (rootsLocked)
                rootNode = member(btf, "dentry", 16, "d_hash");
            else if (btf.isStruct("super_block", "s_roots", "hlist_head"))
                rootNode = sibling;
            else
            {
                result.reason = otherwise;
                return result;
            }
        }
        result.layout = walk;
    }
    catch (KernelDataException)
        result.reason = otherwise;
    return result;
}

/// `btrfs` has the Btrfs types, or is null.
FileLayout fileLayout(const Btf btf, const Btf btrfs)
{
    FileLayout layout;
    with (layout.page)
    {
        size = wholeSize(btf, "page", maxStructBytes);
        mapping = member(btf, "page", 8, "mapping");
        enforce!KernelDataException(size % 8 == 0 && mapping % 8 == 0,
            "BTF: struct page is not made of words");
    }
    with (layout.super_)
    {
        size = wholeSize(btf, "super_block", maxSuperBytes);
        list = member(btf, "super_block", 16, "s_list");
        dev = member(btf, "super_block", 4, "s_dev");
        auto found = btf.field("super_block", "s_id");
        id = member(btf, "super_block", 0, "s_id");
        idSize = found.get.size;
        type = member(btf, "super_block", 8, "s_type");
        root = member(btf, "super_block", 8, "s_root");
        fsInfo = member(btf, "super_block", 8, "s_fs_info");
        typeName = member(btf, "file_system_type", 8, "name");
        mountSuper = member(btf, "vfsmount", 8, "mnt_sb");
    }
    with (layout.inode)
    {
        size = wholeSize(btf, "inode", maxStructBytes);
        sb = member(btf, "inode", 8, "i_sb");
        ino = member(btf, "inode", 8, "i_ino");
        nlink = member(btf, "inode", 4, "i_nlink");
        generation = member(btf, "inode", 4, "i_generation");
        aliases = member(btf, "inode", 8, "i_dentry.first");
        data = member(btf, "inode", 0, "i_data");
        host = member(btf, "inode", 8, "i_data.host");
        nrpages = member(btf, "inode", 8, "i_data.nrpages");
    }
    with (layout.dentry)
    {
        size = wholeSize(btf, "dentry", maxStructBytes);
        alias_ = member(btf, "dentry", 16, "d_alias", "d_u.d_alias");
        parent = member(btf, "dentry", 8, "d_parent");
        inode = member(btf, "dentry", 8, "d_inode");
        sb = member(btf, "dentry", 8, "d_sb");
        hashPprev = member(btf, "dentry", 8, "d_hash.pprev");
        name = member(btf, "dentry", 8, "d_name.name");
        nameLength = member(btf, "dentry", 4, "d_name.len");
    }
    // Missing Btrfs types lose only what they are needed for.
    if (btrfs !is null && !btrfs.field("btrfs_inode", "vfs_inode").isNull
        && !btrfs.field("btrfs_inode", "root").isNull
        && !btrfs.field("btrfs_root", "root_key.objectid").isNull
        && !btrfs.field("btrfs_fs_info", "btree_inode").isNull)
        layout.btrfs = BtrfsLayout(member(btrfs, "btrfs_inode", 0, "vfs_inode"),
            member(btrfs, "btrfs_inode", 8, "root"),
            member(btrfs, "btrfs_root", 8, "root_key.objectid"),
            member(btrfs, "btrfs_fs_info", 8, "btree_inode"));
    layout.walks = walkLayout(btf, layout.btrfs);
    return layout;
}
