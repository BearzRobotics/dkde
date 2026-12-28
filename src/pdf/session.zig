// SPDX-License-Identifier: GPL-2.0-or-later
//! A PDF open for viewing and editing, without any GTK: the document, the text
//! layout of its pages, and every edit (highlights, notes, filled form fields).
//!
//! Edits are incremental updates (pdf-zig's `write.Update`): each one appends to
//! the file's bytes, and the document is opened again from the longer bytes, so
//! what the viewer draws is exactly what a saved file would show. Because an
//! edit only appends, undoing one is cutting the bytes back to the length they
//! had before it.

const std = @import("std");
const pdf = @import("pdf");
const render = @import("pdfrender");
const fonts = @import("fonts.zig");
const stamp = @import("stamp.zig");
const signatures = @import("signatures.zig");

const Allocator = std.mem.Allocator;

pub const max_undo = 50;

pub const Error = render.Document.OpenError || pdf.write.Error || pdf.annot.Error || pdf.form.Error || pdf.outline.EditError || pdf.draw.StampError || pdf.flatten.Error || fonts.Error || stamp.Error || error{ NoSuchPage, NothingToUndo, CannotEdit, CannotFlattenText, SignedFile };

pub const Session = struct {
    gpa: Allocator,
    doc: *render.Document,
    /// Text layouts of pages, made when first asked for and dropped when the file changes.
    layouts: std.AutoHashMapUnmanaged(usize, pdf.text.Layout) = .empty,
    /// Most layouts kept: a search over a long book would otherwise hold every page's glyph boxes
    /// (R5-PDF-008). A layout is valid until the next call of `layout`.
    layout_limit: usize = 64,
    text_renderer: pdf.Renderer,
    /// The links of pages, kept like `layouts`; they live in `link_arena`.
    page_links: std.AutoHashMapUnmanaged(usize, []const pdf.link.Link) = .empty,
    link_arena: ?std.heap.ArenaAllocator = null,
    /// Byte lengths of the file before each edit, oldest first.
    history: std.ArrayList(usize) = .empty,
    /// `history.items.len` when the file was last saved or opened.
    saved_at: usize = 0,
    /// Bumped whenever the document is replaced; lets callers drop caches.
    generation: u32 = 0,
    /// Whether the file holds a signature or certification (found at the first
    /// edit), and whether the user has said that it may be changed anyway.
    signed: ?bool = null,
    changes_allowed: bool = false,
    /// Background draws that hold `doc` (see `pin`).
    inflight: u32 = 0,
    /// Documents replaced while a background draw held one: closed when the last lets go.
    retired: std.ArrayList(*render.Document) = .empty,

    pub fn open(gpa: Allocator, path: [:0]const u8, password: []const u8) !*Session {
        const doc = try render.Document.openWithPassword(gpa, path, password);
        return fromDocument(gpa, doc);
    }

    pub fn openBytes(gpa: Allocator, file_bytes: []const u8) !*Session {
        return fromDocument(gpa, try render.Document.openFromMemory(gpa, file_bytes));
    }

    pub fn openBytesWithPassword(gpa: Allocator, file_bytes: []const u8, password: []const u8) !*Session {
        return fromDocument(gpa, try render.Document.openFromMemoryWithPassword(gpa, file_bytes, password));
    }

    fn fromDocument(gpa: Allocator, doc: *render.Document) !*Session {
        errdefer doc.close();
        const self = try gpa.create(Session);
        self.* = .{ .gpa = gpa, .doc = doc, .text_renderer = pdf.Renderer.init(&doc.doc, .{ .graphics = false }) };
        return self;
    }

    pub fn close(self: *Session) void {
        self.dropCaches();
        self.layouts.deinit(self.gpa);
        self.page_links.deinit(self.gpa);
        self.text_renderer.deinit();
        self.history.deinit(self.gpa);
        self.doc.close();
        self.closeRetired();
        self.retired.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// For a draw on a thread of its own, which reads the document's bytes while the window may edit:
    /// the document stays alive, even if an edit replaces it, until `unpin` (window thread only).
    pub fn pin(self: *Session) *render.Document {
        self.inflight += 1;
        return self.doc;
    }

    pub fn unpin(self: *Session) void {
        self.inflight -= 1;
        if (self.inflight == 0) self.closeRetired();
    }

    fn closeRetired(self: *Session) void {
        for (self.retired.items) |d| d.close();
        self.retired.clearRetainingCapacity();
    }

    fn retire(self: *Session, old: *render.Document) void {
        if (self.inflight == 0) return old.close();
        // Out of memory: the document is leaked rather than closed under a thread that reads it.
        self.retired.append(self.gpa, old) catch {};
    }

    /// The file as it would be saved now.
    pub fn bytes(self: *const Session) []const u8 {
        return self.doc.bytes;
    }

    pub fn pageCount(self: *const Session) usize {
        return self.doc.pageCount();
    }

    /// `saved_at` when no state of the history is what the file holds.
    const never_saved = std.math.maxInt(usize);

    pub fn dirty(self: *const Session) bool {
        return self.history.items.len != self.saved_at;
    }

    pub fn markSaved(self: *Session) void {
        self.saved_at = self.history.items.len;
    }

    /// False for files that cannot be extended in place: encrypted ones, and
    /// ones whose cross-reference data was damaged and rebuilt.
    pub fn canEdit(self: *const Session) bool {
        return self.doc.doc.crypt == null and !self.doc.doc.repaired;
    }

    /// Whether the file is signed or certified, as far as is told without
    /// checking anything. Asked once; the signature stays in the file whatever
    /// is added after it.
    pub fn isSigned(self: *Session) bool {
        if (self.signed) |known| return known;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const found = if (self.fields(arena.allocator())) |list| signatures.isSigned(&self.doc.doc, list) else |_| signatures.isSigned(&self.doc.doc, &.{});
        self.signed = found;
        return found;
    }

    pub fn canUndo(self: *const Session) bool {
        return self.history.items.len > 0;
    }

    fn dropCaches(self: *Session) void {
        var it = self.layouts.valueIterator();
        while (it.next()) |l| l.deinit(self.gpa);
        self.layouts.clearRetainingCapacity();
        self.page_links.clearRetainingCapacity();
        if (self.link_arena) |*a| a.deinit();
        self.link_arena = null;
    }

    /// Replaces the document with one opened from `new_bytes`.
    fn reopen(self: *Session, new_bytes: []const u8) Error!void {
        const fresh = try render.Document.openFromMemory(self.gpa, new_bytes);
        self.dropCaches();
        self.text_renderer.deinit();
        self.retire(self.doc);
        self.doc = fresh;
        self.text_renderer = pdf.Renderer.init(&fresh.doc, .{ .graphics = false });
        self.generation +%= 1;
    }

    fn page(self: *Session, index: usize) Error!pdf.pages.Page {
        return pdf.pages.page(&self.doc.doc, self.doc.pages, index) orelse error.NoSuchPage;
    }

    /// Applies the update `upd` (built on this session's document) and reopens the file.
    fn commit(self: *Session, upd: *pdf.write.Update) Error!void {
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        try upd.write(self.gpa, &out.writer);
        const old_len = self.doc.bytes.len;
        // Undone past the saved version and edited anew: that version cannot be
        // come back to, whatever length the history has later.
        const lost = self.saved_at > self.history.items.len;
        try self.history.append(self.gpa, old_len);
        errdefer _ = self.history.pop();
        try self.reopen(out.written());
        if (lost) self.saved_at = never_saved;
        // Keep the undo list bounded; the oldest edits become permanent.
        if (self.history.items.len > max_undo) {
            _ = self.history.orderedRemove(0);
            if (self.saved_at == 0) {
                // The version before the oldest edit was the saved one.
                self.saved_at = never_saved;
            } else if (self.saved_at != never_saved) self.saved_at -= 1;
        }
    }

    fn begin(self: *Session) Error!pdf.write.Update {
        if (!self.canEdit()) return error.CannotEdit;
        if (!self.changes_allowed and self.isSigned()) return error.SignedFile;
        return pdf.write.Update.init(self.gpa, &self.doc.doc);
    }

    /// Cuts the last edit.
    pub fn undo(self: *Session) Error!void {
        const len = self.history.pop() orelse return error.NothingToUndo;
        const keep = try self.gpa.dupe(u8, self.doc.bytes[0..len]);
        defer self.gpa.free(keep);
        self.reopen(keep) catch |e| {
            self.history.append(self.gpa, len) catch {};
            return e;
        };
    }

    // ---- reading ----------------------------------------------------------------------

    /// The text of page `index` with the position of every glyph, valid until the file changes.
    pub fn layout(self: *Session, index: usize) Error!*const pdf.text.Layout {
        if (self.layouts.getPtr(index)) |l| return l;
        const p = try self.page(index);
        var dl = self.text_renderer.render(self.gpa, p) catch return error.OutOfMemory;
        defer dl.deinit();
        var lay = try pdf.text.layout(self.gpa, &dl);
        errdefer lay.deinit(self.gpa);
        try self.store(index, lay);
        return self.layouts.getPtr(index).?;
    }

    fn store(self: *Session, index: usize, lay: pdf.text.Layout) Allocator.Error!void {
        if (self.layouts.count() >= self.layout_limit) {
            var it = self.layouts.valueIterator();
            while (it.next()) |l| l.deinit(self.gpa);
            self.layouts.clearRetainingCapacity();
        }
        try self.layouts.put(self.gpa, index, lay);
    }

    /// Keeps a copy of a layout the page helper made (R5-PDF-002) for page `index`, so the window does not
    /// lay the page out in its own process; nothing is kept if memory is short or the page has one already.
    /// `lay` stays the caller's, whatever allocator made it. The caller checks that it was made for this
    /// version of the file (`generation`).
    pub fn adoptLayout(self: *Session, index: usize, lay: pdf.text.Layout) void {
        if (self.layouts.contains(index)) return;
        const text = self.gpa.dupe(u8, lay.text) catch return;
        const boxes = self.gpa.dupe(pdf.text.Box, lay.boxes) catch {
            self.gpa.free(text);
            return;
        };
        self.store(index, .{ .text = text, .boxes = boxes }) catch {
            self.gpa.free(text);
            self.gpa.free(boxes);
        };
    }

    /// How many visible characters (spaces aside) page `index` has, to tell a
    /// scanned page from one with text. The layout is not kept.
    pub fn textAmount(self: *Session, index: usize) Error!usize {
        if (self.layouts.getPtr(index)) |l| return countInk(l.text);
        const p = try self.page(index);
        var dl = self.text_renderer.render(self.gpa, p) catch return error.OutOfMemory;
        defer dl.deinit();
        var lay = try pdf.text.layout(self.gpa, &dl);
        defer lay.deinit(self.gpa);
        return countInk(lay.text);
    }

    /// The visible characters (spaces aside) of a page's text.
    pub fn countInk(text: []const u8) usize {
        var n: usize = 0;
        for (text) |c| {
            if (!std.ascii.isWhitespace(c)) n += 1;
        }
        return n;
    }

    /// Replaces the document with a whole new file (such as one OCR made): it
    /// cannot be undone piece by piece, and is unsaved until saved.
    pub fn replaceAll(self: *Session, new_bytes: []const u8) Error!void {
        try self.reopen(new_bytes);
        self.history.clearRetainingCapacity();
        self.saved_at = never_saved;
    }

    /// The annotations of a page; allocated from `arena`.
    pub fn annotations(self: *Session, arena: Allocator, index: usize) Error![]pdf.annot.Annotation {
        return pdf.annot.list(arena, &self.doc.doc, try self.page(index));
    }

    /// The bookmarks of the document; allocated from `arena`.
    pub fn outline(self: *Session, arena: Allocator) Allocator.Error![]const pdf.outline.Item {
        return pdf.outline.read(arena, &self.doc.doc, self.doc.pages);
    }

    /// The form fields of the document; allocated from `arena`.
    pub fn fields(self: *Session, arena: Allocator) Allocator.Error![]pdf.form.Field {
        return pdf.form.fields(arena, &self.doc.doc, self.doc.pages);
    }

    /// The links of page `index`, in the order of its annotations.
    pub fn links(self: *Session, index: usize) Error![]const pdf.link.Link {
        if (self.page_links.get(index)) |found| return found;
        const p = try self.page(index);
        if (self.link_arena == null) self.link_arena = std.heap.ArenaAllocator.init(self.gpa);
        const found = try pdf.link.list(self.link_arena.?.allocator(), &self.doc.doc, self.doc.pages, p);
        try self.page_links.put(self.gpa, index, found);
        return found;
    }

    /// The link under (`x`, `y`), in points from the top left of page `index` as displayed.
    pub fn linkAt(self: *Session, index: usize, x: f64, y: f64) ?pdf.link.Link {
        const found = self.links(index) catch return null;
        if (found.len == 0) return null;
        const m = pdf.interp.baseMatrix(self.page(index) catch return null);
        // Later annotations lie on top.
        var i = found.len;
        while (i > 0) {
            i -= 1;
            const r = found[i].rect;
            const a = m.apply(r.x0, r.y0);
            const b = m.apply(r.x1, r.y1);
            if (x >= @min(a.x, b.x) and x <= @max(a.x, b.x) and y >= @min(a.y, b.y) and y <= @max(a.y, b.y)) return found[i];
        }
        return null;
    }

    // ---- editing ----------------------------------------------------------------------

    /// Adds a text markup annotation over `rects` (displayed-page rectangles).
    pub fn markup(self: *Session, index: usize, kind: pdf.annot.Kind, rects: []const pdf.text.Rect, meta: pdf.annot.Meta) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        _ = try pdf.annot.addMarkup(&upd, try self.page(index), kind, rects, meta);
        try self.commit(&upd);
    }

    pub fn addNote(self: *Session, index: usize, x: f64, y: f64, meta: pdf.annot.Meta) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        _ = try pdf.annot.addNote(&upd, try self.page(index), x, y, meta);
        try self.commit(&upd);
    }

    /// Adds free-hand ink: strokes of displayed-page points.
    pub fn addInk(self: *Session, index: usize, strokes: []const []const pdf.display.Point, width: f64, meta: pdf.annot.Meta) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        _ = try pdf.annot.addInk(&upd, try self.page(index), strokes, width, meta);
        try self.commit(&upd);
    }

    /// Adds a text box at (`x`, `y`), `w` by `h`, on the displayed page.
    pub fn addFreeText(self: *Session, index: usize, x: f64, y: f64, w: f64, h: f64, size: f64, meta: pdf.annot.Meta) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        const target = try self.page(index);
        if (fonts.needsEmbedding(meta.contents)) {
            var font = try fonts.find(self.gpa, &.{meta.contents});
            defer font.deinit();
            var embedder = pdf.draw.Embedder.init(&upd);
            _ = try pdf.annot.addFreeTextWith(&upd, target, x, y, w, h, size, meta, .{ .embedder = &embedder, .font = &font });
            try embedder.finish();
        } else _ = try pdf.annot.addFreeText(&upd, target, x, y, w, h, size, meta);
        try self.commit(&upd);
    }

    pub fn setNoteText(self: *Session, num: u32, contents: []const u8, date: ?[]const u8) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        // Only a text box draws its text on the page; a note's needs no font.
        const target = upd.get(num).asDict();
        const subtype = if (target) |d| self.doc.doc.getName(d, "Subtype") else null;
        if (subtype != null and std.mem.eql(u8, subtype.?, "FreeText") and fonts.needsEmbedding(contents)) {
            var font = try fonts.find(self.gpa, &.{contents});
            defer font.deinit();
            var embedder = pdf.draw.Embedder.init(&upd);
            try pdf.annot.setContentsWith(&upd, num, contents, date, .{ .embedder = &embedder, .font = &font });
            try embedder.finish();
        } else try pdf.annot.setContents(&upd, num, contents, date);
        try self.commit(&upd);
    }

    pub fn removeAnnotation(self: *Session, index: usize, num: u32) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        try pdf.annot.remove(&upd, try self.page(index), num);
        try self.commit(&upd);
    }

    /// Adds a bookmark that goes to page `index`, `top` points from the top of the page when given.
    pub fn addBookmark(self: *Session, index: usize, title: []const u8, top_from_page_top: ?f64) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        const p = try self.page(index);
        // The destination is in user space (y up): the page's top is crop_box.y1 (pages are unrotated here),
        // and a page can say its user space unit is more than a point (`/UserUnit`).
        const top: ?f64 = if (top_from_page_top) |t| p.crop_box.y1 - t / p.user_unit else null;
        _ = try pdf.outline.add(&upd, p.num, title, top);
        try self.commit(&upd);
    }

    pub fn removeBookmark(self: *Session, num: u32) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        try pdf.outline.remove(&upd, num);
        try self.commit(&upd);
    }

    pub fn fillText(self: *Session, field: pdf.form.Field, value: []const u8) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        // A combo box shows the display text of the choice that `value` names.
        var shown = value;
        if (field.kind == .combo) for (field.exports, field.options) |exported, option| {
            if (std.mem.eql(u8, exported, value) or std.mem.eql(u8, option, value)) {
                shown = option;
                break;
            }
        };
        // A password is drawn as stars, whatever it is.
        if (!field.password and fonts.needsEmbedding(shown)) {
            var font = try fonts.find(self.gpa, &.{shown});
            defer font.deinit();
            var embedder = pdf.draw.Embedder.init(&upd);
            try pdf.form.setTextWith(&upd, field, value, .{ .embedder = &embedder, .font = &font });
            try embedder.finish();
        } else try pdf.form.setText(&upd, field, value);
        try self.commit(&upd);
    }

    pub fn fillChecked(self: *Session, field: pdf.form.Field, widget: usize, on: bool) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        try pdf.form.setChecked(&upd, field, widget, on);
        try self.commit(&upd);
    }

    pub fn fillChoice(self: *Session, field: pdf.form.Field, choice: []const u8) Error!void {
        if (field.kind == .combo) return self.fillText(field, choice);
        return self.fillChoices(field, &.{choice});
    }

    /// Selects `choices` (any number, for a list that takes several) in a list box.
    pub fn fillChoices(self: *Session, field: pdf.form.Field, choices: []const []const u8) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        // A list box draws all its entries, so the font must have every one of them.
        var font: ?pdf.truetype.Font = if (anyNeedsEmbedding(field.options)) try self.fontFor(field.options) else null;
        defer if (font) |*f| f.deinit();
        if (font) |*f| {
            var embedder = pdf.draw.Embedder.init(&upd);
            try pdf.form.setChoicesWith(&upd, field, choices, .{ .embedder = &embedder, .font = f });
            try embedder.finish();
        } else try pdf.form.setChoices(&upd, field, choices);
        try self.commit(&upd);
    }

    /// A font with every character of `texts`, or null when there is none: for
    /// where the value can still be stored, and only its drawing shows `?`.
    fn fontFor(self: *Session, texts: []const []const u8) Error!?pdf.truetype.Font {
        return fonts.find(self.gpa, texts) catch |e| switch (e) {
            error.NoFont => null,
            else => return e,
        };
    }

    /// Gives the field named `only`, or every field, its default value again,
    /// as one edit. Fields that cannot be reset (read-only, buttons,
    /// signatures) are left alone. Returns how many were reset.
    pub fn resetFields(self: *Session, only: ?[]const u8) Error!usize {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const all = try self.fields(a);
        var upd = try self.begin();
        defer upd.deinit();
        var embedder = pdf.draw.Embedder.init(&upd);
        var done: usize = 0;
        for (all) |field| {
            if (only) |name| if (!std.mem.eql(u8, field.name, name)) continue;
            switch (field.kind) {
                .text, .combo, .list, .checkbox, .radio => {},
                else => continue,
            }
            if (field.read_only) continue;
            // What the default will draw, to know whether it needs a font.
            var shown: std.ArrayList([]const u8) = .empty;
            if (field.kind == .list) try shown.appendSlice(a, field.options);
            if ((field.kind == .text or field.kind == .combo) and !field.password) {
                if (try defaultText(a, &upd, field)) |text| try shown.append(a, text);
            }
            var font: ?pdf.truetype.Font = if (anyNeedsEmbedding(shown.items)) try self.fontFor(shown.items) else null;
            defer if (font) |*f| f.deinit();
            const result = if (font) |*f|
                pdf.form.resetWith(&upd, field, .{ .embedder = &embedder, .font = f })
            else
                pdf.form.reset(&upd, field);
            result catch |e| switch (e) {
                // This one field cannot be rewritten; when it was asked for, say so.
                error.DirectObject, error.NoAppearanceState => if (only != null) return e else continue,
                else => return e,
            };
            done += 1;
        }
        if (done == 0) return 0;
        try embedder.finish();
        try self.commit(&upd);
        return done;
    }

    /// Draws a watermark or stamp on the pages `indices`, as one edit.
    pub fn addStamp(self: *Session, indices: []const usize, spec: stamp.Spec) Error!void {
        var upd = try self.begin();
        defer upd.deinit();
        try stamp.apply(self.gpa, &upd, self.doc.pages, indices, spec);
        try self.commit(&upd);
    }

    /// Makes the form's filled-in fields part of their pages, as one edit.
    /// This erases nothing: the file still holds the earlier version.
    pub fn flattenForm(self: *Session) Error!pdf.flatten.Result {
        // As one step for Undo, however many edits it takes; and all or nothing.
        const before = try self.gpa.dupe(usize, self.history.items);
        defer self.gpa.free(before);
        const saved_before = self.saved_at;
        const start_len = self.doc.bytes.len;
        errdefer self.backTo(before, saved_before, start_len);

        try self.drawWithFonts();
        const result = try self.flattenWidgets();
        if (self.doc.bytes.len != start_len) try self.asOneStep(before, saved_before, start_len);
        return result;
    }

    /// pdf-zig draws a field it has to draw while flattening with Helvetica,
    /// which has Western European characters only: any other became `?` in the
    /// page, and the field with its real value was removed. So such fields are
    /// first drawn here with an embedded font, as when they are typed. One that
    /// is read-only cannot be rewritten, and then nothing is flattened.
    fn drawWithFonts(self: *Session) Error!void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var wanted: std.ArrayList(u32) = .empty;
        for (try self.fields(arena.allocator())) |f| {
            const beyond = switch (f.kind) {
                .text => !f.password and fonts.needsEmbedding(f.value),
                .combo, .list => anyNeedsEmbedding(f.options) or fonts.needsEmbedding(f.value),
                else => false,
            };
            if (!beyond) continue;
            // A read-only field cannot be filled again; flattenWidgets draws it itself.
            if (f.read_only) continue;
            try wanted.append(arena.allocator(), f.num);
        }
        for (wanted.items) |num| {
            // Each edit opens the file anew: the fields are read again from it.
            var fresh = std.heap.ArenaAllocator.init(self.gpa);
            defer fresh.deinit();
            const a = fresh.allocator();
            for (try self.fields(a)) |f| {
                if (f.num != num) continue;
                if (f.kind == .list) {
                    const chosen = try a.alloc([]const u8, f.selected.len);
                    for (f.selected, chosen) |from, *to| to.* = try a.dupe(u8, from);
                    try self.fillChoices(f, chosen);
                } else try self.fillText(f, try a.dupe(u8, f.value));
                break;
            }
        }
    }

    /// Makes the edits since `before` one: undoing it goes back to `start_len` bytes.
    fn asOneStep(self: *Session, before: []const usize, saved_before: usize, start_len: usize) Allocator.Error!void {
        try self.history.ensureTotalCapacity(self.gpa, before.len + 1);
        self.history.clearRetainingCapacity();
        self.history.appendSliceAssumeCapacity(before);
        self.history.appendAssumeCapacity(start_len);
        self.saved_at = saved_before;
        // As `commit` keeps the list.
        if (saved_before > before.len) self.saved_at = never_saved;
        if (self.history.items.len > max_undo) {
            _ = self.history.orderedRemove(0);
            if (self.saved_at == 0) {
                self.saved_at = never_saved;
            } else if (self.saved_at != never_saved) self.saved_at -= 1;
        }
    }

    /// After a failure part way: the file as it was, and its history.
    fn backTo(self: *Session, before: []const usize, saved_before: usize, start_len: usize) void {
        if (self.doc.bytes.len == start_len) return;
        const keep = self.gpa.dupe(u8, self.doc.bytes[0..start_len]) catch return;
        defer self.gpa.free(keep);
        self.reopen(keep) catch return;
        self.history.clearRetainingCapacity();
        self.history.appendSlice(self.gpa, before) catch return;
        self.saved_at = saved_before;
    }

    fn flattenWidgets(self: *Session) Error!pdf.flatten.Result {
        // What read-only fields show beyond Western European text: pdf-zig would
        // keep those fields (it will not turn their text into `?`), so they are
        // flattened with a font that has the characters, if one is installed.
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var texts: std.ArrayList([]const u8) = .empty;
        for (try self.fields(arena.allocator())) |f| {
            if (!f.read_only or f.password) continue;
            switch (f.kind) {
                .text => if (fonts.needsEmbedding(f.value)) try texts.append(arena.allocator(), f.value),
                .combo, .list => {
                    if (fonts.needsEmbedding(f.value)) try texts.append(arena.allocator(), f.value);
                    for (f.options) |o| if (fonts.needsEmbedding(o)) try texts.append(arena.allocator(), o);
                },
                else => {},
            }
        }
        var font: ?pdf.truetype.Font = if (texts.items.len > 0) try self.fontFor(texts.items) else null;
        defer if (font) |*f| f.deinit();
        if (texts.items.len > 0 and font == null) return error.CannotFlattenText;

        var upd = try self.begin();
        defer upd.deinit();
        var embedder = pdf.draw.Embedder.init(&upd);
        var total: pdf.flatten.Result = .{};
        for (0..self.pageCount()) |i| {
            const one = if (font) |*f|
                try pdf.flatten.widgetsWith(&upd, try self.page(i), .{ .embedder = &embedder, .font = f })
            else
                try pdf.flatten.widgets(&upd, try self.page(i));
            total.flattened += one.flattened;
            total.kept += one.kept;
            total.unencodable += one.unencodable;
        }
        if (font != null) try embedder.finish();
        if (total.flattened > 0) try self.commit(&upd);
        return total;
    }
};

