//! Reads compiled Hyperliquid Calls (see lua-lib/hyperliquid/call.lua) and
//! their values from Lua, and encodes each as its action: a MessagePack map
//! of "type" and the Call's prefix, then each field present, by name, in
//! the compiled order. `Action`, hyperliquid.call's input, adds what the
//! Machine needs to sign and send it: its EIP-712 typed data, its target
//! and its nonce. `Query`, hyperliquid.info's input, is the action alone.
//!
//! The Machine fills two kinds of top-level field: a nonce, whose 9 bytes
//! it overwrites, and a network field, whose mainnet or testnet text it
//! inserts where the field's value goes.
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
    network = 10,
    _,
};

/// Where a signed member's value comes from, as compiler.lua tags it.
const Source = enum(Integer) {
    /// A top-level field of the action, by its position.
    field = 1,
    /// A constant in the member itself.
    value = 2,
    /// The member's mainnet or testnet text.
    network = 3,
    /// The hash of the action, its nonce and its target.
    action_hash = 4,
    _,
};

/// A signed member's EIP-712 type, as compiler.lua tags it.
const Eip712 = enum(Integer) {
    string = 1,
    bytes32 = 2,
    address = 3,
    uint = 4,
    bool = 5,
    _,
};

/// The deepest descriptor tree read, as lua-lib/hyperliquid/compiler.lua
/// allows.
pub const max_depth = 64;

/// Nonces are milliseconds since 1970, far above this, so MessagePack
/// always writes one in 9 bytes and a placeholder of that size fits it.
pub const min_nonce: u64 = 1 << 32;

/// An action as MessagePack, with the fields the Machine fills.
pub const Encoded = struct {
    /// The action, without its network fields' values.
    msgpack: []u8,
    /// Where each nonce field's 9 bytes are in `msgpack`.
    nonces: []const usize,
    /// Where each network field's value goes in `msgpack`, in order.
    networks: []const NetworkField,
};

pub const NetworkField = struct {
    at: usize,
    /// Its text on mainnet and on testnet.
    text: [2][]const u8,
};

/// EIP-712 typed data: the domain's struct and the message's.
/// https://eips.ethereum.org/EIPS/eip-712
pub const Signature = struct {
    domain: Struct,
    message: Struct,
};

/// A struct's type hash and its members' encoded words, in order.
pub const Struct = struct {
    type_hash: [32]u8,
    words: []const Word,
};

/// A member's 32-byte word, or what the Machine fills it with.
pub const Word = union(enum) {
    value: [32]u8,
    /// The word on mainnet and on testnet.
    network: [2][32]u8,
    /// The action's nonce, as a uint.
    nonce,
    /// The hash of the action, its nonce and its target, as bytes32.
    action_hash,
};

/// hyperliquid.call's input: { call, target, nonce = <ms> }. A target, which
/// may be nil, is { vault = <address>, expires_after = <ms> }, both
/// optional, and is signed only through action_hash.
pub const Action = struct {
    encoded: Encoded,
    signature: Signature,
    vault: ?[20]u8,
    expires_after: ?u64,
    nonce: ?u64,

    pub fn fromLua(co: Lua, _: c_int, data: c_int, s: Scratch, message: *ErrorMessage) Error!Action {
        var r: Reader = .{ .vm = co, .scratch = s, .message = message, .out = undefined };
        return r.action(co.absIndex(data));
    }
};

