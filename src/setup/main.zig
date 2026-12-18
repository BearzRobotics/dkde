// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-setup: a first-run check that finds what is missing for a working
//! dkde session and fixes what it can.
//!
//! Two kinds of fix:
//!   * user-level: files under the user's own config directory. Applied after
//!     one confirmation; existing labwc files are only added to, and backed up
//!     once before the first edit.
//!   * system-level: anything that needs root. Never run silently: the exact
//!     command and the reason are shown, and each is run only on a "y".
//!
//! `dkde-setup --check` only reports (exit status 1 if something is missing);
//! `dkde-setup --yes` applies the user-level fixes without asking.

const std = @import("std");
const cli = @import("cli");
const glib = @import("glib2");
const giounix = @import("giounix2");
const gobject = @import("gobject2");
const core = @import("core");

extern fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern fn system(command: [*:0]const u8) c_int;

fn out(text: []const u8) void {
    var rest = text;
    while (rest.len > 0) {
        const n = write(1, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    out(std.fmt.bufPrint(&buf, fmt, args) catch return);
}

/// Asks a yes/no question; `default` is used for a bare Enter or end of input.
fn confirm(question: []const u8, default: bool) bool {
    print("{s} [{s}] ", .{ question, if (default) "Y/n" else "y/N" });
    return readAnswer(0, default);
}

/// Reads one whole line from `fd`, so that nothing of a long answer is left to
/// answer the next question.
fn readAnswer(fd: c_int, default: bool) bool {
    var line: [16]u8 = undefined;
    var len: usize = 0;
    var too_long = false;
    while (true) {
        var byte: [1]u8 = undefined;
        if (read(fd, &byte, 1) != 1) {
            // The end of input in the middle of a line is not a yes.
            if (len > 0 or too_long) return false;
            return default;
        }
        if (byte[0] == '\n') break;
        if (len < line.len) {
            line[len] = byte[0];
            len += 1;
        } else if (!std.ascii.isWhitespace(byte[0])) too_long = true;
    }
    return !too_long and answerOf(line[0..len], default);
}

/// Only "y" and "yes" agree; an empty line takes the default.
fn answerOf(line: []const u8, default: bool) bool {
    const answer = std.mem.trim(u8, line, " \t\r");
    if (answer.len == 0) return default;
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

extern fn pipe(fds: *[2]c_int) c_int;
extern fn close(fd: c_int) c_int;

test "each question takes a whole line, and only yes agrees" {
    var fds: [2]c_int = undefined;
    try std.testing.expectEqual(@as(c_int, 0), pipe(&fds));
    defer _ = close(fds[0]);
    const typed = "no thanks, maybe yesterday\ny\n  YES \nyep\n\ny";
    try std.testing.expectEqual(@as(isize, typed.len), write(fds[1], typed.ptr, typed.len));
    _ = close(fds[1]);
    // The long line is one refusal: its tail does not answer what follows.
    try std.testing.expect(!readAnswer(fds[0], false));
    try std.testing.expect(readAnswer(fds[0], false));
    try std.testing.expect(readAnswer(fds[0], false));
    try std.testing.expect(!readAnswer(fds[0], true));
    try std.testing.expect(readAnswer(fds[0], true));
    // A line cut off by the end of input is not agreed to; plain end of input is the default.
    try std.testing.expect(!readAnswer(fds[0], true));
    try std.testing.expect(readAnswer(fds[0], true));
}

const Status = enum { ok, todo, info };

const Item = struct {
    title: []const u8,
    status: Status,
    detail: []const u8 = "",
    /// User-level fix: new content for `path`, owned by the checker's allocator.
    write_path: ?[:0]const u8 = null,
    write_content: ?[]const u8 = null,
    /// User-level fix: folders to create (absolute paths).
    make_dirs: []const [:0]const u8 = &.{},
    /// System-level fix: a shell command (needs root) and why.
    command: ?[]const u8 = null,
    reason: []const u8 = "",
};

const Setup = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,
    /// Everything allocated for items lives here.
    arena: std.heap.ArenaAllocator,

    fn init(allocator: std.mem.Allocator) Setup {
        return .{ .allocator = allocator, .arena = .init(allocator) };
    }

    fn deinit(self: *Setup) void {
        self.items.deinit(self.allocator);
        self.arena.deinit();
    }

    fn add(self: *Setup, item: Item) void {
        self.items.append(self.allocator, item) catch {};
    }

    fn fmt(self: *Setup, comptime f: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), f, args) catch "";
    }

    fn fmtZ(self: *Setup, comptime f: []const u8, args: anytype) [:0]const u8 {
        return std.fmt.allocPrintSentinel(self.arena.allocator(), f, args, 0) catch "";
    }

    fn readFile(self: *Setup, path: [:0]const u8) ?[]const u8 {
        var contents: [*]u8 = undefined;
        var length: usize = 0;
        if (glib.fileGetContents(path, &contents, &length, null) == 0) return null;
        defer glib.free(contents);
        return self.arena.allocator().dupe(u8, contents[0..length]) catch null;
    }

    fn exists(path: [:0]const u8) bool {
        return glib.fileTest(path, .{ .exists = true }) != 0;
    }

    /// The text of a file that is about to be added to: empty when there is
    /// none, null when it is there and cannot be read. Taking that for empty
    /// would replace it with dkde's lines alone.
    fn editable(self: *Setup, path: [:0]const u8) ?[]const u8 {
        if (!exists(path)) return "";
        return self.readFile(path);
    }

    fn addUnreadable(self: *Setup, title: []const u8, path: []const u8) void {
        self.add(.{ .title = title, .status = .info, .detail = self.fmt("{s} cannot be read; it is left as it is", .{path}) });
    }

    /// Writes `content` to `path`, keeping one copy of what was there before
    /// the first edit. Nothing is written when that copy cannot be made.
    fn writeKeepingBackup(self: *Setup, path: [:0]const u8, content: []const u8) bool {
        const backup = self.fmtZ("{s}.dkde-backup", .{path});
        if (exists(path) and !exists(backup)) {
            const old = self.readFile(path) orelse return false;
            if (!core.fsio.tryWrite(backup, old)) return false;
        }
        return core.fsio.tryWrite(path, content);
    }

    // ---- user-level checks ----------------------------------------------------

    fn labwcFile(self: *Setup, name: []const u8) [:0]const u8 {
        return self.fmtZ("{s}/labwc/{s}", .{ std.mem.span(glib.getUserConfigDir()), name });
    }

    const user_dirs = [_]struct { key: []const u8, name: []const u8 }{
        .{ .key = "DESKTOP", .name = "Desktop" },
        .{ .key = "DOCUMENTS", .name = "Documents" },
        .{ .key = "DOWNLOAD", .name = "Downloads" },
        .{ .key = "MUSIC", .name = "Music" },
        .{ .key = "PICTURES", .name = "Pictures" },
        .{ .key = "VIDEOS", .name = "Videos" },
        .{ .key = "TEMPLATES", .name = "Templates" },
        .{ .key = "PUBLICSHARE", .name = "Public" },
    };

    /// The folders an existing `user-dirs.dirs` names for the standard keys;
    /// they are localised, or moved. One set to the home folder itself is
    /// switched off, and a key that is not there names no folder.
    fn namedUserDirs(arena: std.mem.Allocator, content: []const u8, home: []const u8) ![]const [:0]const u8 {
        var found: std.ArrayList([:0]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const name = std.mem.trim(u8, line[0..eq], " \t");
            const known = for (user_dirs) |d| {
                if (name.len == d.key.len + "XDG__DIR".len and std.mem.startsWith(u8, name, "XDG_") and
                    std.mem.endsWith(u8, name, "_DIR") and std.mem.eql(u8, name[4 .. name.len - 4], d.key)) break true;
            } else false;
            if (!known) continue;
            const quoted = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (quoted.len < 2 or quoted[0] != '"' or quoted[quoted.len - 1] != '"') continue;
            var value: std.ArrayList(u8) = .empty;
            var i: usize = 1;
            while (i + 1 < quoted.len) : (i += 1) {
                if (quoted[i] == '\\' and i + 2 < quoted.len) i += 1;
                try value.append(arena, quoted[i]);
            }
            var path: []const u8 = value.items;
            // The format allows "$HOME/..." and absolute paths, nothing else.
            if (std.mem.startsWith(u8, path, "$HOME/") or std.mem.eql(u8, path, "$HOME")) {
                path = try std.mem.concat(arena, u8, &.{ home, path["$HOME".len..] });
            } else if (!std.fs.path.isAbsolute(path)) continue;
            path = std.mem.trimEnd(u8, path, "/");
            if (path.len == 0 or std.mem.eql(u8, path, std.mem.trimEnd(u8, home, "/"))) continue;
            try found.append(arena, try arena.dupeSentinel(u8, path, 0));
        }
        return found.items;
    }

    /// The standard home folders, and the `user-dirs.dirs` file that names
    /// them (GLib, the file manager and the start menu all read it).
    fn checkUserDirs(self: *Setup) void {
        const home = std.mem.span(glib.getHomeDir());
        const file = self.fmtZ("{s}/user-dirs.dirs", .{std.mem.span(glib.getUserConfigDir())});
        var content: std.ArrayList(u8) = .empty;
        const has_file = exists(file);
        var wanted: []const [:0]const u8 = &.{};
        if (has_file) {
            // Unreadable: nothing is made up beside what it may name.
            wanted = namedUserDirs(self.arena.allocator(), self.readFile(file) orelse "", home) catch &.{};
        } else {
            var english: std.ArrayList([:0]const u8) = .empty;
            for (user_dirs) |d| english.append(self.arena.allocator(), self.fmtZ("{s}/{s}", .{ home, d.name })) catch {};
            wanted = english.items;
        }
        var missing: std.ArrayList([:0]const u8) = .empty;
        for (wanted) |path| if (!exists(path)) missing.append(self.arena.allocator(), path) catch {};
        if (!has_file) {
            content.appendSlice(self.arena.allocator(), "# Written by dkde-setup.\n") catch {};
            for (user_dirs) |d| {
                content.appendSlice(self.arena.allocator(), self.fmt("XDG_{s}_DIR=\"$HOME/{s}\"\n", .{ d.key, d.name })) catch {};
            }
        }
        if (missing.items.len == 0 and has_file) {
            self.add(.{ .title = "standard home folders exist", .status = .ok });
            return;
        }
        self.add(.{
            .title = "standard home folders exist",
            .status = .todo,
            .detail = "create Desktop, Documents, Downloads, Music, Pictures, Videos, Templates and Public as needed",
            .write_path = if (has_file) null else file,
            .write_content = if (has_file) null else content.items,
            .make_dirs = missing.items,
        });
    }

    fn checkAutostart(self: *Setup) void {
        const path = self.labwcFile("autostart");
        const current = self.editable(path) orelse return self.addUnreadable("labwc autostart starts the panel", path);
        const updated = core.labwc.ensureAutostart(self.arena.allocator(), current) catch null;
        if (updated) |content| {
            self.add(.{ .title = "labwc autostart starts the panel", .status = .todo, .detail = self.fmt("add the panel to {s}", .{path}), .write_path = path, .write_content = content });
        } else self.add(.{ .title = "labwc autostart starts the panel", .status = .ok });
    }

    fn checkKeybinds(self: *Setup) void {
        const path = self.labwcFile("rc.xml");
        const current = self.editable(path) orelse return self.addUnreadable("labwc keybindings", path);
        // dkde owns every shortcut, labwc's window ones included, so they can be
        // changed in one place (Settings > Keyboard shortcuts).
        var updated = core.labwc.takeOverKeybinds(self.arena.allocator(), current, &core.labwc.dkde_keybinds) catch null;
        // libinput's own default speed (0) feels slow on most mice: start a little faster, once.
        // Only when the user has not chosen one.
        const base = updated orelse current;
        if (std.mem.indexOf(u8, base, "pointerSpeed") == null) {
            if (core.labwc.setLibinput(self.arena.allocator(), base, "pointerSpeed", "0.4")) |with_speed| updated = with_speed else |_| {}
        }
        const title = "labwc keybindings (dkde's shortcuts, in place of labwc's built-in ones)";
        if (updated) |content| {
            self.add(.{ .title = title, .status = .todo, .detail = self.fmt("add the missing ones to {s} and drop labwc's <default />; your own are kept", .{path}), .write_path = path, .write_content = content });
        } else self.add(.{ .title = title, .status = .ok });
    }

    fn checkEnvironment(self: *Setup) void {
        const path = self.labwcFile("environment");
        const current = self.editable(path) orelse return self.addUnreadable("no accessibility-bus warnings (NO_AT_BRIDGE)", path);
        var has = false;
        var lines = std.mem.splitScalar(u8, current, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, std.mem.trim(u8, line, " \t"), "NO_AT_BRIDGE=")) has = true;
        }
        if (has) return self.add(.{ .title = "no accessibility-bus warnings (NO_AT_BRIDGE)", .status = .ok });
        const content = core.labwc.setEnvVar(self.arena.allocator(), current, "NO_AT_BRIDGE", "1") catch return;
        self.add(.{ .title = "no accessibility-bus warnings (NO_AT_BRIDGE)", .status = .todo, .detail = self.fmt("set NO_AT_BRIDGE=1 in {s} (dkde has no D-Bus/AT-SPI)", .{path}), .write_path = path, .write_content = content });
    }

    fn checkPrograms(self: *Setup) void {
        const names = [_][:0]const u8{ "dkde-panel", "dkde-term", "dkde-files", "dkde-settings" };
        var missing: usize = 0;
        for (names) |name| {
            if (glib.findProgramInPath(name)) |p| glib.free(p) else missing += 1;
        }
        if (missing == 0) return self.add(.{ .title = "dkde programs are on PATH", .status = .ok });
        self.add(.{ .title = "dkde programs are on PATH", .status = .info, .detail = "install them (`zig build install --prefix ~/.local`) and put ~/.local/bin on PATH" });
    }

    fn checkDesktopEntries(self: *Setup) void {
        if (giounix.DesktopAppInfo.new("dkde-term.desktop")) |info| {
            info.as(gobject.Object).unref();
            return self.add(.{ .title = "dkde desktop entries are installed", .status = .ok });
        }
        self.add(.{ .title = "dkde desktop entries are installed", .status = .info, .detail = "the start menu needs them in an applications directory (`zig build install` does this)" });
    }

    fn checkIcons(self: *Setup) void {
        const home = std.mem.span(glib.getHomeDir());
        const candidates = [_][:0]const u8{ "/usr/share/icons/Papirus", self.fmtZ("{s}/.local/share/icons/Papirus", .{home}) };
        for (candidates) |c| if (exists(c)) return self.add(.{ .title = "Papirus icon theme", .status = .ok });
        self.add(.{ .title = "Papirus icon theme", .status = .info, .detail = "install it for the default icons (Ubuntu: sudo apt install papirus-icon-theme)" });
    }

    // ---- system-level checks --------------------------------------------------

    fn isWsl(self: *Setup) bool {
        const release = self.readFile("/proc/sys/kernel/osrelease") orelse return false;
        return std.ascii.findIgnoreCase(release, "microsoft") != null or std.ascii.findIgnoreCase(release, "wsl") != null;
    }

    fn hasLogind() bool {
        return exists("/run/systemd/seats");
    }

    fn checkStickyBit(self: *Setup) void {
        if (!self.isWsl()) return;
        const path: [:0]const u8 = "/tmp/.X11-unix";
        if (!exists(path)) return;
        var info_ok = false;
        // st_mode sticky bit: 0o1000. GLib has no stat; read it through GIO.
        const file = @import("gio2").File.newForPath(path);
        defer file.as(gobject.Object).unref();
        if (file.queryInfo("unix::mode", .{}, null, null)) |info| {
            defer info.as(gobject.Object).unref();
            info_ok = info.getAttributeUint32("unix::mode") & 0o1000 != 0;
        }
        if (info_ok) return self.add(.{ .title = "WSL: /tmp/.X11-unix has the sticky bit", .status = .ok });
        self.add(.{
            .title = "WSL: /tmp/.X11-unix has the sticky bit",
            .status = .todo,
            .command = "sudo chmod +t /tmp/.X11-unix",
            .reason = "labwc prepares for Xwayland and exits when this directory lacks the bit. dkde itself does not use X11. Without it, scripts/dev-session.sh needs a workaround that breaks sudo and Chrome. WSL resets the directory on restart.",
        });
    }

    fn checkSeatGroups(self: *Setup) void {
        if (hasLogind()) return;
        const status = self.readFile("/proc/self/status") orelse return;
        const group_file = self.readFile("/etc/group") orelse return;
        const gids = core.user.parseGroups(self.arena.allocator(), status) catch return;
        var need_video = true;
        var need_input = true;
        var lines = std.mem.splitScalar(u8, group_file, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, ':');
            const name = f.next() orelse continue;
            _ = f.next();
            const gid = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
            const member = std.mem.indexOfScalar(u32, gids, gid) != null;
            if (std.mem.eql(u8, name, "video") and member) need_video = false;
            if (std.mem.eql(u8, name, "input") and member) need_input = false;
        }
        if (!need_video and !need_input) return self.add(.{ .title = "seat access (groups video and input)", .status = .ok });
        self.add(.{
            .title = "seat access (groups video and input)",
            .status = .todo,
            .command = self.fmt("sudo usermod -aG video,input {s}", .{std.mem.span(glib.getUserName())}),
            .reason = "there is no logind here to hand the session its display and input devices, so the user needs these groups (a seat daemon such as seatd is also needed). Log out and in afterwards.",
        });
    }

    /// Without logind the login screen's own labwc gets its seat from seatd too,
    /// as the greetd user, and seatd's socket belongs to a group (video). If that
    /// user is not in it, the screen stays black with "no seat" only in a log.
    fn checkGreeterSeat(self: *Setup) void {
        if (hasLogind()) return;
        const passwd = self.readFile("/etc/passwd") orelse return;
        const group_file = self.readFile("/etc/group") orelse return;
        // The greetd package makes this user; no such user, no login screen to check.
        const greeter = "_greetd";
        var has_user = false;
        var lines = std.mem.splitScalar(u8, passwd, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, greeter ++ ":")) has_user = true;
        }
        if (!has_user) return;
        const member = isMember(group_file, &.{}, greeter, "video") orelse return;
        if (member) return self.add(.{ .title = "login screen seat access (greetd user in group video)", .status = .ok });
        self.add(.{
            .title = "login screen seat access (greetd user in group video)",
            .status = .todo,
            .command = "sudo usermod -aG video " ++ greeter,
            .reason = "the login screen runs as the greetd user and reaches the display through seatd, whose socket belongs to group video. Without this it cannot start (the reason is in /tmp/dkde-greeter-<uid>.log).",
        });
    }

    /// null when the group does not exist; otherwise whether the user is in it,
    /// by the running process's groups or by the member list in /etc/group.
    fn isMember(group_file: []const u8, gids: []const u32, user: []const u8, name: []const u8) ?bool {
        var lines = std.mem.splitScalar(u8, group_file, '\n');
        while (lines.next()) |line| {
            var f = std.mem.splitScalar(u8, line, ':');
            const group = f.next() orelse continue;
            if (!std.mem.eql(u8, group, name)) continue;
            _ = f.next();
            const gid = std.fmt.parseInt(u32, f.next() orelse return false, 10) catch return false;
            if (std.mem.indexOfScalar(u32, gids, gid) != null) return true;
            var members = std.mem.splitScalar(u8, f.next() orelse "", ',');
            while (members.next()) |m| if (std.mem.eql(u8, std.mem.trim(u8, m, " \r"), user)) return true;
            return false;
        }
        return null;
    }

    const service_groups = [_]struct { name: []const u8, why: []const u8 }{
        .{ .name = "audio", .why = "sound devices (without logind)" },
        .{ .name = "netdev", .why = "NetworkManager and airplane mode (rfkill)" },
        .{ .name = "plugdev", .why = "removable drives" },
        .{ .name = "bluetooth", .why = "Bluetooth (BlueZ)" },
        .{ .name = "lpadmin", .why = "managing printers without the root password" },
    };

    /// Groups that let the user reach hardware and services the Settings pages
    /// and quick settings use. Only groups that exist on this system are asked for.
    fn checkServiceGroups(self: *Setup) void {
        const status = self.readFile("/proc/self/status") orelse return;
        const group_file = self.readFile("/etc/group") orelse return;
        const gids = core.user.parseGroups(self.arena.allocator(), status) catch return;
        const user = std.mem.span(glib.getUserName());

        var missing: std.ArrayList(u8) = .empty;
        var reasons: std.ArrayList(u8) = .empty;
        const a = self.arena.allocator();
        for (service_groups) |g| {
            // Without logind nothing else hands out sound devices; with it, audio is not needed.
            if (std.mem.eql(u8, g.name, "audio") and hasLogind()) continue;
            const member = isMember(group_file, gids, user, g.name) orelse continue;
            if (member) continue;
            if (missing.items.len > 0) {
                missing.append(a, ',') catch {};
                reasons.appendSlice(a, "; ") catch {};
            }
            missing.appendSlice(a, g.name) catch {};
            reasons.appendSlice(a, g.name) catch {};
            reasons.appendSlice(a, ": ") catch {};
            reasons.appendSlice(a, g.why) catch {};
        }
        if (missing.items.len == 0) return self.add(.{ .title = "device and service groups", .status = .ok });
        self.add(.{
            .title = "device and service groups",
            .status = .todo,
            .detail = self.fmt("add {s} to: {s}", .{ user, missing.items }),
            .command = self.fmt("sudo usermod -aG {s} {s}", .{ missing.items, user }),
            .reason = self.fmt("these groups let you use hardware and services without root ({s}). Log out and in afterwards.", .{reasons.items}),
        });
    }

    fn checkSessionEntry(self: *Setup) void {
        const path: [:0]const u8 = "/usr/share/wayland-sessions/dkde.desktop";
        if (exists(path)) return self.add(.{ .title = "login-manager session entry", .status = .ok });
        self.add(.{
            .title = "login-manager session entry (optional)",
            .status = .todo,
            .command = "printf '[Desktop Entry]\\nName=dkde\\nComment=The dkde desktop on Wayland\\nExec=env DKDE_SESSION_TYPE=wayland dkde-session\\nType=Application\\nDesktopNames=dkde\\n' | sudo tee /usr/share/wayland-sessions/dkde.desktop >/dev/null",
            .reason = "only needed to pick dkde from a graphical login screen.",
        });
    }

    fn run(self: *Setup) void {
        self.checkUserDirs();
        self.checkAutostart();
        self.checkKeybinds();
        self.checkEnvironment();
        self.checkPrograms();
        self.checkDesktopEntries();
        self.checkIcons();
        self.checkStickyBit();
        self.checkSeatGroups();
        self.checkGreeterSeat();
        self.checkServiceGroups();
        self.checkSessionEntry();
    }

    // ---- reporting and fixing --------------------------------------------------

    fn report(self: *const Setup) usize {
        var todo: usize = 0;
        for (self.items.items) |item| {
            const tag = switch (item.status) {
                .ok => "ok   ",
                .todo => "FIX  ",
                .info => "note ",
            };
            print("  [{s}] {s}\n", .{ tag, item.title });
            if (item.status != .ok and item.detail.len > 0) print("          {s}\n", .{item.detail});
            if (item.status == .todo) todo += 1;
        }
        return todo;
    }

    fn applyUserFixes(self: *Setup) void {
        for (self.items.items) |item| {
            for (item.make_dirs) |dir| {
                if (glib.mkdirWithParents(dir, 0o755) == 0) print("  created {s}\n", .{dir}) else print("  could not create {s}\n", .{dir});
            }
            const path = item.write_path orelse continue;
            const content = item.write_content orelse continue;
            const dir = glib.pathGetDirname(path);
            defer glib.free(dir);
            _ = glib.mkdirWithParents(dir, 0o755);

            if (self.writeKeepingBackup(path, content)) {
                print("  wrote {s}\n", .{path});
            } else print("  could not write {s}\n", .{path});
        }
    }

    fn offerSystemFixes(self: *Setup) void {
        for (self.items.items) |item| {
            const command = item.command orelse continue;
            if (item.status != .todo) continue;
            print("\n{s}\n  why: {s}\n  command: {s}\n", .{ item.title, item.reason, command });
            if (!confirm("Run it now?", false)) {
                print("  skipped; you can run it yourself later.\n", .{});
                continue;
            }
            const z = self.arena.allocator().dupeSentinel(u8, command, 0) catch continue;
            const status = system(z);
            print("  {s}\n", .{if (status == 0) "done" else "the command failed"});
        }
    }
};

