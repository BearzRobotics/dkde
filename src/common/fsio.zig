// SPDX-License-Identifier: GPL-2.0-or-later
//! File access through `std.Io`, so the programs do not need GLib to read or
//! write a file. DKDE programs are single-threaded at this level (GTK's main
//! loop does the waiting), so the global single-threaded `Io` is the right one.

const std = @import("std");

pub const Io = std.Io;

pub fn io() Io {
    return Io.Threaded.global_single_threaded.io();
}

/// True when `path` exists (any kind of file, following symlinks).
pub fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

/// Opens `path` for reading; the caller closes it. A missing file gives null.
pub fn openRead(path: []const u8) !?std.Io.File {
    return std.Io.Dir.cwd().openFile(io(), path, .{}) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
}

/// Reads all of `path` into memory (caller frees). A missing file gives null;
/// a file over `limit` bytes gives `error.StreamTooLong`.
pub fn readFile(gpa: std.mem.Allocator, path: []const u8, limit: usize) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io(), path, gpa, .limited(limit)) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
}

/// Replaces `path` with `data` in one step: a temporary file is written and
/// renamed over the target, so a reader sees the old or the new content, never
/// half of it.
pub fn writeFileAtomic(named: []const u8, data: []const u8) !void {
    const i = io();
    // A link is written through: it stays a link, and what it leads to changes.
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = linkTarget(named, &link_buf);
    // A file that is replaced keeps its permissions (an executable script
    // stays executable, a private file stays private): the new copy would
    // otherwise get the defaults.
    const old: ?std.Io.File.Permissions = if (std.Io.Dir.cwd().statFile(i, path, .{})) |st| st.permissions else |_| null;
    var atomic = try std.Io.Dir.cwd().createFileAtomic(i, path, .{ .replace = true, .permissions = old orelse .default_file });
    defer atomic.deinit(i);
    try atomic.file.writeStreamingAll(i, data);
    // Set again: the umask may have taken bits off at creation.
    if (old) |p| atomic.file.setPermissions(i, p) catch {};
    try atomic.replace(i);
}

const is_linux = @import("builtin").os.tag == .linux;

extern fn flistxattr(fd: c_int, list: ?[*]u8, size: usize) isize;
extern fn fgetxattr(fd: c_int, name: [*:0]const u8, value: ?[*]u8, size: usize) isize;
extern fn fsetxattr(fd: c_int, name: [*:0]const u8, value: [*]const u8, size: usize, flags: c_int) c_int;
extern fn fchown(fd: c_int, owner: u32, group: u32) c_int;
extern fn getuid() u32;

/// What a replaced file has to hand on, and whether it can be replaced at all.
const Identity = struct { links: u32, uid: u32, gid: u32 };

fn identity(file: std.Io.File) ?Identity {
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(file.handle, "", std.os.linux.AT.EMPTY_PATH, .{ .NLINK = true, .UID = true, .GID = true }, &st);
    if (std.os.linux.errno(rc) != .SUCCESS) return null;
    return .{ .links = st.nlink, .uid = st.uid, .gid = st.gid };
}

/// Copies the extended attributes (an access list is one) from `from` to `to`;
/// false when one could not be carried over.
fn copyAttributes(from: c_int, to: c_int) bool {
    var names: [4096]u8 = undefined;
    const length = flistxattr(from, &names, names.len);
    // No attributes here, or a filesystem that has none.
    if (length == 0) return true;
    if (length < 0) return std.c._errno().* == @backingInt(std.c.E.OPNOTSUPP);
    var value: [65536]u8 = undefined;
    var rest: []u8 = names[0..@intCast(length)];
    while (rest.len > 0) {
        const end = std.mem.indexOfScalar(u8, rest, 0) orelse return false;
        const name: [*:0]const u8 = rest[0..end :0].ptr;
        const size = fgetxattr(from, name, &value, value.len);
        if (size < 0) return false;
        // The security label is the system's to give a new file.
        if (!std.mem.startsWith(u8, rest[0..end], "security.") and fsetxattr(to, name, &value, @intCast(size), 0) != 0) return false;
        rest = rest[end + 1 ..];
    }
    return true;
}

