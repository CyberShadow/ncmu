module scripted_collector;

import core.atomic : atomicLoad, atomicStore;
import core.exception : AssertError, onOutOfMemoryError;
import core.gc.gcinterface : GC, BlkInfo, RangeIterator, RootIterator;
import core.memory : Memory = GC;
import core.stdc.config : c_long;
import core.stdc.errno : EINTR, errno;
import core.stdc.errno : EAGAIN;
import core.stdc.stdio : fclose, fopen, fscanf;
import core.stdc.stdlib : atoi, getenv;
import core.sys.linux.dlfcn : dlsym, RTLD_NEXT;
import core.sys.posix.dirent : closedir, opendir, readdir;
import core.sys.posix.pthread : pthread_attr_t, pthread_self, pthread_t;
import core.sys.posix.poll : nfds_t, POLLIN, poll, pollfd;
import core.sys.posix.signal : kill, raise, SIGTERM;
import core.sys.posix.time : clock_gettime, CLOCK_MONOTONIC, clockid_t, timespec;
import core.sys.posix.sys.types : ssize_t;
import core.sys.posix.unistd : close, getpid, isatty, pipe, read, write, STDERR_FILENO,
    STDOUT_FILENO, _SC_NPROCESSORS_ONLN;
import deimos.ncurses : KEY_NPAGE, KEY_PPAGE, WINDOW;
import ncmu.collect.collector;
import ncmu.collect.native : nativeCollector;
import ncmu.command : prepareStandardDescriptors, runCommand;
import ncmu.model.engine : Engine;
import ncmu.model.json : parseModel;
import ncmu.model.model : Model;
import std.conv : to;
import std.exception : assertThrown, errnoEnforce;
import std.json : JSONValue, parseJSON;
import std.file : readText;
import std.format : format;
import std.process : environment;

private alias ThreadStart = extern (C) void* function(void*);
private alias CreateThread = extern (C) int function(pthread_t*, const(pthread_attr_t)*,
    ThreadStart, void*) nothrow @nogc;

// Stands in for a thread limit: while the file named by NCMU_TEST_THREAD_LIMIT
// exists, a process with that many threads cannot create another.
pragma(mangle, "pthread_create")
extern (C) int limitedThreadCreate(pthread_t* thread, const(pthread_attr_t)* attributes,
    ThreadStart run, void* argument) nothrow @nogc
{
    if (auto path = getenv("NCMU_TEST_THREAD_LIMIT"))
        if (auto file = fopen(path, "r"))
        {
            scope(exit) fclose(file);
            int limit;
            assert(fscanf(file, "%d", &limit) == 1);
            auto tasks = opendir("/proc/self/task");
            assert(tasks !is null);
            scope(exit) closedir(tasks);
            int threads;
            while (auto entry = readdir(tasks))
                threads += entry.d_name[0] != '.';
            if (threads >= limit)
                return EAGAIN;
        }
    auto create = cast(CreateThread) dlsym(RTLD_NEXT, "pthread_create");
    return create(thread, attributes, run, argument);
}

private alias SetCbreak = extern (C) int function() nothrow @nogc;

// Inject a signal or failure after newterm, while setting up program mode.
pragma(mangle, "cbreak")
extern (C) int setupCbreak() nothrow @nogc
{
    if (auto number = getenv("NCMU_TEST_SETUP_SIGNAL"))
        kill(getpid(), atoi(number));
    if (getenv("NCMU_TEST_SETUP_FAILURE"))
        return -1;
    auto cbreak = cast(SetCbreak) dlsym(RTLD_NEXT, "cbreak");
    return cbreak();
}

private alias EndWindow = extern (C) int function() nothrow @nogc;
private alias Raise = extern (C) int function(int) nothrow @nogc;
private alias FlowControl = extern (C) int function(int, int) nothrow @nogc;
private __gshared int endwinOutput = -1;

