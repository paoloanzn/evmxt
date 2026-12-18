--[[
    Widgets for a window's view, and the function that compiles them.

    A view is a tree of plain tables, each with a `kind`. Text, labels,
    ids and options are fixed when the view is compiled. What changes from
    frame to frame is a slot: the name of a field in the values passed
    with the view each frame, such as `value = "mid"`. Inside `each`, a slot
    may be a number: the field of the current list item.

    compile runs once, when the window file loads: compiler.lua flattens
    the tree into a list of nodes, and the `view` extension packs them for
    the kernel. Each frame, `view(state)` returns the compiled view called
    with its values, and the kernel lays it out and draws it without
    reading the tree again.

    Usage: build a view once, then fill it from the state each frame:
    local v = require("lua-lib.ui.view")
    local ticket = v.compile(v.column {
        v.text("Ticket"),
        v.number { value = "mid", decimals = 2, prefix = "$" },
        v.input { id = "size", placeholder = "Size", value = "size" },
        v.button { id = "send", label = "Send", disabled = "busy" },
        v.each("orders", v.row { v.text { value = 1 }, v.button { id = "cancel", label = "x" } }),
    })
    function window.view(state)
        return ticket({ mid = state.mid, size = state.size, busy = state.busy, orders = state.orders })
    end

    Widgets and their fields (slots in quotes name a value):
    column, row       children; gap
    text              text, or value = "slot"; prefix, suffix
    number            value = "slot"; decimals, prefix, suffix
    button            id, label; disabled = "slot"
    input             id, placeholder, value = "slot"; disabled = "slot"
    toggle            id, label, value = "slot"; disabled = "slot"
    select            id, options, value = "slot" (the chosen option)
    table             columns, rows = "slot" (a list of lists); height
    spacer            size
    separator
    each(slot, node)  node once per item of the list in slot
    when(slot, node)  node only while slot is truthy

    A click on a widget inside `each` names the item: the event's `index`.
]]--

local M = {}

local function widget(kind)
    return function(t)
        t = t or {}
        t.kind = kind
        return t
    end
end

M.column = widget("column")
M.row = widget("row")
M.number = widget("number")
M.button = widget("button")
M.input = widget("input")
M.toggle = widget("toggle")
M.select = widget("select")
M.table = widget("table")
M.spacer = widget("spacer")
M.separator = widget("separator")

-- text("fixed") or text { value = "slot" }
function M.text(t)
    if type(t) == "string" then
        return { kind = "text", text = t }
    end
    return widget("text")(t)
end

function M.each(slot, node)
    return { kind = "each", list = slot, node }
end

function M.when(slot, node)
    return { kind = "when", cond = slot, node }
end

local compiler = require("lua-lib.ui.compiler")
local native = assert(package.loadlib(
    assert(debug.getinfo(1, "S").source:match("^@(.*/)")) .. "../extensions/extensions.so",
    "luaopen_view_native"))()

-- Compile a view once; call the result with the values for a frame. An
-- error names the widget, at the line that compiled the view.
function M.compile(tree)
    local ok, nodes = pcall(compiler.compile, tree)
    if not ok then error(nodes, 2) end
    local packed, compiled = pcall(native.pack, nodes)
    if not packed then error(compiled, 2) end
    return function(values)
        if type(values) ~= "table" then error("a view takes a table of values", 2) end
        return compiled, values
    end
end

return M
