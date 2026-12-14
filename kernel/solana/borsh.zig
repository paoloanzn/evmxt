//! Borsh, the binary format most Solana programs read their instruction
//! arguments in: little-endian integers, one byte for a bool, a u32 length
//! before a string, bytes or a vec, a 0 or 1 byte before an option, and
//! nothing between the fields of a struct or the items of a fixed array.
//!
//! These write one value each; lua_borsh.zig walks a compiled Call with them.
//! https://borsh.io

const std = @import("std");

const Writer = std.Io.Writer;

/// Write `value` in `bits / 8` little-endian bytes. It must fit.
pub fn uint(w: *Writer, bits: u16, value: u128) Writer.Error!void {
    std.debug.assert(bits <= 128 and bits % 8 == 0 and (bits == 128 or value >> @intCast(bits) == 0));
    var le: [16]u8 = undefined;
    std.mem.writeInt(u128, &le, value, .little);
    try w.writeAll(le[0 .. bits / 8]);
}

/// Write `value` in two's complement, in `bits / 8` little-endian bytes. It
/// must fit.
pub fn int(w: *Writer, bits: u16, value: i128) Writer.Error!void {
    std.debug.assert(bits <= 128 and bits % 8 == 0);
    if (bits < 128) {
        const limit = @as(i128, 1) << @intCast(bits - 1);
        std.debug.assert(value >= -limit and value < limit);
    }
    var le: [16]u8 = undefined;
    std.mem.writeInt(i128, &le, value, .little);
    try w.writeAll(le[0 .. bits / 8]);
}

pub fn boolean(w: *Writer, value: bool) Writer.Error!void {
    try w.writeByte(@intFromBool(value));
}

/// The u32 length before a string, bytes or a vec.
pub fn length(w: *Writer, n: usize) error{ WriteFailed, TooLong }!void {
    const value = std.math.cast(u32, n) orelse return error.TooLong;
    try uint(w, 32, value);
}

/// A string or bytes: its length, then the bytes.
pub fn bytes(w: *Writer, data: []const u8) error{ WriteFailed, TooLong }!void {
    try length(w, data.len);
    try w.writeAll(data);
}

/// The tag before an option: 1 if a value follows, 0 if not.
pub fn option(w: *Writer, some: bool) Writer.Error!void {
    try w.writeByte(@intFromBool(some));
}

const testing = std.testing;

test "Borsh: scalars, lengths and tags" {
    var buffer: [64]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try uint(&w, 8, 0xab);
    try uint(&w, 32, 2);
    try uint(&w, 64, 5000);
    try int(&w, 16, -2);
    try boolean(&w, true);
    try bytes(&w, "hi");
    try option(&w, false);
    const expected = "\xab" ++ // u8
        "\x02\x00\x00\x00" ++ // u32
        "\x88\x13\x00\x00\x00\x00\x00\x00" ++ // u64
        "\xfe\xff" ++ // i16
        "\x01" ++ // bool
        "\x02\x00\x00\x00hi" ++ // bytes
        "\x00"; // option: none
    try testing.expectEqualSlices(u8, expected, w.buffered());
}

test "Borsh: 128-bit integers" {
    var buffer: [32]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try uint(&w, 128, std.math.maxInt(u128));
    try int(&w, 128, -1);
    try testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0xff))), w.buffered());
}