/// Send the process NCMU_TEST_SIGNAL once, at the first call named by NCMU_TEST_SIGNAL_AT.
private void signalAt(const(char)* call) nothrow @nogc
{
    import core.stdc.string : strcmp;

    __gshared bool sent;
    auto wanted = getenv("NCMU_TEST_SIGNAL_AT");
    if (sent || wanted is null || strcmp(wanted, call) != 0)
        return;
    sent = true;
    kill(getpid(), atoi(getenv("NCMU_TEST_SIGNAL")));
}

pragma(mangle, "endwin")
extern (C) int repeatedEndwin() nothrow @nogc
{
    signalAt("endwin");
    auto result = (cast(EndWindow) dlsym(RTLD_NEXT, "endwin"))();
    if (getenv("NCMU_TEST_LOSE_WINDOW_SIZE"))
    {
        import core.sys.posix.fcntl : open, O_WRONLY;
        import core.sys.posix.unistd : dup2;

        // The termination handler's tcflow gives us the screen descriptor.
        // Leave stderr attached so a diagnostic after endwin is observable.
        assert(endwinOutput >= 0);
        auto nullOutput = open("/dev/null", O_WRONLY);
        assert(nullOutput >= 0 && dup2(nullOutput, endwinOutput) == endwinOutput);
        close(nullOutput);
    }
    return result;
}

pragma(mangle, "raise")
extern (C) int repeatedRaise(int sig) nothrow @nogc
{
    import core.sys.posix.signal : SIGTSTP;
    if (sig == SIGTSTP)
        signalAt("raise");
    return (cast(Raise) dlsym(RTLD_NEXT, "raise"))(sig);
}

pragma(mangle, "tcflow")
extern (C) int repeatedFlow(int fd, int action) nothrow @nogc
{
    import core.sys.posix.termios : TCOON;
    auto result = (cast(FlowControl) dlsym(RTLD_NEXT, "tcflow"))(fd, action);
    if (action == TCOON && result == 0)
    {
        endwinOutput = fd;
        signalAt("tcflow");
    }
    return result;
}

private alias SystemLimit = extern (C) c_long function(int) nothrow @nogc;

// The collector starts one worker on a small machine: stand in for one with as
// many processors as NCMU_TEST_PROCESSORS says.
pragma(mangle, "sysconf")
extern (C) c_long scriptedSysconf(int name) nothrow @nogc
{
    if (name == _SC_NPROCESSORS_ONLN)
        if (auto count = getenv("NCMU_TEST_PROCESSORS"))
            return atoi(count);
    auto original = cast(SystemLimit) dlsym(RTLD_NEXT, "sysconf");
    return original(name);
}

private enum Oom { off, worker, result, foreground, coordinator, eager }

private shared bool allocationFailure;
private __gshared int oomReport;
private int idleDescriptor = -1; // set only on the foreground thread

private void armAllocationFailure() @nogc nothrow
{
    atomicStore(allocationFailure, true);
    enum marker = "OOM armed\n";
    assert(write(oomReport, marker.ptr, marker.length) == marker.length);
}

private alias Poll = extern (C) int function(pollfd*, nfds_t, int) @nogc nothrow;

// The command driver releases the failing batch only after initial rendering
// or save progress is quiescent and the foreground is about to wait for work.
pragma(mangle, "poll")
extern (C) int scriptedPoll(pollfd* fds, nfds_t count, int timeout) @nogc nothrow
{
    if (idleDescriptor >= 0)
        foreach (fd; fds[0 .. count])
            if (fd.fd == idleDescriptor)
            {
                idleDescriptor = -1;
                enum marker = "Foreground waiting\n";
                assert(write(oomReport, marker.ptr, marker.length) == marker.length);
                break;
            }
    auto original = cast(Poll) dlsym(RTLD_NEXT, "poll");
    auto result = original(fds, count, timeout);
    if (result > 0 && count == 1 && (fds[0].revents & POLLIN) && isatty(fds[0].fd))
        polledTerminal = fds[0].fd;
    else
        polledTerminal = -1;
    return result;
}

