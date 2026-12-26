/// Reading of processes and cgroups that the limited view and the full scan
/// share.
module ncmu.collect.readers;

import core.stdc.errno : errno, ENOENT, ENODEV, ENAMETOOLONG;
import core.sys.posix.fcntl : AT_FDCWD, O_CLOEXEC, O_DIRECTORY, O_NOFOLLOW, O_RDONLY;
import core.sys.posix.sys.stat : lstat, stat_t;
import ncmu.collect.collector : Gap, WorkerJob;
import ncmu.collect.system;
import ncmu.model.model : Process;
import std.algorithm : all, any, min, sort;
import std.ascii : isDigit;
import std.conv : to;
import std.exception : enforce;
import std.format : format;
import std.string : lastIndexOf, toStringz;
import std.utf : byCodeUnit;

/// One kept program name per listed PID, up to 64 MiB total. Reading the
/// first argument never stages more than 1 MiB per process.
package size_t programReadLimit(size_t processes)
{
    import std.algorithm : max;
    return min(1024 * 1024, 64 * 1024 * 1024 / max(1, processes));
}

package enum longProgramNames = "Program names beyond the scan's text allowance";

/// The process IDs among the directory names of /proc, ascending.
ulong[] parseProcessIds(string names)
{
    ulong[] pids;
    foreach (entry; names.splitBytes('\0'))
        if (entry.length && entry.byCodeUnit.all!isDigit)
            pids ~= entry.to!ulong;
    pids.sort;
    return pids;
}

/// The files of one process that describe it.
struct ProcessMetadata
{
    FileRead stat, comm, cmdline, status, cgroup;

    void readStat(int directory) @nogc nothrow
    {
        stat.readAt(directory, "stat");
    }

    /// The other files; `membership` is whether services are told apart, and so
    /// whether the cgroup is read, which a kernel without cgroups lacks.
    void readRest(int directory, bool membership, size_t argumentLimit = 1024 * 1024) @nogc nothrow
    {
        comm.readAt(directory, "comm");
        cmdline.readAt(directory, "cmdline", argumentLimit);
        status.readAt(directory, "status");
        if (membership)
            cgroup.readAt(directory, "cgroup");
    }

    bool disappeared() const
    {
        return vanished(stat.error) || vanished(comm.error) || vanished(cmdline.error) ||
            vanished(status.error) || vanished(cgroup.error);
    }

    bool unreadable() const
    {
        return errors[].any!(error => error != 0);
    }

    static immutable names = ["stat", "comm", "cmdline", "status", "cgroup"];

    /// Those of the files of `names`.
    int[5] errors() const
    {
        // proc_cgroup_show can run out of room for the namespace-relative path.
        return [stat.processError, comm.processError, cmdline.processError, status.processError,
            cgroup.error == ENAMETOOLONG ? 0 : cgroup.processError];
    }

    void recordUnavailable(ref ProcessReadGaps gaps) const
    {
        auto errors = [stat.unavailableProcessRecord, comm.unavailableProcessRecord,
            cmdline.unavailableProcessRecord, status.unavailableProcessRecord,
            cgroup.error == ENAMETOOLONG ? cgroup.error : cgroup.unavailableProcessRecord];
        foreach (i, error; errors)
            if (error)
                gaps.add(names[i], error);
    }

    /// See `.enforceOwnResources`; `directory` is that of the process.
    void enforceOwnResources(lazy string directory) const
    {
        foreach (i, error; errors)
            .enforceOwnResources(error, directory ~ "/" ~ names[i]);
    }

    /// The fields of stat after the command name, starting with the state.
    string[] statFields() const
    {
        return statFields(stat.text);
    }

    /// Those of any reading of the file.
    static string[] statFields(string line)
    {
        auto end = line.lastIndexOf(')');
        enforce(end >= 0, "Invalid process stat");
        auto fields = line[end + 1 .. $].kernelFields;
        enforce(fields.length >= 2, "Invalid process stat");
        return fields;
    }

    /// Everything but the sizes of the process's memory.
    Process parse(out ulong startTicks) const
    {
        Process metadata;
        auto commLine = comm.error ? null : comm.text;
        if (commLine.length && commLine[$ - 1] == '\n')
            commLine = commLine[0 .. $ - 1];
        metadata.comm = commLine.idup;

        metadata.program = programName(cmdline.error ? null : cmdline.text, metadata.comm);
        if (!metadata.program.length && (comm.error || cmdline.error))
            metadata.program = "<unknown>";

        if (!stat.error)
        {
            auto fields = statFields();
            metadata.ppid = fields[1].to!ulong;
            startTicks = fields[22 - 3].to!ulong;
        }

        if (!status.error)
            metadata.hasUid = parseProcessUid(status.text, metadata.uid);
        if (!cgroup.error)
            metadata.unit = parseProcessCgroup(cgroup.text);
        return metadata;
    }
}

