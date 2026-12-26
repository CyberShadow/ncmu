module ncmu.collect.native;

import core.stdc.errno : errno, EINTR, ENOENT, ENOMEM, ESRCH;
import core.sys.linux.sys.mman : MAP_ANONYMOUS;
import core.sys.posix.fcntl : AT_FDCWD, O_CLOEXEC, O_DIRECTORY, O_NOFOLLOW, O_RDONLY;
import core.sys.posix.sys.mman : mmap, munmap, MAP_FAILED, MAP_PRIVATE, PROT_READ, PROT_WRITE;
import core.sys.posix.unistd : close, geteuid, pread;
import ncmu.collect.collector;
import ncmu.collect.counters;
import ncmu.collect.full;
import ncmu.collect.join : decodePagemap, EntryKind;
import ncmu.collect.readers;
import ncmu.collect.system;
import std.algorithm : any, min;
import std.datetime.systime : Clock;
import std.datetime.timezone : UTC;
import std.exception : enforce, errnoEnforce;
import std.format : format;
import std.string : toStringz;

/// The full scan if this system lets it run, and otherwise the limited view.
Collector nativeCollector(ScanOptions options = ScanOptions.init)
{
    CgroupMount cgroup;
    bool counted;
    auto obstacle = fullScanObstacle(cgroup, counted);
    if (obstacle is null)
        return new FullCollector(cgroup, counted, options);
    return new LimitedCollector(obstacle);
}

/**
 * Why the full scan cannot be used here, or null. Each thing it needs is tried:
 * who may do it depends on more than the user ID.
 */
private string fullScanObstacle(out CgroupMount cgroup, out bool counted)
{
    enum hidden = "physical page numbers are hidden on this system";
    // The frame number of a page of its own, which has to be visible.
    auto memory = mmap(null, pageBytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS,
        -1, 0);
    errnoEnforce(memory != MAP_FAILED, "Cannot allocate memory");
    scope(exit) munmap(memory, pageBytes);
    *cast(ubyte*) memory = 1;
    ulong word;
    int openError;
    if (!readWord("/proc/self/pagemap", cast(ulong) memory / pageBytes, word, openError))
        return "/proc/self/pagemap cannot be read";
    auto entry = decodePagemap(word);
    if (entry.kind != EntryKind.present || !entry.pfn)
        return hidden;
    if (auto obstacle = pageFilesObstacle("/proc", entry.pfn))
        return obstacle;

    FileRead mounts;
    mounts.readAt(AT_FDCWD, "/proc/self/mountinfo");
    enforceOwnResources(mounts.error, "/proc/self/mountinfo");
    if (mounts.error)
        return "/proc/self/mountinfo cannot be read";
    cgroup = parseCgroupMount(mounts.text);
    return cgroup.path.length ? cgroupObstacle(cgroup.path, counted) : null;
}

/// What of the cgroup tree at `tree` cannot be read, or null: the counters of
/// its root, or the list of its services. A tree without counters is no
/// obstacle: services are not told apart there.
package string cgroupObstacle(string tree, out bool counted)
{
    auto path = tree ~ "/memory.stat";
    FileRead stat;
    stat.readAt(AT_FDCWD, path.toStringz);
    enforceOwnResources(stat.error, path);
    if (stat.error)
        return stat.error == ENOENT ? null : path ~ " cannot be read";
    counted = true;
    DirectoryRead root;
    auto job = root.job(tree.toStringz);
    job.run(job.data);
    enforceOwnResources(root.error, tree);
    // The full scan reports a root or counters that disappear after this decision.
    return root.error && root.error != ENOENT ? tree ~ " cannot be read" : null;
}

/// Which of the page files of `proc` cannot be read at frame `pfn`, or null.
package string pageFilesObstacle(string proc, ulong pfn)
{
    foreach (name; ["kpageflags", "kpagecount", "kpagecgroup"])
    {
        auto path = proc ~ "/" ~ name;
        ulong value;
        int openError;
        // Only a kernel without the memory controller has no kpagecgroup.
        if (!readWord(path, pfn, value, openError)
            && !(name == "kpagecgroup" && openError == ENOENT))
            return path ~ " cannot be read";
    }
    return null;
}

/**
 * Why the limited view identifies no service, or null. `mountsError` is that of
 * reading the mount information, which `mount` and `groups` come from.
 */
