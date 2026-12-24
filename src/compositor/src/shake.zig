// SPDX-License-Identifier: GPL-2.0-or-later
//! Shake to find the pointer: shaking the mouse hard makes the pointer grow, and it shrinks back when the
//! shaking stops. No wlroots in here so it can be tested: the caller feeds it the pointer positions and asks
//! how big to draw the pointer. It keeps growing for as long as it is shaken, faster the larger it is.

const std = @import("std");

/// How far back the shaking is judged, in milliseconds.
const window_ms: u32 = 450;
/// Path length inside the window that counts as hard shaking, in pixels, and how many turns around it takes.
const min_path: f32 = 500;
const min_turns: u32 = 4;
/// Reports closer together than this become one sample. A mouse may report a thousand times a second; the
/// samples kept must still span `window_ms`.
const sample_ms: u32 = 10;

pub const Shake = struct {
    const Ev = struct { t: u32, x: f32, y: f32 };
    events: [64]Ev = undefined,
    count: usize = 0,
    /// How big the pointer is now (1 = its own size).
    scale: f32 = 1,
    /// The biggest it grows.
    max_scale: f32 = 6,
    last_shake: u32 = 0,
    last_step: u32 = 0,

    pub fn reset(self: *Shake) void {
        self.count = 0;
        self.scale = 1;
    }

    /// The pointer is at (x, y) at `now` (milliseconds).
    pub fn motion(self: *Shake, now: u32, x: f32, y: f32) void {
        // Forget what is too old.
        var keep: usize = 0;
        while (keep < self.count and now -% self.events[keep].t > window_ms) keep += 1;
        if (keep > 0) {
            std.mem.copyForwards(Ev, self.events[0 .. self.count - keep], self.events[keep..self.count]);
            self.count -= keep;
        }
        if (self.count > 0 and now -% self.events[self.count - 1].t < sample_ms) {
            // The sample keeps its time, so a steady stream of fast reports still starts new ones.
            self.events[self.count - 1].x = x;
            self.events[self.count - 1].y = y;
            return;
        }
        if (self.count == self.events.len) {
            std.mem.copyForwards(Ev, self.events[0 .. self.count - 1], self.events[1..self.count]);
            self.count -= 1;
        }
        self.events[self.count] = .{ .t = now, .x = x, .y = y };
        self.count += 1;
        if (!self.shaking()) return;
        // Growth goes by time, not by how often the mouse reports.
        const dt: f32 = @floatFromInt(std.math.clamp(now -% self.last_shake, sample_ms, 40));
        self.last_shake = now;
        self.scale = @min(self.max_scale, self.scale + dt / 10.0 * @max(0.09, self.scale * 0.013));
    }

    /// Hard back-and-forth movement in the window: a long path with several turns, mostly along one line.
    fn shaking(self: *const Shake) bool {
        if (self.count < 6) return false;
        var path: f32 = 0;
        var turns_x: u32 = 0;
        var turns_y: u32 = 0;
        var sx: f32 = 0;
        var sy: f32 = 0;
        var i: usize = 1;
        while (i < self.count) : (i += 1) {
            const dx = self.events[i].x - self.events[i - 1].x;
            const dy = self.events[i].y - self.events[i - 1].y;
            path += @sqrt(dx * dx + dy * dy);
            if (@abs(dx) > 3) {
                if (sx != 0 and (dx > 0) != (sx > 0)) turns_x += 1;
                sx = dx;
            }
            if (@abs(dy) > 3) {
                if (sy != 0 and (dy > 0) != (sy > 0)) turns_y += 1;
                sy = dy;
            }
        }
        return path >= min_path and (turns_x >= min_turns or turns_y >= min_turns);
    }

    /// The size to draw at `now`: it settles back toward 1 once the shaking has stopped for a moment.
    pub fn step(self: *Shake, now: u32) f32 {
        const dt: f32 = @as(f32, @floatFromInt(@min(now -% self.last_step, 100))) / 1000.0;
        self.last_step = now;
        if (self.scale > 1 and now -% self.last_shake > 300) {
            self.scale -= (self.scale - 1) * @min(1.0, dt * 3.5) + dt * 0.8;
            if (self.scale < 1.03) self.scale = 1;
        }
        return self.scale;
    }
};

test "shaking grows the pointer and a calm stroke does not" {
    var s: Shake = .{};
    var t: u32 = 0;
    // A long, straight sweep.
    var x: f32 = 0;
    while (t < 400) : (t += 8) {
        x += 20;
        s.motion(t, x, 100);
    }
    try std.testing.expectEqual(@as(f32, 1), s.scale);
    // Hard shaking: 60 px to and fro every 8 ms.
    s.reset();
    var dir: f32 = 1;
    x = 500;
    t = 1000;
    while (t < 1600) : (t += 8) {
        if (@mod(t, 48) == 0) dir = -dir;
        x += dir * 60;
        s.motion(t, x, 100);
    }
    try std.testing.expect(s.scale > 2);
    try std.testing.expect(s.scale <= s.max_scale);
    // It settles back.
    var now: u32 = 1600;
    while (now < 5000) : (now += 16) _ = s.step(now);
    try std.testing.expectEqual(@as(f32, 1), s.scale);
}

test "shaking on and on grows the pointer to its limit" {
    var s: Shake = .{ .max_scale = 45 };
    var x: f32 = 500;
    var dir: f32 = 1;
    var t: u32 = 1000;
    while (t < 5000) : (t += 8) {
        if (@mod(t, 48) == 0) dir = -dir;
        x += dir * 60;
        s.motion(t, x, 100);
    }
    try std.testing.expectEqual(@as(f32, 45), s.scale);
}

test "a mouse that reports a thousand times a second can be shaken too" {
    var s: Shake = .{};
    // The same hand movement as above, 7.5 px every millisecond, turning every 48 ms.
    var x: f32 = 500;
    var dir: f32 = 1;
    var t: u32 = 1000;
    while (t < 1600) : (t += 1) {
        if (@mod(t, 48) == 0) dir = -dir;
        x += dir * 2.5;
        x += dir * 5;
        s.motion(t, x, 100);
    }
    try std.testing.expect(s.scale > 2);
    // Slower, the same: under 3 px an event, which is still 2500 px a second.
    s.reset();
    while (t < 2400) : (t += 1) {
        if (@mod(t, 80) == 0) dir = -dir;
        x += dir * 2.5;
        s.motion(t, x, 100);
    }
    try std.testing.expect(s.scale > 2);
}
