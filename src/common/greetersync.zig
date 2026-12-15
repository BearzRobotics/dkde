// SPDX-License-Identifier: GPL-2.0-or-later
//! Shares the signed-in user's desktop background and profile picture with the login screen.
//! The login screen runs as another account and never reads a home folder, so the panel puts
//! a scaled copy of each in a folder every account may write to (mode 1777, made by the
//! package) and the greeter reads `<user>.jpg` and `<user>.face.png` from there.
//! `[greeter] share-background` and `share-picture` in dkde.toml turn each off (and remove the copy).

const std = @import("std");
const log = std.log.scoped(.greetersync);
const glib = @import("glib2");
const gdkpixbuf = @import("gdkpixbuf2");

pub const default_dir = "/var/cache/dkde-greeter/users";

const background_width = 1920;
const background_height = 1080;
const face_size = 96;

/// Makes `<dir>/<user>.jpg` from `image`; an empty or unreadable image removes the copy.
/// A missing or unwritable folder is not an error: the login screen then has no copy.
pub fn publishBackground(dir: []const u8, image: ?[]const u8) void {
    publish(dir, ".jpg", "jpeg", image, background_width, background_height);
}

pub fn publishPicture(dir: []const u8, image: ?[]const u8) void {
    publish(dir, ".face.png", "png", image, face_size, face_size);
}

fn publish(dir: []const u8, suffix: []const u8, kind: [:0]const u8, image: ?[]const u8, w: c_int, h: c_int) void {
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = std.fmt.bufPrintSentinel(&target_buf, "{s}/{s}{s}", .{ dir, std.mem.span(glib.getUserName()), suffix }, 0) catch return;
    var source_buf: [std.fs.max_path_bytes]u8 = undefined;
    const source = if (image) |i| (std.fmt.bufPrintSentinel(&source_buf, "{s}", .{i}, 0) catch null) else null;
    if (source == null or source.?.len == 0) {
        _ = std.c.unlink(target.ptr);
        return;
    }
    // Only a plain file the user can read: not a pipe or a device.
    if (glib.fileTest(source.?.ptr, .{ .is_regular = true }) == 0) return;
    // The login screen reads from this folder; without it there is nothing to show there.
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_z = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{dir}, 0) catch return;
    if (glib.fileTest(dir_z.ptr, .{ .is_dir = true }) == 0) {
        log.warn("the login screen's folder {s} does not exist; its background and picture are not shared", .{dir});
        return;
    }
    const pixbuf = gdkpixbuf.Pixbuf.newFromFileAtSize(source.?.ptr, w, h, null) orelse {
        log.warn("cannot read {s} to share it with the login screen", .{source.?});
        return;
    };
    defer pixbuf.as(@import("gobject2").Object).unref();
    // Written beside the target and renamed over it, so the greeter never reads half a picture.
    var temp_buf: [std.fs.max_path_bytes]u8 = undefined;
    // The name cannot be guessed: the folder is writable by everyone, and another account could otherwise leave
    // a link under the expected name and have this write go through it to a file of the user's.
    const random = (@as(u64, glib.randomInt()) << 32) | glib.randomInt();
    const temp = std.fmt.bufPrintSentinel(&temp_buf, "{s}.{x}.tmp", .{ target, random }, 0) catch return;
    if (pixbuf.savev(temp.ptr, kind.ptr, null, null, null) == 0) {
        log.warn("cannot write {s}: the login screen will not show your picture", .{temp});
        return;
    }
    _ = std.c.chmod(temp.ptr, 0o644);
    if (std.c.rename(temp.ptr, target.ptr) != 0) _ = std.c.unlink(temp.ptr);
}
