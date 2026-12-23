// SPDX-License-Identifier: GPL-2.0-or-later
//! libxkbcommon for the on-screen keyboard: compile a layout, say what each key types, and hand the compiled
//! keymap to the compositor.

const std = @import("std");
const c = @import("xkbc");

extern fn free(ptr: ?*anyopaque) void;

/// Which layout, in xkb's terms (see `setxkbmap`): "de", variant "nodeadkeys".
pub const Names = struct {
    layout: []const u8 = "us",
    variant: []const u8 = "",
    model: []const u8 = "pc105",
    options: []const u8 = "",
};

pub const Keymap = struct {
    ctx: *c.xkb_context,
    map: *c.xkb_keymap,
    state: *c.xkb_state,

    /// Compiles a layout from the system's xkb data (and `~/.config/xkb`). Null when there is no such layout.
    pub fn fromNames(names: Names) ?Keymap {
        const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return null;
        var buf: [4][256]u8 = undefined;
        const layout = z(&buf[0], names.layout) orelse return fail(ctx);
        const variant = z(&buf[1], names.variant) orelse return fail(ctx);
        const model = z(&buf[2], names.model) orelse return fail(ctx);
        const options = z(&buf[3], names.options) orelse return fail(ctx);
        const rules: c.struct_xkb_rule_names = .{ .rules = "evdev", .model = model, .layout = layout, .variant = variant, .options = options };
        const map = c.xkb_keymap_new_from_names(ctx, &rules, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return fail(ctx);
        return finish(ctx, map);
    }

    /// Compiles keymap text (the custom layouts make their own).
    pub fn fromText(text: []const u8, buf: []u8) ?Keymap {
        const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return null;
        const zt = z(buf, text) orelse return fail(ctx);
        const map = c.xkb_keymap_new_from_string(ctx, zt, c.XKB_KEYMAP_FORMAT_TEXT_V1, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return fail(ctx);
        return finish(ctx, map);
    }

    fn finish(ctx: *c.xkb_context, map: *c.xkb_keymap) ?Keymap {
        const state = c.xkb_state_new(map) orelse {
            c.xkb_keymap_unref(map);
            return fail(ctx);
        };
        return .{ .ctx = ctx, .map = map, .state = state };
    }

    fn fail(ctx: *c.xkb_context) ?Keymap {
        c.xkb_context_unref(ctx);
        return null;
    }

    pub fn deinit(self: *Keymap) void {
        c.xkb_state_unref(self.state);
        c.xkb_keymap_unref(self.map);
        c.xkb_context_unref(self.ctx);
    }

    /// The keymap as text, for the compositor. Caller frees with `freeText`.
    pub fn asText(self: *Keymap) ?[]u8 {
        const p = c.xkb_keymap_get_as_string(self.map, c.XKB_KEYMAP_FORMAT_TEXT_V1) orelse return null;
        return std.mem.span(p);
    }

    pub fn freeText(t: []u8) void {
        free(t.ptr);
    }

    /// Sets the modifiers the keyboard shows (the xkb mask: 1 Shift, 2 Lock, 4 Control, 8 Alt, 64 Super, 128 AltGr).
    pub fn setMods(self: *Keymap, mask: u32) void {
        _ = c.xkb_state_update_mask(self.state, mask, 0, 0, 0, 0, 0);
    }

    /// What the key with this Linux input code types now, as text for a key cap. Empty when it types nothing.
    pub fn label(self: *Keymap, evdev_code: u32, out: []u8) []const u8 {
        const code: c.xkb_keycode_t = evdev_code + 8;
        const n = c.xkb_state_key_get_utf8(self.state, code, out.ptr, out.len);
        if (n > 0 and @as(usize, @intCast(n)) < out.len) {
            const got = out[0..@intCast(n)];
            // Control characters make no key cap.
            if (got[0] >= 0x20 and got[0] != 0x7f) return got;
        }
        const sym = c.xkb_state_key_get_one_sym(self.state, code);
        if (sym == c.XKB_KEY_NoSymbol) return "";
        if (deadMark(sym)) |m| return std.fmt.bufPrint(out, "{s}", .{m}) catch "";
        return "";
    }

    /// The keysym the key with this Linux input code types now (0 for none).
    pub fn keysym(self: *Keymap, evdev_code: u32) u32 {
        return c.xkb_state_key_get_one_sym(self.state, evdev_code + 8);
    }

    /// Whether the layout defines this key at all (a physical key a layout lacks is left off the board).
    pub fn hasKey(self: *Keymap, evdev_code: u32) bool {
        const code: c.xkb_keycode_t = evdev_code + 8;
        if (code < c.xkb_keymap_min_keycode(self.map) or code > c.xkb_keymap_max_keycode(self.map)) return false;
        return c.xkb_keymap_key_get_name(self.map, code) != null;
    }
};

/// The mark a dead key stands for, for its key cap.
pub fn deadMark(sym: u32) ?[]const u8 {
    const table = [_]struct { u32, []const u8 }{
        .{ c.XKB_KEY_dead_grave, "`" },        .{ c.XKB_KEY_dead_acute, "\u{b4}" },
        .{ c.XKB_KEY_dead_circumflex, "^" },   .{ c.XKB_KEY_dead_tilde, "~" },
        .{ c.XKB_KEY_dead_diaeresis, "\u{a8}" }, .{ c.XKB_KEY_dead_cedilla, "\u{b8}" },
        .{ c.XKB_KEY_dead_caron, "\u{2c7}" },  .{ c.XKB_KEY_dead_abovering, "\u{b0}" },
        .{ c.XKB_KEY_dead_macron, "\u{af}" },  .{ c.XKB_KEY_dead_breve, "\u{2d8}" },
        .{ c.XKB_KEY_dead_abovedot, "\u{2d9}" }, .{ c.XKB_KEY_dead_doubleacute, "\u{2dd}" },
        .{ c.XKB_KEY_dead_ogonek, "\u{2db}" },
    };
    for (table) |t| if (t[0] == sym) return t[1];
    return null;
}

fn z(buf: []u8, s: []const u8) ?[*:0]const u8 {
    if (s.len + 1 > buf.len) return null;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    return @ptrCast(buf.ptr);
}

// ---- layouts the system has ------------------------------------------------------------------

pub const Standard = struct { code: []const u8, name: []const u8 };

/// Reads the layout list of the xkb rules ("! layout" section of base.lst): code, then the name. Slices point
/// into `text`. At most `out.len` are returned.
pub fn parseLayoutList(text: []const u8, out: []Standard) []Standard {
    var n: usize = 0;
    var in_section = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len > 0 and line[0] == '!') {
            in_section = std.mem.eql(u8, std.mem.trim(u8, line[1..], " \t"), "layout");
            continue;
        }
        if (!in_section) continue;
        const t = std.mem.trim(u8, line, " \t");
        if (t.len == 0) continue;
        const split = std.mem.indexOfAny(u8, t, " \t") orelse continue;
        const code = t[0..split];
        const name = std.mem.trim(u8, t[split..], " \t");
        if (code.len == 0 or name.len == 0 or n >= out.len) continue;
        out[n] = .{ .code = code, .name = name };
        n += 1;
    }
    return out[0..n];
}

