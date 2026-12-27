// SPDX-License-Identifier: GPL-2.0-or-later
//! Account management helpers for the User settings page. Pure functions
//! over the contents of /etc/passwd and /etc/group, so they are unit tested,
//! plus the fixed shell scripts used for the privileged steps.
//!
//! The scripts take every user-supplied value as a positional parameter
//! (`$1`, `$2`, ...) and never splice it into the script text, so a name or
//! password cannot be interpreted as shell code.

const std = @import("std");
const userdb = @import("common").userdb;
const testing = std.testing;

pub const User = struct {
    name: []const u8,
    uid: u32,
    /// The part of the GECOS field before the first comma.
    full_name: []const u8,
    shell: []const u8,
};

/// Accounts a person logs in with: uid 1000 and up (below the "nobody"
/// range) and a real shell. Slices point into `content`.
pub fn parsePasswd(allocator: std.mem.Allocator, content: []const u8) ![]User {
    var out: std.ArrayList(User) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const e = userdb.parsePasswd(line) orelse continue;
        if (e.uid < 1000 or e.uid >= 60000) continue;
        if (std.mem.endsWith(u8, e.shell, "nologin") or std.mem.endsWith(u8, e.shell, "/false")) continue;
        const comma = std.mem.indexOfScalar(u8, e.gecos, ',') orelse e.gecos.len;
        try out.append(allocator, .{ .name = e.name, .uid = e.uid, .full_name = e.gecos[0..comma], .shell = e.shell });
    }
    return out.toOwnedSlice(allocator);
}

/// Debian's rule for new names: lower-case letters, digits, `_` and `-`,
/// starting with a letter or `_`, at most 32 characters.
pub fn isValidUsername(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    if (!(std.ascii.isLower(name[0]) or name[0] == '_')) return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

/// The full name goes into a colon-separated file, so those and control
/// characters are not allowed.
pub fn isValidFullName(text: []const u8) bool {
    if (text.len > 100) return false;
    for (text) |c| if (c == ':' or c == ',' or c < 0x20 or c == 0x7f) return false;
    return true;
}

const admin_groups = [_][]const u8{ "sudo", "wheel", "admin" };

/// The group that grants administrator rights on this system.
pub fn adminGroup(group_file: []const u8) ?[]const u8 {
    for (admin_groups) |wanted| {
        var lines = std.mem.splitScalar(u8, group_file, '\n');
        while (lines.next()) |line| {
            const g = userdb.parseGroup(line) orelse continue;
            if (std.mem.eql(u8, g.name, wanted)) return wanted;
        }
    }
    return null;
}

/// Whether `user` is listed as a member of `group` in /etc/group.
pub fn isMember(group_file: []const u8, group: []const u8, user: []const u8) bool {
    var lines = std.mem.splitScalar(u8, group_file, '\n');
    while (lines.next()) |line| {
        const g = userdb.parseGroup(line) orelse continue;
        if (!std.mem.eql(u8, g.name, group)) continue;
        var it = std.mem.tokenizeScalar(u8, g.members, ',');
        while (it.next()) |m| if (std.mem.eql(u8, m, user)) return true;
        return false;
    }
    return false;
}

pub const Group = struct {
    name: []const u8,
    gid: u32,
    /// Comma-separated member names; points into the parsed content.
    members: []const u8,

    /// Groups from gid 1000 up are ones people create; below that they belong
    /// to the system and its packages.
    pub fn isUserGroup(self: Group) bool {
        return self.gid >= 1000 and self.gid < 60000;
    }

    pub fn has(self: Group, user: []const u8) bool {
        var it = std.mem.tokenizeScalar(u8, self.members, ',');
        while (it.next()) |m| if (std.mem.eql(u8, m, user)) return true;
        return false;
    }
};

/// All groups in /etc/group, in file order. Slices point into `content`.
pub fn parseGroups(allocator: std.mem.Allocator, content: []const u8) ![]Group {
    var out: std.ArrayList(Group) = .empty;
    errdefer out.deinit(allocator);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const g = userdb.parseGroup(line) orelse continue;
        try out.append(allocator, .{ .name = g.name, .gid = g.gid, .members = g.members });
    }
    return out.toOwnedSlice(allocator);
}

/// Group names are passed to the privileged script as one space-separated
/// word list, so they must contain no spaces or shell-special characters.
pub fn isValidGroupName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    if (!(std.ascii.isLower(name[0]) or name[0] == '_')) return false;
    for (name) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-' or c == '.')) return false;
    }
    return true;
}

