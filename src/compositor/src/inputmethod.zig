// SPDX-License-Identifier: GPL-2.0-or-later
//! Typing Chinese, Japanese, Korean and the like: the relay between the programs
//! (zwp_text_input_v3: "a text field has the focus, here is its state") and the
//! input method (zwp_input_method_v2: fcitx5, ibus), which turns key presses into
//! text and shows candidates in a popup. wlroots does the protocol work; this
//! file is the compositor's share, as in other compositors:
//!
//!  * a text field is told when its window has the keyboard (enter) and loses it;
//!  * the input method is told when a text field is enabled, and what it holds
//!    (the text round the cursor, what kind of field it is);
//!  * what the input method composes (preedit) and finishes (commit) goes to the
//!    text field;
//!  * while the input method holds the keyboard (it asks for it when a field is
//!    active) keys go to it, and it sends back the ones it did not use through
//!    its virtual keyboard;
//!  * the candidate window is put next to the cursor of the text field.
//!
//! One input method at a time; a second is told it is unavailable. The input method
//! sees every key typed, so the protocol is not offered to sandboxed programs
//! (protect.zig).

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;

var seat: *c.wlr_seat = undefined;
var layout: *c.wlr_output_layout = undefined;
/// Where candidate windows are drawn: above every window.
var popup_parent: *c.wlr_scene_tree = undefined;

var method: ?*c.wlr_input_method_v2 = null;
var text_inputs: std.ArrayList(*TextInput) = .empty;
var popups: std.ArrayList(*Popup) = .empty;

var new_text_input: c.wl_listener = std.mem.zeroes(c.wl_listener);
var new_method: c.wl_listener = std.mem.zeroes(c.wl_listener);
var focus_change: c.wl_listener = std.mem.zeroes(c.wl_listener);
var method_commit: c.wl_listener = std.mem.zeroes(c.wl_listener);
var method_popup: c.wl_listener = std.mem.zeroes(c.wl_listener);
var method_grab: c.wl_listener = std.mem.zeroes(c.wl_listener);
var method_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener);

fn listen(signal: *c.wl_signal, listener: *c.wl_listener, notify: c.wl_notify_func_t) void {
    listener.notify = notify;
    c.wl_signal_add(signal, listener);
}

fn unlisten(listener: *c.wl_listener) void {
    if (listener.link.next == null or listener.link.prev == null) return;
    c.wl_list_remove(&listener.link);
    listener.link.next = null;
    listener.link.prev = null;
}

/// Offers both protocols. Call once the seat, the output layout and the scene's top tree exist.
pub fn init(display: *c.wl_display, the_seat: *c.wlr_seat, the_layout: *c.wlr_output_layout, popups_tree: *c.wlr_scene_tree) void {
    seat = the_seat;
    layout = the_layout;
    popup_parent = popups_tree;
    // wlroots 0.20 renamed these two events.
    if (c.wlr_text_input_manager_v3_create(display)) |m| {
        const made = if (@hasField(@TypeOf(m.*.events), "new_text_input")) &m.*.events.new_text_input else &m.*.events.text_input;
        listen(made, &new_text_input, onNewTextInput);
    }
    if (c.wlr_input_method_manager_v2_create(display)) |m| {
        const made = if (@hasField(@TypeOf(m.*.events), "new_input_method")) &m.*.events.new_input_method else &m.*.events.input_method;
        listen(made, &new_method, onNewMethod);
    }
    listen(&seat.keyboard_state.events.focus_change, &focus_change, onFocusChange);
}

// ---- text fields ---------------------------------------------------------------------------------

