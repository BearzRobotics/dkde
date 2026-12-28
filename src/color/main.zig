// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-color: mix a colour with sliders or type a hex code, and copy it as
//! hex, rgb() or hsl() (SPEC.md 5.6). The eye dropper picks any colour on
//! the screen from a frozen capture of it.

const std = @import("std");
const cli = @import("cli");
const cairo = @import("cairo1");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gdkpixbuf = @import("gdkpixbuf2");
const gdkwayland = @import("gdkwayland4");
const gdkx11 = @import("gdkx114");
const wayland = @import("wayland");
const wldesktop = @import("wldesktop");
const x11desktop = @import("x11desktop");
const common = @import("common");

const pure = @import("pure.zig");

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

const ColorTool = struct {
    allocator: std.mem.Allocator,
    window: *gtk.ApplicationWindow,
    swatch: *gtk.DrawingArea,
    sliders: [3]*gtk.Scale,
    hex: *gtk.Entry,
    rgb: *gtk.Entry,
    hsl: *gtk.Entry,
    /// The screen-capture backend, opened by the first use of the eye dropper.
    desktop: common.desktop.Desktop = .{},
    dropper: ?*Dropper = null,
    color: pure.Rgb = .{ .r = 0x35, .g = 0x84, .b = 0xe4 },
    /// Set while the controls are being updated from `color`.
    syncing: bool = false,

    pub fn create(allocator: std.mem.Allocator, app: *gtk.Application) !*ColorTool {
        const self = try allocator.create(ColorTool);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .window = gtk.ApplicationWindow.new(app),
            .swatch = gtk.DrawingArea.new(),
            .sliders = .{ gtk.Scale.newWithRange(.horizontal, 0, 255, 1), gtk.Scale.newWithRange(.horizontal, 0, 255, 1), gtk.Scale.newWithRange(.horizontal, 0, 255, 1) },
            .hex = gtk.Entry.new(),
            .rgb = gtk.Entry.new(),
            .hsl = gtk.Entry.new(),
        };
        _ = gtk.Widget.signals.destroy.connect(self.window, *ColorTool, &onDestroy, self, .{});
        const window = self.window.as(gtk.Window);
        window.setTitle(common.tr("Colour"));
        window.setDefaultSize(420, 420);
        self.window.as(gtk.Widget).addCssClass("dkde");
        _ = common.header.create(window, "applications-graphics", true);

        self.swatch.setContentHeight(36);
        self.swatch.as(gtk.Widget).setVexpand(1);
        self.swatch.setDrawFunc(onDraw, self, null);
        self.swatch.as(gtk.Widget).addCssClass("dkde-color-swatch");

        const box = gtk.Box.new(.vertical, 6);
        box.as(gtk.Widget).setMarginTop(10);
        box.as(gtk.Widget).setMarginBottom(10);
        box.as(gtk.Widget).setMarginStart(12);
        box.as(gtk.Widget).setMarginEnd(12);
        box.append(self.swatch.as(gtk.Widget));

        const pick = gtk.Button.newWithLabel(common.tr("Pick from screen"));
        pick.as(gtk.Widget).setTooltipText(common.tr("Click any colour on the screen"));
        _ = gtk.Button.signals.clicked.connect(pick, *ColorTool, &onPickScreen, self, .{});
        box.append(pick.as(gtk.Widget));

        const names = [_][:0]const u8{ "Red", "Green", "Blue" };
        inline for (self.sliders, names) |scale, name| {
            const row = gtk.Box.new(.horizontal, 8);
            const label = gtk.Label.new(common.tr(name));
            label.setXalign(0);
            label.as(gtk.Widget).setSizeRequest(48, -1);
            scale.as(gtk.Widget).setHexpand(1);
            scale.setDrawValue(1);
            scale.setValuePos(.right);
            _ = gtk.Range.signals.value_changed.connect(scale.as(gtk.Range), *ColorTool, &onSlider, self, .{});
            row.append(label.as(gtk.Widget));
            row.append(scale.as(gtk.Widget));
            box.append(row.as(gtk.Widget));
        }

        _ = gtk.Editable.signals.changed.connect(self.hex.as(gtk.Editable), *ColorTool, &onHexEdited, self, .{});
        box.append(self.field(common.tr("Hex"), self.hex));
        self.rgb.as(gtk.Editable).setEditable(0);
        self.hsl.as(gtk.Editable).setEditable(0);
        box.append(self.field(common.tr("RGB"), self.rgb));
        box.append(self.field(common.tr("HSL"), self.hsl));
        window.setChild(box.as(gtk.Widget));

        self.apply(self.color, true);
        return self;
    }

    fn onDestroy(_: *gtk.ApplicationWindow, self: *ColorTool) callconv(.c) void {
        if (self.dropper) |d| d.window.destroy();
        self.allocator.destroy(self);
    }

    pub fn present(self: *ColorTool) void {
        self.window.as(gtk.Window).present();
    }

    fn field(self: *ColorTool, label_text: [:0]const u8, entry: *gtk.Entry) *gtk.Widget {
        _ = self;
        const row = gtk.Box.new(.horizontal, 8);
        const label = gtk.Label.new(label_text);
        label.setXalign(0);
        label.as(gtk.Widget).setSizeRequest(48, -1);
        entry.as(gtk.Widget).setHexpand(1);
        const copy = gtk.Button.newFromIconName("edit-copy-symbolic");
        copy.as(gtk.Widget).setTooltipText(common.tr("Copy"));
        const Ctx = struct {
            fn clicked(button: *gtk.Button, e: *gtk.Entry) callconv(.c) void {
                button.as(gtk.Widget).getClipboard().setText(e.as(gtk.Editable).getText());
            }
        };
        _ = gtk.Button.signals.clicked.connect(copy, *gtk.Entry, &Ctx.clicked, entry, .{});
        row.append(label.as(gtk.Widget));
        row.append(entry.as(gtk.Widget));
        row.append(copy.as(gtk.Widget));
        return row.as(gtk.Widget);
    }

    fn onDraw(_: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *ColorTool = @ptrCast(@alignCast(data.?));
        cr.setSourceRgb(@as(f64, @floatFromInt(self.color.r)) / 255.0, @as(f64, @floatFromInt(self.color.g)) / 255.0, @as(f64, @floatFromInt(self.color.b)) / 255.0);
        cr.rectangle(0, 0, @floatFromInt(width), @floatFromInt(height));
        cr.fill();
    }

    /// Shows `c` everywhere; `skip_hex` leaves the hex box alone while it is being typed in.
    fn apply(self: *ColorTool, c: pure.Rgb, update_hex: bool) void {
        self.color = c;
        self.syncing = true;
        defer self.syncing = false;
        self.sliders[0].as(gtk.Range).setValue(@floatFromInt(c.r));
        self.sliders[1].as(gtk.Range).setValue(@floatFromInt(c.g));
        self.sliders[2].as(gtk.Range).setValue(@floatFromInt(c.b));
        var hex_buf: [7]u8 = undefined;
        var z: [64]u8 = undefined;
        if (update_hex) self.hex.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&z, "{s}", .{pure.toHex(c, &hex_buf)}, 0) catch "");
        self.rgb.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&z, "rgb({d}, {d}, {d})", .{ c.r, c.g, c.b }, 0) catch "");
        const hsl = pure.toHsl(c);
        self.hsl.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&z, "hsl({d}, {d}%, {d}%)", .{ hsl.h, hsl.s, hsl.l }, 0) catch "");
        self.swatch.as(gtk.Widget).queueDraw();
    }

    fn onSlider(_: *gtk.Range, self: *ColorTool) callconv(.c) void {
        if (self.syncing) return;
        const c: pure.Rgb = .{
            .r = @intFromFloat(self.sliders[0].as(gtk.Range).getValue()),
            .g = @intFromFloat(self.sliders[1].as(gtk.Range).getValue()),
            .b = @intFromFloat(self.sliders[2].as(gtk.Range).getValue()),
        };
        self.apply(c, true);
    }

    // ---- eye dropper -----------------------------------------------------------

    fn ignoreChange(_: *anyopaque) void {}

    /// Opens the capture backend once; false when there is none.
    fn openDesktop(self: *ColorTool) bool {
        if (self.desktop.has(.screenshot_output)) return true;
        const display = gdk.Display.getDefault() orelse return false;
        const on_wayland = gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(display)), gdkwayland.WaylandDisplay.getGObjectType()) != 0;
        if (on_wayland) {
            const wl_display: *wayland.client.wl.Display = @ptrCast(gdkwayland.WaylandDisplay.getWlDisplay(@ptrCast(display)) orelse return false);
            self.desktop = wldesktop.Wayland.create(self.allocator, wl_display, .{ .windows = false, .workspaces = false, .outputs = false }, .{ .data = self });
        } else if (gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(display)), gdkx11.X11Display.getGObjectType()) != 0) {
            self.desktop = x11desktop.X11.create(self.allocator, ignoreChange, ignoreChange, self, null);
        }
        return self.desktop.has(.screenshot_output);
    }

    fn onPickScreen(button: *gtk.Button, self: *ColorTool) callconv(.c) void {
        if (self.dropper != null) return;
        if (!self.openDesktop()) {
            // On the button that was pressed, where the person is looking.
            button.as(gtk.Widget).setTooltipText(common.tr("This compositor does not support screen capture (wlr-screencopy)."));
            return;
        }
        // Out of the picture first, then give the compositor a moment to drop us.
        self.window.as(gtk.Widget).setVisible(0);
        _ = glib.timeoutAdd(300, onCaptureTimer, self);
    }

    fn onCaptureTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *ColorTool = @ptrCast(@alignCast(data.?));
        self.desktop.capture(self.allocator, .primary, onCaptured, self);
        return 0;
    }

    fn onCaptured(ctx: ?*anyopaque, result: common.desktop.Error!common.desktop.Image) void {
        const self: *ColorTool = @ptrCast(@alignCast(ctx.?));
        const image = result catch {
            self.window.as(gtk.Widget).setVisible(1);
            return;
        };
        defer image.deinit(self.allocator);
        const w: usize = image.width;
        const h: usize = image.height;
        const pixbuf = gdkpixbuf.Pixbuf.new(.rgb, 1, 8, @intCast(w), @intCast(h)) orelse return self.window.as(gtk.Widget).setVisible(1);
        const dst = pixbuf.getPixels();
        const rowstride: usize = @intCast(pixbuf.getRowstride());
        for (0..h) |y| @memcpy(dst[y * rowstride ..][0 .. w * 4], image.rgba[y * w * 4 ..][0 .. w * 4]);
        self.dropper = Dropper.show(self, pixbuf) catch {
            pixbuf.as(gobject.Object).unref();
            self.window.as(gtk.Widget).setVisible(1);
            return;
        };
    }

    fn onHexEdited(entry: *gtk.Editable, self: *ColorTool) callconv(.c) void {
        if (self.syncing) return;
        const c = pure.parseHex(std.mem.span(entry.getText())) orelse return;
        self.apply(c, false);
    }
};

