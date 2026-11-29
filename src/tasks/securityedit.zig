// SPDX-License-Identifier: GPL-2.0-or-later
//! Changing AppArmor and SELinux from the Security page: the rule that would allow a refused action, the
//! file it belongs in, and the arguments of every command the page runs (profile editing, modules, ports,
//! file labels, the boot-time mode). Names, paths and rule text are validated here; they reach the tools
//! as separate arguments or on standard input, never inside shell text.

const std = @import("std");
const security = @import("security.zig");

pub const Error = error{ BadName, BadPath, BadRule, Unsupported, OutOfMemory };

/// A profile, module, type or domain name: letters, digits and . _ - only.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 80) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-')) return false;
    return true;
}

/// An absolute path without anything that could be taken for syntax: no newline, quote, backslash, braces or control characters.
pub fn validPath(path: []const u8) bool {
    if (path.len < 2 or path.len > 400 or path[0] != '/') return false;
    for (path) |c| {
        if (c < 0x20 or c == 0x7f) return false;
        switch (c) {
            '"', '\'', '\\', '{', '}', '`', '$', ';', '*', '?', '[', ']', '\n' => return false,
            else => {},
        }
    }
    return std.mem.indexOf(u8, path, "..") == null;
}

// ---- AppArmor --------------------------------------------------------------------------------

/// "/usr/bin/evince" -> "usr.bin.evince" (the file name AppArmor gives a profile); a plain name stays.
pub fn profileFile(a: std.mem.Allocator, profile: []const u8) Error![]u8 {
    const trimmed = std.mem.trimStart(u8, profile, "/");
    const out = try a.dupe(u8, trimmed);
    for (out) |*c| if (c.* == '/') {
        c.* = '.';
    };
    if (!validName(out)) {
        a.free(out);
        return error.BadName;
    }
    return out;
}

fn aaMask(a: std.mem.Allocator, mask: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var want_x = false;
    // Letters AppArmor knows; create and delete are writes.
    for ("rwalkm") |letter| {
        // Writing includes appending, and AppArmor rejects a rule with both.
        if (letter == 'a' and (std.mem.indexOfScalar(u8, mask, 'w') != null or std.mem.indexOfScalar(u8, mask, 'c') != null or std.mem.indexOfScalar(u8, mask, 'd') != null)) continue;
        const has = std.mem.indexOfScalar(u8, mask, letter) != null or (letter == 'w' and (std.mem.indexOfScalar(u8, mask, 'c') != null or std.mem.indexOfScalar(u8, mask, 'd') != null));
        if (has) try out.append(a, letter);
    }
    if (std.mem.indexOfScalar(u8, mask, 'x') != null) want_x = true;
    if (want_x) try out.appendSlice(a, "ix");
    return out.items;
}

/// The profile line that would allow what was refused, or null when no simple rule does.
pub fn appArmorRule(a: std.mem.Allocator, d: security.Denial) Error!?[]u8 {
    if (d.capability.len > 0) {
        if (!validName(d.capability)) return error.BadRule;
        return try std.fmt.allocPrint(a, "capability {s},", .{d.capability});
    }
    if (std.mem.eql(u8, d.class, "net") and d.family.len > 0) {
        if (!validName(d.family)) return error.BadRule;
        if (d.sock_type.len > 0 and validName(d.sock_type)) return try std.fmt.allocPrint(a, "network {s} {s},", .{ d.family, d.sock_type });
        return try std.fmt.allocPrint(a, "network {s},", .{d.family});
    }
    if (d.target.len == 0 or d.target[0] != '/') return null;
    if (!validPath(d.target)) return error.BadPath;
    const letters: []u8 = if (std.mem.eql(u8, d.op, "exec")) try a.dupe(u8, "ix") else try aaMask(a, d.mask);
    if (letters.len == 0) return null;
    // A path with spaces is quoted.
    if (std.mem.indexOfScalar(u8, d.target, ' ') != null) return try std.fmt.allocPrint(a, "\"{s}\" {s},", .{ d.target, letters });
    return try std.fmt.allocPrint(a, "{s} {s},", .{ d.target, letters });
}

