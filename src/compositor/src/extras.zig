// SPDX-License-Identifier: GPL-2.0-or-later
//! Protocols that need little more than being offered: the programs that use
//! them (clipboard managers, night-light tools, video players, browsers, games)
//! expect them to exist.
//!
//!  * data control (wlr and ext): clipboard managers read and set the clipboard
//!    without a window. Privileged: see protect.zig.
//!  * gamma control: night-light and colour-temperature tools. Privileged.
//!  * idle inhibit: a video player or a presentation keeps the screen from
//!    blanking and locking while it shows.
//!  * pointer gestures: touchpad swipes, pinches and holds, passed on to the
//!    program under the pointer.
//!  * single pixel buffer, alpha modifier, content type, tearing control, xdg
//!    dialog, system bell and toplevel icon: offered; the compositor needs no
//!    more than answering them (hints it does not act on are ignored).

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

var idle_notifier: ?*c.wlr_idle_notifier_v1 = null;
var seat: ?*c.wlr_seat = null;
var gestures: ?*c.wlr_pointer_gestures_v1 = null;

/// Whether the user can see the window a surface belongs to. The compositor, which knows its windows, sets
/// it; a surface that is no window's (a panel) counts as seen while it is mapped.
pub var visible: ?*const fn (*c.wlr_surface) bool = null;

/// Inhibitors that are alive. While there is one, the screen does not blank or lock.
var inhibitors: u32 = 0;

fn unlisten(listener: *c.wl_listener) void {
    if (listener.link.next == null or listener.link.prev == null) return;
    c.wl_list_remove(&listener.link);
    listener.link.next = null;
    listener.link.prev = null;
}

var inhibit_hook: c.wl_listener = std.mem.zeroes(c.wl_listener);

fn listen(signal: *c.wl_signal, listener: *c.wl_listener, notify: c.wl_notify_func_t) void {
    listener.notify = notify;
    c.wl_signal_add(signal, listener);
}

/// An idle inhibitor counts only while the window it belongs to is mapped: a window that was hidden or closed
/// to the tray with a video paused must not keep the screen from locking.
const Inhibitor = struct {
    inhibitor: *c.wlr_idle_inhibitor_v1,
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    map: c.wl_listener = std.mem.zeroes(c.wl_listener),
    unmap: c.wl_listener = std.mem.zeroes(c.wl_listener),
    next: ?*Inhibitor = null,
};

var all_inhibitors: ?*Inhibitor = null;

fn onNewInhibitor(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const inhibitor: *c.wlr_idle_inhibitor_v1 = @ptrCast(@alignCast(data));
    const item = gpa.create(Inhibitor) catch return;
    item.* = .{ .inhibitor = inhibitor, .next = all_inhibitors };
    all_inhibitors = item;
    listen(&inhibitor.events.destroy, &item.destroy, onInhibitorDestroy);
    listen(&inhibitor.surface.*.events.map, &item.map, onInhibitorSurfaceChanged);
    listen(&inhibitor.surface.*.events.unmap, &item.unmap, onInhibitorSurfaceChanged);
    apply();
}

fn onInhibitorSurfaceChanged(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    apply();
}

fn onInhibitorDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const item: *Inhibitor = @fieldParentPtr("destroy", listener.?);
    c.wl_list_remove(&item.destroy.link);
    c.wl_list_remove(&item.map.link);
    c.wl_list_remove(&item.unmap.link);
    var at = &all_inhibitors;
    while (at.*) |it| : (at = &it.next) {
        if (it == item) {
            at.* = it.next;
            break;
        }
    }
    gpa.destroy(item);
    apply();
}

/// Counts again: called when a window is shown or hidden.
pub fn apply() void {
    var count: u32 = 0;
    var it = all_inhibitors;
    while (it) |item| : (it = item.next) {
        const surface = item.inhibitor.surface;
        if (!surface.*.mapped) continue;
        if (visible) |seen| if (!seen(surface)) continue;
        count += 1;
    }
    inhibitors = count;
    if (idle_notifier) |n| c.wlr_idle_notifier_v1_set_inhibited(n, count > 0);
}

// ---- touchpad gestures -------------------------------------------------------------------------

/// Told of a touchpad gesture: it is somebody using the machine.
pub var activity: ?*const fn () void = null;

var swipe_begin: c.wl_listener = std.mem.zeroes(c.wl_listener);
var swipe_update: c.wl_listener = std.mem.zeroes(c.wl_listener);
var swipe_end: c.wl_listener = std.mem.zeroes(c.wl_listener);
var pinch_begin: c.wl_listener = std.mem.zeroes(c.wl_listener);
var pinch_update: c.wl_listener = std.mem.zeroes(c.wl_listener);
var pinch_end: c.wl_listener = std.mem.zeroes(c.wl_listener);
var hold_begin: c.wl_listener = std.mem.zeroes(c.wl_listener);
var hold_end: c.wl_listener = std.mem.zeroes(c.wl_listener);

fn onSwipeBegin(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    if (activity) |note| note();
    const e: *c.wlr_pointer_swipe_begin_event = @ptrCast(@alignCast(data));
    c.wlr_pointer_gestures_v1_send_swipe_begin(gestures, seat, e.time_msec, e.fingers);
}

