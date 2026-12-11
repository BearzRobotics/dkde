// SPDX-License-Identifier: GPL-2.0-or-later
//! Book text in scripts cairo's own text calls cannot set (Hebrew, Arabic and
//! so on): Fontconfig finds a font that has the letters and HarfBuzz shapes
//! them. The ebook layout (pdfrender-zig) does the order of the words; this
//! does what is inside one.
//!
//! Not Pango: it starts a thread for fonts, and the helper that draws pages may
//! not have a second thread (it would not be inside the sandbox).

const std = @import("std");
const cairo = @import("cairo1");
const er = @import("ebookrender");

pub const shaper: er.Shaper = .{ .measure = measure, .show = show };

const FcPattern = opaque {};
const FcCharSet = opaque {};
extern fn FcPatternCreate() ?*FcPattern;
extern fn FcPatternDestroy(p: *FcPattern) void;
extern fn FcPatternAddString(p: *FcPattern, object: [*:0]const u8, s: [*:0]const u8) c_int;
extern fn FcPatternAddInteger(p: *FcPattern, object: [*:0]const u8, i: c_int) c_int;
extern fn FcPatternAddCharSet(p: *FcPattern, object: [*:0]const u8, c: *const FcCharSet) c_int;
extern fn FcPatternGetString(p: *const FcPattern, object: [*:0]const u8, n: c_int, s: *[*:0]const u8) c_int;
extern fn FcPatternGetInteger(p: *const FcPattern, object: [*:0]const u8, n: c_int, i: *c_int) c_int;
extern fn FcCharSetCreate() ?*FcCharSet;
extern fn FcCharSetDestroy(c: *FcCharSet) void;
extern fn FcCharSetAddChar(c: *FcCharSet, ucs4: u32) c_int;
extern fn FcConfigSubstitute(config: ?*anyopaque, p: *FcPattern, kind: c_int) c_int;
extern fn FcDefaultSubstitute(p: *FcPattern) void;
extern fn FcFontMatch(config: ?*anyopaque, p: *FcPattern, result: *c_int) ?*FcPattern;

const Blob = opaque {};
const Face = opaque {};
const Font = opaque {};
const Buffer = opaque {};
const GlyphInfo = extern struct { codepoint: u32, mask: u32, cluster: u32, var1: u32, var2: u32 };
const GlyphPosition = extern struct { x_advance: i32, y_advance: i32, x_offset: i32, y_offset: i32, variable: u32 };
extern fn hb_blob_create_from_file(path: [*:0]const u8) *Blob;
extern fn hb_blob_destroy(blob: *Blob) void;
extern fn hb_face_create(blob: *Blob, index: c_uint) *Face;
extern fn hb_face_destroy(face: *Face) void;
extern fn hb_face_get_upem(face: *Face) c_uint;
extern fn hb_font_create(face: *Face) *Font;
extern fn hb_buffer_create() *Buffer;
extern fn hb_buffer_destroy(b: *Buffer) void;
extern fn hb_buffer_add_utf8(b: *Buffer, text: [*]const u8, len: c_int, offset: c_uint, item: c_int) void;
extern fn hb_buffer_guess_segment_properties(b: *Buffer) void;
extern fn hb_buffer_get_glyph_infos(b: *Buffer, len: *c_uint) ?[*]const GlyphInfo;
extern fn hb_buffer_get_glyph_positions(b: *Buffer, len: *c_uint) ?[*]const GlyphPosition;
extern fn hb_shape(font: *Font, buffer: *Buffer, features: ?*const anyopaque, num: c_uint) void;

const CairoFace = opaque {};
const Glyph = extern struct { index: c_ulong, x: f64, y: f64 };
extern fn cairo_ft_font_face_create_for_pattern(pattern: *FcPattern) *CairoFace;
extern fn cairo_set_font_face(cr: *cairo.Context, face: *CairoFace) void;
extern fn cairo_set_font_size(cr: *cairo.Context, size: f64) void;
extern fn cairo_show_glyphs(cr: *cairo.Context, glyphs: [*]const Glyph, n: c_int) void;

/// A font found once, for a style and the block of Unicode it was wanted for.
const Found = struct { key: u32, drawn: *CairoFace, shaping: *Font, upem: f64 };

var found: [64]Found = undefined;
var found_count: usize = 0;

