//! Operation inputs and results across the Lua boundary, converted by their
//! Zig type alone, so operations hold no conversion code.
//!
//! `read` takes an operation's input from the `data` field of the Op table
//! Lua yielded. By type:
//!
//! - `void`: the data must be nil.
//! - A type that declares `fromLua(co, op, data, s, message) Failure!T` reads
//!   itself, from the stack indices of the Op table and its data. If it
//!   reads Op.to, it declares `takes_destination = true`.
//! - A type that declares `parse(text: []const u8) ?T`: the data is a string.
//! - Any other struct: the data is a table, read raw field by field by name.
//!   A field is an integer (a Lua integer in range), a bool, `[N]u8` (a
//!   string of exactly N bytes) or `[]const u8` (a string, copied to scratch).
//!
//! Every input but `void` and `fromLua` types declares `expected`, what the
//! data must be, failing as "<operation> requires <expected>", and `invalid`,
//! the message for data of the right Lua type with wrong contents. A table
//! input also declares `lua_class`, the `Class` whose objects it reads; a
//! `fromLua` type without one reads a plain table.
//!
//! `push` hands a result to Lua: a bool, an integer within Lua's range, bytes
//! as a string, or a struct as a table of its fields. A struct that declares
//! `toLua(co, *const T) void` pushes itself, as `Json` does.
//!
//! `readConfig` reads a Machine's settings from config.lua.

const std = @import("std");
const lua = @import("main.zig");
const Error = @import("../Error.zig");
const Scratch = @import("../Scratch.zig");

const Lua = lua.Lua;
const Integer = lua.Integer;

pub const Failure = Error.Failure || Scratch.Error;

/// A Lua class: the module that returns it and its name in that module.
pub const Class = struct {
    module: []const u8,
    name: []const u8,
};

/// What an input of type T is on the Lua side.
pub const Shape = union(enum) {
    none,
    string,
    table,
    object: Class,
};

pub fn shape(comptime T: type) Shape {
    comptime checkInput(T);
    if (T == void) return .none;
    if (@hasDecl(T, "parse")) return .string;
    if (!@hasDecl(T, "lua_class")) return .table;
    return .{ .object = T.lua_class };
}

/// Read the input of operation `name` from the Op table at `op`, leaving the
/// stack as it was. Slices in the result point into `s`.
pub fn read(comptime T: type, name: []const u8, co: Lua, op: c_int, s: Scratch, message: *Error) Failure!T {
    comptime checkInput(T);
    const top = co.getTop();
    defer co.setTop(top);
    const op_index = co.absIndex(op);
    if (!co.checkStack(2)) return message.fail("{s}: Lua stack overflow", .{name});
    _ = co.getField(op_index, "data");
    const data = co.getTop();

    if (T == void) {
        if (!co.isNil(data)) return message.fail("{s} does not accept data", .{name});
        return;
    }
    if (@hasDecl(T, "fromLua")) return T.fromLua(co, op_index, data, s, message);
    if (@hasDecl(T, "parse")) {
        const text = co.stringAt(data) orelse return message.fail("{s} requires " ++ T.expected, .{name});
        return T.parse(text) orelse return message.fail(T.invalid, .{});
    }
    if (!co.isTable(data)) return message.fail("{s} requires " ++ T.expected, .{name});
    var value: T = undefined;
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field_name, Field| {
        _ = co.rawGetField(data, field_name);
        @field(value, field_name) = try readField(Field, co, s) orelse return message.fail(T.invalid, .{});
        co.pop(1);
    }
    return value;
}

