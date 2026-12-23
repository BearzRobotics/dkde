// SPDX-License-Identifier: GPL-2.0-or-later
//! The file manager window (SPEC.md 5.4).

const std = @import("std");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");
const termembed = @import("termembed");

const archive = @import("archive.zig");
const arc = @import("arc.zig");
const context = @import("context.zig");
const clipboard = @import("clipboard.zig");
const ops = @import("ops.zig");
const folder_model = @import("folder.zig");
const progress = @import("progress.zig");
const props = @import("props.zig");
const pure = @import("pure.zig");
const ownership = @import("ownership.zig");
const trashcan = @import("trash.zig");
const removal = @import("removal.zig");
const search_mod = @import("search.zig");
const thumbs_mod = @import("thumbs.zig");
const undo = @import("undo.zig");
const bulkui = @import("bulkui.zig");
const preview = @import("preview.zig");

const log = std.log.scoped(.files);

const list_attributes = "standard::name,standard::display-name,standard::type,standard::icon," ++
    "thumbnail::path,thumbnail::is-valid,thumbnail::failed," ++
    "standard::content-type,standard::size,standard::is-hidden,standard::is-backup," ++
    "time::modified,access::can-rename,access::can-delete,unix::mode";

/// Sidebar target that opens the Connect to Server dialog instead of a folder.
const connect_row = "dkde:connect-server";
/// A sidebar entry for a partition that is not mounted yet: "dev:/dev/sdb1".
const volume_prefix = "dev:";

const Volume = struct { dev: [:0]u8, label: [:0]u8, fstype: [:0]u8, removable: bool };

const Column = enum { name, size, kind, modified };

/// Sort orders offered by the view button; the tag names are the `sort`
/// values in files.toml.
const SortKey = enum {
    @"name-asc",
    @"name-desc",
    @"modified-desc",
    @"modified-asc",
    @"size-desc",
    @"kind-asc",

    fn column(self: SortKey) Column {
        return switch (self) {
            .@"name-asc", .@"name-desc" => .name,
            .@"modified-desc", .@"modified-asc" => .modified,
            .@"size-desc" => .size,
            .@"kind-asc" => .kind,
        };
    }

    fn order(self: SortKey) gtk.SortType {
        return switch (self) {
            .@"name-asc", .@"modified-asc", .@"kind-asc" => .ascending,
            else => .descending,
        };
    }

    /// The key for a column clicked in the details view, when the menu has one.
    fn from(kind: Column, order_: gtk.SortType) ?SortKey {
        inline for (@typeInfo(SortKey).@"enum".field_names) |name| {
            const key = @field(SortKey, name);
            if (key.column() == kind and key.order() == order_) return key;
        }
        return null;
    }
};

/// How a folder is shown (SPEC.md 5.4). The tag names are the `view` values in files.toml.
const ViewMode = enum {
    details,
    list,
    small,
    medium,
    large,

    fn parse(text: []const u8) ViewMode {
        if (std.mem.eql(u8, text, "grid")) return .medium; // the older setting
        return std.meta.stringToEnum(ViewMode, text) orelse .details;
    }
};
const columns = [_]Column{ .name, .size, .kind, .modified };

