// SPDX-License-Identifier: GPL-2.0-or-later
//! Undo and redo for the file manager's own operations: rename, move, copy, move to Trash, and making a
//! folder, a file or a link. No GTK, so it is tested.
//!
//! The rules are strict, because an undo that goes wrong loses files:
//!  * Nothing is ever overwritten. A name that is taken again makes the undo say so and stop.
//!  * Nothing is ever deleted. Undoing a copy or a creation moves the item to the Trash.
//!  * Only places on this computer are touched, by absolute path, and only on one drive: a move that
//!    had to copy across drives is not recorded (the journal is cleared instead).
//!  * What is not as the entry says (the item is gone, the folder is gone) is reported, not guessed at.

const std = @import("std");
const linux = std.os.linux;
const glib = @import("glib2");
const common = @import("common");

pub const Kind = enum {
    /// from = the old path, to = the new one; the same folder or another on the same drive.
    rename,
    move,
    /// from = the source, to = the copy that was made. Undone by moving the copy to the Trash.
    copy,
    /// from = where it was. Undone by taking it back out of the Trash.
    trash,
    /// to = the new folder, file or link (from = the link's target).
    create_folder,
    create_file,
    create_link,
};

pub const Pair = struct { from: []u8, to: []u8 };

pub const Entry = struct {
    kind: Kind,
    pairs: []Pair,

    pub fn deinit(self: Entry, a: std.mem.Allocator) void {
        for (self.pairs) |p| {
            a.free(p.from);
            a.free(p.to);
        }
        a.free(self.pairs);
    }
};

/// What the journal cannot do itself: the Trash.
pub const Backend = struct {
    ctx: *anyopaque,
    /// Moves `path` to the Trash.
    trash: *const fn (ctx: *anyopaque, path: []const u8) bool,
    /// Takes the newest item that was trashed from `original` out of the Trash, back to `original`.
    untrash: *const fn (ctx: *anyopaque, original: []const u8) bool,
};

pub const max_entries = 50;

