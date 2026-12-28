// SPDX-License-Identifier: GPL-2.0-or-later
//! Open with: the applications that can open a file.

const wnd = @import("window.zig");
const FilesWindow = wnd.FilesWindow;
const common = wnd.common;
const gio = wnd.gio;
const glib = wnd.glib;
const gobject = wnd.gobject;
const gtk = wnd.gtk;
const std = wnd.std;
const freeFiles = FilesWindow.freeFiles;

// ---- open with -------------------------------------------------------

pub const OpenWithDlg = struct {
    window: *FilesWindow,
    dialog: *gtk.Window,
    list: *gtk.ListBox,
    always: *gtk.CheckButton,
    content_type: [:0]u8,
    files: std.ArrayList(*gio.File) = .empty,
    apps: std.ArrayList(*gio.AppInfo) = .empty,

    pub fn chosen(self: *OpenWithDlg, index: c_int) void {
        if (index < 0 or index >= self.apps.items.len) return;
        const app = self.apps.items[@intCast(index)];
        if (self.always.getActive() != 0) {
            var err: ?*glib.Error = null;
            _ = app.setAsDefaultForType(self.content_type, &err);
            if (err) |e| e.free();
        }
        self.window.launchWith(app, self.files.items);
        self.dialog.destroy();
    }

    pub fn fill(self: *OpenWithDlg, show_all: bool) void {
        const a = self.window.allocator;
        self.list.removeAll();
        for (self.apps.items) |app| app.as(gobject.Object).unref();
        self.apps.clearRetainingCapacity();
        var apps: *glib.List = if (show_all) gio.AppInfo.getAll() else gio.AppInfo.getAllForType(self.content_type);
        defer apps.freeFull(@ptrCast(&gobject.Object.unref));
        var node: ?*glib.List = apps;
        while (node) |n| : (node = n.f_next) {
            const app: *gio.AppInfo = @ptrCast(@alignCast(n.f_data orelse continue));
            if (app.shouldShow() == 0) continue;
            self.apps.append(a, @ptrCast(app.as(gobject.Object).ref())) catch return;
            const row = gtk.Box.new(.horizontal, 10);
            row.as(gtk.Widget).setMarginTop(4);
            row.as(gtk.Widget).setMarginBottom(4);
            row.as(gtk.Widget).setMarginStart(6);
            const image = gtk.Image.new();
            image.setPixelSize(24);
            if (app.getIcon()) |icon| image.setFromGicon(icon) else image.setFromIconName("application-x-executable");
            row.append(image.as(gtk.Widget));
            const label = gtk.Label.new(app.getDisplayName());
            label.setXalign(0);
            row.append(label.as(gtk.Widget));
            self.list.append(row.as(gtk.Widget));
        }
    }
};

