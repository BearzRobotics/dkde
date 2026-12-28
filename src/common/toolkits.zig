// SPDX-License-Identifier: GPL-2.0-or-later
//! Exports dkde's appearance (dark mode, accent, font, icon theme) to the other
//! toolkits, so GTK 3, GTK 4 apps that do not load dkde's stylesheet, and Qt 5/6
//! programs look like the rest of the desktop. Files are brought up to date
//! whenever the appearance changes; they live in `$XDG_CONFIG_HOME` where those
//! toolkits look. They are the person's, and shared with other desktops: in a
//! settings file only dkde's own keys are set, `gtk.css` only gets a line that
//! imports `dkde.css`, a file dkde did not write is copied to `<file>.dkde-orig`
//! before it is first changed, and a link is left alone.
//!
//! Qt is styled through qt5ct/qt6ct (palette, icons, fonts) with the Kvantum
//! style on top when it is installed. `scripts/dkde-session` sets
//! `QT_QPA_PLATFORMTHEME=qt6ct` so Qt reads these files.

const std = @import("std");
const glib = @import("glib2");
const fsio = @import("fsio.zig");

pub const Theme = struct {
    dark: bool,
    /// `#rrggbb`.
    accent: []const u8,
    /// A Pango font description, or empty for the toolkit's default.
    font: []const u8 = "",
    /// The fixed-width font ("Family 11"), or empty for the system's. It becomes fontconfig's
    /// "monospace" and Qt's fixed font, so every program that asks for Monospace follows it.
    mono_font: []const u8 = "",
    /// An icon theme name, or empty for none.
    icon_theme: []const u8 = "",
    /// The pointer theme and size chosen in Settings; empty and 0 are not written.
    cursor_theme: []const u8 = "",
    cursor_size: i64 = 0,
};

const Palette = struct {
    window: []const u8,
    base: []const u8,
    alt_base: []const u8,
    button: []const u8,
    text: []const u8,
    light: []const u8,
    midlight: []const u8,
    mid: []const u8,
    dark: []const u8,
    shadow: []const u8,
    disabled_text: []const u8,
    tooltip: []const u8,
};

fn paletteFor(dark: bool) Palette {
    return if (dark) .{
        .window = "#242424",
        .base = "#1e1e1e",
        .alt_base = "#282828",
        .button = "#333333",
        .text = "#f0f0f0",
        .light = "#4a4a4a",
        .midlight = "#3d3d3d",
        .mid = "#2c2c2c",
        .dark = "#141414",
        .shadow = "#000000",
        .disabled_text = "#8a8a8a",
        .tooltip = "#3a3a3a",
    } else .{
        .window = "#f6f5f4",
        .base = "#ffffff",
        .alt_base = "#f2f1f0",
        .button = "#e8e6e3",
        .text = "#1e1e1e",
        .light = "#ffffff",
        .midlight = "#f0efed",
        .mid = "#c0bfbc",
        .dark = "#9a9996",
        .shadow = "#77767b",
        .disabled_text = "#8a8a8a",
        .tooltip = "#ffffdc",
    };
}

/// Whether `text` can be one INI value: a line break (or any control byte) would start another key, and
/// a theme file or a config may be someone else's. A value that is not plain is left out.
fn plain(text: []const u8) bool {
    for (text) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

/// GTK's `settings.ini`, shared by GTK 3 and 4.
pub fn gtkSettings(a: std.mem.Allocator, t: Theme) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "[Settings]\ngtk-application-prefer-dark-theme={d}\ngtk-decoration-layout=:minimize,maximize,close\n", .{@intFromBool(t.dark)});
    if (t.icon_theme.len > 0 and plain(t.icon_theme)) try out.print(a, "gtk-icon-theme-name={s}\n", .{t.icon_theme});
    if (t.font.len > 0 and plain(t.font)) try out.print(a, "gtk-font-name={s}\n", .{t.font});
    if (t.cursor_theme.len > 0 and plain(t.cursor_theme)) try out.print(a, "gtk-cursor-theme-name={s}\n", .{t.cursor_theme});
    if (t.cursor_size > 0) try out.print(a, "gtk-cursor-theme-size={d}\n", .{t.cursor_size});
    return out.toOwnedSlice(a);
}

