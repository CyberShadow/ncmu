/// Signal and descriptor wakeups for the UI's single blocking wait.
module ncmu.ui.resize;

import core.atomic : atomicLoad, atomicStore, cas;
import core.stdc.errno : EINTR, errno;
import core.sys.posix.fcntl : O_CLOEXEC, O_NONBLOCK;
import core.sys.posix.poll : POLLERR, POLLHUP, POLLIN, POLLNVAL, poll, pollfd;
import core.stdc.signal : raise, SIG_IGN;
import core.sys.posix.signal : sigaction, sigaction_t, sigaddset, sigemptyset, SA_RESTART,
    pthread_sigmask, sigset_t, SIG_BLOCK, SIG_UNBLOCK, SIGHUP, SIGINT, SIGTERM, SIGTSTP, SIGTTOU;
import core.sys.posix.sys.types : ssize_t;
import core.sys.posix.termios : tcflow, TCOOFF, TCOON;
import core.sys.posix.unistd : close, read, write;
import std.exception : enforce;

extern (C) private int pipe2(int*, int);
// Linux SIGWINCH is missing from druntime’s POSIX bindings.
enum SIGWINCH = 28;
private enum terminationSignals = [SIGINT, SIGTERM, SIGHUP];

private enum terminalSignals = terminationSignals ~ [SIGWINCH, SIGTSTP];
private __gshared int[2] descriptors = [-1, -1];
private __gshared int terminalOutput;
private shared int termination;
private shared bool resizePending, suspendPending;

private void wakeUp() @nogc nothrow
{
    // A full pipe already has a pending wakeup.
    ubyte wake;
    while (write(descriptors[1], &wake, 1) < 0 && errno == EINTR) {}
}

extern (C) private void notifyTerminal(int sig) @nogc nothrow
{
    auto saved = errno;
    if (sig == SIGWINCH)
        atomicStore(resizePending, true);
    else
        atomicStore(suspendPending, true);
    wakeUp();
    errno = saved;
}

extern (C) private void notifyTermination(int sig) @nogc nothrow
{
    auto saved = errno;
    atomicStore(termination, sig);
    // On Linux TCOON alone does not clear a stop caused by Ctrl-S.
    tcflow(terminalOutput, TCOOFF);
    tcflow(terminalOutput, TCOON);
    wakeUp();
    errno = saved;
}

struct Wake
{
    bool input, scan, hangup;
}

struct SignalWakeup
{
    @disable this(this);
    private sigaction_t[terminalSignals.length] previous;
    private size_t installed;

    // Install before newterm so ncurses never takes ownership of these signals.
    void install(int output)
    {
        assert(!installed && descriptors[0] == -1);
        terminalOutput = output;
        atomicStore(termination, 0);
        atomicStore(resizePending, false);
        atomicStore(suspendPending, false);
        enforce(pipe2(descriptors.ptr, O_NONBLOCK | O_CLOEXEC) == 0,
            "Cannot create terminal wakeup pipe");
        scope(failure) stop();
        catchSignals();
    }

    private void catchSignals()
    {
        sigaction_t terminate, notify;
        terminate.sa_handler = &notifyTermination;
        terminate.sa_flags = SA_RESTART;
        sigemptyset(&terminate.sa_mask);
        // tcflow must also resume output when the terminal group is in the background.
        sigaddset(&terminate.sa_mask, SIGTTOU);

        notify.sa_handler = &notifyTerminal;
        notify.sa_flags = SA_RESTART;
        sigemptyset(&notify.sa_mask);
        foreach (i, sig; terminalSignals)
        {
            enforce(sigaction(sig, null, &previous[i]) == 0, "Cannot read terminal signal handler");
            // ncurses also takes over an ignored SIGWINCH.
            if (sig == SIGWINCH || previous[i].sa_handler != SIG_IGN)
                enforce(sigaction(sig, i < terminationSignals.length ? &terminate : &notify,
                    null) == 0, "Cannot install terminal signal handler");
            ++installed;
        }
    }

    private void releaseSignals()
    {
        bool restored = true;
        foreach_reverse (i; 0 .. installed)
            restored &= sigaction(terminalSignals[i], &previous[i], null) == 0;
        installed = 0;
        enforce(restored, "Cannot restore terminal signal handlers");
    }

    void stop()
    {
        scope(exit) closePipe();
        releaseSignals();
    }

    static bool takeResize()
    {
        return cas(&resizePending, true, false);
    }

    static bool suspendRequested()
    {
        return atomicLoad(suspendPending);
    }

