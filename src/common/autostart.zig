// SPDX-License-Identifier: GPL-2.0-or-later
//! Startup apps: the freedesktop autostart entries (XDG Autostart spec),
//! read from ~/.config/autostart and $XDG_CONFIG_DIRS/autostart (usually
//! /etc/xdg/autostart). The user's file of a name replaces the system's.
//!
//! dkde-panel starts the enabled ones once per session (`runOnce`), so
//! they work whatever the init system is; dkde-tasks lists them, turns them
//! on and off, and adds the user's own commands (`addCommand`).

const std = @import("std");
const fsio = @import("fsio.zig");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const giounix = @import("giounix2");
const appinfo = @import("appinfo.zig");

pub const Source = enum { user, system };

pub const Entry = struct {
    /// The file name, "foo.desktop": what identifies the entry.
    /// A whole file name fits: a cut one would match the wrong entries.
    id: [256]u8 = @splat(0),
    /// Where it was read from.
    path: [512]u8 = @splat(0),
    name: [96]u8 = @splat(0),
    command: [256]u8 = @splat(0),
    icon: [96]u8 = @splat(0),
    enabled: bool = true,
    source: Source = .system,
    /// The user's file replaces one of the system's.
    has_system: bool = false,
    /// Added with dkde-tasks (Add): can be removed.
    added: bool = false,
    /// Only holds a name while the folders are read (see `list`).
    shadow: bool = false,
    /// X-GNOME-Autostart-Delay: seconds to wait before starting.
    delay: u32 = 0,

    pub fn get(field: anytype) []const u8 {
        return std.mem.sliceTo(field, 0);
    }
    pub fn getZ(field: anytype) [:0]const u8 {
        return std.mem.sliceTo(@as([*:0]const u8, @ptrCast(field)), 0);
    }
    pub fn set(field: anytype, value: []const u8) void {
        @memset(field, 0);
        const n = @min(value.len, field.len - 1);
        @memcpy(field[0..n], value[0..n]);
    }
};

/// Whether an entry is meant for this desktop: OnlyShowIn and NotShowIn
/// against $XDG_CURRENT_DESKTOP (a colon-separated list).
pub fn showsIn(only: ?[]const u8, not: ?[]const u8, desktops: []const u8) bool {
    if (only) |names| {
        var it = std.mem.tokenizeScalar(u8, names, ';');
        while (it.next()) |d| if (inList(desktops, d)) return true;
        return false;
    }
    if (not) |names| {
        var it = std.mem.tokenizeScalar(u8, names, ';');
        while (it.next()) |d| if (inList(desktops, d)) return false;
    }
    return true;
}

fn inList(desktops: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, desktops, ':');
    while (it.next()) |d| if (std.ascii.eqlIgnoreCase(d, name)) return true;
    return false;
}

pub fn currentDesktops() []const u8 {
    return std.mem.span(glib.getenv("XDG_CURRENT_DESKTOP") orelse "dkde");
}

/// ~/.config/autostart
pub fn userDir(buf: []u8) ?[:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/autostart", .{std.mem.span(glib.getUserConfigDir())}, 0) catch null;
}

/// Every entry meant for this desktop: the user's first, then the system's
/// that the user has no file of the same name for.
pub fn list(gpa: std.mem.Allocator) std.ArrayList(Entry) {
    var out: std.ArrayList(Entry) = .empty;
    const desktops = currentDesktops();
    var ub: [512]u8 = undefined;
    if (userDir(&ub)) |dir| readDir(gpa, &out, dir, .user, desktops);
    const dirs = glib.getSystemConfigDirs();
    var i: usize = 0;
    while (@intFromPtr(dirs[i]) != 0) : (i += 1) {
        var sb: [512]u8 = undefined;
        const dir = std.fmt.bufPrint(&sb, "{s}/autostart", .{std.mem.span(dirs[i])}) catch continue;
        readDir(gpa, &out, dir, .system, desktops);
    }
    // Names that were only held, to keep later folders' files out.
    var kept: usize = 0;
    for (out.items) |e| {
        if (e.shadow) continue;
        out.items[kept] = e;
        kept += 1;
    }
    out.shrinkRetainingCapacity(kept);
    return out;
}

