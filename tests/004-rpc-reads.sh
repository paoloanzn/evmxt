# Read operations: evm.get_chain_id, evm.get_nonce, evm.get_balance,
# evm.eth_call, solana.get_balance, solana.get_slot and
# solana.get_latest_blockhash each send one JSON-RPC request to RPC_URL and
# hand the validated result to main. The mock node checks each request's
# method and params and serves the reply. A failed request, an RPC error or
# an invalid result stops the program. Expected calldata comes from
# eth-account's eth_abi and Solana addresses from solders, not from evmxt.

: > no-rpc.jsonl
KEY=0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318
ADDRESS=0x2c7536e3605d9c16a7a3d7b1898e529396a65c23
TOKEN=0x833589fcd6edb6e08f4c7c32d4f71b54bda02913

# get_chain_id ---------------------------------------------------------------

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return {
    main = function()
        local id = coroutine.yield(Op.new("evm.get_chain_id", nil))
        print(math.type(id), id)
    end
}
LUA
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x2105"}
RPC
expect_process 'T4.1: get_chain_id returns eth_chainId as a Lua integer' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
integer	8453
STDOUT
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"error":{"code":-32000,"message":"unavailable"}}
RPC
expect_process 'T4.2: a JSON-RPC error from eth_chainId stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Failed to query eth_chainId
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"http_status":500,"body":"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"}"}
RPC
expect_process 'T4.3: an HTTP error status fails the request even with a result body' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Failed to query eth_chainId
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"body":"not json"}
RPC
expect_process 'T4.4: a reply that is not JSON fails the request' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Failed to query eth_chainId
STDERR

expect_process 'T4.5: an unreachable node fails the request' 1 \
    env RPC_URL=http://127.0.0.1:1/ "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Failed to query eth_chainId
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x"}
RPC
expect_process 'T4.6: an empty chain ID quantity is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Failed to decode eth_chainId
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x8000000000000000"}
RPC
expect_process 'T4.7: a chain ID above the Lua integer range is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Chain ID exceeds the Lua integer range
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 2, data = 1 }) end }
LUA
expect_process 'T4.8: get_chain_id refuses a payload without a request' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.get_chain_id does not accept data
STDERR

# get_nonce ------------------------------------------------------------------

cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        coroutine.yield(Op.new("evm.set_wallet", "$KEY"))
        print(coroutine.yield(Op.new("evm.get_nonce", nil)))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x07"}
RPC
expect_process 'T4.9: a nonce quantity with a leading zero is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Invalid nonce returned by eth_getTransactionCount
STDERR

cat > rpc.jsonl <<RPC
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"error":{"code":-32000,"message":"unavailable"}}
RPC
expect_process 'T4.10: a JSON-RPC error from eth_getTransactionCount stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Failed to query eth_getTransactionCount
STDERR

# get_balance ----------------------------------------------------------------

cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        coroutine.yield(Op.new("evm.set_wallet", "$KEY"))
        print(coroutine.yield(Op.new("evm.get_balance", nil)))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"eth_getBalance","params":["$ADDRESS","latest"],"result":"0xde0b6b3a7640000"}
RPC
expect_process 'T4.11: get_balance returns the latest wei balance quantity unchanged' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
0xde0b6b3a7640000
STDOUT
STDERR

cat > rpc.jsonl <<RPC
{"method":"eth_getBalance","params":["$ADDRESS","latest"],"result":"0x01"}
RPC
expect_process 'T4.12: a balance quantity with a leading zero is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: eth_getBalance returned an invalid balance quantity
STDERR

cat > rpc.jsonl <<RPC
{"method":"eth_getBalance","params":["$ADDRESS","latest"],"error":{"code":-32000,"message":"unavailable"}}
RPC
expect_process 'T4.13: a JSON-RPC error from eth_getBalance stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: eth_getBalance RPC request failed
STDERR

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return { main = function() print(coroutine.yield(Op.new("evm.get_balance", nil))) end }
LUA
expect_process 'T4.14: get_balance without a wallet fails without a request' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.get_balance requires an active wallet
STDERR

# eth_call -------------------------------------------------------------------

cat > program.lua <<LUA
local Call = require("lua-lib.evm.call").Call
local Op = require("lua-lib.ops").Op
local balanceOf = Call.compile("balanceOf", { "address" })
return {
    main = function()
        print(coroutine.yield(Op.new("evm.eth_call", balanceOf("$ADDRESS"), "$TOKEN")))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"eth_call","params":[{"to":"$TOKEN","data":"0x70a082310000000000000000000000002c7536e3605d9c16a7a3d7b1898e529396a65c23"},"latest"],"result":"0x00000000000000000000000000000000000000000000000000000000000f4240"}
RPC
expect_process 'T4.15: eth_call without a wallet sends no sender and returns raw result data' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
0x00000000000000000000000000000000000000000000000000000000000f4240
STDOUT
STDERR

cat > program.lua <<LUA
local Call = require("lua-lib.evm.call").Call
local Op = require("lua-lib.ops").Op
local ping = Call.compile("ping", {})
return {
    main = function()
        coroutine.yield(Op.new("evm.set_wallet", "$KEY"))
        print(coroutine.yield(Op.new("evm.eth_call", ping(), "$TOKEN")))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"eth_call","params":[{"to":"$TOKEN","data":"0x5c36b186","from":"$ADDRESS"},"latest"],"result":"0x"}
