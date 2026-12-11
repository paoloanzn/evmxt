//! Reads a compiled Call (see lua-lib/evm/call.lua) and its argument values from
//! Lua into an `abi.Value` tree, then encodes it as calldata. `Call` is the
//! input of the operations that take one.
//!
//! Table entries are read raw, so no Lua code runs while this works, and Lua
//! strings are borrowed rather than copied: the Call must stay on the stack
//! until encoding finishes. Signed integers must be Lua integers; unsigned ones
//! may also be "0x" hex strings of up to 32 bytes. bytesN, bytes and string
//! arguments use the bytes of a Lua string as they are, without hex decoding.

const std = @import("std");
const abi = @import("abi.zig");
const codec = @import("../lua/codec.zig");
const eth = @import("eth.zig");
const hex = @import("../hex.zig");
const lua = @import("../lua/main.zig");
const ErrorMessage = @import("../ErrorMessage.zig");

const Lua = lua.Lua;
const Integer = lua.Integer;
const Scratch = @import("../Scratch.zig");
const Value = abi.Value;

/// Type tags shared with lua-lib/evm/compiler.lua.
const Kind = enum(Integer) {
    address = 1,
    bool = 2,
    uint = 3,
    int = 4,
    fixed_bytes = 5,
    bytes = 6,
    string = 7,
    array = 8,
    fixed_array = 9,
    tuple = 10,
    _,
};

pub const Error = ErrorMessage.Error || Scratch.Error;

/// A contract call: the Op's destination, `Op.to`, and its compiled Call,
/// `Op.data`, encoded as calldata in scratch.
pub const Call = struct {
    to: eth.Address,
    calldata: []const u8,

    pub const lua_class: codec.Class = .{ .module = "lua-lib.evm.call", .name = "Call" };

    /// It reads its destination from Op.to.
    pub const takes_destination = true;

    pub fn fromLua(co: Lua, op: c_int, data: c_int, s: Scratch, message: *ErrorMessage) Error!Call {
        if (!co.checkStack(1)) return message.fail("invalid call operation stack", .{});
        _ = co.rawGetField(op, "to");
        const to = hex.parseFixed(20, co.stringAt(-1) orelse "") orelse
            return message.fail("call requires Op.to: 0x followed by 40 hex digits", .{});
        co.pop(1);
        return .{ .to = to, .calldata = try encodeCall(co, data, s, message) };
    }
};

/// Encode the Call at `call_index` into scratch, leaving the Lua stack as it
/// was. The value tree and the calldata both live in scratch.
pub fn encodeCall(vm: Lua, call_index: c_int, s: Scratch, message: *ErrorMessage) Error![]u8 {
    var reader: Reader = .{ .vm = vm, .scratch = s, .message = message };
    return reader.call(vm.absIndex(call_index));
}

