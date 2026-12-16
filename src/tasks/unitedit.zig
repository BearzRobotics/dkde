// SPDX-License-Identifier: GPL-2.0-or-later
//! Editing a service from the Services page: a systemd drop-in override (what `systemctl edit` writes), reverting it,
//! and dinit's service description file. Names are validated here and reach the tools as arguments or on standard
//! input, never inside shell text.

const std = @import("std");

/// A unit name as systemd writes it: letters, digits and : _ . @ - \ , ending in a known type.
pub fn validUnit(name: []const u8) bool {
    if (name.len < 3 or name.len > 120) return false;
    const types = [_][]const u8{ ".service", ".timer", ".socket", ".target", ".path", ".mount" };
    var ok_type = false;
    for (types) |ty| if (std.mem.endsWith(u8, name, ty)) {
        ok_type = true;
    };
    if (!ok_type) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == ':' or c == '_' or c == '.' or c == '@' or c == '-' or c == '\\')) return false;
    return name[0] != '.' and name[0] != '-';
}

/// A dinit service name: its file name in the service directory.
pub fn validDinit(name: []const u8) bool {
    if (name.len == 0 or name.len > 100) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-' or c == '@')) return false;
    return name[0] != '.';
}

/// What to show when a unit has no override yet.
pub const template =
    \\[Service]
    \\# Anything written here changes the unit without touching the package's own file.
    \\# For example:
    \\#Environment=NAME=value
    \\#Restart=on-failure
    \\#ExecStart=
    \\#ExecStart=/usr/bin/program --option
    \\
;

/// Whether the text has anything but comments, blank lines and bare section headers.
pub fn hasContent(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] != '#' and line[0] != ';' and line[0] != '[') return true;
    }
    return false;
}

/// Reads the system override of unit $1: nothing when there is none, and a failure (never nothing)
/// when there is one that cannot be read.
pub const read_system_script = "f=\"/etc/systemd/system/$1.d/override.conf\"; if [ -e \"$f\" ]; then cat \"$f\"; fi";

/// What a command run as root can hand back; a longer file arrives without its beginning.
pub const read_limit = 1024 * 1024;

/// Why `body` must not be put in an editor, or null. A text box refuses what is
/// not UTF-8 and cuts at a zero byte, showing nothing or part of the file, and
/// Save would then write that over it: an empty override is even removed.
pub fn editRefusal(body: []const u8) ?[:0]const u8 {
    if (body.len >= read_limit) return "The file is too large to edit here: only its end could be read.";
    if (std.mem.indexOfScalar(u8, body, 0) != null) return "The file holds zero bytes, so it cannot be edited as text here.";
    if (!std.unicode.utf8ValidateSlice(body)) return "The file is not UTF-8 text (an older encoding, perhaps), so it cannot be edited here without damaging it.";
    return null;
}

/// Writes the new override from standard input, or removes it when it says nothing, then reloads systemd ($1 = unit).
pub const write_system_script =
    \\d="/etc/systemd/system/$1.d"; f="$d/override.conf"; c=$(cat)
    \\if [ -z "$(printf '%s' "$c" | tr -d ' \t\n\r')" ]; then rm -f "$f"; rmdir "$d" 2>/dev/null
    \\else mkdir -p "$d" && printf '%s\n' "$c" > "$f" || exit 1; fi
    \\systemctl daemon-reload
;

/// Writes dinit's service file from standard input ($1 = the file). The first original is kept under
/// /var/lib/dkde, not beside it, where it would be read as a service of its own; without a copy nothing
/// is changed.
/// Where an edited dinit service file is saved: the administrator's folder
/// (or your own), which dinit reads first, so a packaged file stays as it is.
pub fn dinitSavePath(buf: []u8, name: []const u8, user: bool, config_dir: []const u8) ?[]const u8 {
    if (!user) return std.fmt.bufPrint(buf, "/etc/dinit.d/{s}", .{name}) catch null;
    return std.fmt.bufPrint(buf, "{s}/dinit.d/{s}", .{ config_dir, name }) catch null;
}

test "an edited dinit service is saved where dinit reads it first" {
    var b: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/etc/dinit.d/sshd", dinitSavePath(&b, "sshd", false, "/home/a/.config").?);
    try std.testing.expectEqualStrings("/home/a/.config/dinit.d/pipewire", dinitSavePath(&b, "pipewire", true, "/home/a/.config").?);
}

pub const write_dinit_script =
    \\f="$1"; keep=/var/lib/dkde/backups/dinit; name=$(basename "$f")
    \\mkdir -p "$(dirname "$f")" || exit 1
    \\if [ -f "$f" ]; then
    \\    mkdir -p "$keep" && chmod 700 "$keep" || exit 1
    \\    if [ -f "$f.dkde-backup" ]; then mv "$f.dkde-backup" "$keep/$name" || exit 1; fi
    \\    [ -f "$keep/$name" ] || cp -p "$f" "$keep/$name" || { echo "Nothing was changed: the old file could not be kept." >&2; exit 1; }
    \\fi
    \\tmp="$f.dkde-new"
    \\cat > "$tmp" || { rm -f "$tmp"; exit 1; }
    \\chmod 644 "$tmp" || { rm -f "$tmp"; exit 1; }
    \\mv -f "$tmp" "$f" || { rm -f "$tmp"; exit 1; }
;

test "unit and service names are checked" {
    try std.testing.expect(validUnit("cups.service") and validUnit("getty@tty1.service") and validUnit("apt-daily.timer") and validUnit("dbus.socket"));
    try std.testing.expect(!validUnit("cups") and !validUnit("a b.service") and !validUnit("x;y.service") and !validUnit("$(id).service") and !validUnit(".service") and !validUnit("../a.service"));
    try std.testing.expect(validDinit("sshd") and validDinit("agetty-tty1") and !validDinit("a/b") and !validDinit("") and !validDinit(".hidden") and !validDinit("a b"));
}

test "an override with only comments says nothing" {
    try std.testing.expect(!hasContent(template));
    try std.testing.expect(hasContent("[Service]\nRestart=always\n"));
    try std.testing.expect(!hasContent("  \n# x\n"));
}

test "what a text box would damage is not offered for editing" {
    try std.testing.expect(editRefusal("type = process\ncommand = /bin/x # café\n") == null);
    try std.testing.expect(editRefusal("") == null);
    try std.testing.expect(editRefusal("# caf\xe9\n") != null);
    try std.testing.expect(editRefusal("a\x00b") != null);
    const long = try std.testing.allocator.alloc(u8, read_limit);
    defer std.testing.allocator.free(long);
    @memset(long, 'a');
    try std.testing.expect(editRefusal(long) != null);
}

test "a service file is replaced whole, and a failure leaves no half-written file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const file = try std.fmt.allocPrint(std.testing.allocator, "{s}/svc", .{dir});
    defer std.testing.allocator.free(file);
    // The body arrives on stdin, as the elevation dialog passes it.
    const outer = "printf 'type = process\\ncommand = /bin/true\\n' | sh -c \"$1\" sh \"$2\"";
    const ran = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "sh", "-c", outer, "sh", write_dinit_script, file } });
    defer std.testing.allocator.free(ran.stdout);
    defer std.testing.allocator.free(ran.stderr);
    var buf: [128]u8 = undefined;
    const got = try tmp.dir.readFile(std.testing.io, "svc", &buf);
    try std.testing.expectEqualStrings("type = process\ncommand = /bin/true\n", got);
    // The temporary name is gone.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "svc.dkde-new", .{}));
}
