# evmxt

evmxt is a scriptable foundation for EVM trading and automation. You write the
logic in Lua: what to check, what to call, which commands to offer. A small C
kernel does the sensitive work: it encodes contract calls, signs EIP-1559
transactions with a keychain-backed wallet and talks to an RPC node. Lua
programs reach the chain only by asking the kernel for one of a fixed set of
operations.

The repository ships a default program for Base with an interactive CLI and a
`/transfer` command, plus ERC-20 and Uniswap V3 plugins to build on.

**Status: early and unstable.** APIs, operation indices and file layout may
change at any commit, there are no automated tests, and the wallet is a hot
wallet. Do not keep permanent funds on it.

## Why evmxt

Trading logic changes daily; signing and transport code should not. Mixing
them makes every strategy edit a risk to the code that holds keys.

- **Programs stay small.** A Lua program describes intent with plain objects
  (`Op`, `Call`, `Gas`) and yields them. No HTTP, JSON or byte layouts.
- **The kernel stays fixed.** Signing, ABI and RLP encoding, nonce tracking
  and RPC live in C, behind eight operations that validate every input.
- **Extensions stay on the Lua side.** Plugins and native bindings extend the
  Lua library without touching the kernel.

## How a run works

1. The kernel loads `.env` through `config.lua` and reads `RPC_URL`.
2. It loads `program.lua`, which returns `{ main = function() ... end }`, and
   starts `main` as a coroutine.
3. When `main` needs the chain or the wallet, it yields an Op, for example
   `Op.new("get_chain_id", nil)`.
4. The kernel runs the matching C handler and resumes `main` with the result.
5. The run ends when `main` returns, or when Lua or a handler reports an
   error.

The default program uses this loop to check the chain, load or create its
wallet, read the nonce and balance, set gas, and then hand control to the CLI.

## Installation

evmxt runs on Linux and macOS. It needs GCC or Clang, CMake 3.21 or newer,
[vcpkg](https://github.com/microsoft/vcpkg), and on Linux `pkg-config`,
`libsecret-1` development files and a Secret Service such as
`gnome-keyring`. vcpkg builds Lua, OpenSSL, secp256k1, curl and cJSON.

Build the kernel and the native Lua bindings (both are required):

```bash
cmake --preset default -DCMAKE_TOOLCHAIN_FILE="$VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake"
```

```bash
cmake --build --preset default
```

```bash
cmake --preset c-bindings -DCMAKE_TOOLCHAIN_FILE="$VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake"
```

```bash
cmake --build --preset c-bindings
```

This produces `build/evmxt` and `lua-lib/c-bindings/bindings.so`. Details,
including dependency versions, are in
[getting started](docs/getting-started.md#build).

## Quick start

Configure a Base RPC endpoint and start evmxt from the repository root:

```bash
cp .env.example .env
```

```bash
./build/evmxt
```

On a Linux server or SSH session, unlock the keyring first with
`source scripts/enable_keyring.sh --unlock`.

The first run creates a wallet in the OS keychain and prints its address,
nonce and balance, then opens the CLI:

```text
New wallet created!
Wallet:
address: 0x5b1e6c0d2f4a8e9b7c3d1f0a2e4b6c8d9f0a1b2c
public_key: 0x8f2...a4c91e
Nonce: 0
Eth balance: 0x0
> 
```

After funding the address with ETH on Base for gas, send a token transfer:

```text
> /transfer 0x1111111111111111111111111111111111111111 USDC 2.5
Success, tx: 0x4e3a...
```

A program is plain Lua. This is the smallest one that talks to the chain:

```lua
local Op = require("lua-lib.ops").Op

return {
    main = function()
        print(coroutine.yield(Op.new("get_chain_id", nil))) -- 8453 on Base
    end
}
```

## Documentation

- [Getting started](docs/getting-started.md): build, configure, run, add a command.
- [Architecture](docs/architecture.md): the Lua/C split and why it exists.
- [Operations](docs/operations.md) and [Lua API](docs/lua-api.md): reference.
- [Development](docs/development.md): build system, kernel internals, conventions.

The full index is in [docs/README.md](docs/README.md).

## License

evmxt is released under the [BSD 3-Clause License](LICENSE). You may use,
modify and redistribute it, in source or binary form, provided you keep the
copyright notice and disclaimer, and you may not use the author's name to
promote derived products without permission. It comes with no warranty.