fn onSwipeUpdate(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    if (activity) |note| note();
    const e: *c.wlr_pointer_swipe_update_event = @ptrCast(@alignCast(data));
    c.wlr_pointer_gestures_v1_send_swipe_update(gestures, seat, e.time_msec, e.dx, e.dy);
}

fn onSwipeEnd(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const e: *c.wlr_pointer_swipe_end_event = @ptrCast(@alignCast(data));
    c.wlr_pointer_gestures_v1_send_swipe_end(gestures, seat, e.time_msec, e.cancelled);
}

fn onPinchBegin(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    if (activity) |note| note();
    const e: *c.wlr_pointer_pinch_begin_event = @ptrCast(@alignCast(data));
    c.wlr_pointer_gestures_v1_send_pinch_begin(gestures, seat, e.time_msec, e.fingers);
}

fn onPinchUpdate(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    if (activity) |note| note();
    const e: *c.wlr_pointer_pinch_update_event = @ptrCast(@alignCast(data));
    c.wlr_pointer_gestures_v1_send_pinch_update(gestures, seat, e.time_msec, e.dx, e.dy, e.scale, e.rotation);
}

fn onPinchEnd(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const e: *c.wlr_pointer_pinch_end_event = @ptrCast(@alignCast(data));
    c.wlr_pointer_gestures_v1_send_pinch_end(gestures, seat, e.time_msec, e.cancelled);
}

fn onHoldBegin(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    if (activity) |note| note();
    const e: *c.wlr_pointer_hold_begin_event = @ptrCast(@alignCast(data));
    c.wlr_pointer_gestures_v1_send_hold_begin(gestures, seat, e.time_msec, e.fingers);
}

fn onHoldEnd(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const e: *c.wlr_pointer_hold_end_event = @ptrCast(@alignCast(data));
    c.wlr_pointer_gestures_v1_send_hold_end(gestures, seat, e.time_msec, e.cancelled);
}

var gamma: ?*c.wlr_gamma_control_manager_v1 = null;

/// Puts the night light's colours (or their removal) into `state`, for a frame the scene does not draw.
pub fn applyGamma(output: *c.wlr_output, state: *c.wlr_output_state) void {
    const manager = gamma orelse return;
    if (c.wlr_output_get_gamma_size(output) == 0) return;
    _ = c.wlr_gamma_control_v1_apply(c.wlr_gamma_control_manager_v1_get_control(manager, output), state);
}

/// Offers the protocols above. Call once, after the scene, the seat and the cursor exist.
pub fn init(display: *c.wl_display, scene: *c.wlr_scene, the_seat: *c.wlr_seat, idle: *c.wlr_idle_notifier_v1, cursor: *c.wlr_cursor) void {
    seat = the_seat;
    idle_notifier = idle;

    _ = c.wlr_data_control_manager_v1_create(display);
    _ = c.wlr_ext_data_control_manager_v1_create(display, 1);
    if (c.wlr_gamma_control_manager_v1_create(display)) |g| {
        c.wlr_scene_set_gamma_control_manager_v1(scene, g);
        gamma = g;
    }

    if (c.wlr_idle_inhibit_v1_create(display)) |m| {
        listen(&m.*.events.new_inhibitor, &inhibit_hook, onNewInhibitor);
    }

    gestures = c.wlr_pointer_gestures_v1_create(display);
    if (gestures != null) {
        listen(&cursor.events.swipe_begin, &swipe_begin, onSwipeBegin);
        listen(&cursor.events.swipe_update, &swipe_update, onSwipeUpdate);
        listen(&cursor.events.swipe_end, &swipe_end, onSwipeEnd);
        listen(&cursor.events.pinch_begin, &pinch_begin, onPinchBegin);
        listen(&cursor.events.pinch_update, &pinch_update, onPinchUpdate);
        listen(&cursor.events.pinch_end, &pinch_end, onPinchEnd);
        listen(&cursor.events.hold_begin, &hold_begin, onHoldBegin);
        listen(&cursor.events.hold_end, &hold_end, onHoldEnd);
    }

    // Lets a dialog (a portal's file chooser) be attached to a window of another program.
    if (c.wlr_xdg_foreign_registry_create(display)) |registry| {
        _ = c.wlr_xdg_foreign_v1_create(display, registry);
        _ = c.wlr_xdg_foreign_v2_create(display, registry);
    }

    _ = c.wlr_single_pixel_buffer_manager_v1_create(display);
    _ = c.wlr_alpha_modifier_v1_create(display);
    _ = c.wlr_content_type_manager_v1_create(display, 1);
    _ = c.wlr_tearing_control_manager_v1_create(display, 1);
    _ = c.wlr_xdg_wm_dialog_v1_create(display, 1);
    _ = c.wlr_xdg_system_bell_v1_create(display, 1);
    _ = c.wlr_xdg_toplevel_icon_manager_v1_create(display, 1);
}

/// Takes the listeners off before the cursor and the seat are destroyed (wlroots checks that none are left).
pub fn finish() void {
    unlisten(&inhibit_hook);
    unlisten(&swipe_begin);
    unlisten(&swipe_update);
    unlisten(&swipe_end);
    unlisten(&pinch_begin);
    unlisten(&pinch_update);
    unlisten(&pinch_end);
    unlisten(&hold_begin);
    unlisten(&hold_end);
}
