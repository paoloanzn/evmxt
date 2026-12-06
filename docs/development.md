# Development

This page is for working on evmxt itself: the build system, the kernel's
internal modules, the conventions the code follows, and checklists for adding
operations, native bindings and plugins. Build commands for users are in
[getting started](getting-started.md#build); the design rationale is in
[architecture](architecture.md).

evmxt is early-stage. Operation indices, module paths and APIs change without
notice, and there are no automated tests yet.

## Repository layout

| Path | Contents |
|---|---|
| `kernel/` | C kernel: entry point, runtime loop, operation handlers, encoders, crypto, RPC. |
| `lua-lib/` | Lua library: Op, Call, Gas, ABI type compiler, wallet store, chains, tokens. |
| `lua-lib/c-bindings/` | Native Lua module `bindings.so` and its own `CMakeLists.txt`. |
| `plugins/` | Protocol plugins (`erc_20`, `uniswap_v3`). |
| `program.lua`, `cli.lua` | Default application and the CLI it uses. |
| `config.lua`, `dotenv.lua`, `.env.example` | Configuration loading. |
| `ports/secp256k1/` | vcpkg overlay port. |
| `scripts/enable_keyring.sh` | Linux Secret Service setup for SSH sessions. |

## Build system

The root `CMakeLists.txt` defines two independent builds, selected by the
`EVMXT_BUILD_C_BINDINGS_ONLY` option:

| Preset | Option | Binary directory | Output |
|---|---|---|---|
| `default` | `OFF` | `build/` | `build/evmxt` |
| `c-bindings` | `ON` | `build/c-bindings/` | `lua-lib/c-bindings/bindings.so` |

With the option on, the root file includes `lua-lib/c-bindings/` and stops,
so the kernel is not built. The `c-bindings` preset inherits `default` and
sets `VCPKG_INSTALLED_DIR` to `build/vcpkg_installed`, sharing the packages
`default` already installed.

`lua-lib/c-bindings/CMakeLists.txt`:

- Compiles every `*.c` in its directory (a `CONFIGURE_DEPENDS` glob, so new
  files are picked up on the next build) plus `kernel/selector.c` and
  `kernel/eth_crypto.c`, so bindings and kernel share one implementation.
- Builds a `MODULE` named `bindings.so` on both Linux and macOS (no `lib`
  prefix, no `.dylib`), written next to its sources, because Lua modules load
  it by a path relative to their own file. The file is git-ignored.
- Compiles `uniswap_v3.c` with `-O3` outside Debug builds. The square-root
  helper is a hot path and benefits from inlining its Newton iteration.
- Requires OpenSSL 3.2 or newer for the `KECCAK-256` digest.
- Links `Security` and `CoreFoundation` on macOS and `libsecret-1` (through
  `pkg-config`) on Linux, and fails on any other platform.
- Exports `compile_commands.json`; `lua-lib/c-bindings/.clangd` points clangd
  at `build/c-bindings`.

### secp256k1 overlay port

`vcpkg-configuration.json` adds `ports/` as an overlay. The `secp256k1` port
there builds bitcoin-core/secp256k1 v0.7.1 as a static library with
`SECP256K1_ENABLE_MODULE_RECOVERY=ON`. Recoverable signatures provide the
y-parity (`v`) that EIP-1559 transactions need; the stock port does not
enable the module. Benchmarks and tests are disabled.

### Editor setup

`.vscode/settings.json` declares `global_config` as a known global for the
Lua language server. It is set by `config.lua` and read by `kernel/main.c`.

## Kernel modules

| File | Role |
|---|---|
| `main.c` | Creates the config Lua state, runs `config.lua`, reads `global_config.rpc_url`. |
| `runtime.c` | Loads `program.lua` into a coroutine, runs the resume loop, dispatches operations. |
| `operations.c` | One handler per operation. |
| `lua_abi.c` | Converts a Lua Call (descriptors and values) into an `abi_value` tree. |
| `abi.c` | Solidity ABI encoder. |
| `rlp.c` | RLP encoder. |
| `eip_1559_tx.c` | Builds, hashes and signs type-2 transactions. |
| `eth_crypto.c` | Keccak-256, key generation, address derivation, recoverable signing. |
| `selector.c` | 4-byte function selector from a signature. |
| `hex.c` | Hex encoding and decoding. |
| `rpc.c` | JSON-RPC over HTTP with curl and cJSON. |

### Dispatch

`runtime.c` maps the `index` of a yielded Op to a label with a GCC/Clang
labels-as-values table. Each yield becomes a two-instruction program,
`{ index, OP_HALT }`, and `NEXT()` jumps through it. `OP_HALT` equals
`OP_COUNT` and is never accepted from Lua. Indices must match
`lua-lib/ops.lua` exactly.

### Call encoding

Encoding a Call crosses two layers, each with two passes:

1. **`lua_abi.c`** walks the Call's descriptors and values twice. The first
   walk validates everything and counts the `abi_value` slots needed. The
   kernel then makes one allocation for all of them, and the second walk
   fills it. Each array or tuple reserves its members' slots before visiting
   them, so members stay contiguous even when nested. Errors carry a path
   such as `argument #2[1].tuple[3]`.
2. **`abi.c`** validates the tree and computes the exact size, then writes
   heads and tails straight into the final buffer. `abi_encode_alloc` makes
   the encoder's only allocation, and `calloc` supplies all zero padding.

The selector is passed as `values[0]` and written before the arguments
without shifting their offsets. A zero-length fixed array of a dynamic type
(`string[0]`) has no element to inspect, so it needs the explicit
`abi_fixed_array_dynamic` constructor.

Two sets of type tags exist and must not be confused. `lua_abi_kind`
(`lua_abi.h`) and `ABI` (`lua-lib/compiler.lua`) are the protocol between Lua
and C, and must stay identical. `abi_value_kind` (`abi.h`) is internal to the
encoder.

Recursion depth is capped at 64 in the Lua compiler, `lua_abi.c`, `abi.c`
(`ABI_MAX_DEPTH`) and `rlp.c` (`RLP_MAX_DEPTH`).

### Transaction encoding

`eip_1559_tx_encode` produces `0x02 || rlp([chain_id, nonce, priority_fee,
max_fee, gas_limit, to, value, data, access_list, y_parity, r, s])`. Calling
it with `out = NULL, capacity = 0` returns `EIP_1559_NO_SPACE` and the
required size; `operation_call` does this, allocates, then encodes again.
Signing runs on both calls. RLP encoding itself never allocates.

## Code conventions

These patterns appear throughout the code; follow them in new code.

- **Stack comments.** Lua C API code states the stack after each change:
  `// lua_stack = [operation, index, data, wallet]`.
- **Handler contract.** An operation handler reads its payload from the top
  of the coroutine stack and either pushes exactly one response and returns
  1, or prints `(c) error: <message>` and returns 0 with the stack unchanged
  (`kernel/operations.h`).
- **Single exit.** Functions that own resources use `goto cleanup`.
- **Raw reads.** C reads Lua tables with `lua_rawget`/`lua_rawgeti`, so user
  metamethods never run inside the kernel.
- **Validate twice.** Lua objects validate on construction; C validates the
  stored fields again before use.
- **Wipe secrets.** Private key buffers are cleared with `OPENSSL_cleanse` on
  every path, including failures.
- **Size queries.** Encoders accept `out = NULL, capacity = 0` to report the
  required size, and leave `out` untouched on error. Header comments state
  ownership, aliasing and lifetime rules; read them before calling.
- **State in closures.** Native bindings keep state in userdata captured as a
  closure upvalue, not in globals, so separate Lua states stay independent
  (`uniswap_v3.c`).
- **Module headers.** Each Lua module opens with a block comment stating its
  purpose and a usage example, and uses LuaLS annotations (`---@class`,
  `---@param`).

## Adding an operation

1. In `lua-lib/ops.lua`, add `name = { "name", payload, index }` with the next
   index. `payload` is `nil` (no payload), a Lua type name such as
   `"string"`, or a class table such as `Call`.
2. In `kernel/runtime.c`, add `OP_NAME = index` before `OP_COUNT`, increase
   `OP_COUNT`, and add the dispatch entry and label.
3. Declare the handler in `kernel/operations.h` with a comment describing its
   payload, response and state changes, and implement it in
   `kernel/operations.c` following the handler contract.
4. Document it in [operations](operations.md).

## Adding a native binding

1. Add `lua-lib/c-bindings/<name>.c` exporting
   `int luaopen_<name>_native(lua_State *L)`.
2. Load it from Lua with a path relative to the calling file:

   ```lua
   local directory = assert(debug.getinfo(1, "S").source:match("^@(.*/)"))
   local native = assert(package.loadlib(
       directory .. "../../lua-lib/c-bindings/bindings.so", -- from plugins/<name>/
       "luaopen_<name>_native"))()
   ```

3. Rebuild with `cmake --build --preset c-bindings`.

## Adding a plugin

Create `plugins/<name>/<name>.lua`. Compile Calls at load time and export
them, as `plugins/erc_20/erc20.lua` does. Key address tables by chain
descriptor from `lua-lib.chains`, and record where and when each address was
verified, as `plugins/uniswap_v3/deployments.lua` does. Helpers that need
chain data may yield Ops; document that they must run inside `main`.

## Known issues

| Issue | Summary |
|---|---|
| [paoloanzn/evmxt#1](https://github.com/paoloanzn/evmxt/issues/1) | `erc20.lua` usage comment uses wrong amount math and undefined names. |
| [paoloanzn/evmxt#2](https://github.com/paoloanzn/evmxt/issues/2) | `wallet_metadata` in `program.lua` is unused. |
| [paoloanzn/evmxt#3](https://github.com/paoloanzn/evmxt/issues/3) | `run.sh` does not build `bindings.so`. |
| [paoloanzn/evmxt#4](https://github.com/paoloanzn/evmxt/issues/4) | `CMakePresets.json` hardcodes the vcpkg path. |
| [paoloanzn/evmxt#5](https://github.com/paoloanzn/evmxt/issues/5) | `/help` prints `Not implemented`. |

Current limitations, by design or not yet addressed:

- The process exits with code 0 once `program.lua` has started, even after an
  error.
- RPC errors are reported without the node's message, and requests have no
  timeout.
- `call` always sends zero value and an empty access list, and cannot deploy
  contracts.
- Signed integer arguments must fit a Lua integer; `fixed`, `ufixed` and
  `function` ABI types are not supported by the Lua compiler.
