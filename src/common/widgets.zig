// SPDX-License-Identifier: GPL-2.0-or-later
//! Small GTK helpers every program was writing for itself.

const gtk = @import("gtk4");

/// Removes every child of a Box, ListBox, Grid, Fixed, FlowBox or any container with `remove(child)`.
pub fn clear(container: anytype) void {
    const widget = container.as(gtk.Widget);
    while (widget.getFirstChild()) |child| container.remove(child);
}

/// The same space on all four sides.
pub fn margins(widget: *gtk.Widget, px: c_int) void {
    widget.setMarginTop(px);
    widget.setMarginBottom(px);
    widget.setMarginStart(px);
    widget.setMarginEnd(px);
}

/// Space above and below, and to the start and end.
pub fn marginsXY(widget: *gtk.Widget, horizontal: c_int, vertical: c_int) void {
    widget.setMarginTop(vertical);
    widget.setMarginBottom(vertical);
    widget.setMarginStart(horizontal);
    widget.setMarginEnd(horizontal);
}
