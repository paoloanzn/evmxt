#!/bin/sh

test_case "T2.1: wallet_create returns fresh keys and addresses, without activating the wallet"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    local function check_hex(value, bytes)
        assert(#value == 2 + bytes * 2 and value:match('^0x[%da-f]+$'))
    end
    local a, b = f.send('wallet_create'), f.send('wallet_create')
    for _, w in ipairs({a, b}) do
        check_hex(w.private_key, 32)
        check_hex(w.public_key, 64)
        check_hex(w.address, 20)
    end
    assert(a.private_key ~= b.private_key and a.public_key ~= b.public_key and a.address ~= b.address)
    print(f.send('get_nonce'))
    print(f.send('set_wallet', a.private_key))
    print(f.send('set_gas', f.gas()))
end}
LUA
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
-1
true
true
STDOUT
STDERR

operation_program() {
    cat > program.lua <<LUA
return {main = function()
    coroutine.yield($1)
    print('unexpected resume')
end}
LUA
}

test_case "T2.2: wallet_create rejects an argument"
operation_program '{index=1, data=true}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: wallet_create does not accept data
STDOUT
STDERR

test_case "T2.3: get_chain_id rejects an argument"
operation_program '{index=2, data=true}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: get_chain_id does not accept data
STDOUT
STDERR

test_case "T2.4: set_wallet requires a private key"
operation_program '{index=3}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: set_wallet requires a private_key
STDOUT
STDERR

test_case "T2.5: set_wallet rejects the zero private key"
operation_program '{index=3, data="0x" .. string.rep("0", 64)}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: invalid private_key or failed address derivation
STDOUT
STDERR

test_case "T2.6: get_nonce rejects an argument"
operation_program '{index=4, data=1}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: get_nonce requires a runtime context and no data
STDOUT
STDERR

test_case "T2.7: set_gas requires a Gas object"
operation_program '{index=5}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: set_gas requires a runtime context and a Gas object
STDOUT
STDERR

test_case "T2.8: set_gas rejects a plain table"
operation_program '{index=5, data={gas_limit=1, max_priority_fee_per_gas="3", max_fee_per_gas="4"}}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: invalid Gas object storage
STDOUT
STDERR

test_case "T2.9: get_balance rejects an argument"
operation_program '{index=6, data=1}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: get_balance requires a runtime context and no data
STDOUT
STDERR

test_case "T2.10: get_balance requires a wallet"
operation_program '{index=6}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: get_balance requires an active wallet
STDOUT
STDERR
