module ncmu.app;

import core.memory : GC;
import core.time : MonoTime, msecs;
import std.algorithm : clamp, min;
import deimos.ncurses;
import ncmu.collect.collector : Collector, CollectorFactory, Progress, ScanResult, ScanState,
    drainProgress;
import ncmu.diagnostics : describeError;
import ncmu.model.engine : Engine;
import ncmu.model.model : Model;
import ncmu.ui.render : Geometry, helpScrollLimit, render, renderScan;
import ncmu.ui.terminal : ColorMode, Terminal, resizeKey;
import ncmu.view.layout : Row;
import ncmu.view.state : Navigate, ViewState;

/// How the process should end once the terminal is restored.
struct Outcome
{
    int status;
    int signal;
    string error;
}

Outcome browseSaved(Model model, ColorMode mode)
{
    return runSession(model, null, mode);
}

Outcome scanAndBrowse(CollectorFactory factory, ColorMode mode)
{
    return runSession(null, factory, mode);
}

private Outcome runSession(Model model, CollectorFactory factory, ColorMode mode)
{
    auto outcome = runToEnd(model, factory, mode);
    // A termination signal recorded at any time before the handlers were
    // restored ends the process, whatever else ended the session.
    outcome.signal = Terminal.terminationSignal;
    return outcome;
}

private Outcome runToEnd(Model model, CollectorFactory factory, ColorMode mode)
{
    // Every failure has to get past a scan that may never return, so none
    // may unwind out of main, which would wait for the coordinator.
    try
    {
        auto terminal = Terminal(mode);
        auto session = Session(&terminal, factory);
        if (model is null)
            session.startScan();
        else
            session.show(new Engine(model), null);
        return session.run();
    }
    catch (Exception error)
        return Outcome(1, 0, error.msg);
    catch (Error error)
        return Outcome(1, 0, describeError(error));
}

private struct Session
{
    Terminal* terminal;
    CollectorFactory factory; // null when browsing a saved snapshot
    Collector collector; // set while a scan runs
    Progress scan;
    const(Model) model() const
    {
        return state.engine is null ? null : state.engine.model;
    }

    string headline;
    ViewState state;
    Geometry geometry;
    Row[] rows;
    bool rearrange = true;
    bool showPanel = true;
    int helpOffset = -1;

    Outcome run()
    {
        terminal.startFrame();
        geometry = Geometry(terminal.width, terminal.height, showPanel);
        draw(false);
        bool progressed;
        for (;;)
        {
            if (terminal.terminationSignal)
                return Outcome.init;
            if (terminal.suspendIfRequested())
            {
                if (terminal.terminationSignal)
                    return Outcome.init;
                resize();
                draw(false);
            }
            immutable frameStart = MonoTime.currTime;
            bool input;
            bool sliced;
            for (int key; !terminal.terminationSignal && !terminal.suspendRequested &&
                (key = terminal.readKey()) != ERR;)
            {
                if (terminal.terminationSignal || terminal.suspendRequested)
                    break;
                input = true;
                // Match the arrangement a draw would have made between keys.
                if (model !is null)
                    arrange();
                if (key == resizeKey)
                    resize();
                else if (model is null)
                {
                    if (key == 12)
                        terminal.forceRedraw();
                    else if (key == 'q' || key == 27)
                        return Outcome.init;
                }
                else if (!browse(key))
                    return Outcome.init;
                if (MonoTime.currTime - frameStart >= 50.msecs)
                {
                    sliced = true;
                    break;
                }
            }
            if (terminal.terminationSignal)
                return Outcome.init;
            if (terminal.suspendRequested)
                continue;
            // Keys that were waiting act on what was on screen, so a scan's
            // result is applied after them, and is drawn before any later key.
            immutable scanning = collector !is null;
            if (progressed && !sliced)
                advanceScan();
            if (input || progressed)
                draw(input);
            if (sliced)
            {
                // ncurses can still have keys even when poll sees no input.
                terminal.startFrame();
                continue;
            }
            if (progressed && scanning && collector is null)
            {
                // Nothing else gives back what the scan took, nor the earlier
                // model, which nothing refers to any more: a browser that is
                // left alone allocates nothing.
                GC.collect();
                GC.minimize();
            }

            auto wake = terminal.wait(collector is null ? -1 : collector.descriptor());
            terminal.startFrame();
            if (wake.hangup)
                return Outcome(1);
            progressed = wake.scan;
        }
    }

    void startScan()
    {
        auto next = factory();
        auto initial = next.progress();
        next.start(&Engine.prepareBrowser);
        collector = next;
        scan = initial;
    }

    void show(Engine next, string nextHeadline)
    {
        if (model is null)
            state = ViewState(next);
        else
        {
            arrange();
            state.rebind(next);
            rows = null;
            state.message = null;
        }
        headline = nextHeadline;
        rearrange = true;
        clampHelp();
    }

