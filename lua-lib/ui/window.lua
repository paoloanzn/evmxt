--[[
    Windows: Lua files that describe one window each.

    A window file returns a table:

    return {
        title = "Ticket",          -- required
        width = 360, height = 240, -- optional, in points
        init = function(props) return state end,     -- optional
        update = function(state, events, fx) return state end,
        view = function(state) return compiled(values) end,
    }

    The kernel runs each window on its own thread, in a Lua state apart
    from program.lua's and with globals of its own, so a window shares
    nothing with program.lua or other windows but the props it was opened
    with: plain data (nil, booleans, numbers, strings and tables of them).
    The state starts as `init(props)`, or the props.

    The kernel calls `update` with every event since the last call, and
    then `view` with the new state. An event is a table with a `kind`:

    { kind = "click",  id = "send", index = 2 }          -- index inside each
    { kind = "change", id = "size", value = "1.5" }      -- input, toggle, select
    { kind = "submit", id = "size", value = "1.5" }      -- enter in an input
    { kind = "close" }                                   -- the window closes
    { kind = "op",     id = "order", value = result }    -- an fx.send result

    update describes its side effects through fx; it never waits for them:

    fx.send(tag, op)    run the Op; its result comes back as an "op" event
                        with id = tag
    fx.open(path, props) open another window
    fx.close()          close this window after this update

    Usage: open a window from program.lua's main, or from a window:
    local window = require("lua-lib.ui.window")
    window.open("plugins/hypercore_trading/ui/ticket.lua", { coin = "BTC" })
]]--

local M = {}

-- Open the window file at path, with props as its plain data.
function M.open(path, props)
    return coroutine.yield({ open = path, props = props })
end

M.fx = {
    send = function(tag, op)
        coroutine.yield({ async = op, tag = tag })
    end,
    open = M.open,
    close = function()
        coroutine.yield({ close = true })
    end,
}

return M
