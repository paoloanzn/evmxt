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
const lua_action = @import("lua_action.zig");
const msgpack = @import("msgpack.zig");
const rpc = @import("../rpc/main.zig");

const ErrorMessage = @import("../ErrorMessage.zig");
const Key = datastruct.Key;
const Scratch = @import("../Scratch.zig");
const Static = @import("../Static.zig");

const Machine = @This();

io: std.Io,
secp: crypto.Secp256k1,
node: rpc.WebSocket,
network: Network,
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

/// Which network fields' text is used, set by Config.testnet. A signature
/// for one network is refused by the other.
pub const Network = enum(u1) { mainnet, testnet };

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
fn call(m: *Machine, s: Scratch, message: *ErrorMessage, action: *const lua_action.Action) Error!codec.Json {
    const op_name = name ++ ".call";
    const wallet = m.state.ptr(keys.wallet) orelse return message.fail(op_name ++ " requires an active wallet", .{});
    if (!m.node.configured()) return message.fail(op_name ++ " requires a WebSocket URL", .{});

    // A nonce is used once per signer; the server keeps the largest ones
    // and takes new ones only within a day or two of its clock.
    const last = m.state.get(keys.nonce);
    const now: u64 = @intCast(@max(0, std.Io.Clock.real.now(m.io).toMilliseconds()));
    const nonce = action.nonce orelse @max(now, last + 1, lua_action.min_nonce);
    m.state.put(keys.nonce, @max(last, nonce));

    for (action.encoded.nonces) |at| msgpack.patchUint64(action.encoded.msgpack[at..][0..9], nonce);
    const body = try m.assemble(s, &action.encoded);
    var hashed: std.Io.Writer.Allocating = .init(s.allocator());
    actionHashInput(&hashed.writer, body, nonce, action.vault, action.expires_after) catch return error.ScratchFull;
    const action_hash = crypto.keccak256(hashed.written());
    const nonce_word = std.mem.toBytes(std.mem.nativeToBig(u256, nonce));
    const domain = m.hashStruct(&action.signature.domain, &nonce_word, &action_hash);
    const struct_hash = m.hashStruct(&action.signature.message, &nonce_word, &action_hash);
    const digest = crypto.keccak256(&([2]u8{ 0x19, 0x01 } ++ domain ++ struct_hash));
    const signature = m.secp.sign(&wallet.key, &digest) orelse return message.fail(op_name ++ ": signing failed", .{});

    const payload = m.post(s, message, op_name, body, .{ .action = action, .nonce = nonce, .signature = signature }) catch |err| switch (err) {
        error.RequestFailed => return message.fail(op_name ++ ": no reply to nonce {d}; resend with this nonce so that it is taken at most once", .{nonce}),
        else => |e| return e,
    };
    // { status = "ok", response = <result> } or { status = "err", response = <reason> }.
    const status = try jsonAt(s, payload, &.{"status"}) orelse return message.fail(op_name ++ unexpected_reply, .{});
    const response = try jsonAt(s, payload, &.{"response"}) orelse "null";
    if (!std.mem.eql(u8, status, "\"ok\"")) {
        const reason = try jsonString(s, response) orelse try jsonString(s, status) orelse return message.fail(op_name ++ unexpected_reply, .{});
        return message.fail(op_name ++ ": {s}", .{reason});
    }
    return codec.Json.init(response) orelse message.fail(op_name ++ unexpected_reply, .{});
}

/// Send the read and return the server's answer.
fn info(m: *Machine, s: Scratch, message: *ErrorMessage, query: *const lua_action.Query) Error!codec.Json {
    const op_name = name ++ ".info";
    if (!m.node.configured()) return message.fail(op_name ++ " requires a WebSocket URL", .{});
    const payload = m.post(s, message, op_name, try m.assemble(s, &query.encoded), null) catch |err| switch (err) {
        error.RequestFailed => return message.fail(op_name ++ ": no reply", .{}),
        else => |e| return e,
    };
    // { type = <the request's type>, data = <answer> }. Json.init refuses "".
    return codec.Json.init(try jsonAt(s, payload, &.{"data"}) orelse "") orelse message.fail(op_name ++ unexpected_reply, .{});
}

