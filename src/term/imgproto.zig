// SPDX-License-Identifier: GPL-2.0-or-later
//! Sixel and iTerm2 inline pictures. libghostty-vt only knows the Kitty
//! graphics protocol, so this sits in front of its parser: it lifts a sixel
//! (DCS q ... ST) or an iTerm2 picture (OSC 1337 ; File=...) out of the
//! program's output, decodes it to pixels, and hands the parser a Kitty
//! transmit-and-display sequence in its place. Placement, scrolling and
//! deletion are then the Kitty code's, with nothing more to draw.
//!
//! Only std is used here (decoding a JPEG, GIF and so on is the caller's, in
//! `Filter.decode`), so the tests run without GTK.

const std = @import("std");

/// The terminal's size, which iTerm2's width and height arguments are measured in.
pub const Metrics = struct {
    /// GIF, WebP and BMP as well as PNG and JPEG in an iTerm2 picture (`images-extra-formats`).
    extra_formats: bool = false,
    cols: u32 = 80,
    rows: u32 = 24,
    cell_w: f64 = 8,
    cell_h: f64 = 16,
};

/// Pixels, straight (not premultiplied) RGBA, owned by the caller.
pub const Picture = struct { width: u32, height: u32, rgba: []u8 };

/// A side no picture may exceed, and the most pixels it may have (RGBA, so 4
/// bytes each; libghostty-vt's picture store holds 128 MB).
pub const longest_side = 10000;
pub const most_pixels = 16 * 1000 * 1000;
/// The most escape-sequence data kept for one picture; more is dropped.
const most_sixel_bytes = 32 * 1024 * 1024;
/// Pixels of sixel work (canvas and painting) allowed in one second. Decoding
/// runs on the window's thread, and a few bytes can ask for millions of pixels
/// (R3-TRM-006); pictures past this are left out.
const sixel_pixels_per_second: u64 = 5 * most_pixels;
/// How often a picture may paint over its own canvas.
const most_repaints = 4;
const most_iterm_bytes = 48 * 1024 * 1024;

// ---- sixel ------------------------------------------------------------------

/// The VT340's first sixteen colours, in percent.
const default_palette = [16][3]u8{
    .{ 0, 0, 0 },    .{ 20, 20, 80 }, .{ 80, 13, 13 }, .{ 20, 80, 20 },
    .{ 80, 20, 80 }, .{ 20, 80, 80 }, .{ 80, 80, 20 }, .{ 53, 53, 53 },
    .{ 26, 26, 26 }, .{ 33, 33, 60 }, .{ 60, 26, 26 }, .{ 33, 60, 33 },
    .{ 60, 33, 60 }, .{ 33, 60, 60 }, .{ 60, 60, 33 }, .{ 80, 80, 80 },
};

fn percentToByte(p: u32) u8 {
    return @intCast(@as(u32, @min(p, 100)) * 255 / 100);
}

/// HLS (hue in degrees, DEC's: 0 is blue, 120 red, 240 green) to RGB bytes.
fn hlsToRgb(h_dec: u32, l_pct: u32, s_pct: u32) [3]u8 {
    const h: f64 = @floatFromInt((h_dec + 240) % 360);
    const l: f64 = @as(f64, @floatFromInt(@min(l_pct, 100))) / 100;
    const s: f64 = @as(f64, @floatFromInt(@min(s_pct, 100))) / 100;
    const c = (1 - @abs(2 * l - 1)) * s;
    const hp = h / 60;
    const x = c * (1 - @abs(@mod(hp, 2) - 1));
    var r: f64 = 0;
    var g: f64 = 0;
    var b: f64 = 0;
    switch (@as(u32, @intFromFloat(@floor(hp)))) {
        0 => {
            r = c;
            g = x;
        },
        1 => {
            r = x;
            g = c;
        },
        2 => {
            g = c;
            b = x;
        },
        3 => {
            g = x;
            b = c;
        },
        4 => {
            r = x;
            b = c;
        },
        else => {
            r = c;
            b = x;
        },
    }
    const m = l - c / 2;
    return .{ @intFromFloat(@round((r + m) * 255)), @intFromFloat(@round((g + m) * 255)), @intFromFloat(@round((b + m) * 255)) };
}