/// hyperliquid.info's input: { call }, a Call without signed data or nonce.
pub const Query = struct {
    encoded: Encoded,

    pub fn fromLua(co: Lua, _: c_int, data: c_int, s: Scratch, message: *ErrorMessage) Error!Query {
        var r: Reader = .{ .vm = co, .scratch = s, .message = message, .out = undefined };
        return r.query(co.absIndex(data));
    }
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
        const read = try r.call(vm.getTop());
        vm.pop(1);
        var result: Action = .{
            .encoded = read.encoded,
            .signature = read.signature orelse return r.fail("hyperliquid.call requires a Call with signed data", .{}),
            .vault = null,
            .expires_after = null,
            .nonce = null,
        };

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
        if (result.vault != null or result.expires_after != null) {
            const signed = for (result.signature.message.words) |signed_word| {
                if (signed_word == .action_hash) break true;
            } else false;
            if (!signed) return r.fail("a target is signed only through action_hash, which this Call's signed data lacks", .{});
        }

        if (vm.rawGetField(data, "nonce") != .nil) {
            const nonce = r.positive(-1) orelse 0;
            if (nonce < min_nonce) return r.fail("nonce must be a time in milliseconds", .{});
            result.nonce = nonce;
        }
        return result;
    }

    fn query(r: *Reader, data: c_int) Error!Query {
        const vm = r.vm;
        const top = vm.getTop();
        defer vm.setTop(top);
        if (!vm.checkStack(8)) return r.fail("cannot grow Lua stack", .{});
        if (!vm.isTable(data)) return r.fail("hyperliquid.info requires {{ call }}", .{});
        _ = vm.rawGetIndex(data, 1);
        const read = try r.call(vm.getTop());
        if (read.signature != null) return r.fail("hyperliquid.info sends no signature, so it takes a Call without signed data", .{});
        if (read.encoded.nonces.len != 0) return r.fail("hyperliquid.info takes a Call without a nonce", .{});
        return .{ .encoded = read.encoded };
    }

    /// The Lua integer at `at` if it is above 0.
    fn positive(r: *Reader, at: c_int) ?u64 {
        if (!r.vm.isInteger(at)) return null;
        const n = r.vm.toInteger(at).?;
        if (n <= 0) return null;
        return @intCast(n);
    }

    fn call(r: *Reader, call_index: c_int) Error!struct { encoded: Encoded, signature: ?Signature } {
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
        // Values hold nil for filled and absent fields, so params give the count.
        const count = try r.denseCount(params);

        var nonces: std.ArrayList(usize) = .empty;
        var networks: std.ArrayList(NetworkField) = .empty;
        var data: std.Io.Writer.Allocating = .init(r.scratch.allocator());
        r.out = &data.writer;
        var present: usize = 0;
        for (1..count + 1) |i| present += @intFromBool(try r.isPresent(params, values, i));
        try r.write(msgpack.mapHeader(r.out, 1 + present));
        try r.write(msgpack.string(r.out, "type"));
        try r.write(msgpack.string(r.out, prefix));

        for (1..count + 1) |i| {
            r.path_len = 0;
            _ = vm.rawGetIndex(params, @intCast(i));
            const field = vm.getTop();
            _ = vm.rawGetIndex(values, @intCast(i));
            if (try r.isPresent(params, values, i)) {
                try r.key(field);
                _ = vm.rawGetField(field, "type");
                const descriptor = vm.getTop();
                switch (try r.kindOf(field)) {
                    .nonce => {
                        nonces.append(r.scratch.allocator(), data.writer.end) catch return error.ScratchFull;
                        try r.write(msgpack.uint64(r.out, 0));
                    },
                    .network => networks.append(r.scratch.allocator(), .{
                        .at = data.writer.end,
                        .text = .{ try r.stringField(descriptor, "mainnet", true), try r.stringField(descriptor, "testnet", true) },
                    }) catch return error.ScratchFull,
                    else => try r.value(descriptor, field + 1, 1),
                }
            }
            vm.setTop(field - 1);
        }
        r.path_len = 0;
        const encoded: Encoded = .{
            .msgpack = data.toOwnedSlice() catch return error.ScratchFull,
            .nonces = nonces.items,
            .networks = networks.items,
        };

        var signature: ?Signature = null;
        switch (vm.rawGetField(call_index, "signature")) {
            .nil => {},
            .table => {
                const signed = vm.getTop();
                if (vm.rawGetField(signed, "domain") != .table) return r.fail("Call.signature.domain must be a table", .{});
                try r.pushPath("signature.domain", .{});
                const domain = try r.typedStruct(vm.getTop(), params, values);
                r.path_len = 0;
                try r.pushPath("signature", .{});
                signature = .{ .domain = domain, .message = try r.typedStruct(signed, params, values) };
                r.path_len = 0;
            },
            else => return r.fail("Call.signature must be a table", .{}),
        }
        return .{ .encoded = encoded, .signature = signature };
    }

    /// Read an EIP-712 struct, { type = "Name(...)", members = { ... } },
    /// whose field members take their values from the Call's.
    fn typedStruct(r: *Reader, table: c_int, params: c_int, values: c_int) Error!Struct {
        const vm = r.vm;
        const top = vm.getTop();
        const path_len = r.path_len;
        defer {
            vm.setTop(top);
            r.path_len = path_len;
        }
        _ = vm.rawGetField(table, "type");
        const type_text = vm.stringAt(-1) orelse return r.fail("type must be an EIP-712 type string", .{});
        _ = vm.rawGetField(table, "members");
        const members = vm.getTop();
        const count = try r.denseCount(members);
        const words = try r.scratch.alloc(Word, count);
        for (words, 1..) |*out, i| {
            r.path_len = path_len;
            try r.pushPath(".members[{d}]", .{i});
            if (vm.rawGetIndex(members, @intCast(i)) != .table) return r.fail("expected a member table", .{});
            out.* = try r.member(vm.getTop(), params, values);
            vm.pop(1);
        }
        return .{ .type_hash = crypto.keccak256(type_text), .words = words };
    }

    fn member(r: *Reader, at: c_int, params: c_int, values: c_int) Error!Word {
        const vm = r.vm;
        const top = vm.getTop();
        defer vm.setTop(top);
        const source: Source = @fromBackingInt(r.integerField(at, "kind") orelse return r.fail("invalid member kind", .{}));
        const eip712: Eip712 = @fromBackingInt(r.integerField(at, "eip712") orelse return r.fail("invalid EIP-712 type", .{}));
        switch (source) {
            .field => {
                const i = r.integerField(at, "field") orelse 0;
                if (i < 1 or vm.rawGetIndex(params, i) != .table) return r.fail("names no field", .{});
                const field = vm.getTop();
                _ = vm.rawGetField(field, "type");
                const descriptor = vm.getTop();
                switch (try r.kindOf(field)) {
                    .nonce => {
                        if (eip712 != .uint) return r.fail("a nonce is an EIP-712 uint", .{});
                        return .nonce;
                    },
                    .network => return r.networkWord(descriptor, eip712),
                    else => {
                        _ = vm.rawGetIndex(values, i);
                        return r.word(try r.scalar(descriptor, -1), eip712);
                    },
                }
            },
            .value => {
                _ = vm.rawGetField(at, "value");
                const constant: Scalar = switch (eip712) {
                    .string => .{ .text = vm.stringAt(-1) orelse return r.fail("expected a string", .{}) },
                    .uint => .{ .uint = if (vm.isInteger(-1) and vm.toInteger(-1).? >= 0)
                        @intCast(vm.toInteger(-1).?)
                    else
                        return r.fail("expected a non-negative Lua integer", .{}) },
                    .bool => .{ .bool = if (vm.isBoolean(-1)) vm.toBoolean(-1) else return r.fail("expected a boolean", .{}) },
                    .address, .bytes32 => bytes: {
                        const text = vm.stringAt(-1) orelse "";
                        const bytes = try r.scratch.alloc(u8, if (eip712 == .address) 20 else 32);
                        if (text.len != 2 + 2 * bytes.len or hex.decode(text, bytes) == null)
                            return r.fail("expected 0x and {d} hex digits", .{2 * bytes.len});
                        break :bytes .{ .hex = .{ .text = text, .bytes = bytes } };
                    },
                    _ => return r.fail("invalid EIP-712 type", .{}),
                };
                return r.word(constant, eip712);
            },
            .network => return r.networkWord(at, eip712),
            .action_hash => {
                if (eip712 != .bytes32) return r.fail("action_hash is an EIP-712 bytes32", .{});
                return .action_hash;
            },
            _ => return r.fail("invalid member kind", .{}),
        }
    }

    /// The words of a table's mainnet and testnet texts, which are strings.
    fn networkWord(r: *Reader, at: c_int, eip712: Eip712) Error!Word {
        if (eip712 != .string) return r.fail("a network text is an EIP-712 string", .{});
        return .{ .network = .{
            crypto.keccak256(try r.stringField(at, "mainnet", false)),
            crypto.keccak256(try r.stringField(at, "testnet", false)),
        } };
    }

    /// The UTF-8 string at `name` of the table at `at`, copied to scratch
    /// when the op thread reads it after the Lua value may be gone.
    fn stringField(r: *Reader, at: c_int, comptime name: [:0]const u8, copy: bool) Error![]const u8 {
        const vm = r.vm;
        _ = vm.rawGetField(at, name);
        defer vm.pop(1);
        const string = vm.stringAt(-1) orelse return r.fail(name ++ " must be a string", .{});
        if (!std.unicode.utf8ValidateSlice(string)) return r.fail(name ++ " must be UTF-8 text", .{});
        if (!copy) return string;
        const owned = try r.scratch.alloc(u8, string.len);
        @memcpy(owned, string);
        return owned;
    }

    /// Whether field `i` of `fields` is written for `values`: present unless
    /// it is optional and nil or false. A field the Machine fills is always
    /// present; another required field that is nil fails.
    fn isPresent(r: *Reader, fields: c_int, values: c_int, i: usize) Error!bool {
        const vm = r.vm;
        const top = vm.getTop();
        defer vm.setTop(top);
        if (vm.rawGetIndex(fields, @intCast(i)) != .table) return r.fail("invalid field descriptor", .{});
        const field = vm.getTop();
        if (vm.rawGetField(field, "type") != .table) return r.fail("invalid field descriptor", .{});
        switch (try r.kindOf(field)) {
            .nonce, .network => return true,
            else => {},
        }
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
                    switch (try r.kindOf(field)) {
                        .nonce, .network => return r.fail("nonce and network must be top-level fields", .{}),
                        else => {},
                    }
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
                const string = vm.stringAt(at) orelse return r.fail("expected a string", .{});
                if (!std.unicode.utf8ValidateSlice(string)) return r.fail("expected UTF-8 text", .{});
                return .{ .text = string };
            },
            .decimal => return .{ .text = try r.decimal(at) },
            .hex => {
                const bytes = r.integerField(descriptor, "bytes") orelse 0;
                if (bytes < 1 or bytes > 32) return r.fail("invalid hex descriptor width", .{});
                const n: usize = @intCast(bytes);
                const string = vm.stringAt(at) orelse "";
                const decoded = try r.scratch.alloc(u8, n);
                const valid = string.len == 2 + 2 * n and string[0] == '0' and string[1] == 'x' and
                    hex.decode(string, decoded) != null;
                if (!valid) return r.fail("expected 0x and {d} hex digits", .{2 * n});
                return .{ .hex = .{ .text = try hex.encodeAlloc(r.scratch, decoded), .bytes = decoded } };
            },
            .array, .@"struct", .nonce, .network => return r.fail("expected a scalar descriptor", .{}),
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
        const string = vm.stringAt(at).?;
        const point = std.mem.indexOfScalar(u8, string, '.') orelse string.len;
        var whole = string[0..point];
        var fraction: []const u8 = if (point < string.len) string[point + 1 ..] else "";
        const digits = for (string, 0..) |char, i| {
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
            .text => |string| try r.write(msgpack.string(r.out, string)),
            .hex => |h| try r.write(msgpack.string(r.out, h.text)),
        }
    }

    /// A value's EIP-712 word as `eip712`: a string by its hash, a uint and
    /// a bool as numbers, an address left-padded and bytes32 as it is.
    fn word(r: *Reader, scalar_value: Scalar, eip712: Eip712) Error!Word {
        var out: [32]u8 = @splat(0);
        switch (eip712) {
            .string => switch (scalar_value) {
                .text => |string| out = crypto.keccak256(string),
                else => return r.fail("does not fit EIP-712 string", .{}),
            },
            .uint => switch (scalar_value) {
                .uint => |n| std.mem.writeInt(u64, out[24..32], n, .big),
                else => return r.fail("does not fit EIP-712 uint", .{}),
            },
            .bool => switch (scalar_value) {
                .bool => |b| out[31] = @intFromBool(b),
                else => return r.fail("does not fit EIP-712 bool", .{}),
            },
            .address => switch (scalar_value) {
                .hex => |h| if (h.bytes.len == 20) @memcpy(out[12..], h.bytes) else return r.fail("does not fit EIP-712 address", .{}),
                else => return r.fail("does not fit EIP-712 address", .{}),
            },
            .bytes32 => switch (scalar_value) {
                .hex => |h| if (h.bytes.len == 32) @memcpy(&out, h.bytes) else return r.fail("does not fit EIP-712 bytes32", .{}),
                else => return r.fail("does not fit EIP-712 bytes32", .{}),
            },
            _ => return r.fail("invalid EIP-712 type", .{}),
        }
        return .{ .value = out };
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

/// Run `code`, which returns an operation's data, and read it as T.
fn testRead(comptime T: type, vm: Lua, code: [:0]const u8, s: Scratch, message: *ErrorMessage) (Error || error{TestUnexpectedResult})!T {
    try testing.expect(vm.loadString(code) and vm.pcall(0, 1));
    defer vm.pop(1);
    const top = vm.getTop();
    defer testing.expectEqual(top, vm.getTop()) catch @panic("stack changed");
    return T.fromLua(vm, 0, -1, s, message);
}

/// Signed data as lua-lib/hyperliquid/signing.lua's L1 compiles.
const l1_signature =
    \\{ domain = { type = "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)",
    \\    members = { { kind = 2, eip712 = 1, value = "Exchange" }, { kind = 2, eip712 = 1, value = "1" },
    \\      { kind = 2, eip712 = 4, value = 1337 },
    \\      { kind = 2, eip712 = 3, value = "0x0000000000000000000000000000000000000000" } } },
    \\  type = "Agent(string source,bytes32 connectionId)",
    \\  members = { { kind = 3, eip712 = 1, mainnet = "a", testnet = "b" }, { kind = 4, eip712 = 2 } } }
;

// The bytes are the Python SDK's msgpack.packb of the same action.
test "Action: an order as MessagePack, in field order, with its typed data" {
    const vm = Lua.init(&testing.allocator) orelse return error.OutOfMemory;
    defer vm.close();
    var buffer: [8192]u8 = undefined;
    var owner: std.heap.FixedBufferAllocator = .init(&buffer);
    var message: ErrorMessage = .{};
    const action = try testRead(Action, vm,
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
        \\}, values = { { { 0, true, "30000.0", "0.10", false, { { "Gtc" } } } }, "na" },
        \\signature =
    ++ l1_signature ++
        \\ },
        \\{ vault = "0xABABABABABABABABABABABABABABABABABABABAB" }, nonce = 1700000000000 }
    , .init(&owner), &message);
    const expected = "\x83\xa4type\xa5order\xa6orders\x91\x86\xa1a\x00\xa1b\xc3\xa1p\xa530000\xa1s\xa30.1" ++
        "\xa1r\xc2\xa1t\x81\xa5limit\x81\xa3tif\xa3Gtc\xa8grouping\xa2na";
    try testing.expectEqualSlices(u8, expected, action.encoded.msgpack);
    try testing.expectEqual(0, action.encoded.nonces.len);
    try testing.expectEqual(0, action.encoded.networks.len);
    try testing.expectEqual(@as([20]u8, @splat(0xab)), action.vault.?);
    try testing.expectEqual(null, action.expires_after);
    try testing.expectEqual(1700000000000, action.nonce.?);

    const domain = action.signature.domain;
    try testing.expectEqual(crypto.keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"), domain.type_hash);
    try testing.expectEqual(4, domain.words.len);
    try testing.expectEqual(crypto.keccak256("Exchange"), domain.words[0].value);
    try testing.expectEqual(1337, std.mem.readInt(u256, &domain.words[2].value, .big));
    try testing.expectEqual(@as([32]u8, @splat(0)), domain.words[3].value);
    const agent = action.signature.message;
    try testing.expectEqual(crypto.keccak256("Agent(string source,bytes32 connectionId)"), agent.type_hash);
    try testing.expectEqual([2][32]u8{ crypto.keccak256("a"), crypto.keccak256("b") }, agent.words[0].network);
    try testing.expectEqual(Word.action_hash, agent.words[1]);
}

