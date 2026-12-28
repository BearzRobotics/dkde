// SPDX-License-Identifier: GPL-2.0-or-later
//! Properties dialog (SPEC.md 5.4): name, type, size, location, timestamps
//! and permissions.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const pure = @import("pure.zig");
const dirsize = @import("dirsize.zig");
const checksum = @import("checksum.zig");

const attributes = "standard::*,time::*,unix::mode,owner::user,owner::group";

const Ask = struct {
    allocator: std.mem.Allocator,
    parent: *gtk.Window,
    file: *gio.File,
    /// The Files window's own flag (the window outlives the main loop).
    closing: *const bool,
};

/// Asks for the facts in the background (a server that does not answer must not freeze the window), then shows the dialog.
pub fn show(allocator: std.mem.Allocator, parent: *gtk.Window, file: *gio.File, closing: *const bool) void {
    const ask = std.heap.c_allocator.create(Ask) catch return;
    ask.* = .{ .allocator = allocator, .parent = parent, .file = @ptrCast(file.as(gobject.Object).ref()), .closing = closing };
    file.queryInfoAsync(attributes, .{}, glib.PRIORITY_DEFAULT, null, onInfo, ask);
}

fn onInfo(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const ask: *Ask = @ptrCast(@alignCast(data.?));
    defer {
        ask.file.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(ask);
    }
    var err: ?*glib.Error = null;
    const info = ask.file.queryInfoFinish(result, &err);
    if (err) |e| e.free();
    if (ask.closing.*) {
        if (info) |i| i.as(gobject.Object).unref();
        return;
    }
    const got = info orelse {
        common.dialogs.showError(ask.parent, common.tr("Cannot read the properties of this item"), null);
        return;
    };
    defer got.as(gobject.Object).unref();
    showWithInfo(ask.allocator, ask.parent, ask.file, got);
}