/// The colour names GTK 3/4 and libadwaita take their accent and window
/// colours from, written to `gtk-3.0/gtk.css` and `gtk-4.0/gtk.css`.
pub fn gtkCss(a: std.mem.Allocator, t: Theme) std.mem.Allocator.Error![]u8 {
    const p = paletteFor(t.dark);
    return std.fmt.allocPrint(a,
        \\/* Written by dkde from ~/.config/dkde/dkde.toml; edits are overwritten. */
        \\@define-color accent_bg_color {[accent]s};
        \\@define-color accent_color {[accent]s};
        \\@define-color accent_fg_color #ffffff;
        \\@define-color theme_selected_bg_color {[accent]s};
        \\@define-color theme_selected_fg_color #ffffff;
        \\@define-color selected_bg_color {[accent]s};
        \\@define-color selected_fg_color #ffffff;
        \\@define-color window_bg_color {[window]s};
        \\@define-color window_fg_color {[text]s};
        \\@define-color view_bg_color {[base]s};
        \\@define-color view_fg_color {[text]s};
        \\@define-color theme_bg_color {[window]s};
        \\@define-color theme_fg_color {[text]s};
        \\@define-color theme_base_color {[base]s};
        \\@define-color theme_text_color {[text]s};
        \\
        \\/* The accent on widgets whose theme bakes its own colour in instead of
        \\   reading the names above (Ubuntu's Yaru orange, Adwaita's blue). This
        \\   file is loaded above the theme, so these win. GTK 3 and 4 alike. */
        \\check:checked, radio:checked,
        \\check:indeterminate, radio:indeterminate {{
        \\  background-image: none;
        \\  background-color: {[accent]s};
        \\  border-color: {[accent]s};
        \\  color: #ffffff;
        \\}}
        \\switch:checked {{
        \\  background-image: none;
        \\  background-color: {[accent]s};
        \\  border-color: {[accent]s};
        \\}}
        \\button.suggested-action {{
        \\  background-image: none;
        \\  background-color: {[accent]s};
        \\  border-color: {[accent]s};
        \\  color: #ffffff;
        \\}}
        \\progressbar progress, scale highlight {{
        \\  background-image: none;
        \\  background-color: {[accent]s};
        \\  border-color: {[accent]s};
        \\}}
        \\notebook > header > tabs > tab:checked {{
        \\  box-shadow: inset 0 -3px {[accent]s};
        \\}}
        \\entry:focus, spinbutton:focus {{
        \\  border-color: {[accent]s};
        \\}}
        \\
    , .{ .accent = t.accent, .window = p.window, .base = p.base, .text = p.text });
}

/// One qt5ct/qt6ct colour list: `#aarrggbb` entries in QPalette role order.
fn qtColors(a: std.mem.Allocator, t: Theme, disabled: bool, with_accent: bool) std.mem.Allocator.Error![]u8 {
    const p = paletteFor(t.dark);
    const fg = if (disabled) p.disabled_text else p.text;
    const roles = [_][]const u8{
        fg, p.button, p.light, p.midlight, p.dark, p.mid, // WindowText Button Light Midlight Dark Mid
        fg, "#ffffff", fg, p.base, p.window, p.shadow, // Text BrightText ButtonText Base Window Shadow
        t.accent, "#ffffff", t.accent, "#a347ba", p.alt_base, // Highlight HighlightedText Link LinkVisited AlternateBase
        p.tooltip, if (t.dark) "#f0f0f0" else "#1e1e1e", p.disabled_text, // ToolTipBase ToolTipText PlaceholderText
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (roles, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.print(a, "#ff{s}", .{c[1..]});
    }
    if (with_accent) try out.print(a, ", #ff{s}", .{t.accent[1..]});
    return out.toOwnedSlice(a);
}

/// A qt5ct/qt6ct colour scheme file.
pub fn qtColorScheme(a: std.mem.Allocator, t: Theme, qt6: bool) std.mem.Allocator.Error![]u8 {
    const active = try qtColors(a, t, false, qt6);
    defer a.free(active);
    const disabled = try qtColors(a, t, true, qt6);
    defer a.free(disabled);
    return std.fmt.allocPrint(a, "[ColorScheme]\nactive_colors={s}\ninactive_colors={s}\ndisabled_colors={s}\n", .{ active, active, disabled });
}

/// `qt5ct.conf` / `qt6ct.conf`. `scheme` is the colour scheme file's path.
pub fn qtConf(a: std.mem.Allocator, t: Theme, scheme: []const u8, kvantum: bool) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "[Appearance]\ncolor_scheme_path={s}\ncustom_palette=true\nstyle={s}\nstandard_dialogs=default\n", .{
        scheme, if (kvantum) "kvantum" else "Fusion",
    });
    if (t.icon_theme.len > 0 and plain(t.icon_theme)) try out.print(a, "icon_theme={s}\n", .{t.icon_theme});
    // The fonts sit in quotes: a quote or a line break would end the value early.
    const mono = if (t.mono_font.len > 0 and plain(t.mono_font) and std.mem.indexOfScalar(u8, t.mono_font, '"') == null) t.mono_font else t.font;
    if (t.font.len > 0 and plain(t.font) and std.mem.indexOfScalar(u8, t.font, '"') == null)
        try out.print(a, "\n[Fonts]\ngeneral=\"{s}\"\nfixed=\"{s}\"\n", .{ t.font, mono });
    return out.toOwnedSlice(a);
}