/// Whether a link's address may be handed to the desktop, after the person
/// agrees. A PDF is untrusted: only web and mail addresses are opened, never
/// `file:` or a scheme that runs something. Only printable ASCII is accepted,
/// so that look-alike and direction-changing characters cannot disguise the
/// address shown in the question.
pub fn mayOpen(uri: []const u8) bool {
    if (uri.len == 0 or uri.len > 4096) return false;
    for (uri) |c| if (c <= ' ' or c >= 0x7F) return false;
    for ([_][]const u8{ "http://", "https://", "mailto:" }) |scheme| {
        if (uri.len > scheme.len and std.ascii.startsWithIgnoreCase(uri, scheme)) return true;
    }
    return false;
}

/// The display text of `field`'s default value, if it has one.
fn defaultText(a: Allocator, upd: *pdf.write.Update, field: pdf.form.Field) Error!?[]const u8 {
    const dict = upd.get(field.num).asDict() orelse return null;
    const value = pdf.form.inheritedIn(upd, dict, "DV") orelse return null;
    if (value != .string) return null;
    const text = try pdf.write.textToUtf8(a, value.string);
    for (field.exports, field.options) |exported, option| {
        if (std.mem.eql(u8, exported, text)) return option;
    }
    return text;
}

fn anyNeedsEmbedding(texts: []const []const u8) bool {
    for (texts) |text| if (fonts.needsEmbedding(text)) return true;
    return false;
}

