//! The message of a failed operation, printed as "(c) error: <message>". The
//! code that fails writes it here and returns `error.OperationFailed`.

const std = @import("std");

const ErrorMessage = @This();

buffer: [2048]u8 = undefined,
text: []const u8 = "",

pub const Error = error{OperationFailed};

/// Record the message, truncated to the buffer, and return the error.
pub fn fail(message: *ErrorMessage, comptime format: []const u8, args: anytype) Error {
    var writer: std.Io.Writer = .fixed(&message.buffer);
    writer.print(format, args) catch {};
    message.text = writer.buffered();
    return error.OperationFailed;
}

test "ErrorMessage: fail records the text" {
    var message: ErrorMessage = .{};
    try std.testing.expectEqual(error.OperationFailed, message.fail("{s} requires {d}", .{ "call", 2 }));
    try std.testing.expectEqualStrings("call requires 2", message.text);
}

test "ErrorMessage: a long message is truncated to the buffer" {
    var message: ErrorMessage = .{};
    try std.testing.expectEqual(error.OperationFailed, message.fail("{s}", .{@as([4096]u8, @splat('x'))}));
    try std.testing.expectEqual(message.buffer.len, message.text.len);
}