fn readDir(gpa: std.mem.Allocator, out: *std.ArrayList(Entry), dir: []const u8, source: Source, desktops: []const u8) void {
    var zb: [512]u8 = undefined;
    const zdir = std.fmt.bufPrintSentinel(&zb, "{s}", .{dir}, 0) catch return;
    const file = gio.File.newForPath(zdir);
    defer file.as(gobject.Object).unref();
    const children = file.enumerateChildren("standard::name", .{}, null, null) orelse return;
    defer children.as(gobject.Object).unref();
    while (children.nextFile(null, null)) |info| {
        defer info.as(gobject.Object).unref();
        const name = std.mem.span(info.getName());
        if (!std.mem.endsWith(u8, name, ".desktop")) continue;
        // A name seen before (in the user's folder, or an earlier system folder) wins.
        const known = for (out.items) |*e| {
            if (std.mem.eql(u8, Entry.get(&e.id), name)) break e;
        } else null;
        if (known) |e| {
            if (source == .system and e.source == .user) e.has_system = true;
            continue;
        }
        var pb: [768]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ dir, name }, 0) catch continue;
        // A user's file may hide one of the system's even when it is not for
        // this desktop: it is still kept, so the system's stays hidden. So is a
        // system file that hides one further down the list of folders.
        if (read(path, name, source, desktops)) |e| {
            out.append(gpa, e) catch return;
        } else if (source == .system) {
            var rejected: Entry = .{ .source = .system, .enabled = false, .shadow = true };
            Entry.set(&rejected.id, name);
            out.append(gpa, rejected) catch return;
        } else {
            var hidden: Entry = .{ .source = .user, .enabled = false };
            Entry.set(&hidden.id, name);
            Entry.set(&hidden.path, path);
            Entry.set(&hidden.name, "");
            out.append(gpa, hidden) catch return;
        }
    }
}

/// Reads one entry; null when it is not for this desktop or its program
/// is not installed (TryExec).
pub fn read(path: [:0]const u8, id: []const u8, source: Source, desktops: []const u8) ?Entry {
    const kf = glib.KeyFile.new();
    defer kf.free();
    if (kf.loadFromFile(path, .{}, null) == 0) return null;
    var e: Entry = .{ .source = source };
    Entry.set(&e.id, id);
    Entry.set(&e.path, path);
    const only = kf.getString("Desktop Entry", "OnlyShowIn", null);
    defer if (only) |x| glib.free(x);
    const not = kf.getString("Desktop Entry", "NotShowIn", null);
    defer if (not) |x| glib.free(x);
    if (!showsIn(if (only) |x| std.mem.span(x) else null, if (not) |x| std.mem.span(x) else null, desktops)) return null;
    if (kf.getString("Desktop Entry", "TryExec", null)) |te| {
        defer glib.free(te);
        const found = glib.findProgramInPath(te) orelse return null;
        glib.free(found);
    }
    inline for (.{ .{ "Name", &e.name, true }, .{ "Exec", &e.command, false }, .{ "Icon", &e.icon, false } }) |f| {
        const v = if (f[2]) kf.getLocaleString("Desktop Entry", f[0], null, null) else kf.getString("Desktop Entry", f[0], null);
        if (v) |x| {
            defer glib.free(x);
            Entry.set(f[1], std.mem.span(x));
        }
    }
    if (Entry.get(&e.name).len == 0 and id.len > ".desktop".len) Entry.set(&e.name, id[0 .. id.len - ".desktop".len]);
    const hidden = kf.getBoolean("Desktop Entry", "Hidden", null) != 0;
    const gnome_off = kf.hasKey("Desktop Entry", "X-GNOME-Autostart-enabled", null) != 0 and
        kf.getBoolean("Desktop Entry", "X-GNOME-Autostart-enabled", null) == 0;
    e.enabled = !hidden and !gnome_off and Entry.get(&e.command).len > 0;
    e.added = kf.getBoolean("Desktop Entry", "X-dkde-Added", null) != 0;
    const delay = kf.getInteger("Desktop Entry", "X-GNOME-Autostart-Delay", null);
    e.delay = @intCast(std.math.clamp(delay, 0, 600));
    return e;
}

