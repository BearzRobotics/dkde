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
    "zwp_virtual_keyboard_manager_v1",
    "zwlr_virtual_pointer_manager_v1",
    "zwlr_output_manager_v1",
    "zwlr_foreign_toplevel_manager_v1",
    "ext_workspace_manager_v1",
    "zwlr_layer_shell_v1",
    "ext_session_lock_manager_v1",
    "wp_security_context_manager_v1",
};

pub fn isPrivileged(interface: []const u8) bool {
    for (privileged) |name| if (std.mem.eql(u8, name, interface)) return true;
    return false;
}

test "a sandbox keeps what programs need and nothing that reaches past it" {
    try std.testing.expect(isPrivileged("zwlr_screencopy_manager_v1"));
    try std.testing.expect(isPrivileged("ext_session_lock_manager_v1"));
    for ([_][]const u8{ "wl_compositor", "wl_shm", "wl_seat", "wl_output", "xdg_wm_base", "wl_data_device_manager", "zxdg_output_manager_v1", "ext_idle_notifier_v1" }) |name| try std.testing.expect(!isPrivileged(name));
}
