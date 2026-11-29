// SPDX-License-Identifier: GPL-2.0-or-later
//! Restoring from and emptying the Trash (the XDG layout: `files/` and
//! `info/` under one folder). Done here rather than through `trash:///`, which
//! would need gvfs. No GTK, so it is tested.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");

const pure = @import("pure.zig");
const ops = @import("ops.zig");

pub const Error = error{
    /// There is no readable .trashinfo for the item, or it names no place.
    NoRecord,
    /// The item is not one of the Trash's own: an ordinary file, or something
    /// inside a trashed folder. A record found by its name would be another's.
    NotInTrash,
    MoveFailed,
    OutOfMemory,
};

/// Moves `item`, which is in `trash_dir`/files, back to where its record says it came from. Nothing there is
/// overwritten. On `error.MoveFailed`, `why` holds the reason (the caller frees it with `glib.Error.free`).
pub fn restore(a: std.mem.Allocator, trash_dir: []const u8, item: *gio.File, why: ?*?*glib.Error) Error!void {
    const files_path = try std.fmt.allocPrintSentinel(a, "{s}/files", .{trash_dir}, 0);
    defer a.free(files_path);
    const files_dir = gio.File.newForPath(files_path);
    defer files_dir.as(gobject.Object).unref();
    const parent = item.getParent() orelse return error.NotInTrash;
    defer parent.as(gobject.Object).unref();
    if (parent.equal(files_dir) == 0) return error.NotInTrash;
    const base = item.getBasename() orelse return error.NoRecord;
    defer glib.free(base);
    const info_path = try std.fmt.allocPrintSentinel(a, "{s}/info/{s}.trashinfo", .{ trash_dir, std.mem.span(base) }, 0);
    defer a.free(info_path);

    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(info_path, &contents, &length, null) == 0) return error.NoRecord;
    defer glib.free(contents);
    const original = (pure.trashOriginalPath(a, contents[0..length]) catch return error.NoRecord) orelse return error.NoRecord;
    defer a.free(original);
    // A relative path would be taken from wherever this program happens to be.
    if (!std.fs.path.isAbsolute(original)) return error.NoRecord;
    const originalz = try a.dupeSentinel(u8, original, 0);
    defer a.free(originalz);

    const dest = gio.File.newForPath(originalz);
    defer dest.as(gobject.Object).unref();
    var err: ?*glib.Error = null;
    // A trashed link is moved as itself.
    if (item.move(dest, .{ .nofollow_symlinks = true }, null, null, null, &err) == 0) {
        if (why) |out| out.* = err else if (err) |e| e.free();
        return error.MoveFailed;
    }
    const info_file = gio.File.newForPath(info_path);
    defer info_file.as(gobject.Object).unref();
    _ = info_file.delete(null, null);
}

/// Deletes everything in the Trash, links as links, noting what would not go.
/// The record of anything that stays is kept, so it can still be restored.
pub fn empty(a: std.mem.Allocator, trash_dir: []const u8, failures: *ops.Failures) error{OutOfMemory}!void {
    for ([_][]const u8{ "files", "info" }) |part| {
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ trash_dir, part }, 0);
        defer a.free(path);
        const dir = gio.File.newForPath(path);
        defer dir.as(gobject.Object).unref();
        // The folder itself must be one, not a link that leads somewhere else.
        if (dir.queryFileType(.{ .nofollow_symlinks = true }, null) != .directory) continue;
        const children = dir.enumerateChildren("standard::name", .{ .nofollow_symlinks = true }, null, null) orelse continue;
        defer children.as(gobject.Object).unref();
        while (children.nextFile(null, null)) |child| {
            defer child.as(gobject.Object).unref();
            if (std.mem.eql(u8, part, "info") and try itemStays(a, trash_dir, std.mem.span(child.getName()))) continue;
            const entry = dir.getChild(child.getName());
            defer entry.as(gobject.Object).unref();
            ops.deleteTreeNoting(entry, failures);
        }
    }
}

