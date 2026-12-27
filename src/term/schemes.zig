// SPDX-License-Identifier: GPL-2.0-or-later
//! The colour schemes dkde-term offers: the shared engine's (termcore, which has them all since dkterm 0.5.0) and the
//! scheme files of the user and the system, so the terminal and its Settings page list the same ones.

const std = @import("std");
const termcore = @import("termcore");

pub const Scheme = termcore.schemes.Scheme;

/// The scheme a profile uses when it names none (or an unknown one): the Linux console's own colours,
/// which termcore (dkterm 0.4.0 and later) provides as "linux".
pub const default_scheme = termcore.schemes.default_scheme;

/// Every built-in scheme's name, for menus and Settings (dkterm 0.5.0 and later has them all).
pub const names = blk: {
    var list: [termcore.schemes.names.len][:0]const u8 = undefined;
    for (termcore.schemes.names, 0..) |n, i| list[i] = n[0..n.len :0];
    break :blk list;
};

/// Looks a built-in scheme up by name (any case); unknown names give the default.
pub fn scheme(name: []const u8) Scheme {
    return termcore.schemes.scheme(name);
}

/// The scheme `name` names: a file of the user's (~/.config/dkterm/schemes, or under $XDG_CONFIG_HOME), else one of
/// the system's (/etc/dkterm/schemes, /usr/share/dkterm/schemes), else the built-in one, else the default. The files
/// are read here, with this program's rights; one that is too large or does not follow the shape is left out whole.
pub fn schemeWithFiles(gpa: std.mem.Allocator, io: std.Io, name: []const u8) Scheme {
    var catalog = termcore.schemefiles.Catalog.init(gpa);
    defer catalog.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else null;
    const xdg = if (std.c.getenv("XDG_CONFIG_HOME")) |x| std.mem.span(x) else null;
    _ = catalog.loadStandard(io, termcore.schemefiles.userDir(&buf, home, xdg));
    return catalog.scheme(name);
}

/// Where the user's own scheme files live: `$XDG_CONFIG_HOME/dkterm/schemes` or `~/.config/dkterm/schemes`.
pub fn userDir(buf: []u8) ?[]const u8 {
    const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else null;
    const xdg = if (std.c.getenv("XDG_CONFIG_HOME")) |x| std.mem.span(x) else null;
    return termcore.schemefiles.userDir(buf, home, xdg);
}

/// A name a scheme file can be saved under: 1 to 48 of letters, digits, `-`, `_` and `.` (not first), so that it is
/// one plain file name inside the folder and can never reach out of it.
pub fn validFileName(name: []const u8) bool {
    if (name.len == 0 or name.len > termcore.schemefiles.max_name_len) return false;
    if (name[0] == '.') return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    }
    return true;
}

/// The text of a scheme file for `s`, in the shape dkterm reads back.
pub fn render(gpa: std.mem.Allocator, name: []const u8, s: Scheme) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.print(gpa, "name = \"{s}\"\nbackground = \"#{x:0>6}\"\nforeground = \"#{x:0>6}\"\nansi = [\n", .{ name, s.background, s.foreground });
    for (0..2) |row| {
        try out.appendSlice(gpa, "  ");
        for (0..8) |i| try out.print(gpa, "\"#{x:0>6}\",{s}", .{ s.ansi[row * 8 + i], if (i == 7) "" else " " });
        try out.append(gpa, '\n');
    }
    try out.appendSlice(gpa, "]\n");
    return out.toOwnedSlice(gpa);
}

/// Every scheme name for a menu: the built-in ones, then the files' that are not the same name in another case.
/// The caller frees each name and the list.
pub fn allNames(gpa: std.mem.Allocator, io: std.Io) ![][:0]u8 {
    var list: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (list.items) |n| gpa.free(n);
        list.deinit(gpa);
    }
    for (names) |n| try list.append(gpa, try gpa.dupeSentinel(u8, n, 0));
    var catalog = termcore.schemefiles.Catalog.init(gpa);
    defer catalog.deinit();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    _ = catalog.loadStandard(io, userDir(&buf));
    for (catalog.items.items) |*c| {
        var seen = false;
        for (list.items) |n| seen = seen or std.ascii.eqlIgnoreCase(n, c.name());
        if (!seen) try list.append(gpa, try gpa.dupeSentinel(u8, c.name(), 0));
    }
    return list.toOwnedSlice(gpa);
}

/// Profile keys that override one colour of the chosen scheme: `color-background`,
/// `color-foreground` and `color-0` to `color-15` (the ANSI colours). Empty or missing keeps the scheme's.
pub const override_keys = [18][:0]const u8{
    "color-background", "color-foreground",
    "color-0",          "color-1",
    "color-2",          "color-3",
    "color-4",          "color-5",
    "color-6",          "color-7",
    "color-8",          "color-9",
    "color-10",         "color-11",
    "color-12",         "color-13",
    "color-14",         "color-15",
};

