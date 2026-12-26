/// Kernel memory as `ncmu.collect.files` reads it, made up for tests: objects
/// with the offsets of `testLayout`, in one segment of a core.
module ncmu.kernel.image_test;

version (unittest):
import ncmu.kernel.kcore_test : Disk, Fault, Load, elfImage;
import ncmu.kernel.layout;
import ncmu.kernel.symbols : KernelSymbols;
import std.bitmanip : nativeToLittleEndian;
import std.typecons : nullable;

/// Offsets made up to be small. Members keep their sizes and do not overlap.
/// With `rootsLocked`, `s_roots` is an `hlist_bl_head` through `d_hash`.
package(ncmu) FileLayout testLayout(bool rootsLocked = false)
{
    return FileLayout(
        PageLayout(64, 24),
        //          size list dev id idSize type root fsInfo typeName mountSuper
        SuperLayout(128, 16, 32, 40, 16, 56, 64, 72, 8, 16),
        //          size sb ino nlink generation aliases data host nrpages
        InodeLayout(96, 8, 16, 24, 28, 32, 48, 48, 56),
        //           size alias parent inode sb hashPprev name nameLength
        DentryLayout(144, 8, 24, 32, 40, 104, 56, 64),
        //                 vfsInode root rootId btreeInode
        nullable(BtrfsLayout(64, 8, 9, 16)),
        //  inodeList children sibling superInodes superRoots superOps allocInode rootNode locked
        Walks(nullable(WalkLayout(64, 112, 120, 80, 96, 104, 8, rootsLocked ? 96 : 120,
            rootsLocked))));
}

/// Where a short name is in its dentry, and the longest with its 0.
private enum inlineName = 72, inlineBytes = 24;

