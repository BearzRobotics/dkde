// SPDX-License-Identifier: GPL-2.0-or-later
//! An ebook open for reading, without any GTK: one chapter (content document)
//! at a time as pages of the size asked for. The window uses it to know what is
//! where; the page helper (isolate.zig) uses it to draw. Both get the same
//! pages from the same bytes and options, and only the helper decodes pictures.

const std = @import("std");
const ebook = @import("ebook");
const er = @import("ebookrender");
const shaper = @import("shaper.zig");
const cairo = @import("cairo1");

const Allocator = std.mem.Allocator;

pub const Options = er.Options;
pub const Layout = er.Layout;
pub const Rect = er.Rect;
pub const Link = er.Link;

/// Larger files are not opened.
pub const max_file = 512 << 20;
const max_contents = 4000;
const max_matches = 2000;

/// A line of the table of contents.
pub const Row = struct {
    label: [:0]const u8,
    depth: u8,
    /// Null for a heading that leads nowhere.
    chapter: ?u32,
    fragment: []const u8,
};

pub const Match = struct { chapter: u32, start: u32, end: u32 };

pub const Page = struct {
    pub const paper = [3]f64{ 1, 1, 1 };
    pub const night = [3]f64{ 0.08, 0.08, 0.09 };
};

/// The pages for a view `width` by `height` (logical pixels): a column no
/// wider than reads well.
pub fn options(width: f64, height: f64, zoom: f64, night: bool, pixel_scale: f64, comic: bool) Options {
    // A comic's page is its picture, as large as the window lets it be (less
    // when zoomed out), with no margin and no column.
    if (comic) return .{
        .width = @floor(std.math.clamp(width * zoom, 160, 8000)),
        .height = @floor(std.math.clamp(height * zoom, 160, 8000)),
        .margin = 0,
        .font_size = 16,
        .book_colors = false,
        .pixel_scale = pixel_scale,
        .fill_pictures = true,
    };
    const font = 17 * zoom;
    const w = std.math.clamp(width, 160, @max(160, font * 38));
    return .{
        .width = @floor(w),
        .height = @floor(std.math.clamp(height, 160, 8000)),
        .margin = if (w < 360) 14 else 30,
        .font_size = font,
        .text = if (night) .{ 0.85, 0.85, 0.83 } else .{ 0.08, 0.08, 0.08 },
        .link = if (night) .{ 0.55, 0.72, 1 } else .{ 0.05, 0.27, 0.68 },
        .book_colors = !night,
        .pixel_scale = pixel_scale,
        // Hebrew, Arabic and the other scripts that need a real text engine.
        .shaper = &shaper.shaper,
    };
}

/// Whether a file that begins with `head` is a book this opens, not a PDF.
pub fn looksLike(head: []const u8) bool {
    // EPUB, DAISY, FictionBook in a ZIP, and CBZ comics.
    if (std.mem.startsWith(u8, head, "PK\x03\x04")) return true;
    // MOBI, AZW3.
    if (head.len >= 68 and std.mem.eql(u8, head[60..68], "BOOKMOBI")) return true;
    // CB7 (7z), CBR (RAR 4 and 5) and CBT (tar) comics.
    if (std.mem.startsWith(u8, head, "7z\xBC\xAF\x27\x1C")) return true;
    if (std.mem.startsWith(u8, head, "Rar!\x1A\x07")) return true;
    if (head.len >= 262 and std.mem.eql(u8, head[257..262], "ustar")) return true;
    // A FictionBook 2 file by itself: XML whose root is FictionBook.
    return std.mem.startsWith(u8, std.mem.trimStart(u8, head, "\xEF\xBB\xBF \t\r\n"), "<") and std.mem.indexOf(u8, head, "<FictionBook") != null;
}

var serials: u64 = 0;

/// A comic: page pictures, one to a chapter.
fn isComicFormat(format: ebook.Format) bool {
    return switch (format) {
        .cbz, .cbr, .cb7, .cbt => true,
        else => false,
    };
}

