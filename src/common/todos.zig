// SPDX-License-Identifier: GPL-2.0-or-later
//! To-dos of dkde-calendar: things to do, with or without a due day. Kept in calendar.toml as `["todo.ID"]`
//! groups beside the events, and written to and read from .ics files as VTODO. Pure data: no window.

const std = @import("std");
const config_mod = @import("config.zig");
const events = @import("events.zig");
const ics = @import("ics.zig");

const Date = events.Date;

pub const group_prefix = "todo.";

/// What iCalendar calls PRIORITY: 1 is highest. Kept as a few steps.
pub const Priority = enum {
    none,
    high,
    medium,
    low,

    pub fn name(self: Priority) [:0]const u8 {
        return @tagName(self);
    }

    pub fn parse(text: []const u8) Priority {
        return std.meta.stringToEnum(Priority, text) orelse .none;
    }

    /// iCalendar's PRIORITY number: 0 undefined, 1-4 high, 5 medium, 6-9 low.
    pub fn fromIcal(n: u8) Priority {
        return switch (n) {
            1...4 => .high,
            5 => .medium,
            6...9 => .low,
            else => .none,
        };
    }

    pub fn toIcal(self: Priority) u8 {
        return switch (self) {
            .none => 0,
            .high => 1,
            .medium => 5,
            .low => 9,
        };
    }
};

pub const Todo = struct {
    id: []const u8,
    uid: []const u8 = "",
    title: []const u8,
    notes: []const u8 = "",
    /// The day it is due, if any.
    due: ?Date = null,
    /// The time of day it is due, in minutes; only with a due day.
    due_time: ?u16 = null,
    priority: Priority = .none,
    done: bool = false,
    /// The day it was ticked off.
    completed: ?Date = null,
    calendar: []const u8 = "",
    categories: []const u8 = "",
};

pub const List = struct {
    arena: std.heap.ArenaAllocator,
    items: []Todo,

    pub fn deinit(self: *List) void {
        self.arena.deinit();
    }

    pub fn find(self: *const List, id: []const u8) ?*const Todo {
        for (self.items) |*t| if (std.mem.eql(u8, t.id, id)) return t;
        return null;
    }
};

/// The most to-dos read from one file or one .ics.
pub const max_todos = 20_000;

// ---- order --------------------------------------------------------------------------------------

/// Open ones before done ones; then by due day (those with none last), time, priority (high first) and title.
pub fn lessThan(_: void, x: Todo, y: Todo) bool {
    if (x.done != y.done) return !x.done;
    if (x.done) {
        // Done ones: the most recently completed first.
        const xc: i64 = if (x.completed) |d| d.days() else std.math.minInt(i64);
        const yc: i64 = if (y.completed) |d| d.days() else std.math.minInt(i64);
        if (xc != yc) return xc > yc;
    }
    const xd: i64 = if (x.due) |d| d.days() else std.math.maxInt(i64);
    const yd: i64 = if (y.due) |d| d.days() else std.math.maxInt(i64);
    if (xd != yd) return xd < yd;
    const xt: i32 = if (x.due_time) |t| t else 24 * 60;
    const yt: i32 = if (y.due_time) |t| t else 24 * 60;
    if (xt != yt) return xt < yt;
    const xp = priorityRank(x.priority);
    const yp = priorityRank(y.priority);
    if (xp != yp) return xp < yp;
    return std.ascii.lessThanIgnoreCase(x.title, y.title);
}

fn priorityRank(p: Priority) u8 {
    return switch (p) {
        .high => 0,
        .medium => 1,
        .low => 2,
        .none => 3,
    };
}

pub fn sort(items: []Todo) void {
    std.mem.sort(Todo, items, {}, lessThan);
}

/// Whether an open to-do is past its due day (or time, when `now_minute` is given for today).
pub fn overdue(t: *const Todo, today: Date, now_minute: u16) bool {
    if (t.done) return false;
    const due = t.due orelse return false;
    if (due.days() < today.days()) return true;
    if (due.days() == today.days()) if (t.due_time) |at| return at < now_minute;
    return false;
}

/// Whether the words of `query` (any case, all of them) are in the title, notes or labels.
pub fn matches(t: *const Todo, query: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, query, " \t");
    while (it.next()) |w| {
        if (std.ascii.findIgnoreCase(t.title, w) == null and
            std.ascii.findIgnoreCase(t.notes, w) == null and
            std.ascii.findIgnoreCase(t.categories, w) == null) return false;
    }
    return true;
}