test "Action: network and nonce fields are left for the Machine, and sign as members" {
    const vm = Lua.init(&testing.allocator) orelse return error.OutOfMemory;
    defer vm.close();
    var buffer: [8192]u8 = undefined;
    var owner: std.heap.FixedBufferAllocator = .init(&buffer);
    var message: ErrorMessage = .{};
    const action = try testRead(Action, vm,
        \\return { { prefix = "usdSend", params = {
        \\    { name = "hyperliquidChain", type = { kind = 10, mainnet = "Mainnet", testnet = "Testnet" } },
        \\    { name = "signatureChainId", type = { kind = 4 }, fixed = true, constant = "0x66eee" },
        \\    { name = "amount", type = { kind = 5 } }, { name = "time", type = { kind = 9 } } },
        \\  values = { nil, "0x66eee", "2.50" },
        \\  signature = { domain = { type = "EIP712Domain(uint256 chainId)",
        \\      members = { { kind = 2, eip712 = 4, value = 421614 } } },
        \\    type = "T(string hyperliquidChain,string amount,uint64 time)",
        \\    members = { { kind = 1, eip712 = 1, field = 1 }, { kind = 1, eip712 = 1, field = 3 },
        \\      { kind = 1, eip712 = 4, field = 4 } } } } }
    , .init(&owner), &message);
    // The map counts hyperliquidChain, whose value goes at networks[0].at.
    const before = "\x85\xa4type\xa7usdSend\xb0hyperliquidChain";
    const expected = before ++ "\xb0signatureChainId\xa70x66eee\xa6amount\xa32.5\xa4time" ++
        "\xcf\x00\x00\x00\x00\x00\x00\x00\x00";
    try testing.expectEqualSlices(u8, expected, action.encoded.msgpack);
    try testing.expectEqual(1, action.encoded.networks.len);
    try testing.expectEqual(before.len, action.encoded.networks[0].at);
    try testing.expectEqualStrings("Mainnet", action.encoded.networks[0].text[0]);
    try testing.expectEqualStrings("Testnet", action.encoded.networks[0].text[1]);
    try testing.expectEqualSlices(usize, &.{expected.len - 9}, action.encoded.nonces);

    const words = action.signature.message.words;
    try testing.expectEqual([2][32]u8{ crypto.keccak256("Mainnet"), crypto.keccak256("Testnet") }, words[0].network);
    try testing.expectEqual(crypto.keccak256("2.5"), words[1].value);
    try testing.expectEqual(Word.nonce, words[2]);
    try testing.expectEqual(421614, std.mem.readInt(u256, &action.signature.domain.words[0].value, .big));
    try testing.expectEqual(null, action.nonce);
}

