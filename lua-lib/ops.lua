--[[
    This module defines (1) the list of supported operations
    that can be encoded in Lua and ran by the kernel, and
    (2) the Op object.

    The Op object contains the operation's name, dispatch index, and
    operation's raw data, and an optional destination for calls.

    Usage: wrap a Call in an operation:
    local Call = require("lua-lib.call").Call
    local Op = require("lua-lib.ops").Op
    local batch = Call.compile("batch", { "(bool,uint256[])[]" })
    local op = Op.new("call", batch({ { true, { 1, 2 } }, { false, { 3 } } }), token)
    local wallet = Op.new("wallet_create")

    To execute without submitting a transaction, use eth_call:
    local balanceOf = Call.compile("balanceOf", { "address" })
    local op = Op.new("eth_call", balanceOf(owner), token)
    local result = coroutine.yield(op)

    eth_call returns raw 0x result data from latest state, including "0x" when
    the result is empty. It uses the active wallet's address as sender if set.
    It does not need a wallet, chain ID, nonce or gas setup, and leaves those
    settings unchanged. The node supplies the default gas limit for execution.
    The existing call operation submits a signed transaction and returns its hash.
]]--

local M = {}

-- Each definition contains { operation name, payload class/type name or nil, index }.
-- `zig build` writes the table from kernel/protocol.zig: add operations there.
local operation = require("lua-lib.protocol")

---@class Op
---@field type string
---@field index integer Zero-based kernel dispatch index.
---@field data any
---@field to string|nil Destination address for call operations.
local Op = {}
Op.__index = Op

---@param op string
---@return boolean
local function isValidOpType(op)
    return type(op) == "string" and operation[op] ~= nil
end

---@param op string
---@param data any
---@return boolean
local function isValidOpData(op, data)
    local payloadClass = operation[op][2]
    if payloadClass == nil then
        return data == nil
    end
    if type(payloadClass) == "string" then
        return type(data) == payloadClass
    end
    return type(data) == "table" and getmetatable(data) == payloadClass
end

-- Runtime validation for Op objects
---@param op string
---@param data any
---@param to? string
---@return Op
function Op.new(op, data, to)
    assert(isValidOpType(op), "Invalid operation: " .. tostring(op))
    assert(isValidOpData(op, data), "Invalid data for operation: " .. op)
    assert(to == nil or op == "call" or op == "eth_call",
        "Only call operations accept a destination")
    assert(to == nil or (type(to) == "string" and #to == 42
        and to:match("^0x[0-9a-fA-F]+$")), "Invalid destination address")
    return setmetatable({
        type = op,
        index = operation[op][3],
        data = data,
        to = to
    }, Op)
end

M.Op = Op

return M