/// The script that adds one rule to a profile's local override and reloads the profile. Arguments:
/// $1 = file name (usr.bin.evince), $2 = the rule. Nothing is written for a profile that does not read
/// its local file. When the profile no longer parses or loads with the rule, the file is as it was: a bad
/// line would stop the profile loading from then on, leaving the program unconfined.
pub const add_rule_script =
    \\f="/etc/apparmor.d/$1"; l="/etc/apparmor.d/local/$1";
    \\[ -f "$f" ] || { echo "no profile file $f" >&2; exit 1; }
    \\grep -q "local/$1" "$f" || { echo "The profile does not read local/$1, so a rule there would do nothing. Nothing was changed." >&2; exit 1; }
    \\mkdir -p /etc/apparmor.d/local || exit 1
    \\work=$(mktemp -d) || exit 1
    \\trap 'rm -rf "$work"' EXIT
    \\had=; if [ -f "$l" ]; then cp -p "$l" "$work/old" || exit 1; had=1; fi
    \\undo() { if [ -n "$had" ]; then cp "$work/old" "$l"; else rm -f "$l"; fi; }
    \\printf '%s\n' "$2" >> "$l" || { undo; exit 1; }
    \\if apparmor_parser -Q -T "$f" && apparmor_parser -r "$f"; then exit 0; fi
    \\undo
    \\apparmor_parser -r "$f"
    \\echo "The profile does not load with this rule, so it was taken out again." >&2
    \\exit 1
;

/// Replaces a profile file with new text from standard input, only if it parses, and reloads it ($1 = file name).
/// Nothing but profiles goes in /etc/apparmor.d: AppArmor loads whatever is there, so a copy of the old
/// profile beside it could be loaded after the new one and undo the change. The first original is kept
/// under /var/lib/dkde, and copies that earlier versions left beside the profile are moved there. When
/// the old profile cannot be kept nothing changes, and when the new one does not load the old one is back.
pub const save_profile_script =
    \\f="/etc/apparmor.d/$1"; keep=/var/lib/dkde/backups/apparmor
    \\[ -f "$f" ] || { echo "no profile file $f" >&2; exit 1; }
    \\mkdir -p "$keep" && chmod 700 "$keep" || { echo "Nothing was changed: no folder for the backup." >&2; exit 1; }
    \\if [ -f "$f.dkde-backup" ]; then mv "$f.dkde-backup" "$keep/$1" || exit 1; fi
    \\rm -f "$f.dkde-new"
    \\[ -f "$keep/$1" ] || cp -p "$f" "$keep/$1" || { echo "Nothing was changed: the old profile could not be kept." >&2; exit 1; }
    \\work=$(mktemp -d) || exit 1
    \\trap 'rm -rf "$work"' EXIT
    \\cat > "$work/new" && cp -p "$f" "$work/old" || exit 1
    \\apparmor_parser -Q -T "$work/new" || { echo "The profile does not parse; nothing was changed." >&2; exit 1; }
    \\if cp "$work/new" "$f" && apparmor_parser -r "$f"; then exit 0; fi
    \\cp "$work/old" "$f" && apparmor_parser -r "$f"
    \\echo "The new profile could not be loaded; the old one was put back." >&2
    \\exit 1
;

/// Creates a new profile stub for a program ($1), in complain mode, with aa-autodep.
pub fn newProfileArgs(path: []const u8, argv: *[3][]const u8) Error!usize {
    if (!validPath(path)) return error.BadPath;
    argv[0] = "aa-autodep";
    argv[1] = path;
    return 2;
}

// ---- SELinux ---------------------------------------------------------------------------------

/// The boot-time mode in /etc/selinux/config: enforcing, permissive or disabled.
pub fn modeValid(mode: []const u8) bool {
    return std.mem.eql(u8, mode, "enforcing") or std.mem.eql(u8, mode, "permissive") or std.mem.eql(u8, mode, "disabled");
}

/// $1 = the mode. Rewrites the SELINUX= line (and adds one when there is none).
pub const set_boot_mode_script =
    \\c=/etc/selinux/config
    \\[ -f "$c" ] && [ ! -f "$c.dkde-backup" ] && cp "$c" "$c.dkde-backup"
    \\if grep -q '^SELINUX=' "$c" 2>/dev/null; then sed -i "s/^SELINUX=.*/SELINUX=$1/" "$c"; else echo "SELINUX=$1" >> "$c"; fi
;

/// Builds a policy module from audit lines on standard input and installs it ($1 = module name).
pub const allow_script =
    \\d=$(mktemp -d) || exit 1; cd "$d" || exit 1
    \\audit2allow -M "$1" || { rm -rf "$d"; exit 1; }
    \\semodule -i "$1.pp"; r=$?; rm -rf "$d"; exit $r
