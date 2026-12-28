// SPDX-License-Identifier: GPL-2.0-or-later
//! The standalone Windows PDF viewer: one .exe, no GTK, no installer. The file
//! is read and its pages drawn by the same code as in dkde-pdf (pdf-zig and
//! pdfrender), with pdfrender-zig's canvas in cairo's place; the page column and the zoom
//! steps are layout.zig, as there, and edits and the text of pages session.zig
//! and textsel.zig. Only this window is Windows' own.
//!
//! Pages are drawn on a second thread from a copy of the document of its own;
//! the window's thread has the session (text, search, edits). An edit hands the
//! drawing thread a new copy. The window shows what is ready and stretches a
//! page drawn at another zoom until the new one comes.
//!
//! Test hooks (environment): DKDE_PDF_SHOT=file.bmp writes the first frame with
//! every visible page drawn, and exits; DKDE_PDF_PAGE=n starts at that page.

const std = @import("std");
const render = @import("pdfrender");
const canvas = @import("canvas");
const ui = @import("winui");
const pdf = @import("pdf");
const layout = @import("layout.zig");
const textsel = @import("textsel.zig");
const session_mod = @import("session.zig");
const Session = session_mod.Session;

const gpa = std.heap.smp_allocator;

const gap = 10.0;
const background = 0x00606060; // BGR
/// The most pixels one page is drawn with; a larger one is stretched.
const max_page_pixels: f64 = 36e6;
/// Pages kept drawn: at most this many, and (the visible ones and their
/// neighbours aside) no more than this many pixels, four bytes each.
const cache_slots = 48;
const cache_pixels: usize = 64 << 20;

const WM_MOUSEHWHEEL = 0x020E;
const WM_DROPFILES = 0x0233;
const WM_DPICHANGED = 0x02E0;
const WM_PAGE_READY = 0x8000; // WM_APP
const WM_THUMB_READY = 0x8001;
const WM_NOTIFY = 0x004E;
/// Thumbnails kept drawn, those in view aside.
const thumbs_kept = 200;
const WM_CLOSE = 0x0010;
const WM_QUERYENDSESSION = 0x0011;
const WM_SETCURSOR = 0x0020;
const WM_SETFONT = 0x0030;
const WM_TIMER = 0x0113;
const WM_MOUSEMOVE = 0x0200;
const WM_LBUTTONDOWN = 0x0201;
const WM_LBUTTONUP = 0x0202;
const WM_LBUTTONDBLCLK = 0x0203;
const WM_RBUTTONUP = 0x0205;
const WM_CAPTURECHANGED = 0x0215;

const timer_search = 1;
const timer_drag = 2;
/// A search stops adding matches here.
const max_matches = 10_000;

const cmd = struct {
    const open = 10;
    const exit = 11;
    const zoom_in = 20;
    const zoom_out = 21;
    const actual = 22;
    const fit_width = 23;
    const fit_page = 24;
    const previous = 30;
    const next = 31;
    const first = 32;
    const last = 33;
    const save = 12;
    const save_as = 13;
    const undo = 40;
    const copy = 41;
    const find = 42;
    const find_next = 43;
    const find_previous = 44;
    const highlight = 50;
    const underline = 51;
    const strike_out = 52;
    const sidebar = 25;
    const tab_outline = 60;
    const tab_pages = 61;
};

const Fit = enum { custom, width, page };

// ---- the drawing thread ------------------------------------------------------------------------

const Drawn = struct {
    page: usize,
    /// The zoom it was drawn for, in pixels per point.
    scale: f64,
    surface: *canvas.Surface,
};

const Thumb = struct {
    surface: *canvas.Surface,
    /// The width it was drawn for.
    width: u32,
    /// False once the document has changed since.
    fresh: bool,
};

const Worker = struct {
    thread: ui.HANDLE = null,
    wake: ui.HANDLE = null,
    lock: ui.SRWLOCK = .{},
    // All below only under the lock.
    quit: bool = false,
    scale: f64 = 1,
    /// Pages the window needs now or soon: first..end, those seen first..
    first: usize = 0,
    end: usize = 0,
    drawn: [cache_slots]?Drawn = @splat(null),
    /// Small pictures of pages for the sidebar, one place for each page.
    thumbs: []?Thumb = &.{},
    /// Those in view there: thumb_first..thumb_end.
    thumb_first: usize = 0,
    thumb_end: usize = 0,
    thumb_width: u32 = 0,
    /// A newer copy of the document for the thread to take up.
    next_doc: ?*render.Document = null,
    /// What the thread draws from; its own while it runs.
    doc: ?*render.Document = null,

    fn wantedThumb(self: *Worker) ?usize {
        var i = self.thumb_first;
        while (i < @min(self.thumb_end, self.thumbs.len)) : (i += 1) {
            const t = self.thumbs[i] orelse return i;
            if (!t.fresh or t.width != self.thumb_width) return i;
        }
        return null;
    }

    fn keepThumb(self: *Worker, page: usize, thumb: Thumb) void {
        if (page >= self.thumbs.len) return thumb.surface.destroy();
        if (self.thumbs[page]) |old| old.surface.destroy();
        self.thumbs[page] = thumb;
        var held: usize = 0;
        for (self.thumbs) |t| held += @intFromBool(t != null);
        if (held <= thumbs_kept) return;
        for (self.thumbs, 0..) |*t, i| if (i < self.thumb_first or i >= self.thumb_end) if (t.*) |old| {
            old.surface.destroy();
            t.* = null;
        };
    }

    fn find(self: *Worker, page: usize) ?*Drawn {
        for (&self.drawn) |*slot| if (slot.*) |*d| if (d.page == page) return d;
        return null;
    }

    /// The next page to draw: a visible one, then its neighbours.
    fn wanted(self: *Worker, count: usize) ?usize {
        const from = self.first -| 1;
        const to = @min(count, self.end + 1);
        var i = self.first;
        while (i < @min(self.end, count)) : (i += 1) if (!self.ready(i)) return i;
        if (to > self.end and !self.ready(self.end)) return self.end;
        if (from < self.first and !self.ready(from)) return from;
        return null;
    }

    fn ready(self: *Worker, page: usize) bool {
        const d = self.find(page) orelse return false;
        return d.scale == self.scale;
    }

    /// How far a page is from the view: 0 when seen, 1 for a neighbour.
    fn away(self: *const Worker, page: usize) usize {
        return if (page < self.first) self.first - page else (page + 1) -| self.end;
    }

    /// The slot of the page farthest from view, among those more than `than` away.
    fn farthest(self: *Worker, than: usize) ?*?Drawn {
        var best: ?*?Drawn = null;
        var most = than;
        for (&self.drawn) |*slot| if (slot.*) |d| if (self.away(d.page) > most) {
            best = slot;
            most = self.away(d.page);
        };
        return best;
    }

    fn drop(slot: *?Drawn) void {
        if (slot.*) |d| d.surface.destroy();
        slot.* = null;
    }

    /// Takes `d`, in place of the same page, in a free slot, or in place of the
    /// page farthest from view; then lets go of far pages while too much is held.
    fn keep(self: *Worker, d: Drawn) void {
        var slot: ?*?Drawn = null;
        for (&self.drawn) |*s| if (s.*) |old| {
            if (old.page == d.page) slot = s;
        };
        if (slot == null) for (&self.drawn) |*s| if (s.* == null) {
            slot = s;
            break;
        };
        const into = slot orelse self.farthest(0) orelse return d.surface.destroy();
        drop(into);
        into.* = d;
        while (true) {
            var held: usize = 0;
            for (self.drawn) |s| if (s) |x| {
                held += x.surface.pixels.len;
            };
            if (held <= cache_pixels) break;
            drop(self.farthest(1) orelse break);
        }
    }

    fn run(_: ?*anyopaque) callconv(.winapi) u32 {
        var diag = render.Diag.init(gpa);
        defer diag.deinit();
        const w = &app.worker;
        while (true) {
            ui.AcquireSRWLockExclusive(&w.lock);
            const quit = w.quit;
            var old: ?*render.Document = null;
            if (w.next_doc) |d| {
                old = w.doc;
                w.doc = d;
                w.next_doc = null;
                // What is drawn is shown until it has been drawn again.
                for (&w.drawn) |*slot| if (slot.*) |*x| {
                    x.scale = 0;
                };
                for (w.thumbs) |*t| if (t.*) |*x| {
                    x.fresh = false;
                };
            }
            const page = w.wanted(app.sizes.len);
            const scale = w.scale;
            const thumb = if (page == null) w.wantedThumb() else null;
            const thumb_width = w.thumb_width;
            ui.ReleaseSRWLockExclusive(&w.lock);
            if (old) |d| d.close();
            if (quit) return 0;
            const index = page orelse {
                if (thumb) |i| {
                    const size = app.sizes[i];
                    const width: f64 = @floatFromInt(thumb_width);
                    // Very tall pages are held to twice the width.
                    const picture = drawPage(i, @min(width / size.w, 2 * width / size.h), &diag);
                    ui.AcquireSRWLockExclusive(&w.lock);
                    w.keepThumb(i, .{ .surface = picture, .width = thumb_width, .fresh = true });
                    ui.ReleaseSRWLockExclusive(&w.lock);
                    _ = ui.PostMessageW(app.thumbs, WM_THUMB_READY, 0, 0);
                    continue;
                }
                _ = ui.WaitForSingleObject(w.wake, 0xFFFFFFFF);
                continue;
            };
            const surface = drawPage(index, scale, &diag);
            ui.AcquireSRWLockExclusive(&w.lock);
            w.keep(.{ .page = index, .scale = scale, .surface = surface });
            ui.ReleaseSRWLockExclusive(&w.lock);
            _ = ui.PostMessageW(app.hwnd, WM_PAGE_READY, 0, 0);
        }
    }

    /// A page on white. What cannot be drawn stays white.
    fn drawPage(index: usize, scale: f64, diag: *render.Diag) *canvas.Surface {
        const size = app.sizes[index];
        const s = @min(scale, @sqrt(max_page_pixels / (size.w * size.h)));
        const surface = canvas.Surface.imageCreate(.argb32, @intFromFloat(@ceil(size.w * s)), @intFromFloat(@ceil(size.h * s)));
        const cr = canvas.Context.create(surface);
        defer cr.destroy();
        cr.setSourceRgb(1, 1, 1);
        cr.paint();
        render.renderPage(gpa, app.worker.doc.?, index, cr, s, diag) catch {};
        return surface;
    }

    fn start(self: *Worker) bool {
        self.quit = false;
        self.wake = ui.CreateEventW(null, 0, 0, null);
        if (self.wake == null) return false;
        self.thread = ui.CreateThread(null, 16 << 20, &run, null, 0, null);
        return self.thread != null;
    }

    /// Ends the thread (after the page it is on) and drops what it drew.
    fn stop(self: *Worker) void {
        if (self.thread != null) {
            ui.AcquireSRWLockExclusive(&self.lock);
            self.quit = true;
            ui.ReleaseSRWLockExclusive(&self.lock);
            _ = ui.SetEvent(self.wake);
            _ = ui.WaitForSingleObject(self.thread, 0xFFFFFFFF);
            _ = ui.CloseHandle(self.thread);
            _ = ui.CloseHandle(self.wake);
        }
        for (&self.drawn) |*slot| drop(slot);
        for (self.thumbs) |t| if (t) |x| x.surface.destroy();
        gpa.free(self.thumbs);
        if (self.next_doc) |d| d.close();
        if (self.doc) |d| d.close();
        self.* = .{};
    }
};

