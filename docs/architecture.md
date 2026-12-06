# Architecture

This page explains how evmxt is split, how a run proceeds, and why the design
looks the way it does. Read it before writing programs or changing the kernel.
The exact contract of each operation is in [operations](operations.md); the
Lua modules are in [Lua API](lua-api.md).

## The problem

Trading and automation logic changes often and is easiest to write in a
scripting language. Signing transactions, holding key bytes and talking to an
RPC node should not change often, and should not be reachable from arbitrary
script code. evmxt separates the two: a Lua **program** describes what to do,
and a C **kernel** does it.

## The model

The kernel runs the program's `main` function as a Lua coroutine. Whenever the
program needs something from the chain or the wallet, it builds an **Op**
(operation) object and yields it. The kernel reads the Op, runs the matching C
handler, and resumes the coroutine with one result. From the program's side
this reads like an ordinary function call:

```lua
local Op = require("lua-lib.ops").Op

local function send_op(op)
    return coroutine.yield(op) -- suspends until the kernel answers
end

local chain_id = send_op(Op.new("get_chain_id", nil)) -- e.g. 8453 on Base
```

The program never calls C directly for chain work. It can only ask for the
eight operations listed in `lua-lib/ops.lua` and implemented in
`kernel/operations.c`.

## Layers

| Layer | Location | Language | Role |
|---|---|---|---|
| Kernel | `kernel/` | C | Loads config, runs the program, executes Ops: ABI encoding, EIP-1559 signing, JSON-RPC. Builds to `build/evmxt`. |
| Lua library | `lua-lib/*.lua` | Lua | Op, Call, Gas objects; ABI type compiler; keychain wallet store; chain and token tables. |
| Native bindings | `lua-lib/c-bindings/` | C | `bindings.so`, loaded by Lua modules: keychain access, function selectors, Uniswap V3 math. |
| Plugins | `plugins/` | Lua | Protocol-specific Calls and helpers (ERC-20, Uniswap V3). |
| CLI | `cli.lua` | Lua | Interactive `/command` terminal with auto-suggestions. |
| Program | `program.lua` | Lua | The application: startup sequence and CLI commands. |
| Config | `config.lua`, `dotenv.lua` | Lua | Reads `.env` and produces `global_config`. |

## How a run works

1. `kernel/main.c` creates a Lua state and runs `config.lua`. That loads `.env`
   (via `dotenv.lua`) and sets the global `global_config = { rpc_url = ... }`.
2. The kernel copies a pointer to `global_config.rpc_url` into its runtime
   context. The configuration state stays open for the whole run because the
   context borrows that string.
3. `start_lua_runtime` (`kernel/runtime.c`) creates a **second, separate** Lua
   state, loads `program.lua` into a coroutine and runs it once. The file must
   return a table with a `main` function.
4. The kernel resumes `main`. Each time it yields, the kernel checks that
   exactly one table was yielded and that its `index` is an integer, then
   dispatches to the handler for that index.
5. The handler validates the payload, does its work and pushes one response.
   The kernel resumes the coroutine with that response, which becomes the
   return value of `coroutine.yield`.
6. The run ends when `main` returns, when Lua raises an error, or when a
   handler fails.

Because the program runs in a fresh Lua state, `global_config` does not exist
inside `program.lua`. Only `rpc_url` crosses into the kernel.

### When a run stops

| Event | What is printed | Effect |
|---|---|---|
| `.env` missing or `config.lua` fails | `Failed to load configuration: <message>` on stderr | Exit code 1 |
| `RPC_URL` not in `.env` or the environment | `error: RPC_URL is missing` | `config.lua` calls `os.exit(1)` |
| Lua error in the program (for example a failed `assert`) | `(lua) error: <message>` | Program ends |
| A C handler rejects its input or the RPC call fails | `(c) error: <message>` | Program ends; the coroutine is never resumed |
| `main` returns normally | nothing | Program ends |

Once `program.lua` has started, the process exits with code 0 in every case
above, including errors. Kernel messages go to stdout.

