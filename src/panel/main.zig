// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-panel: taskbar, start menu, clock and wallpaper (SPEC.md 5.1, 5.2).

const std = @import("std");
const cli = @import("cli");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");
const calsys = @import("calsys");
const rosstamp = calsys.rosstamp;

const Bar = @import("bar.zig").Bar;
const taskbar_mod = @import("taskbar.zig");
const taskbar_pins = @import("taskbar_pins.zig");
const Position = @import("position.zig").Position;
const Wallpaper = @import("wallpaper.zig").Wallpaper;
const PowerDialog = @import("power.zig").Dialog;
const Notifications = @import("notifications.zig").Notifications;
const Reminders = @import("reminders.zig").Reminders;
const PowerWatch = @import("powerwatch.zig").PowerWatch;
const Tray = @import("tray.zig").Tray;
const Applets = @import("applets.zig").Applets;
const Quick = @import("quick.zig").Quick;
const Osd = @import("osd.zig").Osd;
const sysevents = @import("sysevents.zig");
const wldesktop = @import("wldesktop");
const x11desktop = @import("x11desktop");
const gdkwayland = @import("gdkwayland4");
const wl = @import("wayland").client.wl;
const ipc = @import("ipc.zig");
const dbusipc = @import("dbusipc.zig");
const slideshow = @import("slideshow.zig");
const StartMenu = @import("startmenu.zig").StartMenu;
const surface = @import("surface.zig");

const default_height = 40;
const default_clock_format = "%-I:%M %p\n%-m/%-d/%Y";
const default_wallpaper_color = "#3a6ea5";

