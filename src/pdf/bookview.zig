// SPDX-License-Identifier: GPL-2.0-or-later
//! The reader a tab shows for an ebook: the contents at the side, one page of
//! the book filling the rest. Pages are drawn by the sandboxed helper; what is
//! under the pointer comes from the same layout made here.

const std = @import("std");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const gobject = @import("gobject2");
const glib = @import("glib2");
const cairo = @import("cairo1");
const common = @import("common");
const book_mod = @import("book.zig");
const isolate = @import("isolate.zig");
const layout_mod = @import("layout.zig");
const textsel = @import("textsel.zig");
const places = @import("places.zig");

const Book = book_mod.Book;
const Allocator = std.mem.Allocator;

/// What the reader needs of the window it is in.
pub const Host = struct {
    context: *anyopaque,
    /// Asks, then opens a web or mail link.
    openUri: *const fn (*anyopaque, []const u8) void,
    isActive: *const fn (*anyopaque) bool,
    page_spin: *gtk.SpinButton,
    page_total: *gtk.Label,
    zoom_label: *gtk.Label,
    status: *gtk.Label,
    clipboard_of: *gtk.Widget,
    /// Set while the page box is written here, so that it does not turn pages.
    syncing: *bool,
    night: *const bool,
};

const min_zoom = 0.6;
const max_zoom = 3.0;

/// Where to go once the pages of a chapter are known.
const Pending = union(enum) { offset: u32, end, fragment: []const u8 };

const Spot = struct { chapter: u32, offset: u32 };

