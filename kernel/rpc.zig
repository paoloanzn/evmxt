//! JSON-RPC 2.0 requests to the node at the configured URL, over HTTP(S).
//!
//! The client is created once at startup (Heap tier): its connections and
//! TLS state are reused between requests. Each request's body, reply and
//! result live in the calling operation's scratch memory.

const std = @import("std");
const mem = @import("mem.zig");

const Scratch = mem.Scratch;

pub const Client = struct {
    /// The URL from config.lua; empty means no node is configured.
    url: [:0]const u8,
    /// Null when the URL cannot be parsed: every request then fails.
    uri: ?std.Uri,
    http: std.http.Client,
    /// The scheme-completed URL and proxy settings, freed with the client.
    arena: std.heap.ArenaAllocator,

    pub const Error = error{RequestFailed} || Scratch.Error;

    /// Like curl, a URL without a scheme is http, and a proxy comes from the
    /// usual environment variables unless NO_PROXY covers the node's host.
    /// Only http URLs use it: std.http in Zig 0.17 does not start TLS inside
    /// a CONNECT tunnel, so https URLs always connect directly.
    pub fn init(client: *Client, heap: *const mem.Heap, io: std.Io, url: [:0]const u8, environ: *const std.process.Environ.Map) void {
        client.* = .{
            .url = url,
            .uri = null,
            .http = .{ .allocator = heap.gpa, .io = io },
            .arena = .init(heap.gpa),
        };
        client.uri = parseUrl(client.arena.allocator(), url);
        const uri = client.uri orelse return;
        var host: [std.Io.net.HostName.max_len]u8 = undefined;
        const host_name = std.Io.net.HostName.fromUri(uri, &host) catch return;
        if (noProxy(environ.get("no_proxy") orelse environ.get("NO_PROXY") orelse "", host_name.bytes)) return;
        // Without a proxy the request goes direct, as curl does on a bad proxy variable.
        client.http.initDefaultProxies(client.arena.allocator(), environ) catch {};
        client.http.https_proxy = null;
    }

    pub fn deinit(client: *Client) void {
        client.http.deinit();
        client.arena.deinit();
    }

    /// Send `method` with `params` (a tuple, sent as a JSON array) and return
    /// the reply's "result" string in scratch memory. A transport failure, an
    /// HTTP status of 400 or more, a reply that is not a JSON object, any
    /// "error" member, or a result that is not a string is RequestFailed.
    pub fn call(client: *Client, s: Scratch, method: []const u8, params: anytype) Error![]const u8 {
        const uri = client.uri orelse return error.RequestFailed;
        const body = try stringify(s, .{ .jsonrpc = "2.0", .method = method, .id = 1, .params = params });

        var request = client.http.request(.POST, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{
                .user_agent = .omit,
                .accept_encoding = .omit,
                .content_type = .{ .override = "application/json" },
            },
            .extra_headers = &.{.{ .name = "accept", .value = "*/*" }},
        }) catch return error.RequestFailed;
        defer request.deinit();

        request.transfer_encoding = .{ .content_length = body.len };
        var body_writer = request.sendBodyUnflushed(&.{}) catch return error.RequestFailed;
        body_writer.writer.writeAll(body) catch return error.RequestFailed;
        body_writer.end() catch return error.RequestFailed;
        request.connection.?.flush() catch return error.RequestFailed;

        var response = request.receiveHead(&.{}) catch return error.RequestFailed;
        if (@backingInt(response.head.status) >= 400) return error.RequestFailed;
        var transfer: [64]u8 = undefined;
        const reply = response.reader(&transfer).allocRemaining(s.allocator(), .unlimited) catch |err| return switch (err) {
            error.OutOfMemory => error.ScratchFull,
            else => error.RequestFailed,
        };
        return parseResult(s, reply);
    }
};

fn parseUrl(arena: std.mem.Allocator, url: []const u8) ?std.Uri {
    const full = if (std.mem.indexOf(u8, url, "://") != null) url else std.mem.concat(arena, u8, &.{ "http://", url }) catch return null;
    return std.Uri.parse(full) catch null;
}