const TextInput = struct {
    input: *c.wlr_text_input_v3,
    enable: c.wl_listener = std.mem.zeroes(c.wl_listener),
    commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    disable: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

fn onNewTextInput(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const input: *c.wlr_text_input_v3 = @ptrCast(@alignCast(data));
    if (input.seat != seat) return;
    const t = gpa.create(TextInput) catch return;
    t.* = .{ .input = input };
    text_inputs.append(gpa, t) catch {
        gpa.destroy(t);
        return;
    };
    listen(&input.events.enable, &t.enable, onEnable);
    listen(&input.events.commit, &t.commit, onCommit);
    listen(&input.events.disable, &t.disable, onDisable);
    listen(&input.events.destroy, &t.destroy, onTextInputDestroy);
    // Its program may already have the keyboard.
    if (seat.keyboard_state.focused_surface) |surface| {
        if (sameClient(input, surface)) c.wlr_text_input_v3_send_enter(input, surface);
    }
}

fn sameClient(input: *c.wlr_text_input_v3, surface: *c.wlr_surface) bool {
    const a = c.wl_resource_get_client(input.resource);
    const b = c.wl_resource_get_client(surface.resource);
    return a == b;
}

fn onEnable(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *TextInput = @fieldParentPtr("enable", listener.?);
    // Only the program that has the keyboard may bring up the input method: another one (hidden, or in a
    // sandbox) could otherwise start it, feed it text and take the keyboard away through it.
    if (t.input.focused_surface == null) return;
    const m = method orelse return;
    c.wlr_input_method_v2_send_activate(m);
    sendState(m, t.input);
}

fn onCommit(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *TextInput = @fieldParentPtr("commit", listener.?);
    if (!t.input.current_enabled or t.input.focused_surface == null) return;
    const m = method orelse return;
    sendState(m, t.input);
}

fn onDisable(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *TextInput = @fieldParentPtr("disable", listener.?);
    if (t.input.focused_surface == null) return;
    disable(t);
}

fn disable(t: *TextInput) void {
    const m = method orelse return;
    c.wlr_input_method_v2_send_deactivate(m);
    sendState(m, t.input);
}

fn onTextInputDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *TextInput = @fieldParentPtr("destroy", listener.?);
    // A field that goes away while enabled leaves the input method active for nothing.
    if (t.input.current_enabled and t.input.focused_surface != null) disable(t);
    unlisten(&t.enable);
    unlisten(&t.commit);
    unlisten(&t.disable);
    unlisten(&t.destroy);
    for (text_inputs.items, 0..) |item, i| if (item == t) {
        _ = text_inputs.swapRemove(i);
        break;
    };
    gpa.destroy(t);
}

/// The text field the keyboard is in, when it asked for an input method.
fn activeInput() ?*c.wlr_text_input_v3 {
    for (text_inputs.items) |t| if (t.input.focused_surface != null and t.input.current_enabled) return t.input;
    return null;
}

/// What the input method needs to know about the field: the text round the cursor, what
/// kind of field it is, and why the text changed.
fn sendState(m: *c.wlr_input_method_v2, input: *c.wlr_text_input_v3) void {
    const cur = &input.current;
    if (cur.features & c.WLR_TEXT_INPUT_V3_FEATURE_SURROUNDING_TEXT != 0) {
        const text: [*c]const u8 = if (cur.surrounding.text != null) cur.surrounding.text else "";
        c.wlr_input_method_v2_send_surrounding_text(m, text, cur.surrounding.cursor, cur.surrounding.anchor);
    }
    c.wlr_input_method_v2_send_text_change_cause(m, cur.text_change_cause);
    if (cur.features & c.WLR_TEXT_INPUT_V3_FEATURE_CONTENT_TYPE != 0) {
        c.wlr_input_method_v2_send_content_type(m, cur.content_type.hint, cur.content_type.purpose);
    }
    c.wlr_input_method_v2_send_done(m);
    placePopups();
}

// ---- keyboard focus ------------------------------------------------------------------------------

