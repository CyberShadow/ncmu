module ncmu.collect.collector_test;

version (unittest):
import core.stdc.config : c_long;
import ncmu.collect.collector;
import ncmu.linux : syscall;
import std.math : abs;
import std.random : Mt19937, uniform;

unittest // Corrections preserve earned progress and rescale subsequent work.
{
    auto estimate = ScanEstimate([WorkEstimate(8, 2), WorkEstimate(4, 1)]);
    assert(estimate.fraction == 0);
    estimate.advance(5);
    assert(estimate.fraction == 0.5);
    estimate.correct(3);
    assert(estimate.fraction == 0.5);
    estimate.correct(8);
    assert(estimate.fraction == 0.5);
    estimate.advance(5);
    assert(estimate.fraction == 0.75);
    estimate.finishPhase();
    estimate.finishPhase();
    assert(estimate.fraction == 1);
}

unittest // Seeded count corrections include zero, growth and shrinkage.
{
    auto random = Mt19937(617);
    foreach (trial; 0 .. 64)
    {
        auto estimate = ScanEstimate([WorkEstimate(100, 1.5), WorkEstimate(100, 0.25),
            WorkEstimate(100, 3)]);
        foreach (phase; 0 .. 3)
        {
            ulong remaining = 100;
            foreach (step; 0 .. 20)
            {
                auto before = estimate.fraction;
                estimate.advance(uniform!"[]"(0UL, remaining, random));
                auto earned = estimate.fraction;
                assert(earned + 1e-14 >= before && earned <= 1);
                remaining = uniform!"[]"(0UL, 250UL, random);
                estimate.correct(remaining);
                assert(abs(estimate.fraction - earned) <= 1e-14);
            }
            auto before = estimate.fraction;
            estimate.finishPhase();
            assert(estimate.fraction + 1e-14 >= before);
        }
        assert(estimate.fraction == 1);
    }
}

private final class BusyCollector : ThreadCollector
{
    shared bool sampled;

    this()
    {
        super(["Prepare", "Arrange"], [WorkEstimate(1, 1), WorkEstimate(1, 1)]);
    }

    override ScanResult collect()
    {
        import core.atomic : atomicLoad;
        import core.thread : Thread;
        import core.time : msecs;

        beginPhase();
        while (!atomicLoad(sampled))
            Thread.yield();
        endPhase();
        beginPhase();
        Thread.sleep(800.msecs);
        endPhase();
        return ScanResult.init;
    }
}

unittest // Deferred progress reaches a waiter during coordinator-only work.
{
    import core.atomic : atomicStore;
    import core.sys.posix.poll : POLLIN, pollfd;

    auto collector = new BusyCollector;
    pollfd ready = { fd: collector.descriptor(), events: POLLIN };
    assert(pollTest(ready, 0) == 0);
    collector.start();
    assert(pollTest(ready, 5000) == 1);
    drainProgress(ready.fd);
    atomicStore(collector.sampled, true);
    assert(pollTest(ready, 500) == 1);
    drainProgress(ready.fd);
    assert(collector.progress().phases[1].state == PhaseState.active);
    while (collector.progress().state == ScanState.running)
    {
        assert(pollTest(ready, 5000) == 1);
        drainProgress(ready.fd);
    }
    // Consume a possible final notification before checking that it is one-shot.
    pollTest(ready, 150);
    drainProgress(ready.fd);
    assert(pollTest(ready, 150) == 0);
}

private final class FinalPhaseCollector : ThreadCollector
{
    shared bool released;

    this()
    {
        super(["Arrange"], [WorkEstimate(1, 1)]);
    }

    override ScanResult collect()
    {
        import core.atomic : atomicLoad;
        import core.thread : Thread;
        import ncmu.model.model : Model;

        beginPhase();
        while (!atomicLoad(released))
            Thread.yield();
        endPhase();
        return ScanResult(new Model);
    }
}