test "the home folders are those user-dirs.dirs names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const dirs = try Setup.namedUserDirs(arena.allocator(),
        \\# comment
        \\XDG_DESKTOP_DIR="$HOME/Schreibtisch"
        \\XDG_DOCUMENTS_DIR="/data/Dokumente"
        \\XDG_MUSIC_DIR="$HOME/"
        \\XDG_VIDEOS_DIR="relative"
        \\XDG_OTHER_DIR="$HOME/Other"
    , "/home/u");
    try std.testing.expectEqual(@as(usize, 2), dirs.len);
    try std.testing.expectEqualStrings("/home/u/Schreibtisch", dirs[0]);
    try std.testing.expectEqualStrings("/data/Dokumente", dirs[1]);
}

test "a file is not replaced without the copy of it" {
    if (std.c.getuid() == 0) return error.SkipZigTest; // root reads and writes anything
    var setup = Setup.init(std.testing.allocator);
    defer setup.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const path = setup.fmtZ("{s}/rc.xml", .{dir});
    try std.testing.expectEqualStrings("", setup.editable(path).?);
    try tmp.dir.writeFile(io, .{ .sub_path = "rc.xml", .data = "mine", .flags = .{ .permissions = .fromMode(0) } });
    try std.testing.expectEqual(@as(?[]const u8, null), setup.editable(path));
    // The copy cannot be read for, so nothing is written.
    try std.testing.expect(!setup.writeKeepingBackup(path, "dkde's"));
}

