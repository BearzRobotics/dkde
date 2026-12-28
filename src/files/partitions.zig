// SPDX-License-Identifier: GPL-2.0-or-later
//! Unmounted partitions in the sidebar: listing, mounting.

const wnd = @import("window.zig");
const FilesWindow = wnd.FilesWindow;
const Column = wnd.Column;
const Tab = wnd.Tab;
const TabSearch = wnd.TabSearch;
const Volume = wnd.Volume;
const columns = wnd.columns;
const common = wnd.common;
const folder_model = wnd.folder_model;
const gio = wnd.gio;
const glib = wnd.glib;
const gobject = wnd.gobject;
const gtk = wnd.gtk;
const list_attributes = wnd.list_attributes;
const log = wnd.log;
const ownership = wnd.ownership;
const progress = wnd.progress;
const pure = wnd.pure;
const std = wnd.std;
const trashcan = wnd.trashcan;
const undo = wnd.undo;
const columnSorter = FilesWindow.columnSorter;
const filterFunc = FilesWindow.filterFunc;
const go = FilesWindow.go;
const keepFoldersFirst = FilesWindow.keepFoldersFirst;
const onActivate = FilesWindow.onActivate;
const onBackClicked = FilesWindow.onBackClicked;
const onBackgroundRightClick = FilesWindow.onBackgroundRightClick;
const onCellBind = FilesWindow.onCellBind;
const onCellSetup = FilesWindow.onCellSetup;
const onCellTeardown = FilesWindow.onCellTeardown;
const onCellUnbind = FilesWindow.onCellUnbind;
const onCrumbRangeChanged = FilesWindow.onCrumbRangeChanged;
const onFolderChanging = FilesWindow.onFolderChanging;
const onFolderLoaded = FilesWindow.onFolderLoaded;
const onFolderMenuClicked = FilesWindow.onFolderMenuClicked;
const onForwardClicked = FilesWindow.onForwardClicked;
const onGridActivate = FilesWindow.onGridActivate;
const onGridBind = FilesWindow.onGridBind;
const onGridSetup = FilesWindow.onGridSetup;
const onItemsChanged = FilesWindow.onItemsChanged;
const onJobDone = FilesWindow.onJobDone;
const onLocationBind = FilesWindow.onLocationBind;
const onMenubarAction = FilesWindow.onMenubarAction;
const onMoved = FilesWindow.onMoved;
const onPathBarEmptyClick = FilesWindow.onPathBarEmptyClick;
const onPathEntryActivate = FilesWindow.onPathEntryActivate;
const onPathEntryKey = FilesWindow.onPathEntryKey;
const onPathEntryLeave = FilesWindow.onPathEntryLeave;
const onResultsChanged = FilesWindow.onResultsChanged;
const onResultsChanging = FilesWindow.onResultsChanging;
const onSearchChanged = FilesWindow.onSearchChanged;
const onSearchStop = FilesWindow.onSearchStop;
const onSelectionChanged = FilesWindow.onSelectionChanged;
const onSidebarActivated = FilesWindow.onSidebarActivated;
const onSidebarRightClick = FilesWindow.onSidebarRightClick;
const onSorterChanged = FilesWindow.onSorterChanged;
const onStopSearchClicked = FilesWindow.onStopSearchClicked;
const onSubfoldersToggled = FilesWindow.onSubfoldersToggled;
const onSwitchPage = FilesWindow.onSwitchPage;
const onUpClicked = FilesWindow.onUpClicked;
const onViewSorterChanged = FilesWindow.onViewSorterChanged;
const onZoomScroll = FilesWindow.onZoomScroll;
const paste = FilesWindow.paste;

// ---- unmounted partitions ------------------------------------------------------------------

pub fn onVolumesTick(data: ?*anyopaque) callconv(.c) c_int {
    const self: *FilesWindow = @ptrCast(@alignCast(data.?));
    self.refreshVolumes();
    return 1;
}

pub fn freeVolumes(self: *FilesWindow) void {
    for (self.volumes.items) |v| {
        self.allocator.free(v.dev);
        self.allocator.free(v.label);
        self.allocator.free(v.fstype);
    }
    self.volumes.clearRetainingCapacity();
}

pub fn refreshVolumes(self: *FilesWindow) void {
    if (!common.proc.hasProgram("lsblk")) return;
    if (self.volumes_busy) return;
    self.volumes_busy = true;
    common.proc.run(FilesWindow, self.proc_guard, &.{ "lsblk", "-J", "-p", "-o", "NAME,TYPE,FSTYPE,LABEL,MOUNTPOINT,HOTPLUG,RM,PARTTYPE,UUID" }, onVolumesRead);
}

