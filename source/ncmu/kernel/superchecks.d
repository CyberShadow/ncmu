/**
 * What is asked of a superblock that was listed before, for the walks over its
 * inodes and dentries: whether it still is that one, and which cache its inodes
 * are in.
 *
 * A superblock is checked directly before one of its lists is followed. It must
 * still be linked in both directions in `super_blocks`, which one that was taken
 * out is not, being linked to itself, and have the device, type and root it was
 * listed with. It can go or change right after.
 *
 * `super_operations.alloc_inode` of `s_op` makes the inodes of a filesystem. A
 * filesystem without it uses `inode_cache`; one with the function of the shared
 * memory filesystem (tmpfs, devtmpfs and rootfs) `shmem_inode_cache`; any other
 * the cache that its type has in `inodeCaches`, or one that is not known.
 *
 * Safety rules: read-only; a fixed number of reads; only pointers that can be
 * addresses of structs are followed, and function pointers are only compared.
 */
module ncmu.kernel.superchecks;

import ncmu.kernel.data : kernelPointer, Step, word;
import ncmu.kernel.kcore : Reader, ReadStatus;
import ncmu.kernel.layout : FileLayout, WalkLayout;
import ncmu.kernel.superblocks : Superblock;

/// Leaves the superblock in `buffer`, which has `layout.super_.size` bytes, if
/// it is still the listed one.
Step checkSuperblock(File)(ref Reader!File reader, const ref FileLayout layout,
    const ref Superblock superblock, ubyte[] buffer) @nogc nothrow
{
    auto at = layout.super_;
    if (reader.read(superblock.address, buffer[0 .. at.size]) != ReadStatus.ok)
        return Step.unreadable;
    immutable device = word!uint(buffer, at.dev);
    if (device >> 20 != superblock.major || (device & 0xfffff) != superblock.minor
        || word!ulong(buffer, at.type) != superblock.typeAddress
        || word!ulong(buffer, at.root) != superblock.root)
        return Step.changed;
    immutable node = superblock.address + at.list;
    immutable next = word!ulong(buffer, at.list), previous = word!ulong(buffer, at.list + 8);
    if (next == node || previous == node || !kernelPointer(next) || !kernelPointer(previous))
        return Step.changed;
    ubyte[8] forward, back;
    if (reader.read(previous, forward[]) != ReadStatus.ok
        || reader.read(next + 8, back[]) != ReadStatus.ok)
        return Step.unreadable;
    return word!ulong(forward[], 0) == node && word!ulong(back[], 0) == node
        ? Step.item : Step.changed;
}

/// Set `result` to `s_op->alloc_inode` of the superblock at `address`. Returns
/// false if it cannot be read.
bool readAllocator(File)(ref Reader!File reader, const ref FileLayout layout,
    const ref WalkLayout walk, ulong address, out ulong result) @nogc nothrow
{
    ubyte[8] bytes;
    if (reader.read(address + walk.superOps, bytes[]) != ReadStatus.ok)
        return false;
    immutable operations = word!ulong(bytes[], 0);
    if (!kernelPointer(operations)
        || reader.read(operations + walk.allocInode, bytes[]) != ReadStatus.ok)
        return false;
    result = word!ulong(bytes[], 0);
    return true;
}

/// As in tools/cache-census/census.py.
private immutable string[2][] inodeCaches = [
    ["9p", "v9fs_inode_cache"],
    ["aio", "aio_inode_cache"],
    ["bdev", "bdev_cache"],
    ["bpf", "bpf_fs_inode_cache"],
    ["btrfs", "btrfs_inode"],
    ["cifs", "cifs_inode_cache"],
    ["dax", "dax_cache"],
    ["debugfs", "debugfs_inode_cache"],
    ["erofs", "erofs_inode"],
    ["exfat", "exfat_inode_cache"],
    ["ext2", "ext2_inode_cache"],
    ["ext4", "ext4_inode_cache"],
    ["f2fs", "f2fs_inode_cache"],
    ["fuse", "fuse_inode"],
    ["fuseblk", "fuse_inode"],
    ["guest_memfd", "kvm_gmem_inode_cache"],
    ["hugetlbfs", "hugetlbfs_inode_cache"],
    ["iso9660", "isofs_inode_cache"],
    ["mqueue", "mqueue_inode_cache"],
    ["msdos", "fat_inode_cache"],
    ["nfs", "nfs_inode_cache"],
    ["nfs4", "nfs_inode_cache"],
    ["overlay", "ovl_inode"],
    ["proc", "proc_inode_cache"],
    ["shmem", "shmem_inode_cache"],
    ["smb3", "cifs_inode_cache"],
    ["sockfs", "sock_inode_cache"],
    ["squashfs", "squashfs_inode_cache"],
    ["tmpfs", "shmem_inode_cache"],
    ["tracefs", "tracefs_inode_cache"],
    ["vfat", "fat_inode_cache"],
    ["virtiofs", "fuse_inode"],
    ["xfs", "xfs_inode"],
];

/**
 * The cache of the inodes of a filesystem of `type` whose `alloc_inode` is
 * `allocator`, or null if that is not known. `shared_` is the function of the
 * shared memory filesystem, or 0 if that is not known.
 */
string inodeCacheName(const(char)[] type, ulong allocator, ulong shared_) pure nothrow @nogc
{
    if (!allocator)
        return "inode_cache";
    if (allocator == shared_)
        return "shmem_inode_cache";
    foreach (ref entry; inodeCaches)
        if (entry[0] == type)
            return entry[1];
    return null;
}