// ---- the program's state -----------------------------------------------------------------------

const App = struct {
    hwnd: ui.HWND = null,
    session: ?*Session = null,
    /// The file's path, ended by a zero.
    path: [520]u16 = @splat(0),
    // Selected text: bytes of one page's text.
    sel_page: ?usize = null,
    sel_start: u32 = 0,
    sel_end: u32 = 0,
    anchor: u32 = 0,
    anchored: bool = false,
    dragging: bool = false,
    drag_from: ui.POINT = .{},
    drag_moved: bool = false,
    /// When the last double click was, to know a third click.
    double_at: i32 = 0,
    // Search.
    find_box: ui.HWND = null,
    find_font: ui.HANDLE = null,
    find_open: bool = false,
    needle: []const u8 = "",
    matches: std.ArrayList(Match) = .empty,
    match_index: usize = 0,
    /// The next page to search; the page count when done.
    search_page: usize = 0,
    search_from: usize = 0,
    match_shown: bool = false,
    // The sidebar: the outline or small pictures of the pages.
    side_open: bool = false,
    side_tab: enum { outline, pages } = .outline,
    /// Its width in pixels, 0 when closed. The page view is to its right.
    side: i32 = 0,
    tab_outline: ui.HWND = null,
    tab_pages: ui.HWND = null,
    tree: ui.HWND = null,
    thumbs: ui.HWND = null,
    side_font: ui.HANDLE = null,
    /// Where each outline entry leads, by the number the tree keeps with it.
    outline: std.ArrayList(?pdf.outline.Destination) = .empty,
    outline_filled: bool = false,
    /// The top of each thumbnail's cell in the list, and its end after the last.
    thumb_tops: []i32 = &.{},
    thumb_scroll: i32 = 0,
    thumb_page: usize = 0,
    /// The link under the pointer: its page and corner.
    over_link: ?[3]f64 = null,
    /// A few words in the title about what was just done.
    note: []const u8 = "",
    note_buf: [160]u8 = undefined,
    /// Page sizes in points.
    sizes: []layout.Size = &.{},
    column: ?layout.Layout = null,
    worker: Worker = .{},
    name: [260]u8 = undefined,
    name_len: usize = 0,
    zoom: f64 = 1,
    fit: Fit = .width,
    dpi: f64 = 96,
    scroll_x: f64 = 0,
    scroll_y: f64 = 0,
    view_w: i32 = 1,
    view_h: i32 = 1,
    wheel: i32 = 0,
    shot: [260]u16 = undefined,
    shot_len: usize = 0,

    /// Pixels per PDF point.
    fn scale(self: *const App) f64 {
        return self.zoom * self.dpi / 72.0;
    }
};

const Match = struct { page: usize, start: u32, end: u32 };

var app: App = .{};

// ---- fonts for files that do not carry their own -----------------------------------------------

var fonts: [3][4]?[]const u8 = @splat(@splat(null));

/// canvas.zig's `font_loader`: Arial, Times New Roman and Courier New from
/// Windows. Called by the drawing thread only.
fn systemFont(family: canvas.FontFamily, bold: bool, italic: bool) ?[]const u8 {
    const style: usize = @as(usize, @intFromBool(bold)) + 2 * @as(usize, @intFromBool(italic));
    const slot = &fonts[@backingInt(family)][style];
    if (slot.*) |data| return data;
    const names = [3][4][]const u8{
        .{ "arial", "arialbd", "ariali", "arialbi" },
        .{ "times", "timesbd", "timesi", "timesbi" },
        .{ "cour", "courbd", "couri", "courbi" },
    };
    var dir: [260]u16 = undefined;
    const n = ui.GetWindowsDirectoryW(&dir, dir.len);
    if (n == 0 or n >= dir.len) return null;
    var dir8: [800]u8 = undefined;
    var path: [900]u8 = undefined;
    const full = std.fmt.bufPrint(&path, "{s}\\Fonts\\{s}.ttf", .{ ui.wtext.fromWide(&dir8, dir[0..n]), names[@backingInt(family)][style] }) catch return null;
    var wide: [900]u16 = undefined;
    _ = ui.wtext.toWide(&wide, full);
    slot.* = readFile(@ptrCast(&wide), 32 << 20) catch return null;
    return slot.*;
}

// ---- opening -----------------------------------------------------------------------------------

/// The whole file, by its Windows (UTF-16) path.
fn readFile(path: [*:0]const u16, most: u64) error{ Unreadable, TooBig, OutOfMemory }![]u8 {
    // GENERIC_READ, shared for reading, writing and deleting, OPEN_EXISTING.
    const f = ui.CreateFileW(path, 0x80000000, 7, null, 3, 0, null);
    if (@intFromPtr(f) == std.math.maxInt(usize)) return error.Unreadable;
    defer _ = ui.CloseHandle(f);
    var size: i64 = 0;
    if (ui.GetFileSizeEx(f, &size) == 0 or size < 0) return error.Unreadable;
    if (size > most) return error.TooBig;
    const data = try gpa.alloc(u8, @intCast(size));
    errdefer gpa.free(data);
    var at: usize = 0;
    while (at < data.len) {
        var got: u32 = 0;
        if (ui.ReadFile(f, data[at..].ptr, @intCast(@min(data.len - at, 1 << 24)), &got, null) == 0 or got == 0) return error.Unreadable;
        at += got;
    }
    return data;
}

fn closeDocument() void {
    endSearch();
    clearSelection();
    app.worker.stop();
    clearOutline();
    gpa.free(app.thumb_tops);
    app.thumb_tops = &.{};
    app.thumb_scroll = 0;
    app.thumb_page = 0;
    if (app.column) |*c| c.deinit(gpa);
    app.column = null;
    gpa.free(app.sizes);
    app.sizes = &.{};
    if (app.session) |x| x.close();
    app.session = null;
    app.name_len = 0;
}

fn complain(text: [*:0]const u16) void {
    // A message would wait for a click that a screenshot run cannot give.
    if (app.shot_len > 0) ui.ExitProcess(2);
    _ = ui.MessageBoxW(app.hwnd, text, ui.lit("PDF Viewer"), 0x30); // MB_ICONWARNING
}

/// Opens the file at `path` in place of the one shown, which stays if this fails.
fn openFile(path: [*:0]const u16) void {
    if (!mayDiscard()) return;
    const bytes = readFile(path, render.max_file_bytes) catch |e| return complain(switch (e) {
        error.TooBig => ui.lit("The file is too large to open."),
        error.OutOfMemory => ui.lit("There is not enough memory to open the file."),
        error.Unreadable => ui.lit("The file cannot be read."),
    });
    defer gpa.free(bytes);
    var password_buf: [256]u8 = undefined;
    defer std.crypto.secureZero(u8, &password_buf);
    var password: []const u8 = "";
    const session = while (true) {
        break Session.openBytesWithPassword(gpa, bytes, password) catch |e| {
            if (e != error.PasswordRequired) return complain(switch (e) {
                error.Unsupported => ui.lit("The file is encrypted in a way this program cannot read."),
                error.OutOfMemory => ui.lit("There is not enough memory to open the file."),
                else => ui.lit("The file is not a PDF, or is too damaged to read."),
            });
            // A screenshot run has nobody to ask.
            if (app.shot_len > 0) ui.ExitProcess(3);
            const prompt = if (password.len == 0) ui.lit("This document is protected. Enter its password.") else ui.lit("That password does not open it. Try again.");
            password = ui.askPassword(app.hwnd, app.dpi, ui.lit("Password"), prompt, &password_buf) orelse return;
            continue;
        };
    };
    const count = session.pageCount();
    const sizes = if (count == 0) null else gpa.alloc(layout.Size, count) catch null;
    if (sizes == null) {
        session.close();
        return complain(ui.lit("The file has no pages that can be shown."));
    }
    for (sizes.?, 0..) |*s, i| {
        const p = render.pageSize(session.doc, i);
        s.* = if (p) |q| layout.usableSize(q.w, q.h) else layout.usableSize(0, 0);
    }

    const drawing = render.Document.openFromMemoryWithPassword(gpa, bytes, password) catch {
        session.close();
        gpa.free(sizes.?);
        return complain(ui.lit("There is not enough memory to open the file."));
    };
    // Before closing, which the path may be a part of.
    var kept: [520]u16 = @splat(0);
    var n: usize = 0;
    while (path[n] != 0 and n < kept.len - 1) : (n += 1) kept[n] = path[n];

    closeDocument();
    app.session = session;
    app.sizes = sizes.?;
    setPath(&kept);
    app.scroll_x = 0;
    app.scroll_y = 0;
    app.fit = .width;
    relayout();
    app.worker.doc = drawing;
    app.worker.thumbs = gpa.alloc(?Thumb, count) catch &.{};
    @memset(app.worker.thumbs, null);
    if (!app.worker.start()) complain(ui.lit("The pages cannot be drawn: no thread could be started."));
    fillSidebar();
    changed();
}

fn setPath(path: *const [520]u16) void {
    app.path = path.*;
    var n: usize = 0;
    var start: usize = 0;
    while (n < app.path.len and app.path[n] != 0) : (n += 1) if (app.path[n] == '\\' or app.path[n] == '/') {
        start = n + 1;
    };
    app.name_len = ui.wtext.fromWide(&app.name, app.path[start..n]).len;
}

fn openDialog() void {
    var buf: [520]u16 = @splat(0);
    const path = ui.pickPath(app.hwnd, gpa, false, &buf, ui.lit("PDF files (*.pdf)\x00*.pdf\x00All files\x00*.*\x00"), ui.lit("pdf")) orelse return;
    gpa.free(path);
    openFile(@ptrCast(&buf));
}

// ---- layout and scrolling ----------------------------------------------------------------------

/// The page at the top of the view, and how far down it (0 to 1) the view is.
const Place = struct { page: usize = 0, down: f64 = 0 };

fn place() Place {
    const c = app.column orelse return .{};
    const i = layout.pageAt(c, app.scroll_y);
    return .{ .page = i, .down = (app.scroll_y - c.tops[i]) / c.sizes[i].h };
}

/// The page the title and the page keys go by: the one a third down the view.
fn currentPage() usize {
    const c = app.column orelse return 0;
    return layout.pageAt(c, app.scroll_y + @as(f64, @floatFromInt(app.view_h)) / 3);
}

