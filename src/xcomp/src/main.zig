// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-xcomp: DKDE's X11 compositing manager. It runs next to a window manager (dkde-wm, or any other that
//! sets _NET_WM_WINDOW_OPACITY and the EWMH desktop properties), takes over drawing the screen, and adds the
//! effects the compositor has on Wayland that need a compositing manager on X11: real window opacity, fades and
//! growing on open and close, blur behind translucent windows, the workspace cube, zoom, colour filters, the
//! lens, water ripples, motion blur, snow and the pointer finder. The effects code and settings are the
//! compositor's own (src/compositor/src, shared); this file is the X side: tracking windows, getting their
//! pictures, and the frame loop. The drawing is in gl.zig.
//!
//! How it works: every window that is a child of the root is redirected (the X server keeps its picture off
//! screen), the Composite overlay window is drawn on by EGL/GLES2, and a window's picture is fetched with
//! GetImage when the Damage extension says it changed. Not done here: Scale, Expo, the Alt+Tab ring, wobbly
//! windows, the shelf, fire and paint (they need the window manager's help with pointer input).

const std = @import("std");
const c = @import("c");
const shared = @import("shared");
const gl = @import("gl.zig");

const anim = shared.anim;
const config = shared.config;
const filters = shared.filters;
const snow_mod = shared.snow;
const nightlight = shared.nightlight;
const zoomfit = shared.zoomfit;
const cube_mod = shared.cube;
const fx = shared.fx;

const version = "0.3.9-rc33";
const gpa = std.heap.c_allocator;

fn warn(comptime fmt: []const u8, args: anytype) void {
    var time_buf: [8]u8 = undefined;
    std.debug.print("{s} dkde-xcomp: " ++ fmt ++ "\n", .{shared.developer.stamp(&time_buf)} ++ args);
}

fn debugLog(comptime fmt: []const u8, args: anytype) void {
    shared.developer.log(.compositing, "dkde-xcomp", fmt, args);
}

// ---- state ------------------------------------------------------------------------------------------------

/// A top-level window (a child of the root): a client's frame, a panel, a menu.
const Win = struct {
    id: c.xcb_window_t,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    border: i32 = 0,
    mapped: bool = false,
    damage: c.xcb_damage_damage_t = 0,
    /// Its picture, as it was last fetched; tw/th are what the texture holds.
    tex: c.GLuint = 0,
    tw: i32 = 0,
    th: i32 = 0,
    has_alpha: bool = false,
    /// Its pictures are not 32 bits per pixel (a 16-bit visual): not drawn, and not fetched again.
    unsupported: bool = false,
    /// The whole picture must be fetched again (it was just mapped or resized).
    full: bool = true,
    /// The part damaged since the last fetch, in window coordinates; empty when dw is 0.
    dx: i32 = 0,
    dy: i32 = 0,
    dw: i32 = 0,
    dh: i32 = 0,
    opacity: f32 = 1,
    /// An open animation, while it runs.
    open: ?anim.Anim = null,
    /// Its outline when the window is shaped (rectangles in the picture's own coordinates); asked again when
    /// the server says the shape changed.
    shape: ?[]c.xcb_rectangle_t = null,
    shape_known: bool = false,
    /// It draws its own shadow margin (read from the window itself, which dkde-wm leaves a direct child of the
    /// root): it is not dressed again. Null: not asked yet.
    own_shadow: ?bool = null,
};

/// A window that closed, still drawn while it fades: it owns its last picture.
const Ghost = struct {
    tex: c.GLuint,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    has_alpha: bool,
    opacity: f32,
    start_ms: u32,
    duration_ms: u32,
    /// How it goes: `zoom` is the plain shrink and fade; the others bend it.
    style: anim.Style = .zoom,
};

var conn: *c.xcb_connection_t = undefined;
var screen: *c.xcb_screen_t = undefined;
var root: c.xcb_window_t = 0;
var overlay: c.xcb_window_t = 0;
var owner_window: c.xcb_window_t = 0;
/// _NET_WM_CM_Sn: owned only while compositing. Programs draw their shadows into a margin round their windows
/// when it is, and with nothing compositing that margin shows black.
var a_compositing: c.xcb_atom_t = 0;
var damage_event: u8 = 0;
/// The first event number of the Shape extension (0: the server has none, windows are drawn as rectangles).
var shape_event: u8 = 0;
var screen_w: i32 = 0;
var screen_h: i32 = 0;
var renderer: *gl.Renderer = undefined;
/// Compositing is on (the windows are redirected and drawn here); off, this only waits to be asked.
var active = false;
var gl_failed = false;
var failed_frames: u32 = 0;
var screen_index: c_int = 0;

var wins: std.ArrayList(*Win) = .empty;
var ghosts: std.ArrayList(Ghost) = .empty;
var layers: std.ArrayList(gl.Layer) = .empty;
/// Cleared by the signal handler; read by the loop.
var running = std.atomic.Value(bool).init(true);

var cfg: config.Config = .{};

var a_opacity: c.xcb_atom_t = 0;
var a_current_desktop: c.xcb_atom_t = 0;
var a_active_window: c.xcb_atom_t = 0;
var a_transient_for: c.xcb_atom_t = 0;
var a_gtk_frame_extents: c.xcb_atom_t = 0;
var a_number_of_desktops: c.xcb_atom_t = 0;
var a_rootpmap: c.xcb_atom_t = 0;
var a_esetroot: c.xcb_atom_t = 0;
var a_request: c.xcb_atom_t = 0;

/// The root's background picture, if the session set one (_XROOTPMAP_ID).
var bg_tex: c.GLuint = 0;

// Effect state.
var ws_current: usize = 0;
var ws_count: usize = 4;
/// `count` is the number of desktops when the turn began: the cube keeps that many faces to its end, whatever happens meanwhile.
var cube_turn: ?struct { from: usize, to: usize, start_ms: u32, count: usize } = null;
/// Window animations made just before a workspace change (the window manager unmapping and mapping windows) are
/// not shown when the cube turns instead.
var quiet_until: u32 = 0;
const quiet_ms = 700;
/// When compositing starts with windows already showing, their pictures are fetched once more after things settle
/// (a program that does not redraw when asked would otherwise stay as it was first caught); 0 = nothing waiting.
var reseed_at: u32 = 0;
var zoom_now: f32 = 1;
var zoom_target: f32 = 1;
var zoom_ms: u32 = 0;
var filter: filters.Filter = .none;
var lens_on = false;
var finder_ms: u32 = 0;
var motion_ms: u32 = 0;
var snow: ?snow_mod.Snow = null;
var snow_ms: u32 = 0;
var night_ms: u32 = 0;
var night_cached: f32 = 0;
/// The window the screen is zoomed onto (screen pixels), or null while the zoom follows the pointer.
var zoom_win: ?[4]i32 = null;
var ripples: [fx.Post.max_ripples]struct { x: f32 = 0, y: f32 = 0, start_ms: u32 = 0, live: bool = false } = @splat(.{});
var ripple_last: [2]i32 = .{ -1000, -1000 };

var need_paint = true;
var animating = false;
var last_paint_ms: u32 = 0;

// ---- time -------------------------------------------------------------------------------------------------

fn nowMs() u32 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    const ms: i64 = @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    return @truncate(@as(u64, @bitCast(ms)));
}

// ---- X helpers --------------------------------------------------------------------------------------------

fn intern(name: []const u8) c.xcb_atom_t {
    const reply = c.xcb_intern_atom_reply(conn, c.xcb_intern_atom(conn, 0, @intCast(name.len), name.ptr), null) orelse return 0;
    defer std.c.free(reply);
    return reply.*.atom;
}

fn cardinal(win: c.xcb_window_t, prop: c.xcb_atom_t) ?u32 {
    const reply = c.xcb_get_property_reply(conn, c.xcb_get_property(conn, 0, win, prop, c.XCB_ATOM_CARDINAL, 0, 1), null) orelse return null;
    defer std.c.free(reply);
    if (reply.*.format != 32 or reply.*.value_len < 1) return null;
    const data: [*]const u32 = @ptrCast(@alignCast(c.xcb_get_property_value(reply)));
    return data[0];
}

/// A WINDOW property (the active window, WM_TRANSIENT_FOR); the type is not checked, the format is.
fn windowProp(win: c.xcb_window_t, prop: c.xcb_atom_t) ?c.xcb_window_t {
    const reply = c.xcb_get_property_reply(conn, c.xcb_get_property(conn, 0, win, prop, c.XCB_GET_PROPERTY_TYPE_ANY, 0, 1), null) orelse return null;
    defer std.c.free(reply);
    if (reply.*.format != 32 or reply.*.value_len < 1) return null;
    const data: [*]const u32 = @ptrCast(@alignCast(c.xcb_get_property_value(reply)));
    return if (data[0] == 0) null else data[0];
}

/// Whether `child` is a direct child of the frame `frame` (a client inside the window manager's frame).
fn frameHolds(frame: c.xcb_window_t, child: c.xcb_window_t) bool {
    const tree = c.xcb_query_tree_reply(conn, c.xcb_query_tree(conn, frame), null) orelse return false;
    defer std.c.free(tree);
    const kids = c.xcb_query_tree_children(tree)[0..@intCast(c.xcb_query_tree_children_length(tree))];
    for (kids) |k| if (k == child) return true;
    return false;
}

