// SPDX-License-Identifier: GPL-2.0-or-later
//! Stylesheet loading (SPEC.md 6.2): the system stylesheet at application
//! priority, then the user's overrides above it.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gio = @import("gio2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const config_mod = @import("core").config;

const paths = @import("core").paths;
const icons = @import("core").icons;
const theme_mod = @import("core").theme;
const toolkits = @import("core").toolkits;

const log = std.log.scoped(.style);

/// Appearance sits above the system stylesheet and below the user's own.
const appearance_priority = gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 1;
const user_priority = gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 10;
/// A theme's own style.css: above the generated colours, below the user's.
const theme_priority = gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 5;
/// Above the theme: a person who needs high contrast gets it whatever the theme says.
const access_priority = gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 8;

pub const default_accent = "#3584e4";

const light_surfaces =
    \\@define-color dkde_chrome_alt #ebeae8;
    \\@define-color dkde_surface #ffffff;
    \\@define-color dkde_surface_dim #eae9e7;
    \\@define-color dkde_container #f2f1f0;
    \\@define-color dkde_fg_dim #5e5c64;
    \\@define-color dkde_outline #deddda;
    \\@define-color dkde_outline_strong #c0bfbc;
    \\@define-color dkde_selection #e3effc;
;
const dark_surfaces =
    \\@define-color dkde_chrome_alt #1e1e20;
    \\@define-color dkde_surface #2c2c2e;
    \\@define-color dkde_surface_dim #18181a;
    \\@define-color dkde_container #343437;
    \\@define-color dkde_fg_dim #a1a1a6;
    \\@define-color dkde_outline #3d3d40;
    \\@define-color dkde_outline_strong #555559;
    \\@define-color dkde_selection #1e3a5f;
;

/// The sheet for high contrast and the focus ring (empty when neither is on).
/// GTK 4.20 made `gtk-interface-color-scheme` the setting for light or dark and deprecated
/// `gtk-application-prefer-dark-theme`; GTK 4.24 logs "Use GtkSettings:gtk-interface-color-scheme instead"
/// whenever the old one is set. Older GTK has only the old one.
fn hasColorScheme() bool {
    return gtk.getMajorVersion() > 4 or (gtk.getMajorVersion() == 4 and gtk.getMinorVersion() >= 20);
}

/// The name of the GtkSettings property that holds the dark preference on this GTK, for a `notify` detail.
pub fn darkPropertyName() [:0]const u8 {
    return if (hasColorScheme()) "gtk-interface-color-scheme" else "gtk-application-prefer-dark-theme";
}

/// Tells GTK's own widgets to be dark or light.
pub fn setDarkPreference(settings: *gtk.Settings, dark: bool) void {
    const object = settings.as(gobject.Object);
    if (hasColorScheme()) {
        const scheme: gtk.InterfaceColorScheme = if (dark) .dark else .light;
        object.set("gtk-interface-color-scheme", @as(c_int, @backingInt(scheme)), @as(?*anyopaque, null));
    } else {
        object.set("gtk-application-prefer-dark-theme", @as(c_int, @intFromBool(dark)), @as(?*anyopaque, null));
    }
}

/// Whether GTK's own widgets are dark now (by the setting above, or by the system's preference).
pub fn darkPreferred(settings: *gtk.Settings) bool {
    var value: c_int = 0;
    if (hasColorScheme()) {
        settings.as(gobject.Object).get("gtk-interface-color-scheme", &value, @as(?*anyopaque, null));
        return value == @backingInt(gtk.InterfaceColorScheme.dark);
    }
    settings.as(gobject.Object).get("gtk-application-prefer-dark-theme", &value, @as(?*anyopaque, null));
    return value != 0;
}

