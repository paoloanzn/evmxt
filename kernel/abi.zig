//! Solidity ABI encoding of call arguments.
//!
//! Encoding takes two passes over a tree of `Value`s: the first checks the tree
//! and finds the exact size, the second writes heads and tails straight into
//! the output. Neither pass allocates; `encodeAlloc` takes the one output
//! buffer from scratch.

const std = @import("std");
const eth = @import("eth.zig");
const Scratch = @import("mem.zig").Scratch;

/// Bounds the recursion when values come from untrusted input. The root
/// arguments are at depth 1.
pub const max_depth = 64;

/// One ABI value. Byte strings and containers borrow their contents, which
/// must stay alive until encoding finishes.
pub const Value = union(enum) {
    /// Every static scalar (uintN, intN, bool, address, bytesN), already in
    /// its 32-byte ABI form.
    word: [32]u8,
    /// bytes and string: a length word, then the data padded to whole words.
    bytes: []const u8,
    /// T[]: a length word, then the items laid out like a tuple.
    array: []const Value,
    /// T[k]: the items laid out like a tuple.
    fixed_array: FixedArray,
    tuple: []const Value,

    pub const FixedArray = struct {
        items: []const Value,
        /// Only read when `items` is empty: T[0] is dynamic when T is, and
        /// with no items there is nothing else to tell.
        dynamic_element: bool = false,
    };

    pub fn uint(n: u256) Value {
        var word: [32]u8 = undefined;
        std.mem.writeInt(u256, &word, n, .big);
        return .{ .word = word };
    }

    /// Two's complement, sign-extended to the whole word.
    pub fn int(n: i256) Value {
        var word: [32]u8 = undefined;
        std.mem.writeInt(i256, &word, n, .big);
        return .{ .word = word };
    }

    pub fn boolean(b: bool) Value {
        return .uint(@intFromBool(b));
    }

    pub fn address(a: eth.Address) Value {
        return .uintBytes(&a);
    }

    /// An unsigned integer from up to 32 big-endian bytes, right-aligned.
    pub fn uintBytes(big_endian: []const u8) Value {
        std.debug.assert(big_endian.len <= 32);
        var word: [32]u8 = @splat(0);
        @memcpy(word[32 - big_endian.len ..], big_endian);
        return .{ .word = word };
    }

    /// bytesN, 1 to 32 bytes, left-aligned.
    pub fn fixedBytes(data: []const u8) Value {
        std.debug.assert(data.len >= 1 and data.len <= 32);
        var word: [32]u8 = @splat(0);
        @memcpy(word[0..data.len], data);
        return .{ .word = word };
    }
};

pub const Error = error{
    /// The items of one array disagree on whether their type is dynamic.
    MixedArray,
    /// The encoding would not fit in usize.
    Overflow,
    /// Values nest deeper than `max_depth`.
    TooDeep,
};

/// The size of the calldata: the optional selector, then the arguments
/// encoded as one tuple.
pub fn encodedSize(selector: ?eth.Selector, args: []const Value) Error!usize {
    const layout = try sequenceLayout(args, 0, .tuple);
    return add(layout.size, if (selector == null) 0 else 4);
}

/// Stack only: write the calldata to the start of `out`.
pub fn encode(selector: ?eth.Selector, args: []const Value, out: []u8) (Error || error{NoSpace})![]u8 {
    const size = try encodedSize(selector, args);
    if (out.len < size) return error.NoSpace;
    writeRoot(selector, args, out[0..size]);
    return out[0..size];
}

pub fn encodeAlloc(s: Scratch, selector: ?eth.Selector, args: []const Value) (Error || Scratch.Error)![]u8 {
    const out = try s.alloc(u8, try encodedSize(selector, args));
    writeRoot(selector, args, out);
    return out;
}

const Layout = struct {
    size: usize,
    dynamic: bool,
};

const Sequence = enum { tuple, array };

fn layoutOf(value: *const Value, depth: usize) Error!Layout {
    if (depth > max_depth) return error.TooDeep;
    switch (value.*) {
        .word => return .{ .size = 32, .dynamic = false },
        .bytes => |data| {
            const padded = try add(data.len, 31) & ~@as(usize, 31);
            return .{ .size = try add(32, padded), .dynamic = true };
        },
        .array => |items| {
            const layout = try sequenceLayout(items, depth, .array);
            return .{ .size = try add(32, layout.size), .dynamic = true };
        },
        .fixed_array => |fixed| {
            const layout = try sequenceLayout(fixed.items, depth, .array);
            const dynamic = if (fixed.items.len == 0) fixed.dynamic_element else layout.dynamic;
            return .{ .size = layout.size, .dynamic = dynamic };
        },
        .tuple => |items| return sequenceLayout(items, depth, .tuple),
    }
}

