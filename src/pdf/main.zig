// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-pdf: a PDF viewer and annotator on pdf-zig (SPEC.md 5.6, ai/DKDE-SPEC.md 20.1).
//!
//! Pages are drawn one column, rendered on demand and cached. You can zoom,
//! search (matches are highlighted), select text with the mouse and copy it,
//! follow the document's bookmarks and add your own, highlight, underline and
//! strike out text, put notes on a page, and fill in form fields.
//! Documents reopen where they were left; recent ones are listed in File and
//! on the start page of an empty tab. Scanned pages can be made searchable
//! with OCR when OCRmyPDF is installed (ocr.zig).
//!
//! Everything you add is written into the PDF as standard annotations,
//! bookmarks and field values, as a new revision at the end of the file, so
//! other PDF programs show it and the original content is never rewritten.
//! Edits can be undone until the file is saved.

const std = @import("std");
const cli = @import("cli");
const cairo = @import("cairo1");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");
const pdf = @import("pdf");

const layout_mod = @import("layout.zig");
const textsel = @import("textsel.zig");
const ocr = @import("ocr.zig");
const places = @import("places.zig");
const render = @import("pdfrender");
const isolate = @import("isolate.zig");
const book_mod = @import("book.zig");
const BookView = @import("bookview.zig").BookView;
const fonts = @import("fonts.zig");
const organise = @import("organise.zig");
const pageops = @import("pageops.zig");
const stamp_mod = @import("stamp.zig");
const stampdialog = @import("stampdialog.zig");
const session_mod = @import("session.zig");
const signatures = @import("signatures.zig");
const Session = session_mod.Session;

/// Matches a search keeps; more would only grow memory (R5-PDF-008).
const max_search_matches = 10_000;

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

const gap = 12.0;
const margin = 16.0;
const cache_size = 6;

const Fit = places.Fit;

/// The most documents listed under Open Recent and on the start page.
const recent_shown = 12;

/// The printer and options chosen last, for the next print in this session.
var print_settings: ?*gtk.PrintSettings = null;

/// One occurrence of the searched text: a byte range in the page's layout text.
const Match = struct { page: usize, start: u32, end: u32 };

/// A thumbnail asked for: its page and size, and the drawing area to redraw (a reference is held).
const ThumbWant = struct { page: usize, width: c_int, height: c_int, area: *gtk.Widget };

/// One page or thumbnail drawn by the page helper on a thread of its own, so a slow or hung
/// page never freezes the window (R5-PDF-001). It owns its surface and context until it finishes.
const RenderJob = struct {
    job: common.background.Job = .{ .work = work, .finish = finish },
    owner: *DocView,
    /// The document as it was; the session keeps it alive until `unpin`.
    doc: *render.Document,
    generation: u32,
    epoch: u32,
    index: usize,
    scale: f64,
    ratio: f64,
    surface: ?*cairo.Surface,
    cr: *cairo.Context,
    diag: render.Diag,
    kind: Kind,
    /// Set (window thread) to end the draw soon.
    cancel: std.atomic.Value(bool) = .init(false),
    outcome: isolate.Helper.Outcome = .failed,

    const PageKey = struct { zoom: f64, dpr: f64 };
    const Kind = union(enum) { page: PageKey, thumb: struct { area: *gtk.Widget } };

    fn work(job: *common.background.Job) void {
        const self: *RenderJob = @fieldParentPtr("job", job);
        self.outcome = isolate.renderPageJob(self.doc, self.index, self.cr, self.scale, &self.diag, &self.cancel);
        if (self.surface) |sf| sf.flush();
    }

    fn finish(job: *common.background.Job) void {
        const self: *RenderJob = @fieldParentPtr("job", job);
        defer self.destroy();
        // The tab is closing: nothing of it may be touched.
        if (job.abandoned) return;
        const view = self.owner;
        view.render_job = null;
        if (view.session) |s| s.unpin();
        view.renderDone(self);
    }

    fn destroy(self: *RenderJob) void {
        const gpa = std.heap.c_allocator;
        self.cr.destroy();
        if (self.surface) |sf| sf.destroy();
        self.diag.deinit();
        switch (self.kind) {
            .thumb => |t| t.area.as(gobject.Object).unref(),
            .page => {},
        }
        gpa.destroy(self);
    }
};

/// Find over the whole document, with each page laid out by the page helper (R5-PDF-002) on a thread of its
/// own: a page that hangs the helper costs its 30 s deadline on that thread, not a frozen window. It owns
/// everything it touches; the window reads the result in `finish`.
const SearchJob = struct {
    job: common.background.Job = .{ .work = work, .finish = finish },
    owner: *DocView,
    /// The document as it was (pinned until `finish`).
    doc: *render.Document,
    generation: u32,
    needle: []u8,
    pages: usize,
    /// Set (window thread) to end the search soon.
    cancel: std.atomic.Value(bool) = .init(false),
    /// Set (window thread) when the result is no longer wanted.
    stale: bool = false,
    matches: std.ArrayList(Match) = .empty,
    /// The layouts of the first pages with a match, which the window would otherwise lay out itself to
    /// scroll to and mark the match.
    kept: std.ArrayList(Kept) = .empty,
    /// Pages the helper could not lay out.
    failed: usize = 0,

    const Kept = struct { page: usize, layout: pdf.text.Layout };
    const keep_layouts = 8;
    /// This many pages in a row the helper cannot lay out: it is not going to, and the search ends.
    const give_up_after = 3;

    fn work(job: *common.background.Job) void {
        const self: *SearchJob = @fieldParentPtr("job", job);
        const gpa = std.heap.c_allocator;
        var found: std.ArrayList([2]u32) = .empty;
        defer found.deinit(gpa);
        var in_a_row: usize = 0;
        var page: usize = 0;
        var retries: usize = 0;
        while (page < self.pages) {
            if (self.cancel.load(.acquire) or self.matches.items.len >= max_search_matches) break;
            const answer = isolate.shared().pageText(gpa, self.doc, page, &self.cancel);
            switch (answer.outcome) {
                // A cancel ends the search; the window thread taking the helper for a moment does not.
                .aborted => {
                    if (self.cancel.load(.acquire) or retries >= 100) break;
                    retries += 1;
                    glib.usleep(20_000);
                    continue;
                },
                .failed => {
                    self.failed += 1;
                    in_a_row += 1;
                    if (in_a_row >= give_up_after) break;
                },
                .drawn => in_a_row = 0,
            }
            retries = 0;
            page += 1;
            var lay = answer.layout orelse continue;
            found.clearRetainingCapacity();
            lay.find(gpa, self.needle, &found) catch {
                lay.deinit(gpa);
                continue;
            };
            for (found.items) |r| {
                if (self.matches.items.len >= max_search_matches) break;
                self.matches.append(gpa, .{ .page = page - 1, .start = r[0], .end = r[1] }) catch {};
            }
            if (found.items.len > 0 and self.kept.items.len < keep_layouts) {
                self.kept.append(gpa, .{ .page = page - 1, .layout = lay }) catch lay.deinit(gpa);
            } else lay.deinit(gpa);
        }
    }

    fn finish(job: *common.background.Job) void {
        const self: *SearchJob = @fieldParentPtr("job", job);
        defer self.destroy();
        // The tab is closing: nothing of it may be touched.
        if (job.abandoned) return;
        const view = self.owner;
        if (view.search_job == self) view.search_job = null;
        const s = view.session orelse return;
        s.unpin();
        if (self.stale or self.generation != s.generation) return view.updateStatus();
        view.searchDone(self, s);
    }

    fn destroy(self: *SearchJob) void {
        const gpa = std.heap.c_allocator;
        for (self.kept.items) |*k| k.layout.deinit(gpa);
        self.kept.deinit(gpa);
        self.matches.deinit(gpa);
        gpa.free(self.needle);
        gpa.destroy(self);
    }
};

/// The scan for pages without text that OCR begins with, each page laid out by the page helper on a thread of
/// its own (R5-PDF-002). `OcrJob` owns it; a tab letting go of the OCR waits for it (`OcrJob.detach`).
const ScanJob = struct {
    job: common.background.Job = .{ .work = work, .finish = finish },
    owner: *OcrJob,
    doc: *render.Document,
    total: usize,
    cancel: std.atomic.Value(bool) = .init(false),
    /// Pages with too little text, in order.
    scanned: std.ArrayList(usize) = .empty,
    /// The scan was cut short (a page the helper could not lay out three times in a row, or a cancel).
    incomplete: bool = false,

    fn work(job: *common.background.Job) void {
        const self: *ScanJob = @fieldParentPtr("job", job);
        const gpa = std.heap.c_allocator;
        var in_a_row: usize = 0;
        var retries: usize = 0;
        var page: usize = 0;
        while (page < self.total) {
            if (self.cancel.load(.acquire)) return;
            var answer = isolate.shared().pageText(gpa, self.doc, page, &self.cancel);
            var amount: usize = 0;
            switch (answer.outcome) {
                .aborted => {
                    if (self.cancel.load(.acquire) or retries >= 100) return;
                    retries += 1;
                    glib.usleep(20_000);
                    continue;
                },
                // A page that cannot be laid out counts as having no text, as before.
                .failed => {
                    in_a_row += 1;
                    if (in_a_row >= SearchJob.give_up_after) {
                        self.incomplete = true;
                        return;
                    }
                },
                .drawn => in_a_row = 0,
            }
            retries = 0;
            if (answer.layout) |*lay| {
                amount = Session.countInk(lay.text);
                lay.deinit(gpa);
            }
            if (amount < ocr.scanned_below) self.scanned.append(gpa, page) catch {};
            page += 1;
        }
    }

    fn finish(job: *common.background.Job) void {
        const self: *ScanJob = @fieldParentPtr("job", job);
        defer self.destroy();
        // The tab let go: `OcrJob.detach` frees the rest.
        if (job.abandoned) return;
        const ocr_job = self.owner;
        ocr_job.scan = null;
        const v = ocr_job.viewer orelse return ocr_job.finish();
        if (v.session) |s| s.unpin();
        for (self.scanned.items) |p| ocr_job.scanned.append(ocr_job.gpa, p) catch {};
        v.ocrScanned(ocr_job);
    }

    fn destroy(self: *ScanJob) void {
        const gpa = std.heap.c_allocator;
        self.scanned.deinit(gpa);
        gpa.destroy(self);
    }
};

/// The program's allocator, for what is freed when a widget goes, which may be after the tab (and
/// the window) it came from: the tab's own copy of it is then gone.
var app_allocator: std.mem.Allocator = std.heap.c_allocator;

/// A popover over the page column (a menu, choices, or a field being typed in): it is a child of
/// the page area, so it must be unparented before the area goes.
const Popup = struct {
    /// Null once the tab is gone with the window: nothing of it may be touched then.
    viewer: ?*DocView,
    /// One reference is ours.
    pop: *gtk.Popover,
    closed_handler: c_ulong = 0,
    idle: c_uint = 0,
    field: ?*DocView.FieldEdit = null,
};

const CacheEntry = struct { page: usize = std.math.maxInt(usize), zoom: f64 = 0, surface: ?*cairo.Surface = null, generation: u32 = 0, dpr: f64 = 1 };

/// A bookmark row of the sidebar.
const Row = struct { item: pdf.outline.Item, depth: usize, expanded: bool };

const Action = enum {
    copy,
    highlight,
    underline,
    strikeout,
    add_note,
    add_text_box,
    edit_note,
    delete_annotation,
    add_bookmark_here,
    pick_choice,
    reset_field,
};

/// What a menu button or a dialog needs to remember.
const Act = struct {
    viewer: *DocView,
    action: Action,
    page: usize = 0,
    x: f64 = 0,
    y: f64 = 0,
    num: u32 = 0,
    /// Field name and chosen value, for `pick_choice`.
    text: ?[:0]u8 = null,
    /// The box size, for `add_text_box`.
    w: f64 = 0,
    h: f64 = 0,
};

/// What a drag on the page does.
const Tool = enum { select, ink, text_box };

/// A pixel count from a number that came from a file: NaN is 0, and the rest stays within a quarter of a c_int.
fn pixels(v: f64) c_int {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(std.math.clamp(v, -5.0e8, 5.0e8));
}

test "pixels of absurd numbers" {
    try std.testing.expectEqual(@as(c_int, 0), pixels(std.math.nan(f64)));
    try std.testing.expectEqual(@as(c_int, 500_000_000), pixels(1e300));
    try std.testing.expectEqual(@as(c_int, -500_000_000), pixels(-std.math.inf(f64)));
    try std.testing.expectEqual(@as(c_int, 12), pixels(12.9));
}

/// How many bytes of `text`, at most `max`, end on a whole UTF-8 character.
fn utf8Prefix(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var n = max;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return n;
}

