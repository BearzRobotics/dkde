// SPDX-License-Identifier: GPL-2.0-or-later
//! The taskbar surface for one output (SPEC.md 5.1): start button, a
//! stretching area for the taskbar buttons (M2), and the clock.

const std = @import("std");
const cairo = @import("cairo1");
const gdk = @import("gdk4");
const glib = @import("glib2");
const gtk = @import("gtk4");
const gio = @import("gio2");
const gobject = @import("gobject2");
const common = @import("common");
const calapp = @import("calapp.zig");

const surface = @import("surface.zig");
const Position = @import("position.zig").Position;
const Taskbar = @import("taskbar.zig").Taskbar;
const Tray = @import("tray.zig").Tray;
const Applets = @import("applets.zig").Applets;
const Quick = @import("quick.zig").Quick;
const Desktop = common.desktop.Desktop;

const StartClick = struct { callback: *const fn (*anyopaque) void, data: *anyopaque };

fn onStartClicked(_: *gtk.Button, click: *StartClick) callconv(.c) void {
    click.callback(click.data);
}

fn onStartDestroy(_: *gtk.Button, click: *StartClick) callconv(.c) void {
    std.heap.c_allocator.destroy(click);
}

const task_manager = 0;
const open_settings = 1;

fn onBarRightClick(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, box: *gtk.Box) callconv(.c) void {
    common.contextmenu.show(box.as(gtk.Widget), x, y, &.{
        .{ .label = common.tr("Task Manager"), .id = task_manager },
        .{ .label = common.tr("Settings"), .id = open_settings },
    }, gtk.Box, onBarChosen, box);
}

fn onBarChosen(_: *gtk.Box, id: usize) void {
    switch (id) {
        task_manager => common.appinfo.spawn(std.heap.c_allocator, &.{"dkde-tasks"}),
        open_settings => common.appinfo.spawn(std.heap.c_allocator, &.{"dkde-settings"}),
        else => {},
    }
}

const adjust_time = 0;
const clock_settings = 1;

fn onClockRightClick(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, label: *gtk.Label) callconv(.c) void {
    common.contextmenu.show(label.as(gtk.Widget), x, y, &.{
        .{ .label = common.tr("Adjust date/time"), .id = adjust_time },
        .{ .label = common.tr("Clock format"), .id = clock_settings },
    }, gtk.Label, onClockChosen, label);
}

fn onClockChosen(_: *gtk.Label, id: usize) void {
    // Both live on the Date & time page.
    _ = id;
    common.appinfo.spawn(std.heap.c_allocator, &.{ "dkde-settings", "--page", "datetime" });
}

/// Left click: a month calendar above or beside the clock.
fn onClockClick(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, label: *gtk.Label) callconv(.c) void {
    const popover = gtk.Popover.new();
    popover.as(gtk.Widget).addCssClass("dkde-calendar");
    common.contextmenu.attach(popover, label.as(gtk.Widget));
    const calendar = gtk.Calendar.new();
    const box = gtk.Box.new(.vertical, 6);
    box.append(calendar.as(gtk.Widget));
    const open = gtk.Button.newWithLabel(common.tr("Open in Calendar"));
    open.as(gtk.Widget).setTooltipText(common.tr("Opens your calendar program on the selected day"));
    _ = gtk.Button.signals.clicked.connect(open, *gtk.Calendar, &onOpenCalendar, calendar, .{});
    box.append(open.as(gtk.Widget));
    popover.setChild(box.as(gtk.Widget));
    _ = gtk.Popover.signals.closed.connect(popover, *gtk.Popover, &onCalendarClosed, popover, .{});
    popover.popup();
}