private int polledTerminal = -1;
private bool flushedTerminal;
private int skippedFlushes;

pragma(mangle, "read")
extern (C) ssize_t scriptedRead(int fd, void* buffer, size_t count) @nogc nothrow
{
    import core.sys.posix.termios : tcflush, TCIFLUSH;
    import core.sys.posix.unistd : access, F_OK;

    alias Read = extern (C) ssize_t function(int, void*, size_t) @nogc nothrow;
    auto original = cast(Read) dlsym(RTLD_NEXT, "read");
    if (fd == polledTerminal && count == 1 && !flushedTerminal)
    {
        polledTerminal = -1;
        if (auto gate = getenv("NCMU_TEST_FLUSH_GATE"))
            if (access(gate, F_OK) == 0)
            {
                auto skip = getenv("NCMU_TEST_FLUSH_SKIP");
                if (skip !is null && skippedFlushes < atoi(skip))
                    ++skippedFlushes;
                else
                {
                    flushedTerminal = true;
                    assert(tcflush(fd, TCIFLUSH) == 0);
                    assert(raise(atoi(getenv("NCMU_TEST_FLUSH_AFTER_POLL"))) == 0);
                    enum marker = "Input flushed after poll\n";
                    auto report = atoi(getenv("NCMU_TEST_REPORT"));
                    assert(write(report, marker.ptr, marker.length) == marker.length);
                }
            }
    }
    return original(fd, buffer, count);
}

private extern (C) GC gc_getProxy() nothrow @nogc;
private extern (C) void gc_setProxy(GC proxy);

/// Keep druntime's GC in use until the trigger, then fail allocations through
/// the same OutOfMemoryError entry point as the real GC.
private final class FailingGC : GC
{
    private GC original;
    private bool installed;

    void install()
    {
        original = gc_getProxy();
        gc_setProxy(this);
        installed = true;
    }

    private static void check() nothrow @nogc
    {
        if (atomicLoad(allocationFailure))
            onOutOfMemoryError();
    }

    override void* malloc(size_t size, uint bits, const TypeInfo ti) nothrow
    {
        check();
        return original.malloc(size, bits, ti);
    }

    override BlkInfo qalloc(size_t size, uint bits, const scope TypeInfo ti) nothrow
    {
        check();
        return original.qalloc(size, bits, ti);
    }

    override void* calloc(size_t size, uint bits, const TypeInfo ti) nothrow
    {
        check();
        return original.calloc(size, bits, ti);
    }

    override void* realloc(void* p, size_t size, uint bits, const TypeInfo ti) nothrow
    {
        check();
        return original.realloc(p, size, bits, ti);
    }

    // Capacity changes may decline normally. They must not grow anything
    // while armed, even if the original GC could grow it in place.
    override size_t extend(void* p, size_t minsize, size_t maxsize, const TypeInfo ti) nothrow
    {
        return atomicLoad(allocationFailure) ? 0 : original.extend(p, minsize, maxsize, ti);
    }
    override size_t reserve(size_t size) nothrow
    {
        return atomicLoad(allocationFailure) ? 0 : original.reserve(size);
    }
    override bool expandArrayUsed(void[] slice, size_t used, bool atomic) @safe nothrow
    {
        return !atomicLoad(allocationFailure) && original.expandArrayUsed(slice, used, atomic);
    }
    override size_t reserveArrayCapacity(void[] slice, size_t request, bool atomic) @safe nothrow
    {
        return atomicLoad(allocationFailure) ? 0 : original.reserveArrayCapacity(slice, request, atomic);
    }

