--[[
    Build Compute Budget instructions, which set how much compute a Solana
    transaction may use and what it pays per unit. Each instruction's data is
    a one-byte tag, then its value. It names no accounts.

    Usage: raise the limit and the price ahead of the transaction's calls:

    local Budget = require("plugins.compute_budget.compute_budget")
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op

    send_op(Op.new("solana.call", {
        Budget.setLimit(200000),
        Budget.setPrice(1000),
        -- the calls that need them
    }))
]]--

local Call = require("lua-lib.solana.call").Call

local M = {}
M.PROGRAM = "ComputeBudget111111111111111111111111111111"

local setLimit = Call.compile("\2", { "u32" })
local setPrice = Call.compile("\3", { "u64" })

-- The most compute units the transaction may use.
function M.setLimit(units)
    return { setLimit(units), { program = M.PROGRAM } }
end

-- The priority fee, in micro-lamports per compute unit.
function M.setPrice(microLamports)
    return { setPrice(microLamports), { program = M.PROGRAM } }
end

return M
