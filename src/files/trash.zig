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

/// A Trash folder (the one holding `files/` and `info/`). `top` is the drive
/// it belongs to, whose records name places relative to it; null for the
/// Trash in your home folder, whose records are absolute.
pub const Place = struct { dir: [:0]u8, top: ?[:0]u8 = null };

pub fn freePlaces(a: std.mem.Allocator, places: *std.ArrayList(Place)) void {
    for (places.items) |p| {
        a.free(p.dir);
        if (p.top) |top| a.free(top);
    }
    places.deinit(a);
}

/// Adds the Trash folders user `uid` has on the drives mounted at `tops`, as
/// the XDG trash specification lays them out: `.Trash/<uid>` in a shared
/// `.Trash` that is a sticky folder, and `.Trash-<uid>`. None may be a link,
/// and each must be the user's own: a drive's contents are anyone's.
pub fn volumePlaces(a: std.mem.Allocator, tops: []const []const u8, uid: u32, out: *std.ArrayList(Place)) !void {
    for (tops) |top| {
        const base = std.mem.trimEnd(u8, top, "/");
        var shared_buf: [4096]u8 = undefined;
        const shared = std.fmt.bufPrintSentinel(&shared_buf, "{s}/.Trash", .{base}, 0) catch continue;
        const shared_ok = if (looked(shared)) |l| l.is_dir and l.mode & 0o1000 != 0 else false;
        var first_buf: [4096]u8 = undefined;
        var second_buf: [4096]u8 = undefined;
        const candidates = [_]?[:0]const u8{
            if (shared_ok) std.fmt.bufPrintSentinel(&first_buf, "{s}/{d}", .{ shared, uid }, 0) catch null else null,
            std.fmt.bufPrintSentinel(&second_buf, "{s}/.Trash-{d}", .{ base, uid }, 0) catch null,
        };
        for (candidates) |candidate| {
            const dir = candidate orelse continue;
            const l = looked(dir) orelse continue;
            if (!l.is_dir or l.uid != uid) continue;
            var files_buf: [4096]u8 = undefined;
            const files = std.fmt.bufPrintSentinel(&files_buf, "{s}/files", .{dir}, 0) catch continue;
            if (!(if (looked(files)) |f| f.is_dir else false)) continue;
            const owned = try a.dupeSentinel(u8, dir, 0);
            errdefer a.free(owned);
            const owned_top = try a.dupeSentinel(u8, top, 0);
            errdefer a.free(owned_top);
            try out.append(a, .{ .dir = owned, .top = owned_top });
        }
    }
}

const Looked = struct { is_dir: bool, mode: u32, uid: u32 };

/// What is at `path` itself, not what a link there leads to.
fn looked(path: [:0]const u8) ?Looked {
    const file = gio.File.newForPath(path);
    defer file.as(gobject.Object).unref();
    const info = file.queryInfo("standard::type,unix::mode,unix::uid", .{ .nofollow_symlinks = true }, null, null) orelse return null;
    defer info.as(gobject.Object).unref();
    // Some mounts answer without saying what the thing is.
    if (info.hasAttribute("standard::type") == 0) return null;
    return .{ .is_dir = info.getFileType() == .directory, .mode = info.getAttributeUint32("unix::mode"), .uid = info.getAttributeUint32("unix::uid") };
}

/// Whether `place` has anything in it.
pub fn holdsSomething(place: Place) bool {
    var buf: [4096]u8 = undefined;
    const files = std.fmt.bufPrintSentinel(&buf, "{s}/files", .{place.dir}, 0) catch return false;
    const dir = gio.File.newForPath(files);
    defer dir.as(gobject.Object).unref();
    const children = dir.enumerateChildren("standard::name", .{ .nofollow_symlinks = true }, null, null) orelse return false;
    defer children.as(gobject.Object).unref();
    const first = children.nextFile(null, null) orelse return false;
    first.as(gobject.Object).unref();
    return true;
}

