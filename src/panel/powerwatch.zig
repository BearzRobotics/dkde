// SPDX-License-Identifier: GPL-2.0-or-later
//! Low-battery warnings (SPEC.md 5.1). The panel is always running, so it
//! watches the battery itself: no daemon, no init-system timer. On the way down
//! it warns at the low level, warns again at the critical level, and, unless
//! plugged in within a short grace period, runs the configured action
//! (power off by default). Nothing runs on a desktop without a battery.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");
const common = @import("common");

const log = std.log.scoped(.powerwatch);

pub const Limits = struct {
    /// Percent at or below which the first warning is shown; 0 turns warnings off.
    low: u32 = 15,
    /// Percent at or below which the second warning is shown and the action runs.
    critical: u32 = 5,
    action: Action = .poweroff,
};

pub const Action = enum {
    /// Warn only.
    none,
    sleep,
    poweroff,

    pub fn parse(text: []const u8) Action {
        if (std.ascii.eqlIgnoreCase(text, "none")) return .none;
        if (std.ascii.eqlIgnoreCase(text, "poweroff")) return .poweroff;
        if (std.ascii.eqlIgnoreCase(text, "sleep")) return .sleep;
        return .poweroff;
    }
};

pub const Reading = struct {
    percent: u32,
    /// Running on the battery: "Discharging". Charging, full and "not
    /// charging" (plugged in, held at a limit) are all on mains power.
    discharging: bool,
    /// Set by `combine`: one of the batteries is being charged.
    charging: bool = false,
};

pub fn parseReading(capacity: []const u8, status: []const u8) ?Reading {
    const percent = std.fmt.parseInt(u32, std.mem.trim(u8, capacity, " \n\r"), 10) catch return null;
    return .{ .percent = @min(percent, 100), .discharging = std.mem.eql(u8, std.mem.trim(u8, status, " \n\r"), "Discharging") };
}

/// One battery of a machine that may have several.
pub const Cell = struct {
    reading: Reading,
    /// What it holds when full (energy_full or charge_full), 0 when not told.
    full: u64 = 0,
    charging: bool = false,
};

/// The batteries as one, weighted by what each holds: a machine that empties
/// one before the other still has the other. Running on them when one is being
/// drained and none is being charged.
pub fn combine(cells: []const Cell) ?Reading {
    if (cells.len == 0) return null;
    // Without every size there is nothing to weigh by: they count alike.
    const sized = for (cells) |c| {
        if (c.full == 0) break false;
    } else true;
    var sum: u128 = 0;
    var total: u128 = 0;
    var discharging = false;
    var charging = false;
    for (cells) |c| {
        const weight: u128 = if (sized) c.full else 1;
        sum += weight * c.reading.percent;
        total += weight;
        discharging = discharging or c.reading.discharging;
        charging = charging or c.charging;
    }
    return .{ .percent = @intCast((sum + total / 2) / total), .discharging = discharging and !charging, .charging = charging };
}

test "two batteries are judged together" {
    const empty: Cell = .{ .reading = .{ .percent = 2, .discharging = true }, .full = 20 };
    const full: Cell = .{ .reading = .{ .percent = 90, .discharging = false }, .full = 60 };
    const both = combine(&.{ empty, full }).?;
    try std.testing.expectEqual(@as(u32, 68), both.percent);
    try std.testing.expect(both.discharging);
    var unsized = full;
    unsized.full = 0;
    try std.testing.expectEqual(@as(u32, 46), combine(&.{ empty, unsized }).?.percent);
    var plugged = full;
    plugged.charging = true;
    try std.testing.expect(!combine(&.{ empty, plugged }).?.discharging);
    try std.testing.expectEqual(@as(?Reading, null), combine(&.{}));
}

/// What the watcher remembers between readings.
pub const State = struct {
    warned_low: bool = false,
    warned_critical: bool = false,
    warned_mid: bool = false,
    /// The action has run for this discharge; it does not run again until the
    /// machine has been on mains power.
    acted: bool = false,
};

pub const Event = enum {
    none,
    /// Show the low-battery warning.
    low,
    /// Remind halfway between the low and critical levels (10% by default).
    reminder,
    /// Show the critical warning and start the grace period.
    critical,
};

