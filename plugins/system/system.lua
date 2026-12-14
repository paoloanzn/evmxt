--[[
    Build System Program instructions. Each instruction's data is a
    four-byte little-endian tag, then its arguments.

    Usage: send 0.001 SOL (1,000,000 lamports) from the wallet:

    local System = require("plugins.system.system")
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op

    local signature = send_op(Op.new("solana.call", {
        System.transfer(me, recipient, 1000000),
    }))
]]--

local Call = require("lua-lib.solana.call").Call

local M = {}
M.PROGRAM = "11111111111111111111111111111111"

local transfer = Call.compile("\2\0\0\0", { "u64" })

-- Move lamports from one wallet to another; from signs and pays.
function M.transfer(from, to, lamports)
    return { transfer(lamports), {
        program = M.PROGRAM,
        accounts = {
            { from, signer = true, writable = true },
            { to, writable = true },
        },
    } }
end

return M
