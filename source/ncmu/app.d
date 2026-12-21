module ncmu.app;

import core.time : MonoTime;
import std.algorithm : clamp, min;
import deimos.ncurses;
import ncmu.model.model : Model;
import ncmu.ui.render : Geometry, helpScrollLimit, render;
import ncmu.ui.terminal : ColorMode, Terminal, resizeKey;
import ncmu.view.layout : Row;
import ncmu.view.state : Navigate, ViewState;

int run(Model model, ColorMode mode)
{
    auto state = ViewState(model);

    auto terminal = Terminal(mode);
    bool showPanel = true;
    int helpOffset = -1;
    auto geometry = Geometry(terminal.width, terminal.height, showPanel);
    Row[] rows;
    bool rearrange = true;

    void arrange()
    {
        if (rearrange && !geometry.tooSmall)
        {
            rows = state.arrange(geometry.listHeight, geometry.nameWidth);
            rearrange = false;
        }
    }

    void resize()
    {
        geometry = Geometry(terminal.width, terminal.height, showPanel);
        // A hidden overlay cannot consume keys while the diagnostic is visible.
        if (geometry.tooSmall)
            helpOffset = -1;
        else if (helpOffset >= 0)
            helpOffset = min(helpOffset, helpScrollLimit(geometry.width, geometry.height, state, model));
        rearrange = true;
    }

    void draw(MonoTime start, bool fromInput)
    {
        arrange();
        auto buffer = render(model, state, rows, geometry, helpOffset).buffer;
        terminal.flush(buffer);
        terminal.present(MonoTime.currTime - start, fromInput);
    }

    draw(MonoTime.currTime, false);
    for (;;)
    {
        auto start = MonoTime.currTime;
        auto key = terminal.readKey();
        if (key == ERR)
        {
            if (!terminal.waitInput())
                return 1;
            start = MonoTime.currTime;
            key = terminal.readKey();
        }
        if (key == ERR)
            continue;

        do
        {
            if (key == resizeKey)
                resize();
            else if (helpOffset >= 0)
            {
                auto limit = helpScrollLimit(geometry.width, geometry.height, state, model);
                if (limit == 0)
                {
                    helpOffset = -1;
                    continue;
                }
                switch (key)
                {
                    case KEY_UP: --helpOffset; break;
                    case KEY_DOWN: ++helpOffset; break;
                    case KEY_PPAGE: helpOffset -= geometry.height - 2; break;
                    case KEY_NPAGE: helpOffset += geometry.height - 2; break;
                    default: helpOffset = -1; continue;
                }
                helpOffset = clamp(helpOffset, 0, limit);
            }
            else
            {
                Navigate action;
                switch (key)
                {
                    case 'q':
                        if (state.atTop)
                            return 0;
                        action = Navigate.back;
                        break;
                    case '?', KEY_F(1):
                        if (!geometry.tooSmall)
                            helpOffset = 0;
                        continue;
                    case 12: terminal.forceRedraw(); continue;
                    case 'i': showPanel = !showPanel; resize(); continue;
                    case '\t', KEY_BTAB:
                        arrange();
                        if (!geometry.tooSmall)
                            if (auto node = state.splitTarget(rows))
                                rearrange = state.cycleSplit(node, key == '\t' ? 1 : -1, geometry.listHeight);
                        continue;
                    case '*':
                        arrange();
                        if (!geometry.tooSmall)
                            if (auto node = state.splitTarget(rows))
                            {
                                state.isolate(node, geometry.listHeight);
                                rearrange = true;
                            }
                        continue;
                    case '1', '2', '3', '4', '5', '6', '7':
                        arrange();
                        if (!geometry.tooSmall)
                            if (auto node = state.splitTarget(rows))
                                rearrange = state.split(node, state.splitForKey(key), geometry.listHeight);
                        continue;
                    case 'a': state.toggleAccounting(); rearrange = true; continue;
                    case 'c': state.cycleColour(); rearrange = true; continue;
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
                    default: continue;
                }
                arrange();
                rearrange = state.navigate(action, rows, geometry.listHeight) || rearrange;
            }
        }
        while ((key = terminal.readKey()) != ERR);
        draw(start, true);
    }
}