/// Decides what a reading means. Pure, so the rules are tested.
pub fn decide(state: *State, r: ?Reading, limits: Limits) Event {
    const reading = r orelse return .none;
    if (!reading.discharging) {
        state.* = .{};
        return .none;
    }
    if (limits.low == 0) return .none;
    // A little hysteresis: a level that wobbles around the limit warns once.
    if (reading.percent > limits.low + 3) {
        state.warned_low = false;
        state.warned_critical = false;
        state.warned_mid = false;
    }
    if (limits.critical > 0 and reading.percent <= limits.critical) {
        if (!state.warned_critical) {
            state.warned_critical = true;
            state.warned_low = true;
            state.warned_mid = true;
            return .critical;
        }
        return .none;
    }
    // Halfway down, once more, so there is time to find the charger.
    const mid = (limits.low + limits.critical) / 2;
    if (limits.low >= limits.critical + 4 and reading.percent <= mid and !state.warned_mid) {
        state.warned_mid = true;
        const first = !state.warned_low;
        state.warned_low = true;
        return if (first) .low else .reminder;
    }
    if (reading.percent <= limits.low and !state.warned_low) {
        state.warned_low = true;
        return .low;
    }
    return .none;
}

/// Whether the action should run now, when the grace period ends: still on the
/// battery and still at or below the critical level.
pub fn shouldAct(state: *State, r: ?Reading, limits: Limits) bool {
    const reading = r orelse return false;
    if (state.acted or limits.action == .none or limits.critical == 0) return false;
    if (!reading.discharging or reading.percent > limits.critical) return false;
    state.acted = true;
    return true;
}

/// Seconds between readings: often enough to catch the critical level, rarely
/// enough not to matter. Closer to a limit, more often.
pub fn pollSeconds(r: ?Reading, limits: Limits) c_uint {
    const reading = r orelse return 120;
    if (!reading.discharging) return 120;
    if (reading.percent <= limits.low + 5) return 15;
    return 60;
}

/// Seconds between the critical warning and the action.
const grace_seconds: c_uint = 30;

fn sysfsRoot() []const u8 {
    return if (glib.getenv("DKDE_SYSFS_ROOT")) |r| std.mem.span(r) else "/sys";
}

fn readSmall(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const z = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(z);
    var contents: [*]u8 = undefined;
    var len: usize = 0;
    if (glib.fileGetContents(z, &contents, &len, null) == 0) return null;
    defer glib.free(contents);
    return allocator.dupe(u8, contents[0..len]) catch null;
}

/// The most batteries read at once.
const most_batteries = 8;

extern fn g_dir_read_name(dir: *glib.Dir) ?[*:0]const u8;

/// Whether a power supply of this name is a battery of the machine: `type` says "Battery" and `scope` does not
/// say "Device" (a mouse's or a pad's battery must not shut the computer down). A name BAT0..BAT3 with no `type`
/// file is taken as one, as it always was.
fn isMachineBattery(allocator: std.mem.Allocator, name: []const u8) bool {
    const kind = readAttribute(allocator, name, "type") orelse
        return name.len == 4 and std.mem.startsWith(u8, name, "BAT") and name[3] >= '0' and name[3] <= '3';
    defer allocator.free(kind);
    if (!std.mem.eql(u8, std.mem.trim(u8, kind, " \n\r"), "Battery")) return false;
    const scope = readAttribute(allocator, name, "scope") orelse return true;
    defer allocator.free(scope);
    return !std.mem.eql(u8, std.mem.trim(u8, scope, " \n\r"), "Device");
}

/// The batteries that report a level, as one.
pub fn readBattery(allocator: std.mem.Allocator) ?Reading {
    var cells: [most_batteries]Cell = undefined;
    var count: usize = 0;
    var dir_buf: [192]u8 = undefined;
    const dir_path = std.fmt.bufPrintSentinel(&dir_buf, "{s}/class/power_supply", .{sysfsRoot()}, 0) catch return null;
    const dir = glib.Dir.open(dir_path, 0, null) orelse return null;
    defer dir.close();
    while (g_dir_read_name(dir)) |entry| {
        if (count == cells.len) break;
        const name = std.mem.span(entry);
        if (name.len > 64 or !isMachineBattery(allocator, name)) continue;
        const cap = readAttribute(allocator, name, "capacity") orelse continue;
        defer allocator.free(cap);
        const status = readAttribute(allocator, name, "status");
        defer if (status) |st| allocator.free(st);
        const reading = parseReading(cap, status orelse "") orelse continue;
        cells[count] = .{ .reading = reading, .charging = std.mem.eql(u8, std.mem.trim(u8, status orelse "", " \n\r"), "Charging") };
        const full = readAttribute(allocator, name, "energy_full") orelse readAttribute(allocator, name, "charge_full");
        if (full) |text| {
            defer allocator.free(text);
            cells[count].full = std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n\r"), 10) catch 0;
        }
        count += 1;
    }
    return combine(cells[0..count]);
}

