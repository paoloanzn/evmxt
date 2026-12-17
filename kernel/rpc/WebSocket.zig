//! The WebSocket transport (RFC 6455, client side): one connection to the
//! node at a ws:// or wss:// URL, carrying one text message at a time and
//! returning the messages the node sends back.
//!
//! It is created once at startup and connects then. Its buffers are in
//! Static; its CA certificates are read once, on the gpa, and reconnecting
//! allocates nothing. A failed send or receive closes the connection, and
//! the next send opens a new one.
//!
//! A node may close a connection it has received no message on for
//! `max_idle`, and may not count pings as messages, so pings never reset
//! that clock. Before a send, a connection idle for half that is pinged and
//! must answer within `reply_timeout`, and one idle for all of it is
//! replaced.
//!
//! Like curl, a proxy comes from the usual environment variables unless
//! NO_PROXY covers the node's host; the connection is tunnelled through it
//! with HTTP CONNECT, and TLS runs inside the tunnel.

const std = @import("std");
const rpc = @import("main.zig");

const Io = std.Io;
const Scratch = @import("../Scratch.zig");
const Static = @import("../Static.zig");
const tls = std.crypto.tls;

const WebSocket = @This();

pub const Options = struct {
    /// How long the node keeps a connection it receives nothing on.
    max_idle: Io.Duration,
    /// The longest a read waits for the node.
    reply_timeout: Io.Duration = .fromSeconds(10),
    /// Connect at the first send rather than in `init`.
    lazy: bool = false,
};

/// What a send or receive fails with. A receive also fails with
/// `error.ScratchFull` when the message does not fit in scratch memory.
pub const Error = error{RequestFailed};

/// The memory `init` takes from Static.
pub const static_size = 4 * tls.Client.min_buffer_len + 512;

/// The URL from config.lua; empty means no node is configured.
url: [:0]const u8,
/// Null when the URL is not a ws:// or wss:// URL: every send then fails.
endpoint: ?Endpoint,
/// Null when no proxy applies to the node's host.
proxy: ?Endpoint,
/// The proxy's `Proxy-Authorization` value, when its URL holds credentials.
proxy_authorization: ?[]const u8,
options: Options,
io: Io,
/// Only for freeing the CA certificates.
gpa: std.mem.Allocator,
ca_bundle: std.crypto.Certificate.Bundle,
ca_lock: Io.RwLock,
buffers: Buffers,
/// Whether `connection` is open.
open: bool,
connection: Connection,
/// When this connection last sent a message, or opened.
last_sent: Io.Timestamp,

const Endpoint = struct {
    host: []const u8,
    port: u16,
    /// Path and query of the request line; "/" when the URL has none.
    target: []const u8,
    secure: bool,
};

const Buffers = struct {
    socket_in: []u8,
    socket_out: []u8,
    tls_in: []u8,
    tls_out: []u8,
};

const Connection = struct {
    stream: Io.net.Stream,
    socket_reader: TimedReader,
    socket_writer: Io.net.Stream.Writer,
    /// Unused on a ws:// connection.
    tls: tls.Client,
};

/// Read the URL and proxy settings, then connect unless `options.lazy`. A
/// failed connection is not an error here: the first send tries again.
pub fn init(
    ws: *WebSocket,
    gpa: std.mem.Allocator,
    static: Static,
    io: Io,
    url: [:0]const u8,
    environ: *const std.process.Environ.Map,
    options: Options,
) Static.Error!void {
    ws.* = .{
        .url = url,
        .endpoint = parseEndpoint(url),
        .proxy = null,
        .proxy_authorization = null,
        .options = options,
        .io = io,
        .gpa = gpa,
        .ca_bundle = .empty,
        .ca_lock = .init,
        .buffers = .{
            .socket_in = try static.alloc(u8, tls.Client.min_buffer_len),
            .socket_out = try static.alloc(u8, tls.Client.min_buffer_len),
            .tls_in = try static.alloc(u8, tls.Client.min_buffer_len),
            .tls_out = try static.alloc(u8, tls.Client.min_buffer_len),
        },
        .open = false,
        .connection = undefined,
        .last_sent = .zero,
    };
    const endpoint = ws.endpoint orelse return;
    if (!rpc.noProxy(environ.get("no_proxy") orelse environ.get("NO_PROXY") orelse "", endpoint.host)) {
        const names: [2][]const u8 = if (endpoint.secure) .{ "https_proxy", "HTTPS_PROXY" } else .{ "http_proxy", "HTTP_PROXY" };
        const proxy_url = environ.get(names[0]) orelse environ.get(names[1]) orelse "";
        if (proxy_url.len != 0) {
            // As with a bad proxy variable in curl, a proxy that cannot be read is skipped.
            ws.proxy = parseProxy(proxy_url);
            if (ws.proxy != null) ws.proxy_authorization = proxyAuthorization(static, proxy_url);
        }
    }
    if (endpoint.secure) ws.ca_bundle.rescan(gpa, io, Io.Clock.real.now(io)) catch {};
    if (!options.lazy) ws.connect() catch {};
}

