// SPDX-License-Identifier: GPL-2.0-or-later
//! Archives in the window: extract, compress, browse.

const wnd = @import("window.zig");
const FilesWindow = wnd.FilesWindow;
const SortKey = wnd.SortKey;
const ViewMode = wnd.ViewMode;
const arc = wnd.arc;
const archive = wnd.archive;
const common = wnd.common;
const context = wnd.context;
const dragdrop = wnd.dragdrop;
const gio = wnd.gio;
const glib = wnd.glib;
const gobject = wnd.gobject;
const gtk = wnd.gtk;
const log = wnd.log;
const preview = wnd.preview;
const pure = wnd.pure;
const std = wnd.std;
const undo = wnd.undo;
const utimensat = wnd.utimensat;
const free = FilesWindow.free;
const freeFiles = FilesWindow.freeFiles;
const paste = FilesWindow.paste;
const template_prefix = FilesWindow.template_prefix;

// ---- archives ---------------------------------------------------------------------

pub fn nameTaken(dir: *gio.File, name: []const u8) bool {
    var buf: [512]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch return true;
    const child = dir.getChild(z);
    defer child.as(gobject.Object).unref();
    return child.queryExists(null) != 0;
}

pub const OpenMode = enum { here, tab, window };

/// The name when `file` is an archive dkde can unpack (by its suffix), else null.
pub fn archiveName(_: *FilesWindow, file: *gio.File) ?archive.Kind {
    const n = file.getBasename() orelse return null;
    defer glib.free(n);
    return archive.kindOf(std.mem.span(n));
}

/// This program, run again as the archive helper (see arc.zig and main.zig). The link itself, not what it points
/// to: after a package upgrade the old file is gone ("... (deleted)"), and this still runs the running build.
pub fn selfExe(self: *FilesWindow) ?[:0]u8 {
    return self.allocator.dupeSentinel(u8, "/proc/self/exe", 0) catch null;
}

/// Where unpacked archives are kept for browsing.
pub fn archiveCache(self: *FilesWindow) ?[]u8 {
    return std.fmt.allocPrint(self.allocator, "{s}/dkde/archives", .{std.mem.span(glib.getUserCacheDir())}) catch null;
}

/// The cache folder an archive view lives in: `<cache>/archives/<id>/contents`,
/// with the archive's own path in `<id>/source`. `root` is the contents folder.
pub const ArchiveRoot = struct {
    root: []u8,
    source: []u8,
    pub fn free(self: ArchiveRoot, a: std.mem.Allocator) void {
        a.free(self.root);
        a.free(self.source);
    }
};

pub fn archiveRoot(a: std.mem.Allocator, path: []const u8) ?ArchiveRoot {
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
pub fn openArchive(self: *FilesWindow, file: *gio.File, mode: OpenMode) void {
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
    // A file system with no modified time still opens; the date is a new reference to give back.
    var modified: i64 = 0;
    if (info.getModificationDateTime()) |when| {
        defer when.unref();
        modified = when.toUnix();
    }
    hash.update(std.mem.asBytes(&modified));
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

pub fn showArchiveNote(self: *FilesWindow, out: []const u8) void {
    const note = std.mem.trim(u8, out, " \n");
    if (note.len == 0) return;
    log.warn("{s}", .{note});
    const text = self.allocator.dupeSentinel(u8, note, 0) catch return;
    defer self.allocator.free(text);
    common.dialogs.showError(self.window.as(gtk.Window), common.tr("Archive"), text);
}

pub fn onArchiveOpened(self: *FilesWindow, ok: bool, out: []const u8) void {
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
pub fn openArchiveElsewhere(self: *FilesWindow, dest: [:0]const u8) bool {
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

pub fn ownApp(app: *gio.AppInfo) bool {
    const id = app.getId() orelse return false;
    return std.mem.startsWith(u8, std.mem.span(id), "dkde-files");
}

pub fn showArchive(self: *FilesWindow, contents: [:0]const u8, mode: OpenMode) void {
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
pub fn extractSelected(self: *FilesWindow, into: ?*gio.File) void {
    var files = self.selectedFiles() catch return;
    defer freeFiles(self.allocator, &files);
    if (files.items.len != 1) return;
    self.extractFile(files.items[0], into);
}

pub fn extractFile(self: *FilesWindow, file: *gio.File, into: ?*gio.File) void {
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
pub fn extractTo(self: *FilesWindow) void {
    common.filepicker.show(.{ .kind = .select_folder, .parent = self.window.as(gtk.Window), .title = common.tr("Extract to") }, FilesWindow, onExtractFolder, self);
}

pub fn onExtractFolder(self: *FilesWindow, files: []const *gio.File) void {
    if (self.closing or files.len == 0) return;
    self.extractSelected(files[0]);
}

/// Packs the selection into one archive in the folder being shown.
pub fn compressSelected(self: *FilesWindow, kind: arc.Format) void {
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

pub fn onArchiveDone(self: *FilesWindow, ok: bool, out: []const u8) void {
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

pub fn perform(self: *FilesWindow, action: []const u8, app: ?*gio.AppInfo) void {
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
        // Decide first: addTab replaces the window's selection with the new tab's (empty) one.
        const kinds = self.allocator.alloc(bool, files.items.len) catch return;
        defer self.allocator.free(kinds);
        for (files.items, kinds) |f, *dir| dir.* = self.isDirectory(f);
        for (files.items, kinds) |f, dir| {
            if (dir) self.addTab(f) else if (self.archiveName(f) != null) self.openArchive(f, .tab);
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

pub const Dest = dragdrop.Dest;
pub const DropCtx = dragdrop.DropCtx;
pub const newDropCtx = dragdrop.newDropCtx;
pub const onDropCtxDestroy = dragdrop.onDropCtxDestroy;
pub const attachDrop = dragdrop.attachDrop;
pub const dropFolder = dragdrop.dropFolder;
pub const onDropAccept = dragdrop.onDropAccept;
pub const onDropFiles = dragdrop.onDropFiles;
pub const dropBookmarks = dragdrop.dropBookmarks;
pub const dropInto = dragdrop.dropInto;
pub const isTrashFolder = dragdrop.isTrashFolder;
pub const attachDrag = dragdrop.attachDrag;
pub const onDragPrepare = dragdrop.onDragPrepare;
pub const onDragBegin = dragdrop.onDragBegin;
pub const OpenWithDlg = dragdrop.OpenWithDlg;
pub const openWithDialog = dragdrop.openWithDialog;
pub const onOpenWithAll = dragdrop.onOpenWithAll;
pub const onOpenWithCancel = dragdrop.onOpenWithCancel;
pub const onOpenWithOk = dragdrop.onOpenWithOk;
pub const onOpenWithActivated = dragdrop.onOpenWithActivated;
pub const onOpenWithDestroy = dragdrop.onOpenWithDestroy;
pub const launchWith = dragdrop.launchWith;
