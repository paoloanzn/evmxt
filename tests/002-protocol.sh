# Yield protocol: main asks the kernel for work by yielding one table. An Op
# table ({ index = <operation>, data = <payload>, to = <address> }) resumes
# main with the operation's result as the value of coroutine.yield, and async
# sends (below) queue an Op to resolve later. A malformed yield stops the
# program. lua-lib builds valid tables; raw tables are used only where lua-lib
# would refuse the input before the kernel could see it.
# Cases run behind the mock node with no expected requests, so any RPC request
# fails them, unless they list the requests they expect.

: > no-rpc.jsonl

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
local Gas = require("lua-lib.evm.gas").Gas
local function send(op) return coroutine.yield(op) end
return {
    main = function()
        local gas = Gas.new({ gas_limit = 21000, max_priority_fee_per_gas = 1,
            max_fee_per_gas = 2 })
        print("set_gas", send(Op.new("evm.set_gas", gas)))
        print("get_nonce", send(Op.new("evm.get_nonce", nil)))
        print("done")
    end
}
LUA
expect_process 'T2.1: each yielded Op resumes main with that operation result' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
set_gas	true
get_nonce	-1
done
STDOUT
STDERR

cat > program.lua <<'LUA'
return {
    main = function()
        print("before")
        coroutine.yield("get_chain_id")
        print("unreachable")
    end
}
LUA
expect_process 'T2.2: yielding a value that is not a table stops the program' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
before
STDOUT
(c) error: yielded value must be table
STDERR

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return {
    main = function()
        coroutine.yield(Op.new("evm.get_nonce", nil), Op.new("evm.get_nonce", nil))
        print("unreachable")
    end
}
LUA
expect_process 'T2.3: yielding two values stops the program' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Unexpected number of yielded values: 2
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield() print("unreachable") end }
LUA
expect_process 'T2.4: yielding no value stops the program' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Unexpected number of yielded values: 0
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = "4" }) print("unreachable") end }
LUA
expect_process 'T2.5: an Op index given as a string is rejected' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Op.index must be an integer
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 4.5 }) print("unreachable") end }
LUA
expect_process 'T2.6: a fractional Op index is rejected' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Op.index must be an integer
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 14 }) print("unreachable") end }
LUA
expect_process 'T2.7: the index after the last operation is unknown' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Unknown operation index
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = -1 }) print("unreachable") end }
LUA
expect_process 'T2.8: a negative index is unknown' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Unknown operation index
STDERR

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return {
    main = function()
        print("nonce", coroutine.yield(Op.new("evm.get_nonce", nil)))
        error("failed after an operation", 0)
    end
}
LUA
expect_process 'T2.9: a Lua error after a successful operation exits 1' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
nonce	-1
STDOUT
(lua) error: failed after an operation
STDERR

# Async sends ----------------------------------------------------------------
# async_send_op yields { async = <Op> } and receives a promise at once;
# resolve_op yields the promise and receives the Op's result. The kernel runs
# Ops one at a time, in send order, while main keeps going; a failed Op stops
# the program at main's next send or resolve, or once main returns. Bad Op
# data stops it at once, when the Op is sent; an all-zero key is well formed
# but not a valid key, so it fails only when the Op runs. KEY and ADDRESS are
# the pair 004-rpc-reads.sh uses.

KEY=0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318
ADDRESS=0x2c7536e3605d9c16a7a3d7b1898e529396a65c23

cat > program.lua <<'LUA'
local ops = require("lua-lib.ops")
local Op = ops.Op
return {
    main = function()
        local promise = ops.async_send_op(Op.new("evm.set_wallet", "0x" .. string.rep("0", 64)))
        print("sent")
        ops.resolve_op(promise)
        print("unreachable")
    end
}
LUA
expect_process 'T2.10: a failed async Op stops the program at the next resolve' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
sent
STDOUT
(c) error: invalid private_key or failed address derivation
STDERR

cat > program.lua <<'LUA'
local ops = require("lua-lib.ops")
local Op = ops.Op
return {
    main = function()
        local first = ops.async_send_op(Op.new("evm.get_chain_id", nil))
        local second = ops.async_send_op(Op.new("evm.get_chain_id", nil))
        print("second", ops.resolve_op(second))
        print("first", ops.resolve_op(first))
    end
}
LUA
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x1"}
{"method":"eth_chainId","params":[],"result":"0x2"}
RPC
expect_process 'T2.11: queued Ops run in send order and each promise gets its own result' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
second	2
first	1
STDOUT
STDERR

cat > program.lua <<LUA
local ops = require("lua-lib.ops")
local Op = ops.Op
return {
    main = function()
        local wallet = ops.async_send_op(Op.new("evm.set_wallet", "$KEY"))
        print("nonce", ops.send_op(Op.new("evm.get_nonce", nil)))
        print("set_wallet", ops.resolve_op(wallet))
    end
}
LUA
cat > rpc.jsonl <<RPC
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
RPC
expect_process 'T2.12: a plain Op runs after the Ops queued before it' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
nonce	7
set_wallet	true
STDOUT
STDERR

cat > program.lua <<'LUA'
local ops = require("lua-lib.ops")
local Op = ops.Op
return {
    main = function()
        ops.async_send_op(Op.new("evm.get_chain_id", nil))
        print("main returned")
    end
}
LUA
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x1"}
RPC
expect_process 'T2.13: Ops still queued when main returns run before the program exits' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
main returned
STDOUT
STDERR

cat > program.lua <<'LUA'
local ops = require("lua-lib.ops")
local Op = ops.Op
return {
    main = function()
        ops.async_send_op(Op.new("evm.set_wallet", "0x" .. string.rep("0", 64)))
        print("main returned")
    end
}
LUA
expect_process 'T2.14: a queued Op that fails after main returns exits 1' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
main returned
STDOUT
(c) error: invalid private_key or failed address derivation
STDERR

cat > program.lua <<'LUA'
local ops = require("lua-lib.ops")
local Op = ops.Op
return {
    main = function()
        local promise = ops.async_send_op(Op.new("evm.get_nonce", nil))
        print(ops.resolve_op(promise))
        ops.resolve_op(promise)
        print("unreachable")
    end
}
LUA
expect_process 'T2.15: a promise resolves once' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
-1
STDOUT
(c) error: Promise already resolved
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ promise = 1 }) print("unreachable") end }
LUA
expect_process 'T2.16: a promise the kernel never returned is unknown' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Unknown promise
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ promise = "1" }) print("unreachable") end }
LUA
expect_process 'T2.17: a promise given as a string is rejected' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: promise value must be an integer
STDERR

cat > program.lua <<'LUA'
local ops = require("lua-lib.ops")
return { main = function() ops.async_send_op("get_nonce") print("unreachable") end }
LUA
expect_process 'T2.18: sending a value that is not a table async stops the program' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: async value must be table
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ async = { index = 14 } }) print("unreachable") end }
LUA
expect_process 'T2.19: an async Op with an unknown index is rejected when sent' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: Unknown operation index
STDERR

cat > program.lua <<'LUA'
local ops = require("lua-lib.ops")
local Op = ops.Op
return {
    main = function()
        ops.async_send_op(Op.new("evm.set_wallet", "0x1234"))
        print("unreachable")
    end
}
LUA
expect_process 'T2.20: an async Op with bad data stops the program when sent' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: invalid private_key or failed address derivation
STDERR
