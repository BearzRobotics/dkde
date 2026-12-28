// SPDX-License-Identifier: GPL-2.0-or-later
//! Window layout policy, with no wlroots in it so it is easy to test, and so
//! the X11 window manager can use the same code later.
//!
//! Floating: windows keep the place and size the user gave them; new ones
//! are cascaded. Tiling: the windows share the work area, one master on the
//! left and the rest stacked on the right (a layout the user can tune with
//! the ratio and the gap).

const std = @import("std");

pub const Policy = enum {
    floating,
    tiling,

    pub fn toggled(self: Policy) Policy {
        return if (self == .floating) .tiling else .floating;
    }
};

pub const Rect = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
};

/// How tiled windows share the area.
pub const Kind = enum {
    /// One master window on the left, the rest stacked on the right.
    master_stack,
    /// Every window a column, side by side.
    columns,
    /// Every window a row, one under another.
    rows,
    /// One master on top, the rest side by side underneath.
    bottom_stack,
    /// As square a grid as the count allows.
    grid,
    /// Every window the whole area (the one in front shows).
    monocle,

    pub fn next(self: Kind) Kind {
        const all = std.enums.values(Kind);
        return all[(@intFromEnum(self) + 1) % all.len];
    }

    pub fn parse(name: []const u8) ?Kind {
        for (std.enums.values(Kind)) |k| {
            const tag = @tagName(k);
            if (tag.len != name.len) continue;
            var same = true;
            for (tag, name) |x, y| {
                if ((if (x == '_') '-' else x) != y) same = false;
            }
            if (same) return k;
        }
        return null;
    }
};

pub const Direction = enum { left, right, up, down };

pub const Options = struct {
    /// How windows share the area.
    kind: Kind = .master_stack,
    /// Space between windows and around the edge, in pixels.
    gap: i32 = 6,
    /// The master window's share of the width (0.1 … 0.9).
    master_ratio: f32 = 0.55,
};

/// Fills `out[0..n]` with the cells for `n` tiled windows in `area`: window 0
/// is the master (left); the others share the right column from the top.
pub fn tile(area: Rect, n: usize, options: Options, out: []Rect) void {
    std.debug.assert(out.len >= n);
    if (n == 0) return;
    const gap = options.gap;
    const inner = Rect{ .x = area.x + gap, .y = area.y + gap, .w = @max(1, area.w - 2 * gap), .h = @max(1, area.h - 2 * gap) };
    if (n == 1 or options.kind == .monocle) {
        for (out[0..n]) |*o| o.* = inner;
        return;
    }
    switch (options.kind) {
        .master_stack, .monocle => {},
        .columns => return split(inner, n, gap, true, out),
        .rows => return split(inner, n, gap, false, out),
        .bottom_stack => return bottomStack(inner, n, options, out),
        .grid => return grid(inner, n, gap, out),
    }
    const ratio = std.math.clamp(options.master_ratio, 0.1, 0.9);
    const master_w: i32 = @max(1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(inner.w - gap)) * ratio)));
    out[0] = .{ .x = inner.x, .y = inner.y, .w = master_w, .h = inner.h };
    const stack_x = inner.x + master_w + gap;
    const stack_w = @max(1, inner.x + inner.w - stack_x);
    const rows: i32 = @intCast(n - 1);
    // With many windows or a wide gap the rows and gaps do not fit: the gap
    // gives way, and no window is ever less than a pixel high.
    const row_gap = if (rows > 1) @min(gap, @max(0, @divFloor(inner.h - rows, rows - 1))) else gap;
    const row_h = @max(1, @divFloor(inner.h - row_gap * (rows - 1), rows));
    for (1..n) |i| {
        const row: i32 = @intCast(i - 1);
        // More windows than pixels: the ones too many lie on the last.
        const y = @min(inner.y + row * (row_h + row_gap), inner.y + inner.h - 1);
        out[i] = .{ .x = stack_x, .y = y, .w = stack_w, .h = @min(row_h, inner.y + inner.h - y) };
        // The last row takes what rounding left over.
        if (i == n - 1) out[i].h = @max(1, inner.y + inner.h - y);
    }
}

