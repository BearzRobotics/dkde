// SPDX-License-Identifier: GPL-2.0-or-later
//! MD5, SHA-1, SHA-256 and SHA-512 of a file, worked out on a thread of its own (a big file or a slow drive
//! never stops the window) and shown in the Properties dialog. The hashing is plain `std.crypto`, so it is
//! tested against the published test vectors without any window.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const common = @import("common");

const Md5 = std.crypto.hash.Md5;
const Sha1 = std.crypto.hash.Sha1;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha512 = std.crypto.hash.sha2.Sha512;

pub const Sums = struct {
    md5: [32]u8 = undefined,
    sha1: [40]u8 = undefined,
    sha256: [64]u8 = undefined,
    sha512: [128]u8 = undefined,
};

/// All four hashes fed from the same chunks.
pub const Hasher = struct {
    md5: Md5 = Md5.init(.{}),
    sha1: Sha1 = Sha1.init(.{}),
    sha256: Sha256 = Sha256.init(.{}),
    sha512: Sha512 = Sha512.init(.{}),

    pub fn update(self: *Hasher, chunk: []const u8) void {
        self.md5.update(chunk);
        self.sha1.update(chunk);
        self.sha256.update(chunk);
        self.sha512.update(chunk);
    }

    pub fn final(self: *Hasher) Sums {
        var sums: Sums = .{};
        var raw5: [Md5.digest_length]u8 = undefined;
        var raw1: [Sha1.digest_length]u8 = undefined;
        var raw256: [Sha256.digest_length]u8 = undefined;
        var raw512: [Sha512.digest_length]u8 = undefined;
        self.md5.final(&raw5);
        self.sha1.final(&raw1);
        self.sha256.final(&raw256);
        self.sha512.final(&raw512);
        _ = std.fmt.bufPrint(&sums.md5, "{x}", .{&raw5}) catch unreachable;
        _ = std.fmt.bufPrint(&sums.sha1, "{x}", .{&raw1}) catch unreachable;
        _ = std.fmt.bufPrint(&sums.sha256, "{x}", .{&raw256}) catch unreachable;
        _ = std.fmt.bufPrint(&sums.sha512, "{x}", .{&raw512}) catch unreachable;
        return sums;
    }
};

/// Which of the sums `pasted` is: the first word of it (so "hash  file" lines from sha256sum work),
/// ignoring case, or null when it is none of them (or is empty).
pub fn which(sums: *const Sums, pasted: []const u8) ?[]const u8 {
    const word = std.mem.sliceTo(std.mem.trim(u8, pasted, " \t\r\n"), ' ');
    const first = std.mem.sliceTo(word, '\t');
    if (first.len == 0) return null;
    const names = [_][]const u8{ "MD5", "SHA-1", "SHA-256", "SHA-512" };
    const values = [_][]const u8{ &sums.md5, &sums.sha1, &sums.sha256, &sums.sha512 };
    for (names, values) |name, value| if (std.ascii.eqlIgnoreCase(first, value)) return name;
    return null;
}

pub const Result = struct {
    sums: ?Sums = null,
    /// The file could not be read to its end (or the work was stopped).
    failed: bool = false,
};

/// Reads `file` through and hashes it. `cancel` is looked at between chunks.
pub fn hashFile(file: *gio.File, cancel: *const std.atomic.Value(bool), result: *Result) void {
    const stream = file.read(null, null) orelse {
        result.failed = true;
        return;
    };
    defer {
        _ = stream.as(gio.InputStream).close(null, null);
        stream.as(gobject.Object).unref();
    }
    var hasher: Hasher = .{};
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        if (cancel.load(.acquire)) {
            result.failed = true;
            return;
        }
        var err: ?*glib.Error = null;
        const n = stream.as(gio.InputStream).read(&buf, buf.len, null, &err);
        if (n < 0) {
            if (err) |e| e.free();
            result.failed = true;
            return;
        }
        if (n == 0) break;
        hasher.update(buf[0..@intCast(n)]);
    }
    result.sums = hasher.final();
}

/// A run on its own thread; used as `dirsize.Handle` is: the caller keeps the pointer until `done` has
/// been called or it has called `abandon`, both on the main thread.
pub const Handle = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    result: Result = .{},
    file: *gio.File,
    data: ?*anyopaque,
    done: ?*const fn (*anyopaque, *const Result) void,
    app: ?*gio.Application,

    pub fn abandon(self: *Handle) void {
        self.cancel.store(true, .release);
        self.done = null;
        self.data = null;
    }

    fn thread(self: *Handle) void {
        hashFile(self.file, &self.cancel, &self.result);
        _ = glib.idleAdd(finish, self);
    }

    fn finish(raw: ?*anyopaque) callconv(.c) c_int {
        const self: *Handle = @ptrCast(@alignCast(raw.?));
        if (self.done) |done| done(self.data.?, &self.result);
        self.file.as(gobject.Object).unref();
        if (self.app) |app| app.release();
        std.heap.c_allocator.destroy(self);
        return 0;
    }
};