/// Static items sit in the head; a dynamic item puts an offset word in the
/// head and its encoding in the tail.
fn sequenceLayout(items: []const Value, depth: usize, kind: Sequence) Error!Layout {
    var head: usize = 0;
    var tail: usize = 0;
    var dynamic = false;
    for (items, 0..) |*item, i| {
        const child = try layoutOf(item, depth + 1);
        if (kind == .array and i > 0 and child.dynamic != dynamic) return error.MixedArray;
        dynamic = dynamic or child.dynamic;
        if (child.dynamic) {
            head = try add(head, 32);
            tail = try add(tail, child.size);
        } else {
            head = try add(head, child.size);
        }
    }
    return .{ .size = try add(head, tail), .dynamic = dynamic };
}

fn add(a: usize, b: usize) Error!usize {
    return std.math.add(usize, a, b) catch error.Overflow;
}

/// `out` has exactly the encoded size. Zeroing it first supplies every
/// integer's high bytes and every byte string's padding.
fn writeRoot(selector: ?eth.Selector, args: []const Value, out: []u8) void {
    @memset(out, 0);
    var body = out;
    if (selector) |s| {
        out[0..4].* = s;
        body = out[4..];
    }
    // Argument offsets count from after the selector.
    writeSequence(args, body, 0);
}

/// Offsets count from the start of the sequence. The tree was checked while
/// sizing it, so the layouts read again here cannot fail.
fn writeSequence(items: []const Value, out: []u8, depth: usize) void {
    var tail: usize = 0;
    for (items) |*item| {
        const child = layoutOf(item, depth + 1) catch unreachable;
        tail += if (child.dynamic) 32 else child.size;
    }

    var head: usize = 0;
    for (items) |*item| {
        const child = layoutOf(item, depth + 1) catch unreachable;
        if (child.dynamic) {
            writeSize(out[head..][0..32], tail);
            writeValue(item, out[tail..][0..child.size], depth + 1);
            head += 32;
            tail += child.size;
        } else {
            writeValue(item, out[head..][0..child.size], depth + 1);
            head += child.size;
        }
    }
}

fn writeValue(value: *const Value, out: []u8, depth: usize) void {
    switch (value.*) {
        .word => |word| out[0..32].* = word,
        .bytes => |data| {
            writeSize(out[0..32], data.len);
            @memcpy(out[32..][0..data.len], data);
        },
        // Item offsets count from after the length word.
        .array => |items| {
            writeSize(out[0..32], items.len);
            writeSequence(items, out[32..], depth);
        },
        .fixed_array => |fixed| writeSequence(fixed.items, out, depth),
        .tuple => |items| writeSequence(items, out, depth),
    }
}

fn writeSize(out: *[32]u8, n: usize) void {
    std.mem.writeInt(u256, out, n, .big);
}

fn expectEncoding(expected_hex: []const u8, selector: ?eth.Selector, args: []const Value) !void {
    var expected: [1024]u8 = undefined;
    var out: [1024]u8 = undefined;
    const want = try std.fmt.hexToBytes(&expected, expected_hex);
    try std.testing.expectEqualSlices(u8, want, try encode(selector, args, &out));
}

test "Value: size" {
    // Calls hold one Value per argument and array item, in scratch memory.
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(40, @sizeOf(Value));
}

