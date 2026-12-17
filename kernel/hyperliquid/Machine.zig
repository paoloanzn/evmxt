//! The Hyperliquid chain's trading layer, HyperCore: its operations, the
//! state they leave for each other, and the node's WebSocket API they
//! reach. Keys are secp256k1, as on Ethereum, and cross the Lua boundary as
//! 0x hex.
//!
//! An action is MessagePack that the server hashes, sent as JSON. A Call
//! names the EIP-712 typed data that signs it; the Machine fills its
//! network fields, its nonce and action_hash, the keccak256 of the action,
//! its nonce, its vault and its expiry. A read is sent unsigned.
//! https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket/post-requests
//!
//! Live data streams on a second connection, the stream: `subscribe`
//! sends a subscription the plugin built and returns a feed (kernel/feed.zig)
//! that the stream thread keeps up to date, for windows to draw.
//! https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket/subscriptions
//!
//! The kernel runs it in a `runtime.Set` (kernel/runtime.zig), which names
//! its operations "hyperliquid.<operation>". Only the op thread touches a
//! Machine, apart from the stream thread, which owns `stream` and reads
//! `subscriptions` while it runs.

const std = @import("std");
const codec = @import("../lua/codec.zig");
const crypto = @import("../crypto/main.zig");
const datastruct = @import("../datastruct/main.zig");
const feed = @import("../feed.zig");
const hex = @import("../hex.zig");
const action = @import("action.zig");
const lua_action = @import("lua_action.zig");
const msgpack = @import("msgpack.zig");
const post = @import("post.zig");
const rpc = @import("../rpc/main.zig");

const Diagnostic = @import("../Diagnostic.zig");
const Key = datastruct.Key;
const Scratch = @import("../Scratch.zig");
const Static = @import("../Static.zig");

const Machine = @This();

io: std.Io,
secp: crypto.Secp256k1,
node: rpc.WebSocket,
network: action.Network,
/// The id of the last post request sent.
post_id: u64,
state: datastruct.Store(.{keys}),
/// Where feeds go; the runtime attaches it before the first operation.
feeds: ?*feed.Registry,
stream: rpc.WebSocket,
/// The stream thread's memory for one message, reset after each.
stream_scratch: []u8,
/// The stream thread, while any feed is open.
stream_task: ?std.Io.Future(void),
/// Tells the stream thread to end: set before it is canceled.
stream_stop: std.atomic.Value(bool),
subscriptions: [max_subscriptions]Subscription,
subscription_count: u32,

pub const name = "hyperliquid";

pub const Error = Diagnostic.Error || Scratch.Error;

/// What operations leave for later ones.
pub const keys = struct {
    pub const wallet = Key(Wallet, "hyperliquid.wallet", .{ .secret = true });
    /// The largest nonce signed, which the next one must exceed.
    pub const nonce = Key(u64, "hyperliquid.nonce", .{ .default = 0 });
};

pub const Wallet = struct {
    key: crypto.PrivateKey,
    address: [20]u8,
};

/// global_config.hyperliquid in config.lua.
pub const Config = struct {
    /// The node's WebSocket API, such as wss://api.hyperliquid.xyz/ws;
    /// empty means none, and operations that need one fail.
    ws_url: [:0]const u8 = "",
    /// Fill network fields with their testnet text instead of their mainnet
    /// text. A signature for one network is refused by the other.
    testnet: bool = false,
};

/// The most `init` takes from Static: both WebSockets' buffers, URL and
/// proxy, the secp256k1 context and the stream's scratch.
pub const static_size = 2 * rpc.WebSocket.static_size + 64 * 1024 + stream_scratch_size;

/// Room for the largest stream message: a candle history of
/// `history_candles` and its parse.
const stream_scratch_size = 4 * 1024 * 1024;

/// The most feeds one Machine streams.
const max_subscriptions = 16;

/// A candle series starts with this many candles of history.
const history_candles = 4000;

/// The node closes a connection that sent no message for 60 seconds.
const max_idle: std.Io.Duration = .fromSeconds(55);

