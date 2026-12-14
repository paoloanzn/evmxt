//! The Hyperliquid chain's trading layer, HyperCore: its operations, the
//! state they leave for each other, and the node's WebSocket API they
//! reach. Keys are secp256k1, as on Ethereum, and cross the Lua boundary as
//! 0x hex.
//!
//! An action is signed in one of two ways. An L1 action, such as an order,
//! is hashed: keccak256 of its MessagePack, its nonce, its vault and its
//! expiry, signed as the EIP-712 message Agent { source, connectionId }. A
//! user-signed action, such as a transfer, is signed as EIP-712 typed data
//! of its own fields. Both are sent as JSON, with their nonce and signature.
//! https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/exchange-endpoint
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
    /// Sign for testnet instead of mainnet. A signature for one is refused
    /// by the other.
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
};

/// What the operation takes from Lua (see kernel/lua/codec.zig).
pub fn Request(comptime op: Operation) type {
    return switch (op) {
        .wallet_create => void,
        .set_wallet => KeyInput,
        .call => lua_action.Action,
    };
}

/// What the operation hands back to Lua. Slices point into its scratch.
pub fn Result(comptime op: Operation) type {
    return switch (op) {
        .wallet_create => NewWallet,
        .set_wallet => bool,
        .call => []const u8,
    };
}

/// Run the operation. On failure, `message` says why.
pub fn execute(m: *Machine, comptime op: Operation, request: *const Request(op), s: Scratch, message: *ErrorMessage) Error!Result(op) {
    switch (op) {
        .wallet_create => return m.walletCreate(message),
        .set_wallet => return m.setWallet(message, request),
        .call => return m.call(s, message, request),
    }
}

/// What a signature says it is for, so that one network refuses another's.
pub const Network = enum {
    mainnet,
    testnet,

    /// Agent.source in an L1 action's signature.
    fn source(network: Network) []const u8 {
        return if (network == .mainnet) "a" else "b";
    }

    /// hyperliquidChain in a user-signed action.
    fn chain(network: Network) []const u8 {
        return if (network == .mainnet) "Mainnet" else "Testnet";
    }
};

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
/// server's response as JSON text, such as an order's statuses. A refused
/// action fails with the server's reason.
fn call(m: *Machine, s: Scratch, message: *ErrorMessage, action: *const lua_action.Action) Error![]const u8 {
    const op_name = "hyperliquid.call";
    const wallet = m.state.ptr(keys.wallet) orelse return message.fail(op_name ++ " requires an active wallet", .{});
    if (!m.node.configured()) return message.fail(op_name ++ " requires a WebSocket URL", .{});

    // A nonce is used once per signer; the server keeps the largest ones
    // and takes new ones only within a day or two of its clock.
    const last = m.state.get(keys.nonce);
    const now: u64 = @intCast(@max(0, std.Io.Clock.real.now(m.io).toMilliseconds()));
    const nonce = action.nonce orelse @max(now, last + 1, lua_action.min_nonce);
    m.state.put(keys.nonce, @max(last, nonce));

    for (action.nonces) |field| msgpack.patchUint64(action.msgpack[field.at..][0..9], nonce);
    var body = action.msgpack;
    const digest = if (action.user_signed) |signed| digest: {
        var hashed: std.Io.Writer.Allocating = .init(s.allocator());
        const w = &hashed.writer;
        w.writeAll(&signed.type_hash) catch return error.ScratchFull;
        w.writeAll(&crypto.keccak256(m.network.chain())) catch return error.ScratchFull;
        for (signed.words, 0..) |*word, i| {
            for (action.nonces) |field| {
                if (field.word == i) std.mem.writeInt(u64, word[24..32], nonce, .big);
            }
            w.writeAll(word) catch return error.ScratchFull;
        }
        // The JSON also says which chain it is for and which signed it.
        var full: std.Io.Writer.Allocating = .init(s.allocator());
        appendUserFields(&full.writer, body, m.network) catch return error.ScratchFull;
        body = full.written();
        break :digest typedDataHash(&user_domain, &crypto.keccak256(hashed.written()));
    } else digest: {
        var hashed: std.Io.Writer.Allocating = .init(s.allocator());
        const w = &hashed.writer;
        connectionInput(w, body, nonce, action.vault, action.expires_after) catch return error.ScratchFull;
        const connection_id = crypto.keccak256(hashed.written());
        var agent: [96]u8 = undefined;
        agent[0..32].* = agent_type_hash;
        agent[32..64].* = crypto.keccak256(m.network.source());
        agent[64..96].* = connection_id;
        break :digest typedDataHash(&l1_domain, &crypto.keccak256(&agent));
    };
    const signature = m.secp.sign(&wallet.key, &digest) orelse return message.fail(op_name ++ ": signing failed", .{});

    m.post_id += 1;
    var request: std.Io.Writer.Allocating = .init(s.allocator());
    writePost(&request.writer, m.post_id, body, nonce, signature, action.vault, action.expires_after) catch |err| switch (err) {
        error.WriteFailed => return error.ScratchFull,
        error.Invalid => return message.fail(op_name ++ ": the action is not valid MessagePack", .{}),
    };
    const no_reply = op_name ++ ": no reply to nonce {d}; resend with this nonce so that it is taken at most once";
    m.node.send(request.written()) catch return message.fail(no_reply, .{nonce});
    return m.awaitPost(s, message, m.post_id, op_name) catch |err| switch (err) {
        error.RequestFailed => return message.fail(no_reply, .{nonce}),
        else => |e| return e,
    };
}

