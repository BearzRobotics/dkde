// SPDX-License-Identifier: GPL-2.0-or-later
//! DKDE's own colour chooser, in place of `gtk.ColorDialog` (which hands the job to a portal or to GTK's
//! stock window and looks out of place next to the rest of the desktop).
//!
//!     colorpicker.show(.{ .parent = window, .title = "Accent", .initial = rgba }, Data, onChosen, data);
//!     fn onChosen(data: *Data, colour: ?gdk.RGBA) void { ... }     // null: cancelled
//!
//! The callback runs once. `colorpicker.Button` is the flat swatch button that opens the picker
//! (the stand-in for `gtk.ColorDialogButton`).
//!
//! The window is plain GTK widgets: a saturation/value square and a hue strip drawn with cairo, an alpha
//! slider when asked, a hex entry (anything `gdk.RGBA.parse` reads: "#rrggbb", "rgb(...)", names), a row of
//! common colours, and the old and the new colour side by side.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gdk = @import("gdk4");
const gtk = @import("gtk4");
const core = @import("core");
const dialogs = @import("dialogs.zig");

const tr = core.tr;
const a = std.heap.c_allocator;

// cairo is linked by every program that shows a GTK window; the bindings are not a dependency of
// this module, so the few calls used here are declared (as src/calc/graph.zig does for SVG).
const Cairo = opaque {};
extern fn cairo_set_source_rgba(cr: *Cairo, r: f64, g: f64, b: f64, a: f64) void;
extern fn cairo_rectangle(cr: *Cairo, x: f64, y: f64, w: f64, h: f64) void;
extern fn cairo_fill(cr: *Cairo) void;
extern fn cairo_stroke(cr: *Cairo) void;
extern fn cairo_arc(cr: *Cairo, x: f64, y: f64, r: f64, a1: f64, a2: f64) void;
extern fn cairo_set_line_width(cr: *Cairo, w: f64) void;
extern fn cairo_set_source(cr: *Cairo, pattern: *anyopaque) void;
extern fn cairo_pattern_create_linear(x0: f64, y0: f64, x1: f64, y1: f64) ?*anyopaque;
extern fn cairo_pattern_add_color_stop_rgba(p: *anyopaque, offset: f64, r: f64, g: f64, b: f64, a: f64) void;
extern fn cairo_pattern_destroy(p: *anyopaque) void;

pub const Options = struct {
    parent: ?*gtk.Window = null,
    title: ?[:0]const u8 = null,
    initial: gdk.RGBA = .{ .f_red = 1, .f_green = 1, .f_blue = 1, .f_alpha = 1 },
    /// Offer a transparency slider.
    alpha: bool = false,
};

pub const Callback = *const fn (*anyopaque, ?gdk.RGBA) void;

pub fn show(options: Options, comptime Data: type, callback: *const fn (*Data, ?gdk.RGBA) void, data: *Data) void {
    const p = Picker.create(options, @ptrCast(callback), data) orelse return callback(data, null);
    p.window.present();
}

// ---- colour arithmetic (pure) --------------------------------------------------------------------

pub const Hsv = struct { h: f64, s: f64, v: f64 };

/// `h` in degrees [0, 360), `s` and `v` in [0, 1].
pub fn rgbToHsv(r: f64, g: f64, b: f64) Hsv {
    const hi = @max(r, @max(g, b));
    const lo = @min(r, @min(g, b));
    const d = hi - lo;
    var h: f64 = 0;
    if (d > 0) {
        if (hi == r) {
            h = 60 * @mod((g - b) / d, 6);
        } else if (hi == g) {
            h = 60 * ((b - r) / d + 2);
        } else {
            h = 60 * ((r - g) / d + 4);
        }
    }
    if (h < 0) h += 360;
    return .{ .h = h, .s = if (hi > 0) d / hi else 0, .v = hi };
}

