// SPDX-License-Identifier: GPL-2.0-or-later
//! dkconsole mode: a pane drawn with dkconsole's renderer, fonts and colours,
//! as dkconsole's own settings give them.

const std = @import("std");
const vt = @import("ghostty-vt");
const termcore = @import("termcore");
const common = @import("common");
const ui = @import("dkconsole-ui");
const look = @import("look.zig");

const log = std.log.scoped(.dkconsole_mode);

const settings_max = 64 * 1024;
const font_max = 32 << 20;
const max_fallbacks = 8;
/// The size of a built-in font when `font-size` is 0. (On a virtual terminal
/// dkconsole picks it from the display's size.)
const default_height = 16;
/// A font file with cells taller than this is not used.
const max_cell = 256;

const Console = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    faces: std.ArrayList(*ui.ttf.Face) = .empty,
    fonts: std.ArrayList(*const ui.psf.Font) = .empty,
    renderer: ui.render.Renderer = undefined,

    fn destroy(context: *anyopaque) void {
        const self: *Console = @ptrCast(@alignCast(context));
        const allocator = self.allocator;
        // Faces keep a glyph cache of their own; the rest is in the arena.
        for (self.faces.items) |face| face.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn drawRow(context: *anyopaque, out: look.Pixels, origin: u32, state: *const vt.RenderState, y: usize, cursor: ?look.Cursor) void {
        const self: *Console = @ptrCast(@alignCast(context));
        const canvas: ui.canvas.Canvas = .{ .pitch = out.pitch, .width = out.width, .height = out.height, .pixels = out.bytes };
        self.renderer.drawRow(&canvas, origin, origin, state, y, if (cursor) |c| .{
            .x = c.x,
            .y = c.y,
            .style = switch (c.shape) {
                .block => .block,
                .bar => .bar,
                .underline => .underline,
                .hollow => .hollow,
            },
            .color = c.color,
        } else null);
    }

    fn addPsf(self: *Console, data: []const u8) !void {
        const a = self.arena.allocator();
        const font = try a.create(ui.psf.Font);
        font.* = try ui.psf.Font.parse(a, data);
        try self.fonts.append(a, font);
    }

    fn addBuiltin(self: *Console, height: u32) !void {
        try self.addPsf(ui.psf.builtin_data[ui.psf.builtinIndexFor(height)].data);
    }

    /// A PSF (gzipped or not) or TrueType file; a TrueType face is made
    /// `cell_h` pixels tall. False, with a log line, if it cannot be used.
    fn addFile(self: *Console, path: []const u8, cell_h: u32) bool {
        self.tryFile(path, cell_h) catch |e| {
            log.warn("font {s}: {s}; using another", .{ path, @errorName(e) });
            return false;
        };
        return true;
    }

    fn tryFile(self: *Console, path: []const u8, cell_h: u32) !void {
        const a = self.arena.allocator();
        var data = try readRegular(a, path, font_max) orelse return error.FileNotFound;
        if (data.len >= 2 and data[0] == 0x1f and data[1] == 0x8b) {
            var in: std.Io.Reader = .fixed(data);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var unpack: std.compress.flate.Decompress = .init(&in, .gzip, &window);
            data = try unpack.reader.allocRemaining(a, .limited(font_max));
        }
        if (!ui.ttf.looksLikeTrueType(data)) {
            try self.addPsf(data);
            const font = self.fonts.items[self.fonts.items.len - 1];
            if (font.height > max_cell or font.width > max_cell) {
                _ = self.fonts.pop();
                return error.CellsTooLarge;
            }
            return;
        }
        const face = try a.create(ui.ttf.Face);
        // The glyph cache is emptied and refilled: not for an arena.
        face.* = try ui.ttf.Face.init(self.allocator, data, cell_h);
        errdefer face.deinit();
        try self.faces.append(a, face);
    }

    fn loadFonts(self: *Console, settings: ui.config.Settings, scale: u32, zoom: f64) !void {
        const base: u32 = if (settings.font_size == 0) default_height else settings.font_size;
        const times = settings.scale * scale;
        const face_h = pixels(base * times, zoom, 8);

        const builtin = ui.psf.builtinHeight(settings.font);
        const from_file = builtin == null and settings.font.len > 0 and self.addFile(settings.font, face_h);
        const main_face = from_file and self.faces.items.len > 0;
        // Bitmap fonts only grow in whole steps, so each press of zoom in or
        // out moves one: to the next built-in size, or to the next multiple
        // of a font from a file.
        const steps = zoomSteps(zoom);
        if (!from_file) {
            const last: i32 = ui.psf.builtin_data.len - 1;
            const at: i32 = @intCast(ui.psf.builtinIndexFor(builtin orelse base));
            try self.addPsf(ui.psf.builtin_data[@intCast(std.math.clamp(at + steps, 0, last))].data);
        }

        var names = std.mem.tokenizeAny(u8, settings.fallback_fonts, ", ");
        var taken: usize = 0;
        while (names.next()) |path| {
            if (taken == max_fallbacks) break;
            taken += 1;
            if (ui.psf.builtinHeight(path)) |tall| try self.addBuiltin(tall) else _ = self.addFile(path, face_h);
        }
        // The built-in fonts back up a font from disk.
        if (from_file) try self.addBuiltin(if (self.fonts.items.len > 0) self.fonts.items[0].height else default_height);

        const multiple: u32 = if (from_file and !main_face) @intCast(std.math.clamp(@as(i32, @intCast(times)) + steps, 1, 8)) else times;
        self.renderer = ui.render.Renderer.initMixed(self.fonts.items, self.faces.items, main_face, multiple);
        self.renderer.bold_bright = settings.bold_bright;
        // A fallback face draws into the main font's cell.
        for (self.faces.items) |face| {
            if (face.cell_h != self.renderer.cell_h) face.resize(self.renderer.cell_h);
        }
    }
};

