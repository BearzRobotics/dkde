// SPDX-License-Identifier: GPL-2.0-or-later
//! Calendar events: what is stored, which days an event falls on, and when its
//! reminder fires (SPEC.md 5.6, dkde-calendar). Events live in
//! `~/.config/dkde/calendar.toml` as `[event.<id>]` groups, so the calendar app
//! writes them and the panel, which sends the reminders, reads the same file.
//!
//! Times are local wall-clock time with no zone arithmetic: a "minute" is
//! `days since 1970-01-01 * 1440 + minute of day`, the way a clock on the wall
//! reads it.

const std = @import("std");
const civil = @import("civil.zig");
const config_mod = @import("config.zig");
const rrule_mod = @import("rrule.zig");

pub const Date = civil.Date;

pub const Repeat = enum {
    none,
    daily,
    weekly,
    monthly,
    yearly,

    pub fn name(self: Repeat) []const u8 {
        return @tagName(self);
    }

    pub fn parse(text: []const u8) Repeat {
        return std.meta.stringToEnum(Repeat, text) orelse .none;
    }
};

/// A label colour for an event. `default` uses the accent colour.
pub const Color = enum {
    default,
    red,
    orange,
    yellow,
    green,
    teal,
    blue,
    purple,
    pink,
    gray,

    pub fn name(self: Color) []const u8 {
        return @tagName(self);
    }

    pub fn parse(text: []const u8) Color {
        return std.meta.stringToEnum(Color, text) orelse .default;
    }

    pub fn cssClass(self: Color) []const u8 {
        return switch (self) {
            .default => "ev-default",
            .red => "ev-red",
            .orange => "ev-orange",
            .yellow => "ev-yellow",
            .green => "ev-green",
            .teal => "ev-teal",
            .blue => "ev-blue",
            .purple => "ev-purple",
            .pink => "ev-pink",
            .gray => "ev-gray",
        };
    }
};

pub const Event = struct {
    id: []const u8,
    /// The iCalendar UID this event came from or goes out as; empty means "<id>@dkde".
    uid: []const u8 = "",
    title: []const u8,
    location: []const u8 = "",
    notes: []const u8 = "",
    /// First day, and last day (the same day unless the event spans days).
    date: Date,
    end_date: Date,
    all_day: bool = false,
    /// Minutes after midnight.
    start: u16 = 9 * 60,
    end: u16 = 10 * 60,
    repeat: Repeat = .none,
    color: Color = .default,
    /// Minutes before the start to send a reminder; negative for none.
    remind: i32 = -1,
    /// More reminders, as minutes separated by commas ("60,1440"): a second and third warning.
    remind_more: []const u8 = "",
    /// The id of the local calendar the event is on ("work"); empty for none.
    calendar: []const u8 = "",
    /// The time zone (an IANA name, "America/New_York") the start and end are written in; empty means this
    /// computer's own time. An all-day event has none.
    tz: []const u8 = "",
    /// Labels, separated by commas ("Client,Urgent"), for finding and grouping events.
    categories: []const u8 = "",
    /// The online account this event came from (see feeds.zig); empty for the
    /// user's own events. An event with a source is read-only: the next sync
    /// would bring it back.
    source: []const u8 = "",
    /// The iCalendar RRULE as imported, when it says more than `repeat` can ("every other week until
    /// March"). Empty means `repeat` is the whole rule.
    rrule: []const u8 = "",
    /// Days the series skips, as "2026-11-10,2026-11-17": removed occurrences, and occurrences that
    /// another event (same UID, with `recurrence`) replaces.
    except: []const u8 = "",
    /// Set on an event that replaces one occurrence of the series with the same UID: that occurrence's day.
    recurrence: []const u8 = "",
};

/// An all-day event's reminder counts back from this time of day.
pub const all_day_reminder_minute: u16 = 9 * 60;

/// The longest lead time a reminder may have (one week).
pub const max_remind: i32 = 7 * 24 * 60;

// ---- text forms ------------------------------------------------------------------------------

pub fn parseDate(text: []const u8) ?Date {
    if (text.len != 10 or text[4] != '-' or text[7] != '-') return null;
    // Digits only: parseInt would take a sign ("+123-01-01").
    for (text, 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return null;
    const y = std.fmt.parseInt(i32, text[0..4], 10) catch return null;
    const m = std.fmt.parseInt(u8, text[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, text[8..10], 10) catch return null;
    if (m < 1 or m > 12 or d < 1 or d > civil.daysInMonth(y, m)) return null;
    return .{ .year = y, .month = m, .day = d };
}

pub fn formatDate(buf: []u8, date: Date) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ std.math.cast(u32, date.year) orelse 0, date.month, date.day }) catch "";
}

pub fn parseTime(text: []const u8) ?u16 {
    if (text.len != 5 or text[2] != ':') return null;
    for (text, 0..) |c, i| if (i != 2 and !std.ascii.isDigit(c)) return null;
    const h = std.fmt.parseInt(u16, text[0..2], 10) catch return null;
    const m = std.fmt.parseInt(u16, text[3..5], 10) catch return null;
    if (h > 23 or m > 59) return null;
    return h * 60 + m;
}

pub fn formatTime(buf: []u8, minute: u16) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ minute / 60, minute % 60 }) catch "";
}