/// `n` equal parts of `r` side by side (`across`) or one under another, `gap` between them; no part is less than a
/// pixel, and the last takes what rounding left.
fn split(r: Rect, n: usize, gap: i32, across: bool, out: []Rect) void {
    const total: i32 = if (across) r.w else r.h;
    const count: i32 = @intCast(n);
    const g = @min(gap, @max(0, @divFloor(total - count, @max(1, count - 1))));
    const each = @max(1, @divFloor(total - g * (count - 1), count));
    for (0..n) |i| {
        const k: i32 = @intCast(i);
        const start = @min(k * (each + g), total - 1);
        const len = if (i == n - 1) @max(1, total - start) else @min(each, total - start);
        out[i] = if (across)
            .{ .x = r.x + start, .y = r.y, .w = len, .h = r.h }
        else
            .{ .x = r.x, .y = r.y + start, .w = r.w, .h = len };
    }
}

/// A master on top (its share is the ratio), the others side by side under it.
fn bottomStack(inner: Rect, n: usize, options: Options, out: []Rect) void {
    const gap = options.gap;
    const ratio = std.math.clamp(options.master_ratio, 0.1, 0.9);
    const master_h: i32 = @max(1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(inner.h - gap)) * ratio)));
    out[0] = .{ .x = inner.x, .y = inner.y, .w = inner.w, .h = @min(master_h, inner.h) };
    const y = @min(inner.y + master_h + gap, inner.y + inner.h - 1);
    const rest = Rect{ .x = inner.x, .y = y, .w = inner.w, .h = @max(1, inner.y + inner.h - y) };
    split(rest, n - 1, gap, true, out[1..]);
}

/// A grid of the fewest columns that hold `n` squarely; the last row's windows share its full width.
fn grid(inner: Rect, n: usize, gap: i32, out: []Rect) void {
    var cols: usize = 1;
    while (cols * cols < n) cols += 1;
    const rows = (n + cols - 1) / cols;
    // Rows first, then each row's windows side by side.
    var rects: [256]Rect = undefined;
    const row_count = @min(rows, rects.len);
    split(inner, row_count, gap, false, rects[0..row_count]);
    var i: usize = 0;
    for (0..row_count) |r| {
        const in_row = @min(cols, n - i);
        split(rects[r], in_row, gap, true, out[i..][0..in_row]);
        i += in_row;
    }
}

/// The window to move to from `from` going `dir`: the nearest whose centre lies that way (more along the
/// direction than across it counts as that way). Monocle has no sides, so left and up go to the previous window
/// and right and down to the next. Null when there is nothing that way.
pub fn neighbor(cells: []const Rect, from: usize, dir: Direction, kind: Kind) ?usize {
    if (from >= cells.len or cells.len < 2) return null;
    if (kind == .monocle) {
        return switch (dir) {
            .left, .up => (from + cells.len - 1) % cells.len,
            .right, .down => (from + 1) % cells.len,
        };
    }
    const a = cells[from];
    const ax = a.x + @divFloor(a.w, 2);
    const ay = a.y + @divFloor(a.h, 2);
    var best: ?usize = null;
    var best_score: i64 = 0;
    for (cells, 0..) |b, i| {
        if (i == from) continue;
        const dx: i64 = (b.x + @divFloor(b.w, 2)) - ax;
        const dy: i64 = (b.y + @divFloor(b.h, 2)) - ay;
        const along: i64 = switch (dir) {
            .left => -dx,
            .right => dx,
            .up => -dy,
            .down => dy,
        };
        const across: i64 = switch (dir) {
            .left, .right => dy,
            .up, .down => dx,
        };
        if (along <= 0 or @abs(across) > along) continue;
        const score = along * along + across * across;
        // Near ties (a master with two windows beside it) go to the earlier window, the upper one.
        if (best == null or score * 100 < best_score * 99) {
            best_score = score;
            best = i;
        }
    }
    return best;
}

/// The master ratio moved by `delta`, kept inside 0.1 to 0.9.
pub fn ratioChanged(ratio: f32, delta: f32) f32 {
    return std.math.clamp(ratio + delta, 0.1, 0.9);
}

/// Where the `index`th new floating window goes: down and to the right of
/// the previous one, wrapping before it leaves the area.
pub fn cascade(area: Rect, index: usize) struct { x: i32, y: i32 } {
    const step: i32 = 32;
    const room: i32 = @max(1, @divFloor(@divFloor(@min(area.w, area.h), 2), step));
    const k: i32 = @intCast(index % @as(usize, @intCast(room)));
    return .{ .x = area.x + 48 + k * step, .y = area.y + 48 + k * step };
}

/// `spot` moved up and left so that a window of this size stays inside `area`.
/// One larger than the area starts at its edge, where the title bar can be reached.
pub fn within(area: Rect, x: i32, y: i32, w: i32, h: i32) struct { x: i32, y: i32 } {
    return .{ .x = @max(area.x, @min(x, area.x + area.w - w)), .y = @max(area.y, @min(y, area.y + area.h - h)) };
}

