// SPDX-License-Identifier: GPL-2.0-or-later
//! Where a display goes when it is dropped on the arrangement picture. Pure arithmetic in layout
//! units (a display's pixels divided by its scale), so it is tested without a screen.
//!
//! The rules are the ones GNOME and KDE use: a display always touches another one (a pointer must be
//! able to cross), never overlaps one, and its edges line up with a neighbour's when they are close.

const std = @import("std");

pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

pub const Point = struct { x: i32, y: i32 };

/// How near an edge has to be to snap to a neighbour's edge, in layout units.
pub const snap_distance = 60;

fn overlaps(a: Rect, b: Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

fn clamp(v: i32, lo: i32, hi: i32) i32 {
    return @max(lo, @min(v, hi));
}

/// Pulls `value` to one of `targets` when it is within `snap_distance`; else keeps it.
fn snapTo(value: i32, targets: []const i32) i32 {
    var best = value;
    var distance: i32 = snap_distance + 1;
    for (targets) |t| {
        const d = @as(i32, @intCast(@abs(t - value)));
        if (d < distance) {
            distance = d;
            best = t;
        }
    }
    return best;
}

/// Where `rects[moving]` goes when it is dropped with its top-left corner near (`x`, `y`): against
/// the nearest edge of another display, lined up with that display's edges or middle when close.
/// With no other display it stays at the origin.
pub fn place(rects: []const Rect, moving: usize, x: i32, y: i32) Point {
    const me = rects[moving];
    if (rects.len < 2) return .{ .x = 0, .y = 0 };
    var best: ?Point = null;
    var best_distance: i64 = std.math.maxInt(i64);

    for (rects, 0..) |o, i| {
        if (i == moving) continue;
        // A display must share at least a quarter of the shorter edge, or the pointer
        // could cross only at a corner.
        const overlap_x = @max(1, @divTrunc(@min(me.w, o.w), 4));
        const overlap_y = @max(1, @divTrunc(@min(me.h, o.h), 4));
        const along_x = clamp(x, o.x - me.w + overlap_x, o.x + o.w - overlap_x);
        const along_y = clamp(y, o.y - me.h + overlap_y, o.y + o.h - overlap_y);
        const cx = snapTo(along_x, &.{ o.x, o.x + o.w - me.w, o.x + @divTrunc(o.w - me.w, 2) });
        const cy = snapTo(along_y, &.{ o.y, o.y + o.h - me.h, o.y + @divTrunc(o.h - me.h, 2) });
        const candidates = [_]Point{
            .{ .x = o.x + o.w, .y = cy }, // right of it
            .{ .x = o.x - me.w, .y = cy }, // left of it
            .{ .x = cx, .y = o.y + o.h }, // below it
            .{ .x = cx, .y = o.y - me.h }, // above it
        };
        for (candidates) |c| {
            const r: Rect = .{ .x = c.x, .y = c.y, .w = me.w, .h = me.h };
            var clear = true;
            for (rects, 0..) |other, j| {
                if (j != moving and overlaps(r, other)) clear = false;
            }
            if (!clear) continue;
            const dx: i64 = c.x - x;
            const dy: i64 = c.y - y;
            const d = dx * dx + dy * dy;
            if (d < best_distance) {
                best_distance = d;
                best = c;
            }
        }
    }
    if (best) |b| return b;
    // Every side is taken (a ring of displays around a small one): after the rightmost.
    var right: i32 = 0;
    for (rects, 0..) |o, i| if (i != moving) {
        right = @max(right, o.x + o.w);
    };
    return .{ .x = right, .y = 0 };
}

/// Moves every rectangle so the layout starts at (0, 0): X11 has no negative positions.
pub fn normalize(rects: []Rect) void {
    if (rects.len == 0) return;
    var min_x = rects[0].x;
    var min_y = rects[0].y;
    for (rects) |r| {
        min_x = @min(min_x, r.x);
        min_y = @min(min_y, r.y);
    }
    for (rects) |*r| {
        r.x -= min_x;
        r.y -= min_y;
    }
}

/// True when every display touches another along an edge (nothing floats free of the rest).
pub fn connected(rects: []const Rect) bool {
    if (rects.len < 2) return true;
    var reached: [32]bool = @splat(false);
    if (rects.len > reached.len) return true;
    reached[0] = true;
    var progress = true;
    while (progress) {
        progress = false;
        for (rects, 0..) |a, i| {
            if (!reached[i]) continue;
            for (rects, 0..) |b, j| {
                if (reached[j]) continue;
                if (touches(a, b)) {
                    reached[j] = true;
                    progress = true;
                }
            }
        }
    }
    for (reached[0..rects.len]) |r| if (!r) return false;
    return true;
}

fn touches(a: Rect, b: Rect) bool {
    const side_x = (a.x + a.w == b.x or b.x + b.w == a.x) and a.y < b.y + b.h and b.y < a.y + a.h;
    const side_y = (a.y + a.h == b.y or b.y + b.h == a.y) and a.x < b.x + b.w and b.x < a.x + a.w;
    return side_x or side_y;
}

/// Positions that put every display at the origin: they show the same picture.
pub fn mirrored(rects: []Rect) void {
    for (rects) |*r| {
        r.x = 0;
        r.y = 0;
    }
}

test "a dropped display attaches to the nearest side" {
    const a: Rect = .{ .x = 0, .y = 0, .w = 1920, .h = 1080 };
    var rects = [_]Rect{ a, .{ .x = 5000, .y = 5000, .w = 1280, .h = 720 } };
    // Far to the right and a bit down: right of A, edges not close enough to line up.
    var p = place(&rects, 1, 2100, 260);
    try std.testing.expectEqual(Point{ .x = 1920, .y = 260 }, p);
    // Close to the bottom edges lining up: snaps to that.
    p = place(&rects, 1, 2100, 330);
    try std.testing.expectEqual(Point{ .x = 1920, .y = 360 }, p);
    // Right of A and almost level with its top: lines up.
    p = place(&rects, 1, 2000, 30);
    try std.testing.expectEqual(Point{ .x = 1920, .y = 0 }, p);
    // Below A.
    p = place(&rects, 1, 500, 1200);
    try std.testing.expectEqual(Point{ .x = 500, .y = 1080 }, p);
    // Left of A (negative: normalize shifts it later).
    p = place(&rects, 1, -1500, 100);
    try std.testing.expectEqual(Point{ .x = -1280, .y = 100 }, p);
    // Above A, near its left edge.
    p = place(&rects, 1, 20, -800);
    try std.testing.expectEqual(Point{ .x = 0, .y = -720 }, p);
}

test "a display dropped on another is pushed out to the nearest side" {
    var rects = [_]Rect{ .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, .{ .x = 0, .y = 0, .w = 1280, .h = 720 } };
    const p = place(&rects, 1, 100, 700);
    // Overlapping A: below it is the nearest free place.
    try std.testing.expectEqual(@as(i32, 1080), p.y);
    try std.testing.expect(!overlaps(.{ .x = p.x, .y = p.y, .w = 1280, .h = 720 }, rects[0]));
}

test "three displays never overlap and stay connected" {
    var rects = [_]Rect{
        .{ .x = 0, .y = 0, .w = 1920, .h = 1080 },
        .{ .x = 1920, .y = 0, .w = 1920, .h = 1080 },
        .{ .x = 0, .y = 2000, .w = 1280, .h = 720 },
    };
    // The third is dropped over the second: it goes below it (the nearest free side).
    const p = place(&rects, 2, 2000, 400);
    rects[2].x = p.x;
    rects[2].y = p.y;
    try std.testing.expect(!overlaps(rects[2], rects[0]) and !overlaps(rects[2], rects[1]));
    try std.testing.expect(connected(&rects));
    normalize(&rects);
    try std.testing.expectEqual(@as(i32, 0), rects[0].x);
}

test "normalize, connected and mirrored" {
    var rects = [_]Rect{ .{ .x = -1280, .y = 100, .w = 1280, .h = 720 }, .{ .x = 0, .y = 0, .w = 1920, .h = 1080 } };
    try std.testing.expect(connected(&rects));
    normalize(&rects);
    try std.testing.expectEqual(@as(i32, 0), rects[0].x);
    try std.testing.expectEqual(@as(i32, 100), rects[0].y);
    try std.testing.expectEqual(@as(i32, 1280), rects[1].x);
    // A gap between them: not connected.
    rects[1].x = 1500;
    try std.testing.expect(!connected(&rects));
    mirrored(&rects);
    try std.testing.expectEqual(@as(i32, 0), rects[1].x);
    // One display alone sits at the origin.
    var one = [_]Rect{.{ .x = 300, .y = 300, .w = 100, .h = 100 }};
    try std.testing.expectEqual(Point{ .x = 0, .y = 0 }, place(&one, 0, 50, 50));
}
