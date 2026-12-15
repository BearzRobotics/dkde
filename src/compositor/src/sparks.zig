// SPDX-License-Identifier: GPL-2.0-or-later
//! Mouse effects, with no wlroots in them so they can be tested: a trail of little lights behind the pointer
//! (sparkle, comet, rainbow) and a burst where a button is pressed (burst, stars).

const std = @import("std");

pub const max_sparks = 480;

/// What follows the pointer as it moves.
pub const Trail = enum { none, sparkle, comet, rainbow };
/// What a click leaves.
pub const Click = enum { none, burst, stars };

pub const Spark = struct {
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
    /// Seconds lived, and how long it lives.
    age: f32,
    life: f32,
    size: f32,
    tint: [3]f32,
    /// Whether it glows (drawn added to what is behind) rather than being an opaque dot.
    glow: bool = false,
};

/// Colour from a hue (0 to 1, round the wheel).
pub fn hueToRgb(h: f32) [3]f32 {
    const x = @mod(h, 1.0) * 6.0;
    const f = x - @floor(x);
    return switch (@as(u32, @intFromFloat(@floor(x))) % 6) {
        0 => .{ 1, f, 0 },
        1 => .{ 1 - f, 1, 0 },
        2 => .{ 0, 1, f },
        3 => .{ 0, 1 - f, 1 },
        4 => .{ f, 0, 1 },
        else => .{ 1, 0, 1 - f },
    };
}

pub const Sparks = struct {
    items: [max_sparks]Spark = undefined,
    count: usize = 0,
    rng: std.Random.DefaultPrng,
    /// Where the rainbow is on the wheel.
    hue: f32 = 0,
    /// How far the pointer has moved since the last light was put down.
    carry: f32 = 0,

    pub fn init(seed: u64) Sparks {
        return .{ .rng = std.Random.DefaultPrng.init(seed) };
    }

    /// How far through its life a spark is, 0 to 1.
    pub fn progress(s: Spark) f32 {
        return std.math.clamp(s.age / s.life, 0, 1);
    }

    fn add(self: *Sparks, s: Spark) void {
        if (self.count >= max_sparks) return;
        self.items[self.count] = s;
        self.count += 1;
    }

    /// Moves everything on by `dt` seconds.
    pub fn step(self: *Sparks, dt: f32) void {
        const d = @min(dt, 0.1);
        var i: usize = 0;
        while (i < self.count) {
            var s = &self.items[i];
            s.age += d;
            if (s.age >= s.life) {
                self.count -= 1;
                self.items[i] = self.items[self.count];
                continue;
            }
            s.x += s.vx * d;
            s.y += s.vy * d;
            // Sparkles drift down a little; everything slows.
            s.vy += 60 * d;
            s.vx -= s.vx * 1.5 * d;
            s.vy -= s.vy * 0.8 * d;
            i += 1;
        }
    }

    /// The pointer has moved by (dx, dy) to (x, y): lights are put down along the way, one for about each 9 pixels.
    pub fn trail(self: *Sparks, style: Trail, x: f32, y: f32, dx: f32, dy: f32) void {
        if (style == .none) return;
        const dist = @sqrt(dx * dx + dy * dy);
        self.carry += dist;
        const r = self.rng.random();
        var k: f32 = 0;
        while (self.carry >= 9 and self.count < max_sparks) : (self.carry -= 9) {
            // Along the path just travelled.
            k += 9;
            const back = if (dist > 0) std.math.clamp(k / dist, 0, 1) else 0;
            const px = x - dx * back;
            const py = y - dy * back;
            switch (style) {
                .sparkle => self.add(.{
                    .x = px + (r.float(f32) - 0.5) * 10,
                    .y = py + (r.float(f32) - 0.5) * 10,
                    .vx = (r.float(f32) - 0.5) * 40,
                    .vy = (r.float(f32) - 0.3) * 30,
                    .age = 0,
                    .life = 0.5 + r.float(f32) * 0.5,
                    .size = 5 + r.float(f32) * 6,
                    .tint = if (r.float(f32) < 0.5) .{ 1, 0.95, 0.6 } else .{ 1, 1, 1 },
                    .glow = true,
                }),
                .comet => self.add(.{
                    .x = px,
                    .y = py,
                    .vx = 0,
                    .vy = 0,
                    .age = 0,
                    .life = 0.45,
                    .size = 12,
                    .tint = .{ 0.55, 0.8, 1 },
                    .glow = true,
                }),
                .rainbow => {
                    self.hue = @mod(self.hue + 0.015, 1.0);
                    self.add(.{
                        .x = px,
                        .y = py,
                        .vx = 0,
                        .vy = 0,
                        .age = 0,
                        .life = 0.7,
                        .size = 9,
                        .tint = hueToRgb(self.hue),
                    });
                },
                .none => {},
            }
        }
    }

    /// A click at (x, y): sparks fly out in all directions.
    pub fn burst(self: *Sparks, style: Click, x: f32, y: f32) void {
        if (style == .none) return;
        const r = self.rng.random();
        const n: usize = if (style == .stars) 18 else 28;
        const base = r.float(f32) * std.math.tau;
        for (0..n) |i| {
            const a = base + std.math.tau * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n)) + (r.float(f32) - 0.5) * 0.3;
            const speed = 90 + r.float(f32) * 190;
            self.add(.{
                .x = x,
                .y = y,
                .vx = @cos(a) * speed,
                .vy = @sin(a) * speed,
                .age = 0,
                .life = 0.5 + r.float(f32) * 0.4,
                .size = if (style == .stars) 9 + r.float(f32) * 7 else 5 + r.float(f32) * 5,
                .tint = if (style == .stars) hueToRgb(r.float(f32)) else .{ 1, 0.8 + r.float(f32) * 0.2, 0.4 },
                .glow = true,
            });
        }
    }
};

test "a trail follows the movement and dies away" {
    var s = Sparks.init(7);
    s.trail(.none, 100, 0, 100, 0);
    try std.testing.expectEqual(@as(usize, 0), s.count);
    s.trail(.comet, 100, 0, 100, 0);
    try std.testing.expect(s.count >= 10);
    // A few pixels of movement puts down nothing yet.
    var t = Sparks.init(7);
    t.trail(.sparkle, 3, 0, 3, 0);
    try std.testing.expectEqual(@as(usize, 0), t.count);
    var now: f32 = 0;
    while (now < 2) : (now += 0.02) s.step(0.02);
    try std.testing.expectEqual(@as(usize, 0), s.count);
}

test "a click bursts and never overfills" {
    var s = Sparks.init(3);
    s.burst(.burst, 50, 50);
    try std.testing.expectEqual(@as(usize, 28), s.count);
    for (0..100) |_| s.burst(.stars, 0, 0);
    try std.testing.expect(s.count <= max_sparks);
    const c1 = hueToRgb(0.0);
    try std.testing.expectEqual(@as(f32, 1), c1[0]);
}