test "a new window is not left partly off the screen" {
    const area = Rect{ .x = 0, .y = 0, .w = 1366, .h = 720 };
    try std.testing.expectEqual(80, within(area, 368, 368, 1000, 640).y);
    try std.testing.expectEqual(366, within(area, 400, 80, 1000, 640).x);
    try std.testing.expectEqual(48, within(area, 48, 48, 640, 420).x);
    try std.testing.expectEqual(0, within(area, 48, 48, 1000, 900).y);
}

test "one window fills the area, less the gap" {
    var out: [1]Rect = undefined;
    tile(.{ .x = 0, .y = 0, .w = 1000, .h = 600 }, 1, .{ .gap = 10 }, &out);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 10, .w = 980, .h = 580 }, out[0]);
}

test "two windows: master left, one on the right" {
    var out: [2]Rect = undefined;
    tile(.{ .x = 0, .y = 0, .w = 1000, .h = 600 }, 2, .{ .gap = 10, .master_ratio = 0.5 }, &out);
    try std.testing.expectEqual(@as(i32, 10), out[0].x);
    try std.testing.expectEqual(@as(i32, 580), out[0].h);
    try std.testing.expect(out[1].x > out[0].x + out[0].w);
    try std.testing.expectEqual(@as(i32, 990), out[1].x + out[1].w);
    try std.testing.expectEqual(@as(i32, 580), out[1].h);
}

test "stacked windows do not overlap and fill the column" {
    var out: [5]Rect = undefined;
    tile(.{ .x = 0, .y = 0, .w = 1280, .h = 720 }, 5, .{}, &out);
    for (2..5) |i| try std.testing.expect(out[i].y >= out[i - 1].y + out[i - 1].h);
    try std.testing.expectEqual(@as(i32, 720 - 6), out[4].y + out[4].h);
}

test "layout kinds parse and cycle through all" {
    try std.testing.expectEqual(Kind.bottom_stack, Kind.parse("bottom-stack").?);
    try std.testing.expect(Kind.parse("dwindle") == null);
    var k = Kind.master_stack;
    var seen: usize = 0;
    while (seen < 20) : (seen += 1) {
        k = k.next();
        if (k == .master_stack) break;
    }
    try std.testing.expectEqual(std.enums.values(Kind).len, seen + 1);
}

