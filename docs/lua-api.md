# Lua API reference

This page describes the Lua modules a program uses: the core objects in
`lua-lib/`, the CLI, the plugins and the configuration loader. What each
operation does once yielded is in [operations](operations.md).

Modules are required by path from the repository root, for example
`require("lua-lib.ops")` or `require("plugins.erc_20.erc20")`. evmxt must
therefore run from the repository root. Modules that use native code load
`lua-lib/c-bindings/bindings.so`, which must be built first
([getting started](getting-started.md#build)).

| Module | Exports | Needs `bindings.so` |
|---|---|---|
| `lua-lib.ops` | `Op` | no |
| `lua-lib.call` | `Call`, `ABI` | on first `Call.compile` |
| `lua-lib.gas` | `Gas` | no |
| `lua-lib.wallet` | `store`, `load`, `search`, `delete` | yes, when required |
| `lua-lib.chains` | chain descriptors | no |
| `lua-lib.tokens` | token tables | no |
| `cli` | `Cli`, `Command` | no |
| `plugins.erc_20.erc20` | `approve`, `transfer` | yes, when required |
| `plugins.uniswap_v3.uniswap_v3` | swap Calls, `FEE`, math helpers | yes, when required |
| `plugins.uniswap_v3.deployments` | contract addresses | no |

## Program contract

`program.lua` must return a table with a `main` function. The kernel runs
`main` as a coroutine and answers every value it yields
([architecture](architecture.md#how-a-run-works)).

```lua
local Op = require("lua-lib.ops").Op

return {
    main = function()
        local chain_id = coroutine.yield(Op.new("get_chain_id", nil))
        print("chain", chain_id)
    end
}
```

Each yield must pass exactly one Op. Code that yields, including
`quoteAmountOutMinimum` and CLI command callbacks, must run inside `main`.

## Op

`Op.new(name, payload, to)` builds a validated operation.

```lua
local Op = require("lua-lib.ops").Op
local op = Op.new("eth_call", balanceOf(owner), token_address)
```

| Field | Type | Default | Notes |
|---|---|---|---|
| `name` | string | required | One of the eight names in [operations](operations.md#summary). |
| `payload` | depends on `name` | required for some | `nil`, a `string`, a Call or a Gas object. Objects are checked by metatable, so they must come from `Call` or `Gas`. |
| `to` | string | `nil` | Only for `call` and `eth_call`. `0x` and 40 hex digits. |

The resulting table has `type`, `index` (the zero-based kernel dispatch
index), `data` and `to`. Errors are raised immediately:

```text
./lua-lib/ops.lua:81: Invalid operation: swap
./lua-lib/ops.lua:82: Invalid data for operation: get_nonce
./lua-lib/ops.lua:83: Only call operations accept a destination
./lua-lib/ops.lua:85: Invalid destination address
```

## Call

A Call is one contract function invocation: selector, ABI parameter types and
argument values. Compile the function once, usually when a module loads, then
call the compiled object with values for each use.

```lua
local Call = require("lua-lib.call").Call
local transfer = Call.compile("transfer", { "address", "uint256" })

local call = transfer("0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913", 1500000)
```

`Call.compile(name, types)` parses the types, builds the canonical signature
(`transfer(address,uint256)`) and computes its 4-byte selector. Calling the
compiled object checks the argument count and that no argument is `nil`.
Value checks happen later, in C, when the Op runs.

The compiled descriptors and the argument tables are shared with every Call
made from them, not copied. Treat them as read-only while a Call is in use.

The destination address is not part of a Call; it belongs to the Op. Gas,
nonce and fees are set separately with `set_gas`.

### ABI types

Types follow the [Solidity ABI specification](https://docs.soliditylang.org/en/latest/abi-spec.html)
with this grammar:

```text
type := (elementary | '(' [type (',' type)*] ')') ('[' digits? ']')*
```

| Type | Notes |
|---|---|
| `address`, `bool` | |
| `uint<N>`, `int<N>` | `N` from 8 to 256 in steps of 8. `uint` and `int` mean `uint256` and `int256`. |
| `bytes<N>` | `N` from 1 to 32. |
| `bytes`, `string` | Dynamic. |
| `T[]`, `T[k]` | Dynamic and fixed-length arrays of any type. |
| `(T1,T2,...)` | Tuples, including the empty tuple `()`. |

`fixed`, `ufixed` and `function` types are not supported. Nesting is limited
to 64 levels. Function names must match `[a-zA-Z_][a-zA-Z0-9_]*`.

```text
./lua-lib/compiler.lua:48: Invalid integer width: uint7
./lua-lib/compiler.lua:59: Unsupported ABI type: fixed128
./lua-lib/compiler.lua:94: Expected ')' at byte 11 in (uint,bool
```

### Argument values

| ABI type | Lua value |
|---|---|
| `address` | `0x` and 40 hex digits, any case. Checksums are not verified. |
| `bool` | `true` or `false`. Numbers are rejected. |
| `uint<N>` | Non-negative integer, or a `0x` hex string of up to 32 bytes. Must fit `N` bits. |
| `int<N>` | Integer only. Must fit `N` bits. |
| `bytes<N>` | Raw Lua string of exactly `N` bytes. Not hex. |
| `bytes`, `string` | Raw Lua string. Not hex, and `string` is not checked for UTF-8. |
| arrays, tuples | Lua sequence table with no holes. Fixed arrays and tuples must have the declared length. |

Use hex strings for unsigned values above the Lua integer range (2^63 − 1).
Signed values beyond that range cannot be expressed.

When a value is wrong, the kernel names its position, using `[i]` for array
elements and `.tuple[i]` for tuple members:

```text
(c) error: argument #1: expected address: 0x followed by 40 hex digits
```

## Gas

`Gas.new(settings)` validates gas settings for the `set_gas` operation.

```lua
local Gas = require("lua-lib.gas").Gas
local gas = Gas.new({
    gas_limit = 150000,
    max_priority_fee_per_gas = 1000000,  -- wei
    max_fee_per_gas = "0x3b9aca00",      -- 1 gwei, as hex
})
```

| Field | Type | Default | Notes |
|---|---|---|---|
| `gas_limit` | integer | required | Non-negative. |
| `max_priority_fee_per_gas` | integer or `0x` string | required | Wei per gas, up to 32 bytes. Must not exceed `max_fee_per_gas`. |
| `max_fee_per_gas` | integer or `0x` string | required | Wei per gas, including the priority fee. |

Fees are stored as 32-byte big-endian strings so the kernel can copy them
directly. Treat the object as read-only.

```text
./lua-lib/gas.lua:52: gas_limit must be a nonnegative Lua integer
./lua-lib/gas.lua:62: max_priority_fee_per_gas must not exceed max_fee_per_gas
```

## Wallet

`lua-lib.wallet` stores wallets in the operating-system keychain: macOS
Keychain or Linux Secret Service. There is no file fallback.

```lua
local wallet = require("lua-lib.wallet")
assert(wallet.store(address, private_key, { name = "main" }))
local found, err = wallet.search({ name = "main" })
local saved = assert(wallet.load(found))
assert(wallet.delete(found))
```

| Function | Returns | Notes |
|---|---|---|
| `store(address, private_key, tags)` | `ok`, `err` | Replaces any entry with the same address. Raises if the key does not derive `address`. |
| `load(address)` | Wallet or `nil`, `err` | Wallet has `private_key`, `public_key`, `address`. `nil, nil` when not found. Raises if the stored key no longer matches. |
| `search(tags)` | address or `nil`, `err` | See below. |
| `delete(address)` | `ok`, `err` | |

Keychain failures are returned as `nil, err`; malformed addresses or keys
raise errors. Addresses and keys are normalised to lowercase hex.

**Tags** (metadata) are an optional table of string keys and string values,
stored together with the key. `search` returns a wallet whose tags are
**exactly equal** to the given table; a wallet stored with
`{ name = "a", env = "x" }` does not match `{ name = "a" }`. `search(nil)`
matches wallets stored without tags. If several wallets match, the smallest
address wins. `search` loads every stored entry to compare tags, so a locked
keychain may prompt once per entry.

Entries are stored under the service name `org.evmxt.wallet`, with the
address as the account (macOS) or the `address` attribute (Linux).

## Chains

`lua-lib.chains` provides chain descriptors, `{ id = integer, name = string }`.

| Key | ID | Name |
|---|---|---|
| `ETHEREUM` | 1 | Ethereum |
| `BASE` | 8453 | Base |
| `ARBITRUM` | 42161 | Arbitrum One |
| `OPTIMISM` | 10 | OP Mainnet |
| `POLYGON` | 137 | Polygon PoS |
| `BNB` | 56 | BNB Smart Chain |
| `AVALANCHE` | 43114 | Avalanche C-Chain |
| `ROBINHOOD` | 4663 | Robinhood Chain |

Token and deployment tables are keyed by these descriptor tables, not by
numeric ID.

## Tokens

`lua-lib.tokens` lists known token deployments, `{ address, symbol, decimals }`,
indexed by symbol, then by chain descriptor.

```lua
local Chain = require("lua-lib.chains")
local usdc = require("lua-lib.tokens").USDC[Chain.BASE]
-- usdc.address = "0x8335...2913", usdc.decimals = 6
```

| Symbol | Chains |
|---|---|
| `USDC` | Ethereum, Base, Arbitrum, Optimism, Polygon, Avalanche |
| `WETH` | Ethereum, Base, Arbitrum, Optimism |

## CLI

`cli.lua` provides an interactive terminal of `/commands`. A **Command** binds
a name to a function, optionally with fixed leading arguments. The **Cli**
holds registered commands and reads input until the user exits or a command
returns `false`.

```lua
local cli = require("cli")
local Cli, Command = cli.Cli, cli.Command

Cli.add(Command.compile("/greet", function(greeting, name)
    print(greeting .. ", " .. name)
end, "Hello"))

Cli.execute("/greet world") -- prints "Hello, world"
Cli.start()                 -- interactive loop
```

`Command.compile(name, func, ...)` takes a name matching `/[^%s/]+` and a
function. Arguments given at compile time come first; words typed by the user
follow, split on whitespace and passed as strings. Callbacks convert types
themselves.

| Function | Behavior |
|---|---|
| `Cli.add(command)` | Registers a command. Raises `Command already exists: <name>` on duplicates. |
| `Cli.execute(line)` | Runs one line. Lines not starting with `/` are ignored; unknown names print `Unknown command: <name>`. Returns the callback's result. |
| `Cli.start()` | Runs the interactive loop until `/q`, `/exit`, `/end`, Ctrl-D on an empty line, end of input, or a callback returning `false`. |

Built-in commands are `/q`, `/exit` and `/end` (quit) and `/help`, which
currently prints `Not implemented`.

When `stty` can read the terminal, `Cli.start` switches it to raw mode and
restores it afterwards, even on error. Raw mode provides:

| Key | Action |
|---|---|
| Tab | Complete the longest common prefix of matching commands. |
| Backspace | Delete one character. |
| Ctrl-W, Option+Delete | Delete the last word. |
| Ctrl-D | Exit, on an empty line. |
| Arrow and function keys | Ignored. |

Matching command names are listed below the prompt as you type, shortest
first. Without a terminal (for example with piped input), the CLI reads
plain lines.

A command runs inside `main`, so it can yield Ops. An error raised in a
command, or a failed operation, ends the program.

## Plugins

Plugins are Lua modules under `plugins/<name>/` that compile protocol Calls
and helpers on top of `lua-lib`. They do not add operations.

### ERC-20

`plugins.erc_20.erc20` exports compiled `approve(spender, amount)` and
`transfer(recipient, amount)`. Amounts are in base units:
`whole_tokens * 10^decimals`.

```lua
local ERC20 = require("plugins.erc_20.erc20")
local usdc = require("lua-lib.tokens").USDC[require("lua-lib.chains").BASE]
-- 2.5 USDC = 2500000 base units (6 decimals)
local hash = send_op(Op.new("call", ERC20.transfer(recipient, 2500000), usdc.address))
```

### Uniswap V3

`plugins.uniswap_v3.uniswap_v3` builds swap calls for **SwapRouter02** (the
seven-field `exactInputSingle` without a deadline).
`plugins.uniswap_v3.deployments` holds `factory`, `router` (SwapRouter02),
`quoter` (QuoterV2) and `positionManager` addresses per chain descriptor,
verified against Uniswap's published deployments on 2026-09-21. Chains not
listed have no entry.

| Export | Kind | Argument (one tuple) |
|---|---|---|
| `exactInputSingle` | Call | `{ tokenIn, tokenOut, fee, recipient, amountIn, amountOutMinimum, sqrtPriceLimitX96 }` |
| `exactOutputSingle` | Call | `{ tokenIn, tokenOut, fee, recipient, amountOut, amountInMaximum, sqrtPriceLimitX96 }` |
| `exactInput` | Call | `{ path, recipient, amountIn, amountOutMinimum }` |
| `exactOutput` | Call | `{ path, recipient, amountOut, amountInMaximum }`; `path` runs from output to input. |
| `FEE` | table | `LOWEST = 100`, `LOW = 500`, `MEDIUM = 3000`, `HIGH = 10000` |
| `sqrtPriceLimitX96(amount1, amount0)` | function | Returns a `0x` string. |
| `quoteAmountOutMinimum(params, slippage, quoter)` | function | Yields an `eth_call`; returns a `0x` string. |

Each swap Call takes a single tuple argument, passed as one Lua table. `path`
is raw bytes (a Lua string), not hex. The router must already be approved to
spend `tokenIn`; use `ERC20.approve` first.

**`sqrtPriceLimitX96(amount1, amount0)`** converts a price limit, given as two
positive token amounts in base units, into Uniswap's Q64.96 format:
`floor(sqrt(amount1 / amount0) * 2^96)`. Arguments are integers or `0x`
strings of up to 256 bits. The math runs in C with OpenSSL big numbers. It
raises `amount1 must be positive`, `sqrtPriceLimitX96 underflows uint160` or
`sqrtPriceLimitX96 exceeds uint160` when the result is not a valid limit.

**`quoteAmountOutMinimum(params, slippage, quoter)`** asks QuoterV2 for the
expected output and subtracts slippage. `params` is
`{ tokenIn, tokenOut, amountIn, fee, sqrtPriceLimitX96 }` (note: a different
order from `exactInputSingle`). `slippage` is a fraction in `[0, 1)`, rounded
up to one part per million, so `0.02` keeps 98% of the quote. It yields the
`eth_call` itself, so it must run inside `main`.

```lua
local UniswapV3 = require("plugins.uniswap_v3.uniswap_v3")
local deployment = require("plugins.uniswap_v3.deployments")[Chain]

local min_out = UniswapV3.quoteAmountOutMinimum(
    { tokenIn, tokenOut, amountIn, UniswapV3.FEE.MEDIUM, limit },
    0.02, deployment.quoter)

local swap = UniswapV3.exactInputSingle({
    tokenIn, tokenOut, UniswapV3.FEE.MEDIUM, recipient, amountIn, min_out, limit,
})
send_op(Op.new("call", swap, deployment.router))
```

## Configuration

`config.lua` runs before the program, in its own Lua state. It loads `.env`
from the current directory and reads one setting.

| Variable | Required | Notes |
|---|---|---|
| `RPC_URL` | yes | JSON-RPC endpoint over HTTP(S). `.env.example` uses `https://mainnet.base.org`. |

`.env` must exist, even if every variable is set in the environment. Values in
`.env` take precedence over process environment variables. The loader
(`dotenv.lua`, adapted from [kayibea/dotenv](https://github.com/kayibea/dotenv))
accepts `KEY=VALUE` lines, skips blank lines and lines starting with `#` or
`;`, strips one pair of surrounding quotes and expands `\n`, `\r`, `\t`.

```text
Failed to load configuration: ./dotenv.lua:24: Could not open .env file: .env: No such file or directory
error: RPC_URL is missing
```
