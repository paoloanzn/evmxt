# Transactions: each chain's call operation signs with the active wallet,
# sends, and returns what the node answers. evm.call sends one EIP-1559
# transaction, solana.call one transaction holding a list of calls, and
# hyperliquid.call one action posted over WebSocket. Missing prerequisites,
# unreadable requests and rejected sends stop the program.

: > no-rpc.jsonl

# evm.call signs an EIP-1559 transaction, sends it with
# eth_sendRawTransaction and returns the node's transaction hash; each
# successful send advances the nonce. The expected signed bytes and hashes
# come from eth-account, from these inputs:
#   key   KEY
#   chain 8453, nonce 7 then 8, gas 150000, tip 1000000, max fee 1000000000,
#   value 0, to 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913,
#   data transfer(0x000000000000000000000000000000000000dEaD, 1000000)
KEY=0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318
ADDRESS=0x2c7536e3605d9c16a7a3d7b1898e529396a65c23

# Lua that prepares every evm.call prerequisite except those named in $1.
write_evm_program() {
    skip=$1
    cat > program.lua <<LUA
local Call = require("lua-lib.evm.call").Call
local Gas = require("lua-lib.evm.gas").Gas
local Op = require("lua-lib.ops").Op
local transfer = Call.compile("transfer", { "address", "uint256" })
local skip = "$skip"
local function send(op) return coroutine.yield(op) end
return {
    main = function()
        if not skip:find("wallet") then send(Op.new("evm.set_wallet", "$KEY")) end
        if not skip:find("chain") then send(Op.new("evm.get_chain_id", nil)) end
        if not skip:find("nonce") then send(Op.new("evm.get_nonce", nil)) end
        if not skip:find("gas") then
            send(Op.new("evm.set_gas", Gas.new({ gas_limit = 150000,
                max_priority_fee_per_gas = 1000000, max_fee_per_gas = "0x3b9aca00" })))
        end
        local call = transfer("0x000000000000000000000000000000000000dEaD", 1000000)
        local token = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"
        print(send(Op.new("evm.call", call, token)))
        print(send(Op.new("evm.call", call, token)))
    end
}
LUA
}


# solana.call signs one legacy transaction holding its { call, target } pairs
# in order, with the active wallet as fee payer and only signer and a fresh
# getLatestBlockhash, sends it with sendTransaction and returns the node's
# signature. The expected transactions and signatures come from solders
# (Message.new_with_blockhash, Transaction) and the instruction data from
# borsh-construct, from these inputs:
#   key        Keypair.from_seed(32 bytes of 0x01) = SOL_ADDRESS
#   blockhash  32 bytes of 0xbb, then 32 bytes of 0xcc
#   first      System transfer of 1000000 lamports to RECIPIENT (32 x 0x11),
#              Compute Budget limit 200000 and price 1000, SPL Token
#              transferChecked of 1000000 with 6 decimals from SOURCE
#              (32 x 0x22) to DEST (32 x 0x33), mint MINT (32 x 0x04), owner
#              the wallet
#   second     the same System transfer alone
# solders sorts accounts by key within each signer and writable group, and
# the protocol leaves that order free, so the keys are chosen with their
# first use already in that order.
SOL_KEY=2AXDGYSE4f2sz7tvMMzyHvUfcoJmxudvdhBcmiUSo6iuCXagjUCKEQF21awZnUGxmwD4m9vGXuC3qieHXJQHAcT
SOL_ADDRESS=AKnL4NNf3DGWZJS6cPknBuEGnVsV4A4m5tgebLHaRSZ9

