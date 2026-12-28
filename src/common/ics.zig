// SPDX-License-Identifier: GPL-2.0-or-later
//! iCalendar (RFC 5545) reading and writing for calendar events, so the
//! calendar can be exchanged with phones and other programs. Only what dkde
//! has is carried: summary, place, notes, start and end (dates or times), a
//! simple repeat (daily, weekly, monthly, yearly), one reminder and a colour.
//!
//! Times are written as "floating" local times (no zone), which phones show
//! as the same wall-clock time. On reading, times in UTC (a trailing Z) and in
//! a named zone (TZID) are turned into local time when you pass a converter; a
//! zone that is not known, and any zone on Windows, is taken as local. A series
//! is worked out in its own zone, so that its days of the week and its time
//! across daylight saving are the zone's.

const std = @import("std");
const builtin = @import("builtin");
const events = @import("events.zig");
const civil = @import("civil.zig");
const rrule = @import("rrule.zig");

const Event = events.Event;
const Date = civil.Date;

pub const uid_suffix = "@dkde";

// ---- writing ---------------------------------------------------------------------------------

fn put(list: *std.ArrayList(u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(a, fmt, args);
    defer a.free(text);
    try list.appendSlice(a, text);
}

/// Appends one content line, folded at 75 bytes with a CRLF and a space.
pub fn line(list: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8) !void {
    var rest = text;
    var first = true;
    while (true) {
        const limit: usize = if (first) 75 else 74; // a continuation starts with a space
        if (rest.len <= limit) {
            if (!first) try list.append(a, ' ');
            try list.appendSlice(a, rest);
            try list.appendSlice(a, "\r\n");
            return;
        }
        var cut: usize = limit;
        while (cut > 0 and (rest[cut] & 0xC0) == 0x80) cut -= 1; // not inside a UTF-8 sequence
        if (cut == 0) cut = limit; // nothing but continuation bytes (invalid UTF-8): cut anyway, so the loop advances
        if (!first) try list.append(a, ' ');
        try list.appendSlice(a, rest[0..cut]);
        try list.appendSlice(a, "\r\n");
        rest = rest[cut..];
        first = false;
    }
}

pub fn escaped(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| switch (c) {
        '\\' => try out.appendSlice(a, "\\\\"),
        ';' => try out.appendSlice(a, "\\;"),
        ',' => try out.appendSlice(a, "\\,"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => {},
        else => try out.append(a, c),
    };
    return out.toOwnedSlice(a);
}

fn dateStamp(buf: []u8, d: Date) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}", .{ std.math.cast(u32, d.year) orelse 0, d.month, d.day }) catch "";
}

/// The zone name for a TZID parameter, or null when the event has none or it holds anything that could break
/// the line (a name is letters, digits and / _ + - only).
fn zoneName(tz: []const u8) ?[]const u8 {
    if (tz.len == 0 or tz.len > 64) return null;
    for (tz) |c| if (!std.ascii.isAlphanumeric(c) and c != '/' and c != '_' and c != '+' and c != '-') return null;
    return tz;
}

fn dateTimeStamp(buf: []u8, d: Date, minute: u16) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}00", .{ std.math.cast(u32, d.year) orelse 0, d.month, d.day, minute / 60, minute % 60 }) catch "";
}

fn trigger(buf: []u8, minutes: i32) []const u8 {
    if (minutes == 0) return "PT0S";
    if (@mod(minutes, 1440) == 0) return std.fmt.bufPrint(buf, "-P{d}D", .{@divExact(minutes, 1440)}) catch "";
    if (@mod(minutes, 60) == 0) return std.fmt.bufPrint(buf, "-PT{d}H", .{@divExact(minutes, 60)}) catch "";
    return std.fmt.bufPrint(buf, "-PT{d}M", .{minutes}) catch "";
}

// ---- keeping what dkde does not model ---------------------------------------------------------------------

/// Properties of a VEVENT that `write` produces from dkde's own fields. Anything else on the server's copy
/// (ATTENDEE, ORGANIZER, URL, CONFERENCE, ATTACH, SEQUENCE, STATUS, TRANSP, CLASS, X-...) is dkde's to leave alone.
/// DURATION is here too: `write` gives DTEND, and an event with both is invalid.
const modeled = [_][]const u8{
    "UID", "DTSTAMP", "SUMMARY", "DTSTART", "DTEND", "DURATION", "RRULE", "EXDATE", "RECURRENCE-ID",
    "LOCATION", "DESCRIPTION", "COLOR", "CATEGORIES", "X-DKDE-CALENDAR",
};

/// What dkde writes for a to-do (anything else of the server's copy is kept). PERCENT-COMPLETE is dropped with
/// them: dkde says done or not with STATUS, and a stale percentage would contradict it.
const modeled_todo = [_][]const u8{
    "UID", "DTSTAMP", "SUMMARY", "DESCRIPTION", "DUE", "PRIORITY", "STATUS", "COMPLETED", "PERCENT-COMPLETE",
    "CATEGORIES", "X-DKDE-CALENDAR",
};

fn isModeled(component: []const u8, name: []const u8) bool {
    const list: []const []const u8 = if (std.ascii.eqlIgnoreCase(component, "VTODO")) &modeled_todo else &modeled;
    for (list) |m| if (std.ascii.eqlIgnoreCase(m, name)) return true;
    return false;
}

fn propName(line_text: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, line_text, ";:") orelse line_text.len;
    return line_text[0..end];
}

fn propValue(line_text: []const u8) []const u8 {
    const colon = std.mem.indexOfScalar(u8, line_text, ':') orelse return "";
    return line_text[colon + 1 ..];
}

/// One VEVENT (or VTODO) of a document: which one it is, and where its end is.
const Block = struct {
    /// "UID#day" of the RECURRENCE-ID, or "UID#" for a series or a single event.
    key: []u8,
    /// The lines (folded as they were, each ending CRLF) that dkde does not model.
    extras: []u8,
};

/// Reads the `component`s (VEVENT or VTODO) of `text`. `with_extras` keeps their unmodeled lines (the server's copy); without it only the keys
/// matter. Lines inside a VALARM are never kept: dkde writes its own reminders.
fn readBlocks(a: std.mem.Allocator, text: []const u8, component: []const u8) !std.ArrayList(Block) {
    var begin_buf: [16]u8 = undefined;
    const begin = std.fmt.bufPrint(&begin_buf, "BEGIN:{s}", .{component}) catch return error.OutOfMemory;
    var blocks: std.ArrayList(Block) = .empty;
    var uid: []const u8 = "";
    var rec: []const u8 = "";
    var extras: std.ArrayList(u8) = .empty;
    var in_event = false;
    var depth: usize = 0; // nesting inside the VEVENT (a VALARM)
    var keep = false; // the current logical line goes to `extras`
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (l.len == 0) continue;
        // A folded line goes with the line before it.
        if (l[0] == ' ' or l[0] == '\t') {
            if (in_event and depth == 0 and keep) {
                try extras.appendSlice(a, l);
                try extras.appendSlice(a, "\r\n");
            }
            continue;
        }
        keep = false;
        if (!in_event) {
            if (std.ascii.eqlIgnoreCase(l, begin)) {
                in_event = true;
                depth = 0;
                uid = "";
                rec = "";
                extras = .empty;
            }
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(l, "BEGIN:")) {
            depth += 1;
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(l, "END:")) {
            if (depth > 0) {
                depth -= 1;
                continue;
            }
            // END:VEVENT
            const day = rec[0..@min(rec.len, 8)];
            try blocks.append(a, .{ .key = try std.fmt.allocPrint(a, "{s}#{s}", .{ uid, day }), .extras = try extras.toOwnedSlice(a) });
            in_event = false;
            continue;
        }
        if (depth > 0) continue;
        const name = propName(l);
        if (std.ascii.eqlIgnoreCase(name, "UID")) uid = try a.dupe(u8, propValue(l));
        if (std.ascii.eqlIgnoreCase(name, "RECURRENCE-ID")) rec = try a.dupe(u8, propValue(l));
        if (!isModeled(component, name)) {
            keep = true;
            try extras.appendSlice(a, l);
            try extras.appendSlice(a, "\r\n");
        }
    }
    return blocks;
}

/// `local` is what dkde is about to PUT over an item; `remote` is what the server holds now. Returns `local` with, in
/// each VEVENT that is also in `remote` (same UID and, for a changed occurrence, the same day), the lines dkde does not
/// model added from the server's copy: attendees, links, the organizer. The properties dkde does model are `local`'s
/// (that is the edit). A VEVENT that is new, or that cannot be matched, is left as it is. The same is done for each
/// VTODO (a to-do's links, subtask relations and the like).
pub fn mergeUnmodeled(allocator: std.mem.Allocator, local: []const u8, remote: []const u8) ![]u8 {
    const with_events = try mergeComponent(allocator, local, remote, "VEVENT");
    defer allocator.free(with_events);
    return mergeComponent(allocator, with_events, remote, "VTODO");
}