pub fn hsvToRgb(hsv: Hsv) [3]f64 {
    const h = if (std.math.isNan(hsv.h) or std.math.isInf(hsv.h)) 0 else @mod(hsv.h, 360) / 60;
    const c = hsv.v * hsv.s;
    const x = c * (1 - @abs(@mod(h, 2) - 1));
    const m = hsv.v - c;
    const rgb: [3]f64 = switch (@as(u3, @intFromFloat(h))) {
        0 => .{ c, x, 0 },
        1 => .{ x, c, 0 },
        2 => .{ 0, c, x },
        3 => .{ 0, x, c },
        4 => .{ x, 0, c },
        else => .{ c, 0, x },
    };
    return .{ rgb[0] + m, rgb[1] + m, rgb[2] + m };
}

fn byte(v: f64) u8 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255 + 0.5);
}

/// "#rrggbb" (or "#rrggbbaa" when `with_alpha` and the colour is not opaque).
pub fn hexText(buf: []u8, c: gdk.RGBA, with_alpha: bool) [:0]const u8 {
    if (with_alpha and c.f_alpha < 0.999) {
        return std.fmt.bufPrintSentinel(buf, "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ byte(c.f_red), byte(c.f_green), byte(c.f_blue), byte(c.f_alpha) }, 0) catch "";
    }
    return std.fmt.bufPrintSentinel(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ byte(c.f_red), byte(c.f_green), byte(c.f_blue) }, 0) catch "";
}

test "hsv and rgb agree" {
    const cases = [_][3]f64{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 }, .{ 0.2, 0.4, 0.8 }, .{ 0.5, 0.5, 0.5 }, .{ 1, 1, 0 }, .{ 0, 0, 0 } };
    for (cases) |c| {
        const back = hsvToRgb(rgbToHsv(c[0], c[1], c[2]));
        for (0..3) |i| try std.testing.expectApproxEqAbs(c[i], back[i], 1e-9);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 120), rgbToHsv(0, 1, 0).h, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 300), rgbToHsv(1, 0, 1).h, 1e-9);
}

test "hex text" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("#ff8000", hexText(&buf, .{ .f_red = 1, .f_green = 0.5, .f_blue = 0, .f_alpha = 1 }, true));
    try std.testing.expectEqualStrings("#ff800080", hexText(&buf, .{ .f_red = 1, .f_green = 0.5, .f_blue = 0, .f_alpha = 0.5 }, true));
    try std.testing.expectEqualStrings("#ff8000", hexText(&buf, .{ .f_red = 1, .f_green = 0.5, .f_blue = 0, .f_alpha = 0.5 }, false));
}

// ---- drawing ---------------------------------------------------------------------------------------

/// A colour over a grey chequer, so transparency can be seen.
fn paintSwatch(cr: *Cairo, c: gdk.RGBA, w: f64, h: f64) void {
    if (c.f_alpha < 0.999) {
        const cell: f64 = 6;
        var y: f64 = 0;
        var row: usize = 0;
        while (y < h) : ({
            y += cell;
            row += 1;
        }) {
            var x: f64 = 0;
            var col: usize = row;
            while (x < w) : ({
                x += cell;
                col += 1;
            }) {
                const g: f64 = if (col % 2 == 0) 0.8 else 0.6;
                cairo_set_source_rgba(cr, g, g, g, 1);
                cairo_rectangle(cr, x, y, @min(cell, w - x), @min(cell, h - y));
                cairo_fill(cr);
            }
        }
    }
    cairo_set_source_rgba(cr, c.f_red, c.f_green, c.f_blue, c.f_alpha);
    cairo_rectangle(cr, 0, 0, w, h);
    cairo_fill(cr);
    cairo_set_source_rgba(cr, 0, 0, 0, 0.35);
    cairo_set_line_width(cr, 1);
    cairo_rectangle(cr, 0.5, 0.5, w - 1, h - 1);
    cairo_stroke(cr);
}

const SwatchData = struct { colour: gdk.RGBA };

fn drawSwatch(_: *gtk.DrawingArea, cr: *Cairo, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
    const s: *const SwatchData = @ptrCast(@alignCast(data.?));
    paintSwatch(cr, s.colour, @floatFromInt(w), @floatFromInt(h));
}

// ---- the window ------------------------------------------------------------------------------------

