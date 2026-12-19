module ncmu.ui.terminal;

import core.stdc.stddef : wchar_t;
import core.sys.posix.unistd : dup, isatty;
import core.time : Duration;
import std.exception : enforce;
import std.process : environment;
import std.stdio : File, stderr;

import deimos.ncurses;
import ncmu.ui.cells : Attr, CellBuffer, initLocale;
import ncmu.ui.resize : ResizeWakeup;

extern (C) private int set_escdelay(int);
extern (C) private void use_tioctl(bool);

enum ColorMode { autoDetect, indexed, ansi }
// ncurses defines KEY_RESIZE even though the D binding omits it.
enum resizeKey = 410;

struct Terminal
{
    @disable this(this);

    private File input, output;
    private SCREEN* screen;
    private ResizeWakeup resizeWakeup;
    private bool indexed, marker, frameStats;
    private int[uint] pairs;
    private size_t frame, samples;
    private long totalUsecs, maxUsecs;

    this(ColorMode mode)
    {
        import core.stdc.stdlib : getenv;

        initLocale();
        auto inputFd = isatty(0) ? 0 : -1;
        auto outputFd = isatty(1) ? 1 : isatty(2) ? 2 : -1;
        File tty;
        if (inputFd < 0 || outputFd < 0)
            tty.open("/dev/tty", "r+");
        inputFd = dup(inputFd < 0 ? tty.fileno : inputFd);
        enforce(inputFd >= 0, "Cannot duplicate terminal input descriptor");
        input.fdopen(inputFd, "r");
        outputFd = dup(outputFd < 0 ? tty.fileno : outputFd);
        enforce(outputFd >= 0, "Cannot duplicate terminal output descriptor");
        output.fdopen(outputFd, "w");

        use_env(false);
        use_tioctl(true);
        screen = enforce(newterm(getenv("TERM"), output.getFP(), input.getFP()),
            "Cannot initialize ncurses for this terminal");
        scope(failure) close();
        resizeWakeup.install();
        if (getenv("ESCDELAY") is null)
            check(set_escdelay(25), "set_escdelay");
        enforce(has_colors(), "The terminal must support at least 8 colours");
        check(start_color(), "start_color");
        enforce(COLORS >= 8, "The terminal must support at least 8 colours");
        enforce(mode != ColorMode.indexed || COLORS == 256,
            "The terminal does not support indexed 256-colour output");
        indexed = mode != ColorMode.ansi && COLORS == 256;
        check(cbreak(), "cbreak");
        check(noecho(), "noecho");
        check(keypad(stdscr, true), "keypad");
        curs_set(0);
        check(leaveok(stdscr, true), "leaveok");
        nodelay(stdscr, true);
        marker = environment.get("NCMU_TEST_FRAME_MARKER", "") == "1";
        frameStats = environment.get("NCMU_FRAME_STATS", "") == "1";
    }

    ~this()
    {
        if (screen !is null)
            close();
    }

    private void close()
    {
        import std.algorithm : max;

        resizeWakeup.stop();
        endwin();
        delscreen(screen);
        screen = null;
        if (frameStats)
            stderr.writefln("NCMU_FRAME_STATS max=%.3f ms mean=%.3f ms frames=%s",
                maxUsecs / 1000.0, totalUsecs / (1000.0 * max(1, samples)), samples);
    }

    int width() const { return getmaxx(stdscr); }
    int height() const { return getmaxy(stdscr); }
    int readKey()
    {
        auto key = wgetch(stdscr);
        if (key == resizeKey)
            resizeFromTty();
        return key;
    }

    private void resizeFromTty()
    {
        import core.sys.posix.sys.ioctl : ioctl, TIOCGWINSZ, winsize;

        // ncurses 6.5 does not carry the prescreen use_tioctl flag into
        // the SCREEN, so KEY_RESIZE can arrive with the old dimensions.
        winsize size;
        enforce(ioctl(output.fileno, TIOCGWINSZ, &size) == 0,
            "Cannot read terminal window size");
        if (is_term_resized(size.ws_row, size.ws_col))
        {
            check(resize_term(size.ws_row, size.ws_col), "resize_term");
            forceRedraw();
        }
    }

    bool waitInput()
    {
        if (resizeWakeup.waitInput(input.fileno))
            return true;
        // The PTY may also carry stderr, so skip the exit report on hangup.
        frameStats = false;
        return false;
    }

    void forceRedraw()
    {
        check(clearok(stdscr, true), "clearok");
    }

    private int colorPair(int fg, int bg)
    {
        uint key = cast(uint) (256 * fg + bg);
        if (auto pair = key in pairs)
            return *pair;
        auto pair = alloc_pair(fg, bg);
        enforce(pair > 0, "Cannot allocate terminal colour pair");
        pairs[key] = pair;
        return pair;
    }

    void flush(ref const CellBuffer buffer)
    {
        foreach (y; 0 .. buffer.height)
            foreach (x; 0 .. buffer.width)
            {
                auto cell = buffer.at(x, y);
                if (cell.glyph == 0)
                    continue;
                int pair = colorPair(indexed ? cell.fg.indexed : cell.fg.ansi,
                                     indexed ? cell.bg.indexed : cell.bg.ansi);
                wchar_t[CCHARW_MAX + 1] chars = 0;
                chars[0] = cell.glyph;
                chars[1 .. CCHARW_MAX] = cell.marks[];
                cchar_t glyph;
                check(setcchar(&glyph, chars.ptr, cell.attr == Attr.bold ? A_BOLD : 0, 0, &pair),
                    "setcchar");
                // Writing at the bottom right succeeds but advancing the cursor fails.
                if (y == buffer.height - 1 && x >= buffer.width - 2)
                    check(mvwadd_wchnstr(stdscr, y, x, &glyph, 1), "mvwadd_wchnstr");
                else
                    check(mvwadd_wch(stdscr, y, x, &glyph), "mvwadd_wch");
            }
        check(wnoutrefresh(stdscr), "wnoutrefresh");
        check(doupdate(), "doupdate");
    }

    void present(Duration elapsed, bool fromInput)
    {
        import std.algorithm : max;

        if (frameStats && fromInput)
        {
            auto usecs = elapsed.total!"usecs";
            maxUsecs = max(maxUsecs, usecs);
            totalUsecs += usecs;
            ++samples;
        }
        if (marker)
        {
            output.writef("\033]2;ncmu-frame:%s\007", ++frame);
            output.flush();
        }
    }
}

private void check(int result, string operation)
{
    enforce(result != ERR, operation ~ " failed");
}
