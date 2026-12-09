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
//! Static and Scratch come in pairs. The `...Owner` holds the memory, and for
//! Scratch it is the only one that can reset it. Every other function gets
//! the plain handle, which can allocate and nothing else. Both are handles on
//! a `Bump` (kernel/datastruct), so allocating is a pointer bump; this file
//! only sets the policy: the tiers, their sizes and their errors.
//!
//! Scratch crosses threads in the frames of a `Channel` (kernel/datastruct).
//! One thread fills frames in order and another frees them in the same
//! order, so the two never wait on each other's allocations.
//!
//! Raw `std.mem.Allocator` values stay out of kernel signatures: a function
//! that already holds a tier hands one to the std APIs that need it.

const std = @import("std");
const Bump = @import("datastruct/main.zig").Bump;

/// The main thread copies each operation out of Lua into this ring, and the
/// op thread frees the copy once the operation has run.
pub const request_ring_size = 1024 * 1024;

/// The op thread runs each operation in a frame of this ring (its working
/// memory and reply), and the main thread frees it once the result is in Lua.
pub const result_ring_size = 3 * 1024 * 1024;

/// Pages of the static region that are never touched cost nothing.
pub const static_size = request_ring_size + result_ring_size + 128 * 1024;

var program_region: [static_size]u8 align(std.heap.page_size_min) = undefined;
var program_region_taken = false;

/// The program's static region. Only one `StaticOwner` may hold it.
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

    pub fn alloc(s: Static, comptime T: type, n: usize) Error![]T {
        return s.bump.alloc(T, n) orelse error.StaticFull;
    }

    /// For C libraries that want more alignment than `T` has.
    pub fn alignedAlloc(
        s: Static,
        comptime T: type,
        comptime alignment: std.mem.Alignment,
        n: usize,
    ) Error![]align(alignment.toByteUnits()) T {
        return s.bump.alignedAlloc(T, alignment, n) orelse error.StaticFull;
    }
};

/// Holds a static region and hands out `Static` handles to it.
pub const StaticOwner = struct {
    bump: Bump,

    /// `region` is usually `programRegion()`; tests pass a local buffer.
    pub fn init(region: []u8) StaticOwner {
        return .{ .bump = .init(region) };
    }

    pub fn static(owner: *StaticOwner) Static {
        return .{ .bump = &owner.bump };
    }
};

/// Per-operation memory. Valid until its owner resets it.
pub const Scratch = struct {
    bump: *Bump,

    pub const Error = error{ScratchFull};

    /// A handle on memory owned elsewhere, such as a `Ring` frame.
    pub fn init(bump: *Bump) Scratch {
        return .{ .bump = bump };
    }

    pub fn alloc(s: Scratch, comptime T: type, n: usize) Error![]T {
        return s.bump.alloc(T, n) orelse error.ScratchFull;
    }

    /// For std APIs that take an allocator. Their OutOfMemory means the
    /// scratch buffer is full. Memory they free is reclaimed only when it is
    /// the latest allocation.
    pub fn allocator(s: Scratch) std.mem.Allocator {
        return s.bump.allocator();
    }
};

/// Holds a scratch buffer. Resetting it releases everything at once.
pub const ScratchOwner = struct {
    bump: Bump,

    /// Take a buffer of `size` bytes from static memory.
    pub fn init(static: Static, size: usize) Static.Error!ScratchOwner {
        return .initBuffer(try static.alloc(u8, size));
    }

    /// Use `buffer`, which must outlive the owner.
    pub fn initBuffer(buffer: []u8) ScratchOwner {
        return .{ .bump = .init(buffer) };
    }

    pub fn scratch(owner: *ScratchOwner) Scratch {
        return .init(&owner.bump);
    }

    /// Every slice taken from this owner's `Scratch` becomes invalid.
    pub fn reset(owner: *ScratchOwner) void {
        owner.bump.reset();
    }
};

/// The general-purpose heap. The process owns it; `main` wraps it once and
/// passes it to what it creates at startup.
pub const Heap = struct {
    gpa: std.mem.Allocator,
};

test "Scratch: size" {
    // Handles are passed by value on every hot path: one pointer each.
    if (@sizeOf(usize) != 8) return error.SkipZigTest;
    try std.testing.expectEqual(8, @sizeOf(Scratch));
    try std.testing.expectEqual(8, @sizeOf(Static));
}

test "Scratch: full buffer and reuse after reset" {
    var bytes: [64]u8 align(8) = undefined;
    var owner: ScratchOwner = .initBuffer(&bytes);
    const s = owner.scratch();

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
    var static_owner: StaticOwner = .init(&region);
    const static = static_owner.static();

    _ = try static.alloc(u8, 1);
    const block = try static.alignedAlloc(u8, .@"64", 16);
    try std.testing.expect(std.mem.isAligned(@intFromPtr(block.ptr), 64));

    var scratch_owner: ScratchOwner = try .init(static, 64);
    _ = try scratch_owner.scratch().alloc(u8, 64);
    try std.testing.expectError(error.ScratchFull, scratch_owner.scratch().alloc(u8, 1));
    try std.testing.expectError(error.StaticFull, static.alloc(u8, 256));
}