package string limitedServiceLimitation(int mountsError, const CgroupMount mount,
    const Cgroup[] groups)
{
    if (mountsError)
        return "Could not read the mount information. Services cannot be identified.";
    if (mount.path.length)
    {
        if (groups.any!(group => group.memoryState == CounterState.read))
            return null;
        if (groups.any!(group => group.memoryState == CounterState.unreadable))
            return "No cgroup v2 memory counters could be read. Services cannot be identified.";
    }
    return servicesNotIdentified(servicesUnknownReason(mount, false));
}

/// `openError` is the errno of a file that did not open, or 0.
private bool readWord(string path, ulong index, out ulong word, out int openError)
{
    auto file = openRetrying(AT_FDCWD, path.toStringz, O_RDONLY | O_CLOEXEC);
    if (file < 0)
    {
        openError = errno;
        enforceOwnResources(openError, path);
        return false;
    }
    scope(exit) close(file);
    ptrdiff_t count;
    do count = pread(file, &word, word.sizeof, index * word.sizeof);
    while (count < 0 && errno == EINTR);
    if (count < 0)
        enforceOwnResources(errno, path);
    return count == word.sizeof;
}

private struct ProcessFiles
{
    const(char)* path;
    /// Whether the cgroup of the process is read.
    bool membership;
    size_t programLimit;
    int error;
    ProcessMetadata metadata;
    FileRead rollup;

    WorkerJob job(const(char)* path)
    {
        this.path = path;
        return WorkerJob(&run, &this);
    }

    private static void run(void* data) @nogc nothrow
    {
        auto files = cast(ProcessFiles*) data;
        auto fd = openRetrying(AT_FDCWD, files.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0)
        {
            files.error = errno;
            return;
        }
        scope(exit) close(fd);
        files.rollup.readAt(fd, "smaps_rollup");
        if (!files.rollup.processError || vanished(files.rollup.error))
            files.metadata.readStat(fd);
        if (files.rollup.processError)
            return;
        files.metadata.readRest(fd, files.membership, files.programLimit);
    }

    void enforceOwnResources(lazy string directory) const
    {
        .enforceOwnResources(error, directory);
        .enforceOwnResources(rollup.processError, directory ~ "/smaps_rollup");
        metadata.enforceOwnResources(directory);
    }

    bool disappeared() const
    {
        if (vanished(error) || rollup.error == ENOENT || metadata.disappeared)
            return true;
        if (rollup.error != ESRCH || metadata.stat.error)
            return false;
        auto state = metadata.statFields()[0];
        return state == "Z" || state == "X";
    }

    ProcessReading parse(ulong pid)
    {
        auto memory = rollup.error ? null : parseSmapsRollup(rollup.text);
        ulong startTicks;
        auto process = metadata.parse(startTicks);
        if (memory !is null)
        {
            process.rssBytes = memory["Rss"];
            process.swapRefBytes = memory["Swap"];
        }
        return ProcessReading(pid, process, memory, startTicks);
    }

    bool unreadable() const
    {
        return error || rollup.processError || metadata.unreadable;
    }
}

private final class LimitedCollector : ThreadCollector
{
    private CounterSnapshot snapshot;

    version (unittest)
        private void delegate(ref ulong[]) afterListing;

    this(string obstacle)
    {
        super(["Prepare", "Processes", "System and services", "Arrange"],
            [WorkEstimate(1, 1), WorkEstimate(100, 1), WorkEstimate(100, 1),
             WorkEstimate(1, 10)]);
        snapshot.root = geteuid() == 0;
        snapshot.obstacle = obstacle;
        // Before start, so that the first frame has it. The result carries it
        // as its headline, not among its limitations.
        addLimitation(limitedHeadline(snapshot.root, obstacle));
    }

    protected override ScanResult collect()
    {
        beginPhase();
        DirectoryRead proc;
        FileRead mounts;
        runJobs([proc.job("/proc"), mounts.job("/proc/self/mountinfo")]);
        enforce(!proc.error, format("Cannot read /proc: error %s", proc.error));
        enforceOwnResources(mounts.error, "/proc/self/mountinfo");
        CgroupMount cgroup;
        if (!mounts.error)
            cgroup = parseCgroupMount(mounts.text);
        auto pids = parseProcessIds(proc.names);
        endPhase();

        beginPhase();
        version (unittest)
            if (afterListing)
                afterListing(pids);
        // Without a mount, there is nothing to find a cgroup in.
        readProcesses(pids, cgroup.path.length != 0);
        endPhase(format("%s processes read", snapshot.processes.length));

        beginPhase();
        readSystem(mounts.error, cgroup);
        endPhase(snapshot.serviceLimitation.length ? ""
            : format("%s services read", snapshot.groups.length));

        beginPhase();
        auto result = buildLimitedModel(snapshot);
        foreach (message; result.limitations[snapshot.limitations.length .. $])
            addLimitation(message);
        snapshot = CounterSnapshot.init;
        endPhase();
        return result;
    }

