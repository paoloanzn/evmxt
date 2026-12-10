//! Memory passed between two threads in frames. One thread, the producer,
//! fills frames in order; the other, the consumer, frees them in the same
//! order. The two share only the ring's tail position, so they never wait on
//! each other's allocations.
//!
//! Every frame has `frame_size` bytes while it is filled, then keeps only
//! what it used. A frame is half the ring and never wraps around its end, so
//! the producer waits only while unfreed frames hold more than half of it.

const std = @import("std");
const FixedBufferAllocator = std.heap.FixedBufferAllocator;

pub const Ring = struct {
    buffer: []align(alignment.toByteUnits()) u8,
    frame_size: usize,
    /// Producer only: where the last frame ended. Positions only grow; the
    /// offset in `buffer` is the position modulo its length.
    head: u64 = 0,
    /// Written by the consumer: every position before it is free.
    tail: std.atomic.Value(u64) = .init(0),
    /// Counts releases, so that a waiting producer can sleep on it.
    releases: std.atomic.Value(u32) = .init(0),
    /// Set while the producer sleeps, so that a release only makes a system
    /// call when someone waits for it.
    sleeping: std.atomic.Value(bool) = .init(false),

    /// Where frames start, and so the alignment the buffer needs.
    pub const alignment: std.mem.Alignment = .@"16";

    /// A frame being filled. The producer allocates from `bump`.
    pub const Frame = struct {
        start: u64,
        bump: FixedBufferAllocator,
    };

    pub fn init(buffer: []align(alignment.toByteUnits()) u8) Ring {
        return .{ .buffer = buffer, .frame_size = buffer.len / 2 };
    }

    /// Producer: start the next frame, or return null when the consumer has
    /// to release frames first.
    pub fn begin(r: *Ring) ?Frame {
        const len = r.buffer.len;
        var start = r.head;
        const offset: usize = @intCast(start % len);
        if (len - offset < r.frame_size) start += len - offset;
        if (start + r.frame_size - r.tail.load(.acquire) > len) return null;
        const at: usize = @intCast(start % len);
        return .{ .start = start, .bump = .init(r.buffer[at..][0..r.frame_size]) };
    }

    /// Producer: close the frame, keeping what it used. Returns its end,
    /// which the consumer passes to `release`.
    pub fn commit(r: *Ring, frame: *const Frame) u64 {
        r.head = frame.start + alignment.forward(frame.bump.end_index);
        return r.head;
    }

    /// Consumer: free every frame that ends at or before `end`, and wake a
    /// waiting producer.
    pub fn release(r: *Ring, io: std.Io, end: u64) void {
        r.tail.store(end, .release);
        r.wake(io);
    }

    /// Wake a waiting producer without releasing anything, so that it can
    /// notice a change of its own, such as a request to stop.
    pub fn wake(r: *Ring, io: std.Io) void {
        // Both sides are seq_cst: either this sees `sleeping`, or the
        // producer's wait sees the new count and does not sleep.
        _ = r.releases.fetchAdd(1, .seq_cst);
        if (r.sleeping.load(.seq_cst)) io.futexWake(u32, &r.releases.raw, 1);
    }

    /// Producer: sleep until a release after `seen`, a value read from
    /// `releases` before the `begin` that failed.
    pub fn waitRelease(r: *Ring, io: std.Io, seen: u32) std.Io.Cancelable!void {
        r.sleeping.store(true, .seq_cst);
        defer r.sleeping.store(false, .monotonic);
        return io.futexWait(u32, &r.releases.raw, seen);
    }
};

test "Ring: frames are freed in order and never wrap" {
    var buffer: [128]u8 align(16) = undefined;
    var ring: Ring = .init(&buffer);
    const io = std.testing.io;

    var first = ring.begin().?;
    _ = try first.bump.allocator().alloc(u8, 40);
    try std.testing.expectError(error.OutOfMemory, first.bump.allocator().alloc(u8, 32));
    const first_end = ring.commit(&first);
    try std.testing.expectEqual(48, first_end);

    // 80 bytes are left before the end: the next frame fits.
    var second = ring.begin().?;
    _ = try second.bump.allocator().alloc(u8, 64);
    const second_end = ring.commit(&second);
    try std.testing.expectEqual(112, second_end);

    // 16 bytes before the end are too few, so the next frame must start at
    // offset 0, which the first frame holds until it is released.
    try std.testing.expect(ring.begin() == null);
    const seen = ring.releases.load(.acquire);
    ring.release(io, first_end);
    try std.testing.expect(ring.releases.load(.acquire) != seen);
    // The second frame still holds offsets 48 to 64.
    try std.testing.expect(ring.begin() == null);
    ring.release(io, second_end);

    var third = ring.begin().?;
    try std.testing.expectEqual(@intFromPtr(&buffer), @intFromPtr((try third.bump.allocator().alloc(u8, 1)).ptr));
    try std.testing.expectEqual(144, ring.commit(&third));
}
