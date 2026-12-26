// SPDX-License-Identifier: GPL-2.0-or-later
//! The pointer: motion, buttons, constraints and shake to find.

const developer = @import("developer.zig");
const main = @import("main.zig");
const CursorMode = main.CursorMode;
const Toplevel = main.Toplevel;
const windowanim = @import("windowanim.zig");
const composable = main.composable;
const addRipple = @import("windowanim.zig").addRipple;
const arrange = main.arrange;
const bringForward = main.bringForward;
const c = main.c;
const corners_mod = main.corners_mod;
const currentMs = main.currentMs;
const finishGesture = main.finishGesture;
const focus = main.focus;
const focusLayer = main.focusLayer;
const geometryOf = main.geometryOf;
const gpa = main.gpa;
const heldBack = main.heldBack;
const input_settings = main.input_settings;
const keyboardEnter = main.keyboardEnter;
const keys = main.keys;
const kiosk = &main.kiosk;
const layout = main.layout;
const listen = main.listen;
const moveDragIcon = main.moveDragIcon;
const moveWindow = main.moveWindow;
const noteActivity = main.noteActivity;
const onActiveWorkspace = main.onActiveWorkspace;
const otherWindows = main.otherWindows;
const outputAt = main.outputAt;
const overviewButton = @import("overviewui.zig").overviewButton;
const overviewMotion = @import("overviewui.zig").overviewMotion;
const paintPoint = @import("windowanim.zig").paintPoint;
const perform = main.perform;
const screenArea = main.screenArea;
const outputOf = main.outputOf;
const place = main.place;
const place_mod = main.place_mod;
const rectF = @import("windowanim.zig").rectF;
const restackFullscreen = main.restackFullscreen;
const restore = main.restore;
const runCommand = main.runCommand;
const server = &main.server;
const setMaximized = main.setMaximized;
const shelfAt = main.shelfAt;
const snapTo = main.snapTo;
const sparks_mod = main.sparks_mod;
const std = main.std;
const decor = main.decor;
const titlebar = @import("titlebar.zig");
const superHeld = main.superHeld;
const toggleShelf = main.toggleShelf;
const unlisten = main.unlisten;
const updateOpacify = main.updateOpacify;
const wakeOutputs = main.wakeOutputs;
const windowAt = main.windowAt;
const wobble_mod = main.wobble_mod;
const workArea = main.workArea;
const workAreaOf = main.workAreaOf;

// ---- pointer -------------------------------------------------------------------------------------------------

/// The pointer's picture for a drag: the arrow of the edge or corner being pulled, or the closed hand for a move.
pub fn grabCursorName(mode: CursorMode, edges: u32) [:0]const u8 {
    if (mode != .resize) return "grabbing";
    const top = edges & c.WLR_EDGE_TOP != 0;
    const bottom = edges & c.WLR_EDGE_BOTTOM != 0;
    const left = edges & c.WLR_EDGE_LEFT != 0;
    const right = edges & c.WLR_EDGE_RIGHT != 0;
    if (top and left) return "nw-resize";
    if (top and right) return "ne-resize";
    if (bottom and left) return "sw-resize";
    if (bottom and right) return "se-resize";
    if (top) return "n-resize";
    if (bottom) return "s-resize";
    if (left) return "w-resize";
    if (right) return "e-resize";
    return "default";
}

pub fn resetCursorMode() void {
    if (server.grabbed) |t| {
        if (t.wobble) |w| w.held = null;
    }
    if (server.cursor_mode != .passthrough and !server.shake_hidden) {
        // The program under the pointer gives its own picture again when the pointer enters it anew.
        c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");
        c.wlr_seat_pointer_clear_focus(server.seat);
    }
    server.cursor_mode = .passthrough;
    server.grabbed = null;
    // A window dragged to another screen may uncover a fullscreen one, or cover it.
    restackFullscreen();
    hideSnapPreview();
}

pub fn hideSnapPreview() void {
    server.snap_target = null;
    server.snap_hit = null;
    server.overlay_on = false;
    if (server.snap_preview) |r| c.wlr_scene_node_set_enabled(&r.*.node, false);
    if (server.overlay_tree) |t| c.wlr_scene_node_set_enabled(&t.node, false);
}

pub fn outputBoxAtCursor() layout.Rect {
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    const out = c.wlr_output_layout_output_at(server.output_layout, server.cursor.*.x, server.cursor.*.y);
    c.wlr_output_layout_get_box(server.output_layout, out, &box);
    return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
}

pub fn sceneRect(parent: *c.wlr_scene_tree, r: layout.Rect, color: [4]f32) ?*c.wlr_scene_rect {
    const rect = c.wlr_scene_rect_create(parent, r.w, r.h, &color) orelse return null;
    c.wlr_scene_node_set_position(&rect.*.node, r.x, r.y);
    return rect;
}

pub const zone_idle = [4]f32{ 0.55, 0.57, 0.62, 1 };
pub const zone_hover = [4]f32{ 0.21, 0.52, 0.89, 1 };

/// The card of layouts at the top of the screen, drawn from scene rectangles (built again when the output changes).
pub fn showOverlay(box: layout.Rect, hover: ?layout.ZoneIndex) void {
    if (server.overlay_tree != null and !std.meta.eql(server.overlay_box, box)) {
        c.wlr_scene_node_destroy(&server.overlay_tree.?.node);
        server.overlay_tree = null;
        server.overlay_zones = std.mem.zeroes([layout.snap_layouts.len][4]?*c.wlr_scene_rect);
    }
    if (server.overlay_tree == null) {
        const tree = c.wlr_scene_tree_create(server.trees[3]) orelse return;
        const card = layout.overlayCard(box);
        _ = sceneRect(tree, card, .{ 0.09, 0.09, 0.11, 0.95 });
        for (layout.snap_layouts, 0..) |l, i| {
            if (!layout.isShown(i)) continue;
            _ = sceneRect(tree, layout.overlayCell(card, i), .{ 0.16, 0.16, 0.19, 1 });
            for (l, 0..) |_, j| server.overlay_zones[i][j] = sceneRect(tree, layout.overlayZone(card, i, j), zone_idle);
        }
        server.overlay_tree = tree;
        server.overlay_box = box;
    }
    const tree = server.overlay_tree.?;
    c.wlr_scene_node_set_enabled(&tree.node, true);
    c.wlr_scene_node_raise_to_top(&tree.node);
    for (layout.snap_layouts, 0..) |l, i| {
        if (!layout.isShown(i)) continue;
        for (l, 0..) |_, j| {
            const rect = server.overlay_zones[i][j] orelse continue;
            const hot = if (hover) |h| h.i == i and h.j == j else false;
            c.wlr_scene_rect_set_color(rect, if (hot) &zone_hover else &zone_idle);
        }
    }
}