unittest // Cancellation during the last coordinator phase cannot publish a model.
{
    import core.atomic : atomicStore;
    import core.sys.posix.poll : POLLIN, pollfd;
    import std.exception : collectException;

    auto collector = new FinalPhaseCollector;
    scope(exit) atomicStore(collector.released, true);
    pollfd ready = { fd: collector.descriptor(), events: POLLIN };
    collector.start();
    assert(pollTest(ready, 5000) == 1);
    drainProgress(ready.fd);
    assert(collector.progress().phases[0].state == PhaseState.active);
    collector.stop();
    assert(collector.progress().state == ScanState.running);
    atomicStore(collector.released, true);
    while (collector.progress().state == ScanState.running)
    {
        assert(pollTest(ready, 5000) == 1);
        drainProgress(ready.fd);
    }
    assert(collector.progress().state == ScanState.failed);
    auto error = collectException(collector.takeResult());
    assert(error !is null && error.msg == "Scan cancelled");
}

private __gshared int forcedProcessors;

// The pool has one worker for every two processors, up to four: let a test
// choose, whatever the machine has.
pragma(mangle, "sysconf")
private extern (C) c_long testSysconf(int name) nothrow @nogc
{
    import core.sys.linux.dlfcn : dlsym, RTLD_NEXT;
    import core.sys.posix.unistd : _SC_NPROCESSORS_ONLN;

    if (name == _SC_NPROCESSORS_ONLN && forcedProcessors)
        return forcedProcessors;
    alias SystemLimit = extern (C) c_long function(int) nothrow @nogc;
    return (cast(SystemLimit) dlsym(RTLD_NEXT, "sysconf"))(name);
}

private enum intactData = 0x1ced_c0ffee;

/// With two workers, the first job blocks one and the second fails on the
/// other, so that none of the rest has started when the check fails.
private final class FailedBatchCollector : ThreadCollector
{
    int[2] started, release;
    shared bool resumed, intact, destroyed, returned;
    shared int later, blockedThread;
    /// The descriptor that the failing job replaces by /dev/null, so that no
    /// progress can be signalled any more, or -1.
    int broken = -1, nothing;

    /// A job's data in the frame of collect().
    static struct Data
    {
        FailedBatchCollector collector;
        ulong value = intactData;

        ~this()
        {
            import core.atomic : atomicStore;

            value = 0;
            if (collector !is null)
                atomicStore(collector.destroyed, true);
        }
    }

    this()
    {
        import core.sys.posix.unistd : pipe;

        super(["Arrange"], [WorkEstimate(1, 1)]);
        assert(pipe(started) == 0 && pipe(release) == 0);
    }

    static void block(void* data) @nogc nothrow
    {
        import core.atomic : atomicStore;
        import core.sys.posix.unistd : read, write;

        enum SYS_gettid = 186; // Linux x86-64.
        auto job = cast(Data*) data;
        auto collector = job.collector;
        atomicStore(collector.blockedThread, cast(int) syscall(SYS_gettid));
        ubyte token;
        assert(write(collector.started[1], &token, 1) == 1);
        assert(read(collector.release[0], &token, 1) == 1);
        atomicStore(collector.intact, job.value == intactData);
        atomicStore(collector.resumed, true);
    }

    static void fail(void* data) @nogc nothrow
    {
        import core.sys.posix.unistd : dup2, read;

        auto collector = cast(FailedBatchCollector) data;
        ubyte token;
        assert(read(collector.started[0], &token, 1) == 1);
        if (collector.broken >= 0)
            assert(dup2(collector.nothing, collector.broken) == collector.broken);
        assert(0, "a broken job");
    }

    static void count(void* data) @nogc nothrow
    {
        import core.atomic : atomicOp;

        atomicOp!"+="((cast(FailedBatchCollector) data).later, 1);
    }

    override ScanResult collect()
    {
        import core.atomic : atomicStore;

        auto data = Data(this);
        auto jobs = [WorkerJob(&block, &data), WorkerJob(&fail, cast(void*) this)];
        foreach (i; 0 .. 16)
            jobs ~= WorkerJob(&count, cast(void*) this);
        beginPhase();
        runJobs(jobs);
        atomicStore(returned, true);
        endPhase();
        return ScanResult.init;
    }
}