/// The program for calendars: `[panel] calendar-app` when it is set, else the one chosen for .ics files, else dkde-calendar.
fn onOpenCalendar(_: *gtk.Button, calendar: *gtk.Calendar) callconv(.c) void {
    const a = std.heap.c_allocator;
    const date = calendar.getDate();
    defer date.unref();
    var iso_buf: [16]u8 = undefined;
    const iso = calapp.isoDate(&iso_buf, date.getYear(), @intCast(date.getMonth()), @intCast(date.getDayOfMonth()));

    var out: [4][]const u8 = undefined;
    if (common.Config.load(a, "panel.toml")) |loaded| {
        var cfg = loaded;
        defer cfg.deinit();
        if (cfg.getString(a, "panel", "calendar-app", "")) |text| {
            defer a.free(text);
            // A command line, so that "thunderbird -calendar" works.
            if (text.len > 0) return startCalendarCommand(a, text, iso);
        } else |_| {}
    } else |_| {}
    if (gio.AppInfo.getDefaultForType("text/calendar", 0)) |app| {
        defer app.as(gobject.Object).unref();
        // A calendar file is also plain text, so with no calendar program the answer is the text editor.
        if (calapp.claimsCalendars(app.getSupportedTypes())) {
            const exe = std.mem.span(app.getExecutable());
            // Any other program is started by its whole entry: its command may be `flatpak run ...` or `env ...`.
            return if (calapp.takesDate(exe)) common.appinfo.spawn(a, calapp.command(&out, exe, iso)) else common.appinfo.launch(a, app);
        }
    }
    common.appinfo.spawn(a, calapp.command(&out, "dkde-calendar", iso));
}

/// Starts `[panel] calendar-app`, with the day when the program is one that takes it.
fn startCalendarCommand(a: std.mem.Allocator, line: []const u8, iso: []const u8) void {
    const z = a.dupeSentinel(u8, line, 0) catch return;
    defer a.free(z);
    var argc: c_int = 0;
    var argv: [*:null]?[*:0]u8 = undefined;
    if (glib.shellParseArgv(z, &argc, &argv, null) == 0) {
        std.log.warn("[panel] calendar-app is not a command line", .{});
        return;
    }
    defer glib.strfreev(argv);
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    for (argv[0..@intCast(argc)]) |arg| out.append(a, std.mem.span(arg.?)) catch return;
    if (out.items.len == 0) return;
    if (iso.len == 10 and calapp.takesDate(out.items[0])) out.appendSlice(a, &.{ "--date", iso }) catch return;
    common.appinfo.spawn(a, out.items);
}

fn onCalendarClosed(_: *gtk.Popover, popover: *gtk.Popover) callconv(.c) void {
    // Unparent once the close animation is done.
    common.contextmenu.detachLater(popover);
}

/// The Start button's picture: the grid icon, or the picture `start-icon` names (an icon of the theme, or a
/// file; a file that is not an ordinary picture of a usable size gives the grid again).
/// `size` is the side of a picture or theme icon; the grid glyph is drawn smaller beside the word.
fn startPicture(setting: [:0]const u8, size: c_int, alone: bool) *gtk.Widget {
    const grid = struct {
        fn make(side: c_int) *gtk.Widget {
            const icon = gtk.Image.newFromIconName("view-app-grid-symbolic");
            icon.setPixelSize(side);
            return icon.as(gtk.Widget);
        }
    }.make;
    const glyph: c_int = if (alone) size else 16;
    if (setting.len == 0) return grid(glyph);
    if (std.mem.indexOfScalar(u8, setting, '/') == null) {
        const icon = gtk.Image.newFromIconName(setting);
        icon.setPixelSize(size);
        return icon.as(gtk.Widget);
    }
    // Read on the interface's thread: an ordinary file of at most 8 MiB whose header says at most 16 million pixels.
    const pixbuf = @import("gdkpixbuf2");
    var w: c_int = 0;
    var h: c_int = 0;
    if (!common.fsio.isPlainFileUnder(setting, 8 << 20) or pixbuf.Pixbuf.getFileInfo(setting.ptr, &w, &h) == null or @as(i64, w) * h > 16_000_000) {
        std.log.warn("panel.toml start-icon {s} is not a picture of a usable size; the grid icon is shown", .{setting});
        return grid(glyph);
    }
    var err: ?*glib.Error = null;
    const scaled = pixbuf.Pixbuf.newFromFileAtScale(setting.ptr, size, size, 1, &err) orelse {
        if (err) |e| e.free();
        std.log.warn("panel.toml start-icon {s} cannot be read; the grid icon is shown", .{setting});
        return grid(glyph);
    };
    defer scaled.as(gobject.Object).unref();
    const texture = gdk.Texture.newForPixbuf(scaled);
    defer texture.as(gobject.Object).unref();
    const picture = gtk.Picture.newForPaintable(texture.as(gdk.Paintable));
    picture.as(gtk.Widget).setSizeRequest(size, size);
    picture.setCanShrink(0);
    return picture.as(gtk.Widget);
}

