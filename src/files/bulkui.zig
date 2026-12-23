// SPDX-License-Identifier: GPL-2.0-or-later
//! The "Rename Many" dialog: a pattern, find and replace, a counter and a case choice, with a live list of
//! what every file would be called and what is wrong with it. The engine is `bulk.zig`; this only shows it
//! and carries the plan out, through a temporary name where a name is swapped or shifted.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const bulk = @import("bulk.zig");

/// Told what was renamed: old and new full paths of each (local files only). The pairs are the caller's to
/// keep (copied) or drop.
pub const Done = struct {
    data: *anyopaque,
    call: *const fn (data: *anyopaque, old_paths: []const []const u8, new_paths: []const []const u8) void,
};

const Dialog = struct {
    window: *gtk.Window,
    files: []*gio.File,
    /// Their names, and the other names in the folder.
    names: [][]u8,
    others: [][]u8,
    pattern: *gtk.Entry,
    find: *gtk.Entry,
    replace: *gtk.Entry,
    start: *gtk.SpinButton,
    digits: *gtk.SpinButton,
    case: *gtk.DropDown,
    preview: *gtk.Label,
    ok: *gtk.Button,
    done: Done,
    /// Held while the dialog is open: the window that asked may close first.
    plan: ?bulk.Plan = null,
};

const a = std.heap.c_allocator;

pub fn show(parent: *gtk.Window, files: []const *gio.File, done: Done) void {
    if (files.len < 2) return;
    const folder = files[0].getParent() orelse return;
    defer folder.as(gobject.Object).unref();
    const dialog = a.create(Dialog) catch return;
    var ok_build = false;
    defer if (!ok_build) a.destroy(dialog);

    var kept: std.ArrayList(*gio.File) = .empty;
    var names: std.ArrayList([]u8) = .empty;
    var others: std.ArrayList([]u8) = .empty;
    errdefer {
        for (kept.items) |f| f.as(gobject.Object).unref();
        kept.deinit(a);
        for (names.items) |n| a.free(n);
        names.deinit(a);
        for (others.items) |n| a.free(n);
        others.deinit(a);
    }
    for (files) |f| {
        const base = f.getBasename() orelse continue;
        defer glib.free(base);
        names.append(a, a.dupe(u8, std.mem.span(base)) catch return) catch return;
        kept.append(a, @ptrCast(f.as(gobject.Object).ref())) catch return;
    }
    const listing = folder.enumerateChildren("standard::name", .{ .nofollow_symlinks = true }, null, null);
    if (listing) |children| {
        defer children.as(gobject.Object).unref();
        while (children.nextFile(null, null)) |info| {
            defer info.as(gobject.Object).unref();
            const name = std.mem.span(info.getName());
            var chosen = false;
            for (names.items) |n| if (std.mem.eql(u8, n, name)) {
                chosen = true;
            };
            if (!chosen) others.append(a, a.dupe(u8, name) catch return) catch return;
        }
    }

    const window = gtk.Window.new();
    window.setTitle(common.tr("Rename Many"));
    window.setTransientFor(parent);
    window.setModal(1);
    common.dialogs.closeOnEscape(window);
    window.setDefaultSize(560, 480);
    window.as(gtk.Widget).addCssClass("dkde");

    const grid = gtk.Grid.new();
    grid.setRowSpacing(8);
    grid.setColumnSpacing(12);
    grid.as(gtk.Widget).setMarginTop(16);
    grid.as(gtk.Widget).setMarginBottom(16);
    grid.as(gtk.Widget).setMarginStart(16);
    grid.as(gtk.Widget).setMarginEnd(16);
    window.setChild(grid.as(gtk.Widget));

    const pattern = gtk.Entry.new();
    pattern.as(gtk.Editable).setText("[N][E]");
    pattern.as(gtk.Widget).setHexpand(1);
    const find = gtk.Entry.new();
    const replace = gtk.Entry.new();
    const start = gtk.SpinButton.newWithRange(0, 1_000_000, 1);
    start.setValue(1);
    const digits = gtk.SpinButton.newWithRange(1, 12, 1);
    digits.setValue(1);
    var case_names = [_]?[*:0]const u8{ common.tr("Keep").ptr, common.tr("lower case").ptr, common.tr("UPPER CASE").ptr, null };
    const case = gtk.DropDown.newFromStrings(@ptrCast(&case_names));

    var row: c_int = 0;
    const rows = [_]struct { [:0]const u8, *gtk.Widget }{
        .{ common.tr("Name"), pattern.as(gtk.Widget) },
        .{ common.tr("Find"), find.as(gtk.Widget) },
        .{ common.tr("Replace with"), replace.as(gtk.Widget) },
        .{ common.tr("Counter starts at"), start.as(gtk.Widget) },
        .{ common.tr("Counter digits"), digits.as(gtk.Widget) },
        .{ common.tr("Letters"), case.as(gtk.Widget) },
    };
    for (rows) |r| {
        const key = gtk.Label.new(r[0]);
        key.setXalign(1);
        key.as(gtk.Widget).addCssClass("dim-label");
        grid.attach(key.as(gtk.Widget), 0, row, 1, 1);
        grid.attach(r[1], 1, row, 1, 1);
        row += 1;
    }
    const help = gtk.Label.new(common.tr("[N] the name, [E] the extension, [C] a counter"));
    help.setXalign(0);
    help.as(gtk.Widget).addCssClass("dim-label");
    grid.attach(help.as(gtk.Widget), 1, row, 1, 1);
    row += 1;

    const preview = gtk.Label.new("");
    preview.setXalign(0);
    preview.setYalign(0);
    preview.setSelectable(1);
    preview.as(gtk.Widget).addCssClass("monospace");
    const scroller = gtk.ScrolledWindow.new();
    scroller.setChild(preview.as(gtk.Widget));
    scroller.as(gtk.Widget).setVexpand(1);
    scroller.setMinContentHeight(160);
    grid.attach(scroller.as(gtk.Widget), 0, row, 2, 1);
    row += 1;

    const buttons = gtk.Box.new(.horizontal, 8);
    buttons.as(gtk.Widget).setHalign(.end);
    const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
    const ok = gtk.Button.newWithLabel(common.tr("Rename"));
    ok.as(gtk.Widget).addCssClass("suggested-action");
    buttons.append(cancel.as(gtk.Widget));
    buttons.append(ok.as(gtk.Widget));
    grid.attach(buttons.as(gtk.Widget), 0, row, 2, 1);

    dialog.* = .{
        .window = window,
        .files = kept.toOwnedSlice(a) catch return,
        .names = names.toOwnedSlice(a) catch return,
        .others = others.toOwnedSlice(a) catch return,
        .pattern = pattern,
        .find = find,
        .replace = replace,
        .start = start,
        .digits = digits,
        .case = case,
        .preview = preview,
        .ok = ok,
        .done = done,
    };
    ok_build = true;
    _ = gtk.Button.signals.clicked.connect(cancel, *Dialog, &onCancel, dialog, .{});
    _ = gtk.Button.signals.clicked.connect(ok, *Dialog, &onOk, dialog, .{});
    _ = gtk.Editable.signals.changed.connect(pattern.as(gtk.Editable), *Dialog, &onEdited, dialog, .{});
    _ = gtk.Editable.signals.changed.connect(find.as(gtk.Editable), *Dialog, &onEdited, dialog, .{});
    _ = gtk.Editable.signals.changed.connect(replace.as(gtk.Editable), *Dialog, &onEdited, dialog, .{});
    _ = gtk.SpinButton.signals.value_changed.connect(start, *Dialog, &onSpun, dialog, .{});
    _ = gtk.SpinButton.signals.value_changed.connect(digits, *Dialog, &onSpun, dialog, .{});
    _ = gobject.Object.signals.notify.connect(case, *Dialog, &onCase, dialog, .{ .detail = "selected" });
    _ = gtk.Widget.signals.destroy.connect(window, *Dialog, &onDestroy, dialog, .{});
    refresh(dialog);
    window.present();
}

