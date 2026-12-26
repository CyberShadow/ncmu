module ncmu.collect.objects_test;

version (unittest):
import core.atomic : atomicLoad, atomicStore;
import core.stdc.stdlib : abort;
import ncmu.collect.collector : WorkerJob, Workers;
import ncmu.collect.files : maxDepth;
import ncmu.collect.filetree;
import ncmu.collect.objects;
import ncmu.model.model : Bytes, Role;
import std.algorithm : canFind, map, max, sum;
import std.array : array, join;
import std.conv : to;
import std.exception : assertThrown, collectExceptionMsg;
import std.format : format;
import std.random : Random, choice, randomShuffle, uniform;
import std.stdio : stderr;
import std.typecons : Nullable, nullable;

private enum inodesUnreadable = "Lists of inodes that could not be read to the end";
private enum inodesChanged = "Lists of inodes that changed while they were read";
private enum entriesUnreadable = "Lists of folder entries that could not be read to the end";
private enum entriesChanged = "Lists of folder entries that changed while they were read";
private enum lostFolder =
    "Folders not shown because they changed during the scan or their name holds a slash";
private enum tooDeep = "Folders nested too deeply to be read";
private enum moreInodes = "Lists of inodes that went on beyond the system's count of inodes";
private enum moreDentries =
    "Filesystems with more folder entries than the system counted, not read to the end";
private enum unknownCache = "Inodes of filesystems whose inode cache is not known";

private immutable long[string] sizes;

shared static this()
{
    sizes = ["dentry": 192, "ext4_inode_cache": 1000, "shmem_inode_cache": 700];
}

/// What a list gives: its items, over again up to `length` of them, and then its
/// end, or a failure at `failAt`.
private struct List(T)
{
    T[] items;
    size_t repeat;
    size_t failAt = size_t.max;
    WalkStep failure = WalkStep.unreadable;

    size_t length() const @nogc nothrow
    {
        return repeat ? repeat : items.length;
    }

    WalkStep get(size_t at, out T item) const @nogc nothrow
    {
        if (at == failAt)
            return failure;
        if (at >= length)
            return WalkStep.end;
        item = cast(T) items[at % items.length];
        return WalkStep.item;
    }

    /// How many items it gives before it ends.
    size_t given() const
    {
        return failAt < length ? failAt : length;
    }
}

private struct Dentry
{
    bool counted;
    bool hasChildren;
    string name;
    /// The index of its children's list.
    uint folder;
}

private struct Root
{
    Dentry dentry;
    ulong subvolume;
}

private struct Folder
{
    /// That of the dentry that leads to it.
    string name;
    List!Dentry entries;
    bool changed;
}

private struct Filesystem
{
    string cache;
    List!ListedInode inodes;
    List!Root roots;
}

private struct Model
{
    Filesystem[] filesystems;
    Folder[] folders;

    uint filesystem(string cache)
    {
        filesystems ~= Filesystem(cache);
        return cast(uint) filesystems.length - 1;
    }

    /// The main or an alternate root of `fs`, with a folder for its children.
    uint root(uint fs, bool counted = true, ulong subvolume = 0)
    {
        folders ~= Folder();
        immutable folder = cast(uint) folders.length - 1;
        filesystems[fs].roots.items ~= Root(Dentry(counted, true, null, folder), subvolume);
        return folder;
    }

    /// A dentry with children in `parent`.
    uint folder(uint parent, string name, bool counted = true)
    {
        folders ~= Folder(name);
        immutable result = cast(uint) folders.length - 1;
        folders[parent].entries.items ~= Dentry(counted, true, name, result);
        return result;
    }

    void files(uint parent, size_t count, bool counted = true)
    {
        foreach (i; 0 .. count)
            folders[parent].entries.items ~= Dentry(counted, false, "f", 0);
    }

    ObjectCounts counts() const
    {
        ObjectCounts result;
        foreach (ref fs; filesystems)
        {
            result.inodes += fs.inodes.length;
            result.dentries += fs.roots.length;
        }
        foreach (ref folder; folders)
            result.dentries += folder.entries.length;
        return result;
    }
}

/// Its lists are live ones: the rest of one fails if its job has opened another
/// since the step before.
private struct Synthetic
{
    static struct Handle
    {
        uint fs, folder;
    }

    static struct InodeCursor
    {
        uint fs;
        size_t at;
        size_t opening;
    }

    static struct RootCursor
    {
        uint fs;
        size_t at;
        size_t opening;
    }

    static struct ChildCursor
    {
        Handle folder;
        size_t at;
        size_t opening;
    }

    const(Model)* model;
    /// The name given last, which the next step writes over.
    char[64] buffer;
    /// The lists it has opened.
    size_t opened;
    /// What this source gave.
    long dentries;
    long[8] unaliased, aliased, tree;

    InodeCursor inodes(size_t fs) @nogc nothrow
    {
        return InodeCursor(cast(uint) fs, 0, ++opened);
    }

