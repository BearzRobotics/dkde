// SPDX-License-Identifier: GPL-2.0-or-later
//! Reads what a terminal sends (the kitty keyboard protocol, SGR mouse reports,
//! focus reports, and plain bytes from a terminal that has none of those) and
//! turns it into events. No Wayland here: this file is pure, so it is tested
//! without a display.

const std = @import("std");

pub const Mods = struct {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    caps: bool = false,
    num: bool = false,

    /// The kitty modifier field is 1 plus a bit set.
    fn fromKitty(field: u32) Mods {
        const bits = if (field > 0) field - 1 else 0;
        return .{
            .shift = bits & 1 != 0,
            .alt = bits & 2 != 0,
            .ctrl = bits & 4 != 0,
            .super = bits & 8 != 0,
            .caps = bits & 64 != 0,
            .num = bits & 128 != 0,
        };
    }

    /// The xkb mask of the keys held, for `zwp_virtual_keyboard_v1.modifiers`.
    pub fn depressed(self: Mods) u32 {
        return (if (self.shift) @as(u32, 1) else 0) | (if (self.ctrl) @as(u32, 4) else 0) | (if (self.alt) @as(u32, 8) else 0) | (if (self.super) @as(u32, 64) else 0);
    }

    pub fn locked(self: Mods) u32 {
        return (if (self.caps) @as(u32, 2) else 0) | (if (self.num) @as(u32, 16) else 0);
    }
};

pub const KeyState = enum { press, repeat, release };

pub const Event = union(enum) {
    /// A Linux input event code.
    key: struct { code: u32, state: KeyState, mods: Mods },
    /// Cell coordinates, 1-based as the terminal reports them.
    pointer: struct { col: u32, row: u32 },
    button: struct { code: u32, down: bool },
    /// Wheel steps: negative is up.
    scroll: struct { steps: i32, horizontal: bool },
    focus: bool,
};

/// Linux event code of the key that types `cp` without Shift on a US keyboard, or null.
pub fn codeForCodepoint(cp: u32) ?u32 {
    return switch (cp) {
        'a' => 30, 'b' => 48, 'c' => 46, 'd' => 32, 'e' => 18, 'f' => 33, 'g' => 34, 'h' => 35,
        'i' => 23, 'j' => 36, 'k' => 37, 'l' => 38, 'm' => 50, 'n' => 49, 'o' => 24, 'p' => 25,
        'q' => 16, 'r' => 19, 's' => 31, 't' => 20, 'u' => 22, 'v' => 47, 'w' => 17, 'x' => 45,
        'y' => 21, 'z' => 44,
        '1'...'9' => cp - '1' + 2,
        '0' => 11,
        '-' => 12, '=' => 13, '[' => 26, ']' => 27, ';' => 39, '\'' => 40, '`' => 41, '\\' => 43,
        ',' => 51, '.' => 52, '/' => 53, ' ' => 57,
        27 => 1, 13 => 28, 9 => 15, 127 => 14,
        // Kitty's codes for the modifier keys themselves, which arrive when every key is reported.
        57441 => 42, 57442 => 29, 57443 => 56, 57444 => 125,
        57447 => 54, 57448 => 97, 57449 => 100, 57450 => 126,
        57358 => 58, // Caps Lock
        else => null,
    };
}

/// A character a terminal without the kitty protocol sends for a key, with Shift when needed.
fn plainByte(b: u8) ?struct { code: u32, shift: bool, ctrl: bool } {
    if (b >= 'a' and b <= 'z') return .{ .code = codeForCodepoint(b).?, .shift = false, .ctrl = false };
    if (b >= 'A' and b <= 'Z') return .{ .code = codeForCodepoint(b + 32).?, .shift = true, .ctrl = false };
    if (b >= 1 and b <= 26 and b != 9 and b != 13) return .{ .code = codeForCodepoint(b + 96).?, .shift = false, .ctrl = true };
    if (codeForCodepoint(b)) |c| return .{ .code = c, .shift = false, .ctrl = false };
    // Each shifted symbol sits at the same index as the key it is typed on.
    const shifted = "!@#$%^&*()_+{}:\"~|<>?";
    const unshifted = "1234567890-=[];'`\\,./";
    if (std.mem.indexOfScalar(u8, shifted, b)) |i| return .{ .code = codeForCodepoint(unshifted[i]).?, .shift = true, .ctrl = false };
    return null;
}

