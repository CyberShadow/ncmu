module ncmu.collect.native_test;

version (unittest):
import core.sys.posix.unistd : getpid, symlink;
import ncmu.collect.native : cgroupObstacle, limitedServiceLimitation, pageFilesObstacle;
import ncmu.collect.system : Cgroup, CgroupMount, CounterState;
import std.file : mkdir, remove, rmdirRecurse, tempDir, write;
import std.format : format;
import std.string : toStringz;

private immutable string[] names = ["kpageflags", "kpagecount", "kpagecgroup"];

/// Make the three page files of 8 frames, let `damage` change the file at the
/// path of `name`, and say what keeps frame 7 from being read.
private string obstacle(string name, scope void delegate(string path) damage)
{
    auto directory = format("%s/ncmu-native-test-%s", tempDir, getpid());
    mkdir(directory);
    scope(exit) rmdirRecurse(directory);
    foreach (each; names)
        write(directory ~ "/" ~ each, new ulong[8]);
    damage(directory ~ "/" ~ name);
    auto found = pageFilesObstacle(directory, 7);
    return found is null ? null : found[directory.length + 1 .. $];
}

unittest // Page files that can all be read are no obstacle.
{
    assert(obstacle("kpageflags", (path) {}) is null);
}

unittest // Only kpagecgroup may be missing.
{
    assert(obstacle("kpagecgroup", (path) { remove(path); }) is null);
    foreach (name; names[0 .. 2])
        assert(obstacle(name, (path) { remove(path); }) == name ~ " cannot be read");
}

unittest // A page file that is there and cannot be read is an obstacle, kpagecgroup too.
{
    foreach (name; names)
    {
        auto expected = name ~ " cannot be read";
        // It opens and gives no word of the frame: a short file, or a directory.
        assert(obstacle(name, (path) { write(path, new ulong[7]); }) == expected);
        assert(obstacle(name, (path) { remove(path); mkdir(path); }) == expected);
        // It does not open, for another reason than being missing: a loop of links.
        assert(obstacle(name, (path) {
            remove(path);
            assert(symlink(path.toStringz, path.toStringz) == 0);
        }) == expected);
    }
}

unittest // The counters of a tree may be missing, and must be readable otherwise.
{
    auto directory = format("%s/ncmu-native-test-%s", tempDir, getpid());
    mkdir(directory);
    scope(exit) rmdirRecurse(directory);
    bool counted;
    assert(cgroupObstacle(directory, counted) is null);
    write(directory ~ "/memory.stat", "anon 0\n");
    assert(cgroupObstacle(directory, counted) is null);
    remove(directory ~ "/memory.stat");
    assert(symlink("memory.stat", (directory ~ "/memory.stat").toStringz) == 0);
    assert(cgroupObstacle(directory, counted) == directory ~ "/memory.stat cannot be read");
}

unittest // The limited view says that there are no counters only where there are none.
{
    static Cgroup group(CounterState state)
    {
        Cgroup result = { path: "/", memoryState: state };
        return result;
    }

    CgroupMount mounted = { root: "/", path: "/sys/fs/cgroup" };
    enum none = "Services are not identified: the cgroup v2 tree has no memory counters.";
    enum unread = "No cgroup v2 memory counters could be read. Services cannot be identified.";
    with (CounterState)
    {
        assert(limitedServiceLimitation(0, mounted, [group(absent), group(absent)]) == none);
        assert(limitedServiceLimitation(0, mounted, [group(unreadable)]) == unread);
        assert(limitedServiceLimitation(0, mounted, [group(absent), group(unreadable)]) == unread);
        assert(limitedServiceLimitation(0, mounted, [group(unreadable), group(read)]) is null);
    }
    assert(limitedServiceLimitation(0, CgroupMount.init, null)
        == "Services are not identified: no cgroup v2 mount was found.");
    assert(limitedServiceLimitation(13, CgroupMount.init, null)
        == "Could not read the mount information. Services cannot be identified.");
}

unittest // A root that has counters and cannot be listed is an obstacle.
{
    import std.conv : octal;
    import std.file : getAttributes, setAttributes;

    auto directory = format("%s/ncmu-native-test-%s", tempDir, getpid());
    mkdir(directory);
    auto mode = getAttributes(directory);
    scope(exit)
    {
        setAttributes(directory, mode);
        rmdirRecurse(directory);
    }
    write(directory ~ "/memory.stat", "anon 0\n");
    // Its files can be opened, and it cannot be listed.
    setAttributes(directory, octal!311);
    bool counted;
    assert(cgroupObstacle(directory, counted) == directory ~ " cannot be read");
    // Without counters it is not walked.
    remove(directory ~ "/memory.stat");
    assert(cgroupObstacle(directory, counted) is null);
}
