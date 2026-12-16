// SPDX-License-Identifier: GPL-2.0-or-later
//! Night light, with no wlroots in it so it can be tested: the screen turns warmer in the evening and goes
//! back in the morning. `strength` says how far along the schedule is (0 to 1), `scale` is the colour that
//! white becomes at a temperature, and `apply` joins the warmth to whatever colour filter is already in use.

const std = @import("std");
const filters = @import("filters.zig");

pub const day_minutes = 24 * 60;

/// "HH:MM" as minutes after midnight.
pub fn parseTime(text: []const u8) ?u32 {
    if (text.len != 5 or text[2] != ':') return null;
    const h = std.fmt.parseInt(u32, text[0..2], 10) catch return null;
    const m = std.fmt.parseInt(u32, text[3..5], 10) catch return null;
    if (h > 23 or m > 59) return null;
    return h * 60 + m;
}

/// How warm the screen is at `now` (minutes after midnight) for a schedule from `start` to `end`, which may
/// run past midnight. It rises over `ramp` minutes after the start and falls over `ramp` minutes before the end,
/// so the change is gradual. A schedule whose start and end are the same is on all day.
pub fn strength(now: u32, start: u32, end: u32, ramp: u32) f32 {
    if (start == end) return 1;
    const length = (end + day_minutes - start) % day_minutes;
    const into = (now + day_minutes - start) % day_minutes;
    if (into >= length) return 0;
    const r: f32 = @floatFromInt(@max(ramp, 1));
    const up = @as(f32, @floatFromInt(into)) / r;
    const down = @as(f32, @floatFromInt(length - into)) / r;
    return std.math.clamp(@min(up, down), 0, 1);
}

/// Black-body colour for a temperature, after Tanner Helland's fit (red, green, blue from 0 to 1).
fn blackBody(kelvin: f32) [3]f32 {
    const t = kelvin / 100.0;
    const r = if (t <= 66) 255.0 else 329.698727446 * std.math.pow(f32, t - 60, -0.1332047592);
    const g = if (t <= 66) 99.4708025861 * @log(t) - 161.1195681661 else 288.1221695283 * std.math.pow(f32, t - 60, -0.0755148492);
    const b = if (t >= 66) 255.0 else if (t <= 19) 0.0 else 138.5177312231 * @log(t - 10) - 305.0447927307;
    return .{ std.math.clamp(r, 0, 255) / 255.0, std.math.clamp(g, 0, 255) / 255.0, std.math.clamp(b, 0, 255) / 255.0 };
}

/// What each channel is multiplied by so that white looks like a light of `kelvin`; 6500 K changes nothing.
pub fn scale(kelvin: u32) [3]f32 {
    const k: f32 = @floatFromInt(std.math.clamp(kelvin, 1000, 6500));
    const target = blackBody(k);
    const day = blackBody(6500);
    var out: [3]f32 = undefined;
    for (0..3) |i| out[i] = std.math.clamp(target[i] / day[i], 0, 1);
    return out;
}

/// The warmth as a colour matrix (a diagonal, eased by `amount`), joined after `base`.
pub fn apply(base: filters.Matrix, kelvin: u32, amount: f32) filters.Matrix {
    const s = scale(kelvin);
    const a = std.math.clamp(amount, 0, 1);
    var out = base;
    for (0..3) |row| {
        const f = 1 + (s[row] - 1) * a;
        for (0..3) |col| out.rows[row * 3 + col] = base.rows[row * 3 + col] * f;
        out.off[row] = base.off[row] * f;
    }
    return out;
}

test "times" {
    try std.testing.expectEqual(@as(u32, 21 * 60), parseTime("21:00").?);
    try std.testing.expectEqual(@as(u32, 7 * 60 + 30), parseTime("07:30").?);
    try std.testing.expect(parseTime("24:00") == null);
    try std.testing.expect(parseTime("7:30") == null);
    try std.testing.expect(parseTime("07:60") == null);
    try std.testing.expect(parseTime("ab:cd") == null);
}

test "a schedule that runs past midnight" {
    const start = 21 * 60;
    const end = 7 * 60;
    try std.testing.expectEqual(@as(f32, 0), strength(12 * 60, start, end, 30));
    try std.testing.expectEqual(@as(f32, 1), strength(23 * 60, start, end, 30));
    try std.testing.expectEqual(@as(f32, 1), strength(3 * 60, start, end, 30));
    // Half way up the ramp after 21:00, and half way down before 07:00.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), strength(21 * 60 + 15, start, end, 30), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), strength(6 * 60 + 45, start, end, 30), 1e-4);
    try std.testing.expectEqual(@as(f32, 0), strength(7 * 60, start, end, 30));
    try std.testing.expectEqual(@as(f32, 0), strength(20 * 60 + 59, start, end, 30));
}

test "a schedule within a day, and one that is always on" {
    try std.testing.expectEqual(@as(f32, 1), strength(13 * 60, 12 * 60, 15 * 60, 10));
    try std.testing.expectEqual(@as(f32, 0), strength(16 * 60, 12 * 60, 15 * 60, 10));
    try std.testing.expectEqual(@as(f32, 1), strength(4 * 60, 8 * 60, 8 * 60, 30));
    // No ramp still works.
    try std.testing.expectEqual(@as(f32, 1), strength(13 * 60, 12 * 60, 15 * 60, 0));
}

test "daylight changes nothing and a candle cuts blue most" {
    const day = scale(6500);
    for (day) |v| try std.testing.expectApproxEqAbs(@as(f32, 1), v, 1e-3);
    const warm = scale(3000);
    try std.testing.expect(warm[0] > warm[1] and warm[1] > warm[2]);
    try std.testing.expectApproxEqAbs(@as(f32, 1), warm[0], 1e-3);
    const candle = scale(1500);
    try std.testing.expect(candle[2] < warm[2]);
}

test "the warmth joins the colour filter and eases in" {
    const none = filters.matrixFor(.none);
    const off = apply(none, 3000, 0);
    try std.testing.expectEqual(none.rows, off.rows);
    const half = apply(none, 3000, 0.5);
    const full = apply(none, 3000, 1);
    try std.testing.expect(full.rows[8] < half.rows[8] and half.rows[8] < 1);
    // A negative filter keeps its offset, scaled with the rest.
    const neg = apply(filters.matrixFor(.negative), 3000, 1);
    try std.testing.expect(neg.off[2] < 1 and neg.off[0] > 0.99);
}