    RootCursor roots(size_t fs) @nogc nothrow
    {
        return RootCursor(cast(uint) fs, 0, ++opened);
    }

    ChildCursor children(Handle folder) @nogc nothrow
    {
        return ChildCursor(folder, 0, ++opened);
    }

    WalkStep nextInode(ref InodeCursor cursor, out ListedInode inode) @nogc nothrow
    {
        buffer[] = '#';
        if (cursor.opening != opened)
            return WalkStep.changed;
        immutable step = model.filesystems[cursor.fs].inodes.get(cursor.at++, inode);
        if (step != WalkStep.item)
            return step;
        if (inode.aliased)
            ++aliased[cursor.fs];
        else
            ++unaliased[cursor.fs];
        return step;
    }

    WalkStep nextRoot(ref RootCursor cursor, out WalkRoot!Handle root) @nogc nothrow
    {
        buffer[] = '#';
        if (cursor.opening != opened)
            return WalkStep.changed;
        Root found;
        immutable step = model.filesystems[cursor.fs].roots.get(cursor.at++, found);
        if (step == WalkStep.item)
        {
            root = WalkRoot!Handle(give(cursor.fs, found.dentry), found.subvolume);
        }
        return step;
    }

    WalkStep nextChild(ref ChildCursor cursor, out WalkEntry!Handle entry) @nogc nothrow
    {
        buffer[] = '#';
        if (cursor.opening != opened)
            return WalkStep.changed;
        Dentry found;
        immutable step = model.folders[cursor.folder.folder].entries.get(cursor.at++, found);
        if (step == WalkStep.item)
            entry = give(cursor.folder.fs, found);
        return step;
    }

    private WalkEntry!Handle give(uint fs, const Dentry dentry) @nogc nothrow
    {
        ++dentries;
        tree[fs] += dentry.counted;
        buffer[0 .. dentry.name.length] = dentry.name[];
        return WalkEntry!Handle(dentry.counted, dentry.hasChildren, Handle(fs, dentry.folder),
            buffer[0 .. dentry.name.length]);
    }

    bool unchanged(Handle folder, const(char)[] name) @nogc nothrow
    {
        buffer[] = '#';
        assert(name == model.folders[folder.folder].name);
        return !model.folders[folder.folder].changed;
    }
}

/// Counts by cache and by the path of their node.
private alias Counts = long[string][string];

/// What a walk of `model` should give, by the rules of the walk.
private struct Oracle
{
    const(Model)* model;
    long pruneBelow;
    Counts counts;
    long[string] gaps;
    private long[] tree;

    private static struct Shown
    {
        long dentries, inodes, bytes;
        Kept[] kept;
    }

    private static struct Kept
    {
        string name;
        Shown folder;
    }

    static Oracle of(const(Model)* model, long pruneBelow)
    {
        Oracle result = { model: model, pruneBelow: pruneBelow };
        result.walk();
        return result;
    }

    private void put(string cache, string path, long count)
    {
        if (count)
            counts[cache].require(path) += count;
    }

    private void gap(string reason, long count = 1)
    {
        if (count)
            gaps.require(reason) += count;
    }

    private static string unidentifiedPath(string fs, ulong subvolume)
    {
        return (subvolume ? format("%s/<subvolume %s>", fs, subvolume) : fs) ~ "/<not identified>";
    }

    private long size(string cache)
    {
        return cache is null ? 0 : sizes[cache];
    }

    private void failed(T)(const ref List!T list, string unreadable, string changed)
    {
        if (list.failAt <= list.length)
            gap(list.failure == WalkStep.unreadable ? unreadable : changed);
    }

    private void count(ref Shown into, uint fs, const Dentry dentry)
    {
        immutable cache = model.filesystems[fs].cache;
        immutable inode = dentry.counted && cache !is null;
        ++into.dentries;
        into.inodes += inode;
        into.bytes += sizes["dentry"] + (inode ? size(cache) : 0);
        // With or without a known cache.
        tree[fs] += dentry.counted;
    }

    private Shown folder(uint fs, uint index, uint depth, bool alternate)
    {
        Shown result;
        auto list = &model.folders[index].entries;
        foreach (i; 0 .. list.given)
        {
            auto dentry = list.items[i % list.items.length];
            count(result, fs, dentry);
            if (!dentry.hasChildren)
                continue;
            if (depth == maxDepth)
            {
                gap(tooDeep);
                continue;
            }
            auto below = folder(fs, dentry.folder, depth + 1, alternate);
            // The subtree's bytes go up, whatever becomes of the folder.
            result.bytes += below.bytes;
            if (!alternate && below.dentries && below.bytes >= pruneBelow)
            {
                if (dentry.name.canFind('/') || model.folders[dentry.folder].changed)
                {
                    lose(fs, below);
                    gap(lostFolder);
                    continue;
                }
                result.kept ~= Kept(dentry.name, below);
            }
            else
            {
                result.dentries += below.dentries;
                result.inodes += below.inodes;
            }
        }
        failed(*list, entriesUnreadable, entriesChanged);
        return result;
    }

