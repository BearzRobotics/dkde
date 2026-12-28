// SPDX-License-Identifier: GPL-2.0-or-later
//! The Tasks page of dkde-calendar: to-dos grouped by Overdue / Today / Upcoming / No date / Done, a quick-add box,
//! and a small window to edit one. The data and the .ics side are in common/todos.zig.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");
const main = @import("main.zig");
const editor = @import("editor.zig");
const views_mod = @import("views.zig");

const todos = common.todos;
const events = common.events;
const Date = events.Date;
const App = main.CalendarApp;

fn zstr(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0) catch "";
}

// ---- the page ----------------------------------------------------------------------------------------

const Group = enum { overdue, today, upcoming, nodate, done };

fn groupOf(t: *const todos.Todo, today: Date, now_minute: u16) Group {
    if (t.done) return .done;
    if (todos.overdue(t, today, now_minute)) return .overdue;
    const due = t.due orelse return .nodate;
    return if (due.days() == today.days()) .today else .upcoming;
}

fn groupTitle(g: Group) [:0]const u8 {
    return switch (g) {
        .overdue => common.tr("Overdue"),
        .today => common.tr("Today"),
        .upcoming => common.tr("Upcoming"),
        .nodate => common.tr("No date"),
        .done => common.tr("Done"),
    };
}

/// `allocator` is its own: the row goes after the app, when the window is destroyed.
const Ctx = struct { app: *App, allocator: std.mem.Allocator, id: []u8 };

fn ctxFor(app: *App, id: []const u8) ?*Ctx {
    const c = app.allocator.create(Ctx) catch return null;
    c.* = .{ .app = app, .allocator = app.allocator, .id = app.allocator.dupe(u8, id) catch {
        app.allocator.destroy(c);
        return null;
    } };
    return c;
}

fn ctxGone(_: *gtk.Widget, c: *Ctx) callconv(.c) void {
    c.allocator.free(c.id);
    c.allocator.destroy(c);
}

/// Fills `box` (cleared first) with the page. `query` narrows it to matching to-dos.
pub fn fill(app: *App, box: *gtk.Box, query: []const u8) void {
    common.widgets.clear(box);
    box.as(gtk.Widget).setMarginTop(8);
    box.as(gtk.Widget).setMarginBottom(8);

    // Quick add: type, press Enter.
    const add_row = gtk.Box.new(.horizontal, 6);
    const entry = gtk.Entry.new();
    entry.as(gtk.Widget).setHexpand(1);
    entry.setPlaceholderText(common.tr("Add a task and press Enter, or use New task for a due day"));
    _ = gtk.Entry.signals.activate.connect(entry, *App, &onQuickAdd, app, .{});
    add_row.append(entry.as(gtk.Widget));
    const full = gtk.Button.newWithLabel(common.tr("New task\u{2026}"));
    _ = gtk.Button.signals.clicked.connect(full, *App, &onNew, app, .{});
    add_row.append(full.as(gtk.Widget));
    const show = gtk.CheckButton.newWithLabel(common.tr("Show done"));
    show.setActive(@intFromBool(app.show_done_todos));
    _ = gtk.CheckButton.signals.toggled.connect(show, *App, &onShowDone, app, .{});
    add_row.append(show.as(gtk.Widget));
    box.append(add_row.as(gtk.Widget));

    const now = glib.DateTime.newNowLocal();
    var now_minute: u16 = 0;
    if (now) |n| {
        now_minute = @intCast(n.getHour() * 60 + n.getMinute());
        n.unref();
    }
    var shown_any = false;
    for (std.enums.values(Group)) |g| {
        if (g != .done or app.show_done_todos) {
            var count: usize = 0;
            for (app.todo_list.items) |*t| {
                if (groupOf(t, app.today, now_minute) != g) continue;
                if (query.len > 0 and !todos.matches(t, query)) continue;
                if (count == 0) heading(box, g);
                count += 1;
                row(app, box, t, g == .overdue);
            }
            if (count > 0) shown_any = true;
        }
    }
    if (!shown_any) {
        const none = gtk.Label.new(if (query.len > 0) common.tr("No task matches.") else common.tr("No tasks. Add one above."));
        none.setXalign(0);
        none.as(gtk.Widget).addCssClass("dim-label");
        none.as(gtk.Widget).setMarginTop(12);
        box.append(none.as(gtk.Widget));
    }
}

