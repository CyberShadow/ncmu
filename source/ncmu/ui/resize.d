module ncmu.ui.resize;

import core.stdc.errno : EINTR, errno;
import core.sys.posix.fcntl : O_CLOEXEC, O_NONBLOCK;
import core.sys.posix.poll : POLLERR, POLLHUP, POLLIN, POLLNVAL, poll, pollfd;
import core.sys.posix.signal : sigaction, sigaction_t;
import core.sys.posix.sys.types : ssize_t;
import core.sys.posix.unistd : close, read, write;
import std.exception : enforce;

extern (C) private int pipe2(int*, int);
// Linux SIGWINCH is missing from druntime’s POSIX bindings.
private enum SIGWINCH = 28;

private __gshared sigaction_t previous;
private __gshared int[2] descriptors = [-1, -1];

extern (C) private void notifyResize(int sig)
{
    auto saved = errno;
    previous.sa_handler(sig);
    // A full pipe already has a pending wakeup.
    ubyte wake;
    while (write(descriptors[1], &wake, 1) < 0 && errno == EINTR) {}
    errno = saved;
}

struct ResizeWakeup
{
    @disable this(this);
    private bool installed;

    // Install after newterm, which supplies the handler that queues KEY_RESIZE.
    void install()
    {
        import core.stdc.signal : SIG_DFL, SIG_IGN;
        import core.sys.posix.signal : SA_SIGINFO;

        assert(!installed && descriptors[0] == -1);
        enforce(sigaction(SIGWINCH, null, &previous) == 0, "Cannot read SIGWINCH handler");
        enforce(previous.sa_handler != SIG_DFL && previous.sa_handler != SIG_IGN &&
            !(previous.sa_flags & SA_SIGINFO), "Expected ncurses SIGWINCH handler");
        enforce(pipe2(descriptors.ptr, O_NONBLOCK | O_CLOEXEC) == 0,
            "Cannot create resize wakeup pipe");
        scope(failure) closePipe();
        auto action = previous;
        action.sa_handler = &notifyResize;
        enforce(sigaction(SIGWINCH, &action, null) == 0, "Cannot install resize wakeup handler");
        installed = true;
    }

    void stop()
    {
        if (!installed)
            return;
        enforce(sigaction(SIGWINCH, &previous, null) == 0, "Cannot restore SIGWINCH handler");
        closePipe();
        installed = false;
    }

    private static void closePipe()
    {
        close(descriptors[1]);
        close(descriptors[0]);
        descriptors = [-1, -1];
    }

    bool waitInput(int input, int timeout = -1)
    {
        assert(installed);
        pollfd[2] fds = [
            pollfd(input, POLLIN, 0),
            pollfd(descriptors[0], POLLIN, 0),
        ];
        int result;
        do
            result = poll(fds.ptr, fds.length, timeout);
        while (result < 0 && errno == EINTR);
        enforce(result >= 0, "poll failed");
        if (fds[0].revents & (POLLHUP | POLLERR | POLLNVAL))
            return false;
        bool resized = (fds[1].revents & POLLIN) != 0;
        if (resized)
        {
            ubyte[256] pending;
            // Each batch only needs one wakeup, even if several resizes arrived.
            ssize_t count;
            do
                count = read(descriptors[0], pending.ptr, pending.length);
            while (count == pending.length || (count < 0 && errno == EINTR));
        }
        return resized || (fds[0].revents & POLLIN) != 0;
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

unittest // A resize delivered before poll remains readable without any keyboard input.
{
    import core.stdc.signal : raise;

    sigaction_t action, original;
    action.sa_handler = &markResize;
    assert(sigaction(SIGWINCH, &action, &original) == 0);
    scope(exit) sigaction(SIGWINCH, &original, null);

    ResizeWakeup wakeup;
    wakeup.install();
    scope(exit) wakeup.stop();
    assert(!wakeup.waitInput(-1, 0));
    assert(raise(SIGWINCH) == 0);
    assert(originalNotified);
    assert(wakeup.waitInput(-1, 0));
    assert(!wakeup.waitInput(-1, 0));
}