const DocView = struct {
    allocator: std.mem.Allocator,
    host: *Window,
    // Shared with the window: the toolbar and status line show the active tab.
    window: *gtk.ApplicationWindow,
    scroller: *gtk.ScrolledWindow,
    area: *gtk.DrawingArea,
    page_spin: *gtk.SpinButton,
    page_total: *gtk.Label,
    zoom_label: *gtk.Label,
    search: *gtk.SearchEntry,
    status: *gtk.Label,
    /// The start page (recent documents) of an empty tab, or the document.
    stack: *gtk.Stack,
    /// The notebook's page: the window's one toolbar, while this tab shows, above `stack`. This keeps
    /// the tabs above the toolbar that acts on them.
    page: *gtk.Box,
    start_list: *gtk.ListBox,
    /// The page to scroll to once the view has its full height (a document
    /// opened where it was left, before the window is laid out).
    pending_page: ?usize = null,
    /// Text recognition running for this tab.
    ocr_job: ?*OcrJob = null,
    /// How the file was when it was read or last saved here: to see whether
    /// something else changed it before it is written over.
    disk: ?common.fsio.Stamp = null,
    /// The signatures being looked at, away from the window.
    sig_check: ?*signatures.Check = null,
    paned: *gtk.Paned,
    sidebar: *gtk.Box,
    sidebar_list: *gtk.ListBox,
    /// Pages and Bookmarks in the sidebar.
    side_stack: *gtk.Stack,
    thumbs: *gtk.ListView,
    /// One (empty) string per page: the model of the thumbnail list.
    thumb_model: *gtk.StringList,
    thumb_sel: *gtk.SingleSelection,
    /// Drawn thumbnails by page, dropped when the document changes.
    thumb_cache: std.AutoHashMapUnmanaged(usize, *cairo.Surface) = .empty,
    /// Set while the selection follows scrolling, so it does not scroll back.
    thumb_syncing: bool = false,

    tool: Tool = .select,
    /// The pointer is over a link (the cursor is a hand).
    over_link: bool = false,
    /// The pending `onResizeIdle`, or 0.
    resize_idle: c_uint = 0,
    /// The pending `rebuildIdle`, or 0.
    rebuild_idle: c_uint = 0,
    /// The colour of new ink and text boxes.
    pen_color: [3]f64 = .{ 0.85, 0.1, 0.1 },
    /// The stroke being drawn (page points), on `ink_page`.
    ink: std.ArrayList(pdf.display.Point) = .empty,
    ink_page: usize = 0,
    inking: bool = false,
    /// The text box being dragged out: its corners in page points.
    box_page: ?usize = null,
    box_a: Point = .{ .x = 0, .y = 0 },
    box_b: Point = .{ .x = 0, .y = 0 },
    diag: render.Diag,

    session: ?*Session = null,
    /// The reader, when the tab holds an ebook; there is no `session` then.
    book: ?*BookView = null,
    path: ?[:0]u8 = null,
    pages: usize = 0,
    page_points: []layout_mod.Size = &.{},
    /// The note/field dialog that is open, closed with the tab (R5-PDF-004).
    text_dialog: ?*TextDialog = null,
    layout: ?layout_mod.Layout = null,
    zoom: f64 = 1.0,
    fit: Fit = .width,
    /// The view turned clockwise by this many quarter turns (the file is not changed).
    rotation: u2 = 0,
    /// One column or two pages side by side.
    mode: layout_mod.Mode = .{},
    cache: [cache_size]CacheEntry = @splat(.{}),
    next_slot: usize = 0,
    /// The page or thumbnail being drawn by the helper away from the window: one at a time.
    render_job: ?*RenderJob = null,
    /// The search under way, laid out by the page helper away from the window.
    search_job: ?*SearchJob = null,
    /// Bumped when `cache` / `thumb_cache` are dropped: a draw begun before is stale.
    page_epoch: u32 = 0,
    thumb_epoch: u32 = 0,
    /// The popovers over the page column that are open or just closed.
    popups: std.ArrayList(*Popup) = .empty,
    /// Thumbnails asked for while another draw ran, newest last.
    thumb_wanted: std.ArrayList(ThumbWant) = .empty,

    needle: ?[:0]u8 = null,
    matches: std.ArrayList(Match) = .empty,
    match_index: usize = 0,

    // Selection: a byte range of one page's text. `anchor` is where the drag began.
    sel_page: ?usize = null,
    sel_start: u32 = 0,
    sel_end: u32 = 0,
    anchor: u32 = 0,
    /// The drag has reached text, so `anchor` is set (a drag that began on a
    /// picture selects nothing until it does).
    anchored: bool = false,
    dragging: bool = false,
    drag_x: f64 = 0,
    drag_y: f64 = 0,
    drag_moved: bool = false,

    // Bookmarks and form fields, read from the document and reread after every edit.
    outline_arena: ?std.heap.ArenaAllocator = null,
    rows: std.ArrayList(Row) = .empty,
    expanded: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Items whose open state the user has changed: the document's own default no longer applies.
    expanded_touched: std.AutoHashMapUnmanaged(u32, void) = .empty,
    field_arena: ?std.heap.ArenaAllocator = null,
    fields: []pdf.form.Field = &.{},
    fields_generation: u32 = std.math.maxInt(u32),
    show_fields: bool = true,

    author: [:0]const u8,

    fn create(allocator: std.mem.Allocator, host: *Window) !*DocView {
        const self = try allocator.create(DocView);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .host = host,
            .window = host.window,
            .scroller = gtk.ScrolledWindow.new(),
            .area = gtk.DrawingArea.new(),
            .page_spin = host.page_spin,
            .page_total = host.page_total,
            .zoom_label = host.zoom_label,
            .search = host.search,
            .status = host.status,
            .stack = gtk.Stack.new(),
            .page = gtk.Box.new(.vertical, 0),
            .start_list = gtk.ListBox.new(),
            .paned = gtk.Paned.new(.horizontal),
            .sidebar = gtk.Box.new(.vertical, 0),
            .sidebar_list = gtk.ListBox.new(),
            .side_stack = gtk.Stack.new(),
            .thumbs = undefined,
            .thumb_model = gtk.StringList.new(null),
            .thumb_sel = undefined,
            .diag = render.Diag.init(allocator),
            .author = std.mem.span(glib.getRealName()),
        };
        // The page column.
        self.area.as(gtk.Widget).setHalign(.fill);
        self.area.as(gtk.Widget).setFocusable(1);
        self.area.setDrawFunc(onDraw, self, null);
        self.scroller.setChild(self.area.as(gtk.Widget));
        // The area is the whole document. Left on, "scroll to focus" jumps to its
        // top when a click gives it the keyboard.
        if (self.scroller.getChild()) |child| if (gobject.ext.cast(gtk.Viewport, child)) |viewport| viewport.setScrollToFocus(0);
        self.scroller.as(gtk.Widget).setVexpand(1);
        self.scroller.as(gtk.Widget).setHexpand(1);
        self.scroller.as(gtk.Widget).addCssClass("dkde-pdf-scroller");
        _ = gtk.Adjustment.signals.value_changed.connect(self.scroller.getVadjustment(), *DocView, &onScrolled, self, .{});
        _ = gtk.Adjustment.signals.changed.connect(self.scroller.getVadjustment(), *DocView, &onVadjChanged, self, .{});
        _ = gtk.DrawingArea.signals.resize.connect(self.area, *DocView, &onResize, self, .{});

        const zoom_keys = gtk.EventControllerScroll.new(.{ .vertical = true });
        _ = gtk.EventControllerScroll.signals.scroll.connect(zoom_keys, *DocView, &onScrollEvent, self, .{});
        self.area.as(gtk.Widget).addController(zoom_keys.as(gtk.EventController));

        const drag = gtk.GestureDrag.new();
        drag.as(gtk.GestureSingle).setButton(1);
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *DocView, &onDragBegin, self, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *DocView, &onDragUpdate, self, .{});
        _ = gtk.GestureDrag.signals.drag_end.connect(drag, *DocView, &onDragEnd, self, .{});
        self.area.as(gtk.Widget).addController(drag.as(gtk.EventController));
        const motion = gtk.EventControllerMotion.new();
        _ = gtk.EventControllerMotion.signals.motion.connect(motion, *DocView, &onPointerMotion, self, .{});
        self.area.as(gtk.Widget).addController(motion.as(gtk.EventController));
        const multi = gtk.GestureClick.new();
        multi.as(gtk.GestureSingle).setButton(1);
        _ = gtk.GestureClick.signals.released.connect(multi, *DocView, &onMultiClick, self, .{});
        self.area.as(gtk.Widget).addController(multi.as(gtk.EventController));
        const right = gtk.GestureClick.new();
        right.as(gtk.GestureSingle).setButton(3);
        _ = gtk.GestureClick.signals.pressed.connect(right, *DocView, &onRightClick, self, .{});
        self.area.as(gtk.Widget).addController(right.as(gtk.EventController));

        // The bookmarks sidebar.
        const side_scroller = gtk.ScrolledWindow.new();
        side_scroller.setChild(self.sidebar_list.as(gtk.Widget));
        side_scroller.as(gtk.Widget).setVexpand(1);
        self.sidebar_list.setSelectionMode(.single);
        _ = gtk.ListBox.signals.row_activated.connect(self.sidebar_list, *DocView, &onRowActivated, self, .{});
        const side_buttons = gtk.Box.new(.horizontal, 4);
        common.widgets.margins(side_buttons.as(gtk.Widget), 4);
        const add_bm = gtk.Button.newWithLabel(common.tr("Add"));
        add_bm.as(gtk.Widget).setTooltipText(common.tr("Bookmark the page you are looking at"));
        const remove_bm = gtk.Button.newWithLabel(common.tr("Remove"));
        remove_bm.as(gtk.Widget).setTooltipText(common.tr("Remove the selected bookmark"));
        _ = gtk.Button.signals.clicked.connect(add_bm, *DocView, &onAddBookmarkClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(remove_bm, *DocView, &onRemoveBookmarkClicked, self, .{});
        side_buttons.append(add_bm.as(gtk.Widget));
        side_buttons.append(remove_bm.as(gtk.Widget));
        const bookmarks = gtk.Box.new(.vertical, 0);
        bookmarks.append(side_scroller.as(gtk.Widget));
        bookmarks.append(side_buttons.as(gtk.Widget));

        // Page thumbnails: drawn when their row comes into view, then cached.
        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, *DocView, &onThumbSetup, self, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, *DocView, &onThumbBind, self, .{});
        // The selection model takes over a reference to the list; the view keeps one too.
        self.thumb_sel = gtk.SingleSelection.new(@ptrCast(self.thumb_model.as(gobject.Object).ref()));
        self.thumb_sel.setAutoselect(0);
        self.thumbs = gtk.ListView.new(@ptrCast(self.thumb_sel.as(gobject.Object).ref()), factory.as(gtk.ListItemFactory));
        self.thumbs.as(gtk.Widget).addCssClass("dkde-pdf-thumbs");
        _ = gtk.SelectionModel.signals.selection_changed.connect(self.thumb_sel.as(gtk.SelectionModel), *DocView, &onThumbPicked, self, .{});
        const thumb_scroller = gtk.ScrolledWindow.new();
        thumb_scroller.setChild(self.thumbs.as(gtk.Widget));
        thumb_scroller.setPolicy(.never, .automatic);
        thumb_scroller.as(gtk.Widget).setVexpand(1);

        _ = self.side_stack.addTitled(thumb_scroller.as(gtk.Widget), "pages", common.tr("Pages"));
        _ = self.side_stack.addTitled(bookmarks.as(gtk.Widget), "bookmarks", common.tr("Bookmarks"));
        self.side_stack.as(gtk.Widget).setVexpand(1);
        const switcher = gtk.StackSwitcher.new();
        switcher.setStack(self.side_stack);
        switcher.as(gtk.Widget).setHalign(.center);
        switcher.as(gtk.Widget).setMarginTop(6);
        switcher.as(gtk.Widget).setMarginBottom(4);
        self.sidebar.append(switcher.as(gtk.Widget));
        self.sidebar.append(self.side_stack.as(gtk.Widget));
        self.sidebar.as(gtk.Widget).setSizeRequest(230, -1);
        self.sidebar.as(gtk.Widget).setVisible(0);

        self.paned.setStartChild(self.sidebar.as(gtk.Widget));
        self.paned.setEndChild(self.scroller.as(gtk.Widget));
        self.paned.setShrinkStartChild(0);
        self.paned.setResizeStartChild(0);
        self.paned.as(gtk.Widget).setVexpand(1);

        // The start page: the documents opened lately, as in Evince.
        const heading = gtk.Label.new(common.tr("Recent Documents"));
        heading.setXalign(0);
        heading.as(gtk.Widget).addCssClass("title-3");
        self.start_list.setSelectionMode(.none);
        self.start_list.as(gtk.Widget).addCssClass("boxed-list");
        self.start_list.as(gtk.Widget).addCssClass("dkde-pdf-recent");
        _ = gtk.ListBox.signals.row_activated.connect(self.start_list, *DocView, &onRecentRow, self, .{});
        const hint = gtk.Label.new(common.tr("Open a PDF or an ebook with File \u{203a} Open (Ctrl+O), or drop one on this window."));
        hint.setWrap(1);
        hint.setXalign(0);
        hint.as(gtk.Widget).addCssClass("dim-label");
        const column = gtk.Box.new(.vertical, 12);
        column.as(gtk.Widget).setSizeRequest(460, -1);
        column.as(gtk.Widget).setHalign(.center);
        column.as(gtk.Widget).setMarginTop(32);
        column.as(gtk.Widget).setMarginBottom(32);
        column.append(heading.as(gtk.Widget));
        column.append(self.start_list.as(gtk.Widget));
        column.append(hint.as(gtk.Widget));
        const start = gtk.ScrolledWindow.new();
        start.setPolicy(.never, .automatic);
        start.setChild(column.as(gtk.Widget));
        _ = self.stack.addNamed(start.as(gtk.Widget), "start");
        _ = self.stack.addNamed(self.paned.as(gtk.Widget), "doc");
        self.stack.as(gtk.Widget).setVexpand(1);
        self.fillStart();

        return self;
    }

    /// The widget the notebook shows for this tab.
    fn widget(self: *DocView) *gtk.Widget {
        return self.page.as(gtk.Widget);
    }

    /// A tab with neither a PDF nor a book.
    fn isEmpty(self: *const DocView) bool {
        return self.session == null and self.book == null;
    }

    /// The panel F9 shows and hides.
    fn sidePanel(self: *DocView) *gtk.Widget {
        return if (self.book) |b| b.sidebar else self.sidebar.as(gtk.Widget);
    }

    /// Lists the window's recent documents on the start page.
    fn fillStart(self: *DocView) void {
        self.start_list.removeAll();
        const recent = self.host.recent.items;
        self.start_list.as(gtk.Widget).setVisible(@intFromBool(recent.len > 0));
        for (recent) |path| {
            const icon = gtk.Image.newFromIconName(if (std.ascii.endsWithIgnoreCase(path, ".pdf")) "application-pdf" else "x-office-document");
            icon.setPixelSize(32);
            // The base name ends where the path does, at its 0.
            const base = std.fs.path.basename(path);
            const name = gtk.Label.new(path[path.len - base.len ..].ptr);
            name.setXalign(0);
            name.setEllipsize(.middle);
            // The folder, with the home folder shortened to "~".
            var buf: [600]u8 = undefined;
            const dir = std.fs.path.dirname(path) orelse "/";
            const home = std.mem.span(glib.getHomeDir());
            const shown = if (home.len > 1 and std.mem.startsWith(u8, dir, home) and (dir.len == home.len or dir[home.len] == '/'))
                std.fmt.bufPrintSentinel(&buf, "~{s}", .{dir[home.len..]}, 0) catch ""
            else
                std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch "";
            const where = gtk.Label.new(shown.ptr);
            where.setXalign(0);
            where.setEllipsize(.middle);
            where.as(gtk.Widget).addCssClass("dim-label");
            const texts = gtk.Box.new(.vertical, 2);
            texts.as(gtk.Widget).setHexpand(1);
            texts.append(name.as(gtk.Widget));
            texts.append(where.as(gtk.Widget));
            const row = gtk.Box.new(.horizontal, 10);
            row.as(gtk.Widget).setMarginTop(6);
            row.as(gtk.Widget).setMarginBottom(6);
            row.as(gtk.Widget).setMarginStart(8);
            row.as(gtk.Widget).setMarginEnd(8);
            row.append(icon.as(gtk.Widget));
            row.append(texts.as(gtk.Widget));
            row.as(gtk.Widget).setTooltipText(path.ptr);
            self.start_list.append(row.as(gtk.Widget));
        }
    }

    fn onRecentRow(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *DocView) callconv(.c) void {
        const i: usize = @intCast(@max(0, row.getIndex()));
        const recent = self.host.recent.items;
        if (i >= recent.len) return;
        // Opening may refill this list, or close this tab when the file is
        // open in another one: use only copies after it.
        const gpa = self.allocator;
        const host = self.host;
        const path = gpa.dupeSentinel(u8, recent[i], 0) catch return;
        defer gpa.free(path);
        host.openFile(path);
    }

    /// Scrolls to the page the document was left at, once the view is tall
    /// enough to reach it.
    fn onVadjChanged(adj: *gtk.Adjustment, self: *DocView) callconv(.c) void {
        const page = self.pending_page orelse return;
        const l = self.layout orelse return;
        if (page >= l.tops.len) {
            self.pending_page = null;
            return;
        }
        const want = l.tops[page] - margin / 2;
        if (adj.getUpper() - adj.getPageSize() + 0.5 < want) return;
        self.pending_page = null;
        adj.setValue(want);
    }

    /// Remembers where this document is being left, for next time.
    fn rememberPlace(self: *DocView) void {
        if (self.book) |b| {
            if (self.path) |path| savePlace(self.allocator, path, b.place());
            return;
        }
        if (self.session == null) return;
        const path = self.path orelse return;
        const page = self.pending_page orelse self.currentPage();
        savePlace(self.allocator, path, .{ .page = page, .fit = self.fit, .zoom = self.zoom });
    }

    /// Goes back to where `path` was left last time, if it was opened before.
    fn restorePlace(self: *DocView, path: []const u8) void {
        const place = loadPlace(self.allocator, path) orelse return;
        if (place.page >= self.pages) return;
        self.fit = place.fit;
        if (place.fit == .custom) self.zoom = place.zoom;
        self.relayout();
        if (place.page == 0) return;
        self.pending_page = place.page;
        onVadjChanged(self.scroller.getVadjustment(), self);
    }

    fn isActive(self: *const DocView) bool {
        const a = self.host.active() orelse return false;
        return a == self;
    }

    fn isDirty(self: *const DocView) bool {
        const s = self.session orelse return false;
        return s.dirty();
    }

    /// Frees everything the tab owns (its widgets go with the notebook page).
    fn deinit(self: *DocView) void {
        // The dialog holds this viewer: it goes first (its destroy handler clears the field).
        if (self.text_dialog) |td| td.dialog.destroy();
        // Not touching their widgets (the window may be going): they just forget this tab.
        for (self.popups.items) |pu| pu.viewer = null;
        self.popups.deinit(self.allocator);
        if (self.resize_idle != 0) _ = glib.Source.remove(self.resize_idle);
        self.resize_idle = 0;
        if (self.rebuild_idle != 0) _ = glib.Source.remove(self.rebuild_idle);
        self.rebuild_idle = 0;
        self.closeDocument();
        if (self.path) |p| self.allocator.free(p);
        if (self.needle) |n| self.allocator.free(n);
        self.matches.deinit(self.allocator);
        self.ink.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.expanded.deinit(self.allocator);
        self.expanded_touched.deinit(self.allocator);
        if (self.outline_arena) |*a| a.deinit();
        if (self.field_arena) |*a| a.deinit();
        self.dropThumbs();
        self.thumb_wanted.deinit(self.allocator);
        self.thumb_cache.deinit(self.allocator);
        self.thumb_model.as(gobject.Object).unref();
        // The list view holds its own reference; this is the one `SingleSelection.new` gave (R6-PDF-006).
        self.thumb_sel.as(gobject.Object).unref();
        self.diag.deinit();
        self.allocator.destroy(self);
    }

    /// Puts this tab's page count, zoom and title in the shared toolbar.
    fn syncToolbar(self: *DocView) void {
        if (self.book) |b| {
            b.sync();
            return self.updateTitle();
        }
        self.host.syncing = true;
        self.page_spin.setRange(1, @floatFromInt(@max(1, self.pages)));
        self.page_spin.setValue(@floatFromInt(self.currentPage() + 1));
        self.host.syncing = false;
        var buf: [32]u8 = undefined;
        self.page_total.setText(std.fmt.bufPrintSentinel(&buf, "/ {d}", .{self.pages}, 0) catch "");
        var zb: [16]u8 = undefined;
        self.zoom_label.setText(std.fmt.bufPrintSentinel(&zb, "{d:.0}%", .{self.zoom * 100}, 0) catch "");
        self.updateTitle();
        self.updateStatus();
    }

    // ---- documents ------------------------------------------------------------------------------

    /// Frees the document. Its place is remembered first by the callers that
    /// still have a laid-out view (`rememberPlace`); at teardown it is gone.
    fn closeDocument(self: *DocView) void {
        self.pending_page = null;
        if (self.sig_check) |c| {
            self.sig_check = null;
            c.job.abandoned = true;
            c.job.finishNow();
        }
        if (self.ocr_job) |job| {
            self.ocr_job = null;
            job.detach();
        }
        // A search under way holds the document too.
        if (self.search_job) |sj| {
            self.search_job = null;
            sj.cancel.store(true, .release);
            sj.job.abandoned = true;
            sj.job.finishNow();
        }
        // Ends the draw under way (it holds the document) before the session goes.
        if (self.render_job) |rj| {
            self.render_job = null;
            rj.cancel.store(true, .release);
            rj.job.abandoned = true;
            rj.job.finishNow();
        }
        self.dropCache();
        self.dropThumbs();
        if (self.layout) |*l| l.deinit(self.allocator);
        self.layout = null;
        if (self.session) |s| s.close();
        self.session = null;
        if (self.book) |b| {
            self.book = null;
            b.deinit();
        }
        self.allocator.free(self.page_points);
        self.page_points = &.{};
        self.pages = 0;
        self.dropMatches();
        self.clearSelection();
        self.fields = &.{};
        self.fields_generation = std.math.maxInt(u32);
        self.rows.clearRetainingCapacity();
    }

    /// Takes the reader out of the tab before another document goes in it. Not
    /// part of `closeDocument`, which also runs when the widgets are gone.
    fn removeBookPage(self: *DocView) void {
        const b = self.book orelse return;
        self.stack.setVisibleChildName("start");
        self.stack.remove(b.widget());
    }

    fn dropCache(self: *DocView) void {
        self.page_epoch +%= 1;
        for (&self.cache) |*e| {
            if (e.surface) |s| s.destroy();
            e.* = .{};
        }
    }

    const OpenResult = enum { opened, failed, password };

    fn reload(self: *DocView) void {
        const path = self.path orelse return;
        const copy = self.allocator.dupeSentinel(u8, path, 0) catch return;
        defer self.allocator.free(copy);
        _ = self.openPath(copy, null);
    }

    /// Reading the file again drops what is not saved, past any Undo: ask first.
    fn askReload(self: *DocView) void {
        if (!self.isDirty()) return self.reload();
        const ask = self.allocator.create(Window.CloseAsk) catch return;
        ask.* = .{ .window = self.host, .doc = self };
        common.dialogs.choose(self.window.as(gtk.Window), common.tr("Reload and discard the changes?"), common.tr("Your annotations, bookmarks, form entries and recognised text are not saved. Reading the file again loses them, and Undo cannot bring them back."), &.{ "Cancel", "Reload and Discard" }, 0, Window.CloseAsk, onReloadChoice, ask);
    }

    fn onReloadChoice(ask: *Window.CloseAsk, choice: c_int) void {
        const owner = ask.window;
        const doc = ask.doc;
        owner.allocator.destroy(ask);
        // The tab may have gone while the question was open.
        if (choice == 1 and owner.indexOf(doc) != null) doc.reload();
    }

    pub fn openPath(self: *DocView, path: [:0]const u8, password: ?[:0]const u8) OpenResult {
        if (isBook(path)) return self.openBook(path);
        const session = Session.open(self.allocator, path, if (password) |p| p else "") catch |e| {
            const title = common.tr("Cannot open the file");
            switch (e) {
                error.PasswordRequired => {
                    self.askPassword(path);
                    return .password;
                },
                error.FileUnreadable => common.dialogs.showError(self.window.as(gtk.Window), title, common.tr("The file cannot be read.")),
                error.NotPdf => common.dialogs.showError(self.window.as(gtk.Window), title, common.tr("This is not a PDF document, or it is damaged.")),
                error.Unsupported => common.dialogs.showError(self.window.as(gtk.Window), title, common.tr("This document uses encryption that is not supported.")),
                else => common.dialogs.showError(self.window.as(gtk.Window), title, common.tr("Out of memory.")),
            }
            return .failed;
        };
        // Made before anything of the old document goes: if it fails, the tab still holds the old file
        // and its own path (a session of one file under the path of another would save over it).
        const owned = self.allocator.dupeSentinel(u8, path, 0) catch {
            session.close();
            return .failed;
        };
        self.rememberPlace();
        self.removeBookPage();
        self.closePopups();
        self.closeDocument();
        self.session = session;
        const count = session.pageCount();
        const points = self.allocator.alloc(layout_mod.Size, count) catch {
            // The session is installed but would have no page table: close it again.
            self.closeDocument();
            self.allocator.free(owned);
            return .failed;
        };
        self.pages = count;
        self.page_points = points;
        for (0..count) |i| {
            const size = render.pageSize(session.doc, i);
            self.page_points[i] = if (size) |sz| layout_mod.usableSize(sz.w, sz.h) else .{ .w = 612, .h = 792 };
        }
        if (self.path) |old| self.allocator.free(old);
        self.path = owned;
        self.disk = common.fsio.stamp(owned);

        self.stack.setVisibleChildName("doc");
        self.fit = .width;
        self.relayout();
        self.scroller.getVadjustment().setValue(0);
        self.restorePlace(owned);
        self.host.noteRecent(owned);
        if (self.isActive()) self.syncToolbar() else self.updateTitle();
        self.rebuildSidebar();
        self.resetThumbs();
        // A document with bookmarks opens with them showing, as before.
        if (self.rows.items.len > 0) {
            self.side_stack.setVisibleChildName("bookmarks");
            self.sidebar.as(gtk.Widget).setVisible(1);
        } else self.side_stack.setVisibleChildName("pages");
        if (!session.canEdit()) self.status.setText(common.tr("This file cannot be edited in place (it is encrypted or was damaged); you can still read it."));
        // Dev aid: run a search at once, for screenshots.
        if (glib.getenv("DKDE_DEBUG_SEARCH")) |t| self.runSearch(std.mem.span(t));
        return .opened;
    }

    /// Whether the file starts as an ebook or a comic archive does.
    fn isBook(path: []const u8) bool {
        var head: [1024]u8 = undefined;
        const io = common.fsio.io();
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
        defer file.close(io);
        const n = file.readPositionalAll(io, &head, 0) catch return false;
        return book_mod.looksLike(head[0..n]);
    }

    fn openBook(self: *DocView, path: [:0]const u8) OpenResult {
        const parent = self.window.as(gtk.Window);
        const title = common.tr("Cannot open the file");
        const bytes = (common.fsio.readFile(self.allocator, path, book_mod.max_file) catch null) orelse {
            common.dialogs.showError(parent, title, common.tr("The file cannot be read, or it is too large."));
            return .failed;
        };
        defer self.allocator.free(bytes);
        const book = book_mod.Book.open(self.allocator, bytes) catch |e| {
            common.dialogs.showError(parent, title, switch (e) {
                error.Unsupported, error.UnsupportedVersion => common.tr("This book is protected (DRM), or is a kind of ebook that is not supported."),
                error.LimitExceeded => common.tr("This book is too large to open."),
                error.OutOfMemory => common.tr("Out of memory."),
                else => common.tr("This is not an ebook, or it is damaged."),
            });
            return .failed;
        };
        const owned = self.allocator.dupeSentinel(u8, path, 0) catch {
            book.close();
            return .failed;
        };
        const view = BookView.create(self.allocator, .{
            .context = self,
            .openUri = bookOpensUri,
            .isActive = bookIsActive,
            .page_spin = self.page_spin,
            .page_total = self.page_total,
            .zoom_label = self.zoom_label,
            .status = self.status,
            .clipboard_of = self.window.as(gtk.Widget),
            .syncing = &self.host.syncing,
            .night = &self.host.night,
        }, book) catch {
            self.allocator.free(owned);
            book.close();
            return .failed;
        };
        self.rememberPlace();
        self.removeBookPage();
        self.closePopups();
        self.closeDocument();
        if (self.path) |old| self.allocator.free(old);
        self.path = owned;
        self.disk = common.fsio.stamp(owned);
        self.book = view;
        _ = self.stack.addNamed(view.widget(), "book");
        self.stack.setVisibleChildName("book");
        if (loadPlace(self.allocator, owned)) |place| view.restore(place);
        self.host.noteRecent(owned);
        if (self.isActive()) self.syncToolbar() else self.updateTitle();
        view.focus();
        // Dev aid: run a search at once, for screenshots.
        if (glib.getenv("DKDE_DEBUG_SEARCH")) |t| view.find(std.mem.span(t));
        return .opened;
    }

    fn bookOpensUri(context: *anyopaque, uri: []const u8) void {
        const self: *DocView = @ptrCast(@alignCast(context));
        self.askToOpen(uri);
    }

    fn bookIsActive(context: *anyopaque) bool {
        const self: *DocView = @ptrCast(@alignCast(context));
        return self.isActive();
    }

    fn updateTitle(self: *DocView) void {
        self.host.refreshTitles(self);
    }

    /// Writes the file where it came from. Returns false when it could not.
    fn save(self: *DocView) bool {
        const s = self.session orelse return false;
        const path = self.path orelse return false;
        return self.saveTo(path, s);
    }

    fn saveTo(self: *DocView, path: []const u8, s: *Session) bool {
        const parent = self.window.as(gtk.Window);
        const title = common.tr("Cannot save the file");
        // A link is followed: the file it leads to is the one written.
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        const real = common.fsio.linkTarget(path, &link_buf);
        if (!self.host.mayWrite(self, real)) return false;
        // Another program may have written the file since it was read here.
        const same_file = if (self.path) |own| std.mem.eql(u8, own, path) else false;
        if (same_file) if (self.disk) |was| if (common.fsio.stamp(real)) |now| if (!was.eql(now)) {
            common.dialogs.showError(parent, title, common.tr("The file has changed on disk since it was opened here. Saving would replace the newer version. Use Save As to keep both, or reload the file and make the changes again."));
            return false;
        };
        common.fsio.saveDocument(real, s.bytes()) catch |err| {
            var buf: [200]u8 = undefined;
            const msg = std.fmt.bufPrintSentinel(&buf, "{s}", .{@errorName(err)}, 0) catch "";
            common.dialogs.showError(parent, title, msg);
            return false;
        };
        self.disk = common.fsio.stamp(real);
        self.host.wrote(self, real);
        s.markSaved();
        self.updateTitle();
        self.status.setText(common.tr("Saved."));
        return true;
    }

    // ---- password ----------------------------------------------------------------------------------

    const Ask = struct { viewer: *DocView, dialog: *gtk.Window, entry: *gtk.PasswordEntry, path: [:0]u8 };

    fn askPassword(self: *DocView, path: [:0]const u8) void {
        // Out of memory: no dialog (nothing is made before this).
        const ask = self.allocator.create(Ask) catch return;
        const path_copy = self.allocator.dupeSentinel(u8, path, 0) catch return self.allocator.destroy(ask);
        const dialog = gtk.Window.new();
        dialog.setTitle(common.tr("Password required"));
        dialog.setTransientFor(self.window.as(gtk.Window));
        dialog.setModal(1);
        common.dialogs.closeOnEscape(dialog);
        dialog.setDefaultSize(340, -1);
        dialog.as(gtk.Widget).addCssClass("dkde");
        const box = gtk.Box.new(.vertical, 8);
        common.widgets.margins(box.as(gtk.Widget), 16);
        dialog.setChild(box.as(gtk.Widget));
        const label = gtk.Label.new(common.tr("This document is protected. Enter its password."));
        label.setWrap(1);
        label.setXalign(0);
        box.append(label.as(gtk.Widget));
        const entry = gtk.PasswordEntry.new();
        entry.setShowPeekIcon(1);
        box.append(entry.as(gtk.Widget));
        const row = gtk.Box.new(.horizontal, 8);
        row.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
        const ok = gtk.Button.newWithLabel(common.tr("Open"));
        ok.as(gtk.Widget).addCssClass("suggested-action");
        row.append(cancel.as(gtk.Widget));
        row.append(ok.as(gtk.Widget));
        box.append(row.as(gtk.Widget));

        ask.* = .{ .viewer = self, .dialog = dialog, .entry = entry, .path = path_copy };
        _ = gtk.Button.signals.clicked.connect(cancel, *Ask, &onAskCancel, ask, .{});
        _ = gtk.Button.signals.clicked.connect(ok, *Ask, &onAskOk, ask, .{});
        _ = gtk.PasswordEntry.signals.activate.connect(entry, *Ask, &onAskActivate, ask, .{});
        _ = gtk.Widget.signals.destroy.connect(dialog, *Ask, &onAskDestroy, ask, .{});
        dialog.present();
    }

    fn onAskCancel(_: *gtk.Button, ask: *Ask) callconv(.c) void {
        ask.dialog.destroy();
    }

    fn onAskDestroy(_: *gtk.Window, ask: *Ask) callconv(.c) void {
        // The window may be going, and the viewer with it: not its allocator.
        app_allocator.free(ask.path);
        app_allocator.destroy(ask);
    }

    fn submitPassword(ask: *Ask) void {
        const viewer = ask.viewer;
        // `ask` is freed by the dialog's destroy handler below: nothing after that may read it.
        const allocator = viewer.allocator;
        const password = allocator.dupeSentinel(u8, std.mem.span(ask.entry.as(gtk.Editable).getText()), 0) catch return;
        defer {
            // Do not leave the password lying around in freed memory.
            @memset(password, 0);
            allocator.free(password);
        }
        const path = viewer.allocator.dupeSentinel(u8, ask.path, 0) catch return;
        defer viewer.allocator.free(path);
        ask.dialog.destroy();
        _ = viewer.openPath(path, password);
    }

    fn onAskOk(_: *gtk.Button, ask: *Ask) callconv(.c) void {
        submitPassword(ask);
    }

    fn onAskActivate(_: *gtk.PasswordEntry, ask: *Ask) callconv(.c) void {
        submitPassword(ask);
    }

    // ---- layout and zoom -------------------------------------------------------------------------

    fn scale(self: *const DocView) f64 {
        return self.zoom * 96.0 / 72.0;
    }

    fn relayout(self: *DocView) void {
        if (self.pages == 0) return;
        const avail_w = @as(f64, @floatFromInt(self.scroller.as(gtk.Widget).getWidth())) - 2 * margin - 16;
        const avail_h = @as(f64, @floatFromInt(self.scroller.as(gtk.Widget).getHeight())) - 2 * margin;
        const first = self.viewSize(0);
        // Two pages side by side share the width.
        const fit_w = if (self.mode.dual) (avail_w - gap) / 2 else avail_w;
        switch (self.fit) {
            .width => if (avail_w > 50) {
                self.zoom = layout_mod.fitWidth(first.w, fit_w);
            },
            .page => if (avail_w > 50 and avail_h > 50) {
                self.zoom = layout_mod.fitPage(first.w, first.h, fit_w, avail_h);
            },
            .custom => {},
        }
        self.dropCache();
        if (self.layout) |*l| l.deinit(self.allocator);
        const sizes = self.allocator.alloc(layout_mod.Size, self.pages) catch return;
        defer self.allocator.free(sizes);
        for (sizes, 0..) |*sz, i| sz.* = self.viewSize(i);
        self.layout = layout_mod.computeMode(self.allocator, sizes, self.scale(), gap, margin, self.mode) catch null;
        if (self.layout) |l| {
            // A long document of tall pages at a high zoom is more than a c_int holds.
            const limit: f64 = 1.0e9;
            self.area.setContentWidth(@intFromFloat(std.math.clamp(l.max_width + 2 * margin, 0, limit)));
            self.area.setContentHeight(@intFromFloat(std.math.clamp(l.total_height, 0, limit)));
        }
        if (self.isActive()) {
            var buf: [16]u8 = undefined;
            self.zoom_label.setText(std.fmt.bufPrintSentinel(&buf, "{d:.0}%", .{self.zoom * 100}, 0) catch "");
        }
        self.area.as(gtk.Widget).queueDraw();
    }

    /// The area has a new size. The layout is redone after GTK has finished
    /// allocating: a content size set while it is still allocating is not
    /// taken up, which left the scrollbar shorter than the document and its
    /// last pages out of reach.
    fn onResize(_: *gtk.DrawingArea, _: c_int, _: c_int, self: *DocView) callconv(.c) void {
        if (self.fit != .custom and self.resize_idle == 0) self.resize_idle = glib.idleAdd(onResizeIdle, self);
    }

    fn onResizeIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *DocView = @ptrCast(@alignCast(data.?));
        self.resize_idle = 0;
        if (self.fit != .custom) self.relayoutKeepingPlace();
        return 0;
    }

    /// Lays out again (the zoom follows the width) and keeps the page at the
    /// top of the view there, at the same point of it: resizing, maximising
    /// or leaving full screen does not lose the place.
    fn relayoutKeepingPlace(self: *DocView) void {
        const before = self.layout orelse return self.relayout();
        if (self.pages == 0) return self.relayout();
        const top = self.viewTop();
        const page = layout_mod.pageAt(before, top);
        const frac = (top - before.tops[page]) / @max(1.0, before.sizes[page].h);
        self.relayout();
        const after = self.layout orelse return;
        self.scroller.getVadjustment().setValue(after.tops[page] + frac * after.sizes[page].h);
    }

    fn setZoom(self: *DocView, zoom: f64) void {
        if (self.book) |b| return b.setZoom(zoom);
        // Keep the page that is at the top of the view there.
        const page = self.currentPage();
        self.fit = .custom;
        self.zoom = std.math.clamp(zoom, 0.1, 8.0);
        self.relayout();
        self.scrollToPage(page);
    }

    fn onScrollEvent(ctrl: *gtk.EventControllerScroll, _: f64, dy: f64, self: *DocView) callconv(.c) c_int {
        if (!ctrl.as(gtk.EventController).getCurrentEventState().control_mask) return 0;
        self.setZoom(layout_mod.stepZoom(self.zoom, dy < 0));
        return 1;
    }

    // ---- pages ------------------------------------------------------------------------------------

    fn viewTop(self: *const DocView) f64 {
        return self.scroller.getVadjustment().getValue();
    }

    fn currentPage(self: *const DocView) usize {
        const l = self.layout orelse return 0;
        const h = self.scroller.getVadjustment().getPageSize();
        return layout_mod.pageAt(l, self.viewTop() + h / 3);
    }

    fn scrollToPage(self: *DocView, page: usize) void {
        const l = self.layout orelse return;
        if (page >= l.tops.len) return;
        self.scroller.getVadjustment().setValue(l.tops[page] - margin / 2);
    }

    /// Scrolls so that the point (`x`, `y`) of page `page`, in page points from its top left, is near the top.
    fn scrollToPoint(self: *DocView, page: usize, y: f64) void {
        const l = self.layout orelse return;
        if (page >= l.tops.len) return;
        self.scroller.getVadjustment().setValue(self.toView(page, 0, y).y - margin);
    }

    fn gotoPageNumber(self: *DocView, number: c_int) void {
        if (self.book) |b| return b.gotoPageNumber(number);
        if (self.host.syncing) return;
        const page: usize = @intCast(@max(1, number));
        self.scrollToPage(page - 1);
    }

    // ---- thumbnails ---------------------------------------------------------------------------------------

    const thumb_width = 120;

    fn dropThumbs(self: *DocView) void {
        self.thumb_epoch +%= 1;
        var it = self.thumb_cache.valueIterator();
        while (it.next()) |sf| sf.*.destroy();
        self.thumb_cache.clearRetainingCapacity();
        for (self.thumb_wanted.items) |w| w.area.as(gobject.Object).unref();
        self.thumb_wanted.clearRetainingCapacity();
    }

    /// One row per page, all drawn again (after opening a file or an edit).
    fn resetThumbs(self: *DocView) void {
        self.dropThumbs();
        const n_old = self.thumb_model.as(gio.ListModel).getNItems();
        const blanks = self.allocator.alloc(?[*:0]const u8, self.pages + 1) catch return;
        defer self.allocator.free(blanks);
        @memset(blanks[0..self.pages], "");
        blanks[self.pages] = null;
        self.thumb_syncing = true;
        self.thumb_model.splice(0, n_old, @ptrCast(blanks.ptr));
        self.thumb_syncing = false;
        self.followThumbs();
    }

    /// Selects the thumbnail of the page in view, and keeps it visible.
    fn followThumbs(self: *DocView) void {
        if (self.pages == 0) return;
        const page: c_uint = @intCast(self.currentPage());
        if (self.thumb_sel.getSelected() == page) return;
        self.thumb_syncing = true;
        self.thumb_sel.setSelected(page);
        self.thumb_syncing = false;
        if (self.sidebar.as(gtk.Widget).getVisible() != 0) self.thumbs.scrollTo(page, .{}, null);
    }

    fn onThumbPicked(sel: *gtk.SelectionModel, _: c_uint, _: c_uint, self: *DocView) callconv(.c) void {
        if (self.thumb_syncing) return;
        const pos = @as(*gtk.SingleSelection, @ptrCast(sel)).getSelected();
        if (pos == gtk.INVALID_LIST_POSITION or pos >= self.pages) return;
        self.scrollToPage(pos);
    }

    fn onThumbSetup(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *DocView) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const box = gtk.Box.new(.vertical, 2);
        box.as(gtk.Widget).setMarginTop(6);
        box.as(gtk.Widget).setMarginBottom(6);
        const area = gtk.DrawingArea.new();
        area.as(gtk.Widget).setHalign(.center);
        area.setDrawFunc(onThumbDraw, self, null);
        const label = gtk.Label.new(null);
        label.as(gtk.Widget).addCssClass("dim-label");
        box.append(area.as(gtk.Widget));
        box.append(label.as(gtk.Widget));
        item.setChild(box.as(gtk.Widget));
    }

    fn onThumbBind(_: *gtk.SignalListItemFactory, item_obj: *gobject.Object, self: *DocView) callconv(.c) void {
        const item: *gtk.ListItem = @ptrCast(item_obj);
        const page: usize = item.getPosition();
        if (page >= self.page_points.len) return;
        const box = item.getChild() orelse return;
        const area: *gtk.DrawingArea = @ptrCast(box.getFirstChild() orelse return);
        const label: *gtk.Label = @ptrCast(area.as(gtk.Widget).getNextSibling() orelse return);
        const size = self.page_points[page];
        area.setContentWidth(thumb_width);
        area.setContentHeight(@intFromFloat(@max(1, thumb_width * size.h / @max(size.w, 1))));
        area.as(gobject.Object).setData("dkde-page", @ptrFromInt(page + 1));
        area.as(gtk.Widget).queueDraw();
        var buf: [16]u8 = undefined;
        label.setText(std.fmt.bufPrintSentinel(&buf, "{d}", .{page + 1}, 0) catch "");
    }

    fn onThumbDraw(area: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, height: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *DocView = @ptrCast(@alignCast(data.?));
        const tag = @intFromPtr(area.as(gobject.Object).getData("dkde-page") orelse return);
        const page = tag - 1;
        const w: f64 = @floatFromInt(width);
        const h: f64 = @floatFromInt(height);
        if (self.thumbSurface(area, page, width, height)) |sf| {
            cr.setSourceSurface(sf, 0, 0);
            cr.paint();
        } else {
            cr.setSourceRgb(1, 1, 1);
            cr.rectangle(0, 0, w, h);
            cr.fill();
        }
        // A thin frame, as in the page column.
        cr.setSourceRgba(0, 0, 0, 0.25);
        cr.setLineWidth(1);
        cr.rectangle(0.5, 0.5, w - 1, h - 1);
        cr.stroke();
    }

    /// The thumbnail of `page` if it is drawn. If not, it is asked for (drawn by the helper away from
    /// the window, R5-PDF-001) and `area` is redrawn when it is there.
    fn thumbSurface(self: *DocView, area: *gtk.DrawingArea, page: usize, width: c_int, height: c_int) ?*cairo.Surface {
        if (self.thumb_cache.get(page)) |sf| return sf;
        if (self.session == null or page >= self.page_points.len or width <= 0 or height <= 0) return null;
        for (self.thumb_wanted.items) |w| if (w.page == page and w.width == width and w.height == height) return null;
        // Few at a time: the ones in view are the newest.
        if (self.thumb_wanted.items.len >= 24) {
            self.thumb_wanted.items[0].area.as(gobject.Object).unref();
            _ = self.thumb_wanted.orderedRemove(0);
        }
        const aw = area.as(gtk.Widget);
        self.thumb_wanted.append(self.allocator, .{ .page = page, .width = width, .height = height, .area = aw }) catch return null;
        _ = aw.as(gobject.Object).ref();
        // Pages first: the page column starts the next draw, and hands over to the thumbnails.
        self.area.as(gtk.Widget).queueDraw();
        return null;
    }

    /// Starts the draw of the newest wanted thumbnail, when the helper is not drawing a page.
    fn startThumb(self: *DocView) void {
        if (self.render_job != null) return;
        const s = self.session orelse return;
        while (self.thumb_wanted.pop()) |w| {
            if (self.thumb_cache.contains(w.page) or w.page >= self.page_points.len) {
                w.area.as(gobject.Object).unref();
                continue;
            }
            // Keep memory bounded on very long documents: start over past 400.
            if (self.thumb_cache.count() > 400) self.dropThumbs();
            const sf = cairo.Surface.imageCreate(.argb32, w.width, w.height);
            const cr = cairo.Context.create(sf);
            cr.setSourceRgb(1, 1, 1);
            cr.paint();
            const scale_ = @as(f64, @floatFromInt(w.width)) / @max(self.page_points[w.page].w, 1);
            // The job takes over the reference the list of wanted ones held.
            if (!self.beginRender(s, sf, cr, w.page, scale_, .{ .thumb = .{ .area = w.area } }, 1)) w.area.as(gobject.Object).unref();
            return;
        }
    }

    /// Hands a drawing to the background. Takes `sf` and `cr`. False when none could be started.
    fn beginRender(self: *DocView, s: *Session, sf: *cairo.Surface, cr: *cairo.Context, index: usize, scale_: f64, kind: RenderJob.Kind, ratio: f64) bool {
        const gpa = std.heap.c_allocator;
        const rj = gpa.create(RenderJob) catch {
            cr.destroy();
            sf.destroy();
            return false;
        };
        rj.* = .{
            .owner = self,
            .doc = s.pin(),
            .generation = s.generation,
            .epoch = switch (kind) {
                .page => self.page_epoch,
                .thumb => self.thumb_epoch,
            },
            .index = index,
            .scale = scale_,
            .ratio = ratio,
            .surface = sf,
            .cr = cr,
            .diag = render.Diag.init(gpa),
            .kind = kind,
        };
        self.render_job = rj;
        _ = rj.job.start(0);
        return true;
    }

    /// A background draw has ended (window thread). `rj` is freed by the caller.
    fn renderDone(self: *DocView, rj: *RenderJob) void {
        const s = self.session orelse return;
        const fresh = rj.generation == s.generation and rj.outcome != .aborted;
        switch (rj.kind) {
            .page => |p| if (fresh and rj.epoch == self.page_epoch) self.cachePage(s, rj, p),
            .thumb => |t| if (fresh and rj.epoch == self.thumb_epoch) {
                if (rj.surface) |sf| {
                    if (self.thumb_cache.put(self.allocator, rj.index, sf)) {
                        rj.surface = null;
                    } else |_| {}
                }
                t.area.queueDraw();
            },
        }
        self.area.as(gtk.Widget).queueDraw();
    }

    fn cachePage(self: *DocView, s: *Session, rj: *RenderJob, p: RenderJob.PageKey) void {
        const index = rj.index;
        const surface = rj.surface.?;
        surface.setDeviceScale(rj.ratio, rj.ratio);
        // The blank page stays cached on purpose: drawing it again at once would hang the same way.
        if (rj.outcome == .failed) {
            var buf: [96]u8 = undefined;
            self.status.setText(std.fmt.bufPrintSentinel(&buf, "Page {d} could not be drawn.", .{index + 1}, 0) catch "");
        } else if (rj.diag.incomplete) {
            var buf: [96]u8 = undefined;
            self.status.setText(std.fmt.bufPrintSentinel(&buf, "Page {d}: part of this page cannot be shown.", .{index + 1}, 0) catch "");
        }
        const slot = &self.cache[self.next_slot];
        self.next_slot = (self.next_slot + 1) % cache_size;
        if (slot.surface) |old| old.destroy();
        slot.* = .{ .page = index, .zoom = p.zoom, .surface = surface, .generation = s.generation, .dpr = p.dpr };
        rj.surface = null;
    }

    fn onScrolled(_: *gtk.Adjustment, self: *DocView) callconv(.c) void {
        if (self.isActive()) {
            self.host.syncing = true;
            self.page_spin.setValue(@floatFromInt(self.currentPage() + 1));
            self.host.syncing = false;
        }
        self.followThumbs();
        self.area.as(gtk.Widget).queueDraw();
    }

    fn updateStatus(self: *DocView) void {
        var buf: [160]u8 = undefined;
        if (self.search_job != null) {
            self.status.setText(common.tr("Searching\u{2026}"));
        } else if (self.needle != null) {
            self.status.setText(std.fmt.bufPrintSentinel(&buf, "{d} match(es)", .{self.matches.items.len}, 0) catch "");
        } else self.status.setText("");
    }

    /// Where page `index` is drawn: its left edge in the area.
    fn pageLeft(self: *const DocView, index: usize) f64 {
        const l = self.layout orelse return 0;
        return self.columnLeft() + l.xs[index];
    }

    /// The left edge of the page column (centred in the view).
    fn columnLeft(self: *const DocView) f64 {
        const l = self.layout orelse return 0;
        const w: f64 = @floatFromInt(self.area.as(gtk.Widget).getWidth());
        return @max(0, (w - l.max_width) / 2);
    }

    // ---- rotation: page points (as in the file) and the view --------------------------------------

    /// The page's size as shown: width and height swap for a quarter turn.
    fn viewSize(self: *const DocView, page: usize) layout_mod.Size {
        const p = self.page_points[page];
        return if (self.rotation % 2 == 1) .{ .w = p.h, .h = p.w } else p;
    }

    const Point = struct { x: f64, y: f64 };

    /// A point of page `page` (in page points from its top left) to the area.
    fn toView(self: *const DocView, page: usize, px: f64, py: f64) Point {
        const l = self.layout orelse return .{ .x = 0, .y = 0 };
        const p = self.page_points[page];
        const v: Point = switch (self.rotation) {
            0 => .{ .x = px, .y = py },
            1 => .{ .x = p.h - py, .y = px },
            2 => .{ .x = p.w - px, .y = p.h - py },
            3 => .{ .x = py, .y = p.w - px },
        };
        const sc = self.scale();
        return .{ .x = self.pageLeft(page) + v.x * sc, .y = l.tops[page] + v.y * sc };
    }

    /// An area point to page `page`, in page points from its top left.
    fn toPage(self: *const DocView, page: usize, ax: f64, ay: f64) Point {
        const l = self.layout orelse return .{ .x = 0, .y = 0 };
        const p = self.page_points[page];
        const sc = self.scale();
        const vx = (ax - self.pageLeft(page)) / sc;
        const vy = (ay - l.tops[page]) / sc;
        return switch (self.rotation) {
            0 => .{ .x = vx, .y = vy },
            1 => .{ .x = vy, .y = p.h - vx },
            2 => .{ .x = p.w - vx, .y = p.h - vy },
            3 => .{ .x = p.w - vy, .y = vx },
        };
    }

    /// Turns `cr` (origin at the page's top left in the view, in pixels) so
    /// that drawing in unrotated page pixels lands where `toView` puts it.
    fn rotateContext(self: *const DocView, cr: *cairo.Context, page: usize) void {
        const p = self.page_points[page];
        const sc = self.scale();
        switch (self.rotation) {
            0 => {},
            1 => {
                cr.translate(p.h * sc, 0);
                cr.rotate(std.math.pi / 2.0);
            },
            2 => {
                cr.translate(p.w * sc, p.h * sc);
                cr.rotate(std.math.pi);
            },
            3 => {
                cr.translate(0, p.w * sc);
                cr.rotate(-std.math.pi / 2.0);
            },
        }
    }

    /// Picks what a drag on the page does; the menu's check marks follow.
    fn setTool(self: *DocView, tool: Tool) void {
        self.tool = tool;
        self.inking = false;
        self.box_page = null;
        self.clearSelection();
        common.menubar.setChecked(self.window, "tool-ink", tool == .ink);
        common.menubar.setChecked(self.window, "tool-text", tool == .text_box);
        self.over_link = false;
        self.area.as(gtk.Widget).setTooltipText(null);
        self.area.as(gtk.Widget).setCursorFromName(if (tool == .select) null else "crosshair");
        self.status.setText(switch (tool) {
            .select => "",
            .ink => common.tr("Drawing: drag on the page. Escape stops."),
            .text_box => common.tr("Text box: drag out a box, or click. Escape stops."),
        });
        self.area.as(gtk.Widget).queueDraw();
    }

    fn choosePenColor(self: *DocView) void {
        const c = self.pen_color;
        const rgba: gdk.RGBA = .{ .f_red = @floatCast(c[0]), .f_green = @floatCast(c[1]), .f_blue = @floatCast(c[2]), .f_alpha = 1 };
        common.colorpicker.show(.{ .parent = self.window.as(gtk.Window), .title = common.tr("Annotation colour"), .initial = rgba }, DocView, onPenColor, self);
    }

    fn onPenColor(self: *DocView, chosen: ?gdk.RGBA) void {
        const c = chosen orelse return;
        self.pen_color = .{ c.f_red, c.f_green, c.f_blue };
    }

    fn rotate(self: *DocView, clockwise: bool) void {
        const page = self.currentPage();
        self.rotation +%= if (clockwise) 1 else 3;
        self.relayout();
        self.scrollToPage(page);
        self.area.as(gtk.Widget).queueDraw();
    }

    fn setMode(self: *DocView, mode: layout_mod.Mode) void {
        const page = self.currentPage();
        self.mode = mode;
        common.menubar.setChecked(self.window, "toggle-dual", mode.dual);
        common.menubar.setChecked(self.window, "toggle-cover", mode.cover);
        self.relayout();
        self.scrollToPage(page);
        self.area.as(gtk.Widget).queueDraw();
    }

    // ---- drawing -------------------------------------------------------------------------------------

    /// The drawn page, or null: then it is being drawn by the helper away from the window (R5-PDF-001)
    /// and the area is redrawn when it is there.
    fn cached(self: *DocView, index: usize) ?*cairo.Surface {
        const s = self.session orelse return null;
        // On a scaled screen (2x, 3x) the page is drawn with that many pixels per
        // point of layout, or its text would be a soft picture stretched up.
        const dpr: f64 = @floatFromInt(@max(1, self.area.as(gtk.Widget).getScaleFactor()));
        for (self.cache) |e| if (e.page == index and e.zoom == self.zoom and e.generation == s.generation and e.dpr == dpr) return e.surface;
        if (self.render_job != null) return null;
        const l = self.layout orelse return null;
        const size = l.sizes[index];
        // Fewer pixels than the screen's when the page is too large for them.
        const ratio = isolate.fittingRatio(size.w, size.h, dpr);
        const surface = cairo.Surface.imageCreate(.argb32, @intFromFloat(size.w * ratio), @intFromFloat(size.h * ratio));
        const cr = cairo.Context.create(surface);
        cr.setSourceRgb(1, 1, 1);
        cr.paint();
        // In the matrix, which the helper is given; a device scale is not.
        cr.scale(ratio, ratio);
        self.rotateContext(cr, index);
        _ = self.beginRender(s, surface, cr, index, self.scale(), .{ .page = .{ .zoom = self.zoom, .dpr = dpr } }, ratio);
        return null;
    }

    fn onDraw(_: *gtk.DrawingArea, cr: *cairo.Context, width: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
        const self: *DocView = @ptrCast(@alignCast(data.?));
        const l = self.layout orelse return;
        const adj = self.scroller.getVadjustment();
        const range = layout_mod.visibleRange(l, adj.getValue() - 50, adj.getValue() + adj.getPageSize() + 50);
        _ = width;
        for (range[0]..@min(range[1], l.tops.len)) |i| {
            const size = l.sizes[i];
            const x = self.pageLeft(i);
            const y = l.tops[i];
            // A soft shadow, then the page.
            cr.setSourceRgba(0, 0, 0, 0.25);
            cr.rectangle(x + 2, y + 2, size.w, size.h);
            cr.fill();
            const surface = self.cached(i) orelse {
                // Being drawn: a blank page meanwhile.
                cr.setSourceRgb(1, 1, 1);
                cr.rectangle(x, y, size.w, size.h);
                cr.fill();
                continue;
            };
            cr.setSourceSurface(surface, x, y);
            cr.paint();
            if (self.host.night) {
                // Night mode: white paper becomes black, black ink white.
                cr.save();
                cr.setOperator(.difference);
                cr.setSourceRgb(1, 1, 1);
                cr.rectangle(x, y, size.w, size.h);
                cr.fill();
                cr.restore();
            }
            // Overlays are drawn in page pixels, turned with the page.
            cr.save();
            cr.translate(x, y);
            self.rotateContext(cr, i);
            self.drawOverlays(cr, i, 0, 0);
            cr.restore();
        }
        // The helper is free for thumbnails when every page in view is drawn.
        self.startThumb();
    }

    /// Search matches, the selection and fillable fields, on top of a page.
    fn drawOverlays(self: *DocView, cr: *cairo.Context, page: usize, x: f64, y: f64) void {
        const s = self.session orelse return;
        const sc = self.scale();
        const lay = s.layout(page) catch null;
        var scratch: std.ArrayList(pdf.text.Rect) = .empty;
        defer scratch.deinit(self.allocator);

        if (lay) |ly| {
            for (self.matches.items, 0..) |m, idx| {
                if (m.page != page) continue;
                scratch.clearRetainingCapacity();
                ly.rectsFor(self.allocator, m.start, m.end, &scratch) catch continue;
                const current = idx == self.match_index;
                cr.setSourceRgba(1, if (current) 0.5 else 0.85, 0, if (current) 0.55 else 0.35);
                for (scratch.items) |r| {
                    cr.rectangle(x + r.x0 * sc, y + r.y0 * sc, (r.x1 - r.x0) * sc, (r.y1 - r.y0) * sc);
                    cr.fill();
                }
            }
            if (self.sel_page == page and self.sel_start != self.sel_end) {
                scratch.clearRetainingCapacity();
                ly.rectsFor(self.allocator, self.sel_start, self.sel_end, &scratch) catch {};
                cr.setSourceRgba(0.2, 0.45, 0.95, 0.35);
                for (scratch.items) |r| {
                    cr.rectangle(x + r.x0 * sc, y + r.y0 * sc, (r.x1 - r.x0) * sc, (r.y1 - r.y0) * sc);
                    cr.fill();
                }
            }
        }

        if (self.inking and self.ink_page == page and self.ink.items.len > 0) {
            const c = self.pen_color;
            cr.setSourceRgb(c[0], c[1], c[2]);
            cr.setLineWidth(2 * sc);
            cr.setLineCap(.round);
            cr.setLineJoin(.round);
            for (self.ink.items, 0..) |pt, i| {
                if (i == 0) cr.moveTo(x + pt.x * sc, y + pt.y * sc) else cr.lineTo(x + pt.x * sc, y + pt.y * sc);
            }
            if (self.ink.items.len == 1) cr.lineTo(x + self.ink.items[0].x * sc, y + self.ink.items[0].y * sc);
            cr.stroke();
        }
        if (self.box_page == page) {
            cr.setSourceRgba(self.pen_color[0], self.pen_color[1], self.pen_color[2], 0.8);
            cr.setLineWidth(1);
            const dashes = [_]f64{ 4, 3 };
            cr.setDash(&dashes, dashes.len, 0);
            const bx = @min(self.box_a.x, self.box_b.x) * sc;
            const by = @min(self.box_a.y, self.box_b.y) * sc;
            cr.rectangle(x + bx, y + by, @abs(self.box_b.x - self.box_a.x) * sc, @abs(self.box_b.y - self.box_a.y) * sc);
            cr.stroke();
            cr.setDash(&dashes, 0, 0);
        }

        if (self.show_fields) {
            self.ensureFields();
            const p = pdf.pages.page(&s.doc.doc, s.doc.pages, page) orelse return;
            const base = pdf.interp.baseMatrix(p);
            for (self.fields) |f| {
                if (f.kind == .signature or f.kind == .push_button) continue;
                for (f.widgets) |wd| {
                    if (wd.page != page) continue;
                    const a = base.apply(wd.rect.x0, wd.rect.y0);
                    const b = base.apply(wd.rect.x1, wd.rect.y1);
                    const rx = @min(a.x, b.x) * sc;
                    const ry = @min(a.y, b.y) * sc;
                    const rw = @abs(b.x - a.x) * sc;
                    const rh = @abs(b.y - a.y) * sc;
                    cr.setSourceRgba(0.25, 0.5, 1, if (f.read_only) 0.05 else 0.12);
                    cr.rectangle(x + rx, y + ry, rw, rh);
                    cr.fill();
                    cr.setSourceRgba(0.25, 0.5, 1, 0.5);
                    cr.setLineWidth(1);
                    cr.rectangle(x + rx + 0.5, y + ry + 0.5, rw - 1, rh - 1);
                    cr.stroke();
                }
            }
        }
    }

    /// Rereads the form fields when the file has changed.
    fn ensureFields(self: *DocView) void {
        const s = self.session orelse return;
        if (self.fields_generation == s.generation) return;
        if (self.field_arena) |*a| a.deinit();
        self.field_arena = std.heap.ArenaAllocator.init(self.allocator);
        self.fields = s.fields(self.field_arena.?.allocator()) catch &.{};
        self.fields_generation = s.generation;
    }

    // ---- search ------------------------------------------------------------------------------------

    fn searchFor(self: *DocView, text: []const u8) void {
        if (self.book) |b| return b.find(text);
        if (self.needle) |n| if (std.mem.eql(u8, n, text)) return self.step(true);
        self.runSearch(text);
    }

    fn runSearch(self: *DocView, text: []const u8) void {
        // A search still running is not wanted any more: it is told to stop and waited for (it ends within
        // the helper's 100 ms look at the cancel), so that only one holds the document and the helper.
        self.stopSearch();
        self.matches.clearRetainingCapacity();
        if (self.needle) |n| self.allocator.free(n);
        self.needle = null;
        self.match_index = 0;
        const s = self.session orelse return;
        if (text.len == 0) return self.area.as(gtk.Widget).queueDraw();
        self.needle = self.allocator.dupeSentinel(u8, text, 0) catch return;
        const gpa = std.heap.c_allocator;
        const sj = gpa.create(SearchJob) catch return;
        const copy = gpa.dupe(u8, text) catch {
            gpa.destroy(sj);
            return;
        };
        sj.* = .{ .owner = self, .doc = s.pin(), .generation = s.generation, .needle = copy, .pages = self.pages };
        self.search_job = sj;
        self.status.setText(common.tr("Searching\u{2026}"));
        _ = sj.job.start(0);
    }

    /// Ends the search under way, if any, and drops what it found.
    fn stopSearch(self: *DocView) void {
        const sj = self.search_job orelse return;
        sj.stale = true;
        sj.cancel.store(true, .release);
        // `finish` runs here, unpins the document and clears `search_job`.
        sj.job.finishNow();
    }

    /// The search is done (window thread): `sj` holds what it found, for this version of the file.
    fn searchDone(self: *DocView, sj: *SearchJob, s: *Session) void {
        for (sj.matches.items) |m| self.matches.append(self.allocator, m) catch {};
        for (sj.kept.items) |k| s.adoptLayout(k.page, k.layout);
        if (sj.failed > 0) {
            var buf: [96]u8 = undefined;
            self.status.setText(std.fmt.bufPrintSentinel(&buf, "{d} match(es); {d} page(s) could not be searched", .{ self.matches.items.len, sj.failed }, 0) catch "");
        } else self.updateStatus();
        if (self.matches.items.len > 0) {
            // Start from the first match at or after the current page.
            const here = self.currentPage();
            for (self.matches.items, 0..) |m, i| if (m.page >= here) {
                self.match_index = i;
                break;
            };
            self.showMatch();
            if (sj.failed > 0) {
                var buf: [96]u8 = undefined;
                self.status.setText(std.fmt.bufPrintSentinel(&buf, "Match {d} of {d}; {d} page(s) could not be searched", .{ self.match_index + 1, self.matches.items.len, sj.failed }, 0) catch "");
            }
        } else self.area.as(gtk.Widget).queueDraw();
    }

    fn step(self: *DocView, forward: bool) void {
        if (self.book) |b| return b.step(forward);
        const count = self.matches.items.len;
        if (count == 0) return;
        self.match_index = if (forward) (self.match_index + 1) % count else (self.match_index + count - 1) % count;
        self.showMatch();
    }

    fn showMatch(self: *DocView) void {
        const s = self.session orelse return;
        const m = self.matches.items[self.match_index];
        if (s.layout(m.page)) |lay| {
            var rects: std.ArrayList(pdf.text.Rect) = .empty;
            defer rects.deinit(self.allocator);
            lay.rectsFor(self.allocator, m.start, m.end, &rects) catch {};
            if (rects.items.len > 0) {
                const adj = self.scroller.getVadjustment();
                const r0 = rects.items[0];
                const top = @min(self.toView(m.page, r0.x0, r0.y0).y, self.toView(m.page, r0.x1, r0.y1).y);
                // Only scroll when the match is out of view, and keep some context above it.
                if (top < adj.getValue() or top > adj.getValue() + adj.getPageSize() - 60) adj.setValue(top - adj.getPageSize() / 3);
            }
        } else |_| {}
        var buf: [64]u8 = undefined;
        self.status.setText(std.fmt.bufPrintSentinel(&buf, "Match {d} of {d}", .{ self.match_index + 1, self.matches.items.len }, 0) catch "");
        self.area.as(gtk.Widget).queueDraw();
    }

    // ---- selection and clicks -----------------------------------------------------------------------

    const Spot = struct { page: usize, x: f64, y: f64 };

    /// The page under the area point (`ax`, `ay`) and the point on it in page points.
    fn spotAt(self: *const DocView, ax: f64, ay: f64) ?Spot {
        const l = self.layout orelse return null;
        if (self.pages == 0) return null;
        const page = layout_mod.pageAtPoint(l, ax - self.columnLeft(), ay);
        const pt = self.toPage(page, ax, ay);
        return .{ .page = page, .x = pt.x, .y = pt.y };
    }

    fn clearSelection(self: *DocView) void {
        self.sel_page = null;
        self.sel_start = 0;
        self.sel_end = 0;
        self.dragging = false;
    }

    fn onDragBegin(_: *gtk.GestureDrag, x: f64, y: f64, self: *DocView) callconv(.c) void {
        _ = self.area.as(gtk.Widget).grabFocus();
        self.drag_x = x;
        self.drag_y = y;
        self.drag_moved = false;
        const s = self.session orelse return;
        const spot = self.spotAt(x, y) orelse return;
        switch (self.tool) {
            .select => {},
            .ink => {
                self.inking = true;
                self.ink_page = spot.page;
                self.ink.clearRetainingCapacity();
                self.ink.append(self.allocator, .{ .x = spot.x, .y = spot.y }) catch {};
                return;
            },
            .text_box => {
                self.box_page = spot.page;
                self.box_a = .{ .x = spot.x, .y = spot.y };
                self.box_b = self.box_a;
                return;
            },
        }
        const lay = s.layout(spot.page) catch return;
        self.dragging = true;
        self.sel_page = spot.page;
        self.anchored = false;
        self.sel_start = 0;
        self.sel_end = 0;
        if (!textsel.nearText(lay, spot.x, spot.y)) return;
        const off = lay.offsetAt(spot.x, spot.y) orelse return;
        self.anchored = true;
        self.anchor = off;
        self.sel_start = off;
        self.sel_end = off;
    }

    fn onDragUpdate(_: *gtk.GestureDrag, dx: f64, dy: f64, self: *DocView) callconv(.c) void {
        if (self.inking) {
            const pt = self.toPage(self.ink_page, self.drag_x + dx, self.drag_y + dy);
            const last = self.ink.items[self.ink.items.len - 1];
            // Half a point apart at least: enough for a smooth line, not a flood of points.
            if (@abs(pt.x - last.x) + @abs(pt.y - last.y) < 0.5) return;
            self.ink.append(self.allocator, .{ .x = pt.x, .y = pt.y }) catch {};
            self.area.as(gtk.Widget).queueDraw();
            return;
        }
        if (self.box_page) |page| {
            self.box_b = self.toPage(page, self.drag_x + dx, self.drag_y + dy);
            self.area.as(gtk.Widget).queueDraw();
            return;
        }
        if (!self.dragging) return;
        if (!self.drag_moved and dx * dx + dy * dy < 9) return;
        self.drag_moved = true;
        const s = self.session orelse return;
        const page = self.sel_page orelse return;
        // Stay on the page the drag began on: points beyond it select to its edge.
        const pt = self.toPage(page, self.drag_x + dx, self.drag_y + dy);
        const px = pt.x;
        const py = pt.y;
        const lay = s.layout(page) catch return;
        if (!self.anchored) {
            // Begun on a picture: start where the drag first reaches text.
            if (!textsel.nearText(lay, px, py)) return;
            self.anchor = lay.offsetAt(px, py) orelse return;
            self.anchored = true;
        }
        const off = lay.offsetAt(px, py) orelse return;
        self.sel_start = @min(self.anchor, off);
        self.sel_end = @max(self.anchor, off);
        self.area.as(gtk.Widget).queueDraw();
    }

    fn onDragEnd(_: *gtk.GestureDrag, _: f64, _: f64, self: *DocView) callconv(.c) void {
        if (self.inking) {
            self.inking = false;
            const s = self.session orelse return;
            var date: [20]u8 = undefined;
            const strokes = [_][]const pdf.display.Point{self.ink.items};
            s.addInk(self.ink_page, &strokes, 2, self.meta(&date, "", self.pen_color)) catch |e| return self.editFailed(e);
            self.ink.clearRetainingCapacity();
            self.changed();
            return;
        }
        if (self.box_page) |page| {
            self.box_page = null;
            var x = @min(self.box_a.x, self.box_b.x);
            var y = @min(self.box_a.y, self.box_b.y);
            var w = @abs(self.box_b.x - self.box_a.x);
            var h = @abs(self.box_b.y - self.box_a.y);
            // A click rather than a drag: a box of a usual size there.
            if (w < 8 or h < 8) {
                x = self.box_a.x;
                y = self.box_a.y;
                w = 180;
                h = 40;
            }
            const act = self.allocator.create(Act) catch return;
            act.* = .{ .viewer = self, .action = .add_text_box, .page = page, .x = x, .y = y, .w = w, .h = h };
            self.openTextDialog(act, common.tr("Text box"), "", false);
            self.area.as(gtk.Widget).queueDraw();
            return;
        }
        self.dragging = false;
        if (self.drag_moved) {
            if (self.sel_start != self.sel_end) self.status.setText(common.tr("Selected. Ctrl+C copies, Ctrl+H highlights."));
            return;
        }
        // A click without a drag: it hits a note, a form field, or clears the selection.
        self.clearSelection();
        self.area.as(gtk.Widget).queueDraw();
        const spot = self.spotAt(self.drag_x, self.drag_y) orelse return;
        if (self.hitField(spot)) return;
        if (self.hitAnnotation(spot)) |a| if (a.kind == .note) return self.editNote(spot.page, a.num);
        const s = self.session orelse return;
        if (s.linkAt(spot.page, spot.x, spot.y)) |found| self.followLink(found.target);
    }

    // ---- links -----------------------------------------------------------------------------------------

    /// Shows a hand over a link, and where it goes.
    fn onPointerMotion(_: *gtk.EventControllerMotion, x: f64, y: f64, self: *DocView) callconv(.c) void {
        if (self.tool != .select or self.dragging) return;
        const s = self.session orelse return;
        const found = if (self.spotAt(x, y)) |spot| s.linkAt(spot.page, spot.x, spot.y) else null;
        const over = self.area.as(gtk.Widget);
        if (found) |hit| {
            if (!self.over_link) over.setCursorFromName("pointer");
            self.over_link = true;
            self.setLinkTooltip(hit.target);
        } else if (self.over_link) {
            self.over_link = false;
            over.setCursorFromName(null);
            over.setTooltipText(null);
        }
    }

    fn setLinkTooltip(self: *DocView, target: pdf.link.Target) void {
        var buf: [320]u8 = undefined;
        const text: ?[:0]const u8 = switch (target) {
            .page => |dest| std.fmt.bufPrintSentinel(&buf, "Page {d}", .{dest.page + 1}, 0) catch null,
            // The tooltip may be cut short; the question before opening shows it all.
            .uri => |uri| std.fmt.bufPrintSentinel(&buf, "{s}", .{uri[0..utf8Prefix(uri, 300)]}, 0) catch null,
            .named => null,
            .unsupported => common.tr("This kind of link is not supported."),
        };
        self.area.as(gtk.Widget).setTooltipText(if (text) |t| t.ptr else null);
    }

    fn followLink(self: *DocView, target: pdf.link.Target) void {
        switch (target) {
            .page => |dest| self.goToDestination(dest),
            .named => |name| {
                const here = self.currentPage();
                const eql = std.mem.eql;
                if (eql(u8, name, "NextPage")) {
                    self.scrollToPage(@min(here + 1, self.pages -| 1));
                } else if (eql(u8, name, "PrevPage")) {
                    self.scrollToPage(here -| 1);
                } else if (eql(u8, name, "FirstPage")) {
                    self.scrollToPage(0);
                } else if (eql(u8, name, "LastPage")) {
                    self.scrollToPage(self.pages -| 1);
                } else self.status.setText(common.tr("This kind of link is not supported."));
            },
            .uri => |uri| self.askToOpen(uri),
            .unsupported => self.status.setText(common.tr("This kind of link is not supported.")),
        }
    }

    const OpenLink = struct { viewer_window: *gtk.Window, uri: [:0]u8 };

    fn askToOpen(self: *DocView, uri: []const u8) void {
        if (!session_mod.mayOpen(uri)) return self.status.setText(common.tr("Only web and email links are opened."));
        // The document may be closed or edited while the question is up: keep a copy.
        const ask = std.heap.c_allocator.create(OpenLink) catch return;
        ask.* = .{ .viewer_window = self.window.as(gtk.Window), .uri = std.heap.c_allocator.dupeSentinel(u8, uri, 0) catch {
            std.heap.c_allocator.destroy(ask);
            return;
        } };
        const buttons = [_][*:0]const u8{ common.tr("Cancel"), common.tr("Open") };
        common.dialogs.choose(ask.viewer_window, common.tr("Open this link?"), ask.uri, &buttons, 0, OpenLink, onOpenLinkChosen, ask);
    }

    fn onOpenLinkChosen(ask: *OpenLink, index: c_int) void {
        defer {
            std.heap.c_allocator.free(ask.uri);
            std.heap.c_allocator.destroy(ask);
        }
        if (index != 1) return;
        var err: ?*glib.Error = null;
        const hush = common.appinfo.Hush.begin();
        const started = gio.AppInfo.launchDefaultForUri(ask.uri, null, &err);
        hush.end();
        if (started == 0) {
            if (err) |e| e.free();
            common.dialogs.showError(ask.viewer_window, common.tr("Cannot open the link"), ask.uri);
        }
    }

    fn goToDestination(self: *DocView, dest: pdf.outline.Destination) void {
        const s = self.session orelse return;
        if (dest.y) |uy| {
            if (pdf.pages.page(&s.doc.doc, s.doc.pages, dest.page)) |p| {
                const pt = pdf.interp.baseMatrix(p).apply(dest.x orelse 0, uy);
                return self.scrollToPoint(dest.page, pt.y);
            }
        }
        self.scrollToPage(dest.page);
    }

    /// Double click selects a word, triple click the line. On release: the drag
    /// gesture sees the same press, and would wipe what was picked at the press.
    fn onMultiClick(_: *gtk.GestureClick, n_press: c_int, x: f64, y: f64, self: *DocView) callconv(.c) void {
        if (n_press < 2 or self.tool != .select) return;
        const s = self.session orelse return;
        const spot = self.spotAt(x, y) orelse return;
        const lay = s.layout(spot.page) catch return;
        if (!textsel.nearText(lay, spot.x, spot.y)) return;
        const off = lay.offsetAt(spot.x, spot.y) orelse return;
        const picked = if (n_press == 2) textsel.wordAt(lay.text, off) else textsel.lineAt(lay.text, off);
        self.sel_page = spot.page;
        self.sel_start = picked.start;
        self.sel_end = picked.end;
        self.drag_moved = true; // the end of the drag, if still to come, must not clear it
        self.area.as(gtk.Widget).queueDraw();
    }

    fn selectWordAt(self: *DocView, spot: Spot) void {
        const s = self.session orelse return;
        const lay = s.layout(spot.page) catch return;
        if (!textsel.nearText(lay, spot.x, spot.y)) return;
        const off = lay.offsetAt(spot.x, spot.y) orelse return;
        const word = textsel.wordAt(lay.text, off);
        if (word.start == word.end) return;
        self.sel_page = spot.page;
        self.sel_start = word.start;
        self.sel_end = word.end;
        self.area.as(gtk.Widget).queueDraw();
    }

    fn selectedText(self: *DocView) ?[]const u8 {
        const s = self.session orelse return null;
        const page = self.sel_page orelse return null;
        if (self.sel_start == self.sel_end) return null;
        const lay = s.layout(page) catch return null;
        const hi = @min(self.sel_end, lay.text.len);
        const lo = @min(self.sel_start, hi);
        return std.mem.trimEnd(u8, lay.text[lo..hi], "\n");
    }

    fn copySelection(self: *DocView) void {
        const text = self.selectedText() orelse return self.copyPageText();
        const z = self.allocator.dupeSentinel(u8, text, 0) catch return;
        defer self.allocator.free(z);
        self.window.as(gtk.Widget).getClipboard().setText(z);
        self.status.setText(common.tr("Copied."));
    }

    fn copyPageText(self: *DocView) void {
        const s = self.session orelse return;
        const lay = s.layout(self.currentPage()) catch return;
        const z = self.allocator.dupeSentinel(u8, lay.text, 0) catch return;
        defer self.allocator.free(z);
        self.window.as(gtk.Widget).getClipboard().setText(z);
        self.status.setText(common.tr("Copied the text of this page."));
    }

    // ---- annotations ----------------------------------------------------------------------------------

    fn dateNow(buf: *[20]u8) []const u8 {
        return session_mod.pdfDate(buf, @divFloor(glib.getRealTime(), 1_000_000));
    }

    fn meta(self: *DocView, buf: *[20]u8, contents: []const u8, color: [3]f64) pdf.annot.Meta {
        return .{ .contents = contents, .author = self.author, .date = dateNow(buf), .color = color };
    }

    /// Reports an editing failure to the user.
    fn editFailed(self: *DocView, err: anyerror) void {
        std.log.warn("the document could not be changed: {s}", .{@errorName(err)});
        if (err == error.SignedFile) return self.askAboutSigned();
        const msg: [:0]const u8 = switch (err) {
            error.CannotEdit => common.tr("This file cannot be edited in place."),
            error.CannotFlattenText => common.tr("A read-only field holds characters beyond Western European, and no installed TrueType (.ttf) font has them, so flattening would turn them into question marks. Nothing was flattened."),
            error.ReadOnly => common.tr("This field is read-only."),
            error.TooLong => common.tr("That text is longer than the field allows."),
            error.NoFont, error.MissingGlyph => common.tr("No installed font that can be embedded in a PDF has all of these characters. Installing a TrueType (.ttf) font that has them will help; .otf fonts with CFF outlines and .ttc collections cannot be used."),
            error.FontNotForForms, error.BadFont => common.tr("The font found for these characters cannot be embedded in this PDF."),
            else => common.tr("The change could not be made."),
        };
        common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot change the PDF"), msg);
    }

    /// A signed or certified file is changed only when the user has said so:
    /// what is added goes after the signature, and checkers then report the
    /// file as changed after signing (a certified one may be called broken).
    fn askAboutSigned(self: *DocView) void {
        self.askSigned(common.tr("Anything added is put after the signature. Programs that check signatures will then report that the file changed after it was signed, and a certified document may be called broken. Undo takes the changes out again until the file is saved.\n\nKeep the original, and save changes under another name. The change you just asked for was not made: ask for it again after allowing changes."));
    }

    /// The question for text recognition: it rewrites the whole file, so the signature does not survive.
    fn askAboutSignedOcr(self: *DocView) void {
        self.askSigned(common.tr("Recognising text rewrites the whole file, so its signature (and any certification) is lost from the result. Keep the original, and save the result under another name.\n\nNothing was changed: choose Recognise Text again after allowing changes."));
    }

    fn askSigned(self: *DocView, detail: [:0]const u8) void {
        const buttons = [_][*:0]const u8{ common.tr("Cancel"), common.tr("Allow Changes") };
        common.dialogs.choose(
            self.window.as(gtk.Window),
            common.tr("This file is signed"),
            detail,
            &buttons,
            0,
            Window,
            onSignedChosen,
            self.host,
        );
    }

    fn onSignedChosen(window: *Window, index: c_int) void {
        if (index != 1) return;
        const self = window.active() orelse return;
        const s = self.session orelse return;
        s.changes_allowed = true;
        self.status.setText(common.tr("Changes are allowed to this signed file now. Ask for the change again."));
    }

    // ---- text recognition (OCR) ---------------------------------------------------------------------

    /// Finds the pages that are pictures of text, has OCRmyPDF put an
    /// invisible text layer on them, and shows the result as an unsaved
    /// change: saving keeps it, closing or reloading drops it.
    fn startOcr(self: *DocView) void {
        const s = self.session orelse return;
        const win = self.window.as(gtk.Window);
        if (self.ocr_job != null) return self.status.setText(common.tr("The text is being recognised already\u{2026}"));
        const prog = glib.findProgramInPath(ocr.program) orelse {
            var buf: [200]u8 = undefined;
            const msg = std.fmt.bufPrintSentinel(&buf, "Recognising text needs OCRmyPDF and Tesseract. Install the \u{201c}{s}\u{201d} package, then try again.", .{ocr.package}, 0) catch "";
            return common.dialogs.showError(win, common.tr("Text recognition is not installed"), msg);
        };
        glib.free(prog);
        if (!s.changes_allowed and s.isSigned()) return self.askAboutSignedOcr();
        if (s.doc.doc.crypt != null) return common.dialogs.showError(win, common.tr("Cannot recognise the text"), common.tr("This document is encrypted. Save an unencrypted copy first."));

        const job = self.allocator.create(OcrJob) catch return;
        job.* = .{ .viewer = self, .gpa = self.allocator, .total = self.pages };
        OcrJob.live += 1;
        self.ocr_job = job;
        const gpa = std.heap.c_allocator;
        const sj = gpa.create(ScanJob) catch {
            self.ocr_job = null;
            return job.finish();
        };
        sj.* = .{ .owner = job, .doc = s.pin(), .total = self.pages };
        job.scan = sj;
        self.status.setText(common.tr("Looking for scanned pages\u{2026}"));
        _ = sj.job.start(0);
    }

    /// Run when the scan for pages without text is done.
    fn ocrScanned(self: *DocView, job: *OcrJob) void {
        const s = self.session orelse return job.finish();
        if (job.scanned.items.len == 0) {
            self.status.setText(common.tr("Every page has text already: there is nothing to recognise."));
            return job.finish();
        }
        const failed = common.tr("Text recognition failed");
        const win = self.window.as(gtk.Window);
        var gerr: ?*glib.Error = null;
        const dir = glib.Dir.makeTmp("dkde-ocr-XXXXXX", &gerr) orelse {
            if (gerr) |e| e.free();
            common.dialogs.showError(win, failed, common.tr("No temporary folder could be made."));
            return job.finish();
        };
        defer glib.free(dir);
        job.dir = self.allocator.dupeSentinel(u8, std.mem.span(dir), 0) catch return job.finish();
        const in_path = std.fmt.allocPrintSentinel(self.allocator, "{s}/in.pdf", .{job.dir.?}, 0) catch return job.finish();
        defer self.allocator.free(in_path);
        // The document as it is now, unsaved changes included.
        common.fsio.writeFileAtomic(in_path, s.bytes()) catch {
            common.dialogs.showError(win, failed, common.tr("The document could not be written to a temporary file."));
            return job.finish();
        };
        // Which languages Tesseract has is asked away from the window (it can take a moment).
        const list_argv = [_:null]?[*:0]const u8{ "tesseract", "--list-langs" };
        const lister = gio.Subprocess.newv(@ptrCast(&list_argv), .{ .stdout_pipe = true, .stderr_silence = true }, &gerr) orelse {
            if (gerr) |e| e.free();
            return self.ocrRun(job, "");
        };
        job.sub = lister;
        lister.communicateUtf8Async(null, null, OcrJob.onLanguages, job);
        self.status.setText(common.tr("Looking for scanned pages\u{2026}"));
    }

    /// Starts OCRmyPDF. `list` is what `tesseract --list-langs` printed (empty when unknown).
    fn ocrRun(self: *DocView, job: *OcrJob, list: []const u8) void {
        const s = self.session orelse return job.finish();
        const failed = common.tr("Text recognition failed");
        const win = self.window.as(gtk.Window);
        var gerr: ?*glib.Error = null;
        const dir = job.dir orelse return job.finish();
        const in_path = std.fmt.allocPrintSentinel(self.allocator, "{s}/in.pdf", .{dir}, 0) catch return job.finish();
        defer self.allocator.free(in_path);
        const out_path = std.fmt.allocPrintSentinel(self.allocator, "{s}/out.pdf", .{dir}, 0) catch return job.finish();
        defer self.allocator.free(out_path);
        const pages = ocr.pageList(self.allocator, job.scanned.items) catch return job.finish();
        defer self.allocator.free(pages);
        const pages_z = self.allocator.dupeSentinel(u8, pages, 0) catch return job.finish();
        defer self.allocator.free(pages_z);
        var lang_buf: [64]u8 = undefined;
        const locale = std.mem.span(glib.getenv("LC_ALL") orelse glib.getenv("LC_MESSAGES") orelse glib.getenv("LANG") orelse "C");
        const langs = self.allocator.dupeSentinel(u8, ocr.languages(&lang_buf, locale, list), 0) catch return job.finish();
        defer self.allocator.free(langs);

        // --redo-ocr keeps the text a page has (a stamped header, a typed
        // cover sheet) and recognises the rest; --optimize 0 leaves the
        // pictures as they are.
        const argv = [_:null]?[*:0]const u8{ ocr.program, "--redo-ocr", "--pages", pages_z, "--output-type", "pdf", "--optimize", "0", "-l", langs, "-q", in_path, out_path };
        const sub = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdout_silence = true, .stderr_pipe = true }, &gerr) orelse {
            if (gerr) |e| e.free();
            common.dialogs.showError(win, failed, common.tr("OCRmyPDF could not be started."));
            return job.finish();
        };
        if (job.sub) |old| old.as(gobject.Object).unref();
        job.sub = sub;
        job.generation = s.generation;
        sub.communicateUtf8Async(null, null, OcrJob.onDone, job);
        var buf: [160]u8 = undefined;
        const n = job.scanned.items.len;
        self.status.setText(std.fmt.bufPrintSentinel(&buf, "Recognising the text of {d} scanned page{s}\u{2026}", .{ n, if (n == 1) "" else "s" }, 0) catch "");
    }

    /// The OCR result arrived: it replaces the document, unsaved.
    fn ocrDone(self: *DocView, job: *OcrJob, stderr: []const u8, ok: bool) void {
        const win = self.window.as(gtk.Window);
        const failed = common.tr("Text recognition failed");
        self.status.setText("");
        const s = self.session orelse return;
        if (!ok) {
            const last = ocr.lastMessage(stderr);
            var buf: [400]u8 = undefined;
            const msg = std.fmt.bufPrintSentinel(&buf, "{s}", .{if (last.len > 0) last[0..@min(last.len, 380)] else "OCRmyPDF stopped with an error."}, 0) catch "";
            return common.dialogs.showError(win, failed, msg);
        }
        if (s.generation != job.generation)
            return common.dialogs.showError(win, failed, common.tr("The document changed while its text was being recognised. Run it again to include the changes."));
        const out_path = std.fmt.allocPrint(self.allocator, "{s}/out.pdf", .{job.dir.?}) catch return;
        defer self.allocator.free(out_path);
        const bytes = (common.fsio.readFile(self.allocator, out_path, 1 << 33) catch null) orelse
            return common.dialogs.showError(win, failed, common.tr("OCRmyPDF left no result."));
        defer self.allocator.free(bytes);
        s.replaceAll(bytes) catch return common.dialogs.showError(win, failed, common.tr("The result could not be opened."));

        // Page sizes normally stay; read them again all the same.
        if (s.pageCount() == self.pages) {
            for (self.page_points, 0..) |*pp, i| {
                if (render.pageSize(s.doc, i)) |sz| pp.* = .{ .w = sz.w, .h = sz.h };
            }
        }
        self.changed();
        self.relayoutKeepingPlace();
        var buf: [200]u8 = undefined;
        const n = job.scanned.items.len;
        self.status.setText(std.fmt.bufPrintSentinel(&buf, "Recognised the text of {d} page{s}. Save (Ctrl+S) to keep it.", .{ n, if (n == 1) "" else "s" }, 0) catch "");
    }

    /// The matches of a search, and the word they were for: the same word
    /// then searches again instead of stepping through nothing (R3-VWR-014).
    fn dropMatches(self: *DocView) void {
        // A search under way would bring its matches back: its answer is not wanted.
        if (self.search_job) |sj| {
            sj.stale = true;
            sj.cancel.store(true, .release);
        }
        self.matches.clearRetainingCapacity();
        if (self.needle) |n| self.allocator.free(n);
        self.needle = null;
    }

    /// An edit happened: redraw everything that depends on the file.
    fn changed(self: *DocView) void {
        self.dropCache();
        self.resetThumbs();
        self.clearSelection();
        self.dropMatches();
        self.fields_generation = std.math.maxInt(u32);
        self.rebuildSidebar();
        self.updateTitle();
        self.area.as(gtk.Widget).queueDraw();
    }

    /// Says so when what was just typed is in a script this program cannot lay out.
    fn warnShaping(self: *DocView, text: []const u8) void {
        if (fonts.needsShaping(text)) self.status.setText(common.tr("The text is saved correctly, but this script may not be drawn correctly on the page."));
    }

    fn markSelection(self: *DocView, kind: pdf.annot.Kind) void {
        if (self.book != null) return self.status.setText(common.tr("Ebooks cannot be marked up yet."));
        const s = self.session orelse return;
        const page = self.sel_page orelse return self.status.setText(common.tr("Select some text first."));
        if (self.sel_start == self.sel_end) return self.status.setText(common.tr("Select some text first."));
        const lay = s.layout(page) catch return;
        var rects: std.ArrayList(pdf.text.Rect) = .empty;
        defer rects.deinit(self.allocator);
        lay.rectsFor(self.allocator, self.sel_start, self.sel_end, &rects) catch return;
        var date: [20]u8 = undefined;
        const color: [3]f64 = switch (kind) {
            .highlight => .{ 1, 0.92, 0.2 },
            .underline => .{ 0.1, 0.5, 0.1 },
            else => .{ 0.85, 0.1, 0.1 },
        };
        s.markup(page, kind, rects.items, self.meta(&date, "", color)) catch |e| return self.editFailed(e);
        self.changed();
    }

    const Hit = struct { num: u32, kind: pdf.annot.Kind };

    /// The annotation (other than form widgets, links and pop-ups) under `spot`.
    fn hitAnnotation(self: *DocView, spot: Spot) ?Hit {
        const s = self.session orelse return null;
        const p = pdf.pages.page(&s.doc.doc, s.doc.pages, spot.page) orelse return null;
        const inv = pdf.interp.baseMatrix(p).invert() orelse return null;
        const u = inv.apply(spot.x, spot.y);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const list = s.annotations(arena.allocator(), spot.page) catch return null;
        // The last one drawn is on top.
        var i = list.len;
        while (i > 0) {
            i -= 1;
            const a = list[i];
            switch (a.kind) {
                .highlight, .underline, .strikeout, .squiggly, .note, .free_text, .ink => {},
                else => continue,
            }
            if (a.num == 0) continue;
            if (u.x >= a.rect.x0 and u.x <= a.rect.x1 and u.y >= a.rect.y0 and u.y <= a.rect.y1) return .{ .num = a.num, .kind = a.kind };
        }
        return null;
    }

    fn editNote(self: *DocView, page: usize, num: u32) void {
        const s = self.session orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const list = s.annotations(arena.allocator(), page) catch return;
        for (list) |a| if (a.num == num) {
            const act = self.allocator.create(Act) catch return;
            act.* = .{ .viewer = self, .action = .edit_note, .page = page, .num = num };
            self.openTextDialog(act, common.tr("Note"), a.contents, true);
            return;
        };
    }

    // ---- text dialog (notes, form fields) ---------------------------------------------------------------

    const TextDialog = struct {
        act: *Act,
        dialog: *gtk.Window,
        view: *gtk.TextView,
        field_name: ?[:0]u8 = null,
        /// The document's generation when the dialog opened: OCR or a reload
        /// renumbers objects, and `num` then names another one.
        generation: u32 = 0,
    };

    fn openTextDialog(self: *DocView, act: *Act, title: [:0]const u8, initial: []const u8, deletable: bool) void {
        // Out of memory: the action is dropped, with what it owns (nothing is on screen yet).
        const z = self.allocator.dupeSentinel(u8, initial, 0) catch return self.dropAct(act);
        defer self.allocator.free(z);
        const td = self.allocator.create(TextDialog) catch return self.dropAct(act);
        const dialog = gtk.Window.new();
        dialog.setTitle(title);
        dialog.setTransientFor(self.window.as(gtk.Window));
        dialog.setModal(1);
        common.dialogs.closeOnEscape(dialog);
        dialog.setDefaultSize(380, 220);
        dialog.as(gtk.Widget).addCssClass("dkde");
        const box = gtk.Box.new(.vertical, 8);
        common.widgets.margins(box.as(gtk.Widget), 12);
        dialog.setChild(box.as(gtk.Widget));

        const view = gtk.TextView.new();
        view.setWrapMode(.word_char);
        view.getBuffer().setText(z, -1);
        const scroller = gtk.ScrolledWindow.new();
        scroller.setChild(view.as(gtk.Widget));
        scroller.as(gtk.Widget).setVexpand(1);
        box.append(scroller.as(gtk.Widget));

        const row = gtk.Box.new(.horizontal, 8);
        row.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
        const ok = gtk.Button.newWithLabel(common.tr("OK"));
        ok.as(gtk.Widget).addCssClass("suggested-action");
        td.* = .{ .act = act, .dialog = dialog, .view = view, .generation = if (self.session) |s| s.generation else 0 };
        self.text_dialog = td;
        if (act.text) |t| td.field_name = t;
        if (deletable) {
            const del = gtk.Button.newWithLabel(common.tr("Delete"));
            del.as(gtk.Widget).addCssClass("destructive-action");
            _ = gtk.Button.signals.clicked.connect(del, *TextDialog, &onTextDelete, td, .{});
            row.append(del.as(gtk.Widget));
        }
        row.append(cancel.as(gtk.Widget));
        row.append(ok.as(gtk.Widget));
        box.append(row.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(cancel, *TextDialog, &onTextCancel, td, .{});
        _ = gtk.Button.signals.clicked.connect(ok, *TextDialog, &onTextOk, td, .{});
        _ = gtk.Widget.signals.destroy.connect(dialog, *TextDialog, &onTextDestroy, td, .{});
        dialog.present();
        _ = view.as(gtk.Widget).grabFocus();
    }

    fn dropAct(self: *DocView, act: *Act) void {
        if (act.text) |t| self.allocator.free(t);
        self.allocator.destroy(act);
    }

    fn staleDialog(self: *DocView) void {
        common.dialogs.showError(self.window.as(gtk.Window), common.tr("Not applied"), common.tr("The document changed while this was open (text recognition finished). Do it again."));
    }

    fn onTextCancel(_: *gtk.Button, td: *TextDialog) callconv(.c) void {
        td.dialog.destroy();
    }

    fn onTextDestroy(_: *gtk.Window, td: *TextDialog) callconv(.c) void {
        const v = td.act.viewer;
        if (v.text_dialog == td) v.text_dialog = null;
        if (td.act.text) |t| v.allocator.free(t);
        v.allocator.destroy(td.act);
        v.allocator.destroy(td);
    }

    fn bufferText(self: *DocView, view: *gtk.TextView) ?[]u8 {
        const buf = view.getBuffer();
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        buf.getBounds(&start, &end);
        const raw = buf.getText(&start, &end, 0);
        defer glib.free(raw);
        return self.allocator.dupe(u8, std.mem.span(raw)) catch null;
    }

    fn onTextDelete(_: *gtk.Button, td: *TextDialog) callconv(.c) void {
        const v = td.act.viewer;
        const s = v.session orelse return;
        // Destroying the dialog frees `td` and the act: copy what is needed first.
        const page = td.act.page;
        const num = td.act.num;
        const stale = td.generation != s.generation;
        td.dialog.destroy();
        if (stale) return v.staleDialog();
        s.removeAnnotation(page, num) catch |e| return v.editFailed(e);
        v.changed();
    }

    fn onTextOk(_: *gtk.Button, td: *TextDialog) callconv(.c) void {
        const v = td.act.viewer;
        const s = v.session orelse return;
        const text = v.bufferText(td.view) orelse return;
        defer v.allocator.free(text);
        // Copy what is needed: destroying the dialog frees `td` and the act.
        const action = td.act.action;
        const page = td.act.page;
        const x = td.act.x;
        const y = td.act.y;
        const num = td.act.num;
        const box_w = td.act.w;
        const box_h = td.act.h;
        const stale = td.generation != s.generation;
        const field_name: ?[]u8 = if (td.act.text) |t| v.allocator.dupe(u8, t) catch null else null;
        defer if (field_name) |f| v.allocator.free(f);
        td.dialog.destroy();
        if (stale) return v.staleDialog();
        var date: [20]u8 = undefined;
        switch (action) {
            .add_note => s.addNote(page, x, y, v.meta(&date, text, .{ 1, 0.92, 0.2 })) catch |e| return v.editFailed(e),
            .add_text_box => {
                if (text.len == 0) return;
                s.addFreeText(page, x, y, box_w, box_h, 12, v.meta(&date, text, v.pen_color)) catch |e| return v.editFailed(e);
            },
            .edit_note => s.setNoteText(num, text, dateNow(&date)) catch |e| return v.editFailed(e),
            .pick_choice => {
                const name = field_name orelse return;
                v.ensureFields();
                for (v.fields) |f| if (std.mem.eql(u8, f.name, name)) {
                    s.fillText(f, text) catch |e| return v.editFailed(e);
                    break;
                };
            },
            else => return,
        }
        v.changed();
        // A note's text is not drawn on the page.
        if (action != .add_note) v.warnShaping(text);
    }

    // ---- form fields ------------------------------------------------------------------------------------

    /// Handles a click on a form field. Returns true when the click was on one.
    const FieldHit = struct { field: pdf.form.Field, widget: usize };

    fn fieldUnder(self: *DocView, spot: Spot) ?FieldHit {
        const s = self.session orelse return null;
        self.ensureFields();
        const p = pdf.pages.page(&s.doc.doc, s.doc.pages, spot.page) orelse return null;
        const inv = pdf.interp.baseMatrix(p).invert() orelse return null;
        const u = inv.apply(spot.x, spot.y);
        for (self.fields) |f| {
            for (f.widgets, 0..) |wd, wi| {
                if (wd.page != spot.page) continue;
                if (u.x < wd.rect.x0 or u.x > wd.rect.x1 or u.y < wd.rect.y0 or u.y > wd.rect.y1) continue;
                return .{ .field = f, .widget = wi };
            }
        }
        return null;
    }

    fn hitField(self: *DocView, spot: Spot) bool {
        const found = self.fieldUnder(spot) orelse return false;
        self.activateField(found.field, found.widget, spot);
        return true;
    }

    /// Resets the field called `name`, or with null the whole form.
    fn resetForm(self: *DocView, name: ?[]const u8) void {
        const s = self.session orelse return;
        // The name may belong to a menu button that goes away during the edit.
        const owned: ?[]u8 = if (name) |n| self.allocator.dupe(u8, n) catch return else null;
        defer if (owned) |n| self.allocator.free(n);
        const count = s.resetFields(owned) catch |e| return self.editFailed(e);
        if (count == 0) return self.status.setText(common.tr("There are no fields that can be reset."));
        self.changed();
    }

    // ---- signatures ---------------------------------------------------------------------------

    /// Shows what the file's signatures say, and whether the signed bytes are
    /// unaltered. Not who signed: see signatures.zig.
    fn showSignatures(self: *DocView) void {
        const s = self.session orelse return;
        if (self.sig_check != null) return self.status.setText(common.tr("The signatures are being looked at already\u{2026}"));
        const check = signatures.Check.create(self, onSignaturesDone, s.doc.bytes) catch return;
        self.sig_check = check;
        self.status.setText(common.tr("Looking at the signatures\u{2026}"));
        // Quick for most files; the window answers meanwhile for a slow one.
        _ = check.job.start(250);
    }

    fn onSignaturesDone(job: *common.background.Job) void {
        const check: *signatures.Check = @fieldParentPtr("job", job);
        defer check.destroy();
        if (job.abandoned) return;
        const self: *DocView = @ptrCast(@alignCast(check.owner));
        self.sig_check = null;
        self.status.setText("");
        const text = check.text orelse return common.dialogs.showError(self.window.as(gtk.Window), common.tr("The signatures could not be looked at"), null);
        const z = std.heap.c_allocator.allocSentinel(u8, text.len, 0) catch return;
        defer std.heap.c_allocator.free(z);
        @memcpy(z, text);
        const win = gtk.Window.new();
        win.setTitle(common.tr("Signatures"));
        win.setTransientFor(self.window.as(gtk.Window));
        win.setModal(1);
        win.setDefaultSize(640, 480);
        const scroll = gtk.ScrolledWindow.new();
        const label = gtk.Label.new(z.ptr);
        label.setWrap(1);
        label.setSelectable(1);
        label.setXalign(0);
        label.setYalign(0);
        const lw = label.as(gtk.Widget);
        lw.setMarginStart(16);
        lw.setMarginEnd(16);
        lw.setMarginTop(12);
        lw.setMarginBottom(12);
        scroll.setChild(lw);
        win.setChild(scroll.as(gtk.Widget));
        common.dialogs.closeOnEscape(win);
        win.present();
    }

    fn askToFlatten(self: *DocView) void {
        if (self.session == null) return;
        self.ensureFields();
        if (self.fields.len == 0) return self.status.setText(common.tr("This file has no form to flatten."));
        const buttons = [_][*:0]const u8{ common.tr("Cancel"), common.tr("Flatten") };
        common.dialogs.choose(
            self.window.as(gtk.Window),
            common.tr("Flatten the form?"),
            common.tr("What is filled in becomes part of the pages and can no longer be edited. Undo brings the fields back until the file is closed.\n\nThis is not redaction: the saved file still holds the earlier version, with the fields and their values."),
            &buttons,
            0,
            Window,
            onFlattenChosen,
            self.host,
        );
    }

    /// Takes the window, not the document: its tab may have been closed meanwhile.
    fn onFlattenChosen(window: *Window, index: c_int) void {
        if (index != 1) return;
        const self = window.active() orelse return;
        const s = self.session orelse return;
        const result = s.flattenForm() catch |e| return self.editFailed(e);
        if (result.flattened == 0) return self.status.setText(common.tr("Nothing could be flattened."));
        self.changed();
        var buf: [128]u8 = undefined;
        if (result.unencodable > 0) self.status.setText(std.fmt.bufPrintSentinel(&buf, "Flattened, but {d} fields stay as they were: their text cannot be drawn in this file.", .{result.unencodable}, 0) catch "") else if (result.kept > 0) self.status.setText(std.fmt.bufPrintSentinel(&buf, "Flattened. {d} fields stay as they were (signatures, hidden fields and the like).", .{result.kept}, 0) catch "");
    }

    fn activateField(self: *DocView, f: pdf.form.Field, which: usize, spot: Spot) void {
        const s = self.session orelse return;
        if (f.read_only) return self.status.setText(common.tr("This field is read-only."));
        switch (f.kind) {
            .checkbox => {
                s.fillChecked(f, which, !f.widgets[which].on) catch |e| return self.editFailed(e);
                self.changed();
            },
            .radio => {
                s.fillChecked(f, which, true) catch |e| return self.editFailed(e);
                self.changed();
            },
            .text => self.editFieldInPlace(f, which, spot.page),
            .combo, .list => {
                if (f.options.len == 0 and f.kind == .combo) return self.editFieldInPlace(f, which, spot.page);
                self.showChoices(f, spot);
            },
            else => self.status.setText(common.tr("This kind of field cannot be filled here.")),
        }
    }

    /// Types into a text field where it is on the page, as other viewers do:
    /// a box over the field, Enter (Ctrl+Enter in a multi-line field) or a
    /// click elsewhere keeps the text, Escape drops it.
    fn editFieldInPlace(self: *DocView, f: pdf.form.Field, which: usize, page: usize) void {
        const s = self.session orelse return;
        const l = self.layout orelse return;
        const p = pdf.pages.page(&s.doc.doc, s.doc.pages, page) orelse return;
        const m = pdf.interp.baseMatrix(p);
        const wr = f.widgets[which].rect;
        const a = m.apply(wr.x0, wr.y0);
        const b = m.apply(wr.x1, wr.y1);
        _ = l;
        const va = self.toView(page, a.x, a.y);
        const vb = self.toView(page, b.x, b.y);
        const left = @min(va.x, vb.x);
        const top = @min(va.y, vb.y);
        const w = @abs(vb.x - va.x);
        const h = @abs(vb.y - va.y);

        const value = self.allocator.dupeSentinel(u8, f.value, 0) catch return;
        defer self.allocator.free(value);
        const fe = self.allocator.create(FieldEdit) catch return;
        fe.* = .{ .name = self.allocator.dupe(u8, f.name) catch {
            self.allocator.destroy(fe);
            return;
        }, .pop = gtk.Popover.new() };
        const pop = fe.pop;
        pop.as(gtk.Widget).setParent(self.area.as(gtk.Widget));
        const popup = self.registerPopup(pop) orelse {
            pop.as(gtk.Widget).unparent();
            self.allocator.free(fe.name);
            self.allocator.destroy(fe);
            return;
        };
        popup.field = fe;
        // The field's rectangle is the file's: it may be NaN or far beyond what a c_int holds.
        var rect: gdk.Rectangle = .{ .f_x = pixels(left), .f_y = pixels(top), .f_width = pixels(@max(w, 1)), .f_height = pixels(@max(h, 1)) };
        pop.setPointingTo(&rect);
        pop.setPosition(.bottom);
        pop.setHasArrow(0);
        const width: c_int = @intFromFloat(std.math.clamp(w, 160, 900));
        if (f.multiline) {
            const view = gtk.TextView.new();
            view.setWrapMode(.word_char);
            view.getBuffer().setText(value, -1);
            const scroller = gtk.ScrolledWindow.new();
            scroller.setChild(view.as(gtk.Widget));
            scroller.as(gtk.Widget).setSizeRequest(width, @intFromFloat(std.math.clamp(h, 60, 400)));
            pop.setChild(scroller.as(gtk.Widget));
            fe.view = view;
        } else {
            const entry = gtk.Entry.new();
            entry.as(gtk.Editable).setText(value);
            entry.as(gtk.Widget).setSizeRequest(width, -1);
            if (f.max_len) |n| entry.setMaxLength(@intCast(@min(n, std.math.maxInt(c_int))));
            if (f.password) entry.setVisibility(0);
            _ = gtk.Entry.signals.activate.connect(entry, *FieldEdit, &FieldEdit.onActivate, fe, .{});
            pop.setChild(entry.as(gtk.Widget));
            fe.entry = entry;
        }
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *FieldEdit, &FieldEdit.onKey, fe, .{});
        pop.as(gtk.Widget).addController(keys.as(gtk.EventController));
        pop.popup();
        if (fe.entry) |e| _ = e.as(gtk.Widget).grabFocus() else if (fe.view) |v| _ = v.as(gtk.Widget).grabFocus();
    }

    const FieldEdit = struct {
        name: []u8,
        pop: *gtk.Popover,
        entry: ?*gtk.Entry = null,
        view: ?*gtk.TextView = null,
        cancelled: bool = false,

        fn onActivate(_: *gtk.Entry, fe: *FieldEdit) callconv(.c) void {
            fe.pop.popdown();
        }

        fn onKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, fe: *FieldEdit) callconv(.c) c_int {
            if (keyval == gdk.KEY_Escape) {
                fe.cancelled = true;
                fe.pop.popdown();
                return 1;
            }
            if ((keyval == gdk.KEY_Return or keyval == gdk.KEY_KP_Enter) and state.control_mask) {
                fe.pop.popdown();
                return 1;
            }
            return 0;
        }

        /// Closing keeps the text (Enter, or a click elsewhere) unless Escape was pressed. `v` is null
        /// when the tab is gone. Frees `fe`.
        fn finish(fe: *FieldEdit, v: ?*DocView) void {
            const a = app_allocator;
            defer {
                a.free(fe.name);
                a.destroy(fe);
            }
            const view = v orelse return;
            if (fe.cancelled) return;
            const s = view.session orelse return;
            const text: []u8 = if (fe.entry) |e|
                view.allocator.dupe(u8, std.mem.span(e.as(gtk.Editable).getText())) catch return
            else
                view.bufferText(fe.view.?) orelse return;
            defer view.allocator.free(text);
            view.ensureFields();
            for (view.fields) |f| if (std.mem.eql(u8, f.name, fe.name)) {
                if (std.mem.eql(u8, f.value, text)) return; // unchanged: no new revision
                s.fillText(f, text) catch |e| return view.editFailed(e);
                view.changed();
                view.warnShaping(text);
                return;
            };
        }
    };

    // ---- popup menus -------------------------------------------------------------------------------------

    fn onRightClick(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *DocView) callconv(.c) void {
        const spot = self.spotAt(x, y) orelse return;
        // Nothing selected: the word under the pointer is, as in a browser, so the
        // highlight choices are there with one right click.
        if (self.selectedText() == null) self.selectWordAt(spot);
        const pop = self.newPopover(x, y);
        const box = gtk.Box.new(.vertical, 0);
        pop.setChild(box.as(gtk.Widget));

        const have_sel = self.selectedText() != null;
        if (have_sel) {
            self.menuButton(box, pop, common.tr("Copy"), .{ .viewer = self, .action = .copy });
            self.menuButton(box, pop, common.tr("Highlight"), .{ .viewer = self, .action = .highlight });
            self.menuButton(box, pop, common.tr("Underline"), .{ .viewer = self, .action = .underline });
            self.menuButton(box, pop, common.tr("Strike out"), .{ .viewer = self, .action = .strikeout });
        }
        if (self.fieldUnder(spot)) |found| if (!found.field.read_only and found.field.name.len > 0) {
            if (self.allocator.dupeSentinel(u8, found.field.name, 0)) |name| {
                self.menuButton(box, pop, common.tr("Reset this field"), .{ .viewer = self, .action = .reset_field, .text = name });
            } else |_| {}
        };
        if (self.hitAnnotation(spot)) |a| {
            if (a.kind == .note) self.menuButton(box, pop, common.tr("Edit note…"), .{ .viewer = self, .action = .edit_note, .page = spot.page, .num = a.num });
            self.menuButton(box, pop, common.tr("Delete annotation"), .{ .viewer = self, .action = .delete_annotation, .page = spot.page, .num = a.num });
        }
        self.menuButton(box, pop, common.tr("Add note here…"), .{ .viewer = self, .action = .add_note, .page = spot.page, .x = spot.x, .y = spot.y });
        self.menuButton(box, pop, common.tr("Bookmark this place"), .{ .viewer = self, .action = .add_bookmark_here, .page = spot.page, .y = spot.y });
        pop.popup();
    }

    fn newPopover(self: *DocView, x: f64, y: f64) *gtk.Popover {
        const pop = gtk.Popover.new();
        pop.as(gtk.Widget).setParent(self.area.as(gtk.Widget));
        var rect: gdk.Rectangle = .{ .f_x = pixels(x), .f_y = pixels(y), .f_width = 1, .f_height = 1 };
        pop.setPointingTo(&rect);
        pop.setHasArrow(0);
        _ = self.registerPopup(pop);
        return pop;
    }

    /// Lets the tab know the popover, so that closing the tab takes it off the area first.
    fn registerPopup(self: *DocView, pop: *gtk.Popover) ?*Popup {
        const popup = app_allocator.create(Popup) catch return null;
        self.popups.append(self.allocator, popup) catch {
            app_allocator.destroy(popup);
            return null;
        };
        popup.* = .{ .viewer = self, .pop = @ptrCast(pop.as(gobject.Object).ref()) };
        popup.closed_handler = gtk.Popover.signals.closed.connect(pop, *Popup, &onPopoverClosed, popup, .{});
        return popup;
    }

    fn onPopoverClosed(_: *gtk.Popover, popup: *Popup) callconv(.c) void {
        if (popup.idle != 0) return;
        if (popup.field) |fe| {
            popup.field = null;
            fe.finish(popup.viewer);
        }
        // Unparent once the popover is done closing, not from inside its own signal.
        popup.idle = glib.idleAdd(popupIdle, popup);
    }

    fn popupIdle(data: ?*anyopaque) callconv(.c) c_int {
        const popup: *Popup = @ptrCast(@alignCast(data.?));
        popup.idle = 0;
        const gpa = app_allocator;
        if (popup.viewer) |v| {
            // The tab is alive, so is its area.
            if (std.mem.indexOfScalar(*Popup, v.popups.items, popup)) |i| _ = v.popups.swapRemove(i);
            if (popup.pop.as(gtk.Widget).getParent() != null) popup.pop.as(gtk.Widget).unparent();
        }
        popup.pop.as(gobject.Object).unref();
        gpa.destroy(popup);
        return 0;
    }

    /// Takes every popover off the page area before the tab's widgets go (not for a closing
    /// window, which tears them down itself).
    fn closePopups(self: *DocView) void {
        for (self.popups.items) |popup| {
            if (popup.idle != 0) _ = glib.Source.remove(popup.idle);
            gobject.signalHandlerDisconnect(popup.pop.as(gobject.Object), popup.closed_handler);
            if (popup.field) |fe| fe.finish(null);
            popup.pop.popdown();
            if (popup.pop.as(gtk.Widget).getParent() != null) popup.pop.as(gtk.Widget).unparent();
            popup.pop.as(gobject.Object).unref();
            app_allocator.destroy(popup);
        }
        self.popups.clearRetainingCapacity();
    }

    fn menuButton(self: *DocView, box: *gtk.Box, pop: *gtk.Popover, label: [:0]const u8, act_value: Act) void {
        const button = gtk.Button.newWithLabel(label);
        button.setHasFrame(0);
        if (button.getChild()) |child| {
            const l: *gtk.Label = @ptrCast(@alignCast(child));
            l.setXalign(0);
        }
        const act = self.allocator.create(Act) catch return;
        act.* = act_value;
        _ = pop;
        _ = gtk.Button.signals.clicked.connect(button, *Act, &onMenuButton, act, .{});
        _ = gtk.Widget.signals.destroy.connect(button, *Act, &onMenuButtonDestroy, act, .{});
        box.append(button.as(gtk.Widget));
    }

    fn onMenuButtonDestroy(_: *gtk.Button, act: *Act) callconv(.c) void {
        // The tab may be gone already: not its allocator.
        if (act.text) |t| app_allocator.free(t);
        app_allocator.destroy(act);
    }

    fn onMenuButton(button: *gtk.Button, act: *Act) callconv(.c) void {
        // Close the popover that holds the button.
        if (button.as(gtk.Widget).getAncestor(gtk.Popover.getGObjectType())) |p| {
            const pop: *gtk.Popover = @ptrCast(@alignCast(p));
            pop.popdown();
        }
        const v = act.viewer;
        const s = v.session orelse return;
        switch (act.action) {
            .copy => v.copySelection(),
            .reset_field => if (act.text) |name| v.resetForm(name),
            .highlight => v.markSelection(.highlight),
            .underline => v.markSelection(.underline),
            .strikeout => v.markSelection(.strikeout),
            .add_note => {
                const copy = v.allocator.create(Act) catch return;
                copy.* = .{ .viewer = v, .action = .add_note, .page = act.page, .x = act.x, .y = act.y };
                v.openTextDialog(copy, common.tr("New note"), "", false);
            },
            .edit_note => v.editNote(act.page, act.num),
            .delete_annotation => {
                s.removeAnnotation(act.page, act.num) catch |e| return v.editFailed(e);
                v.changed();
            },
            .add_bookmark_here => v.askBookmarkTitle(act.page, act.y),
            .pick_choice, .add_text_box => {},
        }
    }

    /// The options of a list or combo box, as a popup menu at the field.
    /// A list that takes several choices: a tick box for each, and OK.
    const MultiPick = struct {
        viewer: *DocView,
        name: []u8,
        pop: *gtk.Popover,
        checks: std.ArrayList(*gtk.CheckButton) = .empty,

        fn onOk(_: *gtk.Button, pick: *MultiPick) callconv(.c) void {
            const v = pick.viewer;
            const pop = pick.pop;
            // `pick` lives until the popover is gone; it goes after this.
            defer pop.popdown();
            const s = v.session orelse return;
            v.ensureFields();
            for (v.fields) |f| if (std.mem.eql(u8, f.name, pick.name)) {
                if (f.options.len != pick.checks.items.len) return;
                var chosen: std.ArrayList([]const u8) = .empty;
                defer chosen.deinit(v.allocator);
                for (pick.checks.items, f.exports) |check, exported| {
                    if (check.getActive() != 0) chosen.append(v.allocator, exported) catch return;
                }
                s.fillChoices(f, chosen.items) catch |e| return v.editFailed(e);
                v.changed();
                return;
            };
        }

        fn onGone(_: *gtk.Box, pick: *MultiPick) callconv(.c) void {
            const a = app_allocator;
            pick.checks.deinit(a);
            a.free(pick.name);
            a.destroy(pick);
        }
    };

    fn showSeveralChoices(self: *DocView, f: pdf.form.Field, spot: Spot) void {
        const pick = self.allocator.create(MultiPick) catch return;
        const name = self.allocator.dupe(u8, f.name) catch return self.allocator.destroy(pick);
        const at = self.toView(spot.page, spot.x, spot.y);
        const pop = self.newPopover(at.x, at.y);
        pick.* = .{ .viewer = self, .name = name, .pop = pop };
        const box = gtk.Box.new(.vertical, 4);
        const entries = gtk.Box.new(.vertical, 0);
        for (f.options, f.exports) |option, exported| {
            const label = self.allocator.dupeSentinel(u8, option, 0) catch continue;
            defer self.allocator.free(label);
            const check = gtk.CheckButton.newWithLabel(label);
            for (f.selected) |chosen| if (std.mem.eql(u8, chosen, exported)) check.setActive(1);
            pick.checks.append(self.allocator, check) catch continue;
            entries.append(check.as(gtk.Widget));
        }
        const scroller = gtk.ScrolledWindow.new();
        scroller.setPropagateNaturalHeight(1);
        scroller.setPropagateNaturalWidth(1);
        scroller.setMaxContentHeight(320);
        scroller.setChild(entries.as(gtk.Widget));
        box.append(scroller.as(gtk.Widget));
        const ok = gtk.Button.newWithLabel(common.tr("OK"));
        _ = gtk.Button.signals.clicked.connect(ok, *MultiPick, &MultiPick.onOk, pick, .{});
        box.append(ok.as(gtk.Widget));
        _ = gtk.Widget.signals.destroy.connect(box, *MultiPick, &MultiPick.onGone, pick, .{});
        pop.setChild(box.as(gtk.Widget));
        pop.popup();
    }

    fn showChoices(self: *DocView, f: pdf.form.Field, spot: Spot) void {
        if (f.multi_select) return self.showSeveralChoices(f, spot);
        const at = self.toView(spot.page, spot.x, spot.y);
        const pop = self.newPopover(at.x, at.y);
        const box = gtk.Box.new(.vertical, 0);
        pop.setChild(box.as(gtk.Widget));
        for (f.options) |opt| {
            const label = self.allocator.dupeSentinel(u8, opt, 0) catch continue;
            defer self.allocator.free(label);
            const button = gtk.Button.newWithLabel(label);
            button.setHasFrame(0);
            const act = self.allocator.create(Act) catch continue;
            act.* = .{ .viewer = self, .action = .pick_choice, .page = spot.page };
            // The field name and the choice travel together as "name\x00choice".
            const packed_text = std.fmt.allocPrintSentinel(self.allocator, "{s}\x00{s}", .{ f.name, opt }, 0) catch {
                self.allocator.destroy(act);
                continue;
            };
            act.text = packed_text;
            _ = gtk.Button.signals.clicked.connect(button, *Act, &onChoiceButton, act, .{});
            _ = gtk.Widget.signals.destroy.connect(button, *Act, &onMenuButtonDestroy, act, .{});
            box.append(button.as(gtk.Widget));
        }
        pop.popup();
    }

    fn onChoiceButton(button: *gtk.Button, act: *Act) callconv(.c) void {
        if (button.as(gtk.Widget).getAncestor(gtk.Popover.getGObjectType())) |p| {
            const pop: *gtk.Popover = @ptrCast(@alignCast(p));
            pop.popdown();
        }
        const v = act.viewer;
        const s = v.session orelse return;
        const packed_text = act.text orelse return;
        const nul = std.mem.indexOfScalar(u8, packed_text, 0) orelse return;
        const name = packed_text[0..nul];
        const choice = packed_text[nul + 1 ..];
        v.ensureFields();
        for (v.fields) |f| if (std.mem.eql(u8, f.name, name)) {
            s.fillChoice(f, choice) catch |e| return v.editFailed(e);
            v.changed();
            return;
        };
    }

    // ---- bookmarks ----------------------------------------------------------------------------------------

    fn rebuildSidebar(self: *DocView) void {
        common.widgets.clear(self.sidebar_list);
        self.rows.clearRetainingCapacity();
        if (self.outline_arena) |*a| a.deinit();
        self.outline_arena = null;
        const s = self.session orelse return;
        self.outline_arena = std.heap.ArenaAllocator.init(self.allocator);
        const items = s.outline(self.outline_arena.?.allocator()) catch return;
        self.flatten(items, 0);
        for (self.rows.items, 0..) |row, i| self.addRow(row, i);
        if (self.rows.items.len == 0) {
            const hint = gtk.Label.new(common.tr("No bookmarks yet.\nPress Ctrl+D to bookmark a page."));
            hint.as(gtk.Widget).setMarginStart(12);
            hint.as(gtk.Widget).setMarginTop(12);
            hint.setXalign(0);
            self.sidebar_list.append(hint.as(gtk.Widget));
        }
    }

    fn flatten(self: *DocView, items: []const pdf.outline.Item, depth: usize) void {
        for (items) |it| {
            const open = self.expanded.contains(it.num) or (it.open and !self.expanded_touched.contains(it.num));
            self.rows.append(self.allocator, .{ .item = it, .depth = depth, .expanded = open }) catch return;
            if (open and it.children.len > 0) self.flatten(it.children, depth + 1);
        }
    }

    const RowToggle = struct { viewer: *DocView, num: u32 };

    fn addRow(self: *DocView, row: Row, index: usize) void {
        _ = index;
        const box = gtk.Box.new(.horizontal, 2);
        box.as(gtk.Widget).setMarginStart(@intCast(4 + row.depth * 14));
        if (row.item.children.len > 0) {
            const toggle = gtk.Button.newFromIconName(if (row.expanded) "pan-down-symbolic" else "pan-end-symbolic");
            toggle.setHasFrame(0);
            const t = self.allocator.create(RowToggle) catch return;
            t.* = .{ .viewer = self, .num = row.item.num };
            _ = gtk.Button.signals.clicked.connect(toggle, *RowToggle, &onToggleRow, t, .{});
            _ = gtk.Widget.signals.destroy.connect(toggle, *RowToggle, &onToggleDestroy, t, .{});
            box.append(toggle.as(gtk.Widget));
        } else {
            const pad = gtk.Box.new(.horizontal, 0);
            pad.as(gtk.Widget).setSizeRequest(26, -1);
            box.append(pad.as(gtk.Widget));
        }
        const label_text = self.allocator.dupeSentinel(u8, if (row.item.title.len > 0) row.item.title else "(untitled)", 0) catch return;
        defer self.allocator.free(label_text);
        const label = gtk.Label.new(label_text);
        label.setXalign(0);
        label.setEllipsize(.end);
        label.as(gtk.Widget).setHexpand(1);
        box.append(label.as(gtk.Widget));
        self.sidebar_list.append(box.as(gtk.Widget));
    }

    fn onToggleDestroy(_: *gtk.Button, t: *RowToggle) callconv(.c) void {
        app_allocator.destroy(t);
    }

    fn onToggleRow(_: *gtk.Button, t: *RowToggle) callconv(.c) void {
        const v = t.viewer;
        v.expanded_touched.put(v.allocator, t.num, {}) catch {};
        if (v.expanded.contains(t.num)) {
            _ = v.expanded.remove(t.num);
        } else v.expanded.put(v.allocator, t.num, {}) catch {};
        // Rebuild after this handler returns: it is the button being replaced.
        if (v.rebuild_idle == 0) v.rebuild_idle = glib.idleAdd(rebuildIdle, v);
    }

    fn rebuildIdle(data: ?*anyopaque) callconv(.c) c_int {
        const v: *DocView = @ptrCast(@alignCast(data.?));
        v.rebuild_idle = 0;
        v.rebuildSidebar();
        return 0;
    }

    fn onRowActivated(_: *gtk.ListBox, row: *gtk.ListBoxRow, self: *DocView) callconv(.c) void {
        const index: usize = @intCast(@max(0, row.getIndex()));
        if (index >= self.rows.items.len) return;
        const dest = self.rows.items[index].item.dest orelse return self.status.setText(common.tr("This bookmark has no destination."));
        self.goToDestination(dest);
    }

    fn selectedRow(self: *DocView) ?usize {
        const row = self.sidebar_list.getSelectedRow() orelse return null;
        const i: usize = @intCast(@max(0, row.getIndex()));
        return if (i < self.rows.items.len) i else null;
    }

    fn onAddBookmarkClicked(_: *gtk.Button, self: *DocView) callconv(.c) void {
        self.askBookmarkTitle(self.currentPage(), null);
    }

    fn onRemoveBookmarkClicked(_: *gtk.Button, self: *DocView) callconv(.c) void {
        const s = self.session orelse return;
        const i = self.selectedRow() orelse return self.status.setText(common.tr("Select a bookmark to remove."));
        s.removeBookmark(self.rows.items[i].item.num) catch |e| return self.editFailed(e);
        self.changed();
    }

    const BookmarkAsk = struct { viewer: *DocView, dialog: *gtk.Window, entry: *gtk.Entry, page: usize, top: ?f64 };

    fn askBookmarkTitle(self: *DocView, page: usize, top: ?f64) void {
        const dialog = gtk.Window.new();
        dialog.setTitle(common.tr("Add bookmark"));
        dialog.setTransientFor(self.window.as(gtk.Window));
        dialog.setModal(1);
        common.dialogs.closeOnEscape(dialog);
        dialog.setDefaultSize(340, -1);
        dialog.as(gtk.Widget).addCssClass("dkde");
        const box = gtk.Box.new(.vertical, 8);
        common.widgets.margins(box.as(gtk.Widget), 12);
        dialog.setChild(box.as(gtk.Widget));
        const entry = gtk.Entry.new();
        // A starting title: the text at the top of the page, or "Page N".
        var title_buf: [96:0]u8 = undefined;
        const suggestion = self.suggestTitle(page, &title_buf);
        entry.as(gtk.Editable).setText(suggestion);
        box.append(entry.as(gtk.Widget));
        const row = gtk.Box.new(.horizontal, 8);
        row.as(gtk.Widget).setHalign(.end);
        const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
        const ok = gtk.Button.newWithLabel(common.tr("Add"));
        ok.as(gtk.Widget).addCssClass("suggested-action");
        row.append(cancel.as(gtk.Widget));
        row.append(ok.as(gtk.Widget));
        box.append(row.as(gtk.Widget));
        const ask = self.allocator.create(BookmarkAsk) catch return;
        ask.* = .{ .viewer = self, .dialog = dialog, .entry = entry, .page = page, .top = top };
        _ = gtk.Button.signals.clicked.connect(cancel, *BookmarkAsk, &onBookmarkCancel, ask, .{});
        _ = gtk.Button.signals.clicked.connect(ok, *BookmarkAsk, &onBookmarkOk, ask, .{});
        _ = gtk.Entry.signals.activate.connect(entry, *BookmarkAsk, &onBookmarkActivate, ask, .{});
        _ = gtk.Widget.signals.destroy.connect(dialog, *BookmarkAsk, &onBookmarkDestroy, ask, .{});
        dialog.present();
        _ = entry.as(gtk.Widget).grabFocus();
    }

    fn suggestTitle(self: *DocView, page: usize, buf: *[96:0]u8) [:0]const u8 {
        const s = self.session orelse return "Page";
        const lay = s.layout(page) catch return std.fmt.bufPrintSentinel(buf, "Page {d}", .{page + 1}, 0) catch "Page";
        const first = std.mem.trim(u8, lay.text[0..@min(lay.text.len, 200)], " \n");
        const line_end = std.mem.indexOfScalar(u8, first, '\n') orelse first.len;
        const line = first[0..@min(line_end, 60)];
        if (line.len > 0) return std.fmt.bufPrintSentinel(buf, "{s}", .{line}, 0) catch "Page";
        return std.fmt.bufPrintSentinel(buf, "Page {d}", .{page + 1}, 0) catch "Page";
    }

    fn onBookmarkCancel(_: *gtk.Button, ask: *BookmarkAsk) callconv(.c) void {
        ask.dialog.destroy();
    }

    fn onBookmarkDestroy(_: *gtk.Window, ask: *BookmarkAsk) callconv(.c) void {
        app_allocator.destroy(ask);
    }

    fn submitBookmark(ask: *BookmarkAsk) void {
        const v = ask.viewer;
        const s = v.session orelse return;
        const title = v.allocator.dupe(u8, std.mem.span(ask.entry.as(gtk.Editable).getText())) catch return;
        defer v.allocator.free(title);
        const page = ask.page;
        const top = ask.top;
        ask.dialog.destroy();
        if (title.len == 0) return;
        s.addBookmark(page, title, top) catch |e| return v.editFailed(e);
        v.sidebar.as(gtk.Widget).setVisible(1);
        v.changed();
    }

    fn onBookmarkOk(_: *gtk.Button, ask: *BookmarkAsk) callconv(.c) void {
        submitBookmark(ask);
    }

    fn onBookmarkActivate(_: *gtk.Entry, ask: *BookmarkAsk) callconv(.c) void {
        submitBookmark(ask);
    }

    // ---- menu -----------------------------------------------------------------------------------------

    fn onSaveChosen(self: *DocView, files: []const *gio.File) void {
        if (files.len == 0) return;
        const file = files[0];
        const path = file.getPath() orelse return;
        defer glib.free(path);
        const s = self.session orelse return;
        if (!self.saveTo(std.mem.span(path), s)) return;
        // From now on the file is the one just written.
        if (self.allocator.dupeSentinel(u8, std.mem.span(path), 0)) |owned| {
            if (self.path) |old| self.allocator.free(old);
            self.path = owned;
            self.updateTitle();
        } else |_| {}
    }

    /// A menu action for this tab (opening and closing tabs belong to the window).
    fn organisePages(self: *DocView) void {
        const s = self.session orelse return;
        const path = self.path orelse return;
        organise.show(self.allocator, self.window.as(gtk.Window), s.bytes(), path, .{ .context = self.host, .open = openFromOrganiser, .before = organiserBefore, .wrote = organiserWrote }) catch |e| {
            const why: [:0]const u8 = switch (e) {
                error.Encrypted => common.tr("The pages of an encrypted file cannot be organised: the new file would not be protected."),
                error.TooManyPages => common.tr("This document has more pages than this window can handle."),
                else => common.tr("The window could not be opened."),
            };
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot organise the pages"), why);
        };
    }

    fn organiserBefore(context: *anyopaque, path: [:0]const u8) bool {
        const window: *Window = @ptrCast(@alignCast(context));
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        return window.mayWrite(null, common.fsio.linkTarget(path, &link_buf));
    }

    fn organiserWrote(context: *anyopaque, path: [:0]const u8) void {
        const window: *Window = @ptrCast(@alignCast(context));
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        window.wrote(null, common.fsio.linkTarget(path, &link_buf));
    }

    fn openFromOrganiser(context: *anyopaque, path: [:0]const u8) void {
        const window: *Window = @ptrCast(@alignCast(context));
        window.openFile(path);
    }

    // ---- stamps and watermarks --------------------------------------------------

    fn askStamp(self: *DocView) void {
        const s = self.session orelse return;
        if (!s.canEdit()) return self.editFailed(error.CannotEdit);
        stampdialog.show(self.allocator, self.window.as(gtk.Window), .{ .context = self.host, .apply = applyStamp }) catch {};
    }

    /// Takes the window, not the document: it works on the tab that is showing.
    fn applyStamp(context: *anyopaque, choice: stampdialog.Choice) bool {
        const window: *Window = @ptrCast(@alignCast(context));
        const self = window.active() orelse return true;
        const s = self.session orelse return true;
        const parent = self.window.as(gtk.Window);
        const title = common.tr("Cannot add the stamp");
        const indices = stamp_mod.parsePages(self.allocator, choice.pages, s.pageCount()) catch {
            common.dialogs.showError(parent, title, common.tr("Write the pages as numbers and ranges, for example 1-3, 5, within this document."));
            return false;
        };
        defer self.allocator.free(indices);
        var file: ?[]u8 = null;
        defer if (file) |bytes| self.allocator.free(bytes);
        var spec: stamp_mod.Spec = .{
            .what = undefined,
            .opacity = choice.opacity,
            .under = choice.under,
        };
        if (choice.text) |text| {
            spec.what = .{ .text = text };
        } else {
            file = common.fsio.readFile(self.allocator, choice.image_path, 64 << 20) catch null;
            const bytes = file orelse {
                common.dialogs.showError(parent, title, common.tr("The picture file cannot be read (64 MiB at most)."));
                return false;
            };
            spec.what = .{ .image = .{ .file = bytes, .position = choice.position, .width = choice.width } };
        }
        s.addStamp(indices, spec) catch |e| {
            std.log.warn("stamp not added: {s}", .{@errorName(e)});
            const why: [:0]const u8 = switch (e) {
                error.EmptyText => common.tr("Write the text to put on the pages."),
                error.Unsupported, error.UnsupportedImage, error.BadImage => common.tr("This kind of picture is not supported. PNG and JPEG work."),
                error.TooBig, error.TooLarge => common.tr("The picture is too large."),
                error.NoFont, error.MissingGlyph => common.tr("No installed font that can be embedded in a PDF has all of these characters."),
                else => common.tr("The change could not be made."),
            };
            common.dialogs.showError(parent, title, why);
            return false;
        };
        self.changed();
        if (choice.text) |text| self.warnShaping(text);
        return true;
    }

    // ---- printing -------------------------------------------------------------------------------

    /// Prints the document as it is on screen, with the annotations and form
    /// values added (saved or not), through our own print window: a printer,
    /// a PDF file, page ranges, copies. Each page is fitted to the paper and
    /// centred; landscape pages turn the paper.
    fn printDocument(self: *DocView) void {
        if (self.session == null) return;
        // Each page sets its own paper (`onPrintPageSetup`), so paper and orientation are not asked.
        common.printdialog.show(.{
            .parent = self.window.as(gtk.Window),
            .n_pages = @intCast(self.pages),
            .settings = print_settings,
            .page_setup = false,
            .file_name = "document.pdf",
        }, DocView, onPrintAnswer, self);
    }

    fn onPrintAnswer(self: *DocView, answer: ?common.printdialog.Answer) void {
        const chosen = answer orelse return;
        if (self.session == null) return;
        const op = gtk.PrintOperation.new();
        defer op.as(gobject.Object).unref();
        op.setNPages(@intCast(self.pages));
        op.setUnit(.points);
        if (self.path) |p| {
            var buf: [256]u8 = undefined;
            op.setJobName(std.fmt.bufPrintSentinel(&buf, "{s}", .{std.fs.path.basename(p)}, 0) catch "PDF");
        }
        _ = gtk.PrintOperation.signals.request_page_setup.connect(op, *DocView, &onPrintPageSetup, self, .{});
        _ = gtk.PrintOperation.signals.draw_page.connect(op, *DocView, &onPrintPage, self, .{});
        // Not asynchronous: the pages are drawn before run returns, so the tab (and its document) stay open.
        var err: ?*glib.Error = null;
        const result = chosen.run(op, self.window.as(gtk.Window), &err);
        if (err) |e| {
            defer e.free();
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot print"), if (e.f_message) |m| std.mem.span(m) else "");
            return;
        }
        if (result == .apply) {
            // What was chosen is offered again at the next print.
            if (print_settings) |old| old.as(gobject.Object).unref();
            print_settings = @ptrCast(chosen.settings.as(gobject.Object).ref());
        }
    }

    fn onPrintPageSetup(_: *gtk.PrintOperation, _: *gtk.PrintContext, page_nr: c_int, setup: *gtk.PageSetup, self: *DocView) callconv(.c) void {
        const page: usize = @intCast(page_nr);
        if (page >= self.page_points.len) return;
        const size = self.page_points[page];
        setup.setOrientation(if (size.w > size.h) .landscape else .portrait);
    }

    fn onPrintPage(op: *gtk.PrintOperation, context: *gtk.PrintContext, page_nr: c_int, self: *DocView) callconv(.c) void {
        const s = self.session orelse return;
        const page: usize = @intCast(page_nr);
        if (page >= self.page_points.len) return;
        const cr = context.getCairoContext();
        const pw = context.getWidth();
        const ph = context.getHeight();
        const size = self.page_points[page];
        if (size.w <= 0 or size.h <= 0) return;
        const fit = @min(pw / size.w, ph / size.h);
        // The page is drawn away from this process, as pixels, then put on the
        // paper: at a resolution that is good for print (the paper is `pw` by
        // `ph` units of 1/72 inch, or finer) but bounded in memory.
        const dots = std.math.clamp(@min(3000.0 / @max(size.w * fit, 1), 3000.0 / @max(size.h * fit, 1)), 1.0, 4.0);
        const img_w: c_int = @intFromFloat(@ceil(size.w * fit * dots));
        const img_h: c_int = @intFromFloat(@ceil(size.h * fit * dots));
        const sf = cairo.Surface.imageCreate(.argb32, img_w, img_h);
        defer sf.destroy();
        const pcr = cairo.Context.create(sf);
        defer pcr.destroy();
        pcr.setSourceRgb(1, 1, 1);
        pcr.paint();
        if (!isolate.renderPage(s.doc, page, pcr, fit * dots, &self.diag)) {
            // Blank sheets are not printed as if they were the document.
            op.cancel();
            return common.dialogs.showError(self.window.as(gtk.Window), common.tr("Printing stopped"), common.tr("A page could not be drawn, so the print was cancelled."));
        }
        sf.flush();
        cr.save();
        defer cr.restore();
        cr.translate((pw - size.w * fit) / 2, (ph - size.h * fit) / 2);
        cr.scale(1 / dots, 1 / dots);
        cr.setSourceSurface(sf, 0, 0);
        cr.paint();
    }

    fn perform(self: *DocView, action: []const u8) void {
        const eql = std.mem.eql;
        if (eql(u8, action, "save")) {
            if (self.session != null) _ = self.save();
            return;
        }
        if (eql(u8, action, "print")) return self.printDocument();
        if (eql(u8, action, "organise")) return self.organisePages();
        if (eql(u8, action, "save-as")) {
            if (self.session == null) return;
            return common.filepicker.show(.{ .kind = .save, .parent = self.window.as(gtk.Window) }, DocView, onSaveChosen, self);
        }
        if (eql(u8, action, "reload")) return self.askReload();
        if (eql(u8, action, "find")) return self.focusSearch();
        if (self.book) |b| return b.perform(action);
        if (eql(u8, action, "ocr")) return self.startOcr();
        if (eql(u8, action, "undo")) {
            const s = self.session orelse return;
            s.undo() catch return self.status.setText(common.tr("Nothing to undo."));
            return self.changed();
        }
        if (eql(u8, action, "copy")) return self.copySelection();
        if (eql(u8, action, "copy-text")) return self.copyPageText();
        if (eql(u8, action, "select-all")) {
            const s = self.session orelse return;
            const page = self.currentPage();
            const lay = s.layout(page) catch return;
            self.sel_page = page;
            self.sel_start = 0;
            self.sel_end = @intCast(lay.text.len);
            return self.area.as(gtk.Widget).queueDraw();
        }
        if (eql(u8, action, "find-next")) return self.step(true);
        if (eql(u8, action, "find-prev")) return self.step(false);
        if (eql(u8, action, "highlight")) return self.markSelection(.highlight);
        if (eql(u8, action, "underline")) return self.markSelection(.underline);
        if (eql(u8, action, "strikeout")) return self.markSelection(.strikeout);
        if (eql(u8, action, "add-note")) {
            // At the top left of what is on screen, where there is room.
            const page = self.currentPage();
            const act = self.allocator.create(Act) catch return;
            act.* = .{ .viewer = self, .action = .add_note, .page = page, .x = 40, .y = 40 };
            return self.openTextDialog(act, common.tr("New note"), "", false);
        }
        if (eql(u8, action, "stamp")) return self.askStamp();
        if (eql(u8, action, "reset-form")) return self.resetForm(null);
        if (eql(u8, action, "flatten-form")) return self.askToFlatten();
        if (eql(u8, action, "signatures")) return self.showSignatures();
        if (eql(u8, action, "add-bookmark")) return self.askBookmarkTitle(self.currentPage(), null);
        if (eql(u8, action, "toggle-sidebar")) {
            const w = self.sidebar.as(gtk.Widget);
            return w.setVisible(@intFromBool(w.getVisible() == 0));
        }
        if (eql(u8, action, "toggle-fields")) {
            self.show_fields = !self.show_fields;
            return self.area.as(gtk.Widget).queueDraw();
        }
        if (eql(u8, action, "tool-ink")) return self.setTool(if (self.tool == .ink) .select else .ink);
        if (eql(u8, action, "tool-text")) return self.setTool(if (self.tool == .text_box) .select else .text_box);
        if (eql(u8, action, "pen-color")) return self.choosePenColor();
        if (eql(u8, action, "rotate-left")) return self.rotate(false);
        if (eql(u8, action, "rotate-right")) return self.rotate(true);
        if (eql(u8, action, "toggle-dual")) return self.setMode(.{ .dual = !self.mode.dual, .cover = self.mode.cover });
        if (eql(u8, action, "toggle-cover")) return self.setMode(.{ .dual = self.mode.dual or !self.mode.cover, .cover = !self.mode.cover });
        if (eql(u8, action, "zoom-in")) return self.setZoom(layout_mod.stepZoom(self.zoom, true));
        if (eql(u8, action, "zoom-out")) return self.setZoom(layout_mod.stepZoom(self.zoom, false));
        if (eql(u8, action, "zoom-100")) return self.setZoom(1.0);
        if (eql(u8, action, "fit-width")) {
            self.fit = .width;
            return self.relayout();
        }
        if (eql(u8, action, "fit-page")) {
            self.fit = .page;
            return self.relayout();
        }
        if (eql(u8, action, "first")) return self.scrollToPage(0);
        if (eql(u8, action, "last")) return self.scrollToPage(self.pages -| 1);
        if (eql(u8, action, "prev")) return self.scrollToPage(self.currentPage() -| 1);
        if (eql(u8, action, "next")) return self.scrollToPage(@min(self.pages -| 1, self.currentPage() + 1));
    }

    fn focusSearch(self: *DocView) void {
        _ = self.search.as(gtk.Widget).grabFocus();
    }
};