/// Reads "#rrggbb" or "rgb(r, g, b)" (what GTK writes); null for anything else.
pub fn parseColor(text: []const u8) ?u24 {
    const t = std.mem.trim(u8, text, " ");
    if (t.len == 7 and t[0] == '#') return std.fmt.parseInt(u24, t[1..], 16) catch null;
    if (std.mem.startsWith(u8, t, "rgb(") and t[t.len - 1] == ')') {
        var parts = std.mem.splitScalar(u8, t[4 .. t.len - 1], ',');
        var rgb: u24 = 0;
        for (0..3) |_| {
            const part = std.mem.trim(u8, parts.next() orelse return null, " ");
            const v = std.fmt.parseInt(u8, part, 10) catch return null;
            rgb = rgb << 8 | v;
        }
        if (parts.next() != null) return null;
        return rgb;
    }
    return null;
}

/// Puts one override (index into `override_keys`) onto a scheme. A value that is not a colour changes nothing.
pub fn applyOverride(s: *Scheme, index: usize, value: []const u8) void {
    const c = parseColor(value) orelse return;
    switch (index) {
        0 => s.background = c,
        1 => s.foreground = c,
        else => if (index < override_keys.len) {
            s.ansi[index - 2] = c;
        },
    }
}

test "the Linux console palette is the kernel's" {
    const s = scheme("linux");
    try std.testing.expectEqual(@as(u24, 0x000000), s.ansi[0]);
    try std.testing.expectEqual(@as(u24, 0xAA0000), s.ansi[1]);
    try std.testing.expectEqual(@as(u24, 0xAA5500), s.ansi[3]);
    try std.testing.expectEqual(@as(u24, 0xAAAAAA), s.ansi[7]);
    try std.testing.expectEqual(@as(u24, 0xFFFFFF), s.ansi[15]);
    // Unknown names land on it, and campbell is still there by name.
    try std.testing.expectEqual(@as(u24, 0xAA0000), scheme("no-such").ansi[1]);
    try std.testing.expectEqual(@as(u24, 0xC50F1F), scheme("Campbell").ansi[1]);
}

test "overrides change one colour and ignore junk" {
    var s = scheme("linux");
    applyOverride(&s, 0, "#102030");
    applyOverride(&s, 3, "rgb(255,0, 128)");
    applyOverride(&s, 4, "banana");
    applyOverride(&s, 99, "#ffffff");
    try std.testing.expectEqual(@as(u24, 0x102030), s.background);
    try std.testing.expectEqual(@as(u24, 0xFF0080), s.ansi[1]);
    try std.testing.expectEqual(@as(u24, 0xAA5500), s.ansi[3]);
    try std.testing.expectEqual(@as(u24, 0x00AA00), s.ansi[2]);
}

test "the built-in schemes are found and listed" {
    try std.testing.expectEqual(@as(u24, 0x282A36), scheme("Dracula").background);
    try std.testing.expectEqual(@as(u24, 0x1E1E2E), scheme("catppuccin-mocha").background);
    try std.testing.expect(names.len >= 16);
    for (names) |n| _ = scheme(n);
}

test "a scheme file is found by its name and replaces a built-in one" {
    const gpa = std.testing.allocator;
    var catalog = termcore.schemefiles.Catalog.init(gpa);
    defer catalog.deinit();
    const text =
        \\background = "#101020"
        \\foreground = "#d0d0d0"
        \\ansi = ["#000000", "#cc0000", "#00cc00", "#cccc00", "#0000cc", "#cc00cc", "#00cccc", "#cccccc",
        \\        "#555555", "#ff5555", "#55ff55", "#ffff55", "#5555ff", "#ff55ff", "#55ffff", "#ffffff"]
        \\
    ;
    try catalog.addSource(text, "mine", null);
    try catalog.addSource(text, "dracula", null);
    try std.testing.expectEqual(@as(u24, 0x101020), catalog.scheme("Mine").background);
    try std.testing.expectEqual(@as(u24, 0x101020), catalog.scheme("dracula").background);
    // Unknown names still give the default.
    try std.testing.expectEqual(@as(u24, 0x000000), catalog.scheme("no-such").background);
}

test "a scheme is written in a shape that reads back" {
    const gpa = std.testing.allocator;
    const text = try render(gpa, "Mine-2", scheme("dracula"));
    defer gpa.free(text);
    var catalog = termcore.schemefiles.Catalog.init(gpa);
    defer catalog.deinit();
    try catalog.addSource(text, null, null);
    const back = catalog.scheme("mine-2");
    const want = scheme("dracula");
    try std.testing.expectEqual(want.background, back.background);
    try std.testing.expectEqual(want.foreground, back.foreground);
    try std.testing.expectEqualSlices(u24, &want.ansi, &back.ansi);
}

test "only plain file names are accepted" {
    try std.testing.expect(validFileName("my-scheme_2.1"));
    try std.testing.expect(!validFileName(""));
    try std.testing.expect(!validFileName("../x"));
    try std.testing.expect(!validFileName("a/b"));
    try std.testing.expect(!validFileName(".hidden"));
    try std.testing.expect(!validFileName("two words"));
    try std.testing.expect(!validFileName(&@as([49]u8, @splat('a'))));
}
