// SPDX-License-Identifier: GPL-2.0-or-later
//! Window animation timing, with no wlroots in it so it can be tested: easing, and the transform
//! (scale, shift, opacity) a window has at a moment of an open, restore or minimize animation.

const std = @import("std");

/// A window drawn through a small mesh: where each node is off its place (wobbly windows). The mesh covers
/// the window's rectangle (x, y, w, h, in layout coordinates); the displacement is interpolated between nodes.
pub const Warp = struct {
    /// Nodes along each side.
    pub const n = 4;
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 1,
    h: f32 = 1,
    dx: [n * n]f32 = std.mem.zeroes([n * n]f32),
    dy: [n * n]f32 = std.mem.zeroes([n * n]f32),

    /// How far the point (px, py) moves; points outside the rectangle use the nearest edge's displacement.
    pub fn at(self: Warp, px: f32, py: f32) [2]f32 {
        const u = std.math.clamp((px - self.x) / @max(self.w, 1), 0, 1) * @as(f32, @floatFromInt(n - 1));
        const v = std.math.clamp((py - self.y) / @max(self.h, 1), 0, 1) * @as(f32, @floatFromInt(n - 1));
        const iu: usize = @min(@as(usize, @intFromFloat(u)), n - 2);
        const iv: usize = @min(@as(usize, @intFromFloat(v)), n - 2);
        const fu = u - @as(f32, @floatFromInt(iu));
        const fv = v - @as(f32, @floatFromInt(iv));
        const q00 = iv * n + iu;
        const q10 = q00 + 1;
        const q01 = q00 + n;
        const q11 = q01 + 1;
        const bx = (self.dx[q00] * (1 - fu) + self.dx[q10] * fu) * (1 - fv) + (self.dx[q01] * (1 - fu) + self.dx[q11] * fu) * fv;
        const by = (self.dy[q00] * (1 - fu) + self.dy[q10] * fu) * (1 - fv) + (self.dy[q01] * (1 - fu) + self.dy[q11] * fu) * fv;
        return .{ bx, by };
    }
};

/// How a window appears, goes away or is put aside (the open-style, minimize-style and close-effect keys). `zoom`
/// is the plain grow and shrink; `fade` only fades; the rest bend the window while it goes.
pub const Style = enum { zoom, fade, slide, tv, genie, dream, spin, flip, fall, accordion, glide };

/// The styles that `random` takes one of (`glide` is for moving a window, not for coming or going).
pub const random_styles = [_]Style{ .zoom, .fade, .slide, .tv, .genie, .dream, .spin, .flip, .fall, .accordion };

