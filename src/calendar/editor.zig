// SPDX-License-Identifier: GPL-2.0-or-later
//! The event editor window: title, place, dates, times, repeat, reminder, notes.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gio = @import("gio2");
const gtk = @import("gtk4");
const common = @import("common");
const main = @import("main.zig");
const repeat_mod = @import("repeat.zig");
const repeatui = @import("repeatui.zig");

const events = common.events;
const Date = common.civil.Date;
const App = main.CalendarApp;

/// Choices for the reminder drop-down: label and minutes before (-1 for none).
const reminders = [_]struct { label: [:0]const u8, minutes: i32 }{
    .{ .label = "No reminder", .minutes = -1 },
    .{ .label = "At the start", .minutes = 0 },
    .{ .label = "5 minutes before", .minutes = 5 },
    .{ .label = "10 minutes before", .minutes = 10 },
    .{ .label = "15 minutes before", .minutes = 15 },
    .{ .label = "30 minutes before", .minutes = 30 },
    .{ .label = "1 hour before", .minutes = 60 },
    .{ .label = "2 hours before", .minutes = 120 },
    .{ .label = "1 day before", .minutes = 1440 },
    .{ .label = "2 days before", .minutes = 2880 },
    .{ .label = "1 week before", .minutes = 10080 },
};

const repeats = [_]struct { label: [:0]const u8, value: events.Repeat }{
    .{ .label = "Does not repeat", .value = .none },
    .{ .label = "Every day", .value = .daily },
    .{ .label = "Every week", .value = .weekly },
    .{ .label = "Every month", .value = .monthly },
    .{ .label = "Every year", .value = .yearly },
};

const colors = [_]struct { label: [:0]const u8, value: events.Color }{
    .{ .label = "Default", .value = .default },
    .{ .label = "Red", .value = .red },
    .{ .label = "Orange", .value = .orange },
    .{ .label = "Yellow", .value = .yellow },
    .{ .label = "Green", .value = .green },
    .{ .label = "Teal", .value = .teal },
    .{ .label = "Blue", .value = .blue },
    .{ .label = "Purple", .value = .purple },
    .{ .label = "Pink", .value = .pink },
    .{ .label = "Gray", .value = .gray },
};

const ampm = [_]struct { label: [:0]const u8, pm: bool }{
    .{ .label = "AM", .pm = false },
    .{ .label = "PM", .pm = true },
};

const Editor = struct {
    /// Its own: the window may be closed after the calendar window (and the app) is gone.
    allocator: std.mem.Allocator,
    twelve: bool,
    start_ampm: *gtk.DropDown,
    end_ampm: *gtk.DropDown,
    app: *App,
    window: *gtk.Window,
    /// Empty for a new event.
    id: ?[:0]u8,
    title: *gtk.Entry,
    location: *gtk.Entry,
    all_day: *gtk.CheckButton,
    start_date: *gtk.Entry,
    end_date: *gtk.Entry,
    start_h: *gtk.SpinButton,
    start_m: *gtk.SpinButton,
    end_h: *gtk.SpinButton,
    end_m: *gtk.SpinButton,
    times: *gtk.Box,
    end_times: *gtk.Box,
    repeat: *gtk.DropDown,
    rep: repeatui.RepeatBox,
    remind: *gtk.DropDown,
    /// The event's own reminder, when the list had to have it added.
    kept_remind: i32 = -1,
    /// The extra reminders: a column of rows, each a lead time and a remove button.
    more_box: *gtk.Box,
    more: [events.max_leads - 1]MoreRow = undefined,
    more_used: [events.max_leads - 1]bool = @splat(false),
    add_more: *gtk.Button,
    color: *gtk.DropDown,
    calendar: *gtk.DropDown,
    categories: *gtk.Entry,
    zone: *gtk.Entry,
    notes: *gtk.TextView,
    error_label: *gtk.Label,
};

/// One extra reminder in the editor.
const MoreRow = struct {
    editor: *Editor,
    row: *gtk.Box,
    drop: *gtk.DropDown,
    /// Set when the lead time is not one of the list's, so it is kept as it is.
    kept: i32 = -1,
    index: usize = 0,
};

fn label(comptime text: [:0]const u8) *gtk.Widget {
    const l = gtk.Label.new(common.tr(text));
    l.setXalign(0);
    return l.as(gtk.Widget);
}

