// SPDX-License-Identifier: GPL-2.0-or-later
//! Language servers in the editor (optional). For a language with a server named in edit.toml
//! (`lsp-zig = "zls"`, `lsp-python = "pylsp"`, ...; the key is `lsp-` and the GtkSourceView language id) the
//! editor starts that program once, tells it about the open files, and shows what it finds: wavy underlines and
//! a count for errors and warnings (F8 jumps to the next), documentation at the cursor (Ctrl+Alt+K) and go to
//! definition (F12). Nothing is started unless a server is configured. The protocol is in lsp.zig.

const std = @import("std");
const gdk = @import("gdk4");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const lsp = @import("lsp.zig");
const memory = @import("memory.zig");
const source = @import("source.zig");
const extras = @import("extras.zig");
const textfile = @import("textfile.zig");
const Editor = @import("editor.zig").Editor;
const Doc = @import("doc.zig").Doc;

const tr = common.tr;

pub const tag_error = "dkde-diag-error";
pub const tag_warning = "dkde-diag-warning";
const max_diagnostics = 2000;

const Pending = struct { id: u32, kind: enum { initialize, hover, definition }, doc: *Doc };

pub const Client = struct {
    editor: *Editor,
    gpa: std.mem.Allocator,
    language: []u8,
    sub: *gio.Subprocess,
    stdin: *gio.OutputStream,
    stdout: *gio.InputStream,
    cancellable: *gio.Cancellable,
    reader: lsp.Reader,
    next_id: u32 = 1,
    ready: bool = false,
    dead: bool = false,
    pending: std.ArrayList(Pending) = .empty,
    outq: std.ArrayList([]u8) = .empty,
    writing: ?[]u8 = null,
};

pub fn createTags(buffer: *gtk.TextBuffer) void {
    const names = [_]struct { name: [:0]const u8, colour: [:0]const u8 }{
        .{ .name = tag_error, .colour = "#e01b24" },
        .{ .name = tag_warning, .colour = "#e5a50a" },
    };
    for (names) |n| {
        const tag = gtk.TextTag.new(n.name);
        tag.as(gobject.Object).set("underline", @as(c_int, 4), @as(?*anyopaque, null)); // PANGO_UNDERLINE_ERROR
        var rgba: gdk.RGBA = undefined;
        _ = rgba.parse(n.colour);
        tag.as(gobject.Object).set("underline-rgba", @as(*const gdk.RGBA, &rgba), @as(?*anyopaque, null));
        _ = buffer.getTagTable().add(tag);
        tag.as(gobject.Object).unref();
    }
}

fn configured(self: *Editor, language: []const u8) ?[]u8 {
    // The Text editor page of Settings may have changed it since the editor started.
    self.config.reload() catch {};
    var key_buf: [96]u8 = undefined;
    const key = std.fmt.bufPrintSentinel(&key_buf, "lsp-{s}", .{language}, 0) catch return null;
    const cmd = self.config.getString(self.allocator, "edit", key, "") catch return null;
    if (cmd.len == 0) {
        self.allocator.free(cmd);
        return null;
    }
    return cmd;
}

fn findClient(self: *Editor, language: []const u8) ?*Client {
    for (self.lsp_clients.items) |c| if (!c.dead and std.mem.eql(u8, c.language, language)) return c;
    return null;
}

/// The folder a project starts at: the first above the file with a marker, else the file's own folder.
fn projectRoot(buf: []u8, path: []const u8) []const u8 {
    const markers = [_][]const u8{ ".git", "build.zig", "Cargo.toml", "go.mod", "pyproject.toml", "package.json", "compile_commands.json" };
    var dir = std.fs.path.dirname(path) orelse return "/";
    var d: usize = 0;
    while (d < 30) : (d += 1) {
        for (markers) |m| {
            const probe = std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, m }) catch continue;
            if (common.fsio.exists(probe)) return dir;
        }
        dir = std.fs.path.dirname(dir) orelse break;
        if (dir.len <= 1) break;
    }
    return std.fs.path.dirname(path) orelse "/";
}