/// Read the table at `index` as T, a struct whose fields all have defaults,
/// leaving the stack as it was. A nil field keeps its default, a struct
/// field is a nested table, and any other field is read as `read` reads a
/// table's fields, or is a string as `[:0]const u8`. A failure names the
/// field by its `path`, as "<path>.<field> must be ...". Slices in the
/// result point into `s`.
pub fn readConfig(comptime T: type, comptime path: []const u8, co: Lua, index: c_int, s: Scratch, message: *Error) Failure!T {
    const top = co.getTop();
    defer co.setTop(top);
    const table = co.absIndex(index);
    if (!co.checkStack(2)) return message.fail("{s}: Lua stack overflow", .{path});
    var value: T = .{};
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field_name, Field| {
        const field_path = path ++ "." ++ field_name;
        const kind = co.rawGetField(table, field_name);
        if (kind != .nil) {
            if (@typeInfo(Field) == .@"struct") {
                if (kind != .table) return message.fail("{s} must be a table", .{field_path});
                @field(value, field_name) = try readConfig(Field, field_path, co, -1, s, message);
            } else {
                @field(value, field_name) = try readField(Field, co, s) orelse
                    return message.fail("{s} must be " ++ comptime kindName(Field), .{field_path});
            }
        }
        co.pop(1);
    }
    return value;
}

fn kindName(comptime F: type) []const u8 {
    return switch (@typeInfo(F)) {
        .bool => "a boolean",
        .int => "an integer in range",
        .array, .pointer => "a string",
        else => @compileError(@typeName(F) ++ " cannot be read from Lua"),
    };
}

/// The value on top of the stack as F, or null if it is not one.
fn readField(comptime F: type, co: Lua, s: Scratch) Scratch.Error!?F {
    switch (@typeInfo(F)) {
        .bool => return if (co.isBoolean(-1)) co.toBoolean(-1) else null,
        .int => {
            if (!co.isInteger(-1)) return null;
            return std.math.cast(F, co.toInteger(-1).?);
        },
        .array => |array| {
            const text = co.stringAt(-1) orelse return null;
            if (text.len != array.len) return null;
            return text[0..array.len].*;
        },
        .pointer => {
            const text = co.stringAt(-1) orelse return null;
            if (F == [:0]const u8) {
                const copy = try s.alloc(u8, text.len + 1);
                @memcpy(copy[0..text.len], text);
                copy[text.len] = 0;
                return copy[0..text.len :0];
            }
            const copy = try s.alloc(u8, text.len);
            @memcpy(copy, text);
            return copy;
        },
        else => @compileError(@typeName(F) ++ " cannot be read from Lua"),
    }
}

/// Push `value` onto the stack.
pub fn push(co: Lua, comptime T: type, value: *const T) void {
    switch (@typeInfo(T)) {
        .bool => co.pushBoolean(value.*),
        .int => {
            comptime checkInteger(T);
            co.pushInteger(value.*);
        },
        .array => |array| {
            comptime if (array.child != u8) @compileError(@typeName(T) ++ ": only byte arrays become Lua strings");
            co.pushString(value);
        },
        .pointer => {
            comptime if (T != []const u8) @compileError(@typeName(T) ++ ": only []const u8 becomes a Lua string");
            co.pushString(value.*);
        },
        .@"struct" => |info| {
            if (@hasDecl(T, "toLua")) return T.toLua(co, value);
            co.createTable(0, info.field_names.len);
            inline for (info.field_names, info.field_types) |field_name, Field| {
                push(co, Field, &@field(value.*, field_name));
                co.setField(-2, field_name);
            }
        },
        else => @compileError(@typeName(T) ++ " cannot be pushed to Lua"),
    }
}

