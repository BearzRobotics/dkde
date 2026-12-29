// SPDX-License-Identifier: GPL-2.0-or-later
//! The apk provider (FenrirOS, Alpine, Chimera-like systems). Reads need no root: `apk query` prints JSON, and
//! `--repository URL --no-cache` reads a repository's index without the system's cache.
//!
//! What apk's index does not say is which packages are apps: it has no file lists, so a library that ships
//! a tool and depends on GTK looks like an app. The repository can say it: a `catalog.json` beside its
//! `Packages.adb` (made by whoever builds the repository, from the desktop entries in the packages) lists
//! the packages that are apps, with name, summary, categories and icon. With it the list is exact; without it
//! `looksLikeApp` guesses from the package's own data, and "Show everything" shows the rest.
//!
//! Catalog format: a JSON array of
//!   {"package": "firefox", "name": "Firefox", "summary": "Web browser", "categories": ["Network", "WebBrowser"], "icon": "firefox"}
//! (`categories` are the freedesktop.org main and additional categories of its desktop entry).

const std = @import("std");
const common = @import("common");
const backend = @import("backend.zig");
const licenses = @import("licenses.zig");

const log = std.log.scoped(.store_apk);

pub const provider: backend.Provider = .{
    .source = .apk,
    .name = "apk",
    .available = available,
    .steps = steps,
    .finish = finish,
    .change = change,
};

fn available() bool {
    return common.proc.hasProgram("apk");
}

/// The file name of the catalog beside a repository's index.
pub const catalog_name = "catalog.json";

fn repositoryArgs(a: std.mem.Allocator, argv: *std.ArrayList([]const u8), repositories: []const []const u8) !void {
    for (repositories) |r| {
        try argv.append(a, "--repository");
        try argv.append(a, r);
    }
}

/// How many catalogs the current read asked for (one per repository that has a Packages.adb address). Set by
/// `stepsFor`; a read happens one at a time (the store's LoadGate), so one value is enough.
var catalogs_expected: usize = 0;

fn steps(a: std.mem.Allocator, repositories: []const []const u8) std.mem.Allocator.Error![]const backend.Step {
    // With none given, the system's own list (/etc/apk/repositories) is where the catalogs are.
    return stepsFor(a, repositories, if (repositories.len > 0) repositories else systemRepositories(a));
}

/// `steps` with the repositories whose catalogs to read given explicitly (tests give their own list, not the host's).
fn stepsFor(a: std.mem.Allocator, repositories: []const []const u8, catalog_sources: []const []const u8) std.mem.Allocator.Error![]const backend.Step {
    var out: std.ArrayList(backend.Step) = .empty;

    // 1. Every package the repositories offer. `--no-cache`: a user may not write apk's cache.
    var available_argv: std.ArrayList([]const u8) = .empty;
    try available_argv.appendSlice(a, &.{ "apk", "--no-cache" });
    try repositoryArgs(a, &available_argv, repositories);
    try available_argv.appendSlice(a, &.{ "--available", "query", "--format", "json", "--fields", "name,version,description,url,license,installed-size,provides,depends", "*" });
    try out.append(a, .{ .argv = try available_argv.toOwnedSlice(a), .parse = parseAvailable });

    // 2. What is installed (the system's own database). `--installed` is needed: `apk query '*'` alone also matches
    // every package of the system's repositories (apk-tools 3.0.15: 7702 against the 1693 installed), and every one of
    // them would then be shown as installed.
    try out.append(a, .{ .argv = &.{ "apk", "query", "--installed", "--format", "json", "--fields", "name,version", "*" }, .parse = parseInstalled });

    // 3. What has a newer version in the repositories.
    var upgrade_argv: std.ArrayList([]const u8) = .empty;
    try upgrade_argv.appendSlice(a, &.{ "apk", "--no-cache" });
    try repositoryArgs(a, &upgrade_argv, repositories);
    try upgrade_argv.appendSlice(a, &.{ "list", "--upgradable" });
    try out.append(a, .{ .argv = try upgrade_argv.toOwnedSlice(a), .parse = parseUpgradable, .optional = true });

    // 4. The catalog beside each repository's index, and the signature that vouches for it (read first and kept for
    // the catalog's step). Each is optional: one that is missing is not an error.
    catalogs_expected = 0;
    clearSignatures();
    for (catalog_sources) |r| {
        if (catalogArgv(a, r) catch null) |argv| {
            if (siblingArgv(a, r, catalog_name ++ ".sig") catch null) |sig_argv| {
                try out.append(a, .{ .argv = sig_argv, .parse = parseCatalogSignature, .optional = true, .on_fail = clearSignatures });
            }
            try out.append(a, .{ .argv = argv, .parse = parseCatalog, .optional = true, .on_fail = clearSignatures });
            catalogs_expected += 1;
        }
    }
    // 5. The repository's verdicts on which packages are free software, and the signature that vouches for them
    // (the signature is read first and kept for the next step). Both optional: an older repository has neither.
    for (catalog_sources) |r| {
        if (siblingArgv(a, r, licenses_name ++ ".sig") catch null) |sig_argv| {
            if (siblingArgv(a, r, licenses_name) catch null) |argv| {
                try out.append(a, .{ .argv = sig_argv, .parse = parseLicenseSignature, .optional = true, .on_fail = clearSignatures });
                try out.append(a, .{ .argv = argv, .parse = parseLicenses, .optional = true, .on_fail = clearSignatures });
            }
        }
    }
    return out.toOwnedSlice(a);
}