pub fn start(file: *gio.File, data: *anyopaque, done: *const fn (*anyopaque, *const Result) void) ?*Handle {
    const a = std.heap.c_allocator;
    const handle = a.create(Handle) catch return null;
    handle.* = .{ .file = @ptrCast(file.as(gobject.Object).ref()), .data = data, .done = done, .app = gio.Application.getDefault() };
    if (handle.app) |app| app.hold();
    const thread = std.Thread.spawn(.{}, Handle.thread, .{handle}) catch {
        if (handle.app) |app| app.release();
        file.as(gobject.Object).unref();
        a.destroy(handle);
        return null;
    };
    thread.detach();
    return handle;
}

// ---- tests ---------------------------------------------------------------------------------------

test "hashes of the published test vectors" {
    var h: Hasher = .{};
    h.update("abc");
    const s = h.final();
    try std.testing.expectEqualStrings("900150983cd24fb0d6963f7d28e17f72", &s.md5);
    try std.testing.expectEqualStrings("a9993e364706816aba3e25717850c26c9cd0d89d", &s.sha1);
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &s.sha256);
    try std.testing.expectEqualStrings("ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f", &s.sha512);

    var empty: Hasher = .{};
    const e = empty.final();
    try std.testing.expectEqualStrings("d41d8cd98f00b204e9800998ecf8427e", &e.md5);
    try std.testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &e.sha256);
}

test "a file is hashed as it reads, and a missing one fails" {
    const root = glib.Dir.makeTmp("dkde-sum-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    defer common.testtmp.wipe(root);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, "{s}/f", .{std.mem.span(root)}, 0);
    if (glib.fileSetContents(path, "abc", 3, null) == 0) return error.WriteFailed;
    const file = gio.File.newForPath(path);
    defer file.as(gobject.Object).unref();
    var cancel: std.atomic.Value(bool) = .init(false);
    var result: Result = .{};
    hashFile(file, &cancel, &result);
    try std.testing.expect(!result.failed);
    try std.testing.expectEqualStrings("900150983cd24fb0d6963f7d28e17f72", &result.sums.?.md5);

    const missing = try std.fmt.bufPrintSentinel(&buf, "{s}/nope", .{std.mem.span(root)}, 0);
    const gone = gio.File.newForPath(missing);
    defer gone.as(gobject.Object).unref();
    var failed: Result = .{};
    hashFile(gone, &cancel, &failed);
    try std.testing.expect(failed.failed and failed.sums == null);

    cancel.store(true, .release);
    var stopped: Result = .{};
    hashFile(file, &cancel, &stopped);
    try std.testing.expect(stopped.failed);
}

fn fuzzChunks(_: void, smith: *std.testing.Smith) anyerror!void {
    var data: [600]u8 = undefined;
    const len = smith.slice(&data);
    const bytes = data[0..len];
    var whole: Hasher = .{};
    whole.update(bytes);
    const expected = whole.final();
    // The same bytes in pieces of any size must give the same sums.
    var piecewise: Hasher = .{};
    var at: usize = 0;
    var step: usize = 1;
    while (at < bytes.len) {
        const n = @min(step, bytes.len - at);
        piecewise.update(bytes[at .. at + n]);
        at += n;
        step = step * 3 % 97 + 1;
    }
    const got = piecewise.final();
    try std.testing.expectEqualSlices(u8, &expected.md5, &got.md5);
    try std.testing.expectEqualSlices(u8, &expected.sha1, &got.sha1);
    try std.testing.expectEqualSlices(u8, &expected.sha256, &got.sha256);
    try std.testing.expectEqualSlices(u8, &expected.sha512, &got.sha512);
}

test "fuzz: hashing in pieces gives the hash of the whole" {
    try std.testing.fuzz({}, fuzzChunks, .{ .corpus = &.{ "", "abc", "The quick brown fox jumps over the lazy dog" } });
}

test "a pasted checksum is matched to its kind, however it is written" {
    var h: Hasher = .{};
    h.update("abc");
    const s = h.final();
    try std.testing.expectEqualStrings("MD5", which(&s, "900150983CD24FB0D6963F7D28E17F72").?);
    try std.testing.expectEqualStrings("SHA-1", which(&s, "  a9993e364706816aba3e25717850c26c9cd0d89d \n").?);
    try std.testing.expectEqualStrings("SHA-256", which(&s, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  file.iso").?);
    try std.testing.expect(which(&s, "") == null);
    try std.testing.expect(which(&s, "900150983cd24fb0d6963f7d28e17f7") == null); // one short
    try std.testing.expect(which(&s, "900150983cd24fb0d6963f7d28e17f72x") == null);
}

fn fuzzWhich(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [200]u8 = undefined;
    const len = smith.slice(&buf);
    var h: Hasher = .{};
    h.update("abc");
    const s = h.final();
    // Anything that matches must really be one of the four sums (first word, any case).
    if (which(&s, buf[0..len])) |name| {
        const word = std.mem.sliceTo(std.mem.sliceTo(std.mem.trim(u8, buf[0..len], " \t\r\n"), ' '), '\t');
        try std.testing.expect(word.len == 32 or word.len == 40 or word.len == 64 or word.len == 128);
        try std.testing.expect(name.len >= 3);
    }
}

test "fuzz: only a real checksum matches" {
    try std.testing.fuzz({}, fuzzWhich, .{ .corpus = &.{ "", "900150983cd24fb0d6963f7d28e17f72", "x y", "\t\t" } });
}