/// "2:30 PM" for the 12-hour clock.
pub fn formatTime12(buf: []u8, minute: u16) []const u8 {
    const h24 = minute / 60;
    const h12 = if (h24 % 12 == 0) 12 else h24 % 12;
    return std.fmt.bufPrint(buf, "{d}:{d:0>2} {s}", .{ h12, minute % 60, if (h24 < 12) "AM" else "PM" }) catch "";
}

/// The time in the clock style the user chose.
pub fn formatClock(buf: []u8, minute: u16, twelve_hour: bool) []const u8 {
    return if (twelve_hour) formatTime12(buf, minute) else formatTime(buf, minute);
}

// ---- which days an event falls on ----------------------------------------------------------

fn spanDays(ev: *const Event) i64 {
    return @max(0, ev.end_date.days() - ev.date.days());
}

/// Whether an occurrence of `ev` begins on `d`.
pub fn startsOn(ev: *const Event, d: Date) bool {
    const dn = d.days();
    const first = ev.date.days();
    if (dn < first) return false;
    if (ev.except.len > 0) {
        var buf: [16]u8 = undefined;
        if (std.mem.indexOf(u8, ev.except, formatDate(&buf, d)) != null) return false;
    }
    if (ev.rrule.len > 0 and ev.repeat != .none) {
        if (rrule_mod.parse(ev.rrule)) |rule| return rrule_mod.fallsOn(rule, ev.date, dn);
        // A rule dkde cannot work out is shown once, on its first day, rather
        // than on days it may not mean. It is still exported as it was.
        return dn == first;
    }
    return switch (ev.repeat) {
        .none => dn == first,
        .daily => true,
        .weekly => @mod(dn - first, 7) == 0,
        .monthly => d.day == ev.date.day,
        .yearly => d.day == ev.date.day and d.month == ev.date.month,
    };
}

/// How far back an occurrence of a repeating event may have begun and still be
/// looked for. A longer one overlaps its own next occurrences anyway.
const max_repeat_span = 400;

// ---- time zones ---------------------------------------------------------------------------------

/// Turns the wall-clock time in a named zone into this computer's wall-clock time (see zones.zig). Set by the
/// programs that have a time zone database (the calendar, the panel); without it every time is taken as local.
pub var tz_hook: ?*const fn (name: []const u8, wall: i64) ?i64 = null;

/// Whether the event's times are in a zone other than this computer's, and that can be worked out.
pub fn zoned(ev: *const Event) bool {
    return ev.tz.len > 0 and !ev.all_day and tz_hook != null;
}

fn toLocalWall(ev: *const Event, wall: i64) i64 {
    if (!zoned(ev)) return wall;
    return tz_hook.?(ev.tz, wall) orelse wall;
}

/// Where one occurrence that begins on `first` (in the event's own zone) falls on this computer's clock:
/// minutes since 1970-01-01 as in the top of this file.
pub const LocalSpan = struct { start: i64, end: i64 };

pub fn localSpan(ev: *const Event, first: Date) LocalSpan {
    const base = first.days() * 1440;
    const s = toLocalWall(ev, base + startMinuteOf(ev));
    var e = toLocalWall(ev, (first.days() + spanDays(ev)) * 1440 + (if (ev.all_day) @as(i64, 1440) else ev.end));
    // A zone change cannot make an event end before it starts.
    if (e < s) e = s;
    return .{ .start = s, .end = e };
}

fn startMinuteOf(ev: *const Event) i64 {
    return if (ev.all_day) 0 else ev.start;
}

/// Calls `visit` for each occurrence of a zoned event whose time on this computer's clock touches day `d`.
fn zonedOccurrencesOn(ev: *const Event, d: Date, comptime Ctx: type, ctx: Ctx, comptime visit: fn (Ctx, Date, LocalSpan) void) void {
    // An occurrence begins at most a day away from the local day it lands on, plus its own length.
    const span = @min(spanDays(ev), max_repeat_span);
    var k: i64 = -(span + 1);
    while (k <= 1) : (k += 1) {
        const first = d.addDays(k);
        if (!startsOn(ev, first)) continue;
        const ls = localSpan(ev, first);
        const day_start = d.days() * 1440;
        if (ls.start < day_start + 1440 and (ls.end > day_start or (ls.end == ls.start and ls.start >= day_start))) visit(ctx, first, ls);
    }
}

/// Whether `ev` is on at all during day `d` (an occurrence may span days).
pub fn occursOn(ev: *const Event, d: Date) bool {
    if (zoned(ev)) {
        var found = false;
        zonedOccurrencesOn(ev, d, *bool, &found, struct {
            fn v(f: *bool, _: Date, _: LocalSpan) void {
                f.* = true;
            }
        }.v);
        return found;
    }
    const span = spanDays(ev);
    // One occurrence is a range of days, however long: compared, not walked.
    if (ev.repeat == .none) {
        const n = d.days();
        const first = ev.date.days();
        if (n < first or n > first + span) return false;
        return span == 0 or ev.except.len == 0 or startsOn(ev, ev.date);
    }
    var back: i64 = 0;
    while (back <= @min(span, max_repeat_span)) : (back += 1) {
        if (startsOn(ev, d.addDays(-back))) return true;
    }
    return false;
}

