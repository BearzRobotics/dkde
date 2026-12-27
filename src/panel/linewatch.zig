// SPDX-License-Identifier: GPL-2.0-or-later
//! Runs a program that reports changes as they happen (`ip monitor`, `pactl
//! subscribe`, `pw-mon`) and tells the panel the moment a line it cares about
//! arrives, so an indicator follows at once instead of at the next poll. The
//! slow poll stays as the fallback where the program is missing or stops.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");

const log = std.log.scoped(.linewatch);

/// A burst of events (a connection brings up a link, an address and a route) is one change.
const settle_ms = 400;
/// A runaway program must not turn into a busy loop here.
const max_matches_per_second = 50;
const max_lines_per_second = 20_000;

/// What a filter remembers between lines.
pub const State = struct { armed: bool = false };
/// Whether this line is a change worth acting on.
pub const Filter = *const fn (*State, []const u8) bool;

/// `ip monitor link address`: every line is a change.
pub fn anyLine(_: *State, _: []const u8) bool {
    return true;
}

/// `pactl subscribe`: outputs, the default output and sound cards. Not clients,
/// or the panel's own questions would wake it again.
pub fn pactlLine(_: *State, line: []const u8) bool {
    for ([_][]const u8{ " on sink #", " on server", " on card #" }) |what| {
        if (std.mem.indexOf(u8, line, what) != null) return true;
    }
    return false;
}

/// `pw-mon`: a "changed:" block about a device or a node. What it lists at the
/// start, and programs coming and going, are "added:" and "removed:".
pub fn pwMonLine(state: *State, line: []const u8) bool {
    if (line.len == 0) return false;
    if (line[0] != ' ' and line[0] != '\t' and line[0] != '*') {
        state.armed = std.mem.startsWith(u8, line, "changed:");
        return false;
    }
    if (!state.armed or std.mem.indexOf(u8, line, "type: PipeWire:Interface:") == null) return false;
    state.armed = false;
    return std.mem.indexOf(u8, line, "Interface:Node") != null or std.mem.indexOf(u8, line, "Interface:Device") != null;
}

/// `pw-metadata -m`: which output is the default one.
pub fn pwMetadataLine(_: *State, line: []const u8) bool {
    return std.mem.indexOf(u8, line, "key:'default.audio") != null;
}

