// SPDX-License-Identifier: GPL-2.0-or-later
//! The title bar of X11 windows that expect the window manager to draw one (Wayland windows draw their
//! own). The bar is a picture in the window's own scene tree, above the content, so it goes wherever the
//! window goes: workspaces, minimize, the lock screen, animations and overviews. A transparent rectangle
//! behind the window takes hold of its edges for resizing. The geometry is in `decor.zig`; the colours
//! and font are the desktop's (`[appearance]` in dkde.toml, as dkde-wm's title bars have).

const main = @import("main.zig");
const Toplevel = main.Toplevel;
const c = main.c;
const decor = main.decor;
const look_mod = @import("look");
const pointerinput = @import("pointerinput.zig");
const server = &main.server;
const std = main.std;
const gpa = main.gpa;
const Part = decor.Part;

/// The bar of one window, owned by its `Toplevel`.
pub const Deco = struct {
    bar: *c.wlr_scene_buffer,
    grips: *c.wlr_scene_rect,
    /// For the composer, which draws textures, not buffers. The scene keeps its own.
    texture: ?*c.wlr_texture = null,
    key: ?Key = null,
};

const Key = struct { w: i32, scale: f32, active: bool, maximized: bool, hover: Part, title: u64 };

/// The height of the window's bar now: 0 when it has none.
pub fn barHeight(t: *const Toplevel) i32 {
    const x = t.xs orelse return 0;
    var bare = false;
    for ([_]c.enum_wlr_xwayland_net_wm_window_type{
        c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_DESKTOP,
        c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_DOCK,
        c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_MENU,
        c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_SPLASH,
        c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_DROPDOWN_MENU,
        c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_POPUP_MENU,
        c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_TOOLTIP,
        c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_NOTIFICATION,
        c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_COMBO,
        c.WLR_XWAYLAND_NET_WM_WINDOW_TYPE_DND,
    }) |kind| bare = bare or c.wlr_xwayland_surface_has_window_type(x, kind);
    return if (decor.wanted(.{
        .x11 = true,
        .listed = t.listed,
        .override_redirect = x.override_redirect,
        .fullscreen = t.fullscreen,
        .no_title = x.decorations & c.WLR_XWAYLAND_SURFACE_DECORATIONS_NO_TITLE != 0,
        .bare_type = bare,
        .app_mode = main.app_mode,
    })) decor.height else 0;
}

/// Makes the bar match the window: creates or removes it, sizes it, and draws it again if anything it shows
/// has changed. Cheap when nothing has.
pub fn sync(t: *Toplevel) void {
    if (barHeight(t) == 0) return remove(t);
    const d = t.deco orelse create(t) orelse return;
    const size = t.contentSize();
    const w = std.math.clamp(size.w, 1, 16384);
    const resizable = !t.maximized and !t.rolled;
    c.wlr_scene_node_set_enabled(&d.grips.node, resizable);
    c.wlr_scene_rect_set_size(d.grips, w + 2 * decor.grip, @max(size.h, 0) + decor.height + decor.grip);

    const output = main.outputOf(t);
    const scale: f32 = if (output) |o| std.math.clamp(o.scale, 1, 4) else 1;
    var buf: [512]u8 = undefined;
    const title = decor.titleText(std.mem.span(@as([*:0]const u8, @ptrCast(t.title()))), &buf);
    const key: Key = .{ .w = w, .scale = scale, .active = t.active, .maximized = t.maximized, .hover = if (hovered == t) hover_part else .none, .title = std.hash.Wyhash.hash(0, title) };
    if (d.key) |old| if (std.meta.eql(old, key)) return;
    draw(t, d, key, title);
}

fn create(t: *Toplevel) ?*Deco {
    const d = gpa.create(Deco) catch return null;
    const clear = [4]f32{ 0, 0, 0, 0 };
    const grips = c.wlr_scene_rect_create(t.tree, 1, 1, &clear) orelse {
        gpa.destroy(d);
        return null;
    };
    const bar = c.wlr_scene_buffer_create(t.tree, null) orelse {
        c.wlr_scene_node_destroy(&grips.*.node);
        gpa.destroy(d);
        return null;
    };
    // Behind the content, so that only what sticks out around it is reached.
    c.wlr_scene_node_lower_to_bottom(&grips.*.node);
    c.wlr_scene_node_set_position(&grips.*.node, -decor.grip, -decor.height);
    c.wlr_scene_node_set_position(&bar.*.node, 0, -decor.height);
    d.* = .{ .bar = bar, .grips = grips };
    t.deco = d;
    return d;
}