/// A PIXMAP property (the root pixmap that wallpaper tools set); `cardinal` would get an empty reply for it.
fn pixmapProp(win: c.xcb_window_t, prop: c.xcb_atom_t) ?u32 {
    const reply = c.xcb_get_property_reply(conn, c.xcb_get_property(conn, 0, win, prop, c.XCB_ATOM_PIXMAP, 0, 1), null) orelse return null;
    defer std.c.free(reply);
    if (reply.*.format != 32 or reply.*.value_len < 1) return null;
    const data: [*]const u32 = @ptrCast(@alignCast(c.xcb_get_property_value(reply)));
    return data[0];
}

// ---- windows ----------------------------------------------------------------------------------------------

fn findWin(id: c.xcb_window_t) ?*Win {
    for (wins.items) |w| if (w.id == id) return w;
    return null;
}

fn indexOf(w: *Win) ?usize {
    for (wins.items, 0..) |o, i| if (o == w) return i;
    return null;
}

fn readOpacity(w: *Win) void {
    if (cardinal(w.id, a_opacity)) |v| {
        w.opacity = @as(f32, @floatFromInt(v)) / 4294967295.0;
    } else {
        w.opacity = 1;
    }
}

/// Starts tracking a child of the root (its geometry and state are read here).
fn addWin(id: c.xcb_window_t) ?*Win {
    if (id == overlay or id == owner_window or findWin(id) != null) return null;
    const attr = c.xcb_get_window_attributes_reply(conn, c.xcb_get_window_attributes(conn, id), null) orelse return null;
    defer std.c.free(attr);
    if (attr.*._class == c.XCB_WINDOW_CLASS_INPUT_ONLY) return null;
    const geo = c.xcb_get_geometry_reply(conn, c.xcb_get_geometry(conn, id), null) orelse return null;
    defer std.c.free(geo);
    const w = gpa.create(Win) catch return null;
    w.* = .{ .id = id, .x = geo.*.x, .y = geo.*.y, .w = geo.*.width, .h = geo.*.height, .border = geo.*.border_width };
    w.mapped = attr.*.map_state == c.XCB_MAP_STATE_VIEWABLE;
    w.has_alpha = geo.*.depth == 32;
    wins.append(gpa, w) catch {
        gpa.destroy(w);
        return null;
    };
    _ = c.xcb_change_window_attributes(conn, id, c.XCB_CW_EVENT_MASK, &[_]u32{c.XCB_EVENT_MASK_PROPERTY_CHANGE});
    if (shape_event != 0) _ = c.xcb_shape_select_input(conn, id, 1);
    w.damage = c.xcb_generate_id(conn);
    _ = c.xcb_damage_create(conn, w.damage, id, c.XCB_DAMAGE_REPORT_LEVEL_RAW_RECTANGLES);
    readOpacity(w);
    return w;
}

/// How a window that goes away leaves: the close-effect key (burn and shatter are Wayland only and fade here).
fn closeStyle(seed: u32) anim.Style {
    return switch (cfg.effects.close_effect) {
        .slide => .slide,
        .tv => .tv,
        .genie => .genie,
        .dream => .dream,
        .spin => .spin,
        .flip => .flip,
        .fall => .fall,
        .accordion => .accordion,
        .random => anim.random_styles[((seed *% 2654435761) >> 7) % anim.random_styles.len],
        .fade, .burn, .shatter => .zoom,
    };
}

/// Stops tracking a window. Its last picture becomes a ghost that fades, when animations are on and it was showing.
fn dropWin(w: *Win, animate: bool) void {
    const was_showing = w.mapped and w.tex != 0;
    if (animate and was_showing and cfg.effects.animations and !quiet(nowMs(), quiet_until)) {
        ghosts.append(gpa, .{ .tex = w.tex, .x = w.x + w.border, .y = w.y + w.border, .w = w.tw, .h = w.th, .has_alpha = w.has_alpha, .opacity = w.opacity, .start_ms = nowMs(), .duration_ms = cfg.effects.animation_ms, .style = closeStyle(nowMs()) }) catch renderer.deleteTexture(w.tex);
    } else {
        renderer.deleteTexture(w.tex);
    }
    w.tex = 0;
    // For a window that is gone the server has dropped it already, and says
    // so with an error that does no harm.
    _ = c.xcb_damage_destroy(conn, w.damage);
    focus_dirty = true;
    if (indexOf(w)) |i| _ = wins.orderedRemove(i);
    if (w.shape) |sh| gpa.free(sh);
    gpa.destroy(w);
    need_paint = true;
}

fn mapWin(w: *Win) void {
    if (w.mapped) return;
    w.mapped = true;
    focus_dirty = true;
    w.full = true;
    w.dw = 0;
    if (cfg.effects.animations and !quiet(nowMs(), quiet_until)) {
        const now = nowMs();
        w.open = .{
            .kind = .open,
            .style = config.styleOf(cfg.effects.open_style, now),
            // A genie runs to the bottom middle of the screen, where the taskbar usually is.
            .target_x = @as(f32, @floatFromInt(screen_w)) / 2,
            .target_y = @floatFromInt(screen_h),
            .start_ms = now,
            .duration_ms = cfg.effects.animation_ms,
        };
    }
    need_paint = true;
}

fn unmapWin(w: *Win) void {
    if (!w.mapped) return;
    w.mapped = false;
    if (w.tex != 0) {
        if (cfg.effects.animations and !quiet(nowMs(), quiet_until)) {
            ghosts.append(gpa, .{ .tex = w.tex, .x = w.x + w.border, .y = w.y + w.border, .w = w.tw, .h = w.th, .has_alpha = w.has_alpha, .opacity = w.opacity, .start_ms = nowMs(), .duration_ms = cfg.effects.animation_ms, .style = closeStyle(nowMs()) }) catch renderer.deleteTexture(w.tex);
        } else {
            renderer.deleteTexture(w.tex);
        }
        w.tex = 0;
    }
    w.open = null;
    need_paint = true;
}

/// Puts the windows in the order the X server stacks them (bottom to top). The events only say what
/// a window sits above; one that names a window xcomp does not track (an input-only helper) cannot be
/// placed from the list alone, and a wrong guess put the desktop window over the applications.
fn resyncStack() void {
    const tree = c.xcb_query_tree_reply(conn, c.xcb_query_tree(conn, root), null) orelse return;
    defer std.c.free(tree);
    const kids = c.xcb_query_tree_children(tree)[0..@intCast(c.xcb_query_tree_children_length(tree))];
    var ordered: std.ArrayList(*Win) = .empty;
    defer ordered.deinit(gpa);
    for (kids) |id| if (findWin(id)) |w| ordered.append(gpa, w) catch return;
    // Tracked windows the tree no longer lists keep their place, above the rest.
    for (wins.items) |w| {
        var listed = false;
        for (ordered.items) |o| if (o == w) {
            listed = true;
        };
        if (!listed) ordered.append(gpa, w) catch return;
    }
    wins.clearRetainingCapacity();
    wins.appendSlice(gpa, ordered.items) catch {};
}

/// The last window and sibling the server was asked about, so the same disagreement is not asked again.
var resolved_id: c.xcb_window_t = 0;
var resolved_above: c.xcb_window_t = 0;

/// What xcomp's own list says is directly below `w` (0: nothing).
fn belowInList(w: *Win) c.xcb_window_t {
    const i = indexOf(w) orelse return 0;
    return if (i == 0) 0 else wins.items[i - 1].id;
}

fn scanTree() void {
    const tree = c.xcb_query_tree_reply(conn, c.xcb_query_tree(conn, root), null) orelse return;
    defer std.c.free(tree);
    const kids = c.xcb_query_tree_children(tree)[0..@intCast(c.xcb_query_tree_children_length(tree))];
    for (kids) |id| _ = addWin(id);
}

/// Redirecting a window that is already showing keeps only its own pixels, not its child windows' (a client
/// inside the window manager's frame): so every child is asked to paint again, with an Expose.
fn repaintClients() void {
    for (wins.items) |w| {
        // A window with no frame around it (a client the window manager leaves alone) is the one that
        // has to repaint, not a child of it.
        _ = c.xcb_clear_area(conn, 1, w.id, 0, 0, 0, 0);
        const tree = c.xcb_query_tree_reply(conn, c.xcb_query_tree(conn, w.id), null) orelse continue;
        defer std.c.free(tree);
        const kids = c.xcb_query_tree_children(tree)[0..@intCast(c.xcb_query_tree_children_length(tree))];
        for (kids) |k| _ = c.xcb_clear_area(conn, 1, k, 0, 0, 0, 0);
    }
}

/// Asks the server whether the window is shaped, and for its outline.
fn loadShape(w: *Win) void {
    w.shape_known = true;
    if (w.shape) |old| gpa.free(old);
    w.shape = null;
    const ext = c.xcb_shape_query_extents_reply(conn, c.xcb_shape_query_extents(conn, w.id), null) orelse return;
    const shaped = ext.*.bounding_shaped != 0;
    std.c.free(ext);
    if (!shaped) return;
    const reply = c.xcb_shape_get_rectangles_reply(conn, c.xcb_shape_get_rectangles(conn, w.id, c.XCB_SHAPE_SK_BOUNDING), null) orelse return;
    defer std.c.free(reply);
    const n: usize = std.math.cast(usize, c.xcb_shape_get_rectangles_rectangles_length(reply)) orelse return;
    // A great many rectangles cost more than they are worth: the window is drawn whole then.
    if (n == 0 or n > 4096) return;
    const src = c.xcb_shape_get_rectangles_rectangles(reply)[0..n];
    w.shape = gpa.dupe(c.xcb_rectangle_t, src) catch null;
}

