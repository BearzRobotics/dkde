// SPDX-License-Identifier: GPL-2.0-or-later
//! Themes. A theme is a folder `<id>/` holding `theme.toml` and, optionally, `style.css`,
//! wallpapers and pictures that `theme.toml` names by a path relative to the folder. It is
//! found in `$DKDE_THEME_PATH` (a colon-separated list of folders that hold themes, for
//! trying one without installing it), `$XDG_DATA_HOME/dkde/themes`, then the data folders
//! dkde ships in (`$DKDE_DATA_DIR/themes`, `<prefix>/share/dkde/themes`, `$XDG_DATA_DIRS`).
//!
//! The chosen theme is `[appearance] theme = "<id>"` in dkde.toml. It sits between the
//! system defaults and the user's own file (config.zig), so a value the user set still wins.
//! See docs/theming.md and theme.toml(5).
//!
//! Nothing here imports GTK: colours are only checked to be harmless CSS (`safeColor`);
//! the stylesheet code (style.zig) hands them to GTK, which ignores one it cannot read.

const std = @import("std");
const glib = @import("glib2");
const toml = @import("toml");

const fsio = @import("fsio.zig");
const testtmp = @import("testtmp.zig");
const paths = @import("paths.zig");

const log = std.log.scoped(.theme);

pub const file_name = "theme.toml";
pub const css_name = "style.css";
/// The folder inside a data folder that holds the themes.
pub const folder = "themes";
/// A theme.toml is a small file; anything bigger is not one.
const max_bytes = 256 * 1024;

/// The colours a theme may set, in `[colors]`, `[colors-light]` and `[colors-dark]`. The key
/// `fg-dim` is the stylesheet's variable `@dkde_fg_dim`.
pub const color_keys = [_][]const u8{
    "bg",     "fg",      "chrome-alt", "surface", "surface-dim", "container", "fg-dim", "outline",
    "outline-strong", "selection", "primary", "success", "warning", "caution", "danger", "osd",
};

/// The keys a theme may set in `[appearance]`: the same as dkde.toml's, except the ones that
/// are about the machine (export-toolkits) rather than the look.
pub const appearance_keys = [_][]const u8{ "accent", "dark", "font", "monospace-font", "icon-theme", "ui-icon-theme", "cursor-theme" };

/// The keys of `[wallpaper]` (panel.toml's, by the same names).
pub const wallpaper_keys = [_][]const u8{ "image", "color", "fit", "slideshow-dir", "slideshow-minutes" };

/// The keys of `[greeter]`.
pub const greeter_keys = [_][]const u8{ "background", "logo" };

/// The keys of `[greeter-colors]` (greeter.toml's `[colors]`).
pub const greeter_color_keys = [_][]const u8{ "background", "panel", "panel-text", "card", "card-border", "text", "accent", "input" };

/// The keys of `[terminal]`: a default for every profile that does not set the key itself.
pub const terminal_keys = [_][]const u8{
    "color-scheme",  "color-background", "color-foreground", "color-0",  "color-1",  "color-2",  "color-3",
    "color-4",       "color-5",          "color-6",          "color-7",  "color-8",  "color-9",  "color-10",
    "color-11",      "color-12",         "color-13",         "color-14", "color-15",
};

/// Keys whose value is a file or folder: a relative one is taken from the theme's folder.
pub const path_keys = [_][]const u8{ "image", "slideshow-dir", "background", "logo" };

pub fn isPathKey(key: []const u8) bool {
    for (path_keys) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

/// An id is the folder name: letters, digits, dot, dash and underscore, not starting with a
/// dot. That keeps `../` and slashes out of it.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64 or id[0] == '.') return false;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_') return false;
    }
    return true;
}

/// The name of the stylesheet variable for a colour key, or null for a key that is not one.
/// `fg-dim` gives `dkde_fg_dim`.
pub fn variableName(buf: []u8, key: []const u8) ?[]const u8 {
    for (color_keys) |k| {
        if (!std.mem.eql(u8, k, key)) continue;
        const name = std.fmt.bufPrint(buf, "dkde_{s}", .{key}) catch return null;
        std.mem.replaceScalar(u8, name, '-', '_');
        return name;
    }
    return null;
}

/// A colour (or colour expression) that is safe to write into a stylesheet: only the
/// characters colours are made of, and balanced brackets, so a value cannot end the
/// statement and add rules. Whether GTK can read it is GTK's to say.
pub fn safeColor(value: []const u8) bool {
    if (value.len == 0 or value.len > 120) return false;
    var depth: i32 = 0;
    for (value) |c| {
        switch (c) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth < 0) return false;
            },
            else => if (!std.ascii.isAlphanumeric(c) and c != '#' and c != ',' and c != '.' and c != '%' and c != ' ' and c != '-' and c != '+') return false,
        }
    }
    return depth == 0;
}

