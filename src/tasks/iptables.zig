// SPDX-License-Identifier: GPL-2.0-or-later
//! iptables as the fallback for machines with neither firewalld nor nftables tooling: `iptables -S`
//! read into chains and rules (the same rows the nftables page shows), each rule in plain words, and
//! the arguments of the changes the page makes. Names, ports and addresses are validated here and
//! passed as separate arguments, never as shell text.

const std = @import("std");
const nft = @import("nft.zig");

pub const Row = nft.Row;

fn managedChain(name: []const u8) bool {
    const prefixes = [_][]const u8{ "ufw", "f2b-", "fail2ban", "DOCKER", "KUBE-", "cali-", "LIBVIRT", "DOCKER-USER", "FORWARD_" };
    for (prefixes) |p| if (std.mem.startsWith(u8, name, p)) return true;
    return false;
}

fn upper(a: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.ascii.allocUpperString(a, s);
}

/// The words of one `-A` line after the chain name, as plain English.
fn explain(a: std.mem.Allocator, args: []const []const u8) std.mem.Allocator.Error![]const u8 {
    var conditions: std.ArrayList([]const u8) = .empty;
    var verdict: []const u8 = "Count";
    var detail: []const u8 = "";
    var proto: []const u8 = "";
    var proto_not = false;
    // Set by anything this does not put into words. Such a rule is shown as it is
    // written: leaving a condition out makes it read wider than it is.
    var unclear = false;
    var negate = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const w = args[i];
        const next: []const u8 = if (i + 1 < args.len) args[i + 1] else "";
        if (std.mem.eql(u8, w, "!")) {
            negate = true;
            continue;
        }
        const not: []const u8 = if (negate) "not " else "";
        defer negate = false;
        if (std.mem.eql(u8, w, "-p")) {
            proto = next;
            proto_not = negate;
            i += 1;
        } else if (std.mem.eql(u8, w, "-s")) {
            try conditions.append(a, try std.fmt.allocPrint(a, "source address is {s}{s}", .{ not, next }));
            i += 1;
        } else if (std.mem.eql(u8, w, "-d")) {
            try conditions.append(a, try std.fmt.allocPrint(a, "destination address is {s}{s}", .{ not, next }));
            i += 1;
        } else if (std.mem.eql(u8, w, "-i")) {
            try conditions.append(a, try std.fmt.allocPrint(a, "arriving on {s}{s}", .{ not, next }));
            i += 1;
        } else if (std.mem.eql(u8, w, "-o")) {
            try conditions.append(a, try std.fmt.allocPrint(a, "leaving on {s}{s}", .{ not, next }));
            i += 1;
        } else if (std.mem.eql(u8, w, "--dport") or std.mem.eql(u8, w, "--dports")) {
            try conditions.append(a, try std.fmt.allocPrint(a, "{s} destination port is {s}{s}", .{ try upper(a, if (proto.len > 0) proto else "tcp"), not, next }));
            i += 1;
        } else if (std.mem.eql(u8, w, "--sport") or std.mem.eql(u8, w, "--sports")) {
            try conditions.append(a, try std.fmt.allocPrint(a, "{s} source port is {s}{s}", .{ try upper(a, if (proto.len > 0) proto else "tcp"), not, next }));
            i += 1;
        } else if (std.mem.eql(u8, w, "--ctstate") or std.mem.eql(u8, w, "--state")) {
            try conditions.append(a, try std.fmt.allocPrint(a, "the connection is {s}{s}", .{ not, next }));
            i += 1;
        } else if (std.mem.eql(u8, w, "--icmp-type")) {
            try conditions.append(a, try std.fmt.allocPrint(a, "ICMP type is {s}{s}", .{ not, next }));
            i += 1;
        } else if (std.mem.eql(u8, w, "-j") or std.mem.eql(u8, w, "-g")) {
            if (std.mem.eql(u8, next, "ACCEPT")) {
                verdict = "Allow";
            } else if (std.mem.eql(u8, next, "DROP")) {
                verdict = "Drop";
            } else if (std.mem.eql(u8, next, "REJECT")) {
                verdict = "Reject";
            } else if (std.mem.eql(u8, next, "RETURN")) {
                verdict = "Return to the calling chain";
            } else if (std.mem.eql(u8, next, "LOG")) {
                verdict = "Log";
            } else if (std.mem.eql(u8, next, "MASQUERADE")) {
                verdict = "Masquerade";
            } else {
                verdict = "Jump to chain";
                detail = next;
            }
            i += 1;
        } else if (std.mem.eql(u8, w, "-m")) {
            // Modules whose options are all handled here.
            const plain = [_][]const u8{ "tcp", "udp", "conntrack", "state", "multiport", "comment", "icmp", "icmp6", "limit" };
            for (plain) |m| {
                if (std.mem.eql(u8, next, m)) break;
            } else unclear = true;
            i += 1;
        } else if (std.mem.eql(u8, w, "--limit") or std.mem.eql(u8, w, "--limit-burst")) {
            if (std.mem.eql(u8, w, "--limit")) try conditions.append(a, "within a rate limit");
            i += 1;
        } else if (std.mem.eql(u8, w, "--comment") or std.mem.eql(u8, w, "--reject-with") or std.mem.eql(u8, w, "--log-prefix") or std.mem.eql(u8, w, "--log-level")) {
            i += 1;
        } else unclear = true;
    }
    // A protocol with no port still narrows the rule.
    if (proto.len > 0 and !std.mem.eql(u8, proto, "all")) {
        var has_port = false;
        for (conditions.items) |c| if (std.mem.indexOf(u8, c, "port is") != null) {
            has_port = true;
        };
        if (!has_port or proto_not) try conditions.insert(a, 0, try std.fmt.allocPrint(a, "protocol is {s}{s}", .{ if (proto_not) "not " else "", try upper(a, proto) }));
    }
    if (unclear) {
        const written = try std.mem.join(a, " ", args);
        return std.fmt.allocPrint(a, "{s}{s}{s} (as written: {s})", .{ verdict, if (detail.len > 0) " " else "", detail, written });
    }
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, verdict);
    if (detail.len > 0) try out.print(a, " {s}", .{detail});
    if (conditions.items.len == 0) {
        if (std.mem.eql(u8, verdict, "Allow") or std.mem.eql(u8, verdict, "Drop") or std.mem.eql(u8, verdict, "Reject")) try out.appendSlice(a, " all traffic here");
    } else {
        try out.appendSlice(a, ": ");
        for (conditions.items, 0..) |c, idx| {
            if (idx > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, c);
        }
    }
    return out.items;
}

