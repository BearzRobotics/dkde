// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-snip: screenshots (SPEC.md 5.6) through `wlr-screencopy-unstable-v1`.
//!
//! The whole output is captured first; for a region the picture is shown
//! frozen, full screen, and the user drags a rectangle on it. Scrolling capture
//! turns the wheel over the chosen region through a virtual pointer (Wayland) or
//! XTEST (X11) and stitches the pictures into one tall one.

const std = @import("std");
const cli = @import("cli");
const cairo = @import("cairo1");
const gdk = @import("gdk4");
const gdkpixbuf = @import("gdkpixbuf2");
const gdkwayland = @import("gdkwayland4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const wayland = @import("wayland");
const common = @import("common");

const pure = @import("pure.zig");
const annot = @import("annot.zig");
const editor = @import("editor.zig");

const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const wldesktop = @import("wldesktop");
const x11desktop = @import("x11desktop");
const gdkx11 = @import("gdkx114");


const log = std.log.scoped(.snip);

/// `gui` is the editor: the screen frozen, an area chosen and drawn on (the
/// default); the others are the older window and its buttons.
const Mode = enum { gui, full, region, scroll };

const App = struct {
    allocator: std.mem.Allocator,
    appearance: ?*common.style.Appearance = null,
    /// Capture right away: `--full` or `--region` on the command line.
    immediate: ?Mode,
    /// `--scroll-region x,y,w,h`: a scrolling capture of that region, no picker.
    preset_region: ?pure.Rect = null,
    /// `--delay SECONDS`: wait before capturing.
    delay: u32 = 0,
    /// `--area x,y,w,h`: the editor starts with this area chosen.
    preset_area: ?pure.Rect = null,
    /// The one window's state, until the window goes.
    snip: ?*Snip = null,

    /// Quitting leaves the windows standing: they are closed here, so that what
    /// goes with them is freed.
    fn closeWindows(self: *App) void {
        const snip = self.snip orelse return;
        if (snip.editor) |e| e.destroy();
        snip.editor = null;
        snip.window.as(gtk.Window).destroy();
    }

    fn activate(app: *gtk.Application, self: *App) callconv(.c) void {
        common.style.load(self.allocator) catch |err|
            std.log.warn("stylesheet not loaded: {s}", .{@errorName(err)});
        self.appearance = common.style.Appearance.create(self.allocator) catch null;
        const snip = Snip.create(self.allocator, app) catch |err| {
            std.log.err("cannot start: {s}", .{@errorName(err)});
            return;
        };
        self.snip = snip;
        snip.slot = &self.snip;
        snip.preset_region = self.preset_region;
        snip.preset_area = self.preset_area;
        snip.delay.setValue(@floatFromInt(self.delay));
        if (self.immediate) |mode| snip.begin(mode) else snip.window.as(gtk.Window).present();
    }
};

const Snip = struct {
    allocator: std.mem.Allocator,
    window: *gtk.ApplicationWindow,
    preview: *gtk.Picture,
    status: *gtk.Label,
    delay: *gtk.SpinButton,
    close_hooked: bool = false,
    lingering: bool = false,

    registry: ?*wl.Registry = null,
    /// Screenshots go through the shared desktop API.
    desktop: common.desktop.Desktop = .{},
    vptr_manager: ?*zwlr.VirtualPointerManagerV1 = null,
    seat: ?*wl.Seat = null,
    /// On X11 the wheel is turned through XTEST.
    x11_pointer: ?x11desktop.pointer.Pointer = null,
    /// While a scrolling capture runs: frames go to the job, not to the picker.
    scroll: ?*ScrollJob = null,

    mode: Mode = .full,
    preset_region: ?pure.Rect = null,
    preset_area: ?pure.Rect = null,
    picker: ?*Picker = null,
    editor: ?*editor.Editor = null,
    /// Where the program keeps its hold on this, cleared when the window goes.
    slot: ?*?*Snip = null,
    /// Started by the editor (the default): the result is a notification, not a window.
    gui: bool = false,

    fn create(allocator: std.mem.Allocator, app: *gtk.Application) !*Snip {
        const display = gdk.Display.getDefault() orelse return error.NoDisplay;
        const wayland_display = gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(display)), gdkwayland.WaylandDisplay.getGObjectType()) != 0;
        if (!wayland_display and gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(display)), gdkx11.X11Display.getGObjectType()) == 0) return error.NotWayland;

        const self = try allocator.create(Snip);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .window = gtk.ApplicationWindow.new(app),
            .preview = gtk.Picture.new(),
            .status = gtk.Label.new(common.tr("Choose what to capture")),
            .delay = gtk.SpinButton.newWithRange(0, 60, 1),
        };
        if (!wayland_display) {
            self.desktop = x11desktop.X11.create(allocator, ignoreChange, ignoreChange, self, null);
            self.x11_pointer = x11desktop.pointer.Pointer.open();
            if (!self.desktop.has(.screenshot_output)) log.warn("cannot capture the X screen", .{});
        } else {
            const wl_display: *wl.Display = @ptrCast(gdkwayland.WaylandDisplay.getWlDisplay(@ptrCast(display)) orelse return error.NoDisplay);
            self.registry = try wl_display.getRegistry();
            self.registry.?.setListener(*Snip, registryEvent, self);
            _ = wl_display.roundtrip();
            self.desktop = wldesktop.Wayland.create(allocator, wl_display, .{ .windows = false, .workspaces = false, .outputs = false }, .{ .data = self });
            if (!self.desktop.has(.screenshot_output)) log.warn("the compositor does not offer wlr-screencopy", .{});
        }

        const window = self.window;
        window.as(gtk.Window).setTitle(common.tr("Screenshot"));
        window.as(gtk.Window).setDefaultSize(520, 420);
        window.as(gtk.Widget).addCssClass("dkde");

        _ = common.header.create(window.as(gtk.Window), "applets-screenshooter", true);

        const mb = common.menubar;
        const menus = [_]mb.Menu{
            .{ .label = "_File", .entries = &.{
                mb.item(common.tr("_Full Screen"), "full", "Print"),
                mb.item(common.tr("_Region…"), "region", "<Shift>Print"),
                mb.item(common.tr("_Scrolling Region…"), "scroll", null),
                .separator,
                mb.item(common.tr("_Close"), "close", "<Control>w"),
            } },
        };
        const menu_bar = mb.build(app, window, &menus, Snip, onMenuAction, self);

        // Capture buttons and the delay sit in a toolbar row under the menu.
        const tools = gtk.Box.new(.horizontal, 8);
        tools.as(gtk.Widget).setMarginTop(8);
        tools.as(gtk.Widget).setMarginBottom(4);
        tools.as(gtk.Widget).setMarginStart(8);
        tools.as(gtk.Widget).setMarginEnd(8);
        const full = gtk.Button.newWithLabel(common.tr("Full screen"));
        _ = gtk.Button.signals.clicked.connect(full, *Snip, &onFull, self, .{});
        const region = gtk.Button.newWithLabel(common.tr("Region"));
        _ = gtk.Button.signals.clicked.connect(region, *Snip, &onRegion, self, .{});
        tools.append(full.as(gtk.Widget));
        tools.append(region.as(gtk.Widget));
        const scrolling = gtk.Button.newWithLabel(common.tr("Scrolling"));
        scrolling.as(gtk.Widget).setTooltipText(common.tr("Pick a region; the page is scrolled and stitched into one tall picture"));
        _ = gtk.Button.signals.clicked.connect(scrolling, *Snip, &onScrolling, self, .{});
        tools.append(scrolling.as(gtk.Widget));
        const spacer = gtk.Box.new(.horizontal, 0);
        spacer.as(gtk.Widget).setHexpand(1);
        tools.append(spacer.as(gtk.Widget));
        tools.append(gtk.Label.new(common.tr("Delay (s)")).as(gtk.Widget));
        tools.append(self.delay.as(gtk.Widget));

        self.preview.setContentFit(.contain);
        self.preview.as(gtk.Widget).setVexpand(1);
        self.status.setWrap(1);
        common.widgets.margins(self.status.as(gtk.Widget), 8);
        const root = gtk.Box.new(.vertical, 0);
        root.append(menu_bar.as(gtk.Widget));
        root.append(tools.as(gtk.Widget));
        root.append(self.preview.as(gtk.Widget));
        root.append(self.status.as(gtk.Widget));
        window.as(gtk.Window).setChild(root.as(gtk.Widget));

        const keys = gtk.EventControllerKey.new();
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Snip, &onKey, self, .{});
        window.as(gtk.Widget).addController(keys.as(gtk.EventController));
        _ = gtk.Widget.signals.destroy.connect(window, *Snip, &onDestroy, self, .{});
        return self;
    }

    fn onDestroy(_: *gtk.ApplicationWindow, self: *Snip) callconv(.c) void {
        self.desktop.destroy();
        if (self.x11_pointer) |p| p.close();
        if (self.registry) |r| r.destroy();
        if (self.slot) |slot| slot.* = null;
        self.allocator.destroy(self);
    }

    fn ignoreChange(_: *anyopaque) void {}

    fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, self: *Snip) void {
        switch (event) {
            .global => |g| {
                const name = std.mem.span(g.interface);
                if (std.mem.eql(u8, name, std.mem.span(zwlr.VirtualPointerManagerV1.interface.name))) {
                    self.vptr_manager = registry.bind(g.name, zwlr.VirtualPointerManagerV1, @min(g.version, 2)) catch null;
                } else if (std.mem.eql(u8, name, std.mem.span(wl.Seat.interface.name))) {
                    if (self.seat == null) self.seat = registry.bind(g.name, wl.Seat, 1) catch null;
                }
            },
            .global_remove => {},
        }
    }

    fn onMenuAction(self: *Snip, action: []const u8) void {
        if (std.mem.eql(u8, action, "full")) return self.begin(.full);
        if (std.mem.eql(u8, action, "region")) return self.begin(.region);
        if (std.mem.eql(u8, action, "scroll")) return self.begin(.scroll);
        if (std.mem.eql(u8, action, "close")) self.window.as(gtk.Window).close();
    }

    fn onFull(_: *gtk.Button, self: *Snip) callconv(.c) void {
        self.begin(.full);
    }

    fn onScrolling(_: *gtk.Button, self: *Snip) callconv(.c) void {
        self.begin(.scroll);
    }

    fn onRegion(_: *gtk.Button, self: *Snip) callconv(.c) void {
        self.begin(.region);
    }

    fn onKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, self: *Snip) callconv(.c) c_int {
        if (keyval == gdk.KEY_Escape) {
            self.window.as(gtk.Window).close();
            return 1;
        }
        return 0;
    }

    // ---- capture ---------------------------------------------------------------

    /// Hides the window (so it is not in the picture), waits the delay, then captures.
    fn begin(self: *Snip, mode: Mode) void {
        if (!self.desktop.has(.screenshot_output)) {
            self.fail(common.tr("This compositor does not support screen capture (wlr-screencopy)."));
            return;
        }
        self.mode = mode;
        self.gui = mode == .gui;
        const seconds: u32 = @intCast(@max(0, self.delay.getValueAsInt()));
        self.window.as(gtk.Widget).setVisible(0);
        // A little extra so the compositor has really removed our window.
        _ = glib.timeoutAdd(seconds * 1000 + 300, onCaptureTimer, self);
    }

    fn onCaptureTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Snip = @ptrCast(@alignCast(data.?));
        self.captureNow();
        return 0;
    }

    fn captureNow(self: *Snip) void {
        self.desktop.capture(self.allocator, .primary, onCaptured, self);
    }

    /// The captured image becomes a pixbuf for the picker, editor or file.
    fn onCaptured(ctx: ?*anyopaque, result: common.desktop.Error!common.desktop.Image) void {
        const self: *Snip = @ptrCast(@alignCast(ctx.?));
        if (result) |_| {} else |_| {
            // A scrolling capture under way gives up its pointer and rows.
            if (self.scroll) |job| job.abandon();
        }
        const image = result catch |err| return self.fail(switch (err) {
            error.BadFormat => common.tr("The compositor used a pixel format dkde-snip cannot read."),
            error.OutOfMemory => common.tr("Out of memory"),
            error.Unsupported => common.tr("This compositor does not support screen capture (wlr-screencopy)."),
            error.CaptureFailed => common.tr("The compositor refused the capture."),
        });
        defer image.deinit(self.allocator);
        const w: usize = image.width;
        const h: usize = image.height;
        const pixbuf = gdkpixbuf.Pixbuf.new(.rgb, 1, 8, @intCast(w), @intCast(h)) orelse return self.fail(common.tr("Out of memory"));
        const dst = pixbuf.getPixels();
        const rowstride: usize = @intCast(pixbuf.getRowstride());
        for (0..h) |y| @memcpy(dst[y * rowstride ..][0 .. w * 4], image.rgba[y * w * 4 ..][0 .. w * 4]);
        self.captured(pixbuf);
    }

    fn fail(self: *Snip, message: [:0]const u8) void {
        self.window.as(gtk.Widget).setVisible(1);
        self.status.setText(message);
        self.window.as(gtk.Window).present();
    }

    /// A finished capture: crop it if needed, then save, copy and show it.
    fn captured(self: *Snip, full: *gdkpixbuf.Pixbuf) void {
        // X11 gives one picture of all the screens together. Where it is to be
        // shown to choose from, only the screen it is shown on is kept.
        const choosing = (self.mode == .gui or self.mode == .region) and self.preset_area == null and self.scroll == null;
        const pixbuf = if (choosing and glib.getenv("WAYLAND_DISPLAY") == null) firstScreenOnly(full) else full;
        if (self.scroll) |job| return job.onFrame(pixbuf);
        if (self.mode == .gui) {
            self.editor = editor.Editor.show(self.allocator, .{
                .ctx = self,
                .copy = editorCopy,
                .save = editorSave,
                .scroll = editorScroll,
                .cancel = editorCancel,
            }, pixbuf, if (self.preset_area) |r| annot.RectF{ .x = @floatFromInt(r.x), .y = @floatFromInt(r.y), .w = @floatFromInt(r.w), .h = @floatFromInt(r.h) } else null) catch {
                pixbuf.as(gobject.Object).unref();
                return self.fail(common.tr("Could not show the screenshot editor."));
            };
            return;
        }
        if (self.mode == .scroll) {
            if (self.preset_region) |rect| {
                const out_w = pixbuf.getWidth();
                const out_h = pixbuf.getHeight();
                pixbuf.as(gobject.Object).unref();
                return ScrollJob.start(self, rect, out_w, out_h);
            }
        }
        if (self.mode == .region or self.mode == .scroll) {
            self.picker = Picker.show(self, pixbuf) catch {
                pixbuf.as(gobject.Object).unref();
                return self.fail(common.tr("Could not show the region selector."));
            };
            return;
        }
        self.finish(pixbuf);
    }

    /// Whether the editor started this capture (there is no window to show the result in).
    fn guiMode(self: *Snip) bool {
        return self.gui;
    }

    /// A scrolling capture from the editor: saved, copied, announced.
    fn finishGui(self: *Snip, pixbuf: *gdkpixbuf.Pixbuf) void {
        defer pixbuf.as(gobject.Object).unref();
        const texture = gdk.Texture.newForPixbuf(pixbuf);
        defer texture.as(gobject.Object).unref();
        self.saveAndCopy(texture);
    }

    /// Takes ownership of `pixbuf`.
    fn finish(self: *Snip, pixbuf: *gdkpixbuf.Pixbuf) void {
        defer pixbuf.as(gobject.Object).unref();
        const texture = gdk.Texture.newForPixbuf(pixbuf);
        defer texture.as(gobject.Object).unref();

        self.window.as(gtk.Widget).setVisible(1);
        self.preview.setPaintable(texture.as(gdk.Paintable));
        self.window.as(gtk.Window).present();

        // Always copy, so a screenshot can be pasted even if saving fails.
        gdk.Display.getDefault().?.getClipboard().setTexture(texture);
        // Closing this window must not take the clipboard picture with it (on Wayland only the program that
        // copied it can give it out): the program stays, without a window, as after the editor's Copy.
        if (!self.close_hooked) {
            self.close_hooked = true;
            _ = gtk.Window.signals.close_request.connect(self.window.as(gtk.Window), *Snip, &onWindowClose, self, .{});
        }

        const dir = self.screenshotDir() orelse return self.fail(common.tr("Cannot create the Screenshots folder."));
        defer self.allocator.free(dir);
        // Nothing saved is said, not left for the person to find out (the picture is on the clipboard).
        const now = glib.DateTime.newNowLocal() orelse return self.fail(common.tr("Could not save the screenshot."));
        defer now.unref();
        var name_buf: [96]u8 = undefined;
        const name = pure.fileName(&name_buf, now.getYear(), now.getMonth(), now.getDayOfMonth(), now.getHour(), now.getMinute(), now.getSecond());
        const path = freeName(self.allocator, dir, name) orelse return self.fail(common.tr("Could not save the screenshot."));
        defer self.allocator.free(path);

        self.savePng(texture, path, .window);
    }

    /// Writes the picture as a PNG on a thread of its own (a large or stitched one takes seconds to encode, and
    /// the window must go on drawing); `pngSaved` reports what happened, on the window's thread.
    fn savePng(self: *Snip, texture: *gdk.Texture, path: [:0]const u8, kind: PngJob.Kind) void {
        const job = self.allocator.create(PngJob) catch return self.pngSavedHere(texture, path, kind);
        job.* = .{
            .snip = self,
            .texture = texture,
            .path = self.allocator.dupeSentinel(u8, path, 0) catch {
                self.allocator.destroy(job);
                return self.pngSavedHere(texture, path, kind);
            },
            .kind = kind,
        };
        _ = texture.as(gobject.Object).ref();
        const thread = std.Thread.spawn(.{}, pngThread, .{job}) catch {
            pngThread(job);
            return;
        };
        thread.detach();
    }

    /// No memory or no thread for a job: the old way, on this thread.
    fn pngSavedHere(self: *Snip, texture: *gdk.Texture, path: [:0]const u8, kind: PngJob.Kind) void {
        const ok = writePng(texture, path);
        self.pngSaved(path, kind, ok);
    }

    const PngJob = struct {
        const Kind = enum { window, background };
        snip: *Snip,
        texture: *gdk.Texture,
        path: [:0]u8,
        kind: Kind,
        ok: bool = false,
    };

    fn pngThread(job: *PngJob) void {
        job.ok = writePng(job.texture, job.path);
        _ = glib.idleAdd(&pngDone, job);
    }

    fn pngDone(data: ?*anyopaque) callconv(.c) c_int {
        const job: *PngJob = @ptrCast(@alignCast(data.?));
        const snip = job.snip;
        defer {
            job.texture.as(gobject.Object).unref();
            snip.allocator.free(job.path);
            snip.allocator.destroy(job);
        }
        snip.pngSaved(job.path, job.kind, job.ok);
        return 0;
    }

    fn pngSaved(self: *Snip, path: [:0]const u8, kind: PngJob.Kind, ok: bool) void {
        switch (kind) {
            .window => {
                if (!ok) return self.fail(common.tr("Could not save the screenshot."));
                var buf: [768]u8 = undefined;
                self.status.setText(std.fmt.bufPrintSentinel(&buf, "Saved to {s} and copied to the clipboard.", .{path}, 0) catch "Saved.");
            },
            .background => {
                if (!ok) {
                    common.notify.send(common.tr("Screenshot not saved"), common.tr("The file could not be written. The picture is on the clipboard."), "dialog-warning");
                } else {
                    var buf: [768]u8 = undefined;
                    const body = std.fmt.bufPrintSentinel(&buf, "{s}\nAlso on the clipboard.", .{path}, 0) catch "Saved.";
                    common.notify.send(common.tr("Screenshot saved"), body, "applets-screenshooter");
                }
                self.lingerForClipboard();
            },
        }
    }

    // ---- what the editor asks for ---------------------------------------------------

    fn fromCtx(ctx: *anyopaque) *Snip {
        return @ptrCast(@alignCast(ctx));
    }

    fn editorCopy(ctx: *anyopaque, texture: *gdk.Texture) void {
        const self = fromCtx(ctx);
        self.editor = null;
        defer texture.as(gobject.Object).unref();
        gdk.Display.getDefault().?.getClipboard().setTexture(texture);
        common.notify.send(common.tr("Screenshot copied"), common.tr("It is on the clipboard."), "applets-screenshooter");
        self.lingerForClipboard();
    }

    fn editorSave(ctx: *anyopaque, texture: *gdk.Texture) void {
        const self = fromCtx(ctx);
        self.editor = null;
        defer texture.as(gobject.Object).unref();
        self.saveAndCopy(texture);
    }

    fn editorScroll(ctx: *anyopaque, rect: annot.RectI, out_w: i32, out_h: i32) void {
        const self = fromCtx(ctx);
        self.editor = null;
        // The editor's window is gone; the page behind it is scrolled and stitched.
        ScrollJob.start(self, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h }, out_w, out_h);
    }

    fn editorCancel(ctx: *anyopaque) void {
        const self = fromCtx(ctx);
        self.editor = null;
        self.quit();
    }

    fn quit(self: *Snip) void {
        if (self.window.as(gtk.Window).getApplication()) |app| app.as(gio.Application).quit();
    }

    /// Saves the picture in the Screenshots folder, puts it on the clipboard and
    /// says so with a notification. Used when no window shows the result.
    fn saveAndCopy(self: *Snip, texture: *gdk.Texture) void {
        gdk.Display.getDefault().?.getClipboard().setTexture(texture);
        const dir = self.screenshotDir() orelse {
            common.notify.send(common.tr("Screenshot not saved"), common.tr("The Screenshots folder could not be made. The picture is on the clipboard."), "dialog-warning");
            return self.lingerForClipboard();
        };
        defer self.allocator.free(dir);
        const unsaved_title = common.tr("Screenshot not saved");
        const unsaved_body = common.tr("The file could not be written. The picture is on the clipboard.");
        const now = glib.DateTime.newNowLocal() orelse {
            common.notify.send(unsaved_title, unsaved_body, "dialog-warning");
            return self.lingerForClipboard();
        };
        defer now.unref();
        var name_buf: [96]u8 = undefined;
        const name = pure.fileName(&name_buf, now.getYear(), now.getMonth(), now.getDayOfMonth(), now.getHour(), now.getMinute(), now.getSecond());
        const path = freeName(self.allocator, dir, name) orelse {
            common.notify.send(unsaved_title, unsaved_body, "dialog-warning");
            return self.lingerForClipboard();
        };
        defer self.allocator.free(path);
        self.savePng(texture, path, .background);
    }

    /// On Wayland the clipboard holds a picture only while this program runs,
    /// so after a copy it stays, with no window, until something else is
    /// copied (or half an hour has passed), then exits.
    fn lingerForClipboard(self: *Snip) void {
        self.lingering = true;
        const app = self.window.as(gtk.Window).getApplication() orelse return;
        const clipboard = gdk.Display.getDefault().?.getClipboard();
        _ = gdk.Clipboard.signals.changed.connect(clipboard, *Snip, &onClipboardChanged, self, .{});
        _ = glib.timeoutAddSeconds(30 * 60, onLingerTimeout, self);
        _ = app.as(gio.Application).hold();
        // The hold keeps the program alive. The window is only hidden: destroying
        // it would free `self`, which the caller and the handlers above still use.
        self.window.as(gtk.Widget).setVisible(0);
    }

    fn onWindowClose(_: *gtk.Window, self: *Snip) callconv(.c) c_int {
        // Only when something was copied here; with the editor open this window is not the one closing.
        if (self.lingering) return 0;
        self.lingerForClipboard();
        return 1;
    }

    fn onClipboardChanged(clipboard: *gdk.Clipboard, self: *Snip) callconv(.c) void {
        // Our own copy raised this signal too; quit only when it is someone else's.
        if (clipboard.isLocal() == 0) self.quitApp();
    }

    fn onLingerTimeout(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Snip = @ptrCast(@alignCast(data.?));
        self.quitApp();
        return 0;
    }

    fn quitApp(_: *Snip) void {
        if (gio.Application.getDefault()) |app| app.quit();
    }

    fn screenshotDir(self: *Snip) ?[:0]u8 {
        const pictures = glib.getUserSpecialDir(.directory_pictures) orelse glib.getHomeDir();
        var setting: []u8 = &.{};
        if (common.Config.load(self.allocator, "snip.toml")) |loaded| {
            var cfg = loaded;
            defer cfg.deinit();
            setting = cfg.getString(self.allocator, "snip", "save-folder", "") catch &.{};
        } else |_| {}
        defer if (setting.len > 0) self.allocator.free(setting);
        const plain = pure.screenshotFolder(self.allocator, setting, std.mem.span(glib.getHomeDir()), std.mem.span(pictures)) catch return null;
        defer self.allocator.free(plain);
        const dir = self.allocator.dupeSentinel(u8, plain, 0) catch return null;
        if (glib.mkdirWithParents(dir, 0o700) != 0) {
            self.allocator.free(dir);
            return null;
        }
        return dir;
    }
};

