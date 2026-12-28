// SPDX-License-Identifier: GPL-2.0-or-later
//! Outputs on X11 through RandR 1.3 and up (ai/COMPOSITOR-SPEC.md 6.5): what is
//! connected, its modes, and changes of mode and power. RandR has no
//! per-output scale, so that is not offered. A change is applied the way
//! xrandr does: the affected CRTCs are switched off, the screen is resized to
//! fit, then they are set again.

const std = @import("std");
const c = @import("c");
const desktop = @import("core").desktop;

pub const Outputs = struct {
    allocator: std.mem.Allocator,
    conn: *c.xcb_connection_t,
    root: c.xcb_window_t,
    /// Owns the strings and mode lists of `list`; replaced on every refresh.
    arena: std.heap.ArenaAllocator,
    list: std.ArrayList(desktop.Output) = .empty,
    first_event: u8 = 0,
    present: bool = false,

    pub fn init(allocator: std.mem.Allocator, conn: *c.xcb_connection_t, root: c.xcb_window_t) Outputs {
        var self: Outputs = .{ .allocator = allocator, .conn = conn, .root = root, .arena = .init(allocator) };
        const data = c.xcb_get_extension_data(conn, &c.xcb_randr_id);
        if (data == null or data.?.*.present == 0) return self;
        const v = c.xcb_randr_query_version_reply(conn, c.xcb_randr_query_version(conn, 1, 5), null) orelse return self;
        defer std.c.free(v);
        // Resources and CRTC configuration need 1.2; 1.3 adds the "current" query used here.
        if (v.*.major_version < 1 or (v.*.major_version == 1 and v.*.minor_version < 3)) return self;
        self.present = true;
        self.first_event = data.?.*.first_event;
        // Screen, CRTC and output changes.
        _ = c.xcb_randr_select_input(conn, root, c.XCB_RANDR_NOTIFY_MASK_SCREEN_CHANGE | c.XCB_RANDR_NOTIFY_MASK_CRTC_CHANGE | c.XCB_RANDR_NOTIFY_MASK_OUTPUT_CHANGE);
        self.refresh();
        return self;
    }

    pub fn deinit(self: *Outputs) void {
        self.list.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Whether `response_type` is one of RandR's events.
    pub fn isEvent(self: *const Outputs, response_type: u8) bool {
        return self.present and (response_type & 0x7f) >= self.first_event and (response_type & 0x7f) <= self.first_event + 1;
    }

    fn modeRefresh(m: *const c.xcb_randr_mode_info_t) u32 {
        const total = @as(u64, m.htotal) * m.vtotal;
        if (total == 0) return 0;
        var mhz: u64 = @as(u64, m.dot_clock) * 1000 / total;
        if (m.mode_flags & c.XCB_RANDR_MODE_FLAG_DOUBLE_SCAN != 0) mhz /= 2;
        if (m.mode_flags & c.XCB_RANDR_MODE_FLAG_INTERLACE != 0) mhz *= 2;
        return std.math.cast(u32, mhz) orelse std.math.maxInt(u32);
    }

    /// Re-reads everything. Strings and mode slices from the last call are freed.
    pub fn refresh(self: *Outputs) void {
        if (!self.present) return;
        self.list.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();

        const res = c.xcb_randr_get_screen_resources_current_reply(self.conn, c.xcb_randr_get_screen_resources_current(self.conn, self.root), null) orelse return;
        defer std.c.free(res);
        const ts = res.*.config_timestamp;
        const outs = c.xcb_randr_get_screen_resources_current_outputs(res)[0..@intCast(c.xcb_randr_get_screen_resources_current_outputs_length(res))];
        const modes = c.xcb_randr_get_screen_resources_current_modes(res)[0..@intCast(c.xcb_randr_get_screen_resources_current_modes_length(res))];

        for (outs) |out| {
            const info = c.xcb_randr_get_output_info_reply(self.conn, c.xcb_randr_get_output_info(self.conn, out, ts), null) orelse continue;
            defer std.c.free(info);
            if (info.*.connection != c.XCB_RANDR_CONNECTION_CONNECTED) continue;

            var o: desktop.Output = .{ .id = out, .enabled = false };
            const name_ptr = c.xcb_randr_get_output_info_name(info);
            o.name = a.dupe(u8, name_ptr[0..@intCast(c.xcb_randr_get_output_info_name_length(info))]) catch continue;
            o.description = o.name;

            // The mode of the CRTC driving it, and where it sits.
            var current_mode: u32 = 0;
            if (info.*.crtc != 0) {
                if (c.xcb_randr_get_crtc_info_reply(self.conn, c.xcb_randr_get_crtc_info(self.conn, info.*.crtc, ts), null)) |crtc| {
                    defer std.c.free(crtc);
                    if (crtc.*.mode != 0) {
                        current_mode = crtc.*.mode;
                        o.enabled = true;
                        o.x = crtc.*.x;
                        o.y = crtc.*.y;
                        o.width = crtc.*.width;
                        o.height = crtc.*.height;
                    }
                }
            }

            const ids = c.xcb_randr_get_output_info_modes(info)[0..@intCast(c.xcb_randr_get_output_info_modes_length(info))];
            const preferred: usize = info.*.num_preferred;
            var list = a.alloc(desktop.Mode, ids.len) catch continue;
            var n: usize = 0;
            for (ids, 0..) |id, i| {
                for (modes) |*m| if (m.id == id) {
                    list[n] = .{ .width = m.width, .height = m.height, .refresh_mhz = modeRefresh(m), .preferred = i < preferred, .current = id == current_mode };
                    if (id == current_mode) o.refresh_mhz = list[n].refresh_mhz;
                    n += 1;
                    break;
                };
            }
            o.modes = list[0..n];
            self.list.append(self.allocator, o) catch {};
        }
    }

    const Plan = struct { out: c.xcb_randr_output_t, crtc: c.xcb_randr_crtc_t, mode: c.xcb_randr_mode_t, x: i32, y: i32, w: u32, h: u32, rotation: u16 = c.XCB_RANDR_ROTATION_ROTATE_0 };

    fn modeId(self: *Outputs, out: c.xcb_randr_output_t, ts: u32, want: desktop.Mode) ?struct { id: u32, w: u32, h: u32 } {
        const info = c.xcb_randr_get_output_info_reply(self.conn, c.xcb_randr_get_output_info(self.conn, out, ts), null) orelse return null;
        defer std.c.free(info);
        const res = c.xcb_randr_get_screen_resources_current_reply(self.conn, c.xcb_randr_get_screen_resources_current(self.conn, self.root), null) orelse return null;
        defer std.c.free(res);
        const modes = c.xcb_randr_get_screen_resources_current_modes(res)[0..@intCast(c.xcb_randr_get_screen_resources_current_modes_length(res))];
        const ids = c.xcb_randr_get_output_info_modes(info)[0..@intCast(c.xcb_randr_get_output_info_modes_length(info))];
        var best: ?struct { id: u32, w: u32, h: u32, hz: u32 } = null;
        for (ids) |id| for (modes) |*m| if (m.id == id and m.width == want.width and m.height == want.height) {
            const hz = modeRefresh(m);
            if (want.refresh_mhz != 0 and hz == want.refresh_mhz) return .{ .id = id, .w = m.width, .h = m.height };
            if (best == null or hz > best.?.hz) best = .{ .id = id, .w = m.width, .h = m.height, .hz = hz };
        };
        if (want.refresh_mhz != 0) return null;
        return if (best) |b| .{ .id = b.id, .w = b.w, .h = b.h } else null;
    }

    const Action = enum { keep, off, set };

    /// What a change asks of one output; `edit` is null for the outputs it does
    /// not name, which is every other screen.
    fn actionFor(edit: ?desktop.OutputChange, enabled_now: bool) Action {
        const e = edit orelse return .keep;
        if (e.mode == null and e.enabled == null and e.x == null and e.y == null) return .keep;
        return if (e.enabled orelse enabled_now) .set else .off;
    }

    /// How a CRTC was before a change, to put it back if the change fails.
    const Saved = struct {
        crtc: c.xcb_randr_crtc_t,
        x: i16,
        y: i16,
        mode: c.xcb_randr_mode_t,
        rotation: u16,
        outputs: [16]c.xcb_randr_output_t = undefined,
        count: usize = 0,
    };

    fn save(self: *Outputs, crtc: c.xcb_randr_crtc_t, ts: u32) ?Saved {
        const info = c.xcb_randr_get_crtc_info_reply(self.conn, c.xcb_randr_get_crtc_info(self.conn, crtc, ts), null) orelse return null;
        defer std.c.free(info);
        var s: Saved = .{ .crtc = crtc, .x = info.*.x, .y = info.*.y, .mode = info.*.mode, .rotation = info.*.rotation };
        const outs = c.xcb_randr_get_crtc_info_outputs(info);
        s.count = @min(@as(usize, @intCast(c.xcb_randr_get_crtc_info_outputs_length(info))), s.outputs.len);
        @memcpy(s.outputs[0..s.count], outs[0..s.count]);
        return s;
    }

    /// Sets one CRTC (mode 0 switches it off); whether the server did.
    fn setCrtc(self: *Outputs, crtc: c.xcb_randr_crtc_t, time: u32, ts: u32, x: i16, y: i16, mode: c.xcb_randr_mode_t, rotation: u16, outputs: []const c.xcb_randr_output_t) bool {
        const cookie = c.xcb_randr_set_crtc_config(self.conn, crtc, time, ts, x, y, mode, rotation, @intCast(outputs.len), if (outputs.len > 0) outputs.ptr else null);
        const reply = c.xcb_randr_set_crtc_config_reply(self.conn, cookie, null) orelse return false;
        defer std.c.free(reply);
        return reply.*.status == c.XCB_RANDR_SET_CONFIG_SUCCESS;
    }

    fn setScreenSize(self: *Outputs, w: u32, h: u32) void {
        // The millimetres of a typical 96 dpi display.
        // The protocol's sizes are 16 bits; a larger one is refused here, the CRTC change then fails and is undone.
        const w16 = std.math.cast(u16, w) orelse return;
        const h16 = std.math.cast(u16, h) orelse return;
        _ = c.xcb_randr_set_screen_size(self.conn, self.root, w16, h16, @intCast(@as(u32, w16) * 254 / 960), @intCast(@as(u32, h16) * 254 / 960));
    }

    /// Applies the edits; returns whether the server accepted all of them.
    pub fn configure(self: *Outputs, edits: []const desktop.OutputEdit) bool {
        if (!self.present) return false;
        // RandR cannot scale an output.
        for (edits) |e| if (e.change.scale) |s| if (s != 1) return false;

        const res = c.xcb_randr_get_screen_resources_current_reply(self.conn, c.xcb_randr_get_screen_resources_current(self.conn, self.root), null) orelse return false;
        defer std.c.free(res);
        const ts = res.*.config_timestamp;
        const now = res.*.timestamp;

        // What each CRTC does now, for the outputs that stay as they are.
        var plans: std.ArrayList(Plan) = .empty;
        defer plans.deinit(self.allocator);
        var disabled: std.ArrayList(c.xcb_randr_crtc_t) = .empty;
        defer disabled.deinit(self.allocator);
        var used_crtcs: std.ArrayList(c.xcb_randr_crtc_t) = .empty;
        defer used_crtcs.deinit(self.allocator);

        for (self.list.items) |o| {
            var edit: ?desktop.OutputChange = null;
            for (edits) |e| if (e.id == o.id) {
                edit = e.change;
            };
            const info = c.xcb_randr_get_output_info_reply(self.conn, c.xcb_randr_get_output_info(self.conn, @intCast(o.id), ts), null) orelse return false;
            defer std.c.free(info);
            const crtc: u32 = info.*.crtc;
            const action = actionFor(edit, o.enabled);
            if (action == .keep) {
                // Untouched: keeps its place, counts toward the screen size.
                if (o.enabled and crtc != 0) {
                    plans.append(self.allocator, .{ .out = @intCast(o.id), .crtc = crtc, .mode = 0, .x = o.x, .y = o.y, .w = o.width, .h = o.height }) catch return false;
                    used_crtcs.append(self.allocator, crtc) catch {};
                }
                continue;
            }
            if (action == .off) {
                if (crtc != 0) disabled.append(self.allocator, crtc) catch return false;
                continue;
            }
            // Enabled with a new mode, or switched on: pick the mode and a free CRTC.
            const want: desktop.Mode = edit.?.mode orelse blk: {
                // Only moved: keep the mode it has.
                for (o.modes) |m| if (m.current) break :blk m;
                for (o.modes) |m| if (m.preferred) break :blk m;
                break :blk if (o.modes.len > 0) o.modes[0] else return false;
            };
            const found = self.modeId(@intCast(o.id), ts, want) orelse return false;
            var use_crtc = crtc;
            if (use_crtc == 0) {
                const possible = c.xcb_randr_get_output_info_crtcs(info)[0..@intCast(c.xcb_randr_get_output_info_crtcs_length(info))];
                for (possible) |p| if (std.mem.indexOfScalar(u32, used_crtcs.items, p) == null) {
                    use_crtc = p;
                    break;
                };
                if (use_crtc == 0) return false;
            }
            used_crtcs.append(self.allocator, use_crtc) catch {};
            // Newly switched on: to the right of what is there.
            var x = o.x;
            if (!o.enabled) {
                x = 0;
                for (self.list.items) |other| if (other.enabled) {
                    x = @max(x, other.x + @as(i32, @intCast(other.width)));
                };
            }
            if (edit.?.x) |ex| x = ex;
            const y = edit.?.y orelse o.y;
            // RandR places a screen with 16 bits; refuse before anything is touched.
            if (std.math.cast(i16, x) == null or std.math.cast(i16, y) == null) return false;
            // A screen that is turned or mirrored keeps that when its mode changes; its width and height trade
            // places for the size of the whole screen.
            var rotation: u16 = c.XCB_RANDR_ROTATION_ROTATE_0;
            var pw = found.w;
            var ph = found.h;
            if (crtc != 0) if (c.xcb_randr_get_crtc_info_reply(self.conn, c.xcb_randr_get_crtc_info(self.conn, crtc, ts), null)) |ci| {
                defer std.c.free(ci);
                if (ci.*.mode != 0) rotation = ci.*.rotation;
            };
            if (rotation & (c.XCB_RANDR_ROTATION_ROTATE_90 | c.XCB_RANDR_ROTATION_ROTATE_270) != 0) {
                pw = found.h;
                ph = found.w;
            }
            plans.append(self.allocator, .{ .out = @intCast(o.id), .crtc = use_crtc, .mode = found.id, .x = x, .y = y, .w = pw, .h = ph, .rotation = rotation }) catch return false;
        }

        // The screen must hold every enabled output.
        var sw: u32 = 0;
        var sh: u32 = 0;
        for (plans.items) |p| {
            sw = @max(sw, @as(u32, @intCast(@max(p.x, 0))) + p.w);
            sh = @max(sh, @as(u32, @intCast(@max(p.y, 0))) + p.h);
        }
        if (plans.items.len == 0) return false; // never switch every screen off from here

        // What is about to be touched, as it is now.
        var before: std.ArrayList(Saved) = .empty;
        defer before.deinit(self.allocator);
        for (disabled.items) |crtc| before.append(self.allocator, self.save(crtc, ts) orelse return false) catch return false;
        for (plans.items) |p| if (p.mode != 0) before.append(self.allocator, self.save(p.crtc, ts) orelse return false) catch return false;
        const old_size = c.xcb_get_geometry_reply(self.conn, c.xcb_get_geometry(self.conn, self.root), null) orelse return false;
        defer std.c.free(old_size);

        // 1. Everything that changes is switched off first, so the new size is never smaller than a live CRTC.
        var ok = true;
        for (before.items) |b| if (!self.setCrtc(b.crtc, 0, ts, 0, 0, 0, c.XCB_RANDR_ROTATION_ROTATE_0, &.{})) {
            ok = false;
        };
        // 2. The screen size.
        self.setScreenSize(sw, sh);
        // 3. The CRTCs that carry a changed output.
        if (ok) for (plans.items) |p| if (p.mode != 0) {
            const out = [_]c.xcb_randr_output_t{p.out};
            if (!self.setCrtc(p.crtc, now, ts, @intCast(p.x), @intCast(p.y), p.mode, p.rotation, &out)) ok = false;
        };
        // A change that failed part way must not leave screens dark: back to how they were.
        if (!ok) {
            std.log.warn("the display change was refused; putting the screens back", .{});
            for (before.items) |b| _ = self.setCrtc(b.crtc, 0, ts, 0, 0, 0, c.XCB_RANDR_ROTATION_ROTATE_0, &.{});
            self.setScreenSize(old_size.*.width, old_size.*.height);
            for (before.items) |b| if (b.mode != 0) {
                _ = self.setCrtc(b.crtc, 0, ts, b.x, b.y, b.mode, b.rotation, b.outputs[0..b.count]);
            };
        }
        _ = c.xcb_flush(self.conn);
        self.refresh();
        return ok;
    }
};

test "outputs a change does not name are left alone" {
    const t = std.testing;
    // Every other screen has no edit at all.
    try t.expectEqual(Outputs.Action.keep, Outputs.actionFor(null, true));
    try t.expectEqual(Outputs.Action.keep, Outputs.actionFor(null, false));
    try t.expectEqual(Outputs.Action.keep, Outputs.actionFor(.{}, true));
    try t.expectEqual(Outputs.Action.off, Outputs.actionFor(.{ .enabled = false }, true));
    try t.expectEqual(Outputs.Action.set, Outputs.actionFor(.{ .enabled = true }, false));
    try t.expectEqual(Outputs.Action.set, Outputs.actionFor(.{ .x = 10 }, true));
    try t.expectEqual(Outputs.Action.off, Outputs.actionFor(.{ .x = 10 }, false));
}