/// A theme read from its folder. Free with `deinit`.
pub const Theme = struct {
    allocator: std.mem.Allocator,
    id: []u8,
    /// The theme's folder.
    dir: []u8,
    doc: toml.Document,

    pub fn deinit(self: *Theme) void {
        self.doc.deinit();
        self.allocator.free(self.id);
        self.allocator.free(self.dir);
        self.* = undefined;
    }

    /// A string from `[group]`, borrowed from the theme; null when missing or not a string.
    pub fn string(self: *const Theme, group: []const u8, key: []const u8) ?[]const u8 {
        const table = self.doc.root.getTable(group) orelse return null;
        const v = table.get(key) orelse return null;
        return switch (v) {
            .string => |s| s,
            else => null,
        };
    }

    /// A boolean from `[group]`; null when missing or not a boolean.
    pub fn boolean(self: *const Theme, group: []const u8, key: []const u8) ?bool {
        const table = self.doc.root.getTable(group) orelse return null;
        const v = table.get(key) orelse return null;
        return switch (v) {
            .boolean => |b| b,
            else => null,
        };
    }

    /// The display name, or the id when the theme has none.
    pub fn name(self: *const Theme) []const u8 {
        return self.string("theme", "name") orelse self.id;
    }

    /// The colour set for `key` in the scheme in use: the scheme's own table
    /// (`[colors-dark]` or `[colors-light]`) first, then `[colors]`. Null when the theme sets
    /// none, or sets one that is not a safe colour.
    pub fn color(self: *const Theme, key: []const u8, dark: bool) ?[]const u8 {
        const own: []const u8 = if (dark) "colors-dark" else "colors-light";
        for ([_][]const u8{ own, "colors" }) |group| {
            const value = self.string(group, key) orelse continue;
            if (safeColor(value)) return value;
            log.warn("{s}: [{s}] {s}: '{s}' is not a colour; ignored", .{ self.id, group, key, value });
        }
        return null;
    }

    /// The path of the theme's own stylesheet, when it has one (owned by the caller).
    pub fn stylesheet(self: *const Theme, allocator: std.mem.Allocator) !?[:0]u8 {
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ self.dir, css_name }, 0);
        if (glib.fileTest(path, .{ .is_regular = true }) != 0) return path;
        allocator.free(path);
        return null;
    }

    /// `value` made absolute: a relative path is taken from the theme's folder; an absolute
    /// one, and a `~/` one, stay as they are (owned by the caller).
    pub fn resolve(self: *const Theme, allocator: std.mem.Allocator, value: []const u8) ![]u8 {
        if (value.len == 0 or value[0] == '/' or std.mem.startsWith(u8, value, "~/")) return allocator.dupe(u8, value);
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ self.dir, value });
    }
};

/// Where themes are looked for, best first (each owned; free with `freeDirs`).
pub fn searchDirs(allocator: std.mem.Allocator) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |d| allocator.free(d);
        out.deinit(allocator);
    }
    if (glib.getenv("DKDE_THEME_PATH")) |dirs_text| {
        var parts = std.mem.splitScalar(u8, std.mem.span(dirs_text), ':');
        while (parts.next()) |part| if (part.len > 0) try out.append(allocator, try allocator.dupe(u8, part));
    }
    try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}/dkde/{s}", .{ std.mem.span(glib.getUserDataDir()), folder }));
    const bases = try paths.systemDataDirs(allocator);
    defer paths.freeDirs(allocator, bases);
    for (bases) |base| try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, folder }));
    return out.toOwnedSlice(allocator);
}

pub fn freeDirs(allocator: std.mem.Allocator, dirs: [][]u8) void {
    for (dirs) |d| allocator.free(d);
    allocator.free(dirs);
}

/// Reads the theme in folder `dir`. Null when there is no theme.toml; an error when it does
/// not parse (and the reason is logged).
pub fn readFolder(allocator: std.mem.Allocator, id: []const u8, dir: []const u8) !?Theme {
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, file_name }, 0);
    defer allocator.free(path);
    var file = (try fsio.openRead(path)) orelse return null;
    const io = fsio.io();
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    var diag: toml.Diagnostic = .{};
    var doc = toml.Document.parseReader(allocator, &reader.interface, .{ .max_bytes = max_bytes }, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("{s}:{f}: {s}", .{ path, diag, @errorName(e) });
            return error.MalformedTheme;
        },
    };
    errdefer doc.deinit();
    const id_copy = try allocator.dupe(u8, id);
    errdefer allocator.free(id_copy);
    return .{ .allocator = allocator, .id = id_copy, .dir = try allocator.dupe(u8, dir), .doc = doc };
}

