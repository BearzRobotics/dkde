// SPDX-License-Identifier: GPL-2.0-or-later
//! Quick settings (SPEC.md 5.1): status icons in the bar for network, sound,
//! battery and airplane mode, and a flyout with the controls: Wi-Fi,
//! Bluetooth and Airplane mode toggles, volume and brightness sliders, and
//! the battery level. `[panel] quick-settings` lists which are shown.
//! `[panel] battery-percent` writes the battery level beside its icon, and
//! `[panel] network-notifications` pops up a notification when the network
//! connects or disconnects.
//!
//! Everything goes through small tools or sysfs and is optional: a control
//! whose tool or hardware is missing (no battery, no `ip`, no backlight)
//! simply does not appear. See also hardware.zig in the Settings app.

const std = @import("std");
const gdk = @import("gdk4");
const glib = @import("glib2");
const gobject = @import("gobject2");
const gtk = @import("gtk4");

const common = @import("common");
const proc = common.proc;
const audio = common.audio;
const linewatch = @import("linewatch.zig");
const LineWatch = linewatch.LineWatch;
const sysevents = @import("sysevents.zig");
const powerwatch = @import("powerwatch.zig");
const Osd = @import("osd.zig").Osd;

pub const Kind = enum { network, bluetooth, airplane, sound, brightness, battery };
pub const kinds = std.enums.values(Kind);

pub fn kindName(kind: Kind) []const u8 {
    return @tagName(kind);
}

// ---- parsers (pure) ------------------------------------------------------------------

/// Joins the first Wi-Fi device to a saved network once the radio is back.
/// Connecting fails until a scan has found the network again (6 to 7 seconds on
/// the hardware tried), so it is tried every 2 seconds for half a minute. A
/// device that NetworkManager is already connecting is left alone.
const reconnect_script =
    "nmcli radio wifi on; " ++
    "d=$(nmcli -t -f DEVICE,TYPE device status | sed -n 's/:wifi$//p' | head -n 1); " ++
    "[ -n \"$d\" ] || exit 0; " ++
    "for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do " ++
    "sleep 2; " ++
    "case $(nmcli -t -f DEVICE,STATE device status | sed -n \"s/^$d://p\") in connect*) exit 0;; esac; " ++
    "nmcli -w 20 device connect \"$d\" && exit 0; " ++
    "done; exit 1";

pub const Net = struct { wifi: bool = false, wired: bool = false };

/// `ip -br addr`: "wlan0 UP 192.168.1.5/24 ...". An interface counts as
/// connected when it is UP and has an address; wl* is Wi-Fi, en*/eth* is wired.
pub fn parseNet(text: []const u8) Net {
    var net: Net = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.tokenizeAny(u8, line, " \t\r");
        const name = f.next() orelse continue;
        const state = f.next() orelse continue;
        if (!std.mem.eql(u8, state, "UP")) continue;
        if (f.next() == null) continue;
        if (std.mem.startsWith(u8, name, "wl")) net.wifi = true;
        if (std.mem.startsWith(u8, name, "en") or std.mem.startsWith(u8, name, "eth")) net.wired = true;
    }
    return net;
}

/// `rfkill list`: true when every radio is soft-blocked, false when any is
/// on, null when there are no radios at all.
pub fn parseRfkill(text: []const u8) ?bool {
    var seen = false;
    var all_blocked = true;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const key = "Soft blocked:";
        if (!std.mem.startsWith(u8, line, key)) continue;
        seen = true;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[key.len..], " "), "yes")) all_blocked = false;
    }
    return if (seen) all_blocked else null;
}

pub const Battery = struct { percent: u32, charging: bool };

pub fn batteryIcon(buf: []u8, b: Battery) []const u8 {
    const level = (b.percent + 5) / 10 * 10;
    return std.fmt.bufPrint(buf, "battery-level-{d}{s}-symbolic", .{ @min(level, 100), if (b.charging) "-charging" else "" }) catch "battery-symbolic";
}

pub fn volumeIcon(state: audio.State) [:0]const u8 {
    if (state.muted or state.volume_percent == 0) return "audio-volume-muted-symbolic";
    if (state.volume_percent < 34) return "audio-volume-low-symbolic";
    if (state.volume_percent < 67) return "audio-volume-medium-symbolic";
    return "audio-volume-high-symbolic";
}

pub fn brightnessPercent(current: u32, max: u32) u32 {
    if (max == 0) return 0;
    return @intCast(@min(100, (@as(u64, current) * 100 + max / 2) / max));
}

test "network state" {
    const n = parseNet("lo UNKNOWN 127.0.0.1/8\neth0 UP 10.0.0.2/24\nwlan0 DOWN\n");
    try std.testing.expect(n.wired and !n.wifi);
    try std.testing.expect(parseNet("wlan0 UP 192.168.1.5/24 fe80::1/64\n").wifi);
    try std.testing.expect(!parseNet("wlan0 UP\n").wifi);
    try std.testing.expect(!parseNet("").wifi);
}

test "rfkill" {
    try std.testing.expectEqual(@as(?bool, true), parseRfkill("0: phy0: Wireless LAN\n\tSoft blocked: yes\n\tHard blocked: no\n1: hci0: Bluetooth\n\tSoft blocked: yes\n"));
    try std.testing.expectEqual(@as(?bool, false), parseRfkill("0: phy0: Wireless LAN\n\tSoft blocked: yes\n1: hci0: Bluetooth\n\tSoft blocked: no\n"));
    try std.testing.expectEqual(@as(?bool, null), parseRfkill(""));
}

test "battery" {
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("battery-level-80-charging-symbolic", batteryIcon(&buf, .{ .percent = 78, .charging = true }));
    try std.testing.expectEqualStrings("battery-level-100-symbolic", batteryIcon(&buf, .{ .percent = 99, .charging = false }));
    try std.testing.expectEqualStrings("battery-level-0-symbolic", batteryIcon(&buf, .{ .percent = 3, .charging = false }));
}

test "sound icon and brightness" {
    try std.testing.expectEqualStrings("audio-volume-muted-symbolic", volumeIcon(.{ .volume_percent = 50, .muted = true }));
    try std.testing.expectEqualStrings("audio-volume-high-symbolic", volumeIcon(.{ .volume_percent = 90, .muted = false }));
    try std.testing.expectEqual(@as(u32, 50), brightnessPercent(128, 255));
    try std.testing.expectEqual(@as(u32, 0), brightnessPercent(5, 0));
}