fn onFocusChange(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_keyboard_focus_change_event = @ptrCast(@alignCast(data));
    const surface = event.new_surface;
    for (text_inputs.items) |t| {
        if (t.input.focused_surface) |old| {
            if (surface != null and old == surface.?) continue;
            disable(t);
            c.wlr_text_input_v3_send_leave(t.input);
        }
        if (surface) |s| if (t.input.focused_surface == null and sameClient(t.input, s)) c.wlr_text_input_v3_send_enter(t.input, s);
    }
}

// ---- the input method ----------------------------------------------------------------------------

fn onNewMethod(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const m: *c.wlr_input_method_v2 = @ptrCast(@alignCast(data));
    if (m.seat != seat or method != null) {
        c.wlr_input_method_v2_send_unavailable(m);
        return;
    }
    method = m;
    listen(&m.events.commit, &method_commit, onMethodCommit);
    listen(&m.events.new_popup_surface, &method_popup, onNewPopup);
    listen(&m.events.grab_keyboard, &method_grab, onGrab);
    listen(&m.events.destroy, &method_destroy, onMethodDestroy);
    // A field may be waiting for one.
    if (activeInput()) |input| {
        c.wlr_input_method_v2_send_activate(m);
        sendState(m, input);
    }
}

fn onMethodDestroy(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    unlisten(&method_commit);
    unlisten(&method_popup);
    unlisten(&method_grab);
    unlisten(&method_destroy);
    method = null;
}

/// The input method finished a step: its text goes to the field that has the keyboard.
fn onMethodCommit(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const m: *c.wlr_input_method_v2 = @ptrCast(@alignCast(data));
    const input = activeInput() orelse return;
    if (m.current.preedit.text != null) {
        c.wlr_text_input_v3_send_preedit_string(input, m.current.preedit.text, m.current.preedit.cursor_begin, m.current.preedit.cursor_end);
    }
    if (m.current.commit_text != null) c.wlr_text_input_v3_send_commit_string(input, m.current.commit_text);
    if (m.current.delete.before_length != 0 or m.current.delete.after_length != 0) {
        c.wlr_text_input_v3_send_delete_surrounding_text(input, m.current.delete.before_length, m.current.delete.after_length);
    }
    c.wlr_text_input_v3_send_done(input);
}

fn onGrab(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const grab: *c.wlr_input_method_keyboard_grab_v2 = @ptrCast(@alignCast(data));
    if (c.wlr_seat_get_keyboard(seat)) |keyboard| c.wlr_input_method_keyboard_grab_v2_set_keyboard(grab, keyboard);
}

/// A key press or release that the input method gets first. False when it has no grab: the key
/// goes to the program as usual. Keys of virtual keyboards (where the input method sends back
/// what it did not use) are not passed in.
pub fn forwardKey(keyboard: *c.wlr_keyboard, time_msec: u32, key: u32, state: u32) bool {
    const m = method orelse return false;
    const grab = m.keyboard_grab orelse return false;
    c.wlr_input_method_keyboard_grab_v2_set_keyboard(grab, keyboard);
    c.wlr_input_method_keyboard_grab_v2_send_key(grab, time_msec, key, state);
    return true;
}

pub fn forwardModifiers(keyboard: *c.wlr_keyboard) bool {
    const m = method orelse return false;
    const grab = m.keyboard_grab orelse return false;
    c.wlr_input_method_keyboard_grab_v2_set_keyboard(grab, keyboard);
    c.wlr_input_method_keyboard_grab_v2_send_modifiers(grab, &keyboard.modifiers);
    return true;
}

// ---- the candidate window ------------------------------------------------------------------------

const Popup = struct {
    popup: *c.wlr_input_popup_surface_v2,
    tree: *c.wlr_scene_tree,
    commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
};

fn onNewPopup(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const popup: *c.wlr_input_popup_surface_v2 = @ptrCast(@alignCast(data));
    const p = gpa.create(Popup) catch return;
    const tree = c.wlr_scene_subsurface_tree_create(popup_parent, popup.surface) orelse {
        gpa.destroy(p);
        return;
    };
    p.* = .{ .popup = popup, .tree = tree };
    popups.append(gpa, p) catch {
        c.wlr_scene_node_destroy(&tree.*.node);
        gpa.destroy(p);
        return;
    };
    listen(&popup.surface.*.events.commit, &p.commit, onPopupCommit);
    listen(&popup.events.destroy, &p.destroy, onPopupDestroy);
    placePopups();
}

