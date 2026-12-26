module ncmu.kernel.layout_test;

version (unittest):
import ncmu.kernel.btf;
import ncmu.kernel.btf_test : BtfBuilder, Member;
import ncmu.kernel.data : KernelDataException;
import ncmu.kernel.layout;
import std.algorithm : canFind;
import std.exception : collectException;
import std.format : format;

/// How the types differ from those of a kernel that can be read.
private struct Change
{
    /// "struct.member" to leave out, or a struct.
    string without;
    /// "struct.member" to give 2 bytes.
    string narrow;
    /// "struct.member" to move 4 bytes on.
    string shifted;
    uint pageSize = 64, inodeSize = 600, superSize = 1408;
    /// The struct of s_roots.
    string rootsHead = "hlist_bl_head";
    /// The entries of a folder are in `d_subdirs`, as before Linux 6.8.
    bool subdirs;
    /// Where btrfs_inode.vfs_inode and btrfs_inode.root are.
    uint vfsInode = 80, btrfsRoot;
}

/// Raw BTF bytes with the structs that are asked for, of the kernel or of Btrfs.
private ubyte[] typesData(bool btrfsModule, Change change = Change.init)
{
    auto b = BtfBuilder.create();
    immutable short_ = b.integer("short", 2);
    immutable u32 = b.integer("int", 4);
    immutable u64 = b.integer("long", 8);
    immutable ch = b.integer("char", 1);
    immutable ptr = b.pointer(0);

    Member at(string structure, string name, uint type, uint offset)
    {
        auto full = structure ~ "." ~ name;
        return Member(full == change.without ? "gone" : name,
            full == change.narrow ? short_ : type,
            (offset + (full == change.shifted ? 4 : 0)) * 8);
    }

    uint structure(string name, uint size, const Member[] members...)
    {
        return b.structure(name == change.without ? "gone" : name, size, members);
    }

    immutable list = structure("list_head", 16, Member("next", ptr, 0), Member("prev", ptr, 64));
    immutable hhead = structure("hlist_head", 8, Member("first", ptr, 0));
    immutable hnode = structure("hlist_node", 16, Member("next", ptr, 0),
        Member("pprev", ptr, 64));
    immutable blhead = structure("hlist_bl_head", 8, Member("first", ptr, 0));
    immutable otherHead = structure("rhlist_head", 8, Member("first", ptr, 0));

    if (btrfsModule)
    {
        immutable vfs = b.structure("vfs", 96);
        structure("btrfs_inode", (change.vfsInode > change.btrfsRoot ? change.vfsInode
                : change.btrfsRoot) + 120,
            at("btrfs_inode", "root", ptr, change.btrfsRoot),
            at("btrfs_inode", "vfs_inode", vfs, change.vfsInode));
        immutable key = structure("btrfs_key", 17, Member("objectid", u64, 0));
        structure("btrfs_root", 100, at("btrfs_root", "root_key", key, 9));
        structure("btrfs_fs_info", 100, at("btrfs_fs_info", "btree_inode", ptr, 24));
        return b.data;
    }

    structure("page", change.pageSize, at("page", "flags", u64, 0),
        at("page", "mapping", ptr, 24));
    immutable name = b.array(ch, 32);
    structure("super_block", change.superSize, at("super_block", "s_list", list, 0),
        at("super_block", "s_dev", u32, 16), at("super_block", "s_id", name, 40),
        at("super_block", "s_type", ptr, 72), at("super_block", "s_root", ptr, 80),
        at("super_block", "s_fs_info", ptr, 88), at("super_block", "s_op", ptr, 96),
        at("super_block", "s_roots", change.rootsHead == "hlist_bl_head" ? blhead
            : change.rootsHead == "hlist_head" ? hhead : otherHead, 104),
        at("super_block", "s_inodes", list, 112));
    structure("super_operations", 80, at("super_operations", "alloc_inode", ptr, 8));
    structure("file_system_type", 72, at("file_system_type", "name", ptr, 8));
    structure("vfsmount", 32, at("vfsmount", "mnt_sb", ptr, 16));
    immutable space = structure("address_space", 192, at("address_space", "host", ptr, 0),
        at("address_space", "nrpages", u64, 88));
    structure("inode", change.inodeSize, at("inode", "i_sb", ptr, 40),
        at("inode", "i_ino", u64, 64), at("inode", "i_nlink", u32, 72),
        at("inode", "i_generation", u32, 76), at("inode", "i_dentry", hhead, 304),
        at("inode", "i_data", space, 360), at("inode", "i_sb_list", list, 560));
    immutable union_ = b.union_("alias_union", 16, at("alias_union", "d_alias", hnode, 0));
    immutable qstr = structure("qstr", 16, at("qstr", "len", u32, 4),
        at("qstr", "name", ptr, 8));
    immutable children = change.subdirs
        ? [at("dentry", "d_child", list, 120), at("dentry", "d_subdirs", list, 136)]
        : [at("dentry", "d_sib", hnode, 120), at("dentry", "d_children", hhead, 136)];
    structure("dentry", 192, [at("dentry", "d_hash", hnode, 8),
        at("dentry", "d_parent", ptr, 24), at("dentry", "d_name", qstr, 32),
        at("dentry", "d_inode", ptr, 48), at("dentry", "d_sb", ptr, 104),
        at("dentry", "d_u", union_, 176)] ~ children);
    return b.data;
}

/// BTF with the structs that are asked for, of the kernel or of Btrfs.
private Btf types(bool btrfsModule, Change change = Change.init)
{
    return new Btf(typesData(btrfsModule, change));
}

/// Raw base kernel BTF bytes matching `fileLayout`, for tests in other packages.
package(ncmu) ubyte[] kernelLayoutBtf()
{
    return typesData(false);
}

