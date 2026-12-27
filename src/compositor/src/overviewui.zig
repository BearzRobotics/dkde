// SPDX-License-Identifier: GPL-2.0-or-later
//! Scale, Expo and the Alt+Tab switcher.

const main = @import("main.zig");
const Toplevel = main.Toplevel;
const anim = main.anim;
const c = main.c;
const composable = main.composable;
const config = main.config;
const currentMs = main.currentMs;
const focus = main.focus;
const geometryOf = main.geometryOf;
const gpa = main.gpa;
const layout = main.layout;
const onActiveWorkspace = main.onActiveWorkspace;
const overview = main.overview;
const sceneRect = main.sceneRect;
const screenArea = main.screenArea;
const server = &main.server;
const setMinimized = main.setMinimized;
const setWorkspace = main.setWorkspace;
const std = main.std;
const switchWorkspace = main.switchWorkspace;
const wakeOutputs = main.wakeOutputs;
const workArea = main.workArea;

// ---- Scale and Expo --------------------------------------------------------------------------------------------

pub const Entry = struct {
    t: *Toplevel,
    /// Where the window is, and how big (its content), when the overview opens.
    x: i32,
    y: i32,
    size: overview.Size,
    /// Where the overview puts it.
    target: overview.Place,
    /// Expo: the workspace tile it sits on.
    tile: usize = 0,
    /// Where the switcher last drew it (for clicks).
    shown: layout.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};

