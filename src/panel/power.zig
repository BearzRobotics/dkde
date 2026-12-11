// SPDX-License-Identifier: GPL-2.0-or-later
//! Lock, Sleep, Log Off, Restart and Shut Down: what the Start menu's buttons
//! and the Ctrl+Alt+Delete window run.

const std = @import("std");

const glib = @import("glib2");
const gdk = @import("gdk4");
const gtk = @import("gtk4");

const common = @import("common");
const surface = @import("surface.zig");

const log = std.log.scoped(.power);

pub const Action = enum { lock, sleep, logoff, restart, shutdown };

/// Lock and Sleep are offered only when there is something to run for them.
pub fn available(a: std.mem.Allocator, config: *const common.Config, action: Action) bool {
    const command = switch (action) {
        .lock => common.power.resolve(a, config, "lock-command", common.power.detectLock),
        .sleep => common.power.resolve(a, config, "sleep-command", common.power.detectSleep),
        else => return true,
    } orelse return false;
    a.free(command);
    return true;
}

pub fn perform(a: std.mem.Allocator, config: *const common.Config, action: Action) void {
    switch (action) {
        .lock => _ = common.screenlock.lockNow(a, config),
        .sleep => if (!common.screenlock.sleep(a, config, .stay_awake)) log.warn("no sleep command found; set [menu] sleep-command", .{}),
        .logoff => {
            if (common.power.chosen(a, config, "logoff-command")) |command| {
                defer a.free(command);
                return runLine(a, "logoff-command", command);
            }
            runLine(a, "logoff-command", common.session.defaultLogoff(common.session.kind()));
        },
        .restart => runResolved(a, config, "restart-command", common.power.detectReboot),
        .shutdown => runResolved(a, config, "shutdown-command", common.power.detectPoweroff),
    }
}

/// Runs the configured power command, else the one that fits (logind's when it runs).
fn runResolved(a: std.mem.Allocator, config: *const common.Config, key: [:0]const u8, detect: common.power.Detect) void {
    const command = common.power.resolve(a, config, key, detect) orelse return;
    defer a.free(command);
    runLine(a, key, command);
}

fn runLine(a: std.mem.Allocator, key: [:0]const u8, command: []const u8) void {
    const commandz = a.dupeSentinel(u8, command, 0) catch return;
    defer a.free(commandz);

    var argc: c_int = 0;
    var argv: [*:null]?[*:0]u8 = undefined;
    if (glib.shellParseArgv(commandz, &argc, &argv, null) == 0) {
        log.warn("panel.toml: cannot parse {s}='{s}'", .{ key, command });
        return;
    }
    defer glib.strfreev(argv);

    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(a);
    for (argv[0..@intCast(argc)]) |arg| list.append(a, std.mem.span(arg.?)) catch return;
    // Without logind (dinit, SysV) poweroff and reboot are root's: ask for the password
    // (dkde's own dialog, then sudo) instead of failing silently as the user.
    const first = std.fs.path.basename(list.items[0]);
    const system_command = std.mem.eql(u8, first, "poweroff") or std.mem.eql(u8, first, "reboot") or std.mem.eql(u8, first, "halt");
    if (system_command and std.c.geteuid() != 0 and !common.power.system_probe.has_logind(null)) {
        common.elevate.run(null, if (std.mem.eql(u8, first, "reboot")) "Restart the computer" else "Shut down the computer", list.items, "", PowerDone, onPowerDone, &power_done);
        return;
    }
    common.appinfo.spawn(a, list.items);
}

const PowerDone = struct {};
var power_done: PowerDone = .{};

fn onPowerDone(_: *PowerDone, outcome: common.elevate.Outcome, message: []const u8) void {
    if (outcome == .failed) log.warn("power command failed: {s}", .{message});
}

