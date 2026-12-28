// SPDX-License-Identifier: GPL-2.0-or-later
//! Archives through libarchive: unpacking and packing, run by a helper process
//! (`dkde-files --archive-extract` / `--archive-pack`) so a damaged archive
//! can never take the file manager down. libarchive's C interface is declared
//! by hand below (only what is used), and the library is linked by the build.
//!
//! Unpacking refuses what libarchive's secure flags refuse (names with `..`,
//! absolute names, writing through a symlink), then removes every link that
//! leads out of the destination. Setuid, setgid and sticky bits and write
//! access for others are not kept. What is left out is reported. It also stops
//! at a size and an entry limit, against archives made to fill the disk.

const std = @import("std");
const gio = @import("gio2");
const gobject = @import("gobject2");
const ops = @import("ops.zig");

const Archive = opaque {};
const Entry = opaque {};

const ok = 0;
const eof = 1;
const warn = -20;
const fatal = -30;

extern fn archive_read_new() ?*Archive;
extern fn archive_read_support_filter_all(*Archive) c_int;
extern fn archive_read_support_format_7zip(*Archive) c_int;
extern fn archive_read_support_format_ar(*Archive) c_int;
extern fn archive_read_support_format_cpio(*Archive) c_int;
extern fn archive_read_support_format_empty(*Archive) c_int;
extern fn archive_read_support_format_gnutar(*Archive) c_int;
extern fn archive_read_support_format_iso9660(*Archive) c_int;
extern fn archive_read_support_format_rar(*Archive) c_int;
extern fn archive_read_support_format_rar5(*Archive) c_int;
extern fn archive_read_support_format_tar(*Archive) c_int;
extern fn archive_read_support_format_zip(*Archive) c_int;
extern fn archive_errno(*Archive) c_int;
extern fn archive_entry_perm(*Entry) c_uint;
extern fn archive_entry_set_perm(*Entry, c_uint) void;
extern fn archive_read_open_filename(*Archive, [*:0]const u8, usize) c_int;
extern fn archive_read_next_header(*Archive, *?*Entry) c_int;
extern fn archive_read_next_header2(*Archive, *Entry) c_int;
extern fn archive_read_data_block(*Archive, *?*const anyopaque, *usize, *i64) c_int;
extern fn archive_read_free(*Archive) c_int;
extern fn archive_error_string(*Archive) ?[*:0]const u8;
extern fn archive_entry_pathname(*Entry) ?[*:0]const u8;
extern fn archive_entry_size(*Entry) i64;
extern fn archive_entry_filetype(*Entry) c_uint;
extern fn archive_entry_is_encrypted(*Entry) c_int;
extern fn archive_entry_new() ?*Entry;
extern fn archive_entry_free(*Entry) void;
extern fn archive_write_disk_new() ?*Archive;
extern fn archive_write_disk_set_options(*Archive, c_int) c_int;
extern fn archive_write_disk_set_standard_lookup(*Archive) c_int;
extern fn archive_write_header(*Archive, *Entry) c_int;
extern fn archive_write_data(*Archive, ?*const anyopaque, usize) isize;
extern fn archive_write_data_block(*Archive, ?*const anyopaque, usize, i64) isize;
extern fn archive_write_finish_entry(*Archive) c_int;
extern fn archive_write_close(*Archive) c_int;
extern fn archive_write_free(*Archive) c_int;
extern fn archive_write_new() ?*Archive;
extern fn archive_write_set_format_zip(*Archive) c_int;
extern fn archive_write_set_format_pax_restricted(*Archive) c_int;
extern fn archive_write_set_format_7zip(*Archive) c_int;
extern fn archive_write_add_filter_gzip(*Archive) c_int;
extern fn archive_write_add_filter_xz(*Archive) c_int;
extern fn archive_write_add_filter_zstd(*Archive) c_int;
extern fn archive_write_open_filename(*Archive, [*:0]const u8) c_int;
extern fn archive_read_disk_new() ?*Archive;
extern fn archive_read_disk_set_standard_lookup(*Archive) c_int;
extern fn archive_read_disk_open(*Archive, [*:0]const u8) c_int;
extern fn archive_read_disk_descend(*Archive) c_int;
extern fn archive_version_string() [*:0]const u8;
extern fn setlocale(category: c_int, locale: ?[*:0]const u8) ?[*:0]u8;
extern fn nl_langinfo(item: c_int) [*:0]const u8;

/// Gives this process the user's character set, or C.UTF-8 when that is not
/// UTF-8. In the "C" locale libarchive cannot convert non-ASCII names: they
/// are lost when unpacking and destroyed in a 7z (R3-FIL-001..003). Only for
/// the helper process (and tests): it changes process-wide state.
pub fn useUtf8Names() void {
    const lc_ctype = 0; // locale.h on glibc and musl
    const codeset = 14; // langinfo.h, likewise
    if (setlocale(lc_ctype, "") != null and std.mem.eql(u8, std.mem.span(nl_langinfo(codeset)), "UTF-8")) return;
    _ = setlocale(lc_ctype, "C.UTF-8");
}

// archive.h: ARCHIVE_EXTRACT_PERM, _TIME, _SECURE_SYMLINKS, _SECURE_NODOTDOT, _SECURE_NOABSOLUTEPATHS.
const extract_flags: c_int = 0x0002 | 0x0004 | 0x0100 | 0x0200 | 0x10000;
const ae_ifmt = 0o170000;
const ae_ifreg = 0o100000;
const ae_ifdir = 0o040000;

/// What an unpack may come to at most.
pub const Limits = struct {
    bytes: u64 = 16 * 1024 * 1024 * 1024,
    entries: u64 = 1_000_000,
};

/// What an unpack left out. The first few are named.
pub const Report = struct {
    skipped: u64 = 0,
    buffer: [1200]u8 = undefined,
    len: usize = 0,

    const named = 8;

    fn add(self: *Report, name: []const u8, why: []const u8) void {
        self.skipped += 1;
        if (self.skipped > named) return;
        var shown: [100]u8 = undefined;
        const n = @min(name.len, shown.len);
        // Names come from the archive: only plain characters are shown as they are.
        const plain = std.unicode.utf8ValidateSlice(name[0..n]);
        for (name[0..n], 0..) |c, i| shown[i] = if (c < 0x20 or c == 0x7f or (!plain and c >= 0x80)) '?' else c;
        const line = std.fmt.bufPrint(self.buffer[self.len..], "\n\u{2022} {s}: {s}", .{ shown[0..n], why[0..@min(why.len, 80)] }) catch return;
        self.len += line.len;
    }

    /// A sentence and the names, for a person; null when nothing was left out. Written into `out`.
    pub fn message(self: *const Report, out: []u8) ?[]const u8 {
        return self.messageAs(out, "Unpacked");
    }

    /// The same, for what was done: "Unpacked" or "Packed".
    pub fn messageAs(self: *const Report, out: []u8, done: []const u8) ?[]const u8 {
        if (self.skipped == 0) return null;
        return std.fmt.bufPrint(out, "{s}, but {d} {s} left out:{s}{s}", .{ done, self.skipped, if (self.skipped == 1) "item was" else "items were", self.buffer[0..self.len], if (self.skipped > named) "\n\u{2026}" else "" }) catch "Some items were left out.";
    }
};

