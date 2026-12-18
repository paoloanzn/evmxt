# Kernel tests

This suite tests the `stx` executable only through what a Lua program and
a JSON-RPC node can observe: the files the kernel reads, the JSON-RPC
requests it sends, its stdout and stderr, and its exit status. No case reads
or links `kernel/` code, so a rewritten kernel has to pass the same cases
without editing them. This page explains how a run works, how to run the
suite, what it covers, how the mock node behaves, and how to add a case.

## How a run works

1. `tests/run.sh` resolves the kernel executable. It uses `APP` when that is
   set; otherwise it builds the kernel and the Lua extensions with
   `zig build -Dui=headless`. The headless UI backend draws nothing: it
   prints each window as text and plays a script of clicks and typing, so
   `007-ui.sh` runs without a display. A kernel built for the desktop fails
   that file.
2. Each numbered file (`001-boot.sh` … `007-ui.sh`) gets a fresh
   project directory. It holds a copy of `lua-lib/` and `plugins/` and a default
   `config.lua` that gives every chain the mock as its node: `RPC_URL` for
   EVM and Solana, `WS_URL` for Hyperliquid. All cases in a file share this
   directory, in order.
3. A case writes `program.lua`, and when it needs a node, an exchange file
   listing the requests it expects.
4. `expect_process` runs the command with an empty environment, apart from
   `PATH`, a disposable `HOME` and `TMPDIR`, `LC_ALL=C` and `TZ=UTC`. Stdin
   is `/dev/null`.
5. The runner compares the exit status, then stdout and stderr byte for byte,
   against the expected values written in the case. The first mismatch stops
   the whole run.

## Running the suite

| Requirement | Why |
|---|---|
| POSIX `sh`, `cmp`, `diff`, `mktemp` | The runner. |
| Ruby, standard library only | The mock node, `tests/mock-rpc.rb`. |
| A built `stx` | The program under test. |
| Zig 0.17.1 | Builds `stx` when `APP` is not set. |
| `lua-lib/extensions/extensions.so` | `Call.compile` loads it to compute selectors. `zig build` builds it. |

Run every file, or one file:

```bash
sh tests/run.sh
```

```bash
sh tests/run.sh tests/004-rpc-reads.sh
```

To skip the build and test an executable that is already built, set `APP`:

```bash
APP=/absolute/path/to/stx sh tests/run.sh
```

CI runs the same suite on Linux for every pull request and every push to
`master`, together with `shellcheck` on the test scripts and `ruby -wc` on the
mock node. See `.github/workflows/tests.yml`.

| Variable | Default | Effect |
|---|---|---|
| `APP` | run `zig build -Dui=headless`, then use `zig-out/bin/stx` | Absolute path of the executable to test. A relative path is rejected. |
| `TMPDIR` | `/tmp` | Where the run directory is created. It is deleted when the run ends. |

A passing run prints each case and command, then one line per file:

```text
# T1.1: a program whose main returns normally exits 0 with its output
  $ [env] [RPC_URL=http://127.0.0.1:9/unused] [/path/to/stx]
...
ok: 001-boot.sh (13 cases)
ok: 002-protocol.sh (20 cases)
ok: 003-wallet.sh (30 cases)
ok: 004-rpc-reads.sh (36 cases)
ok: 005-transactions.sh (38 cases)
ok: 006-call-encoding.sh (30 cases)
```

A failing case prints each difference, then `FAIL` with the case name, and the
runner exits 1. This is the kernel from before the exit-status fix, run
against `002-protocol.sh`:

```text
# T2.2: yielding a value that is not a table stops the program
  $ [ruby] [/path/to/tests/mock-rpc.rb] [no-rpc.jsonl] [/path/to/stx]
  status: expected 1, got 0
  stdout differs:
--- .../capture/stdout.expected
+++ .../capture/stdout.actual
@@ -1 +1,2 @@
 before
+stx: error: yielded value must be a table
  stderr differs:
--- .../capture/stderr.expected
+++ .../capture/stderr.actual
@@ -1 +0,0 @@
-stx: error: yielded value must be a table
FAIL: T2.2: yielding a value that is not a table stops the program
```

## What the suite covers

The cases pin down the following contract:

- **Startup:** the kernel reads `config.lua` and then `program.lua` from its
  working directory. `config.lua` must set `global_config` to a table,
  with one table of settings per chain, such as `global_config.evm.rpc_url`,
  a string. `program.lua` must return a table with a `main` function, which the
  kernel runs.