pub fn accessibilityCss(high_contrast: bool, focus_ring: bool, dark: bool) [:0]const u8 {
    if (high_contrast) return if (dark)
        \\@define-color dkde_bg #000000;
        \\@define-color dkde_fg #ffffff;
        \\@define-color dkde_surface #000000;
        \\@define-color dkde_surface_dim #000000;
        \\@define-color dkde_container #000000;
        \\@define-color dkde_chrome_alt #000000;
        \\@define-color dkde_fg_dim #ffffff;
        \\@define-color dkde_outline #ffffff;
        \\@define-color dkde_outline_strong #ffffff;
        \\@define-color dkde_selection #ffff00;
        \\@define-color accent_bg_color #ffff00;
        \\@define-color accent_fg_color #000000;
        \\window, button, entry, popover contents { background-color: #000000; color: #ffffff; border: 2px solid #ffffff; }
        \\*:focus-visible { outline: 3px solid #ffff00; outline-offset: 1px; }
    else
        \\@define-color dkde_bg #ffffff;
        \\@define-color dkde_fg #000000;
        \\@define-color dkde_surface #ffffff;
        \\@define-color dkde_surface_dim #ffffff;
        \\@define-color dkde_container #ffffff;
        \\@define-color dkde_chrome_alt #ffffff;
        \\@define-color dkde_fg_dim #000000;
        \\@define-color dkde_outline #000000;
        \\@define-color dkde_outline_strong #000000;
        \\@define-color dkde_selection #ffd400;
        \\@define-color accent_bg_color #0000cc;
        \\@define-color accent_fg_color #ffffff;
        \\window, button, entry, popover contents { background-color: #ffffff; color: #000000; border: 2px solid #000000; }
        \\*:focus-visible { outline: 3px solid #0000cc; outline-offset: 1px; }
    ;
    if (focus_ring) return "*:focus-visible { outline: 3px solid @accent_bg_color; outline-offset: 2px; }";
    return "";
}

/// Loads both stylesheets onto the default display. Call once GTK is
/// initialised (from the application's `activate` handler).
pub fn load(allocator: std.mem.Allocator) !void {
    const display = gdk.Display.getDefault() orelse return error.NoDisplay;

    if (try paths.systemDataFile(allocator, "style.css")) |path| {
        defer allocator.free(path);
        add(display, path, gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    } else {
        log.warn("style.css not found in the dkde data directories", .{});
    }

    // On X11 without a compositing manager what a popover draws outside its square (shadow, rounded corners, arrow) is black.
    if (!std.mem.startsWith(u8, std.mem.span(display.getName()), "wayland")) {
        const flat = gtk.CssProvider.new();
        defer flat.as(gobject.Object).unref();
        flat.loadFromString("popover.background contents { box-shadow: none; border-radius: 0; } popover.background arrow { min-width: 0; min-height: 0; margin: 0; padding: 0; border: none; background: none; }");
        gtk.StyleContext.addProviderForDisplay(display, flat.as(gtk.StyleProvider), gtk.STYLE_PROVIDER_PRIORITY_APPLICATION);
    }

    reloadUser(allocator);
    subscribeReload();
}

/// The user's own style.css, kept so it can be read again without restarting the program.
var user_provider: ?*gtk.CssProvider = null;
/// This program's look from `dkde.toml` and the chosen theme, to apply again on a reload.
var current_appearance: ?*Appearance = null;
var reload_subscribed = false;

/// Reads `~/.config/dkde/style.css` again, or drops it if the file is gone.
pub fn reloadUser(allocator: std.mem.Allocator) void {
    const display = gdk.Display.getDefault() orelse return;
    const user = paths.userConfigFile(allocator, "style.css") catch return;
    defer allocator.free(user);
    const exists = glib.fileTest(user, .{ .exists = true }) != 0;
    if (user_provider == null) {
        if (!exists) return;
        const provider = gtk.CssProvider.new();
        gtk.StyleContext.addProviderForDisplay(display, provider.as(gtk.StyleProvider), user_priority);
        user_provider = provider;
    }
    if (user_provider) |provider| {
        if (exists) provider.loadFromPath(user) else provider.loadFromString("");
    }
}

/// `dkde-reload styles` (and `dkde-theme install`) emit the D-Bus signal org.dkde.Reload.Styles; a running
/// program reads its stylesheets again. Nothing is watched or polled: the program only hears the signal.
/// A program of an older version does not subscribe and so ignores it, which signalling the process would not.
fn subscribeReload() void {
    if (reload_subscribed) return;
    reload_subscribed = true;
    var err: ?*glib.Error = null;
    const bus = gio.busGetSync(.session, null, &err) orelse {
        if (err) |e| e.free();
        return;
    };
    _ = bus.signalSubscribe(null, "org.dkde.Reload", "Styles", "/org/dkde/Reload", null, .{}, &onReloadSignal, null, null);
}

fn onReloadSignal(_: *gio.DBusConnection, _: ?[*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, _: *glib.Variant, _: ?*anyopaque) callconv(.c) void {
    reloadUser(std.heap.c_allocator);
    if (current_appearance) |a| a.apply();
    log.info("stylesheets read again", .{});
}

fn add(display: *gdk.Display, path: [:0]const u8, priority: c_uint) void {
    const provider = gtk.CssProvider.new();
    defer provider.as(gobject.Object).unref();
    provider.loadFromPath(path);
    gtk.StyleContext.addProviderForDisplay(display, provider.as(gtk.StyleProvider), priority);
}

/// The shared look from `dkde.toml` (accent colour, light/dark, UI font),
/// applied to this process and re-applied whenever the file changes
/// (SPEC.md 6.2).
pub const Appearance = struct {
    allocator: std.mem.Allocator,
    config: config_mod.Config,
    provider: *gtk.CssProvider,
    /// The chosen theme's style.css (empty when there is none).
    theme_provider: *gtk.CssProvider,
    /// High contrast and the focus ring, from `[accessibility]`.
    access_provider: *gtk.CssProvider,
    /// The icon theme before dkde chose one, to go back to when the choice is cleared.
    system_icon_theme: ?[:0]u8 = null,
    icon_paths_added: bool = false,
    applied_icons: ?[]u8 = null,

    pub fn create(allocator: std.mem.Allocator) !*Appearance {
        // Before anything is made: no later step can fail, so no provider is left behind.
        const display = gdk.Display.getDefault() orelse return error.NoDisplay;
        const self = try allocator.create(Appearance);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .config = try config_mod.Config.load(allocator, "dkde.toml"),
            .provider = gtk.CssProvider.new(),
            .theme_provider = gtk.CssProvider.new(),
            .access_provider = gtk.CssProvider.new(),
        };
        errdefer self.config.deinit();
        if (gtk.Settings.getDefault()) |settings| {
            var current: ?[*:0]u8 = null;
            settings.as(gobject.Object).get("gtk-icon-theme-name", &current, @as(?*anyopaque, null));
            if (current) |c| {
                defer glib.free(c);
                self.system_icon_theme = allocator.dupeSentinel(u8, std.mem.span(c), 0) catch null;
            }
        }

        gtk.StyleContext.addProviderForDisplay(display, self.provider.as(gtk.StyleProvider), appearance_priority);
        gtk.StyleContext.addProviderForDisplay(display, self.theme_provider.as(gtk.StyleProvider), theme_priority);
        gtk.StyleContext.addProviderForDisplay(display, self.access_provider.as(gtk.StyleProvider), access_priority);
        self.apply();
        current_appearance = self;
        self.config.watch(Appearance, onChanged, self) catch |err|
            log.warn("dkde.toml not watched: {s}", .{@errorName(err)});
        return self;
    }

    pub fn destroy(self: *Appearance) void {
        if (current_appearance == self) current_appearance = null;
        if (self.system_icon_theme) |t| self.allocator.free(t);
        if (self.applied_icons) |t| self.allocator.free(t);
        self.provider.as(gobject.Object).unref();
        self.theme_provider.as(gobject.Object).unref();
        self.access_provider.as(gobject.Object).unref();
        self.config.deinit();
        self.allocator.destroy(self);
    }

    fn onChanged(self: *Appearance) void {
        self.apply();
    }

    pub fn apply(self: *Appearance) void {
        const accent_raw = self.config.getString(self.allocator, "appearance", "accent", default_accent) catch return;
        defer self.allocator.free(accent_raw);
        const accent_z = self.allocator.dupeSentinel(u8, accent_raw, 0) catch return;
        defer self.allocator.free(accent_z);
        var rgba: gdk.RGBA = undefined;
        const accent: [:0]const u8 = if (rgba.parse(accent_z) != 0) accent_z else blk: {
            log.warn("dkde.toml: invalid accent '{s}'; using default", .{accent_raw});
            break :blk default_accent;
        };

        const dark = self.config.getBool("appearance", "dark", false);
        const css = std.fmt.allocPrintSentinel(self.allocator,
            \\@define-color dkde_accent {[accent]s};
            \\@define-color dkde_bg {[bg]s};
            \\@define-color dkde_fg {[fg]s};
            \\{[surfaces]s}
            \\@define-color dkde_primary shade({[accent]s}, 0.86);
            \\/* GTK's own widgets (switches, suggested-action buttons, focus rings,
            \\   selections) take their accent from these names. */
            \\@define-color accent_bg_color {[accent]s};
            \\@define-color accent_color {[accent]s};
            \\@define-color accent_fg_color #ffffff;
            \\@define-color theme_selected_bg_color {[accent]s};
            \\@define-color theme_selected_fg_color #ffffff;
            \\@define-color selected_bg_color {[accent]s};
            \\@define-color selected_fg_color #ffffff;
        , .{
            .accent = accent,
            .bg = if (dark) "#242426" else "#f6f5f4",
            .fg = if (dark) "#f3f3f5" else "#1e1e1e",
            .surfaces = if (dark) dark_surfaces else light_surfaces,
        }, 0) catch return;
        defer self.allocator.free(css);
        self.applyTheme(css, dark);

        // Built-in widgets follow GTK's own dark preference and font.
        const settings = gtk.Settings.getDefault() orelse return;
        // Windows-style caption buttons on the right.
        settings.as(gobject.Object).set("gtk-decoration-layout", @as([*:0]const u8, ":minimize,maximize,close"), @as(?*anyopaque, null));
        setDarkPreference(settings, dark);
        const effective_icons = self.applyIcons(settings);
        const font = self.config.getString(self.allocator, "appearance", "font", "") catch return;
        defer self.allocator.free(font);
        if (font.len > 0) {
            const font_z = self.allocator.dupeSentinel(u8, font, 0) catch return;
            defer self.allocator.free(font_z);
            settings.as(gobject.Object).set("gtk-font-name", font_z.ptr, @as(?*anyopaque, null));
        }
        self.applyAccessibility(settings, dark);
        const mono = self.config.getString(self.allocator, "appearance", "monospace-font", "") catch return;
        defer self.allocator.free(mono);
        if (export_toolkits and self.config.getBool("appearance", "export-toolkits", true)) self.exportToolkits(accent_z, dark, effective_icons, font, mono);
    }

    /// The `[accessibility]` settings: text scale, cursor size, animations, and the high-contrast and focus-ring sheet.
    fn applyAccessibility(self: *Appearance, settings: *gtk.Settings, dark: bool) void {
        const percent = std.math.clamp(self.config.getInt("accessibility", "text-scale", 100), 75, 250);
        // GTK's text scale is the font DPI in 1024ths: 96 dpi is normal.
        settings.as(gobject.Object).set("gtk-xft-dpi", @as(c_int, @intCast(@divTrunc(percent * 96 * 1024, 100))), @as(?*anyopaque, null));
        const cursor = std.math.clamp(self.config.getInt("accessibility", "cursor-size", 0), 0, 96);
        if (cursor > 0) settings.as(gobject.Object).set("gtk-cursor-theme-size", @as(c_int, @intCast(cursor)), @as(?*anyopaque, null));
        const theme = self.config.getString(self.allocator, "appearance", "cursor-theme", "") catch return;
        defer self.allocator.free(theme);
        if (theme.len > 0) {
            const z = self.allocator.dupeSentinel(u8, theme, 0) catch return;
            defer self.allocator.free(z);
            settings.as(gobject.Object).set("gtk-cursor-theme-name", z.ptr, @as(?*anyopaque, null));
        }
        if (self.config.getBool("accessibility", "reduce-motion", false))
            settings.as(gobject.Object).set("gtk-enable-animations", @as(c_int, 0), @as(?*anyopaque, null));
        const sheet = accessibilityCss(self.config.getBool("accessibility", "high-contrast", false), self.config.getBool("accessibility", "focus-ring", false), dark);
        self.access_provider.loadFromString(sheet);
    }

    /// Loads the generated colours with the chosen theme's `[colors]` after them (a later
    /// definition wins), and the theme's own style.css.
    fn applyTheme(self: *Appearance, generated: [:0]const u8, dark: bool) void {
        const a = self.allocator;
        var extra: std.ArrayList(u8) = .empty;
        defer extra.deinit(a);
        extra.appendSlice(a, generated) catch return;
        var sheet: ?[:0]u8 = null;
        defer if (sheet) |s| a.free(s);
        if (config_mod.chosenTheme(a)) |id| {
            defer a.free(id);
            if (theme_mod.load(a, id)) |loaded| {
                var theme = loaded;
                defer theme.deinit();
                var name_buf: [40]u8 = undefined;
                for (theme_mod.color_keys) |key| {
                    const value = theme.color(key, dark) orelse continue;
                    const variable = theme_mod.variableName(&name_buf, key) orelse continue;
                    const line = std.fmt.allocPrint(a, "\n@define-color {s} {s};", .{ variable, value }) catch continue;
                    defer a.free(line);
                    extra.appendSlice(a, line) catch {};
                }
                sheet = theme.stylesheet(a) catch null;
            }
        }
        const css_z = a.dupeSentinel(u8, extra.items, 0) catch return;
        defer a.free(css_z);
        self.provider.loadFromString(css_z);
        if (sheet) |path| self.theme_provider.loadFromPath(path) else self.theme_provider.loadFromString("");
    }

    /// Sets GTK's icon theme from the two icon settings and returns the name
    /// that was set (borrowed from `self`), or "" when the system's is kept.
    ///
    /// `icon-theme` is the theme for apps, folders and file types. `ui-icon-theme`
    /// is the theme for the small interface glyphs (window buttons, arrows,
    /// toolbar actions). GTK has one icon theme, so when both are in play a
    /// generated theme ("dkde-active") inherits the UI one first, then the other.
    fn applyIcons(self: *Appearance, settings: *gtk.Settings) []const u8 {
        const a = self.allocator;
        if (!self.icon_paths_added) {
            self.icon_paths_added = true;
            if (gdk.Display.getDefault()) |display| {
                const theme = gtk.IconTheme.getForDisplay(display);
                if (icons.bundledDirs(a)) |dirs| {
                    defer icons.free(a, dirs);
                    for (dirs) |d| if (a.dupeSentinel(u8, d, 0)) |z| {
                        defer a.free(z);
                        theme.addSearchPath(z);
                    } else |_| {};
                } else |_| {}
            }
        }
        const app_chosen = self.config.getString(a, "appearance", "icon-theme", "") catch return "";
        defer a.free(app_chosen);
        const ui_chosen = self.config.getString(a, "appearance", "ui-icon-theme", "") catch return "";
        defer a.free(ui_chosen);
        const installed = icons.list(a) catch return "";
        defer icons.free(a, installed);
        const have = struct {
            fn has(names: [][]u8, want: []const u8) bool {
                for (names) |n| if (std.mem.eql(u8, n, want)) return true;
                return false;
            }
        }.has;

        // The theme for apps and file types: the chosen one, else Fluent, then Papirus, then the system's.
        const app: []const u8 = if (app_chosen.len > 0 and have(installed, app_chosen)) app_chosen else if (have(installed, "Fluent")) "Fluent" else if (have(installed, "Papirus")) "Papirus" else if (self.system_icon_theme) |sys| sys else "";
        // The theme for interface glyphs: "same" means no separate one; empty is dkde-ui.
        const ui: []const u8 = if (std.mem.eql(u8, ui_chosen, "same")) "" else if (ui_chosen.len > 0 and have(installed, ui_chosen)) ui_chosen else if (ui_chosen.len == 0 and have(installed, "dkde-ui")) "dkde-ui" else "";

        const name: []const u8 = blk: {
            if (ui.len == 0 or std.mem.eql(u8, ui, app)) break :blk app;
            const changed = icons.writeComposite(a, ui, app) catch break :blk app;
            if (changed) {
                // GTK reloads a theme when the name changes, not when its file does.
                settings.as(gobject.Object).set("gtk-icon-theme-name", @as([*:0]const u8, "hicolor"), @as(?*anyopaque, null));
            }
            break :blk icons.composite_name;
        };
        if (name.len == 0) return "";
        if (a.dupeSentinel(u8, name, 0)) |z| {
            defer a.free(z);
            settings.as(gobject.Object).set("gtk-icon-theme-name", z.ptr, @as(?*anyopaque, null));
        } else |_| return "";
        if (self.applied_icons) |old| a.free(old);
        self.applied_icons = a.dupe(u8, name) catch null;
        return self.applied_icons orelse "";
    }

    fn exportToolkits(self: *Appearance, accent: [:0]const u8, dark: bool, chosen_icons: []const u8, font: []const u8, mono: []const u8) void {
        var rgba: gdk.RGBA = undefined;
        if (rgba.parse(accent) == 0) return;
        var hex_buf: [8]u8 = undefined;
        const hex = std.fmt.bufPrint(&hex_buf, "#{x:0>2}{x:0>2}{x:0>2}", .{
            channel(rgba.f_red), channel(rgba.f_green), channel(rgba.f_blue),
        }) catch return;
        const icon_name = chosen_icons;
        const pointer = self.config.getString(self.allocator, "appearance", "cursor-theme", "") catch return;
        defer self.allocator.free(pointer);
        toolkits.sync(self.allocator, .{ .dark = dark, .accent = hex, .font = font, .mono_font = mono, .icon_theme = icon_name, .cursor_theme = pointer, .cursor_size = self.config.getInt("accessibility", "cursor-size", 0) });
    }
};

fn channel(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

/// A zero-size widget whose CSS `color` is the accent colour. Code that draws
/// with cairo cannot read CSS variables, but it can read this widget's colour
/// (`accentOf`), so drawn parts follow the accent setting like everything else.
pub fn accentProbe() *gtk.Widget {
    const probe = gtk.Box.new(.horizontal, 0);
    probe.as(gtk.Widget).addCssClass("dkde-accent-probe");
    probe.as(gtk.Widget).setCanTarget(0);
    return probe.as(gtk.Widget);
}

pub fn accentOf(probe: *gtk.Widget) gdk.RGBA {
    var color: gdk.RGBA = undefined;
    probe.getColor(&color);
    return color;
}

/// Set by the one long-running program (the panel) that exports the appearance
/// to GTK 3/4 and Qt config files; the other programs leave those files alone.
pub var export_toolkits = false;

test "accessibilityCss: empty when off; the ring alone; high contrast in both schemes" {
    try std.testing.expectEqualStrings("", accessibilityCss(false, false, false));
    try std.testing.expect(std.mem.indexOf(u8, accessibilityCss(false, true, false), "focus-visible") != null);
    try std.testing.expect(std.mem.indexOf(u8, accessibilityCss(true, false, true), "#000000") != null);
    try std.testing.expect(std.mem.indexOf(u8, accessibilityCss(true, false, false), "#ffffff") != null);
}