/// What the recent documents are picked by.
const recent_types = [_][]const u8{
    "application/pdf",
    "application/epub+zip",
    "application/x-mobipocket-ebook",
    "application/vnd.amazon.mobi8-ebook",
    "application/x-mobi8-ebook",
    "application/vnd.amazon.ebook",
    "application/x-fictionbook+xml",
    "application/x-zip-compressed-fb2",
    "application/vnd.comicbook+zip",
    "application/x-cbz",
    "application/vnd.comicbook-rar",
    "application/x-cbr",
    "application/x-cb7",
    "application/x-cbt",
};

/// One window: the menu, the toolbar and a notebook with one tab per open PDF.
const Window = struct {
    allocator: std.mem.Allocator,
    window: *gtk.ApplicationWindow,
    notebook: *gtk.Notebook,
    page_spin: *gtk.SpinButton,
    page_total: *gtk.Label,
    zoom_label: *gtk.Label,
    search: *gtk.SearchEntry,
    status: *gtk.Label,
    tabs: std.ArrayList(*DocView) = .empty,
    /// The label of each tab, in the same order as `tabs`.
    labels: std.ArrayList(*gtk.Label) = .empty,
    /// The data of each tab's close button, owned here (GTK does not destroy a
    /// notebook's tab labels with the window), in the same order as `tabs`.
    closers: std.ArrayList(*TabClose) = .empty,
    /// The PDFs opened lately (newest first, at most `recent_shown`), from
    /// the desktop's shared recent-files list.
    recent: std.ArrayList([:0]u8) = .empty,
    recent_handler: c_ulong = 0,
    switch_handler: c_ulong = 0,
    /// The window is closing: its widgets are going, one after another.
    closing: bool = false,
    /// Set while a tab writes its page into the shared page box, so that
    /// does not scroll: not again, and not the tab being left (the box changes
    /// while the notebook still reports that one as showing).
    syncing: bool = false,
    menu_bar: *gtk.Widget = undefined,
    toolbar: *gtk.Widget = undefined,
    /// Pages drawn with their colours inverted (light text on black).
    night: bool = false,
    screen: Screen = .normal,
    /// The tab's fit and zoom before a presentation, to return to.
    saved_fit: Fit = .width,
    saved_zoom: f64 = 1.0,
    sidebar_was_visible: bool = false,
    restore_page: usize = 0,
    /// The pending `onRestoreLayout`, or 0.
    restore_timer: c_uint = 0,

    const Screen = enum { normal, full, presentation };

    pub fn create(allocator: std.mem.Allocator, app: *gtk.Application) !*Window {
        app_allocator = allocator;
        const self = try allocator.create(Window);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .window = gtk.ApplicationWindow.new(app),
            .notebook = gtk.Notebook.new(),
            .page_spin = gtk.SpinButton.newWithRange(1, 1, 1),
            .page_total = gtk.Label.new("/ 0"),
            .zoom_label = gtk.Label.new("100%"),
            .search = gtk.SearchEntry.new(),
            .status = gtk.Label.new(""),
        };
        const window = self.window.as(gtk.Window);
        window.setTitle(common.tr("PDF Viewer"));
        window.setDefaultSize(1000, 740);
        self.window.as(gtk.Widget).addCssClass("dkde");
        _ = common.header.create(window, "application-pdf", true);

        const mb = common.menubar;
        const menus = [_]mb.Menu{
            .{ .label = "_File", .entries = &.{
                mb.item(common.tr("New _Tab"), "new-tab", "<Control>t"),
                mb.item(common.tr("_Open…"), "open", "<Control>o"),
                mb.dynamic("Open _Recent", "recent"),
                mb.item(common.tr("_Save"), "save", "<Control>s"),
                mb.item(common.tr("Save _As…"), "save-as", "<Control><Shift>s"),
                mb.item(common.tr("Organise Pa_ges…"), "organise", null),
                mb.item(common.tr("Signat_ures…"), "signatures", null),
                mb.item(common.tr("_Print…"), "print", "<Control>p"),
                mb.item(common.tr("Recognise _Text (OCR)"), "ocr", null),
                mb.item(common.tr("_Reload"), "reload", "F5"),
                .separator,
                mb.item(common.tr("_Close Tab"), "close-tab", "<Control>w"),
                mb.item(common.tr("E_xit"), "close", "<Control>q"),
            } },
            .{ .label = "_Edit", .entries = &.{
                mb.item(common.tr("_Undo"), "undo", "<Control>z"),
                .separator,
                mb.item(common.tr("_Copy"), "copy", "<Control>c"),
                mb.item(common.tr("Copy page _text"), "copy-text", null),
                mb.item(common.tr("Select _all on page"), "select-all", "<Control>a"),
                .separator,
                mb.item(common.tr("_Find…"), "find", "<Control>f"),
                mb.item(common.tr("Find _Next"), "find-next", "F3"),
                mb.item(common.tr("Find _Previous"), "find-prev", "<Shift>F3"),
            } },
            .{ .label = "_Annotate", .entries = &.{
                mb.item(common.tr("_Highlight selection"), "highlight", "<Control>h"),
                mb.item(common.tr("_Underline selection"), "underline", "<Control>u"),
                mb.item(common.tr("S_trike out selection"), "strikeout", null),
                mb.item(common.tr("Add _note…"), "add-note", "<Control>m"),
                .separator,
                mb.check(common.tr("_Draw"), "tool-ink", false),
                mb.check(common.tr("Te_xt Box"), "tool-text", false),
                mb.item(common.tr("Annotation _Colour…"), "pen-color", null),
                .separator,
                mb.item(common.tr("Add _bookmark here"), "add-bookmark", "<Control>d"),
                mb.item(common.tr("Stam_p or Watermark…"), "stamp", null),
                .separator,
                mb.item(common.tr("_Reset Form"), "reset-form", null),
                mb.item(common.tr("_Flatten Form…"), "flatten-form", null),
            } },
            .{ .label = "_View", .entries = &.{
                mb.item(common.tr("Zoom _In"), "zoom-in", "<Control>plus"),
                mb.item(common.tr("Zoom _Out"), "zoom-out", "<Control>minus"),
                mb.item(common.tr("_Actual size"), "zoom-100", "<Control>0"),
                .separator,
                mb.item(common.tr("Fit _width"), "fit-width", null),
                mb.item(common.tr("Fit _page"), "fit-page", null),
                .separator,
                mb.item(common.tr("Rotate _Left"), "rotate-left", "<Control>Left"),
                mb.item(common.tr("Rotate _Right"), "rotate-right", "<Control>Right"),
                mb.check(common.tr("_Two Pages"), "toggle-dual", false),
                mb.check(common.tr("First Page _Alone"), "toggle-cover", false),
                .separator,
                mb.item(common.tr("_Sidebar"), "toggle-sidebar", "F9"),
                mb.check(common.tr("_Night Mode"), "toggle-night", false),
                mb.item(common.tr("F_ull Screen"), "full-screen", "F11"),
                mb.item(common.tr("_Presentation"), "presentation", "<Control><Shift>p"),
                mb.check(common.tr("Show form _fields"), "toggle-fields", true),
                .separator,
                mb.item(common.tr("_Next Tab"), "next-tab", "<Control>Page_Down"),
                mb.item(common.tr("_Previous Tab"), "prev-tab", "<Control>Page_Up"),
            } },
            .{ .label = "_Go", .entries = &.{
                mb.item(common.tr("_First page"), "first", "Home"),
                mb.item(common.tr("_Previous page"), "prev", "<Alt>Left"),
                mb.item(common.tr("_Next page"), "next", "<Alt>Right"),
                mb.item(common.tr("_Last page"), "last", "End"),
            } },
        };
        const menu_bar = mb.build(app, self.window, &menus, Window, onMenubarAction, self);
        // Open Recent's items carry the file's path.
        const string_type = glib.VariantType.new("s");
        defer string_type.free();
        const open_recent = gio.SimpleAction.new("open-recent", string_type);
        _ = gio.SimpleAction.signals.activate.connect(open_recent, *Window, &onOpenRecent, self, .{});
        self.window.as(gio.ActionMap).addAction(open_recent.as(gio.Action));
        open_recent.as(gobject.Object).unref();
        self.loadRecent();
        self.recent_handler = gtk.RecentManager.signals.changed.connect(gtk.RecentManager.getDefault(), *Window, &onRecentChanged, self, .{});

        // Toolbar: page, zoom, search (they act on the tab that is showing).
        const toolbar = gtk.Box.new(.horizontal, 8);
        toolbar.as(gtk.Widget).addCssClass("dkde-toolbar");
        _ = gtk.SpinButton.signals.value_changed.connect(self.page_spin, *Window, &onPageSpin, self, .{});
        toolbar.append(gtk.Label.new(common.tr("Page")).as(gtk.Widget));
        toolbar.append(self.page_spin.as(gtk.Widget));
        toolbar.append(self.page_total.as(gtk.Widget));
        // Marking up text is something done all the time: buttons here, not only in a menu.
        const marks = gtk.Box.new(.horizontal, 0);
        marks.as(gtk.Widget).addCssClass("linked");
        marks.as(gtk.Widget).setMarginStart(12);
        marks.append(zoomButton(self, common.tr("Highlight"), common.tr("Highlight the selected text (Ctrl+H)"), onToolHighlight));
        marks.append(zoomButton(self, common.tr("Underline"), common.tr("Underline the selected text"), onToolUnderline));
        marks.append(zoomButton(self, common.tr("Strike out"), common.tr("Strike out the selected text"), onToolStrikeout));
        toolbar.append(marks.as(gtk.Widget));
        const spacer = gtk.Box.new(.horizontal, 0);
        spacer.as(gtk.Widget).setHexpand(1);
        toolbar.append(spacer.as(gtk.Widget));
        toolbar.append(zoomButton(self, "\u{2212}", common.tr("Zoom out"), onZoomOut));
        toolbar.append(self.zoom_label.as(gtk.Widget));
        toolbar.append(zoomButton(self, "+", common.tr("Zoom in"), onZoomIn));
        self.search.setPlaceholderText(common.tr("Search"));
        self.search.as(gtk.Widget).setSizeRequest(200, -1);
        _ = gtk.SearchEntry.signals.activate.connect(self.search, *Window, &onSearchActivate, self, .{});
        _ = gtk.SearchEntry.signals.next_match.connect(self.search, *Window, &onNextMatch, self, .{});
        _ = gtk.SearchEntry.signals.previous_match.connect(self.search, *Window, &onPrevMatch, self, .{});
        toolbar.append(self.search.as(gtk.Widget));

        self.notebook.setScrollable(1);
        // Kept until `onDestroy`, to take its handler off.
        _ = self.notebook.as(gobject.Object).ref();
        self.notebook.as(gtk.Widget).setVexpand(1);
        self.switch_handler = gtk.Notebook.signals.switch_page.connect(self.notebook, *Window, &onSwitchPage, self, .{ .after = true });

        self.status.setXalign(0);
        self.status.as(gtk.Widget).addCssClass("dkde-statusbar");

        self.menu_bar = menu_bar.as(gtk.Widget);
        self.toolbar = toolbar.as(gtk.Widget);
        // It moves between the tabs' pages, and one of those may be closed under it.
        _ = self.toolbar.as(gobject.Object).refSink();
        // Keys for full screen and presentations, before the page sees them.
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Window, &onScreenKey, self, .{});
        self.window.as(gtk.Widget).addController(keys.as(gtk.EventController));

        const root = gtk.Box.new(.vertical, 0);
        root.append(menu_bar.as(gtk.Widget));
        root.append(self.notebook.as(gtk.Widget));
        root.append(self.status.as(gtk.Widget));
        window.setChild(root.as(gtk.Widget));

        // PDFs dropped anywhere on the window open in tabs.
        const drop = gtk.DropTarget.new(gdk.FileList.getGObjectType(), .{ .copy = true });
        _ = gtk.DropTarget.signals.drop.connect(drop, *Window, &onDropFiles, self, .{});
        root.as(gtk.Widget).addController(drop.as(gtk.EventController));

        _ = gtk.Window.signals.close_request.connect(window, *Window, &onCloseRequest, self, .{});
        _ = gtk.Widget.signals.destroy.connect(self.window, *Window, &onDestroy, self, .{});
        _ = self.newTab() catch return error.OutOfMemory;
        return self;
    }

    pub fn present(self: *Window) void {
        self.window.as(gtk.Window).present();
        // Every file named on the command line opens in its own tab.
        for (common.runapp.args) |arg| self.openArg(std.mem.span(arg));
    }

    /// Opens a command-line argument: a path or a file:// URI.
    fn openArg(self: *Window, arg: []const u8) void {
        if (arg.len > 0 and arg[0] == '-') return;
        const file = gio.File.newForCommandlineArg(@ptrCast(arg.ptr));
        defer file.as(gobject.Object).unref();
        const path = file.getPath() orelse return;
        defer glib.free(path);
        self.openFile(std.mem.span(path));
    }

    // ---- recent documents ---------------------------------------------------------------------------

    /// Reads the PDFs opened lately from the desktop's recent-files list
    /// (shared with Files and other programs), then shows them in Open Recent
    /// and on the start page of empty tabs.
    fn loadRecent(self: *Window) void {
        for (self.recent.items) |p| self.allocator.free(p);
        self.recent.clearRetainingCapacity();

        const Found = struct { path: [:0]u8, when: i64 };
        var found: std.ArrayList(Found) = .empty;
        defer found.deinit(self.allocator);
        // The first `moved` paths go to `recent`; the rest are freed here.
        var moved: usize = 0;
        defer for (found.items[moved..]) |f| self.allocator.free(f.path);
        var node: ?*glib.List = gtk.RecentManager.getDefault().getItems();
        const head = node;
        while (node) |n| : (node = n.f_next) {
            const info: *gtk.RecentInfo = @ptrCast(@alignCast(n.f_data orelse continue));
            defer info.unref();
            const mime = std.mem.span(info.getMimeType());
            for (recent_types) |t| {
                if (std.mem.eql(u8, mime, t)) break;
            } else continue;
            const file = gio.File.newForUri(info.getUri());
            defer file.as(gobject.Object).unref();
            const path = file.getPath() orelse continue;
            defer glib.free(path);
            if (!common.fsio.exists(std.mem.span(path))) continue;
            const owned = self.allocator.dupeSentinel(u8, std.mem.span(path), 0) catch continue;
            found.append(self.allocator, .{ .path = owned, .when = info.getModified().toUnix() }) catch self.allocator.free(owned);
        }
        if (head) |h| h.free();

        std.mem.sort(Found, found.items, {}, struct {
            fn newer(_: void, a: Found, b: Found) bool {
                return a.when > b.when;
            }
        }.newer);
        for (found.items) |f| {
            if (moved >= recent_shown) break;
            self.recent.append(self.allocator, f.path) catch break;
            moved += 1;
        }

        if (common.menubar.submenu(self.window, "recent")) |menu| {
            menu.removeAll();
            for (self.recent.items) |path| {
                var buf: [300]u8 = undefined;
                // A "_" in a name would become a mnemonic: double it.
                const label = mnemonicSafe(&buf, std.fs.path.basename(path));
                const it = gio.MenuItem.new(label, null);
                defer it.as(gobject.Object).unref();
                it.setActionAndTargetValue("win.open-recent", glib.Variant.newString(path));
                menu.appendItem(it);
            }
        }
        for (self.tabs.items) |t| if (t.isEmpty()) t.fillStart();
    }

    fn mnemonicSafe(buf: []u8, name: []const u8) [:0]const u8 {
        var n: usize = 0;
        for (name) |c| {
            if (n + 3 >= buf.len) break;
            buf[n] = c;
            n += 1;
            if (c == '_') {
                buf[n] = '_';
                n += 1;
            }
        }
        buf[n] = 0;
        return buf[0..n :0];
    }

    /// Adds `path` to the desktop's recent files (the list then changes and
    /// is read again).
    fn noteRecent(_: *Window, path: [:0]const u8) void {
        const file = gio.File.newForPath(path);
        defer file.as(gobject.Object).unref();
        const uri = file.getUri();
        defer glib.free(uri);
        _ = gtk.RecentManager.getDefault().addItem(uri);
    }

    fn onRecentChanged(_: *gtk.RecentManager, self: *Window) callconv(.c) void {
        self.loadRecent();
    }

    fn onOpenRecent(_: *gio.SimpleAction, param: ?*glib.Variant, self: *Window) callconv(.c) void {
        const v = param orelse return;
        var len: usize = 0;
        const path = self.allocator.dupeSentinel(u8, std.mem.span(v.getString(&len)), 0) catch return;
        defer self.allocator.free(path);
        if (!common.fsio.exists(path)) {
            common.dialogs.showError(self.window.as(gtk.Window), common.tr("Cannot open the file"), common.tr("The file is no longer there."));
            return;
        }
        self.openFile(path);
    }

    fn onDropFiles(_: *gtk.DropTarget, value: *gobject.Value, _: f64, _: f64, self: *Window) callconv(.c) c_int {
        const boxed = value.getBoxed() orelse return 0;
        const list: *gdk.FileList = @ptrCast(@alignCast(boxed));
        var opened = false;
        var node: ?*glib.SList = list.getFiles();
        const head = node;
        while (node) |n| : (node = n.f_next) {
            const f: *gio.File = @ptrCast(@alignCast(n.f_data orelse continue));
            const path = f.getPath() orelse continue;
            defer glib.free(path);
            self.openFile(std.mem.span(path));
            opened = true;
        }
        if (head) |h| h.free();
        return @intFromBool(opened);
    }

    fn zoomButton(self: *Window, icon: [:0]const u8, tip: [:0]const u8, comptime handler: fn (*gtk.Button, *Window) callconv(.c) void) *gtk.Widget {
        const b = gtk.Button.newWithLabel(icon);
        b.as(gtk.Widget).setTooltipText(tip);
        _ = gtk.Button.signals.clicked.connect(b, *Window, &handler, self, .{});
        return b.as(gtk.Widget);
    }

    fn onDestroy(_: *gtk.ApplicationWindow, self: *Window) callconv(.c) void {
        // The notebook can outlive this: taking its pages away "switches" tabs.
        gobject.signalHandlerDisconnect(self.notebook.as(gobject.Object), self.switch_handler);
        self.notebook.as(gobject.Object).unref();
        self.toolbar.as(gobject.Object).unref();
        // The recent-files list outlives the window.
        if (self.recent_handler != 0) gobject.signalHandlerDisconnect(gtk.RecentManager.getDefault().as(gobject.Object), self.recent_handler);
        for (self.recent.items) |p| self.allocator.free(p);
        self.recent.deinit(self.allocator);
        if (self.restore_timer != 0) _ = glib.Source.remove(self.restore_timer);
        OcrJob.quitting = true;
        for (self.tabs.items) |t| t.deinit();
        OcrJob.waitForStopped();
        self.tabs.deinit(self.allocator);
        self.labels.deinit(self.allocator);
        for (self.closers.items) |c| self.allocator.destroy(c);
        self.closers.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// The tab that is showing.
    fn active(self: *const Window) ?*DocView {
        const n = self.notebook.getCurrentPage();
        if (n < 0 or @as(usize, @intCast(n)) >= self.tabs.items.len) return null;
        return self.tabs.items[@intCast(n)];
    }

    // ---- tabs ------------------------------------------------------------------------------------

    const TabClose = struct { window: *Window, doc: *DocView };

    fn newTab(self: *Window) !*DocView {
        const doc = try DocView.create(self.allocator, self);
        errdefer doc.deinit();
        const label = gtk.Label.new(common.tr("New tab"));
        label.setEllipsize(.end);
        label.setMaxWidthChars(24);
        const close = gtk.Button.newFromIconName("window-close-symbolic");
        close.setHasFrame(0);
        close.as(gtk.Widget).setTooltipText(common.tr("Close tab"));
        const head = gtk.Box.new(.horizontal, 4);
        head.append(label.as(gtk.Widget));
        head.append(close.as(gtk.Widget));
        const tc = try self.allocator.create(TabClose);
        errdefer self.allocator.destroy(tc);
        tc.* = .{ .window = self, .doc = doc };
        _ = gtk.Button.signals.clicked.connect(close, *TabClose, &onTabCloseClicked, tc, .{});
        try self.tabs.append(self.allocator, doc);
        errdefer _ = self.tabs.pop();
        try self.labels.append(self.allocator, label);
        errdefer _ = self.labels.pop();
        try self.closers.append(self.allocator, tc);
        doc.page.append(doc.stack.as(gtk.Widget));
        const index = self.notebook.appendPage(doc.widget(), head.as(gtk.Widget));
        self.notebook.setTabReorderable(doc.widget(), 0);
        self.notebook.setCurrentPage(index);
        return doc;
    }

    fn onTabCloseClicked(_: *gtk.Button, tc: *TabClose) callconv(.c) void {
        tc.window.closeTab(tc.doc);
    }

    fn indexOf(self: *const Window, doc: *const DocView) ?usize {
        for (self.tabs.items, 0..) |t, i| if (t == doc) return i;
        return null;
    }

    /// Closes a tab, asking first when it has changes that are not saved.
    fn closeTab(self: *Window, doc: *DocView) void {
        if (doc.isDirty()) {
            const ask = self.allocator.create(CloseAsk) catch return;
            ask.* = .{ .window = self, .doc = doc };
            return common.dialogs.chooseWithDefault(self.window.as(gtk.Window), common.tr("Save the changes to this PDF?"), common.tr("Your annotations, bookmarks and form entries are not saved yet."), &.{ "Save", "Discard", "Cancel" }, 2, 0, CloseAsk, onCloseAskChoice, ask);
        }
        self.removeTab(doc);
    }

    const CloseAsk = struct { window: *Window, doc: *DocView };

    fn onCloseAskChoice(ask: *CloseAsk, choice: c_int) void {
        const self = ask.window;
        const doc = ask.doc;
        self.allocator.destroy(ask);
        // The tab may have gone while the question was open.
        if (self.indexOf(doc) == null) return;
        switch (choice) {
            0 => if (doc.save()) self.removeTab(doc),
            1 => self.removeTab(doc),
            else => {},
        }
    }

    fn removeTab(self: *Window, doc: *DocView) void {
        const i = self.indexOf(doc) orelse return;
        doc.rememberPlace();
        // The last tab is emptied, not removed: the window always shows something.
        if (self.tabs.items.len == 1) {
            if (doc.isEmpty()) return;
            doc.closePopups();
            self.dropTab(i);
            doc.deinit();
            _ = self.newTab() catch return;
            return;
        }
        doc.closePopups();
        self.dropTab(i);
        doc.deinit();
    }

    /// Takes tab `i` out of the notebook and the window's lists. It runs from the
    /// tab's close button, so its data is freed only after the page is gone.
    fn dropTab(self: *Window, i: usize) void {
        const doc = self.tabs.orderedRemove(i);
        _ = self.labels.orderedRemove(i);
        const tc = self.closers.orderedRemove(i);
        if (self.toolbar.getParent() == doc.page.as(gtk.Widget)) doc.page.remove(self.toolbar);
        self.notebook.removePage(@intCast(i));
        self.allocator.destroy(tc);
    }

    /// Opens `path` in the empty tab that is showing, or in a new tab. A file
    /// that is open already is shown, not opened twice.
    /// Whether `path` may be written by `writer` (null: the organiser): not while
    /// another tab holds the same file with changes that are not saved, for
    /// whichever of the two saved last would silently win.
    fn mayWrite(self: *Window, writer: ?*DocView, path: []const u8) bool {
        for (self.tabs.items) |t| {
            if (t == writer or t.session == null) continue;
            const p = t.path orelse continue;
            if (!pageops.sameFile(common.fsio.io(), p, path)) continue;
            if (!t.isDirty()) continue;
            const parent = if (writer) |w| w.window.as(gtk.Window) else t.window.as(gtk.Window);
            common.dialogs.showError(parent, common.tr("Cannot save the file"), common.tr("That file is open in another tab with changes that are not saved. Save or close that tab first."));
            return false;
        }
        return true;
    }

    /// `path` was written: a tab that shows the file without changes of its own
    /// reads it again, so that it does not show (and later save) the old one.
    fn wrote(self: *Window, writer: ?*DocView, path: []const u8) void {
        for (self.tabs.items) |t| {
            if (t == writer or t.session == null or t.isDirty()) continue;
            const p = t.path orelse continue;
            if (pageops.sameFile(common.fsio.io(), p, path)) t.reload();
        }
    }

    fn openFile(self: *Window, path: [:0]const u8) void {
        for (self.tabs.items, 0..) |t, i| {
            const p = t.path orelse continue;
            if (t.isEmpty() or !std.mem.eql(u8, p, path)) continue;
            // An empty tab that was opened just to pick the file goes away.
            if (self.active()) |a| if (a != t and a.isEmpty()) self.removeTab(a);
            self.notebook.setCurrentPage(@intCast(self.indexOf(t) orelse i));
            return;
        }
        var doc = self.active() orelse return;
        if (!doc.isEmpty()) doc = self.newTab() catch return;
        const result = doc.openPath(path, null);
        if (result == .failed and self.tabs.items.len > 1) self.removeTab(doc);
    }

    /// The tab's label and, for the tab that is showing, the window title.
    fn refreshTitles(self: *Window, doc: *DocView) void {
        const i = self.indexOf(doc) orelse return;
        const name: []const u8 = if (doc.path) |p| std.fs.path.basename(p) else "New tab";
        var buf: [300]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ if (doc.isDirty()) "* " else "", name }, 0) catch return;
        const label = self.labels.items[i];
        label.setText(text);
        // Keep the name readable: the notebook would shrink the label to "…".
        label.setWidthChars(@intCast(@min(std.unicode.utf8CountCodepoints(text) catch text.len, 24)));
        label.as(gtk.Widget).setTooltipText(if (doc.path) |p| p else null);
        if (doc.isActive()) {
            var tbuf: [360]u8 = undefined;
            self.window.as(gtk.Window).setTitle(std.fmt.bufPrintSentinel(&tbuf, "{s} \u{2014} PDF Viewer", .{text}, 0) catch "PDF Viewer");
        }
    }

    fn onSwitchPage(_: *gtk.Notebook, _: *gtk.Widget, number: c_uint, self: *Window) callconv(.c) void {
        // Connected "after", so that `isActive` is true of the new tab and its title is set.
        if (self.closing or number >= self.tabs.items.len) return;
        const doc = self.tabs.items[number];
        self.placeToolbar(doc);
        doc.syncToolbar();
        if (doc.isEmpty()) {
            self.window.as(gtk.Window).setTitle(common.tr("PDF Viewer"));
            self.status.setText("");
        }
    }

    /// Moves the toolbar into `doc`'s page.
    fn placeToolbar(self: *Window, doc: *DocView) void {
        if (self.toolbar.getParent()) |parent| {
            if (parent == doc.page.as(gtk.Widget)) return;
            if (gobject.ext.cast(gtk.Box, parent)) |box| box.remove(self.toolbar);
        }
        doc.page.prepend(self.toolbar);
    }

    // ---- toolbar, close, menu -----------------------------------------------------------------------

    fn onPageSpin(button: *gtk.SpinButton, self: *Window) callconv(.c) void {
        if (self.active()) |d| d.gotoPageNumber(button.getValueAsInt());
    }

    fn onToolHighlight(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (self.active()) |d| d.markSelection(.highlight);
    }

    fn onToolUnderline(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (self.active()) |d| d.markSelection(.underline);
    }

    fn onToolStrikeout(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (self.active()) |d| d.markSelection(.strikeout);
    }

    fn onZoomIn(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (self.active()) |d| d.perform("zoom-in");
    }

    fn onZoomOut(_: *gtk.Button, self: *Window) callconv(.c) void {
        if (self.active()) |d| d.perform("zoom-out");
    }

    fn onSearchActivate(entry: *gtk.SearchEntry, self: *Window) callconv(.c) void {
        if (self.active()) |d| d.searchFor(std.mem.span(entry.as(gtk.Editable).getText()));
    }

    fn onNextMatch(_: *gtk.SearchEntry, self: *Window) callconv(.c) void {
        if (self.active()) |d| d.step(true);
    }

    fn onPrevMatch(_: *gtk.SearchEntry, self: *Window) callconv(.c) void {
        if (self.active()) |d| d.step(false);
    }

    /// Asks before closing the window when any tab has unsaved changes.
    fn onCloseRequest(_: *gtk.Window, self: *Window) callconv(.c) c_int {
        var dirty = false;
        for (self.tabs.items) |t| {
            if (t.isDirty()) dirty = true;
        }
        if (!dirty) {
            // While the views are still laid out.
            for (self.tabs.items) |t| t.rememberPlace();
            self.closing = true;
            return 0;
        }
        common.dialogs.chooseWithDefault(self.window.as(gtk.Window), common.tr("Save the changes to your PDFs?"), common.tr("Your annotations, bookmarks and form entries are not saved yet."), &.{ "Save all", "Discard", "Cancel" }, 2, 0, Window, onWindowCloseChoice, self);
        return 1;
    }

    fn onWindowCloseChoice(self: *Window, choice: c_int) void {
        switch (choice) {
            0 => for (self.tabs.items) |t| if (t.isDirty() and !t.save()) return,
            1 => {},
            else => return,
        }
        for (self.tabs.items) |t| if (t.session) |s| s.markSaved();
        self.window.as(gtk.Window).close();
    }

    fn onOpenChosen(self: *Window, files: []const *gio.File) void {
        if (files.len == 0) return;
        const file = files[0];
        const path = file.getPath() orelse return;
        defer glib.free(path);
        self.openFile(std.mem.span(path));
    }

    fn onMenubarAction(self: *Window, action: []const u8) void {
        const eql = std.mem.eql;
        if (eql(u8, action, "new-tab")) {
            _ = self.newTab() catch return;
            return;
        }
        if (eql(u8, action, "open")) {
            return common.filepicker.show(.{ .kind = .open, .parent = self.window.as(gtk.Window) }, Window, onOpenChosen, self);
        }
        if (eql(u8, action, "close")) return self.window.as(gtk.Window).close();
        if (eql(u8, action, "close-tab")) {
            if (self.active()) |d| self.closeTab(d);
            return;
        }
        if (eql(u8, action, "next-tab") or eql(u8, action, "prev-tab")) {
            const n = self.tabs.items.len;
            if (n < 2) return;
            const cur: usize = @intCast(@max(0, self.notebook.getCurrentPage()));
            const next = if (eql(u8, action, "next-tab")) (cur + 1) % n else (cur + n - 1) % n;
            return self.notebook.setCurrentPage(@intCast(next));
        }
        if (eql(u8, action, "toggle-night")) {
            self.night = !self.night;
            for (self.tabs.items) |d| {
                d.area.as(gtk.Widget).queueDraw();
                d.thumbs.as(gtk.Widget).queueDraw();
                if (d.book) |b| b.area.as(gtk.Widget).queueDraw();
            }
            return;
        }
        if (eql(u8, action, "full-screen")) return self.setScreen(if (self.screen == .full) .normal else .full);
        if (eql(u8, action, "presentation")) return self.setScreen(if (self.screen == .presentation) .normal else .presentation);
        if (self.active()) |d| d.perform(action);
    }

    /// Full screen hides the menu, toolbar, tabs, status line and sidebar;
    /// a presentation also shows one page at a time, fitted, on black.
    fn setScreen(self: *Window, screen: Screen) void {
        if (screen == self.screen) return;
        const d = self.active();
        // Leave the current mode first.
        if (self.screen == .presentation) if (d) |doc| if (doc.book == null) {
            doc.scroller.as(gtk.Widget).removeCssClass("dkde-pdf-presentation");
            doc.fit = self.saved_fit;
            doc.zoom = self.saved_zoom;
            // Lay out again once the window is back to its size (it is still
            // full screen here), on the page the presentation ended on.
            self.restore_page = doc.currentPage();
            if (self.restore_timer != 0) _ = glib.Source.remove(self.restore_timer);
            self.restore_timer = glib.timeoutAdd(150, onRestoreLayout, self);
        };
        const chrome = screen == .normal;
        self.menu_bar.setVisible(@intFromBool(chrome));
        self.toolbar.setVisible(@intFromBool(chrome));
        self.status.as(gtk.Widget).setVisible(@intFromBool(chrome));
        self.notebook.setShowTabs(@intFromBool(chrome));
        if (d) |doc| {
            const side = doc.sidePanel();
            if (self.screen == .normal) self.sidebar_was_visible = side.getVisible() != 0;
            side.setVisible(@intFromBool(chrome and self.sidebar_was_visible));
        }
        if (screen == .normal) self.window.as(gtk.Window).unfullscreen() else self.window.as(gtk.Window).fullscreen();
        if (screen == .presentation) if (d) |doc| if (doc.book == null) {
            self.saved_fit = doc.fit;
            self.saved_zoom = doc.zoom;
            doc.scroller.as(gtk.Widget).addCssClass("dkde-pdf-presentation");
            const page = doc.currentPage();
            doc.fit = .page;
            doc.relayout();
            doc.scrollToPage(page);
            _ = doc.area.as(gtk.Widget).grabFocus();
        };
        self.screen = screen;
    }

    fn onRestoreLayout(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Window = @ptrCast(@alignCast(data.?));
        self.restore_timer = 0;
        if (self.active()) |doc| {
            doc.relayout();
            doc.scrollToPage(@min(self.restore_page, doc.pages -| 1));
            doc.syncToolbar();
            doc.area.as(gtk.Widget).queueDraw();
        }
        return 0;
    }

    /// The arrow, page, Home and End keys scroll the document wherever the keyboard is, unless it
    /// is in a field where they edit text. (GTK scrolls only while the page itself has the focus,
    /// which a freshly opened document does not.)
    fn scrollKey(self: *Window, keyval: c_uint, state: gdk.ModifierType) bool {
        if (state.control_mask or state.alt_mask or state.shift_mask) return false;
        const d = self.active() orelse return false;
        if (d.book != null) return false;
        // A text field's inner widget is the one that has the focus: look up through its parents.
        var w: ?*gtk.Widget = self.window.as(gtk.Window).getFocus();
        while (w) |widget| : (w = widget.getParent()) {
            if (gobject.ext.cast(gtk.Editable, widget) != null or gobject.ext.cast(gtk.TextView, widget) != null) return false;
        }
        const v = d.scroller.getVadjustment();
        const h = d.scroller.getHadjustment();
        const line = 60.0;
        switch (keyval) {
            gdk.KEY_Down => v.setValue(v.getValue() + line),
            gdk.KEY_Up => v.setValue(v.getValue() - line),
            gdk.KEY_Right => h.setValue(h.getValue() + line),
            gdk.KEY_Left => h.setValue(h.getValue() - line),
            gdk.KEY_Page_Down => v.setValue(v.getValue() + v.getPageSize() * 0.9),
            gdk.KEY_Page_Up => v.setValue(v.getValue() - v.getPageSize() * 0.9),
            gdk.KEY_Home => v.setValue(v.getLower()),
            gdk.KEY_End => v.setValue(v.getUpper()),
            else => return false,
        }
        return true;
    }

    fn onScreenKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, self: *Window) callconv(.c) c_int {
        if (self.screen == .normal) {
            // Escape puts a drawing tool down.
            if (keyval == gdk.KEY_Escape) if (self.active()) |d| if (d.tool != .select) {
                d.setTool(.select);
                return 1;
            };
            return if (self.scrollKey(keyval, state)) 1 else 0;
        }
        if (keyval == gdk.KEY_Escape) {
            self.setScreen(.normal);
            return 1;
        }
        if (self.screen != .presentation) return 0;
        const d = self.active() orelse return 0;
        if (d.book != null) return 0;
        const page = d.currentPage();
        switch (keyval) {
            gdk.KEY_space, gdk.KEY_Page_Down, gdk.KEY_Right, gdk.KEY_Down, gdk.KEY_Return, gdk.KEY_KP_Enter => d.scrollToPage(@min(d.pages -| 1, page + 1)),
            gdk.KEY_BackSpace, gdk.KEY_Page_Up, gdk.KEY_Left, gdk.KEY_Up => d.scrollToPage(page -| 1),
            gdk.KEY_Home => d.scrollToPage(0),
            gdk.KEY_End => d.scrollToPage(d.pages -| 1),
            else => return 0,
        }
        return 1;
    }
};

