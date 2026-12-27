// SPDX-License-Identifier: GPL-2.0-or-later
//! Pure parsing and checking for the network page: `nmcli -t` (terse) output, the
//! values typed into the address forms, and the dhcpcd.conf block used when
//! NetworkManager is not there. No GTK and no commands run here, so it is all tested.

const std = @import("std");

/// One line of `nmcli -t` output split into fields. ':' separates fields and is written
/// '\:' inside one; '\\' is a backslash. Fields are allocated from `a`.
pub fn splitTerse(a: std.mem.Allocator, line: []const u8, max_fields: usize) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '\\' and i + 1 < line.len) {
            i += 1;
            try cur.append(a, line[i]);
        } else if (c == ':' and out.items.len + 1 < max_fields) {
            try out.append(a, try cur.toOwnedSlice(a));
        } else try cur.append(a, c);
    }
    try out.append(a, try cur.toOwnedSlice(a));
    return out.toOwnedSlice(a);
}

fn field(f: [][]u8, i: usize) []const u8 {
    return if (i < f.len) f[i] else "";
}

pub const Device = struct { name: []const u8, kind: []const u8, state: []const u8, connection: []const u8 };

/// `nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status`, without loopback, bridges and
/// the Wi-Fi peer-to-peer helper nobody configures.
pub fn parseDevices(a: std.mem.Allocator, text: []const u8) ![]Device {
    var list: std.ArrayList(Device) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const f = try splitTerse(a, line, 4);
        const kind = field(f, 1);
        if (std.mem.eql(u8, kind, "loopback") or std.mem.eql(u8, kind, "bridge") or std.mem.eql(u8, kind, "wifi-p2p")) continue;
        try list.append(a, .{ .name = field(f, 0), .kind = kind, .state = field(f, 2), .connection = field(f, 3) });
    }
    return list.toOwnedSlice(a);
}

pub const Wifi = struct { in_use: bool, ssid: []const u8, signal: u8, security: []const u8 };

/// `nmcli -t -f IN-USE,SSID,SIGNAL,SECURITY device wifi list`: hidden networks left out, one entry
/// per name (the strongest), the one in use first and then by signal.
pub fn parseWifi(a: std.mem.Allocator, text: []const u8) ![]Wifi {
    var list: std.ArrayList(Wifi) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const f = try splitTerse(a, line, 4);
        const ssid = field(f, 1);
        if (ssid.len == 0) continue;
        const entry: Wifi = .{
            .in_use = std.mem.eql(u8, field(f, 0), "*"),
            .ssid = ssid,
            .signal = std.fmt.parseInt(u8, field(f, 2), 10) catch 0,
            .security = field(f, 3),
        };
        var merged = false;
        for (list.items) |*e| if (std.mem.eql(u8, e.ssid, ssid)) {
            if (entry.signal > e.signal) e.signal = entry.signal;
            e.in_use = e.in_use or entry.in_use;
            merged = true;
        };
        if (!merged) try list.append(a, entry);
    }
    std.mem.sort(Wifi, list.items, {}, struct {
        fn lt(_: void, x: Wifi, y: Wifi) bool {
            if (x.in_use != y.in_use) return x.in_use;
            return x.signal > y.signal;
        }
    }.lt);
    return list.toOwnedSlice(a);
}

/// A Wi-Fi network needs a password unless its security column is empty or "--".
pub fn isSecured(security: []const u8) bool {
    return security.len > 0 and !std.mem.eql(u8, security, "--");
}

pub const Connection = struct { name: []const u8, uuid: []const u8, kind: []const u8, device: []const u8 };

/// `nmcli -t -f NAME,UUID,TYPE,DEVICE connection show`, without loopback and bridges.
pub fn parseConnections(a: std.mem.Allocator, text: []const u8) ![]Connection {
    var list: std.ArrayList(Connection) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const f = try splitTerse(a, line, 4);
        const kind = field(f, 2);
        if (std.mem.eql(u8, kind, "loopback") or std.mem.eql(u8, kind, "bridge")) continue;
        if (field(f, 1).len == 0) continue;
        try list.append(a, .{ .name = field(f, 0), .uuid = field(f, 1), .kind = kind, .device = field(f, 3) });
    }
    return list.toOwnedSlice(a);
}

pub fn kindName(kind: []const u8) []const u8 {
    if (std.mem.eql(u8, kind, "802-11-wireless")) return "Wi-Fi";
    if (std.mem.eql(u8, kind, "802-3-ethernet")) return "Wired";
    if (std.mem.eql(u8, kind, "wireguard")) return "WireGuard";
    if (std.mem.eql(u8, kind, "vpn")) return "VPN";
    return kind;
}

/// A VPN profile: a WireGuard one, or one a NetworkManager VPN plug-in (OpenVPN and the like) runs.
pub fn isVpn(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "vpn") or std.mem.eql(u8, kind, "wireguard");
}

/// The `type` for `nmcli connection import` of a file, judged by its name and its first bytes, or null
/// for a file that is neither: ".conf" with an [Interface] section is WireGuard, ".ovpn" (or a ".conf"
/// with "remote" and "client"/"dev" lines) is OpenVPN.
pub fn importType(path: []const u8, head: []const u8) ?[]const u8 {
    if (std.ascii.endsWithIgnoreCase(path, ".ovpn")) return "openvpn";
    if (!std.ascii.endsWithIgnoreCase(path, ".conf")) return null;
    if (std.ascii.findIgnoreCase(head, "[Interface]") != null) return "wireguard";
    var lines = std.mem.splitScalar(u8, head, '\n');
    var remote = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "remote ") or std.mem.startsWith(u8, line, "client") or std.mem.startsWith(u8, line, "dev ")) remote = true;
    }
    return if (remote) "openvpn" else null;
}

