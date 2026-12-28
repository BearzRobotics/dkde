// SPDX-License-Identifier: GPL-2.0-or-later
//! The sound overlay of `dkde-run --inline` (Shift+F8): drawn by dkde-stream onto the picture it sends to the
//! terminal, the way dkconsole draws its own key help over everything. It lists the outputs and inputs the
//! sound server (`wpctl`, PipeWire) knows, changes the volume, mutes, and picks the default device.
//! Nothing here touches Wayland or the terminal: `parseStatus`, `key` and `draw` work on plain data.

const std = @import("std");
const font = @import("font.zig");

const Timespec = extern struct { sec: i64, nsec: i64 };
extern fn clock_gettime(clock: c_int, spec: *Timespec) c_int;
extern fn usleep(us: c_uint) c_int;
extern fn pipe(fds: *[2]c_int) c_int;
extern fn fork() c_int;
extern fn dup2(old: c_int, new: c_int) c_int;
extern fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern fn _exit(code: c_int) noreturn;
extern fn close(fd: c_int) c_int;
extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn read(fd: c_int, buf: [*]u8, n: usize) isize;
extern fn kill(pid: c_int, sig: c_int) c_int;
extern fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
extern fn fcntl(fd: c_int, cmd: c_int, ...) c_int;

pub const max_nodes = 12;

pub const Node = struct {
    id: u32 = 0,
    name: [72]u8 = undefined,
    name_len: u8 = 0,
    default: bool = false,
    /// Percent, 0 when `wpctl` did not say.
    volume: u32 = 0,
    muted: bool = false,

    pub fn nameSlice(self: *const Node) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const List = struct {
    items: [max_nodes]Node = undefined,
    len: usize = 0,
    selected: usize = 0,

    fn add(self: *List, node: Node) void {
        if (self.len >= max_nodes) return;
        self.items[self.len] = node;
        self.len += 1;
    }

    pub fn current(self: *const List) ?*const Node {
        if (self.len == 0) return null;
        return &self.items[@min(self.selected, self.len - 1)];
    }
};

/// What `wpctl status` says about the sound devices. Reading it again keeps the choice the user made.
pub const Model = struct {
    outputs: List = .{},
    inputs: List = .{},
    /// False when the sound server could not be asked at all.
    ok: bool = false,
};

/// `wpctl status`: in its "Audio" block, the "Sinks:" and "Sources:" sections hold lines like
///
///     │  *   51. Built-in Audio Analog Stereo   [vol: 0.40]
///     │      52. HDMI                           [vol: 1.00 MUTED]
pub fn parseStatus(text: []const u8) Model {
    var model: Model = .{ .ok = true };
    var in_audio = false;
    var section: enum { none, sinks, sources } = .none;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > 0 and !std.ascii.isWhitespace(line[0])) {
            in_audio = std.mem.startsWith(u8, line, "Audio");
            section = .none;
            continue;
        }
        if (!in_audio) continue;
        if (std.mem.indexOf(u8, line, "\u{251c}\u{2500}") != null or std.mem.indexOf(u8, line, "\u{2514}\u{2500}") != null) {
            section = if (std.mem.indexOf(u8, line, "Sinks:") != null) .sinks else if (std.mem.indexOf(u8, line, "Sources:") != null) .sources else .none;
            continue;
        }
        if (section == .none) continue;
        const digit = for (line, 0..) |c, i| {
            if (std.ascii.isDigit(c)) break i;
        } else continue;
        var end = digit;
        while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
        if (end >= line.len or line[end] != '.') continue;
        const id = std.fmt.parseInt(u32, line[digit..end], 10) catch continue;
        var rest = std.mem.trim(u8, line[end + 1 ..], " \t\r");
        var node: Node = .{ .id = id, .default = std.mem.indexOfScalar(u8, line[0..digit], '*') != null };
        if (std.mem.indexOf(u8, rest, " [vol:")) |v| {
            const tail = rest[v + 6 ..];
            const bracket = std.mem.indexOfScalar(u8, tail, ']') orelse tail.len;
            var words = std.mem.tokenizeAny(u8, tail[0..bracket], " ");
            if (words.next()) |number| {
                if (std.fmt.parseFloat(f64, number)) |f| node.volume = @intFromFloat(@round(std.math.clamp(f, 0, 100) * 100)) else |_| {}
            }
            node.muted = std.mem.indexOf(u8, tail[0..bracket], "MUTED") != null;
            rest = std.mem.trim(u8, rest[0..v], " ");
        }
        const n = @min(rest.len, node.name.len);
        @memcpy(node.name[0..n], rest[0..n]);
        node.name_len = @intCast(n);
        switch (section) {
            .sinks => model.outputs.add(node),
            .sources => model.inputs.add(node),
            .none => {},
        }
    }
    return model;
}

pub const max_cameras = 8;

