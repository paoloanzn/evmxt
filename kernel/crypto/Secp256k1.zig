//! The libsecp256k1 context that secret-key operations need. Make one per
//! process, at startup.

const std = @import("std");
const c = @import("c");
const crypto = @import("main.zig");
const Static = @import("../Static.zig");

const Signature = crypto.Signature;

const Secp256k1 = @This();

ctx: *c.secp256k1_context,

/// A secret key. Wipe it once it is no longer needed.
pub const PrivateKey = struct {
    bytes: [32]u8,

    pub fn wipe(key: *PrivateKey) void {
        std.crypto.secureZero(u8, &key.bytes);
    }
};

/// An uncompressed public key without its 0x04 prefix: x then y.
pub const PublicKey = [64]u8;

const flags = c.SECP256K1_CONTEXT_NONE;

/// The context takes a few hundred bytes of static memory, aligned as the
/// library requires. `seed` randomizes it, which blinds the secret-key
/// computations against side channels; signatures do not depend on it.
pub fn init(static: Static, seed: *const [32]u8) Static.Error!Secp256k1 {
    const memory = try static.alignedAlloc(u8, .@"16", c.secp256k1_context_preallocated_size(flags));
    const ctx = c.secp256k1_context_preallocated_create(memory.ptr, flags).?;
    std.debug.assert(c.secp256k1_context_randomize(ctx, seed) == 1);
    return .{ .ctx = ctx };
}

pub fn deinit(secp: Secp256k1) void {
    c.secp256k1_context_preallocated_destroy(secp.ctx);
}

/// A random valid key from fresh system entropy.
pub fn generateKey(secp: Secp256k1, io: std.Io) std.Io.RandomSecureError!PrivateKey {
    var key: PrivateKey = undefined;
    errdefer key.wipe();
    while (true) {
        try io.randomSecure(&key.bytes);
        if (c.secp256k1_ec_seckey_verify(secp.ctx, &key.bytes) == 1) return key;
    }
}

/// Null when the key is zero or not below the curve order.
pub fn publicKey(secp: Secp256k1, key: *const PrivateKey) ?PublicKey {
    var point: c.secp256k1_pubkey = undefined;
    if (c.secp256k1_ec_pubkey_create(secp.ctx, &point, &key.bytes) != 1) return null;
    var serialized: [65]u8 = undefined;
    var len: usize = serialized.len;
    _ = c.secp256k1_ec_pubkey_serialize(secp.ctx, &serialized, &len, &point, c.SECP256K1_EC_UNCOMPRESSED);
    return serialized[1..65].*;
}

/// A deterministic (RFC 6979) signature, or null for an invalid key.
pub fn sign(secp: Secp256k1, key: *const PrivateKey, hash: *const [32]u8) ?Signature {
    var signature: c.secp256k1_ecdsa_recoverable_signature = undefined;
    if (c.secp256k1_ecdsa_sign_recoverable(secp.ctx, &signature, hash, &key.bytes, null, null) != 1) return null;
    var compact: [64]u8 = undefined;
    var recovery_id: c_int = 0;
    _ = c.secp256k1_ecdsa_recoverable_signature_serialize_compact(secp.ctx, &compact, &recovery_id, &signature);
    // Ethereum only accepts 0 and 1; 2 and 3 need an r above the group order.
    if (recovery_id > 1) return null;
    return .{
        .y_parity = @intCast(recovery_id),
        .r = std.mem.readInt(u256, compact[0..32], .big),
        .s = std.mem.readInt(u256, compact[32..64], .big),
    };
}

test "Secp256k1: publicKey refuses invalid keys" {
    var region: [1024]u8 = undefined;
    var static_owner: std.heap.FixedBufferAllocator = .init(&region);
    const secp: Secp256k1 = try .init(.init(&static_owner), &@splat(7));
    defer secp.deinit();

    try std.testing.expectEqual(null, secp.publicKey(&.{ .bytes = @splat(0) }));
    try std.testing.expectEqual(null, secp.publicKey(&.{ .bytes = @splat(0xff) }));
}

test "Secp256k1: sign is deterministic and recovers the key" {
    var region: [1024]u8 = undefined;
    var static_owner: std.heap.FixedBufferAllocator = .init(&region);
    const secp: Secp256k1 = try .init(.init(&static_owner), &@splat(7));
    defer secp.deinit();

    const key: PrivateKey = .{ .bytes = @splat(0x42) };
    const hash = crypto.keccak256("evmxt");
    const signature = secp.sign(&key, &hash).?;

    var compact: [64]u8 = undefined;
    std.mem.writeInt(u256, compact[0..32], signature.r, .big);
    std.mem.writeInt(u256, compact[32..64], signature.s, .big);
    var recoverable: c.secp256k1_ecdsa_recoverable_signature = undefined;
    try std.testing.expectEqual(1, c.secp256k1_ecdsa_recoverable_signature_parse_compact(secp.ctx, &recoverable, &compact, signature.y_parity));
    var point: c.secp256k1_pubkey = undefined;
    try std.testing.expectEqual(1, c.secp256k1_ecdsa_recover(secp.ctx, &point, &recoverable, &hash));
    var serialized: [65]u8 = undefined;
    var len: usize = serialized.len;
    _ = c.secp256k1_ec_pubkey_serialize(secp.ctx, &serialized, &len, &point, c.SECP256K1_EC_UNCOMPRESSED);
    try std.testing.expectEqual(secp.publicKey(&key).?, serialized[1..65].*);

    // RFC 6979: the same key and hash always give the same signature.
    try std.testing.expectEqual(signature, secp.sign(&key, &hash).?);
}
