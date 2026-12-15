# Transactions: once a wallet, chain ID, nonce and gas settings are in place,
# evm.call signs an EIP-1559 transaction, sends it with
# eth_sendRawTransaction and returns the node's transaction hash; each
# successful send advances the nonce. The expected signed bytes and hashes
# were produced independently with eth-account from the same inputs:
#   key   0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318
#   chain 8453, nonce 7 then 8, gas 150000, tip 1000000, max fee 1000000000,
#   value 0, to 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913,
#   data transfer(0x000000000000000000000000000000000000dEaD, 1000000)

: > no-rpc.jsonl
KEY=0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318
ADDRESS=0x2c7536e3605d9c16a7a3d7b1898e529396a65c23

# Lua that prepares every call prerequisite except those named in $skip.
write_program() {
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

write_program ''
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

write_program 'wallet nonce'
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x2105"}
RPC
expect_process 'T5.2: call without a wallet is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.call requires an active wallet
STDERR

write_program 'chain'
cat > rpc.jsonl <<RPC
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
RPC
expect_process 'T5.3: call without a chain ID is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.call requires chain ID
STDERR

write_program 'nonce'
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x2105"}
RPC
expect_process 'T5.4: call without a nonce is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.call requires a nonce
STDERR

write_program 'gas'
cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
RPC
expect_process 'T5.5: call without gas settings is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.call requires gas settings
STDERR

write_program ''
cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
{"method":"eth_sendRawTransaction","params":["*"],"error":{"code":-32000,"message":"insufficient funds"}}
RPC
expect_process 'T5.6: a transaction the node rejects stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: eth_sendRawTransaction RPC request failed
STDERR

cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
{"method":"eth_sendRawTransaction","params":["*"],"result":"0x1234"}
RPC
expect_process 'T5.7: a reply that is not a 32-byte hash is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: eth_sendRawTransaction returned an invalid transaction hash
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 5, data = "fast" }) end }
LUA
expect_process 'T5.8: set_gas requires a Gas object' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.set_gas requires a runtime context and a Gas object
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
(c) error: invalid Gas object storage
STDERR

# One transaction from a list of calls ---------------------------------------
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
(c) error: solana.call requires an active wallet
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"error":{"code":-32000,"message":"unavailable"}}
RPC
write_solana_program ''
expect_process 'T5.12: a failed blockhash request stops solana.call before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: getLatestBlockhash RPC request failed
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
{"method":"sendTransaction","params":["*",{"encoding":"base64"}],"error":{"code":-32002,"message":"Transaction simulation failed"}}
RPC
expect_process 'T5.13: a transaction the node rejects stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: sendTransaction RPC request failed
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
{"method":"sendTransaction","params":["*",{"encoding":"base64"}],"result":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC"}
RPC
expect_process 'T5.14: a reply that is not a 64-byte base58 signature is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: sendTransaction returned an invalid signature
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
(c) error: solana.call: only the active wallet can sign
STDERR

# Targets the kernel cannot read stop the program when the Op is sent.
for invalid in \
    'program:{ program = "0xdead" }:instruction #1: target.program must be a base58 public key' \
    'account key:{ program = "11111111111111111111111111111111", accounts = { { "0xdead" } } }:instruction #1: target.accounts[1][1] must be a base58 public key' \
    'flag:{ program = "11111111111111111111111111111111", accounts = { { "11111111111111111111111111111111", writable = 1 } } }:instruction #1: target.accounts[1].writable must be a boolean'
do
    rest=${invalid#*:}
    cat > program.lua <<LUA
local Call = require("lua-lib.solana.call").Call
local Op = require("lua-lib.ops").Op
local ping = Call.compile("\1", {})
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY"))
        coroutine.yield(Op.new("solana.call", { { ping(), ${rest%%:*} } }))
    end
}
LUA
    expect_process "T5.16: an unreadable target is rejected before any request (${invalid%%:*})" 1 \
        ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<STDOUT 3<<STDERR
STDOUT
(c) error: ${rest#*:}
STDERR
done

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return { main = function() coroutine.yield(Op.new("solana.call", {})) end }
LUA
expect_process 'T5.17: solana.call needs at least one call' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.call requires at least one { call, target } pair
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 13, data = "transfer" }) end }
LUA
expect_process 'T5.18: solana.call requires a list of { call, target } pairs' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.call requires a list of { call, target } pairs
STDERR