pub fn exists(users: []const User, name: []const u8) bool {
    for (users) |u| if (std.mem.eql(u8, u.name, name)) return true;
    return false;
}

/// A password reaches the scripts as one line on stdin, so it cannot hold a
/// line break.
pub fn isValidPassword(text: []const u8) bool {
    return text.len > 0 and std.mem.indexOfAny(u8, text, "\r\n\x00") == null;
}

/// `sh -c <script> sh $1=name $2=full name $3=yes|no $4=admin group`; stdin
/// carries the new account's password on its first line. `IFS=` keeps the
/// spaces at the ends of a password.
///
/// If the password is refused the new account is removed again. Its home
/// folder goes too only when it is certain `useradd` made it: a folder that
/// was there before (from an earlier account of that name, say) is kept.
pub const add_script =
    \\set -e
    \\IFS= read -r pw
    \\base=$(useradd -D | sed -n 's/^HOME=//p')
    \\made_home=no
    \\if [ -n "$base" ] && [ ! -e "$base/$1" ] && [ ! -L "$base/$1" ]; then made_home=yes; fi
    \\groups=
    \\for g in $5; do
    \\    if getent group "$g" >/dev/null 2>&1; then groups="${groups:+$groups,}$g"; fi
    \\done
    \\if [ "$3" = yes ]; then groups="${groups:+$groups,}$4"; fi
    \\if [ -n "$groups" ]; then
    \\    useradd -m -s /bin/bash -c "$2" -G "$groups" -- "$1"
    \\else
    \\    useradd -m -s /bin/bash -c "$2" -- "$1"
    \\fi
    \\if ! printf '%s:%s\n' "$1" "$pw" | chpasswd; then
    \\    if [ "$made_home" = yes ]; then remove=-r; else remove=; fi
    \\    if userdel $remove -- "$1"; then
    \\        echo "The password could not be set, so the account was not created." >&2
    \\    else
    \\        echo "The password could not be set. The account $1 was created and could not be removed." >&2
    \\    fi
    \\    exit 1
    \\fi
;

/// The groups a new standard account joins, when they exist here: devices a person at the desk uses.
pub const default_groups = "video render audio input cdrom plugdev dialout lp lpadmin kvm network netdev bluetooth";

/// `sh -c <script> sh $1=user $2=groups to join $3=groups to leave`, each
/// a space-separated list of validated group names.
pub const groups_script =
    \\u="$1"; rc=0
    \\for g in $2; do usermod -aG "$g" -- "$u" || rc=$?; done
    \\for g in $3; do gpasswd -d "$u" "$g" >/dev/null || rc=$?; done
    \\exit $rc
;

/// `sh -c <script> sh $1=name`; stdin carries the new password.
pub const password_script =
    \\set -e
    \\IFS= read -r pw
    \\printf '%s:%s\n' "$1" "$pw" | chpasswd
;

test "parsePasswd keeps people, not system accounts" {
    const a = std.testing.allocator;
    const passwd =
        \\root:x:0:0:root:/root:/bin/bash
        \\daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin
        \\dakota:x:1000:1000:Dakota Smith,,,:/home/dakota:/bin/bash
        \\guest:x:1001:1001::/home/guest:/bin/sh
        \\svc:x:1002:1002:Service:/var/svc:/usr/sbin/nologin
        \\nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin
        \\
    ;
    const users = try parsePasswd(a, passwd);
    defer a.free(users);
    try std.testing.expectEqual(@as(usize, 2), users.len);
    try std.testing.expectEqualStrings("dakota", users[0].name);
    try std.testing.expectEqualStrings("Dakota Smith", users[0].full_name);
    try std.testing.expectEqualStrings("", users[1].full_name);
}

