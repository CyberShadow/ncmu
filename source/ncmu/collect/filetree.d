/**
 * The tree of the File hierarchy while it is put together, and the rule that
 * sums its small entries.
 */
module ncmu.collect.filetree;

import ncmu.collect.mapped;
import ncmu.collect.system : plus;
import ncmu.model.model : Bytes, Role;
import std.algorithm : cmp, endsWith, max, startsWith;
import std.exception : enforce;
import std.format : format;
import std.string : representation;

/// One name on a path of a hierarchy.
struct Part
{
    string name;
    Role role;
    /// Made here, not found on the system.
    bool generated = true;
    ulong count;
}

/// The entries made here that the rule for small ones tells from the others.
enum notIdentified = "<not identified>";
enum deletedStillOpen = "<deleted, still open>";
enum nameNotKept = "<name not kept>";

// Made names that can be siblings of a directory read from the kernel.
enum metadataName = "<metadata>";
enum memfdName = "<memfd>";
enum sysvName = "<sysv>";
enum otherSharedMemoryName = "<other_or_unknown>";
enum blockDevicePrefix = "<block device ";
enum subvolumePrefix = "<subvolume ";
private enum smallerFilesSuffix = " smaller files>";

/**
 * A directory name that cannot be taken for an entry beside it, as the model
 * tells siblings apart by name alone. The name of a file ends in
 * " [device:inode]", so a directory name that does gets a slash after it; one
 * that could be a made entry gets a slash before it.
 * No name on the system has a slash.
 */
string directoryName(string name)
{
    auto bytes = name.representation;
    if (endsAsFile(bytes))
        return name ~ "/";
    bool made = name == notIdentified || name == deletedStillOpen || name == nameNotKept ||
        name == metadataName || name == "<none>" || name == memfdName || name == sysvName ||
        name == otherSharedMemoryName || bytes.startsWith(blockDevicePrefix.representation) ||
        bytes.startsWith(subvolumePrefix.representation) ||
        bytes.startsWith('<') && bytes.endsWith(smallerFilesSuffix.representation);
    return made ? "/" ~ name : name;
}

private bool endsAsFile(const(ubyte)[] name)
{
    bool take(string text)
    {
        if (!name.endsWith(text.representation))
            return false;
        name = name[0 .. $ - text.length];
        return true;
    }
    bool number()
    {
        auto length = name.length;
        while (name.length && name[$ - 1] >= '0' && name[$ - 1] <= '9')
            name = name[0 .. $ - 1];
        return name.length < length;
    }
    return take("]") && number() && take(":") && number() && take(" [");
}

/// Takes much memory, which its owner releases. The names of `nodes` go with it.
struct FileTree
{
    static struct Node
    {
        Part part;
        uint parent;
        /// Added by `child`: a folder or made entry, not an object.
        bool folder;
    }

    /// A node that a name is found by: the folder or made entry of it, or else
    /// the first object.
    private static struct Slot
    {
        /// 0 in one that is not used.
        uint node;
        /// How many nodes were given its name, some of which were numbered.
        uint uses;
    }

    private static immutable Node[1] root = [Node.init];

    private MappedList!Node list;
    private Arena names;
    /// By parent and name, with open addressing.
    private Mapped!Slot slots;
    private size_t usedSlots;

    @disable this(this);

    ~this() @nogc nothrow
    {
        release();
    }

    void release() @nogc nothrow
    {
        list.release();
        names.release();
        slots.release();
        usedSlots = 0;
    }

    /// Node 0 is the root. A node's parent has a lower number than it. No two
    /// nodes of one parent have the same name, which is all the model tells
    /// siblings apart by. Valid until a node is added.
    const(Node)[] nodes() const @nogc nothrow
    {
        return list.items.length ? list.items : root[];
    }

    /// The folder or made entry of this name under `parent`, made if it is new.
    uint child(uint parent, Part part)
    {
        auto slot = find(parent, part.name);
        if (!slot.node)
            *slot = Slot(add(parent, part, true), 1);
        assert(nodes[slot.node].folder, "A folder or made entry has the name of an object");
        return slot.node;
    }

    /// A node of its own for an object. Each later one of a name, also after a
    /// folder of it, gets a number after two slashes, which no name on the
    /// system and no mount point has.
    uint distinct(uint parent, Part part)
    {
        auto slot = find(parent, part.name);
        if (!slot.node)
        {
            *slot = Slot(add(parent, part, false), 1);
            return slot.node;
        }
        part.name = format("%s //%s", part.name, ++slot.uses);
        return add(parent, part, false);
    }

