module ncmu.main;

import std.stdio : stderr, writefln;
import ncmu.model.json : loadModel;

int main(string[] args)
{
    size_t modelArg = 1;
    if (args.length > 1)
    {
        switch (args[1])
        {
            case "--color=auto", "--color=256", "--color=8":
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
        writefln("Loaded %s trees across %s perspectives.",
            model.trees.length, model.perspectives.length);
        return 0;
    }
    catch (Exception error)
    {
        stderr.writeln("ncmu: ", error.msg);
        return 1;
    }
}
