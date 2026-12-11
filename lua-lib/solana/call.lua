--[[
    This module defines the Solana Call: the data of one instruction, which
    the kernel encodes as the compiled prefix followed by the argument values
    in Borsh (see lua-lib/solana/compiler.lua).

    Call.compile takes the prefix and the argument types once, at program
    startup, so each later call only supplies positional values. An option
    argument may be nil; every other argument is required.

    Where a call goes is not part of it. solana.call takes a list of
    { call, target } pairs and runs them in order in one transaction. A
    target names the program and the accounts the instruction uses, each a
    base58 public key with its writable and signer flags (false when left
    out). Only the active wallet signs, so only its account can be a signer.

    Usage: compile SPL Token's transfer_checked (tag 12, then the amount and
    the mint's decimals), then send one call of it:

    local Call = require("lua-lib.solana.call").Call
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op
    local transferChecked = Call.compile("\12", { "u64", "u8" })
    local signature = send_op(Op.new("solana.call", {
        { transferChecked(1000000, 6), {
            program = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA",
            accounts = {
                { source, writable = true },
                { mint },
                { destination, writable = true },
                { owner, signer = true },
            },
        } },
    }))
]]--

local M = {}
local compiler = require("lua-lib.solana.compiler")
local BORSH = compiler.BORSH

---@class SolanaCall
---@field prefix string Raw bytes the data starts with.
---@field params table[] Shared compiled type descriptors.
---@field values table Positional argument values.
local Call = {}
Call.__index = Call

local CompiledCall = {}

function CompiledCall:__call(...)
    local count = #self.params
    assert(select("#", ...) == count, "Incorrect argument count")
    local values = { ... }
    for i = 1, count do
        assert(values[i] ~= nil or self.params[i].kind == BORSH.OPTION, "Missing argument #" .. i)
    end

    return setmetatable({
        prefix = self.prefix,
        params = self.params,
        values = values,
    }, Call)
end

-- Compile a reusable, callable definition without values or a target.
---@param prefix string
---@param types string[]
---@return table
function Call.compile(prefix, types)
    return setmetatable(compiler.compile(prefix, types), CompiledCall)
end

M.Call = Call
M.BORSH = BORSH

return M