/// The current time as a PDF date string, `D:YYYYMMDDHHmmSSZ` (UTC), written into `buf`.
pub fn pdfDate(buf: *[20]u8, unix_seconds: i64) []const u8 {
    const secs: u64 = @intCast(@max(0, unix_seconds));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = es.getEpochDay();
    const ymd = day.calculateYearDay();
    const md = ymd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "D:{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{
        ymd.year,             md.month.numeric(),      md.day_index + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch "";
}

// ---- tests -------------------------------------------------------------------------------------

const testing = std.testing;

fn testPdf(aa: Allocator) ![]u8 {
    const content = "BT /F1 12 Tf 10 50 Td (Hello world) Tj ET";
    const bodies = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [6 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> /Annots [6 0 R] >>",
        try std.fmt.allocPrint(aa, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ content.len, content }),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /Rect [10 10 120 30] /P 3 0 R >>",
    };
    return buildPdf(aa, &bodies);
}

/// A file made of `bodies` as objects 1, 2, ..., the first being the catalog.
fn buildPdf(aa: Allocator, bodies: []const []const u8) ![]u8 {
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(aa, "%PDF-1.7\n");
    const offs = try aa.alloc(usize, bodies.len);
    for (bodies, 0..) |b, i| {
        offs[i] = file.items.len;
        try file.print(aa, "{d} 0 obj\n{s}\nendobj\n", .{ i + 1, b });
    }
    const xpos = file.items.len;
    try file.print(aa, "xref\n0 {d}\n0000000000 65535 f \n", .{bodies.len + 1});
    for (offs) |o| try file.print(aa, "{d:0>10} 00000 n \n", .{o});
    try file.print(aa, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ bodies.len + 1, xpos });
    return file.items;
}

