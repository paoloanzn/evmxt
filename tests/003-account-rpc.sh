#!/bin/sh

test_case "T3.1: chain ID and pending nonce are Lua integers; latest balance preserves the full quantity"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    local id = f.send('get_chain_id')
    assert(math.type(id) == 'integer')
    print(id)
    assert(f.send('set_wallet', f.key))
    local nonce = f.send('get_nonce')
    assert(math.type(nonce) == 'integer')
    print(nonce)
    print(f.send('get_balance'))
end}
LUA
expect_evmxt 0 account-state <<'STDOUT' 3<<'STDERR'
8453
2748
0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
STDOUT
STDERR

test_case "T3.2: switching wallets queries the new address, including a zero balance"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    assert(f.send('set_wallet', f.key))
    print(f.send('get_balance'))
    assert(f.send('set_wallet', '0x' .. string.rep('0', 63) .. '2'))
    print(f.send('get_balance'))
end}
LUA
expect_evmxt 0 two-wallets <<'STDOUT' 3<<'STDERR'
0x1
0x0
STDOUT
STDERR

wallet_program() {
    cat > program.lua <<LUA
local f = require("fixture")
return {main = function()
    assert(f.send('set_wallet', f.key))
    $1
    print('unexpected resume')
end}
LUA
}

test_case "T3.3: reports an unavailable chain ID"
wallet_program "f.send('get_chain_id')"
expect_evmxt 0 chain-unavailable <<'STDOUT' 3<<'STDERR'
(c) error: Failed to query eth_chainId
STDOUT
STDERR

test_case "T3.4: rejects a chain ID with non-hex digits"
wallet_program "f.send('get_chain_id')"
expect_evmxt 0 chain-invalid-hex <<'STDOUT' 3<<'STDERR'
(c) error: Failed to decode eth_chainId
STDOUT
STDERR

test_case "T3.5: rejects a chain ID too large for Lua"
wallet_program "f.send('get_chain_id')"
expect_evmxt 0 chain-overflow <<'STDOUT' 3<<'STDERR'
(c) error: Chain ID exceeds the Lua integer range
STDOUT
STDERR

test_case "T3.6: rejects a numeric nonce instead of a hex quantity"
wallet_program "f.send('get_nonce')"
expect_evmxt 0 nonce-as-number <<'STDOUT' 3<<'STDERR'
(c) error: Failed to query eth_getTransactionCount
STDOUT
STDERR

test_case "T3.7: rejects a nonce with a leading zero"
wallet_program "f.send('get_nonce')"
expect_evmxt 0 nonce-leading-zero <<'STDOUT' 3<<'STDERR'
(c) error: Invalid nonce returned by eth_getTransactionCount
STDOUT
STDERR

test_case "T3.8: rejects a nonce too large for Lua"
wallet_program "f.send('get_nonce')"
expect_evmxt 0 nonce-overflow <<'STDOUT' 3<<'STDERR'
(c) error: Nonce exceeds the Lua integer range
STDOUT
STDERR

test_case "T3.9: reports a node HTTP failure when reading the balance"
wallet_program "f.send('get_balance')"
expect_evmxt 0 balance-unavailable <<'STDOUT' 3<<'STDERR'
(c) error: eth_getBalance RPC request failed
STDOUT
STDERR

test_case "T3.10: rejects a balance with a leading zero"
wallet_program "f.send('get_balance')"
expect_evmxt 0 balance-leading-zero <<'STDOUT' 3<<'STDERR'
(c) error: eth_getBalance returned an invalid balance quantity
STDOUT
STDERR

test_case "T3.11: get_chain_id requires a configured endpoint"
wallet_program "f.send('get_chain_id')"
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: get_chain_id requires an RPC URL
STDOUT
STDERR

test_case "T3.12: get_nonce requires a configured endpoint"
wallet_program "f.send('get_nonce')"
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: get_nonce requires an RPC URL
STDOUT
STDERR

test_case "T3.13: get_balance requires a configured endpoint"
wallet_program "f.send('get_balance')"
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: get_balance requires an RPC URL
STDOUT
STDERR

test_case "T3.14: eth_call requires a configured endpoint"
wallet_program "f.send('eth_call', f.transfer(), f.to)"
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: eth_call requires an RPC URL
STDOUT
STDERR

test_case "T3.15: call requires a configured endpoint"
wallet_program "f.send('call', f.transfer(), f.to)"
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: call requires an RPC URL
STDOUT
STDERR