fn heading(box: *gtk.Box, g: Group) void {
    const l = gtk.Label.new(groupTitle(g));
    l.setXalign(0);
    l.as(gtk.Widget).addCssClass("heading");
    l.as(gtk.Widget).setMarginTop(10);
    if (g == .overdue) l.as(gtk.Widget).addCssClass("error");
    box.append(l.as(gtk.Widget));
}

fn dueText(app: *App, buf: []u8, t: *const todos.Todo) []const u8 {
    const due = t.due orelse return "";
    var w: std.Io.Writer = .fixed(buf);
    var db: [16]u8 = undefined;
    w.print("{s}", .{events.formatDate(&db, due)}) catch {};
    if (t.due_time) |m| {
        var tb: [16]u8 = undefined;
        w.print(" {s}", .{if (app.twelve_hour) events.formatTime12(&tb, m) else events.formatTime(&tb, m)}) catch {};
    }
    return w.buffered();
}

fn row(app: *App, box: *gtk.Box, t: *const todos.Todo, late: bool) void {
    const r = gtk.Box.new(.horizontal, 8);
    r.as(gtk.Widget).setMarginTop(2);
    const check = gtk.CheckButton.new();
    check.setActive(@intFromBool(t.done));
    r.append(check.as(gtk.Widget));

    const text = gtk.Box.new(.vertical, 0);
    text.as(gtk.Widget).setHexpand(1);
    // A long title is cut (with an ellipsis), not dropped: the buffer holds the longest case.
    var tb: [760]u8 = undefined;
    const shown = shortTitle(t.title);
    const title = gtk.Label.new(if (t.done)
        zstr(&tb, "<s>{s}</s>{s}", .{ escapeMarkup(shown.text), if (shown.cut) "\u{2026}" else "" })
    else
        zstr(&tb, "{s}{s}", .{ shown.text, if (shown.cut) "\u{2026}" else "" }));
    if (t.done) title.setUseMarkup(1);
    title.setXalign(0);
    title.setWrap(1);
    text.append(title.as(gtk.Widget));

    // The second line: due, priority, calendar, labels.
    var mb: [300]u8 = undefined;
    var w: std.Io.Writer = .fixed(&mb);
    var db: [48]u8 = undefined;
    const due = dueText(app, &db, t);
    if (due.len > 0) w.print("{s}", .{due}) catch {};
    if (t.priority == .high) w.print("{s}{s}", .{ if (w.end > 0) "  \u{b7}  " else "", common.tr("High priority") }) catch {};
    if (t.priority == .low) w.print("{s}{s}", .{ if (w.end > 0) "  \u{b7}  " else "", common.tr("Low priority") }) catch {};
    if (t.calendar.len > 0) if (app.cals.find(t.calendar)) |c| w.print("{s}{s}", .{ if (w.end > 0) "  \u{b7}  " else "", c.name }) catch {};
    if (t.categories.len > 0) w.print("{s}{s}", .{ if (w.end > 0) "  \u{b7}  " else "", t.categories }) catch {};
    if (w.end > 0) {
        var zb: [320]u8 = undefined;
        const meta = gtk.Label.new(zstr(&zb, "{s}", .{w.buffered()}));
        meta.setXalign(0);
        meta.as(gtk.Widget).addCssClass("dim-label");
        meta.as(gtk.Widget).addCssClass("caption");
        if (late) meta.as(gtk.Widget).addCssClass("error");
        text.append(meta.as(gtk.Widget));
    }
    r.append(text.as(gtk.Widget));

    const edit = gtk.Button.newFromIconName("document-edit-symbolic");
    edit.as(gtk.Widget).addCssClass("flat");
    edit.as(gtk.Widget).setTooltipText(common.tr("Edit this task"));
    r.append(edit.as(gtk.Widget));
    const del = gtk.Button.newFromIconName("user-trash-symbolic");
    del.as(gtk.Widget).addCssClass("flat");
    del.as(gtk.Widget).setTooltipText(common.tr("Delete this task"));
    r.append(del.as(gtk.Widget));

    if (ctxFor(app, t.id)) |c| {
        _ = gtk.CheckButton.signals.toggled.connect(check, *Ctx, &onToggle, c, .{});
        _ = gtk.Button.signals.clicked.connect(edit, *Ctx, &onEdit, c, .{});
        _ = gtk.Button.signals.clicked.connect(del, *Ctx, &onDelete, c, .{});
        _ = gtk.Widget.signals.destroy.connect(r.as(gtk.Widget), *Ctx, &ctxGone, c, .{});
    }
    box.append(r.as(gtk.Widget));
}