pub const Camera = struct {
    /// The number in /dev/videoN.
    number: u32 = 0,
    name: [64]u8 = undefined,
    name_len: u8 = 0,

    pub fn nameSlice(self: *const Camera) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// Lines "videoN|name", one per capture device (not the metadata nodes), as the shell snippet in
/// `Overlay.readCameras` prints them.
pub fn parseCameras(text: []const u8, out: *[max_cameras]Camera) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (n >= max_cameras) break;
        const bar = std.mem.indexOfScalar(u8, line, '|') orelse continue;
        if (!std.mem.startsWith(u8, line, "video")) continue;
        const number = std.fmt.parseInt(u32, line[5..bar], 10) catch continue;
        const name = std.mem.trim(u8, line[bar + 1 ..], " \t\r");
        var cam: Camera = .{ .number = number };
        const len = @min(name.len, cam.name.len);
        @memcpy(cam.name[0..len], name[0..len]);
        cam.name_len = @intCast(len);
        out[n] = cam;
        n += 1;
    }
    return n;
}

/// 0 to 100 from the loudest sample of 16-bit little-endian audio, on a scale of decibels so that quiet speech
/// still moves the bar: 0 at -60 dB, 100 at full scale.
pub fn levelOf(bytes: []const u8) u32 {
    var peak: u32 = 0;
    var i: usize = 0;
    while (i + 1 < bytes.len) : (i += 2) {
        const v: i32 = @as(i16, @bitCast(@as(u16, bytes[i]) | (@as(u16, bytes[i + 1]) << 8)));
        const a: u32 = @intCast(if (v < 0) -v else v);
        if (a > peak) peak = a;
    }
    if (peak == 0) return 0;
    const db = 20.0 * std.math.log10(@as(f32, @floatFromInt(peak)) / 32768.0);
    const pct = (db + 60.0) / 60.0 * 100.0;
    return @intFromFloat(@round(@min(100.0, @max(0.0, pct))));
}

fn nowMs() u64 {
    var spec: Timespec = undefined;
    _ = clock_gettime(1, &spec);
    return @as(u64, @intCast(spec.sec)) * 1000 + @as(u64, @intCast(spec.nsec)) / 1_000_000;
}

/// A program run without waiting for it (R6-APPS-010: a `wpctl` that hangs must not stop the picture). Its
/// output, when asked for, is collected as it arrives; `service` is called from the main loop, which sleeps in
/// `poll` for at most `poll_ms` while one runs.
pub const Child = struct {
    pid: c_int = -1,
    fd: c_int = -1,
    started_ms: u64 = 0,

    /// How long one may run before it is killed.
    pub const limit_ms = 3000;
    pub const poll_ms = 50;
    pub const State = enum { idle, running, done, failed };

    pub fn running(self: *const Child) bool {
        return self.pid >= 0;
    }

    /// Starts `argv` (looked up in PATH), its input and errors going nowhere; its output is kept when `capture`.
    pub fn spawn(self: *Child, argv: [*:null]const ?[*:0]const u8, capture: bool, now: u64) bool {
        if (self.pid >= 0) return false;
        var fds: [2]c_int = .{ -1, -1 };
        if (capture and pipe(&fds) != 0) return false;
        const pid = fork();
        if (pid < 0) {
            if (capture) {
                _ = close(fds[0]);
                _ = close(fds[1]);
            }
            return false;
        }
        if (pid == 0) {
            const null_fd = open("/dev/null", 2);
            if (capture) _ = dup2(fds[1], 1) else if (null_fd >= 0) _ = dup2(null_fd, 1);
            if (null_fd >= 0) {
                _ = dup2(null_fd, 0);
                _ = dup2(null_fd, 2);
            }
            // Nothing else of this process (the terminal, the compositor's socket) may stay open in the child.
            var fd: c_int = 3;
            while (fd < 256) : (fd += 1) _ = close(fd);
            _ = execvp(argv[0].?, argv);
            _exit(127);
        }
        if (capture) {
            _ = close(fds[1]);
            _ = fcntl(fds[0], 4, @as(c_int, 0o4000)); // F_SETFL, O_NONBLOCK
            self.fd = fds[0];
        }
        self.pid = pid;
        self.started_ms = now;
        return true;
    }

    /// Takes what the child has written so far into `out` (the rest is read and dropped).
    fn drain(self: *Child, out: []u8, len: *usize) void {
        if (self.fd < 0) return;
        var scratch: [1024]u8 = undefined;
        while (true) {
            const room = out.len - len.*;
            const n = if (room > 0) read(self.fd, out[len.*..].ptr, room) else read(self.fd, &scratch, scratch.len);
            if (n <= 0) break;
            if (room > 0) len.* += @intCast(n);
        }
    }

    fn end(self: *Child) void {
        if (self.fd >= 0) _ = close(self.fd);
        self.fd = -1;
        self.pid = -1;
    }

    /// Looks at the child without waiting: still running, finished well (`done`) or not (`failed`, also when
    /// it ran too long and was killed).
    pub fn service(self: *Child, now: u64, out: []u8, len: *usize) State {
        if (self.pid < 0) return .idle;
        self.drain(out, len);
        var status: c_int = 0;
        const r = waitpid(self.pid, &status, 1); // WNOHANG
        if (r == 0) {
            if (now -| self.started_ms <= limit_ms) return .running;
            _ = kill(self.pid, 9);
            _ = waitpid(self.pid, null, 0);
            self.end();
            return .failed;
        }
        self.drain(out, len);
        self.end();
        return if (r > 0 and status == 0) .done else .failed;
    }

    /// Stops it now.
    pub fn stop(self: *Child) void {
        if (self.pid < 0) return;
        _ = kill(self.pid, 9);
        _ = waitpid(self.pid, null, 0);
        self.end();
    }
};

