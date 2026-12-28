// SPDX-License-Identifier: GPL-2.0-or-later
//! The keyboard layouts the login screen offers, and the little compositor.toml that switches its compositor
//! to one of them.

const std = @import("std");

pub const Layout = struct { code: []const u8, name: []const u8 };

/// Characters of xkb layout and variant names, and the comma between several.
pub fn plain(value: []const u8) bool {
    if (value.len > 100) return false;
    for (value) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != ',' and ch != '_' and ch != '-') return false;
    return true;
}

/// How many layouts the greeter keeps; xkeyboard-config has a few hundred at most.
pub const most = 1024;

/// The "! layout" section of xkb's rules/base.lst. Fills `out`; the slices point into `text`.
pub fn parseList(text: []const u8, out: []Layout) []Layout {
    var n: usize = 0;
    var inside = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "!")) {
            inside = std.mem.eql(u8, std.mem.trim(u8, line[1..], " \t\r"), "layout");
            continue;
        }
        if (!inside or n == out.len) continue;
        const entry = std.mem.trim(u8, line, " \t\r");
        const gap = std.mem.indexOfAny(u8, entry, " \t") orelse continue;
        const code = entry[0..gap];
        // "custom" is a placeholder for the administrator's own file.
        if (!plain(code) or std.mem.eql(u8, code, "custom")) continue;
        out[n] = .{ .code = code, .name = std.mem.trim(u8, entry[gap..], " \t") };
        n += 1;
    }
    return out[0..n];
}

/// The settings file for a choice, in `buf`; null for a value that is not a layout.
pub fn config(buf: []u8, layout: []const u8, variant: []const u8) ?[]const u8 {
    if (layout.len == 0 or !plain(layout) or !plain(variant)) return null;
    // The variant is always written: left out, the system's would be kept for another layout.
    return std.fmt.bufPrint(buf, "[input]\nlayout = \"{s}\"\nvariant = \"{s}\"\n", .{ layout, variant }) catch null;
}

test "the layout list is read and the settings file written" {
    const text = "! model\n  pc105  Generic\n! layout\n  us              English (US)\n  custom          A user-defined custom Layout\n  de              German\n! variant\n  nodeadkeys      de: German (no dead keys)\n";
    var out: [8]Layout = undefined;
    const list = parseList(text, &out);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("German", list[1].name);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("[input]\nlayout = \"de\"\nvariant = \"\"\n", config(&buf, "de", "").?);
    try std.testing.expectEqual(@as(?[]const u8, null), config(&buf, "de\"\n[keys]", ""));
}
