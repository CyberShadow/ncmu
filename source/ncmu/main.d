module ncmu.main;

import std.stdio : stderr;
import ncmu.app : run;
import ncmu.ui.terminal : ColorMode;
import ncmu.model.json_v2 : loadModel;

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
        auto model = loadModel(args[modelArg]);
        return run(model, mode);
    }
    catch (Exception error)
    {
        stderr.writeln("ncmu: ", error.msg);
        return 1;
    }
}