pub const Overview = struct {
    expo: bool,
    start_ms: u32,
    closing: bool = false,
    entries: std.ArrayList(Entry) = .empty,
    screen: layout.Rect,
    tiles: overview.Tiles = undefined,
    bg: *c.wlr_scene_tree,
    tile_rects: std.ArrayList(*c.wlr_scene_rect) = .empty,
    highlight: ?*c.wlr_scene_rect = null,
    /// The entry and the workspace tile under the pointer.
    hover: ?usize = null,
    hover_tile: ?usize = null,
    /// A press on an entry: it is dragged to another tile (Expo) or picked on release.
    press: ?usize = null,
    /// The workspace that closing switches to (Expo).
    pick_ws: ?usize = null,
    /// The Alt+Tab switcher (a strip or a ring of previews): the chosen window, and the animated position between them.
    switcher: config.Switcher = .off,
    sel: usize = 0,
    pos_from: f32 = 0,
    pos_to: f32 = 0,
    pos_start: u32 = 0,

    pub fn duration() u32 {
        return if (server.effects.animations) server.effects.animation_ms else 0;
    }

    /// 0 = windows where they are, 1 = laid out in the overview.
    pub fn progress(self: *const Overview) f32 {
        const f = anim.fraction(.{ .kind = .open, .start_ms = self.start_ms, .duration_ms = duration() }, currentMs());
        const e = anim.easeOut(f);
        return if (self.closing) 1 - e else e;
    }

    /// The switcher's position, easing from one window to the next.
    pub fn posNow(self: *const Overview) f32 {
        const f = anim.fraction(.{ .kind = .open, .start_ms = self.pos_start, .duration_ms = duration() }, currentMs());
        return self.pos_from + (self.pos_to - self.pos_from) * anim.easeOut(f);
    }

    pub fn posMoving(self: *const Overview) bool {
        return self.switcher != .off and !anim.done(.{ .kind = .open, .start_ms = self.pos_start, .duration_ms = duration() }, currentMs());
    }

    pub fn finished(self: *const Overview) bool {
        return anim.done(.{ .kind = .open, .start_ms = self.start_ms, .duration_ms = duration() }, currentMs());
    }

    pub fn entryFor(self: *const Overview, t: *const Toplevel) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (e.t == t) return i;
        }
        return null;
    }

    pub fn xfFor(self: *Overview, t: *Toplevel) ?anim.Xf {
        const i = self.entryFor(t) orelse return null;
        const e = self.entries.items[i];
        var p = self.progress();
        var alpha: f32 = 1;
        if (self.switcher != .off) {
            const pos = self.posNow();
            const th = switch (self.switcher) {
                .ring => overview.ringThumb(self.screen, e.size, i, self.entries.items.len, pos),
                .coverflow => overview.coverThumb(self.screen, e.size, i, pos),
                else => overview.stripThumb(self.screen, e.size, i, pos),
            };
            const w: f32 = @floatFromInt(e.size.w);
            const h: f32 = @floatFromInt(e.size.h);
            const left = th.cx - w * th.scale / 2;
            const top = th.cy - h * th.scale / 2;
            self.entries.items[i].shown = .{ .x = @intFromFloat(left), .y = @intFromFloat(top), .w = @intFromFloat(w * th.scale), .h = @intFromFloat(h * th.scale) };
            var xf: anim.Xf = .{
                .scale = 1 + (th.scale - 1) * p,
                .ax = @floatFromInt(e.x),
                .ay = @floatFromInt(e.y),
                .tx = (left - @as(f32, @floatFromInt(e.x))) * p,
                .ty = (top - @as(f32, @floatFromInt(e.y))) * p,
                .alpha = 1 + (th.alpha - 1) * p,
                .force = true,
            };
            // Cover-flow turns the windows; that needs the GLES composer (without it they stand flat).
            if (th.turn != 0 and server.gfx != null) {
                e.t.deform = .{ .x = @as(f32, @floatFromInt(e.x)), .y = @as(f32, @floatFromInt(e.y)), .w = w, .h = h, .tilt = th.turn * p };
                xf.deform = &e.t.deform;
            }
            return xf;
        }
        if (self.closing and self.expo) {
            // Windows of the other workspaces stay on their tile and fade; the picked workspace's grow back.
            if (self.pick_ws != null and e.tile != self.pick_ws.?) {
                alpha = p;
                p = 1;
            }
        }
        var tx = e.target.x;
        var ty = e.target.y;
        var scale = e.target.scale;
        if (self.press) |pi| {
            if (pi == i and self.expo and !self.closing) {
                // Dragged: the thumbnail follows the pointer.
                scale = self.tiles.scale(self.screen);
                tx = @as(i32, @intFromFloat(server.cursor.*.x)) - @as(i32, @intFromFloat(@as(f32, @floatFromInt(e.size.w)) * scale / 2));
                ty = @as(i32, @intFromFloat(server.cursor.*.y)) - @as(i32, @intFromFloat(@as(f32, @floatFromInt(e.size.h)) * scale / 2));
                p = 1;
            }
        }
        return .{
            .scale = 1 + (scale - 1) * p,
            .ax = @floatFromInt(e.x),
            .ay = @floatFromInt(e.y),
            .tx = @as(f32, @floatFromInt(tx - e.x)) * p,
            .ty = @as(f32, @floatFromInt(ty - e.y)) * p,
            .alpha = alpha,
            .force = true,
        };
    }

    /// The thumbnail rectangles in layout coordinates, for hit tests.
    pub fn thumb(e: Entry) layout.Rect {
        if (e.shown.w > 0) return e.shown;
        return .{ .x = e.target.x, .y = e.target.y, .w = @intFromFloat(@as(f32, @floatFromInt(e.size.w)) * e.target.scale), .h = @intFromFloat(@as(f32, @floatFromInt(e.size.h)) * e.target.scale) };
    }

    pub fn entryAt(self: *const Overview, px: i32, py: i32) ?usize {
        // Front to back: the entries are in stacking order.
        var i = self.entries.items.len;
        while (i > 0) : (i -= 1) {
            const r = thumb(self.entries.items[i - 1]);
            if (px >= r.x and px < r.x + r.w and py >= r.y and py < r.y + r.h) return i - 1;
        }
        return null;
    }
};

