# Transactions: once a wallet, chain ID, nonce and gas settings are in place,
# evm.call signs an EIP-1559 transaction, sends it with
# eth_sendRawTransaction and returns the node's transaction hash; each
# successful send advances the nonce. The expected signed bytes and hashes
# were produced independently with eth-account from the same inputs:
#   key   0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318
#   chain 8453, nonce 7 then 8, gas 150000, tip 1000000, max fee 1000000000,
#   value 0, to 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913,
#   data transfer(0x000000000000000000000000000000000000dEaD, 1000000)

: > no-rpc.jsonl
KEY=0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318
ADDRESS=0x2c7536e3605d9c16a7a3d7b1898e529396a65c23

# Lua that prepares every call prerequisite except those named in $skip.
write_program() {
    skip=$1
    cat > program.lua <<LUA
local Call = require("lua-lib.evm.call").Call
local Gas = require("lua-lib.evm.gas").Gas
local Op = require("lua-lib.ops").Op
local transfer = Call.compile("transfer", { "address", "uint256" })
local skip = "$skip"
local function send(op) return coroutine.yield(op) end
return {
    main = function()
        if not skip:find("wallet") then send(Op.new("evm.set_wallet", "$KEY")) end
        if not skip:find("chain") then send(Op.new("evm.get_chain_id", nil)) end
        if not skip:find("nonce") then send(Op.new("evm.get_nonce", nil)) end
        if not skip:find("gas") then
            send(Op.new("evm.set_gas", Gas.new({ gas_limit = 150000,
                max_priority_fee_per_gas = 1000000, max_fee_per_gas = "0x3b9aca00" })))
        end
        local call = transfer("0x000000000000000000000000000000000000dEaD", 1000000)
        local token = "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913"
        print(send(Op.new("evm.call", call, token)))
        print(send(Op.new("evm.call", call, token)))
    end
}
LUA
}

write_program ''
cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
{"method":"eth_sendRawTransaction","params":["0x02f8b182210507830f4240843b9aca00830249f094833589fcd6edb6e08f4c7c32d4f71b54bda0291380b844a9059cbb000000000000000000000000000000000000000000000000000000000000dead00000000000000000000000000000000000000000000000000000000000f4240c080a014a64084e81f820ac50670243117e9fd982eb0d6d146e4939ca3164010f531c1a021079af7776c0f57eeda1816169c4edbed14f81ae78a28ff51aa8c9751032d3e"],"result":"0x3238822f4bec668456f3e3c247cb600c43a5f5f6b9a5677bc39947324ce381d8"}
{"method":"eth_sendRawTransaction","params":["0x02f8b182210508830f4240843b9aca00830249f094833589fcd6edb6e08f4c7c32d4f71b54bda0291380b844a9059cbb000000000000000000000000000000000000000000000000000000000000dead00000000000000000000000000000000000000000000000000000000000f4240c080a065fa4e157e3110c5bb25ebf45fb8a798dcc6b0b054f2a7729be0e99d61986c7ca0714c4ff4075430baf96f0a3609d72e0bce792b8b79e29ee4cae45aa9634fc688"],"result":"0xe6a205403aed9e1ade647bc00a09f88932bab029cf278158784e881bc43f7d94"}
RPC
expect_process 'T5.1: call signs an EIP-1559 transfer, returns its hash and advances the nonce' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
0x3238822f4bec668456f3e3c247cb600c43a5f5f6b9a5677bc39947324ce381d8
0xe6a205403aed9e1ade647bc00a09f88932bab029cf278158784e881bc43f7d94
STDOUT
STDERR

write_program 'wallet nonce'
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x2105"}
RPC
expect_process 'T5.2: call without a wallet is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.call requires an active wallet
STDERR

write_program 'chain'
cat > rpc.jsonl <<RPC
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
RPC
expect_process 'T5.3: call without a chain ID is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.call requires chain ID
STDERR

write_program 'nonce'
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x2105"}
RPC
expect_process 'T5.4: call without a nonce is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.call requires a nonce
STDERR

write_program 'gas'
cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
RPC
expect_process 'T5.5: call without gas settings is refused before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.call requires gas settings
STDERR

write_program ''
cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
{"method":"eth_sendRawTransaction","params":["*"],"error":{"code":-32000,"message":"insufficient funds"}}
RPC
expect_process 'T5.6: a transaction the node rejects stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: eth_sendRawTransaction RPC request failed
STDERR

cat > rpc.jsonl <<RPC
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getTransactionCount","params":["$ADDRESS","pending"],"result":"0x7"}
{"method":"eth_sendRawTransaction","params":["*"],"result":"0x1234"}
RPC
expect_process 'T5.7: a reply that is not a 32-byte hash is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: eth_sendRawTransaction returned an invalid transaction hash
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 5, data = "fast" }) end }
LUA
expect_process 'T5.8: set_gas requires a Gas object' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: evm.set_gas requires a runtime context and a Gas object
STDERR

