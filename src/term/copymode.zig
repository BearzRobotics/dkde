// SPDX-License-Identifier: GPL-2.0-or-later
//! The keyboard's copy mode: a cursor that the keys move over the screen (and the history, by scrolling), `v` to start
//! a selection, `y` or Enter to copy it. It works on the terminal alone: where the copied text goes, and what is
//! repainted, are the view's business. The letters are the ones the keys type (vim's), whatever the layout.

const std = @import("std");
const vt = @import("ghostty-vt");

/// What a key in copy mode means.
pub const Key = enum { leave, copy, up, down, left, right, page_up, page_down, home, end, top, bottom, word_forward, word_back, mark, mark_lines };

/// What a key in copy mode came to. On `copy` take the text first; then, as on `leave`, call `end`.
pub const Outcome = enum { stay, copy, leave };

// GDK's key values (the X11 keysyms), spelled out so that this file needs no toolkit.
const key_escape = 0xff1b;
const key_return = 0xff0d;
const key_kp_enter = 0xff8d;
const key_home = 0xff50;
const key_left = 0xff51;
const key_up = 0xff52;
const key_right = 0xff53;
const key_down = 0xff54;
const key_page_up = 0xff55;
const key_page_down = 0xff56;
const key_end = 0xff57;
const key_space = 0x20;

/// The meaning of a key, by the value of the key as typed (`V` and `G` are the capital letters).
pub fn keyOf(keyval: u32) ?Key {
    return switch (keyval) {
        key_escape, 'q' => .leave,
        key_return, key_kp_enter, 'y' => .copy,
        key_up, 'k' => .up,
        key_down, 'j' => .down,
        key_left, 'h' => .left,
        key_right, 'l' => .right,
        key_page_up => .page_up,
        key_page_down => .page_down,
        key_home, '0' => .home,
        key_end, '$' => .end,
        'g' => .top,
        'G' => .bottom,
        'w' => .word_forward,
        'b' => .word_back,
        'v', key_space => .mark,
        'V' => .mark_lines,
        else => null,
    };
}

/// Where a selection started: a pin the terminal keeps pointing at the same text while output and scrolling move it.
const Anchor = struct {
    key: @FieldType(vt.Terminal, "screens").Key,
    /// Changes if the screen is destroyed, taking its pins with it.
    generation: usize,
    pin: *vt.Pin,
};