pub fn init(m: *Machine, gpa: std.mem.Allocator, static: Static, io: std.Io, environ: *const std.process.Environ.Map, config: Config) Static.Error!void {
    m.* = .{
        .io = io,
        .secp = undefined,
        .node = undefined,
        .network = if (config.testnet) .testnet else .mainnet,
        .post_id = 0,
        .state = .empty,
        .feeds = null,
        .stream = undefined,
        .stream_scratch = try static.alloc(u8, stream_scratch_size),
        .stream_task = null,
        .stream_stop = .init(false),
        .subscriptions = undefined,
        .subscription_count = 0,
    };
    var seed: [32]u8 = undefined;
    io.random(&seed);
    m.secp = try .init(static, &seed);
    errdefer m.secp.deinit();
    try m.node.init(gpa, static, io, config.ws_url, environ, .{ .max_idle = max_idle });
    // Quiet streams are read for longer before they count as dead.
    try m.stream.init(gpa, static, io, config.ws_url, environ, .{ .max_idle = max_idle, .reply_timeout = .fromSeconds(50), .lazy = true });
}

pub fn deinit(m: *Machine) void {
    m.stopStream();
    m.stream.deinit();
    m.state.deinit();
    m.node.deinit();
    m.secp.deinit();
}

/// Take the registry that feeds go to.
pub fn attach(m: *Machine, feeds: *feed.Registry) void {
    m.feeds = feeds;
}

/// Values are the operations' order; `runtime.Set` numbers them for Lua.
pub const Operation = enum(u8) {
    wallet_create = 0,
    set_wallet = 1,
    call = 2,
    info = 3,
    subscribe = 4,
};

/// What the operation takes from Lua (see kernel/lua/codec.zig).
pub fn Request(comptime op: Operation) type {
    return switch (op) {
        .wallet_create => void,
        .set_wallet => KeyInput,
        .call => lua_action.Action,
        .info, .subscribe => lua_action.Query,
    };
}

/// What the operation hands back to Lua. Slices point into its scratch.
pub fn Result(comptime op: Operation) type {
    return switch (op) {
        .wallet_create => NewWallet,
        .set_wallet => bool,
        .call, .info => codec.Json,
        .subscribe => u32,
    };
}

/// Run the operation. On failure, `message` says why.
pub fn execute(m: *Machine, comptime op: Operation, request: *const Request(op), s: Scratch, message: *Diagnostic) Error!Result(op) {
    switch (op) {
        .wallet_create => return m.walletCreate(message),
        .set_wallet => return m.setWallet(message, request),
        .call => return m.call(s, message, request),
        .info => return m.info(s, message, request),
        .subscribe => return m.subscribe(s, message, request),
    }
}

const invalid_key = "invalid private_key: expected a 32-byte secp256k1 key in hex";

/// set_wallet's input: a private key as hex text. Whether it is a valid
/// secp256k1 key is checked when the operation runs.
pub const KeyInput = struct {
    key: crypto.PrivateKey,

    pub const expected = "a private_key";
    pub const invalid = invalid_key;

    pub fn parse(text: []const u8) ?KeyInput {
        var key: crypto.PrivateKey = undefined;
        const decoded = if (text.len >= 2) hex.decode(text, &key.bytes) else null;
        if (decoded != null and decoded.?.len == 32) return .{ .key = key };
        key.wipe();
        return null;
    }
};

/// wallet_create's result, as lowercase 0x hex strings.
pub const NewWallet = struct {
    private_key: hex.Hex(32),
    address: hex.Hex(20),
};

/// Return a new random wallet. It does not become the active one.
fn walletCreate(m: *Machine, message: *Diagnostic) Error!NewWallet {
    var key = m.secp.generateKey(m.io) catch return message.fail("Failed to create wallet", .{});
    defer key.wipe();
    const public_key = m.secp.publicKey(&key).?;
    return .{
        .private_key = hex.encode(32, &key.bytes),
        .address = hex.encode(20, &address(&public_key)),
    };
}

/// Make the private key the active wallet and return true. An unusable key
/// leaves the previous wallet active.
fn setWallet(m: *Machine, message: *Diagnostic, input: *const KeyInput) Error!bool {
    const public_key = m.secp.publicKey(&input.key) orelse return message.fail(invalid_key, .{});
    m.state.put(keys.wallet, .{ .key = input.key, .address = address(&public_key) });
    return true;
}

/// The account a public key signs for, as on Ethereum.
fn address(public_key: *const crypto.PublicKey) [20]u8 {
    return crypto.keccak256(public_key)[12..32].*;
}

