// SPDX-License-Identifier: GPL-2.0-or-later
//! A small popup menu of text items, used for the right-click menus of the
//! panel and the start menu (SPEC.md 5.7).

const std = @import("std");
const glib = @import("glib2");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const gtk = @import("gtk4");

pub const Item = struct {
    label: [:0]const u8,
    /// Passed back to the callback.
    id: usize,
    enabled: bool = true,
};

extern fn g_signal_connect_object(instance: *anyopaque, detailed_signal: [*:0]const u8, handler: *const anyopaque, gobject: *anyopaque, connect_flags: c_int) c_ulong;

/// X11 without a compositing manager draws the margin a popover keeps for its shadow as a black box
/// around the menu; there, menus are drawn without a shadow.
fn onWayland() bool {
    const display = gdk.Display.getDefault() orelse return true;
    return std.mem.startsWith(u8, std.mem.span(display.getName()), "wayland");
}

/// Makes `popover` a child of `parent` that leaves when `parent` goes. A
/// popover is not a child GTK takes down by itself: one left on a widget that
/// is destroyed, while open or not, is reported and may be used after it is
/// freed. The connection ends by itself if the popover goes first.
pub fn attach(popover: *gtk.Popover, parent: *gtk.Widget) void {
    // Without a compositing manager the arrow's corner of an X11 popover is drawn black.
    if (!onWayland()) popover.setHasArrow(0);
    popover.as(gtk.Widget).setParent(parent);
    _ = g_signal_connect_object(parent, "destroy", @ptrCast(&onParentGone), popover, 0);
}

fn onParentGone(_: *gtk.Widget, popover: *gtk.Popover) callconv(.c) void {
    if (popover.as(gtk.Widget).getParent() != null) popover.as(gtk.Widget).unparent();
}

/// Takes a closed popover off its parent once the signal that closed it has
/// run (doing it inside the signal can crash GTK). Safe if the parent, and so
/// the popover's place, is gone by then.
pub fn detachLater(popover: *gtk.Popover) void {
    _ = popover.as(gobject.Object).ref();
    _ = glib.idleAdd(unparentIdle, popover);
}

/// Pops up `items` next to (`x`, `y`) in `parent`. `callback(data, id)` runs
/// when one is chosen. The popup frees itself when it closes.
pub fn show(
    parent: *gtk.Widget,
    x: f64,
    y: f64,
    items: []const Item,
    comptime Data: type,
    callback: *const fn (*Data, usize) void,
    data: *Data,
) void {
    const popover = gtk.Popover.new();
    popover.as(gtk.Widget).addCssClass("dkde-context-menu");
    if (!onWayland()) popover.as(gtk.Widget).addCssClass("dkde-no-shadow");
    attach(popover, parent);
    popover.setHasArrow(0);
    const rect: gdk.Rectangle = .{ .f_x = @intFromFloat(x), .f_y = @intFromFloat(y), .f_width = 1, .f_height = 1 };
    popover.setPointingTo(&rect);
    _ = gtk.Popover.signals.closed.connect(popover, *gtk.Popover, &onClosed, popover, .{});

    const box = gtk.Box.new(.vertical, 0);
    popover.setChild(box.as(gtk.Widget));

    const Ctx = struct {
        popover: *gtk.Popover,
        callback: *const fn (*Data, usize) void,
        data: *Data,
        id: usize,

        fn onClicked(_: *gtk.Button, ctx: *@This()) callconv(.c) void {
            // The choice may take the menu's parent down, and `ctx` with it.
            const chosen = .{ ctx.callback, ctx.data, ctx.id };
            ctx.popover.popdown();
            chosen[0](chosen[1], chosen[2]);
        }

        fn onDestroy(_: *gtk.Button, ctx: *@This()) callconv(.c) void {
            std.heap.c_allocator.destroy(ctx);
        }
    };

    for (items) |item| {
        const button = gtk.Button.newWithLabel(item.label);
        button.setHasFrame(0);
        button.as(gtk.Widget).setSensitive(@intFromBool(item.enabled));
        if (button.getChild()) |child| {
            const label: *gtk.Label = @ptrCast(@alignCast(child));
            label.setXalign(0);
        }
        const ctx = std.heap.c_allocator.create(Ctx) catch return;
        ctx.* = .{ .popover = popover, .callback = callback, .data = data, .id = item.id };
        _ = gtk.Button.signals.clicked.connect(button, *Ctx, &Ctx.onClicked, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(button, *Ctx, &Ctx.onDestroy, ctx, .{});
        box.append(button.as(gtk.Widget));
    }
    popover.popup();
}

fn onClosed(_: *gtk.Popover, popover: *gtk.Popover) callconv(.c) void {
    detachLater(popover);
}

fn unparentIdle(data: ?*anyopaque) callconv(.c) c_int {
    const popover: *gtk.Popover = @ptrCast(@alignCast(data.?));
    if (popover.as(gtk.Widget).getParent() != null) popover.as(gtk.Widget).unparent();
    popover.as(gobject.Object).unref();
    return 0;
}

/// GTK's menu popovers wrap their items in scrolled windows, and a tall menu in a
/// short parent then shows scroll bars (more than one, nested). Context menus here
/// are short lists that should simply be as tall as they are, so switch them off.
pub fn noScrollBars(popover: *gtk.PopoverMenu) void {
    // Under X11 a menu with its scroll windows forced to full height closed the
    // moment it opened (Task Manager's row menu never showed), so leave them.
    if (!onWayland()) return;
    noScrollIn(popover.as(gtk.Widget));
}

fn noScrollIn(widget: *gtk.Widget) void {
    if (gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(widget)), gtk.ScrolledWindow.getGObjectType()) != 0) {
        const sw: *gtk.ScrolledWindow = @ptrCast(@alignCast(widget));
        sw.setPolicy(.never, .never);
        sw.setPropagateNaturalHeight(1);
        sw.setPropagateNaturalWidth(1);
    }
    var child = widget.getFirstChild();
    while (child) |c| : (child = c.getNextSibling()) noScrollIn(c);
}