pub const overlay_dim = [4]f32{ 0, 0, 0, 0.55 };
pub const tile_fill = [4]f32{ 0.10, 0.11, 0.14, 1 };
pub const tile_hover = [4]f32{ 0.21, 0.52, 0.89, 1 };

pub fn overviewMoving() bool {
    const ov = server.overview orelse return false;
    return !ov.finished() or ov.posMoving();
}

pub fn openOverview(expo: bool) void {
    if (server.locked) return;
    if (server.overview) |ov| {
        // The same key again closes it.
        _ = ov;
        closeOverview(null);
        return;
    }
    if (expo and !server.effects.expo) return;
    if (!expo and !server.effects.scale) return;
    if (server.cursor_mode != .passthrough) return;
    // Not where it could not be drawn: it would swallow the keys and clicks unseen.
    if (!composable()) return;
    const ov = gpa.create(Overview) catch return;
    const bg = c.wlr_scene_tree_create(server.trees[1]) orelse {
        gpa.destroy(ov);
        return;
    };
    ov.* = .{ .expo = expo, .start_ms = currentMs(), .screen = screenArea(), .bg = bg };
    server.overview = ov;
    c.wlr_seat_pointer_clear_focus(server.seat);

    var visible: std.ArrayList(*Toplevel) = .empty;
    defer visible.deinit(gpa);
    for (server.toplevels.items) |t| {
        if (t.minimized or t.unmanaged()) continue;
        if (!expo and !onActiveWorkspace(t)) continue;
        visible.append(gpa, t) catch {};
    }
    const screen = ov.screen;
    _ = sceneRect(bg, screen, overlay_dim);
    if (expo) {
        ov.highlight = sceneRect(bg, .{ .x = 0, .y = 0, .w = 10, .h = 10 }, tile_hover);
        ov.tiles = overview.expoTiles(screen, server.ws.count, @max(12, @divTrunc(screen.w, 60)));
        var i: usize = 0;
        while (i < server.ws.count) : (i += 1) {
            if (sceneRect(bg, ov.tiles.rect(i), tile_fill)) |r| ov.tile_rects.append(gpa, r) catch {};
        }
        for (visible.items) |t| {
            const g = geometryOf(t);
            const tile = if (t.sticky) server.ws.active else t.workspace;
            ov.entries.append(gpa, .{ .t = t, .x = g.x, .y = g.y, .size = .{ .w = g.w, .h = g.h }, .target = ov.tiles.place(screen, tile, g.x, g.y), .tile = tile }) catch {};
        }
        ov.hover_tile = server.ws.active;
    } else {
        const area = workArea();
        const sizes = gpa.alloc(overview.Size, visible.items.len) catch return destroyOverview();
        defer gpa.free(sizes);
        const places = gpa.alloc(overview.Place, visible.items.len) catch return destroyOverview();
        defer gpa.free(places);
        for (visible.items, 0..) |t, k| {
            const g = geometryOf(t);
            sizes[k] = .{ .w = g.w, .h = g.h };
        }
        overview.scaleCells(area, sizes, @max(16, @divTrunc(area.w, 50)), places);
        for (visible.items, 0..) |t, k| {
            const g = geometryOf(t);
            ov.entries.append(gpa, .{ .t = t, .x = g.x, .y = g.y, .size = sizes[k], .target = places[k] }) catch {};
        }
    }
    updateOverviewHover();
    wakeOutputs();
}

/// Closes the overview; `pick` is the window to focus, `ws` the workspace to go to (Expo).
pub fn closeOverview(pick: ?*Toplevel) void {
    const ov = server.overview orelse return;
    if (ov.closing) return;
    ov.closing = true;
    ov.start_ms = currentMs();
    ov.press = null;
    if (ov.expo) {
        const ws = if (pick) |t| (if (t.sticky) server.ws.active else t.workspace) else (ov.hover_tile orelse server.ws.active);
        ov.pick_ws = ws;
        if (ws != server.ws.active) switchWorkspace(ws);
    }
    if (pick) |t| {
        if (t.minimized) setMinimized(t, false);
        focus(t);
    }
    wakeOutputs();
}