/// Sign the action with the active wallet, send it, and return the
/// server's response, such as an order's statuses. A refused action fails
/// with the server's reason.
fn call(m: *Machine, s: Scratch, message: *Diagnostic, request: *const lua_action.Action) Error!codec.Json {
    const op_name = name ++ ".call";
    const wallet = m.state.ptr(keys.wallet) orelse return message.fail(op_name ++ " requires an active wallet", .{});
    if (!m.node.configured()) return message.fail(op_name ++ " requires a WebSocket URL", .{});

    // A nonce is used once per signer; the server keeps the largest ones
    // and takes new ones only within a day or two of its clock.
    const last = m.state.get(keys.nonce);
    const now: u64 = @intCast(@max(0, std.Io.Clock.real.now(m.io).toMilliseconds()));
    const nonce = request.nonce orelse @max(now, last + 1, lua_action.min_nonce);
    m.state.put(keys.nonce, @max(last, nonce));

    for (request.encoded.nonces) |at| msgpack.patchUint64(request.encoded.msgpack[at..][0..9], nonce);
    const body = try action.assemble(s, &request.encoded, m.network);
    const action_hash = action.hash(body, nonce, request.vault, request.expires_after);
    const digest = action.digest(&request.signature, m.network, nonce, &action_hash);
    const signature = m.secp.sign(&wallet.key, &digest) orelse return message.fail(op_name ++ ": signing failed", .{});
    const signed: action.Signed = .{ .nonce = nonce, .signature = signature, .vault = request.vault, .expires_after = request.expires_after };
    const reply = m.send(s, message, op_name, body, signed) catch |err| switch (err) {
        error.RequestFailed => return message.fail(op_name ++ ": no reply to nonce {d}; resend with this nonce so that it is taken at most once", .{nonce}),
        else => |e| return e,
    };

    // { status = "ok", response = <result> } or { status = "err", response = <reason> }.
    const status = try post.jsonAt(s, reply, &.{"status"}) orelse return message.fail(op_name ++ unexpected_reply, .{});
    const response = try post.jsonAt(s, reply, &.{"response"}) orelse "null";
    if (!std.mem.eql(u8, status, "\"ok\"")) {
        const reason = try post.jsonString(s, response) orelse try post.jsonString(s, status) orelse return message.fail(op_name ++ unexpected_reply, .{});
        return message.fail(op_name ++ ": {s}", .{reason});
    }
    return codec.Json.init(response) orelse message.fail(op_name ++ unexpected_reply, .{});
}

/// Send the read and return the server's answer.
fn info(m: *Machine, s: Scratch, message: *Diagnostic, query: *const lua_action.Query) Error!codec.Json {
    const op_name = name ++ ".info";
    if (!m.node.configured()) return message.fail(op_name ++ " requires a WebSocket URL", .{});
    const body = try action.assemble(s, &query.encoded, m.network);
    const reply = m.send(s, message, op_name, body, null) catch |err| switch (err) {
        error.RequestFailed => return message.fail(op_name ++ ": no reply", .{}),
        else => |e| return e,
    };
    // { type = <the request's type>, data = <answer> }. Json.init refuses "".
    return codec.Json.init(try post.jsonAt(s, reply, &.{"data"}) orelse "") orelse message.fail(op_name ++ unexpected_reply, .{});
}

const unexpected_reply = ": the node sent an unexpected reply";

/// A feed the stream keeps up to date: the subscription that feeds it,
/// what routes the stream's messages to it, and its handle.
const Subscription = struct {
    kind: feed.Kind,
    handle: u32,
    /// The subscription object, JSON text, as the plugin built it.
    json: Text(256),
    coin: Text(64),
    /// A candle's interval, such as "1m"; empty for a book.
    interval: Text(8),
};

fn Text(comptime n: usize) type {
    return struct {
        bytes: [n]u8 = undefined,
        len: u8 = 0,

        const Self = @This();

        fn init(text: []const u8) ?Self {
            if (text.len > n) return null;
            var t: Self = .{ .len = @intCast(text.len) };
            @memcpy(t.bytes[0..text.len], text);
            return t;
        }

        fn slice(t: *const Self) []const u8 {
            return t.bytes[0..t.len];
        }
    };
}

