//! Unsigned integers below 2^512 as Lua values, for exact token math:
//! amounts take up to 256 bits, and their products twice that.
//!
//! A uint works with Lua's operators: + - * // % << >> == < <=. Either
//! operand may be a uint, a non-negative Lua integer, or a string of
//! digits: decimal, or "0x" and hex. A result that is negative or does
//! not fit raises an error. tostring gives the shortest lowercase 0x hex,
//! the form a uint Call argument takes. As in Lua, == between a uint and
//! a Lua integer is always false: compare with < and <=, or make both
//! uints.

const std = @import("std");
const extension = @import("extensions.zig");

const Lua = extension.Lua;
const Uint = u512;

const metatable = "stx.uint";

pub const functions = .{
    .new = new,
    .sqrt = sqrt,
};

pub const metatables = .{
    .@"stx.uint" = .{
        .__add = add,
        .__sub = sub,
        .__mul = mul,
        .__idiv = idiv,
        .__mod = mod,
        .__shl = shl,
        .__shr = shr,
        .__eq = eq,
        .__lt = lt,
        .__le = le,
        .__tostring = toString,
    },
};

/// new(value): `value` as a uint.
fn new(l: Lua) extension.Error!c_int {
    push(l, try read(l, 1));
    return 1;
}

/// sqrt(value): the floor of the square root of `value`, as a uint.
fn sqrt(l: Lua) extension.Error!c_int {
    push(l, std.math.sqrt(try read(l, 1)));
    return 1;
}

fn add(l: Lua) extension.Error!c_int {
    push(l, std.math.add(Uint, try read(l, 1), try read(l, 2)) catch return overflow(l));
    return 1;
}

fn sub(l: Lua) extension.Error!c_int {
    push(l, std.math.sub(Uint, try read(l, 1), try read(l, 2)) catch return extension.fail(l, "uint result is negative", .{}));
    return 1;
}

fn mul(l: Lua) extension.Error!c_int {
    push(l, std.math.mul(Uint, try read(l, 1), try read(l, 2)) catch return overflow(l));
    return 1;
}

fn idiv(l: Lua) extension.Error!c_int {
    const a = try read(l, 1);
    const b = try read(l, 2);
    if (b == 0) return extension.fail(l, "uint division by zero", .{});
    push(l, a / b);
    return 1;
}

fn mod(l: Lua) extension.Error!c_int {
    const a = try read(l, 1);
    const b = try read(l, 2);
    if (b == 0) return extension.fail(l, "uint division by zero", .{});
    push(l, a % b);
    return 1;
}

/// a << n, failing if a bit is shifted out.
fn shl(l: Lua) extension.Error!c_int {
    const a = try read(l, 1);
    const n = try read(l, 2);
    if (a == 0) {
        push(l, 0);
        return 1;
    }
    if (n >= @bitSizeOf(Uint)) return overflow(l);
    const shifted = a << @intCast(n);
    if (shifted >> @intCast(n) != a) return overflow(l);
    push(l, shifted);
    return 1;
}

fn shr(l: Lua) extension.Error!c_int {
    const a = try read(l, 1);
    const n = try read(l, 2);
    push(l, if (n >= @bitSizeOf(Uint)) 0 else a >> @intCast(n));
    return 1;
}

fn eq(l: Lua) extension.Error!c_int {
    l.pushBoolean(try read(l, 1) == try read(l, 2));
    return 1;
}

fn lt(l: Lua) extension.Error!c_int {
    l.pushBoolean(try read(l, 1) < try read(l, 2));
    return 1;
}

fn le(l: Lua) extension.Error!c_int {
    l.pushBoolean(try read(l, 1) <= try read(l, 2));
    return 1;
}

fn toString(l: Lua) extension.Error!c_int {
    var buffer: [2 + @bitSizeOf(Uint) / 4]u8 = undefined;
    l.pushString(std.fmt.bufPrint(&buffer, "0x{x}", .{try read(l, 1)}) catch unreachable);
    return 1;
}

fn overflow(l: Lua) extension.Error {
    return extension.fail(l, "uint does not fit in {d} bits", .{@bitSizeOf(Uint)});
}

/// Push `value` as a new uint.
fn push(l: Lua, value: Uint) void {
    const bytes = l.newUserdata(@sizeOf(Uint), 0);
    std.mem.writeInt(Uint, bytes[0..@sizeOf(Uint)], value, .little);
    _ = l.newMetatable(metatable);
    l.setMetatable(-2);
}