/// One diagnostic per unavailable proc file and errno.
struct ProcessReadGaps
{
    private struct Failure
    {
        string file;
        int error;
    }

    private ulong[Failure] counts;

    void add(string file, int error)
    {
        ++counts[Failure(file, error)];
    }

    Gap[] entries() const
    {
        auto keys = counts.keys;
        keys.sort!((a, b) => a.file == b.file ? a.error < b.error : a.file < b.file);
        Gap[] gaps;
        foreach (key; keys)
            gaps ~= Gap(format("Process %s could not be read (error %s)", key.file, key.error),
                counts[key]);
        return gaps;
    }
}

unittest // Losing an overlong membership leaves the process readable.
{
    ProcessMetadata metadata;
    metadata.cgroup.error = ENAMETOOLONG;
    assert(!metadata.unreadable && !metadata.disappeared);
    assert(metadata.errors[$ - 1] == 0);
    assert(metadata.cgroup.error == ENAMETOOLONG);
}

/// Whether a reading of /proc/PID/stat is of a kernel thread.
bool isKernelThread(string stat)
{
    enum kernelThread = 0x0020_0000; // PF_KTHREAD
    return (ProcessMetadata.statFields(stat)[9 - 3].to!ulong & kernelThread) != 0;
}

private struct GroupFiles
{
    const(char)* path;
    DirectoryRead directory;
    FileRead stat, current, swap, zswap;
    int error;

    WorkerJob job(const(char)* path)
    {
        this.path = path;
        return WorkerJob(&run, &this);
    }

