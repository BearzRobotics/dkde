// SPDX-License-Identifier: GPL-2.0-or-later
//! Copy and move jobs (SPEC.md 5.4): asynchronous, cancellable, with
//! progress and a prompt for name conflicts. Everything goes through GIO.
//!
//! A job is a stack of (source, destination) pairs. Directories are expanded
//! into their children as they are reached, so nothing is scanned up front
//! and the main loop never waits on a big tree. Large or remote files are
//! copied with `g_file_copy_async`, whose progress callback drives the
//! progress bar. Small local files are copied directly, as many as fit in a
//! few milliseconds per main-loop turn: one turn per file made 10 000 small
//! files take 40 s, mostly waiting for the main loop.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const pure = @import("pure.zig");

const log = std.log.scoped(.ops);

pub const Mode = enum { copy, move };

/// Deletes `file` and, when it is a folder, everything in it. A link is deleted
/// itself: what it points to is never entered. (`g_file_enumerate_children`
/// follows a link given as the folder, whatever its flags say.)
pub fn deleteTree(file: *gio.File) void {
    var failures: Failures = .{};
    deleteTreeNoting(file, &failures);
}

/// What could not be deleted: how many items, and the first reason.
pub const Failures = struct {
    count: u64 = 0,
    first: [400]u8 = undefined,
    first_len: usize = 0,

    pub fn note(self: *Failures, name: []const u8, why: []const u8) void {
        if (self.count == 0) {
            const text = std.fmt.bufPrint(&self.first, "{s}: {s}", .{ name[0..@min(name.len, 180)], why[0..@min(why.len, 200)] }) catch "";
            self.first_len = text.len;
        }
        self.count += 1;
    }

    pub fn reason(self: *const Failures) []const u8 {
        return self.first[0..self.first_len];
    }
};

/// `deleteTree` that keeps account of what stayed. A folder left only because
/// something in it did is not counted again.
pub fn deleteTreeNoting(file: *gio.File, failures: *Failures) void {
    // A local path is removed relative to open folders, so a folder swapped for a link while the tree is
    // being emptied is never followed (a name is not looked up twice).
    if (file.getPath()) |path| {
        defer glib.free(path);
        if (removeLocal(std.mem.span(path), failures)) return;
    }
    deleteTreeGio(file, failures);
}

// The layout of the entry `readdir` returns is the target's own (`std.c.dirent`, as the standard library reads it).
const dirent_name_offset = @offsetOf(std.c.dirent, "name");
extern fn openat(dirfd: c_int, path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn unlinkat(dirfd: c_int, path: [*:0]const u8, flags: c_int) c_int;
extern fn fdopendir(fd: c_int) ?*anyopaque;
extern fn readdir(dir: *anyopaque) ?[*]u8;
extern fn closedir(dir: *anyopaque) c_int;
extern fn close(fd: c_int) c_int;
extern fn strerror(code: c_int) [*:0]const u8;

// The numbers differ between processor families, so they come from the target's own flags.
const o_directory: c_int = @bitCast(std.posix.O{ .DIRECTORY = true });
const o_nofollow: c_int = @bitCast(std.posix.O{ .NOFOLLOW = true });
const o_cloexec: c_int = @bitCast(std.posix.O{ .CLOEXEC = true });
const at_removedir: c_int = 0x200;

fn errnoText() []const u8 {
    return std.mem.span(strerror(std.c._errno().*));
}

/// Removes `path` (a link itself, a folder with all it holds) through descriptors. False when the path
/// cannot be split into a folder and a name, so the caller does it the other way.
fn removeLocal(path: []const u8, failures: *Failures) bool {
    var buf: [4097]u8 = undefined;
    if (path.len == 0 or path.len >= buf.len or std.mem.eql(u8, path, "/")) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return false;
    const base = path[slash + 1 ..];
    if (base.len == 0 or base.len >= 256) return false;
    if (slash != 0) buf[slash] = 0;
    const parent: [:0]const u8 = if (slash == 0) "/" else buf[0..slash :0];
    const dirfd = openat(-100, parent.ptr, o_directory | o_cloexec | 0);
    if (dirfd < 0) return false;
    defer _ = close(dirfd);
    var name_buf: [256]u8 = undefined;
    @memcpy(name_buf[0..base.len], base);
    name_buf[base.len] = 0;
    removeAt(dirfd, @ptrCast(&name_buf), base, failures);
    return true;
}

fn removeAt(dirfd: c_int, name: [*:0]const u8, shown: []const u8, failures: *Failures) void {
    const before = failures.count;
    if (unlinkat(dirfd, name, 0) == 0) return;
    const first = std.c._errno().*;
    const e = std.posix.E;
    // A folder says EISDIR (Linux) or EPERM (other systems) to unlink; anything else is the answer.
    if (first != @backingInt(e.ISDIR) and first != @backingInt(e.PERM)) {
        if (first == @backingInt(e.NOENT)) return;
        return failures.note(shown, errnoText());
    }
    const fd = openat(dirfd, name, 0 | o_directory | o_nofollow | o_cloexec);
    if (fd < 0) {
        // EPERM from a file is the answer (immutable, append-only, a sticky folder), not the "not a folder" of the second try.
        if (first == @backingInt(e.PERM) and std.c._errno().* == @backingInt(e.NOTDIR)) return failures.note(shown, std.mem.span(strerror(first)));
        return failures.note(shown, errnoText());
    }
    // A mount point below the item (a drive, a share, a bind mount) is not the item's own content: it is left alone.
    if (differentDevice(dirfd, fd)) {
        _ = close(fd);
        return failures.note(shown, "another drive is mounted here, left as it is");
    }
    const dir = fdopendir(fd) orelse {
        _ = close(fd);
        return failures.note(shown, errnoText());
    };
    var names: std.ArrayList([:0]u8) = .empty;
    const a = std.heap.c_allocator;
    defer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    while (readdir(dir)) |entry| {
        const child = std.mem.span(@as([*:0]const u8, @ptrCast(entry + dirent_name_offset)));
        if (std.mem.eql(u8, child, ".") or std.mem.eql(u8, child, "..")) continue;
        const copy = a.dupeSentinel(u8, child, 0) catch continue;
        names.append(a, copy) catch a.free(copy);
    }
    for (names.items) |child| removeAt(fd, child.ptr, child, failures);
    _ = closedir(dir); // closes fd
    if (unlinkat(dirfd, name, at_removedir) != 0 and failures.count == before) failures.note(shown, errnoText());
}

/// Whether the two open folders are on different devices.
fn differentDevice(parent: c_int, child: c_int) bool {
    const linux = std.os.linux;
    var a: linux.Statx = undefined;
    var b: linux.Statx = undefined;
    const mask: linux.STATX = .{ .TYPE = true };
    if (linux.errno(linux.statx(parent, "", linux.AT.EMPTY_PATH, mask, &a)) != .SUCCESS) return false;
    if (linux.errno(linux.statx(child, "", linux.AT.EMPTY_PATH, mask, &b)) != .SUCCESS) return false;
    return a.dev_major != b.dev_major or a.dev_minor != b.dev_minor;
}

fn deleteTreeGio(file: *gio.File, failures: *Failures) void {
    const before = failures.count;
    if (file.queryFileType(.{ .nofollow_symlinks = true }, null) == .directory) {
        if (file.enumerateChildren("standard::name", .{ .nofollow_symlinks = true }, null, null)) |children| {
            defer children.as(gobject.Object).unref();
            while (children.nextFile(null, null)) |child| {
                defer child.as(gobject.Object).unref();
                const sub = file.getChild(child.getName());
                defer sub.as(gobject.Object).unref();
                deleteTreeGio(sub, failures);
            }
        }
    }
    var err: ?*glib.Error = null;
    if (file.delete(null, &err) == 0) {
        defer if (err) |e| e.free();
        if (failures.count != before) return;
        const name = file.getBasename();
        defer if (name) |n| glib.free(n);
        failures.note(if (name) |n| std.mem.span(n) else "?", std.mem.span(if (err) |e| e.f_message orelse "unknown error" else "unknown error"));
    }
}

/// Whether the filesystem holding `file` says it is a remote one.
fn onNetwork(file: *gio.File) bool {
    // A file reached through a gvfs backend (sftp, smb, ftp, MTP) is remote by being there: no question is put to
    // the server, which could wait on the window's thread (R6-FIL-007).
    if (file.isNative() == 0) return true;
    const info = file.queryFilesystemInfo("filesystem::remote", null, null) orelse return false;
    defer info.as(gobject.Object).unref();
    return info.getAttributeBoolean("filesystem::remote") != 0;
}

/// Which file a path leads to, however it is spelled. A final link counts as
/// itself. Null when there is nothing there or the place cannot say.
const Identity = struct { device: u32, inode: u64 };

fn identity(file: *gio.File) ?Identity {
    return identityOf(file, true);
}

/// The folder itself even where its name is a link to it.
fn identityOf(file: *gio.File, nofollow: bool) ?Identity {
    const info = file.queryInfo("unix::device,unix::inode", .{ .nofollow_symlinks = nofollow }, null, null) orelse return null;
    defer info.as(gobject.Object).unref();
    if (info.hasAttribute("unix::inode") == 0) return null;
    return .{ .device = info.getAttributeUint32("unix::device"), .inode = info.getAttributeUint64("unix::inode") };
}

/// Whether anything is at `f`, a link that points nowhere included (`queryExists` follows links, so a broken one
/// would count as free and be replaced without a question).
fn present(f: *gio.File) bool {
    return f.queryFileType(.{ .nofollow_symlinks = true }, null) != .unknown;
}

/// Whether two paths are one file: the same text, or the same entry reached
/// through a linked or twice-mounted folder.
fn sameFile(a: *gio.File, b: *gio.File) bool {
    if (a.equal(b) != 0) return true;
    const x = identity(a) orelse return false;
    const y = identity(b) orelse return false;
    if (x.device != y.device or x.inode != y.inode) return false;
    // Two names of one file (hard links) in different folders are two files to the user: the same
    // entry is reached by the same name in a folder that is the same folder.
    const name_a = a.getBasename() orelse return false;
    defer glib.free(name_a);
    const name_b = b.getBasename() orelse return false;
    defer glib.free(name_b);
    if (!std.mem.eql(u8, std.mem.span(name_a), std.mem.span(name_b))) return false;
    const parent_a = a.getParent() orelse return false;
    defer parent_a.as(gobject.Object).unref();
    const parent_b = b.getParent() orelse return false;
    defer parent_b.as(gobject.Object).unref();
    const pa = identityOf(parent_a, false) orelse return false;
    const pb = identityOf(parent_b, false) orelse return false;
    return pa.device == pb.device and pa.inode == pb.inode;
}

extern fn realpath(path: [*:0]const u8, resolved: ?[*]u8) ?[*:0]u8;
extern fn free(ptr: ?*anyopaque) void;

/// Whether `dst` is somewhere inside the folder `src`, by path or through links.
fn insideItself(src: *gio.File, dst: *gio.File) bool {
    if (dst.hasPrefix(src) != 0) return true;
    const parent = dst.getParent() orelse return false;
    defer parent.as(gobject.Object).unref();
    const path = parent.getPath() orelse return false;
    defer glib.free(path);
    const real = realpath(path, null) orelse return false;
    defer free(@ptrCast(real));
    var at: ?*gio.File = gio.File.newForPath(real);
    while (at) |folder| {
        defer folder.as(gobject.Object).unref();
        at = folder.getParent();
        if (sameFile(folder, src)) {
            if (at) |rest| rest.as(gobject.Object).unref();
            return true;
        }
    }
    return false;
}

extern fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;

/// `path` with its folder's links resolved and its own name kept.
fn inRealFolder(out: []u8, path: []const u8) ?[:0]u8 {
    const dir = std.fs.path.dirname(path) orelse return null;
    var z: [4096]u8 = undefined;
    const dirz = std.fmt.bufPrintSentinel(&z, "{s}", .{dir}, 0) catch return null;
    const real = realpath(dirz, null) orelse return null;
    defer free(@ptrCast(real));
    return std.fmt.bufPrintSentinel(out, "{s}/{s}", .{ std.mem.span(real), std.fs.path.basename(path) }, 0) catch null;
}

/// Whether `src` is a link that reaches its content through the entry `dst`. Putting it there would
/// replace the content with a link to itself.
fn linkLeadsTo(src: *gio.File, dst: *gio.File) bool {
    const from = src.getPath() orelse return false;
    defer glib.free(from);
    const to = dst.getPath() orelse return false;
    defer glib.free(to);
    var target_buf: [4096]u8 = undefined;
    const target = inRealFolder(&target_buf, std.mem.span(to)) orelse return false;
    var at_buf: [4096]u8 = undefined;
    var at = inRealFolder(&at_buf, std.mem.span(from)) orelse return false;
    var hops: u32 = 0;
    while (hops < 40) : (hops += 1) {
        var link: [4096]u8 = undefined;
        const n = readlink(at, &link, link.len);
        if (n <= 0 or n >= link.len) return false;
        const text = link[0..@intCast(n)];
        var join: [8192]u8 = undefined;
        const next = if (text[0] == '/') text else std.fmt.bufPrint(&join, "{s}/{s}", .{ std.fs.path.dirname(at) orelse return false, text }) catch return false;
        var next_buf: [4096]u8 = undefined;
        const real = inRealFolder(&next_buf, next) orelse return false;
        if (std.mem.eql(u8, real, target)) return true;
        at = std.fmt.bufPrintSentinel(&at_buf, "{s}", .{real}, 0) catch return false;
    }
    return false;
}

/// Gives each file its new name, all or nothing. Every file that changes name moves to a temporary one
/// first, so names that are passed along (1 to 2, 2 to 3) never collide. On failure everything goes back;
/// `left` then names whatever could not. `files` follow the renames.
pub fn renameAll(a: std.mem.Allocator, files: []*gio.File, old: []const []const u8, new: []const []const u8, why: *Failures, left: *Failures) bool {
    const state = a.alloc(enum { as_it_was, aside, renamed }, files.len) catch return false;
    defer a.free(state);
    @memset(state, .as_it_was);
    const Step = struct {
        fn to(al: std.mem.Allocator, file: **gio.File, name: []const u8, failures: *Failures, shown: []const u8) bool {
            const z = al.dupeSentinel(u8, name, 0) catch return false;
            defer al.free(z);
            var err: ?*glib.Error = null;
            const moved = file.*.setDisplayName(z, null, &err) orelse {
                failures.note(shown, if (err) |e| std.mem.span(e.f_message orelse "could not rename") else "could not rename");
                if (err) |e| e.free();
                return false;
            };
            file.*.as(gobject.Object).unref();
            file.* = moved;
            return true;
        }
    };
    var ok = true;
    for (files, 0..) |*file, i| {
        if (std.mem.eql(u8, old[i], new[i])) continue;
        var tmp_buf: [64]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tmp_buf, ".dkde-rename-{d}-{d}", .{ std.c.getpid(), i }) catch unreachable;
        ok = Step.to(a, file, tmp, why, old[i]);
        if (!ok) break;
        state[i] = .aside;
    }
    if (ok) for (files, 0..) |*file, i| {
        if (state[i] != .aside) continue;
        ok = Step.to(a, file, new[i], why, old[i]);
        if (!ok) break;
        state[i] = .renamed;
    };
    if (ok) return true;
    // Back again: first everything off the new names, then every temporary to its old name.
    for (files, 0..) |*file, i| {
        if (state[i] != .renamed) continue;
        var tmp_buf: [64]u8 = undefined;
        const tmp = std.fmt.bufPrint(&tmp_buf, ".dkde-rename-{d}-{d}", .{ std.c.getpid(), i }) catch unreachable;
        if (Step.to(a, file, tmp, left, new[i])) state[i] = .aside;
    }
    for (files, 0..) |*file, i| {
        if (state[i] != .aside) continue;
        var ignored: Failures = .{};
        if (Step.to(a, file, old[i], &ignored, old[i])) continue;
        const name = file.*.getBasename() orelse continue;
        defer glib.free(name);
        left.note(old[i], std.mem.span(name));
    }
    return false;
}

