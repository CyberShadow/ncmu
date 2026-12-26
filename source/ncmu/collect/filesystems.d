/**
 * The mounted and internal filesystems, from the kernel's list of them, with
 * their nodes in the File hierarchy, for what is found in their memory.
 */
module ncmu.collect.filesystems;

import ncmu.collect.collector : Gap;
import ncmu.collect.filetree;
import ncmu.collect.system : makeDevice, MountPoint, parseDeviceMounts;
import ncmu.kernel.kcore : Reader;
import ncmu.kernel.layout : FileLayout;
import ncmu.kernel.superblocks;
import ncmu.kernel.symbols : KernelSymbols;
import ncmu.model.model : Role;
import std.algorithm : map, sort, uniq;
import std.array : array, join;
import std.format : format;
import std.range : take;

enum untoldBtrfs = "Btrfs subvolumes and metadata are not told apart: the kernel does not " ~
    "describe its Btrfs types.";

struct Filesystems
{
    /// Sorted by address.
    Superblock[] superblocks;
    /// The node of each of `superblocks`.
    uint[] nodes;
    /// The node of each filesystem, by the device number maps gives.
    uint[ulong] devices;
    /// What to say about filesystems and their entries, by the node.
    string[uint] notes;
    /// A filesystem is Btrfs and `untoldBtrfs` applies to it.
    bool lacksBtrfsTypes;
    Gap[] gaps;
}

/// Where what has no path goes: under its filesystem, and under its subvolume
/// where that is told, which `subvolume` 0 says it is not.
uint unidentified(ref FileTree tree, uint filesystem, ulong subvolume)
{
    if (subvolume)
        filesystem = tree.child(filesystem,
            Part(format(subvolumePrefix ~ "%s>", subvolume), Role.ordinary, true));
    return tree.child(filesystem, Part(notIdentified, Role.remainder, true));
}

/// The name of each superblock, as tools/merge-cache-census.py gives it:
/// by device, shortest mount point and filesystem type.
private string[] labels(const Superblock[] superblocks, const MountPoint[][ulong] mounts)
{
    auto result = new string[superblocks.length];
    size_t[string] uses;
    foreach (i, ref superblock; superblocks)
    {
        auto points = makeDevice(superblock.major, superblock.minor) in mounts;
        auto label = format("%s (%s)", points is null ? "not mounted" : (*points)[0].point,
            superblock.type);
        // s_id of a filesystem without a backing device repeats its type.
        if (superblock.id != superblock.type)
            label = superblock.id ~ ": " ~ label;
        result[i] = label;
        ++uses[label];
    }
    foreach (i, ref label; result)
        if (uses[label] > 1)
            label ~= format(" [%s:%s]", superblocks[i].major, superblocks[i].minor);
    return result;
}

private string filesystemNote(const Superblock superblock, const MountPoint[][ulong] mounts)
{
    auto note = format("Device %s:%s.", superblock.major, superblock.minor);
    auto mounted = makeDevice(superblock.major, superblock.minor) in mounts;
    if (mounted !is null)
    {
        auto points = (*mounted).map!(mount => mount.point).uniq.array;
        note ~= " Mounted at " ~ points.take(3).join(", ");
        note ~= points.length > 3 ? format(" and %s more.", points.length - 3) : ".";
        note ~= " Paths below start at the filesystem root.";
    }
    return note;
}

/**
 * List the filesystems and make a node in `tree` for each.
 *
 * Throws KernelDataException if they cannot be listed, and then leaves `tree`
 * as it was.
 */
Filesystems listFilesystems(File)(ref Reader!File reader, const FileLayout layout,
    const KernelSymbols symbols, string mountinfo, ref FileTree tree)
{
    auto listed = readSuperblocks(reader, layout, symbols);
    listed.list.sort!((a, b) => a.address < b.address);

    Filesystems result;
    result.superblocks = listed.list;
    auto mounts = parseDeviceMounts(mountinfo);
    foreach (i, label; labels(result.superblocks, mounts))
    {
        auto superblock = &result.superblocks[i];
        auto node = tree.child(0, Part(label, Role.ordinary, false));
        result.nodes ~= node;
        result.devices[makeDevice(superblock.major, superblock.minor)] = node;
        result.notes[node] = filesystemNote(*superblock, mounts);
        if (superblock.type == "btrfs" && layout.btrfs.isNull)
        {
            result.lacksBtrfsTypes = true;
            result.notes[node] ~= " " ~ untoldBtrfs;
            // Where the metadata goes, which has no name.
            result.notes[tree.child(node, Part(notIdentified, Role.remainder))] = untoldBtrfs;
        }
    }
    if (!listed.complete)
        result.gaps ~= Gap("Lists of filesystems that changed while they were read", 1);
    if (listed.untyped)
        result.gaps ~= Gap("Filesystems whose type could not be read", listed.untyped);
    if (listed.unlocatedMetadata)
        result.gaps ~= Gap("Btrfs filesystems whose metadata could not be told apart",
            listed.unlocatedMetadata);
    return result;
}
