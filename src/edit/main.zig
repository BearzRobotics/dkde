// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-edit: the text editor (SPEC.md 5.6). Notepad-simple to start with,
//! with what gedit, GNOME Text Editor and Kate offer when it is wanted:
//! syntax colours, line numbers and the other GtkSourceView extras when
//! that library is installed (source.zig), find and replace with regular
//! expressions, files in any common encoding and line ending, a folder
//! panel, Find in Files, split view, extra cursors, spell checking, and tabs
//! (with unsaved text) that come back after a restart or a crash.

const std = @import("std");
const cli = @import("cli");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const Editor = @import("editor.zig").Editor;

const App = struct {
    allocator: std.mem.Allocator,
    config: common.Config,
    appearance: ?*common.style.Appearance = null,
    /// Files to open, one tab each, from the command line.
    files: []const [:0]const u8,
    editor: ?*Editor = null,
    gtk_app: ?*gtk.Application = null,

    /// SIGTERM (a logout, `kill`, a shutdown): the unsaved text is written as drafts now, as the 1.5 s timer
    /// might not have run since the last typing, and the editor quits as it does when the session ends
    /// (R5-APP-008).
    fn onTerminate(data: ?*anyopaque) callconv(.c) c_int {
        const self: *App = @ptrCast(@alignCast(data.?));
        if (self.editor) |editor| {
            editor.saveOnSignal();
            editor.window.as(gtk.Window).destroy();
        }
        if (self.gtk_app) |a| a.as(gio.Application).quit();
        return 0;
    }

    fn activate(app: *gtk.Application, self: *App) callconv(.c) void {
        // A later launch with no file, handed to us: a new tab.
        if (self.editor) |editor| {
            editor.newDocument();
            return show(editor);
        }
        common.style.load(self.allocator) catch |err|
            std.log.warn("stylesheet not loaded: {s}", .{@errorName(err)});
        self.appearance = common.style.Appearance.create(self.allocator) catch null;
        const editor = Editor.create(self.allocator, app, &self.config) catch |err| {
            std.log.err("cannot create the window: {s}", .{@errorName(err)});
            return;
        };
        editor.restoreSession(self.files.len > 0);
        for (self.files) |path| editor.openPath(path);
        self.editor = editor;
        _ = gtk.Widget.signals.destroy.connect(editor.window.as(gtk.Widget), *App, &onWindowDestroyed, self, .{});
        show(editor);
    }

    /// A later launch's files, handed to us.
    fn open(_: *gtk.Application, files: [*]*gio.File, count: c_int, _: [*:0]u8, self: *App) callconv(.c) void {
        const editor = self.editor orelse return;
        for (files[0..@intCast(count)]) |file| editor.openFile(file, null);
        show(editor);
    }

    fn show(editor: *Editor) void {
        editor.window.as(gtk.Window).present();
        editor.focusTextSoon();
    }

    fn onWindowDestroyed(_: *gtk.Widget, self: *App) callconv(.c) void {
        self.editor = null;
    }
};

