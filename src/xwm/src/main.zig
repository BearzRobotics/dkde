// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-wm: DKDE's own X11 window manager (experimental; ai/COMPOSITOR-SPEC.md
//! section 5). Plain XCB, no compositing. A window whose program draws its own
//! title bar (DKDE's all do) is not reparented; any other is put in a frame with
//! one. The layout, shortcuts and settings are the compositor's (shared source,
//! compositor.toml).
//!
//! Standards: ICCCM basics (WM_PROTOCOLS delete and take-focus, WM_STATE,
//! synthetic ConfigureNotify) and EWMH (supporting WM check, client lists,
//! active window, desktops, work area, window state and type, struts).

const std = @import("std");
const c = @import("c");
const shared = @import("shared");
const shaker = @import("shake.zig");
const deco = @import("frame.zig");
const look_mod = @import("look.zig");

const layout = shared.layout;
const place_mod = shared.place;
const rules_mod = shared.rules;
const geometry_mod = shared.geometry;
const gesture_mod = shared.gesture;
const keys = shared.keys;
const config = shared.config;

const version = "0.3.9-rc32";
const gpa = std.heap.c_allocator;

// ---- atoms ----------------------------------------------------------------------------------------------------

const Atom = enum {
    WM_PROTOCOLS,
    WM_DELETE_WINDOW,
    WM_TAKE_FOCUS,
    WM_STATE,
    WM_CHANGE_STATE,
    WM_TRANSIENT_FOR,
    UTF8_STRING,
    _NET_SUPPORTED,
    _NET_SUPPORTING_WM_CHECK,
    _NET_WM_NAME,
    _NET_CLIENT_LIST,
    _NET_CLIENT_LIST_STACKING,
    _NET_ACTIVE_WINDOW,
    _NET_NUMBER_OF_DESKTOPS,
    _NET_CURRENT_DESKTOP,
    _NET_DESKTOP_NAMES,
    _NET_DESKTOP_GEOMETRY,
    _NET_DESKTOP_VIEWPORT,
    _NET_WORKAREA,
    _NET_WM_DESKTOP,
    _NET_WM_MOVERESIZE,
    _DKDE_SNAP_REGION,
    _DKDE_COMP_ACTION,
    _NET_WM_STATE,
    _NET_WM_STATE_FULLSCREEN,
    _NET_WM_STATE_MAXIMIZED_VERT,
    _NET_WM_STATE_MAXIMIZED_HORZ,
    _NET_WM_STATE_HIDDEN,
    _NET_WM_STATE_DEMANDS_ATTENTION,
    _NET_WM_STATE_SKIP_TASKBAR,
    _NET_WM_STATE_ABOVE,
    _NET_WM_STATE_BELOW,
    _NET_WM_STATE_STICKY,
    _NET_WM_WINDOW_OPACITY,
    _NET_WM_WINDOW_TYPE,
    _NET_WM_WINDOW_TYPE_DOCK,
    _NET_WM_WINDOW_TYPE_DESKTOP,
    _NET_WM_WINDOW_TYPE_DIALOG,
    _NET_WM_WINDOW_TYPE_UTILITY,
    _NET_WM_WINDOW_TYPE_SPLASH,
    _NET_WM_WINDOW_TYPE_TOOLBAR,
    _NET_WM_WINDOW_TYPE_MENU,
    _NET_WM_WINDOW_TYPE_DROPDOWN_MENU,
    _NET_WM_WINDOW_TYPE_POPUP_MENU,
    _NET_WM_WINDOW_TYPE_TOOLTIP,
    _NET_WM_WINDOW_TYPE_NOTIFICATION,
    _NET_WM_WINDOW_TYPE_COMBO,
    _NET_WM_WINDOW_TYPE_DND,
    _NET_WM_STRUT,
    _NET_WM_STRUT_PARTIAL,
    _NET_CLOSE_WINDOW,
    _NET_FRAME_EXTENTS,
    _NET_REQUEST_FRAME_EXTENTS,
    _GTK_FRAME_EXTENTS,
    _MOTIF_WM_HINTS,
};

var atoms: [std.enums.values(Atom).len]c.xcb_atom_t = undefined;

fn atom(a: Atom) c.xcb_atom_t {
    return atoms[@intFromEnum(a)];
}

// ---- state ----------------------------------------------------------------------------------------------------

const Kind = enum { normal, dock, desktop, unmanaged };

const Client = struct {
    win: c.xcb_window_t,
    kind: Kind = .normal,
    /// The floating geometry (kept while tiled, so toggling back restores it).
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 640,
    h: i32 = 480,
    ws: u8 = 0,
    /// Which monitor it is on (an index into `monitors`).
    mon: u8 = 0,
    floating: bool = false,
    maximized: bool = false,
    fullscreen: bool = false,
    minimized: bool = false,
    /// Asked for by the client and kept in its state (a pop-up window that is not a task).
    skip_taskbar: bool = false,
    above: bool = false,
    below: bool = false,
    /// On every workspace.
    sticky: bool = false,
    /// The tab group it belongs to (0 = none): only the active member of a group is shown.
    group: u32 = 0,
    /// The window's own opacity (1 = opaque), as _NET_WM_WINDOW_OPACITY for a compositing manager to use.
    opacity: f32 = 1.0,
    /// Minimized by Show Desktop, so it can bring it back.
    desk_hidden: bool = false,
    /// Rolled up (the rollup action): only its top shows, `[windows] rollup-height` pixels of it.
    rolled: bool = false,
    /// What publishClientState last wrote (all ones: nothing yet), so unchanged state is not written again at every arrange.
    state_sig: u32 = 0xFFFFFFFF,
    /// WM_TRANSIENT_FOR: the window this one is a dialog of (0 = none), kept above it.
    transient_for: u32 = 0,
    /// WM_CLASS: the instance and the class, for the [[rules]].
    instance: []u8 = &.{},
    class: []u8 = &.{},
    /// Its size and place may be remembered for the next time the program opens (not a dialog).
    remember: bool = false,
    /// Where a snapped window was before it was snapped, for what is remembered when it closes: a window
    /// snapped to half the screen should not come back that size. Cleared when it is moved or resized by hand.
    unsnapped: ?layout.Rect = null,
    mapped: bool = false,
    /// UnmapNotify events caused by our own unmap calls, which are not the client leaving.
    ignore_unmap: u8 = 0,
    /// Size limits from WM_NORMAL_HINTS (0 = none).
    min_w: i32 = 0,
    min_h: i32 = 0,
    max_w: i32 = 0,
    max_h: i32 = 0,
    /// Resize increments and base size (a terminal grows by whole cells); 0 = none.
    inc_w: i32 = 0,
    inc_h: i32 = 0,
    base_w: i32 = 0,
    base_h: i32 = 0,
    /// The window drawn around it (title bar, resize edges) when it has no frame of its own; 0 = none.
    frame: c.xcb_window_t = 0,
    /// Outer size last given to the frame, for hit tests.
    fw: i32 = 0,
    fh: i32 = 0,
    /// Time of the last click on the title bar, to spot a double click.
    last_click: u32 = 0,
    /// The invisible margin a client-drawn window keeps round itself for its shadow and resize edges
    /// (_GTK_FRAME_EXTENTS). `x`, `y`, `w`, `h` are the window as seen, without it.
    margin: Margin = .{},
    /// Width of the border WM draws: windows that draw their own frame get none.
    border: u8 = 0,
    takes_delete: bool = false,
    takes_focus: bool = false,
    /// WM_HINTS says the window does not want the input focus set on it (it takes it itself, or never).
    no_input: bool = false,
    title: []u8 = &.{},
    /// Struts of a dock: left, right, top, bottom.
    strut: [4]u32 = .{ 0, 0, 0, 0 },
};

const Margin = struct {
    l: i32 = 0,
    r: i32 = 0,
    t: i32 = 0,
    b: i32 = 0,

    /// From _GTK_FRAME_EXTENTS (left, right, top, bottom); a number no shadow could be is cut down.
    fn read(v: []const u32) Margin {
        if (v.len < 4) return .{};
        return .{ .l = @intCast(@min(v[0], 512)), .r = @intCast(@min(v[1], 512)), .t = @intCast(@min(v[2], 512)), .b = @intCast(@min(v[3], 512)) };
    }

    /// The X window that shows `r`.
    fn around(m: Margin, r: layout.Rect) layout.Rect {
        return .{ .x = r.x - m.l, .y = r.y - m.t, .w = r.w + m.l + m.r, .h = r.h + m.t + m.b };
    }

    /// What is seen of the X window `r`.
    fn within(m: Margin, r: layout.Rect) layout.Rect {
        return .{ .x = r.x + m.l, .y = r.y + m.t, .w = @max(1, r.w - m.l - m.r), .h = @max(1, r.h - m.t - m.b) };
    }
};

test "a client's shadow margin is added for the X server and taken off again" {
    const m = Margin.read(&.{ 14, 14, 12, 16 });
    const seen: layout.Rect = .{ .x = 100, .y = 50, .w = 300, .h = 200 };
    try std.testing.expectEqual(layout.Rect{ .x = 86, .y = 38, .w = 328, .h = 228 }, m.around(seen));
    try std.testing.expectEqual(seen, m.within(m.around(seen)));
    try std.testing.expectEqual(Margin{}, Margin.read(&.{ 1, 2 }));
    try std.testing.expectEqual(@as(i32, 512), Margin.read(&.{ 4000000000, 0, 0, 0 }).l);
}

var conn: *c.xcb_connection_t = undefined;
var screen: *c.xcb_screen_t = undefined;
var root: c.xcb_window_t = 0;
var check_window: c.xcb_window_t = 0;

var clients: std.ArrayList(*Client) = .empty;
/// Bottom to top.
var stack: std.ArrayList(*Client) = .empty;
var focused: ?*Client = null;

var cfg: config.Config = .{};
/// dkde.toml's main switch over remembering windows; off, remember-geometry does nothing.
var window_memory = true;
/// Last size and place of each program's floating window (remember-geometry).
var remembered: geometry_mod.Memory = .{};
var remembered_loaded = false;
var ws_count: usize = 4;
var ws_current: u8 = 0;
var ws_policy: [9]layout.Policy = @splat(.floating);
var cascade_index: usize = 0;
const GroupRec = struct { id: u32, active: *Client };
var groups: std.ArrayList(GroupRec) = .empty;
var next_group: u32 = 1;
var tab_plates: std.ArrayList(c.xcb_window_t) = .empty;
var tab_sig: u64 = 0;
/// Opacify: the window the pointer is over.
var opacify_for: ?*Client = null;
var gesture_on = false;
var gesture_pts: std.ArrayList([2]f32) = .empty;
/// The most points one gesture keeps (about a minute of pointer motion).
const max_gesture_points = 8192;
var running = true;

const Binding = struct { mods: u8, sym: u32, keycode: u8, action: keys.Action };
var bindings: std.ArrayList(Binding) = .empty;
var super_pending = false;

const Drag = struct {
    client: *Client,
    resize: bool,
    start_x: i32,
    start_y: i32,
    orig: layout.Rect,
    /// -1, 0 or 1 per axis: which edge a resize pulls (0 moves the opposite one).
    sx: i32 = 1,
    sy: i32 = 1,
    /// A press on the title or an edge: the window leaves the tiling only once the pointer really moves, so a
    /// plain click (to focus it) leaves it where it is.
    pending: bool = false,
    /// The pointer has moved since the press: the window is being placed by hand.
    moved: bool = false,
};
var drag: ?Drag = null;

const log_prefix = "dkde-wm: ";

fn warn(comptime fmt: []const u8, args: anytype) void {
    var time_buf: [8]u8 = undefined;
    std.debug.print("{s} " ++ log_prefix ++ fmt ++ "\n", .{shared.developer.stamp(&time_buf)} ++ args);
}

/// What the window manager is doing: Settings > For developers ("Windows", or log level debug), or DKDE_DEBUG.
fn debugLog(comptime fmt: []const u8, args: anytype) void {
    shared.developer.log(.windows, "dkde-wm", fmt, args);
}

// ---- small helpers --------------------------------------------------------------------------------------------

fn findClient(win: c.xcb_window_t) ?*Client {
    for (clients.items) |cl| if (cl.win == win or (cl.frame != 0 and cl.frame == win)) return cl;
    return null;
}

fn findAny(win: c.xcb_window_t) ?*Client {
    return findClient(win);
}

/// Not minimized and on the desktop that is showing (it may still be a tab behind another).
fn onDesktop(cl: *const Client) bool {
    return (cl.ws == ws_current or cl.sticky) and !cl.minimized;
}

fn visible(cl: *const Client) bool {
    return onDesktop(cl) and groupShows(cl);
}

fn groupRec(id: u32) ?*GroupRec {
    for (groups.items) |*g| {
        if (g.id == id) return g;
    }
    return null;
}

/// Not in a tab group, or the group's shown tab.
fn groupShows(cl: *const Client) bool {
    if (cl.group == 0) return true;
    const g = groupRec(cl.group) orelse return true;
    return g.active == cl;
}

fn getProp(win: c.xcb_window_t, prop: c.xcb_atom_t, typ: c.xcb_atom_t, words: u32) ?*c.xcb_get_property_reply_t {
    const cookie = c.xcb_get_property(conn, 0, win, prop, typ, 0, words);
    return c.xcb_get_property_reply(conn, cookie, null);
}

fn propU32(reply: *c.xcb_get_property_reply_t) []const u32 {
    const len: usize = @intCast(c.xcb_get_property_value_length(reply));
    const ptr: [*]const u32 = @ptrCast(@alignCast(c.xcb_get_property_value(reply)));
    return ptr[0 .. len / 4];
}

fn setU32(win: c.xcb_window_t, prop: Atom, typ: c.xcb_atom_t, data: []const u32) void {
    _ = c.xcb_change_property(conn, c.XCB_PROP_MODE_REPLACE, win, atom(prop), typ, 32, @intCast(data.len), data.ptr);
}

fn setWindows(win: c.xcb_window_t, prop: Atom, list: []const u32) void {
    setU32(win, prop, c.XCB_ATOM_WINDOW, list);
}

fn setCardinal(win: c.xcb_window_t, prop: Atom, list: []const u32) void {
    setU32(win, prop, c.XCB_ATOM_CARDINAL, list);
}

/// The root window's size, kept up to date when the screen changes (XRandR).
var screen_w: i32 = 0;
var screen_h: i32 = 0;

fn screenRect() layout.Rect {
    return .{ .x = 0, .y = 0, .w = screen_w, .h = screen_h };
}

/// One monitor: its rectangle, and what is left of it after the panels on it.
const Monitor = struct { rect: layout.Rect, work: layout.Rect };

var monitors: [8]Monitor = undefined;
var monitor_count: usize = 0;

fn contains(r: layout.Rect, x: i32, y: i32) bool {
    return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
}

