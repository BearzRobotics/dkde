// SPDX-License-Identifier: GPL-2.0-or-later
//! Keeping the calendar and one iCalendar file the same, when either may have
//! changed: the file is shared with a phone or another computer.
//!
//! A merge needs to know what both held after the last sync, or a removal on
//! one side cannot be told from an addition on the other. That is kept next to
//! calendar.toml as an id and two fingerprints per event. For each event:
//!
//!   changed on one side only   that side wins
//!   changed on both            the file wins
//!   new on either side         kept
//!   removed on one side, unchanged on the other    removed on both
//!
//! Nothing is written unless both sides were read completely. Events removed
//! here because the file no longer has them are first saved to a file of their
//! own, and a file dkde did not write is copied aside before it is replaced.

const std = @import("std");
const events = @import("events.zig");
const ics = @import("ics.zig");
const fsio = @import("fsio.zig");
const Config = @import("config.zig").Config;

const Event = events.Event;

const max_file_bytes = 16 << 20;
const own_mark = "PRODID:-//dkde//";

/// What both sides held for one event after the last sync.
pub const Seen = struct { id: []const u8, file: u64, local: u64 };

pub const Merge = struct {
    /// Events of the file to store here.
    save: []const Event,
    /// Events here that were removed on the other side.
    remove: []const Event,
};

/// A fingerprint of everything about an event that the file carries.
pub fn fingerprint(ev: *const Event) u64 {
    var h = std.hash.Wyhash.init(0);
    for ([_][]const u8{ ev.title, ev.location, ev.notes, ev.rrule, ev.except, ev.recurrence, ev.remind_more, ev.calendar, ev.categories }) |text| {
        h.update(std.mem.asBytes(&@as(u64, text.len)));
        h.update(text);
    }
    const numbers = [_]i64{
        ev.date.days(),
        ev.end_date.days(),
        @intFromBool(ev.all_day),
        if (ev.all_day) 0 else ev.start,
        if (ev.all_day) 0 else ev.end,
        @intFromEnum(ev.repeat),
        @intFromEnum(ev.color),
        ev.remind,
    };
    h.update(std.mem.sliceAsBytes(&numbers));
    return h.final();
}

fn byId(list: []const Event, id: []const u8) ?*const Event {
    for (list) |*ev| if (std.mem.eql(u8, ev.id, id)) return ev;
    return null;
}

fn seenById(base: []const Seen, id: []const u8) ?Seen {
    for (base) |s| if (std.mem.eql(u8, s.id, id)) return s;
    return null;
}

/// `local` is the calendar's own events, `file` what the sync file holds (with ids assigned). The result
/// points into both and is allocated from `a`.
pub fn merge(a: std.mem.Allocator, local: []const Event, file: []const Event, base: []const Seen) !Merge {
    var save: std.ArrayList(Event) = .empty;
    var remove: std.ArrayList(Event) = .empty;
    for (file) |*theirs| {
        const before = seenById(base, theirs.id);
        const file_unchanged = before != null and before.?.file == fingerprint(theirs);
        if (byId(local, theirs.id)) |mine| {
            // Unchanged in the file: whatever happened here stands.
            if (file_unchanged or fingerprint(mine) == fingerprint(theirs)) continue;
            try save.append(a, theirs.*);
        } else if (!file_unchanged) {
            try save.append(a, theirs.*);
        } // else: removed here, and not touched there
    }
    for (local) |*mine| {
        if (byId(file, mine.id) != null) continue;
        const before = seenById(base, mine.id) orelse continue; // new here
        // Removed there. An edit made here since is kept instead.
        if (before.local == fingerprint(mine)) try remove.append(a, mine.*);
    }
    return .{ .save = save.items, .remove = remove.items };
}

/// Whether `text` is a whole iCalendar file, not a damaged or half-copied one.
pub fn isWholeCalendar(text: []const u8) bool {
    var body = text;
    if (std.mem.startsWith(u8, body, "\xEF\xBB\xBF")) body = body[3..];
    body = std.mem.trim(u8, body, " \t\r\n");
    return std.ascii.startsWithIgnoreCase(body, "BEGIN:VCALENDAR") and std.ascii.endsWithIgnoreCase(body, "END:VCALENDAR") and
        std.unicode.utf8ValidateSlice(body);
}