// ---- reminders -------------------------------------------------------------------------------

/// The most reminders one event may have.
pub const max_leads = 6;

/// Every lead time of `ev` in minutes before the start, the main reminder first then the others, each once.
pub fn leads(ev: *const Event, out: *[max_leads]i32) []const i32 {
    var n: usize = 0;
    if (ev.remind >= 0) {
        out[0] = @min(ev.remind, max_remind);
        n = 1;
    }
    var it = std.mem.tokenizeScalar(u8, ev.remind_more, ',');
    while (it.next()) |t| {
        if (n >= max_leads) break;
        const v = std.fmt.parseInt(i32, std.mem.trim(u8, t, " "), 10) catch continue;
        if (v < 0) continue;
        const lead = @min(v, max_remind);
        if (std.mem.indexOfScalar(i32, out[0..n], lead) != null) continue;
        out[n] = lead;
        n += 1;
    }
    return out[0..n];
}

pub const Fire = struct {
    event: usize,
    /// How many minutes before the start this reminder is.
    lead: i32 = 0,
    /// When the reminder is due, in minutes (see the top of this file).
    at: i64,
    /// The day the occurrence it is about begins.
    start: Date,
};

fn startMinute(ev: *const Event) i64 {
    return if (ev.all_day) all_day_reminder_minute else ev.start;
}

/// The reminders due in `(after, upto]`, in time order.
pub fn firesBetween(allocator: std.mem.Allocator, events: []const Event, after: i64, upto: i64) ![]Fire {
    var out: std.ArrayList(Fire) = .empty;
    errdefer out.deinit(allocator);
    const first_day = @divFloor(after, 1440);
    const last_day = @divFloor(upto, 1440) + @divFloor(max_remind, 1440) + 1;
    for (events, 0..) |*ev, i| {
        var lead_buf: [max_leads]i32 = undefined;
        for (leads(ev, &lead_buf)) |lead_min| {
            const lead: i64 = lead_min;
            // A day either side: an occurrence in another zone starts on this clock a day off its own.
            var dn = first_day - 1;
            while (dn <= last_day + 1) : (dn += 1) {
                const d = Date.fromDays(dn);
                if (!startsOn(ev, d)) continue;
                const at = toLocalWall(ev, dn * 1440 + startMinute(ev)) - lead;
                if (at > after and at <= upto) try out.append(allocator, .{ .event = i, .lead = lead_min, .at = at, .start = d });
            }
        }
    }
    std.mem.sort(Fire, out.items, {}, struct {
        fn less(_: void, a: Fire, b: Fire) bool {
            return a.at < b.at;
        }
    }.less);
    return out.toOwnedSlice(allocator);
}

/// The time of the next reminder after `after`, looking at most `horizon_days` ahead.
pub fn nextFire(events: []const Event, after: i64, horizon_days: i64) ?i64 {
    var best: ?i64 = null;
    const first_day = @divFloor(after, 1440);
    for (events) |*ev| {
        var lead_buf: [max_leads]i32 = undefined;
        for (leads(ev, &lead_buf)) |lead_min| {
            const lead: i64 = lead_min;
            var dn = first_day - 1;
            const last = first_day + horizon_days + @divFloor(max_remind, 1440) + 2;
            while (dn <= last) : (dn += 1) {
                if (best) |b| if (dn * 1440 > b + max_remind + 1440) break;
                if (!startsOn(ev, Date.fromDays(dn))) continue;
                const at = toLocalWall(ev, dn * 1440 + startMinute(ev)) - lead;
                if (at > after and (best == null or at < best.?)) {
                    best = at;
                    break;
                }
            }
        }
    }
    return best;
}

// ---- the stored list -------------------------------------------------------------------------

pub const group_prefix = "event.";

/// All the events in a config, owned by an arena.
pub const List = struct {
    arena: std.heap.ArenaAllocator,
    items: []Event,

    pub fn deinit(self: *List) void {
        self.arena.deinit();
    }

    pub fn find(self: *const List, id: []const u8) ?*const Event {
        for (self.items) |*ev| if (std.mem.eql(u8, ev.id, id)) return ev;
        return null;
    }
};