pub const Error = error{ Unreadable, Unwritable };

/// Turns an entry on or off: the user's copy (made from the system's file
/// when there is none) gets Hidden set, so the system's file is never touched.
pub fn setEnabled(id: []const u8, on: bool) Error!void {
    var ub: [512]u8 = undefined;
    const dir = userDir(&ub) orelse return error.Unwritable;
    var pb: [768]u8 = undefined;
    const user_path = std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ dir, id }, 0) catch return error.Unwritable;
    const kf = glib.KeyFile.new();
    defer kf.free();
    const flags: glib.KeyFileFlags = .{ .keep_comments = true, .keep_translations = true };
    if (kf.loadFromFile(user_path, flags, null) == 0) {
        if (!loadSystem(kf, id, flags)) return error.Unreadable;
    }
    kf.setBoolean("Desktop Entry", "Hidden", @intFromBool(!on));
    if (kf.hasKey("Desktop Entry", "X-GNOME-Autostart-enabled", null) != 0) kf.setBoolean("Desktop Entry", "X-GNOME-Autostart-enabled", @intFromBool(on));
    try save(kf, dir, user_path);
}

fn loadSystem(kf: *glib.KeyFile, id: []const u8, flags: glib.KeyFileFlags) bool {
    const dirs = glib.getSystemConfigDirs();
    var i: usize = 0;
    while (@intFromPtr(dirs[i]) != 0) : (i += 1) {
        var sb: [768]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&sb, "{s}/autostart/{s}", .{ std.mem.span(dirs[i]), id }, 0) catch continue;
        if (kf.loadFromFile(path, flags, null) != 0) return true;
    }
    return false;
}

fn save(kf: *glib.KeyFile, dir: [:0]const u8, path: [:0]const u8) Error!void {
    _ = glib.mkdirWithParents(dir, 0o700);
    // Written by renaming, with no flush to the disk (see fsio.tryWrite): Apply must not wait on it.
    var length: usize = 0;
    const data = kf.toData(&length, null) orelse return error.Unwritable;
    defer glib.free(data);
    if (!fsio.tryWrite(path, data[0..length])) return error.Unwritable;
}

/// The file name for a new entry: the name's letters and digits, made
/// unique among the user's and the system's entries ("my-script.desktop", "my-script-2.desktop").
pub fn idFor(buf: []u8, name: []const u8, exists: *const fn ([]const u8) bool) []const u8 {
    var stem_buf: [64]u8 = undefined;
    var n: usize = 0;
    for (name) |c| {
        if (n == stem_buf.len) break;
        if (std.ascii.isAlphanumeric(c)) {
            stem_buf[n] = std.ascii.toLower(c);
            n += 1;
        } else if (n > 0 and stem_buf[n - 1] != '-') {
            stem_buf[n] = '-';
            n += 1;
        }
    }
    while (n > 0 and stem_buf[n - 1] == '-') n -= 1;
    const stem = if (n == 0) "startup" else stem_buf[0..n];
    var i: usize = 1;
    while (i < 1000) : (i += 1) {
        const id = (if (i == 1) std.fmt.bufPrint(buf, "{s}.desktop", .{stem}) else std.fmt.bufPrint(buf, "{s}-{d}.desktop", .{ stem, i })) catch return "startup.desktop";
        if (!exists(id)) return id;
    }
    return "startup.desktop";
}

/// Whether `id` is in use: by one of the user's entries, or by a system one,
/// which a user's file of the same name would replace.
fn entryTaken(id: []const u8) bool {
    var ub: [512]u8 = undefined;
    if (userDir(&ub)) |dir| {
        var pb: [768]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ dir, id }, 0) catch return false;
        if (glib.fileTest(path, .{ .exists = true }) != 0) return true;
    }
    const dirs = glib.getSystemConfigDirs();
    var i: usize = 0;
    while (@intFromPtr(dirs[i]) != 0) : (i += 1) {
        var sb: [768]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&sb, "{s}/autostart/{s}", .{ std.mem.span(dirs[i]), id }, 0) catch continue;
        if (glib.fileTest(path, .{ .exists = true }) != 0) return true;
    }
    return false;
}

