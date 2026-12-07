#!/bin/sh

test_case "T4.1: walletless eth_call encodes scalar types, binary data and empty strings"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    local A = f.ABI
    local call = f.call('\x77\xe2\x50\x34', {
        {kind=A.BOOL}, {kind=A.ADDRESS}, {kind=A.INT, bits=8}, {kind=A.UINT, bits=256},
        {kind=A.FIXED_BYTES, size=3}, {kind=A.BYTES}, {kind=A.STRING},
    }, {true, f.to, -128, '0x' .. string.rep('ff', 32), '\0\xffA', '\0\xff', ''})
    print(f.send('eth_call', call, f.to))
end}
LUA
expect_evmxt 0 scalar-call <<'STDOUT' 3<<'STDERR'
0x00aB
STDOUT
STDERR

test_case "T4.2: eth_call sets from for the active wallet and encodes nested dynamic tuples and arrays"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    assert(f.send('set_wallet', f.key))
    local A = f.ABI
    local pair = {kind=A.FIXED_ARRAY, length=2, element={kind=A.UINT, bits=16, dynamic=false}}
    local tuple = {kind=A.TUPLE, dynamic=true, components={{kind=A.STRING}, pair}}
    local call = f.call('\x53\xa4\x99\xc7', {
        {kind=A.ARRAY, element=tuple}, {kind=A.ARRAY, element={kind=A.BYTES, dynamic=true}},
    }, {{{'A', {1, 2}}, {'', {3, 4}}}, {}})
    print(f.send('eth_call', call, f.to))
end}
LUA
expect_evmxt 0 nested-call <<'STDOUT' 3<<'STDERR'
0x
STDOUT
STDERR

test_case "T4.3: a multi-kilobyte bytes argument reaches the endpoint without truncation"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    local blob = f.call('\x03\xcd\x51\x67', {{kind=f.ABI.BYTES}}, {string.rep('\xff', 4096)})
    print(f.send('eth_call', blob, f.to))
end}
LUA
expect_evmxt 0 large-call <<'STDOUT' 3<<'STDERR'
0xff
STDOUT
STDERR

test_case "T4.4: eth_call rejects odd-length result bytes"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    f.send('eth_call', f.call('ABCD', {}, {}), f.to)
    print('unexpected resume')
end}
LUA
expect_evmxt 0 call-odd-length <<'STDOUT' 3<<'STDERR'
(c) error: eth_call returned invalid result data
STDOUT
STDERR

test_case "T4.5: eth_call handles malformed JSON"
cat > program.lua <<'LUA'
local f = require("fixture")
return {main = function()
    f.send('eth_call', f.call('ABCD', {}, {}), f.to)
    print('unexpected resume')
end}
LUA
expect_evmxt 0 call-invalid-json <<'STDOUT' 3<<'STDERR'
(c) error: eth_call RPC request failed
STDOUT
STDERR
