// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-idle: runs the lock, screen-off and sleep actions after the keyboard and
//! pointer have been quiet for the configured time (SPEC.md 5.1). It uses
//! `ext-idle-notify-v1` and reads `[power]` and `[menu]` of panel.toml, which it
//! watches, so changes in Settings apply at once.
//!
//!   [power] dim-after, lock-after, screen-off-after, sleep-after   minutes; 0 = never
//!   [power] dim-level                                   percent the backlight is dimmed to (needs brightnessctl or light)
//!   [power] battery-separate, <key>-battery             other times while running on the battery
//!   [power] lock-before-sleep                           default true: no sleep until the screen is locked
//!   [menu]  lock-command, sleep-command                 empty = detect

const std = @import("std");
const cli = @import("cli");
const glib = @import("glib2");
const wayland = @import("wayland");
const core = @import("core");
const wldesktop = @import("wldesktop");
const x11desktop = @import("x11desktop");
const SleepWatch = @import("sleepwatch.zig").SleepWatch;

const wl = wayland.client.wl;
const ext = wayland.client.ext;

pub const std_options: std.Options = .{ .logFn = core.log.logFn, .log_level = .debug };

const log = std.log.scoped(.idle);

extern fn system(command: [*:0]const u8) c_int;

const Kind = enum { dim, lock, screen_off, sleep };