/// The repositories in /etc/apk/repositories: one per line, `#` comments and an `@tag` prefix dropped.
fn systemRepositories(a: std.mem.Allocator) []const []const u8 {
    const text = (common.fsio.readFile(a, "/etc/apk/repositories", 1 << 16) catch return &.{}) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '@') {
            const space = std.mem.indexOfAny(u8, line, " \t") orelse continue;
            line = std.mem.trim(u8, line[space..], " \t");
        }
        out.append(a, line) catch break;
    }
    return out.items;
}

/// The command that prints the catalog beside the repository index `repository` (a URL or a path to Packages.adb).
fn catalogArgv(a: std.mem.Allocator, repository: []const u8) !?[]const []const u8 {
    return siblingArgv(a, repository, catalog_name);
}

/// The command that prints the file `name` that sits beside the repository index `repository`.
fn siblingArgv(a: std.mem.Allocator, repository: []const u8, name: []const u8) !?[]const []const u8 {
    const index = "Packages.adb";
    const dir = if (std.mem.endsWith(u8, repository, index)) repository[0 .. repository.len - index.len] else return null;
    const whole = try std.fmt.allocPrint(a, "{s}{s}", .{ dir, name });
    if (std.mem.startsWith(u8, repository, "http://") or std.mem.startsWith(u8, repository, "https://")) {
        // Limits: the answer is read whole, and a redirect must not lead to another protocol.
        return try a.dupe([]const u8, &.{ "curl", "-fsSL", "--max-time", "20", "--max-filesize", "33554432", "--proto", "=http,https", whole });
    }
    const argv = try a.alloc([]const u8, 2);
    argv[0] = "cat";
    argv[1] = whole;
    return argv;
}

// ---- reading ---------------------------------------------------------------------------------------------

const Package = struct {
    name: []const u8,
    version: []const u8 = "",
    description: []const u8 = "",
    url: []const u8 = "",
    license: []const u8 = "",
    @"installed-size": u64 = 0,
    provides: []const []const u8 = &.{},
    depends: []const []const u8 = &.{},
};

fn parseAvailable(b: *backend.Builder, text: []const u8) void {
    const gpa = std.heap.c_allocator;
    const clean = backend.withoutBadUtf8(gpa, text) catch null;
    defer if (clean) |c| gpa.free(c);
    const parsed = std.json.parseFromSlice([]const Package, gpa, clean orelse text, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("the package list is not what was expected: {s}", .{@errorName(err)});
        return;
    };
    defer parsed.deinit();
    for (parsed.value) |p| {
        if (p.name.len == 0) continue;
        const app_like = looksLikeApp(p);
        b.add(.{
            .id = b.dupe(p.name),
            .name = b.dupe(p.name),
            .summary = b.dupe(p.description),
            .source = .apk,
            .category = guessCategory(p.name, p.description),
            .version = b.dupe(p.version),
            .license = b.dupe(p.license),
            .homepage = b.dupe(p.url),
            .size_kb = p.@"installed-size" / 1000,
            .is_app = app_like,
        });
    }
}

fn parseInstalled(b: *backend.Builder, text: []const u8) void {
    const gpa = std.heap.c_allocator;
    const Entry = struct { name: []const u8, version: []const u8 = "" };
    const clean = backend.withoutBadUtf8(gpa, text) catch null;
    defer if (clean) |c| gpa.free(c);
    const parsed = std.json.parseFromSlice([]const Entry, gpa, clean orelse text, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("the installed list is not what was expected: {s}", .{@errorName(err)});
        return;
    };
    defer parsed.deinit();
    for (parsed.value) |e| {
        if (b.find(.apk, e.name)) |app| {
            app.installed = true;
        } else {
            // Installed, but no repository offers it any more (or the repositories are not reachable): still listed.
            b.add(.{ .id = b.dupe(e.name), .name = b.dupe(e.name), .summary = "", .source = .apk, .category = .other, .version = b.dupe(e.version), .installed = true, .is_app = false });
        }
    }
}