pub fn deinit(ws: *WebSocket) void {
    ws.close();
    ws.ca_bundle.deinit(ws.gpa);
}

/// Whether config.lua names a node.
pub fn configured(ws: *const WebSocket) bool {
    return ws.url.len != 0;
}

/// Send `text` as one text message, reconnecting first if the connection
/// is closed or has been idle too long.
pub fn send(ws: *WebSocket, text: []const u8) Error!void {
    if (ws.open) {
        const idle = ws.last_sent.durationTo(Io.Clock.awake.now(ws.io)).nanoseconds;
        if (idle >= ws.options.max_idle.nanoseconds) {
            ws.close();
        } else if (2 * idle >= ws.options.max_idle.nanoseconds) {
            // A ping that fails has closed the connection.
            ws.ping() catch {};
        }
    }
    if (!ws.open) try ws.connect();
    writeFrame(ws.writer(), .text, text, ws.maskKey()) catch return ws.fail();
    ws.flush() catch return ws.fail();
    ws.last_sent = Io.Clock.awake.now(ws.io);
}

/// The next text or binary message from the node, in scratch memory.
/// Pings are answered and pongs are skipped on the way.
pub fn receive(ws: *WebSocket, s: Scratch) (Error || Scratch.Error)![]const u8 {
    if (!ws.open) return error.RequestFailed;
    var message: std.ArrayList(u8) = .empty;
    var started = false;
    while (true) {
        const frame = readHeader(ws.reader()) catch return ws.fail();
        if (frame.opcode.isControl()) {
            switch (try ws.control(frame)) {
                .pong => continue,
            }
        }
        // A message starts with a text or binary frame and continues with
        // continuation frames.
        if ((frame.opcode == .continuation) != started) return ws.fail();
        started = true;
        // The rest of a message that does not fit is still on the
        // connection, so the connection goes with it.
        const length = std.math.cast(usize, frame.length) orelse return ws.failFull();
        const total = std.math.add(usize, message.items.len, length) catch return ws.failFull();
        message.ensureTotalCapacityPrecise(s.allocator(), total) catch return ws.failFull();
        const payload = message.addManyAsSliceAssumeCapacity(length);
        ws.reader().readSliceAll(payload) catch return ws.fail();
        if (frame.final) return message.items;
    }
}

/// Close the connection, if open. The node is told when it can be.
pub fn close(ws: *WebSocket) void {
    if (!ws.open) return;
    ws.open = false;
    const c = &ws.connection;
    if (writeFrame(ws.writer(), .close, &.{}, ws.maskKey())) |_| ws.flush() catch {} else |_| {}
    c.stream.close(ws.io);
}

fn fail(ws: *WebSocket) error{RequestFailed} {
    ws.close();
    return error.RequestFailed;
}

fn failFull(ws: *WebSocket) Scratch.Error {
    ws.close();
    return error.ScratchFull;
}

