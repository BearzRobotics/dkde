// SPDX-License-Identifier: GPL-2.0-or-later
//! DKDE's own Open, Save and Select Folder window. It stands in for `gtk.FileDialog`, which hands the
//! job to a portal or to GTK's stock chooser and looks out of place next to the rest of the desktop.
//!
//! One call asks and one call answers:
//!
//!     filepicker.show(.{ .kind = .open, .parent = window, .title = "Open" }, Data, onChosen, data);
//!     fn onChosen(data: *Data, files: []const *gio.File) void { ... }
//!
//! `onChosen` runs once. `files` is empty when the window was cancelled or closed; otherwise it holds
//! one file (two or more only for `.open_multiple`). The files are borrowed: copy what you keep, or
//! reference the objects. The options' strings and objects are copied or referenced, so they may be
//! freed as soon as `show` returns.
//!
//! Wanted by the specification of the desktop's look (one stylesheet, one set of dialogs); the window is
//! made of plain GTK widgets and uses no portal, so it behaves the same under every session.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gdk = @import("gdk4");
const gtk = @import("gtk4");
const core = @import("core");
const dialogs = @import("dialogs.zig");

const tr = core.tr;
const a = std.heap.c_allocator;

pub const Kind = enum { open, open_multiple, save, select_folder };

pub const Options = struct {
    kind: Kind = .open,
    parent: ?*gtk.Window = null,
    title: ?[:0]const u8 = null,
    /// Label of the accept button; the default follows `kind`.
    accept_label: ?[:0]const u8 = null,
    /// Where to start; with `initial_file` the folder of that file is used.
    initial_folder: ?*gio.File = null,
    /// A file to preselect (Save As of an existing document): its folder and name.
    initial_file: ?*gio.File = null,
    /// The name to offer when saving a new file.
    initial_name: ?[:0]const u8 = null,
    /// A `gio.ListModel` of `gtk.FileFilter`. The first one (or `default_filter`) is applied at first.
    filters: ?*gio.ListModel = null,
    default_filter: ?*gtk.FileFilter = null,
};

pub fn show(
    options: Options,
    comptime Data: type,
    callback: *const fn (*Data, []const *gio.File) void,
    data: *Data,
) void {
    const p = Picker.create(options, @ptrCast(callback), data) orelse {
        // Nothing could be built: answer "cancelled" rather than never.
        callback(data, &.{});
        return;
    };
    p.window.as(gtk.Window).present();
}

/// The object at `i` of `model` (a new reference), or null.
fn itemAt(model: *gio.ListModel, i: c_uint) ?*gobject.Object {
    const p = model.getItem(i) orelse return null;
    return @ptrCast(@alignCast(p));
}

const Callback = *const fn (*anyopaque, []const *gio.File) void;

const attributes = "standard::name,standard::display-name,standard::type,standard::icon,standard::size,time::modified,standard::is-hidden,standard::is-backup,standard::content-type,standard::symlink-target";