/// Saves a person's document. Like `writeFileAtomic`, but nothing the file is
/// besides its content is lost: where a new file in its place would break a
/// hard link, change whose it is or drop an access list, the file itself is
/// rewritten, with a copy beside it until that has worked. `path` should
/// already be the real file, not a link to it.
pub fn saveDocument(path: []const u8, data: []const u8) !void {
    if (comptime !is_linux) return writeFileAtomic(path, data);
    const i = io();
    const old = std.Io.Dir.cwd().openFile(i, path, .{}) catch |e| switch (e) {
        error.FileNotFound => return writeFileAtomic(path, data),
        // Not readable: nothing to carry over can be seen.
        else => return writeFileAtomic(path, data),
    };
    defer old.close(i);
    const was = identity(old) orelse return writeFileAtomic(path, data);
    if (was.links <= 1 and was.uid == getuid()) replace: {
        const permissions = (old.stat(i) catch break :replace).permissions;
        // A folder that takes no new file (or a file that is a mount point) is no reason to give up while the
        // file itself can be written: it is rewritten in place. Nothing has been touched at this point.
        var atomic = std.Io.Dir.cwd().createFileAtomic(i, path, .{ .replace = true, .permissions = permissions }) catch |e| {
            if (inPlaceHelps(e)) return rewrite(path, data);
            return e;
        };
        defer atomic.deinit(i);
        try atomic.file.writeStreamingAll(i, data);
        // A group this account is not in cannot be given: rewrite instead.
        if (fchown(atomic.file.handle, std.math.maxInt(u32), was.gid) != 0) break :replace;
        if (!copyAttributes(old.handle, atomic.file.handle)) break :replace;
        atomic.file.setPermissions(i, permissions) catch {};
        // On the disk before the old file goes: a power cut then leaves the old text or the new, not nothing.
        atomic.file.sync(i) catch {};
        atomic.replace(i) catch |e| {
            if (inPlaceHelps(e)) return rewrite(path, data);
            return e;
        };
        return;
    }
    try rewrite(path, data);
}

/// Whether writing the file where it lies could work when a new file in its place could not.
fn inPlaceHelps(e: anyerror) bool {
    return switch (e) {
        error.AccessDenied, error.PermissionDenied, error.FileBusy, error.DeviceBusy => true,
        else => false,
    };
}

/// Writes over the file itself, keeping everything about it but its content.
/// The new content is first put beside it, and stays there if writing fails.
fn rewrite(path: []const u8, data: []const u8) !void {
    const i = io();
    var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    const spare = try std.fmt.bufPrint(&buf, "{s}.dkde-saving", .{path});
    // Where the folder takes no new file, the file itself may still be written.
    var kept = true;
    writePrivateFile(spare, data) catch |e| {
        // A full disk or a failing one would fail the same way on the file itself, after it was emptied.
        if (!inPlaceHelps(e) and e != error.ReadOnlyFileSystem) return e;
        kept = false;
    };
    {
        const file = try std.Io.Dir.cwd().openFile(i, path, .{ .mode = .write_only });
        defer file.close(i);
        try file.setLength(i, 0);
        try file.writeStreamingAll(i, data);
        file.sync(i) catch {};
    }
    if (kept) std.Io.Dir.cwd().deleteFile(i, spare) catch {};
}

/// Takes an exclusive lock on the file `path` (made if need be) and returns it; closing it lets go. Waits up
/// to `timeout_ms` for another program to finish, then gives up with null: a read-modify-write of a shared
/// file does not stop for ever behind a program that is stuck.
pub fn lockFile(path: []const u8, timeout_ms: u32) ?std.Io.File {
    const i = io();
    var waited: u32 = 0;
    while (true) {
        if (std.Io.Dir.cwd().createFile(i, path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true })) |f| return f else |e| {
            if (e != error.WouldBlock or waited >= timeout_ms) return null;
        }
        const ts: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&ts, null);
        waited += 10;
    }
}

test "a lock is held until it is closed" {
    if (!is_linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io(), &dir_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/lock", .{dir});
    const first = lockFile(path, 100) orelse return error.TestUnexpectedResult;
    try std.testing.expect(lockFile(path, 50) == null);
    first.close(io());
    const again = lockFile(path, 100) orelse return error.TestUnexpectedResult;
    again.close(io());
}

/// Whether `path` is a plain file (not a pipe, a device or a folder; a link is followed) of at most `max`
/// bytes. For a picture a program names: opening a pipe, or decoding a huge image, would stop the caller.
pub fn isPlainFileUnder(path: []const u8, max: u64) bool {
    const st = std.Io.Dir.cwd().statFile(io(), path, .{}) catch return false;
    return st.kind == .file and st.size <= max;
}

/// What asking about a path answered, within the time given.
pub const Probe = enum { exists, missing, unknown };

const ProbeShared = struct {
    /// 0 asking, 1 there, 2 not there.
    state: std.atomic.Value(u32) = .init(0),
    /// The asker and the helper each hold one; the last to let go frees it.
    refs: std.atomic.Value(u32) = .init(2),
    path: [:0]u8,

    fn release(self: *ProbeShared) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            std.heap.c_allocator.free(self.path);
            std.heap.c_allocator.destroy(self);
        }
    }
};

fn probeWork(shared: *ProbeShared) void {
    defer shared.release();
    const there = std.c.access(shared.path.ptr, std.c.F_OK) == 0;
    shared.state.store(if (there) 1 else 2, .release);
}