/// The errors that mean the disk, not the one entry: going on would only lose more.
fn diskFailed(a: *Archive) bool {
    const E = std.os.linux.E;
    const n = archive_errno(a);
    for ([_]E{ .NOSPC, .DQUOT, .ROFS, .IO, .NOMEM }) |bad| if (n == @intFromEnum(bad)) return true;
    return false;
}

fn reasonFrom(a: *Archive) []const u8 {
    return if (archive_error_string(a)) |text| std.mem.span(text) else "could not be written";
}

pub const Error = error{
    OpenFailed,
    Damaged,
    PasswordNeeded,
    TooBig,
    WriteFailed,
    Unsupported,
    OutOfMemory,
};

/// Words for a person, for each failure.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.OpenFailed => "The archive could not be opened (missing, unreadable or not an archive).",
        error.Damaged => "The archive is damaged or uses an unsupported method.",
        error.PasswordNeeded => "The archive is password protected; encrypted archives cannot be opened yet.",
        error.TooBig => "The archive would unpack to more than 16 GB or a million files; it was not unpacked.",
        error.WriteFailed => "The files could not be written (is the disk full or the folder read-only?).",
        error.Unsupported => "That archive type is not supported.",
        else => "The archive operation failed.",
    };
}

fn passwordMessage(a: *Archive) bool {
    const text = archive_error_string(a) orelse return false;
    const s = std.mem.span(text);
    return std.ascii.findIgnoreCase(s, "passphrase") != null or std.ascii.findIgnoreCase(s, "encrypted") != null or std.ascii.findIgnoreCase(s, "password") != null;
}

/// Unpacks `archive_path` into `dest` (created). It is built in a new folder of
/// its own beside `dest` and then renamed, so a failed unpack leaves nothing
/// behind, and nothing that was already there is touched.
pub fn extractAll(gpa: std.mem.Allocator, archive_arg: []const u8, dest_arg: []const u8) !Report {
    return extractWithin(gpa, archive_arg, dest_arg, .{});
}

pub fn extractWithin(gpa: std.mem.Allocator, archive_arg: []const u8, dest_arg: []const u8, limits: Limits) !Report {
    // The unpack runs inside the destination, so every path must be absolute first.
    const archive_path = try absolute(gpa, archive_arg);
    defer gpa.free(archive_path);
    const dest = try absolute(gpa, dest_arg);
    defer gpa.free(dest);
    const src_z = try gpa.dupeSentinel(u8, archive_path, 0);
    defer gpa.free(src_z);
    const dest_z = try gpa.dupeSentinel(u8, dest, 0);
    defer gpa.free(dest_z);
    const part = try std.fmt.allocPrintSentinel(gpa, "{s}/.dkde-unpack-XXXXXX", .{std.fs.path.dirname(dest) orelse "/"}, 0);
    defer gpa.free(part);
    if (mkdtemp(part.ptr) == null) return error.WriteFailed;
    errdefer removeWork(part);
    // mkdtemp makes it private; give it what a new folder would have.
    if (std.c.chmod(part, 0o755 & ~currentUmask()) != 0) return error.WriteFailed;
    if (std.c.chdir(part) != 0) return error.WriteFailed;

    const reader = archive_read_new() orelse return error.OutOfMemory;
    defer _ = archive_read_free(reader);
    _ = archive_read_support_filter_all(reader);
    // The formats of archive.zig's list, and no others: libarchive also reads text descriptions of
    // files (mtree) that can name anything on the disk.
    for ([_]*const fn (*Archive) callconv(.c) c_int{
        archive_read_support_format_zip,     archive_read_support_format_tar,   archive_read_support_format_gnutar,
        archive_read_support_format_7zip,    archive_read_support_format_rar,   archive_read_support_format_rar5,
        archive_read_support_format_iso9660, archive_read_support_format_cpio,  archive_read_support_format_ar,
        archive_read_support_format_empty,
    }) |enable| _ = enable(reader);
    if (archive_read_open_filename(reader, src_z, 64 * 1024) != ok) return error.OpenFailed;

    const writer = archive_write_disk_new() orelse return error.OutOfMemory;
    defer _ = archive_write_free(writer);
    _ = archive_write_disk_set_options(writer, extract_flags);
    _ = archive_write_disk_set_standard_lookup(writer);

    var report: Report = .{};
    var total: u64 = 0;
    var count: u64 = 0;
    while (true) {
        var entry: ?*Entry = null;
        const r = archive_read_next_header(reader, &entry);
        if (r == eof) break;
        if (r < warn) return if (passwordMessage(reader)) error.PasswordNeeded else error.Damaged;
        const e = entry orelse break;
        count += 1;
        if (count > limits.entries) return error.TooBig;
        if (archive_entry_is_encrypted(e) != 0) return error.PasswordNeeded;
        const size = archive_entry_size(e);
        const declared: u64 = if (size > 0) @intCast(size) else 0;
        total +|= declared;
        if (total > limits.bytes) return error.TooBig;
        // A folder the owner cannot enter could not be looked through for links, nor deleted after a failure.
        const is_dir = (archive_entry_filetype(e) & ae_ifmt) == ae_ifdir;
        archive_entry_set_perm(e, (archive_entry_perm(e) & 0o755) | (if (is_dir) @as(c_uint, 0o700) else 0));
        const name = if (archive_entry_pathname(e)) |text| std.mem.span(text) else "?";

        if (archive_write_header(writer, e) < warn) {
            if (diskFailed(writer)) return error.WriteFailed;
            // A name the secure flags refuse, or one this disk cannot take.
            report.add(name, reasonFrom(writer));
            continue;
        }
        if ((archive_entry_filetype(e) & ae_ifmt) == ae_ifreg) {
            // An entry may hold more than it says: what arrives is counted too.
            var beyond: u64 = 0;
            while (true) {
                var buf: ?*const anyopaque = null;
                var len: usize = 0;
                var offset: i64 = 0;
                const rr = archive_read_data_block(reader, &buf, &len, &offset);
                if (rr == eof) break;
                if (rr < warn) return if (passwordMessage(reader)) error.PasswordNeeded else error.Damaged;
                const reaches = @as(u64, @intCast(@max(offset, 0))) +| len;
                if (reaches > declared +| beyond) {
                    total +|= reaches - declared - beyond;
                    beyond = reaches - declared;
                    if (total > limits.bytes) return error.TooBig;
                }
                if (archive_write_data_block(writer, buf, len, offset) < 0) return error.WriteFailed;
            }
        }
        // Some failures only show when the entry is finished.
        if (archive_write_finish_entry(writer) < warn) {
            if (diskFailed(writer)) return error.WriteFailed;
            report.add(name, reasonFrom(writer));
        }
    }
    // Folder times and permissions are set now.
    if (archive_write_close(writer) < warn) return error.WriteFailed;

    if (std.c.chdir("/") != 0) {}
    try removeOutwardLinks(gpa, std.mem.span(part.ptr), "", &report);
    try publish(part, dest_z);
    return report;
}

