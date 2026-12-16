// SPDX-License-Identifier: GPL-2.0-or-later
//! Hot corners, with no wlroots in it so it can be tested: which corner of a screen the pointer is in, and
//! whether it has stayed there long enough to count. An action runs once each time the pointer goes into a
//! corner; it has to leave and come back to run again.

const std = @import("std");

pub const Corner = enum {
    top_left,
    top_right,
    bottom_left,
    bottom_right,

    /// The name used in compositor.toml.
    pub fn key(self: Corner) []const u8 {
        return switch (self) {
            .top_left => "top-left",
            .top_right => "top-right",
            .bottom_left => "bottom-left",
            .bottom_right => "bottom-right",
        };
    }

    pub fn fromKey(text: []const u8) ?Corner {
        for (std.enums.values(Corner)) |c| if (std.mem.eql(u8, text, c.key())) return c;
        return null;
    }
};

/// How near to the very corner (in pixels, in each direction) the pointer must be.
pub const reach: f64 = 3;

/// The corner of the screen (x, y, w, h) that (px, py) is in, if any.
pub fn at(px: f64, py: f64, x: f64, y: f64, w: f64, h: f64) ?Corner {
    if (px < x or py < y or px >= x + w or py >= y + h) return null;
    const left = px < x + reach;
    const right = px >= x + w - reach;
    const top = py < y + reach;
    const bottom = py >= y + h - reach;
    if (left and top) return .top_left;
    if (right and top) return .top_right;
    if (left and bottom) return .bottom_left;
    if (right and bottom) return .bottom_right;
    return null;
}

pub const Tracker = struct {
    current: ?Corner = null,
    since_ms: u32 = 0,
    fired: bool = false,

    /// The pointer is now in `corner` (or in none).
    pub fn enter(self: *Tracker, now: u32, corner: ?Corner) void {
        if (corner == self.current) return;
        self.current = corner;
        self.since_ms = now;
        self.fired = false;
    }

    /// The corner whose action should run now, once: the pointer has been in it for `delay_ms`.
    pub fn due(self: *Tracker, now: u32, delay_ms: u32) ?Corner {
        const corner = self.current orelse return null;
        if (self.fired or now -% self.since_ms < delay_ms) return null;
        self.fired = true;
        return corner;
    }
};

test "only the very corner counts" {
    try std.testing.expectEqual(Corner.top_left, at(0, 0, 0, 0, 1920, 1080).?);
    try std.testing.expectEqual(Corner.bottom_right, at(1919, 1079, 0, 0, 1920, 1080).?);
    try std.testing.expectEqual(Corner.top_right, at(1918, 1, 0, 0, 1920, 1080).?);
    try std.testing.expect(at(100, 0, 0, 0, 1920, 1080) == null);
    try std.testing.expect(at(0, 500, 0, 0, 1920, 1080) == null);
    try std.testing.expect(at(5, 5, 0, 0, 1920, 1080) == null);
    // A second screen to the right has its own corners.
    try std.testing.expectEqual(Corner.top_left, at(1920, 0, 1920, 0, 1280, 720).?);
    try std.testing.expect(at(-1, 0, 0, 0, 100, 100) == null);
}

test "an action runs once after the delay and again only after leaving" {
    var t: Tracker = .{};
    t.enter(1000, .top_left);
    try std.testing.expect(t.due(1100, 250) == null);
    try std.testing.expectEqual(Corner.top_left, t.due(1260, 250).?);
    try std.testing.expect(t.due(5000, 250) == null);
    t.enter(5100, null);
    t.enter(5200, .top_left);
    try std.testing.expectEqual(Corner.top_left, t.due(5200, 0).?);
}

test "moving to another corner starts the wait again" {
    var t: Tracker = .{};
    t.enter(0, .top_left);
    t.enter(200, .top_right);
    try std.testing.expect(t.due(300, 250) == null);
    try std.testing.expectEqual(Corner.top_right, t.due(450, 250).?);
}

test "names" {
    try std.testing.expectEqual(Corner.bottom_left, Corner.fromKey("bottom-left").?);
    try std.testing.expect(Corner.fromKey("middle") == null);
}