/// The package name in "name-1.2.3-r4".
pub fn packageName(full: []const u8) []const u8 {
    const last = std.mem.lastIndexOfScalar(u8, full, '-') orelse return full;
    const before = std.mem.lastIndexOfScalar(u8, full[0..last], '-') orelse return full;
    return full[0..before];
}

/// `apk list --upgradable`: "firefox-161.0-r8 x86_64 {firefox} (MPL-2.0) [upgradable from: firefox-161.0-r7]".
fn parseUpgradable(b: *backend.Builder, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "upgradable from") == null) continue;
        const end = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        if (b.find(.apk, packageName(line[0..end]))) |app| app.update_available = true;
    }
}

const CatalogEntry = struct {
    package: []const u8,
    name: []const u8 = "",
    summary: []const u8 = "",
    categories: []const []const u8 = &.{},
    icon: []const u8 = "",
};

/// With this set (store.toml `[apk] require-signed-catalog = true`) a catalog with no signature is ignored, as one with
/// a wrong signature always is. Off by default: a repository that does not sign its catalog yet keeps working.
pub var require_signed_catalog = false;

/// The signature read by the step before `parseCatalog` (empty: there was none).
var pending_catalog_signature: [2048]u8 = undefined;
var pending_catalog_signature_len: usize = 0;
/// A signature was there but too long to be one: the catalog it belongs to is refused, not taken as unsigned.
var pending_catalog_signature_bad = false;

/// Forgets both signatures, so one repository's never vouches for (or against) another's file.
fn clearSignatures() void {
    pending_catalog_signature_len = 0;
    pending_catalog_signature_bad = false;
    pending_signature_len = 0;
    pending_signature_bad = false;
}

fn parseCatalogSignature(_: *backend.Builder, text: []const u8) void {
    const t = std.mem.trim(u8, text, " \t\r\n");
    pending_catalog_signature_bad = t.len > pending_catalog_signature.len;
    pending_catalog_signature_len = if (pending_catalog_signature_bad) 0 else t.len;
    @memcpy(pending_catalog_signature[0..pending_catalog_signature_len], t[0..pending_catalog_signature_len]);
}

/// Whether a catalog may be used: signed by a key apk trusts, or (unless signing is required) not signed at all.
/// A signature that does not match is never accepted: it means the file is not what the repository published.
fn catalogTrusted(gpa: std.mem.Allocator, text: []const u8, sig: []const u8, keys: []const u8) bool {
    if (sig.len == 0) {
        if (require_signed_catalog) {
            log.warn("catalog.json is ignored: it has no signature and store.toml asks for one", .{});
            return false;
        }
        log.info("catalog.json has no signature (the repository does not sign it); using it", .{});
        return true;
    }
    if (licenses.verifyAgainstKeys(gpa, keys, text, sig)) return true;
    log.warn("catalog.json is ignored: its signature is not by a key apk trusts", .{});
    return false;
}

fn parseCatalog(b: *backend.Builder, text: []const u8) void {
    const gpa = std.heap.c_allocator;
    const sig = pending_catalog_signature[0..pending_catalog_signature_len];
    const bad = pending_catalog_signature_bad;
    defer clearSignatures();
    if (bad) {
        log.warn("catalog.json is ignored: its signature is not usable (too long)", .{});
        return;
    }
    if (!catalogTrusted(gpa, text, sig, key_dir)) return;
    const clean = backend.withoutBadUtf8(gpa, text) catch null;
    defer if (clean) |c| gpa.free(c);
    const parsed = std.json.parseFromSlice([]const CatalogEntry, gpa, clean orelse text, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("the catalog is not what was expected: {s}", .{@errorName(err)});
        return;
    };
    defer parsed.deinit();
    b.have_catalog = true;
    b.catalogs_read += 1;
    // A package with several desktop entries (a suite) has several rows: it is listed once, under the
    // package's own name, with the entries' names as its summary. One pass counts the rows and gathers the
    // names; each row then looks its package up (a list of thousands was compared with itself row by row).
    const Group = struct { rows: usize = 0, seen: bool = false, names: std.ArrayList(u8) = .empty };
    var groups: std.StringHashMapUnmanaged(Group) = .empty;
    defer {
        var it = groups.valueIterator();
        while (it.next()) |g| g.names.deinit(gpa);
        groups.deinit(gpa);
    }
    for (parsed.value) |e| {
        const slot = groups.getOrPut(gpa, e.package) catch continue;
        if (!slot.found_existing) slot.value_ptr.* = .{};
        slot.value_ptr.rows += 1;
        if (e.name.len > 0) {
            if (slot.value_ptr.names.items.len > 0) slot.value_ptr.names.appendSlice(gpa, ", ") catch continue;
            slot.value_ptr.names.appendSlice(gpa, e.name) catch continue;
        }
    }
    for (parsed.value) |e| {
        const app = b.find(.apk, e.package) orelse continue;
        const group = groups.getPtr(e.package) orelse continue;
        const first = !group.seen;
        group.seen = true;
        const rows = group.rows;
        app.in_catalog = true;
        if (rows == 1) {
            if (e.name.len > 0) app.name = b.dupe(e.name);
            if (e.summary.len > 0) app.summary = b.dupe(e.summary);
        } else if (first) {
            if (group.names.items.len > 0) app.summary = b.dupe(group.names.items);
        }
        if (e.icon.len > 0 and (rows == 1 or first)) app.icon = b.dupe(e.icon);
        if (first) {
            if (categoryOf(e.categories)) |c| app.category = c;
        }
    }
}

