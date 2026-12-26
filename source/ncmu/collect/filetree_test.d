module ncmu.collect.filetree_test;

version (unittest):
import ncmu.collect.filetree;
import ncmu.model.model : Bytes, Role;
import std.algorithm : any, endsWith, map, max, startsWith, sum;
import std.array : array, join;
import std.format : format;
import std.random : Random, uniform;

unittest // A directory name that could be taken for another entry gets a slash.
{
    foreach (name; ["<deleted, still open>", "<metadata>", "<not identified>", "<name not kept>",
            "<subvolume 5>", "<12 smaller files>", "<none>", "<block device 8:2>", "<memfd>",
            "<sysv>", "<other_or_unknown>"])
        assert(directoryName(name) == "/" ~ name, name);
    // Like the name of a file, which ends in its device and inode.
    foreach (name; ["x [2049:5]", " [0:0]", "x [1:2] [30:257]", "\xff [1:2]", "<a> [1:2]"])
        assert(directoryName(name) == name ~ "/", name);
    foreach (name; ["usr", "<>", "<a> b>", "smaller files>", "<metadata",
            "a <metadata>", "x [2049:]", "x [:5]", "x [2049:5] ", "x[2049:5]", "x [a:5]",
            "x [1:2:3]", "[1:2]", "x]", ">"])
        assert(directoryName(name) == name, name);
}

unittest // A path keeps all of its names after the tree is released.
{
    import std.array : replicate;

    FileTree tree;
    immutable names = ["a".replicate(65_521), "short", "b".replicate(65_520),
        "c".replicate(70_000), "d".replicate(350_000)];
    uint node;
    foreach (name; names[0 .. $ - 1])
        node = tree.child(node, Part(name, Role.ordinary, false));
    node = tree.distinct(node, Part(names[$ - 1], Role.ordinary, false));

    auto path = tree.path(node);
    tree.release();
    assert(path.map!(part => part.name).array == names);
}

unittest // Nodes compare as the names on their paths do.
{
    import std.algorithm : cmp;

    auto random = Random(1);
    FileTree tree;
    foreach (i; 0 .. 300)
    {
        immutable parent = uniform(0, cast(uint) tree.nodes.length, random);
        // Names that recur under other parents, and that begin with each other.
        static immutable names = ["a", "aa", "a b", "b", "\xff", "c"];
        tree.child(parent, Part(names[uniform(0, names.length, random)], Role.ordinary, false));
    }
    string[] names(uint node)
    {
        return tree.path(node).map!(part => part.name).array;
    }
    static int sign(int value)
    {
        return (value > 0) - (value < 0);
    }
    foreach (a; 0 .. cast(uint) tree.nodes.length)
        foreach (b; 0 .. cast(uint) tree.nodes.length)
            assert(sign(tree.comparePaths(a, b)) == sign(cmp(names(a), names(b))),
                format("%s %s", names(a), names(b)));
}

// The rule, written again from its statement, over a tree of its own.

private struct Entry
{
    string name;
    Entry*[] children;
    /// Whether it has a row, and its bytes then.
    bool row, generated;
    /// Whether it is a folder, or a made entry that stands for one.
    bool folder;
    Bytes bytes;
    /// Of kernel objects, which count the same in both accountings.
    long objects;
}

private enum unknown = "<not identified>", deleted = "<deleted, still open>";

private Bytes total(const Entry* entry)
{
    Bytes result = entry.bytes;
    result[] += entry.objects;
    foreach (child; entry.children)
        result[] += total(child)[];
    return result;
}

private bool holdsObjects(const Entry* entry)
{
    return entry.objects || entry.children.any!(child => holdsObjects(child));
}

private bool small(Bytes bytes, long threshold)
{
    return max(bytes[0], bytes[1]) < threshold;
}