fn mergeComponent(allocator: std.mem.Allocator, local: []const u8, remote: []const u8, component: []const u8) ![]u8 {
    var begin_buf: [16]u8 = undefined;
    const begin = std.fmt.bufPrint(&begin_buf, "BEGIN:{s}", .{component}) catch return error.OutOfMemory;
    var end_buf: [16]u8 = undefined;
    const end = std.fmt.bufPrint(&end_buf, "END:{s}", .{component}) catch return error.OutOfMemory;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const theirs = try readBlocks(a, remote, component);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var uid: []const u8 = "";
    var rec: []const u8 = "";
    var in_event = false;
    var depth: usize = 0;
    var lines = std.mem.splitScalar(u8, local, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (in_event and depth == 0 and std.ascii.eqlIgnoreCase(l, end)) {
            const key = try std.fmt.allocPrint(a, "{s}#{s}", .{ uid, rec[0..@min(rec.len, 8)] });
            for (theirs.items) |b| if (std.mem.eql(u8, b.key, key)) {
                try out.appendSlice(allocator, b.extras);
                break;
            };
            in_event = false;
        } else if (!in_event and std.ascii.eqlIgnoreCase(l, begin)) {
            in_event = true;
            depth = 0;
            uid = "";
            rec = "";
        } else if (in_event) {
            if (std.ascii.startsWithIgnoreCase(l, "BEGIN:")) depth += 1;
            if (std.ascii.startsWithIgnoreCase(l, "END:") and depth > 0) depth -= 1;
            if (depth == 0 and l.len > 0 and l[0] != ' ') {
                const name = propName(l);
                if (std.ascii.eqlIgnoreCase(name, "UID")) uid = try a.dupe(u8, propValue(l));
                if (std.ascii.eqlIgnoreCase(name, "RECURRENCE-ID")) rec = try a.dupe(u8, propValue(l));
            }
        }
        // The last piece after a final newline is empty: nothing to write for it.
        if (lines.peek() == null and raw.len == 0) break;
        try out.appendSlice(allocator, raw);
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

test "a push keeps the attendees and link the server has, and takes the edit" {
    const a = std.testing.allocator;
    const local =
        "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:meet-1\r\nDTSTAMP:20000101T000000Z\r\nSUMMARY:Planning (renamed)\r\n" ++
        "DTSTART:20261105T100000\r\nDTEND:20261105T110000\r\nBEGIN:VALARM\r\nACTION:DISPLAY\r\nTRIGGER:-PT10M\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const remote =
        "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:meet-1\r\nSUMMARY:Planning\r\nDTSTART:20261105T100000\r\nDURATION:PT1H\r\n" ++
        "ORGANIZER;CN=Ann:mailto:ann@example.org\r\nATTENDEE;CN=Bob;PARTSTAT=ACCEPTED:mailto:bob@example.org\r\n" ++
        "URL:https://example.org/\r\n meeting/long-link\r\nSEQUENCE:3\r\n" ++
        "BEGIN:VALARM\r\nACTION:EMAIL\r\nTRIGGER:-P1D\r\nATTENDEE:mailto:inside-alarm@example.org\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const merged = try mergeUnmodeled(a, local, remote);
    defer a.free(merged);
    try std.testing.expect(std.mem.indexOf(u8, merged, "SUMMARY:Planning (renamed)\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "ORGANIZER;CN=Ann:mailto:ann@example.org\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "ATTENDEE;CN=Bob;PARTSTAT=ACCEPTED:mailto:bob@example.org\r\n") != null);
    // A folded line stays folded and whole.
    try std.testing.expect(std.mem.indexOf(u8, merged, "URL:https://example.org/\r\n meeting/long-link\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "SEQUENCE:3\r\n") != null);
    // Not the server's DURATION (the local DTEND stands), nor anything of its alarm.
    try std.testing.expect(std.mem.indexOf(u8, merged, "DURATION") == null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "inside-alarm") == null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "TRIGGER:-P1D") == null);
    // Added inside the VEVENT, before its END.
    try std.testing.expect(std.mem.indexOf(u8, merged, "ATTENDEE;CN=Bob").? < std.mem.indexOf(u8, merged, "END:VEVENT").?);
    // The result is still one document that dkde reads.
    var parsed = try parse(a, merged, null);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.events.len);
    try std.testing.expectEqualStrings("Planning (renamed)", parsed.events[0].title);
}

test "a to-do keeps the links and parent the server has, and takes the edit" {
    const a = std.testing.allocator;
    const local = "BEGIN:VCALENDAR\r\nBEGIN:VTODO\r\nUID:t1\r\nDTSTAMP:20000101T000000Z\r\nSUMMARY:Pay rent (done)\r\nSTATUS:COMPLETED\r\nEND:VTODO\r\n" ++
        "BEGIN:VTODO\r\nUID:fresh\r\nSUMMARY:New\r\nEND:VTODO\r\nEND:VCALENDAR\r\n";
    const remote = "BEGIN:VCALENDAR\r\nBEGIN:VTODO\r\nUID:t1\r\nSUMMARY:Pay rent\r\nSTATUS:NEEDS-ACTION\r\nPERCENT-COMPLETE:40\r\n" ++
        "RELATED-TO:parent-9\r\nURL:https://example.org/t\r\nATTENDEE:mailto:bob@example.org\r\nEND:VTODO\r\nEND:VCALENDAR\r\n";
    const merged = try mergeUnmodeled(a, local, remote);
    defer a.free(merged);
    try std.testing.expect(std.mem.indexOf(u8, merged, "SUMMARY:Pay rent (done)\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "RELATED-TO:parent-9\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "URL:https://example.org/t\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "ATTENDEE:mailto:bob@example.org\r\n") != null);
    // What dkde writes is the edit's: no second STATUS, no stale percentage.
    try std.testing.expect(std.mem.indexOf(u8, merged, "NEEDS-ACTION") == null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "PERCENT-COMPLETE") == null);
    try std.testing.expect(std.mem.indexOf(u8, merged[std.mem.indexOf(u8, merged, "UID:fresh").?..], "RELATED-TO") == null);
    // An event and a to-do with the same uid do not take each other's lines.
    const both = try mergeUnmodeled(a, "BEGIN:VEVENT\r\nUID:x\r\nEND:VEVENT\r\n", "BEGIN:VTODO\r\nUID:x\r\nURL:u\r\nEND:VTODO\r\n");
    defer a.free(both);
    try std.testing.expect(std.mem.indexOf(u8, both, "URL") == null);
}

test "a changed occurrence takes only its own lines; a new item is untouched" {
    const a = std.testing.allocator;
    const local =
        "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:s\r\nSUMMARY:Series\r\nDTSTART:20261103T100000\r\nRRULE:FREQ=WEEKLY\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:s\r\nRECURRENCE-ID:20261110T100000\r\nSUMMARY:One\r\nDTSTART:20261110T120000\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:fresh\r\nSUMMARY:New\r\nDTSTART:20261201T100000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const remote =
        "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:s\r\nSUMMARY:Series\r\nATTENDEE:mailto:series@example.org\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:s\r\nRECURRENCE-ID:20261110T100000\r\nSUMMARY:One\r\nATTENDEE:mailto:once@example.org\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const merged = try mergeUnmodeled(a, local, remote);
    defer a.free(merged);
    const series_at = std.mem.indexOf(u8, merged, "series@example.org").?;
    const once_at = std.mem.indexOf(u8, merged, "once@example.org").?;
    try std.testing.expect(series_at < once_at);
    // The occurrence's attendee sits in the occurrence (after its RECURRENCE-ID), the series' in the series.
    try std.testing.expect(series_at < std.mem.indexOf(u8, merged, "RECURRENCE-ID").?);
    try std.testing.expect(once_at > std.mem.indexOf(u8, merged, "RECURRENCE-ID").?);
    try std.testing.expect(std.mem.indexOf(u8, merged[std.mem.indexOf(u8, merged, "UID:fresh").?..], "ATTENDEE") == null);
    // Nothing on the server: the body is as it was.
    const same = try mergeUnmodeled(a, local, "");
    defer a.free(same);
    try std.testing.expectEqualStrings(local, same);
}

// ---- time zones ------------------------------------------------------------------------------

/// A POSIX TZ rule (IEEE 1003.1 section 8.3) of the form "std offset [dst [offset] ,start[/time],end[/time]]" with
/// month-week-day dates (`Mm.w.d`), which is what the zone database's footers use. Offsets are seconds east of UTC.
const PosixZone = struct {
    std_name: []const u8,
    std_offset: i32,
    dst: ?struct {
        name: []const u8,
        offset: i32,
        start: Switch,
        end: Switch,
    } = null,

    /// `week` 1..5 (5 is the last), `weekday` 0 = Sunday, `time` seconds after midnight, local to the time before the switch.
    const Switch = struct { month: u8, week: u8, weekday: u8, time: u32 };
};

fn takeName(s: []const u8, pos: *usize) ?[]const u8 {
    if (pos.* >= s.len) return null;
    if (s[pos.*] == '<') {
        const close = std.mem.indexOfScalarPos(u8, s, pos.*, '>') orelse return null;
        const name = s[pos.* + 1 .. close];
        pos.* = close + 1;
        return if (name.len == 0) null else name;
    }
    const start = pos.*;
    while (pos.* < s.len and std.ascii.isAlphabetic(s[pos.*])) pos.* += 1;
    return if (pos.* - start < 3) null else s[start..pos.*];
}

/// [+-]hh[:mm[:ss]] as seconds (not yet turned east).
fn takeHms(s: []const u8, pos: *usize) ?i32 {
    var sign: i32 = 1;
    if (pos.* < s.len and (s[pos.*] == '+' or s[pos.*] == '-')) {
        if (s[pos.*] == '-') sign = -1;
        pos.* += 1;
    }
    var parts: [3]i32 = .{ 0, 0, 0 };
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const start = pos.*;
        while (pos.* < s.len and std.ascii.isDigit(s[pos.*])) pos.* += 1;
        if (pos.* == start or pos.* - start > 3) return null;
        parts[i] = std.fmt.parseInt(i32, s[start..pos.*], 10) catch return null;
        if (pos.* < s.len and s[pos.*] == ':' and i < 2) pos.* += 1 else break;
    }
    return sign * (parts[0] * 3600 + parts[1] * 60 + parts[2]);
}

fn takeSwitch(s: []const u8, pos: *usize) ?PosixZone.Switch {
    if (pos.* + 1 >= s.len or s[pos.*] != 'M') return null;
    pos.* += 1;
    var nums: [3]u8 = undefined;
    for (&nums, 0..) |*n, i| {
        const start = pos.*;
        while (pos.* < s.len and std.ascii.isDigit(s[pos.*])) pos.* += 1;
        if (pos.* == start or pos.* - start > 2) return null;
        n.* = std.fmt.parseInt(u8, s[start..pos.*], 10) catch return null;
        if (i < 2) {
            if (pos.* >= s.len or s[pos.*] != '.') return null;
            pos.* += 1;
        }
    }
    if (nums[0] < 1 or nums[0] > 12 or nums[1] < 1 or nums[1] > 5 or nums[2] > 6) return null;
    var time: i32 = 7200;
    if (pos.* < s.len and s[pos.*] == '/') {
        pos.* += 1;
        time = takeHms(s, pos) orelse return null;
    }
    // A switch outside its own day (the footers of some zones say "/-1" or "/26") is not written.
    if (time < 0 or time >= 86400) return null;
    return .{ .month = nums[0], .week = nums[1], .weekday = nums[2], .time = @intCast(time) };
}

fn parsePosix(s: []const u8) ?PosixZone {
    var pos: usize = 0;
    const std_name = takeName(s, &pos) orelse return null;
    const west = takeHms(s, &pos) orelse return null;
    var zone: PosixZone = .{ .std_name = std_name, .std_offset = -west };
    if (pos == s.len) return zone;
    const dst_name = takeName(s, &pos) orelse return null;
    var dst_offset = zone.std_offset + 3600;
    if (pos < s.len and s[pos] != ',') dst_offset = -(takeHms(s, &pos) orelse return null);
    // Without dates POSIX means the United States' rule, which the database never leaves to a default.
    if (pos >= s.len or s[pos] != ',') return null;
    pos += 1;
    const start = takeSwitch(s, &pos) orelse return null;
    if (pos >= s.len or s[pos] != ',') return null;
    pos += 1;
    const end = takeSwitch(s, &pos) orelse return null;
    if (pos != s.len) return null;
    zone.dst = .{ .name = dst_name, .offset = dst_offset, .start = start, .end = end };
    return zone;
}

fn offsetText(buf: *[8]u8, seconds: i32) []const u8 {
    const abs: u32 = @intCast(@abs(seconds));
    const h = abs / 3600;
    const m = abs % 3600 / 60;
    const sec = abs % 60;
    const sign: u8 = if (seconds < 0) '-' else '+';
    return (if (sec == 0)
        std.fmt.bufPrint(buf, "{c}{d:0>2}{d:0>2}", .{ sign, h, m })
    else
        std.fmt.bufPrint(buf, "{c}{d:0>2}{d:0>2}{d:0>2}", .{ sign, h, m, sec })) catch "+0000";
}

const weekday_codes = [_][]const u8{ "SU", "MO", "TU", "WE", "TH", "FR", "SA" };

/// One STANDARD or DAYLIGHT observance whose onset is the switch `sw` of `year` (local time before the switch).
fn observance(out: *std.ArrayList(u8), allocator: std.mem.Allocator, a: std.mem.Allocator, kind: []const u8, sw: PosixZone.Switch, year: i32, from: i32, to: i32, name: []const u8) !void {
    const first = civil.daysFromCivil(year, sw.month, 1);
    const wd_first = civil.weekdayOfDays(first);
    const day: i64 = if (sw.week == 5) blk: {
        const last = first + civil.daysInMonth(year, sw.month) - 1;
        const wd_last: i64 = civil.weekdayOfDays(last);
        break :blk last - @mod(wd_last - sw.weekday, 7);
    } else first + @mod(@as(i64, sw.weekday) - wd_first, 7) + (@as(i64, sw.week) - 1) * 7;
    const date = civil.civilFromDays(day);
    var b1: [8]u8 = undefined;
    var b2: [8]u8 = undefined;
    try line(out, allocator, try std.fmt.allocPrint(a, "BEGIN:{s}", .{kind}));
    try line(out, allocator, try std.fmt.allocPrint(a, "DTSTART:{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}00", .{ @as(u32, @intCast(date.year)), date.month, date.day, sw.time / 3600, sw.time % 3600 / 60 }));
    try line(out, allocator, try std.fmt.allocPrint(a, "TZOFFSETFROM:{s}", .{offsetText(&b1, from)}));
    try line(out, allocator, try std.fmt.allocPrint(a, "TZOFFSETTO:{s}", .{offsetText(&b2, to)}));
    try line(out, allocator, try std.fmt.allocPrint(a, "TZNAME:{s}", .{name}));
    const nth: []const u8 = if (sw.week == 5) "-1" else switch (sw.week) {
        1 => "1",
        2 => "2",
        3 => "3",
        else => "4",
    };
    try line(out, allocator, try std.fmt.allocPrint(a, "RRULE:FREQ=YEARLY;BYMONTH={d};BYDAY={s}{s}", .{ sw.month, nth, weekday_codes[sw.weekday] }));
    try line(out, allocator, try std.fmt.allocPrint(a, "END:{s}", .{kind}));
}

/// A VTIMEZONE for `name` from the POSIX rule `posix`, its observances starting in `year`. False when the rule is not
/// one that can be written (nothing is appended then).
fn writeTimezone(out: *std.ArrayList(u8), allocator: std.mem.Allocator, a: std.mem.Allocator, name: []const u8, posix: []const u8, year: i32) !bool {
    const zone = parsePosix(posix) orelse return false;
    try line(out, allocator, "BEGIN:VTIMEZONE");
    try line(out, allocator, try std.fmt.allocPrint(a, "TZID:{s}", .{name}));
    if (zone.dst) |dst| {
        try observance(out, allocator, a, "DAYLIGHT", dst.start, year, zone.std_offset, dst.offset, dst.name);
        try observance(out, allocator, a, "STANDARD", dst.end, year, dst.offset, zone.std_offset, zone.std_name);
    } else {
        var b: [8]u8 = undefined;
        try line(out, allocator, "BEGIN:STANDARD");
        try line(out, allocator, try std.fmt.allocPrint(a, "DTSTART:{d:0>4}0101T000000", .{@as(u32, @intCast(year))}));
        try line(out, allocator, try std.fmt.allocPrint(a, "TZOFFSETFROM:{s}", .{offsetText(&b, zone.std_offset)}));
        try line(out, allocator, try std.fmt.allocPrint(a, "TZOFFSETTO:{s}", .{offsetText(&b, zone.std_offset)}));
        try line(out, allocator, try std.fmt.allocPrint(a, "TZNAME:{s}", .{zone.std_name}));
        try line(out, allocator, "END:STANDARD");
    }
    try line(out, allocator, "END:VTIMEZONE");
    return true;
}

/// A VTIMEZONE for each zone the timed events name, once. The observances start in the year of the zone's first
/// event (not before 1970): the rule is the zone's current one, so an older date in a zone whose rule has changed
/// is placed by today's rule, not its own.
fn writeTimezones(out: *std.ArrayList(u8), allocator: std.mem.Allocator, a: std.mem.Allocator, list: []const Event, rule_of: RuleOf) !void {
    var seen: std.ArrayList([]const u8) = .empty;
    defer seen.deinit(allocator);
    for (list) |ev| {
        if (ev.all_day) continue;
        const name = zoneName(ev.tz) orelse continue;
        var done = false;
        for (seen.items) |n| if (std.mem.eql(u8, n, name)) {
            done = true;
        };
        if (done) continue;
        try seen.append(allocator, name);
        var year: i32 = 9999;
        for (list) |other| {
            if (other.all_day) continue;
            const o = zoneName(other.tz) orelse continue;
            if (std.mem.eql(u8, o, name)) year = @min(year, other.date.year);
        }
        year = std.math.clamp(year, 1970, 9998);
        const rule = rule_of(a, name) orelse continue;
        _ = try writeTimezone(out, allocator, a, name, rule, year);
    }
}

/// The whole calendar as an iCalendar document. `stamp` is the current UTC
/// time as "20261031T120000Z".
pub fn write(allocator: std.mem.Allocator, list: []const Event, stamp: []const u8) ![]u8 {
    const system_rule: ?RuleOf = if (comptime builtin.os.tag == .windows) null else @import("zones.zig").posixRule;
    return writeWith(allocator, list, stamp, system_rule);
}

/// The POSIX TZ rule of a zone ("CET-1CEST,M3.5.0,M10.5.0/3"), allocated from `a`, or null when it is not known.
pub const RuleOf = *const fn (a: std.mem.Allocator, zone: []const u8) ?[]const u8;

/// `write` with the zone rules given: each zone named by a TZID gets a VTIMEZONE (RFC 5545 section 3.6.5) built from
/// its rule, so a client that does not know the IANA name still places the event right. A zone whose rule is not
/// known, or is not one this can express, is written with the TZID alone, as before.
pub fn writeWith(allocator: std.mem.Allocator, list: []const Event, stamp: []const u8, rule_of: ?RuleOf) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try line(&out, allocator, "BEGIN:VCALENDAR");
    try line(&out, allocator, "VERSION:2.0");
    try line(&out, allocator, "PRODID:-//dkde//calendar//EN");
    try line(&out, allocator, "CALSCALE:GREGORIAN");

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (rule_of) |rule_fn| try writeTimezones(&out, allocator, a, list, rule_fn);
    for (list) |ev| {
        // A changed occurrence whose day cannot be read would be written as a second plain event with the
        // series' UID, and replace the series on a server: leave it out.
        if (ev.recurrence.len > 0 and events.parseDate(ev.recurrence) == null) continue;
        _ = arena.reset(.retain_capacity);
        try line(&out, allocator, "BEGIN:VEVENT");
        const uid = if (ev.uid.len > 0) ev.uid else try std.fmt.allocPrint(a, "{s}{s}", .{ ev.id, uid_suffix });
        try line(&out, allocator, try std.fmt.allocPrint(a, "UID:{s}", .{try escaped(a, uid)}));
        try line(&out, allocator, try std.fmt.allocPrint(a, "DTSTAMP:{s}", .{stamp}));
        try line(&out, allocator, try std.fmt.allocPrint(a, "SUMMARY:{s}", .{try escaped(a, ev.title)}));

        var b1: [24]u8 = undefined;
        var b2: [24]u8 = undefined;
        if (ev.all_day) {
            try line(&out, allocator, try std.fmt.allocPrint(a, "DTSTART;VALUE=DATE:{s}", .{dateStamp(&b1, ev.date)}));
            // The end of an all-day event is the day after its last day.
            try line(&out, allocator, try std.fmt.allocPrint(a, "DTEND;VALUE=DATE:{s}", .{dateStamp(&b2, ev.end_date.addDays(1))}));
        } else {
            // In another zone: the time as written there, with its TZID (an IANA name, which other programs know).
            const tzp = if (zoneName(ev.tz)) |z| try std.fmt.allocPrint(a, ";TZID={s}", .{z}) else "";
            try line(&out, allocator, try std.fmt.allocPrint(a, "DTSTART{s}:{s}", .{ tzp, dateTimeStamp(&b1, ev.date, ev.start) }));
            try line(&out, allocator, try std.fmt.allocPrint(a, "DTEND{s}:{s}", .{ tzp, dateTimeStamp(&b2, ev.end_date, ev.end) }));
        }
        if (ev.recurrence.len == 0) {
            // The rule as imported, while it still matches how the event repeats.
            if (ev.rrule.len > 0 and parseRule(ev.rrule) == ev.repeat and std.mem.indexOfAny(u8, ev.rrule, "\r\n") == null) {
                try line(&out, allocator, try std.fmt.allocPrint(a, "RRULE:{s}", .{ev.rrule}));
            } else if (ev.repeat != .none) {
                try line(&out, allocator, try std.fmt.allocPrint(a, "RRULE:FREQ={s}", .{upper(a, ev.repeat.name())}));
            }
            // Removed days. A day with a changed occurrence is said by that event's RECURRENCE-ID instead.
            var removed = std.mem.tokenizeScalar(u8, ev.except, ',');
            while (removed.next()) |text| {
                const day = events.parseDate(text) orelse continue;
                if (replaced(list, &ev, text)) continue;
                if (ev.all_day) {
                    try line(&out, allocator, try std.fmt.allocPrint(a, "EXDATE;VALUE=DATE:{s}", .{dateStamp(&b1, day)}));
                } else {
                    const tzp = if (zoneName(ev.tz)) |z| try std.fmt.allocPrint(a, ";TZID={s}", .{z}) else "";
                    try line(&out, allocator, try std.fmt.allocPrint(a, "EXDATE{s}:{s}", .{ tzp, dateTimeStamp(&b1, day, ev.start) }));
                }
            }
        } else if (events.parseDate(ev.recurrence)) |day| {
            // Names the occurrence as the series has it: the series' own time of day.
            var series: *const Event = &ev;
            for (list) |*other| if (other.recurrence.len == 0 and events.sameUid(other, &ev)) {
                series = other;
            };
            if (series.all_day) {
                try line(&out, allocator, try std.fmt.allocPrint(a, "RECURRENCE-ID;VALUE=DATE:{s}", .{dateStamp(&b1, day)}));
            } else {
                // In the series' zone, as its DTSTART is.
                const tzp = if (zoneName(series.tz)) |z| try std.fmt.allocPrint(a, ";TZID={s}", .{z}) else "";
                try line(&out, allocator, try std.fmt.allocPrint(a, "RECURRENCE-ID{s}:{s}", .{ tzp, dateTimeStamp(&b1, day, series.start) }));
            }
        }
        if (ev.location.len > 0) try line(&out, allocator, try std.fmt.allocPrint(a, "LOCATION:{s}", .{try escaped(a, ev.location)}));
        if (ev.notes.len > 0) try line(&out, allocator, try std.fmt.allocPrint(a, "DESCRIPTION:{s}", .{try escaped(a, ev.notes)}));
        if (ev.color != .default) try line(&out, allocator, try std.fmt.allocPrint(a, "COLOR:{s}", .{ev.color.name()}));
        if (ev.categories.len > 0) {
            // One escaped word each; the commas between them are the list.
            var cats: std.ArrayList(u8) = .empty;
            var parts = std.mem.tokenizeScalar(u8, ev.categories, ',');
            while (parts.next()) |c| {
                if (cats.items.len > 0) try cats.append(a, ',');
                try cats.appendSlice(a, try escaped(a, std.mem.trim(u8, c, " ")));
            }
            try line(&out, allocator, try std.fmt.allocPrint(a, "CATEGORIES:{s}", .{cats.items}));
        }
        if (ev.calendar.len > 0) try line(&out, allocator, try std.fmt.allocPrint(a, "X-DKDE-CALENDAR:{s}", .{try escaped(a, ev.calendar)}));
        var lead_buf: [events.max_leads]i32 = undefined;
        for (events.leads(&ev, &lead_buf)) |lead| {
            var tb: [24]u8 = undefined;
            try line(&out, allocator, "BEGIN:VALARM");
            try line(&out, allocator, "ACTION:DISPLAY");
            try line(&out, allocator, "DESCRIPTION:Reminder");
            try line(&out, allocator, try std.fmt.allocPrint(a, "TRIGGER:{s}", .{trigger(&tb, lead)}));
            try line(&out, allocator, "END:VALARM");
        }
        try line(&out, allocator, "END:VEVENT");
    }
    try line(&out, allocator, "END:VCALENDAR");
    return out.toOwnedSlice(allocator);
}