pub fn onVolumesRead(self: *FilesWindow, ok: bool, out: []const u8) void {
    self.volumes_busy = false;
    if (!ok) return;
    var found: std.ArrayList(Volume) = .empty;
    defer found.deinit(self.allocator);
    const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, out, .{}) catch return;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |o| o,
        else => return,
    };
    const list = root.get("blockdevices") orelse return;
    var mounted: std.StringHashMapUnmanaged(void) = .empty;
    defer mounted.deinit(self.allocator);
    self.collectMounted(list, &mounted);
    self.collectVolumes(list, false, &mounted, &found);
    // Only redraw the sidebar when the set changed.
    var same = found.items.len == self.volumes.items.len;
    if (same) for (found.items, self.volumes.items) |a, b| {
        if (!std.mem.eql(u8, a.dev, b.dev) or !std.mem.eql(u8, a.label, b.label)) same = false;
    };
    if (same) {
        for (found.items) |v| {
            self.allocator.free(v.dev);
            self.allocator.free(v.label);
            self.allocator.free(v.fstype);
        }
        return;
    }
    self.freeVolumes();
    self.volumes.appendSlice(self.allocator, found.items) catch {};
    self.rebuildSidebar();
}

pub fn jsonString(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = object.get(key) orelse return "";
    return switch (v) {
        .string => |t| t,
        else => "",
    };
}

pub fn jsonTrue(object: std.json.ObjectMap, key: []const u8) bool {
    const v = object.get(key) orelse return false;
    return switch (v) {
        .bool => |b| b,
        .string => |t| std.mem.eql(u8, t, "1") or std.mem.eql(u8, t, "true"),
        else => false,
    };
}

/// The filesystem ids that are mounted. A btrfs over several partitions names a mount point on one
/// of them only; the others are not to be offered.
pub fn collectMounted(self: *FilesWindow, node: std.json.Value, out: *std.StringHashMapUnmanaged(void)) void {
    const items = switch (node) {
        .array => |a| a.items,
        else => return,
    };
    for (items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        if (obj.get("children")) |children| self.collectMounted(children, out);
        const uuid = jsonString(obj, "uuid");
        if (uuid.len > 0 and jsonString(obj, "mountpoint").len > 0) out.put(self.allocator, uuid, {}) catch {};
    }
}

/// Walks lsblk's tree: a partition (or a whole disk with a filesystem) that is not mounted and that
/// `pure.listsVolume` offers.
pub fn collectVolumes(self: *FilesWindow, node: std.json.Value, removable: bool, mounted: *const std.StringHashMapUnmanaged(void), out: *std.ArrayList(Volume)) void {
    const items = switch (node) {
        .array => |a| a.items,
        else => return,
    };
    for (items) |item| {
        const obj = switch (item) {
            .object => |o| o,
            else => continue,
        };
        const is_removable = removable or jsonTrue(obj, "rm") or jsonTrue(obj, "hotplug");
        if (obj.get("children")) |children| self.collectVolumes(children, is_removable, mounted, out);
        const kind = jsonString(obj, "type");
        if (!std.mem.eql(u8, kind, "part") and !std.mem.eql(u8, kind, "disk")) continue;
        const fstype = jsonString(obj, "fstype");
        if (jsonString(obj, "mountpoint").len > 0 or mounted.contains(jsonString(obj, "uuid"))) continue;
        if (!pure.listsVolume(fstype, jsonString(obj, "parttype"), is_removable, self.config.getBool("files", "show-system-partitions", false))) continue;
        const dev = self.allocator.dupeSentinel(u8, jsonString(obj, "name"), 0) catch continue;
        const label = self.allocator.dupeSentinel(u8, jsonString(obj, "label"), 0) catch {
            self.allocator.free(dev);
            continue;
        };
        const fs = self.allocator.dupeSentinel(u8, fstype, 0) catch {
            self.allocator.free(dev);
            self.allocator.free(label);
            continue;
        };
        out.append(self.allocator, .{ .dev = dev, .label = label, .fstype = fs, .removable = is_removable }) catch {};
    }
}

/// A click on an unmounted partition: mount it (udisks when there is one, else the administrator's
/// mount), then show it.
pub fn mountVolume(self: *FilesWindow, dev: []const u8) void {
    var name: []const u8 = std.fs.path.basename(dev);
    var fstype: []const u8 = "";
    for (self.volumes.items) |v| if (std.mem.eql(u8, v.dev, dev)) {
        if (v.label.len > 0) name = v.label;
        fstype = v.fstype;
    };
    self.status.setText(common.tr("Mounting\u{2026}"));
    if (common.proc.hasProgram("udisksctl")) {
        return common.proc.run(FilesWindow, self.proc_guard, &.{ "udisksctl", "mount", "-b", dev }, onUdisksMounted);
    }
    // /run/media/<user>/<label>, as udisks would, in a folder that holds nothing yet.
    var safe: [128]u8 = undefined;
    const folder = pure.mountFolderName(&safe, name, std.fs.path.basename(dev));
    const target = self.freeMountFolder(folder) orelse return self.status.setText(common.tr("There is no free folder to mount this drive in."));
    if (self.mount_target) |old| self.allocator.free(old);
    self.mount_target = target;
    var opts_buf: [96]u8 = undefined;
    const opts = pure.mountOptions(&opts_buf, fstype, std.c.getuid(), std.c.getgid()) catch return;
    common.elevate.run(self.window.as(gtk.Window), "Mount a drive", &.{ "sh", "-c", "mkdir -p \"$2\" && [ ! -L \"$2\" ] && mount -o \"$3\" \"$1\" \"$2\"", "sh", dev, target, opts }, "", FilesWindow, onElevatedMount, self);
}

