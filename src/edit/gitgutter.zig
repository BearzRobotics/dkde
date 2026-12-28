// SPDX-License-Identifier: GPL-2.0-or-later
//! Git in the editor: the branch name in the status bar and a coloured bar beside the lines that differ from the
//! last commit (green added, blue changed, red where lines were removed). It asks `git` (the program) in the
//! file's folder, without blocking, each time a file is opened, saved or shown. Not in a repository, or no git:
//! nothing is shown.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const gdk = @import("gdk4");
const cairo = @import("cairo1");

const diff = @import("diff.zig");
const Editor = @import("editor.zig").Editor;
const Doc = @import("doc.zig").Doc;

const max_hunks = 5000;

const Job = struct {
    editor: *Editor,
    doc: *Doc,
    kind: enum { hunks, branch },
    /// Cancelled by `Editor.onDestroy`; checked before `editor` is touched, because the Editor may be freed.
    cancel: *gio.Cancellable,
};

/// Starts the two questions for the document; the answers arrive later.
pub fn refresh(self: *Editor, doc: *Doc) void {
    const path = doc.path orelse return clear(doc);
    if (!self.git_on) return;
    const dir = std.fs.path.dirname(path) orelse return;
    const base = std.fs.path.basename(path);
    // A repository's own config can name programs for git to run (fsmonitor, filters, diff drivers), and the
    // file may be from a download. So git only hands over the staged copy, and the comparing is done here.
    var spec_buf: [600]u8 = undefined;
    const spec = std.fmt.bufPrint(&spec_buf, ":./{s}", .{base}) catch return;
    ask(self, doc, .hunks, &.{ "git", "--no-optional-locks", "-c", "core.fsmonitor=false", "-C", dir, "show", "--no-textconv", spec });
    ask(self, doc, .branch, &.{ "git", "--no-optional-locks", "-c", "core.fsmonitor=false", "-C", dir, "rev-parse", "--abbrev-ref", "HEAD" });
}

pub fn clear(doc: *Doc) void {
    doc.editor.allocator.free(doc.git_hunks);
    doc.git_hunks = &.{};
    if (doc.git_branch) |b| doc.editor.allocator.free(b);
    doc.git_branch = null;
}

fn ask(self: *Editor, doc: *Doc, kind: @FieldType(Job, "kind"), argv: []const []const u8) void {
    const gpa = self.allocator;
    var z: [12]?[*:0]const u8 = @splat(null);
    var owned: [11][:0]u8 = undefined;
    var n: usize = 0;
    defer for (owned[0..n]) |o| gpa.free(o);
    for (argv) |a| {
        if (n >= 11) return;
        owned[n] = gpa.dupeSentinel(u8, a, 0) catch return;
        z[n] = owned[n].ptr;
        n += 1;
    }
    var err: ?*glib.Error = null;
    const launcher = gio.SubprocessLauncher.new(.{ .stdout_pipe = true, .stderr_silence = true });
    defer launcher.as(gobject.Object).unref();
    // A partial clone must not reach out (through a command of the repository's choosing) for a missing object.
    launcher.setenv("GIT_NO_LAZY_FETCH", "1", 1);
    launcher.setenv("GIT_ALLOW_PROTOCOL", "none", 1);
    const sub = launcher.spawnv(@ptrCast(&z), &err) orelse {
        if (err) |e| e.free();
        return;
    };
    const job = std.heap.c_allocator.create(Job) catch {
        sub.as(gobject.Object).unref();
        return;
    };
    const cancel = self.git_cancel orelse blk: {
        self.git_cancel = gio.Cancellable.new();
        break :blk self.git_cancel.?;
    };
    _ = cancel.as(gobject.Object).ref();
    job.* = .{ .editor = self, .doc = doc, .kind = kind, .cancel = cancel };
    sub.communicateUtf8Async(null, cancel, onDone, job);
}

