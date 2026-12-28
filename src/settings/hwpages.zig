// SPDX-License-Identifier: GPL-2.0-or-later
//! The hardware pages of the Settings app (SPEC.md 5.5): Display, Network,
//! Bluetooth and Printers, plus the device pickers and speaker test on the
//! Sound page. Each page drives a command-line tool (see hardware.zig) and
//! says which package to install when the tool is missing. Pages are built on
//! first visit and refreshed when shown again.

const std = @import("std");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");
const calsys = @import("calsys");
const wldesktop = @import("wldesktop");
const x11desktop = @import("x11desktop");
const gdkwayland = @import("gdkwayland4");
const wl = @import("wayland").client.wl;

const hw = @import("hardware.zig");
const Poll = @import("poll.zig").Poll;
const shortcut_toml = @import("shortcut_toml.zig");
const np = @import("netparse.zig");
const netpage = @import("netpage.zig");
const win = @import("window.zig");
const dcanvas = @import("displaycanvas.zig");
const dlayout = @import("displaylayout.zig");
const powerextra = @import("powerextra.zig");
const SettingsWindow = win.SettingsWindow;

const gpa = std.heap.c_allocator;

// ---- shared widgets --------------------------------------------------------------------

pub fn clear(box: *gtk.Box) void {
    common.widgets.clear(box);
}

pub fn note(box: *gtk.Box, text: [:0]const u8) *gtk.Label {
    const label = gtk.Label.new(text);
    label.setXalign(0);
    label.setWrap(1);
    label.as(gtk.Widget).addCssClass("dim-label");
    box.append(label.as(gtk.Widget));
    return label;
}

fn missingTool(page: *gtk.Box, text: [:0]const u8) *gtk.Box {
    _ = note(page, text);
    return page;
}

fn Action(comptime Page: type) type {
    return struct {
        page: *Page,
        callback: *const fn (*Page, []const u8, []const u8) void,
        a: []u8,
        b: []u8,
    };
}

/// A button that calls `callback(page, a, b)` with copies of two strings.
pub fn button(
    comptime Page: type,
    page: *Page,
    label: [:0]const u8,
    callback: *const fn (*Page, []const u8, []const u8) void,
    a: []const u8,
    b: []const u8,
) *gtk.Button {
    const A = Action(Page);
    const Handlers = struct {
        fn clicked(_: *gtk.Button, act: *A) callconv(.c) void {
            act.callback(act.page, act.a, act.b);
        }
        fn destroyed(_: *gtk.Button, act: *A) callconv(.c) void {
            gpa.free(act.a);
            gpa.free(act.b);
            gpa.destroy(act);
        }
    };
    const act = gpa.create(A) catch @panic("OOM");
    act.* = .{ .page = page, .callback = callback, .a = gpa.dupe(u8, a) catch @panic("OOM"), .b = gpa.dupe(u8, b) catch @panic("OOM") };
    const b_widget = gtk.Button.newWithLabel(label);
    _ = gtk.Button.signals.clicked.connect(b_widget, *A, &Handlers.clicked, act, .{});
    _ = gtk.Widget.signals.destroy.connect(b_widget, *A, &Handlers.destroyed, act, .{});
    return b_widget;
}

pub fn buttonRow(items: []const *gtk.Button) *gtk.Box {
    const box = gtk.Box.new(.horizontal, 6);
    for (items) |b| box.append(b.as(gtk.Widget));
    return box;
}

pub fn showError(parent: *gtk.Window, heading: [:0]const u8, detail: []const u8) void {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{detail}, 0) catch "";
    common.dialogs.showError(parent, heading, text);
}

pub const Field = struct { label: [:0]const u8, secret: bool = false };

/// A small modal form with up to three text fields.
fn Form(comptime Page: type) type {
    return struct {
        page: *Page,
        dialog: *gtk.Window,
        entries: [3]*gtk.Editable = undefined,
        count: usize = 0,
        callback: *const fn (*Page, []const []const u8) void,

        const Self = @This();

        fn onOk(_: *gtk.Button, self: *Self) callconv(.c) void {
            var values: [3][]const u8 = undefined;
            for (0..self.count) |i| values[i] = std.mem.span(self.entries[i].getText());
            self.callback(self.page, values[0..self.count]);
            self.dialog.destroy();
        }
        fn onCancel(_: *gtk.Button, self: *Self) callconv(.c) void {
            self.dialog.destroy();
        }
        fn onDestroy(_: *gtk.Window, self: *Self) callconv(.c) void {
            // Passwords sit in the entry's own memory; GTK clears that on destroy.
            gpa.destroy(self);
        }
    };
}

pub fn openForm(
    comptime Page: type,
    parent: *gtk.Window,
    page: *Page,
    title: [:0]const u8,
    ok_label: [:0]const u8,
    fields: []const Field,
    callback: *const fn (*Page, []const []const u8) void,
) void {
    const F = Form(Page);
    const dialog = gtk.Window.new();
    dialog.setTitle(title);
    dialog.setTransientFor(parent);
    dialog.setDestroyWithParent(1); // `page` goes with the window it belongs to
    dialog.setModal(1);
    common.dialogs.closeOnEscape(dialog);
    dialog.setDefaultSize(380, -1);
    dialog.as(gtk.Widget).addCssClass("dkde");
    const box = gtk.Box.new(.vertical, 8);
    common.widgets.margins(box.as(gtk.Widget), 16);
    dialog.setChild(box.as(gtk.Widget));

    const form = gpa.create(F) catch return;
    form.* = .{ .page = page, .dialog = dialog, .callback = callback };
    for (fields) |f| {
        if (form.count >= form.entries.len) break;
        const label = gtk.Label.new(f.label);
        label.setXalign(0);
        box.append(label.as(gtk.Widget));
        if (f.secret) {
            common.proc.protectMemory();
            const e = gtk.PasswordEntry.new();
            e.setShowPeekIcon(1);
            box.append(e.as(gtk.Widget));
            form.entries[form.count] = e.as(gtk.Editable);
        } else {
            const e = gtk.Entry.new();
            box.append(e.as(gtk.Widget));
            form.entries[form.count] = e.as(gtk.Editable);
        }
        form.count += 1;
    }
    const buttons = gtk.Box.new(.horizontal, 8);
    buttons.as(gtk.Widget).setHalign(.end);
    const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
    const ok = gtk.Button.newWithLabel(ok_label);
    ok.as(gtk.Widget).addCssClass("suggested-action");
    buttons.append(cancel.as(gtk.Widget));
    buttons.append(ok.as(gtk.Widget));
    box.append(buttons.as(gtk.Widget));
    _ = gtk.Button.signals.clicked.connect(cancel, *F, &F.onCancel, form, .{});
    _ = gtk.Button.signals.clicked.connect(ok, *F, &F.onOk, form, .{});
    _ = gtk.Widget.signals.destroy.connect(dialog, *F, &F.onDestroy, form, .{});
    dialog.present();
}

pub fn dropdownOf(items: []const []const u8) *gtk.DropDown {
    const strings = gtk.StringList.new(null);
    for (items) |item| {
        const z = gpa.dupeSentinel(u8, item, 0) catch continue;
        defer gpa.free(z);
        strings.append(z);
    }
    return gtk.DropDown.new(strings.as(gio.ListModel), null);
}

// ============================================================================================
// Display
// ============================================================================================

