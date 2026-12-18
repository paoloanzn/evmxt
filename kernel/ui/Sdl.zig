//! The desktop Backend: each window is an SDL window with SDL's 2D
//! renderer, which draws a DrawList as textured triangles, all of them
//! sampling one texture, the font's atlas (whose white pixel fills shapes).
//!
//! Sizes in the UI core are logical points. A window's content scale turns
//! them into SDL's window coordinates (1 on most screens; 2 on X11 with a
//! doubled DPI), and its display scale into pixels, so text and lines stay
//! sharp on high-density screens. The font is baked once, at the primary
//! display's scale.
//!
//! SDL wants its video calls on the main thread: the UI thread (kernel/ui)
//! is the main thread, and only it calls a Backend.

const std = @import("std");
const c = @import("sdl");

const Diagnostic = @import("../Diagnostic.zig");
const DrawList = @import("DrawList.zig");
const Font = @import("Font.zig");
const Input = @import("Input.zig");
const Static = @import("../Static.zig");
const View = @import("View.zig");
const ui = @import("main.zig");

const Sdl = @This();

config: Config,
/// Whether SDL's video subsystem is up; it starts with the first window.
started: bool = false,
windows: [ui.max_windows]Shown = @splat(.{}),

pub const Config = struct {
    /// The SDL render driver to use, such as "opengl", "direct3d11",
    /// "metal" or "software"; empty lets SDL choose.
    renderer: [:0]const u8 = "",
};

/// A window, by its slot.
pub const Surface = u32;

const Shown = struct {
    window: ?*c.SDL_Window = null,
    renderer: ?*c.SDL_Renderer = null,
    atlas: ?*c.SDL_Texture = null,
    id: c.SDL_WindowID = 0,
    /// Window coordinates per logical point.
    content_scale: f32 = 1,
};

pub fn init(s: *Sdl, _: Static, _: std.Io, config: Config) Static.Error!void {
    s.* = .{ .config = config };
}

pub fn deinit(s: *Sdl) void {
    for (0..ui.max_windows) |i| s.close(@intCast(i));
    if (s.started) c.SDL_Quit();
}

fn start(s: *Sdl) bool {
    if (s.started) return true;
    // Ctrl+C stops stx as it always has, rather than becoming an SDL event.
    _ = c.SDL_SetHint(c.SDL_HINT_NO_SIGNAL_HANDLERS, "1");
    s.started = c.SDL_Init(c.SDL_INIT_VIDEO);
    return s.started;
}

/// The primary display's scale, for baking the font: 1 without a display.
pub fn scale(s: *Sdl) f32 {
    if (!s.start()) return 1;
    const value = c.SDL_GetDisplayContentScale(c.SDL_GetPrimaryDisplay());
    return if (value > 0) value else 1;
}

pub fn open(s: *Sdl, spec: *const ui.Spec, atlas: *const Font.Atlas, message: *Diagnostic) Diagnostic.Error!Surface {
    if (!s.start()) return message.fail("cannot start SDL's video: {s}", .{c.SDL_GetError()});
    const shown = &s.windows[spec.window];
    errdefer s.close(spec.window);
    const content_scale = s.scale();
    const flags = c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
    shown.window = c.SDL_CreateWindow(spec.title.ptr, @intFromFloat(@round(spec.width * content_scale)), @intFromFloat(@round(spec.height * content_scale)), flags) orelse
        return message.fail("cannot open window {s}: {s}", .{ spec.title, c.SDL_GetError() });
    const window = shown.window.?;
    shown.renderer = c.SDL_CreateRenderer(window, if (s.config.renderer.len == 0) null else s.config.renderer.ptr) orelse
        return message.fail("cannot draw in window {s}: {s}", .{ spec.title, c.SDL_GetError() });
    shown.atlas = c.SDL_CreateTexture(shown.renderer, c.SDL_PIXELFORMAT_RGBA32, c.SDL_TEXTUREACCESS_STATIC, Font.Atlas.width, Font.Atlas.height) orelse
        return message.fail("cannot load the font into window {s}: {s}", .{ spec.title, c.SDL_GetError() });
    if (!c.SDL_UpdateTexture(shown.atlas, null, &atlas.pixels, Font.Atlas.width * 4) or
        !c.SDL_SetTextureBlendMode(shown.atlas, c.SDL_BLENDMODE_BLEND))
        return message.fail("cannot load the font into window {s}: {s}", .{ spec.title, c.SDL_GetError() });
    _ = c.SDL_SetTextureScaleMode(shown.atlas, c.SDL_SCALEMODE_LINEAR);
    shown.id = c.SDL_GetWindowID(window);
    s.rescale(shown);
    // Typed text arrives as text events only while text input is on.
    _ = c.SDL_StartTextInput(window);
    return spec.window;
}