test "edits append, undo cuts them, and the dirty flag follows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const original = try testPdf(aa);
    const s = try Session.openBytes(testing.allocator, original);
    defer s.close();
    try testing.expect(s.canEdit());
    try testing.expect(!s.dirty());

    const lay = try s.layout(0);
    var found: std.ArrayList([2]u32) = .empty;
    defer found.deinit(testing.allocator);
    try lay.find(testing.allocator, "world", &found);
    try testing.expectEqual(@as(usize, 1), found.items.len);
    var rects: std.ArrayList(pdf.text.Rect) = .empty;
    defer rects.deinit(testing.allocator);
    try lay.rectsFor(testing.allocator, found.items[0][0], found.items[0][1], &rects);

    const gen = s.generation;
    try s.markup(0, .highlight, rects.items, .{ .contents = "hi" });
    try testing.expect(s.dirty());
    try testing.expect(s.generation != gen);
    try testing.expect(std.mem.startsWith(u8, s.bytes(), original));
    const annots = try s.annotations(aa, 0);
    // The widget and the highlight.
    try testing.expectEqual(@as(usize, 2), annots.len);
    try testing.expectEqual(pdf.annot.Kind.highlight, annots[1].kind);

    try s.addNote(0, 100, 20, .{ .contents = "remember" });
    try testing.expectEqual(@as(usize, 3), (try s.annotations(aa, 0)).len);

    try s.undo();
    try testing.expectEqual(@as(usize, 2), (try s.annotations(aa, 0)).len);
    try s.undo();
    try testing.expectEqualSlices(u8, original, s.bytes());
    try testing.expect(!s.dirty());
    try testing.expectError(error.NothingToUndo, s.undo());
}