const App = struct {
    allocator: std.mem.Allocator,
    config: common.Config,
    bars: std.ArrayList(*Bar) = .empty,
    /// What the current bars were built with; a change rebuilds them.
    built_position: Position = .bottom,
    built_autohide: bool = false,
    built_start_icon: ?[:0]u8 = null,
    built_start_label: bool = true,
    built_other_monitors: bool = true,
    built_main_monitor: c_uint = 0,
    /// The `panel.screen` the bars were built for ("" = every screen); a change rebuilds them.
    built_screen: [64]u8 = @splat(0),
    /// The pending rebuild after a monitor's geometry changed (0 when none).
    geometry_idle: c_uint = 0,
    wallpapers: std.ArrayList(Wallpaper) = .empty,
    /// Colours the wallpaper windows; reloaded when the config changes.
    wallpaper_css: *gtk.CssProvider,
    /// The clock's font from `clock-font`, when one is chosen.
    clock_css: *gtk.CssProvider,
    clock_source: c_uint = 0,
    /// The clock is redrawn at once when it is set, on waking, and on a new time zone.
    clock_set: sysevents.Watch = .{},
    zone_monitor: ?*gio.FileMonitor = null,
    /// Watches the Flatpak Steam's shortcuts, to bring a new game into the menu.
    steam_monitor: ?*gio.FileMonitor = null,
    notifications: ?*Notifications = null,
    reminders: ?*Reminders = null,
    power_watch: ?*PowerWatch = null,
    tray: ?*Tray = null,
    applets: ?*Applets = null,
    quick: ?*Quick = null,
    osd: ?*Osd = null,
    /// Windows and workspaces, whichever display backend is running.
    desktop: common.desktop.Desktop = .{},
    menu: ?*StartMenu = null,
    power_dialog: ?*PowerDialog = null,
    slide_files: std.ArrayList([:0]u8) = .empty,
    slide_index: usize = 0,
    slide_source: c_uint = 0,
    appearance: ?*common.style.Appearance = null,
    ipc_server: ?*ipc.Server = null,
    /// What was last shared with the login screen (wallpaper and picture paths).
    shared_key: ?[]u8 = null,

    fn activate(app: *gtk.Application, self: *App) callconv(.c) void {
        common.style.load(self.allocator) catch |err|
            std.log.warn("stylesheet not loaded: {s}", .{@errorName(err)});

        common.style.export_toolkits = true;
        self.appearance = common.style.Appearance.create(self.allocator) catch null;

        const display = gdk.Display.getDefault() orelse {
            std.log.err("no display", .{});
            return;
        };
        gtk.StyleContext.addProviderForDisplay(
            display,
            self.wallpaper_css.as(gtk.StyleProvider),
            gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 2,
        );
        // Below the user's own style.css (+10), above the stock clock rule.
        gtk.StyleContext.addProviderForDisplay(display, self.clock_css.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 3);

        // Keeps the process alive: layer surfaces do not count as windows
        // the application tracks until they are added to it.
        _ = gio.Application.hold(app.as(gio.Application));

        _ = gio.ListModel.signals.items_changed.connect(display.getMonitors(), *App, &onMonitorsChanged, self, .{});
        self.watchGeometry(display.getMonitors());
        self.config.watch(App, onConfigChanged, self) catch |err|
            std.log.warn("config not watched: {s}", .{@errorName(err)});
        self.shareWithLoginScreen();

        // The tray exists before the bars so they can show its icons at once.
        self.tray = Tray.create(self.allocator);
        self.quick = Quick.create(self.allocator, &self.config);
        self.applets = Applets.create(self.allocator, &self.config);
        self.osd = Osd.create(self.allocator);
        if (self.quick) |q| q.osd = self.osd;
        self.desktop = openDesktop(self);
        if (glib.getenv("DKDE_DEBUG_QUICK") != null) _ = glib.timeoutAdd(4000, debugQuick, self);
        self.rebuildSurfaces();
        self.updateClock();
        self.watchClock();
        self.watchSteam();
        self.notifications = Notifications.create(self.allocator, &self.config);
        if (self.notifications) |n| if (self.quick) |q| {
            q.notes = .{ .ctx = n, .dnd = notesDnd, .set_dnd = notesSetDnd, .centre = notesCentre };
        };
        // "Show in folder" goes to the default file manager.
        common.fmservice.syncDefault(self.allocator);
        self.reminders = Reminders.create(self.allocator) catch |err| blk: {
            std.log.warn("no calendar reminders: {s}", .{@errorName(err)});
            break :blk null;
        };
        // Warnings read the thresholds from panel.toml each time, so a change in
        // Settings applies without a restart.
        self.power_watch = PowerWatch.create(self.allocator, &self.config);
        self.ipc_server = ipc.Server.start(self.allocator, onCommand, self) catch |err| blk: {
            std.log.warn("IPC unavailable: {s}", .{@errorName(err)});
            break :blk null;
        };
        // The same commands on the session bus (org.dkde.Panel).
        dbusipc.start(onCommand, self);
        // Pinned apps show even before the first window event.
        self.syncTaskbars();
        // An input method, only for those who need one. A panel that was
        // restarted replaces the one running (fcitx5) or finds it there (ibus).
        if (glib.getenv("DKDE_NO_AUTOSTART") == null) {
            const setting = self.config.getString(self.allocator, "session", "input-method", "auto") catch null;
            defer if (setting) |s| self.allocator.free(s);
            common.autostart.startInputMethod(self.allocator, setting orelse "auto");
        }
        // Startup apps, once per session whatever the init system (the
        // panel is restarted if it exits; runOnce knows it was done).
        if (self.config.getBool("session", "startup-apps", true) and glib.getenv("DKDE_NO_AUTOSTART") == null) common.autostart.runOnce(self.allocator);
    }

    /// Handles one IPC command and returns the reply line.
    fn onCommand(data: *anyopaque, command: []const u8) []const u8 {
        const self: *App = @ptrCast(@alignCast(data));
        if (std.mem.eql(u8, command, "toggle-menu")) {
            self.toggleMenu();
            return "ok";
        }
        if (std.mem.eql(u8, command, "power")) {
            self.togglePower();
            return "ok";
        }
        if (self.notifications) |n| {
            if (std.mem.eql(u8, command, "notifications")) {
                n.toggleCentre();
                return "ok";
            }
            if (std.mem.eql(u8, command, "dnd-on") or std.mem.eql(u8, command, "dnd-off") or std.mem.eql(u8, command, "dnd-toggle")) {
                n.setDnd(if (std.mem.eql(u8, command, "dnd-toggle")) !n.dnd() else std.mem.eql(u8, command, "dnd-on"));
                return "ok";
            }
        } else if (std.mem.startsWith(u8, command, "dnd-") or std.mem.eql(u8, command, "notifications")) {
            return "error: notifications are off (no session bus)";
        }
        // The keyboard's volume and brightness keys (see the labwc keybindings).
        if (self.quick) |q| {
            if (std.mem.eql(u8, command, "volume-up")) return reply(q.nudgeVolume(5));
            if (std.mem.eql(u8, command, "volume-down")) return reply(q.nudgeVolume(-5));
            if (std.mem.eql(u8, command, "volume-mute")) return reply(q.toggleMute());
            if (std.mem.eql(u8, command, "brightness-up")) return reply(q.nudgeBrightness(10));
            if (std.mem.eql(u8, command, "brightness-down")) return reply(q.nudgeBrightness(-10));
        }
        // Bound to Ctrl+Alt+L, and used by anything that wants to lock.
        if (std.mem.eql(u8, command, "lock")) {
            if (!common.screenlock.lockNow(self.allocator, &self.config)) return "error: no lock command";
            return "ok";
        }
        if (std.mem.eql(u8, command, "sleep")) {
            if (!common.screenlock.sleep(self.allocator, &self.config, .stay_awake)) return "error: no sleep command";
            return "ok";
        }
        if (std.mem.eql(u8, command, "reload")) {
            self.config.reload() catch return "error: reload failed";
            // dkde-reload: the user's style.css too (it is read once at start otherwise).
            common.style.reloadUser(self.allocator);
            onConfigChanged(self);
            return "ok";
        }
        return "error: unknown command";
    }

    fn notesDnd(ctx: ?*anyopaque) bool {
        const n: *Notifications = @ptrCast(@alignCast(ctx.?));
        return n.dnd();
    }

    fn notesSetDnd(ctx: ?*anyopaque, on: bool) void {
        const n: *Notifications = @ptrCast(@alignCast(ctx.?));
        n.setDnd(on);
    }

    fn notesCentre(ctx: ?*anyopaque) void {
        const n: *Notifications = @ptrCast(@alignCast(ctx.?));
        n.toggleCentre();
    }

    fn reply(_: void) []const u8 {
        return "ok";
    }

    fn screenChanged(self: *App) bool {
        const only = self.barScreen();
        defer if (only) |o| self.allocator.free(o);
        const now = only orelse "";
        const built = std.mem.sliceTo(&self.built_screen, 0);
        return !std.mem.eql(u8, now, built);
    }

    fn mainMonitorChanged(self: *App) bool {
        const display = gdk.Display.getDefault() orelse return false;
        return self.primaryIndex(display.getMonitors()) != self.built_main_monitor;
    }

    /// The monitor the user chose as the main display (Settings > Display), else the first one.
    /// It carries the start menu, the power window, the desktop icons and the full panel.
    fn primaryIndex(self: *App, monitors: *gio.ListModel) c_uint {
        var cfg = common.Config.load(self.allocator, "dkde.toml") catch return 0;
        defer cfg.deinit();
        const name = cfg.getString(self.allocator, "display", "primary", "") catch return 0;
        defer self.allocator.free(name);
        if (name.len == 0) return 0;
        var i: c_uint = 0;
        while (i < monitors.getNItems()) : (i += 1) {
            const item = monitors.getItem(i) orelse continue;
            const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
            defer monitor.as(gobject.Object).unref();
            const connector = monitor.getConnector() orelse continue;
            if (std.mem.eql(u8, std.mem.span(connector), name)) return i;
        }
        return 0;
    }

    /// The monitor that carries the Start menu and power window: the one the taskbar is limited
    /// to when `panel.screen` names a connected screen, else the main one.
    fn menuIndex(self: *App, monitors: *gio.ListModel) c_uint {
        const only = self.barScreen() orelse return self.primaryIndex(monitors);
        defer self.allocator.free(only);
        var i: c_uint = 0;
        while (i < monitors.getNItems()) : (i += 1) {
            const item = monitors.getItem(i) orelse continue;
            const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
            defer monitor.as(gobject.Object).unref();
            const connector = monitor.getConnector() orelse continue;
            if (std.mem.eql(u8, std.mem.span(connector), only)) return i;
        }
        return self.primaryIndex(monitors);
    }

    fn toggleMenu(self: *App) void {
        if (self.menu) |menu| {
            menu.close();
            return;
        }
        const display = gdk.Display.getDefault() orelse return;
        const monitors = display.getMonitors();
        const item = monitors.getItem(self.menuIndex(monitors)) orelse return;
        const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
        defer monitor.as(gobject.Object).unref();
        for (self.bars.items) |bar| bar.keep_open = true;
        self.menu = StartMenu.open(self.allocator, &self.config, monitor, self.barHeight(), self.panelPosition(), onMenuClosed, self) catch |err| {
            std.log.err("cannot open start menu: {s}", .{@errorName(err)});
            // The bars were told to stay open for a menu that never came.
            for (self.bars.items) |bar| bar.menuClosed();
            return;
        };
    }

    /// Ctrl+Alt+Delete: opens the power window, or closes it.
    fn togglePower(self: *App) void {
        if (self.power_dialog) |dialog| return dialog.close();
        if (self.menu) |menu| menu.close();
        const display = gdk.Display.getDefault() orelse return;
        const monitors = display.getMonitors();
        const item = monitors.getItem(self.menuIndex(monitors)) orelse return;
        const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
        defer monitor.as(gobject.Object).unref();
        self.power_dialog = PowerDialog.open(self.allocator, &self.config, monitor, onPowerClosed, self) catch |err| {
            std.log.err("cannot open the power window: {s}", .{@errorName(err)});
            return;
        };
    }

    fn onPowerClosed(data: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(data));
        self.power_dialog = null;
    }

    fn onMenuClosed(data: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(data));
        self.menu = null;
        for (self.bars.items) |bar| bar.menuClosed();
    }

    fn onStartClicked(data: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(data));
        self.toggleMenu();
    }

    /// The desktop API for the running display: Wayland's protocols or X11's EWMH.
    fn openDesktop(self: *App) common.desktop.Desktop {
        const display = gdk.Display.getDefault() orelse return .{};
        if (gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(display)), gdkwayland.WaylandDisplay.getGObjectType()) == 0) {
            return x11desktop.X11.create(self.allocator, onToplevelsChanged, onWorkspacesChanged, self, null);
        }
        const wl_display: *wl.Display = @ptrCast(gdkwayland.WaylandDisplay.getWlDisplay(@ptrCast(display)) orelse return .{});
        return wldesktop.Wayland.create(self.allocator, wl_display, .{ .outputs = false, .capture = false }, .{
            .data = self,
            .on_windows = onToplevelsChanged,
            .on_workspaces = onWorkspacesChanged,
        });
    }

    fn onToplevelsChanged(data: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(data));
        self.syncTaskbars();
    }

    fn syncTaskbars(self: *App) void {
        if (!self.desktop.has(.window_list)) return;
        const pinned = taskbar_pins.idsIn(self.allocator, &self.config) catch &.{};
        defer common.config.freeStringList(self.allocator, @constCast(pinned));
        const opts: taskbar_mod.Options = .{
            .pinned = @ptrCast(pinned),
            .group = self.config.getBool("panel", "group-windows", true),
            // A side panel is too narrow for titles.
            .labels = self.config.getBool("panel", "show-labels", false) and !self.panelPosition().isVertical(),
        };
        for (self.bars.items) |bar| bar.taskbar.sync(self.desktop.windows(), opts);
    }

    /// A layer surface follows its output; a window on X11 stays where it was
    /// put, so there a changed resolution or layout makes the surfaces again.
    fn watchGeometry(self: *App, monitors: *gio.ListModel) void {
        if (!surface.isX11()) return;
        var i: c_uint = 0;
        while (i < monitors.getNItems()) : (i += 1) {
            const item = monitors.getItem(i) orelse continue;
            const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
            defer monitor.as(gobject.Object).unref();
            _ = gobject.signalHandlersDisconnectMatched(monitor.as(gobject.Object), .{ .data = true }, 0, 0, null, null, self);
            _ = gobject.Object.signals.notify.connect(monitor, *App, &onGeometryChanged, self, .{ .detail = "geometry" });
        }
    }

    fn onGeometryChanged(_: *gdk.Monitor, _: *gobject.ParamSpec, self: *App) callconv(.c) void {
        // Several monitors change at once: one rebuild for all of them.
        if (self.geometry_idle == 0) self.geometry_idle = glib.idleAdd(rebuildForGeometry, self);
    }

    fn rebuildForGeometry(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.geometry_idle = 0;
        self.rebuildSurfaces();
        self.updateClock();
        self.syncTaskbars();
        return 0;
    }

    fn onMonitorsChanged(monitors: *gio.ListModel, _: c_uint, _: c_uint, _: c_uint, self: *App) callconv(.c) void {
        self.watchGeometry(monitors);
        self.rebuildSurfaces();
        self.updateClock();
        self.syncTaskbars();
    }

    fn debugQuick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        if (self.quick) |q| q.debugOpen();
        return 0;
    }

    fn onWorkspacesChanged(data: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(data));
        // Dev aid: ask for the third desktop once, to check switching in screenshots.
        if (!debug_switched and glib.getenv("DKDE_DEBUG_DESKTOP") != null) {
            if (self.desktop.workspaces().len > 2) {
                debug_switched = true;
                self.desktop.activateWorkspace(2);
            }
        }
        for (self.bars.items) |bar| bar.setWorkspaces(&self.desktop);
    }

    var debug_switched = false;

    fn onConfigChanged(self: *App) void {
        if (self.quick) |q| q.reload();
        if (self.applets) |ap| ap.reload();
        self.applyWallpaperStyle();
        self.applyClockFont();
        if (self.panelPosition() != self.built_position or self.panelAutohide() != self.built_autohide or self.startIconChanged() or self.startLabel() != self.built_start_label or self.otherMonitors() != self.built_other_monitors or self.screenChanged() or self.mainMonitorChanged()) {
            self.rebuildSurfaces();
        } else {
            const height = self.barHeight();
            for (self.bars.items) |bar| bar.setThickness(height);
        }
        self.loadSlideshow();
        self.applyWallpaperImage();
        self.shareWithLoginScreen();
        self.updateClock();
        self.syncTaskbars();
    }

    /// Gives the login screen a scaled copy of this user's wallpaper and profile picture (see
    /// common/greetersync.zig). Done again only when the file named changes. `[greeter]
    /// share-background` and `share-picture` in dkde.toml turn each off and remove the copy.
    fn shareWithLoginScreen(self: *App) void {
        var cfg = common.Config.load(self.allocator, "dkde.toml") catch return;
        defer cfg.deinit();
        const dir = common.greetersync.default_dir;
        const background: ?[]u8 = if (cfg.getBool("greeter", "share-background", true))
            // What the desktop shows now: the slideshow's current picture or the single image.
            (if (self.wallpaperImage()) |w| blk: {
                defer self.allocator.free(w);
                break :blk self.allocator.dupe(u8, w) catch null;
            } else null)
        else
            null;
        defer if (background) |b| self.allocator.free(b);
        const picture: ?[]u8 = if (cfg.getBool("greeter", "share-picture", true)) common.user.picturePath(self.allocator, &cfg) else null;
        defer if (picture) |p| self.allocator.free(p);
        var key_buf: [std.fs.max_path_bytes * 2 + 2]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}\n{s}", .{ background orelse "", picture orelse "" }, ) catch return;
        if (self.shared_key) |old| {
            if (std.mem.eql(u8, old, key)) return;
            self.allocator.free(old);
        }
        self.shared_key = self.allocator.dupe(u8, key) catch null;
        common.greetersync.publishBackground(dir, background);
        common.greetersync.publishPicture(dir, picture);
    }

    fn panelPosition(self: *const App) Position {
        const name = self.config.getString(self.allocator, "panel", "position", "bottom") catch return .bottom;
        defer self.allocator.free(name);
        return Position.fromName(name);
    }

    /// Whether the second and later screens get a taskbar too (Settings > Taskbar).
    fn otherMonitors(self: *const App) bool {
        return self.config.getBool("panel", "other-monitors", true);
    }

    /// The connector the taskbar is limited to (`panel.screen`); null means every screen.
    /// Caller frees. A connector that is not plugged in is handled by the caller (all screens).
    fn barScreen(self: *const App) ?[]u8 {
        const name = self.config.getString(self.allocator, "panel", "screen", "all") catch return null;
        if (name.len == 0 or std.mem.eql(u8, name, "all")) {
            self.allocator.free(name);
            return null;
        }
        return name;
    }

    fn monitorHasConnector(monitors: *gio.ListModel, name: []const u8) bool {
        var i: c_uint = 0;
        while (i < monitors.getNItems()) : (i += 1) {
            const item = monitors.getItem(i) orelse continue;
            const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
            defer monitor.as(gobject.Object).unref();
            const connector = monitor.getConnector() orelse continue;
            if (std.mem.eql(u8, std.mem.span(connector), name)) return true;
        }
        return false;
    }

    fn panelAutohide(self: *const App) bool {
        return self.config.getBool("panel", "autohide", false);
    }

    fn barHeight(self: *const App) c_int {
        const h = self.config.getInt("panel", "height", default_height);
        return if (h > 0) h else default_height;
    }

    fn wallpaperFit(self: *const App) gtk.ContentFit {
        const name = self.config.getString(self.allocator, "wallpaper", "fit", "cover") catch return .cover;
        defer self.allocator.free(name);
        return slideshow.fitFromName(name);
    }

    fn applyWallpaperImage(self: *App) void {
        const image = self.wallpaperImage();
        defer if (image) |i| self.allocator.free(i);
        const fit = self.wallpaperFit();
        for (self.wallpapers.items) |*wallpaper| wallpaper.setImage(image, fit);
    }

    /// (Re)reads the slideshow folder and restarts its timer.
    fn loadSlideshow(self: *App) void {
        if (self.slide_source != 0) _ = glib.Source.remove(self.slide_source);
        self.slide_source = 0;
        // The picture shown now, so that the list read again (any change of panel.toml, a pinned app, causes
        // it) carries on from it instead of going back to the first.
        const shown_now: ?[:0]u8 = if (self.slide_index < self.slide_files.items.len) self.allocator.dupeSentinel(u8, self.slide_files.items[self.slide_index], 0) catch null else null;
        defer if (shown_now) |n| self.allocator.free(n);
        for (self.slide_files.items) |f| self.allocator.free(f);
        self.slide_files.clearRetainingCapacity();
        self.slide_index = 0;

        const dir_text = self.config.getString(self.allocator, "wallpaper", "slideshow-dir", "") catch return;
        defer self.allocator.free(dir_text);
        if (dir_text.len == 0) return;
        const dir_z = self.allocator.dupeSentinel(u8, dir_text, 0) catch return;
        defer self.allocator.free(dir_z);

        const dir = gio.File.newForPath(dir_z);
        defer dir.as(gobject.Object).unref();
        const children = dir.enumerateChildren("standard::name", .{}, null, null) orelse return;
        defer children.as(gobject.Object).unref();
        while (children.nextFile(null, null)) |info| {
            defer info.as(gobject.Object).unref();
            const name = std.mem.span(info.getName());
            if (!slideshow.isImageName(name)) continue;
            const full = std.fmt.allocPrintSentinel(self.allocator, "{s}/{s}", .{ dir_text, name }, 0) catch continue;
            self.slide_files.append(self.allocator, full) catch self.allocator.free(full);
        }
        std.mem.sort([:0]u8, self.slide_files.items, {}, struct {
            fn less(_: void, a: [:0]u8, b: [:0]u8) bool {
                return std.ascii.lessThanIgnoreCase(a, b);
            }
        }.less);

        if (shown_now) |n| for (self.slide_files.items, 0..) |f, i| if (std.mem.eql(u8, f, n)) {
            self.slide_index = i;
            break;
        };
        const minutes = self.config.getInt("wallpaper", "slideshow-minutes", 10);
        if (minutes > 0 and self.slide_files.items.len > 1)
            // A week at the most: a huge number overflowed and ended the panel.
            self.slide_source = glib.timeoutAddSeconds(@intCast(@min(minutes, 7 * 24 * 60) * 60), onSlide, self);
    }

    fn onSlide(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        if (self.slide_files.items.len == 0) return 0;
        self.slide_index = (self.slide_index + 1) % self.slide_files.items.len;
        self.applyWallpaperImage();
        self.shareWithLoginScreen();
        return 1;
    }

    /// Owned by the caller; null when no image is configured.
    fn wallpaperImage(self: *const App) ?[:0]u8 {
        if (self.slide_files.items.len > 0) return self.allocator.dupeSentinel(u8, self.slide_files.items[self.slide_index], 0) catch null;
        const path = self.config.getString(self.allocator, "wallpaper", "image", "") catch return null;
        defer self.allocator.free(path);
        if (path.len == 0) return null;
        return self.allocator.dupeSentinel(u8, path, 0) catch null;
    }

    /// `[panel] start-icon`, owned by the caller (empty: the grid icon).
    fn startIcon(self: *const App) ![:0]u8 {
        const text = try self.config.getString(self.allocator, "panel", "start-icon", "");
        defer self.allocator.free(text);
        return self.allocator.dupeSentinel(u8, std.mem.trim(u8, text, " \t"), 0);
    }

    /// `[panel] start-label`: the word beside the picture; false leaves the picture alone.
    fn startLabel(self: *const App) bool {
        return self.config.getBool("panel", "start-label", true);
    }

    fn startIconChanged(self: *const App) bool {
        const now = self.startIcon() catch return false;
        defer self.allocator.free(now);
        return !std.mem.eql(u8, now, self.built_start_icon orelse "");
    }

    /// `[panel] clock-font = "Family Size"` (Settings, Date & time): the clock's own font. Empty keeps the theme's.
    fn applyClockFont(self: *App) void {
        const font = self.config.getString(self.allocator, "panel", "clock-font", "") catch return;
        defer self.allocator.free(font);
        const text = std.mem.trim(u8, font, " ");
        if (text.len == 0 or std.mem.indexOfAny(u8, text, "\"{};\\") != null) return self.clock_css.loadFromString("");
        var family = text;
        var size: ?u32 = null;
        if (std.mem.lastIndexOfScalar(u8, text, ' ')) |cut| {
            if (std.fmt.parseInt(u32, text[cut + 1 ..], 10)) |n| {
                family = std.mem.trim(u8, text[0..cut], " ");
                size = std.math.clamp(n, 4, 72);
            } else |_| {}
        }
        var size_buf: [32]u8 = undefined;
        const size_rule = if (size) |n| (std.fmt.bufPrint(&size_buf, "font-size: {d}pt;", .{n}) catch "") else "";
        const css = std.fmt.allocPrintSentinel(self.allocator, "window.dkde-panel label.dkde-clock {{ font-family: \"{s}\"; {s} }}", .{ family, size_rule }, 0) catch return;
        defer self.allocator.free(css);
        self.clock_css.loadFromString(css);
    }

    fn applyWallpaperStyle(self: *App) void {
        const color = self.config.getString(self.allocator, "wallpaper", "color", default_wallpaper_color) catch return;
        defer self.allocator.free(color);
        const colorz = self.allocator.dupeSentinel(u8, color, 0) catch return;
        defer self.allocator.free(colorz);

        var rgba: gdk.RGBA = undefined;
        const valid = if (rgba.parse(colorz) != 0) colorz else blk: {
            std.log.warn("panel.toml: invalid wallpaper color '{s}'; using default", .{color});
            break :blk default_wallpaper_color;
        };
        const css = std.fmt.allocPrintSentinel(self.allocator, ".dkde-wallpaper {{ background-color: {s}; }}", .{valid}, 0) catch return;
        defer self.allocator.free(css);
        self.wallpaper_css.loadFromString(css);
    }

    /// One bar and one wallpaper per output (SPEC.md 5.1).
    fn rebuildSurfaces(self: *App) void {
        for (self.bars.items) |bar| bar.destroy();
        for (self.wallpapers.items) |*wallpaper| wallpaper.destroy();
        self.bars.clearRetainingCapacity();
        self.built_position = self.panelPosition();
        self.built_autohide = self.panelAutohide();
        if (self.built_start_icon) |old| self.allocator.free(old);
        self.built_start_icon = self.startIcon() catch null;
        self.built_start_label = self.startLabel();
        self.built_other_monitors = self.otherMonitors();
        self.wallpapers.clearRetainingCapacity();

        self.applyWallpaperStyle();
        self.applyClockFont();
        if (self.slide_files.items.len == 0) self.loadSlideshow();
        const display = gdk.Display.getDefault() orelse return;
        const monitors = display.getMonitors();
        const image = self.wallpaperImage();
        defer if (image) |i| self.allocator.free(i);

        const main_monitor = self.primaryIndex(monitors);
        self.built_main_monitor = main_monitor;
        const only = self.barScreen();
        defer if (only) |o| self.allocator.free(o);
        @memset(&self.built_screen, 0);
        if (only) |o| @memcpy(self.built_screen[0..@min(o.len, 63)], o[0..@min(o.len, 63)]);
        const only_here = if (only) |o| monitorHasConnector(monitors, o) else false;
        var i: c_uint = 0;
        while (i < monitors.getNItems()) : (i += 1) {
            const item = monitors.getItem(i) orelse continue;
            const monitor: *gdk.Monitor = @ptrCast(@alignCast(item));
            defer monitor.as(gobject.Object).unref();

            self.wallpapers.append(self.allocator, Wallpaper.create(monitor, image, self.wallpaperFit(), if (i == main_monitor and self.config.getBool("desktop", "icons", true)) &self.config else null)) catch return;
            if (only_here) {
                const connector = monitor.getConnector() orelse continue;
                if (!std.mem.eql(u8, std.mem.span(connector), only.?)) continue;
            } else if (i != main_monitor and !self.built_other_monitors) continue;
            const bar = Bar.create(self.allocator, monitor, self.barHeight(), self.panelPosition(), self.panelAutohide(), self.built_start_icon orelse "", self.built_start_label, onStartClicked, self, self.tray, self.quick, self.applets) catch |err| {
                std.log.err("cannot create bar: {s}", .{@errorName(err)});
                return;
            };
            self.bars.append(self.allocator, bar) catch return;
            bar.setWorkspaces(&self.desktop);
        }
    }

    /// The calendar the clock's date tokens count in (`clock-calendar`). Older configs had only
    /// the Rosquin calendar, chosen by `clock-rosquin-layout`: a format that uses the Rosquin day
    /// code (@D) with the default Gregorian calendar still counts in that layout.
    fn clockCalendar(self: *App, format: []const u8) calsys.System {
        const name = self.config.getString(self.allocator, "panel", "clock-calendar", "gregorian") catch return .gregorian;
        defer self.allocator.free(name);
        const system = calsys.System.parse(name);
        if (system != .gregorian or std.mem.indexOf(u8, format, "@D") == null) return system;
        const layout_name = self.config.getString(self.allocator, "panel", "clock-rosquin-layout", "months") catch return .rosquin_months;
        defer self.allocator.free(layout_name);
        return switch (common.rosquin.Layout.parse(layout_name) orelse .months) {
            .weeks => .rosquin_weeks,
            .months => .rosquin_months,
            .quarters => .rosquin_quarters,
        };
    }

    fn watchClock(self: *App) void {
        self.clock_set.clockSet(onClockSet, self);
        const file = gio.File.newForPath("/etc/localtime");
        defer file.as(gobject.Object).unref();
        var err: ?*glib.Error = null;
        self.zone_monitor = file.monitorFile(.{}, null, &err);
        if (err) |e| e.free();
        if (self.zone_monitor) |m| _ = gio.FileMonitor.signals.changed.connect(m, *App, &onZoneChanged, self, .{});
    }

    fn watchSteam(self: *App) void {
        const path = common.steamlinks.sourceDir(self.allocator) orelse return;
        defer self.allocator.free(path);
        const dir = gio.File.newForPath(path.ptr);
        defer dir.as(gobject.Object).unref();
        var err: ?*glib.Error = null;
        self.steam_monitor = dir.monitorDirectory(.{}, null, &err);
        if (err) |e| e.free();
        if (self.steam_monitor) |m| _ = gio.FileMonitor.signals.changed.connect(m, *App, &onSteamChanged, self, .{});
    }

    fn onSteamChanged(_: *gio.FileMonitor, _: *gio.File, _: ?*gio.File, _: gio.FileMonitorEvent, self: *App) callconv(.c) void {
        common.steamlinks.sync(self.allocator);
    }

    fn onClockSet(data: ?*anyopaque, _: ?sysevents.Kind) void {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.updateClock();
    }

    fn onZoneChanged(_: *gio.FileMonitor, _: *gio.File, _: ?*gio.File, _: gio.FileMonitorEvent, self: *App) callconv(.c) void {
        self.updateClock();
    }

    /// Redraws the clock and re-arms the timer for the next minute boundary,
    /// so the panel wakes once a minute rather than polling.
    fn updateClock(self: *App) void {
        if (self.clock_source != 0) _ = glib.Source.remove(self.clock_source);
        // Not left naming a removed source when this returns early.
        self.clock_source = 0;

        const now = glib.DateTime.newNowLocal() orelse return;
        defer now.unref();

        const format = self.config.getString(self.allocator, "panel", "clock-format", default_clock_format) catch return;
        defer self.allocator.free(format);
        // @Y, @n, @d ... are date tokens in the calendar chosen in Settings (`clock-calendar`);
        // the Rosquin ones are in common/rosquin.zig, the rest in the calendar's calsys.zig.
        const system = self.clockCalendar(format);
        const today: common.civil.Date = .{ .year = now.getYear(), .month = @intCast(now.getMonth()), .day = @intCast(now.getDayOfMonth()) };
        // `@g` (the day's Rosquin glyph) is drawn in its own font, so it is marked here and put in below.
        const marked = markGlyph(self.allocator, format) catch return;
        defer self.allocator.free(marked);
        const expanded = calsys.expandTokens(self.allocator, marked, today, system) catch return;
        defer self.allocator.free(expanded);
        const formatz = self.allocator.dupeSentinel(u8, expanded, 0) catch return;
        defer self.allocator.free(formatz);

        if (now.format(formatz)) |text| {
            defer glib.free(text);
            if (std.mem.indexOf(u8, std.mem.span(text), glyph_mark) != null) {
                self.showGlyphClock(std.mem.span(text), today);
            } else for (self.bars.items) |bar| bar.setClockText(std.mem.span(text));
        }

        const into_second_ms: c_uint = @intCast(@divTrunc(now.getMicrosecond(), 1000));
        if (formatShowsSeconds(format)) {
            // Seconds in the clock: tick on each second, and only then (a minute clock wakes once a minute).
            self.clock_source = glib.timeoutAdd(1000 - into_second_ms + 1, onClockTick, self);
        } else {
            const into_minute_ms: c_uint = @as(c_uint, @intCast(now.getSecond())) * 1000 + into_second_ms;
            self.clock_source = glib.timeoutAdd(60_000 - into_minute_ms + 1, onClockTick, self);
        }
    }

    /// The clock text has the glyph mark where the format had `@g`: the day's Rosquin glyph,
    /// in its own font, goes there and the rest is plain text.
    fn showGlyphClock(self: *App, text: []const u8, today: common.civil.Date) void {
        var gb: [128]u8 = undefined;
        const glyph = rosstamp.glyphString(&gb, self.glyphSite(), today);
        // At either end of the clock it stands beside the text, as tall as both lines.
        if (splitGlyph(text)) |split| {
            const rest = self.allocator.dupeSentinel(u8, split.rest, 0) catch return;
            defer self.allocator.free(rest);
            for (self.bars.items) |bar| bar.setClockGlyph(rest, glyph, split.before);
            return;
        }
        const markup = glyphMarkup(self.allocator, text, glyph) catch return;
        defer self.allocator.free(markup);
        for (self.bars.items) |bar| bar.setClockMarkup(markup);
    }

    /// Where the moon quarter of the glyph is counted: the place set in dkde-calendar.
    fn glyphSite(self: *App) rosstamp.Site {
        var site: rosstamp.Site = .{ .latitude = 42.7889, .longitude = -85.1417 };
        var cfg = common.Config.load(self.allocator, "calendar.toml") catch return site;
        defer cfg.deinit();
        site.latitude = cfg.getFloat("location", "latitude", site.latitude);
        site.longitude = cfg.getFloat("location", "longitude", site.longitude);
        const zone_name = cfg.getString(self.allocator, "location", "timezone", "America/Detroit") catch return site;
        defer self.allocator.free(zone_name);
        if (zone_name.len > 0) {
            const zone_z = self.allocator.dupeSentinel(u8, zone_name, 0) catch return site;
            defer self.allocator.free(zone_z);
            if (site_zone) |old| old.unref();
            site_zone = glib.TimeZone.new(zone_z.ptr);
            site.offset_fn = &siteOffset;
        }
        return site;
    }

    /// Does this strftime format print seconds? (%S, %T, %s, %X, %r, %c; flags such as %-S count; %% does not.)
    fn formatShowsSeconds(format: []const u8) bool {
        var i: usize = 0;
        while (i < format.len) : (i += 1) {
            if (format[i] != '%') continue;
            i += 1;
            while (i < format.len and std.mem.indexOfScalar(u8, "-_0^#", format[i]) != null) i += 1;
            if (i >= format.len) return false;
            if (std.mem.indexOfScalar(u8, "STsXrc", format[i]) != null) return true;
        }
        return false;
    }

    fn onClockTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        self.clock_source = 0; // returning false removes this source
        self.updateClock();
        return 0;
    }

    fn deinit(self: *App) void {
        if (self.appearance) |a| a.destroy();
        if (self.slide_source != 0) _ = glib.Source.remove(self.slide_source);
        for (self.slide_files.items) |f| self.allocator.free(f);
        self.slide_files.deinit(self.allocator);
        if (self.shared_key) |k| self.allocator.free(k);
        if (self.built_start_icon) |i| self.allocator.free(i);
        if (self.menu) |menu| menu.close();
        if (self.ipc_server) |server| server.stop();
        for (self.bars.items) |bar| bar.destroy();
        if (self.clock_source != 0) _ = glib.Source.remove(self.clock_source);
        self.clock_set.stop();
        if (self.zone_monitor) |m| {
            _ = m.cancel();
            m.as(gobject.Object).unref();
        }
        if (self.reminders) |r| r.destroy();
        if (self.power_watch) |w| w.destroy();
        if (self.notifications) |n| n.destroy();
        if (self.tray) |tray| tray.destroy();
        if (self.applets) |ap| ap.destroy();
        if (self.quick) |q| q.destroy();
        if (self.osd) |o| o.destroy();
        self.desktop.destroy();
        self.bars.deinit(self.allocator);
        self.wallpapers.deinit(self.allocator);
        self.wallpaper_css.as(gobject.Object).unref();
        self.clock_css.as(gobject.Object).unref();
        self.config.deinit();
    }
};

