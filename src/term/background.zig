// SPDX-License-Identifier: GPL-2.0-or-later
//! A picture behind the text of a terminal (`background-image` in term.toml): read once, fitted to the pane's size
//! when the size changes, and painted under the text with the profile's `background-image-opacity`.

const std = @import("std");
const cairo = @import("cairo1");
const gdkpixbuf = @import("gdkpixbuf2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const common = @import("common");

const log = std.log.scoped(.term_background);

/// The largest file read, and the longest side a picture is decoded to.
const picture_max = 64 << 20;
const picture_side = 3840;

pub const Picture = struct { rgba: []u8, width: usize, height: usize };

pub const Fit = enum { cover, contain, stretch, center, tile };

pub fn parseFit(text: []const u8) Fit {
    return std.meta.stringToEnum(Fit, text) orelse .cover;
}

/// Where a picture of `sw` by `sh` goes in a pane of `w` by `h`: its scale and the offset of its corner.
pub const Placement = struct { sx: f64, sy: f64, ox: f64, oy: f64 };

pub fn placement(fit: Fit, sw: f64, sh: f64, w: f64, h: f64) Placement {
    const s: f64 = switch (fit) {
        .cover => @max(w / sw, h / sh),
        .contain => @min(w / sw, h / sh),
        .center, .tile => 1,
        .stretch => 0,
    };
    if (fit == .stretch) return .{ .sx = w / sw, .sy = h / sh, .ox = 0, .oy = 0 };
    if (fit == .tile) return .{ .sx = 1, .sy = 1, .ox = 0, .oy = 0 };
    return .{ .sx = s, .sy = s, .ox = (w - sw * s) / 2, .oy = (h - sh * s) / 2 };
}

/// The picture last read, shared by every pane of the process: each pane used to decode its own copy (tens of
/// megabytes each) on its first draw. A pane holds a reference of its own; the entry is replaced when another
/// path or a changed file is asked for. Everything runs on the GTK thread.
const Shared = struct {
    path: []u8,
    stamp: ?common.fsio.Stamp,
    /// Null when the file could not be used (that too is remembered, so each pane does not try again).
    surface: ?*cairo.Surface,
    w: f64,
    h: f64,
};
var shared: ?Shared = null;

fn sharedFor(path: []const u8) ?*const Shared {
    const s = &(shared orelse return null);
    if (!std.mem.eql(u8, s.path, path)) return null;
    const now = common.fsio.stamp(path);
    if ((now == null) != (s.stamp == null)) return null;
    if (now) |n| if (!n.eql(s.stamp.?)) return null;
    return s;
}

fn share(path: []const u8, surface: ?*cairo.Surface, w: f64, h: f64) void {
    const gpa = std.heap.c_allocator;
    const kept = gpa.dupe(u8, path) catch return;
    if (shared) |old| {
        if (old.surface) |sf| sf.destroy();
        gpa.free(old.path);
    }
    shared = .{ .path = kept, .stamp = common.fsio.stamp(path), .surface = if (surface) |sf| sf.reference() else null, .w = w, .h = h };
}

pub const Backdrop = struct {
    /// The picture as read (premultiplied, as cairo wants), and the path it came from.
    source: ?*cairo.Surface = null,
    source_w: f64 = 0,
    source_h: f64 = 0,
    path: []u8 = &.{},
    tried: bool = false,
    /// The picture fitted to the pane.
    fitted: ?*cairo.Surface = null,
    fitted_w: c_int = 0,
    fitted_h: c_int = 0,
    fitted_fit: Fit = .cover,

    pub fn deinit(self: *Backdrop, allocator: std.mem.Allocator) void {
        if (self.fitted) |s| s.destroy();
        if (self.source) |s| s.destroy();
        allocator.free(self.path);
        self.* = .{};
    }

    /// The picture of `path` fitted to `w` by `h`, or null (none named, unreadable: said once in the log).
    pub fn get(self: *Backdrop, allocator: std.mem.Allocator, path: []const u8, fit: Fit, w: c_int, h: c_int) ?*cairo.Surface {
        if (path.len == 0 or w <= 0 or h <= 0) return null;
        if (!std.mem.eql(u8, self.path, path)) {
            const kept = allocator.dupe(u8, path) catch return null;
            self.deinit(allocator);
            self.path = kept;
        }
        if (self.source == null) {
            if (self.tried) return null;
            self.tried = true;
            if (sharedFor(path)) |s| {
                const sf = s.surface orelse return null;
                self.source = sf.reference();
                self.source_w = s.w;
                self.source_h = s.h;
            } else {
                const picture = readPicture(allocator, path) catch |err| {
                    log.warn("background-image {s}: not used ({s})", .{ path, @errorName(err) });
                    share(path, null, 0, 0);
                    return null;
                };
                defer allocator.free(picture.rgba);
                const made = surfaceOf(picture) orelse {
                    share(path, null, 0, 0);
                    return null;
                };
                self.source = made;
                self.source_w = @floatFromInt(picture.width);
                self.source_h = @floatFromInt(picture.height);
                share(path, made, self.source_w, self.source_h);
            }
        }
        if (self.fitted != null and self.fitted_w == w and self.fitted_h == h and self.fitted_fit == fit) return self.fitted;
        if (self.fitted) |s| s.destroy();
        self.fitted = fitTo(self.source.?, self.source_w, self.source_h, fit, w, h);
        self.fitted_w = w;
        self.fitted_h = h;
        self.fitted_fit = fit;
        return self.fitted;
    }
};

/// The picture of the file `named` (`~/` is the home folder) as straight RGBA. A setting may name anything, so a pipe or
/// a device is refused rather than waited on, and a picture claiming to be huge is decoded smaller.
fn readPicture(allocator: std.mem.Allocator, named: []const u8) !Picture {
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path = named;
    if (std.mem.startsWith(u8, path, "~/")) {
        const home = std.mem.span(std.c.getenv("HOME") orelse return error.FileNotFound);
        path = try std.fmt.bufPrint(&home_buf, "{s}/{s}", .{ home, path[2..] });
    }
    const stat = std.Io.Dir.cwd().statFile(common.fsio.io(), path, .{}) catch return error.FileNotFound;
    if (stat.kind != .file) return error.NotAFile;
    const bytes = try common.fsio.readFile(allocator, path, picture_max) orelse return error.FileNotFound;
    defer allocator.free(bytes);

    const loader = gdkpixbuf.PixbufLoader.new();
    defer loader.as(gobject.Object).unref();
    _ = gdkpixbuf.PixbufLoader.signals.size_prepared.connect(loader, ?*anyopaque, &onPictureSize, null, .{});
    var failed: ?*glib.Error = null;
    const written = loader.write(bytes.ptr, bytes.len, &failed) != 0;
    if (failed) |e| e.free();
    failed = null;
    const closed = loader.close(&failed) != 0;
    if (failed) |e| e.free();
    if (!written or !closed) return error.NotAPicture;
    const pix = loader.getPixbuf() orelse return error.NotAPicture;

    const width: usize = @intCast(pix.getWidth());
    const height: usize = @intCast(pix.getHeight());
    const channels: usize = @intCast(pix.getNChannels());
    const stride: usize = @intCast(pix.getRowstride());
    if (width == 0 or height == 0 or channels < 3 or pix.getBitsPerSample() != 8) return error.NotAPicture;
    const from_pixels: [*]const u8 = @ptrCast(pix.readPixels());
    const rgba = try allocator.alloc(u8, width * height * 4);
    for (0..height) |y| for (0..width) |x| {
        const in = from_pixels + y * stride + x * channels;
        const out = rgba[(y * width + x) * 4 ..][0..4];
        out[0] = in[0];
        out[1] = in[1];
        out[2] = in[2];
        out[3] = if (channels == 4) in[3] else 255;
    };
    return .{ .rgba = rgba, .width = width, .height = height };
}

fn onPictureSize(loader: *gdkpixbuf.PixbufLoader, width: c_int, height: c_int, _: ?*anyopaque) callconv(.c) void {
    const longest = @max(width, height);
    if (longest <= picture_side) return;
    // In i64: a header may claim a side of two billion, and the product with 3840 would overflow a c_int.
    const w: i64 = width;
    const h: i64 = height;
    const l: i64 = longest;
    loader.setSize(@intCast(@max(1, @divTrunc(w * picture_side, l))), @intCast(@max(1, @divTrunc(h * picture_side, l))));
}

/// A cairo surface of straight RGBA pixels.
fn surfaceOf(picture: Picture) ?*cairo.Surface {
    if (picture.width == 0 or picture.height == 0 or picture.width > 16384 or picture.height > 16384) return null;
    const surface = cairo.Surface.imageCreate(.argb32, @intCast(picture.width), @intCast(picture.height));
    surface.flush();
    const stride: usize = @intCast(surface.imageGetStride());
    const data = surface.imageGetData() orelse {
        surface.destroy();
        return null;
    };
    for (0..picture.height) |y| {
        const row: [*]u32 = @ptrCast(@alignCast(data + y * stride));
        for (0..picture.width) |x| {
            const s = picture.rgba[(y * picture.width + x) * 4 ..][0..4];
            const a: u32 = s[3];
            const r: u32 = @as(u32, s[0]) * a / 255;
            const g: u32 = @as(u32, s[1]) * a / 255;
            const b: u32 = @as(u32, s[2]) * a / 255;
            row[x] = (a << 24) | (r << 16) | (g << 8) | b;
        }
    }
    surface.markDirty();
    return surface;
}

fn fitTo(source: *cairo.Surface, sw: f64, sh: f64, fit: Fit, w: c_int, h: c_int) ?*cairo.Surface {
    const out = cairo.Surface.imageCreate(.argb32, w, h);
    const cr = cairo.Context.create(out);
    defer cr.destroy();
    const p = placement(fit, sw, sh, @floatFromInt(w), @floatFromInt(h));
    cr.translate(p.ox, p.oy);
    cr.scale(p.sx, p.sy);
    cr.setSourceSurface(source, 0, 0);
    if (fit == .tile) {
        cr.getSource().setExtend(.repeat);
    } else {
        // Scaling blends the picture's edge pixels with what is outside it; padding them keeps the edges solid,
        // and the clip keeps the padding off the bars around a picture that does not fill the pane.
        cr.getSource().setExtend(.pad);
        cr.rectangle(0, 0, sw, sh);
        cr.clip();
    }
    cr.paint();
    return out;
}

test "a picture is fitted to the pane" {
    // Wider than the pane, cover: scaled up to fill the height, the sides cut off evenly.
    const cover = placement(.cover, 200, 100, 100, 100);
    try std.testing.expectEqual(@as(f64, 1), cover.sx);
    try std.testing.expectEqual(@as(f64, -50), cover.ox);
    // Contain: the whole picture, bars above and below.
    const contain = placement(.contain, 200, 100, 100, 100);
    try std.testing.expectEqual(@as(f64, 0.5), contain.sx);
    try std.testing.expectEqual(@as(f64, 25), contain.oy);
    // Stretch changes the shape; centre and tile keep the size.
    const stretch = placement(.stretch, 200, 100, 100, 100);
    try std.testing.expectEqual(@as(f64, 0.5), stretch.sx);
    try std.testing.expectEqual(@as(f64, 1), stretch.sy);
    try std.testing.expectEqual(@as(f64, 1), placement(.center, 10, 10, 100, 100).sx);
    try std.testing.expectEqual(@as(f64, 45), placement(.center, 10, 10, 100, 100).ox);
    try std.testing.expectEqual(@as(f64, 0), placement(.tile, 10, 10, 100, 100).ox);
}

test "the fit is read from its name, and an unknown one is cover" {
    try std.testing.expectEqual(Fit.tile, parseFit("tile"));
    try std.testing.expectEqual(Fit.stretch, parseFit("stretch"));
    try std.testing.expectEqual(Fit.cover, parseFit("fill"));
    try std.testing.expectEqual(Fit.cover, parseFit(""));
}

test "a picture file is read, fitted and read again at another size" {
    const gpa = std.testing.allocator;
    // Two pixels side by side: red, then blue.
    const png = [_]u8{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x7b, 0x40, 0xe8, 0xdd, 0x00, 0x00, 0x00, 0x0f, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xc0, 0xc0, 0xf0, 0x1f, 0x00, 0x07, 0x00, 0x01, 0xff, 0x7e, 0x08, 0xb1, 0xd0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82 };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(common.fsio.io(), .{ .sub_path = "two.png", .data = &png });
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/two.png", .{tmp.sub_path});
    defer gpa.free(path);

    var b: Backdrop = .{};
    defer b.deinit(gpa);
    // Stretched to 4 by 2: the left half is red and the right half is blue (the pixels are premultiplied BGRA).
    const surface = b.get(gpa, path, .stretch, 4, 2) orelse return error.TestUnexpectedResult;
    surface.flush();
    const data = surface.imageGetData().?;
    const stride: usize = @intCast(surface.imageGetStride());
    const first: u32 = @as(*const u32, @ptrCast(@alignCast(data))).*;
    const last: u32 = @as(*const u32, @ptrCast(@alignCast(data + stride - 4))).*;
    try std.testing.expectEqual(@as(u32, 0xffff0000), first);
    try std.testing.expectEqual(@as(u32, 0xff0000ff), last);
    // The same size and fit give the same surface; another size gives a new one.
    try std.testing.expect(b.get(gpa, path, .stretch, 4, 2).? == surface);
    const other = b.get(gpa, path, .stretch, 6, 3).?;
    try std.testing.expectEqual(@as(c_int, 6), other.imageGetWidth());
    // A second pane asking for the same picture shares the decoded copy.
    var second: Backdrop = .{};
    defer second.deinit(gpa);
    _ = second.get(gpa, path, .stretch, 4, 2).?;
    try std.testing.expect(second.source.? == b.source.?);
    // A file that is not there, or is not a picture, gives none (and is not asked again for).
    var missing: Backdrop = .{};
    defer missing.deinit(gpa);
    try std.testing.expect(missing.get(gpa, "/nonexistent/none.png", .cover, 10, 10) == null);
    try std.testing.expect(missing.get(gpa, "", .cover, 10, 10) == null);
}
