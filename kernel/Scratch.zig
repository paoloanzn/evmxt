//! Per-operation memory: a handle on a bump buffer, such as a `Ring` frame,
//! that its owner resets once the operation's result has reached Lua.
//! Nothing taken from it outlives the operation, and when it is full the
//! operation fails.
//!
//! A function's parameters say which memory it may use:
//!
//! - no memory parameter: the stack only. Fixed sizes are part of the types,
//!   and anything larger is written into a slice the caller passes;
//! - `Static`: memory handed out while the program starts, never freed;
//! - `Scratch`: memory for one operation;
//! - `gpa: std.mem.Allocator`: the general-purpose heap, for long-lived state
//!   whose size is not known in advance (the Lua VM, the HTTP transport).
//!   Only startup code takes one; operations never do.
//!
//! Allocating is a direct pointer bump, with no call through the
//! `std.mem.Allocator` interface. Whoever declares the buffer owns it and
//! resets it; everything else only allocates.

const std = @import("std");
const FixedBufferAllocator = std.heap.FixedBufferAllocator;

const Scratch = @This();

bump: *FixedBufferAllocator,

pub const Error = error{ScratchFull};

/// A handle on memory owned elsewhere, such as a `Ring` frame.
pub fn init(owner: *FixedBufferAllocator) Scratch {
    return .{ .bump = owner };
}

pub fn alloc(s: Scratch, comptime T: type, n: usize) Error![]T {
    return bumpAlloc(s.bump, T, n) orelse error.ScratchFull;
}

/// For std APIs that take an allocator. Their OutOfMemory means the scratch
/// buffer is full. Memory they free is reclaimed only when it is the latest
/// allocation.
pub fn allocator(s: Scratch) std.mem.Allocator {
    return s.bump.allocator();
}

/// A direct call into the bump allocator, which the compiler can inline.
fn bumpAlloc(b: *FixedBufferAllocator, comptime T: type, n: usize) ?[]T {
    const size = std.math.mul(usize, @sizeOf(T), n) catch return null;
    // Also keeps the allocator's end index from overflowing.
    if (size > b.buffer.len) return null;
    const ptr = FixedBufferAllocator.alloc(b, size, .of(T), 0) orelse return null;
    const items: [*]T = @ptrCast(@alignCast(ptr));
    return items[0..n];
}

test "Scratch: size" {
    // Passed by value on every hot path: one pointer.
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(8, @sizeOf(Scratch));
}

test "Scratch: full buffer and reuse after reset" {
    var bytes: [64]u8 align(8) = undefined;
    var owner: FixedBufferAllocator = .init(&bytes);
    const s: Scratch = .init(&owner);

    _ = try s.alloc(u8, 48);
    try std.testing.expectError(error.ScratchFull, s.alloc(u8, 32));
    try std.testing.expectError(error.ScratchFull, s.alloc(u64, std.math.maxInt(usize)));

    owner.reset();
    const words = try s.alloc(u64, 8);
    try std.testing.expectEqual(8, words.len);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(words.ptr), @alignOf(u64)));
}
