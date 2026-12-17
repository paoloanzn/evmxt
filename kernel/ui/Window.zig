//! One window. Two threads share it: the window's own Lua thread, which
//! publishes Frames and takes events, and the UI thread, which draws the
//! latest Frame and posts events. Each field says who may touch it.
//!
//! Every frame the UI thread lays the Frame out, turns this window's input
//! into widget events, and draws it. Hover, focus, typing and scrolling
//! stay here and never reach Lua: Lua only hears of a click, a change, a
//! submit or a close.

const std = @import("std");
const lua = @import("../lua/main.zig");
const feed = @import("../feed.zig");

const Diagnostic = @import("../Diagnostic.zig");
const DrawList = @import("DrawList.zig");
const Font = @import("Font.zig");
const Input = @import("Input.zig");
const Lua = lua.Lua;
const Signal = @import("../datastruct/main.zig").Signal;
const View = @import("View.zig");

const Rect = DrawList.Rect;
const Window = @This();

pub const State = enum(u8) {
    free,
    /// A thread took it and is writing `path` and `props`.
    claimed,
    /// They are written; the UI thread starts its Lua thread.
    requested,
    /// Its Lua thread runs and has not published a Frame yet.
    starting,
    /// It has a Frame and is shown.
    open,
    /// Closing; no more events reach Lua.
    closing,
    /// Its Lua thread returned; the UI thread frees the slot.
    finished,
};

// Shared.
state: std.atomic.Value(State) = .init(.free),
/// Wakes the Lua thread: an event, an Op result or a stop.
signal: Signal = .{},
/// Events the UI thread posted, and the count the Lua thread had handled
/// when it last had nothing to do. Equal means the window is idle.
posted: std.atomic.Value(u32) = .init(0),
idle_mark: std.atomic.Value(u32) = .init(std.math.maxInt(u32)),
events: std.Io.Queue(Event) = undefined,
event_buffer: [max_events]Event = undefined,
/// The Frame most recently published, with `fresh` set until the UI
/// thread takes it (a triple buffer: Lua writes `back`, the UI thread
/// draws `front`).
middle: std.atomic.Value(u8) = .init(1),
frames: [3]View.FrameBuffer = undefined,

// Written by the requesting thread before `requested`.
path: [512]u8 = undefined,
path_len: u16 = 0,
props: [8192]u8 = undefined,
props_len: u16 = 0,

// Written by the Lua thread before `open`.
title: [128]u8 = undefined,
title_len: u8 = 0,
width: f32 = 480,
height: f32 = 640,

// The Lua thread only.
back: u8 = 0,
serial: u64 = 0,

// The UI thread only.
thread: ?std.Io.Future(void) = null,
front: u8 = 2,
widgets: Widgets = .{},

pub const max_events = 64;
const fresh: u8 = 4;

/// A widget event for Lua.
pub const Event = struct {
    kind: Kind,
    id: [64]u8 = undefined,
    id_len: u8 = 0,
    /// The widget's position in its `each` list, from 1, or 0.
    index: u32 = 0,
    value: Value = .none,
    text: [256]u8 = undefined,
    text_len: u16 = 0,

    pub const Kind = enum { click, change, submit, close };
    pub const Value = enum { none, text, true, false };

    pub fn idText(e: *const Event) []const u8 {
        return e.id[0..e.id_len];
    }

    pub fn textValue(e: *const Event) []const u8 {
        return e.text[0..e.text_len];
    }
};

/// Reset a free slot for a new window, before it is `requested`.
pub fn prepare(w: *Window, path: []const u8) bool {
    if (path.len > w.path.len) return false;
    @memcpy(w.path[0..path.len], path);
    w.path_len = @intCast(path.len);
    w.props_len = 0;
    w.title_len = 0;
    w.width = 480;
    w.height = 640;
    w.posted.store(0, .monotonic);
    w.idle_mark.store(std.math.maxInt(u32), .monotonic);
    w.events = .init(&w.event_buffer);
    w.middle.store(1, .monotonic);
    w.back = 0;
    w.front = 2;
    w.serial = 0;
    for (&w.frames) |*f| f.frame = .{ .items = &.{}, .pool = &.{} };
    w.widgets = .{};
    return true;
}

pub fn pathText(w: *const Window) []const u8 {
    return w.path[0..w.path_len];
}

pub fn titleText(w: *const Window) []const u8 {
    return w.title[0..w.title_len];
}

// The Lua thread's side.

/// Where the next Frame is written.
pub fn backBuffer(w: *Window) *View.FrameBuffer {
    return &w.frames[w.back];
}

/// Hand the back buffer's Frame to the UI thread.
pub fn publish(w: *Window) void {
    w.serial += 1;
    w.frames[w.back].frame.serial = w.serial;
    w.back = w.middle.swap(w.back | fresh, .acq_rel) & 3;
}

/// Take up to `out.len` posted events.
pub fn takeEvents(w: *Window, io: std.Io, out: []Event) []Event {
    const n = w.events.getUncancelable(io, out, 0) catch 0;
    return out[0..n];
}