    override void enable() { original.enable(); }
    override void disable() { original.disable(); }
    override void collect() nothrow { original.collect(); }
    override void minimize() nothrow { original.minimize(); }
    override uint getAttr(void* p) nothrow { return original.getAttr(p); }
    override uint setAttr(void* p, uint mask) nothrow { return original.setAttr(p, mask); }
    override uint clrAttr(void* p, uint mask) nothrow { return original.clrAttr(p, mask); }
    override void free(void* p) nothrow @nogc { original.free(p); }
    override void* addrOf(void* p) nothrow @nogc { return original.addrOf(p); }
    override size_t sizeOf(void* p) nothrow @nogc { return original.sizeOf(p); }
    override BlkInfo query(void* p) nothrow { return original.query(p); }
    override Memory.Stats stats() @safe nothrow @nogc { return original.stats(); }
    override Memory.ProfileStats profileStats() @safe nothrow @nogc { return original.profileStats(); }
    // setProxy copies the original GC's roots and ranges. They are already
    // registered there, and re-entering that GC during iteration can lock it.
    override void addRoot(void* p) nothrow @nogc
    {
        if (installed)
            original.addRoot(p);
    }
    override void removeRoot(void* p) nothrow @nogc { original.removeRoot(p); }
    override @property RootIterator rootIter() @nogc { return original.rootIter; }
    override void addRange(void* p, size_t size, const TypeInfo ti) nothrow @nogc
    {
        if (installed)
            original.addRange(p, size, ti);
    }
    override void removeRange(void* p) nothrow @nogc { original.removeRange(p); }
    override @property RangeIterator rangeIter() @nogc { return original.rangeIter; }
    override void runFinalizers(const scope void[] segment) nothrow { original.runFinalizers(segment); }
    override bool inFinalizer() @safe nothrow @nogc { return original.inFinalizer(); }
    override ulong allocatedInCurrentThread() nothrow { return original.allocatedInCurrentThread(); }
    override void[] getArrayUsed(void* p, bool atomic) nothrow { return original.getArrayUsed(p, atomic); }
    override bool shrinkArrayUsed(void[] slice, size_t used, bool atomic) nothrow
    {
        return original.shrinkArrayUsed(slice, used, atomic);
    }
}

private struct PipeRead
{
    int input, ready;
    bool sendThreadId, armOom;

    static void run(void* data) @nogc nothrow
    {
        auto job = cast(PipeRead*) data;
        ubyte byteRead;
        if (job.sendThreadId)
        {
            auto id = pthread_self();
            assert(write(job.ready, &id, id.sizeof) == id.sizeof);
        }
        else
            assert(write(job.ready, &byteRead, 1) == 1);
        if (job.armOom)
            armAllocationFailure();
        ptrdiff_t result;
        do result = read(job.input, &byteRead, 1);
        while (result < 0 && errno == EINTR);
        assert(result == 1);
    }
}

private shared int observed;

/// The worker's failed check, `value` being known only at run time.
pragma(inline, true)
private void breakCheck(bool index, size_t value) @system @nogc nothrow
{
    int[8] store;
    auto slice = store[0 .. 4];
    if (index)
        // Past the slice but inside the array: without a check it just reads.
        atomicStore(observed, slice[value]);
    else
        assert(value == 0, "the worker check is broken");
}

pragma(inline, true)
private void inlinedCheck(bool index, size_t value) @system @nogc nothrow
{
    breakCheck(index, value);
}

pragma(inline, false)
private void outlinedCheck(bool index, size_t value) @system @nogc nothrow
{
    breakCheck(index, value);
}

private struct FailingCheck
{
    bool index, inlined;
    int after = -1; // a byte to take from here first
    bool armOom;

    static void run(void* data) @nogc nothrow
    {
        auto job = cast(FailingCheck*) data;
        if (job.after >= 0)
        {
            ubyte byteRead;
            ptrdiff_t result;
            do result = read(job.after, &byteRead, 1);
            while (result < 0 && errno == EINTR);
            assert(result == 1);
        }
        if (job.armOom)
            armAllocationFailure();
        if (job.inlined)
            inlinedCheck(job.index, 5);
        else
            outlinedCheck(job.index, 5);
    }
}

