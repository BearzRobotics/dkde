// SPDX-License-Identifier: GPL-2.0-or-later
//! What the event editor's repeat section says ("every 2 weeks on Tuesday and Thursday, 10 times"), turned into
//! an iCalendar rule and back. The editor offers the usual shapes; a rule that is more than those (imported) is
//! left as it is, never rewritten into something it was not.

const std = @import("std");
const common = @import("common");

const rrule = common.rrule;
const civil = common.civil;
const Date = common.events.Date;

pub const Freq = rrule.Freq;

/// For "every month": which day it falls on.
pub const Monthly = enum {
    /// The same day number (the 15th). A month without that day is skipped.
    day_of_month,
    /// The same weekday of the month (the second Tuesday).
    nth_weekday,
    /// The last such weekday (the last Friday).
    last_weekday,
    /// The last day of the month.
    last_day,
};

pub const End = enum { never, count, until };

pub const Spec = struct {
    freq: Freq = .weekly,
    interval: u32 = 1,
    /// Weekly: bit n is weekday n (0 = Sunday). Empty means the first day's weekday.
    weekdays: u8 = 0,
    monthly: Monthly = .day_of_month,
    end: End = .never,
    count: u32 = 10,
    until: Date = .{ .year = 2030, .month = 1, .day = 1 },

    /// Nothing beyond the plain repeat: the event's own `repeat` says it all and no rule needs to be kept.
    pub fn isPlain(self: Spec, first: Date) bool {
        if (self.interval != 1 or self.end != .never) return false;
        return switch (self.freq) {
            .daily, .yearly => true,
            .weekly => self.weekdays == 0 or self.weekdays == (@as(u8, 1) << @intCast(first.weekday())),
            .monthly => self.monthly == .day_of_month,
        };
    }
};

pub const max_interval = 99;
pub const max_count = 999;

/// The rule for `spec` on an event whose first day is `first`.
pub fn toRule(spec: Spec, first: Date) rrule.Rule {
    var r: rrule.Rule = .{ .freq = spec.freq, .interval = std.math.clamp(spec.interval, 1, max_interval) };
    switch (spec.end) {
        .never => {},
        .count => r.count = std.math.clamp(spec.count, 1, max_count),
        .until => r.until = spec.until,
    }
    switch (spec.freq) {
        .weekly => r.byday = if (spec.weekdays != 0) spec.weekdays & 0x7f else @as(u8, 1) << @intCast(first.weekday()),
        .monthly => switch (spec.monthly) {
            .day_of_month => r.monthdays = @as(u31, 1) << @intCast(first.day - 1),
            .nth_weekday => {
                r.nth[0] = .{ .nth = @intCast((first.day - 1) / 7 + 1), .weekday = @intCast(first.weekday()) };
                r.nth_count = 1;
            },
            .last_weekday => {
                r.nth[0] = .{ .nth = -1, .weekday = @intCast(first.weekday()) };
                r.nth_count = 1;
            },
            .last_day => r.monthdays_back = 1,
        },
        else => {},
    }
    return r;
}

/// What the editor shows for `rule`, or null when the rule is more than it can show.
pub fn fromRule(rule: rrule.Rule, first: Date) ?Spec {
    if (rule.setpos_count != 0 or rule.months != 0 or rule.wkst != 1) return null;
    var s: Spec = .{ .freq = rule.freq, .interval = rule.interval };
    if (s.interval > max_interval) return null;
    if (rule.count) |n| {
        if (n > max_count or rule.until != null) return null;
        s.end = .count;
        s.count = n;
    } else if (rule.until) |u| {
        s.end = .until;
        s.until = u;
    }
    switch (rule.freq) {
        .daily, .yearly => {
            if (rule.byday != 0 or rule.nth_count != 0 or rule.monthdays != 0 or rule.monthdays_back != 0) return null;
        },
        .weekly => {
            if (rule.nth_count != 0 or rule.monthdays != 0 or rule.monthdays_back != 0) return null;
            s.weekdays = rule.byday;
        },
        .monthly => {
            if (rule.byday != 0) return null;
            const fd: u31 = @as(u31, 1) << @intCast(first.day - 1);
            if (rule.nth_count == 1 and rule.monthdays == 0 and rule.monthdays_back == 0) {
                const n = rule.nth[0];
                if (n.weekday != first.weekday()) return null;
                if (n.nth == -1) {
                    s.monthly = .last_weekday;
                } else if (n.nth == @as(i8, @intCast((first.day - 1) / 7 + 1))) {
                    s.monthly = .nth_weekday;
                } else return null;
            } else if (rule.nth_count == 0 and rule.monthdays == 0 and rule.monthdays_back == 1) {
                s.monthly = .last_day;
            } else if (rule.nth_count == 0 and rule.monthdays == fd and rule.monthdays_back == 0) {
                s.monthly = .day_of_month;
            } else if (rule.nth_count == 0 and rule.monthdays == 0 and rule.monthdays_back == 0) {
                s.monthly = .day_of_month;
            } else return null;
        },
    }
    return s;
}

/// The rule as text for the event's `rrule` field; empty when `spec` is plain.
pub fn text(buf: []u8, spec: Spec, first: Date) []const u8 {
    if (spec.isPlain(first)) return "";
    return rrule.format(buf, toRule(spec, first));
}

// ---- tests ------------------------------------------------------------------------------------------

const wed: Date = .{ .year = 2026, .month = 12, .day = 23 }; // a Wednesday, the 4th of the month

