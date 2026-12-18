//! Native helpers for lua-lib/ui/view.lua: pack the flat nodes that
//! lua-lib/ui/compiler.lua makes into the fixed form the kernel fills
//! every frame (see kernel/ui/View.zig).

const std = @import("std");
const extension = @import("extensions.zig");

const Diagnostic = extension.kernel.Diagnostic;
const Lua = extension.Lua;
const View = extension.kernel.ui.View;

pub const functions = .{
    .pack = pack,
};

/// pack(nodes): the packed view, a userdata.
fn pack(l: Lua) extension.Error!c_int {
    l.setTop(1);
    l.createTable(0, 0);
    const builder: *View.Builder = @ptrCast(l.newUserdata(@sizeOf(View.Builder), 0));
    var message: Diagnostic = .{};
    const view = View.pack(builder, l, 1, 2, &message) catch return extension.fail(l, "{s}", .{message.text});
    view.push(l, 2);
    return 1;
}

test "pack: flat nodes become a packed view" {
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("userdata", try extension.testRun(@This(), "return type(native.pack({ { kind = 'column', size = 2 }, { kind = 'text', size = 1, text = 'a' } }))", &out));
}

test "pack: an error names the node" {
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "error: test:1: node 1 has no widget kind",
        try extension.testRun(@This(), "return native.pack({ { kind = 'nope', size = 1 } })", &out),
    );
}