/// A batch whose last job fails a check, after the other one, if asked for, is
/// in a read that never returns.
private struct FailingBatch
{
    FailingCheck check;
    PipeRead stuck;

    WorkerJob[] jobs(bool index, bool inlined, bool blocked, bool armOom = false)
    {
        check = FailingCheck(index, inlined);
        check.armOom = armOom;
        WorkerJob[] batch;
        if (blocked)
        {
            int[2] ready, input;
            errnoEnforce(pipe(ready) == 0 && pipe(input) == 0, "Cannot create pipes");
            check.after = ready[0];
            stuck = PipeRead(input[0], ready[1]);
            batch ~= WorkerJob(&PipeRead.run, &stuck);
        }
        return batch ~ WorkerJob(&FailingCheck.run, &check);
    }
}

private ubyte nextByte(int fd)
{
    ubyte value;
    ptrdiff_t result;
    do result = read(fd, &value, 1);
    while (result < 0 && errno == EINTR);
    errnoEnforce(result == 1, "Script handshake ended");
    return value;
}

private void writeMarker(int fd, string marker)
{
    errnoEnforce(write(fd, marker.ptr, marker.length) == marker.length,
        "Cannot report to the test driver");
}

private bool slowKeys;
private int firstKeyGate = -1;
private bool freezeMonotonic;
private timespec frozenMonotonic;
private bool traceInput;
private string stepClockOnKeys;
private string queuedResize;

extern (C) int __real_clock_gettime(clockid_t, timespec*) nothrow @nogc;

extern (C) int __wrap_clock_gettime(clockid_t clock, timespec* time) nothrow @nogc
{
    if (freezeMonotonic && clock == CLOCK_MONOTONIC)
    {
        *time = frozenMonotonic;
        return 0;
    }
    return __real_clock_gettime(clock, time);
}

extern (C) int __real_wgetch(WINDOW*);

extern (C) int __wrap_wgetch(WINDOW* window)
{
    import core.thread : Thread;
    import core.time : msecs;

    auto key = __real_wgetch(window);
    if (traceInput)
    {
        // Use the test driver's compact spellings for paging keys.
        auto traced = key == KEY_PPAGE ? '<' : key == KEY_NPAGE ? '>' : key;
        if (key == 'Z' && queuedResize.length)
        {
            import core.sys.posix.sys.ioctl : ioctl, TIOCSWINSZ, winsize;
            import ncmu.ui.terminal : resizeKey;
            import std.string : split;

            // Deliver the resize at a known position in the input queue.
            auto dimensions = queuedResize.split(",");
            assert(dimensions.length == 2);
            winsize size;
            size.ws_col = dimensions[0].to!ushort;
            size.ws_row = dimensions[1].to!ushort;
            assert(ioctl(STDOUT_FILENO, TIOCSWINSZ, &size) == 0);
            writeMarker(STDOUT_FILENO, format!"\x1b]2;ncmu-size:%s\x07"(queuedResize));
            key = resizeKey;
        }
        if (traced > 0 && traced < 128)
        {
            writeMarker(STDOUT_FILENO, format!"\x1b]2;ncmu-input:%02x\x07"(traced));
            // Advance the frozen clock in the read, so scheduler delays cannot
            // create a slice and the chosen keys always cross the deadline.
            import std.algorithm.searching : canFind;
            if (stepClockOnKeys.canFind(cast(char) traced))
                ++frozenMonotonic.tv_sec;
        }
    }
    if (slowKeys && (key == 'j' || key == 'k'))
    {
        writeMarker(STDOUT_FILENO, key == 'j' ? "\x1b]2;ncmu-key:j\x07" : "\x1b]2;ncmu-key:k\x07");
        if (firstKeyGate >= 0)
        {
            auto action = nextByte(firstKeyGate);
            firstKeyGate = -1;
            assert(action == 'c' || action == 't');
            if (action == 't')
                assert(raise(SIGTERM) == 0);
        }
        // Each read takes longer than the UI's 50 ms input slice, even
        // if the process gets all the CPU it needs.
        Thread.sleep(55.msecs);
    }
    return key;
}

