//! A thin typed wrapper over a Lua state.
//!
//! Function-like C macros (lua_pop, lua_tostring, lua_pcall, ...) do not
//! translate, so their small bodies are written out here. Calls that can raise
//! a Lua error longjmp exactly as they do from C.

const std = @import("std");
const c = @import("c");
const lua = @import("main.zig");

const Integer = lua.Integer;
const Status = lua.Status;
const Type = lua.Type;

const Lua = @This();

L: *c.lua_State,

/// A state whose memory comes from `gpa`, with the same panic and warning
/// handlers as luaL_newstate. `gpa` must outlive the state.
pub fn init(gpa: *const std.mem.Allocator) ?Lua {
    const L = c.lua_newstate(alloc, @constCast(gpa), c.luaL_makeseed(null)) orelse return null;
    _ = c.lua_atpanic(L, panic);
    c.lua_setwarnf(L, warnOff, L);
    return .{ .L = L };
}

pub fn close(l: Lua) void {
    c.lua_close(l.L);
}

pub fn openLibs(l: Lua) void {
    c.luaL_openselectedlibs(l.L, ~@as(c_int, 0), 0);
}

/// A new coroutine, kept alive by a reference on this state's stack.
pub fn newThread(l: Lua) Lua {
    return .{ .L = c.lua_newthread(l.L).? };
}

/// Load a chunk and push it as a function, or push the error message.
pub fn loadFile(l: Lua, path: [:0]const u8) bool {
    return c.luaL_loadfilex(l.L, path, null) == c.LUA_OK;
}

/// Load a chunk from text and push it as a function, or push the error message.
pub fn loadString(l: Lua, code: [:0]const u8) bool {
    return c.luaL_loadstring(l.L, code) == c.LUA_OK;
}

pub fn pcall(l: Lua, nargs: c_int, nresults: c_int) bool {
    return c.lua_pcallk(l.L, nargs, nresults, 0, 0, null) == c.LUA_OK;
}

pub fn @"resume"(l: Lua, nargs: c_int, nresults: *c_int) Status {
    return @fromBackingInt(@intCast(c.lua_resume(l.L, null, nargs, nresults)));
}

// Stack.

pub fn getTop(l: Lua) c_int {
    return c.lua_gettop(l.L);
}

pub fn setTop(l: Lua, index: c_int) void {
    c.lua_settop(l.L, index);
}

pub fn pop(l: Lua, n: c_int) void {
    c.lua_settop(l.L, -n - 1);
}

pub fn absIndex(l: Lua, index: c_int) c_int {
    return c.lua_absindex(l.L, index);
}

pub fn checkStack(l: Lua, n: c_int) bool {
    return c.lua_checkstack(l.L, n) != 0;
}

pub fn remove(l: Lua, index: c_int) void {
    c.lua_rotate(l.L, index, -1);
    l.pop(1);
}

pub fn replace(l: Lua, index: c_int) void {
    c.lua_copy(l.L, -1, index);
    l.pop(1);
}

// Reading values.

pub fn typeOf(l: Lua, index: c_int) Type {
    return @fromBackingInt(@intCast(c.lua_type(l.L, index)));
}

pub fn isNil(l: Lua, index: c_int) bool {
    return l.typeOf(index) == .nil;
}

pub fn isTable(l: Lua, index: c_int) bool {
    return l.typeOf(index) == .table;
}

pub fn isFunction(l: Lua, index: c_int) bool {
    return l.typeOf(index) == .function;
}

pub fn isBoolean(l: Lua, index: c_int) bool {
    return l.typeOf(index) == .boolean;
}

pub fn isInteger(l: Lua, index: c_int) bool {
    return c.lua_isinteger(l.L, index) != 0;
}

pub fn toBoolean(l: Lua, index: c_int) bool {
    return c.lua_toboolean(l.L, index) != 0;
}

/// The value as an integer, or null if it has no exact integer form.
pub fn toInteger(l: Lua, index: c_int) ?Integer {
    var is_number: c_int = 0;
    const value = c.lua_tointegerx(l.L, index, &is_number);
    return if (is_number != 0) value else null;
}