/// Whether the link at `link` (relative to `root`) leads out of `root`, following any links on the way as
/// the system would. A target that does not exist is judged by where it would be.
fn leadsOutside(gpa: std.mem.Allocator, root: []const u8, link: []const u8, target: []const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (std.fs.path.isAbsolute(target)) return true;
    // Where we are, as folders below the root.
    var at: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, std.fs.path.dirname(link) orelse "", '/');
    while (parts.next()) |p| try at.append(a, p);
    var rest: []const u8 = target;
    var follows: u32 = 0;
    while (rest.len > 0) {
        const cut = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const step = rest[0..cut];
        rest = if (cut < rest.len) rest[cut + 1 ..] else "";
        if (step.len == 0 or std.mem.eql(u8, step, ".")) continue;
        if (std.mem.eql(u8, step, "..")) {
            if (at.pop() == null) return true;
            continue;
        }
        try at.append(a, step);
        const here = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ root, try std.mem.join(a, "/", at.items) }, 0);
        var buffer: [4096]u8 = undefined;
        const n = std.c.readlink(here, &buffer, buffer.len);
        if (n < 0) continue; // not a link
        follows += 1;
        if (follows > 40 or n == buffer.len) return true;
        _ = at.pop();
        const next = buffer[0..@intCast(n)];
        if (std.fs.path.isAbsolute(next)) return true;
        rest = try std.mem.concat(a, u8, &.{ next, "/", rest });
    }
    return false;
}

/// Looks through everything unpacked, since a link can also arrive as a hard link to a link.
fn removeOutwardLinks(gpa: std.mem.Allocator, root: []const u8, below: []const u8, report: *Report) !void {
    const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ root, below }, 0);
    defer gpa.free(path);
    const folder = gio.File.newForPath(path);
    defer folder.as(gobject.Object).unref();
    // A folder that cannot be read cannot be searched, so what it holds is not known to be safe.
    const children = folder.enumerateChildren("standard::name,standard::type", .{ .nofollow_symlinks = true }, null, null) orelse return error.WriteFailed;
    defer children.as(gobject.Object).unref();
    while (children.nextFile(null, null)) |child| {
        defer child.as(gobject.Object).unref();
        const kind = child.getFileType();
        if (kind != .directory and kind != .symbolic_link) continue;
        const inner = if (below.len == 0) try gpa.dupe(u8, std.mem.span(child.getName())) else try std.fmt.allocPrint(gpa, "{s}/{s}", .{ below, std.mem.span(child.getName()) });
        defer gpa.free(inner);
        if (kind == .directory) {
            try removeOutwardLinks(gpa, root, inner, report);
            continue;
        }
        const full = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ root, inner }, 0);
        defer gpa.free(full);
        var target: [4096]u8 = undefined;
        const n = std.c.readlink(full, &target, target.len);
        if (n >= 0 and n < target.len and !try leadsOutside(gpa, root, inner, target[0..@intCast(n)])) continue;
        if (std.c.unlink(full) != 0) return error.WriteFailed;
        report.add(inner, "a link that leads outside the folder");
    }
}

extern fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern fn mkstemp(template: [*:0]u8) c_int;
extern fn umask(mask: c_uint) c_uint;

fn currentUmask() c_uint {
    const mask = umask(0o022);
    _ = umask(mask);
    return mask;
}

/// Gives `from` the name `to`, which must still be free.
fn publish(from: [*:0]const u8, to: [*:0]const u8) !void {
    const linux = std.os.linux;
    const at = std.c.AT.FDCWD;
    switch (linux.errno(linux.renameat2(at, from, at, to, .{ .NOREPLACE = true }))) {
        .SUCCESS => return,
        // A filesystem without the flag: look first.
        .INVAL, .NOSYS, .OPNOTSUPP => {
            if (std.c.access(to, 0) == 0) return error.WriteFailed;
            if (std.c.rename(from, to) != 0) return error.WriteFailed;
        },
        else => return error.WriteFailed,
    }
}

/// Removes the work folder this process made. Links in it are removed, never
/// followed.
/// Gives the owner access to every folder below `path`, so that a folder the archive made unreadable can be deleted.
fn openUp(gpa: std.mem.Allocator, path: []const u8, depth: u32) void {
    if (depth > 64) return;
    const z = gpa.dupeSentinel(u8, path, 0) catch return;
    defer gpa.free(z);
    _ = std.c.chmod(z, 0o700);
    const folder = gio.File.newForPath(z);
    defer folder.as(gobject.Object).unref();
    const children = folder.enumerateChildren("standard::name,standard::type", .{ .nofollow_symlinks = true }, null, null) orelse return;
    defer children.as(gobject.Object).unref();
    while (children.nextFile(null, null)) |child| {
        defer child.as(gobject.Object).unref();
        if (child.getFileType() != .directory) continue;
        const inner = std.fmt.allocPrint(gpa, "{s}/{s}", .{ path, std.mem.span(child.getName()) }) catch return;
        defer gpa.free(inner);
        openUp(gpa, inner, depth + 1);
    }
}

fn removeWork(path: [*:0]const u8) void {
    _ = std.c.chdir("/");
    openUp(std.heap.c_allocator, std.mem.span(path), 0);
    const folder = gio.File.newForPath(path);
    defer folder.as(gobject.Object).unref();
    ops.deleteTree(folder);
}