/// Open a connection: TCP, then the proxy tunnel, TLS and the WebSocket
/// handshake as needed.
fn connect(ws: *WebSocket) Error!void {
    const endpoint = ws.endpoint orelse return error.RequestFailed;
    const io = ws.io;
    const hop = ws.proxy orelse endpoint;
    const host = Io.net.HostName.init(hop.host) catch return error.RequestFailed;
    // Zig 0.17's std cannot time out a connect, so the system's limit applies.
    const stream = host.connect(io, hop.port, .{ .mode = .stream }) catch return error.RequestFailed;
    // Until the handshake is done there is no WebSocket to close politely.
    errdefer stream.close(io);
    const c = &ws.connection;
    c.* = .{
        .stream = stream,
        .socket_reader = .init(stream, io, ws.buffers.socket_in, ws.options.reply_timeout),
        .socket_writer = stream.writer(io, ws.buffers.socket_out),
        .tls = undefined,
    };
    // Messages are small and latency matters: send each one at once. If the
    // option cannot be set, the default still works.
    std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, std.mem.asBytes(&@as(c_int, 1))) catch {};

    if (ws.proxy != null) {
        writeConnect(&c.socket_writer.interface, endpoint, ws.proxy_authorization) catch return error.RequestFailed;
        c.socket_writer.interface.flush() catch return error.RequestFailed;
        readConnectReply(&c.socket_reader.interface) catch return error.RequestFailed;
    }
    if (endpoint.secure) {
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        io.random(&entropy);
        c.tls = tls.Client.init(&c.socket_reader.interface, &c.socket_writer.interface, .{
            .host = .{ .explicit = endpoint.host },
            // A chain the certificates cannot verify fails here rather than
            // rescanning them during an operation.
            .ca = .{ .bundle = .{ .gpa = std.mem.Allocator.failing, .io = io, .lock = &ws.ca_lock, .bundle = &ws.ca_bundle } },
            .read_buffer = ws.buffers.tls_in,
            .write_buffer = ws.buffers.tls_out,
            .entropy = &entropy,
            .realtime_now = Io.Clock.real.now(io),
        }) catch return error.RequestFailed;
    }

    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    var key: [24]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &nonce);
    writeHandshake(ws.writer(), endpoint, &key) catch return error.RequestFailed;
    ws.flush() catch return error.RequestFailed;
    readHandshakeReply(ws.reader(), &key) catch return error.RequestFailed;
    ws.open = true;
    ws.last_sent = Io.Clock.awake.now(io);
}

/// Ping the node and wait for its pong. Messages that arrive first are
/// dropped: with one request at a time, nothing is waiting for them.
fn ping(ws: *WebSocket) Error!void {
    var payload: [8]u8 = undefined;
    ws.io.random(&payload);
    writeFrame(ws.writer(), .ping, &payload, ws.maskKey()) catch return ws.fail();
    ws.flush() catch return ws.fail();
    while (true) {
        const frame = readHeader(ws.reader()) catch return ws.fail();
        if (!frame.opcode.isControl()) {
            ws.reader().discardAll64(frame.length) catch return ws.fail();
            continue;
        }
        if (frame.opcode == .pong and frame.length == payload.len) {
            const echo = ws.reader().takeArray(payload.len) catch return ws.fail();
            if (std.mem.eql(u8, echo, &payload)) return;
            continue;
        }
        _ = try ws.control(frame);
    }
}

const Handled = enum { pong };

/// Handle a control frame whose header was just read: answer a ping, skip
/// a pong, and fail on a close.
fn control(ws: *WebSocket, frame: Header) Error!Handled {
    // Control frames carry at most 125 bytes and are never fragmented.
    if (!frame.final or frame.length > 125) return ws.fail();
    var payload: [125]u8 = undefined;
    const data = payload[0..@intCast(frame.length)];
    ws.reader().readSliceAll(data) catch return ws.fail();
    switch (frame.opcode) {
        .ping => {
            writeFrame(ws.writer(), .pong, data, ws.maskKey()) catch return ws.fail();
            ws.flush() catch return ws.fail();
            return .pong;
        },
        .pong => return .pong,
        else => return ws.fail(),
    }
}

fn reader(ws: *WebSocket) *Io.Reader {
    const c = &ws.connection;
    return if (ws.endpoint.?.secure) &c.tls.reader else &c.socket_reader.interface;
}