    private void lose(uint fs, const Shown folder)
    {
        immutable path = unidentifiedPath(format("fs%s", fs), 0);
        put("dentry", path, folder.dentries);
        put(model.filesystems[fs].cache, path, folder.inodes);
        foreach (ref kept; folder.kept)
            lose(fs, kept.folder);
    }

    private void show(uint fs, string path, const Shown folder)
    {
        put("dentry", path, folder.dentries);
        put(model.filesystems[fs].cache, path, folder.inodes);
        foreach (ref kept; folder.kept)
            show(fs, path ~ "/" ~ directoryName(kept.name), kept.folder);
    }

    private void walk()
    {
        tree = new long[model.filesystems.length];
        counts["dentry"] = null;
        foreach (ref fs; model.filesystems)
            if (fs.cache !is null)
                counts[fs.cache] = null;
        foreach (index, ref fs; model.filesystems)
        {
            immutable i = cast(uint) index;
            immutable name = format("fs%s", i);
            foreach (r; 0 .. fs.roots.given)
            {
                auto root = fs.roots.items[r % fs.roots.items.length];
                Shown own;
                count(own, i, root.dentry);
                if (root.dentry.hasChildren)
                {
                    auto below = folder(i, root.dentry.folder, 0, r > 0);
                    own.dentries += below.dentries;
                    own.inodes += below.inodes;
                    own.kept = below.kept;
                }
                show(i, r ? unidentifiedPath(name, root.subvolume) : name, own);
            }
            failed(fs.roots, entriesUnreadable, entriesChanged);

            long listed;
            foreach (n; 0 .. fs.inodes.given)
            {
                auto inode = fs.inodes.items[n % fs.inodes.items.length];
                if (inode.aliased)
                    ++listed;
                else if (fs.cache is null)
                    gap(unknownCache);
                else
                    put(fs.cache, unidentifiedPath(name, inode.subvolume), 1);
            }
            failed(fs.inodes, inodesUnreadable, inodesChanged);
            // Every inode that a tree or the list gave is in a node or a gap.
            if (fs.cache is null)
                gap(unknownCache, max(listed, tree[i]));
            else if (listed > tree[i])
                put(fs.cache, unidentifiedPath(name, 0), listed - tree[i]);
        }
    }
}

private struct Run
{
    WalkedObjects walked;
    FileTree* tree;
    Synthetic[] sources;
    size_t batches;

    Counts counts()
    {
        Counts result;
        foreach (cache, list; walked.objects)
        {
            result[cache] = null;
            foreach (entry; list)
            {
                assert(entry.count > 0);
                immutable path = tree.path(entry.node).map!(part => part.name).join("/");
                assert(path !in result[cache], "A node is listed twice");
                result[cache][path] = entry.count;
            }
        }
        return result;
    }

    long[string] gaps()
    {
        long[string] result;
        foreach (gap; walked.gaps)
        {
            assert(gap.reason !in result && gap.count);
            result[gap.reason] = gap.count;
        }
        return result;
    }

    long total(string cache)
    {
        return walked.objects.get(cache, null).map!(entry => entry.count).sum(0L);
    }
}

private struct Options
{
    long pruneBelow;
    size_t jobs = 2;
    bool threads;
    WalkLimits limits;
    uint seed = 1;
    /// The system's counts, if not those of the model.
    Nullable!ObjectCounts counts;
    /// The sizes of objects, if not the usual ones.
    const(long[string]) objectSizes;
}

/// Walk `model`. `before` is run before each batch, with its number.
private Run walk(ref Model model, Options options = Options.init,
    scope void delegate(size_t batch) before = null)
{
    Run result;
    result.tree = new FileTree;
    result.sources = new Synthetic[options.jobs];
    foreach (ref source; result.sources)
        source.model = &model;
    WalkedFilesystem[] filesystems;
    foreach (i, ref fs; model.filesystems)
        filesystems ~= WalkedFilesystem(
            result.tree.child(0, Part(format("fs%s", i), Role.ordinary, false)), fs.cache);

    shared bool cancelled;
    Workers workers;
    if (options.threads)
        workers.start(&cancelled, options.jobs);
    scope(exit)
        if (options.threads)
            workers.finish();
    auto random = Random(options.seed);
    void run(WorkerJob[] jobs)
    {
        if (before !is null)
            before(result.batches);
        ++result.batches;
        if (options.threads)
        {
            workers.run(jobs);
            // Other workers may still use the jobs, so nothing may be released.
            if (workers.hasFailed)
            {
                scope(exit) abort();
                stderr.writeln(workers.failure);
            }
            return;
        }
        auto order = jobs.dup;
        randomShuffle(order, random);
        foreach (job; order)
            job.run(job.data);
    }

    size_t done, remaining, reports;
    bool ended;
    const(long[string])* objectSizes = &sizes;
    if (options.objectSizes !is null)
        objectSizes = &options.objectSizes;
    result.walked = walkObjects(result.sources, filesystems, *objectSizes,
        options.counts.isNull ? model.counts : options.counts.get, options.pruneBelow, *result.tree, &run, (steps, left) {
            assert(!ended);
            if (reports++)
            {
                // What a progress bar takes: no step that was not announced.
                assert(steps <= remaining, "More steps than remained");
                assert(left == 0 || steps + left >= remaining);
            }
            done += steps;
            remaining = left;
            ended = left == 0;
        }, options.limits);
    assert(ended);
    assert(done == result.sources.map!(s => s.dentries + s.unaliased[].sum + s.aliased[].sum).sum);
    assert(atomicLoad(heldBlocks) == 0, "Memory is still held");
    return result;
}

