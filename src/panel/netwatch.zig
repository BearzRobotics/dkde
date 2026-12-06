// SPDX-License-Identifier: GPL-2.0-or-later
//! Tells the panel the moment a network link or address changes, so the network
//! icon follows a connection at once instead of at the next poll. It reads the
//! lines of `ip monitor link address`; what the lines say does not matter, only
//! that something changed. The slow poll stays as the fallback where `ip monitor`
//! is missing or stops.

const std = @import("std");
const gio = @import("gio2");
const glib = @import("glib2");
const gobject = @import("gobject2");

const log = std.log.scoped(.netwatch);

/// A burst of events (a connection brings up a link, an address and a route) is one change.
const settle_ms = 400;
/// A runaway program must not turn into a busy loop here.
const max_lines_per_second = 50;

pub const NetWatch = struct {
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

    pub fn start(on_change: *const fn (?*anyopaque) void, ctx: ?*anyopaque) ?*NetWatch {
        const a = std.heap.c_allocator;
        // The shell keeps `ip monitor` running while our end of its input is open and
        // ends it when that closes, which also happens if the panel is killed.
        var argv = [_:null]?[*:0]const u8{ "sh", "-c", "ip monitor link address 2>/dev/null & p=$!; cat >/dev/null; kill $p", null };
        var err: ?*glib.Error = null;
        const sub = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdout_pipe = true, .stdin_pipe = true, .stderr_silence = true }, &err) orelse {
            log.debug("ip monitor did not start: {s}", .{if (err) |e| std.mem.span(e.f_message orelse "?") else "?"});
            if (err) |e| e.free();
            return null;
        };
        const out = sub.getStdoutPipe() orelse {
            sub.as(gobject.Object).unref();
            return null;
        };
        const self = a.create(NetWatch) catch {
            sub.as(gobject.Object).unref();
            return null;
        };
        self.* = .{
            .sub = sub,
            .lines = gio.DataInputStream.new(out),
            .cancel = gio.Cancellable.new(),
            .on_change = on_change,
            .ctx = ctx,
        };
        self.readNext();
        return self;
    }

    /// Call once; the pointer is not used afterwards.
    pub fn stop(self: *NetWatch) void {
        self.dead = true;
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.timer = 0;
        self.cancel.cancel();
    }

    fn readNext(self: *NetWatch) void {
        self.lines.readLineAsync(0, self.cancel, &onLine, self);
    }

    fn onLine(source: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *NetWatch = @ptrCast(@alignCast(data.?));
        _ = source;
        var err: ?*glib.Error = null;
        var len: usize = 0;
        const line = self.lines.readLineFinishUtf8(result, &len, &err);
        if (err) |e| e.free();
        if (line) |l| glib.free(l);
        // End of output (the program stopped) or cancelled: no more events.
        if (self.dead or line == null) return self.finish();
        const now = glib.getMonotonicTime();
        if (now - self.window_start > 1_000_000) {
            self.window_start = now;
            self.window_lines = 0;
        }
        self.window_lines += 1;
        if (self.window_lines > max_lines_per_second) {
            log.warn("ip monitor is too noisy; stopped listening", .{});
            return self.finish();
        }
        if (self.timer == 0) self.timer = glib.timeoutAdd(settle_ms, onSettled, self);
        self.readNext();
    }

    fn onSettled(data: ?*anyopaque) callconv(.c) c_int {
        const self: *NetWatch = @ptrCast(@alignCast(data.?));
        self.timer = 0;
        if (!self.dead) self.on_change(self.ctx);
        return 0;
    }

    fn finish(self: *NetWatch) void {
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.timer = 0;
        // Letting go of the subprocess closes its input, which ends the shell and `ip monitor`.
        self.lines.as(gobject.Object).unref();
        self.cancel.as(gobject.Object).unref();
        self.sub.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(self);
    }
};
