// SPDX-License-Identifier: GPL-2.0-or-later
//! The font choosers of dkde-settings: a family drop-down with a search box, a size box and one
//! line of sample text, all in the row itself. GTK's own font dialog is a second window with a list
//! of every font that jumps to the selection whenever the list changes; this stays on the page.

const std = @import("std");
const pango = @import("pango1");

/// A font setting as the programs store it: "Family 11" (Pango's description string).
pub const Parts = struct {
    family: []const u8,
    size: u32,
};

pub const default_size: u32 = 11;
pub const min_size: u32 = 6;
pub const max_size: u32 = 72;

/// Splits "DejaVu Sans Mono 11" into family and size. A text with no trailing size keeps the whole
/// text as the family and the default size; a size outside 6..72 is clamped.
pub fn split(text: []const u8) Parts {
    const trimmed = std.mem.trim(u8, text, " ");
    const cut = std.mem.lastIndexOfScalar(u8, trimmed, ' ') orelse return .{ .family = trimmed, .size = default_size };
    const size = std.fmt.parseInt(u32, trimmed[cut + 1 ..], 10) catch return .{ .family = trimmed, .size = default_size };
    return .{ .family = std.mem.trim(u8, trimmed[0..cut], " "), .size = std.math.clamp(size, min_size, max_size) };
}

/// "Family size", for the configuration file.
pub fn join(buf: []u8, family: []const u8, size: u32) []const u8 {
    return std.fmt.bufPrint(buf, "{s} {d}", .{ family, size }) catch family;
}

/// The families the system has, sorted without regard to case. `mono_only` keeps the fixed-width
/// ones. The names are owned by the caller (free each, then the slice).
pub fn families(allocator: std.mem.Allocator, context: *pango.Context, mono_only: bool) ![][:0]u8 {
    var list: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (list.items) |n| allocator.free(n);
        list.deinit(allocator);
    }
    var found: [*]*pango.FontFamily = undefined;
    var count: c_int = 0;
    context.listFamilies(&found, &count);
    defer @import("glib2").free(@ptrCast(found));
    var i: usize = 0;
    while (i < @as(usize, @intCast(count))) : (i += 1) {
        if (mono_only and found[i].isMonospace() == 0) continue;
        try list.append(allocator, try allocator.dupeSentinel(u8, std.mem.span(found[i].getName()), 0));
    }
    std.mem.sort([:0]u8, list.items, {}, lessThan);
    return list.toOwnedSlice(allocator);
}

fn lessThan(_: void, a: [:0]u8, b: [:0]u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}

/// The position of `family` in `names` (any case), or null.
pub fn indexOf(names: []const [:0]u8, family: []const u8) ?usize {
    for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, family)) return i;
    return null;
}

test "split: family and size" {
    const a = split("DejaVu Sans Mono 11");
    try std.testing.expectEqualStrings("DejaVu Sans Mono", a.family);
    try std.testing.expectEqual(@as(u32, 11), a.size);
    const b = split("Monospace");
    try std.testing.expectEqualStrings("Monospace", b.family);
    try std.testing.expectEqual(default_size, b.size);
    // A style word before the size stays in the family text; a huge size is clamped.
    try std.testing.expectEqual(max_size, split("Noto Sans 400").size);
    try std.testing.expectEqual(min_size, split("Noto Sans 1").size);
    try std.testing.expectEqualStrings("", split("").family);
}

test "join and indexOf" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Fira Code 12", join(&buf, "Fira Code", 12));
    const names = [_][:0]u8{ @constCast("Fira Code"), @constCast("Monospace") };
    try std.testing.expectEqual(@as(?usize, 1), indexOf(&names, "monospace"));
    try std.testing.expect(indexOf(&names, "Nope") == null);
}