// ---- the record of the last sync ----------------------------------------------------------------

/// "path <sync file>" and then one "<id> <file> <local>" line per event.
fn readBase(a: std.mem.Allocator, text: []const u8, sync_path: []const u8) ![]Seen {
    var out: std.ArrayList(Seen) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    const head = lines.next() orelse return out.items;
    // A record made with another file says nothing about this one.
    if (!std.mem.startsWith(u8, head, "path ") or !std.mem.eql(u8, head[5..], sync_path)) return out.items;
    while (lines.next()) |l| {
        var parts = std.mem.tokenizeScalar(u8, l, ' ');
        const id = parts.next() orelse continue;
        const file = std.fmt.parseInt(u64, parts.next() orelse continue, 16) catch continue;
        const local = std.fmt.parseInt(u64, parts.next() orelse continue, 16) catch continue;
        try out.append(a, .{ .id = id, .file = file, .local = local });
    }
    return out.items;
}

fn writeBase(a: std.mem.Allocator, sync_path: []const u8, file: []const Event, local: []const Event) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "path {s}\n", .{sync_path});
    for (local) |*mine| {
        const theirs = byId(file, mine.id) orelse continue;
        try out.print(a, "{s} {x} {x}\n", .{ mine.id, fingerprint(theirs), fingerprint(mine) });
    }
    return out.items;
}

// ---- a whole sync ---------------------------------------------------------------------------------

pub const Result = struct {
    /// Events read from the file.
    read: usize = 0,
    /// Events removed here because they were removed from the file.
    removed: usize = 0,
};

pub const Error = error{
    /// calendar.toml cannot be read: the calendar would look empty.
    MalformedConfig,
    /// The sync file is there but is not a complete calendar.
    NotACalendar,
    /// The sync file holds more events than are read.
    TooManyEvents,
    ReadFailed,
    BackupFailed,
    WriteFailed,
};

/// What to tell the person when a sync stopped.
pub fn describe(e: anyerror) [:0]const u8 {
    return switch (e) {
        error.MalformedConfig => "Not synced: calendar.toml cannot be read. The sync file was left as it was.",
        error.NotACalendar => "Not synced: the sync file is damaged or not a calendar. It was left as it was.",
        error.TooManyEvents => "Not synced: the sync file holds too many events to read them all. It was left as it was.",
        error.ReadFailed => "Not synced: the sync file could not be read. It was left as it was.",
        error.BackupFailed => "Not synced: no backup could be made. The sync file was left as it was.",
        error.WriteFailed => "The sync file could not be written.",
        else => "Not synced: the events could not be saved. The sync file was left as it was.",
    };
}

fn ownEvents(a: std.mem.Allocator, list: []const Event) ![]Event {
    var out: std.ArrayList(Event) = .empty;
    for (list) |ev| if (ev.source.len == 0) try out.append(a, ev);
    return out.items;
}

