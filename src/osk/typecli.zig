// SPDX-License-Identifier: GPL-2.0-or-later
//! `dkde-osk type CHORD...`: types key chords through the same virtual keyboard the on-screen keyboard uses,
//! without showing it. A chord is modifiers and a key joined by `+`, such as `ctrl+shift+9` or `Return`; the
//! key is named by its place on a US keyboard (the layout of the keymap sent), as `xev` would show it.
//! For scripts and for tests that must press the keys a person would.

const std = @import("std");
const state = @import("state.zig");

/// The most events one chord makes: four modifiers down, the key down and up, four modifiers up, and the mask
/// that goes with each change.
pub const max_events = 18;

const Name = struct { name: []const u8, code: u32 };

/// Evdev key codes (the keymap's own codes are these plus 8).
const keys = [_]Name{
    .{ .name = "Escape", .code = 1 },   .{ .name = "BackSpace", .code = 14 }, .{ .name = "Tab", .code = 15 },
    .{ .name = "Return", .code = 28 },  .{ .name = "space", .code = 57 },     .{ .name = "comma", .code = 51 },
    .{ .name = "period", .code = 52 },  .{ .name = "slash", .code = 53 },     .{ .name = "minus", .code = 12 },
    .{ .name = "equal", .code = 13 },   .{ .name = "Home", .code = 102 },     .{ .name = "Up", .code = 103 },
    .{ .name = "PageUp", .code = 104 }, .{ .name = "Left", .code = 105 },     .{ .name = "Right", .code = 106 },
    .{ .name = "End", .code = 107 },    .{ .name = "Down", .code = 108 },     .{ .name = "PageDown", .code = 109 },
    .{ .name = "Insert", .code = 110 }, .{ .name = "Delete", .code = 111 },   .{ .name = "F11", .code = 87 },
    .{ .name = "F12", .code = 88 },
};

const letters_top = "qwertyuiop"; // codes 16...
const letters_home = "asdfghjkl"; // 30...
const letters_bottom = "zxcvbnm"; // 44...
const digits = "1234567890"; // 2...

pub fn keyCode(name: []const u8) ?u32 {
    if (name.len == 1) {
        const c = std.ascii.toLower(name[0]);
        if (std.mem.indexOfScalar(u8, letters_top, c)) |i| return 16 + @as(u32, @intCast(i));
        if (std.mem.indexOfScalar(u8, letters_home, c)) |i| return 30 + @as(u32, @intCast(i));
        if (std.mem.indexOfScalar(u8, letters_bottom, c)) |i| return 44 + @as(u32, @intCast(i));
        if (std.mem.indexOfScalar(u8, digits, c)) |i| return 2 + @as(u32, @intCast(i));
    }
    for (keys) |k| if (std.mem.eql(u8, k.name, name)) return k.code;
    // F1 to F10.
    if (name.len >= 2 and name[0] == 'F') {
        const n = std.fmt.parseInt(u32, name[1..], 10) catch return null;
        if (n >= 1 and n <= 10) return 58 + n;
    }
    return null;
}

const Modifier = struct { name: []const u8, mod: state.Mod, code: u32 };
const modifiers = [_]Modifier{
    .{ .name = "ctrl", .mod = .ctrl, .code = 29 },
    .{ .name = "shift", .mod = .shift, .code = 42 },
    .{ .name = "alt", .mod = .alt, .code = 56 },
    .{ .name = "super", .mod = .super, .code = 125 },
};

fn modifier(name: []const u8) ?Modifier {
    for (modifiers) |m| if (std.mem.eql(u8, m.name, name)) return m;
    return null;
}

/// The events that press and release `text`: each modifier goes down (and the mask with it), the key goes down
/// and up, then the modifiers come up in reverse. Null when a name is not known or there are too many.
pub fn chord(text: []const u8, out: *[max_events]state.Event) ?[]const state.Event {
    var n: usize = 0;
    var held: [4]Modifier = undefined;
    var held_n: usize = 0;
    var mask: u32 = 0;
    var parts = std.mem.splitScalar(u8, text, '+');
    var key: ?u32 = null;
    while (parts.next()) |part| {
        if (key != null) return null; // something after the key
        if (modifier(part)) |m| {
            if (held_n == held.len or n + 2 > out.len) return null;
            held[held_n] = m;
            held_n += 1;
            mask |= state.bit(m.mod);
            out[n] = .{ .down = m.code };
            out[n + 1] = .{ .mods = mask };
            n += 2;
        } else key = keyCode(part) orelse return null;
    }
    const code = key orelse return null;
    if (n + 2 + 2 * held_n > out.len) return null;
    out[n] = .{ .down = code };
    out[n + 1] = .{ .up = code };
    n += 2;
    var i = held_n;
    while (i > 0) {
        i -= 1;
        mask &= ~state.bit(held[i].mod);
        out[n] = .{ .up = held[i].code };
        out[n + 1] = .{ .mods = mask };
        n += 2;
    }
    return out[0..n];
}

test "a chord presses its modifiers, then the key, then lets go in reverse" {
    var out: [max_events]state.Event = undefined;
    const ev = chord("ctrl+shift+9", &out).?;
    try std.testing.expectEqual(@as(usize, 10), ev.len);
    try std.testing.expectEqual(state.Event{ .down = 29 }, ev[0]);
    try std.testing.expectEqual(state.Event{ .mods = state.bit(.ctrl) }, ev[1]);
    try std.testing.expectEqual(state.Event{ .down = 42 }, ev[2]);
    try std.testing.expectEqual(state.Event{ .mods = state.bit(.ctrl) | state.bit(.shift) }, ev[3]);
    try std.testing.expectEqual(state.Event{ .down = 10 }, ev[4]); // the 9 key
    try std.testing.expectEqual(state.Event{ .up = 10 }, ev[5]);
    try std.testing.expectEqual(state.Event{ .up = 42 }, ev[6]);
    try std.testing.expectEqual(state.Event{ .mods = state.bit(.ctrl) }, ev[7]);
    try std.testing.expectEqual(state.Event{ .up = 29 }, ev[8]);
    try std.testing.expectEqual(state.Event{ .mods = 0 }, ev[9]);
}

test "a bare key is two events; names are checked" {
    var out: [max_events]state.Event = undefined;
    try std.testing.expectEqual(@as(usize, 2), chord("Return", &out).?.len);
    try std.testing.expectEqual(@as(u32, 28), keyCode("Return").?);
    try std.testing.expectEqual(@as(u32, 30), keyCode("a").?);
    try std.testing.expectEqual(@as(u32, 30), keyCode("A").?);
    try std.testing.expectEqual(@as(u32, 11), keyCode("0").?);
    try std.testing.expectEqual(@as(u32, 59), keyCode("F1").?);
    try std.testing.expectEqual(@as(u32, 68), keyCode("F10").?);
    try std.testing.expect(keyCode("F11").? == 87);
    try std.testing.expect(chord("ctrl+", &out) == null);
    try std.testing.expect(chord("ctrl+nokey", &out) == null);
    try std.testing.expect(chord("ctrl", &out) == null); // a modifier alone is not a chord
    try std.testing.expect(chord("a+b", &out) == null); // nothing may follow the key
    try std.testing.expect(chord("", &out) == null);
    // All four modifiers: eight events to press them, two for the key, eight to let go.
    try std.testing.expectEqual(@as(usize, 18), chord("ctrl+shift+alt+super+x", &out).?.len);
    try std.testing.expect(chord("ctrl+shift+alt+super+ctrl+x", &out) == null);
}