pub const Book = struct {
    gpa: Allocator,
    bytes: []u8,
    publication: ebook.Publication,
    /// Tells books apart for the helper; never the serial of a PDF.
    serial: u64,
    /// The reading order: indexes of the publication's resources.
    chapters: []const u32,
    /// For each section of the publication, its chapter.
    of_section: []const ?u32,
    contents: []const Row,
    arena: std.heap.ArenaAllocator,

    chapter: u32 = 0,
    blocks: ?er.Blocks = null,
    /// The chapter could not be read (damaged, or encrypted).
    unreadable: bool = false,
    pages: ?Layout = null,

    pub fn isComic(self: *const Book) bool {
        return isComicFormat(self.publication.format);
    }

    pub fn open(gpa: Allocator, file_bytes: []const u8) !*Book {
        const self = try gpa.create(Book);
        errdefer gpa.destroy(self);
        const bytes = try gpa.dupe(u8, file_bytes);
        errdefer gpa.free(bytes);
        var diag: ebook.Diagnostic = .{};
        var publication = try ebook.Publication.open(gpa, bytes, .{}, &diag);
        errdefer publication.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var chapters: std.ArrayList(u32) = .empty;
        const of_section = try a.alloc(?u32, publication.sections.len);
        for (publication.sections, of_section) |section, *chapter| {
            chapter.* = null;
            const document = section.document orelse continue;
            chapter.* = @intCast(chapters.items.len);
            try chapters.append(a, document);
        }
        if (chapters.items.len == 0) return error.InvalidPublication;
        var contents: std.ArrayList(Row) = .empty;
        try flatten(a, &contents, publication.toc, of_section, 0);

        serials += 1;
        self.* = .{
            .gpa = gpa,
            .bytes = bytes,
            .publication = publication,
            .serial = serials | 1 << 63,
            .chapters = chapters.items,
            .of_section = of_section,
            .contents = contents.items,
            .arena = arena,
        };
        return self;
    }

    fn flatten(a: Allocator, out: *std.ArrayList(Row), nodes: []const ebook.publication.Node, of_section: []const ?u32, depth: u8) Allocator.Error!void {
        for (nodes) |node| {
            if (out.items.len >= max_contents) return;
            var row: Row = .{ .label = try a.dupeSentinel(u8, node.label, 0), .depth = depth, .chapter = null, .fragment = "" };
            if (node.target) |t| if (t.section) |s| if (s < of_section.len) {
                row.chapter = of_section[s];
                row.fragment = t.fragment;
            };
            try out.append(a, row);
            if (depth < 8) try flatten(a, out, node.children, of_section, depth + 1);
        }
    }

    pub fn close(self: *Book) void {
        self.drop();
        self.publication.deinit();
        self.arena.deinit();
        self.gpa.free(self.bytes);
        self.gpa.destroy(self);
    }

    fn drop(self: *Book) void {
        if (self.pages) |*p| p.deinit();
        self.pages = null;
        if (self.blocks) |*b| b.deinit();
        self.blocks = null;
    }

    /// The chapter's blocks, read when first asked for.
    fn load(self: *Book, chapter: u32) !*er.Blocks {
        if (chapter >= self.chapters.len) return error.EntryNotFound;
        if (self.blocks != null and self.chapter == chapter) return &self.blocks.?;
        self.drop();
        self.chapter = chapter;
        self.unreadable = false;
        var diag: ebook.Diagnostic = .{};
        self.blocks = self.publication.blocks(self.gpa, self.chapters[chapter], &diag) catch |e| blk: {
            if (e == error.OutOfMemory) return e;
            self.unreadable = true;
            break :blk .{ .arena = .init(self.gpa), .text = "", .blocks = &.{}, .anchors = &.{}, .notes = &.{} };
        };
        return &self.blocks.?;
    }

    /// The pages of `chapter` as `wanted`. `cr` only measures text, and must
    /// have no transform.
    pub fn show(self: *Book, chapter: u32, wanted: Options, cr: *cairo.Context) !*Layout {
        const blocks = try self.load(chapter);
        if (self.pages) |*p| {
            if (std.meta.eql(p.options, wanted)) return p;
            p.deinit();
            self.pages = null;
        }
        self.pages = try er.layout(self.gpa, cr, &self.publication, blocks, wanted);
        return &self.pages.?;
    }

    /// Where `fragment` is in the text of the chapter now loaded; 0 if nowhere.
    pub fn offsetOf(self: *const Book, fragment: []const u8) u32 {
        const blocks = self.blocks orelse return 0;
        for (blocks.anchors) |anchor| if (std.mem.eql(u8, anchor.id, fragment)) return anchor.offset;
        return 0;
    }

    pub fn chapterOf(self: *const Book, target: ebook.publication.Target) ?u32 {
        const section = target.section orelse return null;
        return if (section < self.of_section.len) self.of_section[section] else null;
    }

    /// The contents line a chapter falls under: the last at or before it.
    pub fn rowOf(self: *const Book, chapter: u32) ?usize {
        var found: ?usize = null;
        var best: u32 = 0;
        for (self.contents, 0..) |row, i| {
            const c = row.chapter orelse continue;
            if (c <= chapter and (found == null or c > best)) {
                found = i;
                best = c;
            }
        }
        return found;
    }

    /// The words of the footnote or endnote a link calls for, if it is one.
    /// The caller frees them.
    pub fn noteText(self: *Book, gpa: Allocator, target: ebook.publication.Target) !?[]u8 {
        var diag: ebook.Diagnostic = .{};
        var blocks = self.publication.blocks(self.gpa, target.resource, &diag) catch return null;
        defer blocks.deinit();
        const note = blocks.note(target.fragment) orelse return null;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        for (blocks.blocks[note.first..note.end]) |block| {
            const text = std.mem.trim(u8, blocks.text[block.start..block.end], " \t\n");
            if (text.len == 0) continue;
            if (out.items.len > 0) try out.append(gpa, '\n');
            try out.appendSlice(gpa, text);
        }
        return try out.toOwnedSlice(gpa);
    }

    /// Every place `needle` is on a page of the book, ASCII letters in either
    /// case.
    pub fn find(self: *Book, gpa: Allocator, needle: []const u8, out: *std.ArrayList(Match)) !void {
        out.clearRetainingCapacity();
        if (needle.len == 0) return;
        for (self.chapters, 0..) |resource, chapter| {
            var diag: ebook.Diagnostic = .{};
            var blocks = self.publication.blocks(self.gpa, resource, &diag) catch |e| {
                if (e == error.OutOfMemory) return e;
                continue;
            };
            defer blocks.deinit();
            for (blocks.blocks) |block| {
                if (block.note) |n| if (blocks.notes[n].hidden) continue;
                const text = blocks.text[block.start..block.end];
                var at: usize = 0;
                while (std.ascii.findIgnoreCasePos(text, at, needle)) |i| {
                    if (out.items.len >= max_matches) return;
                    const start: u32 = block.start + @as(u32, @intCast(i));
                    try out.append(gpa, .{ .chapter = @intCast(chapter), .start = start, .end = start + @as(u32, @intCast(needle.len)) });
                    at = i + needle.len;
                }
            }
        }
    }
};

