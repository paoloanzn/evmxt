//! Native math for plugins/uniswap_v3/uniswap_v3.lua.

const std = @import("std");
const extension = @import("extensions.zig");
const hex = extension.kernel.hex;

const Lua = extension.Lua;

pub const functions = .{
    .sqrtPriceLimitX96 = sqrtPriceLimitX96,
};

/// sqrtPriceLimitX96(amount1, amount0): floor(sqrt(amount1 / amount0) * 2^96)
/// as the shortest lowercase 0x hex of a uint160, the form a uint160 Call
/// argument accepts. Each amount is a positive integer or a 0x hex string.
fn sqrtPriceLimitX96(l: Lua) extension.Error!c_int {
    const amount1 = readAmount(l, 1) catch |err| return failAmount(l, "amount1", err);
    const amount0 = readAmount(l, 2) catch |err| return failAmount(l, "amount0", err);
    const price = sqrtPriceX96(amount1, amount0) catch |err| return switch (err) {
        error.Underflow => extension.fail(l, "sqrtPriceLimitX96 underflows uint160", .{}),
        error.Overflow => extension.fail(l, "sqrtPriceLimitX96 exceeds uint160", .{}),
    };
    var buffer: [42]u8 = undefined;
    l.pushString(std.fmt.bufPrint(&buffer, "0x{x}", .{price}) catch unreachable);
    return 1;
}

/// Uniswap V3 stores sqrt(token1 / token0) as a Q64.96 number:
///
///   floor(sqrt(amount1 / amount0) * 2^96) = floor(sqrt((amount1 << 192) / amount0))
///
/// Taking the integer quotient first does not change the final floor.
pub fn sqrtPriceX96(amount1: u256, amount0: u256) error{ Underflow, Overflow }!u160 {
    std.debug.assert(amount0 != 0);
    const quotient = (@as(u512, amount1) << 192) / amount0;
    if (quotient == 0) return error.Underflow;
    // Below 2^320, the square root is below 2^160.
    const narrow = std.math.cast(u320, quotient) orelse return error.Overflow;
    return std.math.sqrt(narrow);
}

const AmountError = error{ NotPositive, Invalid };

/// The unsigned forms the Lua ABI layer accepts: a Lua integer, or "0x" and 1
/// to 64 hex digits. Zero and negative integers are NotPositive.
fn readAmount(l: Lua, index: c_int) AmountError!u256 {
    if (l.isInteger(index)) {
        const value = l.toInteger(index).?;
        return if (value > 0) @intCast(value) else error.NotPositive;
    }
    const text = l.toString(index) orelse return error.Invalid;
    if (text.len < 3 or text.len > 66 or text[0] != '0' or text[1] != 'x') return error.Invalid;
    var bytes: [32]u8 = undefined;
    const value = hex.readBig(u256, hex.decode(text, &bytes) orelse return error.Invalid);
    return if (value != 0) value else error.NotPositive;
}

fn failAmount(l: Lua, comptime name: []const u8, err: AmountError) extension.Error {
    return switch (err) {
        error.NotPositive => extension.fail(l, name ++ " must be positive", .{}),
        error.Invalid => extension.fail(l, name ++ " must be a positive integer or 0x hex string", .{}),
    };
}

test "sqrtPriceX96: exact floors and the uint160 range" {
    try std.testing.expectEqual(1 << 96, try sqrtPriceX96(1, 1));
    try std.testing.expectEqual(0x346dc5d63886594af4f0d, try sqrtPriceX96(2500_000000, 1_000000000_000000000));
    try std.testing.expectEqual(0x4e20000000000000000000000000, try sqrtPriceX96(1_000000000_000000000, 2500_000000));
    try std.testing.expectEqual(0x37f60b79a3af2e5be722db517d6, try sqrtPriceX96(0xdeadbeef, 0x1234));
    try std.testing.expectEqual(0xffffffffffffffffffffffffffffffff7fffffff, try sqrtPriceX96(std.math.maxInt(u128), 1));
    try std.testing.expectError(error.Overflow, sqrtPriceX96(1 << 128, 1));
    try std.testing.expectError(error.Underflow, sqrtPriceX96(1, std.math.maxInt(u256)));
}

test "sqrtPriceLimitX96: Lua arguments and errors" {
    var out: [128]u8 = undefined;
    const cases = [_][2][:0]const u8{
        .{ "return native.sqrtPriceLimitX96(1, 1)", "0x1000000000000000000000000" },
        .{ "return native.sqrtPriceLimitX96('0xDEADbeef', '0x1234')", "0x37f60b79a3af2e5be722db517d6" },
        .{ "return native.sqrtPriceLimitX96('0x' .. ('0'):rep(63) .. '1', 1)", "0x1000000000000000000000000" },
        .{ "return native.sqrtPriceLimitX96(0, 1)", "error: test:1: amount1 must be positive" },
        .{ "return native.sqrtPriceLimitX96(1, '0x00')", "error: test:1: amount0 must be positive" },
        .{ "return native.sqrtPriceLimitX96(1.5, 0)", "error: test:1: amount1 must be a positive integer or 0x hex string" },
        .{ "return native.sqrtPriceLimitX96(1, '0X1')", "error: test:1: amount0 must be a positive integer or 0x hex string" },
        .{ "return native.sqrtPriceLimitX96(1, '0x1g')", "error: test:1: amount0 must be a positive integer or 0x hex string" },
        .{ "return native.sqrtPriceLimitX96('0x' .. ('1'):rep(65), 1)", "error: test:1: amount1 must be a positive integer or 0x hex string" },
        .{ "return native.sqrtPriceLimitX96(1)", "error: test:1: amount0 must be a positive integer or 0x hex string" },
        .{ "return native.sqrtPriceLimitX96(1, '0x' .. ('f'):rep(64))", "error: test:1: sqrtPriceLimitX96 underflows uint160" },
        .{ "return native.sqrtPriceLimitX96('0x' .. ('f'):rep(64), 1)", "error: test:1: sqrtPriceLimitX96 exceeds uint160" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], try extension.testRun(@This(), case[0], &out));
    }
}