pub fn load(allocator: std.mem.Allocator, cfg: *const config_mod.Config) !List {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const ids = try cfg.groupsWithPrefix(allocator, group_prefix);
    defer config_mod.freeStringList(allocator, ids);

    var items: std.ArrayList(Event) = .empty;
    for (ids) |id| {
        const group = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ group_prefix, id }, 0);
        defer allocator.free(group);
        const date_text = try cfg.getString(allocator, group, "date", "");
        defer allocator.free(date_text);
        const date = parseDate(date_text) orelse continue; // not an event we understand
        const end_text = try cfg.getString(allocator, group, "end-date", "");
        defer allocator.free(end_text);
        var end_date = parseDate(end_text) orelse date;
        if (end_date.days() < date.days()) end_date = date;
        const start_text = try cfg.getString(allocator, group, "start", "09:00");
        defer allocator.free(start_text);
        const end_time_text = try cfg.getString(allocator, group, "end", "10:00");
        defer allocator.free(end_time_text);
        const repeat_text = try cfg.getString(allocator, group, "repeat", "none");
        defer allocator.free(repeat_text);
        const color_text = try cfg.getString(allocator, group, "color", "default");
        defer allocator.free(color_text);
        const title = try cfg.getString(a, group, "title", "");
        const location = try cfg.getString(a, group, "location", "");
        const notes = try cfg.getString(a, group, "notes", "");
        const uid = try cfg.getString(a, group, "uid", "");
        try items.append(a, .{
            .id = try a.dupe(u8, id),
            .uid = uid,
            .title = title,
            .location = location,
            .notes = notes,
            .date = date,
            .end_date = end_date,
            .all_day = cfg.getBoolOrText(group, "all-day", false),
            .start = parseTime(start_text) orelse 9 * 60,
            .end = parseTime(end_time_text) orelse 10 * 60,
            .repeat = Repeat.parse(repeat_text),
            .color = Color.parse(color_text),
            .remind = cfg.getIntOrText(group, "remind", -1),
            .remind_more = try cfg.getString(a, group, "remind-more", ""),
            .calendar = try cfg.getString(a, group, "calendar", ""),
            .tz = try cfg.getString(a, group, "tz", ""),
            .categories = try cfg.getString(a, group, "categories", ""),
            .rrule = try cfg.getString(a, group, "rrule", ""),
            .except = try cfg.getString(a, group, "except", ""),
            .recurrence = try cfg.getString(a, group, "recurrence", ""),
        });
    }
    return .{ .arena = arena, .items = try items.toOwnedSlice(a) };
}

/// The group name and key/value pairs that store `ev`, allocated from `a`.
fn pairsFor(a: std.mem.Allocator, ev: Event) !config_mod.Config.GroupItem {
    const Pair = config_mod.Config.Pair;
    const group = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ group_prefix, ev.id }, 0);
    var db: [16]u8 = undefined;
    var de: [16]u8 = undefined;
    var tb: [8]u8 = undefined;
    var te: [8]u8 = undefined;
    var pairs: std.ArrayList(Pair) = .empty;
    try pairs.appendSlice(a, &.{
        .{ .key = "title", .value = try a.dupeSentinel(u8, ev.title, 0) },
        .{ .key = "location", .value = try a.dupeSentinel(u8, ev.location, 0) },
        .{ .key = "notes", .value = try a.dupeSentinel(u8, ev.notes, 0) },
        .{ .key = "uid", .value = try a.dupeSentinel(u8, ev.uid, 0) },
        .{ .key = "date", .value = try a.dupeSentinel(u8, formatDate(&db, ev.date), 0) },
        .{ .key = "end-date", .value = try a.dupeSentinel(u8, formatDate(&de, ev.end_date), 0) },
        .{ .key = "all-day", .value = if (ev.all_day) "true" else "false", .kind = .boolean },
        .{ .key = "start", .value = try a.dupeSentinel(u8, formatTime(&tb, ev.start), 0) },
        .{ .key = "end", .value = try a.dupeSentinel(u8, formatTime(&te, ev.end), 0) },
        .{ .key = "repeat", .value = try a.dupeSentinel(u8, ev.repeat.name(), 0) },
        .{ .key = "color", .value = try a.dupeSentinel(u8, ev.color.name(), 0) },
        .{ .key = "remind", .value = try std.fmt.allocPrintSentinel(a, "{d}", .{ev.remind}, 0), .kind = .integer },
    });
    // Only imported series have these; the group is replaced whole, so leaving one out clears it.
    for ([_]struct { [:0]const u8, []const u8 }{ .{ "rrule", ev.rrule }, .{ "except", ev.except }, .{ "recurrence", ev.recurrence }, .{ "remind-more", ev.remind_more }, .{ "calendar", ev.calendar }, .{ "categories", ev.categories }, .{ "tz", ev.tz } }) |extra| {
        if (extra[1].len > 0) try pairs.append(a, .{ .key = extra[0], .value = try a.dupeSentinel(u8, extra[1], 0) });
    }
    return .{ .group = group, .pairs = pairs.items };
}

/// Whether two events belong to one series: the same UID, where an event without one goes out as
/// "<id>@dkde".
pub fn sameUid(x: *const Event, y: *const Event) bool {
    const suffix = "@dkde";
    if (x.uid.len > 0 and y.uid.len > 0) return std.mem.eql(u8, x.uid, y.uid);
    if (x.uid.len == 0 and y.uid.len == 0) return std.mem.eql(u8, x.id, y.id);
    const named = if (x.uid.len > 0) x else y;
    const bare = if (x.uid.len > 0) y else x;
    return std.mem.endsWith(u8, named.uid, suffix) and std.mem.eql(u8, named.uid[0 .. named.uid.len - suffix.len], bare.id);
}

/// What an editor does not show must survive an edit. `new` is `old` as just edited.
pub fn carryOver(old: *const Event, new: *Event) void {
    new.uid = old.uid;
    new.recurrence = old.recurrence;
    // The rule and the skipped days belong to the series: moving its first day (DTSTART is only the first
    // occurrence, RFC 5545) keeps them. Only a different kind of repeat makes them meaningless.
    if (old.repeat == new.repeat) {
        new.rrule = old.rrule;
        new.except = old.except;
    }
}

