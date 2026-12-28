// SPDX-License-Identifier: GPL-2.0-or-later
//! Drawing pages in a process of its own. A PDF or an ebook is hostile input:
//! its fonts, pictures and drawing go through hand-written parsers and C
//! decoders (stb, OpenJPEG, jbig2dec). Here they run in a helper, the same program started with
//! `--render-helper`, which is given the file's bytes and nothing else:
//!
//!  - Landlock takes away every file but the font folders (read only), and with
//!    a new enough kernel TCP too; `no_new_privs` is set;
//!  - a seccomp filter refuses every socket call (UDP and unix sockets, which
//!    Landlock leaves open, included), whatever the kernel's Landlock;
//!  - memory, processor time and open files are limited;
//!  - a page that takes too long gets the helper killed, not the window frozen.
//!
//! The helper sends back the pixels of the page; the window paints them. If the
//! helper dies, or hangs, the page shows nothing and the window goes on. Where
//! Landlock is missing the helper still runs, limited but not shut in, and says
//! so once in the log (by design: docs/manpages/dkde-pdf.1.md).
//!
//! The boundary (R5-PDF-002): the drawing, and the text layout of a page (`Kind.text`) that Find and
//! the scan for pages without text (OCR) use, run in the helper. Neither runs on the window's thread:
//! they are asked for from jobs (main.zig `RenderJob`, `SearchJob`, `ScanJob`), which the window can
//! cancel. What still runs in the window's process: the parse of the document structure (editing
//! needs the parsed document there), the layout of a page for selecting, copying and showing a match
//! (the window asks for it one page at a time, and adopts the helper's layouts of the pages a search
//! found), links, forms, annotations, and the ebook parse (`book.Book.open`, `find`). Moving those
//! needs the helper to answer many small questions in the middle of editing, which the one-request,
//! one-reply protocol here cannot do without being redesigned.
//!
//! Wire format: native-endian structs, over the helper's stdin and stdout.

const std = @import("std");
const glib = @import("glib2");
const cairo = @import("cairo1");
const render = @import("pdfrender");
const imgcodec = @import("imgcodec");
const pdf = @import("pdf");
const book = @import("book.zig");
const shaper = @import("shaper.zig");

extern fn read(fd: c_int, buf: [*]u8, n: usize) isize;
extern fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
extern fn close(fd: c_int) c_int;
extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
extern fn kill(pid: c_int, sig: c_int) c_int;
extern fn poll(fds: [*]PollFd, n: c_ulong, timeout: c_int) c_int;
extern fn prctl(option: c_int, ...) c_int;
extern fn syscall(number: c_long, ...) c_long;
extern fn setrlimit(resource: c_int, limit: *const Rlimit) c_int;
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern fn cairo_image_surface_create_for_data(data: [*]u8, format: c_int, w: c_int, h: c_int, stride: c_int) *cairo.Surface;
extern fn cairo_image_surface_get_data(s: *cairo.Surface) [*]u8;
extern fn cairo_image_surface_get_stride(s: *cairo.Surface) c_int;
extern fn cairo_image_surface_get_width(s: *cairo.Surface) c_int;
extern fn cairo_image_surface_get_height(s: *cairo.Surface) c_int;

const PollFd = extern struct { fd: c_int, events: c_short, revents: c_short };
const Rlimit = extern struct { cur: u64, max: u64 };

const pollin: c_short = 1;
const o_path = 0o10000000;
const o_cloexec = 0o2000000;
const sigkill = 9;
const eagain = 11;
const eintr = 4;

/// The last call failed only because it would block, or was interrupted.
fn again() bool {
    const e = std.c._errno().*;
    return e == eagain or e == eintr;
}

/// Longest the window waits for one page.
const page_timeout_ms: c_int = 30_000;
/// How long one wait for the helper lasts before the cancel is looked at again.
const poll_slice_ms: c_int = 100;
/// Largest picture the helper is asked for: more than any screen or print.
const max_side = 16384;
const max_pixels: u64 = 128 * 1000 * 1000;

/// The pixels per point to draw a `w` by `h` point page with: `wanted`, or as
/// many as keep the picture within what the helper draws (R3-VWR-007).
pub fn fittingRatio(w: f64, h: f64, wanted: f64) f64 {
    const side = @as(f64, max_side) / @max(w, h, 1);
    const area = @sqrt(@as(f64, @floatFromInt(max_pixels)) / @max(w * h, 1));
    return @min(wanted, side, area);
}

/// The largest document the helper is given (R5-PDF-007).
const max_document = 1 << 30;

const Kind = enum(u32) { open = 1, render = 2, open_book = 3, render_book = 4, text = 5 };

const Request = extern struct {
    kind: u32,
    /// open: bytes' length. render: the page.
    a: u32,
    /// open: password's length. render: width in pixels.
    b: u32,
    /// render: height in pixels.
    c: u32,
};

const Render = extern struct {
    scale: f64,
    xx: f64,
    yx: f64,
    xy: f64,
    yy: f64,
    x0: f64,
    y0: f64,
};

/// Follows a `render_book` request (a: the chapter, b and c: the picture).
const BookPage = extern struct {
    width: f64,
    height: f64,
    margin: f64,
    font_size: f64,
    pixel_scale: f64,
    page: u32,
    night: u32,
    /// Nonzero: a comic page (see `book.options`).
    comic: u32,
};

/// The helper's answer to `Kind.text` (a: the page): when `status` is 0, `text_len` bytes of text and `box_count`
/// `WireBox`es follow.
const TextReply = extern struct {
    /// 0: laid out. 1: the page could not be laid out.
    status: u32,
    box_count: u32,
    text_len: u32,
    sandbox: u32,
};

/// `pdf.text.Box` on the wire.
const WireBox = extern struct { start: u32, end: u32, x0: f64, y0: f64, x1: f64, y1: f64 };

/// The most text and glyph boxes one page's answer may hold; a larger one is a helper gone wrong.
const max_page_text = 32 << 20;
const max_page_boxes = 1 << 20;

const Reply = extern struct {
    /// 0: drawn. 1: the page could not be drawn. 2: the file could not be opened.
    status: u32,
    incomplete: u32,
    /// Bytes of `key\tcount\n` lines that follow, then the pixels.
    diag_len: u32,
    sandbox: u32,
};

// ---- the parent's side ------------------------------------------------------------------------

