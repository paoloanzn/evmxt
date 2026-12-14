//! How ops reach a node: its transports (HTTP, WebSocket) and the JSON-RPC 2.0
//! client that runs over a transport.

const std = @import("std");
const Scratch = @import("../Scratch.zig");

pub const Client = @import("client.zig").Client;
pub const Http = @import("Http.zig");
pub const WebSocket = @import("WebSocket.zig");

/// The client the kernel runs with.
pub const HttpClient = Client(Http);

/// How a request fails: the node could not be reached or did not answer
/// with a result, or the operation's scratch memory ran out.
pub const Error = error{RequestFailed} || Scratch.Error;

/// NO_PROXY: "*" or a comma-separated list of hosts and domain suffixes.
pub fn noProxy(list: []const u8, host: []const u8) bool {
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

test {
    _ = @import("client.zig");
    _ = Http;
    _ = WebSocket;
    _ = HttpClient;
}

const testing = std.testing;

test "noProxy: hosts and domain suffixes" {
    try testing.expect(noProxy("*", "node.example"));
    try testing.expect(noProxy("localhost, .example.com", "rpc.example.com"));
    try testing.expect(noProxy("example.com", "EXAMPLE.com"));
    try testing.expect(!noProxy("example.com", "badexample.com"));
    try testing.expect(!noProxy("", "127.0.0.1"));
}
