// SPDX-License-Identifier: GPL-2.0-or-later
//! Recording and playing a macro. While recording, the keys typed in the text and the menu commands are noted
//! (macro.zig); playing repeats them as one undoable step.

const std = @import("std");
const gdk = @import("gdk4");
const glib = @import("glib2");
const gtk = @import("gtk4");
const common = @import("common");

const macro = @import("macro.zig");
const Editor = @import("editor.zig").Editor;
const Doc = @import("doc.zig").Doc;

const tr = common.tr;

pub fn toggleRecording(self: *Editor) void {
    if (self.recording) {
        self.recording = false;
        common.menubar.setChecked(self.window, "macro-record", false);
        var buf: [96]u8 = undefined;
        self.flash(std.fmt.bufPrintSentinel(&buf, "Macro recorded: {d} steps. Play it with Ctrl+Alt+P.", .{self.macro.steps.items.len}, 0) catch "");
        return;
    }
    self.macro.clear();
    self.recording = true;
    common.menubar.setChecked(self.window, "macro-record", true);
    self.flash(tr("Recording a macro… Ctrl+Alt+R stops."));
}

/// A key typed in the text while recording (called before the text view sees it).
pub fn noteKey(self: *Editor, keyval: c_uint, state: gdk.ModifierType) void {
    if (!self.recording) return;
    if (state.control_mask or state.alt_mask) return;
    const plain = !state.shift_mask;
    const add = struct {
        fn key(ed: *Editor, k: macro.Key) void {
            ed.macro.addKey(k) catch ed.stopRecordingFull();
        }
    };
    switch (keyval) {
        gdk.KEY_Return, gdk.KEY_KP_Enter => add.key(self, .newline),
        gdk.KEY_Tab => add.key(self, .tab),
        gdk.KEY_BackSpace => {
            if (!self.macro.backspaceIntoText()) add.key(self, .backspace);
        },
        gdk.KEY_Delete, gdk.KEY_KP_Delete => add.key(self, .delete),
        gdk.KEY_Left => if (plain) add.key(self, .left),
        gdk.KEY_Right => if (plain) add.key(self, .right),
        gdk.KEY_Up => if (plain) add.key(self, .up),
        gdk.KEY_Down => if (plain) add.key(self, .down),
        gdk.KEY_Home => if (plain) add.key(self, .home),
        gdk.KEY_End => if (plain) add.key(self, .end),
        else => {
            const ch = gdk.keyvalToUnicode(keyval);
            if (ch < 0x20 or ch == 0x7f) return;
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(ch), &b) catch return;
            self.macro.addText(b[0..n]) catch self.stopRecordingFull();
        },
    }
}

pub fn noteCommand(self: *Editor, action: []const u8) void {
    if (!self.recording or !macro.recordable(action)) return;
    self.macro.addCommand(action) catch self.stopRecordingFull();
}

fn insertText(doc: *Doc, s: []const u8) void {
    _ = doc.buffer.deleteSelection(1, 1);
    doc.buffer.insertAtCursor(@ptrCast(s.ptr), @intCast(s.len));
}

fn step(self: *Editor, doc: *Doc, s: macro.Step) void {
    const buffer = doc.buffer;
    switch (s) {
        .text => |t| insertText(doc, t),
        .command => |c| self.perform(c),
        .key => |k| {
            var it: gtk.TextIter = undefined;
            buffer.getIterAtMark(&it, buffer.getInsert());
            switch (k) {
                .newline => {
                    // The indentation of the line it leaves, as auto-indent does.
                    var ls = it;
                    _ = ls.setLineOffset(0);
                    var ind_end = ls;
                    while (ind_end.compare(&it) < 0 and (ind_end.getChar() == ' ' or ind_end.getChar() == '\t')) _ = ind_end.forwardChar();
                    const indent = if (self.opts.auto_indent) buffer.getText(&ls, &ind_end, 0) else null;
                    defer if (indent) |i| glib.free(i);
                    insertText(doc, "\n");
                    if (indent) |i| insertText(doc, std.mem.span(i));
                },
                .tab => {
                    if (self.opts.spaces) {
                        insertText(doc, "                "[0..@min(16, self.opts.tab_width)]);
                    } else insertText(doc, "\t");
                },
                .backspace => {
                    if (buffer.deleteSelection(1, 1) == 0) _ = buffer.backspace(&it, 1, 1);
                },
                .delete => {
                    if (buffer.deleteSelection(1, 1) == 0) {
                        var next = it;
                        if (next.forwardChar() != 0) buffer.delete(&it, &next);
                    }
                },
                .left => {
                    _ = it.backwardChar();
                    buffer.placeCursor(&it);
                },
                .right => {
                    _ = it.forwardChar();
                    buffer.placeCursor(&it);
                },
                .up, .down => {
                    const col = it.getLineOffset();
                    const line = it.getLine() + @as(c_int, if (k == .up) -1 else 1);
                    if (line < 0 or line >= buffer.getLineCount()) return;
                    _ = buffer.getIterAtLine(&it, line);
                    if (it.endsLine() == 0) _ = it.forwardToLineEnd();
                    if (it.getLineOffset() > col) _ = buffer.getIterAtLineOffset(&it, line, col);
                    buffer.placeCursor(&it);
                },
                .home => {
                    _ = it.setLineOffset(0);
                    buffer.placeCursor(&it);
                },
                .end => {
                    if (it.endsLine() == 0) _ = it.forwardToLineEnd();
                    buffer.placeCursor(&it);
                },
            }
        },
    }
}

fn cursorOffset(doc: *Doc) c_int {
    var it: gtk.TextIter = undefined;
    doc.buffer.getIterAtMark(&it, doc.buffer.getInsert());
    return it.getOffset();
}

/// Plays the macro `times` times; `to_end` repeats until the cursor reaches the end of the text or stops moving.
pub fn play(self: *Editor, times: usize, to_end: bool) void {
    if (self.recording) toggleRecording(self);
    if (self.macro.steps.items.len == 0) return self.flash(tr("No macro recorded. Ctrl+Alt+R records one."));
    const doc = self.cur;
    self.playing = true;
    defer self.playing = false;
    doc.buffer.beginUserAction();
    defer doc.buffer.endUserAction();
    const limit: usize = if (to_end) 100_000 else times;
    var n: usize = 0;
    while (n < limit) : (n += 1) {
        const before_off = cursorOffset(doc);
        const before_chars = doc.buffer.getCharCount();
        for (self.macro.steps.items) |s| step(self, doc, s);
        if (to_end) {
            var end: gtk.TextIter = undefined;
            doc.buffer.getEndIter(&end);
            var cur: gtk.TextIter = undefined;
            doc.buffer.getIterAtMark(&cur, doc.buffer.getInsert());
            if (cur.compare(&end) >= 0) break;
            // No nearer to the end than before (a macro that only types, or goes nowhere): stop rather
            // than loop for ever.
            if (!macro.nearerEnd(before_chars - before_off, doc.buffer.getCharCount() - cursorOffset(doc))) break;
        }
    }
}