/// Lays the pages out for the view and the zoom, keeping the place.
fn relayout() void {
    if (app.sizes.len == 0) return;
    const at = place();
    if (app.fit != .custom) {
        // layout.zig fits for a 96 dpi screen.
        const page = app.sizes[at.page];
        const per_96 = 96.0 / app.dpi;
        // A pixel to spare: page sizes are rounded, and one too wide brings a scroll bar.
        const w = (@as(f64, @floatFromInt(app.view_w)) - 2 * gap - 1) * per_96;
        const h = (@as(f64, @floatFromInt(app.view_h)) - 2 * gap) * per_96;
        app.zoom = if (app.fit == .width) layout.fitWidth(page.w, w) else layout.fitPage(page.w, page.h, w, h);
    }
    // Sideways, what is in the middle of the view stays there.
    const view_w: f64 = @floatFromInt(app.view_w);
    const middle = (app.scroll_x + view_w / 2) / @max(contentWidth(), view_w);
    const column = layout.compute(gpa, app.sizes, app.scale(), gap, gap) catch return;
    const had = app.column != null;
    if (app.column) |*old| old.deinit(gpa);
    app.column = column;
    if (had) app.scroll_y = column.tops[at.page] + at.down * column.sizes[at.page].h;
    // A newly opened document starts in the middle.
    app.scroll_x = (if (had) middle else 0.5) * @max(contentWidth(), view_w) - view_w / 2;
}

fn contentWidth() f64 {
    const c = app.column orelse return 0;
    return c.max_width + 2 * gap;
}

/// Where page `i` is in the window now.
fn pageRect(i: usize) ui.RECT {
    const c = app.column.?;
    const span = @max(contentWidth(), @as(f64, @floatFromInt(app.view_w)));
    const x: i32 = app.side + @as(i32, @intFromFloat(@round((span - c.max_width) / 2 + c.xs[i] - app.scroll_x)));
    const y: i32 = @intFromFloat(@round(c.tops[i] - app.scroll_y));
    return .{ .left = x, .top = y, .right = x + @as(i32, @intFromFloat(c.sizes[i].w)), .bottom = y + @as(i32, @intFromFloat(c.sizes[i].h)) };
}

fn setScrollBar(bar: i32, total: f64, view: i32, pos: f64) void {
    const info: ui.SCROLLINFO = .{
        .mask = 0x1 | 0x2 | 0x4, // range, page, position
        .max = @intFromFloat(@max(0, @min(total, 2e9) - 1)),
        .page = @intCast(@max(1, view)),
        .pos = @intFromFloat(std.math.clamp(pos, 0, 2e9)),
    };
    _ = ui.SetScrollInfo(app.hwnd, bar, &info, 1);
}

/// After anything moved or changed size: holds the scroll position to the
/// document, tells the drawing thread what is in view and repaints.
fn changed() void {
    app.note = "";
    const total_h = if (app.column) |c| c.total_height else 0;
    app.scroll_y = std.math.clamp(app.scroll_y, 0, @max(0, total_h - @as(f64, @floatFromInt(app.view_h))));
    app.scroll_x = std.math.clamp(app.scroll_x, 0, @max(0, contentWidth() - @as(f64, @floatFromInt(app.view_w))));
    setScrollBar(1, total_h, app.view_h, app.scroll_y);
    setScrollBar(0, contentWidth(), app.view_w, app.scroll_x);
    if (app.column) |c| {
        const seen = layout.visibleRange(c, app.scroll_y, app.scroll_y + @as(f64, @floatFromInt(app.view_h)));
        ui.AcquireSRWLockExclusive(&app.worker.lock);
        app.worker.first = seen[0];
        app.worker.end = @min(seen[1], seen[0] + cache_slots - 2);
        app.worker.scale = app.scale();
        ui.ReleaseSRWLockExclusive(&app.worker.lock);
        _ = ui.SetEvent(app.worker.wake);
    }
    followThumbs();
    setTitle();
    _ = ui.InvalidateRect(app.hwnd, null, 0);
}

fn setTitle() void {
    var buf: [500]u8 = undefined;
    const text = if (app.session) |x| std.fmt.bufPrint(&buf, "{s}{s}  \u{2013}  page {d} of {d}  \u{2013}  {d:.0}%{s}{s}", .{
        if (x.dirty()) "* " else "",
        app.name[0..app.name_len],
        currentPage() + 1,
        app.sizes.len,
        app.zoom * 100,
        if (app.note.len > 0) "  \u{2013}  " else "",
        app.note,
    }) catch "PDF Viewer" else "PDF Viewer";
    _ = ui.setWindowText(app.hwnd, text);
}

fn say(note: []const u8) void {
    app.note = note;
    setTitle();
}

fn repaint() void {
    _ = ui.InvalidateRect(app.hwnd, null, 0);
}

fn scrollBy(dx: f64, dy: f64) void {
    app.scroll_x += dx;
    app.scroll_y += dy;
    changed();
}

fn goToPage(i: usize) void {
    const c = app.column orelse return;
    app.scroll_y = c.tops[@min(i, app.sizes.len - 1)] - gap;
    changed();
}

fn setZoom(zoom: f64) void {
    app.fit = .custom;
    app.zoom = std.math.clamp(zoom, 0.1, 8.0);
    relayout();
    changed();
}

fn setFit(fit: Fit) void {
    app.fit = fit;
    relayout();
    changed();
}

fn command(id: usize) void {
    switch (id) {
        cmd.open => openDialog(),
        cmd.exit => _ = ui.PostMessageW(app.hwnd, WM_CLOSE, 0, 0),
        cmd.save => _ = save(),
        cmd.save_as => _ = saveAs(),
        cmd.undo => undo(),
        cmd.copy => copy(),
        cmd.find => openFind(),
        cmd.find_next => stepMatch(true),
        cmd.find_previous => stepMatch(false),
        cmd.highlight => markSelection(.highlight),
        cmd.underline => markSelection(.underline),
        cmd.strike_out => markSelection(.strikeout),
        cmd.sidebar => toggleSidebar(),
        cmd.tab_outline => showTab(.outline),
        cmd.tab_pages => showTab(.pages),
        cmd.zoom_in => setZoom(layout.stepZoom(app.zoom, true)),
        cmd.zoom_out => setZoom(layout.stepZoom(app.zoom, false)),
        cmd.actual => setZoom(1),
        cmd.fit_width => setFit(.width),
        cmd.fit_page => setFit(.page),
        cmd.previous => goToPage(currentPage() -| 1),
        cmd.next => goToPage(currentPage() + 1),
        cmd.first => goToPage(0),
        cmd.last => goToPage(app.sizes.len -| 1),
        else => {},
    }
}

// ---- selecting text ----------------------------------------------------------------------------

const Spot = struct { page: usize, x: f64, y: f64 };

/// The point of page `page` under the window point, in points of the page.
fn pagePoint(page: usize, at: ui.POINT) Spot {
    const r = pageRect(page);
    return .{
        .page = page,
        .x = @as(f64, @floatFromInt(at.x - r.left)) / app.scale(),
        .y = @as(f64, @floatFromInt(at.y - r.top)) / app.scale(),
    };
}

/// The page under the window point, if one is there.
fn spotAt(at: ui.POINT) ?Spot {
    const c = app.column orelse return null;
    const seen = layout.visibleRange(c, app.scroll_y, app.scroll_y + @as(f64, @floatFromInt(app.view_h)));
    for (seen[0]..seen[1]) |i| {
        const r = pageRect(i);
        if (at.x >= r.left and at.x < r.right and at.y >= r.top and at.y < r.bottom) return pagePoint(i, at);
    }
    return null;
}

fn pageText(page: usize) ?*const pdf.text.Layout {
    const x = app.session orelse return null;
    return x.layout(page) catch null;
}

fn clearSelection() void {
    app.sel_page = null;
    app.sel_start = 0;
    app.sel_end = 0;
    app.dragging = false;
}

fn select(page: usize, range: textsel.Range) void {
    app.sel_page = page;
    app.sel_start = range.start;
    app.sel_end = range.end;
    repaint();
}

/// The word (or the line) under the point, if there is text there.
fn selectAt(at: ui.POINT, line: bool) bool {
    const spot = spotAt(at) orelse return false;
    const lay = pageText(spot.page) orelse return false;
    if (!textsel.nearText(lay, spot.x, spot.y)) return false;
    const off = lay.offsetAt(spot.x, spot.y) orelse return false;
    const range = if (line) textsel.lineAt(lay.text, off) else textsel.wordAt(lay.text, off);
    if (range.start == range.end) return false;
    select(spot.page, range);
    return true;
}

fn onPress(at: ui.POINT) void {
    _ = ui.SetFocus(app.hwnd);
    const third = app.double_at != 0 and ui.GetMessageTime() -% app.double_at <= @as(i32, @intCast(@min(ui.GetDoubleClickTime(), 5000)));
    app.double_at = 0;
    if (third and selectAt(at, true)) return;
    clearSelection();
    repaint();
    const spot = spotAt(at) orelse return;
    const lay = pageText(spot.page) orelse return;
    app.dragging = true;
    app.drag_from = at;
    app.drag_moved = false;
    app.sel_page = spot.page;
    app.anchored = false;
    if (textsel.nearText(lay, spot.x, spot.y)) if (lay.offsetAt(spot.x, spot.y)) |off| {
        app.anchored = true;
        app.anchor = off;
        app.sel_start = off;
        app.sel_end = off;
    };
    _ = ui.SetCapture(app.hwnd);
    _ = ui.SetTimer(app.hwnd, timer_drag, 60, null);
}

fn onDrag(at: ui.POINT) void {
    if (!app.dragging) return;
    if (!app.drag_moved and @abs(at.x - app.drag_from.x) + @abs(at.y - app.drag_from.y) < 4) return;
    app.drag_moved = true;
    // On the page the drag began on: points beyond it select to its edge.
    const page = app.sel_page orelse return;
    const spot = pagePoint(page, at);
    const lay = pageText(page) orelse return;
    if (!app.anchored) {
        // Begun on a picture: start where the drag first reaches text.
        if (!textsel.nearText(lay, spot.x, spot.y)) return;
        app.anchor = lay.offsetAt(spot.x, spot.y) orelse return;
        app.anchored = true;
    }
    const off = lay.offsetAt(spot.x, spot.y) orelse return;
    app.sel_start = @min(app.anchor, off);
    app.sel_end = @max(app.anchor, off);
    repaint();
}

/// A drag held above or below the window scrolls it.
fn onDragTimer() void {
    var at: ui.POINT = .{};
    if (!app.dragging or ui.GetCursorPos(&at) == 0 or ui.ScreenToClient(app.hwnd, &at) == 0) return;
    const over: i32 = if (at.y < 0) at.y else if (at.y > app.view_h) at.y - app.view_h else return;
    scrollBy(0, std.math.clamp(@as(f64, @floatFromInt(over)), -200, 200));
    onDrag(at);
}

fn endDrag() void {
    if (!app.dragging) return;
    app.dragging = false;
    _ = ui.KillTimer(app.hwnd, timer_drag);
    _ = ui.ReleaseCapture();
}

