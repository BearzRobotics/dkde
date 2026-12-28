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

/// A folder of the greeter's own, beside `shared` (the folder every account may write to): `state` in the same
/// parent. Made now if it is missing, with mode 0700, and used only if it is a real folder (not a link) owned by
/// this account that nobody else can write. In the shared folder a stranger can leave a plain file under a
/// name the greeter will want, and the sticky bit then stops the greeter replacing it; here nobody can.
/// Null when it cannot be had; the caller then goes on with the shared folder.
pub fn ownFolderBeside(buf: []u8, shared: []const u8) ?[:0]const u8 {
    const parent = std.fs.path.dirname(std.mem.trimEnd(u8, shared, "/")) orelse return null;
    const path = std.fmt.bufPrintSentinel(buf, "{s}/state", .{parent}, 0) catch return null;
    const made = linux.errno(linux.mkdir(path.ptr, 0o700));
    if (made != .SUCCESS and made != .EXIST) return null;
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return null;
    if (st.mode & 0o170000 != 0o040000 or st.uid != linux.getuid() or st.mode & 0o022 != 0) return null;
    return path;
}

test "the greeter's own folder is made once, and a stranger's or a link is not used" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var shared_buf: [std.fs.max_path_bytes]u8 = undefined;
    const shared = try std.fmt.bufPrint(&shared_buf, "{s}/users", .{root});
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const first = ownFolderBeside(&buf, shared).?;
    try std.testing.expect(std.mem.endsWith(u8, first, "/state"));
    try std.testing.expect(ownFolderBeside(&buf, shared) != null); // again: it exists
    // Writable by others: not used.
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    var root2_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root2 = root2_buf[0..try tmp2.dir.realPath(io, &root2_buf)];
    var p2_buf: [std.fs.max_path_bytes]u8 = undefined;
    const open = try std.fmt.bufPrintSentinel(&p2_buf, "{s}/state", .{root2}, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdir(open.ptr, 0o777)));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(open.ptr, 0o777)));
    var shared2_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(ownFolderBeside(&buf, try std.fmt.bufPrint(&shared2_buf, "{s}/users", .{root2})) == null);
    // A link: not used.
    var tmp3 = std.testing.tmpDir(.{});
    defer tmp3.cleanup();
    try tmp3.dir.createDirPath(io, "elsewhere");
    try tmp3.dir.symLink(io, "elsewhere", "state", .{});
    var root3_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root3 = root3_buf[0..try tmp3.dir.realPath(io, &root3_buf)];
    var shared3_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(ownFolderBeside(&buf, try std.fmt.bufPrint(&shared3_buf, "{s}/users", .{root3})) == null);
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