/// The words of one `iptables -S` line. A word in double quotes (a comment, a
/// log prefix) may hold spaces, with `\"` and `\\` inside it.
fn splitWords(a: std.mem.Allocator, line: []const u8) std.mem.Allocator.Error!std.ArrayList([]const u8) {
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == ' ') {
            i += 1;
            continue;
        }
        var word: std.ArrayList(u8) = .empty;
        var quoted = false;
        while (i < line.len and (quoted or line[i] != ' ')) : (i += 1) {
            if (line[i] == '"') {
                quoted = !quoted;
            } else if (line[i] == '\\' and quoted and i + 1 < line.len) {
                i += 1;
                try word.append(a, line[i]);
            } else try word.append(a, line[i]);
        }
        try words.append(a, word.items);
    }
    return words;
}

/// Whether the words of a rule settle every packet: a verdict and nothing that
/// picks which packets it is for.
fn matchesEverything(words: []const []const u8) bool {
    var i: usize = 0;
    var settles = false;
    while (i < words.len) : (i += 2) {
        if (i + 1 >= words.len) return false;
        const flag = words[i];
        const value = words[i + 1];
        if (std.mem.eql(u8, flag, "-j")) {
            if (!std.mem.eql(u8, value, "ACCEPT") and !std.mem.eql(u8, value, "DROP") and !std.mem.eql(u8, value, "REJECT")) return false;
            settles = true;
        } else if (std.mem.eql(u8, flag, "-m")) {
            if (!std.mem.eql(u8, value, "comment")) return false;
        } else if (!std.mem.eql(u8, flag, "--comment") and !std.mem.eql(u8, flag, "--reject-with")) return false;
    }
    return settles;
}