/// Whether the point is on the selected text.
fn inSelection(at: ui.POINT) bool {
    const page = app.sel_page orelse return false;
    if (app.sel_start == app.sel_end) return false;
    const spot = spotAt(at) orelse return false;
    if (spot.page != page) return false;
    const lay = pageText(page) orelse return false;
    var rects: std.ArrayList(pdf.text.Rect) = .empty;
    defer rects.deinit(gpa);
    lay.rectsFor(gpa, app.sel_start, app.sel_end, &rects) catch return false;
    for (rects.items) |r| if (spot.x >= r.x0 and spot.x <= r.x1 and spot.y >= r.y0 and spot.y <= r.y1) return true;
    return false;
}

/// The selected text, or the whole page's when nothing is selected, with
/// Windows' line ends.
fn copy() void {
    const selected = app.sel_page != null and app.sel_start != app.sel_end;
    const lay = pageText(if (selected) app.sel_page.? else currentPage()) orelse return;
    const hi = @min(app.sel_end, lay.text.len);
    const part = if (selected) lay.text[@min(app.sel_start, hi)..hi] else lay.text;
    const text = std.mem.trimEnd(u8, part, "\n");
    const lines = std.mem.replaceOwned(u8, gpa, text, "\n", "\r\n") catch return;
    defer gpa.free(lines);
    const wide = gpa.alloc(u16, lines.len + 1) catch return;
    defer gpa.free(wide);
    ui.setClipboard(app.hwnd, wide[0..ui.wtext.toWide(wide, lines).len]);
    say(if (selected) "copied" else "copied the text of this page");
}

fn contextMenu(at: ui.POINT) void {
    if (app.session == null) return;
    if (!inSelection(at)) _ = selectAt(at, false);
    const selected = app.sel_page != null and app.sel_start != app.sel_end;
    const grey: u32 = if (selected) 0 else 0x1; // MF_GRAYED
    const menu = ui.CreatePopupMenu();
    defer _ = ui.DestroyMenu(menu);
    _ = ui.AppendMenuW(menu, ui.MF_STRING | grey, cmd.copy, ui.lit("&Copy"));
    _ = ui.AppendMenuW(menu, ui.MF_STRING | grey, cmd.highlight, ui.lit("&Highlight"));
    _ = ui.AppendMenuW(menu, ui.MF_STRING | grey, cmd.underline, ui.lit("&Underline"));
    _ = ui.AppendMenuW(menu, ui.MF_STRING | grey, cmd.strike_out, ui.lit("&Strike out"));
    var screen = at;
    _ = ui.ClientToScreen(app.hwnd, &screen);
    _ = ui.TrackPopupMenu(menu, 0x2, screen.x, screen.y, 0, app.hwnd, null); // TPM_RIGHTBUTTON
}

fn setCursor() void {
    var at: ui.POINT = .{};
    var text = app.dragging;
    var link: ?pdf.link.Target = null;
    var place_of: [3]f64 = @splat(0);
    if (!text and ui.GetCursorPos(&at) != 0 and ui.ScreenToClient(app.hwnd, &at) != 0) {
        if (spotAt(at)) |spot| {
            if (linkAt(spot)) |found| {
                link = found.target;
                place_of = .{ @floatFromInt(spot.page), found.rect.x0, found.rect.y0 };
            } else if (pageText(spot.page)) |lay| {
                text = textsel.nearText(lay, spot.x, spot.y);
            }
        }
    }
    // Where a link goes is told in the title when the pointer comes onto it; not
    // again while it stays, so that what a click then says can be read.
    if (link) |target| {
        const same = if (app.over_link) |was| std.mem.eql(f64, &was, &place_of) else false;
        app.over_link = place_of;
        if (!same) say(switch (target) {
            .page => |dest| std.fmt.bufPrint(&app.note_buf, "link to page {d}", .{dest.page + 1}) catch "link",
            .uri => |uri| std.fmt.bufPrint(&app.note_buf, "link: {s}", .{uri[0..@min(uri.len, 140)]}) catch "link",
            else => "link",
        });
    } else if (app.over_link != null) {
        app.over_link = null;
        say("");
    }
    _ = ui.SetCursor(ui.LoadCursorW(null, if (link != null) 32649 else if (text) 32513 else 32512)); // hand, I-beam, arrow
}

// ---- links and places --------------------------------------------------------------------------

fn linkAt(spot: Spot) ?pdf.link.Link {
    const x = app.session orelse return null;
    return x.linkAt(spot.page, spot.x, spot.y);
}

/// To a place an outline entry or a link names.
fn goTo(dest: pdf.outline.Destination) void {
    const x = app.session orelse return;
    const c = app.column orelse return;
    if (dest.page >= app.sizes.len) return;
    if (dest.y) |uy| if (pdf.pages.page(&x.doc.doc, x.doc.pages, dest.page)) |p| {
        const at = pdf.interp.baseMatrix(p).apply(dest.x orelse 0, uy);
        app.scroll_y = c.tops[dest.page] + std.math.clamp(at.y * app.scale(), 0, c.sizes[dest.page].h) - gap;
        return changed();
    };
    goToPage(dest.page);
}

fn followLink(target: pdf.link.Target) void {
    const eql = std.mem.eql;
    switch (target) {
        .page => |dest| goTo(dest),
        .named => |name| if (eql(u8, name, "NextPage"))
            command(cmd.next)
        else if (eql(u8, name, "PrevPage"))
            command(cmd.previous)
        else if (eql(u8, name, "FirstPage"))
            command(cmd.first)
        else if (eql(u8, name, "LastPage"))
            command(cmd.last)
        else
            say("this kind of link is not supported"),
        .uri => |uri| openAddress(uri),
        .unsupported => say("this kind of link is not supported"),
    }
}

/// Web and mail addresses only, and only after a yes: the file chose them.
fn openAddress(uri: []const u8) void {
    if (!session_mod.mayOpen(uri)) return say("only web and email links are opened");
    // A copy: the document may change while the question is up.
    var buf: [4097]u8 = undefined;
    @memcpy(buf[0..uri.len], uri);
    var question: [4200]u8 = undefined;
    var wide: [4200]u16 = undefined;
    _ = ui.wtext.toWide(&wide, std.fmt.bufPrint(&question, "Open this link?\n\n{s}", .{buf[0..uri.len]}) catch return);
    var address: [4100]u16 = undefined;
    _ = ui.wtext.toWide(&address, buf[0..uri.len]);
    if (ui.MessageBoxW(app.hwnd, @ptrCast(&wide), ui.lit("PDF Viewer"), 0x4 | 0x20 | 0x100) != 6) return; // yes/no, No first
    const done = ui.ShellExecuteW(app.hwnd, ui.lit("open"), @ptrCast(&address), null, null, 1);
    if (@intFromPtr(done) <= 32) complain(ui.lit("The link could not be opened."));
}

/// The button came up: a click that selected nothing follows a link.
fn onRelease(at: ui.POINT) void {
    const click = app.dragging and !app.drag_moved;
    endDrag();
    if (!click) return;
    const spot = spotAt(at) orelse return;
    if (linkAt(spot)) |found| followLink(found.target);
}

// ---- the sidebar -------------------------------------------------------------------------------

fn dp(v: f64) i32 {
    return @intFromFloat(v * app.dpi / 96);
}

/// Gives the window's width to the sidebar and the page view.
fn arrange() void {
    var r: ui.RECT = .{};
    _ = ui.GetClientRect(app.hwnd, &r);
    if (r.right <= 0 or r.bottom <= 0) return; // minimised
    app.side = if (app.side_open) @min(dp(230), @divTrunc(r.right, 2)) else 0;
    app.view_w = @max(1, r.right - app.side);
    app.view_h = r.bottom;
    const top = dp(32);
    const half = @divTrunc(app.side, 2);
    const show: i32 = if (app.side_open) 5 else 0;
    _ = ui.MoveWindow(app.tab_outline, 0, 0, half, top, 1);
    _ = ui.MoveWindow(app.tab_pages, half, 0, app.side - half, top, 1);
    _ = ui.MoveWindow(app.tree, 0, top, app.side, @max(0, r.bottom - top), 1);
    _ = ui.MoveWindow(app.thumbs, 0, top, app.side, @max(0, r.bottom - top), 1);
    _ = ui.ShowWindow(app.tab_outline, show);
    _ = ui.ShowWindow(app.tab_pages, show);
    _ = ui.ShowWindow(app.tree, if (app.side_open and app.side_tab == .outline) 5 else 0);
    _ = ui.ShowWindow(app.thumbs, if (app.side_open and app.side_tab == .pages) 5 else 0);
    _ = ui.SendMessageW(app.tab_outline, 0x00F1, @intFromBool(app.side_tab == .outline), 0); // BM_SETCHECK
    _ = ui.SendMessageW(app.tab_pages, 0x00F1, @intFromBool(app.side_tab == .pages), 0);
    if (app.find_open) placeFindBox();
    layoutThumbs();
    relayout();
    changed();
}

fn toggleSidebar() void {
    app.side_open = !app.side_open;
    // A file without an outline starts on the pictures of its pages.
    if (app.side_open) app.side_tab = if (app.outline.items.len > 0 or app.session == null) .outline else .pages;
    arrange();
    _ = ui.SetFocus(app.hwnd);
}

fn showTab(tab: @TypeOf(app.side_tab)) void {
    app.side_tab = tab;
    arrange();
    app.thumb_page = std.math.maxInt(usize); // bring the current page into view
    followThumbs();
    _ = ui.SetFocus(app.hwnd);
}

const tvi_root: ui.HANDLE = @ptrFromInt(@as(usize, @bitCast(@as(isize, -0x10000))));
const tvi_last: ui.HANDLE = @ptrFromInt(@as(usize, @bitCast(@as(isize, -0x0FFFE))));

fn clearOutline() void {
    _ = ui.SendMessageW(app.tree, 0x1101, 0, @bitCast(@intFromPtr(tvi_root))); // TVM_DELETEITEM
    app.outline.clearRetainingCapacity();
}

fn addOutline(parent: ui.HANDLE, items: []const pdf.outline.Item, depth: u32) void {
    if (depth > 32) return;
    for (items) |item| {
        var wide: [512]u16 = undefined;
        var end = @min(item.title.len, 500);
        while (end > 0 and end < item.title.len and item.title[end] & 0xC0 == 0x80) end -= 1;
        _ = ui.wtext.toWide(&wide, item.title[0..end]);
        const number = app.outline.items.len;
        app.outline.append(gpa, item.dest) catch return;
        const insert: ui.TVINSERTSTRUCTW = .{
            .parent = parent,
            .after = tvi_last,
            .item = .{ .mask = 0x1 | 0x4, .text = &wide, .param = @intCast(number) }, // text, param
        };
        const node: ui.HANDLE = @ptrFromInt(@as(usize, @bitCast(ui.SendMessageW(app.tree, 0x1132, 0, @bitCast(@intFromPtr(&insert)))))); // TVM_INSERTITEMW
        if (node == null) return;
        addOutline(node, item.children, depth + 1);
        if (item.open and item.children.len > 0) _ = ui.SendMessageW(app.tree, 0x1102, 2, @bitCast(@intFromPtr(node))); // TVM_EXPAND
    }
}

