//! Reads compiled Hyperliquid Calls (see lua-lib/hyperliquid/call.lua) and
//! their values from Lua, and encodes each as its action: a MessagePack map
//! of "type" and the Call's prefix, then each field present, by name, in
//! the compiled order. `Action`, hyperliquid.call's input, adds what the
//! Machine needs to sign and send it: the call's target and nonce.
//!
//! Table entries are read raw, so no Lua code runs while this works.
//! uint and int are Lua integers, uint not negative. A decimal is a Lua
//! integer not below 0, or a string of digits with at most one '.', written
//! without leading zeros, trailing fractional zeros or a trailing '.'.
//! hexN is "0x" and 2N hex digits, written in lowercase. A string must be
//! UTF-8, as JSON needs. Maps and arrays are dense positional tables; a map
//! may stop before trailing optional fields, and an optional field that is
//! nil or false is left out.

const std = @import("std");
const crypto = @import("../crypto/main.zig");
const hex = @import("../hex.zig");
const lua = @import("../lua/main.zig");
const msgpack = @import("msgpack.zig");

const ErrorMessage = @import("../ErrorMessage.zig");
const Integer = lua.Integer;
const Lua = lua.Lua;
const Scratch = @import("../Scratch.zig");

pub const Error = ErrorMessage.Error || Scratch.Error;

/// Type tags shared with lua-lib/hyperliquid/compiler.lua.
const Kind = enum(Integer) {
    uint = 1,
    int = 2,
    bool = 3,
    string = 4,
    decimal = 5,
    hex = 6,
    array = 7,
    @"struct" = 8,
    nonce = 9,
    _,
};

/// The deepest descriptor tree read, as lua-lib/hyperliquid/compiler.lua
/// allows.
pub const max_depth = 64;

/// Nonces are milliseconds since 1970, far above this, so MessagePack
/// always writes one in 9 bytes and a placeholder of that size fits it.
pub const min_nonce: u64 = 1 << 32;

/// hyperliquid.call's input: { call, target, nonce = <ms> }. A target, which
/// may be nil, is { vault = <address>, expires_after = <ms> }, both
/// optional.
pub const Action = struct {
    /// The action. A user-signed one's map header counts two entries more,
    /// hyperliquidChain and signatureChainId, which the Machine appends.
    msgpack: []u8,
    /// Where each nonce field's value is, as 9 bytes to fill.
    nonces: []const Nonce,
    /// Null for an L1 action, which is signed by its hash.
    user_signed: ?UserSigned,
    vault: ?[20]u8,
    expires_after: ?u64,
    nonce: ?u64,

    pub fn fromLua(co: Lua, _: c_int, data: c_int, s: Scratch, message: *ErrorMessage) Error!Action {
        var r: Reader = .{ .vm = co, .scratch = s, .message = message, .out = undefined };
        return r.action(co.absIndex(data));
    }
};

pub const Nonce = struct {
    /// The offset of its 9 bytes in `msgpack`.
    at: usize,
    /// Its EIP-712 word in a user-signed action.
    word: ?usize,
};

/// What signs a user-signed action besides hyperliquidChain: its EIP-712
/// type hash and one encoded word per field, in order. Nonce fields' words
/// are zero until the Machine fills them.
pub const UserSigned = struct {
    type_hash: [32]u8,
    words: [][32]u8,
};

/// A field's value, before it is written.
const Scalar = union(enum) {
    uint: u64,
    int: i64,
    bool: bool,
    /// A string or a canonical decimal.
    text: []const u8,
    /// Lowercase "0x" text and the bytes it names.
    hex: struct { text: []const u8, bytes: []const u8 },
};

