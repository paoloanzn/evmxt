//! The UI's one font, DejaVu Sans, baked once into an atlas of glyphs with
//! stb_truetype. Sizes are in logical pixels; the atlas is baked at the
//! display's scale so that text stays sharp on dense screens. It holds
//! printable ASCII; other characters show as '?'.

const std = @import("std");
const c = @import("c");

const Scratch = @import("../Scratch.zig");

const Font = @This();

glyphs: [last - first + 1]Glyph,
/// Above and below the baseline, and from one line to the next.
ascent: f32,
descent: f32,
line_height: f32,
/// The atlas texture coordinates of a white pixel, for filled shapes.
white: [2]f32,
atlas: Atlas,

pub const first = 32;
pub const last = 126;

/// White pixels whose alpha is the glyph coverage, RGBA8.
pub const Atlas = struct {
    pixels: [width * height * 4]u8,

    pub const width = 512;
    pub const height = 512;
};

pub const Glyph = struct {
    /// From the pen to the bitmap's top-left corner, from the baseline.
    xoff: f32 = 0,
    yoff: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    uv0: [2]f32 = .{ 0, 0 },
    uv1: [2]f32 = .{ 0, 0 },
    advance: f32 = 0,
};

const ttf = @embedFile("font.ttf");

/// Bake the font at `size` logical pixels for a display of `scale`
/// physical pixels per logical one. stb_truetype's working memory comes
/// from `s`.
pub fn init(f: *Font, s: Scratch, size: f32, scale: f32) void {
    var info: c.stbtt_fontinfo = undefined;
    if (c.stbtt_InitFont(&info, ttf, 0) == 0) unreachable; // the embedded font is valid
    var scratch = s;
    info.userdata = @ptrCast(&scratch);
    const px = c.stbtt_ScaleForPixelHeight(&info, size * scale);
    var ascent: c_int = 0;
    var descent: c_int = 0;
    var gap: c_int = 0;
    c.stbtt_GetFontVMetrics(&info, &ascent, &descent, &gap);
    f.ascent = @round(@as(f32, @floatFromInt(ascent)) * px / scale);
    f.descent = @round(@as(f32, @floatFromInt(-descent)) * px / scale);
    f.line_height = @round(@as(f32, @floatFromInt(ascent - descent + gap)) * px / scale);

    // Coverage goes into a one-byte-per-pixel image first, kept in the
    // atlas's own memory, then widens to RGBA from the end backwards.
    const alpha = f.atlas.pixels[0 .. Atlas.width * Atlas.height];
    @memset(alpha, 0);
    var x: c_int = 1;
    var y: c_int = 1;
    var row: c_int = 0;
    for (&f.glyphs, first..) |*g, code| {
        const index = c.stbtt_FindGlyphIndex(&info, @intCast(code));
        var advance: c_int = 0;
        var bearing: c_int = 0;
        c.stbtt_GetGlyphHMetrics(&info, index, &advance, &bearing);
        var x0: c_int = 0;
        var y0: c_int = 0;
        var x1: c_int = 0;
        var y1: c_int = 0;
        c.stbtt_GetGlyphBitmapBox(&info, index, px, px, &x0, &y0, &x1, &y1);
        const w = x1 - x0;
        const h = y1 - y0;
        g.* = .{ .advance = @as(f32, @floatFromInt(advance)) * px / scale };
        if (w <= 0 or h <= 0) continue;
        if (x + w + 1 >= Atlas.width) {
            x = 1;
            y += row + 1;
            row = 0;
        }
        if (y + h + 1 >= Atlas.height) continue; // does not fit: drawn as nothing
        scratch.bump.reset();
        const at: usize = @intCast(y * Atlas.width + x);
        c.stbtt_MakeGlyphBitmap(&info, alpha[at..].ptr, w, h, Atlas.width, px, px, index);
        g.xoff = @as(f32, @floatFromInt(x0)) / scale;
        g.yoff = @as(f32, @floatFromInt(y0)) / scale;
        g.w = @as(f32, @floatFromInt(w)) / scale;
        g.h = @as(f32, @floatFromInt(h)) / scale;
        g.uv0 = .{ uv(x, Atlas.width), uv(y, Atlas.height) };
        g.uv1 = .{ uv(x + w, Atlas.width), uv(y + h, Atlas.height) };
        x += w + 1;
        row = @max(row, h);
    }
    // The bottom-right pixel stays white for filled shapes.
    alpha[alpha.len - 1] = 255;
    f.white = .{ (@as(f32, Atlas.width) - 0.5) / Atlas.width, (@as(f32, Atlas.height) - 0.5) / Atlas.height };
    var i: usize = alpha.len;
    while (i > 0) {
        i -= 1;
        const a = f.atlas.pixels[i];
        f.atlas.pixels[i * 4 ..][0..4].* = .{ 255, 255, 255, a };
    }
}

