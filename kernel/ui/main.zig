//! The UI: windows that Lua fills, drawn on the process's main thread by a
//! Backend chosen at compile time.
//!
//! Each window runs its own Lua state on its own thread (see
//! kernel/runtime.zig): its `update` turns events into a new state, and its
//! `view` fills a compiled `View` with values. The UI thread draws the
//! latest Frame of every window and turns input into events. It is the
//! main thread because some systems (macOS) take window input there only.

const std = @import("std");
const feed = @import("../feed.zig");

const Diagnostic = @import("../Diagnostic.zig");
const Scratch = @import("../Scratch.zig");
const Signal = @import("../datastruct/main.zig").Signal;
const Static = @import("../Static.zig");

pub const DrawList = @import("DrawList.zig");
pub const Font = @import("Font.zig");
pub const Headless = @import("Headless.zig");
pub const Sdl = @import("Sdl.zig");
pub const Input = @import("Input.zig");
pub const View = @import("View.zig");
pub const Window = @import("Window.zig");

/// The most windows open at once.
pub const max_windows = 8;

/// What a Backend opens a window with.
pub const Spec = struct {
    /// The window's slot, which its input events carry.
    window: u32,
    title: [:0]const u8,
    width: f32,
    height: f32,
};

/// How long `poll` may wait, and whether every window is idle: its Lua
/// thread handled every event and the latest Frame is drawn.
pub const Wait = struct {
    timeout_ms: u32,
    idle: bool,
};

/// The font's size in logical pixels.
const font_size = 15;

const max_vertices = 64 * 1024;
const max_commands = 1024;
const font_scratch_size = 512 * 1024;

