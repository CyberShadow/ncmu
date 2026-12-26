/// The walks over inode and dentry lists, over sound and damaged images.
module ncmu.kernel.lists_test;

version (unittest):
import core.stdc.errno : EFAULT;
import ncmu.kernel.data : fourLevelKernelFloor, Step;
import ncmu.kernel.dentrylists;
import ncmu.kernel.image_test;
import ncmu.kernel.inodelist;
import ncmu.kernel.kcore : Reader;
import ncmu.kernel.kcore_test : Disk, elfImage, Fault, FakeFile, Load, openOn;
import ncmu.kernel.layout;
import ncmu.kernel.superblocks;
import ncmu.kernel.superchecks;
import std.algorithm : map;
import std.array : array, replicate;
import std.bitmanip : nativeToLittleEndian;
import std.format : format;

/// Fails one read, counted from 1, and keeps what every read asked for.
private struct Injector
{
    Disk* disk;
    size_t failing;
    size_t reads;
    Fault[1] fault;

    void before(ulong offset, size_t length) @nogc nothrow
    {
        disk.faults = null;
        if (++reads == failing)
        {
            fault[0] = Fault(offset, offset + length, -EFAULT);
            disk.faults = fault[];
        }
    }
}

/// What following a list gave.
private struct Followed
{
    size_t items;
    Step last;
    size_t reads;
}

/// Two filesystems, each with inodes, a folder of four entries, the third of
/// which is a folder with a name outside its dentry, and two alternate roots.
private struct World
{
    KernelImage image;
    FileLayout layout;
    ulong sb, other;
    ulong[] inodes, children, alternates;
    ulong otherInode, otherChild, otherRoot;
    ulong folder, sub;

    Superblock[] listed;
    Disk disk;
    Reader!FakeFile reader;
    Injector injector;

    enum longName = "a folder whose name is too long to be in its dentry";

    ulong root()
    {
        return image.root(sb);
    }

    /// Name the folder, list the filesystems and count reads from here on.
    void begin()
    {
        disk = image.disk();
        openOn(reader, &disk);
        auto result = readSuperblocks(reader, layout, image.symbols);
        assert(result.complete);
        listed = result.list;
        injector.disk = &disk;
        disk.beforeRead = &injector.before;
    }

    ref const(Superblock) superblock()
    {
        foreach (ref entry; listed)
            if (entry.address == sb)
                return entry;
        assert(false);
    }

    private const(WalkLayout) walk()
    {
        return layout.walks.layout.get;
    }

    /// Follow the list of inodes, for at most `limit`.
    Followed followInodes(size_t limit = 1000)
    {
        injector.reads = 0;
        auto walk = walk;
        auto entry = superblock;
        auto buffer = new ubyte[maxSuperBytes];
        auto list = inodeList(reader, layout, walk, entry, buffer);
        Subvolumes subvolumes;
        Followed result;
        while (result.items < limit)
        {
            bool aliased;
            ulong subvolume;
            result.last = nextInode(reader, layout, walk, list, subvolumes, buffer, aliased,
                subvolume);
            if (result.last != Step.item)
                break;
            ++result.items;
        }
        result.reads = injector.reads;
        return result;
    }

    Folder handle(ulong dentry)
    {
        return Folder(dentry, image.get(dentry + layout.dentry.parent), 0);
    }

    /// Follow the entries of `of`, which is read before reads are counted.
    Followed followChildren(Folder of, size_t limit = 1000)
    {
        injector.reads = 0;
        auto walk = walk;
        auto buffer = new ubyte[maxStructBytes], name = new ubyte[4097];
        auto list = childList(reader, layout, walk, of, sb, buffer);
        Followed result;
        while (result.items < limit)
        {
            Listed entry;
            const(char)[] entryName;
            result.last = nextChild(reader, layout, walk, list, buffer, name, entry, entryName);
            if (result.last != Step.item)
                break;
            ++result.items;
        }
        result.reads = injector.reads;
        return result;
    }

    Followed followRoots(size_t limit = 1000)
    {
        injector.reads = 0;
        auto walk = walk;
        auto entry = superblock;
        auto buffer = new ubyte[maxSuperBytes];
        auto list = rootList(reader, layout, walk, entry, 0, buffer);
        Subvolumes subvolumes;
        Followed result;
        while (result.items < limit)
        {
            Listed found;
            ulong subvolume;
            result.last = nextRoot(reader, layout, walk, list, subvolumes, buffer, found,
                subvolume);
            if (result.last != Step.item)
                break;
            ++result.items;
        }
        result.reads = injector.reads;
        return result;
    }
}