/// What the job reports to its window. All callbacks run on the main loop.
pub const Observer = struct {
    data: *anyopaque,
    /// Something changed; read `job.status()`. At most every `notify_us`.
    progress: *const fn (data: *anyopaque, job: *Job) void,
    /// Called once with the final numbers; the job frees itself right afterwards.
    finished: *const fn (data: *anyopaque, cancelled: bool, final: Status) void,
    /// Answers "this name is taken" and hears of failures. Null: the person is asked, and shown, in
    /// dialogs.
    ask: ?*const fn (data: *anyopaque, name: []const u8, clash: Clash) Answer = null,
    failed: ?*const fn (data: *anyopaque, text: []const u8) void = null,
};

const conflict = @import("conflict.zig");
/// What to do with an item whose destination exists.
pub const Answer = conflict.Answer;
pub const Clash = conflict.Clash;

pub const Phase = enum { counting, working };

/// Where a job is, for a progress display.
pub const Status = struct {
    mode: Mode,
    phase: Phase,
    /// Files (not folders) handled so far, and in all (0: not known, e.g. a
    /// remote source, which is not counted first).
    files_done: u64,
    files_total: u64,
    /// Items that could not be copied or moved, and ones the person had skipped.
    failed: u64 = 0,
    skipped: u64 = 0,
    /// A move had to copy (another drive): it cannot be undone.
    by_copy: bool = false,
    bytes_done: u64,
    bytes_total: u64,
    /// Microseconds since the job started copying (after counting).
    elapsed_us: i64,
};

/// Between two progress notices, so a fast job does not redraw constantly.
const notify_us = 100_000;

const Item = struct {
    src: *gio.File,
    dst: *gio.File,
    /// Inside a folder that is being merged: folders below it merge without asking again.
    merging: bool = false,
};

/// Takes out of a selection whatever is inside another file in it (search
/// results list a folder and the files found in it side by side). Acting on both
/// would move the inner one out first, or fail on it once its folder had gone.
/// The files taken out are released.
pub fn dropNested(a: std.mem.Allocator, files: *std.ArrayList(*gio.File)) !void {
    var chosen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var keys = chosen.keyIterator();
        while (keys.next()) |k| a.free(k.*);
        chosen.deinit(a);
    }
    for (files.items) |f| {
        const uri = f.getUri();
        defer glib.free(uri);
        const got = try chosen.getOrPut(a, std.mem.span(uri));
        if (!got.found_existing) got.key_ptr.* = try a.dupe(u8, std.mem.span(uri));
    }
    var kept: usize = 0;
    for (files.items) |f| {
        var inside = false;
        var up = f.getParent();
        while (up) |parent| {
            const uri = parent.getUri();
            if (chosen.contains(std.mem.span(uri))) inside = true;
            glib.free(uri);
            up = if (inside) null else parent.getParent();
            parent.as(gobject.Object).unref();
        }
        if (inside) {
            f.as(gobject.Object).unref();
        } else {
            files.items[kept] = f;
            kept += 1;
        }
    }
    files.shrinkRetainingCapacity(kept);
}

test "a selection holding a folder and something inside it is the folder" {
    const a = std.testing.allocator;
    var files: std.ArrayList(*gio.File) = .empty;
    defer {
        for (files.items) |f| f.as(gobject.Object).unref();
        files.deinit(a);
    }
    for ([_][*:0]const u8{ "/s/photos/deep/one.jpg", "/s/photos", "/s/photos-2/two.jpg", "/s/photos/one.jpg", "/s/note" }) |path| try files.append(a, gio.File.newForPath(path));
    try dropNested(a, &files);
    try std.testing.expectEqual(@as(usize, 3), files.items.len);
    for (files.items, [_][]const u8{ "/s/photos", "/s/photos-2/two.jpg", "/s/note" }) |f, want| {
        const path = f.getPath().?;
        defer glib.free(path);
        try std.testing.expectEqualStrings(want, std.mem.span(path));
    }
}

