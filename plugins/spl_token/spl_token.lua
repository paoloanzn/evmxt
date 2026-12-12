--[[
    Build SPL Token transfers. Each instruction's data is a one-byte tag,
    then its arguments. Token accounts, not wallets, hold tokens: source and
    destination are token accounts, and owner is the wallet that owns source.

    Usage: send 1 USDC (6 decimals) from the wallet's USDC account:

    local Token = require("plugins.spl_token.spl_token")
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op

    local signature = send_op(Op.new("solana.call", {
        Token.transferChecked(myUsdc, USDC_MINT, theirUsdc, me, 1000000, 6),
    }))
]]--

local Call = require("lua-lib.solana.call").Call

local M = {}
M.PROGRAM = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"

local transfer = Call.compile("\3", { "u64" })
local transferChecked = Call.compile("\12", { "u64", "u8" })

-- Move amount base units from source to destination.
function M.transfer(source, destination, owner, amount)
    return { transfer(amount), {
        program = M.PROGRAM,
        accounts = {
            { source, writable = true },
            { destination, writable = true },
            { owner, signer = true },
        },
    } }
end

-- Like transfer, but the program checks the mint and its decimals too.
function M.transferChecked(source, mint, destination, owner, amount, decimals)
    return { transferChecked(amount, decimals), {
        program = M.PROGRAM,
        accounts = {
            { source, writable = true },
            { mint },
            { destination, writable = true },
            { owner, signer = true },
        },
    } }
end

return M
