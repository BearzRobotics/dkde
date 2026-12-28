// SPDX-License-Identifier: GPL-2.0-or-later
//! The window that adds, renames, recolours and removes local calendars. Events on a removed calendar are
//! kept (they just are on none).

const std = @import("std");
const common = @import("common");
const gtk = @import("gtk4");
const gobject = @import("gobject2");
const glib = @import("glib2");
const main = @import("main.zig");
const calendars = @import("calendars.zig");

const events = common.events;
const App = main.CalendarApp;

const color_names = std.enums.values(events.Color);

const Manager = struct {
    app: *App,
    /// Its own: the state is freed in an idle, which may follow the app's end.
    allocator: std.mem.Allocator,
    window: *gtk.Window,
    list: *gtk.Box,
    /// Set when the window is destroyed; its rows are destroyed after that and
    /// their handlers still run, so the state is freed later, in an idle.
    dead: bool = false,
};

const Row = struct {
    manager: *Manager,
    gpa: std.mem.Allocator,
    id: []u8,
    name: *gtk.Entry,
    color: *gtk.DropDown,
};

var open_manager: ?*Manager = null;

pub fn open(app: *App) void {
    if (open_manager) |m| {
        m.window.present();
        return;
    }
    const a = app.allocator;
    const m = a.create(Manager) catch return;
    m.* = .{ .app = app, .allocator = a, .window = gtk.Window.new(), .list = gtk.Box.new(.vertical, 8) };
    open_manager = m;
    const w = m.window;
    w.setTitle(common.tr("Calendars"));
    w.setModal(1);
    w.setTransientFor(app.window.as(gtk.Window));
    w.setDefaultSize(460, 380);
    w.as(gtk.Widget).addCssClass("dkde");
    common.dialogs.closeOnEscape(w);
    const root = gtk.Box.new(.vertical, 10);
    inline for (.{ "setMarginTop", "setMarginBottom", "setMarginStart", "setMarginEnd" }) |f| @field(gtk.Widget, f)(root.as(gtk.Widget), 14);
    const hint = gtk.Label.new(common.tr("Keep work, clients and personal events apart. A calendar's colour is used for its events that have no colour of their own."));
    hint.setWrap(1);
    hint.setXalign(0);
    hint.as(gtk.Widget).addCssClass("dim-label");
    root.append(hint.as(gtk.Widget));
    const scroll = gtk.ScrolledWindow.new();
    scroll.setChild(m.list.as(gtk.Widget));
    scroll.as(gtk.Widget).setVexpand(1);
    root.append(scroll.as(gtk.Widget));
    const add = gtk.Button.newWithLabel(common.tr("New calendar"));
    add.as(gtk.Widget).setHalign(.start);
    _ = gtk.Button.signals.clicked.connect(add, *Manager, &onAdd, m, .{});
    root.append(add.as(gtk.Widget));
    w.setChild(root.as(gtk.Widget));
    _ = gtk.Widget.signals.destroy.connect(w, *Manager, &onDestroy, m, .{});
    fill(m);
    w.present();
}

fn onDestroy(_: *gtk.Window, m: *Manager) callconv(.c) void {
    open_manager = null;
    m.dead = true;
    _ = glib.idleAdd(freeManager, m);
}

fn freeManager(data: ?*anyopaque) callconv(.c) c_int {
    const m: *Manager = @ptrCast(@alignCast(data.?));
    m.allocator.destroy(m);
    return 0;
}

fn colorIndex(c: events.Color) u32 {
    for (color_names, 0..) |n, i| if (n == c) return @intCast(i);
    return 0;
}