RPC
expect_process 'T4.16: eth_call sends the active wallet as sender and returns empty data as 0x' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
0x
STDOUT
STDERR

cat > program.lua <<'LUA'
local Call = require("lua-lib.evm.call").Call
local Op = require("lua-lib.ops").Op
local ping = Call.compile("ping", {})
return {
    main = function()
        print(coroutine.yield(Op.new("evm.eth_call", ping(), "0x000000000000000000000000000000000000dead")))
    end
}
LUA
cat > rpc.jsonl <<'RPC'
{"method":"eth_call","params":[{"to":"0x000000000000000000000000000000000000dead","data":"0x5c36b186"},"latest"],"result":"0x123"}
RPC
expect_process 'T4.17: eth_call result data with an odd number of digits is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: eth_call returned invalid result data
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"eth_call","params":[{"to":"0x000000000000000000000000000000000000dead","data":"0x5c36b186"},"latest"],"error":{"code":3,"message":"execution reverted"}}
RPC
expect_process 'T4.18: a reverted eth_call stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: eth_call RPC request failed
STDERR

cat > program.lua <<'LUA'
local Call = require("lua-lib.evm.call").Call
local ping = Call.compile("ping", {})
return { main = function() coroutine.yield({ index = 7, data = ping(), to = "0xdead" }) end }
LUA
expect_process 'T4.19: eth_call needs a full destination address' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: call requires Op.to: 0x followed by 40 hex digits
STDERR

# Lamport balance, slot and blockhash ----------------------------------------
# solders: SOL_KEY is Keypair.from_seed(32 bytes of 0x01), SOL_ADDRESS its
# public key; SOL_BLOCKHASH is 32 bytes of 0xbb.
SOL_KEY=2AXDGYSE4f2sz7tvMMzyHvUfcoJmxudvdhBcmiUSo6iuCXagjUCKEQF21awZnUGxmwD4m9vGXuC3qieHXJQHAcT
SOL_ADDRESS=AKnL4NNf3DGWZJS6cPknBuEGnVsV4A4m5tgebLHaRSZ9
SOL_BLOCKHASH=DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC

cat > program.lua <<LUA
local Op = require("lua-lib.ops").Op
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY"))
        local lamports = coroutine.yield(Op.new("solana.get_balance", nil))
        print(math.type(lamports), lamports)
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"getBalance","params":["$SOL_ADDRESS"],"result":{"context":{"slot":341197053},"value":1500000000}}
RPC
expect_process 'T4.20: solana.get_balance returns the active wallet balance in lamports as a Lua integer' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
integer	1500000000
STDOUT
STDERR

cat > rpc.jsonl <<RPC
{"method":"getBalance","params":["$SOL_ADDRESS"],"result":{"context":{"slot":341197053},"value":9223372036854775808}}
RPC
expect_process 'T4.21: a lamport balance above the Lua integer range is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Balance exceeds the Lua integer range
STDERR

cat > rpc.jsonl <<RPC
{"method":"getBalance","params":["$SOL_ADDRESS"],"error":{"code":-32602,"message":"Invalid param"}}
RPC
expect_process 'T4.22: a JSON-RPC error from getBalance stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: getBalance RPC request failed
STDERR

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return { main = function() print(coroutine.yield(Op.new("solana.get_balance", nil))) end }
LUA
expect_process 'T4.23: solana.get_balance without a wallet fails without a request' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.get_balance requires an active wallet
STDERR

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return {
    main = function()
        local slot = coroutine.yield(Op.new("solana.get_slot", nil))
        print(math.type(slot), slot)
    end
}
LUA
cat > rpc.jsonl <<'RPC'
{"method":"getSlot","params":[],"result":341197053}
RPC
expect_process 'T4.24: solana.get_slot returns getSlot as a Lua integer' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
integer	341197053
STDOUT
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"getSlot","params":[],"error":{"code":-32000,"message":"unavailable"}}
RPC
expect_process 'T4.25: a JSON-RPC error from getSlot stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: getSlot RPC request failed
STDERR

expect_process 'T4.26: a read without a node URL fails without a request' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.get_slot requires an RPC URL
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 11, data = 1 }) end }
LUA
expect_process 'T4.27: solana.get_slot refuses a payload without a request' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.get_slot does not accept data
STDERR

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return { main = function() print(coroutine.yield(Op.new("solana.get_latest_blockhash", nil))) end }
LUA
cat > rpc.jsonl <<RPC
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":341197053},"value":{"blockhash":"$SOL_BLOCKHASH","lastValidBlockHeight":319410154}}}
RPC
expect_process 'T4.28: solana.get_latest_blockhash returns the base58 blockhash' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<STDOUT 3<<'STDERR'
$SOL_BLOCKHASH
STDOUT
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":341197053},"value":{"blockhash":"0xbbbb","lastValidBlockHeight":319410154}}}
RPC
expect_process 'T4.29: a blockhash that is not 32 bytes of base58 is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: getLatestBlockhash returned an invalid blockhash
STDERR