/// The monitor a rectangle is on: the one holding its centre, else the nearest to it.
fn monitorOf(r: layout.Rect) usize {
    const cx = r.x + @divFloor(r.w, 2);
    const cy = r.y + @divFloor(r.h, 2);
    var best: usize = 0;
    var best_d: i64 = std.math.maxInt(i64);
    for (monitors[0..monitor_count], 0..) |m, i| {
        if (contains(m.rect, cx, cy)) return i;
        const mx = m.rect.x + @divFloor(m.rect.w, 2);
        const my = m.rect.y + @divFloor(m.rect.h, 2);
        const d = @as(i64, cx - mx) * (cx - mx) + @as(i64, cy - my) * (cy - my);
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

fn clientRect(cl: *const Client) layout.Rect {
    return .{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h };
}

/// The monitor a client lives on, always a valid index.
fn monitorFor(cl: *const Client) usize {
    return @min(cl.mon, monitor_count - 1);
}

/// What panels reserve on `m`: the struts of the docks standing on it. A strut is measured from the edge of
/// the whole screen, so on a monitor that is not at that edge it only counts where it reaches into the monitor.
fn workAreaOf(m: layout.Rect) layout.Rect {
    var left: i32 = m.x;
    var right: i32 = m.x + m.w;
    var top: i32 = m.y;
    var bottom: i32 = m.y + m.h;
    for (clients.items) |cl| {
        if (cl.kind != .dock) continue;
        const dock_mon = monitorOf(clientRect(cl));
        if (dock_mon >= monitor_count or !std.meta.eql(monitors[dock_mon].rect, m)) continue;
        left = @max(left, strutWidth(cl.strut[0]));
        right = @min(right, screen_w - strutWidth(cl.strut[1]));
        top = @max(top, strutWidth(cl.strut[2]));
        bottom = @min(bottom, screen_h - strutWidth(cl.strut[3]));
    }
    // A panel can never take more than half of a monitor.
    left = @min(left, m.x + @divFloor(m.w, 2));
    right = @max(right, m.x + @divFloor(m.w, 2));
    top = @min(top, m.y + @divFloor(m.h, 2));
    bottom = @max(bottom, m.y + @divFloor(m.h, 2));
    return .{ .x = left, .y = top, .w = right - left, .h = bottom - top };
}

test "a panel's strut shrinks only the monitor it stands on" {
    monitors[0] = .{ .rect = .{ .x = 0, .y = 0, .w = 1000, .h = 600 }, .work = undefined };
    monitors[1] = .{ .rect = .{ .x = 1000, .y = 0, .w = 800, .h = 600 }, .work = undefined };
    monitor_count = 2;
    screen_w = 1800;
    screen_h = 600;
    defer monitor_count = 0;
    var dock: Client = .{ .win = 9, .kind = .dock, .x = 0, .y = 570, .w = 1000, .h = 30, .strut = .{ 0, 0, 0, 30 } };
    clients.clearRetainingCapacity();
    clients.append(gpa, &dock) catch unreachable;
    defer clients.clearRetainingCapacity();
    try std.testing.expectEqual(layout.Rect{ .x = 0, .y = 0, .w = 1000, .h = 570 }, workAreaOf(monitors[0].rect));
    try std.testing.expectEqual(layout.Rect{ .x = 1000, .y = 0, .w = 800, .h = 600 }, workAreaOf(monitors[1].rect));
    try std.testing.expectEqual(@as(usize, 1), monitorOf(.{ .x = 1200, .y = 100, .w = 100, .h = 100 }));
    try std.testing.expectEqual(@as(usize, 0), monitorOf(.{ .x = -500, .y = 100, .w = 100, .h = 100 }));
}

/// The first monitor's work area, for the one `_NET_WORKAREA` value EWMH has.
fn workArea() layout.Rect {
    return monitors[0].work;
}

/// Reads the monitors from RandR (just the screen when there is none) and works out each one's work area.
fn updateMonitors() void {
    monitor_count = 0;
    if (randr_event_base != null) {
        const res = c.xcb_randr_get_screen_resources_current_reply(conn, c.xcb_randr_get_screen_resources_current(conn, root), null);
        if (res) |r| {
            defer std.c.free(r);
            const crtcs = c.xcb_randr_get_screen_resources_current_crtcs(r)[0..@intCast(c.xcb_randr_get_screen_resources_current_crtcs_length(r))];
            for (crtcs) |crtc| {
                if (monitor_count == monitors.len) break;
                const info = c.xcb_randr_get_crtc_info_reply(conn, c.xcb_randr_get_crtc_info(conn, crtc, r.*.config_timestamp), null) orelse continue;
                defer std.c.free(info);
                if (info.*.mode == 0 or info.*.width == 0) continue;
                monitors[monitor_count] = .{ .rect = .{ .x = info.*.x, .y = info.*.y, .w = info.*.width, .h = info.*.height }, .work = undefined };
                monitor_count += 1;
            }
        }
    }
    if (monitor_count == 0) {
        monitors[0] = .{ .rect = .{ .x = 0, .y = 0, .w = screen_w, .h = screen_h }, .work = undefined };
        monitor_count = 1;
    }
    // Left to right, so monitor 0 is the leftmost (and a panel placed by position finds it).
    std.mem.sort(Monitor, monitors[0..monitor_count], {}, struct {
        fn less(_: void, a: Monitor, b: Monitor) bool {
            return if (a.rect.x != b.rect.x) a.rect.x < b.rect.x else a.rect.y < b.rect.y;
        }
    }.less);
    refreshWorkAreas();
    logMonitors();
}

/// One line per monitor, for bug reports: dkde-wm writes this at start and whenever the layout changes.
fn logMonitors() void {
    warn("screen {d}x{d}, {d} monitor(s){s}", .{ screen_w, screen_h, monitor_count, if (randr_event_base == null) " (no RandR)" else "" });
    for (monitors[0..monitor_count], 0..) |m, i| {
        warn("  monitor {d}: {d}x{d}+{d}+{d}, work area {d}x{d}+{d}+{d}", .{ i, m.rect.w, m.rect.h, m.rect.x, m.rect.y, m.work.w, m.work.h, m.work.x, m.work.y });
    }
}

fn refreshWorkAreas() void {
    for (monitors[0..monitor_count]) |*m| m.work = workAreaOf(m.rect);
}



fn clampSize(v: i32) u32 {
    return @intCast(std.math.clamp(v, 1, limit));
}

/// A position as the protocol's 16-bit field takes it. A window dragged from
/// near the edge of that range ends beyond it.
fn pos16(v: i32) i16 {
    return @intCast(std.math.clamp(v, std.math.minInt(i16), std.math.maxInt(i16)));
}

fn configure(win: c.xcb_window_t, r: layout.Rect) void {
    var values = [_]u32{ @bitCast(r.x), @bitCast(r.y), clampSize(r.w), clampSize(r.h), 0 };
    _ = c.xcb_configure_window(conn, win, c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y | c.XCB_CONFIG_WINDOW_WIDTH | c.XCB_CONFIG_WINDOW_HEIGHT | c.XCB_CONFIG_WINDOW_BORDER_WIDTH, &values);
}

/// The size a client accepts: `r` limited by its minimum and maximum.
fn fit(cl: *const Client, r: layout.Rect) layout.Rect {
    var out = r;
    // A program's limits are for its whole window, shadow margin included.
    const mw = cl.margin.l + cl.margin.r;
    const mh = cl.margin.t + cl.margin.b;
    if (cl.min_w > 0) out.w = @max(out.w, cl.min_w - mw);
    // A rolled up window is shorter than its program would let it be.
    if (cl.min_h > 0 and !cl.rolled) out.h = @max(out.h, cl.min_h - mh);
    if (cl.max_w > 0) out.w = @min(out.w, cl.max_w - mw);
    if (cl.max_h > 0) out.h = @min(out.h, cl.max_h - mh);
    // A window the user sizes freely grows by its own steps (whole terminal cells). Tiled and maximized windows
    // fill their space instead: a gap at the edge is worse than a partial cell.
    if (cl.floating and !cl.maximized and !cl.fullscreen) {
        // The base size counts from the minimum size when not given (ICCCM 4.1.2.3).
        const bw = if (cl.base_w > 0) cl.base_w else cl.min_w;
        const bh = if (cl.base_h > 0) cl.base_h else cl.min_h;
        if (cl.inc_w > 1 and out.w > bw) out.w = bw + @divTrunc(out.w - bw, cl.inc_w) * cl.inc_w;
        if (cl.inc_h > 1 and out.h > bh) out.h = bh + @divTrunc(out.h - bh, cl.inc_h) * cl.inc_h;
    }
    return out;
}

test "size hints limit a size both ways" {
    var cl: Client = .{ .win = 1, .min_w = 200, .min_h = 100, .max_w = 400, .max_h = 0 };
    const small = fit(&cl, .{ .x = 5, .y = 6, .w = 50, .h = 50 });
    try std.testing.expectEqual(@as(i32, 200), small.w);
    try std.testing.expectEqual(@as(i32, 100), small.h);
    try std.testing.expectEqual(@as(i32, 5), small.x);
    const big = fit(&cl, .{ .x = 0, .y = 0, .w = 900, .h = 900 });
    try std.testing.expectEqual(@as(i32, 400), big.w);
    try std.testing.expectEqual(@as(i32, 900), big.h);
}

fn outerWin(cl: *const Client) c.xcb_window_t {
    return if (cl.frame != 0) cl.frame else cl.win;
}

fn insetsOf(cl: *const Client) deco.Insets {
    if (cl.frame == 0) return .{ .l = 0, .r = 0, .t = 0, .b = 0 };
    return deco.insets(cl.maximized, cl.fullscreen);
}

var visual: ?*c.xcb_visualtype_t = null;
/// The accent colour, dark mode and font from dkde.toml.
var look: look_mod.Look = .{};

fn redrawFrame(cl: *Client) void {
    if (cl.frame == 0 or cl.fw <= 0) return;
    const v = visual orelse return;
    deco.draw(conn, v, cl.frame, cl.fw, cl.fh, cl.title, focused == cl, cl.maximized, &look);
}

/// Puts a window at `r` (its outer rectangle, frame included), within its size limits, and tells it.
fn place(cl: *Client, r0: layout.Rect) void {
    const ins = insetsOf(cl);
    // The size limits are the client's, so they apply inside the frame.
    const inner = fit(cl, .{ .x = r0.x, .y = r0.y, .w = r0.w - ins.l - ins.r, .h = r0.h - ins.t - ins.b });
    const outer: layout.Rect = .{ .x = inner.x, .y = inner.y, .w = inner.w + ins.l + ins.r, .h = inner.h + ins.t + ins.b };
    if (cl.frame != 0) {
        var fv = [_]u32{ @bitCast(outer.x), @bitCast(outer.y), clampSize(outer.w), clampSize(outer.h) };
        _ = c.xcb_configure_window(conn, cl.frame, c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y | c.XCB_CONFIG_WINDOW_WIDTH | c.XCB_CONFIG_WINDOW_HEIGHT, &fv);
        // No border of the client's own inside the frame (classic Xlib programs start with one): it would shift
        // the picture and overflow the frame.
        var cv = [_]u32{ @bitCast(ins.l), @bitCast(ins.t), clampSize(inner.w), clampSize(inner.h), 0 };
        _ = c.xcb_configure_window(conn, cl.win, c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y | c.XCB_CONFIG_WINDOW_WIDTH | c.XCB_CONFIG_WINDOW_HEIGHT | c.XCB_CONFIG_WINDOW_BORDER_WIDTH, &cv);
        sendConfigureNotify(cl, .{ .x = outer.x + ins.l, .y = outer.y + ins.t, .w = inner.w, .h = inner.h });
        const changed = cl.fw != outer.w or cl.fh != outer.h;
        cl.fw = outer.w;
        cl.fh = outer.h;
        if (changed) redrawFrame(cl);
        return;
    }
    const whole = cl.margin.around(outer);
    configure(cl.win, whole);
    sendConfigureNotify(cl, whole);
}

const border_focused: u32 = 0x3584e4;
const border_idle: u32 = 0x8a8a8a;

/// The frames show who has the focus, so they are drawn again when it moves.
fn paintBorders() void {
    for (clients.items) |cl| if (cl.kind == .normal and cl.frame != 0) redrawFrame(cl);
}

/// The ConfigureNotify event as the 32 bytes xcb_send_event reads (the struct is only 28).
fn configureNotifyEvent(win: c.xcb_window_t, r: layout.Rect) [32]u8 {
    var buf: [32]u8 align(4) = @splat(0);
    const ev: *c.xcb_configure_notify_event_t = @ptrCast(&buf);
    ev.response_type = c.XCB_CONFIGURE_NOTIFY;
    ev.event = win;
    ev.window = win;
    ev.x = pos16(r.x);
    ev.y = pos16(r.y);
    ev.width = @intCast(clampSize(r.w));
    ev.height = @intCast(clampSize(r.h));
    return buf;
}

test "the configure notify event is a whole 32-byte event, padding zero" {
    const buf = configureNotifyEvent(7, .{ .x = 5, .y = 6, .w = 100, .h = 50 });
    try std.testing.expectEqual(@as(usize, 32), buf.len);
    try std.testing.expect(@sizeOf(c.xcb_configure_notify_event_t) < buf.len);
    try std.testing.expectEqual(@as(u8, c.XCB_CONFIGURE_NOTIFY), buf[0]);
    for (buf[@sizeOf(c.xcb_configure_notify_event_t)..]) |b| try std.testing.expectEqual(@as(u8, 0), b);
}

/// Tells a client where it is, as ICCCM asks when we do not move it as it requested.
fn sendConfigureNotify(cl: *const Client, r: layout.Rect) void {
    var buf = configureNotifyEvent(cl.win, r);
    _ = c.xcb_send_event(conn, 0, cl.win, c.XCB_EVENT_MASK_STRUCTURE_NOTIFY, &buf);
}

fn sendClientMessage(win: c.xcb_window_t, typ: Atom, data0: u32, data1: u32) void {
    var ev: c.xcb_client_message_event_t = std.mem.zeroes(c.xcb_client_message_event_t);
    ev.response_type = c.XCB_CLIENT_MESSAGE;
    ev.format = 32;
    ev.window = win;
    ev.type = atom(typ);
    ev.data.data32[0] = data0;
    ev.data.data32[1] = data1;
    _ = c.xcb_send_event(conn, 0, win, c.XCB_EVENT_MASK_NO_EVENT, @ptrCast(&ev));
}

// ---- publishing what EWMH clients read ----------------------------------------------------------------------

/// The lists as last written: each write makes panels read every window again, so only a change is written.
var published_clients: std.ArrayList(u32) = .empty;
var published_stacking: std.ArrayList(u32) = .empty;
var lists_published = false;

fn publishList(prop: Atom, last: *std.ArrayList(u32), list: []const u32) void {
    if (lists_published and std.mem.eql(u32, last.items, list)) return;
    setWindows(root, prop, list);
    last.clearRetainingCapacity();
    last.appendSlice(gpa, list) catch {};
}

fn publishClientLists() void {
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    for (clients.items) |cl| {
        if (cl.kind == .normal) list.append(gpa, cl.win) catch {};
    }
    publishList(._NET_CLIENT_LIST, &published_clients, list.items);
    list.clearRetainingCapacity();
    for (stack.items) |cl| {
        if (cl.kind == .normal) list.append(gpa, cl.win) catch {};
    }
    publishList(._NET_CLIENT_LIST_STACKING, &published_stacking, list.items);
    lists_published = true;
}

fn publishActive() void {
    const active: u32 = if (focused) |f| f.win else 0;
    setWindows(root, ._NET_ACTIVE_WINDOW, &.{active});
}

fn publishDesktops() void {
    setCardinal(root, ._NET_NUMBER_OF_DESKTOPS, &.{@intCast(ws_count)});
    setCardinal(root, ._NET_CURRENT_DESKTOP, &.{ws_current});
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(gpa);
    for (0..ws_count) |i| names.print(gpa, "{d}\x00", .{i + 1}) catch {};
    _ = c.xcb_change_property(conn, c.XCB_PROP_MODE_REPLACE, root, atom(._NET_DESKTOP_NAMES), atom(.UTF8_STRING), 8, @intCast(names.items.len), names.items.ptr);
    const s = screenRect();
    setCardinal(root, ._NET_DESKTOP_GEOMETRY, &.{ @intCast(s.w), @intCast(s.h) });
    setCardinal(root, ._NET_DESKTOP_VIEWPORT, &.{ 0, 0 });
}

fn publishWorkArea() void {
    const a = workArea();
    var data: [36]u32 = undefined;
    for (0..9) |i| {
        data[i * 4 + 0] = @intCast(a.x);
        data[i * 4 + 1] = @intCast(a.y);
        data[i * 4 + 2] = @intCast(@max(a.w, 0));
        data[i * 4 + 3] = @intCast(@max(a.h, 0));
    }
    setCardinal(root, ._NET_WORKAREA, data[0 .. ws_count * 4]);
}

fn publishClientState(cl: *Client) void {
    // Writing a property makes the server tell every interested program (panels re-read the whole list): only
    // when something changed.
    var sig: u32 = @as(u32, cl.ws) << 8;
    if (cl.sticky) sig |= 1;
    if (cl.below) sig |= 2;
    if (cl.skip_taskbar) sig |= 4;
    if (cl.above) sig |= 8;
    if (cl.fullscreen) sig |= 16;
    if (cl.maximized) sig |= 32;
    if (cl.minimized) sig |= 64;
    if (cl.state_sig == sig) return;
    cl.state_sig = sig;
    var state: [8]u32 = undefined;
    var n: usize = 0;
    if (cl.sticky) {
        state[n] = atom(._NET_WM_STATE_STICKY);
        n += 1;
    }
    if (cl.below) {
        state[n] = atom(._NET_WM_STATE_BELOW);
        n += 1;
    }
    if (cl.skip_taskbar) {
        state[n] = atom(._NET_WM_STATE_SKIP_TASKBAR);
        n += 1;
    }
    if (cl.above) {
        state[n] = atom(._NET_WM_STATE_ABOVE);
        n += 1;
    }
    if (cl.fullscreen) {
        state[n] = atom(._NET_WM_STATE_FULLSCREEN);
        n += 1;
    }
    if (cl.maximized) {
        state[n] = atom(._NET_WM_STATE_MAXIMIZED_VERT);
        state[n + 1] = atom(._NET_WM_STATE_MAXIMIZED_HORZ);
        n += 2;
    }
    if (cl.minimized) {
        state[n] = atom(._NET_WM_STATE_HIDDEN);
        n += 1;
    }
    _ = c.xcb_change_property(conn, c.XCB_PROP_MODE_REPLACE, cl.win, atom(._NET_WM_STATE), c.XCB_ATOM_ATOM, 32, @intCast(n), &state);
    setCardinal(cl.win, ._NET_WM_DESKTOP, &.{if (cl.sticky) 0xFFFFFFFF else cl.ws});
    // ICCCM WM_STATE: 1 normal, 3 iconic.
    const wm_state = [_]u32{ if (cl.minimized) 3 else 1, 0 };
    _ = c.xcb_change_property(conn, c.XCB_PROP_MODE_REPLACE, cl.win, atom(.WM_STATE), atom(.WM_STATE), 32, 2, &wm_state);
}

// ---- layout ------------------------------------------------------------------------------------------------

fn tiledNow(cl: *const Client) bool {
    return cl.kind == .normal and visible(cl) and !cl.floating and !cl.maximized and !cl.fullscreen and ws_policy[cl.ws] == .tiling;
}

/// Places every window, shows those of this workspace and hides the rest.
fn arrange() void {
    refreshWorkAreas();
    const gap_cells = 128;
    var cells: [gap_cells]layout.Rect = undefined;
    var tiled: [gap_cells]*Client = undefined;
    // Each monitor tiles its own windows in its own work area.
    var placed: usize = 0;
    for (monitors[0..monitor_count], 0..) |m, mi| {
        var n: usize = 0;
        const start = placed;
        for (clients.items) |cl| {
            if (placed + n < gap_cells and monitorFor(cl) == mi and tiledNow(cl)) {
                tiled[placed + n] = cl;
                n += 1;
            }
        }
        // Nothing to tile here, which also covers every cell being in use.
        if (n == 0) continue;
        layout.tile(m.work, n, cfg.options, cells[start..][0..n]);
        placed += n;
    }
    const n = placed;

    for (clients.items) |cl| {
        // Unmanaged pop-ups belong to no desktop: they are not hidden with one.
        const show = cl.kind == .dock or cl.kind == .desktop or cl.kind == .unmanaged or visible(cl);
        if (show) {
            if (cl.kind == .normal) {
                var r: layout.Rect = .{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h };
                const mon = monitors[monitorFor(cl)];
                if (cl.fullscreen) {
                    r = mon.rect;
                } else if (cl.maximized) {
                    r = mon.work;
                } else if (tiledNow(cl)) {
                    for (tiled[0..n], 0..) |t, i| if (t == cl) {
                        r = cells[i];
                    };
                }
                if (cl.rolled and !cl.fullscreen) r.h = @min(r.h, @as(i32, @intCast(cfg.rollup_height)));
                place(cl, r);
            }
            if (!cl.mapped) {
                if (cl.frame != 0) _ = c.xcb_map_window(conn, cl.win);
                _ = c.xcb_map_window(conn, outerWin(cl));
                cl.mapped = true;
            }
        } else if (cl.mapped) {
            // Hiding a framed window unmaps the frame; its own unmap is announced for the frame, not the client.
            // A frameless client that has already unmapped itself produces no event for our unmap: counting one
            // would swallow its real unmap later.
            var will_unmap = true;
            if (cl.frame == 0) {
                if (c.xcb_get_window_attributes_reply(conn, c.xcb_get_window_attributes(conn, cl.win), null)) |a| {
                    will_unmap = a.*.map_state != c.XCB_MAP_STATE_UNMAPPED;
                    std.c.free(a);
                }
            }
            if (will_unmap) cl.ignore_unmap +|= 1;
            _ = c.xcb_unmap_window(conn, outerWin(cl));
            cl.mapped = false;
        }
        if (cl.kind == .normal) publishClientState(cl);
    }
    restack();
    publishWorkArea();
    paintBorders();
    updateTabUi();
    _ = c.xcb_flush(conn);
}

/// Applies `stack` to the server. The managed windows are stacked against each other, from the bottom: nothing
/// is raised to the top of the screen, so menus, tooltips and a locker (override-redirect windows, which are not
/// managed) stay above them.
fn restack() void {
    var order: std.ArrayList(u32) = .empty;
    defer order.deinit(gpa);
    var any_fullscreen = false;
    for (stack.items) |cl| {
        if (cl.kind == .normal and cl.fullscreen and visible(cl)) any_fullscreen = true;
    }
    for (clients.items) |cl| {
        if (cl.kind == .desktop) order.append(gpa, cl.win) catch return;
    }
    // A fullscreen window covers the panels.
    if (any_fullscreen) for (clients.items) |cl| {
        if (cl.kind == .dock) order.append(gpa, cl.win) catch return;
    };
    // Windows kept below the others, the others, then those that asked to stay on top (the Start menu).
    for ([_]Layer{ .below, .middle, .above }) |wanted| {
        for (stack.items) |cl| {
            if (cl.kind == .normal and visible(cl) and layerOf(cl.below, cl.above) == wanted) order.append(gpa, outerWin(cl)) catch return;
        }
    }
    if (!any_fullscreen) for (clients.items) |cl| {
        if (cl.kind == .dock) order.append(gpa, cl.win) catch return;
    };
    for (order.items, 0..) |win, i| {
        if (i == 0) {
            const v = [_]u32{c.XCB_STACK_MODE_BELOW};
            _ = c.xcb_configure_window(conn, win, c.XCB_CONFIG_WINDOW_STACK_MODE, &v);
        } else {
            const v = [_]u32{ order.items[i - 1], c.XCB_STACK_MODE_ABOVE };
            _ = c.xcb_configure_window(conn, win, c.XCB_CONFIG_WINDOW_SIBLING | c.XCB_CONFIG_WINDOW_STACK_MODE, &v);
        }
    }
    publishClientLists();
}

const Layer = enum { below, middle, above };

fn layerOf(below: bool, above: bool) Layer {
    return if (below) .below else if (above) .above else .middle;
}

// ---- focus --------------------------------------------------------------------------------------------------

fn raiseInStack(cl: *Client) void {
    for (stack.items, 0..) |s, i| if (s == cl) {
        _ = stack.orderedRemove(i);
        break;
    };
    stack.append(gpa, cl) catch {};
    raiseDialogs(cl, 0);
}

/// The dialogs of a window stay above it: raising the window raises them too, in their old order.
fn raiseDialogs(parent: *Client, depth: u8) void {
    if (depth > 4) return;
    var found: [16]*Client = undefined;
    var count: usize = 0;
    for (stack.items) |d| {
        if (d == parent or d.transient_for == 0 or d.transient_for != parent.win) continue;
        if (count == found.len) break;
        found[count] = d;
        count += 1;
    }
    for (found[0..count]) |d| {
        for (stack.items, 0..) |s, i| if (s == d) {
            _ = stack.orderedRemove(i);
            break;
        };
        stack.append(gpa, d) catch {};
        raiseDialogs(d, depth + 1);
    }
}

fn focusClient(cl: ?*Client) void {
    const target = cl orelse {
        focused = null;
        _ = c.xcb_set_input_focus(conn, c.XCB_INPUT_FOCUS_POINTER_ROOT, root, c.XCB_CURRENT_TIME);
        publishActive();
        _ = c.xcb_flush(conn);
        return;
    };
    if (target.kind != .normal) return;
    // A window that is not shown (another desktop, minimized) cannot take the focus: X refuses, and the
    // bookkeeping would name a window nobody sees.
    if (!onDesktop(target)) return;
    // Focusing a tab that is behind another brings it forward.
    if (target.group != 0) activateTab(target);
    if (!visible(target)) return;
    focused = target;
    raiseInStack(target);
    if (!target.no_input) _ = c.xcb_set_input_focus(conn, c.XCB_INPUT_FOCUS_POINTER_ROOT, target.win, c.XCB_CURRENT_TIME);
    if (target.takes_focus) sendClientMessage(target.win, .WM_PROTOCOLS, atom(.WM_TAKE_FOCUS), c.XCB_CURRENT_TIME);
    restack();
    publishActive();
    paintBorders();
    refreshOpacities();
    _ = c.xcb_flush(conn);
}

/// Focus without raising: what moving the pointer onto a window does when focus follows the mouse.
fn focusOnly(target: *Client) void {
    if (target.kind != .normal or focused == target) return;
    focused = target;
    if (!target.no_input) _ = c.xcb_set_input_focus(conn, c.XCB_INPUT_FOCUS_POINTER_ROOT, target.win, c.XCB_CURRENT_TIME);
    if (target.takes_focus) sendClientMessage(target.win, .WM_PROTOCOLS, atom(.WM_TAKE_FOCUS), c.XCB_CURRENT_TIME);
    publishActive();
    paintBorders();
    _ = c.xcb_flush(conn);
}

fn clientEventMask() u32 {
    const base: u32 = c.XCB_EVENT_MASK_PROPERTY_CHANGE;
    return if (cfg.focus_follows_mouse or cfg.effects.opacify) base | c.XCB_EVENT_MASK_ENTER_WINDOW else base;
}

/// The window that should have the focus on this workspace: the topmost visible one.
fn topVisible() ?*Client {
    var i = stack.items.len;
    while (i > 0) : (i -= 1) {
        const cl = stack.items[i - 1];
        if (cl.kind == .normal and visible(cl)) return cl;
    }
    return null;
}

fn focusTop() void {
    focusClient(topVisible());
}

// ---- managing windows ---------------------------------------------------------------------------------------

fn windowKind(win: c.xcb_window_t) struct { kind: Kind, float: bool } {
    const reply = getProp(win, atom(._NET_WM_WINDOW_TYPE), c.XCB_ATOM_ATOM, 16) orelse return .{ .kind = .normal, .float = false };
    defer std.c.free(reply);
    for (propU32(reply)) |t| {
        if (t == atom(._NET_WM_WINDOW_TYPE_DOCK)) return .{ .kind = .dock, .float = false };
        if (t == atom(._NET_WM_WINDOW_TYPE_DESKTOP)) return .{ .kind = .desktop, .float = false };
        if (t == atom(._NET_WM_WINDOW_TYPE_MENU) or t == atom(._NET_WM_WINDOW_TYPE_DROPDOWN_MENU) or t == atom(._NET_WM_WINDOW_TYPE_POPUP_MENU) or
            t == atom(._NET_WM_WINDOW_TYPE_TOOLTIP) or t == atom(._NET_WM_WINDOW_TYPE_NOTIFICATION) or t == atom(._NET_WM_WINDOW_TYPE_COMBO) or
            t == atom(._NET_WM_WINDOW_TYPE_DND)) return .{ .kind = .unmanaged, .float = false };
        if (t == atom(._NET_WM_WINDOW_TYPE_DIALOG) or t == atom(._NET_WM_WINDOW_TYPE_UTILITY) or t == atom(._NET_WM_WINDOW_TYPE_SPLASH) or
            t == atom(._NET_WM_WINDOW_TYPE_TOOLBAR)) return .{ .kind = .normal, .float = true };
    }
    return .{ .kind = .normal, .float = false };
}

/// A window title as valid UTF-8, which is all pango takes. Valid text is kept; text cut in the middle of a
/// character (`capped`: the read hit its limit) loses the broken tail; anything else is an ICCCM STRING, Latin-1.
fn titleToUtf8(alloc: std.mem.Allocator, bytes: []const u8, capped: bool) std.mem.Allocator.Error![]u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return alloc.dupe(u8, bytes);
    var cut: usize = 1;
    // Only a read that hit the cap can have been cut; a lone 0xE9 elsewhere is a Latin-1 letter.
    while (capped and cut <= 3 and cut <= bytes.len) : (cut += 1) {
        if (std.unicode.utf8ValidateSlice(bytes[0 .. bytes.len - cut])) return alloc.dupe(u8, bytes[0 .. bytes.len - cut]);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (bytes) |b| {
        if (b < 0x80) {
            try out.append(alloc, b);
        } else {
            try out.append(alloc, 0xC0 | (b >> 6));
            try out.append(alloc, 0x80 | (b & 0x3F));
        }
    }
    return out.toOwnedSlice(alloc);
}

test "titles reach pango as valid UTF-8" {
    const a = std.testing.allocator;
    const latin = try titleToUtf8(a, "caf\xe9", false);
    defer a.free(latin);
    try std.testing.expectEqualStrings("caf\xc3\xa9", latin);
    const cut = try titleToUtf8(a, "ab\xe2\x82", true);
    defer a.free(cut);
    try std.testing.expectEqualStrings("ab", cut);
    const ok = try titleToUtf8(a, "\xe2\x82\xac!", false);
    defer a.free(ok);
    try std.testing.expectEqualStrings("\xe2\x82\xac!", ok);
}

fn readTitle(cl: *Client) void {
    var reply = getProp(cl.win, atom(._NET_WM_NAME), atom(.UTF8_STRING), 256);
    if (reply == null or c.xcb_get_property_value_length(reply.?) == 0) {
        if (reply) |r| std.c.free(r);
        reply = getProp(cl.win, c.XCB_ATOM_WM_NAME, c.XCB_GET_PROPERTY_TYPE_ANY, 256);
    }
    const r = reply orelse return;
    defer std.c.free(r);
    const len: usize = @intCast(c.xcb_get_property_value_length(r));
    const ptr: [*]const u8 = @ptrCast(c.xcb_get_property_value(r));
    const copy = titleToUtf8(gpa, ptr[0..len], len >= 256 * 4) catch return;
    gpa.free(cl.title);
    cl.title = copy;
}

fn readProtocols(cl: *Client) void {
    cl.takes_delete = false;
    cl.takes_focus = false;
    cl.no_input = false;
    // WM_HINTS: flags, then the input field (only valid when flag bit 0 is set). Input False means the window
    // must not be handed the focus by SetInputFocus (ICCCM 4.1.7).
    if (getProp(cl.win, c.XCB_ATOM_WM_HINTS, c.XCB_ATOM_WM_HINTS, 2)) |h| {
        defer std.c.free(h);
        const v = propU32(h);
        if (v.len >= 2 and v[0] & 1 != 0 and v[1] == 0) cl.no_input = true;
    }
    const reply = getProp(cl.win, atom(.WM_PROTOCOLS), c.XCB_ATOM_ATOM, 32) orelse return;
    defer std.c.free(reply);
    for (propU32(reply)) |p| {
        if (p == atom(.WM_DELETE_WINDOW)) cl.takes_delete = true;
        if (p == atom(.WM_TAKE_FOCUS)) cl.takes_focus = true;
    }
}

/// WM_NORMAL_HINTS: the smallest and largest size the window allows.
fn readSizeHints(cl: *Client) void {
    cl.min_w = 0;
    cl.min_h = 0;
    cl.max_w = 0;
    cl.max_h = 0;
    cl.inc_w = 0;
    cl.inc_h = 0;
    cl.base_w = 0;
    cl.base_h = 0;
    const reply = getProp(cl.win, c.XCB_ATOM_WM_NORMAL_HINTS, c.XCB_ATOM_WM_SIZE_HINTS, 18) orelse return;
    defer std.c.free(reply);
    const v = propU32(reply);
    if (v.len < 9) return;
    const p_min_size: u32 = 1 << 4;
    const p_max_size: u32 = 1 << 5;
    if (v[0] & p_min_size != 0) {
        cl.min_w = sizeHint(v[5]);
        cl.min_h = sizeHint(v[6]);
    }
    if (v[0] & p_max_size != 0) {
        cl.max_w = sizeHint(v[7]);
        cl.max_h = sizeHint(v[8]);
    }
    // WM_SIZE_HINTS: flags, x, y, width, height, min w/h, max w/h, increment w/h, aspect (4), base w/h, gravity.
    const p_resize_inc: u32 = 1 << 6;
    const p_base_size: u32 = 1 << 8;
    if (v.len >= 11 and v[0] & p_resize_inc != 0) {
        cl.inc_w = sizeHint(v[9]);
        cl.inc_h = sizeHint(v[10]);
    }
    if (v.len >= 17 and v[0] & p_base_size != 0) {
        cl.base_w = sizeHint(v[15]);
        cl.base_h = sizeHint(v[16]);
    }
}

/// The widest a screen or a window can be said to be on X11. Every number from
/// a program is brought within this: whatever it sends, arithmetic on it and
/// its conversion to the protocol's 16 bits stay in range.
const limit = 32767;

/// A size a program asks for; 0 (none) for the -1 that some send.
fn sizeHint(v: u32) i32 {
    const signed: i32 = @bitCast(v);
    return std.math.clamp(signed, 0, limit);
}

/// A position a program sends, which may be negative.
fn coordinate(v: u32) i32 {
    const signed: i32 = @bitCast(v);
    return std.math.clamp(signed, -limit, limit);
}

/// The width of a strip a panel reserves.
fn strutWidth(v: u32) i32 {
    return @intCast(@min(v, limit));
}

test "numbers from programs are kept in range" {
    try std.testing.expectEqual(@as(i32, 0), sizeHint(0xFFFF_FFFF));
    try std.testing.expectEqual(@as(i32, limit), sizeHint(70000));
    try std.testing.expectEqual(@as(i32, 640), sizeHint(640));
    try std.testing.expectEqual(@as(i32, -limit), coordinate(0x8000_0000));
    try std.testing.expectEqual(@as(i32, -5), coordinate(@bitCast(@as(i32, -5))));
    try std.testing.expectEqual(@as(i32, limit), strutWidth(0xFFFF_FFFF));
    try std.testing.expectEqual(@as(i16, 32767), pos16(70000));
    try std.testing.expectEqual(@as(i16, -32768), pos16(-70000));
}

/// Windows that draw their own frame (GTK's client-side decorations, or Motif hints asking for none) get no
/// border from here; the rest get a thin one that shows which has the focus.
fn readBorder(cl: *Client) void {
    cl.border = 2;
    if (getProp(cl.win, atom(._GTK_FRAME_EXTENTS), c.XCB_ATOM_CARDINAL, 4)) |r| {
        defer std.c.free(r);
        if (propU32(r).len >= 4) cl.border = 0;
    }
    if (cl.border != 0) if (getProp(cl.win, atom(._MOTIF_WM_HINTS), atom(._MOTIF_WM_HINTS), 5)) |r| {
        defer std.c.free(r);
        const v = propU32(r);
        // flags, functions, decorations: bit 1 of the flags says the decorations field is set.
        if (v.len >= 3 and v[0] & 2 != 0 and v[2] == 0) cl.border = 0;
    };
}

/// Reads the shadow margin again; true when it changed. A window in our own frame has none.
fn readMargin(cl: *Client) bool {
    var now: Margin = .{};
    if (cl.frame == 0) if (getProp(cl.win, atom(._GTK_FRAME_EXTENTS), c.XCB_ATOM_CARDINAL, 4)) |r| {
        defer std.c.free(r);
        now = Margin.read(propU32(r));
    };
    if (std.meta.eql(now, cl.margin)) return false;
    cl.margin = now;
    return true;
}

fn readStruts(cl: *Client) void {
    cl.strut = .{ 0, 0, 0, 0 };
    if (getProp(cl.win, atom(._NET_WM_STRUT_PARTIAL), c.XCB_ATOM_CARDINAL, 12)) |r| {
        defer std.c.free(r);
        const v = propU32(r);
        if (v.len >= 4) {
            cl.strut = .{ v[0], v[1], v[2], v[3] };
            return;
        }
    }
    if (getProp(cl.win, atom(._NET_WM_STRUT), c.XCB_ATOM_CARDINAL, 4)) |r| {
        defer std.c.free(r);
        const v = propU32(r);
        if (v.len >= 4) cl.strut = .{ v[0], v[1], v[2], v[3] };
    }
}

fn grabClientButtons(win: c.xcb_window_t) void {
    // A click on a window focuses it; the click is then replayed to the window.
    const mask = c.XCB_EVENT_MASK_BUTTON_PRESS;
    _ = c.xcb_grab_button(conn, 1, win, @intCast(mask), c.XCB_GRAB_MODE_SYNC, c.XCB_GRAB_MODE_ASYNC, c.XCB_NONE, c.XCB_NONE, c.XCB_BUTTON_INDEX_ANY, c.XCB_MOD_MASK_ANY);
}

fn createFrame(cl: *Client) void {
    const f = c.xcb_generate_id(conn);
    const ins = deco.insets(false, false);
    const mask = c.XCB_EVENT_MASK_EXPOSURE | c.XCB_EVENT_MASK_BUTTON_PRESS | c.XCB_EVENT_MASK_BUTTON_RELEASE | c.XCB_EVENT_MASK_BUTTON_MOTION | c.XCB_EVENT_MASK_SUBSTRUCTURE_NOTIFY |
        // Inside a frame too, a program's own resize or map is a request to
        // the window manager, not something that simply happens.
        c.XCB_EVENT_MASK_SUBSTRUCTURE_REDIRECT;
    _ = c.xcb_create_window(conn, c.XCB_COPY_FROM_PARENT, f, root, pos16(cl.x), pos16(cl.y), @intCast(clampSize(cl.w + ins.l + ins.r)), @intCast(clampSize(cl.h + ins.t + ins.b)), 0, c.XCB_WINDOW_CLASS_INPUT_OUTPUT, c.XCB_COPY_FROM_PARENT, c.XCB_CW_EVENT_MASK, &[_]u32{mask});
    // The save-set, first: if this process ends in any way, a crash or kill -9 included, the X server moves
    // the window back to the root and shows it, instead of destroying it along with the frame.
    _ = c.xcb_change_save_set(conn, c.XCB_SET_MODE_INSERT, cl.win);
    _ = c.xcb_reparent_window(conn, cl.win, f, @intCast(ins.l), @intCast(ins.t));
    cl.frame = f;
    const extents = [_]u32{ @intCast(ins.l), @intCast(ins.r), @intCast(ins.t), @intCast(ins.b) };
    _ = c.xcb_change_property(conn, c.XCB_PROP_MODE_REPLACE, cl.win, atom(._NET_FRAME_EXTENTS), c.XCB_ATOM_CARDINAL, 32, 4, &extents);
}

/// WM_CLASS: "instance\0class\0".
fn readClass(cl: *Client) void {
    const r = getProp(cl.win, c.XCB_ATOM_WM_CLASS, c.XCB_GET_PROPERTY_TYPE_ANY, 128) orelse return;
    defer std.c.free(r);
    const len: usize = @intCast(c.xcb_get_property_value_length(r));
    const ptr: [*]const u8 = @ptrCast(c.xcb_get_property_value(r));
    const data = ptr[0..len];
    const first = std.mem.indexOfScalar(u8, data, 0) orelse data.len;
    const rest = if (first < data.len) data[first + 1 ..] else data[data.len..];
    const second = std.mem.indexOfScalar(u8, rest, 0) orelse rest.len;
    gpa.free(cl.instance);
    gpa.free(cl.class);
    cl.instance = gpa.dupe(u8, data[0..first]) catch &.{};
    cl.class = gpa.dupe(u8, rest[0..second]) catch &.{};
}

/// The rules that match the window by class, and where that says nothing by instance.
fn resolveRules(cl: *const Client) rules_mod.Rule {
    var r = rules_mod.resolve(cfg.rules, cl.class, cl.title);
    const i = rules_mod.resolve(cfg.rules, cl.instance, cl.title);
    inline for (.{ "floating", "workspace", "sticky", "above", "below", "maximized", "fullscreen", "opacity", "position", "x", "y", "width", "height" }) |f| {
        if (@field(r, f) == null) @field(r, f) = @field(i, f);
    }
    return r;
}

/// Opacity as _NET_WM_WINDOW_OPACITY (what compositing managers such as picom read); 1 removes it.
fn applyOpacity(cl: *Client) void {
    if (cl.kind != .normal) return;
    var v: f32 = cl.opacity;
    if (cfg.effects.trailfocus) {
        var rank: usize = 0;
        var i = stack.items.len;
        while (i > 0) : (i -= 1) {
            const o = stack.items[i - 1];
            if (o == cl) break;
            if (o.kind == .normal and visible(o)) rank += 1;
        }
        v *= @max(0.35, 1.0 - 0.17 * @as(f32, @floatFromInt(rank)));
    } else if (cfg.inactive_opacity < 1.0 and focused != cl) {
        v *= cfg.inactive_opacity;
    }
    if (opacified(cl)) v *= 0.28;
    for ([_]c.xcb_window_t{ cl.win, outerWin(cl) }) |w| {
        if (v >= 0.999) {
            _ = c.xcb_delete_property(conn, w, atom(._NET_WM_WINDOW_OPACITY));
        } else {
            const val: u32 = @intFromFloat(@max(0, v) * 4294967295.0);
            setCardinal(w, ._NET_WM_WINDOW_OPACITY, &.{val});
        }
    }
}

fn refreshOpacities() void {
    for (clients.items) |cl| applyOpacity(cl);
}

/// Opacify: the window is above the one the pointer is over, and covers part of it.
fn opacified(cl: *const Client) bool {
    if (!cfg.effects.opacify) return false;
    const h = opacify_for orelse return false;
    if (h == cl or !visible(h) or !visible(cl)) return false;
    var seen_h = false;
    for (stack.items) |o| {
        if (o == h) {
            seen_h = true;
            continue;
        }
        if (o == cl) {
            if (!seen_h) return false;
            const a = clientRect(cl);
            const b = clientRect(h);
            return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
        }
    }
    return false;
}

fn manage(win: c.xcb_window_t) void {
    if (findClient(win) != null) return;
    const geo_cookie = c.xcb_get_geometry(conn, win);
    const geo = c.xcb_get_geometry_reply(conn, geo_cookie, null) orelse return;
    defer std.c.free(geo);

    const info = windowKind(win);
    const cl = gpa.create(Client) catch return;
    cl.* = .{ .win = win, .kind = info.kind, .w = geo.*.width, .h = geo.*.height, .ws = ws_current };
    // A dock stays where it put itself; which monitor its strut reserves space on depends on this position.
    if (cl.kind == .dock) {
        cl.x = geo.*.x;
        cl.y = geo.*.y;
    }
    clients.append(gpa, cl) catch {
        gpa.destroy(cl);
        return;
    };

    switch (cl.kind) {
        .dock => {
            readStruts(cl);
            _ = c.xcb_change_window_attributes(conn, win, c.XCB_CW_EVENT_MASK, &[_]u32{c.XCB_EVENT_MASK_PROPERTY_CHANGE});
        },
        .desktop => {
            cl.x = 0;
            cl.y = 0;
            cl.w = screen_w;
            cl.h = screen_h;
            configure(win, screenRect());
        },
        .unmanaged => {
            _ = c.xcb_map_window(conn, win);
            cl.mapped = true;
        },
        .normal => {
            readTitle(cl);
            readClass(cl);
            readProtocols(cl);
            readSizeHints(cl);
            readBorder(cl);
            if (cl.border == 0) {
                _ = readMargin(cl);
                const seen = cl.margin.within(.{ .x = 0, .y = 0, .w = cl.w, .h = cl.h });
                cl.w = seen.w;
                cl.h = seen.h;
            }
            readInitialDesktop(cl);
            _ = c.xcb_change_window_attributes(conn, win, c.XCB_CW_EVENT_MASK, &[_]u32{clientEventMask()});
            grabClientButtons(win);
            // Dialogs, and windows that belong to another window, float.
            var transient: u32 = 0;
            if (getProp(win, atom(.WM_TRANSIENT_FOR), c.XCB_ATOM_WINDOW, 1)) |r| {
                defer std.c.free(r);
                if (propU32(r).len > 0) transient = propU32(r)[0];
            }
            cl.transient_for = transient;
            // A window that cannot change size is placed, not tiled.
            cl.floating = info.float or transient != 0 or (cl.min_w > 0 and cl.min_w == cl.max_w and cl.min_h == cl.max_h);
            if (cl.w < 80 or cl.h < 40) {
                cl.w = 640;
                cl.h = 480;
            }
            // New windows open on the monitor the pointer is on.
            var pointer_mon: usize = 0;
            var pointer_x: i32 = 0;
            var pointer_y: i32 = 0;
            if (c.xcb_query_pointer_reply(conn, c.xcb_query_pointer(conn, root), null)) |q| {
                defer std.c.free(q);
                pointer_x = q.*.root_x;
                pointer_y = q.*.root_y;
                pointer_mon = monitorOf(.{ .x = q.*.root_x, .y = q.*.root_y, .w = 1, .h = 1 });
            }
            const area = monitors[pointer_mon].work;
            // Where it asked to be, if it asked; otherwise cascaded.
            if (geo.*.x > 0 or geo.*.y > 0) {
                cl.x = geo.*.x;
                cl.y = geo.*.y;
            } else {
                const w = @min(cl.w, area.w);
                const h = @min(cl.h, area.h);
                switch (cfg.placement) {
                    .cascade => {
                        const p = layout.cascade(area, cascade_index);
                        cl.x = p.x;
                        cl.y = p.y;
                    },
                    .center => {
                        const p = place_mod.put(area, w, h, .center);
                        cl.x = p.x;
                        cl.y = p.y;
                    },
                    .smart => {
                        var others: [64]layout.Rect = undefined;
                        var n: usize = 0;
                        for (clients.items) |o| {
                            if (o != cl and o.kind == .normal and visible(o) and n < others.len) {
                                others[n] = clientRect(o);
                                n += 1;
                            }
                        }
                        const p = place_mod.smart(area, w, h, others[0..n]);
                        cl.x = p.x;
                        cl.y = p.y;
                    },
                    .pointer => {
                        cl.x = std.math.clamp(pointer_x - @divTrunc(w, 2), area.x, @max(area.x, area.x + area.w - w));
                        cl.y = std.math.clamp(pointer_y - @divTrunc(h, 2), area.y, @max(area.y, area.y + area.h - h));
                    },
                }
                cascade_index += 1;
            }
            cl.w = @min(cl.w, area.w);
            cl.h = @min(cl.h, area.h);
            // A program that draws no frame of its own gets one: a title bar with the three buttons.
            if (cl.border > 0) {
                cl.border = 0;
                createFrame(cl);
                const ins = deco.insets(false, false);
                cl.w += ins.l + ins.r;
                cl.h += ins.t + ins.b;
            }
            // A cascaded window that is wide or tall is pulled back inside the work area rather than hanging off it.
            cl.x = @max(area.x, @min(cl.x, area.x + area.w - cl.w));
            cl.y = @max(area.y, @min(cl.y, area.y + area.h - cl.h));
            // Where this program's window last was, unless a rule below says otherwise.
            cl.remember = transient == 0;
            if (cfg.remember_geometry and window_memory and cl.remember and (cl.floating or ws_policy[cl.ws] == .floating) and cl.instance.len > 0) {
                if (rememberedFor(cl.instance)) |e| {
                    const ins = insetsOf(cl);
                    const spot = geometry_mod.fit(.{ .x = e.x, .y = e.y, .w = e.w + ins.l + ins.r, .h = e.h + ins.t + ins.b }, area.x, area.y, area.w, area.h);
                    cl.x = spot.x;
                    cl.y = spot.y;
                    cl.w = spot.w;
                    cl.h = spot.h;
                }
            }
            // The [[rules]] for this window: what to do with it, and where it goes.
            {
                const rule = resolveRules(cl);
                if (rule.floating) |f| cl.floating = f;
                if (rule.workspace) |wsn| {
                    if (wsn < ws_count) cl.ws = wsn;
                }
                if (rule.sticky) |v| cl.sticky = v;
                if (rule.above) |v| {
                    cl.above = v;
                    if (v) cl.below = false;
                }
                if (rule.below) |v| {
                    cl.below = v;
                    if (v) cl.above = false;
                }
                if (rule.maximized) |v| cl.maximized = v;
                if (rule.fullscreen) |v| cl.fullscreen = v;
                if (rule.opacity) |v| cl.opacity = v;
                const ins = insetsOf(cl);
                if (rule.width) |v| cl.w = v + ins.l + ins.r;
                if (rule.height) |v| cl.h = v + ins.t + ins.b;
                if (rule.x) |v| cl.x = v;
                if (rule.y) |v| cl.y = v;
                if (rule.position) |pos| {
                    const p = place_mod.put(area, cl.w, cl.h, pos);
                    cl.x = p.x;
                    cl.y = p.y;
                }
                if (rule.x != null or rule.y != null or rule.position != null or rule.width != null or rule.height != null) cl.floating = true;
            }
            cl.mon = @intCast(monitorOf(clientRect(cl)));
            // A transient window goes where its parent is.
            if (transient != 0) if (findClient(transient)) |parent| {
                cl.ws = parent.ws;
            };
            // Initial state asked for by the client.
            if (getProp(win, atom(._NET_WM_STATE), c.XCB_ATOM_ATOM, 8)) |r| {
                defer std.c.free(r);
                for (propU32(r)) |s| {
                    if (s == atom(._NET_WM_STATE_SKIP_TASKBAR)) cl.skip_taskbar = true;
                    if (s == atom(._NET_WM_STATE_ABOVE)) cl.above = true;
                    if (s == atom(._NET_WM_STATE_FULLSCREEN)) cl.fullscreen = true;
                    if (s == atom(._NET_WM_STATE_MAXIMIZED_VERT) or s == atom(._NET_WM_STATE_MAXIMIZED_HORZ)) cl.maximized = true;
                }
            }
            stack.append(gpa, cl) catch {};
        },
    }
    arrange();
    if (cl.kind == .normal) focusClient(cl);
}

/// What a program asked for before mapping (EWMH lets it), or what we published before a restart: the
/// desktop, on every desktop, and below the rest. Read before the [[rules]], which override it.
fn readInitialDesktop(cl: *Client) void {
    if (getProp(cl.win, atom(._NET_WM_DESKTOP), c.XCB_ATOM_CARDINAL, 1)) |r| {
        defer std.c.free(r);
        if (r.*.format == 32 and propU32(r).len > 0) wantDesktop(cl, propU32(r)[0]);
    }
    if (getProp(cl.win, atom(._NET_WM_STATE), c.XCB_ATOM_ATOM, 8)) |r| {
        defer std.c.free(r);
        for (propU32(r)) |s| {
            if (s == atom(._NET_WM_STATE_STICKY)) cl.sticky = true;
            if (s == atom(._NET_WM_STATE_BELOW)) cl.below = true;
        }
    }
}

fn wantDesktop(cl: *Client, n: u32) void {
    if (n == 0xFFFFFFFF) {
        cl.sticky = true;
    } else if (n < ws_count) cl.ws = @intCast(n);
}

test "the desktop a window asks for is kept in range" {
    var cl: Client = .{ .win = 1 };
    wantDesktop(&cl, 2);
    try std.testing.expectEqual(@as(u8, 2), cl.ws);
    wantDesktop(&cl, 200);
    try std.testing.expectEqual(@as(u8, 2), cl.ws);
    wantDesktop(&cl, 0xFFFFFFFF);
    try std.testing.expect(cl.sticky);
}

fn memoryPath(buf: []u8) ?[:0]const u8 {
    if (std.c.getenv("XDG_STATE_HOME")) |d| return std.fmt.bufPrintSentinel(buf, "{s}/dkde/window-geometry", .{std.mem.span(d)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.local/state/dkde/window-geometry", .{std.mem.span(home)}, 0) catch null;
}

fn rememberedFor(instance: []const u8) ?geometry_mod.Entry {
    if (!remembered_loaded) {
        remembered_loaded = true;
        var buf: [1024]u8 = undefined;
        if (memoryPath(&buf)) |path| if (readFile(path)) |text| {
            defer gpa.free(text);
            remembered = geometry_mod.parse(gpa, text) catch .{};
        };
    }
    return remembered.get(instance);
}

/// Called as a window closes: keeps where a floating window was, for the next time its program opens.
fn rememberGeometry(cl: *const Client) void {
    if (!cfg.remember_geometry or !window_memory or !cl.remember or cl.kind != .normal) return;
    if (!cl.floating and ws_policy[cl.ws] != .floating) return;
    if (cl.maximized or cl.fullscreen or cl.instance.len == 0) return;
    _ = rememberedFor(cl.instance); // loads the file first
    const ins = insetsOf(cl);
    const spot: layout.Rect = cl.unsnapped orelse .{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h };
    const changed = remembered.put(gpa, cl.instance, .{ .x = spot.x, .y = spot.y, .w = spot.w - ins.l - ins.r, .h = spot.h - ins.t - ins.b }) catch false;
    if (!changed) return;
    var buf: [1024]u8 = undefined;
    const path = memoryPath(&buf) orelse return;
    const text = geometry_mod.format(gpa, &remembered) catch return;
    defer gpa.free(text);
    // The folder may not exist yet.
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| {
        var dir: [1024]u8 = undefined;
        @memcpy(dir[0..slash], path[0..slash]);
        dir[slash] = 0;
        _ = c.mkdir(@ptrCast(&dir), 0o755);
    }
    // Written beside the file and renamed over it: a stop or a full disk in between leaves the old list whole.
    var tmp_buf: [1032]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.tmp", .{path}, 0) catch return;
    const f = c.fopen(tmp.ptr, "wb") orelse return;
    const written = c.fwrite(text.ptr, 1, text.len, f);
    const closed = c.fclose(f);
    if (written != text.len or closed != 0 or c.rename(tmp.ptr, path.ptr) != 0) _ = c.unlink(tmp.ptr);
}

fn unmanage(cl: *Client) void {
    if (drag) |d| if (d.client == cl) {
        // The pointer is let go and the outline taken down with the window.
        _ = c.xcb_ungrab_pointer(conn, c.XCB_CURRENT_TIME);
        hideSnapPreview();
        drag = null;
    };
    for (clients.items, 0..) |x, i| if (x == cl) {
        _ = clients.orderedRemove(i);
        break;
    };
    for (stack.items, 0..) |x, i| if (x == cl) {
        _ = stack.orderedRemove(i);
        break;
    };
    leaveGroup(cl, true);
    if (opacify_for == cl) opacify_for = null;
    rememberGeometry(cl);
    gpa.free(cl.instance);
    gpa.free(cl.class);
    const was_focused = focused == cl;
    if (was_focused) focused = null;
    if (cl.frame != 0) {
        // The client goes back to the root if it is still there; the frame is ours to remove.
        _ = c.xcb_reparent_window(conn, cl.win, root, pos16(cl.x), pos16(cl.y));
        // Out of the save-set, or a window its program has withdrawn would reappear when we end.
        _ = c.xcb_change_save_set(conn, c.XCB_SET_MODE_DELETE, cl.win);
        _ = c.xcb_destroy_window(conn, cl.frame);
    }
    gpa.free(cl.title);
    gpa.destroy(cl);
    arrange();
    if (was_focused) focusTop();
    publishClientLists();
    _ = c.xcb_flush(conn);
}

fn closeClient(cl: *Client) void {
    if (cl.takes_delete) {
        sendClientMessage(cl.win, .WM_PROTOCOLS, atom(.WM_DELETE_WINDOW), c.XCB_CURRENT_TIME);
    } else {
        _ = c.xcb_kill_client(conn, cl.win);
    }
    _ = c.xcb_flush(conn);
}

// ---- workspaces ---------------------------------------------------------------------------------------------

fn switchWorkspace(n: usize) void {
    if (n >= ws_count or n == ws_current) return;
    ws_current = @intCast(n);
    setCardinal(root, ._NET_CURRENT_DESKTOP, &.{ws_current});
    arrange();
    focusTop();
}

fn moveToWorkspace(cl: *Client, n: usize) void {
    if (cl.kind != .normal) return;
    // "All desktops".
    if (n == 0xFFFFFFFF) {
        cl.sticky = true;
        syncGroup(cl);
        return arrange();
    }
    if (n >= ws_count) return;
    cl.sticky = false;
    cl.ws = @intCast(n);
    syncGroup(cl);
    arrange();
    if (focused == cl and !visible(cl)) focusTop();
}

/// A tab group lives on one desktop: the other tabs follow `cl`. Left behind they would be shown nowhere,
/// since the group's shown tab is elsewhere.
fn syncGroup(cl: *const Client) void {
    if (cl.group == 0) return;
    for (clients.items) |o| {
        if (o.group != cl.group) continue;
        o.ws = cl.ws;
        o.sticky = cl.sticky;
    }
}

test "the tabs of a group move between desktops together" {
    var a: Client = .{ .win = 1, .group = 7 };
    var b: Client = .{ .win = 2, .group = 7 };
    var other: Client = .{ .win = 3 };
    const before = clients;
    var list = [_]*Client{ &a, &b, &other };
    clients = .empty;
    clients.items = &list;
    clients.capacity = list.len;
    defer clients = before;
    a.ws = 2;
    a.sticky = true;
    syncGroup(&a);
    try std.testing.expectEqual(@as(u8, 2), b.ws);
    try std.testing.expect(b.sticky);
    try std.testing.expectEqual(@as(u8, 0), other.ws);
}

fn setMinimized(cl: *Client, on: bool) void {
    cl.minimized = on;
    // Done by hand now: show-desktop must not undo it.
    cl.desk_hidden = false;
    arrange();
    if (on and focused == cl) focusTop();
    if (!on) focusClient(cl);
}

fn activate(cl: *Client) void {
    if (cl.ws != ws_current and !cl.sticky) switchWorkspace(cl.ws);
    if (cl.minimized) {
        setMinimized(cl, false);
        return;
    }
    focusClient(cl);
}

fn toggleFloat(cl: *Client) void {
    cl.floating = !cl.floating;
    arrange();
}

// ---- tab groups ----------------------------------------------------------------------------------------------

fn groupMembers(id: u32, out: []*Client) usize {
    var n: usize = 0;
    for (clients.items) |cl| {
        if (cl.group == id and n < out.len) {
            out[n] = cl;
            n += 1;
        }
    }
    return n;
}

/// Makes `cl` the shown tab of its group; it takes the place of the one it replaces.
fn activateTab(cl: *Client) void {
    const g = groupRec(cl.group) orelse return;
    const old = g.active;
    if (old == cl) return;
    takePlace(cl, old);
    cl.floating = true;
    g.active = cl;
    arrange();
}

/// Puts `to` where `from` is, as big and in the same state: tabs of a group share one place.
fn takePlace(to: *Client, from: *const Client) void {
    to.x = from.x;
    to.y = from.y;
    to.w = from.w;
    to.h = from.h;
    to.floating = from.floating;
    to.maximized = from.maximized;
    to.fullscreen = from.fullscreen;
}

test "the next tab takes the place of the one that goes" {
    var shown: Client = .{ .win = 1, .x = 10, .y = 20, .w = 300, .h = 200, .floating = true, .maximized = true };
    var next: Client = .{ .win = 2, .x = 500, .fullscreen = true };
    takePlace(&next, &shown);
    try std.testing.expectEqual(@as(i32, 10), next.x);
    try std.testing.expectEqual(@as(i32, 300), next.w);
    try std.testing.expect(next.maximized and !next.fullscreen and next.floating);
}

/// Takes `cl` out of its group; a group of one is dissolved.
fn leaveGroup(cl: *Client, gone: bool) void {
    if (cl.group == 0) return;
    const id = cl.group;
    cl.group = 0;
    var rest: [32]*Client = undefined;
    const n = groupMembers(id, &rest);
    if (groupRec(id)) |rec| {
        // A shown tab that is closed leaves its place to the next. (Ungrouped by hand, both stay as they look.)
        if (gone and rec.active == cl and n > 0) takePlace(rest[0], cl);
        if (n <= 1) {
            for (rest[0..n]) |o| o.group = 0;
            for (groups.items, 0..) |g, i| {
                if (g.id == id) {
                    _ = groups.orderedRemove(i);
                    break;
                }
            }
        } else if (rec.active == cl) rec.active = rest[0];
    }
    arrange();
}

/// Super+G: group the window with the one below it into tabs, or take it out of its group.
fn toggleGroup() void {
    if (!cfg.effects.groups) return;
    const f = focused orelse return;
    if (f.group != 0) {
        leaveGroup(f, false);
        return;
    }
    var partner: ?*Client = null;
    var i = stack.items.len;
    while (i > 0) : (i -= 1) {
        const o = stack.items[i - 1];
        if (o != f and o.kind == .normal and visible(o)) {
            partner = o;
            break;
        }
    }
    const p = partner orelse return;
    if (p.group == 0) {
        const id = next_group;
        next_group += 1;
        groups.append(gpa, .{ .id = id, .active = p }) catch return;
        p.group = id;
    }
    f.group = p.group;
    f.ws = p.ws;
    f.sticky = p.sticky;
    activateTab(f);
    focusClient(f);
}

fn tabStep(dir: i32) void {
    const f = focused orelse return;
    if (f.group == 0) return;
    var members: [32]*Client = undefined;
    const n = groupMembers(f.group, &members);
    if (n < 2) return;
    var idx: usize = 0;
    for (members[0..n], 0..) |m, k| {
        if (m == f) idx = k;
    }
    const next = members[@intCast(@mod(@as(i64, @intCast(idx)) + dir, @as(i64, @intCast(n))))];
    activateTab(next);
    focusClient(next);
}

/// The coloured strips above the groups' windows (small windows of our own, as the snap outline uses).
fn updateTabUi() void {
    var sig: u64 = 1469598103934665603;
    for (groups.items) |g| {
        const cl = g.active;
        if (!visible(cl)) continue;
        var members: [32]*Client = undefined;
        const n = groupMembers(g.id, &members);
        for ([_]u64{ @bitCast(@as(i64, cl.x)), @bitCast(@as(i64, cl.y)), @bitCast(@as(i64, cl.w)), n, @intFromPtr(cl) }) |v| sig = (sig ^ v) *% 1099511628211;
    }
    if (sig == tab_sig) return;
    tab_sig = sig;
    for (tab_plates.items) |w| _ = c.xcb_destroy_window(conn, w);
    tab_plates.clearRetainingCapacity();
    for (groups.items) |g| {
        const cl = g.active;
        if (!visible(cl)) continue;
        var members: [32]*Client = undefined;
        const n = groupMembers(g.id, &members);
        if (n == 0) continue;
        const seg = @min(@as(i32, 96), @divTrunc(cl.w, @as(i32, @intCast(n))));
        for (members[0..n], 0..) |m, k| {
            const color: u32 = if (m == cl) color_hot else 0x73777f;
            const plate = newPlate(color, .{ .x = cl.x + @as(i32, @intCast(k)) * (seg + 2), .y = cl.y - 7, .w = seg, .h = 5 });
            _ = c.xcb_map_window(conn, plate);
            raise(plate);
            tab_plates.append(gpa, plate) catch {};
        }
    }
}

// ---- mouse gestures ---------------------------------------------------------------------------------------------

fn gestureAction(name: []const u8) ?keys.Action {
    for (cfg.gestures) |e| {
        if (std.mem.eql(u8, e.key, name)) return keys.parseAction(e.action);
    }
    for (gesture_mod.defaults) |e| {
        if (std.mem.eql(u8, e.name, name)) return keys.parseAction(e.action);
    }
    return null;
}

fn finishGesture() void {
    gesture_on = false;
    _ = c.xcb_ungrab_pointer(conn, c.XCB_CURRENT_TIME);
    _ = c.xcb_flush(conn);
    var buf: [8]u8 = undefined;
    const name = gesture_mod.classify(gesture_pts.items, &buf);
    gesture_pts.clearRetainingCapacity();
    if (name.len == 0) return;
    if (gestureAction(name)) |action| perform(action);
}

// ---- actions with no compositing here ----------------------------------------------------------------------------

var told_compositing = false;

/// The visual effects (zoom, filters, shelf, Scale, Expo ...) need something that composes the screen; dkde-wm does
/// not. dkde-xcomp is the compositing manager: it does zoom, filters, the lens and the pointer finder when asked
/// (see askCompositor); the others are not done on X11 yet.
fn needsCompositor() void {
    if (told_compositing) return;
    told_compositing = true;
    warn("that action is a visual effect that is not done on X11 yet (dkde-xcomp does zoom, filters, the lens and the pointer finder)", .{});
}

/// Asks the compositing manager (dkde-xcomp) for an effect, with a ClientMessage on the root window (which it
/// selects events on). Says so, once, when none is running.
fn askCompositor(req: shared.fx.Request) void {
    const sel_name = "_DKDE_XCOMP_S0";
    const sel = c.xcb_intern_atom_reply(conn, c.xcb_intern_atom(conn, 0, sel_name.len, sel_name), null) orelse return;
    const sel_atom = sel.*.atom;
    std.c.free(sel);
    const owner = c.xcb_get_selection_owner_reply(conn, c.xcb_get_selection_owner(conn, sel_atom), null) orelse return;
    const running_comp = owner.*.owner != 0;
    std.c.free(owner);
    if (!running_comp) {
        if (!told_compositing) {
            told_compositing = true;
            warn("that action is a visual effect: start dkde-xcomp (the compositing manager) for it", .{});
        }
        return;
    }
    var ev: c.xcb_client_message_event_t = std.mem.zeroes(c.xcb_client_message_event_t);
    ev.response_type = c.XCB_CLIENT_MESSAGE;
    ev.format = 32;
    ev.window = root;
    ev.type = atom(._DKDE_COMP_ACTION);
    ev.data.data32[0] = @intFromEnum(req);
    _ = c.xcb_send_event(conn, 0, root, c.XCB_EVENT_MASK_SUBSTRUCTURE_NOTIFY, @ptrCast(&ev));
    _ = c.xcb_flush(conn);
}

fn showDesktop() void {
    var any = false;
    for (clients.items) |cl| {
        if (cl.kind == .normal and visible(cl)) any = true;
    }
    if (any) {
        for (clients.items) |cl| {
            if (cl.kind == .normal and visible(cl)) {
                cl.desk_hidden = true;
                cl.minimized = true;
            }
        }
        arrange();
        focusTop();
        return;
    }
    var back: ?*Client = null;
    for (clients.items) |cl| {
        if (cl.desk_hidden) {
            cl.desk_hidden = false;
            cl.minimized = false;
            back = cl;
        }
    }
    arrange();
    if (back) |b| focusClient(b);
}

// ---- shortcuts ----------------------------------------------------------------------------------------------

var keysyms: ?*c.xcb_get_keyboard_mapping_reply_t = null;
var min_keycode: u8 = 8;
var max_keycode: u8 = 255;

fn loadKeyboard() void {
    const setup = c.xcb_get_setup(conn);
    min_keycode = setup.*.min_keycode;
    max_keycode = setup.*.max_keycode;
    const cookie = c.xcb_get_keyboard_mapping(conn, min_keycode, max_keycode - min_keycode + 1);
    if (keysyms) |k| std.c.free(k);
    keysyms = c.xcb_get_keyboard_mapping_reply(conn, cookie, null);
}

/// The key that produces `sym` (as its first symbol), or null.
fn keycodeFor(sym: u32) ?u8 {
    const k = keysyms orelse return null;
    const per: usize = k.*.keysyms_per_keycode;
    const table: [*]const u32 = c.xcb_get_keyboard_mapping_keysyms(k);
    // The first layout's symbols (columns 0 and 1) win; then the other layouts' (a shortcut named `t` still
    // finds its key when the first layout is Cyrillic and the second is Latin). Shortcuts are grabbed by key,
    // so any layout's symbol names the right key.
    var first_col: usize = 0;
    var last_col: usize = @min(per, 2);
    for (0..2) |_| {
        var code: usize = 0;
        while (code <= max_keycode - min_keycode) : (code += 1) {
            for (first_col..last_col) |col| if (table[code * per + col] == sym) return @intCast(code + min_keycode);
        }
        first_col = last_col;
        last_col = per;
    }
    return null;
}

fn symFor(keycode: u8) u32 {
    const k = keysyms orelse return 0;
    if (keycode < min_keycode) return 0;
    const per: usize = k.*.keysyms_per_keycode;
    const table: [*]const u32 = c.xcb_get_keyboard_mapping_keysyms(k);
    return table[(keycode - min_keycode) * per];
}

fn keysymNamed(name: []const u8) ?u32 {
    const z = gpa.dupeSentinel(u8, name, 0) catch return null;
    defer gpa.free(z);
    var sym = c.xkb_keysym_from_name(z.ptr, c.XKB_KEYSYM_NO_FLAGS);
    if (sym == c.XKB_KEY_NoSymbol) sym = c.xkb_keysym_from_name(z.ptr, c.XKB_KEYSYM_CASE_INSENSITIVE);
    return if (sym == c.XKB_KEY_NoSymbol) null else sym;
}

fn x11Mods(mods: u8) u16 {
    var m: u16 = 0;
    if (mods & keys.Mod.shift != 0) m |= c.XCB_MOD_MASK_SHIFT;
    if (mods & keys.Mod.ctrl != 0) m |= c.XCB_MOD_MASK_CONTROL;
    if (mods & keys.Mod.alt != 0) m |= c.XCB_MOD_MASK_1;
    if (mods & keys.Mod.logo != 0) m |= c.XCB_MOD_MASK_4;
    return m;
}

fn modsFromState(state: u16) u8 {
    var m: u8 = 0;
    if (state & c.XCB_MOD_MASK_SHIFT != 0) m |= keys.Mod.shift;
    if (state & c.XCB_MOD_MASK_CONTROL != 0) m |= keys.Mod.ctrl;
    if (state & c.XCB_MOD_MASK_1 != 0) m |= keys.Mod.alt;
    if (state & c.XCB_MOD_MASK_4 != 0) m |= keys.Mod.logo;
    return m;
}

/// Caps Lock and Num Lock must not stop a shortcut: each is grabbed with every combination of them.
const lock_variants = [_]u16{ 0, c.XCB_MOD_MASK_LOCK, c.XCB_MOD_MASK_2, c.XCB_MOD_MASK_LOCK | c.XCB_MOD_MASK_2 };

fn clearBindings() void {
    for (bindings.items) |b| {
        _ = c.xcb_ungrab_key(conn, b.keycode, root, c.XCB_MOD_MASK_ANY);
        if (b.action == .exec) gpa.free(b.action.exec);
    }
    bindings.clearRetainingCapacity();
}

fn addBinding(key_text: []const u8, action_text: []const u8) void {
    const pk = keys.parseKey(key_text) orelse return;
    const sym = keysymNamed(pk.name) orelse {
        warn("unknown key name in a shortcut: {s}", .{pk.name});
        return;
    };
    var action = keys.parseAction(action_text) orelse return;
    var i: usize = 0;
    while (i < bindings.items.len) {
        const b = bindings.items[i];
        if (b.mods == pk.mods and b.sym == sym) {
            if (b.action == .exec) gpa.free(b.action.exec);
            _ = bindings.orderedRemove(i);
        } else i += 1;
    }
    if (action == .none) return;
    const keycode = keycodeFor(sym) orelse return;
    if (action == .exec) action = .{ .exec = gpa.dupe(u8, action.exec) catch return };
    bindings.append(gpa, .{ .mods = pk.mods, .sym = sym, .keycode = keycode, .action = action }) catch {};
}

fn grabBindings() void {
    for (bindings.items) |b| {
        for (lock_variants) |extra| {
            _ = c.xcb_grab_key(conn, 1, root, x11Mods(b.mods) | extra, b.keycode, c.XCB_GRAB_MODE_ASYNC, c.XCB_GRAB_MODE_ASYNC);
        }
    }
    // From a clean slate: gestures may have been switched off since.
    _ = c.xcb_ungrab_button(conn, c.XCB_BUTTON_INDEX_ANY, root, c.XCB_MOD_MASK_ANY);
    if (cfg.effects.gestures) {
        for (lock_variants) |extra| {
            _ = c.xcb_grab_button(conn, 0, root, @intCast(c.XCB_EVENT_MASK_BUTTON_PRESS | c.XCB_EVENT_MASK_BUTTON_RELEASE), c.XCB_GRAB_MODE_ASYNC, c.XCB_GRAB_MODE_ASYNC, c.XCB_NONE, c.XCB_NONE, 3, @as(u16, c.XCB_MOD_MASK_4) | extra);
        }
    }
    // Alt + left button moves, Alt + right button resizes.
    const mask = c.XCB_EVENT_MASK_BUTTON_PRESS | c.XCB_EVENT_MASK_BUTTON_RELEASE | c.XCB_EVENT_MASK_BUTTON_MOTION;
    for ([_]u8{ 1, 3 }) |button| {
        for (lock_variants) |extra| {
            _ = c.xcb_grab_button(conn, 0, root, @intCast(mask), c.XCB_GRAB_MODE_ASYNC, c.XCB_GRAB_MODE_ASYNC, c.XCB_NONE, c.XCB_NONE, button, @as(u16, c.XCB_MOD_MASK_1) | extra);
        }
    }
    _ = c.xcb_flush(conn);
}

/// Whether a mapping change of `count` keys from `first` (`request` as in MappingNotify) can change which key a
/// shortcut is on.
fn mappingMoves(request: u8, first: u8, count: u8) bool {
    if (request == c.XCB_MAPPING_MODIFIER) return true;
    if (@as(usize, count) * 2 >= @as(usize, max_keycode -| min_keycode) + 1) return true;
    const end = @as(usize, first) + count;
    for (bindings.items) |b| if (b.keycode >= first and b.keycode < end) return true;
    return false;
}

test "one spare key changing does not move the shortcuts" {
    const saved_min = min_keycode;
    const saved_max = max_keycode;
    defer {
        min_keycode = saved_min;
        max_keycode = saved_max;
        bindings.clearRetainingCapacity();
        bindings.deinit(gpa);
        bindings = .empty;
    }
    min_keycode = 8;
    max_keycode = 255;
    try bindings.append(gpa, .{ .mods = 0, .sym = 0, .keycode = 133, .action = .none });
    try std.testing.expect(!mappingMoves(c.XCB_MAPPING_KEYBOARD, 200, 1));
    try std.testing.expect(mappingMoves(c.XCB_MAPPING_KEYBOARD, 133, 1));
    try std.testing.expect(mappingMoves(c.XCB_MAPPING_KEYBOARD, 8, 248));
    try std.testing.expect(mappingMoves(c.XCB_MAPPING_MODIFIER, 0, 0));
}

fn buildBindings(user: []const keys.Entry) void {
    clearBindings();
    for (keys.defaults) |d| addBinding(d.key, d.action);
    for (user) |e| addBinding(e.key, e.action);
    grabBindings();
}

/// A shortcut's command. Only dkde's own programs may write into our log.
fn execCommand(cmd: []const u8) void {
    if (std.mem.startsWith(u8, cmd, "dkde-")) return runCommand(cmd);
    const line = gpa.dupeSentinel(u8, cmd, 0) catch return;
    defer gpa.free(line);
    shared.detached.runQuiet(line);
}

fn runCommand(cmd: []const u8) void {
    const line = gpa.dupeSentinel(u8, cmd, 0) catch return;
    defer gpa.free(line);
    shared.detached.run(line);
}

fn cycle(forward: bool) void {
    // The bottom window of the workspace comes up (forward), or the one below the top.
    if (forward) {
        for (stack.items) |cl| if (cl.kind == .normal and visible(cl)) return focusClient(cl);
    } else {
        var seen: usize = 0;
        var i = stack.items.len;
        while (i > 0) : (i -= 1) {
            const cl = stack.items[i - 1];
            if (cl.kind != .normal or !visible(cl)) continue;
            seen += 1;
            if (seen == 2) return focusClient(cl);
        }
    }
}

/// The tiled windows on the focused window's monitor, in tiling order, with the cells they have now. Null
/// when the focused window is not tiled.
fn tileContext(tiled: *[128]*Client, cells: *[128]layout.Rect) ?struct { n: usize, from: usize } {
    const f = focused orelse return null;
    if (!tiledNow(f)) return null;
    const mi = monitorFor(f);
    var n: usize = 0;
    for (clients.items) |cl| {
        if (n < 128 and monitorFor(cl) == mi and tiledNow(cl)) {
            tiled[n] = cl;
            n += 1;
        }
    }
    layout.tile(monitors[mi].work, n, cfg.options, cells[0..n]);
    for (tiled[0..n], 0..) |t, i| if (t == f) return .{ .n = n, .from = i };
    return null;
}

fn swapTiled(a: *Client, b: *Client) void {
    var ia: ?usize = null;
    var ib: ?usize = null;
    for (clients.items, 0..) |cl, i| {
        if (cl == a) ia = i;
        if (cl == b) ib = i;
    }
    if (ia == null or ib == null) return;
    clients.items[ia.?] = b;
    clients.items[ib.?] = a;
    arrange();
}

fn tileFocus(dir: layout.Direction, swap: bool) void {
    var tiled: [128]*Client = undefined;
    var cells: [128]layout.Rect = undefined;
    const ctx = tileContext(&tiled, &cells) orelse return;
    const j = layout.neighbor(cells[0..ctx.n], ctx.from, dir, cfg.options.kind) orelse return;
    if (swap) swapTiled(tiled[ctx.from], tiled[j]) else focusClient(tiled[j]);
}

fn swapWithMaster() void {
    var tiled: [128]*Client = undefined;
    var cells: [128]layout.Rect = undefined;
    const ctx = tileContext(&tiled, &cells) orelse return;
    if (ctx.n < 2) return;
    swapTiled(tiled[ctx.from], if (ctx.from == 0) tiled[1] else tiled[0]);
}

fn perform(action: keys.Action) void {
    switch (action) {
        .none => {},
        .quit => running = false,
        .close => if (focused) |f| closeClient(f),
        .next_window => cycle(true),
        .prev_window => cycle(false),
        .maximize => if (focused) |f| {
            f.maximized = !f.maximized;
            f.fullscreen = false;
            arrange();
        },
        .fullscreen => if (focused) |f| {
            f.fullscreen = !f.fullscreen;
            arrange();
        },
        .float => if (focused) |f| toggleFloat(f),
        .toggle_layout => {
            ws_policy[ws_current] = ws_policy[ws_current].toggled();
            arrange();
        },
        .cycle_tile_layout => {
            cfg.options.kind = cfg.options.kind.next();
            arrange();
        },
        .focus_dir => |d| tileFocus(d, false),
        .swap_dir => |d| tileFocus(d, true),
        .swap_master => swapWithMaster(),
        .tile_grow, .tile_shrink => {
            cfg.options.master_ratio = layout.ratioChanged(cfg.options.master_ratio, if (action == .tile_grow) 0.05 else -0.05);
            arrange();
        },
        .workspace => |n| switchWorkspace(n),
        .workspace_prev => if (ws_current > 0) switchWorkspace(ws_current - 1),
        .workspace_next => switchWorkspace(ws_current + 1),
        .move_to_workspace => |n| if (focused) |f| moveToWorkspace(f, n),
        .move_to_prev => if (focused) |f| if (f.ws > 0) moveToWorkspace(f, f.ws - 1),
        .move_to_next => if (focused) |f| moveToWorkspace(f, f.ws + 1),
        .snap => |region| if (focused) |f| {
            const r = layout.regionRect(monitors[monitorFor(f)].work, region);
            if (f.unsnapped == null and !f.maximized) f.unsnapped = .{ .x = f.x, .y = f.y, .w = f.w, .h = f.h };
            f.x = r.x;
            f.y = r.y;
            f.w = r.w;
            f.h = r.h;
            f.floating = true;
            f.maximized = false;
            f.fullscreen = false;
            arrange();
        },
        .snap_step => |step| if (focused) |f| stepSnap(f, step),
        .put => |pos| if (focused) |f| {
            const r = place_mod.put(monitors[monitorFor(f)].work, f.w, f.h, pos);
            f.x = r.x;
            f.y = r.y;
            f.floating = true;
            f.maximized = false;
            f.fullscreen = false;
            arrange();
        },
        // Rolled up: the window is made `rollup-height` pixels high (the Wayland compositor crops it instead).
        .rollup => if (focused) |f| {
            if (f.kind == .normal and !f.fullscreen) {
                f.rolled = !f.rolled;
                arrange();
            }
        },
        .zoom_window => askCompositor(.zoom_window),
        .sticky => if (focused) |f| {
            f.sticky = !f.sticky;
            if (!f.sticky) f.ws = ws_current;
            syncGroup(f);
            arrange();
        },
        .above => if (focused) |f| {
            f.above = !f.above;
            if (f.above) f.below = false;
            arrange();
        },
        .below => if (focused) |f| {
            f.below = !f.below;
            if (f.below) f.above = false;
            arrange();
        },
        .show_desktop => showDesktop(),
        .opacity_up => if (focused) |f| {
            f.opacity = std.math.clamp(f.opacity + 0.1, 0.2, 1.0);
            applyOpacity(f);
            _ = c.xcb_flush(conn);
        },
        .opacity_down => if (focused) |f| {
            f.opacity = std.math.clamp(f.opacity - 0.1, 0.2, 1.0);
            applyOpacity(f);
            _ = c.xcb_flush(conn);
        },
        .group => toggleGroup(),
        .next_tab => tabStep(1),
        .prev_tab => tabStep(-1),
        .zoom_in => askCompositor(.zoom_in),
        .zoom_out => askCompositor(.zoom_out),
        .zoom_reset => askCompositor(.zoom_reset),
        .next_filter => askCompositor(.next_filter),
        .show_pointer => askCompositor(.show_pointer),
        .lens => askCompositor(.lens),
        .scale, .expo, .fire, .paint, .paint_clear, .shelf => needsCompositor(),
        .exec => |cmd| execCommand(cmd),
    }
}

// ---- pointer drags -----------------------------------------------------------------------------------------

/// Snapping while a window is dragged: a blue outline (four thin windows, since there is no compositing here)
/// shows where it will go, and at the top of the screen a card of layouts (as in Windows 11) to drop it on.
var snap_target: ?layout.Target = null;
var snap_bars: [4]c.xcb_window_t = .{ 0, 0, 0, 0 };
var overlay_on = false;
var overlay_box: layout.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
var overlay_card: c.xcb_window_t = 0;
var overlay_cells: [layout.snap_layouts.len]c.xcb_window_t = std.mem.zeroes([layout.snap_layouts.len]c.xcb_window_t);
var overlay_zones: [layout.snap_layouts.len][4]c.xcb_window_t = std.mem.zeroes([layout.snap_layouts.len][4]c.xcb_window_t);
var overlay_hover: ?layout.ZoneIndex = null;
var snap_hit: ?layout.ZoneIndex = null;
var snap_hit_mon: usize = 0;
/// The monitor the outline was drawn on: the drop lands there, not on the monitor the window's middle is on.
var snap_target_mon: usize = 0;

const color_card: u32 = 0x17171c;
const color_cell: u32 = 0x292930;
const color_zone: u32 = 0x8c919e;
const color_hot: u32 = 0x3584e4;

fn newPlate(color: u32, r: layout.Rect) c.xcb_window_t {
    const w = c.xcb_generate_id(conn);
    _ = c.xcb_create_window(conn, c.XCB_COPY_FROM_PARENT, w, root, pos16(r.x), pos16(r.y), @intCast(clampSize(r.w)), @intCast(clampSize(r.h)), 0, c.XCB_WINDOW_CLASS_INPUT_OUTPUT, screen.*.root_visual, c.XCB_CW_BACK_PIXEL | c.XCB_CW_OVERRIDE_REDIRECT, &[_]u32{ color, 1 });
    return w;
}

fn raise(w: c.xcb_window_t) void {
    _ = c.xcb_configure_window(conn, w, c.XCB_CONFIG_WINDOW_STACK_MODE, &[_]u32{c.XCB_STACK_MODE_ABOVE});
}

fn paint(w: c.xcb_window_t, color: u32) void {
    _ = c.xcb_change_window_attributes(conn, w, c.XCB_CW_BACK_PIXEL, &[_]u32{color});
    _ = c.xcb_clear_area(conn, 0, w, 0, 0, 0, 0);
}

fn destroyOverlay() void {
    if (overlay_card == 0) return;
    _ = c.xcb_destroy_window(conn, overlay_card);
    for (layout.snap_layouts, 0..) |l, i| {
        if (!layout.isShown(i)) continue;
        _ = c.xcb_destroy_window(conn, overlay_cells[i]);
        for (l, 0..) |_, j| _ = c.xcb_destroy_window(conn, overlay_zones[i][j]);
    }
    overlay_card = 0;
}

fn showOverlay(box: layout.Rect, hover: ?layout.ZoneIndex) void {
    if (overlay_card != 0 and !std.meta.eql(overlay_box, box)) destroyOverlay();
    if (overlay_card == 0) {
        const card = layout.overlayCard(box);
        overlay_card = newPlate(color_card, card);
        for (layout.snap_layouts, 0..) |l, i| {
            if (!layout.isShown(i)) continue;
            overlay_cells[i] = newPlate(color_cell, layout.overlayCell(card, i));
            for (l, 0..) |_, j| overlay_zones[i][j] = newPlate(color_zone, layout.overlayZone(card, i, j));
        }
        overlay_box = box;
        overlay_hover = null;
    }
    // Stacking order: card, then thumbnails, then zones; map and raise in that order.
    _ = c.xcb_map_window(conn, overlay_card);
    raise(overlay_card);
    for (layout.snap_layouts, 0..) |l, i| {
        if (!layout.isShown(i)) continue;
        _ = c.xcb_map_window(conn, overlay_cells[i]);
        raise(overlay_cells[i]);
        for (l, 0..) |_, j| {
            const w = overlay_zones[i][j];
            _ = c.xcb_map_window(conn, w);
            raise(w);
            const hot = if (hover) |h| h.i == i and h.j == j else false;
            paint(w, if (hot) color_hot else color_zone);
        }
    }
    overlay_hover = hover;
}

fn hideOverlay() void {
    if (overlay_card == 0) return;
    _ = c.xcb_unmap_window(conn, overlay_card);
    for (layout.snap_layouts, 0..) |l, i| {
        if (!layout.isShown(i)) continue;
        _ = c.xcb_unmap_window(conn, overlay_cells[i]);
        for (l, 0..) |_, j| _ = c.xcb_unmap_window(conn, overlay_zones[i][j]);
    }
}

fn snapBar(i: usize, r: layout.Rect) void {
    if (snap_bars[i] == 0) snap_bars[i] = newPlate(color_hot, r);
    _ = c.xcb_configure_window(conn, snap_bars[i], c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y | c.XCB_CONFIG_WINDOW_WIDTH | c.XCB_CONFIG_WINDOW_HEIGHT | c.XCB_CONFIG_WINDOW_STACK_MODE, &[_]u32{ @bitCast(r.x), @bitCast(r.y), @intCast(@max(r.w, 1)), @intCast(@max(r.h, 1)), c.XCB_STACK_MODE_ABOVE });
    _ = c.xcb_map_window(conn, snap_bars[i]);
}

fn hideSnapPreview() void {
    snap_target = null;
    overlay_on = false;
    for (snap_bars) |w| if (w != 0) {
        _ = c.xcb_unmap_window(conn, w);
    };
    hideOverlay();
}

fn targetRect(target: layout.Target, mon: usize) layout.Rect {
    const work = monitors[mon].work;
    return switch (target) {
        .region => |region| layout.regionRect(work, region),
        .maximize => work,
    };
}

fn updateSnapPreview(root_x: i32, root_y: i32) void {
    if (!cfg.edge_snap) return;
    const mon = monitorOf(.{ .x = root_x, .y = root_y, .w = 1, .h = 1 });
    const box = monitors[mon].rect;
    const drop = layout.dropTarget(box, root_x, root_y, overlay_on, cfg.snap_layouts);
    const hover = layout.overlayZoneAt(box, root_x, root_y);
    if (drop.overlay) showOverlay(box, hover) else if (overlay_on) hideOverlay();
    overlay_on = drop.overlay;
    snap_hit = if (drop.overlay) hover else null;
    snap_hit_mon = mon;
    const target = drop.target orelse {
        snap_target = null;
        for (snap_bars) |w| if (w != 0) {
            _ = c.xcb_unmap_window(conn, w);
        };
        _ = c.xcb_flush(conn);
        return;
    };
    if (snap_target == null or !std.meta.eql(snap_target.?, target)) {
        snap_target = target;
        snap_target_mon = mon;
        const r = targetRect(target, mon);
        const t: i32 = 4;
        snapBar(0, .{ .x = r.x, .y = r.y, .w = r.w, .h = t });
        snapBar(1, .{ .x = r.x, .y = r.y + r.h - t, .w = r.w, .h = t });
        snapBar(2, .{ .x = r.x, .y = r.y, .w = t, .h = r.h });
        snapBar(3, .{ .x = r.x + r.w - t, .y = r.y, .w = t, .h = r.h });
        // The card stays above the outline.
        if (drop.overlay) showOverlay(box, hover);
    }
    _ = c.xcb_flush(conn);
}

/// The button was let go: a dragged window dropped on a screen edge or a layout zone snaps there.
fn finishDrag() void {
    _ = c.xcb_ungrab_pointer(conn, c.XCB_CURRENT_TIME);
    defer drag = null;
    const hit = snap_hit;
    const hit_mon = snap_hit_mon;
    defer hideSnapPreview();
    const d = drag orelse return;
    // Where it was before any snapping, kept if it is snapped again; a hand-placed window forgets it.
    const before: layout.Rect = d.client.unsnapped orelse d.orig;
    if (d.moved) d.client.unsnapped = null;
    const target = snap_target orelse return;
    if (d.resize) return;
    // A monitor unplugged during the drag: the outline pointed at one that is gone.
    if (snap_target_mon >= monitor_count) return;
    const cl = d.client;
    cl.mon = @intCast(snap_target_mon);
    switch (target) {
        .region => {
            const r = targetRect(target, snap_target_mon);
            if (!cl.maximized) cl.unsnapped = before;
            cl.x = r.x;
            cl.y = r.y;
            cl.w = r.w;
            cl.h = r.h;
            cl.floating = true;
            cl.maximized = false;
        },
        .maximize => cl.maximized = true,
    }
    cl.fullscreen = false;
    arrange();
    // Dropped on a zone of the layout card: the other windows are offered for the zones still empty.
    if (hit) |h| {
        if (hit_mon >= monitor_count) return;
        const m = monitors[hit_mon];
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "dkde-snap --assist {d},{d},{d},{d},{d},{d}", .{ h.i, h.j, m.work.x - m.rect.x, m.work.y - m.rect.y, m.work.w, m.work.h }) catch return;
        runCommand(line);
    }
}


/// Super+arrow as in Windows 11 (`layout.snapStep` says what comes next).
fn stepSnap(f: *Client, step: layout.Step) void {
    const work = monitors[monitorFor(f)].work;
    switch (layout.snapStep(work, .{ .x = f.x, .y = f.y, .w = f.w, .h = f.h }, f.maximized, step)) {
        .none => {},
        .region => |region| {
            const r = layout.regionRect(work, region);
            if (f.unsnapped == null and !f.maximized) f.unsnapped = .{ .x = f.x, .y = f.y, .w = f.w, .h = f.h };
            f.x = r.x;
            f.y = r.y;
            f.w = r.w;
            f.h = r.h;
            f.floating = true;
            f.maximized = false;
            f.fullscreen = false;
            arrange();
        },
        .maximize => {
            if (f.unsnapped == null and !f.maximized) f.unsnapped = .{ .x = f.x, .y = f.y, .w = f.w, .h = f.h };
            f.floating = true;
            f.maximized = true;
            f.fullscreen = false;
            arrange();
        },
        .restore => {
            if (f.maximized) {
                f.maximized = false;
            } else if (f.unsnapped) |u| {
                f.x = u.x;
                f.y = u.y;
                f.w = u.w;
                f.h = u.h;
                f.unsnapped = null;
            }
            arrange();
        },
    }
}

/// A snapped window that is taken by its title gets back the size it had before, under the pointer where it was held
/// (as in Windows), instead of staying half a screen wide.
fn leaveSnap(cl: *Client, root_x: i32) void {
    const u = cl.unsnapped orelse return;
    cl.unsnapped = null;
    if (cl.maximized or cl.w <= 0) return;
    const dx: i64 = @as(i64, root_x) - cl.x;
    const held: f64 = std.math.clamp(@as(f64, @floatFromInt(dx)) / @as(f64, @floatFromInt(cl.w)), 0.0, 1.0);
    cl.w = u.w;
    cl.h = u.h;
    cl.x = root_x - @as(i32, @intFromFloat(held * @as(f64, @floatFromInt(@max(u.w, 0)))));
}

/// Alt + button on a window: left moves, right resizes from the nearest corner.
fn beginDrag(ev: *const c.xcb_button_press_event_t) void {
    const cl = findClient(ev.child) orelse return;
    if (cl.kind != .normal or cl.fullscreen) return;
    const resize = ev.detail == 3;
    var sx: i32 = 1;
    var sy: i32 = 1;
    if (resize) {
        // Pull the corner nearest the pointer.
        const px = ev.root_x - cl.x;
        const py = ev.root_y - cl.y;
        sx = if (px < @divFloor(cl.w, 2)) -1 else 1;
        sy = if (py < @divFloor(cl.h, 2)) -1 else 1;
    }
    startDrag(cl, ev.root_x, ev.root_y, resize, sx, sy);
}

/// Begins moving (or resizing, pulling the edges `sx` and `sy` point to) a window.
fn startDrag(cl: *Client, root_x: i32, root_y: i32, resize: bool, sx: i32, sy: i32) void {
    focusClient(cl);
    untile(cl);
    if (!resize) leaveSnap(cl, root_x);
    drag = .{ .client = cl, .resize = resize, .start_x = root_x, .start_y = root_y, .orig = .{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h }, .sx = sx, .sy = sy };
}

/// The same for a press on the frame: nothing changes until the pointer has moved a few pixels.
fn startDragLazy(cl: *Client, root_x: i32, root_y: i32, resize: bool, sx: i32, sy: i32) void {
    if (cl.floating and !cl.maximized) return startDrag(cl, root_x, root_y, resize, sx, sy);
    focusClient(cl);
    drag = .{ .client = cl, .resize = resize, .start_x = root_x, .start_y = root_y, .orig = .{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h }, .sx = sx, .sy = sy, .pending = true };
}

/// A window the user drags is the user's to place: it leaves the tiling.
fn untile(cl: *Client) void {
    if (!cl.floating or cl.maximized) {
        var r: layout.Rect = .{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h };
        const geo = c.xcb_get_geometry_reply(conn, c.xcb_get_geometry(conn, outerWin(cl)), null);
        if (geo) |g| {
            defer std.c.free(g);
            r = .{ .x = g.*.x, .y = g.*.y, .w = g.*.width, .h = g.*.height };
            if (cl.frame == 0) r = cl.margin.within(r);
        }
        cl.x = r.x;
        cl.y = r.y;
        cl.w = r.w;
        cl.h = r.h;
        cl.floating = true;
        cl.maximized = false;
        arrange();
    }
}

/// A click on a frame: the buttons act, the title bar moves (a double click maximizes), the edges resize.
fn onFramePress(cl: *Client, ev: *const c.xcb_button_press_event_t) void {
    if (ev.detail != 1) return;
    focusClient(cl);
    const what = deco.hit(cl.fw, cl.fh, ev.event_x, ev.event_y, cl.maximized);
    switch (what) {
        .close => closeClient(cl),
        .minimize => setMinimized(cl, true),
        .maximize => {
            cl.maximized = !cl.maximized;
            cl.fullscreen = false;
            arrange();
        },
        .title => {
            // Two presses within 400 ms: maximize or restore.
            if (cl.last_click != 0 and ev.time -% cl.last_click < 400) {
                cl.last_click = 0;
                cl.maximized = !cl.maximized;
                arrange();
            } else {
                cl.last_click = ev.time;
                if (!cl.maximized) startDragLazy(cl, ev.root_x, ev.root_y, false, 0, 0);
            }
        },
        .left => startDragLazy(cl, ev.root_x, ev.root_y, true, -1, 0),
        .right => startDragLazy(cl, ev.root_x, ev.root_y, true, 1, 0),
        .bottom => startDragLazy(cl, ev.root_x, ev.root_y, true, 0, 1),
        .bottom_left => startDragLazy(cl, ev.root_x, ev.root_y, true, -1, 1),
        .bottom_right => startDragLazy(cl, ev.root_x, ev.root_y, true, 1, 1),
        .none => {},
    }
}

fn dragMotion(root_x: i32, root_y: i32) void {
    var d = drag orelse return;
    const cl = d.client;
    if (d.pending) {
        if (@abs(root_x - d.start_x) < 4 and @abs(root_y - d.start_y) < 4) return;
        untile(cl);
        if (!d.resize) leaveSnap(cl, root_x);
        // The window now has its own place: the drag goes on from where the pointer is.
        d.pending = false;
        d.start_x = root_x;
        d.start_y = root_y;
        d.orig = .{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h };
        drag = d;
    }
    const dx = root_x - d.start_x;
    const dy = root_y - d.start_y;
    if (!d.moved and (dx != 0 or dy != 0)) {
        d.moved = true;
        drag = d;
    }
    if (!d.resize) {
        cl.x = d.orig.x + dx;
        cl.y = d.orig.y + dy;
        if (cfg.snap_windows) {
            // Meet the edges of the screen and of other windows.
            var others: [64]layout.Rect = undefined;
            var n: usize = 0;
            for (clients.items) |o| {
                if (o != cl and o.kind == .normal and visible(o) and n < others.len) {
                    others[n] = clientRect(o);
                    n += 1;
                }
            }
            const meet = place_mod.magnet(.{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h }, monitors[monitorFor(cl)].work, others[0..n], 14);
            cl.x = meet.x;
            cl.y = meet.y;
        }
    } else {
        const min: i32 = 80;
        var nx = d.orig.x;
        var ny = d.orig.y;
        var nw = d.orig.w;
        var nh = d.orig.h;
        // -1 pulls the left or top edge, 1 the right or bottom, 0 leaves that axis alone.
        if (d.sx < 0) {
            nw = @max(min, d.orig.w - dx);
            nx = d.orig.x + (d.orig.w - nw);
        } else if (d.sx > 0) nw = @max(min, d.orig.w + dx);
        if (d.sy < 0) {
            nh = @max(min, d.orig.h - dy);
            ny = d.orig.y + (d.orig.h - nh);
        } else if (d.sy > 0) nh = @max(min, d.orig.h + dy);
        // The size the window will really get (limits, whole cells): a left or top edge that is pulled must keep
        // the opposite edge still, which the unfitted size would not.
        const ins = insetsOf(cl);
        const fitted = fit(cl, .{ .x = 0, .y = 0, .w = nw - ins.l - ins.r, .h = nh - ins.t - ins.b });
        nw = fitted.w + ins.l + ins.r;
        nh = fitted.h + ins.t + ins.b;
        if (d.sx < 0) nx = d.orig.x + (d.orig.w - nw);
        if (d.sy < 0) ny = d.orig.y + (d.orig.h - nh);
        cl.x = nx;
        cl.y = ny;
        cl.w = nw;
        cl.h = nh;
    }
    place(cl, .{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h });
    if (!d.resize) updateSnapPreview(root_x, root_y);
    // Dragged onto another monitor: it belongs to that one now (tiling and maximizing follow).
    cl.mon = @intCast(monitorOf(clientRect(cl)));
    _ = c.xcb_flush(conn);
}

// ---- events -------------------------------------------------------------------------------------------------

fn onMapRequest(ev: *const c.xcb_map_request_event_t) void {
    // A window already looked after that asks to be shown wants to come back
    // from being minimized.
    if (findClient(ev.window)) |cl| {
        if (cl.minimized) setMinimized(cl, false);
        return;
    }
    manage(ev.window);
}

/// Records what a dock asked for, so `workAreaOf` keeps judging its monitor from where it really is.
fn dockConfigured(cl: *Client, mask: u16, x: i32, y: i32, w: u32, h: u32) void {
    if (mask & c.XCB_CONFIG_WINDOW_X != 0) cl.x = x;
    if (mask & c.XCB_CONFIG_WINDOW_Y != 0) cl.y = y;
    if (mask & c.XCB_CONFIG_WINDOW_WIDTH != 0) cl.w = @intCast(clampSize(@intCast(w)));
    if (mask & c.XCB_CONFIG_WINDOW_HEIGHT != 0) cl.h = @intCast(clampSize(@intCast(h)));
}

test "a dock's configure request moves its recorded rectangle" {
    var dock: Client = .{ .win = 9, .kind = .dock, .w = 1000, .h = 30 };
    dockConfigured(&dock, c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y, 1000, 570, 5, 5);
    try std.testing.expectEqual(@as(i32, 1000), dock.x);
    try std.testing.expectEqual(@as(i32, 570), dock.y);
    try std.testing.expectEqual(@as(i32, 1000), dock.w);
    dockConfigured(&dock, c.XCB_CONFIG_WINDOW_WIDTH, 0, 0, 800, 5);
    try std.testing.expectEqual(@as(i32, 800), dock.w);
}

fn onConfigureRequest(ev: *const c.xcb_configure_request_event_t) void {
    if (findClient(ev.window)) |cl| {
        if (cl.kind == .normal) {
            const mask = ev.value_mask;
            // What the client asks for is the size of its own area; ours includes the frame around it.
            const ins = insetsOf(cl);
            // A shadow margin is inside what it asks for and outside what we keep.
            const seen_w = @max(1, @as(i32, ev.width) - cl.margin.l - cl.margin.r);
            const seen_h = @max(1, @as(i32, ev.height) - cl.margin.t - cl.margin.b);
            if (cl.floating and !cl.maximized and !cl.fullscreen) {
                if (mask & c.XCB_CONFIG_WINDOW_X != 0) cl.x = ev.x - ins.l + cl.margin.l;
                if (mask & c.XCB_CONFIG_WINDOW_Y != 0) cl.y = ev.y - ins.t + cl.margin.t;
                if (mask & c.XCB_CONFIG_WINDOW_WIDTH != 0) cl.w = seen_w + ins.l + ins.r;
                if (mask & c.XCB_CONFIG_WINDOW_HEIGHT != 0) cl.h = seen_h + ins.t + ins.b;
            } else if (!cl.maximized and !cl.fullscreen and !tiledNow(cl)) {
                if (mask & c.XCB_CONFIG_WINDOW_WIDTH != 0) cl.w = seen_w + ins.l + ins.r;
                if (mask & c.XCB_CONFIG_WINDOW_HEIGHT != 0) cl.h = seen_h + ins.t + ins.b;
            }
            // What the client asked for may not be what it gets; the answer tells it either way. A window outside the
            // tiling is answered alone: arranging every window for one request costs a repaint of all frames.
            if (cl.mapped and visible(cl) and !tiledNow(cl)) {
                const mon = monitors[monitorFor(cl)];
                const r: layout.Rect = if (cl.fullscreen) mon.rect else if (cl.maximized) mon.work else .{ .x = cl.x, .y = cl.y, .w = cl.w, .h = cl.h };
                place(cl, r);
                _ = c.xcb_flush(conn);
                return;
            }
            arrange();
            return;
        }
    }
    // Windows we do not manage get what they ask for; a dock's request also moves its recorded rectangle.
    if (findClient(ev.window)) |cl| {
        if (cl.kind == .dock) {
            dockConfigured(cl, ev.value_mask, ev.x, ev.y, ev.width, ev.height);
            // The room left for windows follows the panel.
            arrange();
        }
    }
    var values: [7]u32 = undefined;
    var n: usize = 0;
    // Only the seven defined bits: xcb reads one value for every bit set, and `values` holds seven.
    const m = ev.value_mask & 0x7f;
    if (m & c.XCB_CONFIG_WINDOW_X != 0) {
        values[n] = @bitCast(@as(i32, ev.x));
        n += 1;
    }
    if (m & c.XCB_CONFIG_WINDOW_Y != 0) {
        values[n] = @bitCast(@as(i32, ev.y));
        n += 1;
    }
    if (m & c.XCB_CONFIG_WINDOW_WIDTH != 0) {
        values[n] = ev.width;
        n += 1;
    }
    if (m & c.XCB_CONFIG_WINDOW_HEIGHT != 0) {
        values[n] = ev.height;
        n += 1;
    }
    if (m & c.XCB_CONFIG_WINDOW_BORDER_WIDTH != 0) {
        values[n] = ev.border_width;
        n += 1;
    }
    if (m & c.XCB_CONFIG_WINDOW_SIBLING != 0) {
        values[n] = ev.sibling;
        n += 1;
    }
    if (m & c.XCB_CONFIG_WINDOW_STACK_MODE != 0) {
        values[n] = ev.stack_mode;
        n += 1;
    }
    _ = c.xcb_configure_window(conn, ev.window, m, &values);
    _ = c.xcb_flush(conn);
}

fn onUnmap(ev: *const c.xcb_unmap_notify_event_t) void {
    const cl = findClient(ev.window) orelse return;
    // The frame being hidden by us is not the client leaving.
    if (cl.frame != 0 and ev.window == cl.frame) {
        if (ev.event == root and cl.ignore_unmap > 0) cl.ignore_unmap -= 1;
        return;
    }
    // A program giving up a window that is not shown (a minimized one) can
    // only say so by sending the notice itself, to the root (ICCCM 4.1.4).
    if (ev.response_type & 0x80 != 0 and ev.event == root) {
        cl.mapped = false;
        return withdraw(cl);
    }
    // The client's own unmap is reported to its frame (framed) or to the root; only one copy counts.
    const expected = if (cl.frame != 0) cl.frame else root;
    if (ev.event != expected) return;
    if (cl.frame == 0 and cl.ignore_unmap > 0) {
        cl.ignore_unmap -= 1;
        return;
    }
    cl.mapped = false;
    withdraw(cl);
}

/// The program took its window away but the window still exists: ICCCM wants the state properties gone, or a
/// toolkit that looks at them when the window is shown again believes a stale state.
fn withdraw(cl: *Client) void {
    const win = cl.win;
    unmanage(cl);
    _ = c.xcb_delete_property(conn, win, atom(.WM_STATE));
    _ = c.xcb_delete_property(conn, win, atom(._NET_WM_STATE));
    _ = c.xcb_delete_property(conn, win, atom(._NET_WM_DESKTOP));
    _ = c.xcb_flush(conn);
}

fn onDestroy(ev: *const c.xcb_destroy_notify_event_t) void {
    if (findClient(ev.window)) |cl| unmanage(cl);
}

fn onProperty(ev: *const c.xcb_property_notify_event_t) void {
    const cl = findClient(ev.window) orelse return;
    if (ev.atom == atom(._NET_WM_NAME) or ev.atom == c.XCB_ATOM_WM_NAME) {
        readTitle(cl);
        redrawFrame(cl);
    }
    if (ev.atom == atom(.WM_PROTOCOLS) or ev.atom == c.XCB_ATOM_WM_HINTS) readProtocols(cl);
    if (ev.atom == c.XCB_ATOM_WM_NORMAL_HINTS) {
        readSizeHints(cl);
        arrange();
    }
    // Whether a window gets a frame is decided once, in manage(). The size of its shadow margin changes while it
    // runs (none when maximized), and the window is placed again so that what is seen stays where it was.
    if (ev.atom == atom(._GTK_FRAME_EXTENTS) and cl.kind == .normal and readMargin(cl)) arrange();
    if (cl.kind == .dock and (ev.atom == atom(._NET_WM_STRUT) or ev.atom == atom(._NET_WM_STRUT_PARTIAL))) {
        readStruts(cl);
        arrange();
    }
}

fn applyStateAction(flag: *bool, action: u32) void {
    flag.* = switch (action) {
        0 => false,
        1 => true,
        else => !flag.*,
    };
}

/// Whether a mouse button is down. A drag asked for with none down would hold
/// the pointer until the next click.
fn buttonHeld() bool {
    const reply = c.xcb_query_pointer_reply(conn, c.xcb_query_pointer(conn, root), null) orelse return false;
    defer std.c.free(reply);
    return reply.*.mask & (c.XCB_BUTTON_MASK_1 | c.XCB_BUTTON_MASK_2 | c.XCB_BUTTON_MASK_3) != 0;
}

/// Takes the pointer for a drag or a gesture. The answer is not waited for.
/// Takes the pointer for a drag or a gesture; false when the server refused (another program holds it).
fn grabPointer() bool {
    const cookie = c.xcb_grab_pointer(conn, 0, root, c.XCB_EVENT_MASK_BUTTON_RELEASE | c.XCB_EVENT_MASK_POINTER_MOTION, c.XCB_GRAB_MODE_ASYNC, c.XCB_GRAB_MODE_ASYNC, c.XCB_NONE, c.XCB_NONE, c.XCB_CURRENT_TIME);
    const reply = c.xcb_grab_pointer_reply(conn, cookie, null) orelse return false;
    defer std.c.free(reply);
    return reply.*.status == c.XCB_GRAB_STATUS_SUCCESS;
}

fn onClientMessage(ev: *const c.xcb_client_message_event_t) void {
    const d = ev.data.data32;
    if (ev.window == root) {
        if (ev.type == atom(._NET_CURRENT_DESKTOP)) switchWorkspace(d[0]);
        // dkde-snap's snap assist: put the focused window in a region.
        if (ev.type == atom(._DKDE_SNAP_REGION) and d[0] < std.enums.values(keys.Region).len) perform(.{ .snap = @enumFromInt(d[0]) });
        return;
    }
    // Before it maps, a program asks how wide its frame will be, to size its window to fit.
    if (ev.type == atom(._NET_REQUEST_FRAME_EXTENTS)) {
        const ins = deco.insets(false, false);
        const extents = [_]u32{ @intCast(ins.l), @intCast(ins.r), @intCast(ins.t), @intCast(ins.b) };
        _ = c.xcb_change_property(conn, c.XCB_PROP_MODE_REPLACE, ev.window, atom(._NET_FRAME_EXTENTS), c.XCB_ATOM_CARDINAL, 32, 4, &extents);
        _ = c.xcb_flush(conn);
        return;
    }
    const cl = findClient(ev.window) orelse return;
    if (ev.type == atom(._NET_ACTIVE_WINDOW)) {
        activate(cl);
    } else if (ev.type == atom(._NET_CLOSE_WINDOW)) {
        closeClient(cl);
    } else if (ev.type == atom(._NET_WM_DESKTOP)) {
        moveToWorkspace(cl, d[0]);
    } else if (ev.type == atom(._NET_WM_MOVERESIZE)) {
        // A program that draws its own title bar (every GTK 4 one) asks the window manager to move or resize it.
        const dir = d[2];
        const x = coordinate(d[0]);
        const y = coordinate(d[1]);
        if (dir == 11) {
            finishDrag();
        } else if ((dir == 8 or dir <= 7) and cl.kind == .normal and !cl.fullscreen and buttonHeld()) {
            // 0..7: top-left, top, top-right, right, bottom-right, bottom, bottom-left, left.
            const sxs = [_]i32{ -1, 0, 1, 1, 1, 0, -1, -1 };
            const sys = [_]i32{ -1, -1, -1, 0, 1, 1, 1, 0 };
            if (dir == 8) startDrag(cl, x, y, false, 1, 1) else startDrag(cl, x, y, true, sxs[dir], sys[dir]);
            // The program let go of its pointer grab before asking; the window manager holds the pointer for the drag.
            // Without the grab no motion or release would reach us: a drag nobody can end.
            if (!grabPointer()) {
                drag = null;
                hideSnapPreview();
            }
            _ = c.xcb_flush(conn);
        }
    } else if (ev.type == atom(.WM_CHANGE_STATE)) {
        // Iconic asks to minimize; Normal, which ICCCM does not define as a request but
        // programs send, brings the window back.
        if (d[0] == 3) setMinimized(cl, true) else if (d[0] == 1 and cl.minimized) setMinimized(cl, false);
    } else if (ev.type == atom(._NET_WM_STATE)) {
        // The two maximize atoms usually come together, and toggling once for each would undo itself.
        var maximize_done = false;
        for ([_]u32{ d[1], d[2] }) |prop| {
            if (prop == 0) continue;
            if (prop == atom(._NET_WM_STATE_FULLSCREEN)) {
                applyStateAction(&cl.fullscreen, d[0]);
            } else if (prop == atom(._NET_WM_STATE_MAXIMIZED_VERT) or prop == atom(._NET_WM_STATE_MAXIMIZED_HORZ)) {
                if (!maximize_done) applyStateAction(&cl.maximized, d[0]);
                maximize_done = true;
            } else if (prop == atom(._NET_WM_STATE_SKIP_TASKBAR)) {
                applyStateAction(&cl.skip_taskbar, d[0]);
            } else if (prop == atom(._NET_WM_STATE_STICKY)) {
                applyStateAction(&cl.sticky, d[0]);
                // Unstuck, it stays on the desktop that is showing.
                if (!cl.sticky) cl.ws = @intCast(ws_current);
                syncGroup(cl);
            } else if (prop == atom(._NET_WM_STATE_BELOW)) {
                applyStateAction(&cl.below, d[0]);
                if (cl.below) cl.above = false;
            } else if (prop == atom(._NET_WM_STATE_ABOVE)) {
                applyStateAction(&cl.above, d[0]);
                if (cl.above) cl.below = false;
            } else if (prop == atom(._NET_WM_STATE_HIDDEN)) {
                var m = cl.minimized;
                applyStateAction(&m, d[0]);
                cl.minimized = m;
            }
        }
        arrange();
        if (cl.minimized and focused == cl) focusTop();
    }
}

fn onKeyPress(ev: *const c.xcb_key_press_event_t) void {
    const sym = symFor(ev.detail);
    const mods = modsFromState(ev.state);
    // A tap of the Super key alone is its own shortcut: it fires on release.
    if (sym == c.XKB_KEY_Super_L or sym == c.XKB_KEY_Super_R) {
        super_pending = true;
        return;
    }
    super_pending = false;
    for (bindings.items) |b| {
        if (b.keycode == ev.detail and b.mods == mods) return perform(b.action);
    }
}

fn onKeyRelease(ev: *const c.xcb_key_release_event_t) void {
    const sym = symFor(ev.detail);
    if ((sym == c.XKB_KEY_Super_L or sym == c.XKB_KEY_Super_R) and super_pending) {
        super_pending = false;
        for (bindings.items) |b| if (b.mods == 0 and b.sym == c.XKB_KEY_Super_L) perform(b.action);
    }
}

fn onButtonPress(ev: *const c.xcb_button_press_event_t) void {
    const state = ev.state & ~@as(u16, c.XCB_MOD_MASK_LOCK | c.XCB_MOD_MASK_2);
    // Super held while a button is used (a gesture, a click) is not a bare Super press.
    super_pending = false;
    if (ev.event == root and state == c.XCB_MOD_MASK_1) {
        beginDrag(ev);
        return;
    }
    // Super + right button: a gesture (the direction drawn runs an action).
    if (cfg.effects.gestures and ev.event == root and state == c.XCB_MOD_MASK_4 and ev.detail == 3) {
        gesture_on = true;
        gesture_pts.clearRetainingCapacity();
        gesture_pts.append(gpa, .{ @floatFromInt(ev.root_x), @floatFromInt(ev.root_y) }) catch {};
        if (!grabPointer()) gesture_on = false;
        _ = c.xcb_flush(conn);
        return;
    }
    if (findClient(ev.event)) |cl| {
        if (cl.frame != 0 and ev.event == cl.frame) {
            onFramePress(cl, ev);
            return;
        }
    }
    // A plain click on a window: focus it, then let the window have the click.
    if (findClient(ev.event)) |cl| {
        // The wheel (buttons 4 to 7) scrolls what is under it; it does not take the focus.
        if (cl.kind == .normal and focused != cl and ev.detail <= 3) focusClient(cl);
    }
    _ = c.xcb_allow_events(conn, c.XCB_ALLOW_REPLAY_POINTER, ev.time);
    _ = c.xcb_flush(conn);
}

fn handle(ev: *c.xcb_generic_event_t) void {
    if (shared.developer.on(.windows)) {
        const kind = ev.response_type & 0x7f;
        switch (kind) {
            c.XCB_MAP_REQUEST => debugLog("map request window 0x{x}", .{@as(*const c.xcb_map_request_event_t, @ptrCast(ev)).window}),
            c.XCB_CONFIGURE_REQUEST => debugLog("configure request window 0x{x}", .{@as(*const c.xcb_configure_request_event_t, @ptrCast(ev)).window}),
            c.XCB_UNMAP_NOTIFY => debugLog("unmap window 0x{x}", .{@as(*const c.xcb_unmap_notify_event_t, @ptrCast(ev)).window}),
            c.XCB_DESTROY_NOTIFY => debugLog("destroy window 0x{x}", .{@as(*const c.xcb_destroy_notify_event_t, @ptrCast(ev)).window}),
            c.XCB_CLIENT_MESSAGE => debugLog("client message to 0x{x}", .{@as(*const c.xcb_client_message_event_t, @ptrCast(ev)).window}),
            else => {},
        }
    }
    switch (ev.response_type & 0x7f) {
        // A request the server refused.
        0 => {
            const e: *const c.xcb_generic_error_t = @ptrCast(ev);
            debugLog("X error {d} from request {d}.{d}, resource 0x{x}", .{ e.error_code, e.major_code, e.minor_code, e.resource_id });
        },
        c.XCB_MAP_REQUEST => onMapRequest(@ptrCast(ev)),
        c.XCB_CONFIGURE_REQUEST => onConfigureRequest(@ptrCast(ev)),
        c.XCB_UNMAP_NOTIFY => onUnmap(@ptrCast(ev)),
        c.XCB_DESTROY_NOTIFY => onDestroy(@ptrCast(ev)),
        c.XCB_PROPERTY_NOTIFY => onProperty(@ptrCast(ev)),
        c.XCB_CLIENT_MESSAGE => onClientMessage(@ptrCast(ev)),
        c.XCB_KEY_PRESS => onKeyPress(@ptrCast(ev)),
        c.XCB_KEY_RELEASE => onKeyRelease(@ptrCast(ev)),
        c.XCB_BUTTON_PRESS => onButtonPress(@ptrCast(ev)),
        c.XCB_BUTTON_RELEASE => if (gesture_on) finishGesture() else finishDrag(),
        c.XCB_EXPOSE => {
            const e: *const c.xcb_expose_event_t = @ptrCast(ev);
            if (e.count == 0) if (findClient(e.window)) |cl| if (cl.frame != 0 and e.window == cl.frame) redrawFrame(cl);
        },
        c.XCB_ENTER_NOTIFY => {
            const e: *const c.xcb_enter_notify_event_t = @ptrCast(ev);
            // Only real movement into a window (not a grab ending, not a move into a child).
            if (cfg.focus_follows_mouse and e.mode == c.XCB_NOTIFY_MODE_NORMAL and e.detail != c.XCB_NOTIFY_DETAIL_INFERIOR and drag == null) {
                if (findClient(e.event)) |cl| focusOnly(cl);
            }
            if (cfg.effects.opacify and e.mode == c.XCB_NOTIFY_MODE_NORMAL and e.detail != c.XCB_NOTIFY_DETAIL_INFERIOR and drag == null) {
                if (findClient(e.event)) |cl| {
                    if (cl.kind == .normal and opacify_for != cl) {
                        opacify_for = cl;
                        refreshOpacities();
                        _ = c.xcb_flush(conn);
                    }
                }
            }
        },
        c.XCB_MOTION_NOTIFY => {
            const m: *const c.xcb_motion_notify_event_t = @ptrCast(ev);
            if (gesture_on) {
                // A long drag must not grow the list without end: past the cap the last point just follows the
                // pointer, so the end of the stroke still counts.
                const pt: [2]f32 = .{ @floatFromInt(m.root_x), @floatFromInt(m.root_y) };
                if (gesture_pts.items.len < max_gesture_points) {
                    gesture_pts.append(gpa, pt) catch {};
                } else gesture_pts.items[gesture_pts.items.len - 1] = pt;
            } else dragMotion(m.root_x, m.root_y);
        },
        c.XCB_MAPPING_NOTIFY => {
            const m: *const c.xcb_mapping_notify_event_t = @ptrCast(ev);
            // The on-screen keyboard changes one spare key for each new letter it types; the shortcuts are
            // grabbed again only when a key they use was touched (or most of the keyboard changed).
            if (m.request != c.XCB_MAPPING_POINTER) {
                loadKeyboard();
                if (mappingMoves(m.request, m.first_keycode, m.count)) buildBindings(cfg.keys);
            }
        },
        else => if (randr_event_base) |base| {
            const t = ev.response_type & 0x7f;
            if (t == base or t == base + 1) onScreenChanged();
        },
    }
}

// ---- hot corners --------------------------------------------------------------------------------------------

const corners_mod = shared.corners;
const corner_poll_ms = 100;
var corner_track: corners_mod.Tracker = .{};

fn monotonicMs() u32 {
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &now);
    const ms: i64 = @as(i64, now.sec) * 1000 + @divTrunc(@as(i64, now.nsec), 1_000_000);
    return @truncate(@as(u64, @bitCast(ms)));
}

/// Runs the action of the corner the pointer has stayed in for `[corners] delay-ms`.
fn cornerPoll() void {
    const q = c.xcb_query_pointer_reply(conn, c.xcb_query_pointer(conn, root), null) orelse return;
    defer std.c.free(q);
    const px: i32 = q.*.root_x;
    const py: i32 = q.*.root_y;
    var found: ?corners_mod.Corner = null;
    for (monitors[0..monitor_count]) |m| {
        const r = m.rect;
        found = corners_mod.at(@floatFromInt(px), @floatFromInt(py), @floatFromInt(r.x), @floatFromInt(r.y), @floatFromInt(r.w), @floatFromInt(r.h));
        if (found == null) continue;
        // A corner that touches another screen is not the edge of the desktop.
        const out_x: i32 = if (found.? == .top_right or found.? == .bottom_right) r.x + r.w + 1 else r.x - 2;
        const out_y: i32 = if (found.? == .bottom_left or found.? == .bottom_right) r.y + r.h + 1 else r.y - 2;
        for (monitors[0..monitor_count]) |o| {
            if ((out_x >= o.rect.x and out_x < o.rect.x + o.rect.w and py >= o.rect.y and py < o.rect.y + o.rect.h) or
                (out_y >= o.rect.y and out_y < o.rect.y + o.rect.h and px >= o.rect.x and px < o.rect.x + o.rect.w)) found = null;
        }
        break;
    }
    const now = monotonicMs();
    corner_track.enter(now, found);
    const due = corner_track.due(now, cfg.corner_delay_ms) orelse return;
    for (cfg.corners) |e| {
        if (!std.mem.eql(u8, e.key, due.key())) continue;
        const action = keys.parseAction(e.action) orelse return;
        perform(action);
        return;
    }
}

// ---- screen changes (XRandR) --------------------------------------------------------------------------------

var randr_event_base: ?u8 = null;

fn selectScreenChanges() void {
    const data = c.xcb_get_extension_data(conn, &c.xcb_randr_id) orelse return;
    if (data.*.present == 0) return;
    randr_event_base = data.*.first_event;
    // Screen, CRTC and output changes.
    _ = c.xcb_randr_select_input(conn, root, c.XCB_RANDR_NOTIFY_MASK_SCREEN_CHANGE | c.XCB_RANDR_NOTIFY_MASK_CRTC_CHANGE | c.XCB_RANDR_NOTIFY_MASK_OUTPUT_CHANGE);
}

/// The screen or a monitor changed: read the layout again and put every window back within it.
fn onScreenChanged() void {
    const geo = c.xcb_get_geometry_reply(conn, c.xcb_get_geometry(conn, root), null) orelse return;
    defer std.c.free(geo);
    screen_w = geo.*.width;
    screen_h = geo.*.height;
    updateMonitors();
    for (clients.items) |cl| {
        if (cl.kind == .desktop) {
            cl.w = screen_w;
            cl.h = screen_h;
            configure(cl.win, screenRect());
        } else if (cl.kind == .normal) {
            cl.mon = @intCast(monitorOf(clientRect(cl)));
            if (!cl.maximized and !cl.fullscreen) {
                // A floating window that is now off its monitor comes back onto it.
                const m = monitors[monitorFor(cl)].work;
                cl.w = @min(cl.w, m.w);
                cl.h = @min(cl.h, m.h);
                cl.x = std.math.clamp(cl.x, m.x, @max(m.x + m.w - cl.w, m.x));
                cl.y = std.math.clamp(cl.y, m.y, @max(m.y + m.h - cl.h, m.y));
            }
        }
    }
    publishDesktops();
    arrange();
}

// ---- settings that change while running ---------------------------------------------------------------------

var config_fd: c_int = -1;
var config_name_buf: [256]u8 = undefined;
var config_name: []const u8 = "compositor.toml";

/// Words that are safe to hand to `setxkbmap` and `xset` through the shell.
fn plainWord(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == ',' or ch == ':' or ch == '(' or ch == ')' or ch == '+' or ch == '-' or ch == '.')) return false;
    return true;
}

