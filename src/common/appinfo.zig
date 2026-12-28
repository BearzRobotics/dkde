// SPDX-License-Identifier: GPL-2.0-or-later
//! Matching a window's `app_id` to a desktop entry (SPEC.md 4.2). Used by the
//! taskbar and the start menu.

const std = @import("std");
const gio = @import("gio2");
const giounix = @import("giounix2");
const config_mod = @import("config.zig");
const glib = @import("glib2");
const gobject = @import("gobject2");

/// Whether a desktop entry identified by `desktop_id` (e.g. "org.gnome.Nautilus.desktop")
/// and an optional `StartupWMClass` belongs to a window with `app_id`.
/// Comparison is case-insensitive; Wayland clients are inconsistent about case.
pub fn matches(desktop_id: []const u8, wm_class: ?[]const u8, app_id: []const u8) bool {
    if (app_id.len == 0) return false;
    if (wm_class) |class| {
        if (std.ascii.eqlIgnoreCase(class, app_id)) return true;
    }
    const suffix = ".desktop";
    const stem = if (std.mem.endsWith(u8, desktop_id, suffix))
        desktop_id[0 .. desktop_id.len - suffix.len]
    else
        desktop_id;
    return std.ascii.eqlIgnoreCase(stem, app_id);
}

/// A looser match, tried when no entry matches exactly: Snap names its
/// entries "<snap>_<app>.desktop" while the window says just "<app>" (or
/// "<snap>"), and some programs use their command's name as `app_id`.
pub fn matchesLoosely(desktop_id: []const u8, exec_name: ?[]const u8, app_id: []const u8) bool {
    if (app_id.len == 0) return false;
    const stem = if (std.mem.endsWith(u8, desktop_id, ".desktop")) desktop_id[0 .. desktop_id.len - ".desktop".len] else desktop_id;
    if (std.mem.indexOfScalar(u8, stem, '_')) |i| {
        if (std.ascii.eqlIgnoreCase(stem[i + 1 ..], app_id) or std.ascii.eqlIgnoreCase(stem[0..i], app_id)) return true;
    }
    if (exec_name) |e| {
        if (e.len > 0 and std.ascii.eqlIgnoreCase(e, app_id)) return true;
    }
    return false;
}

/// The length of the entry's name when `app_id` is that name and a suffix after a hyphen, else 0.
/// Firefox names a window "firefox-default" (its name and the profile's), and the entry is
/// "firefox.desktop". Only for when nothing else matches: "firefox-esr" has an entry of its own.
pub fn prefixLength(desktop_id: []const u8, app_id: []const u8) usize {
    const stem = if (std.mem.endsWith(u8, desktop_id, ".desktop")) desktop_id[0 .. desktop_id.len - ".desktop".len] else desktop_id;
    if (stem.len < 3 or app_id.len <= stem.len + 1 or app_id[stem.len] != '-') return 0;
    return if (std.ascii.eqlIgnoreCase(stem, app_id[0..stem.len])) stem.len else 0;
}

test "a window named after an entry and a profile matches that entry last" {
    try std.testing.expectEqual(@as(usize, 7), prefixLength("firefox.desktop", "firefox-default"));
    try std.testing.expectEqual(@as(usize, 7), prefixLength("firefox.desktop", "Firefox-default-release"));
    try std.testing.expectEqual(@as(usize, 0), prefixLength("firefox.desktop", "firefox"));
    try std.testing.expectEqual(@as(usize, 0), prefixLength("firefox.desktop", "firefox-"));
    try std.testing.expectEqual(@as(usize, 0), prefixLength("firefox.desktop", "firefoxy-default"));
    try std.testing.expectEqual(@as(usize, 0), prefixLength("a.desktop", "a-b-c"));
}

/// The command's file name from an Exec line: "/snap/bin/firefox %u" → "firefox".
fn execName(commandline: []const u8) []const u8 {
    const t = std.mem.trimStart(u8, commandline, " ");
    // A quoted command runs to its closing quote; otherwise to the first space.
    const first = if (t.len > 0 and (t[0] == '"' or t[0] == '\''))
        t[1 .. 1 + (std.mem.indexOfScalar(u8, t[1..], t[0]) orelse t.len - 1)]
    else
        t[0 .. std.mem.indexOfAny(u8, t, " \t") orelse t.len];
    return std.fs.path.basename(first);
}

