# Getting started

This page takes you from a fresh clone to a running evmxt session on Base: build
both targets, configure the RPC endpoint, prepare the keychain, run the
default program and add a command of your own. Why the pieces are split this
way is explained in [architecture](architecture.md).

## Before you start

evmxt runs on **Linux and macOS** only; the wallet bindings refuse to build
elsewhere.

| Requirement | Version | Notes |
|---|---|---|
| C compiler | GCC or Clang | The kernel dispatcher uses the labels-as-values extension. |
| CMake | 3.21 or newer | Needed for `CMakePresets.json` version 3. |
| vcpkg | any recent | Manifest mode; installs every C dependency below. |
| `pkg-config` and `libsecret-1` development files | — | Linux only, for the keychain bindings. Not installed by vcpkg. |
| Secret Service (`gnome-keyring`) | — | Linux only, at run time. See [Linux keyring setup](#linux-keyring-setup). |

vcpkg resolves the dependencies in `vcpkg.json` at the baseline pinned in
`vcpkg-configuration.json`:

| Package | Version at the pinned baseline | Used by |
|---|---|---|
| `lua` | 5.5.0 | kernel, bindings |
| `openssl` | 3.6.3 | Keccak-256, randomness, big numbers. 3.2 or newer is required for Keccak-256. |
| `secp256k1` | 0.7.1 | Overlay port in `ports/secp256k1`, built with the recovery module for signature `v` values. |
| `curl` | 8.21.0 | JSON-RPC transport |
| `cjson` | 1.7.19 | JSON-RPC encoding and parsing |

You also need some ETH on Base in the wallet evmxt creates, to pay gas.

## Build

evmxt has two build targets, and you need both:

- `build/evmxt`, the kernel executable.
- `lua-lib/c-bindings/bindings.so`, the native module that Lua loads for
  keychain access, function selectors and Uniswap math.

`CMakePresets.json` points at a vcpkg checkout in `/home/ubuntu/vcpkg`. If
yours is elsewhere, pass its toolchain file when configuring; a value on the
command line overrides the preset.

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

The first configure builds every dependency and takes several minutes. Both
presets install packages into `build/vcpkg_installed`, so dependencies are
built only once.

`run.sh` rebuilds the kernel and starts it. It does not build
`bindings.so`; rebuild that with the `c-bindings` preset after changing
files in `lua-lib/c-bindings/`.

## Configure

Copy the example environment file. It must stay in the repository root, and
evmxt must be started from there.

```bash
cp .env.example .env
```

`.env` holds one setting:

```text
RPC_URL=https://mainnet.base.org
```

The default program is written for **Base** (chain ID 8453). At startup it
checks the chain ID reported by the RPC endpoint and stops if it differs:

```text
(lua) error: program.lua:88: chain_id is set to 8453 (Base), but rpc is pointing to 1
```

To target another chain, change the `Chain` line near the top of
`program.lua` (see [chains](lua-api.md#chains)) and point `RPC_URL` at that
chain. All configuration rules are in [Lua API](lua-api.md#configuration).

## Linux keyring setup

evmxt stores its wallet only in the OS keychain. On a Linux desktop the
keyring unlocks when you sign in. On a server or over SSH it usually does not,
and evmxt stops with:

```text
(lua) error: Linux keychain operation failed: Secret Service unavailable or access denied
```

`scripts/enable_keyring.sh` fixes this for the current terminal. It needs
`gnome-keyring-daemon`, `busctl` and a systemd user session.

```bash
source scripts/enable_keyring.sh --unlock
```

`--unlock` asks for the password of `~/.local/share/keyrings/login.keyring`
without echoing it, restarts the keyring daemon unlocked, and exports
`XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS`. Use `source`: running the
script as a program would set those variables in a child shell that exits
immediately, so the script refuses to run that way.

To check the keyring without changing anything:

```bash
source scripts/enable_keyring.sh --check
```

```text
enable_keyring: Secret Service is ready
```

Run it again whenever you open a new SSH session or evmxt reports a keyring
error. macOS needs no setup.

## First run

```bash
./build/evmxt
```

The default program runs its startup sequence, then opens the CLI:

1. Checks the RPC chain ID against the configured chain.
2. Looks for a keychain wallet tagged `{ name = "sec" }`. If none exists, it
   creates one, stores it and prints `New wallet created!`. Otherwise it
   loads it and prints `Loaded wallet:` with the full address and public key.
3. Activates the wallet, prints the address and an abbreviated public key,
   then the nonce and the ETH balance in wei (hex).
4. Sets fixed gas settings: limit 150,000, priority fee 0.001 gwei, max fee
   1 gwei.
5. Shows the `>` prompt.

On a first run the output looks like this (values differ on your machine):

```text
New wallet created!
Wallet:
address: 0x5b1e6c0d2f4a8e9b7c3d1f0a2e4b6c8d9f0a1b2c
public_key: 0x8f2...a4c91e
Nonce: 0
Eth balance: 0x0
> 
```

Send a small amount of ETH on Base to the printed address before sending
transactions.

**The wallet is a hot wallet.** Its private key is held unencrypted in memory
while evmxt runs. Do not keep permanent funds on it.

## Send a transfer

The default program registers one command, `/transfer`:

```text
/transfer <recipient> <symbol> <amount>
```

| Argument | Notes |
|---|---|
| `recipient` | `0x` and 40 hex digits. |
| `symbol` | A token listed for the current chain in `lua-lib/tokens.lua`: `USDC` or `WETH` on Base. Case-sensitive. |
| `amount` | Whole tokens with an optional fraction, for example `2.5`. At most as many decimal places as the token has. |

```text
> /transfer 0x1111111111111111111111111111111111111111 USDC 2.5
Success, tx: 0x4e3a...
```

The amount is converted to base units digit by digit, so it is never rounded.
It must fit a Lua integer, which limits a single transfer to about
9.22 × 10^18 base units: 9.2 WETH with 18 decimals.

| Message | Cause |
|---|---|
| `Unknown token on Base: DAI` | Symbol not listed for this chain. |
| `Invalid amount: use a non-negative decimal with at most 6 decimal places` | Malformed amount or too many decimals. |
| `Amount exceeds the supported Lua integer range` | Amount too large in base units. |

These three messages leave the CLI running. An invalid recipient, an RPC
error or a rejected transaction ends the program
([why](architecture.md#when-a-run-stops)).

Type `/q`, `/exit` or `/end`, or press Ctrl-D on an empty line, to quit. Tab
completes command names. All keys are listed in [CLI](lua-api.md#cli).

## Add a command

Commands are plain Lua functions registered on the CLI in `program.lua`.
They run inside the program coroutine, so they can yield operations. This
example adds `/balance <symbol> <owner>`, which reads an ERC-20 balance with
`eth_call`. Add it before the `return` at the end of `program.lua`:

```lua
local balanceOf = Call.compile("balanceOf", { "address" })

local function balance_(token_symbol, owner)
    local token = tokens[token_symbol] and tokens[token_symbol][Chain]
    if not token then
        print("Unknown token on " .. Chain.name .. ": " .. tostring(token_symbol))
        return
    end
    local result = send_op(Op.new("eth_call", balanceOf(owner), token.address))
    print(token_symbol .. " balance (base units, hex): " .. result)
end

Cli.add(Command.compile("/balance", balance_))
```

`Call.compile` runs once, when `program.lua` loads. Each `/balance` creates a
Call with the owner address, wraps it in an Op with the token as destination,
and yields it. The kernel returns the raw 32-byte result as hex.

For the full module reference see [Lua API](lua-api.md); for what each
operation needs and returns see [operations](operations.md).
