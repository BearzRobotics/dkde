// SPDX-License-Identifier: GPL-2.0-or-later
//! Terminal profiles and colour schemes (SPEC.md 5.3). A profile is a
//! `[profile:<name>]` group of term.toml (see SPEC.md 5.5).

const std = @import("std");
const common = @import("common");
const termcore = @import("termcore");
const schemes = @import("schemes.zig");
const background = @import("background.zig");

pub const CursorStyle = enum { block, bar, underline };
pub const Startup = enum { windowed, maximized, fullscreen };
/// What happens to a tab when its program ends.
pub const CloseOnExit = enum { always, never, success };

pub const Scheme = termcore.schemes.Scheme;
pub const default_scheme = schemes.default_scheme;

pub const scheme_names = schemes.names;
pub const scheme = schemes.scheme;

pub fn parseCursor(text: []const u8) CursorStyle {
    if (std.ascii.eqlIgnoreCase(text, "bar")) return .bar;
    if (std.ascii.eqlIgnoreCase(text, "underline")) return .underline;
    return .block;
}

pub const Profile = struct {
    /// Owned by the profile.
    name: []u8,
    /// Empty means the user's login shell.
    command: []u8,
    directory: []u8,
    font: []u8,
    scheme_name: []u8,
    /// The scheme with the profile's own `color-*` choices on top.
    colors: Scheme,
    cursor: CursorStyle,
    osc52: bool,
    /// Say so when a program sets the clipboard (on by default).
    osc52_notice: bool = true,
    /// Show pictures (Kitty, sixel, iTerm2). Off: they are not decoded and the terminal keeps none.
    images: bool = true,
    /// Also decode GIF, WebP and BMP in iTerm2 pictures (gdk-pixbuf's loaders; off by default).
    images_extra_formats: bool = false,
    /// 0.2 to 1.0; below 1 the terminal background is see-through.
    opacity: f32,
    /// A picture behind the text (owned; empty for none), how it is fitted, and how strongly it shows (0 to 1).
    background_image: []u8 = &.{},
    background_fit: background.Fit = .cover,
    background_image_opacity: f32 = 0.4,
    /// Fixed tab title; empty follows the program's title.
    title: []u8,
    /// Icon name or image path shown on the tab.
    icon: []u8,
    /// CSS colour of the tab's top edge; empty for none.
    tab_color: []u8,
    /// Extra environment for the program, "NAME=value;NAME2=value2".
    environment: []u8,
    /// Size of a new window in character cells; 0 keeps the default size.
    columns: u16,
    rows: u16,
    startup: Startup,
    close_on_exit: CloseOnExit,
    /// Space around the text, in pixels.
    padding: u8,
    copy_on_select: bool,
    /// Ask before a paste that would run commands by itself.
    paste_warning: bool = true,
    /// A program may read the clipboard (OSC 52 / 5522 reads) while this pane is in view; off by default.
    osc52_read: bool = false,
    /// A program may resize the window (CSI 8 ; rows ; columns t); off by default.
    resize_requests: bool = false,
    /// A notice when a command ends after this many seconds while you are looking elsewhere
    /// (needs a shell that marks commands with OSC 133); 0 turns it off.
    notify_after: u16 = 10,
    /// Teach bash and zsh to mark prompts and report long commands (see
    /// data/term-shell/).
    shell_integration: bool = true,

    pub fn deinit(self: *Profile, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.command);
        allocator.free(self.directory);
        allocator.free(self.font);
        allocator.free(self.scheme_name);
        allocator.free(self.background_image);
        allocator.free(self.title);
        allocator.free(self.icon);
        allocator.free(self.tab_color);
        allocator.free(self.environment);
    }
};

pub fn parseStartup(text: []const u8) Startup {
    if (std.ascii.eqlIgnoreCase(text, "maximized")) return .maximized;
    if (std.ascii.eqlIgnoreCase(text, "fullscreen")) return .fullscreen;
    return .windowed;
}