test "an edit made after undoing past the save is not taken for the saved file" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const s = try Session.openBytes(gpa, try testPdf(arena.allocator()));
    defer s.close();
    try s.addNote(0, 100, 100, .{ .contents = "first" });
    s.markSaved();
    try testing.expect(!s.dirty());
    try s.undo();
    try testing.expect(s.dirty());
    try s.addNote(0, 100, 20, .{ .contents = "second" });
    // As long as the saved history, and another file.
    try testing.expect(s.dirty());
    try s.undo();
    try testing.expect(s.dirty());
    s.markSaved();
    try testing.expect(!s.dirty());

    // The saved version trimmed off the end of the undo list.
    for (0..max_undo + 1) |_| try s.addNote(0, 10, 10, .{ .contents = "more" });
    while (s.canUndo()) try s.undo();
    try testing.expect(s.dirty());
}

test "form fields can be filled and the value survives an undo of a later edit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const s = try Session.openBytes(testing.allocator, try testPdf(aa));
    defer s.close();
    var all = try s.fields(aa);
    try testing.expectEqual(@as(usize, 1), all.len);
    try s.fillText(all[0], "Dakota");
    all = try s.fields(aa);
    try testing.expectEqualStrings("Dakota", all[0].value);
    try s.addNote(0, 10, 10, .{ .contents = "x" });
    try s.undo();
    try testing.expectEqualStrings("Dakota", (try s.fields(aa))[0].value);
    // The filled value is part of the page's text now.
    const lay = try s.layout(0);
    try testing.expect(std.mem.indexOf(u8, lay.text, "Dakota") != null);
}