/// While a window is dragged: the layout card when the pointer is at the top of the screen, and the outline of
/// where the window would go if it were let go now (an edge, a corner, or the zone under the pointer).
pub fn updateSnapPreview() void {
    if (!server.edge_snap) return;
    const box = outputBoxAtCursor();
    const x: i32 = @intFromFloat(server.cursor.*.x);
    const y: i32 = @intFromFloat(server.cursor.*.y);
    const drop = layout.dropTarget(box, x, y, server.overlay_on, server.snap_layouts);
    server.overlay_on = drop.overlay;
    server.snap_hit = if (drop.overlay) layout.overlayZoneAt(box, x, y) else null;
    if (drop.overlay) showOverlay(box, layout.overlayZoneAt(box, x, y)) else if (server.overlay_tree) |t| c.wlr_scene_node_set_enabled(&t.node, false);

    const target = drop.target orelse {
        server.snap_target = null;
        if (server.snap_preview) |r| c.wlr_scene_node_set_enabled(&r.*.node, false);
        return;
    };
    if (server.snap_target != null and std.meta.eql(server.snap_target.?, target)) {
        // The card stays above the outline.
        if (server.overlay_tree) |t| if (drop.overlay) c.wlr_scene_node_raise_to_top(&t.node);
        return;
    }
    server.snap_target = target;
    const area = workAreaOf(outputAt(server.cursor.*.x, server.cursor.*.y));
    const rect = switch (target) {
        .region => |r| layout.regionRect(area, r),
        .maximize => area,
    };
    if (server.snap_preview == null) {
        // Premultiplied: a 30% blue over whatever is below.
        const tint = [4]f32{ 0.063, 0.156, 0.267, 0.30 };
        server.snap_preview = c.wlr_scene_rect_create(server.trees[3], rect.w, rect.h, &tint);
    }
    const preview = server.snap_preview orelse return;
    const was_shown = preview.*.node.enabled;
    server.snap_goal = rect;
    if (server.effects.animations and composable()) {
        // The outline grows out of the window being dragged and then follows the target, as in Windows 11.
        if (!was_shown) {
            server.snap_shown = if (server.grabbed) |g| rectF(geometryOf(g)) else rectF(rect);
            server.snap_ms = currentMs();
        }
        if (!server.snap_gliding) {
            server.snap_gliding = true;
            server.animating += 1;
        }
        showSnapRect(preview, server.snap_shown);
        windowanim.wakeOutputs();
    } else {
        showSnapRect(preview, rectF(rect));
    }
    c.wlr_scene_node_set_enabled(&preview.*.node, true);
    c.wlr_scene_node_raise_to_top(&preview.*.node);
    if (server.overlay_tree) |t| if (drop.overlay) c.wlr_scene_node_raise_to_top(&t.node);
}

fn showSnapRect(preview: *c.wlr_scene_rect, r: [4]f32) void {
    const w: i32 = @max(1, @as(i32, @intFromFloat(@round(r[2]))));
    const h: i32 = @max(1, @as(i32, @intFromFloat(@round(r[3]))));
    c.wlr_scene_rect_set_size(preview, w, h);
    c.wlr_scene_node_set_position(&preview.*.node, @intFromFloat(@round(r[0])), @intFromFloat(@round(r[1])));
}

/// Called before each frame: moves the snap outline a part of the way to where a drop would go (ease-out, the
/// same speed at any frame rate), and lets go of its hold on the frames once it has arrived or is not shown.
pub fn stepSnapPreview(now: u32) void {
    if (!server.snap_gliding) return;
    const stop = blk: {
        const preview = server.snap_preview orelse break :blk true;
        if (server.snap_target == null or !preview.*.node.enabled) break :blk true;
        const dt: f32 = @floatFromInt(@min(now -% server.snap_ms, 100));
        server.snap_ms = now;
        const k = 1 - @exp(-dt / 55.0);
        const goal = rectF(server.snap_goal);
        var settled = true;
        for (&server.snap_shown, goal) |*v, g| {
            v.* += (g - v.*) * k;
            if (@abs(g - v.*) >= 1) settled = false else v.* = g;
        }
        showSnapRect(preview, server.snap_shown);
        break :blk settled;
    };
    if (stop) {
        server.snap_gliding = false;
        if (server.animating > 0) server.animating -= 1;
    }
}

/// The button was let go after a drag: a window dropped on a screen edge snaps there.
pub fn finishMove() void {
    if (server.cursor_mode != .move) return;
    const t = server.grabbed orelse return;
    // Where the drag left it: once, at the end, is enough for an X11 program.
    moveWindow(t, t.tree.*.node.x, t.tree.*.node.y);
    const target = server.snap_target orelse return;
    switch (target) {
        .region => |region| snapTo(t, region),
        .maximize => setMaximized(t, true),
    }
    // Dropped on a zone of the layout card: the other windows are offered for the zones still empty.
    if (server.snap_hit) |hit| {
        const box = server.overlay_box;
        const area = workAreaOf(outputAt(server.cursor.*.x, server.cursor.*.y));
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "dkde-snap --assist {d},{d},{d},{d},{d},{d}", .{ hit.i, hit.j, area.x - box.x, area.y - box.y, area.w, area.h }) catch return;
        runCommand(line);
    }
}

