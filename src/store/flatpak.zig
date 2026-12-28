// SPDX-License-Identifier: GPL-2.0-or-later
//! The Flatpak provider. It reads `flatpak`'s tab-separated output (`--columns`), so it needs no libflatpak.
//! Remotes are named in store.toml (`[flatpak] repositories = ["flathub"]`; the default is flathub). A
//! change needs no sudo: flatpak asks polkit itself for a system-wide install, and dkde's polkit agent answers.

const std = @import("std");
const builtin = @import("builtin");
const glib = @import("glib2");
const common = @import("common");
const backend = @import("backend.zig");
const apk = @import("apk.zig");

const log = std.log.scoped(.store_flatpak);

pub const provider: backend.Provider = .{
    .source = .flatpak,
    .name = "flatpak",
    .available = available,
    .steps = steps,
    .finish = finish,
    .change = change,
};

fn available() bool {
    return common.proc.hasProgram("flatpak");
}

/// The remote named in store.toml, or flathub. A name flatpak could not have (it would be read as an option
/// of `remote-ls`, or reach outside the appstream folder) is not used.
fn remoteOf(repositories: []const []const u8) []const u8 {
    if (repositories.len == 0) return "flathub";
    const name = repositories[0];
    if (name.len == 0 or !std.ascii.isAlphanumeric(name[0])) return "flathub";
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) return "flathub";
    return name;
}

/// The remote the list is read from, kept for the icon lookup (its appstream data is under its name).
var remote_buf: [64]u8 = undefined;
var remote_len: usize = 0;

fn rememberRemote(remote: []const u8) void {
    remote_len = @min(remote.len, remote_buf.len);
    @memcpy(remote_buf[0..remote_len], remote[0..remote_len]);
}

/// Flatpak's appstream data for the remote (descriptions, and icons for apps that are not installed). It
/// is downloaded by `flatpak update --appstream`; until then there is none.
fn appstreamDir(buf: []u8) ?[]const u8 {
    const remote = if (remote_len > 0) remote_buf[0..remote_len] else "flathub";
    return std.fmt.bufPrint(buf, "/var/lib/flatpak/appstream/{s}/{s}/active", .{ remote, @tagName(builtin.cpu.arch) }) catch null;
}

pub fn hasAppstream() bool {
    var buf: [200:0]u8 = undefined;
    const dir = appstreamDir(&buf) orelse return true;
    buf[dir.len] = 0;
    return glib.fileTest(@ptrCast(&buf), .{ .is_dir = true }) != 0;
}

/// The remote's appstream.xml, once the remote has been read.
pub fn appstreamXml(buf: []u8) ?[]const u8 {
    var dir_buf: [200]u8 = undefined;
    const dir = appstreamDir(&dir_buf) orelse return null;
    return std.fmt.bufPrint(buf, "{s}/appstream.xml", .{dir}) catch null;
}

/// The path of the icon the remote's appstream data has for application `id`, when it has one.
pub fn iconFile(buf: []u8, id: []const u8, size: c_int) ?[:0]const u8 {
    var dir_buf: [200]u8 = undefined;
    const dir = appstreamDir(&dir_buf) orelse return null;
    const path = std.fmt.bufPrintSentinel(buf, "{s}/icons/{s}/{s}.png", .{ dir, if (size > 48) "128x128" else "64x64", id }, 0) catch return null;
    if (std.mem.indexOf(u8, id, "/") != null) return null;
    if (glib.fileTest(path.ptr, .{ .is_regular = true }) == 0) return null;
    return path;
}

fn steps(a: std.mem.Allocator, repositories: []const []const u8) std.mem.Allocator.Error![]const backend.Step {
    const remote = remoteOf(repositories);
    rememberRemote(remote);
    var out: std.ArrayList(backend.Step) = .empty;
    const listing = try a.dupe([]const u8, &.{ "env", "LC_ALL=C", "flatpak", "remote-ls", "--app", "--columns=application,name,description,version,installed-size", remote });
    try out.append(a, .{ .argv = listing, .parse = parseAvailable });
    try out.append(a, .{ .argv = &.{ "env", "LC_ALL=C", "flatpak", "list", "--app", "--columns=application,name,version" }, .parse = parseInstalled });
    const updates = try a.dupe([]const u8, &.{ "env", "LC_ALL=C", "flatpak", "remote-ls", "--updates", "--app", "--columns=application", remote });
    try out.append(a, .{ .argv = updates, .parse = parseUpdates, .optional = true });
    return out.toOwnedSlice(a);
}

fn finish(_: *backend.Builder) void {}

/// "12.3 MB" or "1.1 GB" (flatpak prints decimal units, sometimes with a no-break space) as kilobytes.
pub fn parseSize(text: []const u8) u64 {
    const t = std.mem.trim(u8, text, " \u{a0}");
    var i: usize = 0;
    while (i < t.len and (std.ascii.isDigit(t[i]) or t[i] == '.')) i += 1;
    const n = std.fmt.parseFloat(f64, t[0..i]) catch return 0;
    const unit = std.mem.trim(u8, t[i..], " \u{a0}");
    const k: f64 = if (std.mem.startsWith(u8, unit, "GB")) 1e6 else if (std.mem.startsWith(u8, unit, "MB")) 1e3 else if (std.mem.startsWith(u8, unit, "kB") or std.mem.startsWith(u8, unit, "KB")) 1 else if (std.mem.startsWith(u8, unit, "bytes")) 0.001 else return 0;
    const kb = n * k;
    if (!(kb >= 0) or kb > 1e15) return 0; // not a size (or not a number: inf, a very long string of digits)
    return @intFromFloat(kb);
}

