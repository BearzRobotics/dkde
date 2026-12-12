// SPDX-License-Identifier: GPL-2.0-or-later
//! The sound overlay of `dkde-run --inline` (Shift+F8): drawn by dkde-stream onto the picture it sends to the
//! terminal, the way dkconsole draws its own key help over everything. It lists the outputs and inputs the
//! sound server (`wpctl`, PipeWire) knows, changes the volume, mutes, and picks the default device.
//! Nothing here touches Wayland or the terminal: `parseStatus`, `key` and `draw` work on plain data.

const std = @import("std");
const font = @import("font.zig");

extern fn popen(cmd: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn pclose(f: *anyopaque) c_int;
extern fn fread(buf: [*]u8, size: usize, n: usize, f: *anyopaque) usize;
extern fn system(cmd: [*:0]const u8) c_int;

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
            const close = std.mem.indexOfScalar(u8, tail, ']') orelse tail.len;
            var words = std.mem.tokenizeAny(u8, tail[0..close], " ");
            if (words.next()) |number| {
                if (std.fmt.parseFloat(f64, number)) |f| node.volume = @intFromFloat(@round(@max(0, f) * 100)) else |_| {}
            }
            node.muted = std.mem.indexOf(u8, tail[0..close], "MUTED") != null;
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

pub const Focus = enum { output, input };

/// What a key asks for besides redrawing; `Overlay.perform` carries it out.
pub const Action = union(enum) {
    none,
    close,
    volume: struct { id: u32, up: bool },
    mute: u32,
    make_default: u32,
};

pub const Overlay = struct {
    open: bool = false,
    model: Model = .{},
    focus: Focus = .output,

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
            },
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

    /// Reads the sound devices again, keeping the selected rows where they still are.
    pub fn refresh(self: *Overlay) void {
        var buf: [32768]u8 = undefined;
        const pipe = popen("wpctl status 2>/dev/null", "r") orelse {
            self.model.ok = false;
            return;
        };
        const n = fread(&buf, 1, buf.len, pipe);
        _ = pclose(pipe);
        if (n == 0) {
            self.model.ok = false;
            return;
        }
        const old_out = self.model.outputs.selected;
        const old_in = self.model.inputs.selected;
        self.model = parseStatus(buf[0..n]);
        self.model.outputs.selected = @min(old_out, self.model.outputs.len -| 1);
        self.model.inputs.selected = @min(old_in, self.model.inputs.len -| 1);
    }

    pub fn perform(self: *Overlay, action: Action) void {
        var cmd: [96]u8 = undefined;
        const text = switch (action) {
            .none, .close => return,
            .volume => |v| std.fmt.bufPrintSentinel(&cmd, "wpctl set-volume {d} 5%{s} -l 1.5 >/dev/null 2>&1", .{ v.id, if (v.up) "+" else "-" }, 0),
            .mute => |id| std.fmt.bufPrintSentinel(&cmd, "wpctl set-mute {d} toggle >/dev/null 2>&1", .{id}, 0),
            .make_default => |id| std.fmt.bufPrintSentinel(&cmd, "wpctl set-default {d} >/dev/null 2>&1", .{id}, 0),
        } catch return;
        _ = system(text.ptr);
        self.refresh();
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

fn rowCount(model: *const Model) usize {
    // Title, blank, "Output", its rows, blank, "Input", its rows, blank, the hint.
    return 7 + @max(1, model.outputs.len) + @max(1, model.inputs.len);
}

/// Draws the overlay onto an RGBA picture of `w` x `h`.
pub fn draw(ov: *const Overlay, px: [*]u8, w: usize, h: usize) void {
    const scale: usize = if (h >= 1000) 2 else 1;
    const cell_w = font.width * scale;
    const cell_h = font.height * scale;
    const rows = rowCount(&ov.model);
    const pad = 12 * scale;
    const pw = cols * cell_w + 2 * pad;
    const ph = rows * cell_h + 2 * pad;
    if (pw + 8 > w or ph + 8 > h) return;
    const px0 = (w - pw) / 2;
    const py0 = (h - ph) / 2;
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
    if (!ov.model.ok) {
        cv.text(ox, oy, scale, 0, row, "No sound server answered (is wpctl installed and PipeWire running?)", dim_color, cols);
        row += 1;
    } else {
        row = drawList(cv, ox, oy, scale, row, "Output", &ov.model.outputs, ov.focus == .output);
        row = drawList(cv, ox, oy, scale, row + 1, "Input", &ov.model.inputs, ov.focus == .input);
    }
    cv.text(ox, oy, scale, 0, rows - 1, "Up/Down choose  Left/Right volume  M mute  Enter default  Tab output/input  Esc close", dim_color, cols);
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

test "drawing puts pixels inside the panel and nothing outside it" {
    var ov: Overlay = .{ .open = true };
    ov.model = parseStatus("Audio\n ├─ Sinks:\n │  *   85. A [vol: 1.00]\n ├─ Sources:\n");
    const w = 800;
    const h = 500;
    const buf = try std.testing.allocator.alloc(u8, w * h * 4);
    defer std.testing.allocator.free(buf);
    @memset(buf, 0);
    draw(&ov, buf.ptr, w, h);
    try std.testing.expectEqual(@as(u8, 0), buf[0]); // the corner is untouched
    var lit = false;
    for (buf[(h / 2 * w + w / 2) * 4 ..][0..4]) |b| lit = lit or b != 0;
    try std.testing.expect(lit); // the middle is inside the panel
}