const presets = [_][]const u8{
    "#e01b24", "#ff7800", "#f5c211", "#33d17a", "#26a269", "#00b4d8",
    "#3584e4", "#613583", "#c061cb", "#986a44", "#ffffff", "#9a9996",
    "#5e5c64", "#3d3846", "#241f31", "#000000",
};

const Picker = struct {
    window: *gtk.Window,
    callback: Callback,
    data: *anyopaque,
    alpha_on: bool,
    hsv: Hsv,
    alpha: f64,
    sv: *gtk.DrawingArea,
    hue: *gtk.DrawingArea,
    alpha_scale: ?*gtk.Scale = null,
    hex: *gtk.Entry,
    old_swatch: *SwatchData,
    new_swatch: *SwatchData,
    new_area: *gtk.DrawingArea,
    /// Programmatic changes must not feed back through the widgets' own signals.
    updating: bool = false,
    answered: bool = false,
    /// Where a drag began, in the widget's own pixels.
    drag_x: f64 = 0,
    drag_y: f64 = 0,

    fn create(o: Options, callback: Callback, data: *anyopaque) ?*Picker {
        const self = a.create(Picker) catch return null;
        const old = a.create(SwatchData) catch {
            a.destroy(self);
            return null;
        };
        const new = a.create(SwatchData) catch {
            a.destroy(old);
            a.destroy(self);
            return null;
        };
        old.* = .{ .colour = o.initial };
        new.* = .{ .colour = o.initial };

        const window = gtk.Window.new();
        window.as(gtk.Widget).addCssClass("dkde");
        window.as(gtk.Widget).addCssClass("dkde-color-picker");
        window.setModal(1);
        window.setResizable(0);
        window.setTitle(if (o.title) |t| t.ptr else tr("Choose a Colour"));
        if (o.parent) |parent| window.setTransientFor(parent);
        dialogs.closeOnEscape(window);

        self.* = .{
            .window = window,
            .callback = callback,
            .data = data,
            .alpha_on = o.alpha,
            .hsv = rgbToHsv(o.initial.f_red, o.initial.f_green, o.initial.f_blue),
            .alpha = if (o.alpha) o.initial.f_alpha else 1,
            .sv = gtk.DrawingArea.new(),
            .hue = gtk.DrawingArea.new(),
            .hex = gtk.Entry.new(),
            .old_swatch = old,
            .new_swatch = new,
            .new_area = gtk.DrawingArea.new(),
        };
        self.new_swatch.colour.f_alpha = @floatCast(self.alpha);
        _ = gtk.Window.signals.close_request.connect(window, *Picker, &onCloseRequest, self, .{});
        _ = gtk.Widget.signals.destroy.connect(window.as(gtk.Widget), *Picker, &onDestroy, self, .{});
        self.build();
        self.sync(null);
        return self;
    }

    fn build(self: *Picker) void {
        const root = gtk.Box.new(.vertical, 10);
        root.as(gtk.Widget).setMarginTop(12);
        root.as(gtk.Widget).setMarginBottom(12);
        root.as(gtk.Widget).setMarginStart(12);
        root.as(gtk.Widget).setMarginEnd(12);
        self.window.setChild(root.as(gtk.Widget));

        // Saturation (left to right) and value (bottom to top) for the chosen hue.
        self.sv.setContentWidth(320);
        self.sv.setContentHeight(200);
        self.sv.setDrawFunc(@ptrCast(&drawSv), self, null);
        self.attachDrag(self.sv, &onSvBegin, &onSvUpdate);
        root.append(self.sv.as(gtk.Widget));

        self.hue.setContentWidth(320);
        self.hue.setContentHeight(18);
        self.hue.setDrawFunc(@ptrCast(&drawHue), self, null);
        self.attachDrag(self.hue, &onHueBegin, &onHueUpdate);
        root.append(self.hue.as(gtk.Widget));

        if (self.alpha_on) {
            const row = gtk.Box.new(.horizontal, 8);
            const label = gtk.Label.new(tr("Opacity"));
            label.setXalign(0);
            const scale = gtk.Scale.newWithRange(.horizontal, 0, 100, 1);
            scale.setDrawValue(1);
            scale.setValuePos(.right);
            scale.as(gtk.Range).setValue(self.alpha * 100);
            scale.as(gtk.Widget).setHexpand(1);
            _ = gtk.Range.signals.value_changed.connect(scale.as(gtk.Range), *Picker, &onAlpha, self, .{});
            self.alpha_scale = scale;
            row.append(label.as(gtk.Widget));
            row.append(scale.as(gtk.Widget));
            root.append(row.as(gtk.Widget));
        }

        // Old and new colour, and the hex entry.
        const line = gtk.Box.new(.horizontal, 8);
        const old_area = gtk.DrawingArea.new();
        old_area.setContentWidth(44);
        old_area.setContentHeight(28);
        old_area.setDrawFunc(@ptrCast(&drawSwatch), self.old_swatch, null);
        old_area.as(gtk.Widget).setTooltipText(tr("Before"));
        self.new_area.setContentWidth(44);
        self.new_area.setContentHeight(28);
        self.new_area.setDrawFunc(@ptrCast(&drawSwatch), self.new_swatch, null);
        self.new_area.as(gtk.Widget).setTooltipText(tr("After"));
        self.hex.as(gtk.Widget).setHexpand(1);
        self.hex.as(gtk.Editable).setMaxWidthChars(12);
        _ = gtk.Entry.signals.activate.connect(self.hex, *Picker, &onHex, self, .{});
        const hex_label = gtk.Label.new(tr("Colour:"));
        line.append(old_area.as(gtk.Widget));
        line.append(self.new_area.as(gtk.Widget));
        line.append(hex_label.as(gtk.Widget));
        line.append(self.hex.as(gtk.Widget));
        root.append(line.as(gtk.Widget));

        // Common colours.
        const grid = gtk.FlowBox.new();
        grid.setSelectionMode(.none);
        grid.setMaxChildrenPerLine(8);
        grid.setMinChildrenPerLine(8);
        grid.setHomogeneous(1);
        for (presets) |text| {
            const sw = a.create(PresetCtx) catch continue;
            var parsed: gdk.RGBA = undefined;
            var buf: [16]u8 = undefined;
            const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch continue;
            if (parsed.parse(z) == 0) {
                a.destroy(sw);
                continue;
            }
            sw.* = .{ .picker = self, .swatch = .{ .colour = parsed } };
            const button = gtk.Button.new();
            button.setHasFrame(0);
            const area = gtk.DrawingArea.new();
            area.setContentWidth(26);
            area.setContentHeight(20);
            area.setDrawFunc(@ptrCast(&drawSwatch), &sw.swatch, null);
            button.setChild(area.as(gtk.Widget));
            _ = gtk.Button.signals.clicked.connect(button, *PresetCtx, &onPreset, sw, .{});
            _ = gtk.Widget.signals.destroy.connect(button.as(gtk.Widget), *PresetCtx, &onPresetDestroy, sw, .{});
            grid.append(button.as(gtk.Widget));
        }
        root.append(grid.as(gtk.Widget));

        const buttons = gtk.Box.new(.horizontal, 8);
        buttons.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(tr("Cancel"));
        _ = gtk.Button.signals.clicked.connect(cancel, *Picker, &onCancel, self, .{});
        const select = gtk.Button.newWithLabel(tr("Select"));
        select.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(select, *Picker, &onSelect, self, .{});
        buttons.append(cancel.as(gtk.Widget));
        buttons.append(select.as(gtk.Widget));
        root.append(buttons.as(gtk.Widget));
        self.window.setDefaultWidget(select.as(gtk.Widget));
    }

    const PresetCtx = struct { picker: *Picker, swatch: SwatchData };

    fn onPreset(_: *gtk.Button, ctx: *PresetCtx) callconv(.c) void {
        const c = ctx.swatch.colour;
        ctx.picker.hsv = rgbToHsv(c.f_red, c.f_green, c.f_blue);
        ctx.picker.sync(null);
    }

    fn onPresetDestroy(_: *gtk.Widget, ctx: *PresetCtx) callconv(.c) void {
        a.destroy(ctx);
    }

    fn attachDrag(self: *Picker, area: *gtk.DrawingArea, begin: *const fn (*gtk.GestureDrag, f64, f64, *Picker) callconv(.c) void, update: *const fn (*gtk.GestureDrag, f64, f64, *Picker) callconv(.c) void) void {
        const drag = gtk.GestureDrag.new();
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Picker, begin, self, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Picker, update, self, .{});
        area.as(gtk.Widget).addController(drag.as(gtk.EventController));
    }

    // ---- state -------------------------------------------------------------------------------

    fn rgba(self: *const Picker) gdk.RGBA {
        const c = hsvToRgb(self.hsv);
        return .{ .f_red = @floatCast(c[0]), .f_green = @floatCast(c[1]), .f_blue = @floatCast(c[2]), .f_alpha = @floatCast(self.alpha) };
    }

    /// Brings every widget in line with `hsv` and `alpha`; `except` is the entry being typed in.
    fn sync(self: *Picker, except: ?*gtk.Entry) void {
        self.updating = true;
        defer self.updating = false;
        const c = self.rgba();
        self.new_swatch.colour = c;
        self.new_area.as(gtk.Widget).queueDraw();
        self.sv.as(gtk.Widget).queueDraw();
        self.hue.as(gtk.Widget).queueDraw();
        if (except == null) {
            var buf: [16]u8 = undefined;
            self.hex.as(gtk.Editable).setText(hexText(&buf, c, self.alpha_on));
        }
    }

    fn onHex(_: *gtk.Entry, self: *Picker) callconv(.c) void {
        const text = std.mem.span(self.hex.as(gtk.Editable).getText());
        var buf: [48]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{std.mem.trim(u8, text, " ")}, 0) catch return;
        // "rrggbb" without the hash is common to type.
        var fixed: [48]u8 = undefined;
        const tryz = if (z.len == 6 and isHex(z)) (std.fmt.bufPrintSentinel(&fixed, "#{s}", .{z}, 0) catch z) else z;
        var c: gdk.RGBA = undefined;
        if (c.parse(tryz) == 0) {
            self.hex.as(gtk.Widget).addCssClass("error");
            return;
        }
        self.hex.as(gtk.Widget).removeCssClass("error");
        self.hsv = rgbToHsv(c.f_red, c.f_green, c.f_blue);
        if (self.alpha_on) {
            self.alpha = c.f_alpha;
            if (self.alpha_scale) |s| s.as(gtk.Range).setValue(self.alpha * 100);
        }
        self.sync(null);
    }

    fn isHex(s: []const u8) bool {
        for (s) |ch| if (!std.ascii.isHex(ch)) return false;
        return true;
    }

    fn onAlpha(range: *gtk.Range, self: *Picker) callconv(.c) void {
        if (self.updating) return;
        self.alpha = range.getValue() / 100;
        self.sync(null);
    }

    // ---- the square and the strip ------------------------------------------------------------

    fn drawSv(_: *gtk.DrawingArea, cr: *Cairo, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Picker = @ptrCast(@alignCast(data.?));
        const wf: f64 = @floatFromInt(w);
        const hf: f64 = @floatFromInt(h);
        const pure = hsvToRgb(.{ .h = self.hsv.h, .s = 1, .v = 1 });
        // White to the pure hue across, then transparent to black down.
        if (cairo_pattern_create_linear(0, 0, wf, 0)) |p| {
            cairo_pattern_add_color_stop_rgba(p, 0, 1, 1, 1, 1);
            cairo_pattern_add_color_stop_rgba(p, 1, pure[0], pure[1], pure[2], 1);
            cairo_set_source(cr, p);
            cairo_rectangle(cr, 0, 0, wf, hf);
            cairo_fill(cr);
            cairo_pattern_destroy(p);
        }
        if (cairo_pattern_create_linear(0, 0, 0, hf)) |p| {
            cairo_pattern_add_color_stop_rgba(p, 0, 0, 0, 0, 0);
            cairo_pattern_add_color_stop_rgba(p, 1, 0, 0, 0, 1);
            cairo_set_source(cr, p);
            cairo_rectangle(cr, 0, 0, wf, hf);
            cairo_fill(cr);
            cairo_pattern_destroy(p);
        }
        // The marker: a ring, dark outside and light inside, to be seen on any colour.
        const x = self.hsv.s * wf;
        const y = (1 - self.hsv.v) * hf;
        cairo_set_line_width(cr, 2.5);
        cairo_set_source_rgba(cr, 0, 0, 0, 0.8);
        cairo_arc(cr, x, y, 6, 0, 2 * std.math.pi);
        cairo_stroke(cr);
        cairo_set_line_width(cr, 1.5);
        cairo_set_source_rgba(cr, 1, 1, 1, 1);
        cairo_arc(cr, x, y, 6, 0, 2 * std.math.pi);
        cairo_stroke(cr);
    }

    fn drawHue(_: *gtk.DrawingArea, cr: *Cairo, w: c_int, h: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Picker = @ptrCast(@alignCast(data.?));
        const wf: f64 = @floatFromInt(w);
        const hf: f64 = @floatFromInt(h);
        if (cairo_pattern_create_linear(0, 0, wf, 0)) |p| {
            var i: usize = 0;
            while (i <= 6) : (i += 1) {
                const c = hsvToRgb(.{ .h = @as(f64, @floatFromInt(i)) * 60, .s = 1, .v = 1 });
                cairo_pattern_add_color_stop_rgba(p, @as(f64, @floatFromInt(i)) / 6, c[0], c[1], c[2], 1);
            }
            cairo_set_source(cr, p);
            cairo_rectangle(cr, 0, 0, wf, hf);
            cairo_fill(cr);
            cairo_pattern_destroy(p);
        }
        const x = self.hsv.h / 360 * wf;
        cairo_set_line_width(cr, 3);
        cairo_set_source_rgba(cr, 0, 0, 0, 0.8);
        cairo_rectangle(cr, x - 2, 0.5, 4, hf - 1);
        cairo_stroke(cr);
        cairo_set_line_width(cr, 1.5);
        cairo_set_source_rgba(cr, 1, 1, 1, 1);
        cairo_rectangle(cr, x - 2, 0.5, 4, hf - 1);
        cairo_stroke(cr);
    }

    fn setSv(self: *Picker, x: f64, y: f64) void {
        const w: f64 = @floatFromInt(self.sv.as(gtk.Widget).getWidth());
        const h: f64 = @floatFromInt(self.sv.as(gtk.Widget).getHeight());
        if (w <= 0 or h <= 0) return;
        self.hsv.s = std.math.clamp(x / w, 0, 1);
        self.hsv.v = 1 - std.math.clamp(y / h, 0, 1);
        self.sync(null);
    }

    fn setHue(self: *Picker, x: f64) void {
        const w: f64 = @floatFromInt(self.hue.as(gtk.Widget).getWidth());
        if (w <= 0) return;
        // 360 would be red again: keep to [0, 360).
        self.hsv.h = std.math.clamp(x / w, 0, 0.9999) * 360;
        self.sync(null);
    }

    fn onSvBegin(_: *gtk.GestureDrag, x: f64, y: f64, self: *Picker) callconv(.c) void {
        self.drag_x = x;
        self.drag_y = y;
        self.setSv(x, y);
    }

    fn onSvUpdate(_: *gtk.GestureDrag, dx: f64, dy: f64, self: *Picker) callconv(.c) void {
        self.setSv(self.drag_x + dx, self.drag_y + dy);
    }

    fn onHueBegin(_: *gtk.GestureDrag, x: f64, y: f64, self: *Picker) callconv(.c) void {
        self.drag_x = x;
        self.drag_y = y;
        self.setHue(x);
    }

    fn onHueUpdate(_: *gtk.GestureDrag, dx: f64, _: f64, self: *Picker) callconv(.c) void {
        self.setHue(self.drag_x + dx);
    }

    // ---- ending ------------------------------------------------------------------------------

    fn onCancel(_: *gtk.Button, self: *Picker) callconv(.c) void {
        self.window.close();
    }

    fn onSelect(_: *gtk.Button, self: *Picker) callconv(.c) void {
        // A colour typed but not yet confirmed with Enter counts.
        onHex(self.hex, self);
        self.answer(self.rgba());
        self.window.destroy();
    }

    fn onCloseRequest(_: *gtk.Window, self: *Picker) callconv(.c) c_int {
        self.answer(null);
        return 0;
    }

    fn answer(self: *Picker, colour: ?gdk.RGBA) void {
        if (self.answered) return;
        self.answered = true;
        self.callback(self.data, colour);
    }

    fn onDestroy(_: *gtk.Widget, self: *Picker) callconv(.c) void {
        self.answer(null);
        a.destroy(self.old_swatch);
        a.destroy(self.new_swatch);
        a.destroy(self);
    }
};