/// Whether what `nmcli connection up` said means a secret (a password) is missing, so asking for it can help.
pub fn needsSecrets(why: []const u8) bool {
    for ([_][]const u8{ "secrets were required", "no secrets", "password", "authentication" }) |needle| {
        if (std.ascii.findIgnoreCase(why, needle) != null) return true;
    }
    return false;
}

test "VPN files are told apart" {
    try std.testing.expectEqualStrings("wireguard", importType("/x/wg0.conf", "[Interface]\nPrivateKey = a\n").?);
    try std.testing.expectEqualStrings("openvpn", importType("/x/work.ovpn", "client\n").?);
    try std.testing.expectEqualStrings("openvpn", importType("/x/work.conf", "client\ndev tun\nremote a.example 1194\n").?);
    try std.testing.expect(importType("/x/notes.txt", "[Interface]") == null);
    try std.testing.expect(importType("/x/a.conf", "hello\n") == null);
    try std.testing.expect(isVpn("wireguard") and isVpn("vpn") and !isVpn("802-3-ethernet"));
    try std.testing.expect(needsSecrets("Error: Connection activation failed: Secrets were required, but not provided"));
    try std.testing.expect(!needsSecrets("Error: unknown connection"));
}

/// The IP settings of one profile, as the form shows them.
pub const Ip = struct {
    /// "auto", "manual", "disabled"/"ignore", "link-local", ...
    method: []const u8 = "auto",
    /// "192.168.1.5/24", or several: "10.0.0.2/24, 10.0.0.3/24".
    address: []const u8 = "",
    gateway: []const u8 = "",
    /// Space separated.
    dns: []const u8 = "",
};

pub const Settings = struct {
    name: []const u8 = "",
    autoconnect: bool = true,
    v4: Ip = .{},
    v6: Ip = .{},
    /// "Only for resources on this network" (`ipv4.never-default`, `ipv6.never-default`): the connection is not
    /// given the default route, so only the traffic for its own network goes through it. For a VPN, no is
    /// "send all traffic through it".
    never_default4: bool = false,
    never_default6: bool = false,
    /// `vpn.service-type` of a VPN profile ("org.freedesktop.NetworkManager.openvpn"), empty for the rest.
    vpn_service: []const u8 = "",
    /// The user name stored in an OpenVPN profile (`username` in `vpn.data`); null when the form does not
    /// offer it (not an OpenVPN profile), empty when the profile has none.
    vpn_user: ?[]const u8 = null,
};

/// Whether the profile is one the OpenVPN plug-in runs (its `username` key is the one the form edits).
pub fn isOpenVpn(service: []const u8) bool {
    return std.mem.endsWith(u8, service, ".openvpn");
}

/// The `username` in a `vpn.data` value ("connection-type = password, remote = a:1194, username = alice").
pub fn vpnUsername(data: []const u8) []const u8 {
    var it = std.mem.splitSequence(u8, data, ", ");
    while (it.next()) |item| {
        if (std.mem.startsWith(u8, item, "username = ")) return item["username = ".len..];
    }
    return "";
}

pub const UserError = error{BadUserName};

/// A user name nmcli can write into `vpn.data`: "," and "=" would start another key, and a control
/// character or a very long name is not one.
pub fn checkUserName(name: []const u8) UserError!void {
    if (name.len > 128) return error.BadUserName;
    for (name) |c| if (c == ',' or c == '=' or c < 0x20 or c == 0x7f) return error.BadUserName;
}

/// `nmcli -t -f connection.autoconnect,ipv4.method,... connection show <uuid>`: "key:value" lines.
pub fn parseSettings(a: std.mem.Allocator, text: []const u8) !Settings {
    var s: Settings = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const f = try splitTerse(a, line, 2);
        if (f.len < 2) continue;
        const key = f[0];
        const value = std.mem.trim(u8, f[1], " ");
        if (std.mem.eql(u8, key, "connection.id")) s.name = value;
        if (std.mem.eql(u8, key, "connection.autoconnect")) s.autoconnect = !std.mem.eql(u8, value, "no");
        if (std.mem.eql(u8, key, "vpn.service-type")) s.vpn_service = value;
        if (std.mem.eql(u8, key, "vpn.data") and isOpenVpn(s.vpn_service)) s.vpn_user = vpnUsername(value);
        if (std.mem.eql(u8, key, "ipv4.never-default")) s.never_default4 = std.mem.eql(u8, value, "yes");
        if (std.mem.eql(u8, key, "ipv6.never-default")) s.never_default6 = std.mem.eql(u8, value, "yes");
        const is4 = std.mem.startsWith(u8, key, "ipv4.");
        const is6 = std.mem.startsWith(u8, key, "ipv6.");
        if (!is4 and !is6) continue;
        const ip: *Ip = if (is4) &s.v4 else &s.v6;
        const name = key[5..];
        if (std.mem.eql(u8, name, "method")) ip.method = value;
        if (std.mem.eql(u8, name, "addresses")) ip.address = value;
        if (std.mem.eql(u8, name, "gateway")) ip.gateway = if (std.mem.eql(u8, value, "--")) "" else value;
        if (std.mem.eql(u8, name, "dns")) {
            const out = try a.dupe(u8, value);
            for (out) |*c| if (c.* == ',') {
                c.* = ' ';
            };
            ip.dns = out;
        }
    }
    return s;
}