fn writer(ws: *WebSocket) *Io.Writer {
    const c = &ws.connection;
    return if (ws.endpoint.?.secure) &c.tls.writer else &c.socket_writer.interface;
}

/// Push what is buffered onto the network, through TLS when it is used.
fn flush(ws: *WebSocket) Io.Writer.Error!void {
    const c = &ws.connection;
    if (ws.endpoint.?.secure) try c.tls.writer.flush();
    try c.socket_writer.interface.flush();
}

fn maskKey(ws: *WebSocket) [4]u8 {
    var key: [4]u8 = undefined;
    ws.io.random(&key);
    return key;
}

/// Reads the socket like `Io.net.Stream.Reader`, failing a read that waits
/// longer than `timeout`. (A socket receive timeout cannot be used: Zig
/// 0.17's std treats the error it causes as a bug and panics.)
const TimedReader = struct {
    io: Io,
    interface: Io.Reader,
    stream: Io.net.Stream,
    timeout: Io.Duration,

    fn init(stream: Io.net.Stream, io: Io, buffer: []u8, timeout: Io.Duration) TimedReader {
        return .{
            .io = io,
            .interface = .{
                .vtable = &.{ .stream = streamImpl, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
            .stream = stream,
            .timeout = timeout,
        };
    }

    fn streamImpl(io_r: *Io.Reader, io_w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *Io.Reader, data: [][]u8) Io.Reader.Error!usize {
        const r: *TimedReader = @alignCast(@fieldParentPtr("interface", io_r));
        var iovecs_buffer: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const result = r.io.operateTimeout(.{ .net_read = .{
            .socket_handle = r.stream.socket.handle,
            .data = iovecs_buffer[0..dest_n],
        } }, .{ .duration = .{ .raw = r.timeout, .clock = .awake } }) catch return error.ReadFailed;
        const read = result.net_read catch return error.ReadFailed;
        if (read.data_len == 0) return error.EndOfStream;
        // Bytes beyond `data` went into the buffer.
        if (read.data_len > data_size) {
            io_r.end += read.data_len - data_size;
            return data_size;
        }
        return read.data_len;
    }
};

fn parseEndpoint(url: []const u8) ?Endpoint {
    const uri = std.Uri.parse(url) catch return null;
    const secure = if (std.ascii.eqlIgnoreCase(uri.scheme, "wss"))
        true
    else if (std.ascii.eqlIgnoreCase(uri.scheme, "ws"))
        false
    else
        return null;
    const host = (uri.host orelse return null).percent_encoded;
    if (host.len == 0) return null;
    // The request target is the URL after its authority, up to any fragment.
    const after_host = std.mem.indexOf(u8, url, "://").? + 3;
    const path_start = std.mem.indexOfAnyPos(u8, url, after_host, "/?#") orelse url.len;
    const path_end = std.mem.indexOfScalarPos(u8, url, path_start, '#') orelse url.len;
    const target = url[path_start..path_end];
    return .{
        .host = host,
        .port = uri.port orelse if (secure) 443 else 80,
        .target = if (target.len == 0 or target[0] == '?') "/" else target,
        .secure = secure,
    };
}

/// An http:// proxy URL (or one without a scheme), as the target of
/// CONNECT.
fn parseProxy(url: []const u8) ?Endpoint {
    const has_scheme = std.mem.indexOf(u8, url, "://") != null;
    var buffer: [512]u8 = undefined;
    const full = if (has_scheme) url else std.fmt.bufPrint(&buffer, "http://{s}", .{url}) catch return null;
    const uri = std.Uri.parse(full) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return null;
    const host = (uri.host orelse return null).percent_encoded;
    if (host.len == 0) return null;
    // A host from a URL without a scheme points into `buffer`: find it in `url`.
    const start = std.mem.indexOf(u8, url, host) orelse return null;
    return .{ .host = url[start..][0..host.len], .port = uri.port orelse 80, .target = "", .secure = false };
}

/// `Basic base64(user:password)` for a proxy URL with credentials.
fn proxyAuthorization(static: Static, url: []const u8) ?[]const u8 {
    const after_scheme = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    const authority_end = std.mem.indexOfAnyPos(u8, url, after_scheme, "/?#") orelse url.len;
    const at = std.mem.lastIndexOfScalar(u8, url[after_scheme..authority_end], '@') orelse return null;
    const user_info = url[after_scheme..][0..at];
    var decoded: [256]u8 = undefined;
    const plain = std.Uri.percentDecodeBackwards(&decoded, user_info);
    const prefix = "Basic ";
    const value = static.alloc(u8, prefix.len + std.base64.standard.Encoder.calcSize(plain.len)) catch return null;
    @memcpy(value[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(value[prefix.len..], plain);
    return value;
}

fn writeConnect(w: *Io.Writer, endpoint: Endpoint, authorization: ?[]const u8) Io.Writer.Error!void {
    try w.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{ endpoint.host, endpoint.port, endpoint.host, endpoint.port });
    if (authorization) |value| try w.print("Proxy-Authorization: {s}\r\n", .{value});
    try w.writeAll("\r\n");
}

/// A proxy opens the tunnel with any 2xx status.
fn readConnectReply(r: *Io.Reader) !void {
    const status = try readStatus(r);
    if (status < 200 or status > 299) return error.TunnelRefused;
    while (try readHeaderLine(r)) |_| {}
}

fn writeHandshake(w: *Io.Writer, endpoint: Endpoint, key: *const [24]u8) Io.Writer.Error!void {
    try w.print("GET {s} HTTP/1.1\r\nHost: {s}", .{ endpoint.target, endpoint.host });
    if (endpoint.port != @as(u16, if (endpoint.secure) 443 else 80)) try w.print(":{d}", .{endpoint.port});
    try w.print("\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n", .{key});
}

/// The node must switch protocols and prove it read our key.
fn readHandshakeReply(r: *Io.Reader, key: *const [24]u8) !void {
    if (try readStatus(r) != 101) return error.HandshakeRefused;
    const expected = acceptKey(key);
    var accepted = false;
    while (try readHeaderLine(r)) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.HandshakeRefused;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) accepted = std.mem.eql(u8, value, &expected);
        // No extension was asked for, so none may be in use.
        if (std.ascii.eqlIgnoreCase(name, "sec-websocket-extensions")) return error.HandshakeRefused;
    }
    if (!accepted) return error.HandshakeRefused;
}

/// The Sec-WebSocket-Accept value proving a node read `key`.
fn acceptKey(key: *const [24]u8) [28]u8 {
    var sha1: std.crypto.hash.Sha1 = .init(.{});
    sha1.update(key);
    sha1.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var accept: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&accept, &sha1.finalResult());
    return accept;
}