/// The value at `index`: a uint, a non-negative integer or a string of
/// digits.
fn read(l: Lua, index: c_int) extension.Error!Uint {
    if (l.testUserdata(index, metatable)) |raw| {
        const bytes: *const [@sizeOf(Uint)]u8 = @ptrCast(raw);
        return std.mem.readInt(Uint, bytes, .little);
    }
    if (l.isInteger(index)) {
        const value = l.toInteger(index).?;
        if (value < 0) return extension.fail(l, "a uint cannot be negative", .{});
        return @intCast(value);
    }
    if (l.typeOf(index) == .string) {
        return parse(l.stringAt(index).?) orelse
            extension.fail(l, "a uint string must be decimal digits, or 0x and hex digits, below 2^{d}", .{@bitSizeOf(Uint)});
    }
    return extension.fail(l, "a uint must be a uint, a non-negative integer or a string of digits", .{});
}

/// Decimal digits, or "0x" and hex digits; null if anything else or too
/// large.
fn parse(text: []const u8) ?Uint {
    const base: u8, const digits = if (std.mem.startsWith(u8, text, "0x")) .{ 16, text[2..] } else .{ 10, text };
    if (digits.len == 0) return null;
    var value: Uint = 0;
    for (digits) |char| {
        const digit = std.fmt.charToDigit(char, base) catch return null;
        value = std.math.mul(Uint, value, base) catch return null;
        value = std.math.add(Uint, value, digit) catch return null;
    }
    return value;
}

test "uint: operators, strings and limits" {
    var out: [256]u8 = undefined;
    const cases = [_][2][:0]const u8{
        .{ "return tostring(native.new(255))", "0xff" },
        .{ "return tostring(native.new('1000000000000000000') * 3)", "0x29a2241af62c0000" },
        .{ "return tostring(native.new('0xDEADbeef') // 0x1234 + 1)", "0xc3ba6" },
        .{ "return tostring((native.new(1) << 300) >> 299)", "0x2" },
        .{ "return tostring(native.new(17) % 5 - 1)", "0x1" },
        .{ "return tostring(native.sqrt(native.new(1) << 192))", "0x1000000000000000000000000" },
        .{ "return tostring(native.new(2) < 3 and 3 <= native.new(3) and native.new(4) == native.new('4'))", "true" },
        .{ "return tostring(native.new(4) == 4)", "false" },
        .{ "return tostring(native.new(1) << 511 >> 511)", "0x1" },
        .{ "return native.new(1) << 512", "error: test:1: uint does not fit in 512 bits" },
        .{ "return native.new(1) - 2", "error: test:1: uint result is negative" },
        .{ "return native.new(1) // 0", "error: test:1: uint division by zero" },
        .{ "return native.new(-1)", "error: test:1: a uint cannot be negative" },
        .{ "return native.new('0x')", "error: test:1: a uint string must be decimal digits, or 0x and hex digits, below 2^512" },
        .{ "return native.new('1_000')", "error: test:1: a uint string must be decimal digits, or 0x and hex digits, below 2^512" },
        .{ "return native.new('0x' .. ('f'):rep(129))", "error: test:1: a uint string must be decimal digits, or 0x and hex digits, below 2^512" },
        .{ "return native.new(1.5)", "error: test:1: a uint must be a uint, a non-negative integer or a string of digits" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], try extension.testRun(@This(), case[0], &out));
    }
}

test "uint: Uniswap V3's sqrtPriceX96 = floor(sqrt((amount1 << 192) // amount0))" {
    var out: [128]u8 = undefined;
    const cases = [_][2][:0]const u8{
        .{ "1, 1", "0x1000000000000000000000000" },
        .{ "2500000000, '1000000000000000000'", "0x346dc5d63886594af4f0d" },
        .{ "'1000000000000000000', 2500000000", "0x4e20000000000000000000000000" },
        .{ "'0xdeadbeef', '0x1234'", "0x37f60b79a3af2e5be722db517d6" },
        .{ "'0x' .. ('f'):rep(32), 1", "0xffffffffffffffffffffffffffffffff7fffffff" },
    };
    for (cases) |case| {
        var code: [256]u8 = undefined;
        const text = try std.fmt.bufPrintSentinel(&code, "local a1, a0 = {s} return tostring(native.sqrt((native.new(a1) << 192) // a0))", .{case[0]}, 0);
        try std.testing.expectEqualStrings(case[1], try extension.testRun(@This(), text, &out));
    }
}
