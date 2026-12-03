// SPDX-License-Identifier: GPL-2.0-or-later
//! The Flatpak provider. It reads `flatpak`'s tab-separated output (`--columns`), so it needs no libflatpak.
//! Remotes are named in store.toml (`[flatpak] repositories = ["flathub"]`; the default is flathub). A
//! change needs no sudo: flatpak asks polkit itself for a system-wide install, and dkde's polkit agent answers.

const std = @import("std");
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

fn remoteOf(repositories: []const []const u8) []const u8 {
    return if (repositories.len > 0) repositories[0] else "flathub";
}

fn steps(a: std.mem.Allocator, repositories: []const []const u8) std.mem.Allocator.Error![]const backend.Step {
    const remote = remoteOf(repositories);
    var out: std.ArrayList(backend.Step) = .empty;
    const listing = try a.dupe([]const u8, &.{ "flatpak", "remote-ls", "--app", "--columns=application,name,description,version,installed-size", remote });
    try out.append(a, .{ .argv = listing, .parse = parseAvailable });
    try out.append(a, .{ .argv = &.{ "flatpak", "list", "--app", "--columns=application,name,version" }, .parse = parseInstalled });
    const updates = try a.dupe([]const u8, &.{ "flatpak", "remote-ls", "--updates", "--app", "--columns=application", remote });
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
    return @intFromFloat(n * k);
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
        .install => &.{ "flatpak", "install", "-y", "--noninteractive", remoteOf(repositories), id },
        .remove => &.{ "flatpak", "uninstall", "-y", "--noninteractive", id },
        .upgrade_all => &.{ "flatpak", "update", "-y", "--noninteractive" },
    };
    return .{ .argv = try a.dupe([]const u8, argv), .needs_root = false };
}

test "sizes" {
    try std.testing.expectEqual(@as(u64, 1_100_000), parseSize("1.1 GB"));
    try std.testing.expectEqual(@as(u64, 12_300), parseSize("12.3\u{a0}MB"));
    try std.testing.expectEqual(@as(u64, 0), parseSize(""));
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
    try std.testing.expectEqualStrings("flathub", add.argv[4]);
    const s = try steps(a, &.{"other"});
    try std.testing.expectEqualStrings("other", s[0].argv[s[0].argv.len - 1]);
}
