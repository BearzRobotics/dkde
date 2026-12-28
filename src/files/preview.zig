// SPDX-License-Identifier: GPL-2.0-or-later
//! Quick preview (Space): a picture, the start of a text file, or a few facts about anything else, in a small
//! window that goes away with Space or Escape. Nothing is opened for editing, nothing is run, and only files
//! on this computer are read (a server's file would make the window wait on the network).

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const common = @import("common");

const pure = @import("pure.zig");
const thumbs = @import("thumbs.zig");

/// How much of a text file is shown.
pub const text_bytes = 64 * 1024;
/// A picture over this size is not decoded for a preview.
pub const picture_bytes = 64 * 1024 * 1024;

pub const Kind = enum { picture, text, other };

/// What a preview of a file with this content type and size would show.
pub fn kindOf(content_type: []const u8, size: u64, pictures: []const []const u8) Kind {
    for (pictures) |p| if (std.ascii.eqlIgnoreCase(p, content_type)) return if (size <= picture_bytes) .picture else .other;
    if (std.mem.startsWith(u8, content_type, "text/")) return .text;
    // Some text types have no text/ name.
    const texty = [_][]const u8{ "application/json", "application/xml", "application/x-shellscript", "application/javascript", "application/toml", "application/x-yaml", "application/sql", "application/x-desktop" };
    for (texty) |t| if (std.mem.eql(u8, t, content_type)) return .text;
    return .other;
}

const Ask = struct {
    parent: *gtk.Window,
    file: *gio.File,
    /// The Files window's own flag: it is read when the answer comes, and the window outlives the main loop.
    closing: *const bool,
};

/// Asks for the facts in the background (a drive that does not answer must not freeze the window), then shows the preview.
pub fn show(parent: *gtk.Window, file: *gio.File, closing: *const bool) void {
    const ask = std.heap.c_allocator.create(Ask) catch return;
    ask.* = .{ .parent = parent, .file = @ptrCast(file.as(gobject.Object).ref()), .closing = closing };
    file.queryInfoAsync("standard::display-name,standard::content-type,standard::size,standard::type,standard::icon", .{}, glib.PRIORITY_DEFAULT, null, onInfo, ask);
}

fn onInfo(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const ask: *Ask = @ptrCast(@alignCast(data.?));
    defer {
        ask.file.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(ask);
    }
    var err: ?*glib.Error = null;
    const info = ask.file.queryInfoFinish(result, &err);
    if (err) |e| e.free();
    const got = info orelse return;
    defer got.as(gobject.Object).unref();
    if (ask.closing.*) return;
    showWithInfo(ask.parent, ask.file, got);
}

fn showWithInfo(parent: *gtk.Window, file: *gio.File, info: *gio.FileInfo) void {
    const window = gtk.Window.new();
    window.setTransientFor(parent);
    window.setTitle(info.getDisplayName());
    window.setDefaultSize(640, 480);
    window.as(gtk.Widget).addCssClass("dkde");
    common.dialogs.closeOnEscape(window);
    const keys = gtk.EventControllerKey.new();
    _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *gtk.Window, &onSpace, window, .{});
    window.as(gtk.Widget).addController(keys.as(gtk.EventController));

    const size: u64 = @intCast(@max(info.getSize(), 0));
    const content_type: []const u8 = if (info.getContentType()) |t| std.mem.span(t) else "application/octet-stream";
    const local = file.isNative() != 0;
    const is_file = info.getFileType() == .regular;

    var pictures: std.ArrayList([]const u8) = .empty;
    defer pictures.deinit(std.heap.c_allocator);
    var formats_text: std.ArrayList([]u8) = .empty;
    defer {
        for (formats_text.items) |t| std.heap.c_allocator.free(t);
        formats_text.deinit(std.heap.c_allocator);
    }
    if (local and is_file) loadPictureTypes(&pictures, &formats_text);
    const kind: Kind = if (local and is_file) kindOf(content_type, size, pictures.items) else .other;

    switch (kind) {
        .picture => if (pictureTooBig(file, size)) {
            showFacts(window, info, content_type, size, common.tr("This picture is too large to preview, or cannot be read."));
        } else {
            const picture = gtk.Picture.newForFile(file);
            picture.setContentFit(.contain);
            picture.setCanShrink(1);
            window.setChild(picture.as(gtk.Widget));
        },
        .text => if (showText(window, file)) {} else showFacts(window, info, content_type, size, common.tr("It could not be read.")),
        .other => showFacts(window, info, content_type, size, null),
    }
    window.present();
}

