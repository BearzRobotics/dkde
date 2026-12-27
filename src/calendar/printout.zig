// SPDX-License-Identifier: GPL-2.0-or-later
//! Printing the calendar: a plain printout, one heading for each day that has something on it and a line for each
//! event, built as Pango markup (pure, so it is tested without a printer), then laid out over pages by `print`.

const std = @import("std");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const pango = @import("pango1");
const pangocairo = @import("pangocairo1");
const common = @import("common");
const agenda_mod = @import("agenda.zig");
const calsys = @import("calsys.zig");

const events = common.events;
const todos = common.todos;
const Date = events.Date;

fn esc(out: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| switch (c) {
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '&' => try out.appendSlice(a, "&amp;"),
        // Control characters are not valid in markup.
        0...8, 11, 12, 14...31 => {},
        else => try out.append(a, c),
    };
}

/// The markup for the days from `from`, `count` of them, as the agenda has them. `heading` names the range.
pub fn eventsMarkup(a: std.mem.Allocator, list: []const events.Event, from: Date, count: u32, twelve: bool, heading: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "<span size=\"x-large\" weight=\"bold\">");
    try esc(&out, a, heading);
    try out.appendSlice(a, "</span>\n");
    var ag = try agenda_mod.agenda(a, list, from, count);
    defer ag.deinit();
    if (ag.days.len == 0) {
        try out.appendSlice(a, "\n");
        try esc(&out, a, common.tr("Nothing planned."));
        return out.toOwnedSlice(a);
    }
    for (ag.days) |day| {
        var hb: [96]u8 = undefined;
        const head = std.fmt.bufPrint(&hb, "{s}, {s} {d}, {d}", .{ calsys.weekday_names[day.date.weekday()], calsys.monthName(.gregorian, day.date.month), day.date.day, day.date.year }) catch "";
        try out.appendSlice(a, "\n<span weight=\"bold\">");
        try esc(&out, a, head);
        try out.appendSlice(a, "</span>\n");
        for (day.pieces) |p| {
            var b1: [16]u8 = undefined;
            var b2: [16]u8 = undefined;
            try out.appendSlice(a, "   ");
            if (p.all_day) {
                try esc(&out, a, common.tr("All day"));
            } else {
                try esc(&out, a, events.formatClock(&b1, p.start, twelve));
                try out.appendSlice(a, " \u{2013} ");
                try esc(&out, a, events.formatClock(&b2, p.end % 1440, twelve));
            }
            try out.appendSlice(a, "   ");
            try esc(&out, a, if (p.ev.title.len > 0) p.ev.title else "(No title)");
            if (p.ev.location.len > 0) {
                try out.appendSlice(a, "  \u{b7}  ");
                try esc(&out, a, p.ev.location);
            }
            try out.append(a, '\n');
        }
    }
    return out.toOwnedSlice(a);
}

/// The markup for the open tasks (and the done ones when `with_done`).
pub fn tasksMarkup(a: std.mem.Allocator, list: []const todos.Todo, with_done: bool, heading: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "<span size=\"x-large\" weight=\"bold\">");
    try esc(&out, a, heading);
    try out.appendSlice(a, "</span>\n\n");
    var any = false;
    for (list) |t| {
        if (t.done and !with_done) continue;
        any = true;
        try out.appendSlice(a, if (t.done) "[x] " else "[  ] ");
        try esc(&out, a, t.title);
        if (t.due) |d| {
            var db: [16]u8 = undefined;
            try out.appendSlice(a, "   (");
            try esc(&out, a, events.formatDate(&db, d));
            if (t.due_time) |m| {
                var tb: [16]u8 = undefined;
                try out.append(a, ' ');
                try esc(&out, a, events.formatTime(&tb, m));
            }
            try out.append(a, ')');
        }
        if (t.priority == .high) try out.appendSlice(a, "  !");
        try out.append(a, '\n');
    }
    if (!any) try esc(&out, a, common.tr("No tasks."));
    return out.toOwnedSlice(a);
}

// ---- the print operation ------------------------------------------------------------------------------