private final class ScriptedCollector : ThreadCollector
{
    string mode;
    string fixture;
    PipeRead blocked;
    FailingBatch failing;

    this(string mode, string fixture)
    {
        super(["Scripted scan"], [WorkEstimate(10, 1)]);
        this.mode = mode;
        this.fixture = fixture;
    }

    override ScanResult collect()
    {
        beginPhase();
        updateWork(2, 20, "2 of 22");
        if (mode == "pause")
        {
            writeMarker(STDERR_FILENO, "Script ready\n");
            nextByte(0);
        }
        if (mode == "blocked" || mode == "worker-unit")
            runJobs([WorkerJob(&PipeRead.run, &blocked)]);
        if (mode == "worker-check")
            runJobs(failing.jobs(environment.get("NCMU_TEST_CHECK") == "index",
                environment.get("NCMU_TEST_CALLEE") == "inlined",
                environment.get("NCMU_TEST_BLOCKED") !is null));
        if (mode == "fail")
            throw new Exception(environment.get("NCMU_TEST_FAILURE"));
        if (mode == "error")
            throw new AssertError("the scripted scan is broken");
        updateWork(1, 0, "3 of 3");
        endPhase();
        auto result = ScanResult(parseModel(readText(fixture)));
        if (mode == "summary")
        {
            import std.array : array;
            import std.range : repeat;

            // Keep the summary writer blocked until the test acts on the pipe.
            result.limitations = [cast(string) 'x'.repeat(256 * 1024).array];
        }
        return result;
    }
}

// One marking thread less to tell apart from scan threads.
/// Collect all the time, so that collections meet every step of a scan thread's
/// start and exit.
private void collectContinuously()
{
    import core.memory : GC;
    import core.thread : Thread;
    import core.time : msecs;

    auto collecting = new Thread({
        for (;;)
        {
            GC.collect();
            Thread.sleep(1.msecs);
        }
    });
    collecting.isDaemon = true;
    collecting.start();
}

extern(C) __gshared string[] rt_options = ["gcopt=parallel:0"];

private int descriptorFrom(string variable)
{
    return environment.get(variable).to!int;
}

/// A collector whose driver sends it one JSON array per line, so that the
/// driver decides when each phase advances and how the scan ends.
private final class DrivenCollector : ThreadCollector
{
    private int control;
    private PipeRead blocked;
    private FailingBatch failing;

    private Oom oom;
    private int progressReady = -1;

    this(Oom oom = Oom.off, bool save = false)
    {
        WorkEstimate[] work;
        immutable labels = ["Processes", "System and services", "Memory pages", "Cached files",
            "Kernel objects"];
        foreach (label; labels)
            work ~= WorkEstimate(100, 1);
        super(labels, work);
        control = descriptorFrom("NCMU_TEST_CONTROL");
        blocked = PipeRead(descriptorFrom("NCMU_TEST_BLOCK"), descriptorFrom("NCMU_TEST_REPORT"));
        this.oom = oom;
        if (oom == Oom.foreground && save)
        {
            assert(isatty(STDERR_FILENO) == 1, "Save progress needs a tty");
            int[2] ready;
            errnoEnforce(pipe(ready) == 0, "Cannot create progress handshake");
            progressReady = ready[0];
            blocked.ready = ready[1];
        }
        else
            blocked.armOom = oom == Oom.foreground;
    }

    private JSONValue[] nextCommand()
    {
        // Byte by byte, so that the next collector finds its own commands.
        char[] line;
        for (ubyte value; (value = nextByte(control)) != '\n';)
            line ~= value;
        return parseJSON(line).array;
    }

