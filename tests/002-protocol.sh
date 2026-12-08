# Yield protocol: main asks the kernel for work by yielding one Op table
# ({ index = <operation>, data = <payload>, to = <address> }) and receives the
# operation's result as the value of coroutine.yield. A malformed yield stops
# the program. lua-lib's Op builds valid tables; raw tables are used only where
# Op.new would refuse the input before the kernel could see it.
# Every case runs behind the mock node with no expected requests, so any
# RPC request fails the case.

: > no-rpc.jsonl

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
local Gas = require("lua-lib.gas").Gas
local function send(op) return coroutine.yield(op) end
return {
    main = function()
        local gas = Gas.new({ gas_limit = 21000, max_priority_fee_per_gas = 1,
            max_fee_per_gas = 2 })
        print("set_gas", send(Op.new("set_gas", gas)))
        print("get_nonce", send(Op.new("get_nonce", nil)))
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
        coroutine.yield(Op.new("get_nonce", nil), Op.new("get_nonce", nil))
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
return { main = function() coroutine.yield({ index = 8 }) print("unreachable") end }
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
        print("nonce", coroutine.yield(Op.new("get_nonce", nil)))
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
