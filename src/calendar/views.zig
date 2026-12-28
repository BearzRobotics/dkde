// SPDX-License-Identifier: GPL-2.0-or-later
//! The week, day and agenda views and the search box of dkde-calendar. The month grid stays in main.zig; these
//! are pages of the same stack. What is shown comes from agenda.zig; this file draws it and answers clicks
//! through the host (the calendar window), so it knows nothing of how events are stored or edited.
//! All of them show civil (Gregorian) days, as events are kept.

const std = @import("std");
const common = @import("common");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const cairo = @import("cairo1");
const glib = @import("glib2");
const pango = @import("pango1");
const pangocairo = @import("pangocairo1");

const agenda_mod = @import("agenda.zig");
const calsys = @import("calsys.zig");

const events = common.events;
const Event = events.Event;
const Date = events.Date;

pub const Mode = enum {
    month,
    week,
    day,
    agenda,
    tasks,

    pub fn parse(text: []const u8) Mode {
        return std.meta.stringToEnum(Mode, text) orelse .month;
    }
};

/// What the views need from the window that holds them.
pub const Host = struct {
    ctx: *anyopaque,
    events: *const fn (*anyopaque) []const Event,
    selected: *const fn (*anyopaque) Date,
    today: *const fn (*anyopaque) Date,
    twelve_hour: *const fn (*anyopaque) bool,
    select: *const fn (*anyopaque, Date) void,
    new_at: *const fn (*anyopaque, Date, u16) void,
    edit: *const fn (*anyopaque, *const Event, Date) void,
    mode_changed: *const fn (*anyopaque, Mode) void,
    /// An event was dragged to a new time: move it by this many minutes (a whole number of days for all-day ones).
    move_event: *const fn (*anyopaque, *const Event, i64) void,
    /// Fills the Tasks page; the text is what the search box holds.
    fill_tasks: *const fn (*anyopaque, *gtk.Box, []const u8) void,
};

const gutter: f64 = 68;
const hour_h: f64 = 44;
const head_h: f64 = 30;
const strip_row: f64 = 20;

/// The colour of an event, as RGB.
fn rgb(c: events.Color) [3]f64 {
    const hex: u24 = switch (c) {
        .default => 0x3584e4,
        .red => 0xe01b24,
        .orange => 0xff7800,
        .yellow => 0xf5c211,
        .green => 0x33d17a,
        .teal => 0x2190a4,
        .blue => 0x1c71d8,
        .purple => 0x9141ac,
        .pink => 0xe66a9a,
        .gray => 0x77767b,
    };
    return .{
        @as(f64, @floatFromInt(hex >> 16 & 0xff)) / 255,
        @as(f64, @floatFromInt(hex >> 8 & 0xff)) / 255,
        @as(f64, @floatFromInt(hex & 0xff)) / 255,
    };
}

const Rect = struct { x: f64, y: f64, w: f64, h: f64 };
const Hit = struct { rect: Rect, ev: *const Event, date: Date, start: u16 = 0, all_day: bool = false };

/// An event being dragged: where it was taken and where the pointer is now.
const Drag = struct { hit: Hit, x0: f64, y0: f64, x: f64, y: f64, active: bool = false };

/// How the minutes of a drag are rounded.
const snap_minutes: f64 = 15;

