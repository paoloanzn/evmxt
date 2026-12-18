# Windows: program.lua opens window files (lua-lib/ui/window.lua), each a
# reducer, update(state, events, fx), and a view of compiled widgets
# (lua-lib/ui/view.lua). The kernel under test draws with the headless
# backend (zig build -Dui=headless): whenever every window is idle, it prints
# each window whose frame changed as an indented tree of widgets, then plays
# the next line of the script named by global_config.ui.script, echoed as
# "> line". At the end of the script it closes every window. The run ends
# when main has returned and no window is open.
# Cases run behind the mock node with no expected requests, unless they list
# the requests they expect.

: > no-rpc.jsonl
echo 'global_config.ui = { script = "ui.script" }' >> config.lua
mkdir ui

cat > program.lua <<'LUA'
local window = require("lua-lib.ui.window")
return { main = function()
    window.open("ui/counter.lua", { start = 5 })
    print("main returned")
end }
LUA
cat > ui/counter.lua <<'LUA'
local v = require("lua-lib.ui.view")
local layout = v.compile(v.column {
    v.text("Counter"),
    v.number { value = "count", prefix = "n = " },
    v.button { id = "add", label = "Add" },
})
return {
    title = "Counter",
    init = function(props) return { count = props.start } end,
    update = function(state, events)
        for _, e in ipairs(events) do
            if e.kind == "click" and e.id == "add" then state.count = state.count + 1 end
            if e.kind == "close" then print("closed at", state.count) end
        end
        return state
    end,
    view = function(state) return layout({ count = state.count }) end,
}
LUA
cat > ui.script <<'SCRIPT'
click Counter add
# comments and blank lines are skipped

click Counter add
SCRIPT
expect_process 'T7.1: a window starts from init(props), and each event runs update then view' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
main returned
[Counter]
  column
    text "Counter"
    number "n = 5"
    button add "Add"
> click Counter add
[Counter]
  column
    text "Counter"
    number "n = 6"
    button add "Add"
> click Counter add
[Counter]
  column
    text "Counter"
    number "n = 7"
    button add "Add"
closed at	7
STDOUT
STDERR

cat > ui/form.lua <<'LUA'
local v = require("lua-lib.ui.view")
local layout = v.compile(v.column {
    v.input { id = "size", placeholder = "Size", value = "size" },
    v.select { id = "side", options = { "buy", "sell" }, value = "side" },
    v.toggle { id = "reduce", label = "Reduce only", value = "reduce" },
    v.button { id = "send", label = "Send", disabled = "empty" },
    v.when("reduce", v.text("reduce only")),
    v.each("orders", v.row {
        v.text { value = 1 },
        v.number { value = 2, decimals = 2 },
        v.button { id = "cancel", label = "x" },
    }),
    v.table { columns = { "Coin", "Size" }, rows = "orders" },
})
return {
    title = "Order form",
    update = function(state, events)
        for _, e in ipairs(events) do
            print(e.kind, e.id, e.index, e.value)
            if e.id == "size" then state.size = e.value end
            if e.id == "side" then state.side = e.value end
            if e.id == "reduce" then state.reduce = e.value end
            if e.kind == "submit" or e.id == "send" then
                table.insert(state.orders, { state.side, tonumber(state.size) })
                state.size = ""
            end
            if e.id == "cancel" then table.remove(state.orders, e.index) end
        end
        return state
    end,
    view = function(state)
        return layout({ size = state.size, side = state.side, reduce = state.reduce,
            empty = state.size == "", orders = state.orders })
    end,
}
LUA
cat > program.lua <<'LUA'
local window = require("lua-lib.ui.window")
return { main = function()
    window.open("ui/form.lua", { size = "", side = "buy", reduce = false, orders = {} })
end }
LUA
cat > ui.script <<'SCRIPT'
type Order_form size 1.5
choose Order_form side sell
click Order_form send
toggle Order_form reduce
type Order_form size 2
submit Order_form size
click Order_form cancel:1
SCRIPT
expect_process 'T7.2: inputs, selects, toggles, lists and tables send events and show state' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
[Order form]
  column
    input size "" (Size)
    select side buy*|sell
    toggle reduce "Reduce only" off
    button send "Send" disabled
    table Coin Size
> type Order_form size 1.5
change	size	nil	1.5
[Order form]
  column
    input size "1.5" (Size)
    select side buy*|sell
    toggle reduce "Reduce only" off
    button send "Send"
    table Coin Size
> choose Order_form side sell
change	side	nil	sell
[Order form]
  column
    input size "1.5" (Size)
    select side buy|sell*
    toggle reduce "Reduce only" off
    button send "Send"
    table Coin Size
> click Order_form send
click	send	nil	nil
[Order form]
  column
    input size "" (Size)
    select side buy|sell*
    toggle reduce "Reduce only" off
    button send "Send" disabled
    row:1
      text:1 "sell"
      number:1 "1.50"
      button cancel:1 "x"
    table Coin Size
    row 1: sell 1.5