test "comics and a FictionBook open as books" {
    const gpa = std.testing.allocator;
    const comics = [_][]const u8{
        @embedFile("testdata/comic.cbz"),
        @embedFile("testdata/comic.cbt"),
        @embedFile("testdata/comic.cb7"),
        @embedFile("testdata/comic.cbr"),
    };
    for (comics) |bytes| {
        try std.testing.expect(looksLike(bytes[0..@min(bytes.len, 1024)]));
        const book = try Book.open(gpa, bytes);
        defer book.close();
        try std.testing.expectEqual(@as(usize, 3), book.chapters.len);
    }
    const story = @embedFile("testdata/story.fb2");
    try std.testing.expect(looksLike(story));
    const book = try Book.open(gpa, story);
    defer book.close();
    try std.testing.expectEqual(@as(usize, 2), book.chapters.len);
}

test "chapters, contents, pages, notes and finding" {
    const gpa = std.testing.allocator;
    const bytes = @embedFile("testdata/book.epub");
    try std.testing.expect(looksLike(bytes));
    try std.testing.expect(!looksLike("%PDF-1.7\n"));
    try std.testing.expect(looksLike("7z\xBC\xAF\x27\x1C\x00\x04"));
    try std.testing.expect(looksLike("\xEF\xBB\xBF<?xml version=\"1.0\"?>\n<FictionBook xmlns=\"x\">"));
    try std.testing.expect(!looksLike("<?xml version=\"1.0\"?>\n<svg/>"));
    var tar_head: [512]u8 = @splat(0);
    @memcpy(tar_head[257..262], "ustar");
    try std.testing.expect(looksLike(&tar_head));
    const book = try Book.open(gpa, bytes);
    defer book.close();
    try std.testing.expectEqual(@as(usize, 2), book.chapters.len);
    try std.testing.expectEqual(@as(usize, 3), book.contents.len);
    try std.testing.expectEqual(@as(u8, 1), book.contents[2].depth);
    try std.testing.expectEqual(@as(?usize, 0), book.rowOf(0));

    const surface = cairo.Surface.imageCreate(.argb32, 8, 8);
    defer surface.destroy();
    const cr = cairo.Context.create(surface);
    defer cr.destroy();
    const o = options(600, 500, 1, false, 1, false);
    const first = try book.show(0, o, cr);
    try std.testing.expect(first.pageCount() > 2);
    // The hidden footnote is on no page, but its link finds it.
    var matches: std.ArrayList(Match) = .empty;
    defer matches.deinit(gpa);
    try book.find(gpa, "hidden footnote", &matches);
    try std.testing.expectEqual(@as(usize, 0), matches.items.len);
    const target = book.publication.resolve(book.chapters[0], "#n1").?;
    const note = (try book.noteText(gpa, target)).?;
    defer gpa.free(note);
    try std.testing.expectEqualStrings("This is the hidden footnote.", note);

    try book.find(gpa, "ZEBRA", &matches);
    try std.testing.expectEqual(@as(usize, 1), matches.items.len);
    try std.testing.expectEqual(@as(u32, 1), matches.items[0].chapter);
    _ = try book.show(1, o, cr);
    const mark = book.offsetOf("mark");
    try std.testing.expect(mark > 0 and mark < matches.items[0].start);
}