test "username rules" {
    try std.testing.expect(isValidUsername("alice"));
    try std.testing.expect(isValidUsername("_svc-1"));
    try std.testing.expect(!isValidUsername("Alice"));
    try std.testing.expect(!isValidUsername("1abc"));
    try std.testing.expect(!isValidUsername(""));
    try std.testing.expect(!isValidUsername("a b"));
    try std.testing.expect(!isValidUsername("x;rm -rf /"));
    try std.testing.expect(!isValidUsername("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
}

test "full name rules" {
    try std.testing.expect(isValidFullName("Alice B. Carol"));
    try std.testing.expect(isValidFullName(""));
    try std.testing.expect(!isValidFullName("a:b"));
    try std.testing.expect(!isValidFullName("a,b"));
    try std.testing.expect(!isValidFullName("a\nb"));
}

test "admin group and membership" {
    const groups = "root:x:0:\nsudo:x:27:dakota,alice\nusers:x:100:\n";
    try std.testing.expectEqualStrings("sudo", adminGroup(groups).?);
    try std.testing.expect(isMember(groups, "sudo", "alice"));
    try std.testing.expect(!isMember(groups, "sudo", "bob"));
    try std.testing.expect(adminGroup("root:x:0:\n") == null);
    try std.testing.expectEqualStrings("wheel", adminGroup("wheel:x:10:me\n").?);
}

test "groups parse and report members" {
    const a = std.testing.allocator;
    const groups = try parseGroups(a, "root:x:0:\nsudo:x:27:dakota,alice\nstaff:x:1005:bob\n");
    defer a.free(groups);
    try std.testing.expectEqual(@as(usize, 3), groups.len);
    try std.testing.expect(groups[1].has("alice"));
    try std.testing.expect(!groups[1].has("bob"));
    try std.testing.expect(!groups[1].isUserGroup());
    try std.testing.expect(groups[2].isUserGroup());
}

test "group name rules" {
    try std.testing.expect(isValidGroupName("docker"));
    try std.testing.expect(isValidGroupName("my.group-1"));
    try std.testing.expect(!isValidGroupName("Docker"));
    try std.testing.expect(!isValidGroupName("a b"));
    try std.testing.expect(!isValidGroupName("a;b"));
    try std.testing.expect(!isValidGroupName(""));
}

test "exists" {
    const users = [_]User{.{ .name = "a", .uid = 1000, .full_name = "", .shell = "/bin/sh" }};
    try std.testing.expect(exists(&users, "a"));
    try std.testing.expect(!exists(&users, "b"));
}

// The scripts run here with shell functions standing in for the account tools,
// so no real one can be reached. Each stand-in prints what it was given.
const stand_ins =
    \\useradd() { if [ "$1" = -D ]; then echo "HOME=$FAKE_BASE"; return 0; fi; printf 'useradd[%s]' "$@"; echo; return "${FAIL_ADD:-0}"; }
    \\chpasswd() { IFS= read -r line; printf 'chpasswd[%s]\n' "$line"; if [ -n "$FAIL_PASSWORD" ]; then echo refused >&2; return 1; fi; }
    \\userdel() { printf 'userdel[%s]' "$@"; echo; return "${FAIL_DEL:-0}"; }
    \\usermod() { printf 'usermod[%s]' "$@"; echo; return "${FAIL_MOD:-0}"; }
    \\gpasswd() { printf 'gpasswd[%s]' "$@" >&2; echo >&2; return "${FAIL_GPASSWD:-0}"; }
    \\
;

const Ran = struct {
    result: std.process.RunResult,

    fn deinit(self: Ran) void {
        testing.allocator.free(self.result.stdout);
        testing.allocator.free(self.result.stderr);
    }

    fn said(self: Ran, text: []const u8) bool {
        return std.mem.indexOf(u8, self.result.stdout, text) != null;
    }

    fn lastError(self: Ran) []const u8 {
        const trimmed = std.mem.trimEnd(u8, self.result.stderr, "\n");
        const at = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return trimmed;
        return trimmed[at + 1 ..];
    }
};

/// Runs `script` with `args` as its parameters and `password` on stdin.
/// `setup` is shell text that sets what the stand-ins do.
fn runScript(comptime script: []const u8, setup: []const u8, password: []const u8, args: []const []const u8) !Ran {
    // $1 is the password, $2 the stand-ins' settings, $3 the script under test.
    const outer = "pw=$1; setup=$2; inner=$3; shift 3; printf '%s\\n' \"$pw\" | sh -c \"$setup\n$inner\" sh \"$@\"";
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "sh", "-c", outer, "sh", password, setup, stand_ins ++ script });
    try argv.appendSlice(testing.allocator, args);
    return .{ .result = try std.process.run(testing.allocator, testing.io, .{ .argv = argv.items }) };
}

const spaced = "  two  spaces \\ $HOME '\" * ";