pub const Helper = struct {
    pid: glib.Pid = 0,
    to: c_int = -1,
    from: c_int = -1,
    /// The document the helper holds, by its serial.
    loaded: u64 = 0,
    told: bool = false,
    /// When the exchange under way must be over (`glib.getMonotonicTime`, microseconds), for the whole
    /// of it: a helper that trickles bytes does not get a fresh wait each time (R5-PDF-001).
    deadline: i64 = 0,
    /// The last failure was the deadline (or a cancel): the page is not tried again here.
    timed_out: bool = false,
    /// One exchange at a time: the window thread and a background draw take turns (R5-PDF-001).
    busy: std.atomic.Value(bool) = .init(false),
    /// The window thread wants the helper: the draw in hand gives up.
    abort: std.atomic.Value(bool) = .init(false),
    /// Set by the owner of a background draw to end it soon (a tab closing).
    cancel: ?*const std.atomic.Value(bool) = null,

    /// What a draw came to.
    pub const Outcome = enum { drawn, failed, aborted };

    /// Takes the helper for one exchange. `cancel` null: the window thread, which has a draw running
    /// in the background told to give up. Otherwise a background draw, which waits its turn.
    pub fn acquire(self: *Helper, cancel: ?*const std.atomic.Value(bool)) bool {
        var spins: u32 = 0;
        while (self.busy.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) {
            if (cancel) |c| {
                if (c.load(.acquire)) return false;
            } else {
                // The deadline of the draw in hand bounds this; the extra is for a slow helper to notice.
                if (spins > 4000) return false;
                self.abort.store(true, .release);
            }
            spins += 1;
            glib.usleep(1000);
        }
        self.abort.store(false, .release);
        self.cancel = cancel;
        return true;
    }

    pub fn release(self: *Helper) void {
        self.cancel = null;
        self.busy.store(false, .release);
    }

    fn aborted(self: *const Helper) bool {
        if (self.abort.load(.acquire)) return true;
        const c = self.cancel orelse return false;
        return c.load(.acquire);
    }

    /// Waits for `fd`: false at the deadline, on a cancel, or on an error. Looks at the cancel often.
    fn wait(self: *Helper, fd: c_int, events: c_short) bool {
        while (true) {
            if (self.aborted()) {
                self.timed_out = true;
                return false;
            }
            const ms = self.left();
            if (ms == 0) {
                self.timed_out = true;
                return false;
            }
            var fds = [_]PollFd{.{ .fd = fd, .events = events, .revents = 0 }};
            const ready = poll(&fds, 1, @min(ms, poll_slice_ms));
            if (ready > 0) return true;
            if (ready < 0) return false;
        }
    }

    /// Starts the clock of one exchange.
    fn arm(self: *Helper) void {
        self.deadline = glib.getMonotonicTime() + @as(i64, page_timeout_ms) * 1000;
        self.timed_out = false;
    }

    /// Milliseconds left to the deadline, 0 when it has passed.
    fn left(self: *Helper) c_int {
        const us = self.deadline - glib.getMonotonicTime();
        return if (us <= 0) 0 else @intCast(@min(@divTrunc(us + 999, 1000), page_timeout_ms));
    }

    pub fn alive(self: *const Helper) bool {
        return self.pid != 0;
    }

    fn start(self: *Helper) bool {
        // The link, not its target: the running build, even after an upgrade has removed its file.
        var argv = [_:null]?[*:0]u8{ @constCast("/proc/self/exe"), @constCast("--render-helper"), null };
        var pid: glib.Pid = 0;
        var in_fd: c_int = -1;
        var out_fd: c_int = -1;
        var err: ?*glib.Error = null;
        if (glib.spawnAsyncWithPipes(null, &argv, null, .{ .cloexec_pipes = true, .child_inherits_stderr = true }, null, null, &pid, &in_fd, &out_fd, null, &err) == 0) {
            if (err) |e| {
                std.log.warn("the page helper could not be started: {s}", .{e.f_message orelse "unknown"});
                e.free();
            }
            return false;
        }
        // A write to a helper that does not read would block past the deadline: wait with poll instead.
        _ = fcntl(in_fd, 4, @as(c_int, 0o4000)); // F_SETFL, O_NONBLOCK
        _ = fcntl(out_fd, 4, @as(c_int, 0o4000));
        self.pid = pid;
        self.to = in_fd;
        self.from = out_fd;
        self.loaded = 0;
        return true;
    }

    /// Stops the helper, if there is one.
    pub fn stop(self: *Helper) void {
        if (self.to >= 0) _ = close(self.to);
        if (self.from >= 0) _ = close(self.from);
        if (self.pid != 0) _ = kill(self.pid, sigkill);
        glib.spawnClosePid(self.pid);
        self.pid = 0;
        self.to = -1;
        self.from = -1;
        self.loaded = 0;
    }

    fn sendAll(self: *Helper, data: []const u8) bool {
        var done: usize = 0;
        while (done < data.len) {
            if (!self.wait(self.to, 4)) return false; // POLLOUT
            const n = write(self.to, data[done..].ptr, data.len - done);
            if (n < 0 and again()) continue;
            if (n <= 0) return false;
            done += @intCast(n);
        }
        return true;
    }

    fn readAll(self: *Helper, buf: []u8) bool {
        var done: usize = 0;
        while (done < buf.len) {
            if (!self.wait(self.from, pollin)) return false;
            const n = read(self.from, buf[done..].ptr, buf.len - done);
            if (n < 0 and again()) continue;
            if (n <= 0) return false;
            done += @intCast(n);
        }
        return true;
    }

    fn give(self: *Helper, doc: *render.Document) bool {
        if (self.loaded == doc.serial) return true;
        const req: Request = .{ .kind = @backingInt(Kind.open), .a = @intCast(doc.bytes.len), .b = @intCast(doc.password.len), .c = 0 };
        if (!self.sendAll(std.mem.asBytes(&req)) or !self.sendAll(doc.bytes) or !self.sendAll(doc.password)) return false;
        var reply: Reply = undefined;
        if (!self.readAll(std.mem.asBytes(&reply))) return false;
        self.noteSandbox(reply.sandbox);
        if (reply.status != 0) return false;
        self.loaded = doc.serial;
        return true;
    }

    fn giveBook(self: *Helper, b: *book.Book) bool {
        if (self.loaded == b.serial) return true;
        const req: Request = .{ .kind = @backingInt(Kind.open_book), .a = @intCast(b.bytes.len), .b = 0, .c = 0 };
        if (!self.sendAll(std.mem.asBytes(&req)) or !self.sendAll(b.bytes)) return false;
        var reply: Reply = undefined;
        if (!self.readAll(std.mem.asBytes(&reply))) return false;
        self.noteSandbox(reply.sandbox);
        if (reply.status != 0) return false;
        self.loaded = b.serial;
        return true;
    }

    /// Draws page `page` of a chapter, laid out as `o` says, over the whole of
    /// the image surface `cr` draws on. False when it could not be done.
    pub fn drawBook(self: *Helper, b: *book.Book, chapter: u32, page: u32, o: book.Options, night: bool, cr: *cairo.Context) bool {
        return self.drawBookCancellable(b, chapter, page, o, night, cr, null) == .drawn;
    }

    /// As `drawBook`; `cancel` as for `drawCancellable`.
    pub fn drawBookCancellable(self: *Helper, b: *book.Book, chapter: u32, page: u32, o: book.Options, night: bool, cr: *cairo.Context, cancel: ?*const std.atomic.Value(bool)) Outcome {
        if (!self.acquire(cancel)) return if (cancel != null) .aborted else .failed;
        defer self.release();
        const target = cr.getTarget();
        const w = cairo_image_surface_get_width(target);
        const h = cairo_image_surface_get_height(target);
        if (w <= 0 or h <= 0 or w > max_side or h > max_side or @as(u64, @intCast(w)) * @as(u64, @intCast(h)) > max_pixels) return .failed;
        const req: Request = .{ .kind = @backingInt(Kind.render_book), .a = chapter, .b = @intCast(w), .c = @intCast(h) };
        const bp: BookPage = .{ .width = o.width, .height = o.height, .margin = o.margin, .font_size = o.font_size, .pixel_scale = o.pixel_scale, .page = page, .night = @intFromBool(night), .comic = @intFromBool(b.isComic()) };
        for (0..2) |_| {
            if (!self.alive() and !self.start()) return .failed;
            self.arm();
            if (self.giveBook(b) and self.sendAll(std.mem.asBytes(&req)) and self.sendAll(std.mem.asBytes(&bp))) {
                var reply: Reply = undefined;
                if (self.readAll(std.mem.asBytes(&reply)) and reply.diag_len == 0) {
                    if (reply.status != 0) return .failed;
                    if (self.paintReply(w, h, cr)) return .drawn;
                }
            }
            self.stop();
            if (self.aborted()) return .aborted;
            if (self.timed_out) return .failed;
        }
        return .failed;
    }

    /// Reads the pixels that follow a reply and paints them.
    fn paintReply(self: *Helper, w: c_int, h: c_int, cr: *cairo.Context) bool {
        const gpa = std.heap.c_allocator;
        const stride: usize = @as(usize, @intCast(w)) * 4;
        const pixels = gpa.alloc(u8, stride * @as(usize, @intCast(h))) catch return false;
        defer gpa.free(pixels);
        if (!self.readAll(pixels)) return false;
        paintPixels(pixels, w, h, cr);
        return true;
    }

    fn paintPixels(pixels: []u8, w: c_int, h: c_int, cr: *cairo.Context) void {
        const surface = cairo_image_surface_create_for_data(pixels.ptr, 0, w, h, w * 4);
        defer surface.destroy();
        cr.save();
        defer cr.restore();
        cr.identityMatrix();
        cr.setSourceSurface(surface, 0, 0);
        cr.paint();
    }

    fn noteSandbox(self: *Helper, level: u32) void {
        if (self.told) return;
        self.told = true;
        switch (level) {
            2 => std.log.info("pages are drawn in a helper process with no access to files or the network", .{}),
            1 => std.log.info("pages are drawn in a helper process with no access to files", .{}),
            else => std.log.warn("pages are drawn in a helper process, but this kernel has no Landlock: it can still read the user's files", .{}),
        }
    }

    /// Draws page `index` of `doc` onto `cr`, which must draw on an image
    /// surface, as `render.renderPage` would. False when it could not be done
    /// there (the helper is not to be had, or died), with the reason noted in
    /// `diag`; the page is then left as it was.
    pub fn draw(self: *Helper, doc: *render.Document, index: usize, cr: *cairo.Context, scale: f64, diag: *render.Diag) bool {
        return self.drawCancellable(doc, index, cr, scale, diag, null) == .drawn;
    }

    /// As `draw`. With `cancel` it is for a thread of its own (it waits for its turn, and ends soon
    /// once `cancel` is set); with null, for the window's thread.
    pub fn drawCancellable(self: *Helper, doc: *render.Document, index: usize, cr: *cairo.Context, scale: f64, diag: *render.Diag, cancel: ?*const std.atomic.Value(bool)) Outcome {
        const target = cr.getTarget();
        const w = cairo_image_surface_get_width(target);
        const h = cairo_image_surface_get_height(target);
        if (w <= 0 or h <= 0 or w > max_side or h > max_side or @as(u64, @intCast(w)) * @as(u64, @intCast(h)) > max_pixels) {
            diag.note("helper-size", "");
            return .failed;
        }
        // The helper takes at most this much, and the request holds the length in 32 bits.
        if (doc.bytes.len > max_document or doc.password.len > 4096) {
            diag.note("helper-size", "");
            return .failed;
        }
        if (!self.acquire(cancel)) {
            diag.note("helper-busy", "");
            return if (cancel != null) .aborted else .failed;
        }
        defer self.release();
        var m: cairo.Matrix = undefined;
        cr.getMatrix(&m);
        // One retry: a helper that died while idle is replaced.
        for (0..2) |attempt| {
            if (!self.alive() and !self.start()) {
                diag.note("helper-unavailable", "");
                return .failed;
            }
            self.arm();
            if (self.exchange(doc, index, scale, m, w, h, cr, diag)) return .drawn;
            self.stop();
            if (self.aborted()) return .aborted;
            if (self.timed_out) {
                diag.note("helper-failed", "");
                return .failed;
            }
            if (attempt == 1) diag.note("helper-failed", "");
        }
        return .failed;
    }

    /// What `pageText` came to: `.drawn` means the layout is there (the name is shared with drawing).
    pub const TextAnswer = struct { outcome: Outcome, layout: ?pdf.text.Layout = null };

    /// The text of page `index` with the position of every glyph, laid out in the helper (R5-PDF-002). The
    /// layout is allocated from `a`; the caller frees it. For a thread of its own, as `drawCancellable`:
    /// `.aborted` is a cancel, or the window thread taking the helper (the caller may ask again).
    pub fn pageText(self: *Helper, a: std.mem.Allocator, doc: *render.Document, index: usize, cancel: ?*const std.atomic.Value(bool)) TextAnswer {
        if (doc.bytes.len > max_document or doc.password.len > 4096) return .{ .outcome = .failed };
        if (!self.acquire(cancel)) return .{ .outcome = if (cancel != null) .aborted else .failed };
        defer self.release();
        for (0..2) |_| {
            if (!self.alive() and !self.start()) return .{ .outcome = .failed };
            self.arm();
            switch (self.textExchange(a, doc, index)) {
                .layout => |l| return .{ .outcome = .drawn, .layout = l },
                .page_failed => return .{ .outcome = .failed },
                .broken => {},
            }
            self.stop();
            if (self.aborted()) return .{ .outcome = .aborted };
            if (self.timed_out) return .{ .outcome = .failed };
        }
        return .{ .outcome = .failed };
    }

    const TextResult = union(enum) { layout: pdf.text.Layout, page_failed, broken };

    fn textExchange(self: *Helper, a: std.mem.Allocator, doc: *render.Document, index: usize) TextResult {
        if (!self.give(doc)) return .broken;
        const req: Request = .{ .kind = @backingInt(Kind.text), .a = @intCast(index), .b = 0, .c = 0 };
        if (!self.sendAll(std.mem.asBytes(&req))) return .broken;
        var reply: TextReply = undefined;
        if (!self.readAll(std.mem.asBytes(&reply))) return .broken;
        self.noteSandbox(reply.sandbox);
        if (reply.status != 0) return .page_failed;
        if (reply.text_len > max_page_text or reply.box_count > max_page_boxes) return .broken;
        // `errdefer` does not run for a `.broken` result: these are freed unless the layout is returned.
        var handed_over = false;
        const text = a.alloc(u8, reply.text_len) catch return .broken;
        defer if (!handed_over) a.free(text);
        if (!self.readAll(text)) return .broken;
        const wire = a.alloc(WireBox, reply.box_count) catch return .broken;
        defer a.free(wire);
        if (!self.readAll(std.mem.sliceAsBytes(wire))) return .broken;
        const boxes = a.alloc(pdf.text.Box, reply.box_count) catch return .broken;
        defer if (!handed_over) a.free(boxes);
        for (wire, boxes) |w, *b| {
            // The helper is the part that reads hostile files: its offsets are not trusted.
            if (w.start > w.end or w.end > text.len) return .broken;
            b.* = .{ .start = w.start, .end = w.end, .rect = .{ .x0 = w.x0, .y0 = w.y0, .x1 = w.x1, .y1 = w.y1 } };
        }
        handed_over = true;
        return .{ .layout = .{ .text = text, .boxes = boxes } };
    }

    fn exchange(self: *Helper, doc: *render.Document, index: usize, scale: f64, m: cairo.Matrix, w: c_int, h: c_int, cr: *cairo.Context, diag: *render.Diag) bool {
        if (!self.give(doc)) return false;
        const req: Request = .{ .kind = @backingInt(Kind.render), .a = @intCast(index), .b = @intCast(w), .c = @intCast(h) };
        const rr: Render = .{ .scale = scale, .xx = m.xx, .yx = m.yx, .xy = m.xy, .yy = m.yy, .x0 = m.x0, .y0 = m.y0 };
        if (!self.sendAll(std.mem.asBytes(&req)) or !self.sendAll(std.mem.asBytes(&rr))) return false;
        var reply: Reply = undefined;
        if (!self.readAll(std.mem.asBytes(&reply))) return false;
        if (reply.diag_len > 1 << 20) return false;
        const gpa = std.heap.c_allocator;
        const text = gpa.alloc(u8, reply.diag_len) catch return false;
        defer gpa.free(text);
        if (!self.readAll(text)) return false;
        const stride: usize = @as(usize, @intCast(w)) * 4;
        const pixels = gpa.alloc(u8, stride * @as(usize, @intCast(h))) catch return false;
        defer gpa.free(pixels);
        if (reply.status == 0 and !self.readAll(pixels)) return false;
        // What the helper noticed on the page.
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
            const times = std.fmt.parseInt(u32, line[tab + 1 ..], 10) catch continue;
            for (0..@min(times, 1000)) |_| diag.note(line[0..tab], "");
        }
        diag.page = index;
        diag.incomplete = reply.incomplete != 0;
        if (reply.status == 0) paintPixels(pixels, w, h, cr);
        return true;
    }
};

