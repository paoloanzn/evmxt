//! Why the program stops. An error is one of two kinds, and the kind
//! decides what happens next:
//!
//! - Operational: the input or the world is wrong, such as bad Op data, a
//!   missing wallet or a node that does not answer. The kernel's state is
//!   still sound. The code that fails records the message with `fail` and
//!   returns `error.OperationFailed`; the runtime then stops program.lua
//!   cleanly and prints "error: <message>".
//! - Programmer: the kernel broke one of its own promises, so its state can
//!   no longer be trusted. `panic` prints "internal error: <message>" and crashes
//!   at once, in every build mode, so that nothing more runs on that state.
//!
//! Anything Lua, config.lua, a node or the system can cause is operational.
//! Only what no input can cause is a programmer error. A fact a function
//! proves on the spot stays `unreachable` or `std.debug.assert`; `panic` is
//! for one that rests on other code keeping its promise.

const std = @import("std");

const Error = @This();

buffer: [2048]u8 = undefined,
text: []const u8 = "",

/// What an operational error returns.
pub const Failure = error{OperationFailed};

/// An operational error: record the message, truncated to the buffer, and
/// return the error.
pub fn fail(message: *Error, comptime format: []const u8, args: anytype) Failure {
    var writer: std.Io.Writer = .fixed(&message.buffer);
    writer.print(format, args) catch {};
    message.text = writer.buffered();
    return error.OperationFailed;
}

/// A programmer error: print the message and crash.
pub fn panic(comptime format: []const u8, args: anytype) noreturn {
    std.debug.panic("internal error: " ++ format, args);
}

test "Error: fail records the text" {
    var message: Error = .{};
    try std.testing.expectEqual(error.OperationFailed, message.fail("{s} requires {d}", .{ "call", 2 }));
    try std.testing.expectEqualStrings("call requires 2", message.text);
}

test "Error: a long message is truncated to the buffer" {
    var message: Error = .{};
    try std.testing.expectEqual(error.OperationFailed, message.fail("{s}", .{@as([4096]u8, @splat('x'))}));
    try std.testing.expectEqual(message.buffer.len, message.text.len);
}
