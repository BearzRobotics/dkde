// SPDX-License-Identifier: GPL-2.0-or-later
//! The local calendars of dkde-calendar ("Work", "Personal", "Clients"): a name and a colour each, kept as
//! `["cal.ID"]` groups of calendar.toml. An event says which one it is on by id. Which are hidden is
//! `[view] hidden`. All of it is plain data so it can be tested without a window.

const std = @import("std");
const common = @import("common");

const events = common.events;
const Config = common.Config;

pub const group_prefix = "cal.";

pub const Calendar = struct {
    id: []const u8,
    name: []const u8,
    color: events.Color = .default,
};

pub const List = struct {
    arena: std.heap.ArenaAllocator,
    items: []Calendar,

    pub fn deinit(self: *List) void {
        self.arena.deinit();
    }

    pub fn find(self: *const List, id: []const u8) ?*const Calendar {
        for (self.items) |*c| if (std.mem.eql(u8, c.id, id)) return c;
        return null;
    }
};

pub const max_calendars = 64;

pub fn load(allocator: std.mem.Allocator, cfg: *const Config) !List {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const ids = try cfg.groupsWithPrefix(allocator, group_prefix);
    defer common.config.freeStringList(allocator, ids);
    var items: std.ArrayList(Calendar) = .empty;
    for (ids) |id| {
        if (items.items.len >= max_calendars) break;
        if (!validId(id)) continue;
        const group = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ group_prefix, id }, 0);
        defer allocator.free(group);
        const name = try cfg.getString(a, group, "name", id);
        const color = try cfg.getString(allocator, group, "color", "default");
        defer allocator.free(color);
        try items.append(a, .{ .id = try a.dupe(u8, id), .name = if (name.len > 0) name else try a.dupe(u8, id), .color = events.Color.parse(color) });
    }
    std.mem.sort(Calendar, items.items, {}, struct {
        fn less(_: void, x: Calendar, y: Calendar) bool {
            return std.ascii.lessThanIgnoreCase(x.name, y.name);
        }
    }.less);
    return .{ .arena = arena, .items = try items.toOwnedSlice(a) };
}

/// An id is a short word of letters, digits, "-" and "_": safe in a group name and in an .ics file.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 40) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

/// The id a new calendar of this name gets: its letters and digits in lower case, made different from `taken`.
pub fn idFor(allocator: std.mem.Allocator, name: []const u8, taken: []const Calendar) ![]u8 {
    var base: std.ArrayList(u8) = .empty;
    defer base.deinit(allocator);
    for (name) |c| {
        if (base.items.len >= 24) break;
        if (std.ascii.isAlphanumeric(c)) try base.append(allocator, std.ascii.toLower(c)) else if (base.items.len > 0 and base.items[base.items.len - 1] != '-') try base.append(allocator, '-');
    }
    while (base.items.len > 0 and base.items[base.items.len - 1] == '-') _ = base.pop();
    if (base.items.len == 0) try base.appendSlice(allocator, "calendar");
    var n: u32 = 1;
    while (true) : (n += 1) {
        const id = if (n == 1) try allocator.dupe(u8, base.items) else try std.fmt.allocPrint(allocator, "{s}-{d}", .{ base.items, n });
        var clash = false;
        for (taken) |t| if (std.mem.eql(u8, t.id, id)) {
            clash = true;
        };
        if (!clash) return id;
        allocator.free(id);
    }
}

pub fn save(allocator: std.mem.Allocator, cfg: *Config, cal: Calendar) !void {
    if (!validId(cal.id)) return error.BadId;
    const group = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ group_prefix, cal.id }, 0);
    defer allocator.free(group);
    const name = try allocator.dupeSentinel(u8, cal.name, 0);
    defer allocator.free(name);
    try cfg.setString(group, "name", name);
    const color = try allocator.dupeSentinel(u8, cal.color.name(), 0);
    defer allocator.free(color);
    try cfg.setString(group, "color", color);
}