// ---- the button -------------------------------------------------------------------------------------

/// A flat button that shows a colour and opens the picker, like `gtk.ColorDialogButton`. The callback
/// runs each time a colour is chosen (not on cancel), with the new colour.
pub const Button = struct {
    button: *gtk.Button,
    area: *gtk.DrawingArea,
    swatch: SwatchData,
    alpha: bool,
    title: ?[:0]const u8,
    callback: Callback,
    data: *anyopaque,
    /// A picker is open for this button (one at a time).
    open: bool = false,

    /// `title` must outlive the button (a literal, or `tr(...)`).
    pub fn new(initial: gdk.RGBA, alpha: bool, title: ?[:0]const u8, comptime Data: type, callback: *const fn (*Data, gdk.RGBA) void, data: *Data) *gtk.Button {
        const self = a.create(Button) catch @panic("OOM");
        const button = gtk.Button.new();
        const area = gtk.DrawingArea.new();
        area.setContentWidth(48);
        area.setContentHeight(20);
        self.* = .{
            .button = button,
            .area = area,
            .swatch = .{ .colour = initial },
            .alpha = alpha,
            .title = title,
            .callback = @ptrCast(@alignCast(callback)),
            .data = data,
        };
        area.setDrawFunc(@ptrCast(&drawSwatch), &self.swatch, null);
        button.setChild(area.as(gtk.Widget));
        button.as(gobject.Object).setData(data_key, self);
        _ = gtk.Button.signals.clicked.connect(button, *Button, &onClicked, self, .{});
        _ = gtk.Widget.signals.destroy.connect(button.as(gtk.Widget), *Button, &onDestroy, self, .{});
        return button;
    }

    /// Shows `colour` without calling the callback.
    pub fn setColour(button: *gtk.Button, value: gdk.RGBA) void {
        const self = of(button) orelse return;
        self.swatch.colour = value;
        self.area.as(gtk.Widget).queueDraw();
    }

    pub fn colour(button: *gtk.Button) ?gdk.RGBA {
        const self = of(button) orelse return null;
        return self.swatch.colour;
    }

    const data_key = "dkde-color-button";

    fn of(button: *gtk.Button) ?*Button {
        return @ptrCast(@alignCast(button.as(gobject.Object).getData(data_key)));
    }

    fn onClicked(_: *gtk.Button, self: *Button) callconv(.c) void {
        if (self.open) return;
        self.open = true;
        const parent: ?*gtk.Window = if (self.button.as(gtk.Widget).getRoot()) |root| @ptrCast(@alignCast(root)) else null;
        // The picker can outlive the button (the page may be rebuilt meanwhile): the button's state is
        // kept alive by a reference until the answer comes.
        _ = self.button.as(gobject.Object).ref();
        show(.{ .parent = parent, .title = self.title, .initial = self.swatch.colour, .alpha = self.alpha }, Button, onChosen, self);
    }

    fn onChosen(self: *Button, chosen: ?gdk.RGBA) void {
        self.open = false;
        defer self.button.as(gobject.Object).unref();
        const c = chosen orelse return;
        self.swatch.colour = c;
        self.area.as(gtk.Widget).queueDraw();
        // A button that left its window (the page was rebuilt or closed) has an owner that may be gone.
        if (self.button.as(gtk.Widget).getRoot() == null) return;
        self.callback(self.data, c);
    }

    fn onDestroy(_: *gtk.Widget, self: *Button) callconv(.c) void {
        a.destroy(self);
    }
};