const Short = struct { text: []const u8, cut: bool };

/// `title` cut to what a row can hold (between characters).
fn shortTitle(title: []const u8) Short {
    const text = views_mod.cut(title, 300);
    return .{ .text = text, .cut = text.len < title.len };
}

/// `text` with the characters that are markup made harmless (in one of a few buffers that are reused).
fn escapeMarkup(text: []const u8) []const u8 {
    const Ring = struct {
        var bufs: [4][700]u8 = undefined;
        var next: usize = 0;
    };
    const out = &Ring.bufs[Ring.next];
    Ring.next = (Ring.next + 1) % Ring.bufs.len;
    var n: usize = 0;
    for (text) |c| {
        const rep: []const u8 = switch (c) {
            '<' => "&lt;",
            '>' => "&gt;",
            '&' => "&amp;",
            else => &[_]u8{c},
        };
        if (n + rep.len > out.len) break;
        @memcpy(out[n..][0..rep.len], rep);
        n += rep.len;
    }
    return out[0..n];
}

// ---- actions -----------------------------------------------------------------------------------------

fn newId(buf: []u8) []const u8 {
    return events.newId(buf, glib.getRealTime());
}

fn onQuickAdd(entry: *gtk.Entry, app: *App) callconv(.c) void {
    const text = std.mem.trim(u8, std.mem.span(entry.as(gtk.Editable).getText()), " ");
    if (text.len == 0) return;
    var idb: [24]u8 = undefined;
    todos.save(app.allocator, &app.cfg, .{ .id = newId(&idb), .title = text }) catch return;
    app.todosChanged();
}

fn onNew(_: *gtk.Button, app: *App) callconv(.c) void {
    openEditor(app, null);
}

fn onShowDone(button: *gtk.CheckButton, app: *App) callconv(.c) void {
    app.show_done_todos = button.getActive() != 0;
    // Not now: this button is part of what is rebuilt.
    app.refreshLater();
}

fn onToggle(button: *gtk.CheckButton, c: *Ctx) callconv(.c) void {
    const app = c.app;
    const old = app.todo_list.find(c.id) orelse return;
    var t = old.*;
    t.done = button.getActive() != 0;
    t.completed = if (t.done) app.today else null;
    todos.save(app.allocator, &app.cfg, t) catch return;
    // The rows are rebuilt from the file, but not under the button that was just clicked.
    app.todoReloadLater();
}

fn onEdit(_: *gtk.Button, c: *Ctx) callconv(.c) void {
    if (c.app.todo_list.find(c.id)) |t| openEditor(c.app, t);
}

fn onDelete(_: *gtk.Button, c: *Ctx) callconv(.c) void {
    todos.remove(c.app.allocator, &c.app.cfg, c.id) catch return;
    c.app.todoReloadLater();
}

// ---- the editor window -------------------------------------------------------------------------------

const priorities = [_]struct { label: [:0]const u8, value: todos.Priority }{
    .{ .label = "No priority", .value = .none },
    .{ .label = "High", .value = .high },
    .{ .label = "Medium", .value = .medium },
    .{ .label = "Low", .value = .low },
};

const Editor = struct {
    app: *App,
    /// The editor's window goes with the main one, after the app is freed: not the app's allocator.
    allocator: std.mem.Allocator,
    window: *gtk.Window,
    id: ?[]u8,
    title: *gtk.Entry,
    due: *gtk.Entry,
    time: *gtk.Entry,
    priority: *gtk.DropDown,
    calendar: *gtk.DropDown,
    categories: *gtk.Entry,
    notes: *gtk.TextView,
    error_label: *gtk.Label,
    done: bool,
    completed: ?Date,
};

/// `text` whole: a box shown empty because the text was long would be saved empty.
fn setText(a: std.mem.Allocator, e: *gtk.Entry, text: []const u8) !void {
    const z = try a.dupeSentinel(u8, text, 0);
    defer a.free(z);
    e.as(gtk.Editable).setText(z);
}