/// "/run/media/<user>/<folder>", or the same with a number when something is there. Two drives with
/// one label must not be mounted one over the other. Owned by the caller.
pub fn freeMountFolder(self: *FilesWindow, folder: []const u8) ?[:0]u8 {
    var n: u32 = 1;
    while (n < 100) : (n += 1) {
        var suffix_buf: [8]u8 = undefined;
        const suffix = if (n == 1) "" else std.fmt.bufPrint(&suffix_buf, "-{d}", .{n}) catch return null;
        const path = std.fmt.allocPrintSentinel(self.allocator, "/run/media/{s}/{s}{s}", .{ std.mem.span(glib.getUserName()), folder, suffix }, 0) catch return null;
        if (glib.fileTest(path, .{ .exists = true }) == 0) return path;
        // An empty folder left from before is free; a mounted drive or anything else is not.
        const taken = self.mountedAt(path);
        if (taken) |device| self.allocator.free(device);
        if (taken == null) {
            if (glib.Dir.open(path, 0, null)) |dir| {
                defer dir.close();
                if (@as(?[*:0]const u8, dir.readName()) == null) return path;
            }
        }
        self.allocator.free(path);
    }
    return null;
}

/// The device mounted at `path`, or null. Owned by the caller.
pub fn mountedAt(self: *FilesWindow, path: []const u8) ?[]u8 {
    const info = (common.fsio.readFile(self.allocator, "/proc/self/mountinfo", 4 << 20) catch return null) orelse return null;
    defer self.allocator.free(info);
    return pure.mountSource(self.allocator, info, path) catch null;
}

pub fn onUdisksMounted(self: *FilesWindow, ok: bool, out: []const u8) void {
    self.updateStatus();
    self.refreshVolumes();
    if (!ok) return common.dialogs.showError(self.window.as(gtk.Window), common.tr("Could not mount the drive"), common.proc.lastErrorDetail());
    // "Mounted /dev/sdb1 at /run/media/user/LABEL"
    const at = std.mem.indexOf(u8, out, " at ") orelse return;
    // udisks ends the sentence with one full stop; a label may end in one too.
    var path = std.mem.trimEnd(u8, out[at + 4 ..], "\r\n");
    if (path.len > 0 and path[path.len - 1] == '.') path = path[0 .. path.len - 1];
    self.rebuildSidebar();
    self.goLocation(path);
}

pub fn onElevatedMount(self: *FilesWindow, outcome: common.elevate.Outcome, message: []const u8) void {
    self.updateStatus();
    self.refreshVolumes();
    switch (outcome) {
        .ok => {
            self.rebuildSidebar();
            if (self.mount_target) |t| self.goPath(t);
        },
        .failed => self.errorText(common.tr("Could not mount the drive"), message),
        .cancelled => {},
    }
}

pub fn errorText(self: *FilesWindow, title: [:0]const u8, message: []const u8) void {
    var buf: [420]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{message[0..@min(message.len, 400)]}, 0) catch null;
    common.dialogs.showError(self.window.as(gtk.Window), title, text);
}

/// What udisks mounted for the person it also unmounts for them, with no password. Anything else, or
/// with no udisks, goes through the administrator's umount.
pub fn unmountPath(self: *FilesWindow, path: []const u8) void {
    if (common.proc.hasProgram("udisksctl")) if (self.mountedAt(path)) |device| {
        defer self.allocator.free(device);
        if (std.mem.startsWith(u8, device, "/dev/")) {
            if (self.unmount_pending) |old| self.allocator.free(old);
            self.unmount_pending = self.allocator.dupeSentinel(u8, path, 0) catch return;
            return common.proc.run(FilesWindow, self.proc_guard, &.{ "udisksctl", "unmount", "--no-user-interaction", "-b", device }, onUdisksUnmounted);
        }
    };
    self.unmountAsAdministrator(path);
}

pub fn unmountAsAdministrator(self: *FilesWindow, path: []const u8) void {
    common.elevate.run(self.window.as(gtk.Window), "Unmount a drive", &.{ "umount", path }, "", FilesWindow, onElevatedUnmount, self);
}

pub fn onUdisksUnmounted(self: *FilesWindow, ok: bool, out: []const u8) void {
    const path = self.unmount_pending orelse return;
    self.unmount_pending = null;
    defer self.allocator.free(path);
    if (ok) {
        self.refreshVolumes();
        return self.rebuildSidebar();
    }
    log.info("udisksctl did not unmount {s}: {s}", .{ path, std.mem.trim(u8, out, " \n") });
    self.unmountAsAdministrator(path);
}

pub fn onElevatedUnmount(self: *FilesWindow, outcome: common.elevate.Outcome, message: []const u8) void {
    self.refreshVolumes();
    self.rebuildSidebar();
    if (outcome == .failed) self.errorText(common.tr("Could not unmount the drive"), message);
}