pub fn parseCloseOnExit(text: []const u8) CloseOnExit {
    if (std.ascii.eqlIgnoreCase(text, "never")) return .never;
    if (std.ascii.eqlIgnoreCase(text, "success")) return .success;
    return .always;
}

/// Should a tab close, given how its program ended? `status` is the raw wait status.
pub fn closesTab(mode: CloseOnExit, status: c_int) bool {
    return switch (mode) {
        .always => true,
        .never => false,
        .success => (status & 0x7f) == 0 and ((status >> 8) & 0xff) == 0,
    };
}

/// The exit code for display: the code for a normal exit, 128 plus the signal otherwise.
pub fn exitCode(status: c_int) c_int {
    if ((status & 0x7f) == 0) return (status >> 8) & 0xff;
    return 128 + (status & 0x7f);
}

/// How many lines of history a terminal keeps (`scrollback-lines`): what Settings offers, 0 to 1 000 000. A
/// hand-written file with a larger number would otherwise let one pane grow without end.
pub fn scrollbackLines(cfg: *const common.Config) usize {
    return @intCast(std.math.clamp(cfg.getInt("terminal", "scrollback-lines", 10_000), 0, 1_000_000));
}

/// Reads profile `name` from `cfg`. Missing keys take their defaults, so a
/// profile that does not exist is simply the default profile.
pub fn load(allocator: std.mem.Allocator, cfg: *const common.Config, name: []const u8) !Profile {
    const group = try std.fmt.allocPrintSentinel(allocator, "profile:{s}", .{name}, 0);
    defer allocator.free(group);

    const display_name = try allocator.dupe(u8, name);
    errdefer allocator.free(display_name);
    const command = try cfg.getString(allocator, group, "command", "");
    errdefer allocator.free(command);
    const directory = try cfg.getString(allocator, group, "directory", "");
    errdefer allocator.free(directory);
    const font = try cfg.getString(allocator, group, "font", "Monospace 11");
    errdefer allocator.free(font);
    // The chosen theme's terminal colours stand in for what the profile does not set.
    const theme_scheme = try cfg.getString(allocator, common.config.theme_group_terminal, "color-scheme", default_scheme);
    defer allocator.free(theme_scheme);
    const scheme_name = try cfg.getString(allocator, group, "color-scheme", theme_scheme);
    errdefer allocator.free(scheme_name);
    var colors = schemes.schemeWithFiles(allocator, common.fsio.io(), scheme_name);
    for (schemes.override_keys, 0..) |key, i| {
        const themed = try cfg.getString(allocator, common.config.theme_group_terminal, key, "");
        defer allocator.free(themed);
        const v = try cfg.getString(allocator, group, key, themed);
        defer allocator.free(v);
        schemes.applyOverride(&colors, i, v);
    }
    const background_image = try cfg.getString(allocator, group, "background-image", "");
    errdefer allocator.free(background_image);
    const fit_text = try cfg.getString(allocator, group, "background-image-fit", "cover");
    defer allocator.free(fit_text);
    const cursor_text = try cfg.getString(allocator, group, "cursor-style", "block");
    defer allocator.free(cursor_text);
    const title = try cfg.getString(allocator, group, "title", "");
    errdefer allocator.free(title);
    const icon = try cfg.getString(allocator, group, "icon", "");
    errdefer allocator.free(icon);
    const tab_color = try cfg.getString(allocator, group, "tab-color", "");
    errdefer allocator.free(tab_color);
    const environment = try cfg.getString(allocator, group, "environment", "");
    errdefer allocator.free(environment);
    const startup_text = try cfg.getString(allocator, group, "startup", "windowed");
    defer allocator.free(startup_text);
    const close_text = try cfg.getString(allocator, group, "close-on-exit", "always");
    defer allocator.free(close_text);
    // dkconsole mode is gone (see docs/decisions/0004): a profile that still asks for it is an ordinary one.
    const mode_text = try cfg.getString(allocator, group, "mode", "normal");
    defer allocator.free(mode_text);
    if (std.ascii.eqlIgnoreCase(mode_text, "dkconsole")) std.log.scoped(.term_profile).warn("{s}: mode = \"dkconsole\" is no longer supported; using the normal terminal (copy mode is Ctrl+Shift+Space)", .{group});

    return .{
        .name = display_name,
        .command = command,
        .directory = directory,
        .font = font,
        .scheme_name = scheme_name,
        .colors = colors,
        .cursor = parseCursor(cursor_text),
        .osc52 = cfg.getBool(group, "osc52", true),
        .osc52_notice = cfg.getBool(group, "osc52-notice", true),
        .images = cfg.getBool(group, "images", true),
        .images_extra_formats = cfg.getBool(group, "images-extra-formats", false),
        .opacity = opacityFromPercent(cfg.getInt(group, "opacity", 100)),
        .background_image = background_image,
        .background_fit = background.parseFit(fit_text),
        .background_image_opacity = @as(f32, @floatFromInt(std.math.clamp(cfg.getInt(group, "background-image-opacity", 40), 0, 100))) / 100.0,
        .title = title,
        .icon = icon,
        .tab_color = tab_color,
        .environment = environment,
        .columns = @intCast(std.math.clamp(cfg.getInt(group, "columns", 0), 0, 500)),
        .rows = @intCast(std.math.clamp(cfg.getInt(group, "rows", 0), 0, 300)),
        .startup = parseStartup(startup_text),
        .close_on_exit = parseCloseOnExit(close_text),
        .padding = @intCast(std.math.clamp(cfg.getInt(group, "padding", 4), 0, 40)),
        .copy_on_select = cfg.getBool(group, "copy-on-select", false),
        .paste_warning = cfg.getBool(group, "paste-warning", true),
        .osc52_read = cfg.getBool(group, "osc52-read", false),
        .resize_requests = cfg.getBool(group, "allow-resize-requests", false),
        .notify_after = @intCast(std.math.clamp(cfg.getInt(group, "notify-after", 10), 0, 86400)),
        .shell_integration = cfg.getBool(group, "shell-integration", true),
    };
}