/// Takes a maximized window back to its earlier size, moved under the pointer if it would not be there, and
/// returns where it was put (the program has not taken the new size yet).
pub fn unmaximizeUnderPointer(t: *Toplevel) layout.Rect {
    var r = t.before orelse geometryOf(t);
    const cx = std.math.lossyCast(i32, server.cursor.*.x);
    const cy = std.math.lossyCast(i32, server.cursor.*.y);
    if (cx < r.x or cx >= r.x + r.w or cy < r.y or cy >= r.y + r.h) {
        r.x = cx - @divTrunc(r.w, 2);
        r.y = cy - @divTrunc(r.h, 2);
    }
    setMaximized(t, false);
    if (titlebar.dragging and titlebar.barHeight(t) > 0) r = decor.underPointer(r, cx, cy);
    place(t, r);
    return r;
}

/// The window a button is held down on (compared only, never used through): see `beginGrab`.
pub var pressed_on: ?*Toplevel = null;
/// A button is held down on some surface (a window, a panel, a launcher or a popup), which keeps the pointer.
pub var button_held = false;

pub fn beginGrab(t: *Toplevel, mode: CursorMode, edges: u32) void {
    // An unmapped window is in none of the lists that forget a grab on it. Under the lock nothing is dragged.
    if (!t.listed or server.locked) return;
    // Only the window that has the pointer may start a grab: the one under it, or the one the button was
    // pressed on. A pointer thrown out of the window in one movement has left it by the time the client
    // asks to be moved, and the drag still belongs to that window.
    const focused = server.seat.*.pointer_state.focused_surface;
    const has_pointer = focused != null and t.surf() != null and t.surf().? == c.wlr_surface_get_root_surface(focused);
    if (!has_pointer and pressed_on != t) return;
    // A fullscreen window has nowhere to go. A maximized one is let out first, under the pointer.
    if (t.fullscreen) return;
    var size = t.contentSize();
    if (t.maximized) {
        t.unsnap = null;
        const r = unmaximizeUnderPointer(t);
        size = .{ .w = r.w, .h = r.h - titlebar.barHeight(t) };
    } else if (mode == .move and t.unsnap != null) {
        // A snapped window taken by its title gets back the size it had, under the pointer where it was held.
        const u = t.unsnap.?;
        t.unsnap = null;
        const g = geometryOf(t);
        const cx = std.math.lossyCast(i32, server.cursor.*.x);
        const held: f64 = if (g.w > 0) @as(f64, @floatFromInt(cx - g.x)) / @as(f64, @floatFromInt(g.w)) else 0.5;
        var r = u;
        r.x = cx - @as(i32, @intFromFloat(held * @as(f64, @floatFromInt(r.w))));
        r.y = g.y;
        place(t, r);
        windowanim.startGlide(t, g);
        size = .{ .w = r.w, .h = r.h - titlebar.barHeight(t) };
    } else if (mode != .move) {
        t.unsnap = null;
    }
    server.grabbed = t;
    server.cursor_mode = mode;
    // While it is dragged the pointer shows what is being done (the program that had the pointer is not asked).
    if (!server.shake_hidden) c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, grabCursorName(mode, edges));
    const cursor = server.cursor;
    if (mode == .move) {
        server.grab_x = cursor.*.x - @as(f64, @floatFromInt(t.tree.*.node.x));
        server.grab_y = cursor.*.y - @as(f64, @floatFromInt(t.tree.*.node.y));
        if (server.effects.wobbly and server.gfx != null) {
            var g = geometryOf(t);
            g.w = size.w;
            g.h = size.h + titlebar.barHeight(t);
            if (t.wobble == null) {
                if (gpa.create(wobble_mod.Wobble)) |w| {
                    const r = rectF(g);
                    w.* = wobble_mod.Wobble.init(r[0], r[1], r[2], r[3]);
                    w.params = wobble_mod.paramsFor(server.effects.wobble_stiffness, server.effects.wobble_friction);
                    t.wobble = w;
                } else |_| {}
            }
            if (t.wobble) |w| w.held = .{
                @floatCast(std.math.clamp(server.grab_x / @as(f64, @floatFromInt(@max(g.w, 1))), 0, 1)),
                @floatCast(std.math.clamp(server.grab_y / @as(f64, @floatFromInt(@max(g.h, 1))), 0, 1)),
            };
        }
    } else {
        const geo = size;
        const border_x = @as(f64, @floatFromInt(t.tree.*.node.x)) + (if (edges & c.WLR_EDGE_RIGHT != 0) @as(f64, @floatFromInt(geo.w)) else 0);
        const border_y = @as(f64, @floatFromInt(t.tree.*.node.y)) + (if (edges & c.WLR_EDGE_BOTTOM != 0) @as(f64, @floatFromInt(geo.h)) else 0);
        server.grab_x = cursor.*.x - border_x;
        server.grab_y = cursor.*.y - border_y;
        server.grab_box = .{ .x = 0, .y = 0, .width = geo.w, .height = geo.h };
        server.grab_box.x = t.tree.*.node.x;
        server.grab_box.y = t.tree.*.node.y;
        server.resize_edges = edges;
    }
    // The drag starts on the first motion after the press. A pointer thrown at the top of the screen in
    // one movement has already arrived by then and no motion follows, so the edge is checked now: let go,
    // and the window maximizes (or snaps) as it does when the pointer is moved in small steps.
    if (mode == .move) updateSnapPreview();
}

// ---- pointer constraints, relative motion and activation (games, launchers) --------------------------------------
//
// A game that grabs the mouse (mouse-look) asks for a lock or a confinement of the pointer to its window and
// reads relative motion; Proton and SDL ask the same through Xwayland. Without these the camera does not move.

pub var relative_pointer: ?*c.wlr_relative_pointer_manager_v1 = null;
pub var pointer_constraints: ?*c.wlr_pointer_constraints_v1 = null;
pub var new_constraint_listener: c.wl_listener = std.mem.zeroes(c.wl_listener);
pub var activation_listener: c.wl_listener = std.mem.zeroes(c.wl_listener);
/// The constraint in force: its surface has the pointer.
pub var constraint_active: ?*c.wlr_pointer_constraint_v1 = null;
/// Where the surface under the pointer has its origin in layout coordinates (cursor minus the surface position).
pub var focus_origin: [2]f64 = .{ 0, 0 };