/// Reads the sixel data once to measure it (`pixels` null) or to paint it.
const SixelPainter = struct {
    pixels: ?[]u8 = null,
    /// Width of the canvas being painted into (its height is pixels.len / 4 / width).
    canvas_w: u32 = 0,
    palette: [256][3]u8 = blk: {
        var p: [256][3]u8 = @splat(.{ 0, 0, 0 });
        for (default_palette, 0..) |c, i| p[i] = .{ percentToByte(@as(u32, c[0])), percentToByte(@as(u32, c[1])), percentToByte(@as(u32, c[2])) };
        break :blk p;
    },
    color: u8 = 0,
    /// Pixel writes still allowed.
    left: u64 = 0,
    x: u32 = 0,
    y: u32 = 0,
    max_x: u32 = 0,
    max_y: u32 = 0,
    /// Size the raster attributes asked for.
    want_w: u32 = 0,
    want_h: u32 = 0,

    fn number(data: []const u8, i: *usize) ?u32 {
        const start = i.*;
        var n: u32 = 0;
        while (i.* < data.len and data[i.*] >= '0' and data[i.*] <= '9') : (i.* += 1) n = @min(n *| 10 +| (data[i.*] - '0'), 1_000_000);
        return if (i.* == start) null else n;
    }

    /// Up to five `;`-separated numbers (missing ones are null), moving `i` past them.
    fn numbers(data: []const u8, i: *usize) struct { v: [5]?u32, n: usize } {
        var out: [5]?u32 = @splat(null);
        var n: usize = 0;
        while (true) {
            const v = number(data, i);
            if (n < out.len) out[n] = v;
            n += 1;
            if (i.* < data.len and data[i.*] == ';') {
                i.* += 1;
            } else break;
        }
        return .{ .v = out, .n = @min(n, out.len) };
    }

    fn run(self: *SixelPainter, data: []const u8) void {
        var i: usize = 0;
        while (i < data.len) {
            const c = data[i];
            i += 1;
            switch (c) {
                '#' => {
                    const a = numbers(data, &i);
                    const reg: u8 = @intCast((a.v[0] orelse 0) % 256);
                    if (a.n >= 5) {
                        const px = a.v[1] orelse 0;
                        const x = a.v[2] orelse 0;
                        const y = a.v[3] orelse 0;
                        const z = a.v[4] orelse 0;
                        self.palette[reg] = switch (px) {
                            1 => hlsToRgb(x, y, z),
                            2 => .{ percentToByte(x), percentToByte(y), percentToByte(z) },
                            else => self.palette[reg],
                        };
                    }
                    self.color = reg;
                },
                '!' => {
                    const n = number(data, &i) orelse 1;
                    if (i < data.len and data[i] >= 0x3f and data[i] <= 0x7e) {
                        self.paint(data[i] - 0x3f, n);
                        i += 1;
                    }
                },
                '$' => self.x = 0,
                '-' => {
                    self.x = 0;
                    self.y +|= 6;
                },
                '"' => {
                    const a = numbers(data, &i);
                    if (a.n >= 4) {
                        self.want_w = @min(a.v[2] orelse 0, longest_side);
                        self.want_h = @min(a.v[3] orelse 0, longest_side);
                    }
                },
                0x3f...0x7e => self.paint(c - 0x3f, 1),
                else => {},
            }
        }
    }

    fn paint(self: *SixelPainter, bits: u8, count_in: u32) void {
        if (self.y >= longest_side or self.x >= longest_side) return;
        const count = @min(count_in, longest_side - self.x);
        if (count == 0) return;
        const first = self.x;
        self.x += count;
        self.max_x = @max(self.max_x, self.x);
        if (bits == 0) return;
        const top: u32 = 6 - @as(u32, @clz(@as(u6, @intCast(bits))));
        self.max_y = @max(self.max_y, @min(self.y + top, longest_side));
        const px = self.pixels orelse return;
        const rgb = self.palette[self.color];
        const h: u32 = @intCast(px.len / 4 / self.canvas_w);
        const cost = @as(u64, @popCount(bits)) * (@min(first + count, self.canvas_w) -| first);
        if (cost > self.left) {
            self.left = 0;
            return;
        }
        self.left -= cost;
        for (0..6) |b| {
            if (bits & (@as(u8, 1) << @intCast(b)) == 0) continue;
            const row = self.y + b;
            if (row >= h) break;
            var col = first;
            while (col < first + count and col < self.canvas_w) : (col += 1) {
                const o = (@as(usize, row) * self.canvas_w + col) * 4;
                px[o] = rgb[0];
                px[o + 1] = rgb[1];
                px[o + 2] = rgb[2];
                px[o + 3] = 255;
            }
        }
    }
};

