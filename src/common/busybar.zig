// SPDX-License-Identifier: GPL-2.0-or-later
//! "Working… Cancel": shown while something runs on another thread
//! (`background.zig`). It starts hidden. The window connects `cancel` and
//! makes insensitive whatever must not change meanwhile.

const gtk = @import("gtk4");
const tr = @import("core").tr;

pub const BusyBar = struct {
    box: *gtk.Box,
    spinner: *gtk.Spinner,
    cancel: *gtk.Button,

    pub fn create(text: [:0]const u8) BusyBar {
        const box = gtk.Box.new(.horizontal, 10);
        const spinner = gtk.Spinner.new();
        box.append(spinner.as(gtk.Widget));
        const label = gtk.Label.new(text);
        label.setXalign(0);
        label.setEllipsize(.end);
        label.as(gtk.Widget).setHexpand(1);
        box.append(label.as(gtk.Widget));
        const cancel = gtk.Button.newWithLabel(tr("Cancel"));
        cancel.as(gtk.Widget).setTooltipText(tr("Give this up"));
        box.append(cancel.as(gtk.Widget));
        const widget_ = box.as(gtk.Widget);
        widget_.setMarginStart(8);
        widget_.setMarginEnd(8);
        widget_.setMarginTop(4);
        widget_.setMarginBottom(4);
        widget_.setVisible(0);
        return .{ .box = box, .spinner = spinner, .cancel = cancel };
    }

    pub fn widget(self: BusyBar) *gtk.Widget {
        return self.box.as(gtk.Widget);
    }

    pub fn show(self: BusyBar, on: bool) void {
        // A spinner that is not seen need not turn.
        if (on) self.spinner.start() else self.spinner.stop();
        self.widget().setVisible(@intFromBool(on));
    }
};
