//! Typed allocation from a fixed region of memory.
const std = @import("std");

pub const Bump = std.heap.FixedBufferAllocator;

/// A checked typed allocation, optionally aligned more strictly than T.
pub fn alignedAlloc(
    b: *Bump,
    comptime T: type,
    comptime alignment: std.mem.Alignment,
    n: usize,
) ?[]align(alignment.toByteUnits()) T {
    const size = std.math.mul(usize, @sizeOf(T), n) catch return null;
    if (size > b.buffer.len) return null;
    const ptr = Bump.alloc(b, size, alignment, 0) orelse return null;
    const items: [*]align(alignment.toByteUnits()) T = @ptrCast(@alignCast(ptr));
    return items[0..n];
}

test "Bump: full buffer and reuse after reset" {
    var bytes: [64]u8 align(8) = undefined;
    var b: Bump = .init(&bytes);

    _ = alignedAlloc(&b, u8, .of(u8), 48).?;
    try std.testing.expect(alignedAlloc(&b, u8, .of(u8), 32) == null);
    try std.testing.expect(alignedAlloc(&b, u64, .of(u64), std.math.maxInt(usize)) == null);
    try std.testing.expectEqual(48, b.end_index);

    b.reset();
    const words = alignedAlloc(&b, u64, .of(u64), 8).?;
    try std.testing.expectEqual(8, words.len);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(words.ptr), @alignOf(u64)));
}

test "Bump: aligned allocation" {
    var bytes: [256]u8 = undefined;
    var b: Bump = .init(&bytes);

    _ = alignedAlloc(&b, u8, .of(u8), 1).?;
    const block = alignedAlloc(&b, u8, .@"64", 16).?;
    try std.testing.expect(std.mem.isAligned(@intFromPtr(block.ptr), 64));
}