/// Whether a display output name (HDMI-A-1, eDP-1, DP-2) is safe to put between single quotes in a shell script.
pub fn safeOutputName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != ':' and c != '-') return false;
    return true;
}

test "output names that cannot break out of quotes" {
    try std.testing.expect(safeOutputName("HDMI-A-1"));
    try std.testing.expect(safeOutputName("eDP-1"));
    try std.testing.expect(!safeOutputName("x'; rm -rf ~; '"));
    try std.testing.expect(!safeOutputName(""));
}

// ---- values typed in the forms ------------------------------------------------------------------

pub const CheckError = error{ BadAddress, BadPrefix, BadGateway, BadDns, AddressNeeded, OneAddress };

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn validV4(s: []const u8) bool {
    var parts: usize = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |p| {
        parts += 1;
        if (p.len == 0 or p.len > 3 or !allDigits(p)) return false;
        const n = std.fmt.parseInt(u16, p, 10) catch return false;
        if (n > 255) return false;
    }
    return parts == 4;
}

fn validV6(s: []const u8) bool {
    if (s.len < 2 or s.len > 45) return false;
    for (s) |c| if (!std.ascii.isHex(c) and c != ':' and c != '.') return false;
    _ = std.Io.net.Ip6Address.parse(s, 0) catch return false;
    return true;
}

fn validIp(s: []const u8, v6: bool) bool {
    return if (v6) validV6(s) else validV4(s);
}

/// "192.168.1.5/24" (or an IPv6 address with its prefix); a bare IPv4 address gets /24 added by
/// the caller only if it asks, so here a missing prefix is an error.
pub fn checkAddress(s: []const u8, v6: bool) CheckError!void {
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return error.BadPrefix;
    if (!validIp(s[0..slash], v6)) return error.BadAddress;
    if (!allDigits(s[slash + 1 ..])) return error.BadPrefix;
    const prefix = std.fmt.parseInt(u8, s[slash + 1 ..], 10) catch return error.BadPrefix;
    if (prefix == 0 or prefix > (if (v6) @as(u8, 128) else 32)) return error.BadPrefix;
}

pub fn checkGateway(s: []const u8, v6: bool) CheckError!void {
    if (s.len == 0) return;
    if (!validIp(s, v6)) return error.BadGateway;
}

/// Space or comma separated server addresses; empty is fine.
pub fn checkDns(s: []const u8, v6: bool) CheckError!void {
    var it = std.mem.tokenizeAny(u8, s, " ,");
    while (it.next()) |tok| if (!validIp(tok, v6)) return error.BadDns;
}

/// The whole form for one family; `method` is "manual" for a fixed address.
pub fn checkIp(ip: Ip, v6: bool) CheckError!void {
    if (std.mem.eql(u8, ip.method, "manual")) {
        if (ip.address.len == 0) return error.AddressNeeded;
        try checkAddresses(ip.address, v6);
        try checkGateway(ip.gateway, v6);
    }
    try checkDns(ip.dns, v6);
}

/// `checkIp` for dhcpcd, which gets one `static ip_address=` value: several addresses are refused, not written.
pub fn checkIpDhcpcd(ip: Ip) CheckError!void {
    try checkIp(ip, false);
    if (std.mem.eql(u8, ip.method, "manual")) {
        var it = std.mem.tokenizeAny(u8, ip.address, " ,");
        _ = it.next();
        if (it.next() != null) return error.OneAddress;
    }
}

/// One address or several, separated by commas or spaces.
fn checkAddresses(s: []const u8, v6: bool) CheckError!void {
    var it = std.mem.tokenizeAny(u8, s, " ,");
    while (it.next()) |one| try checkAddress(one, v6);
}

/// Checks what `changes` would send. What stays as it was is not judged: a
/// profile may hold things this form would not write.
pub fn checkChanged(old: Ip, new: Ip, v6: bool) CheckError!void {
    const eql = std.mem.eql;
    const method = !eql(u8, old.method, new.method);
    const address = !eql(u8, old.address, new.address);
    const gateway = !eql(u8, old.gateway, new.gateway);
    if (eql(u8, new.method, "manual")) {
        if (method or address or gateway) {
            if (std.mem.trim(u8, new.address, " ,").len == 0) return error.AddressNeeded;
            try checkAddresses(new.address, v6);
            try checkGateway(new.gateway, v6);
        }
    } else if (!method) {
        if (address) try checkAddresses(new.address, v6);
        if (gateway) try checkGateway(new.gateway, v6);
    }
    if (!eql(u8, old.dns, new.dns)) try checkDns(new.dns, v6);
}

