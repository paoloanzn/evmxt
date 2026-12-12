//! Native helpers for lua-lib/evm/compiler.lua.

const extension = @import("extensions.zig");
const crypto = extension.kernel.crypto;

const Lua = extension.Lua;

pub const functions = .{
    .selector = selector,
};

/// selector(signature): the first 4 bytes of the signature's Keccak-256 hash,
/// as a raw string.
fn selector(l: Lua) extension.Error!c_int {
    const signature = l.checkString(1);
    l.pushString(crypto.keccak256(signature)[0..4]);
    return 1;
}

const std = @import("std");

test "selector: a known function selector" {
    var out: [64]u8 = undefined;
    const code =
        \\local raw = native.selector("transfer(address,uint256)")
        \\return #raw .. ":" .. raw:gsub(".", function(c) return ("%02x"):format(c:byte()) end)
    ;
    try std.testing.expectEqualStrings("4:a9059cbb", try extension.testRun(@This(), code, &out));
}

test "selector: argument error" {
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "error: test:1: bad argument #1 to 'selector' (string expected, got no value)",
        try extension.testRun(@This(), "return native.selector()", &out),
    );
}
