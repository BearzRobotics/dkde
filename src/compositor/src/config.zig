// SPDX-License-Identifier: GPL-2.0-or-later
//! The compositor's settings, from `~/.config/dkde/compositor.toml` (or the
//! file named by DKDE_COMPOSITOR_CONFIG). Every key is optional and a missing
//! file is fine: the defaults are used, and a wrong value is reported and
//! replaced by its default instead of stopping the session.
//!
//!   [windows]
//!   layout = "floating"      # or "tiling": how windows are placed
//!   gap = 6                  # pixels between tiled windows and the screen edge
//!   master_ratio = 0.55      # the master window's share of the width when tiling
//!   tile_layout = "master-stack"   # or columns, rows, bottom-stack, grid, monocle
//!   edge-snap = true         # dragging a window to a screen edge snaps it (halves, quarters, top = maximize)
//!   snap-layout-choices = [1, 5, 6, 7]   # which of the eight layouts the card offers
//!   snap-layouts = true      # the card of layouts shown at the top of the screen while dragging (needs edge-snap)
//!   focus = "click"          # or "follow": focus follows the mouse (dkde-wm; the compositor always focuses on click)
//!
//!   [input]
//!   layout = "us"            # xkb layout, variant, options (else XKB_DEFAULT_*, then labwc's environment file)
//!   options = "ctrl:nocaps"
//!   repeat_rate = 25         # keys per second, and the delay before repeating (ms)
//!   repeat_delay = 600
//!   natural_scrolling = false    # touchpads and mice (libinput), all optional
//!   tap_to_click = true
//!   pointer_speed = 0.0      # -1 to 1
//!   numlock = true           # Num Lock is on when the keyboard is found (off to leave it off)
//!   shake_to_find = true     # shake the mouse and the pointer grows
//!   shake_size = 0           # the most it grows, in times its size (2 to 64); 0 = a third of the screen's height
//!
//!   [keys]                   # shortcuts, added to the built-in set (see keys.zig)
//!   "W-Return" = "exec dkde-term"
//!
//!   [windows] also takes: placement = "cascade" | "center" | "smart" | "pointer" (where new windows go),
//!   remember-geometry = true (a floating window reopens as big and where it was), snap-windows = true (dragged windows meet the edges of other windows), inactive-opacity = 0.85
//!   (dim windows that are not focused; 1 turns it off)
//!
//!   [effects]                # optional extras, all off by default: animations = true, animation-ms = 200,
//!                            # scale = true (Super+W), expo = true (Super+Shift+E),
//!                            # filter = "negative" | "grayscale" | "sepia" | "high-contrast" | "protanopia" |
//!                            # "deuteranopia" | "tritanopia", zoom = true (Super+= and Super+-), GLES renderer only
//!                            # switcher = "strip", "ring" or "coverflow" (Alt+Tab shows window previews)
//!
//!   [[rules]]                # per-window rules: see rules.zig
//!   app_id = "mpv"
//!   floating = true
//!
//!   [workspaces]
//!   count = 4                # virtual desktops, 1 to 9 (Super+1…9 switches, Super+Shift+1…9 moves a window)

const std = @import("std");
const toml = @import("toml");
const layout = @import("layout.zig");
const keys = @import("keys.zig");
const rules = @import("rules.zig");
const place = @import("place.zig");
const filters = @import("filters.zig");
const gesture = @import("gesture.zig");
const corners = @import("corners.zig");
const nightlight = @import("nightlight.zig");
const sparks = @import("sparks.zig");
const anim = @import("anim.zig");

pub const Input = struct {
    /// xkb layout, variant and options (e.g. "us", "intl", "ctrl:nocaps"); null leaves them to XKB_DEFAULT_*.
    layout: ?[]const u8 = null,
    variant: ?[]const u8 = null,
    options: ?[]const u8 = null,
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,
    natural_scrolling: ?bool = null,
    tap_to_click: ?bool = null,
    /// libinput pointer acceleration, -1 (slowest) to 1 (fastest).
    pointer_speed: ?f64 = null,
    /// Shaking the mouse hard makes the pointer grow, so it is easy to find (on unless turned off).
    /// Num Lock starts on, so the keypad types digits.
    numlock: bool = true,
    shake_to_find: bool = true,
    /// The most it grows, in times its own size.
    shake_size: u32 = 0,
};

/// What Alt+Tab shows: nothing (the next window just comes to the front), a strip of window previews, or a ring of them.
pub const Switcher = enum { off, strip, ring, coverflow };

/// The optional desktop effects (`[effects]`): every one is off until it is switched on.
pub const Effects = struct {
    /// Windows fade and grow when they open and shrink away when minimized.
    animations: bool = false,
    animation_ms: u32 = 200,
    /// Scale (Super+W): all windows of the workspace at once. Expo (Super+Shift+E): all workspaces, drag windows between them.
    scale: bool = false,
    expo: bool = false,
    switcher: Switcher = .off,
    /// A colour filter over the whole screen (needs the GLES renderer).
    filter: filters.Filter = .none,
    /// Super+= and Super+- magnify the screen around the pointer (needs the GLES renderer).
    zoom: bool = false,
    /// Windows stretch and swing like jelly when dragged, snapped or maximized (needs the GLES renderer).
    wobbly: bool = false,
    /// Blur what is behind translucent windows (needs the GLES renderer).
    blur: bool = false,
    /// Switching workspaces turns a cube (needs the GLES renderer and at least three workspaces).
    cube: bool = false,
    /// Snow falls over the desktop (needs the GLES renderer).
    snow: bool = false,
    /// Windows further back in the focus order are more see-through (instead of one dimming for all unfocused ones).
    trailfocus: bool = false,
    /// Super+M: a round magnifying lens that follows the pointer (needs the GLES renderer).
    lens: bool = false,
    /// Ripples spread from the pointer as it moves (needs the GLES renderer).
    water: bool = false,
    /// Super+Shift+F: flames follow the pointer (needs the GLES renderer).
    fire: bool = false,
    /// Super+Shift+P: draw on the screen with the pointer (needs the GLES renderer).
    paint: bool = false,
    /// Windows you point at are shown through the windows on top of them.
    opacify: bool = false,
    /// A faint trail behind things that move (needs the GLES renderer).
    motion_blur: bool = false,
    /// Super + right button, drag: a stroke that runs an action (see `[gestures]`).
    gestures: bool = false,
    /// Super+Shift+S shrinks a window to a thumbnail at the edge of the screen.
    shelf: bool = false,
    /// Super+G groups windows into tabs.
    groups: bool = false,
    /// How a window goes when it closes (needs the animations setting and the GLES renderer): fade, burn away,
    /// break like glass, or one of the three each time.
    close_effect: CloseEffect = .fade,
    /// How a window opens and comes back from minimized, and how it is minimized (needs the animations setting;
    /// the styles that bend a window need the GLES renderer and are a plain fade on the other).
    open_style: StyleChoice = .zoom,
    /// Things that fall or drift over the desktop, how many of them (percent of the usual number) and how fast
    /// (percent); needs the GLES renderer. `snow = true` is the same as `weather = "snow"`.
    /// A soft shadow under each window (for windows that draw none of their own), its size in pixels (0 = none) and
    /// darkness (percent); rounded corners (radius in pixels, 0 = square); a glow around the window with the focus.
    /// Night light: the screen turns warmer between `night_start` and `night_end` (minutes after midnight), with
    /// the colour temperature in kelvin (needs the GLES renderer).
    night_light: bool = false,
    night_temperature: u32 = 3500,
    night_start: u32 = 21 * 60,
    night_end: u32 = 7 * 60,
    /// Detail options, in percent of the usual (100) unless said: how stiff wobbly windows are, how much friction they
    /// have, how long a desktop change takes (speed), how far motion blur mixes the last frame, how much a magnifier
    /// step zooms, and how strong the blur behind translucent windows is (1 to 4).
    wobble_stiffness: u32 = 100,
    wobble_friction: u32 = 100,
    switch_speed: u32 = 100,
    motion_blur_amount: u32 = 50,
    zoom_step: u32 = 25,
    blur_strength: u32 = 2,
    /// The window a dialog belongs to is drawn darker while the dialog has the focus: how much, in percent (0 = not).
    dim_parent: u32 = 0,
    shadow_size: u32 = 0,
    shadow_strength: u32 = 45,
    corner_radius: u32 = 0,
    focus_glow: bool = false,
    glow_color: [3]f32 = .{ 0.29, 0.56, 0.85 },
    /// The change between workspaces; `cube = true` is the same as `workspace-switch = "cube"`.
    workspace_switch: WorkspaceSwitch = .none,
    weather: Weather = .none,
    weather_amount: u32 = 100,
    weather_speed: u32 = 100,
    minimize_style: StyleChoice = .zoom,
    /// Lights behind the pointer as it moves, and a burst where it clicks (need the GLES renderer).
    pointer_trail: sparks.Trail = .none,
    click_effect: sparks.Click = .none,
};