pub fn remove(t: *Toplevel) void {
    const d = t.deco orelse return;
    t.deco = null;
    d.bar.node.data = null;
    c.wlr_scene_node_destroy(&d.bar.node);
    c.wlr_scene_node_destroy(&d.grips.node);
    if (d.texture) |tex| c.wlr_texture_destroy(tex);
    gpa.destroy(d);
}

/// `[appearance]` of dkde.toml.
var look: look_mod.Look = .{};

/// The settings file was read (at start, or it changed): takes the desktop's look from it and draws the bars again.
pub fn reloadLook() void {
    look = .{};
    var buf: [1024]u8 = undefined;
    if (main.dkdeTomlPath(&buf)) |path| if (main.readFile(path)) |text| {
        defer gpa.free(text);
        look = look_mod.parse(gpa, text);
    };
    for (server.toplevels.items) |t| if (t.deco) |d| {
        d.key = null;
        sync(t);
    };
}

/// A cairo picture as a wlroots buffer; it lives until the scene lets it go.
const Picture = struct {
    base: c.wlr_buffer,
    surface: *c.cairo_surface_t,
};

fn pictureDestroy(buffer: [*c]c.wlr_buffer) callconv(.c) void {
    const self: *Picture = @fieldParentPtr("base", @as(*c.wlr_buffer, @ptrCast(buffer)));
    c.wlr_buffer_finish(&self.base);
    c.cairo_surface_destroy(self.surface);
    gpa.destroy(self);
}

fn pictureBegin(buffer: [*c]c.wlr_buffer, _: u32, data: [*c]?*anyopaque, format: [*c]u32, stride: [*c]usize) callconv(.c) bool {
    const self: *Picture = @fieldParentPtr("base", @as(*c.wlr_buffer, @ptrCast(buffer)));
    data.* = c.cairo_image_surface_get_data(self.surface);
    format.* = argb8888;
    stride.* = @intCast(c.cairo_image_surface_get_stride(self.surface));
    return true;
}

fn pictureEnd(_: [*c]c.wlr_buffer) callconv(.c) void {}

const argb8888: u32 = 0x34325241; // DRM_FORMAT_ARGB8888 ('AR24'), cairo's ARGB32 on a little-endian machine

const picture_impl: c.wlr_buffer_impl = .{
    .destroy = pictureDestroy,
    .get_dmabuf = null,
    .get_shm = null,
    .begin_data_ptr_access = pictureBegin,
    .end_data_ptr_access = pictureEnd,
};

fn draw(t: *Toplevel, d: *Deco, key: Key, title: []const u8) void {
    const pw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(key.w)) * key.scale));
    const ph: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(decor.height)) * key.scale));
    const surface = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, pw, ph) orelse return;
    if (c.cairo_surface_status(surface) != c.CAIRO_STATUS_SUCCESS) return c.cairo_surface_destroy(surface);
    const picture = gpa.create(Picture) catch return c.cairo_surface_destroy(surface);
    picture.* = .{ .base = undefined, .surface = surface };
    paint(surface, key, title);
    c.cairo_surface_flush(surface);
    const texture = c.wlr_texture_from_pixels(server.renderer, argb8888, @intCast(c.cairo_image_surface_get_stride(surface)), @intCast(pw), @intCast(ph), c.cairo_image_surface_get_data(surface));
    c.wlr_buffer_init(&picture.base, &picture_impl, pw, ph);
    c.wlr_scene_buffer_set_buffer(d.bar, &picture.base);
    c.wlr_buffer_drop(&picture.base);
    c.wlr_scene_buffer_set_dest_size(d.bar, key.w, decor.height);
    c.wlr_scene_buffer_set_opacity(d.bar, main.effectiveOpacity(t));
    if (d.texture) |old| c.wlr_texture_destroy(old);
    d.texture = texture;
    // `render.walk` draws a scene buffer that is no surface from the texture left here.
    d.bar.node.data = texture;
    d.key = key;
}

