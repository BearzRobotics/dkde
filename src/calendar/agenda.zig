// SPDX-License-Identifier: GPL-2.0-or-later
//! What the week, day and agenda views show, without any drawing: the pieces of events that fall on a day
//! (a long event is cut at midnight), their order, the side-by-side columns of events that overlap, and the
//! search. All of it takes the event list as it is, so it can be tested and fuzzed on its own.

const std = @import("std");
const common = @import("common");

const events = common.events;
const Event = events.Event;
const Date = events.Date;

/// The part of one occurrence of an event that falls on `date`.
pub const Piece = struct {
    ev: *const Event,
    date: Date,
    /// Minutes after midnight, within this day: a piece that began earlier starts at 0, one that goes on
    /// after midnight ends at 1440.
    start: u16,
    end: u16,
    /// Shown in the all-day strip: an all-day event, or one that fills the whole day.
    all_day: bool,
    /// This piece is where the occurrence begins / ends (a "continues" mark is drawn when not).
    begins: bool,
    ends: bool,

    pub fn lessThan(_: void, a: Piece, b: Piece) bool {
        if (a.all_day != b.all_day) return a.all_day;
        if (a.start != b.start) return a.start < b.start;
        if (a.end != b.end) return a.end < b.end;
        return std.mem.lessThan(u8, a.ev.title, b.ev.title);
    }
};

const max_back = 400;

/// The pieces of every event on `date`, in display order: all-day first, then by start time.
pub fn piecesOn(allocator: std.mem.Allocator, list: []const Event, date: Date) ![]Piece {
    var out: std.ArrayList(Piece) = .empty;
    errdefer out.deinit(allocator);
    const day_start = date.days() * 1440;
    for (list) |*ev| {
        if (!events.occursOn(ev, date)) continue;
        if (events.zoned(ev)) {
            // Times in another zone: each occurrence is placed where this computer's clock has it, and cut at
            // this computer's midnight.
            const span: i64 = @max(0, ev.end_date.days() - ev.date.days());
            var k: i64 = -(@min(span, max_back) + 1);
            while (k <= 1) : (k += 1) {
                const first = date.addDays(k);
                if (!events.startsOn(ev, first)) continue;
                const ls = events.localSpan(ev, first);
                if (!(ls.start < day_start + 1440 and (ls.end > day_start or (ls.end == ls.start and ls.start >= day_start)))) continue;
                const begins = ls.start >= day_start;
                const ends = ls.end <= day_start + 1440;
                var start: u16 = @intCast(@max(ls.start - day_start, 0));
                var end: u16 = @intCast(@min(ls.end - day_start, 1440));
                if (end <= start) end = @min(start + 30, 1440);
                if (end <= start) start = end - 1;
                try out.append(allocator, .{ .ev = ev, .date = date, .start = start, .end = end, .all_day = !begins and !ends, .begins = begins, .ends = ends });
            }
            continue;
        }
        // Where the occurrence that covers `date` began.
        const span: i64 = @max(0, ev.end_date.days() - ev.date.days());
        var back: i64 = 0;
        // A single event began on its own date, however long it lasts.
        var began = if (ev.repeat == .none) ev.date else date;
        while (ev.repeat != .none and back <= @min(span, max_back)) : (back += 1) {
            if (events.startsOn(ev, date.addDays(-back))) {
                began = date.addDays(-back);
                break;
            }
        }
        const ended = began.addDays(span);
        const begins = began.eql(date);
        const ends = ended.eql(date);
        const whole = ev.all_day or (!begins and !ends);
        var start: u16 = if (begins) @min(ev.start, 1439) else 0;
        var end: u16 = if (ends) @min(ev.end, 1440) else 1440;
        if (end <= start) end = @min(start + 30, 1440); // a short or backwards event still gets a block
        if (end <= start) start = end - 1;
        try out.append(allocator, .{
            .ev = ev,
            .date = date,
            .start = start,
            .end = end,
            .all_day = whole,
            .begins = begins,
            .ends = ends,
        });
    }
    std.mem.sort(Piece, out.items, {}, Piece.lessThan);
    return out.toOwnedSlice(allocator);
}

/// Where a timed piece sits among those it overlaps: column `column` of `columns` side by side.
pub const Slot = struct { column: u8, columns: u8 };

/// Lays out the timed pieces (all-day ones are skipped, and get column 0 of 1) so that two pieces that overlap
/// in time never share a column, and every piece of a group of overlapping ones is as wide as the others.
/// `pieces` must be in display order. Returns one slot per piece. At most `max_columns` columns; a piece that
/// would need more shares the last one.
pub const max_columns = 8;

