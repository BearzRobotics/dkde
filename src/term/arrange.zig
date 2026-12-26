// SPDX-License-Identifier: GPL-2.0-or-later
//! The decisions the terminal window makes about its tabs and panes, without a toolkit: which tab sits where
//! after a move, which pane is nearest in a direction, which pane takes over when one closes, and whether the
//! session is written at all. `window.zig` asks these and does the widget work; here they can be tested.

const std = @import("std");

/// Where a tab ends up when it is dragged or moved to slot `at` (a place between tabs, 0 to `len`) in a strip
/// of `len` tabs, from slot `from`; null when it would stay where it is.
pub fn reorder(len: usize, from: usize, at_requested: usize) ?usize {
    var at = @min(at_requested, len);
    if (at == from or at == from + 1) return null;
    if (at > from) at -= 1;
    return at;
}

/// The slot a tab is offered for "move left" (`left`) or "move right" from position `i` of `len`; null at the
/// ends. (Slots are between tabs, so moving right means the slot after the next tab.)
pub fn neighbourSlot(len: usize, i: usize, left: bool) ?usize {
    if (left) return if (i > 0) i - 1 else null;
    return if (i + 1 < len) i + 2 else null;
}

/// The tab that follows or precedes `i` in a ring of `n`.
pub fn cycle(n: usize, i: usize, forward: bool) usize {
    return if (forward) (i + 1) % n else (i + n - 1) % n;
}

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32, visible: bool = true };
pub const Direction = enum { left, right, up, down };

/// The pane nearest to `from` on the given side, by the distance between centres, among `others` (the panes
/// except the one focused). Panes that are hidden (another is maximised) or do not lie wholly on that side
/// (within a pixel) are not candidates.
pub fn focusTarget(dir: Direction, from: Rect, others: []const Rect) ?usize {
    const fx = from.x + from.w / 2;
    const fy = from.y + from.h / 2;
    var best: ?usize = null;
    var best_d: f32 = std.math.floatMax(f32);
    for (others, 0..) |r, i| {
        if (!r.visible) continue;
        const ok = switch (dir) {
            .left => r.x + r.w <= from.x + 1,
            .right => r.x >= from.x + from.w - 1,
            .up => r.y + r.h <= from.y + 1,
            .down => r.y >= from.y + from.h - 1,
        };
        if (!ok) continue;
        const cx = r.x + r.w / 2;
        const cy = r.y + r.h / 2;
        const d = (cx - fx) * (cx - fx) + (cy - fy) * (cy - fy);
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

/// Which pane is active after the active one closed: the first of those that were in the neighbouring
/// branch (`in_sibling`, one flag per remaining pane, in order), else the first pane. The panes list is not empty.
pub fn takeOver(in_sibling: []const bool) usize {
    for (in_sibling, 0..) |yes, i| if (yes) return i;
    return 0;
}

/// Is the session written? Not by an instance run for a command, not once the program is ending on a signal,
/// and not while a drop-down terminal is open (it is not part of the session).
pub fn writesSession(started_with_command: bool, frozen: bool, any_dropdown: bool) bool {
    return !(started_with_command or frozen or any_dropdown);
}

test "dragging a tab to a slot: where it ends up" {
    // Four tabs 0 1 2 3; slots 0..4.
    try std.testing.expectEqual(@as(?usize, null), reorder(4, 1, 1)); // its own left edge
    try std.testing.expectEqual(@as(?usize, null), reorder(4, 1, 2)); // its own right edge
    try std.testing.expectEqual(@as(?usize, 0), reorder(4, 2, 0));
    try std.testing.expectEqual(@as(?usize, 3), reorder(4, 0, 4)); // to the end
    try std.testing.expectEqual(@as(?usize, 2), reorder(4, 0, 3));
    // A slot past the end counts as the end.
    try std.testing.expectEqual(@as(?usize, 3), reorder(4, 0, 99));
    // Moving the last tab to the end is nothing.
    try std.testing.expectEqual(@as(?usize, null), reorder(4, 3, 4));
}

test "move left and right at the ends and in the middle" {
    try std.testing.expectEqual(@as(?usize, null), neighbourSlot(3, 0, true));
    try std.testing.expectEqual(@as(?usize, 0), neighbourSlot(3, 1, true));
    try std.testing.expectEqual(@as(?usize, 3), neighbourSlot(3, 1, false));
    try std.testing.expectEqual(@as(?usize, null), neighbourSlot(3, 2, false));
    // And the two together land where a person expects: [a b c], move b right gives [a c b].
    const slot = neighbourSlot(3, 1, false).?;
    try std.testing.expectEqual(@as(?usize, 2), reorder(3, 1, slot));
    const left = neighbourSlot(3, 1, true).?;
    try std.testing.expectEqual(@as(?usize, 0), reorder(3, 1, left));
}

test "tabs cycle round" {
    try std.testing.expectEqual(@as(usize, 0), cycle(3, 2, true));
    try std.testing.expectEqual(@as(usize, 2), cycle(3, 0, false));
    try std.testing.expectEqual(@as(usize, 0), cycle(1, 0, true));
    try std.testing.expectEqual(@as(usize, 0), cycle(1, 0, false));
}

test "focus goes to the nearest pane on that side" {
    // Two panes on the left stacked, one on the right: a | b over c.
    const left_top: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };
    const left_bottom: Rect = .{ .x = 0, .y = 100, .w = 100, .h = 100 };
    const right: Rect = .{ .x = 100, .y = 0, .w = 100, .h = 200 };
    const others = [_]Rect{ left_bottom, right };
    try std.testing.expectEqual(@as(?usize, 1), focusTarget(.right, left_top, &others));
    try std.testing.expectEqual(@as(?usize, 0), focusTarget(.down, left_top, &others));
    try std.testing.expectEqual(@as(?usize, null), focusTarget(.left, left_top, &others));
    try std.testing.expectEqual(@as(?usize, null), focusTarget(.up, left_top, &others));
    // From the tall one on the right, left is the nearer of the two stacked panes: the top one is nearer
    // to its centre than... equal distances keep the first.
    const from_right = right;
    const stack = [_]Rect{ left_top, left_bottom };
    try std.testing.expectEqual(@as(?usize, 0), focusTarget(.left, from_right, &stack));
}

test "a hidden pane is never the target" {
    const from: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };
    const hidden: Rect = .{ .x = 100, .y = 0, .w = 100, .h = 100, .visible = false };
    const shown: Rect = .{ .x = 300, .y = 0, .w = 100, .h = 100 };
    try std.testing.expectEqual(@as(?usize, 1), focusTarget(.right, from, &.{ hidden, shown }));
    try std.testing.expectEqual(@as(?usize, null), focusTarget(.right, from, &.{hidden}));
    // Overlapping panes are not "to the right".
    try std.testing.expectEqual(@as(?usize, null), focusTarget(.right, from, &.{.{ .x = 50, .y = 0, .w = 100, .h = 100 }}));
}

test "the pane that takes over comes from the neighbouring branch" {
    try std.testing.expectEqual(@as(usize, 2), takeOver(&.{ false, false, true, true }));
    try std.testing.expectEqual(@as(usize, 0), takeOver(&.{ false, false }));
    try std.testing.expectEqual(@as(usize, 0), takeOver(&.{true}));
}

test "when the session is written" {
    try std.testing.expect(writesSession(false, false, false));
    try std.testing.expect(!writesSession(true, false, false));
    try std.testing.expect(!writesSession(false, true, false));
    try std.testing.expect(!writesSession(false, false, true));
}
