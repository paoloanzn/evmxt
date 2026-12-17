//! Feeds: live market data that a chain's stream writes and windows draw,
//! without it ever passing through Lua. Lua holds a feed only by its
//! handle, a number from 1, and puts it in a view's `feed` slot.
//!
//! A feed is one of a few chain-neutral kinds: an order `Book`, or a
//! `Series` of candles. One thread writes a feed; any thread may copy it
//! out. A short lock guards each one, and `version` counts its writes so
//! that readers can skip a copy when nothing changed.

const std = @import("std");

/// The most feeds one run opens. A feed lives until the program ends.
pub const max_feeds = 32;

pub const Kind = enum(u8) { book, series };

pub const Level = struct {
    price: f64,
    size: f64,
    /// Orders at this price, when the chain says.
    orders: u32 = 0,
};

pub const Book = struct {
    /// Bids from the best (highest) down, asks from the best (lowest) up.
    bids: [max_levels]Level = undefined,
    asks: [max_levels]Level = undefined,
    bid_count: u32 = 0,
    ask_count: u32 = 0,
    /// When the chain stamped it, in milliseconds since the epoch.
    time: i64 = 0,

    pub const max_levels = 1024;

    pub fn bidLevels(b: *const Book) []const Level {
        return b.bids[0..b.bid_count];
    }

    pub fn askLevels(b: *const Book) []const Level {
        return b.asks[0..b.ask_count];
    }
};

pub const Candle = struct {
    /// When it opens, in milliseconds since the epoch.
    time: i64,
    open: f64,
    high: f64,
    low: f64,
    close: f64,
    volume: f64,
};

/// The latest candles, oldest first, in a ring of `max_candles`.
pub const Series = struct {
    candles: [max_candles]Candle = undefined,
    /// Where the oldest candle sits, and how many there are.
    start: u32 = 0,
    count: u32 = 0,

    pub const max_candles = 4096;

    pub fn at(s: *const Series, i: u32) *const Candle {
        return &s.candles[(s.start + i) % max_candles];
    }

    /// Add `candle`, or replace the newest one if it opens at the same time.
    pub fn put(s: *Series, candle: Candle) void {
        if (s.count != 0) {
            const last = &s.candles[(s.start + s.count - 1) % max_candles];
            if (last.time == candle.time) return {
                last.* = candle;
            };
            if (candle.time < last.time) return;
        }
        if (s.count == max_candles) {
            s.candles[s.start] = candle;
            s.start = (s.start + 1) % max_candles;
        } else {
            s.candles[(s.start + s.count) % max_candles] = candle;
            s.count += 1;
        }
    }
};

pub const Feed = struct {
    kind: Kind = .book,
    lock: std.Io.Mutex = .init,
    /// Writes so far; 0 until the first.
    version: std.atomic.Value(u64) = .init(0),
    data: union { book: Book, series: Series } = .{ .book = .{} },

    /// Writer: change the data with `update(context, data)` under the lock.
    pub fn write(f: *Feed, io: std.Io, context: anytype, comptime update: fn (@TypeOf(context), *Feed) void) void {
        f.lock.lockUncancelable(io);
        defer f.lock.unlock(io);
        update(context, f);
        _ = f.version.fetchAdd(1, .release);
    }

    /// Copy the book out, or return false if this feed is not a book.
    pub fn readBook(f: *Feed, io: std.Io, out: *Book) bool {
        if (f.kind != .book) return false;
        f.lock.lockUncancelable(io);
        defer f.lock.unlock(io);
        out.time = f.data.book.time;
        out.bid_count = f.data.book.bid_count;
        out.ask_count = f.data.book.ask_count;
        @memcpy(out.bids[0..out.bid_count], f.data.book.bids[0..out.bid_count]);
        @memcpy(out.asks[0..out.ask_count], f.data.book.asks[0..out.ask_count]);
        return true;
    }

    /// Copy the candles out, or return false if this feed is not a series.
    pub fn readSeries(f: *Feed, io: std.Io, out: *Series) bool {
        if (f.kind != .series) return false;
        f.lock.lockUncancelable(io);
        defer f.lock.unlock(io);
        out.* = f.data.series;
        return true;
    }
};

/// Every feed of a run.
pub const Registry = struct {
    feeds: [max_feeds]Feed = @splat(.{}),
    /// Feeds handed out: handles 1 to `opened`.
    opened: std.atomic.Value(u32) = .init(0),

    /// A new feed of `kind`, by handle, or null when all are taken.
    pub fn open(r: *Registry, kind: Kind) ?u32 {
        var n = r.opened.load(.acquire);
        while (n < max_feeds) {
            if (r.opened.cmpxchgWeak(n, n + 1, .acq_rel, .acquire)) |seen| {
                n = seen;
                continue;
            }
            const f = &r.feeds[n];
            f.kind = kind;
            f.data = switch (kind) {
                .book => .{ .book = .{} },
                .series => .{ .series = .{} },
            };
            return n + 1;
        }
        return null;
    }

    /// The feed with `handle`, if it is open.
    pub fn get(r: *Registry, handle: u32) ?*Feed {
        if (handle == 0 or handle > r.opened.load(.acquire)) return null;
        return &r.feeds[handle - 1];
    }
};

test "Series: put appends, replaces the newest and wraps" {
    var s: Series = .{};
    s.put(.{ .time = 1, .open = 1, .high = 1, .low = 1, .close = 1, .volume = 0 });
    s.put(.{ .time = 1, .open = 1, .high = 2, .low = 1, .close = 2, .volume = 0 });
    try std.testing.expectEqual(1, s.count);
    try std.testing.expectEqual(2, s.at(0).close);
    for (2..Series.max_candles + 3) |t| s.put(.{ .time = @intCast(t), .open = 0, .high = 0, .low = 0, .close = 0, .volume = 0 });
    try std.testing.expectEqual(Series.max_candles, s.count);
    try std.testing.expectEqual(3, s.at(0).time);
}

test "Registry: open hands out handles until full" {
    const r = try std.testing.allocator.create(Registry);
    defer std.testing.allocator.destroy(r);
    r.* = .{};
    try std.testing.expectEqual(1, r.open(.book).?);
    try std.testing.expectEqual(2, r.open(.series).?);
    try std.testing.expectEqual(.series, r.get(2).?.kind);
    try std.testing.expectEqual(null, r.get(3));
    while (r.opened.load(.acquire) < max_feeds) _ = r.open(.book);
    try std.testing.expectEqual(null, r.open(.book));
}
