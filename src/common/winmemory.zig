// SPDX-License-Identifier: GPL-2.0-or-later
//! Window sizes. A width, height or maximized in the user's own config is the
//! size to start at; otherwise a window opens as it was last left, which is
//! kept in $XDG_STATE_HOME/dkde/window-APP. The programs never write a size to
//! a config. dkde.toml [window-memory] turns the remembering off, for all or
//! for one app.
const std = @import("std");
const config_mod = @import("config.zig");
const fsio = @import("fsio.zig");
const paths = @import("paths.zig");

const Config = config_mod.Config;
const log = std.log.scoped(.winmemory);

/// The apps that remember their window. The name is the key in dkde.toml.
pub const App = enum { edit, hex, tasks, term, view };

pub const Window = struct { width: i32, height: i32, maximized: bool = false };

/// What was last left; a null was never recorded.
const Remembered = struct { width: ?i32 = null, height: ?i32 = null, maximized: ?bool = null };

/// The window to open: `group` of the app's `config`, `fallback` where neither
/// it nor the memory says.
pub fn load(config: *const Config, group: [:0]const u8, app: App, fallback: Window) Window {
    const a = config.allocator;
    const path = statePath(a, app) orelse return resolve(config, group, .{}, fallback);
    defer a.free(path);
    return resolve(config, group, if (enabled(a, app)) read(a, path) else .{}, fallback);
}

/// Records how a window was left. Leave the size null where it says nothing
/// about the next start (the window is maximized, or a pane widens it). With
/// the remembering off, what was recorded is removed.
pub fn save(a: std.mem.Allocator, app: App, width: ?i32, height: ?i32, maximized: ?bool) void {
    const path = statePath(a, app) orelse return;
    defer a.free(path);
    if (!enabled(a, app)) {
        std.Io.Dir.cwd().deleteFile(fsio.io(), path) catch {};
        return;
    }
    write(a, path, .{ .width = width, .height = height, .maximized = maximized });
}

fn statePath(a: std.mem.Allocator, app: App) ?[:0]u8 {
    var buf: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "window-{s}", .{@tagName(app)}) catch return null;
    return paths.userStateFile(a, name) catch null;
}

fn enabled(a: std.mem.Allocator, app: App) bool {
    var shared = Config.load(a, "dkde.toml") catch return true;
    defer shared.deinit();
    return allows(&shared, app);
}

fn allows(shared: *const Config, app: App) bool {
    return shared.getBool("window-memory", "enabled", true) and shared.getBool("window-memory", @tagName(app), true);
}

fn resolve(config: *const Config, group: [:0]const u8, last: Remembered, fallback: Window) Window {
    return .{
        .width = if (last.width != null and !config.userSets(group, "width")) last.width.? else config.getInt(group, "width", fallback.width),
        .height = if (last.height != null and !config.userSets(group, "height")) last.height.? else config.getInt(group, "height", fallback.height),
        .maximized = if (last.maximized != null and !config.userSets(group, "maximized")) last.maximized.? else config.getBool(group, "maximized", fallback.maximized),
    };
}

fn read(a: std.mem.Allocator, path: []const u8) Remembered {
    const text = (fsio.readFile(a, path, 256) catch return .{}) orelse return .{};
    defer a.free(text);
    var out: Remembered = .{};
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '=');
        const key = parts.first();
        const value = std.fmt.parseInt(i32, parts.rest(), 10) catch continue;
        if (std.mem.eql(u8, key, "width") and value > 0) out.width = value;
        if (std.mem.eql(u8, key, "height") and value > 0) out.height = value;
        if (std.mem.eql(u8, key, "maximized")) out.maximized = value != 0;
    }
    return out;
}

/// Lays `new` over what is recorded; the file is written only if that differs.
fn write(a: std.mem.Allocator, path: []const u8, new: Remembered) void {
    const old = read(a, path);
    const merged: Remembered = .{
        .width = new.width orelse old.width,
        .height = new.height orelse old.height,
        .maximized = new.maximized orelse old.maximized,
    };
    if (std.meta.eql(old, merged)) return;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    if (merged.width) |v| text.print(a, "width={d}\n", .{v}) catch return;
    if (merged.height) |v| text.print(a, "height={d}\n", .{v}) catch return;
    if (merged.maximized) |v| text.print(a, "maximized={d}\n", .{@intFromBool(v)}) catch return;
    if (std.fs.path.dirname(path)) |dir| fsio.makePath(dir) catch {};
    fsio.writeFileAtomic(path, text.items) catch |e| log.warn("cannot save {s}: {s}", .{ path, @errorName(e) });
}

test "the user's config wins over the memory, which wins over the default" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(fsio.io(), &buf)];
    const user = try std.fmt.allocPrintSentinel(a, "{s}/user.toml", .{dir}, 0);
    defer a.free(user);
    const state = try std.fmt.allocPrint(a, "{s}/window-edit", .{dir});
    defer a.free(state);
    try fsio.writeFileAtomic(user, "[edit]\nwidth = 700\n[window-memory]\nhex = false\n");
    var config = try Config.load(a, "user.toml");
    defer config.deinit();
    config.user_path_override = user;
    try config.reload();

    const fallback: Window = .{ .width = 900, .height = 640 };
    try std.testing.expectEqual(Window{ .width = 700, .height = 640 }, resolve(&config, "edit", read(a, state), fallback));
    write(a, state, .{ .width = 1000, .height = 800, .maximized = true });
    try std.testing.expectEqual(Window{ .width = 700, .height = 800, .maximized = true }, resolve(&config, "edit", read(a, state), fallback));

    // A maximized close keeps the size; saying the same again writes nothing.
    const first = try tmp.dir.statFile(fsio.io(), "window-edit", .{});
    write(a, state, .{ .maximized = true });
    try std.testing.expectEqual(first.inode, (try tmp.dir.statFile(fsio.io(), "window-edit", .{})).inode);
    try std.testing.expectEqual(@as(?i32, 1000), read(a, state).width);

    try std.testing.expect(!allows(&config, .hex));
    try std.testing.expect(allows(&config, .edit));
}
