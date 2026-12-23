// SPDX-License-Identifier: GPL-2.0-or-later
//! The modifier keys of an on-screen keyboard. A finger cannot hold Shift while pressing a letter, so a
//! modifier is latched: tapped once it covers the next key only; Shift tapped twice stays on (Caps Lock is its
//! own key and toggles). What a key press sends is a short list of events; no modifier is left down by accident.

const std = @import("std");

pub const Mod = enum { shift, ctrl, alt, super, altgr, caps };

pub const Latch = enum { off, once, locked };

/// The bits of the xkb modifier mask.
pub fn bit(m: Mod) u32 {
    return switch (m) {
        .shift => 1,
        .caps => 2,
        .ctrl => 4,
        .alt => 8,
        .super => 64,
        .altgr => 128,
    };
}

pub const Event = union(enum) {
    /// Depressed modifiers, as an xkb mask.
    mods: u32,
    down: u32,
    up: u32,
};

pub const State = struct {
    latch: [6]Latch = @splat(.off),

    fn idx(m: Mod) usize {
        return @intFromEnum(m);
    }

    pub fn get(self: *const State, m: Mod) Latch {
        return self.latch[idx(m)];
    }

    /// The xkb mask of the modifiers that are on.
    pub fn mask(self: *const State) u32 {
        var m: u32 = 0;
        for (std.enums.values(Mod)) |mod| {
            if (self.latch[idx(mod)] != .off) m |= bit(mod);
        }
        return m;
    }

    /// A tap on a modifier key. Shift goes off, once, locked, off; Caps toggles; the others go on, off.
    pub fn tap(self: *State, m: Mod) void {
        const cur = self.latch[idx(m)];
        self.latch[idx(m)] = switch (m) {
            .shift => switch (cur) {
                .off => .once,
                .once => .locked,
                .locked => .off,
            },
            .caps => if (cur == .off) .locked else .off,
            else => if (cur == .off) .once else .off,
        };
    }

    /// The key goes down: the events to send (the modifiers in force, then the key). `out` holds at most four.
    pub fn begin(self: *State, key: u32, out: *[4]Event) []const Event {
        var n: usize = 0;
        const m = self.mask();
        if (m != 0) {
            out[n] = .{ .mods = m };
            n += 1;
        }
        out[n] = .{ .down = key };
        return out[0 .. n + 1];
    }

    /// The key comes up: the events to send. The latches that covered only this key go, and the modifiers are
    /// sent again when that changed them.
    pub fn finish(self: *State, key: u32, out: *[4]Event) []const Event {
        var n: usize = 0;
        const before = self.mask();
        out[n] = .{ .up = key };
        n += 1;
        for (&self.latch) |*l| if (l.* == .once) {
            l.* = .off;
        };
        const after = self.mask();
        if (after != before) {
            out[n] = .{ .mods = after };
            n += 1;
        }
        return out[0..n];
    }

    /// A whole press, for a key that is not held: down then up. At most four events.
    pub fn press(self: *State, key: u32, out: *[4]Event) []const Event {
        var down: [4]Event = undefined;
        const first = self.begin(key, &down);
        var up: [4]Event = undefined;
        const second = self.finish(key, &up);
        var n: usize = 0;
        for (first) |e| {
            out[n] = e;
            n += 1;
        }
        for (second) |e| {
            out[n] = e;
            n += 1;
        }
        return out[0..n];
    }

    /// Everything off (a new layout, the keyboard hidden).
    pub fn clear(self: *State) void {
        self.latch = @splat(.off);
    }
};

test "a tapped shift covers one key" {
    var s: State = .{};
    var ev: [4]Event = undefined;
    s.tap(.shift);
    try std.testing.expectEqual(@as(u32, 1), s.mask());
    const got = s.press(30, &ev);
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqual(@as(u32, 1), got[0].mods);
    try std.testing.expectEqual(@as(u32, 30), got[1].down);
    try std.testing.expectEqual(@as(u32, 30), got[2].up);
    try std.testing.expectEqual(@as(u32, 0), got[3].mods);
    try std.testing.expectEqual(@as(u32, 0), s.mask());
}

test "shift tapped twice stays, a third tap releases; caps toggles" {
    var s: State = .{};
    var ev: [4]Event = undefined;
    s.tap(.shift);
    s.tap(.shift);
    try std.testing.expectEqual(Latch.locked, s.get(.shift));
    _ = s.press(30, &ev);
    try std.testing.expectEqual(@as(u32, 1), s.mask());
    s.tap(.shift);
    try std.testing.expectEqual(@as(u32, 0), s.mask());
    s.tap(.caps);
    try std.testing.expectEqual(@as(u32, 2), s.mask());
    const got = s.press(30, &ev);
    try std.testing.expectEqual(@as(usize, 3), got.len); // mods, down, up: nothing changes after
    s.tap(.caps);
    try std.testing.expectEqual(@as(u32, 0), s.mask());
}

test "ctrl and alt combine, and a plain key sends only the key" {
    var s: State = .{};
    var ev: [4]Event = undefined;
    const plain = s.press(30, &ev);
    try std.testing.expectEqual(@as(usize, 2), plain.len);
    s.tap(.ctrl);
    s.tap(.alt);
    try std.testing.expectEqual(@as(u32, 12), s.mask());
    const got = s.press(46, &ev);
    try std.testing.expectEqual(@as(u32, 12), got[0].mods);
    try std.testing.expectEqual(@as(u32, 0), s.mask());
    s.tap(.ctrl);
    s.tap(.ctrl);
    try std.testing.expectEqual(@as(u32, 0), s.mask());
}

test "fuzz: after any taps and presses the events are well formed and the mask matches the latches" {
    try std.testing.fuzz({}, fuzzOne, .{ .corpus = &.{ "\x00\x01\x02\x03\x10", "", "\xff\xff\xff" } });
}

fn fuzzOne(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [64]u8 = undefined;
    const n = smith.slice(&buf);
    var s: State = .{};
    var ev: [4]Event = undefined;
    for (buf[0..n]) |b| {
        if (b % 8 < 6) {
            s.tap(@enumFromInt(b % 8));
        } else {
            const got = s.press(b, &ev);
            try std.testing.expect(got.len >= 2 and got.len <= 4);
            // Exactly one down and one up, in order, of the same key.
            var downs: usize = 0;
            var ups: usize = 0;
            for (got) |e| switch (e) {
                .down => |k| {
                    downs += 1;
                    try std.testing.expectEqual(@as(u32, b), k);
                    try std.testing.expectEqual(@as(usize, 0), ups);
                },
                .up => |k| {
                    ups += 1;
                    try std.testing.expectEqual(@as(u32, b), k);
                    try std.testing.expectEqual(@as(usize, 1), downs);
                },
                .mods => {},
            };
            try std.testing.expectEqual(@as(usize, 1), downs);
            try std.testing.expectEqual(@as(usize, 1), ups);
            // Nothing latched for one key remains.
            for (s.latch) |l| try std.testing.expect(l != .once);
        }
        var want: u32 = 0;
        for (std.enums.values(Mod)) |mod| {
            if (s.get(mod) != .off) want |= bit(mod);
        }
        try std.testing.expectEqual(want, s.mask());
    }
}