test "encode: examples from the Solidity ABI specification" {
    // sam(bytes,bool,uint256[]) with ("dave", true, [1, 2, 3])
    try expectEncoding("a5643bf2" ++
        "0000000000000000000000000000000000000000000000000000000000000060" ++
        "0000000000000000000000000000000000000000000000000000000000000001" ++
        "00000000000000000000000000000000000000000000000000000000000000a0" ++
        "0000000000000000000000000000000000000000000000000000000000000004" ++
        "6461766500000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000003" ++
        "0000000000000000000000000000000000000000000000000000000000000001" ++
        "0000000000000000000000000000000000000000000000000000000000000002" ++
        "0000000000000000000000000000000000000000000000000000000000000003", .{ 0xa5, 0x64, 0x3b, 0xf2 }, &.{
        .{ .bytes = "dave" },
        .boolean(true),
        .{ .array = &.{ .uint(1), .uint(2), .uint(3) } },
    });

    // f(uint256,uint32[],bytes10,bytes) with (0x123, [0x456, 0x789], "1234567890", "Hello, world!")
    try expectEncoding("8be65246" ++
        "0000000000000000000000000000000000000000000000000000000000000123" ++
        "0000000000000000000000000000000000000000000000000000000000000080" ++
        "3132333435363738393000000000000000000000000000000000000000000000" ++
        "00000000000000000000000000000000000000000000000000000000000000e0" ++
        "0000000000000000000000000000000000000000000000000000000000000002" ++
        "0000000000000000000000000000000000000000000000000000000000000456" ++
        "0000000000000000000000000000000000000000000000000000000000000789" ++
        "000000000000000000000000000000000000000000000000000000000000000d" ++
        "48656c6c6f2c20776f726c642100000000000000000000000000000000000000", .{ 0x8b, 0xe6, 0x52, 0x46 }, &.{
        .uint(0x123),
        .{ .array = &.{ .uint(0x456), .uint(0x789) } },
        .fixedBytes("1234567890"),
        .{ .bytes = "Hello, world!" },
    });

    // g(uint256[][],string[]) with ([[1, 2], [3]], ["one", "two", "three"])
    try expectEncoding("2289b18c" ++
        "0000000000000000000000000000000000000000000000000000000000000040" ++
        "0000000000000000000000000000000000000000000000000000000000000140" ++
        "0000000000000000000000000000000000000000000000000000000000000002" ++
        "0000000000000000000000000000000000000000000000000000000000000040" ++
        "00000000000000000000000000000000000000000000000000000000000000a0" ++
        "0000000000000000000000000000000000000000000000000000000000000002" ++
        "0000000000000000000000000000000000000000000000000000000000000001" ++
        "0000000000000000000000000000000000000000000000000000000000000002" ++
        "0000000000000000000000000000000000000000000000000000000000000001" ++
        "0000000000000000000000000000000000000000000000000000000000000003" ++
        "0000000000000000000000000000000000000000000000000000000000000003" ++
        "0000000000000000000000000000000000000000000000000000000000000060" ++
        "00000000000000000000000000000000000000000000000000000000000000a0" ++
        "00000000000000000000000000000000000000000000000000000000000000e0" ++
        "0000000000000000000000000000000000000000000000000000000000000003" ++
        "6f6e650000000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000003" ++
        "74776f0000000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000005" ++
        "7468726565000000000000000000000000000000000000000000000000000000", .{ 0x22, 0x89, 0xb1, 0x8c }, &.{
        .{ .array = &.{ .{ .array = &.{ .uint(1), .uint(2) } }, .{ .array = &.{.uint(3)} } } },
        .{ .array = &.{ .{ .bytes = "one" }, .{ .bytes = "two" }, .{ .bytes = "three" } } },
    });
}

test "encode: scalar alignment and an empty T[0]" {
    try expectEncoding("ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff80" ++
        "000000000000000000000000000000000000000000000000000000000000dead" ++
        "ab00000000000000000000000000000000000000000000000000000000000000", null, &.{
        .int(-128),
        .uintBytes(&.{ 0xde, 0xad }),
        .fixedBytes(&.{0xab}),
    });
    // (string[0], uint8): the empty string[0] is dynamic, so it takes an offset.
    try expectEncoding("0000000000000000000000000000000000000000000000000000000000000040" ++
        "0000000000000000000000000000000000000000000000000000000000000007", null, &.{
        .{ .fixed_array = .{ .items = &.{}, .dynamic_element = true } },
        .uint(7),
    });
    try expectEncoding("", null, &.{});
}

test "encode: mixed arrays, deep nesting and a short output" {
    var out: [64]u8 = undefined;
    const mixed: []const Value = &.{.{ .array = &.{ .uint(1), .{ .bytes = "x" } } }};
    try std.testing.expectError(error.MixedArray, encode(null, mixed, &out));

    var nested: [max_depth + 1]Value = undefined;
    nested[0] = .uint(1);
    for (nested[1..], 0..) |*value, i| value.* = .{ .tuple = nested[i .. i + 1] };
    try std.testing.expectError(error.TooDeep, encode(null, nested[max_depth .. max_depth + 1], &out));
    _ = try encode(null, nested[max_depth - 1 .. max_depth], &out);

    try std.testing.expectError(error.NoSpace, encode(null, &.{ .uint(1), .uint(2), .uint(3) }, &out));
}