fn options(d: *Dialog) bulk.Options {
    return .{
        .pattern = std.mem.span(d.pattern.as(gtk.Editable).getText()),
        .find = std.mem.span(d.find.as(gtk.Editable).getText()),
        .replace = std.mem.span(d.replace.as(gtk.Editable).getText()),
        .start = @intCast(@max(d.start.getValueAsInt(), 0)),
        .digits = @intCast(@max(d.digits.getValueAsInt(), 1)),
        .case = switch (d.case.getSelected()) {
            1 => .lower,
            2 => .upper,
            else => .keep,
        },
    };
}

fn refresh(d: *Dialog) void {
    if (d.plan) |p| p.deinit(a);
    d.plan = null;
    const p = bulk.plan(a, @ptrCast(d.names), @ptrCast(d.others), options(d)) catch {
        d.preview.setText(common.tr("Out of memory"));
        d.ok.as(gtk.Widget).setSensitive(0);
        return;
    };
    d.plan = p;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(a);
    for (d.names, p.new_names, p.problems) |old, new, problem| {
        const note: []const u8 = switch (problem) {
            .none => "",
            .empty => "   (empty)",
            .not_a_name => "   (not a name)",
            .too_long => "   (too long)",
            .twice => "   (same name as another)",
            .taken => "   (already there)",
        };
        text.print(a, "{s}  \u{2192}  {s}{s}\n", .{ old, new, note }) catch break;
    }
    text.append(a, 0) catch return;
    d.preview.setText(@ptrCast(text.items.ptr));
    d.ok.as(gtk.Widget).setSensitive(@intFromBool(p.ok(@ptrCast(d.names))));
}

fn onEdited(_: *gtk.Editable, d: *Dialog) callconv(.c) void {
    refresh(d);
}