test "Query: a read is its action alone" {
    const vm = Lua.init(&testing.allocator) orelse return error.OutOfMemory;
    defer vm.close();
    var buffer: [4096]u8 = undefined;
    var owner: std.heap.FixedBufferAllocator = .init(&buffer);
    var message: ErrorMessage = .{};
    const query = try testRead(Query, vm,
        \\return { { prefix = "l2Book", params = { { name = "coin", type = { kind = 4 } } }, values = { "BTC" } } }
    , .init(&owner), &message);
    try testing.expectEqualSlices(u8, "\x82\xa4type\xa6l2Book\xa4coin\xa3BTC", query.encoded.msgpack);
}

test "Action and Query: errors name the field path" {
    const cases = [_]struct { query: bool = false, code: [:0]const u8, message: []const u8 }{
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
            \\return { { prefix = "x", params = {}, values = {} } }
            ,
            .message = "hyperliquid.call requires a Call with signed data",
        },
        .{
            .code =
            \\return { { prefix = "x", params = { { name = "a", type = { kind = 2 } } }, values = { 1 },
            \\  signature = { domain = { type = "D()", members = {} }, type = "T(string a)",
            \\    members = { { kind = 1, eip712 = 1, field = 1 } } } } }
            ,
            .message = "signature.members[1]: does not fit EIP-712 string",
        },
        .{
            .code =
            \\return { { prefix = "x", params = {}, values = {},
            \\  signature = { domain = { type = "D()", members = {} }, type = "T()", members = {} } },
            \\  { expires_after = 1700000060000 } }
            ,
            .message = "a target is signed only through action_hash, which this Call's signed data lacks",
        },
        .{
            .code =
            \\return { { prefix = "x", params = {}, values = {},
            \\  signature = { domain = { type = "D()", members = {} }, type = "T()", members = {} } }, nonce = 5 }
            ,
            .message = "nonce must be a time in milliseconds",
        },
        .{
            .query = true,
            .code =
            \\return { { prefix = "x", params = {}, values = {},
            \\  signature = { domain = { type = "D()", members = {} }, type = "T()", members = {} } } }
            ,
            .message = "hyperliquid.info sends no signature, so it takes a Call without signed data",
        },
    };
    for (cases) |case| {
        const vm = Lua.init(&testing.allocator) orelse return error.OutOfMemory;
        defer vm.close();
        var buffer: [8192]u8 = undefined;
        var owner: std.heap.FixedBufferAllocator = .init(&buffer);
        var message: ErrorMessage = .{};
        if (case.query) {
            try testing.expectError(error.OperationFailed, testRead(Query, vm, case.code, .init(&owner), &message));
        } else {
            try testing.expectError(error.OperationFailed, testRead(Action, vm, case.code, .init(&owner), &message));
        }
        try testing.expectEqualStrings(case.message, message.text);
    }
}