pub const DisplayPage = struct {
    window: *SettingsWindow,
    content: *gtk.Box,
    status: *gtk.Label,
    /// The outputs, through the shared desktop API (Wayland output management or X11 RandR).
    desktop: common.desktop.Desktop = .{},
    /// Callbacks of the API may arrive after the page is gone; they check this.
    token: *Token,
    /// The settings a pending change replaced, so "Revert" can put them back.
    revert_id: ?u64 = null,
    revert_mode: ?common.desktop.Mode = null,
    revert_scale: f32 = 1,
    revert_left: u32 = 0,
    revert_source: c_uint = 0,
    revert_label: ?*gtk.Label = null,
    /// One card per output in a stack; only the chosen display's is shown (as GNOME's Settings does), so the
    /// page stays short however many screens there are.
    stack: ?*gtk.Stack = null,
    selector: ?*gtk.DropDown = null,
    /// The output whose card is showing, kept across a refresh.
    shown: ?u64 = null,
    /// Ids in the selector's order.
    shown_ids: []u64 = &.{},

    const Token = struct { alive: bool = true, pending: u32 = 0, page: *DisplayPage };

    const scales = [_]f64{ 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0 };
    const scale_names = [_][]const u8{ "100%", "125%", "150%", "175%", "200%", "250%", "300%" };

    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = win.SettingsWindow.newPage(common.tr("Display"));
        const self = gpa.create(DisplayPage) catch @panic("OOM");
        const token = gpa.create(Token) catch @panic("OOM");
        self.* = .{ .window = window, .content = gtk.Box.new(.vertical, 12), .status = gtk.Label.new(""), .token = token };
        token.* = .{ .page = self };
        self.status.setXalign(0);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        self.status.as(gtk.Widget).setVisible(0);
        _ = gobject.Object.signals.notify.connect(self.status, *DisplayPage, &onStatus, self, .{ .detail = "label" });
        page.append(self.status.as(gtk.Widget));
        page.append(self.content.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(page, *DisplayPage, &onDestroy, self, .{});
        _ = gtk.Widget.signals.map.connect(page, *DisplayPage, &onMap, self, .{});
        return page;
    }

    fn onStatus(label: *gtk.Label, _: *gobject.ParamSpec, _: *DisplayPage) callconv(.c) void {
        label.as(gtk.Widget).setVisible(@intFromBool(label.getText()[0] != 0));
    }

    fn onDestroy(_: *gtk.Box, self: *DisplayPage) callconv(.c) void {
        if (self.revert_source != 0) _ = glib.Source.remove(self.revert_source);
        self.desktop.destroy();
        if (self.shown_ids.len > 0) gpa.free(self.shown_ids);
        self.token.alive = false;
        if (self.token.pending == 0) gpa.destroy(self.token);
        gpa.destroy(self);
    }

    fn onMap(_: *gtk.Box, self: *DisplayPage) callconv(.c) void {
        if (self.desktop.backend == null) self.desktop = openDesktop(self);
        self.refresh();
    }

    fn onOutputsChanged(data: *anyopaque) void {
        const self: *DisplayPage = @ptrCast(@alignCast(data));
        self.refresh();
    }

    /// Wayland's protocols or X11's RandR, whichever this session runs.
    fn openDesktop(self: *DisplayPage) common.desktop.Desktop {
        const display = gdk.Display.getDefault() orelse return .{};
        if (gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(display)), gdkwayland.WaylandDisplay.getGObjectType()) == 0) {
            return x11desktop.X11.create(gpa, ignoreChange, ignoreChange, self, onOutputsChanged);
        }
        const wl_display: *wl.Display = @ptrCast(gdkwayland.WaylandDisplay.getWlDisplay(@ptrCast(display)) orelse return .{});
        return wldesktop.Wayland.create(gpa, wl_display, .{ .windows = false, .workspaces = false, .capture = false }, .{ .data = self, .on_outputs = onOutputsChanged });
    }

    fn ignoreChange(_: *anyopaque) void {}

    fn refresh(self: *DisplayPage) void {
        // The countdown's bar goes with the rest; its label must not be written to again.
        self.revert_label = null;
        clear(self.content);
        defer if (self.revert_source != 0) self.addCountdownBar();
        if (!self.desktop.has(.outputs)) {
            _ = note(self.content, common.tr("Display settings need a session that can configure outputs: a Wayland compositor with wlr-output-management (labwc and dkde-compositor have it), or X11 with RandR."));
            return;
        }
        const outs = self.desktop.outputs();
        const stack = gtk.Stack.new();
        stack.setHhomogeneous(0);
        stack.setVhomogeneous(0);
        self.stack = stack;
        self.selector = null;
        if (self.shown_ids.len > 0) gpa.free(self.shown_ids);
        self.shown_ids = gpa.alloc(u64, outs.len) catch &.{};
        if (self.shown_ids.len == outs.len) for (outs, 0..) |o, i| {
            self.shown_ids[i] = o.id;
        };
        // Still there after a refresh? Otherwise the main display's card, or the first.
        var keep = false;
        if (self.shown) |id| for (outs) |o| if (o.id == id) {
            keep = true;
        };
        if (!keep) self.shown = if (outs.len > 0) outs[0].id else null;
        self.addLayoutCard();
        if (outs.len > 1) self.addSelector(outs);
        for (outs) |output| self.addOutput(output);
        self.content.append(stack.as(gtk.Widget));
        self.showOutput(self.shown);
    }

    /// "Display: [name]" above the card, for choosing which screen the settings below are for.
    fn addSelector(self: *DisplayPage, outs: []const common.desktop.Output) void {
        const row = gtk.Box.new(.horizontal, 12);
        const label = gtk.Label.new(common.tr("Settings for"));
        label.as(gtk.Widget).addCssClass("heading");
        row.append(label.as(gtk.Widget));
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(gpa);
        for (outs) |o| names.append(gpa, o.name) catch return;
        const drop = dropdownOf(names.items);
        for (outs, 0..) |o, i| if (self.shown != null and o.id == self.shown.?) drop.setSelected(@intCast(i));
        _ = gobject.Object.signals.notify.connect(drop, *DisplayPage, &onSelectorChanged, self, .{ .detail = "selected" });
        self.selector = drop;
        row.append(drop.as(gtk.Widget));
        self.content.append(row.as(gtk.Widget));
    }

    fn onSelectorChanged(drop: *gtk.DropDown, _: *gobject.ParamSpec, self: *DisplayPage) callconv(.c) void {
        const i = drop.getSelected();
        if (i < self.shown_ids.len) self.showOutput(self.shown_ids[i]);
    }

    /// Shows the card of output `id` and keeps the selector and the picture of the screens in step.
    fn showOutput(self: *DisplayPage, id: ?u64) void {
        const want = id orelse return;
        self.shown = want;
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&name_buf, "out{d}", .{want}, 0) catch return;
        if (self.stack) |stack| if (stack.getChildByName(name) != null) stack.setVisibleChildName(name);
        if (self.selector) |drop| for (self.shown_ids, 0..) |sid, i| if (sid == want and drop.getSelected() != i) {
            drop.setSelected(@intCast(i));
        };
    }

    // ---- several screens: which is the main one, and where the others are --------------------

    const Layout = struct {
        page: *DisplayPage,
        canvas: *dcanvas.Canvas,
        ids: []u64,
        names: [][:0]u8,
        make_main: *gtk.Button,
        apply: *gtk.Button,
        hint: *gtk.Label,
    };

    fn onLayoutDestroy(_: *gtk.Box, l: *Layout) callconv(.c) void {
        gpa.free(l.ids);
        for (l.names) |n| gpa.free(n);
        gpa.free(l.names);
        gpa.destroy(l);
    }

    /// The name of the main display, as saved for the panel and the menus (`[display] primary`).
    fn savedPrimary(self: *DisplayPage) ?[]u8 {
        return self.window.shared.getString(gpa, "display", "primary", "") catch null;
    }

    /// A picture of the screens that are on. With two or more they can be dragged into place and one
    /// chosen as the main display.
    fn addLayoutCard(self: *DisplayPage) void {
        var count: usize = 0;
        for (self.desktop.outputs()) |o| if (o.enabled and o.width > 0) {
            count += 1;
        };
        if (count < 1 or count > 16) return;
        const l = gpa.create(Layout) catch return;
        l.page = self;
        l.ids = gpa.alloc(u64, count) catch {
            gpa.destroy(l);
            return;
        };
        l.names = gpa.alloc([:0]u8, count) catch {
            gpa.free(l.ids);
            gpa.destroy(l);
            return;
        };
        // Until the card is made, `l` is freed here (after that, `onLayoutDestroy` does it).
        var filled: usize = 0;
        var attached = false;
        defer if (!attached) {
            gpa.free(l.ids);
            for (l.names[0..filled]) |n| gpa.free(n);
            gpa.free(l.names);
            gpa.destroy(l);
        };
        l.canvas = dcanvas.Canvas.create(onCanvasChange, l);
        // Not yet in a card: the new widget is released here (it frees the canvas).
        defer if (!attached) {
            const widget = l.canvas.area.as(gobject.Object);
            _ = widget.refSink();
            widget.unref();
        };
        const saved = self.savedPrimary();
        defer if (saved) |sv| gpa.free(sv);
        var i: usize = 0;
        var main_index: ?usize = null;
        var origin_index: usize = 0;
        for (self.desktop.outputs()) |o| {
            if (!(o.enabled and o.width > 0) or i >= count) continue;
            l.ids[i] = o.id;
            l.names[i] = gpa.dupeSentinel(u8, o.name, 0) catch return;
            filled = i + 1;
            const scale: f32 = if (o.scale > 0) o.scale else 1;
            l.canvas.add(o.id, o.name, .{
                .x = o.x,
                .y = o.y,
                .w = @intFromFloat(@as(f32, @floatFromInt(o.width)) / scale),
                .h = @intFromFloat(@as(f32, @floatFromInt(o.height)) / scale),
            }, o.width, o.height);
            if (saved) |sv| if (sv.len > 0 and std.mem.eql(u8, sv, o.name)) {
                main_index = i;
            };
            if (o.x == 0 and o.y == 0) origin_index = i;
            i += 1;
        }
        l.canvas.primary = main_index orelse origin_index;
        var accent: gdk.RGBA = undefined;
        const configured = self.window.shared.getString(gpa, "appearance", "accent", common.style.default_accent) catch null;
        defer if (configured) |a| gpa.free(a);
        const accent_z = gpa.dupeSentinel(u8, configured orelse common.style.default_accent, 0) catch return;
        defer gpa.free(accent_z);
        if (accent.parse(accent_z) != 0) l.canvas.accent = .{ accent.f_red, accent.f_green, accent.f_blue };

        const card = gtk.Box.new(.vertical, 8);
        card.as(gtk.Widget).addCssClass("dkde-setting-row");
        const heading = gtk.Label.new(common.tr("Arrangement"));
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("heading");
        card.append(heading.as(gtk.Widget));
        l.hint = gtk.Label.new(if (count > 1) common.tr("Drag a screen to where it stands on your desk. Click one to choose it.") else common.tr("One screen is connected. Plug in another to arrange them."));
        l.hint.setXalign(0);
        l.hint.setWrap(1);
        l.hint.as(gtk.Widget).addCssClass("dim-label");
        card.append(l.hint.as(gtk.Widget));
        card.append(l.canvas.area.as(gtk.Widget));

        const bar = gtk.Box.new(.horizontal, 8);
        l.make_main = gtk.Button.newWithLabel(common.tr("Make this the main display"));
        l.make_main.as(gtk.Widget).setSensitive(0);
        _ = gtk.Button.signals.clicked.connect(l.make_main, *Layout, &onMakeMain, l, .{});
        const mirror = gtk.Button.newWithLabel(common.tr("Mirror all"));
        _ = gtk.Button.signals.clicked.connect(mirror, *Layout, &onMirror, l, .{});
        l.apply = gtk.Button.newWithLabel(common.tr("Apply arrangement"));
        l.apply.as(gtk.Widget).addCssClass("suggested-action");
        l.apply.as(gtk.Widget).setHexpand(1);
        l.apply.as(gtk.Widget).setHalign(.end);
        _ = gtk.Button.signals.clicked.connect(l.apply, *Layout, &onApplyLayout, l, .{});
        bar.append(l.make_main.as(gtk.Widget));
        bar.append(mirror.as(gtk.Widget));
        bar.append(l.apply.as(gtk.Widget));
        bar.as(gtk.Widget).setVisible(@intFromBool(count > 1));
        card.append(bar.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(card, *Layout, &onLayoutDestroy, l, .{});
        attached = true;
        self.content.append(card.as(gtk.Widget));
    }

    fn onCanvasChange(data: *anyopaque) void {
        const l: *Layout = @ptrCast(@alignCast(data));
        const chosen = l.canvas.selected;
        l.make_main.as(gtk.Widget).setSensitive(@intFromBool(chosen != null and chosen.? != l.canvas.primary));
        if (chosen) |c| if (c < l.ids.len) l.page.showOutput(l.ids[c]);
    }

    fn onMakeMain(_: *gtk.Button, l: *Layout) callconv(.c) void {
        const chosen = l.canvas.selected orelse return;
        l.canvas.setPrimary(chosen);
        l.hint.setText(common.tr("Apply to keep the new main display."));
    }

    fn onMirror(_: *gtk.Button, l: *Layout) callconv(.c) void {
        l.canvas.mirror();
    }

    fn onApplyLayout(_: *gtk.Button, l: *Layout) callconv(.c) void {
        const self = l.page;
        const n = l.ids.len;
        var points_buf: [32]dlayout.Point = undefined;
        const points = l.canvas.finalPositions(&points_buf);
        if (points.len != n) return;
        const edits = gpa.alloc(common.desktop.OutputEdit, n) catch return;
        defer gpa.free(edits);
        for (0..n) |i| edits[i] = .{ .id = l.ids[i], .change = .{ .x = points[i].x, .y = points[i].y } };
        // The main display is remembered by name: the panel, the menus and X11 use it.
        self.window.shared.setString("display", "primary", l.names[l.canvas.primary]) catch {};
        self.requestMany(edits, onLayoutApplied);
    }

    fn onLayoutApplied(self: *DisplayPage, ok: bool) void {
        if (!ok) {
            self.status.setText(common.tr("The display refused that arrangement."));
            self.refresh();
            return;
        }
        self.refresh();
        self.saveLayout();
    }

    fn modeText(m: common.desktop.Mode) [:0]u8 {
        const hz = @as(f64, @floatFromInt(m.refresh_mhz)) / 1000.0;
        if (m.refresh_mhz == 0) return std.fmt.allocPrintSentinel(gpa, "{d} \u{00d7} {d}{s}", .{ m.width, m.height, if (m.preferred) " (recommended)" else "" }, 0) catch @panic("OOM");
        return std.fmt.allocPrintSentinel(gpa, "{d} \u{00d7} {d} @ {d:.0} Hz{s}", .{ m.width, m.height, hz, if (m.preferred) " (recommended)" else "" }, 0) catch @panic("OOM");
    }

    const Row = struct {
        page: *DisplayPage,
        id: u64,
        modes: []common.desktop.Mode,
        mode_drop: *gtk.DropDown,
        scale_drop: ?*gtk.DropDown,
    };

    fn onRowDestroyAny(_: *gtk.Box, row: *Row) callconv(.c) void {
        gpa.free(row.modes);
        gpa.destroy(row);
    }

    fn addOutput(self: *DisplayPage, output: common.desktop.Output) void {
        const card = gtk.Box.new(.vertical, 8);
        // A card that never reaches the stack is released here (its destroy handler frees `row`).
        var attached = false;
        defer if (!attached) {
            const widget = card.as(gobject.Object);
            _ = widget.refSink();
            widget.unref();
        };
        var title_buf: [256]u8 = undefined;
        const has_description = output.description.len > 0 and !std.mem.eql(u8, output.description, output.name);
        const title = std.fmt.bufPrintSentinel(&title_buf, "{s}{s}{s}", .{ output.name, if (has_description) " \u{2014} " else "", if (has_description) output.description else "" }, 0) catch "Display";
        const heading = gtk.Label.new(title);
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("heading");
        card.append(heading.as(gtk.Widget));

        const row = gpa.create(Row) catch return;
        row.page = self;
        row.id = output.id;
        row.modes = gpa.dupe(common.desktop.Mode, output.modes) catch {
            gpa.destroy(row);
            return;
        };
        row.scale_drop = null;
        _ = gtk.Widget.signals.destroy.connect(card, *Row, &onRowDestroyAny, row, .{});

        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        var current: u32 = 0;
        for (output.modes, 0..) |m, i| {
            names.append(gpa, modeText(m)) catch return;
            if (m.current) current = @intCast(i);
        }
        row.mode_drop = dropdownOf(names.items);
        row.mode_drop.setSelected(current);
        win.SettingsWindow.addRowDesc(card, common.tr("Resolution and refresh rate"), null, row.mode_drop.as(gtk.Widget));

        // RandR has no per-output scale; the row is only there when the session can do it.
        if (self.desktop.kind() == .wayland) {
            const drop = dropdownOf(&scale_names);
            var best: u32 = 0;
            for (scales, 0..) |sc, i| {
                if (@abs(sc - output.scale) < @abs(scales[best] - output.scale)) best = @intCast(i);
            }
            drop.setSelected(best);
            row.scale_drop = drop;
            win.SettingsWindow.addRowDesc(card, common.tr("Scale"), common.tr("Makes text and apps larger or smaller."), drop.as(gtk.Widget));
        }

        const apply = gtk.Button.newWithLabel(common.tr("Apply"));
        apply.as(gtk.Widget).addCssClass("suggested-action");
        apply.as(gtk.Widget).setHalign(.end);
        _ = gtk.Button.signals.clicked.connect(apply, *Row, &onApply, row, .{});
        card.append(apply.as(gtk.Widget));
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&name_buf, "out{d}", .{output.id}, 0) catch return;
        _ = self.stack.?.addNamed(card.as(gtk.Widget), name);
        attached = true;
    }

    fn currentOf(self: *DisplayPage, id: u64) ?common.desktop.Output {
        for (self.desktop.outputs()) |o| if (o.id == id) return o;
        return null;
    }

    /// Asks for a change and calls `then` with the page when it is done (and the page still exists).
    fn request(self: *DisplayPage, id: u64, change: common.desktop.OutputChange, comptime then: fn (*DisplayPage, bool) void) void {
        self.requestMany(&.{.{ .id = id, .change = change }}, then);
    }

    fn requestMany(self: *DisplayPage, edits: []const common.desktop.OutputEdit, comptime then: fn (*DisplayPage, bool) void) void {
        const Done = struct {
            fn run(ctx: ?*anyopaque, ok: bool) void {
                const token: *Token = @ptrCast(@alignCast(ctx.?));
                token.pending -= 1;
                if (token.alive) then(token.page, ok) else if (token.pending == 0) gpa.destroy(token);
            }
        };
        self.token.pending += 1;
        self.desktop.configureOutputs(edits, Done.run, self.token);
    }

    fn onApply(_: *gtk.Button, row: *Row) callconv(.c) void {
        const self = row.page;
        // A change still waiting to be kept: applying another would forget what
        // the first goes back to, and make the unconfirmed mode the safe one.
        if (self.revert_source != 0) return self.status.setText(common.tr("Keep or revert the last change first."));
        const index = row.mode_drop.getSelected();
        if (index >= row.modes.len) return;
        var change: common.desktop.OutputChange = .{ .mode = row.modes[index] };
        if (row.scale_drop) |d| change.scale = @floatCast(scales[@min(d.getSelected(), scales.len - 1)]);

        // Remember what was there for the "keep changes?" safety net.
        self.revert_id = row.id;
        self.revert_mode = null;
        self.revert_scale = 1;
        if (self.currentOf(row.id)) |o| {
            for (o.modes) |m| if (m.current) {
                self.revert_mode = m;
            };
            self.revert_scale = o.scale;
        }
        self.request(row.id, change, onApplied);
    }

    fn onApplied(self: *DisplayPage, ok: bool) void {
        if (!ok) {
            self.status.setText(common.tr("The display refused that setting."));
            self.refresh();
            return;
        }
        self.refresh();
        self.askKeep();
    }

    /// A changed mode can leave a screen black, so it reverts by itself
    /// unless confirmed, like Windows.
    fn askKeep(self: *DisplayPage) void {
        if (self.revert_source != 0) _ = glib.Source.remove(self.revert_source);
        self.revert_left = 15;
        self.revert_source = glib.timeoutAdd(1000, onTick, self);
        self.addCountdownBar();
    }

    /// The question with its Keep and Revert buttons, at the top of the page.
    fn addCountdownBar(self: *DisplayPage) void {
        const bar = gtk.Box.new(.horizontal, 8);
        bar.as(gtk.Widget).addCssClass("dkde-setting-row");
        const label = gtk.Label.new("");
        label.setXalign(0);
        label.as(gtk.Widget).setHexpand(1);
        self.revert_label = label;
        bar.append(label.as(gtk.Widget));
        const keep = button(DisplayPage, self, common.tr("Keep changes"), onKeep, "", "");
        keep.as(gtk.Widget).addCssClass("suggested-action");
        bar.append(keep.as(gtk.Widget));
        bar.append(button(DisplayPage, self, common.tr("Revert"), onRevert, "", "").as(gtk.Widget));
        self.content.prepend(bar.as(gtk.Widget));
        self.updateCountdown();
    }

    fn updateCountdown(self: *DisplayPage) void {
        const label = self.revert_label orelse return;
        var buf: [96]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "Keep these display settings? Reverting in {d} s.", .{self.revert_left}, 0) catch return;
        label.setText(text);
    }

    fn onTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *DisplayPage = @ptrCast(@alignCast(data.?));
        if (self.revert_left > 0) self.revert_left -= 1;
        if (self.revert_left == 0) {
            self.revert_source = 0;
            self.revert();
            return 0;
        }
        self.updateCountdown();
        return 1;
    }

    fn stopCountdown(self: *DisplayPage) void {
        if (self.revert_source != 0) _ = glib.Source.remove(self.revert_source);
        self.revert_source = 0;
        self.revert_label = null;
    }

    fn onKeep(self: *DisplayPage, _: []const u8, _: []const u8) void {
        self.stopCountdown();
        // Remember the layout so it comes back at the next login.
        self.saveLayout();
        self.refresh();
    }

    fn onRevert(self: *DisplayPage, _: []const u8, _: []const u8) void {
        self.stopCountdown();
        self.revert();
    }

    fn revert(self: *DisplayPage) void {
        const id = self.revert_id orelse return self.refresh();
        const mode = self.revert_mode orelse return self.refresh();
        var change: common.desktop.OutputChange = .{ .mode = mode };
        if (self.desktop.kind() == .wayland) change.scale = self.revert_scale;
        self.request(id, change, onReverted);
    }

    fn onReverted(self: *DisplayPage, _: bool) void {
        self.status.setText(common.tr("Reverted to the previous display settings."));
        self.refresh();
    }

    /// Writes `display.sh`, which the session's autostart runs to restore the layout: wlr-randr commands on
    /// Wayland, xrandr on X11.
    fn saveLayout(self: *DisplayPage) void {
        const x11 = self.desktop.kind() == .x11;
        var script: std.ArrayList(u8) = .empty;
        defer script.deinit(gpa);
        script.appendSlice(gpa, "#!/bin/sh\n# Written by dkde-settings (Display). The session's autostart runs this.\n") catch return;
        for (self.desktop.outputs()) |o| {
            // The name goes between single quotes into a script that runs at login.
            if (!np.safeOutputName(o.name)) continue;
            const line = if (!o.enabled)
                std.fmt.allocPrint(gpa, "{s} --output '{s}' --off\n", .{ if (x11) "xrandr" else "wlr-randr", o.name }) catch return
            else blk: {
                var cur: ?common.desktop.Mode = null;
                for (o.modes) |m| if (m.current) {
                    cur = m;
                };
                const m = cur orelse continue;
                const hz = @as(f64, @floatFromInt(m.refresh_mhz)) / 1000.0;
                if (x11) {
                    var rate_buf: [32]u8 = undefined;
                    const rate = if (m.refresh_mhz > 0) std.fmt.bufPrint(&rate_buf, " --rate {d:.2}", .{hz}) catch "" else "";
                    break :blk std.fmt.allocPrint(gpa, "xrandr --output '{s}' --mode {d}x{d}{s} --pos {d}x{d}\n", .{ o.name, m.width, m.height, rate, o.x, o.y }) catch return;
                }
                break :blk std.fmt.allocPrint(gpa, "wlr-randr --output '{s}' --on --mode {d}x{d}@{d:.3}Hz --scale {d:.2} --pos {d},{d}\n", .{ o.name, m.width, m.height, hz, o.scale, o.x, o.y }) catch return;
            };
            defer gpa.free(line);
            script.appendSlice(gpa, line) catch return;
        }
        if (x11) if (self.savedPrimary()) |name| {
            defer gpa.free(name);
            if (name.len > 0 and np.safeOutputName(name)) {
                const line = std.fmt.allocPrint(gpa, "xrandr --output '{s}' --primary\n", .{name}) catch return;
                defer gpa.free(line);
                script.appendSlice(gpa, line) catch return;
            }
        };
        const dir = std.fmt.allocPrintSentinel(gpa, "{s}/dkde", .{std.mem.span(glib.getUserConfigDir())}, 0) catch return;
        defer gpa.free(dir);
        _ = glib.mkdirWithParents(dir, 0o755);
        const path = std.fmt.allocPrintSentinel(gpa, "{s}/display.sh", .{dir}, 0) catch return;
        defer gpa.free(path);
        if (!common.fsio.tryWrite(path, script.items)) {
            self.status.setText(common.tr("Could not save the display layout."));
        } else {
            self.status.setText(common.tr("Saved. The layout is restored at login (the session's autostart runs display.sh)."));
        }
    }
};

