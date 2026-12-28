// SPDX-License-Identifier: GPL-2.0-or-later
//! Pure helpers for the file manager: no GTK, so they are unit tested.

const std = @import("std");

/// "1.5 MB" style size using powers of 1000, like Nautilus. The unit is chosen after rounding, so
/// 999 999 bytes is "1.0 MB", not "1000.0 kB".
pub fn formatSize(buf: []u8, bytes: u64) []const u8 {
    const units = [_][]const u8{ "bytes", "kB", "MB", "GB", "TB", "PB" };
    if (bytes < 1000) return std.fmt.bufPrint(buf, "{d} {s}", .{ bytes, if (bytes == 1) "byte" else "bytes" }) catch "?";
    var unit: usize = 1;
    var divisor: u128 = 1000;
    // In tenths of the unit, rounded to the nearest.
    var tenths: u128 = (@as(u128, bytes) * 10 + divisor / 2) / divisor;
    while (tenths >= 10000 and unit + 1 < units.len) {
        unit += 1;
        divisor *= 1000;
        tenths = (@as(u128, bytes) * 10 + divisor / 2) / divisor;
    }
    return std.fmt.bufPrint(buf, "{d}.{d} {s}", .{ tenths / 10, tenths % 10, units[unit] }) catch "?";
}

/// What a counted folder holds: "1.5 MB, 120 files, 14 folders", with a note when part could not be
/// read or the count was stopped. Always fits in 160 bytes.
pub fn formatContents(buf: []u8, bytes: u64, files: u64, folders: u64, unreadable: u64, stopped: bool) []const u8 {
    var size_buf: [32]u8 = undefined;
    const size = formatSize(&size_buf, bytes);
    var out: std.Io.Writer = .fixed(buf);
    out.print("{s}, {d} {s}, {d} {s}", .{ size, files, if (files == 1) "file" else "files", folders, if (folders == 1) "folder" else "folders" }) catch return "?";
    if (unreadable > 0) out.print(", {d} could not be read", .{unreadable}) catch {};
    if (stopped) out.writeAll(" (stopped)") catch {};
    return buf[0..out.end];
}

test "formatContents" {
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("1.5 kB, 3 files, 1 folder", formatContents(&buf, 1500, 3, 1, 0, false));
    try std.testing.expectEqualStrings("0 bytes, 0 files, 0 folders, 2 could not be read (stopped)", formatContents(&buf, 0, 0, 0, 2, true));
}

fn fuzzSizes(_: void, smith: *std.testing.Smith) anyerror!void {
    var raw: [32]u8 = undefined;
    const len = smith.slice(&raw);
    // Four numbers from the bytes, as wide as they come.
    var nums: [4]u64 = .{ 0, 0, 0, 0 };
    for (raw[0..len], 0..) |b, i| nums[i % 4] = (nums[i % 4] << 8) | b;
    var buf: [160]u8 = undefined;
    const text = formatContents(&buf, nums[0], nums[1], nums[2], nums[3], len % 2 == 0);
    try std.testing.expect(text.len > 0 and text.len <= buf.len);
    var small: [32]u8 = undefined;
    const size = formatSize(&small, nums[0]);
    try std.testing.expect(size.len > 0 and size.len <= small.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
}

test "fuzz: sizes and counts of any size" {
    try std.testing.fuzz({}, fuzzSizes, .{ .corpus = &.{ "", "\xff\xff\xff\xff\xff\xff\xff\xff", "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09" } });
}

/// "40 seconds left", "3 minutes left", "2 hours left": rounded up, so the
/// estimate does not reach zero before the work does.
pub fn formatTimeLeft(buf: []u8, seconds: u64) []const u8 {
    if (seconds < 60) {
        const n = @max(seconds, 1);
        return std.fmt.bufPrint(buf, "{d} {s} left", .{ n, if (n == 1) "second" else "seconds" }) catch "";
    }
    // Rounded up first: 3599 seconds is 60 minutes, which is an hour.
    if ((seconds + 59) / 60 < 60) {
        const n = (seconds + 59) / 60;
        return std.fmt.bufPrint(buf, "{d} {s} left", .{ n, if (n == 1) "minute" else "minutes" }) catch "";
    }
    const n = (seconds + 3599) / 3600;
    return std.fmt.bufPrint(buf, "{d} {s} left", .{ n, if (n == 1) "hour" else "hours" }) catch "";
}

test "formatTimeLeft" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1 second left", formatTimeLeft(&buf, 0));
    try std.testing.expectEqualStrings("40 seconds left", formatTimeLeft(&buf, 40));
    try std.testing.expectEqualStrings("1 minute left", formatTimeLeft(&buf, 60));
    try std.testing.expectEqualStrings("3 minutes left", formatTimeLeft(&buf, 121));
    try std.testing.expectEqualStrings("2 hours left", formatTimeLeft(&buf, 3601));
    try std.testing.expectEqualStrings("59 minutes left", formatTimeLeft(&buf, 3540));
    try std.testing.expectEqualStrings("1 hour left", formatTimeLeft(&buf, 3599));
    try std.testing.expectEqualStrings("1 hour left", formatTimeLeft(&buf, 3600));
    try std.testing.expect(formatTimeLeft(&buf, std.math.maxInt(u64) / 2).len > 0);
}

pub const Crumb = struct {
    /// Text shown on the button.
    label: []const u8,
    /// Absolute path the button navigates to (a prefix of the input).
    path: []const u8,
    /// The home folder, shown as "Home" with an icon.
    home: bool = false,
};

/// Like `breadcrumbs`, but a path inside `home` starts at a Home crumb, so
/// "/home/me/Documents" reads "Home / Documents", as in Nautilus.
pub fn breadcrumbsHome(allocator: std.mem.Allocator, path: []const u8, home: []const u8) ![]Crumb {
    const home_trimmed = std.mem.trimEnd(u8, home, "/");
    const inside = home_trimmed.len > 0 and std.mem.startsWith(u8, path, home_trimmed) and
        (path.len == home_trimmed.len or path[home_trimmed.len] == '/');
    if (!inside) return breadcrumbs(allocator, path);

    var out: std.ArrayList(Crumb) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, .{ .label = "Home", .path = path[0..home_trimmed.len], .home = true });
    var end = home_trimmed.len;
    while (end < path.len) {
        while (end < path.len and path[end] == '/') end += 1;
        if (end >= path.len) break;
        const start = end;
        while (end < path.len and path[end] != '/') end += 1;
        try out.append(allocator, .{ .label = path[start..end], .path = path[0..end] });
    }
    return out.toOwnedSlice(allocator);
}

test "breadcrumbsHome starts inside the home folder at Home" {
    const a = std.testing.allocator;
    const inside = try breadcrumbsHome(a, "/home/me/Documents/tax", "/home/me");
    defer a.free(inside);
    try std.testing.expectEqual(@as(usize, 3), inside.len);
    try std.testing.expect(inside[0].home);
    try std.testing.expectEqualStrings("/home/me", inside[0].path);
    try std.testing.expectEqualStrings("tax", inside[2].label);
    try std.testing.expectEqualStrings("/home/me/Documents/tax", inside[2].path);

    const at_home = try breadcrumbsHome(a, "/home/me", "/home/me/");
    defer a.free(at_home);
    try std.testing.expectEqual(@as(usize, 1), at_home.len);

    // A sibling whose name starts like home is not inside it.
    const other = try breadcrumbsHome(a, "/home/meg/x", "/home/me");
    defer a.free(other);
    try std.testing.expectEqualStrings("/", other[0].label);
    try std.testing.expect(!other[0].home);
}

/// Splits an absolute `path` into breadcrumb buttons: "/" then each
/// component. Slices point into `path`.
pub fn breadcrumbs(allocator: std.mem.Allocator, path: []const u8) ![]Crumb {
    var out: std.ArrayList(Crumb) = .empty;
    errdefer out.deinit(allocator);
    // A relative path has no root to start from.
    if (path.len > 0 and path[0] == '/') try out.append(allocator, .{ .label = "/", .path = path[0..1] }) else if (path.len == 0) try out.append(allocator, .{ .label = "/", .path = path[0..0] });

    var end: usize = 0;
    while (end < path.len) {
        while (end < path.len and path[end] == '/') end += 1;
        if (end >= path.len) break;
        const start = end;
        while (end < path.len and path[end] != '/') end += 1;
        try out.append(allocator, .{ .label = path[start..end], .path = path[0..end] });
    }
    return out.toOwnedSlice(allocator);
}

