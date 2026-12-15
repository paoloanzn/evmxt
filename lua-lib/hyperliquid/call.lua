--[[
    This module defines the Hyperliquid Call: one action, which the kernel
    encodes as a map of the action's type followed by its fields (see
    lua-lib/hyperliquid/compiler.lua), then signs and sends, or sends as a
    read.

    Call.compile takes the action type, its fields and, for an action that
    is signed, its signed data (see lua-lib/hyperliquid/signing.lua), once,
    at program startup. Each later call only supplies positional values, one
    per field but nonce, network and constant fields, which are filled for
    it. An optional field may be nil; every other field is required.

    Nested values follow the same rule: a map's value is a positional table
    of its fields, and an array's is a positional table of its elements. A
    map may stop before trailing optional fields, and an optional field
    given as false is left out, so a map never needs a hole. A decimal is a
    string such as "0.25" or a Lua integer, and is sent without leading or
    trailing zeros; hex is "0x" text in either case, sent in lowercase.

    Where a call goes is not part of it. hyperliquid.call takes a signed
    call as { call, target, nonce = <ms> }. A target, which may be nil,
    names whose account the action is for and until when the server may
    take it: { vault = <address>, expires_after = <ms> }, both optional; it
    needs signed data over action_hash. The nonce defaults to the time in
    milliseconds, kept above the last one used; giving one resends a signed
    action exactly, so the server takes it at most once. hyperliquid.info
    takes a read as { call }. Both return the server's answer as Lua tables.

    Usage: compile a limit order and a read of the order book, then send
    the order (asset 0, buy 0.1 at 30000, good until cancelled):

    local Call = require("lua-lib.hyperliquid.call").Call
    local signing = require("lua-lib.hyperliquid.signing")
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op
    local order = Call.compile("order", {
        "orders: {a: uint, b: bool, p: decimal, s: decimal, r: bool,"
            .. " t: {limit: {tif: string}?, trigger: {isMarket: bool,"
            .. " triggerPx: decimal, tpsl: string}?}, c: hex16?}[]",
        "grouping: string",
        "builder: {b: address, f: uint}?",
    }, signing.L1)
    local l2Book = Call.compile("l2Book", { "coin: string" })
    local response = send_op(Op.new("hyperliquid.call", {
        order({ { 0, true, "30000", "0.1", false, { { "Gtc" } } } }, "na", nil),
    }))
    local book = send_op(Op.new("hyperliquid.info", { l2Book("BTC") }))
]]--

local M = {}
local compiler = require("lua-lib.hyperliquid.compiler")
local KIND = compiler.KIND

---@class HyperliquidCall
---@field prefix string The action's type.
---@field params table[] Shared compiled field descriptors.
---@field values table Positional field values; nil where the kernel fills one.
---@field signature table|nil The compiled signed data of a signed call.
local Call = {}
Call.__index = Call

local CompiledCall = {}

function CompiledCall:__call(...)
    local params = self.params
    local values, given = {}, 0
    for i = 1, #params do
        local field = params[i]
        if field.fixed then
            values[i] = field.constant
        elseif field.type.kind ~= KIND.NONCE and field.type.kind ~= KIND.NETWORK then
            given = given + 1
            local value = select(given, ...)
            assert(value ~= nil or field.optional, "Missing field: " .. field.name)
            values[i] = value
        end
    end
    assert(select("#", ...) == given, "Incorrect argument count")

    return setmetatable({
        prefix = self.prefix,
        params = params,
        values = values,
        signature = self.signature,
    }, Call)
end

-- Compile a reusable, callable definition without values or a target.
---@param action_type string
---@param fields string[]
---@param signing? table Signed data, as in lua-lib/hyperliquid/signing.lua; nil for a read.
---@return table
function Call.compile(action_type, fields, signing)
    return setmetatable(compiler.compile(action_type, fields, signing), CompiledCall)
end

M.Call = Call
M.KIND = KIND

return M
