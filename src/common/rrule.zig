// SPDX-License-Identifier: GPL-2.0-or-later
//! Recurrence rules (RFC 5545 section 3.3.10) for subscribed calendars.
//!
//! An event in dkde repeats forever (daily, weekly, monthly, yearly). A feed
//! from another service often says more: "every other week on Tuesday and
//! Thursday, ten times", "until March". This module reads the rule and lists
//! the days it falls on, so the feed loader can store each one as its own
//! event instead of repeating forever and being wrong.
//!
//! Supported: FREQ=DAILY|WEEKLY|MONTHLY|YEARLY with INTERVAL, COUNT, UNTIL,
//! WKST, BYDAY (with numbers such as 2TU and -1FR where the repeat is monthly
//! or yearly), BYMONTHDAY, BYMONTH and BYSETPOS. Anything else (BYWEEKNO,
//! BYYEARDAY, times of day, shorter frequencies) makes `parse` return null; the
//! callers then show the first occurrence only, rather than invent dates.

const std = @import("std");
const civil = @import("civil.zig");

const Date = civil.Date;

pub const Freq = enum { daily, weekly, monthly, yearly };

const max_interval = 1000;

/// "2TU" is the second Tuesday, "-1FR" the last Friday; `nth` 0 is every one.
pub const WeekdayNth = struct { nth: i8 = 0, weekday: u3 = 0 };

pub const Rule = struct {
    freq: Freq,
    interval: u32 = 1,
    /// Total number of occurrences, counting from the first.
    count: ?u32 = null,
    /// Last day an occurrence may fall on.
    until: ?Date = null,
    /// BYDAY without numbers: bit n is set for weekday n (0 = Sunday ... 6 = Saturday).
    byday: u8 = 0,
    /// BYDAY with numbers.
    nth: [14]WeekdayNth = @splat(.{}),
    nth_count: u8 = 0,
    /// BYMONTHDAY: bit d-1 is day d; in `monthdays_back`, bit 0 is the last day.
    monthdays: u31 = 0,
    monthdays_back: u31 = 0,
    /// BYMONTH: bit m-1 is month m.
    months: u12 = 0,
    /// BYSETPOS: which of each period's days are meant; negative from the end.
    setpos: [8]i16 = @splat(0),
    setpos_count: u8 = 0,
    /// The weekday a week starts on.
    wkst: u3 = 1,

    /// True when the rule is only FREQ (INTERVAL 1) with no end: dkde's own
    /// forever-repeat says the same thing, so no expansion is needed.
    pub fn isPlain(self: Rule) bool {
        return self.interval == 1 and self.count == null and self.until == null and self.byday == 0 and
            self.nth_count == 0 and self.monthdays == 0 and self.monthdays_back == 0 and
            self.months == 0 and self.setpos_count == 0;
    }
};

/// The rule as an RRULE value ("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH;COUNT=10"), the text `parse` reads back to the
/// same rule. Written into `buf` (empty if it does not fit: 400 bytes is room for any rule).
pub fn format(buf: []u8, rule: Rule) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    formatInto(&w, rule) catch return "";
    return w.buffered();
}

const day_codes = [_][]const u8{ "SU", "MO", "TU", "WE", "TH", "FR", "SA" };