test "text beyond WinAnsi embeds a font and stays readable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const s = try Session.openBytes(testing.allocator, try testPdf(aa));
    defer s.close();
    const plain_size = s.bytes().len;

    // Ordinary text embeds nothing.
    try s.fillText((try s.fields(aa))[0], "plain caf\u{e9}");
    try testing.expect(std.mem.indexOf(u8, s.bytes()[plain_size..], "FontFile2") == null);

    const greek = "\u{391}\u{3b8}\u{3ae}\u{3bd}\u{3b1}";
    const before = s.bytes().len;
    s.fillText((try s.fields(aa))[0], greek) catch |e| switch (e) {
        error.NoFont => return error.SkipZigTest, // no TrueType font with Greek installed
        else => return e,
    };
    try testing.expect(std.mem.indexOf(u8, s.bytes()[before..], "FontFile2") != null);
    try testing.expectEqualStrings(greek, (try s.fields(aa))[0].value);
    // The letters drawn on the page are the ones typed, not `?`.
    try testing.expect(std.mem.indexOf(u8, (try s.layout(0)).text, greek) != null);

    // A text box, then its text changed.
    try s.addFreeText(0, 10, 10, 150, 30, 12, .{ .contents = greek });
    const box = (try s.annotations(aa, 0))[1];
    try s.setNoteText(box.num, greek ++ " 2", null);
    try testing.expect(std.mem.indexOf(u8, (try s.layout(0)).text, greek ++ " 2") != null);
    try s.undo();
}