pub fn layout(allocator: std.mem.Allocator, pieces: []const Piece) ![]Slot {
    const slots = try allocator.alloc(Slot, pieces.len);
    errdefer allocator.free(slots);
    @memset(slots, .{ .column = 0, .columns = 1 });
    var i: usize = 0;
    while (i < pieces.len) {
        if (pieces[i].all_day) {
            i += 1;
            continue;
        }
        // A group: pieces chained by overlap.
        var group_end: u16 = pieces[i].end;
        var j = i;
        var ends: [max_columns]u16 = @splat(0);
        var used: u8 = 0;
        while (j < pieces.len and !pieces[j].all_day and pieces[j].start < group_end) : (j += 1) {
            const p = pieces[j];
            var col: u8 = 0;
            while (col < used and ends[col] > p.start) col += 1;
            if (col >= max_columns) col = max_columns - 1;
            if (col >= used) used = col + 1;
            ends[col] = @max(ends[col], p.end);
            slots[j].column = col;
            group_end = @max(group_end, p.end);
        }
        for (slots[i..j]) |*s| s.columns = used;
        i = j;
    }
    return slots;
}

// ---- the agenda: the days ahead that have something on ---------------------------------------------

pub const Day = struct { date: Date, pieces: []Piece };

pub const Agenda = struct {
    days: []Day,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Agenda) void {
        for (self.days) |d| self.allocator.free(d.pieces);
        self.allocator.free(self.days);
    }
};

/// The days from `from` for `count` days that have at least one event, with their pieces.
pub fn agenda(allocator: std.mem.Allocator, list: []const Event, from: Date, count: u32) !Agenda {
    var days: std.ArrayList(Day) = .empty;
    errdefer {
        for (days.items) |d| allocator.free(d.pieces);
        days.deinit(allocator);
    }
    var n: u32 = 0;
    while (n < count) : (n += 1) {
        const date = from.addDays(n);
        const pieces = try piecesOn(allocator, list, date);
        if (pieces.len == 0) {
            allocator.free(pieces);
            continue;
        }
        try days.append(allocator, .{ .date = date, .pieces = pieces });
    }
    return .{ .days = try days.toOwnedSlice(allocator), .allocator = allocator };
}

// ---- dragging -------------------------------------------------------------------------------------------

/// `ev` moved by `delta` minutes on the clock of its own times, its length kept. An all-day event moves by whole
/// days (the minutes are rounded to days). Used when an event is dragged in the week or day view.
pub fn moved(ev: Event, delta: i64) Event {
    var out = ev;
    if (ev.all_day) {
        const days = @divTrunc(delta, 1440);
        out.date = ev.date.addDays(days);
        out.end_date = ev.end_date.addDays(days);
        return out;
    }
    const start_abs = ev.date.days() * 1440 + ev.start;
    const length = (ev.end_date.days() * 1440 + ev.end) - start_abs;
    const new_start = start_abs + delta;
    const new_end = new_start + @max(length, 0);
    out.date = Date.fromDays(@divFloor(new_start, 1440));
    out.start = @intCast(@mod(new_start, 1440));
    out.end_date = Date.fromDays(@divFloor(new_end, 1440));
    out.end = @intCast(@mod(new_end, 1440));
    return out;
}

/// Whether the view may drag this event: one of the user's own, and not a repeating one (a series is moved in the
/// editor, where its rule is shown).
pub fn draggable(ev: *const Event) bool {
    return ev.source.len == 0 and ev.repeat == .none and ev.rrule.len == 0 and ev.recurrence.len == 0;
}

// ---- search ------------------------------------------------------------------------------------------

/// Whether the title, place or notes of `ev` contain every word of `query`, ignoring case.
pub fn matches(ev: *const Event, query: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t");
    var any = false;
    while (words.next()) |w| {
        any = true;
        if (std.ascii.findIgnoreCase(ev.title, w) == null and
            std.ascii.findIgnoreCase(ev.location, w) == null and
            std.ascii.findIgnoreCase(ev.notes, w) == null and
            std.ascii.findIgnoreCase(ev.categories, w) == null) return false;
    }
    return any;
}

pub const Hit = struct { ev: *const Event, date: Date };