;

/// A module name from a denial: dkde_<domain>_<target type>, lower case, safe characters only.
pub fn moduleName(a: std.mem.Allocator, d: security.Denial) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "dkde_");
    for ([_][]const u8{ d.confinement, d.target_type }) |part| {
        if (part.len == 0) continue;
        if (out.items.len > 5) try out.append(a, '_');
        for (part) |c| if (std.ascii.isAlphanumeric(c) or c == '_') try out.append(a, std.ascii.toLower(c));
    }
    if (out.items.len <= 5 or out.items.len > 64) return error.BadName;
    return out.items;
}

pub fn validType(t: []const u8) bool {
    if (t.len == 0 or t.len > 64) return false;
    for (t) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

pub const Port = struct { type_name: []const u8, proto: []const u8, ports: []const u8 };

/// `semanage port -l`: "http_port_t   tcp   80, 81, 443, 488".
pub fn parsePorts(a: std.mem.Allocator, text: []const u8) ![]Port {
    var list: std.ArrayList(Port) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (raw.len == 0 or raw[0] == ' ' or std.mem.startsWith(u8, raw, "SELinux")) continue;
        var it = std.mem.tokenizeScalar(u8, raw, ' ');
        const name = it.next() orelse continue;
        if (!std.mem.endsWith(u8, name, "_t")) continue;
        const proto = it.next() orelse continue;
        const rest = std.mem.trim(u8, it.rest(), " ");
        if (rest.len == 0) continue;
        try list.append(a, .{ .type_name = try a.dupe(u8, name), .proto = try a.dupe(u8, proto), .ports = try a.dupe(u8, rest) });
    }
    return list.items;
}

pub const Module = struct { name: []const u8, version: []const u8, disabled: bool };

/// `semodule -l --full` or `-l`: "name version" or "100 name pp".
pub fn parseModules(a: std.mem.Allocator, text: []const u8) ![]Module {
    var list: std.ArrayList(Module) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const first = it.next() orelse continue;
        // The full form leads with the priority number.
        const numeric = std.fmt.parseInt(u32, first, 10) catch null;
        const name = if (numeric != null) (it.next() orelse continue) else first;
        const version = if (numeric != null) "" else (it.next() orelse "");
        const disabled = std.mem.indexOf(u8, line, "Disabled") != null;
        if (!validName(name)) continue;
        try list.append(a, .{ .name = try a.dupe(u8, name), .version = try a.dupe(u8, version), .disabled = disabled });
    }
    return list.items;
}

test "names and paths are checked" {
    try std.testing.expect(validName("usr.bin.evince") and validName("dkde_httpd_t") and !validName("a b") and !validName("") and !validName("x;y"));
    try std.testing.expect(validPath("/etc/shadow") and validPath("/home/me/My Docs/a.txt"));
    try std.testing.expect(!validPath("etc/x") and !validPath("/a/../b") and !validPath("/a\"b") and !validPath("/a$b") and !validPath("/a\nb") and !validPath("/a/*"));
    try std.testing.expect(validType("httpd_sys_content_t") and !validType("a b") and !validType("a;b"));
    try std.testing.expect(modeValid("permissive") and !modeValid("Enforcing") and !modeValid("on; reboot"));
}

