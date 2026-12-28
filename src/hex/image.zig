// SPDX-License-Identifier: GPL-2.0-or-later
//! Copying a device, partition or process region into an image file, one
//! chunk per `step` so the caller can run it from an idle handler.
//! The source is only read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const disk = @import("disk.zig");

pub const chunk_bytes: usize = 4 << 20;

pub const Step = enum { more, done, write_failed, read_failed };

pub const Copier = struct {
    src: disk.Handle,
    /// Added to every offset read (process memory regions start at an address).
    origin: u64,
    dest: disk.Handle,
    buf: []u8,
    pos: u64 = 0,
    total: u64,
    /// Bytes that could not be read; they are written as zeros so offsets stay true.
    unreadable: u64 = 0,

    /// Reads through a handle of its own: what the caller does with `src`
    /// afterwards does not reach the copy. Owns `dest` once this succeeds.
    pub fn init(a: Allocator, src: disk.Handle, origin: u64, dest: disk.Handle) error{ OutOfMemory, Failed }!Copier {
        const buf = try a.alloc(u8, chunk_bytes);
        errdefer a.free(buf);
        return .{ .src = try src.duplicate(), .origin = origin, .dest = dest, .buf = buf, .total = src.size };
    }

    /// Closes the destination too.
    pub fn deinit(self: *Copier, a: Allocator) void {
        a.free(self.buf);
        self.src.closeHandle();
        self.dest.closeHandle();
    }

    pub fn percent(self: *const Copier) u32 {
        if (self.total == 0) return 100;
        return @intCast(@min(100, self.pos * 100 / self.total));
    }

    pub fn step(self: *Copier) Step {
        if (self.pos >= self.total) return self.finish();
        const want: usize = @intCast(@min(chunk_bytes, self.total - self.pos));
        const chunk = self.buf[0..want];
        // Bad sectors are zeros and the copy goes on; any other failure ends it.
        self.unreadable += self.src.readAround(self.origin + self.pos, chunk) catch return .read_failed;
        self.dest.writeAt(self.pos, chunk) catch return .write_failed;
        self.pos += want;
        return if (self.pos >= self.total) self.finish() else .more;
    }

    /// The copy is done only once the destination has reached the device.
    fn finish(self: *Copier) Step {
        self.dest.flush() catch return .write_failed;
        return .done;
    }
};

fn tmpPath(a: Allocator, name: []const u8) ![:0]u8 {
    const glib = @import("glib2");
    const dir = glib.Dir.makeTmp("dkde-img-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(dir);
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ std.mem.span(dir), name }, 0);
}

/// Removes the (by then empty) folder `tmpPath` made for `path`.
fn dropDir(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fs.path.dirname(path) orelse return;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch return;
    _ = std.c.rmdir(z);
}

test "an image is a byte-for-byte copy and the source is never the destination" {
    const glib = @import("glib2");
    const a = std.testing.allocator;
    const size = chunk_bytes + 12345;
    const content = try a.alloc(u8, size);
    defer a.free(content);
    for (content, 0..) |*b, i| b.* = @truncate(i *% 31);
    const src_path = try tmpPath(a, "src.img");
    defer a.free(src_path);
    defer dropDir(src_path);
    _ = glib.fileSetContents(src_path, content.ptr, @intCast(size), null);
    defer _ = std.c.unlink(src_path);
    var src = try disk.Handle.openPath(src_path, false);
    defer src.closeHandle();

    try std.testing.expectError(error.SameFile, disk.Handle.createFile(src_path, src));
    // The same file under a second name.
    const other = try std.fmt.allocPrintSentinel(a, "{s}.link", .{src_path}, 0);
    defer a.free(other);
    try std.testing.expectEqual(@as(c_int, 0), std.c.link(src_path.ptr, other.ptr));
    defer _ = std.c.unlink(other.ptr);
    try std.testing.expectError(error.SameFile, disk.Handle.createFile(other, src));
    // Refusing must leave the source intact.
    var again = try disk.Handle.openPath(src_path, false);
    defer again.closeHandle();
    try std.testing.expectEqual(@as(u64, size), again.size);

    const out_path = try tmpPath(a, "out.img");
    defer a.free(out_path);
    defer dropDir(out_path);
    defer _ = std.c.unlink(out_path);
    const dest = try disk.Handle.createFile(out_path, src);
    var c = try Copier.init(a, src, 0, dest);
    while (c.step() == .more) {}
    try std.testing.expectEqual(@as(u32, 100), c.percent());
    try std.testing.expectEqual(@as(u64, 0), c.unreadable);
    c.deinit(a);

    var check = try disk.Handle.openPath(out_path, false);
    defer check.closeHandle();
    try std.testing.expectEqual(@as(u64, size), check.size);
    const copy = try a.alloc(u8, size);
    defer a.free(copy);
    _ = try check.readAt(0, copy);
    try std.testing.expectEqualSlices(u8, content, copy);
}

test "a device node is refused as a destination" {
    const a = std.testing.allocator;
    const src_path = try tmpPath(a, "s.img");
    defer a.free(src_path);
    defer dropDir(src_path);
    const glib = @import("glib2");
    _ = glib.fileSetContents(src_path, "x", 1, null);
    defer _ = std.c.unlink(src_path);
    var src = try disk.Handle.openPath(src_path, false);
    defer src.closeHandle();
    try std.testing.expectError(error.NotAFile, disk.Handle.createFile("/dev/null", src));
}

test "closing or replacing the source's handle does not reach a copy under way" {
    const glib = @import("glib2");
    const a = std.testing.allocator;
    const size = chunk_bytes * 2 + 99;
    const content = try a.alloc(u8, size);
    defer a.free(content);
    for (content, 0..) |*b, i| b.* = @truncate(i *% 7 + 3);
    const src_path = try tmpPath(a, "src.img");
    defer a.free(src_path);
    defer dropDir(src_path);
    _ = glib.fileSetContents(src_path, content.ptr, @intCast(size), null);
    defer _ = std.c.unlink(src_path);
    var src = try disk.Handle.openPath(src_path, false);
    const dest_path = try std.fmt.allocPrintSentinel(a, "{s}.copy", .{src_path}, 0);
    defer a.free(dest_path);
    defer _ = std.c.unlink(dest_path);
    var c = try Copier.init(a, src, 0, try disk.Handle.createFile(dest_path, src));
    try std.testing.expectEqual(Step.more, c.step());
    // What turning writing on does.
    const writable = try disk.Handle.openPath(src_path, true);
    src.closeHandle();
    src = writable;
    defer src.closeHandle();
    while (true) switch (c.step()) {
        .more => {},
        .done => break,
        else => return error.CopyFailed,
    };
    try std.testing.expectEqual(@as(u64, 0), c.unreadable);
    c.deinit(a);
    const got = (try @import("common").fsio.readFile(a, dest_path, size + 1)).?;
    defer a.free(got);
    try std.testing.expectEqualSlices(u8, content, got);
}