/// What turns the wheel for a scrolling capture: a Wayland virtual pointer or the X server's XTEST.
const Wheel = union(enum) {
    wl: *zwlr.VirtualPointerV1,
    x11: x11desktop.pointer.Pointer,

    fn now() u32 {
        return @truncate(@as(u64, @intCast(glib.getMonotonicTime())) / 1000);
    }

    fn moveTo(self: Wheel, x: i32, y: i32, out_w: i32, out_h: i32) void {
        switch (self) {
            .wl => |p| {
                // A virtual pointer's place is taken across all the screens,
                // while (x, y) is a place in the picture of the first.
                const at = acrossScreens(x, y, out_w, out_h);
                p.motionAbsolute(now(), at[0], at[1], at[2], at[3]);
                p.frame();
            },
            .x11 => |p| p.moveTo(x, y),
        }
    }

    fn down(self: Wheel) void {
        switch (self) {
            .wl => |p| {
                p.axisSource(.wheel);
                p.axis(now(), .vertical_scroll, .fromInt(15));
                p.axisDiscrete(now(), .vertical_scroll, .fromInt(15), 1);
                p.frame();
            },
            .x11 => |p| p.wheelDown(),
        }
    }

    /// The X connection belongs to the program; a virtual pointer to the job.
    fn release(self: Wheel) void {
        switch (self) {
            .wl => |p| p.destroy(),
            .x11 => {},
        }
    }
};