/// How a window goes when it closes: the first three and `random` are the original ones; the rest are the styles
/// of `anim.Style` (a window that bends as it goes).
/// "#rrggbb" as red, green and blue from 0 to 1.
pub fn parseHexColor(text: []const u8) ?[3]f32 {
    if (text.len != 7 or text[0] != '#') return null;
    var out: [3]f32 = undefined;
    for (0..3) |i| {
        const v = std.fmt.parseInt(u8, text[1 + i * 2 .. 3 + i * 2], 16) catch return null;
        out[i] = @as(f32, @floatFromInt(v)) / 255.0;
    }
    return out;
}

/// How the desktop changes when another workspace is chosen.
pub const WorkspaceSwitch = enum { none, cube, slide, zoom, cover, fade, flip };

pub const Weather = enum { none, snow, rain, leaves, petals, fireflies, bubbles, matrix };

pub const CloseEffect = enum { fade, burn, shatter, random, slide, tv, genie, dream, spin, flip, fall, accordion };

/// How a window opens, is restored or is minimized: a style, or `random` (one of them each time).
pub const StyleChoice = enum { zoom, fade, slide, tv, genie, dream, spin, flip, fall, accordion, random };

/// The style to use for `choice`; `seed` decides which one `random` takes.
pub fn styleOf(choice: StyleChoice, seed: u32) anim.Style {
    return switch (choice) {
        .random => anim.random_styles[((seed *% 2654435761) >> 7) % anim.random_styles.len],
        inline else => |named| @field(anim.Style, @tagName(named)),
    };
}

/// A filter by its name in compositor.toml ("high-contrast" has a dash).
pub fn parseFilter(name: []const u8) ?filters.Filter {
    for (std.enums.values(filters.Filter)) |f| {
        const tag = @tagName(f);
        if (tag.len != name.len) continue;
        var same = true;
        for (tag, name) |x, y| {
            if ((if (x == '_') '-' else x) != y) same = false;
        }
        if (same) return f;
    }
    return null;
}

/// Where a new window is put.
pub const Placement = enum { cascade, center, smart, pointer };

pub const Config = struct {
    policy: layout.Policy = .floating,
    options: layout.Options = .{},
    /// Focus follows the mouse instead of a click.
    focus_follows_mouse: bool = false,
    /// Dragging a window to a screen edge snaps it (left or right half, a corner quarter, the top edge maximizes).
    edge_snap: bool = true,
    /// While a window is dragged to the top of the screen, a card of more layouts (thirds, mixed) appears, and
    /// dropping on it offers the other windows for the empty zones (snap assist). Off: edges only.
    snap_layouts: bool = true,
    /// Which layouts that card offers (bit i is layout i + 1 of the eight; see `layout.default_choices`).
    snap_layout_choices: u16 = layout.default_choices,
    placement: Placement = .cascade,
    /// Dragged windows meet the edges of other windows (and the screen).
    snap_windows: bool = true,
    /// How tall a rolled-up window is left, in pixels: its title bar.
    rollup_height: u32 = 36,
    /// A floating window opens where and as big as it last was (per program), unless a rule says otherwise.
    remember_geometry: bool = true,
    /// Opacity of windows that are not focused (1 = no dimming).
    inactive_opacity: f32 = 1.0,
    effects: Effects = .{},
    /// The `[[rules]]` (owned: see `free`).
    rules: []const rules.Rule = &.{},
    /// How many virtual desktops (1 to 9).
    workspaces: usize = 4,
    input: Input = .{},
    /// The `[gestures]` entries: a gesture such as "L" or "DR" and its action (owned: see `free`).
    gestures: []const keys.Entry = &.{},
    /// The `[corners]` entries: a corner such as "top-left" and its action, and how long the pointer waits there.
    corners: []const keys.Entry = &.{},
    corner_delay_ms: u32 = 250,
    /// The user's `[keys]` entries, on top of the built-in shortcuts (owned: see `free`).
    keys: []const keys.Entry = &.{},
};

pub fn free(gpa: std.mem.Allocator, config: Config) void {
    if (config.input.layout) |v| gpa.free(v);
    if (config.input.variant) |v| gpa.free(v);
    if (config.input.options) |v| gpa.free(v);
    for (config.keys) |e| {
        gpa.free(e.key);
        gpa.free(e.action);
    }
    gpa.free(config.keys);
    for (config.gestures) |e| {
        gpa.free(e.key);
        gpa.free(e.action);
    }
    gpa.free(config.gestures);
    for (config.corners) |e| {
        gpa.free(e.key);
        gpa.free(e.action);
    }
    gpa.free(config.corners);
    rules.freeAll(gpa, config.rules);
}

/// Reads settings from TOML text. Problems are described in `warnings`.
/// The main switch over remembering windows, [window-memory] enabled in dkde.toml
/// (Settings, Windows). Off, nothing is remembered whatever remember-geometry says.
pub fn windowMemory(gpa: std.mem.Allocator, dkde_toml: []const u8) bool {
    var doc = toml.Document.parse(gpa, dkde_toml, .{}, null) catch return true;
    defer doc.deinit();
    const table = doc.root.getTable("window-memory") orelse return true;
    const value = table.get("enabled") orelse return true;
    return value != .boolean or value.boolean;
}

test "window memory is on unless dkde.toml says false" {
    const gpa = std.testing.allocator;
    try std.testing.expect(windowMemory(gpa, ""));
    try std.testing.expect(windowMemory(gpa, "[window-memory]\nterm = false\n"));
    try std.testing.expect(!windowMemory(gpa, "[window-memory]\nenabled = false\n"));
}

/// dkde.toml [accessibility] reduce-motion.
pub fn reducedMotion(gpa: std.mem.Allocator, dkde_toml: []const u8) bool {
    var doc = toml.Document.parse(gpa, dkde_toml, .{}, null) catch return false;
    defer doc.deinit();
    const table = doc.root.getTable("accessibility") orelse return false;
    const value = table.get("reduce-motion") orelse return false;
    return value == .boolean and value.boolean;
}

