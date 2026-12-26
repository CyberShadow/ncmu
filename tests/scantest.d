/**
 * The full scan with what tests need to see and change. Not installed.
 *
 * ncmu-scantest scan [--full-read] [--threshold=BYTES] [--refs=FILE]
 *         [--no-kernel-objects] MODEL.json.gz
 *   Scan as `ncmu -o` does. --full-read reads every pagemap word, as on
 *   kernels without PAGEMAP_SCAN. --refs writes the page references behind the
 *   rows, for compare_models.py. --no-kernel-objects skips the walk of inodes
 *   and dentries.
 * ncmu-scantest stop
 *   Stop a scan while it walks inodes and dentries, and print how soon it
 *   ended. It has to end in that walk, cancelled and without a result.
 * ncmu-scantest dump [--full-read] PID...
 *   Print the pagemap entries the scan takes from each mapping of a process:
 *   those that are present or swapped.
 */
module scantest;

import core.stdc.errno : errno, EINTR;
import core.sys.posix.fcntl : open, O_CLOEXEC, O_RDONLY;
import core.sys.posix.poll : poll, pollfd, POLLIN;
import core.sys.posix.sys.stat : umask;
import core.sys.posix.unistd : close, _exit;
import core.time : MonoTime, seconds;
import ncmu.collect.collector;
import ncmu.collect.full;
import ncmu.collect.native : nativeCollector;
import ncmu.collect.processes;
import ncmu.collect.system;
import ncmu.model.writer : writeModel;
import sidecar : Sidecar;
import std.algorithm : canFind, find, startsWith;
import std.conv : to;
import std.exception : enforce, errnoEnforce;
import std.file : read;
import std.format : format;
import std.stdio : File, stderr, writefln;
import std.string : toStringz;

private Collector requireFullScan(ScanOptions options = ScanOptions.init)
{
    auto collector = nativeCollector(options);
    enforce(cast(FullCollector) collector !is null, collector.progress().limitations[0]);
    return collector;
}

private void scan(ScanOptions options, string output, string references)
{
    Sidecar sidecar;
    if (references.length)
    {
        // Mappings of special swap types are counted as a gap in the model.
        sidecar.open(references, options.pruneBelow, 0);
        options.references = &sidecar.reference;
        options.scanned = &sidecar.scanned;
    }
    auto collector = requireFullScan(options);
    collector.start();
    for (;;)
    {
        drainProgress(collector.descriptor());
        auto state = collector.progress().state;
        if (state == ScanState.finished || state == ScanState.failed)
            break;
        pollfd wakeup = { fd: collector.descriptor(), events: POLLIN };
        errnoEnforce(poll(&wakeup, 1, -1) == 1 || errno == EINTR, "Cannot wait for the scan");
    }
    ScanResult result;
    try
        result = collector.takeResult();
    catch (Error error)
    {
        // After a failed check on a worker the scan thread never ends, and
        // returning from main would wait for it.
        scope(exit) _exit(1);
        stderr.writeln(error);
    }
    auto file = File(output, "wb");
    writeModel(result.model, file);
    foreach (i, phase; result.phases)
    {
        auto count = collector.progress().phases[i].count;
        stderr.writefln("%s: %.3f s, peak memory so far %.1f MiB%s", phase.label,
            phase.elapsed.total!"usecs" / 1e6, phase.peakBytes / 1048576.0,
            count.length ? ", " ~ count : "");
    }
    foreach (message; result.limitations)
        stderr.writeln(message);
    foreach (gap; result.gaps)
        stderr.writefln("%s: %s", gap.reason, gap.count);
}

private void stopDuringWalk()
{
    enum walk = "Kernel objects";
    auto collector = requireFullScan();
    collector.start();
    MonoTime stopped;
    string at;
    for (;;)
    {
        drainProgress(collector.descriptor());
        auto progress = collector.progress();
        if (progress.state != ScanState.running)
            break;
        auto phase = currentPhase(progress.phases);
        if (stopped == MonoTime.init && phase !is null && phase.label == walk
            && phase.state == PhaseState.active && phase.count.canFind(" of ")
            && !phase.count.startsWith("0 of "))
        {
            at = phase.count;
            stopped = MonoTime.currTime;
            collector.stop();
        }
        // Progress is told at intervals that the walk may not span twice.
        pollfd wakeup = { fd: collector.descriptor(), events: POLLIN };
        errnoEnforce(poll(&wakeup, 1, 10) >= 0 || errno == EINTR, "Cannot wait for the scan");
    }
    immutable ended = MonoTime.currTime;
    enforce(stopped != MonoTime.init, "The scan ended before it could be stopped in the walk");
    auto phase = collector.progress().phases.find!(phase => phase.label == walk)[0];
    enforce(phase.state == PhaseState.active, "The walk went on to its end");
    try
        collector.takeResult();
    catch (Exception error)
    {
        enforce(error.msg == "Scan cancelled", error.msg);
        enforce(ended - stopped < 2.seconds, "The scan took too long to stop");
        writefln("stop at %s of %s: cancelled after %.3f s", at, walk,
            (ended - stopped).total!"usecs" / 1e6);
        return;
    }
    throw new Exception("A stopped scan gave a result");
}

private void dump(ulong pid, bool fullRead)
{
    auto maps = cast(string) read(format("/proc/%s/maps", pid));
    auto descriptor = open(format("/proc/%s/pagemap", pid).toStringz, O_RDONLY | O_CLOEXEC);
    errnoEnforce(descriptor >= 0, "Cannot open pagemap");
    scope(exit) close(descriptor);
    auto pagemap = Pagemap(descriptor);
    auto ranges = new PageRegion[2048];
    auto words = new ulong[8192];
    eachMapping(maps, (ref const MapsLine mapping) {
        writefln("%s %x-%x %s", pid, mapping.start, mapping.end, mapping.name);
        void emit(ulong address, const(ulong)[] part) @nogc nothrow
        {
            import core.stdc.stdio : printf;

            foreach (i, word; part)
                if (word & (3UL << 62))
                    printf("%llx %llx\n", address + i * pageBytes, word);
        }
        auto result = readPagemapRange(pagemap, mapping.start, mapping.end, fullRead, ranges,
            words, scanWindow, &emit);
        enforce(result.status == ReadStatus.complete,
            format("Cannot read the pagemap of %s: %s", pid, result));
        import core.stdc.stdio : fflush, stdout;

        fflush(stdout);
    });
}

int main(string[] args)
{
    import std.getopt : getopt;

    ScanOptions options;
    string references;
    bool noKernelObjects;
    getopt(args, "full-read", &options.fullRead, "threshold", &options.pruneBelow,
        "refs", &references, "no-kernel-objects", &noKernelObjects);
    options.kernelObjects = !noKernelObjects;
    // The outputs name the system's processes and files.
    umask(0x3F);
    enforce(args.length >= 2, "Usage: ncmu-scantest scan|stop|dump ...");
    if (args[1] == "stop")
    {
        enforce(args.length == 2, "Usage: ncmu-scantest stop");
        stopDuringWalk();
    }
    else if (args[1] == "scan")
    {
        enforce(args.length == 3, "Usage: ncmu-scantest scan MODEL.json.gz");
        scan(options, args[2], references);
    }
    else
    {
        enforce(args[1] == "dump", "Usage: ncmu-scantest scan|stop|dump ...");
        foreach (pid; args[2 .. $])
            dump(pid.to!ulong, options.fullRead);
    }
    return 0;
}
