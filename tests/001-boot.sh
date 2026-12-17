# Startup: the kernel loads config.lua, then runs main from the table
# program.lua returns. Lua output goes to stdout; failures go to stderr and the
# process exits 1. No case here makes a request, so no mock node is involved.

cp config.lua default-config.lua

cat > program.lua <<'LUA'
return { main = function() print("hello from main") end }
LUA
expect_process 'T1.1: a program whose main returns normally exits 0 with its output' 0 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
hello from main
STDOUT
STDERR

cat > program.lua <<'LUA'
return { main = function() return 1, "ignored" end }
LUA
expect_process 'T1.2: values returned by main are ignored' 0 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
STDERR

cat > program.lua <<'LUA'
print("loading")
return { main = function() print("running") end }
LUA
expect_process 'T1.3: program.lua top-level code runs once, before main' 0 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
loading
running
STDOUT
STDERR

rm config.lua
expect_process 'T1.4: a missing config.lua stops startup' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: failed to load config.lua: cannot open config.lua: No such file or directory
STDERR

cat > config.lua <<'LUA'
global_config = { evm = { rpc_url = 5 } }
LUA
expect_process 'T1.5: a chain setting of the wrong type stops startup' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: global_config.evm.rpc_url must be a string
STDERR

cat > config.lua <<'LUA'
rpc_url = "http://127.0.0.1:9/"
LUA
expect_process 'T1.6: config.lua must define a global_config table' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: global_config must be a table
STDERR

cat > config.lua <<'LUA'
error("bad config", 0)
LUA
expect_process 'T1.7: an error raised by config.lua is reported' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: failed to load config.lua: bad config
STDERR

cp default-config.lua config.lua

rm program.lua
expect_process 'T1.8: a missing program.lua is reported' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: failed to load program.lua: cannot open program.lua: No such file or directory
STDERR

cat > program.lua <<'LUA'
local = 1
LUA
expect_process 'T1.9: a syntax error in program.lua is reported' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: failed to load program.lua: program.lua:1: <name> expected near '='
STDERR

cat > program.lua <<'LUA'
error("load failed", 0)
LUA
expect_process 'T1.10: an error while running program.lua is reported' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: failed to run program.lua: load failed
STDERR

cat > program.lua <<'LUA'
return "main"
LUA
expect_process 'T1.11: program.lua must return a table' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: program.lua must return a table
STDERR

cat > program.lua <<'LUA'
return { main = "not a function" }
LUA
expect_process 'T1.12: the returned table must hold a main function' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: program.lua must return a table containing 'main = function() ... end'
STDERR

cat > program.lua <<'LUA'
return {
    main = function()
        print("before the error")
        error("main failed", 0)
    end
}
LUA
expect_process 'T1.13: an error in main keeps earlier output and exits 1' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
before the error
STDOUT
stx: error: main failed
STDERR