const unexpected_reply = ": the node sent an unexpected reply";

/// The action's MessagePack with each network field's text for `m.network`.
fn assemble(m: *Machine, s: Scratch, encoded: *const lua_action.Encoded) Error![]const u8 {
    if (encoded.networks.len == 0) return encoded.msgpack;
    var out: std.Io.Writer.Allocating = .init(s.allocator());
    const w = &out.writer;
    var from: usize = 0;
    for (encoded.networks) |field| {
        w.writeAll(encoded.msgpack[from..field.at]) catch return error.ScratchFull;
        // Lua strings are far shorter than MessagePack's 4 GiB limit.
        msgpack.string(w, field.text[@backingInt(m.network)]) catch return error.ScratchFull;
        from = field.at;
    }
    w.writeAll(encoded.msgpack[from..]) catch return error.ScratchFull;
    return out.written();
}

/// An EIP-712 struct's hash: keccak256 of its type hash and its words, with
/// the Machine's network and the given nonce and action_hash words filled.
fn hashStruct(m: *const Machine, typed: *const lua_action.Struct, nonce: *const [32]u8, action_hash: *const [32]u8) [32]u8 {
    var hash: std.crypto.hash.sha3.Keccak256 = .init(.{});
    hash.update(&typed.type_hash);
    for (typed.words) |*word| hash.update(switch (word.*) {
        .value => |*value| value,
        .network => |*pair| &pair[@backingInt(m.network)],
        .nonce => nonce,
        .action_hash => action_hash,
    });
    return hash.finalResult();
}

/// The bytes action_hash hashes: the action's MessagePack, its nonce, then
/// its vault and its expiry, each marked present or absent. An absent
/// expiry is left out entirely.
fn actionHashInput(w: *std.Io.Writer, body: []const u8, nonce: u64, vault: ?[20]u8, expires_after: ?u64) std.Io.Writer.Error!void {
    try w.writeAll(body);
    try w.writeInt(u64, nonce, .big);
    if (vault) |bytes| {
        try w.writeByte(1);
        try w.writeAll(&bytes);
    } else try w.writeByte(0);
    if (expires_after) |ms| {
        try w.writeByte(0);
        try w.writeInt(u64, ms, .big);
    }
}

/// What a signed action's post sends besides its body.
const Signed = struct { action: *const lua_action.Action, nonce: u64, signature: crypto.Signature };

/// Post `body` as a read, or as an action with `signed`, and return the
/// reply's payload as JSON text, skipping other messages. A post the server
/// could not read fails with its reason.
fn post(m: *Machine, s: Scratch, message: *ErrorMessage, comptime op_name: []const u8, body: []const u8, signed: ?Signed) (Error || rpc.WebSocket.Error)![]const u8 {
    m.post_id += 1;
    var request: std.Io.Writer.Allocating = .init(s.allocator());
    writePost(&request.writer, m.post_id, body, signed) catch |err| switch (err) {
        error.WriteFailed => return error.ScratchFull,
        error.Invalid => return message.fail(op_name ++ ": the {s} is not valid MessagePack", .{if (signed == null) "request" else "action"}),
    };
    try m.node.send(request.written());

    var id_text: [20]u8 = undefined;
    const want = std.fmt.bufPrint(&id_text, "{d}", .{m.post_id}) catch unreachable;
    while (true) {
        const text = try m.node.receive(s);
        const channel = try jsonAt(s, text, &.{"channel"}) orelse {
            const valid = std.json.validate(s.allocator(), text) catch return error.ScratchFull;
            if (!valid) return message.fail(op_name ++ ": the node sent a message that is not JSON", .{});
            continue;
        };
        // { channel = "error", data = <reason> } answers a post it could not read.
        if (std.mem.eql(u8, channel, "\"error\"")) {
            const data = try jsonAt(s, text, &.{"data"}) orelse "null";
            return message.fail(op_name ++ ": {s}", .{try jsonString(s, data) orelse "unknown error"});
        }
        if (!std.mem.eql(u8, channel, "\"post\"")) continue;
        // { channel = "post", data = { id, response = { type, payload } } }
        const reply_id = try jsonAt(s, text, &.{ "data", "id" }) orelse continue;
        if (!std.mem.eql(u8, reply_id, want)) continue;
        const payload = try jsonAt(s, text, &.{ "data", "response", "payload" }) orelse return message.fail(op_name ++ unexpected_reply, .{});
        // { type = "error", payload = <reason> }
        if (try jsonString(s, payload)) |reason| return message.fail(op_name ++ ": {s}", .{reason});
        return payload;
    }
}

