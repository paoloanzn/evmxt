//! Native helpers for lua-lib/wallet.lua: key derivation and the OS keychain
//! (macOS Security, Linux Secret Service). Keychain access only: no files,
//! subprocesses or storage fallback.

const std = @import("std");
const builtin = @import("builtin");
const extension = @import("extensions.zig");
const kernel = extension.kernel;
const crypto = kernel.crypto;
const eth = kernel.evm.eth;
const hex = kernel.hex;

const Lua = extension.Lua;

pub const functions = .{
    .derive = derive,
    .request = request,
};

/// derive(private_key): the public key (64 bytes, without the 0x04 marker)
/// and the address of a "0x" + 64 hex digit private key, as lowercase 0x hex.
fn derive(l: Lua) extension.Error!c_int {
    const text = l.checkString(1);
    var key: eth.PrivateKey = undefined;
    defer key.wipe();
    if (text.len != 66 or text[0] != '0' or text[1] != 'x' or hex.decode(text, &key.bytes) == null)
        return invalidKey(l);

    // A context per call, on the stack: derive is rare and the context small.
    var region: [1024]u8 align(16) = undefined;
    var static_owner: std.heap.FixedBufferAllocator = .init(&region);
    var seed: [32]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&seed);
    const secp = crypto.Secp256k1.init(.init(&static_owner), &seed) catch return invalidKey(l);
    defer secp.deinit();

    const public_key = secp.publicKey(&key) orelse return invalidKey(l);
    l.pushString(&hex.encode(64, &public_key));
    l.pushString(&hex.encode(20, &eth.address(&public_key)));
    return 2;
}

fn invalidKey(l: Lua) extension.Error {
    return extension.fail(l, "Invalid private key or unavailable crypto provider", .{});
}

const Action = enum { store, load, delete, list };

/// request(action, address, payload): one keychain action on this
/// application's entries, keyed by address. store and delete return whether
/// they succeeded, load the payload or nil, list a table of addresses.
fn request(l: Lua) extension.Error!c_int {
    const action = l.checkOption(1, Action);
    const address = if (action != .list) l.checkString(2) else null;
    const payload = if (action == .store) l.checkString(3) else null;
    try keychain.request(l, action, address, payload);
    return 1;
}

/// Each keychain pushes one result, or fails.
const keychain = switch (builtin.os.tag) {
    .macos => macos_keychain,
    .linux => linux_keychain,
    else => @compileError("wallet storage supports only macOS and Linux"),
};

const service = "org.evmxt.wallet";

