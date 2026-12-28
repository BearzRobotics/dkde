// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-stream: shows a Wayland output inside a terminal that draws kitty
//! graphics, and turns the terminal's keys and mouse into input for it. It is
//! the second half of `dkde-run --inline`: dkde-compositor runs headless with
//! the program in it, and this program, a client of that compositor, copies
//! each new frame (wlr-screencopy) into a shared-memory segment, tells the
//! terminal to show it (`ESC _ G ... t=s`, which dkconsole 0.7.0-rc5 and kitty
//! accept), and sends what is typed back through the virtual keyboard and
//! pointer. It needs a US keyboard layout in the compositor for now.
//!
//!     dkde-stream [--fps N] [--stats]       stream until the compositor goes
//!     dkde-stream --measure                 print the terminal's picture area, WIDTHxHEIGHT
//!
//! Ctrl+Q (with or without Shift or Alt) leaves, whatever the program is doing. Shift+F8 opens the sound overlay.
//! DKDE_STREAM_KEYLOG=FILE appends what the terminal sent, in hex, for finding out why a key does nothing.

const std = @import("std");
const cli = @import("cli");
const wayland = @import("wayland");
const core = @import("core");
const input = @import("input.zig");
const sound = @import("overlay.zig");

pub const std_options: std.Options = .{ .logFn = core.log.logFn, .log_level = .debug };

const wl = wayland.client.wl;
const zwlr = wayland.client.zwlr;
const zwp = wayland.client.zwp;
const log = std.log.scoped(.stream);

const Pollfd = extern struct { fd: c_int, events: c_short, revents: c_short };
const Winsize = extern struct { row: u16, col: u16, xpixel: u16, ypixel: u16 };
const Timespec = extern struct { sec: i64, nsec: i64 };
extern fn poll(fds: [*]Pollfd, n: c_ulong, timeout: c_int) c_int;
extern fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern fn close(fd: c_int) c_int;
extern fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern fn memfd_create(name: [*:0]const u8, flags: c_uint) c_int;
extern fn shm_open(name: [*:0]const u8, flags: c_int, mode: c_uint) c_int;
extern fn shm_unlink(name: [*:0]const u8) c_int;
extern fn ftruncate(fd: c_int, length: c_long) c_int;
extern fn mmap(addr: ?*anyopaque, length: usize, prot: c_int, flags: c_int, fd: c_int, offset: c_long) ?*anyopaque;
extern fn munmap(addr: *anyopaque, length: usize) c_int;
extern fn clock_gettime(clock: c_int, spec: *Timespec) c_int;
extern fn getpid() c_int;
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern fn signal(sig: c_int, handler: *const fn (c_int) callconv(.c) void) ?*anyopaque;
extern fn tcgetattr(fd: c_int, t: *Termios) c_int;
extern fn tcsetattr(fd: c_int, action: c_int, t: *const Termios) c_int;
extern fn cfmakeraw(t: *Termios) void;

// glibc's and musl's struct termios differ in size; this is larger than both.
const Termios = extern struct { bytes: [128]u8 align(8) = undefined };

const TIOCGWINSZ = 0x5413;
const O_RDWR = 2;
const O_CREAT = 0o100;
const O_EXCL = 0o200;
const POLLIN = 1;
const PROT_RW = 3;
const MAP_SHARED = 1;

var resized: bool = false;
fn onResize(_: c_int) callconv(.c) void {
    resized = true;
}

var quit_signal: bool = false;
fn onSignal(_: c_int) callconv(.c) void {
    quit_signal = true;
}

fn nowMs() u64 {
    var spec: Timespec = undefined;
    _ = clock_gettime(1, &spec);
    return @as(u64, @intCast(spec.sec)) * 1000 + @as(u64, @intCast(spec.nsec)) / 1_000_000;
}