fn dropDown(comptime items: anytype) *gtk.DropDown {
    var names: [items.len + 1]?[*:0]const u8 = undefined;
    inline for (items, 0..) |item, i| names[i] = common.tr(item.label).ptr;
    names[items.len] = null;
    return gtk.DropDown.newFromStrings(@ptrCast(&names));
}

fn timeRow(h: *gtk.SpinButton, m: *gtk.SpinButton, half: *gtk.DropDown, twelve: bool) *gtk.Box {
    const row = gtk.Box.new(.horizontal, 4);
    row.append(h.as(gtk.Widget));
    row.append(gtk.Label.new(":").as(gtk.Widget));
    row.append(m.as(gtk.Widget));
    if (twelve) row.append(half.as(gtk.Widget));
    return row;
}

/// The minute of the day from the spin buttons (and AM/PM on the 12-hour clock).
fn minuteOf(self: *const Editor, h: *gtk.SpinButton, m: *gtk.SpinButton, half: *gtk.DropDown) u16 {
    var hour: i32 = h.getValueAsInt();
    if (self.twelve) {
        hour = @mod(hour, 12);
        if (ampm[@min(half.getSelected(), 1)].pm) hour += 12;
    }
    return @intCast(hour * 60 + m.getValueAsInt());
}

/// The hour spin button: 0-23, or 1-12 on the 12-hour clock.
fn hourSpin(twelve: bool, minute: u16) *gtk.SpinButton {
    const h24 = minute / 60;
    if (!twelve) return spin(0, 23, h24);
    return spin(1, 12, if (h24 % 12 == 0) 12 else h24 % 12);
}

fn spin(min: f64, max: f64, value: u16) *gtk.SpinButton {
    const s = gtk.SpinButton.newWithRange(min, max, 1);
    s.setValue(@floatFromInt(value));
    s.setWrap(1);
    s.setNumeric(1);
    return s;
}

/// Opens the editor for `existing`, or for a new event on `date`.
pub fn open(app: *App, existing: ?*const events.Event, date: Date) void {
    openWith(app, existing, date, 9 * 60);
}

/// Opens the editor for a new event on `date` at `minute` (an hour long), as a double click in the week or day
/// view does.
pub fn openAt(app: *App, date: Date, minute: u16) void {
    openWith(app, null, date, minute);
}