var shared_helper: Helper = .{};

/// The one helper of the program, for the window that draws (one thread).
pub fn shared() *Helper {
    return &shared_helper;
}

/// Draws as `render.renderPage`, but in the helper. Where there is none to be
/// had, the page is not drawn in the program's own process: it is left blank
/// and noted.
/// False when the page was not drawn, for the caller to say so.
pub fn renderPage(doc: *render.Document, index: usize, cr: *cairo.Context, scale: f64, diag: *render.Diag) bool {
    if (shared().draw(doc, index, cr, scale, diag)) return true;
    std.log.warn("page {d} not drawn: the page helper did not answer", .{index + 1});
    return false;
}

/// `renderPage` for a thread of its own: it waits for the helper's turn and ends soon once `cancel` is set.
pub fn renderPageJob(doc: *render.Document, index: usize, cr: *cairo.Context, scale: f64, diag: *render.Diag, cancel: *const std.atomic.Value(bool)) Helper.Outcome {
    const outcome = shared().drawCancellable(doc, index, cr, scale, diag, cancel);
    if (outcome == .failed) std.log.warn("page {d} not drawn: the page helper did not answer", .{index + 1});
    return outcome;
}

// ---- the helper's side ------------------------------------------------------------------------

fn fdRead(buf: []u8) bool {
    var done: usize = 0;
    while (done < buf.len) {
        const n = read(0, buf[done..].ptr, buf.len - done);
        if (n <= 0) return false;
        done += @intCast(n);
    }
    return true;
}