# One signed action over WebSocket ------------------------------------------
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
hl_post() {
    # shellcheck disable=SC2016 # "$1" is the mock's capture, not a shell variable.
    printf '{"message":{"method":"post","id":"*","request":{"type":"action","payload":{"action":%s,"nonce":%s,"signature":%s%s}}},"replies":[{"channel":"post","data":{"id":"$1","response":{"type":"action","payload":%s}}}]}\n' \
        "$1" "$2" "$3" "$4" "$5"
}
HL_OK='{"status":"ok","response":{"type":"order","data":{"statuses":[{"resting":{"oid":77}}]}}}'

write_hl_program '' 'print(show(send("hyperliquid.call", { buy, nil, nonce = 1700000000000 })))'
hl_post "$HL_ORDER" 1700000000000 \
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
hl_post "$HL_ORDER" 1700000000000 \
    '{"r":"0xea7126531dbb72861c3f1538c2e485e53913e271293d2da01d483ff8bc85777e","s":"0x4f28d32fc322da85dd2ee880c1f0e56763660e990ae6409dead60aa537d4e263","v":28}' \
    ',"vaultAddress":"0xabababababababababababababababababababab","expiresAfter":1700000060000' "$HL_OK" > rpc.jsonl
expect_process 'T5.20: a target vault and expiry are signed and sent with the action' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
{data={statuses={1={resting={oid=77}}}},type="order"}
STDOUT
STDERR

write_hl_program '' 'print(show(send("hyperliquid.call", { usdSend("0x0000000000000000000000000000000000000001", "1.50"), nonce = 1700000000000 })))'
hl_post '{"type":"usdSend","hyperliquidChain":"Mainnet","signatureChainId":"0x66eee","destination":"0x0000000000000000000000000000000000000001","amount":"1.5","time":1700000000000}' \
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
    hl_post "$HL_ORDER" 1700000000000 \
        '{"r":"0x48839c01b7eea71933a3647d3cb8cd82827a4f0f071e1b480f3a8eb54a9cbb27","s":"0x05d7be810faf9a5e7dde07bd33dd0f7e905cc58f89dec479d2aa4d620722e452","v":27}' \
        '' "$HL_OK"
    hl_post '{"type":"usdSend","hyperliquidChain":"Testnet","signatureChainId":"0x66eee","destination":"0x0000000000000000000000000000000000000001","amount":"1.5","time":1700000000000}' \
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
(c) error: hyperliquid.call: User or API Wallet $HL_ADDRESS does not exist.
STDERR

cat > rpc.jsonl <<'RPC'
{"message":{"method":"post","id":"*","request":"*"},"replies":[{"channel":"error","data":"Error parsing JSON into valid websocket request"}]}
RPC
expect_process 'T5.26: a request the server cannot read stops the program with its reason' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: hyperliquid.call: Error parsing JSON into valid websocket request
STDERR

cat > rpc.jsonl <<'RPC'
{"message":{"method":"post","id":"*","request":"*"},"close":true}
RPC
expect_process 'T5.27: a post left without a reply names its nonce, to resend safely' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: hyperliquid.call: no reply to nonce 1700000000000; resend with this nonce so that it is taken at most once
STDERR

write_hl_program skip 'send("hyperliquid.call", { buy })'
expect_process 'T5.28: hyperliquid.call without a wallet is refused before sending' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: hyperliquid.call requires an active wallet
STDERR

write_hl_program '' 'send("hyperliquid.call", { buy })'
expect_process 'T5.29: hyperliquid.call without a WebSocket URL is refused' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: hyperliquid.call requires a WebSocket URL
STDERR

# Requests the kernel cannot read stop the program when the Op is sent.
for invalid in \
    'vault:{ buy, { vault = "0x12" } }:target.vault must be a 0x address' \
    'expiry:{ buy, { expires_after = -1 } }:target.expires_after must be a positive Lua integer' \
    'target type:{ buy, "vault" }:target must be a table or nil' \
    'unsigned target:{ usdSend("0x0000000000000000000000000000000000000001", 1), { expires_after = 1 } }:a target is signed only through action_hash, which this Call'"'"'s signed data lacks' \
    'unsigned call:{ unsigned() }:hyperliquid.call requires a Call with signed data' \
    'small nonce:{ buy, nonce = 1700000000 }:nonce must be a time in milliseconds' \
    'not a call:{ "order" }:expected a Call table'
