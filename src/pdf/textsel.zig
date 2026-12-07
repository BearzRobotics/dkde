// SPDX-License-Identifier: GPL-2.0-or-later
//! What a click on a page's text picks out, the same in both viewers (the GTK
//! one and the Windows one). Offsets are bytes into the page layout's text.

const std = @import("std");

pub const Range = struct { start: u32, end: u32 };

/// Whether a page point is on or close to a glyph (within about a line's
/// height). A press on a scanned picture or an empty margin then selects
/// nothing, instead of jumping to the nearest text, which may be far away.
pub fn nearText(lay: anytype, x: f64, y: f64) bool {
    for (lay.boxes) |b| {
        const h = @max(b.rect.y1 - b.rect.y0, 4.0);
        const dx = if (x < b.rect.x0) b.rect.x0 - x else if (x > b.rect.x1) x - b.rect.x1 else 0;
        const dy = if (y < b.rect.y0) b.rect.y0 - y else if (y > b.rect.y1) y - b.rect.y1 else 0;
        if (dy <= h * 0.6 and dx <= h * 1.5) return true;
    }
    return false;
}

/// A letter, digit or underscore, or part of a character beyond ASCII.
fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80 or c == '_';
}

/// The word around `off` in `text`; empty when there is none there.
pub fn wordAt(text: []const u8, off: usize) Range {
    var lo = @min(off, text.len);
    var hi = lo;
    while (lo > 0 and isWordByte(text[lo - 1])) lo -= 1;
    while (hi < text.len and isWordByte(text[hi])) hi += 1;
    return .{ .start = @intCast(lo), .end = @intCast(hi) };
}

/// The line around `off`, without its line break.
pub fn lineAt(text: []const u8, off: usize) Range {
    var lo = @min(off, text.len);
    var hi = lo;
    while (lo > 0 and text[lo - 1] != '\n') lo -= 1;
    while (hi < text.len and text[hi] != '\n') hi += 1;
    return .{ .start = @intCast(lo), .end = @intCast(hi) };
}

test "the word and the line around an offset" {
    const text = "one two_3, caf\u{e9}\nlast";
    try std.testing.expectEqual(Range{ .start = 4, .end = 9 }, wordAt(text, 6));
    try std.testing.expectEqual(Range{ .start = 0, .end = 3 }, wordAt(text, 3));
    try std.testing.expectEqualStrings("caf\u{e9}", text[wordAt(text, 12).start..wordAt(text, 12).end]);
    try std.testing.expectEqual(Range{ .start = 10, .end = 10 }, wordAt(text, 10));
    try std.testing.expectEqualStrings("last", text[lineAt(text, 19).start..lineAt(text, 19).end]);
    try std.testing.expectEqual(Range{ .start = 0, .end = 16 }, lineAt(text, 0));
}