fn absolute(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len > 0 and path[0] == '/') return gpa.dupe(u8, path);
    var buf: [4096]u8 = undefined;
    const cwd = std.c.getcwd(&buf, buf.len) orelse return error.OpenFailed;
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ std.mem.sliceTo(@as([*:0]u8, @ptrCast(cwd)), 0), path });
}

pub const Format = enum { zip, tar_gz, tar_xz, tar_zst, sevenz };

pub fn formatOf(name: []const u8) ?Format {
    const map = [_]struct { []const u8, Format }{
        .{ "zip", .zip }, .{ "tar.gz", .tar_gz }, .{ "tar.xz", .tar_xz }, .{ "tar.zst", .tar_zst }, .{ "7z", .sevenz },
    };
    for (map) |m| if (std.mem.eql(u8, name, m[0])) return m[1];
    return null;
}

pub fn extension(f: Format) []const u8 {
    return switch (f) {
        .zip => ".zip",
        .tar_gz => ".tar.gz",
        .tar_xz => ".tar.xz",
        .tar_zst => ".tar.zst",
        .sevenz => ".7z",
    };
}

/// Packs `names` (relative to `dir`) into `out`, which must not exist. It is
/// written to a new file of its own beside `out` and then renamed. What the
/// format cannot hold (a socket, or a fifo in a zip) and what may not be read is
/// left out and named in the report; a failing disk still fails the whole pack.
pub fn packAll(gpa: std.mem.Allocator, format: Format, out_arg: []const u8, dir_arg: []const u8, names: []const []const u8) !Report {
    var report: Report = .{};
    const out = try absolute(gpa, out_arg);
    defer gpa.free(out);
    const dir = try absolute(gpa, dir_arg);
    defer gpa.free(dir);
    const dir_z = try gpa.dupeSentinel(u8, dir, 0);
    defer gpa.free(dir_z);
    if (std.c.chdir(dir_z) != 0) return error.OpenFailed;
    const out_z = try gpa.dupeSentinel(u8, out, 0);
    defer gpa.free(out_z);

    const w = archive_write_new() orelse return error.OutOfMemory;
    defer _ = archive_write_free(w);
    const set_ok = switch (format) {
        .zip => archive_write_set_format_zip(w),
        .sevenz => archive_write_set_format_7zip(w),
        else => archive_write_set_format_pax_restricted(w),
    };
    if (set_ok != ok) return error.Unsupported;
    const filter_ok = switch (format) {
        .tar_gz => archive_write_add_filter_gzip(w),
        .tar_xz => archive_write_add_filter_xz(w),
        .tar_zst => archive_write_add_filter_zstd(w),
        else => ok,
    };
    if (filter_ok != ok) return error.Unsupported;
    const part = try std.fmt.allocPrintSentinel(gpa, "{s}/.dkde-pack-XXXXXX", .{std.fs.path.dirname(out) orelse "/"}, 0);
    defer gpa.free(part);
    const part_fd = mkstemp(part.ptr);
    if (part_fd < 0) return error.WriteFailed;
    errdefer _ = std.c.unlink(part);
    if (std.c.fchmod(part_fd, 0o666 & ~currentUmask()) != 0 or std.c.close(part_fd) != 0) return error.WriteFailed;
    // Which file that is, so the archive is never packed into itself, whatever
    // folder the items come from and whatever they are called.
    const own = fileIdentity(part) orelse return error.WriteFailed;
    if (archive_write_open_filename(w, part) != ok) return error.WriteFailed;

    for (names) |name| {
        const name_z = try gpa.dupeSentinel(u8, name, 0);
        defer gpa.free(name_z);
        const disk = archive_read_disk_new() orelse return error.OutOfMemory;
        defer _ = archive_read_free(disk);
        _ = archive_read_disk_set_standard_lookup(disk);
        if (archive_read_disk_open(disk, name_z) != ok) return error.OpenFailed;
        const entry = archive_entry_new() orelse return error.OutOfMemory;
        defer archive_entry_free(entry);
        while (true) {
            const r = archive_read_next_header2(disk, entry);
            if (r == eof) break;
            if (r < warn) {
                // Failed, not fatal: this one entry cannot be read (no right to it); the walk goes on.
                if (r <= fatal) return error.Damaged;
                report.add(if (archive_entry_pathname(entry)) |named| std.mem.span(named) else name, "cannot be read");
                _ = archive_entry_clear(entry);
                continue;
            }
            _ = archive_read_disk_descend(disk);
            const path = archive_entry_pathname(entry) orelse continue;
            if (fileIdentity(path)) |id| if (id.eql(own)) {
                _ = archive_entry_clear(entry);
                continue;
            };
            // A file that may not be read would leave a header with no data.
            if ((archive_entry_filetype(entry) & ae_ifmt) == ae_ifreg and std.c.access(path, 4) != 0) {
                report.add(std.mem.span(path), "cannot be read");
                _ = archive_entry_clear(entry);
                continue;
            }
            // 7z holds names as UTF-16: other bytes would be replaced, and the name lost.
            if (format == .sevenz and !std.unicode.utf8ValidateSlice(std.mem.span(path))) {
                report.add(std.mem.span(path), "its name is not UTF-8, which 7z cannot store");
                _ = archive_entry_clear(entry);
                continue;
            }
            const header = archive_write_header(w, entry);
            if (header < warn) {
                // Failed (not fatal) means only this entry was refused: the archive is still usable.
                if (header <= fatal or diskFailed(w)) return error.WriteFailed;
                report.add(std.mem.span(path), "cannot be stored in this kind of archive");
                _ = archive_entry_clear(entry);
                continue;
            }
            if ((archive_entry_filetype(entry) & ae_ifmt) == ae_ifreg and archive_entry_size(entry) > 0) {
                // A sparse file's holes are not handed over: each block says
                // where it belongs, and an archive needs the zeros between.
                var at: u64 = 0;
                while (true) {
                    var buf: ?*const anyopaque = null;
                    var len: usize = 0;
                    var offset: i64 = 0;
                    const rr = archive_read_data_block(disk, &buf, &len, &offset);
                    if (rr == eof) break;
                    if (rr < warn) return error.Damaged;
                    // Less than was already written means the file changed under us.
                    if (offset < 0 or @as(u64, @intCast(offset)) < at) return error.Damaged;
                    try writeZeros(w, @as(u64, @intCast(offset)) - at);
                    try writeAll(w, @as([*]const u8, @ptrCast(buf orelse continue))[0..len]);
                    at = @as(u64, @intCast(offset)) + len;
                }
                // And the hole at the end, if there is one.
                const size: u64 = @intCast(archive_entry_size(entry));
                if (at < size) try writeZeros(w, size - at);
            }
            if (archive_write_finish_entry(w) < warn) return error.WriteFailed;
            // Fresh entry for the next header.
            _ = archive_entry_clear(entry);
        }
    }
    if (archive_write_close(w) != ok) return error.WriteFailed;
    try publish(part, out_z);
    return report;
}

