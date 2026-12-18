//! The OS keychain (macOS Security, Linux Secret Service): secret strings
//! stored by service and account. Keychain access only: no files,
//! subprocesses or storage fallback.

const std = @import("std");
const builtin = @import("builtin");
const extension = @import("extensions.zig");
const kernel = extension.kernel;

const Lua = extension.Lua;

pub const functions = .{
    .store = store,
    .load = load,
    .delete = delete,
    .list = list,
};

/// The longest account name `list` returns.
const max_account = 255;

/// store(service, account, value): store or replace the value; whether it
/// succeeded.
fn store(l: Lua) extension.Error!c_int {
    try keychain.request(l, .store, l.checkString(1), l.checkString(2), l.checkString(3));
    return 1;
}

/// load(service, account): the value, or nil.
fn load(l: Lua) extension.Error!c_int {
    try keychain.request(l, .load, l.checkString(1), l.checkString(2), null);
    return 1;
}

/// delete(service, account): whether a value was deleted.
fn delete(l: Lua) extension.Error!c_int {
    try keychain.request(l, .delete, l.checkString(1), l.checkString(2), null);
    return 1;
}

/// list(service): a table of the service's accounts.
fn list(l: Lua) extension.Error!c_int {
    try keychain.request(l, .list, l.checkString(1), null, null);
    return 1;
}

const Action = enum { store, load, delete, list };

/// Each keychain pushes one result, or fails.
const keychain = switch (builtin.os.tag) {
    .macos => macos_keychain,
    .linux => linux_keychain,
    else => @compileError("the keychain supports only macOS and Linux"),
};

/// Generic password items of the Security framework, by service and
/// account.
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

    fn request(l: Lua, action: Action, service: [:0]const u8, account: ?[:0]const u8, value: ?[:0]const u8) extension.Error!void {
        const query = newDictionary();
        defer CFRelease(query);
        CFDictionarySetValue(query, kSecClass, kSecClassGenericPassword);
        setString(query, kSecAttrService, service);
        if (account) |name| setString(query, kSecAttrAccount, name);

        var result: ?Ref = null;
        defer if (result) |object| CFRelease(object);
        var status: i32 = undefined;
        switch (action) {
            .store => {
                const bytes = value.?;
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
                        var buffer: [max_account + 1]u8 = undefined;
                        const name = CFDictionaryGetValue(item, kSecAttrAccount) orelse {
                            status = decode_failed;
                            break;
                        };
                        if (CFStringGetCString(name, &buffer, buffer.len, utf8) == 0) {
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

/// Secret Service items (libsecret) in the default collection, of a schema
/// named after the service, with the account as the "account" attribute.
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

    fn schemaOf(service: [:0]const u8) Schema {
        var attributes: [32]SchemaAttribute = @splat(.{ .name = null, .type = 0 });
        attributes[0] = .{ .name = "account", .type = 0 }; // SECRET_SCHEMA_ATTRIBUTE_STRING
        return .{ .name = service, .flags = 0, .attributes = attributes }; // SECRET_SCHEMA_NONE
    }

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

    fn request(l: Lua, action: Action, service: [:0]const u8, account: ?[:0]const u8, value: ?[:0]const u8) extension.Error!void {
        const schema = schemaOf(service);
        var err: ?*GError = null;
        defer if (err) |e| g_error_free(e);
        var locked = false;

        if (action == .store) {
            // A matching account is replaced in the persistent default collection.
            const stored = secret_password_store_sync(&schema, "default", service, value.?, null, &err, @as([*:0]const u8, "account"), account.?.ptr, @as(?*anyopaque, null));
            l.pushBoolean(stored != 0);
        } else {
            const attributes = secret_attributes_build(&schema, @as(?*anyopaque, null)).?;
            if (account) |name| _ = g_hash_table_insert(attributes, g_strdup("account"), g_strdup(name));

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
            while (node) |entry| : (node = entry.next) {
                if (err != null) break;
                const item: *SecretItem = @ptrCast(entry.data.?);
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
                        if (g_hash_table_lookup(item_attributes, "account")) |name| {
                            count += 1;
                            l.pushString(std.mem.span(name));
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
                        const secret_bytes = secret_value_get(secret, &size);
                        l.pop(1);
                        l.pushString(secret_bytes[0..size]);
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

test "keychain: argument errors" {
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "error: test:1: bad argument #3 to 'store' (string expected, got no value)",
        try extension.testRun(@This(), "return native.store('org.stx.test', 'a')", &out),
    );
    try std.testing.expectEqualStrings(
        "error: test:1: bad argument #1 to 'list' (string expected, got no value)",
        try extension.testRun(@This(), "return native.list()", &out),
    );
}