fn formatInto(w: *std.Io.Writer, rule: Rule) std.Io.Writer.Error!void {
    try w.print("FREQ={s}", .{switch (rule.freq) {
        .daily => "DAILY",
        .weekly => "WEEKLY",
        .monthly => "MONTHLY",
        .yearly => "YEARLY",
    }});
    if (rule.interval != 1) try w.print(";INTERVAL={d}", .{rule.interval});
    if (rule.count) |n| try w.print(";COUNT={d}", .{n});
    if (rule.until) |u| try w.print(";UNTIL={d:0>4}{d:0>2}{d:0>2}", .{ @as(u32, @intCast(@max(u.year, 0))), u.month, u.day });
    if (rule.byday != 0 or rule.nth_count != 0) {
        try w.writeAll(";BYDAY=");
        var first = true;
        for (0..7) |d| if (rule.byday & (@as(u8, 1) << @intCast(d)) != 0) {
            if (!first) try w.writeAll(",");
            first = false;
            try w.writeAll(day_codes[d]);
        };
        for (rule.nth[0..rule.nth_count]) |n| {
            if (!first) try w.writeAll(",");
            first = false;
            try w.print("{d}{s}", .{ n.nth, day_codes[n.weekday] });
        }
    }
    if (rule.monthdays != 0 or rule.monthdays_back != 0) {
        try w.writeAll(";BYMONTHDAY=");
        var first = true;
        for (0..31) |d| if (rule.monthdays & (@as(u31, 1) << @intCast(d)) != 0) {
            if (!first) try w.writeAll(",");
            first = false;
            try w.print("{d}", .{d + 1});
        };
        for (0..31) |d| if (rule.monthdays_back & (@as(u31, 1) << @intCast(d)) != 0) {
            if (!first) try w.writeAll(",");
            first = false;
            try w.print("-{d}", .{d + 1});
        };
    }
    if (rule.months != 0) {
        try w.writeAll(";BYMONTH=");
        var first = true;
        for (0..12) |m| if (rule.months & (@as(u12, 1) << @intCast(m)) != 0) {
            if (!first) try w.writeAll(",");
            first = false;
            try w.print("{d}", .{m + 1});
        };
    }
    if (rule.setpos_count != 0) {
        try w.writeAll(";BYSETPOS=");
        for (rule.setpos[0..rule.setpos_count], 0..) |p, i| {
            if (i > 0) try w.writeAll(",");
            try w.print("{d}", .{p});
        }
    }
    if (rule.wkst != 1) try w.print(";WKST={s}", .{day_codes[rule.wkst]});
}

/// The most occurrences one rule may produce, so a daily rule with no end
/// cannot fill the memory.
pub const max_occurrences = 4000;

fn parseUntil(text: []const u8) ?Date {
    if (text.len < 8) return null;
    const y = std.fmt.parseInt(i32, text[0..4], 10) catch return null;
    const m = std.fmt.parseInt(u8, text[4..6], 10) catch return null;
    const d = std.fmt.parseInt(u8, text[6..8], 10) catch return null;
    if (m < 1 or m > 12 or d < 1 or d > civil.daysInMonth(y, m)) return null;
    return .{ .year = y, .month = m, .day = d };
}

fn weekdayNumber(code: []const u8) ?u3 {
    const names = [_][]const u8{ "SU", "MO", "TU", "WE", "TH", "FR", "SA" };
    for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(code, n)) return @intCast(i);
    return null;
}

