// SPDX-License-Identifier: GPL-2.0-or-later
//! CalDAV accounts: where they are kept, where their passwords are kept, and how one is synced.
//!
//! An account is a `["caldav.ID"]` group in dkde.toml: a name, the address of one calendar, the user name,
//! on/off and a colour. The PASSWORD IS NOT IN ANY dkde FILE: it is stored in the desktop's keyring (the
//! freedesktop Secret Service: GNOME Keyring, KeePassXC, KWallet's bridge), through the session bus. No keyring,
//! no sync: nothing falls back to writing a password to disk.
//!
//! The synced events live in calendar.toml as a local calendar `cal.ID` (made when the account first syncs).

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gio = @import("gio2");
const config_mod = @import("config.zig");
const events = @import("events.zig");
const ics = @import("ics.zig");
const davsync = @import("davsync.zig");

pub const group_prefix = "caldav.";

pub const Account = struct {
    /// Letters, digits, '-' and '_' only: it becomes a group name, a file name and the local calendar's id.
    id: []const u8,
    name: []const u8,
    /// The address of the calendar itself, ending in '/'.
    url: []const u8,
    user: []const u8,
    enabled: bool = true,
    color: events.Color = .default,
};

pub const Accounts = struct {
    arena: std.heap.ArenaAllocator,
    items: []Account,

    pub fn deinit(self: *Accounts) void {
        self.arena.deinit();
    }
};

pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 40) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

/// What the person typed as an address, made ready: https (or loopback http), a trailing '/'. Null when unusable.
pub fn normalizeUrl(allocator: std.mem.Allocator, typed: []const u8) !?[]u8 {
    const t = std.mem.trim(u8, typed, " \t\r\n");
    if (t.len == 0 or t.len > 2000) return null;
    const dav = @import("dav.zig");
    _ = dav.target(t) catch return null;
    const cut = std.mem.indexOfAny(u8, t, "?#") orelse t.len;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, t[0..cut]);
    if (out.items[out.items.len - 1] != '/') try out.append(allocator, '/');
    return try out.toOwnedSlice(allocator);
}

pub fn loadAccounts(allocator: std.mem.Allocator, cfg: *const config_mod.Config) !Accounts {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const ids = try cfg.groupsWithPrefix(allocator, group_prefix);
    defer config_mod.freeStringList(allocator, ids);
    var items: std.ArrayList(Account) = .empty;
    for (ids) |id| {
        if (!validId(id)) continue;
        const group = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ group_prefix, id }, 0);
        defer allocator.free(group);
        const url = try cfg.getString(a, group, "url", "");
        const user = try cfg.getString(a, group, "user", "");
        if (url.len == 0 or user.len == 0) continue;
        const color_text = try cfg.getString(allocator, group, "color", "default");
        defer allocator.free(color_text);
        const name = try cfg.getString(a, group, "name", "");
        try items.append(a, .{
            .id = try a.dupe(u8, id),
            .name = if (name.len > 0) name else try a.dupe(u8, id),
            .url = url,
            .user = user,
            .enabled = cfg.getBool(group, "enabled", true),
            .color = events.Color.parse(color_text),
        });
    }
    return .{ .arena = arena, .items = try items.toOwnedSlice(a) };
}

pub fn saveAccount(allocator: std.mem.Allocator, cfg: *config_mod.Config, acct: Account) !void {
    if (!validId(acct.id)) return error.BadId;
    const group = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ group_prefix, acct.id }, 0);
    defer allocator.free(group);
    inline for (.{ .{ "name", acct.name }, .{ "url", acct.url }, .{ "user", acct.user }, .{ "color", acct.color.name() } }) |kv| {
        const v = try allocator.dupeSentinel(u8, kv[1], 0);
        defer allocator.free(v);
        try cfg.setString(group, kv[0], v);
    }
    try cfg.setBool(group, "enabled", acct.enabled);
}

/// Removes the account, its sync state and its password. The events already synced stay in the calendar.
pub fn removeAccount(allocator: std.mem.Allocator, cfg: *config_mod.Config, id: []const u8) !void {
    try removeAccountKeepingPassword(allocator, cfg, id);
    forgetPassword(id) catch {};
}

