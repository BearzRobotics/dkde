// SPDX-License-Identifier: GPL-2.0-or-later
//! Finding a person's calendars on a CalDAV server from an address they were given (RFC 6764 / 4791 section 7):
//! the address may be the server, the user's principal, their calendar folder or one calendar. We ask where the
//! user's calendar folder is (current-user-principal, then calendar-home-set), then list the calendars in it.
//! Every step is an ordinary PROPFIND with the same sign-in; nothing is written.

const std = @import("std");
const dav = @import("dav.zig");
const davxml = @import("davxml.zig");

pub const max_found = 100;

pub const Found = struct { url: []u8, name: []u8 };

pub const Error = error{ AuthFailed, ServerError, NoCalendars, OtherServer } || dav.Error;

pub fn freeFound(allocator: std.mem.Allocator, list: []Found) void {
    for (list) |f| {
        allocator.free(f.url);
        allocator.free(f.name);
    }
    allocator.free(list);
}

/// "https://host[:port]" of an address.
fn origin(allocator: std.mem.Allocator, url: []const u8) Error![]u8 {
    const t = try dav.target(url);
    const bracket = std.mem.indexOfScalar(u8, t.host, ':') != null;
    const default_port: u16 = if (t.tls) 443 else 80;
    var port_buf: [8]u8 = undefined;
    const port = if (t.port == default_port) "" else std.fmt.bufPrint(&port_buf, ":{d}", .{t.port}) catch "";
    return std.fmt.allocPrint(allocator, "{s}://{s}{s}{s}{s}", .{
        if (t.tls) "https" else "http",
        if (bracket) "[" else "",
        t.host,
        if (bracket) "]" else "",
        port,
    });
}

/// Providers whose own servers answer from several hostnames (iCloud's calendar for one account lives on a numbered
/// host such as p01-caldav.icloud.com, reached from caldav.icloud.com). A server address on one of these may be
/// followed to another host of the same domain, and only there: the password goes with it.
const provider_domains = [_][]const u8{ "icloud.com", "fastmail.com" };

fn inDomain(host: []const u8, domain: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(host, domain)) return true;
    if (host.len <= domain.len + 1) return false;
    const cut = host.len - domain.len;
    return host[cut - 1] == '.' and std.ascii.eqlIgnoreCase(host[cut..], domain);
}

/// Whether both hosts belong to one of the known providers' own domains.
fn sameProvider(here: []const u8, there: []const u8) bool {
    for (provider_domains) |d| if (inDomain(here, d) and inDomain(there, d)) return true;
    return false;
}

/// The full address of what `href` names, as seen from `base_url`: an absolute path joins the server's origin; a
/// full address is kept only when it names that same server, because the password goes to it; a relative one
/// joins the base's folder.
fn resolve(allocator: std.mem.Allocator, base_url: []const u8, href: []const u8) Error![]u8 {
    if (href.len == 0) return error.ServerError;
    if (std.mem.indexOf(u8, href, "://") != null) {
        const there = try dav.target(href);
        const here = try dav.target(base_url);
        if (there.tls != here.tls or there.port != here.port) return error.OtherServer;
        // The same host, or another host of a known provider's own domain (still https, same port).
        if (!std.ascii.eqlIgnoreCase(there.host, here.host) and !(there.tls and sameProvider(here.host, there.host))) return error.OtherServer;
        return allocator.dupe(u8, href);
    }
    const o = try origin(allocator, base_url);
    defer allocator.free(o);
    if (href[0] == '/') return std.fmt.allocPrint(allocator, "{s}{s}", .{ o, href });
    const t = try dav.target(base_url);
    const dir_end = (std.mem.lastIndexOfScalar(u8, t.path, '/') orelse 0) + 1;
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ o, t.path[0..dir_end], href });
}

fn withSlash(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    if (url.len > 0 and url[url.len - 1] == '/') return allocator.dupe(u8, url);
    return std.fmt.allocPrint(allocator, "{s}/", .{url});
}