fn fdWrite(data: []const u8) bool {
    var done: usize = 0;
    while (done < data.len) {
        const n = write(1, data[done..].ptr, data.len - done);
        if (n <= 0) return false;
        done += @intCast(n);
    }
    return true;
}

/// Where the fonts are: the only files the helper may read besides the system's
/// libraries. Fontconfig reads them while drawing.
const readable = [_][*:0]const u8{
    "/usr/share/fonts",
    "/usr/local/share/fonts",
    "/usr/share/X11/fonts",
    "/usr/share/fontconfig",
    "/etc/fonts",
    "/var/cache/fontconfig",
    "/usr/lib",
    "/usr/lib64",
    "/lib",
    "/lib64",
};

const LandlockPath = extern struct { allowed: u64 align(1), fd: i32 align(1) };

/// One classic-BPF instruction, as `struct sock_filter`.
const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const SockFprog = extern struct { len: u16, filter: [*]const SockFilter };

const bpf_ld_w_abs: u16 = 0x20;
const bpf_jeq_k: u16 = 0x15;
const bpf_jge_k: u16 = 0x35;
const bpf_ret_k: u16 = 0x06;
const seccomp_ret_allow: u32 = 0x7fff0000;
const seccomp_ret_kill_process: u32 = 0x80000000;
const seccomp_ret_errno: u32 = 0x00050000 | 1; // EPERM

