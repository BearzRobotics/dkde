// SPDX-License-Identifier: GPL-2.0-or-later
//! Replace in Files: works out the change to every file Find in Files found, shows it as a diff, and writes the
//! files once it is agreed. A file is written only if it is still as it was when the change was worked out, and
//! one open and unsaved in the editor is left alone.

const std = @import("std");
const glib = @import("glib2");
const common = @import("common");
const search = @import("search.zig");
const diff = @import("diff.zig");

const fsio = common.fsio;

pub const max_file = 16 * 1024 * 1024;
/// All the files of one plan together: the plan keeps both the old and the new text of each, and it is built on
/// the GTK thread, so it is bounded as a whole (not 2000 x 16 MB). Files past the budget are counted as skipped.
pub const max_total = 128 * 1024 * 1024;

pub const FileChange = struct {
    path: []u8,
    old: []u8,
    new: []u8,
    count: usize,
    stamp: ?fsio.Stamp,

    pub fn deinit(self: FileChange, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
        gpa.free(self.old);
        gpa.free(self.new);
    }
};

pub const Plan = struct {
    changes: []FileChange,
    /// Files that could not be read, were too big, or are not UTF-8.
    skipped: usize,

    pub fn deinit(self: Plan, gpa: std.mem.Allocator) void {
        for (self.changes) |c| c.deinit(gpa);
        gpa.free(self.changes);
    }

    pub fn total(self: Plan) usize {
        var n: usize = 0;
        for (self.changes) |c| n += c.count;
        return n;
    }
};

/// The change to each of `paths` (unique). Files with nothing to change are left out.
pub fn plan(gpa: std.mem.Allocator, paths: []const []const u8, re: *glib.Regex, replacement: []const u8, opts: search.Options) !Plan {
    var out: std.ArrayList(FileChange) = .empty;
    errdefer {
        for (out.items) |c| c.deinit(gpa);
        out.deinit(gpa);
    }
    var skipped: usize = 0;
    var budget: usize = max_total;
    for (paths) |path| {
        // Without a stamp `apply` could not tell that the file changed since it was read, so it is not planned.
        const stamp = fsio.stamp(path) orelse {
            skipped += 1;
            continue;
        };
        if (stamp.size > max_file or stamp.size > budget) {
            skipped += 1;
            continue;
        }
        const text = (fsio.readFile(gpa, path, max_file) catch null) orelse {
            skipped += 1;
            continue;
        };
        errdefer gpa.free(text);
        budget -|= text.len;
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) {
            gpa.free(text);
            skipped += 1;
            continue;
        }
        const r = search.replaceText(gpa, re, text, replacement, opts) catch |e| switch (e) {
            // The pattern gave up on this file: it is left as it is, and counted as skipped.
            error.MatchFailed => {
                gpa.free(text);
                skipped += 1;
                continue;
            },
            else => return e,
        };
        if (r.count == 0 or std.mem.eql(u8, r.text, text)) {
            gpa.free(r.text);
            gpa.free(text);
            continue;
        }
        const owned_path = gpa.dupe(u8, path) catch |e| {
            gpa.free(r.text);
            return e;
        };
        out.append(gpa, .{ .path = owned_path, .old = text, .new = r.text, .count = r.count, .stamp = stamp }) catch |e| {
            gpa.free(owned_path);
            gpa.free(r.text);
            return e;
        };
    }
    return .{ .changes = try out.toOwnedSlice(gpa), .skipped = skipped };
}

