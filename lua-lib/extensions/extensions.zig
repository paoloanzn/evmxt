//! Native Lua extensions for lua-lib and plugins. `zig build` builds them into
//! lua-lib/extensions/extensions.so, which Lua code opens with package.loadlib.
//! They run inside stx and call its Lua: stx exports the Lua API, and this
//! library leaves those symbols for stx to provide.
//!
//! An extension is a primitive that Lua cannot do well itself (a hash, a
//! curve, wide integers, the OS keychain, a compiled view), named after
//! what it does and not after who calls it. What a caller builds from
//! primitives (a selector, an address, a price formula) is Lua.
//!
//! Every extension follows the same rules:
//!
//! - It is one file, `<name>.zig`, listed in `extensions` below. Lua opens it
//!   with `package.loadlib(path, "luaopen_<name>_native")`, which returns a
//!   table of its functions.
//! - The file's `pub const functions` maps each Lua name to a `Function`. A
//!   Function reads its arguments from the Lua stack, pushes its results and
//!   returns how many it pushed.
//! - An extension whose values have methods also declares `pub const
//!   metatables`, mapping each metatable's name to its fields, each a
//!   Function (`__add`, `__tostring`, ...). Opening it registers them.
//! - It checks its arguments first, with the `check*` calls of `Lua`, which
//!   raise the standard Lua argument errors at once. Past that point it fails
//!   only by returning `fail(...)`, so its defers (wiping a key, releasing an
//!   OS object) run before Lua raises the error.

const std = @import("std");
const c = @import("c");
pub const kernel = @import("kernel");

pub const Lua = kernel.lua.Lua;

/// The extensions this library exports, by Lua module name.
const extensions = .{
    .hash = @import("hash.zig"),
    .keychain = @import("keychain.zig"),
    .secp256k1 = @import("secp256k1.zig"),
    .uint = @import("uint.zig"),
    .view = @import("view.zig"),
};

pub const Error = error{LuaError};

/// A Lua function: returns how many results it pushed.
pub const Function = fn (Lua) Error!c_int;

/// Push the error message (truncated to 256 bytes) and return the error that
/// makes Lua raise it once the function has returned. Like luaL_error, the
/// message starts with the caller's position, when the caller is Lua code.
pub fn fail(l: Lua, comptime format: []const u8, args: anytype) Error {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writer.print(format, args) catch {};
    l.pushWhere(1);
    l.pushString(writer.buffered());
    l.concat(2);
    return error.LuaError;
}

comptime {
    for (std.meta.fieldNames(@TypeOf(extensions))) |name| {
        @export(&open(@field(extensions, name)), .{ .name = "luaopen_" ++ name ++ "_native" });
    }
}

/// luaopen_<name>_native: like luaL_newlib, a table of the extension's functions.
fn open(comptime extension: type) fn (?*c.lua_State) callconv(.c) c_int {
    return struct {
        fn luaopen(L: ?*c.lua_State) callconv(.c) c_int {
            const l: Lua = .{ .L = L.? };
            const names = comptime std.meta.fieldNames(@TypeOf(extension.functions));
            l.checkVersion();
            if (@hasDecl(extension, "metatables")) {
                inline for (comptime std.meta.fieldNames(@TypeOf(extension.metatables))) |metatable| {
                    const fields = @field(extension.metatables, metatable);
                    if (l.newMetatable(metatable)) {
                        inline for (comptime std.meta.fieldNames(@TypeOf(fields))) |field| {
                            l.pushFunction(wrap(@field(fields, field)));
                            l.setField(-2, field);
                        }
                    }
                    l.pop(1);
                }
            }
            l.createTable(0, @intCast(names.len));
            inline for (names) |name| {
                l.pushFunction(wrap(@field(extension.functions, name)));
                l.setField(-2, name);
            }
            return 1;
        }
    }.luaopen;
}

/// The C function Lua calls: it raises the message a failed Function pushed.
fn wrap(comptime function: Function) fn (?*c.lua_State) callconv(.c) c_int {
    return struct {
        fn call(L: ?*c.lua_State) callconv(.c) c_int {
            const l: Lua = .{ .L = L.? };
            return function(l) catch l.raise();
        }
    }.call;
}

/// For tests: run `code`, as the chunk "test", in a fresh Lua state where the
/// global `native` is the extension's table. Copy its one result, or its
/// error message after "error: ", to `out`.
pub fn testRun(comptime extension: type, code: [:0]const u8, out: []u8) ![]const u8 {
    const gpa = std.testing.allocator;
    const l = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer l.close();
    l.openLibs();
    l.pushFunction(open(extension));
    if (!l.pcall(0, 1)) return error.OpenFailed;
    l.setGlobal("native");

    if (c.luaL_loadbufferx(l.L, code.ptr, code.len, "=test", null) != c.LUA_OK) return error.SyntaxError;
    const ok = l.pcall(0, 1);
    var writer: std.Io.Writer = .fixed(out);
    if (!ok) try writer.writeAll("error: ");
    try writer.writeAll(l.toString(-1) orelse @tagName(l.typeOf(-1)));
    return writer.buffered();
}

test {
    _ = extensions;
}