/// Where the rows that move end up.
private struct Outcome
{
    /// By the path of the entry: the folder it moves into.
    string[string] moved;
    /// The files that each folder receives.
    size_t[string] files;
    /// The folders whose entry without identity holds bytes, as it received
    /// some or has its own; and those where it has its own.
    bool[string] unidentified, own;
    /// The entries of no bytes that would move.
    string[string] empty;
    size_t deletedKept, subvolumesSummed;
    /// By the path of the entry: the folder its objects move into.
    string[string] objects;
    /// Folders that hold objects only, and those of them that are summed.
    size_t objectsOnly, objectsOnlySummed;
    /// Small made entries that stay for their objects, subvolumes among them.
    size_t madeKept, subvolumesKept;
}

private void sweep(const Entry* entry, string path, size_t depth, long threshold,
    ref Outcome outcome)
{
    void move(const Entry* what, string from, string folder)
    {
        if (what.bytes == [0L, 0L])
        {
            outcome.empty[from] = folder;
            return;
        }
        outcome.moved[from] = folder;
        if (what.name != unknown)
            ++outcome.files[folder];
        else
            outcome.unidentified[folder] = true;
    }
    bool cachedFiles(const Entry* what)
    {
        return what.row || what.children.any!(child => cachedFiles(child));
    }
    void all(const Entry* below, string at, string folder)
    {
        if (below.objects)
            outcome.objects[at] = folder;
        if (below.row)
            move(below, at, folder);
        foreach (child; below.children)
            all(child, at ~ "|" ~ child.name, folder);
    }
    foreach (child; entry.children)
    {
        auto at = path ~ "|" ~ child.name;
        if (child.folder)
        {
            immutable objectsOnly = !cachedFiles(child) && total(child) != [0L, 0L];
            outcome.objectsOnly += objectsOnly;
            // A folder of no bytes is none.
            immutable few = depth + 1 >= 2 && total(child) != [0L, 0L]
                && small(total(child), threshold);
            immutable kept = few && child.generated && holdsObjects(child);
            if (kept && child.name != deleted)
            {
                ++outcome.madeKept;
                outcome.subvolumesKept += child.name.startsWith("<subvolume ");
            }
            if (few && child.name != deleted && !kept)
            {
                outcome.subvolumesSummed += child.name.startsWith("<subvolume ");
                outcome.objectsOnlySummed += objectsOnly;
                all(child, at, path);
            }
            else
            {
                outcome.deletedKept += few && child.name == deleted;
                sweep(child, at, depth + 1, threshold, outcome);
            }
        }
        else if (!child.generated && small(child.bytes, threshold))
            move(child, at, path);
        else if (child.name == unknown && child.bytes != [0L, 0L])
            outcome.unidentified[path] = outcome.own[path] = true;
    }
}

/// The sizes of these nodes of `tree`.
private NodeSizes sizesOf(ref FileTree tree, const Bytes[uint] rows)
{
    auto result = NodeSizes(tree.nodes.length);
    foreach (node, bytes; rows)
        result.add(node, bytes);
    return result;
}

private struct Made
{
    FileTree tree;
    Bytes[uint] own;
    long[uint] objects;
    Entry root;
    /// The path of each node.
    string[uint] paths;
}

/**
 * Trees as the naming makes them: filesystems, in them files and directories,
 * the group of deleted files, subvolumes and entries without identity, and
 * metadata of the filesystem itself. Folders and entries without identity can
 * hold objects, and a folder nothing else.
 */
