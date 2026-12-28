// SPDX-License-Identifier: GPL-2.0-or-later
//! The file manager window (SPEC.md 5.4).

pub const std = @import("std");
pub const gdk = @import("gdk4");
pub const gio = @import("gio2");
pub const glib = @import("glib2");
pub const gobject = @import("gobject2");
pub const gtk = @import("gtk4");
pub const common = @import("common");
const termembed = @import("termembed");

pub const archive = @import("archive.zig");
pub const arc = @import("arc.zig");
pub const context = @import("context.zig");
const clipboard = @import("clipboard.zig");
pub const ops = @import("ops.zig");
pub const folder_model = @import("folder.zig");
pub const progress = @import("progress.zig");
const props = @import("props.zig");
pub const pure = @import("pure.zig");
pub const ownership = @import("ownership.zig");
pub const trashcan = @import("trash.zig");
pub const removal = @import("removal.zig");
const search_mod = @import("search.zig");
const thumbs_mod = @import("thumbs.zig");
pub const undo = @import("undo.zig");
pub const bulkui = @import("bulkui.zig");
pub const preview = @import("preview.zig");
pub const openwith = @import("openwith.zig");
pub const dragdrop = @import("dragdrop.zig");
pub const archiveui = @import("archiveui.zig");
const contextmenu = @import("contextmenu.zig");
const undoui = @import("undoui.zig");
const partitions = @import("partitions.zig");

pub const log = std.log.scoped(.files);

pub const list_attributes = "standard::name,standard::display-name,standard::type,standard::icon," ++
    "thumbnail::path,thumbnail::is-valid,thumbnail::failed," ++
    "standard::content-type,standard::size,standard::is-hidden,standard::is-backup," ++
    "time::modified,access::can-rename,access::can-delete,unix::mode";

/// Sidebar target that opens the Connect to Server dialog instead of a folder.
const connect_row = "dkde:connect-server";
/// A sidebar entry for a partition that is not mounted yet: "dev:/dev/sdb1".
const volume_prefix = "dev:";

pub const Volume = struct { dev: [:0]u8, label: [:0]u8, fstype: [:0]u8, removable: bool };

pub const Column = enum { name, size, kind, modified };

/// Sort orders offered by the view button; the tag names are the `sort`
/// values in files.toml.
pub const SortKey = enum {
    @"name-asc",
    @"name-desc",
    @"modified-desc",
    @"modified-asc",
    @"size-desc",
    @"kind-asc",

    pub fn column(self: SortKey) Column {
        return switch (self) {
            .@"name-asc", .@"name-desc" => .name,
            .@"modified-desc", .@"modified-asc" => .modified,
            .@"size-desc" => .size,
            .@"kind-asc" => .kind,
        };
    }

    pub fn order(self: SortKey) gtk.SortType {
        return switch (self) {
            .@"name-asc", .@"modified-asc", .@"kind-asc" => .ascending,
            else => .descending,
        };
    }

    /// The key for a column clicked in the details view, when the menu has one.
    pub fn from(kind: Column, order_: gtk.SortType) ?SortKey {
        inline for (@typeInfo(SortKey).@"enum".field_names) |name| {
            const key = @field(SortKey, name);
            if (key.column() == kind and key.order() == order_) return key;
        }
        return null;
    }
};

/// How a folder is shown (SPEC.md 5.4). The tag names are the `view` values in files.toml.
pub const ViewMode = enum {
    details,
    list,
    small,
    medium,
    large,

    pub fn parse(text: []const u8) ViewMode {
        if (std.mem.eql(u8, text, "grid")) return .medium; // the older setting
        return std.meta.stringToEnum(ViewMode, text) orelse .details;
    }
};
pub const columns = [_]Column{ .name, .size, .kind, .modified };

/// A tab's search. The tab's filter owns it, so it lives as long as anything
/// can ask the filter about a file.
pub const TabSearch = struct {
    window: *FilesWindow,
    /// What the views show comes through this: the folder's list or the results.
    filtered: *gtk.FilterListModel = undefined,
    results: *search_mod.Results,
    location_column: *gtk.ColumnViewColumn = undefined,
    /// The search box's text for this tab.
    text: [:0]u8,
    matcher: ?search_mod.Matcher = null,
    /// The Subfolders button.
    subfolders: bool = false,
    /// The views hold the results of a search below the folder.
    showing_results: bool = false,
    /// Whether that search includes hidden files.
    hidden: bool = false,

    pub fn create(window: *FilesWindow) *TabSearch {
        const a = std.heap.c_allocator;
        const self = a.create(TabSearch) catch @panic("out of memory");
        self.* = .{
            .window = window,
            .results = search_mod.Results.create(list_attributes),
            .text = a.dupeSentinel(u8, "", 0) catch @panic("out of memory"),
        };
        return self;
    }

    /// The filter is gone. `results` was destroyed when the tab closed.
    pub fn free(data: ?*anyopaque) callconv(.c) void {
        const self: *TabSearch = @ptrCast(@alignCast(data.?));
        if (self.matcher) |m| m.deinit();
        std.heap.c_allocator.free(self.text);
        std.heap.c_allocator.destroy(self);
    }
};

/// Everything that belongs to one tab. The window's own fields of the same
/// names always hold the *active* tab's state; switching tabs swaps them.
pub const Tab = struct {
    folder: *folder_model.Folder,
    filter: *gtk.CustomFilter,
    selection: *gtk.MultiSelection,
    column_view: *gtk.ColumnView,
    grid_view: *gtk.GridView,
    view_stack: *gtk.Stack,
    scroller_list: *gtk.ScrolledWindow,
    scroller_grid: *gtk.ScrolledWindow,
    current: *gio.File,
    back: std.ArrayList(*gio.File),
    forward: std.ArrayList(*gio.File),
    find: *TabSearch,
    label: *gtk.Label,
};

pub extern fn utimensat(dirfd: c_int, path: [*:0]const u8, times: ?*const anyopaque, flags: c_int) c_int;