/// What `fail` puts back when it ends the program after the terminal was taken over (raw, the picture screen,
/// the mouse reports): the shell must not be left in them.
var screen_taken: bool = false;
var saved_termios: Termios = .{};
var have_saved: bool = false;
var saved_tty: c_int = -1;
/// The running stream, so that `fail` can remove the shared-memory pictures the terminal may not have taken
/// (they are memory, and stay until reboot).
var current: ?*Stream = null;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    if (current) |s| s.forgetAll();
    if (screen_taken) {
        screen_taken = false;
        _ = write(saved_tty, Stream.leave.ptr, Stream.leave.len);
    }
    if (have_saved) _ = tcsetattr(saved_tty, 2, &saved_termios);
    std.debug.print("dkde-stream: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

const keymap_text =
    "xkb_keymap {\n" ++
    "  xkb_keycodes { include \"evdev+aliases(qwerty)\" };\n" ++
    "  xkb_types { include \"complete\" };\n" ++
    "  xkb_compat { include \"complete\" };\n" ++
    "  xkb_symbols { include \"pc+us+inet(evdev)\" };\n" ++
    "};\n\x00";

const Stream = struct {
    tty: c_int,
    cols: u32 = 80,
    rows: u32 = 24,
    /// The picture area in pixels, as the terminal reported it; 0 when it did not.
    area_w: u32 = 0,
    area_h: u32 = 0,
    min_interval_ms: u64 = 33,
    stats: bool = false,

    display: *wl.Display,
    shm: ?*wl.Shm = null,
    screencopy: ?*zwlr.ScreencopyManagerV1 = null,
    screencopy_version: u32 = 1,
    pointers: ?*zwlr.VirtualPointerManagerV1 = null,
    keyboards: ?*zwp.VirtualKeyboardManagerV1 = null,
    seat: ?*wl.Seat = null,
    output: ?*wl.Output = null,
    pointer: ?*zwlr.VirtualPointerV1 = null,
    keyboard: ?*zwp.VirtualKeyboardV1 = null,

    // The frame being captured and the buffer it goes into, kept between frames.
    frame: ?*zwlr.ScreencopyFrameV1 = null,
    buf_format: wl.Shm.Format = .argb8888,
    buf_w: u32 = 0,
    buf_h: u32 = 0,
    buf_stride: u32 = 0,
    y_invert: bool = false,
    pool_fd: c_int = -1,
    map: ?[*]u8 = null,
    map_len: usize = 0,
    /// Width, height, stride and format of `buffer`.
    buffer_shape: [4]u32 = @splat(0),
    buffer: ?*wl.Buffer = null,
    next_request_at: u64 = 0,
    wait_request: bool = false,

    shm_counter: u32 = 0,
    /// Names of the last segments sent. A terminal that frees a segment as it reads it leaves nothing to do, but
    /// one that ignores the picture (another console is shown, the screen is blanked) would let them pile up in
    /// memory, so the oldest are deleted as new ones go out and all at the end. Deleting twice is harmless.
    sent: [8][64:0]u8 = @splat(@splat(0)),
    sent_next: usize = 0,
    frames: u64 = 0,
    /// When a picture was last sent. A still screen sends none, so a slow refresh covers a terminal that dropped it.
    last_shown_at: u64 = 0,
    started_at: u64 = 0,
    convert_us: u64 = 0,
    send_us: u64 = 0,
    last_mods: input.Mods = .{},
    /// Keys sent down and not yet up, with when the terminal last mentioned them. A terminal that loses a key's
    /// release (dkconsole did, for digits) would leave it down for good; see `releaseStale`.
    down: [16]struct { code: u32 = 0, at: u64 = 0 } = @splat(.{}),
    quit: bool = false,
    parser: input.Parser = .{},
    pending_escape_since: u64 = 0,
    keylog: c_int = -1,
    /// The sound overlay (Shift+F8), drawn onto the picture before it is sent.
    overlay: sound.Overlay = .{},

    fn registryEvent(registry: *wl.Registry, event: wl.Registry.Event, self: *Stream) void {
        switch (event) {
            .global => |g| {
                const name = std.mem.span(g.interface);
                if (std.mem.eql(u8, name, std.mem.span(wl.Shm.interface.name))) {
                    self.shm = registry.bind(g.name, wl.Shm, 1) catch null;
                } else if (std.mem.eql(u8, name, std.mem.span(zwlr.ScreencopyManagerV1.interface.name))) {
                    self.screencopy = registry.bind(g.name, zwlr.ScreencopyManagerV1, @min(g.version, 3)) catch null;
                    self.screencopy_version = @min(g.version, 3);
                } else if (std.mem.eql(u8, name, std.mem.span(zwlr.VirtualPointerManagerV1.interface.name))) {
                    self.pointers = registry.bind(g.name, zwlr.VirtualPointerManagerV1, @min(g.version, 2)) catch null;
                } else if (std.mem.eql(u8, name, std.mem.span(zwp.VirtualKeyboardManagerV1.interface.name))) {
                    self.keyboards = registry.bind(g.name, zwp.VirtualKeyboardManagerV1, 1) catch null;
                } else if (std.mem.eql(u8, name, std.mem.span(wl.Seat.interface.name))) {
                    if (self.seat == null) self.seat = registry.bind(g.name, wl.Seat, 1) catch null;
                } else if (std.mem.eql(u8, name, std.mem.span(wl.Output.interface.name))) {
                    if (self.output == null) self.output = registry.bind(g.name, wl.Output, 1) catch null;
                }
            },
            .global_remove => {},
        }
    }

    // ---- the terminal -----------------------------------------------------------------------

    fn emit(self: *Stream, bytes: []const u8) void {
        var sent: usize = 0;
        while (sent < bytes.len) {
            const n = write(self.tty, bytes.ptr + sent, bytes.len - sent);
            if (n <= 0) {
                self.quit = true;
                return;
            }
            sent += @intCast(n);
        }
    }

    fn measure(self: *Stream) void {
        var ws: Winsize = undefined;
        if (ioctl(self.tty, TIOCGWINSZ, &ws) == 0 and ws.col > 0 and ws.row > 0) {
            self.cols = ws.col;
            self.rows = ws.row;
            self.area_w = ws.xpixel;
            self.area_h = ws.ypixel;
        }
    }

    const enter = "\x1b[?1049h\x1b[?25l\x1b[2J\x1b[?1003h\x1b[?1006h\x1b[?1004h\x1b[>11u";
    const leave = "\x1b[<u\x1b[?1004l\x1b[?1006l\x1b[?1003l\x1b_Ga=d,d=I,i=7,q=2\x1b\\\x1b[?25h\x1b[?1049l";

    /// Asks whether the terminal takes a picture from shared memory, as
    /// kitty does and dkconsole 0.7.0-rc5 does. Without that every frame would
    /// pile up in /dev/shm.
    fn probe(self: *Stream) bool {
        var name_buf: [64]u8 = undefined;
        const name = self.makeSegment(&name_buf, 1, 1) orelse return false;
        var b64: [128]u8 = undefined;
        const encoded = std.base64.standard.Encoder.encode(&b64, std.mem.span(name));
        var msg: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&msg, "\x1b_Gi=31,s=1,v=1,a=q,t=s,f=32;{s}\x1b\\", .{encoded}) catch return false;
        self.emit(text);
        var reply: [128]u8 = undefined;
        var got: usize = 0;
        const deadline = nowMs() + 1500;
        while (nowMs() < deadline and got < reply.len) {
            var fds = [1]Pollfd{.{ .fd = self.tty, .events = POLLIN, .revents = 0 }};
            if (poll(&fds, 1, 200) > 0) {
                const n = read(self.tty, reply[got..].ptr, reply.len - got);
                if (n <= 0) break;
                got += @intCast(n);
                if (std.mem.indexOf(u8, reply[0..got], "\x1b\\") != null) break;
            }
        }
        _ = shm_unlink(name); // already gone when the terminal took it
        return std.mem.indexOf(u8, reply[0..got], ";OK") != null;
    }

    /// A new shared-memory segment of w*h RGBA pixels, left zeroed. Returns its name.
    fn makeSegment(self: *Stream, buf: []u8, w: u32, h: u32) ?[*:0]const u8 {
        self.shm_counter += 1;
        const name = std.fmt.bufPrintSentinel(buf, "/dkde-stream-{d}-{d}", .{ getpid(), self.shm_counter }, 0) catch return null;
        const fd = shm_open(name.ptr, O_RDWR | O_CREAT | O_EXCL, 0o600);
        if (fd < 0) return null;
        defer _ = close(fd);
        if (ftruncate(fd, @as(c_long, w) * h * 4) != 0) {
            _ = shm_unlink(name.ptr);
            return null;
        }
        return name.ptr;
    }

    // ---- frames ---------------------------------------------------------------------------

    fn requestFrame(self: *Stream) void {
        const output = self.output orelse return;
        const manager = self.screencopy orelse return;
        const frame = manager.captureOutput(0, output) catch return;
        self.frame = frame;
        frame.setListener(*Stream, frameEvent, self);
    }

    fn frameEvent(frame: *zwlr.ScreencopyFrameV1, event: zwlr.ScreencopyFrameV1.Event, self: *Stream) void {
        switch (event) {
            .buffer => |b| {
                self.buf_format = b.format;
                self.buf_w = b.width;
                self.buf_h = b.height;
                self.buf_stride = b.stride;
                // `buffer_done` exists from version 3 on: an older compositor sends no more than this.
                if (self.screencopy_version < 3) self.copy(frame);
            },
            .flags => |f| self.y_invert = f.flags.y_invert,
            .buffer_done => self.copy(frame),
            .ready => self.ready(frame),
            .failed => {
                frame.destroy();
                self.frame = null;
                self.next_request_at = nowMs() + 100;
                self.wait_request = true;
            },
            .damage, .linux_dmabuf => {},
        }
    }

    fn copy(self: *Stream, frame: *zwlr.ScreencopyFrameV1) void {
        const size = @as(usize, self.buf_stride) * self.buf_h;
        // The same number of bytes may be another shape: a turned output (R3-TRM-010).
        const shape = [4]u32{ self.buf_w, self.buf_h, self.buf_stride, @intCast(@backingInt(self.buf_format)) };
        if (self.buffer == null or !std.mem.eql(u32, &shape, &self.buffer_shape)) {
            self.buffer_shape = shape;
            if (self.buffer) |b| b.destroy();
            if (self.map) |m| _ = munmap(@ptrCast(m), self.map_len);
            if (self.pool_fd >= 0) _ = close(self.pool_fd);
            self.buffer = null;
            self.map = null;
            self.pool_fd = memfd_create("dkde-stream", 0);
            if (self.pool_fd < 0 or ftruncate(self.pool_fd, @intCast(size)) != 0) fail("no memory for a frame", .{});
            const mapped = mmap(null, size, PROT_RW, MAP_SHARED, self.pool_fd, 0) orelse fail("no memory for a frame", .{});
            if (@intFromPtr(mapped) == std.math.maxInt(usize)) fail("no memory for a frame", .{});
            self.map = @ptrCast(mapped);
            self.map_len = size;
            const pool = self.shm.?.createPool(self.pool_fd, @intCast(size)) catch fail("no wl_shm pool", .{});
            defer pool.destroy();
            self.buffer = pool.createBuffer(0, @intCast(self.buf_w), @intCast(self.buf_h), @intCast(self.buf_stride), self.buf_format) catch fail("no wl_buffer", .{});
        }
        // Version 2 and later can wait until the picture has changed: a still screen then costs nothing,
        // not a converted and sent copy 30 times a second. An older compositor gets the plain copy.
        if (self.screencopy_version >= 2) frame.copyWithDamage(self.buffer.?) else frame.copy(self.buffer.?);
    }

    fn ready(self: *Stream, frame: *zwlr.ScreencopyFrameV1) void {
        frame.destroy();
        self.frame = null;
        self.show();
        self.next_request_at = nowMs() + self.min_interval_ms;
        self.wait_request = true;
    }

    fn forget(self: *Stream, name: [*:0]const u8) void {
        const slot = &self.sent[self.sent_next];
        if (slot[0] != 0) _ = shm_unlink(@ptrCast(slot));
        const n = @min(std.mem.len(name), slot.len - 1);
        @memcpy(slot[0..n], name[0..n]);
        slot[n] = 0;
        self.sent_next = (self.sent_next + 1) % self.sent.len;
    }

    fn forgetAll(self: *Stream) void {
        for (&self.sent) |*slot| {
            if (slot[0] != 0) _ = shm_unlink(@ptrCast(slot));
            slot[0] = 0;
        }
    }

    /// Copies the captured frame into a fresh segment as RGBA and tells the terminal to show it.
    fn show(self: *Stream) void {
        self.last_shown_at = nowMs();
        const src = self.map orelse return;
        // The shape of what is mapped, not of the newest `buffer` event: that may be for a frame not yet copied.
        const w = self.buffer_shape[0];
        const h = self.buffer_shape[1];
        const stride = self.buffer_shape[2];
        if (@as(usize, stride) * h > self.map_len or stride < @as(usize, w) * 4) return;
        const format: @TypeOf(self.buf_format) = @fromBackingInt(@intCast(self.buffer_shape[3]));
        const swap = switch (format) {
            .argb8888, .xrgb8888 => true, // memory order B G R A
            .abgr8888, .xbgr8888 => false,
            else => return,
        };
        const t0 = nowMs();
        var name_buf: [64]u8 = undefined;
        const name = self.makeSegment(&name_buf, w, h) orelse return;
        const fd = shm_open(name, O_RDWR, 0);
        if (fd < 0) return;
        const total = @as(usize, w) * h * 4;
        const mapped = mmap(null, total, PROT_RW, MAP_SHARED, fd, 0);
        _ = close(fd);
        if (mapped == null or @intFromPtr(mapped.?) == std.math.maxInt(usize)) {
            _ = shm_unlink(name);
            return;
        }
        const dst: [*]u8 = @ptrCast(mapped.?);
        var y: usize = 0;
        while (y < h) : (y += 1) {
            const sy = if (self.y_invert) h - 1 - y else y;
            const row_in = src[sy * stride ..][0 .. w * 4];
            const row_out = dst[y * w * 4 ..][0 .. w * 4];
            const px_in: [*]align(1) const u32 = @ptrCast(row_in.ptr);
            const px_out: [*]align(1) u32 = @ptrCast(row_out.ptr);
            // Whole pixels at a time (the compiler turns the loop into vector code): B G R X in memory
            // becomes R G B and a full alpha; the other order only needs the alpha.
            if (swap) {
                for (0..w) |x| {
                    const v = std.mem.littleToNative(u32, px_in[x]);
                    px_out[x] = std.mem.nativeToLittle(u32, 0xff000000 | (v & 0x0000ff00) | ((v & 0xff) << 16) | ((v >> 16) & 0xff));
                }
            } else {
                for (0..w) |x| px_out[x] = px_in[x] | std.mem.nativeToLittle(u32, 0xff000000);
            }
        }
        if (self.overlay.open) sound.draw(&self.overlay, dst, w, h);
        _ = munmap(mapped.?, total);
        const t1 = nowMs();
        var b64: [128]u8 = undefined;
        const encoded = std.base64.standard.Encoder.encode(&b64, std.mem.span(name));
        var msg: [320]u8 = undefined;
        const text = std.fmt.bufPrint(&msg, "\x1b[1;1H\x1b_Ga=T,f=32,t=s,s={d},v={d},i=7,p=1,C=1,c={d},r={d},q=2;{s}\x1b\\", .{ w, h, self.cols, self.rows, encoded }) catch return;
        self.emit(text);
        self.forget(name);
        const t2 = nowMs();
        self.frames += 1;
        self.convert_us += (t1 - t0) * 1000;
        self.send_us += (t2 - t1) * 1000;
        if (self.stats and self.frames % 60 == 0) {
            if (self.started_at == 0) self.started_at = t0;
            const secs = @max(1, (t2 - self.started_at) / 1000);
            std.debug.print("dkde-stream: {d} frames, {d} a second, copy {d} ms and send {d} ms a frame, {d}x{d}\n", .{ self.frames, self.frames / secs, self.convert_us / self.frames / 1000, self.send_us / self.frames / 1000, w, h });
        }
    }

    // ---- input ------------------------------------------------------------------------------

    fn setup(self: *Stream) void {
        const seat = self.seat orelse fail("the compositor has no seat", .{});
        const pm = self.pointers orelse fail("the compositor has no wlr-virtual-pointer", .{});
        const km = self.keyboards orelse fail("the compositor has no virtual keyboard", .{});
        self.pointer = pm.createVirtualPointer(seat) catch fail("no virtual pointer", .{});
        const kb = km.createVirtualKeyboard(seat) catch fail("no virtual keyboard", .{});
        const fd = memfd_create("dkde-stream-keymap", 0);
        if (fd < 0 or write(fd, keymap_text.ptr, keymap_text.len) != @as(isize, @intCast(keymap_text.len))) fail("no keymap", .{});
        kb.keymap(1, fd, @intCast(keymap_text.len));
        _ = close(fd);
        self.keyboard = kb;
    }

    fn onEvent(self: *Stream, event: input.Event) void {
        const t: u32 = @truncate(nowMs());
        switch (event) {
            .key => |k| {
                const kb = self.keyboard orelse return;
                // The way out when the program has taken the keyboard.
                if (k.state == .press and k.code == 16 and k.mods.ctrl) {
                    self.quit = true;
                    return;
                }
                // Shift+F8 opens and closes the sound overlay; while it is open it has every key.
                if (k.code == 66 and k.mods.shift and !k.mods.ctrl and !k.mods.alt) {
                    if (k.state == .press) {
                        if (self.overlay.open) self.overlay.hide() else if (self.buffer_shape[1] > 0 and !sound.fits(&self.overlay, self.buffer_shape[0], self.buffer_shape[1])) {
                            // Too small to draw: the keys stay with the program, not with a panel nobody can see.
                        } else {
                            self.overlay.open = true;
                            self.overlay.refresh();
                            self.releaseAll(t); // the panel takes the keys, so their releases would not reach the program
                        }
                        self.show();
                    }
                    return;
                }
                if (self.overlay.open) {
                    if (k.state != .release) {
                        const action = self.overlay.key(k.code);
                        if (action == .close) self.overlay.hide() else self.overlay.perform(action);
                        self.overlay.syncMeter();
                        self.show();
                    }
                    return;
                }
                if (k.mods.depressed() != self.last_mods.depressed() or k.mods.locked() != self.last_mods.locked()) {
                    kb.modifiers(k.mods.depressed(), 0, k.mods.locked(), 0);
                    self.last_mods = k.mods;
                }
                self.noteKey(k.code, k.state);
                kb.key(t, k.code, if (k.state == .release) 0 else 1);
            },
            .pointer => |p| {
                if (self.overlay.open) return;
                const pointer = self.pointer orelse return;
                const w = if (self.buf_w > 0) self.buf_w else 1280;
                const h = if (self.buf_h > 0) self.buf_h else 720;
                // Cell centres, scaled from the terminal's grid onto the output.
                // In 64 bits: a report with an absurd column must not overflow.
                const x: u32 = @intCast(@min(@as(u64, w) - 1, (@as(u64, p.col) * 2 -| 1) * w / (@as(u64, self.cols) * 2)));
                const y: u32 = @intCast(@min(@as(u64, h) - 1, (@as(u64, p.row) * 2 -| 1) * h / (@as(u64, self.rows) * 2)));
                pointer.motionAbsolute(t, x, y, w, h);
                pointer.frame();
            },
            .button => |b| {
                if (self.overlay.open) return;
                const pointer = self.pointer orelse return;
                pointer.button(t, b.code, if (b.down) .pressed else .released);
                pointer.frame();
            },
            .scroll => |s| {
                if (self.overlay.open) return;
                const pointer = self.pointer orelse return;
                const axis: wl.Pointer.Axis = if (s.horizontal) .horizontal_scroll else .vertical_scroll;
                pointer.axisSource(.wheel);
                pointer.axis(t, axis, .fromInt(@intCast(s.steps * 15)));
                pointer.axisDiscrete(t, axis, .fromInt(@intCast(s.steps * 15)), s.steps);
                pointer.frame();
            },
            // The terminal may have lost the picture while this console was away (the program is still), so draw it again.
            .focus => |inside| if (inside) self.show(),
        }
    }

    /// Modifier keys do not repeat, so the silence that means "let go" would be wrong for them.
    fn isModifier(code: u32) bool {
        return switch (code) {
            29, 42, 54, 56, 97, 100, 125, 126, 58 => true,
            else => false,
        };
    }

    fn releaseAll(self: *Stream, t: u32) void {
        const kb = self.keyboard orelse return;
        for (&self.down) |*d| {
            if (d.code == 0) continue;
            kb.key(t, d.code, 0);
            d.code = 0;
        }
    }

    fn noteKey(self: *Stream, code: u32, state: input.KeyState) void {
        if (isModifier(code)) return;
        for (&self.down) |*d| {
            if (d.code != code) continue;
            if (state == .release) d.code = 0 else d.at = nowMs();
            return;
        }
        if (state == .release) return;
        for (&self.down) |*d| {
            if (d.code == 0) {
                d.* = .{ .code = code, .at = nowMs() };
                return;
            }
        }
    }

    /// How long a key may go unmentioned before it counts as let go. A held key is repeated by the terminal
    /// every few tens of milliseconds after its own delay (up to 2 seconds if the user set one that long).
    const stale_ms: u64 = 2200;
    const keepalive_ms: u64 = 5000;

    /// Sends the release a terminal never did. Returns the time of the earliest key still down, or 0.
    fn releaseStale(self: *Stream) u64 {
        const now = nowMs();
        var earliest: u64 = 0;
        for (&self.down) |*d| {
            if (d.code == 0) continue;
            if (now - d.at >= stale_ms) {
                if (self.keyboard) |kb| kb.key(@truncate(now), d.code, 0);
                d.code = 0;
            } else if (earliest == 0 or d.at < earliest) earliest = d.at;
        }
        return earliest;
    }

    fn sink(self: *Stream, event: input.Event) void {
        self.onEvent(event);
    }

    fn readTty(self: *Stream) void {
        var bytes: [256]u8 = undefined;
        const n = read(self.tty, &bytes, bytes.len);
        if (n <= 0) {
            self.quit = true;
            return;
        }
        if (self.keylog >= 0) {
            var line: [600]u8 = undefined;
            var at: usize = 0;
            for (bytes[0..@intCast(n)]) |b| {
                const hex = std.fmt.bufPrint(line[at..], "{x:0>2} ", .{b}) catch break;
                at += hex.len;
            }
            line[@min(at, line.len - 1)] = '\n';
            _ = write(self.keylog, &line, @min(at + 1, line.len));
        }
        self.parser.feed(bytes[0..@intCast(n)], self, sink);
        if (self.parser.pending()) self.pending_escape_since = nowMs() else self.pending_escape_since = 0;
    }

    // ---- the loop -----------------------------------------------------------------------------

    fn run(self: *Stream) void {
        self.requestFrame();
        while (!self.quit and !quit_signal) {
            // Pictures and pointer positions go by the terminal's size (R3-TRM-008).
            if (resized) {
                resized = false;
                self.measure();
                self.emit("\x1b[2J");
                self.show();
            }
            _ = self.display.flush();
            const now = nowMs();
            if (self.wait_request and now >= self.next_request_at and self.frame == null) {
                self.wait_request = false;
                self.requestFrame();
                _ = self.display.flush();
            }
            var timeout: c_int = -1;
            if (now -| self.last_shown_at >= keepalive_ms) self.show();
            timeout = @intCast(@max(1, self.last_shown_at + keepalive_ms -| nowMs()));
            if (self.wait_request and self.frame == null) timeout = @min(timeout, @as(c_int, @intCast(@max(1, self.next_request_at -| now))));
            if (self.pending_escape_since != 0) timeout = if (timeout < 0) 30 else @min(timeout, 30);
            const oldest = self.releaseStale();
            if (oldest != 0) {
                const wait: c_int = @intCast(@max(1, oldest + stale_ms -| nowMs()));
                timeout = if (timeout < 0) wait else @min(timeout, wait);
            }
            // A sound program is running: look at it again soon (R6-APPS-010).
            if (self.overlay.busy()) timeout = if (timeout < 0) sound.Child.poll_ms else @min(timeout, sound.Child.poll_ms);
            // Events the library already read are handled before sleeping.
            while (!self.display.prepareRead()) _ = self.display.dispatchPending();
            var fds = [3]Pollfd{
                .{ .fd = self.display.getFd(), .events = POLLIN, .revents = 0 },
                .{ .fd = self.tty, .events = POLLIN, .revents = 0 },
                // The level meter's pipe while it is on (a negative one is ignored).
                .{ .fd = self.overlay.meter_fd, .events = POLLIN, .revents = 0 },
            };
            const rc = poll(&fds, 3, timeout);
            if (rc > 0 and fds[0].revents & POLLIN != 0) {
                if (self.display.readEvents() != .SUCCESS) self.quit = true;
            } else {
                self.display.cancelRead();
            }
            if (self.display.dispatchPending() == .SUCCESS) {} else self.quit = true;
            if (rc > 0 and fds[0].revents & ~@as(c_short, POLLIN) != 0) self.quit = true; // the compositor hung up
            if (rc > 0 and fds[1].revents & POLLIN != 0) self.readTty();
            if (rc > 0 and fds[2].revents != 0) {
                if (fds[2].revents & POLLIN != 0 and self.overlay.pumpMeter()) self.show();
                // The recorder ended (no such input, or the sound server went away): the bar just stops.
                if (fds[2].revents & ~@as(c_short, POLLIN) != 0) {
                    self.overlay.stopMeter();
                    if (self.overlay.open) self.show();
                }
            }
            if (self.overlay.service(nowMs()) and self.overlay.open) self.show();
            if (self.pending_escape_since != 0 and nowMs() - self.pending_escape_since >= 30) {
                self.parser.flushEscape(self, sink);
                self.pending_escape_since = 0;
            }
        }
    }
};