/// What `find` has already worked out: the taskbar asks again at every change
/// of a window's title, and each answer takes a look through every installed
/// program. Emptied when the installed programs change. Main loop only.
var found: std.StringHashMapUnmanaged(?*gio.AppInfo) = .empty;
var watcher: ?*gio.AppInfoMonitor = null;
/// Program names are chosen by the programs, so the list has a limit.
const most_remembered = 512;

/// The StartupWMClass of each pinned program's entry (empty when it has none, null when the entry is
/// missing), so the taskbar does not open the files again at every change. Emptied with `found`.
var pinned_classes: std.StringHashMapUnmanaged(?[]u8) = .empty;

fn forgetPinned() void {
    var it = pinned_classes.iterator();
    while (it.next()) |entry| {
        std.heap.c_allocator.free(entry.key_ptr.*);
        if (entry.value_ptr.*) |c| std.heap.c_allocator.free(c);
    }
    pinned_classes.clearRetainingCapacity();
}

fn pinnedClass(pinned_id: []const u8) ?[]const u8 {
    if (pinned_classes.get(pinned_id)) |known| return known;
    const a = std.heap.c_allocator;
    var class: ?[]u8 = null;
    var idz: [256]u8 = undefined;
    if (pinned_id.len < idz.len) {
        @memcpy(idz[0..pinned_id.len], pinned_id);
        idz[pinned_id.len] = 0;
        if (giounix.DesktopAppInfo.new(@ptrCast(&idz))) |d| {
            defer d.as(gobject.Object).unref();
            class = a.dupe(u8, if (d.getStartupWmClass()) |c| std.mem.span(c) else "") catch null;
        }
    }
    const key = a.dupe(u8, pinned_id) catch return class;
    pinned_classes.put(a, key, class) catch a.free(key);
    return class;
}

/// Which of the pinned programs (desktop ids) a window of `app_id` belongs to. Several entries can
/// claim one window (Brave ships brave-browser.desktop and com.brave.Browser.desktop with the same
/// StartupWMClass), and the one `find` picks may not be the pinned one, so each pinned entry is
/// asked for itself.
pub fn pinnedFor(app_id: []const u8, pinned: []const []const u8) ?[]const u8 {
    if (app_id.len == 0) return null;
    if (find(app_id)) |info| {
        defer info.as(gobject.Object).unref();
        if (info.getId()) |id_c| {
            for (pinned) |p| if (std.mem.eql(u8, p, std.mem.span(id_c))) return p;
        }
    }
    for (pinned) |p| {
        const class = pinnedClass(p) orelse continue;
        if (matches(p, if (class.len > 0) class else null, app_id)) return p;
    }
    return null;
}

fn forgetFound() void {
    forgetPinned();
    var it = found.iterator();
    while (it.next()) |entry| {
        std.heap.c_allocator.free(entry.key_ptr.*);
        if (entry.value_ptr.*) |info| info.as(gobject.Object).unref();
    }
    found.clearRetainingCapacity();
}

fn onAppsChanged(_: *gio.AppInfoMonitor, _: ?*anyopaque) callconv(.c) void {
    forgetFound();
}

/// Finds the desktop entry for `app_id`, or null. The caller owns the
/// returned reference.
pub fn find(app_id: []const u8) ?*gio.AppInfo {
    if (app_id.len == 0) return null;
    if (watcher == null) {
        watcher = gio.AppInfoMonitor.get();
        _ = gio.AppInfoMonitor.signals.changed.connect(watcher.?, ?*anyopaque, &onAppsChanged, null, .{});
    }
    if (found.get(app_id)) |known| {
        const info = known orelse return null;
        _ = info.as(gobject.Object).ref();
        return info;
    }
    const info = lookUp(app_id);
    if (found.count() >= most_remembered) forgetFound();
    const a = std.heap.c_allocator;
    const key = a.dupe(u8, app_id) catch return info;
    found.put(a, key, info) catch {
        a.free(key);
        return info;
    };
    if (info) |i| _ = i.as(gobject.Object).ref();
    return info;
}