/// The options of a mount made with administrator rights. A removable drive's contents are someone
/// else's: no program on it may run as another user, and no device node on it counts. FAT, exFAT and
/// NTFS have no owners, so their files are given to the person.
pub fn mountOptions(buf: []u8, fstype: []const u8, uid: u32, gid: u32) ![]const u8 {
    const ownerless = std.mem.eql(u8, fstype, "vfat") or std.mem.eql(u8, fstype, "exfat") or std.mem.startsWith(u8, fstype, "ntfs");
    if (ownerless) return std.fmt.bufPrint(buf, "nosuid,nodev,uid={d},gid={d},umask=022", .{ uid, gid });
    return std.fmt.bufPrint(buf, "nosuid,nodev", .{});
}

/// Whether an unmounted filesystem gets a row in the sidebar. A removable drive shows all but what
/// cannot be mounted as files. An internal disk (a Windows or second Linux partition) shows only
/// ordinary data filesystems, and not the partitions that belong to the firmware or a system's
/// recovery unless the person asked for those (`system_too`). `part_type` is lsblk's PARTTYPE: a GPT type GUID, an MBR number ("0x27"), or "".
pub fn listsVolume(fstype: []const u8, part_type: []const u8, removable: bool, system_too: bool) bool {
    if (fstype.len == 0) return false;
    if (removable) {
        const never = [_][]const u8{ "swap", "crypto_LUKS", "LVM2_member", "iso9660", "linux_raid_member" };
        for (never) |n| if (std.mem.eql(u8, n, fstype)) return false;
        return true;
    }
    const firmware = [_][]const u8{
        "c12a7328-f81f-11d2-ba4b-00a0c93ec93b", // EFI system
        "de94bba4-06d1-4d40-a16a-bfd50179d6ac", // Windows recovery
        "e3c9e316-0b5c-4db8-817d-f92df00215ae", // Microsoft reserved
        "bc13c2ff-59e6-4262-a352-b275fd6f7172", // Linux extended boot
        "21686148-6449-6e6f-744e-656564454649", // BIOS boot
        "0x12", "0x17", "0x27", "0xef", // MBR: vendor and hidden recovery, EFI
    };
    if (!system_too) for (firmware) |t| if (std.ascii.eqlIgnoreCase(t, part_type)) return false;
    const data = [_][]const u8{ "ntfs", "vfat", "exfat", "ext2", "ext3", "ext4", "btrfs", "xfs", "f2fs", "jfs", "reiserfs", "hfsplus", "udf" };
    for (data) |d| if (std.mem.eql(u8, d, fstype)) return true;
    return false;
}

test "internal data partitions are listed, system ones are not" {
    const basic = "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7";
    try std.testing.expect(listsVolume("ntfs", basic, false, false));
    try std.testing.expect(listsVolume("ntfs", "0x7", false, false));
    try std.testing.expect(listsVolume("ext4", "", false, false));
    try std.testing.expect(!listsVolume("ntfs", "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC", false, false));
    try std.testing.expect(!listsVolume("ntfs", "0x27", false, false));
    try std.testing.expect(!listsVolume("vfat", "c12a7328-f81f-11d2-ba4b-00a0c93ec93b", false, false));
    for ([_][]const u8{ "", "swap", "crypto_LUKS", "BitLocker", "zfs_member", "squashfs" }) |fs| try std.testing.expect(!listsVolume(fs, basic, false, false));
    // Asked for, the firmware's and recovery partitions are listed; what cannot be mounted still is not.
    try std.testing.expect(listsVolume("vfat", "c12a7328-f81f-11d2-ba4b-00a0c93ec93b", false, true));
    try std.testing.expect(listsVolume("ntfs", "0x27", false, true));
    try std.testing.expect(!listsVolume("swap", "0x27", false, true));
    // A stick's own EFI partition is the person's to look into.
    try std.testing.expect(listsVolume("vfat", "0xef", true, false));
    try std.testing.expect(!listsVolume("swap", "", true, false));
}

/// The folder name for a drive: its label made into one plain path part, else the device's name. A label
/// is whatever the drive says: ".." would mount over the folder above.
pub fn mountFolderName(buf: []u8, label: []const u8, device_name: []const u8) []const u8 {
    var n: usize = 0;
    for (label) |c| {
        if (n >= buf.len) break;
        buf[n] = if (c == '/' or c < 0x20 or c == 0x7f) '_' else c;
        n += 1;
    }
    // Not cut inside a character.
    while (n > 0 and !std.unicode.utf8ValidateSlice(buf[0..n])) n -= 1;
    const name = std.mem.trim(u8, buf[0..n], " ");
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return device_name;
    return name;
}

/// What is mounted at `mount_point` according to mountinfo (the last mount there is the one in view).
/// The caller frees it.
pub fn mountSource(allocator: std.mem.Allocator, content: []const u8, mount_point: []const u8) !?[]u8 {
    var found: ?[]u8 = null;
    errdefer if (found) |f| allocator.free(f);
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const dash = std.mem.indexOf(u8, line, " - ") orelse continue;
        var pre = std.mem.tokenizeScalar(u8, line[0..dash], ' ');
        var skipped: usize = 0;
        while (skipped < 4) : (skipped += 1) _ = pre.next() orelse break;
        const raw_point = pre.next() orelse continue;
        const point = try unescape(allocator, raw_point);
        defer allocator.free(point);
        if (!std.mem.eql(u8, point, mount_point)) continue;
        var post = std.mem.tokenizeScalar(u8, line[dash + 3 ..], ' ');
        _ = post.next() orelse continue; // filesystem type
        const source = try unescape(allocator, post.next() orelse continue);
        if (found) |old| allocator.free(old);
        found = source;
    }
    return found;
}

/// Filesystems that keep an owner for each file.
fn keepsOwners(fs_type: []const u8) bool {
    for ([_][]const u8{ "ext2", "ext3", "ext4", "btrfs", "xfs", "f2fs", "jfs", "reiserfs", "nilfs2" }) |name| {
        if (std.mem.eql(u8, name, fs_type)) return true;
    }
    return false;
}

/// Where drives that are not part of the system are mounted.
fn isDriveFolder(path: []const u8) bool {
    for ([_][]const u8{ "/media/", "/run/media/", "/mnt/" }) |prefix| {
        if (path.len > prefix.len and std.mem.startsWith(u8, path, prefix)) return true;
    }
    return false;
}

fn hasOption(options: []const u8, want: []const u8) bool {
    var it = std.mem.splitScalar(u8, options, ',');
    while (it.next()) |option| if (std.mem.eql(u8, option, want)) return true;
    return false;
}

const MountLine = struct { device: []const u8, root: []const u8, point: []const u8, options: []const u8, fs_type: []const u8, source: []const u8, super: []const u8 };

/// One line of mountinfo, its paths still escaped.
fn mountLine(line: []const u8) ?MountLine {
    const dash = std.mem.indexOf(u8, line, " - ") orelse return null;
    var pre = std.mem.tokenizeScalar(u8, line[0..dash], ' ');
    _ = pre.next() orelse return null;
    _ = pre.next() orelse return null;
    const device = pre.next() orelse return null;
    const root = pre.next() orelse return null;
    const point = pre.next() orelse return null;
    const options = pre.next() orelse return null;
    var post = std.mem.tokenizeScalar(u8, line[dash + 3 ..], ' ');
    const fs_type = post.next() orelse return null;
    const source = post.next() orelse return null;
    return .{ .device = device, .root = root, .point = point, .options = options, .fs_type = fs_type, .source = source, .super = post.next() orelse "" };
}