fn writeAll(w: *Archive, bytes: []const u8) !void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = archive_write_data(w, rest.ptr, rest.len);
        // Taking nothing means the entry is full: the file grew meanwhile.
        if (n <= 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

const zeros: [64 * 1024]u8 = @splat(0);

fn writeZeros(w: *Archive, count: u64) !void {
    var left = count;
    while (left > 0) {
        const n: usize = @intCast(@min(left, zeros.len));
        try writeAll(w, zeros[0..n]);
        left -= n;
    }
}

const Identity = struct {
    device: u64,
    inode: u64,

    fn eql(a: Identity, b: Identity) bool {
        return a.device == b.device and a.inode == b.inode;
    }
};

fn fileIdentity(path: [*:0]const u8) ?Identity {
    const linux = std.os.linux;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(std.c.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .INO = true }, &st)) != .SUCCESS) return null;
    return .{ .device = (@as(u64, st.dev_major) << 32) | st.dev_minor, .inode = st.ino };
}
extern fn archive_entry_clear(*Entry) ?*Entry;

pub fn version() []const u8 {
    return std.mem.span(archive_version_string());
}

const glib = @import("glib2");

fn writeTestFile(dir: []const u8, name: []const u8, text: []const u8) !void {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ dir, name }, 0);
    defer std.testing.allocator.free(path);
    if (glib.fileSetContents(path, text.ptr, @intCast(text.len), null) == 0) return error.WriteFailed;
}

fn readTestFile(dir: []const u8, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ dir, name }, 0);
    defer std.testing.allocator.free(path);
    var data: [*]u8 = undefined;
    var len: usize = 0;
    if (glib.fileGetContents(path, &data, &len, null) == 0) return error.ReadFailed;
    defer glib.free(data);
    return std.testing.allocator.dupe(u8, data[0..len]);
}

