//! Values sent from one thread to another, each with a `Ring` frame that
//! holds the data it points to. The sender fills a frame, then sends a value
//! with it; the receiver frees the frame once it is done with the value.
//! Values arrive in send order. One thread sends and one receives.

const std = @import("std");
const Ring = @import("ring.zig").Ring;

pub fn Channel(comptime T: type) type {
    return struct {
        const Self = @This();

        ring: Ring,
        queue: std.Io.Queue(Item),
        closed: std.atomic.Value(bool) = .init(false),

        pub const Error = std.Io.QueueClosedError || std.Io.Cancelable;

        /// A sent value and where its frame ends. The receiver passes it to
        /// `release` once it is done with the value.
        pub const Item = struct {
            value: T,
            end: u64,
        };

        /// Frames come from `buffer`. `items` holds the values sent and not
        /// yet received, so its length is how many fit before `send` waits.
        pub fn init(buffer: []align(Ring.alignment.toByteUnits()) u8, items: []Item) Self {
            return .{ .ring = .init(buffer), .queue = .init(items) };
        }

        /// Sender: the next frame, or null while the receiver holds too much
        /// of the ring.
        pub fn tryBegin(c: *Self) ?Ring.Frame {
            return c.ring.begin();
        }

        /// Sender: the next frame, waiting for the receiver to free room.
        pub fn begin(c: *Self, io: std.Io) Error!Ring.Frame {
            while (true) {
                const seen = c.ring.releases.load(.acquire);
                if (c.ring.begin()) |frame| return frame;
                if (c.closed.load(.acquire)) return error.Closed;
                try c.ring.waitRelease(io, seen);
            }
        }

        /// Sender: close the frame and send `value` with it, waiting while
        /// `items` is full.
        pub fn send(c: *Self, io: std.Io, frame: *const Ring.Frame, value: T) Error!void {
            try c.queue.putOne(io, .{ .value = value, .end = c.ring.commit(frame) });
        }

        /// Receiver: the next value, waiting for one.
        pub fn receive(c: *Self, io: std.Io) Error!Item {
            return c.queue.getOne(io);
        }

        /// Receiver: the next value, or null when none has been sent yet.
        pub fn tryReceive(c: *Self, io: std.Io) Error!?Item {
            var item: [1]Item = undefined;
            return if (try c.queue.get(io, &item, 0) == 0) null else item[0];
        }

        /// Receiver: free the frame of `item` and every frame before it.
        pub fn release(c: *Self, io: std.Io, item: *const Item) void {
            c.ring.release(io, item.end);
        }

        /// Stop the channel: sending fails, and a sender waiting in `begin`
        /// returns error.Closed. Values already sent can still be received.
        pub fn close(c: *Self, io: std.Io) void {
            c.closed.store(true, .release);
            c.queue.close(io);
            c.ring.wake(io);
        }

        pub fn isClosed(c: *const Self) bool {
            return c.closed.load(.acquire);
        }
    };
}

test "Channel: values arrive in order with their frames" {
    var buffer: [128]u8 align(16) = undefined;
    var items: [2]Channel(u8).Item = undefined;
    var channel: Channel(u8) = .init(&buffer, &items);
    const io = std.testing.io;

    try std.testing.expectEqual(null, try channel.tryReceive(io));
    var first = channel.tryBegin().?;
    _ = try first.bump.allocator().alloc(u8, 40);
    try channel.send(io, &first, 1);
    var second = try channel.begin(io);
    _ = try second.bump.allocator().alloc(u8, 64);
    try channel.send(io, &second, 2);
    // The ring has no room for a third frame until the first is released.
    try std.testing.expect(channel.tryBegin() == null);

    const one = (try channel.tryReceive(io)).?;
    try std.testing.expectEqual(1, one.value);
    channel.release(io, &one);
    const two = try channel.receive(io);
    try std.testing.expectEqual(2, two.value);
    try std.testing.expect(channel.tryBegin() == null);
    channel.release(io, &two);
    try std.testing.expect(channel.tryBegin() != null);
}

test "Channel: close stops a waiting sender and later sends" {
    var buffer: [64]u8 align(16) = undefined;
    var items: [2]Channel(u8).Item = undefined;
    var channel: Channel(u8) = .init(&buffer, &items);
    const io = std.testing.io;

    var frame = try channel.begin(io);
    _ = try frame.bump.allocator().alloc(u8, 32);
    try channel.send(io, &frame, 1);
    var next = try channel.begin(io);
    _ = try next.bump.allocator().alloc(u8, 32);
    try channel.send(io, &next, 2);

    channel.close(io);
    try std.testing.expect(channel.isClosed());
    try std.testing.expectError(error.Closed, channel.begin(io));
    try std.testing.expectError(error.Closed, channel.send(io, &frame, 3));
    // What was sent before the close is still there.
    try std.testing.expectEqual(1, (try channel.receive(io)).value);
    try std.testing.expectEqual(2, (try channel.receive(io)).value);
    try std.testing.expectError(error.Closed, channel.receive(io));
}
