// SPDX-License-Identifier: GPL-2.0-or-later
//! Falling things for the desktop (the `weather` setting), with no wlroots in it so it can be tested: a fixed
//! number of particles (snow, rain, leaves, petals, fireflies, bubbles or a matrix of falling letters' light) that
//! move over the screen and come back when they leave it. `dots` turns them into what the composer draws.

const std = @import("std");

pub const max_flakes = 240;

pub const Kind = enum { snow, rain, leaves, petals, fireflies, bubbles, matrix };

/// How many particles a kind has at full amount.
pub fn baseCount(kind: Kind) usize {
    return switch (kind) {
        .snow => 160,
        .rain => 220,
        .leaves => 40,
        .petals => 70,
        .fireflies => 36,
        .bubbles => 30,
        .matrix => 50,
    };
}

pub const Flake = struct {
    x: f32,
    y: f32,
    /// Fall speed and sideways drift, in pixels per second.
    vy: f32,
    vx: f32,
    /// Radius in pixels, and the phase of its sway.
    r: f32,
    phase: f32,
    tint: [3]f32 = .{ 1, 1, 1 },
};

/// One thing to draw: a soft dot, a ring (a bubble) or a glow (a firefly), at layout position (x, y).
pub const Dot = struct {
    x: f32,
    y: f32,
    radius: f32,
    alpha: f32,
    ring: bool = false,
    glow: bool = false,
    tint: [3]f32 = .{ 1, 1, 1 },
};

/// The most dots `dots` makes: a matrix column draws a head and a trail.
pub const max_dots = max_flakes * 9;

const autumn = [_][3]f32{ .{ 0.9, 0.45, 0.1 }, .{ 0.75, 0.15, 0.1 }, .{ 0.9, 0.75, 0.2 }, .{ 0.5, 0.3, 0.1 } };
const blossom = [_][3]f32{ .{ 1.0, 0.72, 0.82 }, .{ 1.0, 0.85, 0.9 }, .{ 0.98, 0.6, 0.75 } };

