// SPDX-License-Identifier: GPL-2.0-or-later
//! The taskbar widget (SPEC.md 5.1): one button per window, or one per
//! application when windows are combined. A combined button shows a count and
//! opens a list of its windows; icon-only mode hides the titles.

const std = @import("std");
const pick = @import("pick.zig");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const giounix = @import("giounix2");
const pins = @import("taskbar_pins.zig");
const Toplevel = common.desktop.Window;

pub const Options = struct {
    /// One button per application instead of per window.
    group: bool = true,
    /// Show window titles next to the icons.
    labels: bool = true,
    /// Desktop file IDs pinned to the taskbar, in order.
    pinned: []const []const u8 = &.{},
};

/// The buttons' keys as they were last arranged, dragged ones where they were dropped. Shared by every
/// bar and kept across a rebuild of the bars (a settings change makes new ones).
var arranged: std.ArrayList([]u8) = .empty;

fn arrangedIndex(key: []const u8) ?usize {
    for (arranged.items, 0..) |k, i| if (std.mem.eql(u8, k, key)) return i;
    return null;
}

pub const Taskbar = struct {
    allocator: std.mem.Allocator,
    box: *gtk.Box,
    /// Buttons by key: `app:<app_id>` when combined, `win:<address>` otherwise.
    buttons: std.StringHashMapUnmanaged(*Entry) = .empty,
    /// On a left or right panel the buttons stack top to bottom.
    vertical: bool = false,
    /// A button being dragged to another place: its key (owned), and the button it last changed
    /// places with, so that buttons of different widths do not swap back and forth.
    drag_key: ?[]u8 = null,
    drag_over: ?*gtk.Widget = null,
    dragging: bool = false,
    drag_start: [2]f64 = .{ 0, 0 },

    const Entry = struct {
        taskbar: *Taskbar,
        key: []u8,
        /// The windows this button stands for.
        members: std.ArrayList(*Toplevel) = .empty,
        /// The window that clicks and the menu act on; null for a pinned app that is not running.
        toplevel: ?*Toplevel,
        /// The window of this button that was in front most recently (checked against `members` before use).
        last: ?*Toplevel = null,
        /// The desktop file ID when this button is a pinned app.
        pin_id: ?[]u8 = null,
        open_item: *gtk.Button,
        close_item: *gtk.Button,
        pin_item: *gtk.Button,
        button: *gtk.Button,
        icon: *gtk.Image,
        label: *gtk.Label,
        count: *gtk.Label,
        /// The number of windows as a badge on the icon (icon-only mode); `count` is the one beside a title.
        badge: *gtk.Label,
        /// Pending show or hide of the window list that hovering brings up (a glib source id, 0 for none).
        hover_timer: c_uint = 0,
        over_button: bool = false,
        over_list: bool = false,
        menu: *gtk.Popover,
        restore: *gtk.Button,
        maximize: *gtk.Button,
        close_all: *gtk.Button,
        list_popover: *gtk.Popover,
        list_box: *gtk.Box,
    };

    pub fn create(allocator: std.mem.Allocator, vertical: bool) !*Taskbar {
        const self = try allocator.create(Taskbar);
        const box = gtk.Box.new(if (vertical) .vertical else .horizontal, 2);
        box.as(gtk.Widget).addCssClass("dkde-taskbar");
        self.* = .{ .allocator = allocator, .box = box, .vertical = vertical };
        // On the bar rather than on a button: the button moves under the pointer. Seen before the
        // button's own click, which a drag takes away.
        const drag = gtk.GestureDrag.new();
        drag.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Taskbar, &onDragBegin, self, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Taskbar, &onDragUpdate, self, .{});
        _ = gtk.GestureDrag.signals.drag_end.connect(drag, *Taskbar, &onDragEnd, self, .{});
        box.as(gtk.Widget).addController(drag.as(gtk.EventController));
        return self;
    }

    /// The bar owns the widget tree; this frees only the bookkeeping.
    pub fn destroy(self: *Taskbar) void {
        var it = self.buttons.valueIterator();
        while (it.next()) |entry| self.freeEntry(entry.*);
        self.buttons.deinit(self.allocator);
        if (self.drag_key) |k| self.allocator.free(k);
        self.allocator.destroy(self);
    }

    /// Puts `ordered` (pinned first) as the buttons were last arranged; new ones go at the end. The
    /// pinned ones keep the saved order among themselves, except while one is being dragged.
    fn arrange(a: std.mem.Allocator, ordered: []*Group, dragging: bool) void {
        var pinned: std.ArrayList(*Group) = .empty;
        defer pinned.deinit(a);
        for (ordered) |g| if (std.mem.startsWith(u8, g.key, "pin:")) pinned.append(a, g) catch return;
        std.mem.sort(*Group, ordered, {}, struct {
            fn less(_: void, x: *Group, y: *Group) bool {
                return (arrangedIndex(x.key) orelse std.math.maxInt(usize)) < (arrangedIndex(y.key) orelse std.math.maxInt(usize));
            }
        }.less);
        if (!dragging) {
            var next: usize = 0;
            for (ordered) |*g| {
                if (!std.mem.startsWith(u8, g.*.key, "pin:")) continue;
                g.* = pinned.items[next];
                next += 1;
            }
        }
        remember(ordered);
    }

    fn remember(ordered: []const *Group) void {
        const c = std.heap.c_allocator;
        for (arranged.items) |k| c.free(k);
        arranged.clearRetainingCapacity();
        for (ordered) |g| {
            const key = c.dupe(u8, g.key) catch return;
            arranged.append(c, key) catch return c.free(key);
        }
    }

    /// The bar's button that `widget` is or is inside.
    fn entryAt(self: *Taskbar, x: f64, y: f64) ?*Entry {
        var widget = self.box.as(gtk.Widget).pick(x, y, .{});
        while (widget) |w| : (widget = w.getParent()) {
            var it = self.buttons.valueIterator();
            while (it.next()) |entry| if (entry.*.button.as(gtk.Widget) == w) return entry.*;
        }
        return null;
    }

    fn onDragBegin(_: *gtk.GestureDrag, x: f64, y: f64, self: *Taskbar) callconv(.c) void {
        if (self.drag_key) |k| self.allocator.free(k);
        self.drag_key = if (self.entryAt(x, y)) |entry| self.allocator.dupe(u8, entry.key) catch null else null;
        self.drag_over = null;
        self.dragging = false;
        self.drag_start = .{ x, y };
    }

    fn onDragUpdate(gesture: *gtk.GestureDrag, dx: f64, dy: f64, self: *Taskbar) callconv(.c) void {
        const key = self.drag_key orelse return;
        const entry = self.buttons.get(key) orelse return;
        if (!self.dragging) {
            if (@abs(if (self.vertical) dy else dx) < 10) return;
            self.dragging = true;
            _ = gesture.as(gtk.Gesture).setState(.claimed);
            cancelHover(entry);
            entry.list_popover.popdown();
            entry.button.as(gtk.Widget).addCssClass("dragged");
        }
        const over = self.entryAt(self.drag_start[0] + dx, self.drag_start[1] + dy) orelse {
            self.drag_over = null;
            return;
        };
        const mine = entry.button.as(gtk.Widget);
        const theirs = over.button.as(gtk.Widget);
        if (theirs == mine) {
            self.drag_over = null;
            return;
        }
        if (self.drag_over == theirs) return;
        self.drag_over = theirs;
        var after = false;
        var next = mine.getNextSibling();
        while (next) |w| : (next = w.getNextSibling()) if (w == theirs) {
            after = true;
        };
        self.box.reorderChildAfter(mine, if (after) theirs else theirs.getPrevSibling());
        self.rememberShown();
    }

    /// Takes the order the buttons are in now.
    fn rememberShown(self: *Taskbar) void {
        const c = std.heap.c_allocator;
        for (arranged.items) |k| c.free(k);
        arranged.clearRetainingCapacity();
        var child = self.box.as(gtk.Widget).getFirstChild();
        while (child) |w| : (child = w.getNextSibling()) {
            var it = self.buttons.valueIterator();
            while (it.next()) |entry| if (entry.*.button.as(gtk.Widget) == w) {
                const key = c.dupe(u8, entry.*.key) catch return;
                arranged.append(c, key) catch return c.free(key);
            };
        }
    }

    fn onDragEnd(_: *gtk.GestureDrag, _: f64, _: f64, self: *Taskbar) callconv(.c) void {
        const key = self.drag_key orelse return;
        defer {
            self.allocator.free(key);
            self.drag_key = null;
        }
        if (!self.dragging) return;
        self.dragging = false;
        if (self.buttons.get(key)) |entry| entry.button.as(gtk.Widget).removeCssClass("dragged");
        var ids: std.ArrayList([]const u8) = .empty;
        defer ids.deinit(self.allocator);
        for (arranged.items) |k| {
            if (std.mem.startsWith(u8, k, "pin:")) ids.append(self.allocator, k["pin:".len..]) catch return;
        }
        pins.reorder(self.allocator, ids.items);
    }

    fn freeEntry(self: *Taskbar, entry: *Entry) void {
        cancelHover(entry);
        // The popovers are children of the button. The entry's reference keeps the button alive until
        // here, whichever of the widget tree and the bookkeeping is torn down first.
        entry.menu.as(gtk.Widget).unparent();
        entry.list_popover.as(gtk.Widget).unparent();
        entry.button.as(gobject.Object).unref();
        entry.members.deinit(self.allocator);
        if (entry.pin_id) |p| self.allocator.free(p);
        self.allocator.free(entry.key);
        self.allocator.destroy(entry);
    }

    const Group = struct {
        key: []u8,
        members: std.ArrayList(*Toplevel) = .empty,
    };

    /// Brings the buttons in line with `list`: adds, updates and removes.
    pub fn sync(self: *Taskbar, list: []const *Toplevel, opts: Options) void {
        const a = self.allocator;

        // 1. Which buttons should exist, and which windows each stands for.
        var groups: std.ArrayList(Group) = .empty;
        defer {
            for (groups.items) |*g| {
                g.members.deinit(a);
                a.free(g.key);
            }
            groups.deinit(a);
        }
        // Windows of a pinned app share the pinned button when combined.
        const pinned_ids = opts.pinned;
        for (list) |t| {
            if (!t.ready) continue;
            const pin: ?[]const u8 = if (pinned_ids.len > 0) common.appinfo.pinnedFor(t.app_id, pinned_ids) else null;
            const key = if (opts.group and pin != null)
                std.fmt.allocPrint(a, "pin:{s}", .{pin.?}) catch continue
            else if (opts.group and t.app_id.len > 0)
                std.fmt.allocPrint(a, "app:{s}", .{t.app_id}) catch continue
            else
                std.fmt.allocPrint(a, "win:{x}", .{@intFromPtr(t)}) catch continue;
            var found: ?*Group = null;
            for (groups.items) |*g| if (std.mem.eql(u8, g.key, key)) {
                found = g;
                break;
            };
            if (found) |g| {
                a.free(key);
                g.members.append(a, t) catch {};
            } else {
                var g: Group = .{ .key = key };
                g.members.append(a, t) catch {};
                groups.append(a, g) catch {
                    g.members.deinit(a);
                    a.free(key);
                };
            }
        }
        // A pinned app with no window keeps an idle launcher button.
        var windowed_pins: usize = 0;
        for (pinned_ids) |p| {
            const key = std.fmt.allocPrint(a, "pin:{s}", .{p}) catch continue;
            var present = false;
            for (groups.items) |g| if (std.mem.eql(u8, g.key, key)) {
                present = true;
            };
            if (present) {
                a.free(key);
                windowed_pins += 1;
                continue;
            }
            groups.append(a, .{ .key = key }) catch a.free(key);
        }
        // Pinned buttons first, in the pinned order, then the rest.
        var ordered: std.ArrayList(*Group) = .empty;
        defer ordered.deinit(a);
        for (pinned_ids) |p| {
            var kb: [320]u8 = undefined;
            const key = std.fmt.bufPrint(&kb, "pin:{s}", .{p}) catch continue;
            for (groups.items) |*g| if (std.mem.eql(u8, g.key, key)) ordered.append(a, g) catch {};
        }
        for (groups.items) |*g| if (!std.mem.startsWith(u8, g.key, "pin:")) ordered.append(a, g) catch {};
        arrange(a, ordered.items, self.dragging);

        // 2. Drop buttons nothing stands behind any more.
        var gone: std.ArrayList([]const u8) = .empty;
        defer gone.deinit(a);
        var keys = self.buttons.keyIterator();
        while (keys.next()) |key| {
            var wanted = false;
            for (groups.items) |g| if (std.mem.eql(u8, g.key, key.*)) {
                wanted = true;
                break;
            };
            if (!wanted) gone.append(a, key.*) catch {};
        }
        for (gone.items) |key| {
            const entry = self.buttons.fetchRemove(key).?.value;
            self.box.remove(entry.button.as(gtk.Widget));
            self.freeEntry(entry);
        }

        // 3. Add the new, refresh every button and put them in order.
        var previous: ?*gtk.Widget = null;
        for (ordered.items) |g| {
            const first: ?*Toplevel = if (g.members.items.len > 0) g.members.items[0] else null;
            const entry = self.buttons.get(g.key) orelse (self.add(g.key, first) catch continue);
            entry.members.clearRetainingCapacity();
            entry.members.appendSlice(a, g.members.items) catch {
                // The windows are not known: nothing may act on one that may be gone.
                entry.toplevel = null;
                continue;
            };
            update(entry, opts);
            self.box.reorderChildAfter(entry.button.as(gtk.Widget), previous);
            previous = entry.button.as(gtk.Widget);
        }
    }

    fn add(self: *Taskbar, key: []const u8, first: ?*Toplevel) !*Entry {
        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        // Everything that can fail on memory is done before the widgets exist: a button left on the bar
        // without its entry would call into freed memory.
        const pin_id: ?[]u8 = if (std.mem.startsWith(u8, key, "pin:")) try self.allocator.dupe(u8, key["pin:".len..]) else null;
        errdefer if (pin_id) |p| self.allocator.free(p);
        try self.buttons.ensureUnusedCapacity(self.allocator, 1);

        const content = gtk.Box.new(.horizontal, 6);
        const icon = gtk.Image.new();
        icon.setPixelSize(20);
        const label = gtk.Label.new(null);
        label.setEllipsize(.end);
        label.setXalign(0);
        label.setWidthChars(14);
        label.setMaxWidthChars(20);
        const count = gtk.Label.new(null);
        count.as(gtk.Widget).addCssClass("dkde-task-count");
        // The icon carries a badge with the number of windows in the corner, for the icon-only bar, so that
        // an app with several windows does not make its button wider.
        const badge = gtk.Label.new(null);
        badge.as(gtk.Widget).addCssClass("dkde-task-badge");
        badge.as(gtk.Widget).setHalign(.end);
        badge.as(gtk.Widget).setValign(.start);
        badge.as(gtk.Widget).setCanTarget(0);
        const overlay = gtk.Overlay.new();
        overlay.setChild(icon.as(gtk.Widget));
        overlay.addOverlay(badge.as(gtk.Widget));
        content.append(overlay.as(gtk.Widget));
        content.append(label.as(gtk.Widget));
        content.append(count.as(gtk.Widget));

        const button = gtk.Button.new();
        _ = button.as(gobject.Object).refSink(); // The entry's own, dropped in freeEntry.
        button.setChild(content.as(gtk.Widget));
        button.as(gtk.Widget).addCssClass("dkde-task");
        // Like Windows: a capped width, left-aligned. The bar only squeezes
        // the buttons (the labels ellipsize) once it runs out of room.
        button.as(gtk.Widget).setHexpand(0);
        button.as(gtk.Widget).setHalign(if (self.vertical) .fill else .start);

        // Right-click menu: Restore/Minimize, Maximize, Close (Close all for stacks).
        const menu = gtk.Popover.new();
        menu.as(gtk.Widget).addCssClass("dkde-task-menu");
        const items = gtk.Box.new(.vertical, 0);
        menu.setChild(items.as(gtk.Widget));
        const open_item = gtk.Button.newWithLabel(common.tr("Open"));
        const restore = gtk.Button.new();
        const maximize = gtk.Button.new();
        const close = gtk.Button.newWithLabel(common.tr("Close"));
        const close_all = gtk.Button.newWithLabel(common.tr("Close all windows"));
        const pin_item = gtk.Button.newWithLabel(common.tr("Pin to taskbar"));
        for ([_]*gtk.Button{ open_item, restore, maximize, close, close_all, pin_item }) |item| {
            item.setHasFrame(0);
            items.append(item.as(gtk.Widget));
        }
        menu.as(gtk.Widget).setParent(button.as(gtk.Widget));

        // The list of windows a stack opens on click.
        const list_popover = gtk.Popover.new();
        list_popover.as(gtk.Widget).addCssClass("dkde-task-list");
        const list_box = gtk.Box.new(.vertical, 0);
        list_popover.setChild(list_box.as(gtk.Widget));
        list_popover.as(gtk.Widget).setParent(button.as(gtk.Widget));
        // Hovering brings the list up and it stays while the pointer is on the button or on the list, so
        // it is not closed by a click elsewhere (autohide would take the pointer and end the hover).
        list_popover.setAutohide(0);

        entry.* = .{
            .taskbar = self,
            .key = owned_key,
            .toplevel = first,
            .pin_id = pin_id,
            .open_item = open_item,
            .close_item = close,
            .pin_item = pin_item,
            .button = button,
            .icon = icon,
            .label = label,
            .count = count,
            .badge = badge,
            .menu = menu,
            .restore = restore,
            .maximize = maximize,
            .close_all = close_all,
            .list_popover = list_popover,
            .list_box = list_box,
        };

        _ = gtk.Button.signals.clicked.connect(button, *Entry, &onClicked, entry, .{});
        _ = gtk.Button.signals.clicked.connect(open_item, *Entry, &onOpenClicked, entry, .{});
        _ = gtk.Button.signals.clicked.connect(pin_item, *Entry, &onPinClicked, entry, .{});
        _ = gtk.Button.signals.clicked.connect(restore, *Entry, &onRestoreClicked, entry, .{});
        _ = gtk.Button.signals.clicked.connect(maximize, *Entry, &onMaximizeClicked, entry, .{});
        _ = gtk.Button.signals.clicked.connect(close, *Entry, &onCloseClicked, entry, .{});
        _ = gtk.Button.signals.clicked.connect(close_all, *Entry, &onCloseAllClicked, entry, .{});

        const clicks = gtk.GestureClick.new();
        clicks.as(gtk.GestureSingle).setButton(0);
        _ = gtk.GestureClick.signals.pressed.connect(clicks, *Entry, &onPressed, entry, .{});
        button.as(gtk.Widget).addController(clicks.as(gtk.EventController));

        // Hover: the window list of an app with several windows.
        const over = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.enter.connect(over, *Entry, &onButtonEnter, entry, .{});
        _ = gtk.EventControllerMotion.signals.leave.connect(over, *Entry, &onButtonLeave, entry, .{});
        button.as(gtk.Widget).addController(over.as(gtk.EventController));
        const over_list = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.enter.connect(over_list, *Entry, &onListEnter, entry, .{});
        _ = gtk.EventControllerMotion.signals.leave.connect(over_list, *Entry, &onListLeave, entry, .{});
        list_popover.as(gtk.Widget).addController(over_list.as(gtk.EventController));

        // Keyboard access to the right-click menu: Menu key or Shift+F10.
        const keys = gtk.EventControllerKey.new();
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Entry, &onKeyPressed, entry, .{});
        button.as(gtk.Widget).addController(keys.as(gtk.EventController));

        self.box.append(button.as(gtk.Widget));
        self.buttons.putAssumeCapacity(owned_key, entry);
        return entry;
    }

    /// The window clicks act on: the active one, else the first that is shown.
    fn representative(entry: *const Entry) *Toplevel {
        for (entry.members.items) |t| if (t.activated) return t;
        for (entry.members.items) |t| if (!t.minimized) return t;
        return entry.members.items[0];
    }

    /// The app a button stands for (pinned, or found from its window).
    fn appInfo(entry: *const Entry) ?*gio.AppInfo {
        if (entry.pin_id) |id| {
            const z = entry.taskbar.allocator.dupeSentinel(u8, id, 0) catch return null;
            defer entry.taskbar.allocator.free(z);
            const d = giounix.DesktopAppInfo.new(z) orelse return null;
            return @ptrCast(d);
        }
        if (entry.members.items.len > 0) return common.appinfo.find(entry.members.items[0].app_id);
        return null;
    }

    /// A pinned app that is not running: just an icon that launches it.
    fn updateIdle(entry: *Entry) void {
        const a = entry.taskbar.allocator;
        const widget = entry.button.as(gtk.Widget);
        entry.toplevel = null;
        entry.label.as(gtk.Widget).setVisible(0);
        entry.count.as(gtk.Widget).setVisible(0);
        entry.badge.as(gtk.Widget).setVisible(0);
        setClass(widget, "icon-only", true);
        setClass(widget, "running", false);
        setClass(widget, "stacked", false);
        setClass(widget, "active", false);
        setClass(widget, "minimized", false);
        setClass(widget, "pinned", true);
        widget.setSizeRequest(-1, -1);
        if (appInfo(entry)) |info| {
            defer info.as(gobject.Object).unref();
            if (info.getIcon()) |icon| entry.icon.setFromGicon(icon) else entry.icon.setFromIconName("application-x-executable");
            const name = a.dupeSentinel(u8, std.mem.span(info.getDisplayName()), 0) catch return;
            defer a.free(name);
            widget.setTooltipText(name);
        } else entry.icon.setFromIconName("application-x-executable");
        entry.open_item.setLabel(common.tr("Open"));
        entry.open_item.as(gtk.Widget).setVisible(1);
        entry.restore.as(gtk.Widget).setVisible(0);
        entry.maximize.as(gtk.Widget).setVisible(0);
        entry.close_item.as(gtk.Widget).setVisible(0);
        entry.close_all.as(gtk.Widget).setVisible(0);
        entry.pin_item.setLabel(common.tr("Unpin from taskbar"));
        entry.pin_item.as(gtk.Widget).setVisible(1);
    }

    fn update(entry: *Entry, opts: Options) void {
        if (entry.members.items.len == 0) return updateIdle(entry);
        const a = entry.taskbar.allocator;
        setClass(entry.button.as(gtk.Widget), "pinned", entry.pin_id != null);
        // Another window of the same app, when it has a desktop entry.
        entry.open_item.setLabel(common.tr("New window"));
        const known = appInfo(entry);
        if (known) |info| info.as(gobject.Object).unref();
        entry.open_item.as(gtk.Widget).setVisible(@intFromBool(known != null));
        entry.restore.as(gtk.Widget).setVisible(1);
        entry.maximize.as(gtk.Widget).setVisible(1);
        entry.close_item.as(gtk.Widget).setVisible(1);
        const rep = representative(entry);
        entry.toplevel = rep;
        const widget = entry.button.as(gtk.Widget);
        const stacked = entry.members.items.len > 1;

        // Text: the window title, or the application's name for a stack.
        var text: []const u8 = rep.title;
        const untitled = rep.title.len == 0;
        var app_name: ?[:0]u8 = null;
        defer if (app_name) |n| a.free(n);
        if (stacked or untitled) {
            if (common.appinfo.find(rep.app_id)) |info| {
                defer info.as(gobject.Object).unref();
                app_name = a.dupeSentinel(u8, std.mem.span(info.getDisplayName()), 0) catch null;
            }
            text = if (app_name) |n| n else rep.app_id;
        }
        const label_text = a.dupeSentinel(u8, text, 0) catch return;
        defer a.free(label_text);
        entry.label.setText(label_text);
        entry.label.as(gtk.Widget).setVisible(@intFromBool(opts.labels));
        setClass(widget, "icon-only", !opts.labels);
        widget.setSizeRequest(if (opts.labels) 48 else -1, -1);

        var tip_buf: [512]u8 = undefined;
        const tip = if (stacked)
            std.fmt.bufPrintSentinel(&tip_buf, "{s} ({d} windows)", .{ text, entry.members.items.len }, 0) catch label_text
        else
            label_text;
        widget.setTooltipText(tip);

        var count_buf: [16]u8 = undefined;
        const number = std.fmt.bufPrintSentinel(&count_buf, "{d}", .{entry.members.items.len}, 0) catch "";
        // With titles the number sits beside them; without, it is a badge on the icon.
        entry.count.setText(number);
        entry.count.as(gtk.Widget).setVisible(@intFromBool(stacked and opts.labels));
        entry.badge.setText(number);
        entry.badge.as(gtk.Widget).setVisible(@intFromBool(stacked and !opts.labels));
        setClass(widget, "running", true);
        setClass(widget, "stacked", stacked);

        var any_active = false;
        var all_minimized = true;
        for (entry.members.items) |t| {
            if (t.activated) {
                any_active = true;
                entry.last = t;
            }
            if (!t.minimized) all_minimized = false;
        }
        setClass(widget, "active", any_active);
        setClass(widget, "minimized", all_minimized);

        setIcon(entry.icon, rep.app_id);

        entry.restore.setLabel(if (rep.minimized) common.tr("Restore") else common.tr("Minimize"));
        entry.maximize.setLabel(if (rep.maximized) common.tr("Unmaximize") else common.tr("Maximize"));
        entry.close_all.as(gtk.Widget).setVisible(@intFromBool(stacked));
        // Pin or unpin, when the window belongs to an app with a desktop entry.
        if (entry.pin_id != null) {
            entry.pin_item.setLabel(common.tr("Unpin from taskbar"));
            entry.pin_item.as(gtk.Widget).setVisible(1);
        } else if (common.appinfo.find(rep.app_id)) |info| {
            info.as(gobject.Object).unref();
            entry.pin_item.setLabel(common.tr("Pin to taskbar"));
            entry.pin_item.as(gtk.Widget).setVisible(1);
        } else entry.pin_item.as(gtk.Widget).setVisible(0);
    }

    fn setIcon(image: *gtk.Image, app_id: []const u8) void {
        if (common.appinfo.find(app_id)) |info| {
            defer info.as(gobject.Object).unref();
            if (info.getIcon()) |icon| {
                image.setFromGicon(icon);
                return;
            }
        }
        image.setFromIconName("application-x-executable");
    }

    fn setClass(widget: *gtk.Widget, class: [:0]const u8, on: bool) void {
        if (on) widget.addCssClass(class) else widget.removeCssClass(class);
    }

    // Left click: activate; if already active, minimize. A stack lists its windows.
    fn onClicked(_: *gtk.Button, entry: *Entry) callconv(.c) void {
        if (entry.members.items.len == 0) return launch(entry);
        if (entry.members.items.len > 1) {
            // No choosing: the window used last comes back (or, with one in front, the next). The hover list
            // is for picking a particular one.
            var active: ?usize = null;
            var last: ?usize = null;
            for (entry.members.items, 0..) |m, i| {
                if (m.activated and !m.minimized) active = i;
                if (entry.last == m) last = i;
            }
            entry.members.items[pick.window(entry.members.items.len, active, last)].activate();
            return;
        }
        const t = entry.toplevel orelse return;
        if (t.activated and !t.minimized) t.setMinimized(true) else t.activate();
    }

    fn launch(entry: *Entry) void {
        const info = appInfo(entry) orelse return;
        defer info.as(gobject.Object).unref();
        common.appinfo.launch(entry.taskbar.allocator, info);
    }

    fn onOpenClicked(_: *gtk.Button, entry: *Entry) callconv(.c) void {
        entry.menu.popdown();
        const info = appInfo(entry) orelse return;
        defer info.as(gobject.Object).unref();
        common.appinfo.launchNewWindow(entry.taskbar.allocator, info);
    }

    fn onPinClicked(_: *gtk.Button, entry: *Entry) callconv(.c) void {
        entry.menu.popdown();
        const info = appInfo(entry) orelse return;
        defer info.as(gobject.Object).unref();
        const id = std.mem.span(info.getId() orelse return);
        pins.toggle(entry.taskbar.allocator, id);
    }

    const ListItem = struct { entry: *Entry, toplevel: *Toplevel };

    fn onListItemDestroy(_: *gtk.Button, item: *ListItem) callconv(.c) void {
        std.heap.c_allocator.destroy(item);
    }

    fn onListItemClicked(_: *gtk.Button, item: *ListItem) callconv(.c) void {
        const entry = item.entry;
        entry.list_popover.popdown();
        // The window may have closed since the list was built.
        if (std.mem.indexOfScalar(*Toplevel, entry.members.items, item.toplevel) == null) return;
        item.toplevel.activate();
    }

    fn cancelHover(entry: *Entry) void {
        if (entry.hover_timer != 0) _ = glib.Source.remove(entry.hover_timer);
        entry.hover_timer = 0;
    }

    fn onHoverShow(data: ?*anyopaque) callconv(.c) c_int {
        const entry: *Entry = @ptrCast(@alignCast(data.?));
        entry.hover_timer = 0;
        if (entry.over_button and entry.members.items.len > 1 and entry.list_popover.as(gtk.Widget).isVisible() == 0) showList(entry);
        return 0;
    }

    fn onHoverHide(data: ?*anyopaque) callconv(.c) c_int {
        const entry: *Entry = @ptrCast(@alignCast(data.?));
        entry.hover_timer = 0;
        if (!entry.over_button and !entry.over_list) entry.list_popover.popdown();
        return 0;
    }

    fn onButtonEnter(_: *gtk.EventControllerMotion, _: f64, _: f64, entry: *Entry) callconv(.c) void {
        entry.over_button = true;
        cancelHover(entry);
        // A short wait, so that passing over the bar does not flash lists.
        if (entry.members.items.len > 1) entry.hover_timer = glib.timeoutAdd(350, onHoverShow, entry);
    }

    fn onButtonLeave(_: *gtk.EventControllerMotion, entry: *Entry) callconv(.c) void {
        entry.over_button = false;
        cancelHover(entry);
        // Time to reach the list.
        entry.hover_timer = glib.timeoutAdd(300, onHoverHide, entry);
    }

    fn onListEnter(_: *gtk.EventControllerMotion, _: f64, _: f64, entry: *Entry) callconv(.c) void {
        entry.over_list = true;
        cancelHover(entry);
    }

    fn onListLeave(_: *gtk.EventControllerMotion, entry: *Entry) callconv(.c) void {
        entry.over_list = false;
        cancelHover(entry);
        entry.hover_timer = glib.timeoutAdd(300, onHoverHide, entry);
    }

    fn showList(entry: *Entry) void {
        common.widgets.clear(entry.list_box);
        const a = entry.taskbar.allocator;
        for (entry.members.items) |t| {
            const title = a.dupeSentinel(u8, if (t.title.len > 0) t.title else t.app_id, 0) catch continue;
            defer a.free(title);
            const row = gtk.Button.newWithLabel(title);
            row.setHasFrame(0);
            if (row.getChild()) |child| {
                const l: *gtk.Label = @ptrCast(@alignCast(child));
                l.setXalign(0);
                l.setEllipsize(.end);
                l.setMaxWidthChars(40);
            }
            if (t.activated) row.as(gtk.Widget).addCssClass("active");
            const item = std.heap.c_allocator.create(ListItem) catch continue;
            item.* = .{ .entry = entry, .toplevel = t };
            _ = gtk.Button.signals.clicked.connect(row, *ListItem, &onListItemClicked, item, .{});
            _ = gtk.Widget.signals.destroy.connect(row, *ListItem, &onListItemDestroy, item, .{});
            entry.list_box.append(row.as(gtk.Widget));
        }
        entry.list_popover.popup();
    }

    // Middle click closes, right click opens the menu.
    fn onPressed(gesture: *gtk.GestureClick, _: c_int, _: f64, _: f64, entry: *Entry) callconv(.c) void {
        switch (gesture.as(gtk.GestureSingle).getCurrentButton()) {
            2 => if (entry.toplevel) |t| t.close(),
            3 => entry.menu.popup(),
            else => {},
        }
    }

    fn onKeyPressed(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, entry: *Entry) callconv(.c) c_int {
        const menu_key = keyval == gdk.KEY_Menu or (keyval == gdk.KEY_F10 and state.shift_mask);
        if (!menu_key) return 0;
        entry.menu.popup();
        return 1;
    }

    fn onRestoreClicked(_: *gtk.Button, entry: *Entry) callconv(.c) void {
        entry.menu.popdown();
        const t = entry.toplevel orelse return;
        if (t.minimized) t.activate() else t.setMinimized(true);
    }

    fn onMaximizeClicked(_: *gtk.Button, entry: *Entry) callconv(.c) void {
        entry.menu.popdown();
        const t = entry.toplevel orelse return;
        t.setMaximized(!t.maximized);
    }

    fn onCloseClicked(_: *gtk.Button, entry: *Entry) callconv(.c) void {
        entry.menu.popdown();
        if (entry.toplevel) |t| t.close();
    }

    fn onCloseAllClicked(_: *gtk.Button, entry: *Entry) callconv(.c) void {
        entry.menu.popdown();
        for (entry.members.items) |t| t.close();
    }
};