const licenses_name = "licenses.json";
/// Where apk keeps the keys it trusts; licenses.json counts only when one of them signed it.
const key_dir = "/etc/apk/keys";
/// The signature read by the step before `parseLicenses` (empty: there was none).
var pending_signature: [2048]u8 = undefined;
var pending_signature_len: usize = 0;
var pending_signature_bad = false;

fn parseLicenseSignature(_: *backend.Builder, text: []const u8) void {
    const t = std.mem.trim(u8, text, " \t\r\n");
    pending_signature_bad = t.len > pending_signature.len;
    pending_signature_len = if (pending_signature_bad) 0 else t.len;
    @memcpy(pending_signature[0..pending_signature_len], t[0..pending_signature_len]);
}

fn parseLicenses(b: *backend.Builder, text: []const u8) void {
    const gpa = std.heap.c_allocator;
    const sig = pending_signature[0..pending_signature_len];
    defer clearSignatures();
    if (text.len > licenses.max_bytes) return;
    if (sig.len == 0 or !licenses.verifyAgainstKeys(gpa, key_dir, text, sig)) {
        log.warn("licenses.json is ignored: its signature is missing or is not by a key apk trusts", .{});
        return;
    }
    applyLicenses(b, gpa, text);
}

/// Sets each app's verdict from the rows of an already trusted licenses.json.
fn applyLicenses(b: *backend.Builder, gpa: std.mem.Allocator, text: []const u8) void {
    var parsed = licenses.parse(gpa, text) catch |err| {
        log.warn("licenses.json is not what was expected: {s}", .{@errorName(err)});
        return;
    };
    defer parsed.deinit();
    for (parsed.rows()) |row| {
        const app = b.find(.apk, row.package) orelse continue;
        app.freedom = switch (row.verdict()) {
            .free => .free,
            .nonfree => .nonfree,
            .unknown => .unknown,
        };
        if (app.freedom == .nonfree) app.free_reason = b.dupe(row.reason);
    }
}

fn finish(b: *backend.Builder) void {
    // With every repository's catalog the apps are exactly what they list. With only some, a package the missing
    // catalogs would have named must not vanish: what the catalogs list is an app, and so is what `looksLikeApp`
    // guessed. With none, the guess alone.
    if (!b.have_catalog) return;
    const exact = b.catalogs_read >= catalogs_expected;
    for (b.apps.items) |*a| if (a.source == .apk) {
        a.is_app = if (exact) a.in_catalog else (a.in_catalog or a.is_app);
    };
}

// ---- what is an app -----------------------------------------------------------------------------------------

const gui_libraries = [_][]const u8{ "so:libgtk-", "so:libadwaita", "so:libQt5Widgets", "so:libQt6Widgets", "so:libQt5Gui", "so:libQt6Gui", "so:libSDL2", "so:libSDL3", "so:libX11.so", "so:libX11-xcb", "so:libwayland-client" };

/// Packages that only ever hold a part of another.
const part_suffixes = [_][]const u8{ "-dev", "-devel", "-doc", "-static", "-lang", "-libs", "-openrc", "-dinit", "-bash-completion", "-zsh-completion", "-fish-completion", "-dbg", "-pyc", "-common", "-data" };

/// A guess from the package's own metadata: it provides a command and depends on a toolkit. It misses apps
/// that bundle their toolkit and lets through libraries that ship a tool; a catalog replaces it.
pub fn looksLikeApp(p: Package) bool {
    for (part_suffixes) |s| if (std.mem.endsWith(u8, p.name, s)) return false;
    if (std.mem.startsWith(u8, p.name, "lib")) return false;
    var has_command = false;
    for (p.provides) |x| if (std.mem.startsWith(u8, x, "cmd:")) {
        has_command = true;
    };
    if (!has_command) return false;
    for (p.depends) |d| for (gui_libraries) |g| if (std.mem.startsWith(u8, d, g)) return true;
    return false;
}