const Reader = struct {
    vm: Lua,
    scratch: Scratch,
    message: *ErrorMessage,
    out: *std.Io.Writer,
    /// Where the value being read sits, such as "orders[1].t.limit.tif".
    path: [2048]u8 = undefined,
    path_len: usize = 0,

    fn fail(r: *Reader, comptime format: []const u8, args: anytype) ErrorMessage.Error {
        if (r.path_len == 0) return r.message.fail(format, args);
        return r.message.fail("{s}: " ++ format, .{r.path[0..r.path_len]} ++ args);
    }

    fn pushPath(r: *Reader, comptime format: []const u8, args: anytype) ErrorMessage.Error!void {
        const added = std.fmt.bufPrint(r.path[r.path_len..], format, args) catch
            return r.fail("field path is too long", .{});
        r.path_len += added.len;
    }

    fn action(r: *Reader, data: c_int) Error!Action {
        const vm = r.vm;
        const top = vm.getTop();
        defer vm.setTop(top);
        if (!vm.checkStack(8)) return r.fail("cannot grow Lua stack", .{});
        if (!vm.isTable(data)) return r.fail("hyperliquid.call requires {{ call, target }}", .{});

        _ = vm.rawGetIndex(data, 1);
        var result = try r.call(vm.getTop());
        vm.pop(1);

        result.vault = null;
        result.expires_after = null;
        switch (vm.rawGetIndex(data, 2)) {
            .nil => {},
            .table => {
                const target = vm.getTop();
                if (vm.rawGetField(target, "vault") != .nil) {
                    result.vault = hex.parseFixed(20, vm.stringAt(-1) orelse "") orelse
                        return r.fail("target.vault must be a 0x address", .{});
                }
                vm.pop(1);
                if (vm.rawGetField(target, "expires_after") != .nil)
                    result.expires_after = r.positive(-1) orelse
                        return r.fail("target.expires_after must be a positive Lua integer", .{});
                vm.pop(1);
            },
            else => return r.fail("target must be a table or nil", .{}),
        }
        vm.pop(1);
        if (result.user_signed != null and (result.vault != null or result.expires_after != null))
            return r.fail("a user-signed action takes no target", .{});

        result.nonce = null;
        if (vm.rawGetField(data, "nonce") != .nil) {
            const nonce = r.positive(-1) orelse 0;
            if (nonce < min_nonce) return r.fail("nonce must be a time in milliseconds", .{});
            result.nonce = nonce;
        }
        return result;
    }

    /// The Lua integer at `at` if it is above 0.
    fn positive(r: *Reader, at: c_int) ?u64 {
        if (!r.vm.isInteger(at)) return null;
        const n = r.vm.toInteger(at).?;
        if (n <= 0) return null;
        return @intCast(n);
    }

    fn call(r: *Reader, call_index: c_int) Error!Action {
        const vm = r.vm;
        const top = vm.getTop();
        defer vm.setTop(top);
        if (!vm.isTable(call_index)) return r.fail("expected a Call table", .{});
        _ = vm.rawGetField(call_index, "prefix");
        const prefix = vm.stringAt(-1) orelse return r.fail("Call.prefix must be the action type", .{});
        _ = vm.rawGetField(call_index, "params");
        const params = vm.getTop();
        _ = vm.rawGetField(call_index, "values");
        const values = vm.getTop();
        if (!vm.isTable(values)) return r.fail("Call.values must be a table", .{});
        // Values hold nil for nonce and absent fields, so params give the count.
        const count = try r.denseCount(params);

        var user_signed: ?UserSigned = null;
        switch (vm.rawGetField(call_index, "eip712")) {
            .nil => {},
            .string => user_signed = .{
                .type_hash = crypto.keccak256(vm.stringAt(-1).?),
                .words = try r.scratch.alloc([32]u8, count),
            },
            else => return r.fail("Call.eip712 must be a string", .{}),
        }

        var nonces: std.ArrayList(Nonce) = .empty;
        var data: std.Io.Writer.Allocating = .init(r.scratch.allocator());
        r.out = &data.writer;
        var present: usize = 0;
        for (1..count + 1) |i| present += @intFromBool(try r.isPresent(params, values, i));
        const extra: usize = if (user_signed != null) 2 else 0;
        try r.write(msgpack.mapHeader(r.out, 1 + present + extra));
        try r.write(msgpack.string(r.out, "type"));
        try r.write(msgpack.string(r.out, prefix));

        for (1..count + 1) |i| {
            r.path_len = 0;
            _ = vm.rawGetIndex(params, @intCast(i));
            const field = vm.getTop();
            _ = vm.rawGetIndex(values, @intCast(i));
            if (try r.isPresent(params, values, i)) {
                try r.key(field);
                const kind = try r.kindOf(field);
                if (kind == .nonce) {
                    nonces.append(r.scratch.allocator(), .{
                        .at = data.writer.end,
                        .word = if (user_signed != null) i - 1 else null,
                    }) catch return error.ScratchFull;
                    try r.write(msgpack.uint64(r.out, 0));
                    if (user_signed) |signed| signed.words[i - 1] = @splat(0);
                } else if (user_signed) |signed| {
                    _ = vm.rawGetField(field, "type");
                    const field_value = try r.scalar(vm.getTop(), field + 1);
                    signed.words[i - 1] = try r.word(field_value);
                    try r.writeScalar(field_value);
                } else {
                    _ = vm.rawGetField(field, "type");
                    try r.value(vm.getTop(), field + 1, 1);
                }
            }
            vm.setTop(field - 1);
        }
        r.path_len = 0;
        return .{
            .msgpack = data.toOwnedSlice() catch return error.ScratchFull,
            .nonces = nonces.items,
            .user_signed = user_signed,
            .vault = undefined,
            .expires_after = undefined,
            .nonce = undefined,
        };
    }

    /// Whether field `i` of `fields` is written for `values`: present unless
    /// it is optional and nil or false. A nonce is always present; another
    /// required field that is nil fails.
    fn isPresent(r: *Reader, fields: c_int, values: c_int, i: usize) Error!bool {
        const vm = r.vm;
        const top = vm.getTop();
        defer vm.setTop(top);
        if (vm.rawGetIndex(fields, @intCast(i)) != .table) return r.fail("invalid field descriptor", .{});
        const field = vm.getTop();
        if (vm.rawGetField(field, "type") != .table) return r.fail("invalid field descriptor", .{});
        if (try r.kindOf(field) == .nonce) return true;
        const optional = vm.rawGetField(field, "optional") == .boolean and vm.toBoolean(-1);
        const value_type = vm.rawGetIndex(values, @intCast(i));
        if (value_type != .nil and !(optional and value_type == .boolean and !vm.toBoolean(-1))) return true;
        if (optional) return false;
        _ = vm.rawGetField(field, "name");
        return r.fail("missing field {s}", .{vm.stringAt(-1) orelse "?"});
    }

    /// Write the name of the field at `field` as its key, and add it to the path.
    fn key(r: *Reader, field: c_int) Error!void {
        const vm = r.vm;
        _ = vm.rawGetField(field, "name");
        defer vm.pop(1);
        const name = vm.stringAt(-1) orelse return r.fail("invalid field name", .{});
        try r.pushPath("{s}{s}", .{ if (r.path_len == 0) "" else ".", name });
        try r.write(msgpack.string(r.out, name));
    }

    fn kindOf(r: *Reader, field: c_int) Error!Kind {
        const vm = r.vm;
        _ = vm.rawGetField(field, "type");
        defer vm.pop(1);
        if (!vm.isTable(-1)) return r.fail("invalid field descriptor", .{});
        return @fromBackingInt(r.integerField(-1, "kind") orelse return r.fail("invalid descriptor kind", .{}));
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
        if (depth > max_depth) return r.fail("maximum nesting depth exceeded", .{});
        if (!vm.checkStack(8)) return r.fail("cannot grow Lua stack", .{});
        if (!vm.isTable(descriptor)) return r.fail("expected a compiled descriptor", .{});
        const kind: Kind = @fromBackingInt(r.integerField(descriptor, "kind") orelse
            return r.fail("invalid descriptor kind", .{}));

        switch (kind) {
            .array => {
                const count = try r.denseCount(at);
                try r.write(msgpack.arrayHeader(r.out, count));
                _ = vm.rawGetField(descriptor, "element");
                const element = vm.getTop();
                for (1..count + 1) |i| {
                    r.path_len = path_len;
                    try r.pushPath("[{d}]", .{i});
                    _ = vm.rawGetIndex(at, @intCast(i));
                    try r.value(element, -1, depth + 1);
                    vm.pop(1);
                }
            },
            .@"struct" => {
                _ = vm.rawGetField(descriptor, "fields");
                const fields = vm.getTop();
                const total = try r.denseCount(fields);
                if (try r.denseCount(at) > total) return r.fail("more than {d} values", .{total});
                var present: usize = 0;
                for (1..total + 1) |i| present += @intFromBool(try r.isPresent(fields, at, i));
                try r.write(msgpack.mapHeader(r.out, present));
                for (1..total + 1) |i| {
                    if (!try r.isPresent(fields, at, i)) continue;
                    r.path_len = path_len;
                    _ = vm.rawGetIndex(fields, @intCast(i));
                    const field = vm.getTop();
                    try r.key(field);
                    if (try r.kindOf(field) == .nonce) return r.fail("nonce must be a top-level field", .{});
                    _ = vm.rawGetField(field, "type");
                    _ = vm.rawGetIndex(at, @intCast(i));
                    try r.value(-2, -1, depth + 1);
                    vm.setTop(field - 1);
                }
            },
            else => try r.writeScalar(try r.scalar(descriptor, at)),
        }
    }

    /// Read the scalar value at `at` as the type its descriptor names.
    fn scalar(r: *Reader, descriptor: c_int, at: c_int) Error!Scalar {
        const vm = r.vm;
        const kind: Kind = @fromBackingInt(r.integerField(descriptor, "kind") orelse
            return r.fail("invalid descriptor kind", .{}));
        switch (kind) {
            .uint, .int => {
                const n = (if (vm.isInteger(at)) vm.toInteger(at) else null) orelse
                    return r.fail("expected a Lua integer", .{});
                if (kind == .int) return .{ .int = n };
                if (n < 0) return r.fail("expected a non-negative Lua integer", .{});
                return .{ .uint = @intCast(n) };
            },
            .bool => {
                if (!vm.isBoolean(at)) return r.fail("expected boolean", .{});
                return .{ .bool = vm.toBoolean(at) };
            },
            .string => {
                const text = vm.stringAt(at) orelse return r.fail("expected a string", .{});
                if (!std.unicode.utf8ValidateSlice(text)) return r.fail("expected UTF-8 text", .{});
                return .{ .text = text };
            },
            .decimal => return .{ .text = try r.decimal(at) },
            .hex => {
                const bytes = r.integerField(descriptor, "bytes") orelse 0;
                if (bytes < 1 or bytes > 32) return r.fail("invalid hex descriptor width", .{});
                const n: usize = @intCast(bytes);
                const text = vm.stringAt(at) orelse "";
                const decoded = try r.scratch.alloc(u8, n);
                const valid = text.len == 2 + 2 * n and text[0] == '0' and text[1] == 'x' and
                    hex.decode(text, decoded) != null;
                if (!valid) return r.fail("expected 0x and {d} hex digits", .{2 * n});
                return .{ .hex = .{ .text = try hex.encodeAlloc(r.scratch, decoded), .bytes = decoded } };
            },
            .array, .@"struct", .nonce => return r.fail("expected a scalar descriptor", .{}),
            _ => return r.fail("unknown Hyperliquid kind: {d}", .{@backingInt(kind)}),
        }
    }

    /// A decimal's canonical text, which is how the server writes it back.
    fn decimal(r: *Reader, at: c_int) Error![]const u8 {
        const vm = r.vm;
        if (vm.isInteger(at)) {
            const n = vm.toInteger(at).?;
            if (n < 0) return r.fail("expected a non-negative decimal", .{});
            return std.fmt.allocPrint(r.scratch.allocator(), "{d}", .{n}) catch error.ScratchFull;
        }
        if (vm.typeOf(at) != .string) return r.fail("expected a decimal string or a Lua integer", .{});
        const text = vm.stringAt(at).?;
        const point = std.mem.indexOfScalar(u8, text, '.') orelse text.len;
        var whole = text[0..point];
        var fraction: []const u8 = if (point < text.len) text[point + 1 ..] else "";
        const digits = for (text, 0..) |char, i| {
            if (!std.ascii.isDigit(char) and i != point) break false;
        } else whole.len + fraction.len > 0;
        if (!digits) return r.fail("expected a decimal such as \"0.25\"", .{});

        whole = std.mem.trimStart(u8, whole, "0");
        fraction = std.mem.trimEnd(u8, fraction, "0");
        if (whole.len == 0) whole = "0";
        if (fraction.len == 0) return whole;
        return std.mem.concat(r.scratch.allocator(), u8, &.{ whole, ".", fraction }) catch error.ScratchFull;
    }

    fn writeScalar(r: *Reader, scalar_value: Scalar) Error!void {
        switch (scalar_value) {
            .uint => |n| try r.write(msgpack.uint(r.out, n)),
            .int => |n| try r.write(msgpack.int(r.out, n)),
            .bool => |b| try r.write(msgpack.boolean(r.out, b)),
            .text => |text| try r.write(msgpack.string(r.out, text)),
            .hex => |h| try r.write(msgpack.string(r.out, h.text)),
        }
    }

    /// A user-signed field's EIP-712 word: strings by hash, uint64 and bool
    /// as numbers, an address left-padded and bytes32 as it is.
    fn word(r: *Reader, scalar_value: Scalar) Error![32]u8 {
        var out: [32]u8 = @splat(0);
        switch (scalar_value) {
            .uint => |n| std.mem.writeInt(u64, out[24..32], n, .big),
            .bool => |b| out[31] = @intFromBool(b),
            .text => |text| out = crypto.keccak256(text),
            .hex => |h| switch (h.bytes.len) {
                20 => @memcpy(out[12..], h.bytes),
                32 => @memcpy(&out, h.bytes),
                else => return r.fail("EIP-712 has no type for hex{d}", .{h.bytes.len}),
            },
            .int => return r.fail("EIP-712 has no type for int", .{}),
        }
        return out;
    }

    /// Turn a MessagePack write's failure into the operation's.
    fn write(r: *Reader, result: anytype) Error!void {
        result catch |err| {
            if (err == error.WriteFailed) return error.ScratchFull;
            return r.fail("too long for MessagePack", .{});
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
            const index_key = if (vm.isInteger(-2)) vm.toInteger(-2).? else 0;
            vm.pop(1);
            if (index_key < 1 or index_key > length) {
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

/// Run `code`, which returns hyperliquid.call's data, and read it.
fn testRead(vm: Lua, code: [:0]const u8, s: Scratch, message: *ErrorMessage) (Error || error{TestUnexpectedResult})!Action {
    try testing.expect(vm.loadString(code) and vm.pcall(0, 1));
    defer vm.pop(1);
    const top = vm.getTop();
    defer testing.expectEqual(top, vm.getTop()) catch @panic("stack changed");
    return Action.fromLua(vm, 0, -1, s, message);
}

// The bytes are the Python SDK's msgpack.packb of the same action.
test "Action: an order as MessagePack, in field order" {
    const vm = Lua.init(&testing.allocator) orelse return error.OutOfMemory;
    defer vm.close();
    var buffer: [8192]u8 = undefined;
    var owner: std.heap.FixedBufferAllocator = .init(&buffer);
    var message: ErrorMessage = .{};
    const action = try testRead(vm,
        \\local uint, bool, decimal, string = { kind = 1 }, { kind = 3 }, { kind = 5 }, { kind = 4 }
        \\local function field(name, type, optional) return { name = name, type = type, optional = optional } end
        \\local limit = { kind = 8, fields = { field("tif", string) } }
        \\local order = { kind = 8, fields = {
        \\  field("a", uint), field("b", bool), field("p", decimal), field("s", decimal), field("r", bool),
        \\  field("t", { kind = 8, fields = { field("limit", limit, true) } }),
        \\  field("c", { kind = 6, bytes = 16 }, true) } }
        \\return { { prefix = "order", params = {
        \\  field("orders", { kind = 7, element = order }), field("grouping", string),
        \\  field("builder", { kind = 8, fields = { field("b", { kind = 6, bytes = 20 }) } }, true),
        \\}, values = { { { 0, true, "30000.0", "0.10", false, { { "Gtc" } } } }, "na" } },
        \\{ vault = "0xABABABABABABABABABABABABABABABABABABABAB" }, nonce = 1700000000000 }
    , .init(&owner), &message);
    const expected = "\x83\xa4type\xa5order\xa6orders\x91\x86\xa1a\x00\xa1b\xc3\xa1p\xa530000\xa1s\xa30.1" ++
        "\xa1r\xc2\xa1t\x81\xa5limit\x81\xa3tif\xa3Gtc\xa8grouping\xa2na";
    try testing.expectEqualSlices(u8, expected, action.msgpack);
    try testing.expectEqual(0, action.nonces.len);
    try testing.expectEqual(null, action.user_signed);
    try testing.expectEqual(@as([20]u8, @splat(0xab)), action.vault.?);
    try testing.expectEqual(null, action.expires_after);
    try testing.expectEqual(1700000000000, action.nonce.?);
}

test "Action: a user-signed action counts its added fields and keeps a word per field" {
    const vm = Lua.init(&testing.allocator) orelse return error.OutOfMemory;
    defer vm.close();
    var buffer: [8192]u8 = undefined;
    var owner: std.heap.FixedBufferAllocator = .init(&buffer);
    var message: ErrorMessage = .{};
    const action = try testRead(vm,
        \\return { { prefix = "usdClassTransfer", eip712 = "T(string hyperliquidChain,string amount,bool toPerp,uint64 nonce)",
        \\  params = { { name = "amount", type = { kind = 5 } }, { name = "toPerp", type = { kind = 3 } },
        \\    { name = "nonce", type = { kind = 9 } } },
        \\  values = { "2.50", true } } }
    , .init(&owner), &message);
    // 1 + 3 fields + hyperliquidChain and signatureChainId.
    const expected = "\x86\xa4type\xb0usdClassTransfer\xa6amount\xa32.5\xa6toPerp\xc3\xa5nonce" ++
        "\xcf\x00\x00\x00\x00\x00\x00\x00\x00";
    try testing.expectEqualSlices(u8, expected, action.msgpack);
    try testing.expectEqual(1, action.nonces.len);
    try testing.expectEqual(expected.len - 9, action.nonces[0].at);
    try testing.expectEqual(2, action.nonces[0].word.?);
    const signed = action.user_signed.?;
    try testing.expectEqual(crypto.keccak256("T(string hyperliquidChain,string amount,bool toPerp,uint64 nonce)"), signed.type_hash);
    try testing.expectEqual(crypto.keccak256("2.5"), signed.words[0]);
    try testing.expectEqual(@as([32]u8, @splat(0)), signed.words[2]);
    try testing.expectEqual(1, signed.words[1][31]);
    try testing.expectEqual(null, action.nonce);
}

test "Action: errors name the field path" {
    const cases = [_]struct { code: [:0]const u8, message: []const u8 }{
        .{
            .code =
            \\return { { prefix = "x", params = { { name = "o", type = { kind = 7, element = { kind = 8, fields = {
            \\  { name = "p", type = { kind = 5 } } } } } } }, values = { { { "1" }, { "1.2.3" } } } } }
            ,
            .message = "o[2].p: expected a decimal such as \"0.25\"",
        },
        .{
            .code =
            \\return { { prefix = "x", params = { { name = "a", type = { kind = 1 } } }, values = {} } }
            ,
            .message = "missing field a",
        },
        .{
            .code =
            \\return { { prefix = "x", params = { { name = "a", type = { kind = 2 } } }, values = { 1 },
            \\  eip712 = "T(string hyperliquidChain,int a)" } }
            ,
            .message = "a: EIP-712 has no type for int",
        },
        .{
            .code =
            \\return { { prefix = "x", params = {}, values = {} }, nonce = 5 }
            ,
            .message = "nonce must be a time in milliseconds",
        },
    };
    for (cases) |case| {
        const vm = Lua.init(&testing.allocator) orelse return error.OutOfMemory;
        defer vm.close();
        var buffer: [8192]u8 = undefined;
        var owner: std.heap.FixedBufferAllocator = .init(&buffer);
        var message: ErrorMessage = .{};
        try testing.expectError(error.OperationFailed, testRead(vm, case.code, .init(&owner), &message));
        try testing.expectEqualStrings(case.message, message.text);
    }
}