pub const Bar = struct {
    allocator: std.mem.Allocator,
    window: *gtk.Window,
    root: *gtk.Box,
    revealer: *gtk.Revealer,
    clock: *gtk.Label,
    /// The day's glyph beside the clock, for a format with @g at one end.
    clock_glyph: *gtk.Label,
    quick_box_widget: *gtk.Widget,
    taskbar: *Taskbar,
    tray_box: *gtk.Box,
    tray: ?*Tray,
    applets_box: *gtk.Box,
    applets: ?*Applets,
    quick_box: *gtk.Box,
    quick: ?*Quick,
    desktops_box: *gtk.Box,
    desktops_scroll: ?*gtk.EventControllerScroll = null,
    desktops_label: ?*gtk.Label = null,
    desktops_popover: ?*gtk.Popover = null,
    position: Position,
    autohide: bool,
    thickness: c_int,
    /// Set while the start menu is open, so an auto-hidden bar stays put.
    keep_open: bool = false,
    expanded: bool = true,
    hide_source: c_uint = 0,

    /// How much of an auto-hidden bar stays at the edge to catch the pointer.
    const sliver = 8;

    pub fn create(
        allocator: std.mem.Allocator,
        monitor: *gdk.Monitor,
        thickness: c_int,
        position: Position,
        autohide: bool,
        start_image: [:0]const u8,
        start_label: bool,
        on_start: *const fn (*anyopaque) void,
        on_start_data: *anyopaque,
        tray: ?*Tray,
        quick: ?*Quick,
        applets: ?*Applets,
    ) !*Bar {
        const autohide_on = autohide;
        const vertical = position.isVertical();
        const window = gtk.Window.new();
        window.as(gtk.Widget).addCssClass("dkde-panel");
        window.as(gtk.Widget).addCssClass(switch (position) {
            .bottom => "pos-bottom",
            .top => "pos-top",
            .left => "pos-left",
            .right => "pos-right",
        });
        if (vertical) window.as(gtk.Widget).addCssClass("vertical");

        const root = gtk.Box.new(if (vertical) .vertical else .horizontal, 0);
        root.as(gtk.Widget).addCssClass("dkde-panel-body");
        // The bar slides in and out inside a surface that never changes size,
        // so revealing it needs no round trip to the compositor.
        const revealer = gtk.Revealer.new();
        revealer.setTransitionType(switch (position) {
            .bottom => .slide_up,
            .top => .slide_down,
            .left => .slide_right,
            .right => .slide_left,
        });
        revealer.setTransitionDuration(if (autohide_on) 150 else 0);
        revealer.setRevealChild(1);
        revealer.setChild(root.as(gtk.Widget));
        // GTK only delivers pointer events over widgets, and a collapsed
        // revealer is none: an invisible strip at the screen edge is what the
        // pointer touches to bring an auto-hidden bar back.
        const overlay = gtk.Overlay.new();
        overlay.setChild(revealer.as(gtk.Widget));
        const edge = gtk.Box.new(.horizontal, 0);
        edge.as(gtk.Widget).addCssClass("dkde-panel-edge");
        switch (position) {
            .bottom => {
                edge.as(gtk.Widget).setSizeRequest(-1, sliver);
                edge.as(gtk.Widget).setValign(.end);
            },
            .top => {
                edge.as(gtk.Widget).setSizeRequest(-1, sliver);
                edge.as(gtk.Widget).setValign(.start);
            },
            .left => {
                edge.as(gtk.Widget).setSizeRequest(sliver, -1);
                edge.as(gtk.Widget).setHalign(.start);
            },
            .right => {
                edge.as(gtk.Widget).setSizeRequest(sliver, -1);
                edge.as(gtk.Widget).setHalign(.end);
            },
        }
        if (autohide_on) overlay.addOverlay(edge.as(gtk.Widget));
        window.setChild(overlay.as(gtk.Widget));

        // The Start button: a grid icon and the word, as one flat button, or the picture alone.
        const start = gtk.Button.new();
        const start_content = gtk.Box.new(.horizontal, 8);
        // Alone it has no coloured button behind it and grows with the bar.
        const size: c_int = if (start_label) 24 else std.math.clamp(thickness - 10, 16, 48);
        start_content.append(startPicture(start_image, size, !start_label));
        if (start_label and !vertical) start_content.append(gtk.Label.new(common.tr("Start")).as(gtk.Widget));
        if (!start_label) {
            start_content.as(gtk.Widget).setHalign(.center);
            start.as(gtk.Widget).addCssClass("dkde-start-icon");
            start.as(gtk.Widget).setTooltipText(common.tr("Start"));
        }
        start.setChild(start_content.as(gtk.Widget));
        start.as(gtk.Widget).addCssClass("dkde-start");
        const click = try std.heap.c_allocator.create(StartClick);
        click.* = .{ .callback = on_start, .data = on_start_data };
        _ = gtk.Button.signals.clicked.connect(start, *StartClick, &onStartClicked, click, .{});
        _ = gtk.Widget.signals.destroy.connect(start, *StartClick, &onStartDestroy, click, .{});
        root.append(start.as(gtk.Widget));

        // Virtual desktop switcher, shown when there is more than one desktop.
        const desktops_box = gtk.Box.new(if (vertical) .vertical else .horizontal, 2);
        desktops_box.as(gtk.Widget).addCssClass("dkde-desktops");
        desktops_box.as(gtk.Widget).setVisible(0);

        const taskbar = try Taskbar.create(allocator, vertical);
        errdefer taskbar.destroy();
        if (vertical) taskbar.box.as(gtk.Widget).setVexpand(1) else taskbar.box.as(gtk.Widget).setHexpand(1);
        root.append(taskbar.box.as(gtk.Widget));

        const bar_click = gtk.GestureClick.new();
        bar_click.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(bar_click, *gtk.Box, &onBarRightClick, taskbar.box, .{});
        taskbar.box.as(gtk.Widget).addController(bar_click.as(gtk.EventController));

        // The virtual desktop indicator sits with the other system icons.
        root.append(desktops_box.as(gtk.Widget));

        // The user's own applets (see applets.zig), left of the tray.
        const applets_box = gtk.Box.new(if (vertical) .vertical else .horizontal, 4);
        applets_box.as(gtk.Widget).addCssClass("dkde-applets");
        root.append(applets_box.as(gtk.Widget));

        // Status icons of apps (StatusNotifierItem), left of the clock.
        const tray_box = gtk.Box.new(if (vertical) .vertical else .horizontal, 4);
        tray_box.as(gtk.Widget).addCssClass("dkde-tray");
        tray_box.as(gtk.Widget).setVisible(0);
        root.append(tray_box.as(gtk.Widget));

        // Quick settings: network, sound and battery status, with a flyout.
        const quick_box = gtk.Box.new(if (vertical) .vertical else .horizontal, 0);
        quick_box.as(gtk.Widget).addCssClass("dkde-quick");
        root.append(quick_box.as(gtk.Widget));

        const clock = gtk.Label.new(null);
        clock.as(gtk.Widget).addCssClass("dkde-clock");
        // Only a vertical bar is narrow enough to need the clock to wrap.
        clock.setWrap(@intFromBool(vertical));
        clock.setJustify(.center);
        const clock_left = gtk.GestureClick.new();
        clock_left.as(gtk.GestureSingle).setButton(1);
        _ = gtk.GestureClick.signals.pressed.connect(clock_left, *gtk.Label, &onClockClick, clock, .{});
        clock.as(gtk.Widget).addController(clock_left.as(gtk.EventController));
        const clock_right = gtk.GestureClick.new();
        clock_right.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(clock_right, *gtk.Label, &onClockRightClick, clock, .{});
        clock.as(gtk.Widget).addController(clock_right.as(gtk.EventController));

        // A click on the glyph is a click on the clock.
        const clock_glyph = gtk.Label.new(null);
        clock_glyph.as(gtk.Widget).addCssClass("dkde-clock-glyph");
        clock_glyph.as(gtk.Widget).setVisible(0);
        const glyph_left = gtk.GestureClick.new();
        glyph_left.as(gtk.GestureSingle).setButton(1);
        _ = gtk.GestureClick.signals.pressed.connect(glyph_left, *gtk.Label, &onClockClick, clock, .{});
        clock_glyph.as(gtk.Widget).addController(glyph_left.as(gtk.EventController));
        const glyph_right = gtk.GestureClick.new();
        glyph_right.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(glyph_right, *gtk.Label, &onClockRightClick, clock, .{});
        clock_glyph.as(gtk.Widget).addController(glyph_right.as(gtk.EventController));
        root.append(clock_glyph.as(gtk.Widget));
        root.append(clock.as(gtk.Widget));

        const self = try allocator.create(Bar);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .window = window,
            .root = root,
            .revealer = revealer,
            .clock = clock,
            .clock_glyph = clock_glyph,
            .quick_box_widget = quick_box.as(gtk.Widget),
            .taskbar = taskbar,
            .tray_box = tray_box,
            .tray = tray,
            .applets_box = applets_box,
            .applets = applets,
            .quick_box = quick_box,
            .quick = quick,
            .desktops_box = desktops_box,
            .position = position,
            .autohide = autohide_on,
            .thickness = thickness,
        };

        surface.setup(window, .{
            .name_space = "dkde-panel",
            .layer = .top,
            .monitor = monitor,
            .anchors = position.anchors(),
            // An auto-hidden bar floats over windows instead of pushing them.
            .exclusive_zone = if (autohide_on) 0 else thickness,
            .size = thickness,
        });
        self.applySize(true);

        if (autohide_on) {
            const motion = gtk.EventControllerMotion.new();
            _ = gtk.EventControllerMotion.signals.enter.connect(motion, *Bar, &onEnter, self, .{});
            _ = gtk.EventControllerMotion.signals.leave.connect(motion, *Bar, &onLeave, self, .{});
            window.as(gtk.Widget).addController(motion.as(gtk.EventController));
        }
        if (tray) |t| t.addBox(tray_box);
        if (applets) |ap| ap.addBox(applets_box);
        if (quick) |q| q.addBox(quick_box);
        if (autohide_on) {
            _ = gtk.Widget.signals.map.connect(window, *Bar, &onMap, self, .{});
            self.expanded = false;
            if (glib.getenv("DKDE_KEEP_SHOWN") == null) revealer.setRevealChild(0);
        }
        window.present();
        return self;
    }

    pub fn destroy(self: *Bar) void {
        if (self.hide_source != 0) _ = glib.Source.remove(self.hide_source);
        if (self.tray) |t| t.removeBox(self.tray_box);
        if (self.applets) |ap| ap.removeBox(self.applets_box);
        if (self.quick) |q| q.removeBox(self.quick_box);
        // Widgets first: their destroy handlers still use the taskbar's entries.
        self.window.destroy();
        self.taskbar.destroy();
        self.allocator.destroy(self);
    }

    /// An auto-hidden bar stays the same size (see `create`); only the part of it
    /// that is shown changes. While hidden, only a thin strip at the screen edge
    /// takes pointer input, so the transparent rest does not block windows.
    fn applySize(self: *Bar, _: bool) void {
        const t: c_int = self.thickness;
        // The window keeps its size even while the bar inside it is slid away.
        if (self.position.isVertical()) {
            self.window.as(gtk.Widget).setSizeRequest(self.thickness, -1);
        } else {
            self.window.as(gtk.Widget).setSizeRequest(-1, self.thickness);
        }
        if (self.position.isVertical()) {
            self.root.as(gtk.Widget).setSizeRequest(self.thickness, -1);
            self.window.setDefaultSize(t, 0);
        } else {
            self.root.as(gtk.Widget).setSizeRequest(-1, self.thickness);
            self.window.setDefaultSize(0, t);
        }
        surface.span(self.window, self.position.isVertical(), t);
    }

    const DesktopClick = struct { desktop: *Desktop, index: usize, popover: *gtk.Popover };

    fn onDesktopDestroy(_: *gtk.Button, ctx: *DesktopClick) callconv(.c) void {
        std.heap.c_allocator.destroy(ctx);
    }

    fn onDesktopClicked(_: *gtk.Button, ctx: *DesktopClick) callconv(.c) void {
        ctx.popover.popdown();
        ctx.desktop.activateWorkspace(ctx.index);
    }

    /// Mouse wheel over the icon moves to the next or previous desktop.
    fn onDesktopScroll(_: *gtk.EventControllerScroll, _: f64, dy: f64, d: *Desktop) callconv(.c) c_int {
        if (dy > 0) _ = d.stepWorkspace(1);
        if (dy < 0) _ = d.stepWorkspace(-1);
        return 1;
    }

    fn onDesktopsButton(_: *gtk.Button, popover: *gtk.Popover) callconv(.c) void {
        popover.popup();
    }

    /// One icon for all desktops: it shows the current number, a click opens a
    /// chooser, and the wheel switches.
    pub fn setWorkspaces(self: *Bar, d: *Desktop) void {
        const box = self.desktops_box;
        // Without workspace support the control is hidden, not broken.
        if (!d.has(.workspaces)) return box.as(gtk.Widget).setVisible(0);
        const list = d.workspaces();
        box.as(gtk.Widget).setVisible(@intFromBool(list.len > 1));

        if (self.desktops_popover == null) {
            const button = gtk.Button.new();
            button.as(gtk.Widget).addCssClass("dkde-desktops-button");
            button.setHasFrame(0);
            const content = gtk.Box.new(.horizontal, 5);
            content.append(gtk.Image.newFromIconName("view-grid-symbolic").as(gtk.Widget));
            const label = gtk.Label.new("1");
            content.append(label.as(gtk.Widget));
            button.setChild(content.as(gtk.Widget));
            button.as(gtk.Widget).setTooltipText(common.tr("Virtual desktops"));
            const popover = gtk.Popover.new();
            popover.as(gtk.Widget).addCssClass("dkde-desktops-popover");
            common.contextmenu.attach(popover, button.as(gtk.Widget));
            _ = gtk.Button.signals.clicked.connect(button, *gtk.Popover, &onDesktopsButton, popover, .{});
            box.append(button.as(gtk.Widget));
            const scroll = gtk.EventControllerScroll.new(.{ .vertical = true });
            _ = gtk.EventControllerScroll.signals.scroll.connect(scroll, *Desktop, &onDesktopScroll, d, .{});
            button.as(gtk.Widget).addController(scroll.as(gtk.EventController));
            self.desktops_scroll = scroll;
            self.desktops_label = label;
            self.desktops_popover = popover;
        }

        // The current number on the icon.
        if (self.desktops_label) |label| {
            var buf: [8]u8 = undefined;
            const active = (d.activeWorkspace() orelse 0) + 1;
            label.setText(std.fmt.bufPrintSentinel(&buf, "{d}", .{active}, 0) catch "");
        }

        // The chooser: one button per desktop, in rows of five.
        const popover = self.desktops_popover.?;
        const grid = gtk.Grid.new();
        grid.setRowSpacing(4);
        grid.setColumnSpacing(4);
        common.widgets.margins(grid.as(gtk.Widget), 8);
        for (list, 0..) |item, i| {
            var buf: [16]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&buf, "{d}", .{i + 1}, 0) catch continue;
            const button = gtk.Button.newWithLabel(text);
            button.as(gtk.Widget).addCssClass("dkde-desktop");
            if (item.active) button.as(gtk.Widget).addCssClass("active");
            if (item.urgent) button.as(gtk.Widget).addCssClass("urgent");
            const ctx = std.heap.c_allocator.create(DesktopClick) catch continue;
            ctx.* = .{ .desktop = d, .index = i, .popover = popover };
            _ = gtk.Button.signals.clicked.connect(button, *DesktopClick, &onDesktopClicked, ctx, .{});
            _ = gtk.Widget.signals.destroy.connect(button, *DesktopClick, &onDesktopDestroy, ctx, .{});
            grid.attach(button.as(gtk.Widget), @intCast(i % 5), @intCast(i / 5), 1, 1);
        }
        popover.setChild(grid.as(gtk.Widget));
    }

    pub fn setThickness(self: *Bar, thickness: c_int) void {
        self.thickness = thickness;
        self.applySize(self.expanded);
        surface.setExclusiveZone(self.window, if (self.autohide) 0 else thickness);
    }

    fn expand(self: *Bar) void {
        if (self.hide_source != 0) {
            _ = glib.Source.remove(self.hide_source);
            self.hide_source = 0;
        }
        if (self.expanded) return;
        self.expanded = true;
        self.revealer.setRevealChild(1);
        self.applyInputRegion();
    }

    fn collapse(self: *Bar) void {
        if (!self.autohide or self.keep_open) return;
        self.expanded = false;
        self.revealer.setRevealChild(0);
        self.applyInputRegion();
    }

    fn onMap(_: *gtk.Window, self: *Bar) callconv(.c) void {
        self.applyInputRegion();
    }

    fn applyInputRegion(self: *Bar) void {
        if (!self.autohide) return;
        const native: *gtk.Native = @ptrCast(self.window);
        const gdk_surface = native.getSurface() orelse return;
        if (self.expanded or glib.getenv("DKDE_NO_REGION") != null) return gdk_surface.setInputRegion(null);
        const wide = 32767;
        const t = self.thickness;
        const rect: cairo.RectangleInt = switch (self.position) {
            .bottom => .{ .x = 0, .y = t - sliver, .width = wide, .height = sliver },
            .top => .{ .x = 0, .y = 0, .width = wide, .height = sliver },
            .left => .{ .x = 0, .y = 0, .width = sliver, .height = wide },
            .right => .{ .x = t - sliver, .y = 0, .width = sliver, .height = wide },
        };
        const region = cairo.Region.createRectangle(&rect);
        defer region.destroy();
        gdk_surface.setInputRegion(region);
    }

    /// Called when the start menu closes: an auto-hidden bar may hide again.
    pub fn menuClosed(self: *Bar) void {
        self.keep_open = false;
        if (self.autohide) self.scheduleHide();
    }

    fn scheduleHide(self: *Bar) void {
        if (self.hide_source != 0) return;
        self.hide_source = glib.timeoutAdd(500, onHideTimer, self);
    }

    fn onHideTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Bar = @ptrCast(@alignCast(data.?));
        self.hide_source = 0;
        self.collapse();
        return 0;
    }

    fn onEnter(_: *gtk.EventControllerMotion, _: f64, _: f64, self: *Bar) callconv(.c) void {
        self.expand();
    }

    fn onLeave(_: *gtk.EventControllerMotion, self: *Bar) callconv(.c) void {
        if (!self.keep_open) self.scheduleHide();
    }

    pub fn setClockText(self: *Bar, text: [:0]const u8) void {
        self.showGlyph(false, false);
        self.clock.setText(text);
    }

    /// `text` as the clock with `glyph` (Rosquin Glyphs characters) beside it,
    /// nearly as tall as the bar is thick. The font's line box is its drawing
    /// square, so centring the label centres the glyph.
    pub fn setClockGlyph(self: *Bar, text: [:0]const u8, glyph: []const u8, before: bool) void {
        const px = std.math.clamp(self.thickness - 6, 16, 40);
        var buf: [256]u8 = undefined;
        // Pango sizes are 1024ths of a point; a point is 4/3 pixel.
        const markup = std.fmt.bufPrintSentinel(&buf, "<span font_family=\"Rosquin Glyphs\" size=\"{d}\">{s}</span>", .{ px * 768, glyph }, 0) catch return;
        self.clock_glyph.setMarkup(markup);
        self.clock.setText(text);
        self.showGlyph(true, before);
    }

    fn showGlyph(self: *Bar, visible: bool, before: bool) void {
        const glyph = self.clock_glyph.as(gtk.Widget);
        const clock = self.clock.as(gtk.Widget);
        glyph.setVisible(@intFromBool(visible));
        clock.removeCssClass("glyph-before");
        clock.removeCssClass("glyph-after");
        glyph.removeCssClass("glyph-before");
        glyph.removeCssClass("glyph-after");
        if (!visible) return;
        const side = if (before) "glyph-before" else "glyph-after";
        clock.addCssClass(side);
        glyph.addCssClass(side);
        self.root.reorderChildAfter(glyph, if (before) self.quick_box_widget else clock);
    }

    /// Pango markup, for a clock format with the Rosquin glyph (@g).
    pub fn setClockMarkup(self: *Bar, markup: [:0]const u8) void {
        self.clock.setMarkup(markup);
    }
};