/// The folder of theme `id`, or null when none of the search folders has it.
pub fn find(allocator: std.mem.Allocator, id: []const u8) !?[]u8 {
    if (!validId(id)) return null;
    const dirs = try searchDirs(allocator);
    defer freeDirs(allocator, dirs);
    for (dirs) |parent| {
        const candidate = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent, id });
        const file = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ candidate, file_name }, 0);
        defer allocator.free(file);
        if (glib.fileTest(file, .{ .is_regular = true }) != 0) return candidate;
        allocator.free(candidate);
    }
    return null;
}

/// Loads theme `id`. Null when it is not installed or does not parse (the reason is logged).
pub fn load(allocator: std.mem.Allocator, id: []const u8) ?Theme {
    if (id.len == 0) return null;
    if (!validId(id)) {
        log.warn("'{s}' is not a theme name (letters, digits, dot, dash, underscore)", .{id});
        return null;
    }
    const dir = (find(allocator, id) catch return null) orelse {
        log.warn("theme '{s}' is not installed", .{id});
        return null;
    };
    defer allocator.free(dir);
    return (readFolder(allocator, id, dir) catch return null) orelse null;
}

/// One installed theme, for a list.
pub const Info = struct {
    id: []u8,
    name: []u8,
    description: []u8,
    dir: []u8,
};

/// Every installed theme, each id once (the first folder that has it wins), by name.
/// Free with `freeList`.
pub fn list(allocator: std.mem.Allocator) ![]Info {
    var out: std.ArrayList(Info) = .empty;
    errdefer {
        for (out.items) |i| {
            allocator.free(i.id);
            allocator.free(i.name);
            allocator.free(i.description);
            allocator.free(i.dir);
        }
        out.deinit(allocator);
    }
    const dirs = try searchDirs(allocator);
    defer freeDirs(allocator, dirs);
    for (dirs) |parent| {
        const parent_z = try allocator.dupeSentinel(u8, parent, 0);
        defer allocator.free(parent_z);
        const handle = glib.Dir.open(parent_z, 0, null) orelse continue;
        defer handle.close();
        while (@as(?[*:0]const u8, @ptrCast(handle.readName()))) |n| {
            const id = std.mem.span(n);
            if (!validId(id)) continue;
            var seen = false;
            for (out.items) |have| if (std.mem.eql(u8, have.id, id)) {
                seen = true;
                break;
            };
            if (seen) continue;
            const dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ parent, id });
            defer allocator.free(dir);
            var theme = (readFolder(allocator, id, dir) catch continue) orelse continue;
            defer theme.deinit();
            try out.append(allocator, .{
                .id = try allocator.dupe(u8, id),
                .name = try allocator.dupe(u8, theme.name()),
                .description = try allocator.dupe(u8, theme.string("theme", "description") orelse ""),
                .dir = try allocator.dupe(u8, dir),
            });
        }
    }
    std.mem.sort(Info, out.items, {}, struct {
        fn less(_: void, a: Info, b: Info) bool {
            return std.ascii.lessThanIgnoreCase(a.name, b.name);
        }
    }.less);
    return out.toOwnedSlice(allocator);
}

pub fn freeList(allocator: std.mem.Allocator, items: []Info) void {
    for (items) |i| {
        allocator.free(i.id);
        allocator.free(i.name);
        allocator.free(i.description);
        allocator.free(i.dir);
    }
    allocator.free(items);
}

// ---- tests ----------------------------------------------------------------------------------

test "theme names are folder names and nothing else" {
    try std.testing.expect(validId("midnight"));
    try std.testing.expect(validId("Fenrir-Dark_2.1"));
    try std.testing.expect(!validId(""));
    try std.testing.expect(!validId(".hidden"));
    try std.testing.expect(!validId("../etc"));
    try std.testing.expect(!validId("a/b"));
    try std.testing.expect(!validId("a b"));
    try std.testing.expect(!validId("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"));
}

test "colour keys become the stylesheet's variables" {
    var buf: [40]u8 = undefined;
    try std.testing.expectEqualStrings("dkde_bg", variableName(&buf, "bg").?);
    try std.testing.expectEqualStrings("dkde_fg_dim", variableName(&buf, "fg-dim").?);
    try std.testing.expectEqualStrings("dkde_outline_strong", variableName(&buf, "outline-strong").?);
    try std.testing.expect(variableName(&buf, "nonsense") == null);
    try std.testing.expect(variableName(&buf, "accent") == null);
}