fn mentions(text: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.ascii.findIgnoreCase(text, w) != null) return true;
    return false;
}

/// A rough category from the name and one-line description, for packages no catalog has described.
pub fn guessCategory(name: []const u8, description: []const u8) backend.Category {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{s} {s}", .{ name, description }) catch description;
    if (mentions(text, &.{ "browser", " web ", "e-mail", "email", "mail client", "chat", "irc ", "torrent", "messenger" })) return .internet;
    if (mentions(text, &.{ "office", "spreadsheet", "word processor", "pdf", "document", "calendar" })) return .office;
    if (mentions(text, &.{ "image", "photo", "paint", "drawing", "graphics", "3d ", "vector" })) return .graphics;
    if (mentions(text, &.{ "audio", "video", "music", "media player", "player", "synthesizer", "recorder" })) return .media;
    if (mentions(text, &.{ "game", "emulator", "puzzle" })) return .games;
    if (mentions(text, &.{ "compiler", "debugger", "editor", "ide ", "programming", "development", "version control" })) return .development;
    if (mentions(text, &.{ "disk", "partition", "system monitor", "network manager", "firewall", "kernel", "boot" })) return .system;
    return .utilities;
}

/// The store's category for a desktop entry's category list (the first that maps).
pub fn categoryOf(categories: []const []const u8) ?backend.Category {
    const map = [_]struct { []const u8, backend.Category }{
        .{ "Network", .internet },
        .{ "WebBrowser", .internet },
        .{ "Email", .internet },
        .{ "Office", .office },
        .{ "Graphics", .graphics },
        .{ "AudioVideo", .media },
        .{ "Audio", .media },
        .{ "Video", .media },
        .{ "Game", .games },
        .{ "Development", .development },
        .{ "System", .system },
        .{ "Settings", .system },
        .{ "Utility", .utilities },
    };
    for (categories) |c| for (map) |m| if (std.mem.eql(u8, c, m[0])) return m[1];
    return null;
}

// ---- changing ---------------------------------------------------------------------------------------------

fn change(a: std.mem.Allocator, repositories: []const []const u8, action: backend.Action, id: []const u8) std.mem.Allocator.Error!backend.Change {
    var argv: std.ArrayList([]const u8) = .empty;
    switch (action) {
        .install, .upgrade, .upgrade_all => {
            // -U: the list was read fresh from the repositories, so apk's own index must be too, or an
            // update it offered is not found and nothing happens.
            try argv.appendSlice(a, &.{ "apk", "-U" });
            try repositoryArgs(a, &argv, repositories);
            try argv.append(a, if (action == .install) "add" else "upgrade");
            // After "--", so a name that starts with a dash is a name and not an option.
            if (action != .upgrade_all) try argv.appendSlice(a, &.{ "--", id });
        },
        .remove => try argv.appendSlice(a, &.{ "apk", "del", "--", id }),
    }
    return .{ .argv = try argv.toOwnedSlice(a), .needs_root = true };
}

// ---- tests -----------------------------------------------------------------------------------------------

const available_json =
    \\[
    \\ {"name": "firefox", "version": "161.0-r7", "description": "Mozilla Firefox web browser", "url": "https://www.mozilla.org/firefox", "license": "MPL-2.0", "installed-size": 306621676,
    \\  "provides": ["cmd:firefox=161.0-r7"], "depends": ["ffmpeg", "so:libX11.so.6", "so:libgtk-3.so.0"]},
    \\ {"name": "gtk4", "version": "4.20-r1", "description": "GTK toolkit", "installed-size": 1000,
    \\  "provides": ["cmd:gtk4-demo=4.20-r1"], "depends": ["so:libgtk-4.so.1"]},
    \\ {"name": "firefox-lang", "version": "161.0-r7", "description": "Languages", "provides": ["cmd:x=1"], "depends": ["so:libX11.so.6"]},
    \\ {"name": "mpv", "version": "0.40-r1", "description": "Video player", "installed-size": 4000000,
    \\  "provides": ["cmd:mpv=0.40-r1"], "depends": ["so:libwayland-client.so.0"]},
    \\ {"name": "zlib", "version": "1.3-r1", "description": "Compression library"}
    \\]
;

