// SPDX-License-Identifier: GPL-2.0-or-later
//! Named time zones, from GLib: what a calendar's TZID means. Not part of the
//! Windows build, which takes such times as local.
//!
//! A time is "wall minutes": days since 1970-01-01 * 1440 + minute of day.

const std = @import("std");
const glib = @import("glib2");
const civil = @import("civil.zig");
const fsio = @import("fsio.zig");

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

/// The wall-clock time `wall` in zone `name`, as the wall-clock time on this computer's own clock. Null when the
/// zone is not known.
pub fn wallToLocal(name: []const u8, wall: i64) ?i64 {
    const utc = toUtc(name, wall) orelse return null;
    const at = glib.DateTime.newFromUnixUtc(utc * 60) orelse return null;
    defer at.unref();
    const local = at.toLocal() orelse return null;
    defer local.unref();
    const days = civil.daysFromCivil(local.getYear(), @intCast(local.getMonth()), @intCast(local.getDayOfMonth()));
    return days * 1440 + local.getHour() * 60 + local.getMinute();
}

/// Whether `name` is a zone GLib knows.
pub fn known(name: []const u8) bool {
    const zone = open(name) orelse return false;
    zone.unref();
    return true;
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

test "wallToLocal with the real zone database" {
    if (!known("Asia/Tokyo")) return error.SkipZigTest;
    const day = civil.daysFromCivil(2026, 12, 23);
    const local = wallToLocal("Asia/Tokyo", day * 1440 + 23 * 60) orelse return error.TestUnexpectedResult;
    // Whatever this computer's zone is, it is the same instant as 14:00 UTC.
    const utc = toUtc("Asia/Tokyo", day * 1440 + 23 * 60).?;
    try std.testing.expectEqual(day * 1440 + 14 * 60, utc);
    _ = local;
}

/// The POSIX TZ rule of zone `name` ("CET-1CEST,M3.5.0,M10.5.0/3"), as the footer of its TZif file in the system's
/// zone database (RFC 9636 section 3.3), or null when there is no such file or no footer. Copied into `a`.
/// `name` must already be a plain zone name (letters, digits, `/ _ + -`), so it cannot leave the folder.
pub fn posixRule(a: std.mem.Allocator, name: []const u8) ?[]const u8 {
    if (name.len == 0 or std.mem.indexOf(u8, name, "..") != null) return null;
    var path_buf: [256]u8 = undefined;
    const dir = std.c.getenv("TZDIR");
    const base: []const u8 = if (dir) |d| std.mem.span(d) else "/usr/share/zoneinfo";
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ base, name }) catch return null;
    const data = (fsio.readFile(a, path, 1 << 20) catch return null) orelse return null;
    defer a.free(data);
    return footer(a, data);
}

/// The footer line of the bytes of a TZif file of version 2 or later.
fn footer(a: std.mem.Allocator, data: []const u8) ?[]const u8 {
    if (data.len < 6 or !std.mem.eql(u8, data[0..4], "TZif") or data[4] < '2') return null;
    var end = data.len;
    if (data[end - 1] != '\n') return null;
    end -= 1;
    const start = (std.mem.lastIndexOfScalar(u8, data[0..end], '\n') orelse return null) + 1;
    const text = data[start..end];
    if (text.len == 0) return null;
    return a.dupe(u8, text) catch null;
}

test "the footer of a TZif file" {
    const a = std.testing.allocator;
    const got = footer(a, "TZif2\x00\x00binary\n" ++ "CET-1CEST,M3.5.0,M10.5.0/3\n").?;
    defer a.free(got);
    try std.testing.expectEqualStrings("CET-1CEST,M3.5.0,M10.5.0/3", got);
    try std.testing.expect(footer(a, "TZif2\x00binary\n\n") == null);
    try std.testing.expect(footer(a, "TZif\x00\x00\x00\n") == null);
}