/// Whether another event in `list` replaces the occurrence of `series` on `day`.
fn replaced(list: []const Event, series: *const Event, day: []const u8) bool {
    for (list) |*other| {
        if (std.mem.eql(u8, other.recurrence, day) and events.sameUid(series, other)) return true;
    }
    return false;
}

fn upper(a: std.mem.Allocator, text: []const u8) []const u8 {
    const out = a.alloc(u8, text.len) catch return text;
    for (text, 0..) |c, i| out[i] = std.ascii.toUpper(c);
    return out;
}

// ---- reading ---------------------------------------------------------------------------------

/// The UTC time of a wall-clock time in a named zone, or null if the zone is not known.
pub const ZoneToUtc = *const fn (zone: []const u8, wall_minutes: i64) ?i64;

/// Turns minutes since 1970 in UTC into the same in local time.
pub const UtcToLocal = *const fn (utc_minutes: i64) i64;

fn identity(m: i64) i64 {
    return m;
}

pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    events: []Event,
    /// The calendar held more than `max_events`; the rest were left out.
    truncated: bool = false,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
    }
};

const Stamp = struct {
    /// In local time.
    date: Date,
    minute: u16,
    all_day: bool,
    /// As written: the day and time on the clock of `zone`.
    written_date: Date = undefined,
    written_minute: u16 = 0,
    /// "UTC", a TZID that is known, or null for local (floating) time.
    zone: ?[]const u8 = null,
};

/// How times are converted while reading.
const Converters = struct {
    to_local: UtcToLocal,
    zones: ?ZoneToUtc,

    fn utcIn(self: Converters, zone: []const u8, wall: i64) ?i64 {
        if (std.mem.eql(u8, zone, "UTC")) return wall;
        return if (self.zones) |f| f(zone, wall) else null;
    }
};

/// `text` with every byte that is not part of UTF-8 replaced by U+FFFD.
pub fn validUtf8(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const n: usize = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (n > 0 and i + n <= text.len and std.unicode.utf8ValidateSlice(text[i..][0..n])) {
            try out.appendSlice(a, text[i..][0..n]);
            i += n;
        } else {
            try out.appendSlice(a, "\u{fffd}");
            i += 1;
        }
    }
    return out.items;
}

/// A number of digits only: `parseInt` also takes signs and underscores.
fn digits(comptime T: type, text: []const u8) ?T {
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(T, text, 10) catch null;
}

/// `zone` is the line's TZID, if it has one.
fn parseStamp(text: []const u8, zone: ?[]const u8, convert: Converters) ?Stamp {
    if (text.len < 8) return null;
    const y = digits(i32, text[0..4]) orelse return null;
    const mo = digits(u8, text[4..6]) orelse return null;
    const d = digits(u8, text[6..8]) orelse return null;
    if (y < 1 or mo < 1 or mo > 12 or d < 1 or d > civil.daysInMonth(y, mo)) return null;
    const date: Date = .{ .year = y, .month = mo, .day = d };
    if (text.len < 13 or text[8] != 'T') return .{ .date = date, .minute = 0, .all_day = true, .written_date = date };
    const h = digits(u16, text[9..11]) orelse return null;
    const mi = digits(u16, text[11..13]) orelse return null;
    if (h > 23 or mi > 59) return null;
    var stamp: Stamp = .{ .date = date, .minute = h * 60 + mi, .all_day = false, .written_date = date, .written_minute = h * 60 + mi };
    const named: ?[]const u8 = if (text[text.len - 1] == 'Z') "UTC" else zone;
    const from = named orelse return stamp;
    const utc = convert.utcIn(from, date.days() * 1440 + stamp.minute) orelse return stamp;
    const local = convert.to_local(utc);
    stamp.date = Date.fromDays(@divFloor(local, 1440));
    stamp.minute = @intCast(@mod(local, 1440));
    stamp.zone = from;
    // The time zone may carry the first or last day out of the years kept.
    if (stamp.date.year < 1 or stamp.date.year > 9999) return null;
    return stamp;
}