# Lua that sends both transactions, preparing a wallet unless $1 is "skip".
write_solana_program() {
    cat > program.lua <<LUA
local Call = require("lua-lib.solana.call").Call
local Op = require("lua-lib.ops").Op
local me = "$SOL_ADDRESS"
local system = "11111111111111111111111111111111"
local budget = "ComputeBudget111111111111111111111111111111"
local token = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"
local recipient = "29d2S7vB453rNYFdR5Ycwt7y9haRT5fwVwL9zTmBhfV2"
local source = "3JF3sEqM796hk5WFqA6EtmEwJQ9quALszsfJyvXNQKy3"
local destination = "4Ss5JMkXAD9Z7cktFEdrqeMuT6jGMF1pVozTyPHZ6zT4"
local mint = "GgBaCs3NCBuZN12kCJgAW63ydqohFkHEdfdEXBPzLHq"
local transfer = Call.compile("\2\0\0\0", { "u64" })
local setLimit = Call.compile("\2", { "u32" })
local setPrice = Call.compile("\3", { "u64" })
local transferChecked = Call.compile("\12", { "u64", "u8" })
local pay = { transfer(1000000), { program = system, accounts = {
    { me, signer = true, writable = true }, { recipient, writable = true } } } }
return {
    main = function()
        if "$1" ~= "skip" then coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY")) end
        print(coroutine.yield(Op.new("solana.call", {
            pay,
            { setLimit(200000), { program = budget } },
            { setPrice(1000), { program = budget } },
            { transferChecked(1000000, 6), { program = token, accounts = {
                { source, writable = true }, { mint },
                { destination, writable = true }, { me, signer = true } } } },
        })))
        print(coroutine.yield(Op.new("solana.call", { pay })))
    end
}
LUA
}

# hyperliquid.call signs one action with the active wallet and posts it with
# its nonce and signature; the reply's response comes back as Lua values. A
# Call signs as the EIP-712 typed data it names: an order with signing.L1,
# over the hash of its MessagePack, nonce, vault and expiry; a transfer over
# its own fields. Expected signatures come from the Hyperliquid Python SDK
# (sign_l1_action, sign_user_signed_action with USD_SEND_SIGN_TYPES), with:
#   key    HL_KEY = 32 bytes of 0x11 (address HL_ADDRESS)
#   order  asset 0, buy 0.1 at 30000, limit Gtc, no reduce-only, grouping na
#   nonce  1700000000000; expiry 1700000060000; vault 20 bytes of 0xab
#   usdSend 1.5 to 0x...01
# The SDK writes r and s without leading zeros; the kernel writes all 64
# digits, which the server reads as the same numbers.
HL_KEY=0x1111111111111111111111111111111111111111111111111111111111111111
HL_ADDRESS=0x19e7e376e7c213b7e7e7e46cc70a5dd086daff2a
HL_ORDER='{"type":"order","orders":[{"a":0,"b":true,"p":"30000","s":"0.1","r":false,"t":{"limit":{"tif":"Gtc"}}}],"grouping":"na"}'
# The reply payload of an order the exchange accepted.
HL_OK='{"status":"ok","response":{"type":"order","data":{"statuses":[{"resting":{"oid":77}}]}}}'

