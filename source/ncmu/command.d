module ncmu.command;

import core.runtime : Runtime;
import core.stdc.errno : EBADF, EINTR, errno;
import core.stdc.signal : raise, signal, SIG_DFL, SIG_IGN;
import core.sys.posix.fcntl : fcntl, open, AT_SYMLINK_NOFOLLOW, F_GETFD, O_CLOEXEC, O_CREAT,
    O_DIRECTORY, O_EXCL, O_NOFOLLOW, O_PATH, O_RDONLY, O_WRONLY;
import core.sys.posix.poll : POLLIN, poll, pollfd;
import core.sys.posix.signal : pthread_sigmask, sigaction, sigaction_t, sigaddset,
    sigemptyset, sigset_t, SIG_BLOCK, SIG_SETMASK, SIGHUP, SIGINT, SIGPIPE, SIGTERM, SIGXFSZ;
import core.sys.posix.sys.stat : fstat, stat_t, S_IRUSR, S_IWUSR;
import core.sys.posix.unistd : close, isatty, sysconf, _exit, _SC_PAGESIZE;
import ncmu.linux : fstatat, openat, unlinkat;
import ncmu.app : Outcome, browseSaved, scanAndBrowse;
import ncmu.collect.collector : CollectorFactory, PhaseState, ScanResult, ScanState, currentPhase,
    drainProgress;
import ncmu.collect.system : pageBytes;
import ncmu.diagnostics : describeError, report, reportIfPossible;
import ncmu.model.json : loadModel;
import ncmu.model.writer : writeModel;
import ncmu.ui.terminal : ColorMode;
import ncmu.view.format : humanSize;
import std.exception : enforce, errnoEnforce;
import std.format : format;
import std.stdio : File;
import std.string : lastIndexOf, toStringz;

private enum saveSignals = [SIGINT, SIGTERM, SIGHUP];
private enum writeSignals = [SIGPIPE, SIGXFSZ];
private enum F_DUPFD_CLOEXEC = 1030; // Linux, absent from the pinned druntime.

private struct OutputIdentity
{
    const(char)* name;
    int directory;
    stat_t stat;
}

private __gshared OutputIdentity armed;

private void removeOutput() @nogc nothrow
{
    if (armed.name is null)
        return;
    stat_t entry;
    // The pinned directory and inode comparison protect replacements already
    // in place. A rename can still race the comparison and unlink.
    if (fstatat(armed.directory, armed.name, &entry, AT_SYMLINK_NOFOLLOW) == 0 &&
        entry.st_dev == armed.stat.st_dev && entry.st_ino == armed.stat.st_ino)
        unlinkat(armed.directory, armed.name, 0);
}

private extern(C) void interruptSave(int sig) @nogc nothrow
{
    removeOutput();
    signal(sig, SIG_DFL);
    raise(sig);
}

private void verifyPlatform()
{
    version (X86_64)
        enforce(sysconf(_SC_PAGESIZE) == pageBytes, "Scanning requires x86-64 with 4 KiB pages");
    else
        throw new Exception("Scanning requires x86-64 with 4 KiB pages");
}

private ScanResult scan(CollectorFactory factory)
{
    auto collector = factory();
    auto fd = collector.descriptor();
    auto terminal = isatty(2) == 1;
    size_t printed;
    bool progressLine;
    scope(exit)
        if (progressLine)
            reportIfPossible("");

    collector.start();
    scope(failure) collector.stop();
    for (;;)
    {
        drainProgress(fd);
        auto snapshot = collector.progress();
        if (snapshot.state == ScanState.failed)
        {
            if (!terminal)
                while (printed < snapshot.phases.length &&
                    snapshot.phases[printed].state != PhaseState.pending)
                    reportIfPossible(snapshot.phases[printed++].label);
            return collector.takeResult();
        }
        if (terminal)
        {
            if (auto phase = currentPhase(snapshot.phases))
            {
                report(format("%3.0f%%  %s  %s", snapshot.fraction * 100, phase.label,
                    phase.count), true);
                progressLine = true;
            }
        }
        else
            while (printed < snapshot.phases.length &&
                snapshot.phases[printed].state != PhaseState.pending)
                report(snapshot.phases[printed++].label);

        if (snapshot.state == ScanState.finished)
            return collector.takeResult();

        pollfd wakeup = { fd: fd, events: POLLIN };
        int ready;
        do ready = poll(&wakeup, 1, -1);
        while (ready < 0 && errno == EINTR);
        errnoEnforce(ready >= 0, "Cannot wait for scan progress");
        enforce(wakeup.revents & POLLIN, "Scan progress descriptor closed");
    }
}

