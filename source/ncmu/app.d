module ncmu.app;

import core.time : MonoTime;
import std.algorithm : clamp, min;
import deimos.ncurses;
import ncmu.model.model : Axis, Model;
import ncmu.ui.render : Geometry, helpScrollLimit, render;
import ncmu.ui.terminal : ColorMode, Terminal, resizeKey;
import ncmu.view.layout : Row;
import ncmu.view.state : Navigate, ViewState;

int run(Model model, ColorMode mode)
{
    ViewState view;
    auto tree = view.tree(model);
    auto state = &view.current();
    state.bind(tree, view.measure);

    auto terminal = Terminal(mode);
    bool showPanel = true;
    int helpOffset = -1;
    auto geometry = Geometry(terminal.width, terminal.height, showPanel, tree.types);
    Row[] rows;
    bool rearrange = true;

    void arrange()
    {
        if (rearrange && !geometry.tooSmall)
        {
            rows = state.arrange(tree, geometry.listHeight, geometry.nameWidth, view.measure);
            rearrange = false;
        }
    }

    void resize()
    {
        geometry = Geometry(terminal.width, terminal.height, showPanel, tree.types);
        // A hidden overlay cannot consume keys while the diagnostic is visible.
        if (geometry.tooSmall)
            helpOffset = -1;
        else if (helpOffset >= 0)
            helpOffset = min(helpOffset, helpScrollLimit(geometry.width, geometry.height));
        rearrange = true;
    }

    void switchView()
    {
        tree = view.tree(model);
        state = &view.current();
        state.bind(tree, view.measure);
        state.message = null;
        resize();
    }

    void draw(MonoTime start, bool fromInput)
    {
        arrange();
        auto buffer = render(model, tree, *state, rows, geometry, helpOffset, view.id(model));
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
                auto limit = helpScrollLimit(geometry.width, geometry.height);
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
                    case '\t': showPanel = !showPanel; resize(); continue;
                    case '1', '2', '3', '4':
                        view.axis = cast(Axis)(key - '1');
                        switchView();
                        continue;
                    case 'm':
                        view.nextPerspective(model);
                        switchView();
                        continue;
                    case 'a':
                        if (view.axis == Axis.processes)
                        {
                            view.nextAccounting(model);
                            switchView();
                        }
                        else
                            state.message = "accounting applies to processes";
                        continue;
                    case 't':
                        if (view.axis == Axis.processes)
                        {
                            view.toggleGrouping(model);
                            switchView();
                        }
                        else
                            state.message = "grouping applies to processes";
                        continue;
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
                rearrange = state.navigate(action, rows, geometry.listHeight, view.measure) || rearrange;
            }
        }
        while ((key = terminal.readKey()) != ERR);
        draw(start, true);
    }
}
