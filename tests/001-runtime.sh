#!/bin/sh

test_case "T1.1: config runs before program.lua, in a separate Lua state"
printf '%s\n' 'print("config"); sentinel = true; global_config = {rpc_url=""}' > config.lua
cat > program.lua <<'LUA'
print('program')
return {main = function()
    assert(global_config == nil and sentinel == nil)
    print('main')
    return 'not printed'
end}
LUA
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
config
program
main
STDOUT
STDERR

test_case "T1.2: a missing configuration fails startup on stderr"
rm config.lua
expect_evmxt 1 <<'STDOUT' 3<<'STDERR'
STDOUT
Failed to load configuration: cannot open config.lua: No such file or directory
STDERR

test_case "T1.3: an error evaluating config stops startup"
printf '%s\n' 'error("bad config", 0)' > config.lua
expect_evmxt 1 <<'STDOUT' 3<<'STDERR'
STDOUT
Failed to load configuration: bad config
STDERR

test_case "T1.4: global_config is required"
: > config.lua
expect_evmxt 1 <<'STDOUT' 3<<'STDERR'
STDOUT
global_config must be a table
STDERR

test_case "T1.5: rpc_url must be a string"
printf '%s\n' 'global_config = {rpc_url = 9}' > config.lua
expect_evmxt 1 <<'STDOUT' 3<<'STDERR'
STDOUT
global_config.rpc_url must be a string
STDERR

test_case "T1.6: a missing program is reported on stdout"
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(lua) error: Error loading program.lua: cannot open program.lua: No such file or directory
STDOUT
STDERR

test_case "T1.7: an error evaluating program.lua is distinct from an error in main"
printf '%s\n' 'error("bad program", 0)' > program.lua
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(lua) error: Error running program.lua: bad program
STDOUT
STDERR

test_case "T1.8: program.lua must return a table"
printf '%s\n' 'return 1' > program.lua
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: program.lua must return a table
STDOUT
STDERR

test_case "T1.9: main must be callable"
printf '%s\n' 'return {main = true}' > program.lua
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: program.lua must return a table containing             'main = function() ... end'
STDOUT
STDERR

test_case "T1.10: errors raised in main stop the coroutine"
cat > program.lua <<'LUA'
return {main = function()
    print('started')
    error('bad main', 0)
    print('not reached')
end}
LUA
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
started
(lua) error: bad main
STDOUT
STDERR

yield_program() {
    cat > program.lua <<LUA
return {main = function()
    coroutine.yield($1)
    print('unexpected resume')
end}
LUA
}

test_case "T1.11: yielding two values stops main"
yield_program '1, 2'
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: Unexpected number of                     yielded values: 2
STDOUT
STDERR

test_case "T1.12: yielded operations must be tables"
yield_program 'false'
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: yielded value must be table
STDOUT
STDERR

test_case "T1.13: operation indices must be integers"
yield_program '{index = "1"}'
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: Op.index must be an integer
STDOUT
STDERR

test_case "T1.14: negative operation indices are rejected"
yield_program '{index = -1}'
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: Unknown operation index
STDOUT
STDERR

test_case "T1.15: out-of-range operation indices are rejected"
yield_program '{index = 8}'
expect_evmxt 0 <<'STDOUT' 3<<'STDERR'
(c) error: Unknown operation index
STDOUT
STDERR
