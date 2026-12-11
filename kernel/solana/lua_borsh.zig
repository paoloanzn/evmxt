//! Reads compiled Solana Calls (see lua-lib/solana/call.lua) and their
//! values from Lua, and encodes each as instruction data: the Call's prefix,
//! then each argument in Borsh. `Instructions`, solana.call's input, pairs
//! each Call with its target, the program and accounts it goes to.
//!
//! Table entries are read raw, so no Lua code runs while this works.
//! Unsigned integers are Lua integers or "0x" hex strings that fit their
//! width; signed ones are Lua integers. A pubkey is base58 text. string and
//! bytes take a Lua string's bytes as they are, as does [u8;N] with exactly
//! N bytes. An option is nil for none. vec, [T;N] and struct values are
//! dense positional tables, so an option inside one cannot be nil.

const std = @import("std");
const base58 = @import("base58.zig");
const borsh = @import("borsh.zig");
const hex = @import("../hex.zig");
const lua = @import("../lua/main.zig");
const tx = @import("tx.zig");

const ErrorMessage = @import("../ErrorMessage.zig");
const Integer = lua.Integer;
const Lua = lua.Lua;
const Scratch = @import("../Scratch.zig");

pub const Error = ErrorMessage.Error || Scratch.Error;

/// Type tags shared with lua-lib/solana/compiler.lua.
const Kind = enum(Integer) {
    uint = 1,
    int = 2,
    bool = 3,
    pubkey = 4,
    string = 5,
    bytes = 6,
    vec = 7,
    array = 8,
    option = 9,
    @"struct" = 10,
    _,
};

/// The deepest descriptor tree read, as lua-lib/solana/compiler.lua allows.
pub const max_depth = 64;

/// solana.call's input: a list of { call, target } pairs, run in order in
/// one transaction. A target is { program = <pubkey>, accounts = { {
/// <pubkey>, writable = <bool>, signer = <bool> }, ... } }; a missing flag
/// is false, and a target may omit accounts.
pub const Instructions = struct {
    list: []const tx.Instruction,

    pub fn fromLua(co: Lua, _: c_int, data: c_int, s: Scratch, message: *ErrorMessage) Error!Instructions {
        var r: Reader = .{ .vm = co, .scratch = s, .message = message, .out = undefined };
        return .{ .list = try r.instructions(co.absIndex(data)) };
    }
};

/// Encode the Call at `call_index` as instruction data in scratch, leaving
/// the Lua stack as it was.
pub fn encodeCall(vm: Lua, call_index: c_int, s: Scratch, message: *ErrorMessage) Error![]const u8 {
    var r: Reader = .{ .vm = vm, .scratch = s, .message = message, .out = undefined };
    return r.call(vm.absIndex(call_index));
}

