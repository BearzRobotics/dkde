// SPDX-License-Identifier: GPL-2.0-or-later
//! The picture of the screens in Settings > Display: one rectangle per display, drawn to scale, that
//! can be dragged to where the screen really stands. A dropped screen snaps against another one
//! (displaylayout.zig has the rules). Click a screen to choose it; the page decides what to do with
//! the choice (make it the main display) and with the positions (apply them).

const std = @import("std");
const gtk = @import("gtk4");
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
        widget.setSizeRequest(320, 150);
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
            hi_x = @max(hi_x, it.rect.x + it.rect.w);
            hi_y = @max(hi_y, it.rect.y + it.rect.h);
            biggest_w = @max(biggest_w, it.rect.w);
            biggest_h = @max(biggest_h, it.rect.h);
        }
        const bw: f64 = @floatFromInt(hi_x - lo_x + biggest_w);
        const bh: f64 = @floatFromInt(hi_y - lo_y + biggest_h);
        self.scale = @min((w - 16) / bw, (h - 16) / bh);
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

    fn onDraw(_: *gtk.DrawingArea, cr: *cairo.Context, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Canvas = @ptrCast(@alignCast(data.?));
        if (self.dragging == null) self.fit(@floatFromInt(w), @floatFromInt(h));
        for (self.items.items, 0..) |it, i| {
            const x = self.toScreenX(it.rect.x);
            const y = self.toScreenY(it.rect.y);
            const rw = @as(f64, @floatFromInt(it.rect.w)) * self.scale;
            const rh = @as(f64, @floatFromInt(it.rect.h)) * self.scale;
            const chosen = self.selected != null and self.selected.? == i;
            if (chosen) cr.setSourceRgb(0.78, 0.86, 0.98) else cr.setSourceRgb(0.90, 0.91, 0.93);
            cr.rectangle(x, y, rw, rh);
            cr.fillPreserve();
            if (chosen) cr.setSourceRgb(0.20, 0.45, 0.85) else cr.setSourceRgb(0.45, 0.47, 0.52);
            cr.setLineWidth(if (chosen) 3 else 1.5);
            cr.stroke();
            // The main display carries a bar across its top, where the panel goes.
            if (i == self.primary) {
                cr.setSourceRgb(0.20, 0.45, 0.85);
                cr.rectangle(x, y, rw, @min(8, rh / 4));
                cr.fill();
            }
            // Text stays inside its own screen, however small the picture is.
            cr.save();
            cr.rectangle(x + 3, y + 3, @max(rw - 6, 1), @max(rh - 6, 1));
            cr.clip();
            defer cr.restore();
            cr.setSourceRgb(0.1, 0.1, 0.12);
            var buf: [96]u8 = undefined;
            const label = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ it.name, if (i == self.primary) "  (main)" else "" }, 0) catch continue;
            cr.selectFontFace("sans", .normal, .normal);
            cr.setFontSize(13);
            cr.moveTo(x + 8, y + rh / 2);
            cr.showText(label);
            var size_buf: [48]u8 = undefined;
            const size = std.fmt.bufPrintSentinel(&size_buf, "{d} \u{00d7} {d}", .{ it.px_w, it.px_h }, 0) catch continue;
            cr.setFontSize(11);
            cr.moveTo(x + 8, y + rh / 2 + 16);
            cr.showText(size);
        }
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
        const want_x: i32 = self.drag_start.x + @as(i32, @intFromFloat(dx / self.scale));
        const want_y: i32 = self.drag_start.y + @as(i32, @intFromFloat(dy / self.scale));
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
