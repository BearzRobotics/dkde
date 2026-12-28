// SPDX-License-Identifier: GPL-2.0-or-later
//! One open file in the editor: its buffer and views, how it is stored on
//! disk, the warning shown when the file changes behind the editor's back,
//! the second view of a split, and the extra cursors.

const std = @import("std");
const cairo = @import("cairo1");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const source = @import("source.zig");
const textfile = @import("textfile.zig");
const search = @import("search.zig");
const brackets = @import("brackets.zig");
const Editor = @import("editor.zig").Editor;

/// What the file on disk looked like when it was last read or written.
pub const DiskState = struct { mtime: i96, size: u64 };

pub const Banner = enum { none, changed, deleted, readonly };

pub const Doc = struct {
    editor: *Editor,
    buffer: *gtk.TextBuffer,
    view: *gtk.TextView,
    /// The second view of a split, on the same buffer.
    view2: ?*gtk.TextView = null,
    /// The view that had the focus last; editing commands act on it.
    focused: *gtk.TextView,
    /// What the notebook shows: the banner above the text.
    page: *gtk.Box,
    banner: *gtk.Box,
    banner_label: *gtk.Label,
    banner_reload: *gtk.Button,
    banner_keep: *gtk.Button,
    banner_kind: Banner = .none,
    /// The person picked the language from the status bar: reloading or saving under another name keeps it.
    language_chosen: bool = false,
    /// Compose or a dead key was pressed and no text has arrived: the next quote belongs to the input method.
    composing: bool = false,
    /// The text changed since its draft was written, and whether a draft file of it exists at all.
    draft_dirty: bool = true,
    draft_written: bool = false,
    /// Holds the text (one view, or the split) and the overview map.
    views_box: *gtk.Box,
    overlay: *gtk.Overlay,
    scroller: *gtk.ScrolledWindow,
    scroller2: ?*gtk.ScrolledWindow = null,
    split: ?*gtk.Paned = null,
    map: ?*gtk.Widget = null,
    /// Draws the extra cursors above the first view.
    cursor_area: *gtk.DrawingArea,
    label: *gtk.Label,
    path: ?[:0]u8 = null,
    format: textfile.Format = .{},
    disk: ?DiskState = null,
    monitor: ?*gio.FileMonitor = null,
    check_source: c_uint = 0,
    /// The draft that keeps this tab's unsaved text (see memory.zig).
    draft: ?[]u8 = null,
    readonly: bool = false,
    /// The view should show the cursor once it is on screen and laid out.
    scroll_pending: bool = false,
    scroll_source: c_uint = 0,
    /// Extra cursors (Ctrl+Alt+Up/Down, Alt+click); typing goes to all.
    extra: std.ArrayList(*gtk.TextMark) = .empty,
    /// Lines with a bookmark (F2 steps through them).
    bookmarks: std.ArrayList(*gtk.TextMark) = .empty,
    /// What the .editorconfig files above the file say about it.
    ec: @import("editorconfig.zig").Settings = .{},
    /// Lines that differ from the last commit, and the branch (from git).
    git_hunks: []@import("diff.zig").Hunk = &.{},
    git_branch: ?[]u8 = null,
    /// Folded blocks, a snippet being filled in, the Markdown preview and the sticky header's symbols.
    folds: std.ArrayList(@import("folding.zig").Fold) = .empty,
    snippet: ?@import("snippetui.zig").Session = null,
    preview: ?*@import("preview.zig").Preview = null,
    sticky_label: *gtk.Label,
    sticky_timer: c_uint = 0,
    symbols: []@import("outline.zig").Symbol = &.{},
    symbols_text: ?[]u8 = null,
    symbols_stale: bool = true,
    /// The language server: its connection, whether the text was sent, and what it found.
    lsp_client: ?*@import("lspui.zig").Client = null,
    lsp_opened: bool = false,
    lsp_version: u32 = 0,
    lsp_timer: c_uint = 0,
    diags: []@import("lspui.zig").Diag = &.{},
    diag_errors: u32 = 0,
    diag_warnings: u32 = 0,
    /// Ends the clipboard reads that would answer to this tab.
    pasting: ?*gio.Cancellable = null,

    pub fn create(editor: *Editor) !*Doc {
        const gpa = editor.allocator;
        const doc = try gpa.create(Doc);
        errdefer gpa.destroy(doc);
        const buffer = source.newBuffer();
        buffer.setEnableUndo(1);
        const tag = gtk.TextTag.new(search.tag_name);
        tag.as(gobject.Object).set("background", "rgba(246,211,45,0.55)", @as(?*anyopaque, null));
        _ = buffer.getTagTable().add(tag);
        tag.as(gobject.Object).unref();
        const bookmark = gtk.TextTag.new("dkde-bookmark");
        bookmark.as(gobject.Object).set("paragraph-background", "rgba(53,132,228,0.28)", @as(?*anyopaque, null));
        _ = buffer.getTagTable().add(bookmark);
        bookmark.as(gobject.Object).unref();

        const label = gtk.Label.new(common.tr("Untitled"));
        label.setEllipsize(.end);
        label.setWidthChars(10);
        label.setMaxWidthChars(22);

        doc.* = .{
            .editor = editor,
            .buffer = buffer,
            .view = undefined,
            .focused = undefined,
            .page = gtk.Box.new(.vertical, 0),
            .banner = gtk.Box.new(.horizontal, 8),
            .banner_label = gtk.Label.new(""),
            .banner_reload = gtk.Button.newWithLabel(common.tr("Reload")),
            .banner_keep = gtk.Button.newWithLabel(common.tr("Keep Mine")),
            .views_box = gtk.Box.new(.horizontal, 0),
            .overlay = gtk.Overlay.new(),
            .scroller = gtk.ScrolledWindow.new(),
            .cursor_area = gtk.DrawingArea.new(),
            .sticky_label = gtk.Label.new(""),
            .label = label,
        };
        doc.view = editor.makeView(doc);
        doc.focused = doc.view;

        // The banner: the file changed or went away on disk.
        doc.banner.as(gtk.Widget).addCssClass("dkde-edit-banner");
        doc.banner.as(gtk.Widget).setVisible(0);
        doc.banner_label.setWrap(1);
        doc.banner_label.setXalign(0);
        doc.banner_label.as(gtk.Widget).setHexpand(1);
        const keep = doc.banner_keep;
        keep.as(gtk.Widget).setTooltipText(common.tr("Keep the text as it is here; saving will overwrite the file"));
        doc.banner.append(doc.banner_label.as(gtk.Widget));
        doc.banner.append(doc.banner_reload.as(gtk.Widget));
        doc.banner.append(keep.as(gtk.Widget));
        _ = gtk.Button.signals.clicked.connect(doc.banner_reload, *Doc, &onBannerReload, doc, .{});
        _ = gtk.Button.signals.clicked.connect(keep, *Doc, &onBannerKeep, doc, .{});

        doc.scroller.setChild(doc.view.as(gtk.Widget));
        doc.scroller.as(gtk.Widget).setVexpand(1);
        doc.scroller.as(gtk.Widget).setHexpand(1);
        doc.overlay.setChild(doc.scroller.as(gtk.Widget));
        doc.cursor_area.as(gtk.Widget).setCanTarget(0);
        doc.cursor_area.setDrawFunc(onDrawCursors, doc, null);
        doc.overlay.addOverlay(doc.cursor_area.as(gtk.Widget));
        // The sticky header: the function or section the top line is in.
        doc.sticky_label.as(gtk.Widget).addCssClass("dkde-sticky");
        doc.sticky_label.as(gtk.Widget).setValign(.start);
        doc.sticky_label.as(gtk.Widget).setHalign(.fill);
        doc.sticky_label.setXalign(0);
        doc.sticky_label.setEllipsize(.end);
        doc.sticky_label.as(gtk.Widget).setCanTarget(0);
        doc.sticky_label.as(gtk.Widget).setVisible(0);
        doc.overlay.addOverlay(doc.sticky_label.as(gtk.Widget));
        @import("folding.zig").createTag(doc.buffer);
        @import("lspui.zig").createTags(doc.buffer);
        doc.overlay.as(gtk.Widget).setHexpand(1);
        doc.views_box.append(doc.overlay.as(gtk.Widget));
        doc.views_box.as(gtk.Widget).setVexpand(1);
        doc.page.append(doc.banner.as(gtk.Widget));
        doc.page.append(doc.views_box.as(gtk.Widget));

        _ = gtk.Adjustment.signals.value_changed.connect(doc.scroller.getVadjustment(), *Doc, &onScrolled, doc, .{});
        _ = gtk.Widget.signals.map.connect(doc.view, *Doc, &onViewMapped, doc, .{});
        _ = gtk.Adjustment.signals.value_changed.connect(doc.scroller.getHadjustment(), *Doc, &onScrolled, doc, .{});

        // Extra cursors: keys and Alt+click on the first view.
        const keys = gtk.EventControllerKey.new();
        keys.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Doc, &onCursorKey, doc, .{});
        doc.view.as(gtk.Widget).addController(keys.as(gtk.EventController));
        const click = gtk.GestureClick.new();
        click.as(gtk.EventController).setPropagationPhase(.capture);
        _ = gtk.GestureClick.signals.pressed.connect(click, *Doc, &onCursorClick, doc, .{});
        doc.view.as(gtk.Widget).addController(click.as(gtk.EventController));
        return doc;
    }

    /// Frees what the tab owns; its widgets go with the notebook page.
    pub fn destroy(doc: *Doc) void {
        const gpa = doc.editor.allocator;
        // Something else (a completion provider, the spell checker) may still hold the buffer and emit signals.
        _ = gobject.signalHandlersDisconnectMatched(doc.buffer.as(gobject.Object), .{ .data = true }, 0, 0, null, null, doc);
        doc.stopWatching();
        if (doc.check_source != 0) _ = glib.Source.remove(doc.check_source);
        if (doc.scroll_source != 0) _ = glib.Source.remove(doc.scroll_source);
        // The widgets are already gone when the window is destroyed: only free the marks.
        doc.extra.deinit(gpa);
        doc.bookmarks.deinit(gpa);
        doc.folds.deinit(gpa);
        @import("snippetui.zig").endSession(doc);
        @import("preview.zig").dispose(doc);
        @import("lspui.zig").detach(doc);
        gpa.free(doc.git_hunks);
        if (doc.git_branch) |b| gpa.free(b);
        if (doc.pasting) |c| {
            c.cancel();
            c.as(gobject.Object).unref();
        }
        if (doc.path) |p| gpa.free(p);
        if (doc.draft) |d| gpa.free(d);
        doc.buffer.as(gobject.Object).unref();
        gpa.destroy(doc);
    }

    /// Brings the cursor into view: now if the view is showing, otherwise
    /// when its tab is first shown (a view that is not laid out yet cannot
    /// scroll).
    pub fn scrollToCursorSoon(doc: *Doc) void {
        doc.scroll_pending = true;
        if (doc.view.as(gtk.Widget).getMapped() != 0 and doc.scroll_source == 0)
            doc.scroll_source = glib.idleAdd(onScrollIdle, doc);
    }

    fn onViewMapped(_: *gtk.TextView, doc: *Doc) callconv(.c) void {
        if (doc.scroll_pending and doc.scroll_source == 0) doc.scroll_source = glib.idleAdd(onScrollIdle, doc);
    }

    fn onScrollIdle(data: ?*anyopaque) callconv(.c) c_int {
        const doc: *Doc = @ptrCast(@alignCast(data.?));
        doc.scroll_source = 0;
        doc.scroll_pending = false;
        doc.view.scrollToMark(doc.buffer.getInsert(), 0.1, 1, 0, 0.3);
        return 0;
    }

    pub fn name(doc: *const Doc) []const u8 {
        return if (doc.path) |p| std.fs.path.basename(p) else "Untitled";
    }

    pub fn modified(doc: *const Doc) bool {
        return doc.buffer.getModified() != 0;
    }

    /// True for an untitled, empty, untouched tab (a file opens into it).
    pub fn isBlank(doc: *const Doc) bool {
        return doc.path == null and !doc.modified() and doc.buffer.getCharCount() == 0;
    }

    /// The whole text, owned by the caller.
    pub fn text(doc: *const Doc, gpa: std.mem.Allocator) ![]u8 {
        var start: gtk.TextIter = undefined;
        var end: gtk.TextIter = undefined;
        doc.buffer.getBounds(&start, &end);
        const raw = doc.buffer.getText(&start, &end, 1);
        defer glib.free(raw);
        return gpa.dupe(u8, std.mem.span(raw));
    }

    pub fn setPath(doc: *Doc, path: ?[]const u8) void {
        const gpa = doc.editor.allocator;
        const owned: ?[:0]u8 = if (path) |p| gpa.dupeSentinel(u8, p, 0) catch null else null;
        if (doc.path) |old| gpa.free(old);
        doc.path = owned;
        doc.refreshWritable();
    }

    /// Replaces the text with `text_utf8` as one step that cannot be undone,
    /// and marks it unchanged.
    pub fn setText(doc: *Doc, text_utf8: []const u8) void {
        doc.clearCursors();
        doc.buffer.beginIrreversibleAction();
        doc.buffer.setText(@ptrCast(text_utf8.ptr), @intCast(text_utf8.len));
        doc.buffer.endIrreversibleAction();
        var start: gtk.TextIter = undefined;
        doc.buffer.getStartIter(&start);
        doc.buffer.placeCursor(&start);
        doc.buffer.setModified(0);
    }

    /// Picks the syntax colouring from the file name and contents.
    pub fn guessLanguage(doc: *Doc, sample: []const u8) void {
        if (!source.available()) return;
        const path = doc.path orelse return source.setLanguage(doc.buffer, null);
        const base = std.fs.path.basename(path);
        var name_buf: [256]u8 = undefined;
        const base_z = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{base}, 0) catch return;
        const ct = gio.contentTypeGuess(base_z, sample.ptr, @min(sample.len, 4096), null);
        defer glib.free(ct);
        source.setLanguage(doc.buffer, source.guessLanguage(base_z, std.mem.span(ct)));
    }

    // ---- the file on disk ------------------------------------------------------

    pub fn statDisk(path: []const u8) ?DiskState {
        const st = std.Io.Dir.cwd().statFile(common.fsio.io(), path, .{}) catch return null;
        return .{ .mtime = st.mtime.nanoseconds, .size = st.size };
    }

    /// The file that saving writes: a symbolic link's target, so the link stays. A link that leads
    /// nowhere (yet) is followed too, so saving makes the file it names instead of replacing the link.
    pub fn saveTarget(path: [:0]const u8, buf: *[4096]u8) [:0]const u8 {
        if (std.c.realpath(path.ptr, buf)) |real| return std.mem.span(real);
        var link_buf: [4096]u8 = undefined;
        var cur: []const u8 = path;
        var hops: usize = 0;
        while (hops < 16) : (hops += 1) {
            var cur_z: [4097]u8 = undefined;
            if (cur.len >= 4096) return path;
            @memcpy(cur_z[0..cur.len], cur);
            cur_z[cur.len] = 0;
            const n = std.c.readlink(@ptrCast(&cur_z), &link_buf, link_buf.len - 1);
            if (n <= 0) break;
            const target = link_buf[0..@intCast(n)];
            var joined: [4096]u8 = undefined;
            const next = if (target[0] == '/')
                std.fmt.bufPrint(&joined, "{s}", .{target}) catch return path
            else
                std.fmt.bufPrint(&joined, "{s}/{s}", .{ std.fs.path.dirname(cur) orelse ".", target }) catch return path;
            // Written to `buf` as it goes, so the answer outlives this call (and its end mark must fit).
            if (next.len >= buf.len) return path;
            @memcpy(buf[0..next.len], next);
            buf[next.len] = 0;
            cur = buf[0..next.len];
            if (std.c.realpath(@ptrCast(buf), &link_buf)) |real| {
                const r = std.mem.span(real);
                @memcpy(buf[0..r.len], r);
                buf[r.len] = 0;
                return buf[0..r.len :0];
            }
        }
        if (hops == 0) return path;
        return buf[0..cur.len :0];
    }

    fn writable(path: [:0]const u8) bool {
        if (std.c.access(path.ptr, std.c.W_OK) == 0) return true;
        // A file that does not exist yet needs a writable folder.
        if (std.c.access(path.ptr, std.c.F_OK) != 0) {
            const dir = std.fs.path.dirname(path) orelse return true;
            var buf: [4096]u8 = undefined;
            const dir_z = std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch return true;
            return std.c.access(dir_z.ptr, std.c.W_OK) == 0;
        }
        return false;
    }

    pub fn refreshWritable(doc: *Doc) void {
        doc.readonly = if (doc.path) |p| !writable(p) else false;
        if (doc.banner_kind == .none or doc.banner_kind == .readonly) doc.showBanner(.none);
    }

    /// Watches the file for changes made by other programs.
    pub fn watch(doc: *Doc) void {
        doc.stopWatching();
        const path = doc.path orelse return;
        const file = gio.File.newForPath(path);
        defer file.as(gobject.Object).unref();
        var err: ?*glib.Error = null;
        const mon = file.monitorFile(.{ .watch_moves = true }, null, &err) orelse {
            if (err) |e| e.free();
            return;
        };
        _ = gio.FileMonitor.signals.changed.connect(mon, *Doc, &onFileChanged, doc, .{});
        doc.monitor = mon;
    }

    pub fn stopWatching(doc: *Doc) void {
        if (doc.monitor) |m| {
            _ = m.cancel();
            _ = gobject.signalHandlersDisconnectMatched(m.as(gobject.Object), .{ .data = true }, 0, 0, null, null, doc);
            m.as(gobject.Object).unref();
            doc.monitor = null;
        }
    }

    fn onFileChanged(_: *gio.FileMonitor, _: *gio.File, _: ?*gio.File, _: gio.FileMonitorEvent, doc: *Doc) callconv(.c) void {
        // Several events come for one save: look once they have settled.
        if (doc.check_source != 0) _ = glib.Source.remove(doc.check_source);
        doc.check_source = glib.timeoutAdd(300, onCheckDisk, doc);
    }

    fn onCheckDisk(data: ?*anyopaque) callconv(.c) c_int {
        const doc: *Doc = @ptrCast(@alignCast(data.?));
        doc.check_source = 0;
        doc.checkDisk();
        return 0;
    }

    /// Compares the file on disk with what was read or written last, and
    /// shows the banner when they differ.
    pub fn checkDisk(doc: *Doc) void {
        const path = doc.path orelse return;
        const now = statDisk(path);
        const known = doc.disk orelse {
            // Nothing known of the file yet one has appeared: someone else made it.
            if (now != null and doc.banner_kind == .none) doc.showBanner(.changed);
            return;
        };
        if (now == null) return doc.showBanner(.deleted);
        if (now.?.mtime != known.mtime or now.?.size != known.size) return doc.showBanner(.changed);
        if (doc.banner_kind != .none) doc.showBanner(.none);
    }

    pub fn showBanner(doc: *Doc, kind: Banner) void {
        // With nothing else to say, a file that cannot be written says so: the title alone is easy to miss.
        const shown: Banner = if (kind == .none and doc.readonly) .readonly else kind;
        doc.banner_kind = shown;
        switch (shown) {
            .none => doc.banner.as(gtk.Widget).setVisible(0),
            .readonly => {
                doc.banner_label.setText(common.tr("This file is read-only. Use Save As to keep changes, or Save as Administrator to write it."));
                doc.banner_reload.as(gtk.Widget).setVisible(0);
                doc.banner_keep.as(gtk.Widget).setVisible(0);
                doc.banner.as(gtk.Widget).setVisible(1);
            },
            .changed => {
                doc.banner_keep.as(gtk.Widget).setVisible(1);
                doc.banner_label.setText(if (doc.modified())
                    common.tr("The file was changed by another program. Reloading it loses your changes here.")
                else
                    common.tr("The file was changed by another program."));
                doc.banner_reload.as(gtk.Widget).setVisible(1);
                doc.banner.as(gtk.Widget).setVisible(1);
            },
            .deleted => {
                doc.banner_keep.as(gtk.Widget).setVisible(1);
                doc.banner_label.setText(common.tr("The file was deleted or moved. Save to keep this text."));
                doc.banner_reload.as(gtk.Widget).setVisible(0);
                doc.banner.as(gtk.Widget).setVisible(1);
            },
        }
    }

    fn onBannerReload(_: *gtk.Button, doc: *Doc) callconv(.c) void {
        doc.editor.requestReload(doc);
    }

    fn onBannerKeep(_: *gtk.Button, doc: *Doc) callconv(.c) void {
        // Take the file as it is now as the known state; saving overwrites it.
        if (doc.path) |p| doc.disk = statDisk(p);
        if (doc.banner_kind == .deleted) doc.disk = null;
        doc.buffer.setModified(1);
        doc.showBanner(.none);
    }

    // ---- split view ------------------------------------------------------------

    pub fn setSplit(doc: *Doc, on: bool) void {
        if (on == (doc.split != null)) return;
        const editor = doc.editor;
        if (on) {
            const view2 = editor.makeView(doc);
            const sc = gtk.ScrolledWindow.new();
            sc.setChild(view2.as(gtk.Widget));
            const paned = gtk.Paned.new(.vertical);
            paned.as(gtk.Widget).setHexpand(1);
            paned.as(gtk.Widget).setVexpand(1);
            _ = doc.overlay.as(gobject.Object).ref();
            doc.views_box.remove(doc.overlay.as(gtk.Widget));
            paned.setStartChild(doc.overlay.as(gtk.Widget));
            doc.overlay.as(gobject.Object).unref();
            paned.setEndChild(sc.as(gtk.Widget));
            doc.views_box.prepend(paned.as(gtk.Widget));
            // Half and half, once the height is known.
            const h = doc.views_box.as(gtk.Widget).getHeight();
            if (h > 0) paned.setPosition(@divTrunc(h, 2));
            doc.split = paned;
            doc.view2 = view2;
            doc.scroller2 = sc;
        } else {
            const paned = doc.split.?;
            _ = doc.overlay.as(gobject.Object).ref();
            paned.setStartChild(null);
            doc.views_box.remove(paned.as(gtk.Widget));
            doc.views_box.prepend(doc.overlay.as(gtk.Widget));
            doc.overlay.as(gobject.Object).unref();
            doc.split = null;
            doc.view2 = null;
            doc.scroller2 = null;
            doc.focused = doc.view;
        }
    }

    pub fn setMap(doc: *Doc, on: bool) void {
        if (on == (doc.map != null)) return;
        if (on) {
            const map = source.newMap(doc.view) orelse return;
            map.setSizeRequest(110, -1);
            doc.views_box.append(map);
            doc.map = map;
        } else {
            doc.views_box.remove(doc.map.?);
            doc.map = null;
        }
    }

    // ---- extra cursors ---------------------------------------------------------

    pub fn hasCursors(doc: *const Doc) bool {
        return doc.extra.items.len > 0;
    }

    pub fn clearCursors(doc: *Doc) void {
        for (doc.extra.items) |m| doc.buffer.deleteMark(m);
        doc.extra.clearRetainingCapacity();
        doc.cursor_area.as(gtk.Widget).queueDraw();
    }

    fn addCursorAt(doc: *Doc, iter: *const gtk.TextIter) void {
        // Not twice in one place, and not on the main cursor.
        var main: gtk.TextIter = undefined;
        doc.buffer.getIterAtMark(&main, doc.buffer.getInsert());
        if (main.equal(iter) != 0) return;
        for (doc.extra.items) |m| {
            var it: gtk.TextIter = undefined;
            doc.buffer.getIterAtMark(&it, m);
            if (it.equal(iter) != 0) return;
        }
        const mark = doc.buffer.createMark(null, iter, 0);
        doc.extra.append(doc.editor.allocator, mark) catch return;
        doc.cursor_area.as(gtk.Widget).queueDraw();
    }

    /// Adds a cursor on the line above or below the outermost one, in the same column.
    pub fn addCursorVertical(doc: *Doc, up: bool) void {
        var from: gtk.TextIter = undefined;
        doc.buffer.getIterAtMark(&from, doc.buffer.getInsert());
        for (doc.extra.items) |m| {
            var it: gtk.TextIter = undefined;
            doc.buffer.getIterAtMark(&it, m);
            if ((up and it.getLine() < from.getLine()) or (!up and it.getLine() > from.getLine())) from = it;
        }
        const line = from.getLine() + @as(c_int, if (up) -1 else 1);
        if (line < 0 or line >= doc.buffer.getLineCount()) return;
        // The column of the main cursor, or the line's end if it is shorter.
        var main: gtk.TextIter = undefined;
        doc.buffer.getIterAtMark(&main, doc.buffer.getInsert());
        const col = main.getLineOffset();
        var it: gtk.TextIter = undefined;
        _ = doc.buffer.getIterAtLine(&it, line);
        if ((it.endsLine() == 0)) _ = it.forwardToLineEnd();
        if (it.getLineOffset() > col) _ = doc.buffer.getIterAtLineOffset(&it, line, col);
        doc.addCursorAt(&it);
    }

    /// Every cursor position, the main one first, as fresh iterators.
    fn cursorIters(doc: *Doc, out: []gtk.TextIter) usize {
        var n: usize = 0;
        doc.buffer.getIterAtMark(&out[0], doc.buffer.getInsert());
        n = 1;
        for (doc.extra.items) |m| {
            if (n >= out.len) break;
            doc.buffer.getIterAtMark(&out[n], m);
            n += 1;
        }
        return n;
    }

    /// Inserts `s` at every cursor, as one undoable step.
    pub fn insertAtCursors(doc: *Doc, s: []const u8) void {
        doc.buffer.beginUserAction();
        defer doc.buffer.endUserAction();
        _ = doc.buffer.deleteSelection(1, 1);
        // Marks move with the text, so each place is looked up afresh.
        var marks: std.ArrayList(*gtk.TextMark) = .empty;
        defer marks.deinit(doc.editor.allocator);
        marks.append(doc.editor.allocator, doc.buffer.getInsert()) catch return;
        marks.appendSlice(doc.editor.allocator, doc.extra.items) catch return;
        for (marks.items) |m| {
            var it: gtk.TextIter = undefined;
            doc.buffer.getIterAtMark(&it, m);
            doc.buffer.insert(&it, @ptrCast(s.ptr), @intCast(s.len));
        }
    }

    /// Deletes one character before (or after) every cursor.
    fn deleteAtCursors(doc: *Doc, before: bool) void {
        doc.buffer.beginUserAction();
        defer doc.buffer.endUserAction();
        if (doc.buffer.deleteSelection(1, 1) != 0) return;
        var marks: std.ArrayList(*gtk.TextMark) = .empty;
        defer marks.deinit(doc.editor.allocator);
        marks.append(doc.editor.allocator, doc.buffer.getInsert()) catch return;
        marks.appendSlice(doc.editor.allocator, doc.extra.items) catch return;
        for (marks.items) |m| {
            var a: gtk.TextIter = undefined;
            doc.buffer.getIterAtMark(&a, m);
            var b = a;
            if (before) {
                if (b.backwardChar() == 0) continue;
            } else if (b.forwardChar() == 0) continue;
            doc.buffer.delete(&a, &b);
        }
    }

    /// Moves the extra cursors as the main one is about to move.
    fn moveCursors(doc: *Doc, keyval: c_uint) void {
        for (doc.extra.items) |m| {
            var it: gtk.TextIter = undefined;
            doc.buffer.getIterAtMark(&it, m);
            switch (keyval) {
                gdk.KEY_Left => _ = it.backwardChar(),
                gdk.KEY_Right => _ = it.forwardChar(),
                gdk.KEY_Home => it.setLineOffset(0),
                gdk.KEY_End => if ((it.endsLine() == 0)) {
                    _ = it.forwardToLineEnd();
                },
                gdk.KEY_Up, gdk.KEY_Down => {
                    const col = it.getLineOffset();
                    const line = it.getLine() + @as(c_int, if (keyval == gdk.KEY_Up) -1 else 1);
                    if (line < 0 or line >= doc.buffer.getLineCount()) continue;
                    _ = doc.buffer.getIterAtLine(&it, line);
                    if ((it.endsLine() == 0)) _ = it.forwardToLineEnd();
                    if (it.getLineOffset() > col) _ = doc.buffer.getIterAtLineOffset(&it, line, col);
                },
                else => {},
            }
            doc.buffer.moveMark(m, &it);
        }
        doc.cursor_area.as(gtk.Widget).queueDraw();
    }

    fn onCursorKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, state: gdk.ModifierType, doc: *Doc) callconv(.c) c_int {
        if (doc.editor.recording and !doc.editor.playing) @import("macroui.zig").noteKey(doc.editor, keyval, state);
        if (startsSequence(keyval)) doc.composing = true;
        if (keyval == gdk.KEY_Tab and !state.control_mask and !state.alt_mask and !state.shift_mask and !doc.hasCursors() and !doc.readonly) {
            if (@import("snippetui.zig").onTab(doc)) return 1;
        }
        if (keyval == gdk.KEY_Escape and doc.snippet != null) @import("snippetui.zig").endSession(doc);
        if (!doc.hasCursors()) return doc.autoClose(keyval, state);
        const ctrl = state.control_mask;
        const alt = state.alt_mask;
        switch (keyval) {
            gdk.KEY_Escape => {
                doc.clearCursors();
                return 1;
            },
            gdk.KEY_BackSpace => {
                doc.deleteAtCursors(true);
                return 1;
            },
            gdk.KEY_Delete, gdk.KEY_KP_Delete => {
                doc.deleteAtCursors(false);
                return 1;
            },
            gdk.KEY_Return, gdk.KEY_KP_Enter => {
                doc.insertAtCursors("\n");
                return 1;
            },
            gdk.KEY_Tab => {
                doc.insertAtCursors(if (doc.editor.opts.spaces) "                "[0..@min(16, doc.editor.opts.tab_width)] else "\t");
                return 1;
            },
            gdk.KEY_Left, gdk.KEY_Right, gdk.KEY_Home, gdk.KEY_End, gdk.KEY_Up, gdk.KEY_Down => {
                if (ctrl or state.shift_mask) {
                    // Ctrl+Alt+Up/Down add cursors (the window handles them);
                    // other moves with modifiers leave the extra cursors.
                    if (!(ctrl and alt)) doc.clearCursors();
                    return 0;
                }
                doc.moveCursors(keyval);
                return 0;
            },
            else => {},
        }
        if (ctrl and (keyval == gdk.KEY_v or keyval == gdk.KEY_V)) {
            doc.pasteAtCursors();
            return 1;
        }
        if (ctrl or alt) return 0;
        const ch = gdk.keyvalToUnicode(keyval);
        if (ch == 0 or ch < 0x20) return 0;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(ch), &buf) catch return 0;
        doc.insertAtCursors(buf[0..n]);
        return 1;
    }

    fn startsSequence(keyval: c_uint) bool {
        return keyval == gdk.KEY_Multi_key or (keyval >= 0xfe50 and keyval <= 0xfe9f); // XK_dead_*
    }

    /// Closing brackets and quotes as they are typed: "(" gives "()" with the cursor between, ")" before a ")" steps
    /// over it, Backspace between a pair removes both, and a selection is wrapped. Returns 1 when it handled the key.
    fn autoClose(doc: *Doc, keyval: c_uint, state: gdk.ModifierType) c_int {
        if (!doc.editor.auto_close or doc.readonly or doc.composing) return 0;
        if (state.control_mask or state.alt_mask) return 0;
        const buffer = doc.buffer;
        var s: gtk.TextIter = undefined;
        var e: gtk.TextIter = undefined;
        const has_sel = buffer.getSelectionBounds(&s, &e) != 0;
        if (keyval == gdk.KEY_BackSpace) {
            if (has_sel) return 0;
            var cur: gtk.TextIter = undefined;
            buffer.getIterAtMark(&cur, buffer.getInsert());
            if (cur.isStart() != 0 or cur.isEnd() != 0) return 0;
            var prev = cur;
            _ = prev.backwardChar();
            const a = prev.getChar();
            const b = cur.getChar();
            if (a > 0x7f or b > 0x7f) return 0;
            const closer = brackets.closerOf(@intCast(a)) orelse (if (a == '"' or a == '\'' or a == '`') @as(u8, @intCast(a)) else return 0);
            if (b != closer) return 0;
            var after = cur;
            _ = after.forwardChar();
            buffer.beginUserAction();
            buffer.delete(&prev, &after);
            buffer.endUserAction();
            return 1;
        }
        const ch = gdk.keyvalToUnicode(keyval);
        if (ch == 0 or ch > 0x7f) return 0;
        const c: u8 = @intCast(ch);
        const is_open = brackets.closerOf(c) != null;
        const is_quote = c == '"' or c == '\'' or c == '`';
        if (!is_open and !is_quote and brackets.openerOf(c) == null) return 0;
        if (has_sel) {
            // Wrap the selection, and keep it selected.
            if (!is_open and !is_quote) return 0;
            const closer: u8 = brackets.closerOf(c) orelse c;
            const from = s.getOffset();
            const to = e.getOffset();
            buffer.beginUserAction();
            buffer.insert(&e, @ptrCast(&closer), 1);
            buffer.getIterAtOffset(&s, from);
            buffer.insert(&s, @ptrCast(&c), 1);
            buffer.endUserAction();
            var a: gtk.TextIter = undefined;
            var b: gtk.TextIter = undefined;
            buffer.getIterAtOffset(&a, from + 1);
            buffer.getIterAtOffset(&b, to + 1);
            buffer.selectRange(&a, &b);
            return 1;
        }
        var cur: gtk.TextIter = undefined;
        buffer.getIterAtMark(&cur, buffer.getInsert());
        // The text of the line before and after the cursor, a few characters of it.
        var ls = cur;
        _ = ls.setLineOffset(0);
        var le = cur;
        if (le.endsLine() == 0) _ = le.forwardToLineEnd();
        const before_c = buffer.getText(&ls, &cur, 0);
        defer glib.free(before_c);
        const after_c = buffer.getText(&cur, &le, 0);
        defer glib.free(after_c);
        switch (brackets.typed(c, std.mem.span(before_c), std.mem.span(after_c))) {
            .plain => return 0,
            .skip => {
                _ = cur.forwardChar();
                buffer.placeCursor(&cur);
                return 1;
            },
            .pair => {
                const pair = [2]u8{ c, brackets.closerOf(c) orelse c };
                // A closer typed with no opener behind it is just a character.
                if (!is_open and !is_quote) return 0;
                buffer.beginUserAction();
                buffer.insert(&cur, @ptrCast(&pair), 2);
                buffer.endUserAction();
                _ = cur.backwardChar();
                buffer.placeCursor(&cur);
                return 1;
            },
        }
    }

    pub fn pasteAtCursors(doc: *Doc) void {
        if (doc.pasting == null) doc.pasting = gio.Cancellable.new();
        doc.view.as(gtk.Widget).getClipboard().readTextAsync(doc.pasting, onPasteText, doc);
    }

    fn onPasteText(source_obj: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const clip: *gdk.Clipboard = @ptrCast(@alignCast(source_obj.?));
        // Fails when the tab has been closed meanwhile: `doc` is not looked at before (R3-FIL-006).
        const t = clip.readTextFinish(result, null) orelse return;
        defer glib.free(t);
        const doc: *Doc = @ptrCast(@alignCast(data.?));
        doc.insertAtCursors(std.mem.span(t));
    }

    fn onCursorClick(gesture: *gtk.GestureClick, _: c_int, x: f64, y: f64, doc: *Doc) callconv(.c) void {
        const state = gesture.as(gtk.EventController).getCurrentEventState();
        if (@import("folding.zig").clickAt(doc, x, y)) {
            _ = gesture.as(gtk.Gesture).setState(.claimed);
            return;
        }
        if (!state.alt_mask) {
            if (doc.hasCursors()) doc.clearCursors();
            return;
        }
        // Alt+click adds a cursor where it lands.
        var bx: c_int = 0;
        var by: c_int = 0;
        doc.view.windowToBufferCoords(.widget, @intFromFloat(x), @intFromFloat(y), &bx, &by);
        var it: gtk.TextIter = undefined;
        _ = doc.view.getIterAtLocation(&it, bx, by);
        doc.addCursorAt(&it);
        _ = gesture.as(gtk.Gesture).setState(.claimed);
    }

    fn onScrolled(_: *gtk.Adjustment, doc: *Doc) callconv(.c) void {
        @import("preview.zig").stickySoon(doc, false);
        if (doc.hasCursors() or doc.editor.indent_guides or doc.git_hunks.len > 0 or doc.folds.items.len > 0) doc.cursor_area.as(gtk.Widget).queueDraw();
    }

    pub fn cursorsMoved(doc: *Doc) void {
        if (doc.hasCursors()) doc.cursor_area.as(gtk.Widget).queueDraw();
    }

    /// Thin vertical lines at each indent step of the lines on screen.
    fn drawGuides(doc: *Doc, cr: *cairo.Context) void {
        var rect: gdk.Rectangle = undefined;
        doc.view.getVisibleRect(&rect);
        var it: gtk.TextIter = undefined;
        _ = doc.view.getIterAtLocation(&it, rect.f_x, rect.f_y);
        _ = it.setLineOffset(0);
        const step: c_int = @intCast(@max(1, doc.editor.opts.tab_width));
        const fg = common.style.accentOf(doc.view.as(gtk.Widget));
        cr.setSourceRgba(fg.f_red, fg.f_green, fg.f_blue, 0.16);
        cr.setLineWidth(1);
        var shown: usize = 0;
        while (shown < 400) : (shown += 1) {
            var lr: gdk.Rectangle = undefined;
            doc.view.getIterLocation(&it, &lr);
            if (lr.f_y > rect.f_y + rect.f_height) break;
            // The leading whitespace, in columns.
            var col: c_int = 0;
            var probe = it;
            var chars: c_int = 0;
            while (probe.endsLine() == 0 and chars < 120) {
                const c = probe.getChar();
                if (c == ' ') col += 1 else if (c == '\t') col += step - @mod(col, step) else break;
                chars += 1;
                _ = probe.forwardChar();
            }
            if (probe.endsLine() == 0 and col >= step) {
                // A guide at the start of each full step: the character where that column begins.
                var c2: c_int = 0;
                var at = it;
                var k: c_int = 0;
                while (k < chars) : (k += 1) {
                    const ch = at.getChar();
                    if (@mod(c2, step) == 0 and c2 > 0 and c2 < col) {
                        var r: gdk.Rectangle = undefined;
                        doc.view.getIterLocation(&at, &r);
                        var wx: c_int = 0;
                        var wy: c_int = 0;
                        doc.view.bufferToWindowCoords(.widget, r.f_x, r.f_y, &wx, &wy);
                        cr.moveTo(@as(f64, @floatFromInt(wx)) + 0.5, @floatFromInt(wy));
                        cr.lineTo(@as(f64, @floatFromInt(wx)) + 0.5, @floatFromInt(wy + r.f_height));
                        cr.stroke();
                    }
                    if (ch == '\t') c2 += step - @mod(c2, step) else c2 += 1;
                    _ = at.forwardChar();
                }
            }
            if (it.forwardLine() == 0) break;
        }
    }

    fn onDrawCursors(_: *gtk.DrawingArea, cr: *cairo.Context, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
        const doc: *Doc = @ptrCast(@alignCast(data.?));
        @import("gitgutter.zig").draw(doc, cr);
        @import("folding.zig").draw(doc, cr);
        if (doc.editor.indent_guides) doc.drawGuides(cr);
        if (!doc.hasCursors()) return;
        const accent = common.style.accentOf(doc.view.as(gtk.Widget));
        cr.setSourceRgb(accent.f_red, accent.f_green, accent.f_blue);
        for (doc.extra.items) |m| {
            var it: gtk.TextIter = undefined;
            doc.buffer.getIterAtMark(&it, m);
            var rect: gdk.Rectangle = undefined;
            doc.view.getIterLocation(&it, &rect);
            var wx: c_int = 0;
            var wy: c_int = 0;
            doc.view.bufferToWindowCoords(.widget, rect.f_x, rect.f_y, &wx, &wy);
            cr.rectangle(@floatFromInt(wx), @floatFromInt(wy), 2, @floatFromInt(@max(rect.f_height, 12)));
            cr.fill();
        }
    }
};

test "saving through a link that leads nowhere makes the file it names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(common.fsio.io(), &dir_buf)];
    try tmp.dir.symLink(common.fsio.io(), "later.txt", "link.txt", .{});
    var path_buf: [4096]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{s}/link.txt", .{dir}, 0);
    var buf: [4096]u8 = undefined;
    const target = Doc.saveTarget(path, &buf);
    var want_buf: [4200]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/later.txt", .{dir}), target);
    // A link to something that exists still leads to it, and an ordinary path stays as it is.
    try tmp.dir.writeFile(common.fsio.io(), .{ .sub_path = "real.txt", .data = "x" });
    try tmp.dir.symLink(common.fsio.io(), "real.txt", "ok.txt", .{});
    const ok = try std.fmt.bufPrintSentinel(&path_buf, "{s}/ok.txt", .{dir}, 0);
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{s}/real.txt", .{dir}), Doc.saveTarget(ok, &buf));
    const plain = try std.fmt.bufPrintSentinel(&path_buf, "{s}/none.txt", .{dir}, 0);
    try std.testing.expectEqualStrings(plain, Doc.saveTarget(plain, &buf));
}