pub const Journal = struct {
    a: std.mem.Allocator,
    undone: std.ArrayList(Entry) = .empty,
    redone: std.ArrayList(Entry) = .empty,

    pub fn init(a: std.mem.Allocator) Journal {
        return .{ .a = a };
    }

    pub fn deinit(self: *Journal) void {
        self.clear();
        self.undone.deinit(self.a);
        self.redone.deinit(self.a);
    }

    /// Forgets everything: an operation that cannot be undone came after it.
    pub fn clear(self: *Journal) void {
        for (self.undone.items) |e| e.deinit(self.a);
        for (self.redone.items) |e| e.deinit(self.a);
        self.undone.clearRetainingCapacity();
        self.redone.clearRetainingCapacity();
    }

    /// Notes what was just done (takes `entry`, and frees it when it is not kept). A new operation ends
    /// whatever could have been redone.
    pub fn record(self: *Journal, entry: Entry) void {
        if (entry.pairs.len == 0 or !pathsAreSafe(entry)) return entry.deinit(self.a);
        for (self.redone.items) |e| e.deinit(self.a);
        self.redone.clearRetainingCapacity();
        if (self.undone.items.len >= max_entries) self.undone.orderedRemove(0).deinit(self.a);
        self.undone.append(self.a, entry) catch entry.deinit(self.a);
    }

    pub fn canUndo(self: *const Journal) bool {
        return self.undone.items.len > 0;
    }

    pub fn canRedo(self: *const Journal) bool {
        return self.redone.items.len > 0;
    }

    pub const Outcome = struct {
        /// How many items were put back (or done again).
        done: usize = 0,
        /// How many could not be, and why the first could not.
        failed: usize = 0,
        why: [200]u8 = undefined,
        why_len: usize = 0,

        pub fn reason(self: *const Outcome) []const u8 {
            return self.why[0..self.why_len];
        }

        fn fail(self: *Outcome, comptime fmt: []const u8, args: anytype) void {
            if (self.failed == 0) {
                const text: []const u8 = std.fmt.bufPrint(&self.why, fmt, args) catch self.why[0..0];
                self.why_len = text.len;
            }
            self.failed += 1;
        }
    };

    /// Undoes the last operation. Items that could not be put back are reported and left as they are.
    pub fn undo(self: *Journal, backend: Backend) ?Outcome {
        const entry = self.undone.pop() orelse return null;
        return self.apply(entry, backend, true);
    }

    pub fn redo(self: *Journal, backend: Backend) ?Outcome {
        const entry = self.redone.pop() orelse return null;
        return self.apply(entry, backend, false);
    }

    fn apply(self: *Journal, entry: Entry, backend: Backend, undoing: bool) Outcome {
        var out: Outcome = .{};
        var worked: std.ArrayList(Pair) = .empty;
        defer worked.deinit(self.a);
        // Last first: what was done last is undone first (a folder made, then a file made in it).
        var i = entry.pairs.len;
        while (i > 0) {
            i -= 1;
            const pair = entry.pairs[i];
            const ok = if (undoing) undoOne(entry.kind, pair, backend, &out) else redoOne(entry.kind, pair, backend, &out);
            if (ok) {
                out.done += 1;
                worked.append(self.a, pair) catch {};
            }
        }
        // What was undone can be redone, and the other way round. Whatever could not be applied is
        // dropped with the entry: it is not as it was.
        const next_kind = entry.kind;
        const target = if (undoing) &self.redone else &self.undone;
        const redoable = !(undoing and entry.kind == .copy); // a copy is not made again
        if (worked.items.len > 0 and redoable) {
            if (self.a.alloc(Pair, worked.items.len)) |pairs| {
                var n: usize = 0;
                // Keep the original order.
                var j = worked.items.len;
                while (j > 0) {
                    j -= 1;
                    pairs[n] = worked.items[j];
                    n += 1;
                }
                // The strings now belong to the new entry; the old entry gives up only the pairs that failed.
                target.append(self.a, .{ .kind = next_kind, .pairs = pairs }) catch {
                    self.a.free(pairs);
                    entry.deinit(self.a);
                    return out;
                };
                for (entry.pairs) |p| {
                    var moved = false;
                    for (worked.items) |w| if (w.from.ptr == p.from.ptr and w.to.ptr == p.to.ptr) {
                        moved = true;
                    };
                    if (!moved) {
                        self.a.free(p.from);
                        self.a.free(p.to);
                    }
                }
                self.a.free(entry.pairs);
                return out;
            } else |_| {}
        }
        entry.deinit(self.a);
        return out;
    }

    /// "Undo Move 3 items", for a menu; "Undo" when nothing can be undone.
    pub fn undoLabel(self: *const Journal, buf: []u8) []const u8 {
        return label(buf, "Undo", if (self.undone.items.len > 0) self.undone.items[self.undone.items.len - 1] else null);
    }

    pub fn redoLabel(self: *const Journal, buf: []u8) []const u8 {
        return label(buf, "Redo", if (self.redone.items.len > 0) self.redone.items[self.redone.items.len - 1] else null);
    }
};

fn label(buf: []u8, verb: []const u8, entry: ?Entry) []const u8 {
    const e = entry orelse return std.fmt.bufPrint(buf, "{s}", .{verb}) catch verb;
    const what = switch (e.kind) {
        .rename => "Rename",
        .move => "Move",
        .copy => "Copy",
        .trash => "Move to Trash",
        .create_folder => "New Folder",
        .create_file => "New File",
        .create_link => "Create Link",
    };
    if (e.pairs.len == 1) return std.fmt.bufPrint(buf, "{s} {s}", .{ verb, what }) catch verb;
    return std.fmt.bufPrint(buf, "{s} {s} ({d} items)", .{ verb, what, e.pairs.len }) catch verb;
}

fn pathsAreSafe(entry: Entry) bool {
    for (entry.pairs) |p| {
        if (!isPath(p.to) and !(entry.kind == .trash)) return false;
        if (entry.kind != .create_link and entry.kind != .create_folder and entry.kind != .create_file and !isPath(p.from)) return false;
        if (entry.kind == .trash and !isPath(p.from)) return false;
    }
    return true;
}

