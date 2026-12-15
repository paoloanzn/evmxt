//! Hyperliquid's WebSocket post requests: send one, read messages until its
//! reply, skipping others, and read JSON values out of a reply as raw text,
//! without building a tree of it.
//! https://hyperliquid.gitbook.io/hyperliquid-docs/for-developers/api/websocket/post-requests

const std = @import("std");
const rpc = @import("../rpc/main.zig");

const ErrorMessage = @import("../ErrorMessage.zig");
const Scratch = @import("../Scratch.zig");

pub const Error = ErrorMessage.Error || Scratch.Error || rpc.WebSocket.Error;

pub const Kind = enum { action, info };

/// Post `payload`, JSON text, as request `id` and return its reply's
/// payload as JSON text. A post the server could not read, or answered with
/// an error, fails with its reason, under `op_name`. One left without a
/// reply fails with error.RequestFailed.
pub fn send(ws: *rpc.WebSocket, s: Scratch, message: *ErrorMessage, comptime op_name: []const u8, id: u64, kind: Kind, payload: []const u8) Error![]const u8 {
    const request = std.fmt.allocPrint(s.allocator(), "{{\"method\":\"post\",\"id\":{d},\"request\":{{\"type\":\"{t}\",\"payload\":{s}}}}}", .{
        id, kind, payload,
    }) catch return error.ScratchFull;
    try ws.send(request);

    var id_text: [20]u8 = undefined;
    const want = std.fmt.bufPrint(&id_text, "{d}", .{id}) catch unreachable;
    while (true) {
        const text = try ws.receive(s);
        const channel = try jsonAt(s, text, &.{"channel"}) orelse {
            const valid = std.json.validate(s.allocator(), text) catch return error.ScratchFull;
            if (!valid) return message.fail(op_name ++ ": the node sent a message that is not JSON", .{});
            continue;
        };
        // { channel = "error", data = <reason> } answers a post it could not read.
        if (std.mem.eql(u8, channel, "\"error\"")) {
            const data = try jsonAt(s, text, &.{"data"}) orelse "null";
            return message.fail(op_name ++ ": {s}", .{try jsonString(s, data) orelse "unknown error"});
        }
        if (!std.mem.eql(u8, channel, "\"post\"")) continue;
        // { channel = "post", data = { id, response = { type, payload } } }
        const reply_id = try jsonAt(s, text, &.{ "data", "id" }) orelse continue;
        if (!std.mem.eql(u8, reply_id, want)) continue;
        const reply = try jsonAt(s, text, &.{ "data", "response", "payload" }) orelse
            return message.fail(op_name ++ ": the node sent an unexpected reply", .{});
        // { type = "error", payload = <reason> }
        if (try jsonString(s, reply)) |reason| return message.fail(op_name ++ ": {s}", .{reason});
        return reply;
    }
}

/// The JSON text of the value at `path`, a list of object keys, in the
/// JSON text `text`, or null if a key is missing, a value on the way is not
/// an object, or `text` is not JSON up to the value's end.
pub fn jsonAt(s: Scratch, text: []const u8, path: []const []const u8) Scratch.Error!?[]const u8 {
    var scanner: std.json.Scanner = .initCompleteInput(s.allocator(), text);
    const start = scan(&scanner, s, path) catch |err| switch (err) {
        error.OutOfMemory => return error.ScratchFull,
        else => return null,
    };
    return std.mem.trimEnd(u8, text[start..scanner.cursor], " \t\r\n");
}

/// Move `scanner` past the value at `path` and return where it starts.
fn scan(scanner: *std.json.Scanner, s: Scratch, path: []const []const u8) !usize {
    for (path) |wanted| {
        if (try scanner.next() != .object_begin) return error.NotFound;
        while (true) {
            switch (try scanner.nextAlloc(s.allocator(), .alloc_if_needed)) {
                .object_end => return error.NotFound,
                .string, .allocated_string => |key| if (std.mem.eql(u8, key, wanted)) break,
                else => return error.SyntaxError,
            }
            try scanner.skipValue();
        }
    }
    // Past the ':' and any space, to where the value starts.
    _ = try scanner.peekNextTokenType();
    const start = scanner.cursor;
    try scanner.skipValue();
    return start;
}

/// The text of a JSON string, or null if `json` is another value.
pub fn jsonString(s: Scratch, json: []const u8) Scratch.Error!?[]const u8 {
    if (json.len == 0 or json[0] != '"') return null;
    return std.json.parseFromSliceLeaky([]const u8, s.allocator(), json, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.ScratchFull,
        else => null,
    };
}

test "jsonAt: a value by its path, as raw text" {
    var buffer: [4096]u8 = undefined;
    var owner: std.heap.FixedBufferAllocator = .init(&buffer);
    const s: Scratch = .init(&owner);
    const text =
        \\{"channel":"post", "data":{"skip":[1,{"id":0}],"id":7 ,"response":{"payload":{"a":[1, 2]}}}}
    ;
    try std.testing.expectEqualStrings("7", (try jsonAt(s, text, &.{ "data", "id" })).?);
    try std.testing.expectEqualStrings("{\"a\":[1, 2]}", (try jsonAt(s, text, &.{ "data", "response", "payload" })).?);
    try std.testing.expectEqual(null, try jsonAt(s, text, &.{ "data", "missing" }));
    try std.testing.expectEqual(null, try jsonAt(s, text, &.{ "channel", "x" }));
    try std.testing.expectEqual(null, try jsonAt(s, "{\"a\":", &.{"a"}));
    try std.testing.expectEqualStrings("a\"b", (try jsonString(s, "\"a\\\"b\"")).?);
    try std.testing.expectEqual(null, try jsonString(s, "7"));
}