test "AppArmor rules from refusals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [128]u8 = undefined;
    var tb: [16]u8 = undefined;
    const open = security.parseAppArmor("apparmor=\"DENIED\" operation=\"open\" class=\"file\" profile=\"firefox\" name=\"/etc/shadow\" comm=\"firefox\" requested_mask=\"rw\" denied_mask=\"rw\"", &buf, &tb).?;
    try std.testing.expectEqualStrings("/etc/shadow rw,", (try appArmorRule(a, open)).?);
    const both = security.parseAppArmor("apparmor=\"DENIED\" operation=\"open\" class=\"file\" profile=\"p\" name=\"/var/log/x\" comm=\"c\" requested_mask=\"ac\"", &buf, &tb).?;
    try std.testing.expectEqualStrings("/var/log/x w,", (try appArmorRule(a, both)).?);
    const cap = security.parseAppArmor("apparmor=\"DENIED\" operation=\"capable\" class=\"cap\" profile=\"ping\" comm=\"ping\" capname=\"net_raw\"", &buf, &tb).?;
    try std.testing.expectEqualStrings("capability net_raw,", (try appArmorRule(a, cap)).?);
    const ex = security.parseAppArmor("apparmor=\"DENIED\" operation=\"exec\" class=\"file\" profile=\"p\" name=\"/bin/ls\" comm=\"sh\" requested_mask=\"x\"", &buf, &tb).?;
    try std.testing.expectEqualStrings("/bin/ls ix,", (try appArmorRule(a, ex)).?);
    const net = security.parseAppArmor("apparmor=\"DENIED\" operation=\"connect\" class=\"net\" profile=\"p\" comm=\"c\" family=\"inet\" sock_type=\"stream\"", &buf, &tb).?;
    try std.testing.expectEqualStrings("network inet stream,", (try appArmorRule(a, net)).?);
    const spaced = security.parseAppArmor("apparmor=\"DENIED\" operation=\"open\" class=\"file\" profile=\"p\" name=\"/home/me/My Docs/a.txt\" comm=\"c\" requested_mask=\"r\"", &buf, &tb).?;
    try std.testing.expectEqualStrings("\"/home/me/My Docs/a.txt\" r,", (try appArmorRule(a, spaced)).?);
    const evil = security.parseAppArmor("apparmor=\"DENIED\" operation=\"open\" class=\"file\" profile=\"p\" name=\"/x\\\" } /etc/** rw,\" comm=\"c\" requested_mask=\"r\"", &buf, &tb);
    if (evil) |d| try std.testing.expectError(error.BadPath, appArmorRule(a, d));
    try std.testing.expectEqualStrings("usr.bin.evince", try profileFile(a, "/usr/bin/evince"));
    try std.testing.expectEqualStrings("firefox", try profileFile(a, "firefox"));
    try std.testing.expectError(error.BadName, profileFile(a, "/usr/bin/a b"));
}

test "SELinux module names, ports and modules" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var buf: [128]u8 = undefined;
    var tb: [16]u8 = undefined;
    const d = security.parseAvc("avc:  denied  { read } for pid=1 comm=\"httpd\" name=\"x\" scontext=system_u:system_r:httpd_t:s0 tcontext=unconfined_u:object_r:user_home_t:s0 tclass=file permissive=0", &buf, &tb).?;
    try std.testing.expectEqualStrings("dkde_httpd_t_user_home_t", try moduleName(a, d));
    const ports = try parsePorts(a, "SELinux Port Type              Proto    Port Number\n\nhttp_port_t                    tcp      80, 81, 443\nssh_port_t                     tcp      22\n");
    try std.testing.expectEqual(@as(usize, 2), ports.len);
    try std.testing.expectEqualStrings("80, 81, 443", ports[0].ports);
    const mods = try parseModules(a, "abrt\t1.4.1\napache\t2.8.0\ndkde_x\t1.0 Disabled\n");
    try std.testing.expectEqual(@as(usize, 3), mods.len);
    try std.testing.expect(mods[2].disabled and !mods[0].disabled);
    const full = try parseModules(a, "100 abrt pp\n400 mine cil\n");
    try std.testing.expectEqualStrings("mine", full[1].name);
}

/// Runs `script` with its system folders moved into `root`, a stand-in apparmor_parser on PATH.
fn runProfileScript(root: []const u8, new_text: []const u8) !u8 {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const etc = try std.fmt.allocPrint(gpa, "{s}/etc", .{root});
    defer gpa.free(etc);
    const state = try std.fmt.allocPrint(gpa, "{s}/state", .{root});
    defer gpa.free(state);
    const a = try std.mem.replaceOwned(u8, gpa, save_profile_script, "/etc/apparmor.d", etc);
    defer gpa.free(a);
    const script = try std.mem.replaceOwned(u8, gpa, a, "/var/lib/dkde", state);
    defer gpa.free(script);
    const line = try std.fmt.allocPrint(gpa, "printf '%s' '{s}' | PATH={s}/bin:/usr/bin:/bin sh -c \"$1\" sh usr.bin.thing", .{ new_text, root });
    defer gpa.free(line);
    const result = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", line, "sh", script } });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    return result.term.exited;
}