/// The place whose `files/` holds `path`, or is it.
pub fn placeOf(places: []const Place, path: []const u8) ?Place {
    for (places) |p| {
        if (!std.mem.startsWith(u8, path, p.dir)) continue;
        const rest = path[p.dir.len..];
        // Whole names: ".../files-old" is not inside ".../files".
        if (std.mem.eql(u8, rest, "/files") or std.mem.startsWith(u8, rest, "/files/")) return p;
    }
    return null;
}

extern fn realpath(path: [*:0]const u8, resolved: ?[*]u8) ?[*:0]u8;
extern fn free(ptr: ?*anyopaque) void;

/// Where a record on the drive at `top` puts its item: below the drive, by a
/// relative path with no "..", through no link that leads off it. Anything
/// else could have been written to put a file wherever its writer liked.
fn volumeDestination(a: std.mem.Allocator, top: []const u8, original: []const u8) Error![:0]u8 {
    if (original.len == 0 or std.fs.path.isAbsolute(original)) return error.NoRecord;
    var parts = std.mem.splitScalar(u8, original, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.NoRecord;
    const joined = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ std.mem.trimEnd(u8, top, "/"), original }, 0);
    errdefer a.free(joined);
    // The deepest folder on the way that exists says where the path really goes.
    var at: []const u8 = std.fs.path.dirname(joined) orelse return error.NoRecord;
    const real_parent = while (true) {
        const z = try a.dupeSentinel(u8, at, 0);
        defer a.free(z);
        if (realpath(z, null)) |r| break r;
        at = std.fs.path.dirname(at) orelse return error.NoRecord;
    };
    defer free(@ptrCast(real_parent));
    const topz = try a.dupeSentinel(u8, top, 0);
    defer a.free(topz);
    const real_top = realpath(topz, null) orelse return error.NoRecord;
    defer free(@ptrCast(real_top));
    const t = std.mem.trimEnd(u8, std.mem.span(real_top), "/");
    const parent = std.mem.span(real_parent);
    if (!std.mem.startsWith(u8, parent, t) or (parent.len != t.len and parent[t.len] != '/')) return error.NoRecord;
    return joined;
}