/// Whether the item that the record `record` is about is still in the Trash.
fn itemStays(a: std.mem.Allocator, trash_dir: []const u8, record: []const u8) error{OutOfMemory}!bool {
    const suffix = ".trashinfo";
    if (!std.mem.endsWith(u8, record, suffix)) return false;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/files/{s}", .{ trash_dir, record[0 .. record.len - suffix.len] }, 0);
    defer a.free(path);
    const item = gio.File.newForPath(path);
    defer item.as(gobject.Object).unref();
    return item.queryFileType(.{ .nofollow_symlinks = true }, null) != .unknown;
}

// ---- tests ----------------------------------------------------------------------------------

const testing = std.testing;

const Tree = struct {
    root: [*:0]u8,

    fn init() !Tree {
        const root = glib.Dir.makeTmp("dkde-trash-XXXXXX", null) orelse return error.NoTmp;
        const t: Tree = .{ .root = root };
        for ([_][]const u8{ "Trash", "Trash/files", "Trash/info", "home", "outside" }) |dir| try t.folder(dir);
        return t;
    }

    fn deinit(self: Tree) void {
        const f = gio.File.newForPath(self.root);
        defer f.as(gobject.Object).unref();
        ops.deleteTree(f);
        glib.free(self.root);
    }

    fn path(self: Tree, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(testing.allocator, "{s}/{s}", .{ std.mem.span(self.root), name }, 0);
    }

    fn folder(self: Tree, name: []const u8) !void {
        const p = try self.path(name);
        defer testing.allocator.free(p);
        if (glib.mkdirWithParents(p, 0o755) != 0) return error.NoFolder;
    }

    fn write(self: Tree, name: []const u8, text: []const u8) !void {
        const p = try self.path(name);
        defer testing.allocator.free(p);
        if (glib.fileSetContents(p, text.ptr, @intCast(text.len), null) == 0) return error.WriteFailed;
    }

    fn link(self: Tree, target: []const u8, name: []const u8) !void {
        const p = try self.path(name);
        defer testing.allocator.free(p);
        const to = try self.path(target);
        defer testing.allocator.free(to);
        const f = gio.File.newForPath(p);
        defer f.as(gobject.Object).unref();
        if (f.makeSymbolicLink(to, null, null) == 0) return error.NoLink;
    }

    fn has(self: Tree, name: []const u8) !bool {
        const p = try self.path(name);
        defer testing.allocator.free(p);
        const f = gio.File.newForPath(p);
        defer f.as(gobject.Object).unref();
        return f.queryFileType(.{ .nofollow_symlinks = true }, null) != .unknown;
    }

    fn expect(self: Tree, name: []const u8, text: []const u8) !void {
        const p = try self.path(name);
        defer testing.allocator.free(p);
        var contents: [*]u8 = undefined;
        var length: usize = 0;
        if (glib.fileGetContents(p, &contents, &length, null) == 0) return error.ReadFailed;
        defer glib.free(contents);
        try testing.expectEqualStrings(text, contents[0..length]);
    }

    fn record(self: Tree, item: []const u8, came_from: []const u8) !void {
        const from = try self.path(came_from);
        defer testing.allocator.free(from);
        const name = try std.fmt.allocPrint(testing.allocator, "Trash/info/{s}.trashinfo", .{item});
        defer testing.allocator.free(name);
        const text = try std.fmt.allocPrint(testing.allocator, "[Trash Info]\nPath={s}\nDeletionDate=2026-11-01T10:00:00\n", .{from});
        defer testing.allocator.free(text);
        try self.write(name, text);
    }

    fn restoreItem(self: Tree, item: []const u8) Error!void {
        const trash_dir = try self.path("Trash");
        defer testing.allocator.free(trash_dir);
        const name = try std.fmt.allocPrint(testing.allocator, "Trash/files/{s}", .{item});
        defer testing.allocator.free(name);
        const p = try self.path(name);
        defer testing.allocator.free(p);
        const f = gio.File.newForPath(p);
        defer f.as(gobject.Object).unref();
        return restore(testing.allocator, trash_dir, f, null);
    }
};