/// The status code of an HTTP/1.x status line.
fn readStatus(r: *Io.Reader) !u16 {
    const line = (try readHeaderLine(r)) orelse return error.BadStatusLine;
    if (!std.mem.startsWith(u8, line, "HTTP/1.") or line.len < 12 or line[8] != ' ') return error.BadStatusLine;
    return std.fmt.parseInt(u16, line[9..12], 10) catch error.BadStatusLine;
}

/// The next line of an HTTP head without its line ending, or null at the
/// empty line that ends the head.
fn readHeaderLine(r: *Io.Reader) !?[]const u8 {
    const line = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
    return if (line.len == 0) null else line;
}

const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,

    fn isControl(opcode: Opcode) bool {
        return @backingInt(opcode) >= 8;
    }
};

const Header = struct {
    final: bool,
    opcode: Opcode,
    length: u64,
};

/// Read a frame header from the node. Its frames are never masked, use no
/// extension bits, and name a known opcode.
fn readHeader(r: *Io.Reader) !Header {
    const bytes = try r.takeArray(2);
    const opcode: Opcode = @fromBackingInt(@intCast(@as(u4, @truncate(bytes[0]))));
    if (bytes[0] & 0x70 != 0 or bytes[1] & 0x80 != 0) return error.BadFrame;
    switch (opcode) {
        .continuation, .text, .binary, .close, .ping, .pong => {},
        _ => return error.BadFrame,
    }
    const length: u64 = switch (bytes[1] & 0x7f) {
        126 => try r.takeInt(u16, .big),
        127 => try r.takeInt(u64, .big),
        else => |n| n,
    };
    return .{ .final = bytes[0] & 0x80 != 0, .opcode = opcode, .length = length };
}