/// Stands for `@g` between the format and strftime (a private-use character no format has).
const glyph_mark = "\u{E000}";

/// `format` with each `@g` replaced by the glyph mark; `@@` stays a literal @ (so `@@g` is "@g").
fn markGlyph(allocator: std.mem.Allocator, format: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        if (format[i] == '@' and i + 1 < format.len) {
            if (format[i + 1] == 'g') {
                try out.appendSlice(allocator, glyph_mark);
                i += 1;
                continue;
            }
            if (format[i + 1] == '@') {
                try out.appendSlice(allocator, "@@");
                i += 1;
                continue;
            }
        }
        try out.append(allocator, format[i]);
    }
    return out.toOwnedSlice(allocator);
}

const SplitClock = struct { rest: []const u8, before: bool };

/// The clock text without its glyph, when the only glyph is at the start or the end.
fn splitGlyph(text: []const u8) ?SplitClock {
    const space = " \n";
    const t = std.mem.trim(u8, text, space);
    const before = std.mem.startsWith(u8, t, glyph_mark);
    if (!before and !std.mem.endsWith(u8, t, glyph_mark)) return null;
    const rest = std.mem.trim(u8, if (before) t[glyph_mark.len..] else t[0 .. t.len - glyph_mark.len], space);
    if (std.mem.indexOf(u8, rest, glyph_mark) != null) return null;
    return .{ .rest = rest, .before = before };
}