# Lua that sets HL_KEY unless $1 is "skip", then runs the Lua in $2 with
# send, show (Lua values as text, keys sorted), order (the compiled order
# Call), buy (one call of it), usdSend and unsigned (a Call without signed
# data).
write_hl_program() {
    cat > program.lua <<LUA
local Call = require("lua-lib.hyperliquid.call").Call
local signing = require("lua-lib.hyperliquid.signing")
local Op = require("lua-lib.ops").Op
local function send(name, data) return coroutine.yield(Op.new(name, data)) end
local function show(value)
    if type(value) ~= "table" then return type(value) == "string" and string.format("%q", value) or tostring(value) end
    local keys, parts = {}, {}
    for key in pairs(value) do keys[#keys + 1] = key end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for _, key in ipairs(keys) do parts[#parts + 1] = tostring(key) .. "=" .. show(value[key]) end
    return "{" .. table.concat(parts, ",") .. "}"
end
local order = Call.compile("order", {
    "orders: {a: uint, b: bool, p: decimal, s: decimal, r: bool,"
        .. " t: {limit: {tif: string}?, trigger: {isMarket: bool, triggerPx: decimal, tpsl: string}?},"
        .. " c: hex16?}[]",
    "grouping: string",
    "builder: {b: address, f: uint}?",
}, signing.L1)
local usdSend = Call.compile("usdSend", {
    "hyperliquidChain: network(Mainnet|Testnet)",
    "signatureChainId: string = 0x66eee",
    "destination: string", "amount: decimal", "time: nonce",
}, {
    domain = signing.USER_DOMAIN,
    type = "HyperliquidTransaction:UsdSend(string hyperliquidChain,string destination,string amount,uint64 time)",
})
local unsigned = Call.compile("noop", {})
local buy = order({ { 0, true, "30000", "0.1", false, { { "Gtc" } } } }, "na", nil)
return {
    main = function()
        if "$1" ~= "skip" then send("hyperliquid.set_wallet", "$HL_KEY") end
        $2
    end
}
LUA
}

# The exchange posting an action $1 with nonce $2 and signature $3 (r, s, v),
# with extra payload fields $4, answered by the reply payload $5.
action_exchange() {
    # shellcheck disable=SC2016 # "$1" is the mock's capture, not a shell variable.
    printf '{"message":{"method":"post","id":"*","request":{"type":"action","payload":{"action":%s,"nonce":%s,"signature":%s%s}}},"replies":[{"channel":"post","data":{"id":"$1","response":{"type":"action","payload":%s}}}]}\n' \
        "$1" "$2" "$3" "$4" "$5"
}

write_evm_program ''
cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
{"method":"eth_sendRawTransaction","params":["0x02f8b182210507830f4240843b9aca00830249f094833589fcd6edb6e08f4c7c32d4f71b54bda0291380b844a9059cbb000000000000000000000000000000000000000000000000000000000000dead00000000000000000000000000000000000000000000000000000000000f4240c080a014a64084e81f820ac50670243117e9fd982eb0d6d146e4939ca3164010f531c1a021079af7776c0f57eeda1816169c4edbed14f81ae78a28ff51aa8c9751032d3e"],"result":"0x3238822f4bec668456f3e3c247cb600c43a5f5f6b9a5677bc39947324ce381d8"}
{"method":"eth_sendRawTransaction","params":["0x02f8b182210508830f4240843b9aca00830249f094833589fcd6edb6e08f4c7c32d4f71b54bda0291380b844a9059cbb000000000000000000000000000000000000000000000000000000000000dead00000000000000000000000000000000000000000000000000000000000f4240c080a065fa4e157e3110c5bb25ebf45fb8a798dcc6b0b054f2a7729be0e99d61986c7ca0714c4ff4075430baf96f0a3609d72e0bce792b8b79e29ee4cae45aa9634fc688"],"result":"0xe6a205403aed9e1ade647bc00a09f88932bab029cf278158784e881bc43f7d94"}
RPC
expect_process 'T5.1: call signs an EIP-1559 transfer, returns its hash and advances the nonce' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
0x3238822f4bec668456f3e3c247cb600c43a5f5f6b9a5677bc39947324ce381d8
0xe6a205403aed9e1ade647bc00a09f88932bab029cf278158784e881bc43f7d94
STDOUT
STDERR

write_evm_program 'wallet nonce'
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x2105"}
RPC
expect_process 'T5.2: call without a wallet is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: evm.call requires an active wallet
STDERR

write_evm_program 'chain'
cat > rpc.jsonl <<RPC
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
RPC
expect_process 'T5.3: call without a chain ID is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: evm.call requires chain ID
STDERR

write_evm_program 'nonce'
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x2105"}
RPC
expect_process 'T5.4: call without a nonce is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: evm.call requires a nonce
STDERR

write_evm_program 'gas'
cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
RPC
expect_process 'T5.5: call without gas settings is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: evm.call requires gas settings
STDERR

write_evm_program ''
cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
{"method":"eth_sendRawTransaction","params":["*"],"error":{"code":-32000,"message":"insufficient funds"}}
RPC
expect_process 'T5.6: a transaction the node rejects stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: eth_sendRawTransaction RPC request failed
STDERR

cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
{"method":"eth_sendRawTransaction","params":["*"],"result":"0x1234"}
RPC
expect_process 'T5.7: a reply that is not a 32-byte hash is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: eth_sendRawTransaction returned an invalid transaction hash
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 5, data = "fast" }) end }
LUA
expect_process 'T5.8: set_gas requires a Gas object' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: evm.set_gas requires a runtime context and a Gas object
STDERR

cat > program.lua <<'LUA'
return {
    main = function()
        coroutine.yield({ index = 5, data = { gas_limit = 21000,
            max_priority_fee_per_gas = "1", max_fee_per_gas = "2" } })
    end
}
LUA
expect_process 'T5.9: set_gas rejects fees that are not 32 raw bytes' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: invalid Gas object storage
STDERR

