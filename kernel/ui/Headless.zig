//! A Backend with no display, for tests. It prints each window's Frame to
//! stdout as an indented tree whenever every window is idle and the Frame
//! changed, then plays the next line of a script as if a person did it.
//! When the script ends, it closes every window.
//!
//! The script is `global_config.ui.script`, a file with one action per
//! line ("#" starts a comment); a window is named by its title, a widget
//! by its id, and `:n` picks the n-th widget of a list:
//!
//!     click  <title> <id>[:n]
//!     type   <title> <id>[:n] <text>
//!     submit <title> <id>[:n] <text>
//!     choose <title> <id>[:n] <option>
//!     toggle <title> <id>[:n]
//!     close  <title>
//!
//! A title with spaces is written with "_" for each space.

const std = @import("std");

const Diagnostic = @import("../Diagnostic.zig");
const DrawList = @import("DrawList.zig");
const Font = @import("Font.zig");
const Input = @import("Input.zig");
const Static = @import("../Static.zig");
const View = @import("View.zig");
const feed = @import("../feed.zig");
const ui = @import("main.zig");

const Headless = @This();

io: std.Io,
/// Feeds, to print the books and charts on screen.
feeds: ?*feed.Registry = null,
/// The sum of the on-screen feeds' versions, and when it last changed.
feed_versions: u64 = 0,
feeds_changed: std.Io.Timestamp = .zero,
config: Config,
script: []u8,
script_len: usize = 0,
loaded: bool = false,
/// The next line to play.
at: usize = 0,
windows: [ui.max_windows]Shown = @splat(.{}),
out: std.Io.File.Writer,
out_buffer: []u8,
/// A frame's tree, printed here first to see whether it changed.
page: []u8,

pub const Config = struct {
    /// The script to play; empty plays nothing and closes every window.
    script: [:0]const u8 = "",
};

/// A window, by its slot.
pub const Surface = u32;

/// What Headless keeps of a window.
const Shown = struct {
    open: bool = false,
    window: u32 = 0,
    title: [128]u8 = undefined,
    title_len: u8 = 0,
    /// The last Frame presented, the serial of the last one printed and
    /// the hash of its tree, so that a frame that looks the same is not
    /// printed again.
    frame: ?*const View.Frame = null,
    printed: u64 = 0,
    hash: u64 = 0,
};

const max_script = 64 * 1024;
const max_page = 64 * 1024;

pub const static_size = max_script + max_page + 4096;

pub fn init(h: *Headless, static: Static, io: std.Io, config: Config) Static.Error!void {
    const out_buffer = try static.alloc(u8, 4096);
    h.* = .{
        .io = io,
        .config = config,
        .script = try static.alloc(u8, max_script),
        .out = std.Io.File.stdout().writerStreaming(io, out_buffer),
        .out_buffer = out_buffer,
        .page = try static.alloc(u8, max_page),
    };
}

pub fn open(h: *Headless, spec: *const ui.Spec, _: *const Font.Atlas, message: *Diagnostic) Diagnostic.Error!u32 {
    const s = &h.windows[spec.window];
    s.* = .{ .open = true, .window = spec.window };
    s.title_len = @intCast(@min(spec.title.len, s.title.len));
    @memcpy(s.title[0..s.title_len], spec.title[0..s.title_len]);
    _ = message;
    return spec.window;
}

pub fn close(h: *Headless, surface: u32) void {
    h.windows[surface].open = false;
    h.windows[surface].frame = null;
}

pub fn present(h: *Headless, surface: u32, _: *const DrawList, frame: *const View.Frame) void {
    h.windows[surface].frame = frame;
}

pub fn attach(h: *Headless, feeds: *feed.Registry) void {
    h.feeds = feeds;
}

/// How long the feeds on screen must stay unchanged before a frame prints.
const feeds_quiet: std.Io.Duration = .fromMilliseconds(100);

