# Wallets: wallet_create returns a fresh key pair, set_wallet makes a private
# key the active signer. The active address is observable only through the
# RPC requests that use it, so those cases check what the mock node receives.
# Expected addresses come from eth-account, not from evmxt.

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