/// Reads the value of an RRULE line ("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH").
/// Null when the rule has no FREQ or uses a part this module does not handle.
pub fn parse(value: []const u8) ?Rule {
    var rule: Rule = .{ .freq = .daily };
    var have_freq = false;
    var parts = std.mem.splitScalar(u8, value, ';');
    while (parts.next()) |p| {
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
        const key = p[0..eq];
        const val = p[eq + 1 ..];
        var items = std.mem.splitScalar(u8, val, ',');
        if (std.ascii.eqlIgnoreCase(key, "FREQ")) {
            if (std.ascii.eqlIgnoreCase(val, "DAILY")) rule.freq = .daily else if (std.ascii.eqlIgnoreCase(val, "WEEKLY")) rule.freq = .weekly else if (std.ascii.eqlIgnoreCase(val, "MONTHLY")) rule.freq = .monthly else if (std.ascii.eqlIgnoreCase(val, "YEARLY")) rule.freq = .yearly else return null;
            have_freq = true;
        } else if (std.ascii.eqlIgnoreCase(key, "INTERVAL")) {
            rule.interval = std.fmt.parseInt(u32, val, 10) catch return null;
            // Far more than any calendar means, and little enough that dates
            // computed from it stay numbers.
            if (rule.interval == 0 or rule.interval > max_interval) return null;
        } else if (std.ascii.eqlIgnoreCase(key, "COUNT")) {
            rule.count = std.fmt.parseInt(u32, val, 10) catch return null;
            if (rule.count.? == 0) return null; // RFC 5545: COUNT is a positive number
        } else if (std.ascii.eqlIgnoreCase(key, "UNTIL")) {
            rule.until = parseUntil(val) orelse return null;
        } else if (std.ascii.eqlIgnoreCase(key, "BYDAY")) {
            while (items.next()) |d| {
                if (d.len < 2) return null;
                const weekday = weekdayNumber(d[d.len - 2 ..]) orelse return null;
                const number = d[0 .. d.len - 2];
                if (number.len == 0) {
                    rule.byday |= @as(u8, 1) << weekday;
                    continue;
                }
                const n = std.fmt.parseInt(i8, number, 10) catch return null;
                if (n == 0 or n > 53 or n < -53 or rule.nth_count == rule.nth.len) return null;
                rule.nth[rule.nth_count] = .{ .nth = n, .weekday = weekday };
                rule.nth_count += 1;
            }
        } else if (std.ascii.eqlIgnoreCase(key, "BYMONTHDAY")) {
            while (items.next()) |d| {
                const n = std.fmt.parseInt(i8, d, 10) catch return null;
                if (n == 0 or n > 31 or n < -31) return null;
                if (n > 0) rule.monthdays |= @as(u31, 1) << @intCast(n - 1) else rule.monthdays_back |= @as(u31, 1) << @intCast(-n - 1);
            }
        } else if (std.ascii.eqlIgnoreCase(key, "BYMONTH")) {
            while (items.next()) |d| {
                const n = std.fmt.parseInt(u8, d, 10) catch return null;
                if (n < 1 or n > 12) return null;
                rule.months |= @as(u12, 1) << @intCast(n - 1);
            }
        } else if (std.ascii.eqlIgnoreCase(key, "BYSETPOS")) {
            while (items.next()) |d| {
                const n = std.fmt.parseInt(i16, d, 10) catch return null;
                if (n == 0 or n > 366 or n < -366 or rule.setpos_count == rule.setpos.len) return null;
                rule.setpos[rule.setpos_count] = n;
                rule.setpos_count += 1;
            }
        } else if (std.ascii.eqlIgnoreCase(key, "WKST")) {
            rule.wkst = weekdayNumber(val) orelse return null;
        } else return null;
    }
    if (!have_freq) return null;
    // Numbered weekdays count within a month or a year.
    if (rule.nth_count > 0 and rule.freq != .monthly and rule.freq != .yearly) return null;
    // The RFC gives weekly rules no days of the month.
    if (rule.freq == .weekly and (rule.monthdays != 0 or rule.monthdays_back != 0)) return null;
    return rule;
}

/// The days of one period of a rule, in order.
const Period = struct {
    days: [372]i64 = undefined,
    len: usize = 0,

    fn add(self: *Period, day: i64) void {
        if (self.len < self.days.len) {
            self.days[self.len] = day;
            self.len += 1;
        }
    }
};

fn hasMonth(rule: Rule, month: u8) bool {
    return rule.months == 0 or rule.months & (@as(u12, 1) << @intCast(month - 1)) != 0;
}

/// Whether BYMONTHDAY lets day `day` of a month of `length` days through.
fn hasMonthDay(rule: Rule, day: u8, length: u8) bool {
    if (rule.monthdays == 0 and rule.monthdays_back == 0) return true;
    return rule.monthdays & (@as(u31, 1) << @intCast(day - 1)) != 0 or
        rule.monthdays_back & (@as(u31, 1) << @intCast(length - day)) != 0;
}

/// Whether BYDAY lets `day` through, where numbers count within [from, to].
fn hasWeekday(rule: Rule, day: i64, from: i64, to: i64) bool {
    if (rule.byday == 0 and rule.nth_count == 0) return true;
    const weekday: u3 = @intCast(civil.weekdayOfDays(day));
    if (rule.byday & (@as(u8, 1) << weekday) != 0) return true;
    for (rule.nth[0..rule.nth_count]) |want| {
        if (want.weekday != weekday) continue;
        const n: i64 = if (want.nth > 0) @divFloor(day - from, 7) + 1 else -(@divFloor(to - day, 7) + 1);
        if (n == want.nth) return true;
    }
    return false;
}

