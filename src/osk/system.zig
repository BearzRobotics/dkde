// SPDX-License-Identifier: GPL-2.0-or-later
//! The layouts the real keyboard is set up with, as the on-screen keyboard names them. xkb gives them as two
//! comma lists side by side: layouts "us,de" and variants ",nodeadkeys" are "us" and "de(nodeadkeys)".

const std = @import("std");

/// Appends the names to `out`; the caller frees them. Nothing is appended for an empty layout.
pub fn ids(a: std.mem.Allocator, layouts: []const u8, variants: []const u8, out: *std.ArrayList([]u8)) !void {
    var l = std.mem.splitScalar(u8, layouts, ',');
    var v = std.mem.splitScalar(u8, variants, ',');
    while (l.next()) |raw| {
        const layout = std.mem.trim(u8, raw, " \t");
        const variant = std.mem.trim(u8, v.next() orelse "", " \t");
        if (layout.len == 0) continue;
        const id = if (variant.len == 0) try a.dupe(u8, layout) else try std.fmt.allocPrint(a, "{s}({s})", .{ layout, variant });
        errdefer a.free(id);
        try out.append(a, id);
    }
}

pub const Rules = struct { layout: []const u8 = "", variant: []const u8 = "" };

/// The X server's _XKB_RULES_NAMES: rules, model, layout, variant and options, each ended by a zero byte.
pub fn rulesNames(property: []const u8) Rules {
    var it = std.mem.splitScalar(u8, property, 0);
    _ = it.next();
    _ = it.next();
    const layout = it.next() orelse "";
    return .{ .layout = layout, .variant = it.next() orelse "" };
}

test "xkb's two lists become one name each, and the X property is read" {
    const a = std.testing.allocator;
    var out: std.ArrayList([]u8) = .empty;
    defer {
        for (out.items) |id| a.free(id);
        out.deinit(a);
    }
    try ids(a, "us,de", ",nodeadkeys", &out);
    try std.testing.expectEqualStrings("us", out.items[0]);
    try std.testing.expectEqualStrings("de(nodeadkeys)", out.items[1]);
    const r = rulesNames("evdev\x00pc105\x00fr,us\x00oss,\x00\x00");
    try std.testing.expectEqualStrings("fr,us", r.layout);
    try std.testing.expectEqualStrings("oss,", r.variant);
    try std.testing.expectEqualStrings("", rulesNames("").layout);
}