pub const CopyMode = struct {
    active: bool = false,
    /// The cursor, in the visible cells.
    x: u16 = 0,
    y: u16 = 0,
    marked: bool = false,
    lines: bool = false,
    anchor: ?Anchor = null,

    fn pinAt(term: *vt.Terminal, x: u16, y: u16) ?vt.Pin {
        return term.screens.active.pages.pin(.{ .viewport = .{ .x = x, .y = y } });
    }

    /// Enters copy mode at the program's own cursor, if that is in view, else at the bottom.
    pub fn start(self: *CopyMode, term: *vt.Terminal, cursor: ?struct { x: usize, y: usize }) void {
        self.active = true;
        self.marked = false;
        self.lines = false;
        term.screens.active.clearSelection();
        self.dropAnchor(term);
        if (cursor) |pos| {
            self.x = @intCast(@min(pos.x, term.cols - 1));
            self.y = @intCast(@min(pos.y, term.rows - 1));
        } else {
            self.x = 0;
            self.y = @intCast(term.rows - 1);
        }
    }

    /// Leaves copy mode and takes its highlight away.
    pub fn end(self: *CopyMode, term: *vt.Terminal) void {
        if (self.active) term.screens.active.clearSelection();
        self.dropAnchor(term);
        self.active = false;
        self.marked = false;
    }

    /// The character at a cell, or a space.
    fn char(term: *vt.Terminal, x: u16, y: u16) u21 {
        var pin = pinAt(term, x, y) orelse return ' ';
        // The second half of a wide character belongs to its word.
        if (x > 0 and pin.rowAndCell().cell.wide == .spacer_tail) pin = pinAt(term, x - 1, y) orelse return ' ';
        const cp = pin.rowAndCell().cell.codepoint();
        return if (cp == 0) ' ' else cp;
    }

    fn update(self: *CopyMode, term: *vt.Terminal) void {
        const screen = term.screens.active;
        if (!self.marked) return screen.clearSelection();
        const here = pinAt(term, self.x, self.y) orelse return;
        var anchor = self.anchorPin(term) orelse return screen.clearSelection();
        var last = here;
        if (self.lines) {
            if (anchor.before(last)) {
                anchor.x = 0;
                last.x = @intCast(term.cols - 1);
            } else {
                anchor.x = @intCast(term.cols - 1);
                last.x = 0;
            }
        }
        screen.select(vt.Selection.init(anchor, last, false)) catch return;
    }

    /// Moves the cursor by a row, scrolling the history when it is at the edge of the screen.
    fn row(self: *CopyMode, term: *vt.Terminal, delta: i32) void {
        if (delta < 0) {
            if (self.y > 0) self.y -= 1 else term.scrollViewport(.{ .delta = -1 });
        } else {
            if (self.y + 1 < term.rows) self.y += 1 else term.scrollViewport(.{ .delta = 1 });
        }
    }

    /// A key in copy mode.
    pub fn key(self: *CopyMode, term: *vt.Terminal, k: Key) Outcome {
        const cols: u16 = @intCast(term.cols);
        switch (k) {
            .leave => return .leave,
            .copy => return .copy,
            .up => self.row(term, -1),
            .down => self.row(term, 1),
            .left => self.x -|= 1,
            .right => self.x = @min(self.x + 1, cols - 1),
            .page_up => term.scrollViewport(.{ .delta = -@as(isize, @intCast(term.rows)) + 1 }),
            .page_down => term.scrollViewport(.{ .delta = @as(isize, @intCast(term.rows)) - 1 }),
            .top => {
                term.scrollViewport(.top);
                self.y = 0;
            },
            .bottom => {
                term.scrollViewport(.bottom);
                self.y = @intCast(term.rows - 1);
            },
            .home => self.x = 0,
            .end => { // the end of the text on the row
                var x: u16 = cols - 1;
                while (x > 0 and char(term, x, self.y) == ' ') x -= 1;
                self.x = x;
            },
            .word_forward => self.wordForward(term),
            .word_back => self.wordBack(term),
            .mark, .mark_lines => {
                if (k == .mark_lines) {
                    self.lines = true;
                    self.marked = true;
                    if (pinAt(term, self.x, self.y)) |pin| self.setAnchor(term, pin);
                } else if (self.marked and !self.lines) {
                    self.marked = false;
                    self.dropAnchor(term);
                } else {
                    self.lines = false;
                    self.marked = true;
                    if (pinAt(term, self.x, self.y)) |pin| self.setAnchor(term, pin);
                }
            },
        }
        self.update(term);
        return .stay;
    }

    fn wordForward(self: *CopyMode, term: *vt.Terminal) void {
        const cols: u16 = @intCast(term.cols);
        // Past the rest of this word, then the blanks, onto the next word (the next row at the end).
        var x = self.x;
        var y = self.y;
        var guard: u32 = 0;
        var in_word = char(term, x, y) != ' ';
        while (guard < @as(u32, cols) * 2) : (guard += 1) {
            if (x + 1 >= cols) {
                if (y + 1 >= term.rows) break;
                x = 0;
                y += 1;
                in_word = false;
                if (char(term, x, y) != ' ') break;
                continue;
            }
            x += 1;
            const word = char(term, x, y) != ' ';
            if (in_word and !word) in_word = false else if (!in_word and word) break;
        }
        self.x = x;
        self.y = y;
    }

    fn wordBack(self: *CopyMode, term: *vt.Terminal) void {
        const cols: u16 = @intCast(term.cols);
        var x = self.x;
        var y = self.y;
        var guard: u32 = 0;
        // Step back over blanks, then to the start of that word.
        var seen_word = false;
        while (guard < @as(u32, cols) * 2) : (guard += 1) {
            if (x == 0) {
                if (seen_word or y == 0) break;
                y -= 1;
                x = cols - 1;
            } else x -= 1;
            const word = char(term, x, y) != ' ';
            if (word) seen_word = true else if (seen_word) {
                x += 1;
                break;
            }
        }
        self.x = x;
        self.y = y;
    }

    fn setAnchor(self: *CopyMode, term: *vt.Terminal, at: vt.Pin) void {
        self.dropAnchor(term);
        const screens = &term.screens;
        const pin = screens.active.pages.trackPin(at) catch return;
        self.anchor = .{ .key = screens.active_key, .generation = screens.generation(screens.active_key), .pin = pin };
    }

    pub fn dropAnchor(self: *CopyMode, term: *vt.Terminal) void {
        const anchor = self.anchor orelse return;
        self.anchor = null;
        const screens = &term.screens;
        if (screens.generation(anchor.key) != anchor.generation) return;
        if (screens.get(anchor.key)) |screen| screen.pages.untrackPin(anchor.pin);
    }

    /// The anchor's pin, if it still marks text on the screen being shown.
    pub fn anchorPin(self: *const CopyMode, term: *const vt.Terminal) ?vt.Pin {
        const anchor = self.anchor orelse return null;
        const screens = &term.screens;
        if (screens.active_key != anchor.key or screens.generation(anchor.key) != anchor.generation) return null;
        // The text it marked has left the scrollback.
        if (anchor.pin.garbage) return null;
        return anchor.pin.*;
    }
};