/// `removeAccount` without the keyring call, which can wait for a locked or slow keyring: a window runs
/// `forgetPassword` away from itself afterwards.
pub fn removeAccountKeepingPassword(allocator: std.mem.Allocator, cfg: *config_mod.Config, id: []const u8) !void {
    if (!validId(id)) return error.BadId;
    const group = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ group_prefix, id }, 0);
    defer allocator.free(group);
    try cfg.removeGroup(group);
    if (statePath(allocator, id)) |p| {
        defer allocator.free(p);
        if (allocator.dupeSentinel(u8, p, 0)) |z| {
            defer allocator.free(z);
            _ = std.c.unlink(z);
        } else |_| {}
    } else |_| {}
}

/// Where the state of an account is kept: not in the cache, which may be cleared at any time, and without it
/// everything here looks new. An older state found in the cache is moved over.
pub fn statePath(allocator: std.mem.Allocator, id: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(allocator, "{s}/dkde/caldav/{s}.state", .{ std.mem.span(glib.getUserStateDir()), id });
    errdefer allocator.free(path);
    const old = try std.fmt.allocPrint(allocator, "{s}/dkde/caldav/{s}.state", .{ std.mem.span(glib.getUserCacheDir()), id });
    defer allocator.free(old);
    const fsio = @import("fsio.zig");
    if (!fsio.exists(path) and fsio.exists(old)) {
        fsio.makePath(std.fs.path.dirname(path).?) catch {};
        std.Io.Dir.renameAbsolute(old, path, fsio.io()) catch |err| std.log.warn("caldav state of {s} not moved: {s}", .{ id, @errorName(err) });
    }
    return path;
}

// ---- the keyring (freedesktop Secret Service) --------------------------------------------------

pub const KeyError = error{ NoKeyring, Locked, NotFound, KeyringFailed, BadId, EmptyPassword, OutOfMemory };

const ss_name = "org.freedesktop.secrets";
const ss_path = "/org/freedesktop/secrets";
const ss_service = "org.freedesktop.Secret.Service";
const ss_collection = "/org/freedesktop/secrets/aliases/default";

const Session = struct {
    connection: *gio.DBusConnection,
    path: [:0]u8,

    fn open(allocator: std.mem.Allocator) KeyError!Session {
        const connection = gio.busGetSync(.session, null, null) orelse return error.NoKeyring;
        errdefer connection.as(gobject.Object).unref();
        const params = glib.Variant.parse(null, "('plain', <''>)", null, null, null) orelse return error.KeyringFailed;
        const reply_type = glib.VariantType.new("(vo)");
        defer reply_type.free();
        const reply = connection.callSync(ss_name, ss_path, ss_service, "OpenSession", params, reply_type, .{}, 5000, null, null) orelse return error.NoKeyring;
        defer reply.unref();
        const p = reply.getChildValue(1);
        defer p.unref();
        const path = allocator.dupeSentinel(u8, std.mem.span(p.getString(null)), 0) catch {
            // The session was opened; do not leave it open on the service.
            if (connection.callSync(ss_name, std.mem.span(p.getString(null)), "org.freedesktop.Secret.Session", "Close", null, null, .{}, 2000, null, null)) |r| r.unref();
            return error.OutOfMemory;
        };
        return .{ .connection = connection, .path = path };
    }

    fn close(self: *Session, allocator: std.mem.Allocator) void {
        if (self.connection.callSync(ss_name, self.path, "org.freedesktop.Secret.Session", "Close", null, null, .{}, 2000, null, null)) |r| r.unref();
        allocator.free(self.path);
        self.connection.as(gobject.Object).unref();
    }
};

fn attributeText(allocator: std.mem.Allocator, id: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator, "{{'application': 'dkde-calendar', 'account': '{s}'}}", .{id}, 0);
}

