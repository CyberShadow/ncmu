module ncmu.view.format;

import std.format : format;
import std.math : round;

string humanSize(long bytes)
{
    assert(bytes >= 0);
    return humanSizeUnsigned(cast(ulong) bytes);
}

string humanSizeUnsigned(ulong bytes)
{
    static immutable units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"];
    if (bytes < 1000)
        return format("%s B", bytes);

    real value = bytes;
    size_t unit;
    do
    {
        value /= 1024;
        ++unit;
    } while (round(value) >= 1000);

    auto places = value < 10 ? 2 : value < 100 ? 1 : 0;
    if ((places == 2 && round(value * 100) == 1000) ||
        (places == 1 && round(value * 10) == 1000))
        --places;
    return format("%.*f %s", places, value, units[unit]);
}

string percent(long part, long total)
{
    assert(part >= 0 && total >= 0);
    return format("%.1f%%", total == 0 ? 0 : 100.0L * part / total);
}

unittest
{
    immutable cases = [
        0L: "0 B",
        999L: "999 B",
        1000L: "0.98 KiB",
        1001L: "0.98 KiB",
        1023L: "1.00 KiB",
        1024L: "1.00 KiB",
        10239L: "10.0 KiB",
        102399L: "100 KiB",
        999L * 1024 + 511: "999 KiB",
        999L * 1024 + 512: "0.98 MiB",
        1000L * 1024: "0.98 MiB",
        1001L * 1024: "0.98 MiB",
        1023L * 1024: "1.00 MiB",
        726L << 20: "726 MiB",
        4895L << 20: "4.78 GiB",
        127L << 30: "127 GiB",
    ];
    foreach (bytes, expected; cases)
        assert(humanSize(bytes) == expected, format("size for %s bytes", bytes));
}

unittest
{
    assert(percent(0, 0) == "0.0%");
    assert(percent(1, 3) == "33.3%");
    assert(percent(1, 1) == "100.0%");
}

unittest
{
    import core.exception : AssertError;
    import std.exception : assertThrown;

    assert(humanSizeUnsigned(ulong.max - 1) == "16.0 EiB");
    assertThrown!AssertError(humanSize(-1));
}