/// Words of a command line (split on blanks; no quoting).
fn splitCommand(gpa: std.mem.Allocator, cmd: []const u8) !struct { strings: [][:0]u8, argv: []?[*:0]const u8 } {
    var words: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (words.items) |w| gpa.free(w);
        words.deinit(gpa);
    }
    var it = std.mem.tokenizeAny(u8, cmd, " \t");
    while (it.next()) |w| try words.append(gpa, try gpa.dupeSentinel(u8, w, 0));
    const argv = try gpa.alloc(?[*:0]const u8, words.items.len + 1);
    for (words.items, 0..) |w, i| argv[i] = w.ptr;
    argv[words.items.len] = null;
    return .{ .strings = try words.toOwnedSlice(gpa), .argv = argv };
}

/// A document was loaded (or its language changed): connect it to its server, starting that if need be.
pub fn attach(self: *Editor, doc: *Doc) void {
    // A tab whose language changed leaves the server of the old one.
    if (doc.lsp_client) |c| {
        const now: []const u8 = if (source.language(doc.buffer)) |l| source.languageId(l) else "";
        if (!std.mem.eql(u8, c.language, now)) drop(doc);
    }
    if (doc.path == null or doc.lsp_client != null) return;
    const lang_obj = source.language(doc.buffer) orelse return;
    const lang = source.languageId(lang_obj);
    const cmd = configured(self, lang) orelse return;
    defer self.allocator.free(cmd);
    const client = findClient(self, lang) orelse start(self, lang, cmd, doc) orelse return;
    doc.lsp_client = client;
    if (client.ready) open(client, doc);
}

fn start(self: *Editor, lang: []const u8, cmd: []const u8, doc: *Doc) ?*Client {
    const gpa = self.allocator;
    const parts = splitCommand(gpa, cmd) catch return null;
    defer {
        for (parts.strings) |w| gpa.free(w);
        gpa.free(parts.strings);
        gpa.free(parts.argv);
    }
    if (parts.strings.len == 0) return null;
    var err: ?*glib.Error = null;
    const sub = gio.Subprocess.newv(@ptrCast(parts.argv.ptr), .{ .stdin_pipe = true, .stdout_pipe = true, .stderr_silence = true }, &err) orelse {
        if (err) |e| e.free();
        var buf: [200]u8 = undefined;
        self.flash(std.fmt.bufPrintSentinel(&buf, "The language server \"{s}\" could not be started.", .{parts.strings[0][0..@min(parts.strings[0].len, 80)]}, 0) catch "");
        return null;
    };
    const c = gpa.create(Client) catch {
        sub.forceExit();
        sub.as(gobject.Object).unref();
        return null;
    };
    c.* = .{
        .editor = self,
        .gpa = gpa,
        .language = gpa.dupe(u8, lang) catch {
            sub.forceExit();
            sub.as(gobject.Object).unref();
            gpa.destroy(c);
            return null;
        },
        .sub = sub,
        .stdin = sub.getStdinPipe().?,
        .stdout = sub.getStdoutPipe().?,
        .cancellable = gio.Cancellable.new(),
        .reader = lsp.Reader.init(gpa),
    };
    self.lsp_clients.append(gpa, c) catch {
        // Nothing else knows this client yet: the server is stopped and the record freed.
        sub.forceExit();
        c.reader.deinit();
        c.cancellable.as(gobject.Object).unref();
        gpa.free(c.language);
        gpa.destroy(c);
        return null;
    };
    // initialize. From here on a failure ends the client (and its server) the usual way.
    var rootbuf: [4200]u8 = undefined;
    const root = projectRoot(&rootbuf, doc.path orelse "/");
    const root_uri = lsp.pathToUri(gpa, root) catch return startFailed(c);
    defer gpa.free(root_uri);
    const id = c.next_id;
    c.next_id += 1;
    const body = lsp.initializeRequest(gpa, id, root_uri, std.c.getpid()) catch return startFailed(c);
    defer gpa.free(body);
    c.pending.append(gpa, .{ .id = id, .kind = .initialize, .doc = doc }) catch return startFailed(c);
    send(c, body);
    c.stdout.readBytesAsync(65536, glib.PRIORITY_DEFAULT, c.cancellable, onRead, c);
    return c;
}