fn uv(at: c_int, size: c_int) f32 {
    return @as(f32, @floatFromInt(at)) / @as(f32, @floatFromInt(size));
}

/// The glyph for a codepoint, '?' when the font lacks it.
pub fn glyph(f: *const Font, codepoint: u21) *const Glyph {
    const code = if (codepoint >= first and codepoint <= last) codepoint else '?';
    return &f.glyphs[code - first];
}

pub fn measure(f: *const Font, bytes: []const u8) f32 {
    var width: f32 = 0;
    var it: Codepoints = .{ .bytes = bytes };
    while (it.next()) |code| width += f.glyph(code).advance;
    return width;
}

/// The codepoints of UTF-8 text; a byte that starts no valid sequence
/// counts as one unknown codepoint.
pub const Codepoints = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn next(it: *Codepoints) ?u21 {
        if (it.at >= it.bytes.len) return null;
        if (it.bytes[it.at] < 0x80) {
            it.at += 1;
            return it.bytes[it.at - 1];
        }
        const len = std.unicode.utf8ByteSequenceLength(it.bytes[it.at]) catch {
            it.at += 1;
            return 0xfffd;
        };
        if (it.at + len > it.bytes.len) {
            it.at = it.bytes.len;
            return 0xfffd;
        }
        const code = std.unicode.utf8Decode(it.bytes[it.at..][0..len]) catch 0xfffd;
        it.at += len;
        return code;
    }
};

/// stb_truetype's allocator (see build.zig): bump allocation from the
/// Scratch that `init` put in the font's userdata. Freeing does nothing;
/// `init` resets the scratch after each glyph.
export fn stx_font_alloc(size: usize, userdata: ?*anyopaque) ?*anyopaque {
    const s: *Scratch = @ptrCast(@alignCast(userdata orelse return null));
    const bytes = s.alloc(u8, size + 16) catch return null;
    return std.mem.alignPointer(bytes.ptr, 16);
}

/// A font baked at 15 pixels, for tests.
pub fn testFont() !*Font {
    const f = try std.testing.allocator.create(Font);
    var buffer: [256 * 1024]u8 align(16) = undefined;
    var owner: std.heap.FixedBufferAllocator = .init(&buffer);
    f.init(.init(&owner), 15, 1);
    return f;
}

test "Font: bakes printable ASCII and measures text" {
    const f = try testFont();
    defer std.testing.allocator.destroy(f);
    try std.testing.expect(f.line_height > 10);
    try std.testing.expect(f.glyph('A').w > 0);
    try std.testing.expectEqual(f.glyph(' ').w, 0);
    try std.testing.expect(f.measure("WW") > f.measure("ii"));
    // Digits are all as wide, so prices do not jump around.
    try std.testing.expectEqual(f.measure("0"), f.measure("8"));
    try std.testing.expectEqual(f.glyph('?'), f.glyph(0x4e2d));
}