/// Stores `password` for account `id`, replacing an older one.
pub fn storePassword(allocator: std.mem.Allocator, id: []const u8, password: []const u8) KeyError!void {
    if (!validId(id)) return error.BadId;
    if (password.len == 0 or password.len > 1024) return error.EmptyPassword;
    var session = try Session.open(allocator);
    defer session.close(allocator);
    var text: std.ArrayList(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, text.items);
        text.deinit(allocator);
    }
    const attrs = try attributeText(allocator, id);
    defer allocator.free(attrs);
    text.print(allocator, "({{'org.freedesktop.Secret.Item.Label': <'dkde calendar {s}'>, 'org.freedesktop.Secret.Item.Attributes': <{s}>}}, (objectpath '{s}', @ay [], @ay [", .{ id, attrs, session.path }) catch return error.OutOfMemory;
    for (password, 0..) |c, i| text.print(allocator, "{s}0x{x:0>2}", .{ if (i == 0) "" else ", ", c }) catch return error.OutOfMemory;
    text.appendSlice(allocator, "], 'text/plain'), true)") catch return error.OutOfMemory;
    text.append(allocator, 0) catch return error.OutOfMemory;
    const params = glib.Variant.parse(null, @ptrCast(text.items.ptr), null, null, null) orelse return error.KeyringFailed;
    const reply_type = glib.VariantType.new("(oo)");
    defer reply_type.free();
    var err: ?*glib.Error = null;
    const reply = session.connection.callSync(ss_name, ss_collection, "org.freedesktop.Secret.Collection", "CreateItem", params, reply_type, .{}, 8000, null, &err) orelse {
        defer if (err) |e| e.free();
        if (err) |e| if (e.f_message) |m| if (std.mem.indexOf(u8, std.mem.span(m), "ocked") != null) return error.Locked;
        return error.KeyringFailed;
    };
    defer reply.unref();
    // A prompt would be needed when the keyring is locked; none is shown from here.
    const prompt = reply.getChildValue(1);
    defer prompt.unref();
    if (!std.mem.eql(u8, std.mem.span(prompt.getString(null)), "/")) return error.Locked;
}

/// The password stored for `id`. The caller frees it (zero it first).
pub fn lookupPassword(allocator: std.mem.Allocator, id: []const u8) KeyError![]u8 {
    if (!validId(id)) return error.BadId;
    var session = try Session.open(allocator);
    defer session.close(allocator);
    const attrs = try attributeText(allocator, id);
    defer allocator.free(attrs);
    const ptext = try std.fmt.allocPrintSentinel(allocator, "({s},)", .{attrs}, 0);
    defer allocator.free(ptext);
    const params = glib.Variant.parse(null, ptext, null, null, null) orelse return error.KeyringFailed;
    const reply_type = glib.VariantType.new("(aoao)");
    defer reply_type.free();
    const found = session.connection.callSync(ss_name, ss_path, ss_service, "SearchItems", params, reply_type, .{}, 5000, null, null) orelse return error.KeyringFailed;
    defer found.unref();
    const open_list = found.getChildValue(0);
    defer open_list.unref();
    const locked_list = found.getChildValue(1);
    defer locked_list.unref();
    if (open_list.nChildren() == 0) return if (locked_list.nChildren() > 0) error.Locked else error.NotFound;
    const item = open_list.getChildValue(0);
    defer item.unref();
    const item_path = try allocator.dupeSentinel(u8, std.mem.span(item.getString(null)), 0);
    defer allocator.free(item_path);
    const sess_text = try std.fmt.allocPrintSentinel(allocator, "(objectpath '{s}',)", .{session.path}, 0);
    defer allocator.free(sess_text);
    const gp = glib.Variant.parse(null, sess_text, null, null, null) orelse return error.KeyringFailed;
    const secret_type = glib.VariantType.new("((oayays))");
    defer secret_type.free();
    const secret_reply = session.connection.callSync(ss_name, item_path, "org.freedesktop.Secret.Item", "GetSecret", gp, secret_type, .{}, 5000, null, null) orelse return error.KeyringFailed;
    defer secret_reply.unref();
    const secret = secret_reply.getChildValue(0);
    defer secret.unref();
    const value = secret.getChildValue(2);
    defer value.unref();
    var n: usize = 0;
    const raw: [*]const u8 = @ptrCast(value.getFixedArray(&n, 1));
    if (n == 0 or n > 4096) return error.NotFound;
    return try allocator.dupe(u8, raw[0..n]);
}

