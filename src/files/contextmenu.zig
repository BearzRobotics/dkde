// SPDX-License-Identifier: GPL-2.0-or-later
//! The right-click menus.

const wnd = @import("window.zig");
const FilesWindow = wnd.FilesWindow;
const Tab = wnd.Tab;
const archive = wnd.archive;
const archiveui = wnd.archiveui;
const common = wnd.common;
const context = wnd.context;
const gdk = wnd.gdk;
const gio = wnd.gio;
const glib = wnd.glib;
const gobject = wnd.gobject;
const gtk = wnd.gtk;
const log = wnd.log;
const std = wnd.std;
const freeFiles = FilesWindow.freeFiles;
const paste = FilesWindow.paste;

// ---- context menu ----------------------------------------------------

pub fn showContextMenu(self: *FilesWindow, parent: *gtk.Widget, x: f64, y: f64, on_item: bool) void {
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
        // The icons keep their places: one that does not apply here is greyed, or the row's only remaining
        // button would be stretched across the whole menu.
        const entry = self.entryFor(id, &sel) orelse greyed(id) orelse continue;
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
    // The box goes into the popover first and is measured there: measured alone it has no style sheet
    // (buttons at GTK's 34 px, not ours), and the popup was sized from that taller figure and left a
    // blank tail below the last entry.
    popover.setChild(box.as(gtk.Widget));
    // A popover taller than its window is not shown at all on X11 (a blank box appears
    // below the window): when the menu is longer than the window, keep it inside and scroll.
    const room = @max(160, self.window.as(gtk.Widget).getHeight() - 48);
    var natural: c_int = 0;
    box.as(gtk.Widget).measure(.vertical, -1, null, &natural, null, null);
    if (natural > room) {
        popover.setChild(null);
        const scroller = gtk.ScrolledWindow.new();
        scroller.setPolicy(.never, .automatic);
        scroller.setPropagateNaturalWidth(1);
        scroller.setPropagateNaturalHeight(1);
        scroller.setMaxContentHeight(room);
        scroller.setChild(box.as(gtk.Widget));
        popover.setChild(scroller.as(gtk.Widget));
    }
    log.debug("context menu: {d} entries, popping up", .{shown});
    popover.popup();
}

/// What the menu needs to know about the selection (or the folder).
pub const SelectionFacts = struct {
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

    pub fn deinit(self: *SelectionFacts, _: std.mem.Allocator) void {
        if (self.single) |f| f.as(gobject.Object).unref();
    }
};

