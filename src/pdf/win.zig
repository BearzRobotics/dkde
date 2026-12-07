// SPDX-License-Identifier: GPL-2.0-or-later
//! The standalone Windows PDF viewer: one .exe, no GTK, no installer. The file
//! is read and its pages drawn by the same code as in dkde-pdf (pdf-zig and
//! pdfrender), with pdfrender-zig's canvas in cairo's place; the page column and the zoom
//! steps are layout.zig, as there. Only this window is Windows' own.
//!
//! Pages are drawn on a second thread, which alone touches the open document
//! once it is open; the window shows what is ready and stretches a page drawn
//! at another zoom until the new one comes.
//!
//! Test hooks (environment): DKDE_PDF_SHOT=file.bmp writes the first frame with
//! every visible page drawn, and exits; DKDE_PDF_PAGE=n starts at that page.

const std = @import("std");
const render = @import("pdfrender");
const canvas = @import("canvas");
const ui = @import("winui");
const layout = @import("layout.zig");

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
            const page = w.wanted(app.sizes.len);
            const scale = w.scale;
            ui.ReleaseSRWLockExclusive(&w.lock);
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
        render.renderPage(gpa, app.doc.?, index, cr, s, diag) catch {};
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
        self.* = .{};
    }
};

// ---- the program's state -----------------------------------------------------------------------

const App = struct {
    hwnd: ui.HWND = null,
    doc: ?*render.Document = null,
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
    app.worker.stop();
    if (app.column) |*c| c.deinit(gpa);
    app.column = null;
    gpa.free(app.sizes);
    app.sizes = &.{};
    if (app.doc) |d| d.close();
    app.doc = null;
    app.name_len = 0;
}

fn complain(text: [*:0]const u16) void {
    // A message would wait for a click that a screenshot run cannot give.
    if (app.shot_len > 0) ui.ExitProcess(2);
    _ = ui.MessageBoxW(app.hwnd, text, ui.lit("PDF Viewer"), 0x30); // MB_ICONWARNING
}

/// Opens the file at `path` in place of the one shown, which stays if this fails.
fn openFile(path: [*:0]const u16) void {
    const bytes = readFile(path, render.max_file_bytes) catch |e| return complain(switch (e) {
        error.TooBig => ui.lit("The file is too large to open."),
        error.OutOfMemory => ui.lit("There is not enough memory to open the file."),
        error.Unreadable => ui.lit("The file cannot be read."),
    });
    defer gpa.free(bytes);
    const doc = render.Document.openFromMemory(gpa, bytes) catch |e| return complain(switch (e) {
        error.PasswordRequired => ui.lit("The file needs a password. This version cannot open such files yet."),
        error.Unsupported => ui.lit("The file is encrypted in a way this program cannot read."),
        error.OutOfMemory => ui.lit("There is not enough memory to open the file."),
        else => ui.lit("The file is not a PDF, or is too damaged to read."),
    });
    const count = doc.pageCount();
    const sizes = if (count == 0) null else gpa.alloc(layout.Size, count) catch null;
    if (sizes == null) {
        doc.close();
        return complain(ui.lit("The file has no pages that can be shown."));
    }
    for (sizes.?, 0..) |*s, i| {
        const p = render.pageSize(doc, i);
        s.* = if (p) |q| layout.usableSize(q.w, q.h) else layout.usableSize(0, 0);
    }

    closeDocument();
    app.doc = doc;
    app.sizes = sizes.?;
    var n: usize = 0;
    var start: usize = 0;
    while (path[n] != 0) : (n += 1) if (path[n] == '\\' or path[n] == '/') {
        start = n + 1;
    };
    app.name_len = ui.wtext.fromWide(&app.name, path[start..n]).len;
    app.scroll_x = 0;
    app.scroll_y = 0;
    app.fit = .width;
    relayout();
    if (!app.worker.start()) complain(ui.lit("The pages cannot be drawn: no thread could be started."));
    changed();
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
    var buf: [400]u8 = undefined;
    const text = if (app.doc == null) "PDF Viewer" else std.fmt.bufPrint(&buf, "{s}  \u{2013}  page {d} of {d}  \u{2013}  {d:.0}%", .{ app.name[0..app.name_len], currentPage() + 1, app.sizes.len, app.zoom * 100 }) catch "PDF Viewer";
    _ = ui.setWindowText(app.hwnd, text);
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
        cmd.exit => _ = ui.DestroyWindow(app.hwnd),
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

// ---- painting ----------------------------------------------------------------------------------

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
    if (ctrl) return command(switch (vk) {
        'O' => cmd.open,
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
            relayout();
            changed();
        },
        ui.WM_KEYDOWN => onKey(wp),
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
    items.add(file, 0, ui.lit(""));
    items.add(file, cmd.exit, ui.lit("E&xit"));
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
    _ = ui.RegisterClassExW(&.{ .lpfnWndProc = &mainProc, .hInstance = inst, .hCursor = ui.LoadCursorW(null, 32512), .lpszClassName = ui.lit("DkdePdf") });
    var work: ui.RECT = .{ .right = 1280, .bottom = 720 };
    _ = ui.SystemParametersInfoW(0x30, 0, &work, 0);
    const w = @min(1100, work.right - work.left - 20);
    const h = work.bottom - work.top - 20;
    const x = work.left + @divTrunc(work.right - work.left - w, 2);
    const hwnd = ui.CreateWindowExW(0, ui.lit("DkdePdf"), ui.lit("PDF Viewer"), ui.WS_OVERLAPPEDWINDOW | ui.WS_VSCROLL | ui.WS_HSCROLL, x, work.top + 10, w, h, null, null, inst, null);
    if (hwnd == null) return;
    app.hwnd = hwnd;
    const dpi = ui.GetDpiForWindow(hwnd);
    if (dpi > 0) app.dpi = @floatFromInt(dpi);
    _ = ui.SetMenu(hwnd, buildMenu());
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
        _ = ui.TranslateMessage(&msg);
        _ = ui.DispatchMessageW(&msg);
    }
    closeDocument();
}