write_solana_program ''
cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
{"method":"sendTransaction","params":["AaU8/4LP+RXc7LE3Ylb2gCanFS5B9UH8VjHj06XqjltzO30lmSP5msh89BBOeGop33hIlxGKhNqT1voUy6cPNw0BAAQIiojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1wRERERERERERERERERERERERERERERERERERERERERESIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAMGRm/lIRcy/+ytunLDm+e8jOW7xfcSayxDmzpAAAAABAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQG3fbh12Whk9nL4UbO63msHLSF7V9bN5E6jPWFfv8Aqbu7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7BAQCAAEMAgAAAEBCDwAAAAAABQAFAkANAwAFAAkD6AMAAAAAAAAHBAIGAwAKDEBCDwAAAAAABg==",{"encoding":"base64"}],"result":"4JcTGNeEowjNt3GByWsw3kXq1ezWmqHU32AexJWp8TMq6m4fTfM5jXSMyBbheVhqYQpAcVoJNjyesQ2tCF11EuHN"}
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":2},"value":{"blockhash":"EnTJCS15dqbDTU2XywYSMaScoPv4Py4GzExrtY9DQxoD","lastValidBlockHeight":152}}}
{"method":"sendTransaction","params":["AbG9b7p6/uGI/BT9NRIdTrzity0GngfVr4gMA4436+Eq9zCCyuHYSP44pDU3+i/iaEx1K46JzI6udQhh5HZkJAcBAAEDiojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1wREREREREREREREREREREREREREREREREREREREREREQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMwBAgIAAQwCAAAAQEIPAAAAAAA=",{"encoding":"base64"}],"result":"4Z7HNJZsaLUyvaNHyBn52uKxmyJkmCJvDfU89pEueRyBq3uGgjuEUKUH6xvkxj1dyFLEPvX4TukF3rQ8H5xBfDnv"}
RPC
expect_process 'T5.10: a list of calls is signed as one transaction against a fresh blockhash each time' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
4JcTGNeEowjNt3GByWsw3kXq1ezWmqHU32AexJWp8TMq6m4fTfM5jXSMyBbheVhqYQpAcVoJNjyesQ2tCF11EuHN
4Z7HNJZsaLUyvaNHyBn52uKxmyJkmCJvDfU89pEueRyBq3uGgjuEUKUH6xvkxj1dyFLEPvX4TukF3rQ8H5xBfDnv
STDOUT
STDERR

write_solana_program skip
expect_process 'T5.11: solana.call without a wallet is refused before any request' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: solana.call requires an active wallet
STDERR

write_solana_program ''
cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"error":{"code":-32000,"message":"unavailable"}}
RPC
expect_process 'T5.12: a failed blockhash request stops solana.call before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: getLatestBlockhash RPC request failed
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
{"method":"sendTransaction","params":["*",{"encoding":"base64"}],"error":{"code":-32002,"message":"Transaction simulation failed"}}
RPC
expect_process 'T5.13: a transaction the node rejects stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: sendTransaction RPC request failed
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
{"method":"sendTransaction","params":["*",{"encoding":"base64"}],"result":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC"}
RPC
expect_process 'T5.14: a reply that is not a 64-byte base58 signature is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: sendTransaction returned an invalid signature
STDERR

cat > program.lua <<LUA
local Call = require("lua-lib.solana.call").Call
local Op = require("lua-lib.ops").Op
local ping = Call.compile("\1", {})
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY"))
        coroutine.yield(Op.new("solana.call", {
            { ping(), { program = "11111111111111111111111111111111", accounts = {
                { "29d2S7vB453rNYFdR5Ycwt7y9haRT5fwVwL9zTmBhfV2", signer = true } } } },
        }))
    end
}
LUA
cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
RPC
expect_process 'T5.15: an account other than the active wallet cannot sign' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: solana.call: only the active wallet can sign
STDERR

# Targets the kernel cannot read stop the program when the Op is sent. Each
# line is name|Lua target|message.
while IFS='|' read -r name target message <&5; do
    cat > program.lua <<LUA
local Call = require("lua-lib.solana.call").Call
local Op = require("lua-lib.ops").Op
local ping = Call.compile("\1", {})
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY"))
        coroutine.yield(Op.new("solana.call", { { ping(), $target } }))
    end
}
LUA
    expect_process "T5.16: an unreadable target is rejected before any request ($name)" 1 \
        ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<STDOUT 3<<STDERR
STDOUT
stx: error: $message
STDERR
done 5<<'TARGETS'
program|{ program = "0xdead" }|instruction #1: target.program must be a base58 public key
account key|{ program = "11111111111111111111111111111111", accounts = { { "0xdead" } } }|instruction #1: target.accounts[1][1] must be a base58 public key
flag|{ program = "11111111111111111111111111111111", accounts = { { "11111111111111111111111111111111", writable = 1 } } }|instruction #1: target.accounts[1].writable must be a boolean
TARGETS

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return { main = function() coroutine.yield(Op.new("solana.call", {})) end }
LUA
expect_process 'T5.17: solana.call needs at least one call' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: solana.call requires at least one { call, target } pair
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 13, data = "transfer" }) end }
LUA
expect_process 'T5.18: solana.call requires a list of { call, target } pairs' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: solana.call requires a list of { call, target } pairs
STDERR