pub fn remove(allocator: std.mem.Allocator, cfg: *Config, id: []const u8) !void {
    if (!validId(id)) return error.BadId;
    const group = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ group_prefix, id }, 0);
    defer allocator.free(group);
    try cfg.removeGroup(group);
}

/// The colour an event is drawn in: its own if it has one, else its calendar's.
pub fn colorOf(list: *const List, ev: *const events.Event) events.Color {
    if (ev.color != .default) return ev.color;
    if (ev.calendar.len > 0) if (list.find(ev.calendar)) |c| return c.color;
    return .default;
}

/// Whether the event is shown given the hidden calendar ids (a comma list). Events of no calendar always are.
pub fn isHidden(hidden: []const u8, ev: *const events.Event) bool {
    return keyHidden(hidden, if (ev.source.len > 0) ev.source else ev.calendar);
}

/// Whether the calendar with this id (empty: the default one, never hidden) is in the hidden list.
pub fn keyHidden(hidden: []const u8, key: []const u8) bool {
    if (hidden.len == 0) return false;
    if (key.len == 0) return false;
    var it = std.mem.tokenizeScalar(u8, hidden, ',');
    while (it.next()) |h| if (std.mem.eql(u8, h, key)) return true;
    return false;
}

// ---- tests -----------------------------------------------------------------------------------------

test "ids" {
    const a = std.testing.allocator;
    try std.testing.expect(validId("work") and validId("a-1_b"));
    try std.testing.expect(!validId("") and !validId("a b") and !validId("a.b") and !validId("../x") and !validId("a]"));
    const taken = [_]Calendar{ .{ .id = "work", .name = "Work" }, .{ .id = "work-2", .name = "Work" } };
    const id = try idFor(a, "  Work!! ", &taken);
    defer a.free(id);
    try std.testing.expectEqualStrings("work-3", id);
    const odd = try idFor(a, "***", &.{});
    defer a.free(odd);
    try std.testing.expectEqualStrings("calendar", odd);
}

test "colour: the event's own, else the calendar's" {
    var list: List = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .items = undefined };
    defer list.deinit();
    list.items = try list.arena.allocator().dupe(Calendar, &.{.{ .id = "work", .name = "Work", .color = .blue }});
    const plain: events.Event = .{ .id = "1", .title = "", .date = undefined, .end_date = undefined, .calendar = "work" };
    try std.testing.expectEqual(events.Color.blue, colorOf(&list, &plain));
    var own = plain;
    own.color = .red;
    try std.testing.expectEqual(events.Color.red, colorOf(&list, &own));
    var gone = plain;
    gone.calendar = "deleted";
    try std.testing.expectEqual(events.Color.default, colorOf(&list, &gone));
}

test "hidden" {
    const on_work: events.Event = .{ .id = "1", .title = "", .date = undefined, .end_date = undefined, .calendar = "work" };
    const none: events.Event = .{ .id = "2", .title = "", .date = undefined, .end_date = undefined };
    const feed: events.Event = .{ .id = "3", .title = "", .date = undefined, .end_date = undefined, .source = "acct1" };
    try std.testing.expect(isHidden("work,acct1", &on_work));
    try std.testing.expect(isHidden("work,acct1", &feed));
    try std.testing.expect(!isHidden("work,acct1", &none));
    try std.testing.expect(!isHidden("", &on_work));
    try std.testing.expect(!isHidden("wor", &on_work));
}

test "fuzz: ids made from any name are valid and unique" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const a = std.testing.allocator;
            var buf: [40]u8 = undefined;
            const n = smith.slice(&buf);
            var taken: [3]Calendar = undefined;
            var made: [3][]u8 = undefined;
            for (0..3) |i| {
                made[i] = try idFor(a, buf[0..n], taken[0..i]);
                taken[i] = .{ .id = made[i], .name = "" };
                try std.testing.expect(validId(made[i]));
                for (made[0..i]) |m| try std.testing.expect(!std.mem.eql(u8, m, made[i]));
            }
            for (made) |m| a.free(m);
        }
    }.run, .{ .corpus = &.{ "", "Work", "***", "\xff\xfe a" } });
}
