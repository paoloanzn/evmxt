//! The kernel's memory tiers. A function's parameters say which tier it may
//! use, so the cost of a call shows in its signature:
//!
//! - No memory parameter: stack only. Fixed sizes are part of the types, and
//!   anything larger is written into a slice the caller passes.
//! - `Static`: a region reserved in the program image (.bss), handed out
//!   while the program starts and never freed. It holds what is sized once at
//!   startup: the scratch buffer, a library's context.
//! - `Scratch`: bump memory for one operation. The runtime resets it after
//!   every operation, so nothing taken from it outlives the operation. When
//!   it is full, the operation fails.
//! - `Heap`: the general-purpose heap, for long-lived state whose size is not
//!   known in advance (the Lua VM, the HTTP client). Operation handlers never
//!   get one.
//!
//! Static and Scratch come in pairs. The `...Owner` holds the memory, and for
//! Scratch it is the only one that can reset it. Every other function gets
//! the plain handle, which can allocate and nothing else. Allocating from
//! either tier is a pointer bump, with no call through the
//! `std.mem.Allocator` interface.
//!
//! Raw `std.mem.Allocator` values stay out of kernel signatures: a function
//! that already holds a tier hands one to the std APIs that need it.

const std = @import("std");
const FixedBufferAllocator = std.heap.FixedBufferAllocator;

/// Fits the largest working set of one operation (an encoded request, its
/// text forms and a large reply) with room to spare. Pages of the static
/// region that are never touched cost nothing.
pub const scratch_size = 4 * 1024 * 1024;

/// The scratch buffer, plus room for small objects made at startup.
pub const static_size = scratch_size + 64 * 1024;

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
    fba: *FixedBufferAllocator,

    pub const Error = error{StaticFull};

    pub fn alloc(s: Static, comptime T: type, n: usize) Error![]T {
        return bump(s.fba, T, .of(T), n) orelse error.StaticFull;
    }

    /// For C libraries that want more alignment than `T` has.
    pub fn alignedAlloc(
        s: Static,
        comptime T: type,
        comptime alignment: std.mem.Alignment,
        n: usize,
    ) Error![]align(alignment.toByteUnits()) T {
        return bump(s.fba, T, alignment, n) orelse error.StaticFull;
    }
};

/// Holds a static region and hands out `Static` handles to it.
pub const StaticOwner = struct {
    fba: FixedBufferAllocator,

    /// `region` is usually `programRegion()`; tests pass a local buffer.
    pub fn init(region: []u8) StaticOwner {
        return .{ .fba = .init(region) };
    }

    pub fn static(owner: *StaticOwner) Static {
        return .{ .fba = &owner.fba };
    }
};

/// Per-operation memory. Valid until the `ScratchOwner` resets it.
pub const Scratch = struct {
    fba: *FixedBufferAllocator,

    pub const Error = error{ScratchFull};

    pub fn alloc(s: Scratch, comptime T: type, n: usize) Error![]T {
        return bump(s.fba, T, .of(T), n) orelse error.ScratchFull;
    }

    /// For std APIs that take an allocator. Their OutOfMemory means the
    /// scratch buffer is full. Memory they free is reclaimed only when it is
    /// the latest allocation.
    pub fn allocator(s: Scratch) std.mem.Allocator {
        return s.fba.allocator();
    }
};

/// Holds a scratch buffer. Resetting it releases everything at once.
pub const ScratchOwner = struct {
    fba: FixedBufferAllocator,

    /// Take a buffer of `size` bytes from static memory.
    pub fn init(static: Static, size: usize) Static.Error!ScratchOwner {
        return .initBuffer(try static.alloc(u8, size));
    }

    /// Use `buffer`, which must outlive the owner.
    pub fn initBuffer(buffer: []u8) ScratchOwner {
        return .{ .fba = .init(buffer) };
    }

    pub fn scratch(owner: *ScratchOwner) Scratch {
        return .{ .fba = &owner.fba };
    }

    /// Every slice taken from this owner's `Scratch` becomes invalid.
    pub fn reset(owner: *ScratchOwner) void {
        owner.fba.reset();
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
    fba: *FixedBufferAllocator,
    comptime T: type,
    comptime alignment: std.mem.Alignment,
    n: usize,
) ?[]align(alignment.toByteUnits()) T {
    const size = std.math.mul(usize, @sizeOf(T), n) catch return null;
    // Also keeps the allocator's end index from overflowing.
    if (size > fba.buffer.len) return null;
    const ptr = FixedBufferAllocator.alloc(fba, size, alignment, 0) orelse return null;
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