const Reader = struct {
    vm: Lua,
    scratch: Scratch,
    message: *ErrorMessage,
    /// Where the value being read sits, such as "argument #2.tuple[1][3]".
    path: [2048]u8 = undefined,
    path_len: usize = 0,

    /// Fail with the message prefixed by the current path, if any.
    fn fail(r: *Reader, comptime format: []const u8, args: anytype) ErrorMessage.Error {
        if (r.path_len == 0) return r.message.fail(format, args);
        return r.message.fail("{s}: " ++ format, .{r.path[0..r.path_len]} ++ args);
    }

    fn pushPath(r: *Reader, comptime format: []const u8, args: anytype) ErrorMessage.Error!void {
        const added = std.fmt.bufPrint(r.path[r.path_len..], format, args) catch
            return r.fail("argument path is too long", .{});
        r.path_len += added.len;
    }

    fn call(r: *Reader, call_index: c_int) Error![]u8 {
        const vm = r.vm;
        const top = vm.getTop();
        defer vm.setTop(top);

        if (!vm.checkStack(8)) return r.fail("cannot grow Lua stack", .{});
        if (!vm.isTable(call_index)) return r.fail("expected a Call table", .{});

        // These stay on the stack until the calldata is written.
        _ = vm.rawGetField(call_index, "selector");
        const selector = vm.stringAt(-1) orelse "";
        if (selector.len != 4) return r.fail("Call.selector must contain exactly 4 raw bytes", .{});
        _ = vm.rawGetField(call_index, "params");
        const params = vm.getTop();
        _ = vm.rawGetField(call_index, "values");
        const values = vm.getTop();

        const count = try r.denseCount(params);
        if (try r.denseCount(values) != count) return r.fail("Call.params and Call.values counts differ", .{});

        const args = try r.scratch.alloc(Value, count);
        for (args, 1..) |*arg, i| {
            r.path_len = 0;
            try r.pushPath("argument #{d}", .{i});
            _ = vm.rawGetIndex(params, @intCast(i));
            _ = vm.rawGetIndex(values, @intCast(i));
            arg.* = try r.value(-2, -1, 1);
            vm.pop(2);
        }
        r.path_len = 0;

        return abi.encodeAlloc(r.scratch, selector[0..4].*, args) catch |err| switch (err) {
            error.ScratchFull => error.ScratchFull,
            error.MixedArray => r.fail("ABI encoding failed: invalid argument", .{}),
            error.Overflow => r.fail("ABI encoding failed: size overflow", .{}),
            error.TooDeep => r.fail("ABI encoding failed: maximum nesting depth exceeded", .{}),
        };
    }

    /// Read the value at `value_index` as the type its descriptor names. The
    /// stack and the path are restored on return, whether it fails or not.
    fn value(r: *Reader, descriptor_index: c_int, value_index: c_int, depth: usize) Error!Value {
        const vm = r.vm;
        const descriptor = vm.absIndex(descriptor_index);
        const at = vm.absIndex(value_index);
        const top = vm.getTop();
        const path_len = r.path_len;
        defer {
            vm.setTop(top);
            r.path_len = path_len;
        }

        if (depth > abi.max_depth) return r.fail("maximum ABI nesting depth exceeded", .{});
        if (!vm.checkStack(8)) return r.fail("cannot grow Lua stack", .{});
        if (!vm.isTable(descriptor)) return r.fail("expected a compiled descriptor", .{});
        const kind: Kind = @fromBackingInt(@intCast(r.integerField(descriptor, "kind") orelse
            return r.fail("invalid descriptor kind", .{})));

        return switch (kind) {
            .bool => if (vm.isBoolean(at)) .boolean(vm.toBoolean(at)) else r.fail("expected boolean", .{}),
            .address => r.address(at),
            .uint, .int => r.integer(descriptor, at, kind),
            .fixed_bytes, .bytes, .string => r.byteString(descriptor, at, kind),
            .array, .fixed_array, .tuple => r.container(descriptor, at, kind, depth),
            _ => r.fail("unknown ABI kind: {d}", .{@backingInt(kind)}),
        };
    }

    fn address(r: *Reader, at: c_int) Error!Value {
        const text = r.vm.stringAt(at) orelse return r.fail("expected address", .{});
        const bytes = hex.parseFixed(20, text) orelse
            return r.fail("expected address: 0x followed by 40 hex digits", .{});
        return .address(bytes);
    }

    fn integer(r: *Reader, descriptor: c_int, at: c_int, kind: Kind) Error!Value {
        const vm = r.vm;
        const bits = r.integerField(descriptor, "bits") orelse 0;
        if (bits < 8 or bits > 256 or @rem(bits, 8) != 0) return r.fail("invalid integer descriptor width", .{});
        if (kind == .uint and vm.typeOf(at) == .string) return r.uintHex(at, bits);

        const name = if (kind == .uint) "uint" else "int";
        if (!vm.isInteger(at)) return r.fail("expected {s}{d}-compatible Lua integer", .{ name, bits });
        const n = vm.toInteger(at).?;

        if (kind == .uint) {
            if (n < 0) return r.fail("negative value for uint{d}", .{bits});
            if (bits < 64 and @as(u64, @intCast(n)) >> @intCast(bits) != 0)
                return r.fail("value exceeds uint{d} width", .{bits});
            return .uint(@intCast(n));
        }
        if (bits < 64) {
            const limit = @as(Integer, 1) << @intCast(bits - 1);
            if (n < -limit or n >= limit) return r.fail("value exceeds int{d} width", .{bits});
        }
        return .int(n);
    }

    /// Leading zero bytes are allowed, but bytes beyond the declared width
    /// must be zero. Every supported width is a whole number of bytes.
    fn uintHex(r: *Reader, at: c_int, bits: Integer) Error!Value {
        const text = r.vm.stringAt(at).?;
        var buffer: [32]u8 = undefined;
        const well_formed = text.len >= 3 and text.len <= 66 and text[0] == '0' and text[1] == 'x';
        const bytes = (if (well_formed) hex.decode(text, &buffer) else null) orelse
            return r.fail("expected uint{d}-compatible hex value", .{bits});

        const width: usize = @intCast(@divExact(bits, 8));
        if (bytes.len > width) {
            for (bytes[0 .. bytes.len - width]) |byte| {
                if (byte != 0) return r.fail("value exceeds uint{d} width", .{bits});
            }
        }
        return .uintBytes(bytes);
    }

    fn byteString(r: *Reader, descriptor: c_int, at: c_int, kind: Kind) Error!Value {
        const data = r.vm.stringAt(at) orelse return r.fail("expected raw Lua string", .{});
        if (kind != .fixed_bytes) return .{ .bytes = data };

        const size = r.integerField(descriptor, "size") orelse 0;
        if (size < 1 or size > 32) return r.fail("invalid bytesN descriptor size", .{});
        if (data.len != size) return r.fail("expected exactly {d} raw bytes", .{size});
        return .fixedBytes(data);
    }

    /// Arrays share one element descriptor; a tuple has one per component.
    fn container(r: *Reader, descriptor: c_int, at: c_int, kind: Kind, depth: usize) Error!Value {
        const vm = r.vm;
        const count = try r.denseCount(at);
        const is_tuple = kind == .tuple;
        _ = vm.rawGetField(descriptor, if (is_tuple) "components" else "element");
        const children = vm.getTop();

        var element_dynamic = false;
        if (is_tuple) {
            const components = try r.denseCount(children);
            if (count != components) return r.fail("tuple length mismatch: expected {d} values", .{components});
        } else {
            element_dynamic = (if (vm.isTable(children)) r.booleanField(children, "dynamic") else null) orelse
                return r.fail("invalid element descriptor", .{});
            if (kind == .fixed_array) {
                const length = r.integerField(descriptor, "length") orelse -1;
                if (length < 0) return r.fail("invalid fixed-array length", .{});
                if (length != count) return r.fail("fixed-array length mismatch: expected {d} values", .{length});
            }
        }

        const items = try r.scratch.alloc(Value, count);
        const path_len = r.path_len;
        for (items, 1..) |*item, i| {
            r.path_len = path_len;
            if (is_tuple) try r.pushPath(".tuple[{d}]", .{i}) else try r.pushPath("[{d}]", .{i});
            var child = children;
            if (is_tuple) {
                _ = vm.rawGetIndex(children, @intCast(i));
                child = vm.getTop();
            }
            _ = vm.rawGetIndex(at, @intCast(i));
            item.* = try r.value(child, -1, depth + 1);
            vm.pop(if (is_tuple) 2 else 1);
        }

        return switch (kind) {
            .array => .{ .array = items },
            .tuple => .{ .tuple = items },
            else => .{ .fixed_array = .{ .items = items, .dynamic_element = element_dynamic } },
        };
    }

    /// The length of a table whose keys are exactly 1..n. Checking every key
    /// catches holes past the border Lua's raw length happens to pick.
    fn denseCount(r: *Reader, index: c_int) Error!usize {
        const vm = r.vm;
        const table = vm.absIndex(index);
        if (!vm.isTable(table)) return r.fail("expected a dense positional table", .{});
        const length = vm.rawLen(table);
        if (length > lua.max_integer) return r.fail("array is too large", .{});

        var seen: u64 = 0;
        vm.pushNil();
        while (vm.next(table)) {
            const key = if (vm.isInteger(-2)) vm.toInteger(-2).? else 0;
            vm.pop(1);
            if (key < 1 or key > length) {
                vm.pop(1);
                return r.fail("expected a dense positional table (invalid index)", .{});
            }
            seen += 1;
        }
        if (seen != length) return r.fail("expected a dense positional table (sparse array)", .{});
        return @intCast(length);
    }

    fn integerField(r: *Reader, table: c_int, name: [:0]const u8) ?Integer {
        _ = r.vm.rawGetField(table, name);
        defer r.vm.pop(1);
        return if (r.vm.isInteger(-1)) r.vm.toInteger(-1).? else null;
    }

    fn booleanField(r: *Reader, table: c_int, name: [:0]const u8) ?bool {
        _ = r.vm.rawGetField(table, name);
        defer r.vm.pop(1);
        return if (r.vm.isBoolean(-1)) r.vm.toBoolean(-1) else null;
    }
};

