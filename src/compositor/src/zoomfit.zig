//! Zoom onto a window: the zoom and the point of the screen that stays where it is (the focus) that make a
//! window fill the screen. The composer draws `uv = focus + (uv - focus) / zoom`, so a point p of the screen
//! lands at `focus + (p - focus) * zoom`; the two numbers are worked out for each axis separately and the
//! smaller zoom wins, so the whole window shows.
//!
//! Pure and independent of wlroots (so the X11 compositor can use the same maths).

const std = @import("std");

/// Fractions of the output: the window's rectangle, each in 0 to 1.
pub const Frac = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Fit = struct { zoom: f32, fx: f32, fy: f32 };

/// The largest zoom the magnifier takes.
pub const max_zoom: f32 = 8;

/// How the screen is zoomed to show `win` filling `fill` (0.5 to 1; 0.9 leaves a margin) of the output.
/// A window that already fills the output gives zoom 1 (nothing to do).
pub fn fit(win: Frac, fill: f32) Fit {
    const f = std.math.clamp(fill, 0.5, 1);
    const w = std.math.clamp(win.w, 0.02, 1);
    const h = std.math.clamp(win.h, 0.02, 1);
    const z = std.math.clamp(f / @max(w, h), 1, max_zoom);
    // The window's centre must land in the middle: focus + (c - focus) * z = 0.5.
    return .{ .zoom = z, .fx = focusFor(win.x + w / 2, z), .fy = focusFor(win.y + h / 2, z) };
}

/// The fixed point that sends the centre `c` to 0.5 at zoom `z`; at zoom 1 any point does (0.5).
pub fn focusFor(c: f32, z: f32) f32 {
    if (z <= 1.0001) return 0.5;
    return std.math.clamp((c * z - 0.5) / (z - 1), 0, 1);
}

test "a window in the middle is zoomed about the middle" {
    const r = fit(.{ .x = 0.25, .y = 0.25, .w = 0.5, .h = 0.5 }, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 2), r.zoom, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), r.fx, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), r.fy, 0.001);
}

test "the zoom lands the window's centre in the middle of the screen" {
    const win = Frac{ .x = 0.1, .y = 0.5, .w = 0.3, .h = 0.2 };
    const r = fit(win, 0.9);
    const cx = win.x + win.w / 2;
    const cy = win.y + win.h / 2;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), r.fx + (cx - r.fx) * r.zoom, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), r.fy + (cy - r.fy) * r.zoom, 0.001);
    // The wider side limits the zoom, so the window fits: 0.9 / 0.3.
    try std.testing.expectApproxEqAbs(@as(f32, 3), r.zoom, 0.001);
}

test "a window that fills the screen needs no zoom; a tiny one is limited" {
    try std.testing.expectEqual(@as(f32, 1), fit(.{ .x = 0, .y = 0, .w = 1, .h = 1 }, 1).zoom);
    try std.testing.expectEqual(max_zoom, fit(.{ .x = 0.4, .y = 0.4, .w = 0.05, .h = 0.05 }, 1).zoom);
}

test "a window at the edge keeps the focus inside the screen" {
    const r = fit(.{ .x = 0, .y = 0, .w = 0.4, .h = 0.4 }, 1);
    try std.testing.expect(r.fx >= 0 and r.fx <= 1 and r.fy >= 0 and r.fy <= 1);
    // Its left edge is at the left of the screen.
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), r.fx + (0 - r.fx) * r.zoom, 0.05);
}