pub const Focus = enum { output, input };

/// What a key asks for besides redrawing; `Overlay.perform` carries it out.
pub const Action = union(enum) {
    none,
    close,
    volume: struct { id: u32, up: bool },
    mute: u32,
    make_default: u32,
    /// L: start or stop showing the level of the chosen input.
    listen,
};

pub const Overlay = struct {
    open: bool = false,
    model: Model = .{},
    focus: Focus = .output,
    cameras: [max_cameras]Camera = undefined,
    camera_count: usize = 0,
    /// The level meter: the recorder's pid and the pipe it writes to, or -1; and the bar, 0 to 100.
    meter_pid: c_int = -1,
    meter_fd: c_int = -1,
    meter_id: u32 = 0,
    level: u32 = 0,
    /// `wpctl status` while it runs, and what it has said; the commands (volume, mute, default) in flight.
    status: Child = .{},
    /// The shell snippet that lists the cameras, while it runs, and what it has said.
    camera_job: Child = .{},
    camera_buf: [2048]u8 = undefined,
    camera_len: usize = 0,
    status_buf: [32768]u8 = undefined,
    status_len: usize = 0,
    commands: [4]Child = @splat(.{}),
    /// The sound devices changed (or were asked to): read them again when the status child is free.
    refresh_wanted: bool = false,

    fn list(self: *Overlay) *List {
        return if (self.focus == .output) &self.model.outputs else &self.model.inputs;
    }

    /// Evdev key codes: Esc 1, Return 28, Tab 15, M 50, Up 103, Left 105, Right 106, Down 108, F8 66.
    pub fn key(self: *Overlay, code: u32) Action {
        const l = self.list();
        switch (code) {
            1 => return .close,
            15 => {
                self.focus = if (self.focus == .output) .input else .output;
                self.stopMeter();
            },
            38 => if (self.focus == .input) return .listen,
            103 => if (l.selected > 0) {
                l.selected -= 1;
            },
            108 => if (l.selected + 1 < l.len) {
                l.selected += 1;
            },
            105, 106 => if (l.current()) |n| return .{ .volume = .{ .id = n.id, .up = code == 106 } },
            50 => if (l.current()) |n| return .{ .mute = n.id },
            28 => if (l.current()) |n| return .{ .make_default = n.id },
            else => {},
        }
        return .none;
    }

    /// Asks for the sound devices again; `service` takes the answer, keeping the selected rows where they still are.
    pub fn refresh(self: *Overlay) void {
        self.readCameras();
        self.refresh_wanted = true;
        self.startStatus(nowMs());
    }

    fn startStatus(self: *Overlay, now: u64) void {
        if (!self.refresh_wanted or self.status.running()) return;
        self.refresh_wanted = false;
        self.status_len = 0;
        const argv = [_:null]?[*:0]const u8{ "wpctl", "status", null };
        if (!self.status.spawn(&argv, true, now)) self.model.ok = false;
    }

    /// True while something runs, so the main loop should look again soon.
    pub fn busy(self: *const Overlay) bool {
        if (self.status.running() or self.camera_job.running() or self.refresh_wanted) return true;
        for (self.commands) |c| if (c.running()) return true;
        return false;
    }

    /// Collects what the sound programs have done. True when the model changed and the picture should be drawn again.
    pub fn service(self: *Overlay, now: u64) bool {
        var changed = false;
        var dump: [1]u8 = undefined;
        var none: usize = 0;
        for (&self.commands) |*c| switch (c.service(now, &dump, &none)) {
            .done, .failed => self.refresh_wanted = true,
            else => {},
        };
        switch (self.status.service(now, &self.status_buf, &self.status_len)) {
            .done => {
                if (self.status_len == 0) {
                    self.model.ok = false;
                } else {
                    const old_out = self.model.outputs.selected;
                    const old_in = self.model.inputs.selected;
                    self.model = parseStatus(self.status_buf[0..self.status_len]);
                    self.model.outputs.selected = @min(old_out, self.model.outputs.len -| 1);
                    self.model.inputs.selected = @min(old_in, self.model.inputs.len -| 1);
                }
                changed = true;
            },
            .failed => {
                self.model.ok = false;
                changed = true;
            },
            else => {},
        }
        switch (self.camera_job.service(now, &self.camera_buf, &self.camera_len)) {
            .done => {
                self.camera_count = parseCameras(self.camera_buf[0..self.camera_len], &self.cameras);
                changed = true;
            },
            .failed => {
                self.camera_count = 0;
                changed = true;
            },
            else => {},
        }
        // The devices are read again once the commands have ended.
        var commands_running = false;
        for (self.commands) |c| commands_running = commands_running or c.running();
        if (!commands_running) self.startStatus(now);
        return changed;
    }

    /// Starts listing the cameras: every /dev/video that can capture (index 0), by the name the kernel gives it.
    /// Run as a child, like `wpctl`: a camera whose sysfs file hangs must not stop the picture or the keys.
    pub fn readCameras(self: *Overlay) void {
        if (self.camera_job.running()) return;
        const script = "for d in /sys/class/video4linux/video*; do [ \"$(cat $d/index 2>/dev/null)\" = 0 ] && echo \"${d##*/}|$(cat $d/name 2>/dev/null)\"; done 2>/dev/null";
        const argv = [_:null]?[*:0]const u8{ "sh", "-c", script, null };
        self.camera_len = 0;
        if (!self.camera_job.spawn(&argv, true, nowMs())) self.camera_count = 0;
    }

    /// Starts recording the chosen input at 8 kHz, mono, only to read its loudness: nothing is kept.
    pub fn startMeter(self: *Overlay, id: u32) void {
        self.stopMeter();
        var fds: [2]c_int = undefined;
        if (pipe(&fds) != 0) return;
        const pid = fork();
        if (pid < 0) {
            _ = close(fds[0]);
            _ = close(fds[1]);
            return;
        }
        if (pid == 0) {
            _ = dup2(fds[1], 1);
            _ = close(fds[0]);
            _ = close(fds[1]);
            const null_fd = open("/dev/null", 2);
            if (null_fd >= 0) {
                _ = dup2(null_fd, 0);
                _ = dup2(null_fd, 2);
            }
            // Nothing else of this process (the terminal, the compositor's socket) may stay open in the recorder.
            var fd: c_int = 3;
            while (fd < 256) : (fd += 1) _ = close(fd);
            var target: [16:0]u8 = undefined;
            const t = std.fmt.bufPrintSentinel(&target, "{d}", .{id}, 0) catch _exit(127);
            const argv = [_:null]?[*:0]const u8{ "pw-cat", "-r", "-a", "--target", t.ptr, "--rate", "8000", "--channels", "1", "--format", "s16", "--latency", "100ms", "-" };
            _ = execvp("pw-cat", &argv);
            _exit(127);
        }
        _ = close(fds[1]);
        _ = fcntl(fds[0], 4, @as(c_int, 0o4000)); // F_SETFL, O_NONBLOCK
        self.meter_pid = pid;
        self.meter_fd = fds[0];
        self.meter_id = id;
        self.level = 0;
    }

    pub fn stopMeter(self: *Overlay) void {
        if (self.meter_pid > 0) {
            _ = kill(self.meter_pid, 15);
            _ = waitpid(self.meter_pid, null, 0);
        }
        if (self.meter_fd >= 0) _ = close(self.meter_fd);
        self.meter_pid = -1;
        self.meter_fd = -1;
        self.level = 0;
    }

    /// Reads what the recorder has written and moves the bar (it falls back a little at a time). True when the
    /// picture should be drawn again.
    pub fn pumpMeter(self: *Overlay) bool {
        if (self.meter_fd < 0) return false;
        var buf: [4096]u8 = undefined;
        var got: usize = 0;
        while (got < buf.len) {
            const n = read(self.meter_fd, buf[got..].ptr, buf.len - got);
            if (n <= 0) break;
            got += @intCast(n);
        }
        if (got == 0) return false;
        const now = levelOf(buf[0..got]);
        self.level = @max(now, self.level * 3 / 4);
        return true;
    }

    /// After the choice moved: a running meter follows the newly chosen input.
    pub fn syncMeter(self: *Overlay) void {
        if (self.meter_pid < 0) return;
        const cur = self.model.inputs.current() orelse return self.stopMeter();
        if (self.focus != .input) return self.stopMeter();
        if (cur.id != self.meter_id) self.startMeter(cur.id);
    }

    pub fn hide(self: *Overlay) void {
        self.open = false;
        self.stopMeter();
        self.status.stop();
        self.camera_job.stop();
        for (&self.commands) |*c| c.stop();
        self.refresh_wanted = false;
    }

    pub fn perform(self: *Overlay, action: Action) void {
        var id_text: [16:0]u8 = undefined;
        var level_text: [16:0]u8 = undefined;
        const argv: [6:null]?[*:0]const u8 = switch (action) {
            .none, .close => return,
            .listen => {
                if (self.meter_pid >= 0) {
                    self.stopMeter();
                } else if (self.model.inputs.current()) |n| {
                    self.startMeter(n.id);
                }
                return;
            },
            .volume => |v| blk: {
                const id = std.fmt.bufPrintSentinel(&id_text, "{d}", .{v.id}, 0) catch return;
                const step = std.fmt.bufPrintSentinel(&level_text, "5%{s}", .{if (v.up) "+" else "-"}, 0) catch return;
                break :blk .{ "wpctl", "set-volume", id.ptr, step.ptr, "-l", "1.5" };
            },
            .mute => |id| blk: {
                const text = std.fmt.bufPrintSentinel(&id_text, "{d}", .{id}, 0) catch return;
                break :blk .{ "wpctl", "set-mute", text.ptr, "toggle", null, null };
            },
            .make_default => |id| blk: {
                const text = std.fmt.bufPrintSentinel(&id_text, "{d}", .{id}, 0) catch return;
                break :blk .{ "wpctl", "set-default", text.ptr, null, null, null };
            },
        };
        // A key pressed while all four are busy is dropped: the command would only wait behind a hung one.
        for (&self.commands) |*c| {
            if (c.running()) continue;
            _ = c.spawn(&argv, false, nowMs());
            return;
        }
    }
};