/// Removes an event. Removing a series also removes its changed occurrences, which would otherwise stay
/// behind on their own. `all` is the loaded list that holds `ev`.
pub fn removeWithChanges(allocator: std.mem.Allocator, cfg: *config_mod.Config, all: []const Event, ev: *const Event) !void {
    if (ev.recurrence.len == 0) {
        for (all) |*other| {
            if (other.source.len == 0 and other.recurrence.len > 0 and sameUid(ev, other)) try remove(allocator, cfg, other.id);
        }
    }
    try remove(allocator, cfg, ev.id);
}

/// Writes (or replaces) one event.
pub fn save(allocator: std.mem.Allocator, cfg: *config_mod.Config, ev: Event) !void {
    try saveMany(allocator, cfg, &.{ev});
}

/// Writes (or replaces) several events in one file write, so the panel
/// reloads its reminders once.
pub fn saveMany(allocator: std.mem.Allocator, cfg: *config_mod.Config, evs: []const Event) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = try a.alloc(config_mod.Config.GroupItem, evs.len);
    for (evs, 0..) |ev, i| items[i] = try pairsFor(a, ev);
    try cfg.setGroups(items);
}

pub fn remove(allocator: std.mem.Allocator, cfg: *config_mod.Config, id: []const u8) !void {
    const group = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ group_prefix, id }, 0);
    defer allocator.free(group);
    try cfg.removeGroup(group);
}

/// `remove` for several events, in one file write: a sync that drops thousands
/// would otherwise rewrite the whole file, and have the panel reload it, for each.
pub fn removeMany(allocator: std.mem.Allocator, cfg: *config_mod.Config, ids: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const groups = try a.alloc([:0]const u8, ids.len);
    for (ids, 0..) |id, i| groups[i] = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ group_prefix, id }, 0);
    try cfg.removeGroups(groups);
}

/// A new id from the clock: unique enough for one person's calendar.
pub fn newId(buf: []u8, micros: i64) []const u8 {
    return std.fmt.bufPrint(buf, "{x}", .{std.math.cast(u64, micros) orelse 0}) catch "0";
}

// ---- tests -----------------------------------------------------------------------------------

fn testEvent(date: Date, repeat: Repeat, remind: i32) Event {
    return .{ .id = "t", .title = "t", .date = date, .end_date = date, .repeat = repeat, .remind = remind, .start = 10 * 60 };
}

test "12-hour times" {
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("12:00 AM", formatTime12(&b, 0));
    try std.testing.expectEqualStrings("12:05 PM", formatTime12(&b, 12 * 60 + 5));
    try std.testing.expectEqualStrings("2:30 PM", formatTime12(&b, 14 * 60 + 30));
    try std.testing.expectEqualStrings("11:59 PM", formatTime12(&b, 23 * 60 + 59));
}

test "colours" {
    try std.testing.expectEqual(Color.teal, Color.parse("teal"));
    try std.testing.expectEqual(Color.default, Color.parse("no such colour"));
}

test "text forms" {
    try std.testing.expect(parseDate("2026-02-29") == null);
    try std.testing.expect(parseDate("2028-02-29") != null);
    try std.testing.expectEqual(@as(?u16, 615), parseTime("10:15"));
    try std.testing.expect(parseTime("24:00") == null);
    // A sign is not a digit.
    try std.testing.expect(parseDate("+123-01-01") == null);
    try std.testing.expect(parseDate("-123-01-01") == null);
    try std.testing.expect(parseDate("2026-+1-01") == null);
    try std.testing.expect(parseTime("+1:30") == null);
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0999-01-05", formatDate(&b, .{ .year = 999, .month = 1, .day = 5 }));
}

test "repeats" {
    const base: Date = .{ .year = 2026, .month = 1, .day = 31 };
    var ev = testEvent(base, .weekly, -1);
    try std.testing.expect(occursOn(&ev, .{ .year = 2026, .month = 2, .day = 7 }));
    try std.testing.expect(!occursOn(&ev, .{ .year = 2026, .month = 2, .day = 8 }));
    try std.testing.expect(!occursOn(&ev, .{ .year = 2026, .month = 1, .day = 24 }));
    ev.repeat = .monthly;
    try std.testing.expect(!occursOn(&ev, .{ .year = 2026, .month = 2, .day = 28 })); // no 31st
    try std.testing.expect(occursOn(&ev, .{ .year = 2026, .month = 3, .day = 31 }));
    ev.repeat = .yearly;
    try std.testing.expect(occursOn(&ev, .{ .year = 2031, .month = 1, .day = 31 }));
}

test "an event spanning millennia is answered at once" {
    var ev = testEvent(.{ .year = 1, .month = 1, .day = 1 }, .none, -1);
    ev.end_date = .{ .year = 9999, .month = 12, .day = 31 };
    var n: i64 = 0;
    // A month's grid, many times over.
    while (n < 100_000) : (n += 1) try std.testing.expect(occursOn(&ev, Date.fromDays(20_000 + @mod(n, 42))));
    ev.end_date = .{ .year = 2000, .month = 1, .day = 1 };
    try std.testing.expect(!occursOn(&ev, .{ .year = 2026, .month = 11, .day = 1 }));
    // A rule that cannot be worked out shows its first day and no other.
    var odd = testEvent(.{ .year = 2026, .month = 11, .day = 3 }, .yearly, -1);
    odd.rrule = "FREQ=YEARLY;BYWEEKNO=45";
    try std.testing.expect(startsOn(&odd, odd.date));
    try std.testing.expect(!startsOn(&odd, .{ .year = 2027, .month = 11, .day = 3 }));
}