pub const Variant = struct { variant: []const u8, layout: []const u8, name: []const u8 };

/// The "! variant" section of base.lst: `  nodeadkeys  de: German (no dead keys)`. Slices point into `text`.
pub fn parseVariantList(text: []const u8, out: []Variant) []Variant {
    var n: usize = 0;
    var in_section = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len > 0 and line[0] == '!') {
            in_section = std.mem.eql(u8, std.mem.trim(u8, line[1..], " \t"), "variant");
            continue;
        }
        if (!in_section) continue;
        const t = std.mem.trim(u8, line, " \t");
        const split = std.mem.indexOfAny(u8, t, " \t") orelse continue;
        const variant = t[0..split];
        const rest = std.mem.trim(u8, t[split..], " \t");
        const colon = std.mem.indexOf(u8, rest, ": ") orelse continue;
        const layout = rest[0..colon];
        const name = std.mem.trim(u8, rest[colon + 2 ..], " \t");
        if (variant.len == 0 or layout.len == 0 or name.len == 0 or n >= out.len) continue;
        out[n] = .{ .variant = variant, .layout = layout, .name = name };
        n += 1;
    }
    return out[0..n];
}

test "variants are read with their layout" {
    var out: [4]Variant = undefined;
    const got = parseVariantList("! layout\n de German\n! variant\n  nodeadkeys  de: German (no dead keys)\n  bad\n  x y\n", &out);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqualStrings("nodeadkeys", got[0].variant);
    try std.testing.expectEqualStrings("de", got[0].layout);
    try std.testing.expectEqualStrings("German (no dead keys)", got[0].name);
}

test "the layout list is read from the rules file" {
    var out: [8]Standard = undefined;
    const got = parseLayoutList("! model\n  pc105  Generic\n\n! layout\n  al  Albanian\n  us  English (US)\n\n! variant\n  x  y\n", &out);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("us", got[1].code);
    try std.testing.expectEqualStrings("English (US)", got[1].name);
    try std.testing.expectEqual(@as(usize, 0), parseLayoutList("", &out).len);
}

test "fuzz: the layout list parser never goes out of bounds" {
    try std.testing.fuzz({}, fuzzList, .{ .corpus = &.{ "! layout\n a b\n", "!layout\n\n\n", "" } });
}

fn fuzzList(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    const n = smith.slice(&buf);
    var out: [4]Standard = undefined;
    var vout: [4]Variant = undefined;
    try std.testing.expect(parseVariantList(buf[0..n], &vout).len <= 4);
    const got = parseLayoutList(buf[0..n], &out);
    try std.testing.expect(got.len <= 4);
    for (got) |s| try std.testing.expect(s.code.len > 0 and s.name.len > 0);
}

test "a real layout compiles and labels its keys" {
    var km = Keymap.fromNames(.{ .layout = "us" }) orelse return error.SkipZigTest;
    defer km.deinit();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("q", km.label(16, &buf));
    km.setMods(1);
    try std.testing.expectEqualStrings("Q", km.label(16, &buf));
    try std.testing.expectEqualStrings("!", km.label(2, &buf));
    try std.testing.expect(km.hasKey(57));
    try std.testing.expectEqualStrings("", km.label(1, &buf)); // Escape types nothing printable
    const t = km.asText() orelse return error.TestUnexpectedResult;
    defer Keymap.freeText(t);
    try std.testing.expect(std.mem.startsWith(u8, t, "xkb_keymap"));
}

test "another layout labels differently, and an unknown one is refused" {
    if (Keymap.fromNames(.{ .layout = "de" })) |*k| {
        var km = k.*;
        defer km.deinit();
        var buf: [16]u8 = undefined;
        try std.testing.expectEqualStrings("z", km.label(21, &buf)); // QWERTZ: the Y position types z
    }
    try std.testing.expect(Keymap.fromNames(.{ .layout = "no-such-layout-xyz" }) == null);
}
