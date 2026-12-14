# Call encoding: a compiled Call holds a fixed prefix and its argument types,
# and the kernel writes each call's values after the prefix in the chain's
# format. The bytes are observable in the requests that carry them: eth_call
# data for ABI, the instruction data inside a sendTransaction for Borsh. A
# value its type cannot hold stops the program before any request, naming
# the argument.
#
# Expected ABI calldata comes from eth-account's eth_abi. Expected Borsh data
# comes from borsh-construct, and the signed transactions around it from
# solders, never from evmxt. Each Borsh case sends one instruction, with no
# accounts, to PROGRAM (32 bytes of 0x0a), signed by
# Keypair.from_seed(32 bytes of 0x01) against blockhash 32 bytes of 0xbb.

: > no-rpc.jsonl
SOL_KEY=2AXDGYSE4f2sz7tvMMzyHvUfcoJmxudvdhBcmiUSo6iuCXagjUCKEQF21awZnUGxmwD4m9vGXuC3qieHXJQHAcT
PROGRAM=gBxS1f6uyyGPuW5MzGBukidSb71jdsCb5fZaoSzULE5

# ABI ------------------------------------------------------------------------

cat > program.lua <<'LUA'
local Call = require("lua-lib.evm.call").Call
local Op = require("lua-lib.ops").Op
local complex = Call.compile("complex", { "(bool,uint256[])[]", "string", "bytes",
    "int8", "bytes3", "address[2]", "uint256[]" })
local call = complex({ { true, { 1, 2 } }, { false, { 3 } } }, "hello", "\xde\xad\xbe\xef",
    -5, "abc", { "0x000000000000000000000000000000000000dEaD",
    "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" }, {})
return {
    main = function()
        print(coroutine.yield(Op.new("evm.eth_call", call, "0x000000000000000000000000000000000000dead")))
    end
}
LUA
cat > rpc.jsonl <<'RPC'
{"method":"eth_call","params":[{"to":"0x000000000000000000000000000000000000dead","data":"0xa6e6b4680000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000028000000000000000000000000000000000000000000000000000000000000002c0fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffb6162630000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000dead000000000000000000000000833589fcd6edb6e08f4c7c32d4f71b54bda0291300000000000000000000000000000000000000000000000000000000000003000000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000004000000000000000000000000000000000000000000000000000000000000000e0000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000400000000000000000000000000000000000000000000000000000000000000002000000000000000000000000000000000000000000000000000000000000000100000000000000000000000000000000000000000000000000000000000000020000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000004000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000000000000000000000000000000000003000000000000000000000000000000000000000000000000000000000000000568656c6c6f0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000004deadbeef000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000"},"latest"],"result":"0x"}
RPC
expect_process 'T6.1: eth_call ABI-encodes nested tuples, dynamic and fixed values' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
0x
STDOUT
STDERR

cat > program.lua <<'LUA'
local Call = require("lua-lib.evm.call").Call
local Op = require("lua-lib.ops").Op
local set = Call.compile("set", { "uint8" })
return {
    main = function()
        coroutine.yield(Op.new("evm.eth_call", set(256), "0x000000000000000000000000000000000000dead"))
    end
}
LUA
expect_process 'T6.2: an argument outside its ABI type range is rejected before any request' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: argument #1: value exceeds uint8 width
STDERR

cat > program.lua <<'LUA'
local Call = require("lua-lib.evm.call").Call
local Op = require("lua-lib.ops").Op
local pair = Call.compile("pair", { "address[2]" })
return {
    main = function()
        coroutine.yield(Op.new("evm.eth_call", pair({ "0x000000000000000000000000000000000000dead" }),
            "0x000000000000000000000000000000000000dead"))
    end
}
LUA
expect_process 'T6.3: a fixed-size array with the wrong length is rejected' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: argument #1: fixed-array length mismatch: expected 2 values
STDERR

# Borsh ----------------------------------------------------------------------

# Lua that compiles a Call from the Lua prefix $1 and types $2, then sends one
# call of it with the Lua values $3 to PROGRAM.
write_borsh_program() {
    cat > program.lua <<LUA
local Call = require("lua-lib.solana.call").Call
local Op = require("lua-lib.ops").Op
local call = Call.compile($1, { $2 })
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY"))
        print(coroutine.yield(Op.new("solana.call", { { call($3), { program = "$PROGRAM" } } })))
    end
}
LUA
}

# The mock node's exchanges for one transaction $1 (base64) answered with $2.
write_borsh_exchanges() {
    cat > rpc.jsonl <<RPC
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
{"method":"sendTransaction","params":["$1",{"encoding":"base64"}],"result":"$2"}
RPC
}

# Data 01 ff ffff ffffffff ff*8 ff*16 80 0080 00000080 0000000000000080 ff*16
# ffffffffffffff7f: every width at its limit, little-endian.
write_borsh_program '"\1"' \
    '"u8", "u16", "u32", "u64", "u128", "i8", "i16", "i32", "i64", "i128", "u64"' \
    '255, 65535, 4294967295, "0xffffffffffffffff", "0xffffffffffffffffffffffffffffffff",
        -128, -32768, -2147483648, math.mininteger, -1, math.maxinteger'
write_borsh_exchanges \
    AQC1/pwZJm+8Ed2EbytQLkHV6q3LY7HjS7qa6zRqBE+vn1tlP63Aup//3tWgWhsvaU41Zddoof+/HdsvrW+K1gEBAAECiojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1wKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCru7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7AQEARwH/////////////////////////////////////////gACAAAAAgAAAAAAAAACA//////////////////////////////9/ \
    1ppDwiyYPrJ6dvSTtJRH3xzu5mkSgiMc5Rs5Ta7iYR6kmt61FcRjaT5zJgvbxhNpnqtuzPpNkQjd2vs5s2mbmtL
