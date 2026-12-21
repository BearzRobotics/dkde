// SPDX-License-Identifier: GPL-2.0-or-later
//! What a sandboxed program is not offered. A sandbox (Flatpak and the like)
//! connects its programs through wp-security-context, which is how they are
//! told apart; every other client is trusted with these.

const std = @import("std");

/// Protocols that see the screen, type or click for the user, manage other
/// programs' windows or the outputs, lock the screen, draw over it, or make
/// new security contexts.
const privileged = [_][]const u8{
    "zwlr_screencopy_manager_v1",
    "ext_image_copy_capture_manager_v1",
    "ext_output_image_capture_source_manager_v1",
    "zwp_virtual_keyboard_manager_v1",
    "zwlr_virtual_pointer_manager_v1",
    "zwlr_output_manager_v1",
    "zwlr_output_power_manager_v1",
    "zwlr_foreign_toplevel_manager_v1",
    "ext_workspace_manager_v1",
    "zwlr_layer_shell_v1",
    "ext_session_lock_manager_v1",
    "wp_security_context_manager_v1",
    // They read or set what the user copied without being asked, or change the screen's colours.
    "zwlr_data_control_manager_v1",
    "ext_data_control_manager_v1",
    "zwlr_gamma_control_manager_v1",
    // An input method sees every key that is typed.
    "zwp_input_method_manager_v2",
};

/// What a sandboxed program may use. Every protocol the compositor offers is in
/// this list or in `privileged`: tests/protocols.py asks the running compositor
/// and fails on one that is in neither, so a new protocol cannot reach sandboxes
/// without somebody having decided that it may.
const ordinary = [_][]const u8{
    // Drawing, windows and the outputs' sizes.
    "wl_compositor",
    "wl_subcompositor",
    "wl_shm",
    "wl_drm",
    "zwp_linux_dmabuf_v1",
    "wl_output",
    "zxdg_output_manager_v1",
    "xdg_wm_base",
    "zxdg_decoration_manager_v1",
    "wp_viewporter",
    "wp_fractional_scale_manager_v1",
    // Input and the clipboard, which reach a program only while it has the focus.
    "wl_seat",
    "wl_data_device_manager",
    "zwp_primary_selection_device_manager_v1",
    "wp_cursor_shape_manager_v1",
    // Games grab the mouse: a lock or confinement holds only while the program has the pointer, and relative
    // motion reaches only the focused one. Both are what a sandboxed game (Steam, Proton) needs.
    "zwp_pointer_constraints_v1",
    "zwp_relative_pointer_manager_v1",
    // Brings a program forward, and only with a token that came from input.
    "xdg_activation_v1",
    // Says when the user has been away; media players and chat programs ask.
    "ext_idle_notifier_v1",
    // A text field tells the input method about itself, only while its program has the keyboard.
    "zwp_text_input_manager_v3",
    // A program names one of its own windows to another program, which then shows a dialog over it.
    "zxdg_exporter_v1",
    "zxdg_importer_v1",
    "zxdg_exporter_v2",
    "zxdg_importer_v2",
    // Keeps the screen on while a video or a presentation shows.
    "zwp_idle_inhibit_manager_v1",
    // Virtual machines and remote desktops take the shortcut keys while they have the focus;
    // Super+Escape takes them back.
    "zwp_keyboard_shortcuts_inhibit_manager_v1",
    // A drawing tablet's pen reaches only the program under it.
    "zwp_tablet_manager_v2",
    // Touchpad gestures reach only the program under the pointer.
    "zwp_pointer_gestures_v1",
    // Hints and small helpers that give a program no reach beyond its own windows.
    "wp_single_pixel_buffer_manager_v1",
    "wp_alpha_modifier_v1",
    "wp_content_type_manager_v1",
    "wp_tearing_control_manager_v1",
    "xdg_wm_dialog_v1",
    "xdg_system_bell_v1",
    "xdg_toplevel_icon_manager_v1",
    // wlroots lets only Xwayland bind it (tests/protocols.py checks that).
    "xwayland_shell_v1",
};

pub fn isPrivileged(interface: []const u8) bool {
    for (privileged) |name| if (std.mem.eql(u8, name, interface)) return true;
    return false;
}

test "a sandbox keeps what programs need and nothing that reaches past it" {
    try std.testing.expect(isPrivileged("zwlr_screencopy_manager_v1"));
    try std.testing.expect(isPrivileged("ext_session_lock_manager_v1"));
    try std.testing.expect(isPrivileged("zwlr_data_control_manager_v1"));
    try std.testing.expect(isPrivileged("zwlr_gamma_control_manager_v1"));
    for ([_][]const u8{ "wl_compositor", "wl_shm", "wl_seat", "wl_output", "xdg_wm_base", "wl_data_device_manager", "zxdg_output_manager_v1", "ext_idle_notifier_v1", "zwp_idle_inhibit_manager_v1" }) |name| try std.testing.expect(!isPrivileged(name));
}

test "no protocol is both blocked and ordinary" {
    for (ordinary) |name| try std.testing.expect(!isPrivileged(name));
}