test "a glyph at either end of the clock stands beside the text" {
    const first = splitGlyph("\u{E000} 9:30\nSunday").?;
    try std.testing.expect(first.before);
    try std.testing.expectEqualStrings("9:30\nSunday", first.rest);
    const last = splitGlyph("9:30\n\u{E000}").?;
    try std.testing.expect(!last.before);
    try std.testing.expectEqualStrings("9:30", last.rest);
    try std.testing.expectEqualStrings("", splitGlyph("\u{E000}").?.rest);
    try std.testing.expectEqual(null, splitGlyph("9:30 \u{E000} Sunday"));
    try std.testing.expectEqual(null, splitGlyph("\u{E000} 9:30 \u{E000}"));
}

/// Pango markup of the clock text: escaped, with the glyph mark replaced by `glyph` in its own font.
fn glyphMarkup(allocator: std.mem.Allocator, text: []const u8, glyph: []const u8) ![:0]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var rest = text;
    while (true) {
        const at = std.mem.indexOf(u8, rest, glyph_mark) orelse rest.len;
        for (rest[0..at]) |ch| switch (ch) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            else => try out.append(allocator, ch),
        };
        if (at == rest.len) break;
        try out.appendSlice(allocator, "<span font_family=\"Rosquin Glyphs\" size=\"x-large\" rise=\"-2pt\">");
        try out.appendSlice(allocator, glyph);
        try out.appendSlice(allocator, "</span>");
        rest = rest[at + glyph_mark.len ..];
    }
    return out.toOwnedSliceSentinel(allocator, 0);
}