fn functionalCode(final: u8, number: u32) ?u32 {
    return switch (final) {
        'A' => 103,
        'B' => 108,
        'C' => 106,
        'D' => 105,
        'H' => 102,
        'F' => 107,
        'P' => 59,
        'Q' => 60,
        'S' => 62,
        '~' => switch (number) {
            2 => 110,
            3 => 111,
            5 => 104,
            6 => 109,
            13 => 61,
            15 => 63,
            17 => 64,
            18 => 65,
            19 => 66,
            20 => 67,
            21 => 68,
            23 => 87,
            24 => 88,
            else => null,
        },
        else => null,
    };
}

pub const Parser = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,
    /// Set when a sequence outgrew `buf`: its remaining bytes are dropped up to its final byte, not typed.
    skipping: bool = false,
    /// Mods of the plain-byte fallback are released again after each tap.
    pub const max_events = 8;

    /// Feeds bytes; calls `sink(ctx, event)` for each event found.
    pub fn feed(self: *Parser, bytes: []const u8, ctx: anytype, comptime sink: anytype) void {
        for (bytes) |b| self.byte(b, ctx, sink);
    }

    /// A lone Escape that nothing followed is the Escape key. A half sequence (cut by the terminal) is dropped
    /// after the same pause, or the next letter typed would be taken for its end.
    pub fn flushEscape(self: *Parser, ctx: anytype, comptime sink: anytype) void {
        if (self.len == 1 and self.buf[0] == 27) {
            self.len = 0;
            tap(1, .{}, ctx, sink);
        } else {
            self.len = 0;
            self.skipping = false;
        }
    }

    pub fn pending(self: *const Parser) bool {
        return self.len > 0;
    }

    fn tap(code: u32, mods: Mods, ctx: anytype, comptime sink: anytype) void {
        sink(ctx, Event{ .key = .{ .code = code, .state = .press, .mods = mods } });
        // Plain bytes say nothing of a key being let go: no modifier stays held (R3-TRM-009).
        sink(ctx, Event{ .key = .{ .code = code, .state = .release, .mods = .{} } });
    }

    fn byte(self: *Parser, b: u8, ctx: anytype, comptime sink: anytype) void {
        if (self.skipping) {
            if (b >= 0x40 and b <= 0x7e) self.skipping = false;
            return;
        }
        if (self.len == 0) {
            if (b == 27) {
                self.buf[0] = 27;
                self.len = 1;
                return;
            }
            // UTF-8 text from a terminal without the kitty protocol is not turned into keys.
            if (b >= 0x80) return;
            if (plainByte(b)) |k| {
                tap(k.code, .{ .shift = k.shift, .ctrl = k.ctrl }, ctx, sink);
            }
            return;
        }
        if (self.len == 1) {
            if (b == '[') {
                self.buf[1] = '[';
                self.len = 2;
                return;
            }
            // Alt+key from a plain terminal: ESC then the key.
            self.len = 0;
            if (plainByte(b)) |k| tap(k.code, .{ .shift = k.shift, .ctrl = k.ctrl, .alt = true }, ctx, sink);
            return;
        }
        if (self.len >= self.buf.len) {
            self.len = 0;
            self.skipping = !(b >= 0x40 and b <= 0x7e);
            return;
        }
        self.buf[self.len] = b;
        self.len += 1;
        // A CSI sequence ends with a byte from 0x40 to 0x7e.
        if (b >= 0x40 and b <= 0x7e) {
            const seq = self.buf[2..self.len];
            self.len = 0;
            csi(seq, ctx, sink);
        }
    }

    fn csi(seq: []const u8, ctx: anytype, comptime sink: anytype) void {
        const final = seq[seq.len - 1];
        const params = seq[0 .. seq.len - 1];
        if (final == 'I' and params.len == 0) return sink(ctx, Event{ .focus = true });
        if (final == 'O' and params.len == 0) return sink(ctx, Event{ .focus = false });
        if (params.len > 0 and params[0] == '<' and (final == 'M' or final == 'm')) return mouse(params[1..], final == 'M', ctx, sink);
        if (params.len > 0 and (params[0] < '0' or params[0] > '9') and params[0] != ';') return;

        // number[:alternates] ; modifiers[:event] ; text
        var field: [3][2]u32 = .{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } };
        var have: [3][2]bool = .{ .{ false, false }, .{ false, false }, .{ false, false } };
        var f: usize = 0;
        var sub: usize = 0;
        for (params) |ch| {
            if (ch == ';') {
                f += 1;
                sub = 0;
                if (f >= field.len) return;
            } else if (ch == ':') {
                sub += 1;
                if (sub >= 2) {
                    // Further alternates are not needed.
                    sub = 1;
                }
            } else if (ch >= '0' and ch <= '9') {
                field[f][sub] = field[f][sub] *| 10 +| (ch - '0');
                have[f][sub] = true;
            } else return;
        }
        const number = field[0][0];
        const mods = Mods.fromKitty(if (have[1][0]) field[1][0] else 1);
        const state: KeyState = switch (if (have[1][1]) field[1][1] else 1) {
            2 => .repeat,
            3 => .release,
            else => .press,
        };
        const code: ?u32 = if (final == 'u') codeForCodepoint(number) else functionalCode(final, if (have[0][0]) number else 1);
        if (code) |c| sink(ctx, Event{ .key = .{ .code = c, .state = state, .mods = mods } });
    }

    fn mouse(params: []const u8, down: bool, ctx: anytype, comptime sink: anytype) void {
        var vals: [3]u32 = .{ 0, 0, 0 };
        var i: usize = 0;
        for (params) |ch| {
            if (ch == ';') {
                i += 1;
                if (i >= 3) return;
            } else if (ch >= '0' and ch <= '9') {
                vals[i] = vals[i] *| 10 +| (ch - '0');
            } else return;
        }
        const b = vals[0];
        sink(ctx, Event{ .pointer = .{ .col = @max(vals[1], 1), .row = @max(vals[2], 1) } });
        if (b & 32 != 0) return; // motion only
        if (b & 64 != 0) {
            if (!down) return;
            const steps: i32 = if (b & 1 == 0) -1 else 1;
            return sink(ctx, Event{ .scroll = .{ .steps = steps, .horizontal = b & 2 != 0 } });
        }
        const code: u32 = switch (b & 3) {
            0 => 0x110, // BTN_LEFT
            1 => 0x112, // BTN_MIDDLE
            2 => 0x111, // BTN_RIGHT
            else => return,
        };
        sink(ctx, Event{ .button = .{ .code = code, .down = down } });
    }
};