pub const Constraint = struct {
    constraint: *c.wlr_pointer_constraint_v1,
    destroy: c.wl_listener = undefined,

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Constraint = @fieldParentPtr("destroy", listener.?);
        // The client let go (or went): the pointer goes where it said it would be, if it said.
        if (constraint_active == self.constraint) {
            releaseHint(self.constraint);
            constraint_active = null;
        }
        unlisten(&self.destroy);
        gpa.destroy(self);
    }
};

pub fn onNewConstraint(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const constraint: *c.wlr_pointer_constraint_v1 = @ptrCast(@alignCast(data));
    const tracker = gpa.create(Constraint) catch return;
    tracker.* = .{ .constraint = constraint };
    listen(&constraint.events.destroy, &tracker.destroy, Constraint.onDestroy);
    // Already has the pointer: in force at once; otherwise when the pointer enters it.
    const focused = server.seat.*.pointer_state.focused_surface;
    if (focused != null and focused.? == constraint.surface) setConstraint(constraint);
}

/// After a lock ends, put the pointer where the client's cursor hint says (it draws its own cursor while locked).
pub fn releaseHint(constraint: *c.wlr_pointer_constraint_v1) void {
    if (constraint.type != c.WLR_POINTER_CONSTRAINT_V1_LOCKED or !constraint.current.cursor_hint.enabled) return;
    _ = c.wlr_cursor_warp(server.cursor, null, focus_origin[0] + constraint.current.cursor_hint.x, focus_origin[1] + constraint.current.cursor_hint.y);
}

/// A pointer constraint may hold only for a window that has the keyboard and can be seen: otherwise a program
/// the user never switched to could trap the pointer, and a lock would outlive a workspace switch or a minimize.
pub fn constraintMayHold(has_keyboard: bool, window_visible: bool) bool {
    return has_keyboard and window_visible;
}

test "a pointer constraint needs the keyboard and a visible window" {
    try std.testing.expect(constraintMayHold(true, true));
    try std.testing.expect(!constraintMayHold(false, true));
    try std.testing.expect(!constraintMayHold(true, false));
}

pub fn constraintAllowed(constraint: *c.wlr_pointer_constraint_v1) bool {
    const root = c.wlr_surface_get_root_surface(constraint.surface);
    const kb = server.seat.*.keyboard_state.focused_surface;
    const has_keyboard = kb != null and c.wlr_surface_get_root_surface(kb) == root;
    var visible = true;
    for (server.toplevels.items) |t| {
        if (t.surf() == @as(?*c.wlr_surface, root)) {
            visible = !t.minimized and onActiveWorkspace(t);
            break;
        }
    }
    return constraintMayHold(has_keyboard, visible);
}

/// Makes `next` the constraint in force (null: none), telling the client whose pointer is freed or held.
pub fn setConstraint(requested: ?*c.wlr_pointer_constraint_v1) void {
    const next = if (requested) |r| (if (constraintAllowed(r)) r else null) else null;
    if (constraint_active == next) return;
    if (constraint_active) |old| {
        // A oneshot constraint is destroyed and freed inside send_deactivated: the hint is read before, and
        // `old` is not the one in force while our destroy listener runs, so the pointer is warped once.
        constraint_active = null;
        releaseHint(old);
        c.wlr_pointer_constraint_v1_send_deactivated(old);
    }
    constraint_active = next;
    if (next) |n| c.wlr_pointer_constraint_v1_send_activated(n);
}

/// The surface that has the pointer is the one a constraint (if it asked for one) applies to.
pub fn syncConstraint(surface: ?*c.wlr_surface) void {
    const manager = pointer_constraints orelse return;
    const found = if (surface) |sf| c.wlr_pointer_constraints_v1_constraint_for_surface(manager, sf, server.seat) else null;
    setConstraint(found);
}

/// Applies the constraint in force to a motion by (dx, dy). Returns true when the pointer must stay where
/// it is (locked); a confinement shortens the motion to what stays inside its region.
pub fn constrainMotion(dx: *f64, dy: *f64) bool {
    const constraint = constraint_active orelse return false;
    if (server.cursor_mode != .passthrough or server.locked) return false;
    // The window lost the keyboard, was minimized or left the workspace: the pointer is free again.
    if (!constraintAllowed(constraint)) {
        setConstraint(null);
        return false;
    }
    const focused = server.seat.*.pointer_state.focused_surface;
    if (focused == null or focused.? != constraint.surface) return false;
    if (constraint.type == c.WLR_POINTER_CONSTRAINT_V1_LOCKED) return true;
    const sx = server.cursor.*.x - focus_origin[0];
    const sy = server.cursor.*.y - focus_origin[1];
    var cx: f64 = sx;
    var cy: f64 = sy;
    if (c.wlr_region_confine(&constraint.region, sx, sy, sx + dx.*, sy + dy.*, &cx, &cy)) {
        dx.* = cx - sx;
        dy.* = cy - sy;
    }
    return false;
}

/// A program asks to be brought forward (a launcher after a click, a notification, a second start of an app):
/// only with a token that came from input (it names a seat), so a program cannot raise itself unasked.
pub fn onActivationRequest(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_xdg_activation_v1_request_activate_event = @ptrCast(@alignCast(data));
    const token = event.token;
    if (server.locked or token.*.seat == null or token.*.surface == null) return;
    // The serial must be one the token's maker really received from input: wlroots only stores it.
    const maker = c.wl_resource_get_client(token.*.surface.*.resource);
    const seat_client = c.wlr_seat_client_for_wl_client(token.*.seat, maker) orelse return;
    if (!c.wlr_seat_client_validate_event_serial(seat_client, token.*.serial)) return;
    const root = c.wlr_surface_get_root_surface(event.surface);
    for (server.toplevels.items) |t| {
        if (t.surf() == @as(?*c.wlr_surface, root)) {
            bringForward(t);
            return;
        }
    }
}

// ---- shake to find the pointer ----------------------------------------------------------------------------------