private void grow(ref Random random, ref Made made, Entry* entry, uint node, string path,
    size_t depth)
{
    Entry* add(string name, bool generated, Role role)
    {
        auto child = new Entry(name);
        child.generated = generated;
        entry.children ~= child;
        return child;
    }
    void finish(Entry* child, uint number, bool folder)
    {
        auto at = path ~ "|" ~ child.name;
        made.paths[number] = at;
        child.folder = folder;
        if ((folder || child.name == unknown) && uniform(0, 3, random) == 0)
        {
            child.objects = uniform(1, 40, random);
            made.objects[number] = child.objects;
        }
        if (folder)
            grow(random, made, child, number, at, depth + 1);
        // A folder without entries is none, and has no row.
        else
        {
            child.row = true;
            // Some have references only.
            child.bytes = [0L, 0L];
            if (uniform(0, 4, random))
                child.bytes = [uniform(0, 40, random), uniform(1, 40, random)];
            if (uniform(0, 2, random))
                child.bytes = [child.bytes[1], child.bytes[0]];
            made.own[number] = child.bytes;
        }
    }
    void make(string name, bool generated, bool folder)
    {
        auto role = name == unknown || name == deleted ? Role.remainder : Role.ordinary;
        auto child = add(name, generated, role);
        auto part = Part(name, role, generated);
        immutable file = !folder && name != unknown;
        finish(child, file ? made.tree.distinct(node, part) : made.tree.child(node, part), folder);
    }

    if (!depth)
    {
        foreach (i; 0 .. uniform(1, 3, random))
            make(format("fs%s", i), false, true);
        return;
    }
    // Some directories hold objects only.
    if (entry.objects && uniform(0, 3, random) == 0)
        return;
    immutable files = uniform(depth == 1 ? 1 : 0, 4, random);
    foreach (i; 0 .. files)
        make(format("f%s", i), false, false);
    if (depth < 5)
        foreach (i; 0 .. uniform(0, depth < 3 ? 3 : 2, random))
            make(format("d%s", i), false, true);
    if (uniform(0, 3, random) == 0)
        make(unknown, true, false);
    if (depth == 1)
    {
        if (uniform(0, 2, random))
            make(deleted, true, true);
        if (uniform(0, 2, random))
            make("<subvolume 5>", true, true);
        if (uniform(0, 3, random) == 0)
            make("<metadata>", true, false);
    }
    // Every directory has something in it.
    if (!entry.children.length && !entry.objects)
        make("f", false, false);
}

