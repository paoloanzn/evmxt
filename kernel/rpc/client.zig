//! A JSON-RPC 2.0 client over any transport that can POST a body and
//! return the reply. The transport is a type parameter, so a test can swap
//! the network for a fake at no runtime cost.

const std = @import("std");
const rpc = @import("main.zig");

const Scratch = @import("../Scratch.zig");

/// A client that sends requests with `Transport`, which needs:
///
/// - `pub fn post(*Transport, Scratch, []const u8) rpc.Error![]const u8`:
///   send a request body and return the reply's body in scratch memory.
///
/// and may have:
///
/// - `pub fn configured(*const Transport) bool`: whether it has somewhere
///   to send requests. Without it, a transport always does.
/// - `pub fn deinit(*Transport) void`, called by the client's `deinit`.
pub fn Client(comptime Transport: type) type {
    checkTransport(Transport);

    return struct {
        transport: Transport,

        const Self = @This();

        pub const Error = rpc.Error;

        pub fn deinit(c: *Self) void {
            if (@hasDecl(Transport, "deinit")) c.transport.deinit();
        }

        /// Whether the transport has somewhere to send requests.
        pub fn configured(c: *const Self) bool {
            return if (@hasDecl(Transport, "configured")) c.transport.configured() else true;
        }

        /// Send `method` with `params` (a tuple, sent as a JSON array) and
        /// return the reply's "result" as T, in scratch memory: a string for
        /// `[]const u8`, otherwise any type std.json parses, ignoring object
        /// members T lacks. A transport failure, a reply that is not a JSON
        /// object, any "error" member, or a result that is not a T is
        /// RequestFailed.
        pub fn call(c: *Self, s: Scratch, comptime T: type, method: []const u8, params: anytype) Error!T {
            const body = try stringify(s, .{ .jsonrpc = "2.0", .method = method, .id = 1, .params = params });
            return parseResult(T, s, try c.transport.post(s, body));
        }
    };
}

/// A compile error naming what `T` lacks to be a transport.
fn checkTransport(comptime T: type) void {
    const name = @typeName(T);
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => {},
        else => @compileError(name ++ " is not an rpc transport: it is not a container type"),
    }
    expectFn(T, "post", fn (*T, Scratch, []const u8) rpc.Error![]const u8, true);
    expectFn(T, "configured", fn (*const T) bool, false);
    expectFn(T, "deinit", fn (*T) void, false);
}

fn expectFn(comptime T: type, comptime decl: []const u8, comptime F: type, comptime required: bool) void {
    const want = "rpc transport " ++ @typeName(T) ++ " needs `pub fn " ++ decl ++ "` of type " ++ @typeName(F);
    if (!@hasDecl(T, decl)) {
        if (required) @compileError(want);
        return;
    }
    if (@TypeOf(@field(T, decl)) != F) @compileError(want ++ ", not " ++ @typeName(@TypeOf(@field(T, decl))));
}

fn stringify(s: Scratch, value: anytype) Scratch.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(s.allocator());
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch
        return error.ScratchFull;
    return out.toOwnedSlice() catch error.ScratchFull;
}

/// Read the first JSON value of `reply`, which must be an object, and return
/// its first "result" member if that is a T and no "error" member exists.
/// Anything after the object is ignored.
fn parseResult(comptime T: type, s: Scratch, reply: []const u8) rpc.Error!T {
    var scanner: std.json.Scanner = .initCompleteInput(s.allocator(), reply);
    return scanResult(T, s, &scanner, reply.len) catch |err| switch (err) {
        error.OutOfMemory => error.ScratchFull,
        else => error.RequestFailed,
    };
}

fn scanResult(comptime T: type, s: Scratch, scanner: *std.json.Scanner, max_len: usize) !T {
    if (try scanner.next() != .object_begin) return error.RequestFailed;
    var result: ?T = null;
    var seen_result = false;
    var seen_error = false;
    while (true) {
        const key = switch (try scanner.nextAlloc(s.allocator(), .alloc_if_needed)) {
            .object_end => break,
            .string, .allocated_string => |name| name,
            else => return error.RequestFailed,
        };
        if (std.mem.eql(u8, key, "result") and !seen_result) {
            seen_result = true;
            if (T != []const u8) {
                result = try std.json.innerParse(T, s.allocator(), scanner, .{
                    .ignore_unknown_fields = true,
                    .max_value_len = max_len,
                    .allocate = .alloc_if_needed,
                });
                continue;
            }
            switch (try scanner.peekNextTokenType()) {
                .string => switch (try scanner.nextAllocMax(s.allocator(), .alloc_if_needed, std.math.maxInt(usize))) {
                    .string, .allocated_string => |text| result = text,
                    else => unreachable,
                },
                else => try scanner.skipValue(),
            }
        } else {
            if (std.mem.eql(u8, key, "error")) seen_error = true;
            try scanner.skipValue();
        }
    }
    if (seen_error) return error.RequestFailed;
    return result orelse error.RequestFailed;
}