/// The pointer's picture as a buffer the scene can draw at any size.
pub const CursorBuf = struct {
    base: c.wlr_buffer,
    pixels: []u8,
    stride: usize,
    hot_x: f32,
    hot_y: f32,
};

pub fn cursorBufDestroy(buffer: [*c]c.wlr_buffer) callconv(.c) void {
    const self: *CursorBuf = @fieldParentPtr("base", @as(*c.wlr_buffer, @ptrCast(buffer)));
    c.wlr_buffer_finish(&self.base);
    gpa.free(self.pixels);
    gpa.destroy(self);
}

pub fn cursorBufBegin(buffer: [*c]c.wlr_buffer, _: u32, data: [*c]?*anyopaque, format: [*c]u32, stride: [*c]usize) callconv(.c) bool {
    const self: *CursorBuf = @fieldParentPtr("base", @as(*c.wlr_buffer, @ptrCast(buffer)));
    data.* = self.pixels.ptr;
    format.* = 0x34325241; // DRM_FORMAT_ARGB8888 ('AR24')
    stride.* = self.stride;
    return true;
}

pub fn cursorBufEnd(_: [*c]c.wlr_buffer) callconv(.c) void {}

pub const cursor_buf_impl: c.wlr_buffer_impl = .{
    .destroy = cursorBufDestroy,
    .get_dmabuf = null,
    .get_shm = null,
    .begin_data_ptr_access = cursorBufBegin,
    .end_data_ptr_access = cursorBufEnd,
};

/// How many times larger the theme is asked for, to get the largest picture it has for the enlarged pointer.
pub const shake_theme_scale = 8;

pub fn shakeImage() ?*CursorBuf {
    if (server.shake_img) |b| return b;
    // The manager only has the sizes it was asked to load; without this there is no big picture at all.
    if (!c.wlr_xcursor_manager_load(server.cursor_mgr, shake_theme_scale)) {
        developer.log(.pointer, "dkde-compositor", "shake: the pointer theme has no large size", .{});
        return null;
    }
    const xc = c.wlr_xcursor_manager_get_xcursor(server.cursor_mgr, "default", shake_theme_scale) orelse return null;
    if (xc.*.image_count == 0) return null;
    const img = xc.*.images[0];
    const w: usize = img.*.width;
    const h: usize = img.*.height;
    if (w == 0 or h == 0) return null;
    const buf = gpa.create(CursorBuf) catch return null;
    const pixels = gpa.dupe(u8, img.*.buffer[0 .. w * h * 4]) catch {
        gpa.destroy(buf);
        return null;
    };
    buf.* = .{ .base = undefined, .pixels = pixels, .stride = w * 4, .hot_x = @floatFromInt(img.*.hotspot_x), .hot_y = @floatFromInt(img.*.hotspot_y) };
    c.wlr_buffer_init(&buf.base, &cursor_buf_impl, @intCast(w), @intCast(h));
    server.shake_img = buf;
    return buf;
}

/// wlroots 0.20 takes the pointer's picture as a buffer; 0.19 takes its pixels.
const xwayland_cursor_takes_buffer = @typeInfo(@TypeOf(c.wlr_xwayland_set_cursor)).@"fn".param_types.len == 4;

/// Gives Xwayland the default pointer. An X program that sets no pointer of its own (many do not) shows the
/// root window's, and with nothing set there that is no pointer at all over its window.
pub fn setXwaylandCursor() void {
    const xw = server.xwayland orelse return;
    const xc = c.wlr_xcursor_manager_get_xcursor(server.cursor_mgr, "default", 1) orelse return;
    if (xc.*.image_count == 0) return;
    const img = xc.*.images[0];
    const w: usize = img.*.width;
    const h: usize = img.*.height;
    if (w == 0 or h == 0) return;
    if (comptime xwayland_cursor_takes_buffer) {
        const buf = gpa.create(CursorBuf) catch return;
        const pixels = gpa.dupe(u8, img.*.buffer[0 .. w * h * 4]) catch {
            gpa.destroy(buf);
            return;
        };
        buf.* = .{ .base = undefined, .pixels = pixels, .stride = w * 4, .hot_x = @floatFromInt(img.*.hotspot_x), .hot_y = @floatFromInt(img.*.hotspot_y) };
        c.wlr_buffer_init(&buf.base, &cursor_buf_impl, @intCast(w), @intCast(h));
        // Xwayland copies it; the buffer is ours to let go.
        c.wlr_xwayland_set_cursor(xw, &buf.base, @intCast(img.*.hotspot_x), @intCast(img.*.hotspot_y));
        c.wlr_buffer_drop(&buf.base);
    } else {
        c.wlr_xwayland_set_cursor(xw, img.*.buffer, @intCast(w * 4), @intCast(w), @intCast(h), @intCast(img.*.hotspot_x), @intCast(img.*.hotspot_y));
    }
}

pub fn neverAcceptsInput(_: [*c]c.wlr_scene_buffer, _: [*c]f64, _: [*c]f64) callconv(.c) bool {
    return false;
}

/// The most the pointer may grow: the configured size, or a third of the height of the display it is on.
fn shakeLimit(x: f64, y: f64) f32 {
    if (input_settings.shake_size != 0) return @floatFromInt(input_settings.shake_size);
    const output = c.wlr_output_layout_output_at(server.output_layout, x, y) orelse return 40;
    var width: c_int = 0;
    var height: c_int = 0;
    c.wlr_output_effective_resolution(output, &width, &height);
    const own: f32 = @floatFromInt(@max(server.cursor_mgr.*.size, 24));
    return @max(2, @as(f32, @floatFromInt(height)) / 3 / own);
}

pub fn shakeTick(_: ?*anyopaque) callconv(.c) c_int {
    shakeUpdate(currentMs());
    return 0;
}