test "every format packs and unpacks again, keeping folders and file contents" {
    const root = glib.Dir.makeTmp("dkde-arc-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    defer removeWork(root);
    const base = std.mem.span(root);
    const src = try std.fmt.allocPrint(std.testing.allocator, "{s}/src", .{base});
    defer std.testing.allocator.free(src);
    const nested = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/src/sub", .{base}, 0);
    defer std.testing.allocator.free(nested);
    _ = glib.mkdirWithParents(nested, 0o755);
    try writeTestFile(src, "a file.txt", "hello");
    try writeTestFile(nested, "b.txt", "deep");

    for ([_]Format{ .zip, .tar_gz, .tar_xz, .tar_zst, .sevenz }) |format| {
        const out = try std.fmt.allocPrint(std.testing.allocator, "{s}/out{s}", .{ base, extension(format) });
        defer std.testing.allocator.free(out);
        const dest = try std.fmt.allocPrint(std.testing.allocator, "{s}/x{s}", .{ base, extension(format) });
        defer std.testing.allocator.free(dest);
        _ = try packAll(std.testing.allocator, format, out, src, &.{ "a file.txt", "sub" });
        _ = try extractAll(std.testing.allocator, out, dest);
        const a = try readTestFile(dest, "a file.txt");
        defer std.testing.allocator.free(a);
        try std.testing.expectEqualStrings("hello", a);
        const sub = try std.fmt.allocPrint(std.testing.allocator, "{s}/sub", .{dest});
        defer std.testing.allocator.free(sub);
        const b = try readTestFile(sub, "b.txt");
        defer std.testing.allocator.free(b);
        try std.testing.expectEqualStrings("deep", b);
    }
}

test "names that are not ASCII survive every format, and a zip says they are UTF-8" {
    useUtf8Names();
    const alloc = std.testing.allocator;
    const root = glib.Dir.makeTmp("dkde-arc-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    defer removeWork(root);
    const base = std.mem.span(root);
    const src = try std.fmt.allocPrint(alloc, "{s}/src", .{base});
    defer alloc.free(src);
    const nested = try std.fmt.allocPrintSentinel(alloc, "{s}/src/dossi\u{e9}r", .{base}, 0);
    defer alloc.free(nested);
    _ = glib.mkdirWithParents(nested, 0o755);
    try writeTestFile(src, "caf\u{e9}.txt", "hello");
    try writeTestFile(nested, "\u{65e5}.txt", "deep");

    for ([_]Format{ .zip, .tar_gz, .tar_xz, .tar_zst, .sevenz }) |format| {
        const out = try std.fmt.allocPrint(alloc, "{s}/out{s}", .{ base, extension(format) });
        defer alloc.free(out);
        const dest = try std.fmt.allocPrint(alloc, "{s}/x{s}", .{ base, extension(format) });
        defer alloc.free(dest);
        const packed_report = try packAll(alloc, format, out, src, &.{ "caf\u{e9}.txt", "dossi\u{e9}r" });
        try std.testing.expectEqual(@as(u64, 0), packed_report.skipped);
        const unpacked = try extractAll(alloc, out, dest);
        try std.testing.expectEqual(@as(u64, 0), unpacked.skipped);
        const a = try readTestFile(dest, "caf\u{e9}.txt");
        defer alloc.free(a);
        try std.testing.expectEqualStrings("hello", a);
        const sub = try std.fmt.allocPrint(alloc, "{s}/dossi\u{e9}r", .{dest});
        defer alloc.free(sub);
        const b = try readTestFile(sub, "\u{65e5}.txt");
        defer alloc.free(b);
        try std.testing.expectEqualStrings("deep", b);
        if (format == .zip) {
            const bytes = try readTestFile(base, "out.zip");
            defer alloc.free(bytes);
            // General-purpose flag bit 11 of the first local header.
            try std.testing.expect(std.mem.readInt(u16, bytes[6..8], .little) & 0x800 != 0);
        }
    }
}

extern fn mkfifo(path: [*:0]const u8, mode: c_uint) c_int;

test "a fifo (zip) and a file that cannot be read are left out and named, the rest is packed" {
    const root = glib.Dir.makeTmp("dkde-arc-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    defer removeWork(root);
    const base = std.mem.span(root);
    const src = try std.fmt.allocPrint(std.testing.allocator, "{s}/proj", .{base});
    defer std.testing.allocator.free(src);
    const src_z = try std.testing.allocator.dupeSentinel(u8, src, 0);
    defer std.testing.allocator.free(src_z);
    _ = glib.mkdirWithParents(src_z, 0o755);
    try writeTestFile(src, "a.txt", "hello");
    const fifo = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/pipe", .{src}, 0);
    defer std.testing.allocator.free(fifo);
    if (mkfifo(fifo, 0o600) != 0) return error.SkipZigTest;
    try writeTestFile(src, "secret.txt", "no");
    const secret = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/secret.txt", .{src}, 0);
    defer std.testing.allocator.free(secret);
    _ = std.c.chmod(secret, 0o000);
    const readable = std.c.access(secret, 4) == 0; // running as root: nothing is unreadable

    const out = try std.fmt.allocPrint(std.testing.allocator, "{s}/out.zip", .{base});
    defer std.testing.allocator.free(out);
    const dest = try std.fmt.allocPrint(std.testing.allocator, "{s}/x", .{base});
    defer std.testing.allocator.free(dest);
    const report = try packAll(std.testing.allocator, .zip, out, base, &.{"proj"});
    try std.testing.expectEqual(@as(u64, if (readable) 1 else 2), report.skipped);
    var buffer: [1600]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, report.messageAs(&buffer, "Packed").?, "pipe") != null);
    _ = try extractAll(std.testing.allocator, out, dest);
    const sub = try std.fmt.allocPrint(std.testing.allocator, "{s}/proj", .{dest});
    defer std.testing.allocator.free(sub);
    const a = try readTestFile(sub, "a.txt");
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualStrings("hello", a);
    _ = std.c.chmod(secret, 0o600);
}

test "sparse files come out of every format byte for byte" {
    const root = glib.Dir.makeTmp("dkde-arc-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    defer removeWork(root);
    const base = std.mem.span(root);
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    const src = try std.fmt.allocPrintSentinel(alloc, "{s}/src", .{base}, 0);
    defer alloc.free(src);
    _ = glib.mkdirWithParents(src, 0o755);

    // Holes in the middle and at the end, as in a disk image.
    const size = 8 << 20;
    const path = try std.fmt.allocPrint(alloc, "{s}/disk.img", .{src});
    defer alloc.free(path);
    {
        var file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        try file.writePositionalAll(io, "start", 0);
        try file.writePositionalAll(io, "middle", 4 << 20);
        try file.setLength(io, size);
    }
    const want = try alloc.alloc(u8, size);
    defer alloc.free(want);
    @memset(want, 0);
    @memcpy(want[0..5], "start");
    @memcpy(want[4 << 20 ..][0..6], "middle");

    for ([_]Format{ .zip, .tar_gz, .tar_xz, .tar_zst, .sevenz }) |format| {
        const out = try std.fmt.allocPrint(alloc, "{s}/s{s}", .{ base, extension(format) });
        defer alloc.free(out);
        const dest = try std.fmt.allocPrint(alloc, "{s}/y-{s}", .{ base, @tagName(format) });
        defer alloc.free(dest);
        _ = try packAll(alloc, format, out, src, &.{"disk.img"});
        _ = try extractAll(alloc, out, dest);
        const got = try readTestFile(dest, "disk.img");
        defer alloc.free(got);
        try std.testing.expectEqual(want.len, got.len);
        try std.testing.expect(std.mem.eql(u8, want, got));
    }
}

test "a missing or damaged archive fails and leaves nothing behind" {
    const root = glib.Dir.makeTmp("dkde-arc-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    defer removeWork(root);
    const base = std.mem.span(root);
    const bad = try std.fmt.allocPrint(std.testing.allocator, "{s}/bad.zip", .{base});
    defer std.testing.allocator.free(bad);
    try writeTestFile(base, "bad.zip", "this is not an archive at all");
    const dest = try std.fmt.allocPrint(std.testing.allocator, "{s}/out", .{base});
    defer std.testing.allocator.free(dest);
    try std.testing.expectError(error.OpenFailed, extractAll(std.testing.allocator, bad, dest));
    // Neither the destination nor a work folder is left: only the file itself.
    try std.testing.expectEqual(@as(usize, 1), try countIn(base));
}

fn countIn(dir: []const u8) !usize {
    const z = try std.testing.allocator.dupeSentinel(u8, dir, 0);
    defer std.testing.allocator.free(z);
    const d = glib.Dir.open(z, 0, null) orelse return error.OpenFailed;
    defer d.close();
    var n: usize = 0;
    while (@as(?[*:0]const u8, d.readName()) != null) n += 1;
    return n;
}

test "files that happen to be named like work files are left alone" {
    const root = glib.Dir.makeTmp("dkde-arc-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    defer removeWork(root);
    const base = std.mem.span(root);
    const alloc = std.testing.allocator;
    const src = try std.fmt.allocPrintSentinel(alloc, "{s}/bob's", .{base}, 0);
    defer alloc.free(src);
    const theirs = try std.fmt.allocPrintSentinel(alloc, "{s}/project.part", .{base}, 0);
    defer alloc.free(theirs);
    _ = glib.mkdirWithParents(src, 0o755);
    _ = glib.mkdirWithParents(theirs, 0o755);
    try writeTestFile(src, "a.txt", "alpha");
    try writeTestFile(theirs, "notes.txt", "mine");
    try writeTestFile(base, "docs.zip.part", "an unfinished download");

    const zip = try std.fmt.allocPrint(alloc, "{s}/docs.zip", .{base});
    defer alloc.free(zip);
    _ = try packAll(alloc, .zip, zip, src, &.{"a.txt"});
    const dest = try std.fmt.allocPrint(alloc, "{s}/project", .{base});
    defer alloc.free(dest);
    _ = try extractAll(alloc, zip, dest);

    const kept = try readTestFile(base, "docs.zip.part");
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("an unfinished download", kept);
    const mine = try readTestFile(theirs, "notes.txt");
    defer alloc.free(mine);
    try std.testing.expectEqualStrings("mine", mine);
    // A destination that appeared meanwhile is not replaced.
    try std.testing.expectError(error.WriteFailed, extractAll(alloc, zip, dest));
    try std.testing.expectError(error.WriteFailed, packAll(alloc, .zip, zip, src, &.{"a.txt"}));
    // bob's, project.part, docs.zip.part, docs.zip, project
    try std.testing.expectEqual(@as(usize, 5), try countIn(base));
}

test "an item named like the archive is packed, and the archive never is" {
    const root = glib.Dir.makeTmp("dkde-arc-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    defer removeWork(root);
    const base = std.mem.span(root);
    const alloc = std.testing.allocator;
    const src = try std.fmt.allocPrintSentinel(alloc, "{s}/sub", .{base}, 0);
    defer alloc.free(src);
    _ = glib.mkdirWithParents(src, 0o755);
    try writeTestFile(src, "Archive.zip", "not really a zip");
    try writeTestFile(src, "notes.txt", "notes");

    // Written beside the folder the items are in, as search results are.
    const out = try std.fmt.allocPrint(alloc, "{s}/Archive.zip", .{base});
    defer alloc.free(out);
    _ = try packAll(alloc, .zip, out, src, &.{ "Archive.zip", "notes.txt" });
    const first = try std.fmt.allocPrint(alloc, "{s}/first", .{base});
    defer alloc.free(first);
    _ = try extractAll(alloc, out, first);
    try std.testing.expectEqual(@as(usize, 2), try countIn(first));

    // Packing the folder the archive is written into leaves the archive out.
    const whole = try std.fmt.allocPrint(alloc, "{s}/all.tar.gz", .{src});
    defer alloc.free(whole);
    _ = try packAll(alloc, .tar_gz, whole, base, &.{"sub"});
    const second = try std.fmt.allocPrint(alloc, "{s}/second", .{base});
    defer alloc.free(second);
    _ = try extractAll(alloc, whole, second);
    const inside = try std.fmt.allocPrint(alloc, "{s}/sub", .{second});
    defer alloc.free(inside);
    try std.testing.expectEqual(@as(usize, 2), try countIn(inside));
}

// ---- hostile archives ---------------------------------------------------------------------------

extern fn archive_write_set_options(*Archive, [*:0]const u8) c_int;
extern fn archive_write_set_passphrase(*Archive, [*:0]const u8) c_int;
extern fn archive_entry_set_pathname(*Entry, [*:0]const u8) void;
extern fn archive_entry_set_filetype(*Entry, c_uint) void;
extern fn archive_entry_set_size(*Entry, i64) void;
extern fn archive_entry_set_symlink(*Entry, [*:0]const u8) void;
extern fn archive_entry_set_hardlink(*Entry, [*:0]const u8) void;

const Item = struct {
    name: [:0]const u8,
    data: []const u8 = "x",
    symlink: ?[:0]const u8 = null,
    hardlink: ?[:0]const u8 = null,
    folder: bool = false,
    perm: c_uint = 0o644,
};

/// A scratch folder with "outside/keep" and "victim", beside which hostile archives are unpacked. All
/// they try to reach is inside it.
const Hostile = struct {
    arena: std.heap.ArenaAllocator,
    root: [*:0]u8,

    fn init() !Hostile {
        const root = glib.Dir.makeTmp("dkde-arc-XXXXXX", null) orelse return error.NoTmp;
        var self: Hostile = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .root = root };
        if (glib.mkdirWithParents(try self.path("outside"), 0o755) != 0) return error.NoFolder;
        try writeTestFile(std.mem.span(root), "outside/keep", "keep");
        try writeTestFile(std.mem.span(root), "victim", "victim");
        return self;
    }

    fn deinit(self: *Hostile) void {
        removeWork(self.root);
        glib.free(self.root);
        self.arena.deinit();
    }

    fn path(self: *Hostile, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(self.arena.allocator(), "{s}/{s}", .{ std.mem.span(self.root), name }, 0);
    }

    /// Writes `items` as the archive `name` and returns its path.
    fn make(self: *Hostile, name: []const u8, items: []const Item, password: ?[*:0]const u8) ![:0]u8 {
        const out = try self.path(name);
        const w = archive_write_new() orelse return error.OutOfMemory;
        defer _ = archive_write_free(w);
        if (password) |secret| {
            _ = archive_write_set_format_zip(w);
            if (archive_write_set_options(w, "zip:encryption=zipcrypt") != ok or archive_write_set_passphrase(w, secret) != ok) return error.SkipZigTest;
        } else _ = archive_write_set_format_pax_restricted(w);
        if (archive_write_open_filename(w, out) != ok) return error.WriteFailed;
        for (items) |item| {
            const e = archive_entry_new() orelse return error.OutOfMemory;
            defer archive_entry_free(e);
            archive_entry_set_pathname(e, item.name);
            archive_entry_set_perm(e, item.perm);
            const plain = !item.folder and item.symlink == null and item.hardlink == null;
            archive_entry_set_filetype(e, if (item.folder) 0o040000 else if (item.symlink != null) 0o120000 else ae_ifreg);
            archive_entry_set_size(e, if (plain) @intCast(item.data.len) else 0);
            if (item.symlink) |to| archive_entry_set_symlink(e, to);
            if (item.hardlink) |to| archive_entry_set_hardlink(e, to);
            if (archive_write_header(w, e) < warn) return error.WriteFailed;
            if (plain) try writeAll(w, item.data);
        }
        if (archive_write_close(w) != ok) return error.WriteFailed;
        return out;
    }

    fn kind(self: *Hostile, name: []const u8) !gio.FileType {
        const f = gio.File.newForPath(try self.path(name));
        defer f.as(gobject.Object).unref();
        return f.queryFileType(.{ .nofollow_symlinks = true }, null);
    }

    fn expect(self: *Hostile, name: []const u8, text: []const u8) !void {
        const got = try readTestFile(std.mem.span(self.root), name);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(text, got);
    }

    /// Nothing around the destination has changed or appeared.
    fn expectUntouched(self: *Hostile, entries: usize) !void {
        try self.expect("victim", "victim");
        try self.expect("outside/keep", "keep");
        // A hard link to it from inside the destination would let it be changed from there.
        for ([_][]const u8{ "victim", "outside/keep" }) |name| {
            const linux = std.os.linux;
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(std.c.AT.FDCWD, try self.path(name), linux.AT.SYMLINK_NOFOLLOW, .{ .NLINK = true }, &st)) != .SUCCESS) return error.NoStat;
            try std.testing.expectEqual(@as(u32, 1), st.nlink);
        }
        try std.testing.expectEqual(@as(usize, 1), try countIn(try self.path("outside")));
        try std.testing.expectEqual(entries, try countIn(std.mem.span(self.root)));
    }
};

test "nothing is written outside the destination" {
    var h = try Hostile.init();
    defer h.deinit();
    const bad = try h.make("bad.tar", &.{
        .{ .name = "../escaped", .data = "bad" },
        .{ .name = try h.path("absolute"), .data = "bad" },
        .{ .name = "out", .symlink = try h.path("outside") },
        .{ .name = "out/through", .data = "bad" },
        .{ .name = "up", .symlink = "../outside" },
        .{ .name = "up/through-up", .data = "bad" },
        .{ .name = "hard", .hardlink = "../victim" },
        .{ .name = "hard-absolute", .hardlink = try h.path("victim") },
        .{ .name = "ok", .data = "fine" },
    }, null);
    const report = try extractAll(std.testing.allocator, bad, try h.path("dest"));
    try h.expect("dest/ok", "fine");
    // The archive, the destination, "outside" and "victim".
    try h.expectUntouched(4);
    try std.testing.expect(report.skipped >= 4);
    for ([_][]const u8{ "dest/up", "dest/hard", "dest/hard-absolute" }) |name| {
        if (try h.kind(name) == .symbolic_link) return error.OutwardLinkKept;
    }
}

test "links that lead out are removed, by whatever route, and the others kept" {
    var h = try Hostile.init();
    defer h.deinit();
    const bad = try h.make("links.tar", &.{
        .{ .name = "sub", .folder = true, .perm = 0o755 },
        .{ .name = "sub/file", .data = "inside" },
        .{ .name = "absolute", .symlink = "/etc/hostname" },
        .{ .name = "relative", .symlink = "../victim" },
        .{ .name = "sub/deep", .symlink = "../../victim" },
        // "here/.." reads as the folder itself, but "here" is a link, and above it is outside.
        .{ .name = "here", .symlink = "." },
        .{ .name = "through", .symlink = "here/../victim" },
        .{ .name = "loop", .symlink = "loop" },
        .{ .name = "good", .symlink = "sub/file" },
        .{ .name = "sub/good-up", .symlink = "../sub/file" },
        .{ .name = "not-yet", .symlink = "sub/missing" },
    }, null);
    const report = try extractAll(std.testing.allocator, bad, try h.path("dest"));
    for ([_][]const u8{ "dest/absolute", "dest/relative", "dest/sub/deep", "dest/through", "dest/loop" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try std.testing.expectEqual(gio.FileType.unknown, try h.kind(name));
    }
    for ([_][]const u8{ "dest/here", "dest/good", "dest/sub/good-up", "dest/not-yet" }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try std.testing.expectEqual(gio.FileType.symbolic_link, try h.kind(name));
    }
    try std.testing.expectEqual(@as(u64, 5), report.skipped);
    var buffer: [1600]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, report.message(&buffer).?, "5 items were left out") != null);
}

test "a folder with no permissions does not hide a link that leads out" {
    var h = try Hostile.init();
    defer h.deinit();
    const bad = try h.make("closed.tar", &.{
        .{ .name = "d", .folder = true, .perm = 0 },
        .{ .name = "d/l", .symlink = "../../../victim/secret" },
        .{ .name = "d/f", .data = "inside" },
    }, null);
    const report = try extractAll(std.testing.allocator, bad, try h.path("dest"));
    try std.testing.expectEqual(gio.FileType.unknown, try h.kind("dest/d/l"));
    try std.testing.expectEqual(gio.FileType.regular, try h.kind("dest/d/f"));
    try std.testing.expectEqual(@as(u64, 1), report.skipped);
    // The owner can enter what the archive made.
    const mode = try modeOf(try h.path("dest/d"));
    try std.testing.expect(mode & 0o700 == 0o700);
}

fn modeOf(path: [*:0]const u8) !u32 {
    const linux = std.os.linux;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(std.c.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true }, &st)) != .SUCCESS) return error.NoStat;
    return st.mode & 0o7777;
}