test "multi-day events" {
    var ev = testEvent(.{ .year = 2026, .month = 12, .day = 30 }, .none, -1);
    ev.end_date = .{ .year = 2027, .month = 1, .day = 2 };
    try std.testing.expect(occursOn(&ev, .{ .year = 2026, .month = 12, .day = 31 }));
    try std.testing.expect(occursOn(&ev, .{ .year = 2027, .month = 1, .day = 2 }));
    try std.testing.expect(!occursOn(&ev, .{ .year = 2027, .month = 1, .day = 3 }));
}

test "reminders fire once, in order" {
    const a = std.testing.allocator;
    const day: Date = .{ .year = 2026, .month = 11, .day = 1 };
    const events = [_]Event{
        testEvent(day, .none, 30), // 09:30
        testEvent(day, .daily, 0), // 10:00 every day
        testEvent(day, .none, -1), // no reminder
    };
    const base = day.days() * 1440;
    const fires = try firesBetween(a, &events, base, base + 1440);
    defer a.free(fires);
    try std.testing.expectEqual(@as(usize, 2), fires.len);
    try std.testing.expectEqual(base + 9 * 60 + 30, fires[0].at);
    try std.testing.expectEqual(base + 10 * 60, fires[1].at);
    // Nothing is repeated when the window moves on.
    const later = try firesBetween(a, &events, base + 10 * 60, base + 1440);
    defer a.free(later);
    try std.testing.expectEqual(@as(usize, 0), later.len);
    try std.testing.expectEqual(@as(?i64, base + 9 * 60 + 30), nextFire(&events, base, 30));
    try std.testing.expectEqual(@as(?i64, base + 1440 + 600), nextFire(&events, base + 600, 30));
}

test "what is saved is what is loaded" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/calendar.toml", .{tmp.sub_path}, 0);
    defer a.free(path);
    var cfg: config_mod.Config = .{ .allocator = a, .name = try a.dupe(u8, "calendar.toml"), .doc = try @import("toml").Document.init(a), .user_path_override = path };
    defer cfg.deinit();
    const day: Date = .{ .year = 2026, .month = 11, .day = 3 };
    var ev = testEvent(day, .weekly, 30);
    ev.all_day = true;
    ev.rrule = "FREQ=WEEKLY;COUNT=4";
    ev.except = "2026-11-10";
    ev.uid = "series@elsewhere";
    ev.recurrence = "2026-11-17";
    ev.title = "He said \"hi\" \\ and #1\tnext";
    ev.location = "Room \"B\"\nsecond line";
    ev.notes = "line one\nline two with 'quotes', \"double\", a \\ and [brackets] = x # not a comment";
    ev.end_date = .{ .year = 2026, .month = 11, .day = 5 };
    ev.start = 7 * 60 + 5;
    ev.end = 18 * 60 + 45;
    ev.color = .purple;
    var plain = testEvent(day, .none, -1);
    plain.id = "plain";
    try saveMany(a, &cfg, &.{ ev, plain });
    var list = try load(a, &cfg);
    defer list.deinit();
    try expectSameEvent(ev, list.find("t").?.*);
    try expectSameEvent(plain, list.find("plain").?.*);
}

/// Every field a calendar.toml keeps, compared (`source` is not stored there).
fn expectSameEvent(want: Event, got: Event) !void {
    const t = std.testing;
    try t.expectEqualStrings(want.id, got.id);
    try t.expectEqualStrings(want.uid, got.uid);
    try t.expectEqualStrings(want.title, got.title);
    try t.expectEqualStrings(want.location, got.location);
    try t.expectEqualStrings(want.notes, got.notes);
    try t.expect(want.date.eql(got.date));
    try t.expect(want.end_date.eql(got.end_date));
    try t.expectEqual(want.all_day, got.all_day);
    try t.expectEqual(want.start, got.start);
    try t.expectEqual(want.end, got.end);
    try t.expectEqual(want.repeat, got.repeat);
    try t.expectEqual(want.color, got.color);
    try t.expectEqual(want.remind, got.remind);
    try t.expectEqualStrings(want.rrule, got.rrule);
    try t.expectEqualStrings(want.except, got.except);
    try t.expectEqualStrings(want.recurrence, got.recurrence);
}

test "removeMany takes events away in one file write" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/calendar.toml", .{tmp.sub_path}, 0);
    defer a.free(path);
    var cfg: config_mod.Config = .{ .allocator = a, .name = try a.dupe(u8, "calendar.toml"), .doc = try @import("toml").Document.init(a), .user_path_override = path };
    defer cfg.deinit();
    const day: Date = .{ .year = 2026, .month = 11, .day = 3 };
    var one = testEvent(day, .none, -1);
    one.id = "one";
    var two = one;
    two.id = "two";
    var three = one;
    three.id = "three";
    try saveMany(a, &cfg, &.{ one, two, three });
    try removeMany(a, &cfg, &.{ "one", "three", "missing" });
    var list = try load(a, &cfg);
    defer list.deinit();
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expect(list.find("two") != null);
}