/// Say that every event up to `handled` is done and the window waits.
pub fn markIdle(w: *Window, handled: u32) void {
    w.idle_mark.store(handled, .release);
}

// The UI thread's side.

/// The latest Frame, taken if a new one was published.
pub fn latest(w: *Window) *const View.Frame {
    if (w.middle.load(.acquire) & fresh != 0) {
        w.front = w.middle.swap(w.front, .acq_rel) & 3;
        w.widgets.dirty = true;
    }
    return &w.frames[w.front].frame;
}

/// Whether the Lua thread has handled every posted event and waits.
pub fn isIdle(w: *const Window) bool {
    return w.idle_mark.load(.acquire) == w.posted.load(.monotonic) and w.middle.load(.acquire) & fresh == 0;
}

pub fn post(w: *Window, io: std.Io, e: Event) void {
    const n = w.events.putUncancelable(io, &.{e}, 0) catch 0;
    if (n == 0) return; // Lua is behind by `max_events`: drop it.
    _ = w.posted.fetchAdd(1, .release);
    w.signal.notify(io);
}

/// The UI thread's state of one window: what Lua never sees.
pub const Widgets = struct {
    width: f32 = 480,
    height: f32 = 640,
    pointer: [2]f32 = .{ -1, -1 },
    hover: u64 = 0,
    active: u64 = 0,
    focus: u64 = 0,
    edit: [256]u8 = undefined,
    edit_len: u16 = 0,
    scroll: f32 = 0,
    content_height: f32 = 0,
    /// The scroll offsets of tables, by key.
    table_keys: [8]u64 = @splat(0),
    table_scroll: [8]f32 = @splat(0),
    /// Needs drawing: a new Frame, input, a resize or a feed change.
    dirty: bool = true,
    /// The versions of the feeds last drawn, summed.
    feed_versions: u64 = 0,
    sizes: [View.FrameBuffer.max_items][2]f32 = undefined,
    rects: [View.FrameBuffer.max_items]Rect = undefined,

    fn tableScroll(g: *Widgets, key: u64) *f32 {
        for (&g.table_keys, &g.table_scroll) |*k, *s| if (k.* == key) return s;
        for (&g.table_keys, &g.table_scroll) |*k, *s| if (k.* == 0) {
            k.* = key;
            s.* = 0;
            return s;
        };
        g.table_keys[0] = key;
        g.table_scroll[0] = 0;
        return &g.table_scroll[0];
    }
};

/// What drawing needs besides the window.
pub const Context = struct {
    io: std.Io,
    font: *const Font,
    feeds: *feed.Registry,
    /// Copies of a feed, so that drawing does not hold its lock.
    book: *feed.Book,
    series: *feed.Series,
};

const theme = struct {
    const background = DrawList.Color.hex(0x15171c, 1);
    const panel = DrawList.Color.hex(0x1f2229, 1);
    const panel_hover = DrawList.Color.hex(0x2a2e37, 1);
    const border = DrawList.Color.hex(0x343a45, 1);
    const text = DrawList.Color.hex(0xe4e6eb, 1);
    const dim = DrawList.Color.hex(0x8a909c, 1);
    const accent = DrawList.Color.hex(0x3d7eff, 1);
    const accent_hover = DrawList.Color.hex(0x5a92ff, 1);
    const green = DrawList.Color.hex(0x26a69a, 1);
    const red = DrawList.Color.hex(0xef5350, 1);
};

const pad: f32 = 14;
const default_gap: f32 = 8;
const control_height: f32 = 30;

fn gapOf(item: *const View.Item) f32 {
    return if (item.hint > 0) item.hint else default_gap;
}

fn rowHeight(font: *const Font) f32 {
    return font.line_height + 6;
}

/// Lay out, handle `events` (this window's input), and draw into `d`.
/// Returns whether anything was drawn.
pub fn frame(w: *Window, ctx: Context, events: []const Input.Event, d: *DrawList) bool {
    const g = &w.widgets;
    const f = w.latest();
    if (f.items.len == 0) return false;

    // Feeds redraw the window when they change.
    var versions: u64 = 0;
    for (f.items) |*item| if (item.feed != 0) {
        if (ctx.feeds.get(item.feed)) |fd| versions +%= fd.version.load(.acquire);
    };
    if (versions != g.feed_versions) {
        g.feed_versions = versions;
        g.dirty = true;
    }

    w.layout(f, ctx.font);
    for (events) |*input| w.handle(ctx, f, input);
    if (!g.dirty) return false;
    g.dirty = false;
    w.layout(f, ctx.font);
    w.draw(ctx, f, d);
    return true;
}

fn layout(w: *Window, f: *const View.Frame, font: *const Font) void {
    const g = &w.widgets;
    const size = measure(g, f, font, 0);
    g.content_height = size[1] + 2 * pad;
    g.scroll = std.math.clamp(g.scroll, 0, @max(0, g.content_height - g.height));
    place(g, f, 0, .{ .x = pad, .y = pad - g.scroll, .w = g.width - 2 * pad, .h = size[1] });
}