/// Reduce motion: nothing moves by itself or swings, whatever [effects] asks. What a key brings up (zoom, the
/// switcher) stays, and so does shake to find, which has its own switch.
pub fn calm(e: *Effects) void {
    e.animations = false;
    e.wobbly = false;
    e.motion_blur = false;
    e.cube = false;
    e.workspace_switch = .none;
    e.water = false;
    e.snow = false;
    e.weather = .none;
    e.pointer_trail = .none;
    e.click_effect = .none;
}

test "reduce motion stills the effects" {
    const gpa = std.testing.allocator;
    try std.testing.expect(!reducedMotion(gpa, ""));
    try std.testing.expect(reducedMotion(gpa, "[accessibility]\nreduce-motion = true\n"));
    var e: Effects = .{ .animations = true, .wobbly = true, .cube = true, .zoom = true };
    calm(&e);
    try std.testing.expect(!e.animations and !e.wobbly and !e.cube and e.zoom);
}

/// The mouse pointer: [appearance] cursor-theme (dkde.toml, or else the chosen DKDE theme) and
/// [accessibility] cursor-size. An empty theme or a size of 0 leaves the system's.
pub const Pointer = struct {
    theme_buf: [128]u8 = undefined,
    theme_len: usize = 0,
    size: u32 = 0,

    pub fn theme(self: *const Pointer) []const u8 {
        return self.theme_buf[0..self.theme_len];
    }

    fn setTheme(self: *Pointer, name: []const u8) void {
        if (!isThemeName(name)) return;
        @memcpy(self.theme_buf[0..name.len], name);
        self.theme_len = name.len;
    }
};

pub fn pointer(gpa: std.mem.Allocator, dkde_toml: []const u8) Pointer {
    var out: Pointer = .{};
    var doc = toml.Document.parse(gpa, dkde_toml, .{}, null) catch return out;
    defer doc.deinit();
    if (doc.root.getTable("accessibility")) |table| if (table.get("cursor-size")) |v| if (v == .integer) {
        out.size = @intCast(std.math.clamp(v.integer, 0, 96));
    };
    const appearance = doc.root.getTable("appearance") orelse return out;
    // The person's own value wins, "" included: that is "the system's".
    if (appearance.get("cursor-theme")) |v| {
        if (v == .string) out.setTheme(v.string);
    } else if (appearance.get("theme")) |id| if (id == .string and isThemeName(id.string)) themePointer(gpa, id.string, &out);
    return out;
}

/// The pointer theme of the DKDE theme `id`, from the first folder that holds it (the order of common/theme.zig).
fn themePointer(gpa: std.mem.Allocator, id: []const u8, out: *Pointer) void {
    const roots = [_]struct { env: [*:0]const u8, sub: []const u8 }{
        .{ .env = "DKDE_THEME_PATH", .sub = "" },
        .{ .env = "XDG_DATA_HOME", .sub = "/dkde/themes" },
        .{ .env = "HOME", .sub = "/.local/share/dkde/themes" },
        .{ .env = "DKDE_DATA_DIR", .sub = "/themes" },
        .{ .env = "XDG_DATA_DIRS", .sub = "/dkde/themes" },
    };
    var buf: [4096]u8 = undefined;
    for (roots) |root| {
        const value = std.c.getenv(root.env) orelse continue;
        var dirs = std.mem.tokenizeScalar(u8, std.mem.span(value), ':');
        while (dirs.next()) |dir| {
            const path = std.fmt.bufPrintSentinel(&buf, "{s}{s}/{s}/theme.toml", .{ dir, root.sub, id }, 0) catch continue;
            if (readTheme(gpa, path, out)) return;
        }
    }
    // Where packages put themes, when XDG_DATA_DIRS is not set.
    for ([_][]const u8{ "/usr/local/share", "/usr/share" }) |dir| {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/dkde/themes/{s}/theme.toml", .{ dir, id }, 0) catch continue;
        if (readTheme(gpa, path, out)) return;
    }
}

/// False when there is no such file.
fn readTheme(gpa: std.mem.Allocator, path: [:0]const u8, out: *Pointer) bool {
    const file = std.c.fopen(path.ptr, "r") orelse return false;
    defer _ = std.c.fclose(file);
    var text: [16 * 1024]u8 = undefined;
    const n = std.c.fread(&text, 1, text.len, file);
    var doc = toml.Document.parse(gpa, text[0..n], .{}, null) catch return true;
    defer doc.deinit();
    const appearance = doc.root.getTable("appearance") orelse return true;
    if (appearance.get("cursor-theme")) |v| if (v == .string) out.setTheme(v.string);
    return true;
}

/// A folder name, fit to go into a path, an environment variable and an X resource line.
pub fn isThemeName(name: []const u8) bool {
    if (name.len == 0 or name.len >= 128 or name[0] == '.') return false;
    for (name) |ch| if (ch == '/' or ch < 0x20) return false;
    return true;
}

test "the pointer's theme and size are read, and a name that is a path is not" {
    const gpa = std.testing.allocator;
    const p = pointer(gpa, "[appearance]\ncursor-theme = \"DMZ-White\"\n[accessibility]\ncursor-size = 48\n");
    try std.testing.expectEqualStrings("DMZ-White", p.theme());
    try std.testing.expectEqual(@as(u32, 48), p.size);
    try std.testing.expectEqual(@as(usize, 0), pointer(gpa, "[appearance]\ncursor-theme = \"../x\"\n").theme_len);
}

/// Whether `text` is TOML at all. A program already running with good settings keeps them when it is not
/// (`parse` answers with the defaults then, which is right only at start).
pub fn isToml(gpa: std.mem.Allocator, text: []const u8) bool {
    var doc = toml.Document.parse(gpa, text, .{}, null) catch return false;
    doc.deinit();
    return true;
}

test "a broken file is told apart from an empty one" {
    try std.testing.expect(isToml(std.testing.allocator, ""));
    try std.testing.expect(isToml(std.testing.allocator, "[windows]\nsnap-windows = false\n"));
    try std.testing.expect(!isToml(std.testing.allocator, "[windows\n"));
}

/// Adds a copy of `key` and `action` to `list`; nothing is left over when memory runs out.
fn addEntry(gpa: std.mem.Allocator, list: *std.ArrayList(keys.Entry), key: []const u8, action: []const u8) !void {
    try list.ensureUnusedCapacity(gpa, 1);
    const k = try gpa.dupe(u8, key);
    errdefer gpa.free(k);
    const a = try gpa.dupe(u8, action);
    list.appendAssumeCapacity(.{ .key = k, .action = a });
}