/// A window drawn bent: every point of it is moved by `map`. `a` is how far it has gone, 0 (as it is) to 1 (gone).
/// The rectangle is the window's, in layout coordinates; (tx, ty) is where a genie runs to (a taskbar button).
pub const Deform = struct {
    style: Style = .tv,
    a: f32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 1,
    h: f32 = 1,
    tx: f32 = 0,
    ty: f32 = 0,
    /// The height of the screen, for a window that falls off it.
    screen_h: f32 = 1080,
    /// A window turned about its vertical axis, as in the cover-flow switcher: the angle in radians (0 = not turned).
    /// The edge that is nearer the viewer is larger. It works with any `style` and replaces it while it is not 0.
    tilt: f32 = 0,
    /// For `glide`: the rectangle (x, y, w, h) the window moves from.
    from: [4]f32 = .{ 0, 0, 1, 1 },

    fn lerp(from: f32, to: f32, t: f32) f32 {
        return from + (to - from) * t;
    }

    fn smooth(t: f32) f32 {
        const k = std.math.clamp(t, 0, 1);
        return k * k * (3 - 2 * k);
    }

    /// Where the point (px, py) of the window is drawn.
    pub fn map(self: Deform, px: f32, py: f32) [2]f32 {
        const a = std.math.clamp(self.a, 0, 1);
        const cx = self.x + self.w / 2;
        const cy = self.y + self.h / 2;
        const u = (px - self.x) / @max(self.w, 1);
        const v = (py - self.y) / @max(self.h, 1);
        if (self.tilt != 0) return .{ cx + (px - cx) * @cos(self.tilt), cy + (py - cy) * (1 + (u - 0.5) * 0.35 * @sin(self.tilt)) };
        switch (self.style) {
            .zoom, .fade, .slide => return .{ px, py },
            .tv => {
                // Squashed to a bright line across the middle, then the line shrinks to a point.
                const b = @min(a * 2, 1);
                const c = @max(a * 2 - 1, 0);
                return .{ cx + (px - cx) * (1 - c), cy + (py - cy) * (1 - 0.98 * b) };
            },
            .genie => {
                // Rows nearest the target set off first and the rest follow, so the window stretches into a neck.
                const near = if (self.ty >= cy) v else 1 - v;
                const q = smooth(std.math.clamp(a * 1.7 - (1 - near) * 0.7, 0, 1));
                return .{ lerp(px, self.tx, q), lerp(py, self.ty, q) };
            },
            .dream => return .{ px + @sin(v * 6 * std.math.pi + a * 8) * a * self.w * 0.06, cy + (py - cy) * (1 - 0.2 * a) },
            .spin => {
                const ang = a * std.math.pi * 1.5;
                const k = 1 - 0.9 * a;
                const dx = px - cx;
                const dy = py - cy;
                return .{ cx + (dx * @cos(ang) - dy * @sin(ang)) * k, cy + (dx * @sin(ang) + dy * @cos(ang)) * k };
            },
            .flip => {
                // Turned about the vertical axis through its middle, the near side larger.
                const turn = a * std.math.pi / 2;
                return .{ cx + (px - cx) * @cos(turn), cy + (py - cy) * (1 + (u - 0.5) * 0.25 * @sin(turn)) };
            },
            .fall => {
                // Tips over about its bottom left corner and drops off the bottom of the screen.
                const ang = a * a * 0.5;
                const dx = px - self.x;
                const dy = py - (self.y + self.h);
                return .{ self.x + dx * @cos(ang) - dy * @sin(ang), self.y + self.h + dx * @sin(ang) + dy * @cos(ang) + a * a * @max(self.screen_h - self.y, 0) };
            },
            .accordion => return .{ px + @sin(v * 8 * std.math.pi) * a * self.w * 0.05, cy + (py - cy) * (1 - 0.9 * a) },
            // The window's point (u, v) is drawn where the same point of the old rectangle was, and goes to its own place.
            .glide => return .{ lerp(px, self.from[0] + u * self.from[2], a), lerp(py, self.from[1] + v * self.from[3], a) },
        }
    }

    /// How see-through the window is at `a`.
    pub fn alpha(self: Deform) f32 {
        if (self.tilt != 0) return 1;
        const a = std.math.clamp(self.a, 0, 1);
        return switch (self.style) {
            .zoom, .fade, .slide, .dream, .spin, .fall => 1 - a,
            .tv => 1 - std.math.clamp((a - 0.75) * 4, 0, 1),
            .genie => 1 - std.math.clamp((a - 0.85) * 6, 0, 1),
            .flip, .accordion => 1 - std.math.clamp(a * 2 - 1, 0, 1),
            .glide => 1,
        };
    }

    /// Whether the window is drawn through `map` (the others use a plain scale and shift).
    pub fn bends(self: Deform) bool {
        if (self.tilt != 0) return true;
        return switch (self.style) {
            .zoom, .fade, .slide => false,
            else => true,
        };
    }
};

/// What is drawn of a window: scaled about an anchor point (in layout coordinates), shifted, and
/// made translucent. The identity leaves the window as it is.
/// How a window is dressed by the composer: a soft shadow, rounded corners and a glow while it has the focus.
/// Its geometry is x, y, w, h in layout coordinates; sizes are in layout pixels.
pub const Look = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    radius: f32 = 0,
    shadow_size: f32 = 0,
    shadow_alpha: f32 = 0,
    /// The shadow falls a little downward, as if the light were above.
    shadow_dy: f32 = 0,
    glow: [4]f32 = .{ 0, 0, 0, 0 },
    glow_size: f32 = 0,
};

