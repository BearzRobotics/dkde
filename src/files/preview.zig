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

pub fn show(parent: *gtk.Window, file: *gio.File) void {
    const info = file.queryInfo("standard::display-name,standard::content-type,standard::size,standard::type,standard::icon", .{}, null, null) orelse return;
    defer info.as(gobject.Object).unref();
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
        .picture => {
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