private World* world(bool rootsLocked = false, string type = "ext4")
{
    auto w = new World;
    w.layout = testLayout(rootsLocked);
    w.image = KernelImage.create(rootsLocked);
    with (*w)
    {
        sb = image.filesystem(8, 1, "sda1", type);
        other = image.filesystem(8, 2, "sda2", type);
        foreach (i; 0 .. 4)
            inodes ~= image.inode(sb, 10 + i);
        otherInode = image.inode(other, 20);

        folder = image.dentry(image.root(sb), "folder");
        children ~= image.dentry(folder, "a", inodes[0]);
        children ~= image.dentry(folder, "negative");
        sub = image.dentry(folder, longName, inodes[1]);
        image.dentry(sub, "inside");
        children ~= sub;
        children ~= image.dentry(folder, "d", inodes[2]);
        otherChild = image.dentry(image.root(other), "elsewhere", otherInode);

        foreach (i; 0 .. 2)
            alternates ~= image.alternateRoot(sb, inodes[3]);
        image.listRoot(image.root(sb));
        otherRoot = image.alternateRoot(other, otherInode);
    }
    return w;
}

/// The reads of checking a superblock, and of following each sound list.
private enum checkReads = 3, inodeReads = checkReads + 4, childReads = 1 + 4 + 1,
    rootReads = checkReads + 1 + 3;

unittest // Sound lists are followed to their end, with one read for each object, and
// one to open a folder.
{
    foreach (locked; [false, true])
    {
        auto w = world(locked);
        // A lock that is held in the head of s_roots.
        if (locked)
        {
            immutable head = w.sb + w.layout.walks.layout.get.superRoots;
            w.image.put(head, w.image.get(head) | 1);
        }
        w.begin();
        assert(w.followInodes() == Followed(4, Step.end, inodeReads));
        // The folder, its entries and the name that is outside one with entries.
        assert(w.followChildren(w.handle(w.folder)) == Followed(4, Step.end, childReads));
        // The main root is read again where it is in s_roots, and given once.
        assert(w.followRoots() == Followed(3, Step.end, rootReads),
            format("%s", w.followRoots()));
    }
}

unittest // A name outside its dentry is read only for a folder with entries.
{
    auto w = world();
    foreach (i; 0 .. 5)
        w.image.dentry(w.folder, "x".replicate(100) ~ "123"[i % 3], w.inodes[0]);
    w.begin();
    assert(w.followChildren(w.handle(w.folder)) == Followed(9, Step.end, childReads + 5));
}

/// Damage a sound world, then follow one of its lists, which gives `items` and
/// ends with `last`, after at most as many reads as that takes.
private void damaged(scope void delegate(World*) damage, Followed function(World*) follow,
    size_t items, Step last, string what, bool locked = false, size_t line = __LINE__)
{
    auto w = world(locked);
    w.begin();
    damage(w);
    auto found = follow(w);
    assert(found.items == items && found.last == last,
        format("line %s, %s: %s, expected %s items then %s", line, what, found, items, last));
    // Each object read once, the object that fails, a name and a main root.
    assert(found.reads <= checkReads + items + 3, format("line %s, %s: %s reads", line, what,
        found.reads));
}

/// An address in the kernel's half that nothing is at.
private enum nowhere = KernelImage.base + (1UL << 30);

