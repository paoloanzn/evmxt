#!/bin/sh

transfer_program() {
    cat > program.lua <<LUA
local f = require("fixture")
return {main = function()
    local A, call, to = f.ABI, f.transfer(), f.to
    $1
    coroutine.yield({index=7, data=call, to=to})
    print('unexpected resume')
end}
LUA
}

test_case "T5.1: eth_call requires a full destination address"
transfer_program 'to = "0xBAD"'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: call requires Op.to: 0x followed by 40 hex digits
STDOUT
STDERR

test_case "T5.2: eth_call requires a compiled Call table"
transfer_program 'call = false'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: expected a Call table
STDOUT
STDERR

test_case "T5.3: eth_call requires four selector bytes"
transfer_program 'call.selector = "abc"'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: Call.selector must contain exactly 4 raw bytes
STDOUT
STDERR

test_case "T5.4: eth_call requires one value per parameter"
transfer_program 'call.values = {}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: Call.params and Call.values counts differ
STDOUT
STDERR

test_case "T5.5: eth_call rejects named keys in positional values"
transfer_program 'call.values.extra = 1'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: expected a dense positional table (invalid index)
STDOUT
STDERR

test_case "T5.6: eth_call rejects a malformed address argument"
transfer_program 'call.values[1] = "0xzz"'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #1: expected address: 0x followed by 40 hex digits
STDOUT
STDERR

test_case "T5.7: eth_call rejects a negative uint256"
transfer_program 'call.values[2] = -1'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2: negative value for uint256
STDOUT
STDERR

test_case "T5.8: eth_call rejects a seven-bit integer descriptor"
transfer_program 'call.params[2].bits = 7'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2: invalid integer descriptor width
STDOUT
STDERR

test_case "T5.9: eth_call rejects 256 as a uint8"
transfer_program 'call.params[2].bits = 8; call.values[2] = "0x100"'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2: value exceeds uint8 width
STDOUT
STDERR

test_case "T5.10: eth_call rejects 128 as an int8"
transfer_program 'call.params[2] = {kind=A.INT, bits=8}; call.values[2] = 128'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2: value exceeds int8 width
STDOUT
STDERR

test_case "T5.11: eth_call rejects an integer for a boolean parameter"
transfer_program 'call.params[2] = {kind=A.BOOL}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2: expected boolean
STDOUT
STDERR

test_case "T5.12: eth_call rejects an integer for a bytes parameter"
transfer_program 'call.params[2] = {kind=A.BYTES}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2: expected raw Lua string
STDOUT
STDERR

test_case "T5.13: eth_call requires exactly three bytes for bytes3"
transfer_program 'call.params[2] = {kind=A.FIXED_BYTES, size=3}; call.values[2] = "abcd"'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2: expected exactly 3 raw bytes
STDOUT
STDERR

test_case "T5.14: eth_call rejects a missing tuple component"
transfer_program 'call.params[2] = {kind=A.TUPLE, components={{kind=A.BOOL}}}; call.values[2] = {}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2: tuple length mismatch: expected 1 values
STDOUT
STDERR

test_case "T5.15: eth_call rejects an empty two-element fixed array"
transfer_program 'call.params[2] = {kind=A.FIXED_ARRAY, length=2, element={kind=A.BOOL, dynamic=false}}; call.values[2] = {}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2: fixed-array length mismatch: expected 2 values
STDOUT
STDERR

test_case "T5.16: eth_call reports the position of an invalid nested boolean"
transfer_program 'call.params[2] = {kind=A.ARRAY, element={kind=A.TUPLE, dynamic=false, components={{kind=A.BOOL}}}}; call.values[2] = {{true}, {1}}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2[2].tuple[1]: expected boolean
STDOUT
STDERR

test_case "T5.17: eth_call rejects an unknown ABI kind"
transfer_program 'call.params[2] = {kind=99}'
expect_evmxt 0 no-requests <<'STDOUT' 3<<'STDERR'
(c) error: argument #2: unknown ABI kind: 99
STDOUT
STDERR
