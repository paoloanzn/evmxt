//! The kernel's memory tiers. A function's parameters say which tier it may
//! use, so the cost of a call shows in its signature:
//!
//! - No memory parameter: stack only. Fixed sizes are part of the types, and
//!   anything larger is written into a slice the caller passes.
//! - `Static`: a region reserved in the program image (.bss), handed out
//!   while the program starts and never freed. It holds what is sized once at
//!   startup: the scratch rings, a library's context.
//! - `Scratch`: bump memory for one operation, inside a `Ring` frame. The
//!   frame is freed once the operation's result has reached Lua, so nothing
//!   taken from it outlives the operation. When it is full, the operation
//!   fails.
//! - `Heap`: the general-purpose heap, for long-lived state whose size is not
//!   known in advance (the Lua VM, the HTTP client). Operation handlers never
//!   get one.
//!
//! Static and Scratch are handles on a `Bump` that holds their memory.
//! Allocating through one is a direct pointer bump, with no call through the
//! `std.mem.Allocator` interface. Whoever declares the Bump owns the memory
//! and resets it; by convention, everything else only allocates.
//!
//! Scratch crosses threads in the frames of a `Channel` (kernel/datastruct).
//! One thread fills frames in order and another frees them in the same
//! order, so the two never wait on each other's allocations.
//!
//! Raw `std.mem.Allocator` values stay out of kernel signatures: a function
//! that already holds a tier hands one to the std APIs that need it.

const std = @import("std");

/// A fixed buffer that allocations move through and only a reset frees.
pub const Bump = std.heap.FixedBufferAllocator;

/// The main thread copies each operation out of Lua into this ring, and the
/// execution thread frees the copy once the operation has run.
pub const request_ring_size = 1024 * 1024;

/// The execution thread runs each operation in a frame of this ring (its
/// working memory and reply), and the main thread frees it once the result
/// is in Lua.
pub const result_ring_size = 3 * 1024 * 1024;

/// Pages of the static region that are never touched cost nothing.
pub const static_size = request_ring_size + result_ring_size + 128 * 1024;

var program_region: [static_size]u8 align(std.heap.page_size_min) = undefined;
var program_region_taken = false;

/// The program's static region. One allocator owns it.
pub fn programRegion() []u8 {
    std.debug.assert(!program_region_taken);
    program_region_taken = true;
    return &program_region;
}

/// Startup memory: allocate from it while the program starts. Nothing taken
/// from it is ever freed.
pub const Static = struct {
    bump: *Bump,

    pub const Error = error{StaticFull};

    pub fn init(owner: *Bump) Static {
        return .{ .bump = owner };
    }

    pub fn alloc(s: Static, comptime T: type, n: usize) Error![]T {
        return bump(s.bump, T, .of(T), n) orelse error.StaticFull;
    }

    /// For C libraries that want more alignment than `T` has.
    pub fn alignedAlloc(
        s: Static,
        comptime T: type,
        comptime alignment: std.mem.Alignment,
        n: usize,
    ) Error![]align(alignment.toByteUnits()) T {
        return bump(s.bump, T, alignment, n) orelse error.StaticFull;
    }
};

/// Per-operation memory. Valid until its owner resets it.
pub const Scratch = struct {
    bump: *Bump,

    pub const Error = error{ScratchFull};

    /// A handle on memory owned elsewhere, such as a `Ring` frame.
    pub fn init(owner: *Bump) Scratch {
        return .{ .bump = owner };
    }

    pub fn alloc(s: Scratch, comptime T: type, n: usize) Error![]T {
        return bump(s.bump, T, .of(T), n) orelse error.ScratchFull;
    }

    /// For std APIs that take an allocator. Their OutOfMemory means the
    /// scratch buffer is full. Memory they free is reclaimed only when it is
    /// the latest allocation.
    pub fn allocator(s: Scratch) std.mem.Allocator {
        return s.bump.allocator();
    }
};

/// The general-purpose heap. The process owns it; `main` wraps it once and
/// passes it to what it creates at startup.
pub const Heap = struct {
    gpa: std.mem.Allocator,
};

/// The allocation path of Static and Scratch: a direct call into the bump
/// allocator, which the compiler can inline.
fn bump(
    b: *Bump,
    comptime T: type,
    comptime alignment: std.mem.Alignment,
    n: usize,
) ?[]align(alignment.toByteUnits()) T {
    const size = std.math.mul(usize, @sizeOf(T), n) catch return null;
    // Also keeps the allocator's end index from overflowing.
    if (size > b.buffer.len) return null;
    const ptr = Bump.alloc(b, size, alignment, 0) orelse return null;
    const items: [*]align(alignment.toByteUnits()) T = @ptrCast(@alignCast(ptr));
    return items[0..n];
}

test "Scratch: size" {
    // Handles are passed by value on every hot path: one pointer each.
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(8, @sizeOf(Scratch));
    try std.testing.expectEqual(8, @sizeOf(Static));
}

test "Scratch: full buffer and reuse after reset" {
    var bytes: [64]u8 align(8) = undefined;
    var owner: Bump = .init(&bytes);
    const s = Scratch.init(&owner);

    _ = try s.alloc(u8, 48);
    try std.testing.expectError(error.ScratchFull, s.alloc(u8, 32));
    try std.testing.expectError(error.ScratchFull, s.alloc(u64, std.math.maxInt(usize)));

    owner.reset();
    const words = try s.alloc(u64, 8);
    try std.testing.expectEqual(8, words.len);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(words.ptr), @alignOf(u64)));
}

test "Static: aligned allocation and the scratch buffer" {
    var region: [256]u8 = undefined;
    var static_owner: Bump = .init(&region);
    const static: Static = .init(&static_owner);

    _ = try static.alloc(u8, 1);
    const block = try static.alignedAlloc(u8, .@"64", 16);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(block.ptr), 64));

    var scratch_owner: Bump = .init(try static.alloc(u8, 64));
    _ = try Scratch.init(&scratch_owner).alloc(u8, 64);
    try std.testing.expectError(error.ScratchFull, Scratch.init(&scratch_owner).alloc(u8, 1));
    try std.testing.expectError(error.StaticFull, static.alloc(u8, 256));
}