unittest // A list of inodes ends at the first that does not fit.
{
    auto inodes = (World* w) => w.followInodes();
    ulong node(World* w, size_t i)
    {
        return w.inodes[i] + w.layout.walks.layout.get.inodeList;
    }
    void next(World* w, size_t from, ulong to)
    {
        w.image.put(node(w, from), to);
    }
    foreach (to; [0, 1, 2])
        damaged((w) { next(w, 2, node(w, to)); }, inodes, 3, Step.changed, "cycle");
    damaged((w) { next(w, 3, node(w, 0)); }, inodes, 4, Step.changed, "cycle past the head");
    damaged((w) { next(w, 1, 0); }, inodes, 2, Step.changed, "truncated");
    damaged((w) { next(w, 1, nowhere); }, inodes, 2, Step.unreadable, "nowhere");
    damaged((w) { next(w, 1, node(w, 2) + 4); }, inodes, 2, Step.changed, "misaligned");
    damaged((w) { next(w, 1, 0x1000); }, inodes, 2, Step.changed, "user address");
    damaged((w) {
        next(w, 1, w.otherInode + w.layout.walks.layout.get.inodeList);
    }, inodes, 2, Step.changed, "cross-linked");
    damaged((w) { w.image.put(w.inodes[2] + w.layout.inode.sb, w.other); }, inodes, 2,
        Step.changed, "of another filesystem");
    damaged((w) { w.image.put(node(w, 2) + 8, node(w, 0)); }, inodes, 2, Step.changed,
        "linked elsewhere");
    damaged((w) {
        foreach (at; 0 .. w.layout.inode.size / 8)
            w.image.put(w.inodes[2] + 8 * at, 0x6b6b_6b6b_6b6b_6b6bUL);
    }, inodes, 2, Step.changed, "another type");
    damaged((w) {
        foreach (at; 0 .. w.layout.inode.size / 8)
            w.image.put(w.inodes[2] + 8 * at, 0UL);
    }, inodes, 2, Step.changed, "zeroed");
}

unittest // A list of entries ends at the first that does not fit.
{
    auto entries = (World* w) => w.followChildren(w.handle(w.folder));
    ulong node(World* w, size_t i)
    {
        return w.children[i] + w.layout.walks.layout.get.sibling;
    }
    void next(World* w, size_t from, ulong to)
    {
        w.image.put(node(w, from), to);
    }
    foreach (to; [0, 1, 2])
        damaged((w) { next(w, 2, node(w, to)); }, entries, 3, Step.changed, "cycle");
    // An hlist that stops early cannot be told from a shorter one.
    damaged((w) { next(w, 1, 0); }, entries, 2, Step.end, "truncated");
    damaged((w) { next(w, 1, nowhere); }, entries, 2, Step.unreadable, "nowhere");
    damaged((w) { next(w, 1, node(w, 2) + 4); }, entries, 2, Step.changed, "misaligned");
    damaged((w) { next(w, 1, 0x1000); }, entries, 2, Step.changed, "user address");
    damaged((w) {
        next(w, 1, w.otherChild + w.layout.walks.layout.get.sibling);
    }, entries, 2, Step.changed, "cross-linked to another filesystem");
    damaged((w) {
        auto inside = w.image.get(w.sub + w.layout.walks.layout.get.children);
        next(w, 1, inside);
    }, entries, 2, Step.changed, "cross-linked to another folder");
    foreach (member; ["parent", "sb"])
        damaged((w) {
            auto at = member == "parent" ? w.layout.dentry.parent : w.layout.dentry.sb;
            w.image.put(w.children[2] + at, member == "parent" ? w.root : w.other);
        }, entries, 2, Step.changed, "reused: " ~ member);
    damaged((w) { w.image.put(node(w, 2) + 8, node(w, 0)); }, entries, 2, Step.changed,
        "linked elsewhere");
    damaged((w) {
        foreach (at; 0 .. w.layout.dentry.size / 8)
            w.image.put(w.children[2] + 8 * at, 0x6b6b_6b6b_6b6b_6b6bUL);
    }, entries, 2, Step.changed, "another type");
    damaged((w) {
        foreach (at; 0 .. w.layout.dentry.size / 8)
            w.image.put(w.children[2] + 8 * at, 0UL);
    }, entries, 2, Step.changed, "zeroed");
}

unittest // The name of a folder is bounded and checked.
{
    auto entries = (World* w) => w.followChildren(w.handle(w.folder));
    ulong name(World* w)
    {
        return w.image.get(w.sub + w.layout.dentry.name);
    }
    void length(World* w, uint value)
    {
        w.image.put(w.sub + w.layout.dentry.nameLength, value);
    }
    foreach (value; [0, 4097, 1 << 30])
        damaged((w) { length(w, value); }, entries, 2, Step.changed, "length");
    damaged((w) { length(w, cast(uint) World.longName.length - 1); }, entries, 2,
        Step.changed, "unterminated");
    damaged((w) { w.image.put(name(w) + 8, ubyte(0)); }, entries, 2, Step.changed, "holds a 0");
    damaged((w) { w.image.put(w.sub + w.layout.dentry.name, nowhere); }, entries, 2,
        Step.unreadable, "nowhere");
    damaged((w) { w.image.put(w.sub + w.layout.dentry.name, 0x1000UL); }, entries, 2,
        Step.changed, "user address");
    // Of an entry without entries of its own, the name is not looked at.
    damaged((w) { w.image.put(w.children[0] + w.layout.dentry.nameLength, 1u << 30); },
        entries, 4, Step.end, "not read");
}