    private void limit(string message)
    {
        snapshot.limitations ~= message;
        addLimitation(message);
    }

    private void readProcesses(ulong[] pids, bool membership)
    {
        auto self = procSelf();
        enum batchSize = 32;
        ulong missing, denied, omittedPrograms;
        auto programLimit = programReadLimit(pids.length);
        ProcessReadGaps unavailable;
        updateWork(0, pids.length, format("0 of %s", pids.length));
        void readBatch(const ulong[] batch)
        {
            ProcessFiles[batchSize] files;
            WorkerJob[] jobs;
            foreach (i, pid; batch)
            {
                files[i].membership = membership;
                files[i].programLimit = programLimit;
                jobs ~= files[i].job(format("/proc/%s", pid).toStringz);
            }
            runJobs(jobs);
            foreach (i, pid; batch)
            {
                auto request = &files[i];
                if (request.error == ENOMEM)
                {
                    unavailable.add("directory", ENOMEM);
                    continue;
                }
                request.enforceOwnResources(format("/proc/%s", pid));
                if (request.disappeared)
                    ++missing;
                else if (request.unreadable)
                    ++denied;
                else
                {
                    if (auto error = request.rollup.unavailableProcessRecord)
                        unavailable.add("smaps_rollup", error);
                    request.metadata.recordUnavailable(unavailable);
                    omittedPrograms += request.metadata.cmdline.argumentTooLong;
                    snapshot.processes ~= request.parse(pid);
                }
            }
        }

        // Reading ourselves last includes memory already touched by this phase.
        auto count = pids.length;
        import std.algorithm : remove;
        auto selfIndex = pids.length;
        foreach (i, pid; pids)
            if (pid == self)
            {
                selfIndex = i;
                break;
            }
        auto hasSelf = selfIndex != pids.length;
        if (hasSelf)
            pids = pids.remove(selfIndex);
        for (size_t i; i < pids.length;)
        {
            auto batch = pids[i .. min(i + batchSize, pids.length)];
            readBatch(batch);
            i += batch.length;
            updateWork(batch.length, count - i, format("%s of %s", i, count));
        }
        if (hasSelf)
            readBatch([self]);
        if (missing)
            snapshot.gaps ~= Gap("Processes that disappeared during the scan", missing);
        if (denied)
            snapshot.gaps ~= Gap("Processes whose memory or metadata could not be read", denied);
        if (omittedPrograms)
            snapshot.gaps ~= Gap(longProgramNames, omittedPrograms);
        auto readGaps = unavailable.entries;
        snapshot.gaps ~= readGaps;
        if (denied || readGaps.length)
            limit("Some processes could not be read. Their memory remains under <unknown>.");
    }

    private void readSystem(int mountsError, CgroupMount mount)
    {
        FileRead meminfo, zoneinfo, slabinfo, vmallocinfo, swaps;
        runJobs([meminfo.job("/proc/meminfo"), zoneinfo.job("/proc/zoneinfo"),
            slabinfo.job("/proc/slabinfo"), vmallocinfo.job("/proc/vmallocinfo"),
            swaps.job("/proc/swaps")]);
        enforce(!meminfo.error, format("Cannot read /proc/meminfo: error %s", meminfo.error));
        enforceOwnResources(zoneinfo.error, "/proc/zoneinfo");
        enforceOwnResources(slabinfo.error, "/proc/slabinfo");
        enforceOwnResources(vmallocinfo.error, "/proc/vmallocinfo");
        enforceOwnResources(swaps.error, "/proc/swaps");
        snapshot.capturedAt = Clock.currTime(UTC()).toISOExtString();
        snapshot.memory = parseMeminfo(meminfo.text);
        if (zoneinfo.error)
        {
            limit("Could not read /proc/zoneinfo. Boot reservations and per-CPU free pages are unavailable.");
            snapshot.zones.present = snapshot.memory["MemTotal"];
        }
        else
            snapshot.zones = parseZoneinfo(zoneinfo.text);
        if (slabinfo.error)
            limit("Could not read /proc/slabinfo. Object caches are shown as a total.");
        else
            snapshot.slabs = parseSlabinfo(slabinfo.text);
        if (vmallocinfo.error)
            limit("Could not read /proc/vmallocinfo. Vmalloc areas are shown as a total.");
        else
            snapshot.vmalloc = parseVmallocinfo(vmallocinfo.text);
        if (swaps.error)
            limit("Could not read /proc/swaps.");
        else
            parseSwaps(swaps.text);

        updateWork(1, 1, "");
        CgroupReading reading;
        if (mount.path.length)
            reading = readGroups(mount);
        snapshot.serviceLimitation = limitedServiceLimitation(mountsError, mount, reading.groups);
        if (snapshot.serviceLimitation is null && reading.unreadable)
            limit("Some cgroup memory counters could not be read. Unidentified service charges remain under <unknown>.");
    }