fn showWithInfo(allocator: std.mem.Allocator, parent: *gtk.Window, file: *gio.File, info: *gio.FileInfo) void {
    const window = gtk.Window.new();
    window.setTitle(common.tr("Properties"));
    window.setTransientFor(parent);
    window.setModal(1);
    common.dialogs.closeOnEscape(window);
    window.setDefaultSize(400, -1);
    window.as(gtk.Widget).addCssClass("dkde");

    const grid = gtk.Grid.new();
    grid.setRowSpacing(8);
    grid.setColumnSpacing(16);
    common.widgets.margins(grid.as(gtk.Widget), 16);
    window.setChild(grid.as(gtk.Widget));

    var row: c_int = 0;
    const edit = std.heap.c_allocator.create(Edit) catch return;
    edit.* = .{ .file = @ptrCast(file.as(gobject.Object).ref()), .window = window, .name = gtk.Entry.new() };
    {
        const key = gtk.Label.new(common.tr("Name"));
        key.setXalign(1);
        key.as(gtk.Widget).addCssClass("dim-label");
        grid.attach(key.as(gtk.Widget), 0, row, 1, 1);
        edit.name.as(gtk.Editable).setText(info.getDisplayName());
        // What the field held to begin with: for a name that is not UTF-8 it is
        // only a likeness, and must not be taken for a new name.
        edit.first_text = std.fmt.allocPrint(std.heap.c_allocator, "{s}", .{std.mem.span(edit.name.as(gtk.Editable).getText())}) catch "";
        edit.name.as(gtk.Widget).setHexpand(1);
        grid.attach(edit.name.as(gtk.Widget), 1, row, 1, 1);
        row += 1;
    }

    if (info.getContentType()) |content_type| {
        {
            const description = gio.contentTypeGetDescription(content_type);
            defer glib.free(description);
            addRow(grid, &row, common.tr("Type"), std.mem.span(description));
        }
    }

    var size_buf: [64]u8 = undefined;
    if (info.getFileType() == .directory) {
        edit.size_label = addRowLabel(grid, &row, common.tr("Size"), common.tr("Counting\u{2026}"));
        edit.scan = dirsize.start(file, edit, onCounted);
        if (edit.scan == null) edit.size_label.?.setText("—");
    } else {
        addRow(grid, &row, common.tr("Size"), pure.formatSize(&size_buf, @intCast(@max(info.getSize(), 0))));
        if (info.getFileType() == .regular) {
            // Not worked out until asked: a big file takes a while to read.
            const key = gtk.Label.new(common.tr("Checksums"));
            key.setXalign(1);
            key.setYalign(0);
            key.as(gtk.Widget).addCssClass("dim-label");
            grid.attach(key.as(gtk.Widget), 0, row, 1, 1);
            const holder = gtk.Box.new(.vertical, 4);
            const button = gtk.Button.newWithLabel(common.tr("Calculate"));
            button.as(gtk.Widget).setHalign(.start);
            holder.append(button.as(gtk.Widget));
            const sums = gtk.Label.new("");
            sums.setXalign(0);
            sums.setSelectable(1);
            sums.setWrap(1);
            sums.setWrapMode(.char);
            sums.as(gtk.Widget).setVisible(0);
            sums.as(gtk.Widget).addCssClass("monospace");
            holder.append(sums.as(gtk.Widget));
            grid.attach(holder.as(gtk.Widget), 1, row, 1, 1);
            row += 1;
            edit.sums_button = button;
            edit.sums_label = sums;
            _ = gtk.Button.signals.clicked.connect(button, *Edit, &onCalculate, edit, .{});
        }
    }

    if (file.getParent()) |parent_dir| {
        defer parent_dir.as(gobject.Object).unref();
        if (parent_dir.getPath()) |path| {
            defer glib.free(path);
            addRow(grid, &row, common.tr("Location"), std.mem.span(path));
        }
    }

    addTime(allocator, grid, &row, common.tr("Modified"), info.getModificationDateTime());
    addTime(allocator, grid, &row, common.tr("Accessed"), info.getAccessDateTime());
    addTime(allocator, grid, &row, common.tr("Created"), info.getCreationDateTime());

    if (info.hasAttribute("unix::mode") != 0) {
        var owner_buf: [512]u8 = undefined;
        const mode = info.getAttributeUint32("unix::mode");
        const owner = info.getAttributeString("owner::user");
        const group = info.getAttributeString("owner::group");
        addRow(grid, &row, common.tr("Owner"), ownerText(&owner_buf, if (owner) |o| std.mem.span(o) else "?", if (group) |g| std.mem.span(g) else "?"));
        edit.original_mode = mode & 0o777;
        edit.full_mode = mode;
        edit.has_mode = true;
        const perm = gtk.Grid.new();
        perm.setColumnSpacing(14);
        perm.setRowSpacing(4);
        const heads = [_][:0]const u8{ "Read", "Write", "Run" };
        const rows = [_][:0]const u8{ "Owner", "Group", "Others" };
        inline for (heads, 0..) |h, c| {
            const l = gtk.Label.new(common.tr(h));
            l.as(gtk.Widget).addCssClass("dim-label");
            perm.attach(l.as(gtk.Widget), @intCast(c + 1), 0, 1, 1);
        }
        inline for (rows, 0..) |name, r| {
            const l = gtk.Label.new(common.tr(name));
            l.setXalign(0);
            perm.attach(l.as(gtk.Widget), 0, @intCast(r + 1), 1, 1);
            for (0..3) |c| {
                const shift: u5 = @intCast(8 - (r * 3 + c));
                const check = gtk.CheckButton.new();
                check.setActive(@intCast((mode >> shift) & 1));
                perm.attach(check.as(gtk.Widget), @intCast(c + 1), @intCast(r + 1), 1, 1);
                edit.checks[r * 3 + c] = check;
            }
        }
        const key = gtk.Label.new(common.tr("Permissions"));
        key.setXalign(1);
        key.setYalign(0);
        key.as(gtk.Widget).addCssClass("dim-label");
        grid.attach(key.as(gtk.Widget), 0, row, 1, 1);
        grid.attach(perm.as(gtk.Widget), 1, row, 1, 1);
        row += 1;
    }

    const buttons = gtk.Box.new(.horizontal, 8);
    buttons.as(gtk.Widget).setHalign(.end);
    buttons.as(gtk.Widget).setMarginTop(8);
    const cancel = gtk.Button.newWithLabel(common.tr("Cancel"));
    const ok = gtk.Button.newWithLabel(common.tr("OK"));
    ok.as(gtk.Widget).addCssClass("suggested-action");
    buttons.append(cancel.as(gtk.Widget));
    buttons.append(ok.as(gtk.Widget));
    grid.attach(buttons.as(gtk.Widget), 0, row, 2, 1);
    _ = gtk.Button.signals.clicked.connect(cancel, *Edit, &onCancel, edit, .{});
    _ = gtk.Button.signals.clicked.connect(ok, *Edit, &onOk, edit, .{});
    _ = gtk.Widget.signals.destroy.connect(window, *Edit, &onDestroy, edit, .{});

    window.present();
}