fn isFlexible(item: *const View.Item) bool {
    return switch (item.kind) {
        .input, .table, .book, .chart, .column, .row => true,
        .spacer => item.hint == 0,
        else => false,
    };
}

fn measure(g: *Widgets, f: *const View.Frame, font: *const Font, i: usize) [2]f32 {
    const item = &f.items[i];
    const row_h = rowHeight(font);
    const size: [2]f32 = switch (item.kind) {
        .column, .row => size: {
            var along: f32 = 0;
            var across: f32 = 0;
            var n: f32 = 0;
            var child = i + 1;
            while (child < i + item.size) : (child += f.items[child].size) {
                const s = measure(g, f, font, child);
                const axis: usize = if (item.kind == .column) 1 else 0;
                along += s[axis];
                across = @max(across, s[1 - axis]);
                n += 1;
            }
            along += @max(0, n - 1) * gapOf(item);
            break :size if (item.kind == .column) .{ across, along } else .{ along, across };
        },
        .text, .number => .{ font.measure(f.text(item.text)), font.line_height },
        .button => .{ font.measure(f.text(item.text)) + 28, control_height },
        .input => .{ 160, control_height },
        .toggle => .{ 26 + font.measure(f.text(item.text)), control_height },
        .select => size: {
            var width: f32 = 0;
            var options = std.mem.splitScalar(u8, f.text(item.aux), View.separator);
            while (options.next()) |option| width += font.measure(option) + 24;
            break :size .{ width, control_height };
        },
        .table => size: {
            var rows: f32 = 0;
            var child = i + 1;
            while (child < i + item.size) : (child += 1) rows = @max(rows, @as(f32, @floatFromInt(f.items[child].index)));
            break :size .{ 200, if (item.hint > 0) item.hint else row_h * (rows + 1) };
        },
        .book => .{ 240, row_h * (2 * bookDepth(item) + 2) },
        .chart => .{ 260, if (item.hint > 0) item.hint else 240 },
        .spacer => .{ item.hint, item.hint },
        .separator => .{ 1, 1 },
        .cell, .each, .when => .{ 0, 0 },
    };
    g.sizes[i] = size;
    return size;
}

fn bookDepth(item: *const View.Item) f32 {
    return if (item.hint > 0) @round(item.hint) else 10;
}

fn place(g: *Widgets, f: *const View.Frame, i: usize, r: Rect) void {
    g.rects[i] = r;
    const item = &f.items[i];
    switch (item.kind) {
        .column => {
            var y = r.y;
            var child = i + 1;
            while (child < i + item.size) : (child += f.items[child].size) {
                const h = g.sizes[child][1];
                place(g, f, child, .{ .x = r.x, .y = y, .w = r.w, .h = h });
                y += h + gapOf(item);
            }
        },
        .row => {
            var fixed: f32 = 0;
            var flexible: f32 = 0;
            var n: f32 = 0;
            var child = i + 1;
            while (child < i + item.size) : (child += f.items[child].size) {
                if (isFlexible(&f.items[child])) flexible += 1 else fixed += g.sizes[child][0];
                n += 1;
            }
            fixed += @max(0, n - 1) * gapOf(item);
            const share = if (flexible > 0) @max(40, (r.w - fixed) / flexible) else 0;
            var x = r.x;
            child = i + 1;
            while (child < i + item.size) : (child += f.items[child].size) {
                const width = if (isFlexible(&f.items[child])) share else g.sizes[child][0];
                const h = g.sizes[child][1];
                place(g, f, child, .{ .x = x, .y = r.y + (r.h - h) / 2, .w = width, .h = h });
                x += width + gapOf(item);
            }
        },
        .table => {
            var child = i + 1;
            while (child < i + item.size) : (child += 1) g.rects[child] = .{};
        },
        else => {},
    }
}

fn isInteractive(kind: View.Kind) bool {
    return switch (kind) {
        .button, .input, .toggle, .select, .table => true,
        else => false,
    };
}

/// The interactive item under (x, y), the last drawn on top.
fn hit(g: *const Widgets, f: *const View.Frame, x: f32, y: f32) ?usize {
    var found: ?usize = null;
    for (f.items, 0..) |*item, i| {
        if (isInteractive(item.kind) and g.rects[i].contains(x, y)) found = i;
    }
    return found;
}

fn byKey(f: *const View.Frame, key: u64) ?usize {
    if (key == 0) return null;
    for (f.items, 0..) |*item, i| if (item.key == key) return i;
    return null;
}

fn eventFor(w: *const Window, f: *const View.Frame, item: *const View.Item, kind: Event.Kind) Event {
    _ = w;
    var e: Event = .{ .kind = kind, .index = item.index };
    const id = f.text(item.id);
    e.id_len = @intCast(@min(id.len, e.id.len));
    @memcpy(e.id[0..e.id_len], id[0..e.id_len]);
    return e;
}

