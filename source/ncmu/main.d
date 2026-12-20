module ncmu.main;

import std.stdio : stderr;
import ncmu.app : run;
import ncmu.ui.terminal : ColorMode;
import ncmu.model.json : loadModel;

int main(string[] args)
{
    size_t modelArg = 1;
    ColorMode mode;
    if (args.length > 1)
    {
        switch (args[1])
        {
            case "--color=256": mode = ColorMode.indexed; ++modelArg; break;
            case "--color=8": mode = ColorMode.ansi; ++modelArg; break;
            case "--color=auto":
                ++modelArg;
                break;
            default:
                break;
        }
    }

    if (args.length != modelArg + 1 || args[modelArg].length == 0 ||
        args[modelArg][0] == '-')
    {
        stderr.writeln("Usage: ncmu [--color=auto|256|8] MODEL.json.gz");
        return 2;
    }

    try
    {
        import core.time : MonoTime;
        import std.process : environment;

        auto start = MonoTime.currTime;
        auto model = loadModel(args[modelArg]);
        if (environment.get("NCMU_FRAME_STATS", "") == "1")
            stderr.writefln("NCMU_FRAME_STATS load=%.3f ms",
                (MonoTime.currTime - start).total!"usecs" / 1000.0);
        return run(model, mode);
    }
    catch (Exception error)
    {
        stderr.writeln("ncmu: ", error.msg);
        return 1;
    }
}
