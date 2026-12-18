--[[
    This module handles the work behind view.compile by turning a tree of
    widget tables into a flat list of nodes, which the view extension then
    packs into the form the kernel fills with values every frame.

    The compiler walks the tree once, checking each widget's fields and
    children, and gives every widget one node followed by the nodes of its
    children. A node's size counts the nodes of its subtree, itself
    included, so the kernel can step over a subtree without reading it.
    Every error names the widget by its path, such as view[1][2].

    Nodes hold the same fields for every kind, so each widget field is moved
    to the node field it fills: a button's label and an input's placeholder
    become its text, an each's list and a table's rows become its value, and
    a when's cond becomes its flag. The kernel reads only nodes, and the view
    extension checks only what the kernel needs to read them safely, so the
    rules that make a view sensible are all here.

    A slot is the name of a field in the values passed with the view each
    frame or, inside each, a position in the current item of the list.
]]--

local M = {}

---@class ViewNode
---@field kind string Widget kind.
---@field size integer Nodes in its subtree, itself included.
---@field id string|nil Id its events carry.
---@field text string|string[]|nil Fixed text, or a select's options or a table's column titles.
---@field value string|integer|nil Slot of its value, or of an each's or table's list.
---@field flag string|integer|nil Slot that disables it, or that a when tests.
---@field decimals integer|nil Digits a number shows after the point.
---@field prefix string|nil Text shown before its value.
---@field suffix string|nil Text shown after its value.
---@field hint number|nil Gap, table height or spacer size.

-- Widget kinds, and the ones that hold children.
local KINDS = {
    column = true, row = true, text = true, number = true, button = true,
    input = true, toggle = true, select = true, table = true, spacer = true,
    separator = true, each = true, when = true,
}
local CONTAINERS = { column = true, row = true, each = true, when = true }

-- Widgets a person acts on, whose events need an id.
local INTERACTIVE = { button = true, input = true, toggle = true, select = true }

-- The widget field that fills each node field, by kind. A kind that is
-- missing has no fixed text, and takes its value from value, its flag from
-- disabled and its hint from gap.
local TEXT = { text = "text", button = "label", toggle = "label", input = "placeholder" }
local TEXTS = { select = "options", table = "columns" }
local VALUE = { each = "list", table = "rows" }
local FLAG = { when = "cond" }
local HINT = { table = "height", spacer = "size" }

-- Raise an error naming the widget at path, without a position: view.compile
-- adds the line that compiled the view.
---@param path string
---@param message string
local function fail(path, message)
    error(path .. message, 0)
end

-- Read a field that must be a fixed string, if present.
---@param widget table
---@param field string
---@param path string
---@return string|nil
local function literal(widget, field, path)
    local value = rawget(widget, field)
    if value ~= nil and type(value) ~= "string" then
        fail(path, "." .. field .. " must be a string")
    end
    return value
end

-- Read a field that must be a list of fixed strings, if present.
---@param widget table
---@param field string
---@param path string
---@return string[]|nil
local function texts(widget, field, path)
    local list = rawget(widget, field)
    if list == nil then return nil end
    if type(list) ~= "table" then fail(path, "." .. field .. " must be a list of strings") end
    for i = 1, #list do
        if type(rawget(list, i)) ~= "string" then fail(path, "." .. field .. " must be a list of strings") end
    end
    return list
end

-- Read a field that must be a slot, if present.
---@param widget table
---@param field string
---@param path string
---@return string|integer|nil
local function slot(widget, field, path)
    local value = rawget(widget, field)
    if value == nil or type(value) == "string" or math.type(value) == "integer" and value >= 1 then
        return value
    end
    fail(path, "." .. field .. " must be a slot name or a position from 1")
end

-- Read a field that must be a number, if present.
---@param widget table
---@param field string
---@param path string
---@return number|nil
local function number(widget, field, path)
    local value = rawget(widget, field)
    if value ~= nil and type(value) ~= "number" then fail(path, "." .. field .. " must be a number") end
    return value
end

-- Append the nodes of widget and its children to nodes.
---@param widget table
---@param path string
---@param nodes ViewNode[]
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

-- Compile a widget tree into its flat list of nodes.
---@param tree table
---@return ViewNode[]
function M.compile(tree)
    local nodes = {}
    compile(tree, "view", nodes)
    return nodes
end

return M