const audit_arch: u32 = switch (@import("builtin").cpu.arch) {
    .x86_64 => 0xc000003e,
    .aarch64 => 0xc00000b7,
    .riscv64 => 0xc00000f3,
    else => 0,
};

/// Syscalls that make or use a socket. The helper talks over the pipes it was
/// started with and needs no other; Landlock does not cover UDP or AF_UNIX
/// (R2-PDF-002), so these are refused for good. io_uring goes with them: a ring
/// makes and connects sockets without any of those calls (R3-VWR-001). The
/// calls that reach other processes or the kernel's tracing go too (R5-PDF-005), signals
/// among them: a compromised helper must not be able to kill the user's processes (Landlock
/// scopes signals only from ABI 6). A crash still ends the helper: the parent sees it die.
const denied_syscalls = [_]std.os.linux.SYS{ .socket, .socketpair, .connect, .bind, .listen, .accept, .accept4, .sendto, .sendmsg, .sendmmsg, .io_uring_setup, .io_uring_enter, .io_uring_register, .ptrace, .process_vm_readv, .process_vm_writev, .pidfd_open, .pidfd_getfd, .pidfd_send_signal, .kcmp, .perf_event_open, .bpf, .userfaultfd, .kill, .tkill, .tgkill, .rt_sigqueueinfo, .rt_tgsigqueueinfo };

/// Installs a seccomp filter that fails every socket syscall with EPERM (and
/// kills the helper on a foreign ABI). False when it could not be installed.
fn denySockets() bool {
    if (audit_arch == 0) return false;
    _ = prctl(4, @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)); // PR_SET_DUMPABLE: not traceable by its own user
    const n = denied_syscalls.len;
    var prog: [6 + 2 * n + 1]SockFilter = undefined;
    prog[0] = .{ .code = bpf_ld_w_abs, .jt = 0, .jf = 0, .k = 4 }; // seccomp_data.arch
    prog[1] = .{ .code = bpf_jeq_k, .jt = 1, .jf = 0, .k = audit_arch };
    prog[2] = .{ .code = bpf_ret_k, .jt = 0, .jf = 0, .k = seccomp_ret_kill_process };
    prog[3] = .{ .code = bpf_ld_w_abs, .jt = 0, .jf = 0, .k = 0 }; // seccomp_data.nr
    // x32 calls carry bit 30 and would dodge the list below.
    prog[4] = .{ .code = bpf_jge_k, .jt = 0, .jf = 1, .k = 0x40000000 };
    prog[5] = .{ .code = bpf_ret_k, .jt = 0, .jf = 0, .k = seccomp_ret_kill_process };
    inline for (denied_syscalls, 0..) |sc, j| {
        prog[6 + 2 * j] = .{ .code = bpf_jeq_k, .jt = 0, .jf = 1, .k = @backingInt(sc) };
        prog[7 + 2 * j] = .{ .code = bpf_ret_k, .jt = 0, .jf = 0, .k = seccomp_ret_errno };
    }
    prog[6 + 2 * n] = .{ .code = bpf_ret_k, .jt = 0, .jf = 0, .k = seccomp_ret_allow };
    const fprog: SockFprog = .{ .len = prog.len, .filter = &prog };
    _ = prctl(38, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)); // PR_SET_NO_NEW_PRIVS
    return prctl(22, @as(c_ulong, 2), @intFromPtr(&fprog), @as(c_ulong, 0), @as(c_ulong, 0)) == 0; // PR_SET_SECCOMP, FILTER
}

const sys_landlock_create_ruleset = 444;
const sys_landlock_add_rule = 445;
const sys_landlock_restrict_self = 446;

/// 0: nothing could be taken away. 1: files. 2: files and the network.
fn shutIn() u32 {
    const sockets_denied = denySockets();
    const level = shutInFiles();
    // With the sockets refused by seccomp the network is shut whatever Landlock says.
    return if (level == 1 and sockets_denied) 2 else level;
}