test "setuid, setgid and write access for others are not kept" {
    var h = try Hostile.init();
    defer h.deinit();
    const bad = try h.make("modes.tar", &.{
        .{ .name = "setuid", .perm = 0o4755 },
        .{ .name = "setgid", .perm = 0o2755 },
        .{ .name = "everyone", .perm = 0o666 },
        .{ .name = "private", .perm = 0o600 },
        .{ .name = "folder", .folder = true, .perm = 0o1777 },
    }, null);
    _ = try extractAll(std.testing.allocator, bad, try h.path("dest"));
    try std.testing.expectEqual(@as(u32, 0o755), try modeOf(try h.path("dest/setuid")));
    try std.testing.expectEqual(@as(u32, 0o755), try modeOf(try h.path("dest/setgid")));
    try std.testing.expectEqual(@as(u32, 0o644), try modeOf(try h.path("dest/everyone")));
    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(try h.path("dest/private")));
    try std.testing.expectEqual(@as(u32, 0o755), try modeOf(try h.path("dest/folder")));
}

test "entries that cannot be written are named, not silently dropped" {
    var h = try Hostile.init();
    defer h.deinit();
    const long_name: [300:0]u8 = @splat('n');
    const long: [:0]const u8 = &long_name;
    const bad = try h.make("partial.tar", &.{ .{ .name = "a" }, .{ .name = "a/under-a-file" }, .{ .name = long }, .{ .name = "ok", .data = "fine" } }, null);
    const report = try extractAll(std.testing.allocator, bad, try h.path("dest"));
    try h.expect("dest/ok", "fine");
    try std.testing.expectEqual(@as(u64, 2), report.skipped);
    var buffer: [1600]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, report.message(&buffer).?, "a/under-a-file") != null);
}