private void checkFailedBatch(bool brokenTimer)
{
    import core.atomic : atomicLoad;
    import core.sys.posix.poll : POLLIN, pollfd;
    import core.sys.posix.fcntl : O_RDWR, open;
    import core.sys.posix.unistd : alarm, write;
    import core.thread : Thread;
    import core.time : msecs;
    import std.algorithm : canFind, endsWith, startsWith;
    import std.exception : collectException;
    import std.file : readText;
    import std.format : format;

    alarm(120);
    forcedProcessors = 4;
    auto collector = new FailedBatchCollector;
    pollfd ready = { fd: collector.descriptor(), events: POLLIN };
    if (brokenTimer)
    {
        collector.broken = ready.fd;
        collector.nothing = open("/dev/null", O_RDWR);
        assert(collector.nothing >= 0);
    }
    collector.start();
    while (collector.progress().state == ScanState.running)
        if (brokenTimer)
            Thread.sleep(1.msecs);
        else
        {
            assert(pollTest(ready, 30_000) == 1);
            drainProgress(ready.fd);
        }
    // Time for a coordinator that unwinds to destroy its jobs' data.
    if (brokenTimer)
        Thread.sleep(200.msecs);
    auto error = collectException!Error(collector.takeResult());
    assert(error !is null && !atomicLoad(collector.returned));
    assert(error.msg.startsWith("core.exception.AssertError@") &&
        error.msg.canFind("collector_test.d(") &&
        error.msg.endsWith("): a broken job"), error.msg);
    assert(!atomicLoad(collector.destroyed) && !atomicLoad(collector.resumed));

    ubyte token;
    assert(write(collector.release[1], &token, 1) == 1);
    // The blocked worker goes through the rest of the batch, and waits in the
    // futex call of its semaphore when nothing of it is left.
    auto call = format("/proc/self/task/%s/syscall", atomicLoad(collector.blockedThread));
    while (!atomicLoad(collector.resumed) || !readText(call).startsWith("202 "))
        Thread.sleep(1.msecs);
    assert(atomicLoad(collector.intact) && !atomicLoad(collector.destroyed));
    assert(atomicLoad(collector.later) == 0);
}

private void checkInChild(void function() check)
{
    import core.stdc.stdio : fprintf, stderr;
    import core.sys.posix.sys.wait : waitpid;
    import core.sys.posix.unistd : fork, _exit;

    auto child = fork();
    assert(child >= 0);
    if (child == 0)
    {
        try
            check();
        catch (Throwable error)
        {
            auto report = error.toString;
            fprintf(stderr, "%.*s\n", cast(int) report.length, report.ptr);
            _exit(1);
        }
        _exit(0);
    }
    int status;
    assert(waitpid(child, &status, 0) == child);
    assert(status == 0);
}

unittest // A failed job ends the batch: no more jobs start, and its data stays.
{
    // The failed scan's threads stay, and only _exit leaves them.
    checkInChild(() => checkFailedBatch(false));
}

unittest // The data stays too when the failure cannot be signalled.
{
    checkInChild(() => checkFailedBatch(true));
}

private final class InvalidCollector : ThreadCollector
{
    this(ref InvalidCollector failed)
    {
        scope(failure) failed = this;
        super(null, null);
    }

    override ScanResult collect()
    {
        assert(0);
    }
}

unittest // Finalizing a collector whose constructor failed preserves stdin.
{
    checkInChild(() {
        import core.exception : AssertError;
        import core.sys.posix.fcntl : fcntl, open, F_GETFD, O_RDONLY;
        import core.sys.posix.unistd : close, dup2, STDIN_FILENO;
        import std.exception : assertThrown;

        auto input = open("/dev/null", O_RDONLY);
        assert(input >= 0);
        if (input != STDIN_FILENO)
        {
            assert(dup2(input, STDIN_FILENO) == STDIN_FILENO);
            close(input);
        }

        InvalidCollector failed;
        assertThrown!AssertError(new InvalidCollector(failed));
        assert(failed !is null);
        destroy(failed);
        assert(fcntl(STDIN_FILENO, F_GETFD) != -1,
            "Finalizing the failed collector closed stdin");
    });
}
