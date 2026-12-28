// SPDX-License-Identifier: GPL-2.0-or-later
//! The picture of the screens in Settings > Display: one rectangle per display, drawn to scale, that
//! can be dragged to where the screen really stands. A dropped screen snaps against another one
//! (displaylayout.zig has the rules). Click a screen to choose it; the page decides what to do with
//! the choice (make it the main display) and with the positions (apply them).

const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const cairo = @import("cairo1");
const common = @import("common");

const layout = @import("displaylayout.zig");

const gpa = std.heap.c_allocator;

pub const Item = struct {
    id: u64,
    name: []u8,
    rect: layout.Rect,
    /// Pixels of the current mode, shown in the label.
    px_w: u32,
    px_h: u32,
};

pub const Canvas = struct {
    area: *gtk.DrawingArea,
    items: std.ArrayList(Item) = .empty,
    /// Index of the main display.
    primary: usize = 0,
    /// The accent colour, for the chosen screen and the main display's bar.
    accent: [3]f64 = .{ 0.20, 0.45, 0.85 },
    selected: ?usize = null,
    /// True once a screen was moved (so the page can offer "Apply").
    moved: bool = false,
    on_change: *const fn (*anyopaque) void,
    context: *anyopaque,

    // The picture's transform, fixed while a screen is being dragged.
    scale: f64 = 0.1,
    off_x: f64 = 0,
    off_y: f64 = 0,
    dragging: ?usize = null,
    drag_start: layout.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

    pub fn create(on_change: *const fn (*anyopaque) void, context: *anyopaque) *Canvas {
        const self = gpa.create(Canvas) catch @panic("OOM");
        self.* = .{ .area = gtk.DrawingArea.new(), .on_change = on_change, .context = context };
        const widget = self.area.as(gtk.Widget);
        widget.setSizeRequest(320, 200);
        widget.setHexpand(1);
        widget.addCssClass("dkde-display-canvas");
        self.area.setDrawFunc(onDraw, self, null);
        const drag = gtk.GestureDrag.new();
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Canvas, &onBegin, self, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Canvas, &onUpdate, self, .{});
        _ = gtk.GestureDrag.signals.drag_end.connect(drag, *Canvas, &onEnd, self, .{});
        widget.addController(drag.as(gtk.EventController));
        _ = gtk.Widget.signals.destroy.connect(self.area, *Canvas, &onDestroy, self, .{});
        return self;
    }

    fn onDestroy(_: *gtk.DrawingArea, self: *Canvas) callconv(.c) void {
        for (self.items.items) |it| gpa.free(it.name);
        self.items.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn add(self: *Canvas, id: u64, name: []const u8, rect: layout.Rect, px_w: u32, px_h: u32) void {
        const copy = gpa.dupe(u8, name) catch return;
        self.items.append(gpa, .{ .id = id, .name = copy, .rect = rect, .px_w = px_w, .px_h = px_h }) catch gpa.free(copy);
    }

    pub fn redraw(self: *Canvas) void {
        self.area.as(gtk.Widget).queueDraw();
    }

    /// The rectangles, for the layout rules.
    fn rects(self: *Canvas, buf: []layout.Rect) []layout.Rect {
        const n = @min(buf.len, self.items.items.len);
        for (self.items.items[0..n], 0..) |it, i| buf[i] = it.rect;
        return buf[0..n];
    }

    /// Fits every screen, with room around them to drop one on any side.
    fn fit(self: *Canvas, w: f64, h: f64) void {
        if (self.items.items.len == 0) return;
        var lo_x: i32 = std.math.maxInt(i32);
        var lo_y: i32 = std.math.maxInt(i32);
        var hi_x: i32 = std.math.minInt(i32);
        var hi_y: i32 = std.math.minInt(i32);
        var biggest_w: i32 = 0;
        var biggest_h: i32 = 0;
        for (self.items.items) |it| {
            lo_x = @min(lo_x, it.rect.x);
            lo_y = @min(lo_y, it.rect.y);
            hi_x = @max(hi_x, it.rect.x +| it.rect.w);
            hi_y = @max(hi_y, it.rect.y +| it.rect.h);
            biggest_w = @max(biggest_w, it.rect.w);
            biggest_h = @max(biggest_h, it.rect.h);
        }
        // A zero-sized or tiny area must not make the scale zero, negative or infinite (a drag divides by it).
        const bw: f64 = @max(1, @as(f64, @floatFromInt(hi_x)) - @as(f64, @floatFromInt(lo_x)) + @as(f64, @floatFromInt(biggest_w)));
        const bh: f64 = @max(1, @as(f64, @floatFromInt(hi_y)) - @as(f64, @floatFromInt(lo_y)) + @as(f64, @floatFromInt(biggest_h)));
        self.scale = @max(1e-4, @min((w - 16) / bw, (h - 16) / bh));
        const cx: f64 = @as(f64, @floatFromInt(lo_x + hi_x)) / 2;
        const cy: f64 = @as(f64, @floatFromInt(lo_y + hi_y)) / 2;
        self.off_x = w / 2 - cx * self.scale;
        self.off_y = h / 2 - cy * self.scale;
    }

    fn toScreenX(self: *Canvas, x: i32) f64 {
        return self.off_x + @as(f64, @floatFromInt(x)) * self.scale;
    }

    fn toScreenY(self: *Canvas, y: i32) f64 {
        return self.off_y + @as(f64, @floatFromInt(y)) * self.scale;
    }

    fn onDraw(area: *gtk.DrawingArea, cr: *cairo.Context, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Canvas = @ptrCast(@alignCast(data.?));
        if (self.dragging == null) self.fit(@floatFromInt(w), @floatFromInt(h));
        // The theme's text colour, so the picture reads in light and dark.
        var fg: gdk.RGBA = undefined;
        area.as(gtk.Widget).getColor(&fg);
        const a = self.accent;
        for (self.items.items, 0..) |it, i| {
            // A little inside its true rectangle, so touching screens read as two.
            const x = self.toScreenX(it.rect.x) + 2;
            const y = self.toScreenY(it.rect.y) + 2;
            const rw = @max(@as(f64, @floatFromInt(it.rect.w)) * self.scale - 4, 1);
            const rh = @max(@as(f64, @floatFromInt(it.rect.h)) * self.scale - 4, 1);
            const chosen = self.selected != null and self.selected.? == i;
            roundedRect(cr, x, y, rw, rh, @min(8, rh / 4));
            if (chosen) cr.setSourceRgba(a[0], a[1], a[2], 0.28) else cr.setSourceRgba(fg.f_red, fg.f_green, fg.f_blue, 0.10);
            cr.fillPreserve();
            if (chosen) cr.setSourceRgb(a[0], a[1], a[2]) else cr.setSourceRgba(fg.f_red, fg.f_green, fg.f_blue, 0.45);
            cr.setLineWidth(if (chosen) 2.5 else 1.5);
            cr.stroke();
            // The main display carries a bar along its foot, where the panel goes.
            if (i == self.primary and rh > 24) {
                roundedRect(cr, x + 6, y + rh - 11, @max(rw - 12, 1), 5, 2.5);
                cr.setSourceRgb(a[0], a[1], a[2]);
                cr.fill();
            }
            // Text stays inside its own screen, however small the picture is.
            cr.save();
            cr.rectangle(x + 3, y + 3, @max(rw - 6, 1), @max(rh - 6, 1));
            cr.clip();
            defer cr.restore();
            cr.setSourceRgba(fg.f_red, fg.f_green, fg.f_blue, fg.f_alpha);
            var buf: [96]u8 = undefined;
            const label = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ it.name, if (i == self.primary and self.items.items.len > 1) "  (main)" else "" }, 0) catch continue;
            cr.selectFontFace("sans", .normal, .bold);
            cr.setFontSize(14);
            centred(cr, label, x + rw / 2, y + rh / 2);
            var size_buf: [48]u8 = undefined;
            const size = std.fmt.bufPrintSentinel(&size_buf, "{d} \u{00d7} {d}", .{ it.px_w, it.px_h }, 0) catch continue;
            cr.selectFontFace("sans", .normal, .normal);
            cr.setFontSize(12);
            centred(cr, size, x + rw / 2, y + rh / 2 + 18);
        }
    }

    fn centred(cr: *cairo.Context, text: [:0]const u8, cx: f64, baseline: f64) void {
        var ext: cairo.TextExtents = undefined;
        cr.textExtents(text, &ext);
        cr.moveTo(cx - ext.width / 2 - ext.x_bearing, baseline);
        cr.showText(text);
    }

    fn roundedRect(cr: *cairo.Context, x: f64, y: f64, w: f64, h: f64, r: f64) void {
        const q = std.math.pi / 2.0;
        cr.newSubPath();
        cr.arc(x + w - r, y + r, r, -q, 0);
        cr.arc(x + w - r, y + h - r, r, 0, q);
        cr.arc(x + r, y + h - r, r, q, 2 * q);
        cr.arc(x + r, y + r, r, 2 * q, 3 * q);
        cr.closePath();
    }

    fn hit(self: *Canvas, x: f64, y: f64) ?usize {
        // Topmost last drawn; nothing overlaps, so the first match is the only one.
        for (self.items.items, 0..) |it, i| {
            const sx = self.toScreenX(it.rect.x);
            const sy = self.toScreenY(it.rect.y);
            const rw = @as(f64, @floatFromInt(it.rect.w)) * self.scale;
            const rh = @as(f64, @floatFromInt(it.rect.h)) * self.scale;
            if (x >= sx and x <= sx + rw and y >= sy and y <= sy + rh) return i;
        }
        return null;
    }

    fn onBegin(_: *gtk.GestureDrag, x: f64, y: f64, self: *Canvas) callconv(.c) void {
        self.dragging = self.hit(x, y);
        if (self.dragging) |i| {
            self.selected = i;
            self.drag_start = self.items.items[i].rect;
            self.redraw();
            self.on_change(self.context);
        }
    }

    fn onUpdate(_: *gtk.GestureDrag, dx: f64, dy: f64, self: *Canvas) callconv(.c) void {
        const i = self.dragging orelse return;
        if (self.items.items.len < 2) return;
        var buf: [32]layout.Rect = undefined;
        const all = self.rects(&buf);
        if (i >= all.len) return;
        // Clamped first: a float out of the integer range is not a number to convert.
        const limit = 1.0e6;
        const want_x: i32 = self.drag_start.x +| @as(i32, @intFromFloat(std.math.clamp(dx / self.scale, -limit, limit)));
        const want_y: i32 = self.drag_start.y +| @as(i32, @intFromFloat(std.math.clamp(dy / self.scale, -limit, limit)));
        const spot = layout.place(all, i, want_x, want_y);
        self.items.items[i].rect.x = spot.x;
        self.items.items[i].rect.y = spot.y;
        self.moved = true;
        self.redraw();
    }

    fn onEnd(_: *gtk.GestureDrag, _: f64, _: f64, self: *Canvas) callconv(.c) void {
        if (self.dragging == null) return;
        self.dragging = null;
        self.redraw();
        self.on_change(self.context);
    }

    // ---- what the page asks of it ----

    pub fn mirror(self: *Canvas) void {
        for (self.items.items) |*it| {
            it.rect.x = 0;
            it.rect.y = 0;
        }
        self.moved = true;
        self.redraw();
        self.on_change(self.context);
    }

    /// Positions after the layout starts at (0, 0), in the order the displays were added.
    pub fn finalPositions(self: *Canvas, out: []layout.Point) []layout.Point {
        var buf: [32]layout.Rect = undefined;
        const all = self.rects(&buf);
        layout.normalize(all);
        const n = @min(out.len, all.len);
        for (all[0..n], 0..) |r, i| out[i] = .{ .x = r.x, .y = r.y };
        return out[0..n];
    }

    pub fn setPrimary(self: *Canvas, index: usize) void {
        self.primary = index;
        self.redraw();
        self.on_change(self.context);
    }
};