/// How many presses of zoom in (or, below zero, out) make `zoom`: each is a
/// tenth more.
fn zoomSteps(zoom: f64) i32 {
    return @intFromFloat(@round(@log(zoom) / @log(1.1)));
}

test "zoom presses are counted back from the factor" {
    try std.testing.expectEqual(@as(i32, 0), zoomSteps(1.0));
    try std.testing.expectEqual(@as(i32, 3), zoomSteps(1.1 * 1.1 * 1.1));
    try std.testing.expectEqual(@as(i32, -2), zoomSteps(1.0 / 1.1 / 1.1));
}

fn pixels(size: u32, zoom: f64, least: u32) u32 {
    const wanted = @round(@as(f64, @floatFromInt(size)) * zoom);
    return @intFromFloat(std.math.clamp(wanted, @as(f64, @floatFromInt(least)), max_cell));
}

/// A whole regular file, or null when there is none. A setting may name
/// anything, so a pipe or a device is refused rather than waited on.
fn readRegular(allocator: std.mem.Allocator, path: []const u8, limit: usize) !?[]u8 {
    const stat = std.Io.Dir.cwd().statFile(common.fsio.io(), path, .{}) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    if (stat.kind != .file) return error.NotAFile;
    return common.fsio.readFile(allocator, path, limit);
}

fn env(name: [*:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

/// One settings file; null when it is missing or does not parse.
fn document(arena: std.mem.Allocator, path: []const u8) ?*ui.settings.Document {
    const text = readRegular(arena, path, settings_max) catch |e| {
        log.warn("{s}: {s}", .{ path, @errorName(e) });
        return null;
    } orelse return null;
    const parsed = arena.create(ui.settings.Document) catch return null;
    parsed.* = ui.settings.Document.parse(arena, text) catch |e| {
        log.warn("{s}: {s}", .{ path, @errorName(e) });
        return null;
    };
    return parsed;
}

/// The settings dkconsole itself would use: the user's over /etc's over the
/// installed defaults.
fn resolve(arena: std.mem.Allocator) ui.config.Settings {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = env("HOME") orelse "";
    const user = if (std.mem.startsWith(u8, home, "/")) std.fmt.bufPrint(&buf, "{s}/.config/dkconsole/config.toml", .{home}) catch null else null;
    const user_doc = if (user) |path| document(arena, path) else null;
    const etc_doc = document(arena, env("DKCONSOLE_CONFIG") orelse "/etc/dkconsole/config.toml");
    const data = env("DKCONSOLE_DATA_DIR") orelse "/usr/share/dkconsole";
    const defaults = std.fmt.bufPrint(&buf, "{s}/config.example.toml", .{data}) catch "";
    return ui.config.Settings.resolve(.{ .user = user_doc, .etc = etc_doc, .defaults = document(arena, defaults) }, 0);
}

pub fn open(allocator: std.mem.Allocator, scale: u32, zoom: f64) ?look.Look {
    return tryOpen(allocator, scale, zoom) catch |e| {
        log.warn("cannot start dkconsole mode ({s}); this pane runs in normal mode", .{@errorName(e)});
        return null;
    };
}

fn tryOpen(allocator: std.mem.Allocator, scale: u32, zoom: f64) !look.Look {
    const self = try allocator.create(Console);
    self.* = .{ .allocator = allocator, .arena = .init(allocator) };
    errdefer Console.destroy(self);

    const settings = resolve(self.arena.allocator());
    try self.loadFonts(settings, scale, zoom);

    var colors = termcore.schemes.scheme(settings.color_scheme);
    ui.config.applyColors(&colors, settings);
    return .{
        .context = self,
        .cell_w = self.renderer.cell_w,
        .cell_h = self.renderer.cell_h,
        .padding = @min(settings.padding, 200) * scale,
        .colors = colors,
        .cursor_color = if (ui.config.parseColor(settings.cursor_color)) |c| .{ .r = @truncate(c >> 16), .g = @truncate(c >> 8), .b = @truncate(c) } else null,
        .cursor_shape = settings.cursor,
        .scrollback_lines = settings.scrollback_lines,
        .drawRow = Console.drawRow,
        .destroy = Console.destroy,
    };
}