// ---- drawing -----------------------------------------------------------------------------------------------

const panel_bg = [3]u8{ 24, 26, 32 };
const border = [3]u8{ 96, 140, 220 };
const text_color = [3]u8{ 232, 234, 240 };
const dim_color = [3]u8{ 150, 156, 170 };
const select_bg = [3]u8{ 52, 88, 160 };
const bar_fill = [3]u8{ 96, 170, 255 };
const bar_back = [3]u8{ 60, 64, 76 };

const cols = 88;

const Canvas = struct {
    px: [*]u8,
    w: usize,
    h: usize,

    fn blend(self: Canvas, x: usize, y: usize, rgb: [3]u8, alpha: u32) void {
        if (x >= self.w or y >= self.h) return;
        const at = (y * self.w + x) * 4;
        var i: usize = 0;
        while (i < 3) : (i += 1) {
            const old: u32 = self.px[at + i];
            self.px[at + i] = @intCast((@as(u32, rgb[i]) * alpha + old * (255 - alpha)) / 255);
        }
    }

    fn rect(self: Canvas, x: usize, y: usize, w: usize, h: usize, rgb: [3]u8, alpha: u32) void {
        var yy = y;
        while (yy < y + h) : (yy += 1) {
            var xx = x;
            while (xx < x + w) : (xx += 1) self.blend(xx, yy, rgb, alpha);
        }
    }

    fn glyph(self: Canvas, x: usize, y: usize, ch: u8, rgb: [3]u8, scale: usize) void {
        const c = if (ch >= font.first and ch < font.first + 95) ch else '?';
        const rows = font.glyphs[c - font.first];
        for (rows, 0..) |bits, row| {
            var col: usize = 0;
            while (col < font.width) : (col += 1) {
                if (bits & (@as(u8, 0x80) >> @intCast(col)) == 0) continue;
                self.rect(x + col * scale, y + row * scale, scale, scale, rgb, 255);
            }
        }
    }

    /// Writes `s` at character cell (cx, cy) of the panel, clipped to `max` characters.
    fn text(self: Canvas, px: usize, py: usize, scale: usize, cx: usize, cy: usize, s: []const u8, rgb: [3]u8, max: usize) void {
        var i: usize = 0;
        while (i < s.len and i < max) : (i += 1) {
            self.glyph(px + (cx + i) * font.width * scale, py + cy * font.height * scale, s[i], rgb, scale);
        }
    }
};