/// NO_PROXY: "*" or a comma-separated list of hosts and domain suffixes.
fn noProxy(list: []const u8, host: []const u8) bool {
    var entries = std.mem.tokenizeAny(u8, list, ", ");
    while (entries.next()) |entry| {
        if (std.mem.eql(u8, entry, "*")) return true;
        const domain = std.mem.trimStart(u8, entry, ".");
        if (std.ascii.eqlIgnoreCase(host, domain)) return true;
        if (host.len > domain.len and host[host.len - domain.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain)) return true;
    }
    return false;
}

fn stringify(s: Scratch, value: anytype) Scratch.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(s.allocator());
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch
        return error.ScratchFull;
    return out.toOwnedSlice() catch error.ScratchFull;
}

/// Read the first JSON value of `reply`, which must be an object, and return
/// its first "result" member if that is a string and no "error" member
/// exists. Anything after the object is ignored.
fn parseResult(s: Scratch, reply: []const u8) Client.Error![]const u8 {
    var scanner: std.json.Scanner = .initCompleteInput(s.allocator(), reply);
    return scanResult(s, &scanner) catch |err| switch (err) {
        error.OutOfMemory => error.ScratchFull,
        else => error.RequestFailed,
    };
}

fn scanResult(s: Scratch, scanner: *std.json.Scanner) (std.json.Scanner.NextError || std.json.Scanner.AllocError || error{RequestFailed})![]const u8 {
    if (try scanner.next() != .object_begin) return error.RequestFailed;
    var result: ?[]const u8 = null;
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

fn testScratch(bytes: []u8) mem.ScratchBuffer {
    return .init(bytes);
}

test "requests serialize as compact JSON-RPC objects" {
    var bytes: [512]u8 = undefined;
    var buffer = testScratch(&bytes);
    const s = buffer.scratch();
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

test "parseResult accepts what cJSON accepted" {
    var bytes: [4096]u8 = undefined;
    var buffer = testScratch(&bytes);
    const s = buffer.scratch();

    try testing.expectEqualStrings("0x1", try parseResult(s, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"0x1\"}"));
    try testing.expectEqualStrings("0x1", try parseResult(s, " {\"result\":\"0x\\u0031\"} trailing"));
    try testing.expectEqualStrings("0x2", try parseResult(s, "{\"x\":[1,{\"result\":3}],\"result\":\"0x2\",\"result\":4}"));
    try testing.expectError(error.RequestFailed, parseResult(s, "{\"result\":4,\"result\":\"0x2\"}"));
    try testing.expectError(error.RequestFailed, parseResult(s, "{\"result\":\"0x1\",\"error\":null}"));
    try testing.expectError(error.RequestFailed, parseResult(s, "{\"result\":null}"));
    try testing.expectError(error.RequestFailed, parseResult(s, "{}"));
    try testing.expectError(error.RequestFailed, parseResult(s, "[]"));
    try testing.expectError(error.RequestFailed, parseResult(s, "not json"));
    try testing.expectError(error.RequestFailed, parseResult(s, "{\"result\":\"0x1\""));
    try testing.expectError(error.RequestFailed, parseResult(s, ""));
}

test "NO_PROXY matches hosts and domain suffixes" {
    try testing.expect(noProxy("*", "node.example"));
    try testing.expect(noProxy("localhost, .example.com", "rpc.example.com"));
    try testing.expect(noProxy("example.com", "EXAMPLE.com"));
    try testing.expect(!noProxy("example.com", "badexample.com"));
    try testing.expect(!noProxy("", "127.0.0.1"));
}

test "URLs without a scheme are http" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const local = parseUrl(arena.allocator(), "127.0.0.1:8545").?;
    try testing.expectEqualStrings("http", local.scheme);
    try testing.expectEqual(8545, local.port);
    try testing.expectEqualStrings("https", parseUrl(arena.allocator(), "https://node.example/v1").?.scheme);
    try testing.expectEqual(null, parseUrl(arena.allocator(), "http://[bad"));
}