    /// Stop, and return once continued in the foreground. Call it with the
    /// terminal in shell mode: until it returns, termination signals have
    /// their original action, because there is nothing to restore.
    void suspend()
    {
        sigset_t stopSignal;
        sigemptyset(&stopSignal);
        sigaddset(&stopSignal, SIGTSTP);
        // While it is blocked, every further request joins the same stop.
        enforce(pthread_sigmask(SIG_BLOCK, &stopSignal, null) == 0, "Cannot block suspension");
        releaseSignals();
        atomicStore(suspendPending, false);
        // Leave SIGTSTP blocked on exit if termination was already recorded:
        // a pending stop must not delay the process that is about to end.
        if (terminationSignal)
            return;
        enforce(raise(SIGTSTP) == 0, "Cannot suspend");
        // The process stops here. In an orphaned group the kernel drops the stop.
        enforce(pthread_sigmask(SIG_UNBLOCK, &stopSignal, null) == 0, "Cannot suspend");
        // From here on a new request waits for the handler.
        enforce(pthread_sigmask(SIG_BLOCK, &stopSignal, null) == 0, "Cannot block suspension");
        // This changes nothing in the foreground. In the background the kernel
        // stops the process with SIGTTOU and repeats the call when continued,
        // or fails it in an orphaned group.
        enforce(tcflow(terminalOutput, TCOON) == 0, "Cannot return to the terminal");
        catchSignals();
        enforce(pthread_sigmask(SIG_UNBLOCK, &stopSignal, null) == 0, "Cannot unblock suspension");
    }

    private static void closePipe()
    {
        close(descriptors[1]);
        close(descriptors[0]);
        descriptors = [-1, -1];
    }

    /// The termination signal recorded since the handlers were installed, or 0.
    static int terminationSignal()
    {
        return atomicLoad(termination);
    }

    /// Block until terminal input, a signal or scan progress. A negative scan
    /// descriptor is not watched.
    Wake wait(int input, int scan, int timeout = -1)
    {
        assert(installed);
        pollfd[3] fds = [
            pollfd(input, POLLIN, 0),
            pollfd(descriptors[0], POLLIN, 0),
            pollfd(scan, POLLIN, 0),
        ];
        int result;
        do
            result = poll(fds.ptr, fds.length, timeout);
        while (result < 0 && errno == EINTR);
        enforce(result >= 0, "poll failed");
        if (fds[1].revents & POLLIN)
        {
            ubyte[256] pending;
            // Each batch only needs one wakeup, even if several signals arrived.
            ssize_t count;
            do
                count = read(descriptors[0], pending.ptr, pending.length);
            while (count == pending.length || (count < 0 && errno == EINTR));
        }
        return Wake((fds[0].revents & POLLIN) != 0, (fds[2].revents & POLLIN) != 0,
            (fds[0].revents & (POLLHUP | POLLERR | POLLNVAL)) != 0);
    }
}

version (unittest)
{
    private __gshared bool originalNotified;

    extern (C) private void markResize(int)
    {
        originalNotified = true;
    }
}

unittest // A signal delivered before poll is seen without any keyboard input.
{
    import core.stdc.signal : raise, SIG_DFL;

    sigaction_t action, original;
    action.sa_handler = &markResize;
    assert(sigaction(SIGWINCH, &action, &original) == 0);
    scope(exit) sigaction(SIGWINCH, &original, null);

    sigaction_t standard;
    standard.sa_handler = SIG_DFL;
    sigemptyset(&standard.sa_mask);
    sigaction_t[terminationSignals.length] originalTermination;
    foreach (i, sig; terminationSignals)
        assert(sigaction(sig, &standard, &originalTermination[i]) == 0);
    scope(exit)
        foreach (i, sig; terminationSignals)
            assert(sigaction(sig, &originalTermination[i], null) == 0);

    SignalWakeup wakeup;
    wakeup.install(-1);
    scope(exit) wakeup.stop();
    bool woken(int timeout = 0)
    {
        auto pipeReady = pollfd(descriptors[0], POLLIN, 0);
        auto ready = poll(&pipeReady, 1, timeout) == 1;
        wakeup.wait(-1, -1, 0);
        return ready;
    }

    assert(!woken);
    assert(raise(SIGWINCH) == 0);
    assert(!originalNotified);
    assert(wakeup.takeResize());
    assert(!wakeup.takeResize());
    assert(woken);
    assert(!woken);

    foreach (sig; terminationSignals)
    {
        assert(raise(sig) == 0);
        assert(wakeup.terminationSignal == sig);
        assert(woken);
    }
}