fn rowCount(ov: *const Overlay) usize {
    // Title, blank, "Output", its rows, blank, "Input", its rows, the meter line, blank, "Camera", its rows,
    // blank, the keys, the reminder.
    return 11 + @max(1, ov.model.outputs.len) + @max(1, ov.model.inputs.len) + @max(1, ov.camera_count);
}

const Rect = struct { x: usize, y: usize, w: usize, h: usize, scale: usize };

/// Where the panel is drawn on a picture of `w` x `h`, or null when it does not fit (then nothing is drawn).
pub fn panelRect(ov: *const Overlay, w: usize, h: usize) ?Rect {
    const scale: usize = if (h >= 1000) 2 else 1;
    const pad = 12 * scale;
    const pw = cols * font.width * scale + 2 * pad;
    const ph = rowCount(ov) * font.height * scale + 2 * pad;
    if (pw + 8 > w or ph + 8 > h) return null;
    return .{ .x = (w - pw) / 2, .y = (h - ph) / 2, .w = pw, .h = ph, .scale = scale };
}

/// Whether the panel can be drawn on a picture of `w` x `h`: when it cannot, it must not take the keys.
pub fn fits(ov: *const Overlay, w: usize, h: usize) bool {
    return panelRect(ov, w, h) != null;
}

/// Draws the overlay onto an RGBA picture of `w` x `h`.
pub fn draw(ov: *const Overlay, px: [*]u8, w: usize, h: usize) void {
    const r = panelRect(ov, w, h) orelse return;
    const scale = r.scale;
    const rows = rowCount(ov);
    const pad = 12 * scale;
    const pw = r.w;
    const ph = r.h;
    const px0 = r.x;
    const py0 = r.y;
    const cv: Canvas = .{ .px = px, .w = w, .h = h };
    cv.rect(px0, py0, pw, ph, panel_bg, 238);
    cv.rect(px0, py0, pw, scale, border, 255);
    cv.rect(px0, py0 + ph - scale, pw, scale, border, 255);
    cv.rect(px0, py0, scale, ph, border, 255);
    cv.rect(px0 + pw - scale, py0, scale, ph, border, 255);
    const ox = px0 + pad;
    const oy = py0 + pad;

    cv.text(ox, oy, scale, 0, 0, "Sound", text_color, cols);
    var row: usize = 2;
    if (!ov.model.ok and ov.status.running()) {
        cv.text(ox, oy, scale, 0, row, "Asking the sound server...", dim_color, cols);
        row += 2;
    } else if (!ov.model.ok) {
        cv.text(ox, oy, scale, 0, row, "No sound server answered (is wpctl installed and PipeWire running?)", dim_color, cols);
        row += 2;
    } else {
        row = drawList(cv, ox, oy, scale, row, "Output", &ov.model.outputs, ov.focus == .output);
        row = drawList(cv, ox, oy, scale, row + 1, "Input", &ov.model.inputs, ov.focus == .input);
        row = drawMeter(cv, ox, oy, scale, row, ov);
    }
    row += 1;
    cv.text(ox, oy, scale, 0, row, "Camera", dim_color, cols);
    row += 1;
    if (ov.camera_count == 0) {
        cv.text(ox, oy, scale, 2, row, "(none)", dim_color, cols);
        row += 1;
    } else {
        for (ov.cameras[0..ov.camera_count]) |*cam| {
            var line: [80]u8 = undefined;
            var name_buf: [64]u8 = undefined;
            const name = cam.nameSlice();
            var j: usize = 0;
            while (j < name.len and j < name_buf.len) : (j += 1) name_buf[j] = if (name[j] >= 32 and name[j] < 127) name[j] else '?';
            const text = std.fmt.bufPrint(&line, "/dev/video{d}  {s}", .{ cam.number, name_buf[0..j] }) catch "";
            cv.text(ox, oy, scale, 2, row, text, text_color, cols - 2);
            row += 1;
        }
    }
    cv.text(ox, oy, scale, 0, rows - 2, "Up/Down pick  Left/Right volume  M mute  Return default  Tab switch  L level  Esc close", dim_color, cols);
    cv.text(ox, oy, scale, 0, rows - 1, "Ctrl+Q leaves the program   Shift+F8 closes this panel   Pick a camera in the program", dim_color, cols);
}