fn paint(surface: *c.cairo_surface_t, key: Key, title: []const u8) void {
    const cr = c.cairo_create(surface) orelse return;
    defer c.cairo_destroy(cr);
    c.cairo_scale(cr, key.scale, key.scale);
    const col = look_mod.colors(&look, key.active);
    const w: f64 = @floatFromInt(key.w);
    const h: f64 = @floatFromInt(decor.height);
    const bw: f64 = @floatFromInt(decor.button_w);
    c.cairo_set_source_rgb(cr, col.bar[0], col.bar[1], col.bar[2]);
    c.cairo_paint(cr);

    // The button under the pointer is lit: close in red.
    const from_right: f64 = switch (key.hover) {
        .close => 1,
        .maximize => 2,
        .minimize => 3,
        else => 0,
    };
    if (from_right > 0) {
        if (key.hover == .close) c.cairo_set_source_rgb(cr, 0.88, 0.11, 0.14) else c.cairo_set_source_rgba(cr, 0.5, 0.5, 0.5, 0.35);
        c.cairo_rectangle(cr, w - from_right * bw, 0, bw, h);
        c.cairo_fill(cr);
    }

    const text_w: i32 = key.w - 3 * decor.button_w - 20;
    if (text_w > 0 and title.len > 0) if (c.pango_cairo_create_layout(cr)) |text| {
        defer c.g_object_unref(text);
        var name: [112]u8 = undefined;
        const wanted = if (look.font().len > 0) look.font() else "Sans 10";
        const spec: [:0]const u8 = std.fmt.bufPrintSentinel(&name, "{s}", .{wanted}, 0) catch "Sans 10";
        const font = c.pango_font_description_from_string(spec.ptr);
        defer c.pango_font_description_free(font);
        c.pango_font_description_set_weight(font, c.PANGO_WEIGHT_BOLD);
        c.pango_layout_set_font_description(text, font);
        c.pango_layout_set_single_paragraph_mode(text, 1);
        c.pango_layout_set_text(text, title.ptr, @intCast(title.len));
        c.pango_layout_set_ellipsize(text, c.PANGO_ELLIPSIZE_END);
        c.pango_layout_set_width(text, text_w * c.PANGO_SCALE);
        var th: c_int = 0;
        c.pango_layout_get_pixel_size(text, null, &th);
        c.cairo_set_source_rgb(cr, col.text[0], col.text[1], col.text[2]);
        c.cairo_move_to(cr, 12, @floatFromInt(@divFloor(decor.height - th, 2)));
        c.pango_cairo_show_layout(cr, text);
    };

    // A cross, a box (two overlapping when maximized) and a line.
    c.cairo_set_line_width(cr, 1.5);
    if (key.hover == .close) c.cairo_set_source_rgb(cr, 1, 1, 1) else c.cairo_set_source_rgb(cr, col.text[0], col.text[1], col.text[2]);
    const cy = h / 2;
    const cx = w - bw / 2;
    c.cairo_move_to(cr, cx - 5, cy - 5);
    c.cairo_line_to(cr, cx + 5, cy + 5);
    c.cairo_move_to(cr, cx + 5, cy - 5);
    c.cairo_line_to(cr, cx - 5, cy + 5);
    c.cairo_stroke(cr);
    c.cairo_set_source_rgb(cr, col.text[0], col.text[1], col.text[2]);
    const mx = cx - bw;
    if (key.maximized) {
        c.cairo_rectangle(cr, mx - 3.5, cy - 2.5, 7, 7);
        c.cairo_rectangle(cr, mx - 1.5, cy - 5.5, 7, 7);
    } else c.cairo_rectangle(cr, mx - 5, cy - 5, 10, 10);
    c.cairo_stroke(cr);
    const nx = mx - bw;
    c.cairo_move_to(cr, nx - 5, cy + 4);
    c.cairo_line_to(cr, nx + 5, cy + 4);
    c.cairo_stroke(cr);
}

// ---- the pointer on a bar ------------------------------------------------------------------------------------

/// The button of the mouse is down on a bar's title or button, and no drag has begun.
var press: ?struct { t: *Toplevel, part: Part, x: f64, y: f64 } = null;
/// A drag begun from a bar or its grips: the release is ours.
pub var dragging = false;
var hovered: ?*Toplevel = null;
var hover_part: Part = .none;
/// The last press on a title, for a double click.
var last_click: ?struct { t: *Toplevel, ms: u32 } = null;

const double_click_ms = 400;
const drag_threshold = 4;
const btn_left = 0x110;

pub const Hit = struct { t: *Toplevel, part: Part };

/// The bar or grip at layout position (lx, ly), if that is what is seen there.
pub fn at(lx: f64, ly: f64) ?Hit {
    var sx: f64 = 0;
    var sy: f64 = 0;
    const node = c.wlr_scene_node_at(&server.scene.*.tree.node, lx, ly, &sx, &sy) orelse return null;
    for (server.toplevels.items) |t| {
        const d = t.deco orelse continue;
        if (node != &d.bar.node and node != &d.grips.node) continue;
        const size = t.contentSize();
        const x = std.math.lossyCast(i32, @floor(lx)) -| t.tree.*.node.x;
        const y = std.math.lossyCast(i32, @floor(ly)) -| t.tree.*.node.y;
        const part = decor.hit(size.w, size.h, x, y, !t.maximized and !t.rolled);
        return if (part == .none) null else .{ .t = t, .part = part };
    }
    return null;
}

