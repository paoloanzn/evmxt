//! MessagePack, as far as Hyperliquid actions use it: unsigned and signed
//! integers, strings, booleans, nil, arrays and maps with string keys.
//! Writers pick the shortest form, as the server does when it hashes an
//! action. `toJson` copies one encoded value to JSON, which is how an
//! action is sent.
//! https://github.com/msgpack/msgpack/blob/master/spec.md

const std = @import("std");

const Writer = std.Io.Writer;

pub fn uint(w: *Writer, n: u64) Writer.Error!void {
    if (n < 0x80) return w.writeByte(@intCast(n));
    if (n <= std.math.maxInt(u8)) return w.writeAll(&.{ 0xcc, @intCast(n) });
    if (n <= std.math.maxInt(u16)) return tagged(w, 0xcd, u16, @intCast(n));
    if (n <= std.math.maxInt(u32)) return tagged(w, 0xce, u32, @intCast(n));
    return uint64(w, n);
}

/// Always the 9-byte form, which `uint` also picks for every value of 2^32
/// and above: room a later `patchUint64` can fill.
pub fn uint64(w: *Writer, n: u64) Writer.Error!void {
    return tagged(w, 0xcf, u64, n);
}

/// Fill the 9-byte form `uint64` wrote at `bytes`.
pub fn patchUint64(bytes: *[9]u8, n: u64) void {
    std.debug.assert(bytes[0] == 0xcf);
    std.mem.writeInt(u64, bytes[1..9], n, .big);
}

pub fn int(w: *Writer, n: i64) Writer.Error!void {
    if (n >= 0) return uint(w, @intCast(n));
    if (n >= -32) return w.writeByte(@bitCast(@as(i8, @intCast(n))));
    if (n >= std.math.minInt(i8)) return w.writeAll(&.{ 0xd0, @bitCast(@as(i8, @intCast(n))) });
    if (n >= std.math.minInt(i16)) return tagged(w, 0xd1, i16, @intCast(n));
    if (n >= std.math.minInt(i32)) return tagged(w, 0xd2, i32, @intCast(n));
    return tagged(w, 0xd3, i64, n);
}

pub fn boolean(w: *Writer, value: bool) Writer.Error!void {
    return w.writeByte(if (value) 0xc3 else 0xc2);
}

pub fn string(w: *Writer, text: []const u8) error{ WriteFailed, TooLong }!void {
    try stringHeader(w, text.len);
    try w.writeAll(text);
}

pub fn stringHeader(w: *Writer, len: usize) error{ WriteFailed, TooLong }!void {
    if (len < 32) return w.writeByte(0xa0 | @as(u8, @intCast(len)));
    if (len <= std.math.maxInt(u8)) return w.writeAll(&.{ 0xd9, @intCast(len) });
    if (len <= std.math.maxInt(u16)) return tagged(w, 0xda, u16, @intCast(len));
    const len32 = std.math.cast(u32, len) orelse return error.TooLong;
    return tagged(w, 0xdb, u32, len32);
}

pub fn arrayHeader(w: *Writer, count: usize) error{ WriteFailed, TooLong }!void {
    return header(w, 0x90, 0xdc, count);
}

pub fn mapHeader(w: *Writer, count: usize) error{ WriteFailed, TooLong }!void {
    return header(w, 0x80, 0xde, count);
}

/// Arrays and maps: up to 15 entries in the tag, then 16 and 32 bits.
fn header(w: *Writer, fix: u8, tag16: u8, count: usize) error{ WriteFailed, TooLong }!void {
    if (count < 16) return w.writeByte(fix | @as(u8, @intCast(count)));
    if (count <= std.math.maxInt(u16)) return tagged(w, tag16, u16, @intCast(count));
    const count32 = std.math.cast(u32, count) orelse return error.TooLong;
    return tagged(w, tag16 + 1, u32, count32);
}

fn tagged(w: *Writer, tag: u8, comptime T: type, n: T) Writer.Error!void {
    try w.writeByte(tag);
    try w.writeInt(T, n, .big);
}

pub const JsonError = error{ WriteFailed, Invalid };

/// The deepest nesting `toJson` copies.
pub const max_depth = 64;

