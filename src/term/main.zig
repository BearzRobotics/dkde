// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-term: the terminal emulator (SPEC.md 5.3).

const std = @import("std");
const cli = @import("cli");
const gio = @import("gio2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");
const common = @import("common");

const window_mod = @import("window.zig");
const TermWindow = window_mod.TermWindow;
const dropdown = @import("dropdown.zig");
const look = @import("look.zig");
const consolelook = @import("consolelook.zig");

const App = struct {
    /// No window could be made: the program ends saying so.
    failed: bool = false,
    allocator: std.mem.Allocator,
    config: common.Config,
    appearance: ?*common.style.Appearance = null,
    /// Command given after `-e`, run in the first tab instead of the shell.
    command: ?[]const []const u8,
    /// `--dropdown`: the drop-down terminal.
    dropdown: bool = false,

    fn activate(app: *gtk.Application, self: *App) callconv(.c) void {
        common.style.load(self.allocator) catch |err|
            std.log.warn("stylesheet not loaded: {s}", .{@errorName(err)});
        self.appearance = common.style.Appearance.create(self.allocator) catch null;

        window_mod.installSignalHandlers(app);
        // Without a command, the tabs of the last session come back.
        if (self.command != null) window_mod.started_with_command = true;
        const window = (if (self.command == null and !self.dropdown) blk: {
            const w = TermWindow.createEmpty(self.allocator, app, &self.config) catch |err| break :blk err;
            if (!w.restoreSession()) w.newDefaultTab() catch |err| {
                // A window with no tab shows nothing to work with: say why, as for any other failure.
                w.window.as(gtk.Window).destroy();
                break :blk err;
            };
            break :blk w;
        } else TermWindow.create(self.allocator, app, &self.config, self.command)) catch |err| {
            std.log.err("cannot create the window: {s}", .{@errorName(err)});
            // Started from a launcher or a shortcut there is no terminal to read the log in: say it where it is seen.
            var text: [256]u8 = undefined;
            const what = if (self.command) |c| (if (c.len > 0) c[0] else "the shell") else "the shell";
            if (std.fmt.bufPrintSentinel(&text, "cannot start {s} ({s})", .{ what, @errorName(err) }, 0)) |t| {
                common.appinfo.spawn(self.allocator, &.{ "notify-send", "-u", "critical", "dkde-term", t });
            } else |_| {}
            self.failed = true;
            return;
        };
        if (self.dropdown) {
            window.makeDropdown(@intCast(std.math.clamp(self.config.getInt("terminal", "dropdown-height", 45), 10, 95)));
            dropdown.listen(window.window.as(gtk.Window));
        }
        window.present();
    }
};

pub const std_options: std.Options = .{ .logFn = termLog, .log_level = .debug };

var stream_warnings: u32 = 0;
var picture_warnings: u32 = 0;

/// The log, except that the terminal library's complaints about the bytes it is fed (binary output sends
/// hundreds a second) stop after twenty of each kind, so a stray `cat` of a binary file does not fill the log.
/// Its debug line for every picture command (thousands for one large picture) is never written.
fn termLog(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (scope == .kitty_gfx and level == .debug) return;
    if ((scope == .stream or scope == .kitty_gfx) and level == .warn) {
        const count = if (scope == .stream) &stream_warnings else &picture_warnings;
        count.* +|= 1;
        if (count.* > 20) return;
        if (count.* == 20) return common.log.logFn(level, scope, "further warnings of this kind are not logged (binary data on the screen?)", .{});
    }
    common.log.logFn(level, scope, format, args);
}