fn startFailed(c: *Client) ?*Client {
    die(c);
    return null;
}

// ---- writing --------------------------------------------------------------------

fn send(c: *Client, body: []const u8) void {
    if (c.dead) return;
    const gpa = c.editor.allocator;
    const framed = lsp.frame(gpa, body) catch return;
    c.outq.append(gpa, framed) catch return gpa.free(framed);
    pump(c);
}

/// A document larger than this (in characters) is not sent to the language server again after it opens.
const max_sync_chars = 4 << 20;

/// Each didChange carries the whole text, so when the server reads slowly (or not at all) the queued ones for this
/// document are replaced by the newest instead of piling up. The message being written is left alone.
fn dropStaleChanges(c: *Client, uri: []const u8) void {
    if (c.outq.items.len <= 8) return;
    const gpa = c.editor.allocator;
    var i: usize = 0;
    while (i < c.outq.items.len) {
        // Only the head is searched: the method and the uri come first, and the text may hold any string.
        const m = c.outq.items[i][0..@min(c.outq.items[i].len, uri.len * 2 + 256)];
        if (std.mem.indexOf(u8, m, "\"textDocument/didChange\"") != null and std.mem.indexOf(u8, m, uri) != null) {
            gpa.free(c.outq.orderedRemove(i));
        } else i += 1;
    }
}

fn pump(c: *Client) void {
    if (c.writing != null or c.outq.items.len == 0 or c.dead) return;
    const msg = c.outq.orderedRemove(0);
    c.writing = msg;
    c.stdin.writeAllAsync(msg.ptr, msg.len, glib.PRIORITY_DEFAULT, c.cancellable, onWritten, c);
}

fn onWritten(source_obj: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const c: *Client = @ptrCast(@alignCast(data.?));
    const stream: *gio.OutputStream = @ptrCast(@alignCast(source_obj.?));
    var err: ?*glib.Error = null;
    const ok = stream.writeAllFinish(result, null, &err) != 0;
    if (err) |e| e.free();
    if (c.writing) |m| c.gpa.free(m);
    c.writing = null;
    if (!ok) return die(c);
    pump(c);
}

// ---- reading --------------------------------------------------------------------

fn onRead(source_obj: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const c: *Client = @ptrCast(@alignCast(data.?));
    const stream: *gio.InputStream = @ptrCast(@alignCast(source_obj.?));
    var err: ?*glib.Error = null;
    const bytes = stream.readBytesFinish(result, &err);
    if (err) |e| e.free();
    if (c.dead) {
        if (bytes) |b| b.unref();
        return;
    }
    const b = bytes orelse return die(c);
    defer b.unref();
    var n: usize = 0;
    const p = b.getData(&n) orelse return die(c);
    if (n == 0) return die(c); // the server ended
    c.reader.feed(p[0..n]) catch return die(c);
    while (true) {
        const body = c.reader.next() catch return die(c);
        const msg = body orelse break;
        defer c.editor.allocator.free(msg);
        handle(c, msg);
        if (c.dead) return;
    }
    c.stdout.readBytesAsync(65536, glib.PRIORITY_DEFAULT, c.cancellable, onRead, c);
}

