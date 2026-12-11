//! Typed values that outlive a single operation, one slot per key.
//!
//! A key is a type made by `Key`: a value type, a name and options. Code
//! that shares a value shares the key's declaration, so the value has one
//! slot whoever reads or writes it. `Store` takes its keys at compile time
//! and lays the slots out as struct fields: every access is a field at a
//! fixed offset, with no lookup and no hashing.
//!
//! Values are plain data, stored by copy: no pointers and no `deinit`. A key
//! is empty until a `put`, unless it declares a default, and then it is
//! never empty. A secret key's bytes are zeroed whenever the store lets go
//! of them: on `put`, `remove` and `deinit`.
//!
//! A Store has no locks: one thread owns it.

const std = @import("std");

/// How a key's slot behaves. `T` is the key's value type.
pub fn Options(comptime T: type) type {
    return struct {
        /// The value before any `put` and after `remove`. A key with a
        /// default is never empty, so `get` and `ptr` return it unwrapped.
        default: ?T = null,
        /// Zero the value's bytes whenever the store lets go of them. `get`
        /// refuses secret keys, so that no copy leaves the store: use `ptr`.
        secret: bool = false,
    };
}

/// A key for values of type `T`. Declare each key once, under a name that
/// starts with its owner (`evm.nonce`), and import that declaration
/// wherever the value is used.
pub fn Key(comptime T: type, comptime key_name: [:0]const u8, comptime options: Options(T)) type {
    if (key_name.len == 0) @compileError("a store key needs a name");
    if (@typeInfo(T) == .optional)
        @compileError("store key \"" ++ key_name ++ "\": a key is already empty until set, so use " ++
            @typeName(@typeInfo(T).optional.child) ++ " instead of " ++ @typeName(T));
    checkPlainData(T, key_name);

    return struct {
        pub const Value = T;
        pub const name = key_name;
        pub const default: ?T = options.default;
        pub const secret = options.secret;
        /// Marks this type as a key: see `isKey`.
        pub const store_key = KeyTag;
    };
}

const KeyTag = opaque {};

fn isKey(comptime K: type) bool {
    return @typeInfo(K) == .@"struct" and @hasDecl(K, "store_key") and
        @TypeOf(K.store_key) == type and K.store_key == KeyTag;
}

/// Reject a value the store could not own by copy: a pointer, or a value
/// with a `deinit` to call.
fn checkPlainData(comptime T: type, comptime key_name: []const u8) void {
    const refuse = "store key \"" ++ key_name ++ "\": " ++ @typeName(T);
    switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => {},
        .array => |array| checkPlainData(array.child, key_name),
        .vector => |vector| checkPlainData(vector.child, key_name),
        .optional => |optional| checkPlainData(optional.child, key_name),
        .@"struct" => |info| {
            if (@hasDecl(T, "deinit")) @compileError(refuse ++ " has a deinit, and store values are plain data");
            for (info.field_types) |Field| checkPlainData(Field, key_name);
        },
        .@"union" => |info| {
            if (@hasDecl(T, "deinit")) @compileError(refuse ++ " has a deinit, and store values are plain data");
            for (info.field_types) |Field| checkPlainData(Field, key_name);
        },
        .pointer => @compileError(refuse ++ " is a pointer, and the store does not own what it points at"),
        else => @compileError(refuse ++ " is not plain data"),
    }
}