private void saveScan(string path, CollectorFactory factory)
{
    verifyPlatform();
    auto slash = path.lastIndexOf('/');
    auto parent = slash < 0 ? "." : slash == 0 ? "/" : path[0 .. slash];
    auto name = path[slash + 1 .. $].toStringz;
    auto directory = open(parent.toStringz, O_PATH | O_DIRECTORY | O_CLOEXEC);
    errnoEnforce(directory >= 0, "Cannot open output directory for " ~ path);
    scope(exit) close(directory);

    sigset_t blocked, previousMask;
    sigemptyset(&blocked);
    foreach (sig; saveSignals)
        sigaddset(&blocked, sig);
    enforce(pthread_sigmask(SIG_BLOCK, &blocked, &previousMask) == 0, "Cannot block output signals");

    sigaction_t[saveSignals.length] previousActions;
    size_t installed;
    int identityFd = -1;
    scope(exit)
    {
        pthread_sigmask(SIG_BLOCK, &blocked, null);
        removeOutput();
        armed = OutputIdentity.init;
        if (identityFd >= 0)
            close(identityFd);
        foreach (i; 0 .. installed)
            sigaction(saveSignals[i], &previousActions[i], null);
        pthread_sigmask(SIG_SETMASK, &previousMask, null);
    }

    sigaction_t action;
    action.sa_handler = &interruptSave;
    action.sa_mask = blocked;
    foreach (i, sig; saveSignals)
    {
        errnoEnforce(sigaction(sig, null, &previousActions[i]) == 0, "Cannot read output signal handler");
        ++installed;
        if (previousActions[i].sa_handler != SIG_IGN)
            errnoEnforce(sigaction(sig, &action, null) == 0, "Cannot install output signal handler");
    }

    identityFd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
        S_IRUSR | S_IWUSR);
    errnoEnforce(identityFd >= 0, "Cannot create " ~ path);
    stat_t identity;
    errnoEnforce(fstat(identityFd, &identity) == 0, "Cannot identify " ~ path);
    assert(armed.name is null);
    armed = OutputIdentity(name, directory, identity);
    enforce(pthread_sigmask(SIG_SETMASK, &previousMask, null) == 0, "Cannot restore output signals");

    auto result = scan(factory);
    File file;
    {
        // Keep the inode pinned even if the writer closes its descriptor on error.
        auto writerFd = fcntl(identityFd, F_DUPFD_CLOEXEC, 0);
        errnoEnforce(writerFd >= 0, "Cannot duplicate output descriptor");
        scope(failure) close(writerFd);
        file.fdopen(writerFd, "wb");
    }
    writeModel(result.model, file);
    armed.name = null;

    foreach (phase; result.phases)
        report(format("%s: %.3f s, peak memory so far %s", phase.label,
            phase.elapsed.total!"usecs" / 1000_000.0, humanSize(phase.peakBytes)));
    if (result.headline.length)
        report(result.headline);
    foreach (message; result.attributionNotes())
        report(message);
}

void prepareStandardDescriptors()
{
    foreach (fd; 0 .. 3)
    {
        if (fcntl(fd, F_GETFD) >= 0)
            continue;
        errnoEnforce(errno == EBADF, "Cannot inspect standard descriptor");
        auto replacement = open("/dev/null", fd == 0 ? O_RDONLY : O_WRONLY);
        errnoEnforce(replacement >= 0, "Cannot open /dev/null");
        assert(replacement == fd);
    }
}

/// End the process without joining a scan that may be stuck in a kernel read.
private noreturn leave(Outcome outcome) @nogc nothrow
{
    if (outcome.error.length)
        reportIfPossible(outcome.error, "ncmu: ");
    if (outcome.signal)
    {
        signal(outcome.signal, SIG_DFL);
        raise(outcome.signal);
    }
    _exit(outcome.status);
    assert(0);
}

int runCommand(string[] args, CollectorFactory factory)
{
    // Exception backtraces are unused and their creation can fail during
    // a throw, before control reaches the handler.
    Runtime.traceHandler(null);
    // A write to a pipe without a reader or past the file size limit has to
    // fail, not end the process.
    sigaction_t ignored;
    ignored.sa_handler = SIG_IGN;
    sigemptyset(&ignored.sa_mask);
    sigaction_t[writeSignals.length] previousWriteActions;
    foreach (i, sig; writeSignals)
        errnoEnforce(sigaction(sig, &ignored, &previousWriteActions[i]) == 0,
            "Cannot ignore write signals");
    scope(exit)
        foreach (i, sig; writeSignals)
            sigaction(sig, &previousWriteActions[i], null);
    try
    {
        if (args.length == 3 && args[1] == "-o" && args[2].length)
        {
            try
            {
                saveScan(args[2], factory);
                return 0;
            }
            catch (Exception error)
                // The output is gone by now. A thread that failed to start or
                // is stuck in a read must not be waited for.
                leave(Outcome(1, 0, error.msg));
            catch (Error error)
            {
                // Unwinding an Error need not have run saveScan's cleanup.
                removeOutput();
                leave(Outcome(1, 0, describeError(error)));
            }
        }

        size_t modelArg = 1;
        ColorMode mode;
        if (args.length > 1)
        {
            switch (args[1])
            {
                case "--color=256": mode = ColorMode.indexed; ++modelArg; break;
                case "--color=8": mode = ColorMode.ansi; ++modelArg; break;
                case "--color=auto": ++modelArg; break;
                default: break;
            }
        }

        if (args.length == modelArg)
        {
            verifyPlatform();
            leave(scanAndBrowse(factory, mode));
        }

        if (args.length != modelArg + 1 || args[modelArg].length == 0 ||
            args[modelArg][0] == '-')
        {
            reportIfPossible("Usage: ncmu [--color=auto|256|8] [MODEL.json.gz]");
            reportIfPossible("       ncmu -o MODEL.json.gz");
            return 2;
        }

        import core.time : MonoTime;
        import std.process : environment;

        auto start = MonoTime.currTime;
        auto model = loadModel(args[modelArg]);
        if (environment.get("NCMU_FRAME_STATS", "") == "1")
            reportIfPossible(format("NCMU_FRAME_STATS load=%.3f ms",
                (MonoTime.currTime - start).total!"usecs" / 1000.0));
        leave(browseSaved(model, mode));
    }
    catch (Exception error)
    {
        reportIfPossible(error.msg, "ncmu: ");
        return 1;
    }
    catch (Error error)
        leave(Outcome(1, 0, describeError(error)));
}
