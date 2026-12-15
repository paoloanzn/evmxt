# Wallets: wallet_create returns a fresh key pair, set_wallet makes a private
# key the active signer. The active address is observable only through the
# RPC requests that use it, so those cases check what the mock node receives.
# Each chain keeps its own wallet. Expected secp256k1 addresses come from
# eth-account, Ed25519 ones from solders and Hyperliquid signatures from its
# Python SDK, not from evmxt.

: > no-rpc.jsonl
KEY=0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318
# eth-account: address of $KEY, and of private key 1.
ADDRESS=0x2c7536e3605d9c16a7a3d7b1898e529396a65c23
KEY_ONE_ADDRESS=0x7e5f4552091a69125d5dfcb7b8c2659029395bdf

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return {
    main = function()
        local wallet = coroutine.yield(Op.new("evm.wallet_create", nil))
        for _, field in ipairs({ { "private_key", 66 }, { "public_key", 130 }, { "address", 42 } }) do
            local value = wallet[field[1]]
            print(field[1], type(value) == "string" and #value == field[2]
                and value:match("^0x[0-9a-f]+$") ~= nil)
        end
    end
}
LUA
expect_process 'T3.1: wallet_create returns lowercase 0x hex key, public key and address' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
private_key	true
public_key	true
address	true
STDOUT
STDERR

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return {
    main = function()
        local a = coroutine.yield(Op.new("evm.wallet_create", nil))
        local b = coroutine.yield(Op.new("evm.wallet_create", nil))
        print(a.private_key ~= b.private_key, a.address ~= b.address)
    end
}
LUA
expect_process 'T3.2: each wallet_create returns a new wallet' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
true	true
STDOUT
STDERR

cat > program.lua <<'LUA'
local Call = require("lua-lib.evm.call").Call
local Op = require("lua-lib.ops").Op
local ping = Call.compile("ping", {})
return {
    main = function()
        local wallet = coroutine.yield(Op.new("evm.wallet_create", nil))
        print(coroutine.yield(Op.new("evm.set_wallet", wallet.private_key)))
        local sender = coroutine.yield(Op.new("evm.eth_call", ping(),
            "0x000000000000000000000000000000000000dead"))
        print(sender == wallet.address)
    end
}
LUA
# The mock replies with the sender it received, so main can compare it.
cat > rpc.jsonl <<'RPC'
{"method":"eth_call","params":[{"to":"0x000000000000000000000000000000000000dead","data":"0x5c36b186","from":"*"},"latest"],"result":"$1"}
RPC
expect_process 'T3.3: a created private key controls the created address' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
true
true
STDOUT
STDERR

cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        print(coroutine.yield(Op.new("evm.set_wallet", "$KEY")))
        print(coroutine.yield(Op.new("evm.get_nonce", nil)))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
RPC
expect_process 'T3.4: set_wallet returns true and makes its address active' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
true
7
STDOUT
STDERR

cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        coroutine.yield(Op.new("evm.set_wallet", "$KEY"))
        coroutine.yield(Op.new("evm.set_wallet", "0x" .. string.rep("0", 63) .. "1"))
        print(coroutine.yield(Op.new("evm.get_nonce", nil)))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"eth_getTransactionCount","params":["$KEY_ONE_ADDRESS","pending"],"result":"0x0"}
RPC
expect_process 'T3.5: a later set_wallet replaces the active wallet' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
0
STDOUT
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 1, data = "seed" }) print("unreachable") end }
LUA
expect_process 'T3.6: wallet_create refuses a payload' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.wallet_create does not accept data
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 3, data = 42 }) print("unreachable") end }
LUA
expect_process 'T3.7: set_wallet requires a string key' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.set_wallet requires a private_key
STDERR

for invalid in \
    'short:0x1234' \
    'non-hex:0x'"$(printf 'zz%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32)" \
    'zero:0x0000000000000000000000000000000000000000000000000000000000000000' \
    'curve-order:0xfffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141'