fn statusError(status: u16) Error {
    return switch (status) {
        401, 403 => error.AuthFailed,
        else => error.ServerError,
    };
}

fn propfind(a: std.mem.Allocator, io: std.Io, url: []const u8, creds: dav.Creds, depth: u8, body: []const u8) Error!davxml.Multistatus {
    var res = try dav.send(a, io, .{ .method = "PROPFIND", .url = url, .creds = creds, .depth = depth, .body = body, .content_type = "application/xml; charset=utf-8" });
    defer res.deinit();
    if (res.status != 207) return statusError(res.status);
    return davxml.parseMultistatus(a, res.body) catch return error.ServerError;
}

/// The calendars reachable from `url`. If `url` is itself a calendar, that is the answer. Otherwise the calendar
/// folder is found through the principal and its calendars listed. `NoCalendars` when there are none.
pub fn find(allocator: std.mem.Allocator, io: std.Io, url: []const u8, creds: dav.Creds) Error![]Found {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var out: std.ArrayList(Found) = .empty;
    // Not freeFound(out.items): that frees a slice shorter than the list's capacity, which the allocator rejects.
    errdefer {
        for (out.items) |f| {
            allocator.free(f.url);
            allocator.free(f.name);
        }
        out.deinit(allocator);
    }

    // 1. What is at the address itself?
    const first = try propfind(a, io, url, creds, 0, davxml.propfind_discover);
    if (first.items.len == 0) return error.ServerError;
    const here = first.items[0];
    if (here.is_calendar) {
        try add(allocator, &out, try withSlash(allocator, url), here.displayname);
        return out.toOwnedSlice(allocator);
    }

    // 2. Where are this user's calendars?
    var home_url: []const u8 = "";
    if (here.home_set.len > 0) {
        home_url = try resolve(a, url, here.home_set);
    } else {
        var principal_url: []const u8 = url;
        if (here.principal.len > 0) principal_url = try resolve(a, url, here.principal);
        const p = try propfind(a, io, principal_url, creds, 0, davxml.propfind_discover);
        if (p.items.len > 0 and p.items[0].home_set.len > 0) home_url = try resolve(a, principal_url, p.items[0].home_set);
    }
    if (home_url.len == 0) {
        // Servers that put calendars right under the address given.
        home_url = url;
    }

    // 3. The calendars in it.
    const listing = try propfind(a, io, home_url, creds, 1, davxml.propfind_collection);
    const home_with = try withSlash(a, home_url);
    for (listing.items) |item| {
        if (!item.is_calendar) continue;
        if (out.items.len >= max_found) break;
        const full = try withSlash(a, try resolve(a, home_url, item.href));
        // The folder listing itself is not one of its calendars.
        if (std.mem.eql(u8, full, home_with) and !item.is_collection) continue;
        try add(allocator, &out, try allocator.dupe(u8, full), item.displayname);
    }
    if (out.items.len == 0) return error.NoCalendars;
    return out.toOwnedSlice(allocator);
}

/// Adds a result, taking `url` (owned); a calendar without a name is named for the last part of its address.
fn add(allocator: std.mem.Allocator, out: *std.ArrayList(Found), url: []u8, displayname: []const u8) !void {
    errdefer allocator.free(url);
    var name: []const u8 = std.mem.trim(u8, displayname, " \t\r\n");
    if (name.len == 0) {
        const trimmed = std.mem.trimEnd(u8, url, "/");
        name = trimmed[(std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse 0) + 1 ..];
    }
    // At most 80 bytes, not through the middle of a character: the name is shown in a label.
    var cut = @min(name.len, 80);
    while (cut > 0 and cut < name.len and (name[cut] & 0xC0) == 0x80) cut -= 1;
    const copy = try allocator.dupe(u8, name[0..cut]);
    errdefer allocator.free(copy);
    try out.append(allocator, .{ .url = url, .name = copy });
}