unittest // Lists of roots end at the first that does not fit.
{
    foreach (locked; [false, true])
    {
        auto roots = (World* w) => w.followRoots();
        ulong node(World* w, ulong dentry)
        {
            return dentry + w.layout.walks.layout.get.rootNode;
        }
        void check(scope void delegate(World*) damage, size_t items, Step last, string what)
        {
            damaged(damage, roots, items, last, what, locked);
        }
        // The alternate roots are in the list before the main one.
        foreach (to; [0, 1])
            check((w) { w.image.put(node(w, w.alternates[1]), node(w, w.alternates[to])); },
                3, Step.changed, "cycle");
        check((w) { w.image.put(node(w, w.root), node(w, w.root)); }, 3, Step.changed,
            "cycle at the main root");
        check((w) { w.image.put(node(w, w.alternates[0]), 0UL); }, 2, Step.end, "truncated");
        check((w) { w.image.put(node(w, w.alternates[0]), nowhere); }, 2, Step.unreadable,
            "nowhere");
        check((w) { w.image.put(node(w, w.alternates[0]), 0x1000UL); }, 2, Step.changed,
            "user address");
        check((w) { w.image.put(node(w, w.alternates[0]), node(w, w.otherRoot)); }, 2,
            Step.changed, "cross-linked");
        check((w) { w.image.put(w.alternates[1] + w.layout.dentry.parent, w.root); }, 2,
            Step.changed, "not its own parent");
        check((w) { w.image.put(w.alternates[1] + w.layout.dentry.sb, w.other); }, 2,
            Step.changed, "of another filesystem");
        check((w) { w.image.put(node(w, w.alternates[1]) + 8, node(w, w.root)); }, 2,
            Step.changed, "linked elsewhere");
        check((w) {
            foreach (at; 0 .. w.layout.dentry.size / 8)
                w.image.put(w.alternates[1] + 8 * at, 0UL);
        }, 2, Step.changed, "zeroed");
        check((w) { w.image.put(w.root + w.layout.dentry.parent, w.folder); }, 0, Step.changed,
            "main root reused");
    }
}

unittest // A filesystem without a main root has no roots.
{
    auto w = world();
    w.image.put(w.sb + w.layout.super_.root, 0UL);
    w.begin();
    assert(w.followRoots() == Followed(0, Step.end, checkReads));
}

unittest // A superblock that went or changed starts no list.
{
    auto at = testLayout.super_;
    void check(scope void delegate(World*) damage, Step last, string what, size_t line = __LINE__)
    {
        foreach (follow; [(World* w) => w.followInodes(), (World* w) => w.followRoots()])
        {
            auto w = world();
            w.begin();
            damage(w);
            auto found = follow(w);
            assert(found.items == 0 && found.last == last && found.reads <= checkReads,
                format("line %s, %s: %s", line, what, found));
        }
    }
    immutable list = at.list;
    check((w) {
        w.image.put(w.sb + list, w.sb + list);
        w.image.put(w.sb + list + 8, w.sb + list);
    }, Step.changed, "taken out");
    check((w) { w.image.put(w.image.symbols.superBlocks, w.other + list); }, Step.changed,
        "not linked forward");
    check((w) { w.image.put(w.other + list + 8, w.image.symbols.superBlocks); }, Step.changed,
        "not linked back");
    check((w) { w.image.put(w.sb + list, 0UL); }, Step.changed, "no next");
    check((w) { w.image.put(w.sb + list + 8, nowhere); }, Step.unreadable, "previous nowhere");
    check((w) { w.image.put(w.sb + at.dev, 9u << 20 | 1); }, Step.changed, "device");
    check((w) { w.image.put(w.sb + at.type, w.root); }, Step.changed, "type");
    check((w) { w.image.put(w.sb + at.root, w.folder); }, Step.changed, "root");
    check((w) {
        w.image.heap[] = 0;
    }, Step.changed, "all zero");
}

