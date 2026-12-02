// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-store, shown as "Software": find, install and remove apps. apk is the default source and
//! Flatpak the second (docs/appstore.md). This is the skeleton: the window, the categories, search and
//! the details are real; the list comes from `backend.sample` until the apk and Flatpak backends exist,
//! so Install and Remove only say so.

const std = @import("std");
const cli = @import("cli");
const common = @import("common");
const gtk = @import("gtk4");

const backend = @import("backend.zig");

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

const Store = struct {
    allocator: std.mem.Allocator,
    window: *gtk.ApplicationWindow,
    apps: []const backend.App,
    sidebar: *gtk.ListBox,
    search: *gtk.SearchEntry,
    list: *gtk.ListBox,
    detail: *gtk.Box,
    status: *gtk.Label,
    filter: backend.Filter = .{},
    /// Indices into `apps` for the rows of `list`.
    shown: []usize = &.{},
    /// The sidebar's rows, in order, as views.
    views: [views_len]backend.View = undefined,

    const views_len = @typeInfo(backend.Category).@"enum".field_names.len + 2;

    pub fn create(allocator: std.mem.Allocator, app: *gtk.Application) !*Store {
        const self = try allocator.create(Store);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .window = gtk.ApplicationWindow.new(app),
            .apps = &backend.sample,
            .sidebar = gtk.ListBox.new(),
            .search = gtk.SearchEntry.new(),
            .list = gtk.ListBox.new(),
            .detail = gtk.Box.new(.vertical, 8),
            .status = gtk.Label.new(""),
        };
        const window = self.window.as(gtk.Window);
        window.setTitle(common.tr("Software"));
        window.setDefaultSize(1000, 640);
        _ = gtk.Widget.signals.destroy.connect(self.window, *Store, &onDestroy, self, .{});

        // Sidebar: the categories, then Installed and Updates.
        var n: usize = 0;
        for (std.enums.values(backend.Category)) |c| {
            self.addView(&n, .{ .category = c }, c.label(), null);
        }
        self.addView(&n, .installed, "Installed", backend.count(self.apps, .installed));
        self.addView(&n, .updates, "Updates", backend.count(self.apps, .updates));
        self.sidebar.as(gtk.Widget).addCssClass("navigation-sidebar");
        _ = gtk.ListBox.signals.row_selected.connect(self.sidebar, *Store, &onView, self, .{});
        const side_scroll = gtk.ScrolledWindow.new();
        side_scroll.setChild(self.sidebar.as(gtk.Widget));
        side_scroll.setPolicy(.never, .automatic);
        side_scroll.as(gtk.Widget).setSizeRequest(190, -1);

        // The middle: search above the list.
        self.search.as(gtk.Widget).setMarginTop(8);
        self.search.as(gtk.Widget).setMarginBottom(8);
        self.search.as(gtk.Widget).setMarginStart(8);
        self.search.as(gtk.Widget).setMarginEnd(8);
        _ = gtk.SearchEntry.signals.search_changed.connect(self.search, *Store, &onSearch, self, .{});
        const list_scroll = gtk.ScrolledWindow.new();
        list_scroll.setChild(self.list.as(gtk.Widget));
        list_scroll.as(gtk.Widget).setVexpand(1);
        _ = gtk.ListBox.signals.row_selected.connect(self.list, *Store, &onApp, self, .{});
        self.status.as(gtk.Widget).addCssClass("dim-label");
        const middle = gtk.Box.new(.vertical, 0);
        middle.append(self.search.as(gtk.Widget));
        middle.append(list_scroll.as(gtk.Widget));
        middle.append(self.status.as(gtk.Widget));
        middle.as(gtk.Widget).setSizeRequest(320, -1);

        // The right: the chosen app.
        self.detail.as(gtk.Widget).setMarginTop(20);
        self.detail.as(gtk.Widget).setMarginBottom(20);
        self.detail.as(gtk.Widget).setMarginStart(24);
        self.detail.as(gtk.Widget).setMarginEnd(24);
        self.detail.as(gtk.Widget).setHexpand(1);

        const inner = gtk.Paned.new(.horizontal);
        inner.setStartChild(middle.as(gtk.Widget));
        inner.setEndChild(self.detail.as(gtk.Widget));
        inner.setResizeStartChild(0);
        const outer = gtk.Paned.new(.horizontal);
        outer.setStartChild(side_scroll.as(gtk.Widget));
        outer.setEndChild(inner.as(gtk.Widget));
        outer.setResizeStartChild(0);
        window.setChild(outer.as(gtk.Widget));

        self.sidebar.selectRow(self.sidebar.getRowAtIndex(0));
        self.showNothing();
        return self;
    }

    pub fn present(self: *Store) void {
        self.window.as(gtk.Window).present();
    }

    fn onDestroy(_: *gtk.ApplicationWindow, self: *Store) callconv(.c) void {
        self.allocator.free(self.shown);
        self.allocator.destroy(self);
    }

    fn addView(self: *Store, n: *usize, view: backend.View, text: []const u8, number: ?usize) void {
        var buf: [96]u8 = undefined;
        const text_line = if (number) |k|
            std.fmt.bufPrintSentinel(&buf, "{s}  ({d})", .{ text, k }, 0) catch return
        else
            std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch return;
        const label = gtk.Label.new(text_line);
        label.setXalign(0);
        label.as(gtk.Widget).setMarginTop(6);
        label.as(gtk.Widget).setMarginBottom(6);
        label.as(gtk.Widget).setMarginStart(8);
        self.sidebar.append(label.as(gtk.Widget));
        self.views[n.*] = view;
        n.* += 1;
    }

    fn onView(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *Store) callconv(.c) void {
        const r = row orelse return;
        const i: usize = @intCast(r.getIndex());
        if (i >= views_len) return;
        self.filter.view = self.views[i];
        self.refill();
    }

    fn onSearch(entry: *gtk.SearchEntry, self: *Store) callconv(.c) void {
        self.filter.query = std.mem.trim(u8, std.mem.span(entry.as(gtk.Editable).getText()), " ");
        self.refill();
    }

    fn refill(self: *Store) void {
        while (self.list.as(gtk.Widget).getFirstChild()) |child| self.list.remove(child);
        self.allocator.free(self.shown);
        self.shown = backend.select(self.allocator, self.apps, self.filter) catch &.{};
        for (self.shown) |i| {
            const a = self.apps[i];
            const row = gtk.Box.new(.vertical, 2);
            row.as(gtk.Widget).setMarginTop(6);
            row.as(gtk.Widget).setMarginBottom(6);
            row.as(gtk.Widget).setMarginStart(10);
            var nb: [160]u8 = undefined;
            const title = std.fmt.bufPrintSentinel(&nb, "{s}{s}", .{ a.name, if (a.installed) "   (installed)" else "" }, 0) catch continue;
            const name = gtk.Label.new(title);
            name.setXalign(0);
            name.as(gtk.Widget).addCssClass("heading");
            var sb: [200]u8 = undefined;
            const sub = std.fmt.bufPrintSentinel(&sb, "{s}  ·  {s}", .{ a.summary, a.source.label() }, 0) catch continue;
            const summary = gtk.Label.new(sub);
            summary.setXalign(0);
            summary.setEllipsize(.end);
            summary.as(gtk.Widget).addCssClass("dim-label");
            row.append(name.as(gtk.Widget));
            row.append(summary.as(gtk.Widget));
            self.list.append(row.as(gtk.Widget));
        }
        var buf: [96]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "{d} apps", .{self.shown.len}, 0) catch "";
        self.status.setText(text);
        self.showNothing();
    }

    fn onApp(_: *gtk.ListBox, row: ?*gtk.ListBoxRow, self: *Store) callconv(.c) void {
        const r = row orelse return self.showNothing();
        const i: usize = @intCast(r.getIndex());
        if (i >= self.shown.len) return;
        self.showApp(self.shown[i]);
    }

    fn clearDetail(self: *Store) void {
        while (self.detail.as(gtk.Widget).getFirstChild()) |child| self.detail.remove(child);
    }

    fn showNothing(self: *Store) void {
        self.clearDetail();
        const hint = gtk.Label.new(common.tr("Choose an app to see its details."));
        hint.as(gtk.Widget).addCssClass("dim-label");
        hint.as(gtk.Widget).setVexpand(1);
        self.detail.append(hint.as(gtk.Widget));
    }

    fn addLine(self: *Store, text: [:0]const u8, class: ?[:0]const u8) *gtk.Label {
        const label = gtk.Label.new(text);
        label.setXalign(0);
        label.setWrap(1);
        label.setSelectable(1);
        if (class) |c| label.as(gtk.Widget).addCssClass(c);
        self.detail.append(label.as(gtk.Widget));
        return label;
    }

    fn showApp(self: *Store, index: usize) void {
        self.clearDetail();
        const a = self.apps[index];
        var buf: [512]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&buf, "{s}", .{a.name}, 0) catch return;
        _ = self.addLine(title, "title-1");
        const summary = std.fmt.bufPrintSentinel(&buf, "{s}", .{a.summary}, 0) catch return;
        _ = self.addLine(summary, null);
        const src = std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ common.tr("Source"), a.source.label() }, 0) catch return;
        _ = self.addLine(src, "dim-label");
        if (a.version.len > 0) {
            const v = std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ common.tr("Version"), a.version }, 0) catch return;
            _ = self.addLine(v, "dim-label");
        }
        if (a.license.len > 0) {
            const l = std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ common.tr("License"), a.license }, 0) catch return;
            _ = self.addLine(l, "dim-label");
        }
        if (a.size_kb > 0) {
            const s = std.fmt.bufPrintSentinel(&buf, "{s}: {d} MB", .{ common.tr("Size"), a.size_kb / 1000 }, 0) catch return;
            _ = self.addLine(s, "dim-label");
        }
        if (backend.alsoOn(self.apps, index)) |other| {
            const o = std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ common.tr("Also available from"), self.apps[other].source.label() }, 0) catch return;
            _ = self.addLine(o, "dim-label");
        }
        const button = gtk.Button.newWithLabel(if (a.installed) common.tr("Remove") else common.tr("Install"));
        button.as(gtk.Widget).setHalign(.start);
        button.as(gtk.Widget).setMarginTop(12);
        _ = gtk.Button.signals.clicked.connect(button, *Store, &onAction, self, .{});
        self.detail.append(button.as(gtk.Widget));
    }

    fn onAction(_: *gtk.Button, self: *Store) callconv(.c) void {
        // Until the backends exist there is nothing to run; say so instead of seeming to work.
        self.status.setText(common.tr("Installing and removing arrives with the apk and Flatpak backends."));
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{ .name = "dkde-store", .summary = "Software: find, install and remove apps" });
    try common.runapp.run("org.dkde.store", Store, init);
}

test {
    _ = @import("backend.zig");
}