pub fn parse(gpa: std.mem.Allocator, text: []const u8, warnings: *std.ArrayList([]const u8)) !Config {
    var config: Config = .{};
    // Out of memory part way: what was read so far is let go (the caller gets nothing and so frees nothing).
    errdefer free(gpa, config);
    var doc = toml.Document.parse(gpa, text, .{}, null) catch {
        try rules.warn(gpa, warnings, try gpa.dupe(u8, "compositor.toml is not valid TOML; using the defaults"));
        return config;
    };
    defer doc.deinit();

    if (doc.root.getTable("input")) |t| {
        const inp = &config.input;
        if (t.getString("layout")) |v| inp.layout = try gpa.dupe(u8, v);
        if (t.getString("variant")) |v| inp.variant = try gpa.dupe(u8, v);
        if (t.getString("options")) |v| inp.options = try gpa.dupe(u8, v);
        if (t.getInt("repeat_rate")) |v| {
            if (v < 1 or v > 200) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[input] repeat_rate = {d}: expected 1 to 200; using 25", .{v}));
            } else inp.repeat_rate = @intCast(v);
        }
        if (t.getInt("repeat_delay")) |v| {
            if (v < 100 or v > 3000) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[input] repeat_delay = {d}: expected 100 to 3000; using 600", .{v}));
            } else inp.repeat_delay = @intCast(v);
        }
        if (t.get("natural_scrolling")) |v| switch (v) {
            .boolean => |b| inp.natural_scrolling = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[input] natural_scrolling: expected true or false; ignored")),
        };
        if (t.get("tap_to_click")) |v| switch (v) {
            .boolean => |b| inp.tap_to_click = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[input] tap_to_click: expected true or false; ignored")),
        };
        if (t.get("numlock")) |v| switch (v) {
            .boolean => |b| inp.numlock = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[input] numlock: expected true or false; using true")),
        };
        if (t.get("shake_to_find")) |v| switch (v) {
            .boolean => |b| inp.shake_to_find = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[input] shake_to_find: expected true or false; using true")),
        };
        if (t.getInt("shake_size")) |v| {
            if (v != 0 and (v < 2 or v > 64)) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[input] shake_size = {d}: expected 0 or 2 to 64; using 0", .{v}));
            } else inp.shake_size = @intCast(v);
        }
        if (t.getFloat("pointer_speed")) |v| {
            if (!(v >= -1 and v <= 1)) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[input] pointer_speed = {d}: expected -1 to 1; ignored", .{v}));
            } else inp.pointer_speed = v;
        }
        // A value of the wrong kind (a number where text goes, text where a number goes) was passed over without a word.
        const kinds = [_]struct { key: []const u8, want: enum { string, integer, number }, say: []const u8 }{
            .{ .key = "layout", .want = .string, .say = "text" },
            .{ .key = "variant", .want = .string, .say = "text" },
            .{ .key = "options", .want = .string, .say = "text" },
            .{ .key = "repeat_rate", .want = .integer, .say = "a whole number" },
            .{ .key = "repeat_delay", .want = .integer, .say = "a whole number" },
            .{ .key = "shake_size", .want = .integer, .say = "a whole number" },
            .{ .key = "pointer_speed", .want = .number, .say = "a number" },
        };
        for (kinds) |k| {
            const v = t.get(k.key) orelse continue;
            const ok = switch (k.want) {
                .string => v == .string,
                .integer => v == .integer,
                .number => v == .integer or v == .float,
            };
            if (!ok) try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[input] {s}: expected {s}; ignored", .{ k.key, k.say }));
        }
    }
    if (doc.root.getTable("keys")) |table| {
        var list: std.ArrayList(keys.Entry) = .empty;
        errdefer {
            for (list.items) |e| {
                gpa.free(e.key);
                gpa.free(e.action);
            }
            list.deinit(gpa);
        }
        var it = table.entries.iterator();
        while (it.next()) |entry| {
            const action = switch (entry.value_ptr.*) {
                .string => |a| a,
                else => {
                    try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[keys] \"{s}\": expected a string; ignored", .{entry.key_ptr.*}));
                    continue;
                },
            };
            if (keys.parseKey(entry.key_ptr.*) == null) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[keys] \"{s}\" is not a key; ignored", .{entry.key_ptr.*}));
                continue;
            }
            if (keys.parseAction(action) == null) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[keys] \"{s}\" = \"{s}\": not an action; ignored", .{ entry.key_ptr.*, action }));
                continue;
            }
            try addEntry(gpa, &list, entry.key_ptr.*, action);
        }
        config.keys = try list.toOwnedSlice(gpa);
    }
    if (doc.root.getTable("gestures")) |table| {
        var list: std.ArrayList(keys.Entry) = .empty;
        errdefer {
            for (list.items) |e| {
                gpa.free(e.key);
                gpa.free(e.action);
            }
            list.deinit(gpa);
        }
        var it = table.entries.iterator();
        while (it.next()) |entry| {
            const action = switch (entry.value_ptr.*) {
                .string => |a| a,
                else => {
                    try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[gestures] \"{s}\": expected a string; ignored", .{entry.key_ptr.*}));
                    continue;
                },
            };
            if (!gesture.valid(entry.key_ptr.*)) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[gestures] \"{s}\" is not a gesture (one to six of L R U D); ignored", .{entry.key_ptr.*}));
                continue;
            }
            if (keys.parseAction(action) == null) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[gestures] \"{s}\" = \"{s}\": not an action; ignored", .{ entry.key_ptr.*, action }));
                continue;
            }
            try addEntry(gpa, &list, entry.key_ptr.*, action);
        }
        config.gestures = try list.toOwnedSlice(gpa);
    }
    if (doc.root.getTable("corners")) |table| {
        var list: std.ArrayList(keys.Entry) = .empty;
        errdefer {
            for (list.items) |e| {
                gpa.free(e.key);
                gpa.free(e.action);
            }
            list.deinit(gpa);
        }
        var it = table.entries.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.key_ptr.*, "delay-ms")) {
                switch (entry.value_ptr.*) {
                    .integer => |i| {
                        if (i < 0 or i > 5000) {
                            try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[corners] delay-ms = {d}: expected 0 to 5000; using {d}", .{ i, config.corner_delay_ms }));
                        } else config.corner_delay_ms = @intCast(i);
                    },
                    else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[corners] delay-ms: expected an integer; using the default")),
                }
                continue;
            }
            const action = switch (entry.value_ptr.*) {
                .string => |a| a,
                else => {
                    try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[corners] \"{s}\": expected a string; ignored", .{entry.key_ptr.*}));
                    continue;
                },
            };
            if (corners.Corner.fromKey(entry.key_ptr.*) == null) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[corners] \"{s}\" is not a corner (top-left, top-right, bottom-left, bottom-right); ignored", .{entry.key_ptr.*}));
                continue;
            }
            if (keys.parseAction(action) == null) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[corners] \"{s}\" = \"{s}\": not an action; ignored", .{ entry.key_ptr.*, action }));
                continue;
            }
            try addEntry(gpa, &list, entry.key_ptr.*, action);
        }
        config.corners = try list.toOwnedSlice(gpa);
    }
    if (doc.root.getTable("workspaces")) |w| {
        if (w.get("count")) |v| switch (v) {
            .integer => |i| {
                if (i < 1 or i > 9) {
                    try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[workspaces] count = {d}: expected 1 to 9; using {d}", .{ i, config.workspaces }));
                } else config.workspaces = @intCast(i);
            },
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[workspaces] count: expected an integer; using the default")),
        };
    }
    config.rules = try rules.parse(gpa, doc.root, warnings);
    if (doc.root.getTable("effects")) |t| {
        if (t.get("animations")) |v| switch (v) {
            .boolean => |b| config.effects.animations = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] animations: expected true or false; using false")),
        };
        if (t.get("scale")) |v| switch (v) {
            .boolean => |b| config.effects.scale = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] scale: expected true or false; using false")),
        };
        if (t.get("switcher")) |v| switch (v) {
            .string => |sw| {
                if (std.meta.stringToEnum(Switcher, sw)) |e| {
                    config.effects.switcher = e;
                } else try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] switcher = \"{s}\": expected off, strip, ring or coverflow; using off", .{sw}));
            },
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] switcher: expected a string; using off")),
        };
        if (t.get("filter")) |v| switch (v) {
            .string => |f| {
                if (parseFilter(f)) |e| {
                    config.effects.filter = e;
                } else try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] filter = \"{s}\": not a filter; using none", .{f}));
            },
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] filter: expected a string; using none")),
        };
        if (t.get("wobbly")) |v| switch (v) {
            .boolean => |b| config.effects.wobbly = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] wobbly: expected true or false; using false")),
        };
        inline for (.{ .{ "trailfocus", "trailfocus" }, .{ "lens", "lens" }, .{ "water", "water" }, .{ "fire", "fire" }, .{ "paint", "paint" }, .{ "opacify", "opacify" }, .{ "motion-blur", "motion_blur" }, .{ "gestures", "gestures" }, .{ "shelf", "shelf" }, .{ "groups", "groups" } }) |pair| {
            if (t.get(pair[0])) |v| switch (v) {
                .boolean => |b| @field(config.effects, pair[1]) = b,
                else => try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] {s}: expected true or false; using false", .{pair[0]})),
            };
        }
        inline for (.{ .{ "workspace-switch", "workspace_switch", WorkspaceSwitch }, .{ "weather", "weather", Weather }, .{ "close-effect", "close_effect", CloseEffect }, .{ "open-style", "open_style", StyleChoice }, .{ "minimize-style", "minimize_style", StyleChoice }, .{ "pointer-trail", "pointer_trail", sparks.Trail }, .{ "click-effect", "click_effect", sparks.Click } }) |trio| {
            if (t.get(trio[0])) |v| switch (v) {
                .string => |name| {
                    if (std.meta.stringToEnum(trio[2], name)) |e| {
                        @field(config.effects, trio[1]) = e;
                    } else try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] {s} = \"{s}\": not one of {s}; using the default", .{ trio[0], name, @typeName(trio[2]) }));
                },
                else => try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] {s}: expected a string; using the default", .{trio[0]})),
            };
        }
        if (t.get("snow")) |v| switch (v) {
            .boolean => |b| config.effects.snow = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] snow: expected true or false; using false")),
        };
        if (t.get("cube")) |v| switch (v) {
            .boolean => |b| config.effects.cube = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] cube: expected true or false; using false")),
        };
        if (t.get("blur")) |v| switch (v) {
            .boolean => |b| config.effects.blur = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] blur: expected true or false; using false")),
        };
        if (t.get("zoom")) |v| switch (v) {
            .boolean => |b| config.effects.zoom = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] zoom: expected true or false; using false")),
        };
        if (t.get("expo")) |v| switch (v) {
            .boolean => |b| config.effects.expo = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] expo: expected true or false; using false")),
        };
        inline for (.{ .{ "wobble-stiffness", "wobble_stiffness", 25, 300 }, .{ "wobble-friction", "wobble_friction", 25, 300 }, .{ "switch-speed", "switch_speed", 25, 300 }, .{ "motion-blur-amount", "motion_blur_amount", 10, 90 }, .{ "zoom-step", "zoom_step", 10, 100 }, .{ "blur-strength", "blur_strength", 1, 4 }, .{ "dim-parent", "dim_parent", 0, 80 }, .{ "shadow-size", "shadow_size", 0, 60 }, .{ "shadow-strength", "shadow_strength", 5, 100 }, .{ "corner-radius", "corner_radius", 0, 30 } }) |spec| {
            if (t.get(spec[0])) |v| switch (v) {
                .integer => |i| {
                    if (i < spec[2] or i > spec[3]) {
                        try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] {s} = {d}: expected {d} to {d}; using {d}", .{ spec[0], i, spec[2], spec[3], @field(config.effects, spec[1]) }));
                    } else @field(config.effects, spec[1]) = @intCast(i);
                },
                else => try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] {s}: expected an integer; using the default", .{spec[0]})),
            };
        }
        if (t.get("night-light")) |v| switch (v) {
            .boolean => |b| config.effects.night_light = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] night-light: expected true or false; using false")),
        };
        if (t.get("night-light-temperature")) |v| switch (v) {
            .integer => |i| {
                if (i < 1000 or i > 6500) {
                    try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] night-light-temperature = {d}: expected 1000 to 6500; using {d}", .{ i, config.effects.night_temperature }));
                } else config.effects.night_temperature = @intCast(i);
            },
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] night-light-temperature: expected an integer; using the default")),
        };
        inline for (.{ .{ "night-light-start", "night_start" }, .{ "night-light-end", "night_end" } }) |spec| {
            if (t.get(spec[0])) |v| switch (v) {
                .string => |when| if (nightlight.parseTime(when)) |minutes| {
                    @field(config.effects, spec[1]) = minutes;
                } else try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] {s} = \"{s}\": expected a time like \"21:00\"; using the default", .{ spec[0], when })),
                else => try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] {s}: expected a time like \"21:00\"; using the default", .{spec[0]})),
            };
        }
        if (t.get("focus-glow")) |v| switch (v) {
            .boolean => |b| config.effects.focus_glow = b,
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] focus-glow: expected true or false; using false")),
        };
        if (t.get("focus-glow-color")) |v| switch (v) {
            .string => |hex| if (parseHexColor(hex)) |rgb| {
                config.effects.glow_color = rgb;
            } else try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] focus-glow-color = \"{s}\": expected a colour like #4a90d9; using the default", .{hex})),
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] focus-glow-color: expected a string like \"#4a90d9\"; using the default")),
        };
        inline for (.{ .{ "weather-amount", "weather_amount", 1, 100 }, .{ "weather-speed", "weather_speed", 25, 300 } }) |spec| {
            if (t.get(spec[0])) |v| switch (v) {
                .integer => |i| {
                    if (i < spec[2] or i > spec[3]) {
                        try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] {s} = {d}: expected {d} to {d}; using {d}", .{ spec[0], i, spec[2], spec[3], @field(config.effects, spec[1]) }));
                    } else @field(config.effects, spec[1]) = @intCast(i);
                },
                else => try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] {s}: expected an integer; using the default", .{spec[0]})),
            };
        }
        if (t.get("animation-ms")) |v| switch (v) {
            .integer => |i| {
                if (i < 50 or i > 2000) {
                    try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[effects] animation-ms = {d}: expected 50 to 2000; using {d}", .{ i, config.effects.animation_ms }));
                } else config.effects.animation_ms = @intCast(i);
            },
            else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[effects] animation-ms: expected an integer; using the default")),
        };
    }
    const windows = doc.root.getTable("windows") orelse return config;
    if (windows.get("placement")) |v| switch (v) {
        .string => |s| {
            if (std.meta.stringToEnum(Placement, s)) |pl| {
                config.placement = pl;
            } else try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[windows] placement = \"{s}\": expected cascade, center, smart or pointer; using cascade", .{s}));
        },
        else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] placement: expected a string; using cascade")),
    };
    if (windows.get("rollup-height")) |v| switch (v) {
        .integer => |i| {
            if (i < 16 or i > 120) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[windows] rollup-height = {d}: expected 16 to 120; using {d}", .{ i, config.rollup_height }));
            } else config.rollup_height = @intCast(i);
        },
        else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] rollup-height: expected an integer; using the default")),
    };
    if (windows.get("remember-geometry")) |v| switch (v) {
        .boolean => |b| config.remember_geometry = b,
        else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] remember-geometry: expected true or false; using true")),
    };
    if (windows.get("snap-windows")) |v| switch (v) {
        .boolean => |b| config.snap_windows = b,
        else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] snap-windows: expected true or false; using true")),
    };
    if (windows.get("inactive-opacity")) |v| {
        const f: ?f64 = switch (v) {
            .float => |x| x,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
        if (f != null and f.? >= 0.1 and f.? <= 1.0) {
            config.inactive_opacity = @floatCast(f.?);
        } else try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] inactive-opacity: expected 0.1 to 1; using 1"));
    }
    if (windows.get("layout")) |v| switch (v) {
        .string => |s| {
            if (std.mem.eql(u8, s, "floating")) {
                config.policy = .floating;
            } else if (std.mem.eql(u8, s, "tiling")) {
                config.policy = .tiling;
            } else try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[windows] layout = \"{s}\": expected \"floating\" or \"tiling\"; using floating", .{s}));
        },
        else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] layout: expected a string; using floating")),
    };
    if (windows.get("focus")) |v| switch (v) {
        .string => |s| {
            if (std.mem.eql(u8, s, "follow")) {
                config.focus_follows_mouse = true;
            } else if (!std.mem.eql(u8, s, "click")) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[windows] focus = \"{s}\": expected \"click\" or \"follow\"; using click", .{s}));
            }
        },
        else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] focus: expected a string; using click")),
    };
    if (windows.get("edge-snap")) |v| switch (v) {
        .boolean => |b| config.edge_snap = b,
        else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] edge-snap: expected true or false; using true")),
    };
    if (windows.get("snap-layouts")) |v| switch (v) {
        .boolean => |b| config.snap_layouts = b,
        else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] snap-layouts: expected true or false; using true")),
    };
    if (windows.get("snap-layout-choices")) |v| switch (v) {
        .array => |arr| {
            var numbers: [32]i64 = undefined;
            var count: usize = 0;
            var bad = false;
            for (arr.items.items) |item| switch (item) {
                .integer => |n| {
                    if (count < numbers.len) {
                        numbers[count] = n;
                        count += 1;
                    }
                    if (n < 1 or n > layout.snap_layouts.len) bad = true;
                },
                else => bad = true,
            };
            config.snap_layout_choices = layout.choicesFrom(numbers[0..count]);
            if (bad) try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[windows] snap-layout-choices: expected numbers from 1 to {d}; the others are skipped", .{layout.snap_layouts.len}));
        },
        else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] snap-layout-choices: expected a list of numbers such as [1, 5, 6, 7]; using the default")),
    };
    if (windows.get("gap")) |v| switch (v) {
        .integer => |i| {
            if (i < 0 or i > 200) {
                try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[windows] gap = {d}: expected 0 to 200; using {d}", .{ i, config.options.gap }));
            } else config.options.gap = @intCast(i);
        },
        else => try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] gap: expected an integer; using the default")),
    };
    if (windows.getString("tile_layout")) |name| {
        if (layout.Kind.parse(name)) |k| config.options.kind = k else try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[windows] tile_layout = \"{s}\": expected master-stack, columns, rows, bottom-stack, grid or monocle; using master-stack", .{name}));
    } else if (windows.get("tile_layout") != null) {
        try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] tile_layout: expected text; using master-stack"));
    }
    if (windows.getFloat("master_ratio")) |r| {
        if (!(r >= 0.1 and r <= 0.9)) {
            try rules.warn(gpa, warnings, try std.fmt.allocPrint(gpa, "[windows] master_ratio = {d}: expected 0.1 to 0.9; using {d}", .{ r, config.options.master_ratio }));
        } else config.options.master_ratio = @floatCast(r);
    } else if (windows.get("master_ratio") != null) {
        try rules.warn(gpa, warnings, try gpa.dupe(u8, "[windows] master_ratio: expected a number; using the default"));
    }
    return config;
}

