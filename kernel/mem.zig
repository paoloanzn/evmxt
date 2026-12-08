//! The kernel's three memory tiers. A function's parameters say which tier it
//! may use, so the cost of a call is visible from its signature:
//!
//! - No allocator parameter: stack only. Fixed sizes are part of the types
//!   (`[20]u8`), and anything else is written into a slice the caller passes.
//! - `Scratch`: bump memory from one static buffer (in .bss, never the heap).
//!   Nothing is freed piece by piece; the runtime resets the whole buffer after
//!   every operation, so scratch memory never outlives the operation that took
//!   it. When it is full, the operation fails.
//! - `Heap`: the general-purpose heap, for state created at startup that lives
//!   as long as the program (the Lua VM, the HTTP client). Operation handlers
//!   never receive one.
//!
//! Raw `std.mem.Allocator` values do not appear in kernel signatures; they are
//! only handed to std APIs from inside a function that already owns a tier.

const std = @import("std");

/// Ethereum nodes reject transactions over 128 KiB, so 4 MiB leaves room for
/// the calldata, its hex and JSON forms, and a large eth_call result. Pages of
/// a static buffer cost nothing until they are touched.
pub const scratch_size = 4 * 1024 * 1024;

/// Tier 2: per-operation memory from a fixed buffer.
pub const Scratch = struct {
    fba: *std.heap.FixedBufferAllocator,

    pub const Error = error{ScratchFull};

    pub fn alloc(s: Scratch, comptime T: type, n: usize) Error![]T {
        return s.fba.allocator().alloc(T, n) catch error.ScratchFull;
    }

    pub fn dupe(s: Scratch, comptime T: type, items: []const T) Error![]T {
        const copy = try s.alloc(T, items.len);
        @memcpy(copy, items);
        return copy;
    }

    /// For std APIs that take an allocator. Their OutOfMemory means the
    /// scratch buffer is full.
    pub fn allocator(s: Scratch) std.mem.Allocator {
        return s.fba.allocator();
    }
};

/// Owns the bump state of one scratch buffer.
pub const ScratchBuffer = struct {
    fba: std.heap.FixedBufferAllocator,

    pub fn init(buffer: []u8) ScratchBuffer {
        return .{ .fba = .init(buffer) };
    }

    pub fn scratch(self: *ScratchBuffer) Scratch {
        return .{ .fba = &self.fba };
    }

    /// Release everything at once; earlier scratch slices become invalid.
    pub fn reset(self: *ScratchBuffer) void {
        self.fba.reset();
    }
};

var static_buffer: [scratch_size]u8 = undefined;

/// The kernel's one scratch buffer. Call once, at startup.
pub fn staticScratch() ScratchBuffer {
    return .init(&static_buffer);
}

/// Tier 3: the general-purpose heap.
pub const Heap = struct {
    gpa: std.mem.Allocator,
};

test "scratch reports a full buffer and is reusable after reset" {
    var bytes: [64]u8 = undefined;
    var buffer: ScratchBuffer = .init(&bytes);
    const s = buffer.scratch();

    _ = try s.alloc(u8, 48);
    try std.testing.expectError(error.ScratchFull, s.alloc(u8, 32));
    buffer.reset();
    const again = try s.dupe(u8, "0123456789abcdef0123456789abcdef");
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", again);
}