pub const Xf = struct {
    scale: f32 = 1,
    /// The point the scale is about (usually the window's centre).
    ax: f32 = 0,
    ay: f32 = 0,
    tx: f32 = 0,
    ty: f32 = 0,
    alpha: f32 = 1,
    /// Draw the window even though it is hidden (Expo shows windows of the other workspaces).
    force: bool = false,
    /// Wobbly windows: draw the window through this mesh (only the GLES composer does).
    warp: ?*const Warp = null,
    /// An animation style that bends the window: draw it through this (only the GLES composer does).
    deform: ?*const Deform = null,
    /// Blur what is behind the window (it is translucent).
    blur: bool = false,
    /// The part of the window to blur behind (its geometry: x, y, w, h in layout coordinates), so its shadow is left alone.
    blur_rect: ?[4]f32 = null,
    /// Do not draw (the cube draws one workspace's windows at a time).
    hidden: bool = false,
    /// Shadow, rounded corners and glow (only the GLES composer does these).
    look: ?Look = null,
    /// How much darker to draw the window, 0 (not at all) to 1 (black): the window a dialog belongs to.
    dim: f32 = 0,
};

pub const Kind = enum { open, restore, minimize, glide };

pub const Anim = struct {
    kind: Kind,
    style: Style = .zoom,
    /// Where a genie runs to, in layout coordinates.
    target_x: f32 = 0,
    target_y: f32 = 0,
    start_ms: u32,
    duration_ms: u32,
    /// Where a minimized window shrinks to, relative to its centre.
    to_x: f32 = 0,
    to_y: f32 = 0,
    /// A glide: where the window was (x, y, w, h, in layout coordinates).
    from: [4]f32 = .{ 0, 0, 1, 1 },
};

/// How long a change between desktops takes, in milliseconds: twice the animation length (at least 400), shortened
/// or lengthened by `speed_percent` (100 = as it is); never under 150.
pub fn switchMs(animation_ms: u32, speed_percent: u32) u32 {
    const base: u64 = @max(400, animation_ms * 2);
    const ms = base * 100 / @max(speed_percent, 1);
    return @intCast(@min(@max(ms, 150), 20000));
}

/// Slow at the end.
pub fn easeOut(t: f32) f32 {
    const u = 1 - std.math.clamp(t, 0, 1);
    return 1 - u * u * u;
}

/// How far along the animation is, 0 to 1 (not eased).
pub fn fraction(a: Anim, now_ms: u32) f32 {
    if (a.duration_ms == 0) return 1;
    const elapsed: f32 = @floatFromInt(now_ms -% a.start_ms);
    return std.math.clamp(elapsed / @as(f32, @floatFromInt(a.duration_ms)), 0, 1);
}

pub fn done(a: Anim, now_ms: u32) bool {
    return fraction(a, now_ms) >= 1;
}

/// The transform at `now_ms`, for a window whose centre is (cx, cy).
pub fn at(a: Anim, now_ms: u32, cx: f32, cy: f32) Xf {
    const p = easeOut(fraction(a, now_ms));
    var xf: Xf = .{ .ax = cx, .ay = cy };
    switch (a.kind) {
        .open, .restore => {
            xf.scale = 0.85 + 0.15 * p;
            xf.alpha = p;
        },
        .minimize => {
            xf.scale = 1 - 0.7 * p;
            xf.alpha = 1 - p;
            xf.tx = a.to_x * p;
            xf.ty = a.to_y * p;
        },
        // Moved by the composer's mesh (`atStyled`); with none, it is simply there.
        .glide => {},
    }
    return xf;
}