/// Moves `item`, which is in `place`'s `files/`, back to where its record says it came from. Nothing there is
/// overwritten. On `error.MoveFailed`, `why` holds the reason (the caller frees it with `glib.Error.free`).
pub fn restore(a: std.mem.Allocator, place: Place, item: *gio.File, why: ?*?*glib.Error) Error!void {
    const trash_dir: []const u8 = place.dir;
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
    const originalz = if (place.top) |top|
        try volumeDestination(a, top, original)
    else blk: {
        // A relative path would be taken from wherever this program happens to be.
        if (!std.fs.path.isAbsolute(original)) return error.NoRecord;
        break :blk try a.dupeSentinel(u8, original, 0);
    };
    defer a.free(originalz);

    const dest = gio.File.newForPath(originalz);
    defer dest.as(gobject.Object).unref();
    // The folder it came from may be gone: it is made again (below the drive, for a drive's trash:
    // `volumeDestination` has seen to that).
    if (dest.getParent()) |up| {
        defer up.as(gobject.Object).unref();
        var made: ?*glib.Error = null;
        _ = up.makeDirectoryWithParents(null, &made);
        if (made) |e| e.free();
    }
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

/// Where each trashed file came from, read once from the records, so that taking back many items does not
/// read the whole Trash once for each.
pub const Index = struct {
    const Hit = struct { item: [:0]u8, date: [32]u8, len: usize, place: usize };

    arena: std.heap.ArenaAllocator,
    by_original: std.StringHashMapUnmanaged(Hit) = .empty,
    places: usize = 0,

    pub fn init(a: std.mem.Allocator) Index {
        return .{ .arena = std.heap.ArenaAllocator.init(a) };
    }

    pub fn deinit(self: *Index) void {
        self.arena.deinit();
    }

    /// Reads the records of `place`. A place added earlier wins over a later one; within a place the
    /// newest item wins.
    pub fn add(self: *Index, place: Place) error{OutOfMemory}!void {
        const a = self.arena.allocator();
        const number = self.places;
        self.places += 1;
        const info_dir = try std.fmt.allocPrintSentinel(a, "{s}/info", .{place.dir}, 0);
        const dir = gio.File.newForPath(info_dir);
        defer dir.as(gobject.Object).unref();
        const children = dir.enumerateChildren("standard::name", .{ .nofollow_symlinks = true }, null, null) orelse return;
        defer children.as(gobject.Object).unref();
        while (children.nextFile(null, null)) |child| {
            defer child.as(gobject.Object).unref();
            const name = std.mem.span(child.getName());
            if (!std.mem.endsWith(u8, name, ".trashinfo")) continue;
            const record = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ info_dir, name }, 0);
            var contents: [*]u8 = undefined;
            var length: usize = 0;
            if (glib.fileGetContents(record, &contents, &length, null) == 0) continue;
            defer glib.free(contents);
            const text = contents[0..length];
            const came = (pure.trashOriginalPath(a, text) catch continue) orelse continue;
            const joined: ?[:0]u8 = if (place.top) |top| volumeDestination(a, top, came) catch null else null;
            const full: []const u8 = if (joined) |j| j else came;
            // DeletionDate is local time as YYYY-MM-DDThh:mm:ss: it sorts as text.
            var date: []const u8 = "";
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| if (std.mem.startsWith(u8, line, "DeletionDate=")) {
                date = std.mem.trim(u8, line["DeletionDate=".len..], " \r");
            };
            var hit: Hit = .{ .item = undefined, .date = undefined, .len = @min(date.len, 32), .place = number };
            @memcpy(hit.date[0..hit.len], date[0..hit.len]);
            const slot = try self.by_original.getOrPut(a, full);
            if (slot.found_existing) {
                const old = slot.value_ptr;
                if (old.place != number) continue;
                if (std.mem.order(u8, hit.date[0..hit.len], old.date[0..old.len]) == .lt) continue;
            } else slot.key_ptr.* = try a.dupe(u8, full);
            hit.item = try std.fmt.allocPrintSentinel(a, "{s}/files/{s}", .{ place.dir, name[0 .. name.len - ".trashinfo".len] }, 0);
            slot.value_ptr.* = hit;
        }
    }

    /// The trashed item and the number of its place (in the order added); it is handed out once.
    pub fn take(self: *Index, original: []const u8) ?struct { item: [:0]const u8, place: usize } {
        const kv = self.by_original.fetchRemove(original) orelse return null;
        return .{ .item = kv.value.item, .place = kv.value.place };
    }
};

