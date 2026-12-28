// SPDX-License-Identifier: GPL-2.0-or-later
//! Pictures that another account left for the login screen (its desktop background and profile picture, from
//! the shared cache folder). The login screen handles every password, and any account can put a file there, so
//! such a picture is not given to gdk-pixbuf's C loaders in this process. It is read as bytes (an ordinary file,
//! no link followed, of limited size), its header is checked for the number of pixels it claims, and the pixels
//! come from `imgcodec`, which decodes in Zig and does the decoding in a child process, so a damaged file ends
//! that child and not the login screen. Formats imgcodec does not trust (WebP, CMYK JPEG, ...) are not shown.

const std = @import("std");
const linux = std.os.linux;
const imgcodec = @import("imgcodec");

/// The largest file, and the most pixels, of such a picture (the copies the panel makes are at most 1920 wide).
pub const bytes_max = 8 << 20;
pub const pixels_max = 3840 * 2160;

pub const Decoded = imgcodec.Decoded;

/// The file's bytes, or null when it is not an ordinary file, is too large, or cannot be read. Never follows a
/// link and never blocks on a pipe. The caller frees them.
fn readPlain(allocator: std.mem.Allocator, path: [:0]const u8) ?[]u8 {
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &st)) != .SUCCESS) return null;
    if (st.mode & 0o170000 != 0o100000 or st.size > bytes_max) return null;
    const buf = allocator.alloc(u8, @intCast(st.size)) catch return null;
    errdefer allocator.free(buf);
    var done: usize = 0;
    while (done < buf.len) {
        const n = linux.read(fd, buf[done..].ptr, buf.len - done);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) return null; // shorter than it said: not trusted
        done += n;
    }
    return buf;
}

fn headerOk(bytes: []const u8) bool {
    const pixels = imgcodec.headerPixels(bytes) orelse return false;
    return pixels > 0 and pixels <= pixels_max;
}

/// Whether `path` is a picture of a kind and size worth decoding. Reads the header only.
pub fn usable(allocator: std.mem.Allocator, path: [:0]const u8) bool {
    const bytes = readPlain(allocator, path) orelse return false;
    defer allocator.free(bytes);
    return headerOk(bytes);
}

/// The picture's pixels (8-bit RGBA), or null when it cannot be shown. The caller calls `deinit`.
pub fn load(allocator: std.mem.Allocator, path: [:0]const u8) ?Decoded {
    const bytes = readPlain(allocator, path) orelse return null;
    defer allocator.free(bytes);
    if (!headerOk(bytes)) return null;
    return imgcodec.decode(allocator, bytes) catch |err| {
        std.log.scoped(.greeter).warn("the picture {s} is not shown: {s}", .{ path, @errorName(err) });
        return null;
    };
}

// A 2x1 PNG (one red, one blue pixel), made with Python's zlib and checked against its crc32s.
const tiny_png = [_]u8{
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x02,
    0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x7b, 0x40, 0xe8, 0xdd, 0x00, 0x00, 0x00, 0x0f, 0x49, 0x44, 0x41,
    0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xc0, 0xc0, 0xf0, 0x1f, 0x00, 0x07, 0x00, 0x01, 0xff, 0x7e, 0x08, 0xb1, 0xd0,
    0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
};

test "a small picture loads; a link, a text file and a huge claim do not" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.png", .data = &tiny_png });
    try tmp.dir.writeFile(io, .{ .sub_path = "text.png", .data = "this is not a picture at all" });
    try tmp.dir.symLink(io, "ok.png", "link.png", .{});
    // A header that claims 100000 x 100000 pixels, in a file of a few bytes.
    var huge = tiny_png;
    std.mem.writeInt(u32, huge[16..20], 100_000, .big);
    std.mem.writeInt(u32, huge[20..24], 100_000, .big);
    try tmp.dir.writeFile(io, .{ .sub_path = "huge.png", .data = &huge });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var p: [std.fs.max_path_bytes]u8 = undefined;
    const ok = try std.fmt.bufPrintSentinel(&p, "{s}/ok.png", .{root}, 0);
    const d = load(a, ok).?;
    defer d.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), d.width);
    try std.testing.expectEqual(@as(usize, 1), d.height);
    try std.testing.expectEqual(@as(u8, 255), d.rgba[0]); // red first
    try std.testing.expect(usable(a, ok));
    for ([_][]const u8{ "link.png", "text.png", "huge.png", "none.png" }) |name| {
        const path = try std.fmt.bufPrintSentinel(&p, "{s}/{s}", .{ root, name }, 0);
        try std.testing.expect(!usable(a, path));
        try std.testing.expect(load(a, path) == null);
    }
}