/// Draws the pointer at the size the shaking has made it; puts the real one back when it is down to its own.
pub fn shakeUpdate(now: u32) void {
    if (!input_settings.shake_to_find) return;
    const s = server.shake.step(now);
    if (s <= 1) {
        if (server.shake_hidden) shakeEnd();
        return;
    }
    const img = shakeImage() orelse return;
    if (server.shake_node == null) {
        const node = c.wlr_scene_buffer_create(&server.scene.*.tree, &img.base) orelse return;
        // The enlarged picture is only a picture: clicks go to what is under it.
        node.*.point_accepts_input = neverAcceptsInput;
        server.shake_node = node;
    }
    const node = server.shake_node.?;
    // Measured against the ordinary picture: a theme may have nothing as large as was asked for.
    const own = c.wlr_xcursor_manager_get_xcursor(server.cursor_mgr, "default", 1);
    const own_h: f32 = if (own != null and own.*.image_count > 0) @floatFromInt(own.*.images[0].*.height) else 24;
    const k = s * own_h / @as(f32, @floatFromInt(img.base.height));
    const w: f32 = @as(f32, @floatFromInt(img.base.width)) * k;
    const h: f32 = @as(f32, @floatFromInt(img.base.height)) * k;
    c.wlr_scene_buffer_set_dest_size(node, @intFromFloat(@max(w, 1)), @intFromFloat(@max(h, 1)));
    c.wlr_scene_node_set_position(&node.*.node, @intFromFloat(server.cursor.*.x - img.hot_x * k), @intFromFloat(server.cursor.*.y - img.hot_y * k));
    c.wlr_scene_node_set_enabled(&node.*.node, true);
    c.wlr_scene_node_raise_to_top(&node.*.node);
    if (!server.shake_hidden) {
        server.shake_hidden = true;
        developer.log(.pointer, "dkde-compositor", "shake: showing the large pointer", .{});
        c.wlr_cursor_unset_image(server.cursor);
    }
    // Back again in a moment, to shrink it as time passes.
    if (server.shake_timer == null) server.shake_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(server.display), shakeTick, null);
    if (server.shake_timer) |tm| _ = c.wl_event_source_timer_update(tm, 16);
}

pub fn shakeEnd() void {
    if (server.shake_hidden) developer.log(.pointer, "dkde-compositor", "shake: large pointer put away", .{});
    server.shake_hidden = false;
    if (server.shake_node) |n| c.wlr_scene_node_set_enabled(&n.*.node, false);
    c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");
    // The program under the pointer gives its own picture again when the pointer enters it anew.
    c.wlr_seat_pointer_clear_focus(server.seat);
}

/// The action for a hot corner, if one is set.
pub fn cornerAction(corner: corners_mod.Corner) ?keys.Action {
    for (server.corner_actions) |e| {
        if (std.mem.eql(u8, e.key, corner.key())) return keys.parseAction(e.action);
    }
    return null;
}

pub fn cornerTick(_: ?*anyopaque) callconv(.c) c_int {
    cornerCheck();
    return 0;
}

/// Runs the action of the corner the pointer has waited in, and asks to be called again while it is still waiting.
pub fn cornerCheck() void {
    if (server.corner_actions.len == 0 or server.locked) return;
    const now = currentMs();
    if (server.corner_track.due(now, server.corner_delay_ms)) |corner| {
        if (cornerAction(corner)) |action| perform(action);
    }
}

/// The pointer moved: is it in a corner, and for how long?
pub fn cornerMotion() void {
    if (server.corner_actions.len == 0) return;
    const cursor = server.cursor;
    var found: ?corners_mod.Corner = null;
    if (c.wlr_output_layout_output_at(server.output_layout, cursor.*.x, cursor.*.y)) |out| {
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, out, &box);
        found = corners_mod.at(cursor.*.x, cursor.*.y, @floatFromInt(box.x), @floatFromInt(box.y), @floatFromInt(box.width), @floatFromInt(box.height));
        // A corner that touches another screen is not the edge of the desktop.
        if (found != null and c.wlr_output_layout_output_at(server.output_layout, cursor.*.x + (if (found.? == .top_right or found.? == .bottom_right) @as(f64, 4) else -4), cursor.*.y) != null) found = null;
    }
    const now = currentMs();
    server.corner_track.enter(now, found);
    if (found == null) return;
    if (server.corner_delay_ms == 0) return cornerCheck();
    if (server.corner_timer == null) server.corner_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(server.display), cornerTick, null);
    if (server.corner_timer) |tm| _ = c.wl_event_source_timer_update(tm, @intCast(server.corner_delay_ms + 5));
}

