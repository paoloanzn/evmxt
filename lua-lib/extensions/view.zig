//! Native helpers for lua-lib/ui/view.lua: compile a tree of widget tables
//! once into the flat view the kernel fills every frame (see
//! kernel/ui/View.zig).

const std = @import("std");
const extension = @import("extensions.zig");

const Diagnostic = extension.kernel.Diagnostic;
const Lua = extension.Lua;
const View = extension.kernel.ui.View;

pub const functions = .{
    .compile = compile,
};

/// compile(tree): the compiled view, a userdata. An error names the
/// widget that is wrong.
fn compile(l: Lua) extension.Error!c_int {
    l.setTop(1);
    l.createTable(0, 0);
    const builder: *View.Builder = @ptrCast(l.newUserdata(@sizeOf(View.Builder), 0));
    var message: Diagnostic = .{};
    const view = View.compile(builder, l, 1, 2, &message) catch return extension.fail(l, "{s}", .{message.text});
    view.push(l, 2);
    return 1;
}

test "compile: a tree becomes a compiled view" {
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("userdata", try extension.testRun(@This(), "return type(native.compile({ kind = 'column', { kind = 'text', text = 'a' } }))", &out));
}

test "compile: an error names the widget" {
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "error: test:1: view has no widget kind",
        try extension.testRun(@This(), "return native.compile({ kind = 'nope' })", &out),
    );
}