unittest // Random trees collapse as the rule says.
{
    auto random = Random(20261223);
    size_t moved, unidentifiedMoved, deletedKept, subvolumesSummed, kept, emptyMoved, emptyStayed, joinedOwn;
    size_t objectsMoved, objectsStayed, objectsOnly, objectsOnlySummed, madeKept, subvolumesKept;
    foreach (trial; 0 .. 4000)
    {
        Made made;
        grow(random, made, &made.root, 0, "", 0);
        immutable threshold = [0L, 1, 10, 30, 60, 100, 1000][uniform(0, 7, random)];
        Outcome expected;
        sweep(&made.root, "", 0, threshold, expected);
        // Those of no bytes follow only into what holds bytes.
        foreach (from, folder; expected.empty)
            if (from.endsWith("|" ~ unknown) ? (folder in expected.unidentified) !is null
                    : (folder in expected.files) !is null)
            {
                expected.moved[from] = folder;
                ++emptyMoved;
                joinedOwn += from.endsWith("|" ~ unknown) && (folder in expected.own) !is null;
            }
            else
                ++emptyStayed;
        deletedKept += expected.deletedKept;
        subvolumesSummed += expected.subvolumesSummed;
        objectsOnly += expected.objectsOnly;
        objectsOnlySummed += expected.objectsOnlySummed;
        madeKept += expected.madeKept;
        subvolumesKept += expected.subvolumesKept;

        auto context = format("trial %s, threshold %s", trial, threshold);
        immutable before = made.tree.nodes.length;
        auto result = collapse(made.tree, sizesOf(made.tree, made.own), made.objects, threshold);
        assert(result.files.length == before && result.objects.length == before, context);

        string pathOf(uint node)
        {
            return "|" ~ made.tree.path(node).map!(part => part.name).join("|");
        }
        Bytes[string] got, wanted;
        foreach (node; 1 .. cast(uint) before)
            if (node !in made.own)
                assert(!result.files[node], context);
        foreach (node, bytes; made.own)
        {
            auto path = made.paths[node];
            auto target = path;
            if (auto folder = path in expected.moved)
            {
                assert(result.files[node], context ~ ": " ~ path);
                auto part = made.tree.nodes[result.files[node]].part;
                assert(part.generated, context);
                if (path.endsWith("|" ~ unknown))
                {
                    target = *folder ~ "|" ~ unknown;
                    assert(part.role == Role.remainder, context);
                    ++unidentifiedMoved;
                }
                else
                {
                    auto count = expected.files[*folder];
                    target = *folder ~ "|" ~ format("<%s smaller files>", count);
                    assert(part.role == Role.pruned && part.count == count, context);
                }
                ++moved;
            }
            else
                assert(!result.files[node], context ~ ": " ~ path);
            auto actual = pathOf(result.files[node] ? result.files[node] : node);
            assert(actual == target, format("%s: %s is %s, expected %s", context, path, actual,
                target));
            got.require(actual, [0L, 0L])[] += bytes[];
            wanted.require(target, [0L, 0L])[] += bytes[];
        }
        assert(got == wanted, context);
        // Objects move into folders, never into entries made for files.
        long[string] gotObjects, wantedObjects;
        foreach (node, bytes; made.objects)
        {
            auto path = made.paths[node];
            auto target = expected.objects.get(path, path);
            if (path in expected.objects)
            {
                ++objectsMoved;
                assert(result.objects[node], context ~ ": " ~ path);
            }
            else
            {
                ++objectsStayed;
                assert(!result.objects[node], context ~ ": " ~ path);
            }
            auto actual = result.objects[node] ? pathOf(result.objects[node]) : path;
            // The top has no path of its own.
            assert(actual == (target.length ? target : "|"), format("%s: objects of %s are in %s, expected %s",
                context, path, actual, target));
            gotObjects.require(actual, 0) += bytes;
            wantedObjects.require(target, 0) += bytes;
        }
        assert(gotObjects == wantedObjects, context);
        assert(gotObjects.byValue.sum == made.objects.byValue.sum, context);
        // Only entries that receive are new, one of each kind in a folder.
        bool[string] siblings;
        foreach (node; 1 .. cast(uint) made.tree.nodes.length)
        {
            auto part = made.tree.nodes[node].part;
            if (node >= before)
                assert(part.role == Role.pruned || part.name == unknown, context);
            auto kind = part.role == Role.pruned ? "<smaller>" : part.name;
            auto key = format("%s %s", made.tree.nodes[node].parent, kind);
            assert(key !in siblings, context ~ ": " ~ key);
            siblings[key] = true;
        }

        // Each folder that is left below the filesystems, but for their deleted
        // files, holds the threshold in one of the accountings.
        Bytes[uint] held;
        bool[uint] folders;
        void hold(uint end, Bytes bytes)
        {
            // Entries of no bytes are not in the model.
            if (bytes == [0L, 0L])
                return;
            for (auto at = end; at; at = made.tree.nodes[at].parent)
            {
                held.require(at, [0L, 0L])[] += bytes[];
                auto entry = &made.tree.nodes[at];
                // Also the folders that have objects only.
                if (at != end || entry.folder && entry.part.name != unknown &&
                    entry.part.role != Role.pruned)
                    folders[at] = true;
            }
        }
        foreach (node, bytes; made.own)
            hold(result.files[node] ? result.files[node] : node, bytes);
        foreach (node, bytes; made.objects)
            hold(result.objects[node] ? result.objects[node] : node, [bytes, bytes]);
        // Made entries with objects stay whatever they hold.
        bool[uint] keptForObjects;
        foreach (node; made.objects.byKey)
            for (uint at = node; at; at = made.tree.nodes[at].parent)
                if (made.tree.nodes[at].part.generated)
                    keptForObjects[at] = true;
        foreach (number; folders.byKey)
            if (made.tree.path(number).length >= 2 && made.tree.nodes[number].part.name != deleted
                    && number !in keptForObjects)
            {
                assert(!small(held[number], threshold), context);
                ++kept;
            }
    }
    assert(moved > 10_000 && unidentifiedMoved > 1000 && deletedKept > 100 &&
        subvolumesSummed > 100 && kept > 1000 && emptyMoved > 1000 && emptyStayed > 100 &&
        joinedOwn > 100, format("%s %s %s %s %s %s %s %s", moved, unidentifiedMoved, deletedKept,
            subvolumesSummed, kept, emptyMoved, emptyStayed, joinedOwn));
    assert(objectsMoved > 1000 && objectsStayed > 1000 && objectsOnly > 1000 &&
        objectsOnlySummed > 100 && madeKept > 100 && subvolumesKept > 100 &&
        subvolumesSummed > 100, format("%s %s %s %s %s %s %s", objectsMoved, objectsStayed,
            objectsOnly, objectsOnlySummed, madeKept, subvolumesKept, subvolumesSummed));
}