/// The result is that of the rules, and every object given is in it or a gap.
private void check(ref Model model, ref Run run, long pruneBelow)
{
    auto expected = Oracle.of(&model, pruneBelow);
    assert(run.counts == expected.counts, format("%s, expected %s", run.counts, expected.counts));
    assert(run.gaps == expected.gaps, format("%s, expected %s", run.gaps, expected.gaps));

    assert(run.total("dentry") == run.sources.map!(s => s.dentries).sum);
    long uncounted;
    /// The inodes of each known cache: those without a name, and of those with
    /// one the larger of what the list and what the trees have.
    long[string] inodes;
    foreach (i, ref fs; model.filesystems)
    {
        long unaliased, aliased, tree;
        foreach (ref source; run.sources)
        {
            unaliased += source.unaliased[i];
            aliased += source.aliased[i];
            tree += source.tree[i];
        }
        if (fs.cache is null)
            uncounted += unaliased + max(aliased, tree);
        else
            inodes.require(fs.cache) += unaliased + max(aliased, tree);
    }
    foreach (cache, count; inodes)
        assert(run.total(cache) == count, format("%s: %s, expected %s", cache, run.total(cache),
            count));
    assert(run.gaps.get(unknownCache, 0) == uncounted);
}

/// Trees and lists of every shape the source can give. Without `faults`, no list
/// fails, no folder is lost and no two in one folder have a name.
private Model randomModel(uint seed, bool faults = true)
{
    auto random = Random(seed);
    bool chance(int percent)
    {
        return uniform(0, 100, random) < percent;
    }
    Model model;
    size_t names;
    string name()
    {
        if (!faults)
            return format("d%s", ++names);
        if (chance(3))
            return "a/b";
        return ["a", "b", "c", "<not identified>", "x [1:2]"].choice(random);
    }
    void fail(T)(ref List!T list)
    {
        if (!faults || !chance(5))
            return;
        list.failAt = uniform(0, list.length + 1, random);
        list.failure = [WalkStep.unreadable, WalkStep.changed].choice(random);
    }

    // Some of the inodes of the trees are not in the list, and some of the list
    // are in no tree.
    long[] inTrees;
    size_t budget = 300;
    void fill(uint fs, uint folder, uint depth)
    {
        foreach (i; 0 .. uniform(0, 8, random))
        {
            if (!budget)
                break;
            --budget;
            immutable counted = chance(60);
            inTrees[fs] += counted;
            if (depth < 6 && chance(35))
            {
                immutable below = model.folder(folder, name(), counted);
                model.folders[below].changed = faults && chance(10);
                fill(fs, below, depth + 1);
            }
            else
                // Among them negative dentries and further names of an inode.
                model.folders[folder].entries.items ~= Dentry(counted, false, name(), 0);
        }
        fail(model.folders[folder].entries);
    }

    foreach (i; 0 .. uniform(1, 5, random))
    {
        immutable fs = model.filesystem(["ext4_inode_cache", "ext4_inode_cache",
            "shmem_inode_cache", null].choice(random));
        inTrees ~= 0;
        budget = 100;
        foreach (r; 0 .. uniform(0, 4, random))
        {
            immutable counted = chance(80);
            inTrees[fs] += counted;
            immutable subvolume = [0, 0, 5, 7].choice(random);
            if (chance(15))
                model.filesystems[fs].roots.items
                    ~= Root(Dentry(counted, false, null, 0), subvolume);
            else
                fill(fs, model.root(fs, counted, subvolume), 0);
        }
        fail(model.filesystems[fs].roots);
        foreach (n; 0 .. uniform(0, 2 * inTrees[fs] + 4, random))
        {
            immutable aliased = chance(75);
            model.filesystems[fs].inodes.items
                ~= ListedInode(aliased, aliased ? 0 : [0, 5, 9].choice(random));
        }
        fail(model.filesystems[fs].inodes);
    }
    return model;
}

private immutable long[] thresholds = [0, 2_000, 6_000, 1L << 40];

unittest // Random trees, in any order of jobs and batches.
{
    foreach (seed; 0 .. 400)
    {
        auto model = randomModel(seed);
        auto random = Random(seed + 1000);
        foreach (pruneBelow; thresholds)
        {
            Options options = { pruneBelow: pruneBelow, jobs: uniform(1, 5, random),
                seed: uniform(0, 1000, random) };
            options.limits.batchSteps = [1, 3, 17, 4096].choice(random);
            auto run = walk(model, options);
            check(model, run, pruneBelow);
        }
    }
}