/// A store with a slot for each key in `entries`, a tuple whose items are
/// keys or namespaces of keys (structs whose public declarations are all
/// keys). A key listed twice gets one slot; two keys with one name do not
/// compile.
pub fn Store(comptime entries: anytype) type {
    const all = collect(entries);

    return struct {
        slots: Slots(all) = .{},

        const Self = @This();

        /// Every key, in the order `entries` lists them.
        pub const keys: []const type = all;

        /// Every key empty or at its default.
        pub const empty: Self = .{};

        /// The value, or null while the key is empty.
        pub fn get(s: *const Self, comptime K: type) Slot(Checked(K)) {
            if (K.secret) @compileError("store key \"" ++ K.name ++ "\" is secret: use ptr, so that no copy leaves the store");
            return @field(s.slots, slotName(K));
        }

        /// The value in place, or null while the key is empty.
        pub fn ptr(s: *Self, comptime K: type) if (Checked(K).default == null) ?*K.Value else *K.Value {
            const slot = &@field(s.slots, slotName(K));
            return if (K.default != null) slot else if (slot.*) |*value| value else null;
        }

        /// Whether the key holds a value. A key with a default always does.
        pub fn has(s: *const Self, comptime K: type) bool {
            return if (K.default != null) true else @field(s.slots, slotName(K)) != null;
        }

        /// Replace the key's value. The store zeroes a secret's old bytes,
        /// not the caller's copy of the new ones.
        pub fn put(s: *Self, comptime K: type, value: Checked(K).Value) void {
            const slot = &@field(s.slots, slotName(K));
            if (K.secret) std.crypto.secureZero(u8, std.mem.asBytes(slot));
            slot.* = value;
        }

        /// Empty the key, or restore its default.
        pub fn remove(s: *Self, comptime K: type) void {
            const slot = &@field(s.slots, slotName(K));
            if (K.secret) std.crypto.secureZero(u8, std.mem.asBytes(slot));
            slot.* = initial(K);
        }

        /// Zero every secret, and empty its key or restore its default.
        /// Other keys keep their values.
        pub fn deinit(s: *Self) void {
            inline for (all) |K| {
                if (K.secret) s.remove(K);
            }
        }

        /// The key's field.
        fn slotName(comptime K: type) [:0]const u8 {
            return Checked(K).name;
        }

        /// K, or a compile error naming it when this store has no slot for
        /// it. Signatures go through it, so that the error comes first.
        fn Checked(comptime K: type) type {
            if (!isKey(K)) @compileError(@typeName(K) ++ " is not a store key: declare it with Key");
            for (all) |Known| if (Known == K) return K;
            @compileError("store key \"" ++ K.name ++ "\" is not in this store");
        }
    };
}

/// What a key's field holds: the value itself when the key has a default,
/// otherwise an optional that is null while the key is empty.
fn Slot(comptime K: type) type {
    return if (K.default == null) ?K.Value else K.Value;
}

fn initial(comptime K: type) Slot(K) {
    return if (K.default) |value| value else null;
}

/// The keys of `entries`, each once, with no two sharing a name.
fn collect(comptime entries: anytype) []const type {
    comptime {
        var keys: []const type = &.{};
        for (entries) |entry| {
            if (@TypeOf(entry) != type) @compileError("Store entries are keys or namespaces of keys, not " ++ @typeName(@TypeOf(entry)));
            if (isKey(entry)) {
                keys = add(keys, entry);
            } else if (@typeInfo(entry) == .@"struct") {
                for (@typeInfo(entry).@"struct".decl_names) |decl| {
                    const K = @field(entry, decl);
                    if (@TypeOf(K) != type or !isKey(K))
                        @compileError(@typeName(entry) ++ "." ++ decl ++ " is not a store key: a namespace of keys holds only keys");
                    keys = add(keys, K);
                }
            } else {
                @compileError(@typeName(entry) ++ " is neither a store key nor a namespace of keys");
            }
        }
        const result = keys[0..keys.len].*;
        return &result;
    }
}

fn add(comptime keys: []const type, comptime K: type) []const type {
    for (keys) |Known| {
        if (Known == K) return keys;
        if (std.mem.eql(u8, Known.name, K.name))
            @compileError("two store keys are named \"" ++ K.name ++ "\": declare it once and import it");
    }
    return keys ++ .{K};
}