pub const Job = struct {
    allocator: std.mem.Allocator,
    mode: Mode,
    /// Null once the window has gone (`detach`).
    observer: ?Observer,
    parent: ?*gtk.Window,
    cancellable: *gio.Cancellable,
    stack: std.ArrayList(Item) = .empty,
    /// Where this job has put files: a second source of the same name must not replace the first.
    written: std.StringHashMapUnmanaged(void) = .empty,
    /// Folders this job made: each gets its source's permissions and times once it has been filled.
    made_dirs: std.ArrayList(Item) = .empty,
    /// Source directories to remove once their contents have moved.
    leftover_dirs: std.ArrayList(*gio.File) = .empty,
    /// The answer given for every clash of a kind, when one was.
    remembered: std.EnumArray(Clash, ?conflict.Action) = .initFill(null),
    done: usize = 0,
    failed: u64 = 0,
    skipped: u64 = 0,
    /// The first failures, a line each, for the one report at the end.
    problems: std.ArrayList(u8) = .empty,
    /// The window is gone: nothing is shown any more.
    detached: bool = false,
    current: ?Item = null,
    /// The current item is a small local file, copied without going async.
    current_small: bool = false,
    /// Set while onIdle runs several steps in one main-loop turn.
    batching: bool = false,
    /// A step asked for the next one while batching.
    more: bool = false,
    /// A step ended the job while batching (the value: cancelled or not);
    /// onIdle finishes it once the batch loop has stopped using the job.
    ended: ?bool = null,

    phase: Phase = .working,
    /// The files were counted before the work began, so what a rename moves is counted as done.
    counted: bool = false,
    by_copy: bool = false,
    /// Sources still to count (local jobs count files and bytes first, so
    /// progress can say how much is left).
    count_stack: std.ArrayList(*gio.File) = .empty,
    files_done: u64 = 0,
    files_total: u64 = 0,
    bytes_done: u64 = 0,
    bytes_total: u64 = 0,
    /// Size of the file being copied, and how much of it is done.
    current_size: u64 = 0,
    current_bytes: u64 = 0,
    current_is_file: bool = false,
    /// Something in the job is on a network (a FUSE or NFS mount too), where a
    /// copy made on the main loop could stall the window.
    network: bool = false,
    started_us: i64 = 0,
    last_notice_us: i64 = 0,

    /// Starts a job copying or moving `sources` into the directory `dest_dir`.
    pub fn start(
        allocator: std.mem.Allocator,
        mode: Mode,
        sources: []const *gio.File,
        dest_dir: *gio.File,
        parent: ?*gtk.Window,
        observer: Observer,
    ) !*Job {
        const job = try allocator.create(Job);
        job.* = .{
            .allocator = allocator,
            .mode = mode,
            .observer = observer,
            .parent = parent,
            .cancellable = gio.Cancellable.new(),
        };
        errdefer job.destroy();

        const local = dest_dir.isNative() != 0;
        job.network = onNetwork(dest_dir);
        for (sources) |src| {
            if (job.network) break;
            job.network = onNetwork(src);
        }
        var all_local = local and !job.network;
        // Reverse so the first source is processed first (LIFO stack).
        var i = sources.len;
        while (i > 0) {
            i -= 1;
            const src = sources[i];
            const name = src.getBasename() orelse continue;
            defer glib.free(name);
            const dst = dest_dir.getChild(name);
            // A move within one disk is a rename: do it now, it is instant
            // and leaves nothing to count or copy.
            if (mode == .move and local and src.isNative() != 0 and src.equal(dst) == 0 and
                !present(dst) and src.move(dst, .{ .no_fallback_for_move = true, .nofollow_symlinks = true }, null, null, null, null) != 0)
            {
                job.remember(dst);
                dst.as(gobject.Object).unref();
                job.files_done += 1;
                job.files_total += 1;
                continue;
            }
            if (src.isNative() == 0) all_local = false;
            try job.stack.append(allocator, .{ .src = @ptrCast(src.as(gobject.Object).ref()), .dst = dst });
        }
        // Count first when everything is local; a server would make the
        // count as slow as the copy.
        if (all_local and job.stack.items.len > 0) {
            job.phase = .counting;
            job.counted = true;
            for (job.stack.items) |item| try job.count_stack.append(allocator, @ptrCast(item.src.as(gobject.Object).ref()));
        } else job.started_us = glib.getMonotonicTime();
        job.schedule();
        return job;
    }

    pub fn status(self: *const Job) Status {
        return .{
            .mode = self.mode,
            .phase = self.phase,
            .by_copy = self.by_copy,
            .files_done = self.files_done,
            .files_total = self.files_total,
            .failed = self.failed,
            .skipped = self.skipped,
            .bytes_done = self.bytes_done + self.current_bytes,
            .bytes_total = self.bytes_total,
            .elapsed_us = if (self.started_us == 0) 0 else glib.getMonotonicTime() - self.started_us,
        };
    }

    /// The window is going: keep working, but report to no one.
    pub fn detach(self: *Job) void {
        self.observer = null;
        self.parent = null;
        self.detached = true;
    }

    fn notify(self: *Job, force: bool) void {
        const now = glib.getMonotonicTime();
        if (!force and now - self.last_notice_us < notify_us) return;
        self.last_notice_us = now;
        if (self.observer) |o| o.progress(o.data, self);
    }

    /// Counts one source: a file adds itself, a folder its files (folders
    /// below it are counted in later steps).
    fn countStep(self: *Job) void {
        const file = self.count_stack.pop() orelse {
            self.phase = .working;
            self.started_us = glib.getMonotonicTime();
            self.notify(true);
            return self.schedule();
        };
        defer file.as(gobject.Object).unref();
        const info = file.queryInfo("standard::type,standard::size", .{ .nofollow_symlinks = true }, self.cancellable, null);
        if (info) |fi| {
            defer fi.as(gobject.Object).unref();
            if (fi.getFileType() == .directory) {
                if (file.enumerateChildren("standard::name,standard::type,standard::size", .{ .nofollow_symlinks = true }, self.cancellable, null)) |children| {
                    defer children.as(gobject.Object).unref();
                    while (children.nextFile(self.cancellable, null)) |child| {
                        defer child.as(gobject.Object).unref();
                        if (child.getFileType() == .directory) {
                            self.count_stack.append(self.allocator, file.getChild(child.getName())) catch {};
                        } else {
                            self.files_total += 1;
                            self.bytes_total += @intCast(@max(child.getSize(), 0));
                        }
                    }
                }
            } else {
                self.files_total += 1;
                self.bytes_total += @intCast(@max(fi.getSize(), 0));
            }
        }
        self.notify(false);
        self.schedule();
    }

    pub fn cancel(self: *Job) void {
        self.cancellable.cancel();
    }

    fn destroy(self: *Job) void {
        for (self.count_stack.items) |f| f.as(gobject.Object).unref();
        self.count_stack.deinit(self.allocator);
        for (self.stack.items) |item| releaseItem(item);
        self.stack.deinit(self.allocator);
        var names = self.written.keyIterator();
        while (names.next()) |k| self.allocator.free(k.*);
        self.written.deinit(self.allocator);
        for (self.made_dirs.items) |item| releaseItem(item);
        self.made_dirs.deinit(self.allocator);
        for (self.leftover_dirs.items) |d| d.as(gobject.Object).unref();
        self.leftover_dirs.deinit(self.allocator);
        if (self.current) |item| releaseItem(item);
        self.problems.deinit(self.allocator);
        self.cancellable.as(gobject.Object).unref();
        self.allocator.destroy(self);
    }

    fn releaseItem(item: Item) void {
        item.src.as(gobject.Object).unref();
        item.dst.as(gobject.Object).unref();
    }

    fn finish(self: *Job, cancelled: bool) void {
        if (self.batching) {
            self.ended = cancelled;
            return;
        }
        // Also after a cancel: what was made is not left with the temporary permissions.
        self.giveAttributes();
        const observer = self.observer;
        const final = self.status();
        // One report for everything that failed; a test listens for itself.
        if (self.failed > 0 and !self.detached and (observer == null or observer.?.failed == null)) self.reportProblems();
        self.destroy();
        if (observer) |o| o.finished(o.data, cancelled, final);
    }

    /// Runs the next step from the main loop, so the UI stays responsive.
    fn schedule(self: *Job) void {
        if (self.batching) {
            self.more = true;
            return;
        }
        _ = glib.idleAdd(onIdle, self);
    }

    /// How long one main-loop turn may spend on quick steps, in microseconds.
    const batch_budget_us = 8000;
    /// Files below this size, on local disks, are copied without going async.
    const small_file = 4 << 20;

    fn onIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Job = @ptrCast(@alignCast(data.?));
        // Run steps until one goes async (a big file, a question) or the
        // time budget is spent, then let the main loop draw and handle input.
        const deadline = glib.getMonotonicTime() + batch_budget_us;
        self.batching = true;
        while (true) {
            self.more = false;
            self.step();
            if (self.ended != null or !self.more) break;
            if (glib.getMonotonicTime() >= deadline) break;
        }
        self.batching = false;
        if (self.ended) |cancelled| {
            self.ended = null;
            self.finish(cancelled);
        } else if (self.more) self.schedule();
        return 0; // one-shot
    }

    fn step(self: *Job) void {
        if (self.cancellable.isCancelled() != 0) return self.finish(true);
        if (self.phase == .counting) return self.countStep();

        const item = self.stack.pop() orelse return self.finishMoves();
        self.current = item;
        self.current_is_file = false;
        self.current_size = 0;
        self.current_bytes = 0;
        self.notify(false);

        // Pasting where the files already are: a copy makes a "(copy)"
        // duplicate like other file managers, a move has nothing to do.
        // This must come before any question: "Replace" on one file under two
        // names would copy it onto itself, and a move would then delete it.
        if (sameFile(item.src, item.dst)) {
            if (self.mode == .move) return self.advance();
            return self.keepBoth(item);
        }
        self.process(item);
    }

    /// Copies or moves one item whose destination is decided.
    fn process(self: *Job, item: Item) void {
        // A move on the same filesystem is a rename: instant, even for trees.
        const info = item.src.queryInfo("standard::type,standard::size", .{ .nofollow_symlinks = true }, self.cancellable, null) orelse
            return self.fail(item, "cannot read the source");
        defer info.as(gobject.Object).unref();
        self.current_is_file = info.getFileType() != .directory;
        self.current_size = @intCast(@max(info.getSize(), 0));

        if (present(item.dst)) {
            // A second source of a name this job has already written.
            if (self.current_is_file and self.wrote(item.dst)) return self.keepBoth(item);
            const clash = self.clashOf(item);
            if (clash != .folder or !item.merging) {
                if (self.remembered.get(clash)) |action| return self.apply(item, clash, .{ .action = action });
                return self.askConflict(item, clash);
            }
        }
        self.transfer(item, info, false);
    }

    fn clashOf(self: *Job, item: Item) Clash {
        // A link to a folder is not a folder: merging into it would write somewhere else.
        const folder_there = item.dst.queryFileType(.{ .nofollow_symlinks = true }, null) == .directory;
        if (self.current_is_file) return if (folder_there) .mismatch else .file;
        return if (folder_there) .folder else .mismatch;
    }

    /// Moves, merges or copies the current item; `overwrite` once "Replace" was chosen.
    fn transfer(self: *Job, item: Item, info: *gio.FileInfo, overwrite: bool) void {
        if (self.mode == .move and !overwrite and self.tryRename(item)) {
            // A folder moved whole: its files were counted at the start and now count as done.
            if (!self.current_is_file and self.counted) self.countMoved(item.dst);
            return self.advance();
        }

        if (info.getFileType() == .directory) {
            // Copying a folder into itself would never end.
            if (insideItself(item.src, item.dst)) return self.fail(item, "cannot copy or move a folder into itself");
            self.expandDirectory(item) catch |err| return self.fail(item, if (err == error.NotAFolderThere)
                "a file or a link of this name is in the way, so the folder was left out"
            else
                @errorName(err));
            return self.advance();
        }
        self.current_small = !self.network and info.getFileType() == .regular and info.getSize() < small_file and
            item.src.isNative() != 0 and item.dst.isNative() != 0;
        self.copyFile(item, overwrite);
    }

    /// Moves `item.current` off the slot and queues the next step.
    fn advance(self: *Job) void {
        if (self.current) |item| {
            if (self.current_is_file) self.remember(item.dst);
            releaseItem(item);
        }
        self.current = null;
        self.done += 1;
        if (self.current_is_file) {
            self.files_done += 1;
            self.bytes_done += self.current_size;
        }
        self.current_is_file = false;
        self.current_size = 0;
        self.current_bytes = 0;
        self.schedule();
    }

    /// A rename only: without no_fallback_for_move, GIO would copy and delete
    /// a whole tree here, blocking the window, when the rename is not possible.
    fn tryRename(self: *Job, item: Item) bool {
        _ = self;
        return item.src.move(item.dst, .{ .no_fallback_for_move = true, .nofollow_symlinks = true }, null, null, null, null) != 0;
    }

    /// Adds the files below the folder `root` (moved in one rename) to what is done.
    fn countMoved(self: *Job, root: *gio.File) void {
        var pending: std.ArrayList(*gio.File) = .empty;
        defer {
            for (pending.items) |f| f.as(gobject.Object).unref();
            pending.deinit(self.allocator);
        }
        pending.append(self.allocator, @ptrCast(root.as(gobject.Object).ref())) catch return;
        while (pending.pop()) |dir| {
            defer dir.as(gobject.Object).unref();
            const children = dir.enumerateChildren("standard::name,standard::type,standard::size", .{ .nofollow_symlinks = true }, null, null) orelse continue;
            defer children.as(gobject.Object).unref();
            while (children.nextFile(null, null)) |child| {
                defer child.as(gobject.Object).unref();
                if (child.getFileType() == .directory) {
                    pending.append(self.allocator, dir.getChild(child.getName())) catch {};
                } else {
                    self.files_done += 1;
                    self.bytes_done += @intCast(@max(child.getSize(), 0));
                }
            }
        }
    }

    fn expandDirectory(self: *Job, item: Item) !void {
        var err: ?*glib.Error = null;
        var merged = false;
        if (item.dst.makeDirectory(null, &err) == 0) {
            // Merging into an existing directory is fine; its permissions stay as they are.
            const exists = if (err) |e| e.matches(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.exists)) != 0 else false;
            if (err) |e| e.free();
            if (!exists) return error.MakeDirectoryFailed;
            // Only a real folder: a link of that name, even to a folder, would
            // send what is copied somewhere else, and "Replace" would overwrite there.
            if (item.dst.queryFileType(.{ .nofollow_symlinks = true }, null) != .directory) return error.NotAFolderThere;
            merged = true;
        } else {
            // Private while it is filled: the source may be a private folder.
            _ = item.dst.setAttributeUint32("unix::mode", 0o700, .{ .nofollow_symlinks = true }, null, null);
            try self.made_dirs.append(self.allocator, .{ .src = @ptrCast(item.src.as(gobject.Object).ref()), .dst = @ptrCast(item.dst.as(gobject.Object).ref()) });
        }

        const children = item.src.enumerateChildren("standard::name", .{ .nofollow_symlinks = true }, self.cancellable, null) orelse
            return error.ListFailed;
        defer children.as(gobject.Object).unref();
        while (true) {
            var listing: ?*glib.Error = null;
            const child = children.nextFile(self.cancellable, &listing) orelse {
                // The end of the list, unless it is a failure: then the folder was not all seen, and a
                // move must not go on to remove it.
                const failed = listing orelse break;
                failed.free();
                return error.ListFailed;
            };
            defer child.as(gobject.Object).unref();
            const name = child.getName();
            try self.stack.append(self.allocator, .{
                .src = item.src.getChild(name),
                .dst = item.dst.getChild(name),
                .merging = merged,
            });
        }
        if (self.mode == .move) {
            self.by_copy = true;
            try self.leftover_dirs.append(self.allocator, @ptrCast(item.src.as(gobject.Object).ref()));
        }
    }

    fn remember(self: *Job, dst: *gio.File) void {
        const uri = dst.getUri();
        defer glib.free(uri);
        const key = self.allocator.dupe(u8, std.mem.span(uri)) catch return;
        const gop = self.written.getOrPut(self.allocator, key) catch return self.allocator.free(key);
        if (gop.found_existing) self.allocator.free(key);
    }

    fn wrote(self: *Job, dst: *gio.File) bool {
        const uri = dst.getUri();
        defer glib.free(uri);
        return self.written.contains(std.mem.span(uri));
    }

    fn copyFile(self: *Job, item: Item, overwrite: bool) void {
        if (self.wrote(item.dst)) return self.keepBoth(item);
        if (overwrite and linkLeadsTo(item.src, item.dst))
            return self.fail(item, "this link points at the file it would replace, so the file was left alone");
        if (self.current_small) {
            var err: ?*glib.Error = null;
            if (item.src.copy(item.dst, .{ .overwrite = overwrite, .nofollow_symlinks = true, .all_metadata = self.mode == .move }, self.cancellable, null, null, &err) == 0) {
                defer if (err) |e| e.free();
                const cancelled = if (err) |e| e.matches(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.cancelled)) != 0 else false;
                if (cancelled) return self.finish(true);
                return self.fail(item, std.mem.span(if (err) |e| e.f_message orelse "unknown error" else "unknown error"));
            }
            if (self.mode == .move and !self.removeSource(item)) return;
            return self.advance();
        }
        item.src.copyAsync(
            item.dst,
            .{ .overwrite = overwrite, .nofollow_symlinks = true, .all_metadata = self.mode == .move },
            glib.PRIORITY_DEFAULT,
            self.cancellable,
            onProgress,
            self,
            onCopied,
            self,
        );
    }

    fn onProgress(current: i64, _: i64, data: ?*anyopaque) callconv(.c) void {
        const self: *Job = @ptrCast(@alignCast(data.?));
        self.current_bytes = @intCast(@max(current, 0));
        self.notify(false);
    }

    fn onCopied(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Job = @ptrCast(@alignCast(data.?));
        const item = self.current.?;
        var err: ?*glib.Error = null;
        if (item.src.copyFinish(result, &err) == 0) {
            const cancelled = if (err) |e| e.matches(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.cancelled)) != 0 else false;
            if (cancelled) {
                if (err) |e| e.free();
                return self.finish(true);
            }
            const message = if (err) |e| e.f_message orelse "unknown error" else "unknown error";
            self.fail(item, std.mem.span(message));
            if (err) |e| e.free();
            return;
        }
        // A move across filesystems is a copy followed by deleting the source.
        if (self.mode == .move and !self.removeSource(item)) return;
        self.advance();
    }

    /// Takes the original away after a move that had to copy. When it cannot
    /// go (its folder is read-only, say), the item is reported, not counted as
    /// moved, and the job goes on; false then means that is already done.
    fn removeSource(self: *Job, item: Item) bool {
        self.by_copy = true;
        var err: ?*glib.Error = null;
        if (item.src.delete(null, &err) != 0) return true;
        defer if (err) |e| e.free();
        var buf: [512]u8 = undefined;
        const why = std.fmt.bufPrint(&buf, "copied, but the original could not be removed: {s}", .{
            std.mem.span(if (err) |e| e.f_message orelse "unknown error" else "unknown error"),
        }) catch "copied, but the original could not be removed";
        self.fail(item, why);
        return false;
    }

    /// How many failures the report at the end names.
    const named_problems = 12;

    fn reportProblems(self: *Job) void {
        var buf: [4096]u8 = undefined;
        const more = self.failed -| named_problems;
        var tail: [64]u8 = undefined;
        const rest = if (more > 0) std.fmt.bufPrint(&tail, "\u{2026} and {d} more", .{more}) catch "" else "";
        const list = self.problems.items[0..@min(self.problems.items.len, buf.len - rest.len - 1)];
        const text = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ list, rest }, 0) catch return;
        var title: [96]u8 = undefined;
        const what: [:0]const u8 = if (self.failed == 1)
            common.tr("One item could not be copied or moved")
        else
            std.fmt.bufPrintSentinel(&title, "{d} items could not be copied or moved", .{self.failed}, 0) catch common.tr("Could not finish copying or moving");
        common.dialogs.showError(self.parent, what, text);
    }

    /// An item left as it was by choice.
    fn skip(self: *Job) void {
        self.skipped += 1;
        self.leaveBehind();
    }

    /// Goes on without counting the current item as done.
    fn leaveBehind(self: *Job) void {
        // Its size still counts toward how far along the job is.
        if (self.current_is_file) self.bytes_done += self.current_size;
        self.current_is_file = false;
        self.advance();
    }

    /// Notes the error and carries on with the rest of the job.
    fn fail(self: *Job, item: Item, why: []const u8) void {
        const name = item.src.getBasename();
        defer if (name) |n| glib.free(n);
        var buf: [768]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "{s}: {s}", .{ if (name) |n| std.mem.span(n) else "?", why }, 0) catch "operation failed";
        log.warn("{s}", .{text});
        self.failed += 1;
        if (self.failed <= named_problems) self.problems.print(self.allocator, "{s}\n", .{text}) catch {};
        if (self.observer) |o| if (o.failed) |tell| tell(o.data, text);
        self.leaveBehind();
    }

    /// Deepest first, so that a folder made read-only does not stop its own contents.
    fn giveAttributes(self: *Job) void {
        while (self.made_dirs.pop()) |item| {
            defer releaseItem(item);
            _ = item.src.copyAttributes(item.dst, .{ .nofollow_symlinks = true, .all_metadata = self.mode == .move }, null, null);
        }
    }

    fn finishMoves(self: *Job) void {
        // While the sources are still there to read from.
        self.giveAttributes();
        // Children have moved; empty source directories can go, deepest first.
        var i = self.leftover_dirs.items.len;
        while (i > 0) {
            i -= 1;
            _ = self.leftover_dirs.items[i].delete(null, null);
        }
        self.finish(false);
    }

    // ---- conflicts -------------------------------------------------------

    fn askConflict(self: *Job, item: Item, clash: Clash) void {
        if (self.observer) |o| if (o.ask) |ask| {
            const name = item.dst.getBasename() orelse return self.advance();
            defer glib.free(name);
            return self.apply(item, clash, ask(o.data, std.mem.span(name), clash));
        };
        conflict.ask(self.parent, item.src, item.dst, clash, self, onAnswer);
    }

    fn onAnswer(data: *anyopaque, answer: Answer) void {
        const self: *Job = @ptrCast(@alignCast(data));
        const item = self.current.?;
        if (self.cancellable.isCancelled() != 0) return self.finish(true);
        self.apply(item, self.clashOf(item), answer);
    }

    fn apply(self: *Job, item: Item, clash: Clash, answer: Answer) void {
        if (answer.all and answer.action != .rename) self.remembered.set(clash, answer.action);
        switch (answer.action) {
            .cancel => self.finish(true),
            .skip => self.skip(),
            .keep_both => self.keepBoth(item),
            .rename => self.renameTo(item, answer.name),
            .replace => {
                if (clash == .mismatch) return self.fail(item, "a file, a link or a folder of this name is in the way");
                const info = item.src.queryInfo("standard::type,standard::size", .{ .nofollow_symlinks = true }, self.cancellable, null) orelse
                    return self.fail(item, "cannot read the source");
                defer info.as(gobject.Object).unref();
                self.transfer(item, info, clash == .file);
            },
        }
    }

    /// Carries on with `name` in place of the taken one; a name that is taken too asks again.
    fn renameTo(self: *Job, item: Item, name: []const u8) void {
        if (!conflict.isName(name)) return self.fail(item, "that is not a file name");
        const parent = item.dst.getParent() orelse return self.fail(item, "the destination has no folder");
        defer parent.as(gobject.Object).unref();
        const namez = self.allocator.dupeSentinel(u8, name, 0) catch return self.fail(item, "out of memory");
        defer self.allocator.free(namez);
        const dst = parent.getChild(namez);
        item.dst.as(gobject.Object).unref();
        self.current = .{ .src = item.src, .dst = dst };
        if (sameFile(item.src, dst)) return self.keepBoth(self.current.?);
        self.process(self.current.?);
    }

    fn keepBoth(self: *Job, item: Item) void {
        const parent = item.dst.getParent() orelse return self.fail(item, "the destination has no folder");
        defer parent.as(gobject.Object).unref();
        const base = item.dst.getBasename() orelse return self.fail(item, "the destination has no name");
        defer glib.free(base);

        var n: u32 = 1;
        while (n < 1000) : (n += 1) {
            const candidate = pure.copyName(self.allocator, std.mem.span(base), n) catch return self.fail(item, "out of memory");
            defer self.allocator.free(candidate);
            const candidatez = self.allocator.dupeSentinel(u8, candidate, 0) catch return self.fail(item, "out of memory");
            defer self.allocator.free(candidatez);
            const dst = parent.getChild(candidatez);
            if (!present(dst)) {
                item.dst.as(gobject.Object).unref();
                self.current = .{ .src = item.src, .dst = dst };
                // Through process, so a folder is copied as a folder.
                return self.process(self.current.?);
            }
            dst.as(gobject.Object).unref();
        }
        self.fail(item, "no free name was found for a copy");
    }
};