/// A time grid of `days` columns: seven for the week, one for the day.
const TimeGrid = struct {
    views: *Views,
    days: u8,
    scroll: *gtk.ScrolledWindow,
    area: *gtk.DrawingArea,
    /// The first column's day.
    first: Date = undefined,
    /// Height of the all-day strip, set by `layoutSize` to fit the busiest day.
    strip_h: f64 = strip_row + 4,
    hits: std.ArrayList(Hit) = .empty,
    scrolled: bool = false,
    /// The pending `scrollToMorning` timer, removed in `destroy` so that it never runs on freed memory.
    morning_source: c_uint = 0,
    drag: ?Drag = null,
    /// Set when a press turned into a drag, so that its release does not also open the editor.
    dragged: bool = false,

    fn create(views: *Views, days: u8) *TimeGrid {
        const self = views.allocator.create(TimeGrid) catch @panic("OOM");
        const area = gtk.DrawingArea.new();
        const scroll = gtk.ScrolledWindow.new();
        scroll.setChild(area.as(gtk.Widget));
        scroll.setPolicy(.automatic, .automatic);
        scroll.as(gtk.Widget).setHexpand(1);
        scroll.as(gtk.Widget).setVexpand(1);
        scroll.setMinContentWidth(300);
        self.* = .{ .views = views, .days = days, .scroll = scroll, .area = area };
        area.setDrawFunc(onDraw, self, null);
        _ = gtk.Adjustment.signals.value_changed.connect(scroll.getVadjustment(), *TimeGrid, &onScrolled, self, .{});
        area.as(gtk.Widget).setHexpand(1);
        const click = gtk.GestureClick.new();
        _ = gtk.GestureClick.signals.pressed.connect(click, *TimeGrid, &onPressed, self, .{});
        _ = gtk.GestureClick.signals.released.connect(click, *TimeGrid, &onReleased, self, .{});
        area.as(gtk.Widget).addController(click.as(gtk.EventController));
        const drag = gtk.GestureDrag.new();
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *TimeGrid, &onDragBegin, self, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *TimeGrid, &onDragUpdate, self, .{});
        _ = gtk.GestureDrag.signals.drag_end.connect(drag, *TimeGrid, &onDragEnd, self, .{});
        area.as(gtk.Widget).addController(drag.as(gtk.EventController));
        return self;
    }

    fn destroy(self: *TimeGrid) void {
        if (self.morning_source != 0) _ = glib.Source.remove(self.morning_source);
        self.hits.deinit(self.views.allocator);
        self.views.allocator.destroy(self);
    }

    fn pieces(self: *TimeGrid, a: std.mem.Allocator, col: usize) []agenda_mod.Piece {
        const list = self.views.host.events(self.views.host.ctx);
        return agenda_mod.piecesOn(a, list, self.first.addDays(@intCast(col))) catch &.{};
    }

    /// Sets the first day from the selected one and the height of the area; the drawing follows.
    fn refresh(self: *TimeGrid) void {
        const sel = self.views.host.selected(self.views.host.ctx);
        self.first = if (self.days == 1) sel else sel.addDays(-@as(i64, sel.weekday()));
        var arena = std.heap.ArenaAllocator.init(self.views.allocator);
        defer arena.deinit();
        var most: usize = 1;
        for (0..self.days) |c| {
            var n: usize = 0;
            for (self.pieces(arena.allocator(), c)) |p| {
                if (p.all_day) n += 1;
            }
            most = @max(most, n);
        }
        self.strip_h = @as(f64, @floatFromInt(@min(most, 4))) * strip_row + 4;
        const total: c_int = @intFromFloat(head_h + self.strip_h + 24 * hour_h + 8);
        self.area.setContentHeight(total);
        self.area.as(gtk.Widget).queueDraw();
        if (!self.scrolled) {
            self.scrolled = true;
            // Start at the morning, where the day is, once the area has its size.
            self.morning_source = glib.timeoutAdd(80, scrollToMorning, self);
        }
    }

    fn onScrolled(_: *gtk.Adjustment, self: *TimeGrid) callconv(.c) void {
        self.area.as(gtk.Widget).queueDraw();
    }

    fn scrollToMorning(data: ?*anyopaque) callconv(.c) c_int {
        const self: *TimeGrid = @ptrCast(@alignCast(data.?));
        self.morning_source = 0;
        self.scroll.getVadjustment().setValue(head_h + self.strip_h + 7 * hour_h);
        return 0;
    }

    fn onDraw(_: *gtk.DrawingArea, cr: *cairo.Context, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *TimeGrid = @ptrCast(@alignCast(data.?));
        self.draw(cr, @floatFromInt(w), @floatFromInt(h));
    }

    fn draw(self: *TimeGrid, cr: *cairo.Context, w: f64, h: f64) void {
        _ = h;
        const host = self.views.host;
        const today = host.today(host.ctx);
        const selected = host.selected(host.ctx);
        const twelve = host.twelve_hour(host.ctx);
        var fg: gdk.RGBA = undefined;
        self.area.as(gtk.Widget).getColor(&fg);
        const fr: f64 = fg.f_red;
        const fgn: f64 = fg.f_green;
        const fb: f64 = fg.f_blue;
        self.hits.clearRetainingCapacity();

        var arena = std.heap.ArenaAllocator.init(self.views.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const layout = pangocairo.createLayout(cr);
        defer layout.as(gobject.Object).unref();
        const font = pango.FontDescription.fromString("Sans 9");
        defer font.free();
        layout.setFontDescription(font);

        const ndays: f64 = @floatFromInt(self.days);
        const col_w = (w - gutter) / ndays;
        const top = head_h + self.strip_h;

        // The hour lines and their labels.
        cr.setLineWidth(1);
        for (0..25) |hr| {
            const y = @round(top + @as(f64, @floatFromInt(hr)) * hour_h) + 0.5;
            cr.setSourceRgba(fr, fgn, fb, 0.14);
            cr.moveTo(gutter, y);
            cr.lineTo(w, y);
            cr.stroke();
            if (hr < 24) {
                var buf: [16]u8 = undefined;
                const label = events.formatClock(&buf, @intCast(hr * 60), twelve);
                cr.setSourceRgba(fr, fgn, fb, 0.6);
                drawText(cr, layout, label, 4, y + 2, gutter - 8, false);
            }
        }

        for (0..self.days) |c| {
            const date = self.first.addDays(@intCast(c));
            const x0 = gutter + @as(f64, @floatFromInt(c)) * col_w;
            if (date.eql(today)) {
                cr.setSourceRgba(0.21, 0.52, 0.89, 0.08);
                cr.rectangle(x0, 0, col_w, top + 24 * hour_h);
                cr.fill();
            }
            cr.setSourceRgba(fr, fgn, fb, 0.14);
            cr.moveTo(@round(x0) + 0.5, 0);
            cr.lineTo(@round(x0) + 0.5, top + 24 * hour_h);
            cr.stroke();

            const ps = self.pieces(a, c);
            const slots = agenda_mod.layout(a, ps) catch continue;
            for (ps, 0..) |p, i| {
                const color = rgb(p.ev.color);
                if (p.all_day) continue;
                const slot = slots[i];
                const cols: f64 = @floatFromInt(slot.columns);
                const sw = (col_w - 6) / cols;
                const y = top + @as(f64, @floatFromInt(p.start)) / 60 * hour_h;
                const bh = @max((@as(f64, @floatFromInt(p.end - p.start)) / 60) * hour_h - 1, 16);
                const r: Rect = .{ .x = x0 + 2 + @as(f64, @floatFromInt(slot.column)) * sw, .y = y, .w = sw - 1, .h = bh };
                var timebuf: [40]u8 = undefined;
                var sub: []const u8 = "";
                if (bh >= 34) {
                    var b1: [16]u8 = undefined;
                    var b2: [16]u8 = undefined;
                    sub = std.fmt.bufPrint(&timebuf, "{s} \u{2013} {s}", .{ events.formatClock(&b1, p.start, twelve), events.formatClock(&b2, p.end % 1440, twelve) }) catch "";
                }
                block(cr, layout, r, color, p.ev.title, sub, fr, fgn, fb, p.begins, p.ends);
                self.hits.append(self.views.allocator, .{ .rect = r, .ev = p.ev, .date = date, .start = p.start, .all_day = false }) catch {};
            }

            // Now.
            if (date.eql(today)) {
                const minute = nowMinute();
                const y = top + @as(f64, @floatFromInt(minute)) / 60 * hour_h;
                cr.setSourceRgb(0.88, 0.11, 0.14);
                cr.setLineWidth(2);
                cr.moveTo(x0, y);
                cr.lineTo(x0 + col_w, y);
                cr.stroke();
                cr.setLineWidth(1);
            }
        }
        // The day names and the all-day strip stay at the top while the hours scroll under them.
        const off = self.scroll.getVadjustment().getValue();
        const light = (0.299 * fr + 0.587 * fgn + 0.114 * fb) < 0.5;
        if (light) cr.setSourceRgb(0.965, 0.961, 0.957) else cr.setSourceRgb(0.14, 0.14, 0.15);
        cr.rectangle(0, off, w, top);
        cr.fill();
        for (0..self.days) |c| {
            const date = self.first.addDays(@intCast(c));
            const x0 = gutter + @as(f64, @floatFromInt(c)) * col_w;
            if (date.eql(today)) {
                cr.setSourceRgba(0.21, 0.52, 0.89, 0.08);
                cr.rectangle(x0, off, col_w, top);
                cr.fill();
            }
            if (date.eql(selected) and self.days > 1) {
                cr.setSourceRgba(0.21, 0.52, 0.89, 0.18);
                cr.rectangle(x0, off, col_w, head_h);
                cr.fill();
            }
            cr.setSourceRgba(fr, fgn, fb, 0.14);
            cr.moveTo(@round(x0) + 0.5, off);
            cr.lineTo(@round(x0) + 0.5, off + top);
            cr.stroke();
            var tb: [48]u8 = undefined;
            const name = std.fmt.bufPrint(&tb, "{s} {d}", .{ calsys.weekday_names[date.weekday()][0..3], date.day }) catch "";
            cr.setSourceRgba(fr, fgn, fb, if (date.eql(today)) 1.0 else 0.8);
            drawText(cr, layout, name, x0 + 6, off + 7, col_w - 12, date.eql(today));
            var strip_n: f64 = 0;
            for (self.pieces(a, c)) |p| {
                if (!p.all_day or strip_n >= 4) continue;
                const r: Rect = .{ .x = x0 + 2, .y = off + head_h + 2 + strip_n * strip_row, .w = col_w - 4, .h = strip_row - 2 };
                strip_n += 1;
                block(cr, layout, r, rgb(p.ev.color), p.ev.title, "", fr, fgn, fb, p.begins, p.ends);
                self.hits.append(self.views.allocator, .{ .rect = r, .ev = p.ev, .date = date, .start = 0, .all_day = true }) catch {};
            }
        }
        cr.setSourceRgba(fr, fgn, fb, 0.25);
        cr.moveTo(0, off + head_h + 0.5);
        cr.lineTo(w, off + head_h + 0.5);
        cr.stroke();
        cr.moveTo(0, off + top + 0.5);
        cr.lineTo(w, off + top + 0.5);
        cr.stroke();
        self.drawGhost(cr, layout, col_w, top, fr, fgn, fb);
    }

    // ---- dragging an event to another time ----------------------------------------------------------

    /// The minute, on the day's clock counted from 1970, that a point of the grid stands for, rounded to `snap`.
    fn absMinute(self: *TimeGrid, x: f64, y: f64, all_day: bool) i64 {
        const day = self.dayAt(x).days();
        if (all_day) return day * 1440;
        const minute = std.math.clamp((y - (head_h + self.strip_h)) / hour_h * 60, 0, 24 * 60 - 1);
        return day * 1440 + @as(i64, @intFromFloat(@floor(minute / snap_minutes) * snap_minutes));
    }

    /// How far the drag moves the event, in minutes.
    fn dragDelta(self: *TimeGrid, d: Drag) i64 {
        return self.absMinute(d.x, d.y, d.hit.all_day) - self.absMinute(d.x0, d.y0, d.hit.all_day);
    }

    fn drawGhost(self: *TimeGrid, cr: *cairo.Context, layout: *pango.Layout, col_w: f64, top: f64, fr: f64, fgn: f64, fb: f64) void {
        const d = self.drag orelse return;
        if (!d.active) return;
        const delta = self.dragDelta(d);
        const orig_abs: i64 = d.hit.date.days() * 1440 + (if (d.hit.all_day) @as(i64, 0) else d.hit.start);
        const now_abs = orig_abs + delta;
        const col = @divFloor(now_abs, 1440) - self.first.days();
        const col_shift = @as(f64, @floatFromInt(col - (d.hit.date.days() - self.first.days()))) * col_w;
        var r = d.hit.rect;
        r.x += col_shift;
        if (!d.hit.all_day) r.y = top + @as(f64, @floatFromInt(@mod(now_abs, 1440))) / 60 * hour_h;
        cr.save();
        cr.setSourceRgba(0.21, 0.52, 0.89, 0.45);
        cr.rectangle(r.x, r.y, r.w, r.h);
        cr.fill();
        cr.setSourceRgb(0.21, 0.52, 0.89);
        cr.setLineWidth(2);
        cr.rectangle(r.x, r.y, r.w, r.h);
        cr.stroke();
        cr.restore();
        if (!d.hit.all_day) {
            var b: [16]u8 = undefined;
            const twelve = self.views.host.twelve_hour(self.views.host.ctx);
            cr.setSourceRgb(fr, fgn, fb);
            drawText(cr, layout, events.formatClock(&b, @intCast(@mod(now_abs, 1440)), twelve), r.x + 7, r.y + 2, r.w - 10, false);
        }
    }

    fn hitAt(self: *TimeGrid, x: f64, y: f64) ?Hit {
        var i = self.hits.items.len;
        while (i > 0) {
            i -= 1;
            const hit = self.hits.items[i];
            if (x >= hit.rect.x and x < hit.rect.x + hit.rect.w and y >= hit.rect.y and y < hit.rect.y + hit.rect.h) return hit;
        }
        return null;
    }

    fn onDragBegin(_: *gtk.GestureDrag, x: f64, y: f64, self: *TimeGrid) callconv(.c) void {
        self.dragged = false;
        self.drag = null;
        const hit = self.hitAt(x, y) orelse return;
        if (!agenda_mod.draggable(hit.ev)) return;
        self.drag = .{ .hit = hit, .x0 = x, .y0 = y, .x = x, .y = y };
    }

    fn onDragUpdate(_: *gtk.GestureDrag, dx: f64, dy: f64, self: *TimeGrid) callconv(.c) void {
        const d = &(self.drag orelse return);
        d.x = std.math.clamp(d.x0 + dx, gutter, @as(f64, @floatFromInt(self.area.as(gtk.Widget).getWidth())) - 1);
        d.y = d.y0 + dy;
        // A click that wobbles is still a click.
        if (!d.active and (@abs(dx) > 5 or @abs(dy) > 5)) {
            d.active = true;
            self.dragged = true;
        }
        if (d.active) self.area.as(gtk.Widget).queueDraw();
    }

    fn onDragEnd(_: *gtk.GestureDrag, dx: f64, dy: f64, self: *TimeGrid) callconv(.c) void {
        var d = self.drag orelse return;
        self.drag = null;
        self.area.as(gtk.Widget).queueDraw();
        if (!d.active) return;
        d.x = std.math.clamp(d.x0 + dx, gutter, @as(f64, @floatFromInt(self.area.as(gtk.Widget).getWidth())) - 1);
        d.y = d.y0 + dy;
        const delta = self.dragDelta(d);
        if (delta != 0) self.views.host.move_event(self.views.host.ctx, d.hit.ev, delta);
    }

    fn onReleased(_: *gtk.GestureClick, presses: c_int, x: f64, y: f64, self: *TimeGrid) callconv(.c) void {
        _ = presses;
        if (self.dragged) return;
        const hit = self.hitAt(x, y) orelse return;
        self.views.host.edit(self.views.host.ctx, hit.ev, hit.date);
    }

    fn onPressed(_: *gtk.GestureClick, presses: c_int, x: f64, y: f64, self: *TimeGrid) callconv(.c) void {
        const host = self.views.host;
        // On an event the release decides (a drag is not a click).
        if (self.hitAt(x, y) != null) return;
        const off = self.scroll.getVadjustment().getValue();
        if (x < gutter or y < off + head_h + self.strip_h) {
            if (y < off + head_h and x >= gutter) host.select(host.ctx, self.dayAt(x));
            return;
        }
        const date = self.dayAt(x);
        host.select(host.ctx, date);
        const top = head_h + self.strip_h;
        if (presses >= 2) {
            const minute = (y - top) / hour_h * 60;
            // Rounded down to the half hour.
            const m: u16 = @intFromFloat(std.math.clamp(@floor(minute / 30) * 30, 0, 23 * 60 + 30));
            host.new_at(host.ctx, date, m);
        }
    }

    fn dayAt(self: *TimeGrid, x: f64) Date {
        const w: f64 = @floatFromInt(self.area.as(gtk.Widget).getWidth());
        const col_w = (w - gutter) / @as(f64, @floatFromInt(self.days));
        const c: i64 = @intFromFloat(std.math.clamp(@floor((x - gutter) / col_w), 0, @as(f64, @floatFromInt(self.days)) - 1));
        return self.first.addDays(c);
    }
};

