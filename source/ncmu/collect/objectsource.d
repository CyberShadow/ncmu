/**
 * The inodes and dentries in kernel memory, as `walkObjects` takes them. The
 * modules under `ncmu.kernel` read and check them; here their cursors are one
 * source for each job, and the listed filesystems are what is walked.
 */
module ncmu.collect.objectsource;

import ncmu.collect.filesystems;
import ncmu.collect.objects;
import ncmu.kernel.data : Step;
import ncmu.kernel.dentries : maxName;
import ncmu.kernel.dentrylists;
import ncmu.kernel.inodelist;
import ncmu.kernel.kcore : Reader;
import ncmu.kernel.layout;
import ncmu.kernel.superblocks;
import ncmu.kernel.superchecks;

/// What one job walks with. Its filesystems are the listed superblocks, by
/// their indices.
struct ObjectSource(File)
{
    alias Handle = Folder;
    alias InodeCursor = InodeList;
    alias RootCursor = RootList;
    alias ChildCursor = ChildList;

    private Reader!File* reader;
    private FileLayout layout;
    private WalkLayout walk;
    private const(Superblock)[] superblocks;
    private Subvolumes subvolumes;
    private ubyte[] superBuffer;
    private ubyte[maxInodeSpan] inodeBuffer;
    private ubyte[maxStructBytes] buffer;
    private ubyte[maxName + 1] name;

    InodeCursor inodes(size_t filesystem) @nogc nothrow
    {
        return inodeList(*reader, layout, walk, superblocks[filesystem], superBuffer);
    }

    WalkStep nextInode(ref InodeCursor cursor, out ListedInode inode) @nogc nothrow
    {
        return walkStep(.nextInode(*reader, layout, walk, cursor, subvolumes, inodeBuffer[],
            inode.aliased, inode.subvolume));
    }

    RootCursor roots(size_t filesystem) @nogc nothrow
    {
        return rootList(*reader, layout, walk, superblocks[filesystem], cast(uint) filesystem,
            superBuffer);
    }

    WalkStep nextRoot(ref RootCursor cursor, out WalkRoot!Handle root) @nogc nothrow
    {
        Listed listed;
        immutable step = .nextRoot(*reader, layout, walk, cursor, subvolumes, buffer[], listed,
            root.subvolume);
        root.entry = entry(listed, null);
        return walkStep(step);
    }

    ChildCursor children(Handle folder) @nogc nothrow
    {
        return childList(*reader, layout, walk, folder, superblocks[folder.superblock].address,
            inodeBuffer[]);
    }

    WalkStep nextChild(ref ChildCursor cursor, out WalkEntry!Handle result) @nogc nothrow
    {
        Listed listed;
        const(char)[] entryName;
        immutable step = .nextChild(*reader, layout, walk, cursor, buffer[], name[], listed,
            entryName);
        result = entry(listed, entryName);
        return walkStep(step);
    }

    bool unchanged(Handle folder, const(char)[] folderName) @nogc nothrow
    {
        return .unchanged(*reader, layout, folder, superblocks[folder.superblock].address,
            folderName, buffer[], name[]);
    }

    private static WalkEntry!Handle entry(const ref Listed listed, const(char)[] name)
        @nogc nothrow pure
    {
        return WalkEntry!Handle(listed.counted, listed.hasChildren, listed.folder, name);
    }

    private static WalkStep walkStep(Step step) @nogc nothrow pure
    {
        final switch (step)
        {
            case Step.item:
                return WalkStep.item;
            case Step.end:
                return WalkStep.end;
            case Step.unreadable:
                return WalkStep.unreadable;
            case Step.changed:
                return WalkStep.changed;
        }
    }
}

/// One source for each of `readers`, over the filesystems of `filesystems`.
/// `layout` must have the walks.
ObjectSource!File[] objectSources(File)(Reader!File[] readers, const FileLayout layout,
    const Filesystems filesystems)
{
    auto sources = new ObjectSource!File[readers.length];
    foreach (i, ref source; sources)
    {
        source.reader = &readers[i];
        source.layout = layout;
        source.walk = layout.walks.layout.get;
        source.superblocks = filesystems.superblocks;
        source.superBuffer = new ubyte[layout.super_.size];
    }
    return sources;
}

/// The filesystems to walk, each with its node and, where it can be told, the
/// cache of its inodes. `layout` must have the walks.
WalkedFilesystem[] walkedFilesystems(File)(ref Reader!File reader, const FileLayout layout,
    const Filesystems filesystems)
{
    auto walk = layout.walks.layout.get;
    ulong shared_;
    foreach (ref superblock; filesystems.superblocks)
        if (superblock.kind == SuperKind.sharedMemory)
            // Stays 0, as unknown, if it cannot be read.
            readAllocator(reader, layout, walk, superblock.address, shared_);
    auto result = new WalkedFilesystem[filesystems.superblocks.length];
    foreach (i, ref superblock; filesystems.superblocks)
    {
        result[i].node = filesystems.nodes[i];
        ulong allocator;
        if (readAllocator(reader, layout, walk, superblock.address, allocator))
            result[i].inodeCache = inodeCacheName(superblock.type, allocator, shared_);
    }
    return result;
}