fn shutInFiles() u32 {
    _ = prctl(38, @as(c_ulong, 1), @as(c_ulong, 0), @as(c_ulong, 0), @as(c_ulong, 0)); // PR_SET_NO_NEW_PRIVS
    const abi = syscall(sys_landlock_create_ruleset, @as(?*anyopaque, null), @as(usize, 0), @as(u32, 1));
    if (abi < 1) return 0;
    // Every kind of file access this kernel knows is refused; reading is then
    // given back for the folders above.
    var handled: u64 = 0x1FFF;
    if (abi >= 2) handled |= 1 << 13;
    if (abi >= 3) handled |= 1 << 14;
    if (abi >= 5) handled |= 1 << 15;
    const attr_fs: [1]u64 = .{handled};
    // bind and connect (TCP); from ABI 6 also no abstract unix sockets and no signals out
    const attr_net: [3]u64 = .{ handled, 3, if (abi >= 6) 3 else 0 };
    const ruleset: c_long = if (abi >= 4)
        syscall(sys_landlock_create_ruleset, &attr_net, @as(usize, if (abi >= 6) 24 else 16), @as(u32, 0))
    else
        syscall(sys_landlock_create_ruleset, &attr_fs, @as(usize, 8), @as(u32, 0));
    if (ruleset < 0) return 0;
    const rfd: c_int = @intCast(ruleset);
    defer _ = close(rfd);
    const read_access: u64 = (1 << 2) | (1 << 3); // READ_FILE, READ_DIR
    var home_buf: [4][512]u8 = undefined;
    var extra: [4]?[*:0]const u8 = .{ null, null, null, null };
    if (getenv("HOME")) |home| {
        const h = std.mem.span(home);
        const names = [_][]const u8{ ".fonts", ".local/share/fonts", ".cache/fontconfig", ".config/fontconfig" };
        for (names, 0..) |name, i| {
            if (std.fmt.bufPrintSentinel(&home_buf[i], "{s}/{s}", .{ h, name }, 0)) |p| extra[i] = p.ptr else |_| {}
        }
    }
    for (readable ++ extra) |maybe| {
        const path = maybe orelse continue;
        const dir = open(path, o_path | o_cloexec);
        if (dir < 0) continue;
        defer _ = close(dir);
        const rule: LandlockPath = .{ .allowed = read_access, .fd = dir };
        _ = syscall(sys_landlock_add_rule, rfd, @as(u32, 1), &rule, @as(u32, 0));
    }
    if (syscall(sys_landlock_restrict_self, rfd, @as(u32, 0)) != 0) return 0;
    return if (abi >= 4) 2 else 1;
}

fn limits() void {
    const caps = [_]struct { c_int, u64 }{
        .{ 9, 3 << 30 }, // RLIMIT_AS
        .{ 0, 300 }, // RLIMIT_CPU, seconds
        .{ 4, 0 }, // RLIMIT_CORE
        .{ 7, 64 }, // RLIMIT_NOFILE
        .{ 6, 0 }, // RLIMIT_NPROC: no new processes
    };
    for (caps) |c| _ = setrlimit(c.@"0", &.{ .cur = c.@"1", .max = c.@"1" });
}

/// The helper: runs until its input ends. Called before anything else starts.
pub fn runHelper() u8 {
    const gpa = std.heap.c_allocator;
    // What is loaded lazily is loaded now, while files can still be opened: the
    // codec libraries, and the fonts that fontconfig finds.
    render.preloadCodecs();
    {
        const s = cairo.Surface.imageCreate(.argb32, 8, 8);
        defer s.destroy();
        const cr = cairo.Context.create(s);
        defer cr.destroy();
        cr.selectFontFace("sans-serif", .normal, .normal);
        cr.setFontSize(8);
        cr.showText("A");
    }
    shaper.warmUp();
    limits();
    // This process is already the one that can be lost, and may not make more.
    imgcodec.isolate_decoding = false;
    const level = shutIn();
    var doc: ?*render.Document = null;
    // The text layout's renderer reads `doc`: it goes first.
    var text_renderer: ?pdf.Renderer = null;
    defer {
        if (text_renderer) |*t| t.deinit();
        if (doc) |d| d.close();
    }
    var diag = render.Diag.init(gpa);
    defer diag.deinit();
    // At most one of `doc` and `novel` is held.
    var novel: ?*book.Book = null;
    defer if (novel) |b| b.close();
    const measure_surface = cairo.Surface.imageCreate(.argb32, 8, 8);
    defer measure_surface.destroy();
    const measure = cairo.Context.create(measure_surface);
    defer measure.destroy();

    while (true) {
        var req: Request = undefined;
        if (!fdRead(std.mem.asBytes(&req))) return 0;
        switch (req.kind) {
            @backingInt(Kind.open) => {
                if (text_renderer) |*t| t.deinit();
                text_renderer = null;
                if (doc) |d| d.close();
                doc = null;
                if (novel) |b| b.close();
                novel = null;
                var status: u32 = 2;
                if (req.a > 0 and req.a <= max_document and req.b <= 4096) blk: {
                    const bytes = gpa.alloc(u8, req.a) catch return 1;
                    defer gpa.free(bytes);
                    const password = gpa.alloc(u8, req.b) catch return 1;
                    defer gpa.free(password);
                    if (!fdRead(bytes) or !fdRead(password)) return 0;
                    doc = render.Document.openFromMemoryWithPassword(gpa, bytes, password) catch break :blk;
                    status = 0;
                } else return 1;
                const reply: Reply = .{ .status = status, .incomplete = 0, .diag_len = 0, .sandbox = level };
                if (!fdWrite(std.mem.asBytes(&reply))) return 0;
            },
            @backingInt(Kind.render) => {
                var rr: Render = undefined;
                if (!fdRead(std.mem.asBytes(&rr))) return 0;
                const w: usize = req.b;
                const h: usize = req.c;
                if (doc == null or w == 0 or h == 0 or w > max_side or h > max_side or @as(u64, w) * h > max_pixels) return 1;
                const surface = cairo.Surface.imageCreate(.argb32, @intCast(w), @intCast(h));
                defer surface.destroy();
                const cr = cairo.Context.create(surface);
                defer cr.destroy();
                cr.setSourceRgb(1, 1, 1);
                cr.paint();
                var m: cairo.Matrix = undefined;
                m.init(rr.xx, rr.yx, rr.xy, rr.yy, rr.x0, rr.y0);
                cr.setMatrix(&m);
                var status: u32 = 0;
                // Started over: clearing the map alone would leak its keys (R3-VWR-018).
                diag.deinit();
                diag = render.Diag.init(gpa);
                render.renderPage(gpa, doc.?, req.a, cr, rr.scale, &diag) catch {
                    status = 1;
                };
                surface.flush();
                var text: std.Io.Writer.Allocating = .init(gpa);
                defer text.deinit();
                var it = diag.counts.iterator();
                while (it.next()) |e| text.writer.print("{s}\t{d}\n", .{ e.key_ptr.*, e.value_ptr.* }) catch {};
                const reply: Reply = .{ .status = status, .incomplete = @intFromBool(diag.incomplete), .diag_len = @intCast(text.written().len), .sandbox = level };
                if (!fdWrite(std.mem.asBytes(&reply)) or !fdWrite(text.written())) return 0;
                if (status == 0) {
                    const stride: usize = @intCast(cairo_image_surface_get_stride(surface));
                    const data = cairo_image_surface_get_data(surface);
                    // Rows are packed on the wire, as the window expects.
                    for (0..h) |y| if (!fdWrite(data[y * stride ..][0 .. w * 4])) return 0;
                }
            },
            @backingInt(Kind.text) => {
                const d = doc orelse return 1;
                var status: u32 = 1;
                var lay: ?pdf.text.Layout = null;
                defer if (lay) |*l| l.deinit(gpa);
                if (text_renderer == null) text_renderer = pdf.Renderer.init(&d.doc, .{ .graphics = false });
                if (pdf.pages.page(&d.doc, d.pages, req.a)) |p| {
                    if (text_renderer.?.render(gpa, p)) |list| {
                        var dl = list;
                        defer dl.deinit();
                        if (pdf.text.layout(gpa, &dl)) |l| {
                            lay = l;
                            status = 0;
                        } else |_| {}
                    } else |_| {}
                }
                if (status == 0 and (lay.?.text.len > max_page_text or lay.?.boxes.len > max_page_boxes)) status = 1;
                const reply: TextReply = .{ .status = status, .box_count = if (lay) |l| @intCast(l.boxes.len) else 0, .text_len = if (lay) |l| @intCast(l.text.len) else 0, .sandbox = level };
                if (!fdWrite(std.mem.asBytes(&reply))) return 0;
                if (status == 0) {
                    if (!fdWrite(lay.?.text)) return 0;
                    for (lay.?.boxes) |b| {
                        const w: WireBox = .{ .start = b.start, .end = b.end, .x0 = b.rect.x0, .y0 = b.rect.y0, .x1 = b.rect.x1, .y1 = b.rect.y1 };
                        if (!fdWrite(std.mem.asBytes(&w))) return 0;
                    }
                }
            },
            @backingInt(Kind.open_book) => {
                if (text_renderer) |*t| t.deinit();
                text_renderer = null;
                if (doc) |d| d.close();
                doc = null;
                if (novel) |b| b.close();
                novel = null;
                if (req.a == 0 or req.a > book.max_file) return 1;
                const bytes = gpa.alloc(u8, req.a) catch return 1;
                defer gpa.free(bytes);
                if (!fdRead(bytes)) return 0;
                var status: u32 = 0;
                novel = book.Book.open(gpa, bytes) catch null;
                if (novel == null) status = 2;
                const reply: Reply = .{ .status = status, .incomplete = 0, .diag_len = 0, .sandbox = level };
                if (!fdWrite(std.mem.asBytes(&reply))) return 0;
            },
            @backingInt(Kind.render_book) => {
                var bp: BookPage = undefined;
                if (!fdRead(std.mem.asBytes(&bp))) return 0;
                const w: usize = req.b;
                const h: usize = req.c;
                if (novel == null or w == 0 or h == 0 or w > max_side or h > max_side or @as(u64, w) * h > max_pixels) return 1;
                const surface = cairo.Surface.imageCreate(.argb32, @intCast(w), @intCast(h));
                defer surface.destroy();
                const cr = cairo.Context.create(surface);
                defer cr.destroy();
                const night = bp.night != 0;
                const paper = if (night) book.Page.night else book.Page.paper;
                cr.setSourceRgb(paper[0], paper[1], paper[2]);
                cr.paint();
                // The same options as the window made, so the same pages.
                var o = book.options(bp.width, bp.height, bp.font_size / 17, night, bp.pixel_scale, bp.comic != 0);
                o.width = bp.width;
                o.height = bp.height;
                o.margin = bp.margin;
                o.font_size = bp.font_size;
                var status: u32 = 1;
                if (novel.?.show(req.a, o, measure)) |pages| {
                    if (bp.page < pages.pageCount()) {
                        cr.scale(bp.pixel_scale, bp.pixel_scale);
                        pages.draw(cr, bp.page);
                        status = 0;
                    }
                } else |_| {}
                surface.flush();
                const reply: Reply = .{ .status = status, .incomplete = 0, .diag_len = 0, .sandbox = level };
                if (!fdWrite(std.mem.asBytes(&reply))) return 0;
                if (status == 0) {
                    const stride: usize = @intCast(cairo_image_surface_get_stride(surface));
                    const data = cairo_image_surface_get_data(surface);
                    for (0..h) |y| if (!fdWrite(data[y * stride ..][0 .. w * 4])) return 0;
                }
            },
            else => return 1,
        }
    }
}