/// Makes the pixels of `data` (the rectangle rx,ry,rw,rh of the window's picture) opaque inside the outline and
/// empty outside it. The outline counts from the window's outer corner, the picture from inside its border.
fn maskShape(rects: []const c.xcb_rectangle_t, border: i32, rx: i32, ry: i32, rw: i32, rh: i32, data: []u8, argb: bool) void {
    const width: usize = @intCast(rw);
    const row_in = gpa.alloc(bool, width) catch return;
    defer gpa.free(row_in);
    var y: i32 = 0;
    while (y < rh) : (y += 1) {
        @memset(row_in, false);
        const py = ry + y + border;
        for (rects) |r| {
            if (py < r.y or py >= @as(i32, r.y) + r.height) continue;
            const x0 = std.math.clamp(@as(i32, r.x) - border - rx, 0, rw);
            const x1 = std.math.clamp(@as(i32, r.x) + r.width - border - rx, 0, rw);
            if (x1 > x0) @memset(row_in[@intCast(x0)..@intCast(x1)], true);
        }
        const base: usize = @as(usize, @intCast(y)) * width * 4;
        for (row_in, 0..) |inside, x| {
            const px = data[base + x * 4 ..][0..4];
            if (inside) {
                if (!argb) px[3] = 255;
            } else {
                px.* = .{ 0, 0, 0, 0 };
            }
        }
    }
}

/// Fetches what changed of a window's picture and puts it in its texture.
fn refresh(w: *Win) void {
    if (!w.mapped or w.w <= 0 or w.h <= 0) return;
    if (w.unsupported) {
        _ = c.xcb_damage_subtract(conn, w.damage, c.XCB_NONE, c.XCB_NONE);
        w.dw = 0;
        return;
    }
    const side = renderer.maxTextureSize();
    const pixels = @as(u64, @intCast(w.w)) * @as(u64, @intCast(w.h));
    if (w.w > side or w.h > side or pixels > most_copied_pixels or texturePixels(w) + pixels > most_texture_pixels) {
        // Not drawn, and its damage taken so that it is not tried at every frame.
        _ = c.xcb_damage_subtract(conn, w.damage, c.XCB_NONE, c.XCB_NONE);
        w.dw = 0;
        renderer.deleteTexture(w.tex);
        w.tex = 0;
        return;
    }
    if (w.tex == 0) {
        w.tex = renderer.newTexture();
        w.full = true;
    }
    if (w.w != w.tw or w.h != w.th) w.full = true;
    var rx: i32 = 0;
    var ry: i32 = 0;
    var rw: i32 = w.w;
    var rh: i32 = w.h;
    if (!w.full) {
        if (w.dw <= 0) return;
        rx = std.math.clamp(w.dx, 0, w.w - 1);
        ry = std.math.clamp(w.dy, 0, w.h - 1);
        rw = @min(w.dw, w.w - rx);
        rh = @min(w.dh, w.h - ry);
        if (rw <= 0 or rh <= 0) return;
    }
    // Clear the damage first: what is painted after this fetch raises it again.
    _ = c.xcb_damage_subtract(conn, w.damage, c.XCB_NONE, c.XCB_NONE);
    w.dw = 0;
    const cookie = c.xcb_get_image(conn, c.XCB_IMAGE_FORMAT_Z_PIXMAP, w.id, @intCast(rx), @intCast(ry), @intCast(rw), @intCast(rh), 0xffffffff);
    const reply = c.xcb_get_image_reply(conn, cookie, null) orelse {
        // The window went away or was resized meanwhile; the events say which.
        w.full = true;
        return;
    };
    defer std.c.free(reply);
    const len: usize = std.math.cast(usize, c.xcb_get_image_data_length(reply)) orelse return;
    const need: usize = @as(usize, @intCast(rw)) * @as(usize, @intCast(rh)) * 4;
    if (len != need) {
        warn("window {x}: a {d}-bit picture is not handled", .{ w.id, reply.*.depth });
        // Said once, and the window is not drawn: its texture has no picture (it would show black).
        w.unsupported = true;
        renderer.deleteTexture(w.tex);
        w.tex = 0;
        w.tw = 0;
        w.th = 0;
        return;
    }
    const data = c.xcb_get_image_data(reply)[0..len];
    w.has_alpha = reply.*.depth == 32;
    if (shape_event != 0) {
        if (!w.shape_known) loadShape(w);
        if (w.shape) |rects| {
            // Outside the outline nothing is drawn: a round or odd-shaped window keeps its shape.
            maskShape(rects, w.border, rx, ry, rw, rh, data, reply.*.depth == 32);
            w.has_alpha = true;
        }
    }
    if (w.full) {
        // A failed upload leaves the window to be fetched whole again at its next change.
        if (!renderer.setImage(gpa, w.tex, rw, rh, data)) return;
        w.tw = rw;
        w.th = rh;
        w.full = false;
    } else if (!renderer.subImage(gpa, w.tex, rx, ry, rw, rh, data)) {
        w.full = true;
    }
}

/// A new resolution, or a screen plugged in or taken away.
fn screenResized(width: u16, height: u16) void {
    if (width == screen_w and height == screen_h) return;
    screen_w = width;
    screen_h = height;
    if (!active) return;
    renderer.resize(screen_w, screen_h);
    loadBackground();
    need_paint = true;
}

/// The largest window whose picture is copied: more would take hundreds of
/// megabytes at a time, and a program may make a window of any size.
const most_copied_pixels = 8192 * 8192;

/// The most pixels all the window textures together may hold (384 MiB): a program that maps many large
/// windows would otherwise take all the memory of the machine.
const most_texture_pixels: u64 = 96 * 1024 * 1024;

/// The pixels the textures of the windows other than `except` hold.
fn texturePixels(except: *const Win) u64 {
    var sum: u64 = 0;
    for (wins.items) |o| {
        if (o == except or o.tex == 0 or o.tw <= 0 or o.th <= 0) continue;
        sum += @as(u64, @intCast(o.tw)) * @as(u64, @intCast(o.th));
    }
    return sum;
}

fn loadBackground() void {
    renderer.deleteTexture(bg_tex);
    bg_tex = 0;
    const pm = pixmapProp(root, a_rootpmap) orelse pixmapProp(root, a_esetroot) orelse return;
    const geo = c.xcb_get_geometry_reply(conn, c.xcb_get_geometry(conn, pm), null) orelse return;
    defer std.c.free(geo);
    // A picture the graphics card cannot hold (or that would take hundreds of megabytes to copy) is not drawn.
    const side: u32 = @intCast(renderer.maxTextureSize());
    if (geo.*.width == 0 or geo.*.height == 0 or geo.*.width > side or geo.*.height > side) return;
    if (@as(u64, geo.*.width) * geo.*.height > most_copied_pixels) return;
    const reply = c.xcb_get_image_reply(conn, c.xcb_get_image(conn, c.XCB_IMAGE_FORMAT_Z_PIXMAP, pm, 0, 0, geo.*.width, geo.*.height, 0xffffffff), null) orelse return;
    defer std.c.free(reply);
    const len: usize = @intCast(c.xcb_get_image_data_length(reply));
    if (len != @as(usize, geo.*.width) * geo.*.height * 4) return;
    bg_tex = renderer.newTexture();
    _ = renderer.setImage(gpa, bg_tex, geo.*.width, geo.*.height, c.xcb_get_image_data(reply)[0..len]);
}

// ---- effects ----------------------------------------------------------------------------------------------

fn pointer() [2]i32 {
    const reply = c.xcb_query_pointer_reply(conn, c.xcb_query_pointer(conn, root), null) orelse return .{ 0, 0 };
    defer std.c.free(reply);
    return .{ reply.*.root_x, reply.*.root_y };
}

fn zoomMoving() bool {
    return @abs(zoom_now - zoom_target) > 0.002;
}

fn tickZoom(now: u32) void {
    if (!zoomMoving()) {
        zoom_now = zoom_target;
        if (zoom_target == 1) zoom_win = null;
        return;
    }
    const dt: f32 = @floatFromInt(@min(now -% zoom_ms, 100));
    zoom_ms = now;
    const k = 1 - std.math.pow(f32, 0.8, dt / 16.0);
    zoom_now += (zoom_target - zoom_now) * k;
}

fn zoomBy(factor: f32) void {
    if (!cfg.effects.zoom) return;
    zoom_win = null;
    zoom_target = std.math.clamp(zoom_target * factor, 1.0, 8.0);
    if (zoom_target < 1.05) zoom_target = 1.0;
    zoom_ms = nowMs();
    need_paint = true;
}

/// Zooms the screen onto the active window so that it fills most of it, or back out when it already is.
fn zoomWindow() void {
    if (!cfg.effects.zoom) return;
    if (zoom_win != null and zoom_target > 1) {
        zoom_target = 1;
        zoom_ms = nowMs();
        need_paint = true;
        return;
    }
    const active_client = windowProp(root, a_active_window) orelse {
        debugLog("zoom-window: no active window", .{});
        return;
    };
    // The active window is a client inside the window manager's frame: find the frame that holds it.
    var found: ?*Win = null;
    for (wins.items) |w| {
        if (!w.mapped) continue;
        if (w.id == active_client or frameHolds(w.id, active_client)) found = w;
    }
    const w = found orelse {
        debugLog("zoom-window: no window holds the active window {x}", .{active_client});
        return;
    };
    const sw: f32 = @floatFromInt(screen_w);
    const sh: f32 = @floatFromInt(screen_h);
    const fit = zoomfit.fit(.{
        .x = @as(f32, @floatFromInt(w.x)) / sw,
        .y = @as(f32, @floatFromInt(w.y)) / sh,
        .w = @as(f32, @floatFromInt(w.w + 2 * w.border)) / sw,
        .h = @as(f32, @floatFromInt(w.h + 2 * w.border)) / sh,
    }, 0.92);
    if (fit.zoom <= 1.05) return;
    zoom_win = .{ w.x, w.y, w.w + 2 * w.border, w.h + 2 * w.border };
    zoom_target = fit.zoom;
    zoom_ms = nowMs();
    need_paint = true;
}