/// The transform of a window at `now_ms` in the animation's style, for a window at (x, y, w, h). A style that bends
/// the window fills `deform` and points the result at it; the others are an ordinary scale, shift and fade.
pub fn atStyled(a: Anim, now_ms: u32, x: f32, y: f32, w: f32, h: f32, screen_h: f32, deform: *Deform) Xf {
    if (a.style == .zoom) return at(a, now_ms, x + w / 2, y + h / 2);
    const p = easeOut(fraction(a, now_ms));
    // 0 as the window is, 1 gone: coming in is the way out, backwards.
    const gone = switch (a.kind) {
        .open, .restore, .glide => 1 - p,
        .minimize => p,
    };
    deform.* = .{ .style = a.style, .a = gone, .x = x, .y = y, .w = w, .h = h, .tx = a.target_x, .ty = a.target_y, .screen_h = screen_h, .from = a.from };
    var xf: Xf = .{ .ax = x + w / 2, .ay = y + h / 2, .alpha = deform.alpha() };
    if (a.style == .slide) xf.ty = gone * h * 0.6;
    if (deform.bends()) xf.deform = deform;
    return xf;
}

test "easing runs from 0 to 1" {
    try std.testing.expectEqual(@as(f32, 0), easeOut(0));
    try std.testing.expectEqual(@as(f32, 1), easeOut(1));
    try std.testing.expect(easeOut(0.5) > 0.5);
    try std.testing.expectEqual(@as(f32, 1), easeOut(7));
}

test "an open animation fades and grows" {
    const a = Anim{ .kind = .open, .start_ms = 1000, .duration_ms = 200 };
    const start = at(a, 1000, 50, 60);
    try std.testing.expectApproxEqAbs(@as(f32, 0.85), start.scale, 0.001);
    try std.testing.expectEqual(@as(f32, 0), start.alpha);
    try std.testing.expectEqual(@as(f32, 50), start.ax);
    const end = at(a, 1200, 50, 60);
    try std.testing.expectEqual(@as(f32, 1), end.scale);
    try std.testing.expectEqual(@as(f32, 1), end.alpha);
    try std.testing.expect(done(a, 1200));
    try std.testing.expect(!done(a, 1100));
}

test "a minimize animation shrinks toward its target" {
    const a = Anim{ .kind = .minimize, .start_ms = 0, .duration_ms = 100, .to_x = 10, .to_y = 400 };
    const end = at(a, 100, 0, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), end.scale, 0.001);
    try std.testing.expectEqual(@as(f32, 0), end.alpha);
    try std.testing.expectEqual(@as(f32, 400), end.ty);
}

test "the clock may wrap" {
    const a = Anim{ .kind = .open, .start_ms = std.math.maxInt(u32) - 10, .duration_ms = 100 };
    try std.testing.expect(fraction(a, 40) > 0.4 and fraction(a, 40) < 0.6);
}

test "a warp interpolates between its nodes" {
    var w = Warp{ .x = 0, .y = 0, .w = 300, .h = 300 };
    for (0..Warp.n * Warp.n) |i| w.dx[i] = @floatFromInt(i % Warp.n); // 0, 1, 2, 3 across
    try std.testing.expectApproxEqAbs(@as(f32, 0), w.at(0, 100)[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 3), w.at(300, 100)[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), w.at(150, 40)[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 3), w.at(900, 40)[0], 0.001); // outside: the edge's value
}

test "styles leave the window whole at the start of coming in and at the end of going out" {
    const styles = [_]Style{ .tv, .genie, .dream, .spin, .flip, .fall, .accordion };
    for (styles) |st| {
        var d = Deform{ .style = st, .a = 0, .x = 100, .y = 100, .w = 400, .h = 300, .tx = 300, .ty = 1000 };
        const m = d.map(250, 220);
        try std.testing.expectApproxEqAbs(@as(f32, 250), m[0], 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 220), m[1], 0.01);
        try std.testing.expectEqual(@as(f32, 1), d.alpha());
        d.a = 1;
        try std.testing.expect(d.alpha() <= 0.001 or st == .tv or st == .genie);
    }
}

test "a genie runs every point to its target" {
    const d = Deform{ .style = .genie, .a = 1, .x = 100, .y = 100, .w = 400, .h = 300, .tx = 300, .ty = 1000 };
    for ([_][2]f32{ .{ 100, 100 }, .{ 500, 400 }, .{ 300, 250 } }) |pt| {
        const m = d.map(pt[0], pt[1]);
        try std.testing.expectApproxEqAbs(@as(f32, 300), m[0], 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 1000), m[1], 0.01);
    }
    // Halfway the window is narrower near the target than far from it.
    const half = Deform{ .style = .genie, .a = 0.5, .x = 100, .y = 100, .w = 400, .h = 300, .tx = 300, .ty = 1000 };
    const near_left = half.map(100, 400)[0];
    const near_right = half.map(500, 400)[0];
    const far_left = half.map(100, 100)[0];
    const far_right = half.map(500, 100)[0];
    try std.testing.expect(near_right - near_left < far_right - far_left);
}