/// Asks which program should open the selected files.
pub fn openWithDialog(self: *FilesWindow) void {
    var selected = self.selectedFiles() catch return;
    defer freeFiles(self.allocator, &selected);
    if (selected.items.len == 0) return;
    // From the list: asking a server here would freeze the window.
    const info = self.infoInList(selected.items[0]) orelse return;
    defer info.as(gobject.Object).unref();
    const content_type = info.getContentType() orelse "application/octet-stream";

    const dlg = self.allocator.create(OpenWithDlg) catch return;
    const window = gtk.Window.new();
    window.setTitle(common.tr("Open With"));
    window.setTransientFor(self.window.as(gtk.Window));
    window.setModal(1);
    common.dialogs.closeOnEscape(window);
    window.setDefaultSize(380, 460);
    window.as(gtk.Widget).addCssClass("dkde");
    const box = gtk.Box.new(.vertical, 8);
    common.widgets.margins(box.as(gtk.Widget), 12);
    window.setChild(box.as(gtk.Widget));

    const heading = gtk.Label.new(common.tr("Choose a program to open the selected files:"));
    heading.setXalign(0);
    heading.setWrap(1);
    box.append(heading.as(gtk.Widget));
    const list = gtk.ListBox.new();
    list.setActivateOnSingleClick(0);
    const scroller = gtk.ScrolledWindow.new();
    scroller.setChild(list.as(gtk.Widget));
    scroller.as(gtk.Widget).setVexpand(1);
    box.append(scroller.as(gtk.Widget));
    const all = gtk.CheckButton.newWithLabel(common.tr("Show all applications"));
    box.append(all.as(gtk.Widget));
    const always = gtk.CheckButton.newWithLabel(common.tr("Always use this application for this type of file"));
    box.append(always.as(gtk.Widget));
    const buttons = gtk.Box.new(.horizontal, 8);
    buttons.as(gtk.Widget).setHalign(.end);
    const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
    const open = gtk.Button.newWithLabel(common.tr("Open"));
    open.as(gtk.Widget).addCssClass("suggested-action");
    buttons.append(cancel.as(gtk.Widget));
    buttons.append(open.as(gtk.Widget));
    box.append(buttons.as(gtk.Widget));

    dlg.* = .{ .window = self, .dialog = window, .list = list, .always = always, .content_type = self.allocator.dupeSentinel(u8, std.mem.span(content_type), 0) catch return };
    for (selected.items) |f| dlg.files.append(self.allocator, @ptrCast(f.as(gobject.Object).ref())) catch {};
    dlg.fill(false);
    // A type nobody claims: show everything.
    if (dlg.apps.items.len == 0) {
        all.setActive(1);
        dlg.fill(true);
    }
    _ = gtk.CheckButton.signals.toggled.connect(all, *OpenWithDlg, &onOpenWithAll, dlg, .{});
    _ = gtk.ListBox.signals.row_activated.connect(list, *OpenWithDlg, &onOpenWithActivated, dlg, .{});
    _ = gtk.Button.signals.clicked.connect(open, *OpenWithDlg, &onOpenWithOk, dlg, .{});
    _ = gtk.Button.signals.clicked.connect(cancel, *OpenWithDlg, &onOpenWithCancel, dlg, .{});
    _ = gtk.Widget.signals.destroy.connect(window, *OpenWithDlg, &onOpenWithDestroy, dlg, .{});
    window.present();
}

pub fn onOpenWithAll(button: *gtk.CheckButton, dlg: *OpenWithDlg) callconv(.c) void {
    dlg.fill(button.getActive() != 0);
}

pub fn onOpenWithCancel(_: *gtk.Button, dlg: *OpenWithDlg) callconv(.c) void {
    dlg.dialog.destroy();
}

pub fn onOpenWithOk(_: *gtk.Button, dlg: *OpenWithDlg) callconv(.c) void {
    const row = dlg.list.getSelectedRow() orelse return;
    dlg.chosen(row.getIndex());
}

pub fn onOpenWithActivated(_: *gtk.ListBox, row: *gtk.ListBoxRow, dlg: *OpenWithDlg) callconv(.c) void {
    dlg.chosen(row.getIndex());
}

pub fn onOpenWithDestroy(_: *gtk.Window, dlg: *OpenWithDlg) callconv(.c) void {
    const a = dlg.window.allocator;
    for (dlg.apps.items) |app| app.as(gobject.Object).unref();
    dlg.apps.deinit(a);
    for (dlg.files.items) |f| f.as(gobject.Object).unref();
    dlg.files.deinit(a);
    a.free(dlg.content_type);
    a.destroy(dlg);
}

/// Launches `app` with all of `files`.
pub fn launchWith(self: *FilesWindow, app: *gio.AppInfo, files: []const *gio.File) void {
    if (files.len == 0) return;
    const nodes = self.allocator.alloc(glib.List, files.len) catch return;
    defer self.allocator.free(nodes);
    for (files, 0..) |f, i| nodes[i] = .{ .f_data = f, .f_next = if (i + 1 < files.len) &nodes[i + 1] else null, .f_prev = if (i > 0) &nodes[i - 1] else null };
    var err: ?*glib.Error = null;
    const hush = common.appinfo.Hush.begin();
    const started = app.launch(&nodes[0], null, &err);
    hush.end();
    if (started == 0) {
        const message = if (err) |e| e.f_message orelse "unknown error" else "unknown error";
        common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot start the program"), std.mem.span(message));
    }
    if (err) |e| e.free();
}