write_hl_program '' 'print(show(send("hyperliquid.call", { buy, nil, nonce = 1700000000000 })))'
action_exchange "$HL_ORDER" 1700000000000 \
    '{"r":"0x91d9635b2f88ce56ecd9f3dcccb260e082f803d92355d565dcc3490727fdff89","s":"0x4f4cb23727ac502db8d79f04119227f0977ce61c584e115c822969efad134f59","v":27}' \
    '' "$HL_OK" > rpc.jsonl
expect_process 'T5.19: an order is signed as an L1 action and its response returned as JSON' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
{data={statuses={1={resting={oid=77}}}},type="order"}
STDOUT
STDERR

write_hl_program '' 'print(show(send("hyperliquid.call", { buy,
            { vault = "0xABABABABABABABABABABABABABABABABABABABAB", expires_after = 1700000060000 },
            nonce = 1700000000000 })))'
action_exchange "$HL_ORDER" 1700000000000 \
    '{"r":"0xea7126531dbb72861c3f1538c2e485e53913e271293d2da01d483ff8bc85777e","s":"0x4f28d32fc322da85dd2ee880c1f0e56763660e990ae6409dead60aa537d4e263","v":28}' \
    ',"vaultAddress":"0xabababababababababababababababababababab","expiresAfter":1700000060000' "$HL_OK" > rpc.jsonl
expect_process 'T5.20: a target vault and expiry are signed and sent with the action' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
{data={statuses={1={resting={oid=77}}}},type="order"}
STDOUT
STDERR

write_hl_program '' 'print(show(send("hyperliquid.call", { usdSend("0x0000000000000000000000000000000000000001", "1.50"), nonce = 1700000000000 })))'
action_exchange '{"type":"usdSend","hyperliquidChain":"Mainnet","signatureChainId":"0x66eee","destination":"0x0000000000000000000000000000000000000001","amount":"1.5","time":1700000000000}' \
    1700000000000 \
    '{"r":"0x5e71753cb2fe298123e9f799d57a998145d813ef07a8ecf1da9264ac8e5465f0","s":"0x12bfaa6e29f1938055ab3d2ffe3d7ac689ffacdb5711263bd6d3ddf2afe91aeb","v":27}' \
    '' '{"status":"ok","response":{"type":"default"}}' > rpc.jsonl
expect_process 'T5.21: a transfer is signed as EIP-712 typed data of its fields, its nonce as its time' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
{type="default"}
STDOUT
STDERR

# On testnet, network fields take their testnet text: Agent's source is "b"
# and usdSend's hyperliquidChain is "Testnet".
write_hl_program '' 'print(show(send("hyperliquid.call", { buy, nonce = 1700000000000 })))
        print(show(send("hyperliquid.call", { usdSend("0x0000000000000000000000000000000000000001", "1.50"), nonce = 1700000000000 })))'
{
    action_exchange "$HL_ORDER" 1700000000000 \
        '{"r":"0x48839c01b7eea71933a3647d3cb8cd82827a4f0f071e1b480f3a8eb54a9cbb27","s":"0x05d7be810faf9a5e7dde07bd33dd0f7e905cc58f89dec479d2aa4d620722e452","v":27}' \
        '' "$HL_OK"
    action_exchange '{"type":"usdSend","hyperliquidChain":"Testnet","signatureChainId":"0x66eee","destination":"0x0000000000000000000000000000000000000001","amount":"1.5","time":1700000000000}' \
        1700000000000 \
        '{"r":"0xd18a1469f1f9a7573a0d5fc57348b378bee66881fb52eec86b77dc9040aa9cd2","s":"0x03f8af96bd5cc24e6de90496fb9ca6ecd4c9f8c94f866f5da8ab45bcd4063e19","v":28}' \
        '' '{"status":"ok","response":{"type":"default"}}'
} > rpc.jsonl
cp config.lua default-config.lua
printf '%s\n' 'global_config = { hyperliquid = { ws_url = os.getenv("WS_URL"), testnet = true } }' > config.lua
expect_process 'T5.22: testnet = true fills network fields with their testnet text' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
{data={statuses={1={resting={oid=77}}}},type="order"}
{type="default"}
STDOUT
STDERR
cp default-config.lua config.lua

