--[[
    This module opens windows and gives a window's update the side effects
    it may ask for, while leaving layout, drawing and input to the kernel.

    A window is a Lua file that describes one window. The kernel runs it on
    its own thread, in a Lua state apart from program.lua's and with globals
    of its own, so a window shares nothing with program.lua or other windows
    except the props it was opened with. Props must be plain data: nil,
    booleans, numbers, strings and tables of them.

    A window file returns its title, an update and a view function, and
    optionally its size in points and an init function. The state starts as
    init(props), or as the props when there is no init. The kernel then calls
    update with every event since the last call, and view with the new state:

    return {
        title = "Ticket",
        width = 360, height = 240,
        init = function(props) return state end,
        update = function(state, events, fx) return state end,
        view = function(state) return compiled(values) end,
    }

    An event is a table with a kind, and the events of a widget carry its id.
    A click inside each also carries the item's index, a change carries what
    an input, toggle or select now holds, a submit follows enter in an input,
    and an op event carries the result of an Op sent with fx.send:

    { kind = "click",  id = "send", index = 2 }
    { kind = "change", id = "size", value = "1.5" }
    { kind = "submit", id = "size", value = "1.5" }
    { kind = "close" }
    { kind = "op",     id = "order", value = result }

    update never waits for its side effects, and describes them through fx
    instead: fx.send(tag, op) runs the Op and returns its result later as an
    op event whose id is the tag, fx.open(path, props) opens another window,
    and fx.close() closes this window once update returns.

    Usage: open a window from program.lua's main, or from a window's update:

    local window = require("lua-lib.ui.window")
    window.open("ui/ticket.lua", { coin = "BTC" })
]]--

local M = {}

-- Open the window file at path, passing props as its plain data.
---@param path string
---@param props? table
function M.open(path, props)
    return coroutine.yield({ open = path, props = props })
end

---@class WindowEffects
---@field send fun(tag: string, op: Op) Run the Op; its result comes back as an op event.
---@field open fun(path: string, props?: table) Open another window.
---@field close fun() Close this window once update returns.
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