pub const Snow = struct {
    flakes: [max_flakes]Flake = undefined,
    count: usize = 0,
    time: f32 = 0,
    kind: Kind = .snow,
    /// 1 is the normal pace.
    speed: f32 = 1,
    rng: std.Random.DefaultPrng,

    pub fn init(w: f32, h: f32, count: usize, seed: u64) Snow {
        return initKind(.snow, w, h, count, 1, seed);
    }

    pub fn initKind(kind: Kind, w: f32, h: f32, count: usize, speed: f32, seed: u64) Snow {
        var s: Snow = .{ .rng = std.Random.DefaultPrng.init(seed), .kind = kind, .speed = speed };
        s.count = @min(count, max_flakes);
        for (0..s.count) |i| {
            s.flakes[i] = s.make(w, h, true);
        }
        return s;
    }

    fn make(self: *Snow, w: f32, h: f32, anywhere: bool) Flake {
        const r = self.rng.random();
        switch (self.kind) {
            .snow => {
                const size = 1.5 + r.float(f32) * 3.5;
                return .{
                    .x = r.float(f32) * w,
                    .y = if (anywhere) r.float(f32) * h else -size * 2,
                    // Bigger flakes are nearer: they fall faster.
                    .vy = 30 + size * 14 + r.float(f32) * 25,
                    .vx = (r.float(f32) - 0.5) * 24,
                    .r = size,
                    .phase = r.float(f32) * 6.28,
                };
            },
            .rain => {
                const size = 0.8 + r.float(f32) * 0.9;
                return .{
                    .x = r.float(f32) * (w + 200) - 100,
                    .y = if (anywhere) r.float(f32) * h else -60 - r.float(f32) * 100,
                    .vy = 650 + r.float(f32) * 350,
                    .vx = 90,
                    .r = size,
                    .phase = r.float(f32) * 6.28,
                    .tint = .{ 0.7, 0.8, 1.0 },
                };
            },
            .leaves => {
                const size = 3 + r.float(f32) * 3;
                return .{
                    .x = r.float(f32) * w,
                    .y = if (anywhere) r.float(f32) * h else -size * 3,
                    .vy = 35 + r.float(f32) * 45,
                    .vx = (r.float(f32) - 0.3) * 40,
                    .r = size,
                    .phase = r.float(f32) * 6.28,
                    .tint = autumn[r.uintLessThan(usize, autumn.len)],
                };
            },
            .petals => {
                const size = 2 + r.float(f32) * 2.2;
                return .{
                    .x = r.float(f32) * w,
                    .y = if (anywhere) r.float(f32) * h else -size * 3,
                    .vy = 22 + r.float(f32) * 30,
                    .vx = 10 + r.float(f32) * 25,
                    .r = size,
                    .phase = r.float(f32) * 6.28,
                    .tint = blossom[r.uintLessThan(usize, blossom.len)],
                };
            },
            .fireflies => return .{
                .x = r.float(f32) * w,
                .y = r.float(f32) * h,
                .vy = (r.float(f32) - 0.5) * 30,
                .vx = (r.float(f32) - 0.5) * 30,
                .r = 3 + r.float(f32) * 3,
                .phase = r.float(f32) * 6.28,
                .tint = .{ 1.0, 0.95, 0.4 },
            },
            .bubbles => {
                const size = 6 + r.float(f32) * 16;
                return .{
                    .x = r.float(f32) * w,
                    .y = if (anywhere) r.float(f32) * h else h + size * 2,
                    // Bigger bubbles rise faster.
                    .vy = -(25 + size * 2.5 + r.float(f32) * 20),
                    .vx = 0,
                    .r = size,
                    .phase = r.float(f32) * 6.28,
                    .tint = .{ 0.7, 0.9, 1.0 },
                };
            },
            .matrix => return .{
                // Columns on a grid, so the trails line up.
                .x = @floor(r.float(f32) * w / 16) * 16 + 8,
                .y = if (anywhere) r.float(f32) * h else -150,
                .vy = 120 + r.float(f32) * 220,
                .vx = 0,
                .r = 2.2,
                .phase = r.float(f32) * 6.28,
                .tint = .{ 0.25, 1.0, 0.35 },
            },
        }
    }

    pub fn step(self: *Snow, dt: f32, w: f32, h: f32) void {
        const d = @min(dt, 0.1) * self.speed;
        self.time += d;
        for (0..self.count) |i| {
            var f = &self.flakes[i];
            switch (self.kind) {
                .snow => {
                    f.y += f.vy * d;
                    f.x += (f.vx + @sin(self.time * 0.9 + f.phase) * 14) * d;
                },
                .rain => {
                    f.y += f.vy * d;
                    f.x += f.vx * d;
                },
                .leaves => {
                    f.y += f.vy * d;
                    f.x += (f.vx + @sin(self.time * 1.3 + f.phase) * 55) * d;
                },
                .petals => {
                    f.y += f.vy * d;
                    f.x += (f.vx + @sin(self.time * 1.1 + f.phase) * 30) * d;
                },
                .fireflies => {
                    // A wandering path: the heading drifts a little all the time.
                    f.vx += (self.rng.random().float(f32) - 0.5) * 120 * d;
                    f.vy += (self.rng.random().float(f32) - 0.5) * 120 * d;
                    f.vx = std.math.clamp(f.vx, -35, 35);
                    f.vy = std.math.clamp(f.vy, -35, 35);
                    f.x += f.vx * d;
                    f.y += f.vy * d;
                    if (f.x < 0 or f.x > w) f.vx = -f.vx;
                    if (f.y < 0 or f.y > h) f.vy = -f.vy;
                    f.x = std.math.clamp(f.x, 0, w);
                    f.y = std.math.clamp(f.y, 0, h);
                    continue;
                },
                .bubbles => {
                    f.y += f.vy * d;
                    f.x += @sin(self.time * 1.6 + f.phase) * 18 * d;
                    if (f.y < -f.r * 2) f.* = self.make(w, h, false);
                    if (f.x < -10) f.x += w + 20;
                    if (f.x > w + 10) f.x -= w + 20;
                    continue;
                },
                .matrix => {
                    f.y += f.vy * d;
                    if (f.y > h + 150) f.* = self.make(w, h, false);
                    continue;
                },
            }
            if (f.x < -10) f.x += w + 20;
            if (f.x > w + 10) f.x -= w + 20;
            if (f.y > h + f.r * 2) f.* = self.make(w, h, false);
        }
    }

    /// What to draw for the particles now, at most `max_dots`; returns how many are in `buf`.
    pub fn dots(self: *const Snow, buf: []Dot) usize {
        var n: usize = 0;
        for (self.flakes[0..self.count]) |f| {
            switch (self.kind) {
                .snow => n = put(buf, n, .{ .x = f.x, .y = f.y, .radius = f.r * 1.8, .alpha = 0.5 + f.r * 0.1 }),
                .rain => {
                    // A streak: the head and two fainter dots behind it, along the way it is falling.
                    const len = @sqrt(f.vx * f.vx + f.vy * f.vy);
                    const bx = -f.vx / len;
                    const by = -f.vy / len;
                    for (0..3) |k| {
                        const fk: f32 = @floatFromInt(k);
                        n = put(buf, n, .{ .x = f.x + bx * fk * 7, .y = f.y + by * fk * 7, .radius = f.r * (2.6 - fk * 0.5), .alpha = 0.9 - fk * 0.25, .tint = f.tint });
                    }
                },
                .leaves, .petals => n = put(buf, n, .{ .x = f.x, .y = f.y, .radius = f.r * (if (self.kind == .leaves) @as(f32, 2.6) else 2.3) * (1 + 0.3 * @sin(self.time * 3 + f.phase)), .alpha = 1.0, .tint = f.tint }),
                .fireflies => {
                    const blink = 0.5 + 0.5 * @sin(self.time * 2.2 + f.phase);
                    n = put(buf, n, .{ .x = f.x, .y = f.y, .radius = f.r * 3, .alpha = 0.15 + 0.85 * blink * blink, .glow = true, .tint = f.tint });
                },
                .bubbles => n = put(buf, n, .{ .x = f.x, .y = f.y, .radius = f.r, .alpha = 0.55, .ring = true, .tint = f.tint }),
                .matrix => {
                    // The head is bright and nine dots above it fade.
                    for (0..9) |k| {
                        const fk: f32 = @floatFromInt(k);
                        const head: f32 = if (k == 0) 1 else 0;
                        n = put(buf, n, .{ .x = f.x, .y = f.y - fk * 15, .radius = f.r * (2.6 - fk * 0.16), .alpha = 0.95 - fk * 0.1, .tint = .{ f.tint[0] + head * 0.6, f.tint[1], f.tint[2] + head * 0.6 } });
                    }
                },
            }
        }
        return n;
    }
};

