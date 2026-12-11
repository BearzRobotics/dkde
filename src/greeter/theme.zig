// SPDX-License-Identifier: GPL-2.0-or-later
//! The login screen's look, from greeter.toml: the shipped one (share/dkde), then the
//! administrator's /etc/dkde/greeter.toml over it. DKDE_GREETER_THEME names another file instead.

const std = @import("std");
const glib = @import("glib2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const common = @import("common");

const log = std.log.scoped(.greeter);

pub const system_file = "/etc/dkde/greeter.toml";

pub const Position = enum { center, @"bottom-left", @"bottom-right", @"top-left" };
pub const Indicator = enum { session, power, clock };

const Colour = struct { key: [:0]const u8, css: []const u8, default: [:0]const u8 };

/// Every colour the theme can set, with the name the stylesheet knows it by.
const colours = [_]Colour{
    .{ .key = "background", .css = "greeter_bg", .default = "#1d2638" },
    .{ .key = "panel", .css = "greeter_panel", .default = "rgba(20, 20, 22, 0.72)" },
    .{ .key = "panel-text", .css = "greeter_panel_fg", .default = "#f3f3f5" },
    .{ .key = "card", .css = "greeter_card", .default = "rgba(24, 24, 28, 0.78)" },
    .{ .key = "card-border", .css = "greeter_card_border", .default = "rgba(255, 255, 255, 0.16)" },
    .{ .key = "text", .css = "greeter_fg", .default = "#f3f3f5" },
    .{ .key = "accent", .css = "greeter_accent", .default = "#3584e4" },
    .{ .key = "input", .css = "greeter_input", .default = "rgba(255, 255, 255, 0.12)" },
};

pub const Theme = struct {
    /// Picture files; empty is none.
    background: [:0]u8,
    logo: [:0]u8,
    /// Where `<user>.png` or `<user>.jpg` replace the background; empty turns that off.
    user_wallpapers: [:0]u8,
    clock_format: [:0]u8,
    position: Position,
    width: i32,
    show_hostname: bool,
    show_avatar: bool,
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

        var indicators: std.ArrayList(Indicator) = .empty;
        const listed = if (cfg) |c| c.getStringList(a, "indicators", "items") catch null else null;
        if (listed) |list| {
            defer common.config.freeStringList(a, list);
            for (list) |name| if (std.meta.stringToEnum(Indicator, name)) |i| indicators.append(a, i) catch {};
        } else indicators.appendSlice(a, &.{ .session, .power, .clock }) catch {};

        const where = text(a, cfg, "layout", "position", "center");
        defer a.free(where);
        return .{
            .background = text(a, cfg, "theme", "background", ""),
            .logo = text(a, cfg, "theme", "logo", ""),
            .user_wallpapers = text(a, cfg, "theme", "user-wallpapers", "/etc/dkde/greeter-wallpapers"),
            .clock_format = text(a, cfg, "indicators", "clock-format", "%H:%M"),
            .position = std.meta.stringToEnum(Position, where) orelse .center,
            .width = std.math.clamp(if (cfg) |c| c.getInt("layout", "width", 320) else 320, 240, 600),
            .show_hostname = if (cfg) |c| c.getBool("layout", "show-hostname", true) else true,
            .show_avatar = if (cfg) |c| c.getBool("layout", "show-avatar", true) else true,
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
        a.free(self.clock_format);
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
        if (self.background.len > 0 and std.c.access(self.background.ptr, std.c.R_OK) == 0) return self.background;
        return null;
    }
};