/// Closing ends the program, which would cut a copy or move off partway: ask first.
pub fn onCloseRequest(_: *gtk.Window, self: *FilesWindow) callconv(.c) c_int {
    if (self.operations.running() == 0) return 0;
    common.dialogs.choose(
        self.window.as(gtk.Window),
        common.tr("Files are still being copied or moved"),
        common.tr("Stopping leaves the rest where it was. The window closes once the work has stopped."),
        &.{ "Keep Open", "Stop and Close" },
        0,
        FilesWindow,
        onCloseAnswer,
        self,
    );
    return 1;
}

pub fn onCloseAnswer(self: *FilesWindow, index: c_int) void {
    if (index != 1) return;
    if (self.operations.running() == 0) return self.window.as(gtk.Window).destroy();
    self.operations.when_idle = .{ .data = self, .call = closeNow };
    self.operations.cancelAll();
}

pub fn closeNow(data: *anyopaque) void {
    const self: *FilesWindow = @ptrCast(@alignCast(data));
    self.window.as(gtk.Window).destroy();
}

pub fn onWindowDestroy(_: *gtk.ApplicationWindow, self: *FilesWindow) callconv(.c) void {
    self.closing = true;
    if (self.inline_edit) |e| FilesWindow.finishInlineEdit(e, false);
    if (self.opening) |o| self.allocator.free(o.dest);
    if (self.volumes_source != 0) _ = glib.Source.remove(self.volumes_source);
    self.freeVolumes();
    self.volumes.deinit(self.allocator);
    if (self.mount_target) |t| self.allocator.free(t);
    if (self.unmount_pending) |t| self.allocator.free(t);
    for (self.monitor_handlers.items) |id| gobject.signalHandlerDisconnect(gio.VolumeMonitor.get().as(gobject.Object), id);
    self.monitor_handlers.deinit(self.allocator);
    if (self.ownership_bar) |bar| bar.destroy();
    self.ownership_bar = null;
    self.proc_guard.kill();
    // Cells are taken down after this: they must not ask for more thumbnails.
    if (self.thumbs) |t| t.destroy();
    self.thumbs = null;
    self.journal.deinit();
    trashcan.freePlaces(std.heap.c_allocator, &self.trash_places);
    self.trash_places = .empty;
    self.operations.destroy();
    for (self.crumb_ctxs.items) |ctx| {
        self.allocator.free(ctx.path);
        self.allocator.destroy(ctx);
    }
    self.crumb_ctxs.deinit(self.allocator);
    for (self.tab_closers.items) |c| self.allocator.destroy(c);
    self.tab_closers.deinit(self.allocator);
    for (self.sidebar_paths.items) |p| if (p) |path| self.allocator.free(path);
    self.sidebar_paths.deinit(self.allocator);
    self.sidebar_bookmark.deinit(self.allocator);
    // The live state is in the window's fields; fold it into its tab, then free all tabs.
    if (self.tabs.items.len > 0) self.snapshotInto(self.tabs.items[self.active_tab]);
    for (self.tabs.items) |tab| {
        tab.folder.destroy();
        tab.find.results.destroy();
        tab.current.as(gobject.Object).unref();
        for (tab.back.items) |f| f.as(gobject.Object).unref();
        tab.back.deinit(self.allocator);
        for (tab.forward.items) |f| f.as(gobject.Object).unref();
        tab.forward.deinit(self.allocator);
        self.allocator.destroy(tab);
    }
    self.tabs.deinit(self.allocator);
    if (self.reveal) |f| f.as(gobject.Object).unref();
    self.term_panel.destroy();
    // The struct itself stays: GTK takes widgets down after this signal,
    // some even after the window object is gone, and their cleanup (drop
    // targets, item menus) still reaches it. `free` is for after GTK.
}

/// Frees a destroyed window's memory, once GTK is done with its widgets.
pub fn free(self: *FilesWindow) void {
    self.allocator.destroy(self);
}

/// Creates a fresh set of models and views for a new tab and puts them in
/// the window's per-tab fields (callers save the old set first).
pub fn makeViews(self: *FilesWindow) void {
    self.folder = folder_model.Folder.create(list_attributes);
    self.folder.observer = .{ .data = self, .loaded = onFolderLoaded, .changing = onFolderChanging };
    self.find = TabSearch.create(self);
    self.find.results.observer = .{ .data = self.find, .changed = onResultsChanged, .changing = onResultsChanging };
    self.filter = gtk.CustomFilter.new(filterFunc, self.find, TabSearch.free);
    self.column_view = gtk.ColumnView.new(null);
    self.view_stack = gtk.Stack.new();
    self.scroller_list = gtk.ScrolledWindow.new();
    self.scroller_grid = gtk.ScrolledWindow.new();
    self.buildModels();

    self.scroller_list.setChild(self.column_view.as(gtk.Widget));
    self.scroller_grid.setChild(self.grid_view.as(gtk.Widget));
    _ = self.view_stack.addNamed(self.scroller_list.as(gtk.Widget), "list");
    _ = self.view_stack.addNamed(self.scroller_grid.as(gtk.Widget), "grid");
    self.view_stack.as(gtk.Widget).setHexpand(1);
    self.view_stack.as(gtk.Widget).setVexpand(1);
    self.applyViewTo(self.view_stack, self.grid_view);

    // Right-click on empty space.
    const bg_click = gtk.GestureClick.new();
    bg_click.as(gtk.GestureSingle).setButton(3);
    _ = gtk.GestureClick.signals.pressed.connect(bg_click, *FilesWindow, &onBackgroundRightClick, self, .{});
    self.view_stack.as(gtk.Widget).addController(bg_click.as(gtk.EventController));
    self.attachDrop(self.view_stack.as(gtk.Widget), .current);
    const zoom_scroll = gtk.EventControllerScroll.new(.{ .vertical = true });
    zoom_scroll.as(gtk.EventController).setPropagationPhase(.capture);
    _ = gtk.EventControllerScroll.signals.scroll.connect(zoom_scroll, *FilesWindow, &onZoomScroll, self, .{});
    self.view_stack.as(gtk.Widget).addController(zoom_scroll.as(gtk.EventController));
}