/// Whether a line's `NAME;PARAM=x` part has the parameter `param` ("RELATED=END"), as written.
fn hasParam(head: []const u8, param: []const u8) bool {
    var parts = std.mem.splitScalar(u8, head, ';');
    _ = parts.next();
    while (parts.next()) |p| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, p, "\""), param)) return true;
    return false;
}

/// Where an event that starts at `start` and lasts `minutes` ends. An all-day
/// one ends on the day after its last day, as a DTEND does.
fn endAfter(start: Stamp, minutes: i64) Stamp {
    // The end stays within the years kept (an all-day end, which is exclusive, too).
    const last = (Date{ .year = 9999, .month = 12, .day = 31 }).days();
    if (start.all_day) {
        const days = @min(@divFloor(minutes + 1439, 1440), last - start.date.days());
        return .{ .date = start.date.addDays(days), .minute = 0, .all_day = true };
    }
    const at = @min(start.date.days() * 1440 + start.minute + minutes, last * 1440 + 1439);
    return .{ .date = Date.fromDays(@divFloor(at, 1440)), .minute = @intCast(@mod(at, 1440)), .all_day = false };
}

/// The value of the TZID parameter of a line's `NAME;PARAM=x` part.
fn zoneOf(head: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, head, ';');
    _ = parts.next();
    while (parts.next()) |p| {
        if (std.ascii.startsWithIgnoreCase(p, "TZID=")) return std.mem.trim(u8, p["TZID=".len..], "\"");
    }
    return null;
}

/// "-PT15M", "-P1D", "-P1DT2H30M", "PT0S": minutes before the start, or null
/// when the trigger is after the start or unreadable.
fn parseTrigger(text: []const u8) ?i32 {
    const span = parseSpan(text) orelse return null;
    if (span.total == 0) return 0;
    if (!span.negative) return null;
    return @intCast(@min(span.total, events.max_remind));
}

/// "PT3H", "P3D", "P1W": a DURATION in minutes, or null when unreadable or negative.
fn parseDuration(text: []const u8) ?i64 {
    const span = parseSpan(text) orelse return null;
    if (span.negative and span.total != 0) return null;
    return span.total;
}

const Span = struct { negative: bool, total: i64 };

/// The longest duration read: the 10000 years a date may lie in.
const max_span_minutes: i64 = 10000 * 366 * 1440;

/// An iCalendar duration ("-P1DT2H30M"): its sign and its whole minutes.
fn parseSpan(text: []const u8) ?Span {
    var s = text;
    var negative = false;
    if (s.len > 0 and (s[0] == '-' or s[0] == '+')) {
        negative = s[0] == '-';
        s = s[1..];
    }
    if (s.len == 0 or s[0] != 'P') return null;
    s = s[1..];
    var total: i64 = 0;
    var in_time = false;
    var num: i64 = 0;
    var have = false;
    for (s) |c| {
        switch (c) {
            'T' => in_time = true,
            '0'...'9' => {
                // No reminder is a million units away; more would overflow below.
                if (num > 1_000_000) return null;
                num = num * 10 + (c - '0');
                have = true;
            },
            'W', 'D', 'H', 'M', 'S' => {
                if (!have) return null;
                total += switch (c) {
                    'W' => num * 7 * 1440,
                    'D' => num * 1440,
                    'H' => num * 60,
                    'M' => if (in_time) num else return null,
                    else => @divFloor(num, 60),
                };
                // Each term is limited above; their sum is limited here.
                if (total > max_span_minutes) return null;
                num = 0;
                have = false;
            },
            else => return null,
        }
    }
    if (have) return null; // a number with no unit ("PT5")
    return .{ .negative = negative, .total = total };
}

pub fn unescape(a: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 1;
            try out.append(a, switch (text[i]) {
                'n', 'N' => '\n',
                else => text[i],
            });
        } else try out.append(a, text[i]);
    }
    return out.toOwnedSlice(a);
}

const Draft = struct {
    uid: []const u8 = "",
    title: []const u8 = "",
    location: []const u8 = "",
    notes: []const u8 = "",
    start: ?Stamp = null,
    end: ?Stamp = null,
    repeat: events.Repeat = .none,
    color: events.Color = .default,
    categories: []const u8 = "",
    calendar: []const u8 = "",
    remind: i32 = -1,
    /// The reminder counts from the end of the event (TRIGGER;RELATED=END).
    remind_from_end: bool = false,
    /// Further alarms, in the order met.
    extra: [events.max_leads - 1]i32 = @splat(-1),
    extra_end: [events.max_leads - 1]bool = @splat(false),
    extra_n: u8 = 0,
    /// DURATION, in minutes, for an event that gives no DTEND.
    duration: ?i64 = null,
    rrule: []const u8 = "",
    /// Days (since 1970-01-01) that an EXDATE removes from the repeat: in
    /// local time, and as written (on the series' own clock).
    category_list: std.ArrayList(u8) = .empty,
    exdates: std.ArrayList(i64) = .empty,
    written_exdates: std.ArrayList(i64) = .empty,
    /// The UTC moment (minutes) of each EXDATE written in UTC, or null: the series' own day is worked out from it.
    exdate_utc: std.ArrayList(?i64) = .empty,
    /// Set on an event that replaces one occurrence of another event of the same UID.
    recurrence_id: ?Stamp = null,
    cancelled: bool = false,
};

/// What `parseWith` adds to `parse`.
pub const Options = struct {
    /// When set, repeats are worked out for this range of days: a rule with a
    /// COUNT, UNTIL, INTERVAL or weekdays (and any repeat with removed or
    /// changed days) becomes one event per day, cancelled events are dropped
    /// and a changed occurrence replaces the original. Without it (an import),
    /// a series stays one repeating event that keeps its rule and the days it
    /// skips, and each changed occurrence is an event of its own with
    /// `recurrence` set; cancelled events are dropped.
    window: ?Window = null,
    /// What a TZID means; the system's zones when not given. Only used with a
    /// converter to local time.
    zones: ?ZoneToUtc = null,
};

pub const Window = struct { from: Date, to: Date };

/// The most events one calendar yields. A few kilobytes of daily repeats can
/// ask for millions, gigabytes of them, again at every reload.
pub const max_events = 50_000;
/// The most days a series can have taken out of it, and the most text its categories can be.
const max_skipped_days = 4000;
const max_categories_bytes = 4096;

/// Which occurrences of which series are given anew by an event of their own.
/// Looked up for every day of every repeat, so not by going through the events.
const Overrides = struct {
    by_uid: std.StringHashMapUnmanaged(std.AutoArrayHashMapUnmanaged(i64, void)) = .empty,

    fn build(a: std.mem.Allocator, raws: []const Raw, written: bool) !Overrides {
        var self: Overrides = .{};
        for (raws) |r| if (r.recurrence_id) |at| {
            // The occurrence replaced is named by its day: on the series' clock
            // where the series is worked out, else the local one.
            const day = if (written) at.written_date.days() else at.date.days();
            const entry = try self.by_uid.getOrPut(a, r.ev.uid);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.put(a, day, {});
        };
        return self;
    }
};

/// One VEVENT as read, before the repeats are looked at.
const Raw = struct {
    ev: Event,
    draft_rrule: []const u8,
    exdates: []const i64,
    written_exdates: []const i64,
    recurrence_id: ?Stamp,
    cancelled: bool,
    start: Stamp,
};

pub fn parse(allocator: std.mem.Allocator, text: []const u8, utc_to_local: ?UtcToLocal) !Parsed {
    return parseWith(allocator, text, utc_to_local, .{});
}