// ---- calendar.toml --------------------------------------------------------------------------------

/// When an open to-do with a due day and time falls due, in minutes since 1970-01-01 00:00 local time (the clock of
/// `events.firesBetween`). Null for one that is done or has no due time: a to-do with only a day does not ring.
pub fn dueMinute(t: *const Todo) ?i64 {
    if (t.done) return null;
    const day = t.due orelse return null;
    const time = t.due_time orelse return null;
    return day.days() * 1440 + time;
}

/// The indexes of the to-dos that fall due in `(after, upto]`, in time order.
pub fn dueBetween(allocator: std.mem.Allocator, list: []const Todo, after: i64, upto: i64) ![]usize {
    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(allocator);
    for (list, 0..) |*t, i| {
        const at = dueMinute(t) orelse continue;
        if (at > after and at <= upto) try out.append(allocator, i);
    }
    std.mem.sort(usize, out.items, list, struct {
        fn less(l: []const Todo, a: usize, b: usize) bool {
            return dueMinute(&l[a]).? < dueMinute(&l[b]).?;
        }
    }.less);
    return out.toOwnedSlice(allocator);
}

/// The earliest due time after `after`, if any.
pub fn nextDue(list: []const Todo, after: i64) ?i64 {
    var best: ?i64 = null;
    for (list) |*t| {
        const at = dueMinute(t) orelse continue;
        if (at > after and (best == null or at < best.?)) best = at;
    }
    return best;
}

pub fn load(allocator: std.mem.Allocator, cfg: *const config_mod.Config) !List {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const ids = try cfg.groupsWithPrefix(allocator, group_prefix);
    defer config_mod.freeStringList(allocator, ids);
    var items: std.ArrayList(Todo) = .empty;
    for (ids) |id| {
        if (items.items.len >= max_todos) break;
        const group = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ group_prefix, id }, 0);
        defer allocator.free(group);
        const due_text = try cfg.getString(allocator, group, "due", "");
        defer allocator.free(due_text);
        const time_text = try cfg.getString(allocator, group, "due-time", "");
        defer allocator.free(time_text);
        const done_text = try cfg.getString(allocator, group, "completed", "");
        defer allocator.free(done_text);
        const prio_text = try cfg.getString(allocator, group, "priority", "none");
        defer allocator.free(prio_text);
        const due = events.parseDate(due_text);
        try items.append(a, .{
            .id = try a.dupe(u8, id),
            .uid = try cfg.getString(a, group, "uid", ""),
            .title = try cfg.getString(a, group, "title", ""),
            .notes = try cfg.getString(a, group, "notes", ""),
            .due = due,
            .due_time = if (due != null) events.parseTime(time_text) else null,
            .priority = Priority.parse(prio_text),
            .done = cfg.getBoolOrText(group, "done", false),
            .completed = events.parseDate(done_text),
            .calendar = try cfg.getString(a, group, "calendar", ""),
            .categories = try cfg.getString(a, group, "categories", ""),
        });
    }
    sort(items.items);
    return .{ .arena = arena, .items = try items.toOwnedSlice(a) };
}

fn pairsFor(a: std.mem.Allocator, t: Todo) !config_mod.Config.GroupItem {
    const Pair = config_mod.Config.Pair;
    const group = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ group_prefix, t.id }, 0);
    var pairs: std.ArrayList(Pair) = .empty;
    try pairs.appendSlice(a, &.{
        .{ .key = "title", .value = try a.dupeSentinel(u8, t.title, 0) },
        .{ .key = "done", .value = if (t.done) "true" else "false", .kind = .boolean },
        .{ .key = "priority", .value = try a.dupeSentinel(u8, t.priority.name(), 0) },
    });
    var db: [16]u8 = undefined;
    var tb: [8]u8 = undefined;
    // The group is replaced whole, so leaving a key out clears it.
    if (t.due) |d| {
        try pairs.append(a, .{ .key = "due", .value = try a.dupeSentinel(u8, events.formatDate(&db, d), 0) });
        if (t.due_time) |m| try pairs.append(a, .{ .key = "due-time", .value = try a.dupeSentinel(u8, events.formatTime(&tb, m), 0) });
    }
    if (t.completed) |d| try pairs.append(a, .{ .key = "completed", .value = try a.dupeSentinel(u8, events.formatDate(&db, d), 0) });
    for ([_]struct { [:0]const u8, []const u8 }{ .{ "uid", t.uid }, .{ "notes", t.notes }, .{ "calendar", t.calendar }, .{ "categories", t.categories } }) |extra| {
        if (extra[1].len > 0) try pairs.append(a, .{ .key = extra[0], .value = try a.dupeSentinel(u8, extra[1], 0) });
    }
    return .{ .group = group, .pairs = pairs.items };
}