test "the glyph goes in its own font and the rest is escaped" {
    const a = std.testing.allocator;
    const m = try glyphMarkup(a, "\u{E000} 9:30 <&>\n\u{E000}", "XY");
    defer a.free(m);
    try std.testing.expectEqualStrings(
        "<span font_family=\"Rosquin Glyphs\" size=\"x-large\" rise=\"-2pt\">XY</span> 9:30 &lt;&amp;&gt;\n<span font_family=\"Rosquin Glyphs\" size=\"x-large\" rise=\"-2pt\">XY</span>",
        m,
    );
    const plain = try glyphMarkup(a, "no glyph", "XY");
    defer a.free(plain);
    try std.testing.expectEqualStrings("no glyph", plain);
}

test "@g becomes the glyph mark, @@g does not" {
    const a = std.testing.allocator;
    const s = try markGlyph(a, "%H:%M @g @@g @d");
    defer a.free(s);
    try std.testing.expectEqualStrings("%H:%M \u{E000} @@g @d", s);
}

/// The place whose clock the moon quarter is counted by, for `Site.offset_fn` (which takes no context).
var site_zone: ?*glib.TimeZone = null;

fn siteOffset(utc_seconds: i64) i32 {
    const tz = site_zone orelse return 0;
    return tz.getOffset(@intCast(tz.findInterval(.universal, utc_seconds)));
}