/// Keyboard layout and key repeat from `[input]`; X11 takes them from setxkbmap and xset.
fn applyInput() void {
    const in = cfg.input;
    if (in.layout) |kb_layout| {
        if (!plainWord(kb_layout)) {
            warn("[input] layout {s}: only letters, digits and ,:()+-. are accepted", .{kb_layout});
        } else {
            var cmd: std.ArrayList(u8) = .empty;
            defer cmd.deinit(gpa);
            // Quoted: "us(intl)" has brackets, and plainWord lets no quote in.
            cmd.print(gpa, "setxkbmap '{s}'", .{kb_layout}) catch return;
            if (in.variant) |v| if (plainWord(v)) cmd.print(gpa, " -variant '{s}'", .{v}) catch return;
            if (in.options) |o| if (plainWord(o)) cmd.print(gpa, " -option '' -option '{s}'", .{o}) catch return;
            runCommand(cmd.items);
        }
    }
    var rate: [64]u8 = undefined;
    if (std.fmt.bufPrint(&rate, "xset r rate {d} {d}", .{ in.repeat_delay, in.repeat_rate })) |cmd| runCommand(cmd) else |_| {}
}

/// Reads compositor.toml again and applies what changed: desktops, layout policy, shortcuts, keyboard.
fn reloadConfig() void {
    const before_policy = cfg.policy;
    loadConfig();
    shaker.configure(cfg.input.shake_to_find, cfg.input.shake_size);
    ws_count = std.math.clamp(cfg.workspaces, 1, 9);
    if (cfg.policy != before_policy) @memset(&ws_policy, cfg.policy);
    if (ws_current >= ws_count) ws_current = @intCast(ws_count - 1);
    for (clients.items) |cl| if (cl.kind == .normal and cl.ws >= ws_count) {
        cl.ws = @intCast(ws_count - 1);
    };
    buildBindings(cfg.keys);
    applyInput();
    // Focus following the mouse can be switched on or off while running.
    for (clients.items) |cl| if (cl.kind == .normal) {
        _ = c.xcb_change_window_attributes(conn, cl.win, c.XCB_CW_EVENT_MASK, &[_]u32{clientEventMask()});
    };
    publishDesktops();
    arrange();
    focusTop();
    // A setting that dims windows (inactive-opacity, trailfocus) may have just been turned off.
    refreshOpacities();
}