test "a nan ratio or speed is refused, not stored" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const c = try parse(std.testing.allocator, "[windows]\nmaster_ratio = nan\n[input]\npointer_speed = nan\n", &warnings);
    defer free(std.testing.allocator, c);
    try std.testing.expectEqual(@as(usize, 2), warnings.items.len);
    try std.testing.expectEqual(@as(f32, 0.55), c.options.master_ratio);
    try std.testing.expect(c.input.pointer_speed == null);
}

fn parseWholeThing(gpa: std.mem.Allocator) !void {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| gpa.free(w);
        warnings.deinit(gpa);
    }
    const text = "[input]\nlayout = \"de\"\nrepeat_rate = 30\n[keys]\n\"W-Return\" = \"exec x\"\n\"W-q\" = \"close\"\n" ++
        "[gestures]\n\"L\" = \"close\"\n[corners]\ntop-left = \"scale\"\n[[rules]]\napp_id = \"mpv\"\nfloating = true\n" ++
        "[windows]\ngap = 9\nfocus = \"sloppy\"\n[effects]\nsnow = 3\n[[rules]]\nfloating = true\n";
    const config = try parse(gpa, text, &warnings);
    free(gpa, config);
}

// The text gives warnings too: each one is freed when the list cannot grow to hold it (R6-CMP-004).
test "running out of memory in the middle of reading the settings leaks nothing" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseWholeThing, .{});
}

