// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-files: the file manager (SPEC.md 5.4).

const std = @import("std");
const cli = @import("cli");
const gio = @import("gio2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const FilesWindow = @import("window.zig").FilesWindow;
const arc = @import("arc.zig");

const App = struct {
    allocator: std.mem.Allocator,
    config: common.Config,
    /// Folder to open, from the command line.
    start: ?[:0]const u8,
    appearance: ?*common.style.Appearance = null,
    window: ?*FilesWindow = null,

    fn activate(app: *gtk.Application, self: *App) callconv(.c) void {
        common.style.load(self.allocator) catch |err|
            std.log.warn("stylesheet not loaded: {s}", .{@errorName(err)});

        self.appearance = common.style.Appearance.create(self.allocator) catch null;
        const window = FilesWindow.create(self.allocator, app, &self.config, self.start) catch |err| {
            std.log.err("cannot create the window: {s}", .{@errorName(err)});
            std.process.exit(1);
        };
        self.window = window;
        window.present();
    }
};

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

/// The helper modes: `--archive-extract ARCHIVE DEST` and
/// `--archive-pack FORMAT OUT DIR NAME...`. They print a sentence on failure and
/// exit 1. The file manager runs itself this way so libarchive works in its own
/// process (see arc.zig).
fn archiveHelper(init: std.process.Init.Minimal) ?u8 {
    const args = init.args.vector;
    if (args.len < 2) return null;
    const mode = std.mem.span(args[1]);
    const gpa = std.heap.c_allocator;
    if (std.mem.startsWith(u8, mode, "--archive-")) arc.useUtf8Names();
    var out: [1024]u8 = undefined;
    if (std.mem.eql(u8, mode, "--archive-extract") and args.len == 4) {
        const report = arc.extractAll(gpa, std.mem.span(args[2]), std.mem.span(args[3])) catch |err| return fail(&out, err);
        var said: [1600]u8 = undefined;
        if (report.message(&said)) |text| _ = std.c.write(1, text.ptr, text.len);
        return 0;
    }
    if (std.mem.eql(u8, mode, "--archive-pack") and args.len >= 6) {
        const format = arc.formatOf(std.mem.span(args[2])) orelse return fail(&out, error.Unsupported);
        var names = gpa.alloc([]const u8, args.len - 5) catch return 1;
        defer gpa.free(names);
        for (args[5..], 0..) |a, i| names[i] = std.mem.span(a);
        const report = arc.packAll(gpa, format, std.mem.span(args[3]), std.mem.span(args[4]), names) catch |err| return fail(&out, err);
        var said: [1600]u8 = undefined;
        if (report.messageAs(&said, "Packed")) |text| _ = std.c.write(1, text.ptr, text.len);
        return 0;
    }
    return null;
}

fn fail(_: []u8, err: anyerror) u8 {
    const text = arc.describe(err);
    _ = std.c.write(1, text.ptr, text.len);
    return 1;
}

pub fn main(init: std.process.Init.Minimal) !void {
    if (archiveHelper(init)) |status| std.process.exit(status);
    // The background service for "show in folder" (see service.zig).
    if (init.args.vector.len == 2 and std.mem.eql(u8, std.mem.span(init.args.vector[1]), "--service"))
        std.process.exit(@import("service.zig").run());
    cli.handle(init.args, .{
        .name = "dkde-files",
        .summary = "File manager",
        .usage = "[DIRECTORY | ARCHIVE | URI]",
        .options =
        \\Opens a window showing DIRECTORY (a path; the home folder when
        \\omitted). If the operand is an archive (zip, tar.*, 7z, rar, iso, ...)
        \\its folder is shown and the archive is opened like a folder.
        \\If it is any other file, the folder it is in is shown with the file
        \\chosen. Only the first argument is used and it must be the operand.
        \\
        \\Examples:
        \\  dkde-files
        \\  dkde-files ~/Downloads
        \\  dkde-files ./backup.tar.gz
        \\
        \\Settings (view, sort, bookmarks, context menu): ~/.config/dkde/files.toml
        \\Exit status: 0 normal, 2 unknown option.
        \\Warning: Shift+Delete, Empty Trash and Replace on a name conflict
        \\destroy data; the program asks first.
        \\Manual: man dkde-files, man files.toml
        ,
    });
    common.perf.init();
    var debug_allocator: common.perf.Gpa = .{};
    defer debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var app: App = .{
        .allocator = allocator,
        .config = try common.Config.load(allocator, "files.toml"),
        .start = if (cli.operands(init.args.vector).len > 0) std.mem.span(cli.operands(init.args.vector)[0]) else null,
    };
    defer app.config.deinit();
    // Settings changes files.toml while Files runs; what reads it again picks the change up.
    app.config.watch(App, configReloaded, &app) catch |err| std.log.warn("cannot watch files.toml: {s}", .{@errorName(err)});
    defer if (app.appearance) |a| a.destroy();

    // Declared before the application, so it runs after GTK has let go.
    defer if (app.window) |w| w.free();

    // Uniqueness needs a session D-Bus, which dkde does not have.
    const gtk_app = gtk.Application.new("org.dkde.files", .{ .non_unique = true });
    defer gtk_app.as(gobject.Object).unref();
    common.runapp.quitAfterEnv(gtk_app);
    _ = gio.Application.signals.activate.connect(gtk_app, *App, &App.activate, &app, .{});

    // Only the program name goes to GApplication: the folder argument is ours.
    // GApplication walks argv to its NULL terminator, so give it its own.
    var argv = [_]?[*:0]const u8{ init.args.vector[0], null };
    const status = gio.Application.run(gtk_app.as(gio.Application), 1, @ptrCast(&argv));
    if (status != 0) std.process.exit(@intCast(status));
}

fn configReloaded(self: *App) void {
    if (self.window) |w| w.configChanged();
}

test {
    _ = @import("pure.zig");
    _ = @import("context.zig");
    _ = @import("clipboard.zig");
    _ = @import("props.zig");
    _ = @import("ops.zig");
    _ = @import("conflict.zig");
    _ = @import("folder.zig");
    _ = @import("arc.zig");
    _ = @import("search.zig");
    _ = @import("archive.zig");
    _ = @import("trash.zig");
    _ = @import("removal.zig");
    _ = @import("dirsize.zig");
    _ = @import("thumbs.zig");
    _ = @import("undo.zig");
    _ = @import("checksum.zig");
    _ = @import("bulk.zig");
    _ = @import("preview.zig");
    _ = @import("ownership.zig");
}
