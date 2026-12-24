// SPDX-License-Identifier: GPL-2.0-or-later
//! The geometry of the title bar drawn over X11 windows, with no wlroots in it (so it is tested).
//! A window's "content" is what the program draws; its "frame" is the content with the bar on top.
//! Drawing and input are in `titlebar.zig`.

const std = @import("std");
const layout = @import("layout.zig");
const Rect = layout.Rect;

pub const height: i32 = 30;
pub const button_w: i32 = 38;
/// How far outside the window the pointer still takes hold of an edge to resize (nothing is drawn there).
pub const grip: i32 = 6;
/// The strip at the top of the bar that resizes upward.
const top_grip: i32 = 4;
/// How far along an edge from a corner still counts as the corner.
const corner: i32 = 16;

/// What decides whether a window gets a bar.
pub const Kind = struct {
    x11: bool,
    /// In the lists of windows (mapped).
    listed: bool,
    override_redirect: bool = false,
    fullscreen: bool = false,
    /// The program asked for no title (_MOTIF_WM_HINTS: it draws its own, or wants none).
    no_title: bool = false,
    /// A splash screen, dock, desktop, menu, tooltip or the like (_NET_WM_WINDOW_TYPE).
    bare_type: bool = false,
    /// dkde-run --app: one program filling the screen, with nothing to minimize to.
    app_mode: bool = false,
};

pub fn wanted(k: Kind) bool {
    return k.x11 and k.listed and !k.override_redirect and !k.fullscreen and !k.no_title and !k.bare_type and !k.app_mode;
}

/// The content with a bar `bar` tall on top.
pub fn frame(content_rect: Rect, bar: i32) Rect {
    return .{ .x = content_rect.x, .y = content_rect.y - bar, .w = content_rect.w, .h = content_rect.h + bar };
}

/// The content of a frame: what is left under the bar.
pub fn content(frame_rect: Rect, bar: i32) Rect {
    return .{ .x = frame_rect.x, .y = frame_rect.y + bar, .w = frame_rect.w, .h = @max(frame_rect.h - bar, 0) };
}

/// Where the content's top may be so that the bar is not above `area_top`. Without a bar, anywhere.
pub fn below(y: i32, bar: i32, area_top: i32) i32 {
    return if (bar > 0) @max(y, area_top +| bar) else y;
}

/// A frame about to be dragged by its bar, moved so that the pointer (cx, cy) is on the bar.
pub fn underPointer(r: Rect, cx: i32, cy: i32) Rect {
    var out = r;
    if (cx < r.x or cx >= r.x + r.w) out.x = cx - @divTrunc(r.w, 2);
    if (cy < r.y or cy >= r.y + height) out.y = cy - @divTrunc(height, 2);
    return out;
}

/// A window title fit to draw, in `buf`: at most what `buf` holds, never cut inside a character. An X11
/// program without _NET_WM_NAME gives its title in Latin-1, which is converted when it is not valid UTF-8.
pub fn titleText(raw: []const u8, buf: []u8) []const u8 {
    const utf8 = std.unicode.utf8ValidateSlice(raw);
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (utf8) {
            const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch unreachable;
            if (n + len > buf.len) break;
            @memcpy(buf[n..][0..len], raw[i..][0..len]);
            n += len;
            i += len;
        } else {
            var one: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(raw[i], &one) catch unreachable;
            if (n + len > buf.len) break;
            @memcpy(buf[n..][0..len], one[0..len]);
            n += len;
            i += 1;
        }
    }
    return buf[0..n];
}

pub const Part = enum {
    none,
    title,
    minimize,
    maximize,
    close,
    top,
    left,
    right,
    bottom,
    top_left,
    top_right,
    bottom_left,
    bottom_right,

    pub fn isButton(self: Part) bool {
        return self == .minimize or self == .maximize or self == .close;
    }

    /// The edges a drag pulls, as WLR_EDGE_* bits (top 1, bottom 2, left 4, right 8); 0 for the rest.
    pub fn edges(self: Part) u32 {
        return switch (self) {
            .top => 1,
            .bottom => 2,
            .left => 4,
            .right => 8,
            .top_left => 1 | 4,
            .top_right => 1 | 8,
            .bottom_left => 2 | 4,
            .bottom_right => 2 | 8,
            else => 0,
        };
    }
};