/// The days a month contributes. `scope` is what BYDAY numbers count within:
/// the month, or for some yearly rules the whole year.
fn addMonth(period: *Period, rule: Rule, first: Date, year: i32, month: u8, scope: ?[2]i64) void {
    const length: u8 = civil.daysInMonth(year, month);
    const start = civil.daysFromCivil(year, month, 1);
    const within = scope orelse [2]i64{ start, start + length - 1 };
    const by_weekday = rule.byday != 0 or rule.nth_count != 0;
    const by_monthday = rule.monthdays != 0 or rule.monthdays_back != 0;
    if (!by_weekday and !by_monthday) {
        // The first day's day of the month; a month too short is skipped.
        if (first.day <= length) period.add(start + first.day - 1);
        return;
    }
    var day: u8 = 1;
    while (day <= length) : (day += 1) {
        const n = start + day - 1;
        if (hasMonthDay(rule, day, length) and hasWeekday(rule, n, within[0], within[1])) period.add(n);
    }
}

/// Keeps only the positions BYSETPOS names.
fn applySetPos(rule: Rule, period: *Period) void {
    if (rule.setpos_count == 0) return;
    var kept: Period = .{};
    const n: i64 = @intCast(period.len);
    for (period.days[0..period.len], 0..) |day, i| {
        for (rule.setpos[0..rule.setpos_count]) |pos| {
            const want: i64 = if (pos > 0) pos - 1 else n + pos;
            if (want == @as(i64, @intCast(i))) {
                kept.add(day);
                break;
            }
        }
    }
    period.* = kept;
}

/// Whether the rule has an occurrence on day `day` (days since 1970-01-01).
pub fn fallsOn(rule: Rule, first: Date, day: i64) bool {
    var memory: [256]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    var out: std.ArrayList(i64) = .empty;
    occurrences(fixed.allocator(), rule, first, day, day, &out) catch return false;
    return out.items.len > 0;
}

/// How many more periods all rules together may be stepped through before expanding stops. A feed sets it
/// before it reads its events, so rules that match nothing (every 30 February since 1900) cannot add up to
/// minutes of work; the limit is far above what real calendars need. Per thread.
pub threadlocal var budget: i64 = std.math.maxInt(i64);