fn setHover(t: ?*Toplevel, part: Part) void {
    const old = hovered;
    if (old == t and hover_part == part) return;
    hovered = t;
    hover_part = part;
    if (old) |o| sync(o);
    if (t) |n| sync(n);
}

/// Lets go of a press without acting on it (the screen locked, an overview opened).
pub fn cancel() void {
    press = null;
    dragging = false;
    setHover(null, .none);
}

/// A window is going: nothing here may go on pointing at it.
pub fn forget(t: *Toplevel) void {
    if (press) |p| if (p.t == t) {
        press = null;
    };
    if (hovered == t) {
        hovered = null;
        hover_part = .none;
    }
    if (last_click) |l| if (l.t == t) {
        last_click = null;
    };
    if (dragging and pointerinput.pressed_on == t) dragging = false;
}

/// The pointer moved, with no window being dragged. True when the bars have the pointer.
pub fn motion() bool {
    if (server.cursor_mode != .passthrough) return false;
    const x = server.cursor.*.x;
    const y = server.cursor.*.y;
    if (press) |p| {
        if (p.part == .title and (@abs(x - p.x) > drag_threshold or @abs(y - p.y) > drag_threshold)) {
            press = null;
            last_click = null;
            drag(p.t, .move, 0);
        }
        return true;
    }
    // A button held on a program's window keeps the pointer with it.
    if (pointerinput.button_held) return false;
    const found = at(x, y) orelse {
        setHover(null, .none);
        return false;
    };
    setHover(found.t, found.part);
    c.wlr_seat_pointer_clear_focus(server.seat);
    pointerinput.syncConstraint(null);
    if (!server.shake_hidden) c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, if (found.part.edges() != 0) pointerinput.grabCursorName(.resize, found.part.edges()) else "default");
    return true;
}

/// Begins moving or resizing `t` from its bar or edges.
fn drag(t: *Toplevel, mode: main.CursorMode, edges: u32) void {
    if (t.fullscreen) return;
    // Taking hold of a tiled window takes it out of the tiling, as Alt+drag does.
    const tiled = server.policy == .tiling and !t.floating;
    if (tiled) {
        t.floating = true;
        main.restore(t);
        main.arrange();
    }
    pointerinput.pressed_on = t;
    dragging = true;
    // A maximized window is let out under the pointer by `beginGrab`; an untiled one is brought there.
    if (tiled and mode == .move) {
        const r = decor.underPointer(main.geometryOf(t), std.math.lossyCast(i32, server.cursor.*.x), std.math.lossyCast(i32, server.cursor.*.y));
        main.moveWindow(t, r.x, r.y + barHeight(t));
    }
    pointerinput.beginGrab(t, mode, edges);
    if (server.cursor_mode == .passthrough) dragging = false;
}

/// A button of the pointer. True when it was for a bar, so no program is told of it.
pub fn button(event: *const c.wlr_pointer_button_event) bool {
    const pressed = event.state == c.WL_POINTER_BUTTON_STATE_PRESSED;
    if (!pressed) {
        if (press) |p| {
            press = null;
            pointerinput.pressed_on = null;
            if (p.part.isButton()) if (at(server.cursor.*.x, server.cursor.*.y)) |found| {
                if (found.t == p.t and found.part == p.part) act(p.t, p.part);
            };
            return true;
        }
        if (dragging) {
            dragging = false;
            pointerinput.pressed_on = null;
            pointerinput.finishMove();
            pointerinput.resetCursorMode();
            return true;
        }
        return false;
    }
    // A second button during a drag or a program's click is not ours.
    if (press != null or dragging) return true;
    if (pointerinput.button_held) return false;
    const found = at(server.cursor.*.x, server.cursor.*.y) orelse return false;
    main.focus(found.t);
    if (event.button != btn_left) return true;
    if (found.part.edges() != 0) {
        drag(found.t, .resize, found.part.edges());
        return true;
    }
    if (found.part == .title) {
        if (last_click) |l| if (l.t == found.t and event.time_msec -% l.ms <= double_click_ms) {
            last_click = null;
            main.setMaximized(found.t, !found.t.maximized);
            return true;
        };
        last_click = .{ .t = found.t, .ms = event.time_msec };
    } else last_click = null;
    press = .{ .t = found.t, .part = found.part, .x = server.cursor.*.x, .y = server.cursor.*.y };
    return true;
}

fn act(t: *Toplevel, part: Part) void {
    switch (part) {
        .minimize => {
            setHover(null, .none);
            main.setMinimized(t, true);
        },
        .maximize => main.setMaximized(t, !t.maximized),
        .close => t.sendClose(),
        else => {},
    }
}