/// The frozen screen, full screen, with a magnifier by the pointer; a click
/// takes the colour under it, Escape gives up.
const Dropper = struct {
    tool: *ColorTool,
    window: *gtk.Window,
    area: *gtk.DrawingArea,
    pixbuf: *gdkpixbuf.Pixbuf,
    x: f64 = 0,
    y: f64 = 0,

    const cells = 11;
    const cell = 10.0;

    fn show(tool: *ColorTool, pixbuf: *gdkpixbuf.Pixbuf) !*Dropper {
        const self = try tool.allocator.create(Dropper);
        self.* = .{ .tool = tool, .window = gtk.Window.new(), .area = gtk.DrawingArea.new(), .pixbuf = pixbuf };
        self.window.setTitle(common.tr("Pick a colour"));
        self.window.setDecorated(0);
        self.window.setChild(self.area.as(gtk.Widget));
        self.area.setDrawFunc(onDraw, self, null);
        self.area.as(gtk.Widget).setCursorFromName("crosshair");

        const motion = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.motion.connect(motion, *Dropper, &onMotion, self, .{});
        self.area.as(gtk.Widget).addController(motion.as(gtk.EventController));
        const click = gtk.GestureClick.new();
        _ = gtk.GestureClick.signals.pressed.connect(click, *Dropper, &onPressed, self, .{});
        self.area.as(gtk.Widget).addController(click.as(gtk.EventController));
        const keys = gtk.EventControllerKey.new();
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Dropper, &onKey, self, .{});
        self.window.as(gtk.Widget).addController(keys.as(gtk.EventController));
        // Closed by the keyboard shortcut or the window manager: the same as giving up.
        _ = gtk.Window.signals.close_request.connect(self.window, *Dropper, &onCloseRequest, self, .{});

        if (gdk.Display.getDefault()) |display| {
            if (display.getMonitors().getItem(0)) |item| {
                const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
                defer monitor.as(gobject.Object).unref();
                self.window.fullscreenOnMonitor(monitor);
            } else self.window.fullscreen();
        } else self.window.fullscreen();
        self.window.present();
        return self;
    }

    /// The pixel under widget position (x, y), clamped to the picture.
    fn pixelAt(self: *Dropper, x: f64, y: f64, width: f64, height: f64) pure.Rgb {
        const iw: f64 = @floatFromInt(self.pixbuf.getWidth());
        const ih: f64 = @floatFromInt(self.pixbuf.getHeight());
        const px: usize = @intFromFloat(std.math.clamp(@floor(x / width * iw), 0, iw - 1));
        const py: usize = @intFromFloat(std.math.clamp(@floor(y / height * ih), 0, ih - 1));
        const stride: usize = @intCast(self.pixbuf.getRowstride());
        const px_data = self.pixbuf.getPixels()[py * stride + px * 4 ..];
        return .{ .r = px_data[0], .g = px_data[1], .b = px_data[2] };
    }

    fn close(self: *Dropper, picked: ?pure.Rgb) void {
        const tool = self.tool;
        if (picked) |c| tool.apply(c, true);
        tool.dropper = null;
        self.window.destroy();
        self.pixbuf.as(gobject.Object).unref();
        tool.allocator.destroy(self);
        tool.window.as(gtk.Widget).setVisible(1);
        tool.window.as(gtk.Window).present();
    }

    fn onCloseRequest(_: *gtk.Window, self: *Dropper) callconv(.c) c_int {
        self.close(null);
        return 1;
    }

    fn onDraw(_: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Dropper = @ptrCast(@alignCast(data.?));
        const w: f64 = @floatFromInt(width);
        const h: f64 = @floatFromInt(height);
        cr.save();
        cr.scale(w / @as(f64, @floatFromInt(self.pixbuf.getWidth())), h / @as(f64, @floatFromInt(self.pixbuf.getHeight())));
        gdk.cairoSetSourcePixbuf(cr, self.pixbuf, 0, 0);
        cr.paint();
        cr.restore();

        // The magnifier sits down-right of the pointer, or up-left near the edge.
        const size = cells * cell;
        const ox = if (self.x + 24 + size > w) self.x - 24 - size else self.x + 24;
        const oy = if (self.y + 24 + size + 4 > h) self.y - 24 - size else self.y + 24;
        const half: f64 = (cells - 1) / 2;
        const iw: f64 = @floatFromInt(self.pixbuf.getWidth());
        const ih: f64 = @floatFromInt(self.pixbuf.getHeight());
        cr.setSourceRgb(0, 0, 0);
        cr.rectangle(ox - 2, oy - 2, size + 4, size + 4);
        cr.fill();
        for (0..cells) |j| for (0..cells) |i| {
            const dx = @as(f64, @floatFromInt(i)) - half;
            const dy = @as(f64, @floatFromInt(j)) - half;
            const c = self.pixelAt(self.x + dx * w / iw, self.y + dy * h / ih, w, h);
            cr.setSourceRgb(@as(f64, @floatFromInt(c.r)) / 255.0, @as(f64, @floatFromInt(c.g)) / 255.0, @as(f64, @floatFromInt(c.b)) / 255.0);
            cr.rectangle(ox + @as(f64, @floatFromInt(i)) * cell, oy + @as(f64, @floatFromInt(j)) * cell, cell, cell);
            cr.fill();
        };
        cr.setSourceRgb(1, 1, 1);
        cr.setLineWidth(2);
        cr.rectangle(ox + half * cell, oy + half * cell, cell, cell);
        cr.stroke();
    }

    fn onMotion(_: *gtk.EventControllerMotion, x: f64, y: f64, self: *Dropper) callconv(.c) void {
        self.x = x;
        self.y = y;
        self.area.as(gtk.Widget).queueDraw();
    }

    fn onPressed(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Dropper) callconv(.c) void {
        const w: f64 = @floatFromInt(self.area.as(gtk.Widget).getWidth());
        const h: f64 = @floatFromInt(self.area.as(gtk.Widget).getHeight());
        self.close(self.pixelAt(x, y, @max(w, 1), @max(h, 1)));
    }

    fn onKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, self: *Dropper) callconv(.c) c_int {
        if (keyval != gdk.KEY_Escape) return 0;
        self.close(null);
        return 1;
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{
        .name = "dkde-color",
        .summary = "Colour picker and mixer: sliders, hex, eye dropper",
        .options =
        \\Takes no operands or options. Mix a colour with the Red, Green and
        \\Blue sliders (0-255), type a hex code in the Hex box, or press
        \\"Pick from screen" and click any pixel (Esc gives up). The colour
        \\is shown as hex, rgb() and hsl(); each has a button that copies it
        \\to the clipboard.
        \\
        \\Hex accepts #3584e4, 3584E4 and the short form #35e, with or
        \\without the #; text that is not a colour is ignored. The RGB and
        \\HSL boxes only show the result. No transparency; nothing is saved
        \\between runs. The first colour is #3584e4.
        \\
        \\The eye dropper needs wlr-screencopy (Wayland) or X11 and uses the
        \\first screen only.
        \\
        \\Exit 0; 2 for an unknown option. See: man dkde-color
        ,
    });
    try common.runapp.run("org.dkde.color", ColorTool, init);
}

test {
    _ = @import("pure.zig");
}