pub fn buildModels(self: *FilesWindow) void {
    // The list model constructors take over the reference they are given
    // (transfer full), so each gets its own: the folder keeps its store and
    // the column view its sorter. Without these a closed tab freed both twice.
    const store: *gio.ListModel = @ptrCast(self.folder.store.as(gobject.Object).ref());
    const filtered = gtk.FilterListModel.new(store, self.filter.as(gtk.Filter));
    self.find.filtered = filtered;
    const sorter = self.column_view.getSorter();
    const sorter_ref: ?*gtk.Sorter = if (sorter) |x| @ptrCast(x.as(gobject.Object).ref()) else null;
    const sorted = gtk.SortListModel.new(filtered.as(gio.ListModel), sorter_ref);
    self.selection = gtk.MultiSelection.new(sorted.as(gio.ListModel));

    // Details view.
    self.column_view.setModel(self.selection.as(gtk.SelectionModel));
    self.column_view.setEnableRubberband(1);
    self.column_view.as(gtk.Widget).addCssClass("dkde-files-view");
    const titles = [_][:0]const u8{ "Name", "Size", "Type", "Modified" };
    inline for (columns, 0..) |kind, i| {
        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, *FilesWindow, &onCellSetup, self, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, *Column, &onCellBind, @constCast(&columns[i]), .{});
        _ = gtk.SignalListItemFactory.signals.unbind.connect(factory, *FilesWindow, &onCellUnbind, self, .{});
        _ = gtk.SignalListItemFactory.signals.teardown.connect(factory, *FilesWindow, &onCellTeardown, self, .{});
        const column = gtk.ColumnViewColumn.new(common.tr(titles[i]), factory.as(gtk.ListItemFactory));
        column.setSorter(columnSorter(kind));
        column.setResizable(1);
        column.setExpand(@intFromBool(kind == .name));
        self.column_view.appendColumn(column);
        if (kind == self.sort_key.column()) self.column_view.sortByColumn(column, self.sort_key.order());
    }
    // Last, so the columns above keep their places: shown only for search results.
    const location_factory = gtk.SignalListItemFactory.new();
    _ = gtk.SignalListItemFactory.signals.setup.connect(location_factory, *FilesWindow, &onCellSetup, self, .{});
    _ = gtk.SignalListItemFactory.signals.bind.connect(location_factory, *FilesWindow, &onLocationBind, self, .{});
    const location = gtk.ColumnViewColumn.new(common.tr("Location"), location_factory.as(gtk.ListItemFactory));
    location.setResizable(1);
    location.setExpand(1);
    location.setVisible(0);
    self.column_view.appendColumn(location);
    self.find.location_column = location;
    if (sorter) |s| {
        _ = gtk.Sorter.signals.changed.connect(s, *FilesWindow, &onSorterChanged, self, .{});
        _ = gtk.Sorter.signals.changed.connect(s, *gtk.ColumnView, &onViewSorterChanged, self.column_view, .{});
        keepFoldersFirst(self.column_view);
    }
    _ = gtk.ColumnView.signals.activate.connect(self.column_view, *FilesWindow, &onActivate, self, .{});

    // Icon view shares the same selection model.
    const grid_factory = gtk.SignalListItemFactory.new();
    _ = gtk.SignalListItemFactory.signals.setup.connect(grid_factory, *FilesWindow, &onGridSetup, self, .{});
    _ = gtk.SignalListItemFactory.signals.bind.connect(grid_factory, *FilesWindow, &onGridBind, self, .{});
    _ = gtk.SignalListItemFactory.signals.unbind.connect(grid_factory, *FilesWindow, &onCellUnbind, self, .{});
    _ = gtk.SignalListItemFactory.signals.teardown.connect(grid_factory, *FilesWindow, &onCellTeardown, self, .{});
    self.grid_view = gtk.GridView.new(self.selection.as(gtk.SelectionModel), grid_factory.as(gtk.ListItemFactory));
    self.grid_view.setEnableRubberband(1);
    self.grid_view.setMaxColumns(12);
    self.grid_view.as(gtk.Widget).addCssClass("dkde-files-view");
    _ = gtk.GridView.signals.activate.connect(self.grid_view, *FilesWindow, &onGridActivate, self, .{});

    _ = gio.ListModel.signals.items_changed.connect(self.selection.as(gio.ListModel), *FilesWindow, &onItemsChanged, self, .{});
    _ = gtk.SelectionModel.signals.selection_changed.connect(self.selection.as(gtk.SelectionModel), *FilesWindow, &onSelectionChanged, self, .{});
}