test "group membership by gid or member list" {
    const groups = "netdev:x:108:alice,bob\nplugdev:x:46:\naudio:x:29:bob\n";
    try std.testing.expectEqual(@as(?bool, true), Setup.isMember(groups, &.{}, "alice", "netdev"));
    try std.testing.expectEqual(@as(?bool, false), Setup.isMember(groups, &.{}, "carol", "netdev"));
    try std.testing.expectEqual(@as(?bool, true), Setup.isMember(groups, &.{46}, "carol", "plugdev"));
    try std.testing.expectEqual(@as(?bool, null), Setup.isMember(groups, &.{}, "alice", "bluetooth"));
}

pub const std_options: std.Options = .{ .logFn = core.log.logFn, .log_level = .debug };

/// Written once setup has run for this user; see `--once`.
fn markerPath(allocator: std.mem.Allocator) ?[:0]u8 {
    return core.paths.userStateFile(allocator, "setup-done") catch null;
}

fn markerExists(allocator: std.mem.Allocator) bool {
    const path = markerPath(allocator) orelse return false;
    defer allocator.free(path);
    return glib.fileTest(path, .{ .exists = true }) != 0;
}

fn writeMarker(allocator: std.mem.Allocator) void {
    const path = markerPath(allocator) orelse return;
    defer allocator.free(path);
    const dir = glib.pathGetDirname(path);
    defer glib.free(dir);
    _ = glib.mkdirWithParents(dir, 0o755);
    const text = "dkde-setup has run for this user. Delete this file to let the first-login run repeat.\n";
    _ = core.fsio.tryWrite(path, text);
}

