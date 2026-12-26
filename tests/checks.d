/// Built like the installed program, to show that failed checks still end it
/// there. Run without arguments.
module checks;

import core.exception : ArrayIndexError, AssertError;
import std.stdio : writeln;

private bool assertFires(size_t one) @system
{
    try
        assert(one == 0, "expected");
    catch (AssertError)
        return true;
    return false;
}

private bool boundsCheckFires(size_t one) @system
{
    int[8] store;
    auto slice = store[0 .. 4];
    // Past the slice but inside the array, so that without a check it reads.
    try
        writeln("Read past the end: ", slice[4 + one]);
    catch (ArrayIndexError)
        return true;
    return false;
}

int main(string[] args)
{
    // Known only at run time.
    auto one = args.length;
    int status;
    if (!assertFires(one))
    {
        writeln("A failing assert did not fire");
        status = 1;
    }
    if (!boundsCheckFires(one))
    {
        writeln("An out-of-bounds index in @system code did not fire");
        status = 1;
    }
    return status;
}