test "the available list: apps are told from libraries and parts" {
    var b = backend.Builder.init(std.testing.allocator);
    defer b.deinit();
    parseAvailable(&b, available_json);
    try std.testing.expectEqual(@as(usize, 5), b.apps.items.len);
    try std.testing.expect(b.find(.apk, "firefox").?.is_app);
    try std.testing.expect(b.find(.apk, "mpv").?.is_app);
    // gtk4 ships a command and needs GTK: the guess lets it through (a catalog would not).
    try std.testing.expect(b.find(.apk, "gtk4").?.is_app);
    try std.testing.expect(!b.find(.apk, "firefox-lang").?.is_app);
    try std.testing.expect(!b.find(.apk, "zlib").?.is_app);
    try std.testing.expectEqual(@as(u64, 306621), b.find(.apk, "firefox").?.size_kb);
    try std.testing.expectEqual(backend.Category.internet, b.find(.apk, "firefox").?.category);
    try std.testing.expectEqual(backend.Category.media, b.find(.apk, "mpv").?.category);
}

test "installed, upgradable and the catalog" {
    var b = backend.Builder.init(std.testing.allocator);
    defer b.deinit();
    parseAvailable(&b, available_json);
    parseInstalled(&b, "[{\"name\": \"firefox\", \"version\": \"161.0-r6\"}, {\"name\": \"orphan\", \"version\": \"1-r0\"}]");
    try std.testing.expect(b.find(.apk, "firefox").?.installed);
    try std.testing.expect(!b.find(.apk, "mpv").?.installed);
    // Installed from a repository that is gone: listed, but not an app.
    try std.testing.expect(b.find(.apk, "orphan").?.installed);
    try std.testing.expect(!b.find(.apk, "orphan").?.is_app);

    parseUpgradable(&b, "firefox-161.0-r8 x86_64 {firefox} (MPL-2.0) [upgradable from: firefox-161.0-r7]\nnothing here\n");
    try std.testing.expect(b.find(.apk, "firefox").?.update_available);
    try std.testing.expect(!b.find(.apk, "mpv").?.update_available);

    parseCatalog(&b, "[{\"package\": \"firefox\", \"name\": \"Firefox\", \"summary\": \"Web browser\", \"categories\": [\"X-Foo\", \"Network\"], \"icon\": \"firefox\"}, {\"package\": \"not-in-the-index\"}]");
    finish(&b);
    const fx = b.find(.apk, "firefox").?;
    try std.testing.expectEqualStrings("Firefox", fx.name);
    try std.testing.expectEqualStrings("Web browser", fx.summary);
    try std.testing.expectEqualStrings("firefox", fx.icon);
    try std.testing.expectEqual(backend.Category.internet, fx.category);
    // With a catalog only what it lists is an app: mpv and gtk4 are not.
    try std.testing.expect(fx.is_app);
    try std.testing.expect(!b.find(.apk, "mpv").?.is_app);
    try std.testing.expect(!b.find(.apk, "gtk4").?.is_app);
}

test "bad output does not break the list" {
    var b = backend.Builder.init(std.testing.allocator);
    defer b.deinit();
    parseAvailable(&b, "not json");
    parseInstalled(&b, "");
    parseCatalog(&b, "{}");
    try std.testing.expectEqual(@as(usize, 0), b.apps.items.len);
    try std.testing.expect(!b.have_catalog);
}

test "one catalog per repository, and exact mode only when every one was read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const two = [_][]const u8{ "http://a/x86_64/Packages.adb", "http://b/x86_64/Packages.adb" };
    const s = try stepsFor(a, &two, &two);
    // Three reads, for each repository a catalog signature and its catalog, then for each its licence signature and licences.
    try std.testing.expectEqual(@as(usize, 11), s.len);
    try std.testing.expectEqualStrings("http://a/x86_64/catalog.json.sig", s[3].argv[s[3].argv.len - 1]);
    try std.testing.expectEqualStrings("http://a/x86_64/catalog.json", s[4].argv[s[4].argv.len - 1]);
    try std.testing.expectEqualStrings("http://b/x86_64/catalog.json.sig", s[5].argv[s[5].argv.len - 1]);
    try std.testing.expectEqualStrings("http://b/x86_64/catalog.json", s[6].argv[s[6].argv.len - 1]);
    try std.testing.expectEqualStrings("http://a/x86_64/licenses.json.sig", s[7].argv[s[7].argv.len - 1]);
    try std.testing.expectEqualStrings("http://a/x86_64/licenses.json", s[8].argv[s[8].argv.len - 1]);
    try std.testing.expectEqual(@as(usize, 2), catalogs_expected);

    var b = backend.Builder.init(std.testing.allocator);
    defer b.deinit();
    parseAvailable(&b, "[{\"name\":\"fromA\",\"version\":\"1\"},{\"name\":\"fromB\",\"version\":\"1\"},{\"name\":\"lib\",\"version\":\"1\"}]");
    // Only A's catalog was read (B's was a 404): B's package must not be hidden by it.
    parseCatalog(&b, "[{\"package\":\"fromA\",\"name\":\"From A\"}]");
    b.find(.apk, "fromB").?.is_app = true; // what the guess said
    b.find(.apk, "lib").?.is_app = false;
    finish(&b);
    try std.testing.expect(b.find(.apk, "fromA").?.is_app);
    try std.testing.expect(b.find(.apk, "fromB").?.is_app);
    try std.testing.expect(!b.find(.apk, "lib").?.is_app);
    // Both read: exactly what they list.
    parseCatalog(&b, "[{\"package\":\"fromB\"}]");
    finish(&b);
    try std.testing.expect(b.find(.apk, "fromB").?.is_app);
    b.find(.apk, "lib").?.is_app = true;
    finish(&b);
    try std.testing.expect(!b.find(.apk, "lib").?.is_app);
}