pub const FilesWindow = struct {
    allocator: std.mem.Allocator,
    config: *common.Config,
    window: *gtk.ApplicationWindow,
    view_mode: ViewMode = .details,
    /// The icon size the view button returns to from details or list.
    last_icon_mode: ViewMode = .medium,
    /// Icon size in percent of the normal one (pure.zig zoom_steps); the icon views and the list use it.
    zoom: u16 = pure.zoom_normal,
    /// Free space on the drive of the open folder, once asked; shown in the status bar.
    free_bytes: ?u64 = null,
    /// Pictures for the icon views; null when they are off.
    thumbs: ?*thumbs_mod.Thumbs = null,
    /// What can be undone (Ctrl+Z) and redone (Ctrl+Shift+Z).
    journal: undo.Journal = undefined,
    free_generation: u32 = 0,
    sort_key: SortKey = .@"name-asc",
    view_toggle: *gtk.Button = undefined,
    sort_action: *gio.SimpleAction = undefined,
    /// The terminal below the folder view (F4); the shell starts on first use.
    term_panel: *termembed.Panel,

    // Model chain: DirectoryList -> filter -> sort -> selection.
    folder: *folder_model.Folder,
    filter: *gtk.CustomFilter,
    selection: *gtk.MultiSelection,
    /// The name being edited in place (F2), if any.
    inline_edit: ?*InlineEdit = null,
    column_view: *gtk.ColumnView,
    grid_view: *gtk.GridView,
    view_stack: *gtk.Stack,
    scroller_list: *gtk.ScrolledWindow,
    scroller_grid: *gtk.ScrolledWindow,

    sidebar: *gtk.ListBox,
    /// Navigation target of each sidebar row, null for headings.
    sidebar_paths: std.ArrayList(?[:0]u8) = .empty,
    sidebar_bookmark: std.ArrayList(bool) = .empty,
    /// Handlers on the volume monitor (devices plugged in or out), removed with the window.
    monitor_handlers: std.ArrayList(c_ulong) = .empty,
    /// Partitions that are not mounted (read with lsblk; no gvfs or udisks needed to list them).
    volumes: std.ArrayList(Volume) = .empty,
    volumes_source: c_uint = 0,
    /// A listing of the drives is running; a slow one is not started over.
    volumes_busy: bool = false,
    /// Names selected just before the folder's list changed.
    kept_names: std.ArrayList([]u8) = .empty,
    /// The name a server's top folder was last given, so it is not asked for at every step.
    root_cache_uri: [512]u8 = undefined,
    root_cache_uri_len: usize = 0,
    root_cache_name: [256:0]u8 = undefined,
    mount_target: ?[:0]u8 = null,
    /// The folder being unmounted through udisks.
    unmount_pending: ?[:0]u8 = null,

    path_stack: *gtk.Stack,
    crumbs: *gtk.Box,
    crumb_ctxs: std.ArrayList(*CrumbCtx) = .empty,
    /// The data of each tab's close button, owned here: GTK does not destroy a
    /// notebook's tab labels when the window goes, so the button cannot free it.
    tab_closers: std.ArrayList(*TabClose) = .empty,
    path_entry: *gtk.Entry,
    search: *gtk.SearchEntry,
    status: *gtk.Label,
    /// Offers a drive that cannot be written to. Made with the window's widgets.
    ownership_bar: ?*ownership.Bar = null,
    /// For archive commands that finish after the user may have closed the window.
    proc_guard: *common.proc.Guard(FilesWindow) = undefined,
    /// The Trash folders: the one in your home folder first, then the ones
    /// drives have. Read again whenever the sidebar is.
    trash_places: std.ArrayList(trashcan.Place) = .empty,
    /// An archive being unpacked for browsing (one at a time): where it will show up.
    opening: ?struct { dest: [:0]u8, mode: OpenMode } = null,
    /// Copies and moves in progress, shown in the header.
    operations: *progress.Indicator = undefined,
    back_button: *gtk.Button,
    forward_button: *gtk.Button,

    current: *gio.File,
    back: std.ArrayList(*gio.File) = .empty,
    forward: std.ArrayList(*gio.File) = .empty,

    show_hidden: bool = false,
    /// The view was scrolled to the top when the folder's list last changed.
    was_at_top: bool = true,
    find: *TabSearch = undefined,
    subfolders_button: *gtk.ToggleButton = undefined,
    stop_button: *gtk.Button = undefined,
    /// True while the search widgets are being set to a tab's state.
    syncing_search: bool = false,
    /// The window is going away: its widgets still send signals as they are
    /// taken down, and there is nothing left to update.
    closing: bool = false,
    /// A file to select once its folder has been listed.
    reveal: ?*gio.File = null,

    notebook: *gtk.Notebook,
    tabs: std.ArrayList(*Tab) = .empty,
    active_tab: usize = 0,
    /// True while code (not the user) changes the notebook's page.
    switching: bool = false,

    /// Set by a cell's right-click so the background handler skips it.
    menu_handled: bool = false,

    // ---- construction ----------------------------------------------------

    pub fn create(allocator: std.mem.Allocator, app: *gtk.Application, config: *common.Config, start: ?[:0]const u8) !*FilesWindow {
        const self = try allocator.create(FilesWindow);
        errdefer allocator.destroy(self);

        var start_file = if (start) |p| gio.File.newForCommandlineArg(p) else gio.File.newForPath(glib.getHomeDir());
        // An archive as the argument: show the folder it is in, then open it.
        var archive_to_open: ?*gio.File = null;
        if (start_file.getBasename()) |n| {
            defer glib.free(n);
            if (archive.kindOf(std.mem.span(n)) != null and start_file.isNative() != 0 and start_file.queryFileType(.{}, null) != .directory) {
                if (start_file.getParent()) |parent| {
                    archive_to_open = start_file;
                    start_file = parent;
                }
            }
        }
        defer if (archive_to_open) |a| a.as(gobject.Object).unref();
        // Any other file as the argument: show its folder with the file chosen.
        var file_to_reveal: ?*gio.File = null;
        if (archive_to_open == null) {
            // A server address is not asked before the window exists: it is shown as a folder.
            const kind: gio.FileType = if (start_file.isNative() != 0) start_file.queryFileType(.{}, null) else .directory;
            if (kind != .directory and kind != .unknown) {
                if (start_file.getParent()) |parent| {
                    file_to_reveal = start_file;
                    start_file = parent;
                }
            }
        }

        self.* = .{
            .allocator = allocator,
            .config = config,
            .window = gtk.ApplicationWindow.new(app),
            .term_panel = try termembed.Panel.create(allocator),
            .folder = undefined,
            .filter = undefined,
            .selection = undefined,
            .column_view = undefined,
            .grid_view = undefined,
            .view_stack = undefined,
            .scroller_list = undefined,
            .scroller_grid = undefined,
            .notebook = gtk.Notebook.new(),
            .sidebar = gtk.ListBox.new(),
            .path_stack = gtk.Stack.new(),
            .crumbs = gtk.Box.new(.horizontal, 0),
            .path_entry = gtk.Entry.new(),
            .search = gtk.SearchEntry.new(),
            .status = gtk.Label.new(""),
            .back_button = gtk.Button.newFromIconName("go-previous-symbolic"),
            .forward_button = gtk.Button.newFromIconName("go-next-symbolic"),
            .current = start_file,
        };

        self.proc_guard = common.proc.Guard(FilesWindow).create(self);
        if (config.getString(allocator, "files", "view", "details")) |v| {
            defer allocator.free(v);
            self.view_mode = ViewMode.parse(v);
            if (!std.mem.eql(u8, v, "grid") and std.meta.stringToEnum(ViewMode, v) == null) log.warn("files.toml: [files] view = \"{s}\": expected details, list, small, medium or large; using details", .{v});
        } else |_| {}
        if (config.getString(allocator, "files", "sort", "name-asc")) |v| {
            defer allocator.free(v);
            self.sort_key = std.meta.stringToEnum(SortKey, v) orelse blk: {
                log.warn("files.toml: [files] sort = \"{s}\": not a sort order (for example name-asc, name-desc, modified-desc, size-desc); using name-asc", .{v});
                break :blk .@"name-asc";
            };
        } else |_| {}
        if (self.view_mode != .details and self.view_mode != .list) self.last_icon_mode = self.view_mode;
        if (config.getBool("files", "thumbnails", true)) {
            self.thumbs = thumbs_mod.Thumbs.create();
            if (self.thumbs) |t| t.max_bytes = @as(u64, @intCast(std.math.clamp(config.getInt("files", "thumbnail-max-size", 50), 1, 4096))) * 1_000_000;
        }
        self.zoom = pure.zoomStep(@intCast(std.math.clamp(config.getInt("files", "zoom", pure.zoom_normal), 0, 65535)), 0);
        self.makeViews();
        self.buildWindow(app);
        self.registerTab();
        self.installShortcuts();
        self.rebuildSidebar();
        self.refreshVolumes();
        self.volumes_source = glib.timeoutAddSeconds(5, onVolumesTick, self);
        self.pruneArchiveCache();
        const monitor = gio.VolumeMonitor.get();
        inline for (.{ "volume-added", "volume-removed", "mount-added", "mount-removed" }) |name| {
            self.monitor_handlers.append(self.allocator, gobject.signalConnectData(monitor.as(gobject.Object), name, @ptrCast(&onDevicesChanged), self, null, .{})) catch {};
        }
        self.reveal = file_to_reveal;
        self.go(self.current, false);
        if (archive_to_open) |a| self.openArchive(a, .here);
        _ = gtk.Widget.signals.destroy.connect(self.window, *FilesWindow, &onWindowDestroy, self, .{});
        _ = gtk.Window.signals.close_request.connect(self.window.as(gtk.Window), *FilesWindow, &onCloseRequest, self, .{});
        _ = gobject.Object.signals.notify.connect(self.window, *FilesWindow, &onFocusWidgetChanged, self, .{ .detail = "focus-widget" });
        return self;
    }

    /// Unpacked archives older than three days are removed (they are copies; opening
    /// the archive again makes a new one).
    pub fn pruneArchiveCache(self: *FilesWindow) void {
        const cache = self.archiveCache() orelse return;
        defer self.allocator.free(cache);
        const cachez = self.allocator.dupeSentinel(u8, cache, 0) catch return;
        defer self.allocator.free(cachez);
        // Nothing has been opened yet.
        if (glib.fileTest(cachez, .{ .is_dir = true }) == 0) return;
        common.proc.run(FilesWindow, self.proc_guard, &.{ "sh", "-c", pure.prune_archive_cache, "sh", cache }, onPruned);
    }

    pub fn onPruned(_: *FilesWindow, _: bool, _: []const u8) void {}

    pub fn onDevicesChanged(_: *gio.VolumeMonitor, _: *gobject.Object, self: *FilesWindow) callconv(.c) void {
        self.rebuildSidebar();
        self.refreshVolumes();
    }

    /// files.toml changed on disk (Settings, or an editor): the open window follows. The window's own
    /// saves come here too and find nothing to do.
    pub fn configChanged(self: *FilesWindow) void {
        if (self.closing) return;
        if (self.config.getBool("files", "show-hidden", false) != self.show_hidden) self.toggleHidden();
        if (self.config.getString(self.allocator, "files", "view", "details")) |v| {
            defer self.allocator.free(v);
            const mode = ViewMode.parse(v);
            if (mode != self.view_mode) self.setViewMode(mode);
        } else |_| {}
        if (self.config.getString(self.allocator, "files", "sort", "name-asc")) |v| {
            defer self.allocator.free(v);
            if (std.meta.stringToEnum(SortKey, v)) |key| if (key != self.sort_key) {
                self.sort_action.setState(glib.Variant.newString(@tagName(key)));
                self.applySort(key);
            };
        } else |_| {}
        self.rebuildSidebar();
        self.refreshVolumes();
    }

    pub const onVolumesTick = partitions.onVolumesTick;
    pub const freeVolumes = partitions.freeVolumes;
    pub const refreshVolumes = partitions.refreshVolumes;
    pub const onVolumesRead = partitions.onVolumesRead;
    pub const jsonString = partitions.jsonString;
    pub const jsonTrue = partitions.jsonTrue;
    pub const collectMounted = partitions.collectMounted;
    pub const collectVolumes = partitions.collectVolumes;
    pub const mountVolume = partitions.mountVolume;
    pub const freeMountFolder = partitions.freeMountFolder;
    pub const mountedAt = partitions.mountedAt;
    pub const onUdisksMounted = partitions.onUdisksMounted;
    pub const onElevatedMount = partitions.onElevatedMount;
    pub const errorText = partitions.errorText;
    pub const unmountPath = partitions.unmountPath;
    pub const unmountAsAdministrator = partitions.unmountAsAdministrator;
    pub const onUdisksUnmounted = partitions.onUdisksUnmounted;
    pub const onElevatedUnmount = partitions.onElevatedUnmount;
    pub const onCloseRequest = partitions.onCloseRequest;
    pub const onCloseAnswer = partitions.onCloseAnswer;
    pub const closeNow = partitions.closeNow;
    pub const onWindowDestroy = partitions.onWindowDestroy;
    pub const free = partitions.free;
    pub const makeViews = partitions.makeViews;
    pub const buildModels = partitions.buildModels;
    pub const buildWindow = partitions.buildWindow;
    pub const present = partitions.present;
    pub const openDebugTab = partitions.openDebugTab;
    pub const openDebugMenu = partitions.openDebugMenu;
    // ---- tabs -----------------------------------------------------------------

    pub fn snapshotInto(self: *FilesWindow, t: *Tab) void {
        t.folder = self.folder;
        t.filter = self.filter;
        t.selection = self.selection;
        t.column_view = self.column_view;
        t.grid_view = self.grid_view;
        t.view_stack = self.view_stack;
        t.scroller_list = self.scroller_list;
        t.scroller_grid = self.scroller_grid;
        t.current = self.current;
        t.back = self.back;
        t.forward = self.forward;
        t.find = self.find;
    }

    pub fn loadFrom(self: *FilesWindow, t: *const Tab) void {
        self.folder = t.folder;
        self.filter = t.filter;
        self.selection = t.selection;
        self.column_view = t.column_view;
        self.grid_view = t.grid_view;
        self.view_stack = t.view_stack;
        self.scroller_list = t.scroller_list;
        self.scroller_grid = t.scroller_grid;
        self.current = t.current;
        self.back = t.back;
        self.forward = t.forward;
        self.find = t.find;
        self.search.setKeyCaptureWidget(self.view_stack.as(gtk.Widget));
    }

    const TabClose = struct { window: *FilesWindow, page: *gtk.Widget };

    pub fn onTabCloseClicked(_: *gtk.Button, ctx: *TabClose) callconv(.c) void {
        for (ctx.window.tabs.items, 0..) |t, i| {
            if (t.view_stack.as(gtk.Widget) == ctx.page) return ctx.window.closeTab(i);
        }
    }

    /// The tab strip contents: the folder's name and a close button.
    pub fn tabHeader(self: *FilesWindow, label: *gtk.Label, page: *gtk.Widget) *gtk.Box {
        label.setEllipsize(.end);
        label.setWidthChars(10);
        label.setMaxWidthChars(22);
        const close = gtk.Button.newFromIconName("window-close-symbolic");
        close.setHasFrame(0);
        close.as(gtk.Widget).setTooltipText(common.tr("Close tab"));
        const ctx = self.allocator.create(TabClose) catch @panic("OOM");
        ctx.* = .{ .window = self, .page = page };
        _ = gtk.Button.signals.clicked.connect(close, *TabClose, &onTabCloseClicked, ctx, .{});
        self.tab_closers.append(self.allocator, ctx) catch @panic("OOM");
        const box = gtk.Box.new(.horizontal, 6);
        box.append(label.as(gtk.Widget));
        box.append(close.as(gtk.Widget));
        return box;
    }

    /// Registers the views already in the window's fields as the first tab.
    pub fn registerTab(self: *FilesWindow) void {
        const label = gtk.Label.new(common.tr("Files"));
        const tab = self.allocator.create(Tab) catch @panic("OOM");
        tab.label = label;
        self.snapshotInto(tab);
        self.tabs.append(self.allocator, tab) catch @panic("OOM");
        _ = self.notebook.appendPage(self.view_stack.as(gtk.Widget), self.tabHeader(label, self.view_stack.as(gtk.Widget)).as(gtk.Widget));
        self.search.setKeyCaptureWidget(self.view_stack.as(gtk.Widget));
        self.notebook.setShowTabs(0);
    }

    /// Opens `file` in a new tab and shows it.
    pub fn addTab(self: *FilesWindow, file: *gio.File) void {
        self.snapshotInto(self.tabs.items[self.active_tab]);
        self.makeViews();
        self.current = @ptrCast(file.as(gobject.Object).ref());
        self.back = .empty;
        self.forward = .empty;

        const label = gtk.Label.new(common.tr("Files"));
        const tab = self.allocator.create(Tab) catch return;
        tab.label = label;
        self.snapshotInto(tab);
        self.tabs.append(self.allocator, tab) catch return;
        self.active_tab = self.tabs.items.len - 1;

        self.switching = true;
        const index = self.notebook.appendPage(self.view_stack.as(gtk.Widget), self.tabHeader(label, self.view_stack.as(gtk.Widget)).as(gtk.Widget));
        self.notebook.setCurrentPage(index);
        self.switching = false;
        self.notebook.setShowTabs(@intFromBool(self.tabs.items.len > 1));
        self.search.setKeyCaptureWidget(self.view_stack.as(gtk.Widget));
        self.go(self.current, false);
    }

    pub fn activateTab(self: *FilesWindow, index: usize) void {
        if (index == self.active_tab or index >= self.tabs.items.len) return;
        self.snapshotInto(self.tabs.items[self.active_tab]);
        self.active_tab = index;
        self.loadFrom(self.tabs.items[index]);
        self.switching = true;
        self.notebook.setCurrentPage(@intCast(index));
        self.switching = false;
        // Things that follow the folder, not the tab's widgets.
        self.filter.as(gtk.Filter).changed(.different);
        self.rebuildCrumbs();
        self.path_stack.setVisibleChildName("crumbs");
        self.back_button.as(gtk.Widget).setSensitive(@intFromBool(self.back.items.len > 0));
        self.forward_button.as(gtk.Widget).setSensitive(@intFromBool(self.forward.items.len > 0));
        const name = self.current.getBasename();
        defer if (name) |n| glib.free(n);
        var buf: [512]u8 = undefined;
        self.window.as(gtk.Window).setTitle(std.fmt.bufPrintSentinel(&buf, "{s}", .{if (name) |n| std.mem.span(n) else "Files"}, 0) catch "Files");
        self.syncSearchWidgets();
        // Hidden files may have been turned on or off since this tab searched.
        self.applySearch();
        self.updateStatus();
        self.refreshFreeSpace();
    }

    pub fn onSwitchPage(_: *gtk.Notebook, page: *gtk.Widget, _: c_uint, self: *FilesWindow) callconv(.c) void {
        if (self.switching or self.closing) return;
        for (self.tabs.items, 0..) |t, i| {
            if (t.view_stack.as(gtk.Widget) == page) return self.activateTab(i);
        }
    }

    pub fn closeTab(self: *FilesWindow, index: usize) void {
        if (self.tabs.items.len <= 1) return self.window.as(gtk.Window).close();
        self.snapshotInto(self.tabs.items[self.active_tab]);
        const tab = self.tabs.orderedRemove(index);
        // Removing the page takes the views with it; the filter, which holds the
        // tab's search, has to last until the neighbour is in place.
        const closed_filter = tab.filter.as(gobject.Object).ref();
        defer closed_filter.unref();
        tab.find.results.destroy();
        const page = tab.view_stack.as(gtk.Widget);
        // Removing the page makes GTK switch to a neighbour right away; the
        // tab list is already shorter, so the switch handler must not run.
        // The neighbour is loaded below.
        self.switching = true;
        self.notebook.removePage(@intCast(index));
        self.switching = false;
        // The close button's data: this runs from its click handler, which does not touch it again.
        for (self.tab_closers.items, 0..) |c, i| if (c.page == page) {
            _ = self.tab_closers.orderedRemove(i);
            self.allocator.destroy(c);
            break;
        };
        tab.folder.destroy();
        tab.current.as(gobject.Object).unref();
        for (tab.back.items) |f| f.as(gobject.Object).unref();
        tab.back.deinit(self.allocator);
        for (tab.forward.items) |f| f.as(gobject.Object).unref();
        tab.forward.deinit(self.allocator);
        self.allocator.destroy(tab);

        if (index == self.active_tab) {
            // The live state belonged to the closed tab; load a neighbour.
            self.active_tab = @min(index, self.tabs.items.len - 1);
            const neighbour = self.active_tab;
            self.active_tab = if (neighbour == 0) 1 else 0; // force activateTab to run
            if (self.tabs.items.len == 1) self.active_tab = 1;
            self.loadFrom(self.tabs.items[neighbour]);
            self.active_tab = neighbour;
            self.switching = true;
            self.notebook.setCurrentPage(@intCast(neighbour));
            self.switching = false;
            self.filter.as(gtk.Filter).changed(.different);
            self.rebuildCrumbs();
            self.syncSearchWidgets();
            self.applySearch();
            self.updateStatus();
        } else if (index < self.active_tab) {
            self.active_tab -= 1;
        }
        self.notebook.setShowTabs(@intFromBool(self.tabs.items.len > 1));
    }

    // ---- navigation ------------------------------------------------------

    /// Navigates to `file` (takes no ownership; a reference is kept).
    pub fn go(self: *FilesWindow, file: *gio.File, push_history: bool) void {
        // Targets built from text are new GFile objects: the same place is not a new history entry.
        const same = self.current == file or self.current.equal(file) != 0;
        if (push_history and !same) {
            self.back.append(self.allocator, self.current) catch self.current.as(gobject.Object).unref();
            for (self.forward.items) |f| f.as(gobject.Object).unref();
            self.forward.clearRetainingCapacity();
        } else if (!same) {
            self.current.as(gobject.Object).unref();
        }
        if (!same) self.current = @ptrCast(file.as(gobject.Object).ref());
        self.afterNavigate();
    }

    pub fn afterNavigate(self: *FilesWindow) void {
        self.folder.setFile(self.current);
        // A new folder starts without a search.
        self.syncing_search = true;
        self.search.as(gtk.Editable).setText("");
        self.syncing_search = false;
        self.applySearch();
        self.syncSearchWidgets();
        _ = self.selection.as(gtk.SelectionModel).unselectAll();
        self.rebuildCrumbs();
        self.path_stack.setVisibleChildName("crumbs");
        self.back_button.as(gtk.Widget).setSensitive(@intFromBool(self.back.items.len > 0));
        self.forward_button.as(gtk.Widget).setSensitive(@intFromBool(self.forward.items.len > 0));

        const name = self.current.getBasename();
        defer if (name) |n| glib.free(n);
        var buf: [512]u8 = undefined;
        const title = std.fmt.bufPrintSentinel(&buf, "{s}", .{if (name) |n| std.mem.span(n) else "Files"}, 0) catch "Files";
        self.window.as(gtk.Window).setTitle(title);
        if (self.tabs.items.len > self.active_tab) self.tabs.items[self.active_tab].label.setText(title);
        self.updateStatus();
    }

    pub fn goBack(self: *FilesWindow) void {
        const prev = self.back.pop() orelse return;
        self.forward.append(self.allocator, self.current) catch {};
        self.current = prev;
        self.afterNavigate();
    }

    pub fn goForward(self: *FilesWindow) void {
        const next = self.forward.pop() orelse return;
        self.back.append(self.allocator, self.current) catch {};
        self.current = next;
        self.afterNavigate();
    }

    pub fn goUp(self: *FilesWindow) void {
        // The top of an archive view goes to the folder the archive is in.
        if (self.current.getPath()) |p| {
            defer glib.free(p);
            if (archiveRoot(self.allocator, std.mem.span(p))) |ar| {
                defer ar.free(self.allocator);
                if (std.mem.eql(u8, ar.root, std.mem.span(p))) {
                    if (std.fs.path.dirname(ar.source)) |dir| {
                        const dz = self.allocator.dupeSentinel(u8, dir, 0) catch return;
                        defer self.allocator.free(dz);
                        const f = gio.File.newForPath(dz);
                        defer f.as(gobject.Object).unref();
                        return self.go(f, true);
                    }
                }
            }
        }
        const parent = self.current.getParent() orelse return;
        defer parent.as(gobject.Object).unref();
        self.go(parent, true);
    }

    /// What a person typed: spaces round it are not part of it, and ~ is the home folder.
    pub fn goPath(self: *FilesWindow, typed: []const u8) void {
        const home = std.mem.span(glib.getHomeDir());
        const expanded = pure.typedPath(self.allocator, typed, home) catch return;
        defer self.allocator.free(expanded);
        self.goLocation(expanded);
    }

    /// An exact location (a crumb, a sidebar place, a bookmark): used as it is.
    pub fn goLocation(self: *FilesWindow, path: []const u8) void {
        // ftp:, samba:, ssh: and friends connect to the server.
        if (pure.normalizeRemote(self.allocator, path) catch return) |uri| {
            defer self.allocator.free(uri);
            return self.connectTo(uri);
        }
        const pathz = self.allocator.dupeSentinel(u8, path, 0) catch return;
        defer self.allocator.free(pathz);
        const file = gio.File.newForCommandlineArg(pathz);
        defer file.as(gobject.Object).unref();
        if (isRemote(path)) return self.mountThenGo(file);
        const kind = file.queryFileType(.{}, null);
        if (self.archiveName(file) != null and kind == .regular) return self.openArchive(file, .here);
        // The path of a file is the folder that holds it: a folder is what is browsed.
        if (kind != .directory and kind != .unknown) {
            if (file.getParent()) |holder| {
                defer holder.as(gobject.Object).unref();
                return self.go(holder, true);
            }
        }
        self.go(file, true);
    }

    /// True for a full URI that is not on this machine's own filesystem.
    pub fn isRemote(location: []const u8) bool {
        const i = std.mem.indexOf(u8, location, "://") orelse return false;
        return !std.ascii.eqlIgnoreCase(location[0..i], "file");
    }

    /// Opens a server address (already normalised) after checking gvfs has the
    /// backend for it.
    pub fn connectTo(self: *FilesWindow, uri: []const u8) void {
        const scheme = pure.schemeOf(uri);
        if (!schemeSupported(scheme)) {
            const hint: [:0]const u8 = if (std.mem.eql(u8, scheme, "smb"))
                common.tr("Windows shares (smb://) need the gvfs SMB backend: install gvfs-smb (or gvfs-backends) and smbclient.")
            else
                common.tr("sftp:// and ftp:// need the gvfs network backends: install gvfs-backends (and openssh for sftp://).");
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot connect: backend not installed"), hint);
            return;
        }
        const uriz = self.allocator.dupeSentinel(u8, uri, 0) catch return;
        defer self.allocator.free(uriz);
        const file = gio.File.newForUri(uriz);
        defer file.as(gobject.Object).unref();
        self.mountThenGo(file);
    }

    /// Whether gvfs offers `scheme` (sftp, ftp, ftps, smb). Optional: without
    /// it the file manager still works on local folders.
    pub fn schemeSupported(scheme: []const u8) bool {
        const schemes = gio.Vfs.getDefault().getSupportedUriSchemes();
        var i: usize = 0;
        while (schemes[i]) |name| : (i += 1) {
            if (std.mem.eql(u8, std.mem.span(name), scheme)) return true;
        }
        return false;
    }

    /// Schemes gvfs uses for phones and cameras: MTP (Android), PTP (gphoto2), iOS (afc).
    pub fn isDeviceScheme(scheme: []const u8) bool {
        return std.mem.eql(u8, scheme, "mtp") or std.mem.eql(u8, scheme, "gphoto2") or std.mem.eql(u8, scheme, "afc");
    }

    pub fn deviceSupported() bool {
        return schemeSupported("mtp") or schemeSupported("gphoto2") or schemeSupported("afc");
    }

    /// Whether gvfs offers the sftp, ftp or smb backends. Optional: without it
    /// the file manager still works on local folders.
    pub fn remoteSupported() bool {
        return schemeSupported("sftp") or schemeSupported("ftp") or schemeSupported("smb");
    }

    const MountCtx = struct {
        window: *FilesWindow,
        file: *gio.File,
    };

    /// Mounts the server behind `file` (asking for a password when needed),
    /// then shows it. A location that is already mounted is shown at once.
    pub fn mountThenGo(self: *FilesWindow, file: *gio.File) void {
        if (!remoteSupported() and !deviceSupported()) {
            common.dialogs.showError(
                self.window.as(gtk.Window),
                common.tr("Remote locations need gvfs"),
                common.tr("Install gvfs (and gvfs-smb, gvfs-backends) to open sftp://, ftp:// and smb:// locations."),
            );
            return;
        }
        const ctx = std.heap.c_allocator.create(MountCtx) catch return;
        ctx.* = .{ .window = self, .file = @ptrCast(file.as(gobject.Object).ref()) };
        self.status.setText(common.tr("Connecting\u{2026}"));
        const operation = gtk.MountOperation.new(self.window.as(gtk.Window));
        defer operation.as(gobject.Object).unref();
        file.mountEnclosingVolume(.{}, operation.as(gio.MountOperation), null, onMounted, ctx);
    }

    pub fn onMounted(source: ?*gobject.Object, result: *gio.AsyncResult, raw: ?*anyopaque) callconv(.c) void {
        const ctx: *MountCtx = @ptrCast(@alignCast(raw.?));
        defer {
            ctx.file.as(gobject.Object).unref();
            std.heap.c_allocator.destroy(ctx);
        }
        const file: *gio.File = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        _ = file.mountEnclosingVolumeFinish(result, &err);
        // The window may have been closed while the server was being asked (a phone, a password).
        if (ctx.window.closing) {
            if (err) |e| e.free();
            return;
        }
        if (err) |e| {
            defer e.free();
            // Already mounted is not a failure.
            if (e.f_domain != gio.ioErrorQuark() or e.f_code != @backingInt(gio.IOErrorEnum.already_mounted)) {
                ctx.window.updateStatus();
                if (e.f_code != @backingInt(gio.IOErrorEnum.failed_handled)) {
                    var buf: [768]u8 = undefined;
                    const scheme = file.getUriScheme();
                    defer if (scheme) |sch| glib.free(sch);
                    const hint: []const u8 = if (scheme != null and isDeviceScheme(std.mem.span(scheme.?))) " " ++ "Unlock the phone and choose File transfer (MTP) in its USB notification, then try again." else "";
                    common.dialogs.showError(
                        ctx.window.window.as(gtk.Window),
                        common.tr("Could not connect"),
                        std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ std.mem.span(e.f_message orelse ""), hint }, 0) catch null,
                    );
                }
                return;
            }
        }
        ctx.window.rebuildSidebar();
        ctx.window.go(ctx.file, true);
    }

    /// "Connect to Server": asks for an address such as sftp://host/path.
    pub fn connectDialog(self: *FilesWindow) void {
        const window = gtk.Window.new();
        window.setTitle(common.tr("Connect to Server"));
        window.setTransientFor(self.window.as(gtk.Window));
        window.setModal(1);
        window.setDestroyWithParent(1);
        common.dialogs.closeOnEscape(window);
        window.setDefaultSize(420, -1);
        window.as(gtk.Widget).addCssClass("dkde");
        const box = gtk.Box.new(.vertical, 8);
        common.widgets.margins(box.as(gtk.Widget), 12);
        window.setChild(box.as(gtk.Widget));

        const heading = gtk.Label.new(common.tr("Server address, for example sftp://host/path, ftp://host or smb://host/share:"));
        heading.setXalign(0);
        heading.setWrap(1);
        box.append(heading.as(gtk.Widget));
        const entry = gtk.Entry.new();
        entry.setActivatesDefault(1);
        entry.as(gtk.Editable).setText("sftp://");
        entry.as(gtk.Editable).setPosition(-1);
        box.append(entry.as(gtk.Widget));
        const buttons = gtk.Box.new(.horizontal, 8);
        buttons.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
        const connect = gtk.Button.newWithLabel(common.tr("Connect"));
        connect.as(gtk.Widget).addCssClass("suggested-action");
        buttons.append(cancel.as(gtk.Widget));
        buttons.append(connect.as(gtk.Widget));
        box.append(buttons.as(gtk.Widget));
        window.setDefaultWidget(connect.as(gtk.Widget));

        const ctx = self.allocator.create(ConnectDlg) catch return window.destroy();
        ctx.* = .{ .window = self, .dialog = window, .entry = entry };
        _ = gtk.Button.signals.clicked.connect(cancel, *ConnectDlg, &ConnectDlg.onCancel, ctx, .{});
        _ = gtk.Button.signals.clicked.connect(connect, *ConnectDlg, &ConnectDlg.onConnect, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(window.as(gtk.Widget), *ConnectDlg, &ConnectDlg.onDestroy, ctx, .{});
        window.present();
    }

    const ConnectDlg = struct {
        window: *FilesWindow,
        dialog: *gtk.Window,
        entry: *gtk.Entry,

        fn onCancel(_: *gtk.Button, self: *ConnectDlg) callconv(.c) void {
            self.dialog.destroy();
        }

        fn onConnect(_: *gtk.Button, self: *ConnectDlg) callconv(.c) void {
            const text = std.mem.trim(u8, std.mem.span(self.entry.as(gtk.Editable).getText()), " \t");
            const window = self.window;
            const address = window.allocator.dupe(u8, text) catch return;
            defer window.allocator.free(address);
            self.dialog.destroy();
            if (address.len == 0) return;
            const is_server = isRemote(address) or blk: {
                const uri = pure.normalizeRemote(window.allocator, address) catch break :blk false;
                defer if (uri) |u| window.allocator.free(u);
                break :blk uri != null;
            };
            if (!is_server) return common.dialogs.showError(
                window.window.as(gtk.Window),
                common.tr("Not a server address"),
                common.tr("Start the address with sftp://, ftp:// or smb://."),
            );
            window.goPath(address);
        }

        fn onDestroy(_: *gtk.Widget, self: *ConnectDlg) callconv(.c) void {
            self.window.allocator.destroy(self);
        }
    };

    pub fn isInTrash(self: *const FilesWindow) bool {
        const path = self.current.getPath() orelse return false;
        defer glib.free(path);
        return trashcan.placeOf(self.trash_places.items, std.mem.span(path)) != null;
    }

    pub fn readTrashPlaces(self: *FilesWindow) void {
        const a = std.heap.c_allocator;
        trashcan.freePlaces(a, &self.trash_places);
        self.trash_places = .empty;
        const home = std.fmt.allocPrintSentinel(a, "{s}/Trash", .{std.mem.span(glib.getUserDataDir())}, 0) catch return;
        self.trash_places.append(a, .{ .dir = home }) catch return a.free(home);
        var contents: [*]u8 = undefined;
        var length: usize = 0;
        if (glib.fileGetContents("/proc/self/mountinfo", &contents, &length, null) == 0) return;
        defer glib.free(contents);
        const tops = pure.trashTops(a, contents[0..length]) catch return;
        defer {
            for (tops) |top| a.free(top);
            a.free(tops);
        }
        trashcan.volumePlaces(a, tops, std.c.getuid(), &self.trash_places) catch {};
    }

    /// The Trash's files folder. The Trash is made when it is first looked at, not only when
    /// something is first deleted: opening it must not fail on a fresh account.
    pub fn trashFilesDir(allocator: std.mem.Allocator) ![:0]u8 {
        const base = std.mem.span(glib.getUserDataDir());
        const files = try std.fmt.allocPrintSentinel(allocator, "{s}/Trash/files", .{base}, 0);
        common.fsio.makePath(files) catch {};
        if (std.fmt.allocPrint(allocator, "{s}/Trash/info", .{base})) |info| {
            defer allocator.free(info);
            common.fsio.makePath(info) catch {};
        } else |_| {}
        return files;
    }

    pub fn rebuildCrumbs(self: *FilesWindow) void {
        if (self.ownership_bar) |bar| {
            const shown = self.current.getPath();
            defer if (shown) |p| glib.free(p);
            bar.show(if (shown) |p| std.mem.span(p) else null);
        }
        common.widgets.clear(self.crumbs);
        for (self.crumb_ctxs.items) |ctx| {
            self.allocator.free(ctx.path);
            self.allocator.destroy(ctx);
        }
        self.crumb_ctxs.clearRetainingCapacity();

        const path_c = self.current.getPath() orelse {
            self.rebuildRemoteCrumbs();
            return;
        };
        defer glib.free(path_c);
        const path = std.mem.span(path_c);
        self.path_entry.as(gtk.Editable).setText(path_c);

        if (archiveRoot(self.allocator, path)) |ar| {
            defer ar.free(self.allocator);
            // Inside an archive: the archive's name is the first crumb, then its folders.
            const name = std.fs.path.basename(ar.source);
            const at_top = path.len == ar.root.len;
            const first = self.appendCrumb(name, ar.root, "package-x-generic-symbolic", at_top, true) orelse return;
            if (self.allocator.dupeSentinel(u8, ar.source, 0)) |tip| {
                defer self.allocator.free(tip);
                first.as(gtk.Widget).setTooltipText(tip);
            } else |_| {}
            var built: std.ArrayList(u8) = .empty;
            defer built.deinit(self.allocator);
            built.appendSlice(self.allocator, ar.root) catch return;
            var parts = std.mem.tokenizeScalar(u8, path[ar.root.len..], '/');
            while (parts.next()) |part| {
                built.append(self.allocator, '/') catch return;
                built.appendSlice(self.allocator, part) catch return;
                _ = self.appendCrumb(part, built.items, null, built.items.len == path.len, false);
            }
            return;
        }
        const list = pure.breadcrumbsHome(self.allocator, path, std.mem.span(glib.getHomeDir())) catch return;
        defer self.allocator.free(list);
        for (list, 0..) |crumb, i| {
            const is_root = std.mem.eql(u8, crumb.path, "/");
            const label: []const u8 = if (crumb.home) common.tr("Home") else if (is_root) "" else crumb.label;
            const icon: ?[:0]const u8 = if (crumb.home) "user-home-symbolic" else if (is_root) "drive-harddisk-symbolic" else null;
            const button = self.appendCrumb(label, crumb.path, icon, i + 1 == list.len, i == 0) orelse return;
            if (is_root) button.as(gtk.Widget).setTooltipText(common.tr("File System"));
            if (self.allocator.dupeSentinel(u8, crumb.path, 0)) |p| self.attachDrop(button.as(gtk.Widget), .{ .path = p }) else |_| {}
        }
    }

    /// Adds one crumb: a "/" separator unless it is the first, then a flat
    /// button that opens `target`. The current folder's crumb is bold and
    /// never shortened; others are shortened in the middle when long.
    pub fn appendCrumb(self: *FilesWindow, label: []const u8, target: []const u8, icon: ?[:0]const u8, current: bool, first: bool) ?*gtk.Button {
        if (!first) {
            const sep = gtk.Label.new("/");
            sep.as(gtk.Widget).addCssClass("crumb-sep");
            self.crumbs.append(sep.as(gtk.Widget));
        }
        const ctx = self.allocator.create(CrumbCtx) catch return null;
        ctx.* = .{ .window = self, .path = self.allocator.dupeSentinel(u8, target, 0) catch {
            self.allocator.destroy(ctx);
            return null;
        } };
        self.crumb_ctxs.append(self.allocator, ctx) catch return null;

        const content = gtk.Box.new(.horizontal, 4);
        if (icon) |name| content.append(gtk.Image.newFromIconName(name).as(gtk.Widget));
        if (label.len > 0) {
            const text = self.allocator.dupeSentinel(u8, label, 0) catch return null;
            defer self.allocator.free(text);
            const l = gtk.Label.new(text);
            if (!current) {
                // Long names are shortened in the middle, but no crumb
                // shrinks below its name (up to 18 characters): a long path
                // overflows and scrolls, instead of every crumb becoming "…".
                l.setEllipsize(.middle);
                l.setMaxWidthChars(18);
                l.setWidthChars(@intCast(@min(std.unicode.utf8CountCodepoints(label) catch label.len, 18)));
            }
            content.append(l.as(gtk.Widget));
        }
        const button = gtk.Button.new();
        button.setChild(content.as(gtk.Widget));
        button.as(gtk.Widget).addCssClass("crumb");
        if (current) button.as(gtk.Widget).addCssClass("current");
        _ = gtk.Button.signals.clicked.connect(button, *CrumbCtx, &onCrumbClicked, ctx, .{});
        self.crumbs.append(button.as(gtk.Widget));
        return button;
    }

    pub fn onPathBarEmptyClick(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, self: *FilesWindow) callconv(.c) void {
        self.path_stack.setVisibleChildName("entry");
        _ = self.path_entry.as(gtk.Widget).grabFocus();
    }

    pub fn onFolderMenuClicked(button: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        _ = self.selection.as(gtk.SelectionModel).unselectAll();
        const w = button.as(gtk.Widget);
        self.showContextMenu(w, @as(f64, @floatFromInt(w.getWidth())) / 2, @floatFromInt(w.getHeight()), false);
    }

    const RootAsk = struct { window: *FilesWindow, uri: []u8 };

    fn onRootName(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const ask: *RootAsk = @ptrCast(@alignCast(data.?));
        defer {
            std.heap.c_allocator.free(ask.uri);
            std.heap.c_allocator.destroy(ask);
        }
        const file: *gio.File = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const info = file.queryInfoFinish(result, &err);
        if (err) |e| e.free();
        const got = info orelse return;
        defer got.as(gobject.Object).unref();
        const self = ask.window;
        if (self.closing) return;
        // Still the server the cache stands for?
        if (!std.mem.eql(u8, self.root_cache_uri[0..self.root_cache_uri_len], ask.uri)) return;
        const shown = std.mem.span(got.getDisplayName());
        if (shown.len == 0 or shown.len >= self.root_cache_name.len) return;
        @memcpy(self.root_cache_name[0..shown.len], shown);
        self.root_cache_name[shown.len] = 0;
        // Draw the crumbs again with the name, unless the address is being typed (that would replace the text).
        const typing = std.mem.eql(u8, std.mem.span(self.path_stack.getVisibleChildName() orelse ""), "entry");
        if (typing or self.current.hasUriScheme("file") != 0) return;
        const cur = self.current.getUri();
        defer glib.free(cur);
        if (std.mem.startsWith(u8, std.mem.span(cur), ask.uri)) self.rebuildCrumbs();
    }

    /// Breadcrumbs for a location with no local path (a server): the server
    /// first, then each folder down to the current one.
    pub fn rebuildRemoteCrumbs(self: *FilesWindow) void {
        const uri_c = self.current.getUri();
        defer glib.free(uri_c);
        self.path_entry.as(gtk.Editable).setText(uri_c);

        var chain: std.ArrayList(*gio.File) = .empty;
        defer {
            for (chain.items) |f| f.as(gobject.Object).unref();
            chain.deinit(self.allocator);
        }
        var node: ?*gio.File = @ptrCast(self.current.as(gobject.Object).ref());
        while (node) |f| {
            chain.append(self.allocator, f) catch {
                f.as(gobject.Object).unref();
                return;
            };
            node = f.getParent();
        }
        var i = chain.items.len;
        while (i > 0) {
            i -= 1;
            const f = chain.items[i];
            const target = f.getUri();
            defer glib.free(target);

            const base = f.getBasename();
            defer if (base) |b| glib.free(b);
            // The root of a server has no useful basename: use the name gvfs
            // gives it ("Windows Network", "sftp as me on host"), else the URI.
            // Asked once per server: a dead one must not stop the window at every step.
            const root = i == chain.items.len - 1;
            var cached = root and std.mem.eql(u8, self.root_cache_uri[0..self.root_cache_uri_len], std.mem.span(target));
            // The server's name is asked in the background, once: until it answers (or when it never does) the
            // address stands in for it, so a dead server cannot hold the window at any step (R5-FIL-005).
            if (root and !cached) {
                const uri = std.mem.span(target);
                if (uri.len <= self.root_cache_uri.len and uri.len < self.root_cache_name.len) {
                    @memcpy(self.root_cache_uri[0..uri.len], uri);
                    self.root_cache_uri_len = uri.len;
                    @memcpy(self.root_cache_name[0..uri.len], uri);
                    self.root_cache_name[uri.len] = 0;
                    cached = true;
                    if (std.heap.c_allocator.create(RootAsk)) |ask| {
                        if (std.heap.c_allocator.dupe(u8, uri)) |copy| {
                            ask.* = .{ .window = self, .uri = copy };
                            f.queryInfoAsync("standard::display-name", .{}, glib.PRIORITY_DEFAULT, null, onRootName, ask);
                        } else |_| std.heap.c_allocator.destroy(ask);
                    } else |_| {}
                }
            }
            const name: [*:0]const u8 = if (cached) @ptrCast(&self.root_cache_name) else if (base == null or base.?[0] == '/') target else base.?;
            _ = self.appendCrumb(std.mem.span(name), std.mem.span(target), if (root) "folder-remote-symbolic" else null, i == 0, root);
        }
    }

    // ---- sidebar ---------------------------------------------------------

    pub fn rebuildSidebar(self: *FilesWindow) void {
        // Rows only: a menu open on the sidebar is a child of the list too, and cannot be removed as a row.
        while (self.sidebar.getRowAtIndex(0)) |row| self.sidebar.remove(row.as(gtk.Widget));
        for (self.sidebar_paths.items) |p| if (p) |s| self.allocator.free(s);
        self.sidebar_paths.clearRetainingCapacity();
        self.sidebar_bookmark.clearRetainingCapacity();

        self.addSidebarRow(common.tr("Home"), "user-home-symbolic", std.mem.span(glib.getHomeDir()), false);
        const dirs = [_]struct { [:0]const u8, [:0]const u8, glib.UserDirectory }{
            .{ "Desktop", "user-desktop-symbolic", .directory_desktop },
            .{ "Documents", "folder-documents-symbolic", .directory_documents },
            .{ "Downloads", "folder-download-symbolic", .directory_download },
            .{ "Music", "folder-music-symbolic", .directory_music },
            .{ "Pictures", "folder-pictures-symbolic", .directory_pictures },
            .{ "Videos", "folder-videos-symbolic", .directory_videos },
        };
        inline for (dirs) |d| {
            if (glib.getUserSpecialDir(d[2])) |path| {
                if (!std.mem.eql(u8, std.mem.span(path), std.mem.span(glib.getHomeDir())))
                    self.addSidebarRow(common.tr(d[0]), d[1], std.mem.span(path), false);
            }
        }
        if (trashFilesDir(self.allocator)) |trash| {
            defer self.allocator.free(trash);
            self.addSidebarRow(common.tr("Trash"), "user-trash-symbolic", trash, false);
        } else |_| {}
        self.readTrashPlaces();
        for (self.trash_places.items) |place| {
            const top = place.top orelse continue;
            if (!trashcan.holdsSomething(place)) continue;
            var label_buf: [256]u8 = undefined;
            const drive = std.fs.path.basename(top);
            const label = std.fmt.bufPrintSentinel(&label_buf, "Trash on {s}", .{if (drive.len > 0) drive else "/"}, 0) catch continue;
            var files_buf: [4096]u8 = undefined;
            const files = std.fmt.bufPrint(&files_buf, "{s}/files", .{place.dir}) catch continue;
            self.addSidebarRow(label, "user-trash-symbolic", files, false);
        }

        if (self.config.getStringList(self.allocator, "bookmarks", "paths") catch null) |list| {
            defer common.config.freeStringList(self.allocator, list);
            if (list.len > 0) self.addSidebarHeading(common.tr("Bookmarks"));
            const labels = self.config.getStringList(self.allocator, "bookmarks", "labels") catch null;
            defer if (labels) |l| common.config.freeStringList(self.allocator, l);
            for (list) |path| {
                const base = (if (labels) |l| pure.bookmarkLabel(@ptrCast(l), path) else null) orelse std.fs.path.basename(path);
                var buf: [256]u8 = undefined;
                const label = std.fmt.bufPrintSentinel(&buf, "{s}", .{pure.cutName(base, buf.len - 1)}, 0) catch continue;
                self.addSidebarRow(label, "folder-symbolic", path, true);
            }
        }

        // Servers connected through gvfs (and a way to connect to more), then phones and
        // cameras: mounted ones, and plugged-in ones that are not mounted yet.
        const remote_ok = remoteSupported();
        const device_ok = deviceSupported();
        if (remote_ok or device_ok) {
            const monitor = gio.VolumeMonitor.get();
            var heading_shown = false; // "Phones and cameras"
            var accounts_shown = false; // "Online accounts"
            if (remote_ok) {
                self.addSidebarHeading(common.tr("Network"));
                self.addSidebarRow(common.tr("Connect to Server\u{2026}"), "network-server-symbolic", connect_row, false);
            }
            const mounts = monitor.getMounts();
            defer mounts.free();
            var node: ?*glib.List = mounts;
            while (node) |n| : (node = n.f_next) {
                const mount: *gio.Mount = @ptrCast(@alignCast(n.f_data orelse continue));
                defer mount.as(gobject.Object).unref();
                const root = mount.getRoot();
                defer root.as(gobject.Object).unref();
                if (root.isNative() != 0) continue;
                const uri = root.getUri();
                defer glib.free(uri);
                const name = mount.getName();
                defer glib.free(name);
                const is_device = isDeviceScheme(pure.schemeOf(std.mem.span(uri)));
                if (is_device) continue; // listed below, after the servers
                if (!remote_ok) continue;
                self.addSidebarRow(std.mem.span(name), "folder-remote-symbolic", std.mem.span(uri), false);
            }
            // Phones and cameras that are mounted.
            const dev_mounts = monitor.getMounts();
            defer dev_mounts.free();
            var dnode: ?*glib.List = dev_mounts;
            while (dnode) |n| : (dnode = n.f_next) {
                const mount: *gio.Mount = @ptrCast(@alignCast(n.f_data orelse continue));
                defer mount.as(gobject.Object).unref();
                const root = mount.getRoot();
                defer root.as(gobject.Object).unref();
                const uri = root.getUri();
                defer glib.free(uri);
                if (!isDeviceScheme(pure.schemeOf(std.mem.span(uri)))) continue;
                const name = mount.getName();
                defer glib.free(name);
                if (!heading_shown) {
                    self.addSidebarHeading(common.tr("Phones and cameras"));
                    heading_shown = true;
                }
                self.addSidebarRowWith(std.mem.span(name), "phone-symbolic", std.mem.span(uri), false, .disconnect);
            }
            // Plugged in, not mounted: a click mounts it (the phone must be unlocked and set to file transfer).
            const volumes = monitor.getVolumes();
            defer volumes.free();
            var vnode: ?*glib.List = volumes;
            while (vnode) |n| : (vnode = n.f_next) {
                const volume: *gio.Volume = @ptrCast(@alignCast(n.f_data orelse continue));
                defer volume.as(gobject.Object).unref();
                const root = volume.getActivationRoot() orelse continue;
                defer root.as(gobject.Object).unref();
                if (root.isNative() != 0) continue;
                const uri = root.getUri();
                defer glib.free(uri);
                if (volume.getMount()) |m| {
                    m.as(gobject.Object).unref();
                    continue;
                }
                const is_device = isDeviceScheme(pure.schemeOf(std.mem.span(uri)));
                // Not a phone or camera: an account from Settings > Online accounts (gvfs's GOA monitor offers
                // each one that has files, such as Nextcloud, Google Drive or OneDrive). A click mounts it.
                if (!is_device) {
                    if (!remote_ok) continue;
                    const account = volume.getName();
                    defer glib.free(account);
                    if (!accounts_shown) {
                        self.addSidebarHeading(common.tr("Online accounts"));
                        accounts_shown = true;
                    }
                    self.addSidebarRow(std.mem.span(account), "folder-cloud-symbolic", std.mem.span(uri), false);
                    continue;
                }
                const name = volume.getName();
                defer glib.free(name);
                if (!heading_shown) {
                    self.addSidebarHeading(common.tr("Phones and cameras"));
                    heading_shown = true;
                }
                self.addSidebarRow(std.mem.span(name), "phone-symbolic", std.mem.span(uri), false);
            }
        }

        // Mounted filesystems, read straight from the kernel (no gvfs).
        if (readMountinfo(self.allocator)) |content| {
            defer self.allocator.free(content);
            if (pure.parseMountinfo(self.allocator, content)) |mounts| {
                defer pure.freeMounts(self.allocator, mounts);
                if (mounts.len > 0 or self.volumes.items.len > 0) self.addSidebarHeading(common.tr("Devices"));
                for (mounts) |m| {
                    const label = if (std.mem.eql(u8, m.mount_point, "/")) "File System" else std.fs.path.basename(m.mount_point);
                    var buf: [256]u8 = undefined;
                    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{label}, 0) catch continue;
                    self.addSidebarRowWith(z, "drive-harddisk-symbolic", m.mount_point, false, if (isRemovableMountPoint(m.mount_point)) .unmount else .none);
                }
                // Not mounted: a click mounts it.
                for (self.volumes.items) |v| {
                    var lbuf: [200]u8 = undefined;
                    const base = std.fs.path.basename(v.dev);
                    const text = if (v.label.len > 0)
                        std.fmt.bufPrintSentinel(&lbuf, "{s} ({s})", .{ pure.cutName(v.label, 120), base }, 0) catch continue
                    else
                        std.fmt.bufPrintSentinel(&lbuf, "{s} ({s})", .{ base, v.fstype }, 0) catch continue;
                    var pbuf: [160]u8 = undefined;
                    const target = std.fmt.bufPrint(&pbuf, "{s}{s}", .{ volume_prefix, v.dev }) catch continue;
                    self.addSidebarRow(text, if (v.removable) "drive-removable-media-symbolic" else "drive-harddisk-symbolic", target, false);
                }
            } else |_| {}
        } else |_| {}
    }

    pub fn readMountinfo(allocator: std.mem.Allocator) ![]u8 {
        var contents: [*]u8 = undefined;
        var length: usize = 0;
        if (glib.fileGetContents("/proc/self/mountinfo", &contents, &length, null) == 0) return error.Unreadable;
        defer glib.free(contents);
        return allocator.dupe(u8, contents[0..length]);
    }

    pub fn addSidebarRow(self: *FilesWindow, label: [:0]const u8, icon: [:0]const u8, path: []const u8, bookmark: bool) void {
        self.addSidebarRowWith(label, icon, path, bookmark, .none);
    }

    /// What the eject button of a mounted drive does.
    const Eject = enum { none, unmount, disconnect };

    /// Whether a mounted folder is one a person plugged in (the same places the context menu's Unmount is for).
    pub fn isRemovableMountPoint(path: []const u8) bool {
        return std.mem.startsWith(u8, path, "/media/") or std.mem.startsWith(u8, path, "/mnt/") or std.mem.startsWith(u8, path, "/run/media/");
    }

    pub fn addSidebarRowWith(self: *FilesWindow, label: [:0]const u8, icon: [:0]const u8, path: []const u8, bookmark: bool, eject: Eject) void {
        const target = self.allocator.dupeSentinel(u8, path, 0) catch return;
        self.sidebar_paths.append(self.allocator, target) catch return;
        self.sidebar_bookmark.append(self.allocator, bookmark) catch return;

        const row = gtk.Box.new(.horizontal, 8);
        row.append(gtk.Image.newFromIconName(icon).as(gtk.Widget));
        const text = gtk.Label.new(label);
        text.setXalign(0);
        // A drive's long name must not make the whole sidebar scroll sideways.
        text.setEllipsize(.end);
        text.as(gtk.Widget).setHexpand(1);
        row.as(gtk.Widget).setTooltipText(label);
        row.append(text.as(gtk.Widget));
        if (eject != .none) {
            // A mounted drive: the way out is next to its name. The path is the row's own (freed when the
            // sidebar is rebuilt, which also destroys this button).
            const button = gtk.Button.newFromIconName("media-eject-symbolic");
            button.setHasFrame(0);
            button.as(gtk.Widget).setValign(.center);
            button.as(gtk.Widget).setTooltipText(if (eject == .unmount) common.tr("Unmount") else common.tr("Disconnect"));
            button.as(gtk.Widget).addCssClass("flat");
            button.as(gobject.Object).setData("dkde-eject-path", target.ptr);
            button.as(gobject.Object).setData("dkde-eject-disconnect", if (eject == .disconnect) @as(?*anyopaque, @ptrFromInt(1)) else null);
            _ = gtk.Button.signals.clicked.connect(button, *FilesWindow, &onEjectButton, self, .{});
            row.append(button.as(gtk.Widget));
        }
        self.sidebar.append(row.as(gtk.Widget));
        // Only a place that is a folder can take a drop: not "Connect to Server" or a partition that is not mounted.
        if (std.mem.eql(u8, path, connect_row) or std.mem.startsWith(u8, path, volume_prefix)) return;
        if (path.len == 0 or (path[0] != '/' and std.mem.indexOf(u8, path, "://") == null)) return;
        if (self.allocator.dupeSentinel(u8, path, 0)) |p| self.attachDrop(row.as(gtk.Widget), .{ .path = p }) else |_| {}
    }

    pub fn onEjectButton(button: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        const object = button.as(gobject.Object);
        const path_ptr: [*:0]const u8 = @ptrCast(object.getData("dkde-eject-path") orelse return);
        const path = std.mem.span(path_ptr);
        if (object.getData("dkde-eject-disconnect") != null) self.ejectDevice(path) else self.unmountPath(path);
    }

    pub fn addSidebarHeading(self: *FilesWindow, label: [:0]const u8) void {
        self.sidebar_paths.append(self.allocator, null) catch return;
        self.sidebar_bookmark.append(self.allocator, false) catch return;
        const text = gtk.Label.new(label);
        text.setXalign(0);
        text.as(gtk.Widget).addCssClass("heading");
        text.as(gtk.Widget).setMarginTop(8);
        self.sidebar.append(text.as(gtk.Widget));
        if (self.sidebar.getRowAtIndex(@intCast(self.sidebar_paths.items.len - 1))) |row| {
            row.setSelectable(0);
            row.setActivatable(0);
        }
    }

    // ---- model callbacks -------------------------------------------------

    pub fn filterFunc(item: *gobject.Object, data: ?*anyopaque) callconv(.c) c_int {
        const find: *TabSearch = @ptrCast(@alignCast(data.?));
        // The search below a folder has already done the choosing.
        if (find.showing_results) return 1;
        const info: *gio.FileInfo = @ptrCast(item);
        if (!find.window.show_hidden and (info.getIsHidden() != 0 or info.getIsBackup() != 0)) return 0;
        const matcher = find.matcher orelse return 1;
        return @intFromBool(matcher.matches(info.getDisplayName()));
    }

    /// The sorter for one column: folders first, then the column's value.
    ///
    /// Built from GTK's own sorters so the sort model can compute a key per
    /// file once and compare keys, instead of calling back into us (and
    /// looking attributes up) for every comparison. With a callback, adding a
    /// batch of files to a 20 000 file folder re-sorted it in about 0.3 s.
    pub fn columnSorter(kind: Column) *gtk.Sorter {
        const sorter = gtk.MultiSorter.new();
        sorter.append(gtk.NumericSorter.new(expr(gobject.ext.types.int, &keyIsFile)).as(gtk.Sorter));
        sorter.append(switch (kind) {
            .name => blk: {
                const by_name = gtk.StringSorter.new(expr(gobject.ext.types.string, &keyName));
                // Numbers in names sort by value: "img_2" before "img_10".
                by_name.setCollation(.filename);
                break :blk by_name.as(gtk.Sorter);
            },
            .size => gtk.NumericSorter.new(expr(gobject.ext.types.int64, &keySize)).as(gtk.Sorter),
            .kind => gtk.StringSorter.new(expr(gobject.ext.types.string, &keyType)).as(gtk.Sorter),
            .modified => gtk.NumericSorter.new(expr(gobject.ext.types.uint64, &keyModified)).as(gtk.Sorter),
        });
        return sorter.as(gtk.Sorter);
    }

    /// The column view turns the whole column sorter round for a descending sort, so the folders-first
    /// key must itself be turned the other way for the folders to stay first. Each column's first
    /// sorter follows the direction its column is sorted in.
    pub fn keepFoldersFirst(view: *gtk.ColumnView) void {
        const sorter = view.getSorter() orelse return;
        const view_sorter: *gtk.ColumnViewSorter = @ptrCast(@alignCast(sorter));
        const primary = view_sorter.getPrimarySortColumn();
        const descending = view_sorter.getPrimarySortOrder() == .descending;
        const list = view.getColumns();
        var i: u32 = 0;
        while (i < list.getNItems()) : (i += 1) {
            const item: *gobject.Object = @ptrCast(@alignCast(list.getItem(i) orelse continue));
            defer item.unref();
            const column: *gtk.ColumnViewColumn = @ptrCast(item);
            const column_sorter = column.getSorter() orelse continue;
            // Only the columns made by columnSorter: a multi sorter whose first one is the folders key.
            if (gobject.typeCheckInstanceIsA(@ptrCast(column_sorter), gtk.MultiSorter.getGObjectType()) == 0) continue;
            const first_item: *gobject.Object = @ptrCast(@alignCast(@as(*gio.ListModel, @ptrCast(column_sorter)).getItem(0) orelse continue));
            defer first_item.unref();
            const folders: *gtk.NumericSorter = @ptrCast(first_item);
            const want: gtk.SortType = if (descending and primary != null and primary.? == column) .descending else .ascending;
            if (folders.getSortOrder() != want) folders.setSortOrder(want);
        }
    }

    pub fn onViewSorterChanged(_: *gtk.Sorter, _: gtk.SorterChange, view: *gtk.ColumnView) callconv(.c) void {
        keepFoldersFirst(view);
    }

    /// An expression whose value is `func(file_info)`.
    pub fn expr(value_type: gobject.Type, func: *const anyopaque) *gtk.Expression {
        return gtk.CClosureExpression.new(value_type, null, 0, &[_]*gtk.Expression{}, @ptrCast(@alignCast(func)), null, null).as(gtk.Expression);
    }

    // Sort keys. Strings are returned newly allocated: the closure takes them.
    pub fn keyIsFile(info: *gio.FileInfo, _: ?*anyopaque) callconv(.c) c_int {
        return @intFromBool(info.getFileType() != .directory);
    }

    pub fn keyName(info: *gio.FileInfo, _: ?*anyopaque) callconv(.c) ?[*:0]u8 {
        return glib.strdup(info.getDisplayName());
    }

    pub fn keySize(info: *gio.FileInfo, _: ?*anyopaque) callconv(.c) i64 {
        return info.getSize();
    }

    pub fn keyType(info: *gio.FileInfo, _: ?*anyopaque) callconv(.c) ?[*:0]u8 {
        return glib.strdup(info.getContentType() orelse "");
    }

    pub fn keyModified(info: *gio.FileInfo, _: ?*anyopaque) callconv(.c) u64 {
        return info.getAttributeUint64("time::modified");
    }

    pub fn fileOf(info: *gio.FileInfo) ?*gio.File {
        const obj = info.getAttributeObject("standard::file") orelse return null;
        return @ptrCast(obj);
    }

    // ---- cells -----------------------------------------------------------

    pub fn onCellSetup(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *FilesWindow) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const box = gtk.Box.new(.horizontal, 8);
        const icon = gtk.Image.new();
        icon.setPixelSize(pure.zoomed(20, self.zoom));
        const label = gtk.Label.new(null);
        label.setXalign(0);
        label.setEllipsize(.end);
        box.append(icon.as(gtk.Widget));
        box.append(label.as(gtk.Widget));
        item.setChild(box.as(gtk.Widget));
        self.attachItemMenu(box.as(gtk.Widget), item);
        self.attachDrag(box.as(gtk.Widget), item);
        self.attachDrop(box.as(gtk.Widget), .{ .item = item });
    }

    pub fn onCellBind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, column: *Column) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const info: *gio.FileInfo = @ptrCast(item.getItem() orelse return);
        const box: *gtk.Box = @ptrCast(item.getChild().?);
        const icon: *gtk.Image = @ptrCast(box.as(gtk.Widget).getFirstChild().?);
        const label: *gtk.Label = @ptrCast(icon.as(gtk.Widget).getNextSibling().?);

        var buf: [256]u8 = undefined;
        switch (column.*) {
            .name => {
                setLocationTooltip(box.as(gtk.Widget), info);
                icon.as(gtk.Widget).setVisible(1);
                if (info.getIcon()) |gicon| icon.setFromGicon(gicon) else icon.setFromIconName("text-x-generic");
                setNameLabel(label, info);
                trackCell(item);
            },
            .size => {
                icon.as(gtk.Widget).setVisible(0);
                const is_dir = info.getFileType() == .directory;
                var size_buf: [64]u8 = undefined;
                const text = if (is_dir) "" else pure.formatSize(&size_buf, @intCast(@max(info.getSize(), 0)));
                label.setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{text}, 0) catch "");
            },
            .kind => {
                icon.as(gtk.Widget).setVisible(0);
                if (info.getContentType()) |ct| {
                    const description = gio.contentTypeGetDescription(ct);
                    defer glib.free(description);
                    label.setText(description);
                } else label.setText("");
            },
            .modified => {
                icon.as(gtk.Widget).setVisible(0);
                if (info.getModificationDateTime()) |utc| {
                    defer utc.unref();
                    // GIO gives the time in UTC; people read their own clock.
                    const dt = utc.toLocal() orelse utc;
                    defer if (dt != utc) dt.unref();
                    if (dt.format("%x %H:%M")) |text| {
                        defer glib.free(text);
                        label.setText(text);
                    }
                } else label.setText("");
            },
        }
    }

    pub fn onGridSetup(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *FilesWindow) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const mode = self.view_mode;
        const row = mode == .small or mode == .list;
        const box = gtk.Box.new(if (row) .horizontal else .vertical, if (row) 6 else 4);
        const width: i32 = switch (mode) {
            .small => 190,
            .list => -1,
            .large => 132,
            else => 96,
        };
        // Only the picture grows with the zoom; a column of names keeps its width, a grid cell grows with it.
        box.as(gtk.Widget).setSizeRequest(if (width < 0 or mode == .small) width else pure.zoomed(width, self.zoom), -1);
        const icon = gtk.Image.new();
        icon.setPixelSize(pure.zoomed(switch (mode) {
            .small, .list => 16,
            .large => 96,
            else => 48,
        }, self.zoom));
        const label = gtk.Label.new(null);
        if (row) {
            label.setEllipsize(.end);
            label.setXalign(0);
            label.setMaxWidthChars(if (mode == .list) 60 else 22);
            box.as(gtk.Widget).setMarginTop(2);
            box.as(gtk.Widget).setMarginBottom(2);
            box.as(gtk.Widget).setMarginStart(4);
        } else {
            // File names are often one long word: break them anywhere, over up to three lines.
            label.setEllipsize(.end);
            label.setMaxWidthChars(if (mode == .large) 16 else 12);
            label.setWrap(1);
            label.setWrapMode(.word_char);
            label.setLines(3);
            label.setJustify(.center);
        }
        box.append(icon.as(gtk.Widget));
        box.append(label.as(gtk.Widget));
        item.setChild(box.as(gtk.Widget));
        self.attachItemMenu(box.as(gtk.Widget), item);
        self.attachDrag(box.as(gtk.Widget), item);
        self.attachDrop(box.as(gtk.Widget), .{ .item = item });
    }

    pub fn onGridBind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *FilesWindow) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const info: *gio.FileInfo = @ptrCast(item.getItem() orelse return);
        const box: *gtk.Box = @ptrCast(item.getChild().?);
        const icon: *gtk.Image = @ptrCast(box.as(gtk.Widget).getFirstChild().?);
        const label: *gtk.Label = @ptrCast(icon.as(gtk.Widget).getNextSibling().?);
        if (info.getIcon()) |gicon| icon.setFromGicon(gicon) else icon.setFromIconName("text-x-generic");
        // A picture's own thumbnail replaces the icon once it is ready; not for the small icon sizes.
        if (self.thumbs) |t| if (icon.getPixelSize() >= 32) if (fileOf(info)) |file| t.bind(file, info, icon, icon.getPixelSize());
        setLocationTooltip(box.as(gtk.Widget), info);
        setNameLabel(label, info);
        trackCell(item);
    }

    /// The folder a search result is in, relative to the one searched; null in
    /// a folder's own list.
    pub fn locationOf(info: *gio.FileInfo) ?[*:0]const u8 {
        if (info.hasAttribute(search_mod.location_attribute) == 0) return null;
        return info.getAttributeString(search_mod.location_attribute);
    }

    /// In icon views the name's tooltip says where a search result is.
    pub fn setLocationTooltip(widget: *gtk.Widget, info: *gio.FileInfo) void {
        const location = locationOf(info) orelse return widget.setTooltipText(null);
        if (std.mem.span(location).len == 0) return widget.setTooltipText(null);
        const revealed = pure.revealBidi(std.heap.c_allocator, std.mem.span(location)) catch null;
        defer if (revealed) |r| std.heap.c_allocator.free(r);
        const shown: [*:0]const u8 = if (revealed) |r| r.ptr else location;
        widget.setTooltipText(shown);
    }

    pub fn onLocationBind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, _: *FilesWindow) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const info: *gio.FileInfo = @ptrCast(item.getItem() orelse return);
        const box: *gtk.Box = @ptrCast(item.getChild().?);
        const icon: *gtk.Image = @ptrCast(box.as(gtk.Widget).getFirstChild().?);
        const label: *gtk.Label = @ptrCast(icon.as(gtk.Widget).getNextSibling().?);
        icon.as(gtk.Widget).setVisible(0);
        label.setEllipsize(.middle);
        const location = locationOf(info) orelse return label.setText("");
        const text: [*:0]const u8 = if (std.mem.span(location).len == 0) common.tr("This folder").ptr else location;
        const revealed = pure.revealBidi(std.heap.c_allocator, std.mem.span(text)) catch null;
        defer if (revealed) |r| std.heap.c_allocator.free(r);
        const shown: [*:0]const u8 = if (revealed) |r| r.ptr else text;
        label.setText(shown);
        setLocationTooltip(box.as(gtk.Widget), info);
    }

    /// Shows a file's name; hidden text-direction characters (which can make
    /// "x\u{202E}gnp.exe" look like "xexe.png") are spelled out and explained.
    pub fn setNameLabel(label: *gtk.Label, info: *gio.FileInfo) void {
        const name = info.getDisplayName();
        const revealed = pure.revealBidi(std.heap.c_allocator, std.mem.span(name)) catch null;
        if (revealed) |r| {
            defer std.heap.c_allocator.free(r);
            label.setText(r);
            label.as(gtk.Widget).setTooltipText(common.tr("This name contains hidden characters that change the direction of the text, a trick used to disguise the real file type."));
        } else {
            label.setText(name);
            label.as(gtk.Widget).setTooltipText(null);
        }
    }

    /// Right-click on a cell selects its row (unless already selected) and
    /// opens the context menu there.
    pub fn attachItemMenu(self: *FilesWindow, widget: *gtk.Widget, item: *gtk.ListItem) void {
        const click = gtk.GestureClick.new();
        click.as(gtk.GestureSingle).setButton(3);
        const ctx = self.allocator.create(ItemMenuCtx) catch return;
        ctx.* = .{ .window = self, .item = item };
        _ = gtk.GestureClick.signals.pressed.connect(click, *ItemMenuCtx, &onItemRightClick, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(widget, *ItemMenuCtx, &onItemMenuDestroy, ctx, .{});
        widget.addController(click.as(gtk.EventController));
    }

    pub const ItemMenuCtx = struct { window: *FilesWindow, item: *gtk.ListItem };

    pub fn onItemMenuDestroy(_: *gtk.Widget, ctx: *ItemMenuCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    pub fn onItemRightClick(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, ctx: *ItemMenuCtx) callconv(.c) void {
        const self = ctx.window;
        const position = ctx.item.getPosition();
        log.debug("right-click on item {d}", .{position});
        const model = self.selection.as(gtk.SelectionModel);
        if (model.isSelected(position) == 0) _ = model.selectItem(position, 1);
        self.menu_handled = true;
        self.showContextMenu(gesture.as(gtk.EventController).getWidget() orelse return, x, y, true);
    }

    pub fn onBackgroundRightClick(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *FilesWindow) callconv(.c) void {
        if (self.menu_handled) {
            self.menu_handled = false;
            return;
        }
        _ = self.selection.as(gtk.SelectionModel).unselectAll();
        self.showContextMenu(gesture.as(gtk.EventController).getWidget() orelse return, x, y, false);
    }

    // ---- selection -------------------------------------------------------

    /// Selected files, each with its own reference. Free with `freeFiles`.
    pub fn selectedFiles(self: *FilesWindow) !std.ArrayList(*gio.File) {
        var out: std.ArrayList(*gio.File) = .empty;
        errdefer freeFiles(self.allocator, &out);
        const bits = self.selection.as(gtk.SelectionModel).getSelection();
        defer bits.unref();
        const n: usize = @intCast(bits.getSize());
        const model = self.selection.as(gio.ListModel);
        for (0..n) |i| {
            const pos = bits.getNth(@intCast(i));
            const obj: *gobject.Object = @ptrCast(@alignCast(model.getItem(pos) orelse continue));
            defer obj.unref();
            const info: *gio.FileInfo = @ptrCast(obj);
            const file = fileOf(info) orelse continue;
            try out.append(self.allocator, @ptrCast(file.as(gobject.Object).ref()));
        }
        try ops.dropNested(self.allocator, &out);
        return out;
    }

    /// What the list already knows of the one selected item (the caller unrefs it): asking a server again
    /// for it could freeze the window.
    pub fn singleSelectedInfo(self: *FilesWindow) ?*gio.FileInfo {
        const bits = self.selection.as(gtk.SelectionModel).getSelection();
        defer bits.unref();
        if (bits.getSize() != 1) return null;
        const model = self.selection.as(gio.ListModel);
        const obj: *gobject.Object = @ptrCast(@alignCast(model.getItem(bits.getNth(0)) orelse return null));
        return @ptrCast(obj);
    }

    pub fn freeFiles(allocator: std.mem.Allocator, list: *std.ArrayList(*gio.File)) void {
        for (list.items) |f| f.as(gobject.Object).unref();
        list.deinit(allocator);
    }

    pub fn updateStatus(self: *FilesWindow) void {
        const model = self.selection.as(gio.ListModel);
        const total = model.getNItems();
        const bits = self.selection.as(gtk.SelectionModel).getSelection();
        defer bits.unref();
        const selected = bits.getSize();
        const find = self.find;
        self.stop_button.as(gtk.Widget).setVisible(@intFromBool(find.showing_results and find.results.running));
        if (find.showing_results) return self.searchStatus(total, selected);
        var buf: [128]u8 = undefined;
        const text = if (selected > 0)
            std.fmt.bufPrintSentinel(&buf, "{d} of {d} selected", .{ selected, total }, 0) catch ""
        else
            std.fmt.bufPrintSentinel(&buf, "{d} {s}", .{ total, if (total == 1) "item" else "items" }, 0) catch "";
        if (self.current.getPath()) |p| {
            defer glib.free(p);
            if (archiveRoot(self.allocator, std.mem.span(p))) |ar| {
                ar.free(self.allocator);
                var abuf: [192]u8 = undefined;
                self.status.setText(std.fmt.bufPrintSentinel(&abuf, "{s}  \u{2014}  {s}", .{ text, common.tr("Archive (a copy): changes are not saved. Extract to keep files.") }, 0) catch text);
                return;
            }
        }
        var with_free: [192]u8 = undefined;
        if (self.free_bytes) |free_bytes| {
            var size_buf: [32]u8 = undefined;
            self.status.setText(std.fmt.bufPrintSentinel(&with_free, "{s}  \u{2014}  {s} free", .{ text, pure.formatSize(&size_buf, free_bytes) }, 0) catch text);
            return;
        }
        self.status.setText(text);
    }

    const FreeAsk = struct { guard: *common.proc.Guard(FilesWindow), generation: u32 };

    /// Asks, without waiting, how much room the open folder's drive has, and shows it in the status bar.
    pub fn refreshFreeSpace(self: *FilesWindow) void {
        self.free_generation +%= 1;
        self.free_bytes = null; // the old number belongs to the old folder
        const ask = std.heap.c_allocator.create(FreeAsk) catch return;
        ask.* = .{ .guard = self.proc_guard, .generation = self.free_generation };
        self.proc_guard.hold();
        self.current.queryFilesystemInfoAsync("filesystem::free", glib.PRIORITY_DEFAULT, null, onFreeSpace, ask);
    }

    pub fn onFreeSpace(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const ask: *FreeAsk = @ptrCast(@alignCast(data.?));
        defer {
            ask.guard.release();
            std.heap.c_allocator.destroy(ask);
        }
        const file: *gio.File = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        const info = file.queryFilesystemInfoFinish(result, &err) orelse {
            if (err) |e| e.free(); // a server that cannot say: the bar just shows no number
            return;
        };
        defer info.as(gobject.Object).unref();
        if (ask.guard.dead) return;
        const self = ask.guard.page;
        // An answer for a folder that is no longer open is dropped.
        if (ask.generation != self.free_generation) return;
        if (info.hasAttribute("filesystem::free") == 0) return;
        self.free_bytes = info.getAttributeUint64("filesystem::free");
        self.updateStatus();
    }

    pub fn searchStatus(self: *FilesWindow, total: c_uint, selected: u64) void {
        const results = self.find.results;
        var buf: [512]u8 = undefined;
        var text: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
        // What does not fit is cut off.
        writeSearchStatus(&text, results, total, selected) catch {};
        const len = text.end;
        buf[len] = 0;
        self.status.setText(buf[0..len :0]);
    }

    pub fn writeSearchStatus(text: *std.Io.Writer, results: *const search_mod.Results, total: c_uint, selected: u64) std.Io.Writer.Error!void {
        if (results.err) |e| return text.print("Cannot search this folder: {s}", .{std.mem.span(e.f_message orelse "")});
        if (selected > 0) try text.print("{d} of ", .{selected});
        try text.print("{d} {s}", .{ total, if (selected > 0) "selected" else "found" });
        if (results.running) try text.writeAll("  \u{2014}  searching\u{2026}");
        if (results.stopped) try text.writeAll("  \u{2014}  stopped before the end");
        if (results.truncated) try text.print("  \u{2014}  only the first {d} matches; type more to narrow the search", .{results.limit});
        if (results.unreadable > 0) try text.print("  \u{2014}  {d} {s} could not be read", .{ results.unreadable, if (results.unreadable == 1) "folder" else "folders" });
    }

    /// When a folder finishes loading with an error (no permission, gone,
    /// server dropped), says so instead of showing an empty folder.
    /// Files arrive in batches in no particular order. GTK keeps the item at
    /// the top of the view in place as others sort in above it, so a folder
    /// would open scrolled into its middle; a view at the top stays there.
    pub fn onFolderChanging(data: *anyopaque, folder: *folder_model.Folder, done: bool) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data));
        if (folder != self.folder or self.find.showing_results) return;
        self.keepAtTop(done);
        self.keepSelection(folder, done);
    }

    /// A file that is written to is a new item in the list, which drops it from the selection: the names
    /// selected before the change are selected again after it.
    pub fn keepSelection(self: *FilesWindow, folder: *folder_model.Folder, done: bool) void {
        const a = self.allocator;
        if (!done) {
            for (self.kept_names.items) |n| a.free(n);
            self.kept_names.clearRetainingCapacity();
            const bits = self.selection.as(gtk.SelectionModel).getSelection();
            defer bits.unref();
            const n = bits.getSize();
            if (n == 0 or n > 2000) return;
            const model = self.selection.as(gio.ListModel);
            for (0..@intCast(n)) |i| {
                const obj: *gobject.Object = @ptrCast(@alignCast(model.getItem(bits.getNth(@intCast(i))) orelse continue));
                defer obj.unref();
                const info: *gio.FileInfo = @ptrCast(obj);
                const name = a.dupe(u8, std.mem.span(info.getName())) catch continue;
                self.kept_names.append(a, name) catch a.free(name);
            }
            return;
        }
        defer {
            for (self.kept_names.items) |n| a.free(n);
            self.kept_names.clearRetainingCapacity();
            folder.replaced = false;
        }
        if (!folder.replaced or self.kept_names.items.len == 0) return;
        var wanted: std.StringHashMapUnmanaged(void) = .empty;
        defer wanted.deinit(a);
        for (self.kept_names.items) |n| wanted.put(a, n, {}) catch return;
        const model = self.selection.as(gio.ListModel);
        const total = model.getNItems();
        var pos: c_uint = 0;
        while (pos < total) : (pos += 1) {
            const obj: *gobject.Object = @ptrCast(@alignCast(model.getItem(pos) orelse continue));
            defer obj.unref();
            const info: *gio.FileInfo = @ptrCast(obj);
            if (wanted.contains(std.mem.span(info.getName()))) _ = self.selection.as(gtk.SelectionModel).selectItem(pos, 0);
        }
    }

    pub fn keepAtTop(self: *FilesWindow, done: bool) void {
        const scroller = if (self.view_mode == .details) self.scroller_list else self.scroller_grid;
        if (!done) {
            self.was_at_top = scroller.getVadjustment().getValue() < 1;
            return;
        }
        if (!self.was_at_top or self.selection.as(gio.ListModel).getNItems() == 0) return;
        self.column_view.scrollTo(0, null, .{}, null);
        self.grid_view.scrollTo(0, .{}, null);
    }

    pub fn onFolderLoaded(data: *anyopaque, folder: *folder_model.Folder) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data));
        const err = folder.err orelse {
            if (folder == self.folder) {
                self.revealIn(folder);
                self.refreshFreeSpace();
            }
            return;
        };
        // Only the tab being looked at reports.
        if (folder != self.folder) return;
        const message = std.mem.span(err.f_message orelse "");
        var status_buf: [512]u8 = undefined;
        self.status.setText(std.fmt.bufPrintSentinel(&status_buf, "Cannot show this folder: {s}", .{message}, 0) catch "");
        var detail_buf: [512]u8 = undefined;
        const denied = err.f_domain == gio.ioErrorQuark() and err.f_code == @backingInt(gio.IOErrorEnum.permission_denied);
        const detail = if (denied)
            common.tr("You do not have permission to view the contents of this folder.")
        else
            std.fmt.bufPrintSentinel(&detail_buf, "{s}", .{message}, 0) catch "";
        common.dialogs.showError(self.window.as(gtk.Window), common.tr("This folder could not be displayed"), detail);
    }

    // ---- file actions ----------------------------------------------------

    pub fn openSelected(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        if (files.items.len == 1) {
            if (self.isDirectory(files.items[0])) return self.go(files.items[0], true);
        }
        for (files.items) |f| self.openFile(f);
    }

    pub fn isDirectory(self: *FilesWindow, file: *gio.File) bool {
        // The list knows the type of what is in it: a server is not asked again.
        if (self.typeInList(file)) |t| return t == .directory;
        // Not in the list: a local file answers at once. A server is not asked on this thread
        // (`dropBookmarks` asks it in the background).
        if (file.isNative() == 0) return false;
        const info = file.queryInfo("standard::type", .{}, null, null) orelse return false;
        defer info.as(gobject.Object).unref();
        return info.getFileType() == .directory;
    }

    /// The type of `file` if it is one of the selected items of the list.
    pub fn typeInList(self: *FilesWindow, file: *gio.File) ?gio.FileType {
        const info = self.infoInList(file) orelse return null;
        defer info.as(gobject.Object).unref();
        return info.getFileType();
    }

    /// What the list holds for `file` if it is one of the selected items (the caller unrefs it). Never asks
    /// the file: a server could keep the window waiting (R5-FIL-005).
    pub fn infoInList(self: *FilesWindow, file: *gio.File) ?*gio.FileInfo {
        const bits = self.selection.as(gtk.SelectionModel).getSelection();
        defer bits.unref();
        const model = self.selection.as(gio.ListModel);
        const n: usize = @intCast(bits.getSize());
        for (0..n) |i| {
            const obj: *gobject.Object = @ptrCast(@alignCast(model.getItem(bits.getNth(@intCast(i))) orelse continue));
            const info: *gio.FileInfo = @ptrCast(obj);
            const f = fileOf(info) orelse {
                obj.unref();
                continue;
            };
            if (f.equal(file) != 0) return info;
            obj.unref();
        }
        return null;
    }

    pub fn openFile(self: *FilesWindow, file: *gio.File) void {
        if (self.archiveName(file) != null) return self.openArchive(file, .here);
        const uri = file.getUri();
        defer glib.free(uri);
        var err: ?*glib.Error = null;
        const hush = common.appinfo.Hush.begin();
        const started = gio.AppInfo.launchDefaultForUri(uri, null, &err);
        hush.end();
        if (started == 0) {
            const message = if (err) |e| e.f_message orelse "unknown error" else "unknown error";
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot open this file"), std.mem.span(message));
            if (err) |e| e.free();
        }
    }

    pub fn openWith(self: *FilesWindow, file: *gio.File, app: *gio.AppInfo) void {
        _ = self;
        var list = glib.List{ .f_data = file, .f_next = null, .f_prev = null };
        var err: ?*glib.Error = null;
        // launch() takes files, not URIs.
        const hush = common.appinfo.Hush.begin();
        _ = app.launch(&list, null, &err);
        hush.end();
        if (err) |e| e.free();
    }

    /// Puts the selected files on the system clipboard, so they can be pasted
    /// into another window or another program.
    pub fn copySelection(self: *FilesWindow, cut: bool) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        if (files.items.len == 0) return;

        var uris: std.ArrayList([]const u8) = .empty;
        defer {
            for (uris.items) |u| glib.free(@constCast(u.ptr));
            uris.deinit(self.allocator);
        }
        var paths: std.ArrayList(u8) = .empty;
        defer paths.deinit(self.allocator);
        for (files.items) |f| {
            uris.append(self.allocator, std.mem.span(f.getUri())) catch return;
            if (paths.items.len > 0) paths.append(self.allocator, '\n') catch return;
            if (f.getPath()) |p| {
                defer glib.free(p);
                paths.appendSlice(self.allocator, std.mem.span(p)) catch return;
            } else paths.appendSlice(self.allocator, uris.items[uris.items.len - 1]) catch return;
        }
        // Text slots must be UTF-8; the URI formats are percent-encoded already.
        @import("bulk.zig").scrubUtf8(paths.items);
        const gnome = clipboard.gnomeText(self.allocator, cut, uris.items) catch return;
        defer self.allocator.free(gnome);
        const list = clipboard.uriListText(self.allocator, uris.items) catch return;
        defer self.allocator.free(list);

        var providers = [_]*gdk.ContentProvider{
            gdk.ContentProvider.newForBytes(clipboard.gnome_mime, glib.Bytes.new(gnome.ptr, gnome.len)),
            gdk.ContentProvider.newForBytes(clipboard.uri_list_mime, glib.Bytes.new(list.ptr, list.len)),
            // Pasting into a text field gives the paths.
            gdk.ContentProvider.newForBytes("text/plain;charset=utf-8", glib.Bytes.new(paths.items.ptr, paths.items.len)),
        };
        const union_provider = gdk.ContentProvider.newUnion(&providers, providers.len);
        _ = self.window.as(gtk.Widget).getClipboard().setContent(union_provider);
    }

    /// True when the clipboard holds files.
    pub fn clipboardHasFiles(self: *FilesWindow) bool {
        const formats = self.window.as(gtk.Widget).getClipboard().getFormats();
        return formats.containMimeType(clipboard.gnome_mime) != 0 or formats.containMimeType(clipboard.uri_list_mime) != 0;
    }

    pub fn paste(self: *FilesWindow) void {
        if (!self.clipboardHasFiles()) return;
        const mimes = [_]?[*:0]const u8{ clipboard.gnome_mime, clipboard.uri_list_mime, null };
        self.window.as(gtk.Widget).getClipboard().readAsync(@ptrCast(@constCast(&mimes)), glib.PRIORITY_DEFAULT, null, onClipboardRead, self);
    }

    pub fn onClipboardRead(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data.?));
        const cb: *gdk.Clipboard = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        var mime: [*:0]const u8 = undefined;
        const stream = cb.readFinish(result, &mime, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer stream.as(gobject.Object).unref();
        if (self.closing) return;

        // Read without blocking: when the files were copied in this program,
        // GTK writes them into the stream from this same main loop, so a
        // blocking read here would wait forever.
        const ctx = std.heap.c_allocator.create(PasteRead) catch return;
        ctx.* = .{ .window = self, .clipboard = cb, .sink = gio.MemoryOutputStream.newResizable() };
        ctx.sink.as(gio.OutputStream).spliceAsync(stream, .{ .close_source = true, .close_target = true }, glib.PRIORITY_DEFAULT, null, onPasteRead, ctx);
    }

    const PasteRead = struct {
        window: *FilesWindow,
        clipboard: *gdk.Clipboard,
        sink: *gio.MemoryOutputStream,
    };

    pub fn onPasteRead(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const ctx: *PasteRead = @ptrCast(@alignCast(data.?));
        defer {
            ctx.sink.as(gobject.Object).unref();
            std.heap.c_allocator.destroy(ctx);
        }
        var err: ?*glib.Error = null;
        if (ctx.sink.as(gio.OutputStream).spliceFinish(result, &err) < 0) {
            if (err) |e| e.free();
            return;
        }
        if (ctx.window.closing) return;
        const size = ctx.sink.getDataSize();
        const ptr: [*]const u8 = @ptrCast(ctx.sink.getData() orelse return);
        ctx.window.pasteText(ctx.clipboard, ptr[0..size]);
    }

    /// Starts copying or moving the files named in clipboard text.
    pub fn pasteText(self: *FilesWindow, cb: *gdk.Clipboard, text: []const u8) void {
        const parsed = clipboard.parse(self.allocator, text) catch return;
        defer parsed.deinit(self.allocator);
        var sources: std.ArrayList(*gio.File) = .empty;
        defer {
            for (sources.items) |f| f.as(gobject.Object).unref();
            sources.deinit(self.allocator);
        }
        for (parsed.uris) |uri| {
            const z = self.allocator.dupeSentinel(u8, uri, 0) catch return;
            defer self.allocator.free(z);
            sources.append(self.allocator, gio.File.newForUri(z)) catch return;
        }
        if (sources.items.len == 0) return;
        if (!self.startJob(if (parsed.cut) .move else .copy, sources.items, self.current)) return;
        // A cut can be pasted once.
        if (parsed.cut) _ = cb.setContent(null);
    }

    /// Whether `folder` is inside an opened archive, which is only an unpacked copy: nothing put there
    /// reaches the archive. Says so when it is.
    pub fn refusedInArchive(self: *FilesWindow, folder: *gio.File) bool {
        const path = folder.getPath() orelse return false;
        defer glib.free(path);
        const found = archiveRoot(self.allocator, std.mem.span(path)) orelse return false;
        self.allocator.free(found.root);
        self.allocator.free(found.source);
        common.dialogs.showError(self.window.as(gtk.Window), common.tr("Files cannot be added to an archive"), common.tr("What you see is an unpacked copy. Extract the archive, then work in the extracted folder."));
        return true;
    }

    /// False when nothing was started: a cut must then stay on the clipboard, and a drag must not be told
    /// it was taken, or its program may delete the originals.
    pub fn startJob(self: *FilesWindow, mode: ops.Mode, sources: []const *gio.File, dest: *gio.File) bool {
        if (self.refusedInArchive(dest)) return false;
        self.operations.start(mode, sources, dest);
        return true;
    }

    pub fn trashSelection(self: *FilesWindow) void {
        self.removeSelection(.trash);
    }

    /// Deletes, trashes or restores what is selected, in the background.
    pub fn removeSelection(self: *FilesWindow, kind: removal.Kind) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        if (files.items.len == 0) return;
        const a = std.heap.c_allocator;
        var job: removal.Removal = .{ .kind = kind };
        for (files.items) |f| {
            job.files.append(a, f) catch return job.deinit(a);
            _ = f.as(gobject.Object).ref();
        }
        if (kind == .restore) self.copyTrashPlaces(&job) catch return job.deinit(a);
        self.startRemoval(job);
    }

    pub fn copyTrashPlaces(self: *FilesWindow, job: *removal.Removal) !void {
        const a = std.heap.c_allocator;
        self.readTrashPlaces();
        for (self.trash_places.items) |place| {
            const dir = try a.dupeSentinel(u8, place.dir, 0);
            errdefer a.free(dir);
            const top = if (place.top) |t| try a.dupeSentinel(u8, t, 0) else null;
            errdefer if (top) |t| a.free(t);
            try job.places.append(a, .{ .dir = dir, .top = top });
        }
    }

    pub fn startRemoval(self: *FilesWindow, job: removal.Removal) void {
        var owned = job;
        self.proc_guard.hold();
        if (removal.start(std.heap.c_allocator, owned, self.proc_guard, onRemoved)) return;
        self.proc_guard.release();
        owned.deinit(std.heap.c_allocator);
    }

    pub fn onRemoved(data: *anyopaque, done: *removal.Removal) void {
        const guard: *common.proc.Guard(FilesWindow) = @ptrCast(@alignCast(data));
        const dead = guard.dead;
        const self = guard.page;
        guard.release();
        if (dead) return;
        // `gone` is empty when its allocation failed (the failure is reported below).
        if (done.kind != .restore and done.gone.len == done.files.items.len) {
            for (done.files.items, done.gone) |f, gone| if (gone) self.forgetFile(f);
        }
        if (done.kind == .trash) self.recordTrashed(done);
        if (done.not_in_trash) common.dialogs.showError(self.window.as(gtk.Window), common.tr("Nothing to restore"), common.tr("Only what lies directly in the Trash can be restored. Open the Trash and choose the item there."));
        self.reportStayed(switch (done.kind) {
            .delete => common.tr("Some items could not be deleted"),
            .trash => common.tr("Cannot move to Trash"),
            .restore => common.tr("Cannot restore"),
            .empty => common.tr("The Trash could not be emptied completely"),
        }, &done.failures);
        // A drive's Trash may have appeared, or have been emptied.
        if (done.kind != .delete) self.rebuildSidebar();
    }

    pub const recordOne = undoui.recordOne;
    pub const recordTrashed = undoui.recordTrashed;
    pub const compareFiles = undoui.compareFiles;
    pub const quickPreview = undoui.quickPreview;
    pub const renameMany = undoui.renameMany;
    pub const onManyRenamed = undoui.onManyRenamed;
    pub const onJobDone = undoui.onJobDone;
    pub const undoTrash = undoui.undoTrash;
    pub const undoUntrash = undoui.undoUntrash;
    pub const undoOrRedo = undoui.undoOrRedo;
    pub const reportStayed = undoui.reportStayed;
    pub const askDeletePermanently = undoui.askDeletePermanently;
    pub const onDeleteAnswer = undoui.onDeleteAnswer;
    pub const restoreSelection = undoui.restoreSelection;
    pub const askEmptyTrash = undoui.askEmptyTrash;
    pub const onEmptyTrashAnswer = undoui.onEmptyTrashAnswer;
    pub const emptyTrash = undoui.emptyTrash;
    pub const renameSelection = undoui.renameSelection;
    // ---- renaming in place ----------------------------------------------------

    /// The list items that show a name (a Name cell, or an icon), to find the one to edit. Main loop only.
    var tracked: std.ArrayList(*gtk.ListItem) = .empty;

    pub fn trackCell(item: *gtk.ListItem) void {
        for (tracked.items) |t| if (t == item) return;
        tracked.append(std.heap.c_allocator, item) catch {};
    }

    pub fn onCellUnbind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *FilesWindow) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        // The row is about to show another file.
        if (self.inline_edit) |e| if (e.item == item) finishInlineEdit(e, false);
    }

    pub fn onCellTeardown(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *FilesWindow) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        if (self.inline_edit) |e| if (e.item == item) finishInlineEdit(e, false);
        for (tracked.items, 0..) |t, i| if (t == item) {
            _ = tracked.swapRemove(i);
            break;
        };
    }

    const InlineEdit = struct {
        window: *FilesWindow,
        item: *gtk.ListItem,
        box: *gtk.Box,
        label: *gtk.Label,
        entry: *gtk.Entry,
        ctx: *RenameCtx,
        finished: bool = false,
    };

    /// The item at `pos` that is on the screen in this window.
    pub fn visibleCell(self: *FilesWindow, pos: u32) ?*gtk.ListItem {
        for (tracked.items) |item| {
            if (item.getPosition() != pos) continue;
            const child = item.getChild() orelse continue;
            if (child.getMapped() == 0) continue;
            const root = child.getRoot() orelse continue;
            if (@intFromPtr(root) != @intFromPtr(self.window)) continue;
            return item;
        }
        return null;
    }

    /// Swaps the name of the selected item for a text box, in the list or the icons themselves. False when
    /// the item is not on the screen, which leaves the caller to ask in a window.
    pub fn startInlineRename(self: *FilesWindow, ctx: *RenameCtx) bool {
        const bits = self.selection.as(gtk.SelectionModel).getSelection();
        defer bits.unref();
        if (bits.getSize() != 1) return false;
        const item = self.visibleCell(bits.getNth(0)) orelse return false;
        if (self.inline_edit) |e| finishInlineEdit(e, false);

        const box: *gtk.Box = @ptrCast(item.getChild() orelse return false);
        const icon = box.as(gtk.Widget).getFirstChild() orelse return false;
        const label: *gtk.Label = @ptrCast(icon.getNextSibling() orelse return false);
        const edit = std.heap.c_allocator.create(InlineEdit) catch return false;
        const entry = gtk.Entry.new();
        const text = std.fmt.allocPrintSentinel(self.allocator, "{s}", .{ctx.shown}, 0) catch {
            std.heap.c_allocator.destroy(edit);
            return false;
        };
        defer self.allocator.free(text);
        entry.as(gtk.Editable).setText(text);
        entry.as(gtk.Widget).setHexpand(1);
        entry.as(gtk.Widget).addCssClass("dkde-inline-rename");
        entry.as(gtk.Editable).setWidthChars(8);
        edit.* = .{ .window = self, .item = item, .box = box, .label = label, .entry = entry, .ctx = ctx };

        _ = gtk.Entry.signals.activate.connect(entry, *InlineEdit, &onInlineActivate, edit, .{});
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *InlineEdit, &onInlineKey, edit, .{});
        entry.as(gtk.Widget).addController(keys.as(gtk.EventController));
        const focus = gtk.EventControllerFocus.new();
        _ = gtk.EventControllerFocus.signals.leave.connect(focus, *InlineEdit, &onInlineLeave, edit, .{});
        entry.as(gtk.Widget).addController(focus.as(gtk.EventController));

        entry.as(gobject.Object).weakRef(freeInlineEdit, edit);
        label.as(gtk.Widget).setVisible(0);
        box.append(entry.as(gtk.Widget));
        self.inline_edit = edit;
        _ = entry.as(gtk.Widget).grabFocus();
        // The name without its extension, like a rename should; ".bashrc" is selected whole.
        entry.as(gtk.Editable).selectRegion(0, pure.stemChars(ctx.shown));
        return true;
    }

    pub fn onInlineActivate(_: *gtk.Entry, edit: *InlineEdit) callconv(.c) void {
        finishInlineEdit(edit, true);
    }

    pub fn onInlineKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, edit: *InlineEdit) callconv(.c) c_int {
        if (keyval != gdk.KEY_Escape) return 0;
        finishInlineEdit(edit, false);
        return 1;
    }

    /// Clicking elsewhere keeps what was typed, as in other file managers, unless it is not a name.
    pub fn onInlineLeave(_: *gtk.EventControllerFocus, edit: *InlineEdit) callconv(.c) void {
        if (edit.finished) return;
        // Focus left the window (another window was activated): the box stays as it is, like the path bar.
        if (edit.window.closing or edit.window.window.as(gtk.Window).isActive() == 0) return;
        const text = std.mem.span(edit.entry.as(gtk.Editable).getText());
        finishInlineEdit(edit, text.len > 0 and std.mem.indexOfScalar(u8, text, '/') == null);
    }

    pub fn finishInlineEdit(edit: *InlineEdit, accept: bool) void {
        if (edit.finished) return;
        edit.finished = true;
        const self = edit.window;
        // The record is freed when the entry is finalised, which `remove` may do: copy what is needed first.
        const label = edit.label;
        const ctx = edit.ctx;
        if (self.inline_edit == edit) self.inline_edit = null;
        // The widgets and the journal are being taken down: only let go of what the edit owns.
        if (self.closing) return onRenameText(ctx, null);
        const typed = self.allocator.dupeSentinel(u8, std.mem.span(edit.entry.as(gtk.Editable).getText()), 0) catch null;
        defer if (typed) |t| self.allocator.free(t);
        edit.box.remove(edit.entry.as(gtk.Widget));
        label.as(gtk.Widget).setVisible(1);
        // The list gets the keyboard back, so the arrow keys and F2 work again.
        _ = self.view_stack.as(gtk.Widget).grabFocus();

        const name = typed orelse return onRenameText(ctx, null);
        if (!accept) return onRenameText(ctx, null);
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) {
            const empty = name.len == 0;
            onRenameText(ctx, null);
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Not a name"), if (empty) common.tr("A name cannot be empty.") else common.tr("A name cannot contain a slash (/)."));
            return;
        }
        onRenameText(ctx, name);
    }

    /// The record lives as long as the text box: its signals can still arrive after the edit is over.
    pub fn freeInlineEdit(data: ?*anyopaque, _: *gobject.Object) callconv(.c) void {
        const edit: *InlineEdit = @ptrCast(@alignCast(data.?));
        std.heap.c_allocator.destroy(edit);
    }

    pub const RenameCtx = struct { window: *FilesWindow, file: *gio.File, shown: []u8 };

    pub fn onRenameText(ctx: *RenameCtx, text: ?[:0]const u8) void {
        defer {
            ctx.file.as(gobject.Object).unref();
            ctx.window.allocator.free(ctx.shown);
            ctx.window.allocator.destroy(ctx);
        }
        const name = text orelse return;
        if (std.mem.eql(u8, name, ctx.shown)) return;
        var err: ?*glib.Error = null;
        if (ctx.file.setDisplayName(name, null, &err)) |renamed| {
            ctx.window.recordOne(.rename, ctx.file, renamed);
            for (ctx.window.tabs.items) |tab| tab.find.results.renamed(ctx.file, renamed);
            renamed.as(gobject.Object).unref();
        } else {
            const message = if (err) |e| e.f_message orelse "unknown error" else "unknown error";
            common.dialogs.showError(ctx.window.window.as(gtk.Window), common.tr("Cannot rename"), std.mem.span(message));
            if (err) |e| e.free();
        }
    }

    pub fn newFolder(self: *FilesWindow) void {
        if (self.refusedInArchive(self.current)) return;
        self.promptText(common.tr("New Folder"), "New Folder", FilesWindow, onNewFolderText, self);
    }

    pub fn onNewFolderText(self: *FilesWindow, text: ?[:0]const u8) void {
        const name = text orelse return;
        const dir = self.current.getChild(name);
        defer dir.as(gobject.Object).unref();
        var err: ?*glib.Error = null;
        if (dir.makeDirectory(null, &err) == 0) {
            const message = if (err) |e| e.f_message orelse "unknown error" else "unknown error";
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot create the folder"), std.mem.span(message));
            if (err) |e| e.free();
        } else self.recordOne(.create_folder, null, dir);
    }

    // ---- new file, links, copy location ----------------------------------------------

    /// Menu actions for templates start with this; the rest is the template's file name.
    pub const template_prefix = "template:";

    /// The folder of templates (the user's Templates folder), when it exists.
    pub fn templatesFolder() ?[]const u8 {
        const path = glib.getUserSpecialDir(.directory_templates) orelse return null;
        const text = std.mem.span(path);
        if (std.mem.eql(u8, text, std.mem.span(glib.getHomeDir()))) return null;
        return text;
    }

    /// One entry per file in the Templates folder ("New from <name>"); returns how many it added.
    pub fn templateItems(self: *FilesWindow, box: *gtk.Box, popover: *gtk.Popover) usize {
        const folder = templatesFolder() orelse return 0;
        const dir = gio.File.newForPath(@ptrCast(folder.ptr));
        defer dir.as(gobject.Object).unref();
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| self.allocator.free(n);
            names.deinit(self.allocator);
        }
        const enumerator = dir.enumerateChildren("standard::name,standard::type,standard::is-hidden", .{}, null, null) orelse return 0;
        defer enumerator.as(gobject.Object).unref();
        while (enumerator.nextFile(null, null)) |info| {
            defer info.as(gobject.Object).unref();
            if (info.getFileType() == .directory or info.getIsHidden() != 0) continue;
            names.append(self.allocator, self.allocator.dupe(u8, std.mem.span(info.getName())) catch continue) catch continue;
            if (names.items.len >= 30) break;
        }
        std.mem.sort([]u8, names.items, {}, struct {
            fn less(_: void, a: []u8, b: []u8) bool {
                return std.ascii.lessThanIgnoreCase(a, b);
            }
        }.less);
        var shown: usize = 0;
        for (names.items) |name| {
            var action_buf: [300]u8 = undefined;
            var label_buf: [300]u8 = undefined;
            const action = std.fmt.bufPrint(&action_buf, "{s}{s}", .{ template_prefix, name }) catch continue;
            const label = std.fmt.bufPrintSentinel(&label_buf, "New from {s}", .{name}, 0) catch continue;
            self.menuItem(box, popover, label, action, true);
            shown += 1;
        }
        return shown;
    }

    const NewFile = struct {
        window: *FilesWindow,
        /// A template to copy, or null for an empty file.
        template: ?[:0]u8,
    };

    /// Asks for a name and makes an empty file, or a copy of the template `template_name`.
    pub fn newFile(self: *FilesWindow, template_name: ?[]const u8) void {
        if (self.refusedInArchive(self.current)) return;
        const ctx = std.heap.c_allocator.create(NewFile) catch return;
        ctx.* = .{ .window = self, .template = null };
        if (template_name) |name| {
            const folder = templatesFolder() orelse return std.heap.c_allocator.destroy(ctx);
            ctx.template = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}/{s}", .{ folder, name }, 0) catch return std.heap.c_allocator.destroy(ctx);
        }
        // A name that is free, so Enter is enough: "New File", "New File (2)", or the template's name.
        var buf: [300]u8 = undefined;
        const base = if (template_name) |n| n else "New File";
        const stem_len = if (template_name) |n| (if (std.mem.lastIndexOfScalar(u8, n, '.')) |d| (if (d > 0) d else n.len) else n.len) else base.len;
        const unused = archive.uniqueName(&buf, base[0..stem_len], base[stem_len..], self.current, nameTaken);
        self.promptText(common.tr("New File"), unused, NewFile, onNewFileText, ctx);
    }

    pub fn onNewFileText(ctx: *NewFile, text: ?[:0]const u8) void {
        const self = ctx.window;
        defer {
            if (ctx.template) |t| std.heap.c_allocator.free(t);
            std.heap.c_allocator.destroy(ctx);
        }
        const name = text orelse return;
        const file = self.current.getChild(name);
        defer file.as(gobject.Object).unref();
        var err: ?*glib.Error = null;
        if (ctx.template) |path| {
            const source = gio.File.newForPath(path);
            defer source.as(gobject.Object).unref();
            // Never over a file that is there already.
            if (source.copy(file, .{ .no_fallback_for_move = true }, null, null, null, &err) == 0) return self.fileFailed(common.tr("Cannot create the file"), err);
            self.recordOne(.create_file, null, file);
            return;
        }
        const stream = file.create(.{}, null, &err) orelse return self.fileFailed(common.tr("Cannot create the file"), err);
        _ = stream.as(gio.OutputStream).close(null, null);
        stream.as(gobject.Object).unref();
        self.recordOne(.create_file, null, file);
    }

    pub fn fileFailed(self: *FilesWindow, title: [:0]const u8, err: ?*glib.Error) void {
        const message = if (err) |e| e.f_message orelse "unknown error" else "unknown error";
        common.dialogs.showError(self.window.as(gtk.Window), title, std.mem.span(message));
        if (err) |e| e.free();
    }

    /// Puts the path of each selected item (or of the open folder) on the clipboard, one per line.
    pub fn copyLocation(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        if (files.items.len == 0) self.appendLocation(&text, self.current) else for (files.items) |f| self.appendLocation(&text, f);
        if (text.items.len == 0) return;
        _ = text.pop(); // the last line break
        @import("bulk.zig").scrubUtf8(text.items);
        text.append(self.allocator, 0) catch return;
        self.window.as(gtk.Widget).getClipboard().setText(@ptrCast(text.items.ptr));
        self.status.setText(common.tr("Location copied"));
    }

    /// The path of `file`, or its address for a server, and a line break.
    pub fn appendLocation(self: *FilesWindow, out: *std.ArrayList(u8), file: *gio.File) void {
        if (file.getPath()) |p| {
            defer glib.free(p);
            out.appendSlice(self.allocator, std.mem.span(p)) catch return;
        } else {
            const uri = file.getUri();
            defer glib.free(uri);
            out.appendSlice(self.allocator, std.mem.span(uri)) catch return;
        }
        out.append(self.allocator, '\n') catch {};
    }

    /// A symbolic link to each selected item, beside it: "Link to NAME".
    pub fn createLinks(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        for (files.items) |file| {
            const target_c = file.getPath() orelse {
                self.status.setText(common.tr("Only items on this computer can be linked to."));
                continue;
            };
            defer glib.free(target_c);
            const parent = file.getParent() orelse continue;
            defer parent.as(gobject.Object).unref();
            const base_c = file.getBasename() orelse continue;
            defer glib.free(base_c);
            var n: u32 = 1;
            while (n < 1000) : (n += 1) {
                const name = pure.linkName(self.allocator, std.mem.span(base_c), n) catch return;
                defer self.allocator.free(name);
                if (nameTaken(parent, name)) continue;
                const namez = self.allocator.dupeSentinel(u8, name, 0) catch return;
                defer self.allocator.free(namez);
                const link = parent.getChild(namez);
                defer link.as(gobject.Object).unref();
                var err: ?*glib.Error = null;
                if (link.makeSymbolicLink(target_c, null, &err) == 0) self.fileFailed(common.tr("Cannot create the link"), err) else self.recordOne(.create_link, file, link);
                break;
            }
        }
    }

    pub fn showProperties(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        // The menu offers it for one item; the key must not quietly pick the first of several.
        if (files.items.len > 1) return;
        const file = if (files.items.len > 0) files.items[0] else self.current;
        props.show(self.allocator, self.window.as(gtk.Window), file, &self.closing);
    }

    const AdminDone = struct { window: *FilesWindow };

    pub fn onAdminDone(done: *AdminDone, outcome: common.elevate.Outcome, message: []const u8) void {
        defer std.heap.c_allocator.destroy(done);
        if (outcome != .failed) return;
        var buf: [512]u8 = undefined;
        common.dialogs.showError(done.window.window.as(gtk.Window), common.tr("Could not open as administrator"), std.fmt.bufPrintSentinel(&buf, "{s}", .{message}, 0) catch "");
    }

    /// Opens the current folder in a second file manager running as root.
    pub fn openAsAdmin(self: *FilesWindow) void {
        const path_c = self.current.getPath() orelse return;
        defer glib.free(path_c);
        const a = std.heap.c_allocator;
        var argv: std.ArrayList([]u8) = .empty;
        defer {
            for (argv.items) |x| a.free(x);
            argv.deinit(a);
        }
        common.appinfo.displayEnvArgs(a, &argv) catch return;
        argv.append(a, common.appinfo.programCommand(a, "dkde-files") catch return) catch return;
        argv.append(a, a.dupe(u8, std.mem.span(path_c)) catch return) catch return;
        const view = a.alloc([]const u8, argv.items.len) catch return;
        defer a.free(view);
        for (argv.items, 0..) |x, i| view[i] = x;

        const done = a.create(AdminDone) catch return;
        done.* = .{ .window = self };
        common.elevate.run(self.window.as(gtk.Window), "Open this folder with administrator rights", view, "", AdminDone, onAdminDone, done);
    }

    pub fn onMenubarAction(self: *FilesWindow, action: []const u8) void {
        self.perform(action, null);
    }

    pub fn toggleHidden(self: *FilesWindow) void {
        self.show_hidden = !self.show_hidden;
        common.menubar.setChecked(self.window, "toggle-hidden", self.show_hidden);
        self.filter.as(gtk.Filter).changed(.different);
        self.applySearch();
        self.config.setBool("files", "show-hidden", self.show_hidden) catch {};
    }

    pub fn addBookmark(self: *FilesWindow) void {
        const path_c = self.current.getPath() orelse return;
        defer glib.free(path_c);
        self.addBookmarkPath(std.mem.span(path_c));
    }

    pub fn addBookmarkPath(self: *FilesWindow, path: []const u8) void {
        const existing = (self.config.getStringList(self.allocator, "bookmarks", "paths") catch null) orelse
            self.allocator.alloc([]u8, 0) catch return;
        defer common.config.freeStringList(self.allocator, existing);
        for (existing) |p| if (std.mem.eql(u8, p, path)) return;

        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(self.allocator);
        for (existing) |p| list.append(self.allocator, p) catch return;
        list.append(self.allocator, path) catch return;
        self.config.setStringList("bookmarks", "paths", list.items) catch return;
        self.rebuildSidebar();
    }

    pub fn removeBookmark(self: *FilesWindow, path: []const u8) void {
        const existing = (self.config.getStringList(self.allocator, "bookmarks", "paths") catch null) orelse return;
        defer common.config.freeStringList(self.allocator, existing);
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(self.allocator);
        for (existing) |p| if (!std.mem.eql(u8, p, path)) list.append(self.allocator, p) catch return;
        self.config.setStringList("bookmarks", "paths", list.items) catch return;
        self.setBookmarkLabel(path, null);
        self.rebuildSidebar();
    }

    /// Gives the bookmark `path` its own name (null or empty: the folder's name again).
    pub fn setBookmarkLabel(self: *FilesWindow, path: []const u8, name: ?[]const u8) void {
        const paths = (self.config.getStringList(self.allocator, "bookmarks", "paths") catch null) orelse return;
        defer common.config.freeStringList(self.allocator, paths);
        const labels = self.config.getStringList(self.allocator, "bookmarks", "labels") catch null;
        defer if (labels) |l| common.config.freeStringList(self.allocator, l);
        const next = pure.withBookmarkLabel(self.allocator, if (labels) |l| @as([]const []const u8, @ptrCast(l)) else &.{}, @ptrCast(paths), path, name) catch return;
        defer {
            for (next) |e| self.allocator.free(e);
            self.allocator.free(next);
        }
        self.config.setStringList("bookmarks", "labels", @ptrCast(next)) catch return;
    }

    /// Moves the bookmark `path` up (-1) or down (+1) in the sidebar.
    pub fn moveBookmark(self: *FilesWindow, path: []const u8, delta: i32) void {
        const existing = (self.config.getStringList(self.allocator, "bookmarks", "paths") catch null) orelse return;
        defer common.config.freeStringList(self.allocator, existing);
        var from: ?usize = null;
        for (existing, 0..) |p, i| if (std.mem.eql(u8, p, path)) {
            from = i;
        };
        const at = from orelse return;
        const to: i64 = @as(i64, @intCast(at)) + delta;
        if (to < 0 or to >= existing.len) return;
        const items = self.allocator.alloc([]const u8, existing.len) catch return;
        defer self.allocator.free(items);
        for (existing, items) |p, *slot| slot.* = p;
        pure.moveIndex([]const u8, items, at, @intCast(to));
        self.config.setStringList("bookmarks", "paths", items) catch return;
        self.rebuildSidebar();
    }

    const BookmarkName = struct { window: *FilesWindow, path: [:0]u8 };

    pub fn onBookmarkName(ctx: *BookmarkName, text: ?[:0]const u8) void {
        defer {
            std.heap.c_allocator.free(ctx.path);
            std.heap.c_allocator.destroy(ctx);
        }
        const name = text orelse return;
        ctx.window.setBookmarkLabel(ctx.path, name);
        ctx.window.rebuildSidebar();
    }

    pub fn renameBookmark(self: *FilesWindow, path: []const u8) void {
        const ctx = std.heap.c_allocator.create(BookmarkName) catch return;
        ctx.* = .{ .window = self, .path = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch return std.heap.c_allocator.destroy(ctx) };
        const labels = self.config.getStringList(self.allocator, "bookmarks", "labels") catch null;
        defer if (labels) |l| common.config.freeStringList(self.allocator, l);
        const shown = (if (labels) |l| pure.bookmarkLabel(@ptrCast(l), path) else null) orelse std.fs.path.basename(path);
        self.promptText(common.tr("Rename Bookmark"), shown, BookmarkName, onBookmarkName, ctx);
    }

    // ---- text prompt -----------------------------------------------------

    /// A small modal asking for one line of text; `callback` gets null on cancel.
    pub fn promptText(
        self: *FilesWindow,
        title: [:0]const u8,
        initial: []const u8,
        comptime Data: type,
        callback: *const fn (*Data, ?[:0]const u8) void,
        data: *Data,
    ) void {
        const Prompt = struct {
            window: *gtk.Window,
            entry: *gtk.Entry,
            callback: *const fn (*Data, ?[:0]const u8) void,
            data: *Data,
            answered: bool = false,

            fn answer(p: *@This(), accept: bool) void {
                if (p.answered) return;
                p.answered = true;
                if (accept) {
                    const text = std.mem.span(p.entry.as(gtk.Editable).getText());
                    if (text.len == 0 or std.mem.indexOfScalar(u8, text, '/') != null) {
                        // Said, and the box stays for a better name.
                        p.answered = false;
                        common.dialogs.showError(p.window, common.tr("Not a name"), if (text.len == 0) common.tr("A name cannot be empty.") else common.tr("A name cannot contain a slash (/)."));
                        return;
                    }
                    p.callback(p.data, text);
                } else p.callback(p.data, null);
                p.window.destroy();
            }
            fn onOk(_: *gtk.Button, p: *@This()) callconv(.c) void {
                p.answer(true);
            }
            fn onCancel(_: *gtk.Button, p: *@This()) callconv(.c) void {
                p.answer(false);
            }
            fn onActivate(_: *gtk.Entry, p: *@This()) callconv(.c) void {
                p.answer(true);
            }
            fn onClose(_: *gtk.Window, p: *@This()) callconv(.c) c_int {
                p.answer(false);
                return 0;
            }
            fn onDestroy(_: *gtk.Window, p: *@This()) callconv(.c) void {
                // Gone without an answer (its parent was destroyed): the owner frees its context; no widget is touched.
                if (!p.answered) {
                    p.answered = true;
                    p.callback(p.data, null);
                }
                std.heap.c_allocator.destroy(p);
            }
        };

        const window = gtk.Window.new();
        window.setTitle(title);
        window.setTransientFor(self.window.as(gtk.Window));
        window.setModal(1);
        window.setDestroyWithParent(1);
        common.dialogs.closeOnEscape(window);
        window.setDefaultSize(340, -1);
        window.as(gtk.Widget).addCssClass("dkde");

        const box = gtk.Box.new(.vertical, 12);
        common.widgets.margins(box.as(gtk.Widget), 16);
        const entry = gtk.Entry.new();
        var buf: [512]u8 = undefined;
        entry.as(gtk.Editable).setText(std.fmt.bufPrintSentinel(&buf, "{s}", .{initial}, 0) catch "");
        const buttons = gtk.Box.new(.horizontal, 8);
        buttons.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
        const ok = gtk.Button.newWithLabel(common.tr("OK"));
        buttons.append(cancel.as(gtk.Widget));
        buttons.append(ok.as(gtk.Widget));
        box.append(entry.as(gtk.Widget));
        box.append(buttons.as(gtk.Widget));
        window.setChild(box.as(gtk.Widget));

        const prompt = std.heap.c_allocator.create(Prompt) catch return;
        prompt.* = .{ .window = window, .entry = entry, .callback = callback, .data = data };
        _ = gtk.Button.signals.clicked.connect(ok, *Prompt, &Prompt.onOk, prompt, .{});
        _ = gtk.Button.signals.clicked.connect(cancel, *Prompt, &Prompt.onCancel, prompt, .{});
        _ = gtk.Entry.signals.activate.connect(entry, *Prompt, &Prompt.onActivate, prompt, .{});
        _ = gtk.Window.signals.close_request.connect(window, *Prompt, &Prompt.onClose, prompt, .{});
        _ = gtk.Widget.signals.destroy.connect(window, *Prompt, &Prompt.onDestroy, prompt, .{});

        window.present();
        _ = entry.as(gtk.Widget).grabFocus();
        // Select the name without its extension, like a rename should. The region counts characters, not
        // bytes, and a name that is only an extension (".bashrc") is selected whole.
        entry.as(gtk.Editable).selectRegion(0, pure.stemChars(initial));
    }

    pub const showContextMenu = contextmenu.showContextMenu;
    pub const SelectionFacts = contextmenu.SelectionFacts;
    pub const describeSelection = contextmenu.describeSelection;
    pub const Entry = contextmenu.Entry;
    pub const entryFor = contextmenu.entryFor;
    pub const commandNeedsFile = contextmenu.commandNeedsFile;
    pub const IdList = contextmenu.IdList;
    pub const configuredIds = contextmenu.configuredIds;
    pub const quickButton = contextmenu.quickButton;
    pub const MenuAction = contextmenu.MenuAction;
    pub const onQueryTooltip = contextmenu.onQueryTooltip;
    pub const menuItem = contextmenu.menuItem;
    pub const openWithItems = contextmenu.openWithItems;
    pub const onMenuActionDestroy = contextmenu.onMenuActionDestroy;
    pub const onMenuClosed = contextmenu.onMenuClosed;
    pub const unparentIdle = contextmenu.unparentIdle;
    pub const onMenuAction = contextmenu.onMenuAction;
    pub const nameTaken = contextmenu.nameTaken;
    pub const OpenMode = contextmenu.OpenMode;
    pub const archiveName = contextmenu.archiveName;
    pub const selfExe = contextmenu.selfExe;
    pub const archiveCache = contextmenu.archiveCache;
    pub const ArchiveRoot = contextmenu.ArchiveRoot;
    pub const archiveRoot = contextmenu.archiveRoot;
    pub const openArchive = contextmenu.openArchive;
    pub const showArchiveNote = contextmenu.showArchiveNote;
    pub const onArchiveOpened = contextmenu.onArchiveOpened;
    pub const openArchiveElsewhere = contextmenu.openArchiveElsewhere;
    pub const ownApp = contextmenu.ownApp;
    pub const showArchive = contextmenu.showArchive;
    pub const extractSelected = contextmenu.extractSelected;
    pub const extractFile = contextmenu.extractFile;
    pub const extractTo = contextmenu.extractTo;
    pub const onExtractFolder = contextmenu.onExtractFolder;
    pub const compressSelected = contextmenu.compressSelected;
    pub const onArchiveDone = contextmenu.onArchiveDone;
    pub const perform = contextmenu.perform;
    pub const Dest = contextmenu.Dest;
    pub const DropCtx = contextmenu.DropCtx;
    pub const newDropCtx = contextmenu.newDropCtx;
    pub const onDropCtxDestroy = contextmenu.onDropCtxDestroy;
    pub const attachDrop = contextmenu.attachDrop;
    pub const dropFolder = contextmenu.dropFolder;
    pub const onDropAccept = contextmenu.onDropAccept;
    pub const onDropFiles = contextmenu.onDropFiles;
    pub const dropBookmarks = contextmenu.dropBookmarks;
    pub const dropInto = contextmenu.dropInto;
    pub const isTrashFolder = contextmenu.isTrashFolder;
    pub const attachDrag = contextmenu.attachDrag;
    pub const onDragPrepare = contextmenu.onDragPrepare;
    pub const onDragBegin = contextmenu.onDragBegin;
    pub const OpenWithDlg = contextmenu.OpenWithDlg;
    pub const openWithDialog = contextmenu.openWithDialog;
    pub const onOpenWithAll = contextmenu.onOpenWithAll;
    pub const onOpenWithCancel = contextmenu.onOpenWithCancel;
    pub const onOpenWithOk = contextmenu.onOpenWithOk;
    pub const onOpenWithActivated = contextmenu.onOpenWithActivated;
    pub const onOpenWithDestroy = contextmenu.onOpenWithDestroy;
    pub const launchWith = contextmenu.launchWith;
    // ---- run, new window, executable bit, custom commands ----------------

    /// The one selected file, or null.
    pub fn singleSelected(self: *FilesWindow) ?*gio.File {
        var files = self.selectedFiles() catch return null;
        defer freeFiles(self.allocator, &files);
        if (files.items.len != 1) return null;
        return @ptrCast(files.items[0].as(gobject.Object).ref());
    }

    pub fn openInNewWindow(self: *FilesWindow) void {
        const target = self.singleSelected();
        defer if (target) |t| t.as(gobject.Object).unref();
        if (target != null and self.archiveName(target.?) != null) return self.openArchive(target.?, .window);
        const file = if (target != null and self.isDirectory(target.?)) target.? else self.current;
        const path = file.getPath() orelse return;
        defer glib.free(path);
        common.appinfo.spawnIn(self.allocator, &.{ "dkde-files", std.mem.span(path) }, std.mem.span(path));
    }

    pub fn runSelected(self: *FilesWindow, as_admin: bool) void {
        const file = self.singleSelected() orelse return;
        defer file.as(gobject.Object).unref();
        const path_c = file.getPath() orelse return;
        defer glib.free(path_c);
        const path = std.mem.span(path_c);
        if (!as_admin) {
            const dir = std.fs.path.dirname(path) orelse "/";
            return common.appinfo.spawnIn(self.allocator, &.{path}, dir);
        }
        const a = std.heap.c_allocator;
        var argv: std.ArrayList([]u8) = .empty;
        defer {
            for (argv.items) |x| a.free(x);
            argv.deinit(a);
        }
        common.appinfo.displayEnvArgs(a, &argv) catch return;
        argv.append(a, a.dupe(u8, path) catch return) catch return;
        const view = a.alloc([]const u8, argv.items.len) catch return;
        defer a.free(view);
        for (argv.items, 0..) |x, i| view[i] = x;
        const done = a.create(AdminDone) catch return;
        done.* = .{ .window = self };
        common.elevate.run(self.window.as(gtk.Window), "Run this program with administrator rights", view, "", AdminDone, onAdminDone, done);
    }

    /// Sets or clears the three execute bits.
    /// Adds the AppImage to the applications menu (its name and icon read
    /// from inside it, in the background), or takes it out.
    pub fn toggleAppImageInMenu(self: *FilesWindow) void {
        const file = self.singleSelected() orelse return;
        defer file.as(gobject.Object).unref();
        const p = file.getPath() orelse return;
        defer glib.free(p);
        const a = std.heap.c_allocator;
        if (common.appimage.isIntegrated(a, std.mem.span(p))) return common.appimage.remove(a, std.mem.span(p));
        const owned = a.dupeSentinel(u8, std.mem.span(p), 0) catch return;
        const Job = struct {
            fn run(path: [:0]u8) void {
                defer std.heap.c_allocator.free(path);
                common.appimage.integrate(std.heap.c_allocator, path) catch |e|
                    std.log.warn("cannot add {s} to the menu: {s}", .{ path, @errorName(e) });
            }
        };
        if (std.Thread.spawn(.{}, Job.run, .{owned})) |t| t.detach() else |_| Job.run(owned);
    }

    /// Makes the selected picture the desktop's wallpaper, and turns off a
    /// slideshow folder, which would override it. The panel notices the change.
    pub fn setWallpaper(self: *FilesWindow) void {
        const file = self.singleSelected() orelse return;
        defer file.as(gobject.Object).unref();
        const title = common.tr("Cannot set the wallpaper");
        const path = file.getPath() orelse return common.dialogs.showError(self.window.as(gtk.Window), title, common.tr("Only pictures on this computer can be the wallpaper."));
        defer glib.free(path);
        var cfg = common.Config.load(self.allocator, "panel.toml") catch return common.dialogs.showError(self.window.as(gtk.Window), title, common.tr("The panel's settings could not be read."));
        defer cfg.deinit();
        cfg.setString("wallpaper", "slideshow-dir", "") catch return common.dialogs.showError(self.window.as(gtk.Window), title, common.tr("The panel's settings could not be saved."));
        cfg.setString("wallpaper", "image", std.mem.span(path)) catch return common.dialogs.showError(self.window.as(gtk.Window), title, common.tr("The panel's settings could not be saved."));
    }

    pub fn toggleExecutable(self: *FilesWindow) void {
        const file = self.singleSelected() orelse return;
        defer file.as(gobject.Object).unref();
        const info = file.queryInfo("unix::mode", .{}, null, null) orelse return;
        defer info.as(gobject.Object).unref();
        const mode = info.getAttributeUint32("unix::mode");
        const new_mode: u32 = if (mode & 0o111 != 0) mode & ~@as(u32, 0o111) else mode | 0o111;
        var err: ?*glib.Error = null;
        if (file.setAttributeUint32("unix::mode", new_mode, .{}, null, &err) == 0) {
            const message = if (err) |e| e.f_message orelse "unknown error" else "unknown error";
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot change the permissions"), std.mem.span(message));
            if (err) |e| e.free();
        }
    }

    /// A command from `[context-commands]`, run in the current folder.
    pub fn runCustomCommand(self: *FilesWindow, label: []const u8) void {
        const key = self.allocator.dupeSentinel(u8, label, 0) catch return;
        defer self.allocator.free(key);
        const template = self.config.getString(self.allocator, "context-commands", key, "") catch return;
        defer self.allocator.free(template);
        if (template.len == 0) return;

        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        var paths: std.ArrayList([]const u8) = .empty;
        defer {
            for (paths.items) |p| glib.free(@constCast(p.ptr));
            paths.deinit(self.allocator);
        }
        for (files.items) |f| {
            const p = f.getPath() orelse continue;
            paths.append(self.allocator, std.mem.span(p)) catch return;
        }
        const dir_c = self.current.getPath() orelse return;
        defer glib.free(dir_c);
        const dir = std.mem.span(dir_c);
        const command = context.expand(self.allocator, template, paths.items, dir) catch return;
        defer self.allocator.free(command);
        common.appinfo.spawnIn(self.allocator, &.{ "sh", "-c", command }, dir);
    }

    // ---- view modes ------------------------------------------------------

    pub fn setViewMode(self: *FilesWindow, mode: ViewMode) void {
        self.view_mode = mode;
        if (mode != .details and mode != .list) self.last_icon_mode = mode;
        self.syncViewToggle();
        for (self.tabs.items, 0..) |t, i| {
            if (i == self.active_tab) self.applyViewTo(self.view_stack, self.grid_view) else self.applyViewTo(t.view_stack, t.grid_view);
        }
        self.syncViewChecks();
        self.config.setString("files", "view", @tagName(mode)) catch {};
    }

    /// One level bigger (`steps` 1) or smaller (-1).
    pub fn zoomBy(self: *FilesWindow, steps: i32) void {
        self.setZoom(pure.zoomStep(self.zoom, steps));
    }

    pub fn setZoom(self: *FilesWindow, level: u16) void {
        if (level == self.zoom) return;
        self.zoom = level;
        // The icon views build their cells with the size in them: new factories for every tab.
        for (self.tabs.items, 0..) |t, i| {
            if (i == self.active_tab) self.applyViewTo(self.view_stack, self.grid_view) else self.applyViewTo(t.view_stack, t.grid_view);
        }
        // The details view too: its cells hold a picture of the same size.
        self.detailsFactories(self.column_view);
        for (self.tabs.items, 0..) |t, i| if (i != self.active_tab) self.detailsFactories(t.column_view);
        var buf: [32]u8 = undefined;
        self.status.setText(std.fmt.bufPrintSentinel(&buf, "{d}%", .{level}, 0) catch "");
        self.config.setInt("files", "zoom", level) catch {};
    }

    /// New cell factories for the columns of `view` (as in buildModels), so the cells are made again.
    pub fn detailsFactories(self: *FilesWindow, view: *gtk.ColumnView) void {
        const model = view.getColumns();
        inline for (columns, 0..) |_, i| {
            if (model.getItem(@intCast(i))) |object| {
                const column: *gtk.ColumnViewColumn = @ptrCast(@alignCast(object));
                defer column.as(gobject.Object).unref();
                const factory = gtk.SignalListItemFactory.new();
                _ = gtk.SignalListItemFactory.signals.setup.connect(factory, *FilesWindow, &onCellSetup, self, .{});
                _ = gtk.SignalListItemFactory.signals.bind.connect(factory, *Column, &onCellBind, @constCast(&columns[i]), .{});
                _ = gtk.SignalListItemFactory.signals.unbind.connect(factory, *FilesWindow, &onCellUnbind, self, .{});
                _ = gtk.SignalListItemFactory.signals.teardown.connect(factory, *FilesWindow, &onCellTeardown, self, .{});
                column.setFactory(factory.as(gtk.ListItemFactory));
            }
        }
        if (model.getItem(columns.len)) |object| {
            const column: *gtk.ColumnViewColumn = @ptrCast(@alignCast(object));
            defer column.as(gobject.Object).unref();
            const factory = gtk.SignalListItemFactory.new();
            _ = gtk.SignalListItemFactory.signals.setup.connect(factory, *FilesWindow, &onCellSetup, self, .{});
            _ = gtk.SignalListItemFactory.signals.bind.connect(factory, *FilesWindow, &onLocationBind, self, .{});
            column.setFactory(factory.as(gtk.ListItemFactory));
        }
    }

    /// Ctrl and the mouse wheel zoom; the wheel alone scrolls as before.
    pub fn onZoomScroll(controller: *gtk.EventControllerScroll, _: f64, dy: f64, self: *FilesWindow) callconv(.c) c_int {
        var held = controller.as(gtk.EventController).getCurrentEventState().control_mask;
        // The keyboard's own state too: a pointer event does not always carry it.
        if (!held) if (self.window.as(gtk.Widget).getDisplay().getDefaultSeat()) |seat| {
            if (seat.getKeyboard()) |kb| held = kb.getModifierState().control_mask;
        };
        if (!held) return 0;
        if (dy == 0) return 1;
        self.zoomBy(if (dy < 0) 1 else -1);
        return 1;
    }

    /// Nautilus-style split button: the icon switches between the details
    /// view and icons, the arrow opens view modes, sort order and hidden files.
    pub fn buildViewButton(self: *FilesWindow) *gtk.Widget {
        self.view_toggle = gtk.Button.new();
        self.view_toggle.as(gtk.Widget).setTooltipText(common.tr("Switch between list and icons"));
        _ = gtk.Button.signals.clicked.connect(self.view_toggle, *FilesWindow, &onViewToggle, self, .{});
        self.syncViewToggle();

        // "sort" is a radio action: its state is the chosen SortKey's name.
        self.sort_action = gio.SimpleAction.newStateful("sort", glib.VariantType.new("s"), glib.Variant.newString(@tagName(self.sort_key)));
        _ = gio.SimpleAction.signals.change_state.connect(self.sort_action, *FilesWindow, &onSortChosen, self, .{});
        self.window.as(gio.ActionMap).addAction(self.sort_action.as(gio.Action));

        const menu = gio.Menu.new();
        const views = gio.Menu.new();
        views.append(common.tr("Details"), "win.view-details");
        views.append(common.tr("List"), "win.view-list");
        views.append(common.tr("Small Icons"), "win.view-small");
        views.append(common.tr("Medium Icons"), "win.view-medium");
        views.append(common.tr("Large Icons"), "win.view-large");
        menu.appendSection(null, views.as(gio.MenuModel));
        const sorts = gio.Menu.new();
        sorts.append(common.tr("A\u{2013}Z"), "win.sort::name-asc");
        sorts.append(common.tr("Z\u{2013}A"), "win.sort::name-desc");
        sorts.append(common.tr("Last Modified"), "win.sort::modified-desc");
        sorts.append(common.tr("First Modified"), "win.sort::modified-asc");
        sorts.append(common.tr("Size"), "win.sort::size-desc");
        sorts.append(common.tr("Type"), "win.sort::kind-asc");
        menu.appendSection(common.tr("Sort"), sorts.as(gio.MenuModel));
        const extra = gio.Menu.new();
        extra.append(common.tr("Show Hidden Files"), "win.toggle-hidden");
        menu.appendSection(null, extra.as(gio.MenuModel));

        const arrow = gtk.MenuButton.new();
        arrow.setMenuModel(menu.as(gio.MenuModel));
        arrow.as(gtk.Widget).setTooltipText(common.tr("View and sort options"));

        const box = gtk.Box.new(.horizontal, 0);
        box.as(gtk.Widget).addCssClass("linked");
        box.append(self.view_toggle.as(gtk.Widget));
        box.append(arrow.as(gtk.Widget));
        return box.as(gtk.Widget);
    }

    /// The toggle shows what clicking it switches to.
    pub fn syncViewToggle(self: *FilesWindow) void {
        const in_list = self.view_mode == .details or self.view_mode == .list;
        self.view_toggle.setIconName(if (in_list) "view-grid-symbolic" else "view-list-symbolic");
    }

    pub fn onViewToggle(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        const in_list = self.view_mode == .details or self.view_mode == .list;
        self.setViewMode(if (in_list) self.last_icon_mode else .details);
    }

    pub fn onSortChosen(action: *gio.SimpleAction, value: ?*glib.Variant, self: *FilesWindow) callconv(.c) void {
        const v = value orelse return;
        const key = std.meta.stringToEnum(SortKey, std.mem.span(v.getString(null))) orelse return;
        action.setState(v);
        self.applySort(key);
    }

    /// Sorts every tab by `key` and remembers it.
    pub fn applySort(self: *FilesWindow, key: SortKey) void {
        self.sort_key = key;
        sortColumnView(self.column_view, key);
        for (self.tabs.items, 0..) |t, i| if (i != self.active_tab) sortColumnView(t.column_view, key);
        self.config.setString("files", "sort", @tagName(key)) catch {};
        self.syncSortChecks();
    }

    pub fn syncSortChecks(self: *FilesWindow) void {
        inline for (@typeInfo(SortKey).@"enum".field_names) |name| {
            common.menubar.setChecked(self.window, "sort-" ++ name, self.sort_key == @field(SortKey, name));
        }
    }

    pub fn sortColumnView(view: *gtk.ColumnView, key: SortKey) void {
        const list = view.getColumns();
        for (columns, 0..) |kind, i| {
            if (kind != key.column()) continue;
            const item: *gobject.Object = @ptrCast(@alignCast(list.getItem(@intCast(i)) orelse return));
            defer item.unref();
            const column: *gtk.ColumnViewColumn = @ptrCast(item);
            view.sortByColumn(column, key.order());
        }
    }

    /// A column header was clicked: tick the matching sort in the menu.
    pub fn onSorterChanged(sorter: *gtk.Sorter, _: gtk.SorterChange, self: *FilesWindow) callconv(.c) void {
        if (self.closing or sorter != self.column_view.getSorter()) return;
        const view_sorter: *gtk.ColumnViewSorter = @ptrCast(@alignCast(sorter));
        const column = view_sorter.getPrimarySortColumn() orelse return;
        const list = self.column_view.getColumns();
        var i: u32 = 0;
        while (i < columns.len) : (i += 1) {
            const item: *gobject.Object = @ptrCast(@alignCast(list.getItem(i) orelse continue));
            defer item.unref();
            if (@as(*gtk.ColumnViewColumn, @ptrCast(item)) != column) continue;
            const key = SortKey.from(columns[i], view_sorter.getPrimarySortOrder()) orelse return;
            if (key == self.sort_key) return;
            self.sort_key = key;
            self.sort_action.setState(glib.Variant.newString(@tagName(key)));
            self.config.setString("files", "sort", @tagName(key)) catch {};
            self.syncSortChecks();
            return;
        }
    }

    pub fn syncViewChecks(self: *FilesWindow) void {
        inline for (@typeInfo(ViewMode).@"enum".field_names) |name| {
            common.menubar.setChecked(self.window, "view-" ++ name, self.view_mode == @field(ViewMode, name));
        }
    }

    /// Shows `mode` in one tab's stack; icon modes get a fresh item factory.
    pub fn applyViewTo(self: *FilesWindow, stack: *gtk.Stack, grid: *gtk.GridView) void {
        if (self.view_mode == .details) return stack.setVisibleChildName("list");
        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, *FilesWindow, &onGridSetup, self, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, *FilesWindow, &onGridBind, self, .{});
        _ = gtk.SignalListItemFactory.signals.unbind.connect(factory, *FilesWindow, &onCellUnbind, self, .{});
        _ = gtk.SignalListItemFactory.signals.teardown.connect(factory, *FilesWindow, &onCellTeardown, self, .{});
        grid.setFactory(factory.as(gtk.ListItemFactory));
        grid.setMaxColumns(if (self.view_mode == .list) 1 else 12);
        stack.setVisibleChildName("grid");
    }

    // ---- shortcuts -------------------------------------------------------

    const Shortcut = struct { trigger: [:0]const u8, action: []const u8 };
    const shortcuts = [_]Shortcut{
        .{ .trigger = "<Control>z", .action = "undo" },
        .{ .trigger = "<Control><Shift>z", .action = "redo" },
        .{ .trigger = "<Control>y", .action = "redo" },
        .{ .trigger = "<Control>c", .action = "copy" },
        .{ .trigger = "<Control>x", .action = "cut" },
        .{ .trigger = "<Control>v", .action = "paste" },
        .{ .trigger = "F2", .action = "rename" },
        .{ .trigger = "space", .action = "preview" },
        .{ .trigger = "<Shift>F2", .action = "rename-many" },
        .{ .trigger = "Delete", .action = "trash" },
        .{ .trigger = "<Shift>Delete", .action = "delete-permanent" },
        .{ .trigger = "<Control>equal", .action = "zoom-in" },
        .{ .trigger = "<Control>KP_Add", .action = "zoom-in" },
        .{ .trigger = "<Control>KP_Subtract", .action = "zoom-out" },
        .{ .trigger = "<Control>KP_0", .action = "zoom-reset" },
        .{ .trigger = "<Control>h", .action = "toggle-hidden" },
        .{ .trigger = "<Control><Shift>f", .action = "search-subfolders" },
        .{ .trigger = "<Control><Shift>n", .action = "new-folder" },
        .{ .trigger = "<Control><Shift>c", .action = "copy-location" },
        .{ .trigger = "<Control><Shift>m", .action = "link" },
        .{ .trigger = "<Control>d", .action = "bookmark" },
        .{ .trigger = "<Alt>Return", .action = "properties" },
        .{ .trigger = "<Control>l", .action = "focus-path" },
        .{ .trigger = "<Alt>Left", .action = "back" },
        .{ .trigger = "<Alt>Right", .action = "forward" },
        .{ .trigger = "<Alt>Up", .action = "up" },
        .{ .trigger = "BackSpace", .action = "up" },
        .{ .trigger = "<Control>w", .action = "close-tab" },
        .{ .trigger = "<Control>t", .action = "new-tab" },
        .{ .trigger = "<Control>q", .action = "close" },
        .{ .trigger = "Menu", .action = "context-menu" },
        .{ .trigger = "<Shift>F10", .action = "context-menu" },
    };

    pub fn installShortcuts(self: *FilesWindow) void {
        const controller = gtk.ShortcutController.new();
        controller.as(gtk.EventController).setPropagationPhase(.capture);
        inline for (shortcuts) |s| {
            const trigger = gtk.ShortcutTrigger.parseString(s.trigger);
            const action = gtk.CallbackAction.new(onShortcut, @ptrCast(@constCast(&s)), null);
            controller.addShortcut(gtk.Shortcut.new(trigger, @ptrCast(action)));
        }
        controller.as(gtk.EventController).setPropagationPhase(.capture);
        self.window.as(gtk.Widget).addController(controller.as(gtk.EventController));
        windowRegistry(self);
    }

    /// The shortcut callback only gets the widget, so find the window through
    /// object data.
    pub fn windowRegistry(self: *FilesWindow) void {
        self.window.as(gobject.Object).setData("dkde-files-window", self);
    }

    pub fn onShortcut(widget: *gtk.Widget, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) c_int {
        const shortcut: *const Shortcut = @ptrCast(@alignCast(data.?));
        const obj: *gobject.Object = @ptrCast(widget);
        const self: *FilesWindow = @ptrCast(@alignCast(obj.getData("dkde-files-window") orelse return 0));

        // The terminal panel gets every key: Ctrl+C interrupts there, Delete and BackSpace edit the line.
        if (self.terminalFocused()) return 0;
        // Keys that change or remove files are for the list: with focus on the sidebar, the path bar or a
        // tab button the selected files are not what the user pointed at.
        if (self.focusAwayFromFiles()) for (away_keys) |name| if (std.mem.eql(u8, shortcut.action, name)) return 0;
        // Typing in an entry must keep its own editing keys.
        if (self.isEditing() and !std.mem.startsWith(u8, shortcut.trigger, "<Control>")) return 0;
        // ...including copy, cut and paste of text.
        if (self.isEditing() and (std.mem.eql(u8, shortcut.action, "copy") or
            std.mem.eql(u8, shortcut.action, "cut") or std.mem.eql(u8, shortcut.action, "paste") or
            std.mem.eql(u8, shortcut.action, "undo") or std.mem.eql(u8, shortcut.action, "redo"))) return 0;

        const eql = std.mem.eql;
        if (eql(u8, shortcut.action, "focus-path")) {
            self.path_stack.setVisibleChildName("entry");
            _ = self.path_entry.as(gtk.Widget).grabFocus();
        } else if (eql(u8, shortcut.action, "back")) self.goBack() else if (eql(u8, shortcut.action, "forward")) self.goForward() else if (eql(u8, shortcut.action, "up")) self.goUp() else if (eql(u8, shortcut.action, "close")) self.window.as(gtk.Window).close() else if (eql(u8, shortcut.action, "context-menu")) {
            const picked = self.selection.as(gtk.SelectionModel).getSelection();
            defer picked.unref();
            self.showContextMenu(self.view_stack.as(gtk.Widget), 24, 24, picked.getSize() > 0);
        } else self.perform(shortcut.action, null);
        return 1;
    }

    /// Does the keyboard focus sit in the terminal panel?
    pub fn terminalFocused(self: *FilesWindow) bool {
        var w: ?*gtk.Widget = self.window.as(gtk.Window).getFocus();
        const panel = self.term_panel.widget();
        while (w) |x| : (w = x.getParent()) {
            if (x == panel) return true;
        }
        return false;
    }

    /// Keys that cut, rename or remove the selected files.
    const away_keys = [_][:0]const u8{ "cut", "rename", "trash", "delete-permanent", "preview" };

    /// Does the keyboard focus sit in the sidebar, the path bar or the tab row, not in the file list?
    pub fn focusAwayFromFiles(self: *FilesWindow) bool {
        var w: ?*gtk.Widget = self.window.as(gtk.Window).getFocus();
        const list = self.view_stack.as(gtk.Widget);
        const side = self.sidebar.as(gtk.Widget);
        const path = self.path_stack.as(gtk.Widget);
        const tabs = self.notebook.as(gtk.Widget);
        var in_tabs = false;
        while (w) |x| : (w = x.getParent()) {
            if (x == list) return false;
            if (x == side or x == path) return true;
            if (x == tabs) in_tabs = true;
        }
        return in_tabs;
    }

    /// Menu actions whose keys act on files: a text field uses the same keys, and so does the terminal.
    const file_keys = [_][:0]const u8{ "cut", "copy", "paste", "rename", "trash", "delete-permanent" };
    /// And the others the terminal uses for itself (Ctrl+H, Ctrl+D, Ctrl+L, Ctrl+W, Ctrl+Q, Ctrl+T...).
    const terminal_keys = [_][:0]const u8{ "new-tab", "new-folder", "close-tab", "close", "search-subfolders", "focus-path", "bookmark", "properties", "back", "forward", "up", "toggle-hidden" };

    /// A menu item's shortcut takes its key before the focused widget sees it, whatever the capture
    /// handler above leaves alone. So the actions are off while their keys belong to someone else.
    pub fn onFocusWidgetChanged(_: *gtk.ApplicationWindow, _: *gobject.ParamSpec, self: *FilesWindow) callconv(.c) void {
        if (self.closing) return;
        const terminal = self.terminalFocused();
        self.enableActions(&file_keys, !terminal and !self.isEditing());
        // The keys that remove files are only for the list: off while focus is elsewhere in the window.
        if (self.focusAwayFromFiles()) self.enableActions(&away_keys, false);
        self.enableActions(&terminal_keys, !terminal);
    }

    pub fn enableActions(self: *FilesWindow, names: []const [:0]const u8, enabled: bool) void {
        const map = self.window.as(gio.ActionMap);
        for (names) |name| {
            const found = map.lookupAction(name) orelse continue;
            const simple: *gio.SimpleAction = @ptrCast(@alignCast(found));
            simple.setEnabled(@intFromBool(enabled));
        }
    }

    pub fn isEditing(self: *FilesWindow) bool {
        const focus = self.window.as(gtk.Window).getFocus() orelse return false;
        return gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(focus)), gtk.Editable.getGObjectType()) != 0;
    }

    // ---- signal handlers -------------------------------------------------

    pub fn onActivate(_: *gtk.ColumnView, position: c_uint, self: *FilesWindow) callconv(.c) void {
        self.activateAt(position);
    }

    pub fn onGridActivate(_: *gtk.GridView, position: c_uint, self: *FilesWindow) callconv(.c) void {
        self.activateAt(position);
    }

    pub fn activateAt(self: *FilesWindow, position: c_uint) void {
        const model = self.selection.as(gio.ListModel);
        const obj: *gobject.Object = @ptrCast(@alignCast(model.getItem(position) orelse return));
        defer obj.unref();
        const info: *gio.FileInfo = @ptrCast(obj);
        const file = fileOf(info) orelse return;
        if (info.getFileType() == .directory) self.go(file, true) else self.openFile(file);
    }

    pub fn onItemsChanged(_: *gio.ListModel, _: c_uint, _: c_uint, _: c_uint, self: *FilesWindow) callconv(.c) void {
        if (!self.closing) self.updateStatus();
    }

    pub fn onSelectionChanged(_: *gtk.SelectionModel, _: c_uint, _: c_uint, self: *FilesWindow) callconv(.c) void {
        if (!self.closing) self.updateStatus();
    }

    pub fn onBackClicked(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        self.goBack();
    }

    pub fn onForwardClicked(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        self.goForward();
    }

    pub fn onUpClicked(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        self.goUp();
    }

    pub fn onToggleView(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        self.toggleView();
    }

    const CrumbCtx = struct { window: *FilesWindow, path: [:0]u8 };

    /// The crumbs changed size: scroll to the end once layout is done (a value
    /// set during layout is overwritten by the viewport).
    pub fn onCrumbRangeChanged(adjustment: *gtk.Adjustment, _: ?*anyopaque) callconv(.c) void {
        _ = glib.idleAddFull(glib.PRIORITY_DEFAULT_IDLE, scrollCrumbsToEnd, adjustment.as(gobject.Object).ref(), unrefObject);
    }

    pub fn scrollCrumbsToEnd(data: ?*anyopaque) callconv(.c) c_int {
        const adjustment: *gtk.Adjustment = @ptrCast(@alignCast(data.?));
        adjustment.setValue(adjustment.getUpper() - adjustment.getPageSize());
        return 0;
    }

    pub fn unrefObject(data: ?*anyopaque) callconv(.c) void {
        const object: *gobject.Object = @ptrCast(@alignCast(data.?));
        object.unref();
    }

    pub fn onCrumbClicked(_: *gtk.Button, ctx: *CrumbCtx) callconv(.c) void {
        ctx.window.goLocation(ctx.path);
    }

    pub fn onPathEntryActivate(entry: *gtk.Entry, self: *FilesWindow) callconv(.c) void {
        self.goPath(std.mem.span(entry.as(gtk.Editable).getText()));
        _ = self.view_stack.as(gtk.Widget).grabFocus();
    }

    /// The path field lost focus inside the window: back to the crumbs, and
    /// drop what was typed. Switching to another window keeps the field as it
    /// is, so a path can be copied from elsewhere.
    pub fn onPathEntryLeave(_: *gtk.EventControllerFocus, self: *FilesWindow) callconv(.c) void {
        if (self.window.as(gtk.Window).isActive() == 0) return;
        if (!std.mem.eql(u8, std.mem.span(self.path_stack.getVisibleChildName() orelse ""), "entry")) return;
        self.path_stack.setVisibleChildName("crumbs");
        self.resetPathEntry();
    }

    /// The path field shows the current location again.
    pub fn resetPathEntry(self: *FilesWindow) void {
        if (self.current.getPath()) |path| {
            defer glib.free(path);
            self.path_entry.as(gtk.Editable).setText(path);
        } else {
            const uri = self.current.getUri();
            defer glib.free(uri);
            self.path_entry.as(gtk.Editable).setText(uri);
        }
    }

    pub fn onPathEntryKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, self: *FilesWindow) callconv(.c) c_int {
        if (keyval == gdk.KEY_Escape) {
            self.path_stack.setVisibleChildName("crumbs");
            self.resetPathEntry();
            _ = self.view_stack.as(gtk.Widget).grabFocus();
            return 1;
        }
        return 0;
    }

    pub fn onSearchChanged(_: *gtk.SearchEntry, self: *FilesWindow) callconv(.c) void {
        if (!self.syncing_search and !self.closing) self.applySearch();
    }

    pub fn onSubfoldersToggled(button: *gtk.ToggleButton, self: *FilesWindow) callconv(.c) void {
        if (self.syncing_search or self.closing) return;
        self.find.subfolders = button.getActive() != 0;
        self.syncSearchWidgets();
        self.applySearch();
        _ = self.search.as(gtk.Widget).grabFocus();
    }

    pub fn onStopSearchClicked(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        self.find.results.stop();
    }

    /// Sets the search widgets to the active tab's search.
    pub fn syncSearchWidgets(self: *FilesWindow) void {
        const find = self.find;
        self.syncing_search = true;
        defer self.syncing_search = false;
        const editable = self.search.as(gtk.Editable);
        if (!std.mem.eql(u8, std.mem.span(editable.getText()), find.text)) editable.setText(find.text);
        self.subfolders_button.setActive(@intFromBool(find.subfolders));
        // Trash is restored by the name at its top level, so nothing deeper is offered.
        const trash = self.isInTrash();
        self.subfolders_button.as(gtk.Widget).setSensitive(@intFromBool(!trash));
        self.search.setPlaceholderText(if (find.subfolders and !trash) common.tr("Search here and below") else common.tr("Search this folder"));
    }

    /// Brings the views in line with the search box, the Subfolders button and
    /// the hidden files setting. Does nothing when they already are.
    pub fn applySearch(self: *FilesWindow) void {
        const find = self.find;
        const text = std.mem.span(self.search.as(gtk.Editable).getText());
        const deep = find.subfolders and text.len > 0 and !self.isInTrash();
        const same_text = std.mem.eql(u8, text, find.text);
        if (same_text and deep == find.showing_results and (!deep or find.hidden == self.show_hidden)) return;

        if (!same_text) {
            const copy = std.heap.c_allocator.dupeSentinel(u8, text, 0) catch return;
            std.heap.c_allocator.free(find.text);
            find.text = copy;
            if (find.matcher) |m| m.deinit();
            find.matcher = search_mod.Matcher.init(find.text);
        }
        const was = find.showing_results;
        find.showing_results = deep;
        find.hidden = self.show_hidden;
        if (deep) find.results.start(self.current, find.text, self.show_hidden, 300);
        if (deep != was) {
            _ = self.selection.as(gtk.SelectionModel).unselectAll();
            const shown = if (deep) find.results.store else self.folder.store;
            find.filtered.setModel(shown.as(gio.ListModel));
            find.location_column.setVisible(@intFromBool(deep));
        }
        if (!deep) find.results.clear();
        self.filter.as(gtk.Filter).changed(.different);
        self.updateStatus();
    }

    pub fn onResultsChanged(data: *anyopaque) void {
        const find: *TabSearch = @ptrCast(@alignCast(data));
        if (find == find.window.find) find.window.updateStatus();
    }

    pub fn onResultsChanging(data: *anyopaque, done: bool) void {
        const find: *TabSearch = @ptrCast(@alignCast(data));
        if (find == find.window.find and find.showing_results) find.window.keepAtTop(done);
    }

    pub fn onMoved(data: *anyopaque, sources: []const *gio.File) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data));
        for (self.tabs.items) |tab| tab.find.results.prune(sources);
    }

    /// A file went away: it leaves every tab's search results.
    pub fn forgetFile(self: *FilesWindow, file: *gio.File) void {
        for (self.tabs.items) |tab| tab.find.results.removed(file);
    }

    /// Shows the folder a search result is in, with the result selected.
    pub fn showInFolder(self: *FilesWindow) void {
        const file = self.singleSelected() orelse return;
        const parent = file.getParent() orelse return file.as(gobject.Object).unref();
        defer parent.as(gobject.Object).unref();
        if (self.reveal) |old| old.as(gobject.Object).unref();
        self.reveal = file;
        self.go(parent, true);
    }

    pub fn revealIn(self: *FilesWindow, folder: *folder_model.Folder) void {
        const file = self.reveal orelse return;
        self.reveal = null;
        defer file.as(gobject.Object).unref();
        const parent = file.getParent() orelse return;
        defer parent.as(gobject.Object).unref();
        const listed = folder.file orelse return;
        if (parent.equal(listed) == 0) return;
        const model = self.selection.as(gio.ListModel);
        for (0..model.getNItems()) |i| {
            const object: *gobject.Object = @ptrCast(@alignCast(model.getItem(@intCast(i)) orelse continue));
            defer object.unref();
            const own = fileOf(@ptrCast(object)) orelse continue;
            if (own.equal(file) == 0) continue;
            _ = self.selection.as(gtk.SelectionModel).selectItem(@intCast(i), 1);
            if (self.view_mode == .details) self.column_view.scrollTo(@intCast(i), null, .{}, null) else self.grid_view.scrollTo(@intCast(i), .{}, null);
            return;
        }
    }

    pub fn onSearchStop(entry: *gtk.SearchEntry, self: *FilesWindow) callconv(.c) void {
        entry.as(gtk.Editable).setText("");
        _ = self.view_stack.as(gtk.Widget).grabFocus();
    }

    pub fn onSidebarActivated(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *FilesWindow) callconv(.c) void {
        const index: usize = @intCast(row.getIndex());
        if (index >= self.sidebar_paths.items.len) return;
        if (self.sidebar_paths.items[index]) |path| {
            if (std.mem.eql(u8, path, connect_row)) return self.connectDialog();
            if (std.mem.startsWith(u8, path, volume_prefix)) return self.mountVolume(path[volume_prefix.len..]);
            self.goLocation(path);
        }
    }

    pub fn ejectDevice(self: *FilesWindow, uri: []const u8) void {
        const uriz = self.allocator.dupeSentinel(u8, uri, 0) catch return;
        defer self.allocator.free(uriz);
        const file = gio.File.newForUri(uriz);
        defer file.as(gobject.Object).unref();
        const mount = file.findEnclosingMount(null, null) orelse return;
        defer mount.as(gobject.Object).unref();
        const operation = gtk.MountOperation.new(self.window.as(gtk.Window));
        defer operation.as(gobject.Object).unref();
        mount.unmountWithOperation(.{}, operation.as(gio.MountOperation), null, onEjected, self);
        self.status.setText(common.tr("Disconnecting\u{2026}"));
    }

    pub fn onEjected(source: ?*gobject.Object, result: *gio.AsyncResult, raw: ?*anyopaque) callconv(.c) void {
        const self: *FilesWindow = @ptrCast(@alignCast(raw.?));
        const mount: *gio.Mount = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        _ = mount.unmountWithOperationFinish(result, &err);
        if (err) |e| {
            defer e.free();
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Could not disconnect"), if (e.f_message) |m| std.mem.span(m) else null);
        }
        self.updateStatus();
    }

    const SideKind = enum { open, new_tab, new_window, terminal, remove_bookmark, rename_bookmark, reset_bookmark, bookmark_up, bookmark_down, disconnect, unmount };
    const SideAction = struct { window: *FilesWindow, popover: *gtk.Popover, path: [:0]u8, kind: SideKind };

    pub fn onSideAction(_: *gtk.Button, ctx: *SideAction) callconv(.c) void {
        const self = ctx.window;
        ctx.popover.popdown();
        const path: []const u8 = ctx.path;
        switch (ctx.kind) {
            .open => self.goLocation(path),
            .new_tab => {
                const file = if (isRemote(path)) gio.File.newForUri(ctx.path.ptr) else gio.File.newForPath(ctx.path.ptr);
                defer file.as(gobject.Object).unref();
                self.addTab(file);
            },
            .new_window => common.appinfo.spawnIn(self.allocator, &.{ "dkde-files", path }, if (isRemote(path)) "/" else path),
            .terminal => common.appinfo.spawnIn(self.allocator, &.{"dkde-term"}, path),
            .remove_bookmark => self.removeBookmark(path),
            .rename_bookmark => self.renameBookmark(path),
            .reset_bookmark => {
                self.setBookmarkLabel(path, null);
                self.rebuildSidebar();
            },
            .bookmark_up => self.moveBookmark(path, -1),
            .bookmark_down => self.moveBookmark(path, 1),
            .disconnect => self.ejectDevice(path),
            .unmount => self.unmountPath(path),
        }
    }

    pub fn onSideActionDestroy(_: *gtk.Button, ctx: *SideAction) callconv(.c) void {
        std.heap.c_allocator.free(ctx.path);
        std.heap.c_allocator.destroy(ctx);
    }

    pub fn sideItem(self: *FilesWindow, box: *gtk.Box, popover: *gtk.Popover, label: [:0]const u8, path: []const u8, kind: SideKind) void {
        const button = gtk.Button.newWithLabel(label);
        button.setHasFrame(0);
        if (button.getChild()) |child| {
            const l: *gtk.Label = @ptrCast(child);
            l.setXalign(0);
        }
        const ctx = std.heap.c_allocator.create(SideAction) catch return;
        const owned = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch {
            std.heap.c_allocator.destroy(ctx);
            return;
        };
        ctx.* = .{ .window = self, .popover = popover, .path = owned, .kind = kind };
        _ = gtk.Button.signals.clicked.connect(button, *SideAction, &onSideAction, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(button, *SideAction, &onSideActionDestroy, ctx, .{});
        box.append(button.as(gtk.Widget));
    }

    /// Right-click on a place in the sidebar (a default folder, a bookmark, a device): where to open it,
    /// and removing a bookmark or disconnecting a device.
    pub fn onSidebarRightClick(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *FilesWindow) callconv(.c) void {
        const row = self.sidebar.getRowAtY(@intFromFloat(y)) orelse return;
        const index: usize = @intCast(row.getIndex());
        if (index >= self.sidebar_bookmark.items.len) return;
        const path = self.sidebar_paths.items[index] orelse return;
        if (std.mem.eql(u8, path, connect_row)) return;
        if (std.mem.startsWith(u8, path, volume_prefix)) return;
        const remote = isRemote(path);

        const parent = gesture.as(gtk.EventController).getWidget() orelse return;
        const popover = gtk.Popover.new();
        popover.as(gtk.Widget).addCssClass("dkde-context-menu");
        popover.as(gtk.Widget).setParent(parent);
        popover.setHasArrow(0);
        const rect: gdk.Rectangle = .{ .f_x = @intFromFloat(x), .f_y = @intFromFloat(y), .f_width = 1, .f_height = 1 };
        popover.setPointingTo(&rect);
        _ = gtk.Popover.signals.closed.connect(popover, *FilesWindow, &onMenuClosed, self, .{});
        const box = gtk.Box.new(.vertical, 0);
        self.sideItem(box, popover, common.tr("Open"), path, .open);
        self.sideItem(box, popover, common.tr("Open in new tab"), path, .new_tab);
        self.sideItem(box, popover, common.tr("Open in new window"), path, .new_window);
        if (!remote) self.sideItem(box, popover, common.tr("Open in terminal"), path, .terminal);
        if (self.sidebar_bookmark.items[index]) {
            self.sideItem(box, popover, common.tr("Rename\u{2026}"), path, .rename_bookmark);
            self.sideItem(box, popover, common.tr("Use the folder\u{2019}s name"), path, .reset_bookmark);
            self.sideItem(box, popover, common.tr("Move up"), path, .bookmark_up);
            self.sideItem(box, popover, common.tr("Move down"), path, .bookmark_down);
            self.sideItem(box, popover, common.tr("Remove from bookmarks"), path, .remove_bookmark);
        }
        if (remote and isDeviceScheme(pure.schemeOf(path))) self.sideItem(box, popover, common.tr("Disconnect"), path, .disconnect);
        if (!remote and (std.mem.startsWith(u8, path, "/media/") or std.mem.startsWith(u8, path, "/mnt/") or std.mem.startsWith(u8, path, "/run/media/"))) self.sideItem(box, popover, common.tr("Unmount"), path, .unmount);
        popover.setChild(box.as(gtk.Widget));
        popover.popup();
    }
};

test {
    _ = @import("archive.zig");
}