A failed operation ends the whole program, not just the current CLI command.
For example, an invalid recipient in `/transfer` stops evmxt with a `(c)
error:` line.

## Runtime context

The kernel keeps all chain and wallet state in one C struct,
`lua_runtime_ctx` (`kernel/runtime.h`). Lua cannot read or write it except
through operations.

| Field | Set by | Used by |
|---|---|---|
| `rpc_url` | `main.c`, from `global_config.rpc_url` | every RPC operation |
| `chain_id` | `get_chain_id` | `call` (signing) |
| `private_key`, `address` | `set_wallet` | `call` (signing), `get_nonce`, `get_balance`, `eth_call` (sender) |
| `nonce` | `get_nonce`; incremented after each successful `call` | `call` |
| `gas_limit`, fee fields | `set_gas` | `call` |

Each of `chain_id`, wallet, nonce and gas has a `*_set` flag. `call` refuses to
run until all four are set, which is why a program's startup sequence runs
`get_chain_id`, `set_wallet`, `get_nonce` and `set_gas` first (see
[`program.lua`](../program.lua)).

The kernel tracks the nonce locally after the first `get_nonce`. If a
transaction is dropped or another client uses the same wallet, yield
`get_nonce` again to resynchronise.

## Why an operation boundary

The Op boundary serves four purposes.

- **Security boundary.** Signing, transaction encoding and RPC transport live
  in C. A program can request only the fixed set of operations, and the kernel
  validates every payload again even though Lua already validated it (Lua code
  could have changed an object after creation). Handlers read payload fields
  with raw table access, so Lua metamethods do not run while the payload is
  validated and encoded.
- **Kernel as a small VM.** Operations work like an instruction set. Each Op
  carries a zero-based `index` that selects a handler in a dispatch table
  (`kernel/runtime.c`). `lua-lib/ops.lua` plays the role of the assembler:
  it maps names to indices and checks payload types.
- **Room for batching.** Each yield is turned into a two-instruction sequence,
  `{ op, OP_HALT }`, executed with computed `goto`. The dispatch loop already
  walks an instruction list, so running several operations per yield later
  does not need a new dispatcher.
- **Testability and portability.** A program only builds and yields plain
  data. The kernel can change its implementation without touching programs,
  and programs can be driven by anything that answers yields.

### What the boundary does not protect

The boundary limits what a program can *do*, not what it can *see*. In the
default program, private keys pass through Lua: `wallet_create` returns the
new key as a hex string, and `lua-lib/wallet.lua` loads it from the keychain
before handing it to `set_wallet`. The C side wipes its own key copies with
`OPENSSL_cleanse`, but Lua strings cannot be wiped. Treat the wallet as an
ephemeral hot wallet and do not keep permanent funds on it.

## Why native bindings are a separate library

The kernel binary links only what it needs to execute operations: Lua, curl,
cJSON, secp256k1 and OpenSSL. Everything else that needs native code lives in
`lua-lib/c-bindings/bindings.so`, a module that Lua loads with
`package.loadlib` from a path relative to the calling file.

- **The kernel stays lean.** Keychain libraries (`libsecret` on Linux,
  `Security.framework` on macOS) and plugin math never enter the kernel.
- **Bindings belong to the Lua side.** They extend the Lua library and
  plugins, not the engine. A plugin can add native code without touching the
  kernel or the operation set.

The bindings reuse `kernel/selector.c` and `kernel/eth_crypto.c` as source
files, so selectors and address derivation match the kernel exactly.

`lua-lib/compiler.lua` loads `bindings.so` lazily, on the first
`Call.compile`, so requiring `lua-lib.call` or `lua-lib.ops` alone needs no
native module. Plugins compile their Calls when required, so requiring a
plugin does load it.

## Wallet storage

Wallets are stored only in the operating-system keychain: macOS Keychain or
the Linux Secret Service. There is no file fallback and no other storage
path. On first run the default program creates a wallet, stores it under the
metadata `{ name = "sec" }` and reuses it on later runs. On a Linux server or
over SSH the Secret Service is often not running; see
[getting started](getting-started.md#linux-keyring-setup).
