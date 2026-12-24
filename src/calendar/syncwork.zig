// SPDX-License-Identifier: GPL-2.0-or-later
//! Importing a calendar file, and syncing with one, away from the window
//! (`common.background`): both rewrite calendar.toml and take seconds with many
//! events. The job reads and writes through a `Config` of its own; writes are
//! read-change-write under the file's lock, and the window reads the file again
//! afterwards.

const std = @import("std");
const glib = @import("glib2");
const common = @import("common");
const events = common.events;

pub const Kind = enum { import, sync, caldav };

/// What an import brought in.
pub const Imported = struct { events: usize = 0, todos: usize = 0, truncated: bool = false };

pub const Work = struct {
    job: common.background.Job,
    kind: Kind,
    path: [:0]u8,
    /// Say how it went even when it went well (the user asked).
    show: bool,
    utc_to_local: common.ics.UtcToLocal,
    owner: *anyopaque,
    quick: bool = true,
    imported: anyerror!Imported = .{},
    synced: anyerror!common.calsync.Result = error.NotRun,
    /// What the CalDAV accounts said, one line.
    note: [400]u8 = undefined,
    note_len: usize = 0,
    /// Accounts that synced, and how many things moved.
    dav_ok: usize = 0,
    dav_failed: usize = 0,

    const gpa = std.heap.c_allocator;

    pub fn create(owner: *anyopaque, finish: *const fn (*common.background.Job) void, kind: Kind, path: []const u8, show: bool, utc_to_local: common.ics.UtcToLocal) !*Work {
        const copy = try gpa.dupeSentinel(u8, path, 0);
        errdefer gpa.free(copy);
        const self = try gpa.create(Work);
        self.* = .{ .job = .{ .work = work, .finish = finish }, .kind = kind, .path = copy, .show = show, .utc_to_local = utc_to_local, .owner = owner };
        return self;
    }

    pub fn destroy(self: *Work) void {
        gpa.free(self.path);
        gpa.destroy(self);
    }

    fn work(job: *common.background.Job) void {
        const self: *Work = @fieldParentPtr("job", job);
        var cfg = common.Config.load(gpa, "calendar.toml") catch |err| {
            self.imported = err;
            self.synced = err;
            return;
        };
        defer cfg.deinit();
        switch (self.kind) {
            .import => self.imported = importFile(gpa, &cfg, self.path, self.utc_to_local),
            .sync => self.synced = sync(&cfg, self.path, self.utc_to_local),
            .caldav => self.syncCaldav(&cfg),
        }
    }

    fn addNote(self: *Work, comptime fmt: []const u8, args: anytype) void {
        const room = self.note.len - self.note_len;
        const text = std.fmt.bufPrint(self.note[self.note_len..], fmt, args) catch return;
        self.note_len += @min(text.len, room);
    }

    pub fn noteText(self: *const Work) []const u8 {
        return self.note[0..self.note_len];
    }

    /// Syncs every enabled CalDAV account into calendar.toml.
    fn syncCaldav(self: *Work, cfg: *common.Config) void {
        var shared = common.Config.load(gpa, "dkde.toml") catch {
            self.addNote("dkde.toml could not be read.", .{});
            self.dav_failed += 1;
            return;
        };
        defer shared.deinit();
        var accounts = common.caldav.loadAccounts(gpa, &shared) catch {
            self.dav_failed += 1;
            return;
        };
        defer accounts.deinit();
        for (accounts.items) |acct| {
            if (!acct.enabled) continue;
            if (common.caldav.syncAccount(gpa, cfg, acct, self.utc_to_local)) |r| {
                self.dav_ok += 1;
                if (r.failed > 0) self.addNote("{s}: the server refused {d} item(s). ", .{ acct.name, r.failed });
                self.addNote("{s}: {d} sent, {d} received{s}{s}. ", .{ acct.name, r.pushed, r.pulled, if (r.conflicts > 0) ", the server's version kept in some conflicts" else "", if (r.restored > 0) ", much was missing here so it was fetched again instead of deleted on the server" else "" });
            } else |err| {
                self.dav_failed += 1;
                std.log.warn("caldav sync of {s} stopped: {s}", .{ acct.id, @errorName(err) });
                self.addNote("{s}: {s} ", .{ acct.name, common.caldav.describe(err) });
            }
        }
    }

    fn sync(cfg: *common.Config, path: []const u8, utc_to_local: common.ics.UtcToLocal) !common.calsync.Result {
        const now = glib.DateTime.newNowUtc() orelse return error.NoClock;
        defer now.unref();
        const stamp = now.format("%Y%m%dT%H%M%SZ") orelse return error.NoClock;
        defer glib.free(stamp);
        return common.calsync.run(gpa, cfg, path, utc_to_local, std.mem.span(stamp));
    }
};

/// Merges the events of an iCalendar file in. An event with a UID already here
/// replaces that event; the rest are added. Returns how many were read.
pub fn importFile(allocator: std.mem.Allocator, cfg: *common.Config, path: [:0]const u8, utc_to_local: common.ics.UtcToLocal) !Imported {
    return readCalendarFile(allocator, cfg, path, utc_to_local);
}

/// How many events and to-dos importing the file would bring in. Nothing is written.
pub fn countFile(allocator: std.mem.Allocator, path: [:0]const u8, utc_to_local: common.ics.UtcToLocal) !Imported {
    return readCalendarFile(allocator, null, path, utc_to_local);
}

fn readCalendarFile(allocator: std.mem.Allocator, cfg_opt: ?*common.Config, path: [:0]const u8, utc_to_local: common.ics.UtcToLocal) !Imported {
    // The Windows importer stops at 8 MB too.
    if (!common.fsio.isPlainFileUnder(path, 8 << 20)) return error.ReadFailed;
    var contents: [*]u8 = undefined;
    var len: usize = 0;
    var err: ?*glib.Error = null;
    if (glib.fileGetContents(path, &contents, &len, &err) == 0) {
        if (err) |e| e.free();
        return error.ReadFailed;
    }
    defer glib.free(contents);
    var parsed = try common.ics.parse(allocator, contents[0..len], utc_to_local);
    defer parsed.deinit();
    const a = parsed.arena.allocator();
    for (parsed.events) |*ev| {
        if (ev.uid.len > 0) continue;
        var gen: [96]u8 = undefined;
        var db: [16]u8 = undefined;
        ev.uid = try a.dupe(u8, std.fmt.bufPrint(&gen, "{s}-{s}-{d}", .{ ev.title, events.formatDate(&db, ev.date), ev.start }) catch "x");
    }
    try common.ics.assignIds(a, parsed.events);
    if (cfg_opt) |cfg| try events.saveMany(allocator, cfg, parsed.events);
    // The to-dos of the same file. A due time in UTC goes to the computer's clock like an event's.
    var found = try common.todos.parse(allocator, contents[0..len], utc_to_local);
    defer found.deinit();
    if (cfg_opt) |cfg| if (found.todos.len > 0) try common.todos.saveMany(allocator, cfg, found.todos);
    return .{ .events = parsed.events.len, .todos = found.todos.len, .truncated = parsed.truncated };
}