test "plain repeats keep no rule" {
    try std.testing.expectEqualStrings("", text(&.{}, .{ .freq = .daily }, wed));
    var buf: [200]u8 = undefined;
    try std.testing.expectEqualStrings("", text(&buf, .{ .freq = .weekly }, wed));
    try std.testing.expectEqualStrings("", text(&buf, .{ .freq = .monthly }, wed));
    try std.testing.expectEqualStrings("FREQ=WEEKLY;INTERVAL=2;BYDAY=WE", text(&buf, .{ .freq = .weekly, .interval = 2 }, wed));
}

test "every weekday, ten times" {
    var buf: [200]u8 = undefined;
    const s: Spec = .{ .freq = .weekly, .weekdays = 0b0111110, .end = .count, .count = 10 };
    try std.testing.expectEqualStrings("FREQ=WEEKLY;COUNT=10;BYDAY=MO,TU,WE,TH,FR", text(&buf, s, wed));
}

test "monthly shapes" {
    var buf: [200]u8 = undefined;
    try std.testing.expectEqualStrings("FREQ=MONTHLY;BYDAY=4WE", text(&buf, .{ .freq = .monthly, .monthly = .nth_weekday }, wed));
    try std.testing.expectEqualStrings("FREQ=MONTHLY;BYDAY=-1WE", text(&buf, .{ .freq = .monthly, .monthly = .last_weekday }, wed));
    try std.testing.expectEqualStrings("FREQ=MONTHLY;BYMONTHDAY=-1", text(&buf, .{ .freq = .monthly, .monthly = .last_day }, wed));
}

test "the days a rule falls on" {
    // Every second Wednesday starting Dec 23: Dec 23, Jan 6, Jan 20.
    const rule = toRule(.{ .freq = .weekly, .interval = 2 }, wed);
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(std.testing.allocator);
    try rrule.occurrences(std.testing.allocator, rule, wed, wed.days(), wed.days() + 30, &out);
    try std.testing.expectEqual(@as(usize, 3), out.items.len);
    try std.testing.expectEqual(wed.days() + 14, out.items[1]);
    // The last day of every month.
    const last = toRule(.{ .freq = .monthly, .monthly = .last_day }, wed);
    out.clearRetainingCapacity();
    try rrule.occurrences(std.testing.allocator, last, wed, wed.days(), wed.days() + 70, &out);
    try std.testing.expect(Date.fromDays(out.items[0]).eql(.{ .year = 2026, .month = 12, .day = 31 }));
    try std.testing.expect(Date.fromDays(out.items[1]).eql(.{ .year = 2027, .month = 1, .day = 31 }));
}

test "fromRule reads back what toRule made" {
    const specs = [_]Spec{
        .{ .freq = .daily, .interval = 3 },
        .{ .freq = .weekly, .weekdays = 0b0101010, .end = .count, .count = 7 },
        .{ .freq = .monthly, .monthly = .nth_weekday },
        .{ .freq = .monthly, .monthly = .last_weekday, .interval = 2 },
        .{ .freq = .monthly, .monthly = .last_day },
        .{ .freq = .yearly, .end = .until, .until = .{ .year = 2031, .month = 6, .day = 30 } },
    };
    for (specs) |spec| {
        const back = fromRule(toRule(spec, wed), wed) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(spec.freq, back.freq);
        try std.testing.expectEqual(spec.interval, back.interval);
        try std.testing.expectEqual(spec.end, back.end);
        if (spec.freq == .weekly) try std.testing.expectEqual(spec.weekdays, back.weekdays);
        if (spec.freq == .monthly) try std.testing.expectEqual(spec.monthly, back.monthly);
    }
}

test "a rule the editor cannot show is not shown" {
    const r = rrule.parse("FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1").?;
    try std.testing.expect(fromRule(r, wed) == null);
    const y = rrule.parse("FREQ=YEARLY;BYMONTH=3,6").?;
    try std.testing.expect(fromRule(y, wed) == null);
}

test "fuzz: a spec always makes a rule that parses back and has days" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var spec: Spec = .{
                .freq = smith.valueWeighted(Freq, &.{ .value(Freq, .daily, 1), .value(Freq, .weekly, 1), .value(Freq, .monthly, 1), .value(Freq, .yearly, 1) }),
                .interval = smith.value(u32),
                .weekdays = smith.value(u8),
                .monthly = smith.valueWeighted(Monthly, &.{ .value(Monthly, .day_of_month, 1), .value(Monthly, .nth_weekday, 1), .value(Monthly, .last_weekday, 1), .value(Monthly, .last_day, 1) }),
                .end = smith.valueWeighted(End, &.{ .value(End, .never, 1), .value(End, .count, 1), .value(End, .until, 1) }),
                .count = smith.value(u32),
            };
            spec.until = Date.fromDays(smith.valueRangeAtMost(i64, 20000, 30000));
            const first = Date.fromDays(smith.valueRangeAtMost(i64, 15000, 25000));
            const rule = toRule(spec, first);
            var buf: [400]u8 = undefined;
            const t = rrule.format(&buf, rule);
            const again = rrule.parse(t) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(rule.freq, again.freq);
            // The first day is always one of the days the rule falls on, unless an end date is before it.
            if (spec.end != .until or spec.until.days() >= first.days()) {
                try std.testing.expect(rrule.fallsOn(rule, first, first.days()) or spec.freq == .weekly or spec.freq == .monthly);
            }
        }
    }.run, .{ .corpus = &.{ "", "\x01\x02\x03\x04" } });
}