test "events written with quoted values are read as they were meant" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/calendar.toml", .{tmp.sub_path}, 0);
    defer a.free(path);
    try @import("fsio.zig").writeFileAtomic(path, "[\"event.old\"]\ntitle = \"x\"\ndate = \"2026-11-03\"\nall-day = \"true\"\nremind = \"30\"\n");
    var cfg: config_mod.Config = .{ .allocator = a, .name = try a.dupe(u8, "calendar.toml"), .doc = try @import("toml").Document.init(a), .user_path_override = path };
    defer cfg.deinit();
    try cfg.reload();
    var list = try load(a, &cfg);
    defer list.deinit();
    try std.testing.expect(list.find("old").?.all_day);
    try std.testing.expectEqual(@as(i32, 30), list.find("old").?.remind);
}

test "a series with a rule and skipped days falls only where it should" {
    // Every other Tuesday, three times: Nov 3, 17 and Dec 1; Nov 17 is removed.
    var ev = testEvent(.{ .year = 2026, .month = 11, .day = 3 }, .weekly, -1);
    ev.rrule = "FREQ=WEEKLY;INTERVAL=2;COUNT=3";
    ev.except = "2026-11-17";
    var days: [3]Date = undefined;
    var n: usize = 0;
    var dn = ev.date.days() - 7;
    while (dn < ev.date.days() + 90) : (dn += 1) {
        if (!startsOn(&ev, Date.fromDays(dn))) continue;
        days[n] = Date.fromDays(dn);
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expect(days[0].eql(ev.date));
    try std.testing.expect(days[1].eql(.{ .year = 2026, .month = 12, .day = 1 }));
}

test "an edit keeps what the editor does not show" {
    var old = testEvent(.{ .year = 2026, .month = 11, .day = 3 }, .weekly, -1);
    old.uid = "u@x";
    old.rrule = "FREQ=WEEKLY;COUNT=4";
    old.except = "2026-11-10";
    var same = testEvent(old.date, .weekly, 10);
    carryOver(&old, &same);
    try std.testing.expectEqualStrings("u@x", same.uid);
    try std.testing.expectEqualStrings(old.rrule, same.rrule);
    var daily = testEvent(old.date, .daily, 10);
    carryOver(&old, &daily);
    try std.testing.expectEqualStrings("u@x", daily.uid);
    try std.testing.expectEqualStrings("", daily.rrule);
    try std.testing.expectEqualStrings("", daily.except);
    // Only the first day moved: the rule and the skipped days stay.
    var moved = testEvent(.{ .year = 2026, .month = 11, .day = 4 }, .weekly, 10);
    carryOver(&old, &moved);
    try std.testing.expectEqualStrings("FREQ=WEEKLY;COUNT=4", moved.rrule);
    try std.testing.expectEqualStrings("2026-11-10", moved.except);
    try std.testing.expectEqualStrings("u@x", moved.uid);
}

test "an early reminder reaches back over midnight" {
    const a = std.testing.allocator;
    var ev = testEvent(.{ .year = 2026, .month = 11, .day = 2 }, .none, 60 * 12); // 10:00 - 12h
    ev.start = 6 * 60; // 06:00 - 12h = 18:00 the day before
    const events = [_]Event{ev};
    const base = Date.days(.{ .year = 2026, .month = 11, .day = 1 }) * 1440;
    const fires = try firesBetween(a, &events, base, base + 1440);
    defer a.free(fires);
    try std.testing.expectEqual(@as(usize, 1), fires.len);
    try std.testing.expectEqual(base + 18 * 60, fires[0].at);
}

test "several reminders: each fires, once, in order, and the list is tidy" {
    const a = std.testing.allocator;
    var ev = testEvent(.{ .year = 2026, .month = 12, .day = 30 }, .none, 60);
    ev.remind_more = "1440, 15,60,bad,-3,99999999";
    var buf: [max_leads]i32 = undefined;
    const got = leads(&ev, &buf);
    // 60 (main), 1440, 15, and the huge one cut to a week; the repeat of 60, the word and the negative are dropped.
    try std.testing.expectEqualSlices(i32, &.{ 60, 1440, 15, max_remind }, got);
    const day = ev.date.days();
    const fires = try firesBetween(a, &.{ev}, day * 1440 - 20000, day * 1440 + 600);
    defer a.free(fires);
    try std.testing.expectEqual(@as(usize, 4), fires.len);
    try std.testing.expectEqual(@as(i32, max_remind), fires[0].lead);
    try std.testing.expectEqual(@as(i32, 15), fires[3].lead);
    try std.testing.expectEqual(day * 1440 + 600 - 15, fires[3].at);
    // The next one after the first is the 1-day-before one.
    try std.testing.expectEqual(day * 1440 + 600 - 1440, nextFire(&.{ev}, fires[0].at, 30).?);
}

test "fuzz: leads never exceed the cap and are unique" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var text: [64]u8 = undefined;
            const n = smith.slice(&text);
            var ev = testEvent(.{ .year = 2026, .month = 12, .day = 30 }, .none, smith.valueRangeAtMost(i32, -2, 5000));
            ev.remind_more = text[0..n];
            var buf: [max_leads]i32 = undefined;
            const got = leads(&ev, &buf);
            try std.testing.expect(got.len <= max_leads);
            for (got, 0..) |g, i| {
                try std.testing.expect(g >= 0 and g <= max_remind);
                for (got[0..i]) |h| try std.testing.expect(g != h);
            }
        }
    }.run, .{ .corpus = &.{ "", "60,1440", "1,1,1,1,1,1,1,1,1", ",,,", "-1,zz,99999999999" } });
}