/// The "property value" pairs for `nmcli connection modify` that turn `old`
/// into `new`: only what was changed, so everything else stays as it is.
pub fn changes(a: std.mem.Allocator, old: Settings, new: Settings) ![]const []const u8 {
    const eql = std.mem.eql;
    var out: std.ArrayList([]const u8) = .empty;
    if (old.autoconnect != new.autoconnect) try out.appendSlice(a, &.{ "connection.autoconnect", if (new.autoconnect) "yes" else "no" });
    if (new.vpn_user) |user| if (!eql(u8, old.vpn_user orelse "", user)) {
        if (user.len == 0) try out.appendSlice(a, &.{ "-vpn.data", "username" }) else try out.appendSlice(a, &.{ "+vpn.data", try std.fmt.allocPrint(a, "username={s}", .{user}) });
    };
    if (old.never_default4 != new.never_default4) try out.appendSlice(a, &.{ "ipv4.never-default", if (new.never_default4) "yes" else "no" });
    if (old.never_default6 != new.never_default6) try out.appendSlice(a, &.{ "ipv6.never-default", if (new.never_default6) "yes" else "no" });
    inline for (.{ "v4", "v6" }, .{ "ipv4", "ipv6" }) |field_name, key| {
        const was: Ip = @field(old, field_name);
        const now: Ip = @field(new, field_name);
        const method = !eql(u8, was.method, now.method);
        // Another method than a fixed address takes the fixed address with it.
        const drop = method and !eql(u8, now.method, "manual");
        if (method) try out.appendSlice(a, &.{ key ++ ".method", now.method });
        if (drop or method or !eql(u8, was.address, now.address)) try out.appendSlice(a, &.{ key ++ ".addresses", if (drop) "" else now.address });
        if (drop or method or !eql(u8, was.gateway, now.gateway)) try out.appendSlice(a, &.{ key ++ ".gateway", if (drop) "" else now.gateway });
        if (!eql(u8, was.dns, now.dns)) {
            const dns = try a.dupe(u8, now.dns);
            for (dns) |*c| if (c.* == ',') {
                c.* = ' ';
            };
            try out.appendSlice(a, &.{ key ++ ".dns", dns, key ++ ".ignore-auto-dns", if (dns.len > 0) "yes" else "no" });
        }
    }
    return out.toOwnedSlice(a);
}

test "saving a connection sends only what was changed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old: Settings = .{
        .v4 = .{ .method = "shared", .address = "10.42.0.1/24, 10.42.1.1/24" },
        .v6 = .{ .method = "ignore", .dns = "fe80::1%eth0" },
    };
    try testing.expectEqual(@as(usize, 0), (try changes(a, old, old)).len);
    var new = old;
    new.autoconnect = false;
    try checkChanged(old.v6, new.v6, true);
    const one = try changes(a, old, new);
    try testing.expectEqual(@as(usize, 2), one.len);
    try testing.expectEqualStrings("connection.autoconnect", one[0]);
    new = old;
    new.v4.method = "auto";
    const two = try changes(a, old, new);
    const want = [_][]const u8{ "ipv4.method", "auto", "ipv4.addresses", "", "ipv4.gateway", "" };
    try testing.expectEqual(want.len, two.len);
    for (want, two) |w, got| try testing.expectEqualStrings(w, got);
    new = old;
    new.v4.method = "manual";
    try checkChanged(old.v4, new.v4, false);
    const three = try changes(a, old, new);
    try testing.expectEqualStrings("10.42.0.1/24, 10.42.1.1/24", three[3]);
    new.v4.address = "10.0.0.2/24, nonsense";
    try testing.expectError(error.BadPrefix, checkChanged(old.v4, new.v4, false));
}

pub fn describeCheck(e: CheckError) []const u8 {
    return switch (e) {
        error.BadAddress => "That is not a valid address.",
        error.BadPrefix => "Write the address with its prefix length, for example 192.168.1.20/24.",
        error.BadGateway => "The gateway is not a valid address.",
        error.BadDns => "A DNS server is not a valid address.",
        error.AddressNeeded => "A fixed address needs an address to use.",
        error.OneAddress => "dhcpcd takes one fixed address per interface here; remove the others.",
    };
}

/// `describeCheck` for the IPv6 form (the prefix example is an IPv6 one).
pub fn describeCheck6(e: CheckError) []const u8 {
    return switch (e) {
        error.BadAddress => "That is not a usable IPv6 address (no zone id, IPv4 form, loopback or multicast).",
        error.BadPrefix => "Write the address with its prefix length (1 to 128), for example fd00::20/64.",
        error.BadGateway => "The gateway is not a valid address.",
        error.BadDns => "A DNS server is not a plain IPv6 address.",
        error.AddressNeeded => "A fixed address needs an address to use.",
        error.OneAddress => "dhcpcd takes one fixed address per interface here; remove the others.",
    };
}

// ---- dhcpcd.conf (without NetworkManager) -----------------------------------------------------

/// The settings in dkde's marked block for `iface` in dhcpcd.conf, or null when there is none
/// (the interface uses DHCP).
pub fn parseDhcpcdBlock(text: []const u8, iface: []const u8) ?Ip {
    var begin_buf: [96]u8 = undefined;
    const begin = std.fmt.bufPrint(&begin_buf, "# dkde-static begin {s}", .{iface}) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var inside = false;
    var ip: Ip = .{ .method = "manual" };
    var found = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, begin)) {
            inside = true;
            found = true;
            continue;
        }
        if (inside and std.mem.startsWith(u8, line, "# dkde-static end")) break;
        if (!inside) continue;
        if (std.mem.startsWith(u8, line, "static ip_address=")) ip.address = line["static ip_address=".len..];
        if (std.mem.startsWith(u8, line, "static routers=")) ip.gateway = line["static routers=".len..];
        if (std.mem.startsWith(u8, line, "static domain_name_servers=")) ip.dns = line["static domain_name_servers=".len..];
    }
    return if (found) ip else null;
}

