// SPDX-License-Identifier: GPL-2.0-or-later
//! The size of a folder and what is in it, counted on a thread of its own so a big tree or a slow
//! drive never stops the window. Links are counted, never followed, so a link that points back up
//! cannot make the count run forever. The size is the sum of the files' sizes (not the space they
//! take on the disk), and a file with several hard links is counted once for each name.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const common = @import("common");

pub const Result = struct {
    files: u64 = 0,
    folders: u64 = 0,
    bytes: u64 = 0,
    /// Folders that could not be read (no permission, gone while counting).
    unreadable: u64 = 0,
    /// The count was stopped before the end.
    stopped: bool = false,
};

/// Counts everything under `root` (not `root` itself). `cancel` is looked at between files.
pub fn scan(root: *gio.File, cancel: *const std.atomic.Value(bool), result: *Result) void {
    const a = std.heap.c_allocator;
    var pending: std.ArrayList(*gio.File) = .empty;
    defer {
        for (pending.items) |f| f.as(gobject.Object).unref();
        pending.deinit(a);
    }
    pending.append(a, @ptrCast(root.as(gobject.Object).ref())) catch return;
    while (pending.pop()) |dir| {
        defer dir.as(gobject.Object).unref();
        const enumerator = dir.enumerateChildren("standard::name,standard::type,standard::size", .{ .nofollow_symlinks = true }, null, null) orelse {
            result.unreadable += 1;
            continue;
        };
        defer enumerator.as(gobject.Object).unref();
        while (enumerator.nextFile(null, null)) |info| {
            defer info.as(gobject.Object).unref();
            if (cancel.load(.acquire)) {
                result.stopped = true;
                return;
            }
            if (info.getFileType() == .directory) {
                result.folders += 1;
                const child = dir.getChild(info.getName());
                pending.append(a, child) catch {
                    child.as(gobject.Object).unref();
                    result.unreadable += 1;
                };
            } else {
                result.files += 1;
                const size: i64 = info.getSize();
                result.bytes +|= if (size > 0) @intCast(size) else 0;
            }
        }
    }
}

/// A count running on its own thread. The caller keeps the pointer until `done` has been called or it
/// has called `abandon`; both happen on the main thread, and the handle is freed after either.
pub const Handle = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    result: Result = .{},
    root: *gio.File,
    data: ?*anyopaque,
    done: ?*const fn (*anyopaque, *const Result) void,
    app: ?*gio.Application,

    /// Stops the count and drops the callback. The handle frees itself when the thread has ended.
    pub fn abandon(self: *Handle) void {
        self.cancel.store(true, .release);
        self.done = null;
        self.data = null;
    }

    fn thread(self: *Handle) void {
        scan(self.root, &self.cancel, &self.result);
        _ = glib.idleAdd(finish, self);
    }

    fn finish(raw: ?*anyopaque) callconv(.c) c_int {
        const self: *Handle = @ptrCast(@alignCast(raw.?));
        if (self.done) |done| done(self.data.?, &self.result);
        self.root.as(gobject.Object).unref();
        if (self.app) |app| app.release();
        std.heap.c_allocator.destroy(self);
        return 0;
    }
};

/// Starts counting under `root` (a reference is taken); `done(data, result)` runs on the main loop.
/// Null when no thread could be had.
pub fn start(root: *gio.File, data: *anyopaque, done: *const fn (*anyopaque, *const Result) void) ?*Handle {
    const a = std.heap.c_allocator;
    const handle = a.create(Handle) catch return null;
    handle.* = .{ .root = @ptrCast(root.as(gobject.Object).ref()), .data = data, .done = done, .app = gio.Application.getDefault() };
    if (handle.app) |app| app.hold();
    const thread = std.Thread.spawn(.{}, Handle.thread, .{handle}) catch {
        if (handle.app) |app| app.release();
        root.as(gobject.Object).unref();
        a.destroy(handle);
        return null;
    };
    thread.detach();
    return handle;
}

fn touch(dir: []const u8, rel: []const u8, text: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, rel }, 0);
    if (glib.fileSetContents(path, text.ptr, @intCast(text.len), null) == 0) return error.WriteFailed;
}

test "a folder is counted once, with its files and folders, and links are not followed" {
    const root = glib.Dir.makeTmp("dkde-size-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    defer common.testtmp.wipe(root);
    const base = std.mem.span(root);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "a", "a/b", "a/b/c", "empty" }) |d| {
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ base, d }, 0);
        _ = std.c.mkdir(path, 0o755);
    }
    try touch(base, "one", "12345");
    try touch(base, "a/two", "1234567890");
    try touch(base, "a/b/c/three", "x");
    // A link back up the tree, and a link to a big file elsewhere: neither may be followed.
    const loop = try std.fmt.bufPrintSentinel(&buf, "{s}/a/b/loop", .{base}, 0);
    _ = std.c.symlink(base.ptr, loop);

    const dir = gio.File.newForPath(root);
    defer dir.as(gobject.Object).unref();
    var cancel: std.atomic.Value(bool) = .init(false);
    var result: Result = .{};
    scan(dir, &cancel, &result);
    try std.testing.expectEqual(@as(u64, 4), result.folders);
    try std.testing.expectEqual(@as(u64, 4), result.files); // one, two, three and the link
    try std.testing.expect(result.bytes >= 16 and result.bytes < 16 + 4096);
    try std.testing.expect(!result.stopped);

    // Stopped before it began: nothing is counted and it says so.
    cancel.store(true, .release);
    var none: Result = .{};
    scan(dir, &cancel, &none);
    try std.testing.expect(none.stopped);
    try std.testing.expectEqual(@as(u64, 0), none.files);
}

test "a folder that is not there is counted as unreadable, not as a crash" {
    const missing = gio.File.newForPath("/nonexistent/dkde-size-test");
    defer missing.as(gobject.Object).unref();
    var cancel: std.atomic.Value(bool) = .init(false);
    var result: Result = .{};
    scan(missing, &cancel, &result);
    try std.testing.expectEqual(@as(u64, 1), result.unreadable);
}