const Job = struct {
    markup: []u8,
    layout: ?*pango.Layout = null,
    page_starts: std.ArrayList(c_int) = .empty,
};

var job_allocator: std.mem.Allocator = std.heap.c_allocator;

/// Opens the print dialog for `markup` (taking ownership of it). `parent` is the window it belongs to.
pub fn print(parent: *gtk.Window, name: [:0]const u8, markup: []u8) void {
    const ask = job_allocator.create(Ask) catch {
        job_allocator.free(markup);
        return;
    };
    ask.* = .{ .parent = parent, .markup = markup, .name = job_allocator.dupeSentinel(u8, name, 0) catch {
        job_allocator.destroy(ask);
        job_allocator.free(markup);
        return;
    } };
    common.printdialog.show(.{ .parent = parent, .file_name = "calendar.pdf" }, Ask, onAnswer, ask);
}

/// What waits for the print window's answer.
const Ask = struct { parent: *gtk.Window, markup: []u8, name: [:0]u8 };

fn onAnswer(ask: *Ask, answer: ?common.printdialog.Answer) void {
    defer {
        job_allocator.free(ask.name);
        job_allocator.destroy(ask);
    }
    const chosen = answer orelse {
        job_allocator.free(ask.markup);
        return;
    };
    const op = gtk.PrintOperation.new();
    defer op.as(gobject.Object).unref();
    const job = job_allocator.create(Job) catch {
        job_allocator.free(ask.markup);
        return;
    };
    job.* = .{ .markup = ask.markup };
    op.setJobName(ask.name);
    _ = gtk.PrintOperation.signals.begin_print.connect(op, *Job, &onBeginPrint, job, .{});
    _ = gtk.PrintOperation.signals.draw_page.connect(op, *Job, &onDrawPage, job, .{});
    _ = gtk.PrintOperation.signals.end_print.connect(op, *Job, &onEndPrint, job, .{});
    var err: ?*glib.Error = null;
    _ = chosen.run(op, ask.parent, &err);
    if (err) |e| {
        common.dialogs.showError(ask.parent, common.tr("Cannot print"), std.mem.span(e.f_message orelse "unknown error"));
        e.free();
    }
}

fn onBeginPrint(op: *gtk.PrintOperation, ctx: *gtk.PrintContext, job: *Job) callconv(.c) void {
    const layout = ctx.createPangoLayout();
    const desc = pango.FontDescription.fromString("Sans 10");
    defer desc.free();
    layout.setFontDescription(desc);
    layout.setWidth(@intFromFloat(ctx.getWidth() * pango.SCALE));
    layout.setWrap(.word_char);
    layout.setMarkup(@ptrCast(job.markup.ptr), @intCast(job.markup.len));
    job.layout = layout;
    // Cut into pages by line.
    const page_h = ctx.getHeight() * pango.SCALE;
    var y: f64 = 0;
    job.page_starts.append(job_allocator, 0) catch return;
    const n = layout.getLineCount();
    var i: c_int = 0;
    while (i < n) : (i += 1) {
        const line = layout.getLineReadonly(i) orelse continue;
        var ink: pango.Rectangle = undefined;
        var logical: pango.Rectangle = undefined;
        line.getExtents(&ink, &logical);
        if (y + @as(f64, @floatFromInt(logical.f_height)) > page_h and y > 0) {
            job.page_starts.append(job_allocator, i) catch return;
            y = 0;
        }
        y += @floatFromInt(logical.f_height);
    }
    op.setNPages(@intCast(@max(1, job.page_starts.items.len)));
}

fn onDrawPage(_: *gtk.PrintOperation, ctx: *gtk.PrintContext, page: c_int, job: *Job) callconv(.c) void {
    const layout = job.layout orelse return;
    const cr = ctx.getCairoContext();
    const p: usize = @intCast(page);
    if (p >= job.page_starts.items.len) return;
    const first = job.page_starts.items[p];
    const last = if (p + 1 < job.page_starts.items.len) job.page_starts.items[p + 1] else layout.getLineCount();
    var y: f64 = 0;
    var i = first;
    while (i < last) : (i += 1) {
        const line = layout.getLineReadonly(i) orelse continue;
        var ink: pango.Rectangle = undefined;
        var logical: pango.Rectangle = undefined;
        line.getExtents(&ink, &logical);
        const baseline = y - @as(f64, @floatFromInt(logical.f_y)) / pango.SCALE;
        cr.setSourceRgb(0, 0, 0);
        cr.moveTo(0, baseline);
        pangocairo.showLayoutLine(cr, line);
        y += @as(f64, @floatFromInt(logical.f_height)) / pango.SCALE;
    }
}