test "the size and entry limits stop an unpack and leave nothing" {
    var h = try Hostile.init();
    defer h.deinit();
    const big = try h.make("big.tar", &.{ .{ .name = "one", .data = "0123456789" }, .{ .name = "two", .data = "0123456789" }, .{ .name = "three", .data = "x" } }, null);
    const dest = try h.path("dest");
    try std.testing.expectError(error.TooBig, extractWithin(std.testing.allocator, big, dest, .{ .bytes = 20 }));
    try std.testing.expectError(error.TooBig, extractWithin(std.testing.allocator, big, dest, .{ .entries = 2 }));
    try h.expectUntouched(3);
    _ = try extractWithin(std.testing.allocator, big, dest, .{ .bytes = 21, .entries = 3 });
}

test "a text list of files is not unpacked as an archive" {
    var h = try Hostile.init();
    defer h.deinit();
    try writeTestFile(std.mem.span(h.root), "m.tar", "#mtree\n./grab type=link link=/etc/hostname\n");
    try std.testing.expectError(error.OpenFailed, extractAll(std.testing.allocator, try h.path("m.tar"), try h.path("dest")));
    try h.expectUntouched(3);
}

test "an encrypted archive is refused and leaves nothing" {
    var h = try Hostile.init();
    defer h.deinit();
    const locked = try h.make("locked.zip", &.{.{ .name = "secret", .data = "hidden" }}, "password");
    try std.testing.expectError(error.PasswordNeeded, extractAll(std.testing.allocator, locked, try h.path("dest")));
    try h.expectUntouched(3);
}