const Picker = struct {
    kind: Kind,
    window: *gtk.Window,
    callback: Callback,
    data: *anyopaque,
    /// The folder shown (owned reference).
    folder: *gio.File,
    list: *gtk.DirectoryList,
    shown: *gtk.FilterListModel,
    selection: *gtk.MultiSelection,
    view: *gtk.ListView,
    location: *gtk.Entry,
    name: ?*gtk.Entry = null,
    hidden: *gtk.CheckButton,
    accept: *gtk.Button,
    filter_names: ?*gtk.DropDown = null,
    filters: ?*gio.ListModel = null,
    note: *gtk.Label,
    answered: bool = false,
    /// The window is gone: the model chain may still call back for a moment, and gets nothing.
    dead: bool = false,
    /// The open "Replace?" question, so it is told when this window goes first.
    replace: ?*ReplaceCtx = null,

    fn create(o: Options, callback: Callback, data: *anyopaque) ?*Picker {
        const self = a.create(Picker) catch return null;
        const window = gtk.Window.new();
        window.as(gtk.Widget).addCssClass("dkde");
        window.as(gtk.Widget).addCssClass("dkde-file-picker");
        window.setModal(1);
        window.setDefaultSize(820, 540);
        window.setTitle(if (o.title) |t| t.ptr else switch (o.kind) {
            .open, .open_multiple => tr("Open"),
            .save => tr("Save As"),
            .select_folder => tr("Select Folder"),
        });
        if (o.parent) |parent| {
            window.setTransientFor(parent);
            // What asked may be freed with its window: the picker answers "nothing chosen" and goes too.
            window.setDestroyWithParent(1);
        }
        dialogs.closeOnEscape(window);

        const start = startFolder(o);
        self.* = .{
            .kind = o.kind,
            .window = window,
            .callback = callback,
            .data = data,
            .folder = start,
            .list = gtk.DirectoryList.new(attributes, null),
            .shown = undefined,
            .selection = undefined,
            .view = undefined,
            .location = gtk.Entry.new(),
            .hidden = gtk.CheckButton.newWithLabel(tr("Show hidden files")),
            .accept = gtk.Button.newWithLabel(if (o.accept_label) |l| l.ptr else switch (o.kind) {
                .open, .open_multiple => tr("Open"),
                .save => tr("Save"),
                .select_folder => tr("Select"),
            }),
            .note = gtk.Label.new(null),
        };

        // Model chain: DirectoryList -> filter (hidden, kind, chosen file filter) -> sort -> selection.
        const filter = gtk.CustomFilter.new(&matchRow, self, null);
        // These constructors take over the references they are given ("transfer full"), so the chain
        // (list, filter, sort, selection, view) is owned by the window's widgets and goes with it; the
        // pointers kept here are only used while the window exists.
        self.shown = gtk.FilterListModel.new(self.list.as(gio.ListModel), filter.as(gtk.Filter));
        const sorter = gtk.CustomSorter.new(&compareRows, null, null);
        const sorted = gtk.SortListModel.new(self.shown.as(gio.ListModel), sorter.as(gtk.Sorter));
        self.selection = gtk.MultiSelection.new(sorted.as(gio.ListModel));

        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, *Picker, &onSetup, self, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, *Picker, &onBind, self, .{});
        self.view = gtk.ListView.new(self.selection.as(gtk.SelectionModel), factory.as(gtk.ListItemFactory));
        self.view.setSingleClickActivate(0);
        _ = gtk.ListView.signals.activate.connect(self.view, *Picker, &onActivate, self, .{});
        _ = gtk.SelectionModel.signals.selection_changed.connect(self.selection.as(gtk.SelectionModel), *Picker, &onSelectionChanged, self, .{});
        _ = gtk.Window.signals.close_request.connect(window, *Picker, &onCloseRequest, self, .{});
        _ = gtk.Widget.signals.destroy.connect(window.as(gtk.Widget), *Picker, &onDestroyW, self, .{});

        buildLayout(self, o);
        self.go(@ptrCast(start.as(gobject.Object).ref()));
        if (o.filters) |f| self.setFilters(f, o.default_filter);

        // A name to offer, or the file to preselect.
        if (self.name) |entry| {
            if (o.initial_file) |file| {
                if (file.getBasename()) |base| {
                    defer glib.free(base);
                    entry.as(gtk.Editable).setText(base);
                }
            } else if (o.initial_name) |n| entry.as(gtk.Editable).setText(n.ptr);
            _ = entry.as(gtk.Widget).grabFocus();
            selectStem(entry);
        }
        self.updateAccept();
        return self;
    }

    fn startFolder(o: Options) *gio.File {
        if (o.initial_file) |f| if (f.getParent()) |p| return p;
        if (o.initial_folder) |f| return @ptrCast(f.as(gobject.Object).ref());
        // The home folder, as the other dkde programs start.
        return gio.File.newForPath(glib.getHomeDir());
    }

    fn buildLayout(self: *Picker, o: Options) void {
        const root = gtk.Box.new(.vertical, 0);
        self.window.setChild(root.as(gtk.Widget));

        // Location bar: up, and the path as text (type a path and press Enter to go there).
        const bar = gtk.Box.new(.horizontal, 6);
        margins(bar.as(gtk.Widget), 8);
        const up = gtk.Button.newFromIconName("go-up-symbolic");
        up.as(gtk.Widget).setTooltipText(tr("Parent folder"));
        _ = gtk.Button.signals.clicked.connect(up, *Picker, &onUp, self, .{});
        const home = gtk.Button.newFromIconName("user-home-symbolic");
        home.as(gtk.Widget).setTooltipText(tr("Home folder"));
        _ = gtk.Button.signals.clicked.connect(home, *Picker, &onHome, self, .{});
        self.location.as(gtk.Widget).setHexpand(1);
        _ = gtk.Entry.signals.activate.connect(self.location, *Picker, &onLocation, self, .{});
        bar.append(up.as(gtk.Widget));
        bar.append(home.as(gtk.Widget));
        bar.append(self.location.as(gtk.Widget));
        root.append(bar.as(gtk.Widget));

        // Places on the left, the folder's contents on the right.
        const paned = gtk.Paned.new(.horizontal);
        paned.as(gtk.Widget).setVexpand(1);
        paned.setPosition(170);
        paned.setShrinkStartChild(0);
        paned.setResizeStartChild(0);
        paned.setStartChild(self.placesList().as(gtk.Widget));
        const scroller = gtk.ScrolledWindow.new();
        scroller.setChild(self.view.as(gtk.Widget));
        paned.setEndChild(scroller.as(gtk.Widget));
        root.append(paned.as(gtk.Widget));

        self.note.as(gtk.Widget).setHalign(.start);
        self.note.as(gtk.Widget).addCssClass("dim-label");
        margins(self.note.as(gtk.Widget), 6);
        root.append(self.note.as(gtk.Widget));

        // Bottom row: name (Save), hidden files, filter, buttons.
        const row = gtk.Box.new(.horizontal, 8);
        margins(row.as(gtk.Widget), 8);
        if (o.kind == .save) {
            const label = gtk.Label.new(tr("Name:"));
            const entry = gtk.Entry.new();
            entry.as(gtk.Widget).setHexpand(1);
            _ = gtk.Editable.signals.changed.connect(entry.as(gtk.Editable), *Picker, &onNameChanged, self, .{});
            _ = gtk.Entry.signals.activate.connect(entry, *Picker, &onAcceptClicked2, self, .{});
            self.name = entry;
            row.append(label.as(gtk.Widget));
            row.append(entry.as(gtk.Widget));
        } else {
            const spacer = gtk.Box.new(.horizontal, 0);
            spacer.as(gtk.Widget).setHexpand(1);
            row.append(spacer.as(gtk.Widget));
        }
        _ = gtk.CheckButton.signals.toggled.connect(self.hidden, *Picker, &onHiddenToggled, self, .{});
        row.append(self.hidden.as(gtk.Widget));
        if (o.filters != null and o.kind != .select_folder) {
            const names = gtk.StringList.new(null);
            const drop = gtk.DropDown.new(names.as(gio.ListModel), null);
            _ = gobject.Object.signals.notify.connect(drop.as(gobject.Object), *Picker, &onFilterChanged, self, .{ .detail = "selected" });
            self.filter_names = drop;
            row.append(drop.as(gtk.Widget));
        }
        const cancel = gtk.Button.newWithLabel(tr("Cancel"));
        _ = gtk.Button.signals.clicked.connect(cancel, *Picker, &onCancel, self, .{});
        self.accept.as(gtk.Widget).addCssClass("suggested-action");
        _ = gtk.Button.signals.clicked.connect(self.accept, *Picker, &onAcceptClicked, self, .{});
        row.append(cancel.as(gtk.Widget));
        row.append(self.accept.as(gtk.Widget));
        root.append(row.as(gtk.Widget));
        self.window.setDefaultWidget(self.accept.as(gtk.Widget));
    }

    fn margins(w: *gtk.Widget, px: c_int) void {
        w.setMarginTop(px);
        w.setMarginBottom(px);
        w.setMarginStart(px);
        w.setMarginEnd(px);
    }

    // ---- places ----------------------------------------------------------------------------

    const Place = struct { label: [:0]const u8, icon: [:0]const u8, path: ?[:0]const u8 = null, special: ?glib.UserDirectory = null };

    fn placesList(self: *Picker) *gtk.ScrolledWindow {
        const scroller = gtk.ScrolledWindow.new();
        scroller.as(gtk.Widget).addCssClass("dkde-places");
        const box = gtk.ListBox.new();
        box.setSelectionMode(.none);
        box.as(gtk.Widget).addCssClass("navigation-sidebar");
        const places = [_]Place{
            .{ .label = tr("Home"), .icon = "user-home-symbolic", .special = null, .path = "" },
            .{ .label = tr("Desktop"), .icon = "user-desktop-symbolic", .special = .directory_desktop },
            .{ .label = tr("Documents"), .icon = "folder-documents-symbolic", .special = .directory_documents },
            .{ .label = tr("Downloads"), .icon = "folder-download-symbolic", .special = .directory_download },
            .{ .label = tr("Music"), .icon = "folder-music-symbolic", .special = .directory_music },
            .{ .label = tr("Pictures"), .icon = "folder-pictures-symbolic", .special = .directory_pictures },
            .{ .label = tr("Videos"), .icon = "folder-videos-symbolic", .special = .directory_videos },
            .{ .label = tr("File System"), .icon = "drive-harddisk-symbolic", .path = "/" },
        };
        for (places) |pl| {
            const path: ?[]const u8 = if (pl.special) |s|
                (if (glib.getUserSpecialDir(s)) |p| std.mem.span(p) else null)
            else if (pl.path.?.len == 0) std.mem.span(glib.getHomeDir()) else pl.path.?;
            const dir = path orelse continue;
            const button = gtk.Button.new();
            button.setHasFrame(0);
            const line = gtk.Box.new(.horizontal, 8);
            line.append(gtk.Image.newFromIconName(pl.icon).as(gtk.Widget));
            const label = gtk.Label.new(pl.label.ptr);
            label.setXalign(0);
            line.append(label.as(gtk.Widget));
            button.setChild(line.as(gtk.Widget));
            const owned = a.dupeSentinel(u8, dir, 0) catch continue;
            const ctx = a.create(PlaceCtx) catch {
                a.free(owned);
                continue;
            };
            ctx.* = .{ .picker = self, .path = owned };
            _ = gtk.Button.signals.clicked.connect(button, *PlaceCtx, &onPlace, ctx, .{});
            _ = gtk.Widget.signals.destroy.connect(button.as(gtk.Widget), *PlaceCtx, &onPlaceDestroy, ctx, .{});
            box.append(button.as(gtk.Widget));
        }
        scroller.setChild(box.as(gtk.Widget));
        return scroller;
    }

    const PlaceCtx = struct { picker: *Picker, path: [:0]u8 };

    fn onPlace(_: *gtk.Button, ctx: *PlaceCtx) callconv(.c) void {
        const dir = gio.File.newForPath(ctx.path);
        ctx.picker.go(dir);
    }

    fn onPlaceDestroy(_: *gtk.Widget, ctx: *PlaceCtx) callconv(.c) void {
        a.free(ctx.path);
        a.destroy(ctx);
    }

    // ---- navigation --------------------------------------------------------------------------

    /// Shows `dir` (takes the caller's reference).
    fn go(self: *Picker, dir: *gio.File) void {
        self.folder.as(gobject.Object).unref();
        self.folder = dir;
        self.list.setFile(dir);
        if (dir.getPath()) |path| {
            defer glib.free(path);
            self.location.as(gtk.Editable).setText(path);
            self.location.as(gtk.Editable).setPosition(-1);
        }
        self.note.setText("");
        _ = self.selection.as(gtk.SelectionModel).unselectAll();
        self.updateAccept();
    }

    fn onUp(_: *gtk.Button, self: *Picker) callconv(.c) void {
        const parent = self.folder.getParent() orelse return;
        self.go(parent);
    }

    fn onHome(_: *gtk.Button, self: *Picker) callconv(.c) void {
        self.go(gio.File.newForPath(glib.getHomeDir()));
    }

    /// A typed path: a folder goes there; (for open) a file is chosen; (for save) a new name is taken.
    fn onLocation(_: *gtk.Entry, self: *Picker) callconv(.c) void {
        const text = std.mem.span(self.location.as(gtk.Editable).getText());
        if (text.len == 0) return;
        const file = if (std.mem.startsWith(u8, text, "~/") or std.mem.eql(u8, text, "~")) blk: {
            const home = std.mem.span(glib.getHomeDir());
            const full = std.fmt.allocPrintSentinel(a, "{s}{s}", .{ home, text[1..] }, 0) catch return;
            defer a.free(full);
            break :blk gio.File.newForPath(full);
        } else gio.File.newForPath(text.ptr);
        const info = file.queryInfo("standard::type", .{}, null, null);
        if (info) |i| {
            defer i.as(gobject.Object).unref();
            if (i.getFileType() == .directory) return self.go(file);
            // A file: its folder is shown and, when saving, its name is offered.
            if (file.getParent()) |parent| {
                if (self.name) |n| {
                    if (file.getBasename()) |base| {
                        defer glib.free(base);
                        n.as(gtk.Editable).setText(base);
                    }
                }
                self.go(parent);
            }
            file.as(gobject.Object).unref();
            return;
        }
        // Does not exist: for Save its folder is shown and the last part is the name.
        if (self.kind == .save) {
            if (file.getParent()) |parent| {
                const pinfo = parent.queryInfo("standard::type", .{}, null, null);
                if (pinfo) |pi| {
                    pi.as(gobject.Object).unref();
                    if (self.name) |n| {
                        if (file.getBasename()) |base| {
                            defer glib.free(base);
                            n.as(gtk.Editable).setText(base);
                        }
                    }
                    file.as(gobject.Object).unref();
                    return self.go(parent);
                }
                parent.as(gobject.Object).unref();
            }
        }
        file.as(gobject.Object).unref();
        self.note.setText(tr("That place does not exist."));
    }

    fn onHiddenToggled(_: *gtk.CheckButton, self: *Picker) callconv(.c) void {
        if (self.shown.getFilter()) |f| f.changed(.different);
    }

    // ---- filters -----------------------------------------------------------------------------

    fn setFilters(self: *Picker, model: *gio.ListModel, default: ?*gtk.FileFilter) void {
        self.filters = @ptrCast(model.as(gobject.Object).ref());
        const drop = self.filter_names orelse return;
        const names: *gtk.StringList = @ptrCast(drop.getModel().?);
        var chosen: c_uint = 0;
        var i: c_uint = 0;
        while (i < model.getNItems()) : (i += 1) {
            const obj = itemAt(model, i) orelse continue;
            defer obj.unref();
            const f: *gtk.FileFilter = @ptrCast(@alignCast(obj));
            const nm = f.getName();
            names.append(if (nm) |n| n else tr("All files"));
            if (default) |d| if (d == f) {
                chosen = i;
            };
        }
        drop.setSelected(chosen);
    }

    /// The filter picked in the drop-down, or null: no filtering.
    fn activeFilter(self: *Picker) ?*gtk.FileFilter {
        const drop = self.filter_names orelse return null;
        const model = self.filters orelse return null;
        const obj = itemAt(model, drop.getSelected()) orelse return null;
        // The model keeps it alive; the reference from getItem is not needed.
        defer obj.unref();
        return @ptrCast(@alignCast(obj));
    }

    fn onFilterChanged(_: *gobject.Object, _: *gobject.ParamSpec, self: *Picker) callconv(.c) void {
        if (self.shown.getFilter()) |f| f.changed(.different);
    }

    /// Which rows are shown: folders always (to walk through); files that the kind and the chosen
    /// file filter allow; hidden ones only when asked.
    fn matchRow(item: *gobject.Object, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Picker = @ptrCast(@alignCast(data.?));
        if (self.dead) return 1;
        const info: *gio.FileInfo = @ptrCast(item);
        if (info.getIsHidden() != 0 or info.getIsBackup() != 0) {
            if (self.hidden.getActive() == 0) return 0;
        }
        if (info.getFileType() == .directory) return 1;
        if (self.kind == .select_folder) return 0;
        const f = self.activeFilter() orelse return 1;
        return f.as(gtk.Filter).match(item);
    }

    /// Folders first, then by name, ignoring case.
    fn compareRows(x: ?*const anyopaque, y: ?*const anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        const ia: *gio.FileInfo = @ptrCast(@alignCast(@constCast(x.?)));
        const ib: *gio.FileInfo = @ptrCast(@alignCast(@constCast(y.?)));
        const da = ia.getFileType() == .directory;
        const db = ib.getFileType() == .directory;
        if (da != db) return if (da) -1 else 1;
        const na = std.mem.span(ia.getDisplayName());
        const nb = std.mem.span(ib.getDisplayName());
        var i: usize = 0;
        while (i < na.len and i < nb.len) : (i += 1) {
            const ca = std.ascii.toLower(na[i]);
            const cb = std.ascii.toLower(nb[i]);
            if (ca != cb) return if (ca < cb) -1 else 1;
        }
        if (na.len == nb.len) return 0;
        return if (na.len < nb.len) -1 else 1;
    }

    // ---- rows --------------------------------------------------------------------------------

    fn onSetup(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, _: *Picker) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const row = gtk.Box.new(.horizontal, 8);
        margins(row.as(gtk.Widget), 3);
        const icon = gtk.Image.new();
        const name = gtk.Label.new(null);
        name.setXalign(0);
        name.as(gtk.Widget).setHexpand(1);
        name.setEllipsize(.end);
        const size = gtk.Label.new(null);
        size.setXalign(1);
        size.as(gtk.Widget).setSizeRequest(80, -1);
        size.as(gtk.Widget).addCssClass("dim-label");
        const when = gtk.Label.new(null);
        when.setXalign(0);
        when.as(gtk.Widget).setSizeRequest(130, -1);
        when.as(gtk.Widget).addCssClass("dim-label");
        row.append(icon.as(gtk.Widget));
        row.append(name.as(gtk.Widget));
        row.append(size.as(gtk.Widget));
        row.append(when.as(gtk.Widget));
        item.setChild(row.as(gtk.Widget));
    }

    fn onBind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, _: *Picker) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const info: *gio.FileInfo = @ptrCast(item.getItem() orelse return);
        const row: *gtk.Box = @ptrCast(item.getChild().?);
        const icon: *gtk.Image = @ptrCast(row.as(gtk.Widget).getFirstChild().?);
        const name: *gtk.Label = @ptrCast(icon.as(gtk.Widget).getNextSibling().?);
        const size: *gtk.Label = @ptrCast(name.as(gtk.Widget).getNextSibling().?);
        const when: *gtk.Label = @ptrCast(size.as(gtk.Widget).getNextSibling().?);
        if (info.getIcon()) |g| icon.setFromGicon(g);
        name.setText(info.getDisplayName());
        const is_dir = info.getFileType() == .directory;
        if (is_dir) {
            size.setText("");
        } else {
            var buf: [32]u8 = undefined;
            size.setText(sizeText(&buf, @intCast(@max(info.getSize(), 0))).ptr);
        }
        if (info.getModificationDateTime()) |dt| {
            defer dt.unref();
            if (dt.format("%Y-%m-%d %H:%M")) |text| {
                defer glib.free(text);
                when.setText(text);
            }
        } else when.setText("");
    }

    fn sizeText(buf: []u8, n: u64) [:0]const u8 {
        const units = [_][]const u8{ "B", "KB", "MB", "GB", "TB" };
        var v: f64 = @floatFromInt(n);
        var u: usize = 0;
        while (v >= 1000 and u + 1 < units.len) : (u += 1) v /= 1000;
        return if (u == 0)
            std.fmt.bufPrintSentinel(buf, "{d} B", .{n}, 0) catch ""
        else
            std.fmt.bufPrintSentinel(buf, "{d:.1} {s}", .{ v, units[u] }, 0) catch "";
    }

    // ---- choosing ----------------------------------------------------------------------------

    /// The file a row stands for (a new reference), or null.
    fn fileOf(self: *Picker, info: *gio.FileInfo) ?*gio.File {
        return self.folder.getChild(info.getName());
    }

    /// Double click or Enter on a row: a folder is entered, a file is chosen.
    fn onActivate(_: *gtk.ListView, position: c_uint, self: *Picker) callconv(.c) void {
        const obj = itemAt(self.selection.as(gio.ListModel), position) orelse return;
        defer obj.unref();
        const info: *gio.FileInfo = @ptrCast(obj);
        const file = self.fileOf(info) orelse return;
        if (info.getFileType() == .directory) {
            if (self.kind == .select_folder) {
                // Enter the folder; "Select" takes the one shown, or the one selected.
                return self.go(file);
            }
            return self.go(file);
        }
        if (self.kind == .select_folder) {
            file.as(gobject.Object).unref();
            return;
        }
        if (self.kind == .save) {
            if (self.name) |n| {
                n.as(gtk.Editable).setText(info.getDisplayName());
            }
            file.as(gobject.Object).unref();
            self.accepted();
            return;
        }
        const files = [_]*gio.File{file};
        self.finish(&files);
        file.as(gobject.Object).unref();
    }

    fn onSelectionChanged(_: *gtk.SelectionModel, _: c_uint, _: c_uint, self: *Picker) callconv(.c) void {
        if (self.dead) return;
        // Clicking a file in a Save window offers its name.
        if (self.kind == .save) {
            if (self.name) |n| {
                const model = self.selection.as(gio.ListModel);
                var i: c_uint = 0;
                while (i < model.getNItems()) : (i += 1) {
                    if (self.selection.as(gtk.SelectionModel).isSelected(i) == 0) continue;
                    const obj = itemAt(model, i) orelse continue;
                    defer obj.unref();
                    const info: *gio.FileInfo = @ptrCast(obj);
                    if (info.getFileType() != .directory) n.as(gtk.Editable).setText(info.getDisplayName());
                    break;
                }
            }
        }
        self.updateAccept();
    }

    fn selectedInfos(self: *Picker, out: *std.ArrayList(*gio.FileInfo)) void {
        const model = self.selection.as(gio.ListModel);
        var i: c_uint = 0;
        while (i < model.getNItems()) : (i += 1) {
            if (self.selection.as(gtk.SelectionModel).isSelected(i) == 0) continue;
            const obj = itemAt(model, i) orelse continue;
            out.append(a, @ptrCast(obj)) catch obj.unref();
        }
    }

    fn updateAccept(self: *Picker) void {
        var ok = false;
        switch (self.kind) {
            .select_folder => ok = true,
            .save => {
                if (self.name) |n| ok = std.mem.trim(u8, std.mem.span(n.as(gtk.Editable).getText()), " ").len > 0;
            },
            .open, .open_multiple => {
                var infos: std.ArrayList(*gio.FileInfo) = .empty;
                defer {
                    for (infos.items) |i| i.as(gobject.Object).unref();
                    infos.deinit(a);
                }
                self.selectedInfos(&infos);
                for (infos.items) |i| {
                    if (i.getFileType() != .directory) ok = true;
                }
            },
        }
        self.accept.as(gtk.Widget).setSensitive(@intFromBool(ok));
    }

    fn onNameChanged(_: *gtk.Editable, self: *Picker) callconv(.c) void {
        self.updateAccept();
    }

    fn onAcceptClicked(_: *gtk.Button, self: *Picker) callconv(.c) void {
        self.accepted();
    }

    fn onAcceptClicked2(_: *gtk.Entry, self: *Picker) callconv(.c) void {
        self.accepted();
    }

    /// The accept button: collects what is chosen and answers.
    fn accepted(self: *Picker) void {
        switch (self.kind) {
            .select_folder => {
                // A selected sub-folder wins; otherwise the folder shown.
                var infos: std.ArrayList(*gio.FileInfo) = .empty;
                defer {
                    for (infos.items) |i| i.as(gobject.Object).unref();
                    infos.deinit(a);
                }
                self.selectedInfos(&infos);
                for (infos.items) |i| {
                    if (i.getFileType() != .directory) continue;
                    const file = self.fileOf(i) orelse continue;
                    defer file.as(gobject.Object).unref();
                    const one = [_]*gio.File{file};
                    return self.finish(&one);
                }
                const one = [_]*gio.File{self.folder};
                self.finish(&one);
            },
            .save => {
                const entry = self.name orelse return;
                const text = std.mem.trim(u8, std.mem.span(entry.as(gtk.Editable).getText()), " ");
                if (text.len == 0) return;
                if (std.mem.indexOfScalar(u8, text, '/') != null) {
                    self.note.setText(tr("A file name cannot contain a slash."));
                    return;
                }
                const name_z = a.dupeSentinel(u8, text, 0) catch return;
                defer a.free(name_z);
                const file = self.folder.getChild(name_z.ptr);
                defer file.as(gobject.Object).unref();
                const info = file.queryInfo("standard::type", .{}, null, null);
                if (info) |i| {
                    const is_dir = i.getFileType() == .directory;
                    i.as(gobject.Object).unref();
                    if (is_dir) return self.go(@ptrCast(file.as(gobject.Object).ref()));
                    return self.askReplace(file, name_z);
                }
                const one = [_]*gio.File{file};
                self.finish(&one);
            },
            .open, .open_multiple => {
                var infos: std.ArrayList(*gio.FileInfo) = .empty;
                defer {
                    for (infos.items) |i| i.as(gobject.Object).unref();
                    infos.deinit(a);
                }
                self.selectedInfos(&infos);
                var files: std.ArrayList(*gio.File) = .empty;
                defer {
                    for (files.items) |f| f.as(gobject.Object).unref();
                    files.deinit(a);
                }
                for (infos.items) |i| {
                    if (i.getFileType() == .directory) continue;
                    const f = self.fileOf(i) orelse continue;
                    files.append(a, f) catch f.as(gobject.Object).unref();
                }
                if (files.items.len == 0) return;
                self.finish(files.items);
            },
        }
    }

    const ReplaceCtx = struct { picker: ?*Picker, file: *gio.File };

    /// A save over a file that exists asks first.
    fn askReplace(self: *Picker, file: *gio.File, name: [:0]const u8) void {
        _ = name;
        const ctx = a.create(ReplaceCtx) catch return;
        ctx.* = .{ .picker = self, .file = @ptrCast(file.as(gobject.Object).ref()) };
        if (self.replace) |old| old.picker = null;
        self.replace = ctx;
        dialogs.choose(self.window, tr("Replace the existing file?"), tr("A file with this name is already there. Saving replaces it."), &.{ "Cancel", "Replace" }, 0, ReplaceCtx, onReplaceAnswer, ctx);
    }

    fn onReplaceAnswer(ctx: *ReplaceCtx, index: i32) void {
        defer {
            ctx.file.as(gobject.Object).unref();
            a.destroy(ctx);
        }
        const picker = ctx.picker orelse return; // the picker went away while this was open
        if (picker.replace == ctx) picker.replace = null;
        if (index != 1) return;
        const one = [_]*gio.File{ctx.file};
        picker.finish(&one);
    }

    fn onCancel(_: *gtk.Button, self: *Picker) callconv(.c) void {
        self.window.close();
    }

    fn onCloseRequest(_: *gtk.Window, self: *Picker) callconv(.c) c_int {
        self.answer(&.{});
        return 0;
    }

    /// Answers once, then closes the window.
    fn finish(self: *Picker, files: []const *gio.File) void {
        self.answer(files);
        self.window.destroy();
    }

    fn answer(self: *Picker, files: []const *gio.File) void {
        if (self.answered) return;
        self.answered = true;
        self.callback(self.data, files);
    }

    fn onDestroyW(_: *gtk.Widget, self: *Picker) callconv(.c) void {
        onDestroy(self);
    }

    fn onDestroy(self: *Picker) void {
        // Closed by anything but a choice: the answer is "nothing chosen".
        self.answer(&.{});
        if (self.replace) |c| c.picker = null;
        // The widgets and the model chain are taken apart after this handler and may still call back: they get
        // nothing (`dead`), and the struct is freed once that is over.
        self.dead = true;
        _ = glib.idleAdd(freeIdle, self);
    }

    fn freeIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Picker = @ptrCast(@alignCast(data.?));
        self.folder.as(gobject.Object).unref();
        if (self.filters) |f| f.as(gobject.Object).unref();
        a.destroy(self);
        return 0;
    }
};

/// Selects the part of a file name before its extension, so typing replaces the stem only.
fn selectStem(entry: *gtk.Entry) void {
    const text = std.mem.span(entry.as(gtk.Editable).getText());
    const dot = std.mem.lastIndexOfScalar(u8, text, '.') orelse text.len;
    const chars = std.unicode.utf8CountCodepoints(text[0..dot]) catch dot;
    entry.as(gtk.Editable).selectRegion(0, @intCast(chars));
}