pub fn parseWith(allocator: std.mem.Allocator, text_in: []const u8, utc_to_local: ?UtcToLocal, opts: Options) !Parsed {
    // See rrule.budget: 20 million steps is about a second of work at the very most.
    rrule.budget = 20_000_000;
    defer rrule.budget = std.math.maxInt(i64);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    // The system's zones go with the system's local time. (The branch is not
    // compiled for Windows, which has no GLib.)
    const system_zones: ?ZoneToUtc = if (comptime builtin.os.tag == .windows) null else @import("zones.zig").toUtc;
    const convert: Converters = .{
        .to_local = utc_to_local orelse identity,
        .zones = if (utc_to_local == null) null else opts.zones orelse system_zones,
    };
    // What is read from here reaches the screen, notifications and calendar.toml,
    // which all want UTF-8: bytes that are not are replaced.
    const text = if (std.unicode.utf8ValidateSlice(text_in)) text_in else try validUtf8(a, text_in);

    // Unfold: a line that starts with a space or tab continues the one before.
    var unfolded: std.ArrayList(u8) = .empty;
    var raw = std.mem.splitScalar(u8, text, '\n');
    while (raw.next()) |l0| {
        const l = std.mem.trimEnd(u8, l0, "\r");
        if (l.len > 0 and (l[0] == ' ' or l[0] == '\t') and unfolded.items.len > 0) {
            try unfolded.appendSlice(a, l[1..]);
        } else {
            if (unfolded.items.len > 0) try unfolded.append(a, '\n');
            try unfolded.appendSlice(a, l);
        }
    }

    var result: std.ArrayList(Event) = .empty;
    var raws: std.ArrayList(Raw) = .empty;
    var draft: Draft = .{};
    var in_event = false;
    var in_alarm = false;

    var lines = std.mem.splitScalar(u8, unfolded.items, '\n');
    while (lines.next()) |l| {
        if (l.len == 0) continue;
        // NAME;PARAM=x:value, where a colon inside quotes does not count.
        var colon: ?usize = null;
        var quoted = false;
        for (l, 0..) |c, i| {
            if (c == '"') quoted = !quoted;
            if (c == ':' and !quoted) {
                colon = i;
                break;
            }
        }
        const sep = colon orelse continue;
        const head = l[0..sep];
        const value = l[sep + 1 ..];
        const name_end = std.mem.indexOfScalar(u8, head, ';') orelse head.len;
        const name = head[0..name_end];

        if (std.ascii.eqlIgnoreCase(name, "BEGIN")) {
            if (std.ascii.eqlIgnoreCase(value, "VEVENT")) {
                in_event = true;
                in_alarm = false; // an alarm left open does not swallow this event
                draft = .{};
            } else if (std.ascii.eqlIgnoreCase(value, "VALARM")) in_alarm = true;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(name, "END")) {
            if (std.ascii.eqlIgnoreCase(value, "VALARM")) {
                in_alarm = false;
            } else if (std.ascii.eqlIgnoreCase(value, "VEVENT") and in_event) {
                in_event = false;
                const start = draft.start orelse continue; // no start, no event
                // An EXDATE in UTC on a series in a zone names a day on the series' clock, which the UTC date may not be.
                if (start.zone) |zone| if (!std.mem.eql(u8, zone, "UTC")) for (draft.exdate_utc.items, 0..) |moment, i| {
                    const m = moment orelse continue;
                    const base = @divFloor(m, 1440);
                    var day = base - 1;
                    while (day <= base + 1) : (day += 1) {
                        if (convert.utcIn(zone, day * 1440 + start.written_minute) == m) {
                            draft.written_exdates.items[i] = day;
                            break;
                        }
                    }
                };
                // DURATION stands in for a DTEND that is not there.
                if (draft.end == null) if (draft.duration) |minutes| {
                    draft.end = endAfter(start, minutes);
                };
                var end = draft.end orelse start;
                var end_date = end.date;
                if (start.all_day) {
                    // An all-day end is exclusive.
                    end_date = if (draft.end != null) end.date.addDays(-1) else start.date;
                    end = .{ .date = end_date, .minute = 0, .all_day = true };
                }
                if (end_date.days() < start.date.days()) end_date = start.date;
                var end_minute: u16 = end.minute;
                if (!start.all_day and draft.end == null) end_minute = @min(start.minute + 60, 23 * 60 + 59);
                if (!start.all_day and end_date.eql(start.date) and end_minute < start.minute) end_minute = start.minute;
                var remind = draft.remind;
                if (draft.remind_from_end and remind >= 0) {
                    // Counted back from the start: the end is `length` minutes later. A reminder
                    // that then falls after the start cannot be shown as one, so it is dropped.
                    const days: i64 = end_date.days() - start.date.days() + @as(i64, @intFromBool(start.all_day));
                    const length = days * 1440 + @as(i64, end_minute) - @as(i64, start.minute);
                    remind = if (remind - length >= 0) @intCast(remind - length) else -1;
                }
                var more: std.ArrayList(u8) = .empty;
                for (0..draft.extra_n) |xi| {
                    var m: i32 = draft.extra[xi];
                    if (draft.extra_end[xi] and m >= 0) {
                        const days: i64 = end_date.days() - start.date.days() + @as(i64, @intFromBool(start.all_day));
                        const length = days * 1440 + @as(i64, end_minute) - @as(i64, start.minute);
                        m = if (m - length >= 0) @intCast(m - length) else -1;
                    }
                    if (m < 0) continue;
                    if (more.items.len > 0) try more.append(a, ',');
                    try more.print(a, "{d}", .{m});
                }
                const ev: Event = .{
                    .id = "",
                    .remind_more = more.items,
                    .categories = draft.categories,
                    .calendar = draft.calendar,
                    .uid = draft.uid,
                    .title = draft.title,
                    .location = draft.location,
                    .notes = draft.notes,
                    .date = start.date,
                    .end_date = end_date,
                    .all_day = start.all_day,
                    .start = start.minute,
                    .end = end_minute,
                    .repeat = draft.repeat,
                    .color = draft.color,
                    .remind = remind,
                };
                try raws.append(a, .{
                    // Repeats and changed days are matched by UID, so every event needs one.
                    .ev = blk: {
                        var withuid = ev;
                        if (withuid.uid.len == 0) {
                            var db: [16]u8 = undefined;
                            withuid.uid = try std.fmt.allocPrint(a, "{s}-{s}-{d}", .{ ev.title, events.formatDate(&db, ev.date), ev.start });
                        }
                        break :blk withuid;
                    },
                    .draft_rrule = draft.rrule,
                    .exdates = try draft.exdates.toOwnedSlice(a),
                    .written_exdates = try draft.written_exdates.toOwnedSlice(a),
                    .recurrence_id = draft.recurrence_id,
                    .cancelled = draft.cancelled,
                    .start = start,
                });
            }
            continue;
        }
        if (!in_event) continue;

        if (in_alarm) {
            if (std.ascii.eqlIgnoreCase(name, "TRIGGER")) {
                if (parseTrigger(value)) |m| {
                    if (draft.remind < 0) {
                        draft.remind = m;
                        draft.remind_from_end = hasParam(head, "RELATED=END");
                    } else if (draft.extra_n < draft.extra.len) {
                        draft.extra[draft.extra_n] = m;
                        draft.extra_end[draft.extra_n] = hasParam(head, "RELATED=END");
                        draft.extra_n += 1;
                    }
                }
            }
            continue;
        }
        if (std.ascii.eqlIgnoreCase(name, "UID")) {
            draft.uid = try unescape(a, value);
        } else if (std.ascii.eqlIgnoreCase(name, "SUMMARY")) {
            draft.title = try unescape(a, value);
        } else if (std.ascii.eqlIgnoreCase(name, "LOCATION")) {
            draft.location = try unescape(a, value);
        } else if (std.ascii.eqlIgnoreCase(name, "DESCRIPTION")) {
            draft.notes = try unescape(a, value);
        } else if (std.ascii.eqlIgnoreCase(name, "DTSTART")) {
            draft.start = parseStamp(value, zoneOf(head), convert);
        } else if (std.ascii.eqlIgnoreCase(name, "DTEND")) {
            draft.end = parseStamp(value, zoneOf(head), convert);
        } else if (std.ascii.eqlIgnoreCase(name, "DURATION")) {
            draft.duration = parseDuration(value);
        } else if (std.ascii.eqlIgnoreCase(name, "RRULE")) {
            draft.repeat = parseRule(value);
            draft.rrule = try a.dupe(u8, value);
        } else if (std.ascii.eqlIgnoreCase(name, "EXDATE")) {
            var each = std.mem.splitScalar(u8, value, ',');
            while (each.next()) |one| if (draft.exdates.items.len >= max_skipped_days) {
                break;
            } else if (parseStamp(one, zoneOf(head), convert)) |st| {
                try draft.exdates.append(a, st.date.days());
                try draft.written_exdates.append(a, st.written_date.days());
                const is_utc = !st.all_day and one.len > 0 and one[one.len - 1] == 'Z';
                try draft.exdate_utc.append(a, if (is_utc) st.written_date.days() * 1440 + st.written_minute else null);
            };
        } else if (std.ascii.eqlIgnoreCase(name, "RECURRENCE-ID")) {
            if (parseStamp(value, zoneOf(head), convert)) |st| draft.recurrence_id = st;
        } else if (std.ascii.eqlIgnoreCase(name, "STATUS")) {
            draft.cancelled = std.ascii.eqlIgnoreCase(value, "CANCELLED");
        } else if (std.ascii.eqlIgnoreCase(name, "COLOR")) {
            draft.color = events.Color.parse(lower(a, value));
        } else if (std.ascii.eqlIgnoreCase(name, "CATEGORIES")) {
            // Several lines add up; each is a comma list.
            var parts = ListSplit{ .rest = value };
            // Added to in place: a copy of the whole list for every line would be quadratic.
            const joined = &draft.category_list;
            while (parts.next()) |c| {
                if (joined.items.len >= max_categories_bytes) break;
                const word = std.mem.trim(u8, try unescape(a, c), " ");
                if (word.len == 0 or std.mem.indexOfScalar(u8, word, ',') != null) continue;
                if (joined.items.len > 0) try joined.append(a, ',');
                try joined.appendSlice(a, word);
            }
            draft.categories = joined.items;
        } else if (std.ascii.eqlIgnoreCase(name, "X-DKDE-CALENDAR")) {
            draft.calendar = try unescape(a, value);
        }
    }
    const overrides = try Overrides.build(a, raws.items, opts.window != null);
    var truncated = false;
    if (opts.window) |w| {
        truncated = try expandRepeats(a, raws.items, &overrides, w, convert, &result);
    } else truncated = try keepSeries(a, raws.items, &overrides, convert, &result);
    return .{ .arena = arena, .events = try result.toOwnedSlice(a), .truncated = truncated };
}

/// The events as an import stores them: see `Options.window`.
fn keepSeries(a: std.mem.Allocator, raws: []const Raw, overrides: *const Overrides, convert: Converters, result: *std.ArrayList(Event)) !bool {
    for (raws) |r| {
        if (r.cancelled) continue;
        if (result.items.len >= max_events) return true;
        var ev = r.ev;
        var buf: [16]u8 = undefined;
        if (r.recurrence_id) |at| {
            ev.repeat = .none;
            ev.recurrence = try a.dupe(u8, events.formatDate(&buf, at.date));
        } else if (r.draft_rrule.len > 0) {
            // The days of the week are those of the series' own zone: moved along
            // with the first day when local time puts that on another day.
            var text = try shiftRule(a, r.draft_rrule, r.start.date.days() - r.start.written_date.days());
            // An UNTIL in UTC is a moment, and the date alone is inclusive: the last day is the one of
            // the last occurrence that is not after it, on the local clock, as a window works it out.
            if (r.start.zone != null or !r.start.all_day) if (untilMoment(r.draft_rrule)) |moment| {
                const last = @divFloor(convert.to_local(moment) - r.start.minute, 1440);
                text = try withUntilDay(a, text, last);
            };
            const rule = rrule.parse(text);
            if (rule == null or !rule.?.isPlain()) ev.rrule = text;
            // Skipped days: the removed ones, and those a changed or cancelled occurrence stands for.
            var days_out: std.AutoArrayHashMapUnmanaged(i64, void) = .empty;
            for (r.exdates) |day| try days_out.put(a, day, {});
            if (overrides.by_uid.get(r.ev.uid)) |days| for (days.keys()) |day| {
                if (days_out.count() >= max_skipped_days) break;
                try days_out.put(a, day, {});
            };
            var skipped: std.ArrayList(u8) = .empty;
            for (days_out.keys()) |day| try addDay(&skipped, a, day);
            ev.except = skipped.items;
        }
        try result.append(a, ev);
    }
    return false;
}

/// The items of an iCalendar list, split at commas that are not escaped ("a\\,b" is one item).
const ListSplit = struct {
    rest: ?[]const u8,

    fn next(self: *ListSplit) ?[]const u8 {
        const text = self.rest orelse return null;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\') i += 1 else if (text[i] == ',') {
                self.rest = text[i + 1 ..];
                return text[0..i];
            }
        }
        self.rest = null;
        return text;
    }
};

fn addDay(list: *std.ArrayList(u8), a: std.mem.Allocator, day: i64) !void {
    var buf: [16]u8 = undefined;
    const text = events.formatDate(&buf, Date.fromDays(day));
    if (list.items.len > 0) try list.append(a, ',');
    try list.appendSlice(a, text);
}

/// Gives imported events their ids (allocated from `a`): the same file gives the same ids, and a changed
/// occurrence never takes the id of its series.
pub fn assignIds(a: std.mem.Allocator, list: []Event) !void {
    for (list) |*ev| {
        var buf: [32]u8 = undefined;
        const key = if (ev.recurrence.len > 0) try std.fmt.allocPrint(a, "{s}#{s}", .{ ev.uid, ev.recurrence }) else ev.uid;
        ev.id = try a.dupe(u8, idForUid(&buf, key));
    }
}

/// Turns the events read into the ones to show: see `Options.window`.
fn expandRepeats(a: std.mem.Allocator, raws: []const Raw, overrides: *const Overrides, w: Window, convert: Converters, result: *std.ArrayList(Event)) !bool {
    for (raws) |r| {
        if (r.cancelled) continue;
        if (result.items.len >= max_events) return true;
        const span = r.ev.end_date.days() - r.ev.date.days();
        if (r.recurrence_id) |at| {
            // One changed occurrence: its own event, with a UID of its own.
            var ev = r.ev;
            ev.repeat = .none;
            ev.uid = try std.fmt.allocPrint(a, "{s}#{d}", .{ r.ev.uid, at.written_date.days() });
            try result.append(a, ev);
            continue;
        }
        var rule = if (r.draft_rrule.len > 0) rrule.parse(r.draft_rrule) else null;
        const replaced_days = overrides.by_uid.getPtr(r.ev.uid);
        const changed = r.written_exdates.len > 0 or replaced_days != null;
        // A timed series in a zone is worked out on that zone's clock.
        const zone: ?[]const u8 = if (r.start.all_day) null else r.start.zone;
        if (rule == null or (rule.?.isPlain() and !changed and zone == null)) {
            var ev = r.ev;
            // A rule that cannot be worked out: the first occurrence, no others.
            if (rule == null and r.draft_rrule.len > 0) ev.repeat = .none;
            try result.append(a, ev);
            continue;
        }
        // An end given as a moment is compared as one; its day alone may be
        // the day before or after on the series' clock.
        var until_utc: ?i64 = null;
        if (zone != null) if (untilMoment(r.draft_rrule)) |moment| {
            until_utc = moment;
            rule.?.until = Date.fromDays(@divFloor(moment, 1440) + 1);
        };
        // A floating series (no zone) with an UNTIL in UTC: the moment on this computer's clock, so a later
        // occurrence on the same day is out too.
        var until_local: ?i64 = null;
        if (zone == null and !r.start.all_day) if (untilMoment(r.draft_rrule)) |moment| {
            const at = convert.to_local(moment);
            until_local = at;
            rule.?.until = Date.fromDays(@divFloor(at, 1440));
        };
        const first = if (zone != null) r.start.written_date else r.ev.date;
        // How long each occurrence lasts, from the first.
        const length = (r.ev.end_date.days() * 1440 + r.ev.end) - (r.ev.date.days() * 1440 + r.ev.start);
        var days: std.ArrayList(i64) = .empty;
        defer days.deinit(a);
        const margin: i64 = if (zone != null) 2 else 0;
        try rrule.occurrences(a, rule.?, first, w.from.days() - span - margin, w.to.days() + margin, &days);
        var skipped: std.AutoHashMapUnmanaged(i64, void) = .empty;
        defer skipped.deinit(a);
        for (r.written_exdates) |day| try skipped.put(a, day, {});
        for (days.items) |day| {
            if (skipped.contains(day)) continue;
            if (replaced_days) |taken| if (taken.contains(day)) continue;
            if (result.items.len >= max_events) return true;
            if (until_local) |end| if (day * 1440 + r.ev.start > end) continue;
            var ev = r.ev;
            ev.repeat = .none;
            ev.date = Date.fromDays(day);
            ev.end_date = Date.fromDays(day + span);
            if (zone) |name| {
                const utc = convert.utcIn(name, day * 1440 + r.start.written_minute) orelse continue;
                if (until_utc) |end| if (utc > end) continue;
                const start = convert.to_local(utc);
                const end = start + @max(length, 0);
                ev.date = Date.fromDays(@divFloor(start, 1440));
                ev.start = @intCast(@mod(start, 1440));
                ev.end_date = Date.fromDays(@divFloor(end, 1440));
                ev.end = @intCast(@mod(end, 1440));
            }
            ev.uid = try std.fmt.allocPrint(a, "{s}#{d}", .{ r.ev.uid, day });
            try result.append(a, ev);
        }
    }
    return false;
}