/// Subscribe to the stream the plugin's request names, an `l2Book` (a
/// book) or a `candle` (a series, which starts with its recent history),
/// and return its feed. The same subscription twice returns the same feed.
fn subscribe(m: *Machine, s: Scratch, message: *Diagnostic, query: *const lua_action.Query) Error!u32 {
    const op_name = name ++ ".subscribe";
    if (!m.node.configured()) return message.fail(op_name ++ " requires a WebSocket URL", .{});
    const feeds = m.feeds orelse return message.fail(op_name ++ ": this kernel draws no feeds", .{});
    const body = try action.assemble(s, &query.encoded, m.network);
    var json: std.Io.Writer.Allocating = .init(s.allocator());
    action.writePayload(&json.writer, body, null) catch |err| switch (err) {
        error.WriteFailed => return error.ScratchFull,
        error.Invalid => return message.fail(op_name ++ ": the request is not valid MessagePack", .{}),
    };
    const text = json.written();
    const kind_name = try post.jsonString(s, try post.jsonAt(s, text, &.{"type"}) orelse "") orelse "";
    const kind: feed.Kind = if (std.mem.eql(u8, kind_name, "l2Book"))
        .book
    else if (std.mem.eql(u8, kind_name, "candle"))
        .series
    else
        return message.fail(op_name ++ " streams l2Book and candle, not {s}", .{kind_name});
    const coin = try post.jsonString(s, try post.jsonAt(s, text, &.{"coin"}) orelse "") orelse
        return message.fail(op_name ++ ": {s} needs a coin", .{kind_name});
    const interval = if (kind == .series) try post.jsonString(s, try post.jsonAt(s, text, &.{"interval"}) orelse "") orelse
        return message.fail(op_name ++ ": candle needs an interval", .{}) else "";
    if (kind == .series and intervalMs(interval) == null) return message.fail(op_name ++ ": unknown candle interval {s}", .{interval});

    for (m.subscriptions[0..m.subscription_count]) |*sub| {
        if (std.mem.eql(u8, sub.json.slice(), text)) return sub.handle;
    }
    if (m.subscription_count == max_subscriptions) return message.fail(op_name ++ ": {d} feeds are already open", .{max_subscriptions});
    var sub: Subscription = .{
        .kind = kind,
        .handle = 0,
        .json = Text(256).init(text) orelse return message.fail(op_name ++ ": the request is longer than 256 bytes", .{}),
        .coin = Text(64).init(coin) orelse return message.fail(op_name ++ ": the coin is longer than 64 bytes", .{}),
        .interval = Text(8).init(interval) orelse return message.fail(op_name ++ ": unknown candle interval {s}", .{interval}),
    };
    sub.handle = feeds.open(kind) orelse return message.fail(op_name ++ ": {d} feeds are already open", .{feed.max_feeds});
    // The stream restarts with every subscription, old and new.
    m.stopStream();
    m.subscriptions[m.subscription_count] = sub;
    m.subscription_count += 1;
    m.stream_stop.store(false, .release);
    m.stream_task = m.io.concurrent(streamMain, .{m}) catch return message.fail(op_name ++ ": cannot start the stream thread", .{});
    return sub.handle;
}

fn stopStream(m: *Machine) void {
    var task = m.stream_task orelse return;
    m.stream_stop.store(true, .release);
    task.cancel(m.io);
    m.stream_task = null;
    m.stream.close();
}

/// A candle interval's length, such as 60000 for "1m".
fn intervalMs(interval: []const u8) ?i64 {
    const units = .{ .{ "m", std.time.ms_per_min }, .{ "h", std.time.ms_per_hour }, .{ "d", std.time.ms_per_day }, .{ "w", std.time.ms_per_week }, .{ "M", 30 * std.time.ms_per_day } };
    if (interval.len < 2) return null;
    const count = std.fmt.parseInt(u8, interval[0 .. interval.len - 1], 10) catch return null;
    inline for (units) |unit| {
        if (std.mem.eql(u8, interval[interval.len - 1 ..], unit[0])) return @as(i64, count) * unit[1];
    }
    return null;
}

/// The stream thread: connect, subscribe to every feed and keep them up to
/// date; after a failure, wait a little longer each time and start over.
fn streamMain(m: *Machine) void {
    const shortest: std.Io.Duration = .fromMilliseconds(250);
    var delay = shortest;
    while (!m.stream_stop.load(.acquire)) {
        if (m.streamOnce()) delay = shortest;
        if (m.stream_stop.load(.acquire)) return;
        m.io.sleep(delay, .awake) catch return;
        delay = .fromNanoseconds(@min(2 * delay.nanoseconds, std.time.ns_per_s * 8));
    }
}