pub fn saveMany(allocator: std.mem.Allocator, cfg: *config_mod.Config, todos: []const Todo) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = try a.alloc(config_mod.Config.GroupItem, todos.len);
    for (todos, 0..) |t, i| items[i] = try pairsFor(a, t);
    try cfg.setGroups(items);
}

pub fn save(allocator: std.mem.Allocator, cfg: *config_mod.Config, t: Todo) !void {
    try saveMany(allocator, cfg, &.{t});
}

pub fn remove(allocator: std.mem.Allocator, cfg: *config_mod.Config, id: []const u8) !void {
    const group = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ group_prefix, id }, 0);
    defer allocator.free(group);
    try cfg.removeGroup(group);
}

// ---- .ics -----------------------------------------------------------------------------------------

/// The VTODO blocks for `todos`, to go between BEGIN:VCALENDAR and END:VCALENDAR. `stamp` is DTSTAMP.
pub fn writeBlocks(allocator: std.mem.Allocator, todos: []const Todo, stamp: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (todos) |t| {
        try ics.line(&out, allocator, "BEGIN:VTODO");
        const uid = if (t.uid.len > 0) t.uid else try std.fmt.allocPrint(a, "{s}@dkde", .{t.id});
        try ics.line(&out, allocator, try std.fmt.allocPrint(a, "UID:{s}", .{try ics.escaped(a, uid)}));
        try ics.line(&out, allocator, try std.fmt.allocPrint(a, "DTSTAMP:{s}", .{stamp}));
        try ics.line(&out, allocator, try std.fmt.allocPrint(a, "SUMMARY:{s}", .{try ics.escaped(a, t.title)}));
        if (t.notes.len > 0) try ics.line(&out, allocator, try std.fmt.allocPrint(a, "DESCRIPTION:{s}", .{try ics.escaped(a, t.notes)}));
        if (t.due) |d| {
            if (t.due_time) |m| {
                try ics.line(&out, allocator, try std.fmt.allocPrint(a, "DUE:{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}00", .{ std.math.cast(u32, d.year) orelse 0, d.month, d.day, m / 60, m % 60 }));
            } else {
                try ics.line(&out, allocator, try std.fmt.allocPrint(a, "DUE;VALUE=DATE:{d:0>4}{d:0>2}{d:0>2}", .{ std.math.cast(u32, d.year) orelse 0, d.month, d.day }));
            }
        }
        if (t.priority != .none) try ics.line(&out, allocator, try std.fmt.allocPrint(a, "PRIORITY:{d}", .{t.priority.toIcal()}));
        try ics.line(&out, allocator, if (t.done) "STATUS:COMPLETED" else "STATUS:NEEDS-ACTION");
        if (t.done) if (t.completed) |d| {
            try ics.line(&out, allocator, try std.fmt.allocPrint(a, "COMPLETED:{d:0>4}{d:0>2}{d:0>2}T000000Z", .{ std.math.cast(u32, d.year) orelse 0, d.month, d.day }));
        };
        if (t.categories.len > 0) {
            var cats: std.ArrayList(u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, t.categories, ',');
            while (it.next()) |c| {
                if (cats.items.len > 0) try cats.append(a, ',');
                try cats.appendSlice(a, try ics.escaped(a, std.mem.trim(u8, c, " ")));
            }
            try ics.line(&out, allocator, try std.fmt.allocPrint(a, "CATEGORIES:{s}", .{cats.items}));
        }
        if (t.calendar.len > 0) try ics.line(&out, allocator, try std.fmt.allocPrint(a, "X-DKDE-CALENDAR:{s}", .{try ics.escaped(a, t.calendar)}));
        try ics.line(&out, allocator, "END:VTODO");
    }
    return out.toOwnedSlice(allocator);
}