/// Syncs `cfg` (calendar.toml) with the iCalendar file at `sync_path`. `stamp` is the current UTC time as
/// "20261031T120000Z". On any error the sync file has not been touched.
pub fn run(gpa: std.mem.Allocator, cfg: *Config, sync_path: []const u8, utc_to_local: ?ics.UtcToLocal, stamp: []const u8) !Result {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    cfg.reload() catch return error.MalformedConfig;
    if (cfg.user_malformed) return error.MalformedConfig;

    const user_path = try cfg.userPath();
    defer cfg.allocator.free(user_path);
    const folder = std.fs.path.dirname(user_path) orelse ".";
    const base_path = try std.fmt.allocPrint(a, "{s}.sync-state", .{user_path});

    const old_text = fsio.readFile(a, sync_path, max_file_bytes) catch return error.ReadFailed;
    const base_text = (fsio.readFile(a, base_path, max_file_bytes) catch return error.ReadFailed) orelse "";
    var base = try readBase(a, base_text, sync_path);

    var theirs: []Event = &.{};
    var parsed: ?ics.Parsed = null;
    defer if (parsed) |*p| p.deinit();
    if (old_text) |text| {
        // An empty file where there were events is more likely half-copied than emptied.
        const blank = std.mem.trim(u8, text, " \t\r\n").len == 0;
        if (blank and base.len > 0) return error.NotACalendar;
        if (!blank) {
            if (!isWholeCalendar(text)) return error.NotACalendar;
            parsed = try ics.parse(gpa, text, utc_to_local);
            // The events past the limit would count as removed, and be lost from both sides.
            if (parsed.?.truncated) return error.TooManyEvents;
            try ics.assignIds(parsed.?.arena.allocator(), parsed.?.events);
            theirs = parsed.?.events;
        }
    } else {
        // No file (yet, or any more): nothing there has been removed.
        base = &.{};
    }

    var removed: usize = 0;
    {
        var list = try events.load(gpa, cfg);
        defer list.deinit();
        const changes = try merge(a, try ownEvents(a, list.items), theirs, base);
        removed = changes.remove.len;
        if (changes.remove.len > 0) {
            const kept = try ics.write(a, changes.remove, stamp);
            const kept_path = try std.fmt.allocPrint(a, "{s}/calendar-removed-by-sync-{s}.ics", .{ folder, stamp });
            fsio.writePrivateFile(kept_path, kept) catch return error.BackupFailed;
        }
        if (changes.save.len > 0) try events.saveMany(gpa, cfg, changes.save);
        if (changes.remove.len > 0) {
            var ids: std.ArrayList([]const u8) = .empty;
            for (changes.remove) |ev| try ids.append(a, ev.id);
            try events.removeMany(gpa, cfg, ids.items);
        }
        // A save can leave a file too large to read back.
        if (cfg.user_malformed) return error.MalformedConfig;
    }

    var list = try events.load(gpa, cfg);
    defer list.deinit();
    const mine = try ownEvents(a, list.items);
    const new_text = try ics.write(a, mine, stamp);

    if (old_text) |text| {
        if (text.len > 0 and std.mem.indexOf(u8, text, own_mark) == null) {
            const backup = try std.fmt.allocPrint(a, "{s}.before-dkde", .{sync_path});
            if (!fsio.exists(backup)) fsio.writePrivateFile(backup, text) catch return error.BackupFailed;
        }
        // The other program's own kinds of item are not written back, so a file that has any is kept each time.
        if (holdsOtherItems(text)) {
            const kept = try std.fmt.allocPrint(a, "{s}/calendar-replaced-by-sync-{s}.ics", .{ folder, stamp });
            fsio.writePrivateFile(kept, text) catch return error.BackupFailed;
        }
    }
    fsio.writeFileAtomic(sync_path, new_text) catch return error.WriteFailed;

    var written = try ics.parse(gpa, new_text, utc_to_local);
    defer written.deinit();
    try ics.assignIds(written.arena.allocator(), written.events);
    // Without the record the next sync only adds and updates, so failing to write it loses nothing.
    fsio.writeFileAtomic(base_path, try writeBase(a, sync_path, written.events, mine)) catch {};

    return .{ .read = theirs.len, .removed = removed };
}

/// True when the file holds something a rewrite from dkde's events leaves out.
fn holdsOtherItems(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        for ([_][]const u8{ "BEGIN:VTODO", "BEGIN:VJOURNAL", "ATTENDEE", "ORGANIZER", "ATTACH" }) |name| {
            if (std.ascii.startsWithIgnoreCase(l, name)) return true;
        }
    }
    return false;
}

test "what a rewrite would drop is noticed" {
    try std.testing.expect(holdsOtherItems("BEGIN:VCALENDAR\r\nBEGIN:VTODO\r\n"));
    try std.testing.expect(holdsOtherItems("ATTENDEE;CN=a:mailto:a@b\n"));
    try std.testing.expect(!holdsOtherItems("BEGIN:VEVENT\r\nSUMMARY:ATTACH\r\n"));
}

