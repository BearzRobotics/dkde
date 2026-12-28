// SPDX-License-Identifier: GPL-2.0-or-later
//! The login screen's look, from greeter.toml: the shipped one (share/dkde), then the
//! administrator's /etc/dkde/greeter.toml over it. DKDE_GREETER_THEME names another file instead.

const std = @import("std");
const glib = @import("glib2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const common = @import("common");
const pictures = @import("pictures.zig");

const log = std.log.scoped(.greeter);

pub const system_file = "/etc/dkde/greeter.toml";

pub const Position = enum { left, center, @"bottom-left", @"bottom-right", @"top-left" };
pub const Style = enum { list, card };
pub const Indicator = enum { session, keyboard, power, clock };

const Colour = struct { key: [:0]const u8, css: []const u8, default: [:0]const u8 };

/// Every colour the theme can set, with the name the stylesheet knows it by.
const colours = [_]Colour{
    .{ .key = "background", .css = "greeter_bg", .default = "#1d2638" },
    .{ .key = "panel", .css = "greeter_panel", .default = "rgba(0, 0, 0, 0.35)" },
    .{ .key = "panel-text", .css = "greeter_panel_fg", .default = "#f3f3f5" },
    .{ .key = "card", .css = "greeter_card", .default = "rgba(0, 0, 0, 0.62)" },
    .{ .key = "card-border", .css = "greeter_card_border", .default = "rgba(255, 255, 255, 0.22)" },
    .{ .key = "text", .css = "greeter_fg", .default = "#f3f3f5" },
    .{ .key = "accent", .css = "greeter_accent", .default = "#3584e4" },
    .{ .key = "input", .css = "greeter_input", .default = "rgba(255, 255, 255, 0.12)" },
};

/// Whether `path` is a picture from the shared cache folder (another account's file), which is shown only
/// through `pictures`.
pub fn sharedPath(user_cache: []const u8, path: []const u8) bool {
    return user_cache.len > 0 and path.len > user_cache.len + 1 and std.mem.startsWith(u8, path, user_cache) and path[user_cache.len] == '/';
}

test "a path in the shared folder is told from another" {
    try std.testing.expect(sharedPath("/var/cache/dkde-greeter/users", "/var/cache/dkde-greeter/users/a.jpg"));
    try std.testing.expect(!sharedPath("/var/cache/dkde-greeter/users", "/var/cache/dkde-greeter/users2/a.jpg"));
    try std.testing.expect(!sharedPath("", "/a.jpg"));
    try std.testing.expect(!sharedPath("/x", "/usr/share/dkde/bg.jpg"));
}

pub const Theme = struct {
    /// Picture files; empty is none.
    background: [:0]u8,
    logo: [:0]u8,
    /// Where `<user>.png` or `<user>.jpg` replace the background; empty turns that off.
    user_wallpapers: [:0]u8,
    /// Where each account's panel leaves a copy of its wallpaper and picture (common/greetersync.zig).
    user_cache: [:0]u8,
    /// Use the account's own desktop background (from user_cache) behind the login screen.
    use_user_background: bool,
    style: Style,
    clock_format: [:0]u8,
    position: Position,
    width: i32,
    show_hostname: bool,
    show_avatar: bool,
    /// The guest account (off unless greeter.toml turns it on; see dkde-guest(8)).
    guest_enabled: bool,
    guest_name: [:0]u8,
    indicators: []Indicator,
    css: [:0]u8,

    pub fn load(a: std.mem.Allocator) Theme {
        var config: ?common.Config = common.Config.load(a, "greeter.toml") catch null;
        defer if (config) |*c| c.deinit();
        if (config) |*c| {
            const other: [:0]const u8 = if (glib.getenv("DKDE_GREETER_THEME")) |p| std.mem.span(p) else system_file;
            c.user_path_override = other;
            c.reload() catch |err| log.warn("{s}: {s}", .{ other, @errorName(err) });
        }
        const cfg: ?*const common.Config = if (config) |*c| c else null;

        var css: std.ArrayList(u8) = .empty;
        defer css.deinit(a);
        for (colours) |colour| {
            const given = text(a, cfg, "colors", colour.key, colour.default);
            defer a.free(given);
            // Only a colour goes into the stylesheet, never whatever else the file says.
            var rgba: gdk.RGBA = undefined;
            const value: [:0]const u8 = if (rgba.parse(given) != 0) given else blk: {
                log.warn("greeter.toml: [colors] {s}: '{s}' is not a colour", .{ colour.key, given });
                break :blk colour.default;
            };
            css.print(a, "@define-color {s} {s};\n", .{ colour.css, value }) catch {};
        }

        // Rounded corners for the account list, the box and the password field; 0 is square.
        const radius = std.math.clamp(if (cfg) |c| c.getInt("layout", "corner-radius", 10) else 10, 0, 24);
        css.print(a,
            \\window.dkde-greeter .dkde-greeter-user, window.dkde-greeter .dkde-greeter-card {{ border-radius: {d}px; }}
            \\window.dkde-greeter .dkde-greeter-entry, window.dkde-greeter .dkde-greeter-list .dkde-greeter-entry {{ border-radius: {d}px; }}
            \\
        , .{ radius, @divTrunc(radius * 2, 3) }) catch {};

        var indicators: std.ArrayList(Indicator) = .empty;
        const listed = if (cfg) |c| c.getStringList(a, "indicators", "items") catch null else null;
        if (listed) |list| {
            defer common.config.freeStringList(a, list);
            for (list) |name| if (std.meta.stringToEnum(Indicator, name)) |i| indicators.append(a, i) catch {};
        } else indicators.appendSlice(a, &.{ .session, .keyboard, .power, .clock }) catch {};

        const where = text(a, cfg, "layout", "position", "left");
        defer a.free(where);
        const style_name = text(a, cfg, "layout", "style", "list");
        defer a.free(style_name);
        return .{
            .background = text(a, cfg, "theme", "background", ""),
            .logo = text(a, cfg, "theme", "logo", ""),
            .user_wallpapers = text(a, cfg, "theme", "user-wallpapers", "/etc/dkde/greeter-wallpapers"),
            .user_cache = text(a, cfg, "theme", "user-cache", common.greetersync.default_dir),
            .use_user_background = if (cfg) |c| c.getBool("theme", "user-background", true) else true,
            .style = std.meta.stringToEnum(Style, style_name) orelse .list,
            .clock_format = text(a, cfg, "indicators", "clock-format", "%H:%M"),
            .position = std.meta.stringToEnum(Position, where) orelse .center,
            .width = std.math.clamp(if (cfg) |c| c.getInt("layout", "width", 320) else 320, 240, 600),
            .show_hostname = if (cfg) |c| c.getBool("layout", "show-hostname", true) else true,
            .show_avatar = if (cfg) |c| c.getBool("layout", "show-avatar", false) else false,
            .guest_enabled = if (cfg) |c| c.getBool("guest", "enabled", false) else false,
            .guest_name = text(a, cfg, "guest", "name", "guest"),
            .indicators = indicators.toOwnedSlice(a) catch &.{},
            .css = css.toOwnedSliceSentinel(a, 0) catch a.dupeSentinel(u8, "", 0) catch @panic("out of memory"),
        };
    }

    fn text(a: std.mem.Allocator, config: ?*const common.Config, group: [:0]const u8, key: [:0]const u8, default: []const u8) [:0]u8 {
        const value: ?[]u8 = if (config) |c| c.getString(a, group, key, default) catch null else null;
        defer if (value) |v| a.free(v);
        return a.dupeSentinel(u8, value orelse default, 0) catch @panic("out of memory");
    }

    pub fn deinit(self: *Theme, a: std.mem.Allocator) void {
        a.free(self.background);
        a.free(self.logo);
        a.free(self.user_wallpapers);
        a.free(self.user_cache);
        a.free(self.clock_format);
        a.free(self.guest_name);
        a.free(self.indicators);
        a.free(self.css);
    }

    /// Hands the theme's colours to the stylesheet.
    pub fn apply(self: *const Theme, a: std.mem.Allocator) void {
        _ = a;
        const display = gdk.Display.getDefault() orelse return;
        const provider = gtk.CssProvider.new();
        defer provider.as(gobject.Object).unref();
        provider.loadFromString(self.css);
        gtk.StyleContext.addProviderForDisplay(display, provider.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 2);
    }

    /// The picture behind `user`'s login box: their own from the administrator's folder, else
    /// the theme's. Home folders are not read: this screen handles everyone's passwords.
    pub fn wallpaperFor(self: *const Theme, buf: []u8, user: []const u8) ?[:0]const u8 {
        if (self.user_wallpapers.len > 0 and user.len > 0 and std.mem.indexOfScalar(u8, user, '/') == null) {
            for ([_][]const u8{ "png", "jpg", "jpeg" }) |ext| {
                const path = std.fmt.bufPrintSentinel(buf, "{s}/{s}.{s}", .{ self.user_wallpapers, user, ext }, 0) catch break;
                if (std.c.access(path.ptr, std.c.R_OK) == 0) return path;
            }
        }
        if (self.use_user_background) if (self.cached(buf, user, ".jpg")) |path| return path;
        if (self.background.len > 0 and std.c.access(self.background.ptr, std.c.R_OK) == 0) return self.background;
        return null;
    }

    /// The profile picture the account's panel left for the login screen, if any.
    pub fn avatarFor(self: *const Theme, buf: []u8, user: []const u8) ?[:0]const u8 {
        return self.cached(buf, user, ".face.png");
    }

    fn cached(self: *const Theme, buf: []u8, user: []const u8, suffix: []const u8) ?[:0]const u8 {
        if (self.user_cache.len == 0 or user.len == 0 or std.mem.indexOfScalar(u8, user, '/') != null) return null;
        const path = std.fmt.bufPrintSentinel(buf, "{s}/{s}{s}", .{ self.user_cache, user, suffix }, 0) catch return null;
        // The folder is writable by everyone, so a file there is trusted only when it is a plain file (not a
        // link: lstat does not follow one) that the account itself made, with one name, of a sane size. The
        // greeter handles every password and must not decode a picture a stranger left for it.
        var name_buf: [256]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{user}, 0) catch return null;
        const owner = std.c.getpwnam(name.ptr) orelse return null;
        var st: std.os.linux.Statx = undefined;
        const rc = std.os.linux.statx(-100, path.ptr, 0x100, .{ .TYPE = true, .MODE = true, .UID = true, .NLINK = true, .SIZE = true }, &st); // AT_SYMLINK_NOFOLLOW
        if (std.os.linux.errno(rc) != .SUCCESS) return null;
        if (st.mode & 0o170000 != 0o100000) return null;
        if (st.uid != owner.uid or st.nlink != 1 or st.size > pictures.bytes_max) return null;
        if (std.c.access(path.ptr, std.c.R_OK) != 0) return null;
        // The picture is shown by the greeter and any account can put its own there: a small file can hold a
        // huge picture. The panel shares copies scaled to 1920 pixels wide, so more than a screen's worth of
        // pixels is not one of those. Only the header is read here; `pictures` does the decoding.
        if (!pictures.usable(std.heap.c_allocator, path)) return null;
        return path;
    }
};
