// SPDX-License-Identifier: GPL-2.0-or-later
//! dkconsole mode: a pane drawn with dkconsole's renderer, fonts and colours,
//! as dkconsole's own settings give them.

const std = @import("std");
const gdkpixbuf = @import("gdkpixbuf2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const vt = @import("ghostty-vt");
const termcore = @import("termcore");
const common = @import("common");
const ui = @import("dkconsole-ui");
const look = @import("look.zig");

const log = std.log.scoped(.dkconsole_mode);

const settings_max = 64 * 1024;
const font_max = 32 << 20;
const picture_max = 64 << 20;
/// A background picture is decoded no larger than this on a side.
const picture_side = 3840;
const max_fallbacks = 8;
/// The size of a built-in font when `font-size` is 0. (On a virtual terminal
/// dkconsole picks it from the display's size.)
const default_height = 16;
/// A font file with cells taller than this is not used.
const max_cell = 256;

const Picture = struct { rgba: []u8, width: usize, height: usize };

const Console = struct {
    allocator: std.mem.Allocator,
    /// The settings files, which `settings` points into.
    arena: std.heap.ArenaAllocator,
    settings: ui.config.Settings = undefined,
    scale: u32 = 1,

    /// The fonts, made again at another zoom.
    font_arena: std.heap.ArenaAllocator,
    faces: std.ArrayList(*ui.ttf.Face) = .empty,
    fonts: std.ArrayList(*const ui.psf.Font) = .empty,
    renderer: ui.render.Renderer = undefined,

    /// Where the grid and bar are in the pane, and the pane's size.
    layout: ui.view.Layout = .{ .cols = 80, .rows = 24, .origin_x = 0, .origin_y = 0, .bar_y = null },
    width: u32 = 0,
    height: u32 = 0,

    picture: ?Picture = null,
    picture_tried: bool = false,
    backdrop: ui.view.Backdrop = .{},

    clock_shown: i64 = 0,
    help: bool = false,
    popup: ?ui.boxes.Popup = null,
    select: ui.select.Selector = .{},
    running: ui.commands.Set = .{},

    fn from(context: *anyopaque) *Console {
        return @ptrCast(@alignCast(context));
    }

    fn destroy(context: *anyopaque) void {
        const self = from(context);
        const allocator = self.allocator;
        stop(context);
        self.dropFonts();
        self.font_arena.deinit();
        self.backdrop.drop(allocator);
        if (self.picture) |p| allocator.free(p.rgba);
        self.arena.deinit();
        allocator.destroy(self);
    }

    /// As on the console, what a command started goes with the session.
    fn stop(context: *anyopaque) void {
        const self = from(context);
        self.running.end();
        // One still dying is left to GLib to collect: the pane may be gone
        // before it is.
        for (&self.running.slots) |*r| if (r.pid > 0) {
            _ = glib.childWatchAdd(r.pid, onEnded, null);
            r.pid = -1;
        };
    }

    fn dropFonts(self: *Console) void {
        // Faces keep a glyph cache of their own; the rest is in the arena.
        for (self.faces.items) |face| face.deinit();
        _ = self.font_arena.reset(.free_all);
        self.faces = .empty;
        self.fonts = .empty;
    }

    fn canvas(out: look.Pixels) ui.canvas.Canvas {
        return .{ .pitch = out.pitch, .width = out.width, .height = out.height, .pixels = out.bytes };
    }

    fn frame(self: *const Console, state: *const vt.RenderState) ui.view.Frame {
        return .{ .renderer = &self.renderer, .settings = &self.settings, .colors = &state.colors, .layout = self.layout };
    }

    fn place(context: *anyopaque, width: u32, height: u32) look.Place {
        const self = from(context);
        self.width = width;
        self.height = height;
        var scaled = self.settings;
        scaled.padding = @min(self.settings.padding, 200) * self.scale;
        self.layout = ui.view.layout(width, height, self.renderer.cell_w, self.renderer.cell_h, &scaled);
        return .{ .cols = self.layout.cols, .rows = self.layout.rows, .x = self.layout.origin_x, .y = self.layout.origin_y };
    }

    fn rezoom(l: *look.Look, scale: u32, zoom: f64) void {
        const self = from(l.context);
        self.dropFonts();
        self.scale = scale;
        // The built-in fonts always load.
        self.loadFonts(self.settings, scale, zoom) catch {
            self.dropFonts();
            self.addBuiltin(default_height) catch @panic("no memory for a font");
            self.renderer = ui.render.Renderer.init(self.fonts.items, scale);
        };
        l.cell_w = self.renderer.cell_w;
        l.cell_h = self.renderer.cell_h;
    }

    fn prepare(context: *anyopaque, out: look.Pixels, state: *const vt.RenderState, all: bool) void {
        const self = from(context);
        const color = ui.render.pack(state.colors.background);
        self.updateBackdrop(out.width, out.height);
        const buf = canvas(out);
        self.renderer.backdrop = self.backdrop.behind(&buf, color);
        if (!all) return;
        if (self.renderer.backdrop) |picture| {
            for (0..out.height) |y| @memcpy(buf.row(@intCast(y)), picture[y * out.width ..][0..out.width]);
        } else for (0..out.height) |y| @memset(buf.row(@intCast(y)), color);
    }

    fn drawRow(context: *anyopaque, out: look.Pixels, state: *const vt.RenderState, y: usize, cursor: ?look.Cursor) void {
        const self = from(context);
        const buf = canvas(out);
        const shown: ?ui.render.Cursor = if (cursor) |c| .{
            .x = c.x,
            .y = c.y,
            .style = switch (c.shape) {
                .block => .block,
                .bar => .bar,
                .underline => .underline,
                .hollow => .hollow,
            },
            .color = c.color,
        } else null;
        // A row can be drawn on a resized surface before `prepare` has run: the picture must be its size.
        self.updateBackdrop(out.width, out.height);
        self.renderer.backdrop = self.backdrop.behind(&buf, ui.render.pack(state.colors.background));
        self.renderer.drawRow(&buf, self.layout.origin_x, self.layout.origin_y, state, y, shown);
    }

    fn decorate(context: *anyopaque, out: look.Pixels, state: *const vt.RenderState, history: look.History, title: []const u8) void {
        const self = from(context);
        const buf = canvas(out);
        var f = self.frame(state);
        var title_buf: [ui.status.max_title_chars * 4]u8 = undefined;
        f.title = ui.status.cleanTitle(&title_buf, title);
        const at: ui.view.History = .{ .total = history.total, .offset = history.offset, .len = history.len };
        ui.view.drawStatusBar(f, &buf);
        if (ui.view.scrollbarShown(&self.settings, at)) ui.view.drawScrollbar(f, &buf, at);
        ui.view.drawClock(f, &buf);
        if (self.popup) |*popup| popup.draw(f, &buf, nowMs());
        // A window has no tty, and screenshots are the desktop's.
        if (self.help) ui.boxes.drawHelp(f, &buf, .{ .tty = false, .blank = false, .screenshot = false, .record = false, .right_click = false }, true);
    }

    fn key(context: *anyopaque, term: *vt.Terminal, state: *vt.RenderState, k: look.Key) look.Action {
        const self = from(context);
        const modifier = ui.boxes.isModifierKey(k.code);
        if (self.popup != null and ui.boxes.closesPopup(k.code)) {
            self.popup = null;
            return .done;
        }
        // A command's key comes before the console's own: whoever set it meant it.
        if (!self.help and !self.select.copy_mode) {
            if (self.settings.commands.match(k.code, k.unshifted, k.ctrl, k.shift, k.alt, k.super)) |command| {
                if (command.kind == .type) return .{ .type_line = command.text };
                // `app`: on a console it gets a screen of its own; here it is an ordinary window.
                if (command.kind == .app) {
                    common.appinfo.spawn(std.heap.c_allocator, &.{ "/bin/sh", "-c", command.text });
                    return .done;
                }
                if (self.running.run(command.text, std.c.getuid(), "xterm-256color", @ptrCast(std.c.environ))) |why| {
                    self.popup = .make("Command not run", command.text, why, "");
                }
                return .done;
            }
        }
        if (self.help) {
            if (modifier) return .pass;
            self.help = false;
            return .done;
        }
        if (self.select.copy_mode) {
            if (modifier) return .pass;
            switch (self.select.key(term, ui.select.usCode(k.code, k.unshifted), k.shift)) {
                .stay => return .done,
                .copy => return .copy_and_leave,
                .leave => {
                    self.select.end(term);
                    return .done;
                },
            }
        }
        const action = self.settings.binds.match(k.code, k.unshifted, k.ctrl, k.shift, k.alt, k.super) orelse return .pass;
        switch (action) {
            .copy => return .copy,
            // Shift+Insert is left to the pane, which pastes the selection with it.
            .paste => return if (k.shift and !k.ctrl and k.code == 110) .pass else .paste,
            .copy_mode => {
                const at = state.cursor.viewport;
                self.select.start(term, if (at) |c| .{ .x = c.x, .y = c.y } else null);
                return .done;
            },
            .help => {
                self.help = true;
                return .done;
            },
            .scroll_up => return .{ .scroll = .up },
            .scroll_down => return .{ .scroll = .down },
            .scroll_top => return .{ .scroll = .top },
            .scroll_bottom => return .{ .scroll = .bottom },
            // Recording, screenshots, the webcam and dkconsole's own drop-down belong to the console (the
            // desktop has its own F12 terminal); there is no second monitor here.
            .screenshot, .blank, .record, .webcam, .next_screen, .drop_down => return .pass,
        }
    }

    fn copyCursor(context: *anyopaque, state: *const vt.RenderState) ?look.Cursor {
        const self = from(context);
        if (!self.select.copy_mode) return null;
        return .{ .x = self.select.x, .y = self.select.y, .shape = .block, .color = state.colors.palette[11] };
    }

    fn endCopy(context: *anyopaque, term: *vt.Terminal) void {
        from(context).select.end(term);
    }

    fn cancel(context: *anyopaque, term: *vt.Terminal) void {
        from(context).select.cancel(term);
    }

    fn scrollbarLine(context: *anyopaque, state: *const vt.RenderState, x: i32, y: i32, history: look.History, held: bool) ?usize {
        const self = from(context);
        const f = self.frame(state);
        const at: ui.view.History = .{ .total = history.total, .offset = history.offset, .len = history.len };
        if (!held and (!ui.view.scrollbarShown(&self.settings, at) or !ui.view.onScrollbar(f, x, y))) return null;
        return ui.view.scrollbarLine(f, y, at);
    }

    fn tick(context: *anyopaque) bool {
        const self = from(context);
        var changed = false;
        // The clocks change with the second or the minute, whichever they show.
        if (self.layout.bar_y != null or ui.view.clockOn(&self.settings)) {
            const now = @divTrunc(glib.getRealTime(), 1000 * ui.view.tickMs(&self.settings));
            changed = now != self.clock_shown;
            self.clock_shown = now;
        }
        for (&self.running.slots) |*r| r.drain();
        var why: [64]u8 = undefined;
        while (self.running.failure(&why)) |failed| {
            log.warn("command {s}: {s}", .{ failed.command, failed.why });
            self.popup = .make("Command failed", failed.command, failed.why, failed.said);
            changed = true;
        }
        if (self.popup) |popup| if (popup.until) |until| if (nowMs() >= until) {
            self.popup = null;
            changed = true;
        };
        return changed;
    }

    /// The picture behind the text, made again when the pane's size changes.
    fn updateBackdrop(self: *Console, width: u32, height: u32) void {
        if (self.settings.background_image.len == 0) return;
        if (self.backdrop.pixels.len == @as(usize, width) * height) return;
        if (!self.picture_tried) {
            self.picture_tried = true;
            self.picture = readPicture(self.allocator, self.settings.background_image) catch |e| none: {
                log.warn("background-image {s}: not used ({s})", .{ self.settings.background_image, @errorName(e) });
                break :none null;
            };
        }
        const p = self.picture orelse return;
        const color = ui.render.pack(termcore.glue.rgb(self.colorsNow().background));
        self.backdrop.make(self.allocator, width, height, p.rgba, p.width, p.height, color, self.settings.background_opacity) catch {};
    }

    fn colorsNow(self: *const Console) termcore.schemes.Scheme {
        var colors = termcore.schemes.scheme(self.settings.color_scheme);
        ui.config.applyColors(&colors, self.settings);
        return colors;
    }

    fn addPsf(self: *Console, data: []const u8) !void {
        const a = self.font_arena.allocator();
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
        const a = self.font_arena.allocator();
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

fn onEnded(pid: glib.Pid, _: c_int, _: ?*anyopaque) callconv(.c) void {
    glib.spawnClosePid(pid);
}

fn nowMs() i64 {
    return @divTrunc(glib.getMonotonicTime(), 1000);
}

/// The background picture as RGBA, from the file the settings name.
fn readPicture(allocator: std.mem.Allocator, named: []const u8) !Picture {
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path = named;
    if (std.mem.startsWith(u8, path, "~/")) path = try std.fmt.bufPrint(&home_buf, "{s}/{s}", .{ env("HOME") orelse "", path[2..] });
    // A name written with the shell's backslashes is understood as well.
    var plain: [std.fs.max_path_bytes]u8 = undefined;
    const bytes = try readRegular(allocator, path, picture_max) orelse
        try readRegular(allocator, ui.config.unshell(&plain, path), picture_max) orelse return error.FileNotFound;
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
    loader.setSize(@max(1, @divTrunc(width * picture_side, longest)), @max(1, @divTrunc(height * picture_side, longest)));
}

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

const vtable: look.Look.VTable = .{
    .place = Console.place,
    .rezoom = Console.rezoom,
    .prepare = Console.prepare,
    .drawRow = Console.drawRow,
    .decorate = Console.decorate,
    .key = Console.key,
    .copyCursor = Console.copyCursor,
    .endCopy = Console.endCopy,
    .cancel = Console.cancel,
    .scrollbarLine = Console.scrollbarLine,
    .tick = Console.tick,
    .stop = Console.stop,
    .destroy = Console.destroy,
};

fn tryOpen(allocator: std.mem.Allocator, scale: u32, zoom: f64) !look.Look {
    const self = try allocator.create(Console);
    self.* = .{ .allocator = allocator, .arena = .init(allocator), .font_arena = .init(allocator), .scale = scale };
    errdefer Console.destroy(self);

    self.settings = resolve(self.arena.allocator());
    try self.loadFonts(self.settings, scale, zoom);

    return .{
        .context = self,
        .cell_w = self.renderer.cell_w,
        .cell_h = self.renderer.cell_h,
        .colors = self.colorsNow(),
        .cursor_color = if (ui.config.parseColor(self.settings.cursor_color)) |c| .{ .r = @truncate(c >> 16), .g = @truncate(c >> 8), .b = @truncate(c) } else null,
        .cursor_shape = self.settings.cursor,
        .scrollback_lines = self.settings.scrollback_lines,
        .vtable = &vtable,
    };
}
