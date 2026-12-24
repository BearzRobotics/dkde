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

pub fn onDropFiles(target: *gtk.DropTarget, value: *gobject.Value, _: f64, _: f64, ctx: *DropCtx) callconv(.c) c_int {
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
            // Moving out of an opened archive would only take from its unpacked copy.
            mode = if (ctrl or fromArchive(files.items)) .copy else .move;
        } else {
            const actions = d.getActions();
            if (actions.move and !actions.copy) mode = .move;
        }
    }
    return @intFromBool(self.dropInto(files.items, dest, mode));
}

/// Folders let go on the sidebar's free space become bookmarks; anything else is refused.
pub fn dropBookmarks(self: *FilesWindow, value: *gobject.Value) bool {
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
}

pub fn onDragPrepare(_: *gtk.DragSource, _: f64, _: f64, ctx: *ItemMenuCtx) callconv(.c) ?*gdk.ContentProvider {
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