fn addRipple(now: u32, x: i32, y: i32) void {
    var slot: usize = 0;
    var oldest: u32 = 0;
    for (ripples, 0..) |r, i| {
        if (!r.live) {
            slot = i;
            break;
        }
        const age = now -% r.start_ms;
        if (age >= oldest) {
            oldest = age;
            slot = i;
        }
    }
    ripples[slot] = .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .start_ms = now, .live = true };
}

fn ripplesLive() bool {
    for (ripples) |r| if (r.live) return true;
    return false;
}

fn perform(req: fx.Request) void {
    switch (req) {
        .zoom_in => zoomBy(1.0 + @as(f32, @floatFromInt(cfg.effects.zoom_step)) / 100.0),
        .zoom_out => zoomBy(1.0 / (1.0 + @as(f32, @floatFromInt(cfg.effects.zoom_step)) / 100.0)),
        .zoom_window => zoomWindow(),
        .zoom_reset => {
            zoom_win = null;
            zoom_target = 1;
            zoom_ms = nowMs();
            need_paint = true;
        },
        .next_filter => {
            filter = filter.next();
            need_paint = true;
        },
        .show_pointer => {
            finder_ms = nowMs();
            need_paint = true;
        },
        .lens => if (cfg.effects.lens) {
            lens_on = !lens_on;
            need_paint = true;
        },
        _ => {},
    }
    if (!active) reconcile();
}

fn currentPost(now: u32) gl.Post {
    var p: gl.Post = .{};
    const sw: f32 = @floatFromInt(screen_w);
    const sh: f32 = @floatFromInt(screen_h);
    var ptr_known = false;
    var ptr: [2]i32 = .{ 0, 0 };
    if (zoom_now > 1.001 or (lens_on and cfg.effects.lens)) {
        ptr = pointer();
        ptr_known = true;
    }
    // Screen fractions here are from the bottom, as GL has them.
    if (zoom_now > 1.001) {
        p.zoom = zoom_now;
        p.fx = std.math.clamp(@as(f32, @floatFromInt(ptr[0])) / sw, 0, 1);
        p.fy = std.math.clamp(1 - @as(f32, @floatFromInt(ptr[1])) / sh, 0, 1);
        if (zoom_win) |zw| {
            // Zoomed onto a window: the focus keeps its centre in the middle of the screen at every step.
            const cx = (@as(f32, @floatFromInt(zw[0])) + @as(f32, @floatFromInt(zw[2])) / 2) / sw;
            const cy = 1 - (@as(f32, @floatFromInt(zw[1])) + @as(f32, @floatFromInt(zw[3])) / 2) / sh;
            p.fx = zoomfit.focusFor(cx, zoom_now);
            p.fy = zoomfit.focusFor(cy, zoom_now);
        }
    }
    if (lens_on and cfg.effects.lens and ptr_known) {
        p.lens_x = std.math.clamp(@as(f32, @floatFromInt(ptr[0])) / sw, 0, 1);
        p.lens_y = std.math.clamp(1 - @as(f32, @floatFromInt(ptr[1])) / sh, 0, 1);
        p.lens_r = 0.2;
        p.lens_zoom = 2.5;
    }
    if (cfg.effects.water or ripplesLive()) {
        for (&ripples) |*r| {
            if (!r.live) continue;
            const f = anim.fraction(.{ .kind = .open, .start_ms = r.start_ms, .duration_ms = 1700 }, now);
            if (f >= 1) {
                r.live = false;
                continue;
            }
            p.ripples[p.ripple_count] = .{ r.x / sw, 1 - r.y / sh, 0.01 + 0.4 * anim.easeOut(f), 1 - f };
            p.ripple_count += 1;
        }
    }
    if (cfg.effects.motion_blur) {
        // Weather, ripples and the pointer finder run all the time; they are not movement to blur.
        if (windowsMoving()) motion_ms = now;
        const since = now -% motion_ms;
        if (motion_ms != 0 and since < 180) p.motion = @as(f32, @floatFromInt(cfg.effects.motion_blur_amount)) / 100.0 * (1 - @as(f32, @floatFromInt(since)) / 180.0);
    }
    const night = nightAmount(now);
    if (filter != .none or night > 0) {
        var m = filters.matrixFor(filter);
        if (night > 0) m = nightlight.apply(m, cfg.effects.night_temperature, night);
        p.m = fx.fromRows(m.rows);
        p.off = m.off;
    }
    return p;
}

/// How desktops are changed: `workspace-switch`, or the cube for the older `cube = true`.
fn switchStyle() config.WorkspaceSwitch {
    if (cfg.effects.workspace_switch != .none) return cfg.effects.workspace_switch;
    return if (cfg.effects.cube) .cube else .none;
}

fn currentCube(now: u32) ?gl.Cube {
    const turn = cube_turn orelse return null;
    const ms = anim.switchMs(cfg.effects.animation_ms, cfg.effects.switch_speed);
    const flat: ?cube_mod.Switch = switch (switchStyle()) {
        .none, .cube => null,
        inline else => |named| @field(cube_mod.Switch, @tagName(named)),
    };
    const f = anim.fraction(.{ .kind = .open, .start_ms = turn.start_ms, .duration_ms = ms }, now);
    if (f >= 1) {
        cube_turn = null;
        return null;
    }
    return .{
        .pos = cube_mod.position(turn.from, turn.to, turn.count, anim.easeOut(f)),
        .tilt = if (flat == null) 0.28 * @sin(std.math.pi * f) else 0,
        .count = turn.count,
        .from = turn.from,
        .to = turn.to,
        .style = flat,
        .forward = turn.to > turn.from,
        .progress = anim.easeOut(f),
    };
}

/// Whether `now` is still inside the quiet time that ends at `until`; both wrap after 49.7 days.
fn quiet(now: u32, until: u32) bool {
    const left = until -% now;
    return left > 0 and left <= quiet_ms;
}

test "the quiet time survives the clock wrapping" {
    const until = @as(u32, std.math.maxInt(u32) - 100) +% quiet_ms;
    try std.testing.expect(quiet(std.math.maxInt(u32) - 100, until));
    try std.testing.expect(quiet(5, until));
    try std.testing.expect(!quiet(until, until));
    try std.testing.expect(!quiet(1_000_000, until));
    try std.testing.expect(!quiet(3_000_000_000, 0));
}

fn onDesktopChanged() void {
    const now_ws: usize = @min(cardinal(root, a_current_desktop) orelse 0, 8);
    if (now_ws == ws_current) return;
    const from = ws_current;
    ws_current = now_ws;
    if (switchStyle() == .none or (switchStyle() == .cube and ws_count < 3) or from >= ws_count or now_ws >= ws_count) return;
    const now = nowMs();
    // The window manager has unmapped and mapped windows for this change: they are not shown fading.
    quiet_until = now +% quiet_ms;
    var i = ghosts.items.len;
    while (i > 0) : (i -= 1) {
        if (now -% ghosts.items[i - 1].start_ms < 400) {
            renderer.deleteTexture(ghosts.items[i - 1].tex);
            _ = ghosts.orderedRemove(i - 1);
        }
    }
    for (wins.items) |w| w.open = null;
    cube_turn = .{ .from = from, .to = now_ws, .start_ms = now, .count = ws_count };
    need_paint = true;
}

// ---- the frame --------------------------------------------------------------------------------------------

/// The frame of the active window and of the window it is a dialog for (to dim), found again when either changed.
var active_id: c.xcb_window_t = 0;
var dim_id: c.xcb_window_t = 0;
var focus_dirty = true;

fn frameOf(client: c.xcb_window_t) c.xcb_window_t {
    for (wins.items) |w| {
        if (!w.mapped) continue;
        if (w.id == client or frameHolds(w.id, client)) return w.id;
    }
    return 0;
}

fn refreshFocus() void {
    focus_dirty = false;
    active_id = 0;
    dim_id = 0;
    const client = windowProp(root, a_active_window) orelse return;
    active_id = frameOf(client);
    if (cfg.effects.dim_parent == 0) return;
    // A dialog dims the window it belongs to (one level: the frame's own transient-for, when the client has none).
    var up = windowProp(client, a_transient_for);
    if (up == null and active_id != client and active_id != 0) up = windowProp(active_id, a_transient_for);
    if (up) |parent| dim_id = frameOf(parent);
}

/// Whether a window keeps a shadow margin of its own (_GTK_FRAME_EXTENTS with any side not zero).
fn hasOwnShadow(id: c.xcb_window_t) bool {
    const reply = c.xcb_get_property_reply(conn, c.xcb_get_property(conn, 0, id, a_gtk_frame_extents, c.XCB_ATOM_CARDINAL, 0, 4), null) orelse return false;
    defer std.c.free(reply);
    if (reply.*.format != 32 or c.xcb_get_property_value_length(reply) < 16) return false;
    const v: [*]const u32 = @ptrCast(@alignCast(c.xcb_get_property_value(reply)));
    return (v[0] | v[1] | v[2] | v[3]) != 0;
}