extern fn FcConfigAppFontAddFile(config: ?*anyopaque, file: [*:0]const u8) c_int;
const glyph_font = @embedFile("rosquin-font");

/// The glyph font is part of the program: written to the cache and registered with
/// fontconfig for this process, before GTK starts (Pango reads its font list once).
fn loadGlyphFont(allocator: std.mem.Allocator) void {
    const cache = std.mem.span(glib.getUserCacheDir());
    const dir = std.fmt.allocPrintSentinel(allocator, "{s}/dkde", .{cache}, 0) catch return;
    defer allocator.free(dir);
    const path = std.fmt.allocPrintSentinel(allocator, "{s}/RosquinGlyphs.ttf", .{dir}, 0) catch return;
    defer allocator.free(path);
    _ = glib.mkdirWithParents(dir, 0o755);
    if (!common.fsio.tryWrite(path, glyph_font)) return;
    _ = FcConfigAppFontAddFile(null, path.ptr);
}

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{ .name = "dkde-panel", .summary = "Desktop panel: taskbar, Start menu, clock, tray, wallpaper", .usage = "[msg COMMAND]", .options =
        \\Without arguments it runs the panel (taskbar, Start menu, tray,
        \\notifications, wallpaper, desktop icons). Only one is useful per
        \\session; the compositor's autostart restarts it if it ends.
        \\
        \\msg COMMAND   Ask the running panel to do something and exit.
        \\               Replies "ok" (status 0); an error text or no panel
        \\               running gives status 1; a wrong usage gives status 2.
        \\  toggle-menu                open or close the Start menu
        \\  power                      open or close the Lock/Sleep/Log Off window
        \\  lock | sleep               lock the screen | lock, then suspend
        \\  volume-up | volume-down    change the volume by 5 points
        \\  volume-mute                mute or unmute
        \\  brightness-up | -down      change the backlight by 10 points
        \\  notifications              open or close the notification history
        \\  dnd-on | dnd-off | dnd-toggle   Do Not Disturb
        \\  reload                     read panel.toml again
        \\
        \\Settings: ~/.config/dkde/panel.toml (man panel.toml)
        \\Environment: DKDE_NO_AUTOSTART=1 starts no startup apps or input method
        \\Examples:
        \\  dkde-panel msg toggle-menu
        \\  dkde-panel msg volume-up
        \\Documentation: man dkde-panel
    });
    common.perf.init();
    loadGlyphFont(std.heap.c_allocator);
    // `dkde-panel msg <command>` talks to the running panel and exits.
    if (init.args.vector.len >= 2 and std.mem.eql(u8, std.mem.span(init.args.vector[1]), "msg")) {
        return sendMessage(init);
    }

    // Flatpak and Snap apps (and their icons) are found through
    // XDG_DATA_DIRS; programs started from the panel inherit it.
    common.appdirs.ensure();
    // AppImages in ~/Applications and the like join the menu, and entries of
    // deleted ones go. unsquashfs takes a moment per file: not on the UI thread.
    if (std.Thread.spawn(.{}, syncAppImages, .{})) |t| t.detach() else |_| {}
    // A Flatpak Steam keeps its game shortcuts where no menu looks.
    common.steamlinks.sync(std.heap.c_allocator);

    var debug_allocator: common.perf.Gpa = .{};
    defer debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var app: App = .{
        .allocator = allocator,
        .config = try common.Config.load(allocator, "panel.toml"),
        .wallpaper_css = gtk.CssProvider.new(),
        .clock_css = gtk.CssProvider.new(),
    };
    defer app.deinit();

    // Uniqueness needs a session D-Bus, which dkde does not have.
    const gtk_app = gtk.Application.new("org.dkde.panel", .{ .non_unique = true });
    defer gtk_app.as(gobject.Object).unref();
    common.runapp.quitAfterEnv(gtk_app);
    _ = gio.Application.signals.activate.connect(gtk_app, *App, &App.activate, &app, .{});

    const status = gio.Application.run(gtk_app.as(gio.Application), @intCast(init.args.vector.len), @ptrCast(@constCast(init.args.vector.ptr)));
    if (status != 0) std.process.exit(@intCast(status));
}