/// Run `code`, which returns a Call, and encode it.
fn testEncode(code: [:0]const u8, message: *ErrorMessage) ![]u8 {
    const gpa = std.testing.allocator;
    const vm = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer vm.close();
    try std.testing.expect(vm.loadString(code) and vm.pcall(0, 1));

    var buffer: [4096]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    const top = vm.getTop();
    const calldata = try encodeCall(vm, -1, Scratch.init(&scratch_owner), message);
    try std.testing.expectEqual(top, vm.getTop());
    // The scratch buffer is on this frame's stack, so hand back a copy.
    return std.testing.allocator.dupe(u8, calldata);
}

test "encodeCall: Call read from Lua" {
    var message: ErrorMessage = .{};
    const calldata = try testEncode(
        \\return { selector = "\xa5\x64\x3b\xf2", values = { "dave", true, { 1, "0x02", 3 } }, params = {
        \\  { kind = 6, dynamic = true }, { kind = 2, dynamic = false },
        \\  { kind = 8, dynamic = true, element = { kind = 3, bits = 256, dynamic = false } } } }
    , &message);
    defer std.testing.allocator.free(calldata);

    var expected: [292]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "a5643bf2" ++
        "0000000000000000000000000000000000000000000000000000000000000060" ++
        "0000000000000000000000000000000000000000000000000000000000000001" ++
        "00000000000000000000000000000000000000000000000000000000000000a0" ++
        "0000000000000000000000000000000000000000000000000000000000000004" ++
        "6461766500000000000000000000000000000000000000000000000000000000" ++
        "0000000000000000000000000000000000000000000000000000000000000003" ++
        "0000000000000000000000000000000000000000000000000000000000000001" ++
        "0000000000000000000000000000000000000000000000000000000000000002" ++
        "0000000000000000000000000000000000000000000000000000000000000003");
    try std.testing.expectEqualSlices(u8, &expected, calldata);
}

