// SPDX-License-Identifier: GPL-2.0-or-later
//! Thumbnails for the icon views, from the freedesktop thumbnail cache (~/.cache/thumbnails): what other
//! programs already made is used, and pictures that have none get one, made on a thread of its own and
//! saved there for them in turn. Nothing here waits on the main loop: a request is queued, the newest
//! first (what is on screen), at most a few run at a time, and the picture appears when it is ready.
//! Only files on this computer are looked at, and only pictures below a size limit are decoded.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const pixbuf = @import("gdkpixbuf2");

const log = std.log.scoped(.files);

// ---- pure parts ------------------------------------------------------------------------------------

/// The sizes of the cache: "normal" is 128 pixels, "large" 256.
pub const normal_edge = 128;
pub const large_edge = 256;

/// The cache file for `uri`: "<root>/normal/<md5 of the URI>.png" (or "large"), as the specification
/// has it. Null when it does not fit. The name is 32 hex digits whatever the URI holds.
pub fn cachePath(buf: []u8, root: []const u8, uri: []const u8, large: bool) ?[]const u8 {
    var digest: [std.crypto.hash.Md5.digest_length]u8 = undefined;
    std.crypto.hash.Md5.hash(uri, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.fmt.bufPrint(buf, "{s}/{s}/{s}.png", .{ root, if (large) "large" else "normal", hex }) catch null;
}

/// Which cache size a picture of `px` pixels wants.
pub fn wantsLarge(px: i32) bool {
    return px > 96;
}

/// Whether a file of `bytes` bytes and `width` x `height` pixels may be decoded for a thumbnail.
pub fn withinLimits(bytes: u64, width: i64, height: i64, max_bytes: u64) bool {
    if (bytes > max_bytes or width <= 0 or height <= 0) return false;
    // About 100 megapixels is already 400 MB decoded.
    return width * height <= 100_000_000;
}

test "cachePath follows the specification's example" {
    var buf: [256]u8 = undefined;
    const path = cachePath(&buf, "/home/u/.cache/thumbnails", "file:///home/jens/photos/me.png", false).?;
    try std.testing.expectEqualStrings("/home/u/.cache/thumbnails/normal/c6ee772d9e49320e97ec29a7eb5b1697.png", path);
    const large = cachePath(&buf, "/c", "file:///x", true).?;
    try std.testing.expect(std.mem.startsWith(u8, large, "/c/large/") and std.mem.endsWith(u8, large, ".png"));
    var tiny: [8]u8 = undefined;
    try std.testing.expect(cachePath(&tiny, "/c", "file:///x", true) == null);
}

test "withinLimits refuses what is too big or has no size" {
    try std.testing.expect(withinLimits(1000, 640, 480, 50_000_000));
    try std.testing.expect(!withinLimits(60_000_000, 640, 480, 50_000_000));
    try std.testing.expect(!withinLimits(1000, 20000, 20000, 50_000_000));
    try std.testing.expect(!withinLimits(1000, 0, 480, 50_000_000));
    try std.testing.expect(!withinLimits(1000, -5, 480, 50_000_000));
}

fn fuzzCachePath(_: void, smith: *std.testing.Smith) anyerror!void {
    var raw: [300]u8 = undefined;
    const len = smith.slice(&raw);
    var buf: [128]u8 = undefined;
    for ([_]bool{ false, true }) |large| {
        const path = cachePath(&buf, "/cache", raw[0..len], large) orelse continue;
        // Whatever the URI holds, the file is directly in one of the two folders, with a hex name.
        const prefix = if (large) "/cache/large/" else "/cache/normal/";
        try std.testing.expect(std.mem.startsWith(u8, path, prefix));
        const name = path[prefix.len..];
        try std.testing.expectEqual(@as(usize, 32 + 4), name.len);
        for (name[0..32]) |c| try std.testing.expect(std.ascii.isHex(c) and !std.ascii.isUpper(c));
        try std.testing.expectEqualStrings(".png", name[32..]);
    }
    _ = withinLimits(@as(u64, len) << 40, @as(i64, raw[0]) << 20, @as(i64, raw[1]) << 20, 1 << 30);
}

test "fuzz: cache paths from any address" {
    try std.testing.fuzz({}, fuzzCachePath, .{ .corpus = &.{ "", "file:///a/b.png", "file:///../../etc/passwd", "\x00\xff/\\..", "http://example.com/%00" } });
}

// ---- the loader ------------------------------------------------------------------------------------

/// Pictures are written here first and renamed into place; what a closed window left behind is removed
/// at the next start.
const tmp_dir_name = ".dkde-tmp";
const max_running = 6;
const max_queued = 256;
const max_textures = 300;
const max_failed = 4096;

const Request = struct {
    owner: *Thumbs,
    /// The picture the thumbnail is for; a reference is held.
    image: *gtk.Image,
    key: u64,
    src_path: [:0]u8,
    cache_path: [:0]u8,
    tmp_path: [:0]u8,
    uri: [:0]u8,
    /// The file's modification time, which the cache records and is checked against.
    mtime: u64,
    size: u64,
    large: bool,
    /// The cache file is known to be good (another program's): it is only read.
    ready: bool,
    max_bytes: u64,
    result: ?*pixbuf.Pixbuf = null,

    fn stillWanted(self: *const Request) bool {
        return keyOf(self.image) == @as(usize, @intCast(self.key));
    }

    fn destroy(self: *Request) void {
        const a = std.heap.c_allocator;
        self.image.as(gobject.Object).unref();
        a.free(self.src_path);
        a.free(self.cache_path);
        a.free(self.tmp_path);
        a.free(self.uri);
        a.destroy(self);
    }
};

pub const Thumbs = struct {
    enabled: bool = true,
    max_bytes: u64 = 50 * 1000 * 1000,
    /// ~/.cache/thumbnails
    root: []u8,
    pending: std.ArrayList(*Request) = .empty,
    running: u32 = 0,
    serial: u64 = 0,
    dead: bool = false,
    /// Ready textures by cache file and time, so scrolling back is instant. Main thread only.
    textures: std.StringHashMapUnmanaged(*gdk.Texture) = .empty,
    /// Cache file and time of pictures that could not be made into a thumbnail, so they are not tried again.
    failed: std.StringHashMapUnmanaged(void) = .empty,
    supported: std.StringHashMapUnmanaged(void) = .empty,

    const a = std.heap.c_allocator;
    const key_name = "dkde-thumb-key";

    pub fn create() ?*Thumbs {
        const self = a.create(Thumbs) catch return null;
        const cache = std.mem.span(glib.getUserCacheDir());
        const root = std.fmt.allocPrint(a, "{s}/thumbnails", .{cache}) catch {
            a.destroy(self);
            return null;
        };
        self.* = .{ .root = root };
        self.findSupported();
        self.removeOldTemporaries();
        return self;
    }

    /// Stops asking for more. What is still running ends first, and then the object is freed.
    pub fn destroy(self: *Thumbs) void {
        self.dead = true;
        for (self.pending.items) |r| r.destroy();
        self.pending.clearRetainingCapacity();
        self.maybeFree();
    }

    fn maybeFree(self: *Thumbs) void {
        if (!self.dead or self.running > 0) return;
        self.pending.deinit(a);
        var it = self.textures.iterator();
        while (it.next()) |e| {
            a.free(e.key_ptr.*);
            e.value_ptr.*.as(gobject.Object).unref();
        }
        self.textures.deinit(a);
        var f = self.failed.keyIterator();
        while (f.next()) |k| a.free(k.*);
        self.failed.deinit(a);
        var s = self.supported.keyIterator();
        while (s.next()) |k| a.free(k.*);
        self.supported.deinit(a);
        a.free(self.root);
        a.destroy(self);
    }

    /// Temporary pictures older than ten minutes belong to a window that was closed while writing.
    fn removeOldTemporaries(self: *Thumbs) void {
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir_path = std.fmt.bufPrintSentinel(&dir_buf, "{s}/{s}", .{ self.root, tmp_dir_name }, 0) catch return;
        const dir = gio.File.newForPath(dir_path);
        defer dir.as(gobject.Object).unref();
        const enumerator = dir.enumerateChildren("standard::name,time::modified", .{ .nofollow_symlinks = true }, null, null) orelse return;
        defer enumerator.as(gobject.Object).unref();
        const now: u64 = @intCast(@max(glib.getRealTime(), 0) / 1_000_000);
        while (enumerator.nextFile(null, null)) |info| {
            defer info.as(gobject.Object).unref();
            if (now < info.getAttributeUint64("time::modified") + 600) continue;
            var path_buf: [std.fs.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}", .{ dir_path, std.mem.span(info.getName()) }, 0) catch continue;
            _ = std.c.unlink(path);
        }
    }

    /// The picture types the installed loaders can read.
    fn findSupported(self: *Thumbs) void {
        var node: ?*glib.SList = pixbuf.Pixbuf.getFormats();
        defer if (node) |n| n.free();
        while (node) |n| : (node = n.f_next) {
            const format: *pixbuf.PixbufFormat = @ptrCast(@alignCast(n.f_data orelse continue));
            if (format.isDisabled() != 0) continue;
            const types = format.getMimeTypes();
            const list: [*:null]?[*:0]u8 = @ptrCast(types);
            var i: usize = 0;
            while (list[i]) |mime| : (i += 1) {
                const owned = a.dupe(u8, std.mem.span(mime)) catch continue;
                self.supported.put(a, owned, {}) catch a.free(owned);
            }
            glib.strfreev(@ptrCast(types));
        }
    }

    /// Fills `image` with the thumbnail of the file `info` describes, when there is or can be one. The
    /// icon the caller set stays until then. `px` is the size the image is shown at.
    pub fn bind(self: *Thumbs, child: *gio.File, info: *gio.FileInfo, image: *gtk.Image, px: i32) void {
        // A new key says every older answer for this picture is stale (the cell may now show another file).
        self.serial +%= 1;
        const key = self.serial;
        image.as(gobject.Object).setData(key_name, @ptrFromInt(@as(usize, @intCast(key))));
        if (!self.enabled or self.dead or info.getFileType() != .regular) return;

        // Only files on this computer: asking a server for every picture would be slow and costly.
        const path_c = child.getPath() orelse return;
        defer glib.free(path_c);
        const uri_c = child.getUri();
        defer glib.free(uri_c);
        const uri = std.mem.span(uri_c);
        if (!std.mem.startsWith(u8, uri, "file://")) return;

        const large = wantsLarge(px);
        const mtime = info.getAttributeUint64("time::modified");
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var cache: []const u8 = cachePath(&path_buf, self.root, uri, large) orelse return;
        var ready = false;
        // A thumbnail somebody else made and the system vouches for: used as it is.
        if (info.hasAttribute("thumbnail::path") != 0 and info.getAttributeBoolean("thumbnail::is-valid") != 0) {
            if (info.getAttributeByteString("thumbnail::path")) |p| {
                cache = std.mem.span(p);
                ready = true;
            }
        } else {
            if (info.getAttributeBoolean("thumbnail::failed") != 0) return;
            const content_type = info.getContentType() orelse return;
            if (!self.supported.contains(std.mem.span(content_type))) return log.debug("thumbnail: type {s} is not a picture: {s}", .{ content_type, path_c });
        }

        var key_buf: [std.fs.max_path_bytes + 24]u8 = undefined;
        const file_size: u64 = @intCast(@max(info.getSize(), 0));
        // The size is part of it: a file still being written has the time it will end with, not its size.
        const memo = std.fmt.bufPrint(&key_buf, "{s}|{d}|{d}", .{ cache, mtime, file_size }) catch return;
        if (self.textures.get(memo)) |texture| return image.setFromPaintable(texture.as(gdk.Paintable));
        if (self.failed.contains(memo)) return log.debug("thumbnail: not again: {s}", .{memo});
        if (self.pending.items.len >= max_queued / 4) self.purgeStale();
        if (self.pending.items.len >= max_queued) return log.debug("thumbnail: queue full ({d}) for {s}", .{ self.pending.items.len, path_c });

        const request = a.create(Request) catch return;
        const src = a.dupeSentinel(u8, std.mem.span(path_c), 0) catch return a.destroy(request);
        const cache_z = a.dupeSentinel(u8, cache, 0) catch {
            a.free(src);
            return a.destroy(request);
        };
        const tmp = std.fmt.allocPrintSentinel(a, "{s}/{s}/{d}-{d}", .{ self.root, tmp_dir_name, std.os.linux.getpid(), key }, 0) catch {
            a.free(src);
            a.free(cache_z);
            return a.destroy(request);
        };
        const uri_z = a.dupeSentinel(u8, uri, 0) catch {
            a.free(src);
            a.free(cache_z);
            a.free(tmp);
            return a.destroy(request);
        };
        request.* = .{
            .owner = self,
            .image = @ptrCast(image.as(gobject.Object).ref()),
            .key = key,
            .src_path = src,
            .cache_path = cache_z,
            .tmp_path = tmp,
            .uri = uri_z,
            .mtime = mtime,
            .size = @intCast(@max(info.getSize(), 0)),
            .large = large,
            .ready = ready,
            .max_bytes = self.max_bytes,
        };
        self.pending.append(a, request) catch return request.destroy();
        self.pump();
    }

    /// Drops the queued requests whose picture has moved on (scrolled away, or shows another file now).
    fn purgeStale(self: *Thumbs) void {
        var keep: usize = 0;
        for (self.pending.items) |request| {
            if (request.stillWanted()) {
                self.pending.items[keep] = request;
                keep += 1;
            } else request.destroy();
        }
        self.pending.shrinkRetainingCapacity(keep);
    }

    /// Starts requests while there is room. Pictures in view go first (the grid makes cells for the
    /// whole folder at once, so when a request was queued says little); among those the newest.
    fn pump(self: *Thumbs) void {
        while (self.running < max_running and self.pending.items.len > 0) {
            const at = self.pickNext();
            const request = self.pending.swapRemove(at);
            if (!request.stillWanted()) {
                request.destroy();
                continue;
            }
            self.running += 1;
            const thread = std.Thread.spawn(.{}, work, .{request}) catch {
                self.running -= 1;
                request.destroy();
                continue;
            };
            thread.detach();
        }
    }

    /// The index of the request to start: the last one in view, else the last one.
    fn pickNext(self: *Thumbs) usize {
        var i = self.pending.items.len;
        while (i > 0) {
            i -= 1;
            const request = self.pending.items[i];
            if (request.stillWanted() and inView(request.image)) return i;
        }
        return self.pending.items.len - 1;
    }

    fn work(request: *Request) void {
        request.result = load(request);
        _ = glib.idleAdd(finish, request);
    }

    fn finish(raw: ?*anyopaque) callconv(.c) c_int {
        const request: *Request = @ptrCast(@alignCast(raw.?));
        const self = request.owner;
        defer {
            self.running -= 1;
            request.destroy();
            if (!self.dead) self.pump();
            self.maybeFree();
        }
        var key_buf: [std.fs.max_path_bytes + 24]u8 = undefined;
        const memo = std.fmt.bufPrint(&key_buf, "{s}|{d}|{d}", .{ request.cache_path, request.mtime, request.size }) catch return 0;
        const result = request.result orelse {
            log.debug("thumbnail: none for {s}", .{request.src_path});
            if (!self.dead) {
                if (self.failed.count() >= max_failed) self.clearFailed();
                if (a.dupe(u8, memo)) |owned| self.failed.put(a, owned, {}) catch a.free(owned) else |_| {}
            }
            return 0;
        };
        defer result.as(gobject.Object).unref();
        if (self.dead) return 0;
        const texture = gdk.Texture.newForPixbuf(result);
        if (self.textures.count() >= max_textures) self.clearTextures();
        if (a.dupe(u8, memo)) |owned| {
            self.textures.put(a, owned, texture) catch {
                a.free(owned);
                texture.as(gobject.Object).unref();
            };
        } else |_| {
            texture.as(gobject.Object).unref();
            return 0;
        }
        if (request.stillWanted()) request.image.setFromPaintable(texture.as(gdk.Paintable));
        return 0;
    }

    fn clearTextures(self: *Thumbs) void {
        var it = self.textures.iterator();
        while (it.next()) |e| {
            a.free(e.key_ptr.*);
            e.value_ptr.*.as(gobject.Object).unref();
        }
        self.textures.clearRetainingCapacity();
    }

    fn clearFailed(self: *Thumbs) void {
        var it = self.failed.keyIterator();
        while (it.next()) |k| a.free(k.*);
        self.failed.clearRetainingCapacity();
    }
};

/// Whether `image` is inside the visible part of the scrolled window it is in.
fn inView(image: *gtk.Image) bool {
    const widget = image.as(gtk.Widget);
    const scroller = widget.getAncestor(gtk.ScrolledWindow.getGObjectType()) orelse return false;
    var x: f64 = 0;
    var y: f64 = 0;
    if (widget.translateCoordinates(scroller, 0, 0, &x, &y) == 0) return false;
    const w: f64 = @floatFromInt(scroller.getWidth());
    const h: f64 = @floatFromInt(scroller.getHeight());
    const size: f64 = @floatFromInt(@max(widget.getWidth(), 1));
    return x < w and y < h and x + size > 0 and y + size > 0;
}

fn keyOf(image: *gtk.Image) usize {
    return @intFromPtr(image.as(gobject.Object).getData(Thumbs.key_name));
}

/// On the worker thread: the thumbnail as a pixbuf, read from the cache or made and saved there. Null when
/// there is none to be had.
fn load(request: *Request) ?*pixbuf.Pixbuf {
    var mtime_buf: [24]u8 = undefined;
    const mtime_text = std.fmt.bufPrint(&mtime_buf, "{d}", .{request.mtime}) catch return null;

    // Already in the cache, and made from this very version of the file.
    if (pixbuf.Pixbuf.newFromFile(request.cache_path, null)) |cached| {
        if (request.ready) return cached;
        if (cached.getOption("tEXt::Thumb::MTime")) |recorded| {
            if (std.mem.eql(u8, std.mem.span(recorded), mtime_text)) return cached;
        }
        cached.as(gobject.Object).unref();
    }
    if (request.ready) return null; // somebody else's, and unreadable: it is not ours to redo

    // Made now, within the limits.
    var width: c_int = 0;
    var height: c_int = 0;
    if (pixbuf.Pixbuf.getFileInfo(request.src_path, &width, &height) == null) {
        log.debug("thumbnail: not a picture the loaders know: {s}", .{request.src_path});
        return null;
    }
    if (!withinLimits(request.size, width, height, request.max_bytes)) {
        log.debug("thumbnail: over the limits ({d} bytes, {d}x{d}): {s}", .{ request.size, width, height, request.src_path });
        return null;
    }
    const edge: c_int = if (request.large) large_edge else normal_edge;
    var scale_err: ?*glib.Error = null;
    const scaled = pixbuf.Pixbuf.newFromFileAtScale(request.src_path, edge, edge, 1, &scale_err) orelse {
        log.debug("thumbnail: cannot decode {s}: {s}", .{ request.src_path, if (scale_err) |e| std.mem.span(e.f_message orelse "?") else "?" });
        if (scale_err) |e| e.free();
        return null;
    };
    // A photograph is stored turned as the camera held it: show it the right way up.
    const upright = scaled.applyEmbeddedOrientation();
    scaled.as(gobject.Object).unref();
    const thumb = upright orelse return null;

    save(request, thumb, mtime_text);
    return thumb;
}

/// Writes the thumbnail into the cache the way the specification asks (a private folder and file, the
/// address and time recorded in the picture), by way of a temporary name so nobody reads half of it.
fn save(request: *Request, thumb: *pixbuf.Pixbuf, mtime_text: []const u8) void {
    const dir_end = std.mem.lastIndexOfScalar(u8, request.cache_path, '/') orelse return;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{request.cache_path[0..dir_end]}, 0) catch return;
    if (glib.mkdirWithParents(dir, 0o700) != 0) return;
    const tmp_end = std.mem.lastIndexOfScalar(u8, request.tmp_path, '/') orelse return;
    var tmp_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_dir = std.fmt.bufPrintSentinel(&tmp_dir_buf, "{s}", .{request.tmp_path[0..tmp_end]}, 0) catch return;
    if (glib.mkdirWithParents(tmp_dir, 0o700) != 0) return;
    var mtime_z: [24:0]u8 = undefined;
    @memcpy(mtime_z[0..mtime_text.len], mtime_text);
    mtime_z[mtime_text.len] = 0;
    const keys = [_][*:0]u8{ @constCast("tEXt::Thumb::URI"), @constCast("tEXt::Thumb::MTime"), @constCast("tEXt::Software") };
    const values = [_][*:0]u8{ request.uri.ptr, &mtime_z, @constCast("dkde-files") };
    // The list ends with a null entry.
    var key_list: [4]?[*:0]u8 = .{ keys[0], keys[1], keys[2], null };
    var value_list: [4]?[*:0]u8 = .{ values[0], values[1], values[2], null };
    var err: ?*glib.Error = null;
    if (thumb.savev(request.tmp_path, "png", @ptrCast(&key_list), @ptrCast(&value_list), &err) == 0) {
        if (err) |e| e.free();
        _ = std.c.unlink(request.tmp_path);
        return;
    }
    _ = std.c.chmod(request.tmp_path, 0o600);
    if (std.c.rename(request.tmp_path, request.cache_path) != 0) _ = std.c.unlink(request.tmp_path);
}