unittest // Random trees on the threads of the scan.
{
    foreach (seed; 0 .. 40)
    {
        auto model = randomModel(seed);
        foreach (jobs; 1 .. 5)
            foreach (batchSteps; [1, 1 + seed % 9, 4096])
            {
                immutable pruneBelow = thresholds[(seed + jobs) % $];
                Options options = { pruneBelow: pruneBelow, jobs: jobs, threads: true };
                options.limits.batchSteps = batchSteps;
                auto run = walk(model, options);
                check(model, run, pruneBelow);
            }
    }
}

unittest // Folders that different threads finish at one moment.
{
    Model model;
    immutable fs = model.filesystem("ext4_inode_cache");
    immutable root = model.root(fs);
    foreach (i; 0 .. 40)
    {
        immutable parent = model.folder(root, format("p%s", i));
        foreach (j; 0 .. 50)
            model.files(model.folder(parent, format("c%s", j)), j % 3);
    }
    foreach (round; 0 .. 20)
    {
        immutable pruneBelow = thresholds[round % $];
        Options options = { pruneBelow: pruneBelow, jobs: 4, threads: true };
        options.limits.batchSteps = 4096;
        auto run = walk(model, options);
        check(model, run, pruneBelow);
    }
}

/// The counts of `whole`, a walk without a threshold, after `collapse`, which
/// is given the objects as `assemble` gives them.
private Counts afterCollapse(ref Run whole, long threshold, const long[string] objectSizes = sizes,
    const Bytes[uint] files = null)
{
    long[uint] bytes;
    foreach (cache, list; whole.walked.objects)
        if (objectSizes.get(cache, 0))
            foreach (entry; list)
                bytes.require(entry.node) += entry.count * objectSizes[cache];
    auto rows = NodeSizes(whole.tree.nodes.length);
    foreach (node, size; files)
        rows.add(node, size);
    auto moves = collapse(*whole.tree, rows, bytes, threshold);
    Counts result;
    foreach (cache, list; whole.walked.objects)
    {
        result[cache] = null;
        foreach (entry; list)
        {
            immutable node = moves.objects[entry.node] ? moves.objects[entry.node] : entry.node;
            result[cache].require(
                whole.tree.path(node).map!(part => part.name).join("/")) += entry.count;
        }
    }
    return result;
}

/// The dentries of each node of a walk with a threshold of 2000, and of the
/// collapse of one without.
private void differs(ref Model model, long[string] pruned, long[string] collapsed)
{
    Options options = { pruneBelow: 2_000 };
    auto early = walk(model, options);
    check(model, early, 2_000);
    assert(early.counts["dentry"] == pruned, format("%s", early.counts));
    auto whole = walk(model);
    auto late = afterCollapse(whole, 2_000);
    assert(late["dentry"] == collapsed, format("%s", late));
}

unittest // By design: folders of one name are pruned each by its own size.
{
    Model model;
    immutable root = model.root(model.filesystem("ext4_inode_cache"));
    foreach (i; 0 .. 2)
        model.files(model.folder(root, "a"), 1);
    differs(model, ["fs0": 5L], ["fs0": 3L, "fs0/a": 2L]);
}

unittest // By design: a small folder that has changed is not read again.
{
    foreach (slash; [false, true])
    {
        Model model;
        immutable root = model.root(model.filesystem("ext4_inode_cache"));
        immutable a = model.folder(root, slash ? "a/b" : "a");
        model.folders[a].changed = !slash;
        model.files(a, 1);
        differs(model, ["fs0": 3L], ["fs0": 2L, "fs0/<not identified>": 1L]);
    }
}

unittest // By design: what is not shown still counts for the size of the folders above.
{
    Model model;
    immutable root = model.root(model.filesystem("ext4_inode_cache"));
    immutable changed = model.folder(model.folder(root, "p"), "c");
    model.folders[changed].changed = true;
    model.files(changed, 2);
    differs(model, ["fs0": 2L, "fs0/p": 1L, "fs0/<not identified>": 2L],
        ["fs0": 3L, "fs0/<not identified>": 2L]);
}

unittest // By design: objects of no listed size keep no folder.
{
    foreach (unlisted; [false, true])
    {
        Model model;
        immutable root = model.root(model.filesystem("ext4_inode_cache"));
        // Negative dentries, so that the folder has no other objects.
        model.files(model.folder(root, "a"), 2, false);
        long[string] objectSizes = ["ext4_inode_cache": 1000];
        if (!unlisted)
            objectSizes["dentry"] = 0;
        Options options = { pruneBelow: 500, objectSizes: objectSizes };
        auto early = walk(model, options);
        assert(early.counts["dentry"] == ["fs0": 4L], format("%s", early.counts));
        options.pruneBelow = 0;
        auto whole = walk(model, options);
        auto late = afterCollapse(whole, 500, objectSizes);
        assert(late["dentry"] == ["fs0": 2L, "fs0/a": 2L], format("%s", late));
    }
}

