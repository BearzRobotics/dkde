// SPDX-License-Identifier: GPL-2.0-or-later
//! Which window a click on a taskbar button brings up, when the button stands for several of one program.

const std = @import("std");

/// The window to bring up for a click on a button with `len` windows (len > 0), in the order the taskbar lists
/// them. `active` is the one in front now, if it is this button's; `last` the one that was in front most
/// recently. A program with a window in front gives the turn to the next (a second click moves on, as on other
/// desktops); otherwise the window used last comes back, so a click needs no choosing; with no history, the first.
pub fn window(len: usize, active: ?usize, last: ?usize) usize {
    if (active) |a| return (a + 1) % len;
    if (last) |l| if (l < len) return l;
    return 0;
}

test "a click on a stack brings back the window used last" {
    try std.testing.expectEqual(@as(usize, 2), window(3, null, 2));
    // No history, or a window that has gone: the first.
    try std.testing.expectEqual(@as(usize, 0), window(3, null, null));
    try std.testing.expectEqual(@as(usize, 0), window(3, null, 5));
}

test "a click on a stack whose window is in front moves to the next" {
    try std.testing.expectEqual(@as(usize, 1), window(3, 0, 0));
    try std.testing.expectEqual(@as(usize, 0), window(3, 2, 2));
    // Two windows: back and forth.
    try std.testing.expectEqual(@as(usize, 1), window(2, 0, null));
    try std.testing.expectEqual(@as(usize, 0), window(2, 1, null));
}