/// lua_tostring: strings and numbers (converted in place), otherwise null.
pub fn toString(l: Lua, index: c_int) ?[:0]const u8 {
    var len: usize = 0;
    const ptr = c.lua_tolstring(l.L, index, &len) orelse return null;
    return ptr[0..len :0];
}

/// The bytes of a value whose type is string; numbers are not converted.
pub fn stringAt(l: Lua, index: c_int) ?[:0]const u8 {
    if (l.typeOf(index) != .string) return null;
    return l.toString(index);
}

pub fn rawLen(l: Lua, index: c_int) u64 {
    return c.lua_rawlen(l.L, index);
}

/// Push t[name] without metamethods, where t is at `index`.
pub fn rawGetField(l: Lua, index: c_int, name: [:0]const u8) Type {
    const table = l.absIndex(index);
    _ = c.lua_pushstring(l.L, name);
    return @fromBackingInt(@intCast(c.lua_rawget(l.L, table)));
}

/// Pop a key and push t[key] without metamethods, where t is at `index`.
pub fn rawGet(l: Lua, index: c_int) Type {
    return @fromBackingInt(@intCast(c.lua_rawget(l.L, index)));
}

/// Push t[i] without metamethods, where t is at `index`.
pub fn rawGetIndex(l: Lua, index: c_int, i: Integer) Type {
    return @fromBackingInt(@intCast(c.lua_rawgeti(l.L, index, i)));
}

/// Push t[name], running metamethods.
pub fn getField(l: Lua, index: c_int, name: [:0]const u8) Type {
    return @fromBackingInt(@intCast(c.lua_getfield(l.L, index, name)));
}

pub fn getGlobal(l: Lua, name: [:0]const u8) Type {
    return @fromBackingInt(@intCast(c.lua_getglobal(l.L, name)));
}

/// Pop a value and make it the global `name`.
pub fn setGlobal(l: Lua, name: [:0]const u8) void {
    c.lua_setglobal(l.L, name);
}

/// Table traversal: pops a key and pushes the next key and value.
pub fn next(l: Lua, index: c_int) bool {
    return c.lua_next(l.L, index) != 0;
}

// Pushing values.

pub fn pushNil(l: Lua) void {
    c.lua_pushnil(l.L);
}

pub fn pushBoolean(l: Lua, value: bool) void {
    c.lua_pushboolean(l.L, @intFromBool(value));
}

pub fn pushInteger(l: Lua, value: Integer) void {
    c.lua_pushinteger(l.L, value);
}

pub fn pushNumber(l: Lua, value: f64) void {
    c.lua_pushnumber(l.L, value);
}

/// Lua copies the bytes, so `bytes` may be scratch memory.
pub fn pushString(l: Lua, bytes: []const u8) void {
    _ = c.lua_pushlstring(l.L, bytes.ptr, bytes.len);
}

pub fn createTable(l: Lua, narr: c_int, nrec: c_int) void {
    c.lua_createtable(l.L, narr, nrec);
}

/// t[name] = top value, popping it, where t is at `index`.
pub fn setField(l: Lua, index: c_int, name: [:0]const u8) void {
    c.lua_setfield(l.L, index, name);
}

/// t[k] = v, popping the key k and the value v on top of it, without
/// metamethods, where t is at `index`.
pub fn rawSet(l: Lua, index: c_int) void {
    c.lua_rawset(l.L, index);
}

/// t[i] = top value, popping it, without metamethods, where t is at `index`.
pub fn rawSetIndex(l: Lua, index: c_int, i: Integer) void {
    c.lua_rawseti(l.L, index, i);
}

pub fn pushFunction(l: Lua, function: c.lua_CFunction) void {
    c.lua_pushcclosure(l.L, function, 0);
}

pub fn pushValue(l: Lua, index: c_int) void {
    c.lua_pushvalue(l.L, index);
}

/// Move the top value to `index`, shifting the values above it up.
pub fn insert(l: Lua, index: c_int) void {
    c.lua_rotate(l.L, index, 1);
}

/// Pop `n` values from `from` and push them onto `l`, a thread of the same state.
pub fn xmove(from: Lua, l: Lua, n: c_int) void {
    c.lua_xmove(from.L, l.L, n);
}