unittest // Cached files count to the size of a folder in `collapse` only.
{
    Model model;
    immutable root = model.root(model.filesystem("ext4_inode_cache"));
    model.files(model.folder(root, "a"), 1);
    Options options = { pruneBelow: 2_000 };
    auto early = walk(model, options);
    assert(early.counts["dentry"] == ["fs0": 3L], format("%s", early.counts));
    auto whole = walk(model);
    // A file in a, after the filesystem's node.
    immutable a = whole.tree.child(1, Part("a", Role.ordinary, false));
    immutable file = whole.tree.distinct(a, Part("f [1:2]", Role.ordinary, false));
    auto late = afterCollapse(whole, 2_000, sizes, [file: [5_000L, 5_000L]]);
    assert(late["dentry"] == ["fs0": 2L, "fs0/a": 1L], format("%s", late));
}

unittest // Without memory for any one thing the walk needs, the scan fails.
{
    auto model = small();
    immutable fs = 0;
    // A folder that is not shown, and more subvolumes than a tally first holds.
    model.folders[model.folder(0, "gone")].changed = true;
    foreach (subvolume; 0 .. 40)
        model.filesystems[fs].inodes.items ~= ListedInode(false, 100 + subvolume);
    scope(exit) atomicStore(allocationsLeft, -1L);
    foreach (threads; [false, true])
        foreach (batchSteps; [3, 4096])
        {
            Options options = { jobs: 3, threads: threads };
            options.limits.batchSteps = batchSteps;
            immutable held = atomicLoad(heldBlocks);
            long failures;
            for (;; ++failures)
            {
                atomicStore(allocationsLeft, failures);
                immutable message = collectExceptionMsg(walk(model, options));
                assert(atomicLoad(heldBlocks) == held);
                // None was left to fail.
                if (atomicLoad(allocationsLeft) >= 0)
                {
                    assert(message is null, message);
                    break;
                }
                assert(message == "Not enough memory for the scan", format("%s: %s", failures,
                    message));
            }
            // The records and tallies.
            assert(failures > 5 + 2, format("%s allocations", failures));
        }
}

unittest // Pruned during the walk or collapsed after it, the folders are the same.
{
    foreach (seed; 0 .. 200)
    {
        auto model = randomModel(seed, false);
        auto whole = walk(model);
        foreach (threshold; thresholds[1 .. $] ~ [1L, 1_192, 1_193, 3_000])
        {
            auto collapsed = afterCollapse(whole, threshold);
            Options options = { pruneBelow: threshold };
            auto pruned = walk(model, options);
            assert(pruned.counts == collapsed,
                format("seed %s, %s: %s, expected %s", seed, threshold, pruned.counts, collapsed));
        }
    }
}

/// A filesystem with every kind of list: an inode list, roots with alternate
/// ones, and folders in folders.
private Model small()
{
    Model model;
    immutable fs = model.filesystem("ext4_inode_cache");
    immutable root = model.root(fs);
    model.files(root, 1);
    immutable d = model.folder(root, "d");
    model.files(d, 1);
    model.files(model.folder(d, "e"), 2);
    model.files(d, 1, false);
    model.files(root, 1);
    model.files(model.root(fs, true, 5), 2);
    model.files(model.root(fs), 1);
    model.filesystems[fs].inodes.items = [ListedInode(true), ListedInode(false, 5),
        ListedInode(true), ListedInode(false)];
    return model;
}

unittest // A job reads each list to its end before it opens another.
{
    // Its roots and folders have more after a folder, and the source fails the
    // rest of a list that its job has left.
    auto model = small();
    foreach (threads; [false, true])
        foreach (jobs; 1 .. 4)
            foreach (batchSteps; [1, 4096])
            {
                Options options = { jobs: jobs, threads: threads };
                options.limits.batchSteps = batchSteps;
                auto run = walk(model, options);
                check(model, run, 0);
                assert(!run.gaps.length, format("%s", run.gaps));
            }
}

unittest // A failure at any position of any list.
{
    void expect(T)(ref Model model, ref List!T list, string unreadable, string changed)
    {
        foreach (at; 0 .. list.length + 1)
            foreach (failure; [WalkStep.unreadable, WalkStep.changed])
            {
                list.failAt = at;
                list.failure = failure;
                foreach (batchSteps; [1, 4096])
                {
                    Options options;
                    options.limits.batchSteps = batchSteps;
                    auto run = walk(model, options);
                    check(model, run, 0);
                    assert(run.gaps
                        == [(failure == WalkStep.unreadable ? unreadable : changed): 1L],
                        format("%s", run.gaps));
                }
            }
        list.failAt = size_t.max;
    }
    auto model = small();
    expect(model, model.filesystems[0].inodes, inodesUnreadable, inodesChanged);
    expect(model, model.filesystems[0].roots, entriesUnreadable, entriesChanged);
    foreach (i; 0 .. model.folders.length)
        expect(model, model.folders[i].entries, entriesUnreadable, entriesChanged);
}