test "tile_layout is read, and a wrong name is reported" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const config = try parse(std.testing.allocator, "[windows]\ntile_layout = \"bottom-stack\"\n", &warnings);
    try std.testing.expectEqual(layout.Kind.bottom_stack, config.options.kind);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const bad = try parse(std.testing.allocator, "[windows]\ntile_layout = \"spiral\"\n", &warnings);
    try std.testing.expectEqual(layout.Kind.master_stack, bad.options.kind);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
}

test "focus follows the mouse when asked, and bad values are reported" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[windows]\nfocus = \"follow\"\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expect(on.focus_follows_mouse);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const bad = try parse(std.testing.allocator, "[windows]\nfocus = \"sloppy\"\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expect(!bad.focus_follows_mouse);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
}

test "the snap layouts the card offers" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    // Not given: layouts 1, 5, 6 and 7.
    const none = try parse(std.testing.allocator, "[windows]\n", &warnings);
    defer free(std.testing.allocator, none);
    try std.testing.expectEqual(layout.default_choices, none.snap_layout_choices);
    const some = try parse(std.testing.allocator, "[windows]\nsnap-layout-choices = [2, 4]\n", &warnings);
    defer free(std.testing.allocator, some);
    try std.testing.expectEqual(@as(u16, 0b0000_1010), some.snap_layout_choices);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    // An empty list: no layouts, so no card.
    const empty = try parse(std.testing.allocator, "[windows]\nsnap-layout-choices = []\n", &warnings);
    defer free(std.testing.allocator, empty);
    try std.testing.expectEqual(@as(u16, 0), empty.snap_layout_choices);
    // Numbers out of range are skipped and reported once.
    const odd = try parse(std.testing.allocator, "[windows]\nsnap-layout-choices = [1, 9]\n", &warnings);
    defer free(std.testing.allocator, odd);
    try std.testing.expectEqual(@as(u16, 1), odd.snap_layout_choices);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
}