fn fill(m: *Manager) void {
    common.widgets.clear(m.list);
    var names: [color_names.len + 1]?[*:0]const u8 = undefined;
    inline for (std.enums.values(events.Color), 0..) |c, i| names[i] = common.tr(colorLabel(c)).ptr;
    names[color_names.len] = null;
    for (m.app.cals.items) |cal| {
        const row = gtk.Box.new(.horizontal, 8);
        const entry = gtk.Entry.new();
        entry.as(gtk.Widget).setHexpand(1);
        const nz = m.app.allocator.dupeSentinel(u8, cal.name, 0) catch continue;
        defer m.app.allocator.free(nz);
        entry.as(gtk.Editable).setText(nz);
        const color = gtk.DropDown.newFromStrings(@ptrCast(&names));
        color.setSelected(colorIndex(cal.color));
        const del = gtk.Button.newFromIconName("user-trash-symbolic");
        del.as(gtk.Widget).setTooltipText(common.tr("Remove this calendar (its events are kept)"));
        const r = m.app.allocator.create(Row) catch continue;
        r.* = .{ .manager = m, .gpa = m.app.allocator, .id = m.app.allocator.dupe(u8, cal.id) catch continue, .name = entry, .color = color };
        _ = gtk.Entry.signals.activate.connect(entry, *Row, &onChanged, r, .{});
        _ = gtk.Widget.signals.destroy.connect(row, *Row, &onRowGone, r, .{});
        _ = gobject.Object.signals.notify.connect(color, *Row, &onColor, r, .{ .detail = "selected" });
        _ = gtk.Button.signals.clicked.connect(del, *Row, &onDelete, r, .{});
        // Leaving the box also keeps the name.
        const focus = gtk.EventControllerFocus.new();
        _ = gtk.EventControllerFocus.signals.leave.connect(focus, *Row, &onLeave, r, .{});
        entry.as(gtk.Widget).addController(focus.as(gtk.EventController));
        row.append(entry.as(gtk.Widget));
        row.append(color.as(gtk.Widget));
        row.append(del.as(gtk.Widget));
        m.list.append(row.as(gtk.Widget));
    }
}

fn colorLabel(c: events.Color) [:0]const u8 {
    return switch (c) {
        .default => "Default",
        .red => "Red",
        .orange => "Orange",
        .yellow => "Yellow",
        .green => "Green",
        .teal => "Teal",
        .blue => "Blue",
        .purple => "Purple",
        .pink => "Pink",
        .gray => "Gray",
    };
}

fn onRowGone(_: *gtk.Box, r: *Row) callconv(.c) void {
    r.gpa.free(r.id);
    r.gpa.destroy(r);
}

fn store(r: *Row) void {
    if (r.manager.dead) return;
    const app = r.manager.app;
    const typed = std.mem.trim(u8, std.mem.span(r.name.as(gtk.Editable).getText()), " ");
    if (typed.len == 0) return;
    const cal: calendars.Calendar = .{ .id = r.id, .name = typed, .color = color_names[@min(r.color.getSelected(), color_names.len - 1)] };
    calendars.save(app.allocator, &app.cfg, cal) catch return;
    app.calendarsEdited();
}

fn onChanged(_: *gtk.Entry, r: *Row) callconv(.c) void {
    store(r);
}

fn onLeave(_: *gtk.EventControllerFocus, r: *Row) callconv(.c) void {
    store(r);
}

fn onColor(_: *gtk.DropDown, _: *gobject.ParamSpec, r: *Row) callconv(.c) void {
    store(r);
}

fn onDelete(_: *gtk.Button, r: *Row) callconv(.c) void {
    const m = r.manager;
    if (m.dead) return;
    calendars.remove(m.app.allocator, &m.app.cfg, r.id) catch return;
    m.app.calendarsEdited();
    fill(m);
}

fn onAdd(_: *gtk.Button, m: *Manager) callconv(.c) void {
    const app = m.app;
    if (app.cals.items.len >= calendars.max_calendars) return;
    const id = calendars.idFor(app.allocator, "New calendar", app.cals.items) catch return;
    defer app.allocator.free(id);
    calendars.save(app.allocator, &app.cfg, .{ .id = id, .name = "New calendar" }) catch return;
    app.calendarsEdited();
    fill(m);
}