/// What dkde's block for `iface` holds, per family. `v4`/`v6` are "manual" with an address when that
/// family is fixed, "auto" when the block says nothing of it. For IPv6 `gateway` is never set: dhcpcd.conf(5)
/// has no static IPv6 router option (the router comes from router advertisements).
pub const DhcpcdFixed = struct {
    v4: Ip = .{ .method = "auto" },
    v6: Ip = .{ .method = "auto" },
};

/// The block for `iface`, both families; null when there is none (DHCP, and router advertisements).
/// Slices point into `text`, except `v4.dns` and `v6.dns`, which are cut from one line in two and
/// allocated with `a` (the caller frees both, or uses an arena).
pub fn parseDhcpcdFixed(a: std.mem.Allocator, text: []const u8, iface: []const u8) !?DhcpcdFixed {
    const old = parseDhcpcdBlock(text, iface) orelse return null;
    var out: DhcpcdFixed = .{};
    var begin_buf: [96]u8 = undefined;
    const begin = std.fmt.bufPrint(&begin_buf, "# dkde-static begin {s}", .{iface}) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var inside = false;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, begin)) {
            inside = true;
            continue;
        }
        if (inside and std.mem.startsWith(u8, line, "# dkde-static end")) break;
        if (inside and std.mem.startsWith(u8, line, "static ip6_address=")) {
            out.v6 = .{ .method = "manual", .address = line["static ip6_address=".len..] };
        }
    }
    if (old.address.len > 0) out.v4 = .{ .method = "manual", .address = old.address, .gateway = old.gateway };
    // One line holds the servers of both families.
    var v4dns: std.ArrayList(u8) = .empty;
    var v6dns: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, old.dns, " ,");
    while (it.next()) |tok| {
        const list = if (std.mem.indexOfScalar(u8, tok, ':') != null) &v6dns else &v4dns;
        if (list.items.len > 0) try list.append(a, ' ');
        try list.appendSlice(a, tok);
    }
    out.v4.dns = try v4dns.toOwnedSlice(a);
    out.v6.dns = try v6dns.toOwnedSlice(a);
    return out;
}

/// The block that makes `iface` use the fixed IPv4 address in `ip` (checked by `checkIp`).
pub fn dhcpcdBlock(a: std.mem.Allocator, iface: []const u8, ip: Ip) ![]u8 {
    return dhcpcdBlockBoth(a, iface, ip, .{});
}

/// The block for a fixed IPv4 address, a fixed IPv6 address, or both (each one only when its `method`
/// is "manual"; check them with `checkIp` and `checkFixedV6` first). dhcpcd.conf(5) names: `static
/// ip_address=`, `static routers=` and `static ip6_address=ADDRESS/PREFIX`; the DNS servers of both
/// families go on the one `static domain_name_servers=` line. There is no static IPv6 gateway option, so
/// none is written. A family that is not fixed keeps what dhcpcd gets for it (DHCP, router advertisements).
pub fn dhcpcdBlockBoth(a: std.mem.Allocator, iface: []const u8, v4: Ip, v6: Ip) ![]u8 {
    const fixed4 = std.mem.eql(u8, v4.method, "manual");
    const fixed6 = std.mem.eql(u8, v6.method, "manual");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "# dkde-static begin {s}\ninterface {s}\n", .{ iface, iface });
    if (fixed4) try out.print(a, "static ip_address={s}\n", .{v4.address});
    if (fixed6) try out.print(a, "static ip6_address={s}\n", .{v6.address});
    if (fixed4 and v4.gateway.len > 0) try out.print(a, "static routers={s}\n", .{v4.gateway});
    var first = true;
    for ([_]struct { on: bool, dns: []const u8 }{ .{ .on = fixed4, .dns = v4.dns }, .{ .on = fixed6, .dns = v6.dns } }) |fam| {
        if (!fam.on) continue;
        var it = std.mem.tokenizeAny(u8, fam.dns, " ,");
        while (it.next()) |tok| {
            try out.appendSlice(a, if (first) "static domain_name_servers=" else " ");
            try out.appendSlice(a, tok);
            first = false;
        }
    }
    if (!first) try out.append(a, '\n');
    try out.print(a, "# dkde-static end {s}\n", .{iface});
    return out.toOwnedSlice(a);
}

/// An IPv6 address that can be an interface's own fixed address: well formed (no zone id, no IPv4 tail),
/// not unspecified, loopback, multicast or IPv4-mapped.
pub fn plainV6(s: []const u8) bool {
    if (!validV6(s)) return false;
    if (std.mem.indexOfScalar(u8, s, '.') != null) return false;
    const addr = std.Io.net.Ip6Address.parse(s, 0) catch return false;
    const b = addr.bytes;
    if (b[0] == 0xff) return false;
    // ::ffff:a.b.c.d written in hex groups is an IPv4 address too.
    if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff) return false;
    var zero_to_14 = true;
    for (b[0..15]) |x| if (x != 0) {
        zero_to_14 = false;
        break;
    };
    if (zero_to_14 and (b[15] == 0 or b[15] == 1)) return false;
    return true;
}

/// The IPv6 form for dhcpcd.conf: a fixed address (one address, with its prefix) and DNS servers, all
/// plain IPv6. Nothing else is written, so nothing else is accepted.
pub fn checkFixedV6(ip: Ip) CheckError!void {
    if (std.mem.eql(u8, ip.method, "manual")) {
        if (ip.address.len == 0) return error.AddressNeeded;
        try checkAddress(ip.address, true);
        const slash = std.mem.indexOfScalar(u8, ip.address, '/').?;
        if (!plainV6(ip.address[0..slash])) return error.BadAddress;
    }
    var it = std.mem.tokenizeAny(u8, ip.dns, " ,");
    while (it.next()) |tok| if (!plainV6(tok)) return error.BadDns;
}