pub fn main(init: std.process.Init.Minimal) !void {
    cli.handle(init.args, .{
        .name = "dkde-stream",
        .summary = "show a Wayland output in a kitty-graphics terminal",
        .usage = "[--fps N] [--stats] | --measure",
        .options =
        \\Started by dkde-run --inline. Needs WAYLAND_DISPLAY of a headless
        \\dkde-compositor and a terminal that draws kitty graphics from shared
        \\memory (kitty; dkconsole 0.7.0-rc5 or later).
        \\
        \\  --fps N     at most N pictures a second, 1 to 120 (default 30;
        \\              write it as two words, --fps=N is refused)
        \\  --stats     print, every 60 frames, how long a frame takes
        \\  --measure   print the terminal's picture area, WIDTHxHEIGHT in
        \\              pixels, and exit; no compositor needed
        \\
        \\Keys: Ctrl+Q leaves (never reaches the program); Shift+F8 opens
        \\the sound panel (Up/Down choose, Left/Right volume, M mute, Return
        \\default, Tab outputs/inputs, L input level, Esc closes).
        \\
        \\Environment: DKDE_TTY (terminal to draw on, default /dev/tty),
        \\DKDE_STREAM_FPS, DKDE_STREAM_STATS (any value), DKDE_STREAM_KEYLOG
        \\(file; appends what the terminal sent, in hex).
        \\Exit: 0 when it leaves; 1 on an error; 2 on an unknown option.
        \\Manual: man dkde-stream
        ,
        .accepted = &.{ "--stats", "--measure" },
        .value_options = &.{"--fps"},
    });
    var fps: u64 = 30;
    var stats = false;
    var measure_only = false;
    const args = init.args.vector[1..];
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const word = std.mem.span(args[i]);
        if (std.mem.eql(u8, word, "--fps") and i + 1 < args.len) {
            i += 1;
            fps = std.fmt.parseInt(u64, std.mem.span(args[i]), 10) catch fail("bad --fps", .{});
        } else if (std.mem.eql(u8, word, "--stats")) {
            stats = true;
        } else if (std.mem.eql(u8, word, "--measure")) {
            measure_only = true;
        }
    }
    // dkde-run starts this for the program, so the options it cannot pass come as variables.
    if (getenv("DKDE_STREAM_STATS") != null) stats = true;
    if (getenv("DKDE_STREAM_FPS")) |v| fps = std.fmt.parseInt(u64, std.mem.span(v), 10) catch fps;
    if (fps == 0 or fps > 120) fail("--fps must be 1 to 120", .{});

    // dkde-run names the terminal it was started on: the compositor's own session has none.
    var tty: c_int = -1;
    if (getenv("DKDE_TTY")) |path| tty = open(path, O_RDWR);
    if (tty < 0) tty = open("/dev/tty", O_RDWR);
    if (tty < 0) fail("no terminal to draw on (DKDE_TTY and /dev/tty cannot be opened)", .{});
    var self: Stream = .{ .tty = tty, .display = undefined, .min_interval_ms = 1000 / fps, .stats = stats };
    current = &self;
    self.measure();
    if (getenv("DKDE_STREAM_KEYLOG")) |path| self.keylog = open(path, O_RDWR | O_CREAT | 0o2000, @as(c_uint, 0o600));
    if (measure_only) {
        if (self.area_w == 0 or self.area_h == 0) fail("the terminal does not report its size in pixels", .{});
        var out: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&out, "{d}x{d}\n", .{ self.area_w, self.area_h }) catch return;
        _ = write(1, text.ptr, text.len);
        return;
    }

    self.display = wl.Display.connect(null) catch fail("cannot connect to the compositor", .{});
    const registry = try self.display.getRegistry();
    registry.setListener(*Stream, Stream.registryEvent, &self);
    if (self.display.roundtrip() != .SUCCESS) fail("no answer from the compositor", .{});
    if (self.shm == null or self.screencopy == null or self.output == null) fail("the compositor cannot be captured (needs wl_shm, wlr-screencopy and an output)", .{});
    self.setup();
    if (self.display.roundtrip() != .SUCCESS) fail("no answer from the compositor", .{});

    var saved: Termios = .{};
    const have_termios = tcgetattr(tty, &saved) == 0;
    var raw = saved;
    saved_termios = saved;
    have_saved = have_termios;
    saved_tty = tty;
    if (have_termios) {
        cfmakeraw(&raw);
        _ = tcsetattr(tty, 2, &raw); // TCSAFLUSH
    }
    _ = signal(2, onSignal);
    _ = signal(15, onSignal);
    _ = signal(1, onSignal);
    _ = signal(28, onResize); // SIGWINCH

    if (!self.probe()) {
        if (have_termios) _ = tcsetattr(tty, 2, &saved);
        fail("this terminal does not show pictures from shared memory (kitty graphics t=s); dkconsole 0.7.0-rc5 or kitty is needed", .{});
    }
    screen_taken = true;
    self.emit(Stream.enter);
    self.run();
    self.overlay.hide();
    self.forgetAll();
    screen_taken = false;
    self.emit(Stream.leave);
    if (have_termios) _ = tcsetattr(tty, 2, &saved);
}

test {
    _ = input;
    _ = sound;
}