// ---- text recognition --------------------------------------------------------------------------

/// One run of OCR for a tab: first a scan, a few pages per idle moment, for
/// pages without text; then OCRmyPDF in the background. A tab that closes or
/// opens another file lets go of it (`detach`); it then only cleans up.
const OcrJob = struct {
    viewer: ?*DocView,
    gpa: std.mem.Allocator,
    total: usize,
    next: usize = 0,
    scanned: std.ArrayList(usize) = .empty,
    /// The scan for pages without text, while it runs (away from the window, in the page helper).
    scan: ?*ScanJob = null,
    /// After asking OCRmyPDF to stop, the moment to make it.
    kill_timer: c_uint = 0,
    sub: ?*gio.Subprocess = null,
    /// The temporary folder with the input and the result.
    dir: ?[:0]u8 = null,
    /// The document's generation when OCR started: a later edit voids the result.
    generation: u32 = 0,

    /// `tesseract --list-langs` has answered (or failed): OCRmyPDF is started with what it says.
    fn onLanguages(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const job: *OcrJob = @ptrCast(@alignCast(data.?));
        const sub: *gio.Subprocess = @ptrCast(@alignCast(source.?));
        var out_buf: ?[*:0]u8 = null;
        var gerr: ?*glib.Error = null;
        const finished = sub.communicateUtf8Finish(result, @ptrCast(&out_buf), null, &gerr) != 0;
        defer if (out_buf) |b| glib.free(b);
        if (gerr) |e| e.free();
        // The tab let go meanwhile: `detach` has signalled this process; the job ends here.
        const v = job.viewer orelse return job.finish();
        const list: []const u8 = if (finished and sub.getSuccessful() != 0) (if (out_buf) |b| std.mem.span(b) else "") else "";
        v.ocrRun(job, list);
    }

    fn onDone(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const job: *OcrJob = @ptrCast(@alignCast(data.?));
        const sub: *gio.Subprocess = @ptrCast(@alignCast(source.?));
        var err_buf: ?[*:0]u8 = null;
        var gerr: ?*glib.Error = null;
        const finished = sub.communicateUtf8Finish(result, null, @ptrCast(&err_buf), &gerr) != 0;
        defer if (err_buf) |b| glib.free(b);
        if (gerr) |e| e.free();
        defer job.finish();
        const v = job.viewer orelse return;
        const ok = finished and sub.getSuccessful() != 0;
        v.ocrDone(job, if (err_buf) |b| std.mem.span(b) else "", ok);
    }

    /// The tab lets go: the scan stops, OCRmyPDF is stopped.
    fn detach(job: *OcrJob) void {
        if (job.scan) |sj| {
            // The scan holds the document: it is told to stop and waited for (a look at the cancel every
            // 100 ms), then the document is let go of, before the session can be closed.
            job.scan = null;
            sj.cancel.store(true, .release);
            sj.job.abandoned = true;
            sj.job.finishNow();
            if (job.viewer) |v| if (v.session) |s| s.unpin();
            job.viewer = null;
            return job.finish();
        }
        job.viewer = null;
        const sub = job.sub orelse return job.finish();
        // An interrupt, as from Ctrl+C, lets OCRmyPDF stop its workers and
        // clean up; a kill would leave them running. It is killed only if it
        // has not stopped a few seconds later. `onDone` then frees the job.
        sub.sendSignal(@backingInt(std.posix.SIG.INT));
        job.kill_timer = glib.timeoutAdd(if (quitting) 1500 else 5000, onKillTimer, job);
    }

    fn onKillTimer(data: ?*anyopaque) callconv(.c) c_int {
        const job: *OcrJob = @ptrCast(@alignCast(data.?));
        job.kill_timer = 0;
        if (job.sub) |sub| sub.forceExit();
        return 0;
    }

    /// Jobs not yet finished: each holds a temporary folder with the whole document.
    var live: usize = 0;

    /// Set when the program is ending: a job told to stop is then made to
    /// after a short while, not a long one.
    var quitting = false;

    /// At quit, where the main loop is about to end: waits a moment for the jobs
    /// that were told to stop, so that their folders are not left behind.
    fn waitForStopped() void {
        const until = glib.getMonotonicTime() + 4 * std.time.us_per_s;
        while (live > 0 and glib.getMonotonicTime() < until) {
            _ = glib.MainContext.iteration(null, 0);
            glib.usleep(5000);
        }
    }

    fn finish(job: *OcrJob) void {
        live -= 1;
        if (job.viewer) |v| v.ocr_job = null;
        if (job.dir) |d| {
            std.Io.Dir.cwd().deleteTree(common.fsio.io(), d) catch {};
            job.gpa.free(d);
        }
        if (job.kill_timer != 0) _ = glib.Source.remove(job.kill_timer);
        if (job.sub) |sub| sub.as(gobject.Object).unref();
        job.scanned.deinit(job.gpa);
        job.gpa.destroy(job);
    }
};