/// Events that match, each with the day to show it on: its next occurrence on or after `today` within a year,
/// else its last one. Newest first for the past, nearest first for the future would be confusing in one list,
/// so the order is by that day, upcoming ones first and then the past, latest first.
pub fn search(allocator: std.mem.Allocator, list: []const Event, query: []const u8, today: Date, limit: usize) ![]Hit {
    var out: std.ArrayList(Hit) = .empty;
    errdefer out.deinit(allocator);
    for (list) |*ev| {
        if (!matches(ev, query)) continue;
        const date = dayToShow(ev, today);
        try out.append(allocator, .{ .ev = ev, .date = date });
    }
    const Order = struct {
        today: i64,
        fn less(self: @This(), a: Hit, b: Hit) bool {
            const af = a.date.days() >= self.today;
            const bf = b.date.days() >= self.today;
            if (af != bf) return af;
            if (af) return a.date.days() < b.date.days();
            return a.date.days() > b.date.days();
        }
    };
    std.mem.sort(Hit, out.items, Order{ .today = today.days() }, Order.less);
    if (out.items.len > limit) out.shrinkRetainingCapacity(limit);
    return out.toOwnedSlice(allocator);
}

/// The next day an occurrence begins on or after `today` (within a year), else where the event ends or began.
pub fn dayToShow(ev: *const Event, today: Date) Date {
    if (ev.repeat == .none) return ev.date;
    var n: i64 = 0;
    while (n <= 366) : (n += 1) {
        const d = today.addDays(n);
        if (events.startsOn(ev, d)) return d;
    }
    return ev.date;
}

// ---- tests ---------------------------------------------------------------------------------------------

fn mk(title: []const u8, d: Date, start: u16, end: u16) Event {
    return .{ .id = title, .title = title, .date = d, .end_date = d, .start = start, .end = end };
}

const d1: Date = .{ .year = 2026, .month = 12, .day = 23 };

test "piecesOn: order, all-day first" {
    const a = std.testing.allocator;
    var all = mk("holiday", d1, 0, 0);
    all.all_day = true;
    const list = [_]Event{ mk("late", d1, 15 * 60, 16 * 60), all, mk("early", d1, 8 * 60, 9 * 60), mk("other day", d1.addDays(1), 8 * 60, 9 * 60) };
    const p = try piecesOn(a, &list, d1);
    defer a.free(p);
    try std.testing.expectEqual(@as(usize, 3), p.len);
    try std.testing.expectEqualStrings("holiday", p[0].ev.title);
    try std.testing.expectEqualStrings("early", p[1].ev.title);
    try std.testing.expectEqualStrings("late", p[2].ev.title);
}

test "piecesOn: a long event is cut at midnight" {
    const a = std.testing.allocator;
    var e = mk("trip", d1, 22 * 60, 2 * 60);
    e.end_date = d1.addDays(2);
    const list = [_]Event{e};
    const first = try piecesOn(a, &list, d1);
    defer a.free(first);
    try std.testing.expect(first[0].begins and !first[0].ends);
    try std.testing.expectEqual(@as(u16, 22 * 60), first[0].start);
    try std.testing.expectEqual(@as(u16, 1440), first[0].end);
    const mid = try piecesOn(a, &list, d1.addDays(1));
    defer a.free(mid);
    try std.testing.expect(mid[0].all_day and !mid[0].begins and !mid[0].ends);
    const last = try piecesOn(a, &list, d1.addDays(2));
    defer a.free(last);
    try std.testing.expect(!last[0].begins and last[0].ends);
    try std.testing.expectEqual(@as(u16, 0), last[0].start);
    try std.testing.expectEqual(@as(u16, 2 * 60), last[0].end);
}

test "piecesOn: an event longer than the look-back is not drawn as starting again" {
    const a = std.testing.allocator;
    var e = mk("long", d1, 22 * 60, 2 * 60);
    e.end_date = d1.addDays(500);
    const list = [_]Event{e};
    const late = try piecesOn(a, &list, d1.addDays(450));
    defer a.free(late);
    try std.testing.expect(!late[0].begins and late[0].all_day);
}

test "piecesOn: a repeating event" {
    const a = std.testing.allocator;
    var e = mk("standup", d1, 9 * 60, 9 * 60 + 15);
    e.repeat = .daily;
    const list = [_]Event{e};
    const p = try piecesOn(a, &list, d1.addDays(40));
    defer a.free(p);
    try std.testing.expectEqual(@as(usize, 1), p.len);
}

test "layout: overlapping pieces go side by side" {
    const a = std.testing.allocator;
    const list = [_]Event{
        mk("a", d1, 9 * 60, 11 * 60),
        mk("b", d1, 10 * 60, 12 * 60),
        mk("c", d1, 11 * 60, 12 * 60), // fits under a, beside b
        mk("d", d1, 14 * 60, 15 * 60), // alone
    };
    const p = try piecesOn(a, &list, d1);
    defer a.free(p);
    const s = try layout(a, p);
    defer a.free(s);
    try std.testing.expectEqual(@as(u8, 2), s[0].columns);
    try std.testing.expect(s[0].column != s[1].column);
    try std.testing.expectEqual(s[0].column, s[2].column);
    try std.testing.expectEqual(@as(u8, 1), s[3].columns);
}

