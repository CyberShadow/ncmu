module ncmu.ui.terminal;

import ncmu.collect.collector : Progress, currentPhase;
import core.stdc.stdio : snprintf;
import core.stdc.stddef : wchar_t;
import core.sys.posix.time : clock_gettime, timespec, CLOCK_THREAD_CPUTIME_ID;
import core.sys.posix.unistd : dup, isatty;
import core.time : MonoTime;
import std.exception : enforce;
import std.process : environment;
import std.stdio : File;

import deimos.ncurses;
import ncmu.diagnostics : reportIfPossible;
import ncmu.ui.cells : Attr, CellBuffer, initLocale;
import ncmu.ui.resize : SignalWakeup, Wake;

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
    private SignalWakeup signalWakeup;
    private bool indexed, marker, frameStats;
    private int[uint] pairs;
    private size_t frame, samples;
    private MonoTime frameStart;
    private long frameCpuStart, totalCpuUsecs, maxCpuUsecs;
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
        signalWakeup.install(output.fileno);
        scope(failure)
        {
            if (screen !is null)
                close();
            else
                signalWakeup.stop();
        }
        screen = enforce(newterm(getenv("TERM"), output.getFP(), input.getFP()),
            "Cannot initialize ncurses for this terminal");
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
        immediateInput();
        check(keypad(stdscr, true), "keypad");
        curs_set(0);
        check(leaveok(stdscr, true), "leaveok");
        nodelay(stdscr, true);
        marker = environment.get("NCMU_TEST_FRAME_MARKER", "") == "1";
        frameStats = environment.get("NCMU_FRAME_STATS", "") == "1";
    }

    private void immediateInput()
    {
        import core.sys.posix.termios : termios, tcgetattr, tcsetattr, ICANON,
            TCSANOW, VMIN, VTIME;

        // ncurses polls before reading, but a signal key can flush those bytes.
        // Set the terminal mode, since the shell shares our file description.
        termios mode;
        enforce(tcgetattr(output.fileno, &mode) == 0, "Cannot read terminal mode");
        mode.c_cc[VMIN] = 0;
        mode.c_cc[VTIME] = 0;
        enforce(tcsetattr(output.fileno, TCSANOW, &mode) == 0, "Cannot set terminal input mode");
        // Save the new program mode for doupdate after endwin.
        check(def_prog_mode(), "def_prog_mode");
        enforce(tcgetattr(input.fileno, &mode) == 0 && !(mode.c_lflag & ICANON) &&
            mode.c_cc[VMIN] == 0 && mode.c_cc[VTIME] == 0, "Terminal input must use immediate reads");
    }

    ~this()
    {
        if (screen !is null)
            close();
    }

    private void close()
    {
        import std.algorithm : max;

        // After a suspension ncurses takes the screen back with the next update.
        immutable onScreen = !isendwin();
        if (onScreen)
            endwin();
        delscreen(screen);
        screen = null;
        signalWakeup.stop();
        if (frameStats && onScreen)
        {
            auto meanDivisor = 1000.0 * max(1, samples);
            char[256] stats;
            auto length = snprintf(stats.ptr, stats.length,
                "NCMU_FRAME_STATS max=%.3f ms mean=%.3f ms frames=%zu cpu-max=%.3f ms cpu-mean=%.3f ms",
                maxUsecs / 1000.0, totalUsecs / meanDivisor, samples,
                maxCpuUsecs / 1000.0, totalCpuUsecs / meanDivisor);
            reportIfPossible(cast(string) stats[0 .. length]);
        }
    }

    int width() const { return getmaxx(stdscr); }
    int height() const { return getmaxy(stdscr); }
    int readKey()
    {
        auto key = signalWakeup.takeResize() ? resizeKey : wgetch(stdscr);
        if (key == resizeKey)
            resizeFromTty();
        return key;
    }

    bool suspendIfRequested()
    {
        if (!signalWakeup.suspendRequested)
            return false;
        // Drop any unread or partly decoded input (such as an Escape prefix
        // left in ncurses' FIFO) before handing the terminal back to the shell.
        check(flushinp(), "flushinp");
        check(endwin(), "endwin");
        signalWakeup.suspend();
        if (terminationSignal)
            return true;
        // The next update restores the program mode and the screen.
        resizeFromTty();
        forceRedraw();
        return true;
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

    Wake wait(int scanDescriptor)
    {
        auto wake = signalWakeup.wait(input.fileno, scanDescriptor);
        // The PTY may also carry stderr, so skip the exit report on hangup.
        if (wake.hangup)
            frameStats = false;
        return wake;
    }

    /// Still set after the terminal is closed.
    static int terminationSignal()
    {
        return signalWakeup.terminationSignal;
    }

    static bool suspendRequested()
    {
        return signalWakeup.suspendRequested;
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

    private static long threadCpuUsecs()
    {
        timespec now;
        enforce(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now) == 0, "Cannot read the UI CPU clock");
        return now.tv_sec * 1_000_000 + now.tv_nsec / 1000;
    }

    void startFrame()
    {
        if (frameStats)
        {
            frameStart = MonoTime.currTime;
            frameCpuStart = threadCpuUsecs();
        }
    }

    void present(bool fromInput, const Progress* scan)
    {
        import std.algorithm : max;

        if (frameStats && fromInput)
        {
            auto usecs = (MonoTime.currTime - frameStart).total!"usecs";
            auto cpuUsecs = threadCpuUsecs() - frameCpuStart;
            maxUsecs = max(maxUsecs, usecs);
            totalUsecs += usecs;
            maxCpuUsecs = max(maxCpuUsecs, cpuUsecs);
            totalCpuUsecs += cpuUsecs;
            ++samples;
        }
        if (marker)
        {
            auto phase = scan is null ? null : currentPhase(scan.phases);
            output.writef("\033]2;ncmu-frame:%s;%(%02x%);%(%02x%)\007", ++frame,
                cast(const(ubyte)[]) (phase is null ? "" : phase.label),
                cast(const(ubyte)[]) (phase is null ? "" : phase.count));
            output.flush();
        }
    }
}

private void check(int result, string operation)
{
    enforce(result != ERR, operation ~ " failed");
}