/// What is at (x, y), measured from the content's top left corner (the bar is at negative y), for content
/// `w` by `h`. `resizable` is false for a maximized or rolled-up window, which has no edges to pull.
pub fn hit(w: i32, h: i32, x: i32, y: i32, resizable: bool) Part {
    const inside_x = x >= 0 and x < w;
    if (inside_x and y >= -height and y < 0) {
        const from_right = w - x;
        if (from_right <= button_w) return .close;
        if (from_right <= 2 * button_w) return .maximize;
        if (from_right <= 3 * button_w) return .minimize;
        if (resizable and y < -height + top_grip) return .top;
        return .title;
    }
    if (!resizable or x < -grip or x >= w + grip or y < -height or y >= h + grip) return .none;
    if (inside_x and y < h) return .none; // the program's own
    const near_left = x < corner;
    const near_right = x >= w - corner;
    if (y >= h - corner) {
        if (near_left) return .bottom_left;
        if (near_right) return .bottom_right;
        return .bottom;
    }
    if (y < -height + corner) return if (x < 0) .top_left else .top_right;
    return if (x < 0) .left else .right;
}

test "only a listed, normal X11 window that wants one gets a bar" {
    const plain = Kind{ .x11 = true, .listed = true };
    try std.testing.expect(wanted(plain));
    try std.testing.expect(!wanted(.{ .x11 = false, .listed = true }));
    try std.testing.expect(!wanted(.{ .x11 = true, .listed = false }));
    inline for (.{ "override_redirect", "fullscreen", "no_title", "bare_type", "app_mode" }) |name| {
        var k = plain;
        @field(k, name) = true;
        try std.testing.expect(!wanted(k));
    }
}

test "frame and content are each other's inverse, and the bar stays below the top" {
    const r = Rect{ .x = 10, .y = 100, .w = 300, .h = 200 };
    try std.testing.expectEqual(Rect{ .x = 10, .y = 70, .w = 300, .h = 230 }, frame(r, height));
    try std.testing.expectEqual(r, content(frame(r, height), height));
    try std.testing.expectEqual(r, frame(r, 0));
    try std.testing.expectEqual(@as(i32, 0), content(.{ .x = 0, .y = 0, .w = 5, .h = 10 }, height).h);
    try std.testing.expectEqual(@as(i32, 58), below(0, height, 28));
    try std.testing.expectEqual(@as(i32, 500), below(500, height, 28));
    try std.testing.expectEqual(@as(i32, -40), below(-40, 0, 28));
}

test "a drag by the bar puts the bar under the pointer" {
    const r = Rect{ .x = 100, .y = 100, .w = 400, .h = 300 };
    try std.testing.expectEqual(r, underPointer(r, 150, 110));
    try std.testing.expectEqual(Rect{ .x = 700, .y = -5, .w = 400, .h = 300 }, underPointer(r, 900, 10));
}

test "buttons, title, edges" {
    try std.testing.expectEqual(Part.close, hit(400, 300, 399, -10, true));
    try std.testing.expectEqual(Part.maximize, hit(400, 300, 400 - button_w - 5, -10, true));
    try std.testing.expectEqual(Part.minimize, hit(400, 300, 400 - 2 * button_w - 5, -10, true));
    try std.testing.expectEqual(Part.close, hit(400, 300, 399, -height, true));
    try std.testing.expectEqual(Part.title, hit(400, 300, 50, -10, true));
    try std.testing.expectEqual(Part.top, hit(400, 300, 50, -height + 1, true));
    try std.testing.expectEqual(Part.title, hit(400, 300, 50, -height + 1, false));
    try std.testing.expectEqual(Part.none, hit(400, 300, 200, 100, true));
    try std.testing.expectEqual(Part.left, hit(400, 300, -3, 100, true));
    try std.testing.expectEqual(Part.right, hit(400, 300, 402, 100, true));
    try std.testing.expectEqual(Part.bottom, hit(400, 300, 200, 302, true));
    try std.testing.expectEqual(Part.bottom_left, hit(400, 300, -3, 299, true));
    try std.testing.expectEqual(Part.bottom_right, hit(400, 300, 395, 303, true));
    try std.testing.expectEqual(Part.top_left, hit(400, 300, -3, -height + 2, true));
    try std.testing.expectEqual(Part.none, hit(400, 300, -3, 100, false));
    try std.testing.expectEqual(Part.none, hit(400, 300, -20, 100, true));
    try std.testing.expectEqual(@as(u32, 10), Part.bottom_right.edges());
}

test "titles: UTF-8 kept, Latin-1 converted, long ones cut at a character" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("\u{dc}ber", titleText("\u{dc}ber", &buf));
    try std.testing.expectEqualStrings("\u{dc}ber", titleText("\xdcber", &buf));
    try std.testing.expectEqualStrings("abcdefg", titleText("abcdefg\u{dc}", &buf));
    try std.testing.expectEqualStrings("", titleText("", &buf));
}