test "a catalog counts when signed by a trusted key, or unsigned unless signing is required" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const keys = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(keys);
    try tmp.dir.writeFile(common.fsio.io(), .{ .sub_path = "test.rsa.pub", .data = licenses.test_pem });
    const saved = require_signed_catalog;
    defer require_signed_catalog = saved;

    require_signed_catalog = false;
    // A good signature, none (a repository that does not sign yet), and a wrong one.
    try std.testing.expect(catalogTrusted(gpa, licenses.test_data, licenses.test_sig, keys));
    try std.testing.expect(catalogTrusted(gpa, licenses.test_data, "", keys));
    try std.testing.expect(!catalogTrusted(gpa, "[{\"package\":\"evil\"}]", licenses.test_sig, keys));
    try std.testing.expect(!catalogTrusted(gpa, licenses.test_data, "AAAA", keys));
    // No trusted key at all: a signature cannot be checked, so it does not count.
    try std.testing.expect(!catalogTrusted(gpa, licenses.test_data, licenses.test_sig, ".zig-cache/no-such-key-folder"));
    // Required: unsigned is refused too; a good one still counts.
    require_signed_catalog = true;
    try std.testing.expect(!catalogTrusted(gpa, licenses.test_data, "", keys));
    try std.testing.expect(catalogTrusted(gpa, licenses.test_data, licenses.test_sig, keys));

    // parseCatalog goes through the same check: a catalog with a bad signature adds nothing.
    require_signed_catalog = false;
    var b = backend.Builder.init(gpa);
    defer b.deinit();
    parseAvailable(&b, "[{\"name\":\"mpv\",\"version\":\"1\"}]");
    const sig = "AAAA";
    @memcpy(pending_catalog_signature[0..sig.len], sig);
    pending_catalog_signature_len = sig.len;
    parseCatalog(&b, "[{\"package\":\"mpv\",\"name\":\"Hijacked\"}]");
    try std.testing.expect(!b.have_catalog);
    try std.testing.expectEqual(@as(usize, 0), pending_catalog_signature_len);

    // A signature too long to keep is a bad signature, not "unsigned"; and a failed step clears what was kept.
    const long: [3000]u8 = @splat('A');
    parseCatalogSignature(&b, &long);
    try std.testing.expect(pending_catalog_signature_bad);
    parseCatalog(&b, "[{\"package\":\"mpv\",\"name\":\"Hijacked\"}]");
    try std.testing.expect(!b.have_catalog);
    try std.testing.expect(!pending_catalog_signature_bad);
    pending_catalog_signature_len = 4;
    clearSignatures();
    try std.testing.expectEqual(@as(usize, 0), pending_catalog_signature_len);
}

test "package names from apk's name-version-release" {
    try std.testing.expectEqualStrings("firefox", packageName("firefox-161.0-r8"));
    try std.testing.expectEqualStrings("gtk+3", packageName("gtk+3-3.24.43-r2"));
    try std.testing.expectEqualStrings("a-b-c", packageName("a-b-c-1.0-r0"));
}