/// Decodes sixel data (what follows the `q`). `background_p2` is the DCS's
/// second parameter: 1 leaves unset pixels transparent, otherwise black.
pub fn decodeSixel(gpa: std.mem.Allocator, background_p2: u32, data: []const u8) ?Picture {
    var budget: u64 = sixel_pixels_per_second;
    return decodeSixelWithin(gpa, background_p2, data, &budget);
}

/// `decodeSixel` out of `budget` pixels, taking from it what was used.
fn decodeSixelWithin(gpa: std.mem.Allocator, background_p2: u32, data: []const u8, budget: *u64) ?Picture {
    var measure: SixelPainter = .{};
    measure.run(data);
    const w = @max(measure.max_x, measure.want_w);
    const h = @max(measure.max_y, measure.want_h);
    if (w == 0 or h == 0 or w > longest_side or h > longest_side or @as(u64, w) * h > most_pixels) return null;
    const area = @as(u64, w) * h;
    if (area > budget.*) return null;
    budget.* -= area;
    const px = gpa.alloc(u8, @as(usize, w) * h * 4) catch return null;
    if (background_p2 == 1) {
        @memset(px, 0);
    } else {
        var o: usize = 0;
        while (o < px.len) : (o += 4) {
            px[o] = 0;
            px[o + 1] = 0;
            px[o + 2] = 0;
            px[o + 3] = 255;
        }
    }
    const allowed = @min(budget.*, area * most_repaints);
    var paint: SixelPainter = .{ .pixels = px, .canvas_w = w, .left = allowed };
    paint.run(data);
    budget.* -= allowed - paint.left;
    return .{ .width = w, .height = h, .rgba = px };
}

// ---- iTerm2 -----------------------------------------------------------------

/// One of iTerm2's width and height values.
pub const Dim = union(enum) { auto, cells: f64, px: f64, percent: f64 };

pub fn parseDim(s: []const u8) Dim {
    if (s.len == 0 or std.mem.eql(u8, s, "auto")) return .auto;
    var end = s.len;
    var kind: enum { cells, px, percent } = .cells;
    if (std.mem.endsWith(u8, s, "px")) {
        end -= 2;
        kind = .px;
    } else if (s[s.len - 1] == '%') {
        end -= 1;
        kind = .percent;
    }
    const v = std.fmt.parseFloat(f64, s[0..end]) catch return .auto;
    if (!std.math.isFinite(v) or v <= 0) return .auto;
    return switch (kind) {
        .cells => .{ .cells = v },
        .px => .{ .px = v },
        .percent => .{ .percent = v },
    };
}

/// The size in pixels to show a `src_w` by `src_h` picture at, given the
/// arguments of an iTerm2 picture.
pub fn targetSize(wd: Dim, hd: Dim, keep_aspect: bool, src_w: u32, src_h: u32, m: Metrics) [2]u32 {
    const tw = @as(f64, @floatFromInt(m.cols)) * m.cell_w;
    const th = @as(f64, @floatFromInt(m.rows)) * m.cell_h;
    const sw: f64 = @floatFromInt(@max(src_w, 1));
    const sh: f64 = @floatFromInt(@max(src_h, 1));
    const px = struct {
        fn of(d: Dim, cell: f64, whole: f64) ?f64 {
            return switch (d) {
                .auto => null,
                .cells => |n| n * cell,
                .px => |n| n,
                .percent => |p| p / 100 * whole,
            };
        }
    }.of;
    const w = px(wd, m.cell_w, tw);
    const h = px(hd, m.cell_h, th);
    var ow: f64 = sw;
    var oh: f64 = sh;
    if (w == null and h == null) {
        // As it is, but never wider than the terminal.
        if (sw > tw and tw > 0) {
            ow = tw;
            oh = sh * tw / sw;
        }
    } else if (w != null and h == null) {
        ow = w.?;
        oh = if (keep_aspect) sh * ow / sw else sh;
    } else if (w == null and h != null) {
        oh = h.?;
        ow = if (keep_aspect) sw * oh / sh else sw;
    } else if (keep_aspect) {
        const k = @min(w.? / sw, h.? / sh);
        ow = sw * k;
        oh = sh * k;
    } else {
        ow = w.?;
        oh = h.?;
    }
    // Bound it: the numbers come from the program's output.
    const lim: f64 = longest_side;
    ow = std.math.clamp(ow, 1, lim);
    oh = std.math.clamp(oh, 1, lim);
    if (ow * oh > most_pixels) {
        const k = @sqrt(most_pixels / (ow * oh));
        ow = @max(1, @floor(ow * k));
        oh = @max(1, @floor(oh * k));
    }
    return .{ @intFromFloat(@round(ow)), @intFromFloat(@round(oh)) };
}