/// For a document just opened.
fn fillSidebar() void {
    const x = app.session orelse return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    if (x.outline(arena.allocator())) |items| addOutline(tvi_root, items, 0) else |_| {}
    if (app.side_open and app.outline.items.len == 0) app.side_tab = .pages;
    arrange();
}

fn followItem(param: ui.LPARAM) void {
    const n = std.math.cast(usize, param) orelse return;
    if (n < app.outline.items.len) if (app.outline.items[n]) |dest| goTo(dest);
}

/// A click or a key in the outline.
fn onTreeNotify(hdr: *const ui.NMHDR) void {
    if (hdr.hwnd != app.tree) return;
    if (hdr.code == -451) { // TVN_SELCHANGEDW; clicks are the case below
        const change: *const ui.NMTREEVIEWW = @ptrCast(hdr);
        if (change.action == 2) followItem(change.new.param); // by keyboard
    } else if (hdr.code == -2) { // NM_CLICK, also on the entry already chosen
        var hit: ui.TVHITTESTINFO = .{ .at = .{} };
        _ = ui.GetCursorPos(&hit.at);
        _ = ui.ScreenToClient(app.tree, &hit.at);
        _ = ui.SendMessageW(app.tree, 0x1111, 0, @bitCast(@intFromPtr(&hit))); // TVM_HITTEST
        if (hit.item == null or hit.flags & 0x46 == 0) return; // on its icon or label
        var item: ui.TVITEMW = .{ .mask = 0x4, .item = hit.item };
        _ = ui.SendMessageW(app.tree, 0x113E, 0, @bitCast(@intFromPtr(&item))); // TVM_GETITEMW
        followItem(item.param);
    }
}

// ---- thumbnails

fn thumbWidth() i32 {
    return @max(20, app.side - dp(56));
}

fn layoutThumbs() void {
    gpa.free(app.thumb_tops);
    app.thumb_tops = &.{};
    if (app.sizes.len == 0) return;
    const tops = gpa.alloc(i32, app.sizes.len + 1) catch return;
    const w: f64 = @floatFromInt(thumbWidth());
    var y: i32 = dp(8);
    for (app.sizes, 0..) |size, i| {
        tops[i] = y;
        y +|= @as(i32, @intFromFloat(@min(w * size.h / size.w, 2 * w))) + dp(30);
    }
    tops[app.sizes.len] = y;
    app.thumb_tops = tops;
}

fn thumbView() i32 {
    var r: ui.RECT = .{};
    _ = ui.GetClientRect(app.thumbs, &r);
    return r.bottom;
}

/// Holds the list's position to its length, asks for what is in view.
fn thumbsChanged() void {
    const showing = app.side_open and app.side_tab == .pages and app.thumb_tops.len > 0;
    var first: usize = 0;
    var end: usize = 0;
    if (showing) {
        const total = app.thumb_tops[app.sizes.len];
        const view = thumbView();
        app.thumb_scroll = std.math.clamp(app.thumb_scroll, 0, @max(0, total - view));
        const info: ui.SCROLLINFO = .{ .mask = 0x7, .max = @max(0, total - 1), .page = @intCast(@max(1, view)), .pos = app.thumb_scroll };
        _ = ui.SetScrollInfo(app.thumbs, 1, &info, 1);
        while (first + 1 < app.sizes.len and app.thumb_tops[first + 1] <= app.thumb_scroll) first += 1;
        end = first;
        while (end < app.sizes.len and app.thumb_tops[end] < app.thumb_scroll + view) end += 1;
    }
    ui.AcquireSRWLockExclusive(&app.worker.lock);
    app.worker.thumb_first = first;
    app.worker.thumb_end = end;
    app.worker.thumb_width = @intCast(thumbWidth());
    ui.ReleaseSRWLockExclusive(&app.worker.lock);
    if (app.worker.wake != null) _ = ui.SetEvent(app.worker.wake);
    _ = ui.InvalidateRect(app.thumbs, null, 0);
}

/// When the page view has moved to another page, the list shows it.
fn followThumbs() void {
    if (app.side_open and app.side_tab == .pages and app.thumb_tops.len > 0) {
        const page = currentPage();
        if (page != app.thumb_page) {
            app.thumb_page = page;
            const view = thumbView();
            const top = app.thumb_tops[page];
            const bottom = app.thumb_tops[page + 1];
            if (top < app.thumb_scroll or bottom > app.thumb_scroll + view) app.thumb_scroll = top - @divTrunc(view, 3);
        }
    }
    thumbsChanged();
}

fn paintThumbs(hwnd: ui.HWND) void {
    var ps: ui.PAINTSTRUCT = .{};
    const screen = ui.BeginPaint(hwnd, &ps);
    defer _ = ui.EndPaint(hwnd, &ps);
    var all: ui.RECT = .{};
    _ = ui.GetClientRect(hwnd, &all);
    const hdc = ui.CreateCompatibleDC(screen);
    defer _ = ui.DeleteDC(hdc);
    const bmp = ui.CreateCompatibleBitmap(screen, all.right, all.bottom);
    defer _ = ui.DeleteObject(bmp);
    const old_bmp = ui.SelectObject(hdc, bmp);
    defer _ = ui.SelectObject(hdc, old_bmp);
    const face = ui.CreateSolidBrush(0x00F0F0F0);
    defer _ = ui.DeleteObject(face);
    _ = ui.FillRect(hdc, &all, face);
    if (app.thumb_tops.len > 0) {
        const blue = ui.CreateSolidBrush(0x00D77800);
        defer _ = ui.DeleteObject(blue);
        const white = ui.GetStockObject(0);
        const old_font = ui.SelectObject(hdc, app.side_font);
        defer _ = ui.SelectObject(hdc, old_font);
        _ = ui.SetBkMode(hdc, 1);
        const w = thumbWidth();
        const current = currentPage();
        ui.AcquireSRWLockExclusive(&app.worker.lock);
        for (app.sizes, 0..) |_, i| {
            const top = app.thumb_tops[i] - app.thumb_scroll;
            const height = app.thumb_tops[i + 1] - app.thumb_tops[i] - dp(30);
            if (top + height + dp(30) < 0) continue;
            if (top > all.bottom) break;
            const picture = if (i < app.worker.thumbs.len) app.worker.thumbs[i] else null;
            // A page held to twice the width is narrower than the others.
            const pw: i32 = if (picture) |t| @min(w, @as(i32, @intCast(t.surface.w))) else w;
            const left = @divTrunc(all.right - pw, 2);
            const frame: i32 = if (i == current) dp(3) else 1;
            const around: ui.RECT = .{ .left = left - frame, .top = top - frame, .right = left + pw + frame, .bottom = top + height + frame };
            _ = ui.FillRect(hdc, &around, if (i == current) blue else ui.GetStockObject(2)); // grey
            const page: ui.RECT = .{ .left = left, .top = top, .right = left + pw, .bottom = top + height };
            _ = ui.FillRect(hdc, &page, white);
            if (picture) |t| if (t.surface.w > 0) {
                const info: ui.BITMAPINFOHEADER = .{ .width = @intCast(t.surface.w), .height = -@as(i32, @intCast(t.surface.h)) };
                _ = ui.StretchDIBits(hdc, left, top, pw, height, 0, 0, @intCast(t.surface.w), @intCast(t.surface.h), t.surface.pixels.ptr, &info, 0, 0x00CC0020);
            };
            var buf: [16]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "{d}", .{i + 1}) catch "";
            ui.drawText(hdc, @divTrunc(all.right - ui.textWidth(hdc, label), 2), top + height + dp(5), label, 0x00000000);
        }
        ui.ReleaseSRWLockExclusive(&app.worker.lock);
    }
    _ = ui.BitBlt(screen, 0, 0, all.right, all.bottom, hdc, 0, 0, 0x00CC0020);
}

fn thumbsProc(hwnd: ui.HWND, msg: u32, wp: ui.WPARAM, lp: ui.LPARAM) callconv(.winapi) ui.LRESULT {
    switch (msg) {
        ui.WM_PAINT => paintThumbs(hwnd),
        ui.WM_ERASEBKGND => return 1,
        WM_THUMB_READY => _ = ui.InvalidateRect(hwnd, null, 0),
        ui.WM_MOUSEWHEEL => {
            app.thumb_scroll -= high(wp);
            thumbsChanged();
        },
        ui.WM_VSCROLL => {
            switch (wp & 0xFFFF) {
                0 => app.thumb_scroll -= dp(48),
                1 => app.thumb_scroll += dp(48),
                2 => app.thumb_scroll -= thumbView(),
                3 => app.thumb_scroll += thumbView(),
                4, 5 => {
                    var info: ui.SCROLLINFO = .{ .mask = 0x10 };
                    _ = ui.GetScrollInfo(hwnd, 1, &info);
                    app.thumb_scroll = info.track;
                },
                else => return 0,
            }
            thumbsChanged();
        },
        WM_LBUTTONDOWN => {
            const y = mousePoint(lp).y + app.thumb_scroll;
            if (app.thumb_tops.len > 0) for (0..app.sizes.len) |i| {
                if (y >= app.thumb_tops[i] and y < app.thumb_tops[i + 1]) {
                    app.thumb_page = i; // already in view: the list stays
                    goToPage(i);
                    break;
                }
            };
            _ = ui.SetFocus(app.hwnd);
        },
        else => return ui.DefWindowProcW(hwnd, msg, wp, lp),
    }
    return 0;
}

/// The sidebar's windows, hidden until asked for.
fn makeSidebar(inst: ui.HANDLE) void {
    _ = ui.InitCommonControlsEx(&.{ .classes = 0x2 }); // tree view
    _ = ui.RegisterClassExW(&.{ .lpfnWndProc = &thumbsProc, .hInstance = inst, .hCursor = ui.LoadCursorW(null, 32512), .lpszClassName = ui.lit("DkdePdfThumbs") });
    // Two radio buttons that look like push buttons.
    app.tab_outline = ui.CreateWindowExW(0, ui.lit("BUTTON"), ui.lit("Outline"), ui.WS_CHILD | 0x9 | 0x1000, 0, 0, 0, 0, app.hwnd, @ptrFromInt(cmd.tab_outline), inst, null);
    app.tab_pages = ui.CreateWindowExW(0, ui.lit("BUTTON"), ui.lit("Pages"), ui.WS_CHILD | 0x9 | 0x1000, 0, 0, 0, 0, app.hwnd, @ptrFromInt(cmd.tab_pages), inst, null);
    // Expand buttons, lines, also at the root; the choice stays visible.
    app.tree = ui.CreateWindowExW(0, ui.lit("SysTreeView32"), ui.lit(""), ui.WS_CHILD | 0x1 | 0x2 | 0x4 | 0x20, 0, 0, 0, 0, app.hwnd, null, inst, null);
    app.thumbs = ui.CreateWindowExW(0, ui.lit("DkdePdfThumbs"), ui.lit(""), ui.WS_CHILD | ui.WS_VSCROLL, 0, 0, 0, 0, app.hwnd, null, inst, null);
    sidebarFont();
}