unittest // Any one read that fails ends its list there.
{
    foreach (locked; [false, true])
    {
        foreach (failing; 1 .. inodeReads + 1)
        {
            auto w = world(locked);
            w.begin();
            w.injector.failing = failing;
            auto found = w.followInodes();
            immutable items = failing > checkReads ? failing - checkReads - 1 : 0;
            assert(found == Followed(items, Step.unreadable, failing),
                format("inodes, read %s: %s", failing, found));
        }
        foreach (failing; 1 .. childReads + 1)
        {
            auto w = world(locked);
            w.begin();
            auto folder = w.handle(w.folder);
            w.injector.failing = failing;
            auto found = w.followChildren(folder);
            // The first read opens the folder, and the fifth is that of the name
            // of the third entry.
            immutable items = failing > 4 ? failing - 3 : failing > 1 ? failing - 2 : 0;
            assert(found == Followed(items, Step.unreadable, failing),
                format("entries, read %s: %s", failing, found));
        }
        foreach (failing; 1 .. rootReads + 1)
        {
            auto w = world(locked);
            w.begin();
            w.injector.failing = failing;
            auto found = w.followRoots();
            assert(found.last == Step.unreadable && found.reads == failing
                && found.items <= 3, format("roots, read %s: %s", failing, found));
        }
    }
}

unittest // A long list is followed only as far as it is asked for.
{
    auto w = world();
    foreach (i; 0 .. 100)
        w.image.dentry(w.folder, "f");
    w.begin();
    assert(w.followChildren(w.handle(w.folder), 50) == Followed(50, Step.item, 52));
}

unittest // A folder is opened as it is then, not as it was found.
{
    /// Find `folder`, change the memory, then open and follow it.
    Followed reopened(scope void delegate(World*) change)
    {
        auto w = world();
        w.begin();
        auto folder = w.handle(w.folder);
        change(w);
        return w.followChildren(folder);
    }
    auto head = (World* w) => w.folder + w.layout.walks.layout.get.children;
    auto sibling = (World* w, size_t i) => w.children[i] + w.layout.walks.layout.get.sibling;
    // Without the first entry.
    assert(reopened((w) {
        w.image.put(head(w), sibling(w, 1));
        w.image.put(sibling(w, 1) + 8, head(w));
    }) == Followed(3, Step.end, childReads - 1));
    assert(reopened((w) { w.image.put(head(w), 0UL); }) == Followed(0, Step.end, 1));
    // Reused.
    assert(reopened((w) { w.image.put(w.folder + w.layout.dentry.parent, w.sub); })
        == Followed(0, Step.changed, 1));
    assert(reopened((w) { w.image.put(w.folder + w.layout.dentry.sb, w.other); })
        == Followed(0, Step.changed, 1));
}

/// The subvolume of each inode without a name, and the reads it took.
private ulong[] subvolumesOf(World* w, out size_t reads)
{
    w.injector.reads = 0;
    auto walk = w.walk;
    auto entry = w.superblock;
    auto buffer = new ubyte[maxSuperBytes];
    auto list = inodeList(w.reader, w.layout, walk, entry, buffer);
    Subvolumes subvolumes;
    ulong[] result;
    while (true)
    {
        bool aliased;
        ulong subvolume;
        auto step = nextInode(w.reader, w.layout, walk, list, subvolumes, buffer, aliased,
            subvolume);
        if (step != Step.item)
        {
            assert(step == Step.end);
            break;
        }
        if (aliased)
            assert(!subvolume);
        else
            result ~= subvolume;
    }
    reads = w.injector.reads;
    return result;
}

unittest // Inodes without a name of a Btrfs have their subvolume, each root read once.
{
    auto w = world(false, "btrfs");
    ulong[] added;
    foreach (i; 0 .. 6)
        added ~= w.image.inode(w.sb, 300 + i, 1, i % 2 ? 256 : 257);
    // The roots of the same subvolume are one.
    immutable btrfs = w.layout.btrfs.get;
    foreach (i; 2 .. 6)
        w.image.put(added[i] - btrfs.vfsInode + btrfs.root,
            w.image.get(added[i % 2] - btrfs.vfsInode + btrfs.root));
    auto metadata = w.image.inode(w.sb, 1, 1, 5);
    w.image.btreeInode(w.sb, metadata);
    w.begin();
    size_t reads;
    // The four of the world have a name by now.
    assert(subvolumesOf(w, reads) == [257, 256, 257, 256, 257, 256, 0]);
    // The check, one for each inode and one for each new root.
    assert(reads == checkReads + 4 + 7 + 2, format("%s reads", reads));

    // A root that cannot be read gives none, and does not end the list.
    auto again = world(false, "btrfs");
    auto inode = again.image.inode(again.sb, 300, 1, 256);
    again.image.put(inode - btrfs.vfsInode + btrfs.root, nowhere);
    again.begin();
    assert(subvolumesOf(again, reads) == [0]);
}