/// A tab's search. The tab's filter owns it, so it lives as long as anything
/// can ask the filter about a file.
const TabSearch = struct {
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

    fn create(window: *FilesWindow) *TabSearch {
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
    fn free(data: ?*anyopaque) callconv(.c) void {
        const self: *TabSearch = @ptrCast(@alignCast(data.?));
        if (self.matcher) |m| m.deinit();
        std.heap.c_allocator.free(self.text);
        std.heap.c_allocator.destroy(self);
    }
};

/// Everything that belongs to one tab. The window's own fields of the same
/// names always hold the *active* tab's state; switching tabs swaps them.
const Tab = struct {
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

extern fn utimensat(dirfd: c_int, path: [*:0]const u8, times: ?*const anyopaque, flags: c_int) c_int;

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
            if (archive.kindOf(std.mem.span(n)) != null and start_file.queryFileType(.{}, null) != .directory) {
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
            const kind = start_file.queryFileType(.{}, null);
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
    fn pruneArchiveCache(self: *FilesWindow) void {
        const cache = self.archiveCache() orelse return;
        defer self.allocator.free(cache);
        const cachez = self.allocator.dupeSentinel(u8, cache, 0) catch return;
        defer self.allocator.free(cachez);
        // Nothing has been opened yet.
        if (glib.fileTest(cachez, .{ .is_dir = true }) == 0) return;
        common.proc.run(FilesWindow, self.proc_guard, &.{ "sh", "-c", pure.prune_archive_cache, "sh", cache }, onPruned);
    }

    fn onPruned(_: *FilesWindow, _: bool, _: []const u8) void {}

    fn onDevicesChanged(_: *gio.VolumeMonitor, _: *gobject.Object, self: *FilesWindow) callconv(.c) void {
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

    // ---- unmounted partitions ------------------------------------------------------------------

    fn onVolumesTick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *FilesWindow = @ptrCast(@alignCast(data.?));
        self.refreshVolumes();
        return 1;
    }

    fn freeVolumes(self: *FilesWindow) void {
        for (self.volumes.items) |v| {
            self.allocator.free(v.dev);
            self.allocator.free(v.label);
            self.allocator.free(v.fstype);
        }
        self.volumes.clearRetainingCapacity();
    }

    fn refreshVolumes(self: *FilesWindow) void {
        if (!common.proc.hasProgram("lsblk")) return;
        if (self.volumes_busy) return;
        self.volumes_busy = true;
        common.proc.run(FilesWindow, self.proc_guard, &.{ "lsblk", "-J", "-p", "-o", "NAME,TYPE,FSTYPE,LABEL,MOUNTPOINT,HOTPLUG,RM,PARTTYPE,UUID" }, onVolumesRead);
    }

    fn onVolumesRead(self: *FilesWindow, ok: bool, out: []const u8) void {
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

    fn jsonString(object: std.json.ObjectMap, key: []const u8) []const u8 {
        const v = object.get(key) orelse return "";
        return switch (v) {
            .string => |t| t,
            else => "",
        };
    }

    fn jsonTrue(object: std.json.ObjectMap, key: []const u8) bool {
        const v = object.get(key) orelse return false;
        return switch (v) {
            .bool => |b| b,
            .string => |t| std.mem.eql(u8, t, "1") or std.mem.eql(u8, t, "true"),
            else => false,
        };
    }

    /// The filesystem ids that are mounted. A btrfs over several partitions names a mount point on one
    /// of them only; the others are not to be offered.
    fn collectMounted(self: *FilesWindow, node: std.json.Value, out: *std.StringHashMapUnmanaged(void)) void {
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
    fn collectVolumes(self: *FilesWindow, node: std.json.Value, removable: bool, mounted: *const std.StringHashMapUnmanaged(void), out: *std.ArrayList(Volume)) void {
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
    fn mountVolume(self: *FilesWindow, dev: []const u8) void {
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
    fn freeMountFolder(self: *FilesWindow, folder: []const u8) ?[:0]u8 {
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
    fn mountedAt(self: *FilesWindow, path: []const u8) ?[]u8 {
        const info = (common.fsio.readFile(self.allocator, "/proc/self/mountinfo", 4 << 20) catch return null) orelse return null;
        defer self.allocator.free(info);
        return pure.mountSource(self.allocator, info, path) catch null;
    }

    fn onUdisksMounted(self: *FilesWindow, ok: bool, out: []const u8) void {
        self.updateStatus();
        self.refreshVolumes();
        if (!ok) return common.dialogs.showError(self.window.as(gtk.Window), common.tr("Could not mount the drive"), common.proc.lastErrorDetail());
        // "Mounted /dev/sdb1 at /run/media/user/LABEL"
        const at = std.mem.indexOf(u8, out, " at ") orelse return;
        const path = std.mem.trim(u8, out[at + 4 ..], " \n\r.");
        self.rebuildSidebar();
        self.goPath(path);
    }

    fn onElevatedMount(self: *FilesWindow, outcome: common.elevate.Outcome, message: []const u8) void {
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

    fn errorText(self: *FilesWindow, title: [:0]const u8, message: []const u8) void {
        var buf: [420]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{message[0..@min(message.len, 400)]}, 0) catch null;
        common.dialogs.showError(self.window.as(gtk.Window), title, text);
    }

    /// What udisks mounted for the person it also unmounts for them, with no password. Anything else, or
    /// with no udisks, goes through the administrator's umount.
    fn unmountPath(self: *FilesWindow, path: []const u8) void {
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

    fn unmountAsAdministrator(self: *FilesWindow, path: []const u8) void {
        common.elevate.run(self.window.as(gtk.Window), "Unmount a drive", &.{ "umount", path }, "", FilesWindow, onElevatedUnmount, self);
    }

    fn onUdisksUnmounted(self: *FilesWindow, ok: bool, out: []const u8) void {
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

    fn onElevatedUnmount(self: *FilesWindow, outcome: common.elevate.Outcome, message: []const u8) void {
        self.refreshVolumes();
        self.rebuildSidebar();
        if (outcome == .failed) self.errorText(common.tr("Could not unmount the drive"), message);
    }

    /// Closing ends the program, which would cut a copy or move off partway: ask first.
    fn onCloseRequest(_: *gtk.Window, self: *FilesWindow) callconv(.c) c_int {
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

    fn onCloseAnswer(self: *FilesWindow, index: c_int) void {
        if (index != 1) return;
        if (self.operations.running() == 0) return self.window.as(gtk.Window).destroy();
        self.operations.when_idle = .{ .data = self, .call = closeNow };
        self.operations.cancelAll();
    }

    fn closeNow(data: *anyopaque) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data));
        self.window.as(gtk.Window).destroy();
    }

    fn onWindowDestroy(_: *gtk.ApplicationWindow, self: *FilesWindow) callconv(.c) void {
        self.closing = true;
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
    fn makeViews(self: *FilesWindow) void {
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

    fn buildModels(self: *FilesWindow) void {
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

    fn buildWindow(self: *FilesWindow, app: *gtk.Application) void {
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

    fn openDebugTab(data: ?*anyopaque) callconv(.c) c_int {
        const self: *FilesWindow = @ptrCast(@alignCast(data.?));
        self.addTab(gio.File.newForPath("/usr/share"));
        return 0;
    }

    fn openDebugMenu(data: ?*anyopaque) callconv(.c) c_int {
        const self: *FilesWindow = @ptrCast(@alignCast(data.?));
        self.showContextMenu(self.view_stack.as(gtk.Widget), 200, 200, false);
        return 0;
    }

    // ---- tabs -----------------------------------------------------------------

    fn snapshotInto(self: *FilesWindow, t: *Tab) void {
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

    fn loadFrom(self: *FilesWindow, t: *const Tab) void {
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

    fn onTabCloseClicked(_: *gtk.Button, ctx: *TabClose) callconv(.c) void {
        for (ctx.window.tabs.items, 0..) |t, i| {
            if (t.view_stack.as(gtk.Widget) == ctx.page) return ctx.window.closeTab(i);
        }
    }

    /// The tab strip contents: the folder's name and a close button.
    fn tabHeader(self: *FilesWindow, label: *gtk.Label, page: *gtk.Widget) *gtk.Box {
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
    fn registerTab(self: *FilesWindow) void {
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

    fn activateTab(self: *FilesWindow, index: usize) void {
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
    }

    fn onSwitchPage(_: *gtk.Notebook, page: *gtk.Widget, _: c_uint, self: *FilesWindow) callconv(.c) void {
        if (self.switching or self.closing) return;
        for (self.tabs.items, 0..) |t, i| {
            if (t.view_stack.as(gtk.Widget) == page) return self.activateTab(i);
        }
    }

    fn closeTab(self: *FilesWindow, index: usize) void {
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
        if (push_history and self.current != file) {
            self.back.append(self.allocator, self.current) catch {};
            for (self.forward.items) |f| f.as(gobject.Object).unref();
            self.forward.clearRetainingCapacity();
        } else if (self.current != file) {
            self.current.as(gobject.Object).unref();
        }
        if (self.current != file) self.current = @ptrCast(file.as(gobject.Object).ref());
        self.afterNavigate();
    }

    fn afterNavigate(self: *FilesWindow) void {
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

    fn goBack(self: *FilesWindow) void {
        const prev = self.back.pop() orelse return;
        self.forward.append(self.allocator, self.current) catch {};
        self.current = prev;
        self.afterNavigate();
    }

    fn goForward(self: *FilesWindow) void {
        const next = self.forward.pop() orelse return;
        self.back.append(self.allocator, self.current) catch {};
        self.current = next;
        self.afterNavigate();
    }

    fn goUp(self: *FilesWindow) void {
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

    fn goPath(self: *FilesWindow, typed: []const u8) void {
        // ~ is the home folder, and spaces round the address are not part of it.
        const home = std.mem.span(glib.getHomeDir());
        const expanded = pure.typedPath(self.allocator, typed, home) catch return;
        defer self.allocator.free(expanded);
        const path: []const u8 = expanded;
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
    fn isRemote(location: []const u8) bool {
        const i = std.mem.indexOf(u8, location, "://") orelse return false;
        return !std.ascii.eqlIgnoreCase(location[0..i], "file");
    }

    /// Opens a server address (already normalised) after checking gvfs has the
    /// backend for it.
    fn connectTo(self: *FilesWindow, uri: []const u8) void {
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
    fn schemeSupported(scheme: []const u8) bool {
        const schemes = gio.Vfs.getDefault().getSupportedUriSchemes();
        var i: usize = 0;
        while (schemes[i]) |name| : (i += 1) {
            if (std.mem.eql(u8, std.mem.span(name), scheme)) return true;
        }
        return false;
    }

    /// Schemes gvfs uses for phones and cameras: MTP (Android), PTP (gphoto2), iOS (afc).
    fn isDeviceScheme(scheme: []const u8) bool {
        return std.mem.eql(u8, scheme, "mtp") or std.mem.eql(u8, scheme, "gphoto2") or std.mem.eql(u8, scheme, "afc");
    }

    fn deviceSupported() bool {
        return schemeSupported("mtp") or schemeSupported("gphoto2") or schemeSupported("afc");
    }

    /// Whether gvfs offers the sftp, ftp or smb backends. Optional: without it
    /// the file manager still works on local folders.
    fn remoteSupported() bool {
        return schemeSupported("sftp") or schemeSupported("ftp") or schemeSupported("smb");
    }

    const MountCtx = struct {
        window: *FilesWindow,
        file: *gio.File,
    };

    /// Mounts the server behind `file` (asking for a password when needed),
    /// then shows it. A location that is already mounted is shown at once.
    fn mountThenGo(self: *FilesWindow, file: *gio.File) void {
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

    fn onMounted(source: ?*gobject.Object, result: *gio.AsyncResult, raw: ?*anyopaque) callconv(.c) void {
        const ctx: *MountCtx = @ptrCast(@alignCast(raw.?));
        defer {
            ctx.file.as(gobject.Object).unref();
            std.heap.c_allocator.destroy(ctx);
        }
        const file: *gio.File = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        _ = file.mountEnclosingVolumeFinish(result, &err);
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
    fn connectDialog(self: *FilesWindow) void {
        const window = gtk.Window.new();
        window.setTitle(common.tr("Connect to Server"));
        window.setTransientFor(self.window.as(gtk.Window));
        window.setModal(1);
        common.dialogs.closeOnEscape(window);
        window.setDefaultSize(420, -1);
        window.as(gtk.Widget).addCssClass("dkde");
        const box = gtk.Box.new(.vertical, 8);
        box.as(gtk.Widget).setMarginTop(12);
        box.as(gtk.Widget).setMarginBottom(12);
        box.as(gtk.Widget).setMarginStart(12);
        box.as(gtk.Widget).setMarginEnd(12);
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

    fn isInTrash(self: *const FilesWindow) bool {
        const path = self.current.getPath() orelse return false;
        defer glib.free(path);
        return trashcan.placeOf(self.trash_places.items, std.mem.span(path)) != null;
    }

    fn readTrashPlaces(self: *FilesWindow) void {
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
    fn trashFilesDir(allocator: std.mem.Allocator) ![:0]u8 {
        const base = std.mem.span(glib.getUserDataDir());
        const files = try std.fmt.allocPrintSentinel(allocator, "{s}/Trash/files", .{base}, 0);
        common.fsio.makePath(files) catch {};
        if (std.fmt.allocPrint(allocator, "{s}/Trash/info", .{base})) |info| {
            defer allocator.free(info);
            common.fsio.makePath(info) catch {};
        } else |_| {}
        return files;
    }

    fn rebuildCrumbs(self: *FilesWindow) void {
        if (self.ownership_bar) |bar| {
            const shown = self.current.getPath();
            defer if (shown) |p| glib.free(p);
            bar.show(if (shown) |p| std.mem.span(p) else null);
        }
        while (self.crumbs.as(gtk.Widget).getFirstChild()) |child| self.crumbs.remove(child);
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
    fn appendCrumb(self: *FilesWindow, label: []const u8, target: []const u8, icon: ?[:0]const u8, current: bool, first: bool) ?*gtk.Button {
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

    fn onPathBarEmptyClick(_: *gtk.GestureClick, _: c_int, _: f64, _: f64, self: *FilesWindow) callconv(.c) void {
        self.path_stack.setVisibleChildName("entry");
        _ = self.path_entry.as(gtk.Widget).grabFocus();
    }

    fn onFolderMenuClicked(button: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        _ = self.selection.as(gtk.SelectionModel).unselectAll();
        const w = button.as(gtk.Widget);
        self.showContextMenu(w, @as(f64, @floatFromInt(w.getWidth())) / 2, @floatFromInt(w.getHeight()), false);
    }

    /// Breadcrumbs for a location with no local path (a server): the server
    /// first, then each folder down to the current one.
    fn rebuildRemoteCrumbs(self: *FilesWindow) void {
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
            const cached = root and std.mem.eql(u8, self.root_cache_uri[0..self.root_cache_uri_len], std.mem.span(target));
            const info = if (root and !cached) f.queryInfo("standard::display-name", .{}, null, null) else null;
            defer if (info) |x| x.as(gobject.Object).unref();
            if (info) |x| {
                const shown = std.mem.span(x.getDisplayName());
                const uri = std.mem.span(target);
                if (uri.len <= self.root_cache_uri.len and shown.len < self.root_cache_name.len) {
                    @memcpy(self.root_cache_uri[0..uri.len], uri);
                    self.root_cache_uri_len = uri.len;
                    @memcpy(self.root_cache_name[0..shown.len], shown);
                    self.root_cache_name[shown.len] = 0;
                }
            }
            const name: [*:0]const u8 = if (cached) @ptrCast(&self.root_cache_name) else if (info) |x| x.getDisplayName() else if (base == null or base.?[0] == '/') target else base.?;
            _ = self.appendCrumb(std.mem.span(name), std.mem.span(target), if (root) "folder-remote-symbolic" else null, i == 0, root);
        }
    }

    // ---- sidebar ---------------------------------------------------------

    fn rebuildSidebar(self: *FilesWindow) void {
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
                const label = std.fmt.bufPrintSentinel(&buf, "{s}", .{base}, 0) catch continue;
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
                self.addSidebarRow(std.mem.span(name), "phone-symbolic", std.mem.span(uri), false);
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
                if (!isDeviceScheme(pure.schemeOf(std.mem.span(uri)))) continue;
                if (volume.getMount()) |m| {
                    m.as(gobject.Object).unref();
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
                    self.addSidebarRow(z, "drive-harddisk-symbolic", m.mount_point, false);
                }
                // Not mounted: a click mounts it.
                for (self.volumes.items) |v| {
                    var lbuf: [200]u8 = undefined;
                    const base = std.fs.path.basename(v.dev);
                    const text = if (v.label.len > 0)
                        std.fmt.bufPrintSentinel(&lbuf, "{s} ({s})", .{ v.label, base }, 0) catch continue
                    else
                        std.fmt.bufPrintSentinel(&lbuf, "{s} ({s})", .{ base, v.fstype }, 0) catch continue;
                    var pbuf: [160]u8 = undefined;
                    const target = std.fmt.bufPrint(&pbuf, "{s}{s}", .{ volume_prefix, v.dev }) catch continue;
                    self.addSidebarRow(text, if (v.removable) "drive-removable-media-symbolic" else "drive-harddisk-symbolic", target, false);
                }
            } else |_| {}
        } else |_| {}
    }

    fn readMountinfo(allocator: std.mem.Allocator) ![]u8 {
        var contents: [*]u8 = undefined;
        var length: usize = 0;
        if (glib.fileGetContents("/proc/self/mountinfo", &contents, &length, null) == 0) return error.Unreadable;
        defer glib.free(contents);
        return allocator.dupe(u8, contents[0..length]);
    }

    fn addSidebarRow(self: *FilesWindow, label: [:0]const u8, icon: [:0]const u8, path: []const u8, bookmark: bool) void {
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
        self.sidebar.append(row.as(gtk.Widget));
        // Only a place that is a folder can take a drop: not "Connect to Server" or a partition that is not mounted.
        if (std.mem.eql(u8, path, connect_row) or std.mem.startsWith(u8, path, volume_prefix)) return;
        if (path.len == 0 or (path[0] != '/' and std.mem.indexOf(u8, path, "://") == null)) return;
        if (self.allocator.dupeSentinel(u8, path, 0)) |p| self.attachDrop(row.as(gtk.Widget), .{ .path = p }) else |_| {}
    }

    fn addSidebarHeading(self: *FilesWindow, label: [:0]const u8) void {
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

    fn filterFunc(item: *gobject.Object, data: ?*anyopaque) callconv(.c) c_int {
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
    fn columnSorter(kind: Column) *gtk.Sorter {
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
    fn keepFoldersFirst(view: *gtk.ColumnView) void {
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

    fn onViewSorterChanged(_: *gtk.Sorter, _: gtk.SorterChange, view: *gtk.ColumnView) callconv(.c) void {
        keepFoldersFirst(view);
    }

    /// An expression whose value is `func(file_info)`.
    fn expr(value_type: gobject.Type, func: *const anyopaque) *gtk.Expression {
        return gtk.CClosureExpression.new(value_type, null, 0, &[_]*gtk.Expression{}, @ptrCast(@alignCast(func)), null, null).as(gtk.Expression);
    }

    // Sort keys. Strings are returned newly allocated: the closure takes them.
    fn keyIsFile(info: *gio.FileInfo, _: ?*anyopaque) callconv(.c) c_int {
        return @intFromBool(info.getFileType() != .directory);
    }

    fn keyName(info: *gio.FileInfo, _: ?*anyopaque) callconv(.c) ?[*:0]u8 {
        return glib.strdup(info.getDisplayName());
    }

    fn keySize(info: *gio.FileInfo, _: ?*anyopaque) callconv(.c) i64 {
        return info.getSize();
    }

    fn keyType(info: *gio.FileInfo, _: ?*anyopaque) callconv(.c) ?[*:0]u8 {
        return glib.strdup(info.getContentType() orelse "");
    }

    fn keyModified(info: *gio.FileInfo, _: ?*anyopaque) callconv(.c) u64 {
        return info.getAttributeUint64("time::modified");
    }

    fn fileOf(info: *gio.FileInfo) ?*gio.File {
        const obj = info.getAttributeObject("standard::file") orelse return null;
        return @ptrCast(obj);
    }

    // ---- cells -----------------------------------------------------------

    fn onCellSetup(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *FilesWindow) callconv(.c) void {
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

    fn onCellBind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, column: *Column) callconv(.c) void {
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
                const text = if (is_dir) "" else pure.formatSize(&size_buf, @intCast(info.getSize()));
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

    fn onGridSetup(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *FilesWindow) callconv(.c) void {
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

    fn onGridBind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *FilesWindow) callconv(.c) void {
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
    fn locationOf(info: *gio.FileInfo) ?[*:0]const u8 {
        if (info.hasAttribute(search_mod.location_attribute) == 0) return null;
        return info.getAttributeString(search_mod.location_attribute);
    }

    /// In icon views the name's tooltip says where a search result is.
    fn setLocationTooltip(widget: *gtk.Widget, info: *gio.FileInfo) void {
        const location = locationOf(info) orelse return widget.setTooltipText(null);
        if (std.mem.span(location).len == 0) return widget.setTooltipText(null);
        const revealed = pure.revealBidi(std.heap.c_allocator, std.mem.span(location)) catch null;
        defer if (revealed) |r| std.heap.c_allocator.free(r);
        const shown: [*:0]const u8 = if (revealed) |r| r.ptr else location;
        widget.setTooltipText(shown);
    }

    fn onLocationBind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, _: *FilesWindow) callconv(.c) void {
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
    fn setNameLabel(label: *gtk.Label, info: *gio.FileInfo) void {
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
    fn attachItemMenu(self: *FilesWindow, widget: *gtk.Widget, item: *gtk.ListItem) void {
        const click = gtk.GestureClick.new();
        click.as(gtk.GestureSingle).setButton(3);
        const ctx = self.allocator.create(ItemMenuCtx) catch return;
        ctx.* = .{ .window = self, .item = item };
        _ = gtk.GestureClick.signals.pressed.connect(click, *ItemMenuCtx, &onItemRightClick, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(widget, *ItemMenuCtx, &onItemMenuDestroy, ctx, .{});
        widget.addController(click.as(gtk.EventController));
    }

    const ItemMenuCtx = struct { window: *FilesWindow, item: *gtk.ListItem };

    fn onItemMenuDestroy(_: *gtk.Widget, ctx: *ItemMenuCtx) callconv(.c) void {
        ctx.window.allocator.destroy(ctx);
    }

    fn onItemRightClick(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, ctx: *ItemMenuCtx) callconv(.c) void {
        const self = ctx.window;
        const position = ctx.item.getPosition();
        log.debug("right-click on item {d}", .{position});
        const model = self.selection.as(gtk.SelectionModel);
        if (model.isSelected(position) == 0) _ = model.selectItem(position, 1);
        self.menu_handled = true;
        self.showContextMenu(gesture.as(gtk.EventController).getWidget() orelse return, x, y, true);
    }

    fn onBackgroundRightClick(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *FilesWindow) callconv(.c) void {
        if (self.menu_handled) {
            self.menu_handled = false;
            return;
        }
        _ = self.selection.as(gtk.SelectionModel).unselectAll();
        self.showContextMenu(gesture.as(gtk.EventController).getWidget() orelse return, x, y, false);
    }

    // ---- selection -------------------------------------------------------

    /// Selected files, each with its own reference. Free with `freeFiles`.
    fn selectedFiles(self: *FilesWindow) !std.ArrayList(*gio.File) {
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
    fn singleSelectedInfo(self: *FilesWindow) ?*gio.FileInfo {
        const bits = self.selection.as(gtk.SelectionModel).getSelection();
        defer bits.unref();
        if (bits.getSize() != 1) return null;
        const model = self.selection.as(gio.ListModel);
        const obj: *gobject.Object = @ptrCast(@alignCast(model.getItem(bits.getNth(0)) orelse return null));
        return @ptrCast(obj);
    }

    fn freeFiles(allocator: std.mem.Allocator, list: *std.ArrayList(*gio.File)) void {
        for (list.items) |f| f.as(gobject.Object).unref();
        list.deinit(allocator);
    }

    fn updateStatus(self: *FilesWindow) void {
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
    fn refreshFreeSpace(self: *FilesWindow) void {
        self.free_generation +%= 1;
        self.free_bytes = null; // the old number belongs to the old folder
        const ask = std.heap.c_allocator.create(FreeAsk) catch return;
        ask.* = .{ .guard = self.proc_guard, .generation = self.free_generation };
        self.proc_guard.hold();
        self.current.queryFilesystemInfoAsync("filesystem::free", glib.PRIORITY_DEFAULT, null, onFreeSpace, ask);
    }

    fn onFreeSpace(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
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

    fn searchStatus(self: *FilesWindow, total: c_uint, selected: u64) void {
        const results = self.find.results;
        var buf: [512]u8 = undefined;
        var text: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
        // What does not fit is cut off.
        writeSearchStatus(&text, results, total, selected) catch {};
        const len = text.end;
        buf[len] = 0;
        self.status.setText(buf[0..len :0]);
    }

    fn writeSearchStatus(text: *std.Io.Writer, results: *const search_mod.Results, total: c_uint, selected: u64) std.Io.Writer.Error!void {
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
    fn onFolderChanging(data: *anyopaque, folder: *folder_model.Folder, done: bool) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data));
        if (folder != self.folder or self.find.showing_results) return;
        self.keepAtTop(done);
        self.keepSelection(folder, done);
    }

    /// A file that is written to is a new item in the list, which drops it from the selection: the names
    /// selected before the change are selected again after it.
    fn keepSelection(self: *FilesWindow, folder: *folder_model.Folder, done: bool) void {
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

    fn keepAtTop(self: *FilesWindow, done: bool) void {
        const scroller = if (self.view_mode == .details) self.scroller_list else self.scroller_grid;
        if (!done) {
            self.was_at_top = scroller.getVadjustment().getValue() < 1;
            return;
        }
        if (!self.was_at_top or self.selection.as(gio.ListModel).getNItems() == 0) return;
        self.column_view.scrollTo(0, null, .{}, null);
        self.grid_view.scrollTo(0, .{}, null);
    }

    fn onFolderLoaded(data: *anyopaque, folder: *folder_model.Folder) void {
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

    fn openSelected(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        if (files.items.len == 1) {
            if (self.isDirectory(files.items[0])) return self.go(files.items[0], true);
        }
        for (files.items) |f| self.openFile(f);
    }

    fn isDirectory(self: *FilesWindow, file: *gio.File) bool {
        // The list knows the type of what is in it: a server is not asked again.
        if (self.typeInList(file)) |t| return t == .directory;
        const info = file.queryInfo("standard::type", .{}, null, null) orelse return false;
        defer info.as(gobject.Object).unref();
        return info.getFileType() == .directory;
    }

    /// The type of `file` if it is one of the selected items of the list.
    fn typeInList(self: *FilesWindow, file: *gio.File) ?gio.FileType {
        const bits = self.selection.as(gtk.SelectionModel).getSelection();
        defer bits.unref();
        const model = self.selection.as(gio.ListModel);
        const n: usize = @intCast(bits.getSize());
        for (0..n) |i| {
            const obj: *gobject.Object = @ptrCast(@alignCast(model.getItem(bits.getNth(@intCast(i))) orelse continue));
            defer obj.unref();
            const info: *gio.FileInfo = @ptrCast(obj);
            const f = fileOf(info) orelse continue;
            if (f.equal(file) != 0) return info.getFileType();
        }
        return null;
    }

    fn openFile(self: *FilesWindow, file: *gio.File) void {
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

    fn openWith(self: *FilesWindow, file: *gio.File, app: *gio.AppInfo) void {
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
    fn copySelection(self: *FilesWindow, cut: bool) void {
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
    fn clipboardHasFiles(self: *FilesWindow) bool {
        const formats = self.window.as(gtk.Widget).getClipboard().getFormats();
        return formats.containMimeType(clipboard.gnome_mime) != 0 or formats.containMimeType(clipboard.uri_list_mime) != 0;
    }

    fn paste(self: *FilesWindow) void {
        if (!self.clipboardHasFiles()) return;
        const mimes = [_]?[*:0]const u8{ clipboard.gnome_mime, clipboard.uri_list_mime, null };
        self.window.as(gtk.Widget).getClipboard().readAsync(@ptrCast(@constCast(&mimes)), glib.PRIORITY_DEFAULT, null, onClipboardRead, self);
    }

    fn onClipboardRead(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data.?));
        const cb: *gdk.Clipboard = @ptrCast(@alignCast(source.?));
        var err: ?*glib.Error = null;
        var mime: [*:0]const u8 = undefined;
        const stream = cb.readFinish(result, &mime, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        defer stream.as(gobject.Object).unref();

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

    fn onPasteRead(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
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
        const size = ctx.sink.getDataSize();
        const ptr: [*]const u8 = @ptrCast(ctx.sink.getData() orelse return);
        ctx.window.pasteText(ctx.clipboard, ptr[0..size]);
    }

    /// Starts copying or moving the files named in clipboard text.
    fn pasteText(self: *FilesWindow, cb: *gdk.Clipboard, text: []const u8) void {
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
    fn refusedInArchive(self: *FilesWindow, folder: *gio.File) bool {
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
    fn startJob(self: *FilesWindow, mode: ops.Mode, sources: []const *gio.File, dest: *gio.File) bool {
        if (self.refusedInArchive(dest)) return false;
        self.operations.start(mode, sources, dest);
        return true;
    }

    fn trashSelection(self: *FilesWindow) void {
        self.removeSelection(.trash);
    }

    /// Deletes, trashes or restores what is selected, in the background.
    fn removeSelection(self: *FilesWindow, kind: removal.Kind) void {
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

    fn copyTrashPlaces(self: *FilesWindow, job: *removal.Removal) !void {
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

    fn startRemoval(self: *FilesWindow, job: removal.Removal) void {
        var owned = job;
        self.proc_guard.hold();
        if (removal.start(std.heap.c_allocator, owned, self.proc_guard, onRemoved)) return;
        self.proc_guard.release();
        owned.deinit(std.heap.c_allocator);
    }

    fn onRemoved(data: *anyopaque, done: *removal.Removal) void {
        const guard: *common.proc.Guard(FilesWindow) = @ptrCast(@alignCast(data));
        const dead = guard.dead;
        const self = guard.page;
        guard.release();
        if (dead) return;
        if (done.kind != .restore) {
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

    // ---- undo and redo -----------------------------------------------------------------

    /// Notes one thing done, by the paths of the files: `from` is the old place (or a link's target),
    /// `to` the new one. Nothing is noted for what is not on this computer.
    fn recordOne(self: *FilesWindow, kind: undo.Kind, from: ?*gio.File, to: *gio.File) void {
        const a = std.heap.c_allocator;
        const to_c = to.getPath() orelse return;
        defer glib.free(to_c);
        const from_c: ?[*:0]u8 = if (from) |f| f.getPath() else null;
        defer if (from_c) |p| glib.free(p);
        if (from != null and from_c == null) return;
        const pairs = a.alloc(undo.Pair, 1) catch return;
        const first = a.dupe(u8, if (from_c) |p| std.mem.span(p) else "") catch return a.free(pairs);
        const second = a.dupe(u8, std.mem.span(to_c)) catch {
            a.free(first);
            return a.free(pairs);
        };
        pairs[0] = .{ .from = first, .to = second };
        self.journal.record(.{ .kind = kind, .pairs = pairs });
    }

    /// Notes what was moved to the Trash (by where it was).
    fn recordTrashed(self: *FilesWindow, done: *removal.Removal) void {
        const a = std.heap.c_allocator;
        var pairs: std.ArrayList(undo.Pair) = .empty;
        defer pairs.deinit(a);
        for (done.files.items, done.gone) |f, gone| {
            if (!gone) continue;
            const p = f.getPath() orelse continue;
            defer glib.free(p);
            const from = a.dupe(u8, std.mem.span(p)) catch continue;
            const to = a.dupe(u8, "") catch {
                a.free(from);
                continue;
            };
            pairs.append(a, .{ .from = from, .to = to }) catch {
                a.free(from);
                a.free(to);
            };
        }
        if (pairs.items.len == 0) return;
        self.journal.record(.{ .kind = .trash, .pairs = pairs.toOwnedSlice(a) catch return });
    }

    /// Shows the differences between the two selected files (a unified diff) in dkde-edit. The diff is made
    /// by `diff` into a file in the runtime folder; the paths are passed as arguments, never as shell text.
    fn compareFiles(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        if (files.items.len != 2) {
            self.status.setText(common.tr("Select exactly two files to compare."));
            return;
        }
        var paths: [2][*:0]u8 = undefined;
        var got: usize = 0;
        defer for (paths[0..got]) |p| glib.free(p);
        for (files.items) |f| {
            const p = f.getPath() orelse break;
            if (f.queryFileType(.{}, null) == .directory) {
                glib.free(p);
                break;
            }
            paths[got] = p;
            got += 1;
        }
        if (got != 2) {
            self.status.setText(common.tr("Only two files on this computer can be compared."));
            return;
        }
        const script =
            \\dir="${XDG_RUNTIME_DIR:-/tmp}"; out=$(mktemp "$dir/dkde-compare-XXXXXX.diff") || exit 1
            \\{ diff -u -- "$1" "$2" 2>&1 || [ $? -eq 1 ]; } > "$out"
            \\[ -s "$out" ] || echo 'The two files are identical.' > "$out"
            \\exec dkde-edit "$out"
        ;
        common.appinfo.spawnIn(self.allocator, &.{ "sh", "-c", script, "sh", std.mem.span(paths[0]), std.mem.span(paths[1]) }, null);
    }

    /// Space: a quick look at the one selected file.
    fn quickPreview(self: *FilesWindow) void {
        const file = self.singleSelected() orelse return;
        defer file.as(gobject.Object).unref();
        preview.show(self.window.as(gtk.Window), file);
    }

    fn renameMany(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        if (files.items.len < 2) {
            self.status.setText(common.tr("Select two or more items to rename."));
            return;
        }
        bulkui.show(self.window.as(gtk.Window), files.items, .{ .data = self, .call = onManyRenamed });
    }

    fn onManyRenamed(data: *anyopaque, old_paths: []const []const u8, new_paths: []const []const u8) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data));
        const a = std.heap.c_allocator;
        const pairs = a.alloc(undo.Pair, old_paths.len) catch return;
        var made: usize = 0;
        for (old_paths, new_paths) |old, new| {
            const from = a.dupe(u8, old) catch break;
            const to = a.dupe(u8, new) catch {
                a.free(from);
                break;
            };
            pairs[made] = .{ .from = from, .to = to };
            made += 1;
        }
        if (made != old_paths.len) {
            for (pairs[0..made]) |p| {
                a.free(p.from);
                a.free(p.to);
            }
            return a.free(pairs);
        }
        self.journal.record(.{ .kind = .rename, .pairs = pairs });
    }

    fn onJobDone(data: *anyopaque, entry: undo.Entry) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data));
        self.journal.record(entry);
    }

    fn undoTrash(ctx: *anyopaque, path: []const u8) bool {
        _ = ctx;
        const z = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch return false;
        defer std.heap.c_allocator.free(z);
        const file = gio.File.newForPath(z);
        defer file.as(gobject.Object).unref();
        return file.trash(null, null) != 0;
    }

    fn undoUntrash(ctx: *anyopaque, original: []const u8) bool {
        const self: *FilesWindow = @ptrCast(@alignCast(ctx));
        const a = std.heap.c_allocator;
        self.readTrashPlaces();
        for (self.trash_places.items) |place| {
            const found = (trashcan.findTrashed(a, place, original) catch continue) orelse continue;
            defer a.free(found);
            const item = gio.File.newForPath(found);
            defer item.as(gobject.Object).unref();
            if (trashcan.restore(a, place, item, null)) |_| return true else |_| {}
        }
        return false;
    }

    /// Ctrl+Z and Ctrl+Shift+Z: takes back (or does again) the last rename, move, copy, move to Trash or
    /// creation made here. Never overwrites anything, and never deletes: what a copy made goes to the Trash.
    fn undoOrRedo(self: *FilesWindow, undoing: bool) void {
        const backend: undo.Backend = .{ .ctx = self, .trash = undoTrash, .untrash = undoUntrash };
        var label_buf: [96]u8 = undefined;
        const what = if (undoing) self.journal.undoLabel(&label_buf) else self.journal.redoLabel(&label_buf);
        var done_buf: [320]u8 = undefined;
        const outcome = (if (undoing) self.journal.undo(backend) else self.journal.redo(backend)) orelse {
            self.status.setText(if (undoing) common.tr("Nothing to undo") else common.tr("Nothing to redo"));
            return;
        };
        const text = if (outcome.failed == 0)
            std.fmt.bufPrintSentinel(&done_buf, "{s}: done", .{what}, 0) catch return
        else
            std.fmt.bufPrintSentinel(&done_buf, "{s}: {s}", .{ what, outcome.reason() }, 0) catch return;
        self.status.setText(text);
    }

    /// One message for whatever a delete left behind.
    fn reportStayed(self: *FilesWindow, title: [:0]const u8, failures: *const ops.Failures) void {
        if (failures.count == 0) return;
        var buf: [600]u8 = undefined;
        const text = if (failures.count == 1)
            std.fmt.bufPrintSentinel(&buf, "{s}", .{failures.reason()}, 0) catch return
        else
            std.fmt.bufPrintSentinel(&buf, "{s}\nand {d} more.", .{ failures.reason(), failures.count - 1 }, 0) catch return;
        common.dialogs.showError(self.window.as(gtk.Window), title, text);
    }

    fn askDeletePermanently(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        if (files.items.len == 0) return;
        common.dialogs.choose(
            self.window.as(gtk.Window),
            common.tr("Delete permanently?"),
            common.tr("The selected items will be gone for good. This cannot be undone."),
            &.{ "Cancel", "Delete" },
            0,
            FilesWindow,
            onDeleteAnswer,
            self,
        );
    }

    fn onDeleteAnswer(self: *FilesWindow, index: c_int) void {
        if (index == 1) self.removeSelection(.delete);
    }

    /// Restores trashed items to where they came from (see trash.zig).
    fn restoreSelection(self: *FilesWindow) void {
        self.removeSelection(.restore);
    }

    /// The menu bar offers this from any folder, so it always asks.
    fn askEmptyTrash(self: *FilesWindow) void {
        common.dialogs.choose(
            self.window.as(gtk.Window),
            common.tr("Empty the Trash?"),
            common.tr("Everything in the Trash, with what was trashed on other drives, will be gone for good. This cannot be undone."),
            &.{ "Cancel", "Empty Trash" },
            0,
            FilesWindow,
            onEmptyTrashAnswer,
            self,
        );
    }

    fn onEmptyTrashAnswer(self: *FilesWindow, index: c_int) void {
        if (index == 1) self.emptyTrash();
    }

    fn emptyTrash(self: *FilesWindow) void {
        var job: removal.Removal = .{ .kind = .empty };
        self.copyTrashPlaces(&job) catch return job.deinit(std.heap.c_allocator);
        self.startRemoval(job);
    }

    fn renameSelection(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        if (files.items.len != 1) return;
        const target = files.items[0];
        const base = target.getBasename() orelse return;
        defer glib.free(base);
        // A name that is not valid text is shown the way GLib shows it; confirming it unchanged renames nothing.
        const shown = glib.filenameDisplayName(base);
        defer glib.free(shown);

        const ctx = self.allocator.create(RenameCtx) catch return;
        const kept = self.allocator.dupe(u8, std.mem.span(shown)) catch {
            self.allocator.destroy(ctx);
            return;
        };
        ctx.* = .{ .window = self, .file = @ptrCast(target.as(gobject.Object).ref()), .shown = kept };
        // In the list itself when the item is on the screen; a window of its own only when it is not.
        if (self.startInlineRename(ctx)) return;
        self.promptText(common.tr("Rename"), kept, RenameCtx, onRenameText, ctx);
    }

    // ---- renaming in place ----------------------------------------------------

    /// The list items that show a name (a Name cell, or an icon), to find the one to edit. Main loop only.
    var tracked: std.ArrayList(*gtk.ListItem) = .empty;

    fn trackCell(item: *gtk.ListItem) void {
        for (tracked.items) |t| if (t == item) return;
        tracked.append(std.heap.c_allocator, item) catch {};
    }

    fn onCellUnbind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *FilesWindow) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        // The row is about to show another file.
        if (self.inline_edit) |e| if (e.item == item) finishInlineEdit(e, false);
    }

    fn onCellTeardown(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *FilesWindow) callconv(.c) void {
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
    fn visibleCell(self: *FilesWindow, pos: u32) ?*gtk.ListItem {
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
    fn startInlineRename(self: *FilesWindow, ctx: *RenameCtx) bool {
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

    fn onInlineActivate(_: *gtk.Entry, edit: *InlineEdit) callconv(.c) void {
        finishInlineEdit(edit, true);
    }

    fn onInlineKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, edit: *InlineEdit) callconv(.c) c_int {
        if (keyval != gdk.KEY_Escape) return 0;
        finishInlineEdit(edit, false);
        return 1;
    }

    /// Clicking elsewhere keeps what was typed, as in other file managers, unless it is not a name.
    fn onInlineLeave(_: *gtk.EventControllerFocus, edit: *InlineEdit) callconv(.c) void {
        if (edit.finished) return;
        const text = std.mem.span(edit.entry.as(gtk.Editable).getText());
        finishInlineEdit(edit, text.len > 0 and std.mem.indexOfScalar(u8, text, '/') == null);
    }

    fn finishInlineEdit(edit: *InlineEdit, accept: bool) void {
        if (edit.finished) return;
        edit.finished = true;
        const self = edit.window;
        if (self.inline_edit == edit) self.inline_edit = null;
        const typed = self.allocator.dupeSentinel(u8, std.mem.span(edit.entry.as(gtk.Editable).getText()), 0) catch null;
        defer if (typed) |t| self.allocator.free(t);
        edit.box.remove(edit.entry.as(gtk.Widget));
        edit.label.as(gtk.Widget).setVisible(1);
        // The list gets the keyboard back, so the arrow keys and F2 work again.
        _ = self.view_stack.as(gtk.Widget).grabFocus();

        const name = typed orelse return onRenameText(edit.ctx, null);
        if (!accept) return onRenameText(edit.ctx, null);
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) {
            const empty = name.len == 0;
            onRenameText(edit.ctx, null);
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Not a name"), if (empty) common.tr("A name cannot be empty.") else common.tr("A name cannot contain a slash (/)."));
            return;
        }
        onRenameText(edit.ctx, name);
    }

    /// The record lives as long as the text box: its signals can still arrive after the edit is over.
    fn freeInlineEdit(data: ?*anyopaque, _: *gobject.Object) callconv(.c) void {
        const edit: *InlineEdit = @ptrCast(@alignCast(data.?));
        std.heap.c_allocator.destroy(edit);
    }

    const RenameCtx = struct { window: *FilesWindow, file: *gio.File, shown: []u8 };

    fn onRenameText(ctx: *RenameCtx, text: ?[:0]const u8) void {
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

    fn newFolder(self: *FilesWindow) void {
        if (self.refusedInArchive(self.current)) return;
        self.promptText(common.tr("New Folder"), "New Folder", FilesWindow, onNewFolderText, self);
    }

    fn onNewFolderText(self: *FilesWindow, text: ?[:0]const u8) void {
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
    const template_prefix = "template:";

    /// The folder of templates (the user's Templates folder), when it exists.
    fn templatesFolder() ?[]const u8 {
        const path = glib.getUserSpecialDir(.directory_templates) orelse return null;
        const text = std.mem.span(path);
        if (std.mem.eql(u8, text, std.mem.span(glib.getHomeDir()))) return null;
        return text;
    }

    /// One entry per file in the Templates folder ("New from <name>"); returns how many it added.
    fn templateItems(self: *FilesWindow, box: *gtk.Box, popover: *gtk.Popover) usize {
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
    fn newFile(self: *FilesWindow, template_name: ?[]const u8) void {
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

    fn onNewFileText(ctx: *NewFile, text: ?[:0]const u8) void {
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

    fn fileFailed(self: *FilesWindow, title: [:0]const u8, err: ?*glib.Error) void {
        const message = if (err) |e| e.f_message orelse "unknown error" else "unknown error";
        common.dialogs.showError(self.window.as(gtk.Window), title, std.mem.span(message));
        if (err) |e| e.free();
    }

    /// Puts the path of each selected item (or of the open folder) on the clipboard, one per line.
    fn copyLocation(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        if (files.items.len == 0) self.appendLocation(&text, self.current) else for (files.items) |f| self.appendLocation(&text, f);
        if (text.items.len == 0) return;
        _ = text.pop(); // the last line break
        text.append(self.allocator, 0) catch return;
        self.window.as(gtk.Widget).getClipboard().setText(@ptrCast(text.items.ptr));
        self.status.setText(common.tr("Location copied"));
    }

    /// The path of `file`, or its address for a server, and a line break.
    fn appendLocation(self: *FilesWindow, out: *std.ArrayList(u8), file: *gio.File) void {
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
    fn createLinks(self: *FilesWindow) void {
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
                const link = parent.getChild(@ptrCast(name.ptr));
                defer link.as(gobject.Object).unref();
                var err: ?*glib.Error = null;
                if (link.makeSymbolicLink(target_c, null, &err) == 0) self.fileFailed(common.tr("Cannot create the link"), err) else self.recordOne(.create_link, file, link);
                break;
            }
        }
    }

    fn showProperties(self: *FilesWindow) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        // The menu offers it for one item; the key must not quietly pick the first of several.
        if (files.items.len > 1) return;
        const file = if (files.items.len > 0) files.items[0] else self.current;
        props.show(self.allocator, self.window.as(gtk.Window), file);
    }

    const AdminDone = struct { window: *FilesWindow };

    fn onAdminDone(done: *AdminDone, outcome: common.elevate.Outcome, message: []const u8) void {
        defer std.heap.c_allocator.destroy(done);
        if (outcome != .failed) return;
        var buf: [512]u8 = undefined;
        common.dialogs.showError(done.window.window.as(gtk.Window), common.tr("Could not open as administrator"), std.fmt.bufPrintSentinel(&buf, "{s}", .{message}, 0) catch "");
    }

    /// Opens the current folder in a second file manager running as root.
    fn openAsAdmin(self: *FilesWindow) void {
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

    fn onMenubarAction(self: *FilesWindow, action: []const u8) void {
        self.perform(action, null);
    }

    fn toggleHidden(self: *FilesWindow) void {
        self.show_hidden = !self.show_hidden;
        common.menubar.setChecked(self.window, "toggle-hidden", self.show_hidden);
        self.filter.as(gtk.Filter).changed(.different);
        self.applySearch();
        self.config.setBool("files", "show-hidden", self.show_hidden) catch {};
    }

    fn addBookmark(self: *FilesWindow) void {
        const path_c = self.current.getPath() orelse return;
        defer glib.free(path_c);
        self.addBookmarkPath(std.mem.span(path_c));
    }

    fn addBookmarkPath(self: *FilesWindow, path: []const u8) void {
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

    fn removeBookmark(self: *FilesWindow, path: []const u8) void {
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
    fn setBookmarkLabel(self: *FilesWindow, path: []const u8, name: ?[]const u8) void {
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
    fn moveBookmark(self: *FilesWindow, path: []const u8, delta: i32) void {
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

    fn onBookmarkName(ctx: *BookmarkName, text: ?[:0]const u8) void {
        defer {
            std.heap.c_allocator.free(ctx.path);
            std.heap.c_allocator.destroy(ctx);
        }
        const name = text orelse return;
        ctx.window.setBookmarkLabel(ctx.path, name);
        ctx.window.rebuildSidebar();
    }

    fn renameBookmark(self: *FilesWindow, path: []const u8) void {
        const ctx = std.heap.c_allocator.create(BookmarkName) catch return;
        ctx.* = .{ .window = self, .path = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch return std.heap.c_allocator.destroy(ctx) };
        const labels = self.config.getStringList(self.allocator, "bookmarks", "labels") catch null;
        defer if (labels) |l| common.config.freeStringList(self.allocator, l);
        const shown = (if (labels) |l| pure.bookmarkLabel(@ptrCast(l), path) else null) orelse std.fs.path.basename(path);
        self.promptText(common.tr("Rename Bookmark"), shown, BookmarkName, onBookmarkName, ctx);
    }

    // ---- text prompt -----------------------------------------------------

    /// A small modal asking for one line of text; `callback` gets null on cancel.
    fn promptText(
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
                std.heap.c_allocator.destroy(p);
            }
        };

        const window = gtk.Window.new();
        window.setTitle(title);
        window.setTransientFor(self.window.as(gtk.Window));
        window.setModal(1);
        common.dialogs.closeOnEscape(window);
        window.setDefaultSize(340, -1);
        window.as(gtk.Widget).addCssClass("dkde");

        const box = gtk.Box.new(.vertical, 12);
        box.as(gtk.Widget).setMarginTop(16);
        box.as(gtk.Widget).setMarginBottom(16);
        box.as(gtk.Widget).setMarginStart(16);
        box.as(gtk.Widget).setMarginEnd(16);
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

    // ---- context menu ----------------------------------------------------

    fn showContextMenu(self: *FilesWindow, parent: *gtk.Widget, x: f64, y: f64, on_item: bool) void {
        const popover = gtk.Popover.new();
        popover.as(gtk.Widget).addCssClass("dkde-context-menu");
        popover.as(gtk.Widget).setParent(parent);
        popover.setHasArrow(0);
        const rect: gdk.Rectangle = .{ .f_x = @intFromFloat(x), .f_y = @intFromFloat(y), .f_width = 1, .f_height = 1 };
        popover.setPointingTo(&rect);
        _ = gtk.Popover.signals.closed.connect(popover, *FilesWindow, &onMenuClosed, self, .{});

        const box = gtk.Box.new(.vertical, 0);

        var sel = self.describeSelection(on_item);
        defer sel.deinit(self.allocator);
        log.debug("context menu: item={} count={d} dir={} archive={}", .{ sel.on_item, sel.count, sel.is_dir, sel.archive != null });

        // Quick row: emoji buttons.
        const quick = self.configuredIds("quick", context.default_quick);
        defer quick.deinit(self.allocator);
        const row = gtk.Box.new(.horizontal, 2);
        row.as(gtk.Widget).addCssClass("dkde-quick-row");
        row.as(gtk.Widget).setMarginBottom(1);
        var quick_count: usize = 0;
        for (quick.ids) |id| {
            const entry = self.entryFor(id, &sel) orelse continue;
            defer if (entry.free_label) self.allocator.free(entry.label);
            self.quickButton(row, popover, id, entry);
            quick_count += 1;
        }
        if (quick_count > 0) {
            box.append(row.as(gtk.Widget));
            box.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
        }

        if (sel.on_item and sel.count == 1 and self.find.showing_results) {
            self.menuItem(box, popover, common.tr("Show in Its Folder"), "show-in-folder", true);
            box.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
        }

        // Text entries.
        const list = if (sel.on_item) self.configuredIds("item", context.default_item) else self.configuredIds("folder", context.default_folder);
        defer list.deinit(self.allocator);
        var pending_separator = false;
        var shown: usize = 0;
        for (list.ids) |id| {
            if (std.mem.eql(u8, id, context.separator)) {
                pending_separator = true;
                continue;
            }
            if (std.mem.eql(u8, id, "open-with")) {
                if (sel.single != null and !sel.is_dir and !sel.in_trash) {
                    if (pending_separator and shown > 0) box.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
                    pending_separator = false;
                    shown += self.openWithItems(box, popover);
                }
                continue;
            }
            if (std.mem.eql(u8, id, "new-from-template")) {
                if (!sel.on_item and !sel.in_trash and !self.find.showing_results) {
                    const before = shown;
                    if (pending_separator and shown > 0) box.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
                    shown += self.templateItems(box, popover);
                    if (shown > before) pending_separator = false;
                }
                continue;
            }
            const entry = self.entryFor(id, &sel) orelse continue;
            if (pending_separator and shown > 0) box.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
            pending_separator = false;
            defer if (entry.free_label) self.allocator.free(entry.label);
            const action_id = if (sel.on_item and std.mem.eql(u8, id, "bookmark")) "bookmark-folder" else id;
            self.menuItem(box, popover, entry.label, action_id, entry.enabled);
            shown += 1;
        }
        // A popover taller than its window is not shown at all on X11 (a blank box appears
        // below the window): when the menu is longer than the window, keep it inside and scroll.
        const room = @max(160, self.window.as(gtk.Widget).getHeight() - 48);
        var natural: c_int = 0;
        box.as(gtk.Widget).measure(.vertical, -1, null, &natural, null, null);
        if (natural > room) {
            const scroller = gtk.ScrolledWindow.new();
            scroller.setPolicy(.never, .automatic);
            scroller.setPropagateNaturalWidth(1);
            scroller.setPropagateNaturalHeight(1);
            scroller.setMaxContentHeight(room);
            scroller.setChild(box.as(gtk.Widget));
            popover.setChild(scroller.as(gtk.Widget));
        } else {
            popover.setChild(box.as(gtk.Widget));
        }
        log.debug("context menu: {d} entries, popping up", .{shown});
        popover.popup();
    }

    /// What the menu needs to know about the selection (or the folder).
    const SelectionFacts = struct {
        on_item: bool,
        count: usize = 0,
        in_trash: bool = false,
        single: ?*gio.File = null,
        is_dir: bool = false,
        is_regular: bool = false,
        is_exec: bool = false,
        archive: ?archive.Kind = null,
        /// A picture (by its content type).
        image: bool = false,
        /// An AppImage, and whether it is in the applications menu.
        appimage: bool = false,
        appimage_in_menu: bool = false,

        fn deinit(self: *SelectionFacts, _: std.mem.Allocator) void {
            if (self.single) |f| f.as(gobject.Object).unref();
        }
    };

    fn describeSelection(self: *FilesWindow, on_item: bool) SelectionFacts {
        var facts: SelectionFacts = .{ .on_item = false, .in_trash = self.isInTrash() };
        var files = self.selectedFiles() catch return facts;
        defer freeFiles(self.allocator, &files);
        facts.count = files.items.len;
        facts.on_item = on_item and files.items.len > 0;
        if (files.items.len != 1) return facts;
        const file = files.items[0];
        facts.single = @ptrCast(file.as(gobject.Object).ref());
        const listed = self.singleSelectedInfo();
        const info = listed orelse file.queryInfo("standard::type,standard::name,standard::content-type,unix::mode", .{}, null, null) orelse return facts;
        defer info.as(gobject.Object).unref();
        facts.is_dir = info.getFileType() == .directory;
        facts.is_regular = info.getFileType() == .regular;
        if (info.hasAttribute("unix::mode") != 0) facts.is_exec = info.getAttributeUint32("unix::mode") & 0o111 != 0;
        if (facts.is_regular) facts.archive = archive.kindOf(std.mem.span(info.getName()));
        if (facts.is_regular) if (info.getContentType()) |ct| {
            facts.image = std.mem.startsWith(u8, std.mem.span(ct), "image/");
        };
        if (facts.is_regular) if (file.getPath()) |p| {
            defer glib.free(p);
            const path = std.mem.span(p);
            if (common.appimage.isAppImage(path)) {
                facts.appimage = true;
                facts.appimage_in_menu = common.appimage.isIntegrated(self.allocator, path);
            }
        };
        return facts;
    }

    const Entry = struct { label: [:0]const u8, enabled: bool = true, free_label: bool = false };

    /// The menu entry for `id`, or null when it does not apply here.
    fn entryFor(self: *FilesWindow, id: []const u8, sel: *const SelectionFacts) ?Entry {
        const eql = std.mem.eql;
        const item = sel.on_item;
        const t = common.tr;
        if (eql(u8, id, "open")) return if (item) .{ .label = t("Open") } else null;
        if (eql(u8, id, "open-with-choose")) return if (item and !sel.in_trash and !sel.is_dir) .{ .label = t("Open With\u{2026}") } else null;
        if (eql(u8, id, "wallpaper")) return if (item and sel.image and sel.count == 1 and !sel.in_trash) .{ .label = t("Set as Wallpaper") } else null;
        if (eql(u8, id, "open-tab")) return if (item and (sel.is_dir or sel.archive != null)) .{ .label = t("Open in New Tab") } else null;
        if (eql(u8, id, "open-window")) return if (!item or sel.is_dir or sel.archive != null) .{ .label = t("Open in New Window") } else null;
        if (eql(u8, id, "run")) return if (item and sel.is_regular and sel.is_exec and !sel.in_trash) .{ .label = t("Run") } else null;
        if (eql(u8, id, "run-admin")) return if (item and sel.is_regular and sel.is_exec and !sel.in_trash) .{ .label = t("Run as Administrator") } else null;
        if (eql(u8, id, "exec")) {
            if (!item or !sel.is_regular or sel.in_trash) return null;
            return .{ .label = if (sel.is_exec) t("Unmark as Executable") else t("Mark as Executable") };
        }
        if (eql(u8, id, "appimage-menu")) {
            if (!item or !sel.appimage or sel.in_trash) return null;
            return .{ .label = if (sel.appimage_in_menu) t("Remove from Applications Menu") else t("Add to Applications Menu") };
        }
        if (eql(u8, id, "extract")) {
            if (sel.archive == null or !item or sel.in_trash) return null;
            return .{ .label = t("Extract Here") };
        }
        if (eql(u8, id, "extract-to")) return if (sel.archive != null and item and !sel.in_trash) .{ .label = t("Extract To\u{2026}") } else null;
        if (eql(u8, id, "compress-zip")) return if (item and !sel.in_trash) .{ .label = t("Compress to .zip") } else null;
        if (eql(u8, id, "compress-targz")) return if (item and !sel.in_trash) .{ .label = t("Compress to .tar.gz") } else null;
        if (eql(u8, id, "compress-tarxz")) return if (item and !sel.in_trash) .{ .label = t("Compress to .tar.xz") } else null;
        if (eql(u8, id, "compress-tarzst")) return if (item and !sel.in_trash) .{ .label = t("Compress to .tar.zst") } else null;
        if (eql(u8, id, "compress-7z")) return if (item and !sel.in_trash) .{ .label = t("Compress to .7z") } else null;
        if (eql(u8, id, "restore")) return if (item and sel.in_trash) .{ .label = t("Restore") } else null;
        if (eql(u8, id, "delete-permanent")) return if (item and sel.in_trash) .{ .label = t("Delete Permanently") } else null;
        if (eql(u8, id, "empty-trash")) return if (!item and sel.in_trash) .{ .label = t("Empty Trash") } else null;
        if (eql(u8, id, "cut")) return if (item and !sel.in_trash) .{ .label = t("Cut") } else null;
        if (eql(u8, id, "copy")) return if (item) .{ .label = t("Copy") } else null;
        if (eql(u8, id, "paste")) return if (!sel.in_trash and !self.find.showing_results) .{ .label = t("Paste"), .enabled = self.clipboardHasFiles() } else null;
        if (eql(u8, id, "compare")) return if (item and !sel.in_trash and sel.count == 2) .{ .label = t("Compare Two Files") } else null;
        if (eql(u8, id, "rename-many")) return if (item and !sel.in_trash and sel.count > 1) .{ .label = t("Rename Many\u{2026}") } else null;
        if (eql(u8, id, "rename")) return if (item and !sel.in_trash) .{ .label = t("Rename\u{2026}"), .enabled = sel.count == 1 } else null;
        if (eql(u8, id, "trash")) return if (item and !sel.in_trash) .{ .label = t("Move to Trash") } else null;
        if (eql(u8, id, "new-folder")) return if (!item and !sel.in_trash and !self.find.showing_results) .{ .label = t("New Folder") } else null;
        if (eql(u8, id, "new-file")) return if (!item and !sel.in_trash and !self.find.showing_results) .{ .label = t("New File") } else null;
        if (eql(u8, id, "copy-location")) return .{ .label = t("Copy Location") };
        if (eql(u8, id, "link")) return if (item and !sel.in_trash and !self.find.showing_results) .{ .label = t("Create Link") } else null;
        if (eql(u8, id, "terminal-here")) return if (!sel.in_trash) .{ .label = t("Open Terminal Here") } else null;
        if (eql(u8, id, "open-admin")) return if (!sel.in_trash) .{ .label = t("Open Folder as Administrator") } else null;
        if (eql(u8, id, "toggle-hidden")) return .{ .label = t("Show Hidden Files") };
        if (eql(u8, id, "bookmark")) return if (!sel.in_trash and (!item or (sel.count == 1 and sel.is_dir))) .{ .label = t("Add to Bookmarks") } else null;
        if (eql(u8, id, "properties")) return .{ .label = t("Properties"), .enabled = !item or sel.count == 1 };
        if (std.mem.startsWith(u8, id, context.command_prefix)) {
            const label = self.allocator.dupeSentinel(u8, id[context.command_prefix.len..], 0) catch return null;
            return .{ .label = label, .enabled = sel.on_item or !self.commandNeedsFile(id), .free_label = true };
        }
        return null;
    }

    fn commandNeedsFile(self: *FilesWindow, id: []const u8) bool {
        const name = self.allocator.dupeSentinel(u8, id[context.command_prefix.len..], 0) catch return false;
        defer self.allocator.free(name);
        const template = self.config.getString(self.allocator, "context-commands", name, "") catch return false;
        defer self.allocator.free(template);
        return std.mem.indexOf(u8, template, "%f") != null or std.mem.indexOf(u8, template, "%F") != null;
    }

    const IdList = struct {
        ids: []const []const u8,
        /// Backing text when the ids came from the configuration.
        owned_text: ?[]u8 = null,

        fn deinit(self: IdList, allocator: std.mem.Allocator) void {
            allocator.free(self.ids);
            if (self.owned_text) |t| allocator.free(t);
        }
    };

    /// `[context] <key>` as ids, or the default when it is not set.
    fn configuredIds(self: *FilesWindow, key: [:0]const u8, default: []const u8) IdList {
        const text = self.config.getString(self.allocator, "context", key, "") catch return .{ .ids = &.{} };
        if (text.len == 0) {
            self.allocator.free(text);
            const ids = context.parseList(self.allocator, default) catch &.{};
            return .{ .ids = ids };
        }
        const ids = context.parseList(self.allocator, text) catch {
            self.allocator.free(text);
            return .{ .ids = &.{} };
        };
        return .{ .ids = ids, .owned_text = text };
    }

    fn quickButton(self: *FilesWindow, row: *gtk.Box, popover: *gtk.Popover, id: []const u8, entry: Entry) void {
        const themed = if (context.iconName(id)) |n| (if (gdk.Display.getDefault()) |d| gtk.IconTheme.getForDisplay(d).hasIcon(n.ptr) != 0 else false) else false;
        const button = if (themed)
            gtk.Button.newFromIconName(context.iconName(id).?.ptr)
        else
            gtk.Button.newWithLabel(@ptrCast(context.emoji(id).ptr));
        button.setHasFrame(0);
        button.as(gtk.Widget).setSensitive(@intFromBool(entry.enabled));
        button.as(gtk.Widget).setHexpand(1);
        const ctx = std.heap.c_allocator.create(MenuAction) catch return;
        const owned = std.heap.c_allocator.dupe(u8, id) catch {
            std.heap.c_allocator.destroy(ctx);
            return;
        };
        ctx.* = .{ .window = self, .popover = popover, .action = owned, .owned = true };
        // Each button sets its own tip when asked; a plain tooltip-text shows the
        // first button's text for every button in a popover.
        ctx.tip = std.heap.c_allocator.dupeSentinel(u8, entry.label, 0) catch null;
        button.as(gtk.Widget).setHasTooltip(1);
        _ = gtk.Widget.signals.query_tooltip.connect(button, *MenuAction, &onQueryTooltip, ctx, .{});
        _ = gtk.Button.signals.clicked.connect(button, *MenuAction, &onMenuAction, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(button, *MenuAction, &onMenuActionDestroy, ctx, .{});
        row.append(button.as(gtk.Widget));
    }

    const MenuAction = struct {
        window: *FilesWindow,
        popover: *gtk.Popover,
        action: []const u8,
        app: ?*gio.AppInfo = null,
        /// `action` was allocated for this button.
        owned: bool = false,
        tip: ?[:0]u8 = null,
    };

    fn onQueryTooltip(_: *gtk.Button, _: c_int, _: c_int, _: c_int, tooltip: *gtk.Tooltip, ctx: *MenuAction) callconv(.c) c_int {
        const tip = ctx.tip orelse return 0;
        tooltip.setText(tip.ptr);
        return 1;
    }

    fn menuItem(self: *FilesWindow, box: *gtk.Box, popover: *gtk.Popover, label: [:0]const u8, action: []const u8, enabled: bool) void {
        const button = gtk.Button.newWithLabel(label);
        button.setHasFrame(0);
        button.as(gtk.Widget).setSensitive(@intFromBool(enabled));
        if (button.getChild()) |child| {
            const l: *gtk.Label = @ptrCast(child);
            l.setXalign(0);
        }
        const ctx = std.heap.c_allocator.create(MenuAction) catch return;
        const owned = std.heap.c_allocator.dupe(u8, action) catch {
            std.heap.c_allocator.destroy(ctx);
            return;
        };
        ctx.* = .{ .window = self, .popover = popover, .action = owned, .owned = true };
        _ = gtk.Button.signals.clicked.connect(button, *MenuAction, &onMenuAction, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(button, *MenuAction, &onMenuActionDestroy, ctx, .{});
        box.append(button.as(gtk.Widget));
    }

    /// "Open With" entries for the selected file; returns how many it added.
    fn openWithItems(self: *FilesWindow, box: *gtk.Box, popover: *gtk.Popover) usize {
        var files = self.selectedFiles() catch return 0;
        defer freeFiles(self.allocator, &files);
        const listed = self.singleSelectedInfo();
        const info = listed orelse files.items[0].queryInfo("standard::content-type", .{}, null, null) orelse return 0;
        defer info.as(gobject.Object).unref();
        const content_type = info.getContentType() orelse return 0;
        const apps = gio.AppInfo.getAllForType(content_type);
        // The list owns a reference to each program.
        defer apps.freeFull(@ptrCast(&gobject.Object.unref));

        var shown: usize = 0;
        var node: ?*glib.List = apps;
        while (node) |n| : (node = n.f_next) {
            if (shown >= 6) break;
            const app: *gio.AppInfo = @ptrCast(@alignCast(n.f_data orelse continue));
            var buf: [256]u8 = undefined;
            const label = std.fmt.bufPrintSentinel(&buf, "Open With {s}", .{std.mem.span(app.getDisplayName())}, 0) catch continue;
            const button = gtk.Button.newWithLabel(label);
            button.setHasFrame(0);
            if (button.getChild()) |child| {
                const l: *gtk.Label = @ptrCast(child);
                l.setXalign(0);
            }
            const ctx = std.heap.c_allocator.create(MenuAction) catch return shown;
            ctx.* = .{ .window = self, .popover = popover, .action = "open-with", .app = @ptrCast(app.as(gobject.Object).ref()) };
            _ = gtk.Button.signals.clicked.connect(button, *MenuAction, &onMenuAction, ctx, .{});
            _ = gtk.Widget.signals.destroy.connect(button, *MenuAction, &onMenuActionDestroy, ctx, .{});
            box.append(button.as(gtk.Widget));
            shown += 1;
        }
        return shown;
    }

    fn onMenuActionDestroy(_: *gtk.Button, ctx: *MenuAction) callconv(.c) void {
        if (ctx.app) |app| app.as(gobject.Object).unref();
        if (ctx.owned) std.heap.c_allocator.free(ctx.action);
        if (ctx.tip) |t| std.heap.c_allocator.free(t);
        std.heap.c_allocator.destroy(ctx);
    }

    fn onMenuClosed(popover: *gtk.Popover, _: *FilesWindow) callconv(.c) void {
        // Unparenting from inside the signal can crash GTK; do it when idle.
        _ = glib.idleAdd(unparentIdle, popover);
    }

    fn unparentIdle(data: ?*anyopaque) callconv(.c) c_int {
        const popover: *gtk.Popover = @ptrCast(@alignCast(data.?));
        popover.as(gtk.Widget).unparent();
        return 0;
    }

    fn onMenuAction(_: *gtk.Button, ctx: *MenuAction) callconv(.c) void {
        ctx.popover.popdown();
        ctx.window.perform(ctx.action, ctx.app);
    }

    /// Runs a named action: the one place menus and shortcuts meet.
    // ---- archives ---------------------------------------------------------------------

    fn nameTaken(dir: *gio.File, name: []const u8) bool {
        var buf: [512]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch return true;
        const child = dir.getChild(z);
        defer child.as(gobject.Object).unref();
        return child.queryExists(null) != 0;
    }

    const OpenMode = enum { here, tab, window };

    /// The name when `file` is an archive dkde can unpack (by its suffix), else null.
    fn archiveName(_: *FilesWindow, file: *gio.File) ?archive.Kind {
        const n = file.getBasename() orelse return null;
        defer glib.free(n);
        return archive.kindOf(std.mem.span(n));
    }

    /// This program, run again as the archive helper (see arc.zig and main.zig).
    fn selfExe(self: *FilesWindow) ?[:0]u8 {
        const target = glib.fileReadLink("/proc/self/exe", null) orelse return null;
        defer glib.free(target);
        return self.allocator.dupeSentinel(u8, std.mem.span(target), 0) catch null;
    }

    /// Where unpacked archives are kept for browsing.
    fn archiveCache(self: *FilesWindow) ?[]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/dkde/archives", .{std.mem.span(glib.getUserCacheDir())}) catch null;
    }

    /// The cache folder an archive view lives in: `<cache>/archives/<id>/contents`,
    /// with the archive's own path in `<id>/source`. `root` is the contents folder.
    const ArchiveRoot = struct {
        root: []u8,
        source: []u8,
        fn free(self: ArchiveRoot, a: std.mem.Allocator) void {
            a.free(self.root);
            a.free(self.source);
        }
    };

    fn archiveRoot(a: std.mem.Allocator, path: []const u8) ?ArchiveRoot {
        const marker = "/dkde/archives/";
        const at = std.mem.indexOf(u8, path, marker) orelse return null;
        const after = at + marker.len;
        const slash = std.mem.indexOfScalarPos(u8, path, after, '/') orelse return null;
        const rest = path[slash..];
        const contents = "/contents";
        if (!std.mem.startsWith(u8, rest, contents)) return null;
        if (rest.len > contents.len and rest[contents.len] != '/') return null;
        const root = a.dupe(u8, path[0 .. slash + contents.len]) catch return null;
        const source_file = std.fmt.allocPrintSentinel(a, "{s}/source", .{path[0..slash]}, 0) catch {
            a.free(root);
            return null;
        };
        defer a.free(source_file);
        var contents_ptr: [*]u8 = undefined;
        var len: usize = 0;
        if (glib.fileGetContents(source_file, &contents_ptr, &len, null) == 0) {
            a.free(root);
            return null;
        }
        defer glib.free(contents_ptr);
        const source = a.dupe(u8, contents_ptr[0..len]) catch {
            a.free(root);
            return null;
        };
        return .{ .root = root, .source = source };
    }

    /// Unpacks an archive into the cache (once; later opens reuse it) and shows it
    /// here, in a new tab or in a new window.
    fn openArchive(self: *FilesWindow, file: *gio.File, mode: OpenMode) void {
        if (self.opening != null) return self.status.setText(common.tr("Still opening an archive\u{2026}"));
        const path_c = file.getPath() orelse {
            return common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot open this archive"), common.tr("Copy it to this computer first."));
        };
        defer glib.free(path_c);
        const path = std.mem.span(path_c);
        const info = file.queryInfo("standard::size,time::modified", .{}, null, null) orelse return;
        defer info.as(gobject.Object).unref();
        var hash = std.hash.Wyhash.init(0);
        hash.update(path);
        hash.update(std.mem.asBytes(&info.getSize()));
        hash.update(std.mem.asBytes(&info.getModificationDateTime().?.toUnix()));
        const cache = self.archiveCache() orelse return;
        defer self.allocator.free(cache);
        const dir = std.fmt.allocPrint(self.allocator, "{s}/{x}", .{ cache, hash.final() }) catch return;
        defer self.allocator.free(dir);
        const contents = std.fmt.allocPrintSentinel(self.allocator, "{s}/contents", .{dir}, 0) catch return;
        // Ownership passes to `self.opening` once the unpack starts.
        var handed_over = false;
        defer if (!handed_over) self.allocator.free(contents);

        if (glib.fileTest(contents, .{ .is_dir = true }) != 0) {
            // In use again: its age starts over, so a start-up clean-up (here or in another window) leaves it.
            if (self.allocator.dupeSentinel(u8, dir, 0)) |dir_touch| {
                defer self.allocator.free(dir_touch);
                _ = utimensat(-100, dir_touch, null, 0);
            } else |_| {}
            return self.showArchive(contents, mode);
        }

        const dir_z = self.allocator.dupeSentinel(u8, dir, 0) catch return;
        defer self.allocator.free(dir_z);
        _ = glib.mkdirWithParents(dir_z, 0o700);
        const source_z = std.fmt.allocPrintSentinel(self.allocator, "{s}/source", .{dir}, 0) catch return;
        defer self.allocator.free(source_z);
        _ = glib.fileSetContents(source_z, path.ptr, @intCast(path.len), null);
        const exe = self.selfExe() orelse return;
        defer self.allocator.free(exe);
        self.opening = .{ .dest = contents, .mode = mode };
        handed_over = true;
        self.status.setText(common.tr("Opening the archive\u{2026}"));
        common.proc.run(FilesWindow, self.proc_guard, &.{ exe, "--archive-extract", path, contents }, onArchiveOpened);
    }

    fn showArchiveNote(self: *FilesWindow, out: []const u8) void {
        const note = std.mem.trim(u8, out, " \n");
        if (note.len == 0) return;
        log.warn("{s}", .{note});
        const text = self.allocator.dupeSentinel(u8, note, 0) catch return;
        defer self.allocator.free(text);
        common.dialogs.showError(self.window.as(gtk.Window), common.tr("Archive"), text);
    }

    fn onArchiveOpened(self: *FilesWindow, ok: bool, out: []const u8) void {
        const pending = self.opening orelse return;
        self.opening = null;
        defer self.allocator.free(pending.dest);
        if (!ok) {
            self.updateStatus();
            // An archive this program cannot read (a password, a method it lacks) goes to the program
            // that is set to open that kind of file, when there is one.
            if (self.openArchiveElsewhere(pending.dest)) return;
            const text = self.allocator.dupeSentinel(u8, if (out.len > 0) out else if (common.proc.lastErrorDetail()) |why| why else "The archive could not be opened.", 0) catch return;
            defer self.allocator.free(text);
            return common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot open this archive"), text);
        }
        // When the unpacking ended: what is newer than this inside was put there since.
        const stamp = std.fmt.allocPrintSentinel(self.allocator, "{s}/../opened", .{pending.dest}, 0) catch return;
        defer self.allocator.free(stamp);
        _ = glib.fileSetContents(stamp, "", 0, null);
        self.showArchiveNote(out);
        self.showArchive(pending.dest, pending.mode);
    }

    /// Hands the archive whose unpacking failed to the default (or, failing that, the first) application
    /// for its type. `dest` is its `contents` folder; the archive's path is in `../source`.
    fn openArchiveElsewhere(self: *FilesWindow, dest: [:0]const u8) bool {
        const source_file = std.fmt.allocPrintSentinel(self.allocator, "{s}/../source", .{dest}, 0) catch return false;
        defer self.allocator.free(source_file);
        var content: [*]u8 = undefined;
        var length: usize = 0;
        if (glib.fileGetContents(source_file, &content, &length, null) == 0) return false;
        defer glib.free(content);
        const path = self.allocator.dupeSentinel(u8, content[0..length], 0) catch return false;
        defer self.allocator.free(path);
        const file = gio.File.newForPath(path);
        defer file.as(gobject.Object).unref();
        const info = file.queryInfo("standard::content-type", .{}, null, null) orelse return false;
        defer info.as(gobject.Object).unref();
        const content_type = info.getContentType() orelse return false;
        // Our own archive handling is what failed; do not hand the file back to ourselves.
        const app = blk: {
            if (gio.AppInfo.getDefaultForType(content_type, 0)) |d| {
                if (!ownApp(d)) break :blk d;
                d.as(gobject.Object).unref();
            }
            const all = gio.AppInfo.getAllForType(content_type);
            defer glib.List.free(all);
            var node: ?*glib.List = all;
            while (node) |n| : (node = n.f_next) {
                const candidate: *gio.AppInfo = @ptrCast(@alignCast(n.f_data orelse continue));
                if (ownApp(candidate)) continue;
                break :blk @as(*gio.AppInfo, @ptrCast(@alignCast(candidate.as(gobject.Object).ref())));
            }
            return false;
        };
        defer app.as(gobject.Object).unref();
        self.openWith(file, app);
        return true;
    }

    fn ownApp(app: *gio.AppInfo) bool {
        const id = app.getId() orelse return false;
        return std.mem.startsWith(u8, std.mem.span(id), "dkde-files");
    }

    fn showArchive(self: *FilesWindow, contents: [:0]const u8, mode: OpenMode) void {
        const f = gio.File.newForPath(contents);
        defer f.as(gobject.Object).unref();
        switch (mode) {
            .here => self.go(f, true),
            .tab => self.addTab(f),
            .window => common.appinfo.spawnIn(self.allocator, &.{ "dkde-files", std.mem.span(contents.ptr) }, std.mem.span(contents.ptr)),
        }
    }

    /// Unpacks the selected archive into a new folder named after it: next to it,
    /// or inside `into` when given.
    fn extractSelected(self: *FilesWindow, into: ?*gio.File) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        if (files.items.len != 1) return;
        self.extractFile(files.items[0], into);
    }

    fn extractFile(self: *FilesWindow, file: *gio.File, into: ?*gio.File) void {
        const name_c = file.getBasename() orelse return;
        defer glib.free(name_c);
        const name = std.mem.span(name_c);
        if (archive.kindOf(name) == null) return;
        const parent = if (into) |d| d else (file.getParent() orelse return);
        defer if (into == null) parent.as(gobject.Object).unref();
        var buf: [512]u8 = undefined;
        const dest_name = archive.uniqueName(&buf, archive.stem(name), "", parent, nameTaken);
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const parent_path = parent.getPath() orelse return;
        defer glib.free(parent_path);
        const dest = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ std.mem.span(parent_path), dest_name }) catch return;
        defer self.allocator.free(dest);
        const exe = self.selfExe() orelse return;
        defer self.allocator.free(exe);
        self.status.setText(common.tr("Extracting\u{2026}"));
        common.proc.run(FilesWindow, self.proc_guard, &.{ exe, "--archive-extract", std.mem.span(path), dest }, onArchiveDone);
    }

    /// Extract To...: asks for the folder to put the unpacked folder in.
    fn extractTo(self: *FilesWindow) void {
        const dialog = gtk.FileDialog.new();
        defer dialog.as(gobject.Object).unref();
        dialog.setTitle(common.tr("Extract to"));
        dialog.selectFolder(self.window.as(gtk.Window), null, onExtractFolder, self);
    }

    fn onExtractFolder(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data.?));
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source.?));
        const folder = dialog.selectFolderFinish(result, null) orelse return;
        defer folder.as(gobject.Object).unref();
        self.extractSelected(folder);
    }

    /// Packs the selection into one archive in the folder being shown.
    fn compressSelected(self: *FilesWindow, kind: arc.Format) void {
        var files = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &files);
        if (files.items.len == 0) return;
        // The archive's names are relative to one folder. Search results can
        // come from several.
        const source = files.items[0].getParent() orelse return;
        defer source.as(gobject.Object).unref();
        for (files.items[1..]) |f| {
            const parent = f.getParent() orelse return;
            defer parent.as(gobject.Object).unref();
            if (parent.equal(source) == 0) return common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot compress these together"), common.tr("Select items that are in the same folder."));
        }
        const source_path = source.getPath() orelse return;
        defer glib.free(source_path);
        const dir_path = self.current.getPath() orelse return;
        defer glib.free(dir_path);

        // One item is named after itself; several become "Archive".
        var base_buf: [256]u8 = undefined;
        const base: []const u8 = blk: {
            if (files.items.len == 1) {
                const n = files.items[0].getBasename() orelse break :blk "Archive";
                defer glib.free(n);
                const len = @min(std.mem.span(n).len, base_buf.len);
                @memcpy(base_buf[0..len], std.mem.span(n)[0..len]);
                break :blk base_buf[0..len];
            }
            break :blk "Archive";
        };
        var out_buf: [512]u8 = undefined;
        const out_name = archive.uniqueName(&out_buf, base, arc.extension(kind), self.current, nameTaken);
        const out = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ std.mem.span(dir_path), out_name }) catch return;
        defer self.allocator.free(out);
        const exe = self.selfExe() orelse return;
        defer self.allocator.free(exe);

        const format_name: []const u8 = switch (kind) {
            .zip => "zip",
            .tar_gz => "tar.gz",
            .tar_xz => "tar.xz",
            .tar_zst => "tar.zst",
            .sevenz => "7z",
        };
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        var owned: std.ArrayList([*:0]u8) = .empty;
        defer {
            for (owned.items) |o| glib.free(o);
            owned.deinit(self.allocator);
        }
        argv.appendSlice(self.allocator, &.{ exe, "--archive-pack", format_name, out, std.mem.span(source_path) }) catch return;
        for (files.items) |f| {
            const n = f.getBasename() orelse continue;
            owned.append(self.allocator, n) catch continue;
            argv.append(self.allocator, std.mem.span(n)) catch return;
        }
        self.status.setText(common.tr("Compressing\u{2026}"));
        common.proc.run(FilesWindow, self.proc_guard, argv.items, onArchiveDone);
    }

    fn onArchiveDone(self: *FilesWindow, ok: bool, out: []const u8) void {
        if (ok) {
            self.status.setText(common.tr("Done."));
            // It worked, but not all of it: say what is missing.
            return self.showArchiveNote(out);
        }
        self.updateStatus();
        const text = self.allocator.dupeSentinel(u8, if (out.len > 0) out else "The archive command failed.", 0) catch return;
        defer self.allocator.free(text);
        common.dialogs.showError(self.window.as(gtk.Window), common.tr("Archive"), text);
    }

    fn perform(self: *FilesWindow, action: []const u8, app: ?*gio.AppInfo) void {
        const eql = std.mem.eql;
        if (self.find.showing_results and (eql(u8, action, "paste") or eql(u8, action, "new-folder") or eql(u8, action, "new-file") or eql(u8, action, "link") or std.mem.startsWith(u8, action, template_prefix))) {
            // They would act on the folder being searched, which is not what is on screen.
            return self.status.setText(common.tr("Clear the search first to paste, to make a folder, a file or a link."));
        }
        if (pure.changesTrashFolder(action) and self.isInTrash()) {
            // The menu hides these there; the keyboard must agree.
            return self.status.setText(common.tr("The Trash cannot be changed this way. Use Restore or Delete Permanently."));
        }
        if (eql(u8, action, "show-in-folder")) return if (self.find.showing_results) self.showInFolder();
        if (eql(u8, action, "search-subfolders")) {
            if (self.subfolders_button.as(gtk.Widget).getSensitive() != 0)
                self.subfolders_button.setActive(@intFromBool(self.subfolders_button.getActive() == 0));
            return;
        }
        if (eql(u8, action, "open")) return self.openSelected();
        if (eql(u8, action, "back")) return self.goBack();
        if (eql(u8, action, "forward")) return self.goForward();
        if (eql(u8, action, "up")) return self.goUp();
        if (std.mem.startsWith(u8, action, "view-")) return self.setViewMode(ViewMode.parse(action[5..]));
        if (eql(u8, action, "zoom-in")) return self.zoomBy(1);
        if (eql(u8, action, "zoom-out")) return self.zoomBy(-1);
        if (eql(u8, action, "zoom-reset")) return self.setZoom(pure.zoom_normal);
        if (eql(u8, action, "open-window")) return self.openInNewWindow();
        if (eql(u8, action, "open-with-choose")) return self.openWithDialog();
        if (eql(u8, action, "run")) return self.runSelected(false);
        if (eql(u8, action, "run-admin")) return self.runSelected(true);
        if (eql(u8, action, "exec")) return self.toggleExecutable();
        if (eql(u8, action, "wallpaper")) return self.setWallpaper();
        if (eql(u8, action, "appimage-menu")) return self.toggleAppImageInMenu();
        if (std.mem.startsWith(u8, action, context.command_prefix)) return self.runCustomCommand(action[context.command_prefix.len..]);
        if (eql(u8, action, "close")) return self.window.as(gtk.Window).close();
        if (eql(u8, action, "close-tab")) return self.closeTab(self.active_tab);
        if (eql(u8, action, "new-tab")) return self.addTab(self.current);
        if (eql(u8, action, "open-tab")) {
            var files = self.selectedFiles() catch return;
            defer freeFiles(self.allocator, &files);
            for (files.items) |f| {
                if (self.isDirectory(f)) self.addTab(f) else if (self.archiveName(f) != null) self.openArchive(f, .tab);
            }
            return;
        }
        if (eql(u8, action, "focus-path")) {
            self.path_stack.setVisibleChildName("entry");
            _ = self.path_entry.as(gtk.Widget).grabFocus();
            return;
        }
        if (eql(u8, action, "open-admin")) return self.openAsAdmin();
        if (eql(u8, action, "connect-server")) return self.connectDialog();
        if (eql(u8, action, "toggle-terminal") or eql(u8, action, "terminal-cd")) {
            const path = self.current.getPath() orelse return;
            defer glib.free(path);
            if (eql(u8, action, "toggle-terminal")) return self.term_panel.toggle(std.mem.span(path));
            self.term_panel.show(std.mem.span(path));
            return self.term_panel.changeDirectory(std.mem.span(path));
        }
        if (eql(u8, action, "terminal-here")) {
            const path = self.current.getPath() orelse return;
            defer glib.free(path);
            return common.appinfo.spawnIn(self.allocator, &.{"dkde-term"}, std.mem.span(path));
        }
        if (eql(u8, action, "extract")) return self.extractSelected(null);
        if (eql(u8, action, "extract-to")) return self.extractTo();
        if (eql(u8, action, "compress-zip")) return self.compressSelected(.zip);
        if (eql(u8, action, "compress-targz")) return self.compressSelected(.tar_gz);
        if (eql(u8, action, "compress-tarxz")) return self.compressSelected(.tar_xz);
        if (eql(u8, action, "compress-tarzst")) return self.compressSelected(.tar_zst);
        if (eql(u8, action, "compress-7z")) return self.compressSelected(.sevenz);
        if (eql(u8, action, "cut")) return self.copySelection(true);
        if (eql(u8, action, "copy")) return self.copySelection(false);
        if (eql(u8, action, "paste")) return self.paste();
        if (std.mem.startsWith(u8, action, "sort-")) {
            const key = std.meta.stringToEnum(SortKey, action["sort-".len..]) orelse return;
            self.sort_action.setState(glib.Variant.newString(@tagName(key)));
            return self.applySort(key);
        }
        if (eql(u8, action, "rename-many")) return self.renameMany();
        if (eql(u8, action, "compare")) return self.compareFiles();
        if (eql(u8, action, "preview")) return self.quickPreview();
        if (eql(u8, action, "undo")) return self.undoOrRedo(true);
        if (eql(u8, action, "redo")) return self.undoOrRedo(false);
        if (eql(u8, action, "rename")) return self.renameSelection();
        if (eql(u8, action, "new-folder")) return self.newFolder();
        if (eql(u8, action, "new-file")) return self.newFile(null);
        if (std.mem.startsWith(u8, action, template_prefix)) return self.newFile(action[template_prefix.len..]);
        if (eql(u8, action, "copy-location")) return self.copyLocation();
        if (eql(u8, action, "link")) return self.createLinks();
        if (eql(u8, action, "trash")) return self.trashSelection();
        if (eql(u8, action, "delete-permanent")) return self.askDeletePermanently();
        if (eql(u8, action, "restore")) return self.restoreSelection();
        if (eql(u8, action, "empty-trash")) return self.askEmptyTrash();
        if (eql(u8, action, "properties")) return self.showProperties();
        if (eql(u8, action, "toggle-hidden")) return self.toggleHidden();
        if (eql(u8, action, "bookmark")) return self.addBookmark();
        if (eql(u8, action, "bookmark-folder")) {
            var files = self.selectedFiles() catch return;
            defer freeFiles(self.allocator, &files);
            if (files.items.len != 1 or !self.isDirectory(files.items[0])) return;
            const path_c = files.items[0].getPath() orelse return;
            defer glib.free(path_c);
            return self.addBookmarkPath(std.mem.span(path_c));
        }
        if (eql(u8, action, "open-with")) {
            var files = self.selectedFiles() catch return;
            defer freeFiles(self.allocator, &files);
            if (files.items.len > 0 and app != null) self.openWith(files.items[0], app.?);
        }
    }

    // ---- drag and drop ---------------------------------------------------

    const Dest = union(enum) {
        /// The folder being shown.
        current,
        /// A fixed place: a sidebar entry or a path-bar button.
        path: [:0]u8,
        /// The folder shown in this list row, if it is one.
        item: *gtk.ListItem,
        /// The sidebar's own space (not a place row): folders dropped here become bookmarks.
        bookmarks,
    };

    const DropCtx = struct { window: *FilesWindow, dest: Dest };

    fn newDropCtx(self: *FilesWindow, dest: Dest) ?*DropCtx {
        const ctx = self.allocator.create(DropCtx) catch return null;
        ctx.* = .{ .window = self, .dest = dest };
        return ctx;
    }

    fn onDropCtxDestroy(_: *gtk.Widget, ctx: *DropCtx) callconv(.c) void {
        if (ctx.dest == .path) ctx.window.allocator.free(ctx.dest.path);
        ctx.window.allocator.destroy(ctx);
    }

    /// Makes `widget` accept files dropped on it.
    fn attachDrop(self: *FilesWindow, widget: *gtk.Widget, dest: Dest) void {
        const ctx = self.newDropCtx(dest) orelse return;
        const target = gtk.DropTarget.new(gdk.FileList.getGObjectType(), .{ .copy = true, .move = true });
        _ = gtk.DropTarget.signals.accept.connect(target, *DropCtx, &onDropAccept, ctx, .{});
        _ = gtk.DropTarget.signals.drop.connect(target, *DropCtx, &onDropFiles, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(widget, *DropCtx, &onDropCtxDestroy, ctx, .{});
        widget.addController(target.as(gtk.EventController));
    }

    /// The folder a drop would go into; the caller unrefs it.
    fn dropFolder(self: *FilesWindow, dest: Dest) ?*gio.File {
        switch (dest) {
            // Search results are not a folder: letting go over them must not move anything.
            .bookmarks => return null,
            .current => return if (self.find.showing_results) null else @ptrCast(self.current.as(gobject.Object).ref()),
            // A server's place is an address, not a path on this computer.
            .path => |p| return if (std.mem.indexOf(u8, p, "://") != null) gio.File.newForUri(p) else gio.File.newForPath(p),
            .item => |item| {
                const info: *gio.FileInfo = @ptrCast(item.getItem() orelse return null);
                if (info.getFileType() != .directory) return null;
                const file = fileOf(info) orelse return null;
                return @ptrCast(file.as(gobject.Object).ref());
            },
        }
    }

    /// A list row that is not a folder passes the drop on to the view behind it.
    fn onDropAccept(_: *gtk.DropTarget, _: *gdk.Drop, ctx: *DropCtx) callconv(.c) c_int {
        if (ctx.dest != .item) return 1;
        const folder = ctx.window.dropFolder(ctx.dest) orelse return 0;
        folder.as(gobject.Object).unref();
        return 1;
    }

    fn onDropFiles(target: *gtk.DropTarget, value: *gobject.Value, _: f64, _: f64, ctx: *DropCtx) callconv(.c) c_int {
        const self = ctx.window;
        if (ctx.dest == .bookmarks) return @intFromBool(self.dropBookmarks(value));
        const dest = self.dropFolder(ctx.dest) orelse return 0;
        defer dest.as(gobject.Object).unref();
        const boxed = value.getBoxed() orelse return 0;
        const list: *gdk.FileList = @ptrCast(@alignCast(boxed));

        var files: std.ArrayList(*gio.File) = .empty;
        defer files.deinit(self.allocator);
        var node: ?*glib.SList = list.getFiles();
        while (node) |n| : (node = n.f_next) {
            const f: *gio.File = @ptrCast(@alignCast(n.f_data orelse continue));
            files.append(self.allocator, f) catch return 0;
        }
        if (files.items.len == 0) return 0;

        // Inside dkde a drag is a move, and a copy with Ctrl held. GTK reports a
        // copy for both, so the keyboard is asked. From other programs it is a
        // copy unless only a move is offered.
        const drop = target.getCurrentDrop();
        var mode: ops.Mode = .copy;
        if (drop) |d| {
            if (d.getDrag() != null) {
                var ctrl = false;
                if (self.window.as(gtk.Widget).getDisplay().getDefaultSeat()) |seat| {
                    if (seat.getKeyboard()) |kb| ctrl = kb.getModifierState().control_mask;
                }
                mode = if (ctrl) .copy else .move;
            } else {
                const actions = d.getActions();
                if (actions.move and !actions.copy) mode = .move;
            }
        }
        return @intFromBool(self.dropInto(files.items, dest, mode));
    }

    /// Folders let go on the sidebar's free space become bookmarks; anything else is refused.
    fn dropBookmarks(self: *FilesWindow, value: *gobject.Value) bool {
        const boxed = value.getBoxed() orelse return false;
        const list: *gdk.FileList = @ptrCast(@alignCast(boxed));
        var added = false;
        var node: ?*glib.SList = list.getFiles();
        while (node) |n| : (node = n.f_next) {
            const f: *gio.File = @ptrCast(@alignCast(n.f_data orelse continue));
            if (!self.isDirectory(f)) continue;
            const path_c = f.getPath() orelse continue;
            defer glib.free(path_c);
            self.addBookmarkPath(std.mem.span(path_c));
            added = true;
        }
        return added;
    }

    fn dropInto(self: *FilesWindow, files: []const *gio.File, dest: *gio.File, mode: ops.Mode) bool {
        // Into the Trash means trash them.
        if (self.isTrashFolder(dest)) {
            // In the background, as the Delete key does: a slow drive or server must not stop the window.
            const a = std.heap.c_allocator;
            var job: removal.Removal = .{ .kind = .trash };
            for (files) |f| {
                job.files.append(a, f) catch {
                    job.deinit(a);
                    return false;
                };
                _ = f.as(gobject.Object).ref();
            }
            self.startRemoval(job);
            return true;
        }
        // Dropping a folder into itself, or a move onto where the files already are, does nothing.
        var all_here = true;
        for (files) |f| {
            if (f.equal(dest) != 0) return false;
            if (f.hasPrefix(dest) != 0 and mode == .move) {} // still check the parent below
            if (f.getParent()) |p| {
                defer p.as(gobject.Object).unref();
                if (p.equal(dest) == 0) all_here = false;
            } else all_here = false;
            // A folder cannot go inside itself.
            if (dest.hasPrefix(f) != 0) return false;
        }
        if (all_here and mode == .move) return false;
        return self.startJob(mode, files, dest);
    }

    fn isTrashFolder(self: *FilesWindow, dir: *gio.File) bool {
        const trash = trashFilesDir(self.allocator) catch return false;
        defer self.allocator.free(trash);
        const path = dir.getPath() orelse return false;
        defer glib.free(path);
        if (std.mem.eql(u8, std.mem.span(path), trash)) return true;
        // The Trash a drive has: its files folder itself, where dropped files are trashed (with their record) too.
        for (self.trash_places.items) |place| {
            if (place.top == null) continue;
            const files = std.fmt.allocPrint(self.allocator, "{s}/files", .{place.dir}) catch continue;
            defer self.allocator.free(files);
            if (std.mem.eql(u8, std.mem.span(path), files)) return true;
        }
        return false;
    }

    // Dragging items out.

    fn attachDrag(self: *FilesWindow, widget: *gtk.Widget, item: *gtk.ListItem) void {
        const ctx = self.allocator.create(ItemMenuCtx) catch return;
        ctx.* = .{ .window = self, .item = item };
        const source = gtk.DragSource.new();
        source.setActions(.{ .copy = true, .move = true });
        _ = gtk.DragSource.signals.prepare.connect(source, *ItemMenuCtx, &onDragPrepare, ctx, .{});
        _ = gtk.DragSource.signals.drag_begin.connect(source, *ItemMenuCtx, &onDragBegin, ctx, .{});
        _ = gtk.Widget.signals.destroy.connect(widget, *ItemMenuCtx, &onItemMenuDestroy, ctx, .{});
        widget.addController(source.as(gtk.EventController));
    }

    fn onDragPrepare(_: *gtk.DragSource, _: f64, _: f64, ctx: *ItemMenuCtx) callconv(.c) ?*gdk.ContentProvider {
        const self = ctx.window;
        // Dragging an unselected item selects just it; a selected one drags the whole selection.
        const position = ctx.item.getPosition();
        const model = self.selection.as(gtk.SelectionModel);
        if (model.isSelected(position) == 0) _ = model.selectItem(position, 1);
        var files = self.selectedFiles() catch return null;
        defer freeFiles(self.allocator, &files);
        if (files.items.len == 0) return null;
        const list = gdk.FileList.newFromArray(files.items.ptr, files.items.len);
        var value = std.mem.zeroes(gobject.Value);
        _ = value.init(gdk.FileList.getGObjectType());
        value.setBoxedTakeOwnership(list);
        defer value.unset();
        return gdk.ContentProvider.newForValue(&value);
    }

    fn onDragBegin(source: *gtk.DragSource, _: *gdk.Drag, ctx: *ItemMenuCtx) callconv(.c) void {
        const child = ctx.item.getChild() orelse return;
        const paintable = gtk.WidgetPaintable.new(child);
        defer paintable.as(gobject.Object).unref();
        source.setIcon(paintable.as(gdk.Paintable), 0, 0);
    }

    // ---- open with -------------------------------------------------------

    const OpenWithDlg = struct {
        window: *FilesWindow,
        dialog: *gtk.Window,
        list: *gtk.ListBox,
        always: *gtk.CheckButton,
        content_type: [:0]u8,
        files: std.ArrayList(*gio.File) = .empty,
        apps: std.ArrayList(*gio.AppInfo) = .empty,

        fn chosen(self: *OpenWithDlg, index: c_int) void {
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

        fn fill(self: *OpenWithDlg, show_all: bool) void {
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
    fn openWithDialog(self: *FilesWindow) void {
        var selected = self.selectedFiles() catch return;
        defer freeFiles(self.allocator, &selected);
        if (selected.items.len == 0) return;
        const info = selected.items[0].queryInfo("standard::content-type", .{}, null, null) orelse return;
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
        box.as(gtk.Widget).setMarginTop(12);
        box.as(gtk.Widget).setMarginBottom(12);
        box.as(gtk.Widget).setMarginStart(12);
        box.as(gtk.Widget).setMarginEnd(12);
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

    fn onOpenWithAll(button: *gtk.CheckButton, dlg: *OpenWithDlg) callconv(.c) void {
        dlg.fill(button.getActive() != 0);
    }

    fn onOpenWithCancel(_: *gtk.Button, dlg: *OpenWithDlg) callconv(.c) void {
        dlg.dialog.destroy();
    }

    fn onOpenWithOk(_: *gtk.Button, dlg: *OpenWithDlg) callconv(.c) void {
        const row = dlg.list.getSelectedRow() orelse return;
        dlg.chosen(row.getIndex());
    }

    fn onOpenWithActivated(_: *gtk.ListBox, row: *gtk.ListBoxRow, dlg: *OpenWithDlg) callconv(.c) void {
        dlg.chosen(row.getIndex());
    }

    fn onOpenWithDestroy(_: *gtk.Window, dlg: *OpenWithDlg) callconv(.c) void {
        const a = dlg.window.allocator;
        for (dlg.apps.items) |app| app.as(gobject.Object).unref();
        dlg.apps.deinit(a);
        for (dlg.files.items) |f| f.as(gobject.Object).unref();
        dlg.files.deinit(a);
        a.free(dlg.content_type);
        a.destroy(dlg);
    }

    /// Launches `app` with all of `files`.
    fn launchWith(self: *FilesWindow, app: *gio.AppInfo, files: []const *gio.File) void {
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

    // ---- run, new window, executable bit, custom commands ----------------

    /// The one selected file, or null.
    fn singleSelected(self: *FilesWindow) ?*gio.File {
        var files = self.selectedFiles() catch return null;
        defer freeFiles(self.allocator, &files);
        if (files.items.len != 1) return null;
        return @ptrCast(files.items[0].as(gobject.Object).ref());
    }

    fn openInNewWindow(self: *FilesWindow) void {
        const target = self.singleSelected();
        defer if (target) |t| t.as(gobject.Object).unref();
        if (target != null and self.archiveName(target.?) != null) return self.openArchive(target.?, .window);
        const file = if (target != null and self.isDirectory(target.?)) target.? else self.current;
        const path = file.getPath() orelse return;
        defer glib.free(path);
        common.appinfo.spawnIn(self.allocator, &.{ "dkde-files", std.mem.span(path) }, std.mem.span(path));
    }

    fn runSelected(self: *FilesWindow, as_admin: bool) void {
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
    fn toggleAppImageInMenu(self: *FilesWindow) void {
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
    fn setWallpaper(self: *FilesWindow) void {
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

    fn toggleExecutable(self: *FilesWindow) void {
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
    fn runCustomCommand(self: *FilesWindow, label: []const u8) void {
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

    fn setViewMode(self: *FilesWindow, mode: ViewMode) void {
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
    fn zoomBy(self: *FilesWindow, steps: i32) void {
        self.setZoom(pure.zoomStep(self.zoom, steps));
    }

    fn setZoom(self: *FilesWindow, level: u16) void {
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
    fn detailsFactories(self: *FilesWindow, view: *gtk.ColumnView) void {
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
    fn onZoomScroll(controller: *gtk.EventControllerScroll, _: f64, dy: f64, self: *FilesWindow) callconv(.c) c_int {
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
    fn buildViewButton(self: *FilesWindow) *gtk.Widget {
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
    fn syncViewToggle(self: *FilesWindow) void {
        const in_list = self.view_mode == .details or self.view_mode == .list;
        self.view_toggle.setIconName(if (in_list) "view-grid-symbolic" else "view-list-symbolic");
    }

    fn onViewToggle(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        const in_list = self.view_mode == .details or self.view_mode == .list;
        self.setViewMode(if (in_list) self.last_icon_mode else .details);
    }

    fn onSortChosen(action: *gio.SimpleAction, value: ?*glib.Variant, self: *FilesWindow) callconv(.c) void {
        const v = value orelse return;
        const key = std.meta.stringToEnum(SortKey, std.mem.span(v.getString(null))) orelse return;
        action.setState(v);
        self.applySort(key);
    }

    /// Sorts every tab by `key` and remembers it.
    fn applySort(self: *FilesWindow, key: SortKey) void {
        self.sort_key = key;
        sortColumnView(self.column_view, key);
        for (self.tabs.items, 0..) |t, i| if (i != self.active_tab) sortColumnView(t.column_view, key);
        self.config.setString("files", "sort", @tagName(key)) catch {};
        self.syncSortChecks();
    }

    fn syncSortChecks(self: *FilesWindow) void {
        inline for (@typeInfo(SortKey).@"enum".field_names) |name| {
            common.menubar.setChecked(self.window, "sort-" ++ name, self.sort_key == @field(SortKey, name));
        }
    }

    fn sortColumnView(view: *gtk.ColumnView, key: SortKey) void {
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
    fn onSorterChanged(sorter: *gtk.Sorter, _: gtk.SorterChange, self: *FilesWindow) callconv(.c) void {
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

    fn syncViewChecks(self: *FilesWindow) void {
        inline for (@typeInfo(ViewMode).@"enum".field_names) |name| {
            common.menubar.setChecked(self.window, "view-" ++ name, self.view_mode == @field(ViewMode, name));
        }
    }

    /// Shows `mode` in one tab's stack; icon modes get a fresh item factory.
    fn applyViewTo(self: *FilesWindow, stack: *gtk.Stack, grid: *gtk.GridView) void {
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

    fn installShortcuts(self: *FilesWindow) void {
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
    fn windowRegistry(self: *FilesWindow) void {
        self.window.as(gobject.Object).setData("dkde-files-window", self);
    }

    fn onShortcut(widget: *gtk.Widget, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) c_int {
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
    fn terminalFocused(self: *FilesWindow) bool {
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
    fn focusAwayFromFiles(self: *FilesWindow) bool {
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
    fn onFocusWidgetChanged(_: *gtk.ApplicationWindow, _: *gobject.ParamSpec, self: *FilesWindow) callconv(.c) void {
        if (self.closing) return;
        const terminal = self.terminalFocused();
        self.enableActions(&file_keys, !terminal and !self.isEditing());
        // The keys that remove files are only for the list: off while focus is elsewhere in the window.
        if (self.focusAwayFromFiles()) self.enableActions(&away_keys, false);
        self.enableActions(&terminal_keys, !terminal);
    }

    fn enableActions(self: *FilesWindow, names: []const [:0]const u8, enabled: bool) void {
        const map = self.window.as(gio.ActionMap);
        for (names) |name| {
            const found = map.lookupAction(name) orelse continue;
            const simple: *gio.SimpleAction = @ptrCast(@alignCast(found));
            simple.setEnabled(@intFromBool(enabled));
        }
    }

    fn isEditing(self: *FilesWindow) bool {
        const focus = self.window.as(gtk.Window).getFocus() orelse return false;
        return gobject.typeCheckInstanceIsA(@ptrCast(@alignCast(focus)), gtk.Editable.getGObjectType()) != 0;
    }

    // ---- signal handlers -------------------------------------------------

    fn onActivate(_: *gtk.ColumnView, position: c_uint, self: *FilesWindow) callconv(.c) void {
        self.activateAt(position);
    }

    fn onGridActivate(_: *gtk.GridView, position: c_uint, self: *FilesWindow) callconv(.c) void {
        self.activateAt(position);
    }

    fn activateAt(self: *FilesWindow, position: c_uint) void {
        const model = self.selection.as(gio.ListModel);
        const obj: *gobject.Object = @ptrCast(@alignCast(model.getItem(position) orelse return));
        defer obj.unref();
        const info: *gio.FileInfo = @ptrCast(obj);
        const file = fileOf(info) orelse return;
        if (info.getFileType() == .directory) self.go(file, true) else self.openFile(file);
    }

    fn onItemsChanged(_: *gio.ListModel, _: c_uint, _: c_uint, _: c_uint, self: *FilesWindow) callconv(.c) void {
        if (!self.closing) self.updateStatus();
    }

    fn onSelectionChanged(_: *gtk.SelectionModel, _: c_uint, _: c_uint, self: *FilesWindow) callconv(.c) void {
        if (!self.closing) self.updateStatus();
    }

    fn onBackClicked(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        self.goBack();
    }

    fn onForwardClicked(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        self.goForward();
    }

    fn onUpClicked(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        self.goUp();
    }

    fn onToggleView(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        self.toggleView();
    }

    const CrumbCtx = struct { window: *FilesWindow, path: [:0]u8 };

    /// The crumbs changed size: scroll to the end once layout is done (a value
    /// set during layout is overwritten by the viewport).
    fn onCrumbRangeChanged(adjustment: *gtk.Adjustment, _: ?*anyopaque) callconv(.c) void {
        _ = glib.idleAddFull(glib.PRIORITY_DEFAULT_IDLE, scrollCrumbsToEnd, adjustment.as(gobject.Object).ref(), unrefObject);
    }

    fn scrollCrumbsToEnd(data: ?*anyopaque) callconv(.c) c_int {
        const adjustment: *gtk.Adjustment = @ptrCast(@alignCast(data.?));
        adjustment.setValue(adjustment.getUpper() - adjustment.getPageSize());
        return 0;
    }

    fn unrefObject(data: ?*anyopaque) callconv(.c) void {
        const object: *gobject.Object = @ptrCast(@alignCast(data.?));
        object.unref();
    }

    fn onCrumbClicked(_: *gtk.Button, ctx: *CrumbCtx) callconv(.c) void {
        ctx.window.goPath(ctx.path);
    }

    fn onPathEntryActivate(entry: *gtk.Entry, self: *FilesWindow) callconv(.c) void {
        self.goPath(std.mem.span(entry.as(gtk.Editable).getText()));
        _ = self.view_stack.as(gtk.Widget).grabFocus();
    }

    /// The path field lost focus inside the window: back to the crumbs, and
    /// drop what was typed. Switching to another window keeps the field as it
    /// is, so a path can be copied from elsewhere.
    fn onPathEntryLeave(_: *gtk.EventControllerFocus, self: *FilesWindow) callconv(.c) void {
        if (self.window.as(gtk.Window).isActive() == 0) return;
        if (!std.mem.eql(u8, std.mem.span(self.path_stack.getVisibleChildName() orelse ""), "entry")) return;
        self.path_stack.setVisibleChildName("crumbs");
        self.resetPathEntry();
    }

    /// The path field shows the current location again.
    fn resetPathEntry(self: *FilesWindow) void {
        if (self.current.getPath()) |path| {
            defer glib.free(path);
            self.path_entry.as(gtk.Editable).setText(path);
        } else {
            const uri = self.current.getUri();
            defer glib.free(uri);
            self.path_entry.as(gtk.Editable).setText(uri);
        }
    }

    fn onPathEntryKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, self: *FilesWindow) callconv(.c) c_int {
        if (keyval == gdk.KEY_Escape) {
            self.path_stack.setVisibleChildName("crumbs");
            self.resetPathEntry();
            _ = self.view_stack.as(gtk.Widget).grabFocus();
            return 1;
        }
        return 0;
    }

    fn onSearchChanged(_: *gtk.SearchEntry, self: *FilesWindow) callconv(.c) void {
        if (!self.syncing_search and !self.closing) self.applySearch();
    }

    fn onSubfoldersToggled(button: *gtk.ToggleButton, self: *FilesWindow) callconv(.c) void {
        if (self.syncing_search or self.closing) return;
        self.find.subfolders = button.getActive() != 0;
        self.syncSearchWidgets();
        self.applySearch();
        _ = self.search.as(gtk.Widget).grabFocus();
    }

    fn onStopSearchClicked(_: *gtk.Button, self: *FilesWindow) callconv(.c) void {
        self.find.results.stop();
    }

    /// Sets the search widgets to the active tab's search.
    fn syncSearchWidgets(self: *FilesWindow) void {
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
    fn applySearch(self: *FilesWindow) void {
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

    fn onResultsChanged(data: *anyopaque) void {
        const find: *TabSearch = @ptrCast(@alignCast(data));
        if (find == find.window.find) find.window.updateStatus();
    }

    fn onResultsChanging(data: *anyopaque, done: bool) void {
        const find: *TabSearch = @ptrCast(@alignCast(data));
        if (find == find.window.find and find.showing_results) find.window.keepAtTop(done);
    }

    fn onMoved(data: *anyopaque, sources: []const *gio.File) void {
        const self: *FilesWindow = @ptrCast(@alignCast(data));
        for (self.tabs.items) |tab| tab.find.results.prune(sources);
    }

    /// A file went away: it leaves every tab's search results.
    fn forgetFile(self: *FilesWindow, file: *gio.File) void {
        for (self.tabs.items) |tab| tab.find.results.removed(file);
    }

    /// Shows the folder a search result is in, with the result selected.
    fn showInFolder(self: *FilesWindow) void {
        const file = self.singleSelected() orelse return;
        const parent = file.getParent() orelse return file.as(gobject.Object).unref();
        defer parent.as(gobject.Object).unref();
        if (self.reveal) |old| old.as(gobject.Object).unref();
        self.reveal = file;
        self.go(parent, true);
    }

    fn revealIn(self: *FilesWindow, folder: *folder_model.Folder) void {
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

    fn onSearchStop(entry: *gtk.SearchEntry, self: *FilesWindow) callconv(.c) void {
        entry.as(gtk.Editable).setText("");
        _ = self.view_stack.as(gtk.Widget).grabFocus();
    }

    fn onSidebarActivated(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *FilesWindow) callconv(.c) void {
        const index: usize = @intCast(row.getIndex());
        if (index >= self.sidebar_paths.items.len) return;
        if (self.sidebar_paths.items[index]) |path| {
            if (std.mem.eql(u8, path, connect_row)) return self.connectDialog();
            if (std.mem.startsWith(u8, path, volume_prefix)) return self.mountVolume(path[volume_prefix.len..]);
            self.goPath(path);
        }
    }

    fn ejectDevice(self: *FilesWindow, uri: []const u8) void {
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

    fn onEjected(source: ?*gobject.Object, result: *gio.AsyncResult, raw: ?*anyopaque) callconv(.c) void {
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

    fn onSideAction(_: *gtk.Button, ctx: *SideAction) callconv(.c) void {
        const self = ctx.window;
        ctx.popover.popdown();
        const path: []const u8 = ctx.path;
        switch (ctx.kind) {
            .open => self.goPath(path),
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

    fn onSideActionDestroy(_: *gtk.Button, ctx: *SideAction) callconv(.c) void {
        std.heap.c_allocator.free(ctx.path);
        std.heap.c_allocator.destroy(ctx);
    }

    fn sideItem(self: *FilesWindow, box: *gtk.Box, popover: *gtk.Popover, label: [:0]const u8, path: []const u8, kind: SideKind) void {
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
    fn onSidebarRightClick(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *FilesWindow) callconv(.c) void {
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