/// Write one final frame. A client masks every frame it sends.
fn writeFrame(w: *Io.Writer, opcode: Opcode, payload: []const u8, mask: [4]u8) Io.Writer.Error!void {
    var header: [14]u8 = undefined;
    header[0] = 0x80 | @as(u8, @backingInt(opcode));
    var len: usize = 2;
    if (payload.len < 126) {
        header[1] = 0x80 | @as(u8, @intCast(payload.len));
    } else if (payload.len <= std.math.maxInt(u16)) {
        header[1] = 0x80 | 126;
        std.mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
        len = 4;
    } else {
        header[1] = 0x80 | 127;
        std.mem.writeInt(u64, header[2..10], payload.len, .big);
        len = 10;
    }
    @memcpy(header[len..][0..4], &mask);
    try w.writeAll(header[0 .. len + 4]);
    var chunk: [512]u8 = undefined;
    var offset: usize = 0;
    while (offset < payload.len) {
        const part = payload[offset..@min(payload.len, offset + chunk.len)];
        for (part, chunk[0..part.len], offset..) |byte, *out, i| out.* = byte ^ mask[i % 4];
        try w.writeAll(chunk[0..part.len]);
        offset += part.len;
    }
}

const testing = std.testing;

test "acceptKey: RFC 6455 example" {
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
}

test "writeFrame: RFC 6455 masked Hello" {
    var out: [32]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try writeFrame(&w, .text, "Hello", .{ 0x37, 0xfa, 0x21, 0x3d });
    try testing.expectEqualSlices(u8, &.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, w.buffered());
}

test "writeFrame: 16- and 64-bit lengths" {
    const payload: [70000]u8 = @splat(0);
    var out: [70016]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try writeFrame(&w, .binary, payload[0..256], .{ 1, 2, 3, 4 });
    try testing.expectEqualSlices(u8, &.{ 0x82, 0xfe, 0x01, 0x00, 1, 2, 3, 4 }, w.buffered()[0..8]);
    // Zeros masked are the mask.
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 1, 2, 3, 4 }, w.buffered()[8..16]);
    w = .fixed(&out);
    try writeFrame(&w, .binary, &payload, .{ 0, 0, 0, 0 });
    try testing.expectEqualSlices(u8, &.{ 0x82, 0xff, 0, 0, 0, 0, 0, 1, 0x11, 0x70 }, w.buffered()[0..10]);
    try testing.expectEqual(14 + payload.len, w.buffered().len);
}

test "readHeader: RFC 6455 examples" {
    var r: Io.Reader = .fixed(&.{ 0x81, 0x05, 'H', 'e', 'l', 'l', 'o' });
    try testing.expectEqual(Header{ .final = true, .opcode = .text, .length = 5 }, try readHeader(&r));
    r = .fixed(&.{ 0x01, 0x03, 'H', 'e', 'l' });
    try testing.expectEqual(Header{ .final = false, .opcode = .text, .length = 3 }, try readHeader(&r));
    r = .fixed(&.{ 0x89, 0x05 });
    try testing.expectEqual(Header{ .final = true, .opcode = .ping, .length = 5 }, try readHeader(&r));
    r = .fixed(&.{ 0x82, 0x7e, 0x01, 0x00 });
    try testing.expectEqual(Header{ .final = true, .opcode = .binary, .length = 256 }, try readHeader(&r));
    r = .fixed(&.{ 0x82, 0x7f, 0, 0, 0, 0, 0, 1, 0, 0 });
    try testing.expectEqual(Header{ .final = true, .opcode = .binary, .length = 65536 }, try readHeader(&r));
}

test "readHeader: refuses masked, extension and unknown frames" {
    var r: Io.Reader = .fixed(&.{ 0x81, 0x85, 0, 0, 0, 0 });
    try testing.expectError(error.BadFrame, readHeader(&r));
    r = .fixed(&.{ 0xc1, 0x00 });
    try testing.expectError(error.BadFrame, readHeader(&r));
    r = .fixed(&.{ 0x83, 0x00 });
    try testing.expectError(error.BadFrame, readHeader(&r));
}