fn onSpun(_: *gtk.SpinButton, d: *Dialog) callconv(.c) void {
    refresh(d);
}

fn onCase(_: *gtk.DropDown, _: *gobject.ParamSpec, d: *Dialog) callconv(.c) void {
    refresh(d);
}

fn onCancel(_: *gtk.Button, d: *Dialog) callconv(.c) void {
    d.window.destroy();
}

fn onDestroy(_: *gtk.Window, d: *Dialog) callconv(.c) void {
    if (d.plan) |p| p.deinit(a);
    for (d.files) |f| f.as(gobject.Object).unref();
    a.free(d.files);
    for (d.names) |n| a.free(n);
    a.free(d.names);
    for (d.others) |n| a.free(n);
    a.free(d.others);
    a.destroy(d);
}

/// Renames through temporary names where needed, in two steps, and stops at the first failure (saying so).
fn onOk(_: *gtk.Button, d: *Dialog) callconv(.c) void {
    const p = d.plan orelse return;
    if (!p.ok(@ptrCast(d.names))) return;
    const n = d.files.len;
    const current = a.alloc(*gio.File, n) catch return;
    defer a.free(current);
    for (d.files, current) |f, *c| c.* = @ptrCast(f.as(gobject.Object).ref());
    defer for (current) |c| c.as(gobject.Object).unref();
    const old_paths = a.alloc([]u8, n) catch return;
    defer a.free(old_paths);
    var old_made: usize = 0;
    defer for (old_paths[0..old_made]) |s| a.free(s);
    for (d.files) |f| {
        const path = f.getPath() orelse continue;
        defer glib.free(path);
        old_paths[old_made] = a.dupe(u8, std.mem.span(path)) catch return;
        old_made += 1;
    }
    const local = old_made == n;

    var failure: ?[]const u8 = null;
    var failure_buf: [400]u8 = undefined;
    var renamed: std.ArrayList(usize) = .empty;
    defer renamed.deinit(a);
    // Step one: the ones that would run into another's old name move aside.
    for (0..n) |i| {
        if (!p.via_temp[i]) continue;
        var tmp_buf: [64]u8 = undefined;
        const tmp = std.fmt.bufPrintSentinel(&tmp_buf, ".dkde-rename-{d}-{d}", .{ std.c.getpid(), i }, 0) catch continue;
        var err: ?*glib.Error = null;
        const moved = current[i].setDisplayName(tmp, null, &err) orelse {
            failure = std.fmt.bufPrint(&failure_buf, "{s}: {s}", .{ d.names[i], if (err) |e| std.mem.span(e.f_message orelse "?") else "?" }) catch "could not rename";
            if (err) |e| e.free();
            break;
        };
        current[i].as(gobject.Object).unref();
        current[i] = moved;
    }
    // Step two: the final names. Nothing is replaced: a name that is there makes the step fail.
    if (failure == null) for (0..n) |i| {
        if (std.mem.eql(u8, p.new_names[i], d.names[i]) and !p.via_temp[i]) continue;
        const target = a.dupeSentinel(u8, p.new_names[i], 0) catch continue;
        defer a.free(target);
        var err: ?*glib.Error = null;
        const moved = current[i].setDisplayName(target, null, &err) orelse {
            failure = std.fmt.bufPrint(&failure_buf, "{s}: {s}", .{ d.names[i], if (err) |e| std.mem.span(e.f_message orelse "?") else "?" }) catch "could not rename";
            if (err) |e| e.free();
            break;
        };
        current[i].as(gobject.Object).unref();
        current[i] = moved;
        renamed.append(a, i) catch {};
    };

    if (local and renamed.items.len > 0) record(d, p, old_paths[0..old_made], renamed.items);
    if (failure) |text| {
        failure_buf[@min(text.len, failure_buf.len - 1)] = 0;
        common.dialogs.showError(d.window, common.tr("Not all could be renamed"), @ptrCast(failure_buf[0..text.len :0]));
        // Files left under a temporary name stay so, and are named in the message above only when they were the
        // failing one; the others keep their .dkde-rename names for the person to see.
    }
    d.window.destroy();
}

fn record(d: *Dialog, p: bulk.Plan, old_paths: []const []u8, which: []const usize) void {
    var olds: std.ArrayList([]const u8) = .empty;
    defer olds.deinit(a);
    var news: std.ArrayList([]u8) = .empty;
    defer {
        for (news.items) |s| a.free(s);
        news.deinit(a);
    }
    for (which) |i| {
        const dir = std.fs.path.dirname(old_paths[i]) orelse continue;
        const new = std.fmt.allocPrint(a, "{s}/{s}", .{ dir, p.new_names[i] }) catch continue;
        news.append(a, new) catch {
            a.free(new);
            continue;
        };
        olds.append(a, old_paths[i]) catch {};
    }
    if (olds.items.len != news.items.len) return;
    d.done.call(d.done.data, olds.items, @ptrCast(news.items));
}