fn die(c: *Client) void {
    if (c.dead) return;
    c.dead = true;
    const self = c.editor;
    c.cancellable.cancel();
    // What the dead client held is let go; the record stays (a read or write that was already started
    // still ends in its callbacks) until the editor closes.
    c.reader.deinit();
    c.reader = lsp.Reader.init(c.gpa);
    c.pending.clearAndFree(c.gpa);
    for (c.outq.items) |m| c.gpa.free(m);
    c.outq.clearAndFree(c.gpa);
    // A server that hung, or that sent something unusable, must not stay running (GLib reaps it when it ends).
    c.sub.forceExit();
    for (self.docs.items) |d| if (d.lsp_client == c) {
        d.lsp_client = null;
        clearDiagnostics(d);
    };
    if (!self.finished) self.flash(tr("The language server stopped."));
}

fn docOfUri(self: *Editor, uri: []const u8) ?*Doc {
    const path = (lsp.uriToPath(self.allocator, uri) catch null) orelse return null;
    defer self.allocator.free(path);
    for (self.docs.items) |d| if (d.path) |p| if (std.mem.eql(u8, p, path)) return d;
    return null;
}

fn handle(c: *Client, body: []const u8) void {
    const self = c.editor;
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const msg = lsp.parseMessage(a, body) catch return;
    switch (msg) {
        .request => |r| {
            // Registrations, progress and so on: accepted with an empty answer.
            const reply = lsp.nullReply(self.allocator, r.id_json) catch return;
            defer self.allocator.free(reply);
            send(c, reply);
        },
        .notification => |n| {
            if (std.mem.eql(u8, n.method, "textDocument/publishDiagnostics")) {
                const d = lsp.diagnostics(a, n.params, max_diagnostics) catch return;
                if (docOfUri(self, d.uri)) |doc| applyDiagnostics(doc, d.list);
            }
        },
        .response => |r| {
            var i: usize = 0;
            while (i < c.pending.items.len) : (i += 1) {
                if (c.pending.items[i].id != r.id) continue;
                const p = c.pending.orderedRemove(i);
                onResponse(c, p, r.result, r.failed, a);
                return;
            }
        },
        .ignored => {},
    }
}

fn onResponse(c: *Client, p: Pending, result: std.json.Value, failed: bool, a: std.mem.Allocator) void {
    const self = c.editor;
    switch (p.kind) {
        .initialize => {
            if (failed) return die(c);
            const note = lsp.notification(self.allocator, "initialized", "{}") catch return;
            defer self.allocator.free(note);
            send(c, note);
            c.ready = true;
            for (self.docs.items) |d| if (d.lsp_client == c) open(c, d);
        },
        .hover => {
            if (failed or std.mem.indexOfScalar(*Doc, self.docs.items, p.doc) == null) return;
            const text = (lsp.hoverText(a, result) catch null) orelse return self.flash(tr("No documentation here."));
            showText(self, p.doc, text);
        },
        .definition => {
            if (failed) return self.flash(tr("No definition found."));
            const locs = lsp.locations(a, result, 10) catch return;
            if (locs.len == 0) return self.flash(tr("No definition found."));
            const path = (lsp.uriToPath(self.allocator, locs[0].uri) catch null) orelse return self.flash(tr("That definition is not in a file."));
            defer self.allocator.free(path);
            const z = self.allocator.dupeSentinel(u8, path, 0) catch return;
            defer self.allocator.free(z);
            const file = gio.File.newForPath(z);
            defer file.as(gobject.Object).unref();
            self.openFile(file, memory.Place{ .line = locs[0].line, .column = locs[0].column });
        },
    }
}

// ---- documents -------------------------------------------------------------------

fn uriFor(self: *Editor, doc: *Doc) ?[]u8 {
    const path = doc.path orelse return null;
    return lsp.pathToUri(self.allocator, path) catch null;
}

fn languageId(doc: *Doc) []const u8 {
    return if (source.language(doc.buffer)) |l| source.languageId(l) else "plaintext";
}

fn open(c: *Client, doc: *Doc) void {
    const self = c.editor;
    const uri = uriFor(self, doc) orelse return;
    defer self.allocator.free(uri);
    const text = doc.text(self.allocator) catch return;
    defer self.allocator.free(text);
    doc.lsp_version = 1;
    doc.lsp_opened = true;
    const body = lsp.didOpen(self.allocator, uri, languageId(doc), 1, text) catch return;
    defer self.allocator.free(body);
    send(c, body);
}

