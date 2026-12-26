module ncmu.collect.collector;

import core.atomic : atomicLoad, atomicStore, atomicOp, cas;
import core.stdc.errno : errno, EINTR;
import core.sys.linux.sys.eventfd : eventfd, EFD_CLOEXEC;
import core.sys.linux.timerfd : timerfd_create, timerfd_settime, TFD_CLOEXEC, TFD_NONBLOCK, TFD_TIMER_ABSTIME;
import core.sys.posix.time : clock_gettime, CLOCK_MONOTONIC, itimerspec, nanosleep, timespec;
import core.sys.posix.poll : poll, pollfd, POLLIN;
import core.sys.posix.pthread : pthread_create, pthread_join, pthread_t;
import core.sys.posix.semaphore : sem_t, sem_init, sem_destroy, sem_post, sem_wait;
import core.sys.posix.signal : pthread_sigmask, sigaddset, sigemptyset, sigset_t,
    SIG_BLOCK, SIG_SETMASK, SIGINT, SIGTERM, SIGHUP, SIGTSTP, SIGTTIN, SIGTTOU;
import core.sys.posix.unistd : close, pause, read, write, sysconf, _SC_NPROCESSORS_ONLN;
import core.thread : Thread, ThreadError;
import core.time : Duration, MonoTime;
import ncmu.diagnostics : FailedCheck;
import ncmu.linux : syscall;
import ncmu.model.engine : Engine;
import ncmu.model.model : Model;
import std.algorithm : max, min;
import std.format : format;
import std.exception : enforce;

enum ScanState { idle, running, finished, failed }
enum PhaseState { pending, active, done }

struct Phase
{
    string label;
    PhaseState state;
    string count;
}

struct Progress
{
    ScanState state;
    double fraction = 0;
    immutable(Phase)[] phases;
    immutable(string)[] limitations;
}

/// The phase under way, or the last one to finish; null before the first.
const(Phase)* currentPhase(const Phase[] phases)
{
    foreach_reverse (ref phase; phases)
        if (phase.state != PhaseState.pending)
            return &phase;
    return null;
}

struct Gap
{
    string reason;
    ulong count;
}

struct PhaseSummary
{
    string label;
    Duration elapsed;
    long peakBytes;
}

struct ScanResult
{
    Model model;
    string headline;
    string[] limitations;
    Gap[] gaps;
    PhaseSummary[] phases;
    string coverage;
    Engine engine; // prepared only when requested by the caller

    /// The attribution notes shared by the save log and model provenance.
    string[] attributionNotes() const
    {
        auto notes = limitations.dup;
        foreach (gap; gaps)
            notes ~= format("%s: %s", gap.reason, gap.count);
        if (coverage.length)
            notes ~= coverage;
        return notes;
    }
}

alias PrepareEngine = Engine function(const Model);

interface Collector
{
    void start(PrepareEngine prepare = null);
    int descriptor();
    Progress progress();
    ScanResult takeResult();
    void stop();
}

alias CollectorFactory = Collector delegate();

struct WorkEstimate
{
    ulong units;
    double cost;
}

struct ScanEstimate
{
    private WorkEstimate[] work;
    private size_t phase;
    private double earned = 0;
    private double anchor = 0;

    this(const WorkEstimate[] work)
    {
        this.work = work.dup;
    }

    void advance(ulong units)
    {
        auto current = &work[phase];
        assert(units <= current.units);
        current.units -= units;
        earned += units * current.cost;
    }

    /// The work left in the current phase, or in the one `ahead` of it.
    void correct(ulong remaining, size_t ahead = 0)
    {
        anchor = fraction;
        earned = 0;
        work[phase + ahead].units = remaining;
    }

    void finishPhase()
    {
        advance(work[phase].units);
        ++phase;
    }

    double fraction() const
    {
        if (phase == work.length)
            return 1;
        double remaining = 0;
        foreach (estimate; work[phase .. $])
            remaining += estimate.units * estimate.cost;
        return earned + remaining
            ? anchor + (1 - anchor) * (earned / (earned + remaining))
            : anchor;
    }
}

