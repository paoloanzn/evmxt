--[[
    Build HyperCore trading actions, each signed as an L1 action. Send one
    with hyperliquid.call, which may target a vault and an expiry.

    Values are positional, in the order of each Call's fields below. An
    asset is a number: a perp's index in meta's universe, 10000 plus a spot
    pair's index in spotMeta's universe, or for a builder-deployed perp
    100000 + 10000 * its dex's index + its index in that dex's meta. Prices
    and sizes are decimals such as "0.1".

    An order is { a, b, p, s, r, t, c }: asset, is_buy, price, size,
    reduce_only, its type and an optional 16-byte client order ID (cloid).
    Its type is { { tif } } for a limit order, tif "Alo", "Ioc" or "Gtc", or
    { false, { isMarket, triggerPx, tpsl } } for a trigger, tpsl "tp" or
    "sl". grouping is "na", "normalTpsl" or "positionTpsl". builder, which
    may be nil, is { address, fee in tenths of a basis point }.

    Usage: buy 0.001 BTC (perp 0) at 30000, resting until cancelled, then
    cancel it by the order ID the exchange returned:

    local Trading = require("plugins.hypercore_trading.hypercore_trading")
    local ops = require("lua-lib.ops")
    local Op, send_op = ops.Op, ops.send_op

    local reply = send_op(Op.new("hyperliquid.call", {
        Trading.order({ { 0, true, "30000", "0.001", false, { { "Gtc" } } } }, "na", nil),
    }))
    local oid = reply.data.statuses[1].resting.oid
    send_op(Op.new("hyperliquid.call", { Trading.cancel({ { 0, oid } }) }))

    https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/exchange-endpoint
]]--

local Call = require("lua-lib.hyperliquid.call").Call
local signing = require("lua-lib.hyperliquid.signing")

local M = {}

local ORDER = "{a: uint, b: bool, p: decimal, s: decimal, r: bool,"
    .. " t: {limit: {tif: string}?, trigger: {isMarket: bool, triggerPx: decimal, tpsl: string}?},"
    .. " c: hex16?}"

M.order = Call.compile("order", {
    "orders: " .. ORDER .. "[]", "grouping: string", "builder: {b: address, f: uint}?",
}, signing.L1)

-- Cancels are { asset, oid } or, by client order ID, { asset, cloid }.
M.cancel = Call.compile("cancel", { "cancels: {a: uint, o: uint}[]" }, signing.L1)
M.cancelByCloid = Call.compile("cancelByCloid", { "cancels: {asset: uint, cloid: hex16}[]" }, signing.L1)

-- Replace a resting order, named by its oid or its cloid, with a new one.
M.modify = Call.compile("modify", { "oid: uint", "order: " .. ORDER }, signing.L1)
M.modifyByCloid = Call.compile("modify", { "oid: hex16", "order: " .. ORDER }, signing.L1)
M.batchModify = Call.compile("batchModify", { "modifies: {oid: uint, order: " .. ORDER .. "}[]" }, signing.L1)
M.batchModifyByCloid = Call.compile("batchModify", { "modifies: {oid: hex16, order: " .. ORDER .. "}[]" }, signing.L1)

-- Cancel every open order at time (ms, at least 5 s ahead); nil unsets it.
M.scheduleCancel = Call.compile("scheduleCancel", { "time: uint?" }, signing.L1)

M.updateLeverage = Call.compile("updateLeverage", { "asset: uint", "isCross: bool", "leverage: uint" }, signing.L1)

-- Add (or, negative, remove) ntli USDC units of 10^-6 to an isolated position.
M.updateIsolatedMargin = Call.compile("updateIsolatedMargin", { "asset: uint", "isBuy: bool", "ntli: int" }, signing.L1)

-- A TWAP order: { asset, is_buy, size, reduce_only, minutes, randomize }.
M.twapOrder = Call.compile("twapOrder", {
    "twap: {a: uint, b: bool, s: decimal, r: bool, m: uint, t: bool}",
}, signing.L1)
M.twapCancel = Call.compile("twapCancel", { "a: uint", "t: uint" }, signing.L1)

-- Takes a nonce and does nothing, to invalidate a signed action not yet sent.
M.noop = Call.compile("noop", {}, signing.L1)

return M