/// Follow the window's display: points to window coordinates and pixels.
fn rescale(_: *Sdl, shown: *Shown) void {
    const display = c.SDL_GetWindowDisplayScale(shown.window);
    const density = c.SDL_GetWindowPixelDensity(shown.window);
    if (display > 0 and density > 0) shown.content_scale = display / density;
    if (display > 0) _ = c.SDL_SetRenderScale(shown.renderer, display, display);
}

pub fn close(s: *Sdl, surface: Surface) void {
    const shown = &s.windows[surface];
    if (shown.atlas) |t| c.SDL_DestroyTexture(t);
    if (shown.renderer) |r| c.SDL_DestroyRenderer(r);
    if (shown.window) |w| c.SDL_DestroyWindow(w);
    shown.* = .{};
}

fn slotOf(s: *Sdl, id: c.SDL_WindowID) ?u32 {
    for (&s.windows, 0..) |*shown, i| {
        if (shown.window != null and shown.id == id) return @intCast(i);
    }
    return null;
}

pub fn poll(s: *Sdl, input: *Input, wait: ui.Wait) void {
    var event: c.SDL_Event = undefined;
    if (!c.SDL_WaitEventTimeout(&event, @intCast(wait.timeout_ms))) return;
    s.translate(input, &event);
    while (c.SDL_PollEvent(&event)) s.translate(input, &event);
}