sigset_t scanSignals()
{
    sigset_t signals;
    sigemptyset(&signals);
    foreach (signal; [SIGINT, SIGTERM, SIGHUP, SIGTSTP, SIGTTIN, SIGTTOU, 28 /* SIGWINCH */])
        sigaddset(&signals, signal);
    return signals;
}

struct WorkerJob
{
    alias Run = void function(void*) @nogc nothrow;
    Run run;
    void* data;
}

private void lowerPriority() @nogc nothrow
{
    import core.sys.posix.sys.resource : setpriority, PRIO_PROCESS;
    enum SYS_ioprio_set = 251; // Linux x86-64.

    setpriority(PRIO_PROCESS, 0, 19);
    enum ioProcess = 1, ioIdle = 3 << 13;
    version (X86_64) syscall(SYS_ioprio_set, ioProcess, 0, ioIdle);
}

/// The number of workers a scan uses.
size_t scanWorkers()
{
    return max(1, min(Workers.limit, sysconf(_SC_NPROCESSORS_ONLN) / 2));
}

/// Threads that run batches of jobs.
struct Workers
{
    enum limit = 4;

    private pthread_t[limit] threads;
    private size_t count;
    private sem_t ready;
    private shared size_t next;
    private shared size_t done; // jobs of the batch that a worker is through with
    private shared bool dropping; // the batch failed; its other jobs do not start
    private shared bool quitting;
    private shared bool failing; // a worker claimed `check`; no more jobs start
    private shared bool failed; // `check` is filled in
    private FailedCheck check;
    private shared bool* cancelled;
    private WorkerJob[] jobs;
    private int completion = -1;

    void start(shared bool* cancelled, size_t wanted)
    {
        check = new FailedCheck;
        startThreads(cancelled, wanted);
    }

    private void startThreads(shared bool* cancelled, size_t wanted)
    {
        assert(wanted >= 1 && wanted <= limit);
        this.cancelled = cancelled;
        completion = eventfd(0, EFD_CLOEXEC);
        enforce(completion >= 0, "Cannot create worker event descriptor");
        if (sem_init(&ready, 0, 0) != 0)
        {
            close(completion);
            throw new Exception("Cannot initialize worker semaphore");
        }
        scope(failure) finish();
        while (count < wanted)
        {
            enforce(pthread_create(&threads[count], null, &worker, &this) == 0,
                "Cannot start scan worker");
            ++count;
        }
    }

    void finish()
    {
        atomicStore(quitting, true);
        foreach (ref thread; threads[0 .. count])
            sem_post(&ready);
        foreach (thread; threads[0 .. count])
            pthread_join(thread, null);
        sem_destroy(&ready);
        close(completion);
    }

    /// Whether a check failed in a job.
    bool hasFailed() const @nogc nothrow
    {
        return atomicLoad(failed);
    }

    /// The check that failed in a job, or null.
    Error failure() @nogc nothrow
    {
        return atomicLoad(failed) ? check : null;
    }

    private static extern(C) void* worker(void* data) @nogc nothrow
    {
        auto pool = cast(Workers*) data;
        // A failed check is an Error even in nothrow code, and nothing above
        // this function on a worker's stack handles it.
        try
            pool.work();
        catch (Throwable error)
            if (cas(&pool.failing, false, true))
            {
                pool.check.copy(error);
                atomicStore(pool.failed, true);
            }
        return null;
    }

    private void work() @nogc nothrow
    {
        lowerPriority();
        while (true)
        {
            int status;
            do status = sem_wait(&ready);
            while (status < 0 && errno == EINTR);
            assert(status == 0);
            if (atomicLoad(quitting))
                return;
            auto index = atomicOp!"+="(next, 1) - 1;
            auto job = jobs[index];
            if (!atomicLoad(failing) && !atomicLoad(dropping) && !atomicLoad(*cancelled))
                job.run(job.data);
            atomicOp!"+="(done, 1);
            ulong one = 1;
            ptrdiff_t written;
            do written = write(completion, &one, one.sizeof);
            while (written < 0 && errno == EINTR);
            assert(written == one.sizeof);
        }
    }