test "an answer is remembered, a missing program too" {
    forgetFound();
    try std.testing.expect(find("dkde-no-such-program") == null);
    try std.testing.expectEqual(@as(u32, 1), found.count());
    try std.testing.expect(find("dkde-no-such-program") == null);
    try std.testing.expectEqual(@as(u32, 1), found.count());
    forgetFound();
}

fn lookUp(app_id: []const u8) ?*gio.AppInfo {
    const all = gio.AppInfo.getAll();
    defer freeList(all);
    var loose: ?*gio.AppInfo = null;
    var by_prefix: ?*gio.AppInfo = null;
    var prefix_len: usize = 0;
    var node: ?*glib.List = all;
    while (node) |n| : (node = n.f_next) {
        const info: *gio.AppInfo = @ptrCast(@alignCast(n.f_data orelse continue));
        const id = std.mem.span(info.getId() orelse continue);
        const desktop: *giounix.DesktopAppInfo = @ptrCast(info);
        const wm_class = if (desktop.getStartupWmClass()) |c| std.mem.span(c) else null;
        if (matches(id, wm_class, app_id)) return @ptrCast(info.as(gobject.Object).ref());
        if (loose == null) {
            const exec = if (info.getCommandline()) |c| execName(std.mem.span(c)) else null;
            if (matchesLoosely(id, exec, app_id)) loose = info;
        }
        const len = prefixLength(id, app_id);
        if (len > prefix_len) {
            prefix_len = len;
            by_prefix = info;
        }
    }
    if (loose) |info| return @ptrCast(info.as(gobject.Object).ref());
    if (by_prefix) |info| return @ptrCast(info.as(gobject.Object).ref());
    return null;
}

/// Frees a list from `gio.AppInfo.getAll` and the references it holds.
fn freeList(list: *glib.List) void {
    var node: ?*glib.List = list;
    while (node) |n| : (node = n.f_next) {
        if (n.f_data) |d| @as(*gobject.Object, @ptrCast(@alignCast(d))).unref();
    }
    list.free();
}

test "Snap entries and command names match loosely" {
    try std.testing.expect(matchesLoosely("firefox_firefox.desktop", null, "firefox"));
    try std.testing.expect(matchesLoosely("thunderbird_thunderbird.desktop", null, "Thunderbird"));
    try std.testing.expect(matchesLoosely("prismlauncher-alpo_prismlauncher.desktop", null, "prismlauncher"));
    try std.testing.expect(matchesLoosely("x.desktop", "inkscape", "inkscape"));
    try std.testing.expect(!matchesLoosely("x.desktop", null, "x_y"));
    try std.testing.expect(!matchesLoosely("firefox_firefox.desktop", null, ""));
    try std.testing.expectEqualStrings("firefox", execName("/snap/bin/firefox %u"));
    try std.testing.expectEqualStrings("My App.AppImage", execName("\"/home/u/My App.AppImage\" %U"));
}

test "matches by desktop id, ignoring case and suffix" {
    try std.testing.expect(matches("org.gnome.Nautilus.desktop", null, "org.gnome.Nautilus"));
    try std.testing.expect(matches("firefox.desktop", null, "Firefox"));
    try std.testing.expect(!matches("firefox.desktop", null, "firefox-esr"));
}

test "matches by StartupWMClass" {
    try std.testing.expect(matches("code.desktop", "Code", "code"));
    try std.testing.expect(matches("x.desktop", "Some-Class", "some-class"));
}

test "empty app_id never matches" {
    try std.testing.expect(!matches("a.desktop", "", ""));
}

/// Starts `argv` detached, searching `PATH`. Logs failures.
pub fn spawn(allocator: std.mem.Allocator, argv: []const []const u8) void {
    spawnIn(allocator, argv, null);
}