- **Yield protocol:** `main` yields one table at a time. For an `Op` table
  (`index`, `data`, `to`), the kernel performs the operation, and the result
  becomes the return value of `coroutine.yield`. `{ async = <Op> }` sends the
  operation without waiting and returns a promise, `{ promise = <n> }`, that
  `main` yields later for the result. Operations run one at a time, in send
  order, while `main` keeps going. Bad operation data stops the program when
  the operation is sent; any other failure stops it at `main`'s next yield.
  Operations left when `main` returns run before the program exits.
- **Windows:** `{ open = path, props = table }` opens a window file
  (`lua-lib/ui/window.lua`) in the Lua state of a free window slot, with
  globals of its own: a window never sees those of the window that held
  the slot before it. The file returns a
  `title`, `update(state, events, fx)` and `view(state)`, and optionally
  `init(props)`. Each batch of events runs `update`, then `view`. `fx.send`
  runs an Op whose result comes back as an `op` event; `fx.open` and
  `fx.close` open another window and close this one. The run ends when
  `main` has returned and no window is open. With the headless backend,
  each window whose frame changed is printed whenever every window is idle,
  then the next line of `global_config.ui.script` is played.
- **Output:** Lua's `print` writes to stdout. Every error, from the kernel,
  from Lua or from the configuration, is one line on stderr:
  `stx: error: <message>`. The first error stops the program.

| Exit status | Meaning |
|---|---|
| `0` | `main` returned. |
| `1` | Configuration, loading, a Lua error, a malformed yield or a failed operation stopped the program. |
| `98` | The mock node received an unexpected or malformed request, or a request it expected never arrived. Only `mock-rpc.rb` uses this status. |