/// A typed command as an `Exec` value: there "%" starts a field code, which
/// would be dropped or replaced at login, so each one is doubled.
pub fn literalExec(buf: []u8, command: []const u8) ?[]const u8 {
    var n: usize = 0;
    for (command) |c| {
        const times: usize = if (c == '%') 2 else 1;
        if (n + times > buf.len) return null;
        @memset(buf[n..][0..times], c);
        n += times;
    }
    return buf[0..n];
}

/// Adds the user's own startup command (or app: `icon` from its entry).
/// `exec` is the `Exec` value: a typed command goes through `literalExec`
/// first. Returns the new entry's id.
pub fn addCommand(buf: []u8, name: []const u8, exec: []const u8, icon: ?[]const u8, terminal: bool) Error![]const u8 {
    var ub: [512]u8 = undefined;
    const dir = userDir(&ub) orelse return error.Unwritable;
    const id = idFor(buf, name, entryTaken);
    var pb: [768]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ dir, id }, 0) catch return error.Unwritable;
    const kf = glib.KeyFile.new();
    defer kf.free();
    var nb: [256]u8 = undefined;
    var cb: [1024]u8 = undefined;
    kf.setString("Desktop Entry", "Type", "Application");
    kf.setString("Desktop Entry", "Name", std.fmt.bufPrintSentinel(&nb, "{s}", .{name}, 0) catch return error.Unwritable);
    kf.setString("Desktop Entry", "Exec", std.fmt.bufPrintSentinel(&cb, "{s}", .{exec}, 0) catch return error.Unwritable);
    if (icon) |i| if (i.len > 0) {
        var ib: [256]u8 = undefined;
        kf.setString("Desktop Entry", "Icon", std.fmt.bufPrintSentinel(&ib, "{s}", .{i}, 0) catch return error.Unwritable);
    };
    if (terminal) kf.setBoolean("Desktop Entry", "Terminal", 1);
    kf.setBoolean("Desktop Entry", "X-dkde-Added", 1);
    try save(kf, dir, path);
    return id;
}

/// Deletes the user's own file of an entry (one they added).
pub fn remove(id: []const u8) Error!void {
    var ub: [512]u8 = undefined;
    const dir = userDir(&ub) orelse return error.Unwritable;
    var pb: [768]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ dir, id }, 0) catch return error.Unwritable;
    if (glib.unlink(path) != 0) return error.Unwritable;
}

// ---- starting them -----------------------------------------------------------

/// What tells one session from the next: the compositor's pid and when that
/// process started. A pid alone comes round again, and without logind the mark
/// outlives the session.
fn sessionKey(buf: []u8, id: []const u8) []const u8 {
    const pid = std.fmt.parseInt(u32, id, 10) catch return id;
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/stat", .{pid}, 0) catch return id;
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(path, &contents, &length, null) == 0) return id;
    defer glib.free(contents);
    const started = startTime(contents[0..length]) orelse return id;
    return std.fmt.bufPrint(buf, "{s} {s}", .{ id, started }) catch id;
}

/// The 22nd field of /proc/PID/stat. The second, the name, may hold spaces and
/// brackets, so counting starts after its last bracket.
fn startTime(stat: []const u8) ?[]const u8 {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    for (3..22) |_| _ = fields.next() orelse return null;
    return fields.next();
}

test "a typed command keeps its percent signs" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("date +%%F", literalExec(&b, "date +%F").?);
    try std.testing.expectEqualStrings("notify-send \"disk 90%%\"", literalExec(&b, "notify-send \"disk 90%\"").?);
    var small: [2]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), literalExec(&small, "a%"));
}

