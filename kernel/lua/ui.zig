//! The `kernel.ui` module a window's Lua state requires (through
//! lua-lib/ui/view.lua): `compile(tree)` turns a tree of widget tables
//! into a compiled view, a userdata that holds the flat nodes. Calling it
//! with a values table returns the view and the values, which is what a
//! window's `view` function returns:
//!
//!     local ticket = kernel_ui.compile(tree)
//!     function Window.view(state) return ticket({ size = state.size }) end
//!
//! Only a window's state compiles views: the kernel gives it the
//! Builder to compile into.

const std = @import("std");
const c = @import("c");
const lua = @import("main.zig");

const Diagnostic = @import("../Diagnostic.zig");
const Lua = lua.Lua;
const View = @import("../ui/View.zig");

pub const module_name = "kernel.ui";
const metatable = "stx.view";
const builder_key = "stx.ui.builder";

/// Let `l` require kernel.ui, compiling into `builder`.
pub fn install(l: Lua, builder: *View.Builder) void {
    l.pushLightUserdata(builder);
    l.setRegistry(builder_key);
    l.preload(module_name, open);
}

/// Where the nodes start in a compiled view's userdata.
const Header = extern struct {
    count: u32,
    pool_len: u32,
    _: [8]u8 = undefined,
};

/// The compiled view at `index`, or null if it is not one.
pub fn toView(l: Lua, index: c_int) ?View {
    const raw = l.testUserdata(index, metatable) orelse return null;
    const header: *const Header = @ptrCast(@alignCast(raw));
    const bytes: [*]const u8 = @ptrCast(raw);
    const nodes: [*]const View.Node = @ptrCast(@alignCast(bytes + @sizeOf(Header)));
    const pool = bytes + @sizeOf(Header) + header.count * @sizeOf(View.Node);
    return .{ .nodes = nodes[0..header.count], .pool = pool[0..header.pool_len] };
}

fn open(L: ?*c.lua_State) callconv(.c) c_int {
    const l: Lua = .{ .L = L.? };
    l.createTable(0, 1);
    l.pushFunction(compile);
    l.setField(-2, "compile");
    if (l.newMetatable(metatable)) {
        l.pushFunction(call);
        l.setField(-2, "__call");
        l.pushString(metatable);
        l.setField(-2, "__name");
    }
    l.pop(1);
    return 1;
}

fn compile(L: ?*c.lua_State) callconv(.c) c_int {
    const l: Lua = .{ .L = L.? };
    if (l.getRegistry(builder_key) != .light_userdata) l.raiseMessage("views compile only in a window's Lua state");
    const builder: *View.Builder = @ptrCast(@alignCast(l.toUserdata(-1).?));
    l.pop(1);
    var message: Diagnostic = .{};
    const view = View.compile(builder, l, 1, &message) catch l.raiseMessage(message.text);
    const size = @sizeOf(Header) + view.nodes.len * @sizeOf(View.Node) + view.pool.len;
    const bytes = l.newUserdata(size);
    const header: *Header = @ptrCast(bytes);
    header.* = .{ .count = @intCast(view.nodes.len), .pool_len = @intCast(view.pool.len) };
    const nodes: [*]View.Node = @ptrCast(@alignCast(bytes + @sizeOf(Header)));
    @memcpy(nodes[0..view.nodes.len], view.nodes);
    @memcpy((bytes + @sizeOf(Header) + view.nodes.len * @sizeOf(View.Node))[0..view.pool.len], view.pool);
    _ = l.getRegistry(metatable);
    l.setMetatable(-2);
    return 1;
}

/// view(values): return the view and the values.
fn call(L: ?*c.lua_State) callconv(.c) c_int {
    const l: Lua = .{ .L = L.? };
    if (!l.isTable(2)) l.raiseMessage("a view takes a table of values");
    l.setTop(2);
    return 2;
}

test "ui: compile in a window's state, then fill" {
    const gpa = std.testing.allocator;
    const l = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer l.close();
    l.openLibs();
    const builder = try std.testing.allocator.create(View.Builder);
    defer std.testing.allocator.destroy(builder);
    install(l, builder);
    try std.testing.expect(l.loadString(
        \\local ui = require("kernel.ui")
        \\local v = ui.compile({ kind = "column", { kind = "text", value = "a" } })
        \\return v({ a = "x" })
    ) and l.pcall(0, 2));
    const view = toView(l, -2).?;
    try std.testing.expectEqual(2, view.nodes.len);
    try std.testing.expect(l.isTable(-1));
    try std.testing.expect(l.loadString("return require('kernel.ui').compile({ kind = 'nope' })") and !l.pcall(0, 1));
    try std.testing.expect(std.mem.endsWith(u8, l.toString(-1).?, "view has no widget kind"));
}
