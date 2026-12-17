--[[
    Build HyperCore reads. Send one with hyperliquid.info, which returns the
    exchange's answer as Lua tables. Values are positional, in the order of
    each Call's fields below; a field marked '?' may be nil. user is a 0x
    address; dex names a builder-deployed perp dex, nil for the first one.
    Times are milliseconds since 1970.

    Usage: read BTC's order book and the best bid:

    local Info = require("plugins.hypercore_info.hypercore_info")
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op

    local book = send_op(Op.new("hyperliquid.info", { Info.l2Book("BTC", nil, nil) }))
    local best_bid = book.levels[1][1].px

    https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/info-endpoint

    l2Book and candle also stream: hyperliquid.subscribe sends one as a
    subscription and returns a feed, which a window's book or chart widget
    draws as it changes (see lua-lib/ui/view.lua). A candle feed starts with
    about 4000 candles of history, which the kernel reads with
    candleSnapshot for the same coin and interval.

    local book = send_op(Op.new("hyperliquid.subscribe", { Info.l2Book("BTC", nil, nil) }))
    local candles = send_op(Op.new("hyperliquid.subscribe", { Info.candle("BTC", "1m") }))
]]--

local Call = require("lua-lib.hyperliquid.call").Call

local M = {}

-- Markets: perp assets (universe), spot tokens and pairs, and mid prices.
M.meta = Call.compile("meta", { "dex: string?" })
M.spotMeta = Call.compile("spotMeta", {})
M.allMids = Call.compile("allMids", { "dex: string?" })

-- nSigFigs (2 to 5) aggregates levels; mantissa (1, 2 or 5) only with 5.
M.l2Book = Call.compile("l2Book", { "coin: string", "nSigFigs: uint?", "mantissa: uint?" })

-- A candle stream, for hyperliquid.subscribe: interval is "1m", "3m",
-- "5m", "15m", "30m", "1h", "2h", "4h", "8h", "12h", "1d", "3d", "1w" or "1M".
M.candle = Call.compile("candle", { "coin: string", "interval: string" })

-- req is { coin, interval such as "1m" or "1h", startTime, endTime }.
M.candleSnapshot = Call.compile("candleSnapshot", {
    "req: {coin: string, interval: string, startTime: uint, endTime: uint}",
})

-- An account: perp positions and margin, spot balances, open orders, fills,
-- an order's status by oid or cloid, funding payments and its rate limit.
M.clearinghouseState = Call.compile("clearinghouseState", { "user: address", "dex: string?" })
M.spotClearinghouseState = Call.compile("spotClearinghouseState", { "user: address" })
M.openOrders = Call.compile("openOrders", { "user: address", "dex: string?" })
M.userFills = Call.compile("userFills", { "user: address", "aggregateByTime: bool?" })
M.orderStatus = Call.compile("orderStatus", { "user: address", "oid: uint" })
M.orderStatusByCloid = Call.compile("orderStatus", { "user: address", "oid: hex16" })
M.userFunding = Call.compile("userFunding", { "user: address", "startTime: uint", "endTime: uint?" })
M.userRateLimit = Call.compile("userRateLimit", { "user: address" })

return M