/// JSON text, which Lua receives as values: an object becomes a table of
/// its members, an array a list of its elements, a number an integer when
/// it is one in Lua's range and a float otherwise, and null nil, so null
/// leaves a hole in a list. Only `init` makes one, so pushing one that fails
/// is a programmer error.
pub const Json = struct {
    text: []const u8,

    /// The deepest nesting `init` accepts.
    pub const max_depth = 64;

    /// The scanner's memory, which only tracks nesting.
    const scanner_size = 512;

    /// `text` if it is one JSON value nested at most `max_depth` deep.
    pub fn init(text: []const u8) ?Json {
        var buffer: [scanner_size]u8 = undefined;
        var owner: std.heap.FixedBufferAllocator = .init(&buffer);
        var scanner: std.json.Scanner = .initCompleteInput(Scratch.init(&owner).allocator(), text);
        while (true) {
            const token = scanner.next() catch return null;
            if (token == .end_of_document) return .{ .text = text };
            if (scanner.stackHeight() > max_depth) return null;
        }
    }

    pub fn toLua(co: Lua, json: *const Json) void {
        var buffer: [scanner_size]u8 = undefined;
        var owner: std.heap.FixedBufferAllocator = .init(&buffer);
        var scanner: std.json.Scanner = .initCompleteInput(Scratch.init(&owner).allocator(), json.text);
        // A table and a key per level, and a string's pieces.
        co.growStack(2 * max_depth + max_pieces + 8);
        // Per open table: the index of an array's next element, or 0 for an
        // object awaiting a key and -1 for one awaiting the key's value.
        var slots: [max_depth + 1]Integer = undefined;
        var depth: usize = 0;
        // The pieces of the string being read, on top of the stack.
        var pieces: c_int = 0;
        while (true) {
            const token = scanner.next() catch |err| Error.panic("Json.toLua: text that Json.init did not check: {t}", .{err});
            switch (token) {
                .object_begin, .array_begin => {
                    co.createTable(0, 0);
                    depth += 1;
                    slots[depth] = if (token == .array_begin) 1 else 0;
                    continue;
                },
                .object_end, .array_end => depth -= 1,
                .true => co.pushBoolean(true),
                .false => co.pushBoolean(false),
                .null => co.pushNil(),
                .number => |text| {
                    if (std.fmt.parseInt(Integer, text, 10)) |n| co.pushInteger(n) else |_| {
                        co.pushNumber(std.fmt.parseFloat(f64, text) catch unreachable);
                    }
                },
                .partial_string => |piece| {
                    pushPiece(co, piece, &pieces);
                    continue;
                },
                inline .partial_string_escaped_1,
                .partial_string_escaped_2,
                .partial_string_escaped_3,
                .partial_string_escaped_4,
                => |piece| {
                    pushPiece(co, &piece, &pieces);
                    continue;
                },
                .string => |piece| {
                    co.pushString(piece);
                    co.concat(pieces + 1);
                    pieces = 0;
                },
                .end_of_document => return,
                .partial_number, .allocated_number, .allocated_string => unreachable,
            }
            // A value is on top of the stack: put it in its table.
            if (depth == 0) continue;
            switch (slots[depth]) {
                0 => slots[depth] = -1,
                -1 => {
                    co.rawSet(-3);
                    slots[depth] = 0;
                },
                else => |i| {
                    co.rawSetIndex(-2, i);
                    slots[depth] = i + 1;
                },
            }
        }
    }

    /// The most pieces of a string kept on the stack before they are joined.
    const max_pieces = 32;

    fn pushPiece(co: Lua, piece: []const u8, pieces: *c_int) void {
        co.pushString(piece);
        pieces.* += 1;
        if (pieces.* < max_pieces) return;
        co.concat(pieces.*);
        pieces.* = 1;
    }
};

fn checkInteger(comptime T: type) void {
    if (std.math.minInt(T) < std.math.minInt(Integer) or std.math.maxInt(T) > std.math.maxInt(Integer))
        @compileError(@typeName(T) ++ " does not fit a Lua integer");
}

/// Fail at compile time, naming T, unless `read` can read it.
fn checkInput(comptime T: type) void {
    if (T == void) return;
    const name = @typeName(T);
    if (@typeInfo(T) != .@"struct") @compileError(name ++ ": an input is void or a struct");
    if (@hasDecl(T, "fromLua")) return;
    inline for (.{ "expected", "invalid" }) |decl| {
        if (!@hasDecl(T, decl)) @compileError(name ++ " must declare " ++ decl ++ ": []const u8");
    }
    if (@hasDecl(T, "parse")) {
        if (@TypeOf(T.parse) != fn ([]const u8) ?T) @compileError(name ++ ".parse must be fn ([]const u8) ?" ++ name);
        return;
    }
    if (!@hasDecl(T, "lua_class")) @compileError(name ++ " must declare lua_class: Class");
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field_name, Field| switch (@typeInfo(Field)) {
        .bool, .int => {},
        .array => |array| if (array.child != u8) @compileError(name ++ "." ++ field_name ++ ": arrays must be [N]u8"),
        .pointer => if (Field != []const u8) @compileError(name ++ "." ++ field_name ++ ": slices must be []const u8"),
        else => @compileError(name ++ "." ++ field_name ++ ": unsupported field type " ++ @typeName(Field)),
    };
}

