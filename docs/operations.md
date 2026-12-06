# Operations reference

Operations are the only way a program reaches the chain or the kernel's
wallet state. A program builds an Op with `Op.new(name, payload, to)` and
yields it; the kernel answers with one value. The model behind this is
explained in [architecture](architecture.md#the-model). How to add a new
operation is in [development](development.md#adding-an-operation).

All examples assume this helper, as defined in `program.lua`:

```lua
local Op = require("lua-lib.ops").Op
local function send_op(op) return coroutine.yield(op) end
```

## Summary

| Index | Name | Payload | Returns | Requires | RPC method |
|---|---|---|---|---|---|
| 0 | [`call`](#call) | Call, plus `to` | transaction hash | wallet, chain ID, nonce, gas | `eth_sendRawTransaction` |
| 1 | [`wallet_create`](#wallet_create) | `nil` | wallet table | — | — |
| 2 | [`get_chain_id`](#get_chain_id) | `nil` | integer | — | `eth_chainId` |
| 3 | [`set_wallet`](#set_wallet) | private key string | `true` | — | — |
| 4 | [`get_nonce`](#get_nonce) | `nil` | integer, or `-1` | wallet (else `-1`) | `eth_getTransactionCount` |
| 5 | [`set_gas`](#set_gas) | Gas | `true` | — | — |
| 6 | [`get_balance`](#get_balance) | `nil` | `0x` quantity string | wallet | `eth_getBalance` |
| 7 | [`eth_call`](#eth_call) | Call, plus `to` | `0x` data string | — | `eth_call` |

Every RPC operation also needs a non-empty RPC URL, which `main.c` always
provides from `RPC_URL`.

## Failure behavior

Validation happens twice:

- **In Lua, when the Op is built.** `Op.new` raises a Lua error for an unknown
  name, a payload of the wrong type, a `to` on a non-call operation, or a
  malformed `to`. See [Lua API](lua-api.md#op).
- **In C, when the Op runs.** The handler prints `(c) error: <message>` and the
  kernel stops the program. The coroutine is not resumed, so a program cannot
  catch these failures.

Only `get_nonce` reports a soft failure instead of stopping: it returns `-1`
when no wallet is set.

RPC failures are not detailed. The kernel treats a transport error, an HTTP
status of 400 or above, a JSON-RPC `error` member, or a non-string `result`
the same way, and prints only a generic message such as
`eth_call RPC request failed`. A reverted `eth_call` therefore ends the
program, and the revert reason is not shown. Requests have no timeout.

## call

Encodes a Call, signs it as an EIP-1559 transaction with the active wallet,
broadcasts it with `eth_sendRawTransaction` and returns the transaction hash.

```lua
local ERC20 = require("plugins.erc_20.erc20")
local hash = send_op(Op.new("call", ERC20.transfer(recipient, 1500000), usdc_address))
print(hash) -- 0x followed by 64 hex digits
```

The kernel fills the transaction from its runtime context: chain ID, nonce,
gas limit and both fees. `value` is always zero and the access list is always
empty, so `call` cannot send native ETH and cannot deploy a contract.

| Field | Type | Default | Notes |
|---|---|---|---|
| payload | Call | required | Built by a compiled Call, see [Lua API](lua-api.md#call). |
| `to` | string | required | `0x` and 40 hex digits. `Op.new` accepts `nil`, but the handler rejects it. |

After the node accepts the transaction, the local nonce increases by one.
Acceptance is not inclusion: a transaction that is later dropped leaves the
local nonce ahead. Yield `get_nonce` to resynchronise.

| Error | Cause |
|---|---|
| `call requires an active wallet` | No `set_wallet` yet. |
| `call requires chain ID` | No `get_chain_id` yet. |
| `call requires a nonce` | No successful `get_nonce` yet. |
| `call requires gas settings` | No `set_gas` yet. |
| `call requires Op.to: 0x followed by 40 hex digits` | `to` missing or malformed. |
| `argument #N...: <reason>` | A Call argument does not match its ABI type, see [value rules](lua-api.md#argument-values). |
| `eth_sendRawTransaction RPC request failed` | The node rejected the transaction or the request failed. |

## wallet_create

Generates a new private key from OpenSSL's secure random source and returns
the wallet. The kernel does not store it; persist it with
[`lua-lib.wallet`](lua-api.md#wallet) if needed.

```lua
local wallet = send_op(Op.new("wallet_create", nil))
-- wallet.private_key  0x + 64 hex digits
-- wallet.public_key   0x + 128 hex digits (64 bytes, no 04 prefix)
-- wallet.address      0x + 40 lowercase hex digits
```

The new wallet is not activated. Yield `set_wallet` with its private key.

## get_chain_id

Returns the chain ID reported by the node as a Lua integer, and records it for
signing.

```lua
local chain_id = send_op(Op.new("get_chain_id", nil))
assert(chain_id == 8453, "RPC_URL does not point to Base")
```

The default program compares this value with its configured chain and stops
on a mismatch. Fails if the ID does not fit a Lua integer.

## set_wallet

Activates a wallet for signing, nonce and balance queries. The payload is the
32-byte private key as hex; the `0x` prefix is optional. The kernel derives
the address itself.

```lua
assert(send_op(Op.new("set_wallet", wallet.private_key)))
```

If the key cannot be decoded or is not a valid secp256k1 key, the previous
wallet stays active and the handler fails with
`invalid private_key or failed address derivation`.

## get_nonce

Fetches the active wallet's transaction count at the `pending` block tag,
stores it as the next nonce and returns it.

```lua
local nonce = send_op(Op.new("get_nonce", nil))
if nonce < 0 then print("no active wallet") end
```

Returns `-1`, without an RPC request, when no wallet is set. Fails if the node
returns a malformed quantity or a value above the Lua integer range.

## set_gas

Sets the gas limit and fees used by every later `call`. The payload must be a
Gas object, which validates the values when it is created
([Lua API](lua-api.md#gas)).

```lua
local Gas = require("lua-lib.gas").Gas
assert(send_op(Op.new("set_gas", Gas.new({
    gas_limit = 150000,
    max_priority_fee_per_gas = 1000000, -- 0.001 gwei
    max_fee_per_gas = 1000000000,       -- 1 gwei
}))))
```

The handler checks the object's storage again (integer limit, two 32-byte fee
strings) and leaves the previous settings unchanged if it is invalid.
Settings stay fixed until the next `set_gas`; the kernel does not estimate gas
or fees.

## get_balance

Returns the active wallet's native balance in wei at the `latest` block, as
the node's `0x` quantity string (for example `0x2386f26fc10000`). It is a
string because balances can exceed the Lua integer range.

```lua
local wei = send_op(Op.new("get_balance", nil))
```

Fails if no wallet is set or if the node returns a malformed quantity.

## eth_call

Executes a Call against the `latest` state without sending a transaction, and
returns the raw result bytes as a `0x` hex string. An empty result is `"0x"`.

```lua
local Call = require("lua-lib.call").Call
local balanceOf = Call.compile("balanceOf", { "address" })
local result = send_op(Op.new("eth_call", balanceOf(owner), token))
-- result is one ABI word: "0x" followed by 64 hex digits
```

If a wallet is active, its address is sent as `from`, so `msg.sender` is
meaningful. No gas fields are sent; the node uses its own defaults. No
runtime state changes, and no wallet, chain ID, nonce or gas setup is needed.

The result is not ABI-decoded; slice the hex string yourself, as
`quoteAmountOutMinimum` in the [Uniswap V3 plugin](lua-api.md#uniswap-v3)
does. A revert ends the program (see [failure behavior](#failure-behavior)).
