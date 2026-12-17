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

# Feeds: hyperliquid.subscribe sends the plugin's request as a subscription
# on a second connection, the stream, and returns a feed that the kernel
# keeps up to date. A book or chart widget draws it; the headless backend
# prints its best levels or its last candle, once every feed on screen has
# data and has stopped changing.

cat > ui/feed.lua <<'LUA'
local v = require("lua-lib.ui.view")
local ops = require("lua-lib.ops")
local Info = require("plugins.hypercore_info.hypercore_info")
local layout = v.compile(v.column {
    v.text { value = "name" },
    v.when("book", v.book { feed = "book", depth = 10 }),
    v.when("chart", v.chart { feed = "chart", height = 200 }),
})
local requests = { book = function(p) return Info.l2Book(p.coin, nil, nil) end,
    chart = function(p) return Info.candle(p.coin, p.interval) end }
return {
    title = "Feed",
    init = function(props)
        local handle = ops.send_op(ops.Op.new("hyperliquid.subscribe", { requests[props.kind](props) }))
        return { name = props.kind .. " " .. props.coin, [props.kind] = handle }
    end,
    update = function(state) return state end,
    view = function(state) return layout(state) end,
}
LUA
: > ui.script
cat > program.lua <<'LUA'
return { main = function()
    require("lua-lib.ui.window").open("ui/feed.lua", { kind = "book", coin = "BTC" })
end }
LUA
cat > rpc.jsonl <<'RPC'
{"message":{"method":"subscribe","subscription":{"type":"l2Book","coin":"BTC"}},"replies":[{"channel":"subscriptionResponse","data":{"method":"subscribe","subscription":{"type":"l2Book","coin":"BTC"}}},{"channel":"l2Book","data":{"coin":"BTC","time":1700000000000,"levels":[[{"px":"30000.0","sz":"1.5","n":2},{"px":"29999.5","sz":"3","n":4}],[{"px":"30001.0","sz":"0.2","n":1}]]}}]}
RPC
expect_process 'T7.11: a book feed holds the levels of the latest l2Book message' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
[Feed]
  column
    text "book BTC"
    book feed 1: 2 bids from 30000 x 1.5, 1 asks from 30001 x 0.2
STDOUT
STDERR

cat > program.lua <<'LUA'
return { main = function()
    require("lua-lib.ui.window").open("ui/feed.lua", { kind = "chart", coin = "ETH", interval = "1m" })
end }
LUA
cat > rpc.jsonl <<'RPC'
{"message":{"method":"subscribe","subscription":{"type":"candle","coin":"ETH","interval":"1m"}},"replies":[{"channel":"subscriptionResponse","data":{"method":"subscribe","subscription":{"type":"candle","coin":"ETH","interval":"1m"}}}]}
{"message":{"method":"post","id":0,"request":{"type":"info","payload":{"type":"candleSnapshot","req":{"coin":"ETH","interval":"1m","startTime":"*","endTime":"*"}}}},"replies":[{"channel":"post","data":{"id":0,"response":{"type":"info","payload":{"type":"candleSnapshot","data":[{"t":1700000000000,"T":1700000059999,"s":"ETH","i":"1m","o":"2000","c":"2001","h":"2002","l":"1999","v":"10","n":5},{"t":1700000060000,"T":1700000119999,"s":"ETH","i":"1m","o":"2001","c":"2003","h":"2004","l":"2000","v":"4","n":2}]}}}},{"channel":"candle","data":{"t":1700000060000,"T":1700000119999,"s":"ETH","i":"1m","o":"2001","c":"2005.5","h":"2006","l":"2000","v":"6","n":3}}]}
RPC
expect_process 'T7.12: a candle feed starts with its history, and later candles update it' 0 \
    ruby "$MOCK_RPC" rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
[Feed]
  column
    text "chart ETH"
    chart feed 1: 2 candles from 1700000000000, last 1700000060000 closed at 2005.5
STDOUT
STDERR

cat > program.lua <<'LUA'
local ops = require("lua-lib.ops")
local Info = require("plugins.hypercore_info.hypercore_info")
return { main = function()
    ops.send_op(ops.Op.new("hyperliquid.subscribe", { Info.allMids(nil) }))
end }
LUA
expect_process 'T7.13: only l2Book and candle stream' 1 \
    ruby "$MOCK_RPC" no-rpc.jsonl "$APP" <<'STDOUT' 3<<'STDERR'
STDOUT
stx: error: hyperliquid.subscribe streams l2Book and candle, not allMids
STDERR