// ---- where documents were left ----------------------------------------------------------------

fn placesFile(gpa: std.mem.Allocator) ?[:0]u8 {
    return common.paths.userStateFile(gpa, "pdf-places") catch null;
}

fn loadPlace(gpa: std.mem.Allocator, path: []const u8) ?places.Place {
    const file = placesFile(gpa) orelse return null;
    defer gpa.free(file);
    const text = (common.fsio.readFile(gpa, file, 1 << 20) catch return null) orelse return null;
    defer gpa.free(text);
    return places.find(text, path);
}

fn savePlace(gpa: std.mem.Allocator, path: []const u8, place: places.Place) void {
    const file = placesFile(gpa) orelse return;
    defer gpa.free(file);
    const old = (common.fsio.readFile(gpa, file, 1 << 20) catch null) orelse gpa.dupe(u8, "") catch return;
    defer gpa.free(old);
    const new = places.put(gpa, old, path, place) catch return;
    defer gpa.free(new);
    if (std.fs.path.dirname(file)) |dir| common.fsio.makePath(dir) catch {};
    common.fsio.writeFileAtomic(file, new) catch |e| std.log.warn("cannot save {s}: {s}", .{ file, @errorName(e) });
}

pub fn main(init: std.process.Init.Minimal) !void {
    // The same program is the page helper (isolate.zig): it draws and nothing else.
    if (init.args.vector.len == 2) {
        const arg = std.mem.span(init.args.vector[1]);
        if (std.mem.eql(u8, arg, "--render-helper")) std.process.exit(isolate.runHelper());
        if (std.mem.eql(u8, arg, "--check-sandbox")) std.process.exit(isolate.checkSandbox());
    }
    cli.handle(init.args, .{
        .name = "dkde-pdf",
        .summary = "PDF viewer and annotator, and ebook and comic reader",
        .usage = "[FILE | URI]...",
        .options =
        \\Operands:
        \\  FILE, URI      PDF, EPUB, MOBI/AZW3, FictionBook, DAISY or comic
        \\                 (CBZ, CBT, CB7) to open; a path or file:// URI. Each
        \\                 one opens in its own tab. The type is decided by the
        \\                 file's contents. With none, an empty tab opens.
        \\  --             end of options; the rest are file names.
        \\
        \\Option:
        \\  --check-sandbox  self-test of the page helper's confinement (only as
        \\                 the sole argument); prints one line and exits.
        \\                 Status 0 confined, 1 failed, 2 error, 77 no Landlock.
        \\
        \\Edits are appended to the PDF as incremental updates and kept in
        \\memory until you save (Ctrl+S; Ctrl+Shift+S saves a copy); Ctrl+Z
        \\undoes the last 50. The program does not redact, sign or optimise.
        \\Pages are drawn by a confined helper process. OCR needs ocrmypdf.
        \\
        \\Examples:
        \\  dkde-pdf report.pdf book.epub     open two tabs
        \\  dkde-pdf -- -odd-name.pdf         a name that starts with a dash
        \\  dkde-pdf --check-sandbox          is the page helper confined?
        \\
        \\Exit status: 0 normal; 2 unknown option. See: man dkde-pdf
        ,
    });
    try common.runapp.run("org.dkde.pdf", Window, init);
}

test {
    _ = @import("layout.zig");
    _ = @import("textsel.zig");
    _ = @import("ocr.zig");
    _ = @import("places.zig");
    _ = @import("session.zig");
    _ = @import("pageops.zig");
    _ = @import("stamp.zig");
    _ = @import("signatures.zig");
    _ = @import("fonts.zig");
    _ = @import("isolate.zig");
    _ = @import("book.zig");
    _ = @import("shaper.zig");
}