/// What an iTerm2 picture asked for.
pub const ItermArgs = struct {
    inline_: bool = false,
    width: Dim = .auto,
    height: Dim = .auto,
    keep_aspect: bool = true,
};

pub fn parseItermArgs(args: []const u8) ItermArgs {
    var out: ItermArgs = .{};
    var it = std.mem.splitScalar(u8, args, ';');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const key = kv[0..eq];
        const val = kv[eq + 1 ..];
        if (std.mem.eql(u8, key, "inline")) out.inline_ = std.mem.eql(u8, val, "1");
        if (std.mem.eql(u8, key, "width")) out.width = parseDim(val);
        if (std.mem.eql(u8, key, "height")) out.height = parseDim(val);
        if (std.mem.eql(u8, key, "preserveAspectRatio")) out.keep_aspect = !std.mem.eql(u8, val, "0");
    }
    return out;
}

// ---- the filter -------------------------------------------------------------

pub const Filter = struct {
    gpa: std.mem.Allocator,
    /// Receives the bytes the parser should see.
    sink_ctx: *anyopaque,
    sink: *const fn (ctx: *anyopaque, bytes: []const u8) void,
    /// Decodes and sizes an iTerm2 picture (any format the toolkit knows).
    decode: ?*const fn (gpa: std.mem.Allocator, data: []const u8, args: ItermArgs, m: Metrics) ?Picture = null,
    metrics: Metrics = .{},
    /// False for a terminal that shows no pictures: everything goes to the parser as it came (which ignores a
    /// sixel or an iTerm2 picture), and nothing is decoded.
    enabled: bool = true,

    state: State = .ground,
    /// The start of a sequence that may or may not be ours, kept until we know.
    held: [32]u8 = undefined,
    held_len: usize = 0,
    sixel_p2: u32 = 0,
    /// What is left of this second's sixel work, and when the second began.
    sixel_budget: u64 = 0,
    sixel_since: ?i64 = null,
    body: std.ArrayList(u8) = .empty,
    dropped: bool = false,
    /// Which iTerm2 sequence is being read.
    verb: Verb = .file,
    /// A multipart picture (MultipartFile, FilePart..., FileEnd): its
    /// arguments and the base64 gathered so far; null arguments when none is open.
    multi_args: ?ItermArgs = null,
    multi: std.ArrayList(u8) = .empty,
    multi_dropped: bool = false,

    const State = enum { ground, esc, dcs, osc, sixel, sixel_esc, iterm, iterm_esc };
    const Verb = enum { file, multipart_file, file_part, file_end };
    /// The OSC 1337 sequences that carry pictures; any other is the parser's.
    const osc_verbs = [_]struct { text: []const u8, verb: Verb }{
        .{ .text = "\x1b]1337;File=", .verb = .file },
        .{ .text = "\x1b]1337;MultipartFile=", .verb = .multipart_file },
        .{ .text = "\x1b]1337;FilePart=", .verb = .file_part },
        .{ .text = "\x1b]1337;FileEnd", .verb = .file_end },
    };

    pub fn deinit(self: *Filter) void {
        self.body.deinit(self.gpa);
        self.multi.deinit(self.gpa);
    }

    fn flushHeld(self: *Filter) void {
        if (self.held_len > 0) self.sink(self.sink_ctx, self.held[0..self.held_len]);
        self.held_len = 0;
        self.state = .ground;
    }

    fn hold(self: *Filter, c: u8) bool {
        if (self.held_len >= self.held.len) return false;
        self.held[self.held_len] = c;
        self.held_len += 1;
        return true;
    }

    pub fn feed(self: *Filter, data: []const u8) void {
        if (!self.enabled) return self.sink(self.sink_ctx, data);
        var i: usize = 0;
        while (i < data.len) {
            if (self.state == .ground) {
                const esc = std.mem.indexOfScalarPos(u8, data, i, 0x1b) orelse {
                    self.sink(self.sink_ctx, data[i..]);
                    return;
                };
                if (esc > i) self.sink(self.sink_ctx, data[i..esc]);
                self.held_len = 0;
                _ = self.hold(0x1b);
                self.state = .esc;
                i = esc + 1;
                continue;
            }
            if (self.step(data[i])) i += 1;
        }
    }

    /// Takes one byte; false means "look at it again" (the state changed
    /// because it did not belong to what was held).
    fn step(self: *Filter, c: u8) bool {
        switch (self.state) {
            .ground => return false,
            .esc => switch (c) {
                'P' => {
                    _ = self.hold(c);
                    self.state = .dcs;
                },
                ']' => {
                    _ = self.hold(c);
                    self.state = .osc;
                },
                else => {
                    self.flushHeld();
                    return false;
                },
            },
            .dcs => {
                if ((c >= '0' and c <= '9') or c == ';') {
                    if (!self.hold(c)) {
                        self.flushHeld();
                        return false;
                    }
                } else if (c == 'q') {
                    // ESC P params q: sixel. The second parameter is the background mode.
                    const params = self.held[2..self.held_len];
                    var it = std.mem.splitScalar(u8, params, ';');
                    _ = it.next();
                    self.sixel_p2 = if (it.next()) |p| (std.fmt.parseInt(u32, p, 10) catch 0) else 0;
                    self.held_len = 0;
                    self.body.clearRetainingCapacity();
                    self.dropped = false;
                    self.state = .sixel;
                } else {
                    self.flushHeld();
                    return false;
                }
            },
            .osc => {
                // Still a prefix of one of the picture sequences?
                var matched: ?Verb = null;
                var any = false;
                self.held[self.held_len] = c;
                for (osc_verbs) |v| {
                    if (v.text.len >= self.held_len + 1 and std.mem.eql(u8, v.text[0 .. self.held_len + 1], self.held[0 .. self.held_len + 1])) {
                        any = true;
                        if (v.text.len == self.held_len + 1) matched = v.verb;
                    }
                }
                if (!any) {
                    self.flushHeld();
                    return false;
                }
                self.held_len += 1;
                if (matched) |verb| {
                    self.verb = verb;
                    self.held_len = 0;
                    self.body.clearRetainingCapacity();
                    self.dropped = false;
                    self.state = .iterm;
                }
            },
            .sixel, .iterm => {
                const sixel = self.state == .sixel;
                switch (c) {
                    0x1b => self.state = if (sixel) .sixel_esc else .iterm_esc,
                    0x07 => if (!sixel) {
                        self.finish(false);
                    } else self.append(c),
                    // CAN and SUB cancel the sequence.
                    0x18, 0x1a => {
                        self.body.clearRetainingCapacity();
                        self.state = .ground;
                    },
                    else => self.append(c),
                }
            },
            .sixel_esc, .iterm_esc => {
                self.finish(c == '\\');
                if (c != '\\') {
                    // ESC then something else: the escape the program began.
                    self.held_len = 0;
                    _ = self.hold(0x1b);
                    self.state = .esc;
                    return false;
                }
            },
        }
        return true;
    }

    fn append(self: *Filter, c: u8) void {
        const limit: usize = if (self.state == .sixel) most_sixel_bytes else most_iterm_bytes;
        if (self.body.items.len >= limit) {
            self.dropped = true;
            return;
        }
        self.body.append(self.gpa, c) catch {
            self.dropped = true;
        };
    }

    fn finish(self: *Filter, _: bool) void {
        const was_sixel = self.state == .sixel or self.state == .sixel_esc;
        self.state = .ground;
        defer releaseBuffer(self.gpa, &self.body);
        if (self.dropped) return;
        if (was_sixel) {
            var now: std.c.timespec = undefined;
            _ = std.c.clock_gettime(.MONOTONIC, &now);
            if (self.sixel_since == null or now.sec != self.sixel_since.?) {
                self.sixel_since = now.sec;
                self.sixel_budget = sixel_pixels_per_second;
            }
            const pic = decodeSixelWithin(self.gpa, self.sixel_p2, self.body.items, &self.sixel_budget) orelse return;
            defer self.gpa.free(pic.rgba);
            self.emitPicture(pic);
            // The cursor goes to the start of the line under a sixel.
            self.sink(self.sink_ctx, "\r\n");
        } else {
            self.showIterm();
        }
    }

    /// Empties `list`; a buffer that grew for one big picture (up to 48 MiB) is given back, not kept for the
    /// life of the pane.
    fn releaseBuffer(gpa: std.mem.Allocator, list: *std.ArrayList(u8)) void {
        if (list.capacity > 1 << 20) list.clearAndFree(gpa) else list.clearRetainingCapacity();
    }

    fn showIterm(self: *Filter) void {
        switch (self.verb) {
            .file => {
                const colon = std.mem.indexOfScalar(u8, self.body.items, ':') orelse return;
                self.showPicture(parseItermArgs(self.body.items[0..colon]), self.body.items[colon + 1 ..]);
            },
            .multipart_file => {
                // MultipartFile=args: begins a picture whose data follows in FilePart sequences.
                self.multi.clearRetainingCapacity();
                self.multi_dropped = false;
                self.multi_args = parseItermArgs(self.body.items);
            },
            .file_part => {
                if (self.multi_args == null or self.multi_dropped) return;
                if (self.multi.items.len + self.body.items.len > most_iterm_bytes) {
                    self.multi_dropped = true;
                    self.multi.clearRetainingCapacity();
                    return;
                }
                self.multi.appendSlice(self.gpa, self.body.items) catch {
                    self.multi_dropped = true;
                };
            },
            .file_end => {
                const args = self.multi_args orelse return;
                self.multi_args = null;
                defer releaseBuffer(self.gpa, &self.multi);
                if (self.multi_dropped) return;
                self.showPicture(args, self.multi.items);
            },
        }
    }

    fn showPicture(self: *Filter, args: ItermArgs, b64: []const u8) void {
        const decode = self.decode orelse return;
        if (!args.inline_) return; // a download; never written anywhere
        const dec = std.base64.Base64DecoderWithIgnore.init(std.base64.standard_alphabet_chars, '=', " \r\n\t");
        const raw = self.gpa.alloc(u8, dec.calcSizeUpperBound(b64.len)) catch return;
        defer self.gpa.free(raw);
        const n = dec.decode(raw, b64) catch return;
        const pic = decode(self.gpa, raw[0..n], args, self.metrics) orelse return;
        defer self.gpa.free(pic.rgba);
        self.emitPicture(pic);
    }

    /// Passes a picture on as a Kitty "transmit and display" (quiet, so no
    /// reply is written back to the program).
    fn emitPicture(self: *Filter, pic: Picture) void {
        const chunk = 3072; // 4096 base64 characters
        var out: [4096 + 80]u8 = undefined;
        var off: usize = 0;
        var first = true;
        while (off < pic.rgba.len) {
            const end = @min(off + chunk, pic.rgba.len);
            const more: u8 = if (end < pic.rgba.len) '1' else '0';
            var len: usize = 0;
            const head = if (first)
                std.fmt.bufPrint(&out, "\x1b_Ga=T,f=32,s={d},v={d},q=2,m={c};", .{ pic.width, pic.height, more }) catch return
            else
                std.fmt.bufPrint(&out, "\x1b_Gq=2,m={c};", .{more}) catch return;
            len = head.len;
            len += std.base64.standard.Encoder.encode(out[len..], pic.rgba[off..end]).len;
            out[len] = 0x1b;
            out[len + 1] = '\\';
            self.sink(self.sink_ctx, out[0 .. len + 2]);
            first = false;
            off = end;
        }
    }
};