/// The line under the inputs: the level of the chosen input while listening, otherwise how to start.
fn drawMeter(cv: Canvas, ox: usize, oy: usize, scale: usize, row: usize, ov: *const Overlay) usize {
    const cell_h = font.height * scale;
    const cell_w = font.width * scale;
    if (ov.meter_pid >= 0) {
        cv.text(ox, oy, scale, 2, row, "Level", text_color, 8);
        const bar_x = ox + 9 * cell_w;
        const bar_w = 40 * cell_w;
        const bar_y = oy + row * cell_h + cell_h / 4;
        cv.rect(bar_x, bar_y, bar_w, cell_h / 2, bar_back, 255);
        cv.rect(bar_x, bar_y, bar_w * @min(ov.level, 100) / 100, cell_h / 2, bar_fill, 255);
        cv.text(ox, oy, scale, 51, row, "LISTENING, nothing is saved", dim_color, 36);
    } else if (ov.focus == .input and ov.model.inputs.len > 0) {
        cv.text(ox, oy, scale, 2, row, "L shows the level of the chosen input (it listens while it is on)", dim_color, cols - 2);
    }
    return row + 1;
}

fn drawList(cv: Canvas, ox: usize, oy: usize, scale: usize, start: usize, title: []const u8, l: *const List, focused: bool) usize {
    const cell_h = font.height * scale;
    const cell_w = font.width * scale;
    cv.text(ox, oy, scale, 0, start, title, if (focused) bar_fill else dim_color, cols);
    var row = start + 1;
    if (l.len == 0) {
        cv.text(ox, oy, scale, 2, row, "(none)", dim_color, cols);
        return row + 1;
    }
    for (l.items[0..l.len], 0..) |*n, i| {
        const chosen = focused and i == @min(l.selected, l.len - 1);
        if (chosen) cv.rect(ox - 4 * scale, oy + row * cell_h, cols * cell_w + 8 * scale, cell_h, select_bg, 255);
        var name_buf: [48]u8 = undefined;
        const name = n.nameSlice();
        var j: usize = 0;
        while (j < name.len and j < name_buf.len) : (j += 1) name_buf[j] = if (name[j] >= 32 and name[j] < 127) name[j] else '?';
        cv.text(ox, oy, scale, 0, row, if (n.default) "*" else " ", text_color, 1);
        cv.text(ox, oy, scale, 2, row, name_buf[0..j], text_color, 45);
        // Volume bar, 12 cells wide at column 48.
        const bar_x = ox + 48 * cell_w;
        const bar_w = 12 * cell_w;
        const bar_y = oy + row * cell_h + cell_h / 4;
        cv.rect(bar_x, bar_y, bar_w, cell_h / 2, bar_back, 255);
        const filled = @min(bar_w, bar_w * @min(n.volume, 100) / 100);
        if (!n.muted) cv.rect(bar_x, bar_y, filled, cell_h / 2, bar_fill, 255);
        var pct: [8]u8 = undefined;
        const pct_text = std.fmt.bufPrint(&pct, "{d}%", .{n.volume}) catch "";
        cv.text(ox, oy, scale, 61, row, pct_text, text_color, 6);
        if (n.muted) cv.text(ox, oy, scale, 68, row, "MUTED", text_color, 6);
        row += 1;
    }
    return row;
}