do
    cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        coroutine.yield(Op.new("evm.set_wallet", "${invalid#*:}"))
        print("unreachable")
    end
}
LUA
    expect_process "T3.8: set_wallet rejects an invalid key (${invalid%%:*})" 1 \
        ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: invalid private_key or failed address derivation
STDERR
done

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return { main = function() print(coroutine.yield(Op.new("evm.get_nonce", nil))) end }
LUA
expect_process 'T3.9: get_nonce without a wallet returns -1 and sends no request' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
-1
STDOUT
STDERR

# Ed25519 wallets ------------------------------------------------------------
# solana.* keys are 64-byte secret keys (seed, then public key) in base58, and
# the address is the public key. Expected addresses and keys come from solders:
#   SOL_KEY  Keypair.from_seed(32 bytes of 0x01), SOL_KEY2 from 32 bytes of 0x02
#   SOL_MISMATCH  the seed of SOL_KEY followed by the public key of SOL_KEY2
SOL_KEY=2AXDGYSE4f2sz7tvMMzyHvUfcoJmxudvdhBcmiUSo6iuCXagjUCKEQF21awZnUGxmwD4m9vGXuC3qieHXJQHAcT
SOL_ADDRESS=AKnL4NNf3DGWZJS6cPknBuEGnVsV4A4m5tgebLHaRSZ9
SOL_KEY2=3L3RY5sT8K4kyEnqhizwaqxLEbcYvpGrGPNEYRwtbCSdSvvMAJawwEEPE3NhshFbVUqmvDV74Ct4vo7MEu7yxJX
SOL_ADDRESS2=9hSR6S7WPtxmTojgo6GG3k4yDPecgJY292j7xrsUGWBu
SOL_MISMATCH=2AXDGYSE4f2sz7tvMMzyHvUfcoJmxudvdhBcmiUSo6itaBfioD3fv6VvWtXkUykpcmuVew3tgNT6ym7f3tJ8EFD
# A valid 64-byte signature for the mock to reply with.
SOL_SIGNATURE=4Z7HNJZsaLUyvaNHyBn52uKxmyJkmCJvDfU89pEueRyBq3uGgjuEUKUH6xvkxj1dyFLEPvX4TukF3rQ8H5xBfDnv

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
local ALPHABET = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