// ---- tests ------------------------------------------------------------------

const Collect = struct {
    list: std.ArrayList(u8) = .empty,
    fn put(ctx: *anyopaque, bytes: []const u8) void {
        const self: *Collect = @ptrCast(@alignCast(ctx));
        self.list.appendSlice(std.testing.allocator, bytes) catch unreachable;
    }
};

test "sixel: the work one stream may ask for is bounded" {
    const gpa = std.testing.allocator;
    // A full canvas, painted over and over.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, "\"1;1;100;100");
    for (0..200) |_| try text.appendSlice(gpa, "!100~$");
    const again = text.items;
    var budget: u64 = 1_000_000;
    const pic = decodeSixelWithin(gpa, 0, again, &budget) orelse return error.TestUnexpectedResult;
    gpa.free(pic.rgba);
    try std.testing.expect(budget >= 1_000_000 - (1 + most_repaints) * 100 * 100);
    budget = 9999;
    try std.testing.expect(decodeSixelWithin(gpa, 0, again, &budget) == null);
}

test "sixel: size, colours and repeats" {
    // Two columns of red, then one column with bits 0 and 2 in green.
    const pic = decodeSixel(std.testing.allocator, 1, "#1;2;100;0;0#2;2;0;100;0#1!2~#2@") orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(pic.rgba);
    try std.testing.expectEqual(@as(u32, 3), pic.width);
    try std.testing.expectEqual(@as(u32, 6), pic.height);
    // (0,0) is red and opaque; (2,0) is green; (2,1) is unset and transparent.
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pic.rgba[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, pic.rgba[8..12]);
    try std.testing.expectEqual(@as(u8, 0), pic.rgba[(1 * 3 + 2) * 4 + 3]);
}