/// The moment an UNTIL in UTC names ("UNTIL=20261124T035959Z"), in minutes.
fn untilMoment(rule_text: []const u8) ?i64 {
    var parts = std.mem.splitScalar(u8, rule_text, ';');
    while (parts.next()) |p| {
        if (!std.ascii.startsWithIgnoreCase(p, "UNTIL=")) continue;
        const v = p["UNTIL=".len..];
        if (v.len != 16 or v[8] != 'T' or v[15] != 'Z') return null;
        const y = digits(i32, v[0..4]) orelse return null;
        const mo = digits(u8, v[4..6]) orelse return null;
        const d = digits(u8, v[6..8]) orelse return null;
        const h = digits(u16, v[9..11]) orelse return null;
        const mi = digits(u16, v[11..13]) orelse return null;
        if (mo < 1 or mo > 12 or d < 1 or d > civil.daysInMonth(y, mo)) return null;
        return civil.daysFromCivil(y, mo, d) * 1440 + h * 60 + mi;
    }
    return null;
}

/// `rule_text` with the day of its UNTIL (days since 1970-01-01) replaced, the rest of it kept.
fn withUntilDay(a: std.mem.Allocator, rule_text: []const u8, day: i64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, rule_text, ';');
    while (parts.next()) |p| {
        if (out.items.len > 0) try out.append(a, ';');
        if (std.ascii.startsWithIgnoreCase(p, "UNTIL=") and p.len >= "UNTIL=".len + 8) {
            var buf: [24]u8 = undefined;
            try out.print(a, "UNTIL={s}{s}", .{ dateStamp(&buf, Date.fromDays(day)), p["UNTIL=".len + 8 ..] });
        } else try out.appendSlice(a, p);
    }
    return out.items;
}

/// `rule_text` with its plain weekdays and the day of its UNTIL moved by
/// `days` (-1, 0 or 1). Rules that name days in other ways are left as they are.
fn shiftRule(a: std.mem.Allocator, rule_text: []const u8, days: i64) ![]const u8 {
    if (days == 0) return rule_text;
    const rule = rrule.parse(rule_text) orelse return rule_text;
    if (rule.nth_count != 0 or rule.monthdays != 0 or rule.monthdays_back != 0 or rule.setpos_count != 0 or rule.months != 0) return rule_text;
    const codes = [_][]const u8{ "SU", "MO", "TU", "WE", "TH", "FR", "SA" };
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, rule_text, ';');
    while (parts.next()) |p| {
        if (out.items.len > 0) try out.append(a, ';');
        if (std.ascii.startsWithIgnoreCase(p, "BYDAY=")) {
            try out.appendSlice(a, "BYDAY=");
            var each = std.mem.splitScalar(u8, p["BYDAY=".len..], ',');
            var n: usize = 0;
            while (each.next()) |code| : (n += 1) {
                if (n > 0) try out.append(a, ',');
                const at = for (codes, 0..) |c, i| {
                    if (std.ascii.eqlIgnoreCase(c, code)) break i;
                } else return rule_text;
                try out.appendSlice(a, codes[@intCast(@mod(@as(i64, @intCast(at)) + days, 7))]);
            }
        } else if (std.ascii.startsWithIgnoreCase(p, "UNTIL=") and p.len >= "UNTIL=".len + 8) {
            const v = p["UNTIL=".len..];
            const until = rule.until orelse return rule_text;
            var buf: [24]u8 = undefined;
            try out.print(a, "UNTIL={s}{s}", .{ dateStamp(&buf, Date.fromDays(until.days() + days)), v[8..] });
        } else try out.appendSlice(a, p);
    }
    return out.items;
}

fn lower(a: std.mem.Allocator, text: []const u8) []const u8 {
    const out = a.alloc(u8, text.len) catch return text;
    for (text, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

fn parseRule(value: []const u8) events.Repeat {
    var parts = std.mem.splitScalar(u8, value, ';');
    while (parts.next()) |p| {
        if (!std.ascii.startsWithIgnoreCase(p, "FREQ=")) continue;
        const f = p[5..];
        if (std.ascii.eqlIgnoreCase(f, "DAILY")) return .daily;
        if (std.ascii.eqlIgnoreCase(f, "WEEKLY")) return .weekly;
        if (std.ascii.eqlIgnoreCase(f, "MONTHLY")) return .monthly;
        if (std.ascii.eqlIgnoreCase(f, "YEARLY")) return .yearly;
    }
    return .none;
}

/// A stable event id for an imported UID: the id part of "<id>@dkde", else a
/// hash of the UID, so importing the same file twice finds the same events.
pub fn idForUid(buf: []u8, uid: []const u8) []const u8 {
    if (std.mem.endsWith(u8, uid, uid_suffix)) {
        const head = uid[0 .. uid.len - uid_suffix.len];
        if (head.len > 0 and head.len <= buf.len) {
            var all_hex = true;
            // "i<hex>" is an id made from another program's UID; it comes back as itself too.
            for (head[@intFromBool(head[0] == 'i' and head.len > 1)..]) |c| if (!std.ascii.isHex(c)) {
                all_hex = false;
            };
            if (all_hex) {
                @memcpy(buf[0..head.len], head);
                return buf[0..head.len];
            }
        }
    }
    const h = std.hash.Fnv1a_64.hash(uid);
    return std.fmt.bufPrint(buf, "i{x}", .{h}) catch "i0";
}

// ---- tests -----------------------------------------------------------------------------------

test "write and read back" {
    const a = std.testing.allocator;
    const list = [_]Event{
        .{ .id = "ab12", .title = "Mass, Sunday; \"early\"", .location = "St. Mary's\nMain St", .notes = "Bring the book\\ok", .date = .{ .year = 2026, .month = 11, .day = 1 }, .end_date = .{ .year = 2026, .month = 11, .day = 1 }, .start = 8 * 60 + 30, .end = 9 * 60 + 30, .repeat = .weekly, .color = .purple, .remind = 30 },
        .{ .id = "cd34", .title = "Retreat", .date = .{ .year = 2026, .month = 12, .day = 30 }, .end_date = .{ .year = 2027, .month = 1, .day = 2 }, .all_day = true, .remind = 1440 },
    };
    const text = try write(a, &list, "20261031T120000Z");
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "DTEND;VALUE=DATE:20270103") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "TRIGGER:-P1D") != null);
    var parsed = try parse(a, text, null);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.events.len);
    const e0 = parsed.events[0];
    try std.testing.expectEqualStrings("Mass, Sunday; \"early\"", e0.title);
    try std.testing.expectEqualStrings("St. Mary's\nMain St", e0.location);
    try std.testing.expectEqualStrings("Bring the book\\ok", e0.notes);
    try std.testing.expectEqual(@as(u16, 8 * 60 + 30), e0.start);
    try std.testing.expectEqual(events.Repeat.weekly, e0.repeat);
    try std.testing.expectEqual(events.Color.purple, e0.color);
    try std.testing.expectEqual(@as(i32, 30), e0.remind);
    try std.testing.expectEqualStrings("ab12@dkde", e0.uid);
    const e1 = parsed.events[1];
    try std.testing.expect(e1.all_day);
    try std.testing.expect(e1.end_date.eql(.{ .year = 2027, .month = 1, .day = 2 }));
    try std.testing.expectEqual(@as(i32, 1440), e1.remind);
}

test "long lines fold at 75 bytes and unfold again" {
    const a = std.testing.allocator;
    var long_buf: [160]u8 = undefined;
    for (0..80) |i| @memcpy(long_buf[i * 2 ..][0..2], "é");
    const long: []const u8 = &long_buf;
    const list = [_]Event{.{ .id = "1", .title = long, .date = .{ .year = 2026, .month = 1, .day = 1 }, .end_date = .{ .year = 2026, .month = 1, .day = 1 } }};
    const text = try write(a, &list, "20260101T000000Z");
    defer a.free(text);
    var rows = std.mem.splitSequence(u8, text, "\r\n");
    while (rows.next()) |r| try std.testing.expect(r.len <= 75);
    var parsed = try parse(a, text, null);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(long, parsed.events[0].title);
}

fn plusFiveHours(m: i64) i64 {
    return m + 5 * 60;
}

test "reading what a phone writes" {
    const a = std.testing.allocator;
    const text =
        "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VTIMEZONE\r\nTZID:X\r\nEND:VTIMEZONE\r\n" ++
        "BEGIN:VEVENT\r\nUID:abc-123\r\nDTSTART:20261105T230000Z\r\nDTEND:20261106T003000Z\r\n" ++
        "SUMMARY:Call\r\nRRULE:FREQ=MONTHLY;INTERVAL=2;COUNT=5\r\n" ++
        "BEGIN:VALARM\r\nTRIGGER:-PT1H30M\r\nACTION:DISPLAY\r\nEND:VALARM\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nSUMMARY:No start\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    var parsed = try parse(a, text, plusFiveHours);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.events.len);
    const e = parsed.events[0];
    // 23:00 UTC + 5 h = 04:00 the next day, local.
    try std.testing.expect(e.date.eql(.{ .year = 2026, .month = 11, .day = 6 }));
    try std.testing.expectEqual(@as(u16, 4 * 60), e.start);
    try std.testing.expectEqual(events.Repeat.monthly, e.repeat);
    try std.testing.expectEqual(@as(i32, 90), e.remind);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("ab12", idForUid(&buf, "ab12@dkde"));
    try std.testing.expect(idForUid(&buf, "abc-123").len > 1);
}

test "a feed: counts, removed days, changed days and cancelled events" {
    const a = std.testing.allocator;
    const window: Window = .{ .from = .{ .year = 2026, .month = 1, .day = 1 }, .to = .{ .year = 2027, .month = 12, .day = 31 } };
    const text =
        "BEGIN:VCALENDAR\r\n" ++
        // Tuesdays, four times: Nov 3, 10, 17, 24. The 10th is removed, the 17th is moved to the 18th.
        "BEGIN:VEVENT\r\nUID:series\r\nDTSTART:20261103T100000\r\nDTEND:20261103T110000\r\nSUMMARY:Standup\r\n" ++
        "RRULE:FREQ=WEEKLY;COUNT=4\r\nEXDATE:20261110T100000\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:series\r\nRECURRENCE-ID:20261117T100000\r\nDTSTART:20261118T100000\r\nDTEND:20261118T110000\r\nSUMMARY:Standup (moved)\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:gone\r\nDTSTART;VALUE=DATE:20261105\r\nSUMMARY:Cancelled\r\nSTATUS:CANCELLED\r\nEND:VEVENT\r\n" ++
        // A plain endless rule stays an ordinary repeat.
        "BEGIN:VEVENT\r\nUID:forever\r\nDTSTART;VALUE=DATE:20260101\r\nSUMMARY:Birthday\r\nRRULE:FREQ=YEARLY\r\nEND:VEVENT\r\n" ++
        "END:VCALENDAR\r\n";
    var parsed = try parseWith(a, text, null, .{ .window = window });
    defer parsed.deinit();
    // Standup on Nov 3, Nov 24, the moved one on Nov 18, and the birthday.
    try std.testing.expectEqual(@as(usize, 4), parsed.events.len);
    var standups: usize = 0;
    var forever: ?Event = null;
    for (parsed.events) |e| {
        if (std.mem.startsWith(u8, e.title, "Standup")) {
            standups += 1;
            try std.testing.expectEqual(events.Repeat.none, e.repeat);
            const ok = (e.date.month == 11) and (e.date.day == 3 or e.date.day == 24 or e.date.day == 18);
            try std.testing.expect(ok);
        }
        if (std.mem.eql(u8, e.title, "Birthday")) forever = e;
    }
    try std.testing.expectEqual(@as(usize, 3), standups);
    try std.testing.expectEqual(events.Repeat.yearly, forever.?.repeat);
    // Every expanded event has its own UID, so the ids do not clash.
    for (parsed.events, 0..) |x, i| for (parsed.events[i + 1 ..]) |y| try std.testing.expect(!std.mem.eql(u8, x.uid, y.uid));
}