test "a session is known by its pid and when it started" {
    try std.testing.expectEqualStrings("98765", startTime("12 (a) b) c) S 1 12 12 0 -1 4194560 1 0 0 0 0 0 0 0 20 0 1 0 98765 1000 5").?);
    try std.testing.expect(startTime("12 (x) S 1") == null);
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("wayland-0", sessionKey(&buf, "wayland-0"));
    var id: [16]u8 = undefined;
    const me = try std.fmt.bufPrint(&id, "{d}", .{std.c.getpid()});
    try std.testing.expect(sessionKey(&buf, me).len > me.len + 1);
}

/// Starts the enabled entries, once per session: dkde-panel calls this when
/// it starts, and it is restarted if it exits, so a mark in the runtime
/// folder (with the compositor's pid, which differs each session) says it
/// was done.
pub fn runOnce(gpa: std.mem.Allocator) void {
    var mb: [512]u8 = undefined;
    const mark = std.fmt.bufPrintSentinel(&mb, "{s}/dkde-autostart.done", .{std.mem.span(glib.getUserRuntimeDir())}, 0) catch return;
    var kb: [128]u8 = undefined;
    const session = sessionKey(&kb, std.mem.span(glib.getenv("DKDE_SESSION_PID") orelse glib.getenv("LABWC_PID") orelse glib.getenv("WAYLAND_DISPLAY") orelse ""));
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(mark, &contents, &length, null) != 0) {
        defer glib.free(contents);
        if (std.mem.eql(u8, std.mem.trim(u8, contents[0..length], "\n"), session)) return;
    }
    var sb: [64]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&sb, "{s}\n", .{session}, 0) catch return;
    _ = fsio.tryWrite(mark, text);
    run(gpa);
}

// ---- input methods -----------------------------------------------------------

/// An input method to run: for typing Chinese, Japanese, Korean and the like.
pub const InputMethod = enum { fcitx5, ibus };

/// Autostart entries that start an input method. dkde decides about these
/// itself, so that no such process runs for someone who does not need one.
pub fn isInputMethodEntry(id: []const u8) bool {
    for ([_][]const u8{ "org.fcitx.", "fcitx", "ibus", "org.freedesktop.IBus", "im-launch" }) |start| {
        if (std.mem.startsWith(u8, id, start)) return true;
    }
    return false;
}

/// Whether the locale's language is typed with an input method.
pub fn needsInputMethod(locale: []const u8) bool {
    for ([_][]const u8{ "zh", "ja", "ko" }) |lang| {
        if (std.mem.startsWith(u8, locale, lang) and (locale.len == lang.len or locale[lang.len] == '_' or locale[lang.len] == '.')) return true;
    }
    return false;
}

/// Which one to run, for `[session] input-method`: "fcitx5" or "ibus" when
/// chosen, "auto" (the default) only for a language that needs one, anything
/// else none. Only what is installed.
pub fn chooseInputMethod(setting: []const u8, locale: []const u8, have_fcitx5: bool, have_ibus: bool) ?InputMethod {
    if (std.mem.eql(u8, setting, "fcitx5")) return if (have_fcitx5) .fcitx5 else null;
    if (std.mem.eql(u8, setting, "ibus")) return if (have_ibus) .ibus else null;
    if (!std.mem.eql(u8, setting, "auto") or !needsInputMethod(locale)) return null;
    if (have_fcitx5) return .fcitx5;
    return if (have_ibus) .ibus else null;
}

fn installed(name: [*:0]const u8) bool {
    const found = glib.findProgramInPath(name) orelse return false;
    glib.free(found);
    return true;
}

fn currentLocale() []const u8 {
    for ([_][*:0]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        const value = std.mem.span(glib.getenv(name) orelse continue);
        if (value.len > 0) return value;
    }
    return "";
}