/// The id of an imported to-do. One that went out of this program ("<id>@dkde") gets its own id back, so that
/// importing an export replaces the to-dos instead of doubling them; any other uid gives an id made from it, so
/// that importing the same file twice does too.
fn idFor(a: std.mem.Allocator, uid: []const u8, title: []const u8, seq: u32) ![]const u8 {
    const suffix = "@dkde";
    if (std.mem.endsWith(u8, uid, suffix) and uid.len > suffix.len and uid.len - suffix.len <= 40) {
        const own = uid[0 .. uid.len - suffix.len];
        var ok = true;
        for (own) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') {
            ok = false;
        };
        if (ok) return a.dupe(u8, own);
    }
    if (uid.len > 0) return std.fmt.allocPrint(a, "u{x:0>16}", .{std.hash.Wyhash.hash(0, uid)});
    return std.fmt.allocPrint(a, "n{x:0>16}-{d}", .{ std.hash.Wyhash.hash(1, title), seq });
}

const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    todos: []Todo,

    pub fn deinit(self: *Parsed) void {
        self.arena.deinit();
    }
};
pub const ParsedList = Parsed;

fn stampDate(text: []const u8) ?Date {
    if (text.len < 8) return null;
    for (text[0..8]) |c| if (!std.ascii.isDigit(c)) return null;
    const y = std.fmt.parseInt(i32, text[0..4], 10) catch return null;
    const m = std.fmt.parseInt(u8, text[4..6], 10) catch return null;
    const d = std.fmt.parseInt(u8, text[6..8], 10) catch return null;
    if (y < 1 or m < 1 or m > 12 or d < 1 or d > @import("civil.zig").daysInMonth(y, m)) return null;
    return .{ .year = y, .month = m, .day = d };
}

fn stampTime(text: []const u8) ?u16 {
    if (text.len < 13 or text[8] != 'T') return null;
    for (text[9..13]) |c| if (!std.ascii.isDigit(c)) return null;
    const h = std.fmt.parseInt(u16, text[9..11], 10) catch return null;
    const m = std.fmt.parseInt(u16, text[11..13], 10) catch return null;
    if (h > 23 or m > 59) return null;
    return h * 60 + m;
}

/// The VTODOs of an .ics text. A due time in UTC ("...Z") is taken to the computer's clock with `utc_to_local`
/// (wall minutes in, wall minutes out; null keeps it as written).
pub fn parse(allocator: std.mem.Allocator, text_in: []const u8, utc_to_local: ?*const fn (i64) i64) !Parsed {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    // calendar.toml wants UTF-8: a Latin-1 file must not make the save fail.
    const text = if (std.unicode.utf8ValidateSlice(text_in)) text_in else try @import("ics.zig").validUtf8(a, text_in);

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

    var out: std.ArrayList(Todo) = .empty;
    var cur: ?Todo = null;
    var cats: std.ArrayList(u8) = .empty;
    var seq: u32 = 0;
    // Inside a VALARM the SUMMARY and DESCRIPTION are the alarm's, not the to-do's.
    var in_alarm = false;
    var lines = std.mem.splitScalar(u8, unfolded.items, '\n');
    while (lines.next()) |l| {
        if (l.len == 0) continue;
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
        const name = head[0 .. std.mem.indexOfScalar(u8, head, ';') orelse head.len];
        if (std.ascii.eqlIgnoreCase(name, "BEGIN")) {
            if (std.ascii.eqlIgnoreCase(value, "VTODO")) {
                cur = .{ .id = "", .title = "" };
                cats = .empty;
                in_alarm = false;
            } else if (std.ascii.eqlIgnoreCase(value, "VALARM")) in_alarm = true;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(name, "END")) {
            if (std.ascii.eqlIgnoreCase(value, "VALARM")) in_alarm = false;
            if (std.ascii.eqlIgnoreCase(value, "VTODO")) if (cur) |done_todo| {
                var t = done_todo;
                cur = null;
                if (out.items.len >= max_todos) continue;
                t.categories = cats.items;
                seq += 1;
                t.id = try idFor(a, t.uid, t.title, seq);
                if (t.done and t.completed == null) t.completed = t.due;
                try out.append(a, t);
            };
            continue;
        }
        const t = if (cur) |*c| c else continue;
        if (in_alarm) continue;
        if (std.ascii.eqlIgnoreCase(name, "UID")) {
            t.uid = try ics.unescape(a, value);
        } else if (std.ascii.eqlIgnoreCase(name, "SUMMARY")) {
            t.title = try ics.unescape(a, value);
        } else if (std.ascii.eqlIgnoreCase(name, "DESCRIPTION")) {
            t.notes = try ics.unescape(a, value);
        } else if (std.ascii.eqlIgnoreCase(name, "DUE")) {
            var d = stampDate(value) orelse continue;
            var m = stampTime(value);
            if (m != null and value.len > 13 and value[value.len - 1] == 'Z') if (utc_to_local) |f| {
                const shifted = f(d.days() * 1440 + m.?);
                d = Date.fromDays(@divFloor(shifted, 1440));
                m = @intCast(@mod(shifted, 1440));
            };
            t.due = d;
            t.due_time = m;
        } else if (std.ascii.eqlIgnoreCase(name, "PRIORITY")) {
            t.priority = Priority.fromIcal(std.fmt.parseInt(u8, value, 10) catch 0);
        } else if (std.ascii.eqlIgnoreCase(name, "STATUS")) {
            if (std.ascii.eqlIgnoreCase(value, "COMPLETED")) t.done = true;
            if (std.ascii.eqlIgnoreCase(value, "CANCELLED")) t.done = true;
        } else if (std.ascii.eqlIgnoreCase(name, "COMPLETED")) {
            t.done = true;
            t.completed = stampDate(value);
        } else if (std.ascii.eqlIgnoreCase(name, "PERCENT-COMPLETE")) {
            if ((std.fmt.parseInt(u8, value, 10) catch 0) >= 100) t.done = true;
        } else if (std.ascii.eqlIgnoreCase(name, "CATEGORIES")) {
            var parts = std.mem.splitScalar(u8, value, ',');
            while (parts.next()) |p| {
                const w = std.mem.trim(u8, try ics.unescape(a, p), " ");
                if (w.len == 0 or std.mem.indexOfScalar(u8, w, ',') != null) continue;
                if (cats.items.len > 0) try cats.append(a, ',');
                try cats.appendSlice(a, w);
            }
        } else if (std.ascii.eqlIgnoreCase(name, "X-DKDE-CALENDAR")) {
            t.calendar = try ics.unescape(a, value);
        }
    }
    sort(out.items);
    return .{ .arena = arena, .todos = try out.toOwnedSlice(a) };
}