/// Generic password items of the Security framework, with `service` as the
/// service and the address as the account.
const macos_keychain = struct {
    /// Any Core Foundation object.
    const Ref = *const anyopaque;

    const DictionaryKeyCallBacks = extern struct {
        version: isize,
        retain: ?*const anyopaque,
        release: ?*const anyopaque,
        copy_description: ?*const anyopaque,
        equal: ?*const anyopaque,
        hash: ?*const anyopaque,
    };
    const DictionaryValueCallBacks = extern struct {
        version: isize,
        retain: ?*const anyopaque,
        release: ?*const anyopaque,
        copy_description: ?*const anyopaque,
        equal: ?*const anyopaque,
    };

    const utf8: u32 = 0x08000100; // kCFStringEncodingUTF8
    const success: i32 = 0; // errSecSuccess
    const item_not_found: i32 = -25300; // errSecItemNotFound
    const decode_failed: i32 = -26275; // errSecDecode

    extern const kCFTypeDictionaryKeyCallBacks: DictionaryKeyCallBacks;
    extern const kCFTypeDictionaryValueCallBacks: DictionaryValueCallBacks;
    extern const kCFBooleanTrue: Ref;
    extern const kSecClass: Ref;
    extern const kSecClassGenericPassword: Ref;
    extern const kSecAttrService: Ref;
    extern const kSecAttrAccount: Ref;
    extern const kSecValueData: Ref;
    extern const kSecReturnAttributes: Ref;
    extern const kSecReturnData: Ref;
    extern const kSecMatchLimit: Ref;
    extern const kSecMatchLimitAll: Ref;
    extern const kSecMatchLimitOne: Ref;

    extern fn CFRelease(object: Ref) void;
    extern fn CFDictionaryCreateMutable(allocator: ?Ref, capacity: isize, keys: *const DictionaryKeyCallBacks, values: *const DictionaryValueCallBacks) ?Ref;
    extern fn CFDictionarySetValue(dictionary: Ref, key: Ref, value: Ref) void;
    extern fn CFDictionaryGetValue(dictionary: Ref, key: Ref) ?Ref;
    extern fn CFStringCreateWithCString(allocator: ?Ref, text: [*:0]const u8, encoding: u32) ?Ref;
    extern fn CFStringGetCString(string: Ref, buffer: [*]u8, size: isize, encoding: u32) u8;
    extern fn CFDataCreate(allocator: ?Ref, bytes: [*]const u8, length: isize) ?Ref;
    extern fn CFDataGetBytePtr(data: Ref) [*]const u8;
    extern fn CFDataGetLength(data: Ref) isize;
    extern fn CFArrayGetCount(array: Ref) isize;
    extern fn CFArrayGetValueAtIndex(array: Ref, index: isize) Ref;
    extern fn SecItemAdd(attributes: Ref, result: ?*?Ref) i32;
    extern fn SecItemUpdate(query: Ref, attributes: Ref) i32;
    extern fn SecItemDelete(query: Ref) i32;
    extern fn SecItemCopyMatching(query: Ref, result: *?Ref) i32;

    fn request(l: Lua, action: Action, address: ?[:0]const u8, payload: ?[:0]const u8) extension.Error!void {
        const query = newDictionary();
        defer CFRelease(query);
        CFDictionarySetValue(query, kSecClass, kSecClassGenericPassword);
        setString(query, kSecAttrService, service);
        if (address) |account| setString(query, kSecAttrAccount, account);

        var result: ?Ref = null;
        defer if (result) |object| CFRelease(object);
        var status: i32 = undefined;
        switch (action) {
            .store => {
                const bytes = std.mem.sliceTo(payload.?, 0);
                const data = CFDataCreate(null, bytes.ptr, @intCast(bytes.len)).?;
                defer CFRelease(data);
                const update = newDictionary();
                defer CFRelease(update);
                CFDictionarySetValue(update, kSecValueData, data);

                // Replace the existing secret, or create an entry if none exists.
                status = SecItemUpdate(query, update);
                if (status == item_not_found) {
                    CFDictionarySetValue(query, kSecValueData, data);
                    status = SecItemAdd(query, null);
                }
                l.pushBoolean(status == success);
            },
            .delete => {
                status = SecItemDelete(query);
                l.pushBoolean(status == success);
            },
            .load => {
                CFDictionarySetValue(query, kSecReturnData, kCFBooleanTrue);
                CFDictionarySetValue(query, kSecMatchLimit, kSecMatchLimitOne);
                status = SecItemCopyMatching(query, &result);
                if (status == success) {
                    const data = result.?;
                    l.pushString(CFDataGetBytePtr(data)[0..@intCast(CFDataGetLength(data))]);
                } else {
                    l.pushNil();
                }
            },
            .list => {
                CFDictionarySetValue(query, kSecReturnAttributes, kCFBooleanTrue);
                CFDictionarySetValue(query, kSecMatchLimit, kSecMatchLimitAll);
                status = SecItemCopyMatching(query, &result);
                l.createTable(0, 0);
                if (status == success) {
                    const items = result.?;
                    var i: isize = 0;
                    while (i < CFArrayGetCount(items)) : (i += 1) {
                        const item = CFArrayGetValueAtIndex(items, i);
                        var buffer: [43]u8 = undefined;
                        const account = CFDictionaryGetValue(item, kSecAttrAccount) orelse {
                            status = decode_failed;
                            break;
                        };
                        if (CFStringGetCString(account, &buffer, buffer.len, utf8) == 0) {
                            status = decode_failed;
                            break;
                        }
                        l.pushString(std.mem.sliceTo(&buffer, 0));
                        l.rawSetIndex(-2, i + 1);
                    }
                }
            },
        }
        if (status != success and status != item_not_found)
            return extension.fail(l, "macOS keychain operation failed ({d})", .{status});
    }

    fn newDictionary() Ref {
        return CFDictionaryCreateMutable(null, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks).?;
    }

    fn setString(dictionary: Ref, key: Ref, value: [:0]const u8) void {
        const string = CFStringCreateWithCString(null, value, utf8).?;
        defer CFRelease(string);
        CFDictionarySetValue(dictionary, key, string);
    }
};

