// SPDX-License-Identifier: GPL-2.0-or-later
//! The parts of the notification daemon that need no display: the actions a
//! program offers, the rules that decide whether a notice pops up, and the
//! history of what arrived. Kept apart so they can be tested and fuzzed.

const std = @import("std");

/// One button a program offers: `key` goes back to it, `label` is shown.
pub const Action = struct { key: []const u8, label: []const u8 };

pub const max_actions = 4;

/// Reads the flat `[key, label, key, label, ...]` list the specification
/// sends. The key "default" is what clicking the notice itself does, so it
/// gets no button. An odd last element, empty keys and empty labels are
/// dropped; at most `max_actions` buttons are kept. Slices point into `flat`.
pub fn parseActions(flat: []const []const u8, out: *[max_actions]Action) []const Action {
    var n: usize = 0;
    var i: usize = 0;
    while (i + 1 < flat.len and n < max_actions) : (i += 2) {
        const key = flat[i];
        const label = flat[i + 1];
        if (key.len == 0 or label.len == 0) continue;
        if (std.mem.eql(u8, key, "default")) continue;
        out[n] = .{ .key = key, .label = label };
        n += 1;
    }
    return out[0..n];
}

/// Whether the list holds the "default" action (a click on the notice).
pub fn hasDefault(flat: []const []const u8) bool {
    var i: usize = 0;
    while (i + 1 < flat.len) : (i += 2) {
        if (std.mem.eql(u8, flat[i], "default") and flat[i + 1].len > 0) return true;
    }
    return false;
}

pub const Rules = struct {
    /// Do Not Disturb: nothing pops up, everything is still kept in the history.
    dnd: bool = false,
    /// Programs whose notices never pop up (they are still in the history).
    muted: []const []const u8 = &.{},
    /// Critical notices pop up through Do Not Disturb.
    critical_breaks_dnd: bool = true,
};

pub const Decision = enum { show, quiet };

/// Whether a notice from `app` pops up. Matching is exact and ignores case.
pub fn decide(rules: Rules, app: []const u8, critical: bool) Decision {
    if (critical and rules.critical_breaks_dnd) return .show;
    if (rules.dnd) return .quiet;
    for (rules.muted) |m| {
        if (m.len > 0 and std.ascii.eqlIgnoreCase(m, app)) return .quiet;
    }
    return .show;
}

/// Where the toasts stack.
pub const Corner = enum {
    top_right,
    top_left,
    bottom_right,
    bottom_left,

    pub fn parse(text: []const u8) Corner {
        const names = [_]struct { []const u8, Corner }{
            .{ "top-right", .top_right },    .{ "top-left", .top_left },
            .{ "bottom-right", .bottom_right }, .{ "bottom-left", .bottom_left },
        };
        for (names) |n| if (std.mem.eql(u8, text, n[0])) return n[1];
        return .top_right;
    }
};

/// The popup time in milliseconds for a configured number of seconds: 0 means
/// "stays until closed"; a nonsense value gets the default.
pub fn timeoutMs(seconds: i32, default_ms: u32) u32 {
    if (seconds < 0 or seconds > 3600) return default_ms;
    return @as(u32, @intCast(seconds)) * 1000;
}

pub const Record = struct {
    id: u32,
    app: []u8,
    summary: []u8,
    body: []u8,
    icon: []u8,
    /// Seconds since the epoch.
    time: i64,
};

/// The most recent notices, newest first. Texts are copied and bounded.
pub const History = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Record) = .empty,
    limit: usize = 100,

    pub const text_limit = 1000;

    pub fn init(allocator: std.mem.Allocator) History {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *History) void {
        for (self.items.items) |r| self.freeRecord(r);
        self.items.deinit(self.allocator);
    }

    fn freeRecord(self: *History, r: Record) void {
        self.allocator.free(r.app);
        self.allocator.free(r.summary);
        self.allocator.free(r.body);
        self.allocator.free(r.icon);
    }

    fn cut(self: *History, text: []const u8) ![]u8 {
        var end = @min(text.len, text_limit);
        while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
        return self.allocator.dupe(u8, text[0..end]);
    }

    /// Adds a notice at the front; one with the same id replaces the earlier
    /// one (a program updating its notice). The oldest goes past the limit.
    pub fn add(self: *History, id: u32, app: []const u8, summary: []const u8, body: []const u8, icon: []const u8, time: i64) !void {
        self.removeId(id);
        const rec: Record = .{
            .id = id,
            .app = try self.cut(app),
            .summary = try self.cut(summary),
            .body = try self.cut(body),
            .icon = try self.cut(icon),
            .time = time,
        };
        self.items.insert(self.allocator, 0, rec) catch |err| {
            self.freeRecord(rec);
            return err;
        };
        while (self.items.items.len > self.limit) self.freeRecord(self.items.pop().?);
    }

    pub fn removeId(self: *History, id: u32) void {
        for (self.items.items, 0..) |r, i| if (r.id == id) {
            self.freeRecord(self.items.orderedRemove(i));
            return;
        };
    }

    pub fn clear(self: *History) void {
        for (self.items.items) |r| self.freeRecord(r);
        self.items.clearRetainingCapacity();
    }
};

/// "5 min ago" style age for the history list.
pub fn ageText(buf: []u8, now: i64, then: i64) []const u8 {
    const d: i64 = @max(0, now - then);
    if (d < 60) return "now";
    if (d < 3600) return std.fmt.bufPrint(buf, "{d} min ago", .{@divFloor(d, 60)}) catch "";
    if (d < 86400) return std.fmt.bufPrint(buf, "{d} h ago", .{@divFloor(d, 3600)}) catch "";
    return std.fmt.bufPrint(buf, "{d} d ago", .{@divFloor(d, 86400)}) catch "";
}