fn Slots(comptime keys: []const type) type {
    var names: [keys.len][:0]const u8 = undefined;
    var types: [keys.len]type = undefined;
    var attrs: [keys.len]std.builtin.Type.Struct.FieldAttributes = undefined;
    for (keys, &names, &types, &attrs) |K, *name, *T, *attr| {
        const value: Slot(K) = initial(K);
        name.* = K.name;
        T.* = Slot(K);
        attr.* = .{ .default_value_ptr = &value };
    }
    return @Struct(.auto, null, &names, &types, &attrs);
}

const testing = std.testing;

const Account = struct {
    id: [20]u8,
    balance: u64,
};

const test_keys = struct {
    pub const nonce = Key(u64, "test.nonce", .{});
    pub const limit = Key(u32, "test.limit", .{ .default = 21_000 });
    pub const account = Key(Account, "test.account", .{});
    pub const secret = Key([32]u8, "test.secret", .{ .secret = true });
    pub const pin = Key(u32, "test.pin", .{ .default = 1234, .secret = true });
};

const TestStore = Store(.{test_keys});

test "Store: empty keys and defaults" {
    const s: TestStore = .empty;
    try testing.expectEqual(null, s.get(test_keys.nonce));
    try testing.expectEqual(21_000, s.get(test_keys.limit));
    try testing.expect(!s.has(test_keys.nonce));
    try testing.expect(s.has(test_keys.limit));
}

test "Store: put, get and remove" {
    var s: TestStore = .empty;
    s.put(test_keys.nonce, 7);
    s.put(test_keys.limit, 50_000);
    try testing.expectEqual(7, s.get(test_keys.nonce));
    try testing.expectEqual(50_000, s.get(test_keys.limit));
    try testing.expect(s.has(test_keys.nonce));

    s.remove(test_keys.nonce);
    s.remove(test_keys.limit);
    try testing.expectEqual(null, s.get(test_keys.nonce));
    try testing.expectEqual(21_000, s.get(test_keys.limit));
}

test "Store: ptr changes the value in place" {
    var s: TestStore = .empty;
    try testing.expectEqual(null, s.ptr(test_keys.account));
    s.put(test_keys.account, .{ .id = @splat(1), .balance = 10 });
    s.ptr(test_keys.account).?.balance += 5;
    try testing.expectEqual(15, s.get(test_keys.account).?.balance);

    s.ptr(test_keys.limit).* = 1;
    try testing.expectEqual(1, s.get(test_keys.limit));
}

test "Store: secrets are zeroed when the store lets go of them" {
    var s: TestStore = .empty;
    const slot = std.mem.asBytes(&s.slots.@"test.secret");

    s.put(test_keys.secret, @splat(0xab));
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0xab)), s.ptr(test_keys.secret).?);
    s.remove(test_keys.secret);
    try testing.expectEqual(null, s.ptr(test_keys.secret));
    try testing.expect(std.mem.indexOfScalar(u8, slot, 0xab) == null);

    s.put(test_keys.pin, 0xabab_abab);
    s.remove(test_keys.pin);
    try testing.expectEqual(1234, s.ptr(test_keys.pin).*);

    s.put(test_keys.secret, @splat(0xcd));
    s.deinit();
    try testing.expect(std.mem.indexOfScalar(u8, slot, 0xcd) == null);
}

test "Store: entries are keys or namespaces, each key once" {
    const S = Store(.{ test_keys.nonce, test_keys, test_keys.nonce });
    try testing.expectEqual(5, S.keys.len);
    try testing.expectEqual(test_keys.nonce, S.keys[0]);

    const Small = Store(.{test_keys.nonce});
    try testing.expectEqual(1, Small.keys.len);
}

test "Store: a slot is its value, plus a flag when the key can be empty" {
    try testing.expectEqual(@sizeOf(?u64), @sizeOf(Store(.{test_keys.nonce})));
    try testing.expectEqual(@sizeOf(u32), @sizeOf(Store(.{test_keys.limit})));
    try testing.expectEqual(0, @sizeOf(Store(.{})));
}
