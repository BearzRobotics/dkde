// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-settings: the settings app (SPEC.md 5.5).

const std = @import("std");
const cli = @import("cli");
const gio = @import("gio2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const SettingsWindow = @import("window.zig").SettingsWindow;

const App = struct {
    allocator: std.mem.Allocator,
    appearance: ?*common.style.Appearance = null,
    /// Page to open first, from `--page <id>`.
    page: ?[:0]const u8 = null,

    fn activate(app: *gtk.Application, self: *App) callconv(.c) void {
        common.style.load(self.allocator) catch |err|
            std.log.warn("stylesheet not loaded: {s}", .{@errorName(err)});
        self.appearance = common.style.Appearance.create(self.allocator) catch null;

        const window = SettingsWindow.create(self.allocator, app) catch |err| {
            std.log.err("cannot create the window: {s}", .{@errorName(err)});
            return;
        };
        if (self.page) |id| window.showPage(id);
        window.present();
    }
};

pub const std_options: std.Options = .{ .logFn = common.log.logFn, .log_level = .debug };

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{
        .name = "dkde-settings",
        .summary = "Desktop settings",
        .usage = "[--page PAGE]",
        .options =
        \\  --page PAGE   open this page first (a separate argument:
        \\                 --page network). An unknown PAGE is ignored.
        \\
        \\PAGE is one of:
        \\  appearance taskbar windows effects startmenu   (Personalization)
        \\  display audio power freeze about developer     (System)
        \\  network bluetooth printers mouse keyboard shortcuts  (Devices)
        \\  defaults terminal sources                      (Apps)
        \\  datetime region                                (Time & language)
        \\  online loginscreen users                       (Accounts)
        \\or a category: personalization system devices apps time accounts.
        \\
        \\Changes to dkde.toml, panel.toml and term.toml wait for the Apply bar;
        \\other pages act at once. Pages that change the system (users, time,
        \\sources, login screen, printer sharing) need the padlock in the title
        \\bar (your password, kept in memory only, for sudo).
        \\
        \\Examples:
        \\  dkde-settings --page display     dkde-settings --page users
        \\
        \\Exit: 0 ok, 2 unknown option. Manual: man dkde-settings
        ,
        .value_options = &.{"--page"},
    });
    common.perf.init();
    var debug_allocator: common.perf.Gpa = .{};
    defer debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var app: App = .{ .allocator = allocator };
    const args = init.args.vector;
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 1) {
        if (std.mem.eql(u8, std.mem.span(args[i]), "--page")) app.page = std.mem.span(args[i + 1]);
    }
    defer if (app.appearance) |a| a.destroy();

    // Uniqueness needs a session D-Bus, which dkde does not have.
    const gtk_app = gtk.Application.new("org.dkde.settings", .{ .non_unique = true });
    defer gtk_app.as(gobject.Object).unref();
    common.runapp.quitAfterEnv(gtk_app);
    _ = gio.Application.signals.activate.connect(gtk_app, *App, &App.activate, &app, .{});

    // GApplication only gets the program name; --page is ours.
    var argv = [_]?[*:0]const u8{ init.args.vector[0], null };
    const status = gio.Application.run(gtk_app.as(gio.Application), 1, @ptrCast(&argv));
    if (status != 0) std.process.exit(@intCast(status));
}

test {
    _ = @import("editorpage.zig");
    _ = @import("developerpage.zig");
    _ = @import("sysinfo.zig");
    _ = @import("hardware.zig");
    _ = @import("hwpages.zig");
    _ = @import("netparse.zig");
    _ = @import("shortcut_toml.zig");
    _ = @import("sessionconf.zig");
    _ = @import("powerextra.zig");
    _ = @import("sourcespage.zig");
    _ = @import("freezepage.zig");
    _ = @import("displaylayout.zig");
    _ = @import("fontpicker.zig");
    _ = @import("printerparse.zig");
    _ = @import("windowrules.zig");
}

// A test declared inside a struct is compiled only when the struct is referenced: name these two.
test {
    _ = @import("hwpages.zig").NetworkPage;
    _ = @import("developerpage.zig").DeveloperPage;
}

test {
    _ = @import("users.zig");
    _ = @import("window.zig");
}