    /**
     * Run every job of the batch. Returns or throws only once no job is
     * running or will run, unless a check failed in one: then it returns at
     * once, with `hasFailed` set and other workers possibly still using their
     * jobs, so that the caller must release nothing.
     */
    void run(WorkerJob[] batch)
    {
        jobs = batch;
        atomicStore(next, 0);
        atomicStore(done, 0);
        atomicStore(dropping, false);
        string error;
        size_t posted;
        for (; posted < batch.length; ++posted)
            if (sem_post(&ready) != 0)
            {
                error = "Cannot queue scan work";
                break;
            }
        // `done` says what is finished; the descriptor only ends the wait early.
        while (atomicLoad(done) < posted && !atomicLoad(failed))
        {
            // After an error the posted jobs still have to be waited for, in a
            // way that cannot fail.
            if (error !is null)
            {
                atomicStore(dropping, true);
                auto pause = timespec(0, 1_000_000);
                nanosleep(&pause, null);
                continue;
            }
            pollfd ready = { fd: completion, events: POLLIN };
            auto status = poll(&ready, 1, 100);
            if (status < 0 && errno != EINTR)
                error = "Cannot wait for scan workers";
            else if (status > 0)
            {
                ulong value;
                auto count = read(completion, &value, value.sizeof);
                if (count != value.sizeof && (count >= 0 || errno != EINTR))
                    error = "Cannot read worker completion";
            }
        }
        // A failed check comes first: only `hasFailed` says to release nothing.
        if (!atomicLoad(failed))
            enforce(error is null, error);
    }
}

abstract class ThreadCollector : Collector
{
    private shared bool cancelled;
    private immutable(Phase)[] phases;
    private Progress snapshot;
    private ScanEstimate estimate;
    private PhaseSummary[] summary;
    private size_t current;
    private MonoTime started;
    private long nextExpiry;
    private int wake = -1;
    private Thread coordinator;
    private Workers workers;
    private ScanResult result;
    private Throwable failure;
    private FailedCheck coordinatorCheck;

