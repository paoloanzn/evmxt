--[[
    This module defines the Hyperliquid Call: one action, which the kernel
    encodes as a map of the action's type followed by its fields (see
    lua-lib/hyperliquid/compiler.lua), signs and sends.

    Call.compile takes the action type and its fields once, at program
    startup, so each later call only supplies positional values, one per
    field but nonce fields, which the kernel fills. An optional field may be
    nil; every other field is required.

    Nested values follow the same rule: a map's value is a positional table
    of its fields, and an array's is a positional table of its elements. A
    map may stop before trailing optional fields, and an optional field
    given as false is left out, so a map never needs a hole. A decimal is a
    string such as "0.25" or a Lua integer, and is sent without trailing
    zeros; hex is "0x" text in either case, sent in lowercase.

    Where a call goes is not part of it. hyperliquid.call takes
    { call, target, nonce = <ms> }. A target, which may be nil, names whose
    account the action is for and until when the server may take it:
    { vault = <address>, expires_after = <ms> }, both optional; vault is a
    vault or subaccount the active wallet trades for. The nonce defaults to
    the time in milliseconds, kept above the last one used; giving one
    resends a signed action exactly, so the server takes it at most once.

    Usage: compile a limit order and a USD transfer, then send the order
    (asset 0, buy 0.1 at 30000, good until cancelled):

    local Call = require("lua-lib.hyperliquid.call").Call
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op
    local order = Call.compile("order", {
        "orders: {a: uint, b: bool, p: decimal, s: decimal, r: bool,"
            .. " t: {limit: {tif: string}?, trigger: {isMarket: bool,"
            .. " triggerPx: decimal, tpsl: string}?}, c: hex16?}[]",
        "grouping: string",
        "builder: {b: address, f: uint}?",
    })
    local usdSend = Call.compile("usdSend",
        { "destination: string", "amount: decimal", "time: nonce" },
        "HyperliquidTransaction:UsdSend")
    local response = send_op(Op.new("hyperliquid.call", {
        order({ { 0, true, "30000", "0.1", false, { { "Gtc" } } } }, "na", nil),
    }))
]]--

local M = {}
local compiler = require("lua-lib.hyperliquid.compiler")
local KIND = compiler.KIND

---@class HyperliquidCall
---@field prefix string The action's type.
---@field params table[] Shared compiled field descriptors.
---@field values table Positional field values; nil at nonce fields.
---@field eip712 string|nil The EIP-712 type of a user-signed action.
local Call = {}
Call.__index = Call

local CompiledCall = {}

function CompiledCall:__call(...)
    local params = self.params
    local values, given = {}, 0
    for i = 1, #params do
        if params[i].type.kind ~= KIND.NONCE then
            given = given + 1
            local value = select(given, ...)
            assert(value ~= nil or params[i].optional, "Missing field: " .. params[i].name)
            values[i] = value
        end
    end
    assert(select("#", ...) == given, "Incorrect argument count")

    return setmetatable({
        prefix = self.prefix,
        params = params,
        values = values,
        eip712 = self.eip712,
    }, Call)
end

-- Compile a reusable, callable definition without values or a target.
---@param action_type string
---@param fields string[]
---@param primary_type? string EIP-712 primary type of a user-signed action.
---@return table
function Call.compile(action_type, fields, primary_type)
    return setmetatable(compiler.compile(action_type, fields, primary_type), CompiledCall)
end

M.Call = Call
M.KIND = KIND

return M