/// Removes the stored password of `id` (nothing happens when there is none).
pub fn forgetPassword(id: []const u8) KeyError!void {
    const allocator = std.heap.c_allocator;
    if (!validId(id)) return error.BadId;
    var session = try Session.open(allocator);
    defer session.close(allocator);
    const attrs = try attributeText(allocator, id);
    defer allocator.free(attrs);
    const ptext = try std.fmt.allocPrintSentinel(allocator, "({s},)", .{attrs}, 0);
    defer allocator.free(ptext);
    const params = glib.Variant.parse(null, ptext, null, null, null) orelse return error.KeyringFailed;
    const reply_type = glib.VariantType.new("(aoao)");
    defer reply_type.free();
    const found = session.connection.callSync(ss_name, ss_path, ss_service, "SearchItems", params, reply_type, .{}, 5000, null, null) orelse return error.KeyringFailed;
    defer found.unref();
    inline for (.{ 0, 1 }) |which| {
        const list = found.getChildValue(which);
        defer list.unref();
        var i: usize = 0;
        while (i < list.nChildren()) : (i += 1) {
            const item = list.getChildValue(i);
            defer item.unref();
            const p = try allocator.dupeSentinel(u8, std.mem.span(item.getString(null)), 0);
            defer allocator.free(p);
            if (session.connection.callSync(ss_name, p, "org.freedesktop.Secret.Item", "Delete", null, null, .{}, 5000, null, null)) |r| r.unref();
        }
    }
}

pub fn describeKey(err: anyerror) []const u8 {
    return switch (err) {
        error.NoKeyring => "No keyring is running to keep the password in (GNOME Keyring, KeePassXC or another Secret Service).",
        error.Locked => "The keyring is locked. Unlock it (signing in again usually does) and try again.",
        error.NotFound => "No password is stored for this account. Enter it again in Settings > Online accounts.",
        error.EmptyPassword => "Enter the password.",
        else => "The keyring could not be used.",
    };
}

// ---- syncing ----------------------------------------------------------------------------------

pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.AuthFailed => "The server refused the user name or password.",
        error.NoSuchCalendar => "The server has no calendar at that address.",
        error.ServerError => "The server answered with an error.",
        error.BadAddress, error.BadUrl, error.NotHttps => "The calendar address must start with https:// and end in the calendar's own path.",
        error.MalformedConfig => "calendar.toml could not be read.",
        error.NoKeyring, error.Locked, error.NotFound, error.KeyringFailed, error.EmptyPassword => describeKey(err),
        error.TimedOut => "The server did not answer in time.",
        else => "The calendar could not be synced.",
    };
}

/// Makes sure the local calendar of the account exists. The account's name and colour are applied when they are
/// new to it, not at every sync: a change made in Manage calendars stays.
fn ensureCalendar(allocator: std.mem.Allocator, cal_cfg: *config_mod.Config, acct: Account) !void {
    const group = try std.fmt.allocPrintSentinel(allocator, "cal.{s}", .{acct.id}, 0);
    defer allocator.free(group);
    const name = try allocator.dupeSentinel(u8, acct.name, 0);
    defer allocator.free(name);
    const color = try allocator.dupeSentinel(u8, acct.color.name(), 0);
    defer allocator.free(color);
    const pairs = [_]struct { key: [:0]const u8, applied: [:0]const u8, value: [:0]const u8 }{
        .{ .key = "name", .applied = "account-name", .value = name },
        .{ .key = "color", .applied = "account-color", .value = color },
    };
    for (pairs) |pair| {
        const before = try cal_cfg.getString(allocator, group, pair.applied, "");
        defer allocator.free(before);
        if (std.mem.eql(u8, before, pair.value)) continue;
        const current = try cal_cfg.getString(allocator, group, pair.key, "");
        defer allocator.free(current);
        // A calendar from before this was remembered keeps what it has.
        if (current.len == 0 or before.len > 0) try cal_cfg.setString(group, pair.key, pair.value);
        try cal_cfg.setString(group, pair.applied, pair.value);
    }
}