test "matches: every word, any case, title place or notes" {
    var e = mk("Dentist", d1, 0, 60);
    e.location = "Main Street";
    e.notes = "bring the form";
    e.categories = "Client,Urgent";
    try std.testing.expect(matches(&e, "urgent"));
    try std.testing.expect(matches(&e, "dent"));
    try std.testing.expect(matches(&e, "DENTIST street"));
    try std.testing.expect(matches(&e, "form"));
    try std.testing.expect(!matches(&e, "dentist moon"));
    try std.testing.expect(!matches(&e, ""));
    try std.testing.expect(!matches(&e, "   "));
}

test "search: upcoming first, then the past latest first" {
    const a = std.testing.allocator;
    const list = [_]Event{
        mk("x past old", d1.addDays(-30), 0, 60),
        mk("x past new", d1.addDays(-3), 0, 60),
        mk("x soon", d1.addDays(2), 0, 60),
        mk("x later", d1.addDays(20), 0, 60),
        mk("y", d1, 0, 60),
    };
    const hits = try search(a, &list, "x", d1, 10);
    defer a.free(hits);
    try std.testing.expectEqual(@as(usize, 4), hits.len);
    try std.testing.expectEqualStrings("x soon", hits[0].ev.title);
    try std.testing.expectEqualStrings("x later", hits[1].ev.title);
    try std.testing.expectEqualStrings("x past new", hits[2].ev.title);
    try std.testing.expectEqualStrings("x past old", hits[3].ev.title);
    const one = try search(a, &list, "x", d1, 1);
    defer a.free(one);
    try std.testing.expectEqual(@as(usize, 1), one.len);
}

test "agenda skips empty days" {
    const a = std.testing.allocator;
    const list = [_]Event{ mk("a", d1.addDays(2), 0, 60), mk("b", d1.addDays(5), 0, 60) };
    var ag = try agenda(a, &list, d1, 10);
    defer ag.deinit();
    try std.testing.expectEqual(@as(usize, 2), ag.days.len);
    try std.testing.expect(ag.days[0].date.eql(d1.addDays(2)));
}

test "fuzz: layout never puts overlapping pieces in one column, and pieces stay inside the day" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const a = std.testing.allocator;
            var list: [12]Event = undefined;
            const n = smith.valueRangeAtMost(u8, 0, list.len);
            for (0..n) |i| {
                const s = smith.valueRangeAtMost(u16, 0, 1500);
                const e = smith.valueRangeAtMost(u16, 0, 1500);
                list[i] = mk("e", d1, s, e);
                list[i].all_day = smith.value(bool);
                if (smith.value(bool)) list[i].end_date = d1.addDays(smith.valueRangeAtMost(i64, 0, 3));
            }
            const day = d1.addDays(smith.valueRangeAtMost(i64, 0, 3));
            const p = try piecesOn(a, list[0..n], day);
            defer a.free(p);
            const s = try layout(a, p);
            defer a.free(s);
            try std.testing.expectEqual(p.len, s.len);
            for (p, 0..) |x, i| {
                try std.testing.expect(x.start < x.end and x.end <= 1440);
                try std.testing.expect(s[i].column < s[i].columns);
                if (x.all_day) continue;
                for (p[0..i], 0..) |y, j| {
                    if (y.all_day) continue;
                    const overlap = x.start < y.end and y.start < x.end;
                    if (overlap and s[i].columns < max_columns) try std.testing.expect(s[i].column != s[j].column);
                }
            }
        }
    }.run, .{ .corpus = &.{ "", "\x01\x02\x03\x04\x05\x06\x07\x08" } });
}

test "fuzz: matches and search take any text" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [48]u8 = undefined;
            const n = smith.slice(&buf);
            var e = mk("Some Title", d1, 0, 60);
            e.notes = buf[0..n];
            _ = matches(&e, buf[0..n]);
            const hits = try search(std.testing.allocator, &.{e}, buf[0..n], d1, 5);
            std.testing.allocator.free(hits);
        }
    }.run, .{ .corpus = &.{ "", "Some", "  ", "\xff\xfe" } });
}

fn fakeEast(name: []const u8, wall: i64) ?i64 {
    return if (std.mem.eql(u8, name, "Far/East")) wall - 14 * 60 else null;
}

