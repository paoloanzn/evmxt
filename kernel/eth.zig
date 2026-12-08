//! Fixed-size Ethereum values shared across the kernel. Their sizes are part
//! of the types, so a 19-byte address or a 31-byte hash cannot be passed.

const std = @import("std");

pub const Address = [20]u8;
pub const Hash = [32]u8;
pub const Selector = [4]u8;

/// An uncompressed secp256k1 public key without its 0x04 prefix: x then y.
pub const PublicKey = [64]u8;

/// An amount of wei, or wei per gas.
pub const Wei = u256;

/// A secp256k1 secret key. Wipe it once it is no longer needed.
pub const PrivateKey = struct {
    bytes: [32]u8,

    pub fn wipe(key: *PrivateKey) void {
        std.crypto.secureZero(u8, &key.bytes);
    }
};