fn onDone(source_obj: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const job: *Job = @ptrCast(@alignCast(data.?));
    defer std.heap.c_allocator.destroy(job);
    defer job.cancel.as(gobject.Object).unref();
    const sub: *gio.Subprocess = @ptrCast(@alignCast(source_obj.?));
    defer sub.as(gobject.Object).unref();
    // The Editor was destroyed (and may be freed) while git ran: touch nothing of it.
    if (job.cancel.isCancelled() != 0) return;
    var out_raw: [*:0]u8 = undefined;
    var err: ?*glib.Error = null;
    if (sub.communicateUtf8Finish(result, &out_raw, null, &err) == 0) {
        if (err) |e| e.free();
        return;
    }
    const out: ?[*:0]u8 = out_raw;
    defer if (out) |o| glib.free(o);
    const self = job.editor;
    if (self.finished) return;
    // The tab may be gone.
    if (std.mem.indexOfScalar(*Doc, self.docs.items, job.doc) == null) return;
    const doc = job.doc;
    const text: []const u8 = if (out) |o| std.mem.span(o) else "";
    const ok = sub.getIfExited() != 0 and sub.getExitStatus() == 0;
    switch (job.kind) {
        .hunks => {
            var hunks: []diff.Hunk = &.{};
            if (ok) {
                var s: gtk.TextIter = undefined;
                var e: gtk.TextIter = undefined;
                doc.buffer.getBounds(&s, &e);
                const now = doc.buffer.getText(&s, &e, 1);
                defer glib.free(now);
                // The buffer holds "\n" line ends and no byte-order mark, whatever the file has.
                const staged = if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text[3..] else text;
                const old = std.mem.replaceOwned(u8, self.allocator, staged, "\r\n", "\n") catch return;
                defer self.allocator.free(old);
                // Too large to compare: show no bars rather than bars at stale lines.
                if (diff.lineDiff(self.allocator, old, std.mem.span(now))) |lines| {
                    defer self.allocator.free(lines);
                    hunks = diff.hunks(self.allocator, lines, max_hunks) catch &.{};
                } else |_| {}
            }
            self.allocator.free(doc.git_hunks);
            doc.git_hunks = hunks;
            doc.cursor_area.as(gtk.Widget).queueDraw();
        },
        .branch => {
            if (doc.git_branch) |b| self.allocator.free(b);
            const t = std.mem.trim(u8, text, " \r\n");
            doc.git_branch = if (ok and t.len > 0) self.allocator.dupe(u8, t) catch null else null;
            if (doc == self.cur) showBranch(self);
        },
    }
}

/// Shows the current tab's branch and the problems a language server found in the status bar.
pub fn showBranch(self: *Editor) void {
    var buf: [260]u8 = undefined;
    const doc = self.cur;
    var n: usize = 0;
    if (doc.git_branch) |b| {
        const w = std.fmt.bufPrint(buf[n..], "⎇ {s}", .{@import("textfile.zig").cut(b, 120)}) catch "";
        n += w.len;
    }
    if (doc.diag_errors > 0 or doc.diag_warnings > 0) {
        const w = std.fmt.bufPrint(buf[n..], "{s}✖ {d}  ⚠ {d}", .{ if (n > 0) "   " else "", doc.diag_errors, doc.diag_warnings }) catch "";
        n += w.len;
    }
    if (n == 0) return self.branch_label.as(gtk.Widget).setVisible(0);
    buf[@min(n, buf.len - 1)] = 0;
    self.branch_label.setText(@ptrCast(&buf));
    self.branch_label.as(gtk.Widget).setVisible(1);
}

/// Draws the bars in the left edge of the view (called from the document's overlay).
pub fn draw(doc: *Doc, cr: *cairo.Context) void {
    if (doc.git_hunks.len == 0) return;
    var rect: gdk.Rectangle = undefined;
    doc.view.getVisibleRect(&rect);
    for (doc.git_hunks) |h| {
        const last_line: u32 = h.line + @max(h.count, 1);
        var top: gtk.TextIter = undefined;
        _ = doc.buffer.getIterAtLine(&top, @intCast(h.line));
        var tr: gdk.Rectangle = undefined;
        doc.view.getIterLocation(&top, &tr);
        if (tr.f_y > rect.f_y + rect.f_height) break;
        var bot: gtk.TextIter = undefined;
        _ = doc.buffer.getIterAtLine(&bot, @intCast(@min(last_line, @as(u32, @intCast(doc.buffer.getLineCount())))));
        var br: gdk.Rectangle = undefined;
        doc.view.getIterLocation(&bot, &br);
        const y1: c_int = if (h.kind == .removed) tr.f_y else br.f_y;
        if (y1 < rect.f_y - 4 and tr.f_y < rect.f_y - 4) continue;
        var wx: c_int = 0;
        var wy: c_int = 0;
        doc.view.bufferToWindowCoords(.widget, 0, tr.f_y, &wx, &wy);
        const height: f64 = if (h.kind == .removed) 4 else @floatFromInt(@max(br.f_y - tr.f_y, tr.f_height));
        switch (h.kind) {
            .added => cr.setSourceRgb(0.18, 0.66, 0.30),
            .changed => cr.setSourceRgb(0.21, 0.52, 0.89),
            .removed => cr.setSourceRgb(0.86, 0.21, 0.27),
        }
        const y: f64 = @floatFromInt(wy);
        cr.rectangle(0, if (h.kind == .removed) y - 2 else y, 3, height);
        cr.fill();
    }
}