/// `opacity` is stored as a percentage; clamp it to something readable.
pub fn opacityFromPercent(percent: i32) f32 {
    const clamped = std.math.clamp(percent, 20, 100);
    return @as(f32, @floatFromInt(clamped)) / 100.0;
}

test "opacity is clamped" {
    try std.testing.expectEqual(@as(f32, 1.0), opacityFromPercent(250));
    try std.testing.expectEqual(@as(f32, 0.2), opacityFromPercent(-5));
    try std.testing.expectEqual(@as(f32, 0.8), opacityFromPercent(80));
}

test "scheme lookup is case-insensitive and falls back" {
    try std.testing.expectEqual(@as(u24, 0x002B36), scheme("Solarized-Dark").background);
    try std.testing.expectEqual(@as(u24, 0x000000), scheme("no-such-scheme").background);
    try std.testing.expectEqual(@as(u24, 0xAA0000), scheme("no-such-scheme").ansi[1]);
}

test "cursor style parsing" {
    try std.testing.expectEqual(CursorStyle.bar, parseCursor("Bar"));
    try std.testing.expectEqual(CursorStyle.block, parseCursor("whatever"));
}

test "exit handling" {
    try std.testing.expect(closesTab(.always, 256));
    try std.testing.expect(!closesTab(.never, 0));
    try std.testing.expect(closesTab(.success, 0));
    try std.testing.expect(!closesTab(.success, 1 << 8));
    try std.testing.expect(!closesTab(.success, 9)); // killed by a signal
    try std.testing.expectEqual(@as(c_int, 2), exitCode(2 << 8));
    try std.testing.expectEqual(@as(c_int, 137), exitCode(9));
}

test "startup and close names" {
    try std.testing.expectEqual(Startup.maximized, parseStartup("Maximized"));
    try std.testing.expectEqual(Startup.windowed, parseStartup("whatever"));
    try std.testing.expectEqual(CloseOnExit.never, parseCloseOnExit("never"));
}