    private void advanceScan()
    {
        drainProgress(collector.descriptor());
        scan = collector.progress();
        if (scan.state == ScanState.running)
            return;

        auto finished = collector;
        collector = null;
        ScanResult result;
        try
            result = finished.takeResult();
        catch (Exception error)
        {
            // Without earlier results there is nothing left to show.
            if (model is null)
                throw error;
            state.message = rescanFailure(error);
            return;
        }
        show(result.engine, result.headline);
    }

    private static string rescanFailure(Exception error)
    {
        return "Rescan failed: " ~ error.msg;
    }

    private void rescan()
    {
        if (factory is null)
            state.message = "A saved snapshot. ncmu without a file scans this system.";
        else if (collector is null)
        {
            state.message = null;
            try
                startScan();
            catch (Exception error)
                state.message = rescanFailure(error);
        }
    }

    private void arrange()
    {
        if (rearrange && !geometry.tooSmall)
        {
            rows = state.arrange(geometry.listHeight, geometry.nameWidth);
            rearrange = false;
        }
    }

    private void clampHelp()
    {
        if (helpOffset >= 0)
            helpOffset = min(helpOffset,
                helpScrollLimit(geometry.width, geometry.height, state, model, factory !is null));
    }

    private void resize()
    {
        geometry = Geometry(terminal.width, terminal.height, showPanel);
        // A hidden overlay cannot consume keys while the diagnostic is visible.
        if (geometry.tooSmall)
            helpOffset = -1;
        else
            clampHelp();
        rearrange = true;
    }

    private void draw(bool fromInput)
    {
        if (model is null)
        {
            auto buffer = renderScan(scan, geometry);
            terminal.flush(buffer);
        }
        else
        {
            arrange();
            auto buffer = render(model, state, rows, geometry, helpOffset, headline,
                collector is null ? null : &scan, factory !is null).buffer;
            terminal.flush(buffer);
        }
        terminal.present(fromInput, collector is null ? null : &scan);
    }

    /// Handle one key of the browser. False means leave.
    private bool browse(int key)
    {
        if (helpOffset >= 0)
        {
            auto limit = helpScrollLimit(geometry.width, geometry.height, state, model, factory !is null);
            if (limit == 0)
            {
                helpOffset = -1;
                return true;
            }
            switch (key)
            {
                case KEY_UP: --helpOffset; break;
                case KEY_DOWN: ++helpOffset; break;
                case KEY_PPAGE: helpOffset -= geometry.height - 2; break;
                case KEY_NPAGE: helpOffset += geometry.height - 2; break;
                default: helpOffset = -1; return true;
            }
            helpOffset = clamp(helpOffset, 0, limit);
            return true;
        }

        Navigate action;
        switch (key)
        {
            case 'q':
                if (state.atTop)
                    return false;
                action = Navigate.back;
                break;
            case '?', KEY_F(1):
                if (!geometry.tooSmall)
                    helpOffset = 0;
                return true;
            case 12: terminal.forceRedraw(); return true;
            case 'r': rescan(); return true;
            case 'i': showPanel = !showPanel; resize(); return true;
            case '\t', KEY_BTAB:
                if (!geometry.tooSmall)
                    if (auto node = state.splitTarget(rows))
                        rearrange = state.cycleSplit(node, key == '\t' ? 1 : -1, geometry.listHeight);
                return true;
            case '*':
                if (!geometry.tooSmall)
                    if (auto node = state.splitTarget(rows))
                    {
                        state.isolate(node, geometry.listHeight);
                        rearrange = true;
                    }
                return true;
            case '1', '2', '3', '4', '5', '6', '7':
                if (!geometry.tooSmall)
                    if (auto node = state.splitTarget(rows))
                        rearrange = state.split(node, state.splitForKey(key), geometry.listHeight);
                return true;
            case 'a': state.toggleAccounting(); rearrange = true; return true;
            case 'c': state.cycleColour(); rearrange = true; return true;
            case 'j', KEY_DOWN: action = Navigate.down; break;
            case 'k', KEY_UP: action = Navigate.up; break;
            case KEY_NPAGE: action = Navigate.pageDown; break;
            case KEY_PPAGE: action = Navigate.pageUp; break;
            case KEY_HOME: action = Navigate.first; break;
            case KEY_END: action = Navigate.last; break;
            case ' ': action = Navigate.toggle; break;
            case 'l', KEY_RIGHT: action = Navigate.right; break;
            case '\n', '\r', KEY_ENTER: action = Navigate.enter; break;
            case 'h', KEY_LEFT: action = Navigate.left; break;
            case 27, '\b', 127, KEY_BACKSPACE: action = Navigate.back; break;
            default: return true;
        }
        rearrange = state.navigate(action, rows, geometry.listHeight) || rearrange;
        return true;
    }
}