cat > program.lua <<'LUA'
return {
    main = function()
        coroutine.yield({ index = 5, data = { gas_limit = 21000,
            max_priority_fee_per_gas = "1", max_fee_per_gas = "2" } })
    end
}
LUA
expect_process 'T5.9: set_gas rejects fees that are not 32 raw bytes' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: invalid Gas object storage
STDERR

# One transaction from a list of calls ---------------------------------------
# solana.call signs one legacy transaction holding its { call, target } pairs
# in order, with the active wallet as fee payer and only signer and a fresh
# getLatestBlockhash, sends it with sendTransaction and returns the node's
# signature. The expected transactions and signatures come from solders
# (Message.new_with_blockhash, Transaction) and the instruction data from
# borsh-construct, from these inputs:
#   key        Keypair.from_seed(32 bytes of 0x01) = SOL_ADDRESS
#   blockhash  32 bytes of 0xbb, then 32 bytes of 0xcc
#   first      System transfer of 1000000 lamports to RECIPIENT (32 x 0x11),
#              Compute Budget limit 200000 and price 1000, SPL Token
#              transferChecked of 1000000 with 6 decimals from SOURCE
#              (32 x 0x22) to DEST (32 x 0x33), mint MINT (32 x 0x04), owner
#              the wallet
#   second     the same System transfer alone
# solders sorts accounts by key within each signer and writable group, and
# the protocol leaves that order free, so the keys are chosen with their
# first use already in that order.
SOL_KEY=2AXDGYSE4f2sz7tvMMzyHvUfcoJmxudvdhBcmiUSo6iuCXagjUCKEQF21awZnUGxmwD4m9vGXuC3qieHXJQHAcT
SOL_ADDRESS=AKnL4NNf3DGWZJS6cPknBuEGnVsV4A4m5tgebLHaRSZ9

# Lua that sends both transactions, preparing a wallet unless $1 is "skip".
write_solana_program() {
    cat > program.lua <<LUA
local Call = require("lua-lib.solana.call").Call
local Op = require("lua-lib.ops").Op
local me = "$SOL_ADDRESS"
local system = "11111111111111111111111111111111"
local budget = "ComputeBudget111111111111111111111111111111"
local token = "TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA"
local recipient = "29d2S7vB453rNYFdR5Ycwt7y9haRT5fwVwL9zTmBhfV2"
local source = "3JF3sEqM796hk5WFqA6EtmEwJQ9quALszsfJyvXNQKy3"
local destination = "4Ss5JMkXAD9Z7cktFEdrqeMuT6jGMF1pVozTyPHZ6zT4"
local mint = "GgBaCs3NCBuZN12kCJgAW63ydqohFkHEdfdEXBPzLHq"
local transfer = Call.compile("\2\0\0\0", { "u64" })
local setLimit = Call.compile("\2", { "u32" })
local setPrice = Call.compile("\3", { "u64" })
local transferChecked = Call.compile("\12", { "u64", "u8" })
local pay = { transfer(1000000), { program = system, accounts = {
    { me, signer = true, writable = true }, { recipient, writable = true } } } }
return {
    main = function()
        if "$1" ~= "skip" then coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY")) end
        print(coroutine.yield(Op.new("solana.call", {
            pay,
            { setLimit(200000), { program = budget } },
            { setPrice(1000), { program = budget } },
            { transferChecked(1000000, 6), { program = token, accounts = {
                { source, writable = true }, { mint },
                { destination, writable = true }, { me, signer = true } } } },
        })))
        print(coroutine.yield(Op.new("solana.call", { pay })))
    end
}
LUA
}