// ============================================================================================
// Network
// ============================================================================================

pub const NetworkPage = struct {
    window: *SettingsWindow,
    guard: *hw.Guard(NetworkPage) = undefined,
    /// The page is gone: an administrator command still waiting must not touch it.
    closed: bool = false,
    content: *gtk.Box,
    status: *gtk.Label,
    wifi_switch: *gtk.Switch,
    /// Set while the page updates the switch itself, so that does not toggle the radio.
    syncing: bool = false,
    arena: std.heap.ArenaAllocator,
    /// The network a password was asked for.
    pending_ssid: ?[]u8 = null,
    pending_secured: bool = false,
    /// The interface list is being filled again: its selection changes are not the person's.
    refilling: bool = false,
    /// An attempt has not answered yet; another Connect waits, so a password goes to the network it was typed for.
    connecting: bool = false,
    /// The fixed-address form (dhcpcd.conf): one interface at a time.
    iface_model: *gtk.StringList,
    iface_dd: *gtk.DropDown,
    method_dd: *gtk.DropDown,
    addr: *gtk.Entry,
    gateway: *gtk.Entry,
    dns: *gtk.Entry,
    /// IPv6 (dhcpcd.conf has no static IPv6 gateway option: the router comes from router advertisements).
    method6_dd: *gtk.DropDown,
    addr6: *gtk.Entry,
    dns6: *gtk.Entry,
    static_msg: *gtk.Label,
    ifaces: std.ArrayList([]u8) = .empty,

    pub fn build(window: *SettingsWindow) *gtk.Box {
        // NetworkManager, when it is running, is the better backend; the rest of this page is
        // the one for wpa_supplicant and dhcpcd.
        if (netpage.available()) return netpage.NmPage.build(window);
        const page = win.SettingsWindow.newPage(common.tr("Network"));
        if (!hw.hasProgram("wpa_cli") or !hw.hasProgram("ip")) {
            _ = note(page, common.tr("Network settings need wpa_supplicant (provides wpa_cli) and iproute2 (provides ip). Start the wpa_supplicant and dhcpcd services."));
            return page;
        }
        const self = gpa.create(NetworkPage) catch @panic("OOM");
        self.* = .{
            .window = window,
            .content = gtk.Box.new(.vertical, 8),
            .status = gtk.Label.new(""),
            .wifi_switch = gtk.Switch.new(),
            .arena = std.heap.ArenaAllocator.init(gpa),
            .iface_model = gtk.StringList.new(null),
            .iface_dd = undefined,
            .method_dd = dropdownOf(&.{ "Automatic (DHCP)", "Fixed address" }),
            .addr = gtk.Entry.new(),
            .gateway = gtk.Entry.new(),
            .dns = gtk.Entry.new(),
            .method6_dd = dropdownOf(&.{ "Automatic", "Fixed address" }),
            .addr6 = gtk.Entry.new(),
            .dns6 = gtk.Entry.new(),
            .static_msg = gtk.Label.new(""),
        };
        self.iface_dd = gtk.DropDown.new(self.iface_model.as(gio.ListModel), null);
        self.guard = hw.Guard(NetworkPage).create(self);
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.status.as(gtk.Widget));
        _ = gtk.Switch.signals.state_set.connect(self.wifi_switch, *NetworkPage, &onWifiSwitch, self, .{});
        win.SettingsWindow.addRow(page, common.tr("Wi-Fi"), self.wifi_switch.as(gtk.Widget));
        const rescan = button(NetworkPage, self, common.tr("Refresh networks"), onRescan, "", "");
        rescan.as(gtk.Widget).setHalign(.start);
        page.append(rescan.as(gtk.Widget));
        page.append(self.content.as(gtk.Widget));
        self.buildStatic(page);
        _ = gtk.Widget.signals.destroy.connect(page, *NetworkPage, &onDestroy, self, .{});
        _ = gtk.Widget.signals.map.connect(page, *NetworkPage, &onMap, self, .{});
        return page;
    }

    // ---- a fixed address (dhcpcd.conf) ---------------------------------------------------------

    fn buildStatic(self: *NetworkPage, page: *gtk.Box) void {
        const h = gtk.Label.new(common.tr("Fixed address (IPv4)"));
        h.setXalign(0);
        h.as(gtk.Widget).addCssClass("title-4");
        h.as(gtk.Widget).setMarginTop(14);
        page.append(h.as(gtk.Widget));
        _ = note(page, common.tr("By default the network gives your computer its address (DHCP). To use a fixed one, choose the interface, write the address with its prefix length and apply. This is saved in /etc/dhcpcd.conf and needs your password. For Wi-Fi, connect to the network first."));
        win.SettingsWindow.addRow(page, common.tr("Interface"), self.iface_dd.as(gtk.Widget));
        win.SettingsWindow.addRow(page, common.tr("Address"), self.method_dd.as(gtk.Widget));
        self.addr.setPlaceholderText("192.168.1.20/24");
        self.gateway.setPlaceholderText(common.tr("Gateway, for example 192.168.1.1"));
        self.dns.setPlaceholderText(common.tr("DNS servers, for example 1.1.1.1 9.9.9.9"));
        page.append(self.addr.as(gtk.Widget));
        page.append(self.gateway.as(gtk.Widget));
        page.append(self.dns.as(gtk.Widget));

        const h6 = gtk.Label.new(common.tr("Fixed address (IPv6)"));
        h6.setXalign(0);
        h6.as(gtk.Widget).addCssClass("title-4");
        h6.as(gtk.Widget).setMarginTop(14);
        page.append(h6.as(gtk.Widget));
        _ = note(page, common.tr("Automatic takes the address from router advertisements (and DHCPv6). A fixed address is written with its prefix length; the router is still found from router advertisements, as dhcpcd has no setting for a fixed IPv6 gateway. Apply saves both families together."));
        win.SettingsWindow.addRow(page, common.tr("IPv6 address"), self.method6_dd.as(gtk.Widget));
        self.addr6.setPlaceholderText("fd00::20/64");
        self.dns6.setPlaceholderText(common.tr("IPv6 DNS servers, for example 2001:4860:4860::8888"));
        page.append(self.addr6.as(gtk.Widget));
        page.append(self.dns6.as(gtk.Widget));
        const apply = button(NetworkPage, self, common.tr("Apply"), onApplyStatic, "", "");
        common.elevate.gate(apply.as(gtk.Widget));
        apply.as(gtk.Widget).setHalign(.start);
        apply.as(gtk.Widget).addCssClass("suggested-action");
        page.append(apply.as(gtk.Widget));
        self.static_msg.setXalign(0);
        self.static_msg.setWrap(1);
        self.static_msg.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.static_msg.as(gtk.Widget));
        _ = gobject.Object.signals.notify.connect(self.iface_dd, *NetworkPage, &onIfaceChosen, self, .{ .detail = "selected" });
    }

    fn addIface(self: *NetworkPage, name: []const u8) void {
        if (!np.validIface(name)) return;
        const copy = gpa.dupe(u8, name) catch return;
        self.ifaces.append(gpa, copy) catch {
            gpa.free(copy);
            return;
        };
        const z = gpa.dupeSentinel(u8, name, 0) catch return;
        defer gpa.free(z);
        self.iface_model.append(z);
    }

    fn selectedIface(self: *NetworkPage) ?[]const u8 {
        const i = self.iface_dd.getSelected();
        if (i >= self.ifaces.items.len) return null;
        return self.ifaces.items[i];
    }

    fn onIfaceChosen(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *NetworkPage) callconv(.c) void {
        if (!self.refilling) self.loadStatic();
    }

    /// Fills the form from the block in dhcpcd.conf for the chosen interface, if there is one.
    fn loadStatic(self: *NetworkPage) void {
        const iface = self.selectedIface() orelse return;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var fixed: np.DhcpcdFixed = .{};
        var contents: [*]u8 = undefined;
        var len: usize = 0;
        var err: ?*glib.Error = null;
        if (glib.fileGetContents("/etc/dhcpcd.conf", &contents, &len, &err) != 0) {
            defer glib.free(contents);
            if (np.parseDhcpcdFixed(arena.allocator(), contents[0..len], iface) catch null) |found| fixed = found;
        } else if (err) |e| e.free();
        self.method_dd.setSelected(if (std.mem.eql(u8, fixed.v4.method, "manual")) 1 else 0);
        setEntry(self.addr, fixed.v4.address);
        setEntry(self.gateway, fixed.v4.gateway);
        setEntry(self.dns, fixed.v4.dns);
        self.method6_dd.setSelected(if (std.mem.eql(u8, fixed.v6.method, "manual")) 1 else 0);
        setEntry(self.addr6, fixed.v6.address);
        setEntry(self.dns6, fixed.v6.dns);
    }

    fn setEntry(entry: *gtk.Entry, text: []const u8) void {
        var buf: [400]u8 = undefined;
        entry.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch "");
    }

    /// Replaces dkde's block for the interface in dhcpcd.conf with the one on stdin (nothing on
    /// stdin removes it: back to DHCP), then asks dhcpcd to rebind.
    const static_script =
        \\iface=$1; f=/etc/dhcpcd.conf; keep=/var/lib/dkde/backups
        \\[ ! -L "$f" ] || f=$(readlink -f "$f") || exit 1
        \\tmp=$(mktemp) || exit 1
        \\new=$f.dkde-new
        \\trap 'rm -f "$tmp" "$new"' EXIT
        \\if [ -f "$f" ]; then
        \\  awk -v b="# dkde-static begin $iface" -v e="# dkde-static end $iface" '{l=$0; sub(/^[ \t]+/,"",l); sub(/[ \t\r]+$/,"",l)} l==b{if(s)bad=1; s=1; next} l==e{if(!s)bad=1; s=0; next} !s; END{exit (s||bad) ? 3 : 0}' "$f" > "$tmp" || {
        \\    echo "Nothing was changed: the dkde-static begin and end lines for $iface in $f do not pair up, or it could not be read." >&2; exit 1; }
        \\  mkdir -p "$keep" && chmod 700 "$keep" || exit 1
        \\  [ -f "$keep/dhcpcd.conf" ] || cp -p "$f" "$keep/dhcpcd.conf" || { echo "Nothing was changed: the old file could not be kept." >&2; exit 1; }
        \\fi
        \\cat >> "$tmp" || exit 1
        \\rm -f "$new"
        \\if [ -f "$f" ]; then cp -p "$f" "$new" || exit 1; else : > "$new" && chmod 644 "$new" || exit 1; fi
        \\cat "$tmp" > "$new" && mv -f "$new" "$f" || exit 1
        \\dhcpcd -n "$iface" >/dev/null 2>&1 || true
    ;

    test "the dhcpcd.conf rewrite keeps the rest of the file" {
        const a = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
        const etc = try std.mem.replaceOwned(u8, a, static_script, "/etc/", "$HOME/");
        defer a.free(etc);
        const script = try std.mem.replaceOwned(u8, a, etc, "/var/lib/dkde", "$HOME/state");
        defer a.free(script);
        const cases = [_]struct { before: []const u8, after: []const u8, status: u8 }{
            .{ .before = "one\n# dkde-static begin eth0\nold\n# dkde-static end eth0\ntwo\n", .after = "one\ntwo\nNEW\n", .status = 0 },
            // A begin without its end would take everything after it along.
            .{ .before = "one\n# dkde-static begin eth0\ntwo\n", .after = "one\n# dkde-static begin eth0\ntwo\n", .status = 1 },
            // Marker lines the form reads (it trims blanks and a carriage return) are found by the script too.
            .{ .before = "one\n  # dkde-static begin eth0\r\nold\n# dkde-static end eth0 \r\ntwo\n", .after = "one\ntwo\nNEW\n", .status = 0 },
            .{ .before = "# dkde-static end eth0\ntwo\n", .after = "# dkde-static end eth0\ntwo\n", .status = 1 },
        };
        for (cases) |case| {
            tmp.dir.deleteTree(io, "state") catch {};
            try tmp.dir.writeFile(io, .{ .sub_path = "dhcpcd.conf", .data = case.before });
            const line = try std.fmt.allocPrint(a, "HOME='{s}'; export HOME; dhcpcd() {{ :; }}; echo NEW | {{ set -- eth0; eval \"$SCRIPT\"; }}", .{root});
            defer a.free(line);
            var env: std.process.Environ.Map = .init(a);
            defer env.deinit();
            try env.put("PATH", "/usr/bin:/bin");
            try env.put("SCRIPT", script);
            const result = try std.process.run(a, io, .{ .argv = &.{ "/bin/sh", "-c", line }, .environ_map = &env });
            defer a.free(result.stdout);
            defer a.free(result.stderr);
            try std.testing.expectEqual(case.status, result.term.exited);
            const after = try tmp.dir.readFileAlloc(io, "dhcpcd.conf", a, .limited(4096));
            defer a.free(after);
            try std.testing.expectEqualStrings(case.after, after);
            try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "dhcpcd.conf.dkde-new", .{}));
            if (case.status == 0) {
                const kept = try tmp.dir.readFileAlloc(io, "state/backups/dhcpcd.conf", a, .limited(4096));
                defer a.free(kept);
                try std.testing.expectEqualStrings(case.before, kept);
            }
        }
    }

    fn onApplyStatic(self: *NetworkPage, _: []const u8, _: []const u8) void {
        const iface = self.selectedIface() orelse return self.static_msg.setText(common.tr("There is no interface to configure."));
        if (!np.validIface(iface)) return;
        const manual = self.method_dd.getSelected() == 1;
        const manual6 = self.method6_dd.getSelected() == 1;
        const ip: np.Ip = .{
            .method = if (manual) "manual" else "auto",
            .address = std.mem.trim(u8, std.mem.span(self.addr.as(gtk.Editable).getText()), " "),
            .gateway = std.mem.trim(u8, std.mem.span(self.gateway.as(gtk.Editable).getText()), " "),
            .dns = std.mem.trim(u8, std.mem.span(self.dns.as(gtk.Editable).getText()), " "),
        };
        const ip6: np.Ip = .{
            .method = if (manual6) "manual" else "auto",
            .address = std.mem.trim(u8, std.mem.span(self.addr6.as(gtk.Editable).getText()), " "),
            .dns = std.mem.trim(u8, std.mem.span(self.dns6.as(gtk.Editable).getText()), " "),
        };
        var buf: [300]u8 = undefined;
        np.checkIpDhcpcd(ip) catch |e| {
            return self.static_msg.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{np.describeCheck(e)}, 0) catch "");
        };
        np.checkFixedV6(ip6) catch |e| {
            return self.static_msg.setText(std.fmt.bufPrintSentinel(&buf, "IPv6: {s}", .{np.describeCheck6(e)}, 0) catch "");
        };
        // DNS is written only for a fixed family; a typed one for an automatic family would be dropped silently.
        if ((manual or manual6) and ((!manual and ip.dns.len > 0) or (!manual6 and ip6.dns.len > 0))) {
            return self.static_msg.setText(common.tr("DNS servers are only used for a family with a fixed address. Clear them, or choose a fixed address."));
        }
        const block = if (manual or manual6) np.dhcpcdBlockBoth(gpa, iface, ip, ip6) catch return else gpa.dupe(u8, "") catch return;
        defer gpa.free(block);
        self.static_msg.setText(common.tr("Waiting for your password\u{2026}"));
        common.elevate.run(self.window.window.as(gtk.Window), common.tr("Change the network address."), &.{ "sh", "-c", static_script, "sh", iface }, block, NetworkPage, onStaticDone, self);
    }

    fn onStaticDone(self: *NetworkPage, outcome: common.elevate.Outcome, message: []const u8) void {
        if (self.closed) return;
        switch (outcome) {
            .ok => {
                self.static_msg.setText(common.tr("Saved in /etc/dhcpcd.conf. If the address does not change, restart the dhcpcd service."));
                self.refresh();
            },
            .cancelled => self.static_msg.setText(""),
            .failed => {
                var buf: [400]u8 = undefined;
                self.static_msg.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{if (message.len > 0) message else "The address could not be saved."}, 0) catch "");
            },
        }
    }

    fn onDestroy(_: *gtk.Box, self: *NetworkPage) callconv(.c) void {
        self.closed = true;
        self.guard.kill();
        // An administrator command may still be waiting for the password with its callback pointing here.
        common.elevate.whenIdle(freePage, self);
    }

    fn freePage(data: *anyopaque) void {
        const self: *NetworkPage = @ptrCast(@alignCast(data));
        self.arena.deinit();
        if (self.pending_ssid) |s| gpa.free(s);
        for (self.ifaces.items) |n| gpa.free(n);
        self.ifaces.deinit(gpa);
        gpa.destroy(self);
    }

    fn onMap(_: *gtk.Box, self: *NetworkPage) callconv(.c) void {
        self.refresh();
    }

    fn onRescan(self: *NetworkPage, _: []const u8, _: []const u8) void {
        hw.run(NetworkPage, self.guard, &.{ "sh", "-c", hw.wifi_scan_script }, onRescanned);
    }

    fn onRescanned(self: *NetworkPage, _: bool, _: []const u8) void {
        self.refresh();
    }

    fn refresh(self: *NetworkPage) void {
        hw.run(NetworkPage, self.guard, &.{ "ip", "-br", "addr" }, onDevices);
        hw.run(NetworkPage, self.guard, &.{ "rfkill", "list", "wifi" }, onRadio);
        hw.run(NetworkPage, self.guard, &.{ "sh", "-c", hw.wifi_list_script }, onWifi);
    }

    fn onDevices(self: *NetworkPage, ok: bool, out: []const u8) void {
        if (!ok) {
            var buf: [500]u8 = undefined;
            self.status.setText(common.proc.explain(&buf, common.tr("Cannot list the network interfaces")));
            return;
        }
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        const old_selected = self.selectedIface();
        const keep: ?[]u8 = if (old_selected) |o| gpa.dupe(u8, o) catch null else null;
        defer if (keep) |k| gpa.free(k);
        self.refilling = true;
        for (self.ifaces.items) |n| gpa.free(n);
        self.ifaces.clearRetainingCapacity();
        self.iface_model.splice(0, self.iface_model.as(gio.ListModel).getNItems(), null);
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |line| {
            var tok = std.mem.tokenizeAny(u8, line, " \t\r");
            const name = tok.next() orelse continue;
            if (std.mem.eql(u8, name, "lo")) continue;
            self.addIface(name);
            const state = tok.next() orelse "";
            const addr = tok.next() orelse "";
            const entry = std.fmt.allocPrint(gpa, "{s}: {s}{s}{s}\n", .{ name, state, if (addr.len > 0) " \u{2014} " else "", addr }) catch break;
            defer gpa.free(entry);
            text.appendSlice(gpa, entry) catch break;
        }
        // Keep the chosen interface across a refresh, and what is typed for it: the form is read from
        // the file again only when another interface is chosen than before.
        if (keep) |k| for (self.ifaces.items, 0..) |n, i| if (std.mem.eql(u8, n, k)) {
            self.iface_dd.setSelected(@intCast(i));
        };
        self.refilling = false;
        const now = self.selectedIface();
        if (now != null and (keep == null or !std.mem.eql(u8, now.?, keep.?))) self.loadStatic();
        const z = gpa.dupeSentinel(u8, std.mem.trim(u8, text.items, "\n"), 0) catch return;
        defer gpa.free(z);
        self.status.setText(z);
    }

    fn onRadio(self: *NetworkPage, ok: bool, out: []const u8) void {
        if (!ok) return;
        self.syncing = true;
        self.wifi_switch.setActive(@intFromBool(!(hw.parseRfkill(out) orelse true)));
        self.syncing = false;
    }

    fn onWifiSwitch(_: *gtk.Switch, state: c_int, self: *NetworkPage) callconv(.c) c_int {
        if (self.syncing) return 0;
        hw.run(NetworkPage, self.guard, &.{ "rfkill", if (state != 0) "unblock" else "block", "wifi" }, onRescanned);
        return 0;
    }

    fn onWifi(self: *NetworkPage, ok: bool, out: []const u8) void {
        clear(self.content);
        _ = self.arena.reset(.retain_capacity);
        if (!ok) return;
        const nets = hw.parseWifi(self.arena.allocator(), out) catch return;
        if (nets.len == 0) _ = note(self.content, common.tr("No Wi-Fi networks found."));
        for (nets) |n| {
            var title_buf: [160]u8 = undefined;
            const title = std.fmt.bufPrintSentinel(&title_buf, "{s}", .{hw.ssidLabel(n)}, 0) catch continue;
            var desc_buf: [64]u8 = undefined;
            const desc = std.fmt.bufPrintSentinel(&desc_buf, "Signal {d}%{s}{s}", .{ n.signal, if (n.secured) ", secured" else ", open", if (n.in_use) ", connected" else "" }, 0) catch continue;
            const btn = if (n.in_use)
                button(NetworkPage, self, common.tr("Disconnect"), onDisconnect, n.raw, "")
            else
                button(NetworkPage, self, common.tr("Connect"), onConnect, n.raw, if (n.secured) "secured" else "");
            win.SettingsWindow.addRowDesc(self.content, title, desc, btn.as(gtk.Widget));
        }
    }

    fn onDisconnect(self: *NetworkPage, ssid: []const u8, _: []const u8) void {
        _ = ssid;
        hw.run(NetworkPage, self.guard, &.{ "wpa_cli", "disconnect" }, onRescanned);
    }

    /// Tries a saved profile (or an open network) first; asks for a password
    /// only when that fails on a secured network.
    fn onConnect(self: *NetworkPage, ssid: []const u8, secured: []const u8) void {
        if (self.connecting) return;
        if (self.pending_ssid) |s| gpa.free(s);
        self.pending_ssid = gpa.dupe(u8, ssid) catch return;
        self.pending_secured = secured.len > 0;
        self.status.setText(common.tr("Connecting\u{2026}"));
        self.connect(ssid, "", secured.len > 0, onConnectTried);
    }

    fn onConnectTried(self: *NetworkPage, ok: bool, _: []const u8) void {
        self.connecting = false;
        if (ok) return self.refresh();
        if (!self.pending_secured) {
            self.status.setText(common.tr("Could not connect to that network."));
            return;
        }
        var title_buf: [200]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&title_buf, "{s}: {s}", .{ common.tr("Wi-Fi password"), self.pending_ssid orelse "" }, 0) catch common.tr("Wi-Fi password");
        openForm(NetworkPage, self.window.window.as(gtk.Window), self, title, common.tr("Connect"), &.{.{ .label = common.tr("Password"), .secret = true }}, onPassword);
    }

    fn onPassword(self: *NetworkPage, values: []const []const u8) void {
        const ssid = self.pending_ssid orelse return;
        // A control character would act on wpa_cli's line editor.
        for (values[0]) |c| if (c < 0x20 or c == 0x7f) {
            self.status.setText(common.tr("A Wi-Fi password cannot hold control characters."));
            return;
        };
        self.status.setText(common.tr("Connecting\u{2026}"));
        self.connect(ssid, values[0], true, onPasswordTried);
    }

    /// `ssid` is the name as wpa_cli prints it.
    fn connect(self: *NetworkPage, ssid: []const u8, password: []const u8, secured: bool, done: *const fn (*NetworkPage, bool, []const u8) void) void {
        const hex = hw.ssidHex(gpa, ssid) catch return;
        defer gpa.free(hex);
        const line = std.mem.concat(gpa, u8, &.{ password, "\n" }) catch return;
        defer {
            std.crypto.secureZero(u8, line);
            gpa.free(line);
        }
        self.connecting = true;
        hw.runInput(NetworkPage, self.guard, &.{ "sh", "-c", hw.wifi_connect_script, "sh", ssid, hex, if (secured) "secured" else "" }, line, done);
    }

    fn onPasswordTried(self: *NetworkPage, ok: bool, _: []const u8) void {
        self.connecting = false;
        if (!ok) {
            var buf: [500]u8 = undefined;
            self.status.setText(common.proc.explain(&buf, common.tr("Could not connect (check the password)")));
        }
        self.refresh();
    }
};