    override ScanResult collect()
    {
        if (oom == Oom.eager)
            runJobs(failing.jobs(false, false, true, true));

        string[] limitations;
        for (;;)
        {
            auto command = nextCommand();
            switch (command[0].str)
            {
                case "begin":
                    beginPhase();
                    break;
                case "work":
                    updateWork(command[1].integer, command[2].integer, command[3].str);
                    break;
                case "end":
                    endPhase(command[1].str);
                    break;
                case "limit":
                    limitations ~= command[1].str;
                    addLimitation(command[1].str);
                    break;
                case "block":
                    runJobs([WorkerJob(&PipeRead.run, &blocked)]);
                    break;
                case "oom":
                    assert(oom != Oom.off);
                    if (oom == Oom.foreground)
                    {
                        if (progressReady >= 0)
                            updateWork(1, 99, "OOM update");
                        runJobs([WorkerJob(&PipeRead.run, &blocked)]);
                    }
                    else if (oom == Oom.coordinator)
                    {
                        armAllocationFailure();
                        beginPhase();
                    }
                    else
                        runJobs(failing.jobs(false, false, true, oom == Oom.worker));
                    assert(0, "The OOM batch must not return");
                case "check":
                    runJobs(failing.jobs(command[1].str == "index", false, command[2].boolean));
                    break;
                case "fail":
                    throw new Exception(command[1].str);
                case "error":
                    throw new AssertError(command[1].str);
                case "finish":
                    auto headline = command[2].str;
                    auto model = parseModel(readText(command[1].str));
                    if (environment.get("NCMU_TEST_OVERFLOW_RSS") == "1")
                        foreach (ref process; model.processes)
                            process.rssBytes = long.max;
                    if (headline.length)
                        model.provenance = [headline] ~ limitations;
                    return ScanResult(model, headline, limitations);
                default:
                    assert(0, "Unknown script command");
            }
        }
    }
}

private void testBlockedWorker()
{
    import core.memory : GC;

    int[2] ready, input;
    assert(pipe(ready) == 0);
    scope(exit) { close(ready[0]); close(ready[1]); }
    assert(pipe(input) == 0);
    scope(exit) { close(input[0]); close(input[1]); }

    auto collector = new ScriptedCollector("worker-unit", "");
    collector.blocked = PipeRead(input[0], ready[1], true);
    collector.start();

    import core.thread : Thread, ThreadID;
    ThreadID worker;
    auto bytes = (cast(ubyte*) &worker)[0 .. worker.sizeof];
    foreach (ref byteValue; bytes)
        byteValue = nextByte(ready[0]);
    assert(worker != ThreadID.init);
    foreach (thread; Thread.getAll())
        assert(thread.id != worker);

    // The test driver imposes the deadline. The input stays empty throughout
    // both operations, so joining the worker here would hang the test.
    GC.collect();
    collector.stop();
    assert(collector.progress().state == ScanState.running);
    ubyte release;
    assert(write(input[1], &release, 1) == 1);
    while (collector.progress().state == ScanState.running)
    {
        pollfd wake = { fd: collector.descriptor(), events: POLLIN };
        auto result = poll(&wake, 1, -1);
        if (result < 0 && errno == EINTR)
            continue;
        errnoEnforce(result == 1, "Cannot wait for cancelled scan");
        drainProgress(wake.fd);
    }
    assert(collector.progress().state == ScanState.failed);
    assertThrown(collector.takeResult());
}

private final class OomCollector : Collector
{
    private DrivenCollector collector;

    this(DrivenCollector collector)
    {
        this.collector = collector;
    }

    override void start(PrepareEngine prepare)
    {
        idleDescriptor = collector.descriptor();
        collector.start(prepare);
    }

    override int descriptor() { return collector.descriptor(); }