pub fn processCursorMotion(time: u32) void {
    const cursor = server.cursor;
    moveDragIcon();
    cornerMotion();
    if (input_settings.shake_to_find and !server.locked) {
        server.shake.max_scale = shakeLimit(cursor.*.x, cursor.*.y);
        const now = currentMs();
        server.shake.motion(now, @floatCast(cursor.*.x), @floatCast(cursor.*.y));
        shakeUpdate(now);
    }
    if (server.zoom_now > 1.001) wakeOutputs();
    if (server.locked or server.overview != null) titlebar.cancel();
    if (server.overview != null and !server.locked) {
        overviewMotion();
        return;
    }
    if (server.gesture_on) {
        server.gesture_pts.append(gpa, .{ @floatCast(cursor.*.x), @floatCast(cursor.*.y) }) catch {};
        wakeOutputs();
        return;
    }
    if (server.paint_on and !server.locked) {
        c.wlr_cursor_set_xcursor(cursor, server.cursor_mgr, "crosshair");
        if (server.paint_down) paintPoint();
        wakeOutputs();
        return;
    }
    if (server.gfx != null and (server.effects.pointer_trail != .none)) {
        if (server.sparks == null) server.sparks = sparks_mod.Sparks.init(@as(u64, currentMs()) | 1);
        const tx = cursor.*.x - server.trail_last[0];
        const ty = cursor.*.y - server.trail_last[1];
        // The first motion, or a jump from somewhere else, leaves no line across the screen.
        if (@abs(tx) < 400 and @abs(ty) < 400) server.sparks.?.trail(server.effects.pointer_trail, @floatCast(cursor.*.x), @floatCast(cursor.*.y), @floatCast(tx), @floatCast(ty));
        server.trail_last = .{ cursor.*.x, cursor.*.y };
        wakeOutputs();
    }
    if (server.effects.water and server.gfx != null) {
        const dx = cursor.*.x - server.ripple_last[0];
        const dy = cursor.*.y - server.ripple_last[1];
        if (dx * dx + dy * dy > 30 * 30) {
            server.ripple_last = .{ cursor.*.x, cursor.*.y };
            addRipple(currentMs());
            wakeOutputs();
        }
    }
    if (!server.locked and titlebar.motion()) return;
    switch (server.cursor_mode) {
        .move => {
            if (server.grabbed) |t| {
                var nx: i32 = @intFromFloat(cursor.*.x - server.grab_x);
                var ny: i32 = @intFromFloat(cursor.*.y - server.grab_y);
                if (server.snap_windows) {
                    var others: [64]layout.Rect = undefined;
                    const n = otherWindows(t, &others);
                    const size = t.contentSize();
                    const bar = titlebar.barHeight(t);
                    const meet = place_mod.magnet(decor.frame(.{ .x = nx, .y = ny, .w = size.w, .h = size.h }, bar), workArea(), others[0..n], 14);
                    nx = meet.x;
                    ny = meet.y + bar;
                }
                // A title bar is never dragged off the top of the screens.
                ny = decor.below(ny, titlebar.barHeight(t), screenArea().y);
                c.wlr_scene_node_set_position(&t.tree.*.node, nx, ny);
                updateSnapPreview();
            }
            return;
        },
        .resize => {
            if (server.grabbed) |t| {
                const border_x: i32 = @intFromFloat(cursor.*.x - server.grab_x);
                const border_y: i32 = @intFromFloat(cursor.*.y - server.grab_y);
                var new_left = server.grab_box.x;
                var new_right = server.grab_box.x + server.grab_box.width;
                var new_top = server.grab_box.y;
                var new_bottom = server.grab_box.y + server.grab_box.height;
                if (server.resize_edges & c.WLR_EDGE_TOP != 0) {
                    new_top = decor.below(border_y, titlebar.barHeight(t), workAreaOf(outputOf(t)).y);
                    if (new_top >= new_bottom) new_top = new_bottom - 1;
                } else if (server.resize_edges & c.WLR_EDGE_BOTTOM != 0) {
                    new_bottom = border_y;
                    if (new_bottom <= new_top) new_bottom = new_top + 1;
                }
                if (server.resize_edges & c.WLR_EDGE_LEFT != 0) {
                    new_left = border_x;
                    if (new_left >= new_right) new_left = new_right - 1;
                } else if (server.resize_edges & c.WLR_EDGE_RIGHT != 0) {
                    new_right = border_x;
                    if (new_right <= new_left) new_right = new_left + 1;
                }
                c.wlr_scene_node_set_position(&t.tree.*.node, new_left, new_top);
                if (t.xdg) |x| _ = c.wlr_xdg_toplevel_set_size(x, new_right - new_left, new_bottom - new_top);
                if (t.xs) |x| c.wlr_xwayland_surface_configure(x, @intCast(new_left), @intCast(new_top), @intCast(@max(new_right - new_left, 1)), @intCast(@max(new_bottom - new_top, 1)));
                titlebar.sync(t);
            }
            return;
        },
        .passthrough => {},
    }

    // A button held on a window keeps the pointer with that window until it is let go (the implicit grab):
    // a drag that leaves the window, a title bar thrown at the top of the screen in one movement, goes on
    // reaching it, with positions outside its edges. Without this it is told the pointer left and drops the drag.
    if (button_held and server.seat.*.pointer_state.focused_surface != null) {
        c.wlr_seat_pointer_notify_motion(server.seat, time, cursor.*.x - focus_origin[0], cursor.*.y - focus_origin[1]);
        return;
    }
    if (server.effects.opacify) updateOpacify(if (windowAt(cursor.*.x, cursor.*.y)) |h| h.toplevel else null);
    if (windowAt(cursor.*.x, cursor.*.y)) |hit| {
        focus_origin = .{ cursor.*.x - hit.sx, cursor.*.y - hit.sy };
        c.wlr_seat_pointer_notify_enter(server.seat, hit.surface, hit.sx, hit.sy);
        syncConstraint(hit.surface);
        c.wlr_seat_pointer_notify_motion(server.seat, time, hit.sx, hit.sy);
    } else {
        if (!server.shake_hidden) c.wlr_cursor_set_xcursor(cursor, server.cursor_mgr, "default");
        c.wlr_seat_pointer_clear_focus(server.seat);
        syncConstraint(null);
    }
}

pub fn onCursorMotion(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_pointer_motion_event = @ptrCast(@alignCast(data));
    if (heldBack(event.pointer)) return;
    // Relative motion goes to the program that asked for it, locked or not.
    if (relative_pointer) |rp| c.wlr_relative_pointer_manager_v1_send_relative_motion(rp, server.seat, @as(u64, event.time_msec) * 1000, event.delta_x, event.delta_y, event.unaccel_dx, event.unaccel_dy);
    var dx = event.delta_x;
    var dy = event.delta_y;
    if (constrainMotion(&dx, &dy)) return;
    c.wlr_cursor_move(server.cursor, &event.pointer.*.base, dx, dy);
    processCursorMotion(event.time_msec);
}

pub fn onCursorMotionAbsolute(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_pointer_motion_absolute_event = @ptrCast(@alignCast(data));
    if (heldBack(event.pointer)) return;
    // A locked pointer does not follow a device that reports positions (a tablet, a virtual machine's pointer).
    var none: f64 = 0;
    if (constraint_active != null and constrainMotion(&none, &none)) return;
    c.wlr_cursor_warp_absolute(server.cursor, &event.pointer.*.base, event.x, event.y);
    processCursorMotion(event.time_msec);
}

/// Is Alt down on any keyboard? (A machine can have several; the seat tracks only the last one used.)
pub fn altHeld() bool {
    for (server.keyboards.items) |k| {
        if (c.wlr_keyboard_get_modifiers(k.keyboard) & c.WLR_MODIFIER_ALT != 0) return true;
    }
    return false;
}

