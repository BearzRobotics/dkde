// SPDX-License-Identifier: GPL-2.0-or-later
//! The screen lock (ext-session-lock-v1).

const main = @import("main.zig");
const c = main.c;
const destroyOverview = main.destroyOverview;
const gpa = main.gpa;
const listen = main.listen;
const refocus = main.refocus;
const resetCursorMode = main.resetCursorMode;
const server = &main.server;
const extras = @import("extras.zig");
const pointerinput = @import("pointerinput.zig");
const std = main.std;
const syncConstraint = main.syncConstraint;
const unlisten = main.unlisten;

// ---- screen lock (ext-session-lock-v1: swaylock, gtklock …) ---------------------------------------------------

pub const Lock = struct {
    lock: *c.wlr_session_lock_v1,
    /// `locked` has been sent.
    told: bool = false,
    new_surface: c.wl_listener = std.mem.zeroes(c.wl_listener),
    unlock: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    const onNewSurface = Lock_onNewSurface;
    const onUnlock = Lock_onUnlock;
    const onDestroy = Lock_onDestroy;
};

pub fn onNewLock(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const lock: *c.wlr_session_lock_v1 = @ptrCast(@alignCast(data));
    // One lock client at a time; but when the last one died without unlocking, another may take over.
    if (server.lock != null) {
        c._wlr_log(c.WLR_ERROR, "a second screen-lock program was refused");
        c.wlr_session_lock_v1_destroy(lock);
        return;
    }
    c._wlr_log(c.WLR_INFO, "screen locking");
    const self = gpa.create(Lock) catch {
        c.wlr_session_lock_v1_destroy(lock);
        return;
    };
    self.* = .{ .lock = lock };

    // A black cover over every output, above everything, before the lock is reported done.
    if (server.lock_tree == null) {
        const tree = c.wlr_scene_tree_create(&server.scene.*.tree) orelse {
            gpa.destroy(self);
            c.wlr_session_lock_v1_destroy(lock);
            return;
        };
        c.wlr_scene_node_raise_to_top(&tree.*.node);
        server.lock_tree = tree;
        coverOutputs();
    }
    server.locked = true;
    server.lock = self;
    extras.apply();
    // A button held when the lock came begins no drag under it.
    pointerinput.pressed_on = null;
    pointerinput.button_held = false;
    // Nothing begun before the lock goes on under it: no drag, gesture,
    // painting, overview or turning cube.
    resetCursorMode();
    server.gesture_on = false;
    server.gesture_pts.clearRetainingCapacity();
    server.paint_down = false;
    destroyOverview();
    server.cube = null;
    // An open menu's grab would keep the lock screen from getting the keyboard and pointer.
    c.wlr_seat_keyboard_end_grab(server.seat);
    c.wlr_seat_pointer_end_grab(server.seat);
    c.wlr_seat_touch_end_grab(server.seat);
    // Nothing keeps the keyboard while locked until the lock surface takes it.
    c.wlr_seat_keyboard_clear_focus(server.seat);
    c.wlr_seat_pointer_clear_focus(server.seat);
    listen(&lock.events.new_surface, &self.new_surface, Lock.onNewSurface);
    listen(&lock.events.unlock, &self.unlock, Lock.onUnlock);
    listen(&lock.events.destroy, &self.destroy, Lock.onDestroy);
    awaitBlankScreens();
}

/// A screen that presents nothing (switched off underneath us) is not waited for longer than this.
pub const lock_frame_timeout_ms = 1000;
pub var lock_timer: ?*c.wl_event_source = null;

/// `locked` promises that no screen shows the desktop any more, and a locker suspends the machine on it: it is
/// sent once every screen has presented a frame drawn after the covers went up.
pub fn awaitBlankScreens() void {
    for (server.outputs.items) |o| {
        // A number no commit has yet: the frame handler sets the one to wait for.
        o.lock_wait = if (o.output.enabled) o.output.commit_seq +% (1 << 30) else null;
        if (o.lock_wait != null) c.wlr_output_schedule_frame(o.output);
    }
    if (lock_timer == null) lock_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(server.display), onLockTimeout, null);
    if (lock_timer) |t| _ = c.wl_event_source_timer_update(t, lock_frame_timeout_ms);
    confirmLock();
}

pub fn onLockTimeout(_: ?*anyopaque) callconv(.c) c_int {
    for (server.outputs.items) |o| {
        if (o.lock_wait != null) c._wlr_log(c.WLR_ERROR, "output %s presented no locked frame in time", o.output.name);
        o.lock_wait = null;
    }
    confirmLock();
    return 0;
}

pub fn confirmLock() void {
    const lock = server.lock orelse return;
    if (lock.told) return;
    for (server.outputs.items) |o| {
        if (o.lock_wait != null and o.output.enabled) return;
    }
    lock.told = true;
    if (lock_timer) |t| _ = c.wl_event_source_timer_update(t, 0);
    c.wlr_session_lock_v1_send_locked(lock.lock);
}