test "sixel: new line moves down six rows, and black is the default background" {
    const pic = decodeSixel(std.testing.allocator, 0, "#0;2;100;100;100~-~") orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(pic.rgba);
    try std.testing.expectEqual(@as(u32, 1), pic.width);
    try std.testing.expectEqual(@as(u32, 12), pic.height);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, pic.rgba[(6 * 4) .. (6 * 4) + 4]);
    try std.testing.expect(decodeSixel(std.testing.allocator, 0, "") == null);
    try std.testing.expect(decodeSixel(std.testing.allocator, 0, "#1") == null);
}

test "sixel: an absurd size is refused, not allocated" {
    try std.testing.expect(decodeSixel(std.testing.allocator, 0, "\"1;1;999999;999999~") == null);
}

test "iterm2 sizes" {
    const m: Metrics = .{ .cols = 100, .rows = 40, .cell_w = 10, .cell_h = 20 };
    try std.testing.expectEqual([2]u32{ 500, 250 }, targetSize(.{ .px = 500 }, .auto, true, 1000, 500, m));
    try std.testing.expectEqual([2]u32{ 100, 40 }, targetSize(.{ .cells = 10 }, .{ .cells = 2 }, false, 1000, 500, m));
    // Too wide for the terminal: scaled to fit it.
    try std.testing.expectEqual([2]u32{ 1000, 500 }, targetSize(.auto, .auto, true, 2000, 1000, m));
    try std.testing.expectEqual([2]u32{ 40, 40 }, targetSize(.auto, .auto, true, 40, 40, m));
    try std.testing.expectEqual([2]u32{ 500, 800 }, targetSize(.{ .percent = 50 }, .{ .percent = 100 }, false, 10, 10, m));
    const a = parseItermArgs("name=Zm9v;size=3;width=50%;height=4;preserveAspectRatio=0;inline=1");
    try std.testing.expect(a.inline_ and !a.keep_aspect);
    try std.testing.expectEqual(Dim{ .percent = 50 }, a.width);
    try std.testing.expectEqual(Dim{ .cells = 4 }, a.height);
    try std.testing.expect(!parseItermArgs("name=Zm9v").inline_);
}

