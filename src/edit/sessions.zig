// SPDX-License-Identifier: GPL-2.0-or-later
//! Who owns which session. Several editors can run at once, so each keeps its
//! own `edit-sessions/<id>.session` (the format is in memory.zig) and holds a
//! lock on `<id>.lock` for as long as it runs. The kernel drops the lock when
//! the process ends, however it ends. A starting editor takes over only the
//! sessions nobody holds, so it never shows, rewrites or discards the unsaved
//! text of one that is still running.

const std = @import("std");
const Io = std.Io;

/// A session whose editor has ended, now held by this one.
pub const Orphan = struct {
    id: []u8,
    text: []u8,
    written: i96,
    lock: Io.File,
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    id: []u8,
    lock: Io.File,
    /// Oldest first.
    orphans: std.ArrayList(Orphan) = .empty,

    /// Starts the session `id` in `state_dir`/edit-sessions and claims the
    /// ones left behind. `id` must be unique among running editors.
    pub fn open(gpa: std.mem.Allocator, io: Io, state_dir: []const u8, id: []const u8) !Store {
        var state = try Io.Dir.cwd().createDirPathOpen(io, state_dir, .{});
        defer state.close(io);
        var dir = try state.createDirPathOpen(io, "edit-sessions", .{ .open_options = .{ .iterate = true } });
        errdefer dir.close(io);

        // One editor at a time creates or claims, so a lock that is being
        // made is never mistaken for one left behind.
        // Waiting for ever for one that is stopped or slow would stop every editor from starting: after a
        // few seconds this one starts without its tabs coming back.
        const gate = blk: {
            var tries: u32 = 0;
            while (true) : (tries += 1) {
                break :blk dir.createFile(io, ".gate", .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| {
                    if (err != error.WouldBlock or tries >= 40) return err;
                    const ts: std.c.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
                    _ = std.c.nanosleep(&ts, null);
                    continue;
                };
            }
        };
        defer gate.close(io);

        const own_id = try gpa.dupe(u8, id);
        errdefer gpa.free(own_id);
        var name: Name = undefined;
        const lock = try dir.createFile(io, try name.of(id, "lock"), .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
        errdefer lock.close(io);

        // The one file every editor shared before.
        if (state.access(io, "edit-session", .{})) |_| {
            var legacy: Name = undefined;
            var buf: [80]u8 = undefined;
            const legacy_id = try std.fmt.bufPrint(&buf, "old-{s}", .{id});
            state.rename("edit-session", dir, try legacy.of(legacy_id, "session"), io) catch {};
        } else |_| {}

        var self: Store = .{ .gpa = gpa, .io = io, .dir = dir, .id = own_id, .lock = lock };
        errdefer self.freeOrphans();
        try self.claim();
        return self;
    }

    const Name = struct {
        buf: [128]u8 = undefined,

        fn of(self: *Name, id: []const u8, ext: []const u8) ![]const u8 {
            return std.fmt.bufPrint(&self.buf, "{s}.{s}", .{ id, ext });
        }
    };

    fn claim(self: *Store) !void {
        const gpa = self.gpa;
        var ids: std.ArrayList([]u8) = .empty;
        defer {
            for (ids.items) |i| gpa.free(i);
            ids.deinit(gpa);
        }
        // Listed first: files are created and removed below.
        var it = self.dir.iterate();
        while (try it.next(self.io)) |entry| {
            const dot = std.mem.lastIndexOfScalar(u8, entry.name, '.') orelse continue;
            const id = entry.name[0..dot];
            const ext = entry.name[dot + 1 ..];
            if (id.len == 0 or id.len > 100 or std.mem.eql(u8, id, self.id)) continue;
            if (!std.mem.eql(u8, ext, "session") and !std.mem.eql(u8, ext, "lock")) continue;
            for (ids.items) |known| {
                if (std.mem.eql(u8, known, id)) break;
            } else {
                const copy = try gpa.dupe(u8, id);
                ids.append(gpa, copy) catch |err| {
                    gpa.free(copy);
                    return err;
                };
            }
        }
        for (ids.items) |id| {
            var name: Name = undefined;
            const lock = self.dir.createFile(self.io, try name.of(id, "lock"), .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch continue; // its editor is running
            var kept = false;
            defer if (!kept) lock.close(self.io);
            const session = try name.of(id, "session");
            const stat = self.dir.statFile(self.io, session, .{}) catch |err| {
                // A lock with no session: nothing was ever kept.
                if (err == error.FileNotFound) self.deleteLock(id);
                continue;
            };
            // One that cannot be read stays where it is.
            const text = self.dir.readFileAlloc(self.io, session, gpa, .limited(16 << 20)) catch |err| {
                std.log.warn("the session {s} could not be read ({s}); it is left where it is", .{ session, @errorName(err) });
                continue;
            };
            errdefer gpa.free(text);
            const copy = try gpa.dupe(u8, id);
            errdefer gpa.free(copy);
            try self.orphans.append(gpa, .{ .id = copy, .text = text, .written = stat.mtime.nanoseconds, .lock = lock });
            kept = true;
        }
        std.mem.sort(Orphan, self.orphans.items, {}, older);
    }

    fn older(_: void, a: Orphan, b: Orphan) bool {
        return a.written < b.written;
    }

    fn deleteLock(self: *Store, id: []const u8) void {
        var name: Name = undefined;
        self.dir.deleteFile(self.io, name.of(id, "lock") catch return) catch {};
    }

    /// Replaces this editor's session, private like the drafts it lists. By a
    /// rename with no flush first, as in common.fsio.tryWrite: a flush can hold
    /// the editor for many seconds on a busy disk, and this runs as one types.
    pub fn write(self: *Store, text: []const u8) !void {
        var name: Name = undefined;
        var file = try self.dir.createFileAtomic(self.io, try name.of(self.id, "session"), .{ .replace = true, .permissions = .fromMode(0o600) });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, text);
        try file.replace(self.io);
    }

    /// Removes the claimed sessions. Only once everything wanted from them is
    /// in this editor's own, written one.
    pub fn discardOrphans(self: *Store) void {
        for (self.orphans.items) |o| {
            var name: Name = undefined;
            self.dir.deleteFile(self.io, name.of(o.id, "session") catch continue) catch continue;
            self.deleteLock(o.id);
        }
        self.freeOrphans();
    }

    fn freeOrphans(self: *Store) void {
        for (self.orphans.items) |o| {
            o.lock.close(self.io);
            self.gpa.free(o.id);
            self.gpa.free(o.text);
        }
        self.orphans.deinit(self.gpa);
        self.orphans = .empty;
    }

    /// Lets go of the lock; the session stays for the next editor.
    pub fn close(self: *Store) void {
        self.freeOrphans();
        self.deleteLock(self.id);
        self.lock.close(self.io);
        self.dir.close(self.io);
        self.gpa.free(self.id);
    }
};

const testing = std.testing;

fn testDir(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
}

test "a running editor's session is left alone; an ended one is taken over once" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const state = try testDir(&tmp, &buf);

    var a = try Store.open(gpa, io, state, "a");
    try a.write("D\t0\t0\td-1\t\n");

    // A second editor, while the first runs.
    var b = try Store.open(gpa, io, state, "b");
    try testing.expectEqual(@as(usize, 0), b.orphans.items.len);
    try b.write("A\t0\n");
    b.discardOrphans();
    try tmp.dir.access(io, "edit-sessions/a.session", .{});

    a.close();
    var c = try Store.open(gpa, io, state, "c");
    defer c.close();
    try testing.expectEqual(@as(usize, 1), c.orphans.items.len);
    try testing.expectEqualStrings("D\t0\t0\td-1\t\n", c.orphans.items[0].text);

    // While c holds it, nobody else takes it.
    var d = try Store.open(gpa, io, state, "d");
    try testing.expectEqual(@as(usize, 0), d.orphans.items.len);
    d.close();

    // It stays until c has saved what it took and says so.
    try tmp.dir.access(io, "edit-sessions/a.session", .{});
    try c.write(c.orphans.items[0].text);
    c.discardOrphans();
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "edit-sessions/a.session", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "edit-sessions/a.lock", .{}));
    try tmp.dir.access(io, "edit-sessions/c.session", .{});
    b.close();
}

test "a claim that is not completed is offered again, and the old shared file is taken over" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const state = try testDir(&tmp, &buf);
    try tmp.dir.writeFile(io, .{ .sub_path = "edit-session", .data = "D\t0\t0\told-draft\t\n" });

    var a = try Store.open(gpa, io, state, "a");
    try testing.expectEqual(@as(usize, 1), a.orphans.items.len);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "edit-session", .{}));
    a.close(); // ended before discarding

    var b = try Store.open(gpa, io, state, "b");
    defer b.close();
    try testing.expectEqual(@as(usize, 1), b.orphans.items.len);
    try testing.expectEqualStrings("D\t0\t0\told-draft\t\n", b.orphans.items[0].text);
}
