--[[
    This module builds the widgets of a window's view and compiles them,
    so that each frame only supplies values while the kernel lays the view
    out and draws it without reading the widgets again.

    A view is a tree of plain tables, each with a kind. Ids, labels, options
    and other text are fixed when the view is compiled. What changes from
    frame to frame is a slot: the name of a field in the values passed with
    the view, such as value = "mid". Inside each, a slot may also be a
    number, naming a position in the current item of the list.

    compile runs once, when the window file loads. compiler.lua checks the
    tree and flattens it into a list of nodes, and the view extension packs
    those nodes into the form the kernel fills every frame. Errors name the
    widget by its path, at the line that compiled the view.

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

    Each widget takes these fields, where a quoted value names a slot:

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
]]--

local M = {}
local compiler = require("lua-lib.ui.compiler")

-- Load the native extension beside this module's directory.
local native = assert(package.loadlib(
    assert(debug.getinfo(1, "S").source:match("^@(.*/)")) .. "../extensions/extensions.so",
    "luaopen_view_native"))()

-- A constructor that marks a table of fields and children as a widget.
---@param kind string
---@return fun(t?: table): table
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

-- Fixed text from a string, or a table of fields such as { value = "slot" }.
---@param t string|table
---@return table
function M.text(t)
    if type(t) == "string" then
        return { kind = "text", text = t }
    end
    return widget("text")(t)
end

-- Repeat node once per item of the list in slot.
---@param slot string
---@param node table
---@return table
function M.each(slot, node)
    return { kind = "each", list = slot, node }
end

-- Show node only while slot is truthy.
---@param slot string
---@param node table
---@return table
function M.when(slot, node)
    return { kind = "when", cond = slot, node }
end

-- Compile a view once and return a function that pairs it with the values
-- for one frame, which is what a window's view returns.
---@param tree table
---@return fun(values: table): userdata, table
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
