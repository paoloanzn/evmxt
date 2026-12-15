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
//! The kernel runs it in a `runtime.Set` (kernel/runtime.zig), which names
//! its operations "hyperliquid.<operation>". Only the op thread touches a
//! Machine.

const std = @import("std");
const codec = @import("../lua/codec.zig");
const crypto = @import("../crypto/main.zig");
const datastruct = @import("../datastruct/main.zig");
const hex = @import("../hex.zig");
const action = @import("action.zig");
const lua_action = @import("lua_action.zig");
const msgpack = @import("msgpack.zig");
const post = @import("post.zig");
const rpc = @import("../rpc/main.zig");

const ErrorMessage = @import("../ErrorMessage.zig");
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

pub const name = "hyperliquid";

pub const Error = ErrorMessage.Error || Scratch.Error;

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

/// The most `init` takes from Static: the WebSocket's buffers, URL and
/// proxy, and the secp256k1 context.
pub const static_size = rpc.WebSocket.static_size + 64 * 1024;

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
    };
    var seed: [32]u8 = undefined;
    io.random(&seed);
    m.secp = try .init(static, &seed);
    errdefer m.secp.deinit();
    try m.node.init(gpa, static, io, config.ws_url, environ, .{ .max_idle = max_idle });
}

pub fn deinit(m: *Machine) void {
    m.state.deinit();
    m.node.deinit();
    m.secp.deinit();
}

/// Values are the operations' order; `runtime.Set` numbers them for Lua.
pub const Operation = enum(u8) {
    wallet_create = 0,
    set_wallet = 1,
    call = 2,
    info = 3,
};

/// What the operation takes from Lua (see kernel/lua/codec.zig).
pub fn Request(comptime op: Operation) type {
    return switch (op) {
        .wallet_create => void,
        .set_wallet => KeyInput,
        .call => lua_action.Action,
        .info => lua_action.Query,
    };
}

/// What the operation hands back to Lua. Slices point into its scratch.
pub fn Result(comptime op: Operation) type {
    return switch (op) {
        .wallet_create => NewWallet,
        .set_wallet => bool,
        .call, .info => codec.Json,
    };
}

/// Run the operation. On failure, `message` says why.
pub fn execute(m: *Machine, comptime op: Operation, request: *const Request(op), s: Scratch, message: *ErrorMessage) Error!Result(op) {
    switch (op) {
        .wallet_create => return m.walletCreate(message),
        .set_wallet => return m.setWallet(message, request),
        .call => return m.call(s, message, request),
        .info => return m.info(s, message, request),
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
fn walletCreate(m: *Machine, message: *ErrorMessage) Error!NewWallet {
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
fn setWallet(m: *Machine, message: *ErrorMessage, input: *const KeyInput) Error!bool {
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
fn call(m: *Machine, s: Scratch, message: *ErrorMessage, request: *const lua_action.Action) Error!codec.Json {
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
fn info(m: *Machine, s: Scratch, message: *ErrorMessage, query: *const lua_action.Query) Error!codec.Json {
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

/// Post the action `body` as the next post request, signed with `signed`
/// or else as a read, and return its reply's payload.
fn send(m: *Machine, s: Scratch, message: *ErrorMessage, comptime op_name: []const u8, body: []const u8, signed: ?action.Signed) post.Error![]const u8 {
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