pub fn destroyOverview() void {
    const ov = server.overview orelse return;
    c.wlr_scene_node_destroy(&ov.bg.*.node);
    ov.entries.deinit(gpa);
    ov.tile_rects.deinit(gpa);
    const was_switcher = ov.switcher != .off;
    server.overview = null;
    gpa.destroy(ov);
    if (was_switcher) main.restoreStacking();
    // The scene output redraws everything when the normal path takes over again.
    wakeOutputs();
}

/// A window went away while the overview was up.
pub fn overviewForget(t: *Toplevel) void {
    const ov = server.overview orelse return;
    const i = ov.entryFor(t) orelse return;
    _ = ov.entries.orderedRemove(i);
    // The window chosen in the switcher stays the chosen one.
    if (ov.sel > i) ov.sel -= 1;
    if (ov.sel >= ov.entries.items.len) ov.sel = ov.entries.items.len -| 1;
    ov.hover = null;
    ov.press = null;
}

pub fn updateOverviewHover() void {
    const ov = server.overview orelse return;
    const px: i32 = @intFromFloat(server.cursor.*.x);
    const py: i32 = @intFromFloat(server.cursor.*.y);
    ov.hover = ov.entryAt(px, py);
    if (ov.expo) {
        ov.hover_tile = ov.tiles.at(server.ws.count, px, py);
        // A frame shows behind the tile under the pointer.
        if (ov.highlight) |h| {
            if (ov.hover_tile) |ti| {
                const r = ov.tiles.rect(ti);
                const b: i32 = 3;
                c.wlr_scene_node_set_position(&h.*.node, r.x - b, r.y - b);
                c.wlr_scene_rect_set_size(h, r.w + 2 * b, r.h + 2 * b);
                c.wlr_scene_node_set_enabled(&h.*.node, true);
            } else c.wlr_scene_node_set_enabled(&h.*.node, false);
        }
    }
    wakeOutputs();
}

// ---- the Alt+Tab switcher ----------------------------------------------------------------------------------

/// Draws the windows back to front by their distance from the chosen one, so the nearest is on top.
pub fn restackSwitcher(ov: *Overview) void {
    const n = ov.entries.items.len;
    var dist: usize = n;
    while (dist > 0) : (dist -= 1) {
        for (ov.entries.items, 0..) |e, i| {
            const d: usize = if (i > ov.sel) i - ov.sel else ov.sel - i;
            const dd = if (ov.switcher == .ring) @min(d, n - d) else d;
            if (dd == dist - 1 and dd < n) c.wlr_scene_node_raise_to_top(&e.t.tree.*.node);
        }
    }
}