/// A scrolling capture: scroll the page under the region with a virtual
/// pointer, capture after each step, and stitch the new rows onto the end.
const ScrollJob = struct {
    snip: *Snip,
    rect: pure.Rect,
    out_w: i32,
    out_h: i32,
    pointer: Wheel,
    /// The stitched picture so far, tightly packed RGBA rows.
    stitched: std.ArrayList(u8) = .empty,
    /// The previous frame's crop, for finding how far the page moved.
    prev: []u8 = &.{},
    frames: usize = 0,
    /// Consecutive frames in which nothing moved: a few are tolerated, since
    /// a browser can swallow the first wheel event.
    stalls: usize = 0,
    nudge: bool = false,

    const max_frames = 150;
    /// GTK's texture limit; a taller picture could not be saved.
    const max_rows: usize = 16000;
    /// And what the stitched picture may take in all: a wide region at the row limit would be gigabytes.
    const max_bytes: usize = 256 << 20;
    const settle_ms = 450;

    fn start(snip: *Snip, rect: pure.Rect, out_w: i32, out_h: i32) void {
        const wheel: Wheel = if (snip.x11_pointer) |p| .{ .x11 = p } else blk: {
            const manager = snip.vptr_manager orelse return snip.fail(common.tr("This compositor does not allow scrolling windows for you (wlr-virtual-pointer is missing)."));
            const seat = snip.seat orelse return snip.fail(common.tr("No input seat found."));
            break :blk .{ .wl = manager.createVirtualPointer(seat) catch return snip.fail(common.tr("Could not create the virtual pointer.")) };
        };
        const job = snip.allocator.create(ScrollJob) catch {
            wheel.release();
            return snip.fail("Out of memory");
        };
        job.* = .{ .snip = snip, .rect = rect, .out_w = out_w, .out_h = out_h, .pointer = wheel };
        snip.scroll = job;
        // A moment to let programs notice the new pointer before it moves; then it is put over the region so
        // the wheel reaches that window.
        _ = glib.timeoutAdd(300, onParkTimer, job);
    }

    fn onParkTimer(data: ?*anyopaque) callconv(.c) c_int {
        const job: *ScrollJob = @ptrCast(@alignCast(data.?));
        job.pointer.moveTo(job.rect.x + @divTrunc(job.rect.w, 2), job.rect.y + @divTrunc(job.rect.h, 2), job.out_w, job.out_h);
        _ = glib.timeoutAdd(400, onCaptureTimer, job);
        return 0;
    }

    fn onCaptureTimer(data: ?*anyopaque) callconv(.c) c_int {
        const job: *ScrollJob = @ptrCast(@alignCast(data.?));
        job.snip.captureNow();
        return 0;
    }

    /// One wheel notch down. The pointer is nudged by a pixel first so the
    /// window under it has certainly seen it move, and both the continuous
    /// and the notch form of the event are sent because clients differ in
    /// which they listen to.
    fn scrollOnce(self: *ScrollJob) void {
        const cx = self.rect.x + @divTrunc(self.rect.w, 2);
        const cy = self.rect.y + @divTrunc(self.rect.h, 2);
        self.nudge = !self.nudge;
        self.pointer.moveTo(cx + @intFromBool(self.nudge), cy, self.out_w, self.out_h);
        self.pointer.down();
    }

    /// The region of a full-screen frame as tightly packed RGBA.
    fn crop(self: *ScrollJob, pixbuf: *gdkpixbuf.Pixbuf) ?[]u8 {
        // A region given on the command line, or a screen that has changed size
        // since, may reach outside the picture.
        if (self.rect.x < 0 or self.rect.y < 0 or self.rect.w < 1 or self.rect.h < 1 or
            @as(i64, self.rect.x) + self.rect.w > pixbuf.getWidth() or @as(i64, self.rect.y) + self.rect.h > pixbuf.getHeight()) return null;
        const w: usize = @intCast(self.rect.w);
        const h: usize = @intCast(self.rect.h);
        const out = self.snip.allocator.alloc(u8, w * h * 4) catch return null;
        const pixels = pixbuf.getPixels();
        const stride: usize = @intCast(pixbuf.getRowstride());
        const channels: usize = @intCast(pixbuf.getNChannels());
        for (0..h) |row| {
            const src = (@as(usize, @intCast(self.rect.y)) + row) * stride + @as(usize, @intCast(self.rect.x)) * channels;
            for (0..w) |col| {
                const px = pixels[src + col * channels ..][0..channels];
                const dst = out[(row * w + col) * 4 ..][0..4];
                dst[0] = px[0];
                dst[1] = px[1];
                dst[2] = px[2];
                dst[3] = 255;
            }
        }
        return out;
    }

    fn onFrame(self: *ScrollJob, pixbuf: *gdkpixbuf.Pixbuf) void {
        const a = self.snip.allocator;
        defer pixbuf.as(gobject.Object).unref();
        const cur = self.crop(pixbuf) orelse return self.finish();
        const w: usize = @intCast(self.rect.w);
        const h: usize = @intCast(self.rect.h);
        self.frames += 1;

        if (self.prev.len == 0) {
            self.stitched.appendSlice(a, cur) catch {
                a.free(cur);
                return self.finish();
            };
            self.prev = cur;
        } else {
            const verdict = pure.findScroll(a, self.prev, cur, w, h) catch {
                a.free(cur);
                return self.finish();
            };
            switch (verdict) {
                // Nothing moved. Maybe the event was swallowed; try a few
                // times before deciding this is the end of the page.
                .same => {
                    a.free(cur);
                    self.stalls += 1;
                    if (self.stalls > 3) return self.finish();
                    self.scrollOnce();
                    _ = glib.timeoutAdd(settle_ms + 300, onCaptureTimer, self);
                    return;
                },
                .unknown => {
                    if (glib.getenv("DKDE_SNIP_DEBUG_DIR")) |dir| {
                        saveDebug(a, std.mem.span(dir), "prev.png", self.prev, w, h);
                        saveDebug(a, std.mem.span(dir), "cur.png", cur, w, h);
                    }
                    a.free(cur);
                    // Probably caught mid-animation: wait and look again
                    // (without scrolling) before giving up.
                    self.stalls += 1;
                    if (self.stalls > 4) return self.finish();
                    _ = glib.timeoutAdd(settle_ms + 400, onCaptureTimer, self);
                    return;
                },
                .moved => |d| {
                    self.stalls = 0;
                    // The last `d` rows of the new frame are the new content.
                    self.stitched.appendSlice(a, cur[(h - d) * w * 4 ..]) catch {
                        a.free(cur);
                        return self.finish();
                    };
                    a.free(self.prev);
                    self.prev = cur;
                },
            }
        }

        if (self.frames >= max_frames or self.stitched.items.len / (w * 4) >= max_rows or self.stitched.items.len >= max_bytes) return self.finish();
        self.scrollOnce();
        _ = glib.timeoutAdd(settle_ms, onCaptureTimer, self);
    }

    /// Debug aid: writes a crop to `<dir>/<name>` (set DKDE_SNIP_DEBUG_DIR).
    fn saveDebug(a: std.mem.Allocator, dir: []const u8, name: []const u8, rgba: []const u8, w: usize, h: usize) void {
        const pb = gdkpixbuf.Pixbuf.new(.rgb, 1, 8, @intCast(w), @intCast(h)) orelse return;
        defer pb.as(gobject.Object).unref();
        const dst = pb.getPixels();
        const stride: usize = @intCast(pb.getRowstride());
        for (0..h) |r| @memcpy(dst[r * stride ..][0 .. w * 4], rgba[r * w * 4 ..][0 .. w * 4]);
        const path = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0) catch return;
        defer a.free(path);
        const texture = gdk.Texture.newForPixbuf(pb);
        defer texture.as(gobject.Object).unref();
        _ = texture.saveToPng(path);
    }

    /// Ends the job with no picture.
    fn abandon(self: *ScrollJob) void {
        const snip = self.snip;
        self.pointer.release();
        self.stitched.deinit(snip.allocator);
        if (self.prev.len > 0) snip.allocator.free(self.prev);
        snip.scroll = null;
        snip.allocator.destroy(self);
    }

    /// Builds the picture from the stitched rows and hands it back.
    fn finish(self: *ScrollJob) void {
        const snip = self.snip;
        const a = snip.allocator;
        const w: usize = @intCast(self.rect.w);
        const rows = pure.stitchedRows(self.stitched.items.len, w, max_rows);
        // Nothing was stitched (the region lay outside the screen): no picture,
        // not one row of whatever the heap held.
        if (rows == 0) {
            self.abandon();
            return snip.fail(common.tr("Nothing could be captured from that region."));
        }
        const pixbuf = gdkpixbuf.Pixbuf.new(.rgb, 1, 8, @intCast(w), @intCast(rows));
        if (pixbuf) |pb| {
            const dst = pb.getPixels();
            const stride: usize = @intCast(pb.getRowstride());
            for (0..rows) |r| @memcpy(dst[r * stride ..][0 .. w * 4], self.stitched.items[r * w * 4 ..][0 .. w * 4]);
        }
        self.pointer.release();
        self.stitched.deinit(a);
        if (self.prev.len > 0) a.free(self.prev);
        snip.scroll = null;
        a.destroy(self);
        if (pixbuf) |pb| {
            if (snip.guiMode()) return snip.finishGui(pb);
            snip.finish(pb);
        } else snip.fail(common.tr("Out of memory"));
    }
};