/// The bytes an L1 action's connectionId hashes: its MessagePack, its nonce,
/// then its vault and its expiry, each marked present or absent. An absent
/// expiry is left out entirely.
fn connectionInput(w: *std.Io.Writer, body: []const u8, nonce: u64, vault: ?[20]u8, expires_after: ?u64) std.Io.Writer.Error!void {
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

/// Append hyperliquidChain and signatureChainId to a user-signed action,
/// whose map header already counts them.
fn appendUserFields(w: *std.Io.Writer, body: []const u8, network: Network) error{WriteFailed}!void {
    try w.writeAll(body);
    msgpack.string(w, "hyperliquidChain") catch return error.WriteFailed;
    msgpack.string(w, network.chain()) catch return error.WriteFailed;
    msgpack.string(w, "signatureChainId") catch return error.WriteFailed;
    msgpack.string(w, signature_chain_id) catch return error.WriteFailed;
}

/// Write the post request of a signed action.
fn writePost(
    w: *std.Io.Writer,
    id: u64,
    body: []const u8,
    nonce: u64,
    signature: crypto.Signature,
    vault: ?[20]u8,
    expires_after: ?u64,
) msgpack.JsonError!void {
    try w.print("{{\"method\":\"post\",\"id\":{d},\"request\":{{\"type\":\"action\",\"payload\":{{\"action\":", .{id});
    if ((try msgpack.toJson(w, body)).len != 0) return error.Invalid;
    var r: [32]u8 = undefined;
    var s: [32]u8 = undefined;
    std.mem.writeInt(u256, &r, signature.r, .big);
    std.mem.writeInt(u256, &s, signature.s, .big);
    try w.print(",\"nonce\":{d},\"signature\":{{\"r\":\"{s}\",\"s\":\"{s}\",\"v\":{d}}}", .{
        nonce, &hex.encode(32, &r), &hex.encode(32, &s), @as(u8, 27) + signature.y_parity,
    });
    if (vault) |bytes| try w.print(",\"vaultAddress\":\"{s}\"", .{&hex.encode(20, &bytes)});
    if (expires_after) |ms| try w.print(",\"expiresAfter\":{d}", .{ms});
    try w.writeAll("}}}");
}

/// Read messages until the reply to post `id`, skipping others, and return
/// its response as JSON text when the server took the action.
fn awaitPost(m: *Machine, s: Scratch, message: *ErrorMessage, id: u64, comptime op_name: []const u8) (Error || rpc.WebSocket.Error)![]const u8 {
    const Reply = struct {
        channel: []const u8,
        data: std.json.Value = .null,
    };
    var id_text: [20]u8 = undefined;
    const want = std.fmt.bufPrint(&id_text, "{d}", .{id}) catch unreachable;
    while (true) {
        const text = try m.node.receive(s);
        const reply = std.json.parseFromSliceLeaky(Reply, s.allocator(), text, .{
            .ignore_unknown_fields = true,
            .parse_numbers = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.ScratchFull,
            else => return message.fail(op_name ++ ": the node sent a message that is not JSON", .{}),
        };
        if (std.mem.eql(u8, reply.channel, "error")) {
            const reason = if (reply.data == .string) reply.data.string else "unknown error";
            return message.fail(op_name ++ ": {s}", .{reason});
        }
        if (!std.mem.eql(u8, reply.channel, "post") or reply.data != .object) continue;
        const reply_id = reply.data.object.get("id") orelse continue;
        if (reply_id != .number_string or !std.mem.eql(u8, reply_id.number_string, want)) continue;
        return m.postResponse(s, message, reply.data.object.get("response") orelse .null, op_name);
    }
}

/// A post's response: { type = "action", payload = { status, response } },
/// or { type = "error", payload = <reason> }.
fn postResponse(_: *Machine, s: Scratch, message: *ErrorMessage, response: std.json.Value, comptime op_name: []const u8) Error![]const u8 {
    const invalid = op_name ++ ": the node sent an unexpected reply";
    if (response != .object) return message.fail(invalid, .{});
    const payload = response.object.get("payload") orelse return message.fail(invalid, .{});
    if (payload == .string) return message.fail(op_name ++ ": {s}", .{payload.string});
    if (payload != .object) return message.fail(invalid, .{});
    const status = payload.object.get("status") orelse return message.fail(invalid, .{});
    const result = payload.object.get("response") orelse .null;
    if (status != .string) return message.fail(invalid, .{});
    if (!std.mem.eql(u8, status.string, "ok")) {
        const reason = if (result == .string) result.string else status.string;
        return message.fail(op_name ++ ": {s}", .{reason});
    }
    return std.json.Stringify.valueAlloc(s.allocator(), result, .{}) catch error.ScratchFull;
}

/// The EIP-712 hash of a message: keccak256(0x1901 ‖ domain ‖ struct hash).
fn typedDataHash(domain: *const [32]u8, struct_hash: *const [32]u8) [32]u8 {
    var bytes: [66]u8 = undefined;
    bytes[0..2].* = .{ 0x19, 0x01 };
    bytes[2..34].* = domain.*;
    bytes[34..66].* = struct_hash.*;
    return crypto.keccak256(&bytes);
}

/// An EIP712Domain's hash, with no verifying contract (the zero address).
fn domainHash(comptime domain_name: []const u8, chain_id: u256) [32]u8 {
    @setEvalBranchQuota(100_000);
    var bytes: [160]u8 = @splat(0);
    bytes[0..32].* = crypto.keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes[32..64].* = crypto.keccak256(domain_name);
    bytes[64..96].* = crypto.keccak256("1");
    std.mem.writeInt(u256, bytes[96..128], chain_id, .big);
    return crypto.keccak256(&bytes);
}

/// The chain a user-signed action names as the one its wallet signed on.
/// Any is accepted; this is the one Hyperliquid's own SDK names.
const signature_chain_id = "0x66eee";

const l1_domain = domainHash("Exchange", 1337);
const user_domain = domainHash("HyperliquidSignTransaction", 0x66eee);
const agent_type_hash = hash: {
    @setEvalBranchQuota(100_000);
    break :hash crypto.keccak256("Agent(string source,bytes32 connectionId)");
};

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