    private uint add(uint parent, Part part, bool folder)
    {
        if (!list.items.length)
            list.put(root[0]);
        immutable node = list.items.length;
        assert(node <= uint.max);
        auto name = names.add(part.name);
        enforce(name !is null || !part.name.length, outOfMemory);
        // Nothing writes to it again.
        part.name = cast(string) name;
        list.put(Node(part, parent, folder));
        return cast(uint) node;
    }

    /// The slot of this name, or the unused one for it, with room for another.
    private Slot* find(uint parent, scope const(char)[] name)
    {
        if (10 * (usedSlots + 1) > 7 * slots.items.length)
            grow();
        auto slot = place(slots.items, parent, name);
        usedSlots += !slot.node;
        return slot;
    }

    private Slot* place(Slot[] slots, uint parent, scope const(char)[] name) const @nogc nothrow
    {
        for (auto at = hashOf(name, parent);; ++at)
        {
            auto slot = &slots[at & (slots.length - 1)];
            if (!slot.node || (nodes[slot.node].parent == parent
                    && nodes[slot.node].part.name == name))
                return slot;
        }
    }

    private void grow()
    {
        Mapped!Slot next;
        enforce(next.create(max(1024, 2 * slots.items.length)), outOfMemory);
        foreach (slot; slots.items)
            if (slot.node)
                *place(next.items, nodes[slot.node].parent, nodes[slot.node].part.name) = slot;
        slots.release();
        slots = next;
    }

    uint descend(uint node, const Part[] path)
    {
        foreach (part; path)
            node = child(node, part);
        return node;
    }

    private size_t depth(uint node) const
    {
        size_t result;
        for (; node; node = nodes[node].parent)
            ++result;
        return result;
    }

    /// As `cmp` of the names on the paths of two nodes, without making the
    /// paths, of which a deep tree has long ones.
    int comparePaths(uint a, uint b) const
    {
        immutable depthA = depth(a), depthB = depth(b);
        foreach (i; depthB .. depthA)
            a = nodes[a].parent;
        foreach (i; depthA .. depthB)
            b = nodes[b].parent;
        if (a == b)
            return depthA < depthB ? -1 : depthA > depthB;
        while (nodes[a].parent != nodes[b].parent)
        {
            a = nodes[a].parent;
            b = nodes[b].parent;
        }
        return cmp(nodes[a].part.name, nodes[b].part.name);
    }

    /// Its names stay when the tree is released.
    Part[] path(uint node) const
    {
        size_t length;
        for (auto at = node; at; at = nodes[at].parent)
            ++length;
        auto result = new Part[length];
        for (auto at = node; at; at = nodes[at].parent)
        {
            result[--length] = nodes[at].part;
            result[length].name = nodes[at].part.name.idup;
        }
        return result;
    }

    version (unittest) void copyTo(ref FileTree other) const
    {
        foreach (ref node; nodes[1 .. $])
            other.add(node.parent, node.part, node.folder);
        assert(other.slots.create(slots.items.length));
        other.slots.items[] = slots.items[];
        other.usedSlots = usedSlots;
    }
}

/// The bytes of the nodes that have rows of them, which can be none.
struct NodeSizes
{
    private MappedArray!Bytes bytes;
    private MappedArray!bool present;

    /// For the nodes that a tree has now.
    this(size_t nodes)
    {
        bytes = new MappedArray!Bytes(nodes);
        present = new MappedArray!bool(nodes);
    }

    void add(uint node, Bytes more)
    {
        present[node] = true;
        bytes[node][] += more[];
    }

    /// Null for a node without rows.
    const(Bytes)* opBinaryRight(string op : "in")(uint node) const
    {
        return present[node] ? &bytes[node] : null;
    }

    void release() @nogc nothrow
    {
        bytes.release();
        present.release();
    }
}

/// By node, the node that the bytes of an entry move to, or 0 if they stay.
struct Moves
{
    MappedArray!uint files, objects;

    void release() @nogc nothrow
    {
        files.release();
        objects.release();
    }
}

/**
 * Where the bytes of small entries go. `files` has the bytes of the cached
 * files of the nodes that have rows of them, and `objects` those of the kernel
 * objects in folders and made entries, which count the same in both
 * accountings. A folder below the top level (a filesystem stays, and so does
 * the group of its deleted files) whose whole subtree, files and objects
 * together, is below `threshold` in both accountings is summed into the folder
 * above it: its files into the `<N smaller files>` there, the bytes that no
 * file was found for into its `<not identified>`, and its objects into that
 * folder itself. A made entry with objects anywhere below it is never summed on
 * its own, only along with a folder above it. A file below `threshold`
 * elsewhere goes into the `<N smaller files>` of its own folder. Other entries
 * that were made here, rather than found, are summed only along with their
 * folder. An entry of no bytes, which has references only, is not counted among
 * the files and moves only into an entry that holds bytes. `tree` gets the
 * nodes this needs.
 *
 * Every folder that remains, but for a filesystem, its deleted files and the
 * made entries kept for their objects, reaches `threshold` in at least one of
 * the two accountings, as measured, and each folder has at most one entry of
 * smaller files and one without identity. So for a positive threshold, the
 * nodes that hold bytes after the moves number at most the sum of both measured
 * totals divided by the threshold, times the depth, besides filesystems and the
 * entries made here, among them those kept.
 */
