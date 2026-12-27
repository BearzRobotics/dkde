// SPDX-License-Identifier: GPL-2.0-or-later
//! What the store knows about an app, where it comes from, and how the list is narrowed.
//!
//! A source of apps is a `Provider` (apk, apt, Flatpak; a pacman port writes its own and adds it to
//! `providers` in main.zig). A provider is plain data and functions, no windows: it says which commands read
//! its package list and how to read what they print, and which command installs or removes one. The store runs
//! the commands (so it can keep the window alive, ask for the password and show why a command failed). A
//! provider whose tool is not on the system is not offered. See docs/appstore.md.

const std = @import("std");

pub const Source = enum {
    apk,
    apt,
    flatpak,

    pub fn label(self: Source) []const u8 {
        return switch (self) {
            .apk => "System packages (apk)",
            .apt => "System packages (apt)",
            .flatpak => "Flathub (Flatpak)",
        };
    }
};

pub const Category = enum {
    all,
    internet,
    office,
    graphics,
    media,
    games,
    development,
    system,
    utilities,
    other,

    pub fn label(self: Category) [:0]const u8 {
        return switch (self) {
            .all => "All apps",
            .internet => "Internet",
            .office => "Office",
            .graphics => "Graphics",
            .media => "Audio and video",
            .games => "Games",
            .development => "Development",
            .system => "System",
            .utilities => "Utilities",
            .other => "Other",
        };
    }
};

pub const App = struct {
    /// apk and apt: the package name; Flatpak: the application ID.
    id: []const u8,
    name: []const u8,
    summary: []const u8,
    description: []const u8 = "",
    source: Source,
    category: Category,
    version: []const u8 = "",
    license: []const u8 = "",
    homepage: []const u8 = "",
    /// Who makes it, and the address of a picture of it (Flatpak's appstream data).
    developer: []const u8 = "",
    screenshot: []const u8 = "",
    size_kb: u64 = 0,
    installed: bool = false,
    update_available: bool = false,
    /// A program people start, not a library or a tool; false ones show only under "Show everything".
    is_app: bool = true,
    /// The source's own list (a catalog) named it: it is then an app whatever its metadata says.
    in_catalog: bool = false,
    /// An icon name from the catalog, if it gave one.
    icon: []const u8 = "",
    /// The repository's own verdict (licenses.json, signed): free, nonfree, or not reviewed (unknown, not a badge).
    freedom: Freedom = .unknown,
    /// Why it is nonfree, as the repository says.
    free_reason: []const u8 = "",
};

pub const Freedom = enum { unknown, free, nonfree };

/// Which apps the list shows by the repository's verdict. `free_only` is the packages the repository marked free;
/// `hide_nonfree` also keeps those not reviewed yet.
pub const FreedomFilter = enum {
    all,
    free_only,
    hide_nonfree,

    pub fn label(self: FreedomFilter) [:0]const u8 {
        return switch (self) {
            .all => "Free and non-free",
            .free_only => "Only free software",
            .hide_nonfree => "Hide non-free software",
        };
    }

    pub fn parse(text: []const u8) FreedomFilter {
        return std.meta.stringToEnum(FreedomFilter, text) orelse .all;
    }
};

/// What the list on the left shows.
pub const View = union(enum) {
    category: Category,
    installed,
    updates,
};