/// Write the value at the start of `bytes` as JSON and return the bytes
/// after it. Map keys must be strings. Types actions never use, such as
/// floats and binary, are Invalid.
pub fn toJson(w: *Writer, bytes: []const u8) JsonError![]const u8 {
    var r: Reader = .{ .bytes = bytes };
    try r.json(w, 1);
    return bytes[r.at..];
}

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(r: *Reader, n: usize) JsonError![]const u8 {
        if (r.bytes.len - r.at < n) return error.Invalid;
        defer r.at += n;
        return r.bytes[r.at..][0..n];
    }

    fn read(r: *Reader, comptime T: type) JsonError!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }

    fn json(r: *Reader, w: *Writer, depth: usize) JsonError!void {
        if (depth > max_depth) return error.Invalid;
        const tag = (try r.take(1))[0];
        switch (tag) {
            0x00...0x7f => try w.print("{d}", .{tag}),
            0xe0...0xff => try w.print("{d}", .{@as(i8, @bitCast(tag))}),
            0xcc => try w.print("{d}", .{try r.read(u8)}),
            0xcd => try w.print("{d}", .{try r.read(u16)}),
            0xce => try w.print("{d}", .{try r.read(u32)}),
            0xcf => try w.print("{d}", .{try r.read(u64)}),
            0xd0 => try w.print("{d}", .{try r.read(i8)}),
            0xd1 => try w.print("{d}", .{try r.read(i16)}),
            0xd2 => try w.print("{d}", .{try r.read(i32)}),
            0xd3 => try w.print("{d}", .{try r.read(i64)}),
            0xc0 => try w.writeAll("null"),
            0xc2 => try w.writeAll("false"),
            0xc3 => try w.writeAll("true"),
            0xa0...0xbf, 0xd9, 0xda, 0xdb => try r.string(w, tag),
            0x90...0x9f => try r.array(w, tag & 0x0f, depth),
            0xdc => try r.array(w, try r.read(u16), depth),
            0xdd => try r.array(w, try r.read(u32), depth),
            0x80...0x8f => try r.map(w, tag & 0x0f, depth),
            0xde => try r.map(w, try r.read(u16), depth),
            0xdf => try r.map(w, try r.read(u32), depth),
            else => return error.Invalid,
        }
    }

    fn string(r: *Reader, w: *Writer, tag: u8) JsonError!void {
        const len: usize = switch (tag) {
            0xd9 => try r.read(u8),
            0xda => try r.read(u16),
            0xdb => try r.read(u32),
            else => tag & 0x1f,
        };
        const text = try r.take(len);
        if (!std.unicode.utf8ValidateSlice(text)) return error.Invalid;
        try std.json.Stringify.encodeJsonString(text, .{}, w);
    }

    fn array(r: *Reader, w: *Writer, count: usize, depth: usize) JsonError!void {
        try w.writeByte('[');
        for (0..count) |i| {
            if (i != 0) try w.writeByte(',');
            try r.json(w, depth + 1);
        }
        try w.writeByte(']');
    }

    fn map(r: *Reader, w: *Writer, count: usize, depth: usize) JsonError!void {
        try w.writeByte('{');
        for (0..count) |i| {
            if (i != 0) try w.writeByte(',');
            const tag = (try r.take(1))[0];
            if (!(tag >= 0xa0 and tag <= 0xbf) and tag != 0xd9 and tag != 0xda and tag != 0xdb) return error.Invalid;
            try r.string(w, tag);
            try w.writeByte(':');
            try r.json(w, depth + 1);
        }
        try w.writeByte('}');
    }
};

const testing = std.testing;

fn expectBytes(expected: []const u8, comptime write: anytype, args: anytype) !void {
    var buffer: [80000]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try @call(.auto, write, .{&w} ++ args);
    try testing.expectEqualSlices(u8, expected, w.buffered());
}

