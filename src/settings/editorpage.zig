// SPDX-License-Identifier: GPL-2.0-or-later
//! The Text editor page: language servers for dkde-edit (optional). A language server is a separate program
//! (zls, clangd, pylsp...) that tells the editor about errors and what a name means. Nothing is started unless
//! a command is set here; the page writes the `lsp-<language>` keys of edit.toml(5) at once (not staged with
//! Apply, since each row is complete by itself) and never starts a server itself.

const std = @import("std");
const gtk = @import("gtk4");
const common = @import("common");

const win = @import("window.zig");
const SettingsWindow = win.SettingsWindow;

const gpa = std.heap.c_allocator;
const tr = common.tr;

const Known = struct { id: [:0]const u8, name: [:0]const u8, command: [:0]const u8 };

/// Servers the page can suggest, by GtkSourceView language id (the editor looks them up by that id).
pub const known = [_]Known{
    .{ .id = "zig", .name = "Zig", .command = "zls" },
    .{ .id = "c", .name = "C", .command = "clangd" },
    .{ .id = "cpp", .name = "C++", .command = "clangd" },
    .{ .id = "rust", .name = "Rust", .command = "rust-analyzer" },
    .{ .id = "go", .name = "Go", .command = "gopls" },
    .{ .id = "python3", .name = "Python", .command = "pylsp" },
    .{ .id = "js", .name = "JavaScript", .command = "typescript-language-server --stdio" },
    .{ .id = "typescript", .name = "TypeScript", .command = "typescript-language-server --stdio" },
    .{ .id = "lua", .name = "Lua", .command = "lua-language-server" },
    .{ .id = "sh", .name = "Shell", .command = "bash-language-server start" },
};

/// Whether the first word of `command` is a program found in PATH (or an absolute path that can be run).
pub fn installed(command: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, command, " \t");
    const prog = words.next() orelse return false;
    var buf: [4200]u8 = undefined;
    if (std.mem.indexOfScalar(u8, prog, '/') != null) return runnable(prog);
    const path = std.mem.span(std.c.getenv("PATH") orelse return false);
    var dirs = std.mem.tokenizeScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, prog }) catch continue;
        if (runnable(full)) return true;
    }
    return false;
}

fn runnable(path: []const u8) bool {
    var z: [4200]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&z, "{s}", .{path}, 0) catch return false;
    return std.c.access(p, 1) == 0; // X_OK
}

const Row = struct { page: *EditorPage, id: [:0]u8, key: [:0]u8, status: *gtk.Label, entry: *gtk.Entry };

