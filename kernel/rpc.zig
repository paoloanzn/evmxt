//! JSON-RPC 2.0: the client ops use to reach a node, and its transports.

const mem = @import("mem.zig");

pub const Client = @import("rpc/client.zig").Client;
pub const Http = @import("rpc/Http.zig");

/// The client the kernel runs with.
pub const HttpClient = Client(Http);

/// How a request fails: the node could not be reached or did not answer
/// with a result, or the operation's scratch memory ran out.
pub const Error = error{RequestFailed} || mem.Scratch.Error;

test {
    _ = @import("rpc/client.zig");
    _ = Http;
    _ = HttpClient;
}