> toggle Order_form reduce
change	reduce	nil	true
[Order form]
  column
    input size "" (Size)
    select side buy|sell*
    toggle reduce "Reduce only" on
    button send "Send" disabled
    text "reduce only"
    row:1
      text:1 "sell"
      number:1 "1.50"
      button cancel:1 "x"
    table Coin Size
    row 1: sell 1.5
> type Order_form size 2
change	size	nil	2
[Order form]
  column
    input size "2" (Size)
    select side buy|sell*
    toggle reduce "Reduce only" on
    button send "Send"
    text "reduce only"
    row:1
      text:1 "sell"
      number:1 "1.50"
      button cancel:1 "x"
    table Coin Size
    row 1: sell 1.5
> submit Order_form size
submit	size	nil	2
[Order form]
  column
    input size "" (Size)
    select side buy|sell*
    toggle reduce "Reduce only" on
    button send "Send" disabled
    text "reduce only"
    row:1
      text:1 "sell"
      number:1 "1.50"
      button cancel:1 "x"
    row:2
      text:2 "sell"
      number:2 "2.00"
      button cancel:2 "x"
    table Coin Size
    row 1: sell 1.5
    row 2: sell 2
> click Order_form cancel:1
click	cancel	1	nil
[Order form]
  column
    input size "" (Size)
    select side buy|sell*
    toggle reduce "Reduce only" on
    button send "Send" disabled
    text "reduce only"
    row:1
      text:1 "sell"
      number:1 "2.00"
      button cancel:1 "x"
    table Coin Size
    row 1: sell 2
close	nil	nil	nil
STDOUT
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"result":"0x2105"}
RPC
cat > ui/chain.lua <<'LUA'
local v = require("lua-lib.ui.view")
local Op = require("lua-lib.ops").Op
local layout = v.compile(v.column {
    v.button { id = "load", label = "Load", disabled = "busy" },
    v.number { value = "chain" },
})
return {
    title = "Chain",
    init = function() return { busy = false, chain = 0 } end,
    update = function(state, events, fx)
        for _, e in ipairs(events) do
            if e.id == "load" then
                state.busy = true
                fx.send("chain", Op.new("evm.get_chain_id"))
            elseif e.kind == "op" and e.id == "chain" then
                state.busy, state.chain = false, e.value
            end
        end
        return state
    end,
    view = function(state) return layout(state) end,
}
LUA
cat > program.lua <<'LUA'
return { main = function() require("lua-lib.ui.window").open("ui/chain.lua") end }
LUA
cat > ui.script <<'SCRIPT'
click Chain load
SCRIPT
expect_process 'T7.3: fx.send runs an Op, and its result comes back as an op event' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
[Chain]
  column
    button load "Load"
    number "0"
> click Chain load
[Chain]
  column
    button load "Load"
    number "8453"
STDOUT
STDERR

cat > ui/parent.lua <<'LUA'
local v = require("lua-lib.ui.view")
local layout = v.compile(v.column { v.button { id = "child", label = "Open" } })
return {
    title = "Parent",
    update = function(state, events, fx)
        for _, e in ipairs(events) do
            if e.id == "child" then fx.open("ui/child.lua", { text = "from parent" }) end
        end
        return state
    end,
    view = function(state) return layout({}) end,
}
LUA
cat > ui/child.lua <<'LUA'
local v = require("lua-lib.ui.view")
local layout = v.compile(v.column {
    v.text { value = "text" },
    v.button { id = "done", label = "Done" },
})
return {
    title = "Child",
    update = function(state, events, fx)
        for _, e in ipairs(events) do
            if e.id == "done" then fx.close() end
        end
        return state
    end,
    view = function(state) return layout(state) end,
}
LUA
cat > program.lua <<'LUA'
return { main = function() require("lua-lib.ui.window").open("ui/parent.lua") end }
LUA
cat > ui.script <<'SCRIPT'
click Parent child
click Child done
click Child done
close Parent
SCRIPT
expect_process 'T7.4: a window opens another with props, and a window can close itself' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
[Parent]
  column
    button child "Open"
> click Parent child
[Child]
  column
    text "from parent"
    button done "Done"
> click Child done
> click Child done
! no window titled Child
> close Parent
STDOUT
STDERR

# Errors are as hard as anywhere else: the first one stops the whole run.

cat > program.lua <<'LUA'
return { main = function() require("lua-lib.ui.window").open("ui/missing.lua") end }
LUA
: > ui.script
expect_process 'T7.5: a missing window file stops the run' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: failed to load window ui/missing.lua: cannot open ui/missing.lua: No such file or directory
STDERR

