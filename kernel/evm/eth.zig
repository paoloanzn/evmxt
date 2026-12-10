//! Fixed-size Ethereum values. Their sizes are part of the types, so a
//! 19-byte address or a 31-byte hash cannot be passed.

const std = @import("std");
const crypto = @import("../crypto/main.zig");

pub const Address = [20]u8;
pub const Hash = [32]u8;
pub const Selector = [4]u8;

/// A secp256k1 secret key. Wipe it once it is no longer needed.
pub const PrivateKey = crypto.PrivateKey;

/// An uncompressed secp256k1 public key without its 0x04 prefix: x then y.
pub const PublicKey = crypto.PublicKey;

/// An amount of wei, or wei per gas.
pub const Wei = u256;

/// The last 20 bytes of the public key's Keccak-256 hash.
pub fn address(public_key: *const PublicKey) Address {
    return crypto.keccak256(public_key)[12..32].*;
}

test "address: of a known key" {
    var region: [1024]u8 = undefined;
    var static_owner: std.heap.FixedBufferAllocator = .init(&region);
    const secp: crypto.Secp256k1 = try .init(.init(&static_owner), &@splat(7));
    defer secp.deinit();

    var key: PrivateKey = .{ .bytes = undefined };
    _ = try std.fmt.hexToBytes(&key.bytes, "4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318");
    var expected: Address = undefined;
    _ = try std.fmt.hexToBytes(&expected, "2c7536e3605d9c16a7a3d7b1898e529396a65c23");
    try std.testing.expectEqual(expected, address(&secp.publicKey(&key).?));
}