const Idle = struct {
    allocator: std.mem.Allocator,
    config: core.Config,
    /// Wayland: the connection and the idle notifier. On X11 these stay null and `x11` is used.
    display: ?*wl.Display = null,
    x11: ?x11desktop.idle.Idle = null,
    /// Which actions have fired since the last input.
    fired: [4]bool = .{ false, false, false, false },
    /// The backlight was dimmed by us and is to be restored when the user returns.
    dimmed: bool = false,
    notifier: ?*ext.IdleNotifierV1 = null,
    seat: ?*wl.Seat = null,
    registry: ?*wl.Registry = null,
    desktop: core.desktop.Desktop = .{},
    notifications: std.ArrayList(*Watch) = .empty,
    /// Running on a battery; read again every few seconds, and the timeouts are set up again when it changes.
    on_battery: bool = false,
    /// The backlight tool, when there is one, for dimming.
    brightness: ?core.power.Brightness = null,
    /// The screens that were on when they were switched off here, and so the
    /// ones to switch on again.
    blanked: [32]u64 = undefined,
    blanked_n: usize = 0,
    screens_wanted_off: bool = false,
    screen_retries: u8 = 0,
    /// Checks made that the screens really came back (see onVerify).
    verify_tries: u8 = 0,
    verify_pending: bool = false,
    /// Set up at least once, from settings that could be read.
    armed: bool = false,
    /// The file is broken: nothing is set up again from it.
    held: bool = false,
    /// Minutes are treated as seconds when set, so a test does not wait an hour.
    fast: bool = false,

    const Watch = struct { owner: *Idle, kind: Kind, handle: *ext.IdleNotificationV1 };

    fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, self: *Idle) void {
        switch (event) {
            .global => |g| {
                const name = std.mem.span(g.interface);
                if (std.mem.eql(u8, name, std.mem.span(ext.IdleNotifierV1.interface.name))) {
                    self.notifier = registry.bind(g.name, ext.IdleNotifierV1, 1) catch null;
                } else if (std.mem.eql(u8, name, std.mem.span(wl.Seat.interface.name))) {
                    if (self.seat == null) self.seat = registry.bind(g.name, wl.Seat, 1) catch null;
                }
            },
            .global_remove => {},
        }
    }

    /// The timeout in minutes; on a battery, with separate times chosen, the "-battery" key.
    fn minutes(self: *Idle, key: [:0]const u8) u32 {
        var buf: [64]u8 = undefined;
        var zbuf: [72]u8 = undefined;
        const chosen = core.power.timeoutKey(&buf, key, self.on_battery, self.config.getBool("power", "battery-separate", false));
        const zkey = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{chosen}, 0) catch return 0;
        return @intCast(@max(0, self.config.getInt("power", zkey, 0)));
    }

    fn clearWatches(self: *Idle) void {
        for (self.notifications.items) |w| {
            w.handle.destroy();
            self.allocator.destroy(w);
        }
        self.notifications.clearRetainingCapacity();
    }

    /// (Re)creates one notification per configured timeout.
    fn arm(self: *Idle) void {
        // What has been done is undone first. A new notification only says
        // "resumed" after it has itself gone idle, so the screens would stay
        // off, and the dimming on, for good.
        for (std.enums.values(Kind)) |kind| {
            if (!self.fired[@backingInt(kind)]) continue;
            self.fired[@backingInt(kind)] = false;
            self.run(kind, false);
        }
        self.armed = true;
        if (self.x11 != null) return;
        self.clearWatches();
        const notifier = self.notifier orelse return;
        const seat = self.seat orelse return;
        const scale: u32 = if (self.fast) 1000 else 60_000;
        const wanted = [_]struct { key: [:0]const u8, kind: Kind }{
            .{ .key = "dim-after", .kind = .dim },
            .{ .key = "lock-after", .kind = .lock },
            .{ .key = "screen-off-after", .kind = .screen_off },
            .{ .key = "sleep-after", .kind = .sleep },
        };
        for (wanted) |w| {
            const m = self.minutes(w.key);
            if (m == 0) continue;
            const handle = notifier.getIdleNotification(std.math.cast(u32, @as(u64, m) * scale) orelse std.math.maxInt(u32), seat) catch continue;
            const watch = self.allocator.create(Watch) catch {
                handle.destroy();
                continue;
            };
            watch.* = .{ .owner = self, .kind = w.kind, .handle = handle };
            self.notifications.append(self.allocator, watch) catch {
                handle.destroy();
                self.allocator.destroy(watch);
                continue;
            };
            handle.setListener(*Watch, onNotification, watch);
            log.info("{s} after {d} {s}", .{ @tagName(w.kind), m, if (self.fast) "seconds" else "minutes" });
        }
        _ = self.display.?.flush();
    }

    fn onNotification(_: *ext.IdleNotificationV1, event: ext.IdleNotificationV1.Event, w: *Watch) void {
        const self = w.owner;
        switch (event) {
            .idled => {
                self.fired[@backingInt(w.kind)] = true;
                self.run(w.kind, true);
            },
            .resumed => {
                self.fired[@backingInt(w.kind)] = false;
                self.run(w.kind, false);
            },
        }
    }

    /// Switches the screens that were on to what is wanted now. One the user
    /// had switched off is left alone. Where the compositor has
    /// wlr-output-power-management the screens are blanked by power mode: they
    /// keep their mode and place, so nothing is reconfigured and waking is a
    /// plain commit. Otherwise (or when `force`) the outputs are disabled and
    /// enabled through wlr-output-management.
    fn switchScreens(self: *Idle, force: bool) void {
        if (self.blanked_n == 0) {
            if (self.desktop.outputs().len == 0) log.warn("no outputs to switch (the compositor lacks wlr-output-management)", .{});
            return;
        }
        if (!force) {
            var all = true;
            for (self.blanked[0..self.blanked_n]) |id| {
                if (!self.desktop.setOutputPower(id, !self.screens_wanted_off)) all = false;
            }
            if (all) {
                log.debug("switching the screens {s} by power mode", .{if (self.screens_wanted_off) "off" else "on"});
                if (self.display) |d| _ = d.flush();
                self.scheduleVerify();
                return;
            }
        }
        var edits: [32]core.desktop.OutputEdit = undefined;
        for (self.blanked[0..self.blanked_n], 0..) |id, i| edits[i] = .{ .id = id, .change = .{ .enabled = !self.screens_wanted_off } };
        self.desktop.configureOutputs(edits[0..self.blanked_n], onScreens, self);
        if (self.display) |d| _ = d.flush();
        self.scheduleVerify();
    }

    /// After waking, look again in a moment: a screen that did not come back is
    /// switched on once more, forcibly, so a black screen is a short delay.
    fn scheduleVerify(self: *Idle) void {
        if (self.screens_wanted_off or self.verify_pending) return;
        self.verify_pending = true;
        _ = glib.timeoutAdd(1500, onVerify, self);
    }

    fn onVerify(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Idle = @ptrCast(@alignCast(data.?));
        self.verify_pending = false;
        if (self.screens_wanted_off) return 0;
        var back = true;
        for (self.blanked[0..self.blanked_n]) |id| {
            for (self.desktop.outputs()) |o| {
                if (o.id != id) continue;
                if (!o.enabled) back = false;
            }
            if (self.desktop.outputPowered(id)) |on| if (!on) {
                back = false;
            };
        }
        if (back) return 0;
        if (self.verify_tries >= 3) {
            log.err("the screens did not come back on after {d} tries", .{self.verify_tries});
            return 0;
        }
        self.verify_tries += 1;
        log.warn("a screen is still off; switching the screens on again (try {d})", .{self.verify_tries});
        self.screen_retries = 0;
        // Wake by power mode and by enabling the output: whichever state it is stuck in.
        for (self.blanked[0..self.blanked_n]) |id| _ = self.desktop.setOutputPower(id, true);
        self.switchScreens(true);
        return 0;
    }

    /// A refused change (the screens changed meanwhile) is tried again: a
    /// screen left off cannot be got back without it.
    fn onScreens(data: ?*anyopaque, ok: bool) void {
        const self: *Idle = @ptrCast(@alignCast(data.?));
        log.debug("switching the screens: {s}", .{if (ok) "done" else "refused"});
        if (ok or self.screen_retries >= 5) return;
        self.screen_retries += 1;
        _ = glib.timeoutAdd(500, onRetryScreens, self);
    }

    fn onRetryScreens(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Idle = @ptrCast(@alignCast(data.?));
        log.warn("switching the screens {s} again", .{if (self.screens_wanted_off) "off" else "on"});
        self.switchScreens(true);
        return 0;
    }

    fn shell(self: *Idle, command: []const u8) void {
        // Run in the background so the wait for the next event never blocks.
        const line = std.fmt.allocPrintSentinel(self.allocator, "{s} >/dev/null 2>&1 &", .{command}, 0) catch return;
        defer self.allocator.free(line);
        _ = system(line);
    }

    /// The backlight level now, in percent.
    fn brightnessPercent(self: *Idle) ?u32 {
        const tool = self.brightness orelse return null;
        var out: [*:0]u8 = undefined;
        const command: [:0]const u8 = if (tool == .brightnessctl) "brightnessctl -m" else "light -G";
        if (glib.spawnCommandLineSync(command, &out, null, null, null) == 0) return null;
        const text = std.mem.span(out);
        defer glib.free(out);
        if (tool == .light) {
            const value = std.fmt.parseFloat(f64, std.mem.trim(u8, text, " \n")) catch return null;
            return @intFromFloat(@round(value));
        }
        // "device,class,current,percent%,max"
        var fields = std.mem.splitScalar(u8, std.mem.trim(u8, text, " \n"), ',');
        _ = fields.next();
        _ = fields.next();
        _ = fields.next();
        const pct = std.mem.trimEnd(u8, fields.next() orelse return null, "%");
        return std.fmt.parseInt(u32, pct, 10) catch null;
    }

    fn run(self: *Idle, kind: Kind, idled: bool) void {
        switch (kind) {
            .dim => {
                const tool = self.brightness orelse return log.warn("cannot dim the screen: install brightnessctl (or light)", .{});
                if (idled) {
                    const level: u32 = @intCast(std.math.clamp(self.config.getInt("power", "dim-level", 30), 1, 100));
                    // Never brighten a screen that is already dimmer than the dim level.
                    if (self.brightnessPercent()) |now_pct| if (now_pct <= level) return;
                    var buf: [96]u8 = undefined;
                    log.info("dimming the screen to {d}%", .{level});
                    self.shell(core.power.dimCommand(&buf, tool, level));
                    self.dimmed = true;
                } else if (self.dimmed) {
                    log.info("restoring the screen brightness", .{});
                    self.shell(core.power.restoreCommand(tool));
                    self.dimmed = false;
                }
            },
            .lock => if (idled) {
                _ = core.screenlock.lockNow(self.allocator, &self.config);
            },
            .screen_off => {
                log.info("screen {s}", .{if (idled) "off" else "on"});
                if (self.x11) |x| {
                    if (idled) {
                        if (!x.screenOff()) log.warn("the X server has no DPMS; cannot switch the screen off", .{});
                    } else x.screenOn();
                    return;
                }
                self.screens_wanted_off = idled;
                self.screen_retries = 0;
                self.verify_tries = 0;
                if (idled) {
                    self.blanked_n = 0;
                    for (self.desktop.outputs()) |o| {
                        if (!o.enabled or self.blanked_n == self.blanked.len) continue;
                        self.blanked[self.blanked_n] = o.id;
                        self.blanked_n += 1;
                    }
                }
                self.switchScreens(false);
            },
            .sleep => if (idled) {
                if (!core.screenlock.sleep(self.allocator, &self.config, .stay_awake)) log.warn("no sleep command found: set [menu] sleep-command", .{});
            },
        }
    }

    fn onWaylandReadable(_: *glib.IOChannel, _: glib.IOCondition, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Idle = @ptrCast(@alignCast(data.?));
        if (self.display.?.dispatch() != .SUCCESS) {
            log.err("lost the connection to the compositor", .{});
            std.process.exit(1);
        }
        return 1;
    }

    /// X11 has no idle notifications to subscribe to, so the time since the last input is read once a second
    /// and each action fires when it passes its limit, and ends when input comes back.
    fn onX11Tick(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Idle = @ptrCast(@alignCast(data.?));
        const x = self.x11 orelse return 0;
        x.drain();
        const idle_ms = x.idleMs() orelse return 1;
        const scale: u32 = if (self.fast) 1000 else 60_000;
        const wanted = [_]struct { key: [:0]const u8, kind: Kind }{
            .{ .key = "dim-after", .kind = .dim },
            .{ .key = "lock-after", .kind = .lock },
            .{ .key = "screen-off-after", .kind = .screen_off },
            .{ .key = "sleep-after", .kind = .sleep },
        };
        for (wanted, 0..) |w, i| {
            const m = self.minutes(w.key);
            if (m == 0) continue;
            const over = idle_ms >= @as(u64, m) * scale;
            if (over and !self.fired[i]) {
                self.fired[i] = true;
                self.run(w.kind, true);
            } else if (!over and self.fired[i]) {
                self.fired[i] = false;
                self.run(w.kind, false);
            }
        }
        return 1;
    }

    /// The machine moved between mains and battery: the timeouts may differ, so they are set up again.
    fn onPowerPoll(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Idle = @ptrCast(@alignCast(data.?));
        const now_on = core.power.onBattery();
        if (now_on != self.on_battery and !self.held) {
            self.on_battery = now_on;
            log.info("now on {s}", .{if (now_on) "the battery" else "mains power"});
            // With one set of times for both there is nothing to set up again, and
            // doing so would light the screens and restart every countdown.
            if (self.config.getBool("power", "battery-separate", false)) self.arm();
        }
        return 1;
    }

    fn onConfigChanged(self: *Idle) void {
        // A typing mistake in the file would bring back the shipped times, which
        // never lock. The times in use stay until the file can be read again.
        if (self.armed and self.config.user_malformed) {
            log.warn("panel.toml cannot be read; keeping the idle times in use", .{});
            core.notify.send("Idle settings not changed", "panel.toml has a mistake in it. The screen lock and power times in use are kept until it is fixed.", "dialog-warning");
            self.held = true;
            return;
        }
        self.held = false;
        self.arm();
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{ .name = "dkde-idle", .summary = "Idle and screen-lock daemon", .options =
        \\A background program, started by the session. It takes no operands.
        \\After the keyboard and pointer have been quiet it can, in minutes:
        \\  dim-after         dim the backlight (brightnessctl or light)
        \\  lock-after        lock the screen
        \\  screen-off-after  switch the screens off
        \\  sleep-after       lock, then suspend
        \\Any input undoes dimming and screen-off. 0 means never (the default).
        \\
        \\Settings: [power] and [menu] in ~/.config/dkde/panel.toml, read again
        \\whenever the file is saved. Set them in Settings > Power & lock.
        \\  lock-before-sleep  lock before any suspend (default true)
        \\  battery-separate   use the *-after-battery times on battery power
        \\  lock-command, sleep-command   [menu]; empty detects a tool
        \\
        \\Needs ext-idle-notify-v1 (Wayland) or MIT-SCREEN-SAVER (X11).
        \\Environment: DKDE_IDLE_SECONDS=1 counts minutes as seconds (testing)
        \\Exit status: 0 help or version; 1 no compositor or no idle protocol;
        \\2 unknown option. Signals: none handled.
        \\Documentation: man dkde-idle   man panel.toml
    });
    core.perf.init();
    var debug_allocator: core.perf.Gpa = .{};
    defer debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var idle: Idle = .{
        .allocator = allocator,
        .config = try core.Config.load(allocator, "panel.toml"),
        .fast = glib.getenv("DKDE_IDLE_SECONDS") != null,
    };
    defer idle.config.deinit();
    idle.on_battery = core.power.onBattery();
    idle.brightness = core.power.detectBrightness(core.power.system_probe);
    _ = glib.timeoutAddSeconds(15, Idle.onPowerPoll, &idle);

    var sleep_watch: SleepWatch = undefined;
    if (core.power.system_probe.has_logind(null)) _ = sleep_watch.start(allocator, &idle.config);

    // Under a Wayland compositor the idle notifier does the work; without one, on X11, the time since the
    // last input is polled.
    if (glib.getenv("WAYLAND_DISPLAY") == null and glib.getenv("DISPLAY") != null) {
        idle.x11 = x11desktop.idle.Idle.open() orelse {
            log.err("cannot connect to the X server, or it has no MIT-SCREEN-SAVER extension", .{});
            std.process.exit(1);
        };
        log.info("X11: polling the idle time", .{});
        idle.arm();
        idle.config.watch(Idle, Idle.onConfigChanged, &idle) catch |err| log.warn("config not watched: {s}", .{@errorName(err)});
        _ = glib.timeoutAdd(1000, Idle.onX11Tick, &idle);
        glib.MainLoop.new(null, 0).run();
        return;
    }

    const display = wl.Display.connect(null) catch {
        log.err("cannot connect to the compositor", .{});
        std.process.exit(1);
    };
    idle.display = display;
    idle.registry = try display.getRegistry();
    idle.registry.?.setListener(*Idle, Idle.registryEvent, &idle);
    if (display.roundtrip() != .SUCCESS) std.process.exit(1);
    idle.desktop = wldesktop.Wayland.create(allocator, display, .{ .windows = false, .workspaces = false, .capture = false }, .{ .data = &idle });
    defer idle.desktop.destroy();
    if (idle.notifier == null) {
        log.err("the compositor does not offer ext-idle-notify-v1", .{});
        std.process.exit(1);
    }
    idle.arm();
    idle.config.watch(Idle, Idle.onConfigChanged, &idle) catch |err| log.warn("config not watched: {s}", .{@errorName(err)});

    const channel = glib.IOChannel.unixNew(display.getFd());
    _ = glib.ioAddWatch(channel, .{ .in = true, .hup = true, .err = true }, Idle.onWaylandReadable, &idle);
    const loop = glib.MainLoop.new(null, 0);
    loop.run();
}

test {
    _ = @import("core");
}