    private CgroupReading readGroups(CgroupMount mount)
    {
        snapshot.mountRoot = mount.root;
        updateWork(0, 1, "");
        auto reading = readCgroups(mount, &runJobs, (batch, scanned, pending) {
            updateWork(batch, pending, format("%s services", scanned));
        });
        snapshot.groups = reading.groups;
        return reading;
    }
}

unittest // The real reader counts both unreaped and reaped children as exited.
{
    import core.sys.posix.poll : POLLIN, pollfd;
    import core.sys.posix.signal : kill, siginfo_t, SIGKILL;
    import core.sys.posix.sys.wait : waitid, waitpid, idtype_t, WEXITED, WNOWAIT;
    import core.sys.posix.unistd : fork, pause;
    import std.algorithm : canFind;

    foreach (reapBeforeRead; [false, true])
    {
        auto pid = fork();
        assert(pid >= 0);
        if (pid == 0)
            for (;;)
                pause();

        bool reaped;
        scope(exit)
            if (!reaped)
            {
                kill(pid, SIGKILL);
                assert(waitpid(pid, null, 0) == pid);
            }
        auto collector = new LimitedCollector("");
        collector.afterListing = (ref ulong[] pids) {
            assert(pids.canFind(cast(ulong) pid));
            pids = [cast(ulong) pid];
            assert(kill(pid, SIGKILL) == 0);
            if (reapBeforeRead)
            {
                assert(waitpid(pid, null, 0) == pid);
                reaped = true;
            }
            else
            {
                siginfo_t info;
                assert(waitid(idtype_t.P_PID, pid, &info, WEXITED | WNOWAIT) == 0);
                assert(info.si_pid == pid);
            }
        };
        collector.start();
        pollfd ready = { fd: collector.descriptor(), events: POLLIN };
        while (collector.progress().state == ScanState.running)
        {
            assert(pollTest(ready, 15000) == 1);
            drainProgress(ready.fd);
        }
        auto result = collector.takeResult();
        assert(result.gaps == [Gap("Processes that disappeared during the scan", 1)]);
        assert(cast(ulong) pid !in result.model.processes);
    }
}

unittest // The view is stated to be limited during the scan, and once in its result.
{
    import core.sys.posix.poll : POLLIN, pollfd;
    import std.algorithm : canFind, count;

    auto collector = new LimitedCollector("");
    auto beforeStart = collector.progress().limitations;
    immutable(string)[] whileScanning;
    collector.afterListing = (ref ulong[]) {
        whileScanning = collector.progress().limitations;
    };
    collector.start();
    pollfd ready = { fd: collector.descriptor(), events: POLLIN };
    while (collector.progress().state == ScanState.running)
    {
        assert(pollTest(ready, 15000) == 1);
        drainProgress(ready.fd);
    }
    auto result = collector.takeResult();
    assert(beforeStart.count(result.headline) == 1);
    assert(whileScanning.count(result.headline) == 1);
    assert(!result.limitations.canFind(result.headline));
    assert(result.model.provenance.count(result.headline) == 1);
}

unittest // Permission errors and live tasks without an address space are unreadable.
{
    import core.stdc.errno : EACCES, EPERM;

    ProcessFiles files;
    foreach (status; [EACCES, EPERM])
    {
        files.rollup.error = status;
        assert(files.unreadable && !files.disappeared);
    }
    files.rollup.error = ESRCH;
    import core.sys.posix.fcntl : AT_FDCWD;
    files.metadata.stat.readAt(AT_FDCWD, "/proc/self/stat");
    assert(files.metadata.stat.error == 0);
    assert(files.unreadable && !files.disappeared);
}