/// The text of a connected document changed: tell the server shortly.
pub fn changed(doc: *Doc) void {
    if (doc.lsp_client == null or !doc.lsp_opened or doc.lsp_timer != 0) return;
    doc.lsp_timer = glib.timeoutAdd(400, onChangeTimer, doc);
}

fn onChangeTimer(data: ?*anyopaque) callconv(.c) c_int {
    const doc: *Doc = @ptrCast(@alignCast(data.?));
    doc.lsp_timer = 0;
    const c = doc.lsp_client orelse return 0;
    if (c.dead or !doc.lsp_opened) return 0;
    const self = c.editor;
    const uri = uriFor(self, doc) orelse return 0;
    defer self.allocator.free(uri);
    // A huge buffer is not mirrored on every pause in typing (the server keeps the last text it was sent).
    if (doc.buffer.getCharCount() > max_sync_chars) return 0;
    const text = doc.text(self.allocator) catch return 0;
    defer self.allocator.free(text);
    doc.lsp_version += 1;
    const body = lsp.didChange(self.allocator, uri, doc.lsp_version, text) catch return 0;
    defer self.allocator.free(body);
    dropStaleChanges(c, uri);
    send(c, body);
    return 0;
}

/// A tab is closing.
pub fn detach(doc: *Doc) void {
    if (doc.lsp_timer != 0) _ = glib.Source.remove(doc.lsp_timer);
    doc.lsp_timer = 0;
    if (doc.lsp_client) |c| if (!c.dead and doc.lsp_opened) {
        if (uriFor(c.editor, doc)) |uri| {
            defer c.editor.allocator.free(uri);
            if (lsp.didClose(c.editor.allocator, uri)) |body| {
                defer c.editor.allocator.free(body);
                send(c, body);
            } else |_| {}
        }
    };
    doc.lsp_client = null;
    doc.lsp_opened = false;
    freeDiagnostics(doc);
}

/// The tab is taking another name or language, or is being emptied: closes the document at the server
/// (while the tab still has the old path) and removes what the server reported.
pub fn drop(doc: *Doc) void {
    detach(doc);
    clearDiagnostics(doc);
}

/// The editor is closing: the servers are told to exit and stopped.
pub fn shutdownAll(self: *Editor) void {
    for (self.lsp_clients.items) |c| {
        if (!c.dead) {
            c.dead = true;
            c.cancellable.cancel();
            c.sub.forceExit();
        }
    }
}

// ---- diagnostics ------------------------------------------------------------------

fn freeDiagnostics(doc: *Doc) void {
    for (doc.diags) |d| doc.editor.allocator.free(d.message);
    doc.editor.allocator.free(doc.diags);
    doc.diags = &.{};
}

fn clearDiagnostics(doc: *Doc) void {
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    doc.buffer.getBounds(&s, &e);
    doc.buffer.removeTagByName(tag_error, &s, &e);
    doc.buffer.removeTagByName(tag_warning, &s, &e);
    freeDiagnostics(doc);
    doc.diag_errors = 0;
    doc.diag_warnings = 0;
    if (doc == doc.editor.cur) @import("gitgutter.zig").showBranch(doc.editor);
}

/// The iterator for an LSP position (the column counts UTF-16 units).
fn iterAt(buffer: *gtk.TextBuffer, line: u32, column: u32, it: *gtk.TextIter) void {
    if (buffer.getIterAtLine(it, @intCast(@min(line, @as(u32, @intCast(@max(buffer.getLineCount() - 1, 0)))))) == 0) buffer.getEndIter(it);
    var units: u32 = 0;
    while (units < column and it.endsLine() == 0) {
        const c = it.getChar();
        units += if (c > 0xFFFF) 2 else 1;
        _ = it.forwardChar();
    }
}

