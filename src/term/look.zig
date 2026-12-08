// SPDX-License-Identifier: GPL-2.0-or-later
//! Another renderer for a pane's text, drawing pixels into memory in place of
//! Pango. dkde-term fills `open` with dkconsole's (consolelook.zig); the
//! terminal panels in other programs leave it empty and stay in normal mode.

const std = @import("std");
const vt = @import("ghostty-vt");
const termcore = @import("termcore");

/// Rows of 32-bit pixels, 0x00RRGGBB.
pub const Pixels = struct {
    bytes: []align(4) u8,
    /// Bytes from one row to the next.
    pitch: u32,
    width: u32,
    height: u32,
};

pub const CursorShape = enum { block, bar, underline, hollow };

pub const Cursor = struct {
    x: u16,
    y: u16,
    shape: CursorShape,
    color: vt.color.RGB,
};

/// Sizes are in device pixels.
pub const Look = struct {
    context: *anyopaque,
    cell_w: u32,
    cell_h: u32,
    padding: u32,
    colors: termcore.schemes.Scheme,
    /// The cursor's colour; null for the text's.
    cursor_color: ?vt.color.RGB,
    cursor_shape: termcore.options.CursorStyle,
    scrollback_lines: u32,
    /// Row `y` of the grid, whose top-left pixel is (`origin`, `origin`), with
    /// the background beside it.
    drawRow: *const fn (context: *anyopaque, out: Pixels, origin: u32, state: *const vt.RenderState, y: usize, cursor: ?Cursor) void,
    destroy: *const fn (context: *anyopaque) void,

    pub fn deinit(self: Look) void {
        self.destroy(self.context);
    }
};

/// `scale` is the screen's scale factor and `zoom` the pane's (1 is normal).
/// Null when it cannot start, and the pane then runs in normal mode.
pub var open: ?*const fn (allocator: std.mem.Allocator, scale: u32, zoom: f64) ?Look = null;
