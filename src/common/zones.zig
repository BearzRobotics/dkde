// SPDX-License-Identifier: GPL-2.0-or-later
//! Named time zones, from GLib: what a calendar's TZID means. Not part of the
//! Windows build, which takes such times as local.
//!
//! A time is "wall minutes": days since 1970-01-01 * 1440 + minute of day.

const std = @import("std");
const glib = @import("glib2");
const civil = @import("civil.zig");

/// The zone a TZID names, or null for one GLib does not know. Some programs
/// put a path before the name ("/mozilla.org/.../America/New_York").
fn open(name: []const u8) ?*glib.TimeZone {
    var wanted = std.mem.trim(u8, name, "\" ");
    if (wanted.len > 0 and wanted[0] == '/') {
        // The last two parts: "America/New_York".
        const last = std.mem.lastIndexOfScalar(u8, wanted, '/').?;
        const before = std.mem.lastIndexOfScalar(u8, wanted[0..last], '/') orelse return null;
        wanted = wanted[before + 1 ..];
    }
    // A zone name is letters, digits and a few signs; "..", or anything else, would make GLib read some
    // other file as a zone.
    if (wanted.len == 0 or std.mem.indexOf(u8, wanted, "..") != null) return null;
    for (wanted) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '+' or c == '-' or c == '/' or c == ':' or c == ' ')) return null;
    }
    var buf: [128]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{wanted}, 0) catch return null;
    return glib.TimeZone.newIdentifier(z);
}

/// The UTC time of the wall-clock time `wall` in zone `name`.
pub fn toUtc(name: []const u8, wall: i64) ?i64 {
    const zone = open(name) orelse return null;
    defer zone.unref();
    const day = @divFloor(wall, 1440);
    const minute = @mod(wall, 1440);
    const date = civil.civilFromDays(day);
    const moment = glib.DateTime.new(zone, date.year, date.month, date.day, @intCast(@divFloor(minute, 60)), @intCast(@mod(minute, 60)), 0) orelse return null;
    defer moment.unref();
    return @divFloor(moment.toUnix(), 60);
}

/// The wall-clock time in zone `name` at the UTC time `utc`.
pub fn fromUtc(name: []const u8, utc: i64) ?i64 {
    const zone = open(name) orelse return null;
    defer zone.unref();
    const at = glib.DateTime.newFromUnixUtc(utc * 60) orelse return null;
    defer at.unref();
    const there = at.toTimezone(zone) orelse return null;
    defer there.unref();
    const days = civil.daysFromCivil(there.getYear(), @intCast(there.getMonth()), @intCast(there.getDayOfMonth()));
    return days * 1440 + there.getHour() * 60 + there.getMinute();
}

test "named zones, across daylight saving" {
    const day = civil.daysFromCivil;
    // New York is five hours behind in January and four in July.
    const winter = toUtc("America/New_York", day(2027, 1, 15) * 1440 + 9 * 60) orelse return error.SkipZigTest;
    try std.testing.expectEqual(day(2027, 1, 15) * 1440 + 14 * 60, winter);
    try std.testing.expectEqual(day(2027, 7, 15) * 1440 + 13 * 60, toUtc("/mozilla.org/1/America/New_York", day(2027, 7, 15) * 1440 + 9 * 60).?);
    try std.testing.expectEqual(day(2027, 7, 15) * 1440 + 9 * 60, fromUtc("America/New_York", day(2027, 7, 15) * 1440 + 13 * 60).?);
    try std.testing.expectEqual(@as(?i64, null), toUtc("Eastern Standard Time", 0));
}
