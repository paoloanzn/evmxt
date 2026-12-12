# Startup contract: the kernel loads config.lua, then runs main from the table
# program.lua returns. Lua output goes to stdout; failures go to stderr and the
# process exits 1. Cases here make no RPC requests, so no mock is involved.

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

mv config.lua config.lua.saved
expect_process 'T1.4: a missing config.lua stops startup' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
Failed to load configuration: cannot open config.lua: No such file or directory
STDERR
mv config.lua.saved config.lua

cp config.lua config.lua.saved
printf 'global_config = { evm = { rpc_url = 5 } }\n' > config.lua
expect_process 'T1.5: a chain setting of the wrong type stops startup' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
global_config.evm.rpc_url must be a string
STDERR
mv config.lua.saved config.lua

cp config.lua config.lua.saved
printf 'rpc_url = "http://127.0.0.1:9/"\n' > config.lua
expect_process 'T1.6: config.lua must define a global_config table' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
global_config must be a table
STDERR

printf 'error("bad config", 0)\n' > config.lua
expect_process 'T1.7: an error raised by config.lua is reported' 1 \
    "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
Failed to load configuration: bad config
STDERR

mv config.lua.saved config.lua

rm program.lua
expect_process 'T1.8: a missing program.lua is reported' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(lua) error: Error loading program.lua: cannot open program.lua: No such file or directory
STDERR

printf 'local = 1\n' > program.lua
expect_process 'T1.9: a syntax error in program.lua is reported' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(lua) error: Error loading program.lua: program.lua:1: <name> expected near '='
STDERR

printf 'error("load failed", 0)\n' > program.lua
expect_process 'T1.10: an error while running program.lua is reported' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(lua) error: Error running program.lua: load failed
STDERR

printf 'return "main"\n' > program.lua
expect_process 'T1.11: program.lua must return a table' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: program.lua must return a table
STDERR

printf 'return { main = "not a function" }\n' > program.lua
expect_process 'T1.12: the returned table must hold a main function' 1 \
    env RPC_URL=http://127.0.0.1:9/unused "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
(c) error: program.lua must return a table containing 'main = function() ... end'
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
(lua) error: main failed
STDERR
