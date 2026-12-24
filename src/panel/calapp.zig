// SPDX-License-Identifier: GPL-2.0-or-later
//! Opening the default calendar program on a day (from the clock's calendar). Programs differ in whether they can
//! be told a day, so what is known is listed; any other program is simply started.

const std = @import("std");

/// Whether a program's own list of file types names calendar files. A program the system offers only because
/// a calendar file is a kind of text does not.
pub fn claimsCalendars(types: ?[*]const ?[*:0]const u8) bool {
    const list = types orelse return false;
    var i: usize = 0;
    while (list[i]) |t| : (i += 1) {
        if (std.mem.eql(u8, std.mem.span(t), "text/calendar")) return true;
    }
    return false;
}

/// Whether `command` can tell the program `exe` which day to show.
pub fn takesDate(exe: []const u8) bool {
    const name = std.fs.path.basename(exe);
    return std.mem.eql(u8, name, "dkde-calendar") or std.mem.eql(u8, name, "gnome-calendar");
}

/// "2026-12-25". Empty for a date that is not a real calendar day.
pub fn isoDate(buf: []u8, year: i32, month: u32, day: u32) []const u8 {
    if (year < 1 or year > 9999 or month < 1 or month > 12 or day < 1 or day > 31) return "";
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(year)), month, day }) catch "";
}

/// The command line that opens program `exe` (a name or a path) on `iso`. Slices point into the arguments.
pub fn command(out: *[4][]const u8, exe: []const u8, iso: []const u8) []const []const u8 {
    out[0] = exe;
    if (iso.len == 10 and takesDate(exe)) {
        out[1] = "--date";
        out[2] = iso;
        return out[0..3];
    }
    return out[0..1];
}

test "known programs are given the day; others are only started" {
    var out: [4][]const u8 = undefined;
    const a = command(&out, "dkde-calendar", "2026-12-25");
    try std.testing.expectEqual(@as(usize, 3), a.len);
    try std.testing.expectEqualStrings("--date", a[1]);
    try std.testing.expectEqualStrings("2026-12-25", a[2]);
    const b = command(&out, "/usr/bin/gnome-calendar", "2026-12-25");
    try std.testing.expectEqual(@as(usize, 3), b.len);
    const c = command(&out, "korganizer", "2026-12-25");
    try std.testing.expectEqual(@as(usize, 1), c.len);
    try std.testing.expectEqual(@as(usize, 1), command(&out, "dkde-calendar", "").len);
}

test "only a program that names calendar files is taken" {
    const editor = [_:null]?[*:0]const u8{"text/plain"};
    const calendar = [_:null]?[*:0]const u8{ "x-scheme-handler/webcal", "text/calendar" };
    try std.testing.expect(!claimsCalendars(&editor));
    try std.testing.expect(claimsCalendars(&calendar));
    try std.testing.expect(!claimsCalendars(null));
}

test "iso dates" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("2026-01-05", isoDate(&buf, 2026, 1, 5));
    try std.testing.expectEqualStrings("", isoDate(&buf, 2026, 13, 5));
    try std.testing.expectEqualStrings("", isoDate(&buf, 0, 1, 1));
}

test "fuzz: command never returns more than four arguments or none" {
    try std.testing.fuzz({}, fuzzOne, .{ .corpus = &.{ "dkde-calendar", "/x/gnome-calendar", "" } });
}

fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [64]u8 = undefined;
    const n = smith.slice(&buf);
    var out: [4][]const u8 = undefined;
    const got = command(&out, buf[0..n], "2026-01-01");
    try std.testing.expect(got.len >= 1 and got.len <= 3);
    try std.testing.expectEqualStrings(buf[0..n], got[0]);
}