test "a zoned event shows at its local time, cut at local midnight" {
    events.tz_hook = &fakeEast;
    defer events.tz_hook = null;
    const a = std.testing.allocator;
    var e = mk("call", d1, 8 * 60, 9 * 60); // 08:00-09:00 on the 23rd in Far/East = 18:00-19:00 on the 22nd here
    e.tz = "Far/East";
    const list = [_]Event{e};
    const p22 = try piecesOn(a, &list, d1.addDays(-1));
    defer a.free(p22);
    try std.testing.expectEqual(@as(usize, 1), p22.len);
    try std.testing.expectEqual(@as(u16, 18 * 60), p22[0].start);
    try std.testing.expectEqual(@as(u16, 19 * 60), p22[0].end);
    const p23 = try piecesOn(a, &list, d1);
    defer a.free(p23);
    try std.testing.expectEqual(@as(usize, 0), p23.len);
    // Across midnight here: 20:00-23:00 in Far/East is 06:00-09:00 the same day here, and 01:00-04:00 is 11:00-14:00 the day before.
    e.start = 1 * 60;
    e.end = 4 * 60;
    const list2 = [_]Event{e};
    const q = try piecesOn(a, &list2, d1.addDays(-1));
    defer a.free(q);
    try std.testing.expectEqual(@as(u16, 11 * 60), q[0].start);
}

test "a zoned event with the real zone database lands on a day" {
    if (!common.zones.known("Asia/Tokyo")) return error.SkipZigTest;
    events.tz_hook = &common.zones.wallToLocal;
    defer events.tz_hook = null;
    const a = std.testing.allocator;
    var e = mk("call", d1, 23 * 60, 23 * 60 + 30);
    e.tz = "Asia/Tokyo";
    const list = [_]Event{e};
    var total: usize = 0;
    var k: i64 = -1;
    while (k <= 1) : (k += 1) {
        const p = try piecesOn(a, &list, d1.addDays(k));
        defer a.free(p);
        total += p.len;
    }
    try std.testing.expectEqual(@as(usize, 1), total);
}

test "moved keeps the length, crosses midnight, and moves all-day events by days" {
    var e = mk("m", d1, 23 * 60, 23 * 60 + 30);
    const later = moved(e, 90);
    try std.testing.expectEqual(d1.addDays(1), later.date);
    try std.testing.expectEqual(@as(u16, 30), later.start);
    try std.testing.expectEqual(@as(u16, 60), later.end);
    const earlier = moved(e, -24 * 60 - 23 * 60);
    try std.testing.expectEqual(d1.addDays(-1), earlier.date);
    try std.testing.expectEqual(@as(u16, 0), earlier.start);
    e.all_day = true;
    e.end_date = d1.addDays(1);
    const shifted = moved(e, 3 * 1440 + 500);
    try std.testing.expectEqual(d1.addDays(3), shifted.date);
    try std.testing.expectEqual(d1.addDays(4), shifted.end_date);
}

test "draggable: own, single events only" {
    var e = mk("m", d1, 60, 120);
    try std.testing.expect(draggable(&e));
    e.repeat = .weekly;
    try std.testing.expect(!draggable(&e));
    e.repeat = .none;
    e.source = "acct";
    try std.testing.expect(!draggable(&e));
    e.source = "";
    e.recurrence = "2026-12-23";
    try std.testing.expect(!draggable(&e));
}

test "fuzz: moving then moving back is the identity" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var e = mk("m", Date.fromDays(smith.valueRangeAtMost(i32, 18000, 22000)), smith.valueRangeAtMost(u16, 0, 1439), 0);
            e.end_date = e.date.addDays(smith.valueRangeAtMost(u8, 0, 3));
            e.end = smith.valueRangeAtMost(u16, 0, 1439);
            if (e.end_date.days() * 1440 + e.end < e.date.days() * 1440 + e.start) e.end_date = e.date.addDays(1);
            const delta: i64 = smith.valueRangeAtMost(i32, -100000, 100000);
            const there = moved(e, delta);
            const back = moved(there, -delta);
            try std.testing.expect(back.date.eql(e.date) and back.end_date.eql(e.end_date));
            try std.testing.expectEqual(e.start, back.start);
            try std.testing.expectEqual(e.end, back.end);
            // The length is the same after the move.
            const l0 = (e.end_date.days() * 1440 + e.end) - (e.date.days() * 1440 + e.start);
            const l1 = (there.end_date.days() * 1440 + there.end) - (there.date.days() * 1440 + there.start);
            try std.testing.expectEqual(l0, l1);
        }
    }.run, .{ .corpus = &.{ "", "\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d" } });
}