unittest // Alternate roots of a Btrfs have the subvolume of their inode.
{
    auto w = world(false, "btrfs");
    auto inode = w.image.inode(w.sb, 256, 1, 259);
    w.image.alternateRoot(w.sb, inode);
    w.begin();
    auto walk = w.walk;
    auto buffer = new ubyte[maxSuperBytes];
    auto entry = w.superblock;
    auto list = rootList(w.reader, w.layout, walk, entry, 3, buffer);
    Subvolumes subvolumes;
    ulong[] found;
    Listed root;
    ulong subvolume;
    while (nextRoot(w.reader, w.layout, walk, list, subvolumes, buffer, root, subvolume)
            == Step.item)
    {
        assert(root.folder.superblock == 3);
        found ~= subvolume;
    }
    // The inodes of the others are of no Btrfs tree.
    assert(found == [0, 0, 0, 259], format("%s", found));
}

unittest // What the entries of a folder say.
{
    auto w = world();
    auto link = w.image.dentry(w.folder, "link", w.inodes[0]);
    foreach (inode; [fourLevelKernelFloor - 8, ulong.max - 7])
    {
        auto dentry = w.image.dentry(w.folder, "bad inode");
        w.image.put(dentry + w.layout.dentry.inode, inode);
        w.image.put(dentry + w.layout.dentry.alias_ + 8, inode + w.layout.inode.aliases);
    }
    w.begin();
    auto walk = w.walk;
    auto buffer = new ubyte[maxStructBytes], name = new ubyte[4097];
    auto list = childList(w.reader, w.layout, walk, w.handle(w.folder), w.sb, buffer);
    bool[] counted, folders;
    Listed entry;
    const(char)[] entryName;
    while (nextChild(w.reader, w.layout, walk, list, buffer, name, entry, entryName)
            == Step.item)
    {
        counted ~= entry.counted;
        folders ~= entry.hasChildren;
        if (entry.hasChildren)
        {
            assert(entryName == World.longName);
            assert(entry.folder == w.handle(w.sub));
        }
    }
    // The second link of an inode does not count it.
    assert(counted == [true, false, true, true, false, false, false], format("%s", counted));
    assert(folders == [false, false, true, false, false, false, false]);
}

unittest // A folder is unchanged while its parent, superblock and name are.
{
    bool check(scope void delegate(World*) damage, size_t failing = 0)
    {
        auto w = world();
        w.begin();
        auto folder = w.handle(w.sub);
        damage(w);
        w.injector.failing = failing;
        auto buffer = new ubyte[maxStructBytes], name = new ubyte[4097];
        return unchanged(w.reader, w.layout, folder, w.sb, World.longName, buffer, name);
    }
    assert(check((w) {}));
    assert(!check((w) { w.image.put(w.sub + w.layout.dentry.parent, w.root); }));
    assert(!check((w) { w.image.put(w.sub + w.layout.dentry.sb, w.other); }));
    assert(!check((w) {
        w.image.put(w.image.get(w.sub + w.layout.dentry.name), ubyte('z'));
    }));
    assert(!check((w) { w.image.put(w.sub + w.layout.dentry.nameLength, 3u); }));
    foreach (failing; 1 .. 3)
        assert(!check((w) {}, failing));
}