// ============================================================================================
// Bluetooth
// ============================================================================================

pub const BluetoothPage = struct {
    window: *SettingsWindow,
    guard: *hw.Guard(BluetoothPage) = undefined,
    content: *gtk.Box,
    status: *gtk.Label,
    power_switch: *gtk.Switch,
    syncing: bool = false,
    arena: std.heap.ArenaAllocator,
    all: []hw.BtDevice = &.{},
    paired: []hw.BtDevice = &.{},
    scanning: bool = false,
    /// The three listings arrive separately; the list is drawn when all are in.
    batch: hw.Batch = .{},
    poll: Poll = undefined,
    /// What the lists said when the rows were last drawn: the same answer leaves the rows alone.
    drawn: ?[]u8 = null,
    outputs: [3]?[]u8 = .{ null, null, null },

    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = win.SettingsWindow.newPage(common.tr("Bluetooth"));
        if (!hw.hasProgram("bluetoothctl")) {
            _ = note(page, common.tr("Bluetooth settings need BlueZ. Install the package bluez (provides bluetoothctl), start bluetoothd and make sure it can reach the system bus."));
            return page;
        }
        const self = gpa.create(BluetoothPage) catch @panic("OOM");
        self.* = .{
            .window = window,
            .content = gtk.Box.new(.vertical, 8),
            .status = gtk.Label.new(""),
            .power_switch = gtk.Switch.new(),
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        self.guard = hw.Guard(BluetoothPage).create(self);
        self.poll = .{ .seconds = 4, .tick = onTick, .data = self };
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.status.as(gtk.Widget));
        _ = gtk.Switch.signals.state_set.connect(self.power_switch, *BluetoothPage, &onPower, self, .{});
        win.SettingsWindow.addRow(page, common.tr("Bluetooth"), self.power_switch.as(gtk.Widget));
        const scan = button(BluetoothPage, self, common.tr("Scan for devices"), onScan, "", "");
        scan.as(gtk.Widget).setHalign(.start);
        page.append(scan.as(gtk.Widget));
        page.append(self.content.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(page, *BluetoothPage, &onDestroy, self, .{});
        _ = gtk.Widget.signals.map.connect(page, *BluetoothPage, &onMap, self, .{});
        _ = gtk.Widget.signals.unmap.connect(page, *BluetoothPage, &onUnmap, self, .{});
        return page;
    }

    fn onDestroy(_: *gtk.Box, self: *BluetoothPage) callconv(.c) void {
        self.poll.stop();
        if (self.drawn) |d| gpa.free(d);
        self.guard.kill();
        self.freeOutputs();
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn freeOutputs(self: *BluetoothPage) void {
        for (&self.outputs) |*o| {
            if (o.*) |text| gpa.free(text);
            o.* = null;
        }
    }

    fn onMap(_: *gtk.Box, self: *BluetoothPage) callconv(.c) void {
        self.refresh();
        self.poll.start();
    }

    fn onUnmap(_: *gtk.Box, self: *BluetoothPage) callconv(.c) void {
        self.poll.stop();
    }

    /// A device connects, a pairing ends, the adapter is switched off elsewhere: look again unless a look is
    /// already under way.
    fn onTick(data: *anyopaque) void {
        const self: *BluetoothPage = @ptrCast(@alignCast(data));
        if (self.batch.waiting == 0) self.refresh();
    }

    fn refresh(self: *BluetoothPage) void {
        if (!self.batch.start(4)) return;
        self.freeOutputs();
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "show" }, onShow);
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "devices" }, onAll);
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "devices", "Paired" }, onPaired);
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "devices", "Connected" }, onConnected);
    }

    fn keep(self: *BluetoothPage, slot: usize, out: []const u8) void {
        if (self.outputs[slot]) |old| gpa.free(old);
        self.outputs[slot] = gpa.dupe(u8, out) catch null;
        self.answered();
    }

    fn answered(self: *BluetoothPage) void {
        switch (self.batch.done()) {
            .wait => {},
            .draw => self.draw(),
            .restart => self.refresh(),
        }
    }

    fn onShow(self: *BluetoothPage, ok: bool, out: []const u8) void {
        if (!ok) {
            var buf: [500]u8 = undefined;
            self.status.setText(common.proc.explain(&buf, common.tr("No Bluetooth adapter found, or bluetoothd is not running")));
        } else {
            self.status.setText("");
            self.syncing = true;
            self.power_switch.setActive(@intFromBool(hw.parseBtPowered(out)));
            self.syncing = false;
        }
        self.answered();
    }
    fn onAll(self: *BluetoothPage, _: bool, out: []const u8) void {
        self.keep(0, out);
    }
    fn onPaired(self: *BluetoothPage, _: bool, out: []const u8) void {
        self.keep(1, out);
    }
    fn onConnected(self: *BluetoothPage, _: bool, out: []const u8) void {
        self.keep(2, out);
    }

    fn forgetDrawn(self: *BluetoothPage) void {
        if (self.drawn) |d| gpa.free(d);
        self.drawn = null;
    }

    fn draw(self: *BluetoothPage) void {
        var key: std.ArrayList(u8) = .empty;
        defer key.deinit(gpa);
        for (self.outputs) |o| {
            key.appendSlice(gpa, o orelse "") catch break;
            key.append(gpa, 0) catch break;
        }
        if (self.drawn) |old| {
            if (std.mem.eql(u8, old, key.items)) return;
            gpa.free(old);
        }
        self.drawn = gpa.dupe(u8, key.items) catch null;
        clear(self.content);
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        // A parse that fails is tried again on the next answer.
        const all = hw.parseBtDevices(a, self.outputs[0] orelse "") catch return self.forgetDrawn();
        const paired = hw.parseBtDevices(a, self.outputs[1] orelse "") catch return self.forgetDrawn();
        const connected = hw.parseBtDevices(a, self.outputs[2] orelse "") catch return self.forgetDrawn();
        if (all.len == 0) _ = note(self.content, common.tr("No devices yet. Put a device in pairing mode and choose Scan for devices."));
        for (all) |d| {
            const name = a.dupeSentinel(u8, d.name, 0) catch continue;
            const is_connected = hw.btContains(connected, d.address);
            const is_paired = hw.btContains(paired, d.address);
            const desc = a.dupeSentinel(u8, if (is_connected) "Connected" else if (is_paired) "Paired" else "Not paired", 0) catch continue;
            const main = if (is_connected)
                button(BluetoothPage, self, common.tr("Disconnect"), onDisconnect, d.address, "")
            else if (is_paired)
                button(BluetoothPage, self, common.tr("Connect"), onConnect, d.address, "")
            else
                button(BluetoothPage, self, common.tr("Pair"), onPair, d.address, "");
            const forget = button(BluetoothPage, self, common.tr("Remove"), onRemove, d.address, "");
            win.SettingsWindow.addRowDesc(self.content, name, desc, buttonRow(&.{ main, forget }).as(gtk.Widget));
        }
    }

    fn onPower(_: *gtk.Switch, state: c_int, self: *BluetoothPage) callconv(.c) c_int {
        if (self.syncing) return 0;
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "power", if (state != 0) "on" else "off" }, onDone);
        return 0;
    }

    fn onDone(self: *BluetoothPage, _: bool, _: []const u8) void {
        self.refresh();
    }

    fn onScan(self: *BluetoothPage, _: []const u8, _: []const u8) void {
        if (self.scanning) return;
        self.scanning = true;
        self.status.setText(common.tr("Scanning for 10 seconds\u{2026}"));
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "--timeout", "10", "scan", "on" }, onScanned);
    }

    fn onScanned(self: *BluetoothPage, _: bool, _: []const u8) void {
        self.scanning = false;
        self.status.setText("");
        self.refresh();
    }

    fn onConnect(self: *BluetoothPage, address: []const u8, _: []const u8) void {
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "connect", address }, onDone);
    }

    fn onDisconnect(self: *BluetoothPage, address: []const u8, _: []const u8) void {
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "disconnect", address }, onDone);
    }

    fn onRemove(self: *BluetoothPage, address: []const u8, _: []const u8) void {
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "remove", address }, onDone);
    }

    var last_address: [32]u8 = undefined;
    var last_len: usize = 0;

    /// Pairs, then trusts and connects. A one-shot bluetoothctl has no agent
    /// of its own, so one that needs no input is registered for the call; this
    /// covers headphones, mice and keyboards that do not ask for a PIN.
    fn onPair(self: *BluetoothPage, address: []const u8, _: []const u8) void {
        last_len = @min(address.len, last_address.len);
        @memcpy(last_address[0..last_len], address[0..last_len]);
        self.status.setText(common.tr("Pairing\u{2026}"));
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "--agent", "NoInputNoOutput", "pair", address }, onPaired2);
    }

    fn onPaired2(self: *BluetoothPage, ok: bool, _: []const u8) void {
        if (!ok) {
            var buf: [500]u8 = undefined;
            self.status.setText(common.proc.explain(&buf, common.tr("Pairing failed. The device may need a PIN, which this page does not support yet")));
            return self.refresh();
        }
        self.status.setText("");
        const address = last_address[0..last_len];
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "trust", address }, onTrusted);
    }

    fn onTrusted(self: *BluetoothPage, _: bool, _: []const u8) void {
        hw.run(BluetoothPage, self.guard, &.{ "bluetoothctl", "connect", last_address[0..last_len] }, onDone);
    }
};