fn sidebarFont() void {
    const old = app.side_font;
    app.side_font = ui.uiFont(dp(14), 400);
    for ([_]ui.HWND{ app.tab_outline, app.tab_pages, app.tree }) |w| _ = ui.SendMessageW(w, WM_SETFONT, @intFromPtr(app.side_font), 1);
    if (old != null) _ = ui.DeleteObject(old);
}

// ---- finding -----------------------------------------------------------------------------------

/// The find box and the count beside it, in the top right corner.
fn findPanel() ui.RECT {
    const d = app.dpi / 96;
    const right = app.side + app.view_w;
    return .{ .left = right - @as(i32, @intFromFloat(360 * d)), .top = 0, .right = right, .bottom = @intFromFloat(38 * d) };
}

fn placeFindBox() void {
    const d = app.dpi / 96;
    const panel = findPanel();
    const px = struct {
        fn f(v: f64) i32 {
            return @intFromFloat(v);
        }
    }.f;
    _ = ui.MoveWindow(app.find_box, panel.left + px(8 * d), px(7 * d), px(230 * d), px(24 * d), 1);
    if (app.find_font != null) _ = ui.DeleteObject(app.find_font);
    app.find_font = ui.uiFont(px(15 * d), 400);
    _ = ui.SendMessageW(app.find_box, WM_SETFONT, @intFromPtr(app.find_font), 1);
}

fn openFind() void {
    if (app.session == null) return;
    app.find_open = true;
    placeFindBox();
    _ = ui.ShowWindow(app.find_box, 5); // SW_SHOW
    _ = ui.SetFocus(app.find_box);
    _ = ui.SendMessageW(app.find_box, 0x00B1, 0, -1); // EM_SETSEL: all of it
    repaint();
}

fn endSearch() void {
    _ = ui.KillTimer(app.hwnd, timer_search);
    app.matches.clearRetainingCapacity();
    gpa.free(app.needle);
    app.needle = "";
    app.match_index = 0;
    app.search_page = 0;
}

fn closeFind() void {
    endSearch();
    app.find_open = false;
    _ = ui.ShowWindow(app.find_box, 0);
    _ = ui.SetFocus(app.hwnd);
    repaint();
}

/// Enter in the find box: a new search, or on to the next match.
fn findEntered(forward: bool) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const text = ui.windowText(arena.allocator(), app.find_box);
    if (std.mem.eql(u8, text, app.needle)) return stepMatch(forward);
    endSearch();
    app.needle = gpa.dupe(u8, text) catch return;
    app.search_from = currentPage();
    app.match_shown = false;
    if (text.len > 0) _ = ui.SetTimer(app.hwnd, timer_search, 10, null);
    repaint();
}

/// Some pages of the search; a timer, so that the window stays responsive.
fn searchOn() void {
    const x = app.session orelse return;
    var found: std.ArrayList([2]u32) = .empty;
    defer found.deinit(gpa);
    const until = ui.GetTickCount64() + 30;
    while (app.search_page < app.sizes.len and app.matches.items.len < max_matches) {
        const i = app.search_page;
        app.search_page += 1;
        found.clearRetainingCapacity();
        if (x.layout(i)) |lay| lay.find(gpa, app.needle, &found) catch {} else |_| {}
        for (found.items) |r| app.matches.append(gpa, .{ .page = i, .start = r[0], .end = r[1] }) catch {};
        // Show the first match from where the search began as soon as it is known.
        if (!app.match_shown and found.items.len > 0 and i >= app.search_from) {
            app.match_index = app.matches.items.len - found.items.len;
            showMatch();
        }
        if (ui.GetTickCount64() >= until) break;
    }
    if (app.search_page >= app.sizes.len or app.matches.items.len >= max_matches) {
        app.search_page = app.sizes.len;
        _ = ui.KillTimer(app.hwnd, timer_search);
        // None from where it began: the first of the document.
        if (!app.match_shown and app.matches.items.len > 0) showMatch();
    }
    repaint();
}

fn stepMatch(forward: bool) void {
    if (app.needle.len == 0) return openFind();
    const count = app.matches.items.len;
    if (count == 0) return;
    app.match_index = if (forward) (app.match_index + 1) % count else (app.match_index + count - 1) % count;
    showMatch();
}

fn showMatch() void {
    app.match_shown = true;
    // A selection under a match would muddy both colours.
    clearSelection();
    const m = app.matches.items[app.match_index];
    const lay = pageText(m.page) orelse return;
    var rects: std.ArrayList(pdf.text.Rect) = .empty;
    defer rects.deinit(gpa);
    lay.rectsFor(gpa, m.start, m.end, &rects) catch return;
    if (rects.items.len == 0) return repaint();
    const r = pageRect(m.page);
    const top = r.top +| pixelsOf(rects.items[0].y0 * app.scale());
    const bottom = r.top +| pixelsOf(rects.items[0].y1 * app.scale());
    const left = r.left +| pixelsOf(rects.items[0].x0 * app.scale());
    const right = r.left +| pixelsOf(rects.items[0].x1 * app.scale());
    // Only scroll when the match is out of view or under the find box.
    const under = if (app.find_open) findPanel().bottom else 0;
    const dy: i32 = if (top < under or bottom > app.view_h) top - @divTrunc(app.view_h, 3) else 0;
    const dx: i32 = if (left < app.side or right > app.side + app.view_w) left - app.side - @divTrunc(app.view_w, 3) else 0;
    if (dx != 0 or dy != 0) scrollBy(@floatFromInt(dx), @floatFromInt(dy)) else repaint();
}

// ---- changing and saving -----------------------------------------------------------------------

/// Whether the user lets a signed file be changed.
fn allowSigned() bool {
    return ui.MessageBoxW(app.hwnd, ui.lit("This file is signed.\n\nAnything added is put after the signature. Programs that check signatures will then report that the file changed after it was signed, and a certified document may be called broken. Undo takes the changes out again until the file is saved.\n\nKeep the original, and save changes under another name.\n\nAllow changes?"), ui.lit("PDF Viewer"), 0x4 | 0x30 | 0x100) == 6; // yes/no, warning, No first
}

/// Hands the drawing thread the document as it now is.
fn redraw() void {
    const x = app.session orelse return;
    const fresh = render.Document.openFromMemory(gpa, x.bytes()) catch return complain(ui.lit("The change was made, but there is not enough memory to show it."));
    ui.AcquireSRWLockExclusive(&app.worker.lock);
    const unused = app.worker.next_doc;
    app.worker.next_doc = fresh;
    ui.ReleaseSRWLockExclusive(&app.worker.lock);
    if (unused) |d| d.close();
    _ = ui.SetEvent(app.worker.wake);
    changed();
}

fn nowPdfDate(buf: *[20]u8) []const u8 {
    var t: u64 = 0;
    ui.GetSystemTimeAsFileTime(&t); // 100 ns since 1601
    return session_mod.pdfDate(buf, @as(i64, @intCast(t / 10_000_000)) - 11_644_473_600);
}

fn markSelection(kind: pdf.annot.Kind) void {
    const x = app.session orelse return;
    const page = app.sel_page orelse return say("select some text first");
    if (app.sel_start == app.sel_end) return say("select some text first");
    var rects: std.ArrayList(pdf.text.Rect) = .empty;
    defer rects.deinit(gpa);
    const lay = pageText(page) orelse return;
    lay.rectsFor(gpa, app.sel_start, app.sel_end, &rects) catch return;
    var date: [20]u8 = undefined;
    var name16: [128]u16 = undefined;
    var name: [400]u8 = undefined;
    const n = ui.GetEnvironmentVariableW(ui.lit("USERNAME"), &name16, name16.len);
    const meta: pdf.annot.Meta = .{
        .author = if (n > 0 and n < name16.len) ui.wtext.fromWide(&name, name16[0..n]) else "",
        .date = nowPdfDate(&date),
        .color = switch (kind) {
            .highlight => .{ 1, 0.92, 0.2 },
            .underline => .{ 0.1, 0.5, 0.1 },
            else => .{ 0.85, 0.1, 0.1 },
        },
    };
    x.markup(page, kind, rects.items, meta) catch |e| switch (e) {
        error.SignedFile => {
            if (!allowSigned()) return;
            x.changes_allowed = true;
            return markSelection(kind);
        },
        error.CannotEdit => return complain(ui.lit("This file cannot be edited in place.")),
        else => return complain(ui.lit("The document could not be changed.")),
    };
    clearSelection();
    redraw();
}

fn undo() void {
    const x = app.session orelse return;
    if (!x.canUndo()) return say("nothing to undo");
    x.undo() catch return complain(ui.lit("The change could not be undone."));
    clearSelection();
    redraw();
}

/// Writes the file beside its place and then puts it there, so that a failure
/// leaves what was there before.
fn writeFile(path: [*:0]const u16, data: []const u8) bool {
    var temp: [560]u16 = @splat(0);
    var n: usize = 0;
    while (path[n] != 0) : (n += 1) {
        if (n >= 520) return false;
        temp[n] = path[n];
    }
    var suffix: [24]u8 = undefined;
    const end = std.fmt.bufPrint(&suffix, ".{d}.tmp", .{ui.GetCurrentProcessId()}) catch return false;
    for (end) |c| {
        temp[n] = c;
        n += 1;
    }
    const tmp: [*:0]const u16 = @ptrCast(&temp);
    // GENERIC_WRITE, not shared, CREATE_ALWAYS.
    const f = ui.CreateFileW(tmp, 0x40000000, 0, null, 2, 0x80, null);
    if (@intFromPtr(f) == std.math.maxInt(usize)) return false;
    var at: usize = 0;
    var ok = true;
    while (ok and at < data.len) {
        var put: u32 = 0;
        ok = ui.WriteFile(f, data[at..].ptr, @intCast(@min(data.len - at, 1 << 24)), &put, null) != 0 and put > 0;
        at += put;
    }
    ok = ok and ui.FlushFileBuffers(f) != 0;
    ok = ui.CloseHandle(f) != 0 and ok;
    // ReplaceFileW keeps the old file's permissions; it needs one to be there.
    ok = ok and (ui.ReplaceFileW(path, tmp, null, 0, null, null) != 0 or ui.MoveFileExW(tmp, path, 0x1 | 0x8) != 0);
    if (!ok) _ = ui.DeleteFileW(tmp);
    return ok;
}

fn saveTo(path: [*:0]const u16) bool {
    const x = app.session orelse return false;
    if (!writeFile(path, x.bytes())) {
        complain(ui.lit("The file could not be saved. It may be read-only, or open in another program."));
        return false;
    }
    x.markSaved();
    say("saved");
    return true;
}

fn save() bool {
    const x = app.session orelse return false;
    if (!x.dirty()) return true;
    return saveTo(@ptrCast(&app.path));
}

