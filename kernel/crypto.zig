//! Keccak-256 and secp256k1: Ethereum keys, addresses and signatures.

const std = @import("std");
const c = @import("c");
const eth = @import("eth.zig");
const mem = @import("mem.zig");

pub fn keccak256(data: []const u8) eth.Hash {
    var hash: eth.Hash = undefined;
    std.crypto.hash.sha3.Keccak256.hash(data, &hash, .{});
    return hash;
}

/// The last 20 bytes of the public key's Keccak-256 hash.
pub fn address(public_key: *const eth.PublicKey) eth.Address {
    return keccak256(public_key)[12..32].*;
}

pub const Signature = struct {
    y_parity: u1,
    r: u256,
    s: u256,
};

/// The libsecp256k1 context that secret-key operations need. Make one per
/// process, at startup.
pub const Secp256k1 = struct {
    ctx: *c.secp256k1_context,

    const flags = c.SECP256K1_CONTEXT_NONE;

    /// The context takes a few hundred bytes of static memory, aligned as the
    /// library requires. `seed` randomizes it, which blinds the secret-key
    /// computations against side channels; signatures do not depend on it.
    pub fn init(static: mem.Static, seed: *const [32]u8) mem.Static.Error!Secp256k1 {
        const memory = try static.alignedAlloc(u8, .@"16", c.secp256k1_context_preallocated_size(flags));
        const ctx = c.secp256k1_context_preallocated_create(memory.ptr, flags).?;
        std.debug.assert(c.secp256k1_context_randomize(ctx, seed) == 1);
        return .{ .ctx = ctx };
    }

    pub fn deinit(secp: Secp256k1) void {
        c.secp256k1_context_preallocated_destroy(secp.ctx);
    }

    /// A random valid key from fresh system entropy.
    pub fn generateKey(secp: Secp256k1, io: std.Io) std.Io.RandomSecureError!eth.PrivateKey {
        var key: eth.PrivateKey = undefined;
        errdefer key.wipe();
        while (true) {
            try io.randomSecure(&key.bytes);
            if (c.secp256k1_ec_seckey_verify(secp.ctx, &key.bytes) == 1) return key;
        }
    }

    /// Null when the key is zero or not below the curve order.
    pub fn publicKey(secp: Secp256k1, key: *const eth.PrivateKey) ?eth.PublicKey {
        var point: c.secp256k1_pubkey = undefined;
        if (c.secp256k1_ec_pubkey_create(secp.ctx, &point, &key.bytes) != 1) return null;
        var serialized: [65]u8 = undefined;
        var len: usize = serialized.len;
        _ = c.secp256k1_ec_pubkey_serialize(secp.ctx, &serialized, &len, &point, c.SECP256K1_EC_UNCOMPRESSED);
        return serialized[1..65].*;
    }

    /// A deterministic (RFC 6979) signature, or null for an invalid key.
    pub fn sign(secp: Secp256k1, key: *const eth.PrivateKey, hash: *const eth.Hash) ?Signature {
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
};

test "Secp256k1: publicKey of a known key and of invalid keys" {
    var region: [1024]u8 = undefined;
    var static_owner: mem.StaticOwner = .init(&region);
    const secp: Secp256k1 = try .init(static_owner.static(), &@splat(7));
    defer secp.deinit();

    var key: eth.PrivateKey = .{ .bytes = undefined };
    _ = try std.fmt.hexToBytes(&key.bytes, "4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318");
    var expected: eth.Address = undefined;
    _ = try std.fmt.hexToBytes(&expected, "2c7536e3605d9c16a7a3d7b1898e529396a65c23");
    try std.testing.expectEqual(expected, address(&secp.publicKey(&key).?));

    try std.testing.expectEqual(null, secp.publicKey(&.{ .bytes = @splat(0) }));
    try std.testing.expectEqual(null, secp.publicKey(&.{ .bytes = @splat(0xff) }));
}

test "Secp256k1: sign is deterministic and recovers the key" {
    var region: [1024]u8 = undefined;
    var static_owner: mem.StaticOwner = .init(&region);
    const secp: Secp256k1 = try .init(static_owner.static(), &@splat(7));
    defer secp.deinit();

    const key: eth.PrivateKey = .{ .bytes = @splat(0x42) };
    const hash = keccak256("evmxt");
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

test "keccak256: empty input" {
    var expected: eth.Hash = undefined;
    _ = try std.fmt.hexToBytes(&expected, "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470");
    try std.testing.expectEqual(expected, keccak256(""));
}