/// ~/.config/dkde (or $XDG_CONFIG_HOME/dkde), where dkde.toml lives.
fn userConfigDir(buf: []u8) ?[:0]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |d| return std.fmt.bufPrintSentinel(buf, "{s}/dkde", .{std.mem.span(d)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.config/dkde", .{std.mem.span(home)}, 0) catch null;
}

/// `current` (the RESOURCE_MANAGER property) with the pointer's lines replaced. Null when nothing was chosen.
fn pointerResources(a: std.mem.Allocator, current: []const u8, p: *const config.Pointer) ?[]u8 {
    if (p.theme_len == 0 and p.size == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var lines = std.mem.splitScalar(u8, current, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (p.theme_len > 0 and std.mem.startsWith(u8, line, "Xcursor.theme:")) continue;
        if (p.size > 0 and std.mem.startsWith(u8, line, "Xcursor.size:")) continue;
        out.print(a, "{s}\n", .{line}) catch return null;
    }
    if (p.theme_len > 0) out.print(a, "Xcursor.theme:\t{s}\n", .{p.theme()}) catch return null;
    if (p.size > 0) out.print(a, "Xcursor.size:\t{d}\n", .{p.size}) catch return null;
    return out.toOwnedSlice(a) catch null;
}

test "the pointer's X resources replace the old ones and keep the rest" {
    var p: config.Pointer = .{ .size = 48 };
    const out = pointerResources(std.testing.allocator, "Xft.dpi:\t96\nXcursor.size:\t24\n", &p).?;
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("Xft.dpi:\t96\nXcursor.size:\t48\n", out);
    p.size = 0;
    try std.testing.expectEqual(@as(?[]u8, null), pointerResources(std.testing.allocator, "", &p));
}

var pointer_applied: config.Pointer = .{};

/// The chosen pointer for X programs: the X resources libXcursor reads, and the desktop's own arrow.
fn applyPointer(dkde_toml: []const u8) void {
    const p = config.pointer(gpa, dkde_toml);
    if (p.size == pointer_applied.size and std.mem.eql(u8, p.theme(), pointer_applied.theme())) return;
    pointer_applied = p;
    shared.developer.log(.pointer, "dkde-wm", "pointer theme '{s}', size {d}", .{ p.theme(), p.size });
    var current: []const u8 = "";
    // Up to 4 MiB; a database bigger than that is left alone rather than written back cut short.
    const reply = getProp(root, c.XCB_ATOM_RESOURCE_MANAGER, c.XCB_ATOM_STRING, 1 << 20);
    defer if (reply) |r| std.c.free(r);
    if (reply) |r| if (r.*.bytes_after != 0) {
        shared.developer.log(.pointer, "dkde-wm", "RESOURCE_MANAGER is too big to merge; left as it is", .{});
        return;
    };
    if (reply) |r| if (c.xcb_get_property_value_length(r) > 0) {
        current = @as([*]const u8, @ptrCast(c.xcb_get_property_value(r)))[0..@intCast(c.xcb_get_property_value_length(r))];
    };
    const merged = pointerResources(gpa, current, &p) orelse return;
    defer gpa.free(merged);
    _ = c.xcb_change_property(conn, c.XCB_PROP_MODE_REPLACE, root, c.XCB_ATOM_RESOURCE_MANAGER, c.XCB_ATOM_STRING, 8, @intCast(merged.len), merged.ptr);
    _ = c.xcb_flush(conn);
    // xsetroot goes through libXcursor, which draws the themed arrow for the name.
    if (c.fork() == 0) {
        const argv = [_:null]?[*:0]const u8{ "xsetroot", "-cursor_name", "left_ptr" };
        _ = c.execvp("xsetroot", @ptrCast(@constCast(&argv)));
        c._exit(127);
    }
}

fn loadLook() void {
    var dir_buf: [1024]u8 = undefined;
    const dir = userConfigDir(&dir_buf) orelse return;
    var path_buf: [1100]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/dkde.toml", .{dir}, 0) catch return;
    const text = readFile(path) orelse {
        look = .{};
        window_memory = true;
        return;
    };
    defer gpa.free(text);
    look = look_mod.parse(gpa, text);
    applyPointer(text);
    window_memory = config.windowMemory(gpa, text);
    if (window_memory) return;
    // Switched off altogether: what was remembered goes too.
    var mem_buf: [1024]u8 = undefined;
    if (memoryPath(&mem_buf)) |mem| _ = c.unlink(mem.ptr);
    remembered.deinit(gpa);
    remembered = .{};
    remembered_loaded = false;
}

fn watchConfig() void {
    var path_buf: [1024]u8 = undefined;
    const path = configPath(&path_buf) orelse return;
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return;
    var dir_buf: [1024]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{path[0..slash]}, 0) catch return;
    _ = c.mkdir(dir.ptr, 0o755);
    // The file's own name: DKDE_COMPOSITOR_CONFIG may point at another.
    const base = path[slash + 1 ..];
    if (base.len > config_name_buf.len) return;
    @memcpy(config_name_buf[0..base.len], base);
    config_name = config_name_buf[0..base.len];
    const fd = c.inotify_init1(c.IN_NONBLOCK | c.IN_CLOEXEC);
    if (fd < 0) return;
    if (c.inotify_add_watch(fd, dir.ptr, c.IN_CLOSE_WRITE | c.IN_MOVED_TO | c.IN_DELETE | c.IN_MOVED_FROM) < 0) {
        _ = c.close(fd);
        return;
    }
    config_fd = fd;
    // dkde.toml (accent, dark mode, font) is watched too, in its own folder when that is not the same one.
    var look_dir_buf: [1024]u8 = undefined;
    if (userConfigDir(&look_dir_buf)) |look_dir| {
        if (!std.mem.eql(u8, look_dir, dir)) _ = c.inotify_add_watch(fd, look_dir.ptr, c.IN_CLOSE_WRITE | c.IN_MOVED_TO | c.IN_DELETE | c.IN_MOVED_FROM);
    }
}

/// Which of our files were written: compositor.toml, dkde.toml.
const Changed = struct { config: bool = false, look: bool = false };

fn configFileChanged() Changed {
    var buf: [4096]u8 align(@alignOf(c.struct_inotify_event)) = undefined;
    var changed: Changed = .{};
    while (true) {
        const n = c.read(config_fd, &buf, buf.len);
        if (n <= 0) break;
        var off: usize = 0;
        while (off < @as(usize, @intCast(n))) {
            const ev: *const c.struct_inotify_event = @ptrCast(@alignCast(&buf[off]));
            const name_ptr: [*]const u8 = @ptrCast(&buf[off + @sizeOf(c.struct_inotify_event)]);
            if (ev.len > 0) {
                const name = std.mem.sliceTo(name_ptr[0..ev.len], 0);
                if (std.mem.eql(u8, name, config_name)) changed.config = true;
                if (std.mem.eql(u8, name, "dkde.toml")) changed.look = true;
            }
            off += @sizeOf(c.struct_inotify_event) + ev.len;
        }
    }
    return changed;
}

/// A signal that arrives between the loop's checks and its poll() would otherwise be noticed only at the next X
/// event: the handlers also write a byte here, which wakes the poll for sure.
var wake_pipe: [2]c_int = .{ -1, -1 };
extern fn pipe2(fds: *[2]c_int, flags: c_int) c_int;
extern fn write(fd: c_int, buf: [*]const u8, n: usize) isize;
extern fn read(fd: c_int, buf: [*]u8, n: usize) isize;
// O_NONBLOCK and O_CLOEXEC are the same numbers on every Linux architecture dkde runs on.
const o_nonblock_cloexec: c_int = 0o4000 | 0o2000000;

fn wakeLoop() void {
    if (wake_pipe[1] >= 0) _ = write(wake_pipe[1], "x", 1);
}

fn onSignal(_: c_int) callconv(.c) void {
    running = false;
    wakeLoop();
}

/// Set by SIGHUP (`dkde-reload`): the loop reads the settings file again, as the compositor does.
var reload_requested: bool = false;

fn onHangup(_: c_int) callconv(.c) void {
    reload_requested = true;
    wakeLoop();
}

// ---- start up ----------------------------------------------------------------------------------------------

fn internAtoms() void {
    var cookies: [atoms.len]c.xcb_intern_atom_cookie_t = undefined;
    inline for (std.enums.values(Atom), 0..) |a, i| {
        cookies[i] = c.xcb_intern_atom(conn, 0, @tagName(a).len, @tagName(a).ptr);
    }
    for (0..atoms.len) |i| {
        const reply = c.xcb_intern_atom_reply(conn, cookies[i], null);
        if (reply) |r| {
            atoms[i] = r.*.atom;
            std.c.free(r);
        } else atoms[i] = 0;
    }
}

fn setCursor() void {
    // The usual arrow, from the standard cursor font (glyph 68, "left_ptr").
    const font = c.xcb_generate_id(conn);
    _ = c.xcb_open_font(conn, font, 6, "cursor");
    const cursor = c.xcb_generate_id(conn);
    _ = c.xcb_create_glyph_cursor(conn, cursor, font, font, 68, 69, 0, 0, 0, 0xffff, 0xffff, 0xffff);
    _ = c.xcb_change_window_attributes(conn, root, c.XCB_CW_CURSOR, &[_]u32{cursor});
}

fn publishSupport() void {
    const supported = [_]Atom{
        ._NET_SUPPORTED,                  ._NET_SUPPORTING_WM_CHECK,     ._NET_CLIENT_LIST,                ._NET_CLIENT_LIST_STACKING,
        ._NET_ACTIVE_WINDOW,              ._NET_NUMBER_OF_DESKTOPS,      ._NET_CURRENT_DESKTOP,            ._NET_DESKTOP_NAMES,
        ._NET_DESKTOP_GEOMETRY,           ._NET_DESKTOP_VIEWPORT,        ._NET_WORKAREA,                   ._NET_WM_DESKTOP,
        ._NET_WM_STATE,                   ._NET_WM_STATE_FULLSCREEN,     ._NET_WM_STATE_MAXIMIZED_VERT,    ._NET_WM_STATE_MAXIMIZED_HORZ,
        ._NET_WM_STATE_HIDDEN,            ._NET_WM_WINDOW_TYPE,          ._NET_WM_WINDOW_TYPE_DOCK,        ._NET_WM_WINDOW_TYPE_DESKTOP,
        ._NET_WM_WINDOW_TYPE_DIALOG,      ._NET_WM_STRUT,                ._NET_WM_STRUT_PARTIAL,           ._NET_CLOSE_WINDOW,
        ._NET_WM_NAME,                    ._NET_WM_STATE_SKIP_TASKBAR,   ._NET_WM_STATE_ABOVE,             ._NET_WM_MOVERESIZE,
        ._NET_FRAME_EXTENTS,              ._NET_REQUEST_FRAME_EXTENTS,   ._GTK_FRAME_EXTENTS,
    };
    var list: [supported.len]u32 = undefined;
    for (supported, 0..) |a, i| list[i] = atom(a);
    _ = c.xcb_change_property(conn, c.XCB_PROP_MODE_REPLACE, root, atom(._NET_SUPPORTED), c.XCB_ATOM_ATOM, 32, list.len, &list);

    // The window clients look for to learn which window manager this is.
    check_window = c.xcb_generate_id(conn);
    _ = c.xcb_create_window(conn, 0, check_window, root, -10, -10, 1, 1, 0, c.XCB_WINDOW_CLASS_INPUT_ONLY, c.XCB_COPY_FROM_PARENT, 0, null);
    setWindows(check_window, ._NET_SUPPORTING_WM_CHECK, &.{check_window});
    setWindows(root, ._NET_SUPPORTING_WM_CHECK, &.{check_window});
    const name = "dkde-wm";
    _ = c.xcb_change_property(conn, c.XCB_PROP_MODE_REPLACE, check_window, atom(._NET_WM_NAME), atom(.UTF8_STRING), 8, name.len, name);
}

fn configPath(buf: []u8) ?[:0]const u8 {
    if (std.c.getenv("DKDE_COMPOSITOR_CONFIG")) |p| return std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.span(p)}, 0) catch null;
    if (std.c.getenv("XDG_CONFIG_HOME")) |d| return std.fmt.bufPrintSentinel(buf, "{s}/dkde/compositor.toml", .{std.mem.span(d)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.config/dkde/compositor.toml", .{std.mem.span(home)}, 0) catch null;
}

/// The most that is read of a settings file (1 MiB).
const max_settings_bytes = 1024 * 1024;

fn readFile(path: [:0]const u8) ?[]u8 {
    const f = c.fopen(path.ptr, "rb") orelse return null;
    defer _ = c.fclose(f);
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, f);
        if (n == 0) break;
        // A settings file is a few kilobytes; a huge one is a mistake (or a hostile file) and is not read.
        if (out.items.len + n > max_settings_bytes) {
            out.deinit(gpa);
            return null;
        }
        out.appendSlice(gpa, buf[0..n]) catch {
            out.deinit(gpa);
            return null;
        };
    }
    return out.toOwnedSlice(gpa) catch null;
}