/// The changes as one diff to read; `root` is cut off the front of the names. At most `limit` bytes.
pub fn preview(gpa: std.mem.Allocator, p: Plan, root: []const u8, limit: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (p.changes) |c| {
        if (out.items.len >= limit) {
            try out.appendSlice(gpa, "\n… (more files not shown)\n");
            break;
        }
        const name = if (std.mem.startsWith(u8, c.path, root) and c.path.len > root.len) std.mem.trimStart(u8, c.path[root.len..], "/") else c.path;
        var a: [4096]u8 = undefined;
        var b: [4096]u8 = undefined;
        const an = std.fmt.bufPrint(&a, "a/{s}", .{name}) catch name;
        const bn = std.fmt.bufPrint(&b, "b/{s}", .{name}) catch name;
        const d = diff.unified(gpa, an, bn, c.old, c.new) catch |e| switch (e) {
            error.TooLarge => {
                try out.print(gpa, "--- {s}\n(too large to show: {d} replacements)\n\n", .{ name, c.count });
                continue;
            },
            else => return e,
        };
        defer gpa.free(d);
        try out.appendSlice(gpa, d);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

pub const Outcome = struct { written: usize = 0, changed_since: usize = 0, failed: usize = 0, left_open: usize = 0, read_only: usize = 0 };

/// Writes the files. `is_busy` says that a path is open with unsaved changes: that file is left alone and
/// counted in `left_open`. `written_cb` is told each path that was written (to reload an open tab).
pub fn apply(p: Plan, ctx: anytype, comptime busy: fn (@TypeOf(ctx), []const u8) bool, comptime wrote: fn (@TypeOf(ctx), []const u8) void) Outcome {
    var o: Outcome = .{};
    for (p.changes) |c| {
        if (busy(ctx, c.path)) {
            o.left_open += 1;
            continue;
        }
        // Still the file that was read?
        const now = fsio.stamp(c.path);
        if (c.stamp == null or now == null or !c.stamp.?.eql(now.?)) {
            o.changed_since += 1;
            continue;
        }
        var linkbuf: [std.fs.max_path_bytes]u8 = undefined;
        const target = fsio.linkTarget(c.path, &linkbuf);
        // Saving replaces by rename, which a read-only file does not stop: left alone, as Save does.
        const target_z = std.posix.toPosixPath(target) catch {
            o.failed += 1;
            continue;
        };
        if (std.c.access(&target_z, std.c.W_OK) != 0) {
            o.read_only += 1;
            continue;
        }
        fsio.saveDocument(target, c.new) catch {
            o.failed += 1;
            continue;
        };
        o.written += 1;
        wrote(ctx, c.path);
    }
    return o;
}

fn neverBusy(_: void, _: []const u8) bool {
    return false;
}
fn ignore(_: void, _: []const u8) void {}

test "a plan, its preview and writing it" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(fsio.io(), .{ .sub_path = "one.txt", .data = "alpha\nbeta\nalpha beta\n" });
    try tmp.dir.writeFile(fsio.io(), .{ .sub_path = "two.txt", .data = "nothing here\n" });
    try tmp.dir.writeFile(fsio.io(), .{ .sub_path = "bin.dat", .data = "alpha\x00\xff" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(fsio.io(), &dir_buf)];
    var paths: [4][]u8 = undefined;
    const names = [_][]const u8{ "one.txt", "two.txt", "bin.dat", "gone.txt" };
    for (names, 0..) |n, i| paths[i] = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, n });
    defer for (paths) |p| a.free(p);

    var why: [200]u8 = undefined;
    var why_len: usize = 0;
    const opts: search.Options = .{ .case_sensitive = true };
    const re = (try search.compile("alpha", opts, &why, &why_len)).?;
    defer re.unref();
    const p = try plan(a, &.{ paths[0], paths[1], paths[2], paths[3] }, re, "omega", opts);
    defer p.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), p.changes.len);
    try std.testing.expectEqual(@as(usize, 2), p.total());
    try std.testing.expectEqual(@as(usize, 2), p.skipped); // the binary file and the missing one
    const shown = try preview(a, p, dir, 100_000);
    defer a.free(shown);
    try std.testing.expect(std.mem.indexOf(u8, shown, "-alpha\n+omega\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown, "a/one.txt") != null);

    // The file changed after the plan: it is not written.
    try tmp.dir.writeFile(fsio.io(), .{ .sub_path = "one.txt", .data = "alpha changed meanwhile and longer\n" });
    const o1 = apply(p, {}, neverBusy, ignore);
    try std.testing.expectEqual(@as(usize, 1), o1.changed_since);
    try std.testing.expectEqual(@as(usize, 0), o1.written);

    // Planned afresh, it is written.
    const p2 = try plan(a, &.{paths[0]}, re, "omega", opts);
    defer p2.deinit(a);
    const o2 = apply(p2, {}, neverBusy, ignore);
    try std.testing.expectEqual(@as(usize, 1), o2.written);
    const back = (try fsio.readFile(a, paths[0], 1000)).?;
    defer a.free(back);
    try std.testing.expectEqualStrings("omega changed meanwhile and longer\n", back);
    // Nothing left to replace.
    const p3 = try plan(a, &.{paths[0]}, re, "omega", opts);
    defer p3.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), p3.changes.len);
}

test "a file open with unsaved changes is left alone" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(fsio.io(), .{ .sub_path = "f.txt", .data = "x x\n" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(fsio.io(), &dir_buf)];
    const path = try std.fmt.allocPrint(a, "{s}/f.txt", .{dir});
    defer a.free(path);
    var why: [200]u8 = undefined;
    var why_len: usize = 0;
    const re = (try search.compile("x", .{}, &why, &why_len)).?;
    defer re.unref();
    const p = try plan(a, &.{path}, re, "y", .{});
    defer p.deinit(a);
    const Busy = struct {
        fn yes(_: void, _: []const u8) bool {
            return true;
        }
    };
    const o = apply(p, {}, Busy.yes, ignore);
    try std.testing.expectEqual(@as(usize, 1), o.left_open);
    const back = (try fsio.readFile(a, path, 100)).?;
    defer a.free(back);
    try std.testing.expectEqualStrings("x x\n", back);
}

test "a read-only file is left alone" {
    if (std.c.getuid() == 0) return error.SkipZigTest; // root may write anything
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(fsio.io(), .{ .sub_path = "f.txt", .data = "x x\n" });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(fsio.io(), &dir_buf)];
    const path = try std.fmt.allocPrint(a, "{s}/f.txt", .{dir});
    defer a.free(path);
    const path_z = try std.posix.toPosixPath(path);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(&path_z, 0o444));
    var why: [200]u8 = undefined;
    var why_len: usize = 0;
    const re = (try search.compile("x", .{}, &why, &why_len)).?;
    defer re.unref();
    const p = try plan(a, &.{path}, re, "y", .{});
    defer p.deinit(a);
    const o = apply(p, {}, neverBusy, ignore);
    try std.testing.expectEqual(@as(usize, 1), o.read_only);
    try std.testing.expectEqual(@as(usize, 0), o.written);
}