extern fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
extern fn fork() c_int;
extern fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
extern fn _exit(code: c_int) noreturn;

/// True when, after `shutIn`, no socket of any kind can be made: TCP, UDP and
/// unix (R2-PDF-002: Landlock alone leaves UDP and AF_UNIX open).
fn socketsRefused() bool {
    const kinds = [_][2]c_int{ .{ 2, 1 }, .{ 2, 2 }, .{ 10, 2 }, .{ 1, 1 }, .{ 1, 2 } }; // inet stream/dgram, inet6 dgram, unix stream/dgram
    for (kinds) |k| {
        const fd = socket(k[0], k[1], 0);
        if (fd >= 0) {
            _ = close(fd);
            return false;
        }
    }
    // Nor a ring, which would do the same things behind the filter's back.
    var params = std.mem.zeroes(std.os.linux.io_uring_params);
    const ring = std.os.linux.io_uring_setup(1, &params);
    if (std.os.linux.errno(ring) == .SUCCESS) {
        _ = close(@intCast(ring));
        return false;
    }
    return true;
}

/// For a test of the shutting-in: with Landlock, a file outside the fonts cannot
/// be opened afterwards, and no socket can be made at all. Prints one line and
/// gives the exit status.
pub fn checkSandbox() u8 {
    const level = shutIn();
    const fd = open("/etc/passwd", 0);
    const blocked = fd < 0;
    if (fd >= 0) _ = close(fd);
    const no_sockets = socketsRefused();
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "landlock level {d}; /etc/passwd {s}; sockets {s}\n", .{
        level,
        if (blocked) "cannot be opened" else "can be opened",
        if (no_sockets) "refused" else "allowed",
    }) catch return 2;
    _ = write(1, line.ptr, line.len);
    if (!no_sockets) return 1; // seccomp needs no Landlock: this must always hold
    return if (level == 0) 77 else if (blocked) 0 else 1;
}