/// Full-screen overlay showing the frozen capture, with a draggable rectangle.
const Picker = struct {
    snip: *Snip,
    window: *gtk.Window,
    area: *gtk.DrawingArea,
    pixbuf: *gdkpixbuf.Pixbuf,
    start_x: f64 = 0,
    start_y: f64 = 0,
    end_x: f64 = 0,
    end_y: f64 = 0,
    dragging: bool = false,
    /// Set as the window is destroyed: destroying it can end a drag still held, and that must not close the picker twice.
    closing: bool = false,

    fn show(snip: *Snip, pixbuf: *gdkpixbuf.Pixbuf) !*Picker {
        const self = try snip.allocator.create(Picker);
        self.* = .{ .snip = snip, .window = gtk.Window.new(), .area = gtk.DrawingArea.new(), .pixbuf = pixbuf };

        self.window.setTitle(common.tr("Select a region"));
        self.window.setDecorated(0);
        self.window.setChild(self.area.as(gtk.Widget));
        self.area.setDrawFunc(onDraw, self, null);
        self.area.as(gtk.Widget).setCursorFromName("crosshair");

        const drag = gtk.GestureDrag.new();
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Picker, &onBegin, self, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Picker, &onUpdate, self, .{});
        _ = gtk.GestureDrag.signals.drag_end.connect(drag, *Picker, &onEnd, self, .{});
        self.area.as(gtk.Widget).addController(drag.as(gtk.EventController));

        const keys = gtk.EventControllerKey.new();
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Picker, &onKey, self, .{});
        self.window.as(gtk.Widget).addController(keys.as(gtk.EventController));

        editor.fullscreenOnCaptured(self.window);
        self.window.present();
        return self;
    }

    fn close(self: *Picker, cropped: ?*gdkpixbuf.Pixbuf) void {
        const snip = self.snip;
        self.closing = true;
        self.window.destroy();
        snip.picker = null;
        snip.allocator.destroy(self);
        if (cropped) |c| snip.finish(c) else snip.fail(common.tr("Capture cancelled."));
    }

    fn onDraw(_: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *Picker = @ptrCast(@alignCast(data.?));
        const image_w: f64 = @floatFromInt(self.pixbuf.getWidth());
        const image_h: f64 = @floatFromInt(self.pixbuf.getHeight());
        const sx = @as(f64, @floatFromInt(width)) / image_w;
        const sy = @as(f64, @floatFromInt(height)) / image_h;

        cr.save();
        cr.scale(sx, sy);
        gdk.cairoSetSourcePixbuf(cr, self.pixbuf, 0, 0);
        cr.paint();
        cr.restore();

        // Dim everything, then show the selection at full brightness.
        cr.setSourceRgba(0, 0, 0, 0.45);
        cr.paint();
        if (!self.dragging and self.start_x == self.end_x) return;
        const r = pure.normalize(self.start_x, self.start_y, self.end_x, self.end_y);
        cr.save();
        cr.rectangle(@floatFromInt(r.x), @floatFromInt(r.y), @floatFromInt(r.w), @floatFromInt(r.h));
        cr.clip();
        cr.scale(sx, sy);
        gdk.cairoSetSourcePixbuf(cr, self.pixbuf, 0, 0);
        cr.paint();
        cr.restore();
        cr.setSourceRgb(1, 1, 1);
        cr.setLineWidth(1);
        cr.rectangle(@as(f64, @floatFromInt(r.x)) + 0.5, @as(f64, @floatFromInt(r.y)) + 0.5, @floatFromInt(r.w), @floatFromInt(r.h));
        cr.stroke();
    }

    fn onBegin(_: *gtk.GestureDrag, x: f64, y: f64, self: *Picker) callconv(.c) void {
        if (self.closing) return;
        self.start_x = x;
        self.start_y = y;
        self.end_x = x;
        self.end_y = y;
        self.dragging = true;
        self.area.as(gtk.Widget).queueDraw();
    }

    fn onUpdate(_: *gtk.GestureDrag, dx: f64, dy: f64, self: *Picker) callconv(.c) void {
        if (self.closing) return;
        self.end_x = self.start_x + dx;
        self.end_y = self.start_y + dy;
        self.area.as(gtk.Widget).queueDraw();
    }

    fn onEnd(_: *gtk.GestureDrag, dx: f64, dy: f64, self: *Picker) callconv(.c) void {
        if (self.closing) return;
        self.end_x = self.start_x + dx;
        self.end_y = self.start_y + dy;
        self.dragging = false;
        const widget = self.area.as(gtk.Widget);
        const rect = pure.normalize(self.start_x, self.start_y, self.end_x, self.end_y);
        const image = pure.toImage(rect, @floatFromInt(widget.getWidth()), @floatFromInt(widget.getHeight()), self.pixbuf.getWidth(), self.pixbuf.getHeight()) orelse {
            // A click without a drag: stay and let the user try again.
            widget.queueDraw();
            return;
        };
        if (self.snip.mode == .scroll) {
            const snip = self.snip;
            const out_w = self.pixbuf.getWidth();
            const out_h = self.pixbuf.getHeight();
            self.pixbuf.as(gobject.Object).unref();
            self.closing = true;
            self.window.destroy();
            snip.picker = null;
            snip.allocator.destroy(self);
            ScrollJob.start(snip, image, out_w, out_h);
            return;
        }
        const cropped = self.pixbuf.newSubpixbuf(image.x, image.y, image.w, image.h);
        // The subpixbuf shares memory with the full picture; copy it out first.
        const copy = cropped.copy();
        cropped.as(gobject.Object).unref();
        self.pixbuf.as(gobject.Object).unref();
        self.close(copy);
    }

    fn onKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, self: *Picker) callconv(.c) c_int {
        if (keyval == gdk.KEY_Escape) {
            if (self.closing) return 1;
            self.pixbuf.as(gobject.Object).unref();
            self.close(null);
            return 1;
        }
        return 0;
    }
};

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{
        .name = "dkde-snip",
        .summary = "Screenshot tool: capture, draw on it, copy or save",
        .usage = "[MODE] [--area X,Y,W,H] [--delay SECONDS]",
        .options =
        \\With no option the editor opens on a frozen picture of the screen:
        \\drag an area, draw on it, then Enter copies, Ctrl+S saves a PNG in
        \\the Pictures folder's Screenshots (and copies), Esc cancels.
        \\
        \\Mode (the last one given wins):
        \\  --gui, gui      the editor (the default; bound to Print)
        \\  --full          whole screen now; save + copy (Shift+Print)
        \\  --region        drag a rectangle on the frozen screen; save + copy
        \\  --window        the small window with Full, Region and Scrolling
        \\                  buttons (not a window capture)
        \\  --scroll-region X,Y,W,H
        \\                  scrolling capture of that region, no picker:
        \\                  the wheel is turned for you; one tall picture
        \\Modifiers (a value goes in the next argument, not --opt=value):
        \\  --area X,Y,W,H  editor starts with this area (pixels) chosen
        \\  --delay SECONDS wait before capturing, 0-60 (default 0)
        \\
        \\Bad coordinates or numbers are ignored without a message.
        \\Needs wlr-screencopy (Wayland) or X11. Exit 0; 2 unknown option.
        \\
        \\Examples:
        \\  dkde-snip --delay 5 --full
        \\  dkde-snip --area 0,0,800,600
        \\See: man dkde-snip
        ,
        .accepted = &.{ "--full", "--region", "--window", "--gui", "gui" },
        .value_options = &.{ "--area", "--delay", "--scroll-region" },
    });
    common.perf.init();
    var debug_allocator: common.perf.Gpa = .{};
    defer debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    // `--full` and `--region` capture straight away (for the Print key).
    // No arguments: the editor, straight away (what the Print key runs).
    var immediate: ?Mode = .gui;
    var preset: ?pure.Rect = null;
    var delay: u32 = 0;
    if (common.Config.load(allocator, "snip.toml")) |loaded| {
        var cfg = loaded;
        defer cfg.deinit();
        const d = cfg.getInt("snip", "delay", 0);
        if (d > 0 and d <= 60) delay = @intCast(d);
    } else |_| {}
    var area: ?pure.Rect = null;
    const args_it = init.args.vector[1..];
    var arg_index: usize = 0;
    while (arg_index < args_it.len) : (arg_index += 1) {
        const text = std.mem.span(args_it[arg_index]);
        if (std.mem.eql(u8, text, "--scroll-region") and arg_index + 1 < args_it.len) {
            var parts = std.mem.splitScalar(u8, std.mem.span(args_it[arg_index + 1]), ',');
            var v: [4]i32 = undefined;
            var ok = true;
            for (&v) |*slot| slot.* = std.fmt.parseInt(i32, parts.next() orelse "x", 10) catch blk: {
                ok = false;
                break :blk 0;
            };
            // Far beyond any screen: also keeps the sums made with them from overflowing.
            for (v) |n| if (n > 1_000_000 or n < -1_000_000) {
                ok = false;
            };
            if (ok and v[2] > 0 and v[3] > 0) {
                preset = .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
                immediate = .scroll;
            }
            arg_index += 1;
            continue;
        }
        if (std.mem.eql(u8, text, "--area") and arg_index + 1 < args_it.len) {
            var parts = std.mem.splitScalar(u8, std.mem.span(args_it[arg_index + 1]), ',');
            var v: [4]i32 = undefined;
            var ok = true;
            for (&v) |*slot| slot.* = std.fmt.parseInt(i32, parts.next() orelse "x", 10) catch blk: {
                ok = false;
                break :blk 0;
            };
            // Far beyond any screen: also keeps the sums made with them from overflowing.
            for (v) |n| if (n > 1_000_000 or n < -1_000_000) {
                ok = false;
            };
            if (ok and v[2] > 0 and v[3] > 0) area = .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] };
            arg_index += 1;
            continue;
        }
        if (std.mem.eql(u8, text, "--delay") and arg_index + 1 < args_it.len) {
            delay = std.fmt.parseInt(u32, std.mem.span(args_it[arg_index + 1]), 10) catch 0;
            arg_index += 1;
            continue;
        }
        if (std.mem.eql(u8, text, "gui") or std.mem.eql(u8, text, "--gui")) immediate = .gui;
        // The older window with its buttons.
        if (std.mem.eql(u8, text, "--window")) immediate = null;
        if (std.mem.eql(u8, text, "--full")) immediate = .full;
        if (std.mem.eql(u8, text, "--region")) immediate = .region;
    }

    var app: App = .{ .allocator = allocator, .immediate = immediate, .preset_region = preset, .preset_area = area, .delay = @min(delay, 60) };
    defer if (app.appearance) |a| a.destroy();

    const gtk_app = gtk.Application.new("org.dkde.snip", .{ .non_unique = true });
    defer gtk_app.as(gobject.Object).unref();
    common.runapp.quitAfterEnv(gtk_app);
    _ = gio.Application.signals.activate.connect(gtk_app, *App, &App.activate, &app, .{});

    var argv = [_]?[*:0]const u8{ init.args.vector[0], null };
    const status = gio.Application.run(gtk_app.as(gio.Application), 1, @ptrCast(&argv));
    app.closeWindows();
    if (status != 0) std.process.exit(@intCast(status));
}

