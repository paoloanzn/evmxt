//! A bump allocator over a fixed buffer. Each allocation moves an index
//! forward and only `reset` frees memory, so allocating is a bounds check and
//! a pointer bump, with no call through the `std.mem.Allocator` interface.

const std = @import("std");
const FixedBufferAllocator = std.heap.FixedBufferAllocator;

pub const Bump = struct {
    fba: FixedBufferAllocator,

    /// Allocate from `buffer`, which must outlive the Bump.
    pub fn init(buffer: []u8) Bump {
        return .{ .fba = .init(buffer) };
    }

    /// `n` items of `T`, or null when they do not fit.
    pub fn alloc(b: *Bump, comptime T: type, n: usize) ?[]T {
        return b.alignedAlloc(T, .of(T), n);
    }

    /// Like `alloc`, for callers that want more alignment than `T` has.
    pub fn alignedAlloc(
        b: *Bump,
        comptime T: type,
        comptime alignment: std.mem.Alignment,
        n: usize,
    ) ?[]align(alignment.toByteUnits()) T {
        const size = std.math.mul(usize, @sizeOf(T), n) catch return null;
        // Also keeps the end index from overflowing.
        if (size > b.fba.buffer.len) return null;
        const ptr = FixedBufferAllocator.alloc(&b.fba, size, alignment, 0) orelse return null;
        const items: [*]align(alignment.toByteUnits()) T = @ptrCast(@alignCast(ptr));
        return items[0..n];
    }

    /// For std APIs that take an allocator. Their OutOfMemory means the
    /// buffer is full. Memory they free is reclaimed only when it is the
    /// latest allocation.
    pub fn allocator(b: *Bump) std.mem.Allocator {
        return b.fba.allocator();
    }

    /// Bytes taken so far, counted from the start of the buffer.
    pub fn used(b: *const Bump) usize {
        return b.fba.end_index;
    }

    /// Free everything at once.
    pub fn reset(b: *Bump) void {
        b.fba.reset();
    }
};

test "Bump: full buffer and reuse after reset" {
    var bytes: [64]u8 align(8) = undefined;
    var b: Bump = .init(&bytes);

    _ = b.alloc(u8, 48).?;
    try std.testing.expect(b.alloc(u8, 32) == null);
    try std.testing.expect(b.alloc(u64, std.math.maxInt(usize)) == null);
    try std.testing.expectEqual(48, b.used());

    b.reset();
    const words = b.alloc(u64, 8).?;
    try std.testing.expectEqual(8, words.len);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(words.ptr), @alignOf(u64)));
}

test "Bump: aligned allocation" {
    var bytes: [256]u8 = undefined;
    var b: Bump = .init(&bytes);

    _ = b.alloc(u8, 1).?;
    const block = b.alignedAlloc(u8, .@"64", 16).?;
    try std.testing.expect(std.mem.isAligned(@intFromPtr(block.ptr), 64));
}