-- The bytes base58 text stands for, or nil if it is not base58.
local function base58(text)
    local digits = {} -- base 256, least significant first
    for i = 1, #text do
        local carry = ALPHABET:find(text:sub(i, i), 1, true)
        if not carry then return nil end
        carry = carry - 1
        for j = 1, #digits do
            carry = carry + digits[j] * 58
            digits[j] = carry % 256
            carry = carry // 256
        end
        while carry > 0 do
            digits[#digits + 1] = carry % 256
            carry = carry // 256
        end
    end
    for i = 1, #text do -- each leading "1" is a zero byte
        if text:sub(i, i) ~= "1" then break end
        digits[#digits + 1] = 0
    end
    local bytes = {}
    for i = #digits, 1, -1 do bytes[#bytes + 1] = string.char(digits[i]) end
    return table.concat(bytes)
end

return {
    main = function()
        local wallet = coroutine.yield(Op.new("solana.wallet_create", nil))
        local key, address = base58(wallet.private_key), base58(wallet.address)
        print("private_key", key ~= nil and #key == 64)
        print("address", address ~= nil and #address == 32)
        print("public half", key ~= nil and key:sub(33) == address)
    end
}
LUA
expect_process 'T3.10: solana.wallet_create returns a base58 64-byte key ending with its 32-byte address' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
private_key	true
address	true
public half	true
STDOUT
STDERR

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return {
    main = function()
        local a = coroutine.yield(Op.new("solana.wallet_create", nil))
        local b = coroutine.yield(Op.new("solana.wallet_create", nil))
        print(a.private_key ~= b.private_key, a.address ~= b.address)
    end
}
LUA
expect_process 'T3.11: each solana.wallet_create returns a new wallet' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
true	true
STDOUT
STDERR

# Only the active wallet may sign, so naming the created address as a signer
# succeeds only if the created key is the one signing.
cat > program.lua <<'LUA'
local Call = require("lua-lib.solana.call").Call
local Op = require("lua-lib.ops").Op
local ping = Call.compile("\1", {})
return {
    main = function()
        local wallet = coroutine.yield(Op.new("solana.wallet_create", nil))
        print(coroutine.yield(Op.new("solana.set_wallet", wallet.private_key)))
        print(coroutine.yield(Op.new("solana.call", {
            { ping(), { program = "11111111111111111111111111111111",
                accounts = { { wallet.address, signer = true } } } },
        })))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
{"method":"sendTransaction","params":["*",{"encoding":"base64"}],"result":"$SOL_SIGNATURE"}
RPC
expect_process 'T3.12: a created Solana key signs for the created address' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<STDOUT 3<<'STDERR'
true
$SOL_SIGNATURE
STDOUT
STDERR

cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        print(coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY")))
        print(coroutine.yield(Op.new("solana.get_balance", nil)))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"getBalance","params":["$SOL_ADDRESS"],"result":{"context":{"slot":1},"value":5}}
RPC
expect_process 'T3.13: solana.set_wallet returns true and makes its address active' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
true
5
STDOUT
STDERR

cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY"))
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY2"))
        print(coroutine.yield(Op.new("solana.get_balance", nil)))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"getBalance","params":["$SOL_ADDRESS2"],"result":{"context":{"slot":1},"value":0}}
RPC
expect_process 'T3.14: a later solana.set_wallet replaces the active wallet' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
0
STDOUT
STDERR

cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        coroutine.yield(Op.new("evm.set_wallet", "$KEY"))
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY"))
        print(coroutine.yield(Op.new("evm.get_nonce", nil)))
        print(coroutine.yield(Op.new("solana.get_balance", nil)))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
{"method":"getBalance","params":["$SOL_ADDRESS"],"result":{"context":{"slot":1},"value":5}}
RPC
expect_process 'T3.15: each chain keeps its own active wallet' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
7
5
STDOUT
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 8, data = "seed" }) print("unreachable") end }
LUA
expect_process 'T3.16: solana.wallet_create refuses a payload' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.wallet_create does not accept data
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 9, data = 42 }) print("unreachable") end }
LUA
expect_process 'T3.17: solana.set_wallet requires a string key' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.set_wallet requires a private_key
STDERR

# seed-only: the 32-byte seed alone; long: SOL_KEY's bytes and one more zero.
for invalid in \
    'seed-only:4vJ9JU1bJJE96FWSJKvHsmmFADCg4gpZQff4P3bkLKi' \
    'long:692M9bkLf8sJ37SAUsgsTh37T1PTTmKyixMrtN48rUFwPsygNT2wU9asTaoqhhPTBLGFbtN7ZPMmY2oZvjokMRTm' \
    'not-base58:0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318'
do
    cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "${invalid#*:}"))
        print("unreachable")
    end
}
LUA
    expect_process "T3.18: solana.set_wallet rejects a key that is not 64 bytes of base58 (${invalid%%:*})" 1 \
        ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: invalid private_key: expected a 64-byte Solana secret key in base58
STDERR
done

cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_MISMATCH"))
        print("unreachable")
    end
}
LUA
expect_process 'T3.19: solana.set_wallet rejects a key whose public half does not match its seed' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: invalid private_key: its public key does not match its seed
STDERR