/// How this window is dressed: a soft shadow, rounded corners, a glow while it has the focus. A window that fills the
/// screen (the desktop, a panel across it, a maximized window) stays square and has none.
fn lookOf(w: *Win, x: f32, y: f32, lw: f32, lh: f32) ?anim.Look {
    const e = cfg.effects;
    if (e.shadow_size == 0 and e.corner_radius == 0 and !e.focus_glow) return null;
    const sw: f32 = @floatFromInt(screen_w);
    const sh: f32 = @floatFromInt(screen_h);
    if (lw >= sw - 1 or lh >= sh - 1) return null;
    if (w.own_shadow == null) w.own_shadow = hasOwnShadow(w.id);
    if (w.own_shadow.?) return null;
    var look: anim.Look = .{ .x = x, .y = y, .w = lw, .h = lh };
    look.radius = @floatFromInt(e.corner_radius);
    look.shadow_size = @floatFromInt(e.shadow_size);
    look.shadow_alpha = @as(f32, @floatFromInt(e.shadow_strength)) / 100.0;
    look.shadow_dy = look.shadow_size * 0.25;
    if (e.focus_glow and active_id == w.id) {
        look.glow = .{ e.glow_color[0], e.glow_color[1], e.glow_color[2], 0.8 };
        look.glow_size = 14;
    }
    return look;
}

fn buildLayers(now: u32) void {
    if (focus_dirty) refreshFocus();
    layers.clearRetainingCapacity();
    const sw: f32 = @floatFromInt(screen_w);
    const sh: f32 = @floatFromInt(screen_h);
    if (bg_tex != 0) layers.append(gpa, .{ .tex = bg_tex, .x = 0, .y = 0, .w = sw, .h = sh }) catch {};
    for (wins.items) |w| {
        if (!w.mapped) continue;
        if (w.tex == 0) {
            // Nothing to animate: a window that is not drawn must not keep the frames coming.
            w.open = null;
            continue;
        }
        const x: f32 = @floatFromInt(w.x + w.border);
        const y: f32 = @floatFromInt(w.y + w.border);
        const lw: f32 = @floatFromInt(w.tw);
        const lh: f32 = @floatFromInt(w.th);
        var xf: anim.Xf = .{ .ax = x + lw / 2, .ay = y + lh / 2 };
        var bent: anim.Deform = .{};
        var is_bent = false;
        if (w.open) |a| {
            xf = anim.atStyled(a, now, x, y, lw, lh, sh, &bent);
            is_bent = xf.deform != null;
            xf.deform = null; // the layer carries its own copy
            if (anim.done(a, now)) w.open = null;
        }
        const tint = if (dim_id == w.id) 1 - @as(f32, @floatFromInt(cfg.effects.dim_parent)) / 100.0 else 1;
        layers.append(gpa, .{
            .tex = w.tex,
            .x = x,
            .y = y,
            .w = lw,
            .h = lh,
            .alpha = w.opacity,
            .has_alpha = w.has_alpha,
            .tint = .{ tint, tint, tint },
            .xf = xf,
            .deform = if (is_bent) bent else null,
            .look = lookOf(w, x, y, lw, lh),
            .blur = cfg.effects.blur and w.opacity < 0.995,
        }) catch {};
    }
    var i: usize = 0;
    while (i < ghosts.items.len) {
        const g = ghosts.items[i];
        const f = anim.fraction(.{ .kind = .open, .start_ms = g.start_ms, .duration_ms = g.duration_ms }, now);
        if (f >= 1) {
            renderer.deleteTexture(g.tex);
            _ = ghosts.orderedRemove(i);
            continue;
        }
        const p = anim.easeOut(f);
        const gx: f32 = @floatFromInt(g.x);
        const gy: f32 = @floatFromInt(g.y);
        const gw: f32 = @floatFromInt(g.w);
        const gh: f32 = @floatFromInt(g.h);
        if (g.style == .zoom) {
            layers.append(gpa, .{ .tex = g.tex, .x = gx, .y = gy, .w = gw, .h = gh, .alpha = g.opacity, .has_alpha = g.has_alpha, .xf = .{ .scale = 1 - 0.12 * p, .alpha = 1 - p, .ax = gx + gw / 2, .ay = gy + gh / 2 } }) catch {};
        } else {
            var bent: anim.Deform = .{};
            const a: anim.Anim = .{ .kind = .minimize, .style = g.style, .target_x = sw / 2, .target_y = sh, .start_ms = g.start_ms, .duration_ms = g.duration_ms };
            var xf = anim.atStyled(a, now, gx, gy, gw, gh, sh, &bent);
            const is_bent = xf.deform != null;
            xf.deform = null;
            layers.append(gpa, .{ .tex = g.tex, .x = gx, .y = gy, .w = gw, .h = gh, .alpha = g.opacity, .has_alpha = g.has_alpha, .xf = xf, .deform = if (is_bent) bent else null }) catch {};
        }
        i += 1;
    }
    // Snow and the pointer finder, over everything.
    if (weatherKind()) |kind| {
        const count = @max(1, snow_mod.baseCount(kind) * cfg.effects.weather_amount / 100);
        const speed: f32 = @as(f32, @floatFromInt(cfg.effects.weather_speed)) / 100.0;
        // Another kind, amount or speed starts the weather again.
        if (snow == null or snow.?.kind != kind or snow.?.count != @min(count, snow_mod.max_flakes) or snow.?.speed != speed)
            snow = snow_mod.Snow.initKind(kind, sw, sh, count, speed, @as(u64, now) | 1);
        const dt: f32 = @as(f32, @floatFromInt(@min(now -% snow_ms, 100))) / 1000.0;
        snow_ms = now;
        snow.?.step(dt, sw, sh);
        var dots: [snow_mod.max_dots]snow_mod.Dot = undefined;
        const n = snow.?.dots(&dots);
        for (dots[0..n]) |d| {
            // Fireflies are drawn as soft dots here (the Wayland compositor adds their light to what is behind).
            const tex = if (d.ring) renderer.ring_tex else renderer.dot_tex;
            layers.append(gpa, .{ .tex = tex, .x = d.x - d.radius, .y = d.y - d.radius, .w = d.radius * 2, .h = d.radius * 2, .alpha = d.alpha, .has_alpha = true, .tint = d.tint }) catch break;
        }
    } else snow = null;
    if (finder_ms != 0) {
        const f = anim.fraction(.{ .kind = .open, .start_ms = finder_ms, .duration_ms = 900 }, now);
        if (f >= 1) {
            finder_ms = 0;
        } else {
            const ptr = pointer();
            const r = 30 + 160 * anim.easeOut(f);
            const px: f32 = @floatFromInt(ptr[0]);
            const py: f32 = @floatFromInt(ptr[1]);
            layers.append(gpa, .{ .tex = renderer.ring_tex, .x = px - r, .y = py - r, .w = r * 2, .h = r * 2, .alpha = 1 - f, .has_alpha = true, .tint = .{ 0.4, 0.7, 1 } }) catch {};
        }
    }
}

fn weatherKind() ?snow_mod.Kind {
    return switch (cfg.effects.weather) {
        .none => if (cfg.effects.snow) snow_mod.Kind.snow else null,
        inline else => |named| @field(snow_mod.Kind, @tagName(named)),
    };
}

const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8 };
extern "c" fn localtime_r(t: *const i64, out: *Tm) ?*Tm;

/// Minutes after midnight, local time.
fn localMinutes() u32 {
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &now);
    const secs: i64 = @intCast(now.sec);
    var tm: Tm = undefined;
    if (localtime_r(&secs, &tm) == null) return 0;
    return @intCast(@as(i32, tm.hour) * 60 + @as(i32, tm.min));
}

/// How far into the evening warmth the screen is (0 to 1); asked at most every few seconds, it only changes by the minute.
fn nightAmount(now: u32) f32 {
    if (!cfg.effects.night_light) return 0;
    if (night_ms == 0 or now -% night_ms >= 5000) {
        night_ms = now | 1;
        night_cached = nightlight.strength(localMinutes(), cfg.effects.night_start, cfg.effects.night_end, 30);
    }
    return night_cached;
}

/// Something on the screen is moving because of windows or the desktop (not the continuous effects).
fn windowsMoving() bool {
    if (ghosts.items.len > 0 or cube_turn != null or zoomMoving()) return true;
    for (wins.items) |w| if (w.open != null) return true;
    return false;
}

fn anyAnimation() bool {
    return windowsMoving() or ripplesLive() or finder_ms != 0 or weatherKind() != null;
}

fn paint() void {
    const now = nowMs();
    for (wins.items) |w| refresh(w);
    tickZoom(now);
    renderer.blur_passes = cfg.effects.blur_strength;
    buildLayers(now);
    const post = currentPost(now);
    const cube = currentCube(now);
    const keep = switchStyle() != .none and cube == null;
    if (renderer.frame(layers.items, post, cube, keep)) {
        failed_frames = 0;
    } else {
        // Said once. A screen that cannot be drawn must not stay covered by the last picture.
        if (failed_frames == 0) warn("a frame could not be drawn", .{});
        failed_frames +|= 1;
        if (failed_frames >= 5) {
            warn("drawing keeps failing: compositing is turned off", .{});
            failed_frames = 0;
            gl_failed = true;
            deactivate();
            return;
        }
        need_paint = true;
    }
    last_paint_ms = now;
    need_paint = false;
    animating = anyAnimation() or post.motion > 0;
}