/// Our stderr is a dkde log, and a program started from here would write into it: a browser's
/// messages hold the addresses it visits. Around starting a program that is not dkde's,
/// its output goes nowhere.
pub const Hush = struct {
    saved: [2]c_int,

    pub fn begin() Hush {
        var self: Hush = .{ .saved = .{ -1, -1 } };
        const sink = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
        if (sink < 0) return self;
        defer _ = std.c.close(sink);
        for (&self.saved, [_]c_int{ 1, 2 }) |*saved, fd| {
            saved.* = fcntl(fd, f_dupfd_cloexec, @as(c_int, 10));
            if (saved.* >= 0) _ = std.c.dup2(sink, fd);
        }
        return self;
    }

    pub fn end(self: Hush) void {
        for (self.saved, [_]c_int{ 1, 2 }) |saved, fd| {
            if (saved < 0) continue;
            _ = std.c.dup2(saved, fd);
            _ = std.c.close(saved);
        }
    }
};

extern fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
const f_dupfd_cloexec = 1030;

/// dkde's own programs write their own logs. dkde-run is not one of them: it becomes another program.
pub fn isOurs(program: []const u8) bool {
    const name = std.fs.path.basename(program);
    return std.mem.startsWith(u8, name, "dkde-") and !std.mem.eql(u8, name, "dkde-run");
}

/// Opens `uri` with its usual program, which does not get our log as its output.
pub fn openUri(uri: [*:0]const u8) void {
    var err: ?*glib.Error = null;
    const hush = Hush.begin();
    const started = gio.AppInfo.launchDefaultForUri(uri, null, &err);
    hush.end();
    if (started == 0) {
        if (err) |e| {
            // The address is not logged: it may hold what the user was looking at.
            std.log.warn("cannot open a link: {s}", .{e.f_message orelse "unknown error"});
            e.free();
        }
    }
}

test "nothing to start is not started" {
    try std.testing.expect(!trySpawn(std.testing.allocator, &.{}, null));
}

test "only dkde's programs keep our log" {
    try std.testing.expect(isOurs("/usr/bin/dkde-files"));
    try std.testing.expect(!isOurs("firefox"));
    try std.testing.expect(!isOurs("/usr/bin/dkde-run"));
    try std.testing.expect(!isOurs("/opt/x-dkde-y"));
}

/// Like `spawn`, with `cwd` as the working directory.
pub fn spawnIn(allocator: std.mem.Allocator, argv: []const []const u8, cwd: ?[]const u8) void {
    _ = trySpawn(allocator, argv, cwd);
}

/// `spawnIn`, saying whether the program could be started.
pub fn trySpawn(allocator: std.mem.Allocator, argv: []const []const u8, cwd: ?[]const u8) bool {
    if (argv.len == 0) return false;
    // dkde binaries sit next to each other; this also covers uninstalled builds.
    const sibling = siblingBinary(allocator, argv[0]);
    defer if (sibling) |path| allocator.free(path);

    const z = allocator.alloc(?[*:0]u8, argv.len + 1) catch return false;
    defer allocator.free(z);
    var made: usize = 0;
    defer for (z[0..made]) |p| allocator.free(std.mem.span(p.?));
    for (argv, 0..) |arg, i| {
        const copy = allocator.dupeSentinel(u8, if (i == 0) sibling orelse arg else arg, 0) catch return false;
        z[i] = copy.ptr;
        made += 1;
    }
    z[argv.len] = null;

    const cwd_z: ?[:0]u8 = if (cwd) |c| allocator.dupeSentinel(u8, c, 0) catch return false else null;
    defer if (cwd_z) |c| allocator.free(c);
    var err: ?*glib.Error = null;
    const hush: ?Hush = if (isOurs(argv[0])) null else .begin();
    const started = glib.spawnAsync(if (cwd_z) |c| c.ptr else null, @ptrCast(z.ptr), null, .{ .search_path = true }, null, null, null, &err);
    if (hush) |h| h.end();
    if (started == 0) {
        if (err) |e| {
            std.log.warn("cannot start {s}: {s}", .{ argv[0], e.f_message orelse "unknown error" });
            e.free();
        }
        return false;
    }
    return true;
}