fn onEndPrint(_: *gtk.PrintOperation, _: *gtk.PrintContext, job: *Job) callconv(.c) void {
    if (job.layout) |l| l.as(gobject.Object).unref();
    job.page_starts.deinit(job_allocator);
    job_allocator.free(job.markup);
    job_allocator.destroy(job);
}

// ---- tests ----------------------------------------------------------------------------------------------

test "the printout lists days, times and places, and escapes markup" {
    const a = std.testing.allocator;
    const d: Date = .{ .year = 2026, .month = 12, .day = 23 };
    const list = [_]events.Event{
        .{ .id = "1", .title = "Lunch <with> Bob & Co", .location = "Café", .date = d, .end_date = d, .start = 12 * 60, .end = 13 * 60 },
        .{ .id = "2", .title = "Holiday", .date = d, .end_date = d, .all_day = true },
    };
    const text = try eventsMarkup(a, &list, d, 3, false, "Week of December 20");
    defer a.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "Wednesday, December 23, 2026") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "12:00 \u{2013} 13:00") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Lunch &lt;with&gt; Bob &amp; Co") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Café") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "<with>") == null);
    const empty = try eventsMarkup(a, &.{}, d, 3, false, "x");
    defer a.free(empty);
    try std.testing.expect(std.mem.indexOf(u8, empty, "Nothing planned.") != null);
}

test "the task printout marks done ones and hides them on request" {
    const a = std.testing.allocator;
    const list = [_]todos.Todo{
        .{ .id = "a", .title = "Send <invoice>", .due = .{ .year = 2026, .month = 12, .day = 30 }, .due_time = 9 * 60, .priority = .high },
        .{ .id = "b", .title = "Done thing", .done = true },
    };
    const open = try tasksMarkup(a, &list, false, "Tasks");
    defer a.free(open);
    try std.testing.expect(std.mem.indexOf(u8, open, "Send &lt;invoice&gt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, open, "2026-12-30 09:00") != null);
    try std.testing.expect(std.mem.indexOf(u8, open, "Done thing") == null);
    const all = try tasksMarkup(a, &list, true, "Tasks");
    defer a.free(all);
    try std.testing.expect(std.mem.indexOf(u8, all, "[x] Done thing") != null);
}

test "fuzz: the markup is always valid, whatever the title" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            const a = std.testing.allocator;
            var buf: [80]u8 = undefined;
            const n = smith.slice(&buf);
            const d: Date = .{ .year = 2026, .month = 12, .day = 23 };
            const list = [_]events.Event{.{ .id = "1", .title = buf[0..n], .location = buf[0 .. n / 2], .date = d, .end_date = d }};
            const text = try eventsMarkup(a, &list, d, 1, true, buf[0..n]);
            defer a.free(text);
            // No raw angle bracket outside our own tags: remove the tags we write, then none may remain.
            var stripped: std.ArrayList(u8) = .empty;
            defer stripped.deinit(a);
            var i: usize = 0;
            while (i < text.len) {
                if (std.mem.startsWith(u8, text[i..], "<span")) {
                    i = std.mem.indexOfPos(u8, text, i, ">").? + 1;
                } else if (std.mem.startsWith(u8, text[i..], "</span>")) {
                    i += "</span>".len;
                } else {
                    try stripped.append(a, text[i]);
                    i += 1;
                }
            }
            try std.testing.expect(std.mem.indexOfAny(u8, stripped.items, "<>") == null);
        }
    }.run, .{ .corpus = &.{ "", "<b>", "a&b", "\x01\x02" } });
}