// ---- tests ----------------------------------------------------------------------------------------

fn ymd(y: i32, m: u8, day: u8) Date {
    return .{ .year = y, .month = m, .day = day };
}

test "order: open before done, due first, then priority" {
    var list = [_]Todo{
        .{ .id = "a", .title = "no due" },
        .{ .id = "b", .title = "done", .done = true, .completed = ymd(2026, 12, 1) },
        .{ .id = "c", .title = "late", .due = ymd(2026, 12, 20) },
        .{ .id = "d", .title = "soon low", .due = ymd(2026, 12, 5), .priority = .low },
        .{ .id = "e", .title = "soon high", .due = ymd(2026, 12, 5), .priority = .high },
        .{ .id = "f", .title = "soon timed", .due = ymd(2026, 12, 5), .due_time = 9 * 60, .priority = .low },
    };
    sort(&list);
    const want = [_][]const u8{ "f", "e", "d", "c", "a", "b" };
    for (want, 0..) |id, i| try std.testing.expectEqualStrings(id, list[i].id);
}

test "overdue and matches" {
    const t: Todo = .{ .id = "x", .title = "Send invoice", .notes = "to Acme", .categories = "Client", .due = ymd(2026, 12, 23), .due_time = 9 * 60 };
    try std.testing.expect(overdue(&t, ymd(2026, 12, 24), 0));
    try std.testing.expect(overdue(&t, ymd(2026, 12, 23), 10 * 60));
    try std.testing.expect(!overdue(&t, ymd(2026, 12, 23), 8 * 60));
    try std.testing.expect(!overdue(&t, ymd(2026, 12, 22), 1000));
    var done = t;
    done.done = true;
    try std.testing.expect(!overdue(&done, ymd(2027, 1, 1), 0));
    try std.testing.expect(matches(&t, "invoice acme"));
    try std.testing.expect(matches(&t, "CLIENT"));
    try std.testing.expect(!matches(&t, "invoice bob"));
    try std.testing.expect(matches(&t, ""));
}