Moves collapse(ref FileTree tree, const NodeSizes files, const long[uint] objects, long threshold)
{
    bool small(Bytes bytes)
    {
        return max(bytes[0], bytes[1]) < threshold;
    }

    immutable count = cast(uint) tree.nodes.length;
    // Bulk data like the tree itself, and released at the end.
    scope subtree = new MappedArray!Bytes(count);
    foreach (node; 1 .. count)
        if (auto bytes = node in files)
            subtree[node] = *bytes;
    foreach (node, bytes; objects)
        foreach (ref sum_; subtree[node])
            sum_ = plus(sum_, bytes);
    foreach_reverse (node; 1 .. count)
    {
        auto parent = tree.nodes[node].parent;
        foreach (account; 0 .. 2)
            subtree[parent][account] = plus(subtree[parent][account], subtree[node][account]);
    }

    scope hasObjects = new MappedArray!bool(count);
    foreach (node; objects.byKey)
        hasObjects[node] = true;
    foreach_reverse (node; 1 .. count)
        hasObjects[tree.nodes[node].parent] |= hasObjects[node];

    // What holds bytes and can be summed as a whole or hold entries: an entry
    // without identity is added as a folder is, and is none.
    scope folder = new MappedArray!bool(count);
    foreach (node; 1 .. count)
    {
        auto part = &tree.nodes[node].part;
        folder[node] = tree.nodes[node].folder && subtree[node] != [0L, 0L] &&
            !(part.generated && (part.name == notIdentified || part.name == nameNotKept));
    }

    // The highest folder at or above each node that is summed as a whole, or 0.
    scope summed = new MappedArray!uint(count);
    scope depth = new MappedArray!uint(count);
    auto result = Moves(new MappedArray!uint(count), new MappedArray!uint(count));
    foreach (node; 1 .. count)
    {
        auto parent = tree.nodes[node].parent;
        auto part = &tree.nodes[node].part;
        depth[node] = depth[parent] + 1;
        summed[node] = summed[parent] ? summed[parent]
            : folder[node] && depth[node] >= 2 && small(subtree[node]) &&
                !(part.generated && (part.name == deletedStillOpen || hasObjects[node]))
                ? node : 0;
        if (summed[node])
            result.objects[node] = tree.nodes[summed[node]].parent;
    }

    // First the folder that each entry moves into, to count the files of each.
    scope counts = new MappedArray!uint(count);
    // The entry of each folder for bytes that no file was found for, once it
    // holds some.
    scope rest = new MappedArray!uint(count);
    foreach (node; 1 .. count)
    {
        auto bytes = node in files;
        if (bytes is null)
            continue;
        auto part = &tree.nodes[node].part;
        if (part.generated && part.name == nameNotKept)
            continue;
        if (summed[node])
            result.files[node] = tree.nodes[summed[node]].parent;
        else if (small(*bytes) && !part.generated && !folder[node])
            result.files[node] = tree.nodes[node].parent;
        else
        {
            if (part.generated && part.name == notIdentified && *bytes != [0L, 0L])
                rest[tree.nodes[node].parent] = node;
            continue;
        }
        if (!(part.generated && part.name == notIdentified) && *bytes != [0L, 0L])
            ++counts[result.files[node]];
    }
    scope bucket = new MappedArray!uint(count);
    // Those with bytes first, as they make the entries.
    foreach (empty; 0 .. 2)
        foreach (node; 1 .. count)
        {
            immutable into = result.files[node];
            if (!into || (*(node in files) == [0L, 0L]) != empty)
                continue;
            auto part = &tree.nodes[node].part;
            immutable unidentified = part.generated && part.name == notIdentified;
            auto made = unidentified ? &rest[into] : &bucket[into];
            if (!*made && !empty)
                *made = tree.child(into, unidentified ? Part(notIdentified, Role.remainder)
                    : Part(format("<%s" ~ smallerFilesSuffix, counts[into]), Role.pruned, true,
                        counts[into]));
            result.files[node] = *made;
        }
    return result;
}