test "an import keeps a series, its changed day and its removed day, through a write" {
    const a = std.testing.allocator;
    const text =
        "BEGIN:VCALENDAR\r\n" ++
        "BEGIN:VEVENT\r\nUID:series\r\nDTSTART:20261103T100000\r\nDTEND:20261103T110000\r\nSUMMARY:Series\r\n" ++
        "RRULE:FREQ=WEEKLY;COUNT=5\r\nEXDATE:20261110T100000\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:series\r\nRECURRENCE-ID:20261117T100000\r\nDTSTART:20261118T120000\r\nDTEND:20261118T130000\r\nSUMMARY:Moved once\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:series\r\nRECURRENCE-ID:20261124T100000\r\nDTSTART:20261124T100000\r\nSTATUS:CANCELLED\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:gone\r\nDTSTART:20261104T100000\r\nSUMMARY:Cancelled\r\nSTATUS:CANCELLED\r\nEND:VEVENT\r\n" ++
        "END:VCALENDAR\r\n";
    var first = try parse(a, text, null);
    defer first.deinit();
    try assignIds(first.arena.allocator(), first.events);
    // Writing what was read, and reading that, must give the same two events again.
    const written = try write(a, first.events, "20261101T000000Z");
    defer a.free(written);
    var second = try parse(a, written, null);
    defer second.deinit();
    try assignIds(second.arena.allocator(), second.events);
    for ([_][]const Event{ first.events, second.events }) |list| {
        try std.testing.expectEqual(@as(usize, 2), list.len);
        const series = list[0];
        const moved = list[1];
        try std.testing.expectEqualStrings("Series", series.title);
        try std.testing.expectEqual(events.Repeat.weekly, series.repeat);
        try std.testing.expectEqualStrings("FREQ=WEEKLY;COUNT=5", series.rrule);
        try std.testing.expectEqualStrings("Moved once", moved.title);
        try std.testing.expectEqualStrings("2026-11-17", moved.recurrence);
        try std.testing.expect(!std.mem.eql(u8, series.id, moved.id));
        // Of Nov 3, 10, 17, 24 and Dec 1: the 10th and 24th are gone and the 17th has moved.
        const want = [_]struct { u8, u8, bool }{ .{ 11, 3, true }, .{ 11, 10, false }, .{ 11, 17, false }, .{ 11, 24, false }, .{ 12, 1, true }, .{ 12, 8, false } };
        for (want) |w| try std.testing.expectEqual(w[2], events.startsOn(&series, .{ .year = 2026, .month = w[0], .day = w[1] }));
    }
    try std.testing.expect(std.mem.indexOf(u8, written, "RECURRENCE-ID:20261117T100000") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "EXDATE:20261117") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "EXDATE:20261110T100000") != null);
}

test "a floating series ends at an UNTIL in UTC, not at the end of its day" {
    const a = std.testing.allocator;
    const window: Window = .{ .from = .{ .year = 2026, .month = 11, .day = 1 }, .to = .{ .year = 2026, .month = 12, .day = 31 } };
    // 10:00 daily; the rule ends at 00:00 on the 5th, so the last occurrence is the 4th (with an UNTIL at 12:00 the 5th counts).
    const early = "BEGIN:VEVENT\r\nUID:u\r\nSUMMARY:x\r\nDTSTART:20261102T100000\r\nRRULE:FREQ=DAILY;UNTIL=20261105T000000Z\r\nEND:VEVENT\r\n";
    const late = "BEGIN:VEVENT\r\nUID:u\r\nSUMMARY:x\r\nDTSTART:20261102T100000\r\nRRULE:FREQ=DAILY;UNTIL=20261105T120000Z\r\nEND:VEVENT\r\n";
    var one = try parseWith(a, early, null, .{ .window = window });
    defer one.deinit();
    try std.testing.expectEqual(@as(usize, 3), one.events.len);
    var two = try parseWith(a, late, null, .{ .window = window });
    defer two.deinit();
    try std.testing.expectEqual(@as(usize, 4), two.events.len);
    // An import keeps the rule, with the last day the same.
    var kept = try parse(a, early, null);
    defer kept.deinit();
    try std.testing.expect(std.mem.indexOf(u8, kept.events[0].rrule, "UNTIL=20261104") != null);
}

test "ids made here come back from their own UID" {
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("i3fa9", idForUid(&b, "i3fa9@dkde"));
}

test "events without a UID get their own, so two repeats on one day stay apart" {
    const a = std.testing.allocator;
    const window: Window = .{ .from = .{ .year = 2026, .month = 1, .day = 1 }, .to = .{ .year = 2027, .month = 12, .day = 31 } };
    const text =
        "BEGIN:VEVENT\r\nDTSTART:20261103T100000\r\nSUMMARY:Gym\r\nRRULE:FREQ=WEEKLY;COUNT=2\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nDTSTART:20261103T110000\r\nSUMMARY:Class\r\nRRULE:FREQ=WEEKLY;COUNT=2\r\nEND:VEVENT\r\n";
    var parsed = try parseWith(a, text, null, .{ .window = window });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 4), parsed.events.len);
    for (parsed.events, 0..) |x, i| for (parsed.events[i + 1 ..]) |y| try std.testing.expect(!std.mem.eql(u8, x.uid, y.uid));
}

test "calendar data that once ended the program is skipped or read" {
    const a = std.testing.allocator;
    const bad = [_][]const u8{
        "BEGIN:VEVENT\r\nSUMMARY:x\r\nDTSTART:20260101T100000\r\nRRULE:FREQ=YEARLY;INTERVAL=3000000000\r\nEND:VEVENT\r\n",
        "BEGIN:VEVENT\r\nSUMMARY:x\r\nDTSTART:20260101T100000\r\nBEGIN:VALARM\r\nTRIGGER:-P99999999999999999999D\r\nEND:VALARM\r\nEND:VEVENT\r\n",
        "BEGIN:VEVENT\r\nSUMMARY:x\r\nDTSTART:-0010101T100000\r\nEND:VEVENT\r\n",
        "BEGIN:VEVENT\r\nSUMMARY:x\r\nDTSTART:0_010101\r\nEND:VEVENT\r\n",
        "BEGIN:VEVENT\r\nSUMMARY:x\r\nDTSTART:99991231T235900Z\r\nRRULE:FREQ=MONTHLY;INTERVAL=1000\r\nEND:VEVENT\r\n",
    };
    for (bad) |text| {
        var parsed = try parseWith(a, text, null, .{});
        parsed.deinit();
    }
    // Latin-1 in a title comes out as UTF-8.
    var parsed = try parseWith(a, "BEGIN:VEVENT\r\nSUMMARY:caf\xe9\r\nDTSTART:20260101\r\nEND:VEVENT\r\n", null, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("caf\u{fffd}", parsed.events[0].title);
}

test "a small file asking for a million events is cut off" {
    const a = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (0..420) |i| {
        var buf: [256]u8 = undefined;
        try text.appendSlice(a, try std.fmt.bufPrint(&buf, "BEGIN:VEVENT\r\nUID:u{d}\r\nSUMMARY:x\r\nDTSTART:20230101\r\nRRULE:FREQ=DAILY;COUNT=4000\r\nEXDATE:20230105\r\nEND:VEVENT\r\n", .{i}));
    }
    var parsed = try parseWith(a, text.items, null, .{ .window = .{ .from = .{ .year = 2023, .month = 1, .day = 1 }, .to = .{ .year = 2030, .month = 12, .day = 31 } } });
    defer parsed.deinit();
    try std.testing.expect(parsed.truncated);
    try std.testing.expectEqual(@as(usize, max_events), parsed.events.len);
    try std.testing.expect(parsed.arena.queryCapacity() < 128 << 20);
}

/// A stand-in zone five hours ahead of UTC all year.
fn testZone(name: []const u8, wall: i64) ?i64 {
    return if (std.mem.eql(u8, name, "East")) wall - 300 else null;
}

fn fiveAhead(utc: i64) i64 {
    return utc + 300;
}

test "a series keeps the days of its own zone" {
    const a = std.testing.allocator;
    // 23:00 UTC on Tuesdays is 04:00 on Wednesdays five hours east.
    const text = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:u\r\nSUMMARY:s\r\nDTSTART:20261103T230000Z\r\nDTEND:20261104T000000Z\r\nRRULE:FREQ=WEEKLY;BYDAY=TU;COUNT=3\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const window: Window = .{ .from = .{ .year = 2026, .month = 1, .day = 1 }, .to = .{ .year = 2027, .month = 1, .day = 1 } };
    var feed = try parseWith(a, text, fiveAhead, .{ .window = window });
    defer feed.deinit();
    try std.testing.expectEqual(@as(usize, 3), feed.events.len);
    for (feed.events, [_]u8{ 4, 11, 18 }) |ev, day| {
        try std.testing.expectEqual(day, ev.date.day);
        try std.testing.expectEqual(@as(u16, 4 * 60), ev.start);
        try std.testing.expectEqual(@as(u16, 5 * 60), ev.end);
    }
    // Imported, it stays one series, now on Wednesdays.
    var kept = try parse(a, text, fiveAhead);
    defer kept.deinit();
    try std.testing.expectEqualStrings("FREQ=WEEKLY;BYDAY=WE;COUNT=3", kept.events[0].rrule);
    try std.testing.expect(events.startsOn(&kept.events[0], .{ .year = 2026, .month = 11, .day = 11 }));
    try std.testing.expect(!events.startsOn(&kept.events[0], .{ .year = 2026, .month = 11, .day = 10 }));

    // A named zone, with an UNTIL given in UTC whose date is the day before, and a day taken out.
    const named = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:v\r\nSUMMARY:s\r\nDTSTART;TZID=East:20261104T003000\r\nRRULE:FREQ=WEEKLY;UNTIL=20261124T193000Z\r\nEXDATE;TZID=East:20261111T003000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const same = struct {
        fn local(utc: i64) i64 {
            return utc;
        }
    }.local;
    var east = try parseWith(a, named, same, .{ .window = window, .zones = testZone });
    defer east.deinit();
    try std.testing.expectEqual(@as(usize, 3), east.events.len);
    for (east.events, [_]u8{ 3, 17, 24 }) |ev, day| {
        try std.testing.expectEqual(day, ev.date.day);
        try std.testing.expectEqual(@as(u16, 19 * 60 + 30), ev.start);
    }
}

test "an import keeps a UTC UNTIL to the last occurrence that is not after it" {
    const a = std.testing.allocator;
    // UTC+5: Wednesdays at 04:00 from Nov 4. The UNTIL (Nov 24, 19:30 UTC) is Nov 25, 00:30 local, before the 25th's 04:00.
    const text = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:u\r\nSUMMARY:s\r\nDTSTART:20261103T230000Z\r\nRRULE:FREQ=WEEKLY;UNTIL=20261124T193000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    var kept = try parse(a, text, plusFiveHours);
    defer kept.deinit();
    const ev = &kept.events[0];
    try std.testing.expect(events.startsOn(ev, .{ .year = 2026, .month = 11, .day = 18 }));
    try std.testing.expect(!events.startsOn(ev, .{ .year = 2026, .month = 11, .day = 25 }));
    // The same file read through a window gives the same three.
    const window: Window = .{ .from = .{ .year = 2026, .month = 1, .day = 1 }, .to = .{ .year = 2027, .month = 12, .day = 31 } };
    var feed = try parseWith(a, text, plusFiveHours, .{ .window = window });
    defer feed.deinit();
    try std.testing.expectEqual(@as(usize, 3), feed.events.len);
}

test "DURATION gives the end of an event with no DTEND" {
    const a = std.testing.allocator;
    const text = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:t\r\nSUMMARY:t\r\nDTSTART:20261105T100000\r\nDURATION:PT3H\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:d\r\nSUMMARY:d\r\nDTSTART;VALUE=DATE:20261105\r\nDURATION:P3D\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:n\r\nSUMMARY:n\r\nDTSTART:20261105T230000\r\nDURATION:PT2H30M\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:b\r\nSUMMARY:b\r\nDTSTART:20261105T100000\r\nDTEND:20261105T110000\r\nDURATION:PT5H\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    var parsed = try parse(a, text, null);
    defer parsed.deinit();
    const ev = parsed.events;
    try std.testing.expectEqual(@as(u16, 10 * 60), ev[0].start);
    try std.testing.expectEqual(@as(u16, 13 * 60), ev[0].end);
    try std.testing.expect(ev[1].all_day);
    try std.testing.expect(ev[1].end_date.eql(.{ .year = 2026, .month = 11, .day = 7 }));
    try std.testing.expect(ev[2].end_date.eql(.{ .year = 2026, .month = 11, .day = 6 }));
    try std.testing.expectEqual(@as(u16, 90), ev[2].end);
    // A DTEND wins over a DURATION.
    try std.testing.expectEqual(@as(u16, 11 * 60), ev[3].end);
}

test "a huge DURATION is no end, not a crash" {
    const a = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    try text.appendSlice(a, "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:t\r\nSUMMARY:t\r\nDTSTART:20261105T100000\r\nDURATION:P");
    for (0..12_000) |_| try text.appendSlice(a, "10000000W");
    try text.appendSlice(a, "\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:l\r\nSUMMARY:l\r\nDTSTART:99991231T100000\r\nDURATION:P1000000D\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n");
    var parsed = try parse(a, text.items, null);
    defer parsed.deinit();
    // Unreadable, so the event gets the hour of one with no end.
    try std.testing.expectEqual(@as(u16, 11 * 60), parsed.events[0].end);
    try std.testing.expectEqual(@as(i32, 9999), parsed.events[1].end_date.year);
}

test "a reminder relative to the end counts from the end" {
    const a = std.testing.allocator;
    const head = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:r\r\nSUMMARY:r\r\nDTSTART:20261105T100000\r\nDTEND:20261105T110000\r\nBEGIN:VALARM\r\n";
    const tail = "\r\nEND:VALARM\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    // 15 minutes before the end of a 60-minute event is after the start: no reminder to show.
    var after = try parse(a, head ++ "TRIGGER;RELATED=END:-PT15M" ++ tail, null);
    defer after.deinit();
    try std.testing.expectEqual(@as(i32, -1), after.events[0].remind);
    // 90 minutes before the end of a 60-minute event is 30 minutes before the start.
    var before = try parse(a, head ++ "TRIGGER;RELATED=END:-PT1H30M" ++ tail, null);
    defer before.deinit();
    try std.testing.expectEqual(@as(i32, 30), before.events[0].remind);
    // And the usual one still counts from the start.
    var start = try parse(a, head ++ "TRIGGER;RELATED=START:-PT15M" ++ tail, null);
    defer start.deinit();
    try std.testing.expectEqual(@as(i32, 15), start.events[0].remind);
}

test "a rule that cannot be worked out is not made up" {
    const a = std.testing.allocator;
    const text = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:w\r\nSUMMARY:s\r\nDTSTART;VALUE=DATE:20261103\r\nRRULE:FREQ=YEARLY;BYWEEKNO=45\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    var feed = try parseWith(a, text, null, .{ .window = .{ .from = .{ .year = 2026, .month = 1, .day = 1 }, .to = .{ .year = 2030, .month = 1, .day = 1 } } });
    defer feed.deinit();
    try std.testing.expectEqual(@as(usize, 1), feed.events.len);
    try std.testing.expectEqual(events.Repeat.none, feed.events[0].repeat);
}

test "an alarm left open does not swallow the next event, and a time without seconds is a time" {
    const a = std.testing.allocator;
    const text = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:a\r\nSUMMARY:one\r\nDTSTART:20261105T100000\r\nBEGIN:VALARM\r\nTRIGGER:-PT5M\r\nEND:VEVENT\r\n" ++
        "BEGIN:VEVENT\r\nUID:b\r\nSUMMARY:two\r\nDTSTART:20261106T1415\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    var feed = try parse(a, text, null);
    defer feed.deinit();
    try std.testing.expectEqual(@as(usize, 2), feed.events.len);
    try std.testing.expect(!feed.events[1].all_day);
    try std.testing.expectEqual(@as(u16, 14 * 60 + 15), feed.events[1].start);
}

test "categories and the calendar go out and come back" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ev: Event = .{ .id = "k1", .title = "Review", .date = .{ .year = 2026, .month = 12, .day = 30 }, .end_date = .{ .year = 2026, .month = 12, .day = 30 }, .categories = "Client,Urgent, Q4", .calendar = "work" };
    const text = try write(a, &.{ev}, "20261201T000000Z");
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "CATEGORIES:Client,Urgent,Q4") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "X-DKDE-CALENDAR:work") != null);
    var back = try parse(a, text, null);
    defer back.deinit();
    try std.testing.expectEqualStrings("Client,Urgent,Q4", back.events[0].categories);
    try std.testing.expectEqualStrings("work", back.events[0].calendar);
}