unittest // The function that makes the inodes of a filesystem, and their cache.
{
    auto w = world();
    w.image.allocator(w.other, 0);
    w.begin();
    auto walk = w.walk;
    ulong function_;
    assert(readAllocator(w.reader, w.layout, walk, w.other, function_) && !function_);
    assert(readAllocator(w.reader, w.layout, walk, w.sb, function_) && function_);
    foreach (failing; 1 .. 3)
    {
        w.injector.reads = 0;
        w.injector.failing = failing;
        assert(!readAllocator(w.reader, w.layout, walk, w.sb, function_));
    }
    w.injector.failing = 0;
    foreach (pointer; [0UL, 0x1000, nowhere])
    {
        w.image.put(w.sb + walk.superOps, pointer);
        assert(!readAllocator(w.reader, w.layout, walk, w.sb, function_));
    }

    immutable shared_ = 0xffff_ffff_8100_0000;
    assert(inodeCacheName("ramfs", 0, shared_) == "inode_cache");
    assert(inodeCacheName("devtmpfs", shared_, shared_) == "shmem_inode_cache");
    assert(inodeCacheName("tmpfs", shared_, 0) == "shmem_inode_cache");
    assert(inodeCacheName("btrfs", shared_ + 16, shared_) == "btrfs_inode");
    assert(inodeCacheName("fuseblk", shared_ + 16, shared_) == "fuse_inode");
    assert(inodeCacheName("newfs", shared_ + 16, shared_) is null);
    assert(inodeCacheName("devtmpfs", shared_ + 16, 0) is null);
}

unittest // Container lookups reject member pointers below the offset and at the kernel floor without reading.
{
    enum belowBase = fourLevelKernelFloor - 0x1000;
    enum topBase = ulong.max - 0xfff;

    static void putWord(ubyte[] mem, ulong base, ulong address, ulong value)
    {
        auto at = cast(size_t)(address - base);
        mem[at .. at + 8] = nativeToLittleEndian(value)[];
    }

    auto belowMem = new ubyte[0x2000];
    auto topMem = new ubyte[0x1000];
    auto layout = testLayout;
    auto walk = layout.walks.layout.get;
    auto btrfs = layout.btrfs.get;

    // A valid Btrfs root in the image for Subvolumes.ofInode tests.
    auto image = KernelImage.create();
    auto sb = image.filesystem(0, 30, "sdb", "btrfs");
    auto rootAddr = image.allocate(24);
    image.put(rootAddr + btrfs.rootId, 256UL);

    // Populate both boundary segments so a missing check would read valid data.
    putWord(belowMem, belowBase, fourLevelKernelFloor + layout.inode.sb, sb);
    putWord(belowMem, belowBase, fourLevelKernelFloor + walk.inodeList + 8, sb + walk.superInodes);
    putWord(belowMem, belowBase, fourLevelKernelFloor - btrfs.vfsInode + btrfs.root, rootAddr);
    putWord(topMem, topBase, (8UL - btrfs.vfsInode) + btrfs.root, rootAddr);

    image.link();
    ulong off0 = 64 + 3 * 56;
    ulong off1 = off0 + belowMem.length;
    ulong off2 = off1 + image.heap.length;
    auto core = elfImage([
        Load(belowBase, belowMem.length, off0),
        Load(KernelImage.base, image.heap.length, off1),
        Load(topBase, topMem.length, off2)
    ]) ~ belowMem ~ image.heap ~ topMem;
    auto disk = Disk(core);
    Reader!FakeFile reader;
    openOn(reader, &disk);

    auto buffer = new ubyte[maxInodeSpan];
    auto name = new ubyte[4097];
    Subvolumes subvolumes;

    // nextChild: member pointer < offset (8 < 120) and at fourLevelKernelFloor.
    foreach (bad; [8UL, fourLevelKernelFloor])
    {
        auto cl = ChildList(image.root(sb), sb, image.root(sb) + walk.children, bad, 0, Step.item);
        Listed entry;
        const(char)[] entryName;
        disk.calls = 0;
        assert(nextChild(reader, layout, walk, cl, buffer, name, entry, entryName) == Step.changed);
        assert(disk.calls == 0);
    }

    // nextRoot: member pointer < offset (8 < 120/96) and at fourLevelKernelFloor, both modes.
    foreach (locked; [false, true])
    {
        auto l = testLayout(locked);
        auto w = l.walks.layout.get;
        foreach (bad; [8UL, fourLevelKernelFloor])
        {
            auto rl = RootList(sb, image.root(sb), sb + w.superRoots, bad, 0, false, false, false,
                Step.item);
            Listed entry;
            ulong subvolume;
            disk.calls = 0;
            assert(nextRoot(reader, l, w, rl, subvolumes, buffer, entry, subvolume) == Step.changed);
            assert(disk.calls == 0);
        }
    }

    // nextInode: member pointer < offset (8 < 64) and at fourLevelKernelFloor.
    foreach (bad; [8UL, fourLevelKernelFloor])
    {
        auto il = InodeList(sb, sb + walk.superInodes, sb + walk.superInodes, bad, 0, false,
            Step.item);
        bool aliased;
        ulong subvolume;
        disk.calls = 0;
        assert(nextInode(reader, layout, walk, il, subvolumes, buffer, aliased, subvolume)
            == Step.changed);
        assert(disk.calls == 0);
    }

    // nextInode on Btrfs: inode at fourLevelKernelFloor so inode - vfsInode drops below floor.
    {
        auto il = InodeList(sb, sb + walk.superInodes, sb + walk.superInodes,
            fourLevelKernelFloor + walk.inodeList, 0, true, Step.item);
        bool aliased;
        ulong subvolume;
        disk.calls = 0;
        assert(nextInode(reader, layout, walk, il, subvolumes, buffer, aliased, subvolume)
            == Step.changed);
        assert(disk.calls == 0);
    }

    // Subvolumes.ofInode: member pointer < vfsInode (8 < 64) and at fourLevelKernelFloor.
    foreach (bad; [8UL, fourLevelKernelFloor])
    {
        disk.calls = 0;
        assert(subvolumes.ofInode(reader, btrfs, bad) == 0);
        assert(disk.calls == 0);
    }
}