test "only harmless colour text is passed on to the stylesheet" {
    try std.testing.expect(safeColor("#1e1e2e"));
    try std.testing.expect(safeColor("rgba(30, 30, 46, 0.9)"));
    try std.testing.expect(safeColor("shade(#3584e4, 0.86)"));
    try std.testing.expect(safeColor("white"));
    try std.testing.expect(!safeColor(""));
    try std.testing.expect(!safeColor("red; } window { background: black"));
    try std.testing.expect(!safeColor("url(http://x/y.png)"));
    try std.testing.expect(!safeColor("rgb(1,2,3"));
    try std.testing.expect(!safeColor("rgb(1,2,3))"));
    try std.testing.expect(!safeColor("#fff /* x */"));
    try std.testing.expect(!safeColor("red\nblue"));
}

fn parseForTest(allocator: std.mem.Allocator, text: []const u8) !Theme {
    var doc = try toml.Document.parse(allocator, text, .{}, null);
    errdefer doc.deinit();
    return .{ .allocator = allocator, .id = try allocator.dupe(u8, "t"), .dir = try allocator.dupe(u8, "/themes/t"), .doc = doc };
}

test "a theme's colours: the scheme's own table first, then the shared one" {
    const a = std.testing.allocator;
    var t = try parseForTest(a,
        \\[theme]
        \\name = "Test"
        \\[colors]
        \\bg = "#111111"
        \\fg = "#eeeeee"
        \\osd = "red; evil"
        \\[colors-dark]
        \\bg = "#000000"
        \\[colors-light]
        \\fg = "#222222"
    );
    defer t.deinit();
    try std.testing.expectEqualStrings("Test", t.name());
    try std.testing.expectEqualStrings("#000000", t.color("bg", true).?);
    try std.testing.expectEqualStrings("#111111", t.color("bg", false).?);
    try std.testing.expectEqualStrings("#eeeeee", t.color("fg", true).?);
    try std.testing.expectEqualStrings("#222222", t.color("fg", false).?);
    try std.testing.expect(t.color("surface", true) == null);
    try std.testing.expect(t.color("osd", true) == null);
}

test "relative paths in a theme are taken from its folder" {
    const a = std.testing.allocator;
    var t = try parseForTest(a, "[theme]\n");
    defer t.deinit();
    const rel = try t.resolve(a, "wallpapers/a.png");
    defer a.free(rel);
    try std.testing.expectEqualStrings("/themes/t/wallpapers/a.png", rel);
    const abs = try t.resolve(a, "/usr/share/backgrounds/b.png");
    defer a.free(abs);
    try std.testing.expectEqualStrings("/usr/share/backgrounds/b.png", abs);
    const empty = try t.resolve(a, "");
    defer a.free(empty);
    try std.testing.expectEqualStrings("", empty);
    const home = try t.resolve(a, "~/Pictures/c.png");
    defer a.free(home);
    try std.testing.expectEqualStrings("~/Pictures/c.png", home);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn put(a: std.mem.Allocator, root: []const u8, sub: []const u8, text: []const u8) !void {
    const dir = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ root, std.fs.path.dirname(sub) orelse "" }, 0);
    defer a.free(dir);
    _ = glib.mkdirWithParents(dir, 0o755);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ root, sub }, 0);
    defer a.free(path);
    _ = glib.fileSetContents(path, text.ptr, @intCast(text.len), null);
}

test "the folder search finds an installed theme and lists it once" {
    const a = std.testing.allocator;
    const made = glib.Dir.makeTmp("dkde-theme-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(made);
    defer testtmp.wipe(made);
    const root = std.mem.span(made);
    // A themes folder with two themes, one of them broken.
    try put(a, root, "one/theme.toml", "[theme]\nname = \"Zed\"\ndescription = \"d\"\n");
    try put(a, root, "bad/theme.toml", "[theme\n");
    try std.testing.expectEqual(@as(c_int, 0), setenv("DKDE_THEME_PATH", made, 1));
    defer _ = unsetenv("DKDE_THEME_PATH");

    const dir = (try find(a, "one")).?;
    defer a.free(dir);
    try std.testing.expect(std.mem.startsWith(u8, dir, root));
    try std.testing.expect((try find(a, "missing")) == null);
    try std.testing.expect((try find(a, "../one")) == null);

    const items = try list(a);
    defer freeList(a, items);
    var found: usize = 0;
    for (items) |i| {
        try std.testing.expect(!std.mem.eql(u8, i.id, "bad"));
        if (std.mem.eql(u8, i.id, "one")) {
            found += 1;
            try std.testing.expectEqualStrings("Zed", i.name);
            try std.testing.expectEqualStrings("d", i.description);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), found);

    var loaded = load(a, "one").?;
    defer loaded.deinit();
    try std.testing.expectEqualStrings("Zed", loaded.name());
    try std.testing.expect(load(a, "bad") == null);
}