    private static void run(void* data) @nogc nothrow
    {
        auto group = cast(GroupFiles*) data;
        auto fd = openRetrying(AT_FDCWD, group.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (fd < 0)
        {
            group.error = errno;
            return;
        }
        group.stat.readAt(fd, "memory.stat");
        group.current.readAt(fd, "memory.current");
        group.swap.readAt(fd, "memory.swap.current");
        group.zswap.readAt(fd, "memory.zswap.current");
        group.directory.readOwnedDirectory(fd);
        if (!group.directory.error && (group.stat.error == ENODEV || group.current.error == ENODEV ||
            group.swap.error == ENODEV || group.zswap.error == ENODEV))
        {
            // Kernfs can revoke an open counter when its cgroup disappears.
            stat_t entry;
            if (lstat(group.path, &entry) == 0)
            {
                if (entry.st_ino != group.directory.inode)
                    group.error = ENOENT;
            }
            else if (vanishedDirectory(errno))
                group.error = errno;
        }
    }

    /// Running short of our own is not a counter that cannot be read.
    void enforceOwnResources(lazy string directory) const
    {
        .enforceOwnResources(error, directory);
        .enforceOwnResources(this.directory.error, directory);
        .enforceOwnResources(stat.error, directory ~ "/memory.stat");
        .enforceOwnResources(current.error, directory ~ "/memory.current");
        .enforceOwnResources(swap.error, directory ~ "/memory.swap.current");
        .enforceOwnResources(zswap.error, directory ~ "/memory.zswap.current");
    }

    static bool vanishedDirectory(int error) @nogc nothrow
    {
        return error == ENOENT || error == ENODEV;
    }

    static CounterState counterState(int error)
    {
        if (!error)
            return CounterState.read;
        return error == ENOENT ? CounterState.absent : CounterState.unreadable;
    }

    bool counterReadFailed() const
    {
        foreach (status; [stat.error, current.error, swap.error, zswap.error])
            if (counterState(status) == CounterState.unreadable)
                return true;
        return false;
    }
}

/// One reading of the cgroup tree.
struct CgroupReading
{
    Cgroup[] groups;
    /// How many groups have counters that could not be read.
    size_t unreadable;
}

/**
 * Read the tree at `mount`, in batches given to `run`. `progress` is told after
 * each batch how many groups were read and how many are known to remain.
 */
CgroupReading readCgroups(CgroupMount mount, scope void delegate(WorkerJob[]) run,
    scope void delegate(size_t batch, size_t scanned, size_t pending) progress)
{
    CgroupReading result;
    string[] pending = ["/"];
    enum batchSize = 16;
    size_t scanned;
    while (pending.length)
    {
        auto batch = pending[0 .. min(batchSize, pending.length)];
        pending = pending[batch.length .. $];
        GroupFiles[batchSize] files;
        WorkerJob[] jobs;
        foreach (i, path; batch)
            jobs ~= files[i].job((path == "/" ? mount.path : mount.path ~ path).toStringz);
        run(jobs);
        foreach (i, path; batch)
        {
            auto request = &files[i];
            request.enforceOwnResources(path == "/" ? mount.path : mount.path ~ path);
            auto directoryError = request.error ? request.error : request.directory.error;
            if (GroupFiles.vanishedDirectory(directoryError))
            {
                enforce(path != "/",
                    format("The cgroup tree at %s disappeared during the scan", mount.path));
                continue;
            }

            Cgroup group;
            group.path = path;
            if (directoryError)
            {
                group.memoryState = group.zswapState = group.swapState = CounterState.unreadable;
                result.groups ~= group;
                ++result.unreadable;
                continue;
            }
            auto prefix = path == "/" ? "/" : path ~ "/";
            foreach (name; request.directory.names.splitBytes('\0'))
                if (name.length)
                    pending ~= prefix ~ name;
            group.inode = request.directory.inode;
            group.memoryState = GroupFiles.counterState(request.stat.error);
            group.swapState = GroupFiles.counterState(request.swap.error);
            group.zswapState = GroupFiles.counterState(request.zswap.error);
            if (group.memoryState == CounterState.read)
                group.memoryStat = parseMemoryStat(request.stat.text);
            if (!request.current.error)
                group.memoryCurrent = parseCurrent(request.current.text);
            if (!request.swap.error)
                group.swapCurrent = parseCurrent(request.swap.text);
            if (!request.zswap.error)
                group.zswapCurrent = parseCurrent(request.zswap.text);
            if (request.counterReadFailed())
                ++result.unreadable;
            result.groups ~= group;
        }
        scanned += batch.length;
        progress(batch.length, scanned, pending.length);
    }
    return result;
}

unittest // A root that is not there is no tree, and one that cannot be listed is unread.
{
    import std.exception : collectExceptionMsg;
    import std.file : rmdirRecurse, mkdir, symlink, tempDir;
    import std.process : thisProcessID;

    auto directory = format("%s/ncmu-readers-test-%s", tempDir, thisProcessID);
    mkdir(directory);
    scope(exit) rmdirRecurse(directory);
    static void run(WorkerJob[] jobs)
    {
        foreach (job; jobs)
            job.run(job.data);
    }
    CgroupReading read(string path)
    {
        CgroupMount mount = { root: "/", path: path };
        return readCgroups(mount, (jobs) { run(jobs); }, (batch, scanned, pending) {});
    }

    auto absent = directory ~ "/absent";
    assert(collectExceptionMsg(read(absent))
        == "The cgroup tree at " ~ absent ~ " disappeared during the scan");
    // A loop of links does not open, and is not missing.
    symlink("loop", directory ~ "/loop");
    auto unread = read(directory ~ "/loop");
    assert(unread.groups.length == 1 && unread.unreadable == 1);
    assert(unread.groups[0].memoryState == CounterState.unreadable);
}

unittest // Running out of descriptors or memory is no unreadable counter.
{
    import core.stdc.errno : EMFILE, ENFILE, ENOMEM, EACCES;
    import std.exception : assertThrown, assertNotThrown;

    foreach (status; [EMFILE, ENFILE, ENOMEM])
    {
        GroupFiles directory, counter;
        directory.error = status;
        assertThrown(directory.enforceOwnResources("/g"));
        counter.zswap.error = status;
        assertThrown(counter.enforceOwnResources("/g"));
        ProcessMetadata metadata;
        metadata.cgroup.error = status;
        metadata.cgroup.allocationFailed = status == ENOMEM;
        assertThrown(metadata.enforceOwnResources("/proc/1"));
    }
    GroupFiles refused;
    refused.current.error = EACCES;
    assertNotThrown(refused.enforceOwnResources("/g"));
}

unittest // An absent cgroup feature is local to that counter; other failures are reported.
{
    import core.stdc.errno : EACCES, EIO, EPERM;

    GroupFiles absent, denied;
    absent.stat.error = absent.current.error = absent.swap.error = absent.zswap.error = ENOENT;
    assert(!absent.counterReadFailed);
    foreach (status; [EACCES, EPERM, EIO, ENODEV])
    {
        denied.stat.error = status;
        assert(denied.counterReadFailed);
        denied.stat.error = 0;
        denied.current.error = status;
        assert(denied.counterReadFailed);
        denied.current.error = 0;
        denied.swap.error = status;
        assert(denied.counterReadFailed);
        denied.swap.error = 0;
        denied.zswap.error = status;
        assert(denied.counterReadFailed);
        denied.zswap.error = 0;
        assert(!absent.counterReadFailed);
    }
}