fn cssClass(c: events.Color) [:0]const u8 {
    return switch (c) {
        .default => "ev-default",
        .red => "ev-red",
        .orange => "ev-orange",
        .yellow => "ev-yellow",
        .green => "ev-green",
        .teal => "ev-teal",
        .blue => "ev-blue",
        .purple => "ev-purple",
        .pink => "ev-pink",
        .gray => "ev-gray",
    };
}

fn nowMinute() u16 {
    const now = glib.DateTime.newNowLocal() orelse return 0;
    defer now.unref();
    return @intCast(now.getHour() * 60 + now.getMinute());
}

/// Writes `s` at (x, y), cut short with an ellipsis at `width`.
fn drawText(cr: *cairo.Context, layout: *pango.Layout, s: []const u8, x: f64, y: f64, width: f64, bold: bool) void {
    _ = bold;
    layout.setText(@ptrCast(s.ptr), @intCast(s.len));
    layout.setWidth(@intFromFloat(@max(width, 1) * 1024));
    layout.setEllipsize(.end);
    cr.moveTo(x, y);
    pangocairo.showLayout(cr, layout);
}

/// An event's coloured block with its title (and times when it is tall enough).
fn block(cr: *cairo.Context, layout: *pango.Layout, r: Rect, c: [3]f64, title: []const u8, sub: []const u8, fr: f64, fgn: f64, fb: f64, begins: bool, ends: bool) void {
    _ = begins;
    _ = ends;
    cr.setSourceRgba(c[0], c[1], c[2], 0.35);
    cr.rectangle(r.x, r.y, r.w, r.h);
    cr.fill();
    cr.setSourceRgb(c[0], c[1], c[2]);
    cr.rectangle(r.x, r.y, 3, r.h);
    cr.fill();
    cr.save();
    cr.rectangle(r.x, r.y, r.w, r.h);
    cr.clip();
    cr.setSourceRgb(fr, fgn, fb);
    drawText(cr, layout, if (title.len > 0) title else "(No title)", r.x + 7, r.y + 2, r.w - 10, false);
    if (sub.len > 0) {
        cr.setSourceRgba(fr, fgn, fb, 0.7);
        drawText(cr, layout, sub, r.x + 7, r.y + 18, r.w - 10, false);
    }
    cr.restore();
}