test "an unconditional verdict ends a chain; a rule with a condition does not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try parse(a, "-P INPUT ACCEPT\n-A INPUT -p tcp -m tcp --dport 22 -j ACCEPT\n-A INPUT -m comment --comment \"the rest\" -j REJECT --reject-with icmp-port-unreachable\n");
    try std.testing.expectEqual(@as(?u64, 2), nft.beforeCatchAll(rows, rows[0]));
    var argv: [20][]const u8 = undefined;
    var len = try addRuleArgs(.{ .chain = "INPUT", .port = "443" }, &argv);
    var number: [20]u8 = undefined;
    len = insertAt(&argv, len, std.fmt.bufPrint(&number, "{d}", .{2}) catch unreachable);
    const want = [_][]const u8{ "iptables", "-I", "INPUT", "2", "-p", "tcp", "--dport", "443", "-j", "ACCEPT" };
    try std.testing.expectEqual(want.len, len);
    for (want, argv[0..len]) |w, got| try std.testing.expectEqualStrings(w, got);
}

/// `argv[0..n]`, made by `addRuleArgs`, turned into inserting at `position`.
pub fn insertAt(argv: *[20][]const u8, n: usize, position: []const u8) usize {
    std.mem.copyBackwards([]const u8, argv[4 .. n + 1], argv[3..n]);
    argv[1] = "-I";
    argv[3] = position;
    return n + 1;
}

/// Adds a rule for a port with the protocol left at "Either": iptables matches
/// a port only with a protocol, so the command (given as the arguments, made for
/// TCP) is run once for TCP and once for UDP.
pub const both_protocols_script =
    \\for p in tcp udp; do
    \\    n=$#
    \\    last=
    \\    for w in "$@"; do
    \\        if [ "$last" = -p ]; then set -- "$@" "$p"; else set -- "$@" "$w"; fi
    \\        last=$w
    \\    done
    \\    shift "$n"
    \\    "$@" || exit 1
    \\done
;

/// Whether the command `addRuleArgs` made has to go through `both_protocols_script`.
pub fn needsBoth(spec: RuleSpec) bool {
    return spec.proto == .any and spec.port.len > 0;
}

/// What reads the rules of both families; `parse` takes the output. The IPv6
/// listing follows a line "#ip6", or "#ip6-failed" when it could not be read.
pub const list_script =
    \\v4=$(iptables -S) || exit 1
    \\printf '%s\n' "$v4"
    \\if command -v ip6tables >/dev/null 2>&1; then
    \\    if v6=$(ip6tables -S); then printf '#ip6\n%s\n' "$v6"; else echo '#ip6-failed'; fi
    \\fi
    \\echo ====
    \\echo 'IPv4'; iptables -L -n -v --line-numbers
    \\if command -v ip6tables >/dev/null 2>&1; then echo; echo 'IPv6'; ip6tables -L -n -v --line-numbers; fi
    \\exit 0
;

/// The program that changes the rules of `family` ("ip" or "ip6").
fn tool(family: []const u8) []const u8 {
    return if (std.mem.eql(u8, family, "ip6")) "ip6tables" else "iptables";
}