fn applyDiagnostics(doc: *Doc, list: []const lsp.Diagnostic) void {
    const self = doc.editor;
    clearDiagnostics(doc);
    const gpa = self.allocator;
    const owned = gpa.alloc(Diag, list.len) catch return;
    var made: usize = 0;
    for (list) |d| {
        const msg = gpa.dupe(u8, d.message) catch break;
        owned[made] = .{ .line = d.line, .column = d.column, .end_line = d.end_line, .end_column = d.end_column, .severity = d.severity, .message = msg };
        made += 1;
        var s: gtk.TextIter = undefined;
        var e: gtk.TextIter = undefined;
        iterAt(doc.buffer, d.line, d.column, &s);
        iterAt(doc.buffer, d.end_line, d.end_column, &e);
        if (e.compare(&s) <= 0) {
            e = s;
            if (e.endsLine() == 0) _ = e.forwardChar() else _ = s.backwardChar();
        }
        switch (d.severity) {
            .err => {
                doc.buffer.applyTagByName(tag_error, &s, &e);
                doc.diag_errors += 1;
            },
            .warning => {
                doc.buffer.applyTagByName(tag_warning, &s, &e);
                doc.diag_warnings += 1;
            },
            else => {},
        }
    }
    if (gpa.realloc(owned, made)) |shorter| {
        doc.diags = shorter;
    } else |_| {
        // Never store a slice shorter than its allocation (the free would be sized wrong): copy it instead.
        if (gpa.dupe(Diag, owned[0..made])) |copy| {
            gpa.free(owned);
            doc.diags = copy;
        } else |_| {
            for (owned[0..made]) |d| gpa.free(d.message);
            gpa.free(owned);
            doc.diags = &.{};
            doc.diag_errors = 0;
            doc.diag_warnings = 0;
        }
    }
    if (doc == self.cur) @import("gitgutter.zig").showBranch(self);
}

pub const Diag = struct {
    line: u32,
    column: u32,
    end_line: u32,
    end_column: u32,
    severity: lsp.Severity,
    message: []u8,
};

/// F8: the next problem after the cursor (wrapping), with its message.
pub fn nextProblem(self: *Editor) void {
    const doc = self.cur;
    if (doc.diags.len == 0) return self.flash(tr("No problems reported."));
    var cur: gtk.TextIter = undefined;
    doc.buffer.getIterAtMark(&cur, doc.buffer.getInsert());
    const here_line: u32 = @intCast(cur.getLine());
    const here_col: u32 = @intCast(cur.getLineOffset());
    var best: ?usize = null;
    var first: ?usize = null;
    for (doc.diags, 0..) |d, i| {
        if (d.severity != .err and d.severity != .warning) continue;
        if (first == null or d.line < doc.diags[first.?].line or (d.line == doc.diags[first.?].line and d.column < doc.diags[first.?].column)) first = i;
        const after = d.line > here_line or (d.line == here_line and d.column > here_col);
        if (!after) continue;
        if (best == null or d.line < doc.diags[best.?].line or (d.line == doc.diags[best.?].line and d.column < doc.diags[best.?].column)) best = i;
    }
    const pick = best orelse first orelse return self.flash(tr("No problems reported."));
    const d = doc.diags[pick];
    var it: gtk.TextIter = undefined;
    iterAt(doc.buffer, d.line, d.column, &it);
    doc.buffer.placeCursor(&it);
    _ = doc.focused.scrollToIter(&it, 0.1, 1, 0, 0.4);
    const text = std.fmt.allocPrintSentinel(self.allocator, "{s}", .{textfile.cut(d.message, 300)}, 0) catch return;
    defer self.allocator.free(text);
    self.flash(text);
}

// ---- requests ---------------------------------------------------------------------