// ---- tests ------------------------------------------------------------------------------------

test "actions: pairs are read, default and broken ones are skipped" {
    var out: [max_actions]Action = undefined;
    const got = parseActions(&.{ "default", "Open", "reply", "Reply", "", "x", "mute", "", "odd" }, &out);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqualStrings("reply", got[0].key);
    try std.testing.expectEqualStrings("Reply", got[0].label);
    try std.testing.expect(hasDefault(&.{ "default", "Open" }));
    try std.testing.expect(!hasDefault(&.{ "default", "" }));
    try std.testing.expect(!hasDefault(&.{"default"}));
}

test "actions: at most max_actions buttons" {
    var out: [max_actions]Action = undefined;
    const got = parseActions(&.{ "a", "A", "b", "B", "c", "C", "d", "D", "e", "E" }, &out);
    try std.testing.expectEqual(@as(usize, max_actions), got.len);
}

test "rules: do not disturb and muted programs, critical gets through" {
    const muted = [_][]const u8{ "Chatty", "" };
    var r: Rules = .{ .muted = &muted };
    try std.testing.expectEqual(Decision.show, decide(r, "mail", false));
    try std.testing.expectEqual(Decision.quiet, decide(r, "chatty", false));
    try std.testing.expectEqual(Decision.show, decide(r, "chatty", true) );
    try std.testing.expectEqual(Decision.show, decide(r, "", false));
    r.dnd = true;
    try std.testing.expectEqual(Decision.quiet, decide(r, "mail", false));
    try std.testing.expectEqual(Decision.show, decide(r, "mail", true));
    r.critical_breaks_dnd = false;
    try std.testing.expectEqual(Decision.quiet, decide(r, "mail", true));
}

test "corner and timeout parse sanely" {
    try std.testing.expectEqual(Corner.bottom_left, Corner.parse("bottom-left"));
    try std.testing.expectEqual(Corner.top_right, Corner.parse("sideways"));
    try std.testing.expectEqual(@as(u32, 6000), timeoutMs(-1, 6000));
    try std.testing.expectEqual(@as(u32, 0), timeoutMs(0, 6000));
    try std.testing.expectEqual(@as(u32, 10000), timeoutMs(10, 6000));
    try std.testing.expectEqual(@as(u32, 6000), timeoutMs(999999, 6000));
}

test "history: newest first, same id replaces, limit holds, text is bounded" {
    var h = History.init(std.testing.allocator);
    defer h.deinit();
    h.limit = 3;
    try h.add(1, "a", "one", "", "", 10);
    try h.add(2, "a", "two", "", "", 20);
    try h.add(1, "a", "one again", "", "", 30);
    try std.testing.expectEqual(@as(usize, 2), h.items.items.len);
    try std.testing.expectEqualStrings("one again", h.items.items[0].summary);
    try h.add(3, "a", "three", "", "", 40);
    try h.add(4, "a", "four", "", "", 50);
    try std.testing.expectEqual(@as(usize, 3), h.items.items.len);
    try std.testing.expectEqual(@as(u32, 4), h.items.items[0].id);
    h.removeId(3);
    try std.testing.expectEqual(@as(usize, 2), h.items.items.len);
    h.clear();
    try std.testing.expectEqual(@as(usize, 0), h.items.items.len);

    var big_buf: [1600]u8 = undefined;
    for (0..800) |i| @memcpy(big_buf[2 * i ..][0..2], "\xc3\xa9");
    const big: []const u8 = &big_buf;
    try h.add(9, "a", big, big, "", 1);
    try std.testing.expect(h.items.items[0].body.len <= History.text_limit);
    try std.testing.expect(std.unicode.utf8ValidateSlice(h.items.items[0].body));
}

test "age text" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("now", ageText(&buf, 100, 90));
    try std.testing.expectEqualStrings("5 min ago", ageText(&buf, 1000, 700));
    try std.testing.expectEqualStrings("2 h ago", ageText(&buf, 10000, 2000));
    try std.testing.expectEqualStrings("3 d ago", ageText(&buf, 300000, 10000));
    try std.testing.expectEqualStrings("now", ageText(&buf, 5, 100));
}

test "fuzz: actions and history never break their invariants" {
    try std.testing.fuzz({}, fuzzOne, .{ .corpus = &.{ "default\x00Open\x00a\x00A", "", "\x00\x00\x00" } });
}

fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const n = smith.slice(&buf);
    const text = buf[0..n];
    var parts: [12][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, 0);
    while (it.next()) |p| {
        if (count == parts.len) break;
        parts[count] = p;
        count += 1;
    }
    var out: [max_actions]Action = undefined;
    const got = parseActions(parts[0..count], &out);
    try std.testing.expect(got.len <= max_actions);
    for (got) |a| {
        try std.testing.expect(a.key.len > 0 and a.label.len > 0);
        try std.testing.expect(!std.mem.eql(u8, a.key, "default"));
    }
    _ = hasDefault(parts[0..count]);

    var h = History.init(std.testing.allocator);
    defer h.deinit();
    h.limit = 5;
    for (parts[0..count], 0..) |p, i| {
        try h.add(@intCast(i % 7), p, p, p, p, @intCast(i));
        try std.testing.expect(h.items.items.len <= 5);
    }
    // Ids are unique in the history.
    for (h.items.items, 0..) |a, i| for (h.items.items[i + 1 ..]) |b| try std.testing.expect(a.id != b.id);
    const rules: Rules = .{ .dnd = n % 2 == 0, .muted = parts[0..count] };
    _ = decide(rules, text, n % 3 == 0);
}