/// `iptables -S`: "-P INPUT DROP", "-N mychain", "-A INPUT -p tcp -m tcp --dport 22 -j ACCEPT". A rule's
/// handle is its position in its chain (what `-D CHAIN N` takes).
pub fn parse(a: std.mem.Allocator, text: []const u8) ![]Row {
    var chains: std.ArrayList(Row) = .empty;
    var rules: std.ArrayList(Row) = .empty;
    var counts: std.StringHashMapUnmanaged(u64) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var family: []const u8 = "ip";
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, "#ip6")) {
            family = "ip6";
            counts.clearRetainingCapacity();
            continue;
        }
        if (line.len < 4 or line[0] != '-') continue;
        var words = try splitWords(a, line);
        if (words.items.len < 2) continue;
        const flag = words.items[0];
        const chain = words.items[1];
        if (std.mem.eql(u8, flag, "-P") and words.items.len >= 3) {
            try chains.append(a, .{
                .kind = .chain,
                .family = family,
                .table = "filter",
                .chain = try a.dupe(u8, chain),
                .text = try std.fmt.allocPrint(a, "{s}: built-in chain, policy {s}", .{ chain, words.items[2] }),
                .policy = try std.ascii.allocLowerString(a, words.items[2]),
            });
        } else if (std.mem.eql(u8, flag, "-N")) {
            try chains.append(a, .{ .kind = .chain, .family = family, .table = "filter", .chain = try a.dupe(u8, chain), .text = try std.fmt.allocPrint(a, "{s}: chain you jump to from another", .{chain}), .managed = managedChain(chain) });
        } else if (std.mem.eql(u8, flag, "-A")) {
            const n = (counts.get(chain) orelse 0) + 1;
            try counts.put(a, try a.dupe(u8, chain), n);
            try rules.append(a, .{ .kind = .rule, .family = family, .table = "filter", .chain = try a.dupe(u8, chain), .text = try explain(a, words.items[2..]), .handle = n, .spec = words.items[2..], .managed = managedChain(chain), .catch_all = matchesEverything(words.items[2..]) });
        }
    }
    var ordered: std.ArrayList(Row) = .empty;
    for (chains.items) |c| {
        try ordered.append(a, c);
        for (rules.items) |r| if (std.mem.eql(u8, r.chain, c.chain) and std.mem.eql(u8, r.family, c.family)) try ordered.append(a, r);
    }
    return ordered.items;
}

pub const Verdict = nft.Verdict;
pub const Proto = nft.Proto;

pub const RuleSpec = struct {
    chain: []const u8,
    verdict: Verdict = .accept,
    proto: Proto = .tcp,
    /// "22", "80,443", "8000:8100".
    port: []const u8 = "",
    saddr: []const u8 = "",
    /// The chain is an IPv6 one. An IPv6 address makes the rule IPv6 anyway.
    ipv6_chain: bool = false,
};

pub const SpecError = nft.SpecError;

fn validPorts(text: []const u8) bool {
    if (text.len == 0) return false;
    if (std.mem.indexOfScalar(u8, text, ':')) |c| {
        if (std.mem.indexOfScalar(u8, text, ',') != null) return false;
        const lo = std.fmt.parseInt(u32, text[0..c], 10) catch return false;
        const hi = std.fmt.parseInt(u32, text[c + 1 ..], 10) catch return false;
        return lo >= 1 and hi <= 65535 and lo < hi;
    }
    var it = std.mem.splitScalar(u8, text, ',');
    var n: usize = 0;
    while (it.next()) |p| {
        const v = std.fmt.parseInt(u32, p, 10) catch return false;
        if (v < 1 or v > 65535) return false;
        n += 1;
    }
    return n > 0 and n <= 15;
}

/// Whether the rule is for IPv6 (an address with colons, or an IPv6 chain and
/// no address): it needs ip6tables.
pub fn isV6(spec: RuleSpec) bool {
    if (spec.saddr.len > 0) return std.mem.indexOfScalar(u8, spec.saddr, ':') != null;
    return spec.ipv6_chain;
}

/// Arguments for `iptables -A CHAIN ...` (or ip6tables), into `argv`; returns how many.
pub fn addRuleArgs(spec: RuleSpec, argv: *[20][]const u8) SpecError!usize {
    if (!nft.validName(spec.chain)) return error.BadName;
    if (spec.port.len > 0 and !validPorts(spec.port)) return error.BadPort;
    if (spec.saddr.len > 0 and !validAddressText(spec.saddr)) return error.BadAddress;
    if (spec.ipv6_chain and !isV6(spec)) return error.BadAddress;
    if (spec.proto != .any and spec.port.len == 0) return error.ProtoNeedsPort;
    if (spec.proto == .any and spec.saddr.len == 0 and spec.port.len == 0) return error.Empty;
    var n: usize = 0;
    argv[n] = if (isV6(spec)) "ip6tables" else "iptables";
    argv[n + 1] = "-A";
    argv[n + 2] = spec.chain;
    n += 3;
    if (spec.saddr.len > 0) {
        argv[n] = "-s";
        argv[n + 1] = spec.saddr;
        n += 2;
    }
    if (spec.port.len > 0) {
        // "Either" is made up for TCP and run once for each (needsBoth).
        argv[n] = "-p";
        argv[n + 1] = if (spec.proto == .any) "tcp" else @tagName(spec.proto);
        n += 2;
        if (std.mem.indexOfScalar(u8, spec.port, ',') != null) {
            argv[n] = "-m";
            argv[n + 1] = "multiport";
            argv[n + 2] = "--dports";
            argv[n + 3] = spec.port;
            n += 4;
        } else {
            argv[n] = "--dport";
            argv[n + 1] = spec.port;
            n += 2;
        }
    }
    argv[n] = "-j";
    argv[n + 1] = switch (spec.verdict) {
        .accept => "ACCEPT",
        .drop => "DROP",
        .reject => "REJECT",
    };
    n += 2;
    return n;
}