test "an alarm's text does not replace the to-do's" {
    var p = try parse(std.testing.allocator, "BEGIN:VTODO\r\nUID:x1\r\nSUMMARY:Pay rent\r\nBEGIN:VALARM\r\nACTION:DISPLAY\r\nDESCRIPTION:Reminder\r\nEND:VALARM\r\nDESCRIPTION:Real notes\r\nEND:VTODO\r\n", null);
    defer p.deinit();
    try std.testing.expectEqual(@as(usize, 1), p.todos.len);
    try std.testing.expectEqualStrings("Pay rent", p.todos[0].title);
    try std.testing.expectEqualStrings("Real notes", p.todos[0].notes);
}

test "priority numbers" {
    try std.testing.expectEqual(Priority.high, Priority.fromIcal(1));
    try std.testing.expectEqual(Priority.high, Priority.fromIcal(4));
    try std.testing.expectEqual(Priority.medium, Priority.fromIcal(5));
    try std.testing.expectEqual(Priority.low, Priority.fromIcal(9));
    try std.testing.expectEqual(Priority.none, Priority.fromIcal(0));
    try std.testing.expectEqual(Priority.none, Priority.fromIcal(200));
    inline for (.{ Priority.high, Priority.medium, Priority.low, Priority.none }) |p| try std.testing.expectEqual(p, Priority.fromIcal(p.toIcal()));
}

test "a to-do goes out as VTODO and comes back" {
    const a = std.testing.allocator;
    const todo: Todo = .{ .id = "t1", .title = "Call; Bob, now", .notes = "line one\nline two", .due = ymd(2026, 12, 30), .due_time = 14 * 60 + 5, .priority = .high, .done = true, .completed = ymd(2026, 12, 29), .calendar = "work", .categories = "Client,Urgent" };
    const open_one: Todo = .{ .id = "t2", .uid = "given@x", .title = "Plain" };
    const blocks = try writeBlocks(a, &.{ todo, open_one }, "20261201T000000Z");
    defer a.free(blocks);
    try std.testing.expect(std.mem.indexOf(u8, blocks, "DUE:20261230T140500") != null);
    try std.testing.expect(std.mem.indexOf(u8, blocks, "UID:given@x") != null);
    const text = try std.fmt.allocPrint(a, "BEGIN:VCALENDAR\r\nVERSION:2.0\r\n{s}END:VCALENDAR\r\n", .{blocks});
    defer a.free(text);
    var back = try parse(a, text, null);
    defer back.deinit();
    try std.testing.expectEqual(@as(usize, 2), back.todos.len);
    // Open ones sort first.
    try std.testing.expectEqualStrings("Plain", back.todos[0].title);
    const t = back.todos[1];
    try std.testing.expectEqualStrings("Call; Bob, now", t.title);
    try std.testing.expectEqualStrings("line one\nline two", t.notes);
    try std.testing.expectEqual(ymd(2026, 12, 30), t.due.?);
    try std.testing.expectEqual(@as(?u16, 14 * 60 + 5), t.due_time);
    try std.testing.expectEqual(Priority.high, t.priority);
    try std.testing.expect(t.done);
    try std.testing.expectEqual(ymd(2026, 12, 29), t.completed.?);
    try std.testing.expectEqualStrings("work", t.calendar);
    try std.testing.expectEqualStrings("Client,Urgent", t.categories);
}

test "foreign VTODOs: dates only, UTC due, percent complete, junk" {
    const a = std.testing.allocator;
    const text = "BEGIN:VCALENDAR\r\nBEGIN:VTODO\r\nUID:1\r\nSUMMARY:Pay rent\r\nDUE;VALUE=DATE:20261201\r\nPRIORITY:2\r\nEND:VTODO\r\n" ++
        "BEGIN:VTODO\r\nSUMMARY:Finished\r\nPERCENT-COMPLETE:100\r\nDUE:20261205T230000Z\r\nEND:VTODO\r\n" ++
        "BEGIN:VTODO\r\nSUMMARY:Bad date\r\nDUE:2026-13-45\r\nEND:VTODO\r\nBEGIN:VTODO\r\nSUMMARY:Cut off\r\n";
    const shift = struct {
        fn f(m: i64) i64 {
            return m + 120; // two hours ahead
        }
    }.f;
    var p = try parse(a, text, &shift);
    defer p.deinit();
    // The cut-off one is dropped (no END), the other three are kept.
    try std.testing.expectEqual(@as(usize, 3), p.todos.len);
    try std.testing.expectEqualStrings("Pay rent", p.todos[0].title);
    try std.testing.expectEqual(Priority.high, p.todos[0].priority);
    try std.testing.expectEqual(@as(?u16, null), p.todos[0].due_time);
    try std.testing.expectEqualStrings("Bad date", p.todos[1].title);
    try std.testing.expect(p.todos[1].due == null);
    const fin = p.todos[2];
    try std.testing.expect(fin.done);
    try std.testing.expectEqual(ymd(2026, 12, 6), fin.due.?);
    try std.testing.expectEqual(@as(?u16, 60), fin.due_time);
}