test "a styled animation is the plain one for zoom and bends for the rest" {
    var d: Deform = .{};
    const zoom = atStyled(.{ .kind = .open, .start_ms = 0, .duration_ms = 100 }, 0, 0, 0, 100, 100, 1080, &d);
    try std.testing.expect(zoom.deform == null);
    try std.testing.expectApproxEqAbs(@as(f32, 0.85), zoom.scale, 0.001);
    const tv = atStyled(.{ .kind = .minimize, .style = .tv, .start_ms = 0, .duration_ms = 100 }, 50, 0, 0, 100, 100, 1080, &d);
    try std.testing.expect(tv.deform != null);
    const fade = atStyled(.{ .kind = .open, .style = .fade, .start_ms = 0, .duration_ms = 100 }, 0, 0, 0, 100, 100, 1080, &d);
    try std.testing.expect(fade.deform == null);
    try std.testing.expectEqual(@as(f32, 0), fade.alpha);
}

test "a glide starts where the window was and ends where it is" {
    var d: Deform = .{};
    const a = Anim{ .kind = .glide, .style = .glide, .start_ms = 0, .duration_ms = 100, .from = .{ 10, 20, 200, 100 } };
    // The window is now at (300, 40), 400 by 300. At the start its corners are the old rectangle's corners.
    const start = atStyled(a, 0, 300, 40, 400, 300, 1080, &d);
    try std.testing.expect(start.deform != null);
    try std.testing.expectEqual(@as(f32, 1), start.alpha);
    const tl = d.map(300, 40);
    try std.testing.expectApproxEqAbs(@as(f32, 10), tl[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 20), tl[1], 0.01);
    const br = d.map(700, 340);
    try std.testing.expectApproxEqAbs(@as(f32, 210), br[0], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 120), br[1], 0.01);
    // Halfway it is between, and at the end it is where it is.
    _ = atStyled(a, 50, 300, 40, 400, 300, 1080, &d);
    const mid = d.map(300, 40)[0];
    try std.testing.expect(mid > 10 and mid < 300);
    _ = atStyled(a, 100, 300, 40, 400, 300, 1080, &d);
    try std.testing.expectEqual([2]f32{ 700, 340 }, d.map(700, 340));
    try std.testing.expect(done(a, 100));
}

test "the speed of a desktop change" {
    try std.testing.expectEqual(@as(u32, 400), switchMs(200, 100));
    try std.testing.expectEqual(@as(u32, 800), switchMs(200, 50));
    try std.testing.expectEqual(@as(u32, 200), switchMs(200, 200));
    try std.testing.expectEqual(@as(u32, 150), switchMs(50, 300));
    try std.testing.expectEqual(@as(u32, 1000), switchMs(500, 100));
}

test "a turned window is narrower and its near edge taller" {
    const d: Deform = .{ .x = 0, .y = 0, .w = 400, .h = 300, .tilt = 0.8 };
    const left = d.map(0, 0);
    const right = d.map(400, 0);
    try std.testing.expect(right[0] - left[0] < 400);
    // The right edge is the near one for a positive angle: it reaches higher and lower than the left.
    try std.testing.expect(right[1] < left[1]);
    try std.testing.expect(d.bends());
    try std.testing.expectEqual(@as(f32, 1), d.alpha());
    // Not turned: untouched by the tilt (the default style leaves a point where it is only for the plain styles).
    const plain: Deform = .{ .style = .zoom, .x = 0, .y = 0, .w = 400, .h = 300 };
    try std.testing.expectEqual([2]f32{ 123, 45 }, plain.map(123, 45));
    try std.testing.expect(!plain.bends());
}
