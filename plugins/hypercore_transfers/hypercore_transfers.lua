--[[
    Build HyperCore transfers and approvals. Send one with hyperliquid.call.
    Most are signed by the user as EIP-712 typed data of their own fields,
    each with the exchange's type below; the kernel fills hyperliquidChain
    and the nonce, and those take no target. vaultTransfer and
    subAccountTransfer are L1 actions.

    Values are positional, in the order of each Call's fields below, minus
    the fields the kernel fills (hyperliquidChain, signatureChainId and
    nonce fields). Amounts are decimals such as "1.5" in the token's units;
    usd is USDC in units of 10^-6. A spot token is "NAME:0x<token id>", as
    spotMeta lists it.

    Usage: send 1.5 USDC to another account's perp balance:

    local Transfers = require("plugins.hypercore_transfers.hypercore_transfers")
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op

    send_op(Op.new("hyperliquid.call", {
        Transfers.usdSend("0x0000000000000000000000000000000000000001", "1.5"),
    }))

    https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/exchange-endpoint
]]--

local Call = require("lua-lib.hyperliquid.call").Call
local signing = require("lua-lib.hyperliquid.signing")

local M = {}

-- USDC between accounts' perp balances.
M.usdSend = Call.compile("usdSend", {
    "hyperliquidChain: network(Mainnet|Testnet)", "signatureChainId: string = 0x66eee",
    "destination: string", "amount: decimal", "time: nonce",
}, {
    domain = signing.USER_DOMAIN,
    type = "HyperliquidTransaction:UsdSend(string hyperliquidChain,string destination,string amount,uint64 time)",
})

-- A spot token between accounts' spot balances.
M.spotSend = Call.compile("spotSend", {
    "hyperliquidChain: network(Mainnet|Testnet)", "signatureChainId: string = 0x66eee",
    "destination: string", "token: string", "amount: decimal", "time: nonce",
}, {
    domain = signing.USER_DOMAIN,
    type = "HyperliquidTransaction:SpotSend(string hyperliquidChain,string destination,string token,string amount,uint64 time)",
})

-- USDC out to the destination's address on Arbitrum.
M.withdraw3 = Call.compile("withdraw3", {
    "hyperliquidChain: network(Mainnet|Testnet)", "signatureChainId: string = 0x66eee",
    "destination: string", "amount: decimal", "time: nonce",
}, {
    domain = signing.USER_DOMAIN,
    type = "HyperliquidTransaction:Withdraw(string hyperliquidChain,string destination,string amount,uint64 time)",
})

-- USDC between one's own spot and perp balances. amount is text, so that a
-- sub-account can add " subaccount:0x<its address>".
M.usdClassTransfer = Call.compile("usdClassTransfer", {
    "hyperliquidChain: network(Mainnet|Testnet)", "signatureChainId: string = 0x66eee",
    "amount: string", "toPerp: bool", "nonce: nonce",
}, {
    domain = signing.USER_DOMAIN,
    type = "HyperliquidTransaction:UsdClassTransfer(string hyperliquidChain,string amount,bool toPerp,uint64 nonce)",
})

-- A token between dexes ("" is the first perp dex, "spot" the spot one)
-- and accounts; fromSubAccount is a sub-account's address or "".
M.sendAsset = Call.compile("sendAsset", {
    "hyperliquidChain: network(Mainnet|Testnet)", "signatureChainId: string = 0x66eee",
    "destination: string", "sourceDex: string", "destinationDex: string", "token: string",
    "amount: decimal", "fromSubAccount: string", "nonce: nonce",
}, {
    domain = signing.USER_DOMAIN,
    type = "HyperliquidTransaction:SendAsset(string hyperliquidChain,string destination,string sourceDex,"
        .. "string destinationDex,string token,string amount,string fromSubAccount,uint64 nonce)",
})

-- Let an agent key trade for this account; set it with
-- hyperliquid.set_wallet to trade with it. A new agent of the same name
-- replaces the old one.
M.approveAgent = Call.compile("approveAgent", {
    "hyperliquidChain: network(Mainnet|Testnet)", "signatureChainId: string = 0x66eee",
    "agentAddress: address", "agentName: string", "nonce: nonce",
}, {
    domain = signing.USER_DOMAIN,
    type = "HyperliquidTransaction:ApproveAgent(string hyperliquidChain,address agentAddress,string agentName,uint64 nonce)",
})

-- Let a builder charge up to maxFeeRate, a percentage such as "0.01%".
M.approveBuilderFee = Call.compile("approveBuilderFee", {
    "hyperliquidChain: network(Mainnet|Testnet)", "signatureChainId: string = 0x66eee",
    "maxFeeRate: string", "builder: address", "nonce: nonce",
}, {
    domain = signing.USER_DOMAIN,
    type = "HyperliquidTransaction:ApproveBuilderFee(string hyperliquidChain,string maxFeeRate,address builder,uint64 nonce)",
})

-- USDC into (isDeposit) or out of a vault or a sub-account.
M.vaultTransfer = Call.compile("vaultTransfer", {
    "vaultAddress: address", "isDeposit: bool", "usd: uint",
}, signing.L1)
M.subAccountTransfer = Call.compile("subAccountTransfer", {
    "subAccountUser: address", "isDeposit: bool", "usd: uint",
}, signing.L1)

return M