pub fn openEditor(app: *App, existing: ?*const todos.Todo) void {
    const a = app.allocator;
    const self = a.create(Editor) catch return;
    // An edit that cannot keep its task's id would save a copy: not started then.
    const kept_id: ?[]u8 = if (existing) |t| (a.dupe(u8, t.id) catch {
        a.destroy(self);
        return;
    }) else null;
    var names: [5]?[*:0]const u8 = undefined;
    inline for (priorities, 0..) |p, i| names[i] = common.tr(p.label).ptr;
    names[priorities.len] = null;
    self.* = .{
        .app = app,
        .allocator = a,
        .window = gtk.Window.new(),
        .id = kept_id,
        .title = gtk.Entry.new(),
        .due = gtk.Entry.new(),
        .time = gtk.Entry.new(),
        .priority = gtk.DropDown.newFromStrings(@ptrCast(&names)),
        .calendar = editor.calendarDropDown(app),
        .categories = gtk.Entry.new(),
        .notes = gtk.TextView.new(),
        .error_label = gtk.Label.new(""),
        .done = if (existing) |t| t.done else false,
        .completed = if (existing) |t| t.completed else null,
    };
    const w = self.window;
    w.setTitle(if (existing != null) common.tr("Edit task") else common.tr("New task"));
    w.setTransientFor(app.window.as(gtk.Window));
    w.setDefaultSize(440, -1);
    w.as(gtk.Widget).addCssClass("dkde");
    common.dialogs.closeOnEscape(w);

    const grid = gtk.Grid.new();
    grid.setRowSpacing(8);
    grid.setColumnSpacing(12);
    common.widgets.margins(grid.as(gtk.Widget), 14);
    var row_n: c_int = 0;
    const L = struct {
        fn make(comptime text: [:0]const u8) *gtk.Widget {
            const l = gtk.Label.new(common.tr(text));
            l.setXalign(0);
            return l.as(gtk.Widget);
        }
    };
    self.title.as(gtk.Widget).setHexpand(1);
    self.title.setPlaceholderText(common.tr("What needs doing"));
    self.due.setPlaceholderText(common.tr("2026-12-31, or empty for no date"));
    self.time.setPlaceholderText(common.tr("14:30, or empty"));
    self.categories.setPlaceholderText(common.tr("Client, Urgent (separate with commas)"));
    grid.attach(L.make("Task"), 0, row_n, 1, 1);
    grid.attach(self.title.as(gtk.Widget), 1, row_n, 1, 1);
    row_n += 1;
    grid.attach(L.make("Due day"), 0, row_n, 1, 1);
    grid.attach(self.due.as(gtk.Widget), 1, row_n, 1, 1);
    row_n += 1;
    grid.attach(L.make("Due time"), 0, row_n, 1, 1);
    grid.attach(self.time.as(gtk.Widget), 1, row_n, 1, 1);
    row_n += 1;
    grid.attach(L.make("Priority"), 0, row_n, 1, 1);
    grid.attach(self.priority.as(gtk.Widget), 1, row_n, 1, 1);
    row_n += 1;
    grid.attach(L.make("Calendar"), 0, row_n, 1, 1);
    grid.attach(self.calendar.as(gtk.Widget), 1, row_n, 1, 1);
    row_n += 1;
    grid.attach(L.make("Labels"), 0, row_n, 1, 1);
    grid.attach(self.categories.as(gtk.Widget), 1, row_n, 1, 1);
    row_n += 1;
    grid.attach(L.make("Notes"), 0, row_n, 1, 1);
    const sw = gtk.ScrolledWindow.new();
    sw.setChild(self.notes.as(gtk.Widget));
    sw.as(gtk.Widget).setSizeRequest(-1, 90);
    self.notes.setWrapMode(.word_char);
    grid.attach(sw.as(gtk.Widget), 1, row_n, 1, 1);
    row_n += 1;
    self.error_label.as(gtk.Widget).addCssClass("error");
    self.error_label.setXalign(0);
    grid.attach(self.error_label.as(gtk.Widget), 0, row_n, 2, 1);
    row_n += 1;

    const buttons = gtk.Box.new(.horizontal, 8);
    buttons.as(gtk.Widget).setHalign(.end);
    const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
    const save = gtk.Button.newWithLabel(common.tr("Save"));
    save.as(gtk.Widget).addCssClass("suggested-action");
    buttons.append(cancel.as(gtk.Widget));
    buttons.append(save.as(gtk.Widget));
    grid.attach(buttons.as(gtk.Widget), 0, row_n, 2, 1);
    _ = gtk.Button.signals.clicked.connect(cancel, *Editor, &onCancel, self, .{});
    _ = gtk.Button.signals.clicked.connect(save, *Editor, &onSave, self, .{});
    _ = gtk.Entry.signals.activate.connect(self.title, *Editor, &onEnter, self, .{});
    _ = gtk.Widget.signals.destroy.connect(w.as(gtk.Widget), *Editor, &onDestroy, self, .{});

    if (existing) |t| {
        setText(a, self.title, t.title) catch return w.destroy();
        var db: [16]u8 = undefined;
        if (t.due) |d| setText(a, self.due, events.formatDate(&db, d)) catch return w.destroy();
        var tb: [8]u8 = undefined;
        if (t.due_time) |m| setText(a, self.time, events.formatTime(&tb, m)) catch return w.destroy();
        setText(a, self.categories, t.categories) catch return w.destroy();
        for (priorities, 0..) |p, i| if (p.value == t.priority) self.priority.setSelected(@intCast(i));
        for (app.cals.items, 0..) |c, i| if (std.mem.eql(u8, c.id, t.calendar)) self.calendar.setSelected(@intCast(i + 1));
        {
            const z = a.dupeSentinel(u8, t.notes, 0) catch return w.destroy();
            defer a.free(z);
            self.notes.getBuffer().setText(z, -1);
        }
    }
    w.setChild(grid.as(gtk.Widget));
    w.present();
    _ = self.title.as(gtk.Widget).grabFocus();
}