/// The UI thread for `Backend`, which needs:
///
/// - `Surface`, a handle to one OS window;
/// - `Config`, its settings from `global_config.ui`, a struct whose fields
///   all have defaults;
/// - `fn init(*Backend, Static, std.Io, Config) Static.Error!void`, which
///   must not touch the display: a program that opens no window runs
///   where there is none;
/// - `fn open(*Backend, *const Spec, *const Font.Atlas, *Diagnostic)
///   Diagnostic.Error!Surface`;
/// - `fn close(*Backend, Surface) void`;
/// - `fn poll(*Backend, *Input, Wait) void`: the input of every window
///   since the last poll, waiting at most `timeout_ms` for some;
/// - `fn present(*Backend, Surface, *const DrawList, *const View.Frame)
///   void`: show a drawn frame, and the Frame it was drawn from;
///
/// and may have:
///
/// - `fn scale(*Backend) f32`: physical pixels per logical one, read
///   before the first window opens (default 1);
/// - `fn deinit(*Backend) void`;
/// - `fn attach(*Backend, *feed.Registry) void`, called after `init`, for a
///   Backend that reads feeds itself, as Headless prints them;
/// - `static_size: usize`, the most Static `init` takes (default 0).
pub fn Thread(comptime Backend: type) type {
    comptime checkBackend(Backend);
    return struct {
        io: std.Io,
        backend: Backend,
        windows: *[max_windows]Window,
        surfaces: [max_windows]?Backend.Surface = @splat(null),
        font: *Font,
        font_scratch: []u8,
        font_ready: bool = false,
        draw: DrawList,
        feeds: *feed.Registry,
        book: *feed.Book,
        series: *feed.Series,
        input: *Input,
        /// Wakes this thread: a window was requested or finished, the
        /// program ended, or the run stopped.
        signal: Signal = .{},

        const Self = @This();

        pub const Config = Backend.Config;

        pub const static_size = @sizeOf([max_windows]Window) + @sizeOf(Font) + font_scratch_size +
            max_vertices * (@sizeOf(DrawList.Vertex) + 6 * @sizeOf(u32) / 4) + max_commands * @sizeOf(DrawList.Command) +
            @sizeOf(feed.Book) + @sizeOf(feed.Series) + @sizeOf(Input) + 4096 +
            if (@hasDecl(Backend, "static_size")) Backend.static_size else 0;

        pub fn init(t: *Self, static: Static, io: std.Io, config: Config, feeds: *feed.Registry) Static.Error!void {
            const windows = try static.alloc([max_windows]Window, 1);
            for (&windows[0]) |*w| w.* = .{};
            const font = try static.alloc(Font, 1);
            t.* = .{
                .io = io,
                .backend = undefined,
                .windows = &windows[0],
                .font = &font[0],
                .font_scratch = try static.alignedAlloc(u8, .@"16", font_scratch_size),
                .draw = .init(
                    try static.alloc(DrawList.Vertex, max_vertices),
                    try static.alloc(u32, max_vertices * 6 / 4),
                    try static.alloc(DrawList.Command, max_commands),
                    &font[0],
                ),
                .feeds = feeds,
                .book = &(try static.alloc(feed.Book, 1))[0],
                .series = &(try static.alloc(feed.Series, 1))[0],
                .input = &(try static.alloc(Input, 1))[0],
            };
            try t.backend.init(static, io, config);
            if (@hasDecl(Backend, "attach")) t.backend.attach(feeds);
        }

        pub fn deinit(t: *Self) void {
            for (&t.surfaces) |*surface| if (surface.*) |s| {
                t.backend.close(s);
                surface.* = null;
            };
            if (@hasDecl(Backend, "deinit")) t.backend.deinit();
        }

        /// Any thread: claim a free slot for the window file at `path`, or
        /// return null when `max_windows` are in use. The caller writes
        /// the props, then calls `submit`.
        pub fn request(t: *Self, path: []const u8) ?*Window {
            for (t.windows) |*w| {
                if (w.state.cmpxchgStrong(.free, .claimed, .acq_rel, .monotonic) == null) {
                    if (!w.prepare(path)) {
                        w.state.store(.free, .release);
                        return null;
                    }
                    return w;
                }
            }
            return null;
        }

        pub fn submit(t: *Self, w: *Window) void {
            w.state.store(.requested, .release);
            t.signal.notify(t.io);
        }

        pub fn indexOf(t: *const Self, w: *const Window) u32 {
            return @intCast(w - &t.windows[0]);
        }

        /// Run until the program is `done` and every window has closed, or
        /// until the run stops. `start(context, slot)` runs a window's Lua
        /// thread; this thread spawns it when the window is requested.
        pub fn run(t: *Self, context: anytype, comptime start: fn (@TypeOf(context), u32) void, done: *const std.atomic.Value(bool), outcome: *Diagnostic.Outcome) void {
            const io = t.io;
            while (true) {
                const seen = t.signal.seen();
                if (outcome.isStopped()) return t.stop();
                var live: u32 = 0;
                var idle = true;
                for (t.windows, 0..) |*w, i| {
                    switch (w.state.load(.acquire)) {
                        .free => continue,
                        .requested => {
                            if (w.thread == null) {
                                w.thread = io.concurrent(start, .{ context, @as(u32, @intCast(i)) }) catch {
                                    outcome.fail("failed to start the thread of window {s}", .{w.pathText()});
                                    return t.stop();
                                };
                            }
                            idle = false;
                        },
                        .claimed, .starting => idle = false,
                        .open => if (t.surfaces[i] == null) {
                            t.openSurface(w, @intCast(i), outcome) catch return t.stop();
                            // Not idle until its first frame is presented.
                            idle = false;
                        } else if (!w.isIdle()) {
                            idle = false;
                        },
                        .closing => t.closeSurface(i),
                        .finished => {
                            if (w.thread) |*thread| thread.await(io);
                            w.thread = null;
                            t.closeSurface(i);
                            w.state.store(.free, .release);
                            continue;
                        },
                    }
                    live += 1;
                }
                if (live == 0 and done.load(.acquire)) return;
                if (!t.anySurface()) {
                    t.signal.waitTimeout(io, seen, .fromMilliseconds(100));
                    continue;
                }
                t.input.count = 0;
                t.backend.poll(t.input, .{ .timeout_ms = 16, .idle = idle });
                t.frame();
            }
        }

        fn anySurface(t: *const Self) bool {
            for (t.surfaces) |s| if (s != null) return true;
            return false;
        }

        fn openSurface(t: *Self, w: *Window, slot: u32, outcome: *Diagnostic.Outcome) error{Stop}!void {
            if (!t.font_ready) {
                const scale: f32 = if (@hasDecl(Backend, "scale")) t.backend.scale() else 1;
                var owner: std.heap.FixedBufferAllocator = .init(t.font_scratch);
                t.font.init(.init(&owner), font_size, scale);
                t.font_ready = true;
            }
            var title: [129]u8 = undefined;
            @memcpy(title[0..w.title_len], w.titleText());
            title[w.title_len] = 0;
            const spec: Spec = .{ .window = slot, .title = title[0..w.title_len :0], .width = w.width, .height = w.height };
            var message: Diagnostic = .{};
            t.surfaces[slot] = t.backend.open(&spec, &t.font.atlas, &message) catch {
                _ = outcome.record(&message);
                return error.Stop;
            };
            w.widgets.width = w.width;
            w.widgets.height = w.height;
            w.widgets.dirty = true;
        }

        fn closeSurface(t: *Self, slot: usize) void {
            if (t.surfaces[slot]) |s| t.backend.close(s);
            t.surfaces[slot] = null;
        }

        /// Hand each window its input, then draw the ones that changed.
        fn frame(t: *Self) void {
            const ctx: Window.Context = .{ .io = t.io, .font = t.font, .feeds = t.feeds, .book = t.book, .series = t.series };
            var mine: [Input.max_events]Input.Event = undefined;
            for (t.windows, 0..) |*w, i| {
                const surface = t.surfaces[i] orelse continue;
                if (w.state.load(.acquire) != .open) continue;
                var n: usize = 0;
                var closed = false;
                for (t.input.slice()) |event| {
                    if (event.window() != i) continue;
                    if (event == .close) closed = true;
                    mine[n] = event;
                    n += 1;
                }
                if (closed) {
                    // The person closed it: it goes now, and Lua hears of it.
                    w.state.store(.closing, .release);
                    w.post(t.io, .{ .kind = .close });
                    t.closeSurface(i);
                    continue;
                }
                if (w.frame(ctx, mine[0..n], &t.draw)) t.backend.present(surface, &t.draw, w.latest());
            }
        }

        /// The run stopped: wake every window's thread, wait for them, and
        /// close every surface.
        fn stop(t: *Self) void {
            for (t.windows, 0..) |*w, i| {
                w.signal.notify(t.io);
                if (w.thread) |*thread| thread.await(t.io);
                w.thread = null;
                t.closeSurface(i);
                w.state.store(.free, .release);
            }
        }
    };
}