pub const LineWatch = struct {
    sub: *gio.Subprocess,
    lines: *gio.DataInputStream,
    cancel: *gio.Cancellable,
    on_change: *const fn (?*anyopaque) void,
    ctx: ?*anyopaque,
    timer: c_uint = 0,
    /// Set by `stop`; the read still in flight then frees everything when it ends.
    dead: bool = false,
    window_start: i64 = 0, // microseconds, monotonic,
    window_lines: u32 = 0,
    window_matches: u32 = 0,
    filter: Filter,
    state: State = .{},
    /// The owner's pointer to this watch; cleared when the watch frees itself.
    slot: ?*?*LineWatch = null,

    /// `command` is a shell command that prints a line for each change.
    pub fn start(comptime command: []const u8, filter: Filter, on_change: *const fn (?*anyopaque) void, ctx: ?*anyopaque, slot: *?*LineWatch) void {
        slot.* = null;
        const a = std.heap.c_allocator;
        // The shell keeps the program running while our end of its input is open and
        // ends it when that closes, which also happens if the panel is killed.
        // The C locale, since the filters read English.
        const script: [:0]const u8 = "export LC_ALL=C; " ++ command ++ " 2>/dev/null & p=$!; cat >/dev/null; kill $p";
        var argv = [_:null]?[*:0]const u8{ "sh", "-c", script.ptr, null };
        var err: ?*glib.Error = null;
        const sub = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdout_pipe = true, .stdin_pipe = true, .stderr_silence = true }, &err) orelse {
            log.debug("a monitor did not start: {s}", .{if (err) |e| std.mem.span(e.f_message orelse "?") else "?"});
            if (err) |e| e.free();
            return;
        };
        const out = sub.getStdoutPipe() orelse {
            sub.as(gobject.Object).unref();
            return;
        };
        const self = a.create(LineWatch) catch {
            sub.as(gobject.Object).unref();
            return;
        };
        self.* = .{
            .sub = sub,
            .lines = gio.DataInputStream.new(out),
            .cancel = gio.Cancellable.new(),
            .on_change = on_change,
            .filter = filter,
            .ctx = ctx,
            .slot = slot,
        };
        slot.* = self;
        self.readNext();
    }

    /// Call once; the pointer is not used afterwards.
    pub fn stop(self: *LineWatch) void {
        self.dead = true;
        // The owner may be gone before the cancelled read ends and frees this.
        self.slot = null;
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.timer = 0;
        self.cancel.cancel();
    }

    fn readNext(self: *LineWatch) void {
        self.lines.readLineAsync(0, self.cancel, &onLine, self);
    }

    fn onLine(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *LineWatch = @ptrCast(@alignCast(data.?));
        _ = source;
        var err: ?*glib.Error = null;
        var len: usize = 0;
        const line = self.lines.readLineFinishUtf8(result, &len, &err);
        // A line that is not UTF-8 (a device name with odd bytes) is dropped; the watch goes on.
        const bad_line = if (err) |e| e.matches(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.invalid_data)) != 0 else false;
        if (err) |e| e.free();
        if (line == null and bad_line and !self.dead) return self.readNext();
        const matched = if (line) |l| self.filter(&self.state, std.mem.span(l)) else false;
        if (line) |l| glib.free(l);
        // End of output (the program stopped) or cancelled: no more events.
        if (self.dead or line == null) return self.finish();
        const now = glib.getMonotonicTime();
        if (now - self.window_start > 1_000_000) {
            self.window_start = now;
            self.window_lines = 0;
            self.window_matches = 0;
        }
        self.window_lines += 1;
        self.window_matches += @intFromBool(matched);
        if (self.window_lines > max_lines_per_second or self.window_matches > max_matches_per_second) {
            log.warn("a monitor is too noisy; stopped listening", .{});
            return self.finish();
        }
        if (matched and self.timer == 0) self.timer = glib.timeoutAdd(settle_ms, onSettled, self);
        self.readNext();
    }

    fn onSettled(data: ?*anyopaque) callconv(.c) c_int {
        const self: *LineWatch = @ptrCast(@alignCast(data.?));
        self.timer = 0;
        if (!self.dead) self.on_change(self.ctx);
        return 0;
    }

    fn finish(self: *LineWatch) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.timer = 0;
        if (self.slot) |slot| slot.* = null;
        // Letting go of the subprocess closes its input, which ends the shell and `ip monitor`.
        self.lines.as(gobject.Object).unref();
        self.cancel.as(gobject.Object).unref();
        self.sub.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(self);
    }
};

test "which lines are a change" {
    var s: State = .{};
    try std.testing.expect(pactlLine(&s, "Event 'change' on sink #53"));
    try std.testing.expect(pactlLine(&s, "Event 'change' on server #4294967295"));
    try std.testing.expect(!pactlLine(&s, "Event 'new' on client #90"));
    try std.testing.expect(!pactlLine(&s, "Event 'change' on sink-input #12"));
    const type_node = "\ttype: PipeWire:Interface:Node (version 3)";
    for ([_][]const u8{ "added:", "\tid: 34", type_node }) |l| try std.testing.expect(!pwMonLine(&s, l));
    for ([_][]const u8{ "changed:", "\tid: 34" }) |l| try std.testing.expect(!pwMonLine(&s, l));
    try std.testing.expect(pwMonLine(&s, type_node));
    for ([_][]const u8{ "changed:", "\ttype: PipeWire:Interface:Client (version 3)" }) |l| try std.testing.expect(!pwMonLine(&s, l));
    try std.testing.expect(pwMetadataLine(&s, "update: id:0 key:'default.audio.sink' value:'x'"));
}