/// Appends to `out` the days (days since 1970-01-01) on which the rule falls,
/// starting at `first`, that lie in [from, to]. COUNT counts from `first`, so
/// occurrences before `from` are counted but not listed.
pub fn occurrences(
    a: std.mem.Allocator,
    rule: Rule,
    first: Date,
    from: i64,
    to: i64,
    out: *std.ArrayList(i64),
) !void {
    const start = first.days();
    var seen: u32 = 0; // occurrences so far, listed or not
    var listed: usize = 0;
    const last: i64 = if (rule.until) |u| @min(u.days(), to) else to;
    // The start of the week that holds the first day.
    const week_start = start - @mod(@as(i64, civil.weekdayOfDays(start)) - rule.wkst, 7);

    var k: i64 = 0;
    while (k < 100_000) : (k += 1) {
        budget -= 1;
        if (budget < 0) return;
        var period: Period = .{};
        // The first day the period could hold: past `last`, the rule is done.
        var earliest: i64 = undefined;
        switch (rule.freq) {
            .daily => {
                const day = start + k * rule.interval;
                earliest = day;
                const date = Date.fromDays(day);
                if (hasMonth(rule, date.month) and hasMonthDay(rule, date.day, civil.daysInMonth(date.year, date.month)) and hasWeekday(rule, day, day, day)) period.add(day);
            },
            .weekly => {
                const week = week_start + 7 * k * rule.interval;
                earliest = week;
                const mask: u8 = if (rule.byday != 0) rule.byday else @as(u8, 1) << @intCast(first.weekday());
                var off: i64 = 0;
                while (off < 7) : (off += 1) {
                    const day = week + off;
                    if (mask & (@as(u8, 1) << @intCast(civil.weekdayOfDays(day))) != 0 and hasMonth(rule, Date.fromDays(day).month)) period.add(day);
                }
            },
            .monthly => {
                const months = @as(i64, first.month - 1) + k * rule.interval;
                const year: i32 = first.year + @as(i32, @intCast(@divFloor(months, 12)));
                const month: u8 = @intCast(@mod(months, 12) + 1);
                if (year > 9999) return; // stops runaway rules
                earliest = civil.daysFromCivil(year, month, 1);
                if (hasMonth(rule, month)) addMonth(&period, rule, first, year, month, null);
            },
            .yearly => {
                const year: i32 = first.year + @as(i32, @intCast(k * rule.interval));
                if (year > 9999) return; // past the years a date may have (a long interval skips 400 years at once)
                earliest = civil.daysFromCivil(year, 1, 1);
                const by_monthday = rule.monthdays != 0 or rule.monthdays_back != 0;
                const by_weekday = rule.byday != 0 or rule.nth_count != 0;
                if (rule.months == 0 and !by_monthday and !by_weekday) {
                    if (first.month != 2 or first.day != 29 or civil.isLeap(year)) period.add(civil.daysFromCivil(year, first.month, first.day));
                } else {
                    // Without BYMONTH, BYDAY numbers count through the year.
                    const scope: ?[2]i64 = if (rule.months == 0 and by_weekday) .{ earliest, civil.daysFromCivil(year, 12, 31) } else null;
                    var month: u8 = 1;
                    while (month <= 12) : (month += 1) {
                        if (hasMonth(rule, month)) addMonth(&period, rule, first, year, month, scope);
                    }
                }
            },
        }
        if (earliest > last) return;
        applySetPos(rule, &period);
        for (period.days[0..period.len]) |day| {
            if (day < start) continue;
            if (rule.count) |c| if (seen >= c) return;
            if (day > last) return;
            seen += 1;
            if (day >= from) {
                try out.append(a, day);
                listed += 1;
                if (listed >= max_occurrences) return;
            }
        }
    }
}

// ---- tests -----------------------------------------------------------------------------------

const testing = std.testing;

fn dn(y: i32, m: u8, day: u8) i64 {
    return civil.daysFromCivil(y, m, day);
}

test "parse: what is supported and what is not" {
    const r = parse("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH;COUNT=10").?;
    try testing.expectEqual(Freq.weekly, r.freq);
    try testing.expectEqual(@as(u32, 2), r.interval);
    try testing.expectEqual(@as(?u32, 10), r.count);
    try testing.expectEqual(@as(u8, 0b0010100), r.byday);
    try testing.expect(!r.isPlain());
    try testing.expect(parse("FREQ=DAILY").?.isPlain());
    try testing.expectEqual(@as(?Date, .{ .year = 2026, .month = 3, .day = 1 }), parse("FREQ=DAILY;UNTIL=20260301T000000Z").?.until);
    try testing.expectEqual(@as(u8, 1), parse("FREQ=MONTHLY;BYDAY=2TU").?.nth_count);
    try testing.expect(!parse("FREQ=MONTHLY;BYMONTHDAY=15").?.isPlain());
    try testing.expect(parse("FREQ=WEEKLY;BYDAY=2TU") == null);
    try testing.expect(parse("FREQ=YEARLY;BYWEEKNO=20") == null);
    try testing.expect(parse("FREQ=YEARLY;BYYEARDAY=1") == null);
    try testing.expect(parse("FREQ=MONTHLY;BYDAY=0MO") == null);
    try testing.expect(parse("FREQ=MONTHLY;BYMONTHDAY=32") == null);
    try testing.expect(parse("INTERVAL=2") == null);
    try testing.expect(parse("FREQ=SECONDLY") == null);
    try testing.expect(parse("FREQ=DAILY;INTERVAL=0") == null);
}

