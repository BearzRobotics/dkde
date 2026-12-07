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
};

const Fit = enum { custom, width, page };

// ---- the drawing thread ------------------------------------------------------------------------

const Drawn = struct {
    page: usize,
    /// The zoom it was drawn for, in pixels per point.
    scale: f64,
    surface: *canvas.Surface,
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
    /// A newer copy of the document for the thread to take up.
    next_doc: ?*render.Document = null,
    /// What the thread draws from; its own while it runs.
    doc: ?*render.Document = null,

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
            }
            const page = w.wanted(app.sizes.len);
            const scale = w.scale;
            ui.ReleaseSRWLockExclusive(&w.lock);
            if (old) |d| d.close();
            if (quit) return 0;
            const index = page orelse {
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
    /// A few words in the title about what was just done.
    note: []const u8 = "",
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
    const session = Session.openBytes(gpa, bytes) catch |e| return complain(switch (e) {
        error.PasswordRequired => ui.lit("The file needs a password. This version cannot open such files yet."),
        error.Unsupported => ui.lit("The file is encrypted in a way this program cannot read."),
        error.OutOfMemory => ui.lit("There is not enough memory to open the file."),
        else => ui.lit("The file is not a PDF, or is too damaged to read."),
    });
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

    const drawing = render.Document.openFromMemory(gpa, bytes) catch {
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
    if (!app.worker.start()) complain(ui.lit("The pages cannot be drawn: no thread could be started."));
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
        const w = (@as(f64, @floatFromInt(app.view_w)) - 2 * gap) * per_96;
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
    const x: i32 = @intFromFloat(@round((span - c.max_width) / 2 + c.xs[i] - app.scroll_x));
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
    const part = if (selected) lay.text[app.sel_start..@min(app.sel_end, lay.text.len)] else lay.text;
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
    if (!text and ui.GetCursorPos(&at) != 0 and ui.ScreenToClient(app.hwnd, &at) != 0) {
        if (spotAt(at)) |spot| if (pageText(spot.page)) |lay| {
            text = textsel.nearText(lay, spot.x, spot.y);
        };
    }
    _ = ui.SetCursor(ui.LoadCursorW(null, if (text) 32513 else 32512)); // I-beam, arrow
}

// ---- finding -----------------------------------------------------------------------------------

/// The find box and the count beside it, in the top right corner.
fn findPanel() ui.RECT {
    const d = app.dpi / 96;
    return .{ .left = app.view_w - @as(i32, @intFromFloat(360 * d)), .top = 0, .right = app.view_w, .bottom = @intFromFloat(38 * d) };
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
    const top = r.top + @as(i32, @intFromFloat(rects.items[0].y0 * app.scale()));
    const bottom = r.top + @as(i32, @intFromFloat(rects.items[0].y1 * app.scale()));
    const left = r.left + @as(i32, @intFromFloat(rects.items[0].x0 * app.scale()));
    const right = r.left + @as(i32, @intFromFloat(rects.items[0].x1 * app.scale()));
    // Only scroll when the match is out of view or under the find box.
    const under = if (app.find_open) findPanel().bottom else 0;
    const dy: i32 = if (top < under or bottom > app.view_h) top - @divTrunc(app.view_h, 3) else 0;
    const dx: i32 = if (left < 0 or right > app.view_w) left - @divTrunc(app.view_w, 3) else 0;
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

/// Tints a rectangle of a page as a marker pen would: dark text stays dark.
fn tint(hdc: ui.HDC, page: ui.RECT, rects: []const pdf.text.Rect, color: u32) void {
    const brush = ui.CreateSolidBrush(color);
    defer _ = ui.DeleteObject(brush);
    const old = ui.SelectObject(hdc, brush);
    defer _ = ui.SelectObject(hdc, old);
    const s = app.scale();
    for (rects) |r| {
        const x: i32 = page.left + @as(i32, @intFromFloat(@floor(r.x0 * s)));
        const y: i32 = page.top + @as(i32, @intFromFloat(@floor(r.y0 * s)));
        const w: i32 = @intFromFloat(@ceil((r.x1 - r.x0) * s));
        const h: i32 = @intFromFloat(@ceil((r.y1 - r.y0) * s));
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
    const all: ui.RECT = .{ .right = app.view_w, .bottom = app.view_h };
    const grey = ui.CreateSolidBrush(background);
    defer _ = ui.DeleteObject(grey);
    _ = ui.FillRect(hdc, &all, grey);
    const c = app.column orelse {
        _ = ui.SetBkMode(hdc, 1);
        const font = ui.uiFont(@intFromFloat(16 * app.dpi / 96), 400);
        const old = ui.SelectObject(hdc, font);
        var r: ui.RECT = .{ .left = 20, .top = 20, .right = app.view_w - 20, .bottom = app.view_h - 20 };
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
    const bmp = ui.CreateCompatibleBitmap(hdc, app.view_w, app.view_h);
    defer _ = ui.DeleteObject(bmp);
    const old = ui.SelectObject(mem, bmp);
    const complete = paint(mem);
    _ = ui.BitBlt(hdc, 0, 0, app.view_w, app.view_h, mem, 0, 0, 0x00CC0020);
    _ = ui.SelectObject(mem, old);
    if (app.shot_len > 0 and complete) ui.saveShot(@ptrCast(&app.shot), mem, bmp, app.view_w, app.view_h);
}

// ---- input -------------------------------------------------------------------------------------

fn onKey(vk: usize) void {
    const ctrl = ui.GetKeyState(0x11) < 0;
    const line = 48 * app.dpi / 96;
    const screen = @as(f64, @floatFromInt(app.view_h)) * 0.9;
    const shift = ui.GetKeyState(0x10) < 0;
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
            var r: ui.RECT = .{};
            _ = ui.GetClientRect(hwnd, &r);
            if (r.right <= 0 or r.bottom <= 0) return 0; // minimised
            app.view_w = r.right;
            app.view_h = r.bottom;
            if (app.find_open) placeFindBox();
            relayout();
            changed();
        },
        ui.WM_KEYDOWN => onKey(wp),
        WM_LBUTTONDOWN => onPress(mousePoint(lp)),
        WM_MOUSEMOVE => onDrag(mousePoint(lp)),
        WM_LBUTTONUP => endDrag(),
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
            relayout();
            changed();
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
        _ = ui.TranslateMessage(&msg);
        _ = ui.DispatchMessageW(&msg);
    }
    closeDocument();
}