fn overlap(a: Rect, b: Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

test "every layout keeps windows inside the area and apart, for any count" {
    const area = Rect{ .x = 100, .y = 50, .w = 1280, .h = 720 };
    var out: [40]Rect = undefined;
    for (std.enums.values(Kind)) |kind| {
        for (1..41) |n| {
            for ([_]i32{ 0, 6, 40 }) |gap| {
                tile(area, n, .{ .kind = kind, .gap = gap }, &out);
                for (out[0..n], 0..) |r, i| {
                    try std.testing.expect(r.w >= 1 and r.h >= 1);
                    try std.testing.expect(r.x >= area.x and r.y >= area.y);
                    try std.testing.expect(r.x + r.w <= area.x + area.w and r.y + r.h <= area.y + area.h);
                    if (kind == .monocle) continue;
                    for (out[0..i]) |o| try std.testing.expect(!overlap(r, o));
                }
            }
        }
    }
}

test "columns, rows and grid shapes" {
    var out: [6]Rect = undefined;
    tile(.{ .x = 0, .y = 0, .w = 1000, .h = 600 }, 3, .{ .kind = .columns, .gap = 0 }, &out);
    try std.testing.expect(out[0].x < out[1].x and out[1].x < out[2].x);
    try std.testing.expectEqual(@as(i32, 600), out[1].h);
    tile(.{ .x = 0, .y = 0, .w = 1000, .h = 600 }, 3, .{ .kind = .rows, .gap = 0 }, &out);
    try std.testing.expect(out[0].y < out[1].y and out[1].y < out[2].y);
    tile(.{ .x = 0, .y = 0, .w = 1000, .h = 600 }, 4, .{ .kind = .grid, .gap = 0 }, &out);
    try std.testing.expectEqual(out[0].y, out[1].y);
    try std.testing.expectEqual(out[2].y, out[3].y);
    try std.testing.expect(out[2].y > out[0].y);
    tile(.{ .x = 0, .y = 0, .w = 1000, .h = 600 }, 3, .{ .kind = .monocle, .gap = 0 }, &out);
    try std.testing.expectEqual(out[0], out[2]);
    tile(.{ .x = 0, .y = 0, .w = 1000, .h = 600 }, 3, .{ .kind = .bottom_stack, .gap = 0, .master_ratio = 0.5 }, &out);
    try std.testing.expectEqual(@as(i32, 300), out[0].h);
    try std.testing.expectEqual(@as(i32, 1000), out[0].w);
    try std.testing.expectEqual(out[1].y, out[2].y);
}

test "neighbor finds the neighbour in a direction" {
    var out: [3]Rect = undefined;
    tile(.{ .x = 0, .y = 0, .w = 1000, .h = 600 }, 3, .{}, &out); // master left, two stacked right
    try std.testing.expectEqual(@as(?usize, 1), neighbor(&out, 0, .right, .master_stack));
    try std.testing.expectEqual(@as(?usize, 0), neighbor(&out, 1, .left, .master_stack));
    try std.testing.expectEqual(@as(?usize, 2), neighbor(&out, 1, .down, .master_stack));
    try std.testing.expectEqual(@as(?usize, 1), neighbor(&out, 2, .up, .master_stack));
    try std.testing.expectEqual(@as(?usize, null), neighbor(&out, 0, .left, .master_stack));
    try std.testing.expectEqual(@as(?usize, null), neighbor(&out, 0, .up, .master_stack));
    // Monocle goes by order, wrapping.
    try std.testing.expectEqual(@as(?usize, 2), neighbor(&out, 0, .left, .monocle));
    try std.testing.expectEqual(@as(?usize, 1), neighbor(&out, 0, .down, .monocle));
    try std.testing.expectEqual(@as(?usize, null), neighbor(out[0..1], 0, .right, .master_stack));
}

test "ratio stays in range" {
    try std.testing.expectEqual(@as(f32, 0.9), ratioChanged(0.88, 0.05));
    try std.testing.expectEqual(@as(f32, 0.1), ratioChanged(0.12, -0.05));
}

test "cascade steps and wraps" {
    const area = Rect{ .x = 0, .y = 0, .w = 800, .h = 600 };
    const first = cascade(area, 0);
    const second = cascade(area, 1);
    try std.testing.expect(second.x > first.x and second.y > first.y);
    try std.testing.expectEqual(first, cascade(area, 9));
}

test "policy toggles" {
    try std.testing.expectEqual(Policy.tiling, Policy.floating.toggled());
    try std.testing.expectEqual(Policy.floating, Policy.tiling.toggled());
}

/// The part of `area` a snap region covers (the same fractions labwc's regions use, thirds rounded to whole percents).
pub fn regionRect(area: Rect, region: @import("keys.zig").Region) Rect {
    const pct: [4]i32 = switch (region) {
        .left_half => .{ 0, 0, 50, 100 },
        .right_half => .{ 50, 0, 50, 100 },
        .top_half => .{ 0, 0, 100, 50 },
        .bottom_half => .{ 0, 50, 100, 50 },
        .left_third => .{ 0, 0, 33, 100 },
        .middle_third => .{ 33, 0, 34, 100 },
        .right_third => .{ 67, 0, 33, 100 },
        .left_two_thirds => .{ 0, 0, 67, 100 },
        .right_two_thirds => .{ 33, 0, 67, 100 },
        .top_left => .{ 0, 0, 50, 50 },
        .top_right => .{ 50, 0, 50, 50 },
        .bottom_left => .{ 0, 50, 50, 50 },
        .bottom_right => .{ 50, 50, 50, 50 },
    };
    return .{
        .x = area.x + @divFloor(area.w * pct[0], 100),
        .y = area.y + @divFloor(area.h * pct[1], 100),
        .w = @divFloor(area.w * pct[2], 100),
        .h = @divFloor(area.h * pct[3], 100),
    };
}

// ---- Super+arrow, as in Windows 11 ---------------------------------------------------------------------------

/// A Super+arrow press.
pub const Step = enum { left, right, up, down };

/// What a Super+arrow press does to a window: the next place in the sequence (left half, then top-left and so on),
/// the window maximized, or the window put back where it was before it was snapped or maximized.
pub const StepResult = union(enum) { region: @import("keys.zig").Region, maximize, restore, none };

/// Which half or quarter of `work` the frame `cur` fills, within `tol` pixels on each side; null for anything else
/// (a window that was placed by hand, or snapped to thirds).
pub fn regionOf(work: Rect, cur: Rect, tol: i32) ?@import("keys.zig").Region {
    const candidates = [_]@import("keys.zig").Region{ .left_half, .right_half, .top_left, .top_right, .bottom_left, .bottom_right };
    for (candidates) |r| {
        const want = regionRect(work, r);
        if (@abs(want.x - cur.x) <= tol and @abs(want.y - cur.y) <= tol and @abs(want.w - cur.w) <= tol and @abs(want.h - cur.h) <= tol) return r;
    }
    return null;
}

/// The Windows 11 sequence. A window that is neither maximized nor in a half or quarter is "loose": Left and Right
/// snap it to a half, Up maximizes it, Down does nothing. From a half, Up and Down go to the quarters; from a quarter
/// they go back to the half, or to the whole screen. A press that would leave the screen (Left on the left half)
/// does nothing.
pub fn snapStep(work: Rect, cur: Rect, maximized: bool, step: Step) StepResult {
    const none: StepResult = .none;
    if (maximized) return switch (step) {
        .left => .{ .region = .left_half },
        .right => .{ .region = .right_half },
        .up => none,
        .down => .restore,
    };
    const here = regionOf(work, cur, 2) orelse return switch (step) {
        .left => .{ .region = .left_half },
        .right => .{ .region = .right_half },
        .up => .maximize,
        .down => none,
    };
    return switch (here) {
        .left_half => switch (step) {
            .left => none,
            .right => .restore,
            .up => .{ .region = .top_left },
            .down => .{ .region = .bottom_left },
        },
        .right_half => switch (step) {
            .left => .restore,
            .right => none,
            .up => .{ .region = .top_right },
            .down => .{ .region = .bottom_right },
        },
        .top_left => switch (step) {
            .left => none,
            .right => .{ .region = .top_right },
            .up => .maximize,
            .down => .{ .region = .left_half },
        },
        .top_right => switch (step) {
            .left => .{ .region = .top_left },
            .right => none,
            .up => .maximize,
            .down => .{ .region = .right_half },
        },
        .bottom_left => switch (step) {
            .left => none,
            .right => .{ .region = .bottom_right },
            .up => .{ .region = .left_half },
            .down => .restore,
        },
        .bottom_right => switch (step) {
            .left => .{ .region = .bottom_left },
            .right => none,
            .up => .{ .region = .right_half },
            .down => .restore,
        },
        else => none,
    };
}

test "Super+arrow follows the Windows 11 sequence" {
    const work = Rect{ .x = 0, .y = 0, .w = 1000, .h = 600 };
    const loose = Rect{ .x = 120, .y = 90, .w = 400, .h = 300 };
    try std.testing.expectEqual(StepResult{ .region = .left_half }, snapStep(work, loose, false, .left));
    try std.testing.expectEqual(StepResult{ .region = .right_half }, snapStep(work, loose, false, .right));
    try std.testing.expectEqual(StepResult.maximize, snapStep(work, loose, false, .up));
    try std.testing.expectEqual(StepResult.none, snapStep(work, loose, false, .down));
    // Maximized: Down gives the old size back, Left and Right snap, Up stays.
    try std.testing.expectEqual(StepResult.restore, snapStep(work, work, true, .down));
    try std.testing.expectEqual(StepResult{ .region = .right_half }, snapStep(work, work, true, .right));
    try std.testing.expectEqual(StepResult.none, snapStep(work, work, true, .up));
    // Left half: Up and Down reach the corners, Right gives the old size back, Left stays.
    const left = regionRect(work, .left_half);
    try std.testing.expectEqual(StepResult{ .region = .top_left }, snapStep(work, left, false, .up));
    try std.testing.expectEqual(StepResult{ .region = .bottom_left }, snapStep(work, left, false, .down));
    try std.testing.expectEqual(StepResult.restore, snapStep(work, left, false, .right));
    try std.testing.expectEqual(StepResult.none, snapStep(work, left, false, .left));
    // A quarter: sideways to the neighbour, Up to the half or the whole screen, Down to the half or out.
    const tr = regionRect(work, .top_right);
    try std.testing.expectEqual(StepResult{ .region = .top_left }, snapStep(work, tr, false, .left));
    try std.testing.expectEqual(StepResult.maximize, snapStep(work, tr, false, .up));
    try std.testing.expectEqual(StepResult{ .region = .right_half }, snapStep(work, tr, false, .down));
    const bl = regionRect(work, .bottom_left);
    try std.testing.expectEqual(StepResult{ .region = .left_half }, snapStep(work, bl, false, .up));
    try std.testing.expectEqual(StepResult.restore, snapStep(work, bl, false, .down));
    // A window one pixel off its half is still in it; a third is a loose window.
    try std.testing.expectEqual(StepResult{ .region = .top_right }, snapStep(work, .{ .x = 501, .y = 0, .w = 499, .h = 600 }, false, .up));
    try std.testing.expectEqual(StepResult{ .region = .left_half }, snapStep(work, regionRect(work, .left_third), false, .left));
}

/// Where a dragged window goes when the pointer is let go at the screen's edge (as in Windows): the left or
/// right edge snaps to that half, a corner to that quarter, the top edge maximizes. The bottom edge does nothing.
pub const EdgeZone = enum { maximize, left, right, top_left, top_right, bottom_left, bottom_right };

pub fn edgeZone(box: Rect, x: i32, y: i32, margin: i32, corner: i32) ?EdgeZone {
    const near_l = x < box.x + margin;
    const near_r = x >= box.x + box.w - margin;
    const near_t = y < box.y + margin;
    if (near_l or near_r) {
        if (y < box.y + corner) return if (near_l) .top_left else .top_right;
        if (y >= box.y + box.h - corner) return if (near_l) .bottom_left else .bottom_right;
        return if (near_l) .left else .right;
    }
    if (near_t) return .maximize;
    return null;
}

/// The snap region a zone stands for; null for the top edge, which maximizes.
pub fn zoneRegion(zone: EdgeZone) ?@import("keys.zig").Region {
    return switch (zone) {
        .maximize => null,
        .left => .left_half,
        .right => .right_half,
        .top_left => .top_left,
        .top_right => .top_right,
        .bottom_left => .bottom_left,
        .bottom_right => .bottom_right,
    };
}

// ---- the layout overlay at the top of the screen (as in Windows 11) -------------------------------------------

const Region = @import("keys.zig").Region;

/// The arrangements offered while a window is dragged to the top of the screen (the same ones Super+Z offers).
pub const snap_layouts = [_][]const Region{
    &.{ .left_half, .right_half },
    &.{ .left_two_thirds, .right_third },
    &.{ .left_third, .right_two_thirds },
    &.{ .left_third, .middle_third, .right_third },
    &.{ .top_left, .top_right, .bottom_left, .bottom_right },
    &.{ .left_half, .top_right, .bottom_right },
    &.{ .top_left, .bottom_left, .right_half },
    &.{ .top_half, .bottom_half },
};

/// Which layouts the card offers, as bits (bit i is `snap_layouts[i]`). The default: halves, quarters, a half beside
/// two quarters, and two quarters beside a half (layouts 1, 5, 6 and 7 of the list written 1 to 8 in the settings).
pub const default_choices: u16 = 0b0111_0001;
pub var choices: u16 = default_choices;

pub fn isShown(i: usize) bool {
    return i < snap_layouts.len and choices & (@as(u16, 1) << @intCast(i)) != 0;
}

pub fn shownCount() usize {
    var n: usize = 0;
    for (0..snap_layouts.len) |i| {
        if (isShown(i)) n += 1;
    }
    return n;
}

/// Where layout `i` stands on the card: how many shown layouts come before it.
fn slotOf(i: usize) usize {
    var n: usize = 0;
    for (0..i) |j| {
        if (isShown(j)) n += 1;
    }
    return n;
}

/// The bits for a list of layout numbers (1 to `snap_layouts.len`); numbers outside that are skipped.
pub fn choicesFrom(numbers: []const i64) u16 {
    var mask: u16 = 0;
    for (numbers) |n| {
        if (n >= 1 and n <= snap_layouts.len) mask |= @as(u16, 1) << @intCast(n - 1);
    }
    return mask;
}

pub const overlay = struct {
    pub const cols: i32 = 4;
    // Small on purpose: the card is only there to be hit while a window is being dragged (it was 120x76
    // cells with 10 and 12 pixels around them, 534x186 in all; now 424x144).
    pub const cell_w: i32 = 96;
    pub const cell_h: i32 = 60;
    pub const gap: i32 = 8;
    pub const pad: i32 = 8;
    /// The overlay appears when the pointer is this close to the top of the screen.
    pub const reveal: i32 = 48;
    /// The card sits this far below the top edge.
    pub const top: i32 = 10;
};

/// The card that holds the thumbnails, centred at the top of `box` (an output).
pub fn overlayCard(box: Rect) Rect {
    const shown: i32 = @intCast(@max(shownCount(), 1));
    const rows: i32 = @divFloor(shown + overlay.cols - 1, overlay.cols);
    const cols: i32 = @min(shown, overlay.cols);
    const w = cols * overlay.cell_w + (cols - 1) * overlay.gap + 2 * overlay.pad;
    const h = rows * overlay.cell_h + (rows - 1) * overlay.gap + 2 * overlay.pad;
    return .{ .x = box.x + @divFloor(box.w - w, 2), .y = box.y + overlay.top, .w = w, .h = h };
}

/// The thumbnail of layout `i` inside `card`.
pub fn overlayCell(card: Rect, i: usize) Rect {
    const slot = slotOf(i);
    const col: i32 = @intCast(slot % @as(usize, @intCast(overlay.cols)));
    const row: i32 = @intCast(slot / @as(usize, @intCast(overlay.cols)));
    return .{
        .x = card.x + overlay.pad + col * (overlay.cell_w + overlay.gap),
        .y = card.y + overlay.pad + row * (overlay.cell_h + overlay.gap),
        .w = overlay.cell_w,
        .h = overlay.cell_h,
    };
}

/// Zone `j` of layout `i` as drawn inside its thumbnail (a little smaller, so neighbours do not touch).
pub fn overlayZone(card: Rect, i: usize, j: usize) Rect {
    const cell = overlayCell(card, i);
    const r = regionRect(cell, snap_layouts[i][j]);
    return .{ .x = r.x + 2, .y = r.y + 2, .w = @max(r.w - 4, 1), .h = @max(r.h - 4, 1) };
}

fn inside(r: Rect, x: i32, y: i32) bool {
    return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
}

/// Which overlay zone (layout, zone) is under (x, y), if any.
pub const ZoneIndex = struct { i: usize, j: usize };

pub fn overlayZoneAt(box: Rect, x: i32, y: i32) ?ZoneIndex {
    const card = overlayCard(box);
    for (snap_layouts, 0..) |l, i| {
        if (!isShown(i)) continue;
        for (l, 0..) |_, j| {
            if (inside(overlayZone(card, i, j), x, y)) return .{ .i = i, .j = j };
        }
    }
    return null;
}

/// The snap region of the overlay zone under (x, y), if any.
pub fn overlayHit(box: Rect, x: i32, y: i32) ?Region {
    const hit = overlayZoneAt(box, x, y) orelse return null;
    return snap_layouts[hit.i][hit.j];
}

pub const Target = union(enum) { region: Region, maximize };

/// What dropping the dragged window at (x, y) would do, and whether the overlay shows. `overlay_was` keeps the
/// card up while the pointer moves down onto it from the top edge. `overlay_enabled` is the "snap-layouts"
/// setting: without it there is no card, and the top edge maximizes as the other edges snap.
pub fn dropTarget(box: Rect, x: i32, y: i32, overlay_was: bool, overlay_enabled: bool) struct { overlay: bool, target: ?Target } {
    const card = overlayCard(box);
    const held = Rect{ .x = card.x - 8, .y = box.y, .w = card.w + 16, .h = card.y + card.h + 8 - box.y };
    const show = overlay_enabled and shownCount() > 0 and (y < box.y + overlay.reveal or (overlay_was and inside(held, x, y)));
    if (show) if (overlayHit(box, x, y)) |region| return .{ .overlay = true, .target = .{ .region = region } };
    const edge = edgeZone(box, x, y, 8, 80) orelse return .{ .overlay = show, .target = null };
    return .{ .overlay = show, .target = if (zoneRegion(edge)) |r| .{ .region = r } else .maximize };
}

test "the card shows only the chosen layouts, side by side" {
    const saved = choices;
    defer choices = saved;
    choices = default_choices;
    try std.testing.expectEqual(@as(usize, 4), shownCount());
    try std.testing.expect(isShown(0) and !isShown(1) and !isShown(3) and isShown(4) and isShown(5) and isShown(6) and !isShown(7));
    const box = Rect{ .x = 0, .y = 0, .w = 1280, .h = 720 };
    const card = overlayCard(box);
    // Four layouts make one row: the second shown layout (number 5) is in the second cell.
    try std.testing.expectEqual(overlayCell(card, 4).x, card.x + overlay.pad + overlay.cell_w + overlay.gap);
    try std.testing.expectEqual(overlayCell(card, 4).y, overlayCell(card, 0).y);
    // A layout that is not shown is never hit.
    const hidden_zone = overlayZone(card, 1, 0);
    const hit = overlayZoneAt(box, hidden_zone.x + 3, hidden_zone.y + 3);
    try std.testing.expect(hit == null or hit.?.i != 1);
    // Five shown: a second row. One shown: a card one cell wide.
    choices = 0b0001_1111;
    try std.testing.expect(overlayCard(box).h > card.h);
    choices = 0b0000_0100;
    try std.testing.expectEqual(overlay.cell_w + 2 * overlay.pad, overlayCard(box).w);
    // None shown: no card at all, the top edge maximizes.
    choices = 0;
    try std.testing.expect(!dropTarget(box, 640, 20, false, true).overlay);
    try std.testing.expect(dropTarget(box, 640, 2, false, true).target.? == .maximize);
    // Numbers from the settings file.
    try std.testing.expectEqual(@as(u16, 0b0111_0001), choicesFrom(&.{ 1, 5, 6, 7, 0, 9, -3 }));
    try std.testing.expectEqual(@as(u16, 0), choicesFrom(&.{}));
}

test "overlay hit testing" {
    choices = default_choices;
    const box = Rect{ .x = 0, .y = 0, .w = 1280, .h = 720 };
    const card = overlayCard(box);
    // The first layout's left zone.
    const z = overlayZone(card, 0, 0);
    try std.testing.expectEqual(Region.left_half, overlayHit(box, z.x + 3, z.y + 3).?);
    const second = overlayZone(card, 0, 1);
    try std.testing.expectEqual(Region.right_half, dropTarget(box, second.x + 3, second.y + 3, true, true).target.?.region);
    try std.testing.expect(dropTarget(box, second.x + 3, second.y + 3, true, true).overlay);
    // Switched off: no card at the top, the edge still maximizes.
    try std.testing.expect(!dropTarget(box, second.x + 3, second.y + 3, true, false).overlay);
    try std.testing.expect(dropTarget(box, 640, 2, false, false).target.? == .maximize);
    // Far from the top: no overlay, no target.
    const away = dropTarget(box, 640, 400, false, true);
    try std.testing.expect(!away.overlay and away.target == null);
    // The very top, off the card: maximize.
    try std.testing.expect(dropTarget(box, 100, 2, false, true).target.? == .maximize);
}

test "edge zones" {
    const box = Rect{ .x = 0, .y = 0, .w = 1000, .h = 600 };
    try std.testing.expectEqual(EdgeZone.left, edgeZone(box, 2, 300, 8, 80).?);
    try std.testing.expectEqual(EdgeZone.right, edgeZone(box, 999, 300, 8, 80).?);
    try std.testing.expectEqual(EdgeZone.maximize, edgeZone(box, 500, 3, 8, 80).?);
    try std.testing.expectEqual(EdgeZone.top_left, edgeZone(box, 1, 10, 8, 80).?);
    try std.testing.expectEqual(EdgeZone.bottom_right, edgeZone(box, 998, 590, 8, 80).?);
    try std.testing.expect(edgeZone(box, 500, 300, 8, 80) == null);
    try std.testing.expect(edgeZone(box, 500, 599, 8, 80) == null);
}

test "regions" {
    const area = Rect{ .x = 0, .y = 0, .w = 1000, .h = 600 };
    try std.testing.expectEqual(Rect{ .x = 500, .y = 0, .w = 500, .h = 600 }, regionRect(area, .right_half));
    try std.testing.expectEqual(Rect{ .x = 500, .y = 300, .w = 500, .h = 300 }, regionRect(area, .bottom_right));
    const mid = regionRect(area, .middle_third);
    try std.testing.expectEqual(@as(i32, 330), mid.x);
}

test "no tiled window gets a size below one, however many or however wide the gap" {
    var out: [900]Rect = undefined;
    const area: Rect = .{ .x = 0, .y = 0, .w = 1280, .h = 720 };
    for ([_]i32{ 0, 8, 200, 600 }) |gap| for ([_]usize{ 2, 4, 5, 100, 900 }) |n| {
        tile(area, n, .{ .gap = gap }, &out);
        for (out[0..n]) |cell| {
            try std.testing.expect(cell.w >= 1 and cell.h >= 1);
            try std.testing.expect(cell.y >= 0 and cell.y + cell.h <= area.h);
        }
    };
    // Where they fit, the gap is as asked.
    tile(area, 4, .{ .gap = 10 }, &out);
    try std.testing.expectEqual(@as(i32, 10), out[2].y - (out[1].y + out[1].h));
}