// ---- events -----------------------------------------------------------------------------------------------

fn onDamage(ev: *const c.xcb_damage_notify_event_t) void {
    const w = findWin(ev.drawable) orelse return;
    if (!w.mapped) return;
    const a = ev.area;
    if (w.dw <= 0) {
        w.dx = a.x;
        w.dy = a.y;
        w.dw = a.width;
        w.dh = a.height;
    } else {
        const x0 = @min(w.dx, @as(i32, a.x));
        const y0 = @min(w.dy, @as(i32, a.y));
        const x1 = @max(w.dx + w.dw, @as(i32, a.x) + a.width);
        const y1 = @max(w.dy + w.dh, @as(i32, a.y) + a.height);
        w.dx = x0;
        w.dy = y0;
        w.dw = x1 - x0;
        w.dh = y1 - y0;
    }
    need_paint = true;
}

fn handle(ev: *c.xcb_generic_event_t) void {
    const kind = ev.response_type & 0x7f;
    // Another compositing manager has taken over: end whether or not compositing is on right now, so this
    // one never activates against it later.
    if (kind == c.XCB_SELECTION_CLEAR) {
        // Letting go of the compositing selection ourselves is reported too; only another owner ends us.
        const e: *c.xcb_selection_clear_event_t = @ptrCast(ev);
        const now = selectionOwner(e.selection);
        if (now == 0 or now == owner_window) return;
        warn("another compositing manager took over; ending", .{});
        if (active) deactivate();
        std.process.exit(0);
    }
    if (!active) {
        // Waiting: only requests, and the desktop being tracked for the cube's sake.
        if (kind == c.XCB_CLIENT_MESSAGE) {
            const e: *c.xcb_client_message_event_t = @ptrCast(ev);
            if (e.type == a_request and e.format == 32) perform(@fromBackingInt(@intCast(e.data.data32[0])));
        } else if (kind == c.XCB_PROPERTY_NOTIFY) {
            const e: *c.xcb_property_notify_event_t = @ptrCast(ev);
            if (e.window == root and e.atom == a_current_desktop) ws_current = @min(cardinal(root, a_current_desktop) orelse 0, 8);
        }
        return;
    }
    if (shape_event != 0 and kind == shape_event + c.XCB_SHAPE_NOTIFY) {
        const e: *c.xcb_shape_notify_event_t = @ptrCast(ev);
        if (e.shape_kind == c.XCB_SHAPE_SK_BOUNDING) if (findWin(e.affected_window)) |w| {
            w.shape_known = false;
            w.full = true;
            need_paint = true;
        };
        return;
    }
    if (kind == damage_event + c.XCB_DAMAGE_NOTIFY) {
        onDamage(@ptrCast(ev));
        return;
    }
    switch (kind) {
        c.XCB_CREATE_NOTIFY => {
            const e: *c.xcb_create_notify_event_t = @ptrCast(ev);
            if (e.parent == root) _ = addWin(e.window);
        },
        c.XCB_DESTROY_NOTIFY => {
            const e: *c.xcb_destroy_notify_event_t = @ptrCast(ev);
            if (findWin(e.window)) |w| dropWin(w, true);
        },
        c.XCB_REPARENT_NOTIFY => {
            const e: *c.xcb_reparent_notify_event_t = @ptrCast(ev);
            if (e.parent == root) {
                _ = addWin(e.window);
            } else if (findWin(e.window)) |w| dropWin(w, false);
        },
        c.XCB_MAP_NOTIFY => {
            const e: *c.xcb_map_notify_event_t = @ptrCast(ev);
            if (findWin(e.window)) |w| mapWin(w);
        },
        c.XCB_UNMAP_NOTIFY => {
            const e: *c.xcb_unmap_notify_event_t = @ptrCast(ev);
            if (findWin(e.window)) |w| unmapWin(w);
        },
        c.XCB_CONFIGURE_NOTIFY => {
            const e: *c.xcb_configure_notify_event_t = @ptrCast(ev);
            if (e.window == root) return screenResized(e.width, e.height);
            const w = findWin(e.window) orelse return;
            if (e.x != w.x or e.y != w.y) motion_ms = nowMs();
            if (e.width != w.w or e.height != w.h) w.full = true;
            w.x = e.x;
            w.y = e.y;
            w.w = e.width;
            w.h = e.height;
            w.border = e.border_width;
            // The usual move or resize leaves the order alone; only when the event disagrees with the list is
            // the server asked.
            if (belowInList(w) != e.above_sibling) {
                // A window above an untracked helper disagrees at every move: asked once for that pairing, not
                // at each step of a drag.
                if (resolved_id != w.id or resolved_above != e.above_sibling or findWin(e.above_sibling) != null) {
                    resyncStack();
                    resolved_id = w.id;
                    resolved_above = e.above_sibling;
                }
            }
            need_paint = true;
        },
        c.XCB_CIRCULATE_NOTIFY => {
            const e: *c.xcb_circulate_notify_event_t = @ptrCast(ev);
            if (findWin(e.window) == null) return;
            resyncStack();
            need_paint = true;
        },
        c.XCB_CLIENT_MESSAGE => {
            const e: *c.xcb_client_message_event_t = @ptrCast(ev);
            if (e.type == a_request and e.format == 32) perform(@fromBackingInt(@intCast(e.data.data32[0])));
        },
        c.XCB_PROPERTY_NOTIFY => {
            const e: *c.xcb_property_notify_event_t = @ptrCast(ev);
            if (e.window == root) {
                if (e.atom == a_current_desktop) onDesktopChanged();
                if (e.atom == a_active_window) {
                    focus_dirty = true;
                    need_paint = true;
                }
                if (e.atom == a_rootpmap or e.atom == a_esetroot) {
                    loadBackground();
                    need_paint = true;
                }
                if (e.atom == a_number_of_desktops) ws_count = std.math.clamp(cardinal(root, a_number_of_desktops) orelse 4, 1, 9);
            } else if (e.atom == a_gtk_frame_extents) {
                if (findWin(e.window)) |w| {
                    w.own_shadow = null;
                    need_paint = true;
                }
            } else if (e.atom == a_opacity) {
                if (findWin(e.window)) |w| {
                    readOpacity(w);
                    need_paint = true;
                }
            } else if (e.atom == a_transient_for) {
                focus_dirty = true;
                need_paint = true;
            }
        },
        else => {},
    }
}

// ---- settings ---------------------------------------------------------------------------------------------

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
    // What is in use stays unless a new file was read and understood, as in dkde-wm: an editor that saves by
    // renaming makes the file vanish for a moment, and a broken one must not switch the effects off.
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
    // The filter the key stepped to stays unless the file's own choice changed (any write to a watched file comes here).
    const old_filter = cfg.effects.filter;
    config.free(gpa, cfg);
    cfg = fresh;
    for (warnings.items) |w| warn("{s}: {s}", .{ path, w });
    var dkde_buf: [1024]u8 = undefined;
    if (dkdeToml(&dkde_buf)) |dkde_path| if (readFile(dkde_path)) |look| {
        defer gpa.free(look);
        if (config.reducedMotion(gpa, look)) config.calm(&cfg.effects);
    };
    if (cfg.effects.filter != old_filter) filter = cfg.effects.filter;
    if (!cfg.effects.zoom) zoom_target = 1;
    if (!cfg.effects.lens) lens_on = false;
    gl_failed = false;
    need_paint = true;
    if (a_request != 0) reconcile();
}

/// dkde.toml, for [accessibility] reduce-motion.
fn dkdeToml(buf: []u8) ?[:0]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |d| return std.fmt.bufPrintSentinel(buf, "{s}/dkde/dkde.toml", .{std.mem.span(d)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.config/dkde/dkde.toml", .{std.mem.span(home)}, 0) catch null;
}

var config_fd: c_int = -1;
var config_name_buf: [256]u8 = undefined;
var config_name: []const u8 = "compositor.toml";

fn watchConfig() void {
    var path_buf: [1024]u8 = undefined;
    const path = configPath(&path_buf) orelse return;
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return;
    var dir_buf: [1024]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}", .{path[0..slash]}, 0) catch return;
    _ = c.mkdir(dir.ptr, 0o755);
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
    var look_buf: [1024]u8 = undefined;
    if (dkdeToml(&look_buf)) |look| {
        const end = std.mem.lastIndexOfScalar(u8, look, '/') orelse return;
        var other_buf: [1024]u8 = undefined;
        const other = std.fmt.bufPrintSentinel(&other_buf, "{s}", .{look[0..end]}, 0) catch return;
        if (!std.mem.eql(u8, other, dir)) _ = c.inotify_add_watch(fd, other.ptr, c.IN_CLOSE_WRITE | c.IN_MOVED_TO | c.IN_DELETE | c.IN_MOVED_FROM);
    }
}

fn configChanged() bool {
    var buf: [4096]u8 align(@alignOf(c.struct_inotify_event)) = undefined;
    var changed = false;
    while (true) {
        const n = c.read(config_fd, &buf, buf.len);
        if (n <= 0) break;
        var off: usize = 0;
        while (off < @as(usize, @intCast(n))) {
            const head = @sizeOf(c.struct_inotify_event);
            if (off + head > @as(usize, @intCast(n))) break;
            const ev: *const c.struct_inotify_event = @ptrCast(@alignCast(&buf[off]));
            // An event without a name ends at its header; the name's bytes are looked at only when they were read.
            if (ev.len > 0 and off + head + ev.len <= @as(usize, @intCast(n))) {
                const name = std.mem.sliceTo(buf[off + head ..][0..ev.len], 0);
                if (std.mem.eql(u8, name, config_name) or std.mem.eql(u8, name, "dkde.toml")) changed = true;
            }
            off += head + ev.len;
        }
    }
    return changed;
}

