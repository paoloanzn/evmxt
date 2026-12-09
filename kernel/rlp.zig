//! Recursive Length Prefix, the byte format of Ethereum transactions.
//!
//! Like abi.zig, encoding sizes the whole tree first and then writes it in
//! place, so it never allocates; `encodeAlloc` takes the output from scratch.

const std = @import("std");
const Scratch = @import("mem.zig").Scratch;

/// The root is at depth 0; at most 64 lists may enclose an item.
pub const max_depth = 64;

/// One RLP item. Byte strings and lists borrow their contents, which must
/// stay alive until encoding finishes.
pub const Item = union(enum) {
    /// A byte string as given, leading zeros included.
    bytes: []const u8,
    /// An unsigned integer as its minimal big-endian bytes; zero is the empty
    /// string.
    uint: u256,
    list: []const Item,
};

pub const Error = error{
    /// The encoding would not fit in usize.
    Overflow,
    /// Lists nest deeper than `max_depth`.
    TooDeep,
};

pub fn encodedSize(item: *const Item) Error!usize {
    return sizeOf(item, 0);
}

/// Stack only: write the encoding to the start of `out`.
pub fn encode(item: *const Item, out: []u8) (Error || error{NoSpace})![]u8 {
    const size = try encodedSize(item);
    if (out.len < size) return error.NoSpace;
    return out[0..write(item, out, 0)];
}

pub fn encodeAlloc(s: Scratch, item: *const Item) (Error || Scratch.Error)![]u8 {
    const out = try s.alloc(u8, try encodedSize(item));
    _ = write(item, out, 0);
    return out;
}

/// The minimal big-endian bytes of an integer, kept on the stack.
const UintBytes = struct {
    buffer: [32]u8,
    len: usize,

    fn of(n: u256) UintBytes {
        var self: UintBytes = .{ .buffer = undefined, .len = (256 - @as(usize, @clz(n)) + 7) / 8 };
        std.mem.writeInt(u256, &self.buffer, n, .big);
        return self;
    }

    fn slice(self: *const UintBytes) []const u8 {
        return self.buffer[32 - self.len ..];
    }
};

fn sizeOf(item: *const Item, depth: usize) Error!usize {
    if (depth > max_depth) return error.TooDeep;
    switch (item.*) {
        .bytes => |data| return stringSize(data),
        .uint => |n| return stringSize(UintBytes.of(n).slice()),
        .list => |items| {
            const len = try payloadSize(items, depth);
            return add(prefixSize(len), len);
        },
    }
}

fn payloadSize(items: []const Item, depth: usize) Error!usize {
    var len: usize = 0;
    for (items) |*child| len = try add(len, try sizeOf(child, depth + 1));
    return len;
}

/// A single byte below 0x80 is its own encoding.
fn stringSize(data: []const u8) Error!usize {
    if (data.len == 1 and data[0] < 0x80) return 1;
    return add(prefixSize(data.len), data.len);
}

fn prefixSize(len: usize) usize {
    return if (len <= 55) 1 else 1 + byteLen(len);
}

fn byteLen(n: usize) usize {
    return (@bitSizeOf(usize) - @as(usize, @clz(n)) + 7) / 8;
}

fn add(a: usize, b: usize) Error!usize {
    return std.math.add(usize, a, b) catch error.Overflow;
}

/// Write `item` to the start of `out` and return its size. The tree was
/// sized first, so the sizes read again here cannot fail.
fn write(item: *const Item, out: []u8, depth: usize) usize {
    switch (item.*) {
        .bytes => |data| return writeString(data, out),
        .uint => |n| return writeString(UintBytes.of(n).slice(), out),
        .list => |items| {
            var at = writePrefix(out, payloadSize(items, depth) catch unreachable, 0xc0);
            for (items) |*child| at += write(child, out[at..], depth + 1);
            return at;
        },
    }
}

fn writeString(data: []const u8, out: []u8) usize {
    if (data.len == 1 and data[0] < 0x80) {
        out[0] = data[0];
        return 1;
    }
    const at = writePrefix(out, data.len, 0x80);
    @memcpy(out[at..][0..data.len], data);
    return at + data.len;
}

/// Lengths up to 55 fit in the prefix byte; longer ones follow it as
/// big-endian bytes.
fn writePrefix(out: []u8, len: usize, base: u8) usize {
    if (len <= 55) {
        out[0] = base + @as(u8, @intCast(len));
        return 1;
    }
    const n = byteLen(len);
    var bytes: [@sizeOf(usize)]u8 = undefined;
    std.mem.writeInt(usize, &bytes, len, .big);
    out[0] = base + 55 + @as(u8, @intCast(n));
    @memcpy(out[1..][0..n], bytes[bytes.len - n ..]);
    return 1 + n;
}

fn expectEncoding(expected_hex: []const u8, item: Item) !void {
    var expected: [128]u8 = undefined;
    var out: [128]u8 = undefined;
    const want = try std.fmt.hexToBytes(&expected, expected_hex);
    try std.testing.expectEqualSlices(u8, want, try encode(&item, &out));
}

test "Item: size" {
    // A signed transaction is a list of Items, built on the stack.
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(48, @sizeOf(Item));
}

test "encode: examples from the RLP specification" {
    try expectEncoding("83646f67", .{ .bytes = "dog" });
    try expectEncoding("c88363617483646f67", .{ .list = &.{ .{ .bytes = "cat" }, .{ .bytes = "dog" } } });
    try expectEncoding("80", .{ .bytes = "" });
    try expectEncoding("c0", .{ .list = &.{} });
    try expectEncoding("80", .{ .uint = 0 });
    try expectEncoding("00", .{ .bytes = &.{0} });
    try expectEncoding("0f", .{ .uint = 15 });
    try expectEncoding("820400", .{ .uint = 1024 });
    try expectEncoding("8180", .{ .uint = 0x80 });
    // The set theoretical representation of three: [ [], [[]], [ [], [[]] ] ]
    try expectEncoding("c7c0c1c0c3c0c1c0", .{ .list = &.{
        .{ .list = &.{} },
        .{ .list = &.{.{ .list = &.{} }} },
        .{ .list = &.{ .{ .list = &.{} }, .{ .list = &.{.{ .list = &.{} }} } } },
    } });
    const lorem = "Lorem ipsum dolor sit amet, consectetur adipisicing elit";
    var long: [58]u8 = undefined;
    long[0..2].* = .{ 0xb8, 0x38 };
    @memcpy(long[2..], lorem);
    var out: [64]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &long, try encode(&.{ .bytes = lorem }, &out));
    var top_byte: [33]u8 = @splat(0);
    top_byte[0..2].* = .{ 0xa0, 0xff };
    try std.testing.expectEqualSlices(u8, &top_byte, try encode(&.{ .uint = 0xff << 248 }, &out));
}

test "encode: deep nesting and a short output" {
    var nested: [max_depth + 2]Item = undefined;
    nested[0] = .{ .uint = 1 };
    for (nested[1..], 0..) |*item, i| item.* = .{ .list = nested[i .. i + 1] };
    var out: [256]u8 = undefined;
    try std.testing.expectError(error.TooDeep, encode(&nested[max_depth + 1], &out));
    _ = try encode(&nested[max_depth], &out);
    try std.testing.expectError(error.NoSpace, encode(&.{ .bytes = "dog" }, out[0..3]));
}