fn fakeDecode(gpa: std.mem.Allocator, data: []const u8, _: ItermArgs, _: Metrics) ?Picture {
    if (!std.mem.eql(u8, data, "foo")) return null;
    const px = gpa.dupe(u8, &.{ 1, 2, 3, 4 }) catch return null;
    return .{ .width = 1, .height = 1, .rgba = px };
}

test "filter: other output passes through untouched, however it is split" {
    var out: Collect = .{};
    defer out.list.deinit(std.testing.allocator);
    var f: Filter = .{ .gpa = std.testing.allocator, .sink_ctx = &out, .sink = Collect.put };
    defer f.deinit();
    const text = "a\x1b[31mred\x1b[0m \x1bP$qm\x1b\\ \x1b]0;title\x07 \x1b]1337;SetMark\x07 \x1b\x1b[1m end";
    for (text) |c| f.feed(&.{c});
    try std.testing.expectEqualStrings(text, out.list.items);
}

test "filter: a sixel becomes a kitty picture, split anywhere" {
    var out: Collect = .{};
    defer out.list.deinit(std.testing.allocator);
    var f: Filter = .{ .gpa = std.testing.allocator, .sink_ctx = &out, .sink = Collect.put };
    defer f.deinit();
    const text = "before\x1bP0;1;0q#1;2;100;0;0~\x1b\\after";
    for (text) |c| f.feed(&.{c});
    // "before", then the picture (one 1x6 RGBA image: 24 bytes = 32 characters, six opaque red pixels), a line end, "after".
    try std.testing.expectEqualStrings(
        "before\x1b_Ga=T,f=32,s=1,v=6,q=2,m=0;/wAA//8AAP//AAD//wAA//8AAP//AAD/\x1b\\\r\nafter",
        out.list.items,
    );
}