// A stand-in zone for tests: "Far/East" is 14 hours ahead of the computer, "Far/West" 8 behind.
fn fakeZone(name: []const u8, wall: i64) ?i64 {
    if (std.mem.eql(u8, name, "Far/East")) return wall - 14 * 60;
    if (std.mem.eql(u8, name, "Far/West")) return wall + 8 * 60;
    return null;
}

test "an event in another zone lands on this computer's day and hour" {
    tz_hook = &fakeZone;
    defer tz_hook = null;
    // 08:00 on the 30th in a zone 14 hours ahead is 18:00 on the 29th here.
    var ev = testEvent(.{ .year = 2026, .month = 12, .day = 30 }, .none, -1);
    ev.tz = "Far/East";
    ev.start = 8 * 60;
    ev.end = 9 * 60;
    try std.testing.expect(zoned(&ev));
    try std.testing.expect(occursOn(&ev, .{ .year = 2026, .month = 12, .day = 29 }));
    try std.testing.expect(!occursOn(&ev, .{ .year = 2026, .month = 12, .day = 30 }));
    const ls = localSpan(&ev, ev.date);
    try std.testing.expectEqual(civil.daysFromCivil(2026, 12, 29) * 1440 + 18 * 60, ls.start);
    // 20:00 in a zone 8 hours behind is 04:00 the next day here.
    ev.tz = "Far/West";
    ev.start = 20 * 60;
    ev.end = 21 * 60;
    try std.testing.expect(occursOn(&ev, .{ .year = 2026, .month = 12, .day = 31 }));
    try std.testing.expect(!occursOn(&ev, .{ .year = 2026, .month = 12, .day = 30 }));
    // Without the zone database it is the computer's own time.
    tz_hook = null;
    try std.testing.expect(occursOn(&ev, .{ .year = 2026, .month = 12, .day = 30 }));
}

test "a zoned event's reminder is due when its local start minus the lead is" {
    tz_hook = &fakeZone;
    defer tz_hook = null;
    var ev = testEvent(.{ .year = 2026, .month = 12, .day = 30 }, .none, 30);
    ev.tz = "Far/East"; // 18:00 on the 29th here
    ev.start = 8 * 60;
    ev.end = 9 * 60;
    const a = std.testing.allocator;
    const local_start = civil.daysFromCivil(2026, 12, 29) * 1440 + 18 * 60;
    const fires = try firesBetween(a, &.{ev}, local_start - 600, local_start);
    defer a.free(fires);
    try std.testing.expectEqual(@as(usize, 1), fires.len);
    try std.testing.expectEqual(local_start - 30, fires[0].at);
    try std.testing.expectEqual(local_start - 30, nextFire(&.{ev}, local_start - 600, 5).?);
}

test "a repeating zoned event keeps its own wall time" {
    tz_hook = &fakeZone;
    defer tz_hook = null;
    var ev = testEvent(.{ .year = 2026, .month = 12, .day = 30 }, .weekly, -1);
    ev.tz = "Far/East";
    ev.start = 8 * 60;
    ev.end = 9 * 60;
    // Weekly from the 30th: the 29th here, then Jan 5.
    try std.testing.expect(occursOn(&ev, .{ .year = 2027, .month = 1, .day = 5 }));
    try std.testing.expect(!occursOn(&ev, .{ .year = 2027, .month = 1, .day = 6 }));
}

test "fuzz: an event is on exactly the days its local span touches" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            tz_hook = &fakeZone;
            defer tz_hook = null;
            const date = Date.fromDays(smith.valueRangeAtMost(i64, 19000, 21000));
            var ev = testEvent(date, .none, -1);
            ev.tz = if (smith.value(bool)) "Far/East" else "Far/West";
            ev.start = smith.valueRangeAtMost(u16, 0, 1439);
            ev.end = smith.valueRangeAtMost(u16, 0, 1439);
            ev.end_date = date.addDays(smith.valueRangeAtMost(i64, 0, 2));
            const ls = localSpan(&ev, ev.date);
            try std.testing.expect(ls.end >= ls.start);
            const first_local = @divFloor(ls.start, 1440);
            // Its first local day is a day it is on; the day before is not (unless it is empty and exactly midnight).
            try std.testing.expect(occursOn(&ev, Date.fromDays(first_local)));
            try std.testing.expect(!occursOn(&ev, Date.fromDays(first_local - 1)));
            var d = first_local;
            const last_local = @divFloor(@max(ls.end - 1, ls.start), 1440);
            while (d <= last_local) : (d += 1) try std.testing.expect(occursOn(&ev, Date.fromDays(d)));
            try std.testing.expect(!occursOn(&ev, Date.fromDays(last_local + 1)));
        }
    }.run, .{ .corpus = &.{ "", "\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a" } });
}