// ---- turning compositing on and off ------------------------------------------------------------------------

/// Some setting asks for what only a compositing manager can do: while none does, windows are drawn by the X
/// server itself, with no extra cost.
fn configWants() bool {
    const e = cfg.effects;
    if (e.weather != .none or e.night_light or e.workspace_switch != .none or e.shadow_size > 0 or e.corner_radius > 0 or e.focus_glow or e.dim_parent > 0) return true;
    if (e.animations or e.blur or e.cube or e.snow or e.zoom or e.lens or e.water or e.motion_blur or e.trailfocus or e.opacify) return true;
    if (cfg.inactive_opacity < 0.999 or filter != .none) return true;
    for (cfg.rules) |r| if (r.opacity != null) return true;
    return false;
}

/// Something is on the screen that needs it right now (a filter or zoom someone switched on with a key, ...).
fn runtimeWants() bool {
    return filter != .none or zoom_target > 1.001 or zoomMoving() or lens_on or finder_ms != 0 or ripplesLive() or ghosts.items.len > 0 or cube_turn != null;
}

fn wanted() bool {
    return configWants() or runtimeWants();
}

fn selectionOwner(selection: c.xcb_atom_t) c.xcb_window_t {
    const reply = c.xcb_get_selection_owner_reply(conn, c.xcb_get_selection_owner(conn, selection), null) orelse return 0;
    defer std.c.free(reply);
    return reply.*.owner;
}

fn activate() void {
    if (active or gl_failed) return;
    // The focus may have moved while compositing was off: work out the glow and dim again.
    focus_dirty = true;
    const comp_v = c.xcb_composite_query_version_reply(conn, c.xcb_composite_query_version(conn, 0, 4), null) orelse {
        gl_failed = true;
        warn("the X server has no Composite extension: not compositing", .{});
        return;
    };
    const too_old = comp_v.*.major_version == 0 and comp_v.*.minor_version < 2;
    std.c.free(comp_v);
    if (too_old) {
        gl_failed = true;
        warn("Composite is older than 0.2 (no overlay window): not compositing", .{});
        return;
    }
    const ov = c.xcb_composite_get_overlay_window_reply(conn, c.xcb_composite_get_overlay_window(conn, root), null) orelse {
        gl_failed = true;
        warn("cannot get the composite overlay window: not compositing", .{});
        return;
    };
    overlay = ov.*.overlay_win;
    std.c.free(ov);
    // The overlay lets the pointer through to the windows below.
    const region = c.xcb_generate_id(conn);
    _ = c.xcb_xfixes_create_region(conn, region, 0, null);
    _ = c.xcb_xfixes_set_window_shape_region(conn, overlay, c.XCB_SHAPE_SK_INPUT, 0, 0, region);
    _ = c.xcb_xfixes_destroy_region(conn, region);
    // The screen may have changed size while compositing was off: those events are not followed then.
    if (c.xcb_get_geometry_reply(conn, c.xcb_get_geometry(conn, root), null)) |g| {
        if (g.*.width > 0 and g.*.height > 0) {
            screen_w = g.*.width;
            screen_h = g.*.height;
        }
        std.c.free(g);
    }
    ws_count = std.math.clamp(cardinal(root, a_number_of_desktops) orelse cfg.workspaces, 1, 9);
    ws_current = @min(cardinal(root, a_current_desktop) orelse 0, 8);
    renderer = gl.Renderer.init(gpa, conn, screen_index, overlay, screen.root_visual, screen_w, screen_h) orelse {
        _ = c.xcb_composite_release_overlay_window(conn, root);
        _ = c.xcb_flush(conn);
        gl_failed = true;
        warn("cannot start GLES2 drawing on the overlay window: not compositing", .{});
        return;
    };
    active = true;
    _ = c.xcb_set_selection_owner(conn, owner_window, a_compositing, c.XCB_CURRENT_TIME);
    // Damage is watched before the windows are redirected: redirecting makes the clients paint again, and what
    // they paint in answer must not be missed.
    scanTree();
    if (c.xcb_request_check(conn, c.xcb_composite_redirect_subwindows_checked(conn, root, c.XCB_COMPOSITE_REDIRECT_MANUAL))) |err| {
        std.c.free(err);
        warn("another program already redirects the windows: not compositing", .{});
        gl_failed = true;
        deactivate();
        return;
    }
    repaintClients();
    reseed_at = (nowMs() +% 300) | 1;
    loadBackground();
    need_paint = true;
    _ = c.xcb_flush(conn);
    warn("compositing a {d}x{d} screen ({d} windows)", .{ screen_w, screen_h, wins.items.len });
    for (wins.items) |w| debugLog("  window {x} {d}x{d}+{d}+{d} mapped={}", .{ w.id, w.w, w.h, w.x, w.y, w.mapped });
}

fn deactivate() void {
    if (!active) return;
    active = false;
    reseed_at = 0;
    for (wins.items) |w| {
        renderer.deleteTexture(w.tex);
        _ = c.xcb_damage_destroy(conn, w.damage);
        if (w.shape) |sh| gpa.free(sh);
        gpa.destroy(w);
    }
    wins.clearRetainingCapacity();
    for (ghosts.items) |g| renderer.deleteTexture(g.tex);
    ghosts.clearRetainingCapacity();
    renderer.deleteTexture(bg_tex);
    bg_tex = 0;
    renderer.destroy(gpa);
    _ = c.xcb_composite_unredirect_subwindows(conn, root, c.XCB_COMPOSITE_REDIRECT_MANUAL);
    _ = c.xcb_composite_release_overlay_window(conn, root);
    _ = c.xcb_set_selection_owner(conn, 0, a_compositing, c.XCB_CURRENT_TIME);
    cube_turn = null;
    animating = false;
    need_paint = false;
    _ = c.xcb_flush(conn);
    warn("not compositing (no effect needs it now)", .{});
}

/// Starts or stops compositing to match what is wanted.
fn reconcile() void {
    if (active and !wanted()) {
        deactivate();
    } else if (!active and wanted()) activate();
}

extern fn ppoll(fds: [*]c.struct_pollfd, n: c_ulong, timeout: ?*const std.c.timespec, mask: *const c.sigset_t) c_int;

fn onSignal(_: c_int) callconv(.c) void {
    running.store(false, .release);
}

/// SIGUSR1: write the next frame to a picture (a test aid; the path is $DKDE_XCOMP_DUMP, or
/// $XDG_RUNTIME_DIR/dkde-xcomp-frame.ppm).
var dump_requested: bool = false;
var dump_path_buf: [256]u8 = undefined;
fn onDumpSignal(_: c_int) callconv(.c) void {
    dump_requested = true;
}

// ---- start ------------------------------------------------------------------------------------------------

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    warn(fmt, args);
    std.process.exit(1);
}

const xcomp_help =
    "dkde-xcomp - DKDE's X11 compositing manager (experimental)\n\n" ++
    "USAGE:\n" ++
    "    dkde-xcomp              composite the screen of the X display $DISPLAY\n" ++
    "    dkde-xcomp --help | -h  show this help and exit (status 0)\n" ++
    "    dkde-xcomp --version    show the version and exit (status 0)\n\n" ++
    "It takes no other options or operands (any other argument: status 2).\n" ++
    "Run it next to dkde-wm (or another EWMH window manager). It draws with\n" ++
    "EGL and GLES2 and only while a setting needs it; otherwise it just waits.\n\n" ++
    "EFFECTS (keys of compositor.toml; all off by default):\n" ++
    "    [effects] animations animation-ms open-style close-effect blur blur-strength\n" ++
    "              cube workspace-switch switch-speed snow weather water motion-blur\n" ++
    "              zoom zoom-step lens filter night-light shadow-size corner-radius\n" ++
    "              focus-glow dim-parent trailfocus opacify (and the detail keys)\n" ++
    "    [windows] inactive-opacity (below 1)     [[rules]] opacity\n" ++
    "    Keys sent by dkde-wm: Super+= - 0 zoom, Super+Shift+Z zoom onto the\n" ++
    "    active window, Super+Ctrl+F filter,\n" ++
    "    Super+M lens, Super+P pointer finder. Opacity: _NET_WM_WINDOW_OPACITY.\n\n" ++
    "FILES:\n" ++
    "    ~/.config/dkde/compositor.toml  watched; a saved change applies at once\n\n" ++
    "ENVIRONMENT:\n" ++
    "    DISPLAY                      the X display\n" ++
    "    DKDE_COMPOSITOR_CONFIG=FILE  settings file instead of compositor.toml\n" ++
    "    DKDE_DEBUG=1                 debug log\n\n" ++
    "EXIT STATUS:\n" ++
    "    0 normal end or another compositing manager took over\n" ++
    "    1 no X server, a needed extension is missing, or one is running already\n" ++
    "    2 unknown argument\n\n" ++
    "DOCUMENTATION:\n" ++
    "    man dkde-xcomp     man compositor.toml\n";