expect_process 'T6.4: Borsh integers are little-endian at their width, unsigned ones also from hex' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
1ppDwiyYPrJ6dvSTtJRH3xzu5mkSgiMc5Rs5Ta7iYR6kmt61FcRjaT5zJgvbxhNpnqtuzPpNkQjd2vs5s2mbmtL
STDOUT
STDERR

# Data 02 01 00 <32 key bytes> 06000000 68c3a96c6c6f 04000000 000102ff
# 61626364 0100 0102: a string and bytes carry a u32 length, a pubkey and
# fixed arrays do not.
write_borsh_program '"\2"' \
    '"bool", "bool", "pubkey", "string", "bytes", "[u8;4]", "[u16; 2]"' \
    'true, false, "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA", "h\u{e9}llo",
        "\0\1\2\255", "abcd", { 1, 513 }'
write_borsh_exchanges \
    AcqxmeawUu8cZi+EIbj/7RhfEdfHEeqdJzI3Gy+tO5Hv1FlAQEikMPDyjuzA06LsHOJGv/OFsp+iv+QkMaa0sQUBAAECiojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1wKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCru7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7AQEAPQIBAAbd9uHXZaGT2cvhRs7reawctIXtX1s3kTqM9YV+/wCpBgAAAGjDqWxsbwQAAAAAAQL/YWJjZAEAAQI= \
    543bsKbF3HuN7HUqUs64roLfbrJSF2GubQTJErCfuAaDmhZAJt8i72LKf3qpo1JmLN69W1edR1vKWA6yujPNMmYY
expect_process 'T6.5: Borsh bools, pubkeys, strings, bytes and fixed arrays' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
543bsKbF3HuN7HUqUs64roLfbrJSF2GubQTJErCfuAaDmhZAJt8i72LKf3qpo1JmLN69W1edR1vKWA6yujPNMmYY
STDOUT
STDERR

# The prefix is an Anchor discriminator, sha256("global:initialize")[0..8].
# Data afaf6d1f0d989bed 03000000 01000000 02000000 03000000 00 01 01000000 78
# 07 02000000 01 ffff 00 2c01 02000000 6162 6364.
write_borsh_program '"\175\175\109\31\13\152\155\237"' \
    '"vec<u32>", "option<u64>", "option<string>", "(u8, vec<(bool, i16)>)", "vec<[u8;2]>"' \
    '{ 1, 2, 3 }, nil, "x", { 7, { { true, -1 }, { false, 300 } } }, { "ab", "cd" }'
write_borsh_exchanges \
    Ac9NLBsiNl+/8yZ06RnKAFt5DaeYs1vX5LhIzYltuM8Mkx3IBOESKqjrzhnQjsBBGnKghxPDUXOuNJ01GUcelAEBAAECiojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1wKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCru7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7AQEAMq+vbR8NmJvtAwAAAAEAAAACAAAAAwAAAAABAQAAAHgHAgAAAAH//wAsAQIAAABhYmNk \
    59PW7CTHMeuZwSkKP1GtN85ckE7icKgRHu2Ggc6aFGdofn7zQEED5MD4Rc8FLJGpbbj8D39MybvHFbyBQDKs8ASU
expect_process 'T6.6: Borsh vecs, options and structs nest after a multi-byte prefix' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
59PW7CTHMeuZwSkKP1GtN85ckE7icKgRHu2Ggc6aFGdofn7zQEED5MD4Rc8FLJGpbbj8D39MybvHFbyBQDKs8ASU
STDOUT
STDERR

# Each entry is name|types|values|message after "instruction #1: ".
for invalid in \
    'u8 width|"u8"|256|argument #1: value exceeds u8 width' \
    'negative unsigned|"u32"|-1|argument #1: negative value for u32' \
    'i8 width|"i8"|128|argument #1: value exceeds i8 width' \
    'hex width|"u64"|"0x010000000000000000"|argument #1: value exceeds u64 width' \
    'not an integer|"u64"|1.5|argument #1: expected u64-compatible Lua integer' \
    'nested path|"(u8, vec<u16>)"|{ 1, { 2, 70000 } }|argument #1.struct[2][2]: value exceeds u16 width' \
    'array length|"[u16;2]"|{ 1 }|argument #1: fixed-array length mismatch: expected 2 values' \
    'raw byte length|"[u8;4]"|"abc"|argument #1: expected exactly 4 raw bytes' \
    'struct length|"(u8, bool)"|{ 1 }|argument #1: struct length mismatch: expected 2 values' \
    'pubkey|"u8", "pubkey"|1, "0xdead"|argument #2: expected a base58 public key'
do
    name=${invalid%%|*}
    rest=${invalid#*|}
    types=${rest%%|*}
    rest=${rest#*|}
    values=${rest%%|*}
    message=${rest#*|}
    write_borsh_program '"\1"' "$types" "$values"
    expect_process "T6.7: a value its Borsh type cannot hold is rejected before any request ($name)" 1 \
        ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<STDOUT 3<<STDERR
STDOUT
(c) error: instruction #1: $message
STDERR
done

cat > program.lua <<LUA
local Call = require("lua-lib.solana.call").Call
local Op = require("lua-lib.ops").Op
local flag = Call.compile("\1", { "bool" })
local target = { program = "$PROGRAM" }
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY"))
        coroutine.yield(Op.new("solana.call", { { flag(true), target }, { flag(1), target } }))
    end
}
LUA
expect_process 'T6.8: an argument error names the instruction it belongs to' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: instruction #2: argument #1: expected boolean
STDERR
