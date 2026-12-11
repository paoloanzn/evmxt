//! Handle on a bump allocator for startup. It holds buffers sized once, such
//! as the scratch rings and C library contexts. Allocations are never freed.
//! Exhaustion returns `error.StaticFull`.

const std = @import("std");
const FixedBufferAllocator = std.heap.FixedBufferAllocator;

const Static = @This();

bump: *FixedBufferAllocator,

pub const Error = error{StaticFull};

pub fn init(owner: *FixedBufferAllocator) Static {
    return .{ .bump = owner };
}

pub fn alloc(s: Static, comptime T: type, n: usize) Error![]T {
    return bumpAlloc(s.bump, T, .of(T), n) orelse error.StaticFull;
}

/// For C libraries that want more alignment than `T` has.
pub fn alignedAlloc(
    s: Static,
    comptime T: type,
    comptime alignment: std.mem.Alignment,
    n: usize,
) Error![]align(alignment.toByteUnits()) T {
    return bumpAlloc(s.bump, T, alignment, n) orelse error.StaticFull;
}

/// For std APIs that take an allocator. Their OutOfMemory means the static
/// buffer is full. Memory they free is reclaimed only when it is the latest
/// allocation.
pub fn allocator(s: Static) std.mem.Allocator {
    return s.bump.allocator();
}

/// A direct call into the bump allocator, which the compiler can inline.
fn bumpAlloc(
    b: *FixedBufferAllocator,
    comptime T: type,
    comptime alignment: std.mem.Alignment,
    n: usize,
) ?[]align(alignment.toByteUnits()) T {
    const size = std.math.mul(usize, @sizeOf(T), n) catch return null;
    // Also keeps the allocator's end index from overflowing.
    if (size > b.buffer.len) return null;
    const ptr = FixedBufferAllocator.alloc(b, size, alignment, 0) orelse return null;
    const items: [*]align(alignment.toByteUnits()) T = @ptrCast(@alignCast(ptr));
    return items[0..n];
}

test "Static: size" {
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(8, @sizeOf(Static));
}

test "Static: aligned allocation until full" {
    var region: [256]u8 = undefined;
    var owner: FixedBufferAllocator = .init(&region);
    const static: Static = .init(&owner);

    _ = try static.alloc(u8, 1);
    const block = try static.alignedAlloc(u8, .@"64", 16);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(block.ptr), 64));
    try std.testing.expectError(error.StaticFull, static.alloc(u8, 256));
    try std.testing.expectError(error.OutOfMemory, static.allocator().alloc(u8, 256));
}