/// Write post request `id`: a read's payload is its body as JSON; an
/// action's is { action, nonce, signature } and its target.
fn writePost(w: *std.Io.Writer, id: u64, body: []const u8, signed: ?Signed) msgpack.JsonError!void {
    try w.print("{{\"method\":\"post\",\"id\":{d},\"request\":{{\"type\":\"{s}\",\"payload\":{s}", .{
        id, if (signed == null) "info" else "action", if (signed == null) "" else "{\"action\":",
    });
    if ((try msgpack.toJson(w, body)).len != 0) return error.Invalid;
    if (signed) |a| {
        const sig = a.signature;
        try w.print(",\"nonce\":{d},\"signature\":{{\"r\":\"0x{x:0>64}\",\"s\":\"0x{x:0>64}\",\"v\":{d}}}", .{
            a.nonce, sig.r, sig.s, @as(u8, 27) + sig.y_parity,
        });
        if (a.action.vault) |bytes| try w.print(",\"vaultAddress\":\"{s}\"", .{&hex.encode(20, &bytes)});
        if (a.action.expires_after) |ms| try w.print(",\"expiresAfter\":{d}", .{ms});
        try w.writeByte('}');
    }
    try w.writeAll("}}");
}

/// The JSON text of the value at `path`, a list of object keys, in the
/// JSON text `text`, or null if a key is missing, a value on the way is not
/// an object, or `text` is not JSON up to the value's end.
fn jsonAt(s: Scratch, text: []const u8, path: []const []const u8) Scratch.Error!?[]const u8 {
    var scanner: std.json.Scanner = .initCompleteInput(s.allocator(), text);
    const start = scan(&scanner, s, path) catch |err| switch (err) {
        error.OutOfMemory => return error.ScratchFull,
        else => return null,
    };
    return std.mem.trimEnd(u8, text[start..scanner.cursor], " \t\r\n");
}

/// Move `scanner` past the value at `path` and return where it starts.
fn scan(scanner: *std.json.Scanner, s: Scratch, path: []const []const u8) !usize {
    for (path) |wanted| {
        if (try scanner.next() != .object_begin) return error.NotFound;
        while (true) {
            switch (try scanner.nextAlloc(s.allocator(), .alloc_if_needed)) {
                .object_end => return error.NotFound,
                .string, .allocated_string => |key| if (std.mem.eql(u8, key, wanted)) break,
                else => return error.SyntaxError,
            }
            try scanner.skipValue();
        }
    }
    // Past the ':' and any space, to where the value starts.
    _ = try scanner.peekNextTokenType();
    const start = scanner.cursor;
    try scanner.skipValue();
    return start;
}

/// The text of a JSON string, or null if `json` is another value.
fn jsonString(s: Scratch, json: []const u8) Scratch.Error!?[]const u8 {
    if (json.len == 0 or json[0] != '"') return null;
    return std.json.parseFromSliceLeaky([]const u8, s.allocator(), json, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.ScratchFull,
        else => null,
    };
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
