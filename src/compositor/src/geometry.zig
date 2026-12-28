// SPDX-License-Identifier: GPL-2.0-or-later
//! Remembered window sizes and places, per program (its application id or WM_CLASS instance), with no
//! display code: the window manager and the compositor both keep the last geometry of a floating window
//! when it closes and give it back when the program next opens. Stored one program a line:
//!
//!   dkde-term 120 80 900 600        (x, y, width, height of the window, frame excluded)

const std = @import("std");

pub const Entry = struct { x: i32, y: i32, w: i32, h: i32 };

pub const Memory = struct {
    names: std.ArrayList([]u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(self: *Memory, gpa: std.mem.Allocator) void {
        for (self.names.items) |n| gpa.free(n);
        self.names.deinit(gpa);
        self.entries.deinit(gpa);
    }

    pub fn get(self: *const Memory, name: []const u8) ?Entry {
        for (self.names.items, self.entries.items) |n, e| if (std.mem.eql(u8, n, name)) return e;
        return null;
    }

    /// Records the geometry; returns whether anything changed (so the file is only rewritten then).
    pub fn put(self: *Memory, gpa: std.mem.Allocator, name: []const u8, e: Entry) !bool {
        if (!usable(name) or e.w < 80 or e.h < 40 or e.w > 16000 or e.h > 16000) return false;
        for (self.names.items, self.entries.items) |n, *old| if (std.mem.eql(u8, n, name)) {
            if (std.meta.eql(old.*, e)) return false;
            old.* = e;
            return true;
        };
        if (self.names.items.len >= 500) return false; // a runaway program cannot fill the file
        const copy = try gpa.dupe(u8, name);
        errdefer gpa.free(copy);
        try self.names.append(gpa, copy);
        errdefer _ = self.names.pop();
        try self.entries.append(gpa, e);
        return true;
    }
};

/// A name that fits on one line of the file.
fn usable(name: []const u8) bool {
    if (name.len == 0 or name.len > 120) return false;
    for (name) |ch| if (ch <= ' ' or ch == 0x7f) return false;
    return true;
}

pub fn parse(gpa: std.mem.Allocator, text: []const u8) !Memory {
    var m: Memory = .{};
    errdefer m.deinit(gpa);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const name = it.next() orelse continue;
        var v: [4]i32 = undefined;
        var ok = true;
        for (&v) |*slot| slot.* = std.fmt.parseInt(i32, it.next() orelse {
            ok = false;
            break;
        }, 10) catch {
            ok = false;
            break;
        };
        if (!ok) continue;
        _ = try m.put(gpa, name, .{ .x = v[0], .y = v[1], .w = v[2], .h = v[3] });
    }
    return m;
}

pub fn format(gpa: std.mem.Allocator, m: *const Memory) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "# Remembered window sizes and places (dkde-wm, dkde-compositor). Safe to delete.\n");
    for (m.names.items, m.entries.items) |n, e| try out.print(gpa, "{s} {d} {d} {d} {d}\n", .{ n, e.x, e.y, e.w, e.h });
    return out.toOwnedSlice(gpa);
}

/// Where a remembered window goes: its size kept (no bigger than the area), its place pulled back inside
/// the work area so a screen that has changed cannot leave it out of reach.
pub fn fit(e: Entry, area_x: i32, area_y: i32, area_w: i32, area_h: i32) Entry {
    const w = @min(e.w, area_w);
    const h = @min(e.h, area_h);
    const x = std.math.clamp(e.x, area_x, @max(area_x, area_x + area_w - w));
    const y = std.math.clamp(e.y, area_y, @max(area_y, area_y + area_h - h));
    return .{ .x = x, .y = y, .w = w, .h = h };
}

test "round trip and replace" {
    const a = std.testing.allocator;
    var m: Memory = .{};
    defer m.deinit(a);
    try std.testing.expect(try m.put(a, "dkde-term", .{ .x = 10, .y = 20, .w = 900, .h = 600 }));
    try std.testing.expect(!(try m.put(a, "dkde-term", .{ .x = 10, .y = 20, .w = 900, .h = 600 })));
    try std.testing.expect(try m.put(a, "dkde-term", .{ .x = 11, .y = 20, .w = 900, .h = 600 }));
    try std.testing.expect(try m.put(a, "firefox", .{ .x = 0, .y = 0, .w = 1200, .h = 800 }));
    const text = try format(a, &m);
    defer a.free(text);
    var back = try parse(a, text);
    defer back.deinit(a);
    try std.testing.expectEqual(@as(i32, 11), back.get("dkde-term").?.x);
    try std.testing.expectEqual(@as(i32, 1200), back.get("firefox").?.w);
    try std.testing.expect(back.get("nope") == null);
}

test "bad lines and silly sizes are ignored" {
    const a = std.testing.allocator;
    var m = try parse(a, "garbage\nx 1 2 3\nok 1 2 300 200\nsmall 0 0 5 5\n# c\n");
    defer m.deinit(a);
    try std.testing.expect(m.get("ok") != null);
    try std.testing.expect(m.get("small") == null);
    try std.testing.expect(m.get("x") == null);
    var m2: Memory = .{};
    defer m2.deinit(a);
    try std.testing.expect(!(try m2.put(a, "has space", .{ .x = 0, .y = 0, .w = 300, .h = 300 })));
}

test "fit pulls a window back on screen" {
    const e = fit(.{ .x = 3000, .y = -50, .w = 2000, .h = 500 }, 0, 0, 1920, 1040);
    try std.testing.expectEqual(@as(i32, 1920), e.w);
    try std.testing.expectEqual(@as(i32, 0), e.x);
    try std.testing.expectEqual(@as(i32, 0), e.y);
}