/// The part of an X11 screen picture that the first monitor shows. Takes the
/// reference to `full`, and gives one back.
fn firstScreenOnly(full: *gdkpixbuf.Pixbuf) *gdkpixbuf.Pixbuf {
    const monitor = editor.capturedMonitor() orelse return full;
    defer monitor.as(gobject.Object).unref();
    var box: gdk.Rectangle = undefined;
    monitor.getGeometry(&box);
    const scale = monitor.getScaleFactor();
    const x = std.math.clamp(box.f_x * scale, 0, full.getWidth() - 1);
    const y = std.math.clamp(box.f_y * scale, 0, full.getHeight() - 1);
    const w = @min(box.f_width * scale, full.getWidth() - x);
    const h = @min(box.f_height * scale, full.getHeight() - y);
    if (w < 1 or h < 1 or (w == full.getWidth() and h == full.getHeight())) return full;
    const part = full.newSubpixbuf(x, y, w, h);
    defer part.as(gobject.Object).unref();
    const copy = part.copy() orelse return full;
    full.as(gobject.Object).unref();
    return copy;
}

/// A place in the first screen's picture as a place among all screens, and
/// their total size, in the layout's units.
fn acrossScreens(x: i32, y: i32, out_w: i32, out_h: i32) [4]u32 {
    const plain = [4]u32{ @intCast(@max(x, 0)), @intCast(@max(y, 0)), @intCast(@max(out_w, 1)), @intCast(@max(out_h, 1)) };
    const display = gdk.Display.getDefault() orelse return plain;
    const list = display.getMonitors();
    var first: gdk.Rectangle = undefined;
    var left: i32 = std.math.maxInt(i32);
    var top: i32 = std.math.maxInt(i32);
    var right: i32 = std.math.minInt(i32);
    var bottom: i32 = std.math.minInt(i32);
    var i: c_uint = 0;
    while (list.getItem(i)) |item| : (i += 1) {
        const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
        defer monitor.as(gobject.Object).unref();
        var box: gdk.Rectangle = undefined;
        monitor.getGeometry(&box);
        if (i == 0) first = box;
        left = @min(left, box.f_x);
        top = @min(top, box.f_y);
        right = @max(right, box.f_x + box.f_width);
        bottom = @max(bottom, box.f_y + box.f_height);
    }
    if (i < 2) return plain;
    // 64-bit: a coordinate of up to a million times a screen's width does not fit in 32 bits.
    const px: i64 = @as(i64, first.f_x) - left + @divTrunc(@as(i64, x) * first.f_width, @max(out_w, 1));
    const py: i64 = @as(i64, first.f_y) - top + @divTrunc(@as(i64, y) * first.f_height, @max(out_h, 1));
    const max_place: i64 = std.math.maxInt(i32);
    return .{ @intCast(std.math.clamp(px, 0, max_place)), @intCast(std.math.clamp(py, 0, max_place)), @intCast(@max(right - left, 1)), @intCast(@max(bottom - top, 1)) };
}

