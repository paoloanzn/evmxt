# Testing evmxt

Each case runs the built `evmxt` in a fresh directory. It reads `config.lua` and `program.lua` at startup just as it normally would. The shell checks what the executable prints on stdout and stderr and how it exits. Cases that check network behavior also start a local Ethereum JSON-RPC endpoint. No live node, credentials, or `.env` are needed.

## Run

```sh
sh tests/run.sh                            # build and run the full suite
sh tests/run.sh tests/006-transactions.sh  # build and run one file
EVMXT_BIN=./build/evmxt sh tests/run.sh    # use an existing executable without rebuilding
```

The shell runner calls [`build.sh`](../build.sh) unless `EVMXT_BIN` is set. Use `RUBY=/path/to/ruby` to select an interpreter. To inspect a failure, set `EVMXT_TEST_KEEP=1`; the runner prints the path to the saved run. `EVMXT_TEST_WORKDIR=/path` creates and keeps a fresh run beneath that directory. Output such as `not ok 005 - T6.5: …` identifies directory `005` in that run and the stable case `T6.5` in the shell file. The directory holds the startup files, expected and actual output, and (for RPC cases) `server.stderr`.

## Coverage and boundaries

| Cases | What they check |
| --- | --- |
| [Runtime](001-runtime.sh) | Configuration and program loading, separate Lua states, `main`, coroutine errors, yield shape and dispatch bounds |
| [Wallet and gas](002-wallet-gas.sh) | Fresh wallet fields, activation, nonce without a wallet, gas settings, invalid operation payloads |
| [Account RPC](003-account-rpc.sh) | Chain ID, pending nonce, latest balance, wallet switching, quantity limits, HTTP and JSON-RPC failures |
| [Read-only calls](004-eth-call.sh) | Calldata for all ABI kinds, nested offsets, large payloads, optional sender, raw and empty results |
| [ABI validation](005-abi-validation.sh) | Rejection of invalid destinations, compiled descriptors, argument values and array/tuple shapes before any request |
| [Transactions](006-transactions.sh) | Setup preconditions, signed EIP-1559 bytes, returned hashes, nonce increments across submissions, simulation without a state change |

The binary is the boundary. The fixture uses the public `Op` and `Gas` Lua constructors and supplies compiled `Call` tables directly. This tests the kernel's ABI encoder without testing the separate selector compiler, OS keychain, plugins, or interactive example application. Signed transaction vectors use public test key 1 and pin the current deterministic signature as well as the unsigned fields.

Configuration failures exit 1 and report on stderr. Many runtime errors report on stdout and exit 0, so checking status alone would miss them.

## Write a case

In a numbered shell file, name the behavior, write the startup program, and give the expected exit status and both output streams:

```sh
test_case "T7.1: evmxt calls the main function returned by program.lua"
cat > program.lua <<'LUA'
return {main = function()
    print('hello from main')
end}
LUA
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
hello from main
STDOUT
STDERR
```

`test_case` enters a fresh directory with a default `config.lua`. Overwrite or remove it only to test configuration behavior. `expect_evmxt` runs the binary there with no arguments. The heredocs are compared byte for byte, including trailing newlines; the empty `STDERR` block means nothing may be printed there.

For a network test, supply a scenario name after the status, as in `expect_evmxt 0 account-state`. The runner points `evmxt` at the local [Ruby endpoint](mock-rpc.rb), which uses only the standard library. The scenario specifies the expected methods, parameters, order, and replies. A missing, extra, or mismatched request fails the test independently of terminal output. Use `no-requests` when contacting the node would itself be a bug; omit the scenario to run without a node. See [the account cases](003-account-rpc.sh) for examples.
