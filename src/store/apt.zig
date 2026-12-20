// SPDX-License-Identifier: GPL-2.0-or-later
//! The apt provider (Debian, Ubuntu and their relatives). Reads need no root: `apt-cache dumpavail` gives the
//! candidate version of every package (cut down to one line each by awk), `dpkg-query` what is installed,
//! `apt-get -s` what an upgrade would change, and the distribution's DEP-11 (AppStream) files which
//! packages are apps.

const std = @import("std");
const common = @import("common");
const backend = @import("backend.zig");
const apk = @import("apk.zig");

pub const provider: backend.Provider = .{
    .source = .apt,
    .name = "apt",
    .available = available,
    .steps = steps,
    .finish = finish,
    .change = change,
    .removal_preview = removalPreview,
};

fn available() bool {
    return common.proc.hasProgram("apt-get") and common.proc.hasProgram("apt-cache") and common.proc.hasProgram("dpkg-query");
}

/// One line per package: name, version, installed size (kB), section, homepage, description.
const list_script =
    \\apt-cache dumpavail | awk '
    \\function out() { if (p != "") printf "%s\t%s\t%s\t%s\t%s\t%s\n", p, v, s, c, h, d; p = v = s = c = h = d = "" }
    \\function val() { x = substr($0, index($0, ":") + 2); gsub(/\t/, " ", x); return x }
    \\/^$/ { out(); next }
    \\/^Package:/ { p = val() }
    \\/^Version:/ { v = val() }
    \\/^Installed-Size:/ { s = val() }
    \\/^Section:/ { c = val() }
    \\/^Homepage:/ { h = val() }
    \\/^Description(-en)?:/ { d = val() }
    \\END { out() }'
;