pub fn isNumber(l: Lua, index: c_int) bool {
    return l.typeOf(index) == .number;
}

/// The value as a float, or null if it is not a number. Strings are not converted.
pub fn toNumber(l: Lua, index: c_int) ?f64 {
    if (!l.isNumber(index)) return null;
    return c.lua_tonumberx(l.L, index, null);
}

pub fn pushLightUserdata(l: Lua, pointer: *anyopaque) void {
    c.lua_pushlightuserdata(l.L, pointer);
}

/// The address of a full or light userdata, or null.
pub fn toUserdata(l: Lua, index: c_int) ?*anyopaque {
    return c.lua_touserdata(l.L, index);
}

/// Push a new full userdata of `size` bytes, aligned for any C type.
pub fn newUserdata(l: Lua, size: usize) [*]align(16) u8 {
    return @ptrCast(@alignCast(c.lua_newuserdatauv(l.L, size, 0).?));
}

/// Push the registry's metatable `name`, creating it if needed. Returns
/// whether it is new.
pub fn newMetatable(l: Lua, name: [:0]const u8) bool {
    return c.luaL_newmetatable(l.L, name) != 0;
}

/// Pop a table and make it the metatable of the value at `index`.
pub fn setMetatable(l: Lua, index: c_int) void {
    _ = c.lua_setmetatable(l.L, index);
}

/// The userdata at `index` if its metatable is the registry's `name`.
pub fn testUserdata(l: Lua, index: c_int, name: [:0]const u8) ?*anyopaque {
    return c.luaL_testudata(l.L, index, name);
}

/// Set package.preload[name] to `open`, so that require(name) calls it.
pub fn preload(l: Lua, name: [:0]const u8, open: c.lua_CFunction) void {
    _ = c.lua_getglobal(l.L, "package");
    _ = c.lua_getfield(l.L, -1, "preload");
    c.lua_pushcclosure(l.L, open, 0);
    c.lua_setfield(l.L, -2, name);
    c.lua_settop(l.L, -3);
}

/// Registry[key] = top value, popping it.
pub fn setRegistry(l: Lua, key: [:0]const u8) void {
    c.lua_setfield(l.L, c.LUA_REGISTRYINDEX, key);
}

/// Push Registry[key].
pub fn getRegistry(l: Lua, key: [:0]const u8) Type {
    return @fromBackingInt(@intCast(c.lua_getfield(l.L, c.LUA_REGISTRYINDEX, key)));
}

/// Pop a value into the registry slot of an existing reference.
pub fn rawSetRef(l: Lua, reference: c_int) void {
    c.lua_rawseti(l.L, c.LUA_REGISTRYINDEX, reference);
}

/// Drop the registry reference `reference`.
pub fn unref(l: Lua, reference: c_int) void {
    c.luaL_unref(l.L, c.LUA_REGISTRYINDEX, reference);
}

/// luaL_error with a plain message: raise it, with the caller's position.
pub fn raiseMessage(l: Lua, message: []const u8) noreturn {
    l.pushWhere(1);
    l.pushString(message);
    l.concat(2);
    l.raise();
}

// Registry.

/// Pop a value into the registry and return its reference.
pub fn ref(l: Lua) c_int {
    return c.luaL_ref(l.L, c.LUA_REGISTRYINDEX);
}

/// Push the registry value `reference` names.
pub fn pushRef(l: Lua, reference: c_int) void {
    _ = c.lua_rawgeti(l.L, c.LUA_REGISTRYINDEX, reference);
}

// Functions called from Lua. These raise the standard Lua errors.

/// luaL_checkstack: make room for `n` more values, or raise an error.
pub fn growStack(l: Lua, n: c_int) void {
    c.luaL_checkstack(l.L, n, "too many nested values");
}

/// luaL_checkstring: argument `arg` as a string (numbers are converted).
pub fn checkString(l: Lua, arg: c_int) [:0]const u8 {
    var len: usize = 0;
    const ptr = c.luaL_checklstring(l.L, arg, &len);
    return ptr[0..len :0];
}