fn withText(e: Event, bytes: []const u8) Event {
    var out = e;
    out.value = .text;
    out.text_len = @intCast(@min(bytes.len, out.text.len));
    @memcpy(out.text[0..out.text_len], bytes[0..out.text_len]);
    return out;
}

fn focusInput(w: *Window, f: *const View.Frame, i: usize) void {
    const g = &w.widgets;
    const item = &f.items[i];
    g.focus = item.key;
    const text = f.text(item.text);
    g.edit_len = @intCast(@min(text.len, g.edit.len));
    @memcpy(g.edit[0..g.edit_len], text[0..g.edit_len]);
}

/// The option of a select at x, or null.
fn optionAt(f: *const View.Frame, item: *const View.Item, r: Rect, font: *const Font, x: f32) ?[]const u8 {
    var left = r.x;
    var options = std.mem.splitScalar(u8, f.text(item.aux), View.separator);
    while (options.next()) |option| {
        const width = font.measure(option) + 24;
        if (x >= left and x < left + width) return option;
        left += width;
    }
    return null;
}

fn handle(w: *Window, ctx: Context, f: *const View.Frame, input: *const Input.Event) void {
    const g = &w.widgets;
    const io = ctx.io;
    switch (input.*) {
        .pointer_move => |p| {
            g.pointer = .{ p.x, p.y };
            const over: u64 = if (hit(g, f, p.x, p.y)) |i| f.items[i].key else 0;
            if (over != g.hover) {
                g.hover = over;
                g.dirty = true;
            }
        },
        .pointer_down => |p| {
            if (p.button != .left) return;
            g.dirty = true;
            const i = hit(g, f, p.x, p.y) orelse {
                g.focus = 0;
                g.active = 0;
                return;
            };
            g.active = f.items[i].key;
            if (f.items[i].kind == .input and !f.items[i].flag) w.focusInput(f, i) else g.focus = 0;
        },
        .pointer_up => |p| {
            if (p.button != .left) return;
            g.dirty = true;
            defer g.active = 0;
            const i = hit(g, f, p.x, p.y) orelse return;
            const item = &f.items[i];
            if (item.key != g.active or item.flag and item.kind != .toggle) return;
            switch (item.kind) {
                .button => w.post(io, w.eventFor(f, item, .click)),
                .toggle => {
                    var e = w.eventFor(f, item, .change);
                    e.value = if (item.flag) .false else .true;
                    w.post(io, e);
                },
                .select => if (optionAt(f, item, g.rects[i], ctx.font, p.x)) |option| {
                    w.post(io, withText(w.eventFor(f, item, .change), option));
                },
                else => {},
            }
        },
        .wheel => |p| {
            g.dirty = true;
            const step = p.dy * 40;
            if (hit(g, f, g.pointer[0], g.pointer[1])) |i| if (f.items[i].kind == .table and f.items[i].hint > 0) {
                const s = g.tableScroll(f.items[i].key);
                s.* = @max(0, s.* - step);
                return;
            };
            g.scroll = std.math.clamp(g.scroll - step, 0, @max(0, g.content_height - g.height));
        },
        .text => |t| {
            const i = byKey(f, g.focus) orelse return;
            const bytes = t.bytes[0..t.len];
            if (g.edit_len + bytes.len > g.edit.len) return;
            @memcpy(g.edit[g.edit_len..][0..bytes.len], bytes);
            g.edit_len += @intCast(bytes.len);
            g.dirty = true;
            w.post(io, withText(w.eventFor(f, &f.items[i], .change), g.edit[0..g.edit_len]));
        },
        .key => |k| {
            const i = byKey(f, g.focus) orelse return;
            g.dirty = true;
            switch (k.key) {
                .backspace => {
                    if (g.edit_len == 0) return;
                    var at = g.edit_len - 1;
                    while (at > 0 and g.edit[at] & 0xc0 == 0x80) at -= 1;
                    g.edit_len = at;
                    w.post(io, withText(w.eventFor(f, &f.items[i], .change), g.edit[0..g.edit_len]));
                },
                .enter => {
                    w.post(io, withText(w.eventFor(f, &f.items[i], .submit), g.edit[0..g.edit_len]));
                    g.focus = 0;
                },
                .escape => g.focus = 0,
                .tab => {
                    var next = i + 1;
                    while (next < f.items.len) : (next += 1) {
                        if (f.items[next].kind == .input and !f.items[next].flag) return w.focusInput(f, next);
                    }
                    g.focus = 0;
                },
                else => {},
            }
        },
        .resize => |r| {
            g.width = r.width;
            g.height = r.height;
            g.dirty = true;
        },
        .close => {},
        .act => |a| w.act(ctx, f, a),
    }
}