package(ncmu) struct KernelImage
{
    enum ulong base = 0xffff_8880_0000_0000;
    /// Where the memory starts in the core file.
    enum fileOffset = 64 + 56;

    ubyte[] heap;
    KernelSymbols symbols;
    /// Addresses of the superblocks, in the order of the list.
    ulong[] superblocks;
    size_t dentries;
    private FileLayout layout;
    private ulong[string] types;
    private ulong[ulong] lastAlias;
    /// The pointer that the next child of a folder, or root of a superblock, goes in.
    private ulong[ulong] lastLink;
    /// `alloc_inode` of the filesystems of a type.
    private ulong[string] allocators;

    static KernelImage create(bool rootsLocked = false)
    {
        KernelImage image;
        image.layout = testLayout(rootsLocked);
        image.symbols.superBlocks = image.allocate(16);
        image.symbols.shmMnt = image.allocate(8);
        image.symbols.blockdevSuperblock = image.allocate(8);
        return image;
    }

    ulong allocate(size_t size)
    {
        auto address = base + heap.length;
        heap.length += (size + 7) & ~size_t(7);
        return address;
    }

    void put(T)(ulong address, T value)
    {
        auto at = cast(size_t)(address - base);
        heap[at .. at + T.sizeof] = nativeToLittleEndian(value)[];
    }

    void text(ulong address, const(char)[] value)
    {
        auto at = cast(size_t)(address - base);
        heap[at .. at + value.length] = cast(const(ubyte)[]) value;
    }

    ulong get(ulong address) const
    {
        ulong value;
        foreach_reverse (i; 0 .. 8)
            value = value << 8 | heap[cast(size_t)(address - base) + i];
        return value;
    }

    /// A superblock with its root dentry, at the end of the list.
    ulong filesystem(uint major, uint minor, string id, string type)
    {
        auto at = layout.super_;
        auto sb = allocate(at.size);
        put(sb + at.dev, major << 20 | minor);
        text(sb + at.id, id);
        if (type !in types)
        {
            auto name = allocate(32);
            text(name, type);
            auto structure = allocate(16);
            put(structure + at.typeName, name);
            types[type] = structure;
        }
        put(sb + at.type, types[type]);
        auto walk = layout.walks.layout.get;
        put(sb + walk.superInodes, sb + walk.superInodes);
        put(sb + walk.superInodes + 8, sb + walk.superInodes);
        allocator(sb, allocators.require(type, 0xffff_ffff_8100_0000 + 16 * allocators.length));
        auto root = newDentry(sb, "/", 0, true);
        put(root + layout.dentry.parent, root);
        put(sb + at.root, root);
        superblocks ~= sb;
        return sb;
    }

    /// Give a superblock an `s_op` with this `alloc_inode`.
    void allocator(ulong sb, ulong function_)
    {
        auto walk = layout.walks.layout.get;
        auto operations = allocate(16);
        put(operations + walk.allocInode, function_);
        put(sb + walk.superOps, operations);
    }

    /// Link the list as `superblocks` has it.
    void link()
    {
        auto nodes = [symbols.superBlocks];
        foreach (sb; superblocks)
            nodes ~= sb + layout.super_.list;
        foreach (i, node; nodes)
        {
            put(node, nodes[(i + 1) % $]);
            put(node + 8, nodes[(i + $ - 1) % $]);
        }
    }

    ulong root(ulong sb) const
    {
        return get(sb + layout.super_.root);
    }

    void sharedMemory(ulong sb)
    {
        auto mount = allocate(24);
        put(mount + layout.super_.mountSuper, sb);
        put(symbols.shmMnt, mount);
    }

    void blockDevices(ulong sb)
    {
        put(symbols.blockdevSuperblock, sb);
    }

    void btreeInode(ulong sb, ulong inode)
    {
        auto info = allocate(32);
        put(info + layout.btrfs.get.btreeInode, inode);
        put(sb + layout.super_.fsInfo, info);
    }

    /// An inode with a cached page. A Btrfs one is part of a btrfs_inode, which
    /// `subvolume` then says.
    ulong inode(ulong sb, ulong ino, uint links = 1, uint subvolume = 0)
    {
        auto at = layout.inode;
        auto btrfs = layout.btrfs.get;
        auto outer = allocate(btrfs.vfsInode + at.size);
        auto address = outer + btrfs.vfsInode;
        put(address + at.sb, sb);
        put(address + at.ino, ino);
        put(address + at.nlink, links);
        put(address + at.generation, 1u);
        put(address + at.host, address);
        put(address + at.nrpages, 1UL);
        auto walk = layout.walks.layout.get;
        auto node = address + walk.inodeList, head = sb + walk.superInodes;
        auto last = get(head + 8);
        put(node, head);
        put(node + 8, last);
        put(last, node);
        put(head + 8, node);
        if (subvolume)
        {
            auto root = allocate(24);
            put(outer + btrfs.root, root);
            put(root + btrfs.rootId, ulong(subvolume));
        }
        return address;
    }

    ulong mapping(ulong inode) const
    {
        return inode + layout.inode.data;
    }

    private ulong newDentry(ulong sb, const(char)[] name, ulong inode, bool hashed)
    {
        auto at = layout.dentry;
        auto address = allocate(at.size);
        ++dentries;
        put(address + at.sb, sb);
        put(address + at.nameLength, cast(uint) name.length);
        auto bytes = name.length < inlineBytes
            ? address + inlineName : allocate(name.length + 1);
        text(bytes, name);
        put(address + at.name, bytes);
        if (hashed)
            put(address + at.hashPprev, address);
        if (inode)
            attach(address, inode);
        return address;
    }

    /// Make `dentry` the last of the dentries of `inode`.
    void attach(ulong dentry, ulong inode)
    {
        put(dentry + layout.dentry.inode, inode);
        auto alias_ = dentry + layout.dentry.alias_;
        auto previous = lastAlias.get(inode, inode + layout.inode.aliases);
        put(previous, alias_);
        put(alias_ + 8, previous);
        lastAlias[inode] = alias_;
    }

    /// A dentry under `parent`, the last of `inode`'s if it has one.
    ulong dentry(ulong parent, const(char)[] name, ulong inode = 0, bool hashed = true)
    {
        auto address = newDentry(get(parent + layout.dentry.sb), name, inode, hashed);
        put(address + layout.dentry.parent, parent);
        auto walk = layout.walks.layout.get;
        append(parent + walk.children, address + walk.sibling);
        return address;
    }

    /// Put `node` last in the `hlist` that begins at `head`.
    private void append(ulong head, ulong node)
    {
        auto link = lastLink.get(head, head);
        // The lock of an hlist_bl_head stays.
        put(link, node | (get(link) & 1));
        put(node + 8, link);
        lastLink[head] = node;
    }

    /// Put a root in the list of the alternate roots of its filesystem.
    void listRoot(ulong root)
    {
        auto walk = layout.walks.layout.get;
        append(get(root + layout.dentry.sb) + walk.superRoots, root + walk.rootNode);
    }

    /// An alternate root for `inode`.
    ulong alternateRoot(ulong sb, ulong inode)
    {
        auto address = newDentry(sb, "/", inode, false);
        put(address + layout.dentry.parent, address);
        listRoot(address);
        return address;
    }

    /// A dentry that was never connected: its own parent.
    ulong detached(ulong sb, const(char)[] name, ulong inode)
    {
        auto address = newDentry(sb, name, inode, false);
        put(address + layout.dentry.parent, address);
        return address;
    }

    /// Link the list and give the core file of the memory. It shares `heap`, so
    /// later changes show in it; nothing more may be allocated.
    Disk disk()
    {
        link();
        core = elfImage([Load(base, heap.length, fileOffset)]) ~ heap;
        heap = core[fileOffset .. $];
        return Disk(core);
    }

    private ubyte[] core;

    /// A fault of the reads of `length` bytes at `address`.
    static Fault fault(ulong address, size_t length, ptrdiff_t result)
    {
        auto offset = fileOffset + (address - base);
        return Fault(offset, offset + length, result);
    }
}