/// Whether `path` exists, giving up after `timeout_ms`: a path on a network share that does not answer
/// would otherwise hold the whole program, in a state it cannot be interrupted from. The question is asked
/// in another thread, which is left to finish on its own when the answer does not come.
pub fn probe(path: []const u8, timeout_ms: u32) Probe {
    if (comptime @import("builtin").os.tag == .windows) return if (exists(path)) .exists else .missing;
    const a = std.heap.c_allocator;
    const shared = a.create(ProbeShared) catch return if (exists(path)) .exists else .missing;
    shared.* = .{ .path = a.dupeSentinel(u8, path, 0) catch {
        a.destroy(shared);
        return if (exists(path)) .exists else .missing;
    } };
    const thread = std.Thread.spawn(.{}, probeWork, .{shared}) catch {
        shared.release();
        shared.release();
        return if (exists(path)) .exists else .missing;
    };
    thread.detach();
    var waited: u32 = 0;
    while (waited <= timeout_ms) : (waited += 2) {
        switch (shared.state.load(.acquire)) {
            1 => {
                shared.release();
                return .exists;
            },
            2 => {
                shared.release();
                return .missing;
            },
            else => {},
        }
        const ts: std.c.timespec = .{ .sec = 0, .nsec = 2 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&ts, null);
    }
    shared.release();
    return .unknown;
}

test "a path is probed within the time given" {
    try std.testing.expectEqual(Probe.exists, probe("/", 1000));
    try std.testing.expectEqual(Probe.missing, probe("/no/such/dkde/path", 1000));
}

/// What a file was like when it was read: to see, before it is written over,
/// whether something else has changed it since.
pub const Stamp = struct {
    mtime: i128,
    size: u64,

    pub fn eql(a: Stamp, b: Stamp) bool {
        return a.mtime == b.mtime and a.size == b.size;
    }
};

/// The stamp of the file at `path` (a link is followed), or null when it is not there.
pub fn stamp(path: []const u8) ?Stamp {
    const i = io();
    const f = std.Io.Dir.cwd().openFile(i, path, .{}) catch return null;
    defer f.close(i);
    const st = f.stat(i) catch return null;
    return .{ .mtime = st.mtime.nanoseconds, .size = st.size };
}

/// The file a settings file's path leads to: one kept elsewhere and linked into
/// place (as dotfile tools do) is written there, and stays a link.
pub fn linkTarget(path: []const u8, buf: *[std.fs.max_path_bytes]u8) []const u8 {
    if (comptime !is_linux) return path;
    const n = std.Io.Dir.cwd().realPathFile(io(), path, buf) catch return path;
    return buf[0..n];
}

test "saving a document keeps its links and its attributes" {
    if (!is_linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io(), &dir_buf)];
    try tmp.dir.writeFile(io(), .{ .sub_path = "doc", .data = "first" });
    try tmp.dir.hardLink("doc", tmp.dir, "other-name", io(), .{});
    const path = try std.fmt.allocPrint(gpa, "{s}/doc", .{dir});
    defer gpa.free(path);
    try saveDocument(path, "second");
    for ([_][]const u8{ "doc", "other-name" }) |name| {
        var read_buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("second", try tmp.dir.readFile(io(), name, &read_buf));
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io(), "doc.dkde-saving", .{}));

    // A single file is replaced, and keeps an attribute and its mode.
    try tmp.dir.writeFile(io(), .{ .sub_path = "one", .data = "a", .flags = .{ .permissions = .fromMode(0o640) } });
    const one = try std.fmt.allocPrint(gpa, "{s}/one", .{dir});
    defer gpa.free(one);
    {
        const file = try tmp.dir.openFile(io(), "one", .{});
        defer file.close(io());
        if (fsetxattr(file.handle, "user.dkde-test", "kept", 4, 0) != 0) return error.SkipZigTest;
    }
    try saveDocument(one, "b");
    const after = try tmp.dir.openFile(io(), "one", .{});
    defer after.close(io());
    var value: [16]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 4), fgetxattr(after.handle, "user.dkde-test", &value, value.len));
    try std.testing.expectEqual(@as(u32, 0o640), @as(u32, @intCast((try after.stat(io())).permissions.toMode() & 0o777)));

    // A linked settings file is written where it points, and stays a link.
    try tmp.dir.writeFile(io(), .{ .sub_path = "real.toml", .data = "x" });
    try tmp.dir.symLink(io(), "real.toml", "linked.toml", .{});
    const linked = try std.fmt.allocPrint(gpa, "{s}/linked.toml", .{dir});
    defer gpa.free(linked);
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expect(std.mem.endsWith(u8, linkTarget(linked, &target_buf), "/real.toml"));
}