/// Syncs one account into `cal_cfg` (calendar.toml). Run it away from the window: it waits for the network.
pub fn syncAccount(allocator: std.mem.Allocator, cal_cfg: *config_mod.Config, acct: Account, utc_to_local: ?ics.UtcToLocal) !davsync.Result {
    const pw = try lookupPassword(allocator, acct.id);
    defer {
        std.crypto.secureZero(u8, pw);
        allocator.free(pw);
    }
    try ensureCalendar(allocator, cal_cfg, acct);
    const now = glib.DateTime.newNowUtc() orelse return error.NoClock;
    defer now.unref();
    const stamp = now.format("%Y%m%dT%H%M%SZ") orelse return error.NoClock;
    defer glib.free(stamp);
    const state = try statePath(allocator, acct.id);
    defer allocator.free(state);
    // The timeout of a request needs an Io that can run two things at once; the shared one cannot.
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    return davsync.run(allocator, threaded.io(), cal_cfg, .{ .id = acct.id, .url = acct.url, .user = acct.user }, pw, state, utc_to_local, std.mem.span(stamp));
}

// ---- tests ------------------------------------------------------------------------------------

test "addresses are made ready or refused" {
    const a = std.testing.allocator;
    const ok = (try normalizeUrl(a, "  https://cal.example.org/dav/ann/work  ")).?;
    defer a.free(ok);
    try std.testing.expectEqualStrings("https://cal.example.org/dav/ann/work/", ok);
    const q = (try normalizeUrl(a, "https://h/c/?x=1#f")).?;
    defer a.free(q);
    try std.testing.expectEqualStrings("https://h/c/", q);
    try std.testing.expect((try normalizeUrl(a, "http://cal.example.org/c/")) == null);
    try std.testing.expect((try normalizeUrl(a, "https://ann:pw@h/c/")) == null);
    try std.testing.expect((try normalizeUrl(a, "")) == null);
    try std.testing.expect((try normalizeUrl(a, "ftp://h/c/")) == null);
}

test "ids" {
    try std.testing.expect(validId("work-2"));
    try std.testing.expect(!validId("a b"));
    try std.testing.expect(!validId("x'y"));
    try std.testing.expect(!validId(""));
}

test "accounts round trip through dkde.toml" {
    const a = std.testing.allocator;
    var cfg: config_mod.Config = .{
        .allocator = a,
        .name = try a.dupe(u8, "dkde.toml"),
        .doc = try @import("toml").Document.init(a),
    };
    defer cfg.deinit();
    try saveAccount(a, &cfg, .{ .id = "work", .name = "Work", .url = "https://h/c/", .user = "ann", .enabled = false });
    var list = try loadAccounts(a, &cfg);
    defer list.deinit();
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    try std.testing.expectEqualStrings("ann", list.items[0].user);
    try std.testing.expect(!list.items[0].enabled);
    try std.testing.expectError(error.BadId, saveAccount(a, &cfg, .{ .id = "a'b", .name = "", .url = "", .user = "" }));
}

// A real keyring is needed for this one: run it in a private session bus with a throwaway gnome-keyring-daemon
// and set DKDE_KEYRING_TEST=1. It never touches the person's own keyring unless asked to run there.
test "the keyring keeps, finds and forgets a password" {
    if (std.c.getenv("DKDE_KEYRING_TEST") == null) return error.SkipZigTest;
    const a = std.testing.allocator;
    try storePassword(a, "kt1", "p'a\"ss w0rd");
    {
        const got = try lookupPassword(a, "kt1");
        defer a.free(got);
        try std.testing.expectEqualStrings("p'a\"ss w0rd", got);
    }
    try storePassword(a, "kt1", "second");
    {
        const got = try lookupPassword(a, "kt1");
        defer a.free(got);
        try std.testing.expectEqualStrings("second", got);
    }
    try forgetPassword("kt1");
    try std.testing.expectError(error.NotFound, lookupPassword(a, "kt1"));
}