// Printers: see printerpage.zig.
pub const PrintersPage = @import("printerpage.zig").PrintersPage;

// ============================================================================================
// Sound devices and speaker test
// ============================================================================================

pub const SoundDevices = struct {
    window: *SettingsWindow,
    backend: common.audio.Backend,
    sinks: []hw.Node,
    sources: []hw.Node,
    /// Owns the node names the slices above point into.
    text: []u8,
    sink_drop: *gtk.DropDown,
    source_drop: *gtk.DropDown,
    status: *gtk.Label,
    left_wav: ?[:0]u8 = null,
    right_wav: ?[:0]u8 = null,
    both_wav: ?[:0]u8 = null,
    guard: *hw.Guard(SoundDevices) = undefined,
    poll: Poll = undefined,
    /// Set while the pickers are changed by the page itself, which must not set the default device.
    syncing: bool = false,
    /// The page is being destroyed: GTK may still notify while it takes the pickers apart. Freed in an idle.
    dead: bool = false,

    /// Adds the output and input pickers and the speaker test to `page`.
    pub fn add(window: *SettingsWindow, page: *gtk.Box, backend: common.audio.Backend) void {
        const self = gpa.create(SoundDevices) catch return;
        self.* = .{ .window = window, .backend = backend, .sinks = &.{}, .sources = &.{}, .text = &.{}, .sink_drop = undefined, .source_drop = undefined, .status = gtk.Label.new("") };
        self.guard = hw.Guard(SoundDevices).create(self);
        self.poll = .{ .seconds = 4, .tick = onTick, .data = self };
        self.load();
        self.sink_drop = self.picker(self.sinks);
        self.source_drop = self.picker(self.sources);
        win.SettingsWindow.addRowDesc(page, common.tr("Output device"), common.tr("Where sound plays."), self.sink_drop.as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Input device"), common.tr("Which microphone is used."), self.source_drop.as(gtk.Widget));
        _ = gobject.Object.signals.notify.connect(self.sink_drop, *SoundDevices, &onSinkPicked, self, .{ .detail = "selected" });
        _ = gobject.Object.signals.notify.connect(self.source_drop, *SoundDevices, &onSourcePicked, self, .{ .detail = "selected" });

        const left = gtk.Button.newWithLabel(common.tr("Left"));
        const right = gtk.Button.newWithLabel(common.tr("Right"));
        const both = gtk.Button.newWithLabel(common.tr("Both"));
        _ = gtk.Button.signals.clicked.connect(left, *SoundDevices, &onTestLeft, self, .{});
        _ = gtk.Button.signals.clicked.connect(right, *SoundDevices, &onTestRight, self, .{});
        _ = gtk.Button.signals.clicked.connect(both, *SoundDevices, &onTestBoth, self, .{});
        win.SettingsWindow.addRowDesc(page, common.tr("Test speakers"), common.tr("Plays a short tone on the selected output."), buttonRow(&.{ left, right, both }).as(gtk.Widget));
        self.status.setXalign(0);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.status.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(page, *SoundDevices, &onDestroy, self, .{});
        _ = gtk.Widget.signals.map.connect(page, *SoundDevices, &onMap, self, .{});
        _ = gtk.Widget.signals.unmap.connect(page, *SoundDevices, &onUnmap, self, .{});
    }

    fn onMap(_: *gtk.Box, self: *SoundDevices) callconv(.c) void {
        self.poll.start();
    }

    fn onUnmap(_: *gtk.Box, self: *SoundDevices) callconv(.c) void {
        self.poll.stop();
    }

    /// A headset is plugged in, a default device is changed by the panel or a key: look again (off the
    /// interface's thread, so a sound server that is slow to answer does not freeze the window).
    fn onTick(data: *anyopaque) void {
        const self: *SoundDevices = @ptrCast(@alignCast(data));
        switch (self.backend) {
            .wpctl => hw.run(SoundDevices, self.guard, &.{ "wpctl", "status" }, onAnswer),
            .pactl => hw.run(SoundDevices, self.guard, &.{ "sh", "-c", "pactl list short sinks; echo '#--'; pactl list short sources; echo '#--'; pactl get-default-sink; echo '#--'; pactl get-default-source" }, onAnswer),
        }
    }

    fn sameNodes(a: []const hw.Node, b: []const hw.Node) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (x.default != y.default or !std.mem.eql(u8, x.name, y.name)) return false;
        return true;
    }

    fn onAnswer(self: *SoundDevices, ok: bool, out: []const u8) void {
        if (!ok or out.len == 0) return;
        var text: []u8 = undefined;
        var sinks: []hw.Node = undefined;
        var sources: []hw.Node = undefined;
        switch (self.backend) {
            .wpctl => {
                text = gpa.dupe(u8, out) catch return;
                sinks = hw.parseWpctlNodes(gpa, text, "Sinks") catch &.{};
                sources = hw.parseWpctlNodes(gpa, text, "Sources") catch &.{};
            },
            .pactl => {
                var parts = std.mem.splitSequence(u8, out, "#--\n");
                const psinks = parts.next() orelse return;
                const psources = parts.next() orelse return;
                const dsink = std.mem.trim(u8, parts.next() orelse "", "\n ");
                const dsource = std.mem.trim(u8, parts.next() orelse "", "\n ");
                var all: std.ArrayList(u8) = .empty;
                defer all.deinit(gpa);
                all.appendSlice(gpa, psinks) catch return;
                const split = all.items.len;
                all.appendSlice(gpa, psources) catch return;
                all.appendSlice(gpa, dsink) catch return;
                all.append(gpa, '\n') catch return;
                all.appendSlice(gpa, dsource) catch return;
                text = all.toOwnedSlice(gpa) catch return;
                const sink_name = text[split + psources.len ..][0..dsink.len];
                const source_name = text[split + psources.len + dsink.len + 1 ..][0..dsource.len];
                sinks = hw.parsePactlShort(gpa, text[0..split], sink_name) catch &.{};
                sources = hw.parsePactlShort(gpa, text[split .. split + psources.len], source_name) catch &.{};
            },
        }
        if (sameNodes(sinks, self.sinks) and sameNodes(sources, self.sources)) {
            gpa.free(sinks);
            gpa.free(sources);
            gpa.free(text);
            return;
        }
        // Not while a list is open: the choice being made would move under the pointer.
        if (self.sink_drop.as(gtk.Widget).hasFocus() != 0 or self.source_drop.as(gtk.Widget).hasFocus() != 0) {
            gpa.free(sinks);
            gpa.free(sources);
            gpa.free(text);
            return;
        }
        gpa.free(self.sinks);
        gpa.free(self.sources);
        gpa.free(self.text);
        self.sinks = sinks;
        self.sources = sources;
        self.text = text;
        self.syncing = true;
        defer self.syncing = false;
        self.fill(self.sink_drop, self.sinks);
        self.fill(self.source_drop, self.sources);
    }

    /// Replaces the entries of an existing picker and selects the default device.
    fn fill(self: *SoundDevices, dropdown: *gtk.DropDown, nodes: []const hw.Node) void {
        _ = self;
        const strings = gtk.StringList.new(null);
        for (nodes) |n| {
            const z = gpa.dupeSentinel(u8, n.name, 0) catch continue;
            defer gpa.free(z);
            strings.append(z);
        }
        if (nodes.len == 0) strings.append(common.tr("(none found)"));
        dropdown.setModel(strings.as(gio.ListModel));
        for (nodes, 0..) |n, i| if (n.default) dropdown.setSelected(@intCast(i));
    }

    fn onDestroy(_: *gtk.Box, self: *SoundDevices) callconv(.c) void {
        self.poll.stop();
        self.guard.kill();
        self.dead = true;
        // The pickers are taken apart after this handler and may notify: the struct goes in an idle.
        _ = glib.idleAdd(freeIdle, self);
    }

    fn freeIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *SoundDevices = @ptrCast(@alignCast(data.?));
        gpa.free(self.sinks);
        gpa.free(self.sources);
        gpa.free(self.text);
        for ([_]?[:0]u8{ self.left_wav, self.right_wav, self.both_wav }) |w| if (w) |path| gpa.free(path);
        gpa.destroy(self);
        return 0;
    }

    fn capture(argv: []const []const u8) ?[]u8 {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        for (argv, 0..) |arg, i| {
            if (i > 0) line.append(gpa, ' ') catch return null;
            line.appendSlice(gpa, arg) catch return null;
        }
        return win.captureBriefly(gpa, line.items);
    }

    fn load(self: *SoundDevices) void {
        switch (self.backend) {
            .wpctl => {
                const text = capture(&.{ "wpctl", "status" }) orelse return;
                self.text = text;
                self.sinks = hw.parseWpctlNodes(gpa, text, "Sinks") catch &.{};
                self.sources = hw.parseWpctlNodes(gpa, text, "Sources") catch &.{};
            },
            .pactl => {
                const sinks = capture(&.{ "pactl", "list", "short", "sinks" }) orelse return;
                const sources = capture(&.{ "pactl", "list", "short", "sources" }) orelse "";
                const dsink = capture(&.{ "pactl", "get-default-sink" }) orelse "";
                const dsource = capture(&.{ "pactl", "get-default-source" }) orelse "";
                // One buffer keeps every name alive: sinks, then sources.
                var all: std.ArrayList(u8) = .empty;
                all.appendSlice(gpa, sinks) catch return;
                const split = all.items.len;
                all.appendSlice(gpa, sources) catch return;
                self.text = all.toOwnedSlice(gpa) catch return;
                self.sinks = hw.parsePactlShort(gpa, self.text[0..split], dsink) catch &.{};
                self.sources = hw.parsePactlShort(gpa, self.text[split..], dsource) catch &.{};
            },
        }
    }

    fn picker(self: *SoundDevices, nodes: []const hw.Node) *gtk.DropDown {
        _ = self;
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(gpa);
        for (nodes) |n| names.append(gpa, n.name) catch {};
        if (nodes.len == 0) names.append(gpa, common.tr("(none found)")) catch {};
        const dropdown = dropdownOf(names.items);
        for (nodes, 0..) |n, i| if (n.default) dropdown.setSelected(@intCast(i));
        return dropdown;
    }

    fn setDefault(self: *SoundDevices, node: hw.Node, is_sink: bool) void {
        switch (self.backend) {
            .wpctl => {
                var buf: [16]u8 = undefined;
                const id = std.fmt.bufPrint(&buf, "{d}", .{node.id}) catch return;
                common.appinfo.spawn(gpa, &.{ "wpctl", "set-default", id });
            },
            .pactl => common.appinfo.spawn(gpa, &.{ "pactl", if (is_sink) "set-default-sink" else "set-default-source", node.name }),
        }
    }

    fn onSinkPicked(dd: *gtk.DropDown, _: *gobject.ParamSpec, self: *SoundDevices) callconv(.c) void {
        if (self.syncing or self.dead) return;
        const i = dd.getSelected();
        if (i < self.sinks.len) self.setDefault(self.sinks[i], true);
    }

    fn onSourcePicked(dd: *gtk.DropDown, _: *gobject.ParamSpec, self: *SoundDevices) callconv(.c) void {
        if (self.syncing or self.dead) return;
        const i = dd.getSelected();
        if (i < self.sources.len) self.setDefault(self.sources[i], false);
    }

    fn wavPath(self: *SoundDevices, slot: *?[:0]u8, name: []const u8, left: bool, right: bool) ?[:0]const u8 {
        _ = self;
        if (slot.*) |p| return p;
        const cache = std.mem.span(glib.getUserCacheDir());
        const dir = std.fmt.allocPrintSentinel(gpa, "{s}/dkde", .{cache}, 0) catch return null;
        defer gpa.free(dir);
        _ = glib.mkdirWithParents(dir, 0o755);
        const path = std.fmt.allocPrintSentinel(gpa, "{s}/tone-{s}.wav", .{ dir, name }, 0) catch return null;
        const bytes = hw.toneWav(gpa, left, right) catch {
            gpa.free(path);
            return null;
        };
        defer gpa.free(bytes);
        if (!common.fsio.tryWrite(path, bytes)) {
            gpa.free(path);
            return null;
        }
        slot.* = path;
        return path;
    }

    fn play(self: *SoundDevices, path: ?[:0]const u8) void {
        const file = path orelse {
            self.status.setText(common.tr("Could not write the test tone."));
            return;
        };
        // PipeWire's player first (it follows the default device), then the
        // PulseAudio one, which also works on WSL.
        const player: []const u8 = if (hw.hasProgram("pw-play") and self.backend == .wpctl) "pw-play" else if (hw.hasProgram("paplay")) "paplay" else if (hw.hasProgram("pw-play")) "pw-play" else {
            self.status.setText(common.tr("No player found. Install pipewire-bin (pw-play) or pulseaudio-utils (paplay)."));
            return;
        };
        self.status.setText("");
        common.appinfo.spawn(gpa, &.{ player, file });
    }

    fn onTestLeft(_: *gtk.Button, self: *SoundDevices) callconv(.c) void {
        self.play(self.wavPath(&self.left_wav, "left", true, false));
    }
    fn onTestRight(_: *gtk.Button, self: *SoundDevices) callconv(.c) void {
        self.play(self.wavPath(&self.right_wav, "right", false, true));
    }
    fn onTestBoth(_: *gtk.Button, self: *SoundDevices) callconv(.c) void {
        self.play(self.wavPath(&self.both_wav, "both", true, true));
    }
};

// ============================================================================================
// Date & time
// ============================================================================================

test "picking a calendar changes a format that would not show it, and leaves the person's own" {
    const t = std.testing;
    const F = DateTimePage.formatFor;
    const plain = "%-I:%M %p\\n%-m/%-d/%Y";
    try t.expectEqualStrings(DateTimePage.rosquin_format, F(.rosquin_months, plain).?);
    try t.expectEqualStrings(DateTimePage.calendar_format, F(.julian, plain).?);
    // Back to Gregorian only from a format this page put there.
    try t.expect(F(.gregorian, plain) == null);
    try t.expectEqualStrings("%-I:%M %p\n%-m/%-d/%Y", F(.gregorian, "@g %-I:%M %p\\n@n @d").?);
    try t.expect(F(.rosquin_weeks, "%H:%M @D") == null);
    try t.expect(F(.gregorian, "%H:%M @D") == null);
}

