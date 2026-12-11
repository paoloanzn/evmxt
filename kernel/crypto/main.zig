//! Keccak-256 and secp256k1 keys and signatures.

const std = @import("std");

pub fn keccak256(data: []const u8) [32]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha3.Keccak256.hash(data, &hash, .{});
    return hash;
}

pub const Signature = struct {
    y_parity: u1,
    r: u256,
    s: u256,
};

pub const Secp256k1 = @import("Secp256k1.zig");
pub const PrivateKey = Secp256k1.PrivateKey;
pub const PublicKey = Secp256k1.PublicKey;

test "keccak256: empty input" {
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470");
    try std.testing.expectEqual(expected, keccak256(""));
}

test {
    _ = Secp256k1;
}
