// SPDX-License-Identifier: GPL-2.0-or-later
//! Shake to find the pointer on X11. The server cannot draw its own pointer larger, so while the mouse is shaken
//! it is hidden (XFixes) and a large arrow is shown in a shaped window that follows it and takes no clicks. It
//! needs no compositing. Motion comes from XInput raw events, so nothing is asked while the mouse rests.

const std = @import("std");
const c = @import("c");
const shared = @import("shared");

fn log(comptime fmt: []const u8, args: anytype) void {
    shared.developer.log(.pointer, "dkde-wm", "shake: " ++ fmt, args);
}

var shake: shared.shake.Shake = .{};
var conn: *c.xcb_connection_t = undefined;
var root: c.xcb_window_t = 0;
var opcode: u8 = 0;
var usable = false;
var wanted = false;
/// The big arrow; 0 while it is not shown.
var window: c.xcb_window_t = 0;
var gc: c.xcb_gcontext_t = 0;
var mask_gc: c.xcb_gcontext_t = 0;
var depth: u8 = 0;
var screen_height: f32 = 800;
var black: u32 = 0;
var white: u32 = 0;
var shown_size: u32 = 0;
var last_query: u32 = 0;

pub fn init(connection: *c.xcb_connection_t, screen: *c.xcb_screen_t) void {
    conn = connection;
    root = screen.root;
    depth = screen.root_depth;
    screen_height = @floatFromInt(screen.height_in_pixels);
    black = screen.black_pixel;
    white = screen.white_pixel;
    const input = c.xcb_get_extension_data(conn, &c.xcb_input_id) orelse return;
    const shape = c.xcb_get_extension_data(conn, &c.xcb_shape_id) orelse return;
    const fixes = c.xcb_get_extension_data(conn, &c.xcb_xfixes_id) orelse return;
    if (input.*.present == 0 or shape.*.present == 0 or fixes.*.present == 0) {
        log("the X server lacks XInput, SHAPE or XFIXES", .{});
        return;
    }
    opcode = input.*.major_opcode;
    const xi = c.xcb_input_xi_query_version_reply(conn, c.xcb_input_xi_query_version(conn, 2, 1), null) orelse return;
    std.c.free(xi);
    const xf = c.xcb_xfixes_query_version_reply(conn, c.xcb_xfixes_query_version(conn, 4, 0), null) orelse return;
    std.c.free(xf);
    usable = true;
    log("ready", .{});
}

/// [input] shake-to-find and shake-size.
pub fn configure(on: bool, size: u32) void {
    shake.max_scale = if (size != 0) @floatFromInt(size) else screen_height / 3 / 20;
    if (!usable or on == wanted) return;
    wanted = on;
    log("{s}, up to {d:.0} times", .{ if (on) "on" else "off", shake.max_scale });
    const Selection = extern struct { head: c.xcb_input_event_mask_t, mask: u32 };
    var selection: Selection = .{
        .head = .{ .deviceid = c.XCB_INPUT_DEVICE_ALL_MASTER, .mask_len = 1 },
        .mask = if (on) c.XCB_INPUT_XI_EVENT_MASK_RAW_MOTION else 0,
    };
    _ = c.xcb_input_xi_select_events(conn, root, 1, &selection.head);
    if (!on) hide();
}

/// True for a raw motion event, which is then dealt with.
pub fn handle(ev: *c.xcb_generic_event_t, now: u32) bool {
    if (!usable or ev.response_type & 0x7f != c.XCB_GE_GENERIC) return false;
    const generic: *const c.xcb_ge_generic_event_t = @ptrCast(ev);
    if (generic.extension != opcode or generic.event_type != c.XCB_INPUT_RAW_MOTION) return false;
    // A mouse reports up to a thousand times a second; the pointer need not be asked for that often.
    if (!wanted or now -% last_query < 10) return true;
    last_query = now;
    const at = pointer() orelse return true;
    shake.motion(now, @floatFromInt(at[0]), @floatFromInt(at[1]));
    draw(now, at);
    return true;
}

/// How long the event loop may sleep: -1 (for ever) unless the arrow is up.
pub fn timeout() c_int {
    return if (window != 0) 16 else -1;
}

/// Shrinks the arrow as time passes.
pub fn tick(now: u32) void {
    if (window == 0) return;
    draw(now, pointer() orelse return);
}

fn pointer() ?[2]i16 {
    const q = c.xcb_query_pointer_reply(conn, c.xcb_query_pointer(conn, root), null) orelse return null;
    defer std.c.free(q);
    return .{ q.*.root_x, q.*.root_y };
}

/// The usual arrow, 12 by 20 units, its tip at the corner.
const outline = [_][2]f32{ .{ 0, 0 }, .{ 0, 17 }, .{ 4, 13 }, .{ 7, 20 }, .{ 10, 19 }, .{ 7, 12 }, .{ 12, 12 } };