write_solana_program ''
cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
{"method":"sendTransaction","params":["AaU8/4LP+RXc7LE3Ylb2gCanFS5B9UH8VjHj06XqjltzO30lmSP5msh89BBOeGop33hIlxGKhNqT1voUy6cPNw0BAAQIiojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1wRERERERERERERERERERERERERERERERERERERERERESIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAMGRm/lIRcy/+ytunLDm+e8jOW7xfcSayxDmzpAAAAABAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQG3fbh12Whk9nL4UbO63msHLSF7V9bN5E6jPWFfv8Aqbu7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7u7BAQCAAEMAgAAAEBCDwAAAAAABQAFAkANAwAFAAkD6AMAAAAAAAAHBAIGAwAKDEBCDwAAAAAABg==",{"encoding":"base64"}],"result":"4JcTGNeEowjNt3GByWsw3kXq1ezWmqHU32AexJWp8TMq6m4fTfM5jXSMyBbheVhqYQpAcVoJNjyesQ2tCF11EuHN"}
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":2},"value":{"blockhash":"EnTJCS15dqbDTU2XywYSMaScoPv4Py4GzExrtY9DQxoD","lastValidBlockHeight":152}}}
{"method":"sendTransaction","params":["AbG9b7p6/uGI/BT9NRIdTrzity0GngfVr4gMA4436+Eq9zCCyuHYSP44pDU3+i/iaEx1K46JzI6udQhh5HZkJAcBAAEDiojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1wREREREREREREREREREREREREREREREREREREREREREQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMwBAgIAAQwCAAAAQEIPAAAAAAA=",{"encoding":"base64"}],"result":"4Z7HNJZsaLUyvaNHyBn52uKxmyJkmCJvDfU89pEueRyBq3uGgjuEUKUH6xvkxj1dyFLEPvX4TukF3rQ8H5xBfDnv"}
RPC
expect_process 'T5.10: a list of calls is signed as one transaction against a fresh blockhash each time' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
4JcTGNeEowjNt3GByWsw3kXq1ezWmqHU32AexJWp8TMq6m4fTfM5jXSMyBbheVhqYQpAcVoJNjyesQ2tCF11EuHN
4Z7HNJZsaLUyvaNHyBn52uKxmyJkmCJvDfU89pEueRyBq3uGgjuEUKUH6xvkxj1dyFLEPvX4TukF3rQ8H5xBfDnv
STDOUT
STDERR

write_solana_program skip
expect_process 'T5.11: solana.call without a wallet is refused before any request' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.call requires an active wallet
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"error":{"code":-32000,"message":"unavailable"}}
RPC
write_solana_program ''
expect_process 'T5.12: a failed blockhash request stops solana.call before sending' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: getLatestBlockhash RPC request failed
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
{"method":"sendTransaction","params":["*",{"encoding":"base64"}],"error":{"code":-32002,"message":"Transaction simulation failed"}}
RPC
expect_process 'T5.13: a transaction the node rejects stops the program' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: sendTransaction RPC request failed
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
{"method":"sendTransaction","params":["*",{"encoding":"base64"}],"result":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC"}
RPC
expect_process 'T5.14: a reply that is not a 64-byte base58 signature is rejected' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: sendTransaction returned an invalid signature
STDERR

cat > program.lua <<LUA
local Call = require("lua-lib.solana.call").Call
local Op = require("lua-lib.ops").Op
local ping = Call.compile("\1", {})
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY"))
        coroutine.yield(Op.new("solana.call", {
            { ping(), { program = "11111111111111111111111111111111", accounts = {
                { "29d2S7vB453rNYFdR5Ycwt7y9haRT5fwVwL9zTmBhfV2", signer = true } } } },
        }))
    end
}
LUA
cat > rpc.jsonl <<'RPC'
{"method":"getLatestBlockhash","params":[],"result":{"context":{"slot":1},"value":{"blockhash":"DdqGmK5uamYN5vmuZrzpQhKeehLdwtPLVJdhu5P2iJKC","lastValidBlockHeight":151}}}
RPC
expect_process 'T5.15: an account other than the active wallet cannot sign' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.call: only the active wallet can sign
STDERR

# Targets the kernel cannot read stop the program when the Op is sent.
for invalid in \
    'program:{ program = "0xdead" }:instruction #1: target.program must be a base58 public key' \
    'account key:{ program = "11111111111111111111111111111111", accounts = { { "0xdead" } } }:instruction #1: target.accounts[1][1] must be a base58 public key' \
    'flag:{ program = "11111111111111111111111111111111", accounts = { { "11111111111111111111111111111111", writable = 1 } } }:instruction #1: target.accounts[1].writable must be a boolean'
do
    rest=${invalid#*:}
    cat > program.lua <<LUA
local Call = require("lua-lib.solana.call").Call
local Op = require("lua-lib.ops").Op
local ping = Call.compile("\1", {})
return {
    main = function()
        coroutine.yield(Op.new("solana.set_wallet", "$SOL_KEY"))
        coroutine.yield(Op.new("solana.call", { { ping(), ${rest%%:*} } }))
    end
}
LUA
    expect_process "T5.16: an unreadable target is rejected before any request (${invalid%%:*})" 1 \
        ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<STDOUT 3<<STDERR
STDOUT
(c) error: ${rest#*:}
STDERR
done

cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return { main = function() coroutine.yield(Op.new("solana.call", {})) end }
LUA
expect_process 'T5.17: solana.call needs at least one call' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.call requires at least one { call, target } pair
STDERR

cat > program.lua <<'LUA'
return { main = function() coroutine.yield({ index = 13, data = "transfer" }) end }
LUA
expect_process 'T5.18: solana.call requires a list of { call, target } pairs' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: solana.call requires a list of { call, target } pairs
STDERR
