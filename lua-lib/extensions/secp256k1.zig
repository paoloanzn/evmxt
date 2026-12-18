//! The secp256k1 curve: the public key of a private key.

const std = @import("std");
const extension = @import("extensions.zig");
const crypto = extension.kernel.crypto;

const Lua = extension.Lua;

pub const functions = .{
    .public_key = publicKey,
};

/// public_key(private_key): the public key of a 32-byte raw private key,
/// as 64 raw bytes: x then y, big-endian, without the 0x04 marker.
fn publicKey(l: Lua) extension.Error!c_int {
    const bytes = l.checkString(1);
    var key: crypto.PrivateKey = undefined;
    defer key.wipe();
    if (bytes.len != key.bytes.len) return invalidKey(l);
    @memcpy(&key.bytes, bytes);

    // A context per call, on the stack: it is rare and the context small.
    var region: [1024]u8 align(16) = undefined;
    var static_owner: std.heap.FixedBufferAllocator = .init(&region);
    var seed: [32]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&seed);
    const secp = crypto.Secp256k1.init(.init(&static_owner), &seed) catch return invalidKey(l);
    defer secp.deinit();

    const public_key = secp.publicKey(&key) orelse return invalidKey(l);
    l.pushString(&public_key);
    return 1;
}

fn invalidKey(l: Lua) extension.Error {
    return extension.fail(l, "invalid private key or unavailable crypto provider", .{});
}

test "public_key: a known key" {
    var out: [256]u8 = undefined;
    const code =
        \\local key = ("4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318"):gsub("..", function(h) return string.char(tonumber(h, 16)) end)
        \\local public_key = native.public_key(key)
        \\return #public_key .. " " .. public_key:sub(1, 4):gsub(".", function(c) return ("%02x"):format(c:byte()) end)
    ;
    try std.testing.expectEqualStrings("64 4e3b81af", try extension.testRun(@This(), code, &out));
}

test "public_key: invalid keys" {
    var out: [256]u8 = undefined;
    const message = "error: test:1: invalid private key or unavailable crypto provider";
    const calls = [_][:0]const u8{
        "return native.public_key(('\\0'):rep(32))",
        "return native.public_key(('\\255'):rep(32))",
        "return native.public_key(('\\17'):rep(31))",
        "return native.public_key(('\\17'):rep(33))",
    };
    for (calls) |code| {
        try std.testing.expectEqualStrings(message, try extension.testRun(@This(), code, &out));
    }
}