pub fn poll(h: *Headless, input: *Input, wait: ui.Wait) void {
    if (!wait.idle or !h.feedsSettled()) {
        h.io.sleep(.fromMilliseconds(1), .awake) catch {};
        return;
    }
    for (&h.windows) |*s| {
        const frame = s.frame orelse continue;
        if (!s.open or frame.serial == s.printed) continue;
        s.printed = frame.serial;
        var page: std.Io.Writer = .fixed(h.page);
        h.printTree(&page, s, frame);
        const tree = page.buffered();
        const hash = std.hash.Wyhash.hash(0, tree);
        if (hash == s.hash) continue;
        s.hash = hash;
        h.out.interface.writeAll(tree) catch {};
    }
    h.out.interface.flush() catch {};
    h.playNext(input);
}

fn load(h: *Headless) void {
    h.loaded = true;
    if (h.config.script.len == 0) return;
    const text = std.Io.Dir.cwd().readFile(h.io, h.config.script, h.script) catch {
        h.say("cannot read the script {s}", .{h.config.script});
        return;
    };
    h.script_len = text.len;
}

fn say(h: *Headless, comptime format: []const u8, args: anytype) void {
    h.out.interface.print("! " ++ format ++ "\n", args) catch {};
    h.out.interface.flush() catch {};
}

fn byTitle(h: *Headless, title: []const u8) ?*Shown {
    for (&h.windows) |*s| {
        if (!s.open) continue;
        const own = s.title[0..s.title_len];
        if (own.len != title.len) continue;
        for (own, title) |a, b| {
            if (a != b and !(a == ' ' and b == '_')) break;
        } else return s;
    }
    return null;
}