/// A small file can still be a huge picture (a few kilobytes of PNG can stand for tens of gigabytes of
/// pixels): the size in pixels is read from the header first, with the limit thumbnails have. True too
/// when the header cannot be read.
fn pictureTooBig(file: *gio.File, size: u64) bool {
    const path = file.getPath() orelse return true;
    defer glib.free(path);
    var width: c_int = 0;
    var height: c_int = 0;
    if (@import("gdkpixbuf2").Pixbuf.getFileInfo(path, &width, &height) == null) return true;
    return !thumbs.withinLimits(size, width, height, picture_bytes);
}

fn onSpace(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, win: *gtk.Window) callconv(.c) c_int {
    if (keyval != gdk.KEY_space) return 0;
    win.close();
    return 1;
}

fn loadPictureTypes(out: *std.ArrayList([]const u8), owned: *std.ArrayList([]u8)) void {
    const a = std.heap.c_allocator;
    const gdkpixbuf = @import("gdkpixbuf2");
    const formats = gdkpixbuf.Pixbuf.getFormats();
    var node: ?*glib.SList = formats;
    while (node) |n| : (node = n.f_next) {
        const format: *gdkpixbuf.PixbufFormat = @ptrCast(@alignCast(n.f_data orelse continue));
        const raw = format.getMimeTypes() orelse continue;
        const types: [*]const ?[*:0]const u8 = @ptrCast(raw);
        var i: usize = 0;
        while (types[i]) |t| : (i += 1) {
            const copy = a.dupe(u8, std.mem.span(t)) catch continue;
            owned.append(a, copy) catch {
                a.free(copy);
                continue;
            };
            out.append(a, copy) catch {};
        }
    }
    formats.free();
}

/// The first bytes of `file` in a read-only text view; false when it could not be read.
fn showText(window: *gtk.Window, file: *gio.File) bool {
    const stream = file.read(null, null) orelse return false;
    defer {
        _ = stream.as(gio.InputStream).close(null, null);
        stream.as(gobject.Object).unref();
    }
    var buf: [text_bytes]u8 = undefined;
    var got: usize = 0;
    while (got < buf.len) {
        const n = stream.as(gio.InputStream).read(@ptrCast(buf[got..].ptr), buf.len - got, null, null);
        if (n <= 0) break;
        got += @intCast(n);
    }
    const valid = glib.utf8MakeValid(@ptrCast(&buf), @intCast(got));
    defer glib.free(valid);
    const view = gtk.TextView.new();
    view.setEditable(0);
    view.setCursorVisible(0);
    view.setMonospace(1);
    view.setWrapMode(.word_char);
    view.setLeftMargin(12);
    view.setRightMargin(12);
    view.setTopMargin(8);
    view.getBuffer().setText(valid, -1);
    const scroller = gtk.ScrolledWindow.new();
    scroller.setChild(view.as(gtk.Widget));
    window.setChild(scroller.as(gtk.Widget));
    return true;
}

fn showFacts(window: *gtk.Window, info: *gio.FileInfo, content_type: []const u8, size: u64, note: ?[:0]const u8) void {
    const box = gtk.Box.new(.vertical, 8);
    box.as(gtk.Widget).setValign(.center);
    box.as(gtk.Widget).setHalign(.center);
    if (info.getIcon()) |icon| {
        const image = gtk.Image.newFromGicon(icon);
        image.setPixelSize(96);
        box.append(image.as(gtk.Widget));
    }
    const name = gtk.Label.new(info.getDisplayName());
    name.as(gtk.Widget).addCssClass("title-3");
    name.setWrap(1);
    box.append(name.as(gtk.Widget));
    const description = gio.contentTypeGetDescription(@ptrCast(content_type.ptr));
    defer glib.free(description);
    var size_buf: [64]u8 = undefined;
    var text: [512]u8 = undefined;
    const line = std.fmt.bufPrintSentinel(&text, "{s}\n{s}", .{ std.mem.span(description), pure.formatSize(&size_buf, size) }, 0) catch "";
    const facts = gtk.Label.new(line);
    facts.as(gtk.Widget).addCssClass("dim-label");
    facts.setJustify(.center);
    box.append(facts.as(gtk.Widget));
    if (note) |n| box.append(gtk.Label.new(n).as(gtk.Widget));
    window.setChild(box.as(gtk.Widget));
}

