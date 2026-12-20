module ncmu.model.palette;

import ncmu.model.model : TypeInfo;

struct Color
{
    ubyte indexed;
    ubyte ansi;
}

enum Color BG = Color(233, 0);
enum Color TEXT = Color(255, 7);
enum Color MUTED = Color(109, 7);
enum Color RULE = Color(238, 7);
enum Color PANEL = Color(234, 0);
enum Color HEADER = Color(235, 0);
enum Color ACTIVE = Color(237, 4);
enum Color TRACK = Color(234, 0);
enum Color SELECTED_TRACK = Color(237, 2);
enum Color ACCENT = Color(153, 7);
enum Color PARENT_SPAN = Color(239, 2);
enum Color SELECTED_PARENT_SPAN = Color(240, 0);

immutable TypeInfo[] typePalette = [
    TypeInfo("Btrfs metadata", Color(69, 4), false, "Btrfs metadata"),
    TypeInfo("Cached files", Color(80, 6), false, "Cached files"),
    TypeInfo("Compressed swap (zswap)", Color(211, 5), false, "Zswap"),
    TypeInfo("Free", Color(103, 7), false, "Free"),
    TypeInfo("In-memory files (tmpfs, shm)", Color(185, 3), false, "In-memory files"),
    TypeInfo("Kernel", Color(177, 5), false, "Kernel"),
    TypeInfo("Process memory (anonymous)", Color(215, 3), false, "Anonymous memory"),
    TypeInfo("Reserved at boot", Color(138, 7), false, "Reserved at boot"),
    TypeInfo("Unexplained", Color(146, 7), true, "Unexplained"),
    TypeInfo("Unresolved cache", Color(103, 7), true, "Unresolved cache"),
    TypeInfo("Compressed in RAM (logical)", Color(211, 5), false, "Compressed in RAM"),
    TypeInfo("Observed swap entries", Color(175, 5), false, "Observed swap entries"),
    TypeInfo("On swap device", Color(167, 1), false, "On swap device"),
    TypeInfo("Swap", Color(174, 5), false, "Swap"),
];


unittest // Reserve fallback colours for both kinds of bar background.
{
    assert(TRACK.ansi != PARENT_SPAN.ansi);
    assert(TRACK.ansi != MUTED.ansi);
    foreach (type; typePalette)
    {
        assert(type.color.ansi != TRACK.ansi, type.name);
        assert(type.color.ansi != PARENT_SPAN.ansi, type.name);
        assert(type.color.ansi != BG.ansi && type.color.ansi != PANEL.ansi, type.name);
    }
}
