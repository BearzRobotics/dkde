//! Writing into the greeter's shared cache folder (mode 1777, writable by every account).
//! `fsio.writeFileAtomic` writes through a link at the target; here a planted link must not lead the
//! greeter (the greetd account) to a file elsewhere. The temp file is created with O_EXCL and
//! O_NOFOLLOW, and `rename` replaces the name itself, a link included, never what it points to.

const std = @import("std");
const linux = std.os.linux;

pub fn writeNoFollow(path: []const u8, data: []const u8) !void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const target = std.fmt.bufPrintSentinel(&path_buf, "{s}", .{path}, 0) catch return error.NameTooLong;
    var tmp_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    // The pid and the clock make the name; O_EXCL turns a clash into an error, never an overwrite.
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.{x}.{x}.tmp", .{ path, linux.getpid(), @as(u64, @bitCast(ts.nsec)) }, 0) catch return error.NameTooLong;
    const rc = linux.open(tmp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) return error.CannotCreate;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    errdefer _ = linux.unlink(tmp.ptr);
    var done: usize = 0;
    while (done < data.len) {
        const w = linux.write(fd, data[done..].ptr, data.len - done);
        if (linux.errno(w) != .SUCCESS) return error.CannotWrite;
        done += w;
    }
    if (linux.errno(linux.rename(tmp.ptr, target.ptr)) != .SUCCESS) return error.CannotReplace;
}

test "a link at the name is replaced, what it pointed to is left alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "victim", .data = "keep" });
    try tmp.dir.symLink(io, "victim", "alice.session", .{});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    var p_buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = try std.fmt.bufPrint(&p_buf, "{s}/alice.session", .{dir_buf[0..dir_len]});
    try writeNoFollow(p, "dkde.desktop");
    var b: [32]u8 = undefined;
    try std.testing.expectEqualStrings("keep", try tmp.dir.readFile(io, "victim", &b));
    try std.testing.expectEqualStrings("dkde.desktop", try tmp.dir.readFile(io, "alice.session", &b));
}