fn onPopupCommit(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    placePopups();
}

fn onPopupDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const p: *Popup = @fieldParentPtr("destroy", listener.?);
    unlisten(&p.commit);
    unlisten(&p.destroy);
    for (popups.items, 0..) |item, i| if (item == p) {
        _ = popups.swapRemove(i);
        break;
    };
    c.wlr_scene_node_destroy(&p.tree.*.node);
    gpa.destroy(p);
}

/// Where the window of the surface is on the screen (the origin its coordinates are counted from).
fn surfaceOrigin(surface: *c.wlr_surface) ?[2]c_int {
    const root = c.wlr_surface_get_root_surface(surface);
    const xdg = c.wlr_xdg_surface_try_from_wlr_surface(root) orelse return null;
    const tree: *c.wlr_scene_tree = @ptrCast(@alignCast(xdg.*.data orelse return null));
    var x: c_int = 0;
    var y: c_int = 0;
    if (!c.wlr_scene_node_coords(&tree.node, &x, &y)) return null;
    return .{ x - xdg.*.geometry.x, y - xdg.*.geometry.y };
}

/// The text field's rectangle comes from the client: far outside any screen is as good as at the edge.
const rect_limit: c_int = 1 << 20;

fn clampRect(r: c.wlr_box) c.wlr_box {
    return .{
        .x = std.math.clamp(r.x, -rect_limit, rect_limit),
        .y = std.math.clamp(r.y, -rect_limit, rect_limit),
        .width = std.math.clamp(r.width, 0, rect_limit),
        .height = std.math.clamp(r.height, 0, rect_limit),
    };
}

/// Puts each candidate window under the cursor of the text field, above it when there is no
/// room below, and inside the screen; tells it where the cursor is.
fn placePopups() void {
    const input = activeInput() orelse return;
    const surface = input.focused_surface orelse return;
    const origin = surfaceOrigin(surface) orelse return;
    var rect: c.wlr_box = std.mem.zeroes(c.wlr_box);
    if (input.current.features & c.WLR_TEXT_INPUT_V3_FEATURE_CURSOR_RECTANGLE != 0) rect = clampRect(input.current.cursor_rectangle);
    for (popups.items) |p| {
        var sbox = rect;
        c.wlr_input_popup_surface_v2_send_text_input_rectangle(p.popup, &sbox);
        const w = std.math.clamp(p.popup.surface.*.current.width, 0, rect_limit);
        const h = std.math.clamp(p.popup.surface.*.current.height, 0, rect_limit);
        var x = origin[0] +| rect.x;
        var y = origin[1] +| rect.y +| rect.height;
        if (c.wlr_output_layout_output_at(layout, @floatFromInt(x), @floatFromInt(y))) |output| {
            var area: c.wlr_box = std.mem.zeroes(c.wlr_box);
            c.wlr_output_layout_get_box(layout, output, &area);
            if (y +| h > area.y +| area.height) y = origin[1] +| rect.y -| h;
            if (x +| w > area.x +| area.width) x = area.x +| area.width -| w;
            if (x < area.x) x = area.x;
            if (y < area.y) y = area.y;
        }
        c.wlr_scene_node_set_position(&p.tree.*.node, x, y);
    }
}

/// Takes the listeners off before the seat is destroyed (wlroots checks that none are left).
pub fn finish() void {
    unlisten(&new_text_input);
    unlisten(&new_method);
    unlisten(&focus_change);
    unlisten(&method_commit);
    unlisten(&method_popup);
    unlisten(&method_grab);
    unlisten(&method_destroy);
}
