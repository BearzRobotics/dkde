// SPDX-License-Identifier: GPL-2.0-or-later
//! Wallpaper surface for one output (SPEC.md 5.1): an image or a solid
//! colour, on the `background` layer.

const std = @import("std");
const gdk = @import("gdk4");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");

const common = @import("common");

const surface = @import("surface.zig");
const Desktop = @import("desktop.zig").Desktop;

pub const Wallpaper = struct {
    window: *gtk.Window,
    /// The picture sits under the desktop icons (when this output has them).
    overlay: *gtk.Overlay,
    /// The icon layer, on one screen.
    desktop: ?*Desktop = null,
    /// What was last asked for (path, fit and the file's stamp), so that a settings write that changed
    /// nothing about the picture does not decode it again. Owned (c_allocator).
    asked: ?[]u8 = null,

    pub fn create(monitor: *gdk.Monitor, image: ?[:0]const u8, fit: gtk.ContentFit, icons: ?*const common.Config) Wallpaper {
        const window = gtk.Window.new();
        window.as(gtk.Widget).addCssClass("dkde-wallpaper");

        surface.setup(window, .{
            .name_space = "dkde-wallpaper",
            .layer = .background,
            .monitor = monitor,
            .anchors = &.{ .top, .bottom, .left, .right },
            .exclusive_zone = -1,
        });

        const click = gtk.GestureClick.new();
        click.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(click, *gtk.Window, &onRightClick, window, .{});
        window.as(gtk.Widget).addController(click.as(gtk.EventController));

        const overlay = gtk.Overlay.new();
        window.setChild(overlay.as(gtk.Widget));
        var desktop: ?*Desktop = null;
        if (icons) |config| {
            desktop = Desktop.create(std.heap.c_allocator, config);
            if (desktop) |d| overlay.addOverlay(d.widget());
        }
        var self: Wallpaper = .{ .window = window, .overlay = overlay, .desktop = desktop };
        self.setImage(image, fit);
        window.present();
        return self;
    }

    const personalize = 0;
    const open_terminal = 1;
    const open_files = 2;

    fn onRightClick(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, window: *gtk.Window) callconv(.c) void {
        common.contextmenu.show(window.as(gtk.Widget), x, y, &.{
            .{ .label = common.tr("Personalize"), .id = personalize },
            .{ .label = common.tr("Open Terminal"), .id = open_terminal },
            .{ .label = common.tr("Open Files"), .id = open_files },
        }, gtk.Window, onChosen, window);
    }

    fn onChosen(_: *gtk.Window, id: usize) void {
        const allocator = std.heap.c_allocator;
        switch (id) {
            personalize => common.appinfo.spawn(allocator, &.{"dkde-settings"}),
            open_terminal => common.appinfo.spawn(allocator, &.{"dkde-term"}),
            open_files => common.appinfo.spawn(allocator, &.{"dkde-files"}),
            else => {},
        }
    }

    pub fn destroy(self: *Wallpaper) void {
        if (self.desktop) |d| d.destroy();
        self.desktop = null;
        if (self.asked) |a| std.heap.c_allocator.free(a);
        self.asked = null;
        self.window.destroy();
    }

    fn forget(self: *Wallpaper) void {
        if (self.asked) |a| std.heap.c_allocator.free(a);
        self.asked = null;
    }

    /// Shows `image`, or just the colour from the stylesheet when null. The picture is decoded on another
    /// thread (a large one took long enough to freeze the bar and the desktop) and appears when it is ready;
    /// asking for another meanwhile makes the late one be dropped.
    pub fn setImage(self: *Wallpaper, image: ?[:0]const u8, fit: gtk.ContentFit) void {
        const path = image orelse {
            _ = nextGeneration(self.overlay);
            self.forget();
            self.overlay.setChild(null);
            return;
        };
        {
            var key_buf: [std.fs.max_path_bytes + 80]u8 = undefined;
            if (askedKey(&key_buf, path, fit)) |key| {
                if (self.asked) |a| if (std.mem.eql(u8, a, key)) return;
                self.forget();
                self.asked = std.heap.c_allocator.dupe(u8, key) catch null;
            } else self.forget();
        }
        const generation = nextGeneration(self.overlay);
        // Only an ordinary file up to 256 MiB whose header says it is at most 150 million pixels is tried
        // (a screen is 8 million at 4K).
        var w: c_int = 0;
        var h: c_int = 0;
        if (!common.fsio.isPlainFileUnder(path, 256 << 20) or @import("gdkpixbuf2").Pixbuf.getFileInfo(path.ptr, &w, &h) == null or @as(i64, w) * h > 150_000_000) {
            std.log.warn("the wallpaper {s} is not a picture of a usable size; the colour is shown", .{path});
            self.overlay.setChild(null);
            return;
        }
        const allocator = std.heap.c_allocator;
        const job = allocator.create(Job) catch return;
        job.* = .{
            .overlay = self.overlay,
            .path = allocator.dupeSentinel(u8, path, 0) catch {
                allocator.destroy(job);
                return;
            },
            .fit = fit,
            .generation = generation,
        };
        _ = self.overlay.as(gobject.Object).ref();
        const thread = std.Thread.spawn(.{}, decode, .{job}) catch {
            // No thread: decode here, as before.
            decode(job);
            return;
        };
        thread.detach();
    }
};