/// An interface name that is safe to put in a file and on a command line.
pub fn validIface(name: []const u8) bool {
    if (name.len == 0 or name.len > 15) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

// ---- tests ------------------------------------------------------------------------------------

const testing = std.testing;

test "terse fields: escaped colons and backslashes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const f = try splitTerse(arena.allocator(), "Cafe\\: 5G:AA\\\\BB:70:WPA2", 4);
    try testing.expectEqual(@as(usize, 4), f.len);
    try testing.expectEqualStrings("Cafe: 5G", f[0]);
    try testing.expectEqualStrings("AA\\BB", f[1]);
    try testing.expectEqualStrings("WPA2", f[3]);
    const two = try splitTerse(arena.allocator(), "ipv6.addresses:fe80::1/64", 2);
    try testing.expectEqualStrings("fe80::1/64", two[1]); // only the first colon splits
}

test "devices, wifi and connections" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dev = try parseDevices(a, "wlp1:wifi:connected:Home\nlo:loopback:connected (externally):lo\nvirbr0:bridge:connected:virbr0\np2p-dev-wlp1:wifi-p2p:disconnected:\neth0:ethernet:unavailable:\n");
    try testing.expectEqual(@as(usize, 2), dev.len);
    try testing.expectEqualStrings("Home", dev[0].connection);
    const w = try parseWifi(a, " :Home:40:WPA2\n*:Home:69:WPA2 WPA3\n:Cafe:80:--\n::50:WPA2\n");
    try testing.expectEqual(@as(usize, 2), w.len);
    try testing.expect(w[0].in_use and w[0].signal == 69); // in use first, strongest of its duplicates
    try testing.expect(!isSecured(w[1].security));
    try testing.expect(isSecured(w[0].security));
    const c = try parseConnections(a, "Home:aaaa-bbbb:802-11-wireless:wlp1\nlo:cccc:loopback:lo\nWired connection 1:dddd:802-3-ethernet:\n");
    try testing.expectEqual(@as(usize, 2), c.len);
    try testing.expectEqualStrings("Wired", kindName(c[1].kind));
}

test "profile settings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try parseSettings(arena.allocator(),
        \\connection.autoconnect:no
        \\ipv4.method:manual
        \\ipv4.addresses:192.168.1.5/24, 10.0.0.2/8
        \\ipv4.gateway:192.168.1.1
        \\ipv4.dns:1.1.1.1,8.8.8.8
        \\ipv6.method:auto
        \\ipv6.addresses:
        \\ipv6.gateway:--
        \\ipv6.dns:
    );
    try testing.expect(!s.autoconnect);
    try testing.expectEqualStrings("manual", s.v4.method);
    try testing.expectEqualStrings("192.168.1.5/24, 10.0.0.2/8", s.v4.address);
    try testing.expectEqualStrings("1.1.1.1 8.8.8.8", s.v4.dns);
    try testing.expectEqualStrings("", s.v6.gateway);
}

test "address checks" {
    try checkAddress("192.168.1.5/24", false);
    try testing.expectError(error.BadPrefix, checkAddress("192.168.1.5", false));
    try testing.expectError(error.BadPrefix, checkAddress("192.168.1.5/33", false));
    try testing.expectError(error.BadAddress, checkAddress("192.168.1.256/24", false));
    try testing.expectError(error.BadAddress, checkAddress("192.168.1/24", false));
    try testing.expectError(error.BadAddress, checkAddress("a b/24", false));
    try checkAddress("fd00::5/64", true);
    try testing.expectError(error.BadAddress, checkAddress("1.2.3.4/24", true));
    try checkGateway("", false);
    try checkGateway("192.168.1.1", false);
    try testing.expectError(error.BadGateway, checkGateway("router", false));
    try checkDns("1.1.1.1, 8.8.8.8", false);
    try testing.expectError(error.BadDns, checkDns("1.1.1.1 dns.example", false));
    try testing.expectError(error.AddressNeeded, checkIp(.{ .method = "manual" }, false));
    try checkIp(.{ .method = "auto", .dns = "9.9.9.9" }, false);
}

test "dhcpcd block round trip and iface names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const block = try dhcpcdBlock(a, "enp1s0", .{ .method = "manual", .address = "192.168.1.20/24", .gateway = "192.168.1.1", .dns = "1.1.1.1, 8.8.8.8" });
    try testing.expectEqualStrings("# dkde-static begin enp1s0\ninterface enp1s0\nstatic ip_address=192.168.1.20/24\nstatic routers=192.168.1.1\nstatic domain_name_servers=1.1.1.1 8.8.8.8\n# dkde-static end enp1s0\n", block);
    const file = try std.fmt.allocPrint(a, "hostname\n{s}option rapid_commit\n", .{block});
    const got = parseDhcpcdBlock(file, "enp1s0").?;
    try testing.expectEqualStrings("192.168.1.20/24", got.address);
    try testing.expectEqualStrings("192.168.1.1", got.gateway);
    try testing.expect(parseDhcpcdBlock(file, "wlp2s0") == null);
    try testing.expect(validIface("enp14s0"));
    try testing.expect(!validIface("a b"));
    try testing.expect(!validIface("../x"));
    try testing.expect(!validIface(""));
}

