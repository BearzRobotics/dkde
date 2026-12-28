// SPDX-License-Identifier: GPL-2.0-or-later
//! Drag and drop in the file list and sidebar.

const archiveui = @import("archiveui.zig");
const wnd = @import("window.zig");
const FilesWindow = wnd.FilesWindow;
const gdk = wnd.gdk;
const gio = wnd.gio;
const glib = wnd.glib;
const gobject = wnd.gobject;
const gtk = wnd.gtk;
const openwith = wnd.openwith;
const ops = wnd.ops;
const removal = wnd.removal;
const std = wnd.std;
const common = wnd.common;
const ItemMenuCtx = FilesWindow.ItemMenuCtx;
const fileOf = FilesWindow.fileOf;
const freeFiles = FilesWindow.freeFiles;
const onItemMenuDestroy = FilesWindow.onItemMenuDestroy;
const trashFilesDir = FilesWindow.trashFilesDir;

// ---- drag and drop ---------------------------------------------------

pub const Dest = union(enum) {
    /// The folder being shown.
    current,
    /// A fixed place: a sidebar entry or a path-bar button.
    path: [:0]u8,
    /// The folder shown in this list row, if it is one.
    item: *gtk.ListItem,
    /// The sidebar's own space (not a place row): folders dropped here become bookmarks.
    bookmarks,
};

pub const DropCtx = struct { window: *FilesWindow, dest: Dest };

pub fn newDropCtx(self: *FilesWindow, dest: Dest) ?*DropCtx {
    const ctx = self.allocator.create(DropCtx) catch return null;
    ctx.* = .{ .window = self, .dest = dest };
    return ctx;
}

pub fn onDropCtxDestroy(_: *gtk.Widget, ctx: *DropCtx) callconv(.c) void {
    if (ctx.dest == .path) ctx.window.allocator.free(ctx.dest.path);
    ctx.window.allocator.destroy(ctx);
}

/// Makes `widget` accept files dropped on it.
pub fn attachDrop(self: *FilesWindow, widget: *gtk.Widget, dest: Dest) void {
    const ctx = self.newDropCtx(dest) orelse return;
    const target = gtk.DropTarget.new(gdk.FileList.getGObjectType(), .{ .copy = true, .move = true });
    _ = gtk.DropTarget.signals.accept.connect(target, *DropCtx, &onDropAccept, ctx, .{});
    _ = gtk.DropTarget.signals.drop.connect(target, *DropCtx, &onDropFiles, ctx, .{});
    _ = gtk.Widget.signals.destroy.connect(widget, *DropCtx, &onDropCtxDestroy, ctx, .{});
    widget.addController(target.as(gtk.EventController));
}

