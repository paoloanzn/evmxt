//! JSON-RPC 2.0 requests to the node at the configured URL.

const std = @import("std");
const c = @import("c");
const mem = @import("mem.zig");

const Scratch = mem.Scratch;

pub const Client = struct {
    url: [:0]const u8,

    pub const Error = error{RequestFailed} || Scratch.Error;

    /// Send `method` with `params` (a tuple, sent as a JSON array) and return
    /// the reply's "result" string in scratch memory. A transport failure, an
    /// HTTP error status, a reply that is not JSON, any "error" member, or a
    /// result that is not a string is RequestFailed.
    pub fn call(client: *Client, s: Scratch, method: [:0]const u8, params: anytype) Error![]const u8 {
        const params_json = try stringify(s, params);
        const result = c.rpc_call(client.url, method, params_json) orelse return error.RequestFailed;
        defer std.c.free(result);
        return s.dupe(u8, std.mem.span(result));
    }
};

fn stringify(s: Scratch, value: anytype) Scratch.Error![:0]u8 {
    var out: std.Io.Writer.Allocating = .init(s.allocator());
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch
        return error.ScratchFull;
    return out.toOwnedSliceSentinel(0) catch error.ScratchFull;
}

test "params serialize as a compact JSON array" {
    var bytes: [256]u8 = undefined;
    var buffer: mem.ScratchBuffer = .init(&bytes);
    const s = buffer.scratch();
    const address: [6]u8 = "0xabcd".*;

    try std.testing.expectEqualStrings("[]", try stringify(s, .{}));
    try std.testing.expectEqualStrings("[\"0xabcd\",\"latest\"]", try stringify(s, .{ @as([]const u8, &address), "latest" }));
    const Call = struct { to: []const u8, data: []const u8, from: ?[]const u8 = null };
    try std.testing.expectEqualStrings(
        "[{\"to\":\"0x01\",\"data\":\"0x\"},\"latest\"]",
        try stringify(s, .{ Call{ .to = "0x01", .data = "0x" }, "latest" }),
    );
}