const testing = std.testing;

/// Replies with `reply` and keeps the last body it was sent.
const Fake = struct {
    reply: []const u8,
    sent: []const u8 = "",
    up: bool = true,

    pub fn configured(f: *const Fake) bool {
        return f.up;
    }

    pub fn post(f: *Fake, _: Scratch, body: []const u8) rpc.Error![]const u8 {
        if (!f.up) return error.RequestFailed;
        f.sent = body;
        return f.reply;
    }
};

/// Sends nothing: only `post`, so it is always configured.
const Minimal = struct {
    pub fn post(_: *Minimal, _: Scratch, _: []const u8) rpc.Error![]const u8 {
        return error.RequestFailed;
    }
};

test "Client: call sends a JSON-RPC request and returns its result" {
    var bytes: [1024]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&bytes);
    const s = Scratch.init(&scratch_owner);

    var client: Client(Fake) = .{ .transport = .{ .reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"}" } };
    defer client.deinit();
    try testing.expect(client.configured());
    try testing.expectEqualStrings("0x1", try client.call(s, []const u8, "eth_chainId", .{}));
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"eth_chainId\",\"id\":1,\"params\":[]}",
        client.transport.sent,
    );

    client.transport.reply = "{\"error\":{\"code\":-32000}}";
    try testing.expectError(error.RequestFailed, client.call(s, []const u8, "eth_chainId", .{}));
    client.transport.up = false;
    try testing.expect(!client.configured());
    try testing.expectError(error.RequestFailed, client.call(s, []const u8, "eth_chainId", .{}));
}

test "Client: optional transport capabilities" {
    var client: Client(Minimal) = .{ .transport = .{} };
    defer client.deinit();
    try testing.expect(client.configured());
}

test "stringify: compact JSON-RPC requests" {
    var bytes: [512]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&bytes);
    const s = Scratch.init(&scratch_owner);
    const address: [6]u8 = "0xabcd".*;

    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"eth_chainId\",\"id\":1,\"params\":[]}",
        try stringify(s, .{ .jsonrpc = "2.0", .method = "eth_chainId", .id = 1, .params = .{} }),
    );
    try testing.expectEqualStrings("[\"0xabcd\",\"latest\"]", try stringify(s, .{ @as([]const u8, &address), "latest" }));
    const Call = struct { to: []const u8, data: []const u8, from: ?[]const u8 = null };
    try testing.expectEqualStrings(
        "[{\"to\":\"0x01\",\"data\":\"0x\"},\"latest\"]",
        try stringify(s, .{ Call{ .to = "0x01", .data = "0x" }, "latest" }),
    );
}

test "parseResult: replies cJSON accepted" {
    var bytes: [4096]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&bytes);
    const s = Scratch.init(&scratch_owner);

    try testing.expectEqualStrings("0x1", try parseResult([]const u8, s, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"}"));
    try testing.expectEqualStrings("0x1", try parseResult([]const u8, s, " {\"result\":\"0x\\u0031\"} trailing"));
    try testing.expectEqualStrings("0x2", try parseResult([]const u8, s, "{\"x\":[1,{\"result\":3}],\"result\":\"0x2\",\"result\":4}"));
    try testing.expectError(error.RequestFailed, parseResult([]const u8, s, "{\"result\":4,\"result\":\"0x2\"}"));
    try testing.expectError(error.RequestFailed, parseResult([]const u8, s, "{\"result\":\"0x1\",\"error\":null}"));
    try testing.expectError(error.RequestFailed, parseResult([]const u8, s, "{\"result\":null}"));
    try testing.expectError(error.RequestFailed, parseResult([]const u8, s, "{}"));
    try testing.expectError(error.RequestFailed, parseResult([]const u8, s, "[]"));
    try testing.expectError(error.RequestFailed, parseResult([]const u8, s, "not json"));
    try testing.expectError(error.RequestFailed, parseResult([]const u8, s, "{\"result\":\"0x1\""));
    try testing.expectError(error.RequestFailed, parseResult([]const u8, s, ""));
}

test "parseResult: results of other types" {
    var bytes: [4096]u8 = undefined;
    var scratch_owner: std.heap.FixedBufferAllocator = .init(&bytes);
    const s = Scratch.init(&scratch_owner);

    try testing.expectEqual(7, try parseResult(u64, s, "{\"result\":7}"));
    const Balance = struct { value: u64 };
    try testing.expectEqual(5, (try parseResult(Balance, s, "{\"result\":{\"context\":{\"slot\":1},\"value\":5}}")).value);
    try testing.expectError(error.RequestFailed, parseResult(u64, s, "{\"result\":true}"));
    try testing.expectError(error.RequestFailed, parseResult(u64, s, "{\"result\":-1}"));
    try testing.expectError(error.RequestFailed, parseResult(Balance, s, "{\"result\":{}}"));
    try testing.expectError(error.RequestFailed, parseResult(u64, s, "{\"result\":7,\"error\":{}}"));
}