fn put(buf: []Dot, n: usize, dot: Dot) usize {
    if (n >= buf.len) return n;
    buf[n] = dot;
    return n + 1;
}

test "flakes stay on the screen's columns and keep falling" {
    var s = Snow.init(1280, 720, 100, 7);
    try std.testing.expectEqual(@as(usize, 100), s.count);
    for (0..600) |_| s.step(1.0 / 60.0, 1280, 720);
    for (s.flakes[0..s.count]) |f| {
        try std.testing.expect(f.x >= -12 and f.x <= 1292);
        try std.testing.expect(f.y >= -20 and f.y <= 740);
    }
}

test "a flake that falls off the bottom comes back at the top" {
    var s = Snow.init(100, 100, 1, 1);
    s.flakes[0].y = 99;
    s.flakes[0].vy = 5000;
    s.step(0.1, 100, 100);
    try std.testing.expect(s.flakes[0].y < 0);
}

test "the count is limited" {
    const s = Snow.init(100, 100, 100000, 1);
    try std.testing.expectEqual(@as(usize, max_flakes), s.count);
}

test "every kind runs for a minute and draws something that stays inside its limits" {
    var buf: [max_dots]Dot = undefined;
    for (std.enums.values(Kind)) |kind| {
        var s = Snow.initKind(kind, 1280, 720, baseCount(kind), 1, 99);
        for (0..3600) |_| s.step(1.0 / 60.0, 1280, 720);
        const n = s.dots(&buf);
        try std.testing.expect(n >= s.count);
        for (buf[0..n]) |d| {
            try std.testing.expect(std.math.isFinite(d.x) and std.math.isFinite(d.y));
            try std.testing.expect(d.alpha >= 0 and d.alpha <= 1.0);
            try std.testing.expect(d.radius > 0);
        }
    }
}

test "bubbles rise and fireflies stay on the screen" {
    var b = Snow.initKind(.bubbles, 1000, 600, 20, 1, 3);
    const before = b.flakes[0].y;
    b.step(0.05, 1000, 600);
    try std.testing.expect(b.flakes[0].y < before or b.flakes[0].y > 600);
    var f = Snow.initKind(.fireflies, 1000, 600, 30, 1, 4);
    for (0..2000) |_| f.step(1.0 / 60.0, 1000, 600);
    for (f.flakes[0..f.count]) |p| try std.testing.expect(p.x >= 0 and p.x <= 1000 and p.y >= 0 and p.y <= 600);
}

test "speed makes things move faster" {
    var slow = Snow.initKind(.rain, 500, 500, 1, 0.5, 5);
    var fast = Snow.initKind(.rain, 500, 500, 1, 2, 5);
    slow.flakes[0].y = 100;
    fast.flakes[0].y = 100;
    slow.step(0.05, 500, 500);
    fast.step(0.05, 500, 500);
    try std.testing.expect(fast.flakes[0].y - 100 > 3 * (slow.flakes[0].y - 100));
}
