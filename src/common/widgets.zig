// SPDX-License-Identifier: GPL-2.0-or-later
//! Small GTK helpers every program was writing for itself.

const gtk = @import("gtk4");
const appinfo = @import("core").appinfo;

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

/// Makes `link` open its address without giving the browser our log as its output.
pub fn quietLink(link: *gtk.LinkButton) void {
    _ = gtk.LinkButton.signals.activate_link.connect(link, ?*anyopaque, &onActivateLink, null, .{});
}

fn onActivateLink(link: *gtk.LinkButton, _: ?*anyopaque) callconv(.c) c_int {
    appinfo.openUri(link.getUri());
    link.setVisited(1);
    return 1;
}