fn validAddressText(text: []const u8) bool {
    if (text.len == 0 or text.len > 49) return false;
    var slashes: usize = 0;
    var colons: usize = 0;
    var dots: usize = 0;
    for (text) |c| switch (c) {
        '0'...'9', 'a'...'f', 'A'...'F' => {},
        ':' => colons += 1,
        '.' => dots += 1,
        '/' => slashes += 1,
        else => return false,
    };
    return slashes <= 1 and (dots == 3 or colons >= 2);
}

/// A rule is removed by its whole text, never by its number: numbers move when
/// anything else (Docker, fail2ban, another terminal) changes the chain.
pub const max_delete_args = 96;

pub fn deleteArgs(row: Row, argv: *[max_delete_args][]const u8) SpecError!usize {
    if (row.kind != .rule or row.spec.len == 0 or row.spec.len > max_delete_args - 3) return error.Empty;
    if (!nft.validName(row.chain)) return error.BadName;
    argv[0] = tool(row.family);
    argv[1] = "-D";
    argv[2] = row.chain;
    @memcpy(argv[3..][0..row.spec.len], row.spec);
    return 3 + row.spec.len;
}

pub fn policyArgs(row: Row, accept: bool, argv: *[5][]const u8) SpecError!usize {
    if (row.kind != .chain or row.policy.len == 0) return error.Empty;
    if (!nft.validName(row.chain)) return error.BadName;
    argv[0] = tool(row.family);
    argv[1] = "-P";
    argv[2] = row.chain;
    argv[3] = if (accept) "ACCEPT" else "DROP";
    return 4;
}

/// What "Save" runs: Debian's netfilter-persistent when there is one, else the files it would read.
/// Dated copies of both files are kept first, and a file is replaced only by a complete listing
/// (checked with iptables-restore --test where there is one).
pub const save_script =
    \\keep=/var/lib/dkde/backups/firewall
    \\fail() { echo "$1" >&2; exit 1; }
    \\for f in /etc/iptables/rules.v4 /etc/iptables/rules.v6; do
    \\    [ -f "$f" ] || continue
    \\    mkdir -p "$keep" && chmod 700 "$keep" || fail "There is no folder for the backup. Nothing was changed."
    \\    copy=$(mktemp "$keep/$(basename "$f").$(date +%Y%m%d-%H%M%S).XXXXXX") && cp -p "$f" "$copy" || fail "The old file could not be kept. Nothing was changed."
    \\done
    \\if command -v netfilter-persistent >/dev/null 2>&1; then exec netfilter-persistent save; fi
    \\mkdir -p /etc/iptables || fail "/etc/iptables could not be made. Nothing was changed."
    \\save() {
    \\    rules=$($1) || fail "The rules in use could not be read; $2 was not changed."
    \\    new=$(mktemp "$2.XXXXXX") || fail "A new file could not be made; $2 was not changed."
    \\    if [ -f "$2" ]; then cp -p "$2" "$new"; fi
    \\    printf '%s\n' "$rules" > "$new" || { rm -f "$new"; fail "$2 could not be written and was not changed."; }
    \\    if command -v "$3" >/dev/null 2>&1 && ! "$3" --test < "$new"; then rm -f "$new"; fail "What was written would not load; $2 was not changed."; fi
    \\    mv "$new" "$2" || { rm -f "$new"; fail "$2 could not be replaced."; }
    \\}
    \\save iptables-save /etc/iptables/rules.v4 iptables-restore
    \\if command -v ip6tables-save >/dev/null 2>&1; then save ip6tables-save /etc/iptables/rules.v6 ip6tables-restore; fi
;