    this(const string[] labels, const WorkEstimate[] work)
    {
        assert(labels.length == work.length && labels.length);
        Phase[] pending;
        foreach (label; labels)
            pending ~= Phase(label);
        phases = cast(immutable) pending;
        snapshot.phases = phases;
        estimate = ScanEstimate(work);
        workers.check = new FailedCheck;
        coordinatorCheck = new FailedCheck;
        wake = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC | TFD_NONBLOCK);
        enforce(wake >= 0, "Cannot create scan event descriptor");
    }

    ~this()
    {
        // takeResult releases it first; this covers abandoned collectors.
        if (wake >= 0)
            close(wake);
    }

    final void start(PrepareEngine prepare = null)
    {
        assert(snapshot.state == ScanState.idle);
        scope(failure)
        {
            close(wake);
            wake = -1;
        }
        auto signals = scanSignals();
        sigset_t previous;
        enforce(pthread_sigmask(SIG_BLOCK, &signals, &previous) == 0,
            "Cannot block scan signals");
        scope(exit) pthread_sigmask(SIG_SETMASK, &previous, null);
        // Initialize the monitor on the starting thread, before it is needed
        // to publish an early failure.
        synchronized (this)
            snapshot.state = ScanState.running;
        coordinator = new Thread(() => coordinate(prepare));
        // druntime keeps a thread that failed to start: it and this collector
        // stay allocated, and returning from main would wait for it forever.
        try
            coordinator.start();
        catch (ThreadError)
            throw new Exception("Cannot start the scan thread");
    }

    final int descriptor()
    {
        return wake;
    }

    final Progress progress()
    {
        synchronized (this)
            return snapshot;
    }

    final ScanResult takeResult()
    {
        auto state = progress().state;
        assert(state == ScanState.finished || state == ScanState.failed);
        // After a failed check on a worker the coordinator never ends, and
        // nothing of the scan is released.
        if (failure !is null && failure is workers.failure)
            throw failure;
        // Publication can wake us before the coordinator has exited.
        coordinator.join();
        close(wake);
        wake = -1;
        if (failure)
            throw failure;
        auto taken = result;
        assert(taken.model !is null);
        result = ScanResult.init;
        return taken;
    }

    final void stop()
    {
        atomicStore(cancelled, true);
    }

    protected final void checkCancelled()
    {
        enforce(!cancellationRequested(), "Scan cancelled");
    }

    protected final bool cancellationRequested() @nogc nothrow
    {
        return atomicLoad(cancelled);
    }

    /// After a failed check in a job this never returns: the scan is reported
    /// as failed, and nothing that a job uses is released.
    protected final void runJobs(WorkerJob[] jobs)
    {
        checkCancelled();
        workers.run(jobs);
        if (workers.hasFailed)
            abandon();
        checkCancelled();
    }

    protected final void beginPhase()
    {
        checkCancelled();
        started = MonoTime.currTime;
        phaseState(PhaseState.active, "");
    }

    protected final void updateWork(ulong completed, ulong remaining, string count)
    {
        estimate.advance(completed);
        estimate.correct(remaining);
        phaseState(PhaseState.active, count);
    }

    /// The size of the phase `ahead` of the current one, once it is known.
    protected final void expectWork(size_t ahead, ulong units)
    {
        estimate.correct(units, ahead);
    }

    protected final void endPhase(string count = "")
    {
        import core.sys.posix.sys.resource : getrusage, rusage, RUSAGE_SELF;

        rusage usage;
        enforce(getrusage(RUSAGE_SELF, &usage) == 0, "Cannot read scan memory use");
        summary ~= PhaseSummary(phases[current].label, MonoTime.currTime - started,
            usage.ru_maxrss * 1024);
        estimate.finishPhase();
        phaseState(PhaseState.done, count);
        ++current;
    }

    /// Replace all of them, where what has been said no longer holds.
    protected final void setLimitations(const string[] messages)
    {
        synchronized (this)
            snapshot.limitations = messages.idup;
        signalChange();
    }

    protected final void addLimitation(string message)
    {
        synchronized (this)
            snapshot.limitations = snapshot.limitations ~ message;
        signalChange();
    }

    protected abstract ScanResult collect();

    private void phaseState(PhaseState state, string count)
    {
        auto next = phases.dup;
        next[current].state = state;
        next[current].count = count;
        phases = cast(immutable) next;
        synchronized (this)
        {
            snapshot.phases = phases;
            snapshot.fraction = estimate.fraction;
        }
        signalChange();
    }

    private void signalChange()
    {
        enum nanosPerSecond = 1_000_000_000L;
        enum interval = nanosPerSecond / 10;
        timespec now;
        enforce(clock_gettime(CLOCK_MONOTONIC, &now) == 0, "Cannot read the scan clock");
        auto nanos = now.tv_sec * nanosPerSecond + now.tv_nsec;
        if (nanos < nextExpiry)
            return;

        nextExpiry = max(nanos + 1, nextExpiry + interval);
        itimerspec timer;
        timer.it_value = timespec(nextExpiry / nanosPerSecond, nextExpiry % nanosPerSecond);
        enforce(timerfd_settime(wake, TFD_TIMER_ABSTIME, &timer, null) == 0,
            "Cannot schedule scan progress");
    }

    private void coordinate(PrepareEngine prepare)
    {
        lowerPriority();
        try
        {
            ScanResult collected;
            {
                workers.startThreads(&cancelled, scanWorkers());
                scope(exit) workers.finish();
                collected = collect();
            }
            checkCancelled();
            if (prepare !is null)
                collected.engine = prepare(collected.model);
            collected.phases = summary;
            result = collected;
        }
        catch (Throwable error)
            recordFailure(error);
        publish();
    }

    private void recordFailure(Throwable error) @nogc nothrow
    {
        if (auto exception = cast(Exception) error)
            failure = exception;
        else
        {
            // Druntime can keep the Error and its message in this thread's TLS.
            coordinatorCheck.copy(error);
            failure = coordinatorCheck;
        }
    }

    private void publish()
    {
        synchronized (this)
        {
            // Include signalling errors in the result. A woken reader cannot
            // read the snapshot until the final state is set and we unlock.
            try
                signalChange();
            catch (Throwable error)
                if (failure is null)
                    recordFailure(error);
            snapshot.state = failure ? ScanState.failed : ScanState.finished;
        }
    }

    /// A check failed on a worker, and others may still be running jobs, or be
    /// stuck in them. Unwinding or ending this thread would destroy what they
    /// use: it reports the failure and stays here, with all of its stack, until
    /// the process ends. That has to be through _exit, as returning from main
    /// would wait for this thread.
    private noreturn abandon() nothrow
    {
        // Nothing may get past this function, not even a failure to report:
        // without a working timer the waiter is not woken, but it finds the
        // failed state when it looks.
        failure = workers.failure;
        try
            publish();
        catch (Throwable) {}
        for (;;)
            pause();
    }
}