do
    rest=${invalid#*:}
    write_hl_program '' "send(\"hyperliquid.call\", ${rest%%:*})"
    expect_process "T5.30: an unreadable request is rejected before sending (${invalid%%:*})" 1 \
        ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<STDOUT 3<<STDERR
STDOUT
(c) error: ${rest#*:}
STDERR
done

# Plugins ---------------------------------------------------------------------
# Each action in plugins/hypercore_trading and plugins/hypercore_transfers is
# posted as the Python SDK builds it and signed as the SDK signs it
# (sign_l1_action, or its sign_*_action for a user-signed one), with HL_KEY
# and nonce 1700000000000. Actions the SDK has no method for (modify,
# twapOrder, twapCancel) follow the exchange's documentation. Each entry is
# name|Lua call|action|signature.
while IFS='|' read -r name call action signature <&5; do
    cat > program.lua <<LUA
local T = require("plugins.hypercore_trading.hypercore_trading")
local X = require("plugins.hypercore_transfers.hypercore_transfers")
local Op = require("lua-lib.ops").Op
return { main = function()
    coroutine.yield(Op.new("hyperliquid.set_wallet", "$HL_KEY"))
    print(coroutine.yield(Op.new("hyperliquid.call", { $call, nonce = 1700000000000 })).type)
end }
LUA
    hl_post "$action" 1700000000000 "$signature" '' '{"status":"ok","response":{"type":"default"}}' > rpc.jsonl
    expect_process "T5.31: a HyperCore plugin action is posted and signed as the SDK does ($name)" 0 \
        ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
default
STDOUT
STDERR
done 5<<'ACTIONS'
order|T.order({ { 0, true, "30000", "0.001", false, { { "Alo" } }, "0x00112233445566778899aabbccddeeff" }, { 1, false, "2000", "0.01", true, { false, { true, "1900", "sl" } } } }, "normalTpsl", { "0xcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd", 10 })|{"type":"order","orders":[{"a":0,"b":true,"p":"30000","s":"0.001","r":false,"t":{"limit":{"tif":"Alo"}},"c":"0x00112233445566778899aabbccddeeff"},{"a":1,"b":false,"p":"2000","s":"0.01","r":true,"t":{"trigger":{"isMarket":true,"triggerPx":"1900","tpsl":"sl"}}}],"grouping":"normalTpsl","builder":{"b":"0xcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd","f":10}}|{"r":"0xd22abd701f5cc0b255689c9a15dfbbd10c64e5b9bfdc87634ba5ead3cd0702e3","s":"0x653a9a8cd7185999a84e216ea5b8774fc47cce09d5febbf65548fe8527737274","v":27}
cancel|T.cancel({ { 0, 123456789012 } })|{"type":"cancel","cancels":[{"a":0,"o":123456789012}]}|{"r":"0x2b3c71a03e19cd3760cc8812f38b7214d83ea88bac5e8c40933e9d61a77c6c8b","s":"0x438e202b55b5a5728bb429bb33816c377bdab1d525acb3d2f68ffbf0c5d23f77","v":27}
cancelByCloid|T.cancelByCloid({ { 0, "0x00112233445566778899aabbccddeeff" } })|{"type":"cancelByCloid","cancels":[{"asset":0,"cloid":"0x00112233445566778899aabbccddeeff"}]}|{"r":"0x47c5bdd3bd656ab107f2ee39a21a0824207043356466f798804f42c706d25f42","s":"0x52aef75346b0ee465dd0338beb4c6017b65c059ddefea590e85cbc8b3a3c4e33","v":28}
modify|T.modify(123456789012, { 0, true, "30000", "0.001", false, { { "Alo" } }, "0x00112233445566778899aabbccddeeff" })|{"type":"modify","oid":123456789012,"order":{"a":0,"b":true,"p":"30000","s":"0.001","r":false,"t":{"limit":{"tif":"Alo"}},"c":"0x00112233445566778899aabbccddeeff"}}|{"r":"0x26996aaecce333571f2e004fa0a8d2b326905d90cc3215f74744adad413d38e1","s":"0x391deb6ff1a5eb49f3676b8e4816e18bf91f8702b4b127d48ce0bb6d4bf8cb55","v":28}
modifyByCloid|T.modifyByCloid("0x00112233445566778899aabbccddeeff", { 0, true, "30000", "0.001", false, { { "Alo" } }, "0x00112233445566778899aabbccddeeff" })|{"type":"modify","oid":"0x00112233445566778899aabbccddeeff","order":{"a":0,"b":true,"p":"30000","s":"0.001","r":false,"t":{"limit":{"tif":"Alo"}},"c":"0x00112233445566778899aabbccddeeff"}}|{"r":"0x7444b58907a70eab4bec0736a37b79618a7159d3c28be454f35091f0f160a4a1","s":"0x3efc223cbe5898420041bd2ff5ba07abf24dbc2a5ed82f41a5c65a366879d3bc","v":28}
batchModify|T.batchModify({ { 123456789012, { 0, true, "30000", "0.001", false, { { "Alo" } }, "0x00112233445566778899aabbccddeeff" } } })|{"type":"batchModify","modifies":[{"oid":123456789012,"order":{"a":0,"b":true,"p":"30000","s":"0.001","r":false,"t":{"limit":{"tif":"Alo"}},"c":"0x00112233445566778899aabbccddeeff"}}]}|{"r":"0x72e1a853e5fde0771bcf533204daafc3883d30d5ed1f67222666698cd0ceb7fe","s":"0x33658ceec3e06f6e8743b2a34f676d87800b022765a56cd9aee339edfdbdd844","v":27}
batchModifyByCloid|T.batchModifyByCloid({ { "0x00112233445566778899aabbccddeeff", { 0, true, "30000", "0.001", false, { { "Alo" } }, "0x00112233445566778899aabbccddeeff" } } })|{"type":"batchModify","modifies":[{"oid":"0x00112233445566778899aabbccddeeff","order":{"a":0,"b":true,"p":"30000","s":"0.001","r":false,"t":{"limit":{"tif":"Alo"}},"c":"0x00112233445566778899aabbccddeeff"}}]}|{"r":"0x605afa6718ae1a3c660cdcd5bbe117e7a4d8f878c98d5d620b9cdbfcafc16be4","s":"0x1cf442c5ccd2c686ee78b1e79a4ead6f005f2204b5bea1d541b873851d08ee6d","v":27}
scheduleCancel|T.scheduleCancel(1700000060000)|{"type":"scheduleCancel","time":1700000060000}|{"r":"0xbcd4bd0c7df8f6064c86bc6b08196f9a84f54d093af4a8228d937088e1e8e6f6","s":"0x009ad5f65c24f30c9fb081f32e0912dda6ecfa9e4c3c8bb3916af5feaeaead8b","v":27}
scheduleCancel unset|T.scheduleCancel(nil)|{"type":"scheduleCancel"}|{"r":"0x5af517b5f7703218248c32872bd8b9823b4edac58a6e2a2a99d7cf133440c92d","s":"0x4b2925552d3a39d8c88ab7d3c1983bb6c041242307a8625b378adf9510040555","v":28}
updateLeverage|T.updateLeverage(0, true, 5)|{"type":"updateLeverage","asset":0,"isCross":true,"leverage":5}|{"r":"0x55e97652574531f3ab0e059fc4dcae66dcb93121b6652f44b0e6c0674ae54a29","s":"0x0bebff59a60ef5683433b3231de2adcea2eacbf17d2f06141b3008413e1ae969","v":27}
updateIsolatedMargin|T.updateIsolatedMargin(0, true, -1500000)|{"type":"updateIsolatedMargin","asset":0,"isBuy":true,"ntli":-1500000}|{"r":"0xff8e5201ed431fbdb8155b4e3d66a579b4461cf3b4a647502ea34f031dd11313","s":"0x6be0a6b2b7edca7c081e055c0b940b857fcc7c53b7c6fa61c629e656c3f2ad94","v":28}
twapOrder|T.twapOrder({ 0, true, "0.01", false, 30, false })|{"type":"twapOrder","twap":{"a":0,"b":true,"s":"0.01","r":false,"m":30,"t":false}}|{"r":"0x0effcbd531b0701bbfbb63cdfa5427827854b9ef99926b6cb231c63684c6157d","s":"0x4aeb8410165f30b27ae227f9901cf805005aeebe006a1f4e3e67c8f84a58fe99","v":28}
twapCancel|T.twapCancel(0, 12345)|{"type":"twapCancel","a":0,"t":12345}|{"r":"0x762c730ab9f442c63b45b8d4dbfc3764322c5d7df8e16d0d92a163cb4576ee69","s":"0x5041536a73cd4b0e2b279a65098f6c113ce6aaa945d081b45f5901499ffe0d69","v":27}
noop|T.noop()|{"type":"noop"}|{"r":"0x330034527a84f76166e7091daec25b7ca4183b78991de03b81e86ee4e54b3d46","s":"0x1993c30621c94212f76ebe4b764ca7d43ef033ad18a52a1e138a360d9d95a723","v":27}
vaultTransfer|X.vaultTransfer("0xcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd", true, 1000000)|{"type":"vaultTransfer","vaultAddress":"0xcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd","isDeposit":true,"usd":1000000}|{"r":"0x1f3b6707ce42d765d3555765e4ce5dbe51f0ac6af810298eb7254a00bcb945d7","s":"0x2489c7a4a9bf28e8bbb1f16b9c6fe762cbba180042f66fcb06be8a94d59ee604","v":27}
subAccountTransfer|X.subAccountTransfer("0xcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd", false, 1000000)|{"type":"subAccountTransfer","subAccountUser":"0xcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd","isDeposit":false,"usd":1000000}|{"r":"0x97c69e7d00d4360a949eeb7cf51acfbb5a8f6a84fb8d80ed9d26dddd55a44df1","s":"0x05030b0796463ebff4767fb4ef67ec33e0dc204fb0bbed7d5bd57876c4a9696a","v":28}
usdSend|X.usdSend("0x0000000000000000000000000000000000000001", "1.5")|{"type":"usdSend","destination":"0x0000000000000000000000000000000000000001","amount":"1.5","time":1700000000000,"signatureChainId":"0x66eee","hyperliquidChain":"Mainnet"}|{"r":"0x5e71753cb2fe298123e9f799d57a998145d813ef07a8ecf1da9264ac8e5465f0","s":"0x12bfaa6e29f1938055ab3d2ffe3d7ac689ffacdb5711263bd6d3ddf2afe91aeb","v":27}
spotSend|X.spotSend("0x0000000000000000000000000000000000000001", "PURR:0xc4bf3f870c0e9465323c0b6ed28096c2", "2")|{"type":"spotSend","destination":"0x0000000000000000000000000000000000000001","token":"PURR:0xc4bf3f870c0e9465323c0b6ed28096c2","amount":"2","time":1700000000000,"signatureChainId":"0x66eee","hyperliquidChain":"Mainnet"}|{"r":"0x401ecd0fc158b5ddf603c7f39a9adb77a14cd092ad62e811523dbf6ff36e5c52","s":"0x0f64555525dcecb4482828686731d80d29ffd053952fea26f63fc2c0e1f72f3b","v":27}
withdraw3|X.withdraw3("0x0000000000000000000000000000000000000001", "2")|{"type":"withdraw3","destination":"0x0000000000000000000000000000000000000001","amount":"2","time":1700000000000,"signatureChainId":"0x66eee","hyperliquidChain":"Mainnet"}|{"r":"0xc986b3b1e3a2ebc1e79b73e1604ee22ebb3bfe390a54670eeb73cdff3c9e55e2","s":"0x24abc27fe1f4098c539081d7406115605cf2e89f9b5cf29b0078158a22240782","v":27}
usdClassTransfer|X.usdClassTransfer("1.0", true)|{"type":"usdClassTransfer","amount":"1.0","toPerp":true,"nonce":1700000000000,"signatureChainId":"0x66eee","hyperliquidChain":"Mainnet"}|{"r":"0x5b433a15c2f50ce75734844489d78a865e849d1ec7a22efa91fff1375d2f741d","s":"0x684dec06974c2324bb82535886a043a276e2bdec83cc678526ec526dbe657956","v":27}
sendAsset|X.sendAsset("0x0000000000000000000000000000000000000001", "", "spot", "USDC:0x6d1e7cde53ba9467b783cb7c530ce054", "1", "")|{"type":"sendAsset","destination":"0x0000000000000000000000000000000000000001","sourceDex":"","destinationDex":"spot","token":"USDC:0x6d1e7cde53ba9467b783cb7c530ce054","amount":"1","fromSubAccount":"","nonce":1700000000000,"signatureChainId":"0x66eee","hyperliquidChain":"Mainnet"}|{"r":"0x1ce213175f634525b4604234e01fa4cc43f0de6b90d54a0c400ce69048b6feb8","s":"0x48040563c9523c04c37a504bba1341d52a77836a60a1686fd98747b7f0a732cd","v":27}
approveAgent|X.approveAgent("0x00000000000000000000000000000000000000aa", "bot")|{"type":"approveAgent","agentAddress":"0x00000000000000000000000000000000000000aa","agentName":"bot","nonce":1700000000000,"signatureChainId":"0x66eee","hyperliquidChain":"Mainnet"}|{"r":"0x82ec6d9bb9611f5cb8c60752773fedf7dcb3e9b120aca5bac11da58110b1109e","s":"0x7312e76f5531ab3bd4498c74d1f06a8b252a393e38510a1f44ef1baf1479488b","v":27}
approveBuilderFee|X.approveBuilderFee("0.01%", "0xcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd")|{"type":"approveBuilderFee","maxFeeRate":"0.01%","builder":"0xcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd","nonce":1700000000000,"signatureChainId":"0x66eee","hyperliquidChain":"Mainnet"}|{"r":"0xc3f43d6cba96ed66f58d11aecb393e57169c75a8076335b07811d79c77894ce6","s":"0x3966aa8228923613a0c31dcfa5198b77c2a9074bdfe52dc1a14b55d676297c22","v":28}
ACTIONS