/// A compile error naming what `T` lacks to be a Backend.
fn checkBackend(comptime T: type) void {
    const name = @typeName(T);
    switch (@typeInfo(T)) {
        .@"struct" => {},
        else => @compileError(name ++ " is not a UI backend: it is not a struct"),
    }
    inline for (.{ "Surface", "Config" }) |decl| {
        if (!@hasDecl(T, decl)) @compileError("UI backend " ++ name ++ " needs `pub const " ++ decl ++ "`");
    }
    expectFn(T, "init", fn (*T, Static, std.Io, T.Config) Static.Error!void, true);
    expectFn(T, "open", fn (*T, *const Spec, *const Font.Atlas, *Diagnostic) Diagnostic.Error!T.Surface, true);
    expectFn(T, "close", fn (*T, T.Surface) void, true);
    expectFn(T, "poll", fn (*T, *Input, Wait) void, true);
    expectFn(T, "present", fn (*T, T.Surface, *const DrawList, *const View.Frame) void, true);
    expectFn(T, "scale", fn (*T) f32, false);
    expectFn(T, "deinit", fn (*T) void, false);
    expectFn(T, "attach", fn (*T, *feed.Registry) void, false);
}

fn expectFn(comptime T: type, comptime decl: []const u8, comptime F: type, comptime required: bool) void {
    if (!@hasDecl(T, decl)) {
        if (required) @compileError("UI backend " ++ @typeName(T) ++ " needs `pub fn " ++ decl ++ "` of type " ++ @typeName(F));
        return;
    }
    if (@TypeOf(@field(T, decl)) != F)
        @compileError("UI backend " ++ @typeName(T) ++ "." ++ decl ++ " must be of type " ++ @typeName(F));
}

test {
    _ = DrawList;
    _ = Font;
    _ = Headless;
    _ = Sdl;
    _ = Input;
    _ = View;
    _ = Window;
    _ = Thread(Headless);
    _ = @import("../feed.zig");
}