const Reader = struct {
    vm: Lua,
    scratch: Scratch,
    message: *ErrorMessage,
    out: *std.Io.Writer,
    /// Where the value being read sits, such as "instruction #1: argument
    /// #2.vec[3]".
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

    fn instructions(r: *Reader, list: c_int) Error![]const tx.Instruction {
        const vm = r.vm;
        const top = vm.getTop();
        defer vm.setTop(top);
        if (!vm.checkStack(8)) return r.fail("cannot grow Lua stack", .{});
        if (!vm.isTable(list)) return r.fail("solana.call requires a list of {{ call, target }} pairs", .{});
        const count = try r.denseCount(list);
        if (count == 0) return r.fail("solana.call requires at least one {{ call, target }} pair", .{});

        const out = try r.scratch.alloc(tx.Instruction, count);
        for (out, 1..) |*instruction, i| {
            r.path_len = 0;
            try r.pushPath("instruction #{d}", .{i});
            if (vm.rawGetIndex(list, @intCast(i)) != .table) return r.fail("expected {{ call, target }}", .{});
            const pair = vm.getTop();
            _ = vm.rawGetIndex(pair, 1);
            instruction.data = try r.call(vm.getTop());
            _ = vm.rawGetIndex(pair, 2);
            try r.target(vm.getTop(), instruction);
            vm.setTop(pair - 1);
        }
        r.path_len = 0;
        return out;
    }

    fn target(r: *Reader, at: c_int, instruction: *tx.Instruction) Error!void {
        const vm = r.vm;
        if (!vm.isTable(at)) return r.fail("expected a target table", .{});
        _ = vm.rawGetField(at, "program");
        instruction.program_id = base58.decode(32, vm.stringAt(-1) orelse "") orelse
            return r.fail("target.program must be a base58 public key", .{});
        vm.pop(1);

        if (vm.rawGetField(at, "accounts") == .nil) {
            vm.pop(1);
            instruction.accounts = &.{};
            return;
        }
        const accounts = vm.getTop();
        const metas = try r.scratch.alloc(tx.AccountMeta, try r.denseCount(accounts));
        for (metas, 1..) |*meta, i| {
            if (vm.rawGetIndex(accounts, @intCast(i)) != .table) return r.fail("target.accounts[{d}] must be a table", .{i});
            const account = vm.getTop();
            _ = vm.rawGetIndex(account, 1);
            meta.pubkey = base58.decode(32, vm.stringAt(-1) orelse "") orelse
                return r.fail("target.accounts[{d}][1] must be a base58 public key", .{i});
            vm.pop(1);
            meta.writable = try r.flag(account, "writable", i);
            meta.signer = try r.flag(account, "signer", i);
            vm.pop(1);
        }
        vm.pop(1);
        instruction.accounts = metas;
    }

    fn flag(r: *Reader, account: c_int, comptime name: [:0]const u8, i: usize) Error!bool {
        const vm = r.vm;
        defer vm.pop(1);
        return switch (vm.rawGetField(account, name)) {
            .nil => false,
            .boolean => vm.toBoolean(-1),
            else => r.fail("target.accounts[{d}]." ++ name ++ " must be a boolean", .{i}),
        };
    }

    /// The prefix and Borsh arguments of the Call at `call_index`.
    fn call(r: *Reader, call_index: c_int) Error![]const u8 {
        const vm = r.vm;
        const top = vm.getTop();
        defer vm.setTop(top);
        const path_len = r.path_len;
        defer r.path_len = path_len;

        if (!vm.checkStack(8)) return r.fail("cannot grow Lua stack", .{});
        if (!vm.isTable(call_index)) return r.fail("expected a Call table", .{});
        _ = vm.rawGetField(call_index, "prefix");
        const prefix = vm.stringAt(-1) orelse return r.fail("Call.prefix must be a string of raw bytes", .{});
        _ = vm.rawGetField(call_index, "params");
        const params = vm.getTop();
        _ = vm.rawGetField(call_index, "values");
        const values = vm.getTop();
        if (!vm.isTable(values)) return r.fail("Call.values must be a table", .{});
        // Values may hold nil for an option, so params alone give the count.
        const count = try r.denseCount(params);

        var data: std.Io.Writer.Allocating = .init(r.scratch.allocator());
        r.out = &data.writer;
        r.out.writeAll(prefix) catch return error.ScratchFull;
        for (1..count + 1) |i| {
            r.path_len = path_len;
            try r.pushPath("{s}argument #{d}", .{ if (path_len == 0) "" else ": ", i });
            _ = vm.rawGetIndex(params, @intCast(i));
            _ = vm.rawGetIndex(values, @intCast(i));
            try r.value(-2, -1, 1);
            vm.pop(2);
        }
        return data.toOwnedSlice() catch error.ScratchFull;
    }

    /// Write the value at `value_index` as the type its descriptor names.
    /// The stack and the path are restored on return, whether it fails or not.
    fn value(r: *Reader, descriptor_index: c_int, value_index: c_int, depth: usize) Error!void {
        const vm = r.vm;
        const descriptor = vm.absIndex(descriptor_index);
        const at = vm.absIndex(value_index);
        const top = vm.getTop();
        const path_len = r.path_len;
        defer {
            vm.setTop(top);
            r.path_len = path_len;
        }

        if (depth > max_depth) return r.fail("maximum Borsh nesting depth exceeded", .{});
        if (!vm.checkStack(8)) return r.fail("cannot grow Lua stack", .{});
        if (!vm.isTable(descriptor)) return r.fail("expected a compiled descriptor", .{});
        const kind: Kind = @fromBackingInt(r.integerField(descriptor, "kind") orelse
            return r.fail("invalid descriptor kind", .{}));

        switch (kind) {
            .uint, .int => try r.integer(descriptor, at, kind),
            .bool => {
                if (!vm.isBoolean(at)) return r.fail("expected boolean", .{});
                try r.write(borsh.boolean(r.out, vm.toBoolean(at)));
            },
            .pubkey => {
                const key = base58.decode(32, vm.stringAt(at) orelse "") orelse
                    return r.fail("expected a base58 public key", .{});
                try r.write(r.out.writeAll(&key));
            },
            .string, .bytes => {
                const data = vm.stringAt(at) orelse return r.fail("expected raw Lua string", .{});
                try r.write(borsh.bytes(r.out, data));
            },
            .option => {
                if (vm.isNil(at)) return r.write(borsh.option(r.out, false));
                try r.write(borsh.option(r.out, true));
                _ = vm.rawGetField(descriptor, "element");
                try r.value(-1, at, depth + 1);
            },
            .vec, .array, .@"struct" => try r.container(descriptor, at, kind, depth),
            _ => return r.fail("unknown Borsh kind: {d}", .{@backingInt(kind)}),
        }
    }

    fn integer(r: *Reader, descriptor: c_int, at: c_int, kind: Kind) Error!void {
        const vm = r.vm;
        const bits = r.integerField(descriptor, "bits") orelse 0;
        if (bits < 8 or bits > 128 or @rem(bits, 8) != 0) return r.fail("invalid integer descriptor width", .{});
        const width: u16 = @intCast(bits);
        const name = if (kind == .uint) "u" else "i";

        if (kind == .uint and vm.typeOf(at) == .string) {
            const text = vm.stringAt(at).?;
            var buffer: [16]u8 = undefined;
            const well_formed = text.len >= 3 and text.len <= 34 and text[0] == '0' and text[1] == 'x';
            const bytes = (if (well_formed) hex.decode(text, &buffer) else null) orelse
                return r.fail("expected u{d}-compatible hex value", .{width});
            const n = hex.readBig(u128, bytes);
            if (width < 128 and n >> @intCast(width) != 0) return r.fail("value exceeds u{d} width", .{width});
            return r.write(borsh.uint(r.out, width, n));
        }

        if (!vm.isInteger(at)) return r.fail("expected {s}{d}-compatible Lua integer", .{ name, width });
        const n = vm.toInteger(at).?;
        if (kind == .uint) {
            if (n < 0) return r.fail("negative value for u{d}", .{width});
            if (width < 64 and @as(u64, @intCast(n)) >> @intCast(width) != 0) return r.fail("value exceeds u{d} width", .{width});
            return r.write(borsh.uint(r.out, width, @intCast(n)));
        }
        if (width < 64) {
            const limit = @as(Integer, 1) << @intCast(width - 1);
            if (n < -limit or n >= limit) return r.fail("value exceeds i{d} width", .{width});
        }
        return r.write(borsh.int(r.out, width, n));
    }

    /// vec and [T;N] share one element descriptor; a struct has one per
    /// component.
    fn container(r: *Reader, descriptor: c_int, at: c_int, kind: Kind, depth: usize) Error!void {
        const vm = r.vm;
        const is_struct = kind == .@"struct";
        _ = vm.rawGetField(descriptor, if (is_struct) "components" else "element");
        const children = vm.getTop();
        if (!vm.isTable(children)) return r.fail("invalid descriptor", .{});

        if (kind == .array) {
            const length = r.integerField(descriptor, "length") orelse -1;
            if (length < 0) return r.fail("invalid fixed-array length", .{});
            // [u8;N] takes N raw bytes, as bytes does.
            if (vm.typeOf(at) == .string and r.isByte(children)) {
                const data = vm.stringAt(at).?;
                if (data.len != length) return r.fail("expected exactly {d} raw bytes", .{length});
                return r.write(r.out.writeAll(data));
            }
            if (try r.denseCount(at) != length) return r.fail("fixed-array length mismatch: expected {d} values", .{length});
        }
        if (!vm.isTable(at)) return r.fail("expected a positional table", .{});
        const count = try r.denseCount(at);
        if (is_struct) {
            const components = try r.denseCount(children);
            if (count != components) return r.fail("struct length mismatch: expected {d} values", .{components});
        }
        if (kind == .vec) try r.write(borsh.length(r.out, count));

        const path_len = r.path_len;
        for (1..count + 1) |i| {
            r.path_len = path_len;
            if (is_struct) try r.pushPath(".struct[{d}]", .{i}) else try r.pushPath("[{d}]", .{i});
            var child = children;
            if (is_struct) {
                _ = vm.rawGetIndex(children, @intCast(i));
                child = vm.getTop();
            }
            _ = vm.rawGetIndex(at, @intCast(i));
            try r.value(child, -1, depth + 1);
            vm.pop(if (is_struct) 2 else 1);
        }
    }

    /// Whether the descriptor at `index` is u8.
    fn isByte(r: *Reader, index: c_int) bool {
        const kind = r.integerField(index, "kind") orelse return false;
        return kind == @backingInt(Kind.uint) and r.integerField(index, "bits") == 8;
    }

    /// Turn a Borsh write's failure into the operation's.
    fn write(r: *Reader, result: anytype) Error!void {
        result catch |err| {
            if (err == error.WriteFailed) return error.ScratchFull;
            return r.fail("too long for a u32 length", .{});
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
};

const testing = std.testing;

/// Run `code`, which returns a Call, and encode it.
fn testEncode(code: [:0]const u8, message: *ErrorMessage) ![]u8 {
    const gpa = testing.allocator;
    const vm = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer vm.close();
    try testing.expect(vm.loadString(code) and vm.pcall(0, 1));

    var buffer: [4096]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    const top = vm.getTop();
    const data = try encodeCall(vm, -1, Scratch.init(&scratch_owner), message);
    try testing.expectEqual(top, vm.getTop());
    // The scratch buffer is on this frame's stack, so hand back a copy.
    return testing.allocator.dupe(u8, data);
}

test "encodeCall: a System Program transfer" {
    var message: ErrorMessage = .{};
    const data = try testEncode(
        \\return { prefix = "\2\0\0\0", values = { 5000 }, params = { { kind = 1, bits = 64 } } }
    , &message);
    defer testing.allocator.free(data);
    try testing.expectEqualSlices(u8, "\x02\x00\x00\x00\x88\x13\x00\x00\x00\x00\x00\x00", data);
}

test "encodeCall: every kind" {
    var message: ErrorMessage = .{};
    const data = try testEncode(
        \\local u8 = { kind = 1, bits = 8 }
        \\return { prefix = "\xaa", values = {
        \\    "0x0102", -2, true, "11111111111111111111111111111111", "hi",
        \\    { 7, 8 }, "xy", nil, { 9 }, { false, { 3 } },
        \\  }, params = {
        \\    { kind = 1, bits = 128 }, { kind = 2, bits = 16 }, { kind = 3 }, { kind = 4 }, { kind = 5 },
        \\    { kind = 7, element = u8 }, { kind = 8, length = 2, element = u8 },
        \\    { kind = 9, element = u8 }, { kind = 9, element = { kind = 7, element = u8 } },
        \\    { kind = 10, components = { { kind = 3 }, { kind = 8, length = 1, element = u8 } } },
        \\  } }
    , &message);
    defer testing.allocator.free(data);
    const zeros: [32]u8 = @splat(0);
    const expected = "\xaa" ++
        "\x02\x01" ++ zeros[0..14] ++ // u128 0x0102
        "\xfe\xff" ++ // i16 -2
        "\x01" ++ // bool
        zeros ++ // pubkey
        "\x02\x00\x00\x00hi" ++ // string
        "\x02\x00\x00\x00\x07\x08" ++ // vec<u8>
        "xy" ++ // [u8;2] as raw bytes
        "\x00" ++ // option<u8>: none
        "\x01\x01\x00\x00\x00\x09" ++ // option<vec<u8>>: some
        "\x00\x03"; // (bool,[u8;1])
    try testing.expectEqualSlices(u8, expected, data);
}

test "encodeCall: errors name the argument path" {
    const cases = [_]struct { code: [:0]const u8, message: []const u8 }{
        .{
            .code =
            \\return { prefix = "", values = { 1, { true, { 7, 300 } } }, params = {
            \\  { kind = 1, bits = 8 }, { kind = 10, components = { { kind = 3 },
            \\    { kind = 8, length = 2, element = { kind = 1, bits = 16 } } } } } }
            ,
            .message = "argument #2.struct[2][2]: value exceeds u16 width",
        },
        .{
            .code =
            \\return { prefix = "", values = { "0x0100" }, params = { { kind = 1, bits = 8 } } }
            ,
            .message = "argument #1: value exceeds u8 width",
        },
        .{
            .code =
            \\return { prefix = "", values = { -129 }, params = { { kind = 2, bits = 8 } } }
            ,
            .message = "argument #1: value exceeds i8 width",
        },
        .{
            .code =
            \\return { prefix = "", values = { "0OIl" }, params = { { kind = 4 } } }
            ,
            .message = "argument #1: expected a base58 public key",
        },
        .{
            .code =
            \\return { prefix = "", values = {}, params = { { kind = 3 } } }
            ,
            .message = "argument #1: expected boolean",
        },
    };
    for (cases) |case| {
        var message: ErrorMessage = .{};
        try testing.expectError(error.OperationFailed, testEncode(case.code, &message));
        try testing.expectEqualStrings(case.message, message.text);
    }
}

test "Instructions: pairs of a Call and its target" {
    const gpa = testing.allocator;
    const vm = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer vm.close();
    try testing.expect(vm.loadString(
        \\local call = { prefix = "\3", values = { 9 }, params = { { kind = 1, bits = 8 } } }
        \\return { data = {
        \\  { call, { program = "11111111111111111111111111111111" } },
        \\  { call, { program = "11111111111111111111111111111112", accounts = {
        \\    { "11111111111111111111111111111111", writable = true },
        \\    { "11111111111111111111111111111112", signer = true },
        \\  } } },
        \\} }
    ) and vm.pcall(0, 1));
    _ = vm.getField(-1, "data");

    var buffer: [4096]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&buffer);
    var message: ErrorMessage = .{};
    const input = try Instructions.fromLua(vm, -2, -1, .init(&scratch_owner), &message);
    try testing.expectEqual(2, vm.getTop());
    try testing.expectEqual(2, input.list.len);
    try testing.expectEqualSlices(u8, "\x03\x09", input.list[0].data);
    try testing.expectEqual(0, input.list[0].accounts.len);
    try testing.expectEqual(1, input.list[1].program_id[31]);
    try testing.expect(input.list[1].accounts[0].writable and !input.list[1].accounts[0].signer);
    try testing.expect(input.list[1].accounts[1].signer and !input.list[1].accounts[1].writable);

    vm.pop(1);
    try testing.expect(vm.loadString(
        \\return { { { prefix = "", values = {}, params = {} }, { program = "x" } } }
    ) and vm.pcall(0, 1));
    try testing.expectError(error.OperationFailed, Instructions.fromLua(vm, -2, -1, .init(&scratch_owner), &message));
    try testing.expectEqualStrings("instruction #1: target.program must be a base58 public key", message.text);
}