test "emptying the Trash deletes links, never what they point to" {
    const t = try Tree.init();
    defer t.deinit();
    try t.write("outside/precious", "keep me");
    try t.folder("Trash/files/folder/deeper");
    try t.write("Trash/files/folder/deeper/junk", "x");
    try t.link("outside", "Trash/files/link-to-folder");
    try t.link("outside/precious", "Trash/files/folder/link-to-file");
    try t.link("outside", "Trash/files/folder/deeper/nested-link");
    try t.record("folder", "home/folder");
    const trash_dir = try t.path("Trash");
    defer testing.allocator.free(trash_dir);
    var failures: ops.Failures = .{};
    try empty(testing.allocator, trash_dir, &failures);
    try testing.expectEqual(@as(u64, 0), failures.count);
    for ([_][]const u8{ "Trash/files/folder", "Trash/files/link-to-folder", "Trash/info/folder.trashinfo" }) |gone| try testing.expect(!try t.has(gone));
    try t.expect("outside/precious", "keep me");
}

test "what cannot be deleted stays restorable, and is reported" {
    if (std.c.getuid() == 0) return error.SkipZigTest;
    const t = try Tree.init();
    defer t.deinit();
    try t.folder("Trash/files/stuck");
    try t.write("Trash/files/stuck/inside", "x");
    try t.record("stuck", "home/stuck");
    try t.write("Trash/files/fine", "y");
    try t.record("fine", "home/fine");
    const stuck = try t.path("Trash/files/stuck");
    defer testing.allocator.free(stuck);
    // Nothing can be taken out of a folder that may not be written.
    if (std.c.chmod(stuck, 0o500) != 0) return error.NoMode;
    defer _ = std.c.chmod(stuck, 0o755);
    const trash_dir = try t.path("Trash");
    defer testing.allocator.free(trash_dir);
    var failures: ops.Failures = .{};
    try empty(testing.allocator, trash_dir, &failures);
    try testing.expectEqual(@as(u64, 1), failures.count);
    try testing.expect(try t.has("Trash/files/stuck/inside"));
    try testing.expect(try t.has("Trash/info/stuck.trashinfo"));
    try testing.expect(!try t.has("Trash/files/fine"));
    try testing.expect(!try t.has("Trash/info/fine.trashinfo"));
}

test "restoring puts an item back and overwrites nothing" {
    const t = try Tree.init();
    defer t.deinit();
    try t.write("Trash/files/note", "trashed");
    try t.record("note", "home/note");
    try t.write("home/note", "newer");
    try testing.expectError(error.MoveFailed, t.restoreItem("note"));
    try t.expect("home/note", "newer");
    try t.expect("Trash/files/note", "trashed");
    try testing.expect(try t.has("Trash/info/note.trashinfo"));

    const home_note = try t.path("home/note");
    defer testing.allocator.free(home_note);
    _ = glib.remove(home_note);
    try t.restoreItem("note");
    try t.expect("home/note", "trashed");
    try testing.expect(!try t.has("Trash/files/note"));
    try testing.expect(!try t.has("Trash/info/note.trashinfo"));
}

test "only what lies in the Trash itself is restored" {
    const t = try Tree.init();
    defer t.deinit();
    // A record for a trashed "report", and other files of that name.
    try t.record("report", "home/where-it-was");
    try t.write("Trash/files/report", "the trashed one");
    try t.folder("Trash/files/folder");
    try t.write("Trash/files/folder/report", "inside a trashed folder");
    try t.write("outside/report", "an ordinary file");
    const trash_dir = try t.path("Trash");
    defer testing.allocator.free(trash_dir);
    for ([_][]const u8{ "outside/report", "Trash/files/folder/report" }) |name| {
        const p = try t.path(name);
        defer testing.allocator.free(p);
        const f = gio.File.newForPath(p);
        defer f.as(gobject.Object).unref();
        try testing.expectError(error.NotInTrash, restore(testing.allocator, trash_dir, f, null));
        try testing.expect(try t.has(name));
    }
    try testing.expect(try t.has("Trash/info/report.trashinfo"));
}

test "restoring a link moves the link, and an item without a record stays" {
    const t = try Tree.init();
    defer t.deinit();
    try t.write("outside/precious", "keep me");
    try t.link("outside/precious", "Trash/files/shortcut");
    try t.record("shortcut", "home/shortcut");
    try t.restoreItem("shortcut");
    try testing.expect(try t.has("home/shortcut"));
    try t.expect("outside/precious", "keep me");

    try t.write("Trash/files/orphan", "x");
    try testing.expectError(error.NoRecord, t.restoreItem("orphan"));
    try testing.expect(try t.has("Trash/files/orphan"));
}