/// Opens another window of an app that may be running. A program that keeps to one instance only
/// raises its window when launched again; its `new-window` desktop action asks for a new one.
pub fn launchNewWindow(allocator: std.mem.Allocator, info: *gio.AppInfo) void {
    const desktop: *giounix.DesktopAppInfo = @ptrCast(info);
    const actions: [*]const ?[*:0]const u8 = @ptrCast(desktop.listActions()); // Null-terminated.
    var i: usize = 0;
    while (actions[i]) |name| : (i += 1) {
        if (!std.mem.eql(u8, std.mem.span(name), "new-window")) continue;
        const hush: ?Hush = if (isOurs(std.mem.span(info.getExecutable()))) null else .begin();
        desktop.launchAction("new-window", null);
        if (hush) |h| h.end();
        return;
    }
    launch(allocator, info);
}

/// Launches a desktop entry. `Terminal=true` entries run inside `dkde-term`
/// (SPEC.md 5.2); GIO would pick its own terminal emulator.
pub fn launch(allocator: std.mem.Allocator, info: *gio.AppInfo) void {
    const desktop: *giounix.DesktopAppInfo = @ptrCast(info);
    if (desktop.getBoolean("Terminal") != 0) {
        if (launchInTerminal(allocator, info)) return;
    }
    var err: ?*glib.Error = null;
    const hush: ?Hush = if (isOurs(std.mem.span(info.getExecutable()))) null else .begin();
    const started = info.launch(null, null, &err);
    if (hush) |h| h.end();
    if (started == 0) {
        if (err) |e| {
            std.log.warn("cannot launch {s}: {s}", .{ info.getName(), e.f_message orelse "unknown error" });
            e.free();
        }
    }
}

fn launchInTerminal(allocator: std.mem.Allocator, info: *gio.AppInfo) bool {
    const commandline = info.getCommandline() orelse return false;
    var argc: c_int = 0;
    var argv: [*:null]?[*:0]u8 = undefined;
    if (glib.shellParseArgv(commandline, &argc, &argv, null) == 0) return false;
    defer glib.strfreev(argv);

    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(allocator);
    const terminal = defaultTerminal(allocator);
    defer if (terminal) |t| allocator.free(t);
    out.appendSlice(allocator, &.{ terminal orelse "dkde-term", "-e" }) catch return false;
    var made: std.ArrayList([]u8) = .empty;
    defer {
        for (made.items) |m| allocator.free(m);
        made.deinit(allocator);
    }
    for (argv[0..@intCast(argc)]) |arg| {
        const a = (expandCodes(allocator, std.mem.span(arg.?)) catch return false) orelse continue;
        made.append(allocator, a) catch {
            allocator.free(a);
            return false;
        };
        out.append(allocator, a) catch return false;
    }
    // The folder the entry wants to run in.
    const desktop: *giounix.DesktopAppInfo = @ptrCast(info);
    const path = desktop.getString("Path");
    defer if (path) |p| glib.free(p);
    const folder: ?[]const u8 = if (path) |p| (if (p[0] != 0) std.mem.span(p) else null) else null;
    spawnIn(allocator, out.items, folder);
    return true;
}