test "a file in a folder that takes no new file is still saved" {
    if (!is_linux) return error.SkipZigTest;
    if (getuid() == 0) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io(), &dir_buf)];
    try tmp.dir.createDir(io(), "locked", .default_dir);
    try tmp.dir.writeFile(io(), .{ .sub_path = "locked/doc", .data = "old text that is longer" });
    const path = try std.fmt.allocPrint(gpa, "{s}/locked/doc", .{dir});
    defer gpa.free(path);
    const folder = try std.fmt.allocPrintSentinel(gpa, "{s}/locked", .{dir}, 0);
    defer gpa.free(folder);
    _ = std.c.chmod(folder, 0o500);
    defer _ = std.c.chmod(folder, 0o700);
    try saveDocument(path, "new");
    var read_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("new", try tmp.dir.readFile(io(), "locked/doc", &read_buf));
}

/// `writeFileAtomic` for a file only its owner may read, from the moment it
/// exists; an older copy that others could read is replaced by a private one.
pub fn writePrivateFile(path: []const u8, data: []const u8) !void {
    // Windows has no such modes; a profile's folder is its owner's already.
    if (comptime @import("builtin").os.tag == .windows) return writeFileAtomic(path, data);
    const i = io();
    var atomic = try std.Io.Dir.cwd().createFileAtomic(i, path, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer atomic.deinit(i);
    try atomic.file.writeStreamingAll(i, data);
    try atomic.replace(i);
}

/// `writeFileAtomic` that says whether it worked. For settings and remembered state: the file is replaced by
/// a rename, with no flush to the disk first, because that flush (what GLib's g_file_set_contents does) can
/// hold a program for many seconds on a busy disk while a person waits for Apply. A power cut can cost the
/// last change; it never leaves half a file.
pub fn tryWrite(path: []const u8, data: []const u8) bool {
    writeFileAtomic(path, data) catch return false;
    return true;
}

/// Creates `path` and any missing parents.
pub fn makePath(path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io(), path);
}

test "write, read and replace" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io(), ".", gpa);
    defer gpa.free(dir);
    const sub = try std.fmt.allocPrint(gpa, "{s}/a/b", .{dir});
    defer gpa.free(sub);
    try makePath(sub);
    const file = try std.fmt.allocPrint(gpa, "{s}/f.txt", .{sub});
    defer gpa.free(file);
    try std.testing.expect((try readFile(gpa, file, 100)) == null);
    try writeFileAtomic(file, "one");
    try writeFileAtomic(file, "two");
    const got = (try readFile(gpa, file, 100)).?;
    defer gpa.free(got);
    try std.testing.expectEqualStrings("two", got);

    // Replacing keeps the file's permissions.
    const f = try std.Io.Dir.cwd().openFile(io(), file, .{});
    try f.setPermissions(io(), .fromMode(0o750));
    f.close(io());
    try writeFileAtomic(file, "three");
    const st = try std.Io.Dir.cwd().statFile(io(), file, .{});
    try std.testing.expectEqual(@as(u32, 0o750), st.permissions.toMode() & 0o777);
    try std.testing.expect(exists(file));
}

test "a private file is its owner's alone, also when it was not" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io(), .{ .sub_path = "f", .data = "old", .flags = .{ .permissions = .fromMode(0o664) } });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io(), &buf)];
    const path = try std.fmt.allocPrint(gpa, "{s}/f", .{dir});
    defer gpa.free(path);
    try writePrivateFile(path, "secret");
    const st = try tmp.dir.statFile(io(), "f", .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
}

test "writing through a link changes what it leads to and keeps the link" {
    if (!is_linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io(), &buf)];
    try tmp.dir.writeFile(io(), .{ .sub_path = "kept-elsewhere", .data = "old" });
    try tmp.dir.symLink(io(), "kept-elsewhere", "in-place", .{});
    const path = try std.fmt.allocPrint(a, "{s}/in-place", .{dir});
    defer a.free(path);
    try writeFileAtomic(path, "new");
    var read_buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("new", try tmp.dir.readFile(io(), "kept-elsewhere", &read_buf));
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try tmp.dir.statFile(io(), "in-place", .{ .follow_symlinks = false })).kind);
}

test "a file's stamp changes when it is written" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(io(), &dir_buf)];
    var path_buf: [std.fs.max_path_bytes + 8]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/f", .{dir});
    try std.testing.expect(stamp(path) == null);
    try tmp.dir.writeFile(io(), .{ .sub_path = "f", .data = "one" });
    const first = stamp(path).?;
    try std.testing.expect(first.eql(stamp(path).?));
    try tmp.dir.writeFile(io(), .{ .sub_path = "f", .data = "longer" });
    try std.testing.expect(!first.eql(stamp(path).?));
}