/// `Kvantum/kvantum.kvconfig`: which Kvantum theme is active.
pub fn kvantumSelect(a: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    return a.dupe(u8, "[General]\ntheme=dkde\n");
}

/// The Kvantum theme dkde's recolours.
fn kvantumBase(dark: bool) []const u8 {
    return if (dark) "KvFlat" else "KvFlatLight";
}

/// `Kvantum/dkde/dkde.kvconfig`: Kvantum's flat theme recoloured with dkde's palette.
pub fn kvantumTheme(a: std.mem.Allocator, t: Theme) std.mem.Allocator.Error![]u8 {
    const p = paletteFor(t.dark);
    return std.fmt.allocPrint(a,
        \\[%General]
        \\author=dkde
        \\comment=Generated from dkde.toml
        \\inherits={[base]s}
        \\
        \\[GeneralColors]
        \\window.color={[window]s}
        \\base.color={[base_c]s}
        \\alt.base.color={[alt]s}
        \\button.color={[button]s}
        \\light.color={[light]s}
        \\mid.light.color={[midlight]s}
        \\dark.color={[dark]s}
        \\mid.color={[mid]s}
        \\highlight.color={[accent]s}
        \\inactive.highlight.color={[accent]s}
        \\text.color={[text]s}
        \\window.text.color={[text]s}
        \\button.text.color={[text]s}
        \\disabled.text.color={[disabled]s}
        \\tooltip.base.color={[tooltip]s}
        \\tooltip.text.color={[ttext]s}
        \\highlight.text.color=#ffffff
        \\link.color={[accent]s}
        \\link.visited.color=#a347ba
        \\
    , .{
        .base = kvantumBase(t.dark),
        .window = p.window,
        .base_c = p.base,
        .alt = p.alt_base,
        .button = p.button,
        .light = p.light,
        .midlight = p.midlight,
        .dark = p.dark,
        .mid = p.mid,
        .accent = t.accent,
        .text = p.text,
        .disabled = p.disabled_text,
        .tooltip = p.tooltip,
        .ttext = if (t.dark) "#f0f0f0" else "#1e1e1e",
    });
}

const log = std.log.scoped(.toolkits);

/// How a file is brought up to date.
const How = enum {
    /// A file that is dkde's alone, by its name.
    own,
    /// An INI file: dkde's keys are set, everything else stays.
    keys,
    /// `gtk.css`: it only has to import `dkde.css`.
    import,
};

/// The first words of every file dkde used to write whole.
const written_mark = "/* Written by dkde";
const import_line = "@import url(\"dkde.css\");";
const new_gtk_css = written_mark ++ ": the colours are in dkde.css. Your own rules may follow. */\n" ++ import_line ++ "\n";