// ---- tests ----------------------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    cfg: Config,
    sync: []const u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const folder = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        const cfg: Config = .{
            .allocator = testing.allocator,
            .name = try testing.allocator.dupe(u8, "calendar.toml"),
            .doc = try @import("toml").Document.init(testing.allocator),
            .user_path_override = try std.fmt.allocPrintSentinel(a, "{s}/calendar.toml", .{folder}, 0),
        };
        return .{ .tmp = tmp, .arena = arena, .cfg = cfg, .sync = try std.fmt.allocPrint(a, "{s}/shared.ics", .{folder}) };
    }

    fn deinit(self: *Fixture) void {
        self.cfg.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn add(self: *Fixture, id: []const u8, title: []const u8) !void {
        const day: events.Date = .{ .year = 2026, .month = 11, .day = 3 };
        try events.save(testing.allocator, &self.cfg, .{ .id = id, .title = title, .date = day, .end_date = day });
    }

    fn sync_(self: *Fixture, stamp: []const u8) !Result {
        return run(testing.allocator, &self.cfg, self.sync, null, stamp);
    }

    fn fileText(self: *Fixture) ![]const u8 {
        return (try fsio.readFile(self.arena.allocator(), self.sync, max_file_bytes)).?;
    }

    /// Replaces `old` by `new` in the sync file, as another program would.
    fn editFile(self: *Fixture, old: []const u8, new: []const u8) !void {
        const text = try self.fileText();
        try testing.expect(std.mem.indexOf(u8, text, old) != null);
        try fsio.writeFileAtomic(self.sync, try std.mem.replaceOwned(u8, self.arena.allocator(), text, old, new));
    }

    /// Takes the event with `title` out of the sync file.
    fn removeFromFile(self: *Fixture, title: []const u8) !void {
        const text = try self.fileText();
        const at = std.mem.indexOf(u8, text, title).?;
        const from = std.mem.lastIndexOf(u8, text[0..at], "BEGIN:VEVENT").?;
        const end = "END:VEVENT\r\n";
        const to = std.mem.indexOfPos(u8, text, at, end).? + end.len;
        try fsio.writeFileAtomic(self.sync, try std.mem.concat(self.arena.allocator(), u8, &.{ text[0..from], text[to..] }));
    }

    fn titles(self: *Fixture) ![]const u8 {
        var list = try events.load(testing.allocator, &self.cfg);
        defer list.deinit();
        var out: std.ArrayList([]const u8) = .empty;
        for (list.items) |ev| try out.append(self.arena.allocator(), try self.arena.allocator().dupe(u8, ev.title));
        std.mem.sort([]const u8, out.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        return std.mem.join(self.arena.allocator(), ",", out.items);
    }
};

/// The group and other permission bits of a file.
fn otherBits(path: []const u8) !u32 {
    const st = try std.Io.Dir.cwd().statFile(fsio.io(), path, .{});
    return @as(u32, @intCast(st.permissions.toMode())) & 0o077;
}

test "removals and edits travel both ways" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.add("a1", "Alpha");
    try f.add("b2", "Bravo");
    try f.add("c3", "Charlie");
    _ = try f.sync_("20261101T000000Z");

    // There: Alpha removed, Bravo renamed. Here: Charlie removed, Delta added.
    try f.removeFromFile("Alpha");
    try f.editFile("SUMMARY:Bravo", "SUMMARY:Bravo there");
    try events.remove(testing.allocator, &f.cfg, "c3");
    try f.add("d4", "Delta");
    const r = try f.sync_("20261102T000000Z");
    try testing.expectEqualStrings("Bravo there,Delta", try f.titles());
    const text = try f.fileText();
    try testing.expect(std.mem.indexOf(u8, text, "Alpha") == null);
    try testing.expect(std.mem.indexOf(u8, text, "Charlie") == null);
    try testing.expect(std.mem.indexOf(u8, text, "Delta") != null);
    try testing.expect(r.removed > 0);
    // What a removal there took away here was set aside first.
    const kept_path = try std.fmt.allocPrint(f.arena.allocator(), ".zig-cache/tmp/{s}/calendar-removed-by-sync-20261102T000000Z.ics", .{f.tmp.sub_path});
    const kept = (try fsio.readFile(f.arena.allocator(), kept_path, max_file_bytes)).?;
    try testing.expect(std.mem.indexOf(u8, kept, "Alpha") != null);
    // It holds whole events: no one else may read it.
    try testing.expectEqual(@as(u32, 0), try otherBits(kept_path));

    // Nothing changes when nothing changed.
    _ = try f.sync_("20261103T000000Z");
    try testing.expectEqualStrings("Bravo there,Delta", try f.titles());

    // An edit here is not undone by the unchanged copy in the file.
    try f.add("d4", "Delta here");
    _ = try f.sync_("20261104T000000Z");
    try testing.expectEqualStrings("Bravo there,Delta here", try f.titles());
}

