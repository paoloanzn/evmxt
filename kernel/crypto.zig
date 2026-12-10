//! Keccak-256 and secp256k1: Ethereum keys, addresses and signatures.

const std = @import("std");
const eth = @import("eth.zig");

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

pub const Secp256k1 = @import("crypto/Secp256k1.zig");

test "keccak256: empty input" {
    var expected: eth.Hash = undefined;
    _ = try std.fmt.hexToBytes(&expected, "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470");
    try std.testing.expectEqual(expected, keccak256(""));
}

test {
    _ = Secp256k1;
}
