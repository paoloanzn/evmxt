--[[
    Build approve and transfer operations for an ERC-20 token.

    Usage:

    local ERC20 = require("plugins.erc_20.erc20")
    local Chain = require("lua-lib.evm.chains").BASE
    local Token = require("lua-lib.evm.tokens").USDC[Chain]
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op
    local spender = "0x....."
    local recipient = "0x....."
    local amount = 500 * math.tointeger(10 ^ Token.decimals) -- 500 tokens, in base units

    send_op(Op.new("evm.call", ERC20.approve(spender, amount), Token.address))
    send_op(Op.new("evm.call", ERC20.transfer(recipient, amount), Token.address))
]]--

local Call = require("lua-lib.evm.call").Call

local M = {}

M.approve = Call.compile("approve", { "address", "uint256" })
M.transfer = Call.compile("transfer", { "address", "uint256" })

return M
