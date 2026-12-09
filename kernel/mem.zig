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
//! the plain handle, which can allocate and nothing else. Allocating from
//! either tier is a pointer bump, with no call through the
//! `std.mem.Allocator` interface.
//!
//! A `Ring` is how scratch memory crosses threads. One thread fills frames
//! in order and another frees them in the same order, so the two share only
//! the ring's tail position and never wait on each other's allocations.
//!
//! Raw `std.mem.Allocator` values stay out of kernel signatures: a function
//! that already holds a tier hands one to the std APIs that need it.

const std = @import("std");
const FixedBufferAllocator = std.heap.FixedBufferAllocator;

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

/// Scratch memory passed between two threads, one frame per operation. The
/// producer fills frames in order; the consumer releases them in the same
/// order. A frame has the size the producer asks for while it is filled,
/// then keeps only what it used. Frames are usually `frame_size`, half the
/// ring, so the producer waits only while unreleased frames hold more than
/// half of it; with nothing in flight, a frame can take the whole ring.
pub const Ring = struct {
    buffer: []u8,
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

    /// A frame being filled. The producer allocates from `scratch()`.
    pub const Frame = struct {
        start: u64,
        owner: ScratchOwner,

        pub fn scratch(frame: *Frame) Scratch {
            return frame.owner.scratch();
        }
    };

    /// Take a ring of `size` bytes from static memory.
    pub fn init(static: Static, size: usize) Static.Error!Ring {
        return .{ .buffer = try static.alignedAlloc(u8, .@"16", size), .frame_size = size / 2 };
    }

    /// Producer: start the next frame of `size` bytes, at most the whole
    /// buffer, or return null when the consumer has to release frames first.
    /// A frame never wraps around the buffer's end.
    pub fn begin(r: *Ring, size: usize) ?Frame {
        const len = r.buffer.len;
        const tail = r.tail.load(.acquire);
        var start = r.head;
        const offset: usize = @intCast(start % len);
        if (len - offset < size) start += len - offset;
        // With every frame released the whole buffer is free, even the end
        // a skip has left behind.
        if (tail != r.head and start + size - tail > len) return null;
        const at: usize = @intCast(start % len);
        return .{ .start = start, .owner = .initBuffer(r.buffer[at..][0..size]) };
    }

    /// Producer: whether every committed frame has been released.
    pub fn empty(r: *Ring) bool {
        return r.tail.load(.acquire) == r.head;
    }

    /// Producer: close the frame, keeping what it used. Returns its end,
    /// which the consumer passes to `release`.
    pub fn commit(r: *Ring, frame: *const Frame) u64 {
        r.head = frame.start + std.mem.alignForward(usize, frame.owner.fba.end_index, 16);
        return r.head;
    }

    /// Consumer: free every frame that ends at or before `end`, and wake a
    /// waiting producer.
    pub fn release(r: *Ring, io: std.Io, end: u64) void {
        r.tail.store(end, .release);
        r.wake(io);
    }

    /// Wake a waiting producer without releasing anything, so that it can
    /// notice the program is stopping.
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

test "Ring: frames are freed in order and never wrap" {
    var region: [256]u8 align(16) = undefined;
    var static_owner: StaticOwner = .init(&region);
    var ring: Ring = try .init(static_owner.static(), 128);
    const io = std.testing.io;

    var first = ring.begin(ring.frame_size).?;
    _ = try first.scratch().alloc(u8, 40);
    try std.testing.expectError(error.ScratchFull, first.scratch().alloc(u8, 32));
    const first_end = ring.commit(&first);
    try std.testing.expectEqual(48, first_end);

    // 80 bytes are left before the end: the next frame fits.
    var second = ring.begin(ring.frame_size).?;
    _ = try second.scratch().alloc(u8, 64);
    const second_end = ring.commit(&second);
    try std.testing.expectEqual(112, second_end);

    // 16 bytes before the end are too few, so the next frame must start at
    // offset 0, which the first frame holds until it is released.
    try std.testing.expect(ring.begin(ring.frame_size) == null);
    const seen = ring.releases.load(.acquire);
    ring.release(io, first_end);
    try std.testing.expect(ring.releases.load(.acquire) != seen);
    // The second frame still holds offsets 48 to 64.
    try std.testing.expect(ring.begin(ring.frame_size) == null);
    ring.release(io, second_end);

    var third = ring.begin(ring.frame_size).?;
    try std.testing.expectEqual(@intFromPtr(ring.buffer.ptr), @intFromPtr((try third.scratch().alloc(u8, 1)).ptr));
    try std.testing.expectEqual(144, ring.commit(&third));
    ring.release(io, 144);

    // With every frame released, a frame can take the whole buffer.
    var whole = ring.begin(ring.buffer.len).?;
    _ = try whole.scratch().alloc(u8, 128);
    try std.testing.expectEqual(384, ring.commit(&whole));
}