/// A scripted action on the widget named by id (Headless).
fn act(w: *Window, ctx: Context, f: *const View.Frame, a: anytype) void {
    const id = a.id[0..a.id_len];
    const text = a.text[0..a.text_len];
    for (f.items) |*item| {
        if (!std.mem.eql(u8, f.text(item.id), id)) continue;
        if (a.index != 0 and item.index != a.index) continue;
        w.widgets.dirty = true;
        if (item.flag and item.kind != .toggle) return; // disabled
        switch (a.action) {
            .click => if (item.kind == .button) w.post(ctx.io, w.eventFor(f, item, .click)),
            .type => w.post(ctx.io, withText(w.eventFor(f, item, .change), text)),
            .submit => w.post(ctx.io, withText(w.eventFor(f, item, .submit), if (text.len == 0) f.text(item.text) else text)),
            .choose => w.post(ctx.io, withText(w.eventFor(f, item, .change), text)),
            .toggle => {
                var e = w.eventFor(f, item, .change);
                e.value = if (item.flag) .false else .true;
                w.post(ctx.io, e);
            },
        }
        return;
    }
}

fn draw(w: *Window, ctx: Context, f: *const View.Frame, d: *DrawList) void {
    const g = &w.widgets;
    const font = ctx.font;
    const view: Rect = .{ .w = g.width, .h = g.height };
    d.reset(view);
    d.fill(view, theme.background);
    var i: usize = 0;
    while (i < f.items.len) {
        const item = &f.items[i];
        const r = g.rects[i];
        const ty = r.y + (r.h - font.line_height) / 2;
        const hovered = item.key == g.hover and !item.flag;
        switch (item.kind) {
            .column, .row, .spacer, .cell, .each, .when => {},
            .text => _ = d.text(r.x, ty, f.text(item.text), theme.text),
            .number => _ = d.text(r.x, ty, f.text(item.text), theme.text),
            .separator => d.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, theme.border),
            .button => {
                const pressed = item.key == g.active;
                const color = if (item.flag) theme.panel else if (pressed) theme.accent else if (hovered) theme.accent_hover else theme.accent;
                d.fill(r, color);
                const label = f.text(item.text);
                _ = d.text(r.x + (r.w - font.measure(label)) / 2, ty, label, if (item.flag) theme.dim else theme.text);
            },
            .input => {
                const focused = item.key == g.focus;
                d.fill(r, if (hovered and !focused) theme.panel_hover else theme.panel);
                d.outline(r, 1, if (focused) theme.accent else theme.border);
                const shown = if (focused) g.edit[0..g.edit_len] else f.text(item.text);
                d.setClip(r.inset(2).intersect(view));
                if (shown.len == 0 and !focused) {
                    _ = d.text(r.x + 8, ty, f.text(item.aux), theme.dim);
                } else {
                    const width = d.text(r.x + 8, ty, shown, if (item.flag) theme.dim else theme.text);
                    if (focused) d.fill(.{ .x = r.x + 9 + width, .y = ty, .w = 1, .h = font.line_height }, theme.text);
                }
                d.setClip(view);
            },
            .toggle => {
                const box: Rect = .{ .x = r.x, .y = r.y + (r.h - 18) / 2, .w = 18, .h = 18 };
                d.fill(box, if (hovered) theme.panel_hover else theme.panel);
                d.outline(box, 1, theme.border);
                if (item.flag) d.fill(box.inset(4), theme.accent);
                _ = d.text(r.x + 26, ty, f.text(item.text), theme.text);
            },
            .select => {
                var left = r.x;
                var options = std.mem.splitScalar(u8, f.text(item.aux), View.separator);
                var n: i32 = 0;
                while (options.next()) |option| : (n += 1) {
                    const width = font.measure(option) + 24;
                    const cell: Rect = .{ .x = left, .y = r.y, .w = width, .h = r.h };
                    const chosen = n == item.choice;
                    d.fill(cell, if (chosen) theme.accent else if (hovered and cell.contains(g.pointer[0], g.pointer[1])) theme.panel_hover else theme.panel);
                    _ = d.text(left + 12, ty, option, if (chosen) theme.text else theme.dim);
                    left += width;
                }
                d.outline(r, 1, theme.border);
            },
            .table => drawTable(g, f, i, d, font, view),
            .book => drawBook(ctx, item, r, d),
            .chart => drawChart(ctx, item, r, d),
        }
        // A table draws its own cells.
        i += if (item.kind == .table) item.size else 1;
    }
}

fn drawTable(g: *Widgets, f: *const View.Frame, i: usize, d: *DrawList, font: *const Font, view: Rect) void {
    const item = &f.items[i];
    const r = g.rects[i];
    const row_h = rowHeight(font);
    var columns: f32 = 0;
    var titles = std.mem.splitScalar(u8, f.text(item.aux), View.separator);
    while (titles.next()) |_| columns += 1;
    if (item.aux.len == 0) columns = 0;
    var child = i + 1;
    while (child < i + item.size) : (child += 1) columns = @max(columns, f.items[child].hint);
    if (columns == 0) return;
    const col_w = r.w / columns;
    d.fill(r, theme.panel);
    titles = std.mem.splitScalar(u8, f.text(item.aux), View.separator);
    var c: f32 = 0;
    if (item.aux.len != 0) while (titles.next()) |title| : (c += 1) {
        _ = d.text(r.x + 8 + c * col_w, r.y + 3, title, theme.dim);
    };
    d.fill(.{ .x = r.x, .y = r.y + row_h, .w = r.w, .h = 1 }, theme.border);
    const body: Rect = .{ .x = r.x, .y = r.y + row_h, .w = r.w, .h = r.h - row_h };
    const scroll = if (item.hint > 0) g.tableScroll(item.key).* else 0;
    d.setClip(body.intersect(view));
    child = i + 1;
    while (child < i + item.size) : (child += 1) {
        const cell = &f.items[child];
        const y = body.y + (@as(f32, @floatFromInt(cell.index)) - 1) * row_h - scroll;
        if (y + row_h < body.y or y > body.y + body.h) continue;
        _ = d.text(r.x + 8 + (cell.hint - 1) * col_w, y + 3, f.text(cell.text), theme.text);
    }
    d.setClip(view);
}