# Hyperliquid wallets --------------------------------------------------------
# hyperliquid.* keys are secp256k1 keys in hex, as on Ethereum. The active
# wallet is observable through the signature it puts on a posted action: the
# SDK's sign_l1_action of HL_ORDER with key HL_KEY at nonce 1700000000000.
HL_KEY=0x1111111111111111111111111111111111111111111111111111111111111111
HL_ORDER='{"type":"order","orders":[{"a":0,"b":true,"p":"30000","s":"0.1","r":false,"t":{"limit":{"tif":"Gtc"}}}],"grouping":"na"}'
HL_SIGNATURE='{"r":"0x91d9635b2f88ce56ecd9f3dcccb260e082f803d92355d565dcc3490727fdff89","s":"0x4f4cb23727ac502db8d79f04119227f0977ce61c584e115c822969efad134f59","v":27}'

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return {
    main = function()
        local wallet = coroutine.yield(Op.new("hyperliquid.wallet_create", nil))
        for _, field in ipairs({ { "private_key", 66 }, { "address", 42 } }) do
            local value = wallet[field[1]]
            print(field[1], type(value) == "string" and #value == field[2]
                and value:match("^0x[0-9a-f]+$") ~= nil)
        end
        local other = coroutine.yield(Op.new("hyperliquid.wallet_create", nil))
        print(other.private_key ~= wallet.private_key, other.address ~= wallet.address)
        print(coroutine.yield(Op.new("hyperliquid.set_wallet", wallet.private_key)))
    end
}
LUA
expect_process 'T3.20: hyperliquid.wallet_create returns a new lowercase 0x hex key and address' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
private_key	true
address	true
true	true
true
STDOUT
STDERR

# Lua that sets the hyperliquid wallets in $1 (Lua strings), in order, then
# posts HL_ORDER at nonce 1700000000000.
write_hl_wallet_program() {
    cat > program.lua <<LUA
local Call = require("lua-lib.hyperliquid.call").Call
local signing = require("lua-lib.hyperliquid.signing")
local Op = require("lua-lib.ops").Op
local order = Call.compile("order", {
    "orders: {a: uint, b: bool, p: decimal, s: decimal, r: bool, t: {limit: {tif: string}}}[]",
    "grouping: string",
}, signing.L1)
return {
    main = function()
        for _, key in ipairs({ $1 }) do
            print(coroutine.yield(Op.new("hyperliquid.set_wallet", key)))
        end
        local response = coroutine.yield(Op.new("hyperliquid.call", {
            order({ { 0, true, "30000", "0.1", false, { { "Gtc" } } } }, "na"),
            nonce = 1700000000000,
        }))
        print(response.type)
    end
}
LUA
}
# shellcheck disable=SC2016 # "$1" is the mock's capture, not a shell variable.
printf '{"message":{"method":"post","id":"*","request":{"type":"action","payload":{"action":%s,"nonce":1700000000000,"signature":%s}}},"replies":[{"channel":"post","data":{"id":"$1","response":{"type":"action","payload":{"status":"ok","response":{"type":"order"}}}}}]}\n' \
    "$HL_ORDER" "$HL_SIGNATURE" > rpc.jsonl

write_hl_wallet_program "\"$KEY\", \"$HL_KEY\""
expect_process 'T3.21: hyperliquid.set_wallet returns true and a later key replaces the active one' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
true
true
order
STDOUT
STDERR

cat > program.lua <<LUA
local Call = require("lua-lib.hyperliquid.call").Call
local signing = require("lua-lib.hyperliquid.signing")
local Op = require("lua-lib.ops").Op
local noop = Call.compile("noop", {}, signing.L1)
return {
    main = function()
        coroutine.yield(Op.new("evm.set_wallet", "$HL_KEY"))
        coroutine.yield(Op.new("hyperliquid.call", { noop() }))
    end
}
LUA
expect_process 'T3.22: an EVM wallet is not a Hyperliquid wallet' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: hyperliquid.call requires an active wallet
STDERR

# zero: not a valid secp256k1 key, refused when the operation runs.
for invalid in \
    'short:0x1234' \
    'non-hex:0x'"$(printf 'zz%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32)" \
    'zero:0x0000000000000000000000000000000000000000000000000000000000000000'
do
    write_hl_wallet_program "\"${invalid#*:}\""
    expect_process "T3.23: hyperliquid.set_wallet rejects an invalid key (${invalid%%:*})" 1 \
        ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: invalid private_key: expected a 32-byte secp256k1 key in hex
STDERR
done