test "encodeCall: error names the argument path" {
    const cases = [_]struct { code: [:0]const u8, message: []const u8 }{
        .{
            .code =
            \\return { selector = "abcd", values = { 1, { true, { 7, 300 } } }, params = {
            \\  { kind = 3, bits = 8 }, { kind = 10, components = { { kind = 2 },
            \\    { kind = 9, length = 2, element = { kind = 3, bits = 8, dynamic = false } } } } } }
            ,
            .message = "argument #2.tuple[2][2]: value exceeds uint8 width",
        },
        .{
            .code =
            \\return { selector = "abcd", values = { "0x0100" }, params = { { kind = 3, bits = 8 } } }
            ,
            .message = "argument #1: value exceeds uint8 width",
        },
        .{
            .code =
            \\return { selector = "abcd", values = { -129 }, params = { { kind = 4, bits = 8 } } }
            ,
            .message = "argument #1: value exceeds int8 width",
        },
        .{
            .code =
            \\return { selector = "abcd", values = { { 1, x = 2 } }, params = {
            \\  { kind = 8, element = { kind = 3, bits = 8, dynamic = false } } } }
            ,
            .message = "argument #1: expected a dense positional table (invalid index)",
        },
        .{
            .code =
            \\return { selector = "abc", values = {}, params = {} }
            ,
            .message = "Call.selector must contain exactly 4 raw bytes",
        },
    };
    for (cases) |case| {
        var message: ErrorMessage = .{};
        try std.testing.expectError(error.OperationFailed, testEncode(case.code, &message));
        try std.testing.expectEqualStrings(case.message, message.text);
    }
}