fn decimalsFor(price: f64) usize {
    if (price >= 10000) return 0;
    if (price >= 100) return 2;
    if (price >= 1) return 4;
    return 6;
}

/// Enough decimals to tell a book's neighbouring levels apart, from the
/// smallest gap between them, such as 1 for levels 0.5 apart.
fn bookDecimals(bids: []const feed.Level, asks: []const feed.Level) usize {
    var gap = std.math.inf(f64);
    for ([_][]const feed.Level{ bids, asks }) |side| {
        if (side.len < 2) continue;
        for (1..@min(side.len, 32)) |i| {
            const step = @abs(side[i].price - side[i - 1].price);
            if (step > 0) gap = @min(gap, step);
        }
    }
    if (std.math.isInf(gap)) return decimalsFor(if (bids.len > 0) bids[0].price else asks[0].price);
    var decimals: usize = 0;
    var scaled = gap;
    while (decimals < 8 and @abs(scaled - @round(scaled)) > 1e-6 * @max(1, scaled)) : (decimals += 1) scaled *= 10;
    return decimals;
}

fn drawBook(ctx: Context, item: *const View.Item, r: Rect, d: *DrawList) void {
    const font = ctx.font;
    const row_h = rowHeight(font);
    d.fill(r, theme.panel);
    const book = ctx.book;
    const ok = if (ctx.feeds.get(item.feed)) |fd| fd.readBook(ctx.io, book) else false;
    if (!ok or book.bid_count + book.ask_count == 0) {
        _ = d.text(r.x + 8, r.y + 4, "waiting for the book...", theme.dim);
        return;
    }
    const depth: u32 = @intFromFloat(bookDepth(item));
    const asks = book.askLevels()[0..@min(depth, book.ask_count)];
    const bids = book.bidLevels()[0..@min(depth, book.bid_count)];
    var largest: f64 = 0;
    for (asks) |l| largest = @max(largest, l.size);
    for (bids) |l| largest = @max(largest, l.size);
    const decimals = bookDecimals(bids, asks);
    const right = r.x + r.w - 8;
    _ = d.text(r.x + 8, r.y + 3, "Price", theme.dim);
    d.textRight(right, r.y + 3, "Size", theme.dim);
    var buffer: [64]u8 = undefined;
    // Asks, worst at the top, so the best two prices meet in the middle.
    for (asks, 0..) |level, n| {
        const y = r.y + row_h * @as(f32, @floatFromInt(asks.len - n));
        bookRow(d, font, r, y, level, largest, decimals, theme.red, &buffer);
    }
    const mid_y = r.y + row_h * @as(f32, @floatFromInt(asks.len + 1));
    if (bids.len > 0 and asks.len > 0) {
        const spread = asks[0].price - bids[0].price;
        const line = std.fmt.bufPrint(&buffer, "spread {d:.[1]}", .{ spread, decimals }) catch "";
        _ = d.text(r.x + 8, mid_y + 3, line, theme.dim);
    }
    for (bids, 0..) |level, n| {
        const y = mid_y + row_h * @as(f32, @floatFromInt(n + 1));
        bookRow(d, font, r, y, level, largest, decimals, theme.green, &buffer);
    }
}

fn bookRow(d: *DrawList, font: *const Font, r: Rect, y: f32, level: feed.Level, largest: f64, decimals: usize, color: DrawList.Color, buffer: []u8) void {
    const row_h = rowHeight(font);
    const share: f32 = if (largest > 0) @floatCast(level.size / largest) else 0;
    var bar = color;
    bar.a = 0.18;
    d.fill(.{ .x = r.x + r.w * (1 - share), .y = y, .w = r.w * share, .h = row_h - 1 }, bar);
    _ = d.text(r.x + 8, y + 3, std.fmt.bufPrint(buffer, "{d:.[1]}", .{ level.price, decimals }) catch "", color);
    d.textRight(r.x + r.w - 8, y + 3, std.fmt.bufPrint(buffer, "{d:.4}", .{level.size}) catch "", theme.text);
}