/// Writes the picture as a PNG into `path`, which is made for this user only from the first byte (a screenshot may
/// show a password); `freeName` made the empty file, so its permissions are kept. A failed write leaves no file.
fn writePng(texture: *gdk.Texture, path: [:0]const u8) bool {
    const bytes = texture.saveToPngBytes();
    defer bytes.unref();
    var n: usize = 0;
    const data: [*]const u8 = @ptrCast(bytes.getData(&n) orelse return false);
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return false;
    var done: usize = 0;
    var ok = true;
    while (done < n) {
        const w = std.c.write(fd, data + done, n - done);
        if (w <= 0) {
            ok = false;
            break;
        }
        done += @intCast(w);
    }
    if (std.c.close(fd) != 0) ok = false;
    if (!ok) _ = std.c.unlink(path.ptr);
    return ok;
}

/// `dir`/`name`, or with a number before the ".png" when that is taken: two
/// screenshots in one second must both be kept.
fn freeName(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ?[:0]u8 {
    const stem = if (std.mem.endsWith(u8, name, ".png")) name[0 .. name.len - 4] else name;
    var n: u32 = 1;
    while (n < 1000) : (n += 1) {
        const path = (if (n == 1)
            std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, name }, 0)
        else
            std.fmt.allocPrintSentinel(allocator, "{s}/{s} ({d}).png", .{ dir, stem, n }, 0)) catch return null;
        // The name is taken by making the file (for this user only), so two captures cannot choose one name.
        const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        if (fd >= 0) {
            _ = std.c.close(fd);
            return path;
        }
        // Anything but "taken" (no such folder, no room): the caller's save says what is wrong.
        if (std.c._errno().* != @backingInt(std.posix.E.EXIST)) return path;
        allocator.free(path);
    }
    return null;
}

test "a second screenshot of one second gets its own name" {
    const a = std.testing.allocator;
    const dir = glib.Dir.makeTmp("dkde-snip-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(dir);
    defer common.testtmp.wipe(dir);
    const first = freeName(a, std.mem.span(dir), "shot.png").?;
    defer a.free(first);
    try std.testing.expect(std.mem.endsWith(u8, first, "/shot.png"));
    _ = glib.fileSetContents(first, "x", 1, null);
    var st: std.os.linux.Statx = undefined;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.statx(std.c.AT.FDCWD, first.ptr, 0, .{ .MODE = true }, &st)));
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, st.mode) & 0o777);
    const second = freeName(a, std.mem.span(dir), "shot.png").?;
    defer a.free(second);
    try std.testing.expect(std.mem.endsWith(u8, second, "/shot (2).png"));
    _ = glib.remove(first);
    _ = glib.remove(dir);
}

test {
    _ = @import("pure.zig");
    _ = @import("annot.zig");
    _ = @import("editor.zig");
}
