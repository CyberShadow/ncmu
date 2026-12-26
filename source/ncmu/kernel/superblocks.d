/**
 * The kernel's list of superblocks, the mounted filesystems of all mount
 * namespaces and the internal ones.
 *
 * `super_blocks` is the head of a `struct list_head` list through
 * `super_block.s_list`. The list is read once, without a lock, so it can change
 * meanwhile. Safety rules: read-only; every node must be linked back to the one
 * before it, addresses cannot repeat, and the number of nodes is bounded.
 * At the first node that fails a check or cannot be read, the walk ends and
 * says that it is incomplete. A filesystem whose type name cannot be read
 * is left out, and a Btrfs whose metadata inode cannot be found has none.
 *
 * The shared memory filesystem that memfd, SysV segments and shared anonymous
 * memory live in is `shm_mnt->mnt_sb`, and the one of block device inodes is
 * `blockdev_superblock`. A Btrfs keeps the inode of its metadata in
 * `((struct btrfs_fs_info *) s_fs_info)->btree_inode`.
 */
module ncmu.kernel.superblocks;

import ncmu.kernel.data : KernelDataException, kernelPointer, word;
import ncmu.kernel.kcore : Reader, ReadStatus;
import ncmu.kernel.layout : FileLayout;
import ncmu.kernel.symbols : KernelSymbols;
import std.algorithm : countUntil;

enum SuperKind : ubyte { ordinary, sharedMemory, blockDevices }

struct Superblock
{
    ulong address;
    uint major, minor;
    /// `s_id` and the name of the filesystem type, as the kernel has them.
    string id, type;
    /// Where its `struct file_system_type` is.
    ulong typeAddress;
    /// The root dentry.
    ulong root;
    /// The inode of the metadata of a Btrfs, or 0.
    ulong btreeInode;
    SuperKind kind;
}

struct Superblocks
{
    Superblock[] list;
    bool complete;
    /// Those left out of `list`, as their type name could not be read.
    size_t untyped;
    /// Those of `list` that are a Btrfs of known types, and whose metadata
    /// inode could not be found.
    size_t unlocatedMetadata;
}

/// More than any system mounts.
private enum maxSuperblocks = 65_536;
private enum maxTypeName = 32;

private bool readWord(File)(ref Reader!File reader, ulong address, out ulong value)
{
    ubyte[8] bytes;
    if (reader.read(address, bytes[]) != ReadStatus.ok)
        return false;
    value = word!ulong(bytes[], 0);
    return true;
}

/// The bytes up to the first 0, or null without one.
private string terminated(const(ubyte)[] bytes)
{
    auto end = bytes.countUntil(0);
    return end < 0 ? null : (cast(const(char)[]) bytes[0 .. end]).idup;
}

/// Throws KernelDataException if the list cannot be begun.
Superblocks readSuperblocks(File)(ref Reader!File reader, const FileLayout layout,
    const KernelSymbols symbols)
{
    auto at = layout.super_;
    ulong shared_, devices, mount;
    if (readWord(reader, symbols.shmMnt, mount) && kernelPointer(mount))
        readWord(reader, mount + at.mountSuper, shared_);
    readWord(reader, symbols.blockdevSuperblock, devices);

    auto head = symbols.superBlocks;
    ulong node;
    if (!readWord(reader, head, node) || !kernelPointer(node))
        throw new KernelDataException("kernel memory: the list of filesystems cannot be read");

    Superblocks result;
    auto block = new ubyte[at.size];
    bool[ulong] visited;
    for (ulong previous = head; node != head; previous = node, node = word!ulong(block, at.list))
    {
        immutable address = node - at.list;
        if (visited.length == maxSuperblocks || node in visited
            || !kernelPointer(node) || !kernelPointer(address)
            || reader.read(address, block) != ReadStatus.ok
            || word!ulong(block, at.list + 8) != previous)
            return result;

        visited[node] = true;
        Superblock entry;
        entry.address = address;
        auto device = word!uint(block, at.dev);
        entry.major = device >> 20;
        entry.minor = device & 0xfffff;
        entry.id = terminated(block[at.id .. at.id + at.idSize]);
        auto type = word!ulong(block, at.type);
        ulong name;
        ubyte[maxTypeName] bytes;
        if (kernelPointer(type) && readWord(reader, type + at.typeName, name)
            && kernelPointer(name & ~7UL) && reader.read(name, bytes[]) == ReadStatus.ok)
            entry.type = terminated(bytes[]);
        // Without its type, a superblock cannot be named or understood.
        if (!entry.type.length)
        {
            ++result.untyped;
            continue;
        }
        entry.typeAddress = type;
        entry.root = word!ulong(block, at.root);
        entry.kind = entry.address == shared_ ? SuperKind.sharedMemory
            : entry.address == devices ? SuperKind.blockDevices : SuperKind.ordinary;
        if (entry.type == "btrfs" && !layout.btrfs.isNull)
        {
            auto info = word!ulong(block, at.fsInfo);
            ulong inode;
            if (kernelPointer(info) && readWord(reader, info + layout.btrfs.get.btreeInode, inode)
                && kernelPointer(inode))
                entry.btreeInode = inode;
            else
                ++result.unlocatedMetadata;
        }
        result.list ~= entry;
    }
    result.complete = true;
    return result;
}