test "the commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repos = [_][]const u8{"http://192.168.0.160:8080/x86_64/Packages.adb"};
    const s = try steps(a, &repos);
    try std.testing.expectEqual(@as(usize, 7), s.len);
    try std.testing.expectEqualStrings("--repository", s[0].argv[2]);
    try std.testing.expectEqualStrings(repos[0], s[0].argv[3]);
    try std.testing.expectEqualStrings("*", s[0].argv[s[0].argv.len - 1]);
    // The installed list must be limited to installed packages, or the whole index shows as installed.
    try std.testing.expectEqualStrings("query", s[1].argv[1]);
    try std.testing.expectEqualStrings("--installed", s[1].argv[2]);
    try std.testing.expectEqualStrings("http://192.168.0.160:8080/x86_64/catalog.json.sig", s[3].argv[s[3].argv.len - 1]);
    try std.testing.expectEqualStrings("http://192.168.0.160:8080/x86_64/catalog.json", s[4].argv[s[4].argv.len - 1]);
    try std.testing.expectEqualStrings("http://192.168.0.160:8080/x86_64/licenses.json.sig", s[5].argv[s[5].argv.len - 1]);
    try std.testing.expectEqualStrings("http://192.168.0.160:8080/x86_64/licenses.json", s[6].argv[s[6].argv.len - 1]);
    // No repository given and the system's list not read here: no catalog to look for.
    const plain = try stepsFor(a, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 3), plain.len);
    // A repository that is a file.
    const local = try steps(a, &.{"/srv/repo/x86_64/Packages.adb"});
    try std.testing.expectEqualStrings("cat", local[3].argv[0]);
    try std.testing.expectEqualStrings("cat", local[4].argv[0]);

    const add = try change(a, &repos, .install, "mpv");
    try std.testing.expect(add.needs_root);
    try std.testing.expectEqualStrings("apk", add.argv[0]);
    try std.testing.expectEqualStrings("-U", add.argv[1]);
    try std.testing.expectEqualStrings("add", add.argv[4]);
    try std.testing.expectEqualStrings("--", add.argv[5]);
    try std.testing.expectEqualStrings("mpv", add.argv[6]);
    const one = try change(a, &repos, .upgrade, "mpv");
    try std.testing.expectEqualStrings("upgrade", one.argv[4]);
    try std.testing.expectEqualStrings("mpv", one.argv[6]);
    const del = try change(a, &repos, .remove, "mpv");
    try std.testing.expectEqualStrings("del", del.argv[1]);
}

test "desktop entry categories" {
    try std.testing.expectEqual(@as(?backend.Category, .graphics), categoryOf(&.{ "GTK", "Graphics", "Photography" }));
    try std.testing.expectEqual(@as(?backend.Category, null), categoryOf(&.{"X-Unknown"}));
}

test "a suite is listed once with its entries' names, and a bad byte does not lose the list" {
    var b = backend.Builder.init(std.testing.allocator);
    defer b.deinit();
    parseAvailable(&b, "[{\"name\": \"office\", \"description\": \"caf\xe9\"}, {\"name\": \"solo\", \"description\": \"x\"}]");
    try std.testing.expectEqual(@as(usize, 2), b.apps.items.len);
    parseCatalog(&b,
        \\[{"package": "office", "name": "Writer", "categories": ["Office"]},
        \\ {"package": "office", "name": "Calc"},
        \\ {"package": "solo", "name": "Solo App", "summary": "alone"}]
    );
    const suite = b.find(.apk, "office").?;
    try std.testing.expectEqualStrings("Writer, Calc", suite.summary);
    try std.testing.expectEqual(backend.Category.office, suite.category);
    try std.testing.expectEqualStrings("Solo App", b.find(.apk, "solo").?.name);
}

test "verdicts from a trusted licenses.json reach the apps; unknown is not non-free" {
    const gpa = std.testing.allocator;
    var b = backend.Builder.init(gpa);
    defer b.deinit();
    for ([_][]const u8{ "mpv", "firmware-linux", "newpkg", "absent-from-file" }) |name|
        b.add(.{ .id = b.dupe(name), .name = b.dupe(name), .summary = "", .source = .apk, .category = .other });
    applyLicenses(&b, gpa,
        \\[{"package":"mpv","status":"free"},{"package":"firmware-linux","status":"nonfree","reason":"binary blobs"},
        \\ {"package":"newpkg","status":"unknown"},{"package":"not-installed-here","status":"nonfree"}]
    );
    try std.testing.expectEqual(backend.Freedom.free, b.find(.apk, "mpv").?.freedom);
    try std.testing.expectEqual(backend.Freedom.nonfree, b.find(.apk, "firmware-linux").?.freedom);
    try std.testing.expectEqualStrings("binary blobs", b.find(.apk, "firmware-linux").?.free_reason);
    try std.testing.expectEqual(backend.Freedom.unknown, b.find(.apk, "newpkg").?.freedom);
    try std.testing.expectEqual(backend.Freedom.unknown, b.find(.apk, "absent-from-file").?.freedom);
    // A damaged file changes nothing.
    applyLicenses(&b, gpa, "[{");
    try std.testing.expectEqual(backend.Freedom.free, b.find(.apk, "mpv").?.freedom);
}