test "placement, window snapping, dimming and rules" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const config = try parse(std.testing.allocator, "[windows]\nplacement = \"smart\"\nsnap-windows = false\ninactive-opacity = 0.8\n[[rules]]\napp_id = \"mpv\"\nfloating = true\n", &warnings);
    defer free(std.testing.allocator, config);
    try std.testing.expectEqual(Placement.smart, config.placement);
    try std.testing.expect(!config.snap_windows);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), config.inactive_opacity, 0.001);
    try std.testing.expectEqual(@as(usize, 1), config.rules.len);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const bad = try parse(std.testing.allocator, "[windows]\nplacement = \"random\"\ninactive-opacity = 4\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(Placement.cascade, bad.placement);
    try std.testing.expectEqual(@as(usize, 2), warnings.items.len);
}

test "effects are off until asked for" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const off = try parse(std.testing.allocator, "", &warnings);
    try std.testing.expect(!off.effects.animations);
    const on = try parse(std.testing.allocator, "[effects]\nanimations = true\nanimation-ms = 300\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expect(on.effects.animations);
    try std.testing.expectEqual(@as(u32, 300), on.effects.animation_ms);
    const sw = try parse(std.testing.allocator, "[effects]\nswitcher = \"ring\"\n", &warnings);
    defer free(std.testing.allocator, sw);
    try std.testing.expectEqual(Switcher.ring, sw.effects.switcher);
    const fl = try parse(std.testing.allocator, "[effects]\nfilter = \"high-contrast\"\nzoom = true\n", &warnings);
    defer free(std.testing.allocator, fl);
    try std.testing.expectEqual(filters.Filter.high_contrast, fl.effects.filter);
    try std.testing.expect(fl.effects.zoom);
    const wb = try parse(std.testing.allocator, "[effects]\nwobbly = true\n", &warnings);
    defer free(std.testing.allocator, wb);
    try std.testing.expect(wb.effects.wobbly);
    const bl = try parse(std.testing.allocator, "[effects]\nblur = true\n", &warnings);
    defer free(std.testing.allocator, bl);
    try std.testing.expect(bl.effects.blur);
    const cb = try parse(std.testing.allocator, "[effects]\ncube = true\n", &warnings);
    defer free(std.testing.allocator, cb);
    try std.testing.expect(cb.effects.cube);
    const sn = try parse(std.testing.allocator, "[effects]\nsnow = true\n", &warnings);
    defer free(std.testing.allocator, sn);
    try std.testing.expect(sn.effects.snow);
    const more = try parse(std.testing.allocator, "[effects]\ntrailfocus = true\nlens = true\nwater = true\nfire = true\npaint = true\n", &warnings);
    defer free(std.testing.allocator, more);
    var gw: std.ArrayList([]const u8) = .empty;
    defer {
        for (gw.items) |w| std.testing.allocator.free(w);
        gw.deinit(std.testing.allocator);
    }
    const gs = try parse(std.testing.allocator, "[effects]\ngestures = true\nshelf = true\ngroups = true\n[gestures]\n\"L\" = \"workspace-prev\"\n\"LX\" = \"close\"\n\"U\" = \"dance\"\n", &gw);
    defer free(std.testing.allocator, gs);
    try std.testing.expect(gs.effects.gestures and gs.effects.shelf and gs.effects.groups);
    try std.testing.expectEqual(@as(usize, 1), gs.gestures.len);
    try std.testing.expectEqual(@as(usize, 2), gw.items.len);
    const ob = try parse(std.testing.allocator, "[effects]\nopacify = true\nmotion-blur = true\n", &warnings);
    defer free(std.testing.allocator, ob);
    try std.testing.expect(ob.effects.opacify and ob.effects.motion_blur);
    try std.testing.expect(more.effects.trailfocus and more.effects.lens and more.effects.water and more.effects.fire and more.effects.paint);
    const bad = try parse(std.testing.allocator, "[effects]\nanimation-ms = 5\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(@as(u32, 200), bad.effects.animation_ms);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
}

test "an empty document gives the defaults" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const config = try parse(std.testing.allocator, "", &warnings);
    try std.testing.expectEqual(layout.Policy.floating, config.policy);
    try std.testing.expectEqual(@as(i32, 6), config.options.gap);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
}

test "tiling with a gap and a ratio" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const config = try parse(std.testing.allocator, "[windows]\nlayout = \"tiling\"\ngap = 12\nmaster_ratio = 0.6\n", &warnings);
    try std.testing.expectEqual(layout.Policy.tiling, config.policy);
    try std.testing.expectEqual(@as(i32, 12), config.options.gap);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), config.options.master_ratio, 0.001);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
}

test "workspace count" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const config = try parse(std.testing.allocator, "[workspaces]\ncount = 6\n", &warnings);
    try std.testing.expectEqual(@as(usize, 6), config.workspaces);
    const bad = try parse(std.testing.allocator, "[workspaces]\ncount = 12\n", &warnings);
    try std.testing.expectEqual(@as(usize, 4), bad.workspaces);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
}

test "wrong values are reported and replaced by defaults" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const config = try parse(std.testing.allocator, "[windows]\nlayout = \"dwindle\"\ngap = -3\nmaster_ratio = 5\n", &warnings);
    try std.testing.expectEqual(layout.Policy.floating, config.policy);
    try std.testing.expectEqual(@as(i32, 6), config.options.gap);
    try std.testing.expectEqual(@as(usize, 3), warnings.items.len);
}

test "text that is not TOML is reported, not fatal" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const config = try parse(std.testing.allocator, "[windows\nlayout =", &warnings);
    try std.testing.expectEqual(layout.Policy.floating, config.policy);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
}

test "shortcuts from the settings file" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const config = try parse(std.testing.allocator, "[keys]\n\"W-Return\" = \"exec dkde-term\"\n\"A-F4\" = \"none\"\n\"W-q\" = \"dance\"\n\"\" = \"close\"\n", &warnings);
    defer free(std.testing.allocator, config);
    try std.testing.expectEqual(@as(usize, 2), config.keys.len);
    try std.testing.expectEqualStrings("W-Return", config.keys[0].key);
    try std.testing.expectEqual(@as(usize, 2), warnings.items.len);
}

test "input settings" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const config = try parse(std.testing.allocator, "[input]\nlayout = \"de\"\noptions = \"ctrl:nocaps\"\nrepeat_rate = 40\ntap_to_click = true\npointer_speed = 5\n", &warnings);
    defer free(std.testing.allocator, config);
    try std.testing.expectEqualStrings("de", config.input.layout.?);
    try std.testing.expect(config.input.variant == null);
    try std.testing.expectEqual(@as(i32, 40), config.input.repeat_rate);
    try std.testing.expectEqual(@as(?bool, true), config.input.tap_to_click);
    try std.testing.expect(config.input.pointer_speed == null);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
}

test "closing, pointer trail and click effects" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[effects]\nclose-effect = \"burn\"\npointer-trail = \"rainbow\"\nclick-effect = \"stars\"\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expectEqual(CloseEffect.burn, on.effects.close_effect);
    try std.testing.expectEqual(sparks.Trail.rainbow, on.effects.pointer_trail);
    try std.testing.expectEqual(sparks.Click.stars, on.effects.click_effect);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const bad = try parse(std.testing.allocator, "[effects]\nclose-effect = \"explode\"\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(CloseEffect.fade, bad.effects.close_effect);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
    const shaken = try parse(std.testing.allocator, "[input]\nshake_to_find = false\nshake_size = 8\n", &warnings);
    defer free(std.testing.allocator, shaken);
    try std.testing.expect(!shaken.input.shake_to_find);
    try std.testing.expect(shaken.input.numlock);
    try std.testing.expectEqual(@as(u32, 8), shaken.input.shake_size);
}