/// --version and --help answer on stdout, like every dkde program.
fn say(text: []const u8) void {
    _ = std.c.write(1, text.ptr, text.len);
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.iterate();
    _ = args.next();
    if (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            say("dkde-xcomp " ++ version ++ "\n");
            return;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            say(xcomp_help);
            return;
        }
        std.debug.print("dkde-xcomp: unknown option {s}\n", .{arg});
        std.process.exit(2);
    }
    const dev = shared.developer.read_file();
    shared.developer.redirectStderr(dev, "dkde-xcomp");
    warn("{s} starting (log level {s})", .{ version, @tagName(dev.level) });

    var screen_num: c_int = 0;
    conn = c.xcb_connect(null, &screen_num) orelse fail("cannot connect to the X server", .{});
    if (c.xcb_connection_has_error(conn) != 0) fail("cannot connect to the X server (is DISPLAY set?)", .{});
    var it = c.xcb_setup_roots_iterator(c.xcb_get_setup(conn));
    var i: c_int = 0;
    while (i < screen_num) : (i += 1) c.xcb_screen_next(&it);
    screen = it.data;
    root = screen.root;
    screen_w = screen.width_in_pixels;
    screen_h = screen.height_in_pixels;

    // The extensions: each one has to be asked its version before it can be used.
    const comp_v = c.xcb_composite_query_version_reply(conn, c.xcb_composite_query_version(conn, 0, 4), null) orelse fail("the X server has no Composite extension", .{});
    if (comp_v.*.major_version == 0 and comp_v.*.minor_version < 2) fail("Composite is older than 0.2 (no overlay window)", .{});
    std.c.free(comp_v);
    const dmg_v = c.xcb_damage_query_version_reply(conn, c.xcb_damage_query_version(conn, 1, 1), null) orelse fail("the X server has no Damage extension", .{});
    std.c.free(dmg_v);
    const xf_v = c.xcb_xfixes_query_version_reply(conn, c.xcb_xfixes_query_version(conn, 2, 0), null) orelse fail("the X server has no XFixes extension", .{});
    std.c.free(xf_v);
    const dmg_ext = c.xcb_get_extension_data(conn, &c.xcb_damage_id) orelse fail("no Damage extension data", .{});
    damage_event = dmg_ext.*.first_event;
    if (c.xcb_shape_query_version_reply(conn, c.xcb_shape_query_version(conn), null)) |sv| {
        std.c.free(sv);
        if (c.xcb_get_extension_data(conn, &c.xcb_shape_id)) |ext| shape_event = ext.*.first_event;
    }

    // One compositing manager per screen: the selection says who it is.
    var sel_buf: [32]u8 = undefined;
    const sel_name = std.fmt.bufPrint(&sel_buf, "_NET_WM_CM_S{d}", .{screen_num}) catch unreachable;
    const a_sel = intern(sel_name);
    a_compositing = a_sel;
    // Ours whether or not we are compositing: one of us per screen, and where dkde-wm sends its requests.
    var own_buf: [32]u8 = undefined;
    const a_own = intern(std.fmt.bufPrint(&own_buf, "_DKDE_XCOMP_S{d}", .{screen_num}) catch unreachable);
    if (selectionOwner(a_own) != 0) fail("dkde-xcomp is already running", .{});
    const owner = c.xcb_get_selection_owner_reply(conn, c.xcb_get_selection_owner(conn, a_sel), null) orelse fail("cannot read the compositing selection", .{});
    const taken = owner.*.owner != 0;
    std.c.free(owner);
    if (taken) fail("another compositing manager is already running", .{});
    owner_window = c.xcb_generate_id(conn);
    _ = c.xcb_create_window(conn, c.XCB_COPY_FROM_PARENT, owner_window, root, -10, -10, 1, 1, 0, c.XCB_WINDOW_CLASS_INPUT_OUTPUT, c.XCB_COPY_FROM_PARENT, 0, null);
    _ = c.xcb_set_selection_owner(conn, owner_window, a_own, c.XCB_CURRENT_TIME);
    // Two starting at once: only the one the server says owns it goes on.
    if (selectionOwner(a_own) != owner_window) fail("another dkde-xcomp took the screen", .{});

    a_opacity = intern("_NET_WM_WINDOW_OPACITY");
    a_current_desktop = intern("_NET_CURRENT_DESKTOP");
    a_active_window = intern("_NET_ACTIVE_WINDOW");
    a_gtk_frame_extents = intern("_GTK_FRAME_EXTENTS");
    a_transient_for = intern("WM_TRANSIENT_FOR");
    a_number_of_desktops = intern("_NET_NUMBER_OF_DESKTOPS");
    a_rootpmap = intern("_XROOTPMAP_ID");
    a_esetroot = intern("ESETROOT_PMAP_ID");
    a_request = intern(fx.request_message);

    screen_index = screen_num;
    // Blocked except inside ppoll, so a signal cannot arrive between the loop's test and the sleep and be missed.
    var wait_mask: c.sigset_t = undefined;
    var blocked: c.sigset_t = undefined;
    _ = c.sigemptyset(&blocked);
    _ = c.sigaddset(&blocked, c.SIGTERM);
    _ = c.sigaddset(&blocked, c.SIGINT);
    _ = c.sigaddset(&blocked, c.SIGUSR1);
    _ = c.sigprocmask(c.SIG_BLOCK, &blocked, &wait_mask);
    // What the program that started us had blocked stays blocked, but these must get through while it waits.
    _ = c.sigdelset(&wait_mask, c.SIGTERM);
    _ = c.sigdelset(&wait_mask, c.SIGINT);
    _ = c.sigdelset(&wait_mask, c.SIGUSR1);
    _ = c.signal(c.SIGTERM, onSignal);
    _ = c.signal(c.SIGINT, onSignal);
    _ = c.signal(c.SIGUSR1, onDumpSignal);
    if (std.c.getenv("DKDE_XCOMP_DUMP")) |path| {
        gl.Renderer.dump_path = std.mem.span(path);
    } else if (std.c.getenv("XDG_RUNTIME_DIR")) |dir| {
        // A picture of the screen: only into the user's own folder.
        gl.Renderer.dump_path = std.fmt.bufPrintSentinel(&dump_path_buf, "{s}/dkde-xcomp-frame.ppm", .{std.mem.span(dir)}, 0) catch "";
    }
    watchConfig();
    // Watch the root for requests and desktop changes; compositing starts when a setting wants it.
    _ = c.xcb_change_window_attributes(conn, root, c.XCB_CW_EVENT_MASK, &[_]u32{c.XCB_EVENT_MASK_SUBSTRUCTURE_NOTIFY | c.XCB_EVENT_MASK_STRUCTURE_NOTIFY | c.XCB_EVENT_MASK_PROPERTY_CHANGE});
    warn("{s} starting", .{version});
    loadConfig();
    _ = c.xcb_flush(conn);

    var fds = [2]c.struct_pollfd{
        .{ .fd = c.xcb_get_file_descriptor(conn), .events = c.POLLIN, .revents = 0 },
        .{ .fd = config_fd, .events = c.POLLIN, .revents = 0 },
    };
    var water_ms: u32 = 0;
    while (running.load(.acquire)) {
        while (c.xcb_poll_for_event(conn)) |ev| {
            defer std.c.free(ev);
            handle(ev);
        }
        if (c.xcb_connection_has_error(conn) != 0) break;
        const now = nowMs();
        // Water: ripples start where the pointer has moved (sampled while the effect is on).
        if (active and cfg.effects.water and now -% water_ms >= 33) {
            water_ms = now;
            const ptr = pointer();
            const dx = ptr[0] - ripple_last[0];
            const dy = ptr[1] - ripple_last[1];
            if (dx * dx + dy * dy > 30 * 30) {
                ripple_last = ptr;
                addRipple(now, ptr[0], ptr[1]);
                need_paint = true;
            }
        }
        if (dump_requested) {
            dump_requested = false;
            // Only a frame that is being drawn now; a request made while compositing is off would dump a later one.
            if (active) {
                gl.Renderer.dump_next = true;
                need_paint = true;
            }
        }
        const frame_ms: u32 = 8;
        const since = now -% last_paint_ms;
        if (active and (need_paint or animating) and since >= frame_ms) paint();
        if (active and reseed_at != 0 and (nowMs() -% reseed_at) < 0x80000000) {
            reseed_at = 0;
            for (wins.items) |w| if (w.mapped) {
                w.full = true;
            };
            need_paint = true;
        }
        if (active and !need_paint and !animating and !wanted()) deactivate();
        _ = c.xcb_flush(conn);
        // paint() makes synchronous requests, and libxcb queues the events it reads while waiting for a reply;
        // poll(2) on the socket would not report them. Handle them before sleeping.
        if (c.xcb_poll_for_event(conn)) |queued| {
            defer std.c.free(queued);
            handle(queued);
            continue;
        }
        var timeout: c_int = -1;
        if (active and (need_paint or animating)) {
            timeout = @intCast(frame_ms -| (nowMs() -% last_paint_ms));
        } else if (active and cfg.effects.water) timeout = 33;
        if (active and reseed_at != 0) {
            const left: c_int = @intCast(@min(reseed_at -% nowMs(), 400));
            if (timeout < 0 or left < timeout) timeout = left;
        }
        var ts: std.c.timespec = .{ .sec = @divTrunc(timeout, 1000), .nsec = @rem(timeout, 1000) * 1_000_000 };
        _ = ppoll(&fds, if (config_fd >= 0) 2 else 1, if (timeout < 0) null else &ts, &wait_mask);
        if (config_fd >= 0 and fds[1].revents & c.POLLIN != 0 and configChanged()) loadConfig();
    }
    if (active) deactivate();
    _ = c.xcb_flush(conn);
    c.xcb_disconnect(conn);
}

test {
    _ = fx;
}