fn loadConfig() void {
    var path_buf: [1024]u8 = undefined;
    // What is in use stays unless a new file was read and understood: an editor that saves by renaming makes
    // the file vanish for a moment, and a broken file must not throw the shortcuts and rules away.
    const path = configPath(&path_buf) orelse return;
    const text = readFile(path) orelse return;
    defer gpa.free(text);
    var warnings: std.ArrayList([]const u8) = .empty;
    defer {
        for (warnings.items) |w| gpa.free(w);
        warnings.deinit(gpa);
    }
    if (!config.isToml(gpa, text)) {
        warn("{s}: not valid TOML; keeping the settings in use", .{path});
        return;
    }
    const fresh = config.parse(gpa, text, &warnings) catch {
        warn("{s}: cannot be read; keeping the settings in use", .{path});
        return;
    };
    config.free(gpa, cfg);
    cfg = fresh;
    for (warnings.items) |w| warn("{s}: {s}", .{ path, w });
    if (layout.choices != cfg.snap_layout_choices) {
        // The card is built when first shown: a changed choice needs it built again.
        destroyOverlay();
        layout.choices = cfg.snap_layout_choices;
    }
}

const wm_help =
    "dkde-wm - DKDE's X11 window manager (experimental)\n\n" ++
    "USAGE:\n" ++
    "    dkde-wm                 manage the windows of the X display $DISPLAY\n" ++
    "    dkde-wm --help | -h     show this help and exit (status 0)\n" ++
    "    dkde-wm --version | -V  show the version and exit (status 0)\n\n" ++
    "SIGHUP re-reads the settings (dkde-reload); SIGTERM or SIGINT end the session.\n\n" ++
    "It takes no other options or operands (any other argument: status 2).\n" ++
    "Only one window manager can run per display (else: status 1).\n\n" ++
    "WHAT IT DOES:\n" ++
    "    Floating or tiling windows, snapping, virtual desktops, window rules,\n" ++
    "    shortcuts, frames with title bars for windows that have none, and the\n" ++
    "    EWMH information a taskbar needs. Effects come from dkde-xcomp.\n\n" ++
    "FILES:\n" ++
    "    ~/.config/dkde/compositor.toml  settings shared with dkde-compositor;\n" ++
    "                                    watched, a saved change applies at once\n" ++
    "    ~/.config/dkde/dkde.toml        accent colour, dark mode and font\n\n" ++
    "ENVIRONMENT:\n" ++
    "    DISPLAY                      the X display to manage\n" ++
    "    DKDE_COMPOSITOR_CONFIG=FILE  settings file instead of compositor.toml\n" ++
    "    DKDE_DEBUG=1                 log the events handled\n\n" ++
    "SIGNALS:\n" ++
    "    SIGTERM or SIGINT end the session (hidden windows are shown first).\n\n" ++
    "EXAMPLE:\n" ++
    "    Xvfb :77 & DISPLAY=:77 dkde-wm &      a scratch display\n\n" ++
    "DOCUMENTATION:\n" ++
    "    man dkde-wm     man compositor.toml\n";