test "a rule that does not load is taken out again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "etc/local");
    try tmp.dir.createDirPath(io, "bin");
    // Refuses a profile whose local file holds a BAD rule.
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/apparmor_parser", .data =
        \\#!/bin/sh
        \\for last; do :; done
        \\! grep -qs BAD "${last%/*}/local/${last##*/}"
        \\
    , .flags = .{ .permissions = .executable_file } });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/usr.bin.thing", .data = "include <local/usr.bin.thing>\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/plain", .data = "no include here\n" });
    const etc = try std.fmt.allocPrint(gpa, "{s}/etc", .{root});
    defer gpa.free(etc);
    const script = try std.mem.replaceOwned(u8, gpa, add_rule_script, "/etc/apparmor.d", etc);
    defer gpa.free(script);
    const path = try std.fmt.allocPrint(gpa, "PATH={s}/bin:/usr/bin:/bin", .{root});
    defer gpa.free(path);
    const Case = struct { file: []const u8, rule: []const u8, exit: u8, local: []const u8 };
    var buf: [128]u8 = undefined;
    for ([_]Case{
        .{ .file = "usr.bin.thing", .rule = "BAD,", .exit = 1, .local = "" },
        .{ .file = "usr.bin.thing", .rule = "/a r,", .exit = 0, .local = "/a r,\n" },
        .{ .file = "usr.bin.thing", .rule = "BAD,", .exit = 1, .local = "/a r,\n" },
        .{ .file = "plain", .rule = "/a r,", .exit = 1, .local = "" },
    }) |case| {
        const result = try std.process.run(gpa, io, .{ .argv = &.{ "/usr/bin/env", path, "/bin/sh", "-c", script, "sh", case.file, case.rule } });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        try std.testing.expectEqual(case.exit, result.term.exited);
        var name_buf: [64]u8 = undefined;
        const local = try std.fmt.bufPrint(&name_buf, "etc/local/{s}", .{case.file});
        const now = tmp.dir.readFile(io, local, &buf) catch "";
        try std.testing.expectEqualStrings(case.local, now);
    }
}

test "saving a profile leaves only profiles where AppArmor looks" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "etc");
    try tmp.dir.createDirPath(io, "bin");
    // It refuses text with BAD in it, and fails to load text with NOLOAD in it.
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/apparmor_parser", .data =
        \\#!/bin/sh
        \\for last; do :; done
        \\if [ "$1" = -Q ]; then ! grep -q BAD "$last"; else ! grep -q NOLOAD "$last"; fi
        \\
    , .flags = .{ .permissions = .executable_file } });
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/usr.bin.thing", .data = "original" });
    // What an earlier version left behind.
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/usr.bin.thing.dkde-backup", .data = "the very first" });

    const Check = struct {
        fn is(dir: std.Io.Dir, path: []const u8, want: []const u8) !void {
            var buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings(want, try dir.readFile(std.testing.io, path, &buf));
        }
        fn onlyTheProfile(dir: std.Io.Dir) !void {
            var etc = try dir.openDir(std.testing.io, "etc", .{ .iterate = true });
            defer etc.close(std.testing.io);
            var it = etc.iterate();
            var n: usize = 0;
            while (try it.next(std.testing.io)) |e| : (n += 1) try std.testing.expectEqualStrings("usr.bin.thing", e.name);
            try std.testing.expectEqual(@as(usize, 1), n);
        }
    };

    try std.testing.expectEqual(@as(u8, 0), try runProfileScript(root, "tighter"));
    try Check.is(tmp.dir, "etc/usr.bin.thing", "tighter");
    try Check.is(tmp.dir, "state/backups/apparmor/usr.bin.thing", "the very first");
    try Check.onlyTheProfile(tmp.dir);

    // Text that does not parse, and text that does not load: the profile stays.
    try std.testing.expectEqual(@as(u8, 1), try runProfileScript(root, "BAD"));
    try Check.is(tmp.dir, "etc/usr.bin.thing", "tighter");
    try std.testing.expectEqual(@as(u8, 1), try runProfileScript(root, "NOLOAD"));
    try Check.is(tmp.dir, "etc/usr.bin.thing", "tighter");
    try Check.onlyTheProfile(tmp.dir);

    // No place for the backup: nothing changes.
    try tmp.dir.deleteTree(io, "state");
    try tmp.dir.writeFile(io, .{ .sub_path = "state", .data = "a file in the way" });
    try std.testing.expectEqual(@as(u8, 1), try runProfileScript(root, "other"));
    try Check.is(tmp.dir, "etc/usr.bin.thing", "tighter");
}
