// SPDX-License-Identifier: GPL-2.0-or-later
//! A small picker window: a search box over a list, filtered as you type with fuzzy matching. The command palette,
//! Go to Symbol and "compare with which tab" use it. Enter (or a click) picks, Escape closes.

const std = @import("std");
const gdk = @import("gdk4");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const fuzzy = @import("fuzzy.zig");

const max_shown = 200;

pub const PickFn = *const fn (ctx: ?*anyopaque, index: usize) void;

const Picker = struct {
    gpa: std.mem.Allocator,
    window: *gtk.Window,
    entry: *gtk.SearchEntry,
    list: *gtk.ListBox,
    labels: [][:0]u8,
    /// The item each visible row stands for.
    shown: std.ArrayList(usize) = .empty,
    ctx: ?*anyopaque,
    on_pick: PickFn,
};

/// Opens the picker over `parent`. The labels are copied. `on_pick` gets the index in `labels`.
pub fn show(gpa: std.mem.Allocator, parent: *gtk.Window, title: [:0]const u8, labels: []const []const u8, ctx: ?*anyopaque, on_pick: PickFn) void {
    const p = gpa.create(Picker) catch return;
    const copies = gpa.alloc([:0]u8, labels.len) catch return gpa.destroy(p);
    var made: usize = 0;
    for (labels) |l| {
        copies[made] = gpa.dupeSentinel(u8, l, 0) catch break;
        made += 1;
    }
    if (made != labels.len) {
        for (copies[0..made]) |c| gpa.free(c);
        gpa.free(copies);
        return gpa.destroy(p);
    }
    const window = gtk.Window.new();
    window.setTitle(title);
    window.setModal(1);
    window.setTransientFor(parent);
    window.setDefaultSize(560, 420);
    const box = gtk.Box.new(.vertical, 6);
    box.as(gtk.Widget).setMarginTop(8);
    box.as(gtk.Widget).setMarginBottom(8);
    box.as(gtk.Widget).setMarginStart(8);
    box.as(gtk.Widget).setMarginEnd(8);
    const entry = gtk.SearchEntry.new();
    entry.setPlaceholderText(title);
    const list = gtk.ListBox.new();
    list.setSelectionMode(.browse);
    list.setActivateOnSingleClick(1);
    const scroller = gtk.ScrolledWindow.new();
    scroller.setChild(list.as(gtk.Widget));
    scroller.as(gtk.Widget).setVexpand(1);
    box.append(entry.as(gtk.Widget));
    box.append(scroller.as(gtk.Widget));
    window.setChild(box.as(gtk.Widget));
    p.* = .{ .gpa = gpa, .window = window, .entry = entry, .list = list, .labels = copies, .ctx = ctx, .on_pick = on_pick };

    _ = gtk.SearchEntry.signals.search_changed.connect(entry, *Picker, &onChanged, p, .{});
    _ = gtk.SearchEntry.signals.activate.connect(entry, *Picker, &onActivate, p, .{});
    _ = gtk.SearchEntry.signals.stop_search.connect(entry, *Picker, &onStop, p, .{});
    _ = gtk.ListBox.signals.row_activated.connect(list, *Picker, &onRow, p, .{});
    _ = gtk.Widget.signals.destroy.connect(window, *Picker, &onDestroy, p, .{});
    const keys = gtk.EventControllerKey.new();
    keys.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Picker, &onKey, p, .{});
    entry.as(gtk.Widget).addController(keys.as(gtk.EventController));
    fill(p);
    window.present();
    _ = entry.as(gtk.Widget).grabFocus();
}

fn fill(p: *Picker) void {
    p.list.removeAll();
    p.shown.clearRetainingCapacity();
    const query = std.mem.span(p.entry.as(gtk.Editable).getText());
    const plain = p.gpa.alloc([]const u8, p.labels.len) catch return;
    defer p.gpa.free(plain);
    for (p.labels, 0..) |l, i| plain[i] = l;
    const ranked = fuzzy.rank(p.gpa, query, plain, max_shown) catch return;
    defer p.gpa.free(ranked);
    // Without a query the order given is kept.
    if (query.len == 0) {
        std.mem.sort(fuzzy.Ranked, ranked, {}, struct {
            fn less(_: void, a: fuzzy.Ranked, b: fuzzy.Ranked) bool {
                return a.index < b.index;
            }
        }.less);
    }
    for (ranked) |r| {
        const label = gtk.Label.new(p.labels[r.index]);
        label.setXalign(0);
        label.setEllipsize(.end);
        p.list.append(label.as(gtk.Widget));
        p.shown.append(p.gpa, r.index) catch return;
    }
    if (p.list.getRowAtIndex(0)) |row| p.list.selectRow(row);
}

fn onChanged(_: *gtk.SearchEntry, p: *Picker) callconv(.c) void {
    fill(p);
}

fn choose(p: *Picker, row_index: usize) void {
    if (row_index >= p.shown.items.len) return;
    const item = p.shown.items[row_index];
    const ctx = p.ctx;
    const f = p.on_pick;
    // Closed first: the pick may open a dialog or move the focus.
    p.window.destroy();
    f(ctx, item);
}

fn onActivate(_: *gtk.SearchEntry, p: *Picker) callconv(.c) void {
    const row = p.list.getSelectedRow() orelse return;
    choose(p, @intCast(@max(0, row.getIndex())));
}

fn onRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, p: *Picker) callconv(.c) void {
    choose(p, @intCast(@max(0, row.getIndex())));
}

fn onStop(_: *gtk.SearchEntry, p: *Picker) callconv(.c) void {
    p.window.destroy();
}

fn onKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, p: *Picker) callconv(.c) c_int {
    const down = keyval == gdk.KEY_Down or keyval == gdk.KEY_KP_Down;
    const up = keyval == gdk.KEY_Up or keyval == gdk.KEY_KP_Up;
    if (keyval == gdk.KEY_Escape) {
        p.window.destroy();
        return 1;
    }
    if (!down and !up) return 0;
    const cur = if (p.list.getSelectedRow()) |r| r.getIndex() else -1;
    const next = if (down) cur + 1 else cur - 1;
    if (next < 0) return 1;
    if (p.list.getRowAtIndex(next)) |row| {
        p.list.selectRow(row);
        _ = row.as(gtk.Widget).grabFocus();
        _ = p.entry.as(gtk.Widget).grabFocus();
    }
    return 1;
}

fn onDestroy(_: *gtk.Window, p: *Picker) callconv(.c) void {
    for (p.labels) |l| p.gpa.free(l);
    p.gpa.free(p.labels);
    p.shown.deinit(p.gpa);
    p.gpa.destroy(p);
}