/// Play script lines until one makes an event, or close every window when
/// the script ends.
fn playNext(h: *Headless, input: *Input) void {
    if (!h.loaded) h.load();
    while (h.at < h.script_len) {
        const rest = h.script[h.at..h.script_len];
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        h.at += end + 1;
        const line = std.mem.trim(u8, rest[0..end], " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        h.out.interface.print("> {s}\n", .{line}) catch {};
        h.out.interface.flush() catch {};
        if (h.parse(line)) |event| {
            input.add(event);
            return;
        }
    }
    for (&h.windows) |*s| if (s.open) input.add(.{ .close = .{ .window = s.window } });
}

fn parse(h: *Headless, line: []const u8) ?Input.Event {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    const verb = words.next() orelse return null;
    const title = words.next() orelse {
        h.say("{s} needs a window title", .{verb});
        return null;
    };
    const s = h.byTitle(title) orelse {
        h.say("no window titled {s}", .{title});
        return null;
    };
    if (std.mem.eql(u8, verb, "close")) return .{ .close = .{ .window = s.window } };
    const action = std.meta.stringToEnum(Input.Action, verb) orelse {
        h.say("unknown action {s}", .{verb});
        return null;
    };
    const target = words.next() orelse {
        h.say("{s} needs a widget id", .{verb});
        return null;
    };
    var act: @FieldType(Input.Event, "act") = .{ .window = s.window, .action = action, .id = undefined, .id_len = 0, .index = 0, .text = undefined, .text_len = 0 };
    var id = target;
    if (std.mem.indexOfScalar(u8, target, ':')) |colon| {
        id = target[0..colon];
        act.index = std.fmt.parseInt(u32, target[colon + 1 ..], 10) catch 0;
    }
    if (!hasWidget(s, id, act.index)) {
        h.say("no widget {s} in {s}", .{ target, title });
        return null;
    }
    act.id_len = @intCast(@min(id.len, act.id.len));
    @memcpy(act.id[0..act.id_len], id[0..act.id_len]);
    const text = std.mem.trim(u8, words.rest(), " \t");
    act.text_len = @intCast(@min(text.len, act.text.len));
    @memcpy(act.text[0..act.text_len], text[0..act.text_len]);
    return .{ .act = act };
}

fn hasWidget(s: *const Shown, id: []const u8, index: u32) bool {
    const frame = s.frame orelse return false;
    for (frame.items) |*item| {
        if (item.kind == .cell or !std.mem.eql(u8, frame.text(item.id), id)) continue;
        if (index == 0 or item.index == index) return true;
    }
    return false;
}

/// Whether every feed on screen has data and has stopped changing, so that
/// what prints does not depend on when a feed's messages arrive.
fn feedsSettled(h: *Headless) bool {
    const feeds = h.feeds orelse return true;
    var sum: u64 = 0;
    for (&h.windows) |*s| {
        const frame = s.frame orelse continue;
        if (!s.open) continue;
        for (frame.items) |*item| {
            if (item.kind != .book and item.kind != .chart) continue;
            const f = feeds.get(item.feed) orelse continue;
            const version = f.version.load(.acquire);
            if (version == 0) return false;
            sum +%= version;
        }
    }
    const now = std.Io.Clock.awake.now(h.io);
    if (sum != h.feed_versions) {
        h.feed_versions = sum;
        h.feeds_changed = now;
        return false;
    }
    return h.feeds_changed.durationTo(now).nanoseconds >= feeds_quiet.nanoseconds;
}

/// A feed's data in one line: a book's best levels, a series' last candle.
fn printFeed(h: *Headless, w: *std.Io.Writer, handle: u32) void {
    const f = (h.feeds orelse return).get(handle) orelse return;
    f.lock.lockUncancelable(h.io);
    defer f.lock.unlock(h.io);
    switch (f.kind) {
        .book => {
            const b = &f.data.book;
            w.print(": {d} bids", .{b.bid_count}) catch return;
            if (b.bid_count != 0) w.print(" from {d} x {d}", .{ b.bids[0].price, b.bids[0].size }) catch return;
            w.print(", {d} asks", .{b.ask_count}) catch return;
            if (b.ask_count != 0) w.print(" from {d} x {d}", .{ b.asks[0].price, b.asks[0].size }) catch return;
        },
        .series => {
            const series = &f.data.series;
            w.print(": {d} candles", .{series.count}) catch return;
            if (series.count == 0) return;
            const first = series.at(0);
            const last = series.at(series.count - 1);
            w.print(" from {d}, last {d} closed at {d}", .{ first.time, last.time, last.close }) catch return;
        },
    }
}

fn printTree(h: *Headless, w: *std.Io.Writer, s: *const Shown, frame: *const View.Frame) void {
    w.print("[{s}]\n", .{s.title[0..s.title_len]}) catch return;
    var ends: [64]usize = undefined;
    var depth: usize = 0;
    for (frame.items, 0..) |*item, i| {
        while (depth > 0 and i >= ends[depth - 1]) depth -= 1;
        if (item.kind == .cell) {
            if (item.hint == 1) {
                w.splatByteAll(' ', 2 * depth + 2) catch return;
                w.print("row {d}:", .{item.index}) catch return;
            }
            w.print(" {s}", .{frame.text(item.text)}) catch return;
            const next_is_cell = i + 1 < frame.items.len and frame.items[i + 1].kind == .cell and frame.items[i + 1].hint != 1;
            if (!next_is_cell) w.writeByte('\n') catch return;
            continue;
        }
        w.splatByteAll(' ', 2 * depth + 2) catch return;
        w.print("{t}", .{item.kind}) catch return;
        if (item.id.len != 0) w.print(" {s}", .{frame.text(item.id)}) catch return;
        if (item.index != 0) w.print(":{d}", .{item.index}) catch return;
        switch (item.kind) {
            .text, .number, .button => w.print(" \"{s}\"", .{frame.text(item.text)}) catch return,
            .input => w.print(" \"{s}\" ({s})", .{ frame.text(item.text), frame.text(item.aux) }) catch return,
            .toggle => w.print(" \"{s}\" {s}", .{ frame.text(item.text), if (item.flag) "on" else "off" }) catch return,
            .select => {
                var options = std.mem.splitScalar(u8, frame.text(item.aux), View.separator);
                var n: i32 = 0;
                while (options.next()) |option| : (n += 1) {
                    w.print("{s}{s}", .{ if (n == 0) " " else "|", option }) catch return;
                    if (n == item.choice) w.writeByte('*') catch return;
                }
            },
            .table => {
                var titles = std.mem.splitScalar(u8, frame.text(item.aux), View.separator);
                while (titles.next()) |title| w.print(" {s}", .{title}) catch return;
            },
            .book, .chart => {
                w.print(" feed {d}", .{item.feed}) catch return;
                h.printFeed(w, item.feed);
            },
            else => {},
        }
        if (item.flag and item.kind != .toggle) w.writeAll(" disabled") catch return;
        w.writeByte('\n') catch return;
        if (item.size > 1 and item.kind != .table and depth < ends.len) {
            ends[depth] = i + item.size;
            depth += 1;
        }
    }
}