const sample =
    \\-P INPUT DROP
    \\-P FORWARD DROP
    \\-P OUTPUT ACCEPT
    \\-N ufw-before-input
    \\-A INPUT -i lo -j ACCEPT
    \\-A INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    \\-A INPUT -s 10.0.0.0/8 -p tcp -m tcp --dport 22 -j ACCEPT
    \\-A INPUT -p tcp -m multiport --dports 80,443 -j ACCEPT
    \\-A INPUT -p icmp -j DROP
    \\-A INPUT -j ufw-before-input
    \\-A ufw-before-input -j RETURN
    \\
;

test "iptables -S in plain words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = try parse(arena_state.allocator(), sample);
    // 3 built-in chains + 1 user chain + 7 rules.
    try std.testing.expectEqual(@as(usize, 11), rows.len);
    try std.testing.expect(rows[0].kind == .chain);
    try std.testing.expectEqualStrings("INPUT: built-in chain, policy DROP", rows[0].text);
    try std.testing.expectEqualStrings("drop", rows[0].policy);
    try std.testing.expectEqualStrings("Allow: arriving on lo", rows[1].text);
    try std.testing.expectEqualStrings("Allow: the connection is RELATED,ESTABLISHED", rows[2].text);
    try std.testing.expectEqualStrings("Allow: source address is 10.0.0.0/8, TCP destination port is 22", rows[3].text);
    try std.testing.expectEqualStrings("Allow: TCP destination port is 80,443", rows[4].text);
    try std.testing.expectEqualStrings("Drop: protocol is ICMP", rows[5].text);
    try std.testing.expectEqualStrings("Jump to chain ufw-before-input", rows[6].text);
    try std.testing.expectEqual(@as(u64, 3), rows[3].handle);
    // ufw's chains are its own: marked, so they are not edited from here.
    var managed: usize = 0;
    for (rows) |r| if (r.managed) {
        managed += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), managed);
}

test "both families are listed, and each is changed with its own program" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const rows = try parse(arena.allocator(), "-P INPUT DROP\n-A INPUT -i lo -j ACCEPT\n#ip6\n-P INPUT ACCEPT\n-A INPUT -p tcp -m tcp --dport 22 -j ACCEPT\n-A INPUT -j DROP\n");
    try std.testing.expectEqual(@as(usize, 5), rows.len);
    try std.testing.expectEqualStrings("ip", rows[1].family);
    try std.testing.expectEqualStrings("ip6", rows[2].family);
    try std.testing.expectEqual(@as(u64, 1), rows[3].handle);
    var del: [max_delete_args][]const u8 = undefined;
    _ = try deleteArgs(rows[3], &del);
    try std.testing.expectEqualStrings("ip6tables", del[0]);
    _ = try deleteArgs(rows[1], &del);
    try std.testing.expectEqualStrings("iptables", del[0]);
    var pol: [5][]const u8 = undefined;
    _ = try policyArgs(rows[2], false, &pol);
    try std.testing.expectEqualStrings("ip6tables", pol[0]);
    // The catch-all of one family says nothing of the other.
    try std.testing.expectEqual(@as(?u64, null), nft.beforeCatchAll(rows, rows[0]));
    try std.testing.expectEqual(@as(?u64, 2), nft.beforeCatchAll(rows, rows[2]));
    var argv: [20][]const u8 = undefined;
    _ = try addRuleArgs(.{ .chain = "INPUT", .port = "443", .ipv6_chain = true }, &argv);
    try std.testing.expectEqualStrings("ip6tables", argv[0]);
    try std.testing.expectError(error.BadAddress, addRuleArgs(.{ .chain = "INPUT", .port = "443", .saddr = "10.0.0.1", .ipv6_chain = true }, &argv));
}