test "an unreadable sync file is left exactly as it was" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.add("a1", "Alpha");
    _ = try f.sync_("20261101T000000Z");
    const whole = try f.fileText();
    const damaged = [_][]const u8{
        whole[0 .. whole.len / 2], // half copied
        "", // emptied while it is being replaced
        "name,date\n", // not a calendar
        "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nSUMMARY:caf\xe9\r\nDTSTART:20261103T100000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n", // Latin-1
    };
    for (damaged) |bad| {
        try fsio.writeFileAtomic(f.sync, bad);
        try testing.expectError(error.NotACalendar, f.sync_("20261102T000000Z"));
        try testing.expectEqualStrings(bad, try f.fileText());
        try testing.expectEqualStrings("Alpha", try f.titles());
    }
}

test "a sync file with more events than are read is left alone" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.add("a1", "Alpha");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "BEGIN:VCALENDAR\r\n");
    for (0..ics.max_events + 1) |_| try text.appendSlice(testing.allocator, "BEGIN:VEVENT\r\nDTSTART:20261103T100000\r\nSUMMARY:x\r\nEND:VEVENT\r\n");
    try text.appendSlice(testing.allocator, "END:VCALENDAR\r\n");
    try fsio.writeFileAtomic(f.sync, text.items);
    try testing.expectError(error.TooManyEvents, f.sync_("20261102T000000Z"));
    const after = try f.fileText();
    try testing.expectEqual(text.items.len, after.len);
}

test "a damaged calendar.toml never empties the sync file" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.add("a1", "Alpha");
    _ = try f.sync_("20261101T000000Z");
    const whole = try f.fileText();
    try fsio.writeFileAtomic(f.cfg.user_path_override.?, "[event.a1\ntitle = \n");
    try testing.expectError(error.MalformedConfig, f.sync_("20261102T000000Z"));
    try testing.expectEqualStrings(whole, try f.fileText());
}

test "another program's file is copied aside before the first write" {
    var f = try Fixture.init();
    defer f.deinit();
    const theirs = "BEGIN:VCALENDAR\r\nPRODID:-//other//EN\r\nBEGIN:VEVENT\r\nUID:z@other\r\nDTSTART:20261103T100000\r\nSUMMARY:Theirs\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    try fsio.writeFileAtomic(f.sync, theirs);
    try f.add("a1", "Alpha");
    _ = try f.sync_("20261101T000000Z");
    try testing.expectEqualStrings("Alpha,Theirs", try f.titles());
    const backup = try std.fmt.allocPrint(f.arena.allocator(), "{s}.before-dkde", .{f.sync});
    try testing.expectEqualStrings(theirs, (try fsio.readFile(f.arena.allocator(), backup, max_file_bytes)).?);
    try testing.expectEqual(@as(u32, 0), try otherBits(backup));
}

test "a file that has gone, or a different file, removes nothing here" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.add("a1", "Alpha");
    _ = try f.sync_("20261101T000000Z");
    try std.Io.Dir.cwd().deleteFile(fsio.io(), f.sync);
    _ = try f.sync_("20261102T000000Z");
    try testing.expectEqualStrings("Alpha", try f.titles());
    f.sync = try std.fmt.allocPrint(f.arena.allocator(), "{s}2", .{f.sync});
    try fsio.writeFileAtomic(f.sync, "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n");
    _ = try f.sync_("20261103T000000Z");
    try testing.expectEqualStrings("Alpha", try f.titles());
}