/// What the dialog can change: the name and the nine permission bits.
const Edit = struct {
    /// A folder's size row, and the count that fills it in (null once it has).
    size_label: ?*gtk.Label = null,
    scan: ?*dirsize.Handle = null,
    /// The checksums row of a regular file, and the run that fills it in.
    sums_button: ?*gtk.Button = null,
    sums_label: ?*gtk.Label = null,
    sums_run: ?*checksum.Handle = null,
    sums: ?checksum.Sums = null,
    sums_check: ?*gtk.Label = null,
    first_text: []const u8 = "",
    file: *gio.File,
    window: *gtk.Window,
    name: *gtk.Entry,
    checks: [9]*gtk.CheckButton = undefined,
    has_mode: bool = false,
    original_mode: u32 = 0,
    /// The whole mode when the dialog opened (the type and special bits stay as they were).
    full_mode: u32 = 0,
};

fn onCancel(_: *gtk.Button, edit: *Edit) callconv(.c) void {
    edit.window.destroy();
}

/// The count came back (on the main loop): the handle is spent.
fn onCounted(data: *anyopaque, result: *const dirsize.Result) void {
    const edit: *Edit = @ptrCast(@alignCast(data));
    edit.scan = null;
    const label = edit.size_label orelse return;
    var buf: [160]u8 = undefined;
    var text: [192]u8 = undefined;
    const shown = pure.formatContents(&buf, result.bytes, result.files, result.folders, result.unreadable, result.stopped);
    label.setText(std.fmt.bufPrintSentinel(&text, "{s}", .{shown}, 0) catch "—");
}

fn onCalculate(button: *gtk.Button, edit: *Edit) callconv(.c) void {
    if (edit.sums_run != null) return;
    edit.sums_run = checksum.start(edit.file, edit, onChecksums);
    if (edit.sums_run == null) return;
    button.as(gtk.Widget).setSensitive(0);
    button.setLabel(common.tr("Calculating\u{2026}"));
}

fn onChecksums(data: *anyopaque, result: *const checksum.Result) void {
    const edit: *Edit = @ptrCast(@alignCast(data));
    edit.sums_run = null;
    const label = edit.sums_label orelse return;
    const button = edit.sums_button orelse return;
    if (result.sums) |s| {
        var text: [512]u8 = undefined;
        label.setText(std.fmt.bufPrintSentinel(&text, "MD5\n{s}\nSHA-1\n{s}\nSHA-256\n{s}\nSHA-512\n{s}", .{ s.md5, s.sha1, s.sha256, s.sha512 }, 0) catch "");
        label.as(gtk.Widget).setVisible(1);
        button.as(gtk.Widget).setVisible(0);
        edit.sums = s;
        addCompare(edit, label);
    } else {
        label.setText(common.tr("The file could not be read."));
        label.as(gtk.Widget).setVisible(1);
        button.as(gtk.Widget).setVisible(0);
    }
}

/// Under the sums: a box to paste a published checksum into, and whether it matches.
fn addCompare(edit: *Edit, below: *gtk.Label) void {
    const holder: *gtk.Box = @ptrCast(@alignCast(below.as(gtk.Widget).getParent() orelse return));
    const entry = gtk.Entry.new();
    entry.setPlaceholderText(common.tr("Paste a checksum to compare"));
    holder.append(entry.as(gtk.Widget));
    const verdict = gtk.Label.new("");
    verdict.setXalign(0);
    holder.append(verdict.as(gtk.Widget));
    edit.sums_check = verdict;
    _ = gtk.Editable.signals.changed.connect(entry.as(gtk.Editable), *Edit, &onCompare, edit, .{});
}