test "iptables arguments" {
    var argv: [20][]const u8 = undefined;
    const n = try addRuleArgs(.{ .chain = "INPUT", .proto = .tcp, .port = "80,443", .saddr = "192.168.1.0/24" }, &argv);
    const want = [_][]const u8{ "iptables", "-A", "INPUT", "-s", "192.168.1.0/24", "-p", "tcp", "-m", "multiport", "--dports", "80,443", "-j", "ACCEPT" };
    try std.testing.expectEqual(want.len, n);
    for (want, argv[0..n]) |w, g| try std.testing.expectEqualStrings(w, g);
    const v6 = try addRuleArgs(.{ .chain = "INPUT", .proto = .any, .saddr = "fe80::1", .verdict = .drop }, &argv);
    try std.testing.expectEqualStrings("ip6tables", argv[0]);
    try std.testing.expectEqualStrings("DROP", argv[v6 - 1]);
    try std.testing.expectError(error.BadPort, addRuleArgs(.{ .chain = "INPUT", .port = "80 ; reboot" }, &argv));
    try std.testing.expectError(error.BadName, addRuleArgs(.{ .chain = "IN PUT", .port = "80" }, &argv));
    try std.testing.expectError(error.BadAddress, addRuleArgs(.{ .chain = "INPUT", .port = "80", .saddr = "x" }, &argv));
}

test "delete and policy" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = try parse(a, sample);
    var remove: [max_delete_args][]const u8 = undefined;
    const n = try deleteArgs(rows[3], &remove);
    const want_remove = [_][]const u8{ "iptables", "-D", "INPUT", "-s", "10.0.0.0/8", "-p", "tcp", "-m", "tcp", "--dport", "22", "-j", "ACCEPT" };
    try std.testing.expectEqual(want_remove.len, n);
    for (want_remove, remove[0..n]) |w, g| try std.testing.expectEqualStrings(w, g);
    var argv: [5][]const u8 = undefined;
    const p = try policyArgs(rows[0], true, &argv);
    try std.testing.expectEqualStrings("ACCEPT", argv[p - 1]);
}

test "a port with the protocol left at Either stays in the rule, for TCP and UDP" {
    var argv: [20][]const u8 = undefined;
    const spec: RuleSpec = .{ .chain = "INPUT", .proto = .any, .port = "23", .verdict = .drop };
    const n = try addRuleArgs(spec, &argv);
    try std.testing.expect(needsBoth(spec));
    const want = [_][]const u8{ "iptables", "-A", "INPUT", "-p", "tcp", "--dport", "23", "-j", "DROP" };
    try std.testing.expectEqual(want.len, n);
    for (want, argv[0..n]) |w, g| try std.testing.expectEqualStrings(w, g);
    try std.testing.expect(!needsBoth(.{ .chain = "INPUT", .saddr = "1.2.3.4" }));
}

test "a quoted word of a rule stays one argument when the rule is removed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const rows = try parse(a,
        \\-P INPUT ACCEPT
        \\-A INPUT -m comment --comment "allow the  \"lab\" net" -j ACCEPT
        \\
    );
    var argv: [max_delete_args][]const u8 = undefined;
    const n = try deleteArgs(rows[1], &argv);
    try std.testing.expectEqual(@as(usize, 9), n);
    try std.testing.expectEqualStrings("allow the  \"lab\" net", argv[6]);
}

test "a rule is never described as wider than it is" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = try parse(arena_state.allocator(),
        \\-P INPUT DROP
        \\-A INPUT -p tcp -m tcp ! --dport 22 -j DROP
        \\-A INPUT -m set --match-set trusted src -j ACCEPT
        \\-A INPUT ! -p udp -j ACCEPT
        \\-A INPUT -m conntrack ! --ctstate NEW -j ACCEPT
        \\-A INPUT -p tcp -m tcp --tcp-flags FIN,SYN,RST,ACK SYN -j DROP
        \\-A INPUT -p tcp -m tcp --dport 80 -m limit --limit 5/min -j ACCEPT
        \\
    );
    try std.testing.expectEqualStrings("Drop: TCP destination port is not 22", rows[1].text);
    try std.testing.expectEqualStrings("Allow (as written: -m set --match-set trusted src -j ACCEPT)", rows[2].text);
    try std.testing.expectEqualStrings("Allow: protocol is not UDP", rows[3].text);
    try std.testing.expectEqualStrings("Allow: the connection is not NEW", rows[4].text);
    try std.testing.expectEqualStrings("Drop (as written: -p tcp -m tcp --tcp-flags FIN,SYN,RST,ACK SYN -j DROP)", rows[5].text);
    try std.testing.expectEqualStrings("Allow: TCP destination port is 80, within a rate limit", rows[6].text);
}
