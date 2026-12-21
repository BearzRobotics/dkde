// SPDX-License-Identifier: GPL-2.0-or-later
//! Which file manager answers "show in folder". Browsers ask `org.freedesktop.FileManager1` on the
//! session bus, and D-Bus starts whichever service file it finds first, whatever the default file
//! manager is. The person's own services folder comes first, so while dkde-files is the default
//! it holds a file for `dkde-files --service`; for any other default that file is not there.

const std = @import("std");
const log = std.log.scoped(.fmservice);
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");

const text = "[D-BUS Service]\nName=org.freedesktop.FileManager1\nExec=/usr/bin/env dkde-files --service\n";
const ours = "dkde-files --service";

/// Makes the services folder match `id`, the desktop file of the default file manager.
pub fn sync(allocator: std.mem.Allocator, id: []const u8) void {
    const dir = std.fmt.allocPrintSentinel(allocator, "{s}/dbus-1/services", .{glib.getUserDataDir()}, 0) catch return;
    defer allocator.free(dir);
    const path = std.fmt.allocPrintSentinel(allocator, "{s}/org.freedesktop.FileManager1.service", .{dir}, 0) catch return;
    defer allocator.free(path);
    if (!std.mem.eql(u8, id, "dkde-files.desktop")) {
        // Only a file of ours is removed.
        var bytes: [*]u8 = undefined;
        var len: usize = 0;
        if (glib.fileGetContents(path, &bytes, &len, null) == 0) return;
        defer glib.free(bytes);
        if (std.mem.indexOf(u8, bytes[0..len], ours) != null) _ = glib.unlink(path);
        return;
    }
    _ = glib.mkdirWithParents(dir, 0o755);
    var err: ?*glib.Error = null;
    if (glib.fileSetContents(path, text, text.len, &err) == 0) {
        if (err) |e| {
            log.warn("cannot write {s}: {s}", .{ path, e.f_message orelse "unknown" });
            e.free();
        }
    }
}

/// `sync` for the default file manager as it is now.
pub fn syncDefault(allocator: std.mem.Allocator) void {
    const app = gio.AppInfo.getDefaultForType("inode/directory", 0) orelse return sync(allocator, "");
    defer app.as(gobject.Object).unref();
    sync(allocator, std.mem.span(app.getId() orelse ""));
}