fn isPath(s: []const u8) bool {
    return s.len > 1 and s[0] == '/' and std.mem.indexOfScalar(u8, s, 0) == null and s.len < std.fs.max_path_bytes;
}

// ---- the file system -----------------------------------------------------------------------------

fn present(path: [:0]const u8) bool {
    return glib.fileTest(path, .{ .exists = true }) != 0 or glib.fileTest(path, .{ .is_symlink = true }) != 0;
}

fn parentPresent(path: []const u8) bool {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return false;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&buf, "{s}", .{if (slash == 0) "/" else path[0..slash]}, 0) catch return false;
    return glib.fileTest(dir, .{ .is_dir = true }) != 0;
}

/// Renames `from` to `to`, and refuses (EEXIST) to replace anything that is at `to`.
fn renameNoReplace(from: []const u8, to: []const u8, out: *Journal.Outcome) bool {
    var a_buf: [std.fs.max_path_bytes]u8 = undefined;
    var b_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old = std.fmt.bufPrintSentinel(&a_buf, "{s}", .{from}, 0) catch return false;
    const new = std.fmt.bufPrintSentinel(&b_buf, "{s}", .{to}, 0) catch return false;
    if (!present(old)) {
        out.fail("{s} is no longer there", .{baseName(from)});
        return false;
    }
    if (present(new)) {
        out.fail("{s} already exists", .{baseName(to)});
        return false;
    }
    if (!parentPresent(to)) {
        out.fail("the folder of {s} is gone", .{baseName(to)});
        return false;
    }
    const rc = linux.renameat2(linux.AT.FDCWD, old, linux.AT.FDCWD, new, .{ .NOREPLACE = true });
    switch (linux.errno(rc)) {
        .SUCCESS => return true,
        .XDEV => out.fail("{s} is on another drive now", .{baseName(from)}),
        .EXIST => out.fail("{s} already exists", .{baseName(to)}),
        else => |e| out.fail("{s}: {s}", .{ baseName(from), @tagName(e) }),
    }
    return false;
}

fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

fn undoOne(kind: Kind, pair: Pair, backend: Backend, out: *Journal.Outcome) bool {
    switch (kind) {
        .rename, .move => return renameNoReplace(pair.to, pair.from, out),
        .copy, .create_folder, .create_file, .create_link => {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{pair.to}, 0) catch return false;
            if (!present(z)) {
                out.fail("{s} is no longer there", .{baseName(pair.to)});
                return false;
            }
            if (!backend.trash(backend.ctx, pair.to)) {
                out.fail("{s} could not be moved to the Trash", .{baseName(pair.to)});
                return false;
            }
            return true;
        },
        .trash => {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{pair.from}, 0) catch return false;
            if (present(z)) {
                out.fail("{s} already exists", .{baseName(pair.from)});
                return false;
            }
            if (!backend.untrash(backend.ctx, pair.from)) {
                out.fail("{s} is not in the Trash any more", .{baseName(pair.from)});
                return false;
            }
            return true;
        },
    }
}

fn redoOne(kind: Kind, pair: Pair, backend: Backend, out: *Journal.Outcome) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    switch (kind) {
        .rename, .move => return renameNoReplace(pair.from, pair.to, out),
        .copy => return false, // not offered: a copy is not made again
        .trash => {
            const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{pair.from}, 0) catch return false;
            if (!present(z)) {
                out.fail("{s} is no longer there", .{baseName(pair.from)});
                return false;
            }
            if (!backend.trash(backend.ctx, pair.from)) {
                out.fail("{s} could not be moved to the Trash", .{baseName(pair.from)});
                return false;
            }
            return true;
        },
        .create_folder, .create_file, .create_link => {
            const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{pair.to}, 0) catch return false;
            if (present(z)) {
                out.fail("{s} already exists", .{baseName(pair.to)});
                return false;
            }
            if (!parentPresent(pair.to)) {
                out.fail("the folder of {s} is gone", .{baseName(pair.to)});
                return false;
            }
            const rc: usize = switch (kind) {
                .create_folder => linux.mkdirat(linux.AT.FDCWD, z, 0o755),
                .create_file => linux.openat(linux.AT.FDCWD, z, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644),
                else => blk: {
                    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const target = std.fmt.bufPrintSentinel(&target_buf, "{s}", .{pair.from}, 0) catch return false;
                    break :blk linux.symlinkat(target, linux.AT.FDCWD, z);
                },
            };
            if (linux.errno(rc) != .SUCCESS) {
                out.fail("{s} could not be made again", .{baseName(pair.to)});
                return false;
            }
            if (kind == .create_file) _ = linux.close(@intCast(rc));
            return true;
        },
    }
}