test "parseEndpoint: schemes, ports and targets" {
    try testing.expectEqualDeep(Endpoint{ .host = "node.example.com", .port = 443, .target = "/ws", .secure = true }, parseEndpoint("wss://node.example.com/ws").?);
    try testing.expectEqualDeep(Endpoint{ .host = "127.0.0.1", .port = 8545, .target = "/", .secure = false }, parseEndpoint("ws://127.0.0.1:8545").?);
    try testing.expectEqualDeep(Endpoint{ .host = "node", .port = 80, .target = "/a?b=1", .secure = false }, parseEndpoint("ws://node/a?b=1#c").?);
    try testing.expectEqualStrings("/", parseEndpoint("ws://node?x").?.target);
    try testing.expectEqual(null, parseEndpoint("https://node/ws"));
    try testing.expectEqual(null, parseEndpoint("node/ws"));
    try testing.expectEqual(null, parseEndpoint(""));
}

test "parseProxy and proxyAuthorization" {
    try testing.expectEqualDeep(Endpoint{ .host = "127.0.0.1", .port = 32947, .target = "", .secure = false }, parseProxy("http://127.0.0.1:32947").?);
    try testing.expectEqualDeep(Endpoint{ .host = "proxy", .port = 80, .target = "", .secure = false }, parseProxy("proxy").?);
    try testing.expectEqual(null, parseProxy("socks5://proxy:1080"));
    var bytes: [256]u8 = undefined;
    var owner: std.heap.FixedBufferAllocator = .init(&bytes);
    const static: Static = .init(&owner);
    try testing.expectEqualStrings("Basic dXNlcjpwQHNz", proxyAuthorization(static, "http://user:p%40ss@proxy:3128").?);
    try testing.expectEqual(null, proxyAuthorization(static, "http://proxy:3128"));
}

test "handshake: request and accepted reply" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    var out: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try writeHandshake(&w, parseEndpoint("wss://node.example.com/ws").?, key);
    try testing.expectEqualStrings("GET /ws HTTP/1.1\r\nHost: node.example.com\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", w.buffered());
    w = .fixed(&out);
    try writeHandshake(&w, parseEndpoint("ws://127.0.0.1:9000").?, key);
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "GET / HTTP/1.1\r\nHost: 127.0.0.1:9000\r\n"));

    var r: Io.Reader = .fixed("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
        "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n\x81\x00");
    try readHandshakeReply(&r, key);
    try testing.expectEqual(0x81, try r.takeByte());
}

test "handshake: refused replies" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    var r: Io.Reader = .fixed("HTTP/1.1 200 OK\r\n\r\n");
    try testing.expectError(error.HandshakeRefused, readHandshakeReply(&r, key));
    r = .fixed("HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: wrong\r\n\r\n");
    try testing.expectError(error.HandshakeRefused, readHandshakeReply(&r, key));
    r = .fixed("HTTP/1.1 101 Switching Protocols\r\n\r\n");
    try testing.expectError(error.HandshakeRefused, readHandshakeReply(&r, key));
    r = .fixed("HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n" ++
        "Sec-WebSocket-Extensions: permessage-deflate\r\n\r\n");
    try testing.expectError(error.HandshakeRefused, readHandshakeReply(&r, key));
}

test "proxy tunnel: request and reply" {
    var out: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&out);
    try writeConnect(&w, parseEndpoint("wss://node.example.com/ws").?, "Basic eDp5");
    try testing.expectEqualStrings("CONNECT node.example.com:443 HTTP/1.1\r\nHost: node.example.com:443\r\n" ++
        "Proxy-Authorization: Basic eDp5\r\n\r\n", w.buffered());
    var r: Io.Reader = .fixed("HTTP/1.1 200 Connection Established\r\nVia: x\r\n\r\nTLS");
    try readConnectReply(&r);
    try testing.expectEqualStrings("TLS", try r.take(3));
    r = .fixed("HTTP/1.1 403 Forbidden\r\n\r\n");
    try testing.expectError(error.TunnelRefused, readConnectReply(&r));
}