cat > ui/bad.lua <<'LUA'
local v = require("lua-lib.ui.view")
v.compile(v.column { v.text("ok"), v.button { label = "no id" } })
LUA
cat > program.lua <<'LUA'
return { main = function() require("lua-lib.ui.window").open("ui/bad.lua") end }
LUA
expect_process 'T7.6: a view that does not compile names the widget' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: ui/bad.lua:2: view[2]: a button needs an id
STDERR

cat > ui/notitle.lua <<'LUA'
return { update = function(s) return s end, view = function() end }
LUA
cat > program.lua <<'LUA'
return { main = function() require("lua-lib.ui.window").open("ui/notitle.lua") end }
LUA
expect_process 'T7.7: a window file without a title stops the run' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: window ui/notitle.lua must have a title string
STDERR

cat > ui/raise.lua <<'LUA'
local v = require("lua-lib.ui.view")
local layout = v.compile(v.button { id = "boom", label = "Boom" })
return {
    title = "Raise",
    update = function() error("update failed", 0) end,
    view = function() return layout({}) end,
}
LUA
cat > program.lua <<'LUA'
return { main = function() require("lua-lib.ui.window").open("ui/raise.lua") end }
LUA
cat > ui.script <<'SCRIPT'
click Raise boom
SCRIPT
expect_process 'T7.8: an error in update stops the run' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
[Raise]
  button boom "Boom"
> click Raise boom
STDOUT
stx: error: update failed
STDERR

cat > rpc.jsonl <<'RPC'
{"method":"eth_chainId","params":[],"error":{"code":-32000,"message":"unavailable"}}
RPC
cat > program.lua <<'LUA'
return { main = function() require("lua-lib.ui.window").open("ui/chain.lua") end }
LUA
cat > ui.script <<'SCRIPT'
click Chain load
SCRIPT
expect_process 'T7.9: a failed Op sent by a window stops the run' 1 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
[Chain]
  column
    button load "Load"
    number "0"
> click Chain load
STDOUT
stx: error: Failed to query eth_chainId
STDERR

cat > program.lua <<'LUA'
return { main = function() require("lua-lib.ui.window").open("ui/counter.lua", { start = 1 }) end }
LUA
cat > ui.script <<'SCRIPT'
click Nobody add
click Counter nothing
dance Counter add
SCRIPT
expect_process 'T7.10: a script line that names no window or widget is reported and skipped' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
[Counter]
  column
    text "Counter"
    number "n = 1"
    button add "Add"
> click Nobody add
! no window titled Nobody
> click Counter nothing
! no widget nothing in Counter
> dance Counter add
! unknown action dance
closed at	1
STDOUT
STDERR

# A window slot keeps its Lua state for the run, but each window file runs
# in its own environment: the next window in the slot sees none of the
# globals of the last.

cat > ui/opener.lua <<'LUA'
local v = require("lua-lib.ui.view")
local layout = v.compile(v.column {
    v.button { id = "first", label = "First" },
    v.button { id = "second", label = "Second" },
})
return {
    title = "Opener",
    update = function(state, events, fx)
        for _, e in ipairs(events) do
            if e.kind == "click" then fx.open("ui/" .. e.id .. ".lua") end
        end
        return state
    end,
    view = function() return layout({}) end,
}
LUA
cat > ui/first.lua <<'LUA'
leak = "first"
local v = require("lua-lib.ui.view")
local layout = v.compile(v.button { id = "done", label = "Done" })
return {
    title = "First",
    update = function(state, events, fx) fx.close() return state end,
    view = function() return layout({}) end,
}
LUA
cat > ui/second.lua <<'LUA'
local v = require("lua-lib.ui.view")
local layout = v.compile(v.text { value = "leak" })
return {
    title = "Second",
    init = function() return { leak = tostring(leak) } end,
    update = function(state) return state end,
    view = function(state) return layout(state) end,
}
LUA
cat > program.lua <<'LUA'
return { main = function() require("lua-lib.ui.window").open("ui/opener.lua") end }
LUA
cat > ui.script <<'SCRIPT'
click Opener first
click First done
click Opener second
SCRIPT
expect_process 'T7.11: a window does not see the globals of the window before it in its slot' 0 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
[Opener]
  column
    button first "First"
    button second "Second"
> click Opener first
[First]
  button done "Done"
> click First done
> click Opener second
[Second]
  text "nil"
STDOUT
STDERR

cat > ui/deep.lua <<'LUA'
local v = require("lua-lib.ui.view")
v.compile(v.column { v.row { v.text("ok"), v.number { value = "x", decimals = 30 } } })
LUA
cat > program.lua <<'LUA'
return { main = function() require("lua-lib.ui.window").open("ui/deep.lua") end }
LUA
: > ui.script
expect_process 'T7.12: a compile error names a nested widget by its path' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: ui/deep.lua:2: view[1][2].decimals must be an integer from 0 to 18
STDERR