pub fn main(init: std.process.Init.Minimal) !void {
    look.open = consolelook.open;
    cli.handle(init.args, .{
        .name = "dkde-term",
        .summary = "Terminal emulator",
        .usage = "[--dropdown] [-e COMMAND [ARG...]]",
        .options =
        \\Start a terminal window. Without -e it runs your shell ($SHELL) in a
        \\profile of term.toml and brings back the tabs of the last session.
        \\
        \\Options:
        \\  -e COMMAND [ARG...]  run COMMAND instead of the shell; everything
        \\                       after -e belongs to COMMAND (no session restore)
        \\  --dropdown           show or hide the drop-down terminal that slides
        \\                       down from the top of the screen (the first use
        \\                       starts it; bind it to a key, F12 in dkde)
        \\  --                   end of options
        \\
        \\Profiles, colour scheme (default: linux), custom colours and shortcuts
        \\are set in ~/.config/dkde/term.toml or Settings > Terminal.
        \\
        \\Examples:
        \\  dkde-term
        \\  dkde-term -e htop
        \\  dkde-term --dropdown
        \\
        \\Exit status: 0 normal, 1 no window could be made, 2 unknown option.
        \\Manual: man dkde-term, man term.toml
        ,
        .accepted = &.{"--dropdown"},
        .stop_at = &.{"-e"},
    });
    var want_dropdown = false;
    for (init.args.vector[1..]) |a| {
        if (std.mem.eql(u8, std.mem.span(a), "-e")) break;
        if (std.mem.eql(u8, std.mem.span(a), "--dropdown")) want_dropdown = true;
    }
    if (want_dropdown) {
        // A running drop-down terminal only shows or hides itself.
        if (dropdown.toggleRunning()) return;
        if (!dropdown.claimStart()) return;
        dropdown.reexecWithLayerShell(@ptrCast(init.args.vector));
        // Only the restarted program, or one that could not restart, gets here.
        dropdown.restoreEnvironment();
    }
    common.perf.init();
    var debug_allocator: common.perf.Gpa = .{};
    defer debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    // `dkde-term -e command args...` runs `command` instead of the shell.
    var command: std.ArrayList([]const u8) = .empty;
    defer command.deinit(allocator);
    const args = init.args.vector[1..];
    for (args, 0..) |a, i| if (std.mem.eql(u8, std.mem.span(a), "-e")) {
        for (args[i + 1 ..]) |arg| try command.append(allocator, std.mem.span(arg));
        break;
    };

    var app: App = .{
        .allocator = allocator,
        .config = try common.Config.load(allocator, "term.toml"),
        .command = if (command.items.len > 0) command.items else null,
        .dropdown = want_dropdown,
    };
    defer app.config.deinit();
    defer if (app.appearance) |a| a.destroy();

    // Uniqueness needs a session D-Bus, which dkde does not have.
    const gtk_app = gtk.Application.new("org.dkde.term", .{ .non_unique = true });
    defer gtk_app.as(gobject.Object).unref();
    common.runapp.quitAfterEnv(gtk_app);
    _ = gio.Application.signals.activate.connect(gtk_app, *App, &App.activate, &app, .{});

    // GApplication only gets the program name; the rest is ours.
    var argv = [_]?[*:0]const u8{ init.args.vector[0], null };
    const status = gio.Application.run(gtk_app.as(gio.Application), 1, @ptrCast(&argv));
    if (status != 0) std.process.exit(@intCast(status));
    if (app.failed) std.process.exit(1);
}

test {
    _ = @import("copymode.zig");
    _ = @import("background.zig");
    _ = @import("profile.zig");
    _ = @import("pty.zig");
    _ = @import("view.zig");
    _ = @import("window.zig");
    _ = @import("embed.zig");
    _ = @import("urls.zig");
    _ = @import("images.zig");
    _ = @import("imgproto.zig");
    _ = @import("status.zig");
    _ = @import("finder.zig");
    _ = @import("safety.zig");
    _ = @import("consolelook.zig");
    _ = @import("session.zig");
    _ = @import("arrange.zig");
    _ = @import("dropdown.zig");
    _ = @import("schemes.zig");
}

test "libghostty-vt parses a sequence" {
    const vt = @import("ghostty-vt");
    var tm: vt.Terminal = try .init(std.testing.io, std.testing.allocator, .{ .cols = 20, .rows = 5 });
    defer tm.deinit(std.testing.allocator);
    var stream = tm.vtStream();
    defer stream.deinit();
    stream.nextSlice("hi\x1b[1;32m there\x1b[0m");
    const text = try tm.plainString(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "hi there"));
}