// Expected bytes follow the spec's examples and Python's msgpack.packb.
test "msgpack: integers take the shortest form" {
    try expectBytes("\x00", uint, .{0});
    try expectBytes("\x7f", uint, .{127});
    try expectBytes("\xcc\x80", uint, .{128});
    try expectBytes("\xcd\x01\x00", uint, .{256});
    try expectBytes("\xce\x00\x01\x00\x00", uint, .{65536});
    try expectBytes("\xcf\x00\x00\x00\x01\x00\x00\x00\x00", uint, .{1 << 32});
    try expectBytes("\xcf\x00\x00\x00\x00\x00\x00\x00\x05", uint64, .{5});
    try expectBytes("\x05", int, .{5});
    try expectBytes("\xff", int, .{-1});
    try expectBytes("\xe0", int, .{-32});
    try expectBytes("\xd0\xdf", int, .{-33});
    try expectBytes("\xd1\xff\x7f", int, .{-129});
    try expectBytes("\xd2\xff\xff\x7f\xff", int, .{-32769});
    try expectBytes("\xd3\xff\xff\xff\xff\x7f\xff\xff\xff", int, .{-2147483649});
}

test "msgpack: strings, arrays and maps" {
    try expectBytes("\xa4type", string, .{"type"});
    const a32: [32]u8 = @splat('a');
    const a256: [256]u8 = @splat('a');
    try expectBytes("\xd9\x20" ++ a32, string, .{&a32});
    try expectBytes("\xda\x01\x00" ++ a256, string, .{&a256});
    try expectBytes("\x93", arrayHeader, .{3});
    try expectBytes("\xdc\x00\x10", arrayHeader, .{16});
    try expectBytes("\xdd\x00\x01\x00\x00", arrayHeader, .{65536});
    try expectBytes("\x82", mapHeader, .{2});
    try expectBytes("\xde\x00\x10", mapHeader, .{16});
}

test "msgpack: toJson copies a value and returns what follows" {
    // {"type":"order","orders":[{"a":4,"b":true,"r":false}],"x":null,"n":-5} then 0x01.
    const bytes = "\x84\xa4type\xa5order\xa6orders\x91\x83\xa1a\x04\xa1b\xc3\xa1r\xc2\xa1x\xc0\xa1n\xfb" ++
        "\x01";
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const rest = try toJson(&w, bytes);
    try testing.expectEqualStrings("{\"type\":\"order\",\"orders\":[{\"a\":4,\"b\":true,\"r\":false}],\"x\":null,\"n\":-5}", w.buffered());
    try testing.expectEqualStrings("\x01", rest);
}

test "msgpack: toJson writes every integer form and escapes strings" {
    const bytes = "\x9a\xcc\xff\xcd\xff\xff\xce\xff\xff\xff\xff\xcf\xff\xff\xff\xff\xff\xff\xff\xff" ++
        "\xd0\x80\xd1\x80\x00\xd2\x80\x00\x00\x00\xd3\x80\x00\x00\x00\x00\x00\x00\x00" ++
        "\xa3a\"\n\xd9\x02\xc3\xa9";
    var buffer: [256]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    _ = try toJson(&w, bytes);
    try testing.expectEqualStrings("[255,65535,4294967295,18446744073709551615,-128,-32768,-2147483648,-9223372036854775808,\"a\\\"\\n\",\"\xc3\xa9\"]", w.buffered());
}

test "msgpack: toJson refuses what actions never hold" {
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{
        "\xcb\x00\x00\x00\x00\x00\x00\x00\x00", // float 64
        "\xc4\x01\x00", // bin 8
        "\x81\x01\x02", // integer map key
        "\xa3ab", // truncated string
        "\x92\x01", // truncated array
        "\xa1\xff", // not UTF-8
        "",
    }) |bytes| {
        var w: Writer = .fixed(&buffer);
        try testing.expectError(error.Invalid, toJson(&w, bytes));
    }
    const deep: [max_depth + 1]u8 = @splat(0x91);
    var w: Writer = .fixed(&buffer);
    try testing.expectError(error.Invalid, toJson(&w, &deep ++ "\x00"));
}

test "msgpack: patchUint64 fills the 9-byte form" {
    var buffer: [9]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try uint64(&w, 0);
    patchUint64(&buffer, 1700000000000);
    try testing.expectEqualSlices(u8, "\xcf\x00\x00\x01\x8b\xcf\xe5\x68\x00", &buffer);
}