/// The font for text beginning with `first` in this style; null if the system
/// has none that can be read.
fn fontFor(face: er.Face, first: u21) ?Found {
    const style: u32 = @as(u32, @intFromBool(face.mono)) | @as(u32, @intFromBool(face.sans)) << 1 |
        @as(u32, @intFromBool(face.bold)) << 2 | @as(u32, @intFromBool(face.italic)) << 3;
    const key = (@as(u32, first) >> 7) << 4 | style;
    for (found[0..found_count]) |f| if (f.key == key) return f;

    const wanted = FcPatternCreate() orelse return null;
    defer FcPatternDestroy(wanted);
    const chars = FcCharSetCreate() orelse return null;
    defer FcCharSetDestroy(chars);
    _ = FcCharSetAddChar(chars, first);
    _ = FcPatternAddString(wanted, "family", if (face.mono) "monospace" else if (face.sans) "sans-serif" else "serif");
    _ = FcPatternAddCharSet(wanted, "charset", chars);
    _ = FcPatternAddInteger(wanted, "weight", if (face.bold) 200 else 80);
    _ = FcPatternAddInteger(wanted, "slant", if (face.italic) 100 else 0);
    _ = FcConfigSubstitute(null, wanted, 0);
    FcDefaultSubstitute(wanted);
    var result: c_int = 0;
    // Kept for as long as the program: cairo and HarfBuzz refer to it.
    const match = FcFontMatch(null, wanted, &result) orelse return null;
    var path: [*:0]const u8 = undefined;
    var index: c_int = 0;
    if (FcPatternGetString(match, "file", 0, &path) != 0) {
        FcPatternDestroy(match);
        return null;
    }
    _ = FcPatternGetInteger(match, "index", 0, &index);
    const blob = hb_blob_create_from_file(path);
    defer hb_blob_destroy(blob);
    const hb_face = hb_face_create(blob, @intCast(@max(index, 0)));
    defer hb_face_destroy(hb_face);
    const upem = hb_face_get_upem(hb_face);
    const f: Found = .{ .key = key, .drawn = cairo_ft_font_face_create_for_pattern(match), .shaping = hb_font_create(hb_face), .upem = @floatFromInt(@max(upem, 1)) };
    // A book that wants more styles and scripts than this starts again.
    if (found_count == found.len) found_count = 0;
    found[found_count] = f;
    found_count += 1;
    return f;
}

/// The first character that is not ASCII punctuation or a space: what the font
/// is chosen by.
fn leading(text: []const u8) u21 {
    var it = (std.unicode.Utf8View.init(text) catch return ' ').iterator();
    while (it.nextCodepoint()) |cp| if (cp > 0x7f) return cp;
    return ' ';
}

/// Shapes `text` and gives each glyph and its place to `glyphs`, as many as fit;
/// the width of all of it.
fn shape(font: Found, size: f64, text: []const u8, glyphs: []Glyph, count: *usize) f64 {
    count.* = 0;
    const buffer = hb_buffer_create();
    defer hb_buffer_destroy(buffer);
    hb_buffer_add_utf8(buffer, text.ptr, @intCast(text.len), 0, @intCast(text.len));
    hb_buffer_guess_segment_properties(buffer);
    hb_shape(font.shaping, buffer, null, 0);
    var n: c_uint = 0;
    var m: c_uint = 0;
    const infos = hb_buffer_get_glyph_infos(buffer, &n) orelse return 0;
    const places = hb_buffer_get_glyph_positions(buffer, &m) orelse return 0;
    const k = size / font.upem;
    var x: f64 = 0;
    for (0..@min(n, m)) |i| {
        if (i < glyphs.len) {
            glyphs[i] = .{ .index = infos[i].codepoint, .x = x + @as(f64, @floatFromInt(places[i].x_offset)) * k, .y = -@as(f64, @floatFromInt(places[i].y_offset)) * k };
            count.* = i + 1;
        }
        x += @as(f64, @floatFromInt(places[i].x_advance)) * k;
    }
    return x;
}

fn measure(_: ?*anyopaque, _: *cairo.Context, face: er.Face, text: [*:0]const u8) f64 {
    const bytes = std.mem.span(text);
    const font = fontFor(face, leading(bytes)) orelse return face.size / 2 * @as(f64, @floatFromInt(bytes.len / 2));
    var count: usize = 0;
    return shape(font, face.size, bytes, &.{}, &count);
}

fn show(_: ?*anyopaque, cr: *cairo.Context, face: er.Face, text: [*:0]const u8) void {
    const bytes = std.mem.span(text);
    const font = fontFor(face, leading(bytes)) orelse return;
    // A word is at most a few hundred bytes.
    var glyphs: [512]Glyph = undefined;
    var count: usize = 0;
    _ = shape(font, face.size, bytes, &glyphs, &count);
    cairo_set_font_face(cr, font.drawn);
    cairo_set_font_size(cr, face.size);
    cairo_show_glyphs(cr, &glyphs, @intCast(count));
}

/// Loads Fontconfig and a font while files can still be opened.
pub fn warmUp() void {
    for ([_]u21{ 0x5d0, 0x627 }) |c| _ = fontFor(.{ .mono = false, .sans = false, .bold = false, .italic = false, .size = 12 }, c);
}

test "Hebrew has a width, in a font that has it or not at all" {
    var count: usize = 0;
    const face: er.Face = .{ .mono = false, .sans = false, .bold = false, .italic = false, .size = 20 };
    const font = fontFor(face, 0x5e9) orelse return error.SkipZigTest;
    var glyphs: [8]Glyph = undefined;
    const width = shape(font, face.size, "\u{5e9}\u{5dc}", &glyphs, &count);
    try std.testing.expect(width > 0);
    try std.testing.expectEqual(2, count);
}