fn onCompare(entry: *gtk.Editable, edit: *Edit) callconv(.c) void {
    const verdict = edit.sums_check orelse return;
    const sums = edit.sums orelse return;
    const text = std.mem.span(entry.getText());
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
        verdict.setText("");
        return;
    }
    var buf: [96]u8 = undefined;
    if (checksum.which(&sums, text)) |name| {
        verdict.setText(std.fmt.bufPrintSentinel(&buf, "{s} matches", .{name}, 0) catch "");
    } else verdict.setText(common.tr("Does not match any of these"));
}

fn onDestroy(_: *gtk.Window, edit: *Edit) callconv(.c) void {
    if (edit.sums_run) |s| s.abandon();
    // A count still running is stopped; it must not call back into what is freed here.
    if (edit.scan) |s| s.abandon();
    edit.file.as(gobject.Object).unref();
    std.heap.c_allocator.free(edit.first_text);
    std.heap.c_allocator.destroy(edit);
}

fn onOk(_: *gtk.Button, edit: *Edit) callconv(.c) void {
    var err: ?*glib.Error = null;
    if (edit.has_mode) {
        var mode: u32 = 0;
        for (edit.checks, 0..) |c, i| {
            if (c.getActive() != 0) mode |= @as(u32, 1) << @intCast(8 - i);
        }
        if (mode != edit.original_mode) {
            if (edit.file.setAttributeUint32("unix::mode", (edit.full_mode & ~@as(u32, 0o777)) | mode, .{}, null, &err) == 0) {
                return fail(edit, common.tr("Cannot change the permissions"), err);
            }
        }
    }
    const new_name = std.mem.span(edit.name.as(gtk.Editable).getText());
    if (new_name.len > 0 and !std.mem.eql(u8, new_name, edit.first_text) and std.mem.indexOfScalar(u8, new_name, '/') == null) {
        if (edit.file.setDisplayName(edit.name.as(gtk.Editable).getText(), null, &err)) |renamed| {
            renamed.as(gobject.Object).unref();
        } else return fail(edit, common.tr("Cannot rename the item"), err);
    }
    edit.window.destroy();
}

fn fail(edit: *Edit, message: [:0]const u8, err: ?*glib.Error) void {
    const text = if (err) |e| e.f_message orelse "unknown error" else "unknown error";
    common.dialogs.showError(edit.window, message, std.mem.span(text));
    if (err) |e| e.free();
}

fn addRow(grid: *gtk.Grid, row: *c_int, label: [:0]const u8, value: []const u8) void {
    _ = addRowLabel(grid, row, label, value);
}

/// As addRow, and gives back the label that holds the value, for a value that is filled in later.
fn addRowLabel(grid: *gtk.Grid, row: *c_int, label: [:0]const u8, value: []const u8) *gtk.Label {
    const key = gtk.Label.new(label);
    key.setXalign(1);
    key.as(gtk.Widget).addCssClass("dim-label");
    grid.attach(key.as(gtk.Widget), 0, row.*, 1, 1);

    var buf: [1024]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{s}", .{value}, 0) catch "";
    const val = gtk.Label.new(text);
    val.setXalign(0);
    val.setSelectable(1);
    val.setWrap(1);
    grid.attach(val.as(gtk.Widget), 1, row.*, 1, 1);
    row.* += 1;
    return val;
}

fn addTime(allocator: std.mem.Allocator, grid: *gtk.Grid, row: *c_int, label: [:0]const u8, time: ?*glib.DateTime) void {
    _ = allocator;
    const utc = time orelse return;
    defer utc.unref();
    // GIO gives the time in UTC; people read their own clock.
    const dt = utc.toLocal() orelse utc;
    defer if (dt != utc) dt.unref();
    const text = dt.format("%c") orelse return;
    defer glib.free(text);
    addRow(grid, row, label, std.mem.span(text));
}

/// "owner:group". Account names can be long: `systemd-network:systemd-network`, or a domain's.
fn ownerText(buf: []u8, owner: []const u8, group: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}:{s}", .{ owner, group }) catch owner[0..@min(owner.len, buf.len)];
}

test "long owner and group names are shown whole" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("systemd-network:systemd-network", ownerText(&buf, "systemd-network", "systemd-network"));
    var tiny: [4]u8 = undefined;
    try std.testing.expectEqualStrings("long", ownerText(&tiny, "longer", "group"));
}