/// The device of the drive whose top folder `folder` is, when it is one whose
/// ownership may be offered; owned by the caller. Never a part of the system:
/// the filesystem must be mounted under a folder for drives and nowhere else,
/// so one that is also `/` or `/home` is left alone wherever else it shows.
pub fn ownableDrive(allocator: std.mem.Allocator, content: []const u8, folder: []const u8) !?[]u8 {
    if (!isDriveFolder(folder)) return null;
    // The last mount there is the one in view.
    var top: ?MountLine = null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = mountLine(raw) orelse continue;
        const point = try unescape(allocator, line.point);
        defer allocator.free(point);
        if (std.mem.eql(u8, point, folder)) top = line;
    }
    const drive = top orelse return null;
    if (!std.mem.eql(u8, drive.root, "/") or !keepsOwners(drive.fs_type)) return null;
    if (!std.mem.startsWith(u8, drive.source, "/dev/")) return null;
    // chown would fail, and could not be what was wanted.
    if (hasOption(drive.options, "ro") or hasOption(drive.super, "ro")) return null;
    lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = mountLine(raw) orelse continue;
        if (!std.mem.eql(u8, line.device, drive.device) and !std.mem.eql(u8, line.source, drive.source)) continue;
        const point = try unescape(allocator, line.point);
        defer allocator.free(point);
        if (!isDriveFolder(point)) return null;
    }
    return try unescape(allocator, drive.source);
}

test "ownership is offered for a drive's top folder only, never for part of the system" {
    const a = std.testing.allocator;
    const mounts =
        \\22 1 8:2 / / rw,relatime - ext4 /dev/sda2 rw
        \\40 22 8:17 / /media/me/My\040Stick rw,nosuid - ext4 /dev/sdb1 rw
        \\41 22 8:33 / /run/media/me/data rw - btrfs /dev/sdc1 rw,subvolid=5
        \\42 22 8:49 / /mnt/cd ro,relatime - ext4 /dev/sdd1 rw
        \\43 22 8:65 / /mnt/failed rw - ext4 /dev/sde1 ro,errors=remount-ro
        \\44 22 8:81 / /mnt/fat rw - vfat /dev/sdf1 rw
        \\45 22 0:50 / /mnt/share rw - nfs4 host:/x rw
        \\46 22 8:2 / /mnt/again rw - ext4 /dev/sda2 rw
        \\47 22 8:2 / /mnt/rootalias rw - ext4 /dev/root rw
        \\48 22 8:97 /photos /mnt/bound rw - ext4 /dev/sdg1 rw
        \\49 22 8:113 / /data rw - ext4 /dev/sdh1 rw
        \\50 22 0:60 /@home /home rw - btrfs /dev/nvme0n1p3 rw
        \\51 22 0:60 / /mnt/pool rw - btrfs /dev/nvme0n1p3 rw
        \\
    ;
    const offered = [_]struct { folder: []const u8, device: []const u8 }{
        .{ .folder = "/media/me/My Stick", .device = "/dev/sdb1" },
        .{ .folder = "/run/media/me/data", .device = "/dev/sdc1" },
    };
    for (offered) |want| {
        const device = (try ownableDrive(a, mounts, want.folder)).?;
        defer a.free(device);
        try std.testing.expectEqualStrings(want.device, device);
    }
    const never = [_][]const u8{
        "/",         "/home",       "/data",    "/mnt",       "/mnt/",      "/media/me",      "/media/me/My Stick/folder",
        "/mnt/cd",   "/mnt/failed", "/mnt/fat", "/mnt/share", "/mnt/again", "/mnt/rootalias", "/mnt/bound",
        "/mnt/pool",
    };
    for (never) |folder| {
        if (try ownableDrive(a, mounts, folder)) |device| {
            a.free(device);
            std.debug.print("offered for {s}\n", .{folder});
            return error.TestUnexpectedResult;
        }
    }
}

test "administrator mounts never honour setuid programs or device nodes" {
    var b: [96]u8 = undefined;
    for ([_][]const u8{ "ext4", "btrfs", "xfs", "", "udf" }) |fs| try std.testing.expectEqualStrings("nosuid,nodev", try mountOptions(&b, fs, 1000, 100));
    for ([_][]const u8{ "vfat", "exfat", "ntfs", "ntfs3" }) |fs| try std.testing.expectEqualStrings("nosuid,nodev,uid=1000,gid=100,umask=022", try mountOptions(&b, fs, 1000, 100));
}

test "a drive's label never names anything but a folder of its own" {
    var b: [32]u8 = undefined;
    for ([_][]const u8{ "..", ".", "", "   ", " .. " }) |label| try std.testing.expectEqualStrings("sdb1", mountFolderName(&b, label, "sdb1"));
    try std.testing.expectEqualStrings("a_.._b", mountFolderName(&b, "a/../b", "sdb1"));
    try std.testing.expectEqualStrings("_.._", mountFolderName(&b, "/../", "sdb1"));
    try std.testing.expectEqualStrings("My Stick", mountFolderName(&b, "My Stick", "sdb1"));
    try std.testing.expectEqualStrings("two_lines", mountFolderName(&b, "two\nlines", "sdb1"));
    var tiny: [5]u8 = undefined;
    try std.testing.expectEqualStrings("abc\u{e9}", mountFolderName(&tiny, "abc\u{e9}\u{e9}", "sdb1"));
}

test "the device mounted at a folder" {
    const a = std.testing.allocator;
    const info =
        "36 1 8:2 / / rw - ext4 /dev/sda2 rw\n" ++
        "99 36 8:17 / /run/media/u/My\\040Stick rw,nosuid shared:1 - vfat /dev/sdb1 rw\n" ++
        "100 36 8:33 / /mnt/x rw - ext4 /dev/sdc1 rw\n" ++
        "101 100 8:49 / /mnt/x rw - ext4 /dev/sdd1 rw\n";
    const one = (try mountSource(a, info, "/run/media/u/My Stick")).?;
    defer a.free(one);
    try std.testing.expectEqualStrings("/dev/sdb1", one);
    const over = (try mountSource(a, info, "/mnt/x")).?;
    defer a.free(over);
    try std.testing.expectEqualStrings("/dev/sdd1", over);
    try std.testing.expect(try mountSource(a, info, "/nowhere") == null);
}