/// Starts the input method the person needs, if any. Programs started from
/// here on are told of it (X11 programs look at XMODIFIERS).
pub fn startInputMethod(gpa: std.mem.Allocator, setting: []const u8) void {
    const im = chooseInputMethod(setting, currentLocale(), installed("fcitx5"), installed("ibus-daemon")) orelse return;
    std.log.info("input method: {s}", .{@tagName(im)});
    _ = glib.setenv("XMODIFIERS", if (im == .fcitx5) "@im=fcitx" else "@im=ibus", 1);
    switch (im) {
        .fcitx5 => appinfo.spawn(gpa, &.{ "fcitx5", "-d", "--replace" }),
        .ibus => appinfo.spawn(gpa, &.{ "ibus-daemon", "-drx" }),
    }
}

/// Starts every enabled entry now (or after its delay).
pub fn run(gpa: std.mem.Allocator) void {
    var entries = list(gpa);
    defer entries.deinit(gpa);
    for (entries.items) |*e| {
        if (!e.enabled) continue;
        // See `startInputMethod`; one the person added stays theirs.
        if (!e.added and isInputMethodEntry(Entry.get(&e.id))) continue;
        std.log.info("autostart: {s}", .{Entry.get(&e.id)});
        if (e.delay == 0) {
            launchPath(gpa, Entry.getZ(&e.path));
            continue;
        }
        const copy = gpa.dupeSentinel(u8, Entry.get(&e.path), 0) catch continue;
        const Later = struct {
            var allocator: std.mem.Allocator = undefined;
            fn fire(data: ?*anyopaque) callconv(.c) c_int {
                const p: [*:0]u8 = @ptrCast(data.?);
                const s = std.mem.span(p);
                launchPath(allocator, s);
                allocator.free(s);
                return 0;
            }
        };
        Later.allocator = gpa;
        _ = glib.timeoutAddSeconds(e.delay, Later.fire, copy.ptr);
    }
}

fn launchPath(gpa: std.mem.Allocator, path: [:0]const u8) void {
    const info = giounix.DesktopAppInfo.newFromFilename(path) orelse {
        std.log.warn("autostart: {s} cannot be read", .{path});
        return;
    };
    defer info.as(gobject.Object).unref();
    appinfo.launch(gpa, info.as(gio.AppInfo));
}

test "an input method only for those who need one" {
    try std.testing.expect(needsInputMethod("ja_JP.UTF-8") and needsInputMethod("zh_CN") and needsInputMethod("ko"));
    try std.testing.expect(!needsInputMethod("en_US.UTF-8") and !needsInputMethod("kok_IN") and !needsInputMethod(""));
    try std.testing.expectEqual(null, chooseInputMethod("auto", "en_US.UTF-8", true, true));
    try std.testing.expectEqual(InputMethod.fcitx5, chooseInputMethod("auto", "ja_JP.UTF-8", true, true).?);
    try std.testing.expectEqual(InputMethod.ibus, chooseInputMethod("auto", "ko_KR.UTF-8", false, true).?);
    try std.testing.expectEqual(InputMethod.ibus, chooseInputMethod("ibus", "en_US.UTF-8", true, true).?);
    try std.testing.expectEqual(null, chooseInputMethod("off", "ja_JP.UTF-8", true, true));
    try std.testing.expect(isInputMethodEntry("org.fcitx.Fcitx5.desktop") and isInputMethodEntry("im-launch.desktop"));
    try std.testing.expect(!isInputMethodEntry("nm-applet.desktop"));
}

test "entries for this desktop" {
    try std.testing.expect(showsIn(null, null, "dkde"));
    try std.testing.expect(!showsIn("GNOME;X-Cinnamon;", null, "dkde"));
    try std.testing.expect(showsIn("GNOME;dkde;", null, "dkde"));
    try std.testing.expect(!showsIn(null, "KDE;dkde;", "ubuntu:dkde"));
}

test "file names for new entries" {
    const S = struct {
        fn taken(id: []const u8) bool {
            return std.mem.eql(u8, id, "my-script.desktop");
        }
        fn none(_: []const u8) bool {
            return false;
        }
    };
    var b: [96]u8 = undefined;
    try std.testing.expectEqualStrings("my-script-2.desktop", idFor(&b, "My Script!", S.taken));
    try std.testing.expectEqualStrings("startup.desktop", idFor(&b, "!!!", S.none));
}