const testing = std.testing;

const TestKey = struct {
    bytes: [2]u8,

    pub const expected = "a key";
    pub const invalid = "invalid key";

    pub fn parse(text: []const u8) ?TestKey {
        if (text.len != 2) return null;
        return .{ .bytes = text[0..2].* };
    }
};

const TestObject = struct {
    limit: u32,
    flag: bool,
    fee: [3]u8,
    note: []const u8,

    pub const lua_class: Class = .{ .module = "lua-lib.test", .name = "Test" };
    pub const expected = "a Test object";
    pub const invalid = "invalid Test object";
};

/// Run `code`, which returns an Op table, and read its input as T, with
/// `scratch` as the operation's scratch memory.
fn testRead(comptime T: type, code: [:0]const u8, scratch: []u8, message: *Error) !T {
    const gpa = testing.allocator;
    const vm = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer vm.close();
    if (!vm.loadString(code) or !vm.pcall(0, 1)) return error.LuaFailed;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(scratch);
    const top = vm.getTop();
    defer testing.expectEqual(top, vm.getTop()) catch @panic("read left the stack changed");
    return read(T, "op", vm, -1, .init(&scratch_owner), message);
}

test "read: void takes nil only" {
    var scratch: [64]u8 = undefined;
    var message: Error = .{};
    try testRead(void, "return {}", &scratch, &message);
    try testing.expectError(error.OperationFailed, testRead(void, "return { data = 1 }", &scratch, &message));
    try testing.expectEqualStrings("op does not accept data", message.text);
}

test "read: a parse type reads a string" {
    var scratch: [64]u8 = undefined;
    var message: Error = .{};
    try testing.expectEqual(TestKey{ .bytes = "ab".* }, try testRead(TestKey, "return { data = 'ab' }", &scratch, &message));
    try testing.expectError(error.OperationFailed, testRead(TestKey, "return { data = 12 }", &scratch, &message));
    try testing.expectEqualStrings("op requires a key", message.text);
    try testing.expectError(error.OperationFailed, testRead(TestKey, "return { data = 'abc' }", &scratch, &message));
    try testing.expectEqualStrings("invalid key", message.text);
}

test "read: a struct reads a table by field name" {
    var scratch: [64]u8 = undefined;
    var message: Error = .{};
    const value = try testRead(TestObject, "return { data = { limit = 7, flag = true, fee = 'xyz', note = 'hi' } }", &scratch, &message);
    try testing.expectEqual(7, value.limit);
    try testing.expect(value.flag);
    try testing.expectEqualStrings("xyz", &value.fee);
    try testing.expectEqualStrings("hi", value.note);

    try testing.expectError(error.OperationFailed, testRead(TestObject, "return { data = 'x' }", &scratch, &message));
    try testing.expectEqualStrings("op requires a Test object", message.text);
    const bad = [_][:0]const u8{
        "return { data = { limit = -1, flag = true, fee = 'xyz', note = '' } }",
        "return { data = { limit = 1.5, flag = true, fee = 'xyz', note = '' } }",
        "return { data = { limit = 1, flag = 1, fee = 'xyz', note = '' } }",
        "return { data = { limit = 1, flag = true, fee = 'xy', note = '' } }",
        "return { data = { limit = 1, flag = true, fee = 'xyz' } }",
    };
    for (bad) |code| {
        try testing.expectError(error.OperationFailed, testRead(TestObject, code, &scratch, &message));
        try testing.expectEqualStrings("invalid Test object", message.text);
    }
}

test "push: a struct becomes a table of its fields" {
    const gpa = testing.allocator;
    const vm = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer vm.close();
    const Result = struct { ok: bool, count: i64, id: [2]u8, name: []const u8 };
    const result: Result = .{ .ok = true, .count = -1, .id = "ab".*, .name = "evm" };
    push(vm, Result, &result);
    try testing.expect(vm.isTable(-1));
    _ = vm.rawGetField(-1, "ok");
    try testing.expect(vm.toBoolean(-1));
    _ = vm.rawGetField(-2, "count");
    try testing.expectEqual(-1, vm.toInteger(-1).?);
    _ = vm.rawGetField(-3, "id");
    try testing.expectEqualStrings("ab", vm.stringAt(-1).?);
    _ = vm.rawGetField(-4, "name");
    try testing.expectEqualStrings("evm", vm.stringAt(-1).?);
}