fn openWith(app: *App, existing: ?*const events.Event, date: Date, first: u16) void {
    const a = app.allocator;
    const self = a.create(Editor) catch return;
    // An edit that cannot keep the event's id would save a copy: not started then.
    const kept_id: ?[:0]u8 = if (existing) |e| (a.dupeSentinel(u8, e.id, 0) catch {
        a.destroy(self);
        return;
    }) else null;
    const ev: events.Event = if (existing) |e| e.* else .{
        .id = "",
        .title = "",
        .date = date,
        .end_date = date,
        .start = @min(first, 23 * 60 + 59),
        .end = @min(first + 60, 23 * 60 + 59),
    };
    self.* = .{
        .allocator = a,
        .app = app,
        .window = gtk.Window.new(),
        .id = kept_id,
        .title = gtk.Entry.new(),
        .location = gtk.Entry.new(),
        .all_day = gtk.CheckButton.newWithLabel(common.tr("All day")),
        .start_date = gtk.Entry.new(),
        .end_date = gtk.Entry.new(),
        .twelve = app.twelve_hour,
        .start_ampm = dropDown(ampm),
        .end_ampm = dropDown(ampm),
        .start_h = hourSpin(app.twelve_hour, ev.start),
        .start_m = spin(0, 59, ev.start % 60),
        .end_h = hourSpin(app.twelve_hour, ev.end),
        .end_m = spin(0, 59, ev.end % 60),
        .times = gtk.Box.new(.vertical, 8),
        .end_times = gtk.Box.new(.vertical, 8),
        .repeat = dropDown(repeats),
        .more_box = gtk.Box.new(.vertical, 6),
        .add_more = gtk.Button.newWithLabel(common.tr("Add another reminder")),
        .rep = repeatui.RepeatBox.init(),
        .remind = dropDown(reminders),
        .color = dropDown(colors),
        .calendar = calendarDropDown(app),
        .categories = gtk.Entry.new(),
        .zone = gtk.Entry.new(),
        .notes = gtk.TextView.new(),
        .error_label = gtk.Label.new(""),
    };

    const w = self.window;
    w.setTitle(if (existing != null) common.tr("Edit event") else common.tr("New event"));
    w.setModal(1);
    common.dialogs.closeOnEscape(w);
    w.setTransientFor(app.window.as(gtk.Window));
    w.setDefaultSize(440, -1);
    w.as(gtk.Widget).addCssClass("dkde");

    // The whole text: `zstr`'s buffers are for short labels, and what was cut
    // off here was lost at Save.
    setWhole(a, self.title.as(gtk.Editable), ev.title);
    self.title.setPlaceholderText(common.tr("Title"));
    self.title.as(gtk.Widget).setHexpand(1);
    setWhole(a, self.location.as(gtk.Editable), ev.location);
    self.location.setPlaceholderText(common.tr("Place"));
    var db: [16]u8 = undefined;
    self.start_date.as(gtk.Editable).setText(zstr(events.formatDate(&db, ev.date)));
    self.end_date.as(gtk.Editable).setText(zstr(events.formatDate(&db, ev.end_date)));
    // Room for the whole date: beside the time boxes it was squeezed to two characters.
    inline for (.{ self.start_date, self.end_date }) |entry| {
        entry.as(gtk.Editable).setWidthChars(10);
        entry.as(gtk.Editable).setMaxWidthChars(10);
    }
    self.start_date.setPlaceholderText("YYYY-MM-DD");
    self.end_date.setPlaceholderText("YYYY-MM-DD");
    self.all_day.setActive(@intFromBool(ev.all_day));
    _ = gtk.CheckButton.signals.toggled.connect(self.all_day, *Editor, &onAllDay, self, .{});
    const hide_times = @intFromBool(!ev.all_day);

    for (repeats, 0..) |r, i| if (r.value == ev.repeat) self.repeat.setSelected(@intCast(i));
    self.rep.connect();
    {
        // The section shows what the rule says; a rule it cannot show is kept untouched.
        var spec: repeat_mod.Spec = .{ .freq = if (ev.repeat == .none) .weekly else freqOf(ev.repeat) };
        var kept = false;
        if (ev.rrule.len > 0 and ev.repeat != .none) {
            if (common.rrule.parse(ev.rrule)) |rule| {
                if (repeat_mod.fromRule(rule, ev.date)) |s| spec = s else kept = true;
            } else kept = true;
        }
        self.rep.load(spec, ev.date, kept);
        self.rep.setFreq(if (ev.repeat == .none) null else spec.freq);
        _ = gobject.Object.signals.notify.connect(self.repeat, *Editor, &onRepeat, self, .{ .detail = "selected" });
    }
    self.start_ampm.setSelected(if (ev.start >= 12 * 60) 1 else 0);
    self.end_ampm.setSelected(if (ev.end >= 12 * 60) 1 else 0);
    for (colors, 0..) |c, i| if (c.value == ev.color) self.color.setSelected(@intCast(i));
    var pick: ?usize = null;
    for (reminders, 0..) |r, i| if (r.minutes == ev.remind) {
        pick = i;
    };
    // A reminder the list does not offer (an imported 90 minutes) is added to it:
    // choosing "No reminder" for it would take it away at the next Save.
    self.kept_remind = -1;
    if (pick == null and ev.remind >= 0) if (self.remind.getModel()) |model| {
        var named: [48]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&named, "{d} minutes before", .{ev.remind}, 0) catch "";
        const list: *gtk.StringList = @ptrCast(@alignCast(model));
        list.append(text);
        self.kept_remind = ev.remind;
        pick = reminders.len;
    };
    self.remind.setSelected(@intCast(pick orelse 0));
    for (app.cals.items, 0..) |c, i| if (std.mem.eql(u8, c.id, ev.calendar)) self.calendar.setSelected(@intCast(i + 1));
    setWhole(a, self.categories.as(gtk.Editable), ev.categories);
    setWhole(a, self.zone.as(gtk.Editable), ev.tz);
    {
        var it = std.mem.tokenizeScalar(u8, ev.remind_more, ',');
        while (it.next()) |t| {
            const v = std.fmt.parseInt(i32, std.mem.trim(u8, t, " "), 10) catch continue;
            if (v >= 0) addMoreRow(self, v);
        }
        refreshAddMore(self);
    }

    self.notes.setWrapMode(.word_char);
    self.notes.setLeftMargin(6);
    self.notes.setTopMargin(6);
    if (a.dupeSentinel(u8, ev.notes, 0)) |notes_z| {
        defer a.free(notes_z);
        self.notes.getBuffer().setText(notes_z, -1);
    } else |_| {}
    const notes_scroll = gtk.ScrolledWindow.new();
    notes_scroll.setChild(self.notes.as(gtk.Widget));
    notes_scroll.setMinContentHeight(80);
    notes_scroll.as(gtk.Widget).addCssClass("frame");

    // Times: start and end on their own rows, hidden for an all-day event.
    const grid = gtk.Grid.new();
    grid.setRowSpacing(8);
    grid.setColumnSpacing(10);
    var row: c_int = 0;
    grid.attach(label("Title"), 0, row, 1, 1);
    grid.attach(self.title.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(label("Place"), 0, row, 1, 1);
    grid.attach(self.location.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(self.all_day.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(label("Starts"), 0, row, 1, 1);
    const starts = gtk.Box.new(.horizontal, 8);
    starts.append(self.start_date.as(gtk.Widget));
    starts.append(timeRowWrap(self, true));
    grid.attach(starts.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(label("Ends"), 0, row, 1, 1);
    const ends = gtk.Box.new(.horizontal, 8);
    ends.append(self.end_date.as(gtk.Widget));
    ends.append(timeRowWrap(self, false));
    grid.attach(ends.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(label("Repeat"), 0, row, 1, 1);
    grid.attach(self.repeat.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(self.rep.box.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(label("Reminder"), 0, row, 1, 1);
    grid.attach(self.remind.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(self.more_box.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    self.add_more.as(gtk.Widget).addCssClass("flat");
    self.add_more.as(gtk.Widget).setHalign(.start);
    _ = gtk.Button.signals.clicked.connect(self.add_more, *Editor, &onAddMore, self, .{});
    grid.attach(self.add_more.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(label("Time zone"), 0, row, 1, 1);
    self.zone.setPlaceholderText(common.tr("This computer's time, or e.g. America/New_York"));
    self.zone.as(gtk.Widget).setTooltipText(common.tr("The zone the start and end are written in. The calendar shows the event at your local time; a reminder fires at your local time too."));
    grid.attach(self.zone.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(label("Calendar"), 0, row, 1, 1);
    grid.attach(self.calendar.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(label("Labels"), 0, row, 1, 1);
    self.categories.setPlaceholderText(common.tr("Client, Urgent (separate with commas)"));
    grid.attach(self.categories.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(label("Colour"), 0, row, 1, 1);
    grid.attach(self.color.as(gtk.Widget), 1, row, 1, 1);
    row += 1;
    grid.attach(label("Notes"), 0, row, 1, 1);
    grid.attach(notes_scroll.as(gtk.Widget), 1, row, 1, 1);

    self.error_label.setXalign(0);
    self.error_label.setWrap(1);
    self.error_label.as(gtk.Widget).addCssClass("error");

    const hint = gtk.Label.new(common.tr("Reminders are sent by the panel, so it has to be running."));
    hint.setXalign(0);
    hint.setWrap(1);
    hint.as(gtk.Widget).addCssClass("dim-label");
    hint.as(gtk.Widget).setVisible(@intFromBool(!panelRunning(a)));

    const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
    const save = gtk.Button.newWithLabel(common.tr("Save"));
    save.as(gtk.Widget).addCssClass("suggested-action");
    _ = gtk.Button.signals.clicked.connect(cancel, *Editor, &onCancel, self, .{});
    _ = gtk.Button.signals.clicked.connect(save, *Editor, &onSave, self, .{});
    const buttons = gtk.Box.new(.horizontal, 8);
    buttons.as(gtk.Widget).setHalign(.end);
    buttons.append(cancel.as(gtk.Widget));
    buttons.append(save.as(gtk.Widget));

    const box = gtk.Box.new(.vertical, 10);
    common.widgets.margins(box.as(gtk.Widget), 14);
    // The fields scroll when the screen is too short for all of them; Save and Cancel stay in view.
    const fields = gtk.Box.new(.vertical, 10);
    fields.append(grid.as(gtk.Widget));
    fields.append(self.error_label.as(gtk.Widget));
    fields.append(hint.as(gtk.Widget));
    const fields_scroll = gtk.ScrolledWindow.new();
    fields_scroll.setChild(fields.as(gtk.Widget));
    fields_scroll.setPolicy(.never, .automatic);
    fields_scroll.setPropagateNaturalHeight(1);
    fields_scroll.setMaxContentHeight(520);
    box.append(fields_scroll.as(gtk.Widget));
    box.append(buttons.as(gtk.Widget));
    w.setChild(box.as(gtk.Widget));

    _ = gtk.Widget.signals.destroy.connect(w, *Editor, &onDestroy, self, .{});
    self.times.as(gtk.Widget).setVisible(hide_times);
    self.end_times.as(gtk.Widget).setVisible(hide_times);
    w.present();
}

/// The hour and minute spin buttons of the start or end time. The all-day
/// check hides both rows.
fn timeRowWrap(self: *Editor, start: bool) *gtk.Widget {
    const r = if (start) timeRow(self.start_h, self.start_m, self.start_ampm, self.twelve) else timeRow(self.end_h, self.end_m, self.end_ampm, self.twelve);
    if (start) self.times = r else self.end_times = r;
    return r.as(gtk.Widget);
}

fn onAllDay(button: *gtk.CheckButton, self: *Editor) callconv(.c) void {
    const visible = @intFromBool(button.getActive() == 0);
    self.times.as(gtk.Widget).setVisible(visible);
    self.end_times.as(gtk.Widget).setVisible(visible);
}

fn onCancel(_: *gtk.Button, self: *Editor) callconv(.c) void {
    self.window.destroy();
}

fn onDestroy(_: *gtk.Window, self: *Editor) callconv(.c) void {
    if (self.id) |id| self.allocator.free(id);
    self.allocator.destroy(self);
}

fn fail(self: *Editor, comptime message: [:0]const u8) void {
    self.error_label.setText(common.tr(message));
}

fn addMoreRow(self: *Editor, minutes: i32) void {
    var slot: ?usize = null;
    for (self.more_used, 0..) |u, i| if (!u) {
        slot = i;
        break;
    };
    const i = slot orelse return;
    const drop = dropDown(reminders[1..]);
    var kept: i32 = -1;
    var pick: ?usize = null;
    for (reminders[1..], 0..) |r, k| if (r.minutes == minutes) {
        pick = k;
    };
    if (pick == null) {
        if (drop.getModel()) |model| {
            var named: [48]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&named, "{d} minutes before", .{minutes}, 0) catch "";
            const list: *gtk.StringList = @ptrCast(@alignCast(model));
            list.append(text);
            kept = minutes;
            pick = reminders.len - 1;
        }
    }
    drop.setSelected(@intCast(pick orelse 0));
    const row = gtk.Box.new(.horizontal, 6);
    drop.as(gtk.Widget).setHexpand(1);
    row.append(drop.as(gtk.Widget));
    const remove = gtk.Button.newFromIconName("list-remove-symbolic");
    remove.as(gtk.Widget).setTooltipText(common.tr("Remove this reminder"));
    row.append(remove.as(gtk.Widget));
    self.more[i] = .{ .editor = self, .row = row, .drop = drop, .kept = kept, .index = i };
    self.more_used[i] = true;
    _ = gtk.Button.signals.clicked.connect(remove, *MoreRow, &onRemoveMore, &self.more[i], .{});
    self.more_box.append(row.as(gtk.Widget));
    refreshAddMore(self);
}

fn refreshAddMore(self: *Editor) void {
    var n: usize = 0;
    for (self.more_used) |u| n += @intFromBool(u);
    self.add_more.as(gtk.Widget).setVisible(@intFromBool(n < self.more_used.len));
}

fn onAddMore(_: *gtk.Button, self: *Editor) callconv(.c) void {
    // A new row starts at a day before: the usual second warning.
    addMoreRow(self, 1440);
}

fn onRemoveMore(_: *gtk.Button, r: *MoreRow) callconv(.c) void {
    const self = r.editor;
    self.more_box.remove(r.row.as(gtk.Widget));
    self.more_used[r.index] = false;
    refreshAddMore(self);
}

/// The extra reminders as the event stores them: minutes separated by commas.
fn moreText(self: *Editor, buf: []u8) []const u8 {
    var n: usize = 0;
    for (self.more_used, 0..) |used, i| {
        if (!used) continue;
        const r = &self.more[i];
        const sel = r.drop.getSelected();
        const minutes: i32 = if (r.kept >= 0 and sel == reminders.len - 1) r.kept else reminders[1 + @min(sel, reminders.len - 2)].minutes;
        const w = std.fmt.bufPrint(buf[n..], "{s}{d}", .{ if (n > 0) "," else "", minutes }) catch break;
        n += w.len;
    }
    return buf[0..n];
}

/// "No calendar" and then the local calendars by name.
pub fn calendarDropDown(app: *App) *gtk.DropDown {
    var names: [65]?[*:0]const u8 = @splat(null);
    names[0] = common.tr("No calendar").ptr;
    // The names are held until the list has copied them.
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    for (app.cals.items, 0..) |c, i| {
        if (i >= 63) break;
        names[i + 1] = (arena.allocator().dupeSentinel(u8, c.name, 0) catch break).ptr;
    }
    return gtk.DropDown.newFromStrings(@ptrCast(&names));
}

/// Trims each label and drops empty and repeated ones (any case), joined by commas.
pub fn cleanLabels(buf: []u8, text: []const u8) []const u8 {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, text, ',');
    while (it.next()) |raw| {
        const word = std.mem.trim(u8, raw, " \t\r\n");
        if (word.len == 0) continue;
        // Already there?
        var dup = false;
        var seen = std.mem.tokenizeScalar(u8, buf[0..n], ',');
        while (seen.next()) |s| if (std.ascii.eqlIgnoreCase(s, word)) {
            dup = true;
        };
        if (dup) continue;
        const need = word.len + @as(usize, @intFromBool(n > 0));
        if (n + need > buf.len) break;
        if (n > 0) {
            buf[n] = ',';
            n += 1;
        }
        @memcpy(buf[n..][0..word.len], word);
        n += word.len;
    }
    return buf[0..n];
}

fn freqOf(r: events.Repeat) repeat_mod.Freq {
    return switch (r) {
        .daily => .daily,
        .weekly => .weekly,
        .monthly => .monthly,
        .yearly => .yearly,
        .none => .weekly,
    };
}

fn repeatOf(f: repeat_mod.Freq) events.Repeat {
    return switch (f) {
        .daily => .daily,
        .weekly => .weekly,
        .monthly => .monthly,
        .yearly => .yearly,
    };
}

fn onRepeat(_: *gtk.DropDown, _: *gobject.ParamSpec, self: *Editor) callconv(.c) void {
    const kind = repeats[@min(self.repeat.getSelected(), repeats.len - 1)].value;
    // Changing the kind of repeat drops a rule that was kept as it came.
    if (kind != .none) self.rep.kept = false;
    self.rep.setFreq(if (kind == .none) null else freqOf(kind));
}

fn onSave(_: *gtk.Button, self: *Editor) callconv(.c) void {
    const a = self.app.allocator;
    const start_text = std.mem.span(self.start_date.as(gtk.Editable).getText());
    const end_text = std.mem.span(self.end_date.as(gtk.Editable).getText());
    const start_date = events.parseDate(std.mem.trim(u8, start_text, " ")) orelse return fail(self, "The start date must look like 2026-10-31.");
    const end_date = events.parseDate(std.mem.trim(u8, end_text, " ")) orelse return fail(self, "The end date must look like 2026-10-31.");
    if (end_date.days() < start_date.days()) return fail(self, "The event cannot end before it starts.");

    const all_day = self.all_day.getActive() != 0;
    const start = minuteOf(self, self.start_h, self.start_m, self.start_ampm);
    const end = minuteOf(self, self.end_h, self.end_m, self.end_ampm);
    if (!all_day and end_date.eql(start_date) and end < start) return fail(self, "The event cannot end before it starts.");

    const buffer = self.notes.getBuffer();
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    buffer.getBounds(&s, &e);
    const notes = buffer.getText(&s, &e, 0);
    defer glib.free(notes);

    var idbuf: [24]u8 = undefined;
    const id: []const u8 = if (self.id) |existing| existing else events.newId(&idbuf, glib.getRealTime());
    var ev: events.Event = .{
        .id = id,
        .title = std.mem.trim(u8, std.mem.span(self.title.as(gtk.Editable).getText()), " "),
        .location = std.mem.trim(u8, std.mem.span(self.location.as(gtk.Editable).getText()), " "),
        .notes = std.mem.span(notes),
        .date = start_date,
        .end_date = end_date,
        .all_day = all_day,
        .start = start,
        .end = end,
        .repeat = repeats[@min(self.repeat.getSelected(), repeats.len - 1)].value,
        .color = colors[@min(self.color.getSelected(), colors.len - 1)].value,
        .remind = if (self.remind.getSelected() == reminders.len and self.kept_remind >= 0) self.kept_remind else reminders[@min(self.remind.getSelected(), reminders.len - 1)].minutes,
    };
    if (self.id) |existing| if (self.app.list.find(existing)) |old| {
        // Keeps the rule and the skipped days when only the first day moved (tested in events.zig).
        events.carryOver(old, &ev);
    };
    const cal_pick = self.calendar.getSelected();
    ev.calendar = if (cal_pick >= 1 and cal_pick - 1 < self.app.cals.items.len) self.app.cals.items[cal_pick - 1].id else "";
    // Labels: words between commas, each once, no commas inside.
    var label_buf: [240]u8 = undefined;
    ev.categories = cleanLabels(&label_buf, std.mem.span(self.categories.as(gtk.Editable).getText()));
    // A zone that is not known would silently be taken as local time: say so instead of saving it.
    const zone_text = std.mem.trim(u8, std.mem.span(self.zone.as(gtk.Editable).getText()), " ");
    ev.tz = if (ev.all_day or zone_text.len == 0) "" else zone_text;
    if (ev.tz.len > 0 and !common.zones.known(ev.tz)) {
        self.zone.as(gtk.Widget).addCssClass("error");
        self.zone.as(gtk.Widget).setTooltipText(common.tr("That time zone is not known. Use a name like Europe/Paris or America/New_York."));
        _ = self.zone.as(gtk.Widget).grabFocus();
        return;
    }
    self.zone.as(gtk.Widget).removeCssClass("error");
    var more_buf: [96]u8 = undefined;
    ev.remind_more = moreText(self, &more_buf);
    var rule_buf: [400]u8 = undefined;
    if (ev.repeat != .none and !self.rep.kept) {
        self.rep.freq = freqOf(ev.repeat);
        const spec = self.rep.read(start_date) catch return fail(self, "The repeat must end on a real date, not before the event starts (2026-10-31).");
        const t = repeat_mod.text(&rule_buf, spec, start_date);
        // The rule is kept in the event for the plain "every week" kind only when it says more than that.
        ev.rrule = a.dupe(u8, t) catch return fail(self, "The event could not be saved.");
    }
    defer if (ev.repeat != .none and !self.rep.kept) a.free(ev.rrule);
    events.save(a, &self.app.cfg, ev) catch return fail(self, "The event could not be saved.");
    self.app.eventsChanged();
    self.window.destroy();
}

/// Whether the panel (which sends the reminders) is up: its socket exists.
fn panelRunning(allocator: std.mem.Allocator) bool {
    const path = std.fmt.allocPrintSentinel(allocator, "{s}/dkde/panel.sock", .{std.mem.span(glib.getUserRuntimeDir())}, 0) catch return true;
    defer allocator.free(path);
    return glib.fileTest(path, .{ .exists = true }) != 0;
}

fn setWhole(a: std.mem.Allocator, box: *gtk.Editable, text: []const u8) void {
    const z = a.dupeSentinel(u8, text, 0) catch return;
    defer a.free(z);
    box.setText(z);
}

fn zstr(text: []const u8) [:0]const u8 {
    const Ring = struct {
        var bufs: [4][1024]u8 = undefined;
        var next: usize = 0;
    };
    const buf = &Ring.bufs[Ring.next];
    Ring.next = (Ring.next + 1) % Ring.bufs.len;
    const n = @min(text.len, buf.len - 1);
    @memcpy(buf[0..n], text[0..n]);
    buf[n] = 0;
    return buf[0..n :0];
}

test "labels are tidied" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Client,urgent", cleanLabels(&buf, " Client , urgent,,CLIENT, Urgent "));
    try std.testing.expectEqualStrings("", cleanLabels(&buf, " , ,"));
    var small: [8]u8 = undefined;
    try std.testing.expectEqualStrings("abc,def", cleanLabels(&small, "abc,def,ghi"));
}
