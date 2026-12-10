//! The HTTP(S) transport for rpc.Client: POSTs each request body to the
//! node at the configured URL.
//!
//! It is created once at startup (Heap tier): its connections and TLS state
//! are reused between requests. Each reply lives in the calling operation's
//! scratch memory.

const std = @import("std");
const mem = @import("../mem.zig");
const rpc = @import("../rpc.zig");

const Scratch = mem.Scratch;

const Http = @This();

/// The URL from config.lua; empty means no node is configured.
url: [:0]const u8,
/// Null when the URL cannot be parsed: every request then fails.
uri: ?std.Uri,
http: std.http.Client,
/// The scheme-completed URL and proxy settings, freed with the transport.
arena: std.heap.ArenaAllocator,

/// Like curl, a URL without a scheme is http, and a proxy comes from the
/// usual environment variables unless NO_PROXY covers the node's host.
/// Only http URLs use it: std.http in Zig 0.17 does not start TLS inside
/// a CONNECT tunnel, so https URLs always connect directly.
pub fn init(h: *Http, heap: *const mem.Heap, io: std.Io, url: [:0]const u8, environ: *const std.process.Environ.Map) void {
    h.* = .{
        .url = url,
        .uri = null,
        .http = .{ .allocator = heap.gpa, .io = io },
        .arena = .init(heap.gpa),
    };
    h.uri = parseUrl(h.arena.allocator(), url);
    const uri = h.uri orelse return;
    var host: [std.Io.net.HostName.max_len]u8 = undefined;
    const host_name = std.Io.net.HostName.fromUri(uri, &host) catch return;
    if (noProxy(environ.get("no_proxy") orelse environ.get("NO_PROXY") orelse "", host_name.bytes)) return;
    // Without a proxy the request goes direct, as curl does on a bad proxy variable.
    h.http.initDefaultProxies(h.arena.allocator(), environ) catch {};
    h.http.https_proxy = null;
}

pub fn deinit(h: *Http) void {
    h.http.deinit();
    h.arena.deinit();
}

/// Whether config.lua names a node.
pub fn configured(h: *const Http) bool {
    return h.url.len != 0;
}

/// POST `body` as JSON and return the reply's body in scratch memory. A
/// transport failure or an HTTP status of 400 or more is RequestFailed.
pub fn post(h: *Http, s: Scratch, body: []const u8) rpc.Error![]const u8 {
    const uri = h.uri orelse return error.RequestFailed;
    var request = h.http.request(.POST, uri, .{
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
    return response.reader(&transfer).allocRemaining(s.allocator(), .unlimited) catch |err| switch (err) {
        error.OutOfMemory => error.ScratchFull,
        else => error.RequestFailed,
    };
}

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

const testing = std.testing;

test "noProxy: hosts and domain suffixes" {
    try testing.expect(noProxy("*", "node.example"));
    try testing.expect(noProxy("localhost, .example.com", "rpc.example.com"));
    try testing.expect(noProxy("example.com", "EXAMPLE.com"));
    try testing.expect(!noProxy("example.com", "badexample.com"));
    try testing.expect(!noProxy("", "127.0.0.1"));
}

test "parseUrl: no scheme means http" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const local = parseUrl(arena.allocator(), "127.0.0.1:8545").?;
    try testing.expectEqualStrings("http", local.scheme);
    try testing.expectEqual(8545, local.port);
    try testing.expectEqualStrings("https", parseUrl(arena.allocator(), "https://node.example/v1").?.scheme);
    try testing.expectEqual(null, parseUrl(arena.allocator(), "http://[bad"));
}