const TestRun = struct {
    loop: *glib.MainLoop,
    cancelled: bool = false,
    final: ?Status = null,

    fn progress(_: *anyopaque, _: *Job) void {}

    fn finished(data: *anyopaque, cancelled: bool, final: Status) void {
        const self: *TestRun = @ptrCast(@alignCast(data));
        self.cancelled = cancelled;
        self.final = final;
        self.loop.quit();
    }
};

/// For tests that paste onto folders that are there: merge them; any other question is a mistake.
fn mergeFolders(_: *anyopaque, _: []const u8, clash: Clash) Answer {
    return .{ .action = if (clash == .folder) .replace else .cancel };
}

fn runJobStatus(mode: Mode, sources: []const *gio.File, dest: *gio.File) !Status {
    var run: TestRun = .{ .loop = glib.MainLoop.new(null, 0) };
    defer run.loop.unref();
    _ = try Job.start(std.testing.allocator, mode, sources, dest, null, .{
        .data = &run,
        .progress = TestRun.progress,
        .finished = TestRun.finished,
        .ask = mergeFolders,
    });
    run.loop.run();
    try std.testing.expect(!run.cancelled);
    return run.final.?;
}

/// Runs a job to its end, and fails if it was cancelled. What it did is for
/// the caller to check in the files; failures of single items do not cancel.
fn runJob(mode: Mode, sources: []const *gio.File, dest: *gio.File) !void {
    _ = try runJobStatus(mode, sources, dest);
}

