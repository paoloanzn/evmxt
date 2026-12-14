//! Base58 with the Bitcoin alphabet: how Solana writes keys, signatures and
//! blockhashes. Each leading zero byte is a leading '1'.

const std = @import("std");
const Scratch = @import("../Scratch.zig");

const alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";

/// The longest text `n` bytes encode to.
pub fn maxEncodedLen(n: usize) usize {
    // log(256) / log(58) < 1.38
    return n * 138 / 100 + 1;
}

/// Write `bytes` as text into `out`, which holds at least
/// `maxEncodedLen(bytes.len)` bytes, and return the text.
pub fn encode(out: []u8, bytes: []const u8) []const u8 {
    std.debug.assert(out.len >= maxEncodedLen(bytes.len));
    const zeros = std.mem.indexOfNone(u8, bytes, &.{0}) orelse bytes.len;
    // Base-58 digits, least significant first, built in the tail of `out`.
    const digits = out[zeros..];
    var len: usize = 0;
    for (bytes[zeros..]) |byte| {
        var carry: u32 = byte;
        for (digits[0..len]) |*digit| {
            carry += @as(u32, digit.*) << 8;
            digit.* = @intCast(carry % 58);
            carry /= 58;
        }
        while (carry > 0) : (carry /= 58) {
            digits[len] = @intCast(carry % 58);
            len += 1;
        }
    }
    std.mem.reverse(u8, digits[0..len]);
    for (digits[0..len]) |*digit| digit.* = alphabet[digit.*];
    @memset(out[0..zeros], '1');
    return out[0 .. zeros + len];
}

/// `bytes` as text in scratch memory.
pub fn encodeAlloc(s: Scratch, bytes: []const u8) Scratch.Error![]const u8 {
    return encode(try s.alloc(u8, maxEncodedLen(bytes.len)), bytes);
}

/// The `n` bytes `text` encodes, or null if it is not base58 or encodes a
/// different number of bytes.
pub fn decode(comptime n: usize, text: []const u8) ?[n]u8 {
    if (text.len > maxEncodedLen(n)) return null;
    const zeros = std.mem.indexOfNone(u8, text, "1") orelse text.len;
    if (zeros > n) return null;
    // Bytes, least significant first.
    var bytes: [n]u8 = undefined;
    var len: usize = 0;
    for (text[zeros..]) |char| {
        var carry: u32 = @intCast(std.mem.indexOfScalar(u8, alphabet, char) orelse return null);
        for (bytes[0..len]) |*byte| {
            carry += @as(u32, byte.*) * 58;
            byte.* = @truncate(carry);
            carry >>= 8;
        }
        while (carry > 0) : (carry >>= 8) {
            if (zeros + len == n) return null;
            bytes[len] = @truncate(carry);
            len += 1;
        }
    }
    if (zeros + len != n) return null;
    var out: [n]u8 = undefined;
    @memset(out[0..zeros], 0);
    for (out[zeros..], 0..) |*byte, i| byte.* = bytes[len - 1 - i];
    return out;
}

const testing = std.testing;

test "encode and decode: known texts" {
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("", encode(&buffer, ""));
    try testing.expectEqualStrings("1", encode(&buffer, &.{0}));
    try testing.expectEqualStrings("2NEpo7TZRRrLZSi2U", encode(&buffer, "Hello World!"));
    try testing.expectEqualStrings("1112", encode(&buffer, &.{ 0, 0, 0, 1 }));
    // The System Program's ID.
    const system = "11111111111111111111111111111111";
    try testing.expectEqualStrings(system, encode(&buffer, &@as([32]u8, @splat(0))));
    try testing.expectEqual(@as([32]u8, @splat(0)), decode(32, system).?);
    try testing.expectEqualStrings("Hello World!", &decode(12, "2NEpo7TZRRrLZSi2U").?);
    try testing.expectEqual([4]u8{ 0, 0, 0, 1 }, decode(4, "1112").?);
}

test "decode: refuses other alphabets and lengths" {
    try testing.expectEqual(null, decode(12, "2NEpo7TZRR"));
    try testing.expectEqual(null, decode(12, "2NEpo7TZRRrLZSi2U1"));
    try testing.expectEqual(null, decode(12, "0NEpo7TZRRrLZSi2U"));
    try testing.expectEqual(null, decode(12, "lNEpo7TZRRrLZSi2U"));
    try testing.expectEqual(null, decode(2, "111"));
    try testing.expectEqual(null, decode(2, ""));
}

test "encode and decode: round trip at every length" {
    var buffer: [128]u8 = undefined;
    var bytes: [64]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 37 + 11);
    inline for (.{ 1, 2, 31, 32, 33, 64 }) |n| {
        bytes[0] = 0;
        try testing.expectEqual(bytes[0..n].*, decode(n, encode(&buffer, bytes[0..n])).?);
        bytes[0] = 0xff;
        try testing.expectEqual(bytes[0..n].*, decode(n, encode(&buffer, bytes[0..n])).?);
    }
}