/// Add the core's view of one SDL event to `input`, in logical points.
fn translate(s: *Sdl, input: *Input, event: *const c.SDL_Event) void {
    switch (event.type) {
        c.SDL_EVENT_QUIT => for (&s.windows, 0..) |*shown, i| {
            if (shown.window != null) input.add(.{ .close = .{ .window = @intCast(i) } });
        },
        c.SDL_EVENT_MOUSE_MOTION => {
            const m = &event.motion;
            const slot = s.slotOf(m.windowID) orelse return;
            const k = s.windows[slot].content_scale;
            input.add(.{ .pointer_move = .{ .window = slot, .x = m.x / k, .y = m.y / k } });
        },
        c.SDL_EVENT_MOUSE_BUTTON_DOWN, c.SDL_EVENT_MOUSE_BUTTON_UP => {
            const m = &event.button;
            const slot = s.slotOf(m.windowID) orelse return;
            const k = s.windows[slot].content_scale;
            const button: Input.Button = switch (m.button) {
                c.SDL_BUTTON_LEFT => .left,
                c.SDL_BUTTON_RIGHT => .right,
                c.SDL_BUTTON_MIDDLE => .middle,
                else => return,
            };
            if (event.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN)
                input.add(.{ .pointer_down = .{ .window = slot, .x = m.x / k, .y = m.y / k, .button = button } })
            else
                input.add(.{ .pointer_up = .{ .window = slot, .x = m.x / k, .y = m.y / k, .button = button } });
        },
        c.SDL_EVENT_MOUSE_WHEEL => {
            const m = &event.wheel;
            const slot = s.slotOf(m.windowID) orelse return;
            const dy = if (m.direction == c.SDL_MOUSEWHEEL_FLIPPED) -m.y else m.y;
            input.add(.{ .wheel = .{ .window = slot, .dy = dy } });
        },
        c.SDL_EVENT_TEXT_INPUT => {
            const t = &event.text;
            const slot = s.slotOf(t.windowID) orelse return;
            const text = std.mem.span(t.text);
            var e: @FieldType(Input.Event, "text") = .{ .window = slot, .bytes = undefined, .len = 0 };
            // Split long input at UTF-8 boundaries, one event per piece.
            var rest = text;
            while (rest.len != 0) {
                var n = @min(rest.len, e.bytes.len);
                while (n < rest.len and n > 0 and rest[n] & 0xc0 == 0x80) n -= 1;
                if (n == 0) return;
                @memcpy(e.bytes[0..n], rest[0..n]);
                e.len = @intCast(n);
                input.add(.{ .text = e });
                rest = rest[n..];
            }
        },
        c.SDL_EVENT_KEY_DOWN => {
            const k = &event.key;
            const slot = s.slotOf(k.windowID) orelse return;
            const key: Input.Key = switch (k.key) {
                c.SDLK_BACKSPACE => .backspace,
                c.SDLK_DELETE => .delete,
                c.SDLK_RETURN, c.SDLK_KP_ENTER => .enter,
                c.SDLK_ESCAPE => .escape,
                c.SDLK_TAB => .tab,
                c.SDLK_LEFT => .left,
                c.SDLK_RIGHT => .right,
                c.SDLK_HOME => .home,
                c.SDLK_END => .end,
                else => return,
            };
            input.add(.{ .key = .{ .window = slot, .key = key } });
        },
        c.SDL_EVENT_WINDOW_RESIZED,
        c.SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED,
        c.SDL_EVENT_WINDOW_DISPLAY_SCALE_CHANGED,
        c.SDL_EVENT_WINDOW_EXPOSED,
        => {
            const slot = s.slotOf(event.window.windowID) orelse return;
            const shown = &s.windows[slot];
            s.rescale(shown);
            var w: c_int = 0;
            var h: c_int = 0;
            _ = c.SDL_GetWindowSize(shown.window, &w, &h);
            const k = shown.content_scale;
            // Also redraws an exposed window, at the size it has.
            input.add(.{ .resize = .{ .window = slot, .width = @as(f32, @floatFromInt(w)) / k, .height = @as(f32, @floatFromInt(h)) / k } });
        },
        c.SDL_EVENT_WINDOW_CLOSE_REQUESTED => {
            const slot = s.slotOf(event.window.windowID) orelse return;
            input.add(.{ .close = .{ .window = slot } });
        },
        else => {},
    }
}

pub fn present(s: *Sdl, surface: Surface, draw: *const DrawList, _: *const View.Frame) void {
    const shown = &s.windows[surface];
    const renderer = shown.renderer orelse return;
    _ = c.SDL_SetRenderClipRect(renderer, null);
    _ = c.SDL_SetRenderDrawColor(renderer, 0, 0, 0, 255);
    _ = c.SDL_RenderClear(renderer);
    const vertices = draw.vertices[0..draw.vertex_count];
    const indices = draw.indices[0..draw.index_count];
    // DrawList.Vertex is laid out as SDL_Vertex.
    comptime std.debug.assert(@sizeOf(DrawList.Vertex) == @sizeOf(c.SDL_Vertex));
    const sdl_vertices: [*]const c.SDL_Vertex = @ptrCast(vertices.ptr);
    const sdl_indices: [*]const c_int = @ptrCast(indices.ptr);
    for (draw.commands[0..draw.command_count]) |command| {
        if (command.count == 0) continue;
        const r = command.clip;
        const x0 = @floor(r.x);
        const y0 = @floor(r.y);
        const clip: c.SDL_Rect = .{
            .x = @intFromFloat(x0),
            .y = @intFromFloat(y0),
            .w = @intFromFloat(@max(0, @ceil(r.x + r.w) - x0)),
            .h = @intFromFloat(@max(0, @ceil(r.y + r.h) - y0)),
        };
        _ = c.SDL_SetRenderClipRect(renderer, &clip);
        _ = c.SDL_RenderGeometry(renderer, shown.atlas, sdl_vertices, @intCast(vertices.len), sdl_indices + command.first, @intCast(command.count));
    }
    _ = c.SDL_RenderPresent(renderer);
}