test "readConfig: defaults, nested tables and named failures" {
    const Chain = struct { url: [:0]const u8 = "", retries: u8 = 3 };
    const Config = struct { a: Chain = .{}, b: Chain = .{ .url = "b" } };
    const gpa = testing.allocator;
    const vm = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer vm.close();
    var scratch: [256]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&scratch);
    var message: Error = .{};

    try testing.expect(vm.loadString("return { a = { url = 'http://a', retries = 5 }, other = 1 }") and vm.pcall(0, 1));
    const config = try readConfig(Config, "global_config", vm, -1, .init(&scratch_owner), &message);
    try testing.expectEqualStrings("http://a", config.a.url);
    try testing.expectEqual(0, config.a.url.ptr[config.a.url.len]);
    try testing.expectEqual(5, config.a.retries);
    try testing.expectEqualStrings("b", config.b.url);
    try testing.expectEqual(3, config.b.retries);
    try testing.expectEqual(1, vm.getTop());

    const bad = [_]struct { [:0]const u8, []const u8 }{
        .{ "return { a = 1 }", "global_config.a must be a table" },
        .{ "return { b = { url = 5 } }", "global_config.b.url must be a string" },
        .{ "return { b = { retries = 300 } }", "global_config.b.retries must be an integer in range" },
    };
    for (bad) |case| {
        try testing.expect(vm.loadString(case[0]) and vm.pcall(0, 1));
        try testing.expectError(error.OperationFailed, readConfig(Config, "global_config", vm, -1, .init(&scratch_owner), &message));
        try testing.expectEqualStrings(case[1], message.text);
    }
}

test "shape: what Op.new accepts" {
    try testing.expectEqual(Shape.none, shape(void));
    try testing.expectEqual(Shape.string, shape(TestKey));
    try testing.expectEqualStrings("Test", shape(TestObject).object.name);
}

test "Json: pushed as Lua values" {
    const gpa = testing.allocator;
    const vm = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer vm.close();
    vm.openLibs();
    const json = Json.init(
        \\ {"a": [1, -2, 3.5, true, null, "x"], "b": {"c\n\u00e9": "d\"e\u20ac"}, "big": 18446744073709551616,
        \\  "e": [], "f": {}, "g": "\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t\t"}
    ).?;
    push(vm, Json, &json);
    vm.setGlobal("v");
    try testing.expectEqual(0, vm.getTop());
    try testing.expect(vm.loadString(
        \\assert(v.a[1] == 1 and math.type(v.a[1]) == "integer" and v.a[2] == -2)
        \\assert(v.a[3] == 3.5 and v.a[4] == true and v.a[5] == nil and v.a[6] == "x")
        \\assert(v.b["c\n\u{e9}"] == "d\"e\u{20ac}")
        \\assert(math.type(v.big) == "float" and v.big == 2^64)
        \\assert(next(v.e) == nil and next(v.f) == nil)
        \\assert(v.g == string.rep("\t", 40))
    ) and vm.pcall(0, 0));

    const one = Json.init("7").?;
    push(vm, Json, &one);
    try testing.expectEqual(7, vm.toInteger(-1).?);
}

test "Json: init takes one JSON value, nested at most max_depth deep" {
    try testing.expectEqual(null, Json.init("{\"a\":1"));
    try testing.expectEqual(null, Json.init("1 2"));
    try testing.expectEqual(null, Json.init(""));
    const deepest = @as([64]u8, @splat('[')) ++ @as([64]u8, @splat(']'));
    try testing.expect(Json.init(&deepest) != null);
    const deeper = @as([65]u8, @splat('[')) ++ @as([65]u8, @splat(']'));
    try testing.expectEqual(null, Json.init(&deeper));
}