test "what a preview shows" {
    const pictures = [_][]const u8{ "image/png", "image/jpeg" };
    try std.testing.expectEqual(Kind.picture, kindOf("image/png", 1000, &pictures));
    try std.testing.expectEqual(Kind.picture, kindOf("IMAGE/PNG", 1000, &pictures));
    try std.testing.expectEqual(Kind.other, kindOf("image/png", picture_bytes + 1, &pictures));
    try std.testing.expectEqual(Kind.other, kindOf("image/x-unknown", 10, &pictures));
    try std.testing.expectEqual(Kind.text, kindOf("text/plain", 10, &pictures));
    try std.testing.expectEqual(Kind.text, kindOf("application/json", 10, &pictures));
    try std.testing.expectEqual(Kind.other, kindOf("application/zip", 10, &pictures));
    try std.testing.expectEqual(Kind.other, kindOf("", 10, &.{}));
}

/// A PNG that is only its signature, header and an empty data chunk (what the loader needs to say how
/// big the picture is), claiming `w` x `h` pixels.
fn headerOnlyPng(out: *[45]u8, w: u32, h: u32) void {
    @memcpy(out[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, out[8..12], 13, .big);
    @memcpy(out[12..16], "IHDR");
    std.mem.writeInt(u32, out[16..20], w, .big);
    std.mem.writeInt(u32, out[20..24], h, .big);
    out[24] = 8; // bit depth
    out[25] = 2; // RGB
    out[26] = 0;
    out[27] = 0;
    out[28] = 0;
    std.mem.writeInt(u32, out[29..33], std.hash.Crc32.hash(out[12..29]), .big);
    std.mem.writeInt(u32, out[33..37], 0, .big);
    @memcpy(out[37..41], "IDAT");
    std.mem.writeInt(u32, out[41..45], std.hash.Crc32.hash(out[37..41]), .big);
}

test "a small file that claims a huge picture is not previewed" {
    const root = glib.Dir.makeTmp("dkde-preview-XXXXXX", null) orelse return error.NoTmp;
    defer glib.free(root);
    defer common.testtmp.wipe(root);
    var header: [45]u8 = undefined;
    for ([_]struct { w: u32, h: u32, too_big: bool }{ .{ .w = 20, .h = 10, .too_big = false }, .{ .w = 40_000, .h = 40_000, .too_big = true } }) |case| {
        headerOnlyPng(&header, case.w, case.h);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&buf, "{s}/p{d}.png", .{ std.mem.span(root), case.w }, 0);
        try std.testing.expect(glib.fileSetContents(path, &header, header.len, null) != 0);
        const file = gio.File.newForPath(path);
        defer file.as(gobject.Object).unref();
        try std.testing.expectEqual(case.too_big, pictureTooBig(file, header.len));
        _ = std.c.unlink(path);
    }
}

fn fuzzKind(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [80]u8 = undefined;
    const len = smith.slice(&buf);
    const type_name = buf[0..len];
    const pictures = [_][]const u8{"image/png"};
    // Never a picture unless it is on the list, whatever the text.
    const k = kindOf(type_name, 5, &pictures);
    if (k == .picture) try std.testing.expect(std.ascii.eqlIgnoreCase(type_name, "image/png"));
}

test "fuzz: only listed picture types are pictures" {
    try std.testing.fuzz({}, fuzzKind, .{ .corpus = &.{ "", "image/png", "IMAGE/png", "text/plain", "image/png\x00" } });
}