/// The item in `place`'s `files/` that was trashed from `original` (the newest, when several were),
/// or null. Only the records are read.
pub fn findTrashed(a: std.mem.Allocator, place: Place, original: []const u8) error{OutOfMemory}!?[:0]u8 {
    var index = Index.init(a);
    defer index.deinit();
    try index.add(place);
    const found = index.take(original) orelse return null;
    return try a.dupeSentinel(u8, found.item, 0);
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
        return restore(testing.allocator, .{ .dir = trash_dir }, f, null);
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

test "restoring makes the folder it came from again" {
    const t = try Tree.init();
    defer t.deinit();
    try t.write("Trash/files/note", "trashed");
    try t.record("note", "home/gone/deeper/note");
    try t.restoreItem("note");
    try t.expect("home/gone/deeper/note", "trashed");
    try testing.expect(!try t.has("Trash/files/note"));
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
        try testing.expectError(error.NotInTrash, restore(testing.allocator, .{ .dir = trash_dir }, f, null));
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

test "a drive's trash is found, restored from by relative paths, and trusted no further" {
    const a = testing.allocator;
    const t = try Tree.init();
    defer t.deinit();
    const uid: u32 = std.c.getuid();
    var name_buf: [64]u8 = undefined;
    const own = try std.fmt.bufPrint(&name_buf, "drive/.Trash-{d}", .{uid});
    var path_buf: [128]u8 = undefined;
    try t.folder(try std.fmt.bufPrint(&path_buf, "{s}/files", .{own}));
    try t.folder(try std.fmt.bufPrint(&path_buf, "{s}/info", .{own}));
    try t.folder("drive/docs");
    // A shared .Trash without the sticky bit is not to be used.
    try t.folder(try std.fmt.bufPrint(&path_buf, "drive/.Trash/{d}/files", .{uid}));
    const top = try t.path("drive");
    defer a.free(top);
    var places: std.ArrayList(Place) = .empty;
    defer freePlaces(a, &places);
    try volumePlaces(a, &.{top}, uid, &places);
    try testing.expectEqual(@as(usize, 1), places.items.len);
    try testing.expect(!holdsSomething(places.items[0]));
    // Another user's is not this one's.
    var others: std.ArrayList(Place) = .empty;
    defer freePlaces(a, &others);
    try volumePlaces(a, &.{top}, uid + 1, &others);
    try testing.expectEqual(@as(usize, 0), others.items.len);

    const Case = struct {
        fn run(tree: Tree, place: Place, trash: []const u8, record_path: []const u8) !Error!void {
            var b: [160]u8 = undefined;
            try tree.write(try std.fmt.bufPrint(&b, "{s}/files/note", .{trash}), "trashed");
            var text_buf: [300]u8 = undefined;
            const text = try std.fmt.bufPrint(&text_buf, "[Trash Info]\nPath={s}\n", .{record_path});
            try tree.write(try std.fmt.bufPrint(&b, "{s}/info/note.trashinfo", .{trash}), text);
            const item_path = try tree.path(try std.fmt.bufPrint(&b, "{s}/files/note", .{trash}));
            defer testing.allocator.free(item_path);
            const item = gio.File.newForPath(item_path);
            defer item.as(gobject.Object).unref();
            return restore(testing.allocator, place, item, null);
        }
    };
    const place = places.items[0];
    const outside = try t.path("outside/note");
    defer a.free(outside);
    try t.link("outside", "drive/way-out");
    for ([_][]const u8{ "../outside/note", outside, "way-out/note", "way-out/deeper/note", "" }) |bad| {
        try testing.expectError(error.NoRecord, try Case.run(t, place, own, bad));
        try testing.expect(!try t.has("outside/note"));
    }
    try (try Case.run(t, place, own, "docs/note"));
    try t.expect("drive/docs/note", "trashed");
    try testing.expect(placeOf(places.items, "/elsewhere") == null);
    var files_buf: [4096]u8 = undefined;
    try testing.expect(placeOf(places.items, try std.fmt.bufPrint(&files_buf, "{s}/files/sub", .{place.dir})) != null);
    try testing.expect(placeOf(places.items, try std.fmt.bufPrint(&files_buf, "{s}/files-old", .{place.dir})) == null);
}

test "findTrashed names the newest item trashed from a place, and none for a place never trashed" {
    const t = try Tree.init();
    defer t.deinit();
    try t.write("Trash/files/doc", "old");
    try t.write("Trash/files/doc.2", "new");
    try t.write("Trash/files/other", "x");
    const from = try t.path("home/doc");
    defer testing.allocator.free(from);
    const elsewhere = try t.path("home/other");
    defer testing.allocator.free(elsewhere);
    // Two records for the same place; the later date wins whatever the order of listing.
    const first = try std.fmt.allocPrint(testing.allocator, "[Trash Info]\nPath={s}\nDeletionDate=2026-11-01T10:00:00\n", .{from});
    defer testing.allocator.free(first);
    const second = try std.fmt.allocPrint(testing.allocator, "[Trash Info]\nPath={s}\nDeletionDate=2026-12-01T10:00:00\n", .{from});
    defer testing.allocator.free(second);
    try t.write("Trash/info/doc.trashinfo", first);
    try t.write("Trash/info/doc.2.trashinfo", second);
    try t.record("other", "home/other");
    const trash_dir = try t.path("Trash");
    defer testing.allocator.free(trash_dir);
    const place: Place = .{ .dir = trash_dir };

    const found = (try findTrashed(testing.allocator, place, from)).?;
    defer testing.allocator.free(found);
    try testing.expect(std.mem.endsWith(u8, found, "/Trash/files/doc.2"));
    try testing.expect((try findTrashed(testing.allocator, place, "/nowhere/at/all")) == null);
    try testing.expect((try findTrashed(testing.allocator, .{ .dir = @constCast("/nonexistent-trash") }, from)) == null);
}