fn onDestroy(_: *gtk.Widget, self: *Editor) callconv(.c) void {
    if (self.id) |id| self.allocator.free(id);
    self.allocator.destroy(self);
}

fn onCancel(_: *gtk.Button, self: *Editor) callconv(.c) void {
    self.window.destroy();
}

fn onEnter(_: *gtk.Entry, self: *Editor) callconv(.c) void {
    saveTask(self);
}

fn onSave(_: *gtk.Button, self: *Editor) callconv(.c) void {
    saveTask(self);
}

fn fail(self: *Editor, comptime message: [:0]const u8) void {
    self.error_label.setText(common.tr(message));
}

fn saveTask(self: *Editor) void {
    const title = std.mem.trim(u8, std.mem.span(self.title.as(gtk.Editable).getText()), " ");
    if (title.len == 0) return fail(self, "Give the task a name.");
    const due_text = std.mem.trim(u8, std.mem.span(self.due.as(gtk.Editable).getText()), " ");
    const time_text = std.mem.trim(u8, std.mem.span(self.time.as(gtk.Editable).getText()), " ");
    var due: ?Date = null;
    var due_time: ?u16 = null;
    if (due_text.len > 0) {
        due = events.parseDate(due_text) orelse return fail(self, "The due day must look like 2026-12-31.");
        if (time_text.len > 0) due_time = events.parseTime(time_text) orelse return fail(self, "The due time must look like 14:30.");
    } else if (time_text.len > 0) return fail(self, "A due time needs a due day.");

    const buffer = self.notes.getBuffer();
    var s: gtk.TextIter = undefined;
    var e: gtk.TextIter = undefined;
    buffer.getBounds(&s, &e);
    const notes = buffer.getText(&s, &e, 0);
    defer glib.free(notes);

    var idb: [24]u8 = undefined;
    const id: []const u8 = if (self.id) |x| x else newId(&idb);
    var label_buf: [4096]u8 = undefined;
    const pick = self.calendar.getSelected();
    var t: todos.Todo = .{
        .id = id,
        .title = title,
        .notes = std.mem.span(notes),
        .due = due,
        .due_time = due_time,
        .priority = priorities[@min(self.priority.getSelected(), priorities.len - 1)].value,
        .done = self.done,
        .completed = self.completed,
        .calendar = if (pick >= 1 and pick - 1 < self.app.cals.items.len) self.app.cals.items[pick - 1].id else "",
        .categories = editor.cleanLabels(&label_buf, std.mem.span(self.categories.as(gtk.Editable).getText())),
    };
    // Keep what the editor has no field for (the uid of an imported to-do).
    if (self.id) |x| if (self.app.todo_list.find(x)) |old| {
        t.uid = old.uid;
    };
    todos.save(self.app.allocator, &self.app.cfg, t) catch return fail(self, "The task could not be saved.");
    self.app.todosChanged();
    self.window.destroy();
}

test "a long title is cut between characters, not dropped" {
    var long: [800]u8 = undefined;
    for (0..400) |i| @memcpy(long[i * 2 ..][0..2], "\u{e9}");
    const s = shortTitle(&long);
    try std.testing.expect(s.cut and s.text.len > 0 and s.text.len <= 300 and s.text.len % 2 == 0);
    try std.testing.expect(!shortTitle("short").cut);
}