| File | Covers | Cases |
|---|---|---|
| `001-boot.sh` | Configuration errors, loading `program.lua`, the shape of the returned table, errors in `main`. | 13 |
| `002-protocol.sh` | Results flowing back into `main`, async sends and their promises, and malformed yields: a non-table, zero or two values, a bad or unknown index, an unknown or reused promise, bad data in an async Op. | 20 |
| `003-wallet.sh` | `wallet_create` output, `set_wallet` key validation and replacement, a separate active wallet per chain, reads without a wallet. | 30 |
| `004-rpc-reads.sh` | Chain ID, nonce, balances, slot, blockhash and `eth_call`: request params, result parsing, RPC and HTTP errors, missing wallet or node; exchange reads posted over WebSocket, their answers as Lua values, refusals and unreadable reads. | 36 |
| `005-transactions.sh` | Signed EIP-1559 transfers and the nonce advancing; one signed transaction from a list of calls, a fresh blockhash per send, the wallet as only signer, unreadable targets; signed actions posted over WebSocket (the EIP-712 typed data each Call names, over the action's hash or its fields, vault, expiry, network fields, nonces from the clock), answers as Lua values, skipped messages, refusals and missing replies; missing prerequisites, rejected sends, invalid replies. | 38 |
| `006-call-encoding.sh` | Compiled calls encoded as ABI calldata, Borsh instruction data and MessagePack actions: every type, nesting, prefixes, canonical decimals and hex, and argument errors that name their path. | 30 |
| `007-ui.sh` | Windows drawn by the headless backend: views filled from state, scripted clicks, typing, choices and toggles, Ops sent as effects, windows opening and closing each other, globals not shared across a window slot, and failures that stop the run: a missing file, a view that does not compile (named by its path), a missing title, an error in `update`, a failed Op, and script lines that name nothing. | 12 |

Expected values were computed with implementations independent of stx:
eth-account and eth_abi for EVM calldata, addresses, signed transactions and
hashes; solders for Solana keys, addresses, signed transactions and
signatures; borsh-construct for Borsh instruction data; the Hyperliquid Python
SDK for action signatures. They were never copied
from stx's own output, so the cases check that encoding and signing are
correct, not merely unchanged. These tools are not dependencies of the suite.
The comment above each file's constants lists the inputs used.
`wallet_create` returns random keys, so its cases check properties instead:
length and encoding, two wallets differing, and the created key controlling
the created address.

## The mock node

`mock-rpc.rb` stands in for a node: JSON-RPC over HTTP and JSON messages over
WebSocket, on one port. It listens on `127.0.0.1` on a free port, runs the
command with `RPC_URL` (`http://`) and `WS_URL` (`ws://`) pointing at itself,
and exits with the command's exit status. The default `config.lua` gives every chain
`RPC_URL` or `WS_URL`, so one mock answers every chain's requests, in the
order the case lists them.

```bash
ruby tests/mock-rpc.rb EXCHANGES COMMAND [ARG...]
```

EXCHANGES lists the requests the command must send, in order, one JSON object
per line. Blank lines and lines starting with `#` are skipped.

| Field | Type | Default | Notes |
|---|---|---|---|
| `method` | string | required | Must equal the request's `method`. |
| `params` | any JSON | required | Must equal the request's `params`. Objects must have exactly the same keys. `"*"` matches any value. |
| `result` | any JSON | `null` | Sent as `result`. In a string result, `$N` is replaced by the value the Nth `"*"` matched. |
| `error` | object | none | Sent as `error`, in place of `result`. |
| `http_status` | integer | `200` | The HTTP status of the reply. |
| `body` | string | none | Sent verbatim as the reply body, instead of a JSON-RPC response. |

```json
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_getBalance","params":["0x2c75...","latest"],"error":{"code":-32000,"message":"unavailable"}}
{"method":"eth_chainId","params":[],"http_status":500,"body":"{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"}"}
{"method":"eth_call","params":[{"to":"0x...dead","data":"0x5c36b186","from":"*"},"latest"],"result":"$1"}
```

The last line replies with whatever sender the kernel sent. T3.3 uses this to
check that a created private key controls the created address.

The mock also requires every request to be a `POST` with
`Content-Type: application/json`, and its body to be a JSON-RPC 2.0 object
with an `id`. A JSON-RPC reply echoes that `id`. When a request breaks any of
these rules or differs from the next exchange, the mock replies with HTTP 500.
After the command exits, it prints the reason and exits 98:

```text
stx: error: Failed to query eth_chainId
mock-rpc: request 1 differs:
  expected: {"method":"eth_chainId","params":["x"]}
  actual:   {"jsonrpc":"2.0","method":"eth_chainId","id":1,"params":[]}
```

An empty EXCHANGES file therefore asserts that the kernel sends no request at
all. Cases that should not touch the network use `no-rpc.jsonl` for this.

### WebSocket messages

An exchange with `message` in place of `method` and `params` is one text
message the command must send over a WebSocket connection. The command may
open connections at any time; opening one is not an exchange.

| Field | Type | Default | Notes |
|---|---|---|---|
| `message` | any JSON | required | Must equal the message, parsed as JSON (or as text when it is not JSON). `"*"` matches any value. |
| `replies` | array | `[]` | Messages sent back in order. Each is a JSON value, or `{"text": "..."}` for raw text. A string that is exactly `"$N"` becomes the value the Nth `"*"` matched, of any type; `$N` inside a longer string becomes its text. |
| `ping` | boolean | `false` | Send a ping before the replies; the command must answer it. |
| `frames` | integer | `1` | Split each reply into this many frames. |
| `close` | boolean | `false` | Close the connection after the replies. |

```json
{"message":{"op":"subscribe","id":"*","topic":"trades"},"replies":[{"id":"$1","ok":true}]}
```

A message that differs from the next exchange closes the connection, and the
mock exits 98 as above.

## Writing a case

1. Add the case to the file for its area. Start a new `NNN-topic.sh` file only
   for a new area: the runner picks up every file matching
   `[0-9][0-9][0-9]-*.sh`.
2. Give it the next `T<file>.<n>` ID, and a name that states the behavior,
   not the input.
3. Write the program, the exchanges and the expected output next to each other:

```sh
cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return { main = function() print(coroutine.yield(Op.new("evm.get_chain_id", nil))) end }
LUA
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x1"}
RPC
expect_process 'T4.36: evm.get_chain_id returns mainnet as 1' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
1
STDOUT
STDERR
```

In `expect_process`, the arguments are the case name, the expected exit
status and the command. The first heredoc holds the expected stdout and the
one on file descriptor 3 the expected stderr. An empty heredoc means no output
at all. Quote the heredoc delimiter (`<<'LUA'`) unless the text uses shell
variables such as `$KEY`.

Conventions the existing cases follow:

- **Build programs with `lua-lib`.** Use `Op`, `Call` and `Gas`, the API real
  programs use. Yield a raw table only for input that `lua-lib` would reject
  before the kernel saw it, such as an unknown index, a missing destination or
  a promise the kernel never returned.
- **Derive expected output from the promised behavior.** Take values that
  need computing from an independent tool, and note their inputs in the file.
- **Fix the contract before the expectation.** When a case fails, decide
  whether the contract changed before you edit the expected output.
- **List variants as a table.** When one case runs over several inputs, read
  them line by line from a heredoc on file descriptor 5:
  `while IFS='|' read -r name value <&5; do ... done 5<<'VALUES'`.
  `expect_process` uses descriptors 3 and 4, so the table must not.
- **Restore shared files.** Cases in one file share the project directory. A
  case that replaces `config.lua` must restore it before the next case.

## Limitations

- **The run stops at the first failure.** It reports no later cases.