test "daily with a count and an interval" {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    try occurrences(testing.allocator, parse("FREQ=DAILY;INTERVAL=3;COUNT=4").?, .{ .year = 2026, .month = 11, .day = 1 }, 0, dn(2030, 1, 1), &out);
    try testing.expectEqualSlices(i64, &.{ dn(2026, 11, 1), dn(2026, 11, 4), dn(2026, 11, 7), dn(2026, 11, 10) }, out.items);
}

test "count includes occurrences before the window" {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    // Nov 1, 4, 7, 10: only the last two are in the window.
    try occurrences(testing.allocator, parse("FREQ=DAILY;INTERVAL=3;COUNT=4").?, .{ .year = 2026, .month = 11, .day = 1 }, dn(2026, 11, 6), dn(2030, 1, 1), &out);
    try testing.expectEqualSlices(i64, &.{ dn(2026, 11, 7), dn(2026, 11, 10) }, out.items);
}

test "weekly on two days, every other week, until a date" {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    // 2026-11-10 is a Tuesday. Weeks of Nov 9 and Nov 23 and Dec 7; stop at Dec 8.
    try occurrences(testing.allocator, parse("FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH;UNTIL=20261208").?, .{ .year = 2026, .month = 11, .day = 10 }, 0, dn(2030, 1, 1), &out);
    try testing.expectEqualSlices(i64, &.{ dn(2026, 11, 10), dn(2026, 11, 12), dn(2026, 11, 24), dn(2026, 11, 26), dn(2026, 12, 8) }, out.items);
}

test "weekly without BYDAY keeps the weekday of the first day" {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    try occurrences(testing.allocator, parse("FREQ=WEEKLY;COUNT=3").?, .{ .year = 2026, .month = 11, .day = 11 }, 0, dn(2030, 1, 1), &out);
    try testing.expectEqualSlices(i64, &.{ dn(2026, 11, 11), dn(2026, 11, 18), dn(2026, 11, 25) }, out.items);
}

test "weekly never lists a day before the first one" {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    // Starts on Thursday Nov 12 with MO,TH: the Monday of that week is not listed.
    try occurrences(testing.allocator, parse("FREQ=WEEKLY;BYDAY=MO,TH;COUNT=3").?, .{ .year = 2026, .month = 11, .day = 12 }, 0, dn(2030, 1, 1), &out);
    try testing.expectEqualSlices(i64, &.{ dn(2026, 11, 12), dn(2026, 11, 16), dn(2026, 11, 19) }, out.items);
}

test "monthly skips a month that is too short" {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    try occurrences(testing.allocator, parse("FREQ=MONTHLY;COUNT=4").?, .{ .year = 2026, .month = 1, .day = 31 }, 0, dn(2030, 1, 1), &out);
    // February has no 31st, April no 31st: Jan, Mar, May, Jul.
    try testing.expectEqualSlices(i64, &.{ dn(2026, 1, 31), dn(2026, 3, 31), dn(2026, 5, 31), dn(2026, 7, 31) }, out.items);
}

test "yearly on Feb 29 only in leap years" {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    try occurrences(testing.allocator, parse("FREQ=YEARLY;COUNT=3").?, .{ .year = 2024, .month = 2, .day = 29 }, 0, dn(2100, 1, 1), &out);
    try testing.expectEqualSlices(i64, &.{ dn(2024, 2, 29), dn(2028, 2, 29), dn(2032, 2, 29) }, out.items);
}

test "the window ends the list and a plain endless rule stays bounded" {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    try occurrences(testing.allocator, parse("FREQ=DAILY").?, .{ .year = 2026, .month = 1, .day = 1 }, dn(2026, 1, 1), dn(2026, 1, 10), &out);
    try testing.expectEqual(@as(usize, 10), out.items.len);
    out.clearRetainingCapacity();
    try occurrences(testing.allocator, parse("FREQ=DAILY").?, .{ .year = 2000, .month = 1, .day = 1 }, dn(2000, 1, 1), dn(2100, 1, 1), &out);
    try testing.expectEqual(@as(usize, max_occurrences), out.items.len);
}