// ---- the set of pages ----------------------------------------------------------------------------------

/// At most `max` bytes of `text`, not ending in the middle of a character.
pub fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}

test "text is cut between characters" {
    try std.testing.expectEqualStrings("ab", cut("ab\u{e9}", 3));
    try std.testing.expectEqualStrings("ab\u{e9}", cut("ab\u{e9}", 4));
}

pub const Views = struct {
    allocator: std.mem.Allocator,
    host: Host,
    stack: *gtk.Stack,
    mode: Mode = .month,
    week: *TimeGrid,
    day: *TimeGrid,
    agenda_box: *gtk.Box,
    search_box: *gtk.Box,
    tasks_box: *gtk.Box,
    search: *gtk.SearchEntry,
    title: *gtk.Label,
    buttons: [5]*gtk.ToggleButton = undefined,
    switching: bool = false,

    /// `month_page` becomes the stack's first page. `title` is the label that names what is shown.
    pub fn create(allocator: std.mem.Allocator, host: Host, month_page: *gtk.Widget, title: *gtk.Label, mode: Mode) *Views {
        const self = allocator.create(Views) catch @panic("OOM");
        self.* = .{
            .allocator = allocator,
            .host = host,
            .stack = gtk.Stack.new(),
            .week = undefined,
            .day = undefined,
            .agenda_box = gtk.Box.new(.vertical, 2),
            .search_box = gtk.Box.new(.vertical, 2),
            .tasks_box = gtk.Box.new(.vertical, 2),
            .search = gtk.SearchEntry.new(),
            .title = title,
        };
        self.week = TimeGrid.create(self, 7);
        self.day = TimeGrid.create(self, 1);
        self.stack.as(gtk.Widget).setHexpand(1);
        self.stack.as(gtk.Widget).setVexpand(1);
        _ = self.stack.addNamed(month_page, "month");
        _ = self.stack.addNamed(self.week.scroll.as(gtk.Widget), "week");
        _ = self.stack.addNamed(self.day.scroll.as(gtk.Widget), "day");
        _ = self.stack.addNamed(scrolled(self.agenda_box), "agenda");
        _ = self.stack.addNamed(scrolled(self.search_box), "search");
        _ = self.stack.addNamed(scrolled(self.tasks_box), "tasks");
        self.search.setPlaceholderText(common.tr("Search events"));
        self.search.as(gtk.Widget).setTooltipText(common.tr("Find events by title, place or notes"));
        _ = gtk.SearchEntry.signals.search_changed.connect(self.search, *Views, &onSearch, self, .{});
        self.mode = mode;
        return self;
    }

    /// Forgets a drag and what is under the pointer: both point into the event list, which is about to change.
    pub fn cancelDrag(self: *Views) void {
        for ([_]*TimeGrid{ self.week, self.day }) |grid| {
            grid.drag = null;
            grid.hits.clearRetainingCapacity();
        }
    }

    pub fn destroy(self: *Views) void {
        self.week.destroy();
        self.day.destroy();
        self.allocator.destroy(self);
    }

    fn scrolled(box: *gtk.Box) *gtk.Widget {
        box.as(gtk.Widget).setMarginStart(6);
        box.as(gtk.Widget).setMarginEnd(6);
        const s = gtk.ScrolledWindow.new();
        s.setChild(box.as(gtk.Widget));
        s.setPolicy(.never, .automatic);
        s.as(gtk.Widget).setVexpand(1);
        return s.as(gtk.Widget);
    }

    /// The Month / Week / Day / Agenda buttons.
    pub fn switcher(self: *Views) *gtk.Box {
        const box = gtk.Box.new(.horizontal, 0);
        box.as(gtk.Widget).addCssClass("linked");
        const names = [_][:0]const u8{ common.tr("Month"), common.tr("Week"), common.tr("Day"), common.tr("Agenda"), common.tr("Tasks") };
        for (names, 0..) |n, i| {
            const b = gtk.ToggleButton.newWithLabel(n);
            if (i > 0) b.setGroup(self.buttons[0]);
            self.buttons[i] = b;
            box.append(b.as(gtk.Widget));
        }
        // Chosen before the handler is there, so that choosing does not run it on buttons not yet made.
        self.buttons[@intFromEnum(self.mode)].setActive(1);
        for (self.buttons) |b| _ = gtk.ToggleButton.signals.toggled.connect(b, *Views, &onToggle, self, .{});
        return box;
    }

    fn onToggle(button: *gtk.ToggleButton, self: *Views) callconv(.c) void {
        if (self.switching or button.getActive() == 0) return;
        for (self.buttons, 0..) |b, i| if (b == button) self.setMode(@enumFromInt(i));
    }

    pub fn setMode(self: *Views, mode: Mode) void {
        self.switching = true;
        defer self.switching = false;
        self.mode = mode;
        for (self.buttons, 0..) |b, i| b.setActive(@intFromBool(@intFromEnum(mode) == i));
        self.search.as(gtk.Editable).setText("");
        self.host.mode_changed(self.host.ctx, mode);
        self.refresh();
    }

    /// Moves by one page of the current view: a month in the month grid is handled by the window.
    pub fn step(self: *Views, direction: i64) bool {
        const sel = self.host.selected(self.host.ctx);
        const by: i64 = switch (self.mode) {
            .month => return false,
            .week => 7,
            .day => 1,
            .agenda => 7,
            .tasks => return true,
        };
        self.host.select(self.host.ctx, sel.addDays(by * direction));
        return true;
    }

    /// Redraws the page that shows, after the events, the chosen day or the mode changed.
    pub fn refresh(self: *Views) void {
        const query = std.mem.span(self.search.as(gtk.Editable).getText());
        const searching = query.len > 0 and self.mode != .tasks;
        if (searching) {
            self.stack.setVisibleChildName("search");
            self.fillSearch();
            return;
        }
        self.stack.setVisibleChildName(@tagName(self.mode));
        switch (self.mode) {
            .month => {},
            .week => self.week.refresh(),
            .day => self.day.refresh(),
            .agenda => self.fillAgenda(),
            .tasks => self.host.fill_tasks(self.host.ctx, self.tasks_box, query),
        }
        self.setTitle();
    }

    fn setTitle(self: *Views) void {
        if (self.mode == .month) return;
        if (self.mode == .tasks) {
            self.title.setText(common.tr("Tasks"));
            return;
        }
        const sel = self.host.selected(self.host.ctx);
        var buf: [96]u8 = undefined;
        const a = sel.addDays(-@as(i64, sel.weekday()));
        const z = switch (self.mode) {
            .week => blk: {
                const b = a.addDays(6);
                break :blk if (a.month == b.month)
                    std.fmt.bufPrintSentinel(&buf, "{s} {d}\u{2013}{d}, {d}", .{ calsys.monthName(.gregorian, a.month), a.day, b.day, b.year }, 0)
                else
                    std.fmt.bufPrintSentinel(&buf, "{s} {d} \u{2013} {s} {d}, {d}", .{ calsys.monthName(.gregorian, a.month), a.day, calsys.monthName(.gregorian, b.month), b.day, b.year }, 0);
            },
            .day => std.fmt.bufPrintSentinel(&buf, "{s}, {s} {d}, {d}", .{ calsys.weekday_names[sel.weekday()], calsys.monthName(.gregorian, sel.month), sel.day, sel.year }, 0),
            else => std.fmt.bufPrintSentinel(&buf, "{s} {d}, {d} \u{2192}", .{ calsys.monthName(.gregorian, sel.month), sel.day, sel.year }, 0),
        } catch return;
        self.title.setText(z);
    }

    // ---- the lists --------------------------------------------------------------------------------------

    fn clear(box: *gtk.Box) void {
        common.widgets.clear(box);
    }

    fn fillAgenda(self: *Views) void {
        clear(self.agenda_box);
        const from = self.host.selected(self.host.ctx);
        var ag = agenda_mod.agenda(self.allocator, self.host.events(self.host.ctx), from, 90) catch return;
        defer ag.deinit();
        if (ag.days.len == 0) {
            self.note(self.agenda_box, common.tr("Nothing planned in the next 90 days."));
            return;
        }
        for (ag.days) |day| {
            self.dayHeading(self.agenda_box, day.date);
            for (day.pieces) |p| self.pieceRow(self.agenda_box, p.ev, day.date, p.all_day, p.start, p.end, false);
        }
    }

    fn fillSearch(self: *Views) void {
        clear(self.search_box);
        const query = std.mem.span(self.search.as(gtk.Editable).getText());
        const today = self.host.today(self.host.ctx);
        const hits = agenda_mod.search(self.allocator, self.host.events(self.host.ctx), query, today, 200) catch return;
        defer self.allocator.free(hits);
        if (hits.len == 0) {
            self.note(self.search_box, common.tr("No events match."));
            return;
        }
        var last: ?Date = null;
        for (hits) |h| {
            if (last == null or !last.?.eql(h.date)) self.dayHeading(self.search_box, h.date);
            last = h.date;
            self.pieceRow(self.search_box, h.ev, h.date, h.ev.all_day, h.ev.start, h.ev.end, true);
        }
    }

    fn note(_: *Views, box: *gtk.Box, s: [:0]const u8) void {
        const l = gtk.Label.new(s);
        l.as(gtk.Widget).addCssClass("dim-label");
        l.as(gtk.Widget).setMarginTop(24);
        box.append(l.as(gtk.Widget));
    }

    fn dayHeading(self: *Views, box: *gtk.Box, date: Date) void {
        var buf: [96]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}, {s} {d}, {d}", .{ calsys.weekday_names[date.weekday()], calsys.monthName(.gregorian, date.month), date.day, date.year }, 0) catch return;
        const l = gtk.Label.new(z);
        l.setXalign(0);
        l.as(gtk.Widget).addCssClass("heading");
        l.as(gtk.Widget).setMarginTop(10);
        if (date.eql(self.host.today(self.host.ctx))) l.as(gtk.Widget).addCssClass("accent");
        box.append(l.as(gtk.Widget));
    }

    const RowCtx = struct { views: *Views, allocator: std.mem.Allocator, id: []u8, date: Date, go: bool };

    fn pieceRow(self: *Views, box: *gtk.Box, ev: *const Event, date: Date, all_day: bool, start: u16, end: u16, go: bool) void {
        const b = gtk.Button.new();
        b.as(gtk.Widget).addCssClass("flat");
        const row = gtk.Box.new(.horizontal, 8);
        const dot = gtk.Box.new(.horizontal, 0);
        dot.as(gtk.Widget).addCssClass("dkde-ev-dot");
        dot.as(gtk.Widget).addCssClass(cssClass(ev.color));
        dot.as(gtk.Widget).setValign(.center);
        row.append(dot.as(gtk.Widget));
        var tb: [48]u8 = undefined;
        const when: [:0]const u8 = if (all_day) common.tr("All day") else blk: {
            var b1: [16]u8 = undefined;
            var b2: [16]u8 = undefined;
            const tw = self.host.twelve_hour(self.host.ctx);
            break :blk std.fmt.bufPrintSentinel(&tb, "{s} \u{2013} {s}", .{ events.formatClock(&b1, start, tw), events.formatClock(&b2, end % 1440, tw) }, 0) catch "";
        };
        const wl = gtk.Label.new(when);
        wl.setXalign(0);
        wl.as(gtk.Widget).setSizeRequest(130, -1);
        wl.as(gtk.Widget).addCssClass("dim-label");
        row.append(wl.as(gtk.Widget));
        var nb: [256]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&nb, "{s}{s}{s}", .{
            if (ev.title.len > 0) cut(ev.title, 160) else "(No title)",
            if (ev.location.len > 0) "  \u{b7}  " else "",
            cut(ev.location, 70),
        }, 0) catch "";
        const tl = gtk.Label.new(title);
        tl.setXalign(0);
        tl.setEllipsize(.end);
        tl.as(gtk.Widget).setHexpand(1);
        row.append(tl.as(gtk.Widget));
        b.setChild(row.as(gtk.Widget));
        const ctx = self.allocator.create(RowCtx) catch return;
        ctx.* = .{ .views = self, .allocator = self.allocator, .id = self.allocator.dupe(u8, ev.id) catch {
            self.allocator.destroy(ctx);
            return;
        }, .date = date, .go = go };
        _ = gtk.Button.signals.clicked.connect(b, *RowCtx, &onRow, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(b, *RowCtx, &onRowGone, ctx, .{});
        box.append(b.as(gtk.Widget));
    }

    fn onRowGone(_: *gtk.Button, ctx: *RowCtx) callconv(.c) void {
        // `ctx.views` may already be freed: the window's destroy handler runs before its children are taken apart.
        const allocator = ctx.allocator;
        allocator.free(ctx.id);
        allocator.destroy(ctx);
    }

    fn onRow(_: *gtk.Button, ctx: *RowCtx) callconv(.c) void {
        const self = ctx.views;
        const host = self.host;
        const list = host.events(host.ctx);
        var found: ?*const Event = null;
        for (list) |*e| if (std.mem.eql(u8, e.id, ctx.id)) {
            found = e;
        };
        const ev = found orelse return;
        if (ctx.go) {
            // From a search: show the day in the month, with the event in its list.
            const date = ctx.date;
            self.setMode(.month);
            host.select(host.ctx, date);
        } else host.edit(host.ctx, ev, ctx.date);
    }

    fn onSearch(_: *gtk.SearchEntry, self: *Views) callconv(.c) void {
        self.refresh();
    }
};