/// One connection's life. Returns whether any message arrived.
fn streamOnce(m: *Machine) bool {
    var owner: std.heap.FixedBufferAllocator = .init(m.stream_scratch);
    const s: Scratch = .init(&owner);
    const now: i64 = std.Io.Clock.real.now(m.io).toMilliseconds();
    for (m.subscriptions[0..m.subscription_count], 0..) |*sub, i| {
        owner.reset();
        const request = std.fmt.allocPrint(s.allocator(), "{{\"method\":\"subscribe\",\"subscription\":{s}}}", .{sub.json.slice()}) catch return false;
        m.stream.send(request) catch return false;
        if (sub.kind != .series) continue;
        // The history before the stream's first candle; its reply's id
        // names the subscription.
        const start = now - history_candles * intervalMs(sub.interval.slice()).?;
        const history = std.fmt.allocPrint(s.allocator(), "{{\"method\":\"post\",\"id\":{d},\"request\":{{\"type\":\"info\",\"payload\":" ++
            "{{\"type\":\"candleSnapshot\",\"req\":{{\"coin\":{f},\"interval\":\"{s}\",\"startTime\":{d},\"endTime\":{d}}}}}}}}}", .{
            i, std.json.fmt(sub.coin.slice(), .{}), sub.interval.slice(), start, now,
        }) catch return false;
        m.stream.send(history) catch return false;
    }
    var received = false;
    var last_ping = std.Io.Clock.awake.now(m.io);
    while (!m.stream_stop.load(.acquire)) {
        owner.reset();
        const text = m.stream.receive(s) catch return received;
        received = true;
        m.streamMessage(s, text) catch {};
        // The node drops a connection that sends nothing for a minute.
        if (last_ping.durationTo(std.Io.Clock.awake.now(m.io)).nanoseconds > 20 * std.time.ns_per_s) {
            m.stream.send("{\"method\":\"ping\"}") catch return received;
            last_ping = std.Io.Clock.awake.now(m.io);
        }
    }
    return received;
}

/// One level of an l2Book message.
const RawLevel = struct { px: []const u8, sz: []const u8, n: u32 = 0 };
/// One candle of a candle message or a candleSnapshot.
const RawCandle = struct { t: i64, s: []const u8 = "", i: []const u8 = "", o: []const u8, h: []const u8, l: []const u8, c: []const u8, v: []const u8 };

const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// Write a stream message into its feed. Messages for no feed, and ones
/// that cannot be read, are skipped.
fn streamMessage(m: *Machine, s: Scratch, text: []const u8) (Scratch.Error || error{Skip})!void {
    const channel = try post.jsonString(s, try post.jsonAt(s, text, &.{"channel"}) orelse "") orelse return;
    const a = s.allocator();
    if (std.mem.eql(u8, channel, "l2Book")) {
        const data = try post.jsonAt(s, text, &.{"data"}) orelse return;
        const book = std.json.parseFromSliceLeaky(struct { coin: []const u8, time: i64 = 0, levels: [2][]const RawLevel }, a, data, parse_options) catch return error.Skip;
        const sub = m.find(.book, book.coin, "") orelse return;
        const f = m.feeds.?.get(sub.handle) orelse return;
        f.write(m.io, &book, struct {
            fn update(b: @TypeOf(&book), into: *feed.Feed) void {
                const out = &into.data.book;
                out.time = b.time;
                out.bid_count = levels(&out.bids, b.levels[0]);
                out.ask_count = levels(&out.asks, b.levels[1]);
            }
        }.update);
    } else if (std.mem.eql(u8, channel, "candle")) {
        const data = try post.jsonAt(s, text, &.{"data"}) orelse return;
        const raw = std.json.parseFromSliceLeaky(RawCandle, a, data, parse_options) catch return error.Skip;
        const sub = m.find(.series, raw.s, raw.i) orelse return;
        const f = m.feeds.?.get(sub.handle) orelse return;
        const one = candle(&raw) orelse return;
        f.write(m.io, one, struct {
            fn update(c: feed.Candle, into: *feed.Feed) void {
                into.data.series.put(c);
            }
        }.update);
    } else if (std.mem.eql(u8, channel, "post")) {
        // A candle history: { data = { id, response = { payload = { data = [...] } } } }.
        const id = std.fmt.parseInt(u32, try post.jsonAt(s, text, &.{ "data", "id" }) orelse return, 10) catch return;
        if (id >= m.subscription_count or m.subscriptions[id].kind != .series) return;
        const list = try post.jsonAt(s, text, &.{ "data", "response", "payload", "data" }) orelse return;
        const raws = std.json.parseFromSliceLeaky([]const RawCandle, a, list, parse_options) catch return error.Skip;
        const candles = try s.alloc(feed.Candle, raws.len);
        var n: usize = 0;
        for (raws) |*raw| {
            candles[n] = candle(raw) orelse continue;
            n += 1;
        }
        const f = m.feeds.?.get(m.subscriptions[id].handle) orelse return;
        const merge: History = .{ .candles = candles[0..n], .scratch = try s.alloc(feed.Candle, feed.Series.max_candles) };
        f.write(m.io, &merge, History.update);
    }
}