test "dhcpcd refuses several addresses" {
    try checkIpDhcpcd(.{ .method = "manual", .address = "10.0.0.2/24" });
    try testing.expectError(error.OneAddress, checkIpDhcpcd(.{ .method = "manual", .address = "10.0.0.2/24, 10.0.0.3/24" }));
    try testing.expectError(error.OneAddress, checkIpDhcpcd(.{ .method = "manual", .address = "10.0.0.2/24 10.0.0.3/24" }));
    try checkIpDhcpcd(.{ .method = "auto", .address = "10.0.0.2/24, 10.0.0.3/24" });
}

test "dhcpcd block with both families" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v4: Ip = .{ .method = "manual", .address = "192.168.1.20/24", .gateway = "192.168.1.1", .dns = "1.1.1.1" };
    const v6: Ip = .{ .method = "manual", .address = "fd00::20/64", .dns = "2001:4860:4860::8888, fd00::1" };
    const block = try dhcpcdBlockBoth(a, "eth0", v4, v6);
    try testing.expectEqualStrings("# dkde-static begin eth0\ninterface eth0\nstatic ip_address=192.168.1.20/24\nstatic ip6_address=fd00::20/64\nstatic routers=192.168.1.1\nstatic domain_name_servers=1.1.1.1 2001:4860:4860::8888 fd00::1\n# dkde-static end eth0\n", block);
    const got = (try parseDhcpcdFixed(a, block, "eth0")).?;
    try testing.expectEqualStrings("192.168.1.20/24", got.v4.address);
    try testing.expectEqualStrings("192.168.1.1", got.v4.gateway);
    try testing.expectEqualStrings("1.1.1.1", got.v4.dns);
    try testing.expectEqualStrings("fd00::20/64", got.v6.address);
    try testing.expectEqualStrings("2001:4860:4860::8888 fd00::1", got.v6.dns);
    try testing.expectEqualStrings("manual", got.v6.method);
    try testing.expectEqualStrings("", got.v6.gateway);

    // IPv6 only: the IPv4 side stays automatic (no ip_address line, no routers).
    const only6 = try dhcpcdBlockBoth(a, "eth0", .{ .method = "auto", .address = "10.0.0.1/8", .gateway = "10.0.0.2", .dns = "9.9.9.9" }, v6);
    try testing.expectEqualStrings("# dkde-static begin eth0\ninterface eth0\nstatic ip6_address=fd00::20/64\nstatic domain_name_servers=2001:4860:4860::8888 fd00::1\n# dkde-static end eth0\n", only6);
    const back = (try parseDhcpcdFixed(a, only6, "eth0")).?;
    try testing.expectEqualStrings("auto", back.v4.method);
    try testing.expectEqualStrings("manual", back.v6.method);

    // An old IPv4-only block is read back as before, and the IPv6 side is automatic.
    const old = "# dkde-static begin eth0\ninterface eth0\nstatic ip_address=192.168.1.20/24\nstatic routers=192.168.1.1\nstatic domain_name_servers=1.1.1.1 8.8.8.8\n# dkde-static end eth0\n";
    const o = (try parseDhcpcdFixed(a, old, "eth0")).?;
    try testing.expectEqualStrings("manual", o.v4.method);
    try testing.expectEqualStrings("1.1.1.1 8.8.8.8", o.v4.dns);
    try testing.expectEqualStrings("auto", o.v6.method);
    try testing.expectEqualStrings("", o.v6.dns);
    try testing.expect((try parseDhcpcdFixed(a, old, "wlan0")) == null);
}

test "fixed IPv6 form" {
    try checkFixedV6(.{ .method = "auto" });
    try checkFixedV6(.{ .method = "manual", .address = "fd00::20/64" });
    try checkFixedV6(.{ .method = "manual", .address = "2001:db8:0:1:0:0:0:5/128", .dns = "2001:4860:4860::8888 ::2" });
    try checkFixedV6(.{ .method = "manual", .address = "FD00::A/64" });
    // Missing or bad prefix.
    try testing.expectError(error.AddressNeeded, checkFixedV6(.{ .method = "manual" }));
    try testing.expectError(error.BadPrefix, checkFixedV6(.{ .method = "manual", .address = "fd00::20" }));
    try testing.expectError(error.BadPrefix, checkFixedV6(.{ .method = "manual", .address = "fd00::20/0" }));
    try testing.expectError(error.BadPrefix, checkFixedV6(.{ .method = "manual", .address = "fd00::20/129" }));
    try testing.expectError(error.BadPrefix, checkFixedV6(.{ .method = "manual", .address = "fd00::20/" }));
    try testing.expectError(error.BadPrefix, checkFixedV6(.{ .method = "manual", .address = "fd00::20/6 4" }));
    // Zone ids, IPv4 tails and mapped addresses, the IPv4 form, junk.
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "fe80::1%eth0/64" }));
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "::ffff:192.168.1.1/64" }));
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "::ffff:c0a8:101/64" }));
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "64:ff9b::1.2.3.4/96" }));
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "192.168.1.5/24" }));
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "fd00:::1/64" }));
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "fd00::1::2/64" }));
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "fd00::g/64" }));
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "::/64" }));
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "::1/128" }));
    try testing.expectError(error.BadAddress, checkFixedV6(.{ .method = "manual", .address = "ff02::1/64" }));
    try testing.expectError(error.BadPrefix, checkFixedV6(.{ .method = "manual", .address = "fd00::20/64\nstatic routers=1.2.3.4" }));
    try testing.expectError(error.BadPrefix, checkFixedV6(.{ .method = "manual", .address = "fd00::20/64, fd00::21/64" }));
    // DNS: only plain IPv6.
    try testing.expectError(error.BadDns, checkFixedV6(.{ .method = "manual", .address = "fd00::20/64", .dns = "1.1.1.1" }));
    try testing.expectError(error.BadDns, checkFixedV6(.{ .method = "manual", .address = "fd00::20/64", .dns = "::ffff:1.1.1.1" }));
    try testing.expectError(error.BadDns, checkFixedV6(.{ .method = "manual", .address = "fd00::20/64", .dns = "fe80::1%eth0" }));
    try testing.expectError(error.BadDns, checkFixedV6(.{ .method = "auto", .dns = "dns.example" }));
    // Compressed and expanded forms are both fine.
    try testing.expect(plainV6("2001:db8::1"));
    try testing.expect(plainV6("2001:0db8:0000:0000:0000:0000:0000:0001"));
    try testing.expect(!plainV6("1:2:3:4:5:6:7:8:9"));
}