# Without a nonce, the kernel takes the time in milliseconds, kept above the
# last nonce. The mock answers each post with the nonce it received.
write_hl_program '' 'local first = send("hyperliquid.call", { buy })
        local second = send("hyperliquid.call", { buy, nonce = math.tointeger(tonumber(first)) })
        local third = send("hyperliquid.call", { buy })
        local now = os.time() * 1000
        print(math.abs(first - now) < 60000, second == first, third > first)'
for _ in 1 2 3; do
    cat <<'RPC'
{"message":{"method":"post","id":"*","request":{"type":"action","payload":{"action":"*","nonce":"*","signature":"*"}}},"replies":[{"channel":"post","data":{"id":"$1","response":{"type":"action","payload":{"status":"ok","response":"$3"}}}}]}
RPC
done > rpc.jsonl
expect_process 'T5.23: without a nonce, each action takes the time, above the last nonce used' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
true	true	true
STDOUT
STDERR

write_hl_program '' 'print(show(send("hyperliquid.call", { buy, nonce = 1700000000000 })))'
cat > rpc.jsonl <<'RPC'
{"message":{"method":"post","id":"*","request":"*"},"replies":[{"channel":"pong"},{"channel":"post","data":{"id":0,"response":{"type":"action","payload":{"status":"err","response":"stale"}}}},{"channel":"post","data":{"id":"$1","response":{"type":"action","payload":{"status":"ok","response":{"type":"order"}}}}}]}
RPC
expect_process 'T5.24: other channels and replies to other posts are skipped' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
{type="order"}
STDOUT
STDERR

cat > rpc.jsonl <<RPC
{"message":{"method":"post","id":"*","request":"*"},"replies":[{"channel":"post","data":{"id":"\$1","response":{"type":"action","payload":{"status":"err","response":"User or API Wallet $HL_ADDRESS does not exist."}}}}]}
RPC
expect_process 'T5.25: an action the server refuses stops the program with its reason' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<STDOUT 3<<STDERR
STDOUT
stx: error: hyperliquid.call: User or API Wallet $HL_ADDRESS does not exist.
STDERR

cat > rpc.jsonl <<'RPC'
{"message":{"method":"post","id":"*","request":"*"},"replies":[{"channel":"error","data":"Error parsing JSON into valid websocket request"}]}
RPC
expect_process 'T5.26: a request the server cannot read stops the program with its reason' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: hyperliquid.call: Error parsing JSON into valid websocket request
STDERR

cat > rpc.jsonl <<'RPC'
{"message":{"method":"post","id":"*","request":"*"},"close":true}
RPC
expect_process 'T5.27: a post left without a reply names its nonce, to resend safely' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: hyperliquid.call: no reply to nonce 1700000000000; resend with this nonce so that it is taken at most once
STDERR

write_hl_program skip 'send("hyperliquid.call", { buy })'
expect_process 'T5.28: hyperliquid.call without a wallet is refused before sending' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: hyperliquid.call requires an active wallet
STDERR

write_hl_program '' 'send("hyperliquid.call", { buy })'
expect_process 'T5.29: hyperliquid.call without a WebSocket URL is refused' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: hyperliquid.call requires a WebSocket URL
STDERR

# Requests the kernel cannot read stop the program when the Op is sent. Each
# line is name|Lua data|message.
while IFS='|' read -r name data message <&5; do
    write_hl_program '' "send(\"hyperliquid.call\", $data)"
    expect_process "T5.30: an unreadable request is rejected before sending ($name)" 1 \
        ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<STDOUT 3<<STDERR
STDOUT
stx: error: $message
STDERR
done 5<<'REQUESTS'
vault|{ buy, { vault = "0x12" } }|target.vault must be a 0x address
expiry|{ buy, { expires_after = -1 } }|target.expires_after must be a positive Lua integer
target type|{ buy, "vault" }|target must be a table or nil
unsigned target|{ usdSend("0x0000000000000000000000000000000000000001", 1), { expires_after = 1 } }|a target is signed only through action_hash, which this Call's signed data lacks
unsigned call|{ unsigned() }|hyperliquid.call requires a Call with signed data
small nonce|{ buy, nonce = 1700000000 }|nonce must be a time in milliseconds
not a call|{ "order" }|expected a Call table
REQUESTS
