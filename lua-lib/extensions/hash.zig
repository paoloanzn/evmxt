//! Hash functions over Lua strings.

const std = @import("std");
const extension = @import("extensions.zig");
const crypto = extension.kernel.crypto;

const Lua = extension.Lua;

pub const functions = .{
    .keccak256 = keccak256,
};

/// keccak256(bytes): the Keccak-256 hash of a string, as 32 raw bytes.
fn keccak256(l: Lua) extension.Error!c_int {
    l.pushString(&crypto.keccak256(l.checkString(1)));
    return 1;
}

test "keccak256: known hashes" {
    var out: [128]u8 = undefined;
    const code =
        \\local function hex(s) return (s:gsub(".", function(c) return ("%02x"):format(c:byte()) end)) end
        \\return hex(native.keccak256("")) .. " " .. hex(native.keccak256("transfer(address,uint256)"):sub(1, 4))
    ;
    try std.testing.expectEqualStrings(
        "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470 a9059cbb",
        try extension.testRun(@This(), code, &out),
    );
}

test "keccak256: argument error" {
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "error: test:1: bad argument #1 to 'keccak256' (string expected, got no value)",
        try extension.testRun(@This(), "return native.keccak256()", &out),
    );
}