/// --version and --help answer on stdout, like every dkde program.
fn say(text: []const u8) void {
    _ = std.c.write(1, text.ptr, text.len);
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.iterate();
    _ = args.next();
    if (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            say("dkde-wm " ++ version ++ "\n");
            return;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            say(wm_help);
            return;
        }
        std.debug.print("dkde-wm: unknown option {s}\n", .{arg});
        std.process.exit(2);
    }
    // Settings > For developers: a log file, and a debug trace of the events handled.
    const dev = shared.developer.read_file();
    shared.developer.redirectStderr(dev, "dkde-wm");
    warn("{s} starting (log level {s})", .{ version, @tagName(dev.level) });

    var screen_num: c_int = 0;
    conn = c.xcb_connect(null, &screen_num) orelse {
        warn("cannot connect to the X server", .{});
        std.process.exit(1);
    };
    if (c.xcb_connection_has_error(conn) != 0) {
        warn("cannot connect to the X server (is DISPLAY set?)", .{});
        std.process.exit(1);
    }
    var it = c.xcb_setup_roots_iterator(c.xcb_get_setup(conn));
    var i: c_int = 0;
    while (i < screen_num) : (i += 1) c.xcb_screen_next(&it);
    screen = it.data;
    root = screen.root;
    screen_w = screen.width_in_pixels;
    screen_h = screen.height_in_pixels;
    monitors[0] = .{ .rect = .{ .x = 0, .y = 0, .w = screen_w, .h = screen_h }, .work = .{ .x = 0, .y = 0, .w = screen_w, .h = screen_h } };
    monitor_count = 1;

    // Becoming the window manager: only one client may select this on the root.
    const mask = c.XCB_EVENT_MASK_SUBSTRUCTURE_REDIRECT | c.XCB_EVENT_MASK_SUBSTRUCTURE_NOTIFY | c.XCB_EVENT_MASK_PROPERTY_CHANGE |
        c.XCB_EVENT_MASK_KEY_PRESS | c.XCB_EVENT_MASK_KEY_RELEASE | c.XCB_EVENT_MASK_BUTTON_PRESS;
    const cookie = c.xcb_change_window_attributes_checked(conn, root, c.XCB_CW_EVENT_MASK, &[_]u32{mask});
    if (c.xcb_request_check(conn, cookie)) |err| {
        std.c.free(err);
        warn("another window manager is already running", .{});
        std.process.exit(1);
    }

    // SIG_IGN is (handler)1; musl's header form does not translate, so it is written out.
    const sig_ign: *align(1) const fn (c_int) callconv(.c) void = @ptrFromInt(1);
    _ = c.signal(c.SIGCHLD, sig_ign);
    if (pipe2(&wake_pipe, o_nonblock_cloexec) != 0) wake_pipe = .{ -1, -1 };
    // SIGTERM ends the session (Settings' "Log Off"). No SA_RESTART, so the poll below wakes up.
    _ = c.signal(c.SIGTERM, onSignal);
    _ = c.signal(c.SIGINT, onSignal);
    // SIGHUP re-reads the settings (dkde-reload), also when the file cannot be watched.
    _ = c.signal(c.SIGHUP, onHangup);
    // Programs started from here learn who runs the session.
    _ = c.setenv("DKDE_SESSION_COMPOSITOR", "dkde-wm", 1);
    var pid_buf: [24]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&pid_buf, "{d}", .{c.getpid()}, 0)) |pid| _ = c.setenv("DKDE_SESSION_PID", pid.ptr, 1) else |_| {}
    internAtoms();
    loadConfig();
    shaker.init(conn, screen);
    shaker.configure(cfg.input.shake_to_find, cfg.input.shake_size);
    ws_count = std.math.clamp(cfg.workspaces, 1, 9);
    @memset(&ws_policy, cfg.policy);
    loadKeyboard();
    buildBindings(cfg.keys);
    visual = deco.rootVisual(screen);
    setCursor();
    selectScreenChanges();
    updateMonitors();
    loadLook();
    watchConfig();
    applyInput();
    publishSupport();
    publishDesktops();
    publishWorkArea();
    publishClientLists();
    publishActive();
    _ = c.xcb_flush(conn);

    // Windows that exist already (a restart of the window manager) are adopted.
    if (c.xcb_query_tree_reply(conn, c.xcb_query_tree(conn, root), null)) |tree| {
        defer std.c.free(tree);
        const kids = c.xcb_query_tree_children(tree)[0..@intCast(c.xcb_query_tree_children_length(tree))];
        for (kids) |w| {
            if (w == check_window) continue;
            const attr = c.xcb_get_window_attributes_reply(conn, c.xcb_get_window_attributes(conn, w), null) orelse continue;
            defer std.c.free(attr);
            if (attr.*.override_redirect == 0 and attr.*.map_state == c.XCB_MAP_STATE_VIEWABLE) {
                // Our own unmap/map of an adopted window must not look like it leaving.
                manage(w);
            }
        }
    }

    // Events from the X server, and the settings file changing, wake the loop; a signal ends it.
    var fds = [3]c.struct_pollfd{
        .{ .fd = c.xcb_get_file_descriptor(conn), .events = c.POLLIN, .revents = 0 },
        .{ .fd = config_fd, .events = c.POLLIN, .revents = 0 },
        .{ .fd = wake_pipe[0], .events = c.POLLIN, .revents = 0 },
    };
    while (running) {
        while (c.xcb_poll_for_event(conn)) |ev| {
            defer std.c.free(ev);
            if (!shaker.handle(ev, monotonicMs())) handle(ev);
        }
        if (c.xcb_connection_has_error(conn) != 0) break;
        _ = c.xcb_flush(conn);
        // A signal that came before this point has set its flag: do not sleep on it. (A negative descriptor in
        // the list is ignored by poll.)
        if (!running) break;
        // With hot corners set the loop wakes a few times a second to look where the pointer is.
        var sleep_ms: c_int = if (cfg.corners.len > 0) corner_poll_ms else -1;
        if (shaker.timeout() >= 0) sleep_ms = shaker.timeout();
        if (!reload_requested) _ = c.poll(&fds, 3, sleep_ms);
        shaker.tick(monotonicMs());
        if (cfg.corners.len > 0) cornerPoll();
        if (fds[2].revents & c.POLLIN != 0) {
            var drain: [64]u8 = undefined;
            while (read(wake_pipe[0], &drain, drain.len) > 0) {}
        }
        if (reload_requested) {
            reload_requested = false;
            reloadConfig();
            loadLook();
            paintBorders();
            _ = c.xcb_flush(conn);
        }
        if (config_fd >= 0 and fds[1].revents & c.POLLIN != 0) {
            const changed = configFileChanged();
            if (changed.config) reloadConfig();
            if (changed.look) {
                loadLook();
                paintBorders();
                _ = c.xcb_flush(conn);
            }
        }
    }
    clearBindings();
    // Show what is hidden (other workspaces, minimized): nothing else will, and the next window manager only
    // takes on windows it can see. Framed windows go back to the root through the save-set as we disconnect.
    for (clients.items) |cl| {
        if (cl.frame == 0 and !cl.mapped) _ = c.xcb_map_window(conn, cl.win);
    }
    _ = c.xcb_flush(conn);
    c.xcb_disconnect(conn);
}

test {
    _ = layout;
    _ = look_mod;
    _ = deco;
}