fn saveAs() bool {
    if (app.session == null) return false;
    var buf: [520]u16 = app.path;
    const picked = ui.pickPath(app.hwnd, gpa, true, &buf, ui.lit("PDF files (*.pdf)\x00*.pdf\x00All files\x00*.*\x00"), ui.lit("pdf")) orelse return false;
    gpa.free(picked);
    if (!saveTo(@ptrCast(&buf))) return false;
    setPath(&buf);
    setTitle();
    return true;
}

/// Before the document is closed: false if the user would rather keep it.
fn mayDiscard() bool {
    const x = app.session orelse return true;
    if (!x.dirty()) return true;
    var buf: [400]u8 = undefined;
    var wide: [400]u16 = undefined;
    const text = std.fmt.bufPrint(&buf, "Save the changes to {s}?", .{app.name[0..app.name_len]}) catch "Save the changes?";
    _ = ui.wtext.toWide(&wide, text);
    return switch (ui.MessageBoxW(app.hwnd, @ptrCast(&wide), ui.lit("PDF Viewer"), 0x3 | 0x30)) { // yes/no/cancel
        6 => save(),
        7 => true,
        else => false,
    };
}

// ---- painting ----------------------------------------------------------------------------------

/// A pixel count from a number out of the file's text positions: NaN is 0, and the rest stays within a c_int.
fn pixelsOf(v: f64) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(v, -1.0e9, 1.0e9));
}

/// Tints a rectangle of a page as a marker pen would: dark text stays dark.
fn tint(hdc: ui.HDC, page: ui.RECT, rects: []const pdf.text.Rect, color: u32) void {
    const brush = ui.CreateSolidBrush(color);
    defer _ = ui.DeleteObject(brush);
    const old = ui.SelectObject(hdc, brush);
    defer _ = ui.SelectObject(hdc, old);
    const s = app.scale();
    for (rects) |r| {
        const x: i32 = page.left +| pixelsOf(@floor(r.x0 * s));
        const y: i32 = page.top +| pixelsOf(@floor(r.y0 * s));
        const w: i32 = pixelsOf(@ceil((r.x1 - r.x0) * s));
        const h: i32 = pixelsOf(@ceil((r.y1 - r.y0) * s));
        _ = ui.PatBlt(hdc, x, y, w, h, 0x00A000C9); // the brush AND what is there
    }
}

/// Search matches and the selection, over a page.
fn paintMarks(hdc: ui.HDC, page: usize, r: ui.RECT) void {
    const has_selection = app.sel_page == page and app.sel_start != app.sel_end;
    var first: usize = 0;
    while (first < app.matches.items.len and app.matches.items[first].page < page) first += 1;
    const has_matches = first < app.matches.items.len and app.matches.items[first].page == page;
    if (!has_selection and !has_matches) return;
    const lay = pageText(page) orelse return;
    var rects: std.ArrayList(pdf.text.Rect) = .empty;
    defer rects.deinit(gpa);
    for (app.matches.items[first..], first..) |m, i| {
        if (m.page != page) break;
        rects.clearRetainingCapacity();
        lay.rectsFor(gpa, m.start, m.end, &rects) catch continue;
        // Colours are BGR.
        tint(hdc, r, rects.items, if (i == app.match_index and app.match_shown) 0x0030A0FF else 0x0080F0FF);
    }
    if (has_selection) {
        rects.clearRetainingCapacity();
        lay.rectsFor(gpa, app.sel_start, app.sel_end, &rects) catch return;
        tint(hdc, r, rects.items, 0x00FFCCB0);
    }
}

fn paintFind(hdc: ui.HDC) void {
    if (!app.find_open) return;
    const panel = findPanel();
    const face = ui.CreateSolidBrush(0x00F0F0F0);
    defer _ = ui.DeleteObject(face);
    _ = ui.FillRect(hdc, &panel, face);
    var buf: [64]u8 = undefined;
    const searching = app.needle.len > 0 and app.search_page < app.sizes.len;
    const count = app.matches.items.len;
    const text = if (app.needle.len == 0)
        "Enter to find"
    else if (count == 0)
        (if (searching) "Searching\u{2026}" else "No matches")
    else
        std.fmt.bufPrint(&buf, "{d} of {d}{s}", .{ app.match_index + 1, count, if (searching or count >= max_matches) "+" else "" }) catch "";
    _ = ui.SetBkMode(hdc, 1);
    const old = ui.SelectObject(hdc, app.find_font);
    const d = app.dpi / 96;
    ui.drawText(hdc, panel.left + @as(i32, @intFromFloat(248 * d)), @intFromFloat(10 * d), text, 0x00000000);
    _ = ui.SelectObject(hdc, old);
}

/// Draws the window into `hdc`; false while a visible page is not yet drawn.
fn paint(hdc: ui.HDC) bool {
    const all: ui.RECT = .{ .right = app.side + app.view_w, .bottom = app.view_h };
    const grey = ui.CreateSolidBrush(background);
    defer _ = ui.DeleteObject(grey);
    _ = ui.FillRect(hdc, &all, grey);
    const c = app.column orelse {
        _ = ui.SetBkMode(hdc, 1);
        const font = ui.uiFont(@intFromFloat(16 * app.dpi / 96), 400);
        const old = ui.SelectObject(hdc, font);
        var r: ui.RECT = .{ .left = app.side + 20, .top = 20, .right = app.side + app.view_w - 20, .bottom = app.view_h - 20 };
        _ = ui.paragraph(hdc, &r, "Open a PDF with Ctrl+O, or drop one on this window.", 0x00FFFFFF);
        _ = ui.SelectObject(hdc, old);
        _ = ui.DeleteObject(font);
        return true;
    };
    var complete = true;
    const white = ui.GetStockObject(0);
    const seen = layout.visibleRange(c, app.scroll_y, app.scroll_y + @as(f64, @floatFromInt(app.view_h)));
    _ = ui.SetStretchBltMode(hdc, 4); // HALFTONE
    ui.AcquireSRWLockExclusive(&app.worker.lock);
    defer ui.ReleaseSRWLockExclusive(&app.worker.lock);
    for (seen[0]..seen[1]) |i| {
        const r = pageRect(i);
        const drawn = app.worker.find(i);
        if (drawn == null or drawn.?.scale != app.scale()) complete = false;
        const d = drawn orelse {
            _ = ui.FillRect(hdc, &r, white);
            continue;
        };
        const s = d.surface;
        defer paintMarks(hdc, i, r);
        if (s.w == 0) {
            _ = ui.FillRect(hdc, &r, white);
            continue;
        }
        const info: ui.BITMAPINFOHEADER = .{ .width = @intCast(s.w), .height = -@as(i32, @intCast(s.h)) };
        // The surface is a whole pixel larger at most; shown at its own size
        // when drawn for this zoom, so that nothing is resampled.
        const exact = d.scale == app.scale() and @abs(@as(i64, @intCast(s.w)) - (r.right - r.left)) <= 1;
        const w: i32 = if (exact) @intCast(s.w) else r.right - r.left;
        const h: i32 = if (exact) @intCast(s.h) else r.bottom - r.top;
        _ = ui.StretchDIBits(hdc, r.left, r.top, w, h, 0, 0, @intCast(s.w), @intCast(s.h), s.pixels.ptr, &info, 0, 0x00CC0020);
    }
    paintFind(hdc);
    return complete;
}

fn onPaint(hwnd: ui.HWND) void {
    var ps: ui.PAINTSTRUCT = .{};
    const hdc = ui.BeginPaint(hwnd, &ps);
    defer _ = ui.EndPaint(hwnd, &ps);
    const mem = ui.CreateCompatibleDC(hdc);
    defer _ = ui.DeleteDC(mem);
    const width = app.side + app.view_w;
    const bmp = ui.CreateCompatibleBitmap(hdc, width, app.view_h);
    defer _ = ui.DeleteObject(bmp);
    const old = ui.SelectObject(mem, bmp);
    const complete = paint(mem);
    _ = ui.BitBlt(hdc, 0, 0, width, app.view_h, mem, 0, 0, 0x00CC0020);
    _ = ui.SelectObject(mem, old);
    if (app.shot_len > 0 and complete) ui.saveShot(@ptrCast(&app.shot), mem, bmp, width, app.view_h);
}

// ---- input -------------------------------------------------------------------------------------

fn onKey(vk: usize) void {
    const ctrl = ui.GetKeyState(0x11) < 0;
    const line = 48 * app.dpi / 96;
    const screen = @as(f64, @floatFromInt(app.view_h)) * 0.9;
    const shift = ui.GetKeyState(0x10) < 0;
    if (vk == 0x78) return command(cmd.sidebar); // F9
    if (vk == 0x72) return command(if (shift) cmd.find_previous else cmd.find_next); // F3
    if (vk == 0x1B) { // Escape
        if (app.find_open) return closeFind();
        clearSelection();
        return repaint();
    }
    if (ctrl) return command(switch (vk) {
        'O' => cmd.open,
        'S' => if (shift) cmd.save_as else cmd.save,
        'Z' => cmd.undo,
        'C', 0x2D => cmd.copy, // C or Insert
        'F' => cmd.find,
        'H' => cmd.highlight,
        'U' => cmd.underline,
        0xBB, 0x6B => cmd.zoom_in, // plus
        0xBD, 0x6D => cmd.zoom_out, // minus
        '0', 0x60 => cmd.actual,
        '1' => cmd.fit_width,
        '2' => cmd.fit_page,
        0x24 => cmd.first, // Home
        0x23 => cmd.last, // End
        else => return,
    });
    switch (vk) {
        0x25 => scrollBy(-line, 0), // left
        0x27 => scrollBy(line, 0), // right
        0x26 => scrollBy(0, -line), // up
        0x28 => scrollBy(0, line), // down
        0x21 => scrollBy(0, -screen), // Page Up
        0x22, 0x20 => scrollBy(0, screen), // Page Down, space
        0x24 => command(cmd.first),
        0x23 => command(cmd.last),
        else => {},
    }
}

/// A scroll bar was used: `bar` 0 the horizontal one, 1 the vertical.
fn onScroll(bar: i32, wp: ui.WPARAM) void {
    const pos = if (bar == 0) &app.scroll_x else &app.scroll_y;
    const view: f64 = @floatFromInt(if (bar == 0) app.view_w else app.view_h);
    const line = 48 * app.dpi / 96;
    switch (wp & 0xFFFF) {
        0 => pos.* -= line,
        1 => pos.* += line,
        2 => pos.* -= view * 0.9,
        3 => pos.* += view * 0.9,
        4, 5 => {
            // The message holds only 16 bits of the position.
            var info: ui.SCROLLINFO = .{ .mask = 0x10 };
            _ = ui.GetScrollInfo(app.hwnd, bar, &info);
            pos.* = @floatFromInt(info.track);
        },
        6 => pos.* = 0,
        7 => pos.* = 2e9,
        else => return,
    }
    changed();
}