/// `--migrate-config`: old INI files become TOML, originals kept as `.migrated`.
fn migrateConfig(allocator: std.mem.Allocator) void {
    const Report = struct {
        failed: bool = false,
        found: bool = false,
        fn say(self: *@This(), name: []const u8, result: anyerror!core.migrate.Outcome) void {
            self.found = true;
            if (result) |outcome| {
                print("{s}.conf: {s}\n", .{ name, switch (outcome) {
                    .migrated => "converted to " ++ "TOML; the original is kept as .conf.migrated",
                    .toml_exists => "left alone: a .toml file exists already",
                    .absent => "none",
                } });
            } else |err| {
                self.failed = true;
                print("{s}.conf: not converted ({s}); the file is untouched\n", .{ name, @errorName(err) });
            }
        }
    };
    var report: Report = .{};
    core.migrate.migrateUser(allocator, &report, Report.say) catch |err| {
        print("cannot migrate: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (!report.found) print("No old *.conf files to convert.\n", .{});
    if (report.failed) std.process.exit(1);
}

/// `--write-config`: complete, hand-editable files in the user's config folder.
fn writeConfig(allocator: std.mem.Allocator) void {
    const names = [_][]const u8{ "dkde.toml", "panel.toml", "term.toml", "files.toml", "edit.toml", "calendar.toml" };
    for (names) |name| {
        const extra = if (std.mem.eql(u8, name, "term.toml")) core.config.term_profile_template else "";
        if (core.config.writeAllDefaults(allocator, name, extra)) |result| {
            print("{s}: {s}\n", .{ name, switch (result) {
                .created => "written with every default",
                .merged => "missing defaults added",
                .unchanged => "already complete",
            } });
        } else |err| print("{s}: {s}\n", .{ name, @errorName(err) });
    }
    print("Files are in ~/.config/dkde/. Edit them by hand; the programs pick changes up while running.\n", .{});
}

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{
        .name = "dkde-setup",
        .summary = "Check and fix the desktop setup",
        .usage = "[--check] [--yes] [--once] [--write-config] [--migrate-config]",
        .options =
        \\Check and fix (no option: report, then ask):
        \\  --check          only report; exit 1 if something needs a fix
        \\  -y, --yes        apply fixes to your own files without asking
        \\                   (commands that need root are still asked, default no)
        \\  --once           first-login run: apply the user fixes quietly, skip
        \\                   root fixes, do nothing if it ran before
        \\                   (marker: ~/.local/state/dkde/setup-done)
        \\
        \\Configuration files (~/.config/dkde):
        \\  --write-config   write dkde, panel, term, files, edit and calendar
        \\                   .toml with every default (existing keys are kept)
        \\  --migrate-config convert old *.conf to .toml; the original is kept
        \\                   as *.conf.migrated, an existing .toml is not touched
        \\
        \\Edited files get one backup: FILE.dkde-backup. Root commands are shown
        \\with the reason and run only after you answer y.
        \\
        \\Examples:
        \\  dkde-setup --check          dkde-setup --yes
        \\  dkde-setup --write-config
        \\
        \\Exit: 0 ok, 1 --check found a fix (or a migration failed), 2 bad option.
        \\Manual: man dkde-setup
        ,
        .accepted = &.{ "--check", "--yes", "-y", "--once", "--write-config", "--migrate-config" },
    });
    var debug_allocator: core.perf.Gpa = .{};
    defer debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var check_only = false;
    var yes = false;
    var once = false;
    var write_config = false;
    var migrate_config = false;
    for (init.args.vector[1..]) |arg| {
        const text = std.mem.span(arg);
        if (std.mem.eql(u8, text, "--check")) check_only = true;
        if (std.mem.eql(u8, text, "--once")) once = true;
        if (std.mem.eql(u8, text, "--write-config")) write_config = true;
        if (std.mem.eql(u8, text, "--migrate-config")) migrate_config = true;
        if (std.mem.eql(u8, text, "--yes") or std.mem.eql(u8, text, "-y")) yes = true;
        if (std.mem.eql(u8, text, "--help") or std.mem.eql(u8, text, "-h")) {
            out("usage: dkde-setup [--check] [--yes] [--once] [--write-config] [--migrate-config]\n  --migrate-config  convert old *.conf files in ~/.config/dkde to TOML; each original is kept\n                  as *.conf.migrated and no existing *.toml is overwritten\n  --write-config  write every config file with all defaults in it (missing files are\n                  created, existing ones only gain the keys they lack), for editing by hand\n  --check  only report; exit 1 if something is missing\n  --yes    apply user-level fixes without asking\n  --once   the first-login run: apply the user-level fixes quietly, and only if\n           setup has never run for this user (dkde-session does this)\n");
            return;
        }
    }

    if (write_config) return writeConfig(allocator);
    if (migrate_config) return migrateConfig(allocator);

    // The automatic run happens once. After that, setup runs only when asked
    // for by hand, so it never puts back what the user changed or removed.
    if (once and markerExists(allocator)) return;

    var setup = Setup.init(allocator);
    defer setup.deinit();
    setup.run();

    if (once) {
        // Quiet and non-interactive: user-level fixes only, nothing that needs root.
        setup.applyUserFixes();
        writeMarker(allocator);
        std.log.info("first-run setup done", .{});
        return;
    }

    out("dkde setup\n\n");
    const todo = setup.report();
    out("\n");
    if (check_only) {
        if (todo > 0) std.process.exit(1);
        return;
    }
    // A hand run counts as the setup, so the first login does not repeat it.
    defer writeMarker(allocator);
    if (todo == 0) {
        out("Everything is in place.\n");
        return;
    }

    var user_fixes: usize = 0;
    for (setup.items.items) |item| if (item.write_path != null) {
        user_fixes += 1;
    };
    if (user_fixes > 0) {
        print("{d} change(s) to your own config files (nothing outside your home directory).\n", .{user_fixes});
        if (yes or confirm("Apply them?", true)) setup.applyUserFixes() else out("Skipped.\n");
    }
    setup.offerSystemFixes();
    out("\nDone. Run `dkde-setup --check` any time to re-check.\n");
}

test {
    _ = core;
}