test "a long name is cut at a character" {
    const a = std.testing.allocator;
    var out: std.ArrayList(Found) = .empty;
    defer {
        for (out.items) |f| {
            a.free(f.url);
            a.free(f.name);
        }
        out.deinit(a);
    }
    // 79 ASCII bytes, then a two-byte character that would straddle byte 80.
    var long: [83]u8 = undefined;
    @memset(long[0..79], 'a');
    @memcpy(long[79..], "\u{e9}\u{e9}");
    try add(a, &out, try a.dupe(u8, "https://h.example/c/"), &long);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.items[0].name));
    try std.testing.expectEqual(@as(usize, 79), out.items[0].name.len);
}

test "addresses are resolved against where they came from" {
    const a = std.testing.allocator;
    const x = try resolve(a, "https://h.example/dav/", "/home/ann/");
    defer a.free(x);
    try std.testing.expectEqualStrings("https://h.example/home/ann/", x);
    const y = try resolve(a, "https://h.example:8443/dav/x", "work/");
    defer a.free(y);
    try std.testing.expectEqualStrings("https://h.example:8443/dav/work/", y);
    const z = try resolve(a, "https://h.example/", "https://H.example:443/c/");
    defer a.free(z);
    try std.testing.expectEqualStrings("https://H.example:443/c/", z);
    try std.testing.expectError(error.OtherServer, resolve(a, "https://h.example/", "https://other.example/c/"));
    // iCloud answers from numbered hosts of its own domain; nothing else is followed, nor a look-alike.
    const icloud = try resolve(a, "https://caldav.icloud.com/", "https://p01-caldav.icloud.com:443/12345/calendars/");
    defer a.free(icloud);
    try std.testing.expectEqualStrings("https://p01-caldav.icloud.com:443/12345/calendars/", icloud);
    try std.testing.expectError(error.OtherServer, resolve(a, "https://caldav.icloud.com/", "https://p01-caldav.icloud.com.evil.example/c/"));
    try std.testing.expectError(error.OtherServer, resolve(a, "https://caldav.icloud.com/", "https://evilicloud.com/c/"));
    try std.testing.expectError(error.OtherServer, resolve(a, "https://caldav.icloud.com/", "https://p01-caldav.icloud.com:8443/c/"));
    // The server the person typed must itself be the provider: another server cannot send them to iCloud.
    try std.testing.expectError(error.OtherServer, resolve(a, "https://h.example/", "https://p01-caldav.icloud.com/c/"));
    try std.testing.expectError(error.NotHttps, resolve(a, "https://h.example/", "http://other.example/c/"));
    try std.testing.expectError(error.ServerError, resolve(a, "https://h.example/", ""));
}

test "finding calendars through the principal and the home folder, against the test server" {
    const a = std.testing.allocator;
    const davtest = @import("davtest.zig");
    const server = try davtest.Server.start(a);
    defer server.stop();
    var buf: [128]u8 = undefined;
    const base = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{server.port()});
    const creds: dav.Creds = .{ .user = "ann", .password = "s3cret" };
    const io = server.io();

    // From the server's root: principal, then home, then the two calendars (the inbox is a folder, not a calendar).
    const root_url = try std.fmt.allocPrint(a, "{s}/", .{base});
    defer a.free(root_url);
    const found = try find(a, io, root_url, creds);
    defer freeFound(a, found);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("Work", found[0].name);
    try std.testing.expect(std.mem.endsWith(u8, found[0].url, "/home/work/"));
    try std.testing.expectEqualStrings("personal", found[1].name); // no display name: named for its address

    // An address that is already a calendar is the answer by itself.
    const cal_url = try std.fmt.allocPrint(a, "{s}/cal/", .{base});
    defer a.free(cal_url);
    const one = try find(a, io, cal_url, creds);
    defer freeFound(a, one);
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expect(std.mem.endsWith(u8, one[0].url, "/cal/"));

    // A wrong password is its own error.
    try std.testing.expectError(error.AuthFailed, find(a, io, root_url, .{ .user = "ann", .password = "nope" }));
}