test "a password reaches chpasswd exactly as typed" {
    for ([_]Ran{
        try runScript(add_script, "FAKE_BASE=/nonexistent-dkde", spaced, &.{ "alice", "Alice B", "no", "sudo" }),
        try runScript(password_script, "", spaced, &.{"alice"}),
    }) |ran| {
        defer ran.deinit();
        try testing.expectEqual(@as(u8, 0), ran.result.term.exited);
        try testing.expect(ran.said("chpasswd[alice:" ++ spaced ++ "]\n"));
        try testing.expect(!ran.said("userdel"));
    }
}

test "an administrator is made by the one useradd call" {
    const ran = try runScript(add_script, "FAKE_BASE=/nonexistent-dkde", "pw", &.{ "alice", "Alice B", "yes", "wheel" });
    defer ran.deinit();
    try testing.expect(ran.said("useradd[-m]useradd[-s]useradd[/bin/bash]useradd[-c]useradd[Alice B]useradd[-G]useradd[wheel]useradd[--]useradd[alice]\n"));
}

test "nothing else happens when useradd fails" {
    const ran = try runScript(add_script, "FAKE_BASE=/nonexistent-dkde; FAIL_ADD=9", "pw", &.{ "alice", "", "no", "sudo" });
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 9), ran.result.term.exited);
    try testing.expect(!ran.said("chpasswd"));
    try testing.expect(!ran.said("userdel"));
}

test "a refused password removes the new account" {
    const ran = try runScript(add_script, "FAKE_BASE=/nonexistent-dkde; FAIL_PASSWORD=1", "pw", &.{ "alice", "", "no", "sudo" });
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 1), ran.result.term.exited);
    try testing.expect(ran.said("userdel[-r]userdel[--]userdel[alice]\n"));
    try testing.expectEqualStrings("The password could not be set, so the account was not created.", ran.lastError());
}

test "removing the new account keeps a home folder that was already there" {
    // /etc stands for an existing home; with no known base nothing is certain either.
    for ([_][]const u8{ "FAKE_BASE=/; FAIL_PASSWORD=1", "FAKE_BASE=; FAIL_PASSWORD=1" }) |setup| {
        const ran = try runScript(add_script, setup, "pw", &.{ "etc", "", "no", "sudo" });
        defer ran.deinit();
        try testing.expect(ran.said("userdel[--]userdel[etc]\n"));
        try testing.expect(!ran.said("userdel[-r]"));
    }
}

test "an account that cannot be removed is reported" {
    const ran = try runScript(add_script, "FAKE_BASE=/nonexistent-dkde; FAIL_PASSWORD=1; FAIL_DEL=8", "pw", &.{ "alice", "", "no", "sudo" });
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 1), ran.result.term.exited);
    try testing.expectEqualStrings("The password could not be set. The account alice was created and could not be removed.", ran.lastError());
}

test "password rules" {
    try testing.expect(isValidPassword(spaced));
    try testing.expect(!isValidPassword(""));
    try testing.expect(!isValidPassword("a\nb"));
    try testing.expect(!isValidPassword("a\rb"));
}

test "joining a group adds to a person's groups and never replaces them" {
    const ran = try runScript(groups_script, "", "", &.{ "alice", "audio video", "games" });
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 0), ran.result.term.exited);
    // -aG, one group at a time: -G alone would take away every other group.
    try testing.expectEqualStrings("usermod[-aG]usermod[audio]usermod[--]usermod[alice]\nusermod[-aG]usermod[video]usermod[--]usermod[alice]\n", ran.result.stdout);
    // Leaving a group goes through gpasswd -d (its output is not wanted).
    try testing.expectEqualStrings("gpasswd[-d]gpasswd[alice]gpasswd[games]\n", ran.result.stderr);
}

test "the group script goes on after a failure and reports it" {
    const ran = try runScript(groups_script, "FAIL_MOD=6", "", &.{ "alice", "audio video", "games" });
    defer ran.deinit();
    try testing.expectEqual(@as(u8, 6), ran.result.term.exited);
    // A group that changed meanwhile does not keep the others from being changed.
    try testing.expectEqualStrings("usermod[-aG]usermod[audio]usermod[--]usermod[alice]\nusermod[-aG]usermod[video]usermod[--]usermod[alice]\n", ran.result.stdout);
    try testing.expectEqualStrings("gpasswd[-d]gpasswd[alice]gpasswd[games]\n", ran.result.stderr);
}