/// The text that says "the same picture, shown the same way": the path, the fit and the file's stamp.
fn askedKey(buf: []u8, path: []const u8, fit: gtk.ContentFit) ?[]const u8 {
    const st = common.fsio.stamp(path) orelse return null;
    return std.fmt.bufPrint(buf, "{d}|{d}|{d}|{s}", .{ @backingInt(fit), st.mtime, st.size, path }) catch null;
}

test "the same picture asked twice has the same key; another fit or file does not" {
    var a: [std.fs.max_path_bytes + 80]u8 = undefined;
    var b: [std.fs.max_path_bytes + 80]u8 = undefined;
    const one = askedKey(&a, "/etc/hostname", .cover) orelse return error.SkipZigTest;
    try std.testing.expectEqualStrings(one, askedKey(&b, "/etc/hostname", .cover).?);
    try std.testing.expect(!std.mem.eql(u8, one, askedKey(&b, "/etc/hostname", .fill).?));
    try std.testing.expect(askedKey(&b, "/no/such/dkde/file", .cover) == null);
}

const generation_key = "dkde-wallpaper-generation";

var last_generation: usize = 0;

/// A number for this request, kept on the overlay: an answer that does not carry the latest is stale.
fn nextGeneration(overlay: *gtk.Overlay) usize {
    last_generation += 1;
    overlay.as(gobject.Object).setData(generation_key, @ptrFromInt(last_generation));
    return last_generation;
}

const Job = struct {
    overlay: *gtk.Overlay,
    path: [:0]u8,
    fit: gtk.ContentFit,
    generation: usize,
    texture: ?*gdk.Texture = null,
};

/// On a thread of its own (a texture is immutable and may be made anywhere); hands the result to the main loop.
fn decode(job: *Job) void {
    var err: ?*glib.Error = null;
    job.texture = gdk.Texture.newFromFilename(job.path.ptr, &err);
    if (err) |e| {
        std.log.warn("the wallpaper {s} could not be read: {s}", .{ job.path, e.f_message orelse "unknown error" });
        e.free();
    }
    _ = glib.idleAdd(&shown, job);
}

fn shown(data: ?*anyopaque) callconv(.c) c_int {
    const job: *Job = @ptrCast(@alignCast(data.?));
    const allocator = std.heap.c_allocator;
    defer {
        if (job.texture) |t| t.as(gobject.Object).unref();
        job.overlay.as(gobject.Object).unref();
        allocator.free(job.path);
        allocator.destroy(job);
    }
    const latest: usize = @intFromPtr(job.overlay.as(gobject.Object).getData(generation_key));
    if (latest != job.generation) return 0;
    const texture = job.texture orelse {
        job.overlay.setChild(null);
        return 0;
    };
    const picture = gtk.Picture.newForPaintable(texture.as(gdk.Paintable));
    picture.setContentFit(job.fit);
    job.overlay.setChild(picture.as(gtk.Widget));
    return 0;
}