unittest // Assembly limitations and both failed walks reach saved provenance.
{
    import ncmu.collect.collector : Gap, ScanResult;
    import ncmu.collect.full : finishFullResult;
    import ncmu.model.model : MemoryModel = Model;

    auto source = small();
    source.filesystems[0].inodes.failAt = 0;
    source.filesystems[0].roots.failAt = 0;
    auto run = walk(source);
    ScanResult result;
    result.limitations = ["A source was unavailable."];
    ScanResult assembled = { model: new MemoryModel, coverage: "Coverage summary",
        limitations: ["A counter was reduced to zero."] };
    finishFullResult(result, assembled, null, null, run.walked);
    assert(result.gaps.canFind(Gap(inodesUnreadable, 1)));
    assert(result.gaps.canFind(Gap(entriesUnreadable, 1)));
    assert(result.model.provenance == ["A source was unavailable.", "A counter was reduced to zero.",
        inodesUnreadable ~ ": 1", entriesUnreadable ~ ": 1", "Coverage summary"]);
}

unittest // A folder that is its own child ends at the depth limit.
{
    Model model;
    immutable fs = model.filesystem("ext4_inode_cache");
    immutable root = model.root(fs);
    immutable a = model.folder(root, "a");
    model.folders[a].entries.items = [Dentry(true, true, "a", a)];
    auto run = walk(model);
    assert(run.gaps == [tooDeep: 1L], format("%s", run.gaps));
    assert(run.total("dentry") == maxDepth + 2);
    assert(run.walked.peakRecords <= maxDepth + 1);
}

unittest // Two children that are their folder end at the system's counts.
{
    Model model;
    immutable fs = model.filesystem("ext4_inode_cache");
    immutable root = model.root(fs);
    immutable a = model.folder(root, "a");
    model.folders[a].entries.items = [Dentry(true, true, "a", a), Dentry(true, true, "a", a)];
    immutable counted = model.counts.dentries;
    foreach (threads; [false, true])
    {
        Options options = { jobs: 4, threads: threads };
        auto run = walk(model, options);
        assert(run.gaps[moreDentries] == 1);
        assert(run.total("dentry") <= counted + counted / 8 + 65_536 + 4 * 256);
        assert(run.total("dentry") > 60_000);
    }
}

unittest // Lists that never end, of each kind.
{
    foreach (kind; 0 .. 3)
    {
        auto model = small();
        auto fs = &model.filesystems[0];
        auto counted = model.counts;
        // The counts are taken first, as an endless list has none.
        Options options = { jobs: 3, counts: Nullable!ObjectCounts(counted) };
        if (kind == 0)
            fs.inodes.repeat = size_t.max;
        else if (kind == 1)
        {
            fs.roots.items = [Root(Dentry(true, false, null, 0))];
            fs.roots.repeat = size_t.max;
        }
        else
        {
            model.folders[0].entries.items = [Dentry(true, false, "f", 0)];
            model.folders[0].entries.repeat = size_t.max;
        }
        auto run = walk(model, options);
        immutable inodeBound = counted.inodes + counted.inodes / 8 + 65_536;
        immutable dentryBound = counted.dentries + counted.dentries / 8 + 65_536;
        if (kind == 0)
        {
            assert(run.gaps == [moreInodes: 1L], format("%s", run.gaps));
            assert(run.sources.map!(s => s.aliased[0] + s.unaliased[0]).sum == inodeBound);
        }
        else
        {
            assert(run.gaps == [moreDentries: 1L], format("%s", run.gaps));
            immutable given = run.sources.map!(s => s.dentries).sum;
            // Not before the bound, and not beyond what the jobs can hold.
            assert(given >= dentryBound && given <= dentryBound + 3 * 256);
            assert(run.total("dentry") == given);
        }
    }
}

unittest // Exactly as many dentries as the bound allows, walked by several jobs.
{
    enum dentryBound = 65_536;
    Model model;
    immutable fs = model.filesystem("ext4_inode_cache");
    immutable root = model.root(fs);
    // The root, the entries of the folders and their files.
    foreach (i; 0 .. 8)
        model.files(model.folder(root, format("d%s", i)), i ? 8_000 : dentryBound - 9 - 7 * 8_000);
    assert(model.counts.dentries == dentryBound);
    foreach (jobs; 2 .. 5)
        foreach (batchSteps; [1, 100, 4096])
            foreach (threads; [false, true])
            {
                Options options = { jobs: jobs, threads: threads,
                    counts: nullable(ObjectCounts(0, 0)) };
                options.limits.batchSteps = batchSteps;
                auto run = walk(model, options);
                check(model, run, 0);
                assert(run.total("dentry") == dentryBound && !run.gaps.length);
            }
}

