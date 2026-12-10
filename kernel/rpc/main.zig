//! JSON-RPC 2.0: the client ops use to reach a node, and its transports.

const Scratch = @import("../Scratch.zig");

pub const Client = @import("client.zig").Client;
pub const Http = @import("Http.zig");

/// The client the kernel runs with.
pub const HttpClient = Client(Http);

/// How a request fails: the node could not be reached or did not answer
/// with a result, or the operation's scratch memory ran out.
pub const Error = error{RequestFailed} || Scratch.Error;

test {
    _ = @import("client.zig");
    _ = Http;
    _ = HttpClient;
}