fn field(it: *std.mem.SplitIterator(u8, .scalar)) []const u8 {
    return std.mem.trim(u8, it.next() orelse "", " \r");
}

fn parseAvailable(b: *backend.Builder, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const id = field(&f);
        if (id.len == 0) continue;
        const name = field(&f);
        const summary = field(&f);
        const version = field(&f);
        const size = field(&f);
        b.add(.{
            .id = b.dupe(id),
            .name = b.dupe(if (name.len > 0) name else id),
            .summary = b.dupe(summary),
            .source = .flatpak,
            .category = apk.guessCategory(name, summary),
            .version = b.dupe(version),
            .size_kb = parseSize(size),
            .in_catalog = true,
            .icon = b.dupe(id),
        });
    }
}

fn parseInstalled(b: *backend.Builder, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const id = field(&f);
        if (id.len == 0) continue;
        const name = field(&f);
        const version = field(&f);
        if (b.find(.flatpak, id)) |app| {
            app.installed = true;
        } else {
            // Installed from a remote this list does not read.
            b.add(.{ .id = b.dupe(id), .name = b.dupe(if (name.len > 0) name else id), .summary = "", .source = .flatpak, .category = .other, .version = b.dupe(version), .installed = true, .in_catalog = true, .icon = b.dupe(id) });
        }
    }
}

fn parseUpdates(b: *backend.Builder, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const id = std.mem.trim(u8, line, " \r\t");
        if (id.len == 0) continue;
        if (b.find(.flatpak, id)) |app| app.update_available = true;
    }
}

fn change(a: std.mem.Allocator, repositories: []const []const u8, action: backend.Action, id: []const u8) std.mem.Allocator.Error!backend.Change {
    const argv: []const []const u8 = switch (action) {
        .install => &.{ "flatpak", "install", "-y", "--", remoteOf(repositories), id },
        .remove => &.{ "flatpak", "uninstall", "-y", "--", id },
        .upgrade => &.{ "flatpak", "update", "-y", "--", id },
        .upgrade_all => &.{ "flatpak", "update", "-y" },
    };
    return .{ .argv = try a.dupe([]const u8, argv), .needs_root = false };
}

test "sizes" {
    try std.testing.expectEqual(@as(u64, 1_100_000), parseSize("1.1 GB"));
    try std.testing.expectEqual(@as(u64, 12_300), parseSize("12.3\u{a0}MB"));
    try std.testing.expectEqual(@as(u64, 0), parseSize(""));
}

test "a remote name that is not a name is not used" {
    try std.testing.expectEqualStrings("other", remoteOf(&.{"other"}));
    try std.testing.expectEqualStrings("flathub", remoteOf(&.{"--user"}));
    try std.testing.expectEqualStrings("flathub", remoteOf(&.{"../x"}));
    try std.testing.expectEqualStrings("flathub", remoteOf(&.{""}));
}

test "the lists" {
    var b = backend.Builder.init(std.testing.allocator);
    defer b.deinit();
    parseAvailable(&b, "ai.jan.Jan\tJan\tPrivate AI\t1.1\t1.1 GB\ncom.github.PintaProject.Pinta\tPinta\t\t\t90 MB\n\n");
    parseInstalled(&b, "com.github.PintaProject.Pinta\tPinta\t3.1.2\norg.x.Other\tOther\t1\n");
    parseUpdates(&b, "ai.jan.Jan\n");
    try std.testing.expectEqual(@as(usize, 3), b.apps.items.len);
    try std.testing.expect(b.find(.flatpak, "com.github.PintaProject.Pinta").?.installed);
    try std.testing.expect(b.find(.flatpak, "ai.jan.Jan").?.update_available);
    try std.testing.expect(b.find(.flatpak, "org.x.Other").?.installed);
    try std.testing.expect(b.find(.flatpak, "ai.jan.Jan").?.is_app);
    try std.testing.expectEqualStrings("Pinta", b.find(.flatpak, "com.github.PintaProject.Pinta").?.name);
}

test "commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const add = try change(a, &.{}, .install, "org.x.App");
    try std.testing.expect(!add.needs_root);
    try std.testing.expectEqualStrings("--", add.argv[3]);
    try std.testing.expectEqualStrings("flathub", add.argv[4]);
    try std.testing.expectEqualStrings("org.x.App", add.argv[5]);
    const s = try steps(a, &.{"other"});
    try std.testing.expectEqualStrings("other", s[0].argv[s[0].argv.len - 1]);
    // The reads run in the C locale: sizes ("12.3 MB") are parsed by their English units and decimal point.
    for (s) |step| {
        try std.testing.expectEqualStrings("env", step.argv[0]);
        try std.testing.expectEqualStrings("LC_ALL=C", step.argv[1]);
    }
}