fn onDrop(drop: ui.HANDLE) void {
    var path: [520]u16 = @splat(0);
    const n = ui.DragQueryFileW(drop, 0, &path, path.len - 1);
    ui.DragFinish(drop);
    if (n > 0) openFile(@ptrCast(&path));
}

fn high(v: usize) i16 {
    return @bitCast(@as(u16, @truncate(v >> 16)));
}

fn mousePoint(lp: ui.LPARAM) ui.POINT {
    const v: usize = @bitCast(lp);
    return .{ .x = @as(i16, @bitCast(@as(u16, @truncate(v)))), .y = high(v) };
}

fn mainProc(hwnd: ui.HWND, msg: u32, wp: ui.WPARAM, lp: ui.LPARAM) callconv(.winapi) ui.LRESULT {
    switch (msg) {
        ui.WM_PAINT => onPaint(hwnd),
        ui.WM_ERASEBKGND => return 1,
        ui.WM_SIZE => {
            app.hwnd = hwnd;
            arrange();
        },
        ui.WM_KEYDOWN => onKey(wp),
        WM_LBUTTONDOWN => onPress(mousePoint(lp)),
        WM_MOUSEMOVE => onDrag(mousePoint(lp)),
        WM_LBUTTONUP => onRelease(mousePoint(lp)),
        WM_NOTIFY => onTreeNotify(@ptrFromInt(@as(usize, @bitCast(lp)))),
        WM_CAPTURECHANGED => {
            app.dragging = false;
            _ = ui.KillTimer(hwnd, timer_drag);
        },
        WM_LBUTTONDBLCLK => {
            _ = ui.SetFocus(hwnd);
            if (selectAt(mousePoint(lp), false)) app.double_at = ui.GetMessageTime();
        },
        WM_RBUTTONUP => contextMenu(mousePoint(lp)),
        WM_SETCURSOR => {
            // Over the pages only: not the frame, the scroll bars or the find box.
            if (@as(usize, @bitCast(wp)) != @intFromPtr(hwnd) or (lp & 0xFFFF) != 1) return ui.DefWindowProcW(hwnd, msg, wp, lp);
            setCursor();
            return 1;
        },
        WM_TIMER => switch (wp) {
            timer_search => searchOn(),
            timer_drag => onDragTimer(),
            else => {},
        },
        WM_CLOSE => if (mayDiscard()) {
            _ = ui.DestroyWindow(hwnd);
        },
        // Windows is shutting down or the user logging off.
        WM_QUERYENDSESSION => return if (app.session) |x| @intFromBool(!x.dirty()) else 1,
        ui.WM_COMMAND => command(wp & 0xFFFF),
        ui.WM_VSCROLL => onScroll(1, wp),
        ui.WM_HSCROLL => onScroll(0, wp),
        ui.WM_MOUSEWHEEL => {
            const delta: f64 = @floatFromInt(high(wp));
            if (wp & 0x8 != 0) { // Ctrl: one zoom step for each notch
                app.wheel += high(wp);
                while (app.wheel >= 120) : (app.wheel -= 120) command(cmd.zoom_in);
                while (app.wheel <= -120) : (app.wheel += 120) command(cmd.zoom_out);
            } else if (wp & 0x4 != 0) { // Shift: sideways
                scrollBy(-delta * app.dpi / 96, 0);
            } else scrollBy(0, -delta * app.dpi / 96);
        },
        WM_MOUSEHWHEEL => scrollBy(@as(f64, @floatFromInt(high(wp))) * app.dpi / 96, 0),
        WM_DROPFILES => onDrop(@ptrFromInt(wp)),
        WM_DPICHANGED => {
            app.dpi = @floatFromInt(wp & 0xFFFF);
            const r: *const ui.RECT = @ptrFromInt(@as(usize, @bitCast(lp)));
            _ = ui.SetWindowPos(hwnd, null, r.left, r.top, r.right - r.left, r.bottom - r.top, 0x4 | 0x10);
            sidebarFont();
            arrange();
        },
        WM_PAGE_READY => _ = ui.InvalidateRect(hwnd, null, 0),
        ui.WM_DESTROY => ui.PostQuitMessage(0),
        else => return ui.DefWindowProcW(hwnd, msg, wp, lp),
    }
    return 0;
}

// ---- start -------------------------------------------------------------------------------------

fn buildMenu() ui.HANDLE {
    const bar = ui.CreateMenu();
    const items = struct {
        fn add(menu: ui.HANDLE, id: usize, text: [*:0]const u16) void {
            _ = ui.AppendMenuW(menu, if (id == 0) ui.MF_SEPARATOR else ui.MF_STRING, id, text);
        }
    };
    const file = ui.CreatePopupMenu();
    items.add(file, cmd.open, ui.lit("&Open...\tCtrl+O"));
    items.add(file, cmd.save, ui.lit("&Save\tCtrl+S"));
    items.add(file, cmd.save_as, ui.lit("Save &as...\tCtrl+Shift+S"));
    items.add(file, 0, ui.lit(""));
    items.add(file, cmd.exit, ui.lit("E&xit"));
    const edit = ui.CreatePopupMenu();
    items.add(edit, cmd.undo, ui.lit("&Undo\tCtrl+Z"));
    items.add(edit, cmd.copy, ui.lit("&Copy\tCtrl+C"));
    items.add(edit, 0, ui.lit(""));
    items.add(edit, cmd.find, ui.lit("&Find...\tCtrl+F"));
    items.add(edit, cmd.find_next, ui.lit("Find &next\tF3"));
    items.add(edit, cmd.find_previous, ui.lit("Find &previous\tShift+F3"));
    const annotate = ui.CreatePopupMenu();
    items.add(annotate, cmd.highlight, ui.lit("&Highlight selection\tCtrl+H"));
    items.add(annotate, cmd.underline, ui.lit("&Underline selection\tCtrl+U"));
    items.add(annotate, cmd.strike_out, ui.lit("&Strike out selection"));
    const view = ui.CreatePopupMenu();
    items.add(view, cmd.zoom_in, ui.lit("Zoom &in\tCtrl++"));
    items.add(view, cmd.zoom_out, ui.lit("Zoom &out\tCtrl+-"));
    items.add(view, cmd.actual, ui.lit("&Actual size\tCtrl+0"));
    items.add(view, 0, ui.lit(""));
    items.add(view, cmd.fit_width, ui.lit("Fit &width\tCtrl+1"));
    items.add(view, cmd.fit_page, ui.lit("Fit &page\tCtrl+2"));
    items.add(view, 0, ui.lit(""));
    items.add(view, cmd.sidebar, ui.lit("&Sidebar\tF9"));
    const go = ui.CreatePopupMenu();
    items.add(go, cmd.previous, ui.lit("&Previous page"));
    items.add(go, cmd.next, ui.lit("&Next page"));
    items.add(go, cmd.first, ui.lit("&First page\tHome"));
    items.add(go, cmd.last, ui.lit("&Last page\tEnd"));
    _ = ui.AppendMenuW(bar, ui.MF_POPUP, @intFromPtr(file), ui.lit("&File"));
    _ = ui.AppendMenuW(bar, ui.MF_POPUP, @intFromPtr(edit), ui.lit("&Edit"));
    _ = ui.AppendMenuW(bar, ui.MF_POPUP, @intFromPtr(annotate), ui.lit("&Annotate"));
    _ = ui.AppendMenuW(bar, ui.MF_POPUP, @intFromPtr(view), ui.lit("&View"));
    _ = ui.AppendMenuW(bar, ui.MF_POPUP, @intFromPtr(go), ui.lit("&Go"));
    return bar;
}

pub fn main() void {
    // Per monitor: pages are drawn for the real pixels of the screen they are on.
    _ = ui.SetProcessDpiAwarenessContext(-4);
    canvas.font_loader = &systemFont;
    app.shot_len = ui.GetEnvironmentVariableW(ui.lit("DKDE_PDF_SHOT"), &app.shot, app.shot.len - 1);

    const inst = ui.GetModuleHandleW(null);
    _ = ui.RegisterClassExW(&.{ .style = 0x8, .lpfnWndProc = &mainProc, .hInstance = inst, .hCursor = ui.LoadCursorW(null, 32512), .lpszClassName = ui.lit("DkdePdf") });
    var work: ui.RECT = .{ .right = 1280, .bottom = 720 };
    _ = ui.SystemParametersInfoW(0x30, 0, &work, 0);
    const w = @min(1100, work.right - work.left - 20);
    const h = work.bottom - work.top - 20;
    const x = work.left + @divTrunc(work.right - work.left - w, 2);
    const hwnd = ui.CreateWindowExW(0, ui.lit("DkdePdf"), ui.lit("PDF Viewer"), ui.WS_OVERLAPPEDWINDOW | ui.WS_VSCROLL | ui.WS_HSCROLL | 0x02000000, x, work.top + 10, w, h, null, null, inst, null);
    if (hwnd == null) return;
    app.hwnd = hwnd;
    const dpi = ui.GetDpiForWindow(hwnd);
    if (dpi > 0) app.dpi = @floatFromInt(dpi);
    _ = ui.SetMenu(hwnd, buildMenu());
    // The find box, hidden until asked for: a child with a border that scrolls its text.
    app.find_box = ui.CreateWindowExW(0, ui.lit("EDIT"), ui.lit(""), 0x40000000 | 0x00800000 | 0x80, 0, 0, 10, 10, hwnd, null, inst, null);
    makeSidebar(inst);
    ui.DragAcceptFiles(hwnd, 1);
    _ = ui.ShowWindow(hwnd, 1);

    var argc: i32 = 0;
    if (ui.CommandLineToArgvW(ui.GetCommandLineW(), &argc)) |argv| {
        if (argc > 1) openFile(argv[1]);
    }
    if (ui.envNumber(ui.lit("DKDE_PDF_PAGE"))) |n| goToPage(n -| 1);
    changed();

    var msg: ui.MSG = .{};
    while (ui.GetMessageW(&msg, null, 0, 0) > 0) {
        // Keys of the find box that are commands here; untranslated, so that
        // the box does not beep at them.
        if (msg.message == ui.WM_KEYDOWN and msg.hwnd == app.find_box) {
            const shift = ui.GetKeyState(0x10) < 0;
            switch (msg.wParam) {
                0x0D => {
                    findEntered(!shift);
                    continue;
                },
                0x72 => {
                    findEntered(!shift);
                    continue;
                },
                0x1B => {
                    closeFind();
                    continue;
                },
                else => {},
            }
        }
        // The window's shortcuts also while the sidebar has the keyboard.
        if (msg.message == ui.WM_KEYDOWN and msg.hwnd != app.hwnd and msg.hwnd != app.find_box) {
            if (ui.GetKeyState(0x11) < 0 or msg.wParam == 0x72 or msg.wParam == 0x78 or msg.wParam == 0x1B) {
                onKey(msg.wParam);
                continue;
            }
        }
        _ = ui.TranslateMessage(&msg);
        _ = ui.DispatchMessageW(&msg);
    }
    closeDocument();
}