pub fn buildWindow(self: *FilesWindow, app: *gtk.Application) void {
    const window = self.window;
    window.as(gtk.Window).setDefaultSize(960, 640);
    window.as(gtk.Widget).addCssClass("dkde");
    window.as(gtk.Window).setTitle(common.tr("Files"));

    // Header: navigation, path bar, search, view switch.
    const header = common.header.create(window.as(gtk.Window), "system-file-manager", false);
    _ = gtk.Button.signals.clicked.connect(self.back_button, *FilesWindow, &onBackClicked, self, .{});
    _ = gtk.Button.signals.clicked.connect(self.forward_button, *FilesWindow, &onForwardClicked, self, .{});
    const up = gtk.Button.newFromIconName("go-up-symbolic");
    _ = gtk.Button.signals.clicked.connect(up, *FilesWindow, &onUpClicked, self, .{});
    for ([_]*gtk.Widget{ self.back_button.as(gtk.Widget), self.forward_button.as(gtk.Widget), up.as(gtk.Widget) }) |b| {
        b.addCssClass("flat");
        header.packStart(b);
    }

    self.path_entry.as(gtk.Widget).setHexpand(1);
    _ = gtk.Entry.signals.activate.connect(self.path_entry, *FilesWindow, &onPathEntryActivate, self, .{});
    const entry_keys = gtk.EventControllerKey.new();
    _ = gtk.EventControllerKey.signals.key_pressed.connect(entry_keys, *FilesWindow, &onPathEntryKey, self, .{});
    self.path_entry.as(gtk.Widget).addController(entry_keys.as(gtk.EventController));
    // Clicking anywhere else puts the crumbs back.
    const entry_focus = gtk.EventControllerFocus.new();
    _ = gtk.EventControllerFocus.signals.leave.connect(entry_focus, *FilesWindow, &onPathEntryLeave, self, .{});
    self.path_entry.as(gtk.Widget).addController(entry_focus.as(gtk.EventController));
    // The crumbs scroll sideways (no visible bar) instead of widening the
    // window, and stay scrolled to the end so the current folder shows.
    const crumb_scroller = gtk.ScrolledWindow.new();
    crumb_scroller.setPolicy(.external, .never);
    crumb_scroller.setPropagateNaturalWidth(1);
    crumb_scroller.setChild(self.crumbs.as(gtk.Widget));
    crumb_scroller.as(gtk.Widget).setHexpand(1);
    _ = gtk.Adjustment.signals.changed.connect(crumb_scroller.getHadjustment(), ?*anyopaque, &onCrumbRangeChanged, null, .{});
    // A click on the bar's empty space (not on a crumb) types a path.
    const empty_click = gtk.GestureClick.new();
    _ = gtk.GestureClick.signals.released.connect(empty_click, *FilesWindow, &onPathBarEmptyClick, self, .{});
    crumb_scroller.as(gtk.Widget).addController(empty_click.as(gtk.EventController));
    _ = self.path_stack.addNamed(crumb_scroller.as(gtk.Widget), "crumbs");
    _ = self.path_stack.addNamed(self.path_entry.as(gtk.Widget), "entry");
    self.path_stack.as(gtk.Widget).setHexpand(1);

    // Nautilus-style path bar: one rounded bar holding the crumbs (or the
    // typed path) and, at its end, the menu for the folder being shown.
    const folder_menu = gtk.Button.newFromIconName("view-more-symbolic");
    folder_menu.as(gtk.Widget).addCssClass("pathbar-menu");
    folder_menu.as(gtk.Widget).setTooltipText(common.tr("Folder actions"));
    folder_menu.as(gtk.Widget).setValign(.center);
    _ = gtk.Button.signals.clicked.connect(folder_menu, *FilesWindow, &onFolderMenuClicked, self, .{});
    const pathbar = gtk.Box.new(.horizontal, 0);
    pathbar.as(gtk.Widget).addCssClass("dkde-pathbar");
    pathbar.as(gtk.Widget).setHexpand(1);
    pathbar.append(self.path_stack.as(gtk.Widget));
    pathbar.append(folder_menu.as(gtk.Widget));
    // Path bar, search and view button share the header's centre, which
    // GtkHeaderBar keeps centred; with the sides about equal (icon and
    // navigation on the left, window buttons on the right) it spans the gap.
    const middle = gtk.Box.new(.horizontal, 6);
    middle.as(gtk.Widget).setHexpand(1);
    middle.append(pathbar.as(gtk.Widget));
    header.setTitleWidget(middle.as(gtk.Widget));

    self.search.setPlaceholderText(common.tr("Search this folder"));
    _ = gtk.SearchEntry.signals.search_changed.connect(self.search, *FilesWindow, &onSearchChanged, self, .{});
    _ = gtk.SearchEntry.signals.stop_search.connect(self.search, *FilesWindow, &onSearchStop, self, .{});
    // Search, then the view button at the right edge.
    middle.append(self.search.as(gtk.Widget));
    self.subfolders_button = gtk.ToggleButton.newWithLabel(common.tr("Subfolders"));
    self.subfolders_button.as(gtk.Widget).setTooltipText(common.tr("Search the folders below this one too (Ctrl+Shift+F)"));
    _ = gtk.ToggleButton.signals.toggled.connect(self.subfolders_button, *FilesWindow, &onSubfoldersToggled, self, .{});
    middle.append(self.subfolders_button.as(gtk.Widget));
    middle.append(self.buildViewButton());
    // Beside the window buttons, not in the centre: GtkHeaderBar caps the
    // centre's width, and a button there pushed itself out of sight.
    self.operations = progress.Indicator.create(self.window.as(gtk.Window));
    header.packEnd(self.operations.widget());
    self.operations.when_moved = .{ .data = self, .call = onMoved };
    self.journal = undo.Journal.init(std.heap.c_allocator);
    self.operations.when_done = .{ .data = self, .call = onJobDone };

    // Tabs.
    self.notebook.setScrollable(1);
    self.notebook.setShowTabs(0);
    self.notebook.as(gtk.Widget).setHexpand(1);
    self.notebook.as(gtk.Widget).setVexpand(1);
    _ = gtk.Notebook.signals.switch_page.connect(self.notebook, *FilesWindow, &onSwitchPage, self, .{});

    self.status.setXalign(0);
    self.status.as(gtk.Widget).addCssClass("dkde-files-status");

    // Sidebar of places and bookmarks.
    self.sidebar.as(gtk.Widget).addCssClass("navigation-sidebar");
    _ = gtk.ListBox.signals.row_activated.connect(self.sidebar, *FilesWindow, &onSidebarActivated, self, .{});
    const side_click = gtk.GestureClick.new();
    side_click.as(gtk.GestureSingle).setButton(3);
    _ = gtk.GestureClick.signals.pressed.connect(side_click, *FilesWindow, &onSidebarRightClick, self, .{});
    self.sidebar.as(gtk.Widget).addController(side_click.as(gtk.EventController));
    const side_scroller = gtk.ScrolledWindow.new();
    side_scroller.setChild(self.sidebar.as(gtk.Widget));
    self.attachDrop(side_scroller.as(gtk.Widget), .bookmarks);
    side_scroller.setPolicy(.never, .automatic);
    side_scroller.as(gtk.Widget).setSizeRequest(190, -1);

    const right = gtk.Box.new(.vertical, 0);
    self.ownership_bar = ownership.Bar.create(self.allocator, window.as(gtk.Window)) catch null;
    if (self.ownership_bar) |bar| right.append(bar.widget());
    right.append(self.notebook.as(gtk.Widget));
    const status_row = gtk.Box.new(.horizontal, 6);
    status_row.as(gtk.Widget).addCssClass("dkde-statusbar");
    self.status.as(gtk.Widget).setHexpand(1);
    self.status.setEllipsize(.end);
    status_row.append(self.status.as(gtk.Widget));
    self.stop_button = gtk.Button.newWithLabel(common.tr("Stop"));
    self.stop_button.as(gtk.Widget).setTooltipText(common.tr("Stop searching and keep what was found"));
    self.stop_button.as(gtk.Widget).setVisible(0);
    _ = gtk.Button.signals.clicked.connect(self.stop_button, *FilesWindow, &onStopSearchClicked, self, .{});
    status_row.append(self.stop_button.as(gtk.Widget));
    right.append(status_row.as(gtk.Widget));

    // The folder view above, the terminal panel below (hidden until F4).
    const vertical = gtk.Paned.new(.vertical);
    vertical.setStartChild(right.as(gtk.Widget));
    vertical.setEndChild(self.term_panel.widget());
    vertical.setResizeStartChild(1);
    vertical.setResizeEndChild(0);
    vertical.setShrinkStartChild(0);
    vertical.setShrinkEndChild(0);

    const paned = gtk.Paned.new(.horizontal);
    paned.setStartChild(side_scroller.as(gtk.Widget));
    paned.setEndChild(vertical.as(gtk.Widget));
    paned.setShrinkStartChild(0);
    paned.setResizeStartChild(0);

    self.show_hidden = self.config.getBool("files", "show-hidden", false);

    // Classic menu bar above the panes.
    const mb = common.menubar;
    const menus = [_]mb.Menu{
        .{ .label = "_File", .entries = &.{
            mb.item(common.tr("New _Tab"), "new-tab", "<Control>t"),
            mb.item(common.tr("New _Folder"), "new-folder", "<Control><Shift>n"),
            mb.item(common.tr("New F_ile"), "new-file", null),
            mb.item(common.tr("_Open"), "open", null),
            mb.item(common.tr("Open _With…"), "open-with-choose", null),
            mb.item(common.tr("Open in New _Window"), "open-window", null),
            mb.item(common.tr("Open _Terminal Here"), "terminal-here", null),
            mb.item(common.tr("Open Folder as _Administrator"), "open-admin", null),
            mb.item(common.tr("Connect to _Server…"), "connect-server", null),
            mb.item(common.tr("_Properties"), "properties", "<Alt>Return"),
            .separator,
            mb.item(common.tr("_Close Tab"), "close-tab", "<Control>w"),
            mb.item(common.tr("E_xit"), "close", "<Control>q"),
        } },
        .{ .label = "_Edit", .entries = &.{
            mb.item(common.tr("_Undo"), "undo", "<Control>z"),
            mb.item(common.tr("Re_do"), "redo", "<Control><Shift>z"),
            .separator,
            mb.item(common.tr("Cu_t"), "cut", "<Control>x"),
            mb.item(common.tr("_Copy"), "copy", "<Control>c"),
            mb.item(common.tr("_Paste"), "paste", "<Control>v"),
            mb.item(common.tr("Copy _Location"), "copy-location", "<Control><Shift>c"),
            mb.item(common.tr("Create _Link"), "link", "<Control><Shift>m"),
            .separator,
            mb.item(common.tr("_Rename"), "rename", "F2"),
            mb.item(common.tr("Rename _Many\u{2026}"), "rename-many", "<Shift>F2"),
            mb.item(common.tr("Co_mpare Two Files"), "compare", null),
            mb.item(common.tr("Move to _Trash"), "trash", "Delete"),
            mb.item(common.tr("_Delete Permanently"), "delete-permanent", "<Shift>Delete"),
            .separator,
            mb.item(common.tr("_Restore from Trash"), "restore", null),
            mb.item(common.tr("_Empty Trash"), "empty-trash", null),
        } },
        .{ .label = "_View", .entries = &.{
            mb.check(common.tr("_Details"), "view-details", self.view_mode == .details),
            mb.check(common.tr("_List"), "view-list", self.view_mode == .list),
            mb.check(common.tr("_Small Icons"), "view-small", self.view_mode == .small),
            mb.check(common.tr("_Medium Icons"), "view-medium", self.view_mode == .medium),
            mb.check(common.tr("Lar_ge Icons"), "view-large", self.view_mode == .large),
            .separator,
            mb.check(common.tr("Sort by Name (A\u{2013}Z)"), "sort-name-asc", self.sort_key == .@"name-asc"),
            mb.check(common.tr("Sort by Name (Z\u{2013}A)"), "sort-name-desc", self.sort_key == .@"name-desc"),
            mb.check(common.tr("Sort by Last Modified"), "sort-modified-desc", self.sort_key == .@"modified-desc"),
            mb.check(common.tr("Sort by First Modified"), "sort-modified-asc", self.sort_key == .@"modified-asc"),
            mb.check(common.tr("Sort by Size"), "sort-size-desc", self.sort_key == .@"size-desc"),
            mb.check(common.tr("Sort by Type"), "sort-kind-asc", self.sort_key == .@"kind-asc"),
            .separator,
            mb.item(common.tr("Zoom _In"), "zoom-in", "<Control>plus"),
            mb.item(common.tr("Zoom _Out"), "zoom-out", "<Control>minus"),
            mb.item(common.tr("_Normal Size"), "zoom-reset", "<Control>0"),
            .separator,
            mb.check(common.tr("Show _Hidden Files"), "toggle-hidden", self.show_hidden),
            mb.item(common.tr("Search Su_bfolders"), "search-subfolders", "<Control><Shift>f"),
            .separator,
            mb.item(common.tr("_Terminal Panel"), "toggle-terminal", "F4"),
            mb.item(common.tr("Terminal: _Go to This Folder"), "terminal-cd", null),
        } },
        .{ .label = "_Go", .entries = &.{
            mb.item(common.tr("_Back"), "back", "<Alt>Left"),
            mb.item(common.tr("_Forward"), "forward", "<Alt>Right"),
            mb.item(common.tr("_Up"), "up", "<Alt>Up"),
            mb.item(common.tr("_Location…"), "focus-path", "<Control>l"),
            .separator,
            mb.item(common.tr("Add _Bookmark"), "bookmark", "<Control>d"),
        } },
    };
    const menu_bar = mb.build(app, window, &menus, FilesWindow, onMenubarAction, self);
    const root = gtk.Box.new(.vertical, 0);
    root.append(menu_bar.as(gtk.Widget));
    paned.as(gtk.Widget).setVexpand(1);
    root.append(paned.as(gtk.Widget));
    window.as(gtk.Window).setChild(root.as(gtk.Widget));
}

pub fn present(self: *FilesWindow) void {
    self.window.as(gtk.Window).present();
    // Dev aid for screenshot checks: open the context menu on its own.
    if (glib.getenv("DKDE_DEBUG_OPEN_TAB") != null) _ = glib.timeoutAdd(1000, openDebugTab, self);
    if (glib.getenv("DKDE_DEBUG_OPEN_MENU") != null) _ = glib.timeoutAdd(1500, openDebugMenu, self);
}

pub fn openDebugTab(data: ?*anyopaque) callconv(.c) c_int {
    const self: *FilesWindow = @ptrCast(@alignCast(data.?));
    self.addTab(gio.File.newForPath("/usr/share"));
    return 0;
}

pub fn openDebugMenu(data: ?*anyopaque) callconv(.c) c_int {
    const self: *FilesWindow = @ptrCast(@alignCast(data.?));
    self.showContextMenu(self.view_stack.as(gtk.Widget), 200, 200, false);
    return 0;
}
