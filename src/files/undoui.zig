// SPDX-License-Identifier: GPL-2.0-or-later
//! Undo and redo of file operations in the window.

const wnd = @import("window.zig");
const FilesWindow = wnd.FilesWindow;
const bulkui = wnd.bulkui;
const common = wnd.common;
const gio = wnd.gio;
const glib = wnd.glib;
const gobject = wnd.gobject;
const gtk = wnd.gtk;
const ops = wnd.ops;
const preview = wnd.preview;
const removal = wnd.removal;
const std = wnd.std;
const trashcan = wnd.trashcan;
const undo = wnd.undo;
const RenameCtx = FilesWindow.RenameCtx;
const freeFiles = FilesWindow.freeFiles;
const onRenameText = FilesWindow.onRenameText;

// ---- undo and redo -----------------------------------------------------------------

/// Notes one thing done, by the paths of the files: `from` is the old place (or a link's target),
/// `to` the new one. Nothing is noted for what is not on this computer.
pub fn recordOne(self: *FilesWindow, kind: undo.Kind, from: ?*gio.File, to: *gio.File) void {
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
pub fn recordTrashed(self: *FilesWindow, done: *removal.Removal) void {
    const a = std.heap.c_allocator;
    var pairs: std.ArrayList(undo.Pair) = .empty;
    defer pairs.deinit(a);
    if (done.gone.len != done.files.items.len) return;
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
pub fn compareFiles(self: *FilesWindow) void {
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
        if (self.isDirectory(f)) {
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
pub fn quickPreview(self: *FilesWindow) void {
    const file = self.singleSelected() orelse return;
    defer file.as(gobject.Object).unref();
    preview.show(self.window.as(gtk.Window), file, &self.closing);
}

pub fn renameMany(self: *FilesWindow) void {
    var files = self.selectedFiles() catch return;
    defer freeFiles(self.allocator, &files);
    if (files.items.len < 2) {
        self.status.setText(common.tr("Select two or more items to rename."));
        return;
    }
    bulkui.show(self.window.as(gtk.Window), files.items, .{ .data = self, .call = onManyRenamed });
}

pub fn onManyRenamed(data: *anyopaque, old_paths: []const []const u8, new_paths: []const []const u8) void {
    const self: *FilesWindow = @ptrCast(@alignCast(data));
    if (self.closing) return;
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

pub fn onJobDone(data: *anyopaque, entry: undo.Entry) void {
    const self: *FilesWindow = @ptrCast(@alignCast(data));
    if (entry.pairs.len == 0) return self.journal.clear();
    self.journal.record(entry);
}

pub fn undoTrash(ctx: *anyopaque, path: []const u8) bool {
    _ = ctx;
    const z = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch return false;
    defer std.heap.c_allocator.free(z);
    const file = gio.File.newForPath(z);
    defer file.as(gobject.Object).unref();
    return file.trash(null, null) != 0;
}

/// What one undo or redo needs: the window, and the Trash's records once something has asked for them.
const UndoRun = struct {
    window: *FilesWindow,
    index: ?trashcan.Index = null,
};

pub fn undoUntrash(ctx: *anyopaque, original: []const u8) bool {
    const run: *UndoRun = @ptrCast(@alignCast(ctx));
    const self = run.window;
    const a = std.heap.c_allocator;
    if (run.index == null) {
        self.readTrashPlaces();
        run.index = trashcan.Index.init(a);
        for (self.trash_places.items) |place| run.index.?.add(place) catch return false;
    }
    const found = run.index.?.take(original) orelse return false;
    const item = gio.File.newForPath(found.item);
    defer item.as(gobject.Object).unref();
    if (trashcan.restore(a, self.trash_places.items[found.place], item, null)) |_| return true else |_| return false;
}

/// Ctrl+Z and Ctrl+Shift+Z: takes back (or does again) the last rename, move, copy, move to Trash or
/// creation made here. Never overwrites anything, and never deletes: what a copy made goes to the Trash.
pub fn undoOrRedo(self: *FilesWindow, undoing: bool) void {
    var run: UndoRun = .{ .window = self };
    defer if (run.index) |*index| index.deinit();
    const backend: undo.Backend = .{ .ctx = &run, .trash = undoTrash, .untrash = undoUntrash };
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
pub fn reportStayed(self: *FilesWindow, title: [:0]const u8, failures: *const ops.Failures) void {
    if (failures.count == 0) return;
    var buf: [600]u8 = undefined;
    const text = if (failures.count == 1)
        std.fmt.bufPrintSentinel(&buf, "{s}", .{failures.reason()}, 0) catch return
    else
        std.fmt.bufPrintSentinel(&buf, "{s}\nand {d} more.", .{ failures.reason(), failures.count - 1 }, 0) catch return;
    common.dialogs.showError(self.window.as(gtk.Window), title, text);
}

pub fn askDeletePermanently(self: *FilesWindow) void {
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

pub fn onDeleteAnswer(self: *FilesWindow, index: c_int) void {
    if (index == 1) self.removeSelection(.delete);
}

/// Restores trashed items to where they came from (see trash.zig).
pub fn restoreSelection(self: *FilesWindow) void {
    self.removeSelection(.restore);
}

/// The menu bar offers this from any folder, so it always asks.
pub fn askEmptyTrash(self: *FilesWindow) void {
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

pub fn onEmptyTrashAnswer(self: *FilesWindow, index: c_int) void {
    if (index == 1) self.emptyTrash();
}

pub fn emptyTrash(self: *FilesWindow) void {
    var job: removal.Removal = .{ .kind = .empty };
    self.copyTrashPlaces(&job) catch return job.deinit(std.heap.c_allocator);
    self.startRemoval(job);
}

pub fn renameSelection(self: *FilesWindow) void {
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