fn writeFile(dir: []const u8, name: []const u8, content: []const u8) !void {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ dir, name }, 0);
    defer std.testing.allocator.free(path);
    if (glib.fileSetContents(path, content.ptr, @intCast(content.len), null) == 0) return error.WriteFailed;
}

fn readFile(dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ dir, name }, 0);
    defer std.testing.allocator.free(path);
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(path, &contents, &length, null) == 0) return error.ReadFailed;
    defer glib.free(contents);
    return std.testing.allocator.dupe(u8, contents[0..length]);
}

const skip: Answer = .{ .action = .skip };
const skip_all: Answer = .{ .action = .skip, .all = true };
const replace: Answer = .{ .action = .replace };
const replace_all: Answer = .{ .action = .replace, .all = true };

/// A job whose questions get `answer`, run to its end.
const Answered = struct {
    run: TestRun,
    answer: Answer,
    asked: u32 = 0,
    failures: u32 = 0,
    /// Folders that are there are merged, and `answer` is for the rest.
    merge: bool = false,

    fn onAsk(data: *anyopaque, _: []const u8, clash: Clash) Answer {
        const run: *TestRun = @ptrCast(@alignCast(data));
        const self: *Answered = @fieldParentPtr("run", run);
        if (self.merge and clash == .folder) return replace;
        self.asked += 1;
        return self.answer;
    }

    fn onFailed(data: *anyopaque, _: []const u8) void {
        const run: *TestRun = @ptrCast(@alignCast(data));
        const self: *Answered = @fieldParentPtr("run", run);
        self.failures += 1;
    }

    fn go(mode: Mode, base: []const u8, sources: []const []const u8, dest: []const u8, answer: Answer) !Answered {
        return goWith(mode, base, sources, dest, answer, false);
    }

    fn goWith(mode: Mode, base: []const u8, sources: []const []const u8, dest: []const u8, answer: Answer, merge: bool) !Answered {
        var self: Answered = .{ .run = .{ .loop = glib.MainLoop.new(null, 0) }, .answer = answer, .merge = merge };
        defer self.run.loop.unref();
        var files: [4]*gio.File = undefined;
        for (sources, 0..) |name, i| files[i] = try fileAt(base, name);
        defer for (files[0..sources.len]) |f| f.as(gobject.Object).unref();
        const to = try fileAt(base, dest);
        defer to.as(gobject.Object).unref();
        _ = try Job.start(std.testing.allocator, mode, files[0..sources.len], to, null, .{
            .data = &self.run,
            .progress = TestRun.progress,
            .finished = TestRun.finished,
            .ask = onAsk,
            .failed = onFailed,
        });
        self.run.loop.run();
        return self;
    }
};

/// "from/photos" (a new file, a clashing one, a folder in a folder) onto a "to/photos" that is there.
fn twoFolders(base: []const u8) !void {
    for ([_][]const u8{ "from", "from/photos", "from/photos/deep", "to", "to/photos", "to/photos/deep" }) |name| try makeFolder(base, name);
    try writeFile(base, "from/photos/new", "new");
    try writeFile(base, "from/photos/deep/one", "coming");
    try writeFile(base, "to/photos/deep/one", "there");
    try writeFile(base, "to/photos/kept", "kept");
}

