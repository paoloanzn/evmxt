--[[
    The view compiler: turns a tree of widget tables (see view.lua) into a
    flat list of nodes, once, when a window file loads.

    A view goes through three steps:

    1. view.lua builds a tree of plain tables, one per widget.
    2. This compiler checks the tree and flattens it: each widget becomes
       one node, its children follow it, and its `size` counts the nodes
       of its subtree, itself included. Every error names the widget by
       its path, such as `view[2]`.
    3. The `view` extension packs the nodes into the fixed form the kernel
       fills with values every frame (kernel/ui/View.zig). It checks only
       what the kernel needs to read them safely.

    A node holds the same things for every kind, so the kernel needs no
    per-widget fields:

    kind      the widget kind
    size      nodes in its subtree, itself included
    id        the id its events carry
    text      fixed text: words, a label or a placeholder; or a list of
              strings: a select's options or a table's column titles
    value     the slot of its value, or of an each's or table's list
    flag      the slot that disables it, or that a when tests
    decimals  a number's decimals
    prefix    a number's or text's prefix
    suffix    a number's or text's suffix
    hint      a gap, a table's height or a spacer's size

    A slot is a field name of the values, or inside `each` a position in
    the current item.
]]--

local M = {}

-- Widget kinds, and the ones that hold children.
local KINDS = {
    column = true, row = true, text = true, number = true, button = true,
    input = true, toggle = true, select = true, table = true, spacer = true,
    separator = true, each = true, when = true,
}
local CONTAINERS = { column = true, row = true, each = true, when = true }

-- Widgets a person acts on: their events need an id.
local INTERACTIVE = { button = true, input = true, toggle = true, select = true }

-- Which widget field fills each node field, by kind; a kind not listed
-- has no fixed text, its value in `value`, its flag in `disabled` and
-- its hint in `gap`.
local TEXT = { text = "text", button = "label", toggle = "label", input = "placeholder" }
local TEXTS = { select = "options", table = "columns" }
local VALUE = { each = "list", table = "rows" }
local FLAG = { when = "cond" }
local HINT = { table = "height", spacer = "size" }

local function fail(path, message)
    error(path .. message, 0)
end

local function literal(widget, field, path)
    local value = rawget(widget, field)
    if value ~= nil and type(value) ~= "string" then
        fail(path, "." .. field .. " must be a string")
    end
    return value
end

local function texts(widget, field, path)
    local list = rawget(widget, field)
    if list == nil then return nil end
    if type(list) ~= "table" then fail(path, "." .. field .. " must be a list of strings") end
    for i = 1, #list do
        if type(rawget(list, i)) ~= "string" then fail(path, "." .. field .. " must be a list of strings") end
    end
    return list
end

local function slot(widget, field, path)
    local value = rawget(widget, field)
    if value == nil or type(value) == "string" or math.type(value) == "integer" and value >= 1 then
        return value
    end
    fail(path, "." .. field .. " must be a slot name or a position from 1")
end

local function number(widget, field, path)
    local value = rawget(widget, field)
    if value ~= nil and type(value) ~= "number" then fail(path, "." .. field .. " must be a number") end
    return value
end

local function compile(widget, path, nodes)
    if type(widget) ~= "table" then fail(path, " must be a table made by lua-lib.ui.view") end
    local kind = rawget(widget, "kind")
    if not KINDS[kind] then fail(path, " has no widget kind") end

    local node = {
        kind = kind,
        id = literal(widget, "id", path),
        value = slot(widget, VALUE[kind] or "value", path),
        flag = slot(widget, FLAG[kind] or "disabled", path),
        decimals = number(widget, "decimals", path),
        prefix = literal(widget, "prefix", path),
        suffix = literal(widget, "suffix", path),
        hint = number(widget, HINT[kind] or "gap", path),
    }
    if TEXT[kind] then node.text = literal(widget, TEXT[kind], path) end
    if TEXTS[kind] then node.text = texts(widget, TEXTS[kind], path) end

    if node.decimals ~= nil and (math.type(node.decimals) ~= "integer" or node.decimals < 0 or node.decimals > 18) then
        fail(path, ".decimals must be an integer from 0 to 18")
    end
    if INTERACTIVE[kind] and node.id == nil then fail(path, ": a " .. kind .. " needs an id") end
    if kind == "each" and node.value == nil then fail(path, ": each needs a list slot") end
    if kind == "when" and node.flag == nil then fail(path, ": when needs a cond slot") end

    local children = #widget
    if not CONTAINERS[kind] and children ~= 0 then fail(path, ": a " .. kind .. " has no children") end
    if (kind == "each" or kind == "when") and children ~= 1 then
        fail(path, ": " .. kind .. " takes exactly one child")
    end

    nodes[#nodes + 1] = node
    local first = #nodes
    for i = 1, children do
        compile(rawget(widget, i), path .. "[" .. i .. "]", nodes)
    end
    node.size = #nodes - first + 1
end

-- The flat nodes of the widget tree `tree`. An error names the widget.
function M.compile(tree)
    local nodes = {}
    compile(tree, "view", nodes)
    return nodes
end

return M