test "wpctl status gives outputs and inputs with volume, mute and the default" {
    const text =
        \\PipeWire 'pipewire-0' [1.6.2, dakota@beavercreek, cookie:1955607108]
        \\ └─ Clients:
        \\        33. WirePlumber                         [1.6.2, dakota@beavercreek, pid:4562]
        \\
        \\Audio
        \\ ├─ Devices:
        \\ │      71. Radeon High Definition Audio Controller [alsa]
        \\ │
        \\ ├─ Sinks:
        \\ │  *   85. Navi 31 HDMI/DP Audio Digital Stereo (HDMI 4) [vol: 1.00]
        \\ │      86. Built-in Audio Analog Stereo   [vol: 0.40 MUTED]
        \\ │
        \\ ├─ Sources:
        \\ │  *   90. HD Pro Webcam C920 Analog Stereo [vol: 0.75]
        \\ │
        \\ ├─ Filters:
        \\
        \\Video
        \\ ├─ Devices:
        \\ │      81. dkconsole                           [v4l2]
        \\ ├─ Sinks:
        \\ │      99. Not audio
    ;
    const m = parseStatus(text);
    try std.testing.expect(m.ok);
    try std.testing.expectEqual(@as(usize, 2), m.outputs.len);
    try std.testing.expectEqual(@as(u32, 85), m.outputs.items[0].id);
    try std.testing.expect(m.outputs.items[0].default);
    try std.testing.expectEqual(@as(u32, 100), m.outputs.items[0].volume);
    try std.testing.expectEqualStrings("Navi 31 HDMI/DP Audio Digital Stereo (HDMI 4)", m.outputs.items[0].nameSlice());
    try std.testing.expect(m.outputs.items[1].muted);
    try std.testing.expectEqual(@as(u32, 40), m.outputs.items[1].volume);
    try std.testing.expectEqual(@as(usize, 1), m.inputs.len);
    try std.testing.expectEqualStrings("HD Pro Webcam C920 Analog Stereo", m.inputs.items[0].nameSlice());
}

test "keys move the choice, ask for volume, mute and default, and close" {
    var ov: Overlay = .{ .open = true };
    ov.model = parseStatus(
        \\Audio
        \\ ├─ Sinks:
        \\ │  *   85. A [vol: 1.00]
        \\ │      86. B [vol: 0.40]
        \\ ├─ Sources:
        \\ │      90. Mic [vol: 0.75]
    );
    try std.testing.expectEqual(Action.none, ov.key(108)); // Down
    try std.testing.expectEqual(@as(usize, 1), ov.model.outputs.selected);
    try std.testing.expectEqual(Action.none, ov.key(108)); // no row below
    try std.testing.expectEqual(@as(usize, 1), ov.model.outputs.selected);
    const up = ov.key(106);
    try std.testing.expectEqual(@as(u32, 86), up.volume.id);
    try std.testing.expect(up.volume.up);
    try std.testing.expectEqual(@as(u32, 86), ov.key(50).mute);
    try std.testing.expectEqual(@as(u32, 86), ov.key(28).make_default);
    _ = ov.key(15); // Tab
    try std.testing.expectEqual(Focus.input, ov.focus);
    try std.testing.expectEqual(@as(u32, 90), ov.key(28).make_default);
    try std.testing.expectEqual(Action.close, ov.key(1));
}

/// Every byte outside the panel is still 0, and the panel itself was drawn on.
fn expectOnlyInside(ov: *const Overlay, buf: []const u8, w: usize, h: usize) !void {
    const r = panelRect(ov, w, h).?;
    var inside = false;
    for (0..h) |y| for (0..w) |x| {
        const px = buf[(y * w + x) * 4 ..][0..4];
        if (x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h) {
            for (px) |b| inside = inside or b != 0;
        } else try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, px);
    };
    try std.testing.expect(inside);
}