test "an event in a named zone is written with its TZID, and a bad name is not" {
    const a = std.testing.allocator;
    var ev: Event = .{ .id = "z", .title = "Call", .date = .{ .year = 2026, .month = 12, .day = 30 }, .end_date = .{ .year = 2026, .month = 12, .day = 30 }, .start = 480, .end = 540, .tz = "Europe/Paris" };
    const text = try write(a, &.{ev}, "20261201T000000Z");
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "DTSTART;TZID=Europe/Paris:20261230T080000") != null);
    ev.tz = "Bad;TZID=x\r\nEND:VEVENT";
    const bad = try write(a, &.{ev}, "20261201T000000Z");
    defer a.free(bad);
    try std.testing.expect(std.mem.indexOf(u8, bad, "TZID") == null);
}

test "an EXDATE in UTC on a series in a zone removes the series' own day" {
    const a = std.testing.allocator;
    // East is five hours ahead: Nov 11, 00:30 there is Nov 10, 19:30 UTC.
    const text = "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:v\r\nSUMMARY:s\r\nDTSTART;TZID=East:20261104T003000\r\nRRULE:FREQ=WEEKLY;COUNT=3\r\nEXDATE:20261110T193000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";
    const window: Window = .{ .from = .{ .year = 2026, .month = 1, .day = 1 }, .to = .{ .year = 2027, .month = 12, .day = 31 } };
    const same = struct {
        fn local(utc: i64) i64 {
            return utc;
        }
    }.local;
    var east = try parseWith(a, text, same, .{ .window = window, .zones = testZone });
    defer east.deinit();
    // Nov 4, 11 and 18 (East), the 11th taken out; shown on the UTC clock the day before.
    try std.testing.expectEqual(@as(usize, 2), east.events.len);
}

test "list, line and duration edge cases" {
    const a = std.testing.allocator;
    // A folded line made of continuation bytes still ends.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const bytes: [300]u8 = @splat(0x80);
    try line(&out, a, &bytes);
    try std.testing.expect(out.items.len > 300);
    // A year before 1 is written as 0000, not a trap.
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("00000101T000000", dateTimeStamp(&buf, .{ .year = -5, .month = 1, .day = 1 }, 0));
    // "PT5" has no unit.
    try std.testing.expect(parseSpan("PT5") == null);
    try std.testing.expect(parseSpan("PT5M") != null);
    // An escaped comma is not a list separator.
    var split = ListSplit{ .rest = "a\\,b,c" };
    try std.testing.expectEqualStrings("a\\,b", split.next().?);
    try std.testing.expectEqualStrings("c", split.next().?);
    try std.testing.expect(split.next() == null);
}

test "a changed occurrence with an unreadable day is not written as a second series" {
    const a = std.testing.allocator;
    const ev: Event = .{ .id = "o", .uid = "s", .title = "Once", .date = .{ .year = 2026, .month = 12, .day = 30 }, .end_date = .{ .year = 2026, .month = 12, .day = 30 }, .recurrence = "garbage" };
    const text = try write(a, &.{ev}, "20261201T000000Z");
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "BEGIN:VEVENT") == null);
}

fn testRule(a: std.mem.Allocator, zone: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, zone, "Europe/Paris")) return a.dupe(u8, "CET-1CEST,M3.5.0,M10.5.0/3") catch null;
    if (std.mem.eql(u8, zone, "America/New_York")) return a.dupe(u8, "EST5EDT,M3.2.0,M11.1.0") catch null;
    if (std.mem.eql(u8, zone, "Asia/Tokyo")) return a.dupe(u8, "JST-9") catch null;
    if (std.mem.eql(u8, zone, "Odd/Zone")) return a.dupe(u8, "XXX-1YYY,J60,J300") catch null;
    return null;
}

test "POSIX rules of the zone database are read" {
    const p = parsePosix("CET-1CEST,M3.5.0,M10.5.0/3").?;
    try std.testing.expectEqual(@as(i32, 3600), p.std_offset);
    try std.testing.expectEqual(@as(i32, 7200), p.dst.?.offset);
    try std.testing.expectEqual(@as(u32, 7200), p.dst.?.start.time);
    try std.testing.expectEqual(@as(u32, 10800), p.dst.?.end.time);
    const b = parsePosix("<-03>3<-02>,M3.5.0/-2,M10.5.0/-1");
    try std.testing.expect(b == null); // a switch before its own midnight is not written
    const half = parsePosix("<+0530>-5:30").?;
    try std.testing.expectEqual(@as(i32, 19800), half.std_offset);
    try std.testing.expect(half.dst == null);
    try std.testing.expect(parsePosix("EST5EDT") == null);
    try std.testing.expect(parsePosix("") == null);
    try std.testing.expect(parsePosix("CET-1CEST,M13.5.0,M10.5.0") == null);
}

test "a zone gets a VTIMEZONE built from its rule, and the file still reads back" {
    const a = std.testing.allocator;
    var evs = [_]Event{
        .{ .id = "p", .title = "Call", .date = .{ .year = 2026, .month = 7, .day = 1 }, .end_date = .{ .year = 2026, .month = 7, .day = 1 }, .start = 480, .end = 540, .tz = "Europe/Paris", .repeat = .weekly },
        .{ .id = "q", .title = "Again", .date = .{ .year = 2026, .month = 12, .day = 30 }, .end_date = .{ .year = 2026, .month = 12, .day = 30 }, .start = 600, .end = 660, .tz = "Europe/Paris" },
        .{ .id = "n", .title = "NY", .date = .{ .year = 2026, .month = 12, .day = 30 }, .end_date = .{ .year = 2026, .month = 12, .day = 30 }, .start = 600, .end = 660, .tz = "America/New_York" },
        .{ .id = "t", .title = "Tokyo", .date = .{ .year = 2026, .month = 12, .day = 30 }, .end_date = .{ .year = 2026, .month = 12, .day = 30 }, .start = 600, .end = 660, .tz = "Asia/Tokyo" },
        .{ .id = "o", .title = "Odd", .date = .{ .year = 2026, .month = 12, .day = 30 }, .end_date = .{ .year = 2026, .month = 12, .day = 30 }, .start = 600, .end = 660, .tz = "Odd/Zone" },
    };
    const text = try writeWith(a, &evs, "20261201T000000Z", testRule);
    defer a.free(text);
    // One VTIMEZONE per zone that has a usable rule (Paris once, though two events use it); the odd one has none.
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, text, "BEGIN:VTIMEZONE"));
    try std.testing.expect(std.mem.indexOf(u8, text, "TZID:Europe/Paris\r\nBEGIN:DAYLIGHT\r\nDTSTART:20260329T020000\r\nTZOFFSETFROM:+0100\r\nTZOFFSETTO:+0200\r\nTZNAME:CEST\r\nRRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=-1SU\r\nEND:DAYLIGHT\r\nBEGIN:STANDARD\r\nDTSTART:20261025T030000\r\nTZOFFSETFROM:+0200\r\nTZOFFSETTO:+0100\r\nTZNAME:CET\r\nRRULE:FREQ=YEARLY;BYMONTH=10;BYDAY=-1SU\r\nEND:STANDARD") != null);
    // New York: second Sunday of March 2026 is the 8th, first Sunday of November the 1st.
    try std.testing.expect(std.mem.indexOf(u8, text, "DTSTART:20260308T020000\r\nTZOFFSETFROM:-0500\r\nTZOFFSETTO:-0400\r\nTZNAME:EDT\r\nRRULE:FREQ=YEARLY;BYMONTH=3;BYDAY=2SU") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "DTSTART:20261101T020000\r\nTZOFFSETFROM:-0400\r\nTZOFFSETTO:-0500") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "TZID:Asia/Tokyo\r\nBEGIN:STANDARD\r\nDTSTART:20260101T000000\r\nTZOFFSETFROM:+0900\r\nTZOFFSETTO:+0900\r\nTZNAME:JST") != null);
    // The event lines are as they were.
    try std.testing.expect(std.mem.indexOf(u8, text, "DTSTART;TZID=Odd/Zone:20261230T100000") != null);
    // Read back (the VTIMEZONE is not an event). Tokyo is nine hours ahead and the local clock is UTC: 10:00 there is 01:00.
    const window: Window = .{ .from = .{ .year = 2026, .month = 1, .day = 1 }, .to = .{ .year = 2027, .month = 12, .day = 31 } };
    const same = struct {
        fn local(utc: i64) i64 {
            return utc;
        }
    }.local;
    var back = try parseWith(a, text, same, .{ .window = window, .zones = fixedZones });
    defer back.deinit();
    var titles: usize = 0;
    for (back.events) |e| {
        if (std.mem.eql(u8, e.title, "Tokyo")) {
            try std.testing.expectEqual(@as(u16, 60), e.start);
            titles += 1;
        }
        try std.testing.expect(std.mem.indexOf(u8, e.title, "TZ") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), titles);
    // Without rules: the TZID alone.
    const bare = try writeWith(a, &evs, "20261201T000000Z", null);
    defer a.free(bare);
    try std.testing.expect(std.mem.indexOf(u8, bare, "VTIMEZONE") == null);
    // A changed occurrence of a series in a zone names its day in that zone.
    var occ = [_]Event{
        .{ .id = "s", .uid = "s", .title = "S", .date = .{ .year = 2026, .month = 7, .day = 1 }, .end_date = .{ .year = 2026, .month = 7, .day = 1 }, .start = 480, .end = 540, .tz = "Europe/Paris", .repeat = .weekly },
        .{ .id = "s2", .uid = "s", .title = "S2", .date = .{ .year = 2026, .month = 7, .day = 8 }, .end_date = .{ .year = 2026, .month = 7, .day = 8 }, .start = 600, .end = 660, .tz = "Europe/Paris", .recurrence = "2026-07-08" },
    };
    const o = try writeWith(a, &occ, "20261201T000000Z", testRule);
    defer a.free(o);
    try std.testing.expect(std.mem.indexOf(u8, o, "RECURRENCE-ID;TZID=Europe/Paris:20260708T080000") != null);
}

fn fixedZones(name: []const u8, wall: i64) ?i64 {
    // Tokyo is nine hours ahead all year; the other test zones are left unknown.
    return if (std.mem.eql(u8, name, "Asia/Tokyo")) wall - 540 else null;
}
