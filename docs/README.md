# evmxt documentation

These pages document evmxt as it is in this repository. If you are new to the
project, read the [root README](../README.md) first. evmxt is early-stage:
APIs and operation indices may change between commits.

The pages build on each other in the order listed below.

## Getting started

Read first: from clone to a running session.

| Page | Covers |
|---|---|
| [Getting started](getting-started.md) | Requirements, building both targets, `.env`, Linux keyring setup, the first run, `/transfer`, adding a command. |

## Concepts

Read before writing programs or changing the kernel.

| Page | Covers |
|---|---|
| [Architecture](architecture.md) | Lua program and C kernel, the run lifecycle, when a run stops, runtime state, why the Op boundary and the separate bindings library exist, wallet storage and its security limits. |

## Reference

Look things up while writing programs and plugins.

| Page | Covers |
|---|---|
| [Operations](operations.md) | The eight kernel operations: payload, result, requirements, RPC method, state changes and error messages. |
| [Lua API](lua-api.md) | Program contract, Op, Call and ABI value rules, Gas, keychain wallet store, chains, tokens, CLI, ERC-20 and Uniswap V3 plugins, configuration. |

## Contributing

Read before changing the build, the kernel or the bindings.

| Page | Covers |
|---|---|
| [Development](development.md) | Build presets, the secp256k1 overlay port, kernel modules and encoding internals, code conventions, adding operations, bindings and plugins, known issues. |

## Conventions used in these pages

- `bash` blocks are commands to run from the repository root. `lua` blocks are
  program code. `text` blocks are terminal output.
- Lua-side error messages were captured from real runs of the Lua modules.
  Kernel output (`(c) error:` and `(lua) error:` lines, startup output) is
  shown as the code prints it; addresses and hashes are examples.
- evmxt reads `.env`, `config.lua` and `program.lua` from the current
  directory, so every command assumes you are in the repository root.