fn readAttribute(allocator: std.mem.Allocator, supply: []const u8, name: []const u8) ?[]u8 {
    var buf: [256]u8 = undefined;
    return readSmall(allocator, std.fmt.bufPrint(&buf, "{s}/class/power_supply/{s}/{s}", .{ sysfsRoot(), supply, name }) catch return null);
}

pub const PowerWatch = struct {
    allocator: std.mem.Allocator,
    config: *common.Config,
    state: State = .{},
    timer: c_uint = 0,
    grace_timer: c_uint = 0,

    pub fn create(allocator: std.mem.Allocator, config: *common.Config) ?*PowerWatch {
        // No battery, no watcher: a desktop machine never wakes this up.
        if (readBattery(allocator) == null) {
            log.debug("no battery; low-battery warnings are off", .{});
            return null;
        }
        const self = allocator.create(PowerWatch) catch return null;
        self.* = .{ .allocator = allocator, .config = config };
        self.check();
        return self;
    }

    pub fn destroy(self: *PowerWatch) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        if (self.grace_timer != 0) _ = glib.Source.remove(self.grace_timer);
        self.allocator.destroy(self);
    }

    fn limits(self: *PowerWatch) Limits {
        const a = self.allocator;
        const text = self.config.getString(a, "power", "critical-battery-action", "poweroff") catch return .{};
        defer a.free(text);
        return .{
            .low = @intCast(std.math.clamp(self.config.getInt("power", "low-battery", 15), 0, 100)),
            .critical = @intCast(std.math.clamp(self.config.getInt("power", "critical-battery", 5), 0, 100)),
            .action = Action.parse(text),
        };
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *PowerWatch = @ptrCast(@alignCast(data.?));
        self.timer = 0;
        self.check();
        return 0; // one-shot: check() sets the next one from the level
    }

    fn onGrace(data: ?*anyopaque) callconv(.c) c_int {
        const self: *PowerWatch = @ptrCast(@alignCast(data.?));
        self.grace_timer = 0;
        const l = self.limits();
        if (shouldAct(&self.state, readBattery(self.allocator), l)) self.act(l.action);
        return 0;
    }

    fn check(self: *PowerWatch) void {
        const l = self.limits();
        const reading = readBattery(self.allocator);
        switch (decide(&self.state, reading, l)) {
            .none => {},
            .low => {
                var buf: [96]u8 = undefined;
                const body = std.fmt.bufPrintSentinel(&buf, "{d}% left. Plug in the charger.", .{reading.?.percent}, 0) catch "Plug in the charger.";
                log.info("battery low: {d}%", .{reading.?.percent});
                common.notify.send("Battery low", body, "battery-caution");
            },
            .reminder => {
                var buf: [96]u8 = undefined;
                const body = std.fmt.bufPrintSentinel(&buf, "Still on the battery: {d}% left. Plug in the charger soon.", .{reading.?.percent}, 0) catch "Plug in the charger.";
                log.info("battery reminder: {d}%", .{reading.?.percent});
                common.notify.send("Battery low", body, "battery-caution");
            },
            .critical => {
                var buf: [160]u8 = undefined;
                const what = switch (l.action) {
                    .none => "Save your work now.",
                    .sleep => "Save your work. The computer goes to sleep in 30 seconds unless you plug in.",
                    .poweroff => "Save your work. The computer shuts down in 30 seconds unless you plug in.",
                };
                const body = std.fmt.bufPrintSentinel(&buf, "{d}% left. {s}", .{ reading.?.percent, what }, 0) catch "Save your work.";
                log.warn("battery critical: {d}%; action {s}", .{ reading.?.percent, @tagName(l.action) });
                // Stays until dismissed: the user may be looking away.
                common.notify.sendCritical("Battery critically low", body, "battery-empty");
                if (l.action != .none and self.grace_timer == 0) self.grace_timer = glib.timeoutAddSeconds(grace_seconds, onGrace, self);
            },
        }
        self.timer = glib.timeoutAddSeconds(pollSeconds(reading, l), onTimer, self);
    }

    /// Nothing can ask for a password here, so a command that fails must be
    /// heard of: the machine was told to be going down.
    fn shutDown(self: *PowerWatch) void {
        const command = common.power.resolve(self.allocator, self.config, "shutdown-command", common.power.detectPoweroff) orelse return self.shutDownFailed();
        defer self.allocator.free(command);
        const z = self.allocator.dupeSentinel(u8, command, 0) catch return self.shutDownFailed();
        defer self.allocator.free(z);
        var argv: [4:null]?[*:0]const u8 = .{ "sh", "-c", z.ptr, null };
        var err: ?*glib.Error = null;
        const child = gio.Subprocess.newv(@ptrCast(&argv), .{}, &err) orelse {
            if (err) |e| e.free();
            return self.shutDownFailed();
        };
        child.waitCheckAsync(null, onShutdownDone, self);
    }

    fn onShutdownDone(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *PowerWatch = @ptrCast(@alignCast(data.?));
        const child: *gio.Subprocess = @ptrCast(@alignCast(source.?));
        defer child.as(gobject.Object).unref();
        var err: ?*glib.Error = null;
        if (child.waitCheckFinish(result, &err) != 0) return;
        log.warn("the shutdown command failed: {s}", .{if (err) |e| std.mem.span(e.f_message orelse "?") else "?"});
        if (err) |e| e.free();
        self.shutDownFailed();
    }

    fn shutDownFailed(self: *PowerWatch) void {
        common.notify.sendCritical("The computer could not shut down", "Save your work and plug in now. Set a working [menu] shutdown-command; it is being put to sleep instead.", "battery-empty");
        if (!common.screenlock.sleep(self.allocator, self.config, .sleep_anyway)) log.warn("it could not be put to sleep either", .{});
    }

    fn act(self: *PowerWatch, action: Action) void {
        log.warn("battery still critical; running the action: {s}", .{@tagName(action)});
        switch (action) {
            .none => {},
            .sleep => if (!common.screenlock.sleep(self.allocator, self.config, .sleep_anyway))
                log.warn("no sleep command found; set [menu] sleep-command", .{}),
            .poweroff => self.shutDown(),
        }
    }
};