/// luaL_checkoption: argument `arg` as the field of `E` it names. The
/// fields must keep their default values 0, 1, 2, ...
pub fn checkOption(l: Lua, arg: c_int, comptime E: type) E {
    const names = comptime blk: {
        const fields = std.meta.fieldNames(E);
        var list: [fields.len + 1:null]?[*:0]const u8 = undefined;
        for (fields, 0..) |name, i| list[i] = name;
        list[fields.len] = null;
        break :blk list;
    };
    return @fromBackingInt(@intCast(c.luaL_checkoption(l.L, arg, null, &names)));
}

/// luaL_checkversion: refuse a Lua with another version or number sizes.
pub fn checkVersion(l: Lua) void {
    c.luaL_checkversion_(l.L, c.LUA_VERSION_NUM, c.LUAL_NUMSIZES);
}

/// luaL_where: push "chunkname:currentline: " for the function at
/// `level` of the call stack, or "" when it has no line.
pub fn pushWhere(l: Lua, level: c_int) void {
    c.luaL_where(l.L, level);
}

/// Pop `n` values and push their concatenation.
pub fn concat(l: Lua, n: c_int) void {
    c.lua_concat(l.L, n);
}

/// lua_error: raise the value on top of the stack.
pub fn raise(l: Lua) noreturn {
    _ = c.lua_error(l.L);
    unreachable;
}

// Lua's allocator contract: free when nsize is 0, otherwise allocate or
// resize. Shrinking must not fail, which every Zig allocator honors for the
// remap-or-copy path below in practice; Lua handles a failed grow itself.
fn alloc(ud: ?*anyopaque, ptr: ?*anyopaque, osize: usize, nsize: usize) callconv(.c) ?*anyopaque {
    const gpa = @as(*const std.mem.Allocator, @ptrCast(@alignCast(ud))).*;
    const alignment: std.mem.Alignment = .@"16";
    const ra = @returnAddress();

    const old: ?[]u8 = if (ptr) |p| @as([*]u8, @ptrCast(p))[0..osize] else null;
    if (nsize == 0) {
        if (old) |block| gpa.rawFree(block, alignment, ra);
        return null;
    }
    const block = old orelse return gpa.rawAlloc(nsize, alignment, ra);
    if (gpa.rawRemap(block, alignment, nsize, ra)) |moved| return moved;
    const fresh = gpa.rawAlloc(nsize, alignment, ra) orelse return null;
    const keep = @min(osize, nsize);
    @memcpy(fresh[0..keep], block[0..keep]);
    gpa.rawFree(block, alignment, ra);
    return fresh;
}

fn writeStderr(bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(2, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

// The same panic and warning handlers as lauxlib.c, which keeps them private.

fn panic(L: ?*c.lua_State) callconv(.c) c_int {
    const l: Lua = .{ .L = L.? };
    const message = l.stringAt(-1) orelse "error object is not a string";
    writeStderr("PANIC: unprotected error in call to Lua API (");
    writeStderr(message);
    writeStderr(")\n");
    return 0; // Lua aborts.
}

fn warnControl(L: *c.lua_State, message: [*:0]const u8, tocont: c_int) bool {
    if (tocont != 0 or message[0] != '@') return false;
    const control = std.mem.span(message + 1);
    if (std.mem.eql(u8, control, "off")) {
        c.lua_setwarnf(L, warnOff, L);
    } else if (std.mem.eql(u8, control, "on")) {
        c.lua_setwarnf(L, warnOn, L);
    }
    return true;
}

fn warnOff(ud: ?*anyopaque, message: [*c]const u8, tocont: c_int) callconv(.c) void {
    _ = warnControl(@ptrCast(ud.?), message, tocont);
}

fn warnOn(ud: ?*anyopaque, message: [*c]const u8, tocont: c_int) callconv(.c) void {
    if (warnControl(@ptrCast(ud.?), message, tocont)) return;
    writeStderr("Lua warning: ");
    warnContinue(ud, message, tocont);
}

fn warnContinue(ud: ?*anyopaque, message: [*c]const u8, tocont: c_int) callconv(.c) void {
    const L: *c.lua_State = @ptrCast(ud.?);
    writeStderr(std.mem.span(message));
    if (tocont != 0) {
        c.lua_setwarnf(L, warnContinue, L);
    } else {
        writeStderr("\n");
        c.lua_setwarnf(L, warnOn, L);
    }
}