unittest // A chain deeper than the limit.
{
    Model model;
    immutable fs = model.filesystem("ext4_inode_cache");
    auto folder = model.root(fs);
    foreach (i; 0 .. maxDepth + 50)
        folder = model.folder(folder, "d");
    auto run = walk(model);
    check(model, run, 0);
    assert(run.gaps == [tooDeep: 1L], format("%s", run.gaps));
    // The root, and the folders down to the one that is not entered.
    assert(run.total("dentry") == 1 + maxDepth + 1);
}

unittest // A changed folder, and the folders kept below it.
{
    foreach (slash; [false, true])
    {
        Model model;
        immutable fs = model.filesystem("ext4_inode_cache");
        immutable root = model.root(fs);
        immutable a = model.folder(root, "a");
        immutable b = model.folder(a, slash ? "b/c" : "b");
        model.files(b, 2);
        model.files(model.folder(b, "d"), 3);
        model.files(model.folder(b, "e"), 4);
        model.files(a, 1);
        if (!slash)
            model.folders[b].changed = true;
        // From 3000 on, a is kept by the bytes of b only, which is not shown.
        foreach (pruneBelow; [0, 3_000, 5_000])
        {
            foreach (threads; [false, true])
            {
                Options options = { pruneBelow: pruneBelow, jobs: 4, threads: threads };
                auto run = walk(model, options);
                check(model, run, pruneBelow);
                assert(run.gaps == [lostFolder: 1L], format("%s", run.gaps));
                // The entry of b is in a; what is in b and below it is not.
                assert(run.counts["dentry"] == ["fs0": 2L, "fs0/a": 2L,
                    "fs0/<not identified>": 11L], format("%s", run.counts));
                assert(run.counts["ext4_inode_cache"] == run.counts["dentry"]);
            }
        }
    }
}

unittest // Two folders of one name have one node, and their sum.
{
    Model model;
    immutable fs = model.filesystem("shmem_inode_cache");
    immutable root = model.root(fs);
    model.files(model.folder(root, "a"), 2);
    model.files(model.folder(root, "a"), 3);
    auto run = walk(model);
    check(model, run, 0);
    assert(run.counts["dentry"] == ["fs0": 3L, "fs0/a": 5L], format("%s", run.counts));
}

unittest // Without a known cache, inodes of the trees and of the list are in the gap.
{
    foreach (listed; [0, 2, 9])
    {
        Model model;
        immutable fs = model.filesystem(null);
        model.files(model.root(fs), 4);
        model.filesystems[fs].inodes.items = [ListedInode(false)];
        foreach (i; 0 .. listed)
            model.filesystems[fs].inodes.items ~= ListedInode(true);
        auto run = walk(model);
        check(model, run, 0);
        // The root's and the files', or the more that the list has.
        assert(run.gaps == [unknownCache: 1L + max(5, listed)], format("%s", run.gaps));
        assert(run.counts == ["dentry": ["fs0": 5L]]);
    }
}

unittest // Walked caches have an entry, even without objects.
{
    Model model;
    model.filesystem("ext4_inode_cache");
    model.filesystem(null);
    auto run = walk(model);
    check(model, run, 0);
    Counts nothing = ["dentry": null, "ext4_inode_cache": null];
    assert(run.counts == nothing);
    Model none;
    auto empty = walk(none);
    Counts dentries = ["dentry": null];
    assert(empty.counts == dentries);
}

unittest // A runner that throws between batches leaves no memory held.
{
    auto model = randomModel(7);
    Options options = { jobs: 3 };
    options.limits.batchSteps = 5;
    immutable batches = walk(model, options).batches;
    assert(batches > 3);
    foreach (at; 0 .. batches)
    {
        assert(collectExceptionMsg(walk(model, options, (batch) {
            if (batch == at)
                throw new Exception("Scan cancelled");
        })) == "Scan cancelled");
        assert(atomicLoad(heldBlocks) == 0);
    }
}

unittest // Memory follows the folders that are live, not the objects.
{
    Model model;
    immutable fs = model.filesystem("ext4_inode_cache");
    immutable root = model.root(fs);
    model.files(root, 1);
    model.folders[root].entries.repeat = 1_000_000;
    auto large = walk(model);
    assert(large.total("dentry") == 1_000_001 && large.walked.peakRecords == 1);

    // 100 folders of 100 folders of 10 files.
    Model wide;
    immutable other = wide.filesystem("ext4_inode_cache");
    immutable top = wide.root(other);
    immutable middle = wide.folder(top, "d");
    immutable leaves = wide.folder(middle, "d");
    wide.files(leaves, 10);
    wide.folders[top].entries.repeat = 100;
    wide.folders[middle].entries.repeat = 100;
    Options options = { pruneBelow: 1L << 40, jobs: 1,
        counts: nullable(ObjectCounts(0, 2_000_000)) };
    auto run = walk(wide, options);
    assert(run.total("dentry") == 1 + 100 * (1 + 100 * 11));
    // The root, its folders, and those of the one of them that is being walked.
    assert(run.walked.peakRecords == 1 + 100 + 100,
        format("%s records", run.walked.peakRecords));
}