fn draw(now: u32, at: [2]i16) void {
    const scale = shake.step(now);
    if (scale <= 1) return hide();
    // One unit of the outline is a pixel of the ordinary pointer, near enough.
    // In steps of about a thirtieth, so a large arrow is not redrawn for every pixel.
    const exact: u32 = @intFromFloat(@round(scale * 20));
    const step = @max(1, exact / 32);
    const size = exact / step * step;
    if (window == 0) {
        log("shaken: showing the large pointer", .{});
        create();
    }
    if (size != shown_size) reshape(size);
    const place = [_]u32{ @bitCast(@as(i32, at[0])), @bitCast(@as(i32, at[1])), c.XCB_STACK_MODE_ABOVE };
    _ = c.xcb_configure_window(conn, window, c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y | c.XCB_CONFIG_WINDOW_STACK_MODE, &place);
    _ = c.xcb_flush(conn);
}

fn create() void {
    window = c.xcb_generate_id(conn);
    const values = [_]u32{ white, 1 };
    _ = c.xcb_create_window(conn, c.XCB_COPY_FROM_PARENT, window, root, -100, -100, 1, 1, 0, c.XCB_WINDOW_CLASS_INPUT_OUTPUT, c.XCB_COPY_FROM_PARENT, c.XCB_CW_BACK_PIXEL | c.XCB_CW_OVERRIDE_REDIRECT, &values);
    // Clicks go to what is under it.
    _ = c.xcb_shape_rectangles(conn, c.XCB_SHAPE_SO_SET, c.XCB_SHAPE_SK_INPUT, c.XCB_CLIP_ORDERING_UNSORTED, window, 0, 0, 0, null);
    gc = c.xcb_generate_id(conn);
    _ = c.xcb_create_gc(conn, gc, window, 0, null);
    shown_size = 0;
    _ = c.xcb_map_window(conn, window);
    _ = c.xcb_xfixes_hide_cursor(conn, root);
}

/// Gives the window the arrow's outline at `size` pixels high, white with a black edge.
fn reshape(size: u32) void {
    shown_size = size;
    const k = @as(f32, @floatFromInt(size)) / 20.0;
    const width: u16 = @intFromFloat(@ceil(12 * k) + 1);
    const height: u16 = @intCast(size + 1);
    var points: [outline.len + 1]c.xcb_point_t = undefined;
    for (outline, 0..) |p, i| points[i] = .{ .x = @intFromFloat(@round(p[0] * k)), .y = @intFromFloat(@round(p[1] * k)) };
    points[outline.len] = points[0];
    const dims = [_]u32{ width, height };
    _ = c.xcb_configure_window(conn, window, c.XCB_CONFIG_WINDOW_WIDTH | c.XCB_CONFIG_WINDOW_HEIGHT, &dims);
    const whole: c.xcb_rectangle_t = .{ .x = 0, .y = 0, .width = width, .height = height };

    const mask = c.xcb_generate_id(conn);
    _ = c.xcb_create_pixmap(conn, 1, mask, window, width, height);
    mask_gc = c.xcb_generate_id(conn);
    _ = c.xcb_create_gc(conn, mask_gc, mask, c.XCB_GC_FOREGROUND, &[_]u32{0});
    _ = c.xcb_poly_fill_rectangle(conn, mask, mask_gc, 1, &whole);
    _ = c.xcb_change_gc(conn, mask_gc, c.XCB_GC_FOREGROUND, &[_]u32{1});
    _ = c.xcb_fill_poly(conn, mask, mask_gc, c.XCB_POLY_SHAPE_NONCONVEX, c.XCB_COORD_MODE_ORIGIN, outline.len, &points);
    _ = c.xcb_shape_mask(conn, c.XCB_SHAPE_SO_SET, c.XCB_SHAPE_SK_BOUNDING, window, 0, 0, mask);
    _ = c.xcb_free_gc(conn, mask_gc);
    _ = c.xcb_free_pixmap(conn, mask);

    // The picture is the window's background, so the server repaints it without asking us.
    const picture = c.xcb_generate_id(conn);
    _ = c.xcb_create_pixmap(conn, depth, picture, window, width, height);
    _ = c.xcb_change_gc(conn, gc, c.XCB_GC_FOREGROUND, &[_]u32{white});
    _ = c.xcb_poly_fill_rectangle(conn, picture, gc, 1, &whole);
    const line: u32 = @intFromFloat(@max(2, @round(k * 1.2)));
    _ = c.xcb_change_gc(conn, gc, c.XCB_GC_FOREGROUND | c.XCB_GC_LINE_WIDTH, &[_]u32{ black, line });
    _ = c.xcb_poly_line(conn, c.XCB_COORD_MODE_ORIGIN, picture, gc, points.len, &points);
    _ = c.xcb_change_window_attributes(conn, window, c.XCB_CW_BACK_PIXMAP, &[_]u32{picture});
    _ = c.xcb_free_pixmap(conn, picture);
    _ = c.xcb_clear_area(conn, 0, window, 0, 0, 0, 0);
}

fn hide() void {
    if (window == 0) return;
    _ = c.xcb_free_gc(conn, gc);
    _ = c.xcb_destroy_window(conn, window);
    _ = c.xcb_xfixes_show_cursor(conn, root);
    _ = c.xcb_flush(conn);
    window = 0;
    log("large pointer put away", .{});
    shake.reset();
}
