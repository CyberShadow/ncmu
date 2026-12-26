/**
 * Says when the browser's thread wakes, takes a key and has drawn, and when all
 * threads are stopped for a collection, for tests/pty_latency.py. The program
 * stands in for the functions that the browser and druntime call at these
 * moments, so that nothing of ncmu is changed for it.
 *
 * Lines are `EVENT ns cpu_ns delay_ns`: the monotonic clock, and for the
 * browser's thread the time it has run and the time it has waited for a
 * processor. The runtime's calls need `--wrap`, see dub.sdl.
 */
module latency;

import core.stdc.stdio : snprintf, sscanf;
import core.sys.linux.dlfcn : dlsym, RTLD_NEXT;
import core.sys.posix.fcntl : open, O_CREAT, O_RDONLY, O_TRUNC, O_WRONLY;
import core.sys.posix.poll : nfds_t, pollfd;
import core.sys.posix.sys.resource : getrusage, rusage, RUSAGE_SELF;
import core.sys.posix.pthread : pthread_equal, pthread_self, pthread_t;
import core.sys.posix.time : clock_gettime, CLOCK_MONOTONIC, timespec;
import core.sys.posix.unistd : pread, write;

private enum CLOCK_THREAD_CPUTIME_ID = 3;
private __gshared int output = -1, schedule = -1;
private __gshared pthread_t browser;

/// Begin to write to `path`. Called by the browser's thread.
void logTo(const(char)* path) @nogc nothrow
{
    output = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0x180);
    schedule = open("/proc/thread-self/schedstat", O_RDONLY);
    assert(output >= 0 && schedule >= 0);
    browser = pthread_self();
}

private ulong now(int clock) @nogc nothrow
{
    timespec time;
    clock_gettime(clock, &time);
    return time.tv_sec * 1_000_000_000UL + time.tv_nsec;
}

private void say(const(char)* event) @nogc nothrow
{
    if (output < 0)
        return;
    char[160] line = void;
    ulong ran, waited;
    if (pthread_equal(pthread_self(), browser))
    {
        char[96] text = 0;
        pread(schedule, text.ptr, text.length - 1, 0);
        sscanf(text.ptr, "%lu %lu", &ran, &waited);
        ran = now(CLOCK_THREAD_CPUTIME_ID);
    }
    immutable length = snprintf(line.ptr, line.length, "%s %lu %lu %lu\n", event,
        now(CLOCK_MONOTONIC), ran, waited);
    write(output, line.ptr, length);
}

// These are written only by the browser thread.
private __gshared bool resultTaken;

void scanStarted() @nogc nothrow
{
    say("scan-start");
}

void scanTaken() @nogc nothrow
{
    assert(!resultTaken);
    say("scan-taken");
    resultTaken = true;
}

void scanFailed(string reason)
{
    import std.format : format;

    auto line = format("scan-failed %s %(%02x%)\n", now(CLOCK_MONOTONIC), cast(const(ubyte)[]) reason);
    immutable written = write(output, line.ptr, line.length);
    assert(written == line.length);
}

private void completedScan() @nogc nothrow
{
    rusage usage;
    immutable sampled = getrusage(RUSAGE_SELF, &usage);
    assert(sampled == 0);
    char[96] line = void;
    immutable length = snprintf(line.ptr, line.length, "scan-complete %lu %ld\n",
        now(CLOCK_MONOTONIC), usage.ru_maxrss);
    immutable written = write(output, line.ptr, length);
    assert(written == length);
    resultTaken = false;
}

pragma(mangle, "poll")
extern (C) int loggedPoll(pollfd* descriptors, nfds_t count, int timeout) nothrow @nogc
{
    __gshared extern (C) int function(pollfd*, nfds_t, int) nothrow @nogc original;
    if (original is null)
        original = cast(typeof(original)) dlsym(RTLD_NEXT, "poll");
    immutable result = original(descriptors, count, timeout);
    if (output >= 0 && result > 0 && pthread_equal(pthread_self(), browser))
        say("wake");
    return result;
}

pragma(mangle, "wgetch")
extern (C) int loggedGetch(void* window) nothrow @nogc
{
    __gshared extern (C) int function(void*) nothrow @nogc original;
    if (original is null)
        original = cast(typeof(original)) dlsym(RTLD_NEXT, "wgetch");
    immutable key = original(window);
    if (key >= 0)
        say("key");
    return key;
}

pragma(mangle, "doupdate")
extern (C) int loggedUpdate() nothrow @nogc
{
    __gshared extern (C) int function() nothrow @nogc original;
    if (original is null)
        original = cast(typeof(original)) dlsym(RTLD_NEXT, "doupdate");
    immutable result = original();
    say("drawn");
    if (result == 0 && resultTaken)
        completedScan();
    return result;
}

extern (C) void __real_thread_suspendAll() nothrow;
extern (C) void __real_thread_resumeAll() nothrow;

extern (C) void __wrap_thread_suspendAll() nothrow
{
    say("stop");
    __real_thread_suspendAll();
}

extern (C) void __wrap_thread_resumeAll() nothrow
{
    __real_thread_resumeAll();
    say("resume");
}