/// One argument of an Exec line with its field codes worked out, there being no
/// files to put in: "%%" is a percent sign, every other code is nothing. Null
/// for an argument that was only a code.
fn expandCodes(allocator: std.mem.Allocator, arg: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var coded = false;
    var i: usize = 0;
    while (i < arg.len) : (i += 1) {
        if (arg[i] == '%' and i + 1 < arg.len) {
            i += 1;
            if (arg[i] == '%') try out.append(allocator, '%') else coded = true;
            continue;
        }
        try out.append(allocator, arg[i]);
    }
    if (out.items.len == 0 and coded) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

test "field codes in a command line" {
    const a = std.testing.allocator;
    const cases = [_]struct { in: []const u8, out: ?[]const u8 }{
        .{ .in = "%U", .out = null },
        .{ .in = "%%", .out = "%" },
        .{ .in = "--file=%f", .out = "--file=" },
        .{ .in = "100%%", .out = "100%" },
        .{ .in = "plain", .out = "plain" },
        .{ .in = "", .out = "" },
    };
    for (cases) |c| {
        const got = try expandCodes(a, c.in);
        defer if (got) |g| a.free(g);
        if (c.out) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expect(got == null);
    }
}

/// The executable of the terminal chosen in Settings (`[default-apps]
/// terminal` in dkde.toml), or null for dkde-term.
fn defaultTerminal(allocator: std.mem.Allocator) ?[]u8 {
    var cfg = config_mod.Config.load(allocator, "dkde.toml") catch return null;
    defer cfg.deinit();
    const id = cfg.getString(allocator, "default-apps", "terminal", "") catch return null;
    defer allocator.free(id);
    if (id.len == 0) return null;
    const idz = allocator.dupeSentinel(u8, id, 0) catch return null;
    defer allocator.free(idz);
    const info = giounix.DesktopAppInfo.new(idz) orelse return null;
    defer info.as(gobject.Object).unref();
    const exe = info.as(gio.AppInfo).getExecutable();
    return allocator.dupe(u8, std.mem.span(exe)) catch null;
}

/// Path of `name` in the directory of the running executable, if it exists.
fn siblingBinary(allocator: std.mem.Allocator, name: []const u8) ?[:0]u8 {
    if (!std.mem.startsWith(u8, name, "dkde-")) return null;
    const exe = glib.fileReadLink("/proc/self/exe", null) orelse return null;
    defer glib.free(exe);
    const dir = glib.pathGetDirname(exe);
    defer glib.free(dir);
    const path = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ std.mem.span(dir), name }, 0) catch return null;
    if (glib.fileTest(path, .{ .is_executable = true }) == 0) {
        allocator.free(path);
        return null;
    }
    return path;
}

/// The command to run program `name` (e.g. "dkde-hex") as the same build as
/// the running one: its absolute path when it sits next to this executable
/// (which also works when the tree is not in PATH, as `env` and `sudo` look
/// names up in PATH), else the bare name. Owned by the caller.
pub fn programCommand(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    if (siblingBinary(allocator, name)) |path| {
        defer allocator.free(path);
        return allocator.dupe(u8, path);
    }
    return allocator.dupe(u8, name);
}

/// The command line of a desktop entry as separate arguments, with the
/// `%U`-style field codes dropped. Each argument is owned by the caller
/// (free with `freeArgv`).
pub fn commandArgv(allocator: std.mem.Allocator, info: *gio.AppInfo) ?[][]u8 {
    const commandline = info.getCommandline() orelse return null;
    var argc: c_int = 0;
    var argv: [*:null]?[*:0]u8 = undefined;
    if (glib.shellParseArgv(commandline, &argc, &argv, null) == 0) return null;
    defer glib.strfreev(argv);

    // The return type is optional, so an errdefer would never run: the arguments made so far are freed here
    // when a later one fails (and the list itself, whose capacity is larger than its length).
    var out: std.ArrayList([]u8) = .empty;
    var done = false;
    defer if (!done) {
        for (out.items) |a| allocator.free(a);
        out.deinit(allocator);
    };
    for (argv[0..@intCast(argc)]) |arg| {
        const copy = (expandCodes(allocator, std.mem.span(arg.?)) catch return null) orelse continue;
        out.append(allocator, copy) catch {
            allocator.free(copy);
            return null;
        };
    }
    const owned = out.toOwnedSlice(allocator) catch return null;
    done = true;
    return owned;
}

pub fn freeArgv(allocator: std.mem.Allocator, argv: [][]u8) void {
    for (argv) |a| allocator.free(a);
    allocator.free(argv);
}

/// `env VAR=value ...` for the variables a root GUI app needs to find the
/// user's display (sudo clears the environment).
pub fn displayEnvArgs(allocator: std.mem.Allocator, out: *std.ArrayList([]u8)) !void {
    try out.append(allocator, try allocator.dupe(u8, "env"));
    const names = [_][:0]const u8{ "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR", "DISPLAY", "GDK_BACKEND", "XAUTHORITY", "DKDE_DATA_DIR" };
    for (names) |name| {
        const value = glib.getenv(name) orelse continue;
        try out.append(allocator, try std.fmt.allocPrint(allocator, "{s}={s}", .{ name, std.mem.span(value) }));
    }
}