pub const DateTimePage = struct {
    const Preset = struct { label: [:0]const u8, format: []const u8 };
    const presets = [_]Preset{
        .{ .label = "12-hour, time and date", .format = "%-I:%M %p\n%-m/%-d/%Y" },
        .{ .label = "12-hour, time only", .format = "%-I:%M %p" },
        .{ .label = "24-hour, time and date", .format = "%H:%M\n%Y-%m-%d" },
        .{ .label = "24-hour, time only", .format = "%H:%M" },
        .{ .label = "12-hour with seconds", .format = "%-I:%M:%S %p\n%-m/%-d/%Y" },
        .{ .label = "24-hour with seconds", .format = "%H:%M:%S\n%Y-%m-%d" },
        .{ .label = "Weekday, 12-hour time", .format = "%a %-I:%M %p" },
        .{ .label = "Chosen calendar: weekday and date", .format = "%-I:%M %p\n@N, @n @d, @Y" },
        .{ .label = "Rosquin: day code and date", .format = "%-I:%M %p\n@D/@y  Yr @Y  @n @d" },
        .{ .label = "Rosquin: day code only", .format = "@D" },
        // The day's glyph, drawn from the Rosquin Glyphs font, beside the time and date.
        .{ .label = "Rosquin glyph: with time and date", .format = "@g %-I:%M %p\n@n @d" },
        .{ .label = "Rosquin glyph: with day code", .format = "@g %-I:%M %p\n@D/@y" },
        .{ .label = "Rosquin glyph only", .format = "@g" },
        .{ .label = "Custom", .format = "" },
    };

    const State = struct {
        window: *SettingsWindow,
        dropdown: *gtk.DropDown,
        entry: *gtk.Entry,
        zones: [][]u8,
        zone_text: []u8,
        status: *gtk.Label,
        /// The row of the zone the system has now, to go back to when a change is cancelled or fails.
        zone_index: u32 = 0,
        /// Set while the box is put back, so that doing so asks for nothing.
        zone_reverting: bool = false,
        /// The "from the network" switch, cleared by GTK if it goes away first.
        net_switch: ?*gtk.Switch = null,
        /// The page has been destroyed; `st` is freed once no administrator command answers to it.
        dead: bool = false,
    };

    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = win.SettingsWindow.newPage(common.tr("Date & time"));
        const st = gpa.create(State) catch @panic("OOM");
        st.* = .{ .window = window, .dropdown = undefined, .entry = undefined, .zones = &.{}, .zone_text = &.{}, .status = gtk.Label.new("") };

        // Clock format: a preset, or any strftime pattern.
        const current = window.panel.getString(gpa, "panel", "clock-format", presets[0].format) catch null;
        defer if (current) |c| gpa.free(c);
        var names: [presets.len][]const u8 = undefined;
        var selected: u32 = presets.len - 1;
        for (presets, 0..) |p, i| {
            names[i] = p.label;
            if (current != null and p.format.len > 0 and std.mem.eql(u8, p.format, current.?)) selected = @intCast(i);
        }
        st.dropdown = dropdownOf(&names);
        st.dropdown.setSelected(selected);
        win.SettingsWindow.addRowDesc(page, common.tr("Clock style"), common.tr("What the taskbar clock shows."), st.dropdown.as(gtk.Widget));
        // The clock's own font and size; until one is chosen it follows the theme (a little smaller than other text).
        {
            const font_box = gtk.Box.new(.horizontal, 6);
            font_box.append(window.fontRow(&window.panel, "panel", "clock-font", "Sans 11", false).as(gtk.Widget));
            const reset = gtk.Button.newWithLabel(common.tr("Theme font"));
            reset.as(gtk.Widget).setValign(.start);
            reset.as(gtk.Widget).setTooltipText(common.tr("Go back to the theme's clock font (the picker keeps showing the last choice until this page is opened again)"));
            _ = gtk.Button.signals.clicked.connect(reset, *State, &onClockFontReset, st, .{});
            font_box.append(reset.as(gtk.Widget));
            win.SettingsWindow.addRowDesc(page, common.tr("Clock font"), common.tr("The font and size of the taskbar clock, for a screen where it is hard to read"), font_box.as(gtk.Widget));
        }
        // The calendar the date codes (@Y, @n, @d, ...) count in: every system dkde-calendar has.
        const systems = comptime std.enums.values(calsys.System);
        var calendar_names: [systems.len][]const u8 = undefined;
        inline for (systems, 0..) |sys, i| calendar_names[i] = sys.label();
        const calendar_now = currentCalendar(window);
        const calendar_drop = dropdownOf(&calendar_names);
        inline for (systems, 0..) |sys, i| if (sys == calendar_now) calendar_drop.setSelected(@intCast(i));
        _ = gobject.Object.signals.notify.connect(calendar_drop, *State, &onCalendar, st, .{ .detail = "selected" });
        win.SettingsWindow.addRowDesc(page, common.tr("Calendar"), common.tr("The calendar the date codes in the clock format count in: @Y year, @n month name, @m month number, @d day, @N weekday name, @e weekday number. The Rosquin calendars add @D day code, @y day of the year and @w week. The % codes (strftime) are always Gregorian."), calendar_drop.as(gtk.Widget));
        // The format can hold a line break; the box shows it as \\n and writes the real one.
        st.entry = gtk.Entry.new();
        st.entry.as(gtk.Widget).setHexpand(1);
        const shown = escapeBreaks(gpa, current orelse presets[0].format) catch null;
        defer if (shown) |t| gpa.free(t);
        if (shown) |t| st.entry.as(gtk.Editable).setText(t);
        _ = gtk.Editable.signals.changed.connect(st.entry.as(gtk.Editable), *State, &onFormatEdited, st, .{});
        win.SettingsWindow.addRowDesc(page, common.tr("Custom format"), common.tr("strftime codes, for example %a %d %b %H:%M. Write \\n for a second line."), st.entry.as(gtk.Widget));
        _ = gobject.Object.signals.notify.connect(st.dropdown, *State, &onPreset, st, .{ .detail = "selected" });

        // Time zone.
        loadZones(st);
        const now = currentZone();
        defer if (now) |n| gpa.free(n);
        // The system's own zone may be one the index leaves out (Etc/UTC, Etc/GMT+5, a
        // zone renamed since): list it, or the box would show the first row as if it were set.
        if (now) |n| addZoneIfMissing(st, n);
        if (st.zones.len > 0) {
            const zone_drop = dropdownOf(@ptrCast(st.zones));
            if (now) |n| for (st.zones, 0..) |z, i| if (std.mem.eql(u8, z, n)) {
                zone_drop.setSelected(@intCast(i));
                st.zone_index = @intCast(i);
            };
            _ = gobject.Object.signals.notify.connect(zone_drop, *State, &onZone, st, .{ .detail = "selected" });
            common.elevate.gate(zone_drop.as(gtk.Widget));
            win.SettingsWindow.addRowDesc(page, common.tr("Time zone"), common.tr("Changing it asks for the administrator password."), zone_drop.as(gtk.Widget));
        }

        if (TimeService.find() != null) {
            const net = gtk.Switch.new();
            net.setActive(@intFromBool(TimeService.running()));
            _ = gtk.Switch.signals.state_set.connect(net, *SettingsWindow, &onNetworkTime, window, .{});
            st.net_switch = net;
            net.as(gobject.Object).addWeakPointer(@ptrCast(&st.net_switch));
            common.elevate.gate(net.as(gtk.Widget));
            win.SettingsWindow.addRowDesc(page, common.tr("Set the time from the network"), common.tr("A time service keeps the clock right. When off, the clock runs from the computer's hardware clock and you set it below."), net.as(gtk.Widget));
        }

        const set = gtk.Button.newWithLabel(common.tr("Change\u{2026}"));
        _ = gtk.Button.signals.clicked.connect(set, *State, &onSetTime, st, .{});
        common.elevate.gate(set.as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Set date and time"), common.tr("Sets the system clock and the hardware clock. This switches network time off, which would otherwise undo it."), set.as(gtk.Widget));

        st.status.setXalign(0);
        st.status.setWrap(1);
        st.status.as(gtk.Widget).addCssClass("dim-label");
        page.append(st.status.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(page, *State, &onDestroy, st, .{});
        return page;
    }

    fn onDestroy(_: *gtk.Box, st: *State) callconv(.c) void {
        // The switch is still alive here (its parent is going); when it is finalized later it would write
        // null into `st`, which is freed below.
        if (st.net_switch) |sw| sw.as(gobject.Object).removeWeakPointer(@ptrCast(&st.net_switch));
        st.net_switch = null;
        st.dead = true;
        common.elevate.whenIdle(freeState, st);
    }

    fn freeState(raw: *anyopaque) void {
        const st: *State = @ptrCast(@alignCast(raw));
        for (st.zones) |z| gpa.free(z);
        gpa.free(st.zones);
        gpa.destroy(st);
    }

    fn onPreset(dd: *gtk.DropDown, _: *gobject.ParamSpec, st: *State) callconv(.c) void {
        const i = dd.getSelected();
        if (i >= presets.len or presets[i].format.len == 0) return;
        const shown = escapeBreaks(gpa, presets[i].format) catch return;
        defer gpa.free(shown);
        st.entry.as(gtk.Editable).setText(shown);
    }

    /// The calendar the clock uses now.
    fn currentCalendar(window: *SettingsWindow) calsys.System {
        const name = window.panel.getString(gpa, "panel", "clock-calendar", "gregorian") catch return .gregorian;
        defer gpa.free(name);
        return calsys.System.parse(name);
    }

    fn onCalendar(dd: *gtk.DropDown, _: *gobject.ParamSpec, st: *State) callconv(.c) void {
        const systems = comptime std.enums.values(calsys.System);
        const i = dd.getSelected();
        if (i >= systems.len) return;
        st.window.panel.setString("panel", "clock-calendar", systems[i].name()) catch {};
        // The % codes are always Gregorian: a format without @ codes would not show the choice.
        const now = std.mem.span(st.entry.as(gtk.Editable).getText());
        const format = formatFor(systems[i], now) orelse return;
        for (presets, 0..) |p, n| if (std.mem.eql(u8, p.format, format)) st.dropdown.setSelected(@intCast(n));
        const shown = escapeBreaks(gpa, format) catch return;
        defer gpa.free(shown);
        st.entry.as(gtk.Editable).setText(shown);
    }

    const rosquin_format = "@g %-I:%M %p\n@n @d";
    const calendar_format = "%-I:%M %p\n@N, @n @d, @Y";

    /// The clock format to change to when `system` is picked while the box holds `shown`, or null to
    /// leave it: a format of the person's own with date codes in it stays.
    fn formatFor(system: calsys.System, shown: []const u8) ?[]const u8 {
        var ours = false;
        for (presets) |p| if (p.format.len > 0 and std.mem.indexOfScalar(u8, p.format, '@') != null) {
            const escaped = escapeBreaks(gpa, p.format) catch continue;
            defer gpa.free(escaped);
            if (std.mem.eql(u8, escaped, shown)) ours = true;
        };
        const has_codes = std.mem.indexOfScalar(u8, shown, '@') != null;
        if (system == .gregorian) return if (ours) presets[0].format else null;
        if (has_codes and !ours) return null;
        return switch (system) {
            .rosquin_weeks, .rosquin_months, .rosquin_quarters => rosquin_format,
            else => calendar_format,
        };
    }

    fn onClockFontReset(_: *gtk.Button, st: *State) callconv(.c) void {
        st.window.panel.removeKey("panel", "clock-font") catch {};
    }

    fn onFormatEdited(entry: *gtk.Editable, st: *State) callconv(.c) void {
        const text = std.mem.span(entry.getText());
        const real = unescapeBreaks(gpa, text) catch return;
        defer gpa.free(real);
        st.window.panel.setString("panel", "clock-format", real) catch {};
    }

    /// A line break as the two characters \\n, for showing in a one-line box.
    fn escapeBreaks(allocator: std.mem.Allocator, text: []const u8) ![:0]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (text) |c| {
            if (c == '\n') try out.appendSlice(allocator, "\\n") else try out.append(allocator, c);
        }
        return out.toOwnedSliceSentinel(allocator, 0);
    }

    fn unescapeBreaks(allocator: std.mem.Allocator, text: []const u8) ![:0]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\' and i + 1 < text.len and text[i + 1] == 'n') {
                try out.append(allocator, '\n');
                i += 1;
            } else try out.append(allocator, text[i]);
        }
        return out.toOwnedSliceSentinel(allocator, 0);
    }

    /// Zone names from the tz database's own index.
    fn loadZones(st: *State) void {
        var contents: [*]u8 = undefined;
        var len: usize = 0;
        if (glib.fileGetContents("/usr/share/zoneinfo/zone1970.tab", &contents, &len, null) == 0) return;
        defer glib.free(contents);
        var list: std.ArrayList([]u8) = .empty;
        var lines = std.mem.splitScalar(u8, contents[0..len], '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var cols = std.mem.splitScalar(u8, line, '\t');
            _ = cols.next();
            _ = cols.next();
            const zone = cols.next() orelse continue;
            list.append(gpa, gpa.dupe(u8, zone) catch continue) catch continue;
        }
        // zone1970.tab has no plain UTC, which is what a fresh install is set to.
        list.append(gpa, gpa.dupe(u8, "UTC") catch return) catch {};
        std.mem.sort([]u8, list.items, {}, struct {
            fn less(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        st.zones = list.toOwnedSlice(gpa) catch &.{};
    }

    fn addZoneIfMissing(st: *State, zone: []const u8) void {
        for (st.zones) |z| if (std.mem.eql(u8, z, zone)) return;
        const copy = gpa.dupe(u8, zone) catch return;
        const grown = gpa.realloc(st.zones, st.zones.len + 1) catch {
            gpa.free(copy);
            return;
        };
        grown[grown.len - 1] = copy;
        std.mem.sort([]u8, grown, {}, struct {
            fn less(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        st.zones = grown;
    }

    fn currentZone() ?[]u8 {
        // /etc/timezone is a Debian habit; elsewhere /etc/localtime is a link into the zone database.
        if (glib.fileReadLink("/etc/localtime", null)) |target| {
            defer glib.free(target);
            const path = std.mem.span(target);
            if (std.mem.indexOf(u8, path, "zoneinfo/")) |at| {
                const zone = path[at + "zoneinfo/".len ..];
                if (zone.len > 0) return gpa.dupe(u8, zone) catch null;
            }
        }
        var contents: [*]u8 = undefined;
        var len: usize = 0;
        if (glib.fileGetContents("/etc/timezone", &contents, &len, null) == 0) return null;
        defer glib.free(contents);
        return gpa.dupe(u8, std.mem.trim(u8, contents[0..len], " \r\n")) catch null;
    }

    fn done(window: *SettingsWindow, outcome: common.elevate.Outcome, message: []const u8) void {
        if (window.closed) return;
        if (outcome == .failed) showError(window.window.as(gtk.Window), common.tr("The change could not be made"), message);
    }

    const ZoneAsk = struct { st: *State, drop: *gtk.DropDown, index: u32 };

    fn onZone(dd: *gtk.DropDown, _: *gobject.ParamSpec, st: *State) callconv(.c) void {
        if (st.zone_reverting) return;
        const i = dd.getSelected();
        if (i >= st.zones.len or i == st.zone_index) return;
        const asked = gpa.create(ZoneAsk) catch return;
        asked.* = .{ .st = st, .drop = dd, .index = i };
        _ = dd.as(gobject.Object).ref();
        // The zone is a positional parameter, never part of the script.
        common.elevate.run(st.window.window.as(gtk.Window), common.tr("Change the time zone."), &.{
            "sh", "-c", "case \"$1\" in ''|*..*|/*) echo \"not a zone name\" >&2; exit 1;; esac; [ -f \"/usr/share/zoneinfo/$1\" ] || { echo \"no such zone: $1\" >&2; exit 1; }; ln -sf \"/usr/share/zoneinfo/$1\" /etc/localtime.dkde-new && mv -f /etc/localtime.dkde-new /etc/localtime && echo \"$1\" > /etc/timezone", "sh", st.zones[i],
        }, "", ZoneAsk, zoneDone, asked);
    }

    fn zoneDone(asked: *ZoneAsk, outcome: common.elevate.Outcome, message: []const u8) void {
        defer {
            asked.drop.as(gobject.Object).unref();
            gpa.destroy(asked);
        }
        done(asked.st.window, outcome, message);
        if (asked.st.dead) return;
        if (outcome == .ok) {
            asked.st.zone_index = asked.index;
        } else {
            // Cancelled or failed: the box shows the zone the system still has.
            asked.st.zone_reverting = true;
            asked.drop.setSelected(asked.st.zone_index);
            asked.st.zone_reverting = false;
        }
    }

    /// The program that keeps the clock right from the network, and the service manager that runs it.
    const TimeService = enum {
        dinit,
        systemd,
        openrc,

        fn exists(path: [*:0]const u8) bool {
            return glib.fileTest(path, .{ .exists = true }) != 0;
        }

        fn find() ?TimeService {
            if (hw.hasProgram("dinitctl") and (exists("/etc/dinit.d/chronyd") or exists("/lib/dinit.d/chronyd") or exists("/usr/lib/dinit.d/chronyd"))) return .dinit;
            if (hw.hasProgram("timedatectl") and exists("/run/systemd/system")) return .systemd;
            if (hw.hasProgram("rc-service") and exists("/etc/init.d/chronyd")) return .openrc;
            return null;
        }

        /// Whether a time service is running now.
        fn running() bool {
            const dir = glib.Dir.open("/proc", 0, null) orelse return false;
            defer dir.close();
            while (@as(?[*:0]const u8, dir.readName())) |entry| {
                const name = std.mem.span(entry);
                if (name.len == 0 or !std.ascii.isDigit(name[0])) continue;
                var path_buf: [300]u8 = undefined;
                const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{s}/comm", .{name}, 0) catch continue;
                var contents: [*]u8 = undefined;
                var len: usize = 0;
                if (glib.fileGetContents(path.ptr, &contents, &len, null) == 0) continue;
                defer glib.free(contents);
                if (isTimeDaemon(contents[0..len])) return true;
            }
            return false;
        }

        fn isTimeDaemon(comm: []const u8) bool {
            const name = std.mem.trimEnd(u8, comm, "\n");
            // The kernel cuts a name to 15 bytes.
            for ([_][]const u8{ "chronyd", "ntpd", "systemd-timesyn" }) |daemon| if (std.mem.eql(u8, name, daemon)) return true;
            return false;
        }

        /// Shell commands that switch it off now and at the next start.
        fn off(self: TimeService) []const u8 {
            return switch (self) {
                // "chrony" is the service that waits for chronyd to synchronize, where a system has it.
                .dinit => "dinitctl --system disable chrony >/dev/null 2>&1; dinitctl --system disable chronyd >/dev/null 2>&1; dinitctl --system stop --force chrony >/dev/null 2>&1; dinitctl --system stop --force chronyd",
                .systemd => "timedatectl set-ntp false",
                .openrc => "rc-update del chronyd default >/dev/null 2>&1; rc-service chronyd stop",
            };
        }

        fn on(self: TimeService) []const u8 {
            return switch (self) {
                .dinit => "dinitctl --system enable chronyd >/dev/null 2>&1; dinitctl --system start chronyd",
                .systemd => "timedatectl set-ntp true",
                .openrc => "rc-update add chronyd default >/dev/null 2>&1; rc-service chronyd start",
            };
        }
    };

    const NetworkTime = struct { window: *SettingsWindow, sw: *gtk.Switch };

    fn onNetworkTime(sw: *gtk.Switch, state: c_int, window: *SettingsWindow) callconv(.c) c_int {
        // Also reached when the switch is put back to what the system says.
        if ((state != 0) == TimeService.running()) return 0;
        const service = TimeService.find() orelse return 0;
        const asked = gpa.create(NetworkTime) catch return 0;
        asked.* = .{ .window = window, .sw = sw };
        _ = sw.as(gobject.Object).ref();
        const script = if (state != 0) service.on() else service.off();
        common.elevate.run(window.window.as(gtk.Window), if (state != 0) common.tr("Set the time from the network.") else common.tr("Stop setting the time from the network."), &.{ "sh", "-c", script }, "", NetworkTime, networkTimeDone, asked);
        return 0;
    }

    fn networkTimeDone(asked: *NetworkTime, outcome: common.elevate.Outcome, message: []const u8) void {
        defer {
            asked.sw.as(gobject.Object).unref();
            gpa.destroy(asked);
        }
        done(asked.window, outcome, message);
        if (asked.window.closed) return;
        if (outcome != .ok) asked.sw.setActive(@intFromBool(TimeService.running()));
    }

    /// After "Set date and time": the script may have stopped the time service, so the switch is read again.
    fn timeSet(st: *State, outcome: common.elevate.Outcome, message: []const u8) void {
        done(st.window, outcome, message);
        if (st.dead) return;
        if (st.net_switch) |sw| sw.setActive(@intFromBool(TimeService.running()));
    }

    fn onSetTime(_: *gtk.Button, st: *State) callconv(.c) void {
        openForm(State, st.window.window.as(gtk.Window), st, common.tr("Set date and time"), common.tr("Set"), &.{
            .{ .label = common.tr("Date and time as YYYY-MM-DD HH:MM or YYYY-MM-DD HH:MM:SS") },
        }, onTimeValue);
    }

    /// "YYYY-MM-DD HH:MM", with ":SS" after it if the seconds are wanted. Only digits and
    /// separators reach `date -s`; the ranges are date's to judge (it refuses 25:61).
    fn validStamp(text: []const u8) bool {
        if (text.len != 16 and text.len != 19) return false;
        for (text, 0..) |c, i| switch (i) {
            4, 7 => if (c != '-') return false,
            10 => if (c != ' ') return false,
            13, 16 => if (c != ':') return false,
            else => if (!std.ascii.isDigit(c)) return false,
        };
        return true;
    }

    fn onTimeValue(st: *State, values: []const []const u8) void {
        if (values.len < 1 or !validStamp(values[0])) {
            showError(st.window.window.as(gtk.Window), common.tr("The time was not changed"), "Use the form 2026-10-31 14:30 or 2026-10-31 14:30:15.");
            return;
        }
        var script_buf: [600]u8 = undefined;
        const set = "date -s \"$1\" && { hwclock -w 2>/dev/null || true; }";
        // A running time service would put its own time back.
        const off = if (TimeService.running()) if (TimeService.find()) |t| t.off() else null else null;
        const script = std.fmt.bufPrint(&script_buf, "{s}{s}{s}", .{ off orelse "", if (off != null) "; " else "", set }) catch set;
        common.elevate.run(st.window.window.as(gtk.Window), common.tr("Set the system clock."), &.{
            "sh", "-c", script, "sh", values[0],
        }, "", State, timeSet, st);
    }
};

test "time daemons are told by their process name" {
    try std.testing.expect(DateTimePage.TimeService.isTimeDaemon("chronyd\n"));
    try std.testing.expect(DateTimePage.TimeService.isTimeDaemon("systemd-timesyn\n"));
    try std.testing.expect(!DateTimePage.TimeService.isTimeDaemon("chronyc\n"));
}

test "date stamp check" {
    try std.testing.expect(DateTimePage.validStamp("2026-10-31 14:30"));
    try std.testing.expect(DateTimePage.validStamp("2026-10-31 14:30:59"));
    try std.testing.expect(!DateTimePage.validStamp("2026-10-31 14:30:5"));
    try std.testing.expect(!DateTimePage.validStamp("2026-10-31 14:30-59"));
    try std.testing.expect(!DateTimePage.validStamp("2026-10-31T14:30"));
    try std.testing.expect(!DateTimePage.validStamp("2026-10-31 14:3x"));
    try std.testing.expect(!DateTimePage.validStamp("now"));
}

// ============================================================================================
// Quick settings (Taskbar page)
// ============================================================================================

pub const QuickRows = struct {
    const names = [_][:0]const u8{ "network", "bluetooth", "airplane", "sound", "brightness", "battery" };
    const labels = [_][:0]const u8{ "Network (Wi-Fi)", "Bluetooth", "Airplane mode", "Sound", "Brightness", "Battery" };

    const State = struct {
        window: *SettingsWindow,
        switches: [names.len]*gtk.Switch = undefined,
        /// Set while the switches are being initialised.
        loading: bool = true,
    };

    /// One switch per quick-settings item, writing `[panel] quick-settings`.
    pub fn add(window: *SettingsWindow, page: *gtk.Box) void {
        const st = gpa.create(State) catch return;
        st.* = .{ .window = window };
        const current = window.panel.getStringList(gpa, "panel", "quick-settings") catch null;
        defer if (current) |list| {
            for (list) |n| gpa.free(n);
            gpa.free(list);
        };
        inline for (names, 0..) |name, i| {
            var on = current == null; // unset means everything
            if (current) |list| for (list) |n| if (std.mem.eql(u8, std.mem.trim(u8, n, " "), name)) {
                on = true;
            };
            const sw = gtk.Switch.new();
            sw.setActive(@intFromBool(on));
            st.switches[i] = sw;
            _ = gtk.Switch.signals.state_set.connect(sw, *State, &onSwitch, st, .{});
            win.SettingsWindow.addRowDesc(page, common.tr(labels[i]), if (i == 0) common.tr("Quick settings icons and the flyout next to the clock") else null, sw.as(gtk.Widget));
        }
        _ = gtk.Widget.signals.destroy.connect(page, *State, &onDestroy, st, .{});
        st.loading = false;
    }

    fn onDestroy(_: *gtk.Box, st: *State) callconv(.c) void {
        gpa.destroy(st);
    }

    fn onSwitch(sw: *gtk.Switch, state: c_int, st: *State) callconv(.c) c_int {
        if (st.loading) return 0;
        var chosen: [names.len][]const u8 = undefined;
        var n: usize = 0;
        for (names, 0..) |name, i| {
            // The switch being changed has not updated its own state yet.
            const on = if (st.switches[i] == sw) state != 0 else st.switches[i].getActive() != 0;
            if (on) {
                chosen[n] = name;
                n += 1;
            }
        }
        st.window.panel.setStringList("panel", "quick-settings", chosen[0..n]) catch {};
        return 0;
    }
};

test "line breaks in the format box" {
    const a = std.testing.allocator;
    const shown = try DateTimePage.escapeBreaks(a, "%-I:%M %p\n%Y");
    defer a.free(shown);
    try std.testing.expectEqualStrings("%-I:%M %p\\n%Y", shown);
    const back = try DateTimePage.unescapeBreaks(a, shown);
    defer a.free(back);
    try std.testing.expectEqualStrings("%-I:%M %p\n%Y", back);
}

// ============================================================================================
// Power & lock
// ============================================================================================

pub const PowerPage = struct {
    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = win.SettingsWindow.newPage(common.tr("Power & lock"));

        const lock_found = common.power.detectLock(common.power.system_probe);
        const sleep_found = common.power.detectSleep(common.power.system_probe);
        var buf: [256]u8 = undefined;
        const lock_text = std.fmt.bufPrintSentinel(&buf, "Detected: {s}. dkde has no lock screen of its own, so it runs one you install (swaylock, gtklock or waylock).", .{lock_found orelse "none found"}, 0) catch "";
        _ = note(page, lock_text);

        win.SettingsWindow.addRowDesc(page, common.tr("Dim the screen after (minutes idle)"), common.tr("Lowers the backlight before the lock and screen-off times; it comes back when you move. Needs brightnessctl (or light). 0 never."), window.spin(&window.panel, "power", "dim-after", 0, 600, 0).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Dimmed brightness (%)"), common.tr("Never brightens a screen that is already dimmer than this."), window.spin(&window.panel, "power", "dim-level", 1, 100, 30).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Lock after (minutes idle)"), common.tr("0 never locks. Needs dkde-idle running (the session starts it)."), window.spin(&window.panel, "power", "lock-after", 0, 600, 0).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Turn the screen off after (minutes)"), common.tr("0 never."), window.spin(&window.panel, "power", "screen-off-after", 0, 600, 0).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Sleep after (minutes)"), common.tr("0 never. The machine must be able to suspend without a password."), window.spin(&window.panel, "power", "sleep-after", 0, 1440, 0).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Use different times on battery"), common.tr("When on, the four times below apply while the computer runs on its battery; the ones above apply on mains power."), window.toggle(&window.panel, "power", "battery-separate", false).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("On battery: dim after (minutes)"), common.tr("0 never."), window.spin(&window.panel, "power", "dim-after-battery", 0, 600, 0).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("On battery: lock after (minutes)"), common.tr("0 never."), window.spin(&window.panel, "power", "lock-after-battery", 0, 600, 0).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("On battery: screen off after (minutes)"), common.tr("0 never."), window.spin(&window.panel, "power", "screen-off-after-battery", 0, 600, 0).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("On battery: sleep after (minutes)"), common.tr("0 never."), window.spin(&window.panel, "power", "sleep-after-battery", 0, 1440, 0).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Lock before sleeping"), common.tr("So the machine wakes locked. It stays awake if the screen cannot be locked."), window.toggle(&window.panel, "power", "lock-before-sleep", true).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Warn when the battery is at (%)"), common.tr("A notification while running on the battery. 0 turns the warnings off. A computer without a battery is never checked."), window.spin(&window.panel, "power", "low-battery", 0, 50, 15).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Critical battery level (%)"), common.tr("A second warning that stays on screen. 30 seconds later, if the charger is still not plugged in, the action below runs."), window.spin(&window.panel, "power", "critical-battery", 0, 30, 5).as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("At the critical level"), common.tr("Power off by default, so the laptop shuts down cleanly before the battery dies. Sleep needs a sleep command (below). Power off needs nothing else."), window.choice(&window.panel, "power", "critical-battery-action", &.{ "sleep", "poweroff", "none" }, "poweroff").as(gtk.Widget));
        win.SettingsWindow.addRowDesc(page, common.tr("Lock command"), common.tr("Leave empty to use the detected one."), window.textEntry(&window.panel, "menu", "lock-command", "").as(gtk.Widget));
        var sleep_buf: [160]u8 = undefined;
        const sleep_desc = std.fmt.bufPrintSentinel(&sleep_buf, "Detected: {s}. Leave empty to use it.", .{sleep_found orelse "none found"}, 0) catch "";
        win.SettingsWindow.addRowDesc(page, common.tr("Sleep command"), sleep_desc, window.textEntry(&window.panel, "menu", "sleep-command", "").as(gtk.Widget));
        powerextra.Panel.add(window, page);
        return page;
    }
};