// ---- sysfs ----------------------------------------------------------------------------

fn readSmall(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    const z = allocator.dupeSentinel(u8, path, 0) catch return null;
    defer allocator.free(z);
    var contents: [*]u8 = undefined;
    var len: usize = 0;
    if (glib.fileGetContents(z, &contents, &len, null) == 0) return null;
    defer glib.free(contents);
    return allocator.dupe(u8, contents[0..len]) catch null;
}

/// Where sysfs is mounted; tests point this at a fake tree.
fn sysfsRoot() []const u8 {
    return if (glib.getenv("DKDE_SYSFS_ROOT")) |r| std.mem.span(r) else "/sys";
}

/// All the machine's batteries as one, as the low-battery warnings see them.
fn readBattery(allocator: std.mem.Allocator) ?Battery {
    const r = powerwatch.readBattery(allocator) orelse return null;
    return .{ .percent = r.percent, .charging = r.charging };
}

extern fn g_dir_read_name(dir: *glib.Dir) ?[*:0]const u8;

fn readDirName(dir: *glib.Dir) ?[*:0]const u8 {
    return g_dir_read_name(dir);
}

const Backlight = struct { dir: []u8, percent: u32 };

fn readBacklight(allocator: std.mem.Allocator) ?Backlight {
    const base = std.fmt.allocPrintSentinel(allocator, "{s}/class/backlight", .{sysfsRoot()}, 0) catch return null;
    defer allocator.free(base);
    const dir_z = glib.Dir.open(base, 0, null) orelse return null;
    defer dir_z.close();
    while (readDirName(dir_z)) |name| {
        const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ base, std.mem.span(name) }) catch return null;
        const cur_path = std.fmt.allocPrint(allocator, "{s}/brightness", .{path}) catch return null;
        defer allocator.free(cur_path);
        const max_path = std.fmt.allocPrint(allocator, "{s}/max_brightness", .{path}) catch return null;
        defer allocator.free(max_path);
        const cur = readSmall(allocator, cur_path) orelse {
            allocator.free(path);
            continue;
        };
        defer allocator.free(cur);
        const max = readSmall(allocator, max_path) orelse {
            allocator.free(path);
            continue;
        };
        defer allocator.free(max);
        const c = std.fmt.parseInt(u32, std.mem.trim(u8, cur, " \r\n"), 10) catch {
            allocator.free(path);
            continue;
        };
        const m = std.fmt.parseInt(u32, std.mem.trim(u8, max, " \r\n"), 10) catch {
            allocator.free(path);
            continue;
        };
        return .{ .dir = path, .percent = brightnessPercent(c, m) };
    }
    return null;
}

// ---- the bar icons and shared state ------------------------------------------------------

const BarIcons = struct {
    box: *gtk.Box,
    network: *gtk.Image,
    sound: *gtk.Image,
    battery: *gtk.Image,
    battery_text: *gtk.Label,
    airplane: *gtk.Image,
};