/// The window Ctrl+Alt+Delete opens: the five actions over a dimmed screen. Escape, or a click on the
/// dimmed part, closes it.
pub const Dialog = struct {
    allocator: std.mem.Allocator,
    config: *const common.Config,
    window: *gtk.Window,
    buttons: [5]Button = undefined,
    on_closed: *const fn (*anyopaque) void,
    on_closed_data: *anyopaque,

    const Button = struct { dialog: *Dialog, action: Action };

    pub fn open(
        allocator: std.mem.Allocator,
        config: *const common.Config,
        monitor: *gdk.Monitor,
        on_closed: *const fn (*anyopaque) void,
        on_closed_data: *anyopaque,
    ) !*Dialog {
        const self = try allocator.create(Dialog);
        const window = gtk.Window.new();
        window.as(gtk.Widget).addCssClass("dkde-power-backdrop");
        self.* = .{ .allocator = allocator, .config = config, .window = window, .on_closed = on_closed, .on_closed_data = on_closed_data };

        const box = gtk.Box.new(.horizontal, 8);
        box.as(gtk.Widget).addCssClass("dkde-power");
        box.as(gtk.Widget).setHalign(.center);
        box.as(gtk.Widget).setValign(.center);

        const choices = [_]struct { Action, [:0]const u8, [:0]const u8 }{
            .{ .lock, common.tr("Lock"), "system-lock-screen-symbolic" },
            .{ .sleep, common.tr("Sleep"), "system-suspend-symbolic" },
            .{ .logoff, common.tr("Log Off"), "system-log-out-symbolic" },
            .{ .restart, common.tr("Restart"), "system-reboot-symbolic" },
            .{ .shutdown, common.tr("Shut Down"), "system-shutdown-symbolic" },
        };
        for (choices, 0..) |entry, i| {
            if (!available(allocator, config, entry[0])) continue;
            const content = gtk.Box.new(.vertical, 6);
            const icon = gtk.Image.newFromIconName(entry[2]);
            icon.setPixelSize(20);
            content.append(icon.as(gtk.Widget));
            content.append(gtk.Label.new(entry[1]).as(gtk.Widget));
            const button = gtk.Button.new();
            button.setChild(content.as(gtk.Widget));
            if (entry[0] == .shutdown) button.as(gtk.Widget).addCssClass("destructive-action");
            self.buttons[i] = .{ .dialog = self, .action = entry[0] };
            _ = gtk.Button.signals.clicked.connect(button, *Button, &onAction, &self.buttons[i], .{});
            box.append(button.as(gtk.Widget));
        }
        window.setChild(box.as(gtk.Widget));
        const outside = gtk.GestureClick.new();
        _ = gtk.GestureClick.signals.pressed.connect(outside, *Dialog, &onOutside, self, .{});
        window.as(gtk.Widget).addController(outside.as(gtk.EventController));

        const keys = gtk.EventControllerKey.new();
        _ = gtk.EventControllerKey.signals.key_pressed.connect(keys, *Dialog, &onKey, self, .{});
        window.as(gtk.Widget).addController(keys.as(gtk.EventController));

        surface.setup(window, .{
            .name_space = "dkde-power",
            .layer = .overlay,
            .monitor = monitor,
            .anchors = &.{ .top, .bottom, .left, .right },
            .exclusive_zone = -1,
            .keyboard_mode = .exclusive,
        });
        window.present();
        // Enter pressed by reflex must not shut anything down: no button starts with the focus.
        box.as(gtk.Widget).setFocusable(1);
        _ = box.as(gtk.Widget).grabFocus();
        return self;
    }

    pub fn close(self: *Dialog) void {
        const callback = self.on_closed;
        const data = self.on_closed_data;
        self.window.destroy();
        self.allocator.destroy(self);
        callback(data);
    }

    fn onAction(_: *gtk.Button, button: *Button) callconv(.c) void {
        const a = button.dialog.allocator;
        const config = button.dialog.config;
        const action = button.action;
        button.dialog.close();
        perform(a, config, action);
    }

    fn onOutside(_: *gtk.GestureClick, _: c_int, x: f64, y: f64, self: *Dialog) callconv(.c) void {
        const window = self.window.as(gtk.Widget);
        if (window.pick(x, y, .{})) |hit| if (hit == window) self.close();
    }

    fn onKey(_: *gtk.EventControllerKey, keyval: c_uint, _: c_uint, _: gdk.ModifierType, self: *Dialog) callconv(.c) c_int {
        if (keyval != gdk.KEY_Escape) return 0;
        self.close();
        return 1;
    }
};