test "keys mean what vim's do, and the arrows work too" {
    try std.testing.expectEqual(Key.left, keyOf('h').?);
    try std.testing.expectEqual(Key.left, keyOf(key_left).?);
    try std.testing.expectEqual(Key.mark_lines, keyOf('V').?);
    try std.testing.expectEqual(Key.bottom, keyOf('G').?);
    try std.testing.expectEqual(Key.copy, keyOf(key_return).?);
    try std.testing.expectEqual(Key.leave, keyOf(key_escape).?);
    try std.testing.expect(keyOf('z') == null);
}

fn feed(term: *vt.Terminal, text: []const u8) void {
    var stream = term.vtStream();
    defer stream.deinit();
    stream.nextSlice(text);
}

fn selected(a: std.mem.Allocator, term: *vt.Terminal) !?[:0]const u8 {
    const screen = term.screens.active;
    const sel = screen.selection orelse return null;
    return try screen.selectionString(a, .{ .sel = sel });
}

test "words are selected with the keyboard and copied" {
    const a = std.testing.allocator;
    var term: vt.Terminal = try .init(std.testing.io, a, .{ .cols = 30, .rows = 3 });
    defer term.deinit(a);
    feed(&term, "alpha beta gamma");
    var mode: CopyMode = .{};
    defer mode.end(&term);
    mode.start(&term, .{ .x = 0, .y = 0 });
    try std.testing.expect(mode.active);
    // Mark at the start of "alpha", go to "beta" and its last letter.
    try std.testing.expectEqual(Outcome.stay, mode.key(&term, .mark));
    try std.testing.expectEqual(Outcome.stay, mode.key(&term, .word_forward));
    try std.testing.expectEqual(@as(u16, 6), mode.x);
    for (0..3) |_| _ = mode.key(&term, .right);
    const text = (try selected(a, &term)).?;
    defer a.free(text);
    try std.testing.expectEqualStrings("alpha beta", text);
    try std.testing.expectEqual(Outcome.copy, mode.key(&term, .copy));
    // Back a word, and the mark again takes it away.
    _ = mode.key(&term, .word_back);
    try std.testing.expectEqual(@as(u16, 6), mode.x);
    _ = mode.key(&term, .mark);
    try std.testing.expect(term.screens.active.selection == null);
}

test "V takes whole lines and the cursor stays on the screen" {
    const a = std.testing.allocator;
    var term: vt.Terminal = try .init(std.testing.io, a, .{ .cols = 12, .rows = 3 });
    defer term.deinit(a);
    feed(&term, "one\r\ntwo\r\nthree");
    var mode: CopyMode = .{};
    defer mode.end(&term);
    mode.start(&term, null);
    try std.testing.expectEqual(@as(u16, 2), mode.y);
    _ = mode.key(&term, .up);
    _ = mode.key(&term, .mark_lines);
    _ = mode.key(&term, .up);
    const text = (try selected(a, &term)).?;
    defer a.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "one"));
    try std.testing.expect(std.mem.indexOf(u8, text, "two") != null);
    // Left and up stop at the edges; the end of the row is the end of its text.
    mode.end(&term);
    mode.start(&term, .{ .x = 0, .y = 0 });
    _ = mode.key(&term, .left);
    try std.testing.expectEqual(@as(u16, 0), mode.x);
    _ = mode.key(&term, .end);
    try std.testing.expectEqual(@as(u16, 2), mode.x);
    try std.testing.expectEqual(Outcome.leave, mode.key(&term, .leave));
}