unittest // Entries of no bytes join an entry without identity that has bytes of its own.
{
    FileTree tree;
    auto fs = tree.child(0, Part("fs", Role.ordinary, false));
    auto subvolume = tree.child(fs, Part("<subvolume 5>", Role.ordinary, true));
    auto own = tree.child(fs, Part("<not identified>", Role.remainder, true));
    auto empty = tree.child(subvolume, Part("<not identified>", Role.remainder, true));
    auto file = tree.distinct(subvolume, Part("f", Role.ordinary, false));
    Bytes[uint] rows = [own: [3, 7], empty: [0, 0], file: [1, 2]];
    auto result = collapse(tree, sizesOf(tree, rows), null, 10);
    assert(result.files[empty] == own && !result.files[own]);
}

unittest // A subvolume with objects stays; one with cached files only is summed.
{
    Part part(string name, bool generated) { return Part(name, Role.ordinary, generated); }
    FileTree tree;
    auto fs = tree.child(0, part("fs", false));
    auto empty = tree.child(fs, part("<subvolume 1>", true));
    auto above = tree.child(fs, part("<subvolume 2>", true));
    auto folder = tree.child(above, part("d", false));
    auto files = tree.child(fs, part("<subvolume 3>", true));
    auto file = tree.distinct(files, part("f", false));
    long[uint] objects = [empty: 3, folder: 3];
    Bytes[uint] rows = [file: [3, 3]];

    auto result = collapse(tree, sizesOf(tree, rows), objects, 10);
    assert(!result.objects[empty] && !result.objects[above]);
    assert(result.objects[folder] == above);
    assert(tree.nodes[result.files[file]].parent == fs);
}

unittest // A folder of objects only is a folder, and threshold 0 keeps everything.
{
    FileTree tree;
    auto fs = tree.child(0, Part("fs", Role.ordinary, false));
    auto large = tree.child(fs, Part("large", Role.ordinary, false));
    auto small = tree.child(large, Part("small", Role.ordinary, false));
    auto file = tree.distinct(large, Part("f", Role.ordinary, false));
    auto nodes = tree.nodes.length;
    long[uint] objects = [large: 40, small: 3];
    Bytes[uint] rows = [file: [1, 1]];

    auto result = collapse(tree, sizesOf(tree, rows), objects, 0);
    assert(!result.files[file] && !result.objects[large] && !result.objects[small]);
    assert(tree.nodes.length == nodes);

    result = collapse(tree, sizesOf(tree, rows), objects, 10);
    assert(result.objects[small] == large && !result.objects[large]);
    assert(tree.nodes[result.files[file]].part.name == "<1 smaller files>");
}

unittest // Each object has a node; all of a name but the first are numbered.
{
    FileTree tree;
    Part part(string name) { return Part(name, Role.ordinary, false); }
    string name(uint node) { return tree.nodes[node].part.name; }

    auto first = tree.distinct(0, part("two")), second = tree.distinct(0, part("two")),
        third = tree.distinct(0, part("two"));
    assert(first != second && second != third && first != third);
    assert([name(first), name(second), name(third)] == ["two", "two //2", "two //3"]);

    // A folder or made entry is one, however often it is asked for.
    auto entry = tree.child(0, part("entry"));
    assert(tree.child(0, part("entry")) == entry);
    // An object of its name is not it, and is numbered after it.
    auto object_ = tree.distinct(0, part("entry"));
    assert(object_ != entry && name(object_) == "entry //2");
    assert(name(tree.distinct(0, part("entry"))) == "entry //3");
    assert(tree.child(0, part("entry")) == entry);
    // Names are apart under each parent.
    assert(name(tree.distinct(entry, part("two"))) == "two");
}
