--[[
    How Hyperliquid's node checks a signed action, as the signed data that
    Call.compile takes (see lua-lib/hyperliquid/compiler.lua).

    L1 is for trading actions, such as orders and cancels: the signed struct
    is Agent, whose connectionId is the kernel's hash of the action, its
    nonce and its target, and whose source names the network.

    USER_DOMAIN is the domain of user-signed actions, such as transfers.
    Their signed struct is the action's own fields, so each Call writes its
    type; the action also carries the domain's chain ID as
    signatureChainId. Any chain ID is accepted; this is the one Hyperliquid's
    own SDK uses.

    local signing = require("lua-lib.hyperliquid.signing")
    local usdSend = Call.compile("usdSend", {
        "hyperliquidChain: network(Mainnet|Testnet)",
        "signatureChainId: string = 0x66eee",
        "destination: string", "amount: decimal", "time: nonce",
    }, {
        domain = signing.USER_DOMAIN,
        type = "HyperliquidTransaction:UsdSend(string hyperliquidChain,string destination,string amount,uint64 time)",
    })

    https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/signing
]]--

local M = {}

local ZERO_ADDRESS = "0x0000000000000000000000000000000000000000"

M.L1 = {
    domain = { name = "Exchange", version = "1", chainId = 1337, verifyingContract = ZERO_ADDRESS },
    type = "Agent(string source,bytes32 connectionId)",
    values = { source = "network(a|b)", connectionId = "action_hash" },
}

M.USER_DOMAIN = {
    name = "HyperliquidSignTransaction", version = "1", chainId = 0x66eee, verifyingContract = ZERO_ADDRESS,
}

return M