const Collect = struct {
    events: [16]Event = undefined,
    n: usize = 0,
    fn add(self: *Collect, e: Event) void {
        if (self.n < self.events.len) {
            self.events[self.n] = e;
            self.n += 1;
        }
    }
};

test "kitty key events carry the code, the modifiers and press or release" {
    var p: Parser = .{};
    var got: Collect = .{};
    p.feed("\x1b[97;5u\x1b[97;5:3u", &got, Collect.add);
    try std.testing.expectEqual(@as(usize, 2), got.n);
    try std.testing.expectEqual(@as(u32, 30), got.events[0].key.code);
    try std.testing.expect(got.events[0].key.mods.ctrl and !got.events[0].key.mods.shift);
    try std.testing.expectEqual(KeyState.press, got.events[0].key.state);
    try std.testing.expectEqual(KeyState.release, got.events[1].key.state);
}

test "arrows, Delete and F5 with modifiers" {
    var p: Parser = .{};
    var got: Collect = .{};
    p.feed("\x1b[1;2A\x1b[3~\x1b[15;3~", &got, Collect.add);
    try std.testing.expectEqual(@as(u32, 103), got.events[0].key.code);
    try std.testing.expect(got.events[0].key.mods.shift);
    try std.testing.expectEqual(@as(u32, 111), got.events[1].key.code);
    try std.testing.expectEqual(@as(u32, 63), got.events[2].key.code);
    try std.testing.expect(got.events[2].key.mods.alt);
}