// ---- tests ---------------------------------------------------------------------------------------

/// A Trash made of a folder: "moving to the Trash" renames into it, with a number so names never clash.
const FakeTrash = struct {
    dir: []const u8,
    seq: u32 = 0,
    /// original path -> where it went
    kept: std.StringHashMapUnmanaged([]u8) = .empty,

    fn backend(self: *FakeTrash) Backend {
        return .{ .ctx = self, .trash = trashFn, .untrash = untrashFn };
    }

    fn trashFn(ctx: *anyopaque, path: []const u8) bool {
        const self: *FakeTrash = @ptrCast(@alignCast(ctx));
        self.seq += 1;
        var out: Journal.Outcome = .{};
        const to = std.fmt.allocPrint(std.testing.allocator, "{s}/{d}-{s}", .{ self.dir, self.seq, baseName(path) }) catch return false;
        if (!renameNoReplace(path, to, &out)) {
            std.testing.allocator.free(to);
            return false;
        }
        const key = std.testing.allocator.dupe(u8, path) catch return false;
        if (self.kept.fetchPut(std.testing.allocator, key, to) catch null) |old| {
            std.testing.allocator.free(old.key);
            std.testing.allocator.free(old.value);
        }
        return true;
    }

    fn untrashFn(ctx: *anyopaque, original: []const u8) bool {
        const self: *FakeTrash = @ptrCast(@alignCast(ctx));
        const kv = self.kept.fetchRemove(original) orelse return false;
        defer std.testing.allocator.free(kv.key);
        defer std.testing.allocator.free(kv.value);
        var out: Journal.Outcome = .{};
        return renameNoReplace(kv.value, original, &out);
    }

    fn deinit(self: *FakeTrash) void {
        var it = self.kept.iterator();
        while (it.next()) |e| {
            std.testing.allocator.free(e.key_ptr.*);
            std.testing.allocator.free(e.value_ptr.*);
        }
        self.kept.deinit(std.testing.allocator);
    }
};

fn mkEntry(kind: Kind, pairs: []const [2][]const u8) !Entry {
    const a = std.testing.allocator;
    const list = try a.alloc(Pair, pairs.len);
    for (pairs, 0..) |p, i| list[i] = .{ .from = try a.dupe(u8, p[0]), .to = try a.dupe(u8, p[1]) };
    return .{ .kind = kind, .pairs = list };
}

fn joined(dir: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ dir, name });
}

fn makeFile(p: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = try std.fmt.bufPrintSentinel(&buf, "{s}", .{p}, 0);
    const fd = linux.openat(linux.AT.FDCWD, z, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    if (linux.errno(fd) != .SUCCESS) return error.CreateFailed;
    _ = linux.close(@intCast(fd));
}

fn exists(p: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{p}, 0) catch return false;
    return present(z);
}