    override Progress progress()
    {
        auto snapshot = collector.progress();
        auto phase = currentPhase(snapshot.phases);
        if (collector.progressReady >= 0 && phase !is null && phase.count == "OOM update")
        {
            // Save's foreground formats this progress update after the worker
            // has committed to its blocking read.
            nextByte(collector.progressReady);
            armAllocationFailure();
        }
        return snapshot;
    }

    override ScanResult takeResult()
    {
        if (collector.oom == Oom.result)
        {
            assert(collector.progress().state == ScanState.failed);
            armAllocationFailure();
        }
        return collector.takeResult();
    }

    override void stop() { collector.stop(); }
}

private final class FailingPreparationCollector : Collector
{
    private DrivenCollector collector;

    this(DrivenCollector collector)
    {
        this.collector = collector;
    }

    private static Engine failPreparation(const Model model)
    {
        throw new Exception("the scripted engine could not be prepared");
    }

    override void start(PrepareEngine prepare)
    {
        assert(prepare !is null, "The browser must request engine preparation");
        collector.start(&failPreparation);
    }

    override int descriptor() { return collector.descriptor(); }
    override Progress progress() { return collector.progress(); }
    override ScanResult takeResult() { return collector.takeResult(); }
    override void stop() { collector.stop(); }
}

int main(string[] args)
{
    prepareStandardDescriptors();
    auto mode = environment.get("NCMU_TEST_MODE", "success");
    if (mode == "worker-unit")
    {
        testBlockedWorker();
        return 0;
    }
    if (mode == "driven")
    {
        slowKeys = environment.get("NCMU_TEST_SLOW_KEYS") == "1";
        traceInput = environment.get("NCMU_TEST_TRACE_INPUT") == "1";
        queuedResize = environment.get("NCMU_TEST_QUEUED_RESIZE", "");
        stepClockOnKeys = environment.get("NCMU_TEST_STEP_CLOCK_ON_KEYS", "");
        if (environment.get("NCMU_TEST_FIRST_KEY_GATE") == "1")
            firstKeyGate = descriptorFrom("NCMU_TEST_BLOCK");
        if (traceInput || environment.get("NCMU_TEST_FREEZE_MONOTONIC") == "1")
        {
            assert(clock_gettime(CLOCK_MONOTONIC, &frozenMonotonic) == 0);
            freezeMonotonic = true;
        }
        size_t scans;
        auto oom = environment.get("NCMU_TEST_OOM", "off").to!Oom;
        auto oomScan = environment.get("NCMU_TEST_OOM_SCAN", "1").to!size_t;
        if (oom != Oom.off)
        {
            oomReport = descriptorFrom("NCMU_TEST_REPORT");
            (new FailingGC).install();
        }
        auto failPreparation = environment.get("NCMU_TEST_FAIL_PREPARATION") !is null;
        if (environment.get("NCMU_TEST_COLLECT") !is null)
            collectContinuously();
        return runCommand(args, {
            writeMarker(descriptorFrom("NCMU_TEST_REPORT"), format!"factory %s\n"(++scans));
            auto injection = scans == oomScan ? oom : Oom.off;
            auto collector = new DrivenCollector(injection, args.length > 1 && args[1] == "-o");
            if (injection != Oom.off)
                return cast(Collector) new OomCollector(collector);
            if (scans == 2 && failPreparation)
                return cast(Collector) new FailingPreparationCollector(collector);
            return cast(Collector) collector;
        });
    }
    if (mode == "native")
        return runCommand(args, () => nativeCollector());
    return runCommand(args, {
        if (mode != "quiet" && environment.get("NCMU_TEST_SILENT") is null)
            writeMarker(STDERR_FILENO, "Script factory invoked\n");
        auto collector = new ScriptedCollector(mode, environment.get("NCMU_TEST_FIXTURE"));
        // In blocked mode the worker signals readiness on stdout. The driver
        // keeps stdin open with no data until it sends a termination signal.
        collector.blocked = PipeRead(0, 1);
        return collector;
    });
}