test "SGR mouse: motion, buttons and the wheel" {
    var p: Parser = .{};
    var got: Collect = .{};
    p.feed("\x1b[<35;10;5M\x1b[<0;10;5M\x1b[<0;10;5m\x1b[<64;3;4M\x1b[<65;3;4M\x1b[<2;1;1M", &got, Collect.add);
    // motion (pointer only), then pointer+down, pointer+up, pointer+scroll, pointer+scroll, pointer+right
    try std.testing.expectEqual(@as(u32, 10), got.events[0].pointer.col);
    try std.testing.expect(got.events[2].button.down and got.events[2].button.code == 0x110);
    try std.testing.expect(!got.events[4].button.down);
    try std.testing.expectEqual(@as(i32, -1), got.events[6].scroll.steps);
    try std.testing.expectEqual(@as(i32, 1), got.events[8].scroll.steps);
    try std.testing.expectEqual(@as(u32, 0x111), got.events[10].button.code);
}

test "a terminal without the kitty protocol: plain bytes are taps" {
    var p: Parser = .{};
    var got: Collect = .{};
    p.feed("aA\x03", &got, Collect.add);
    // a: press, release; A: shift press, release; ctrl-c: press, release
    try std.testing.expectEqual(@as(u32, 30), got.events[0].key.code);
    try std.testing.expect(got.events[2].key.mods.shift);
    try std.testing.expect(got.events[4].key.mods.ctrl);
    try std.testing.expectEqual(@as(u32, 46), got.events[4].key.code);
    for ([_]usize{ 3, 5 }) |i| try std.testing.expect(!got.events[i].key.mods.shift and !got.events[i].key.mods.ctrl);
}

test "a lone Escape becomes the Escape key; focus reports" {
    var p: Parser = .{};
    var got: Collect = .{};
    p.feed("\x1b", &got, Collect.add);
    try std.testing.expectEqual(@as(usize, 0), got.n);
    p.flushEscape(&got, Collect.add);
    try std.testing.expectEqual(@as(u32, 1), got.events[0].key.code);
    got.n = 0;
    p.feed("\x1b[I\x1b[O", &got, Collect.add);
    try std.testing.expect(got.events[0].focus and !got.events[1].focus);
}

test "garbage does not crash and does not wedge the parser" {
    var p: Parser = .{};
    var got: Collect = .{};
    p.feed("\x1b[\x1b[1;2;3;4;5;6;7u\x1b[<1;2;3;4M\xff\xfe\x1b[99999999999999u", &got, Collect.add);
    // Whatever the garbage made, the parser is not left inside a sequence: `a` is exactly press and release.
    try std.testing.expect(!p.pending());
    got.n = 0;
    p.feed("a", &got, Collect.add);
    try std.testing.expectEqual(@as(usize, 2), got.n);
    try std.testing.expectEqual(@as(u32, 30), got.events[0].key.code);
    try std.testing.expectEqual(KeyState.press, got.events[0].key.state);
    try std.testing.expectEqual(@as(u32, 30), got.events[1].key.code);
    try std.testing.expectEqual(KeyState.release, got.events[1].key.state);
}

test "a half sequence is dropped by the pause, and an overlong one is not typed" {
    var p: Parser = .{};
    var got: Collect = .{};
    p.feed("\x1b[1;", &got, Collect.add);
    p.flushEscape(&got, Collect.add);
    try std.testing.expect(!p.pending());
    p.feed("a", &got, Collect.add);
    try std.testing.expectEqual(@as(usize, 2), got.n);
    try std.testing.expectEqual(@as(u32, 30), got.events[0].key.code);

    // 100 parameter bytes: the part past the buffer is swallowed up to the final byte, then keys work again.
    var q: Parser = .{};
    var more: Collect = .{};
    q.feed("\x1b[" ++ @as([100]u8, @splat(@as(u8, '1'))) ++ "u", &more, Collect.add);
    try std.testing.expectEqual(@as(usize, 0), more.n);
    const before = more.n;
    q.feed("a", &more, Collect.add);
    try std.testing.expectEqual(before + 2, more.n);
    try std.testing.expectEqual(@as(u32, 30), more.events[more.n - 1].key.code);
}