/// A candle history and room to keep the live candles newer than it.
const History = struct {
    candles: []const feed.Candle,
    scratch: []feed.Candle,

    /// Put the history first and the live candles that came before it
    /// after it, newer ones only.
    fn update(h: *const History, into: *feed.Feed) void {
        const series = &into.data.series;
        const last = if (h.candles.len == 0) std.math.minInt(i64) else h.candles[h.candles.len - 1].time;
        var kept: usize = 0;
        for (0..series.count) |i| {
            const c = series.at(@intCast(i));
            if (c.time < last) continue;
            h.scratch[kept] = c.*;
            kept += 1;
        }
        series.* = .{};
        for (h.candles) |c| series.put(c);
        for (h.scratch[0..kept]) |c| series.put(c);
    }
};

fn find(m: *Machine, kind: feed.Kind, coin: []const u8, interval: []const u8) ?*const Subscription {
    for (m.subscriptions[0..m.subscription_count]) |*sub| {
        if (sub.kind == kind and std.mem.eql(u8, sub.coin.slice(), coin) and std.mem.eql(u8, sub.interval.slice(), interval)) return sub;
    }
    return null;
}

fn levels(out: []feed.Level, raw: []const RawLevel) u32 {
    var n: u32 = 0;
    for (raw) |level| {
        if (n == out.len) break;
        out[n] = .{
            .price = std.fmt.parseFloat(f64, level.px) catch continue,
            .size = std.fmt.parseFloat(f64, level.sz) catch continue,
            .orders = level.n,
        };
        n += 1;
    }
    return n;
}

fn candle(raw: *const RawCandle) ?feed.Candle {
    return .{
        .time = raw.t,
        .open = std.fmt.parseFloat(f64, raw.o) catch return null,
        .high = std.fmt.parseFloat(f64, raw.h) catch return null,
        .low = std.fmt.parseFloat(f64, raw.l) catch return null,
        .close = std.fmt.parseFloat(f64, raw.c) catch return null,
        .volume = std.fmt.parseFloat(f64, raw.v) catch return null,
    };
}

/// Post the action `body` as the next post request, signed with `signed`
/// or else as a read, and return its reply's payload.
fn send(m: *Machine, s: Scratch, message: *Diagnostic, comptime op_name: []const u8, body: []const u8, signed: ?action.Signed) post.Error![]const u8 {
    var payload: std.Io.Writer.Allocating = .init(s.allocator());
    action.writePayload(&payload.writer, body, signed) catch |err| switch (err) {
        error.WriteFailed => return error.ScratchFull,
        error.Invalid => return message.fail(op_name ++ ": the {s} is not valid MessagePack", .{if (signed == null) "request" else "action"}),
    };
    m.post_id += 1;
    return post.send(&m.node, s, message, op_name, m.post_id, if (signed == null) .info else .action, payload.written());
}

test "Machine: every input and result converts to and from Lua" {
    inline for (comptime std.meta.tags(Operation)) |op| {
        _ = codec.shape(Request(op));
        _ = &struct {
            fn push(co: @import("../lua/main.zig").Lua, result: *const Result(op)) void {
                codec.push(co, Result(op), result);
            }
        }.push;
    }
}

test "KeyInput: parse" {
    var text: [66]u8 = undefined;
    _ = hex.encodeInto(&text, &@as([32]u8, @splat(0x11)));
    try std.testing.expectEqual(@as([32]u8, @splat(0x11)), KeyInput.parse(&text).?.key.bytes);
    try std.testing.expectEqual(null, KeyInput.parse("0x1234"));
}
