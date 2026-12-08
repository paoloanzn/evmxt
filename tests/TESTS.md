# Kernel black-box tests

These tests treat the `evmxt` executable as a black box. They check only what a
Lua program and the Ethereum node can observe. Nothing in them depends on how
`kernel/` is written, so a rewritten kernel must pass the same suite unchanged.

## What the tests cover

Each test case runs the kernel in a fresh project folder. The case writes its
own `config.lua` and `program.lua` there, and `lua-lib/` is copied from the
checkout. The contract the tests check:

- **Startup:** `config.lua` must set `global_config.rpc_url` to a string.
  `program.lua` must return `{ main = function ... end }`. The kernel runs
  `main`. `001-boot.sh` covers this.
- **Yield protocol:** `main` yields one `Op` table at a time. The kernel runs
  that operation and resumes `main` with its result. `002-protocol.sh` covers
  this.
- **Operations:** the operations defined in `lua-lib/ops.lua`, and the JSON-RPC
  requests they send. `003-wallet.sh`, `004-rpc-reads.sh` and
  `005-transactions.sh` cover these.
- **Exit status:** the kernel exits with 0 only when `main` finishes. Any
  error, whether from configuration, loading, Lua, the protocol or an
  operation, goes to stderr and the kernel exits with 1. Output from Lua's
  `print` goes to stdout.

Programs use `lua-lib` (`Op`, `Call`, `Gas`), which is how real programs talk
to the kernel. Raw tables are used only to send malformed input that `Op.new`
would refuse before the kernel ever saw it.

Expected calldata, addresses and signed transactions come from an independent
implementation (eth-account / eth_abi). They were never copied from evmxt's own
output. Each case that relies on these values says which inputs produced them.

## Running

Ruby (standard library only) is required for the mock node.

```sh
sh tests/run.sh                        # build with the presets, run every file
sh tests/run.sh tests/004-rpc-reads.sh # one file
APP=/abs/path/to/evmxt sh tests/run.sh # skip the build, test this executable
ctest --test-dir build                 # after a normal build of both presets
```

`lua-lib/c-bindings/bindings.so` must be built (preset `c-bindings`), because
`Call.compile` loads it. The run stops at the first failing case. It prints
the case ID, the command, the exit status and a diff of stdout and stderr.

## The mock node

`mock-rpc.rb EXCHANGES COMMAND...` starts a JSON-RPC server on `127.0.0.1` at
an unused port. It then runs COMMAND with `RPC_URL` pointing at that server,
and exits with COMMAND's exit status. EXCHANGES lists the requests COMMAND must
send, in order, one JSON object per line:

```json
{"method":"eth_chainId","params":[],"result":"0x2105"}
{"method":"eth_call","params":[{"to":"0x...","data":"0x...","from":"*"},"latest"],"result":"$1"}
{"method":"eth_chainId","params":[],"error":{"code":-32000,"message":"down"}}
{"method":"eth_chainId","params":[],"http_status":500,"body":"raw reply"}
```

- A `"*"` in `params` matches any value. The Nth such match replaces `$N`
  inside a string `result`.
- The mock fails the case with exit status 98 and a `mock-rpc:` line on stderr
  in three situations: a request that differs from the next expected one, a
  request that is not valid JSON-RPC, and an expected request that never
  arrives.
- An empty EXCHANGES file therefore asserts that the kernel sends no request
  at all.

## Writing a case

Add it to the numbered file for its area, or start a new `NNN-topic.sh` file.
Give it the next `T<file>.<n>` ID and a name that states the behavior. Write
the program, the expected requests and the exact expected output next to each
other:

```sh
cat > program.lua <<'LUA'
local Op = require("lua-lib.ops").Op
return { main = function() print(coroutine.yield(Op.new("get_chain_id", nil))) end }
LUA
cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x1"}
RPC
expect_process 'T4.99: get_chain_id returns mainnet as 1' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
1
STDOUT
STDERR
```

The first heredoc holds the expected stdout and the one on fd 3 the expected
stderr. Both are compared byte for byte, and an empty heredoc means no output.
Base each expectation on the promised behavior. If a case fails, first decide
whether the contract changed before you edit the expected output.