/// Alt+Tab (dir = 1) or Alt+Shift+Tab (-1): opens the switcher on the next window, or moves on within it.
pub fn switcherStep(dir: i32) void {
    if (server.locked) return;
    if (server.overview) |ov| {
        if (ov.switcher == .off or ov.closing) return;
        const n = ov.entries.items.len;
        if (n == 0) return;
        ov.pos_from = ov.posNow();
        ov.pos_start = currentMs();
        const ni: i64 = @as(i64, @intCast(ov.sel)) + dir;
        const wrapped: usize = @intCast(@mod(ni, @as(i64, @intCast(n))));
        if (ov.switcher == .ring) {
            ov.pos_to = std.math.round(ov.pos_from) + @as(f32, @floatFromInt(dir));
        } else ov.pos_to = @floatFromInt(wrapped);
        ov.sel = wrapped;
        restackSwitcher(ov);
        wakeOutputs();
        return;
    }
    const kind = server.effects.switcher;
    if (kind == .off or server.cursor_mode != .passthrough) return;
    const ov = gpa.create(Overview) catch return;
    const bg = c.wlr_scene_tree_create(server.trees[1]) orelse {
        gpa.destroy(ov);
        return;
    };
    ov.* = .{ .expo = false, .start_ms = currentMs(), .screen = screenArea(), .bg = bg, .switcher = kind };
    // Most recently used first.
    var i = server.toplevels.items.len;
    while (i > 0) : (i -= 1) {
        const t = server.toplevels.items[i - 1];
        if (t.unmanaged() or !onActiveWorkspace(t)) continue;
        const g = geometryOf(t);
        ov.entries.append(gpa, .{ .t = t, .x = g.x, .y = g.y, .size = .{ .w = g.w, .h = g.h }, .target = .{ .x = g.x, .y = g.y, .scale = 1 } }) catch {};
    }
    if (ov.entries.items.len == 0) {
        c.wlr_scene_node_destroy(&bg.*.node);
        ov.entries.deinit(gpa);
        gpa.destroy(ov);
        return;
    }
    _ = sceneRect(bg, ov.screen, overlay_dim);
    const n = ov.entries.items.len;
    ov.sel = if (n > 1) (if (dir > 0) 1 else n - 1) else 0;
    ov.pos_from = @floatFromInt(ov.sel);
    ov.pos_to = ov.pos_from;
    ov.pos_start = 0;
    server.overview = ov;
    c.wlr_seat_pointer_clear_focus(server.seat);
    restackSwitcher(ov);
    wakeOutputs();
}

/// The Alt key came up: go to the chosen window.
pub fn confirmSwitcher() void {
    const ov = server.overview orelse return;
    if (ov.switcher == .off or ov.closing) return;
    if (ov.sel < ov.entries.items.len) closeOverview(ov.entries.items[ov.sel].t) else closeOverview(null);
}

pub fn overviewMotion() void {
    c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");
    updateOverviewHover();
}

/// A button press or release while the overview is up. Returns true: the client never sees it.
pub fn overviewButton(pressed: bool) bool {
    const ov = server.overview orelse return false;
    if (ov.closing) return true;
    const px: i32 = @intFromFloat(server.cursor.*.x);
    const py: i32 = @intFromFloat(server.cursor.*.y);
    if (pressed) {
        ov.press = ov.entryAt(px, py);
        if (ov.press == null and !ov.expo) closeOverview(null);
        if (ov.press == null and ov.expo and ov.tiles.at(server.ws.count, px, py) == null) closeOverview(null);
        wakeOutputs();
        return true;
    }
    const pressed_entry = ov.press;
    ov.press = null;
    if (ov.expo) {
        const tile = ov.tiles.at(server.ws.count, px, py);
        if (pressed_entry) |pi| {
            const e = &ov.entries.items[pi];
            if (tile != null and tile.? != e.tile) {
                // Dropped on another workspace: the window moves there and the overview stays up.
                const t = e.t;
                t.sticky = false;
                setWorkspace(t, tile.?);
                for (ov.entries.items) |*o| {
                    if (o.t != t and t.group != 0 and o.t.group == t.group) o.tile = tile.?;
                }
                e.tile = tile.?;
                e.target = ov.tiles.place(ov.screen, tile.?, e.x, e.y);
                updateOverviewHover();
                return true;
            }
            closeOverview(e.t);
            return true;
        }
        if (tile) |ti| {
            ov.hover_tile = ti;
            closeOverview(null);
        }
        return true;
    }
    if (pressed_entry) |pi| closeOverview(ov.entries.items[pi].t);
    return true;
}

/// A key while the overview is up (Escape closes it, Return picks the window under the pointer).
pub fn overviewKey(sym: c.xkb_keysym_t) void {
    const ov = server.overview orelse return;
    if (sym == c.XKB_KEY_Escape) {
        closeOverview(null);
    } else if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) {
        if (ov.hover) |i| closeOverview(ov.entries.items[i].t) else closeOverview(null);
    }
}
