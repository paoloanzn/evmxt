//! What an encoded action becomes before it is posted: its MessagePack with
//! the network's text in its network fields, the hash a signature covers
//! through action_hash, the EIP-712 digest that is signed, and the JSON
//! payload sent.
//! https://eips.ethereum.org/EIPS/eip-712

const std = @import("std");
const crypto = @import("../crypto/main.zig");
const hex = @import("../hex.zig");
const lua_action = @import("lua_action.zig");
const msgpack = @import("msgpack.zig");

const Scratch = @import("../Scratch.zig");

/// Which text network fields take. A signature for one network is refused
/// by the other.
pub const Network = enum(u1) { mainnet, testnet };

/// The action's MessagePack with each network field's text for `network`.
pub fn assemble(s: Scratch, encoded: *const lua_action.Encoded, network: Network) Scratch.Error![]const u8 {
    if (encoded.networks.len == 0) return encoded.msgpack;
    var out: std.Io.Writer.Allocating = .init(s.allocator());
    const w = &out.writer;
    var from: usize = 0;
    for (encoded.networks) |field| {
        w.writeAll(encoded.msgpack[from..field.at]) catch return error.ScratchFull;
        // Lua strings are far shorter than MessagePack's 4 GiB limit.
        msgpack.string(w, field.text[@backingInt(network)]) catch return error.ScratchFull;
        from = field.at;
    }
    w.writeAll(encoded.msgpack[from..]) catch return error.ScratchFull;
    return out.written();
}

/// action_hash: keccak256 of the action's MessagePack, its nonce, then its
/// vault and its expiry, each marked present or absent. An absent expiry is
/// left out entirely.
pub fn hash(body: []const u8, nonce: u64, vault: ?[20]u8, expires_after: ?u64) [32]u8 {
    var hasher: std.crypto.hash.sha3.Keccak256 = .init(.{});
    hasher.update(body);
    hasher.update(&std.mem.toBytes(std.mem.nativeToBig(u64, nonce)));
    if (vault) |bytes| {
        hasher.update(&.{1});
        hasher.update(&bytes);
    } else hasher.update(&.{0});
    if (expires_after) |ms| {
        hasher.update(&.{0});
        hasher.update(&std.mem.toBytes(std.mem.nativeToBig(u64, ms)));
    }
    return hasher.finalResult();
}

/// The EIP-712 digest of the typed data, with its network, nonce and
/// action_hash words filled.
pub fn digest(signature: *const lua_action.Signature, network: Network, nonce: u64, action_hash: *const [32]u8) [32]u8 {
    const nonce_word = std.mem.toBytes(std.mem.nativeToBig(u256, nonce));
    const domain = hashStruct(&signature.domain, network, &nonce_word, action_hash);
    const message = hashStruct(&signature.message, network, &nonce_word, action_hash);
    return crypto.keccak256(&([2]u8{ 0x19, 0x01 } ++ domain ++ message));
}

/// An EIP-712 struct's hash: keccak256 of its type hash and its words.
fn hashStruct(typed: *const lua_action.Struct, network: Network, nonce: *const [32]u8, action_hash: *const [32]u8) [32]u8 {
    var hasher: std.crypto.hash.sha3.Keccak256 = .init(.{});
    hasher.update(&typed.type_hash);
    for (typed.words) |*word| hasher.update(switch (word.*) {
        .value => |*value| value,
        .network => |*pair| &pair[@backingInt(network)],
        .nonce => nonce,
        .action_hash => action_hash,
    });
    return hasher.finalResult();
}

/// What a signed action's payload sends besides the action.
pub const Signed = struct {
    nonce: u64,
    signature: crypto.Signature,
    vault: ?[20]u8,
    expires_after: ?u64,
};

/// Write a post request's payload: a read's is its action as JSON; a signed
/// action's is { action, nonce, signature } and its target.
pub fn writePayload(w: *std.Io.Writer, body: []const u8, signed: ?Signed) msgpack.JsonError!void {
    if (signed != null) try w.writeAll("{\"action\":");
    if ((try msgpack.toJson(w, body)).len != 0) return error.Invalid;
    const a = signed orelse return;
    try w.print(",\"nonce\":{d},\"signature\":{{\"r\":\"0x{x:0>64}\",\"s\":\"0x{x:0>64}\",\"v\":{d}}}", .{
        a.nonce, a.signature.r, a.signature.s, @as(u8, 27) + a.signature.y_parity,
    });
    if (a.vault) |bytes| try w.print(",\"vaultAddress\":\"{s}\"", .{&hex.encode(20, &bytes)});
    if (a.expires_after) |ms| try w.print(",\"expiresAfter\":{d}", .{ms});
    try w.writeByte('}');
}

test "writePayload: a signed action's payload, its r and s in 64 digits" {
    var buffer: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writePayload(&w, "\x81\xa4type\xa4noop", .{
        .nonce = 1700000000000,
        .signature = .{ .r = 1, .s = 0xab, .y_parity = 1 },
        .vault = null,
        .expires_after = 1700000060000,
    });
    try std.testing.expectEqualStrings("{\"action\":{\"type\":\"noop\"},\"nonce\":1700000000000,\"signature\":{\"r\":\"0x" ++
        "0000000000000000000000000000000000000000000000000000000000000001\",\"s\":\"0x" ++
        "00000000000000000000000000000000000000000000000000000000000000ab\",\"v\":28},\"expiresAfter\":1700000060000}", w.buffered());
}