fn syncAppImages() void {
    common.appimage.sync(std.heap.c_allocator);
}

fn sendMessage(init: std.process.Init.Minimal) !void {
    if (init.args.vector.len != 3) {
        std.log.err("usage: dkde-panel msg <toggle-menu|power|lock|sleep|volume-up|volume-down|volume-mute|brightness-up|brightness-down|notifications|dnd-on|dnd-off|dnd-toggle|reload>", .{});
        std.process.exit(2);
    }
    // The session bus first (spec 12.5); the socket when there is no bus or no panel on it, so the keys work
    // without a bus. A bus call that reached the panel but got no answer is not repeated on the socket.
    const command = std.mem.span(init.args.vector[2]);
    const reply = switch (dbusipc.ask(std.heap.c_allocator, command)) {
        .reply => |text| text,
        .failed => {
            std.log.err("no answer from the panel", .{});
            std.process.exit(1);
        },
        .unavailable => ipc.send(std.heap.c_allocator, command) catch |err| {
            std.log.err("cannot reach the panel: {s}", .{@errorName(err)});
            std.process.exit(1);
        },
    };
    defer std.heap.c_allocator.free(reply);
    if (!std.mem.eql(u8, reply, "ok")) {
        std.log.err("{s}", .{reply});
        std.process.exit(1);
    }
}