/// (Re)draws the black covers of a locked screen. Outputs come and go while it is locked (plugged in, or
/// back from another console), and each must be covered before its first frame.
pub fn coverOutputs() void {
    const tree = server.lock_tree orelse return;
    if (server.lock_covers) |old| c.wlr_scene_node_destroy(&old.*.node);
    const covers = c.wlr_scene_tree_create(tree);
    server.lock_covers = covers;
    const parent = covers orelse return;
    c.wlr_scene_node_lower_to_bottom(&parent.*.node);
    for (server.outputs.items) |o| {
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, o.output, &box);
        const black = [4]f32{ 0, 0, 0, 1 };
        if (c.wlr_scene_rect_create(parent, box.width, box.height, &black)) |rect| {
            c.wlr_scene_node_set_position(&rect.*.node, box.x, box.y);
        }
    }
}

pub fn lockSurfaceFor(surface: *c.wlr_session_lock_surface_v1) void {
    const tree = server.lock_tree orelse return;
    const output = surface.output orelse return;
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    c.wlr_output_layout_get_box(server.output_layout, output, &box);
    _ = c.wlr_session_lock_surface_v1_configure(surface, @intCast(box.width), @intCast(box.height));
    if (c.wlr_scene_subsurface_tree_create(tree, surface.surface)) |sub| {
        c.wlr_scene_node_set_position(&sub.*.node, box.x, box.y);
        // Kept to be moved when the screens change; both go with the surface.
        surface.data = sub;
    }
    watchLockSurface(surface);
    keyboardEnter(surface.surface);
}

/// A lock surface goes with its monitor. If it was the one with the keyboard, another must get it, or the
/// password cannot be typed and the screen cannot be unlocked.
pub const LockSurface = struct {
    surface: *c.wlr_session_lock_surface_v1,
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    pub fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *LockSurface = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.destroy);
        focusLockSurface(self.surface);
        gpa.destroy(self);
    }
};

pub fn watchLockSurface(surface: *c.wlr_session_lock_surface_v1) void {
    const w = gpa.create(LockSurface) catch return;
    w.* = .{ .surface = surface };
    listen(&surface.events.destroy, &w.destroy, LockSurface.onDestroy);
}

/// While locked, gives the keyboard to a lock surface other than `gone`, unless one of those already has it.
pub fn focusLockSurface(gone: *c.wlr_session_lock_surface_v1) void {
    if (!server.locked) return;
    const lock = server.lock orelse return;
    if (server.seat.*.keyboard_state.focused_surface) |focused| {
        if (c.wlr_session_lock_surface_v1_try_from_wlr_surface(focused)) |holder| {
            if (holder != gone) return;
        }
    }
    var node: *c.struct_wl_list = @ptrCast(lock.lock.surfaces.next);
    while (node != &lock.lock.surfaces) : (node = @ptrCast(node.next)) {
        const surface: *c.wlr_session_lock_surface_v1 = @fieldParentPtr("link", node);
        if (surface != gone) return keyboardEnter(surface.surface);
    }
}

/// The one way a surface is given the keyboard. While the screen is locked only the lock screen's own
/// surfaces may have it: anything else would receive the password as it is typed.
pub fn keyboardEnter(surface: *c.wlr_surface) void {
    if (server.locked) {
        if (c.wlr_session_lock_surface_v1_try_from_wlr_surface(surface) == null) return;
        // A menu opened since the screen was locked must not hold on to the keyboard either.
        c.wlr_seat_keyboard_end_grab(server.seat);
    }
    if (c.wlr_seat_get_keyboard(server.seat)) |kb| {
        c.wlr_seat_keyboard_notify_enter(server.seat, surface, kb.*.keycodes[0..].ptr, kb.*.num_keycodes, &kb.*.modifiers);
    } else {
        // Coming back from another console the outputs can be here before the keyboards: the surface
        // still gets the focus, so that the keyboard that follows types into it.
        c.wlr_seat_keyboard_notify_enter(server.seat, surface, null, 0, null);
    }
    // A pointer lock or confinement belongs to the window that has the keyboard: it follows the focus.
    syncConstraint(server.seat.*.pointer_state.focused_surface);
}

pub fn Lock_onNewSurface(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = listener;
    const surface: *c.wlr_session_lock_surface_v1 = @ptrCast(@alignCast(data));
    lockSurfaceFor(surface);
}

pub fn Lock_onUnlock(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    _ = listener;
    c._wlr_log(c.WLR_INFO, "screen unlocked");
    server.locked = false;
    extras.apply();
    if (server.lock_tree) |tree| c.wlr_scene_node_destroy(&tree.*.node);
    server.lock_tree = null;
    server.lock_covers = null;
    // The common path: an exclusive launcher or prompt gets the keyboard back, not only a window.
    refocus();
}

pub fn Lock_onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const self: *Lock = @fieldParentPtr("destroy", listener.?);
    unlisten(&self.new_surface);
    unlisten(&self.unlock);
    unlisten(&self.destroy);
    // Destroyed without unlocking: the screen stays locked (the cover stays), and a new lock client may start.
    if (server.locked) c._wlr_log(c.WLR_ERROR, "the screen-lock program ended without unlocking; the screen stays locked until another one unlocks it");
    server.lock = null;
    gpa.destroy(self);
}