pub const Filter = struct {
    view: View = .{ .category = .all },
    /// Words typed in the search box; every word must appear in the name, summary or ID.
    query: []const u8 = "",
    /// Libraries, tools and the like too, not only apps.
    everything: bool = false,
    freedom: FreedomFilter = .all,
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

pub fn matches(app: App, f: Filter) bool {
    // apt's updates are mostly libraries and tools: hidden, "Update all" would never be offered for them.
    if (!app.is_app and !f.everything and !(f.view == .updates and app.source == .apt)) return false;
    switch (f.view) {
        .category => |c| if (c != .all and app.category != c) return false,
        .installed => if (!app.installed) return false,
        .updates => if (!app.update_available) return false,
    }
    switch (f.freedom) {
        .all => {},
        .free_only => if (app.freedom != .free) return false,
        .hide_nonfree => if (app.freedom == .nonfree) return false,
    }
    var words = std.mem.tokenizeAny(u8, f.query, " \t");
    while (words.next()) |w| {
        if (!(containsIgnoreCase(app.name, w) or containsIgnoreCase(app.summary, w) or containsIgnoreCase(app.id, w))) return false;
    }
    return true;
}

/// The indices into `apps` that pass `f`, apps by name (case ignored), apk before Flatpak when a name is shared.
pub fn select(gpa: std.mem.Allocator, apps: []const App, f: Filter) std.mem.Allocator.Error![]usize {
    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(gpa);
    for (apps, 0..) |a, i| if (matches(a, f)) try out.append(gpa, i);
    std.mem.sort(usize, out.items, Order{ .apps = apps, .query = std.mem.trim(u8, f.query, " \t") }, Order.before);
    return out.toOwnedSlice(gpa);
}

/// With search words, what they name comes first: the app called that, then names that start with it,
/// then names that hold it, then the rest.
fn rank(app: App, query: []const u8) u8 {
    if (query.len == 0) return 0;
    if (std.ascii.eqlIgnoreCase(app.name, query)) return 0;
    if (std.ascii.startsWithIgnoreCase(app.name, query)) return 1;
    if (containsIgnoreCase(app.name, query)) return 2;
    return 3;
}

const Order = struct {
    apps: []const App,
    query: []const u8,

    fn before(self: Order, a: usize, b: usize) bool {
        const x = rank(self.apps[a], self.query);
        const y = rank(self.apps[b], self.query);
        if (x != y) return x < y;
        return lessThan(self.apps, a, b);
    }
};

test "what was typed comes first" {
    const apps = [_]App{
        .{ .id = "protontricks", .name = "Protontricks", .summary = "Tricks for Steam games", .source = .flatpak, .category = .games },
        .{ .id = "x", .name = "Boilr for Steam", .summary = "", .source = .flatpak, .category = .games },
        .{ .id = "steamtinker", .name = "Steam Tinker", .summary = "", .source = .flatpak, .category = .games },
        .{ .id = "steam", .name = "Steam", .summary = "", .source = .flatpak, .category = .games },
    };
    const got = try select(std.testing.allocator, &apps, .{ .query = "steam" });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(usize, &.{ 3, 2, 1, 0 }, got);
}

fn lessThan(apps: []const App, a: usize, b: usize) bool {
    const x = apps[a];
    const y = apps[b];
    var i: usize = 0;
    while (i < x.name.len and i < y.name.len) : (i += 1) {
        const cx = std.ascii.toLower(x.name[i]);
        const cy = std.ascii.toLower(y.name[i]);
        if (cx != cy) return cx < cy;
    }
    if (x.name.len != y.name.len) return x.name.len < y.name.len;
    return @intFromEnum(x.source) < @intFromEnum(y.source);
}

/// `src` copied into `dst` (at most `dst.len - 1` bytes, cut at a character boundary), as a C string. The store
/// keeps text that GTK or a stack frame owned in buffers of its own with this.
pub fn copyZ(dst: []u8, src: []const u8) [:0]const u8 {
    var n = @min(src.len, dst.len - 1);
    while (n > 0 and n < src.len and (src[n] & 0xC0) == 0x80) n -= 1;
    @memcpy(dst[0..n], src[0..n]);
    dst[n] = 0;
    return dst[0..n :0];
}

/// Whether to read the package lists now: a request that arrives while a read is running is remembered and
/// answered when that read ends, so a change made meanwhile is not lost to the older read.
pub const LoadGate = struct {
    running: bool = false,
    again: bool = false,

    /// True: start the read. False: one is running; it will be repeated.
    pub fn request(self: *LoadGate) bool {
        if (self.running) {
            self.again = true;
            return false;
        }
        self.running = true;
        return true;
    }

    /// The read ended. True: a request came meanwhile; ask again to start the repeat.
    pub fn finished(self: *LoadGate) bool {
        const repeat = self.again;
        self.again = false;
        self.running = false;
        return repeat;
    }
};

/// `fmt` printed into `buf` as a C string. Text that does not fit is cut at a character boundary and ends with
/// "…" (never an error: a row or a detail line must not vanish because a name or a summary is long).
pub fn fitPrintZ(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    const ellipsis = "\u{2026}";
    std.debug.assert(buf.len > ellipsis.len + 1);
    var w = std.Io.Writer.fixed(buf[0 .. buf.len - 1]);
    w.print(fmt, args) catch {
        // Cut so the ellipsis fits, then back up to the start of a character.
        var n = buf.len - 1 - ellipsis.len;
        while (n > 0 and (buf[n] & 0xC0) == 0x80) n -= 1;
        @memcpy(buf[n..][0..ellipsis.len], ellipsis);
        buf[n + ellipsis.len] = 0;
        return buf[0 .. n + ellipsis.len :0];
    };
    const n = w.end;
    buf[n] = 0;
    return buf[0..n :0];
}

/// `text` in lower case with everything but letters and digits dropped ("Chocolate Doom", "chocolate-doom"
/// and "ChocolateDoom" are all "chocolatedoom"), in `buf`.
fn squash(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    for (text) |c| {
        if (!std.ascii.isAlphanumeric(c)) continue;
        if (n == buf.len) break;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    return buf[0..n];
}

/// The words an app may be known by in another source: its name, its apk package name, or the last part of its
/// Flatpak ID (org.kde.krita: "krita").
fn keysOf(app: App, bufs: *[2][96]u8) [2][]const u8 {
    const last = if (app.source == .flatpak) (if (std.mem.lastIndexOfScalar(u8, app.id, '.')) |dot| app.id[dot + 1 ..] else app.id) else app.id;
    return .{ squash(&bufs[0], app.name), squash(&bufs[1], last) };
}

fn sameApp(a: App, b: App) bool {
    var bufs_a: [2][96]u8 = undefined;
    var bufs_b: [2][96]u8 = undefined;
    const ka = keysOf(a, &bufs_a);
    const kb = keysOf(b, &bufs_b);
    for (ka) |x| for (kb) |y| {
        if (x.len >= 3 and std.mem.eql(u8, x, y)) return true;
    };
    return false;
}

/// The same app offered by another source ("Also available from"), if any: the names agree once case and
/// punctuation are ignored, or the apk package name is the Flatpak ID's last part.
pub fn alsoOn(apps: []const App, index: usize) ?usize {
    const a = apps[index];
    for (apps, 0..) |b, i| {
        if (i != index and b.source != a.source and b.is_app and sameApp(a, b)) return i;
    }
    return null;
}

/// Where the installed app `id` of `source` is in `apps` now, or null. A list is read again at any time,
/// so an app is kept by this identity, not by its place.
pub fn installedIndex(apps: []const App, source: Source, id: []const u8) ?usize {
    for (apps, 0..) |a, i| {
        if (a.installed and a.source == source and std.mem.eql(u8, a.id, id)) return i;
    }
    return null;
}

/// How many apps `view` holds (the sidebar's counts).
pub fn count(apps: []const App, view: View) usize {
    var n: usize = 0;
    for (apps) |a| if (matches(a, .{ .view = view })) {
        n += 1;
    };
    return n;
}

/// The text of the Remove question from a preview's output ("Remv name [version]" lines), in `buf`.
pub fn removedText(buf: []u8, preview: []const u8) [:0]const u8 {
    var total: usize = 0;
    var w = std.Io.Writer.fixed(buf[0 .. buf.len - 120]);
    w.writeAll("These packages will be removed:\n") catch {};
    var listed: usize = 0;
    var full = false;
    var lines = std.mem.splitScalar(u8, preview, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        if (!std.mem.eql(u8, words.next() orelse continue, "Remv")) continue;
        const name = words.next() orelse continue;
        total += 1;
        if (full or listed == 20 or w.unusedCapacityLen() < name.len + 2) {
            full = true;
            continue;
        }
        w.print("{s}{s}", .{ if (listed > 0) ", " else "", name }) catch {};
        listed += 1;
    }
    var n = w.end;
    var tail = std.Io.Writer.fixed(buf[n .. buf.len - 1]);
    if (total > listed) tail.print(" and {d} more", .{total - listed}) catch {};
    tail.writeAll(".\nYou are asked for the administrator password next.") catch {};
    n += tail.end;
    buf[n] = 0;
    return buf[0..n :0];
}

test "the removal question names what goes" {
    var buf: [1000]u8 = undefined;
    const text = removedText(&buf, "Reading...\nRemv gimp [3.0]\nRemv gimp-plugin [1]\n");
    try std.testing.expect(std.mem.indexOf(u8, text, "gimp, gimp-plugin.") != null);
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(std.testing.allocator);
    for (0..30) |_| try many.appendSlice(std.testing.allocator, "Remv p [1]\n");
    try std.testing.expect(std.mem.indexOf(u8, removedText(&buf, many.items), "and 10 more") != null);
}

// ---- providers ---------------------------------------------------------------------------------------------

pub const Action = enum { install, remove, upgrade, upgrade_all };

/// A command that changes the system, and whether it needs root (apk does; a per-user Flatpak does not).
pub const Change = struct {
    argv: []const []const u8,
    needs_root: bool,
};

/// One command that reads part of the package list, and how to read what it printed.
pub const Step = struct {
    argv: []const []const u8,
    /// Reads the command's standard output into `b`. Must not fail the load: it logs and goes on.
    parse: *const fn (b: *Builder, text: []const u8) void,
    /// A step that may fail without the list being wrong (a catalog that is not there): its failure is not shown.
    optional: bool = false,
    /// Runs when the command failed (so state kept between two steps, such as a signature, is not left for the next repository).
    on_fail: ?*const fn () void = null,
};

pub const Provider = struct {
    source: Source,
    /// The group in store.toml that holds its settings (`[apk] repositories = [...]`).
    name: [:0]const u8,
    /// Whether this system has the tool. Without it the provider is not used at all.
    available: *const fn () bool,
    /// The commands that read the packages, in order. Everything allocated goes in `arena`, which the store
    /// frees when the load ends. `repositories` are the ones the user set in store.toml (may be empty).
    steps: *const fn (arena: std.mem.Allocator, repositories: []const []const u8) std.mem.Allocator.Error![]const Step,
    /// Called once after the last step: reconcile what the steps found.
    finish: *const fn (b: *Builder) void,
    /// The command that installs, removes or upgrades. `id` is an `App.id` (unused by `upgrade_all`).
    change: *const fn (arena: std.mem.Allocator, repositories: []const []const u8, action: Action, id: []const u8) std.mem.Allocator.Error!Change,
    /// A command that changes nothing and prints a "Remv name" line for each package a removal would take.
    removal_preview: ?*const fn (arena: std.mem.Allocator, id: []const u8) std.mem.Allocator.Error![]const []const u8 = null,
};

/// The list a load builds. Its strings live in its arena; it is freed whole when a newer list replaces it.
/// `text` with every byte that is not valid UTF-8 turned into "?", or null when it was valid already. A JSON
/// parser refuses a whole list for one such byte (an old package's description in Latin-1), and the list is
/// worth more than the one name.
pub fn withoutBadUtf8(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?[]u8 {
    if (std.unicode.utf8ValidateSlice(text)) return null;
    const out = try gpa.dupe(u8, text);
    var i: usize = 0;
    while (i < out.len) {
        const n = std.unicode.utf8ByteSequenceLength(out[i]) catch {
            out[i] = '?';
            i += 1;
            continue;
        };
        if (i + n <= out.len and std.unicode.utf8ValidateSlice(out[i .. i + n])) {
            i += n;
        } else {
            out[i] = '?';
            i += 1;
        }
    }
    return out;
}

test "one bad byte does not spoil a whole list" {
    const gpa = std.testing.allocator;
    try std.testing.expect((try withoutBadUtf8(gpa, "caf\xc3\xa9")) == null);
    const fixed = (try withoutBadUtf8(gpa, "caf\xe9 ok \xc3")).?;
    defer gpa.free(fixed);
    try std.testing.expectEqualStrings("caf? ok ?", fixed);
}

pub const Builder = struct {
    arena: std.heap.ArenaAllocator,
    apps: std.ArrayList(App) = .empty,
    by_id: std.StringHashMapUnmanaged(usize) = .empty,
    /// A source's catalog was read: it decides what is an app.
    have_catalog: bool = false,
    /// How many sources' catalogs were read (apk: one per repository).
    catalogs_read: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Builder {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Builder) void {
        self.arena.deinit();
    }

    pub fn allocator(self: *Builder) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn dupe(self: *Builder, text: []const u8) []const u8 {
        return self.allocator().dupe(u8, text) catch "";
    }

    /// Adds `app` (strings must already be in the arena); a second one with the same ID and source is ignored.
    pub fn add(self: *Builder, app: App) void {
        const a = self.allocator();
        var key_buf: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{d}:{s}", .{ @intFromEnum(app.source), app.id }) catch return;
        if (self.by_id.contains(key)) return;
        const owned = a.dupe(u8, key) catch return;
        self.apps.append(a, app) catch return;
        self.by_id.put(a, owned, self.apps.items.len - 1) catch {};
    }

    pub fn find(self: *Builder, source: Source, id: []const u8) ?*App {
        var key_buf: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{d}:{s}", .{ @intFromEnum(source), id }) catch return null;
        const i = self.by_id.get(key) orelse return null;
        return &self.apps.items[i];
    }
};

/// Sample apps for the tests and for `DKDE_STORE_SAMPLE=1` (a look at the window without any package tool).
pub const sample = [_]App{
    .{ .id = "pinta", .name = "Pinta", .summary = "Simple image editor", .source = .apk, .category = .graphics, .version = "3.0", .license = "MIT", .size_kb = 18000 },
    .{ .id = "com.github.PintaProject.Pinta", .name = "Pinta", .summary = "Simple image editor", .source = .flatpak, .category = .graphics, .version = "3.0", .size_kb = 55000, .installed = true },
    .{ .id = "firefox", .name = "Firefox", .summary = "Web browser", .source = .apk, .category = .internet, .version = "150.0", .license = "MPL-2.0", .size_kb = 260000, .installed = true, .update_available = true },
    .{ .id = "libreoffice", .name = "LibreOffice", .summary = "Office suite", .source = .apk, .category = .office, .version = "26.2", .license = "MPL-2.0", .size_kb = 900000 },
    .{ .id = "com.valvesoftware.Steam", .name = "Steam", .summary = "Game store and launcher", .source = .flatpak, .category = .games, .installed = true, .license = "LicenseRef-Proprietary", .freedom = .nonfree, .free_reason = "The client is proprietary software." },
    .{ .id = "mpv", .name = "mpv", .summary = "Video player", .source = .apk, .category = .media, .version = "0.40", .license = "GPL-2.0-or-later", .size_kb = 4000 },
};

test "a category narrows the list" {
    const got = try select(std.testing.allocator, &sample, .{ .view = .{ .category = .graphics } });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    // apk first when the name is shared.
    try std.testing.expectEqual(Source.apk, sample[got[0]].source);
}

test "search needs every word, in any of name, summary or id, ignoring case" {
    const a = std.testing.allocator;
    const one = try select(a, &sample, .{ .query = "VIDEO player" });
    defer a.free(one);
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expectEqualStrings("mpv", sample[one[0]].id);
    const by_id = try select(a, &sample, .{ .query = "valvesoftware" });
    defer a.free(by_id);
    try std.testing.expectEqual(@as(usize, 1), by_id.len);
    const none = try select(a, &sample, .{ .query = "video zzz" });
    defer a.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "installed and updates views" {
    try std.testing.expectEqual(@as(usize, 3), count(&sample, .installed));
    try std.testing.expectEqual(@as(usize, 1), count(&sample, .updates));
}

test "the same app from the other source" {
    try std.testing.expectEqual(@as(?usize, 1), alsoOn(&sample, 0));
    try std.testing.expectEqual(@as(?usize, 0), alsoOn(&sample, 1));
    try std.testing.expectEqual(@as(?usize, null), alsoOn(&sample, 2));
}

test "text that does not fit is cut, not dropped" {
    var small: [16]u8 = undefined;
    try std.testing.expectEqualStrings("short", fitPrintZ(&small, "{s}", .{"short"}));
    const cut = fitPrintZ(&small, "{s}  ·  {s}", .{ "a long summary that cannot fit", "Flathub" });
    try std.testing.expect(cut.len < small.len);
    try std.testing.expect(std.mem.endsWith(u8, cut, "\u{2026}"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
    try std.testing.expectEqual(@as(u8, 0), cut.ptr[cut.len]);
    // A multi-byte character at the cut is not split.
    const wide = fitPrintZ(&small, "{s}", .{"ééééééééééééééééé"});
    try std.testing.expect(std.unicode.utf8ValidateSlice(wide));
    // Exactly full still prints whole.
    try std.testing.expectEqualStrings("123456789012345", fitPrintZ(&small, "{s}", .{"123456789012345"}));
}

test "copies are cut at a character and end with a zero" {
    var b: [6]u8 = undefined;
    try std.testing.expectEqualStrings("abc", copyZ(&b, "abc"));
    try std.testing.expectEqualStrings("abcde", copyZ(&b, "abcdefgh"));
    // "éé" is 4 bytes; with room for 5 the second é (bytes 2-3) fits, a third would not be split.
    try std.testing.expectEqualStrings("\u{e9}\u{e9}", copyZ(&b, "\u{e9}\u{e9}\u{e9}"));
    try std.testing.expectEqual(@as(u8, 0), copyZ(&b, "abcdefgh").ptr[5]);
}

test "a read requested while one runs is repeated once" {
    var g: LoadGate = .{};
    try std.testing.expect(g.request());
    try std.testing.expect(!g.request());
    try std.testing.expect(!g.request());
    try std.testing.expect(g.finished()); // a repeat is due
    try std.testing.expect(g.request()); // and it may start
    try std.testing.expect(!g.finished()); // nothing asked meanwhile: idle
    try std.testing.expect(g.request());
}

test "the same app under different spellings" {
    const apps = [_]App{
        .{ .id = "chocolate-doom", .name = "chocolate-doom", .summary = "", .source = .apk, .category = .games },
        .{ .id = "org.chocolate_doom.ChocolateDoom", .name = "ChocolateDoom", .summary = "", .source = .flatpak, .category = .games },
        .{ .id = "krita", .name = "Krita (suite)", .summary = "", .source = .apk, .category = .graphics },
        .{ .id = "org.kde.krita", .name = "Digital Painting", .summary = "", .source = .flatpak, .category = .graphics },
        .{ .id = "ab", .name = "ab", .summary = "", .source = .apk, .category = .other },
        .{ .id = "org.x.ab", .name = "Ab", .summary = "", .source = .flatpak, .category = .other },
    };
    try std.testing.expectEqual(@as(?usize, 1), alsoOn(&apps, 0));
    try std.testing.expectEqual(@as(?usize, 0), alsoOn(&apps, 1));
    try std.testing.expectEqual(@as(?usize, 3), alsoOn(&apps, 2));
    // Two-letter keys are too short to trust.
    try std.testing.expectEqual(@as(?usize, null), alsoOn(&apps, 4));
}

test "sorted by name, ignoring case" {
    const got = try select(std.testing.allocator, &sample, .{});
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("Firefox", sample[got[0]].name);
    try std.testing.expectEqualStrings("mpv", sample[got[2]].name);
}

test "the app to remove is found by identity after the list changed" {
    const before = [_]App{
        .{ .id = "a", .name = "A", .summary = "", .source = .apk, .category = .graphics, .installed = true },
        .{ .id = "b", .name = "B", .summary = "", .source = .apk, .category = .graphics, .installed = true },
    };
    try std.testing.expectEqual(@as(?usize, 1), installedIndex(&before, .apk, "b"));
    try std.testing.expectEqual(@as(?usize, 0), installedIndex(before[1..], .apk, "b"));
    try std.testing.expectEqual(@as(?usize, null), installedIndex(before[0..1], .apk, "b"));
    try std.testing.expectEqual(@as(?usize, null), installedIndex(&before, .flatpak, "b"));
}

test "the freedom filter" {
    const free: App = .{ .id = "a", .name = "a", .summary = "", .source = .apk, .category = .other, .freedom = .free };
    const non: App = .{ .id = "b", .name = "b", .summary = "", .source = .apk, .category = .other, .freedom = .nonfree };
    const unknown: App = .{ .id = "c", .name = "c", .summary = "", .source = .apk, .category = .other };
    var f: Filter = .{ .freedom = .all };
    try std.testing.expect(matches(free, f) and matches(non, f) and matches(unknown, f));
    f.freedom = .free_only;
    try std.testing.expect(matches(free, f) and !matches(non, f) and !matches(unknown, f));
    f.freedom = .hide_nonfree;
    try std.testing.expect(matches(free, f) and !matches(non, f) and matches(unknown, f));
    try std.testing.expectEqual(FreedomFilter.hide_nonfree, FreedomFilter.parse("hide_nonfree"));
    try std.testing.expectEqual(FreedomFilter.all, FreedomFilter.parse("banana"));
}