fn scratch(comptime prefix: []const u8) ![]u8 {
    const root = glib.Dir.makeTmp(prefix ++ "-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    return std.testing.allocator.dupe(u8, std.mem.span(root));
}

fn wipe(dir: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch return;
    common.testtmp.wipe(z);
}

test "a rename is undone and redone, and never over a name that is taken" {
    const a = std.testing.allocator;
    const dir = try scratch("dkde-undo");
    defer a.free(dir);
    defer wipe(dir);
    const old = try joined(dir, "old");
    defer a.free(old);
    const new = try joined(dir, "new");
    defer a.free(new);
    try makeFile(new); // as if renamed already
    var trash: FakeTrash = .{ .dir = dir };
    defer trash.deinit();
    var j = Journal.init(a);
    defer j.deinit();
    j.record(try mkEntry(.rename, &.{.{ old, new }}));
    try std.testing.expect(j.canUndo() and !j.canRedo());

    // The old name has been taken in the meantime: nothing is overwritten, and it says so.
    try makeFile(old);
    const refused = j.undo(trash.backend()).?;
    try std.testing.expectEqual(@as(usize, 1), refused.failed);
    try std.testing.expect(std.mem.indexOf(u8, refused.reason(), "already exists") != null);
    try std.testing.expect(exists(old) and exists(new));
    try std.testing.expect(!j.canUndo());

    // Free again: undone, then redone.
    var rm_buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = linux.unlink(try std.fmt.bufPrintSentinel(&rm_buf, "{s}", .{old}, 0));
    j.record(try mkEntry(.rename, &.{.{ old, new }}));
    const undone = j.undo(trash.backend()).?;
    try std.testing.expectEqual(@as(usize, 1), undone.done);
    try std.testing.expect(exists(old) and !exists(new));
    try std.testing.expect(j.canRedo());
    const redone = j.redo(trash.backend()).?;
    try std.testing.expectEqual(@as(usize, 1), redone.done);
    try std.testing.expect(!exists(old) and exists(new));
    try std.testing.expect(j.canUndo() and !j.canRedo());
}

test "undoing a copy or a creation trashes it, and a copy is not made again" {
    const a = std.testing.allocator;
    const dir = try scratch("dkde-undo");
    defer a.free(dir);
    defer wipe(dir);
    const trash_dir = try joined(dir, "trash");
    defer a.free(trash_dir);
    var mk: [std.fs.max_path_bytes]u8 = undefined;
    _ = linux.mkdirat(linux.AT.FDCWD, try std.fmt.bufPrintSentinel(&mk, "{s}", .{trash_dir}, 0), 0o755);
    var trash: FakeTrash = .{ .dir = trash_dir };
    defer trash.deinit();
    const src = try joined(dir, "src");
    defer a.free(src);
    const copy = try joined(dir, "src (copy 1)");
    defer a.free(copy);
    try makeFile(src);
    try makeFile(copy);
    var j = Journal.init(a);
    defer j.deinit();
    j.record(try mkEntry(.copy, &.{.{ src, copy }}));
    const out = j.undo(trash.backend()).?;
    try std.testing.expectEqual(@as(usize, 1), out.done);
    try std.testing.expect(exists(src) and !exists(copy));
    try std.testing.expect(!j.canRedo()); // a copy is not made again

    // A new folder: undone to the Trash, redone by making it again.
    const folder = try joined(dir, "New Folder");
    defer a.free(folder);
    _ = linux.mkdirat(linux.AT.FDCWD, try std.fmt.bufPrintSentinel(&mk, "{s}", .{folder}, 0), 0o755);
    j.record(try mkEntry(.create_folder, &.{.{ "", folder }}));
    try std.testing.expectEqual(@as(usize, 1), j.undo(trash.backend()).?.done);
    try std.testing.expect(!exists(folder));
    try std.testing.expectEqual(@as(usize, 1), j.redo(trash.backend()).?.done);
    try std.testing.expect(exists(folder));
}

test "an item put in the Trash comes back, unless its place is taken" {
    const a = std.testing.allocator;
    const dir = try scratch("dkde-undo");
    defer a.free(dir);
    defer wipe(dir);
    const trash_dir = try joined(dir, "trash");
    defer a.free(trash_dir);
    var mk: [std.fs.max_path_bytes]u8 = undefined;
    _ = linux.mkdirat(linux.AT.FDCWD, try std.fmt.bufPrintSentinel(&mk, "{s}", .{trash_dir}, 0), 0o755);
    var trash: FakeTrash = .{ .dir = trash_dir };
    defer trash.deinit();
    const doc = try joined(dir, "doc");
    defer a.free(doc);
    try makeFile(doc);
    try std.testing.expect(trash.backend().trash(trash.backend().ctx, doc));
    var j = Journal.init(a);
    defer j.deinit();
    j.record(try mkEntry(.trash, &.{.{ doc, "" }}));
    try makeFile(doc); // somebody made a new "doc"
    const refused = j.undo(trash.backend()).?;
    try std.testing.expectEqual(@as(usize, 1), refused.failed);
    try std.testing.expectEqual(@as(usize, 0), refused.done);
}

test "unsafe entries are not kept" {
    const a = std.testing.allocator;
    var j = Journal.init(a);
    defer j.deinit();
    j.record(try mkEntry(.rename, &.{.{ "relative/path", "/abs/x" }}));
    j.record(try mkEntry(.rename, &.{.{ "/abs/ok", "/abs/with\x00nul" }}));
    j.record(try mkEntry(.rename, &.{}));
    try std.testing.expect(!j.canUndo());
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Undo", j.undoLabel(&buf));
    j.record(try mkEntry(.move, &.{ .{ "/a/x", "/b/x" }, .{ "/a/y", "/b/y" } }));
    try std.testing.expectEqualStrings("Undo Move (2 items)", j.undoLabel(&buf));
}

/// A model-based fuzz: random renames and moves between two folders are recorded, undone and redone in
/// random order; whatever happens, no file is ever lost and the files present are always the same ones.
fn fuzzJournal(_: void, smith: *std.testing.Smith) anyerror!void {
    const a = std.testing.allocator;
    const dir = try scratch("dkde-undo-fuzz");
    defer a.free(dir);
    defer wipe(dir);
    var mk: [std.fs.max_path_bytes]u8 = undefined;
    const sub = try joined(dir, "sub");
    defer a.free(sub);
    _ = linux.mkdirat(linux.AT.FDCWD, try std.fmt.bufPrintSentinel(&mk, "{s}", .{sub}, 0), 0o755);
    const names = [_][]const u8{ "a", "b", "c" };
    for (names) |n| {
        const p = try joined(dir, n);
        defer a.free(p);
        try makeFile(p);
    }
    var trash: FakeTrash = .{ .dir = dir };
    defer trash.deinit();
    var j = Journal.init(a);
    defer j.deinit();

    var buf: [24]u8 = undefined;
    const len = smith.slice(&buf);
    for (buf[0..len]) |step| {
        switch (step % 4) {
            0, 1 => {
                // Move or rename one of the three between the two folders (or to a fresh name), when it can be.
                const n = names[step / 4 % 3];
                const from_dir = if (step & 0x40 != 0) sub else dir;
                const to_dir = if (step & 0x80 != 0) sub else dir;
                const to_name = if (step & 0x20 != 0) "z" else n;
                const from = try joined(from_dir, n);
                defer a.free(from);
                const to = try joined(to_dir, to_name);
                defer a.free(to);
                var out: Journal.Outcome = .{};
                if (exists(from) and renameNoReplace(from, to, &out)) {
                    j.record(try mkEntry(if (std.mem.eql(u8, from_dir, to_dir)) .rename else .move, &.{.{ from, to }}));
                }
            },
            2 => _ = j.undo(trash.backend()),
            else => _ = j.redo(trash.backend()),
        }
        // Nothing is ever lost: three files, somewhere, under some name.
        var count: usize = 0;
        for ([_][]const u8{ "a", "b", "c", "z" }) |n| {
            for ([_][]const u8{ dir, sub }) |d| {
                const p = try joined(d, n);
                defer a.free(p);
                if (exists(p)) count += 1;
            }
        }
        try std.testing.expectEqual(@as(usize, 3), count);
    }
}

test "fuzz: random renames, undos and redos lose nothing" {
    try std.testing.fuzz({}, fuzzJournal, .{ .corpus = &.{ "", "\x00\x02\x03\x02\x03", "\x41\x82\x02\x02\x03\x03", "\x00\x01\x20\x21\x02\x02\x02\x03\x03" } });
}