fn writeUnder(a: std.mem.Allocator, config_home: []const u8, rel: []const u8, data: []const u8, how: How) void {
    const path = std.fmt.allocPrint(a, "{s}/{s}", .{ config_home, rel }) catch return;
    defer a.free(path);
    if (std.fs.path.dirname(path)) |dir| fsio.makePath(dir) catch return;
    var link: [std.fs.max_path_bytes]u8 = undefined;
    if (how != .own) if (std.Io.Dir.cwd().readLink(fsio.io(), path, &link)) |_| {
        // Somebody keeps this file elsewhere (a dotfile manager, say).
        return log.info("{s} is a link and is left as it is", .{path});
    } else |_| {};
    const old: ?[]u8 = fsio.readFile(a, path, 4 << 20) catch |e| {
        // What cannot be read cannot be kept: leave it.
        return log.warn("{s} is left as it is: {s}", .{ path, @errorName(e) });
    };
    defer if (old) |o| a.free(o);
    var made: ?[]u8 = null;
    defer if (made) |m| a.free(m);
    const wanted: []const u8 = switch (how) {
        .own => data,
        .keys => if (old) |o| blk: {
            made = mergeKeys(a, o, data) catch return;
            break :blk made.?;
        } else data,
        .import => blk: {
            const o = old orelse break :blk new_gtk_css;
            // What an earlier dkde wrote whole; its content is in dkde.css now.
            if (std.mem.startsWith(u8, o, written_mark ++ " from ")) break :blk new_gtk_css;
            if (std.mem.indexOf(u8, o, import_line) != null) return;
            // First, as an import must be: the person's rules follow and win.
            made = std.fmt.allocPrint(a, "{s}\n{s}", .{ import_line, o }) catch return;
            break :blk made.?;
        },
    };
    // Skip the write when nothing changed, so file watchers stay quiet.
    if (old) |o| {
        if (std.mem.eql(u8, o, wanted)) return;
        if (how != .own and !std.mem.startsWith(u8, o, written_mark)) keepOriginal(a, path, o);
    }
    fsio.writeFileAtomic(path, wanted) catch |e| log.warn("cannot write {s}: {s}", .{ path, @errorName(e) });
}

/// Copies what the file held before dkde first changed it. Only the first time:
/// later the file already has dkde's keys in it.
fn keepOriginal(a: std.mem.Allocator, path: []const u8, old: []const u8) void {
    const copy = std.fmt.allocPrint(a, "{s}.dkde-orig", .{path}) catch return;
    defer a.free(copy);
    if (fsio.exists(copy)) return;
    fsio.writeFileAtomic(copy, old) catch |e| return log.warn("cannot keep a copy of {s}: {s}", .{ path, @errorName(e) });
    log.info("kept what {s} held in {s}", .{ path, copy });
}