pub fn describeSelection(self: *FilesWindow, on_item: bool) SelectionFacts {
    var facts: SelectionFacts = .{ .on_item = false, .in_trash = self.isInTrash() };
    var files = self.selectedFiles() catch return facts;
    defer freeFiles(self.allocator, &files);
    facts.count = files.items.len;
    facts.on_item = on_item and files.items.len > 0;
    if (files.items.len != 1) return facts;
    const file = files.items[0];
    facts.single = @ptrCast(file.as(gobject.Object).ref());
    // From the list, never from the file: asking a server here would freeze the window.
    const info = self.infoInList(file) orelse return facts;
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

pub const Entry = struct { label: [:0]const u8, enabled: bool = true, free_label: bool = false };

/// The quick row's icons when they do not apply: shown, and not to be clicked.
fn greyed(id: []const u8) ?Entry {
    const names = [_]struct { []const u8, [:0]const u8 }{ .{ "cut", "Cut" }, .{ "copy", "Copy" }, .{ "paste", "Paste" }, .{ "rename", "Rename\u{2026}" }, .{ "trash", "Move to Trash" } };
    inline for (names) |n| if (std.mem.eql(u8, n[0], id)) return .{ .label = common.tr(n[1]), .enabled = false };
    return null;
}

/// The menu entry for `id`, or null when it does not apply here.
pub fn entryFor(self: *FilesWindow, id: []const u8, sel: *const SelectionFacts) ?Entry {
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

pub fn commandNeedsFile(self: *FilesWindow, id: []const u8) bool {
    const name = self.allocator.dupeSentinel(u8, id[context.command_prefix.len..], 0) catch return false;
    defer self.allocator.free(name);
    const template = self.config.getString(self.allocator, "context-commands", name, "") catch return false;
    defer self.allocator.free(template);
    return std.mem.indexOf(u8, template, "%f") != null or std.mem.indexOf(u8, template, "%F") != null;
}

pub const IdList = struct {
    ids: []const []const u8,
    /// Backing text when the ids came from the configuration.
    owned_text: ?[]u8 = null,

    pub fn deinit(self: IdList, allocator: std.mem.Allocator) void {
        allocator.free(self.ids);
        if (self.owned_text) |t| allocator.free(t);
    }
};

/// `[context] <key>` as ids, or the default when it is not set.
pub fn configuredIds(self: *FilesWindow, key: [:0]const u8, default: []const u8) IdList {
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

pub fn quickButton(self: *FilesWindow, row: *gtk.Box, popover: *gtk.Popover, id: []const u8, entry: Entry) void {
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

pub const MenuAction = struct {
    window: *FilesWindow,
    popover: *gtk.Popover,
    action: []const u8,
    app: ?*gio.AppInfo = null,
    /// `action` was allocated for this button.
    owned: bool = false,
    tip: ?[:0]u8 = null,
};

pub fn onQueryTooltip(_: *gtk.Button, _: c_int, _: c_int, _: c_int, tooltip: *gtk.Tooltip, ctx: *MenuAction) callconv(.c) c_int {
    const tip = ctx.tip orelse return 0;
    tooltip.setText(tip.ptr);
    return 1;
}

pub fn menuItem(self: *FilesWindow, box: *gtk.Box, popover: *gtk.Popover, label: [:0]const u8, action: []const u8, enabled: bool) void {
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
pub fn openWithItems(self: *FilesWindow, box: *gtk.Box, popover: *gtk.Popover) usize {
    var files = self.selectedFiles() catch return 0;
    defer freeFiles(self.allocator, &files);
    if (files.items.len == 0) return 0;
    const info = self.infoInList(files.items[0]) orelse return 0;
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

pub fn onMenuActionDestroy(_: *gtk.Button, ctx: *MenuAction) callconv(.c) void {
    if (ctx.app) |app| app.as(gobject.Object).unref();
    if (ctx.owned) std.heap.c_allocator.free(ctx.action);
    if (ctx.tip) |t| std.heap.c_allocator.free(t);
    std.heap.c_allocator.destroy(ctx);
}

pub fn onMenuClosed(popover: *gtk.Popover, _: *FilesWindow) callconv(.c) void {
    // Unparenting from inside the signal can crash GTK; do it when idle.
    // A reference keeps the popover alive until then: a window or list row that goes away first takes it
    // down, and the idle must not find it freed.
    _ = glib.idleAdd(unparentIdle, popover.as(gobject.Object).ref());
}

pub fn unparentIdle(data: ?*anyopaque) callconv(.c) c_int {
    const popover: *gtk.Popover = @ptrCast(@alignCast(data.?));
    popover.as(gtk.Widget).unparent();
    popover.as(gobject.Object).unref();
    return 0;
}

pub fn onMenuAction(_: *gtk.Button, ctx: *MenuAction) callconv(.c) void {
    ctx.popover.popdown();
    ctx.window.perform(ctx.action, ctx.app);
}

/// Runs a named action: the one place menus and shortcuts meet.
pub const nameTaken = archiveui.nameTaken;
pub const OpenMode = archiveui.OpenMode;
pub const archiveName = archiveui.archiveName;
pub const selfExe = archiveui.selfExe;
pub const archiveCache = archiveui.archiveCache;
pub const ArchiveRoot = archiveui.ArchiveRoot;
pub const archiveRoot = archiveui.archiveRoot;
pub const openArchive = archiveui.openArchive;
pub const showArchiveNote = archiveui.showArchiveNote;
pub const onArchiveOpened = archiveui.onArchiveOpened;
pub const openArchiveElsewhere = archiveui.openArchiveElsewhere;
pub const ownApp = archiveui.ownApp;
pub const showArchive = archiveui.showArchive;
pub const extractSelected = archiveui.extractSelected;
pub const extractFile = archiveui.extractFile;
pub const extractTo = archiveui.extractTo;
pub const onExtractFolder = archiveui.onExtractFolder;
pub const compressSelected = archiveui.compressSelected;
pub const onArchiveDone = archiveui.onArchiveDone;
pub const perform = archiveui.perform;
pub const Dest = archiveui.Dest;
pub const DropCtx = archiveui.DropCtx;
pub const newDropCtx = archiveui.newDropCtx;
pub const onDropCtxDestroy = archiveui.onDropCtxDestroy;
pub const attachDrop = archiveui.attachDrop;
pub const dropFolder = archiveui.dropFolder;
pub const onDropAccept = archiveui.onDropAccept;
pub const onDropFiles = archiveui.onDropFiles;
pub const dropBookmarks = archiveui.dropBookmarks;
pub const dropInto = archiveui.dropInto;
pub const isTrashFolder = archiveui.isTrashFolder;
pub const attachDrag = archiveui.attachDrag;
pub const onDragPrepare = archiveui.onDragPrepare;
pub const onDragBegin = archiveui.onDragBegin;
pub const OpenWithDlg = archiveui.OpenWithDlg;
pub const openWithDialog = archiveui.openWithDialog;
pub const onOpenWithAll = archiveui.onOpenWithAll;
pub const onOpenWithCancel = archiveui.onOpenWithCancel;
pub const onOpenWithOk = archiveui.onOpenWithOk;
pub const onOpenWithActivated = archiveui.onOpenWithActivated;
pub const onOpenWithDestroy = archiveui.onOpenWithDestroy;
pub const launchWith = archiveui.launchWith;