test "the shut-in helper cannot make a socket of any kind" {
    if (@import("builtin").cpu.arch != .x86_64 and @import("builtin").cpu.arch != .aarch64) return error.SkipZigTest;
    // Unshut, a socket can be made (otherwise the test proves nothing).
    try std.testing.expect(!socketsRefused());
    const pid = fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        _ = denySockets();
        _exit(if (socketsRefused()) 0 else 1);
    }
    var status: c_int = 0;
    try std.testing.expectEqual(pid, waitpid(pid, &status, 0));
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "the shut-in helper cannot signal another process" {
    if (@import("builtin").cpu.arch != .x86_64 and @import("builtin").cpu.arch != .aarch64) return error.SkipZigTest;
    const parent: c_int = @intCast(std.os.linux.getppid());
    const own: c_int = @intCast(std.os.linux.getpid());
    // Signal 0 only asks whether the process may be signalled: allowed unfiltered.
    try std.testing.expectEqual(@as(c_int, 0), kill(own, 0));
    const pid = fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        _ = denySockets();
        _exit(if (kill(parent, 0) != 0 and kill(own, 0) != 0) 0 else 1);
    }
    var status: c_int = 0;
    try std.testing.expectEqual(pid, waitpid(pid, &status, 0));
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "a page too large for the helper is drawn with fewer pixels, not left blank" {
    // A4 at 600% on a 2x screen, an A0 drawing at 400%, and a strip.
    for ([_][3]f64{ .{ 4760, 6736, 2 }, .{ 13500, 19100, 1 }, .{ 100000, 40, 2 } }) |c| {
        const r = fittingRatio(c[0], c[1], c[2]);
        const w: u64 = @intFromFloat(c[0] * r);
        const h: u64 = @intFromFloat(c[1] * r);
        try std.testing.expect(r < c[2] and w <= max_side and h <= max_side and w * h <= max_pixels);
    }
    try std.testing.expectEqual(@as(f64, 2), fittingRatio(800, 1100, 2));
}

test "the helper is held by one exchange at a time, and a cancelled draw does not wait for it" {
    var h: Helper = .{};
    var cancel: std.atomic.Value(bool) = .init(false);
    try std.testing.expect(h.acquire(&cancel));
    // Held: a draw whose owner has gone away gives up at once.
    var gone: std.atomic.Value(bool) = .init(true);
    try std.testing.expect(!h.acquire(&gone));
    // The holder's own cancel is seen by its waits.
    try std.testing.expect(!h.aborted());
    cancel.store(true, .release);
    try std.testing.expect(h.aborted());
    h.release();
    try std.testing.expect(!h.aborted());
    // Free again.
    try std.testing.expect(h.acquire(null));
    h.release();
}

test "the helper's deadline covers the whole exchange" {
    var h: Helper = .{};
    h.arm();
    try std.testing.expect(h.left() > 0 and h.left() <= page_timeout_ms);
    h.deadline = glib.getMonotonicTime() - 1;
    try std.testing.expectEqual(@as(c_int, 0), h.left());
}

extern fn pipe(fds: *[2]c_int) c_int;

/// A helper whose two ends are pipes the test holds: `request` reads what the parent sent, `reply` is where the
/// helper's answer is written. The document is already "loaded", so only the text request goes out.
const FakeHelper = struct {
    h: Helper = .{},
    doc: *render.Document,
    request: c_int,
    reply: c_int,

    fn init(doc: *render.Document) !FakeHelper {
        var to: [2]c_int = undefined;
        var from: [2]c_int = undefined;
        try std.testing.expectEqual(@as(c_int, 0), pipe(&to));
        try std.testing.expectEqual(@as(c_int, 0), pipe(&from));
        var f: FakeHelper = .{ .doc = doc, .request = to[0], .reply = from[1] };
        f.h.to = to[1];
        f.h.from = from[0];
        f.h.loaded = doc.serial;
        f.h.arm();
        return f;
    }

    fn deinit(self: *FakeHelper) void {
        _ = close(self.h.to);
        _ = close(self.h.from);
        _ = close(self.request);
        _ = close(self.reply);
    }

    fn answer(self: *FakeHelper, status: u32, text: []const u8, boxes: []const WireBox) void {
        const head: TextReply = .{ .status = status, .box_count = @intCast(boxes.len), .text_len = @intCast(text.len), .sandbox = 2 };
        _ = write(self.reply, std.mem.asBytes(&head).ptr, @sizeOf(TextReply));
        if (text.len > 0) _ = write(self.reply, text.ptr, text.len);
        if (boxes.len > 0) _ = write(self.reply, std.mem.sliceAsBytes(boxes).ptr, boxes.len * @sizeOf(WireBox));
    }
};

test "a page's text comes back from the helper with its boxes, and a bad offset is refused" {
    const gpa = std.testing.allocator;
    const doc = try render.Document.openFromMemory(gpa, @embedFile("testdata/unsigned.pdf"));
    defer doc.close();
    var f = try FakeHelper.init(doc);
    defer f.deinit();

    f.answer(0, "Hi", &.{ .{ .start = 0, .end = 1, .x0 = 1, .y0 = 2, .x1 = 3, .y1 = 4 }, .{ .start = 1, .end = 2, .x0 = 3, .y0 = 2, .x1 = 5, .y1 = 4 } });
    switch (f.h.textExchange(gpa, doc, 0)) {
        .layout => |l| {
            var lay = l;
            defer lay.deinit(gpa);
            try std.testing.expectEqualStrings("Hi", lay.text);
            try std.testing.expectEqual(@as(usize, 2), lay.boxes.len);
            try std.testing.expectEqual(@as(f64, 5), lay.boxes[1].rect.x1);
        },
        else => return error.TestUnexpectedResult,
    }
    // The request that went out names the text kind and the page.
    var req: Request = undefined;
    try std.testing.expectEqual(@as(isize, @sizeOf(Request)), read(f.request, std.mem.asBytes(&req).ptr, @sizeOf(Request)));
    try std.testing.expectEqual(@backingInt(Kind.text), req.kind);

    // A box that reaches past the text is the helper gone wrong, not a layout.
    f.answer(0, "Hi", &.{.{ .start = 1, .end = 9, .x0 = 0, .y0 = 0, .x1 = 1, .y1 = 1 }});
    try std.testing.expect(f.h.textExchange(gpa, doc, 0) == .broken);
    // A page the helper could not lay out is not a broken helper.
    f.answer(1, "", &.{});
    try std.testing.expect(f.h.textExchange(gpa, doc, 0) == .page_failed);
}