version (unittest)
{
    /// `poll` of one descriptor. The collector of D's memory suspends threads
    /// with a signal, which ends a poll early.
    int pollTest(ref pollfd ready, int milliseconds)
    {
        int status;
        do status = poll(&ready, 1, milliseconds);
        while (status < 0 && errno == EINTR);
        return status;
    }
}

void drainProgress(int descriptor)
{
    ulong count;
    while (read(descriptor, &count, count.sizeof) < 0 && errno == EINTR) {}
}

unittest // A preparation exception fails the scan before its result is published.
{
    import std.exception : collectExceptionMsg;

    static final class TestCollector : ThreadCollector
    {
        this()
        {
            super(["Collect"], [WorkEstimate(1, 1)]);
        }

        override ScanResult collect()
        {
            return ScanResult(new Model);
        }
    }

    static Engine failPreparation(const Model model)
    {
        assert(model !is null);
        throw new Exception("Cannot prepare the test engine");
    }

    void waitForResult(TestCollector collector)
    {
        pollfd ready = { fd: collector.descriptor(), events: POLLIN };
        assert(pollTest(ready, 5000) == 1);
    }

    auto failed = new TestCollector;
    failed.start(&failPreparation);
    waitForResult(failed);
    assert(failed.progress().state == ScanState.failed);
    assert(collectExceptionMsg(failed.takeResult()) == "Cannot prepare the test engine");
    assert(failed.result.model is null && failed.result.engine is null);

    auto collected = new TestCollector;
    collected.start();
    waitForResult(collected);
    assert(collected.progress().state == ScanState.finished);
    auto result = collected.takeResult();
    assert(result.model !is null && result.engine is null);
}

unittest // A batch that fails while jobs run is not left before they are done.
{
    import core.sys.posix.fcntl : O_RDWR, open;
    import core.sys.posix.unistd : dup2;
    import std.exception : collectExceptionMsg;

    static struct State
    {
        int completion, nothing;
        shared bool started, finished;

        static void sleep(long milliseconds) @nogc nothrow
        {
            auto pause = timespec(0, milliseconds * 1_000_000);
            nanosleep(&pause, null);
        }

        /// Once the other job runs, replace the completion descriptor by one
        /// that reads nothing.
        static void breaking(void* data) @nogc nothrow
        {
            auto state = cast(State*) data;
            while (!atomicLoad(state.started))
                sleep(1);
            dup2(state.nothing, state.completion);
        }

        static void slow(void* data) @nogc nothrow
        {
            auto state = cast(State*) data;
            atomicStore(state.started, true);
            sleep(500);
            atomicStore(state.finished, true);
        }
    }

    shared bool cancelled;
    Workers workers;
    workers.start(&cancelled, 2);
    scope(exit) workers.finish();
    State state = { completion: workers.completion, nothing: open("/dev/null", O_RDWR) };
    assert(state.nothing >= 0);
    scope(exit) close(state.nothing);
    auto batch = [WorkerJob(&State.slow, &state), WorkerJob(&State.breaking, &state)];
    assert(collectExceptionMsg(workers.run(batch)) == "Cannot read worker completion");
    assert(atomicLoad(state.finished));
}
