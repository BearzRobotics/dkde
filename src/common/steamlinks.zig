// SPDX-License-Identifier: GPL-2.0-or-later
//! Steam games in the Start menu when Steam is the Flatpak. Steam writes a shortcut for each game inside its own
//! sandbox, where no menu looks, and its command (`steam ...`) does not exist outside. A shortcut that runs the
//! game through Flatpak is made for each in the user's applications folder, and removed when Steam's goes.
//!
//! Only the game's number and name are taken from Steam's file; the command is ours.

const std = @import("std");
const glib = @import("glib2");

const app = "com.valvesoftware.Steam";
const prefix = "dkde-steam-";
/// The line that marks a file as ours to replace and remove.
const mark = "X-DKDE-Generated=steam\n";
const max_bytes = 64 * 1024;

pub const Game = struct { id: []const u8, name: []const u8 };

/// The game a Steam shortcut starts; null for any other file. The slices point into `text`.
pub fn parse(text: []const u8) ?Game {
    var id: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var in_entry = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.startsWith(u8, line, "[")) {
            in_entry = std.mem.eql(u8, line, "[Desktop Entry]");
            continue;
        }
        if (!in_entry) continue;
        if (name == null and std.mem.startsWith(u8, line, "Name=")) name = line["Name=".len..];
        const run = "Exec=steam steam://rungameid/";
        if (std.mem.startsWith(u8, line, run)) id = line[run.len..];
    }
    const n = id orelse return null;
    if (n.len == 0 or n.len > 20) return null;
    for (n) |ch| if (!std.ascii.isDigit(ch)) return null;
    return .{ .id = n, .name = name orelse return null };
}

/// The shortcut written for `game`. `icon` is a file, or a theme icon's name.
pub fn entry(a: std.mem.Allocator, game: Game, icon: []const u8) ![]u8 {
    return std.fmt.allocPrint(a,
        \\[Desktop Entry]
        \\Type=Application
        \\Name={s}
        \\Comment=Play this game on Steam
        \\Exec=flatpak run {s} steam://rungameid/{s}
        \\Icon={s}
        \\Categories=Game;
        \\StartupWMClass=steam_app_{s}
        \\
    ++ mark, .{ game.name, app, game.id, icon, game.id });
}

/// Where the Flatpak Steam keeps its shortcuts, or null without a home folder. Free the result.
pub fn sourceDir(a: std.mem.Allocator) ?[:0]u8 {
    return std.fmt.allocPrintSentinel(a, "{s}/.var/app/" ++ app ++ "/.local/share/applications", .{std.mem.span(glib.getHomeDir())}, 0) catch null;
}

const log = std.log.scoped(.startmenu);

/// Makes the user's applications folder match Steam's shortcuts. Failures are left for the next run.
pub fn sync(a: std.mem.Allocator) void {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    syncIn(arena.allocator()) catch {};
}

fn syncIn(a: std.mem.Allocator) !void {
    const source = sourceDir(a) orelse return;
    const dest = try std.fmt.allocPrintSentinel(a, "{s}/applications", .{std.mem.span(glib.getUserDataDir())}, 0);
    var wanted: std.StringHashMapUnmanaged(void) = .empty;

    if (glib.Dir.open(source.ptr, 0, null)) |dir| {
        defer dir.close();
        while (true) {
            const raw: ?[*:0]const u8 = @ptrCast(dir.readName());
            const file = std.mem.span(raw orelse break);
            if (!std.mem.endsWith(u8, file, ".desktop")) continue;
            const text = read(a, try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ source, file }, 0)) orelse continue;
            const game = parse(text) orelse continue;
            const out_name = try std.fmt.allocPrint(a, prefix ++ "{s}.desktop", .{game.id});
            try wanted.put(a, out_name, {});
            const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dest, out_name }, 0);
            const content = try entry(a, game, try iconFor(a, game.id));
            // Unchanged files are left alone: a write would make every menu read the programs again.
            if (read(a, path)) |old| if (std.mem.eql(u8, old, content)) continue;
            _ = glib.mkdirWithParents(dest.ptr, 0o700);
            if (glib.fileSetContents(path.ptr, content.ptr, @intCast(content.len), null) != 0)
                log.debug("Steam game {s}: wrote {s}", .{ game.id, path })
            else
                log.warn("Steam game {s}: cannot write {s}", .{ game.id, path });
        }
    }

    const out = glib.Dir.open(dest.ptr, 0, null) orelse return;
    defer out.close();
    while (true) {
        const raw: ?[*:0]const u8 = @ptrCast(out.readName());
        const file = std.mem.span(raw orelse break);
        if (!std.mem.startsWith(u8, file, prefix) or wanted.contains(file)) continue;
        const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dest, file }, 0);
        const old = read(a, path) orelse continue;
        if (std.mem.endsWith(u8, old, mark)) {
            log.debug("the game is gone: removing {s}", .{path});
            _ = glib.unlink(path.ptr);
        }
    }
}

/// The largest picture Steam saved for the game, else the icon's name.
fn iconFor(a: std.mem.Allocator, id: []const u8) ![]const u8 {
    const home = std.mem.span(glib.getHomeDir());
    for ([_][]const u8{ "256x256", "128x128", "96x96", "64x64", "48x48", "32x32" }) |size| {
        const path = try std.fmt.allocPrintSentinel(a, "{s}/.var/app/" ++ app ++ "/.local/share/icons/hicolor/{s}/apps/steam_icon_{s}.png", .{ home, size, id }, 0);
        if (glib.fileTest(path.ptr, .{ .exists = true }) != 0) return path;
    }
    return std.fmt.allocPrint(a, "steam_icon_{s}", .{id});
}

fn read(a: std.mem.Allocator, path: [:0]const u8) ?[]u8 {
    var data: [*]u8 = undefined;
    var len: usize = 0;
    if (glib.fileGetContents(path.ptr, @ptrCast(&data), &len, null) == 0) return null;
    defer glib.free(data);
    if (len > max_bytes) return null;
    return a.dupe(u8, data[0..len]) catch null;
}

test "a Steam shortcut is rewritten to run through Flatpak, and other files are left alone" {
    const a = std.testing.allocator;
    const steam = "[Desktop Entry]\nName=Fable Anniversary\nExec=steam steam://rungameid/288470\nIcon=steam_icon_288470\n";
    const game = parse(steam).?;
    try std.testing.expectEqualStrings("288470", game.id);
    const out = try entry(a, game, "steam_icon_288470");
    defer a.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\nExec=flatpak run com.valvesoftware.Steam steam://rungameid/288470\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, mark));
    try std.testing.expectEqual(@as(?Game, null), parse("[Desktop Entry]\nName=x\nExec=steam steam://rungameid/1;rm -rf ~\n"));
    try std.testing.expectEqual(@as(?Game, null), parse("[Desktop Entry]\nName=x\nExec=xterm\n"));
}