test "fuzz: parse never fails on any text, write then parse keeps titles" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const a = std.testing.allocator;
            var buf: [300]u8 = undefined;
            const n = smith.slice(&buf);
            var p = try parse(a, buf[0..n], null);
            p.deinit();
            // Any title survives a trip out and back (control characters aside).
            var title: [60]u8 = undefined;
            const tn = smith.slice(&title);
            for (title[0..tn]) |*c| if (c.* < 0x20 or c.* >= 0x7f) {
                c.* = 'x';
            };
            const todo: Todo = .{ .id = "f", .title = title[0..tn], .due = ymd(2026, 12, 30) };
            const blocks = try writeBlocks(a, &.{todo}, "20261201T000000Z");
            defer a.free(blocks);
            var back = try parse(a, blocks, null);
            defer back.deinit();
            try std.testing.expectEqual(@as(usize, 1), back.todos.len);
            try std.testing.expectEqualStrings(title[0..tn], back.todos[0].title);
        }
    }.run, .{ .corpus = &.{ "", "BEGIN:VTODO\nSUMMARY:x\nEND:VTODO", "BEGIN:VTODO\nDUE:20261230T2500\nEND:VTODO" } });
}

test "importing an export gives the same ids back; the same foreign file twice does too" {
    const a = std.testing.allocator;
    const mine: Todo = .{ .id = "abc123", .title = "Mine" };
    const blocks = try writeBlocks(a, &.{mine}, "20261201T000000Z");
    defer a.free(blocks);
    var back = try parse(a, blocks, null);
    defer back.deinit();
    try std.testing.expectEqualStrings("abc123", back.todos[0].id);
    const foreign = "BEGIN:VTODO\r\nUID:x@other\r\nSUMMARY:T\r\nEND:VTODO\r\nBEGIN:VTODO\r\nSUMMARY:No uid\r\nEND:VTODO\r\n";
    var p1 = try parse(a, foreign, null);
    defer p1.deinit();
    var p2 = try parse(a, foreign, null);
    defer p2.deinit();
    for (p1.todos, p2.todos) |x, y| try std.testing.expectEqualStrings(x.id, y.id);
    try std.testing.expect(!std.mem.eql(u8, p1.todos[0].id, p1.todos[1].id));
    // A hostile uid cannot make a bad id.
    var evil = try parse(a, "BEGIN:VTODO\r\nUID:a]\\n[b@dkde\r\nSUMMARY:T\r\nEND:VTODO\r\n", null);
    defer evil.deinit();
    for (evil.todos[0].id) |c| try std.testing.expect(std.ascii.isAlphanumeric(c) or c == '-' or c == '_');
}

test "to-dos ring once at their due time, and only when open and timed" {
    const a = std.testing.allocator;
    const day: Date = .{ .year = 2026, .month = 12, .day = 24 };
    const list = [_]Todo{
        .{ .id = "a", .title = "A", .due = day, .due_time = 600 },
        .{ .id = "b", .title = "B", .due = day, .due_time = 540 },
        .{ .id = "c", .title = "C", .due = day },
        .{ .id = "d", .title = "D", .due = day, .due_time = 570, .done = true },
        .{ .id = "e", .title = "E", .due_time = 570 },
    };
    const base = day.days() * 1440;
    const fires = try dueBetween(a, &list, base + 500, base + 600);
    defer a.free(fires);
    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, fires);
    const none = try dueBetween(a, &list, base + 600, base + 700);
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
    try std.testing.expectEqual(@as(?i64, base + 540), nextDue(&list, base));
    try std.testing.expectEqual(@as(?i64, base + 600), nextDue(&list, base + 540));
    try std.testing.expectEqual(@as(?i64, null), nextDue(&list, base + 600));
}

test "a to-do that is not UTF-8 is repaired" {
    var p = try parse(std.testing.allocator, "BEGIN:VTODO\r\nSUMMARY:caf\xe9\r\nEND:VTODO\r\n", null);
    defer p.deinit();
    try std.testing.expect(std.unicode.utf8ValidateSlice(p.todos[0].title));
}