fn position(doc: *Doc) struct { line: u32, column: u32 } {
    var it: gtk.TextIter = undefined;
    doc.buffer.getIterAtMark(&it, doc.buffer.getInsert());
    var ls = it;
    _ = ls.setLineOffset(0);
    var units: u32 = 0;
    while (ls.compare(&it) < 0) {
        units += if (ls.getChar() > 0xFFFF) 2 else 1;
        _ = ls.forwardChar();
    }
    return .{ .line = @intCast(it.getLine()), .column = units };
}

fn ask(self: *Editor, kind: @FieldType(Pending, "kind"), method: []const u8) void {
    const doc = self.cur;
    const c = doc.lsp_client orelse return self.flash(tr("No language server for this file. Set lsp-LANGUAGE in edit.toml."));
    if (c.dead or !c.ready or !doc.lsp_opened) return self.flash(tr("The language server is not ready yet."));
    const uri = uriFor(self, doc) orelse return;
    defer self.allocator.free(uri);
    // The server must have the text as it is now.
    if (doc.lsp_timer != 0) {
        _ = glib.Source.remove(doc.lsp_timer);
        _ = onChangeTimer(doc);
    }
    const id = c.next_id;
    c.next_id += 1;
    const pos = position(doc);
    const body = lsp.positionRequest(self.allocator, id, method, uri, pos.line, pos.column) catch return;
    defer self.allocator.free(body);
    c.pending.append(self.allocator, .{ .id = id, .kind = kind, .doc = doc }) catch return;
    send(c, body);
}

pub fn hover(self: *Editor) void {
    ask(self, .hover, "textDocument/hover");
}

pub fn definition(self: *Editor) void {
    ask(self, .definition, "textDocument/definition");
}

fn showText(self: *Editor, doc: *Doc, text: []const u8) void {
    _ = self;
    dropHover(doc);
    const pop = gtk.Popover.new();
    const gpa = doc.editor.allocator;
    const z = gpa.dupeSentinel(u8, textfile.cut(text, 4000), 0) catch return;
    defer gpa.free(z);
    const label = gtk.Label.new(z);
    label.setWrap(1);
    label.setMaxWidthChars(80);
    label.setXalign(0);
    label.setSelectable(0);
    label.as(gtk.Widget).addCssClass("monospace");
    pop.setChild(label.as(gtk.Widget));
    pop.as(gtk.Widget).setParent(doc.focused.as(gtk.Widget));
    doc.focused.as(gobject.Object).setData(hover_key, pop);
    var it: gtk.TextIter = undefined;
    doc.buffer.getIterAtMark(&it, doc.buffer.getInsert());
    var r: gdk.Rectangle = undefined;
    doc.focused.getIterLocation(&it, &r);
    var wx: c_int = 0;
    var wy: c_int = 0;
    doc.focused.bufferToWindowCoords(.widget, r.f_x, r.f_y, &wx, &wy);
    r.f_x = wx;
    r.f_y = wy;
    pop.setPointingTo(&r);
    _ = gtk.Popover.signals.closed.connect(pop, *gtk.Popover, &onPopoverClosed, pop, .{});
    pop.popup();
}

/// The hover popover of a text view is remembered on the view under this key, so that closing the tab can remove it
/// (GTK warns about a text view finalized with children).
const hover_key = "dkde-hover";

/// Removes the hover popover of the tab, if one is showing. Called before the tab's page is removed.
pub fn dropHover(doc: *Doc) void {
    const view = doc.focused.as(gobject.Object);
    const p = view.getData(hover_key) orelse return;
    view.setData(hover_key, null);
    const pop: *gtk.Popover = @ptrCast(@alignCast(p));
    pop.as(gtk.Widget).unparent();
}

fn onPopoverClosed(_: *gtk.Popover, pop: *gtk.Popover) callconv(.c) void {
    const w = pop.as(gtk.Widget);
    const parent = w.getParent() orelse return;
    // Only if it is still the remembered one (a newer popover may have replaced it).
    if (parent.as(gobject.Object).getData(hover_key) == @as(?*anyopaque, pop)) parent.as(gobject.Object).setData(hover_key, null);
    w.unparent();
}
