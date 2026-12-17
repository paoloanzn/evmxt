//! One frame of one window as textured triangles, the only thing a Backend
//! draws. Every triangle samples the font atlas: glyphs their own pixels,
//! filled shapes its single white pixel. Commands split the triangles by
//! clip rectangle.

const std = @import("std");
const Font = @import("Font.zig");

const DrawList = @This();

vertices: []Vertex,
indices: []u32,
commands: []Command,
vertex_count: u32 = 0,
index_count: u32 = 0,
command_count: u32 = 0,
/// Set when a buffer ran out: what did not fit is not drawn.
truncated: bool = false,
font: *const Font,

/// Laid out as SDL_Vertex, so a Backend can hand the array over as is.
pub const Vertex = extern struct {
    x: f32,
    y: f32,
    color: Color,
    u: f32,
    v: f32,
};

pub const Color = extern struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32,

    /// From 0xRRGGBB and an opacity.
    pub fn hex(rgb: u24, a: f32) Color {
        return .{
            .r = @as(f32, @floatFromInt((rgb >> 16) & 0xff)) / 255,
            .g = @as(f32, @floatFromInt((rgb >> 8) & 0xff)) / 255,
            .b = @as(f32, @floatFromInt(rgb & 0xff)) / 255,
            .a = a,
        };
    }
};

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn contains(r: Rect, x: f32, y: f32) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x, b.x);
        const y0 = @max(a.y, b.y);
        const x1 = @min(a.x + a.w, b.x + b.w);
        const y1 = @min(a.y + a.h, b.y + b.h);
        return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
    }

    pub fn inset(r: Rect, by: f32) Rect {
        return .{ .x = r.x + by, .y = r.y + by, .w = @max(0, r.w - 2 * by), .h = @max(0, r.h - 2 * by) };
    }
};

/// Triangles `first` to `first + count` of `indices`, drawn inside `clip`.
pub const Command = struct {
    clip: Rect,
    first: u32,
    count: u32,
};

pub fn init(vertices: []Vertex, indices: []u32, commands: []Command, font: *const Font) DrawList {
    return .{ .vertices = vertices, .indices = indices, .commands = commands, .font = font };
}

/// Start an empty frame clipped to `clip`.
pub fn reset(d: *DrawList, clip: Rect) void {
    d.vertex_count = 0;
    d.index_count = 0;
    d.command_count = 0;
    d.truncated = false;
    d.setClip(clip);
}

pub fn vertexSlice(d: *const DrawList) []const Vertex {
    return d.vertices[0..d.vertex_count];
}

pub fn indexSlice(d: *const DrawList) []const u32 {
    return d.indices[0..d.index_count];
}

pub fn commandSlice(d: *const DrawList) []const Command {
    return d.commands[0..d.command_count];
}

/// Draw what follows inside `clip`.
pub fn setClip(d: *DrawList, clip: Rect) void {
    if (d.command_count != 0) {
        const last = &d.commands[d.command_count - 1];
        if (last.count == 0) {
            last.clip = clip;
            return;
        }
    }
    if (d.command_count == d.commands.len) {
        d.truncated = true;
        return;
    }
    d.commands[d.command_count] = .{ .clip = clip, .first = d.index_count, .count = 0 };
    d.command_count += 1;
}

pub fn currentClip(d: *const DrawList) Rect {
    return d.commands[d.command_count - 1].clip;
}

/// A quad from screen corners (x0, y0)-(x1, y1) and atlas corners.
fn quad(d: *DrawList, x0: f32, y0: f32, x1: f32, y1: f32, uv0: [2]f32, uv1: [2]f32, color: Color) void {
    if (d.vertex_count + 4 > d.vertices.len or d.index_count + 6 > d.indices.len or d.command_count == 0) {
        d.truncated = true;
        return;
    }
    const v = d.vertex_count;
    d.vertices[v + 0] = .{ .x = x0, .y = y0, .color = color, .u = uv0[0], .v = uv0[1] };
    d.vertices[v + 1] = .{ .x = x1, .y = y0, .color = color, .u = uv1[0], .v = uv0[1] };
    d.vertices[v + 2] = .{ .x = x1, .y = y1, .color = color, .u = uv1[0], .v = uv1[1] };
    d.vertices[v + 3] = .{ .x = x0, .y = y1, .color = color, .u = uv0[0], .v = uv1[1] };
    const i = d.index_count;
    d.indices[i..][0..6].* = .{ v, v + 1, v + 2, v, v + 2, v + 3 };
    d.vertex_count += 4;
    d.index_count += 6;
    d.commands[d.command_count - 1].count += 6;
}

pub fn fill(d: *DrawList, r: Rect, color: Color) void {
    if (r.w <= 0 or r.h <= 0) return;
    const white = d.font.white;
    d.quad(r.x, r.y, r.x + r.w, r.y + r.h, white, white, color);
}

/// A rectangle's outline, `width` thick, inside it.
pub fn outline(d: *DrawList, r: Rect, width: f32, color: Color) void {
    d.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = width }, color);
    d.fill(.{ .x = r.x, .y = r.y + r.h - width, .w = r.w, .h = width }, color);
    d.fill(.{ .x = r.x, .y = r.y + width, .w = width, .h = r.h - 2 * width }, color);
    d.fill(.{ .x = r.x + r.w - width, .y = r.y + width, .w = width, .h = r.h - 2 * width }, color);
}

/// Draw `text` with its top-left corner at (x, y); return its width.
/// Characters the font lacks show as '?'.
pub fn text(d: *DrawList, x: f32, y: f32, bytes: []const u8, color: Color) f32 {
    const f = d.font;
    var pen = x;
    const baseline = y + f.ascent;
    var it: Font.Codepoints = .{ .bytes = bytes };
    while (it.next()) |glyph| {
        const g = f.glyph(glyph);
        if (g.w > 0) {
            const x0 = @round(pen + g.xoff);
            const y0 = baseline + g.yoff;
            d.quad(x0, y0, x0 + g.w, y0 + g.h, g.uv0, g.uv1, color);
        }
        pen += g.advance;
    }
    return pen - x;
}

/// `text` right-aligned so that it ends at `right`.
pub fn textRight(d: *DrawList, right: f32, y: f32, bytes: []const u8, color: Color) void {
    _ = d.text(right - d.font.measure(bytes), y, bytes, color);
}

test "DrawList: quads land in the current clip command" {
    const font = try Font.testFont();
    defer std.testing.allocator.destroy(font);
    var vertices: [64]Vertex = undefined;
    var indices: [96]u32 = undefined;
    var commands: [4]Command = undefined;
    var d: DrawList = .init(&vertices, &indices, &commands, font);
    d.reset(.{ .w = 100, .h = 100 });
    d.fill(.{ .w = 10, .h = 10 }, .hex(0xffffff, 1));
    d.setClip(.{ .w = 50, .h = 50 });
    _ = d.text(0, 0, "ab", .hex(0xffffff, 1));
    try std.testing.expectEqual(2, d.command_count);
    try std.testing.expectEqual(6, d.commands[0].count);
    try std.testing.expectEqual(12, d.commands[1].count);
}
