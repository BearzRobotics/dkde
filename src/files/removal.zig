// SPDX-License-Identifier: GPL-2.0-or-later
//! Deleting, trashing, restoring and emptying the Trash, away from the main
//! loop: a large folder or a slow drive takes as long as it takes, and the
//! window goes on answering. `work` does the job and touches only what is in
//! the `Removal`; `start` runs it on a thread and hands it back on the main
//! loop.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");

const ops = @import("ops.zig");
const trash = @import("trash.zig");

pub const Kind = enum { delete, trash, restore, empty };

pub const Removal = struct {
    kind: Kind,
    /// What to act on (delete, trash, restore); one reference each is held.
    files: std.ArrayList(*gio.File) = .empty,
    /// The Trash folders: to restore from, or to empty.
    places: std.ArrayList(trash.Place) = .empty,

    // What happened.
    /// For each of `files`, whether it is no longer where it was.
    gone: []bool = &.{},
    failures: ops.Failures = .{},
    /// Restore: something chosen was not directly in a Trash.
    not_in_trash: bool = false,

    pub fn deinit(self: *Removal, a: std.mem.Allocator) void {
        for (self.files.items) |f| f.as(gobject.Object).unref();
        self.files.deinit(a);
        trash.freePlaces(a, &self.places);
        a.free(self.gone);
    }
};

pub fn work(a: std.mem.Allocator, r: *Removal) void {
    r.gone = a.alloc(bool, r.files.items.len) catch return r.failures.note("?", "out of memory");
    @memset(r.gone, false);
    if (r.kind == .empty) {
        for (r.places.items) |place| trash.empty(a, place.dir, &r.failures) catch r.failures.note(place.dir, "out of memory");
        return;
    }
    for (r.files.items, r.gone) |f, *gone| switch (r.kind) {
        .delete => {
            ops.deleteTreeNoting(f, &r.failures);
            gone.* = f.queryFileType(.{ .nofollow_symlinks = true }, null) == .unknown;
        },
        .trash => {
            var err: ?*glib.Error = null;
            if (f.trash(null, &err) != 0) {
                gone.* = true;
            } else noteError(&r.failures, f, err);
        },
        .restore => {
            const place = placeHolding(r.places.items, f) orelse {
                r.not_in_trash = true;
                continue;
            };
            var err: ?*glib.Error = null;
            if (trash.restore(a, place, f, &err)) |_| {
                gone.* = true;
            } else |e| switch (e) {
                error.NotInTrash => r.not_in_trash = true,
                error.MoveFailed => noteError(&r.failures, f, err),
                error.NoRecord => note(&r.failures, f, "the Trash has no usable note of where it came from"),
                error.OutOfMemory => note(&r.failures, f, "out of memory"),
            }
        },
        .empty => unreachable,
    };
}

fn placeHolding(places: []const trash.Place, file: *gio.File) ?trash.Place {
    const path = file.getPath() orelse return null;
    defer glib.free(path);
    return trash.placeOf(places, std.mem.span(path));
}

fn note(failures: *ops.Failures, file: *gio.File, why: []const u8) void {
    const name = file.getBasename();
    defer if (name) |n| glib.free(n);
    failures.note(if (name) |n| std.mem.span(n) else "?", why);
}

fn noteError(failures: *ops.Failures, file: *gio.File, err: ?*glib.Error) void {
    defer if (err) |e| e.free();
    note(failures, file, std.mem.span(if (err) |e| e.f_message orelse "unknown error" else "unknown error"));
}

/// Runs `work` on a thread, then `done(data, removal)` on the main loop. The
/// application is kept alive until then. False, with nothing started, when
/// there is no thread to be had.
pub fn start(a: std.mem.Allocator, removal: Removal, data: *anyopaque, done: *const fn (*anyopaque, *Removal) void) bool {
    const Job = struct {
        a: std.mem.Allocator,
        removal: Removal,
        data: *anyopaque,
        done: *const fn (*anyopaque, *Removal) void,
        app: ?*gio.Application,

        fn thread(job: *@This()) void {
            work(job.a, &job.removal);
            _ = glib.idleAdd(finish, job);
        }

        fn finish(raw: ?*anyopaque) callconv(.c) c_int {
            const job: *@This() = @ptrCast(@alignCast(raw.?));
            job.done(job.data, &job.removal);
            job.removal.deinit(job.a);
            if (job.app) |app| app.release();
            job.a.destroy(job);
            return 0;
        }
    };
    const job = a.create(Job) catch return false;
    job.* = .{ .a = a, .removal = removal, .data = data, .done = done, .app = gio.Application.getDefault() };
    if (job.app) |app| app.hold();
    const thread = std.Thread.spawn(.{}, Job.thread, .{job}) catch {
        if (job.app) |app| app.release();
        a.destroy(job);
        return false;
    };
    thread.detach();
    return true;
}

test "a removal runs on its own thread and comes back to the main loop" {
    // The allocator the thread shares with the loop must allow for that.
    const a = std.heap.c_allocator;
    const root = glib.Dir.makeTmp("dkde-removal-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    var buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/folder", .{std.mem.span(root)}, 0);
    try std.testing.expect(glib.mkdirWithParents(path, 0o755) == 0);
    var removal: Removal = .{ .kind = .delete };
    try removal.files.append(a, gio.File.newForPath(path));
    try removal.files.append(a, gio.File.newForPath("/proc/version"));
    const Seen = struct {
        loop: *glib.MainLoop,
        gone: [2]bool = .{ false, true },
        failed: u64 = 0,

        fn done(raw: *anyopaque, r: *Removal) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            @memcpy(&self.gone, r.gone);
            self.failed = r.failures.count;
            self.loop.quit();
        }
    };
    var seen: Seen = .{ .loop = glib.MainLoop.new(null, 0) };
    defer seen.loop.unref();
    try std.testing.expect(start(a, removal, &seen, Seen.done));
    seen.loop.run();
    try std.testing.expect(seen.gone[0] and !seen.gone[1]);
    try std.testing.expectEqual(@as(u64, 1), seen.failed);
    _ = glib.remove(root);
}
