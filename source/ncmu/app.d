module ncmu.app;

import core.time : MonoTime;
import std.algorithm : clamp, min;
import deimos.ncurses;
import ncmu.model.model : Axis, Model, TreeId;
import ncmu.ui.render : Geometry, helpScrollLimit, render;
import ncmu.ui.terminal : ColorMode, Terminal, resizeKey;
import ncmu.view.layout : Row;
import ncmu.view.state : AxisState, Navigate;

int run(Model model, ColorMode mode)
{
    auto tree = model.trees[TreeId(model.perspectives[0], Axis.type)];
    AxisState[Axis] axes = [Axis.type: AxisState(tree.root.key)];
    auto state = &axes[Axis.type];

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
            rows = state.arrange(tree, geometry.listHeight, geometry.nameWidth);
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

    void draw(MonoTime start, bool fromInput)
    {
        arrange();
        auto buffer = render(model, tree, *state, rows, geometry, helpOffset);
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
                    case 'q': return 0;
                    case '?', KEY_F(1):
                        if (!geometry.tooSmall)
                            helpOffset = 0;
                        continue;
                    case 12: terminal.forceRedraw(); continue;
                    case '\t': showPanel = !showPanel; resize(); continue;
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
                    case '\b', 127, KEY_BACKSPACE: action = Navigate.back; break;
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