test "filter: a raw Kitty picture passes through untouched, and with pictures off so does everything" {
    var out: Collect = .{};
    defer out.list.deinit(std.testing.allocator);
    var f: Filter = .{ .gpa = std.testing.allocator, .sink_ctx = &out, .sink = Collect.put, .decode = fakeDecode };
    defer f.deinit();
    const kitty = "\x1b_Ga=T,f=32,s=1,v=1;AQIDBA==\x1b\\";
    f.feed(kitty);
    try std.testing.expectEqualStrings(kitty, out.list.items);
    out.list.clearRetainingCapacity();
    f.enabled = false;
    // Nothing is decoded: the sequence reaches the parser, which ignores it.
    f.feed("a\x1b]1337;File=inline=1:Zm9v\x07b");
    try std.testing.expectEqualStrings("a\x1b]1337;File=inline=1:Zm9v\x07b", out.list.items);
}

test "filter: an iTerm2 picture, ended by BEL or ST; a download is ignored" {
    var out: Collect = .{};
    defer out.list.deinit(std.testing.allocator);
    var f: Filter = .{ .gpa = std.testing.allocator, .sink_ctx = &out, .sink = Collect.put, .decode = fakeDecode };
    defer f.deinit();
    f.feed("\x1b]1337;File=inline=1;size=3:Zm9v\x07");
    f.feed("\x1b]1337;File=inline=1:Zm9v\x1b\\");
    f.feed("\x1b]1337;File=name=Zm9v:Zm9v\x07x");
    const one = "\x1b_Ga=T,f=32,s=1,v=1,q=2,m=0;AQIDBA==\x1b\\";
    try std.testing.expectEqualStrings(one ++ one ++ "x", out.list.items);
}

test "filter: a multipart iTerm2 picture" {
    var out: Collect = .{};
    defer out.list.deinit(std.testing.allocator);
    var f: Filter = .{ .gpa = std.testing.allocator, .sink_ctx = &out, .sink = Collect.put, .decode = fakeDecode };
    defer f.deinit();
    // The base64 of "foo" is split across two parts; the parts may be cut anywhere.
    const text = "\x1b]1337;MultipartFile=inline=1;size=3\x07\x1b]1337;FilePart=Zm\x07\x1b]1337;FilePart=9v\x07\x1b]1337;FileEnd\x07";
    for (text) |c| f.feed(&.{c});
    try std.testing.expectEqualStrings("\x1b_Ga=T,f=32,s=1,v=1,q=2,m=0;AQIDBA==\x1b\\", out.list.items);
    // A FileEnd with nothing open, and a download, show nothing.
    out.list.clearRetainingCapacity();
    f.feed("\x1b]1337;FileEnd\x07\x1b]1337;MultipartFile=name=Zm9v\x07\x1b]1337;FilePart=Zm9v\x07\x1b]1337;FileEnd\x07ok");
    try std.testing.expectEqualStrings("ok", out.list.items);
}

test "filter: a cancelled or oversized picture shows nothing and does not wedge the stream" {
    var out: Collect = .{};
    defer out.list.deinit(std.testing.allocator);
    var f: Filter = .{ .gpa = std.testing.allocator, .sink_ctx = &out, .sink = Collect.put };
    defer f.deinit();
    f.feed("\x1bPq~~~\x18ok");
    try std.testing.expectEqualStrings("ok", out.list.items);
}

test "a buffer that grew for a big picture is given back" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    try list.appendNTimes(std.testing.allocator, 'x', 2 << 20);
    Filter.releaseBuffer(std.testing.allocator, &list);
    try std.testing.expectEqual(@as(usize, 0), list.capacity);
    try list.appendNTimes(std.testing.allocator, 'x', 100);
    Filter.releaseBuffer(std.testing.allocator, &list);
    try std.testing.expect(list.capacity >= 100 and list.items.len == 0);
}