pub fn onCursorButton(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_pointer_button_event = @ptrCast(@alignCast(data));
    noteActivity();
    if (heldBack(event.pointer)) return;
    pointerButton(event);
}

/// A button of the pointer, or a pen standing in for one.
pub fn pointerButton(event: *const c.wlr_pointer_button_event) void {
    // Super held for a click or a drag is not a tap of Super.
    if (event.state == c.WL_POINTER_BUTTON_STATE_PRESSED) server.super_pending = false;
    if (server.locked) {
        // Only the lock screen is told of the click. It also gives the clicked lock surface the keyboard.
        if (event.state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
            if (windowAt(server.cursor.*.x, server.cursor.*.y)) |hit| keyboardEnter(c.wlr_surface_get_root_surface(hit.surface));
        }
        _ = c.wlr_seat_pointer_notify_button(server.seat, event.time_msec, event.button, event.state);
        // A button let go while locked ends the drag it began before.
        if (event.state == c.WL_POINTER_BUTTON_STATE_RELEASED) {
            pressed_on = null;
            button_held = false;
        }
        titlebar.cancel();
        return;
    }
    if (server.overview != null) {
        titlebar.cancel();
        _ = overviewButton(event.state == c.WL_POINTER_BUTTON_STATE_PRESSED);
        return;
    }
    if (server.effects.gestures and event.button == 0x111) {
        if (event.state == c.WL_POINTER_BUTTON_STATE_PRESSED and superHeld() and server.gesture_pts.items.len == 0) {
            server.gesture_on = true;
            server.gesture_pts.append(gpa, .{ @floatCast(server.cursor.*.x), @floatCast(server.cursor.*.y) }) catch {};
            c.wlr_seat_pointer_clear_focus(server.seat);
            return;
        }
        if (event.state == c.WL_POINTER_BUTTON_STATE_RELEASED and server.gesture_on) {
            finishGesture();
            return;
        }
    }
    if (server.effects.shelf and event.state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
        if (shelfAt(server.cursor.*.x, server.cursor.*.y)) |t| {
            toggleShelf(t);
            return;
        }
    }
    if (server.paint_on) {
        server.paint_down = event.state == c.WL_POINTER_BUTTON_STATE_PRESSED;
        if (server.paint_down) paintPoint();
        wakeOutputs();
        return;
    }
    if (event.state == c.WL_POINTER_BUTTON_STATE_PRESSED and server.gfx != null and server.effects.click_effect != .none) {
        if (server.sparks == null) server.sparks = sparks_mod.Sparks.init(@as(u64, currentMs()) | 1);
        server.sparks.?.burst(server.effects.click_effect, @floatCast(server.cursor.*.x), @floatCast(server.cursor.*.y));
        wakeOutputs();
    }
    c._wlr_log(c.WLR_DEBUG, "button %u state %d alt=%d keyboards=%d", event.button, @as(c_int, @intCast(event.state)), @as(c_int, @intFromBool(altHeld())), @as(c_int, @intCast(server.keyboards.items.len)));
    if (!(altHeld() and event.state == c.WL_POINTER_BUTTON_STATE_PRESSED) and titlebar.button(event)) return;
    // Alt + left button drags the window under the pointer, Alt + right button resizes it from the nearest corner;
    // the client never sees these clicks.
    if (kiosk.* == null and event.state == c.WL_POINTER_BUTTON_STATE_PRESSED and altHeld()) {
        const BTN_LEFT = 0x110;
        const BTN_RIGHT = 0x111;
        const under: ?*Toplevel = if (windowAt(server.cursor.*.x, server.cursor.*.y)) |hit| hit.toplevel else if (titlebar.at(server.cursor.*.x, server.cursor.*.y)) |found| found.t else null;
        if (under) |t| {
            // A fullscreen window has nowhere else to go: the click is the program's.
            if ((event.button == BTN_LEFT or event.button == BTN_RIGHT) and !t.fullscreen) {
                focus(t);
                // The pointer is on a title bar, which no surface has: the grab is allowed by this.
                pressed_on = t;
                // Moving or resizing a tiled window takes it out of the tiling.
                if (server.policy == .tiling and !t.floating) {
                    t.floating = true;
                    restore(t);
                    arrange();
                }
                if (event.button == BTN_LEFT) {
                    beginGrab(t, .move, 0);
                } else {
                    const box = geometryOf(t);
                    const mid_x = @as(f64, @floatFromInt(box.x)) + @as(f64, @floatFromInt(box.w)) / 2;
                    const mid_y = @as(f64, @floatFromInt(box.y)) + @as(f64, @floatFromInt(box.h)) / 2;
                    var edges: u32 = if (server.cursor.*.x < mid_x) c.WLR_EDGE_LEFT else c.WLR_EDGE_RIGHT;
                    edges |= if (server.cursor.*.y < mid_y) c.WLR_EDGE_TOP else c.WLR_EDGE_BOTTOM;
                    beginGrab(t, .resize, edges);
                }
                if (server.cursor_mode != .passthrough) return;
            }
        }
    }

    _ = c.wlr_seat_pointer_notify_button(server.seat, event.time_msec, event.button, event.state);
    if (event.state == c.WL_POINTER_BUTTON_STATE_RELEASED) {
        pressed_on = null;
        button_held = false;
        finishMove();
        resetCursorMode();
    } else if (windowAt(server.cursor.*.x, server.cursor.*.y)) |hit| {
        pressed_on = hit.toplevel;
        button_held = true;
        if (hit.toplevel) |t| focus(t);
        if (hit.layer) |ls| focusLayer(ls);
    }
}

pub fn onCursorAxis(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    server.super_pending = false;
    if (server.overview != null or server.paint_on) return;
    const event: *c.wlr_pointer_axis_event = @ptrCast(@alignCast(data));
    if (heldBack(event.pointer)) return;
    c.wlr_seat_pointer_notify_axis(server.seat, event.time_msec, event.orientation, event.delta, event.delta_discrete, event.source, event.relative_direction);
}

pub fn onCursorFrame(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    c.wlr_seat_pointer_notify_frame(server.seat);
}