test "a folder that is there is asked about once; merged, its files are still asked about" {
    for ([_]Mode{ .copy, .move }) |mode| {
        const root = try scratch();
        defer removeScratch(root);
        const base = std.mem.span(root);
        try twoFolders(base);
        const r = try Answered.go(mode, base, &.{"from/photos"}, "to", replace);
        // The folder, then the file; not the folder inside.
        try std.testing.expectEqual(@as(u32, 2), r.asked);
        try expectContent(base, "to/photos/new", "new");
        try expectContent(base, "to/photos/deep/one", "coming");
        try expectContent(base, "to/photos/kept", "kept");
    }
}

test "merging all folders does not answer for the files in them" {
    const root = try scratch();
    defer removeScratch(root);
    const base = std.mem.span(root);
    try twoFolders(base);
    const r = try Answered.go(.copy, base, &.{"from/photos"}, "to", replace_all);
    try std.testing.expectEqual(@as(u32, 2), r.asked);
}

test "a folder that is there can be skipped or kept beside the new one" {
    for ([_]Answer{ skip, .{ .action = .keep_both } }) |answer| {
        const root = try scratch();
        defer removeScratch(root);
        const base = std.mem.span(root);
        try twoFolders(base);
        const r = try Answered.go(.copy, base, &.{"from/photos"}, "to", answer);
        try std.testing.expectEqual(@as(u32, 1), r.asked);
        try expectContent(base, "to/photos/deep/one", "there");
        if (answer.action == .keep_both) try expectContent(base, "to/photos (copy 1)/deep/one", "coming") else try expectGone(base, "to/photos/new");
    }
}

test "a new name puts the item beside the one that is there, and a path is not a name" {
    for ([_]Mode{ .copy, .move }) |mode| {
        const root = try scratch();
        defer removeScratch(root);
        const base = std.mem.span(root);
        try olderFiles(base);
        const r = try Answered.go(mode, base, &.{"from/a"}, "to", .{ .action = .rename, .name = "c" });
        try std.testing.expectEqual(@as(u32, 1), r.asked);
        try expectContent(base, "to/a", "old a");
        try expectContent(base, "to/c", "new a");
        // Not a file name: that item fails, and nothing is replaced.
        const again = try Answered.go(mode, base, &.{"from/b"}, "to", .{ .action = .rename, .name = "../out" });
        try std.testing.expectEqual(@as(u32, 1), again.failures);
        try expectContent(base, "to/b", "old b");
    }
}

/// "from" with a and b, and "to" with older files of the same names.
fn olderFiles(base: []const u8) !void {
    try makeFolder(base, "from");
    try makeFolder(base, "to");
    try writeFile(base, "from/a", "new a");
    try writeFile(base, "from/b", "new b");
    try writeFile(base, "to/a", "old a");
    try writeFile(base, "to/b", "old b");
}

fn expectGone(base: []const u8, name: []const u8) !void {
    const f = try fileAt(base, name);
    defer f.as(gobject.Object).unref();
    try std.testing.expect(f.queryExists(null) == 0);
}

fn scratch() ![*:0]u8 {
    return glib.Dir.makeTmp("dkde-ops-XXXXXX", null) orelse error.NoTmp;
}

fn removeScratch(root: [*:0]u8) void {
    const f = gio.File.newForPath(root);
    defer f.as(gobject.Object).unref();
    deleteTree(f);
    glib.free(root);
}

test "what failed or was skipped is not counted as done" {
    const root = try scratch();
    defer removeScratch(root);
    const base = std.mem.span(root);
    try olderFiles(base);
    try writeFile(base, "from/c", "new c");
    try makeFolder(base, "from/d");
    try writeFile(base, "to/d", "a file in the way of a folder");
    const r = try Answered.go(.copy, base, &.{ "from/a", "from/b", "from/c", "from/d" }, "to", skip_all);
    const final = r.run.final.?;
    try std.testing.expectEqual(@as(u64, 1), final.files_done);
    // The file in the way of the folder is asked about too.
    try std.testing.expectEqual(@as(u64, 3), final.skipped);
    try std.testing.expectEqual(@as(u64, 0), final.failed);
}

test "a folder is not merged through a link or onto a file of its name" {
    for ([_]Mode{ .copy, .move }) |mode| {
        const root = try scratch();
        defer removeScratch(root);
        const base = std.mem.span(root);
        for ([_][]const u8{ "from", "from/photos", "from/empty", "to", "elsewhere" }) |name| try makeFolder(base, name);
        try writeFile(base, "from/photos/one", "new");
        try writeFile(base, "elsewhere/one", "must stay");
        try writeFile(base, "to/empty", "a file where a folder would go");
        const link_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/to/photos", .{base}, 0);
        defer std.testing.allocator.free(link_path);
        const link = gio.File.newForPath(link_path);
        defer link.as(gobject.Object).unref();
        const target = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/elsewhere", .{base}, 0);
        defer std.testing.allocator.free(target);
        try std.testing.expect(link.makeSymbolicLink(target, null, null) != 0);
        errdefer std.debug.print("{t}\n", .{mode});
        const r = try Answered.go(mode, base, &.{ "from/photos", "from/empty" }, "to", replace_all);
        try std.testing.expectEqual(@as(u32, 2), r.failures);
        try expectContent(base, "elsewhere/one", "must stay");
        try expectContent(base, "to/empty", "a file where a folder would go");
        // Nothing was taken from the source, the empty folder included.
        try expectContent(base, "from/photos/one", "new");
        const empty = try fileAt(base, "from/empty");
        defer empty.as(gobject.Object).unref();
        try std.testing.expect(empty.queryExists(null) != 0);
    }
}

test "an existing file is changed only as the answer says, copying or moving" {
    const Case = struct { answer: Answer, asked: u32, a: []const u8, b: []const u8, cancelled: bool = false };
    const cases = [_]Case{
        .{ .answer = skip, .asked = 2, .a = "old a", .b = "old b" },
        .{ .answer = skip_all, .asked = 1, .a = "old a", .b = "old b" },
        .{ .answer = replace, .asked = 2, .a = "new a", .b = "new b" },
        .{ .answer = replace_all, .asked = 1, .a = "new a", .b = "new b" },
        .{ .answer = .{ .action = .keep_both }, .asked = 2, .a = "old a", .b = "old b" },
        .{ .answer = .{ .action = .cancel }, .asked = 1, .a = "old a", .b = "old b", .cancelled = true },
    };
    for ([_]Mode{ .copy, .move }) |mode| for (cases) |case| {
        const root = try scratch();
        defer removeScratch(root);
        const base = std.mem.span(root);
        try olderFiles(base);
        errdefer std.debug.print("{t} {t} all={}\n", .{ mode, case.answer.action, case.answer.all });
        const r = try Answered.go(mode, base, &.{ "from/a", "from/b" }, "to", case.answer);
        try std.testing.expectEqual(case.asked, r.asked);
        try std.testing.expectEqual(@as(u32, 0), r.failures);
        try std.testing.expectEqual(case.cancelled, r.run.cancelled);
        try expectContent(base, "to/a", case.a);
        try expectContent(base, "to/b", case.b);
        // A source goes only when it was moved: replaced, or kept under another name.
        const taken = case.answer.action == .replace or case.answer.action == .keep_both;
        if (mode == .move and taken) {
            try expectGone(base, "from/a");
            try expectGone(base, "from/b");
        } else {
            try expectContent(base, "from/a", "new a");
            try expectContent(base, "from/b", "new b");
        }
    };
}

test "a broken link in the way is a name taken: it is asked about, not replaced" {
    for ([_]Mode{ .copy, .move }) |mode| {
        const root = try scratch();
        defer removeScratch(root);
        const base = std.mem.span(root);
        try makeFolder(base, "from");
        try makeFolder(base, "to");
        try writeFile(base, "from/dang", "new");
        try makeLink(base, "nowhere", "to/dang");
        const r = try Answered.go(mode, base, &.{"from/dang"}, "to", skip);
        try std.testing.expectEqual(@as(u32, 1), r.asked);
        const link = try fileAt(base, "to/dang");
        defer link.as(gobject.Object).unref();
        try std.testing.expectEqual(gio.FileType.symbolic_link, link.queryFileType(.{ .nofollow_symlinks = true }, null));
        try expectContent(base, "from/dang", "new");
    }
}

test "replacing a file with a link to it keeps the content" {
    for ([_]Mode{ .copy, .move }) |mode| {
        const root = try scratch();
        defer removeScratch(root);
        const base = std.mem.span(root);
        try makeFolder(base, "a");
        try makeFolder(base, "b");
        try writeFile(base, "b/report", "content");
        var buf: [512]u8 = undefined;
        const link = try std.fmt.bufPrintSentinel(&buf, "{s}/a/report", .{base}, 0);
        if (symlink("../b/report", link) != 0) return error.LinkFailed;
        const got = try Answered.go(mode, base, &.{"a/report"}, "b", replace);
        try std.testing.expectEqual(@as(u32, 1), got.failures);
        const text = try readFile(base, "b/report");
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings("content", text);
    }
}

test "two sources of one name do not overwrite each other" {
    const root = try scratch();
    defer removeScratch(root);
    const base = std.mem.span(root);
    try makeFolder(base, "a");
    try makeFolder(base, "b");
    try makeFolder(base, "to");
    try writeFile(base, "a/x", "old x");
    try writeFile(base, "to/x", "there");
    try writeFile(base, "b/x", "second");
    _ = try Answered.go(.move, base, &.{ "a/x", "b/x" }, "to", replace_all);
    const first = try readFile(base, "to/x");
    defer std.testing.allocator.free(first);
    try std.testing.expectEqualStrings("old x", first);
    var names: usize = 0;
    const to = try fileAt(base, "to");
    defer to.as(gobject.Object).unref();
    const list = to.enumerateChildren("standard::name", .{}, null, null) orelse return error.ListFailed;
    defer list.as(gobject.Object).unref();
    while (list.nextFile(null, null)) |info| {
        defer info.as(gobject.Object).unref();
        names += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), names);
}