test "only plain web and mail addresses may be opened" {
    for ([_][]const u8{ "https://example.org/a?b=1#c", "HTTP://example.org", "mailto:someone@example.org" }) |uri| try testing.expect(mayOpen(uri));
    for ([_][]const u8{ "", "https://", "file:///etc/passwd", "javascript:alert(1)", "smb://host/share", "/usr/bin/sh", "www.example.org", " https://example.org", "https://exa mple.org", "https://\u{202e}gro.elpmaxe", "https://ex\u{430}mple.org" }) |uri| try testing.expect(!mayOpen(uri));
}

test "a link is found under the pointer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const s = try Session.openBytes(testing.allocator, try buildPdf(aa, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Annots [5 0 R 6 0 R] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] >>",
        "<< /Type /Annot /Subtype /Link /Rect [10 70 60 90] /Dest [4 0 R /XYZ 0 100 0] >>",
        "<< /Type /Annot /Subtype /Link /Rect [100 10 190 30] /A << /S /URI /URI (https://example.org/) >> >>",
    }));
    defer s.close();
    // Page y runs up in the file and down on screen: [70, 90] is 10 to 30 from the top.
    const inside = s.linkAt(0, 20, 20) orelse return error.NoLink;
    try testing.expectEqual(@as(usize, 1), inside.target.page.page);
    const web = s.linkAt(0, 150, 80) orelse return error.NoLink;
    try testing.expectEqualStrings("https://example.org/", web.target.uri);
    try testing.expect(s.linkAt(0, 80, 50) == null);
    try testing.expect(s.linkAt(1, 20, 20) == null);
    // The cache goes with the document it was read from.
    try s.addNote(0, 1, 1, .{});
    try testing.expect(s.linkAt(0, 20, 20) != null);
}

/// A one-page form whose text field holds Greek and asks the reader to draw it
/// (`NeedAppearances`), as another program may leave it.
fn greekForm(aa: Allocator, flags: []const u8) ![]u8 {
    return buildPdf(aa, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] /NeedAppearances true /DA (/Helv 12 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Annots [4 0 R] >>",
        // UTF-16BE with its mark: the Greek for Athens.
        try std.fmt.allocPrint(aa, "<< /Type /Annot /Subtype /Widget /FT /Tx /T (town) {s} /V <FEFF039103B803AE03BD03B1> /Rect [10 40 190 70] /P 3 0 R >>", .{flags}),
    });
}

test "flattening a form keeps characters beyond Western European, or does nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const greek = "\u{391}\u{3b8}\u{3ae}\u{3bd}\u{3b1}";
    {
        // Read-only: it is drawn with an embedded font while flattening; with no
        // font that has the characters, nothing changes at all.
        const original = try greekForm(aa, "/Ff 1");
        const s = try Session.openBytes(testing.allocator, original);
        defer s.close();
        if (s.flattenForm()) |done| {
            try testing.expectEqual(@as(usize, 1), done.flattened);
            try testing.expectEqual(@as(usize, 0), done.unencodable);
            try testing.expect(s.dirty());
        } else |e| switch (e) {
            error.CannotFlattenText => {
                try testing.expectEqualSlices(u8, original, s.bytes());
                try testing.expect(!s.dirty() and !s.canUndo());
            },
            else => return e,
        }
    }
    const original = try greekForm(aa, "");
    const s = try Session.openBytes(testing.allocator, original);
    defer s.close();
    const result = s.flattenForm() catch |e| switch (e) {
        error.NoFont => return error.SkipZigTest, // no TrueType font with Greek installed
        else => return e,
    };
    try testing.expectEqual(@as(usize, 1), result.flattened);
    try testing.expectEqual(@as(usize, 0), (try s.fields(aa)).len);
    const text = (try s.layout(0)).text;
    try testing.expect(std.mem.indexOf(u8, text, greek) != null);
    try testing.expect(std.mem.indexOfScalar(u8, text, '?') == null);
    // One Undo gives back the form as it was.
    try s.undo();
    try testing.expectEqualSlices(u8, original, s.bytes());
    try testing.expect(!s.dirty() and !s.canUndo());
}

test "several choices, reset and flatten" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const s = try Session.openBytes(testing.allocator, try buildPdf(aa, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Annots [4 0 R 5 0 R] >>",
        // A list that takes several choices (flag 22), and a text field with a default.
        "<< /Type /Annot /Subtype /Widget /FT /Ch /Ff 2097152 /T (fruit) /Opt [(apple) (pear) (plum)] /Rect [10 40 90 95] /P 3 0 R >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /DV (unset) /V (unset) /Rect [10 10 120 30] /P 3 0 R >>",
    }));
    defer s.close();

    var all = try s.fields(aa);
    try testing.expect(all[0].multi_select);
    try s.fillChoices(all[0], &.{ "plum", "apple" });
    all = try s.fields(aa);
    try testing.expectEqual(@as(usize, 2), all[0].selected.len);
    try testing.expectEqualStrings("apple", all[0].selected[0]);
    try testing.expectEqualStrings("plum", all[0].selected[1]);

    try s.fillText(all[1], "Ada");
    try testing.expectEqual(@as(usize, 1), try s.resetFields("name"));
    all = try s.fields(aa);
    try testing.expectEqualStrings("unset", all[1].value);
    try testing.expectEqual(@as(usize, 2), all[0].selected.len);
    try testing.expectEqual(@as(usize, 2), try s.resetFields(null));
    try testing.expectEqual(@as(usize, 0), (try s.fields(aa))[0].selected.len);
    // Resetting the whole form was one edit.
    try s.undo();
    try testing.expectEqual(@as(usize, 2), (try s.fields(aa))[0].selected.len);

    try s.fillText((try s.fields(aa))[1], "kept on the page");
    const flat = try s.flattenForm();
    try testing.expectEqual(@as(usize, 2), flat.flattened);
    try testing.expectEqual(@as(usize, 0), (try s.fields(aa)).len);
    try testing.expect(std.mem.indexOf(u8, (try s.layout(0)).text, "kept on the page") != null);
    // Nothing left to do, so no edit is recorded.
    const history = s.history.items.len;
    try testing.expectEqual(@as(usize, 0), (try s.flattenForm()).flattened);
    try testing.expectEqual(history, s.history.items.len);
}