fn drawChart(ctx: Context, item: *const View.Item, r: Rect, d: *DrawList) void {
    d.fill(r, theme.panel);
    const series = ctx.series;
    const ok = if (ctx.feeds.get(item.feed)) |fd| fd.readSeries(ctx.io, series) else false;
    if (!ok or series.count == 0) {
        _ = d.text(r.x + 8, r.y + 4, "waiting for candles...", theme.dim);
        return;
    }
    const axis_w: f32 = 72;
    const plot: Rect = .{ .x = r.x + 4, .y = r.y + 8, .w = r.w - axis_w - 8, .h = r.h - 16 };
    // One column per candle, at most one per 6 pixels; when there are more
    // candles than columns, each column merges the candles it covers.
    const columns: u32 = @max(1, @as(u32, @intFromFloat(plot.w / 6)));
    const shown: u32 = @min(series.count, columns * 8);
    const first = series.count - shown;
    const per_column: u32 = @max(1, (shown + columns - 1) / columns);
    const used: u32 = (shown + per_column - 1) / per_column;
    var low = std.math.inf(f64);
    var high = -std.math.inf(f64);
    for (first..series.count) |n| {
        const candle = series.at(@intCast(n));
        low = @min(low, candle.low);
        high = @max(high, candle.high);
    }
    if (!(high > low)) high = low + 1;
    const scale = plot.h / @as(f32, @floatCast(high - low));
    const y = struct {
        fn of(plot_: Rect, high_: f64, scale_: f32, price: f64) f32 {
            return plot_.y + @as(f32, @floatCast(high_ - price)) * scale_;
        }
    }.of;
    const decimals = decimalsFor(high);
    var buffer: [64]u8 = undefined;
    const last = series.at(series.count - 1).close;
    const last_y = y(plot, high, scale, last);
    for (0..5) |n| {
        const price = low + (high - low) * @as(f64, @floatFromInt(n)) / 4;
        const line_y = y(plot, high, scale, price);
        d.fill(.{ .x = plot.x, .y = line_y, .w = plot.w, .h = 1 }, theme.border);
        // The last price's tag covers the labels next to it.
        if (@abs(line_y - last_y) < ctx.font.line_height) continue;
        _ = d.text(plot.x + plot.w + 8, line_y - ctx.font.line_height / 2, std.fmt.bufPrint(&buffer, "{d:.[1]}", .{ price, decimals }) catch "", theme.dim);
    }
    const slot_w = plot.w / @as(f32, @floatFromInt(columns));
    const start_col = columns - used;
    var col: u32 = 0;
    while (col < used) : (col += 1) {
        const from = first + col * per_column;
        const to = @min(series.count, from + per_column);
        const open = series.at(@intCast(from)).open;
        const close = series.at(@intCast(to - 1)).close;
        var c_low = std.math.inf(f64);
        var c_high = -std.math.inf(f64);
        for (from..to) |n| {
            c_low = @min(c_low, series.at(@intCast(n)).low);
            c_high = @max(c_high, series.at(@intCast(n)).high);
        }
        const x = plot.x + @as(f32, @floatFromInt(start_col + col)) * slot_w;
        const color = if (close >= open) theme.green else theme.red;
        const body_top = y(plot, high, scale, @max(open, close));
        const body_bottom = y(plot, high, scale, @min(open, close));
        d.fill(.{ .x = x + slot_w / 2 - 0.5, .y = y(plot, high, scale, c_high), .w = 1, .h = y(plot, high, scale, c_low) - y(plot, high, scale, c_high) }, color);
        d.fill(.{ .x = x + 1, .y = body_top, .w = @max(1, slot_w - 2), .h = @max(1, body_bottom - body_top) }, color);
    }
    d.fill(.{ .x = plot.x, .y = last_y, .w = plot.w, .h = 1 }, theme.accent);
    d.fill(.{ .x = plot.x + plot.w + 4, .y = last_y - 9, .w = axis_w - 4, .h = 18 }, theme.accent);
    _ = d.text(plot.x + plot.w + 8, last_y - ctx.font.line_height / 2, std.fmt.bufPrint(&buffer, "{d:.[1]}", .{ last, decimals }) catch "", theme.text);
}

// Props: the plain values one thread hands a window it opens, copied out
// of one Lua state into bytes and into another.

const Tag = enum(u8) { nil, false, true, integer, number, string, table, end };
const max_props_depth = 16;

/// Copy the value at `index` into the slot's props.
pub fn writeProps(w: *Window, l: Lua, index: c_int, message: *Diagnostic) Diagnostic.Error!void {
    var writer: std.Io.Writer = .fixed(&w.props);
    writeValue(&writer, l, l.absIndex(index), 0) catch |err| return switch (err) {
        error.WriteFailed => message.fail("window props hold more than {d} KiB", .{w.props.len >> 10}),
        error.Unsupported => message.fail("window props must be plain values: nil, booleans, numbers, strings and tables of them", .{}),
        error.TooDeep => message.fail("window props are nested more than {d} deep", .{max_props_depth}),
    };
    w.props_len = @intCast(writer.end);
}