test {
    _ = @import("slideshow.zig");
    _ = @import("desktop.zig");
}

test {
    _ = @import("position.zig");
    _ = @import("ipc.zig");
}

test {
    _ = @import("notifications.zig");
    _ = @import("notifylog.zig");
    _ = @import("iconfile.zig");
    _ = @import("wallpaper.zig");
    _ = @import("calapp.zig");
    _ = @import("reminders.zig");
    _ = @import("powerwatch.zig");
    _ = @import("linewatch.zig");
    _ = @import("sysevents.zig");
}

test {
    _ = @import("tray.zig");
    _ = @import("applet.zig");
    _ = @import("applets.zig");
}

test {
    _ = @import("quick.zig");
    _ = @import("taskbar_pins.zig");
    _ = @import("pick.zig");
}

test "clock formats with seconds are found" {
    try std.testing.expect(App.formatShowsSeconds("%H:%M:%S"));
    try std.testing.expect(App.formatShowsSeconds("%-I:%M:%-S %p"));
    try std.testing.expect(App.formatShowsSeconds("%T"));
    try std.testing.expect(!App.formatShowsSeconds("%H:%M\n%Y-%m-%d"));
    try std.testing.expect(!App.formatShowsSeconds("100%% %M"));
    try std.testing.expect(!App.formatShowsSeconds("%"));
}
