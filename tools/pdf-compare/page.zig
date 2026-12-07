// SPDX-License-Identifier: GPL-2.0-or-later
//! Draws one page of a PDF to a .ppm and says how long it took. Built once
//! with cairo and once with canvas.zig (`zig build pdfcompare`), so that the
//! two can be compared; see compare.py.
//!
//! page FILE.pdf PAGE(from 1) SCALE OUT.ppm

const std = @import("std");
const builtin = @import("builtin");
const render = @import("pdfrender");
const cairo = @import("canvas");

extern fn clock() c_long;
const clocks_per_ms = if (builtin.os.tag == .windows) 1000 / 1000 else 1000;

/// Text with no embedded font, for the canvas.zig builds (cairo finds its own).
fn loadFont(family: cairo.FontFamily, bold: bool, italic: bool) ?[]const u8 {
    const style: usize = @as(usize, @intFromBool(bold)) + 2 * @as(usize, @intFromBool(italic));
    const names: [3][4][:0]const u8 = if (builtin.os.tag == .windows) .{
        .{ "arial", "arialbd", "ariali", "arialbi" },
        .{ "times", "timesbd", "timesi", "timesbi" },
        .{ "cour", "courbd", "couri", "courbi" },
    } else .{
        .{ "LiberationSans-Regular", "LiberationSans-Bold", "LiberationSans-Italic", "LiberationSans-BoldItalic" },
        .{ "LiberationSerif-Regular", "LiberationSerif-Bold", "LiberationSerif-Italic", "LiberationSerif-BoldItalic" },
        .{ "LiberationMono-Regular", "LiberationMono-Bold", "LiberationMono-Italic", "LiberationMono-BoldItalic" },
    };
    const folder = if (builtin.os.tag == .windows) "C:\\Windows\\Fonts\\" else "/usr/share/fonts/truetype/liberation/";
    var path: [256]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&path, "{s}{s}.ttf", .{ folder, names[@intFromEnum(family)][style] }, 0) catch return null;
    // Read each time and never freed: this program draws one page and ends.
    const f = std.c.fopen(z.ptr, "rb") orelse return null;
    defer _ = std.c.fclose(f);
    var list: std.ArrayList(u8) = .empty;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const n = std.c.fread(&chunk, 1, chunk.len, f);
        if (n == 0) break;
        list.appendSlice(std.heap.smp_allocator, chunk[0..n]) catch return null;
    }
    return list.items;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 5) return error.Usage;
    if (@hasDecl(cairo, "font_loader")) cairo.font_loader = &loadFont;
    const index = try std.fmt.parseInt(usize, args[2], 10) - 1;
    const scale = try std.fmt.parseFloat(f64, args[3]);

    const doc = try render.Document.open(gpa, args[1]);
    defer doc.close();
    const size = render.pageSize(doc, index) orelse return error.NoSuchPage;
    const w: usize = @intFromFloat(@ceil(size.w * scale));
    const h: usize = @intFromFloat(@ceil(size.h * scale));
    const surface = cairo.Surface.imageCreate(.argb32, @intCast(w), @intCast(h));
    defer surface.destroy();
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    cr.setSourceRgb(1, 1, 1);
    cr.paint();
    var diag = render.Diag.init(gpa);
    defer diag.deinit();

    const start = clock();
    try render.renderPage(gpa, doc, index, cr, scale, &diag);
    surface.flush();
    const ms = @divTrunc(clock() - start, clocks_per_ms);

    const data = surface.imageGetData() orelse return error.OutOfMemory;
    const stride: usize = @intCast(surface.imageGetStride());
    const out = std.c.fopen(args[4], "wb") orelse return error.CannotWrite;
    defer _ = std.c.fclose(out);
    var line: [64]u8 = undefined;
    const head = try std.fmt.bufPrint(&line, "P6\n{d} {d}\n255\n", .{ w, h });
    _ = std.c.fwrite(head.ptr, 1, head.len, out);
    const row = try gpa.alloc(u8, w * 3);
    defer gpa.free(row);
    for (0..h) |y| {
        for (0..w) |x| {
            const p = data[y * stride + x * 4 ..][0..4];
            row[x * 3] = p[2];
            row[x * 3 + 1] = p[1];
            row[x * 3 + 2] = p[0];
        }
        _ = std.c.fwrite(row.ptr, 1, row.len, out);
    }
    std.debug.print("{d} ms\n", .{ms});
}