pub const EditorPage = struct {
    cfg: common.Config,
    box: *gtk.Box,
    list: *gtk.Box,
    rows: std.ArrayList(*Row) = .empty,
    id_entry: *gtk.Entry,
    cmd_entry: *gtk.Entry,
    note: *gtk.Label,

    pub fn build(window: *SettingsWindow) ?*gtk.Box {
        _ = window;
        const cfg = common.Config.load(gpa, "edit.toml") catch return null;
        const page = SettingsWindow.newPage(tr("Text editor"));
        const self = gpa.create(EditorPage) catch return null;
        self.* = .{ .cfg = cfg, .box = page, .list = gtk.Box.new(.vertical, 6), .id_entry = gtk.Entry.new(), .cmd_entry = gtk.Entry.new(), .note = gtk.Label.new("") };
        _ = gtk.Widget.signals.destroy.connect(page, *EditorPage, &onDestroy, self, .{});

        SettingsWindow.addSection(page, tr("Language servers"));
        const intro = gtk.Label.new(tr("Optional. A language server is a program (such as zls for Zig or clangd for C) that shows errors and warnings under the text, explains the name at the cursor (Ctrl+Alt+K) and jumps to where it is defined (F12). Install the program, then enter its command beside the language. Nothing runs unless a command is set; the editor starts it when you open a file of that language. Applies to files opened afterwards."));
        intro.setXalign(0);
        intro.setWrap(1);
        intro.as(gtk.Widget).addCssClass("dim-label");
        page.append(intro.as(gtk.Widget));

        page.append(self.list.as(gtk.Widget));

        const detect = gtk.Button.newWithLabel(tr("Fill in the servers found on this computer"));
        detect.as(gtk.Widget).setHalign(.start);
        _ = gtk.Button.signals.clicked.connect(detect, *EditorPage, &onDetect, self, .{});
        page.append(detect.as(gtk.Widget));

        SettingsWindow.addSection(page, tr("Another language"));
        const how = gtk.Label.new(tr("For a language not listed: its id as GtkSourceView names it (the language shown in the editor's status bar, in lower case, such as \"php\" or \"ruby\") and the command that starts its server."));
        how.setXalign(0);
        how.setWrap(1);
        how.as(gtk.Widget).addCssClass("dim-label");
        page.append(how.as(gtk.Widget));
        self.id_entry.setPlaceholderText(tr("Language id, for example ruby"));
        self.id_entry.setMaxLength(40);
        self.cmd_entry.setPlaceholderText(tr("Command, for example solargraph stdio"));
        self.cmd_entry.as(gtk.Widget).setHexpand(1);
        const add = gtk.Button.newWithLabel(tr("Add"));
        _ = gtk.Button.signals.clicked.connect(add, *EditorPage, &onAdd, self, .{});
        const row = gtk.Box.new(.horizontal, 8);
        row.append(self.id_entry.as(gtk.Widget));
        row.append(self.cmd_entry.as(gtk.Widget));
        row.append(add.as(gtk.Widget));
        page.append(row.as(gtk.Widget));
        self.note.setXalign(0);
        self.note.setWrap(1);
        self.note.as(gtk.Widget).addCssClass("dim-label");
        page.append(self.note.as(gtk.Widget));

        self.fill();
        return page;
    }

    fn onDestroy(_: *gtk.Box, self: *EditorPage) callconv(.c) void {
        self.clearRows();
        self.rows.deinit(gpa);
        self.cfg.deinit();
        gpa.destroy(self);
    }

    fn clearRows(self: *EditorPage) void {
        for (self.rows.items) |r| {
            gpa.free(r.id);
            gpa.free(r.key);
            gpa.destroy(r);
        }
        self.rows.clearRetainingCapacity();
    }

    fn say(self: *EditorPage, text: [:0]const u8) void {
        self.note.setText(text);
    }

    fn isKnown(id: []const u8) bool {
        for (known) |k| if (std.mem.eql(u8, k.id, id)) return true;
        return false;
    }

    /// Rebuilds the rows: the known languages, then any other `lsp-` key already in the file.
    fn fill(self: *EditorPage) void {
        while (self.list.as(gtk.Widget).getFirstChild()) |c| self.list.remove(c);
        self.clearRows();
        self.cfg.reload() catch {};
        for (known) |k| self.addRow(k.id, k.name, k.command, false);
        const keys = self.cfg.groupKeys(gpa, "edit") catch return;
        defer common.config.freeStringList(gpa, keys);
        for (keys) |key| {
            if (!std.mem.startsWith(u8, key, "lsp-")) continue;
            const id = key[4..];
            if (id.len == 0 or isKnown(id)) continue;
            self.addRow(id, id, "", true);
        }
    }

    fn addRow(self: *EditorPage, id: []const u8, name: []const u8, suggest: []const u8, custom: bool) void {
        const r = gpa.create(Row) catch return;
        const id_z = gpa.dupeSentinel(u8, id, 0) catch return gpa.destroy(r);
        const key = std.fmt.allocPrintSentinel(gpa, "lsp-{s}", .{id}, 0) catch {
            gpa.free(id_z);
            return gpa.destroy(r);
        };
        const current = self.cfg.getString(gpa, "edit", key, "") catch gpa.dupe(u8, "") catch return;
        defer gpa.free(current);
        const entry = gtk.Entry.new();
        entry.as(gtk.Widget).setSizeRequest(280, -1);
        var ph: [160]u8 = undefined;
        entry.setPlaceholderText(std.fmt.bufPrintSentinel(&ph, "{s}", .{suggest}, 0) catch "");
        if (gpa.dupeSentinel(u8, current, 0)) |t| {
            defer gpa.free(t);
            entry.as(gtk.Editable).setText(t);
        } else |_| {}
        const status = gtk.Label.new("");
        status.as(gtk.Widget).addCssClass("dim-label");
        status.as(gtk.Widget).setSizeRequest(110, -1);
        r.* = .{ .page = self, .id = id_z, .key = key, .status = status, .entry = entry };
        self.rows.append(gpa, r) catch {
            gpa.free(id_z);
            gpa.free(key);
            return gpa.destroy(r);
        };
        updateStatus(r);
        _ = gtk.Editable.signals.changed.connect(entry, *Row, &onChanged, r, .{});

        const box = gtk.Box.new(.horizontal, 8);
        box.append(entry.as(gtk.Widget));
        box.append(status.as(gtk.Widget));
        if (custom) {
            const rm = gtk.Button.newWithLabel(tr("Remove"));
            _ = gtk.Button.signals.clicked.connect(rm, *Row, &onRemove, r, .{});
            box.append(rm.as(gtk.Widget));
        }
        var title: [100]u8 = undefined;
        const label = std.fmt.bufPrintSentinel(&title, "{s}", .{name}, 0) catch "";
        SettingsWindow.addRowDesc(self.list, label, null, box.as(gtk.Widget));
    }

    fn updateStatus(r: *Row) void {
        const text = std.mem.span(r.entry.as(gtk.Editable).getText());
        if (text.len == 0) return r.status.setText(tr("Off"));
        r.status.setText(if (installed(text)) tr("Found") else tr("Not installed"));
    }

    fn onChanged(entry: *gtk.Entry, r: *Row) callconv(.c) void {
        const text = std.mem.span(entry.as(gtk.Editable).getText());
        const trimmed = std.mem.trim(u8, text, " \t");
        if (trimmed.len == 0) {
            r.page.cfg.removeKey("edit", r.key) catch {};
        } else {
            const z = gpa.dupeSentinel(u8, trimmed, 0) catch return;
            defer gpa.free(z);
            r.page.cfg.setString("edit", r.key, z) catch |e| {
                std.log.warn("cannot save {s}: {s}", .{ r.key, @errorName(e) });
                r.page.say(tr("The setting could not be saved."));
                return;
            };
        }
        updateStatus(r);
    }

    fn onRemove(_: *gtk.Button, r: *Row) callconv(.c) void {
        const page = r.page;
        page.cfg.removeKey("edit", r.key) catch {};
        page.fill(); // frees r
    }

    fn onDetect(_: *gtk.Button, self: *EditorPage) callconv(.c) void {
        var n: u32 = 0;
        for (known) |k| {
            for (self.rows.items) |r| {
                if (!std.mem.eql(u8, r.id, k.id)) continue;
                if (std.mem.span(r.entry.as(gtk.Editable).getText()).len != 0) break;
                if (installed(k.command)) {
                    r.entry.as(gtk.Editable).setText(k.command);
                    n += 1;
                }
                break;
            }
        }
        if (n == 0) self.say(tr("No new language servers were found in PATH.")) else {
            var buf: [100]u8 = undefined;
            self.say(std.fmt.bufPrintSentinel(&buf, "{d} set.", .{n}, 0) catch "Done.");
        }
    }

    fn onAdd(_: *gtk.Button, self: *EditorPage) callconv(.c) void {
        const id = std.mem.trim(u8, std.mem.span(self.id_entry.as(gtk.Editable).getText()), " \t");
        const cmd = std.mem.trim(u8, std.mem.span(self.cmd_entry.as(gtk.Editable).getText()), " \t");
        if (id.len == 0 or cmd.len == 0) return self.say(tr("Enter a language id and a command."));
        for (id) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '+')) return self.say(tr("A language id has letters, digits, - and _ only."));
        const key = std.fmt.allocPrintSentinel(gpa, "lsp-{s}", .{id}, 0) catch return;
        defer gpa.free(key);
        const z = gpa.dupeSentinel(u8, cmd, 0) catch return;
        defer gpa.free(z);
        self.cfg.setString("edit", key, z) catch return self.say(tr("The setting could not be saved."));
        self.id_entry.as(gtk.Editable).setText("");
        self.cmd_entry.as(gtk.Editable).setText("");
        self.fill();
        self.say(tr("Added."));
    }
};

test "installed finds sh and refuses nonsense" {
    try std.testing.expect(installed("sh -c x"));
    try std.testing.expect(!installed("definitely-not-a-program-xyz"));
    try std.testing.expect(!installed(""));
    try std.testing.expect(installed("/bin/sh"));
}

test "known servers have unique ids and commands" {
    for (known, 0..) |a, i| {
        try std.testing.expect(a.command.len > 0);
        for (known[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a.id, b.id));
    }
}