unittest // readAllocator rejects an unaligned mapped super_operations pointer without reading it.
{
    auto w = world();
    auto walk = w.walk;
    auto ops = w.image.allocate(32);
    w.image.put(ops + 4 + walk.allocInode, 0xffff_ffff_8100_0000UL);
    w.image.put(w.sb + walk.superOps, ops + 4);
    w.begin();
    w.injector.reads = 0;
    ulong function_;
    assert(!readAllocator(w.reader, w.layout, walk, w.sb, function_));
    assert(w.injector.reads == 1, format("%s reads", w.injector.reads));
}

unittest // Subvolumes.ofRoot rejects an unaligned mapped Btrfs root without reading it.
{
    auto w = world(false, "btrfs");
    auto btrfs = w.layout.btrfs.get;
    auto unaligned = w.image.allocate(32);
    w.image.put(unaligned + 4 + btrfs.rootId, 256UL);
    auto inode = w.image.inode(w.sb, 300, 1, 256);
    w.image.put(inode - btrfs.vfsInode + btrfs.root, unaligned + 4);
    w.begin();

    Subvolumes subvolumes;
    w.injector.reads = 0;
    assert(subvolumes.ofRoot(w.reader, btrfs, unaligned + 4) == 0);
    assert(w.injector.reads == 0);

    size_t reads;
    assert(subvolumesOf(w, reads) == [0]);
    // Check (3) + 5 inodes (4 named + 1 unnamed); 0 reads for the unaligned root.
    assert(reads == checkReads + 5, format("%s reads", reads));
}

unittest // nextRoot ends as changed if the main root appears twice in s_roots with valid back-links.
{
    foreach (locked; [false, true])
    {
        auto layout = testLayout(locked);
        auto walk = layout.walks.layout.get;
        auto image = KernelImage.create(locked);
        auto sb = image.filesystem(8, 1, "sda1", "ext4");
        auto root = image.root(sb);
        auto rootNode = root + walk.rootNode;
        image.listRoot(root);
        auto disk = image.disk();
        immutable rootOff = KernelImage.fileOffset + root - KernelImage.base;
        size_t reads;
        disk.beforeRead = (off, length) {
            if (off != rootOff)
                return;
            ++reads;
            if (reads == 2)
                // First visit from s_roots: keep pprev valid for this read and point next to self.
                image.put(rootNode, rootNode);
            else if (reads == 3)
            {
                // Second visit from s_roots: match pprev to list.link and terminate list
                // so removing passedMain returns Step.end instead of looping.
                image.put(rootNode + 8, rootNode);
                image.put(rootNode, 0UL);
            }
        };
        Reader!FakeFile reader;
        openOn(reader, &disk);
        auto sbs = readSuperblocks(reader, layout, image.symbols);
        auto buf = new ubyte[maxSuperBytes];
        auto rl = rootList(reader, layout, walk, sbs.list[0], 0, buf);
        Subvolumes subs;
        Listed entry;
        ulong subvol;
        assert(nextRoot(reader, layout, walk, rl, subs, buf, entry, subvol) == Step.item);
        assert(nextRoot(reader, layout, walk, rl, subs, buf, entry, subvol) == Step.changed);
        assert(reads == 3, format("%s reads", reads));
    }
}