test "rename numbers upward, and put everything back when one cannot be named" {
    const root = try scratch();
    defer removeScratch(root);
    const base = std.mem.span(root);
    for ([_][]const u8{ "f1", "f2", "f3", "taken" }) |n| try writeFile(base, n, n);
    var files: [3]*gio.File = .{ try fileAt(base, "f1"), try fileAt(base, "f2"), try fileAt(base, "f3") };
    defer for (files) |f| f.as(gobject.Object).unref();
    var why: Failures = .{};
    var left: Failures = .{};
    const old = [_][]const u8{ "f1", "f2", "f3" };
    try std.testing.expect(!renameAll(std.testing.allocator, &files, &old, &.{ "f2", "f3", "taken" }, &why, &left));
    for (old) |n| {
        const text = try readFile(base, n);
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(n, text);
    }
    try std.testing.expect(renameAll(std.testing.allocator, &files, &old, &.{ "f2", "f3", "f4" }, &why, &left));
    const last = try readFile(base, "f4");
    defer std.testing.allocator.free(last);
    try std.testing.expectEqualStrings("f3", last);
    try expectGone(base, "f1");
}

test "two names of one file in different folders are two files" {
    const root = try scratch();
    defer removeScratch(root);
    const base = std.mem.span(root);
    try makeFolder(base, "a");
    try makeFolder(base, "b");
    try writeFile(base, "a/f", "shared");
    const from = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/a/f", .{base}, 0);
    defer std.testing.allocator.free(from);
    const to = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/b/f", .{base}, 0);
    defer std.testing.allocator.free(to);
    if (hard(from, to) != 0) return error.LinkFailed;
    const x = try fileAt(base, "a/f");
    defer x.as(gobject.Object).unref();
    const y = try fileAt(base, "b/f");
    defer y.as(gobject.Object).unref();
    try std.testing.expect(!sameFile(x, y));
    try std.testing.expect(sameFile(x, x));
}

test "merging a move that renames whole subfolders ends with every file done" {
    const root = try scratch();
    defer removeScratch(root);
    const base = std.mem.span(root);
    try makeFolder(base, "from/A/sub");
    try makeFolder(base, "to/A");
    try writeFile(base, "from/A/top.txt", "12");
    try writeFile(base, "from/A/sub/one.txt", "123");
    try writeFile(base, "from/A/sub/two.txt", "1234");
    const src = try fileAt(base, "from/A");
    defer src.as(gobject.Object).unref();
    const dest = try fileAt(base, "to");
    defer dest.as(gobject.Object).unref();
    const done = try runJobStatus(.move, &.{src}, dest);
    try std.testing.expectEqual(@as(u64, 3), done.files_total);
    try std.testing.expectEqual(@as(u64, 3), done.files_done);
    try std.testing.expectEqual(@as(u64, 9), done.bytes_done);
    try expectContent(base, "to/A/sub/two.txt", "1234");
}

test "a move that skips a file keeps it, and the folder that holds it" {
    const root = try scratch();
    defer removeScratch(root);
    const base = std.mem.span(root);
    try makeFolder(base, "from");
    try makeFolder(base, "from/dir");
    try makeFolder(base, "to");
    try makeFolder(base, "to/dir");
    try writeFile(base, "from/dir/taken", "mine");
    try writeFile(base, "from/dir/free", "free");
    try writeFile(base, "to/dir/taken", "theirs");
    _ = try Answered.goWith(.move, base, &.{"from/dir"}, "to", skip, true);
    try expectContent(base, "from/dir/taken", "mine");
    try expectContent(base, "to/dir/taken", "theirs");
    try expectContent(base, "to/dir/free", "free");
    try expectGone(base, "from/dir/free");
}

test "a copy or move that fails leaves the source" {
    // Root writes anywhere, so there is nothing to see.
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    for ([_]Mode{ .copy, .move }) |mode| {
        const root = try scratch();
        defer removeScratch(root);
        const base = std.mem.span(root);
        try makeFolder(base, "from");
        try makeFolder(base, "from/dir");
        try makeFolder(base, "locked");
        try writeFile(base, "from/a", "a");
        try writeFile(base, "from/dir/b", "b");
        const locked = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/locked", .{base}, 0);
        defer std.testing.allocator.free(locked);
        _ = std.c.chmod(locked, 0o500);
        defer _ = std.c.chmod(locked, 0o700);
        const r = try Answered.go(mode, base, &.{ "from/a", "from/dir" }, "locked", replace_all);
        try std.testing.expectEqual(@as(u32, 2), r.failures);
        try expectContent(base, "from/a", "a");
        try expectContent(base, "from/dir/b", "b");
    }
}

fn modeAt(base: []const u8, name: []const u8) !u32 {
    const f = try fileAt(base, name);
    defer f.as(gobject.Object).unref();
    const info = f.queryInfo("unix::mode", .{ .nofollow_symlinks = true }, null, null) orelse return error.NoInfo;
    defer info.as(gobject.Object).unref();
    return info.getAttributeUint32("unix::mode") & 0o7777;
}

fn chmodAt(base: []const u8, name: []const u8, mode: c_uint) !void {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ base, name }, 0);
    defer std.testing.allocator.free(path);
    if (std.c.chmod(path, mode) != 0) return error.ChmodFailed;
}

test "copied folders keep their permissions, and merging leaves the target's alone" {
    const root = try scratch();
    defer removeScratch(root);
    const base = std.mem.span(root);
    for ([_][]const u8{ "from", "from/private", "from/private/inner", "from/sealed", "to", "other", "other/private" }) |dir| try makeFolder(base, dir);
    try writeFile(base, "from/private/inner/key", "k");
    try writeFile(base, "from/sealed/file", "s");
    try chmodAt(base, "from/private", 0o700);
    try chmodAt(base, "from/private/inner", 0o750);
    try chmodAt(base, "from/sealed", 0o500);
    defer chmodAt(base, "from/sealed", 0o700) catch {};
    defer chmodAt(base, "to/sealed", 0o700) catch {};
    try chmodAt(base, "other/private", 0o755);
    _ = try runJob(.copy, &.{ try fileAt(base, "from/private"), try fileAt(base, "from/sealed") }, try fileAt(base, "to"));
    try std.testing.expectEqual(@as(u32, 0o700), try modeAt(base, "to/private"));
    try std.testing.expectEqual(@as(u32, 0o750), try modeAt(base, "to/private/inner"));
    try std.testing.expectEqual(@as(u32, 0o500), try modeAt(base, "to/sealed"));
    try expectContent(base, "to/sealed/file", "s");
    // Into a folder that is there already: its own permissions stay.
    _ = try runJob(.copy, &.{try fileAt(base, "from/private")}, try fileAt(base, "other"));
    try std.testing.expectEqual(@as(u32, 0o755), try modeAt(base, "other/private"));
}

test "copying a directory tree copies every file and keeps the source" {
    const root = glib.Dir.makeTmp("dkde-ops-XXXXXX", null) orelse return error.NoTmp;
    defer removeScratch(root);
    const base = std.mem.span(root);

    const src_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/src", .{base}, 0);
    defer std.testing.allocator.free(src_path);
    const nested = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/src/inner", .{base}, 0);
    defer std.testing.allocator.free(nested);
    const dest_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/dest", .{base}, 0);
    defer std.testing.allocator.free(dest_path);
    _ = glib.mkdirWithParents(nested, 0o755);
    _ = glib.mkdirWithParents(dest_path, 0o755);
    try writeFile(src_path, "a.txt", "alpha");
    try writeFile(nested, "b.txt", "beta");

    const src = gio.File.newForPath(src_path);
    defer src.as(gobject.Object).unref();
    const dest = gio.File.newForPath(dest_path);
    defer dest.as(gobject.Object).unref();

    try runJob(.copy, &.{src}, dest);

    const copied = try readFile(dest_path, "src/inner/b.txt");
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings("beta", copied);
    const original = try readFile(src_path, "a.txt");
    defer std.testing.allocator.free(original);
    try std.testing.expectEqualStrings("alpha", original);
}

test "moving a directory removes the source" {
    const root = glib.Dir.makeTmp("dkde-ops-XXXXXX", null) orelse return error.NoTmp;
    defer removeScratch(root);
    const base = std.mem.span(root);

    const src_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/src", .{base}, 0);
    defer std.testing.allocator.free(src_path);
    const dest_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/dest", .{base}, 0);
    defer std.testing.allocator.free(dest_path);
    _ = glib.mkdirWithParents(src_path, 0o755);
    _ = glib.mkdirWithParents(dest_path, 0o755);
    try writeFile(src_path, "a.txt", "alpha");

    const src = gio.File.newForPath(src_path);
    defer src.as(gobject.Object).unref();
    const dest = gio.File.newForPath(dest_path);
    defer dest.as(gobject.Object).unref();

    try runJob(.move, &.{src}, dest);

    const moved = try readFile(dest_path, "src/a.txt");
    defer std.testing.allocator.free(moved);
    try std.testing.expectEqualStrings("alpha", moved);
    try std.testing.expect(src.queryExists(null) == 0);
}

test "copying into the folder the items are in makes copies instead of asking" {
    const root = glib.Dir.makeTmp("dkde-ops-XXXXXX", null) orelse return error.NoTmp;
    defer removeScratch(root);
    const base = std.mem.span(root);

    const sub_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/sub", .{base}, 0);
    defer std.testing.allocator.free(sub_path);
    _ = glib.mkdirWithParents(sub_path, 0o755);
    try writeFile(base, "a.txt", "alpha");
    try writeFile(sub_path, "b.txt", "beta");

    const dir = gio.File.newForPath(root);
    defer dir.as(gobject.Object).unref();
    const file = dir.getChild("a.txt");
    defer file.as(gobject.Object).unref();
    const sub = dir.getChild("sub");
    defer sub.as(gobject.Object).unref();

    // No parent window: a conflict question here would never be answered.
    try runJob(.copy, &.{ file, sub }, dir);

    const copy = try readFile(base, "a (copy 1).txt");
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqualStrings("alpha", copy);
    const nested = try readFile(base, "sub (copy 1)/b.txt");
    defer std.testing.allocator.free(nested);
    try std.testing.expectEqualStrings("beta", nested);
    const original = try readFile(base, "a.txt");
    defer std.testing.allocator.free(original);
    try std.testing.expectEqualStrings("alpha", original);
}