/// Secret Service items (libsecret) of the `service` schema, with the address
/// as the "address" attribute, in the default collection.
const linux_keychain = struct {
    const GError = opaque {};
    const GHashTable = opaque {};
    const GList = extern struct { data: ?*anyopaque, next: ?*GList, prev: ?*GList };
    const SecretItem = opaque {};
    const SecretValue = opaque {};

    const SchemaAttribute = extern struct { name: ?[*:0]const u8, type: c_int };
    const Schema = extern struct {
        name: [*:0]const u8,
        flags: c_int,
        attributes: [32]SchemaAttribute,
        reserved: c_int = 0,
        reserved1: ?*anyopaque = null,
        reserved2: ?*anyopaque = null,
        reserved3: ?*anyopaque = null,
        reserved4: ?*anyopaque = null,
        reserved5: ?*anyopaque = null,
        reserved6: ?*anyopaque = null,
        reserved7: ?*anyopaque = null,
    };

    const schema: Schema = .{
        .name = service,
        .flags = 0, // SECRET_SCHEMA_NONE
        .attributes = blk: {
            var attributes: [32]SchemaAttribute = @splat(.{ .name = null, .type = 0 });
            attributes[0] = .{ .name = "address", .type = 0 }; // SECRET_SCHEMA_ATTRIBUTE_STRING
            break :blk attributes;
        },
    };

    // SECRET_SEARCH_ALL | SECRET_SEARCH_UNLOCK | SECRET_SEARCH_LOAD_SECRETS
    const search_flags: c_int = 1 << 1 | 1 << 2 | 1 << 3;

    extern fn secret_password_store_sync(schema: *const Schema, collection: [*:0]const u8, label: [*:0]const u8, password: [*:0]const u8, cancellable: ?*anyopaque, err: *?*GError, ...) c_int;
    extern fn secret_attributes_build(schema: *const Schema, ...) ?*GHashTable;
    extern fn secret_service_search_sync(service: ?*anyopaque, schema: *const Schema, attributes: *GHashTable, flags: c_int, cancellable: ?*anyopaque, err: *?*GError) ?*GList;
    extern fn secret_item_get_secret(item: *SecretItem) ?*SecretValue;
    extern fn secret_item_get_attributes(item: *SecretItem) *GHashTable;
    extern fn secret_item_delete_sync(item: *SecretItem, cancellable: ?*anyopaque, err: *?*GError) c_int;
    extern fn secret_value_get(value: *SecretValue, length: *usize) [*]const u8;
    extern fn secret_value_unref(value: *SecretValue) void;
    extern fn g_hash_table_insert(table: *GHashTable, key: ?*anyopaque, value: ?*anyopaque) c_int;
    extern fn g_hash_table_lookup(table: *GHashTable, key: *const anyopaque) ?[*:0]const u8;
    extern fn g_hash_table_unref(table: *GHashTable) void;
    extern fn g_strdup(text: [*:0]const u8) ?*anyopaque;
    extern fn g_object_unref(object: ?*anyopaque) callconv(.c) void;
    extern fn g_list_free_full(list: ?*GList, free: *const fn (?*anyopaque) callconv(.c) void) void;
    extern fn g_error_free(err: *GError) void;

    fn request(l: Lua, action: Action, address: ?[:0]const u8, payload: ?[:0]const u8) extension.Error!void {
        var err: ?*GError = null;
        defer if (err) |e| g_error_free(e);
        var locked = false;

        if (action == .store) {
            // Matching addresses are replaced in the persistent default collection.
            const stored = secret_password_store_sync(&schema, "default", "evmxt wallet", payload.?, null, &err, @as([*:0]const u8, "address"), address.?.ptr, @as(?*anyopaque, null));
            l.pushBoolean(stored != 0);
        } else {
            const attributes = secret_attributes_build(&schema, @as(?*anyopaque, null)).?;
            if (address) |value| _ = g_hash_table_insert(attributes, g_strdup("address"), g_strdup(value));

            // Request access for reads and deletes, including locked entries.
            const items = secret_service_search_sync(null, &schema, attributes, search_flags, null, &err);
            g_hash_table_unref(attributes);
            defer g_list_free_full(items, &g_object_unref);

            // Start with the result to return when no entry matches.
            switch (action) {
                .list => l.createTable(0, 0),
                .delete => l.pushBoolean(false),
                .load, .store => l.pushNil(),
            }
            var count: kernel.lua.Integer = 0;
            var node = items;
            while (node) |list| : (node = list.next) {
                if (err != null) break;
                const item: *SecretItem = @ptrCast(list.data.?);
                // A search can succeed even when the user declines to unlock an item.
                const secret = secret_item_get_secret(item) orelse {
                    locked = true;
                    break;
                };
                defer secret_value_unref(secret);
                switch (action) {
                    .list => {
                        const item_attributes = secret_item_get_attributes(item);
                        defer g_hash_table_unref(item_attributes);
                        if (g_hash_table_lookup(item_attributes, "address")) |account| {
                            count += 1;
                            l.pushString(std.mem.span(account));
                            l.rawSetIndex(-2, count);
                        }
                    },
                    .delete => {
                        const removed = secret_item_delete_sync(item, null, &err);
                        l.pop(1);
                        l.pushBoolean(removed != 0);
                    },
                    .load => {
                        var size: usize = 0;
                        const value = secret_value_get(secret, &size);
                        l.pop(1);
                        l.pushString(value[0..size]);
                        break;
                    },
                    .store => unreachable,
                }
            }
        }
        if (err != null or locked)
            return extension.fail(l, "Linux keychain operation failed: Secret Service unavailable or access denied", .{});
    }
};