/// The folder a drop would go into; the caller unrefs it.
pub fn dropFolder(self: *FilesWindow, dest: Dest) ?*gio.File {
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
pub fn onDropAccept(_: *gtk.DropTarget, _: *gdk.Drop, ctx: *DropCtx) callconv(.c) c_int {
    if (ctx.dest != .item) return 1;
    const folder = ctx.window.dropFolder(ctx.dest) orelse return 0;
    folder.as(gobject.Object).unref();
    return 1;
}

fn fromArchive(files: []const *gio.File) bool {
    for (files) |f| {
        const path = f.getPath() orelse continue;
        defer glib.free(path);
        const found = archiveui.archiveRoot(std.heap.c_allocator, std.mem.span(path)) orelse continue;
        found.free(std.heap.c_allocator);
        return true;
    }
    return false;
}

pub fn onDropFiles(target: *gtk.DropTarget, value: *gobject.Value, x: f64, y: f64, ctx: *DropCtx) callconv(.c) c_int {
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
    // copy unless only a move is offered. A drag with the right button, or with
    // Alt held, asks: Copy Here, Move Here, Cancel.
    const drop = target.getCurrentDrop();
    if (drop) |d| {
        // Alt asks for a drag from another Files process too (its right button cannot be known here).
        if ((d.getDrag() != null and right_drag) or altHeld(self)) {
            right_drag = false;
            const shown = askDropMode(self, target, files.items, dest, x, y);
            // A drop that is "taken" lets another program delete what it gave, even if the person picks Cancel.
            // The menu does the work later (and moves itself when Move is chosen), so a foreign drag is told "not taken".
            return @intFromBool(shown and d.getDrag() != null);
        }
    }
    var mode: ops.Mode = .copy;
    if (drop) |d| {
        if (d.getDrag() != null) {
            var ctrl = false;
            if (self.window.as(gtk.Widget).getDisplay().getDefaultSeat()) |seat| {
                if (seat.getKeyboard()) |kb| ctrl = kb.getModifierState().control_mask;
            }
            // Moving out of an opened archive would only take from its unpacked copy.
            mode = if (ctrl or fromArchive(files.items)) .copy else .move;
        } else {
            const actions = d.getActions();
            if (actions.move and !actions.copy) mode = .move;
        }
    }
    return @intFromBool(self.dropInto(files.items, dest, mode));
}

/// Set while the right mouse button drags files (all windows share one process, so a flag
/// is enough); the drop then asks what to do instead of moving.
var right_drag: bool = false;

fn altHeld(self: *FilesWindow) bool {
    const seat = self.window.as(gtk.Widget).getDisplay().getDefaultSeat() orelse return false;
    const kb = seat.getKeyboard() orelse return false;
    return kb.getModifierState().alt_mask;
}

/// What a drop that asked waits for: the files and the folder are kept (referenced) until the
/// menu closes, whatever closes it.
const PendingDrop = struct {
    window: *FilesWindow,
    files: std.ArrayList(*gio.File) = .empty,
    dest: *gio.File,
    choice: ?ops.Mode = null,

    fn finish(self: *PendingDrop) void {
        const a = std.heap.c_allocator;
        for (self.files.items) |f| f.as(gobject.Object).unref();
        self.files.deinit(a);
        self.dest.as(gobject.Object).unref();
        a.destroy(self);
    }
};

/// Shows Copy Here / Move Here / Cancel where the files were let go. Returns false when the
/// menu cannot be made, so the drop is refused.
fn askDropMode(self: *FilesWindow, target: *gtk.DropTarget, files: []const *gio.File, dest: *gio.File, x: f64, y: f64) bool {
    const widget = target.as(gtk.EventController).getWidget() orelse return false;
    const a = std.heap.c_allocator;
    const pending = a.create(PendingDrop) catch return false;
    pending.* = .{ .window = self, .dest = @ptrCast(dest.as(gobject.Object).ref()) };
    for (files) |f| {
        pending.files.append(a, @ptrCast(f.as(gobject.Object).ref())) catch {
            pending.finish();
            return false;
        };
    }

    const popover = gtk.Popover.new();
    popover.as(gtk.Widget).addCssClass("dkde-context-menu");
    common.contextmenu.attach(popover, widget);
    popover.setHasArrow(0);
    const rect: gdk.Rectangle = .{ .f_x = @intFromFloat(x), .f_y = @intFromFloat(y), .f_width = 1, .f_height = 1 };
    popover.setPointingTo(&rect);
    _ = gtk.Popover.signals.closed.connect(popover, *PendingDrop, &onDropMenuClosed, pending, .{});

    const box = gtk.Box.new(.vertical, 0);
    popover.setChild(box.as(gtk.Widget));
    dropMenuButton(box, popover, pending, common.tr("Copy Here"), .copy);
    dropMenuButton(box, popover, pending, common.tr("Move Here"), .move);
    box.append(gtk.Separator.new(.horizontal).as(gtk.Widget));
    dropMenuButton(box, popover, pending, common.tr("Cancel"), null);
    popover.popup();
    return true;
}

const DropChoice = struct { popover: *gtk.Popover, pending: *PendingDrop, mode: ?ops.Mode };

fn dropMenuButton(box: *gtk.Box, popover: *gtk.Popover, pending: *PendingDrop, label: [:0]const u8, mode: ?ops.Mode) void {
    const button = gtk.Button.newWithLabel(label);
    button.setHasFrame(0);
    if (button.getChild()) |child| {
        const l: *gtk.Label = @ptrCast(@alignCast(child));
        l.setXalign(0);
    }
    const ctx = std.heap.c_allocator.create(DropChoice) catch return;
    ctx.* = .{ .popover = popover, .pending = pending, .mode = mode };
    _ = gtk.Button.signals.clicked.connect(button, *DropChoice, &onDropChoice, ctx, .{});
    _ = gtk.Widget.signals.destroy.connect(button, *DropChoice, &onDropChoiceDestroy, ctx, .{});
    box.append(button.as(gtk.Widget));
}

fn onDropChoice(_: *gtk.Button, ctx: *DropChoice) callconv(.c) void {
    ctx.pending.choice = ctx.mode;
    ctx.popover.popdown();
}

fn onDropChoiceDestroy(_: *gtk.Button, ctx: *DropChoice) callconv(.c) void {
    std.heap.c_allocator.destroy(ctx);
}

/// Closing is the one end of the menu (a choice, Escape, a click outside): do what was chosen,
/// if anything, once the signal has finished, then let the references go.
fn onDropMenuClosed(popover: *gtk.Popover, pending: *PendingDrop) callconv(.c) void {
    common.contextmenu.detachLater(popover);
    _ = glib.idleAdd(dropMenuIdle, pending);
}

fn dropMenuIdle(data: ?*anyopaque) callconv(.c) c_int {
    const pending: *PendingDrop = @ptrCast(@alignCast(data.?));
    if (pending.choice) |mode| {
        if (!pending.window.closing) _ = pending.window.dropInto(pending.files.items, pending.dest, mode);
    }
    pending.finish();
    return 0;
}

/// Folders let go on the sidebar's free space become bookmarks; anything else is refused.
pub fn dropBookmarks(self: *FilesWindow, value: *gobject.Value) bool {
    const boxed = value.getBoxed() orelse return false;
    const list: *gdk.FileList = @ptrCast(@alignCast(boxed));
    var added = false;
    var node: ?*glib.SList = list.getFiles();
    while (node) |n| : (node = n.f_next) {
        const f: *gio.File = @ptrCast(@alignCast(n.f_data orelse continue));
        // A server's folder is asked in the background; the drop is taken at once.
        if (f.isNative() == 0 and self.typeInList(f) == null) {
            const path_c = f.getPath() orelse continue;
            glib.free(path_c);
            const ask = std.heap.c_allocator.create(BookmarkAsk) catch continue;
            ask.* = .{ .window = self, .file = @ptrCast(f.as(gobject.Object).ref()) };
            f.queryInfoAsync("standard::type", .{}, glib.PRIORITY_DEFAULT, null, onBookmarkInfo, ask);
            added = true;
            continue;
        }
        if (!self.isDirectory(f)) continue;
        const path_c = f.getPath() orelse continue;
        defer glib.free(path_c);
        self.addBookmarkPath(std.mem.span(path_c));
        added = true;
    }
    return added;
}

const BookmarkAsk = struct { window: *FilesWindow, file: *gio.File };

fn onBookmarkInfo(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const ask: *BookmarkAsk = @ptrCast(@alignCast(data.?));
    defer {
        ask.file.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(ask);
    }
    var err: ?*glib.Error = null;
    const info = ask.file.queryInfoFinish(result, &err);
    if (err) |e| e.free();
    const got = info orelse return;
    defer got.as(gobject.Object).unref();
    if (ask.window.closing or got.getFileType() != .directory) return;
    const path_c = ask.file.getPath() orelse return;
    defer glib.free(path_c);
    ask.window.addBookmarkPath(std.mem.span(path_c));
}

pub fn dropInto(self: *FilesWindow, files: []const *gio.File, dest: *gio.File, mode: ops.Mode) bool {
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

pub fn isTrashFolder(self: *FilesWindow, dir: *gio.File) bool {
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

pub fn attachDrag(self: *FilesWindow, widget: *gtk.Widget, item: *gtk.ListItem) void {
    const ctx = self.allocator.create(ItemMenuCtx) catch return;
    ctx.* = .{ .window = self, .item = item };
    const source = gtk.DragSource.new();
    source.setActions(.{ .copy = true, .move = true });
    _ = gtk.DragSource.signals.prepare.connect(source, *ItemMenuCtx, &onDragPrepare, ctx, .{});
    _ = gtk.DragSource.signals.drag_begin.connect(source, *ItemMenuCtx, &onDragBegin, ctx, .{});
    _ = gtk.Widget.signals.destroy.connect(widget, *ItemMenuCtx, &onItemMenuDestroy, ctx, .{});
    widget.addController(source.as(gtk.EventController));

    // The same drag with the right button: its drop asks Copy Here or Move Here. It shares the
    // context (and so its lifetime, ended by the one destroy handler above).
    const right = gtk.DragSource.new();
    right.as(gtk.GestureSingle).setButton(gdk.BUTTON_SECONDARY);
    right.setActions(.{ .copy = true, .move = true });
    _ = gtk.DragSource.signals.prepare.connect(right, *ItemMenuCtx, &onRightDragPrepare, ctx, .{});
    _ = gtk.DragSource.signals.drag_begin.connect(right, *ItemMenuCtx, &onDragBegin, ctx, .{});
    _ = gtk.DragSource.signals.drag_end.connect(right, *ItemMenuCtx, &onRightDragEnd, ctx, .{});
    widget.addController(right.as(gtk.EventController));
}

pub fn onRightDragPrepare(source: *gtk.DragSource, x: f64, y: f64, ctx: *ItemMenuCtx) callconv(.c) ?*gdk.ContentProvider {
    const provider = onDragPrepare(source, x, y, ctx) orelse return null;
    right_drag = true;
    return provider;
}

/// A drag that ended anywhere but on a Files window must not leave the flag set for the next one.
pub fn onRightDragEnd(_: *gtk.DragSource, _: *gdk.Drag, _: c_int, ctx: *ItemMenuCtx) callconv(.c) void {
    _ = ctx;
    right_drag = false;
}

pub fn onDragPrepare(_: *gtk.DragSource, _: f64, _: f64, ctx: *ItemMenuCtx) callconv(.c) ?*gdk.ContentProvider {
    const self = ctx.window;
    // A right-button drag that never began leaves no drag-end behind: this plain drag is not one.
    right_drag = false;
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

pub fn onDragBegin(source: *gtk.DragSource, _: *gdk.Drag, ctx: *ItemMenuCtx) callconv(.c) void {
    const child = ctx.item.getChild() orelse return;
    const paintable = gtk.WidgetPaintable.new(child);
    defer paintable.as(gobject.Object).unref();
    source.setIcon(paintable.as(gdk.Paintable), 0, 0);
}

pub const OpenWithDlg = openwith.OpenWithDlg;
pub const openWithDialog = openwith.openWithDialog;
pub const onOpenWithAll = openwith.onOpenWithAll;
pub const onOpenWithCancel = openwith.onOpenWithCancel;
pub const onOpenWithOk = openwith.onOpenWithOk;
pub const onOpenWithActivated = openwith.onOpenWithActivated;
pub const onOpenWithDestroy = openwith.onOpenWithDestroy;
pub const launchWith = openwith.launchWith;