extern fn g_unix_signal_add(signum: c_int, handler: *const fn (?*anyopaque) callconv(.c) c_int, user_data: ?*anyopaque) c_uint;

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{
        .name = "dkde-edit",
        .summary = "Text editor",
        .usage = "[FILE...]",
        .options =
        \\Opens each FILE in a tab. Without FILE the tabs of the last session
        \\(and any unsaved text, also after a crash) come back. Files keep their
        \\encoding (UTF-8, UTF-16, Windows-1252, ISO-8859-1) and line endings.
        \\There are no other options: settings are in ~/.config/dkde/edit.toml
        \\and in the menus. Use ./-name for a file whose name starts with "-".
        \\
        \\Examples:
        \\  dkde-edit notes.txt
        \\  dkde-edit src/main.c src/util.c
        \\
        \\Keys: Ctrl+S save, Ctrl+F find, Ctrl+H replace, Ctrl+Shift+F find in
        \\files, Ctrl+I go to line, F9 file panel, Ctrl+` terminal.
        \\Environment: DKDE_EDIT_PLAIN=1 turns the syntax-colour library off.
        \\Exit status: 0 normal, 2 unknown option.
        \\Manual: man dkde-edit, man edit.toml
        ,
    });
    common.perf.init();
    var debug_allocator: common.perf.Gpa = .{};
    defer debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var files: std.ArrayList([:0]const u8) = .empty;
    defer files.deinit(allocator);
    for (cli.operands(init.args.vector)) |arg| try files.append(allocator, std.mem.span(arg));

    var app: App = .{
        .allocator = allocator,
        .config = try common.Config.load(allocator, "edit.toml"),
        .files = files.items,
    };
    defer app.config.deinit();
    defer if (app.appearance) |a| a.destroy();

    // The first editor takes the name; a later one hands its files over when
    // the setting asks for that, and otherwise has a window of its own.
    var gtk_app = gtk.Application.new("org.dkde.edit", .{ .handles_open = true });
    var err: ?*glib.Error = null;
    const registered = gio.Application.register(gtk_app.as(gio.Application), null, &err) != 0;
    if (err) |e| e.free();
    const remote = registered and gio.Application.getIsRemote(gtk_app.as(gio.Application)) != 0;
    if (remote and app.config.getBool("edit", "open-in-tabs", false)) {
        // Not unreffed: dropping an application that registered and never ran draws a warning.
        return handOver(allocator, gtk_app.as(gio.Application), app.files);
    }
    if (!registered or remote) {
        gtk_app.as(gobject.Object).unref();
        gtk_app = gtk.Application.new("org.dkde.edit", .{ .non_unique = true });
    }
    defer gtk_app.as(gobject.Object).unref();
    common.runapp.quitAfterEnv(gtk_app);
    _ = gio.Application.signals.activate.connect(gtk_app, *App, &App.activate, &app, .{});
    _ = gio.Application.signals.open.connect(gtk_app, *App, &App.open, &app, .{});
    app.gtk_app = gtk_app;
    _ = g_unix_signal_add(15, &App.onTerminate, &app); // SIGTERM, delivered on the main loop

    // GApplication only gets the program name; the file arguments are ours.
    var argv = [_]?[*:0]const u8{ init.args.vector[0], null };
    const status = gio.Application.run(gtk_app.as(gio.Application), 1, @ptrCast(&argv));
    if (status != 0) std.process.exit(@intCast(status));
}

/// Sends the files (or the wish for a new tab) to the editor already running.
fn handOver(allocator: std.mem.Allocator, running: *gio.Application, args: []const [:0]const u8) !void {
    if (args.len == 0) return running.activate();
    const files = try allocator.alloc(*gio.File, args.len);
    defer allocator.free(files);
    // Made here, so a relative name means what it meant where it was typed.
    for (files, args) |*file, arg| file.* = gio.File.newForCommandlineArg(arg);
    defer for (files) |file| file.as(gobject.Object).unref();
    running.open(files.ptr, @intCast(files.len), "");
}

test {
    _ = @import("textfile.zig");
    _ = @import("search.zig");
    _ = @import("memory.zig");
    _ = @import("sessions.zig");
    _ = @import("doc.zig");
    _ = @import("panels.zig");
    _ = @import("brackets.zig");
    _ = @import("editorconfig.zig");
    _ = @import("outline.zig");
    _ = @import("transforms.zig");
    _ = @import("diff.zig");
    _ = @import("replacefiles.zig");
    _ = @import("extras.zig");
    _ = @import("fuzzy.zig");
    _ = @import("fold.zig");
    _ = @import("snippets.zig");
    _ = @import("macro.zig");
    _ = @import("markdown.zig");
    _ = @import("uiextras.zig");
    _ = @import("quickpick.zig");
    _ = @import("gitgutter.zig");
    _ = @import("folding.zig");
    _ = @import("snippetui.zig");
    _ = @import("macroui.zig");
    _ = @import("preview.zig");
    _ = @import("lsp.zig");
    _ = @import("lspui.zig");
}