test "open and minimize styles" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[effects]\nopen-style = \"genie\"\nminimize-style = \"random\"\nclose-effect = \"tv\"\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expectEqual(StyleChoice.genie, on.effects.open_style);
    try std.testing.expectEqual(StyleChoice.random, on.effects.minimize_style);
    try std.testing.expectEqual(CloseEffect.tv, on.effects.close_effect);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const bad = try parse(std.testing.allocator, "[effects]\nopen-style = \"sideways\"\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(StyleChoice.zoom, bad.effects.open_style);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
    try std.testing.expectEqual(anim.Style.tv, styleOf(.tv, 5));
    // `random` takes some style of the list, and not always the same one.
    var seen = std.mem.zeroes([anim.random_styles.len]bool);
    for (0..200) |i| {
        const st = styleOf(.random, @intCast(i * 7919));
        for (anim.random_styles, 0..) |known, k| if (known == st) {
            seen[k] = true;
        };
    }
    var count: usize = 0;
    for (seen) |b| count += @intFromBool(b);
    try std.testing.expect(count > 4);
}

test "weather, its amount and its speed" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[effects]\nweather = \"rain\"\nweather-amount = 40\nweather-speed = 150\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expectEqual(Weather.rain, on.effects.weather);
    try std.testing.expectEqual(@as(u32, 40), on.effects.weather_amount);
    try std.testing.expectEqual(@as(u32, 150), on.effects.weather_speed);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const bad = try parse(std.testing.allocator, "[effects]\nweather = \"hail\"\nweather-amount = 0\nweather-speed = \"fast\"\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(Weather.none, bad.effects.weather);
    try std.testing.expectEqual(@as(u32, 100), bad.effects.weather_amount);
    try std.testing.expectEqual(@as(u32, 100), bad.effects.weather_speed);
    try std.testing.expectEqual(@as(usize, 3), warnings.items.len);
}

test "shadow, corners and glow" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[effects]\nshadow-size = 30\nshadow-strength = 60\ncorner-radius = 12\nfocus-glow = true\nfocus-glow-color = \"#ff0000\"\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expectEqual(@as(u32, 30), on.effects.shadow_size);
    try std.testing.expectEqual(@as(u32, 60), on.effects.shadow_strength);
    try std.testing.expectEqual(@as(u32, 12), on.effects.corner_radius);
    try std.testing.expect(on.effects.focus_glow);
    try std.testing.expectEqual(@as(f32, 1.0), on.effects.glow_color[0]);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const bad = try parse(std.testing.allocator, "[effects]\nshadow-size = 500\ncorner-radius = \"big\"\nfocus-glow-color = \"red\"\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(@as(u32, 0), bad.effects.shadow_size);
    try std.testing.expectEqual(@as(u32, 0), bad.effects.corner_radius);
    try std.testing.expectEqual(@as(usize, 3), warnings.items.len);
    try std.testing.expect(parseHexColor("#12345") == null);
}

test "the workspace change style" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[effects]\nworkspace-switch = \"flip\"\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expectEqual(WorkspaceSwitch.flip, on.effects.workspace_switch);
    const bad = try parse(std.testing.allocator, "[effects]\nworkspace-switch = \"spin\"\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(WorkspaceSwitch.none, bad.effects.workspace_switch);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
}

test "hot corners" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[corners]\ntop-left = \"scale\"\nbottom-right = \"show-desktop\"\ndelay-ms = 400\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expectEqual(@as(usize, 2), on.corners.len);
    try std.testing.expectEqual(@as(u32, 400), on.corner_delay_ms);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const bad = try parse(std.testing.allocator, "[corners]\nmiddle = \"scale\"\ntop-left = \"explode\"\ndelay-ms = -1\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(@as(usize, 0), bad.corners.len);
    try std.testing.expectEqual(@as(usize, 3), warnings.items.len);
}

test "night light" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[effects]\nnight-light = true\nnight-light-temperature = 3000\nnight-light-start = \"20:30\"\nnight-light-end = \"06:15\"\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expect(on.effects.night_light);
    try std.testing.expectEqual(@as(u32, 3000), on.effects.night_temperature);
    try std.testing.expectEqual(@as(u32, 20 * 60 + 30), on.effects.night_start);
    try std.testing.expectEqual(@as(u32, 6 * 60 + 15), on.effects.night_end);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const bad = try parse(std.testing.allocator, "[effects]\nnight-light-temperature = 100\nnight-light-start = \"9pm\"\nnight-light-end = 7\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(@as(u32, 3500), bad.effects.night_temperature);
    try std.testing.expectEqual(@as(u32, 21 * 60), bad.effects.night_start);
    try std.testing.expectEqual(@as(usize, 3), warnings.items.len);
}

test "the height of a rolled-up window" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[windows]\nrollup-height = 48\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expectEqual(@as(u32, 48), on.rollup_height);
    const bad = try parse(std.testing.allocator, "[windows]\nrollup-height = 500\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(@as(u32, 36), bad.rollup_height);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
}

test "dimming behind dialogs" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[effects]\ndim-parent = 40\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expectEqual(@as(u32, 40), on.effects.dim_parent);
    const bad = try parse(std.testing.allocator, "[effects]\ndim-parent = 95\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(@as(u32, 0), bad.effects.dim_parent);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
}

test "detail options" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const on = try parse(std.testing.allocator, "[effects]\nwobble-stiffness = 150\nwobble-friction = 60\nswitch-speed = 200\nmotion-blur-amount = 30\nzoom-step = 50\nblur-strength = 3\n", &warnings);
    defer free(std.testing.allocator, on);
    try std.testing.expectEqual(@as(u32, 150), on.effects.wobble_stiffness);
    try std.testing.expectEqual(@as(u32, 60), on.effects.wobble_friction);
    try std.testing.expectEqual(@as(u32, 200), on.effects.switch_speed);
    try std.testing.expectEqual(@as(u32, 30), on.effects.motion_blur_amount);
    try std.testing.expectEqual(@as(u32, 50), on.effects.zoom_step);
    try std.testing.expectEqual(@as(u32, 3), on.effects.blur_strength);
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const bad = try parse(std.testing.allocator, "[effects]\nblur-strength = 9\nzoom-step = 0\nmotion-blur-amount = \"a\"\n", &warnings);
    defer free(std.testing.allocator, bad);
    try std.testing.expectEqual(@as(u32, 2), bad.effects.blur_strength);
    try std.testing.expectEqual(@as(u32, 25), bad.effects.zoom_step);
    try std.testing.expectEqual(@as(usize, 3), warnings.items.len);
}

test "an [input] value of the wrong kind is reported" {
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| std.testing.allocator.free(w);
        warnings.deinit(std.testing.allocator);
    }
    const c = try parse(std.testing.allocator, "[input]\nlayout = 5\nrepeat_rate = \"fast\"\npointer_speed = true\nrepeat_delay = 500\n", &warnings);
    defer free(std.testing.allocator, c);
    try std.testing.expectEqual(@as(usize, 3), warnings.items.len);
    try std.testing.expect(std.mem.indexOf(u8, warnings.items[0], "layout") != null);
    try std.testing.expectEqual(@as(@TypeOf(c.input.repeat_delay), 500), c.input.repeat_delay);
}
