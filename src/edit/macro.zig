// SPDX-License-Identifier: GPL-2.0-or-later
//! Macros: a recording of what was typed and which commands were used, replayed on demand. The recording is a list
//! of steps; typed characters in a row are kept as one text step. Plain data and functions: the editor turns a
//! step into an edit.

const std = @import("std");

pub const Key = enum { newline, tab, backspace, delete, left, right, up, down, home, end };

pub const Step = union(enum) {
    /// Typed or pasted text.
    text: []u8,
    key: Key,
    /// An editor command by its action name (e.g. "upper", "dup-line").
    command: []u8,
};

pub const Recording = struct {
    gpa: std.mem.Allocator,
    steps: std.ArrayList(Step) = .empty,

    pub const max_steps = 10_000;

    pub fn init(gpa: std.mem.Allocator) Recording {
        return .{ .gpa = gpa };
    }

    pub fn clear(self: *Recording) void {
        for (self.steps.items) |s| switch (s) {
            .text => |t| self.gpa.free(t),
            .command => |c| self.gpa.free(c),
            .key => {},
        };
        self.steps.clearRetainingCapacity();
    }

    pub fn deinit(self: *Recording) void {
        self.clear();
        self.steps.deinit(self.gpa);
    }

    pub fn addText(self: *Recording, text: []const u8) !void {
        if (text.len == 0) return;
        if (self.steps.items.len > 0) switch (self.steps.items[self.steps.items.len - 1]) {
            .text => |*t| {
                const grown = try self.gpa.realloc(t.*, t.len + text.len);
                @memcpy(grown[t.len..], text);
                t.* = grown;
                return;
            },
            else => {},
        };
        if (self.steps.items.len >= max_steps) return error.TooLong;
        const copy = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(copy);
        try self.steps.append(self.gpa, .{ .text = copy });
    }

    pub fn addKey(self: *Recording, k: Key) !void {
        if (self.steps.items.len >= max_steps) return error.TooLong;
        try self.steps.append(self.gpa, .{ .key = k });
    }

    pub fn addCommand(self: *Recording, name: []const u8) !void {
        if (self.steps.items.len >= max_steps) return error.TooLong;
        const copy = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(copy);
        try self.steps.append(self.gpa, .{ .command = copy });
    }

    /// A Backspace right after typed text takes the last character back out of it, so a corrected typo is not
    /// replayed as a typo. Returns whether it did.
    pub fn backspaceIntoText(self: *Recording) bool {
        if (self.steps.items.len == 0) return false;
        switch (self.steps.items[self.steps.items.len - 1]) {
            .text => |*t| {
                if (t.len == 0) return false;
                var n = t.len - 1;
                while (n > 0 and t.*[n] & 0xC0 == 0x80) n -= 1;
                if (n == 0) {
                    self.gpa.free(t.*);
                    _ = self.steps.pop();
                } else if (self.gpa.realloc(t.*, n)) |shorter| {
                    t.* = shorter;
                } else |_| {
                    // A slice shorter than its allocation must never be stored (the free would be sized wrong):
                    // copy, or leave the text alone and say nothing was taken back.
                    const copy = self.gpa.dupe(u8, t.*[0..n]) catch return false;
                    self.gpa.free(t.*);
                    t.* = copy;
                }
                return true;
            },
            else => return false,
        }
    }
};

/// Commands that must not be recorded (they would start a dialog, or the macro itself).
pub fn recordable(name: []const u8) bool {
    const refused = [_][]const u8{
        "macro-record", "macro-play", "macro-play-many",  "open",       "save",   "save-as", "save-all", "close",   "close-tab", "new",
        "reload",       "print",      "reopen-tab",       "palette",    "symbols", "grep",    "font",     "compare", "compare-tab",
    };
    for (refused) |r| if (std.mem.eql(u8, r, name)) return false;
    return true;
}

test "typed text in a row is one step; keys and commands break it" {
    const a = std.testing.allocator;
    var r = Recording.init(a);
    defer r.deinit();
    try r.addText("he");
    try r.addText("llo");
    try r.addKey(.newline);
    try r.addText("é");
    try r.addCommand("upper");
    try std.testing.expectEqual(@as(usize, 4), r.steps.items.len);
    try std.testing.expectEqualStrings("hello", r.steps.items[0].text);
    try std.testing.expect(r.backspaceIntoText() == false);
    try r.addText("xy");
    try std.testing.expect(r.backspaceIntoText()); // "x" is left
    try std.testing.expect(r.backspaceIntoText()); // and the text step is gone
    try std.testing.expect(r.backspaceIntoText() == false); // the last step is a command now
}

test "backspace takes a character, even a long one, back out" {
    const a = std.testing.allocator;
    var r = Recording.init(a);
    defer r.deinit();
    try r.addText("a€");
    try std.testing.expect(r.backspaceIntoText());
    try std.testing.expectEqualStrings("a", r.steps.items[0].text);
    try std.testing.expect(r.backspaceIntoText());
    try std.testing.expectEqual(@as(usize, 0), r.steps.items.len);
}

test "a recording is bounded and some commands are not recorded" {
    const a = std.testing.allocator;
    var r = Recording.init(a);
    defer r.deinit();
    var i: usize = 0;
    while (i < Recording.max_steps) : (i += 1) try r.addKey(.left);
    try std.testing.expectError(error.TooLong, r.addKey(.left));
    try std.testing.expect(recordable("upper"));
    try std.testing.expect(!recordable("save"));
}

/// Whether a round of "play to the end of the file" got on: less text is left after the cursor.
pub fn nearerEnd(left_before: i64, left_after: i64) bool {
    return left_after < left_before;
}

test "playing to the end goes on only while less is left after the cursor" {
    try std.testing.expect(nearerEnd(40, 30)); // moved on, or deleted ahead
    try std.testing.expect(!nearerEnd(40, 40)); // only typed, or did not move
    try std.testing.expect(!nearerEnd(40, 41));
}