test "text and picture stamps are drawn on the pages asked for" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const s = try Session.openBytes(testing.allocator, try buildPdf(aa, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Rotate 90 >>",
    }));
    defer s.close();
    try s.addStamp(&.{1}, .{ .what = .{ .text = "DRAFT COPY" } });
    try testing.expect(std.mem.indexOf(u8, (try s.layout(1)).text, "DRAFT") != null);
    try testing.expectEqual(@as(usize, 0), (try s.layout(0)).text.len);

    // A 2x2 binary netpbm picture, red.
    const picture = "P6\n2 2\n255\n" ++ "\xff\x00\x00\xff\x00\x00\xff\x00\x00\xff\x00\x00";
    const before = s.bytes().len;
    try s.addStamp(&.{ 0, 1 }, .{ .what = .{ .image = .{ .file = picture, .position = .top_left } }, .opacity = 1 });
    try testing.expect(std.mem.indexOf(u8, s.bytes()[before..], "/Subtype /Image") != null or std.mem.indexOf(u8, s.bytes()[before..], "/Subtype/Image") != null);

    // A failed stamp records no edit.
    const history = s.history.items.len;
    try testing.expectError(error.EmptyText, s.addStamp(&.{0}, .{ .what = .{ .text = "  " } }));
    try testing.expectError(error.Unsupported, s.addStamp(&.{0}, .{ .what = .{ .image = .{ .file = "not a picture" } } }));
    try testing.expectEqual(history, s.history.items.len);
    try s.undo();
    try s.undo();
    try testing.expectEqual(@as(usize, 0), (try s.layout(1)).text.len);
}

test "bookmarks are added and removed as edits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const s = try Session.openBytes(testing.allocator, try testPdf(aa));
    defer s.close();
    try testing.expectEqual(@as(usize, 0), (try s.outline(aa)).len);
    try s.addBookmark(0, "Start", 10);
    const items = try s.outline(aa);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqual(@as(?f64, 90), items[0].dest.?.y); // 100 high, 10 down from the top
    try s.removeBookmark(items[0].num);
    try testing.expectEqual(@as(usize, 0), (try s.outline(aa)).len);
    try s.undo();
    try testing.expectEqual(@as(usize, 1), (try s.outline(aa)).len);
}

test "the date is in PDF form" {
    var buf: [20]u8 = undefined;
    try testing.expectEqualStrings("D:20261107121530Z", pdfDate(&buf, 1794053730));
}

test "text is counted, and a replaced file is unsaved with nothing to undo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const original = try testPdf(arena.allocator());
    const s = try Session.openBytes(testing.allocator, original);
    defer s.close();
    const amount = try s.textAmount(0);
    try testing.expect(amount >= "Helloworld".len);
    // Counted the same whether or not the layout is cached.
    _ = try s.layout(0);
    try testing.expectEqual(amount, try s.textAmount(0));

    try s.addNote(0, 100, 20, .{ .contents = "remember" });
    try s.replaceAll(original);
    try testing.expect(s.dirty());
    try testing.expect(!s.canUndo());
    try testing.expectEqualSlices(u8, original, s.bytes());
    s.markSaved();
    try testing.expect(!s.dirty());
}

test "a signed file is changed only after the user has allowed it" {
    const s = try Session.openBytes(testing.allocator, @embedFile("testdata/signed.pdf"));
    defer s.close();
    try testing.expect(s.isSigned());
    try testing.expectError(error.SignedFile, s.addBookmark(0, "Start", 10));
    try testing.expect(!s.dirty());
    s.changes_allowed = true;
    try s.addBookmark(0, "Start", 10);
    try testing.expect(s.dirty());
}

test "a file that is not signed is changed at once" {
    const s = try Session.openBytes(testing.allocator, @embedFile("testdata/unsigned.pdf"));
    defer s.close();
    try testing.expect(!s.isSigned());
    try s.addBookmark(0, "Start", 10);
}

test "a replaced document is kept while a background draw holds it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const original = try testPdf(arena.allocator());
    const s = try Session.openBytes(testing.allocator, original);
    defer s.close();
    const held = s.pin();
    const same = try testing.allocator.dupe(u8, s.bytes());
    defer testing.allocator.free(same);
    try s.reopen(same);
    try testing.expect(s.doc != held);
    try testing.expectEqual(@as(usize, 1), s.retired.items.len);
    try testing.expect(held.bytes.len > 0);
    s.unpin();
    try testing.expectEqual(@as(usize, 0), s.retired.items.len);
}

test "the page layouts kept are limited" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const bodies = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] >>",
    };
    const file = try buildPdf(aa, &bodies);
    const s = try Session.openBytes(testing.allocator, file);
    defer s.close();
    s.layout_limit = 2;
    for (0..3) |i| _ = try s.layout(i);
    try testing.expect(s.layouts.count() <= 2);
    _ = try s.layout(2);
    try testing.expect(s.layouts.count() >= 1);
}
