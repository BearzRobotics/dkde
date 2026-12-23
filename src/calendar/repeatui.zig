// SPDX-License-Identifier: GPL-2.0-or-later
//! The repeat section of the event editor: every N days/weeks/months/years, which weekdays, which day of the
//! month, and when it ends. Reads and writes repeat.zig's Spec, so what the window means is tested without it.

const std = @import("std");
const common = @import("common");
const gtk = @import("gtk4");
const gobject = @import("gobject2");
const repeat = @import("repeat.zig");

const events = common.events;
const Spec = repeat.Spec;

pub const RepeatBox = struct {
    box: *gtk.Box,
    interval: *gtk.SpinButton,
    unit: *gtk.Label,
    days_row: *gtk.Box,
    days: [7]*gtk.ToggleButton,
    monthly: *gtk.DropDown,
    end: *gtk.DropDown,
    count: *gtk.SpinButton,
    until: *gtk.Entry,
    note: *gtk.Label,
    freq: repeat.Freq = .weekly,
    /// The rule came from elsewhere and is more than this section can show: it is kept as it is.
    kept: bool = false,

    /// Builds the widgets. Call `connect` once the struct is where it stays.
    pub fn init() RepeatBox {
        const names = [_][:0]const u8{ "Su", "Mo", "Tu", "We", "Th", "Fr", "Sa" };
        var days: [7]*gtk.ToggleButton = undefined;
        for (names, 0..) |n, i| days[i] = gtk.ToggleButton.newWithLabel(n);
        const monthly_names = [_]?[*:0]const u8{
            common.tr("On the same day of the month").ptr,
            common.tr("On the same weekday (the 2nd Tuesday)").ptr,
            common.tr("On the last such weekday").ptr,
            common.tr("On the last day of the month").ptr,
            null,
        };
        const end_names = [_]?[*:0]const u8{ common.tr("Never ends").ptr, common.tr("After a number of times").ptr, common.tr("On a date").ptr, null };
        return .{
            .box = gtk.Box.new(.vertical, 6),
            .interval = gtk.SpinButton.newWithRange(1, repeat.max_interval, 1),
            .unit = gtk.Label.new(""),
            .days_row = gtk.Box.new(.horizontal, 2),
            .days = days,
            .monthly = gtk.DropDown.newFromStrings(@ptrCast(&monthly_names)),
            .end = gtk.DropDown.newFromStrings(@ptrCast(&end_names)),
            .count = gtk.SpinButton.newWithRange(1, repeat.max_count, 1),
            .until = gtk.Entry.new(),
            .note = gtk.Label.new(""),
        };
    }

    pub fn connect(self: *RepeatBox) void {
        const every = gtk.Box.new(.horizontal, 6);
        every.append(gtk.Label.new(common.tr("Every")).as(gtk.Widget));
        every.append(self.interval.as(gtk.Widget));
        self.unit.setXalign(0);
        every.append(self.unit.as(gtk.Widget));
        self.box.append(every.as(gtk.Widget));
        for (self.days) |d| self.days_row.append(d.as(gtk.Widget));
        self.days_row.as(gtk.Widget).addCssClass("linked");
        self.box.append(self.days_row.as(gtk.Widget));
        self.box.append(self.monthly.as(gtk.Widget));
        const ends = gtk.Box.new(.horizontal, 6);
        ends.append(self.end.as(gtk.Widget));
        ends.append(self.count.as(gtk.Widget));
        self.until.setPlaceholderText("YYYY-MM-DD");
        self.until.as(gtk.Editable).setWidthChars(10);
        ends.append(self.until.as(gtk.Widget));
        self.box.append(ends.as(gtk.Widget));
        self.note.setXalign(0);
        self.note.setWrap(1);
        self.note.as(gtk.Widget).addCssClass("dim-label");
        self.note.setText(common.tr("This repeat rule came from an imported calendar and is kept as it is."));
        self.box.append(self.note.as(gtk.Widget));
        _ = gobject.Object.signals.notify.connect(self.end, *RepeatBox, &onEnd, self, .{ .detail = "selected" });
        _ = gtk.SpinButton.signals.value_changed.connect(self.interval, *RepeatBox, &onInterval, self, .{});
        self.box.as(gtk.Widget).setVisible(0);
    }

    fn onEnd(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *RepeatBox) callconv(.c) void {
        self.layout();
    }

    fn onInterval(_: *gtk.SpinButton, self: *RepeatBox) callconv(.c) void {
        self.layout();
    }

    /// What is shown follows the kind of repeat and the end chosen.
    fn layout(self: *RepeatBox) void {
        const details: c_int = @intFromBool(!self.kept);
        self.note.as(gtk.Widget).setVisible(@intFromBool(self.kept));
        self.interval.as(gtk.Widget).getParent().?.setVisible(details);
        self.days_row.as(gtk.Widget).setVisible(@intFromBool(!self.kept and self.freq == .weekly));
        self.monthly.as(gtk.Widget).setVisible(@intFromBool(!self.kept and self.freq == .monthly));
        self.end.as(gtk.Widget).getParent().?.setVisible(details);
        self.count.as(gtk.Widget).setVisible(@intFromBool(self.end.getSelected() == 1));
        self.until.as(gtk.Widget).setVisible(@intFromBool(self.end.getSelected() == 2));
        const plural = self.interval.getValueAsInt() != 1;
        self.unit.setText(switch (self.freq) {
            .daily => if (plural) common.tr("days") else common.tr("day"),
            .weekly => if (plural) common.tr("weeks") else common.tr("week"),
            .monthly => if (plural) common.tr("months") else common.tr("month"),
            .yearly => if (plural) common.tr("years") else common.tr("year"),
        });
    }

    /// Hides the section for an event that does not repeat, else shows it for `freq`.
    pub fn setFreq(self: *RepeatBox, freq: ?repeat.Freq) void {
        if (freq) |f| self.freq = f;
        self.box.as(gtk.Widget).setVisible(@intFromBool(freq != null));
        self.layout();
    }

    pub fn load(self: *RepeatBox, spec: Spec, first: events.Date, kept: bool) void {
        self.kept = kept;
        self.freq = spec.freq;
        self.interval.setValue(@floatFromInt(spec.interval));
        for (self.days, 0..) |d, i| d.setActive(@intFromBool(spec.weekdays & (@as(u8, 1) << @intCast(i)) != 0 or (spec.weekdays == 0 and first.weekday() == i)));
        self.monthly.setSelected(@intFromEnum(spec.monthly));
        self.end.setSelected(@intFromEnum(spec.end));
        self.count.setValue(@floatFromInt(spec.count));
        var buf: [16]u8 = undefined;
        var z: [17]u8 = undefined;
        const t = events.formatDate(&buf, spec.until);
        @memcpy(z[0..t.len], t);
        z[t.len] = 0;
        self.until.as(gtk.Editable).setText(@ptrCast(&z));
        self.layout();
    }

    pub const ReadError = error{BadEndDate};

    pub fn read(self: *RepeatBox, first: events.Date) ReadError!Spec {
        var s: Spec = .{ .freq = self.freq };
        s.interval = @intCast(@max(1, self.interval.getValueAsInt()));
        var mask: u8 = 0;
        for (self.days, 0..) |d, i| if (d.getActive() != 0) {
            mask |= @as(u8, 1) << @intCast(i);
        };
        s.weekdays = mask;
        s.monthly = @enumFromInt(@min(self.monthly.getSelected(), 3));
        s.end = @enumFromInt(@min(self.end.getSelected(), 2));
        s.count = @intCast(@max(1, self.count.getValueAsInt()));
        if (s.end == .until) {
            const t = std.mem.trim(u8, std.mem.span(self.until.as(gtk.Editable).getText()), " ");
            s.until = events.parseDate(t) orelse return error.BadEndDate;
            if (s.until.days() < first.days()) return error.BadEndDate;
        }
        return s;
    }
};