test "parse a reading" {
    const r = parseReading("14\n", "Discharging\n").?;
    try std.testing.expectEqual(@as(u32, 14), r.percent);
    try std.testing.expect(r.discharging);
    try std.testing.expect(!parseReading("50", "Charging").?.discharging);
    try std.testing.expect(!parseReading("80", "Not charging").?.discharging);
    try std.testing.expect(parseReading("x", "Discharging") == null);
}

test "warns once at low, once at critical" {
    var s: State = .{};
    const l: Limits = .{};
    try std.testing.expectEqual(Event.none, decide(&s, .{ .percent = 40, .discharging = true }, l));
    try std.testing.expectEqual(Event.low, decide(&s, .{ .percent = 15, .discharging = true }, l));
    try std.testing.expectEqual(Event.none, decide(&s, .{ .percent = 14, .discharging = true }, l));
    try std.testing.expectEqual(Event.reminder, decide(&s, .{ .percent = 10, .discharging = true }, l));
    try std.testing.expectEqual(Event.none, decide(&s, .{ .percent = 9, .discharging = true }, l));
    try std.testing.expectEqual(Event.critical, decide(&s, .{ .percent = 5, .discharging = true }, l));
    try std.testing.expectEqual(Event.none, decide(&s, .{ .percent = 4, .discharging = true }, l));
}

test "dropping straight to critical skips the low warning" {
    var s: State = .{};
    try std.testing.expectEqual(Event.critical, decide(&s, .{ .percent = 4, .discharging = true }, .{}));
    try std.testing.expectEqual(Event.none, decide(&s, .{ .percent = 4, .discharging = true }, .{}));
}