// ============================================================================================
// Keyboard shortcuts
// ============================================================================================

pub const ShortcutsPage = struct {
    window: *SettingsWindow,
    content: *gtk.Box,
    status: *gtk.Label,
    /// A softer message than `status`: a shortcut was set, with something to know.
    notice: *gtk.Label,
    guard: *hw.Guard(ShortcutsPage) = undefined,
    /// labwc's own shortcuts: from its man page when it can be read, else a built-in list.
    man_text: ?[]u8 = null,
    builtins: []labwc.Shortcut = &.{},

    const labwc = common.labwc;

    /// Rebinds one entry of `dkde_keybinds`; handed to `editLabwcFile`.
    const KeyEdit = struct {
        index: usize,
        key: []const u8,
        pub fn apply(self: @This(), allocator: std.mem.Allocator, content: []const u8) ![]u8 {
            return labwc.setKey(allocator, content, labwc.dkde_keybinds[self.index], self.key);
        }
    };

    /// Writes every dkde shortcut into rc.xml and drops labwc's own `<default />`.
    const TakeOver = struct {
        pub fn apply(_: @This(), allocator: std.mem.Allocator, content: []const u8) ![]u8 {
            return (try labwc.takeOverKeybinds(allocator, content, &labwc.dkde_keybinds)) orelse allocator.dupe(u8, content);
        }
    };

    fn onTakeOver(self: *ShortcutsPage, _: []const u8, _: []const u8) void {
        self.window.editLabwcFile("rc.xml", TakeOver, .{});
        self.notice.setText(common.tr("labwc's own shortcuts are now written into your list above, so they can be changed here."));
        self.rebuild();
    }

    pub fn build(window: *SettingsWindow) *gtk.Box {
        const page = win.SettingsWindow.newPage(common.tr("Keyboard shortcuts"));
        const self = gpa.create(ShortcutsPage) catch @panic("OOM");
        self.* = .{ .window = window, .content = gtk.Box.new(.vertical, 8), .status = gtk.Label.new(""), .notice = gtk.Label.new("") };
        self.guard = hw.Guard(ShortcutsPage).create(self);
        _ = note(page, if (window.ownSession())
            common.tr("Choose Change, then press the new shortcut. Changes are saved to compositor.toml and apply at once. A shortcut already used by another entry is refused.")
        else
            common.tr("Choose Change, then press the new shortcut. Changes apply at once. A shortcut already used by another entry is refused."));
        self.notice.setXalign(0);
        self.notice.setWrap(1);
        self.notice.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.notice.as(gtk.Widget));
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("error");
        page.append(self.status.as(gtk.Widget));
        page.append(self.content.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(page, *ShortcutsPage, &onDestroy, self, .{});
        if (!window.ownSession()) self.loadBuiltins();
        // Dev aid: "<entry number>:<key>" rebinds an entry as the page opens, for tests.
        if (glib.getenv("DKDE_DEBUG_SHORTCUT")) |spec| {
            const text = std.mem.span(spec);
            if (std.mem.indexOfScalar(u8, text, ':')) |colon| {
                if (std.fmt.parseInt(usize, text[0..colon], 10)) |index| {
                    if (index < labwc.dkde_keybinds.len) self.apply(index, text[colon + 1 ..]);
                } else |_| {}
            }
        }
        self.rebuild();
        return page;
    }

    fn onDestroy(_: *gtk.Box, self: *ShortcutsPage) callconv(.c) void {
        self.guard.kill();
        gpa.free(self.builtins);
        if (self.man_text) |m| gpa.free(m);
        gpa.destroy(self);
    }

    // ---- labwc's own shortcuts ----------------------------------------------------------------

    /// Reads labwc-config(5) for the default keybinds it documents.
    fn loadBuiltins(self: *ShortcutsPage) void {
        self.builtins = gpa.dupe(labwc.Shortcut, &labwc.builtin_fallback) catch &.{};
        if (glib.fileTest("/usr/share/man/man5/labwc-config.5.gz", .{ .exists = true }) != 0) {
            hw.run(ShortcutsPage, self.guard, &.{ "zcat", "/usr/share/man/man5/labwc-config.5.gz" }, onManPage);
        } else if (glib.fileTest("/usr/share/man/man5/labwc-config.5", .{ .exists = true }) != 0) {
            hw.run(ShortcutsPage, self.guard, &.{ "cat", "/usr/share/man/man5/labwc-config.5" }, onManPage);
        }
    }

    fn onManPage(self: *ShortcutsPage, ok: bool, out: []const u8) void {
        if (!ok) return;
        const stripped = labwc.stripTroff(gpa, out) catch return;
        const parsed = labwc.parseManDefaults(gpa, stripped) catch {
            gpa.free(stripped);
            return;
        };
        if (parsed.len == 0) {
            // Not the format expected: keep the built-in list.
            gpa.free(parsed);
            gpa.free(stripped);
            return;
        }
        gpa.free(self.builtins);
        if (self.man_text) |m| gpa.free(m);
        self.man_text = stripped;
        self.builtins = parsed;
        self.rebuild();
    }

    fn section(self: *ShortcutsPage, text: [:0]const u8) void {
        const l = gtk.Label.new(text);
        l.setXalign(0);
        l.as(gtk.Widget).addCssClass("heading");
        l.as(gtk.Widget).setMarginTop(12);
        self.content.append(l.as(gtk.Widget));
    }

    fn readOnlyRow(self: *ShortcutsPage, key: []const u8, what: []const u8, note_text: []const u8) void {
        var key_buf: [96]u8 = undefined;
        var key_z: [128]u8 = undefined;
        var what_z: [256]u8 = undefined;
        const cap = gtk.Label.new(std.fmt.bufPrintSentinel(&key_z, "{s}", .{labwc.describeKey(&key_buf, key)}, 0) catch "");
        cap.as(gtk.Widget).addCssClass("dkde-keycap");
        const text = std.fmt.bufPrintSentinel(&what_z, "{s}{s}", .{ what, note_text }, 0) catch return;
        win.SettingsWindow.addRow(self.content, text, cap.as(gtk.Widget));
    }

    /// DKDE's own compositor and window manager: the list comes from compositor.toml `[keys]` over the built-in set.
    fn rebuildOwn(self: *ShortcutsPage) void {
        const text = self.window.readCompositorToml() catch return;
        defer self.window.allocator.free(text);
        const cfg = shortcut_toml.parseUserKeys(self.window.allocator, text) catch return;
        defer shortcut_toml.shared_.config.free(self.window.allocator, cfg);
        for (labwc.dkde_keybinds, 0..) |kb, i| {
            var act_buf: [96]u8 = undefined;
            const act = shortcut_toml.ourAction(kb, &act_buf) orelse continue;
            var key_buf: [96]u8 = undefined;
            const bound = shortcut_toml.keyFor(cfg.keys, act, kb.key);
            const shown = if (bound) |k| labwc.describeKey(&key_buf, k) else "Not set";
            var z: [128]u8 = undefined;
            const cap = gtk.Label.new(std.fmt.bufPrintSentinel(&z, "{s}", .{shown}, 0) catch "");
            cap.as(gtk.Widget).addCssClass("dkde-keycap");
            if (bound == null) cap.as(gtk.Widget).addCssClass("dim-label");

            var idx_buf: [8]u8 = undefined;
            const idx = std.fmt.bufPrint(&idx_buf, "{d}", .{i}) catch continue;
            const change = button(ShortcutsPage, self, common.tr("Change\u{2026}"), onChange, idx, "");
            const reset = button(ShortcutsPage, self, common.tr("Reset"), onReset, idx, "");
            reset.as(gtk.Widget).setSensitive(@intFromBool(!(bound != null and shortcut_toml.sameKey(bound.?, kb.key))));

            const controls = gtk.Box.new(.horizontal, 8);
            controls.append(cap.as(gtk.Widget));
            controls.append(change.as(gtk.Widget));
            controls.append(reset.as(gtk.Widget));
            var name_z: [96]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&name_z, "{s}", .{kb.name}, 0) catch continue;
            win.SettingsWindow.addRow(self.content, name, controls.as(gtk.Widget));
        }
        // Entries in compositor.toml that none of the rows above stand for.
        var heading = false;
        for (cfg.keys) |e| {
            if (std.mem.eql(u8, e.action, "none")) continue;
            var known = false;
            for (labwc.dkde_keybinds) |kb| {
                var ab: [96]u8 = undefined;
                if (shortcut_toml.ourAction(kb, &ab)) |a| if (std.mem.eql(u8, a, e.action)) {
                    known = true;
                };
            }
            if (known) continue;
            if (!heading) {
                self.section(common.tr("Your other shortcuts (from compositor.toml)"));
                heading = true;
            }
            self.readOnlyRow(e.key, e.action, "");
        }
    }

    fn applyOwn(self: *ShortcutsPage, index: usize, key: []const u8) void {
        const kb = labwc.dkde_keybinds[index];
        var act_buf: [96]u8 = undefined;
        const act = shortcut_toml.ourAction(kb, &act_buf) orelse return;
        const a = self.window.allocator;
        const text = self.window.readCompositorToml() catch return;
        defer a.free(text);
        const cfg = shortcut_toml.parseUserKeys(a, text) catch return;
        defer shortcut_toml.shared_.config.free(a, cfg);
        if (shortcut_toml.ownerOf(cfg.keys, key)) |owner| {
            if (!std.mem.eql(u8, owner, act)) {
                var buf: [64]u8 = undefined;
                var z: [160]u8 = undefined;
                self.status.setText(std.fmt.bufPrintSentinel(&z, "{s} is already used by another shortcut.", .{labwc.describeKey(&buf, key)}, 0) catch "That shortcut is already used.");
                return;
            }
        }
        const after = shortcut_toml.rebind(a, text, cfg.keys, act, kb.key, key) catch |err| {
            self.status.setText(common.tr("Cannot edit compositor.toml"));
            std.log.warn("shortcut edit failed: {s}", .{@errorName(err)});
            return;
        };
        defer a.free(after);
        _ = self.window.writeCompositorToml(after);
        self.notice.setText("");
        self.rebuild();
    }

    fn rebuild(self: *ShortcutsPage) void {
        clear(self.content);
        if (self.window.ownSession()) return self.rebuildOwn();
        const xml = self.window.readLabwcFile("rc.xml") catch return;
        defer self.window.allocator.free(xml);
        for (labwc.dkde_keybinds, 0..) |kb, i| {
            var key_buf: [96]u8 = undefined;
            const bound = labwc.currentKey(xml, kb);
            const shown = if (bound) |k| labwc.describeKey(&key_buf, k) else "Not set";
            var z: [128]u8 = undefined;
            const cap = gtk.Label.new(std.fmt.bufPrintSentinel(&z, "{s}", .{shown}, 0) catch "");
            cap.as(gtk.Widget).addCssClass("dkde-keycap");
            if (bound == null) cap.as(gtk.Widget).addCssClass("dim-label");

            var idx_buf: [8]u8 = undefined;
            const idx = std.fmt.bufPrint(&idx_buf, "{d}", .{i}) catch continue;
            const change = button(ShortcutsPage, self, common.tr("Change\u{2026}"), onChange, idx, "");
            const reset = button(ShortcutsPage, self, common.tr("Reset"), onReset, idx, "");
            const is_default = bound != null and std.mem.eql(u8, bound.?, kb.key);
            reset.as(gtk.Widget).setSensitive(@intFromBool(!is_default));

            const controls = gtk.Box.new(.horizontal, 8);
            controls.append(cap.as(gtk.Widget));
            controls.append(change.as(gtk.Widget));
            controls.append(reset.as(gtk.Widget));
            var name_z: [96]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&name_z, "{s}", .{kb.name}, 0) catch continue;
            win.SettingsWindow.addRow(self.content, name, controls.as(gtk.Widget));
        }

        // While `<default />` is still in rc.xml, labwc adds its own shortcuts on
        // top of this list. Offer to write them into the list instead.
        if (labwc.hasKeyboardDefault(xml)) {
            self.section(common.tr("labwc's own shortcuts are still active"));
            _ = note(self.content, common.tr("labwc adds its built-in shortcuts on top of the list above, and those cannot be changed here. Take them over to manage every shortcut in one place."));
            const take = button(ShortcutsPage, self, common.tr("Use dkde's shortcuts only"), onTakeOver, "", "");
            take.as(gtk.Widget).addCssClass("suggested-action");
            take.as(gtk.Widget).setHalign(.start);
            self.content.append(take.as(gtk.Widget));
            for (self.builtins) |b| self.readOnlyRow(b.key, b.what, "");
        }

        // Shortcuts in rc.xml that dkde did not put there.
        const mine = labwc.listKeybinds(gpa, xml) catch return;
        defer gpa.free(mine);
        var shown_heading = false;
        for (mine) |m| {
            if (isDkdeEntry(m.what)) continue;
            if (!shown_heading) {
                self.section(common.tr("Your other shortcuts (from rc.xml)"));
                shown_heading = true;
            }
            self.readOnlyRow(m.key, m.what, "");
        }
    }

    /// Entries dkde manages show up above, not here.
    fn isDkdeEntry(what: []const u8) bool {
        for (labwc.dkde_keybinds) |k| {
            if (k.command.len > 0 and std.mem.eql(u8, what, k.command)) return true;
            if (k.action.len > 0 and std.mem.eql(u8, what, k.action)) return true;
        }
        return false;
    }

    fn apply(self: *ShortcutsPage, index: usize, key: []const u8) void {
        self.status.setText("");
        if (self.window.ownSession()) return self.applyOwn(index, key);
        const kb = labwc.dkde_keybinds[index];
        const xml = self.window.readLabwcFile("rc.xml") catch return;
        defer self.window.allocator.free(xml);
        if (labwc.keyTakenByOther(xml, key, kb)) {
            var buf: [64]u8 = undefined;
            var z: [160]u8 = undefined;
            self.status.setText(std.fmt.bufPrintSentinel(&z, "{s} is already used by another shortcut.", .{labwc.describeKey(&buf, key)}, 0) catch "That shortcut is already used.");
            return;
        }
        self.window.editLabwcFile("rc.xml", KeyEdit, .{ .index = index, .key = key });
        self.rebuild();
        // While labwc's defaults are active, replacing one of them is worth saying.
        const after = self.window.readLabwcFile("rc.xml") catch return;
        defer self.window.allocator.free(after);
        const still_default = labwc.hasKeyboardDefault(after);
        if (still_default) if (labwc.builtinFor(self.builtins, key)) |what| {
            var buf: [64]u8 = undefined;
            var z: [256]u8 = undefined;
            self.notice.setText(std.fmt.bufPrintSentinel(&z, "{s} now runs \"{s}\" and replaces labwc's own shortcut ({s}).", .{ labwc.describeKey(&buf, key), kb.name, what }, 0) catch "");
            return;
        };
        self.notice.setText("");
    }

    fn onReset(self: *ShortcutsPage, idx: []const u8, _: []const u8) void {
        const index = std.fmt.parseInt(usize, idx, 10) catch return;
        if (index >= labwc.dkde_keybinds.len) return;
        self.apply(index, labwc.dkde_keybinds[index].key);
    }

    // ---- capturing a new shortcut ------------------------------------------------------------

    const Capture = struct {
        page: *ShortcutsPage,
        dialog: *gtk.Window,
        index: usize,
        /// Super went down and nothing else has been pressed since.
        super_pending: bool = false,
    };

    fn onChange(self: *ShortcutsPage, idx: []const u8, _: []const u8) void {
        const index = std.fmt.parseInt(usize, idx, 10) catch return;
        if (index >= labwc.dkde_keybinds.len) return;
        const dialog = gtk.Window.new();
        dialog.setTitle(common.tr("New shortcut"));
        dialog.setTransientFor(self.window.window.as(gtk.Window));
        dialog.setModal(1);
        common.dialogs.closeOnEscape(dialog);
        dialog.setDefaultSize(380, 150);
        dialog.as(gtk.Widget).addCssClass("dkde");
        const box = gtk.Box.new(.vertical, 10);
        common.widgets.margins(box.as(gtk.Widget), 20);
        dialog.setChild(box.as(gtk.Widget));
        var z: [128]u8 = undefined;
        const heading = gtk.Label.new(std.fmt.bufPrintSentinel(&z, "Press the new shortcut for \"{s}\"", .{labwc.dkde_keybinds[index].name}, 0) catch "");
        heading.as(gtk.Widget).addCssClass("heading");
        heading.setWrap(1);
        box.append(heading.as(gtk.Widget));
        const hint = gtk.Label.new(if (index == 0) common.tr("Hold the modifiers and press a key. Press Super alone to use the Super key by itself. Esc cancels.") else common.tr("Hold the modifiers and press a key, for example Ctrl+Alt+T. Esc cancels."));
        hint.setWrap(1);
        hint.as(gtk.Widget).addCssClass("dim-label");
        box.append(hint.as(gtk.Widget));

        const cap = gpa.create(Capture) catch return;
        cap.* = .{ .page = self, .dialog = dialog, .index = index };
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Capture, &onCapturePressed, cap, .{});
        _ = gtk.EventControllerKey.signals.key_released.connect(keys, *Capture, &onCaptureReleased, cap, .{});
        dialog.as(gtk.Widget).addController(keys.as(gtk.EventController));
        _ = gtk.Widget.signals.destroy.connect(dialog, *Capture, &onCaptureDestroy, cap, .{});
        dialog.present();
    }

    fn onCaptureDestroy(_: *gtk.Window, cap: *Capture) callconv(.c) void {
        gpa.destroy(cap);
    }

    fn keyName(keyval: c_uint) ?[]const u8 {
        const name = gdk.keyvalName(gdk.keyvalToLower(keyval)) orelse return null;
        return std.mem.span(name);
    }

    fn onCapturePressed(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, cap: *Capture) callconv(.c) c_int {
        const name = keyName(keyval) orelse return 1;
        const mods: labwc.Mods = .{ .ctrl = state.control_mask, .alt = state.alt_mask, .shift = state.shift_mask, .super = state.super_mask };
        if (std.mem.eql(u8, name, "Escape") and !mods.ctrl and !mods.alt and !mods.super) {
            cap.dialog.destroy();
            return 1;
        }
        if (std.mem.startsWith(u8, name, "Super_")) {
            cap.super_pending = true;
            return 1;
        }
        cap.super_pending = false;
        var buf: [96]u8 = undefined;
        const key = labwc.composeKey(&buf, mods, name) orelse return 1;
        // The dialog goes first: applying rebuilds the list behind it.
        const page = cap.page;
        const index = cap.index;
        cap.dialog.destroy();
        page.apply(index, key);
        return 1;
    }

    fn onCaptureReleased(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, cap: *Capture) callconv(.c) void {
        const name = keyName(keyval) orelse return;
        if (!std.mem.startsWith(u8, name, "Super_") or !cap.super_pending) return;
        cap.super_pending = false;
        // Only the Start menu can sit on the bare Super key.
        if (cap.index != 0) return;
        const page = cap.page;
        cap.dialog.destroy();
        page.apply(0, "Super_L");
    }
};