test "a panel that does not fit is not opened, and one that fits is" {
    const ov: Overlay = .{};
    try std.testing.expect(!fits(&ov, 400, 300));
    try std.testing.expect(fits(&ov, 1360, 742));
}

test "drawing puts pixels inside the panel and nothing outside it" {
    var ov: Overlay = .{ .open = true };
    ov.model = parseStatus("Audio\n ├─ Sinks:\n │  *   85. A [vol: 1.00]\n ├─ Sources:\n");
    const w = 800;
    const h = 500;
    const buf = try std.testing.allocator.alloc(u8, w * h * 4);
    defer std.testing.allocator.free(buf);
    @memset(buf, 0);
    draw(&ov, buf.ptr, w, h);
    try expectOnlyInside(&ov, buf, w, h);
}

test "cameras come from the sysfs lines, and only the capture ones are listed" {
    var cams: [max_cameras]Camera = undefined;
    const n = parseCameras("video0|dkconsole-1\nvideo2|HD Pro Webcam C920\nnot a line\nvideoX|bad\n", &cams);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(u32, 2), cams[1].number);
    try std.testing.expectEqualStrings("HD Pro Webcam C920", cams[1].nameSlice());
}

test "the level is silent at zero, full at full scale, and moves for quiet sound" {
    try std.testing.expectEqual(@as(u32, 0), levelOf(&[_]u8{ 0, 0, 0, 0 }));
    try std.testing.expectEqual(@as(u32, 100), levelOf(&[_]u8{ 0xff, 0x7f }));
    const quiet = levelOf(&[_]u8{ 0x00, 0x04 }); // 1024, about -30 dB
    try std.testing.expect(quiet > 40 and quiet < 60);
    try std.testing.expectEqual(@as(u32, 100), levelOf(&[_]u8{ 0x00, 0x80 })); // -32768
}

test "L asks for the level only while an input is chosen" {
    var ov: Overlay = .{ .open = true };
    ov.model = parseStatus("Audio\n ├─ Sinks:\n │  *   85. A [vol: 1.00]\n ├─ Sources:\n │      90. Mic [vol: 0.75]\n");
    try std.testing.expectEqual(Action.none, ov.key(38)); // the outputs have the choice
    _ = ov.key(15);
    try std.testing.expectEqual(Action.listen, ov.key(38));
}

test "drawing with cameras and the meter on stays inside the panel" {
    var ov: Overlay = .{ .open = true, .focus = .input, .meter_pid = 1, .level = 60 };
    ov.model = parseStatus("Audio\n ├─ Sinks:\n │  *   85. A [vol: 1.00]\n ├─ Sources:\n │  *   90. Mic [vol: 0.75]\n");
    ov.camera_count = parseCameras("video0|HD Pro Webcam C920\nvideo2|dkconsole-1\n", &ov.cameras);
    const w = 1360;
    const h = 742;
    const buf = try std.testing.allocator.alloc(u8, w * h * 4);
    defer std.testing.allocator.free(buf);
    @memset(buf, 0);
    draw(&ov, buf.ptr, w, h);
    try expectOnlyInside(&ov, buf, w, h);
    ov.meter_pid = -1; // not a real process: nothing to stop
}

test "a program that hangs is cut off and one that answers is read, without waiting" {
    var out: [64]u8 = undefined;
    var len: usize = 0;
    var quick: Child = .{};
    const echo = [_:null]?[*:0]const u8{ "sh", "-c", "echo hello", null };
    try std.testing.expect(quick.spawn(&echo, true, 0));
    var state: Child.State = .running;
    var tries: usize = 0;
    while (state == .running and tries < 400) : (tries += 1) {
        state = quick.service(0, &out, &len);
        if (state == .running) _ = usleep(5000);
    }
    try std.testing.expectEqual(Child.State.done, state);
    try std.testing.expectEqualStrings("hello\n", out[0..len]);

    // A hung one: still running before the limit, killed after it, and `service` returns at once each time.
    var hung: Child = .{};
    const sleeper = [_:null]?[*:0]const u8{ "sleep", "30", null };
    try std.testing.expect(hung.spawn(&sleeper, true, 1000));
    len = 0;
    try std.testing.expectEqual(Child.State.running, hung.service(1000 + Child.limit_ms, &out, &len));
    try std.testing.expectEqual(Child.State.failed, hung.service(1000 + Child.limit_ms + 1, &out, &len));
    try std.testing.expect(!hung.running());

    // One that is not there fails.
    var missing: Child = .{};
    const nothing = [_:null]?[*:0]const u8{ "dkde-no-such-program", null };
    try std.testing.expect(missing.spawn(&nothing, false, 0));
    state = .running;
    tries = 0;
    while (state == .running and tries < 400) : (tries += 1) {
        state = missing.service(0, &out, &len);
        if (state == .running) _ = usleep(5000);
    }
    try std.testing.expectEqual(Child.State.failed, state);
}