/// Run as `sh -c SCRIPT sh CACHE`: removes the unpacked copies of archives that are more than three days
/// old. One in which anything was added or changed since it was opened is kept: it may be the only copy
/// of someone's work. `opened` is written when the unpacking ends (`source`, before it began, serves for
/// copies made by earlier versions).
pub const prune_archive_cache =
    \\for d in "$1"/*; do
    \\    [ -d "$d" ] && [ ! -L "$d" ] || continue
    \\    [ -n "$(find "$d" -maxdepth 0 -mtime +3)" ] || continue
    \\    stamp="$d/opened"
    \\    [ -f "$stamp" ] || stamp="$d/source"
    \\    if [ -f "$stamp" ] && [ -d "$d/contents" ] && [ -n "$(find "$d/contents" -newer "$stamp" -print)" ]; then continue; fi
    \\    rm -rf -- "$d"
    \\done
;

extern fn system(command: [*:0]const u8) c_int;

test "pruning keeps recent copies and any that were changed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const cache = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer a.free(cache);
    // old: untouched and old. recent: young. edited, added: old, with a change after opening.
    // other: a link to a folder outside, which must be left alone along with what it leads to.
    const setup = try std.fmt.allocPrintSentinel(a,
        \\cd '{s}' && mkdir -p cache keep && echo precious > keep/file &&
        \\for n in old recent edited added; do mkdir -p cache/$n/contents/sub && echo x > cache/$n/contents/sub/file && : > cache/$n/source && : > cache/$n/opened; done &&
        \\find cache -exec touch -d '10 days ago' {{}} + &&
        \\touch cache/recent &&
        \\echo changed > cache/edited/contents/sub/file &&
        \\touch -d '10 days ago' cache/edited &&
        \\: > cache/added/contents/sub/mine && touch -d '10 days ago' cache/added/contents/sub/mine cache/added &&
        \\ln -s ../keep cache/other && touch -h -d '10 days ago' cache/other keep
    , .{cache}, 0);
    defer a.free(setup);
    try std.testing.expectEqual(@as(c_int, 0), system(setup));
    const run = try std.fmt.allocPrintSentinel(a, "sh -c '{s}' sh '{s}/cache' && cd '{s}' && [ ! -e cache/old ] && [ -d cache/recent ] && [ -d cache/edited ] && [ -f cache/added/contents/sub/mine ] && [ -f keep/file ] && [ -L cache/other ]", .{ prune_archive_cache, cache, cache }, 0);
    defer a.free(run);
    try std.testing.expectEqual(@as(c_int, 0), system(run));
}

pub const Mount = struct {
    mount_point: []u8,
    fs_type: []const u8,
};

/// Filesystems worth listing in the sidebar.
fn isRealFs(fs_type: []const u8) bool {
    const real = [_][]const u8{
        "ext2",    "ext3", "ext4",    "btrfs", "xfs", "f2fs", "vfat",     "exfat",   "ntfs", "ntfs3",
        "fuseblk", "9p",   "iso9660", "udf",   "zfs", "jfs",  "reiserfs", "hfsplus", "apfs",
    };
    for (real) |r| if (std.mem.eql(u8, r, fs_type)) return true;
    return false;
}

/// Every character is a digit of `base` (no sign, which `parseInt` would take).
fn isDigits(s: []const u8, base: u8) bool {
    for (s) |ch| if (std.fmt.charToDigit(ch, base) catch null == null) return false;
    return true;
}

/// Decodes the octal escapes (`\040` for space) used in mountinfo paths.
fn unescape(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 4 <= s.len) {
            if (isDigits(s[i + 1 .. i + 4], 8) and (std.fmt.parseInt(u8, s[i + 1 .. i + 4], 8) catch null) != null) {
                const byte = try std.fmt.parseInt(u8, s[i + 1 .. i + 4], 8);
                try out.append(allocator, byte);
                i += 3;
                continue;
            }
        }
        try out.append(allocator, s[i]);
    }
    return out.toOwnedSlice(allocator);
}

/// Filesystems that never hold a person's trash, and network ones, where only
/// looking could stall the window.
fn mayHoldTrash(fs_type: []const u8) bool {
    const never = [_][]const u8{ "proc", "sysfs", "devtmpfs", "devpts", "cgroup", "cgroup2", "securityfs", "debugfs", "tracefs", "bpf", "pstore", "configfs", "fusectl", "mqueue", "hugetlbfs", "autofs", "binfmt_misc", "efivarfs", "nsfs", "squashfs", "ramfs", "rpc_pipefs", "nfs", "nfs4", "cifs", "smb3", "ceph", "afs", "9p" };
    for (never) |n| if (std.mem.eql(u8, n, fs_type)) return false;
    // FUSE is a disk (ntfs-3g shows as fuseblk) or something remote or virtual.
    return !std.mem.startsWith(u8, fs_type, "fuse.");
}

/// The mount points of `/proc/self/mountinfo` that may have a trash of their
/// own; free each and the slice.
pub fn trashTops(allocator: std.mem.Allocator, content: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    var lines = std.mem.splitScalar(u8, content, '\n');
    next: while (lines.next()) |line| {
        const dash = std.mem.indexOf(u8, line, " - ") orelse continue;
        var pre = std.mem.tokenizeScalar(u8, line[0..dash], ' ');
        for (0..4) |_| _ = pre.next() orelse continue :next;
        const raw_point = pre.next() orelse continue;
        var post = std.mem.tokenizeScalar(u8, line[dash + 3 ..], ' ');
        if (!mayHoldTrash(post.next() orelse continue)) continue;
        const point = try unescape(allocator, raw_point);
        errdefer allocator.free(point);
        const seen = for (out.items) |p| {
            if (std.mem.eql(u8, p, point)) break true;
        } else false;
        if (seen) allocator.free(point) else try out.append(allocator, point);
    }
    return out.toOwnedSlice(allocator);
}

/// The mount points of `/proc/self/mountinfo` whose contents are on another computer or made up by a
/// program (network file systems, FUSE ones such as sshfs and the gvfs folder): walking them can take
/// forever. A FUSE disk driver (ntfs-3g, "fuseblk") is a disk and is not among them. Free each and the slice.
pub fn remoteMounts(allocator: std.mem.Allocator, content: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    const network = [_][]const u8{ "nfs", "nfs4", "cifs", "smb3", "smbfs", "ceph", "afs", "9p", "davfs", "sshfs", "glusterfs", "lustre" };
    var lines = std.mem.splitScalar(u8, content, '\n');
    next: while (lines.next()) |line| {
        const dash = std.mem.indexOf(u8, line, " - ") orelse continue;
        var pre = std.mem.tokenizeScalar(u8, line[0..dash], ' ');
        for (0..4) |_| _ = pre.next() orelse continue :next;
        const raw_point = pre.next() orelse continue;
        var post = std.mem.tokenizeScalar(u8, line[dash + 3 ..], ' ');
        const fs_type = post.next() orelse continue;
        var remote = std.mem.startsWith(u8, fs_type, "fuse.");
        for (network) |n| if (std.mem.eql(u8, fs_type, n)) {
            remote = true;
        };
        if (!remote) continue;
        try out.append(allocator, try unescape(allocator, raw_point));
    }
    return out.toOwnedSlice(allocator);
}

test "remote mounts are the network and FUSE ones, not disks" {
    const a = std.testing.allocator;
    const mounts = try remoteMounts(a,
        \\22 1 8:1 / / rw - ext4 /dev/sda1 rw
        \\41 22 0:50 / /mnt/share rw - nfs4 host:/x rw
        \\42 22 0:51 / /home/me/my\040remote rw - fuse.sshfs me@host: rw
        \\43 22 8:33 / /mnt/win rw - fuseblk /dev/sdc1 rw
        \\44 22 0:52 / /run/user/1000/gvfs rw - fuse.gvfsd-fuse gvfsd-fuse rw
        \\45 22 0:53 / /proc rw - proc proc rw
    );
    defer {
        for (mounts) |m| a.free(m);
        a.free(mounts);
    }
    try std.testing.expectEqual(@as(usize, 3), mounts.len);
    try std.testing.expectEqualStrings("/mnt/share", mounts[0]);
    try std.testing.expectEqualStrings("/home/me/my remote", mounts[1]);
    try std.testing.expectEqualStrings("/run/user/1000/gvfs", mounts[2]);
}

test "which mounts may have a trash" {
    const a = std.testing.allocator;
    const tops = try trashTops(a,
        \\22 1 8:2 / / rw - ext4 /dev/sda2 rw
        \\23 22 0:5 / /proc rw - proc proc rw
        \\40 22 8:17 / /media/me/My\040Stick rw - vfat /dev/sdb1 rw
        \\41 22 0:50 / /mnt/share rw - nfs4 host:/x rw
        \\42 22 0:51 / /home/me/remote rw - fuse.sshfs me@host: rw
        \\43 22 8:33 / /mnt/win rw - fuseblk /dev/sdc1 rw
        \\
    );
    defer {
        for (tops) |p| a.free(p);
        a.free(tops);
    }
    try std.testing.expectEqual(@as(usize, 3), tops.len);
    try std.testing.expectEqualStrings("/media/me/My Stick", tops[1]);
    try std.testing.expectEqualStrings("/mnt/win", tops[2]);
}

/// Parses `/proc/self/mountinfo` content into the mounts to show. The
/// filesystem type strings point into `content`; free mount points with
/// `freeMounts`.
pub fn parseMountinfo(allocator: std.mem.Allocator, content: []const u8) ![]Mount {
    var out: std.ArrayList(Mount) = .empty;
    errdefer freeMounts(allocator, out.items);

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        // "id parent maj:min root mountpoint opts [optional...] - fstype source superopts"
        const dash = std.mem.indexOf(u8, line, " - ") orelse continue;
        var pre = std.mem.tokenizeScalar(u8, line[0..dash], ' ');
        var skipped: usize = 0;
        while (skipped < 4) : (skipped += 1) _ = pre.next() orelse break;
        if (skipped < 4) continue;
        const raw_point = pre.next() orelse continue;

        var post = std.mem.tokenizeScalar(u8, line[dash + 3 ..], ' ');
        const fs_type = post.next() orelse continue;
        if (!isRealFs(fs_type)) continue;

        const point = try unescape(allocator, raw_point);
        errdefer allocator.free(point);
        // Skip /boot-style system mounts; keep root and user-facing places.
        if (!(std.mem.eql(u8, point, "/") or std.mem.startsWith(u8, point, "/media/") or
            std.mem.startsWith(u8, point, "/mnt/") or std.mem.startsWith(u8, point, "/run/media/")))
        {
            allocator.free(point);
            continue;
        }
        try out.append(allocator, .{ .mount_point = point, .fs_type = fs_type });
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeMounts(allocator: std.mem.Allocator, mounts: []Mount) void {
    for (mounts) |m| allocator.free(m.mount_point);
    allocator.free(mounts);
}

/// The `Path=` value of a `.trashinfo` file, percent-decoded into a new
/// string, or null.
pub fn trashOriginalPath(allocator: std.mem.Allocator, content: []const u8) !?[]u8 {
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const prefix = "Path=";
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const encoded = std.mem.trim(u8, line[prefix.len..], " \r");
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < encoded.len) : (i += 1) {
            if (encoded[i] == '%' and i + 3 <= encoded.len) {
                // Two hex digits, and not a NUL, which would cut the path short wherever it is used.
                if (isDigits(encoded[i + 1 .. i + 3], 16)) {
                    const byte = try std.fmt.parseInt(u8, encoded[i + 1 .. i + 3], 16);
                    if (byte != 0) {
                        try out.append(allocator, byte);
                        i += 2;
                        continue;
                    }
                }
            }
            try out.append(allocator, encoded[i]);
        }
        return try out.toOwnedSlice(allocator);
    }
    return null;
}

/// The longest file name the file systems take, in bytes.
const name_max = 255;

/// `text` cut to at most `max` bytes, never inside a character: a name too long for a fixed buffer is
/// shortened instead of leaving its row out.
pub fn cutName(text: []const u8, max: usize) []const u8 {
    var n = @min(text.len, max);
    while (n > 0 and n < text.len and (text[n] & 0xC0) == 0x80) n -= 1;
    return text[0..n];
}

test "cutName shortens on a character boundary" {
    try std.testing.expectEqualStrings("abc", cutName("abc", 10));
    try std.testing.expectEqualStrings("ab", cutName("abcd", 2));
    // "é" is two bytes: a cut between them goes back before it.
    try std.testing.expectEqualStrings("a", cutName("a\u{e9}b", 2));
    try std.testing.expectEqualStrings("a\u{e9}", cutName("a\u{e9}b", 3));
    try std.testing.expectEqualStrings("", cutName("\u{e9}", 1));
    try std.testing.expectEqualStrings("", cutName("abc", 0));
}

/// How much of a name a rename selects, in characters (what GTK counts, not bytes): the name without its
/// extension, or -1 (all of it) for a name with no extension or only one (".bashrc").
pub fn stemChars(name: []const u8) c_int {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return -1;
    if (dot == 0) return -1;
    return @intCast(std.unicode.utf8CountCodepoints(name[0..dot]) catch dot);
}

test "stemChars counts characters" {
    try std.testing.expectEqual(@as(c_int, 6), stemChars("résumé.pdf"));
    try std.testing.expectEqual(@as(c_int, -1), stemChars(".bashrc"));
    try std.testing.expectEqual(@as(c_int, -1), stemChars("Makefile"));
    try std.testing.expectEqual(@as(c_int, 7), stemChars("a.tar.gz.txt"[0..7] ++ ".x"));
    try std.testing.expectEqual(@as(c_int, 1), stemChars("a.b"));
    // Not valid text: bytes are the best that can be said.
    try std.testing.expectEqual(@as(c_int, 2), stemChars("\xff\xfe.x"));
}

/// What was typed in the path bar, ready to be a location: spaces round it dropped and a leading `~` or
/// `~/` taken for the home folder. `~user` and a `~` anywhere else stay as they are.
pub fn typedPath(allocator: std.mem.Allocator, text: []const u8, home: []const u8) ![]u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.eql(u8, t, "~")) return allocator.dupe(u8, home);
    if (std.mem.startsWith(u8, t, "~/")) return std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, home, "/"), t[2..] });
    return allocator.dupe(u8, t);
}

test "typedPath expands ~ and trims" {
    const a = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "~", "/home/me" },
        .{ "  ~/Documents ", "/home/me/Documents" },
        .{ "~other/x", "~other/x" },
        .{ "/a/~/b", "/a/~/b" },
        .{ "  /tmp/x\n", "/tmp/x" },
        .{ "sftp://h/x", "sftp://h/x" },
        .{ "", "" },
    }) |c| {
        const got = try typedPath(a, c[0], "/home/me");
        defer a.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
    const slash = try typedPath(a, "~/x", "/");
    defer a.free(slash);
    try std.testing.expectEqualStrings("/x", slash);
}

/// "name (copy 2).ext": a free name next to a conflicting `name.ext`. A name that is a copy already
/// ("name (copy 1).ext") is numbered again, not copied twice, and the result fits in a file name.
pub fn copyName(allocator: std.mem.Allocator, name: []const u8, n: u32) ![]u8 {
    var dot = std.mem.lastIndexOfScalar(u8, name, '.');
    // "archive.tar.gz" has one extension, ".tar.gz": the copy must stay an archive.
    if (dot) |d| if (d > 4 and std.ascii.eqlIgnoreCase(name[d - 4 .. d], ".tar") and compressionSuffix(name[d + 1 ..])) {
        dot = d - 4;
    };
    var stem: []const u8 = name;
    var ext: []const u8 = "";
    if (dot) |d| if (d > 0) {
        stem = name[0..d];
        ext = name[d..];
    };
    stem = withoutCopyMark(stem);
    var tag_buf: [24]u8 = undefined;
    const tag = std.fmt.bufPrint(&tag_buf, " (copy {d})", .{n}) catch "";
    // Too long: the stem gives way, on a character boundary.
    var keep = stem.len;
    while (keep + tag.len + ext.len > name_max and keep > 0) {
        keep -= 1;
        while (keep > 0 and (stem[keep] & 0xC0) == 0x80) keep -= 1;
    }
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ stem[0..keep], tag, ext });
}

/// The zoom levels (percent of the normal icon size) that Ctrl+plus, Ctrl+minus and Ctrl+scroll step through.
pub const zoom_steps = [_]u16{ 50, 60, 70, 80, 90, 100, 115, 130, 150, 175, 200, 250, 300 };
pub const zoom_normal: u16 = 100;

/// The level after `delta` steps from `current` (which may be any number, such as one typed in
/// files.toml): the next level above or below it, never outside the table.
pub fn zoomStep(current: u16, delta: i32) u16 {
    // Where `current` sits: the index of the nearest level.
    var at: usize = 0;
    var best: u32 = std.math.maxInt(u32);
    for (zoom_steps, 0..) |level, i| {
        const gap: u32 = if (level > current) level - current else current - level;
        if (gap < best) {
            best = gap;
            at = i;
        }
    }
    const moved: i64 = @as(i64, @intCast(at)) + delta;
    const last: i64 = zoom_steps.len - 1;
    return zoom_steps[@intCast(std.math.clamp(moved, 0, last))];
}

/// `base` pixels at `zoom` percent, never smaller than 8.
pub fn zoomed(base: i32, zoom: u16) i32 {
    const scaled = @divTrunc(@as(i64, base) * zoom + 50, 100);
    return @intCast(std.math.clamp(scaled, 8, 1024));
}

test "zoom steps stay on the table and move one level at a time" {
    try std.testing.expectEqual(@as(u16, 115), zoomStep(100, 1));
    try std.testing.expectEqual(@as(u16, 90), zoomStep(100, -1));
    try std.testing.expectEqual(@as(u16, 300), zoomStep(300, 1));
    try std.testing.expectEqual(@as(u16, 50), zoomStep(50, -1));
    // A value typed by hand is taken to the nearest level first.
    try std.testing.expectEqual(@as(u16, 130), zoomStep(120, 1));
    try std.testing.expectEqual(@as(u16, 300), zoomStep(65535, 0));
    try std.testing.expectEqual(@as(i32, 48), zoomed(48, 100));
    try std.testing.expectEqual(@as(i32, 96), zoomed(48, 200));
    try std.testing.expectEqual(@as(i32, 8), zoomed(16, 10));
}

fn fuzzZoom(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [8]u8 = undefined;
    const len = smith.slice(&buf);
    var current: u16 = 100;
    for (buf[0..len]) |b| {
        const delta: i32 = @as(i32, @as(i8, @bitCast(b))) * 1000;
        current = zoomStep(current, if (b % 3 == 0) delta else if (b % 2 == 0) 1 else -1);
        var on_table = false;
        for (zoom_steps) |level| if (level == current) {
            on_table = true;
        };
        try std.testing.expect(on_table);
        const px = zoomed(@as(i32, b) * 7 - 200, current);
        try std.testing.expect(px >= 8 and px <= 1024);
    }
}

test "fuzz: zoom steps" {
    try std.testing.fuzz({}, fuzzZoom, .{ .corpus = &.{ "", "\x01\x02\x03", "\xff\xfe\x80\x7f\x00" } });
}

/// The name of a symbolic link made beside `name`: "Link to name" for the first, "Link 2 to name" after
/// that. The name part gives way on a character boundary so the result fits in a file name.
pub fn linkName(allocator: std.mem.Allocator, name: []const u8, n: u32) ![]u8 {
    var head_buf: [24]u8 = undefined;
    const head = if (n <= 1) "Link to " else std.fmt.bufPrint(&head_buf, "Link {d} to ", .{n}) catch "Link to ";
    var keep = name.len;
    while (keep + head.len > name_max and keep > 0) {
        keep -= 1;
        while (keep > 0 and (name[keep] & 0xC0) == 0x80) keep -= 1;
    }
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ head, name[0..keep] });
}

test "linkName numbers the links and fits a file name" {
    const a = std.testing.allocator;
    const first = try linkName(a, "notes.txt", 1);
    defer a.free(first);
    try std.testing.expectEqualStrings("Link to notes.txt", first);
    const second = try linkName(a, "notes.txt", 2);
    defer a.free(second);
    try std.testing.expectEqualStrings("Link 2 to notes.txt", second);
    const wide = try a.alloc(u8, 252);
    defer a.free(wide);
    for (0..84) |i| @memcpy(wide[i * 3 ..][0..3], "\u{65e5}");
    const cut = try linkName(a, wide, 12);
    defer a.free(cut);
    try std.testing.expect(cut.len <= name_max and std.unicode.utf8ValidateSlice(cut));
}

/// Moves the item at `from` to `to`, shifting the ones between (a drag in a list). Out of range: nothing.
pub fn moveIndex(comptime T: type, items: []T, from: usize, to: usize) void {
    if (from >= items.len or to >= items.len or from == to) return;
    if (from < to) {
        std.mem.rotate(T, items[from .. to + 1], 1);
    } else {
        const span = items[to .. from + 1];
        std.mem.rotate(T, span, span.len - 1);
    }
}

/// A bookmark's own name. `entries` hold "path<TAB>name"; null when `path` has none.
pub fn bookmarkLabel(entries: []const []const u8, path: []const u8) ?[]const u8 {
    for (entries) |entry| {
        if (entry.len > path.len and entry[path.len] == '\t' and std.mem.eql(u8, entry[0..path.len], path)) return entry[path.len + 1 ..];
    }
    return null;
}

/// The label entries with `path`'s replaced by `name` (removed when `name` is null or empty). A path or
/// name with a tab or a line break is refused (the list is returned as it was): the entry could not be
/// read back. Entries of paths not in `keep` are dropped, so the list does not outgrow the bookmarks.
pub fn withBookmarkLabel(a: std.mem.Allocator, entries: []const []const u8, keep: []const []const u8, path: []const u8, name: ?[]const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |e| a.free(e);
        out.deinit(a);
    }
    const bad = std.mem.indexOfAny(u8, path, "\t\r\n") != null or (if (name) |n| std.mem.indexOfAny(u8, n, "\t\r\n") != null else false);
    for (entries) |entry| {
        const tab = std.mem.indexOfScalar(u8, entry, '\t') orelse continue;
        const entry_path = entry[0..tab];
        var wanted = false;
        for (keep) |k| if (std.mem.eql(u8, k, entry_path)) {
            wanted = true;
        };
        if (!wanted) continue;
        if (!bad and std.mem.eql(u8, entry_path, path)) continue;
        try out.append(a, try a.dupe(u8, entry));
    }
    if (!bad) if (name) |n| if (n.len > 0) {
        var wanted = false;
        for (keep) |k| if (std.mem.eql(u8, k, path)) {
            wanted = true;
        };
        if (wanted) try out.append(a, try std.fmt.allocPrint(a, "{s}\t{s}", .{ path, n }));
    };
    return out.toOwnedSlice(a);
}

fn freeAll(a: std.mem.Allocator, list: [][]u8) void {
    for (list) |e| a.free(e);
    a.free(list);
}

test "moving an item in a list keeps the others in order" {
    var items = [_]u8{ 'a', 'b', 'c', 'd' };
    moveIndex(u8, &items, 0, 2);
    try std.testing.expectEqualStrings("bcad", &items);
    moveIndex(u8, &items, 3, 0);
    try std.testing.expectEqualStrings("dbca", &items);
    moveIndex(u8, &items, 1, 1);
    moveIndex(u8, &items, 9, 0);
    moveIndex(u8, &items, 0, 9);
    try std.testing.expectEqualStrings("dbca", &items);
}

test "bookmark names are kept, replaced, removed and read back" {
    const a = std.testing.allocator;
    const keep = [_][]const u8{ "/home/a", "/home/a b", "/srv" };
    var list = try withBookmarkLabel(a, &.{}, &keep, "/home/a", "Work");
    defer freeAll(a, list);
    try std.testing.expectEqualStrings("Work", bookmarkLabel(list, "/home/a").?);
    try std.testing.expect(bookmarkLabel(list, "/home") == null);
    const second = try withBookmarkLabel(a, list, &keep, "/home/a b", "Two words");
    freeAll(a, list);
    list = second;
    const third = try withBookmarkLabel(a, list, &keep, "/home/a", "Renamed");
    freeAll(a, list);
    list = third;
    try std.testing.expectEqualStrings("Renamed", bookmarkLabel(list, "/home/a").?);
    try std.testing.expectEqualStrings("Two words", bookmarkLabel(list, "/home/a b").?);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    // A bookmark that is gone takes its name with it; an empty name removes it.
    const fourth = try withBookmarkLabel(a, list, &.{"/home/a"}, "/home/a", "");
    freeAll(a, list);
    list = fourth;
    try std.testing.expectEqual(@as(usize, 0), list.len);
    // Refused: a tab would make the entry read back as another path.
    const refused = try withBookmarkLabel(a, &.{}, &keep, "/srv", "a\tb");
    defer freeAll(a, refused);
    try std.testing.expectEqual(@as(usize, 0), refused.len);
}

fn fuzzLists(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [64]u8 = undefined;
    const len = smith.slice(&buf);
    var items = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7 };
    var i: usize = 0;
    while (i + 1 < len) : (i += 2) {
        moveIndex(u8, &items, buf[i] % 10, buf[i + 1] % 10);
        // Always a permutation: nothing lost or doubled.
        var seen: u8 = 0;
        for (items) |x| seen |= @as(u8, 1) << @intCast(x);
        try std.testing.expectEqual(@as(u8, 255), seen);
    }
    // Labels: whatever is asked, what is stored reads back, or nothing is stored.
    const a = std.testing.allocator;
    const keep = [_][]const u8{ "/p", "/q" };
    const name = buf[0..@min(len, 20)];
    const list = try withBookmarkLabel(a, &.{}, &keep, "/p", name);
    defer freeAll(a, list);
    if (bookmarkLabel(list, "/p")) |got| try std.testing.expectEqualStrings(name, got) else try std.testing.expectEqual(@as(usize, 0), list.len);
    try std.testing.expect(bookmarkLabel(list, "/q") == null);
}

test "fuzz: list moves and bookmark names" {
    try std.testing.fuzz({}, fuzzLists, .{ .corpus = &.{ "", "\x00\x03\x05\x01", "name with\ttab", "\x07\x00\x00\x07\x03\x04" } });
}

fn fuzzNames(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [400]u8 = undefined;
    const len = smith.slice(&buf);
    const name = buf[0..len];
    // A name is not always valid text, but whatever comes back must fit a file name, and a name that
    // was valid text must stay valid text.
    const valid = std.unicode.utf8ValidateSlice(name);
    for ([_]u32{ 0, 1, 2, 99, 4_000_000_000 }) |n| {
        const a = std.testing.allocator;
        const link = try linkName(a, name, n);
        defer a.free(link);
        try std.testing.expect(link.len <= name_max);
        const copy = try copyName(a, name, n);
        defer a.free(copy);
        try std.testing.expect(copy.len <= name_max or name.len > name_max);
        if (valid) {
            try std.testing.expect(std.unicode.utf8ValidateSlice(link));
            try std.testing.expect(std.unicode.utf8ValidateSlice(copy));
        }
    }
}

test "fuzz: made-up file names" {
    try std.testing.fuzz({}, fuzzNames, .{ .corpus = &.{
        "notes.txt",
        "archive.tar.gz",
        "x (copy 3).txt",
        "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e.md",
        ".hidden",
        "trailing.",
        "",
    } });
}

fn compressionSuffix(s: []const u8) bool {
    for ([_][]const u8{ "gz", "xz", "zst", "bz2", "lz", "lzma", "lz4", "z", "br" }) |c| if (std.ascii.eqlIgnoreCase(s, c)) return true;
    return false;
}

/// "name (copy 3)" without its mark: "name".
fn withoutCopyMark(stem: []const u8) []const u8 {
    if (!std.mem.endsWith(u8, stem, ")")) return stem;
    const open = std.mem.lastIndexOf(u8, stem, " (copy ") orelse return stem;
    const digits = stem[open + " (copy ".len .. stem.len - 1];
    if (digits.len == 0) return stem;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return stem;
    return if (open == 0) stem else stem[0..open];
}

test "copyName does not copy a copy twice, and fits a file name" {
    const a = std.testing.allocator;
    const again = try copyName(a, "foo (copy 1).txt", 2);
    defer a.free(again);
    try std.testing.expectEqualStrings("foo (copy 2).txt", again);
    const bak = try copyName(a, "file.tar.bak", 1);
    defer a.free(bak);
    try std.testing.expectEqualStrings("file.tar (copy 1).bak", bak);
    const long = try a.alloc(u8, 254);
    defer a.free(long);
    @memset(long, 'x');
    const cut = try copyName(a, long, 1);
    defer a.free(cut);
    try std.testing.expect(cut.len <= 255 and std.mem.endsWith(u8, cut, " (copy 1)"));
    // Never in the middle of a character.
    const wide = try a.alloc(u8, 252);
    defer a.free(wide);
    for (0..84) |i| @memcpy(wide[i * 3 ..][0..3], "日");
    const wide_cut = try copyName(a, wide, 1);
    defer a.free(wide_cut);
    try std.testing.expect(wide_cut.len <= 255 and std.unicode.utf8ValidateSlice(wide_cut));
    const dot_ext = try copyName(a, "x.", 1);
    defer a.free(dot_ext);
    try std.testing.expectEqualStrings("x (copy 1).", dot_ext);
}

/// Turns what was typed into a server address, or null when it is not one.
/// Accepts the gvfs schemes and the usual aliases, with or without the
/// slashes: `ftp:host`, `samba://nas/share`, `ssh:me@host` become
/// `ftp://host`, `smb://nas/share`, `sftp://me@host`. The caller frees it.
pub fn normalizeRemote(allocator: std.mem.Allocator, text: []const u8) !?[]u8 {
    const typed = std.mem.trim(u8, text, " \t");
    const colon = std.mem.indexOfScalar(u8, typed, ':') orelse return null;
    const aliases = [_]struct { []const u8, []const u8 }{
        .{ "sftp", "sftp" }, .{ "ssh", "sftp" }, .{ "ftp", "ftp" },
        .{ "ftps", "ftps" }, .{ "smb", "smb" },  .{ "samba", "smb" },
        .{ "cifs", "smb" },
    };
    for (aliases) |alias| {
        if (!std.ascii.eqlIgnoreCase(typed[0..colon], alias[0])) continue;
        const rest = std.mem.trimStart(u8, typed[colon + 1 ..], "/");
        return try std.fmt.allocPrint(allocator, "{s}://{s}", .{ alias[1], rest });
    }
    return null;
}

/// The scheme of an address made by `normalizeRemote`.
pub fn schemeOf(uri: []const u8) []const u8 {
    return uri[0 .. std.mem.indexOf(u8, uri, "://") orelse uri.len];
}

test "normalizeRemote" {
    const a = std.testing.allocator;
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "ftp:", "ftp://" },
        .{ "ftp:host", "ftp://host" },
        .{ "Samba://nas/share", "smb://nas/share" },
        .{ "ssh:me@host/home", "sftp://me@host/home" },
        .{ "  smb:/nas ", "smb://nas" },
        .{ "/home/me", null },
        .{ "ftpx:host", null },
        .{ "file:///tmp", null },
    };
    for (cases) |c| {
        const got = try normalizeRemote(a, c[0]);
        defer if (got) |g| a.free(g);
        if (c[1]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expect(got == null);
    }
}

/// Invisible characters that reorder text: a name like "photo\u{202E}gpj.exe"
/// would display as "photoexe.jpg". Each is shown by name instead.
const bidi_controls = [_]struct { u21, []const u8 }{
    .{ 0x061C, "ALM" }, .{ 0x200E, "LRM" }, .{ 0x200F, "RLM" },
    .{ 0x202A, "LRE" }, .{ 0x202B, "RLE" }, .{ 0x202C, "PDF" },
    .{ 0x202D, "LRO" }, .{ 0x202E, "RLO" }, .{ 0x2066, "LRI" },
    .{ 0x2067, "RLI" }, .{ 0x2068, "FSI" }, .{ 0x2069, "PDI" },
};

fn bidiName(cp: u21) ?[]const u8 {
    for (bidi_controls) |c| if (c[0] == cp) return c[1];
    return null;
}

/// `name` with every text-direction control written as "[RLO]" and so on,
/// or null when it has none (the usual case: show it as it is). Invalid
/// UTF-8 is left for GTK to mark. The caller frees the result.
pub fn revealBidi(allocator: std.mem.Allocator, name: []const u8) !?[:0]u8 {
    var found = false;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < name.len) {
        const len = std.unicode.utf8ByteSequenceLength(name[i]) catch 1;
        // A character cut short at the end of the name is kept as it is, for GTK to mark.
        if (i + len > name.len) {
            try out.appendSlice(allocator, name[i..]);
            break;
        }
        const end = i + len;
        const cp = std.unicode.utf8Decode(name[i..end]) catch null;
        if (cp) |c| if (bidiName(c)) |label| {
            found = true;
            try out.print(allocator, "[{s}]", .{label});
            i = end;
            continue;
        };
        try out.appendSlice(allocator, name[i..end]);
        i = end;
    }
    if (!found) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSliceSentinel(allocator, 0);
}

test "revealBidi leaves a name cut in the middle of a character alone" {
    const a = std.testing.allocator;
    for ([_][]const u8{ "a\xE2\x80", "\xF0\x9F", "\xC3", "ab\xF0\x9F\x98" }) |name| try std.testing.expect((try revealBidi(a, name)) == null);
    const mixed = (try revealBidi(a, "\u{202E}x\xE2\x80")).?;
    defer a.free(mixed);
    try std.testing.expectEqualStrings("[RLO]x\xE2\x80", mixed);
}

test "revealBidi names the hidden direction controls" {
    const a = std.testing.allocator;
    const spoof = try revealBidi(a, "rtl_\u{202E}gnp.exe");
    defer if (spoof) |x| a.free(x);
    try std.testing.expectEqualStrings("rtl_[RLO]gnp.exe", spoof.?);
    const two = try revealBidi(a, "\u{2067}a\u{2069}");
    defer if (two) |x| a.free(x);
    try std.testing.expectEqualStrings("[RLI]a[PDI]", two.?);
    try std.testing.expect(try revealBidi(a, "plain_日本語_🎉.txt") == null);
    try std.testing.expect(try revealBidi(a, "bad_\xff\xfe") == null);
}

test "formatSize" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("999 bytes", formatSize(&buf, 999));
    try std.testing.expectEqualStrings("1.5 kB", formatSize(&buf, 1500));
    try std.testing.expectEqualStrings("2.0 MB", formatSize(&buf, 2_000_000));
    try std.testing.expectEqualStrings("0 bytes", formatSize(&buf, 0));
    try std.testing.expectEqualStrings("1 byte", formatSize(&buf, 1));
    try std.testing.expectEqualStrings("1.0 kB", formatSize(&buf, 1000));
    try std.testing.expectEqualStrings("999.9 kB", formatSize(&buf, 999_900));
    try std.testing.expectEqualStrings("1.0 MB", formatSize(&buf, 999_999));
    try std.testing.expectEqualStrings("1.0 MB", formatSize(&buf, 999_950));
    try std.testing.expect(std.mem.endsWith(u8, formatSize(&buf, std.math.maxInt(u64)), " PB"));
}

test "breadcrumbs" {
    const a = std.testing.allocator;
    const crumbs = try breadcrumbs(a, "/home/user/docs");
    defer a.free(crumbs);
    try std.testing.expectEqual(@as(usize, 4), crumbs.len);
    try std.testing.expectEqualStrings("/", crumbs[0].label);
    try std.testing.expectEqualStrings("/home", crumbs[1].path);
    try std.testing.expectEqualStrings("docs", crumbs[3].label);
    try std.testing.expectEqualStrings("/home/user/docs", crumbs[3].path);

    const root = try breadcrumbs(a, "/");
    defer a.free(root);
    try std.testing.expectEqual(@as(usize, 1), root.len);
}

test "mountinfo keeps real, user-facing mounts" {
    const a = std.testing.allocator;
    const sample =
        \\22 1 8:1 / / rw,relatime shared:1 - ext4 /dev/sda1 rw
        \\23 22 0:5 / /proc rw - proc proc rw
        \\40 22 8:17 / /media/dakota/USB\040STICK rw - vfat /dev/sdb1 rw
        \\41 22 0:50 / /mnt/c rw - 9p C:\ rw
        \\42 22 0:51 / /run/user/1000 rw - tmpfs tmpfs rw
        \\43 22 8:2 / /boot rw - ext4 /dev/sda2 rw
    ;
    const mounts = try parseMountinfo(a, sample);
    defer freeMounts(a, mounts);
    try std.testing.expectEqual(@as(usize, 3), mounts.len);
    try std.testing.expectEqualStrings("/", mounts[0].mount_point);
    try std.testing.expectEqualStrings("/media/dakota/USB STICK", mounts[1].mount_point);
    try std.testing.expectEqualStrings("/mnt/c", mounts[2].mount_point);
}

test "escapes with a sign or a NUL are not decoded" {
    const a = std.testing.allocator;
    const t = (try trashOriginalPath(a, "Path=/x/%+A\n")).?;
    defer a.free(t);
    try std.testing.expectEqualStrings("/x/%+A", t);
    const nul = (try trashOriginalPath(a, "Path=/x/a%00b\n")).?;
    defer a.free(nul);
    try std.testing.expectEqualStrings("/x/a%00b", nul);
    const octal = try unescape(a, "/a\\+12b\\040c");
    defer a.free(octal);
    try std.testing.expectEqualStrings("/a\\+12b c", octal);
    const tail = try unescape(a, "/a\\");
    defer a.free(tail);
    try std.testing.expectEqualStrings("/a\\", tail);
}

test "breadcrumbs of odd paths" {
    const a = std.testing.allocator;
    const rel = try breadcrumbs(a, "a/b");
    defer a.free(rel);
    try std.testing.expectEqual(@as(usize, 2), rel.len);
    try std.testing.expectEqualStrings("a", rel[0].path);
    try std.testing.expectEqualStrings("a/b", rel[1].path);
    const slashes = try breadcrumbs(a, "//x//y/");
    defer a.free(slashes);
    try std.testing.expectEqual(@as(usize, 3), slashes.len);
    try std.testing.expectEqualStrings("//x//y", slashes[2].path);
    const empty = try breadcrumbs(a, "");
    defer a.free(empty);
    try std.testing.expectEqual(@as(usize, 1), empty.len);
}

test "trashinfo path is percent-decoded" {
    const a = std.testing.allocator;
    const info = "[Trash Info]\nPath=/home/u/My%20Docs/a.txt\nDeletionDate=2026-10-30T10:00:00\n";
    const path = (try trashOriginalPath(a, info)).?;
    defer a.free(path);
    try std.testing.expectEqualStrings("/home/u/My Docs/a.txt", path);
    try std.testing.expect((try trashOriginalPath(a, "[Trash Info]\n")) == null);
}

/// Whether a keyboard shortcut or menu action would change the Trash folder
/// itself: those are left out there, as the menu already does, because a
/// renamed, pasted or cut item no longer matches its .trashinfo note.
pub fn changesTrashFolder(action: []const u8) bool {
    for ([_][]const u8{ "rename", "rename-many", "cut", "paste", "new-folder", "new-file", "link", "trash" }) |a| if (std.mem.eql(u8, action, a)) return true;
    return std.mem.startsWith(u8, action, "template:");
}

test "the Trash folder is not renamed, cut into, pasted into, given new items or trashed again" {
    for ([_][]const u8{ "rename", "rename-many", "cut", "paste", "new-folder", "new-file", "link", "template:Letter.odt", "trash" }) |a| try std.testing.expect(changesTrashFolder(a));
    for ([_][]const u8{ "copy", "restore", "open", "delete-permanent", "empty-trash" }) |a| try std.testing.expect(!changesTrashFolder(a));
}

test "copyName keeps a double extension together" {
    const a = std.testing.allocator;
    const n1 = try copyName(a, "backup.tar.gz", 1);
    defer a.free(n1);
    try std.testing.expectEqualStrings("backup (copy 1).tar.gz", n1);
    const n2 = try copyName(a, "x.TAR.zst", 2);
    defer a.free(n2);
    try std.testing.expectEqualStrings("x (copy 2).TAR.zst", n2);
    const n3 = try copyName(a, ".tar.gz", 1);
    defer a.free(n3);
    try std.testing.expectEqualStrings(".tar (copy 1).gz", n3);
    const n4 = try copyName(a, "a.tar", 1);
    defer a.free(n4);
    try std.testing.expectEqualStrings("a (copy 1).tar", n4);
}

test "copyName keeps the extension" {
    const a = std.testing.allocator;
    const n1 = try copyName(a, "report.txt", 2);
    defer a.free(n1);
    try std.testing.expectEqualStrings("report (copy 2).txt", n1);
    const n2 = try copyName(a, "Makefile", 1);
    defer a.free(n2);
    try std.testing.expectEqualStrings("Makefile (copy 1)", n2);
    const n3 = try copyName(a, ".bashrc", 1);
    defer a.free(n3);
    try std.testing.expectEqualStrings(".bashrc (copy 1)", n3);
}