test "a local copy counts its files and bytes first and ends with all of them done" {
    const root = glib.Dir.makeTmp("dkde-ops-XXXXXX", null) orelse return error.NoTmp;
    defer removeScratch(root);
    const base = std.mem.span(root);
    const src_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/src/deeper", .{base}, 0);
    defer std.testing.allocator.free(src_path);
    const dest_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/dest", .{base}, 0);
    defer std.testing.allocator.free(dest_path);
    _ = glib.mkdirWithParents(src_path, 0o755);
    _ = glib.mkdirWithParents(dest_path, 0o755);
    try writeFile(src_path[0 .. src_path.len - "/deeper".len], "a.txt", "12345");
    try writeFile(src_path, "b.txt", "123");

    const dir = gio.File.newForPath(root);
    defer dir.as(gobject.Object).unref();
    const src = dir.getChild("src");
    defer src.as(gobject.Object).unref();
    const dest = gio.File.newForPath(dest_path);
    defer dest.as(gobject.Object).unref();

    const final = try runJobStatus(.copy, &.{src}, dest);
    try std.testing.expectEqual(@as(u64, 2), final.files_total);
    try std.testing.expectEqual(@as(u64, 8), final.bytes_total);
    try std.testing.expectEqual(@as(u64, 2), final.files_done);
    try std.testing.expectEqual(@as(u64, 8), final.bytes_done);
}

test "a move whose original cannot be removed is reported, not counted as moved" {
    // Root removes anywhere, so there is nothing to see.
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const root = try scratch();
    defer removeScratch(root);
    const base = std.mem.span(root);
    try makeFolder(base, "ro");
    try makeFolder(base, "to");
    try writeFile(base, "ro/f", "keep me");
    const locked = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/ro", .{base}, 0);
    defer std.testing.allocator.free(locked);
    _ = std.c.chmod(locked, 0o500);
    defer _ = std.c.chmod(locked, 0o700);
    const r = try Answered.go(.move, base, &.{"ro/f"}, "to", replace_all);
    try std.testing.expectEqual(@as(u32, 1), r.failures);
    try std.testing.expectEqual(@as(u64, 1), r.run.final.?.failed);
    try expectContent(base, "ro/f", "keep me");
}

fn inodeOf(f: *gio.File) !u64 {
    const info = f.queryInfo("unix::inode", .{ .nofollow_symlinks = true }, null, null) orelse return error.NoInfo;
    defer info.as(gobject.Object).unref();
    return info.getAttributeUint64("unix::inode");
}

test "a move within one disk renames at once" {
    const root = glib.Dir.makeTmp("dkde-ops-XXXXXX", null) orelse return error.NoTmp;
    defer removeScratch(root);
    const base = std.mem.span(root);
    const dest_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/dest", .{base}, 0);
    defer std.testing.allocator.free(dest_path);
    _ = glib.mkdirWithParents(dest_path, 0o755);
    try writeFile(base, "a.txt", "alpha");

    const dir = gio.File.newForPath(root);
    defer dir.as(gobject.Object).unref();
    const file = dir.getChild("a.txt");
    defer file.as(gobject.Object).unref();
    const dest = gio.File.newForPath(dest_path);
    defer dest.as(gobject.Object).unref();

    const inode_before = try inodeOf(file);
    const final = try runJobStatus(.move, &.{file}, dest);
    try std.testing.expectEqual(@as(u64, 1), final.files_done);
    try std.testing.expect(file.queryExists(null) == 0);
    // A copy and delete would make a new file with a new inode: a rename keeps it.
    const moved_file = dest.getChild("a.txt");
    defer moved_file.as(gobject.Object).unref();
    try std.testing.expectEqual(inode_before, try inodeOf(moved_file));
    const moved = try readFile(dest_path, "a.txt");
    defer std.testing.allocator.free(moved);
    try std.testing.expectEqualStrings("alpha", moved);
}

extern fn symlink(target: [*:0]const u8, path: [*:0]const u8) c_int;
const hard = @extern(*const fn ([*:0]const u8, [*:0]const u8) callconv(.c) c_int, .{ .name = "link" });

fn fileAt(base: []const u8, name: []const u8) !*gio.File {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ base, name }, 0);
    defer std.testing.allocator.free(path);
    return gio.File.newForPath(path);
}

fn makeFolder(base: []const u8, name: []const u8) !void {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ base, name }, 0);
    defer std.testing.allocator.free(path);
    if (glib.mkdirWithParents(path, 0o755) != 0) return error.MkdirFailed;
}

fn makeLink(base: []const u8, target: []const u8, name: []const u8) !void {
    const to = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ base, target }, 0);
    defer std.testing.allocator.free(to);
    const at = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ base, name }, 0);
    defer std.testing.allocator.free(at);
    if (symlink(to, at) != 0) return error.LinkFailed;
}

fn expectContent(base: []const u8, name: []const u8, content: []const u8) !void {
    const got = try readFile(base, name);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(content, got);
}

test "deleting a tree deletes its links, never what they point to" {
    const root = glib.Dir.makeTmp("dkde-ops-XXXXXX", null) orelse return error.NoTmp;
    defer removeScratch(root);
    const base = std.mem.span(root);
    try makeFolder(base, "precious/inner");
    try writeFile(base, "precious/keep.txt", "keep");
    try writeFile(base, "precious/inner/deep.txt", "deep");
    try makeFolder(base, "doomed/sub");
    try writeFile(base, "doomed/sub/a.txt", "a");
    // A link inside the tree, and one that is itself what is deleted.
    try makeLink(base, "precious", "doomed/sub/link");
    try makeLink(base, "precious", "alone");

    for ([_][]const u8{ "doomed", "alone" }) |name| {
        const file = try fileAt(base, name);
        defer file.as(gobject.Object).unref();
        deleteTree(file);
        try std.testing.expectEqual(gio.FileType.unknown, file.queryFileType(.{ .nofollow_symlinks = true }, null));
    }
    try expectContent(base, "precious/keep.txt", "keep");
    try expectContent(base, "precious/inner/deep.txt", "deep");
}

test "a folder on another device is told apart, and the name of an entry is found" {
    try std.testing.expectEqual(@as(usize, 19), dirent_name_offset);
    const root = openat(-100, "/", o_directory | o_cloexec);
    const proc = openat(-100, "/proc", o_directory | o_cloexec);
    if (root < 0 or proc < 0) return error.SkipZigTest;
    defer _ = close(root);
    defer _ = close(proc);
    try std.testing.expect(differentDevice(root, proc));
    try std.testing.expect(!differentDevice(root, root));
}

test "a tree that cannot be emptied says what stayed" {
    const root = glib.Dir.makeTmp("dkde-ops-XXXXXX", null) orelse return error.NoTmp;
    defer removeScratch(root);
    const base = std.mem.span(root);
    try makeFolder(base, "tree/locked");
    try writeFile(base, "tree/locked/stays.txt", "x");
    try writeFile(base, "tree/goes.txt", "y");
    var path_buf: [512]u8 = undefined;
    const locked = try std.fmt.bufPrintSentinel(&path_buf, "{s}/tree/locked", .{base}, 0);
    _ = std.c.chmod(locked, 0o500);
    defer _ = std.c.chmod(locked, 0o700);
    if (std.c.getuid() == 0) return error.SkipZigTest;
    const file = try fileAt(base, "tree");
    defer file.as(gobject.Object).unref();
    var failures: Failures = .{};
    deleteTreeNoting(file, &failures);
    try std.testing.expectEqual(@as(usize, 1), failures.count);
    try expectContent(base, "tree/locked/stays.txt", "x");
    const goes = try fileAt(base, "tree/goes.txt");
    defer goes.as(gobject.Object).unref();
    try std.testing.expectEqual(gio.FileType.unknown, goes.queryFileType(.{ .nofollow_symlinks = true }, null));
}

test "moving onto the same files through a linked folder leaves them alone" {
    const root = glib.Dir.makeTmp("dkde-ops-XXXXXX", null) orelse return error.NoTmp;
    defer removeScratch(root);
    const base = std.mem.span(root);
    try makeFolder(base, "docs/folder");
    try writeFile(base, "docs/report.txt", "report");
    try writeFile(base, "docs/folder/inner.txt", "inner");
    try makeLink(base, "docs", "alias");
    const file = try fileAt(base, "docs/report.txt");
    defer file.as(gobject.Object).unref();
    const folder = try fileAt(base, "docs/folder");
    defer folder.as(gobject.Object).unref();
    const alias = try fileAt(base, "alias");
    defer alias.as(gobject.Object).unref();

    // No parent window: a conflict question here would never be answered.
    _ = try runJob(.move, &.{ file, folder }, alias);
    try expectContent(base, "docs/report.txt", "report");
    try expectContent(base, "docs/folder/inner.txt", "inner");

    // A copy there duplicates, as pasting where the files are does.
    _ = try runJob(.copy, &.{file}, alias);
    try expectContent(base, "docs/report.txt", "report");
    try expectContent(base, "docs/report (copy 1).txt", "report");
}

test "a folder is not copied into itself by way of a link" {
    const root = glib.Dir.makeTmp("dkde-ops-XXXXXX", null) orelse return error.NoTmp;
    defer removeScratch(root);
    const base = std.mem.span(root);
    try makeFolder(base, "src/sub");
    try writeFile(base, "src/a.txt", "a");
    try makeLink(base, "src/sub", "way-in");
    const src = try fileAt(base, "src");
    defer src.as(gobject.Object).unref();
    for ([_][]const u8{ "src/sub/src", "way-in/src" }) |name| {
        const dst = try fileAt(base, name);
        defer dst.as(gobject.Object).unref();
        try std.testing.expect(insideItself(src, dst));
    }
    const beside = try fileAt(base, "elsewhere");
    defer beside.as(gobject.Object).unref();
    try std.testing.expect(!insideItself(src, beside));
}