test "signs and half addresses are refused" {
    try std.testing.expectError(error.BadAddress, checkAddress("+1.2.3.4/24", false));
    try std.testing.expectError(error.BadPrefix, checkAddress("1.2.3.4/+24", false));
    try std.testing.expectError(error.BadGateway, checkGateway("+1.2.3.4", false));
    try std.testing.expectError(error.BadDns, checkDns("-0.0.0.1", false));
    try std.testing.expectError(error.BadDns, checkDns("1:2", true));
    try checkAddress("192.168.1.5/24", false);
    try checkAddress("fe80::1/64", true);
    try checkDns("2001:4860:4860::8888", true);
    try checkGateway("10.0.0.1", false);
}

test "a VPN's route setting is read and only changed when it was" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "connection.id:wgtest\nconnection.autoconnect:yes\nipv4.method:manual\nipv4.never-default:no\nipv6.never-default:yes\nipv6.method:disabled\n";
    const old = try parseSettings(a, text);
    try testing.expect(!old.never_default4 and old.never_default6);
    try testing.expectEqual(@as(usize, 0), (try changes(a, old, old)).len);
    var new = old;
    new.never_default4 = true;
    new.never_default6 = false;
    const diff = try changes(a, old, new);
    try testing.expectEqual(@as(usize, 4), diff.len);
    try testing.expectEqualStrings("ipv4.never-default", diff[0]);
    try testing.expectEqualStrings("yes", diff[1]);
    try testing.expectEqualStrings("ipv6.never-default", diff[2]);
    try testing.expectEqualStrings("no", diff[3]);
}

test "the user name of an OpenVPN profile is read, checked and written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "vpn.service-type:org.freedesktop.NetworkManager.openvpn\nvpn.data:connection-type = password, remote = 192.0.2.9\\:1194, username = alice\n";
    const old = try parseSettings(a, text);
    try testing.expectEqualStrings("alice", old.vpn_user.?);
    // nmcli does not always escape the colon of a value (the real output of NetworkManager 1.58).
    const plain = try parseSettings(a, "vpn.service-type:org.freedesktop.NetworkManager.openvpn\nvpn.data:b = c, remote = 192.0.2.9:1194, username = carol smith\n");
    try testing.expectEqualStrings("carol smith", plain.vpn_user.?);
    // A profile of another plug-in offers no user name.
    const other = try parseSettings(a, "vpn.service-type:org.freedesktop.NetworkManager.vpnc\nvpn.data:username = x\n");
    try testing.expect(other.vpn_user == null);
    try testing.expectEqual(@as(usize, 0), (try changes(a, old, old)).len);
    var new = old;
    new.vpn_user = "bob";
    const set = try changes(a, old, new);
    try testing.expectEqualStrings("+vpn.data", set[0]);
    try testing.expectEqualStrings("username=bob", set[1]);
    new.vpn_user = "";
    const gone = try changes(a, old, new);
    try testing.expectEqualStrings("-vpn.data", gone[0]);
    try testing.expectEqualStrings("username", gone[1]);
    try checkUserName("carol smith");
    try testing.expectError(error.BadUserName, checkUserName("a,b=c"));
    try testing.expectError(error.BadUserName, checkUserName("a\nb"));
}

pub const NameError = error{ Empty, TooLong, BadChar };

/// A Wi-Fi name typed by hand (a hidden network), or the name of a new wired profile. It goes to nmcli as
/// one argument, so a leading '-' (read as an option) and control characters are refused; an SSID is at
/// most 32 bytes (IEEE 802.11), a profile name is held to the same.
pub fn checkName(name: []const u8) NameError!void {
    if (name.len == 0) return error.Empty;
    if (name.len > 32) return error.TooLong;
    if (name[0] == '-') return error.BadChar;
    for (name) |c| if (c < 0x20 or c == 0x7f) return error.BadChar;
}

pub fn describeName(e: NameError) []const u8 {
    return switch (e) {
        error.Empty => "Type a name.",
        error.TooLong => "The name can be at most 32 characters.",
        error.BadChar => "The name cannot start with a dash or contain control characters.",
    };
}

test "names typed by hand" {
    try checkName("Cafe Wi-Fi");
    try checkName("h\u{00e4}us");
    try testing.expectError(error.Empty, checkName(""));
    try testing.expectError(error.BadChar, checkName("-evil"));
    try testing.expectError(error.BadChar, checkName("a\nb"));
    try testing.expectError(error.TooLong, checkName("0123456789012345678901234567890123"));
}