test "plugging in resets, and a wobble around the limit warns once" {
    var s: State = .{};
    const l: Limits = .{};
    try std.testing.expectEqual(Event.low, decide(&s, .{ .percent = 15, .discharging = true }, l));
    // 16, 17: still within the hysteresis band, no second warning.
    try std.testing.expectEqual(Event.none, decide(&s, .{ .percent = 17, .discharging = true }, l));
    try std.testing.expectEqual(Event.none, decide(&s, .{ .percent = 15, .discharging = true }, l));
    // Plugged in, then unplugged at 15 again: a new discharge, a new warning.
    try std.testing.expectEqual(Event.none, decide(&s, .{ .percent = 16, .discharging = false }, l));
    try std.testing.expectEqual(Event.low, decide(&s, .{ .percent = 15, .discharging = true }, l));
}

test "no battery, or warnings off" {
    var s: State = .{};
    try std.testing.expectEqual(Event.none, decide(&s, null, .{}));
    try std.testing.expectEqual(Event.none, decide(&s, .{ .percent = 3, .discharging = true }, .{ .low = 0 }));
}

test "the action runs once, only if still critical and on the battery" {
    var s: State = .{};
    const l: Limits = .{};
    try std.testing.expect(!shouldAct(&s, .{ .percent = 4, .discharging = false }, l)); // plugged in during the grace period
    try std.testing.expect(!shouldAct(&s, .{ .percent = 9, .discharging = true }, l)); // charged a little
    try std.testing.expect(shouldAct(&s, .{ .percent = 4, .discharging = true }, l));
    try std.testing.expect(!shouldAct(&s, .{ .percent = 3, .discharging = true }, l)); // not twice
    // Back on mains power clears it.
    _ = decide(&s, .{ .percent = 10, .discharging = false }, l);
    try std.testing.expect(shouldAct(&s, .{ .percent = 4, .discharging = true }, l));
    try std.testing.expect(!shouldAct(&s, .{ .percent = 4, .discharging = true }, .{ .action = .none }));
}

test "poll faster near the limit" {
    try std.testing.expectEqual(@as(c_uint, 120), pollSeconds(null, .{}));
    try std.testing.expectEqual(@as(c_uint, 120), pollSeconds(.{ .percent = 50, .discharging = false }, .{}));
    try std.testing.expectEqual(@as(c_uint, 60), pollSeconds(.{ .percent = 50, .discharging = true }, .{}));
    try std.testing.expectEqual(@as(c_uint, 15), pollSeconds(.{ .percent = 19, .discharging = true }, .{}));
}

test "Action.parse" {
    try std.testing.expectEqual(Action.none, Action.parse("none"));
    try std.testing.expectEqual(Action.poweroff, Action.parse("PowerOff"));
    try std.testing.expectEqual(Action.poweroff, Action.parse("anything else"));
}

test "batteries are found by their type, and a peripheral's is left out" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const files = [_]struct { path: []const u8, text: []const u8 }{
        .{ .path = "class/power_supply/macsmc-battery/type", .text = "Battery\n" },
        .{ .path = "class/power_supply/macsmc-battery/capacity", .text = "40\n" },
        .{ .path = "class/power_supply/macsmc-battery/status", .text = "Discharging\n" },
        .{ .path = "class/power_supply/hid-mouse/type", .text = "Battery\n" },
        .{ .path = "class/power_supply/hid-mouse/scope", .text = "Device\n" },
        .{ .path = "class/power_supply/hid-mouse/capacity", .text = "1\n" },
        .{ .path = "class/power_supply/hid-mouse/status", .text = "Discharging\n" },
        .{ .path = "class/power_supply/AC/type", .text = "Mains\n" },
        .{ .path = "class/power_supply/AC/capacity", .text = "99\n" },
    };
    for (files) |f| {
        try tmp.dir.createDirPath(io, std.fs.path.dirname(f.path).?);
        try tmp.dir.writeFile(io, .{ .sub_path = f.path, .data = f.text });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const rootz = try a.dupeSentinel(u8, root, 0);
    defer a.free(rootz);
    _ = glib.setenv("DKDE_SYSFS_ROOT", rootz, 1);
    defer glib.unsetenv("DKDE_SYSFS_ROOT");
    const r = readBattery(a).?;
    try std.testing.expectEqual(@as(u32, 40), r.percent);
    try std.testing.expect(r.discharging);
}
