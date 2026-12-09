//! Hex text in the forms Ethereum JSON-RPC uses. Encoding writes lowercase
//! digits after a "0x" prefix.

const std = @import("std");
const Scratch = @import("mem.zig").Scratch;

const digits = "0123456789abcdef";

/// "0x" plus two digits per byte.
pub fn Hex(comptime n: usize) type {
    return [2 + 2 * n]u8;
}

/// Stack only: `encode(20, &address)` returns a `[42]u8`.
pub fn encode(comptime n: usize, bytes: *const [n]u8) Hex(n) {
    var out: Hex(n) = undefined;
    _ = encodeInto(&out, bytes);
    return out;
}

/// Write the hex form of `bytes` to the start of `out`, which must have room
/// for 2 + 2 * bytes.len characters, and return that part of `out`.
pub fn encodeInto(out: []u8, bytes: []const u8) []u8 {
    std.debug.assert(out.len >= 2 + 2 * bytes.len);
    out[0] = '0';
    out[1] = 'x';
    for (bytes, 0..) |byte, i| {
        out[2 + 2 * i] = digits[byte >> 4];
        out[3 + 2 * i] = digits[byte & 15];
    }
    return out[0 .. 2 + 2 * bytes.len];
}

pub fn encodeAlloc(s: Scratch, bytes: []const u8) Scratch.Error![]u8 {
    return encodeInto(try s.alloc(u8, 2 + 2 * bytes.len), bytes);
}

/// Decode digits with an optional "0x" or "0X" prefix. An odd number of
/// digits reads as if it had a leading zero. Returns the decoded bytes at the
/// start of `out`, or null on a non-hex character or when `out` is too small.
pub fn decode(text: []const u8, out: []u8) ?[]u8 {
    const body = if (text.len >= 2 and text[0] == '0' and (text[1] | 0x20) == 'x') text[2..] else text;
    if ((body.len + 1) / 2 > out.len) return null;

    var i: usize = 0;
    var n: usize = 0;
    if (body.len % 2 == 1) {
        out[0] = digit(body[0]) orelse return null;
        i = 1;
        n = 1;
    }
    while (i < body.len) : (i += 2) {
        const high = digit_values[body[i]];
        const low = digit_values[body[i + 1]];
        // One branch per byte: `invalid` is the only value above 15.
        if (high | low > 15) return null;
        out[n] = high << 4 | low;
        n += 1;
    }
    return out[0..n];
}

/// The value of every byte as a hex digit, built at compile time.
const digit_values: [256]u8 = blk: {
    var table: [256]u8 = @splat(invalid);
    for ("0123456789", 0..) |char, value| table[char] = value;
    for ("abcdef", 10..) |char, value| table[char] = value;
    for ("ABCDEF", 10..) |char, value| table[char] = value;
    break :blk table;
};
const invalid = 0xff;

fn digit(char: u8) ?u8 {
    const value = digit_values[char];
    return if (value == invalid) null else value;
}

/// Exactly "0x" (lowercase x) followed by 2n digits, such as an address.
pub fn parseFixed(comptime n: usize, text: []const u8) ?[n]u8 {
    if (text.len != 2 + 2 * n or text[0] != '0' or text[1] != 'x') return null;
    var out: [n]u8 = undefined;
    _ = decode(text, &out) orelse return null;
    return out;
}

/// A JSON-RPC quantity that fits T: "0x" and 1 to 2 * @sizeOf(T) digits, with
/// no leading zero unless the value is "0x0".
pub fn parseQuantity(comptime T: type, text: []const u8) ?T {
    const max_digits = 2 * @sizeOf(T);
    if (text.len < 3 or text.len > 2 + max_digits) return null;
    if (text[0] != '0' or text[1] != 'x') return null;
    if (text.len > 3 and text[2] == '0') return null;
    var bytes: [@sizeOf(T)]u8 = undefined;
    const value = decode(text, &bytes) orelse return null;
    return readBig(T, value);
}

/// JSON-RPC data: "0x" (lowercase x) followed by an even number of digits.
pub fn isData(text: []const u8) bool {
    if (text.len < 2 or text[0] != '0' or text[1] != 'x' or text.len % 2 != 0) return false;
    for (text[2..]) |char| if (digit(char) == null) return false;
    return true;
}

/// Big-endian bytes, at most @sizeOf(T) of them, as an unsigned integer.
pub fn readBig(comptime T: type, bytes: []const u8) T {
    std.debug.assert(bytes.len <= @sizeOf(T));
    var value: T = 0;
    for (bytes) |byte| value = (value << 8) | byte;
    return value;
}

const testing = std.testing;

test "encode: lowercase with a 0x prefix" {
    const address: [20]u8 = .{ 0xAB, 0x01 } ++ @as([18]u8, @splat(0xff));
    try testing.expectEqualStrings("0xab01ffffffffffffffffffffffffffffffffffff", &encode(20, &address));
    var empty: [2]u8 = undefined;
    try testing.expectEqualStrings("0x", encodeInto(&empty, ""));
}

test "decode: both prefixes, no prefix and odd lengths" {
    var out: [4]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 0x12, 0x34 }, decode("0x1234", &out).?);
    try testing.expectEqualSlices(u8, &.{ 0xab, 0xcd }, decode("0XABcd", &out).?);
    try testing.expectEqualSlices(u8, &.{ 0x01, 0x23 }, decode("123", &out).?);
    try testing.expectEqualSlices(u8, &.{0x00}, decode("0", &out).?);
    try testing.expectEqualSlices(u8, &.{}, decode("0x", &out).?);
    try testing.expectEqual(null, decode("0x12g4", &out));
    try testing.expectEqual(null, decode("0x1\x002", &out));
    try testing.expectEqual(null, decode("0x0102030405", &out));
}

test "parseFixed: exact length and lowercase prefix" {
    try testing.expectEqualSlices(u8, &.{ 0xde, 0xad }, &parseFixed(2, "0xdead").?);
    try testing.expectEqual(null, parseFixed(2, "0Xdead"));
    try testing.expectEqual(null, parseFixed(2, "0xdea"));
    try testing.expectEqual(null, parseFixed(2, "0xdeadbe"));
}

test "parseQuantity: JSON-RPC quantity rules" {
    try testing.expectEqual(@as(?u64, 0), parseQuantity(u64, "0x0"));
    try testing.expectEqual(@as(?u64, 0x1a), parseQuantity(u64, "0x1a"));
    try testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseQuantity(u64, "0xffffffffffffffff"));
    try testing.expectEqual(null, parseQuantity(u64, "0x"));
    try testing.expectEqual(null, parseQuantity(u64, "0x01"));
    try testing.expectEqual(null, parseQuantity(u64, "0x1ffffffffffffffff"));
    try testing.expectEqual(null, parseQuantity(u64, "1a"));
    try testing.expectEqual(@as(?u256, 1 << 255), parseQuantity(u256, "0x8" ++ @as([63]u8, @splat('0'))));
}

test "isData: even-length hex only" {
    try testing.expect(isData("0x"));
    try testing.expect(isData("0x00ff"));
    try testing.expect(!isData("0x0"));
    try testing.expect(!isData("0X00"));
    try testing.expect(!isData("0x0g"));
}
