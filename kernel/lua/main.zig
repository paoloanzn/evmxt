//! The parts of the Lua C API that the kernel and lua-lib/extensions use:
//! `Lua`, a thin typed wrapper over a state, and the types it works with;
//! and `codec`, which converts operation inputs and results.

const std = @import("std");
const c = @import("c");

pub const Lua = @import("Lua.zig");
pub const codec = @import("codec.zig");
pub const ui = @import("ui.zig");

pub const Integer = c.lua_Integer;
pub const max_integer: Integer = std.math.maxInt(Integer);

pub const Type = enum(c_int) {
    none = c.LUA_TNONE,
    nil = c.LUA_TNIL,
    boolean = c.LUA_TBOOLEAN,
    light_userdata = c.LUA_TLIGHTUSERDATA,
    number = c.LUA_TNUMBER,
    string = c.LUA_TSTRING,
    table = c.LUA_TTABLE,
    function = c.LUA_TFUNCTION,
    userdata = c.LUA_TUSERDATA,
    thread = c.LUA_TTHREAD,
    _,
};

pub const Status = enum(c_int) {
    ok = c.LUA_OK,
    yield = c.LUA_YIELD,
    _,
};

test {
    _ = Lua;
    _ = codec;
    _ = ui;
}
