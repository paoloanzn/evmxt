--[[
    This module defines (1) the list of supported operations
    that can be encoded in Lua and ran by the kernel, (2) the
    Op object, and (3) the functions that send Ops to the kernel.

    Each chain's operations are named "<chain>.<operation>", such as
    "evm.call" or "solana.get_balance"; the kernel runs each on its chain.
    The Op object contains the operation's name, dispatch index, and
    operation's raw data, and an optional destination for calls.

    Usage: wrap a Call in an operation:
    local Call = require("lua-lib.call").Call
    local Op = require("lua-lib.ops").Op
    local batch = Call.compile("batch", { "(bool,uint256[])[]" })
    local op = Op.new("evm.call", batch({ { true, { 1, 2 } }, { false, { 3 } } }), token)
    local wallet = Op.new("evm.wallet_create")

    send_op hands an Op to the kernel and waits for its result, while
    async_send_op returns a Promise at once, which resolve_op later turns
    into the result. The kernel copies each Op when it is sent and runs Ops
    one at a time in the order they were sent, while main keeps going, so
    each Op sees the settings left by the Ops sent before it.

    Running send_op will always first run every Op that is still queued.

    Usage: send an Op and wait for it, or queue it and resolve it later:
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op
    local async_send_op, resolve_op = ops.async_send_op, ops.resolve_op
    local chain_id = send_op(Op.new("evm.get_chain_id"))
    local wallet_promise = async_send_op(Op.new("evm.wallet_create"))
    local wallet = resolve_op(wallet_promise)

    To execute without submitting a transaction, use evm.eth_call:
    local balanceOf = Call.compile("balanceOf", { "address" })
    local op = Op.new("evm.eth_call", balanceOf(owner), token)
    local result = send_op(op)

    evm.eth_call returns raw 0x result data from latest state, including "0x" when
    the result is empty. It uses the active wallet's address as sender if set.
    It does not need a wallet, chain ID, nonce or gas setup, and leaves those
    settings unchanged. The node supplies the default gas limit for execution.
    The evm.call operation submits a signed transaction and returns its hash.

    On Solana, solana.send_transaction signs a Transaction of instructions
    (lua-lib/transaction.lua) with the active wallet and returns its signature:
    local Transaction = require("lua-lib.transaction").Transaction
    send_op(Op.new("solana.set_wallet", secret_key_base58))
    local signature = send_op(Op.new("solana.send_transaction", Transaction.new({
        { program_id = program, accounts = { { pubkey = account, signer = false, writable = true } }, data = bytes },
    })))
]]--

local M = {}

-- Each definition contains { operation name, payload class/type name or nil, index,
-- true if it takes a destination or nil }. `zig build` writes the table from
-- the chains' Machines (kernel/evm/Machine.zig, kernel/solana/Machine.zig):
-- add operations there.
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
    assert(to == nil or operation[op][4],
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

---@class Promise
---@field promise integer The Op's position in the kernel queue, from 1.
local Promise = {}

-- Send an Op to the kernel and wait for its result
---@param op Op
---@return any
function M.send_op(op)
    return coroutine.yield(op)
end

-- Queue an Op in the kernel without waiting for it
---@param op Op
---@return Promise
function M.async_send_op(op)
    return setmetatable(coroutine.yield({ async = op }), Promise)
end

-- Wait for a queued Op and return its result
---@param promise Promise
---@return any
function M.resolve_op(promise)
    assert(getmetatable(promise) == Promise, "Invalid promise")
    return coroutine.yield(promise)
end

M.Op = Op

return M
