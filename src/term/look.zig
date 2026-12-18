// SPDX-License-Identifier: GPL-2.0-or-later
//! Another way to draw and work a pane, pixels into memory in place of Pango.
//! dkde-term fills `open` with dkconsole's (consolelook.zig); the terminal
//! panels in other programs leave it empty and stay in normal mode.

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

/// Where the grid of cells goes in a pane.
pub const Place = struct { cols: u16, rows: u16, x: u32, y: u32 };

/// A place in the history: `len` lines shown of `total`, the first at `offset`.
pub const History = struct { total: usize, offset: usize, len: usize };

pub const Key = struct {
    /// The evdev code.
    code: u16,
    unshifted: u21,
    ctrl: bool,
    shift: bool,
    alt: bool,
    super: bool,
};

/// What the pane is to do about a key. All but `pass` keep it from the program.
pub const Action = union(enum) {
    /// Not the look's: handled as in any pane.
    pass,
    /// Dealt with; the picture may have changed.
    done,
    copy,
    /// Copy, then call `endCopy`.
    copy_and_leave,
    paste,
    scroll: enum { up, down, top, bottom },
    /// Type this line into the program, then Return.
    type_line: []const u8,
};

/// Sizes and places are in device pixels.
pub const Look = struct {
    context: *anyopaque,
    cell_w: u32,
    cell_h: u32,
    colors: termcore.schemes.Scheme,
    /// The cursor's colour; null for the text's.
    cursor_color: ?vt.color.RGB,
    cursor_shape: termcore.options.CursorStyle,
    scrollback_lines: u32,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The grid for a pane of this size; the rest of the drawing follows it.
        place: *const fn (context: *anyopaque, width: u32, height: u32) Place,
        /// Fonts again at another screen scale or zoom. Updates the cell size.
        rezoom: *const fn (look: *Look, scale: u32, zoom: f64) void,
        /// Before rows are drawn. With `all`, paints the whole background.
        prepare: *const fn (context: *anyopaque, out: Pixels, state: *const vt.RenderState, all: bool) void,
        /// Row `y` of the grid, with the background beside it.
        drawRow: *const fn (context: *anyopaque, out: Pixels, state: *const vt.RenderState, y: usize, cursor: ?Cursor) void,
        /// What goes over the rows: status bar, clock, scroll bar and boxes. `title` is what is
        /// running, empty when the program has set none.
        decorate: *const fn (context: *anyopaque, out: Pixels, state: *const vt.RenderState, history: History, title: []const u8) void,
        key: *const fn (context: *anyopaque, term: *vt.Terminal, state: *vt.RenderState, key: Key) Action,
        /// The cursor of the keyboard's copy mode, while it is on.
        copyCursor: *const fn (context: *anyopaque, state: *const vt.RenderState) ?Cursor,
        endCopy: *const fn (context: *anyopaque, term: *vt.Terminal) void,
        /// The cells changed their meaning (a new size).
        cancel: *const fn (context: *anyopaque, term: *vt.Terminal) void,
        /// The history line a pointer on the scroll bar asks for; null off it.
        /// With `held`, the bar was pressed and the pointer may have left it.
        scrollbarLine: *const fn (context: *anyopaque, state: *const vt.RenderState, x: i32, y: i32, history: History, held: bool) ?usize,
        /// About once a second. True when the picture should be drawn again.
        tick: *const fn (context: *anyopaque) bool,
        /// The pane's program is being closed: what the look started goes too.
        stop: *const fn (context: *anyopaque) void,
        destroy: *const fn (context: *anyopaque) void,
    };

    pub fn deinit(self: Look) void {
        self.vtable.destroy(self.context);
    }
};

/// `scale` is the screen's scale factor and `zoom` the pane's (1 is normal).
/// Null when it cannot start, and the pane then runs in normal mode.
pub var open: ?*const fn (allocator: std.mem.Allocator, scale: u32, zoom: f64) ?Look = null;