/// `old`, an INI file, with every key of `ours` set to our value, in its section.
/// Lines `ours` says nothing about stay as they are.
fn mergeKeys(a: std.mem.Allocator, old: []const u8, ours: []const u8) std.mem.Allocator.Error![]u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(a);
    var it = std.mem.splitScalar(u8, old, '\n');
    while (it.next()) |l| try lines.append(a, l);
    // The text ends in a newline: that leaves one empty piece.
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();

    var section: []const u8 = "";
    var wanted = std.mem.splitScalar(u8, ours, '\n');
    while (wanted.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '[') {
            section = line;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        // The section's lines: from its header to the next one.
        var at: ?usize = null;
        for (lines.items, 0..) |l, i| if (std.mem.eql(u8, std.mem.trim(u8, l, " \t\r"), section)) {
            at = i;
            break;
        };
        const start = at orelse {
            if (lines.items.len > 0) try lines.append(a, "");
            try lines.append(a, section);
            try lines.append(a, line);
            continue;
        };
        var end = start + 1;
        var set = false;
        while (end < lines.items.len) : (end += 1) {
            const l = std.mem.trim(u8, lines.items[end], " \t\r");
            if (l.len > 0 and l[0] == '[') break;
            const have = std.mem.indexOfScalar(u8, l, '=') orelse continue;
            if (std.mem.eql(u8, std.mem.trim(u8, l[0..have], " \t"), key)) {
                lines.items[end] = line;
                set = true;
            }
        }
        if (!set) {
            // After the section's last line, before any blank ones that end it.
            while (end > start + 1 and std.mem.trim(u8, lines.items[end - 1], " \t\r").len == 0) end -= 1;
            try lines.insert(a, end, line);
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (lines.items) |l| {
        try out.appendSlice(a, l);
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

fn kvantumInstalled() bool {
    if (glib.findProgramInPath("kvantummanager")) |found| {
        glib.free(found);
        return true;
    }
    return fsio.exists("/usr/share/Kvantum");
}

/// Writes every toolkit file for `t` under `config_home`. Failures are ignored:
/// a missing toolkit file only means that toolkit keeps its own look.
/// The family of a Pango font description ("Fira Code 11" is "Fira Code"): a trailing size is dropped.
fn familyOf(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " ");
    const cut = std.mem.lastIndexOfScalar(u8, trimmed, ' ') orelse return trimmed;
    _ = std.fmt.parseInt(u32, trimmed[cut + 1 ..], 10) catch return trimmed;
    return std.mem.trim(u8, trimmed[0..cut], " ");
}

/// fontconfig's "monospace" alias, so programs that ask for Monospace get the chosen family.
/// Empty (no alias) when none is chosen, which also undoes an earlier choice.
fn fontconfigMono(a: std.mem.Allocator, t: Theme) ![]u8 {
    const family = familyOf(t.mono_font);
    // XML-sensitive characters never occur in a family name; refuse rather than escape.
    if (family.len == 0 or std.mem.indexOfAny(u8, family, "<>&\"'") != null)
        return a.dupe(u8, "<?xml version=\"1.0\"?>\n<!DOCTYPE fontconfig SYSTEM \"urn:fontconfig:fonts.dtd\">\n<fontconfig>\n<!-- Written by dkde: no monospace font chosen in Settings. -->\n</fontconfig>\n");
    return std.fmt.allocPrint(a, "<?xml version=\"1.0\"?>\n<!DOCTYPE fontconfig SYSTEM \"urn:fontconfig:fonts.dtd\">\n<fontconfig>\n<!-- Written by dkde from Settings > Appearance > Monospace font. -->\n<alias binding=\"same\">\n  <family>monospace</family>\n  <prefer><family>{s}</family></prefer>\n</alias>\n</fontconfig>\n", .{family});
}

pub fn writeAll(a: std.mem.Allocator, config_home: []const u8, t: Theme) void {
    if (fontconfigMono(a, t)) |s| {
        defer a.free(s);
        writeUnder(a, config_home, "fontconfig/conf.d/60-dkde-monospace.conf", s, .own);
    } else |_| {}
    const kv = kvantumInstalled();
    inline for (.{ "gtk-3.0", "gtk-4.0" }) |dir| {
        if (gtkSettings(a, t)) |s| {
            defer a.free(s);
            writeUnder(a, config_home, dir ++ "/settings.ini", s, .keys);
        } else |_| {}
        if (gtkCss(a, t)) |s| {
            defer a.free(s);
            writeUnder(a, config_home, dir ++ "/dkde.css", s, .own);
            writeUnder(a, config_home, dir ++ "/gtk.css", "", .import);
        } else |_| {}
    }
    inline for (.{ .{ "qt5ct", false }, .{ "qt6ct", true } }) |q| {
        const scheme = std.fmt.allocPrint(a, "{s}/{s}/colors/dkde.toml", .{ config_home, q[0] }) catch return;
        defer a.free(scheme);
        if (qtColorScheme(a, t, q[1])) |s| {
            defer a.free(s);
            writeUnder(a, config_home, q[0] ++ "/colors/dkde.toml", s, .own);
        } else |_| {}
        if (qtConf(a, t, scheme, kv)) |s| {
            defer a.free(s);
            writeUnder(a, config_home, q[0] ++ "/" ++ q[0] ++ ".conf", s, .keys);
        } else |_| {}
    }
    if (kv) {
        if (kvantumSelect(a)) |s| {
            defer a.free(s);
            writeUnder(a, config_home, "Kvantum/kvantum.kvconfig", s, .keys);
        } else |_| {}
        if (kvantumTheme(a, t)) |s| {
            defer a.free(s);
            writeUnder(a, config_home, "Kvantum/dkde/dkde.kvconfig", s, .own);
        } else |_| {}
        // `inherits` does not bring the pictures the widgets are drawn from: without them Qt draws black ones.
        const base = kvantumBase(t.dark);
        var path_buf: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/usr/share/Kvantum/{s}/{s}.svg", .{ base, base }) catch unreachable;
        if (fsio.readFile(a, path, 4 << 20) catch null) |svg| {
            defer a.free(svg);
            writeUnder(a, config_home, "Kvantum/dkde/dkde.svg", svg, .own);
        }
    }
}

/// `writeAll` into the user's `$XDG_CONFIG_HOME`.
pub fn sync(a: std.mem.Allocator, t: Theme) void {
    writeAll(a, std.mem.span(glib.getUserConfigDir()), t);
}

test "renders every file for a dark theme" {
    const a = std.testing.allocator;
    const t: Theme = .{ .dark = true, .accent = "#e66100", .font = "Sans 11", .icon_theme = "Fluent" };
    const ini = try gtkSettings(a, t);
    defer a.free(ini);
    try std.testing.expect(std.mem.indexOf(u8, ini, "prefer-dark-theme=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, ini, "gtk-icon-theme-name=Fluent") != null);
    const css = try gtkCss(a, t);
    defer a.free(css);
    try std.testing.expect(std.mem.indexOf(u8, css, "accent_bg_color #e66100") != null);
    // Widgets whose theme hard-codes a colour get the accent too.
    try std.testing.expect(std.mem.indexOf(u8, css, "radio:checked") != null);
    try std.testing.expect(std.mem.indexOf(u8, css, "inset 0 -3px #e66100") != null);
    const q6 = try qtColorScheme(a, t, true);
    defer a.free(q6);
    // Qt 6 lists 21 roles (with Accent), Qt 5 lists 20; three lists per file.
    const q5 = try qtColorScheme(a, t, false);
    defer a.free(q5);
    try std.testing.expectEqual(@as(usize, 3 * 20), std.mem.count(u8, q5, "#ff"));
    try std.testing.expectEqual(@as(usize, 3 * 21), std.mem.count(u8, q6, "#ff"));
    const kv = try kvantumTheme(a, t);
    defer a.free(kv);
    try std.testing.expect(std.mem.indexOf(u8, kv, "inherits=KvFlat") != null);
}

test "the person's toolkit settings are kept" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = fsio.io();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(io, &buf)];
    try tmp.dir.createDirPath(io, "gtk-3.0");
    try tmp.dir.createDirPath(io, "gtk-4.0");
    try tmp.dir.createDirPath(io, "qt6ct");
    const ini = "# mine\n[Settings]\ngtk-key-theme-name=Emacs\ngtk-application-prefer-dark-theme=0\n\n[Other]\nx=1\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "gtk-3.0/settings.ini", .data = ini });
    try tmp.dir.writeFile(io, .{ .sub_path = "gtk-3.0/gtk.css", .data = "window { color: red; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "qt6ct/qt6ct.conf", .data = "[Appearance]\nstyle=Windows\n[Interface]\ncursor_flash_time=0\n" });
    // Kept elsewhere and linked.
    try tmp.dir.writeFile(io, .{ .sub_path = "dotfile", .data = "mine\n" });
    try tmp.dir.symLink(io, "../dotfile", "gtk-4.0/settings.ini", .{});

    const theme: Theme = .{ .dark = true, .accent = "#e66100", .font = "Sans 11" };
    writeAll(a, home, theme);
    var read: [8192]u8 = undefined;
    try std.testing.expectEqualStrings("# mine\n[Settings]\ngtk-key-theme-name=Emacs\ngtk-application-prefer-dark-theme=1\ngtk-decoration-layout=:minimize,maximize,close\ngtk-font-name=Sans 11\n\n[Other]\nx=1\n", try tmp.dir.readFile(io, "gtk-3.0/settings.ini", &read));
    try std.testing.expectEqualStrings(ini, try tmp.dir.readFile(io, "gtk-3.0/settings.ini.dkde-orig", &read));
    try std.testing.expectEqualStrings(import_line ++ "\nwindow { color: red; }\n", try tmp.dir.readFile(io, "gtk-3.0/gtk.css", &read));
    try std.testing.expectEqualStrings("window { color: red; }\n", try tmp.dir.readFile(io, "gtk-3.0/gtk.css.dkde-orig", &read));
    try std.testing.expect(std.mem.indexOf(u8, try tmp.dir.readFile(io, "gtk-3.0/dkde.css", &read), "#e66100") != null);
    const qt = try tmp.dir.readFile(io, "qt6ct/qt6ct.conf", &read);
    try std.testing.expect(std.mem.indexOf(u8, qt, "cursor_flash_time=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, qt, "style=Fusion") != null or std.mem.indexOf(u8, qt, "style=kvantum") != null);
    try std.testing.expect(std.mem.indexOf(u8, qt, "style=Windows") == null);
    try std.testing.expectEqualStrings("mine\n", try tmp.dir.readFile(io, "dotfile", &read));
    // A file that was not there is simply made, and nothing is copied.
    try std.testing.expectEqualStrings(new_gtk_css, try tmp.dir.readFile(io, "gtk-4.0/gtk.css", &read));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "gtk-4.0/gtk.css.dkde-orig", .{}));

    // Again, with another look: no second line, and the first copy stays.
    writeAll(a, home, .{ .dark = false, .accent = "#3584e4" });
    try std.testing.expectEqualStrings(import_line ++ "\nwindow { color: red; }\n", try tmp.dir.readFile(io, "gtk-3.0/gtk.css", &read));
    try std.testing.expectEqualStrings(ini, try tmp.dir.readFile(io, "gtk-3.0/settings.ini.dkde-orig", &read));

    // A gtk.css that an earlier dkde wrote whole is replaced, without a copy.
    try tmp.dir.writeFile(io, .{ .sub_path = "gtk-4.0/gtk.css", .data = written_mark ++ " from ~/.config/dkde/dkde.toml; edits are overwritten. */\n@define-color x #000;\n" });
    writeAll(a, home, theme);
    try std.testing.expectEqualStrings(new_gtk_css, try tmp.dir.readFile(io, "gtk-4.0/gtk.css", &read));
}

test "a value with a line break does not become another key" {
    const a = std.testing.allocator;
    const t: Theme = .{ .dark = false, .accent = "#3584e4", .font = "Sans 11\ngtk-modules=evil", .icon_theme = "X\r\nkey=1", .cursor_theme = "ok", .mono_font = "M\"\n" };
    const ini = try gtkSettings(a, t);
    defer a.free(ini);
    try std.testing.expect(std.mem.indexOf(u8, ini, "evil") == null);
    try std.testing.expect(std.mem.indexOf(u8, ini, "key=1") == null);
    try std.testing.expect(std.mem.indexOf(u8, ini, "gtk-cursor-theme-name=ok\n") != null);
    const conf = try qtConf(a, .{ .dark = false, .accent = "#3584e4", .font = "Sans 11", .mono_font = "M\" x" }, "/s", false);
    defer a.free(conf);
    try std.testing.expect(std.mem.indexOf(u8, conf, "fixed=\"Sans 11\"") != null);
}

test "the monospace font becomes fontconfig's monospace alias" {
    const a = std.testing.allocator;
    try std.testing.expectEqualStrings("Fira Code", familyOf("Fira Code 11"));
    try std.testing.expectEqualStrings("Monospace", familyOf("Monospace"));
    const chosen = try fontconfigMono(a, .{ .dark = false, .accent = "#3584e4", .mono_font = "Fira Code 12" });
    defer a.free(chosen);
    try std.testing.expect(std.mem.indexOf(u8, chosen, "<family>monospace</family>") != null);
    try std.testing.expect(std.mem.indexOf(u8, chosen, "<prefer><family>Fira Code</family></prefer>") != null);
    const none = try fontconfigMono(a, .{ .dark = false, .accent = "#3584e4" });
    defer a.free(none);
    try std.testing.expect(std.mem.indexOf(u8, none, "<alias") == null);
    const odd = try fontconfigMono(a, .{ .dark = false, .accent = "#3584e4", .mono_font = "A<b> 11" });
    defer a.free(odd);
    try std.testing.expect(std.mem.indexOf(u8, odd, "<alias") == null);
}