test "derive: public key and address of a known key" {
    var out: [256]u8 = undefined;
    const code =
        \\local public_key, address = native.derive("0x4c0883a69102937d6231471b5dbb6204fe5129617082792ae468d01a3f362318")
        \\return #public_key .. " " .. address
    ;
    try std.testing.expectEqualStrings("130 0x2c7536e3605d9c16a7a3d7b1898e529396a65c23", try extension.testRun(@This(), code, &out));
}

test "derive: invalid keys" {
    var out: [256]u8 = undefined;
    const message = "error: test:1: Invalid private key or unavailable crypto provider";
    const calls = [_][:0]const u8{
        "return native.derive('0x' .. ('00'):rep(32))",
        "return native.derive('0x' .. ('ff'):rep(32))",
        "return native.derive('0X' .. ('11'):rep(32))",
        "return native.derive('0x' .. ('11'):rep(31))",
        "return native.derive('0x' .. ('11'):rep(31) .. '1g')",
        "return native.derive('0x' .. ('11'):rep(32) .. '\\0')",
    };
    for (calls) |code| {
        try std.testing.expectEqualStrings(message, try extension.testRun(@This(), code, &out));
    }
}

test "request: argument errors" {
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "error: test:1: bad argument #1 to 'request' (invalid option 'save')",
        try extension.testRun(@This(), "return native.request('save', '0x00')", &out),
    );
    try std.testing.expectEqualStrings(
        "error: test:1: bad argument #3 to 'request' (string expected, got no value)",
        try extension.testRun(@This(), "return native.request('store', '0x00')", &out),
    );
}