pub const Quick = struct {
    allocator: std.mem.Allocator,
    config: *const common.Config,
    guard: *proc.Guard(Quick) = undefined,
    enabled: [kinds.len]bool = @splat(true),
    bars: std.ArrayList(*BarIcons) = .empty,
    poll_source: c_uint = 0,
    /// Wake the network and sound checks the moment something changes.
    watches: [3]?*LineWatch = @splat(null),
    /// Power, radio switches and backlight, from the kernel; and clock jumps (waking from sleep).
    kernel: sysevents.Watch = .{},
    resumed: sysevents.Watch = .{},
    /// A second look at the radios, for services that follow the kernel late.
    radio_source: c_uint = 0,
    /// The open flyout, redrawn when an answer arrives.
    flyout: ?*Flyout = null,

    net: Net = .{},
    /// Whether `net` has been read yet; the first reading is not news.
    net_known: bool = false,
    /// A disconnect is announced only if it lasts (a Wi-Fi roam or a DHCP renewal drops the address briefly).
    offline_source: c_uint = 0,
    airplane: ?bool = null,
    volume: ?audio.State = null,
    battery: ?Battery = null,
    backend: ?audio.Backend = null,
    /// Steps the volume keys have asked for, waiting for the volume to be read.
    nudge_pending: i32 = 0,
    /// Partial pactl answer while its two commands are in flight.
    pactl_volume: ?u32 = null,
    /// Shows level changes made with the keyboard; null where there is no layer-shell.
    osd: ?*Osd = null,
    /// The notification daemon's controls, set by the panel after both exist.
    notes: ?NotesHooks = null,

    pub const NotesHooks = struct {
        ctx: ?*anyopaque,
        dnd: *const fn (?*anyopaque) bool,
        set_dnd: *const fn (?*anyopaque, bool) void,
        centre: *const fn (?*anyopaque) void,
    };

    pub fn create(allocator: std.mem.Allocator, config: *const common.Config) *Quick {
        const self = allocator.create(Quick) catch @panic("OOM");
        self.* = .{ .allocator = allocator, .config = config };
        self.guard = proc.Guard(Quick).create(self);
        self.reload();
        // Changes arrive as events (below). The poll, once a minute on a coarse timer
        // the CPU can batch with other wake-ups, is only for systems where one of
        // the sources of events is missing.
        self.poll_source = glib.timeoutAddSeconds(60, onPoll, self);
        if (proc.hasProgram("ip")) LineWatch.start("ip monitor link address", linewatch.anyLine, onNetChanged, self, &self.watches[0]);
        if (proc.hasProgram("pactl")) {
            LineWatch.start("pactl subscribe", linewatch.pactlLine, onSoundChanged, self, &self.watches[1]);
        } else if (proc.hasProgram("pw-mon")) {
            LineWatch.start("pw-mon", linewatch.pwMonLine, onSoundChanged, self, &self.watches[1]);
            // Its output is held back in a pipe without stdbuf.
            if (proc.hasProgram("pw-metadata") and proc.hasProgram("stdbuf"))
                LineWatch.start("stdbuf -oL pw-metadata -m", linewatch.pwMetadataLine, onSoundChanged, self, &self.watches[2]);
        }
        self.kernel.uevents(onKernel, self);
        self.resumed.clockSet(onResumed, self);
        return self;
    }

    pub fn destroy(self: *Quick) void {
        if (self.poll_source != 0) _ = glib.Source.remove(self.poll_source);
        if (self.offline_source != 0) _ = glib.Source.remove(self.offline_source);
        for (self.watches) |watch| if (watch) |w| w.stop();
        self.kernel.stop();
        self.resumed.stop();
        if (self.radio_source != 0) _ = glib.Source.remove(self.radio_source);
        self.guard.kill();
        for (self.bars.items) |bar| self.allocator.destroy(bar);
        self.bars.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn isEnabled(self: *const Quick, kind: Kind) bool {
        return self.enabled[@backingInt(kind)];
    }

    /// Reads `[panel] quick-settings` (default: all) and redraws the bars.
    pub fn reload(self: *Quick) void {
        self.enabled = @splat(false);
        const list = self.config.getStringList(self.allocator, "panel", "quick-settings") catch null;
        if (list) |names| {
            defer {
                for (names) |n| self.allocator.free(n);
                self.allocator.free(names);
            }
            for (names) |name| for (kinds) |k| {
                if (std.mem.eql(u8, std.mem.trim(u8, name, " "), kindName(k))) self.enabled[@backingInt(k)] = true;
            };
        } else self.enabled = @splat(true);
        self.poll();
        for (self.bars.items) |bar| self.updateBar(bar);
    }

    // ---- polling ------------------------------------------------------------------------

    fn onPoll(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Quick = @ptrCast(@alignCast(data.?));
        self.poll();
        return 1;
    }

    /// A link or address changed: look at the network only, at once.
    fn onNetChanged(data: ?*anyopaque) void {
        const self: *Quick = @ptrCast(@alignCast(data.?));
        self.pollNet();
    }

    /// Volume, mute or the output in use changed, here or in another program.
    fn onSoundChanged(data: ?*anyopaque) void {
        const self: *Quick = @ptrCast(@alignCast(data.?));
        if (self.isEnabled(.sound)) self.fetchSound();
    }

    fn onKernel(data: ?*anyopaque, kind: ?sysevents.Kind) void {
        const self: *Quick = @ptrCast(@alignCast(data.?));
        switch (kind orelse return) {
            // The charger or the battery's level.
            .power => {
                self.battery = if (self.isEnabled(.battery)) readBattery(self.allocator) else null;
                for (self.bars.items) |bar| self.updateBar(bar);
                if (self.flyout) |f| f.showLevels();
            },
            // A radio switched on or off, by a key or by another program.
            .radio => {
                self.readRadios();
                // bluetoothd and the network programs take a moment to catch up.
                if (self.radio_source == 0) self.radio_source = glib.timeoutAdd(1500, onRadiosSettled, self);
            },
            .backlight => if (self.flyout) |f| f.showBrightness(),
        }
    }

    fn readRadios(self: *Quick) void {
        self.pollNet();
        if (self.isEnabled(.airplane) and proc.hasProgram("rfkill")) {
            proc.run(Quick, self.guard, &.{ "rfkill", "list" }, onRfkill);
        }
        if (self.flyout) |f| f.showRadios();
    }

    fn onRadiosSettled(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Quick = @ptrCast(@alignCast(data.?));
        self.radio_source = 0;
        self.readRadios();
        return 0;
    }

    /// Anything may have changed while the machine slept.
    fn onResumed(data: ?*anyopaque, _: ?sysevents.Kind) void {
        const self: *Quick = @ptrCast(@alignCast(data.?));
        self.poll();
        if (self.flyout) |f| f.refresh();
    }

    fn pollNet(self: *Quick) void {
        if (self.isEnabled(.network) and proc.hasProgram("ip")) {
            proc.run(Quick, self.guard, &.{ "ip", "-br", "addr" }, onNet);
        }
    }

    pub fn poll(self: *Quick) void {
        self.battery = if (self.isEnabled(.battery)) readBattery(self.allocator) else null;
        self.pollNet();
        if (self.isEnabled(.airplane) and proc.hasProgram("rfkill")) {
            proc.run(Quick, self.guard, &.{ "rfkill", "list" }, onRfkill);
        }
        if (self.isEnabled(.sound)) self.fetchSound();
        for (self.bars.items) |bar| self.updateBar(bar);
    }

    fn onNet(self: *Quick, ok: bool, out: []const u8) void {
        if (ok) {
            const before = self.net;
            self.net = parseNet(out);
            if (self.net_known) self.announceNet(before, self.net);
            self.net_known = true;
        }
        for (self.bars.items) |bar| self.updateBar(bar);
    }

    /// How long the network must stay gone before that is announced. Wi-Fi drops for four or five seconds now and
    /// then (the supplicant goes disconnected, scanning, then back); announcing each one, and the return, was noise.
    const offline_grace_s = 20;

    /// Notifies when the computer gets onto a network or loses all of them. Moving
    /// from Wi-Fi to a cable (or back) is not news. Off with `[panel] network-notifications = false`.
    fn announceNet(self: *Quick, before: Net, now: Net) void {
        const was = before.wifi or before.wired;
        const is = now.wifi or now.wired;
        if (was == is) return;
        if (is) {
            // Back before the disconnect was announced: nothing happened.
            if (self.offline_source != 0) {
                _ = glib.Source.remove(self.offline_source);
                self.offline_source = 0;
                return;
            }
            if (!self.config.getBool("panel", "network-notifications", true)) return;
            common.notify.send(common.tr("Network connected"), if (now.wired) common.tr("Wired connection") else common.tr("Wi-Fi"), if (now.wired) "network-wired" else "network-wireless");
        } else if (self.offline_source == 0) {
            self.offline_source = glib.timeoutAddSeconds(offline_grace_s, onOfflineConfirmed, self);
        }
    }

    fn onOfflineConfirmed(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Quick = @ptrCast(@alignCast(data.?));
        self.offline_source = 0;
        if (self.net.wifi or self.net.wired) return 0;
        if (self.config.getBool("panel", "network-notifications", true))
            common.notify.send(common.tr("Network disconnected"), common.tr("No network connection"), "network-offline");
        return 0;
    }

    fn onRfkill(self: *Quick, ok: bool, out: []const u8) void {
        if (ok) self.airplane = parseRfkill(out);
        for (self.bars.items) |bar| self.updateBar(bar);
    }

    fn soundBackend() ?audio.Backend {
        if (proc.hasProgram("wpctl")) return .wpctl;
        if (proc.hasProgram("pactl")) return .pactl;
        return null;
    }

    fn setSink(self: *Quick, backend: audio.Backend, percent: u32, muted: ?bool) void {
        var arg_buf: [16]u8 = undefined;
        const arg = audio.volumeArg(&arg_buf, backend, percent);
        switch (backend) {
            .wpctl => common.appinfo.spawn(self.allocator, &.{ "wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", arg }),
            .pactl => common.appinfo.spawn(self.allocator, &.{ "pactl", "set-sink-volume", "@DEFAULT_SINK@", arg }),
        }
        if (muted) |m| {
            const flag: []const u8 = if (m) "1" else "0";
            switch (backend) {
                .wpctl => common.appinfo.spawn(self.allocator, &.{ "wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", flag }),
                .pactl => common.appinfo.spawn(self.allocator, &.{ "pactl", "set-sink-mute", "@DEFAULT_SINK@", flag }),
            }
        }
    }

    /// The volume keys: change the default output by `delta` percent points.
    /// The volume is read first: another program may have changed it since the
    /// last look, and stepping from an old value could make a quiet speaker
    /// loud.
    pub fn nudgeVolume(self: *Quick, delta: i32) void {
        self.backend = soundBackend() orelse return;
        const reading = self.nudge_pending != 0;
        self.nudge_pending +|= delta;
        if (!reading) self.fetchSound();
    }

    /// The volume has just been read (or could not be).
    fn takeNudge(self: *Quick, read: bool) void {
        const delta = self.nudge_pending;
        self.nudge_pending = 0;
        if (delta == 0 or !read) return;
        const backend = self.backend orelse return;
        const cur = self.volume orelse return;
        // Up to 100 %, or where it already is when it was set higher (boosted): the up key never lowers it.
        const now: i32 = @intCast(@min(cur.volume_percent, 1000));
        const next: u32 = @intCast(std.math.clamp(now +| delta, 0, @max(100, now)));
        // Raising the volume of a muted output unmutes it, as on other desktops.
        const unmute: ?bool = if (delta > 0 and cur.muted) false else null;
        self.setSink(backend, next, unmute);
        self.volume = .{ .volume_percent = next, .muted = if (unmute != null) false else cur.muted };
        for (self.bars.items) |bar| self.updateBar(bar);
        if (self.osd) |o| {
            var buf: [8]u8 = undefined;
            o.show(volumeIcon(self.volume.?), @as(f64, @floatFromInt(next)) / 100.0, std.fmt.bufPrint(&buf, "{d}%", .{next}) catch "");
        }
    }

    pub fn toggleMute(self: *Quick) void {
        const backend = soundBackend() orelse return;
        self.backend = backend;
        const cur = self.volume orelse audio.State{ .volume_percent = 50, .muted = false };
        const muted = !cur.muted;
        // Only the mute is toggled, by the sound server itself: the volume is not written back from a value
        // that may be old (or, before the first reading, made up), and the toggle cannot go the wrong way
        // when another program changed the mute meanwhile.
        switch (backend) {
            .wpctl => common.appinfo.spawn(self.allocator, &.{ "wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", "toggle" }),
            .pactl => common.appinfo.spawn(self.allocator, &.{ "pactl", "set-sink-mute", "@DEFAULT_SINK@", "toggle" }),
        }
        self.volume = .{ .volume_percent = cur.volume_percent, .muted = muted };
        for (self.bars.items) |bar| self.updateBar(bar);
        if (self.flyout) |f| f.showLevels();
        if (self.osd) |o| o.show(volumeIcon(self.volume.?), if (muted) 0 else @as(f64, @floatFromInt(cur.volume_percent)) / 100.0, if (muted) "Muted" else "On");
    }

    /// The brightness keys; does nothing on a machine with no backlight.
    pub fn nudgeBrightness(self: *Quick, delta: i32) void {
        const light = readBacklight(self.allocator) orelse return;
        defer self.allocator.free(light.dir);
        const next: u32 = @intCast(std.math.clamp(@as(i32, @intCast(light.percent)) + delta, 1, 100));
        if (!setBacklight(self.allocator, light.dir, next)) return;
        if (self.osd) |o| {
            var buf: [8]u8 = undefined;
            o.show("display-brightness-symbolic", @as(f64, @floatFromInt(next)) / 100.0, std.fmt.bufPrint(&buf, "{d}%", .{next}) catch "");
        }
    }

    pub fn fetchSound(self: *Quick) void {
        if (proc.hasProgram("wpctl")) {
            self.backend = .wpctl;
            proc.run(Quick, self.guard, &.{ "wpctl", "get-volume", "@DEFAULT_AUDIO_SINK@" }, onWpctl);
        } else if (proc.hasProgram("pactl")) {
            self.backend = .pactl;
            self.pactl_volume = null;
            proc.run(Quick, self.guard, &.{ "pactl", "get-sink-volume", "@DEFAULT_SINK@" }, onPactlVolume);
        }
    }

    fn onWpctl(self: *Quick, ok: bool, out: []const u8) void {
        const volume = if (ok) audio.parseWpctl(out) else null;
        // No answer (no sound device left): the old level is not shown as the current one.
        self.volume = volume;
        for (self.bars.items) |bar| self.updateBar(bar);
        self.takeNudge(volume != null);
        if (self.flyout) |f| f.showLevels();
    }

    fn onPactlVolume(self: *Quick, ok: bool, out: []const u8) void {
        if (!ok) return self.soundGone();
        self.pactl_volume = audio.parsePactlVolume(out);
        proc.run(Quick, self.guard, &.{ "pactl", "get-sink-mute", "@DEFAULT_SINK@" }, onPactlMute);
    }

    fn soundGone(self: *Quick) void {
        self.volume = null;
        for (self.bars.items) |bar| self.updateBar(bar);
        self.takeNudge(false);
        if (self.flyout) |f| f.showLevels();
    }

    fn onPactlMute(self: *Quick, ok: bool, out: []const u8) void {
        if (!ok) return self.takeNudge(false);
        if (self.pactl_volume) |v| self.volume = .{ .volume_percent = v, .muted = audio.parsePactlMute(out) orelse false };
        for (self.bars.items) |bar| self.updateBar(bar);
        self.takeNudge(self.pactl_volume != null);
        if (self.flyout) |f| f.showLevels();
    }

    // ---- the bar -------------------------------------------------------------------------

    /// Adds this bar's quick-settings button to `box`.
    pub fn addBox(self: *Quick, box: *gtk.Box) void {
        const icons = self.allocator.create(BarIcons) catch return;
        const holder = gtk.Box.new(.horizontal, 8);
        icons.* = .{
            .box = box,
            .network = gtk.Image.new(),
            .sound = gtk.Image.new(),
            .battery = gtk.Image.new(),
            .battery_text = gtk.Label.new(""),
            .airplane = gtk.Image.new(),
        };
        for ([_]*gtk.Image{ icons.airplane, icons.network, icons.sound, icons.battery }) |image| {
            image.setPixelSize(16);
            holder.append(image.as(gtk.Widget));
            // The battery level goes right beside its icon.
            if (image == icons.battery) {
                icons.battery_text.as(gtk.Widget).setVisible(0);
                icons.battery_text.as(gtk.Widget).addCssClass("dkde-battery-percent");
                holder.append(icons.battery_text.as(gtk.Widget));
            }
        }
        const button = gtk.Button.new();
        button.as(gtk.Widget).addCssClass("dkde-quick-button");
        button.setChild(holder.as(gtk.Widget));
        button.setHasFrame(0);
        _ = gtk.Button.signals.clicked.connect(button, *Quick, &onButton, self, .{});
        box.append(button.as(gtk.Widget));
        self.bars.append(self.allocator, icons) catch {};
        self.updateBar(icons);
    }

    pub fn removeBox(self: *Quick, box: *gtk.Box) void {
        for (self.bars.items, 0..) |bar, i| {
            if (bar.box == box) {
                self.allocator.destroy(bar);
                _ = self.bars.orderedRemove(i);
                return;
            }
        }
    }

    fn updateBar(self: *Quick, bar: *BarIcons) void {
        var buf: [48]u8 = undefined;

        // Network: wired wins over Wi-Fi in the icon; hidden when the widget is off.
        const net_on = self.isEnabled(.network) and proc.hasProgram("ip");
        bar.network.as(gtk.Widget).setVisible(@intFromBool(net_on));
        bar.network.setFromIconName(if (self.net.wired) "network-wired-symbolic" else if (self.net.wifi) "network-wireless-symbolic" else "network-offline-symbolic");

        const sound_on = self.isEnabled(.sound) and self.volume != null;
        bar.sound.as(gtk.Widget).setVisible(@intFromBool(sound_on));
        if (self.volume) |v| bar.sound.setFromIconName(@ptrCast(volumeIconZ(&buf, v)));

        const battery_on = self.isEnabled(.battery) and self.battery != null;
        bar.battery.as(gtk.Widget).setVisible(@intFromBool(battery_on));
        if (self.battery) |b| {
            const name = batteryIcon(buf[0..47], b);
            buf[name.len] = 0;
            bar.battery.setFromIconName(@ptrCast(buf[0..name.len :0]));
        }
        // Red when the charge runs low on the battery (the warning level).
        {
            const w = bar.battery.as(gtk.Widget);
            const low_at: i64 = blk: {
                const v = self.config.getInt("power", "low-battery", 15);
                break :blk if (v > 0) v else 15;
            };
            const red = battery_on and if (self.battery) |b| (!b.charging and b.percent <= low_at) else false;
            if (red) {
                w.addCssClass("dkde-battery-low");
                bar.battery_text.as(gtk.Widget).addCssClass("dkde-battery-low");
            } else {
                w.removeCssClass("dkde-battery-low");
                bar.battery_text.as(gtk.Widget).removeCssClass("dkde-battery-low");
            }
        }
        const percent_on = battery_on and self.config.getBool("panel", "battery-percent", false);
        bar.battery_text.as(gtk.Widget).setVisible(@intFromBool(percent_on));
        if (percent_on) {
            var text: [8]u8 = undefined;
            const shown = std.fmt.bufPrintSentinel(&text, "{d}%", .{self.battery.?.percent}, 0) catch "";
            bar.battery_text.setText(shown);
        }

        // Airplane mode only shows while it is on.
        const air_on = self.isEnabled(.airplane) and (self.airplane orelse false);
        bar.airplane.as(gtk.Widget).setVisible(@intFromBool(air_on));
        bar.airplane.setFromIconName("airplane-mode-symbolic");

        // With nothing to show there is no button at all.
        const any = net_on or sound_on or battery_on or air_on;
        if (bar.box.as(gtk.Widget).getFirstChild()) |button| button.setVisible(@intFromBool(any or self.anyFlyoutControl()));
    }

    fn volumeIconZ(buf: []u8, v: audio.State) [:0]const u8 {
        const name = volumeIcon(v);
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        return buf[0..name.len :0];
    }

    fn anyFlyoutControl(self: *const Quick) bool {
        for (kinds) |k| if (self.isEnabled(k)) return true;
        return false;
    }

    // ---- the flyout -------------------------------------------------------------------------

    fn onButton(button: *gtk.Button, self: *Quick) callconv(.c) void {
        Flyout.open(self, button.as(gtk.Widget));
    }

    /// Dev aid for screenshots: open the flyout of the first bar by itself.
    pub fn debugOpen(self: *Quick) void {
        const bar = if (self.bars.items.len > 0) self.bars.items[0] else return;
        if (bar.box.as(gtk.Widget).getFirstChild()) |button| Flyout.open(self, button);
    }
};

const Flyout = struct {
    quick: *Quick,
    guard: *proc.Guard(Flyout) = undefined,
    popover: *gtk.Popover,
    wifi: ?*gtk.ToggleButton = null,
    bluetooth: ?*gtk.ToggleButton = null,
    airplane: ?*gtk.ToggleButton = null,
    dnd: ?*gtk.ToggleButton = null,
    volume: ?*gtk.Scale = null,
    mute: ?*gtk.ToggleButton = null,
    brightness: ?*gtk.Scale = null,
    battery: *gtk.Label,
    status: *gtk.Label,
    syncing: bool = false,
    backlight_dir: ?[]u8 = null,
    volume_source: c_uint = 0,
    brightness_source: c_uint = 0,
    closing: bool = false,

    fn open(quick: *Quick, parent: *gtk.Widget) void {
        const a = quick.allocator;
        const self = a.create(Flyout) catch return;
        const popover = gtk.Popover.new();
        popover.as(gtk.Widget).addCssClass("dkde-quick-flyout");
        common.contextmenu.attach(popover, parent);
        // Held until `dispose`: a bar rebuilt while the flyout is open takes the popover off it.
        _ = popover.as(gobject.Object).ref();
        _ = gtk.Widget.signals.unrealize.connect(popover, *Flyout, &onGone, self, .{});
        self.* = .{ .quick = quick, .popover = popover, .battery = gtk.Label.new(""), .status = gtk.Label.new("") };
        self.guard = proc.Guard(Flyout).create(self);

        const box = gtk.Box.new(.vertical, 10);
        common.widgets.margins(box.as(gtk.Widget), 12);
        box.as(gtk.Widget).setSizeRequest(320, -1);
        popover.setChild(box.as(gtk.Widget));

        // Toggles in one row.
        const tiles = gtk.Box.new(.horizontal, 8);
        tiles.setHomogeneous(1);
        if (quick.isEnabled(.network) and proc.hasProgram("rfkill")) self.wifi = self.tile(tiles, "network-wireless-symbolic", common.tr("Wi-Fi"), onWifi);
        if (quick.isEnabled(.bluetooth) and proc.hasProgram("bluetoothctl")) self.bluetooth = self.tile(tiles, "bluetooth-symbolic", common.tr("Bluetooth"), onBluetooth);
        if (quick.isEnabled(.airplane) and proc.hasProgram("rfkill")) self.airplane = self.tile(tiles, "airplane-mode-symbolic", common.tr("Airplane mode"), onAirplane);
        if (quick.notes != null) self.dnd = self.tile(tiles, "notifications-disabled-symbolic", common.tr("Do Not Disturb"), onDnd);
        if (tiles.as(gtk.Widget).getFirstChild() != null) box.append(tiles.as(gtk.Widget));
        if (self.dnd) |b| self.setToggle(b, quick.notes.?.dnd(quick.notes.?.ctx));

        if (quick.isEnabled(.sound) and quick.volume != null) {
            const row = gtk.Box.new(.horizontal, 8);
            const mute = gtk.ToggleButton.new();
            mute.as(gtk.Button).setIconName("audio-volume-high-symbolic");
            mute.as(gtk.Button).setHasFrame(0);
            _ = gtk.ToggleButton.signals.toggled.connect(mute, *Flyout, &onMute, self, .{});
            const scale = gtk.Scale.newWithRange(.horizontal, 0, 100, 1);
            scale.as(gtk.Widget).setHexpand(1);
            _ = gtk.Range.signals.value_changed.connect(scale.as(gtk.Range), *Flyout, &onVolume, self, .{});
            row.append(mute.as(gtk.Widget));
            row.append(scale.as(gtk.Widget));
            box.append(row.as(gtk.Widget));
            self.mute = mute;
            self.volume = scale;
        }

        if (quick.isEnabled(.brightness)) {
            if (readBacklight(a)) |light| {
                self.backlight_dir = light.dir;
                const row = gtk.Box.new(.horizontal, 8);
                const icon = gtk.Image.newFromIconName("display-brightness-symbolic");
                const scale = gtk.Scale.newWithRange(.horizontal, 1, 100, 1);
                scale.as(gtk.Widget).setHexpand(1);
                scale.as(gtk.Range).setValue(@floatFromInt(light.percent));
                _ = gtk.Range.signals.value_changed.connect(scale.as(gtk.Range), *Flyout, &onBrightness, self, .{});
                row.append(icon.as(gtk.Widget));
                row.append(scale.as(gtk.Widget));
                box.append(row.as(gtk.Widget));
                self.brightness = scale;
            }
        }

        if (quick.isEnabled(.battery) and quick.battery != null) {
            self.battery.setXalign(0);
            box.append(self.battery.as(gtk.Widget));
        }
        self.status.setXalign(0);
        self.status.setWrap(1);
        self.status.as(gtk.Widget).addCssClass("dim-label");
        box.append(self.status.as(gtk.Widget));

        const foot = gtk.Box.new(.horizontal, 8);
        if (quick.notes != null) {
            const history = gtk.Button.newWithLabel(common.tr("Notifications"));
            _ = gtk.Button.signals.clicked.connect(history, *Flyout, &onHistory, self, .{});
            foot.append(history.as(gtk.Widget));
        }
        if (proc.hasProgram("dkde-osk")) {
            const keyboard = gtk.Button.newFromIconName("input-keyboard-symbolic");
            keyboard.as(gtk.Widget).setTooltipText(common.tr("On-screen keyboard"));
            _ = gtk.Button.signals.clicked.connect(keyboard, *Flyout, &onKeyboard, self, .{});
            foot.append(keyboard.as(gtk.Widget));
        }
        const more = gtk.Button.newWithLabel(common.tr("All settings"));
        more.as(gtk.Widget).setHexpand(1);
        more.as(gtk.Widget).setHalign(.end);
        _ = gtk.Button.signals.clicked.connect(more, *Flyout, &onMore, self, .{});
        foot.append(more.as(gtk.Widget));
        box.append(foot.as(gtk.Widget));

        _ = gtk.Popover.signals.closed.connect(popover, *Flyout, &onClosed, self, .{});
        quick.flyout = self;
        quick.poll();
        self.refresh();
        popover.popup();
    }

    fn tile(self: *Flyout, row: *gtk.Box, icon: [:0]const u8, label: [:0]const u8, comptime handler: fn (*gtk.ToggleButton, *Flyout) callconv(.c) void) *gtk.ToggleButton {
        const content = gtk.Box.new(.vertical, 4);
        content.append(gtk.Image.newFromIconName(icon).as(gtk.Widget));
        const text = gtk.Label.new(label);
        text.setWrap(1);
        text.setJustify(.center);
        content.append(text.as(gtk.Widget));
        const button = gtk.ToggleButton.new();
        button.as(gtk.Button).setChild(content.as(gtk.Widget));
        button.as(gtk.Widget).addCssClass("dkde-quick-tile");
        _ = gtk.ToggleButton.signals.toggled.connect(button, *Flyout, &handler, self, .{});
        row.append(button.as(gtk.Widget));
        return button;
    }

    /// The popover is thrown away when it closes; its state goes with it.
    fn onClosed(_: *gtk.Popover, self: *Flyout) callconv(.c) void {
        self.close();
    }

    /// The popover was taken off its bar, perhaps without ever being `closed`.
    fn onGone(_: *gtk.Popover, self: *Flyout) callconv(.c) void {
        self.close();
    }

    fn close(self: *Flyout) void {
        if (self.closing) return;
        self.closing = true;
        if (self.quick.flyout == self) self.quick.flyout = null;
        _ = glib.idleAdd(dispose, self);
    }

    fn dispose(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Flyout = @ptrCast(@alignCast(data.?));
        const a = self.quick.allocator;
        if (self.volume_source != 0) _ = glib.Source.remove(self.volume_source);
        if (self.brightness_source != 0) _ = glib.Source.remove(self.brightness_source);
        self.guard.kill();
        if (self.popover.as(gtk.Widget).getParent() != null) self.popover.as(gtk.Widget).unparent();
        self.popover.as(gobject.Object).unref();
        if (self.backlight_dir) |d| a.free(d);
        a.destroy(self);
        return 0;
    }

    // ---- state ------------------------------------------------------------------------------

    fn refresh(self: *Flyout) void {
        self.showRadios();
        self.showLevels();
        self.showBrightness();
    }

    /// Asks again for the toggles; the answers set them.
    fn showRadios(self: *Flyout) void {
        if (self.wifi) |b| {
            proc.run(Flyout, self.guard, &.{ "rfkill", "list", "wifi" }, onWifiState);
            b.as(gtk.Widget).setSensitive(1);
        }
        if (self.bluetooth != null) proc.run(Flyout, self.guard, &.{ "bluetoothctl", "show" }, onBluetoothState);
        if (self.airplane != null) proc.run(Flyout, self.guard, &.{ "rfkill", "list" }, onAirplaneState);
    }

    /// Volume, mute and battery as last read.
    fn showLevels(self: *Flyout) void {
        const was = self.syncing;
        self.syncing = true;
        defer self.syncing = was;
        const q = self.quick;
        // Not while a change of the user's own is waiting to be sent.
        if (self.volume) |scale| if (self.volume_source == 0) {
            if (q.volume) |v| {
                scale.as(gtk.Range).setValue(@floatFromInt(@min(v.volume_percent, 100)));
                self.mute.?.setActive(@intFromBool(v.muted));
                self.mute.?.as(gtk.Button).setIconName(@ptrCast(Quick.volumeIconZ(icon_storage[0..], v)));
            }
        };
        if (q.battery) |b| {
            var buf: [96]u8 = undefined;
            const text = std.fmt.bufPrintSentinel(&buf, "Battery {d}%{s}", .{ b.percent, if (b.charging) " \u{2014} charging" else "" }, 0) catch "";
            self.battery.setText(text);
        }
    }

    fn showBrightness(self: *Flyout) void {
        const scale = self.brightness orelse return;
        if (self.brightness_source != 0) return;
        const light = readBacklight(self.quick.allocator) orelse return;
        defer self.quick.allocator.free(light.dir);
        const was = self.syncing;
        self.syncing = true;
        defer self.syncing = was;
        scale.as(gtk.Range).setValue(@floatFromInt(light.percent));
    }

    var icon_storage: [48]u8 = undefined;
    fn onWifiState(self: *Flyout, ok: bool, out: []const u8) void {
        if (!ok) return;
        self.setToggle(self.wifi, !(parseRfkill(out) orelse true));
    }

    fn onBluetoothState(self: *Flyout, ok: bool, out: []const u8) void {
        const b = self.bluetooth orelse return;
        if (!ok) return b.as(gtk.Widget).setSensitive(0);
        self.setToggle(b, std.mem.indexOf(u8, out, "Powered: yes") != null);
    }

    fn onAirplaneState(self: *Flyout, ok: bool, out: []const u8) void {
        if (!ok) return;
        self.setToggle(self.airplane, parseRfkill(out) orelse false);
    }

    fn setToggle(self: *Flyout, button: ?*gtk.ToggleButton, on: bool) void {
        const b = button orelse return;
        self.syncing = true;
        b.setActive(@intFromBool(on));
        self.syncing = false;
    }

    // ---- actions ----------------------------------------------------------------------------------

    fn onWifi(button: *gtk.ToggleButton, self: *Flyout) callconv(.c) void {
        if (self.syncing) return;
        const on = button.as(gtk.ToggleButton).getActive() != 0;
        proc.run(Flyout, self.guard, &.{ "rfkill", if (on) "unblock" else "block", "wifi" }, onAfterChange);
        if (on) reconnectWifi(self.guard);
    }

    /// NetworkManager does not join a network by itself again after the user
    /// disconnected or the radio was off, so ask it to, once the radio is back.
    /// It picks the saved network in range; nothing happens if there is none.
    fn reconnectWifi(guard: *proc.Guard(Flyout)) void {
        if (!proc.hasProgram("nmcli")) return;
        proc.run(Flyout, guard, &.{ "sh", "-c", reconnect_script }, onReconnected);
    }

    fn onReconnected(self: *Flyout, _: bool, _: []const u8) void {
        self.quick.pollNet();
        self.refresh();
    }

    fn onBluetooth(button: *gtk.ToggleButton, self: *Flyout) callconv(.c) void {
        if (self.syncing) return;
        proc.run(Flyout, self.guard, &.{ "bluetoothctl", "power", if (button.getActive() != 0) "on" else "off" }, onAfterChange);
    }

    fn onAirplane(button: *gtk.ToggleButton, self: *Flyout) callconv(.c) void {
        if (self.syncing) return;
        proc.run(Flyout, self.guard, &.{ "rfkill", if (button.getActive() != 0) "block" else "unblock", "all" }, onAirplaneDone);
        if (button.getActive() == 0) reconnectWifi(self.guard);
    }

    fn onAirplaneDone(self: *Flyout, ok: bool, _: []const u8) void {
        if (!ok) {
            var buf: [500]u8 = undefined;
            self.status.setText(proc.explain(&buf, common.tr("Airplane mode could not be changed (it needs permission to use /dev/rfkill)")));
        }
        self.quick.poll();
        self.refresh();
    }

    fn onAfterChange(self: *Flyout, _: bool, _: []const u8) void {
        self.quick.poll();
        self.refresh();
    }

    fn onVolume(_: *gtk.Range, self: *Flyout) callconv(.c) void {
        if (self.syncing) return;
        if (self.volume_source == 0) self.volume_source = glib.timeoutAdd(120, applyVolume, self);
    }

    fn applyVolume(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Flyout = @ptrCast(@alignCast(data.?));
        self.volume_source = 0;
        const backend = self.quick.backend orelse return 0;
        const scale = self.volume orelse return 0;
        var arg_buf: [16]u8 = undefined;
        const arg = audio.volumeArg(&arg_buf, backend, @intFromFloat(@max(0, scale.as(gtk.Range).getValue())));
        switch (backend) {
            .wpctl => common.appinfo.spawn(self.quick.allocator, &.{ "wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", arg }),
            .pactl => common.appinfo.spawn(self.quick.allocator, &.{ "pactl", "set-sink-volume", "@DEFAULT_SINK@", arg }),
        }
        self.quick.volume = .{ .volume_percent = @intFromFloat(@max(0, scale.as(gtk.Range).getValue())), .muted = if (self.quick.volume) |v| v.muted else false };
        for (self.quick.bars.items) |bar| self.quick.updateBar(bar);
        return 0;
    }

    fn onMute(button: *gtk.ToggleButton, self: *Flyout) callconv(.c) void {
        if (self.syncing) return;
        const backend = self.quick.backend orelse return;
        const flag: []const u8 = if (button.getActive() != 0) "1" else "0";
        switch (backend) {
            .wpctl => common.appinfo.spawn(self.quick.allocator, &.{ "wpctl", "set-mute", "@DEFAULT_AUDIO_SINK@", flag }),
            .pactl => common.appinfo.spawn(self.quick.allocator, &.{ "pactl", "set-sink-mute", "@DEFAULT_SINK@", flag }),
        }
        if (self.quick.volume) |*v| v.muted = button.getActive() != 0;
        for (self.quick.bars.items) |bar| self.quick.updateBar(bar);
    }

    fn onBrightness(_: *gtk.Range, self: *Flyout) callconv(.c) void {
        if (self.syncing) return;
        if (self.brightness_source == 0) self.brightness_source = glib.timeoutAdd(120, applyBrightness, self);
    }

    fn applyBrightness(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Flyout = @ptrCast(@alignCast(data.?));
        self.brightness_source = 0;
        const scale = self.brightness orelse return 0;
        const percent: u32 = @intFromFloat(@max(1, scale.as(gtk.Range).getValue()));
        const dir = self.backlight_dir orelse return 0;
        if (!setBacklight(self.quick.allocator, dir, percent)) {
            self.status.setText(common.tr("Brightness needs brightnessctl, or permission to write the backlight."));
        }
        return 0;
    }

    fn onDnd(button: *gtk.ToggleButton, self: *Flyout) callconv(.c) void {
        if (self.syncing) return;
        const hooks = self.quick.notes orelse return;
        hooks.set_dnd(hooks.ctx, button.getActive() != 0);
    }

    fn onKeyboard(_: *gtk.Button, self: *Flyout) callconv(.c) void {
        self.popover.popdown();
        common.appinfo.spawn(self.quick.allocator, &.{ "dkde-osk", "toggle" });
    }

    fn onHistory(_: *gtk.Button, self: *Flyout) callconv(.c) void {
        const hooks = self.quick.notes orelse return;
        self.popover.popdown();
        hooks.centre(hooks.ctx);
    }

    fn onMore(_: *gtk.Button, self: *Flyout) callconv(.c) void {
        self.popover.popdown();
        common.appinfo.spawn(self.quick.allocator, &.{ "dkde-settings", "--page", "network" });
    }
};

/// Sets the backlight to `percent`: `brightnessctl` handles permissions (a udev
/// rule); plain sysfs only works when the user may write the file.
fn setBacklight(allocator: std.mem.Allocator, dir: []const u8, percent: u32) bool {
    var arg_buf: [16]u8 = undefined;
    if (proc.hasProgram("brightnessctl")) {
        const arg = std.fmt.bufPrint(&arg_buf, "{d}%", .{percent}) catch return false;
        common.appinfo.spawn(allocator, &.{ "brightnessctl", "set", arg });
        return true;
    }
    const max_path = std.fmt.allocPrint(allocator, "{s}/max_brightness", .{dir}) catch return false;
    defer allocator.free(max_path);
    const max_text = readSmall(allocator, max_path) orelse return false;
    defer allocator.free(max_text);
    const max = std.fmt.parseInt(u32, std.mem.trim(u8, max_text, " \r\n"), 10) catch return false;
    const path = std.fmt.allocPrintSentinel(allocator, "{s}/brightness", .{dir}, 0) catch return false;
    defer allocator.free(path);
    var text_buf: [16]u8 = undefined;
    const text = std.fmt.bufPrint(&text_buf, "{d}", .{@max(1, @as(u64, max) * percent / 100)}) catch return false;
    return writeFile(path, text);
}

extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern fn close(fd: c_int) c_int;

/// Writes `text` into an existing file in place (sysfs does not allow the
/// rename that `g_file_set_contents` uses).
fn writeFile(path: [*:0]const u8, text: []const u8) bool {
    const fd = open(path, 1); // O_WRONLY
    if (fd < 0) return false;
    defer _ = close(fd);
    return write(fd, text.ptr, text.len) == @as(isize, @intCast(text.len));
}