fn expectDays(text: []const u8, first: Date, want: []const [3]i32) !void {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    try occurrences(testing.allocator, parse(text).?, first, 0, dn(2040, 1, 1), &out);
    try testing.expect(out.items.len >= want.len);
    for (want, out.items[0..want.len]) |w, got| {
        testing.expectEqual(dn(w[0], @intCast(w[1]), @intCast(w[2])), got) catch |e| {
            std.debug.print("{s}\n", .{text});
            return e;
        };
    }
}

test "the rules ordinary calendars send" {
    // The second Tuesday, until April: three meetings, not one on the 10th for ever.
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(testing.allocator);
    try occurrences(testing.allocator, parse("FREQ=MONTHLY;BYDAY=2TU;UNTIL=20230401").?, .{ .year = 2023, .month = 1, .day = 10 }, 0, dn(2040, 1, 1), &out);
    try testing.expectEqualSlices(i64, &.{ dn(2023, 1, 10), dn(2023, 2, 14), dn(2023, 3, 14) }, out.items);
    try expectDays("FREQ=MONTHLY;BYDAY=-1FR", .{ .year = 2026, .month = 11, .day = 27 }, &.{ .{ 2026, 11, 27 }, .{ 2026, 12, 25 }, .{ 2027, 1, 29 } });
    try expectDays("FREQ=MONTHLY;BYMONTHDAY=-1", .{ .year = 2027, .month = 1, .day = 31 }, &.{ .{ 2027, 1, 31 }, .{ 2027, 2, 28 }, .{ 2027, 3, 31 } });
    try expectDays("FREQ=MONTHLY;BYMONTHDAY=1,15", .{ .year = 2026, .month = 11, .day = 1 }, &.{ .{ 2026, 11, 1 }, .{ 2026, 11, 15 }, .{ 2026, 12, 1 } });
    // The last working day of the month.
    try expectDays("FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1", .{ .year = 2027, .month = 1, .day = 29 }, &.{ .{ 2027, 1, 29 }, .{ 2027, 2, 26 }, .{ 2027, 3, 31 } });
    // Thanksgiving, and a redundant BYMONTH and BYMONTHDAY.
    try expectDays("FREQ=YEARLY;BYMONTH=11;BYDAY=4TH", .{ .year = 2026, .month = 11, .day = 26 }, &.{ .{ 2026, 11, 26 }, .{ 2027, 11, 25 }, .{ 2028, 11, 23 } });
    try expectDays("FREQ=YEARLY;BYMONTH=3;BYMONTHDAY=17", .{ .year = 2026, .month = 3, .day = 17 }, &.{ .{ 2026, 3, 17 }, .{ 2027, 3, 17 } });
    try expectDays("FREQ=YEARLY;BYDAY=20MO", .{ .year = 1997, .month = 5, .day = 19 }, &.{ .{ 1997, 5, 19 }, .{ 1998, 5, 18 }, .{ 1999, 5, 17 } });
    try expectDays("FREQ=DAILY;BYDAY=MO,TU,WE,TH,FR", .{ .year = 2026, .month = 11, .day = 27 }, &.{ .{ 2026, 11, 27 }, .{ 2026, 11, 30 } });
    // The RFC's own example of what WKST changes.
    try expectDays("FREQ=WEEKLY;INTERVAL=2;COUNT=4;BYDAY=TU,SU;WKST=MO", .{ .year = 1997, .month = 8, .day = 5 }, &.{ .{ 1997, 8, 5 }, .{ 1997, 8, 10 }, .{ 1997, 8, 19 }, .{ 1997, 8, 24 } });
    try expectDays("FREQ=WEEKLY;INTERVAL=2;COUNT=4;BYDAY=TU,SU;WKST=SU", .{ .year = 1997, .month = 8, .day = 5 }, &.{ .{ 1997, 8, 5 }, .{ 1997, 8, 17 }, .{ 1997, 8, 19 }, .{ 1997, 8, 31 } });
    // A rule that names no day that exists ends, and quickly.
    out.clearRetainingCapacity();
    try occurrences(testing.allocator, parse("FREQ=MONTHLY;BYMONTH=2;BYMONTHDAY=30").?, .{ .year = 2026, .month = 1, .day = 1 }, 0, dn(9000, 1, 1), &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

test "the step budget stops rules that never match" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rule = parse("FREQ=DAILY;BYMONTH=2;BYMONTHDAY=30").?;
    var out: std.ArrayList(i64) = .empty;
    budget = 1000;
    defer budget = std.math.maxInt(i64);
    try occurrences(arena.allocator(), rule, .{ .year = 1900, .month = 1, .day = 1 }, dn(2026, 1, 1), dn(2030, 1, 1), &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expect(budget < 0);
}

test "format reads back as the same rule" {
    const rules = [_][]const u8{
        "FREQ=DAILY",
        "FREQ=WEEKLY;INTERVAL=2;BYDAY=TU,TH;COUNT=10",
        "FREQ=MONTHLY;BYDAY=2TU",
        "FREQ=MONTHLY;BYDAY=-1FR;UNTIL=20271231",
        "FREQ=MONTHLY;BYMONTHDAY=1,15,-1",
        "FREQ=YEARLY;BYMONTH=3,6",
        "FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1",
    };
    for (rules) |text| {
        const rule = parse(text) orelse return error.TestUnexpectedResult;
        var buf: [400]u8 = undefined;
        const out = format(&buf, rule);
        const again = parse(out) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(rule.freq, again.freq);
        try std.testing.expectEqual(rule.interval, again.interval);
        try std.testing.expectEqual(rule.count, again.count);
        try std.testing.expectEqual(rule.byday, again.byday);
        try std.testing.expectEqual(rule.nth_count, again.nth_count);
        try std.testing.expectEqual(rule.monthdays, again.monthdays);
        try std.testing.expectEqual(rule.monthdays_back, again.monthdays_back);
        try std.testing.expectEqual(rule.months, again.months);
        try std.testing.expectEqual(rule.setpos_count, again.setpos_count);
        if (rule.until) |u| try std.testing.expect(u.eql(again.until.?));
    }
}

test "fuzz: whatever parses formats and parses again to the same days" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [96]u8 = undefined;
            const n = smith.slice(&buf);
            const rule = parse(buf[0..n]) orelse return;
            var out: [400]u8 = undefined;
            const text = format(&out, rule);
            const again = parse(text) orelse return error.TestUnexpectedResult;
            const first: Date = .{ .year = 2026, .month = 1, .day = 15 };
            var x: std.ArrayList(i64) = .empty;
            defer x.deinit(std.testing.allocator);
            var y: std.ArrayList(i64) = .empty;
            defer y.deinit(std.testing.allocator);
            const from = first.days();
            try occurrences(std.testing.allocator, rule, first, from, from + 800, &x);
            try occurrences(std.testing.allocator, again, first, from, from + 800, &y);
            try std.testing.expectEqualSlices(i64, x.items, y.items);
        }
    }.run, .{ .corpus = &.{ "FREQ=DAILY", "FREQ=WEEKLY;BYDAY=MO,WE", "FREQ=MONTHLY;BYDAY=2TU;COUNT=5", "FREQ=YEARLY;BYMONTH=2;BYMONTHDAY=29" } });
}

test "COUNT=0 is refused, and a yearly rule with a long interval goes on" {
    try std.testing.expect(parse("FREQ=DAILY;COUNT=0") == null);
    const rule = parse("FREQ=YEARLY;INTERVAL=500").?;
    var days: std.ArrayList(i64) = .empty;
    defer days.deinit(std.testing.allocator);
    const first: Date = .{ .year = 1600, .month = 3, .day = 1 };
    try occurrences(std.testing.allocator, rule, first, first.days(), (Date{ .year = 2700, .month = 1, .day = 1 }).days(), &days);
    try std.testing.expectEqual(@as(usize, 3), days.items.len);
}
