#!/bin/sh

test_case "T6.1: call requires an active wallet"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    f.send('call', f.transfer(), f.to)
    print('unexpected resume')
end}
LUA
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: call requires an active wallet
STDOUT
STDERR

test_case "T6.2: call requires chain ID"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    assert(f.send('set_wallet', f.key))
    f.send('call', f.transfer(), f.to)
    print('unexpected resume')
end}
LUA
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: call requires chain ID
STDOUT
STDERR

test_case "T6.3: call requires a nonce"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    assert(f.send('set_wallet', f.key))
    assert(f.send('get_chain_id') == 8453)
    f.send('call', f.transfer(), f.to)
    print('unexpected resume')
end}
LUA
expect_evmxt 0 chain-only <<'STDOUT' 3<<'STDERR'
(c) error: call requires a nonce
STDOUT
STDERR

test_case "T6.4: call requires gas settings"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    assert(f.send('set_wallet', f.key))
    assert(f.send('get_chain_id') == 8453)
    assert(f.send('get_nonce') == 0)
    f.send('call', f.transfer(), f.to)
    print('unexpected resume')
end}
LUA
expect_evmxt 0 chain-and-nonce <<'STDOUT' 3<<'STDERR'
(c) error: call requires gas settings
STDOUT
STDERR

test_case "T6.5: simulation preserves tx settings; two submissions sign consecutive nonces and resume with hashes"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    assert(f.send('set_wallet', f.key))
    assert(f.send('get_chain_id') == 8453)
    assert(f.send('get_nonce') == 0)
    assert(f.send('set_gas', f.gas()))
    local tx = f.transfer()
    print(f.send('call', tx, f.to))
    print(f.send('eth_call', tx, f.to))
    print(f.send('call', tx, f.to))
end}
LUA
expect_evmxt 0 consecutive-submissions <<'STDOUT' 3<<'STDERR'
0x60ec18c05c10ff7bddf5b23cbe8cbcb3259f3e11bce49f1d5901abcd4e7862ad
0x00
0xc8c591d751730f8ef873aca9350f8015829569bd96b479935e30b0b1cb7f9d4b
STDOUT
STDERR

test_case "T6.6: call reports a node rejection"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    assert(f.send('set_wallet', f.key))
    assert(f.send('get_chain_id') == 8453)
    assert(f.send('get_nonce') == 0)
    assert(f.send('set_gas', f.gas()))
    f.send('call', f.transfer(), f.to)
    print('unexpected resume')
end}
LUA
expect_evmxt 0 insufficient-funds <<'STDOUT' 3<<'STDERR'
(c) error: eth_sendRawTransaction RPC request failed
STDOUT
STDERR

test_case "T6.7: call rejects a short transaction hash"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    assert(f.send('set_wallet', f.key))
    assert(f.send('get_chain_id') == 8453)
    assert(f.send('get_nonce') == 0)
    assert(f.send('set_gas', f.gas()))
    f.send('call', f.transfer(), f.to)
    print('unexpected resume')
end}
LUA
expect_evmxt 0 short-tx-hash <<'STDOUT' 3<<'STDERR'
(c) error: eth_sendRawTransaction returned an invalid transaction hash
STDOUT
STDERR