unittest // Offsets are those the BTF gives.
{
    auto layout = fileLayout(types(false), types(true));
    assert(layout.page == PageLayout(64, 24));
    assert(layout.super_ == SuperLayout(1408, 0, 16, 40, 32, 72, 80, 88, 8, 16));
    assert(layout.inode == InodeLayout(600, 40, 64, 72, 76, 304, 360, 360, 448));
    assert(layout.dentry == DentryLayout(192, 176, 24, 48, 104, 16, 40, 36));
    assert(layout.btrfs.get == BtrfsLayout(80, 0, 9, 24));
}

unittest // A kernel without what naming needs is refused, with the member's name.
{
    static immutable members = ["page.mapping", "super_block.s_list", "super_block.s_dev",
        "super_block.s_id", "super_block.s_type", "super_block.s_root",
        "super_block.s_fs_info", "file_system_type.name", "vfsmount.mnt_sb", "inode.i_sb",
        "inode.i_ino", "inode.i_nlink", "inode.i_generation", "inode.i_dentry",
        "inode.i_data", "address_space.host", "address_space.nrpages", "alias_union.d_alias",
        "dentry.d_parent", "dentry.d_inode", "dentry.d_sb", "dentry.d_hash",
        "dentry.d_name", "qstr.name", "qstr.len"];
    foreach (member; members)
    {
        Change change = { without: member };
        auto error = collectException!KernelDataException(fileLayout(types(false, change), null));
        assert(error !is null, member);
        assert(error.msg.canFind("has no member"), error.msg);
    }
    foreach (structure; ["page", "super_block", "inode", "dentry"])
    {
        Change change = { without: structure };
        auto error = collectException!KernelDataException(fileLayout(types(false, change), null));
        assert(error !is null && error.msg == "BTF: no struct " ~ structure, structure);
    }
}

unittest // A member of another size than assumed is refused.
{
    foreach (member; ["page.mapping", "super_block.s_dev", "super_block.s_type", "inode.i_ino",
            "inode.i_nlink", "address_space.nrpages", "dentry.d_parent", "qstr.len"])
    {
        Change change = { narrow: member };
        auto error = collectException!KernelDataException(fileLayout(types(false, change), null));
        assert(error !is null && error.msg.canFind("has 2 bytes"), member);
    }
}

unittest // Structs too large to be read, and a struct page not made of words, are refused.
{
    foreach (change; [Change(null, null, null, 65), Change(null, null, null, 8192),
            Change(null, null, null, 64, maxStructBytes + 1),
            Change(null, null, null, 64, 600, maxSuperBytes + 1),
            Change(null, null, "page.mapping")])
        assert(collectException!KernelDataException(fileLayout(types(false, change), null))
            !is null, format("%s", change));
    fileLayout(types(false, Change(null, null, null, 64, maxStructBytes, maxSuperBytes)), null);
}

unittest // Without all of the Btrfs types, only they are missing.
{
    assert(fileLayout(types(false), null).btrfs.isNull);
    foreach (member; ["btrfs_inode.vfs_inode", "btrfs_inode.root", "btrfs_root.root_key",
            "btrfs_fs_info.btree_inode"])
    {
        Change change = { without: member };
        assert(fileLayout(types(false), types(true, change)).btrfs.isNull, member);
    }
}

unittest // Where the walks find their lists, with either kind of list of roots.
{
    auto locked = fileLayout(types(false), null).walks;
    assert(locked.reason is null);
    assert(locked.layout.get == WalkLayout(560, 136, 120, 112, 104, 96, 8, 8, true));
    Change change = { rootsHead: "hlist_head" };
    auto open = fileLayout(types(false, change), null).walks;
    assert(open.layout.get == WalkLayout(560, 136, 120, 112, 104, 96, 8, 120, false));
}

unittest // A kernel that lists otherwise has a reason for the walks, and names files.
{
    enum otherwise = "the kernel lists its inodes and folders in a way that is not read";
    enum entries = "the kernel lists the entries of folders in a way that is not read";
    void refused(Change change, string reason)
    {
        auto layout = fileLayout(types(false, change), null);
        assert(layout.walks.layout.isNull && layout.walks.reason == reason,
            format("%s: %s", change, layout.walks.reason));
        assert(layout.dentry == DentryLayout(192, 176, 24, 48, 104, 16, 40, 36));
    }
    foreach (member; ["inode.i_sb_list", "super_block.s_inodes", "super_block.s_roots",
            "super_block.s_op", "super_operations.alloc_inode"])
    {
        refused(Change(member), otherwise);
        refused(Change(null, member), otherwise);
    }
    foreach (member; ["dentry.d_children", "dentry.d_sib"])
        refused(Change(member), entries);
    Change subdirs = { subdirs: true };
    refused(subdirs, entries);
    Change head = { rootsHead: "rhlist_head" };
    refused(head, otherwise);
}

unittest // A btrfs_inode too large for the read of an inode stops only the walks.
{
    Change change = { vfsInode: maxStructBytes + 8 };
    auto layout = fileLayout(types(false), types(true, change));
    assert(layout.walks.layout.isNull && !layout.btrfs.isNull);
    change.vfsInode = maxStructBytes;
    assert(!fileLayout(types(false), types(true, change)).walks.layout.isNull);
}

unittest // An outlying btrfs_inode.root offset stops only the walks.
{
    Change change = { btrfsRoot: maxStructBytes };
    assert(!fileLayout(types(false), types(true, change)).walks.layout.isNull);
    change.btrfsRoot += 8;
    auto layout = fileLayout(types(false), types(true, change));
    assert(layout.walks.layout.isNull && !layout.btrfs.isNull);
}