const catalog_script =
    \\for d in /var/lib/swcatalog/yaml /var/cache/swcatalog/yaml /var/lib/app-info/yaml; do
    \\  set -- "$d"/*.yml.gz
    \\  [ -e "$1" ] && exec zcat -- "$@"
    \\done
    \\exit 1
;

fn steps(_: std.mem.Allocator, _: []const []const u8) std.mem.Allocator.Error![]const backend.Step {
    return &.{
        .{ .argv = &.{ "env", "LC_ALL=C.UTF-8", "sh", "-c", list_script }, .parse = parseAvailable },
        .{ .argv = &.{ "dpkg-query", "-W", "-f=${Package}\\t${Version}\\t${db:Status-Abbrev}\\n" }, .parse = parseInstalled },
        .{ .argv = &.{ "env", "LC_ALL=C", "apt-get", "-s", "--with-new-pkgs", "upgrade" }, .parse = parseUpgradable, .optional = true },
        .{ .argv = &.{ "sh", "-c", catalog_script }, .parse = parseCatalog, .optional = true },
    };
}

/// Without the catalog, the sections that mostly hold programs people start.
fn looksLikeApp(name: []const u8, section: []const u8) bool {
    if (std.mem.startsWith(u8, name, "lib") and !std.mem.startsWith(u8, name, "libreoffice")) return false;
    for ([_][]const u8{ "-dev", "-doc", "-data", "-common", "-dbg", "-dbgsym" }) |s| if (std.mem.endsWith(u8, name, s)) return false;
    const last = if (std.mem.lastIndexOfScalar(u8, section, '/')) |i| section[i + 1 ..] else section;
    for ([_][]const u8{ "editors", "games", "graphics", "sound", "video", "web", "mail" }) |s| if (std.mem.eql(u8, last, s)) return true;
    return false;
}

fn parseAvailable(b: *backend.Builder, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const name = f.next() orelse continue;
        if (name.len == 0) continue;
        const version = f.next() orelse continue;
        const size = f.next() orelse continue;
        const section = f.next() orelse continue;
        const homepage = f.next() orelse continue;
        const summary = f.rest();
        b.add(.{
            .id = b.dupe(name),
            .name = b.dupe(name),
            .summary = b.dupe(summary),
            .source = .apt,
            .category = apk.guessCategory(name, summary),
            .version = b.dupe(version),
            .homepage = b.dupe(homepage),
            .size_kb = std.fmt.parseInt(u64, size, 10) catch 0,
            .is_app = looksLikeApp(name, section),
        });
    }
}

fn parseInstalled(b: *backend.Builder, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, '\t');
        const name = f.next() orelse continue;
        const version = f.next() orelse continue;
        const state = f.next() orelse continue;
        // Second letter: the package's state now ("i" installed; "c" only its settings are left).
        if (state.len < 2 or state[1] != 'i') continue;
        if (b.find(.apt, name)) |app| {
            app.installed = true;
        } else {
            b.add(.{ .id = b.dupe(name), .name = b.dupe(name), .summary = "", .source = .apt, .category = .other, .version = b.dupe(version), .installed = true, .is_app = false });
        }
    }
}

/// "Inst name [old] (new origin [arch])"; one without "[old]" is a new package the upgrade pulls in.
fn parseUpgradable(b: *backend.Builder, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, words.next() orelse continue, "Inst")) continue;
        var name = words.next() orelse continue;
        const old = words.next() orelse continue;
        if (old[0] != '[') continue;
        if (std.mem.indexOfScalar(u8, name, ':')) |i| name = name[0..i];
        if (b.find(.apt, name)) |app| app.update_available = true;
    }
}

const Entry = struct {
    desktop: bool = false,
    package: []const u8 = "",
    name: []const u8 = "",
    summary: []const u8 = "",
    icon: []const u8 = "",
    category: ?backend.Category = null,
};

fn unquoted(text: []const u8) []const u8 {
    const t = std.mem.trim(u8, text, " \r");
    if (t.len >= 2 and (t[0] == '\'' or t[0] == '"') and t[t.len - 1] == t[0]) return t[1 .. t.len - 1];
    return t;
}

fn commit(b: *backend.Builder, e: Entry) void {
    if (!e.desktop or e.package.len == 0) return;
    const app = b.find(.apt, e.package) orelse return;
    // A package with several entries (a suite) keeps the first one's.
    if (app.in_catalog) return;
    app.in_catalog = true;
    if (e.name.len > 0) app.name = b.dupe(e.name);
    if (e.summary.len > 0) app.summary = b.dupe(e.summary);
    if (e.icon.len > 0) app.icon = b.dupe(e.icon);
    if (e.category) |c| app.category = c;
}

/// DEP-11: YAML documents split by "---". Only the few keys used here are read.
fn parseCatalog(b: *backend.Builder, text: []const u8) void {
    var e: Entry = .{};
    var key: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "---")) {
            commit(b, e);
            e = .{};
            key = "";
            continue;
        }
        if (line.len == 0) continue;
        if (line[0] != ' ' and line[0] != '-') {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            key = line[0..colon];
            const value = unquoted(line[colon + 1 ..]);
            if (std.mem.eql(u8, key, "Type")) e.desktop = std.mem.eql(u8, value, "desktop-application");
            if (std.mem.eql(u8, key, "Package")) e.package = value;
        } else if (std.mem.startsWith(u8, line, "  C:") and (std.mem.eql(u8, key, "Name") or std.mem.eql(u8, key, "Summary"))) {
            const value = unquoted(line[4..]);
            if (key[0] == 'N') e.name = value else e.summary = value;
        } else if (std.mem.eql(u8, key, "Categories") and std.mem.startsWith(u8, line, "- ")) {
            if (e.category == null) e.category = apk.categoryOf(&.{unquoted(line[2..])});
        } else if (std.mem.eql(u8, key, "Icon") and std.mem.startsWith(u8, line, "  stock:")) {
            e.icon = unquoted(line[8..]);
        }
    }
    commit(b, e);
    b.have_catalog = true;
}

fn finish(b: *backend.Builder) void {
    var found = false;
    for (b.apps.items) |a| if (a.source == .apt and a.in_catalog) {
        found = true;
        break;
    };
    if (!found) return;
    for (b.apps.items) |*a| if (a.source == .apt) {
        a.is_app = a.in_catalog;
    };
}

/// Keeps the maintainer's question about a changed configuration file from stopping a run with no terminal,
/// and waits for the system's own updater to let go of the lock.
const options = [_][]const u8{ "-o", "Dpkg::Options::=--force-confdef", "-o", "Dpkg::Options::=--force-confold", "-o", "DPkg::Lock::Timeout=120" };

fn change(a: std.mem.Allocator, _: []const []const u8, action: backend.Action, id: []const u8) std.mem.Allocator.Error!backend.Change {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "env", "DEBIAN_FRONTEND=noninteractive" });
    // Update all reads the repositories first: the cached list may be days old.
    if (action == .upgrade_all) try argv.appendSlice(a, &.{ "sh", "-c", "apt-get update && exec apt-get \"$@\"", "sh" }) else try argv.append(a, "apt-get");
    try argv.appendSlice(a, &options);
    try argv.append(a, "-y");
    switch (action) {
        // Installing or updating never takes another package away.
        .install => try argv.appendSlice(a, &.{ "--no-remove", "install", "--", id }),
        .upgrade => try argv.appendSlice(a, &.{ "--no-remove", "install", "--only-upgrade", "--", id }),
        .upgrade_all => try argv.appendSlice(a, &.{ "--no-remove", "--with-new-pkgs", "upgrade" }),
        .remove => try argv.appendSlice(a, &.{ "remove", "--", id }),
    }
    return .{ .argv = try argv.toOwnedSlice(a), .needs_root = true };
}

/// What `remove` would take, without doing it: "Remv name [version]" lines.
fn removalPreview(a: std.mem.Allocator, id: []const u8) std.mem.Allocator.Error![]const []const u8 {
    return a.dupe([]const u8, &.{ "env", "LC_ALL=C", "apt-get", "-s", "remove", "--", id });
}

test "packages, what is installed and what can be updated" {
    var b = backend.Builder.init(std.testing.allocator);
    defer b.deinit();
    parseAvailable(&b, "gimp\t3.0\t20000\tgraphics\thttps://gimp.org\tImage editor\nlibfoo\t1\t10\tlibs\t\tA library\nshort\n");
    parseInstalled(&b, "gimp\t2.10\tii \nold\t1\trc \nlocal\t1\tii \n");
    parseUpgradable(&b, "NOTE: simulation\nInst gimp [2.10] (3.0 Ubuntu:26.04 [amd64])\nInst libfoo (1 Ubuntu:26.04 [amd64])\nConf gimp (3.0)\n");
    const gimp = b.find(.apt, "gimp").?;
    try std.testing.expect(gimp.installed and gimp.update_available and gimp.is_app);
    try std.testing.expect(!b.find(.apt, "libfoo").?.update_available);
    try std.testing.expect(b.find(.apt, "old") == null);
    try std.testing.expect(b.find(.apt, "local").?.installed);
}

test "the catalog decides what is an app" {
    var b = backend.Builder.init(std.testing.allocator);
    defer b.deinit();
    parseAvailable(&b, "vlc\t3\t1\tvideo\t\tplayer\nsox\t1\t1\tsound\t\ttool\n");
    parseCatalog(&b,
        \\---
        \\File: DEP-11
        \\---
        \\Type: desktop-application
        \\ID: vlc.desktop
        \\Package: vlc
        \\Name:
        \\  C: VLC media player
        \\  de: VLC
        \\Summary:
        \\  C: 'Play: everything'
        \\Categories:
        \\- AudioVideo
        \\Icon:
        \\  cached:
        \\  - name: vlc_vlc.png
        \\  stock: vlc
        \\
    );
    finish(&b);
    const vlc = b.find(.apt, "vlc").?;
    try std.testing.expectEqualStrings("VLC media player", vlc.name);
    try std.testing.expectEqualStrings("Play: everything", vlc.summary);
    try std.testing.expectEqualStrings("vlc", vlc.icon);
    try std.testing.expectEqual(backend.Category.media, vlc.category);
    try std.testing.expect(vlc.is_app);
    try std.testing.expect(!b.find(.apt, "sox").?.is_app);
}

test "the commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]backend.Action{ .install, .upgrade, .remove, .upgrade_all }) |action| {
        const c = try change(a, &.{}, action, "x");
        try std.testing.expect(c.needs_root);
        var keeps = false;
        for (c.argv) |w| keeps = keeps or std.mem.eql(u8, w, "--no-remove");
        try std.testing.expectEqual(action != .remove, keeps);
        if (action != .upgrade_all) try std.testing.expectEqualStrings("--", c.argv[c.argv.len - 2]);
    }
}
