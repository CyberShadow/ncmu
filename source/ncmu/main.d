module ncmu.main;

import ncmu.collect.native : nativeCollector;
import ncmu.command : prepareStandardDescriptors, runCommand;

int main(string[] args)
{
    prepareStandardDescriptors();
    return runCommand(args, () => nativeCollector());
}

/// The GC returns memory a pool at a time, and by default makes each pool larger
/// than the one before: a few objects that stay would keep much of what a scan
/// took. This keeps all of them at 1 MiB, but for larger arrays.
/// Mark on one thread so GC helper stacks cannot exhaust a tight address space.
extern(C) __gshared string[] rt_options = ["gcopt=incPoolSize:0 parallel:0"];