pub const BookView = struct {
    gpa: Allocator,
    host: Host,
    book: *Book,
    paned: *gtk.Paned,
    sidebar: *gtk.Widget,
    list: *gtk.ListBox,
    area: *gtk.DrawingArea,
    popover: ?*gtk.Popover = null,
    /// Only measures text.
    measure_surface: *cairo.Surface,
    measure: *cairo.Context,

    zoom: f64 = 1,
    chapter: u32 = 0,
    page: u32 = 0,
    /// The text position kept in view when the pages change size.
    anchor: u32 = 0,
    pending: ?Pending = .{ .offset = 0 },
    /// What the current page number belongs to.
    shown: ?struct { chapter: u32, options: book_mod.Options } = null,
    /// The page as drawn, and what it was drawn for.
    picture: ?struct { surface: *cairo.Surface, chapter: u32, page: u32, options: book_mod.Options, night: bool } = null,
    /// The page being drawn by the helper away from the window (R5-PDF-001).
    render: ?*Render = null,
    /// What the helper could not draw: not asked again until something changes.
    failed: ?Key = null,
    sync_idle: c_uint = 0,
    scrolled: f64 = 0,
    /// Places left by following a link or the contents.
    back: std.ArrayList(Spot) = .empty,

    sel_start: u32 = 0,
    sel_end: u32 = 0,
    drag_from: u32 = 0,
    drag_x: f64 = 0,
    drag_y: f64 = 0,
    moved: bool = false,

    matches: std.ArrayList(book_mod.Match) = .empty,
    match_index: usize = 0,

    /// Takes the book, which `deinit` closes.
    pub fn create(gpa: Allocator, host: Host, book: *Book) !*BookView {
        const self = try gpa.create(BookView);
        const measure_surface = cairo.Surface.imageCreate(.argb32, 8, 8);
        self.* = .{
            .gpa = gpa,
            .host = host,
            .book = book,
            .paned = gtk.Paned.new(.horizontal),
            .sidebar = undefined,
            .list = gtk.ListBox.new(),
            .area = gtk.DrawingArea.new(),
            .measure_surface = measure_surface,
            .measure = cairo.Context.create(measure_surface),
        };
        for (book.contents) |row| {
            const label = gtk.Label.new(row.label.ptr);
            label.setXalign(0);
            label.setWrap(1);
            label.setMaxWidthChars(28);
            label.as(gtk.Widget).setMarginStart(8 + 14 * @as(c_int, row.depth));
            label.as(gtk.Widget).setMarginEnd(8);
            label.as(gtk.Widget).setMarginTop(3);
            label.as(gtk.Widget).setMarginBottom(3);
            if (row.chapter == null) label.as(gtk.Widget).addCssClass("dim-label");
            self.list.append(label.as(gtk.Widget));
        }
        _ = gtk.ListBox.signals.row_activated.connect(self.list, *BookView, &onRow, self, .{});
        const side = gtk.ScrolledWindow.new();
        side.setPolicy(.never, .automatic);
        side.setChild(self.list.as(gtk.Widget));
        side.as(gtk.Widget).setSizeRequest(230, -1);
        self.sidebar = side.as(gtk.Widget);
        self.sidebar.setVisible(@intFromBool(book.contents.len > 0));

        const area = self.area.as(gtk.Widget);
        // Kept until `deinit`: a note's popover must be taken off it first.
        _ = self.area.as(gobject.Object).ref();
        area.setHexpand(1);
        area.setVexpand(1);
        area.setFocusable(1);
        self.area.setDrawFunc(onDraw, self, null);
        _ = gtk.DrawingArea.signals.resize.connect(self.area, *BookView, &onResize, self, .{});
        const keys = gtk.EventControllerKey.new();
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *BookView, &onKey, self, .{});
        area.addController(keys.as(gtk.EventController));
        const wheel = gtk.EventControllerScroll.new(.{ .vertical = true });
        _ = gtk.EventControllerScroll.signals.scroll.connect(wheel, *BookView, &onWheel, self, .{});
        area.addController(wheel.as(gtk.EventController));
        const drag = gtk.GestureDrag.new();
        drag.as(gtk.GestureSingle).setButton(1);
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *BookView, &onDragBegin, self, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *BookView, &onDragUpdate, self, .{});
        _ = gtk.GestureDrag.signals.drag_end.connect(drag, *BookView, &onDragEnd, self, .{});
        area.addController(drag.as(gtk.EventController));
        const click = gtk.GestureClick.new();
        click.as(gtk.GestureSingle).setButton(1);
        _ = gtk.GestureClick.signals.released.connect(click, *BookView, &onClick, self, .{});
        area.addController(click.as(gtk.EventController));
        const motion = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.motion.connect(motion, *BookView, &onMotion, self, .{});
        area.addController(motion.as(gtk.EventController));

        self.paned.setStartChild(self.sidebar);
        self.paned.setEndChild(area);
        self.paned.setShrinkStartChild(0);
        self.paned.setResizeStartChild(0);
        self.paned.as(gtk.Widget).setVexpand(1);
        return self;
    }

    pub fn deinit(self: *BookView) void {
        if (self.sync_idle != 0) _ = glib.Source.remove(self.sync_idle);
        // The draw holds the book: it ends first.
        if (self.render) |r| {
            self.render = null;
            r.cancel.store(true, .release);
            r.job.abandoned = true;
            r.job.finishNow();
        }
        self.dropPopover();
        self.area.setDrawFunc(null, null, null);
        self.area.as(gobject.Object).unref();
        if (self.picture) |p| p.surface.destroy();
        self.measure.destroy();
        self.measure_surface.destroy();
        self.back.deinit(self.gpa);
        self.matches.deinit(self.gpa);
        self.book.close();
        self.gpa.destroy(self);
    }

    pub fn widget(self: *BookView) *gtk.Widget {
        return self.paned.as(gtk.Widget);
    }

    pub fn focus(self: *BookView) void {
        _ = self.area.as(gtk.Widget).grabFocus();
    }

    // ---- where we are ---------------------------------------------------------------------------

    /// To remember: the chapter and the position in it share the page number.
    pub fn place(self: *const BookView) places.Place {
        const offset: u64 = switch (self.pending orelse Pending{ .offset = self.anchor }) {
            .offset => |o| o,
            else => 0,
        };
        return .{ .page = @intCast(@as(u64, self.chapter) << 32 | offset), .fit = .page, .zoom = self.zoom };
    }

    /// A comic page already fills the window: it can only be made smaller.
    fn maxZoom(self: *const BookView) f64 {
        return if (self.book.isComic()) 1 else max_zoom;
    }

    pub fn restore(self: *BookView, p: places.Place) void {
        const chapter: u64 = @as(u64, p.page) >> 32;
        if (chapter >= self.book.chapters.len) return;
        self.zoom = std.math.clamp(p.zoom, min_zoom, self.maxZoom());
        self.go(@intCast(chapter), .{ .offset = @truncate(p.page) });
    }

    fn viewOptions(self: *BookView) ?book_mod.Options {
        const area = self.area.as(gtk.Widget);
        const w = area.getWidth();
        const h = area.getHeight();
        if (w <= 1 or h <= 1) return null;
        const dpr: f64 = @floatFromInt(@max(1, area.getScaleFactor()));
        return book_mod.options(@floatFromInt(w), @floatFromInt(h), self.zoom, self.host.night.*, dpr, self.book.isComic());
    }

    /// The pages of the chapter at the view's size, with `page` set to the one
    /// to show. Null before the view has a size.
    fn ensure(self: *BookView) ?*book_mod.Layout {
        const o = self.viewOptions() orelse return null;
        const pages = self.book.show(self.chapter, o, self.measure) catch return null;
        const count: u32 = @intCast(pages.pageCount());
        // A chapter with no pages (empty or unreadable): nothing to point at.
        if (count == 0) {
            self.page = 0;
            self.pending = null;
            self.shown = .{ .chapter = self.chapter, .options = o };
            return pages;
        }
        if (self.pending) |pending| {
            self.page = switch (pending) {
                .offset => |at| @intCast(pages.pageOf(at)),
                .fragment => |f| @intCast(pages.pageOf(self.book.offsetOf(f))),
                .end => count - 1,
            };
            self.anchor = switch (pending) {
                .offset => |at| at,
                .fragment => |f| self.book.offsetOf(f),
                .end => pages.pageStart(self.page),
            };
            self.pending = null;
            self.queueSync();
        } else if (self.shown == null or self.shown.?.chapter != self.chapter or !std.meta.eql(self.shown.?.options, o)) {
            self.page = @intCast(pages.pageOf(self.anchor));
            self.queueSync();
        }
        self.page = @min(self.page, count - 1);
        self.shown = .{ .chapter = self.chapter, .options = o };
        return pages;
    }

    fn refresh(self: *BookView) void {
        _ = self.ensure();
        self.area.as(gtk.Widget).queueDraw();
        self.queueSync();
    }

    fn go(self: *BookView, chapter: u32, pending: Pending) void {
        self.dropPopover();
        self.chapter = chapter;
        self.pending = pending;
        self.sel_start = 0;
        self.sel_end = 0;
        self.refresh();
    }

    /// `go`, remembering where we were.
    fn jump(self: *BookView, chapter: u32, pending: Pending) void {
        if (self.back.items.len == 100) _ = self.back.orderedRemove(0);
        self.back.append(self.gpa, .{ .chapter = self.chapter, .offset = self.anchor }) catch {};
        self.go(chapter, pending);
    }

    fn goBack(self: *BookView) void {
        const spot = self.back.pop() orelse return;
        self.go(spot.chapter, .{ .offset = spot.offset });
    }

    fn turnTo(self: *BookView, pages: *book_mod.Layout, page: u32) void {
        self.page = page;
        self.anchor = pages.pageStart(page);
        self.sel_start = 0;
        self.sel_end = 0;
        self.area.as(gtk.Widget).queueDraw();
        self.queueSync();
    }

    fn turn(self: *BookView, forward: bool) void {
        const pages = self.ensure() orelse return;
        if (forward) {
            if (self.page + 1 < pages.pageCount()) return self.turnTo(pages, self.page + 1);
            if (self.chapter + 1 < self.book.chapters.len) self.go(self.chapter + 1, .{ .offset = 0 });
        } else {
            if (self.page > 0) return self.turnTo(pages, self.page - 1);
            if (self.chapter > 0) self.go(self.chapter - 1, .end);
        }
    }

    /// The page box counts the pages of the chapter.
    pub fn gotoPageNumber(self: *BookView, number: c_int) void {
        if (self.host.syncing.* or number < 1) return;
        // In a comic every picture is a chapter, and the box counts them.
        if (self.book.isComic()) {
            const chapter: u32 = @intCast(number - 1);
            if (chapter < self.book.chapters.len and chapter != self.chapter) self.go(chapter, .{ .offset = 0 });
            return;
        }
        const pages = self.ensure() orelse return;
        const page: u32 = @intCast(number - 1);
        if (page < pages.pageCount() and page != self.page) self.turnTo(pages, page);
    }

    pub fn setZoom(self: *BookView, zoom: f64) void {
        self.zoom = std.math.clamp(zoom, min_zoom, self.maxZoom());
        self.refresh();
    }

    fn queueSync(self: *BookView) void {
        if (self.sync_idle == 0) self.sync_idle = glib.idleAdd(onSync, self);
    }

    fn onSync(data: ?*anyopaque) callconv(.c) c_int {
        const self: *BookView = @ptrCast(@alignCast(data.?));
        self.sync_idle = 0;
        if (self.host.isActive(self.host.context)) self.sync();
        return 0;
    }

    /// Puts the page, size and chapter in the window's shared widgets.
    pub fn sync(self: *BookView) void {
        const comic = self.book.isComic();
        const count: usize = if (comic) self.book.chapters.len else if (self.book.pages) |p| p.pageCount() else 1;
        const shown: u32 = if (comic) self.chapter else self.page;
        self.host.syncing.* = true;
        self.host.page_spin.setRange(1, @floatFromInt(count));
        self.host.page_spin.setValue(@floatFromInt(shown + 1));
        self.host.syncing.* = false;
        var buf: [400]u8 = undefined;
        self.host.page_total.setText(std.fmt.bufPrintSentinel(&buf, "/ {d}", .{count}, 0) catch "");
        self.host.zoom_label.setText(std.fmt.bufPrintSentinel(&buf, "{d:.0}%", .{self.zoom * 100}, 0) catch "");

        const row = self.book.rowOf(self.chapter);
        if (row) |i| {
            if (self.list.getRowAtIndex(@intCast(i))) |r| self.list.selectRow(r);
        } else self.list.unselectAll();
        const title: []const u8 = if (row) |i| self.book.contents[i].label else "";
        var found: [64]u8 = undefined;
        const matches = if (self.matches.items.len > 0) std.fmt.bufPrint(&found, "   \u{00b7}   match {d} of {d}", .{ self.match_index + 1, self.matches.items.len }) catch "" else "";
        const text = if (comic and !self.book.unreadable)
            std.fmt.bufPrintSentinel(&buf, "Page {d} of {d}{s}", .{ self.chapter + 1, self.book.chapters.len, matches }, 0) catch ""
        else if (self.book.unreadable)
            common.tr("This part of the book cannot be read: it is damaged or protected.")
        else
            std.fmt.bufPrintSentinel(&buf, "Chapter {d} of {d}{s}{s}{s}", .{ self.chapter + 1, self.book.chapters.len, if (title.len > 0) ": " else "", title[0..validPrefix(title, 160)], matches }, 0) catch "";
        self.host.status.setText(text);
    }

    // ---- drawing --------------------------------------------------------------------------------

    fn left(self: *BookView, width: c_int) f64 {
        const o = if (self.shown) |s| s.options.width else 0;
        return @floor(@max(0, @as(f64, @floatFromInt(width)) - o) / 2);
    }

    fn onDraw(_: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *BookView = @ptrCast(@alignCast(data.?));
        const night = self.host.night.*;
        const paper = if (night) book_mod.Page.night else book_mod.Page.paper;
        cr.setSourceRgb(paper[0], paper[1], paper[2]);
        cr.paint();
        const pages = self.ensure() orelse return;
        const o = self.shown.?.options;
        const x = self.left(width);
        const surface = self.drawn(o, night) orelse {
            // Still being drawn: the paper meanwhile.
            if (self.render != null) return;
            cr.setSourceRgb(0.6, 0.2, 0.2);
            cr.selectFontFace("sans-serif", .normal, .normal);
            cr.setFontSize(14);
            cr.moveTo(x + o.margin, 40);
            cr.showText("This page could not be drawn.");
            return;
        };
        cr.setSourceSurface(surface, x, 0);
        cr.paint();

        var rects: [128]book_mod.Rect = undefined;
        for (self.matches.items, 0..) |m, i| {
            if (m.chapter != self.chapter) continue;
            const current = i == self.match_index;
            cr.setSourceRgba(1, if (current) 0.5 else 0.85, 0, if (current) 0.45 else 0.3);
            for (rects[0..pages.rects(self.measure, self.page, m.start, m.end, &rects)]) |r| {
                cr.rectangle(x + r.x, r.y, r.w, r.h);
                cr.fill();
            }
        }
        if (self.sel_end > self.sel_start) {
            cr.setSourceRgba(0.2, 0.45, 0.95, 0.35);
            for (rects[0..pages.rects(self.measure, self.page, self.sel_start, self.sel_end, &rects)]) |r| {
                cr.rectangle(x + r.x, r.y, r.w, r.h);
                cr.fill();
            }
        }
    }

    /// The page's picture, or null: being drawn (the area is redrawn when it is there) or not drawable.
    fn drawn(self: *BookView, o: book_mod.Options, night: bool) ?*cairo.Surface {
        if (self.picture) |p| {
            if (p.chapter == self.chapter and p.page == self.page and p.night == night and std.meta.eql(p.options, o)) return p.surface;
            p.surface.destroy();
            self.picture = null;
        }
        if (self.render != null) return null;
        const key: Key = .{ .chapter = self.chapter, .page = self.page, .options = o, .night = night };
        if (self.failed) |f| if (std.meta.eql(f, key)) return null;
        const dpr = o.pixel_scale;
        const w: c_int = @intFromFloat(@max(1, o.width * dpr));
        const h: c_int = @intFromFloat(@max(1, o.height * dpr));
        const gpa = std.heap.c_allocator;
        const r = gpa.create(Render) catch return null;
        const surface = cairo.Surface.imageCreate(.argb32, w, h);
        r.* = .{ .owner = self, .book = self.book, .key = key, .surface = surface, .cr = cairo.Context.create(surface) };
        self.render = r;
        _ = r.job.start(0);
        return null;
    }

    const Key = struct { chapter: u32, page: u32, options: book_mod.Options, night: bool };

    /// One page drawn by the helper on a thread of its own. It owns its surface until it finishes.
    const Render = struct {
        job: common.background.Job = .{ .work = work, .finish = finish },
        owner: *BookView,
        book: *Book,
        key: Key,
        surface: ?*cairo.Surface,
        cr: *cairo.Context,
        cancel: std.atomic.Value(bool) = .init(false),
        outcome: isolate.Helper.Outcome = .failed,

        fn work(job: *common.background.Job) void {
            const self: *Render = @fieldParentPtr("job", job);
            const k = self.key;
            self.outcome = isolate.shared().drawBookCancellable(self.book, k.chapter, k.page, k.options, k.night, self.cr, &self.cancel);
        }

        fn finish(job: *common.background.Job) void {
            const self: *Render = @fieldParentPtr("job", job);
            const gpa = std.heap.c_allocator;
            defer {
                self.cr.destroy();
                if (self.surface) |sf| sf.destroy();
                gpa.destroy(self);
            }
            // The reader is closing: nothing of it may be touched.
            if (job.abandoned) return;
            const view = self.owner;
            view.render = null;
            const k = self.key;
            // Drawn for a page that is no longer the one shown: the next draw asks again.
            const current = k.chapter == view.chapter and k.page == view.page;
            switch (self.outcome) {
                .drawn => if (current) if (self.surface) |sf| {
                    sf.setDeviceScale(k.options.pixel_scale, k.options.pixel_scale);
                    if (view.picture) |old| old.surface.destroy();
                    view.picture = .{ .surface = sf, .chapter = k.chapter, .page = k.page, .options = k.options, .night = k.night };
                    self.surface = null;
                },
                .failed => view.failed = k,
                .aborted => {},
            }
            view.area.as(gtk.Widget).queueDraw();
        }
    };

    fn onResize(_: *gtk.DrawingArea, _: c_int, _: c_int, self: *BookView) callconv(.c) void {
        self.queueSync();
    }

    // ---- keys, wheel, pointer -------------------------------------------------------------------

    fn onKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, self: *BookView) callconv(.c) c_int {
        if (state.control_mask or state.alt_mask) return 0;
        switch (keyval) {
            gdk.KEY_space => self.turn(!state.shift_mask),
            gdk.KEY_Page_Down, gdk.KEY_Right, gdk.KEY_Down, gdk.KEY_Return => self.turn(true),
            gdk.KEY_Page_Up, gdk.KEY_Left, gdk.KEY_Up => self.turn(false),
            gdk.KEY_BackSpace => self.goBack(),
            else => return 0,
        }
        return 1;
    }

    fn onWheel(ctrl: *gtk.EventControllerScroll, _: f64, dy: f64, self: *BookView) callconv(.c) c_int {
        if (ctrl.as(gtk.EventController).getCurrentEventState().control_mask) {
            self.setZoom(layout_mod.stepZoom(self.zoom, dy < 0));
            return 1;
        }
        // A touchpad sends many small steps: one page for each whole one.
        self.scrolled += dy;
        if (@abs(self.scrolled) < 1) return 1;
        self.turn(self.scrolled > 0);
        self.scrolled = 0;
        return 1;
    }

    fn offsetAt(self: *BookView, x: f64, y: f64) ?u32 {
        const pages = self.ensure() orelse return null;
        return pages.offsetAt(self.measure, self.page, x - self.left(self.area.as(gtk.Widget).getWidth()), y);
    }

    fn linkAt(self: *BookView, x: f64, y: f64) ?book_mod.Link {
        const pages = self.ensure() orelse return null;
        return pages.linkAt(self.page, x - self.left(self.area.as(gtk.Widget).getWidth()), y);
    }

    fn onDragBegin(_: *gtk.GestureDrag, x: f64, y: f64, self: *BookView) callconv(.c) void {
        self.focus();
        self.drag_x = x;
        self.drag_y = y;
        self.moved = false;
        self.drag_from = self.offsetAt(x, y) orelse 0;
    }

    fn onDragUpdate(_: *gtk.GestureDrag, dx: f64, dy: f64, self: *BookView) callconv(.c) void {
        if (!self.moved and @abs(dx) < 4 and @abs(dy) < 4) return;
        self.moved = true;
        const to = self.offsetAt(self.drag_x + dx, self.drag_y + dy) orelse return;
        self.sel_start = @min(self.drag_from, to);
        self.sel_end = @max(self.drag_from, to);
        self.area.as(gtk.Widget).queueDraw();
    }

    fn onDragEnd(_: *gtk.GestureDrag, _: f64, _: f64, self: *BookView) callconv(.c) void {
        if (self.moved) return;
        if (self.sel_end != self.sel_start) {
            self.sel_start = 0;
            self.sel_end = 0;
            self.area.as(gtk.Widget).queueDraw();
        }
        if (self.linkAt(self.drag_x, self.drag_y)) |link| self.follow(link, self.drag_x, self.drag_y);
    }

    /// A double click picks the word.
    fn onClick(_: *gtk.GestureClick, n_press: c_int, x: f64, y: f64, self: *BookView) callconv(.c) void {
        if (n_press != 2) return;
        const at = self.offsetAt(x, y) orelse return;
        const text = (self.book.blocks orelse return).text;
        const word = textsel.wordAt(text, at);
        if (word.start == word.end) return;
        self.sel_start = word.start;
        self.sel_end = word.end;
        self.area.as(gtk.Widget).queueDraw();
    }

    fn onMotion(_: *gtk.EventControllerMotion, x: f64, y: f64, self: *BookView) callconv(.c) void {
        self.area.as(gtk.Widget).setCursorFromName(if (self.linkAt(x, y) != null) "pointer" else null);
    }

    fn follow(self: *BookView, link: book_mod.Link, x: f64, y: f64) void {
        switch (link) {
            .url => |url| self.host.openUri(self.host.context, url),
            .target => |target| {
                const note = self.book.noteText(self.gpa, target) catch null;
                if (note) |text| {
                    defer self.gpa.free(text);
                    return self.popUp(text, x, y);
                }
                const chapter = self.book.chapterOf(target) orelse return self.host.status.setText(common.tr("This link leads outside the reading order."));
                self.jump(chapter, if (target.fragment.len > 0) .{ .fragment = target.fragment } else .{ .offset = 0 });
            },
        }
    }

    fn popUp(self: *BookView, text: []const u8, x: f64, y: f64) void {
        self.dropPopover();
        const z = self.gpa.dupeSentinel(u8, text[0..validPrefix(text, 4000)], 0) catch return;
        defer self.gpa.free(z);
        const label = gtk.Label.new(z.ptr);
        label.setWrap(1);
        label.setXalign(0);
        label.setMaxWidthChars(48);
        label.setSelectable(1);
        label.as(gtk.Widget).setMarginTop(8);
        label.as(gtk.Widget).setMarginBottom(8);
        label.as(gtk.Widget).setMarginStart(10);
        label.as(gtk.Widget).setMarginEnd(10);
        const scroller = gtk.ScrolledWindow.new();
        scroller.setPolicy(.never, .automatic);
        scroller.setPropagateNaturalHeight(1);
        scroller.setPropagateNaturalWidth(1);
        scroller.setMaxContentHeight(320);
        scroller.setChild(label.as(gtk.Widget));
        const pop = gtk.Popover.new();
        pop.setChild(scroller.as(gtk.Widget));
        pop.as(gtk.Widget).setParent(self.area.as(gtk.Widget));
        var rect: gdk.Rectangle = .{ .f_x = @intFromFloat(x), .f_y = @intFromFloat(y), .f_width = 1, .f_height = 1 };
        pop.setPointingTo(&rect);
        self.popover = pop;
        pop.popup();
    }

    fn dropPopover(self: *BookView) void {
        const pop = self.popover orelse return;
        self.popover = null;
        pop.as(gtk.Widget).unparent();
    }

    fn onRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *BookView) callconv(.c) void {
        const i: usize = @intCast(@max(0, row.getIndex()));
        if (i >= self.book.contents.len) return;
        const entry = self.book.contents[i];
        const chapter = entry.chapter orelse return;
        self.jump(chapter, if (entry.fragment.len > 0) .{ .fragment = entry.fragment } else .{ .offset = 0 });
        self.focus();
    }

    // ---- menu, find, copy -----------------------------------------------------------------------

    pub fn find(self: *BookView, needle: []const u8) void {
        self.match_index = 0;
        self.book.find(self.gpa, needle, &self.matches) catch self.matches.clearRetainingCapacity();
        if (self.matches.items.len == 0) {
            self.area.as(gtk.Widget).queueDraw();
            if (needle.len > 0) self.host.status.setText(common.tr("Not found."));
            return;
        }
        for (self.matches.items, 0..) |m, i| {
            if (m.chapter > self.chapter or (m.chapter == self.chapter and m.start >= self.anchor)) {
                self.match_index = i;
                break;
            }
        }
        self.showMatch();
    }

    pub fn step(self: *BookView, forward: bool) void {
        const count = self.matches.items.len;
        if (count == 0) return;
        self.match_index = if (forward) (self.match_index + 1) % count else (self.match_index + count - 1) % count;
        self.showMatch();
    }

    fn showMatch(self: *BookView) void {
        const m = self.matches.items[self.match_index];
        self.go(m.chapter, .{ .offset = m.start });
    }

    /// The range of the text the page shows.
    fn pageRange(self: *BookView) ?[2]u32 {
        const pages = self.ensure() orelse return null;
        const text = (self.book.blocks orelse return null).text;
        const start = pages.pageStart(self.page);
        const end: u32 = if (self.page + 1 < pages.pageCount()) pages.pageStart(self.page + 1) else @intCast(text.len);
        return .{ @min(start, end), end };
    }

    fn copy(self: *BookView, whole_page: bool) void {
        var range: [2]u32 = .{ self.sel_start, self.sel_end };
        if (whole_page or range[0] == range[1]) range = self.pageRange() orelse return;
        const text = (self.book.blocks orelse return).text;
        const end = @min(range[1], text.len);
        if (range[0] >= end) return;
        const z = self.gpa.dupeSentinel(u8, std.mem.trim(u8, text[range[0]..end], "\n"), 0) catch return;
        defer self.gpa.free(z);
        self.host.clipboard_of.getClipboard().setText(z);
        self.host.status.setText(common.tr("Copied."));
    }

    /// A menu action. Those that change a PDF do not apply to a book.
    pub fn perform(self: *BookView, action: []const u8) void {
        const eql = std.mem.eql;
        if (eql(u8, action, "next")) return self.turn(true);
        if (eql(u8, action, "prev")) return self.turn(false);
        if (eql(u8, action, "first")) return self.jump(0, .{ .offset = 0 });
        if (eql(u8, action, "last")) return self.jump(@intCast(self.book.chapters.len - 1), .end);
        if (eql(u8, action, "zoom-in")) return self.setZoom(layout_mod.stepZoom(self.zoom, true));
        if (eql(u8, action, "zoom-out")) return self.setZoom(layout_mod.stepZoom(self.zoom, false));
        if (eql(u8, action, "zoom-100")) return self.setZoom(1);
        if (eql(u8, action, "copy")) return self.copy(false);
        if (eql(u8, action, "copy-text")) return self.copy(true);
        if (eql(u8, action, "select-all")) {
            const range = self.pageRange() orelse return;
            self.sel_start = range[0];
            self.sel_end = range[1];
            return self.area.as(gtk.Widget).queueDraw();
        }
        if (eql(u8, action, "find-next")) return self.step(true);
        if (eql(u8, action, "find-prev")) return self.step(false);
        if (eql(u8, action, "toggle-sidebar")) return self.sidebar.setVisible(@intFromBool(self.sidebar.getVisible() == 0));
        self.host.status.setText(common.tr("That is not available for ebooks."));
    }
};

/// How many bytes of `text`, at most `max`, end on a whole character.
fn validPrefix(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var n = max;
    while (n > 0 and text[n] & 0xc0 == 0x80) n -= 1;
    return n;
}