fn writeValue(writer: *std.Io.Writer, l: Lua, index: c_int, depth: u32) (std.Io.Writer.Error || error{ Unsupported, TooDeep })!void {
    switch (l.typeOf(index)) {
        .none, .nil => try writer.writeByte(@intFromEnum(Tag.nil)),
        .boolean => try writer.writeByte(@intFromEnum(if (l.toBoolean(index)) Tag.true else Tag.false)),
        .number => if (l.isInteger(index)) {
            try writer.writeByte(@intFromEnum(Tag.integer));
            try writer.writeInt(i64, l.toInteger(index).?, .little);
        } else {
            try writer.writeByte(@intFromEnum(Tag.number));
            try writer.writeInt(u64, @bitCast(l.toNumber(index).?), .little);
        },
        .string => {
            const bytes = l.stringAt(index).?;
            try writer.writeByte(@intFromEnum(Tag.string));
            try writer.writeInt(u32, @intCast(bytes.len), .little);
            try writer.writeAll(bytes);
        },
        .table => {
            if (depth == max_props_depth or !l.checkStack(3)) return error.TooDeep;
            try writer.writeByte(@intFromEnum(Tag.table));
            l.pushNil();
            while (l.next(index)) {
                const top = l.getTop();
                try writeValue(writer, l, top - 1, depth + 1);
                try writeValue(writer, l, top, depth + 1);
                l.pop(1);
            }
            try writer.writeByte(@intFromEnum(Tag.end));
        },
        else => return error.Unsupported,
    }
}

/// Push the slot's props onto `l`.
pub fn pushProps(w: *const Window, l: Lua) void {
    var at: usize = 0;
    if (w.props_len == 0) return l.pushNil();
    l.growStack(2 * max_props_depth + 4);
    pushValue(w.props[0..w.props_len], &at, l);
}

fn pushValue(bytes: []const u8, at: *usize, l: Lua) void {
    const tag: Tag = @enumFromInt(bytes[at.*]);
    at.* += 1;
    switch (tag) {
        .nil, .end => l.pushNil(),
        .false => l.pushBoolean(false),
        .true => l.pushBoolean(true),
        .integer => {
            l.pushInteger(std.mem.readInt(i64, bytes[at.*..][0..8], .little));
            at.* += 8;
        },
        .number => {
            l.pushNumber(@bitCast(std.mem.readInt(u64, bytes[at.*..][0..8], .little)));
            at.* += 8;
        },
        .string => {
            const len = std.mem.readInt(u32, bytes[at.*..][0..4], .little);
            at.* += 4;
            l.pushString(bytes[at.*..][0..len]);
            at.* += len;
        },
        .table => {
            l.createTable(0, 0);
            while (bytes[at.*] != @intFromEnum(Tag.end)) {
                pushValue(bytes, at, l);
                pushValue(bytes, at, l);
                l.rawSet(-3);
            }
            at.* += 1;
        },
    }
}

test "Window: props survive the trip between two Lua states" {
    const gpa = std.testing.allocator;
    const a = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer a.close();
    a.openLibs();
    const b = Lua.init(&gpa) orelse return error.OutOfMemory;
    defer b.close();
    b.openLibs();
    const w = try std.testing.allocator.create(Window);
    defer std.testing.allocator.destroy(w);
    w.* = .{};
    var message: Diagnostic = .{};
    try std.testing.expect(a.loadString("return { coin = 'BTC', size = 0.5, levels = { 1, 2 }, live = true, feed = { feed = 3 } }") and a.pcall(0, 1));
    try w.writeProps(a, -1, &message);
    w.pushProps(b);
    b.setGlobal("p");
    try std.testing.expect(b.loadString("assert(p.coin == 'BTC' and p.size == 0.5 and p.levels[2] == 2 and p.live and p.feed.feed == 3)") and b.pcall(0, 0));

    try std.testing.expect(a.loadString("return { f = print }") and a.pcall(0, 1));
    try std.testing.expectError(error.Failed, w.writeProps(a, -1, &message));
}

test "Window: a published Frame reaches the UI thread once" {
    const w = try std.testing.allocator.create(Window);
    defer std.testing.allocator.destroy(w);
    w.* = .{};
    _ = w.prepare("w.lua");
    try std.testing.expectEqual(0, w.latest().serial);
    w.publish();
    try std.testing.expectEqual(1, w.latest().serial);
    try std.testing.expect(w.middle.load(.acquire) & fresh == 0);
    w.publish();
    w.publish();
    try std.testing.expectEqual(3, w.latest().serial);
}

test "bookDecimals: enough to tell neighbouring levels apart" {
    const half: []const feed.Level = &.{ .{ .price = 30000.5, .size = 1 }, .{ .price = 30000, .size = 1 } };
    try std.testing.expectEqual(1, bookDecimals(half, &.{}));
    const quarter: []const feed.Level = &.{ .{ .price = 2.25, .size = 1 }, .{ .price = 2.5, .size = 1 } };
    try std.testing.expectEqual(2, bookDecimals(&.{}, quarter));
    const whole: []const feed.Level = &.{ .{ .price = 101, .size = 1 }, .{ .price = 100, .size = 1 } };
    try std.testing.expectEqual(0, bookDecimals(whole, &.{}));
}
