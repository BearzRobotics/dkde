// SPDX-License-Identifier: GPL-2.0-or-later
//! dkde-compositor, milestone 0: a minimal floating Wayland compositor on
//! wlroots (through Zig's C interop), in the shape of wlroots' `tinywl`.
//!
//! What it does: runs nested in another Wayland session (or headless, with
//! WLR_BACKENDS=headless), shows xdg-shell windows, gives them keyboard and
//! pointer focus, and lets Alt+left-drag move and Alt+right-drag resize them.
//! Super+Shift+Escape quits; Alt+F1 raises the next window; Super+T switches between
//! floating and tiling; Alt+Shift+Space floats or tiles the focused window.
//!
//! The window layout is a policy (see `layout.zig`): floating now, tiling next.

const std = @import("std");
const detached = @import("detached.zig");
const protect = @import("protect.zig");
const testipc = @import("testipc.zig");
const test_ipc = @import("compositor_options").test_ipc;
const c = @import("c");
const layout = @import("layout.zig");
const config = @import("config.zig");
const workspaces = @import("workspaces.zig");
const extras = @import("extras.zig");
const inputmethod = @import("inputmethod.zig");
const keys = @import("keys.zig");
const developer = @import("developer.zig");
const place_mod = @import("place.zig");
const geometry_mod = @import("geometry.zig");
const shake_mod = @import("shake.zig");
const sparks_mod = @import("sparks.zig");
const rules = @import("rules.zig");
const anim = @import("anim.zig");
const render = @import("render.zig");
const overview = @import("overview.zig");
const gfx = @import("gfx.zig");
const zoomfit = @import("zoomfit.zig");
const filters = @import("filters.zig");
const wobble_mod = @import("wobble.zig");
const cube_mod = @import("cube.zig");
const corners_mod = @import("corners.zig");
const nightlight = @import("nightlight.zig");
const snow_mod = @import("snow.zig");
const fire_mod = @import("fire.zig");
const gesture_mod = @import("gesture.zig");

const gpa = std.heap.c_allocator;

const CursorMode = enum { passthrough, move, resize };

const Server = struct {
    display: *c.wl_display,
    backend: *c.wlr_backend,
    renderer: *c.wlr_renderer,
    allocator: *c.wlr_allocator,
    scene: *c.wlr_scene,
    scene_layout: *c.wlr_scene_output_layout,
    output_layout: *c.wlr_output_layout,
    xdg_shell: *c.wlr_xdg_shell,
    layer_shell: *c.wlr_layer_shell_v1,
    foreign: *c.wlr_foreign_toplevel_manager_v1,
    /// Scene layers, bottom to top: background, bottom, windows, top, overlay.
    trees: [5]*c.wlr_scene_tree,
    /// Above the panels and below the overlay layer: the fullscreen window in use, with its dialogs.
    fs_tree: *c.wlr_scene_tree,
    /// Above that one: X11 menus and tooltips, which belong over whichever window they came from.
    menu_tree: *c.wlr_scene_tree,
    layer_surfaces: std.ArrayList(*LayerSurface) = .empty,
    /// What the layer surfaces (panels) leave free for windows.
    usable: ?layout.Rect = null,
    idle: *c.wlr_idle_notifier_v1,
    output_manager: *c.wlr_output_manager_v1,
    session_lock: *c.wlr_session_lock_manager_v1,
    /// True from the moment a lock client takes the screen until it unlocks it. A lock client that dies
    /// leaves the screen locked (a new lock client may take over).
    locked: bool = false,
    lock: ?*Lock = null,
    lock_tree: ?*c.wlr_scene_tree = null,
    /// The black rectangles in `lock_tree`, one over each output, under the lock surfaces.
    lock_covers: ?*c.wlr_scene_tree = null,
    outputs: std.ArrayList(*Output) = .empty,
    /// How output management last set each output up, by name.
    saved_outputs: std.ArrayList(SavedOutput) = .empty,
    settle_queued: bool = false,
    pointers: std.ArrayList(*Pointer) = .empty,
    /// The seat session, for console (VT) switching: null when nested in another session or headless.
    session: ?*c.wlr_session = null,
    session_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor: *c.wlr_cursor,
    cursor_mgr: *c.wlr_xcursor_manager,
    seat: *c.wlr_seat,

    toplevels: std.ArrayList(*Toplevel) = .empty, // focus order, back to front: the last is on top
    managed: std.ArrayList(*Toplevel) = .empty, // mapped windows in the order they appeared (tiling order)
    ws: workspaces.Workspaces = .{ .on_activate = switchWorkspace },
    bindings: std.ArrayList(Binding) = .empty,
    /// A Super key went down and nothing else has been pressed since (a tap opens the Start menu).
    super_pending: bool = false,
    policy: layout.Policy = .floating,
    /// [windows] placement, snap-windows, inactive-opacity and the [[rules]].
    placement: config.Placement = .cascade,
    snap_windows: bool = true,
    remember_geometry: bool = true,
    inactive_opacity: f32 = 1.0,
    rules: []const rules.Rule = &.{},
    effects: config.Effects = .{},
    /// Windows with an animation running; while there are any, frames are composed by `render` instead of the scene output.
    animating: usize = 0,
    /// Scale or Expo, while it is up.
    overview: ?*Overview = null,
    /// The GLES composer (null with another renderer: the effects that need shaders are then off).
    gfx: ?*gfx.Gfx = null,
    /// Screen magnification (1 = off): where it is going, and where it is now (it eases).
    zoom_target: f32 = 1,
    /// The window the screen is zoomed onto (layout coordinates), or null while the zoom follows the pointer.
    zoom_win: ?layout.Rect = null,
    zoom_now: f32 = 1,
    zoom_ms: u32 = 0,
    wobble_ms: u32 = 0,
    /// Opacify: the window the pointer is over (windows above it that cover it turn see-through).
    opacify_for: ?*Toplevel = null,
    /// Tab groups, and the coloured strips drawn above them (rebuilt when `tab_sig` changes).
    groups: std.ArrayList(GroupRec) = .empty,
    next_group: u32 = 1,
    tab_rects: std.ArrayList(*c.wlr_scene_rect) = .empty,
    tab_sig: u64 = 0,
    /// Gestures: the `[gestures]` of the settings, and a stroke being drawn.
    gestures: []const keys.Entry = &.{},
    /// Hot corners: their actions, the wait, and where the pointer is now.
    corner_actions: []const keys.Entry = &.{},
    corner_delay_ms: u32 = 250,
    rollup_height: u32 = 36,
    corner_track: corners_mod.Tracker = .{},
    corner_timer: ?*c.wl_event_source = null,
    /// Night light: how warm the screen is now, and the timer that looks at the clock.
    night_amount: f32 = 0,
    night_timer: ?*c.wl_event_source = null,
    gesture_on: bool = false,
    gesture_pts: std.ArrayList([2]f32) = .empty,
    /// Motion blur: when something last moved.
    motion_ms: u32 = 0,
    /// The cube turning from one workspace to another, while it does.
    cube: ?CubeTurn = null,
    snow: ?snow_mod.Snow = null,
    snow_ms: u32 = 0,
    /// The pointer finder: when it started (0 = not showing).
    finder_ms: u32 = 0,
    sprite_list: std.ArrayList(gfx.Sprite) = .empty,
    /// Windows that have closed and are fading out, and the same for this frame in the form the composer takes.
    ghosts: std.ArrayList(GhostRec) = .empty,
    ghost_out: std.ArrayList(gfx.Ghost) = .empty,
    lens_on: bool = false,
    fire: ?fire_mod.Fire = null,
    fire_on: bool = false,
    fire_ms: u32 = 0,
    paint_on: bool = false,
    paint_down: bool = false,
    paint_pts: std.ArrayList([2]f32) = .empty,
    ripples: [gfx.Post.max_ripples]RippleRec = std.mem.zeroes([gfx.Post.max_ripples]RippleRec),
    ripple_last: [2]f64 = .{ -1000, -1000 },
    /// Shake to find the pointer: the detector, the enlarged picture of the pointer (a scene buffer) and its timer.
    shake: shake_mod.Shake = .{},
    shake_node: ?*c.wlr_scene_buffer = null,
    shake_hidden: bool = false,
    shake_timer: ?*c.wl_event_source = null,
    shake_img: ?*CursorBuf = null,
    /// Mouse effects: the lights, when they were last moved, and where the pointer was when a trail light was last put down.
    sparks: ?sparks_mod.Sparks = null,
    sparks_ms: u32 = 0,
    trail_last: [2]f64 = .{ -1000, -1000 },
    filter: filters.Filter = .none,
    layout_options: layout.Options = .{},
    /// Edge snapping while a window is dragged: on or off (compositor.toml), the zone under the pointer and its preview.
    edge_snap: bool = true,
    /// The card of layouts shown at the top of the screen during a drag (and snap assist after a drop on it).
    snap_layouts: bool = true,
    snap_target: ?layout.Target = null,
    /// The overlay zone the drop landed on (layout, zone), for snap assist.
    snap_hit: ?layout.ZoneIndex = null,
    snap_preview: ?*c.wlr_scene_rect = null,
    /// The layout card shown at the top of the screen while dragging (built from scene rectangles).
    overlay_on: bool = false,
    overlay_tree: ?*c.wlr_scene_tree = null,
    overlay_box: layout.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    overlay_zones: [layout.snap_layouts.len][4]?*c.wlr_scene_rect = std.mem.zeroes([layout.snap_layouts.len][4]?*c.wlr_scene_rect),
    opened: usize = 0, // windows opened so far, for cascading
    keyboards: std.ArrayList(*Keyboard) = .empty,

    cursor_mode: CursorMode = .passthrough,
    grabbed: ?*Toplevel = null,
    grab_x: f64 = 0,
    grab_y: f64 = 0,
    grab_box: c.wlr_box = std.mem.zeroes(c.wlr_box),
    resize_edges: u32 = 0,

    layout_change: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_output: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_xdg_toplevel: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_xdg_popup: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_layer_surface: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_lock: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_x_surface: c.wl_listener = std.mem.zeroes(c.wl_listener),
    output_apply: c.wl_listener = std.mem.zeroes(c.wl_listener),
    output_test: c.wl_listener = std.mem.zeroes(c.wl_listener),
    output_power: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_decoration: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_virtual_keyboard: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_virtual_pointer: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_set_primary: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_set_shape: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor_motion: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor_motion_absolute: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor_button: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor_axis: c.wl_listener = std.mem.zeroes(c.wl_listener),
    cursor_frame: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_input: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_cursor: c.wl_listener = std.mem.zeroes(c.wl_listener),
    pointer_focus_change: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_set_selection: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_start_drag: c.wl_listener = std.mem.zeroes(c.wl_listener),
    start_drag: c.wl_listener = std.mem.zeroes(c.wl_listener),
    drag_icon_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// What is drawn at the pointer while a drag and drop is under way (null when none).
    drag_icon: ?*c.wlr_scene_tree = null,
};

var server: Server = undefined;

/// `--kiosk COMMAND`, for a login screen: only COMMAND is started, and there are no shortcuts (nothing
/// may open a terminal or run a program), no X11 programs and no window dragging with Alt. Console
/// switching still works. The command ends the compositor with `kill "$DKDE_SESSION_PID"`.
var kiosk: ?[]const u8 = null;
/// `--app COMMAND`, for dkde-run: a kiosk for one ordinary program. X11 programs work, its windows are
/// maximized (full screen only when the program asks, as a video does; dialogs are not), and Alt+Tab and Alt+F4 are the only shortcuts.
var app_mode = false;

fn listen(signal: *c.wl_signal, listener: *c.wl_listener, notify: c.wl_notify_func_t) void {
    listener.notify = notify;
    c.wl_signal_add(signal, listener);
}

fn unlisten(listener: *c.wl_listener) void {
    // A listener that was never added (or already removed) has no links.
    if (listener.link.next == null or listener.link.prev == null) return;
    c.wl_list_remove(&listener.link);
    listener.link.next = null;
    listener.link.prev = null;
}

// ---- outputs -------------------------------------------------------------------------------------------------

const CubeTurn = struct { from: usize, to: usize, start_ms: u32 };

/// A closed window's last picture, held (locked) until it has faded.
const GhostRec = struct { buf: *c.wlr_client_buffer, x: f32, y: f32, w: f32, h: f32, start_ms: u32, style: gfx.Ghost.Style = .fade, look: anim.Style = .fade, seed: u32 = 0 };

const GroupRec = struct { id: u32, active: *Toplevel };

const RippleRec = struct { x: f32 = 0, y: f32 = 0, start_ms: u32 = 0, live: bool = false };

/// While the cube draws one workspace's face: that workspace (the scene then shows only its windows).
var face_filter: ?usize = null;

fn setFaceFilter(ws: ?usize) void {
    face_filter = ws;
}

/// The start of wlr_output_event_present, which C interop cannot read whole (musl's timespec is opaque to it).
const PresentEvent = extern struct { output: *c.wlr_output, commit_seq: u32, presented: bool };

const Output = struct {
    output: *c.wlr_output,
    /// The last frame of this screen was drawn by the effects, not by the scene: the scene's damage is stale.
    custom_drawn: bool = false,
    frame: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_state: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    present: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// A lock program waits for this screen to show black: the first commit that counts.
    lock_wait: ?u32 = null,
    /// What panels on this screen leave for windows (null before it is worked out).
    usable: ?layout.Rect = null,

    fn onFrame(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Output = @fieldParentPtr("frame", listener.?);
        const scene_output = c.wlr_scene_get_scene_output(server.scene, self.output) orelse return;
        // std's timespec rather than the C one: musl's is an opaque type to translate-c.
        var now: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &now);
        tickAnimations(nowMs(&now));
        const rolling = tickRollups(nowMs(&now));
        if (rolling) c.wlr_output_schedule_frame(self.output);
        tickZoom(nowMs(&now));
        tickWobbles(nowMs(&now));
        const post = currentPost(self.output);
        const wobbling = anyWobble();
        const cube = currentCube(nowMs(&now));
        const sprites = currentSprites(nowMs(&now), self.output);
        const ghosts = currentGhosts(nowMs(&now));
        updateTabUi();
        // A locked screen is drawn from the scene alone, under its black cover:
        // the effects draw windows on top of the scene.
        // The effects drawer assumes an upright screen: a turned one is drawn by the scene alone.
        const upright = self.output.transform == c.WL_OUTPUT_TRANSFORM_NORMAL;
        if (!server.locked and upright and (server.animating > 0 or server.overview != null or post.active() or wobbling or blurNeeded() or looksOn() or dimNeeded() or cube != null or sprites.len > 0 or ghosts.len > 0 or anyShelved())) {
            const drawn = if (server.gfx) |g|
                g.compose(self.output, server.output_layout, &server.scene.*.tree, xfOf, post, cube, sprites, ghosts)
            else
                render.compose(self.output, server.output_layout, &server.scene.*.tree, xfOf);
            if (drawn) {
                self.custom_drawn = true;
            } else {
                _ = c.wlr_scene_output_commit(scene_output, null);
            }
            if (server.animating > 0 or overviewMoving() or zoomMoving() or wobbling or cube != null or sprites.len > 0 or ghosts.len > 0 or post.ripple_count > 0 or post.motion > 0) c.wlr_output_schedule_frame(self.output);
        } else {
            if (self.custom_drawn) {
                // The scene output does not know what was drawn behind its back.
                c.wlr_damage_ring_add_whole(&scene_output.*.damage_ring);
                self.custom_drawn = false;
            }
            if (self.lock_wait != null) {
                // The frame to be presented must be drawn even if nothing seems to have changed. Noted before
                // the commit: it may be presented from inside it.
                c.wlr_damage_ring_add_whole(&scene_output.*.damage_ring);
                self.lock_wait = self.output.commit_seq +% 1;
            }
            _ = c.wlr_scene_output_commit(scene_output, null);
            // Animations and the overview move on only from frames, and the scene alone may see no damage.
            const overview_pending = if (server.overview) |ov| ov.closing or overviewMoving() else false;
            if (server.animating > 0 or overview_pending) c.wlr_output_schedule_frame(self.output);
        }
        c.wlr_scene_output_send_frame_done(scene_output, @ptrCast(&now));
    }

    fn onPresent(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Output = @fieldParentPtr("present", listener.?);
        const event: *const PresentEvent = @ptrCast(@alignCast(data));
        const wanted = self.lock_wait orelse return;
        // The sequence number wraps: "not before the wanted one".
        if (!event.presented or event.commit_seq -% wanted >= 1 << 31) return;
        self.lock_wait = null;
        confirmLock();
    }

    fn onRequestState(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Output = @fieldParentPtr("request_state", listener.?);
        const event: *c.wlr_output_event_request_state = @ptrCast(@alignCast(data));
        _ = c.wlr_output_commit_state(self.output, event.state);
    }

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Output = @fieldParentPtr("destroy", listener.?);
        c._wlr_log(c.WLR_INFO, "output %s removed", self.output.name);
        // The scene output must go before anything else moves a window. wlroots would only destroy it after
        // the output's destroy signal, and the output layout's change (which runs `arrange`, below) comes in
        // between: windows are moved while the dying output is still a scene output, one overlapping it is
        // sent "enter" for it again, and that adds a listener to the output's `bind` signal after its
        // destroy signal has gone. `wlr_output_finish` then aborts (Assertion failed:
        // wl_list_empty(&output->events.bind.listener_list)), the compositor with it. Seen when a TV's HDMI
        // link dropped (docs/requests-2026-12-02-dkde-games.md): it happened only when a window overlapped.
        if (c.wlr_scene_get_scene_output(server.scene, self.output)) |scene_output| c.wlr_scene_output_destroy(scene_output);
        for (server.outputs.items, 0..) |o, i| {
            if (o == self) {
                _ = server.outputs.orderedRemove(i);
                break;
            }
        }
        unlisten(&self.frame);
        unlisten(&self.request_state);
        unlisten(&self.destroy);
        unlisten(&self.present);
        const output = self.output;
        gpa.destroy(self);
        confirmLock();
        closeLayersOn(output);
        // The screen that went may have been the only lit one.
        queueSettle();
    }
};

/// Layer surfaces belong to one output. When it goes (unplugged, or a switch to another console, which
/// removes every output) they are told they are closed; their programs make new ones for the new output.
fn closeLayersOn(output: *c.wlr_output) void {
    var i = server.layer_surfaces.items.len;
    while (i > 0) {
        i -= 1;
        // Closing one takes it out of the list.
        if (i >= server.layer_surfaces.items.len) continue;
        const surface = server.layer_surfaces.items[i].surface;
        if (surface.*.output != output) continue;
        surface.*.output = null;
        c.wlr_layer_surface_v1_destroy(surface);
    }
}

/// "1280x720" as {1280, 720}; null for anything else or a size outside 64 to 8192.
fn parseSize(text: []const u8) ?[2]i32 {
    const x = std.mem.indexOfScalar(u8, text, 'x') orelse return null;
    const w = std.fmt.parseInt(i32, text[0..x], 10) catch return null;
    const h = std.fmt.parseInt(i32, text[x + 1 ..], 10) catch return null;
    if (w < 64 or h < 64 or w > 8192 or h > 8192) return null;
    return .{ w, h };
}

test "output size from the environment" {
    try std.testing.expectEqual([2]i32{ 1280, 720 }, parseSize("1280x720").?);
    try std.testing.expect(parseSize("1280") == null);
    try std.testing.expect(parseSize("10x10") == null);
    try std.testing.expect(parseSize("axb") == null);
}

fn onNewOutput(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const output: *c.wlr_output = @ptrCast(@alignCast(data));
    _ = c.wlr_output_init_render(output, server.allocator, server.renderer);

    // An output that has been here before (after a switch to another console they all come back as new
    // ones) gets the mode, scale, rotation and place it was last given.
    var nb: [512]u8 = undefined;
    const saved = savedOutput(screenName(&nb, output));
    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    c.wlr_output_state_set_enabled(&state, true);
    const preferred = c.wlr_output_preferred_mode(output);
    var mode = preferred;
    if (saved) |s| {
        if (findMode(output, s)) |found| mode = found;
        c.wlr_output_state_set_scale(&state, s.scale);
        c.wlr_output_state_set_transform(&state, s.transform);
    }
    if (mode != null) {
        c.wlr_output_state_set_mode(&state, mode);
    } else if (std.c.getenv("DKDE_OUTPUT_SIZE")) |size_text| {
        // An output with no modes of its own (the headless backend's) is as large as dkde-run --inline
        // measured the terminal: WIDTHxHEIGHT.
        if (parseSize(std.mem.span(size_text))) |size| c.wlr_output_state_set_custom_mode(&state, size[0], size[1], 30000);
    }
    var shown = c.wlr_output_commit_state(output, &state);
    if (!shown and mode != preferred) {
        c._wlr_log(c.WLR_ERROR, "output %s: the saved mode was refused; trying its preferred one", output.name);
        c.wlr_output_state_set_mode(&state, preferred);
        shown = c.wlr_output_commit_state(output, &state);
    }
    c._wlr_log(c.WLR_INFO, "output %s added: %dx%d at %d mHz, scale %.2f%s%s", output.name, output.width, output.height, output.refresh, @as(f64, output.scale), @as([*:0]const u8, if (saved != null) ", settings restored" else ""), @as([*:0]const u8, if (shown) "" else ", COULD NOT BE TURNED ON"));
    c.wlr_output_state_finish(&state);

    const out = gpa.create(Output) catch return;
    out.* = .{ .output = output };
    listen(&output.events.frame, &out.frame, Output.onFrame);
    listen(&output.events.request_state, &out.request_state, Output.onRequestState);
    listen(&output.events.destroy, &out.destroy, Output.onDestroy);
    listen(&output.events.present, &out.present, Output.onPresent);

    server.outputs.append(gpa, out) catch {};
    const layout_output = if (saved != null and saved.?.placed) c.wlr_output_layout_add(server.output_layout, output, saved.?.x, saved.?.y) else c.wlr_output_layout_add_auto(server.output_layout, output);
    const scene_output = c.wlr_scene_output_create(server.scene, output);
    c.wlr_scene_output_layout_add_output(server.scene_layout, layout_output, scene_output);
    // Which should be off is decided when all that are coming have come.
    queueSettle();
    publishOutputs();
}

/// An output's setup, as output management (Settings > Display, wlr-randr) last left it.
const SavedOutput = struct {
    /// The connector and the screen on it: another screen on the same socket
    /// does not take over these settings.
    name: []u8,
    enabled: bool = true,
    /// Whether a place was ever chosen for it (x, y).
    placed: bool = false,
    width: i32 = 0,
    height: i32 = 0,
    refresh: i32 = 0,
    scale: f32 = 1,
    transform: c.enum_wl_output_transform = 0,
    x: i32 = 0,
    y: i32 = 0,
};

fn screenName(buf: []u8, output: *const c.wlr_output) []const u8 {
    const connector = std.mem.span(output.name);
    return std.fmt.bufPrint(buf, "{s}|{s}|{s}|{s}", .{ connector, spanOrEmpty(output.make), spanOrEmpty(output.model), spanOrEmpty(output.serial) }) catch connector;
}

fn savedOutput(name: []const u8) ?*SavedOutput {
    for (server.saved_outputs.items) |*s| {
        if (std.mem.eql(u8, s.name, name)) return s;
    }
    return null;
}

fn rememberOutput(head: *const c.wlr_output_head_v1_state) void {
    const output: *c.wlr_output = head.output orelse return;
    var nb: [512]u8 = undefined;
    const name = screenName(&nb, output);
    const s = savedOutput(name) orelse blk: {
        const copy = gpa.dupe(u8, name) catch return;
        server.saved_outputs.append(gpa, .{ .name = copy }) catch {
            gpa.free(copy);
            return;
        };
        break :blk &server.saved_outputs.items[server.saved_outputs.items.len - 1];
    };
    s.enabled = head.enabled;
    // Switching an output off says nothing about the rest: keep what it had.
    if (!head.enabled) return;
    s.width = output.width;
    s.height = output.height;
    s.refresh = output.refresh;
    s.scale = output.scale;
    s.transform = output.transform;
    s.x = head.x;
    s.y = head.y;
    s.placed = true;
}

/// Once the screens that are coming or going have done so: those switched off
/// by choice are off again, and whatever was chosen, one is lit.
fn settleOutputs(_: ?*anyopaque) callconv(.c) void {
    server.settle_queued = false;
    if (server.outputs.items.len == 0) return;
    const wanted = struct {
        fn on(output: *c.wlr_output) bool {
            var nb: [512]u8 = undefined;
            const saved = savedOutput(screenName(&nb, output)) orelse return true;
            return saved.enabled;
        }
    };
    var any_wanted = false;
    for (server.outputs.items) |o| {
        if (wanted.on(o.output)) any_wanted = true;
    }
    var lit = false;
    for (server.outputs.items) |o| {
        if (wanted.on(o.output) and o.output.enabled) lit = true;
    }
    if (!lit) {
        // Light one that is wanted, or, when none is, the first.
        for (server.outputs.items) |o| {
            if (any_wanted and !wanted.on(o.output)) continue;
            if (setOutputEnabled(o.output, true)) {
                lit = true;
                break;
            }
        }
    }
    if (!lit or !any_wanted) return;
    for (server.outputs.items) |o| {
        if (!wanted.on(o.output) and o.output.enabled) _ = setOutputEnabled(o.output, false);
    }
    publishOutputs();
}

fn setOutputEnabled(output: *c.wlr_output, on: bool) bool {
    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    defer c.wlr_output_state_finish(&state);
    c.wlr_output_state_set_enabled(&state, on);
    if (on) {
        if (c.wlr_output_preferred_mode(output)) |mode| c.wlr_output_state_set_mode(&state, mode);
    }
    if (!c.wlr_output_commit_state(output, &state)) return false;
    if (on) {
        if (c.wlr_output_layout_get(server.output_layout, output) == null) {
            const layout_output = c.wlr_output_layout_add_auto(server.output_layout, output);
            if (c.wlr_scene_get_scene_output(server.scene, output)) |scene_output| c.wlr_scene_output_layout_add_output(server.scene_layout, layout_output, scene_output);
        }
    } else c.wlr_output_layout_remove(server.output_layout, output);
    return true;
}

fn queueSettle() void {
    if (server.settle_queued) return;
    const events = c.wl_display_get_event_loop(server.display) orelse return;
    if (c.wl_event_loop_add_idle(events, settleOutputs, null) != null) server.settle_queued = true;
}

fn findMode(output: *c.wlr_output, s: *const SavedOutput) ?*c.wlr_output_mode {
    var node: *c.struct_wl_list = @ptrCast(output.modes.next);
    while (node != &output.modes) : (node = @ptrCast(node.next)) {
        const mode: *c.wlr_output_mode = @fieldParentPtr("link", node);
        if (mode.width == s.width and mode.height == s.height and mode.refresh == s.refresh) return mode;
    }
    return null;
}


// ---- output management (wlr-randr, Settings > Display, screen off) ---------------------------------------------

/// Tells output-management clients how the outputs are set up now.
fn publishOutputs() void {
    const cfg = c.wlr_output_configuration_v1_create() orelse return;
    for (server.outputs.items) |o| {
        const head = c.wlr_output_configuration_head_v1_create(cfg, o.output) orelse continue;
        if (c.wlr_output_layout_get(server.output_layout, o.output)) |l| {
            head.*.state.x = l.*.x;
            head.*.state.y = l.*.y;
        }
    }
    c.wlr_output_manager_v1_set_configuration(server.output_manager, cfg);
}

/// Applies (or only tests) what a client asked for. True when every output accepted it.
fn applyOutputConfig(cfg: *c.wlr_output_configuration_v1, test_only: bool) bool {
    var ok = true;
    var node: *c.struct_wl_list = @ptrCast(cfg.heads.next);
    while (node != &cfg.heads) : (node = @ptrCast(node.next)) {
        const head: *c.wlr_output_configuration_head_v1 = @fieldParentPtr("link", node);
        const output = head.state.output;
        var state: c.wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        c.wlr_output_head_v1_state_apply(&head.state, &state);
        const accepted = if (test_only) c.wlr_output_test_state(output, &state) else c.wlr_output_commit_state(output, &state);
        c.wlr_output_state_finish(&state);
        if (!accepted) ok = false;
    }
    if (ok and !test_only) {
        node = @ptrCast(cfg.heads.next);
        while (node != &cfg.heads) : (node = @ptrCast(node.next)) {
            const head: *c.wlr_output_configuration_head_v1 = @fieldParentPtr("link", node);
            rememberOutput(&head.state);
            if (head.state.enabled) {
                // An output that was out of the layout (switched off before) must rejoin the scene's layout too, or its
                // picture stays unplaced.
                const was_out = c.wlr_output_layout_get(server.output_layout, head.state.output) == null;
                const layout_output = c.wlr_output_layout_add(server.output_layout, head.state.output, head.state.x, head.state.y);
                if (was_out and layout_output != null) {
                    if (c.wlr_scene_get_scene_output(server.scene, head.state.output)) |scene_output| c.wlr_scene_output_layout_add_output(server.scene_layout, layout_output, scene_output);
                }
            } else {
                c.wlr_output_layout_remove(server.output_layout, head.state.output);
            }
        }
    }
    return ok;
}

fn onOutputApply(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const cfg: *c.wlr_output_configuration_v1 = @ptrCast(@alignCast(data));
    if (applyOutputConfig(cfg, false)) c.wlr_output_configuration_v1_send_succeeded(cfg) else c.wlr_output_configuration_v1_send_failed(cfg);
    c.wlr_output_configuration_v1_destroy(cfg);
    publishOutputs();
}

fn onOutputTest(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const cfg: *c.wlr_output_configuration_v1 = @ptrCast(@alignCast(data));
    if (applyOutputConfig(cfg, true)) c.wlr_output_configuration_v1_send_succeeded(cfg) else c.wlr_output_configuration_v1_send_failed(cfg);
    c.wlr_output_configuration_v1_destroy(cfg);
}

/// wlr-output-power-management: a client (dkde-idle) blanks or wakes one output. The output keeps its mode and
/// place; only its power state changes, so waking it is a plain commit and no output is ever left unconfigured.
fn onOutputPower(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_output_power_v1_set_mode_event = @ptrCast(@alignCast(data));
    const on = event.mode == c.ZWLR_OUTPUT_POWER_V1_MODE_ON;
    const output: *c.wlr_output = event.output;
    if (output.enabled == on) return;
    var state: c.wlr_output_state = undefined;
    c.wlr_output_state_init(&state);
    defer c.wlr_output_state_finish(&state);
    c.wlr_output_state_set_enabled(&state, on);
    if (!c.wlr_output_commit_state(output, &state)) {
        std.log.warn("output power: could not switch {s} {s}", .{ output.name, if (on) "on" else "off" });
        return;
    }
    if (on) c.wlr_output_schedule_frame(output);
}

// ---- windows -------------------------------------------------------------------------------------------------

/// The widest and tallest a window is taken to be.
const max_window_side = 32767;

const Toplevel = struct {
    /// A window is either an xdg-shell toplevel or an X11 window (through Xwayland).
    xdg: ?*c.wlr_xdg_toplevel = null,
    xs: ?*c.wlr_xwayland_surface = null,
    tree: *c.wlr_scene_tree,
    /// The surface drawn for an X11 window (it exists while the window is associated with a wl_surface).
    x_scene: ?*c.wlr_scene_surface = null,
    x_scene_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_associate: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_dissociate: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_request_configure: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// In the lists of windows: set at map and taken back at unmap. Whether an X11
    /// window is override-redirect may change while it is mapped, so it is this
    /// record, not that flag, that says what there is to undo.
    listed: bool = false,
    /// Kept out of the tiling (a dialog, or a window the user floated).
    floating: bool = false,
    /// Where it was before tiling took it, to put it back.
    saved: ?layout.Rect = null,
    minimized: bool = false,
    /// Visible on every workspace.
    sticky: bool = false,
    /// Kept above or below the other windows.
    above: bool = false,
    below: bool = false,
    /// The window's own opacity (1 = opaque); dimming for focus comes on top of it.
    opacity: f32 = 1.0,
    anim: ?anim.Anim = null,
    /// The bend of the style being played (`anim.atStyled` fills it; the frame points at it).
    deform: anim.Deform = .{},
    /// Wobbly windows: the spring mesh while the window swings, and where the window was last frame.
    wobble: ?*wobble_mod.Wobble = null,
    /// The window's latest picture (locked), kept so a close animation has something to draw, and where it was.
    /// Shelved: drawn as a small thumbnail at the edge of the screen (the real window is hidden).
    shelved: bool = false,
    /// The tab group it belongs to (0 = none): only the group's active window is shown.
    group: u32 = 0,
    snap: ?*c.wlr_client_buffer = null,
    snap_rect: [4]f32 = .{ 0, 0, 0, 0 },
    last_geom: ?layout.Rect = null,
    /// Minimized by Show Desktop, so that it can bring it back.
    hidden_by_desktop: bool = false,
    maximized: bool = false,
    fullscreen: bool = false,
    /// Rolled up to its title bar: how tall it is shown now (it moves while rolling), and the roll in progress.
    rolled: bool = false,
    roll_h: f32 = 0,
    roll_from: f32 = 0,
    roll_to: f32 = 0,
    roll_start: u32 = 0,
    rolling: bool = false,
    /// Where it was before it was maximized or made fullscreen.
    before: ?layout.Rect = null,
    /// The workspace it is on.
    workspace: usize = 0,
    /// Where tiling wants the window's content; kept so it can be moved again when the client changes its own margins.
    cell: ?layout.Rect = null,
    /// What the taskbar sees of this window.
    handle: ?*c.wlr_foreign_toplevel_handle_v1 = null,
    handle_activate: c.wl_listener = std.mem.zeroes(c.wl_listener),
    handle_close: c.wl_listener = std.mem.zeroes(c.wl_listener),
    handle_minimize: c.wl_listener = std.mem.zeroes(c.wl_listener),
    set_title: c.wl_listener = std.mem.zeroes(c.wl_listener),
    set_app_id: c.wl_listener = std.mem.zeroes(c.wl_listener),

    map: c.wl_listener = std.mem.zeroes(c.wl_listener),
    unmap: c.wl_listener = std.mem.zeroes(c.wl_listener),
    commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_move: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_resize: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_maximize: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_fullscreen: c.wl_listener = std.mem.zeroes(c.wl_listener),
    request_minimize: c.wl_listener = std.mem.zeroes(c.wl_listener),
    x_request_activate: c.wl_listener = std.mem.zeroes(c.wl_listener),


    fn surf(self: *const Toplevel) ?*c.wlr_surface {
        if (self.xdg) |x| return x.base.*.surface;
        if (self.xs) |x| return x.surface;
        return null;
    }

    fn title(self: *const Toplevel) [*c]const u8 {
        if (self.xdg) |x| return if (x.title != null) x.title else "";
        if (self.xs) |x| return if (x.title != null) x.title else "";
        return "";
    }

    fn appId(self: *const Toplevel) [*c]const u8 {
        if (self.xdg) |x| return if (x.app_id != null) x.app_id else "";
        if (self.xs) |x| return if (x.class != null) x.class else "";
        return "";
    }

    fn sendClose(self: *Toplevel) void {
        if (self.xdg) |x| c.wlr_xdg_toplevel_send_close(x);
        if (self.xs) |x| c.wlr_xwayland_surface_close(x);
    }

    fn activate(self: *Toplevel, on: bool) void {
        if (self.xdg) |x| _ = c.wlr_xdg_toplevel_set_activated(x, on);
        if (self.xs) |x| c.wlr_xwayland_surface_activate(x, on);
    }

    fn setTiledEdges(self: *Toplevel, edges: u32) void {
        if (self.xdg) |x| _ = c.wlr_xdg_toplevel_set_tiled(x, edges);
    }

    fn setMaxFlag(self: *Toplevel, on: bool) void {
        if (self.xdg) |x| _ = c.wlr_xdg_toplevel_set_maximized(x, on);
        if (self.xs) |x| c.wlr_xwayland_surface_set_maximized(x, on, on);
    }

    fn setFullFlag(self: *Toplevel, on: bool) void {
        if (self.xdg) |x| _ = c.wlr_xdg_toplevel_set_fullscreen(x, on);
        if (self.xs) |x| c.wlr_xwayland_surface_set_fullscreen(x, on);
    }

    /// Ready for configure requests (an X11 window always is).
    fn ready(self: *const Toplevel) bool {
        if (self.xdg) |x| return x.base.*.initialized;
        return true;
    }

    fn reconfigure(self: *Toplevel) void {
        if (self.xdg) |x| _ = c.wlr_xdg_surface_schedule_configure(x.base);
    }

    /// Whether this window is a dialog of `owner`, or a dialog of one.
    fn isDialogOf(self: *const Toplevel, owner: *const Toplevel) bool {
        var depth: usize = 0;
        if (self.xdg) |x| {
            const want = owner.xdg orelse return false;
            var p = x.*.parent;
            while (p != null and depth < 8) : (depth += 1) {
                if (p == want) return true;
                p = p.*.parent;
            }
        }
        if (self.xs) |x| {
            const want = owner.xs orelse return false;
            var p = x.*.parent;
            while (p != null and depth < 8) : (depth += 1) {
                if (p == want) return true;
                p = p.*.parent;
            }
        }
        return false;
    }

    fn hasParent(self: *const Toplevel) bool {
        if (self.xdg) |x| return x.parent != null;
        if (self.xs) |x| return x.parent != null;
        return false;
    }

    /// An X11 menu or tooltip: placed where it asks, never tiled, never focused.
    fn unmanaged(self: *const Toplevel) bool {
        if (self.xs) |x| return x.override_redirect;
        return false;
    }

    /// The window's content size.
    fn contentSize(self: *const Toplevel) struct { w: i32, h: i32 } {
        // A program chooses its own size (wp_viewport takes any positive one), and positions are added to it:
        // clamped here so that no later sum overflows.
        if (self.xdg) |x| return .{ .w = std.math.clamp(x.base.*.geometry.width, 0, max_window_side), .h = std.math.clamp(x.base.*.geometry.height, 0, max_window_side) };
        if (self.xs) |x| return .{ .w = x.width, .h = x.height };
        return .{ .w = 0, .h = 0 };
    }

    fn wantsMaximized(self: *const Toplevel) bool {
        if (self.xdg) |x| return x.requested.maximized;
        if (self.xs) |x| return x.maximized_vert and x.maximized_horz;
        return false;
    }

    fn wantsFullscreen(self: *const Toplevel) bool {
        if (self.xdg) |x| return x.requested.fullscreen;
        if (self.xs) |x| return x.fullscreen;
        return false;
    }

    fn onMap(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("map", listener.?);
        c._wlr_log(c.WLR_INFO, "window mapped: %s", self.title());
        if (self.unmanaged()) {
            // A menu or tooltip of an X11 program: where it asks, above the windows, not in any list. It may
            // have been created long before, so it is put on top each time it is shown.
            c.wlr_scene_node_reparent(&self.tree.*.node, server.menu_tree);
            c.wlr_scene_node_raise_to_top(&self.tree.*.node);
            c.wlr_scene_node_set_position(&self.tree.*.node, self.xs.?.x, self.xs.?.y);
            return;
        }
        // An X11 window that was a menu the last time it was shown is in the menus' layer still.
        if (self.tree.*.node.parent == server.menu_tree) c.wlr_scene_node_reparent(&self.tree.*.node, server.trees[2]);
        server.toplevels.append(gpa, self) catch return;
        server.managed.append(gpa, self) catch {};
        self.listed = true;
        // A window with a parent (a dialog) or a fixed size is not tiled.
        if (self.hasParent() or (self.xs != null and self.xs.?.override_redirect)) self.floating = true;
        // The settings opened from the overlay key (Shift+F8) stay a window over the program, not full screen.
        if (app_mode and std.mem.eql(u8, spanOrEmpty(self.appId()), "org.dkde.settings")) self.floating = true;
        self.workspace = server.ws.active;
        // The [[rules]] that match this window, then where it goes (a cascade spot unless asked otherwise, so
        // the place it goes back to when tiling is switched off is a good one).
        const rule = rules.resolve(server.rules, spanOrEmpty(self.appId()), spanOrEmpty(self.title()));
        applyRule(self, rule);
        placeNew(self, rule);
        server.opened += 1;
        addHandle(self);
        showIfVisible(self);
        if (onActiveWorkspace(self)) focus(self);
        updateStacking();
        applyOpacity(self);
        if (onActiveWorkspace(self)) startAnimation(self, .open);
        // A rule decides; otherwise what the window asked for before it was mapped, which could not be
        // done then (the login screen starts fullscreen this way).
        // Under dkde-run --app a program fills the screen by being maximized, not fullscreen: browsers built on
        // Chromium hide their tab strip and address bar when they are told "fullscreen". A program that asks for
        // fullscreen itself (a video, a game) still gets it.
        const fills = app_mode and !self.floating;
        if (rule.maximized orelse (self.wantsMaximized() or fills)) setMaximized(self, true);
        if (rule.fullscreen orelse self.wantsFullscreen()) setFullscreen(self, true);
        arrange();
    }

    fn onUnmap(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("unmap", listener.?);
        if (!self.listed) return;
        startGhost(self);
        rememberGeometry(self);
        const had_keyboard = holdsKeyboard(self);
        self.unlist();
        // A window that maps again starts afresh: the old flags would make the next maximize or fullscreen
        // request look done already, and a minimized one would take the keyboard unseen.
        if (!app_mode) c.wlr_scene_node_reparent(&self.tree.*.node, server.trees[2]);
        self.fullscreen = false;
        self.maximized = false;
        self.minimized = false;
        self.before = null;
        self.cell = null;
        if (had_keyboard) refocus();
        restackFullscreen();
        arrange();
    }

    /// Takes the window out of everything that remembers it.
    fn unlist(self: *Toplevel) void {
        if (!self.listed) return;
        self.listed = false;
        if (server.grabbed == self) resetCursorMode();
        if (pressed_on == self) pressed_on = null;
        overviewForget(self);
        freeWobble(self);
        if (server.opacify_for == self) server.opacify_for = null;
        leaveGroup(self);
        self.shelved = false;
        if (self.anim != null) {
            self.anim = null;
            if (server.animating > 0) server.animating -= 1;
        }
        dropHandle(self);
        removeFromList(self);
        removeManaged(self);
    }

    fn onCommit(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("commit", listener.?);
        if (self.xdg) |x| {
            if (x.base.*.initial_commit) {
                // Let the client pick its own size.
                _ = c.wlr_xdg_toplevel_set_size(x, 0, 0);
            }
        }
        // New surfaces of the window (menus, subsurfaces) start opaque.
        if (self.opacity != 1.0 or server.inactive_opacity != 1.0 or server.effects.trailfocus) applyOpacity(self);
        if (server.effects.animations and server.gfx != null) self.snapshot();
    }

    /// Keeps the window's current picture, so that closing it can fade it out.
    fn snapshot(self: *Toplevel) void {
        const surface = self.surf() orelse return;
        const buf = surface.*.buffer orelse return;
        if (self.snap != buf) {
            _ = c.wlr_buffer_lock(&buf.*.base);
            self.releaseSnap();
            self.snap = buf;
        }
        var gx: i32 = 0;
        var gy: i32 = 0;
        if (self.xdg) |x| {
            gx = x.base.*.geometry.x;
            gy = x.base.*.geometry.y;
        }
        self.snap_rect = .{
            @floatFromInt(self.tree.*.node.x - gx),
            @floatFromInt(self.tree.*.node.y - gy),
            @floatFromInt(surface.*.current.width),
            @floatFromInt(surface.*.current.height),
        };
    }

    fn releaseSnap(self: *Toplevel) void {
        if (self.snap) |b| c.wlr_buffer_unlock(&b.*.base);
        self.snap = null;
    }

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("destroy", listener.?);
        // A window that was never listed (or no longer is) can still have been grabbed or pressed on.
        if (server.grabbed == self) resetCursorMode();
        if (pressed_on == self) pressed_on = null;
        // Normally done at unmap; nothing may be left pointing at what is freed below.
        self.unlist();
        self.releaseSnap();
        unlisten(&self.map);
        unlisten(&self.unmap);
        unlisten(&self.commit);
        unlisten(&self.destroy);
        unlisten(&self.request_move);
        unlisten(&self.request_resize);
        unlisten(&self.request_maximize);
        unlisten(&self.request_fullscreen);
        unlisten(&self.request_minimize);
        unlisten(&self.x_request_activate);
        // X11 windows only. wlroots aborts when a window it destroys still has anyone listening.
        unlisten(&self.x_associate);
        unlisten(&self.x_dissociate);
        unlisten(&self.x_request_configure);
        dropHandle(self);
        // The tree must not go on pointing at the window. An xdg window's tree goes with its xdg_surface,
        // which a program may keep; an X11 window's tree is ours to destroy.
        self.tree.*.node.data = null;
        if (self.xs != null) c.wlr_scene_node_destroy(&self.tree.*.node);
        gpa.destroy(self);
    }

    fn onRequestMove(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("request_move", listener.?);
        beginGrab(self, .move, 0);
    }

    fn onRequestResize(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("request_resize", listener.?);
        // The two kinds of window send different events.
        const edges = if (self.xs != null)
            @as(*c.wlr_xwayland_resize_event, @ptrCast(@alignCast(data))).edges
        else
            @as(*c.wlr_xdg_toplevel_resize_event, @ptrCast(@alignCast(data))).edges;
        beginGrab(self, .resize, edges);
    }

    /// An X11 program asking for one of its windows to come forward. It may
    /// take the keyboard from another of its own, never from another program.
    fn onXRequestActivate(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("x_request_activate", listener.?);
        const x = self.xs orelse return;
        if (!self.listed or server.locked or !onActiveWorkspace(self)) return;
        if (server.seat.*.keyboard_state.focused_surface) |surface| {
            const same = for (server.toplevels.items) |t| {
                if (t.surf() == @as(?*c.wlr_surface, surface)) break t.xs != null and t.xs.?.pid == x.pid;
            } else false;
            if (!same) return;
        }
        setMinimized(self, false);
        focus(self);
    }

    /// A program's own minimize button.
    fn onRequestMinimize(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("request_minimize", listener.?);
        var minimize = true;
        if (self.xs) |x| {
            const event: *c.wlr_xwayland_minimize_event = @ptrCast(@alignCast(data));
            minimize = event.minimize;
            c.wlr_xwayland_surface_set_minimized(x, minimize);
        }
        if (self.listed) setMinimized(self, minimize);
    }

    fn onRequestMaximize(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("request_maximize", listener.?);
        setMaximized(self, self.wantsMaximized());
    }

    fn onRequestFullscreen(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Toplevel = @fieldParentPtr("request_fullscreen", listener.?);
        setFullscreen(self, self.wantsFullscreen());
    }
};

fn removeFromList(t: *Toplevel) void {
    for (server.toplevels.items, 0..) |item, i| {
        if (item == t) {
            _ = server.toplevels.orderedRemove(i);
            return;
        }
    }
}

// ---- the taskbar's view of the windows (wlr-foreign-toplevel-management) -----------------------------------

fn addHandle(t: *Toplevel) void {
    const h = c.wlr_foreign_toplevel_handle_v1_create(server.foreign) orelse return;
    t.handle = h;
    c.wlr_foreign_toplevel_handle_v1_set_title(h, t.title());
    c.wlr_foreign_toplevel_handle_v1_set_app_id(h, t.appId());
    if (c.wlr_output_layout_get_center_output(server.output_layout)) |output| c.wlr_foreign_toplevel_handle_v1_output_enter(h, output);
    listen(&h.*.events.request_activate, &t.handle_activate, onHandleActivate);
    listen(&h.*.events.request_close, &t.handle_close, onHandleClose);
    listen(&h.*.events.request_minimize, &t.handle_minimize, onHandleMinimize);
    if (t.xdg) |x| {
        listen(&x.events.set_title, &t.set_title, onSetTitle);
        listen(&x.events.set_app_id, &t.set_app_id, onSetAppId);
    }
    if (t.xs) |x| {
        listen(&x.events.set_title, &t.set_title, onSetTitle);
        listen(&x.events.set_class, &t.set_app_id, onSetAppId);
    }
}

fn dropHandle(t: *Toplevel) void {
    const h = t.handle orelse return;
    unlisten(&t.handle_activate);
    unlisten(&t.handle_close);
    unlisten(&t.handle_minimize);
    unlisten(&t.set_title);
    unlisten(&t.set_app_id);
    c.wlr_foreign_toplevel_handle_v1_destroy(h);
    t.handle = null;
}

fn onSetTitle(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("set_title", listener.?);
    if (t.handle) |h| c.wlr_foreign_toplevel_handle_v1_set_title(h, t.title());
}

fn onSetAppId(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("set_app_id", listener.?);
    if (t.handle) |h| c.wlr_foreign_toplevel_handle_v1_set_app_id(h, t.appId());
}

fn onHandleActivate(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("handle_activate", listener.?);
    if (server.locked) return;
    bringForward(t);
}

/// Shows a window that was asked for and gives it the keyboard: the workspace it is on first, and a minimized
/// window is restored, so what is typed never goes to a window that cannot be seen.
fn bringForward(t: *Toplevel) void {
    if (!onActiveWorkspace(t)) switchWorkspace(t.workspace);
    setMinimized(t, false);
    focus(t);
}

fn onHandleClose(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("handle_close", listener.?);
    t.sendClose();
}

fn onHandleMinimize(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("handle_minimize", listener.?);
    const event: *c.wlr_foreign_toplevel_handle_v1_minimized_event = @ptrCast(@alignCast(data));
    setMinimized(t, event.minimized);
}

/// Hides a window (the taskbar shows it as minimized) or brings it back.
fn setMinimized(t: *Toplevel, minimized: bool) void {
    if (t.minimized == minimized) return;
    const had_keyboard = holdsKeyboard(t);
    t.minimized = minimized;
    if (server.effects.animations and onActiveWorkspace(t) and composable()) {
        // Minimizing: the window stays drawn until the animation ends (finishAnimation hides it).
        // Restoring: it is shown now and grows back.
        if (minimized) {
            startAnimation(t, .minimize);
        } else {
            showIfVisible(t);
            startAnimation(t, .restore);
        }
    } else showIfVisible(t);
    if (t.handle) |h| c.wlr_foreign_toplevel_handle_v1_set_minimized(h, minimized);
    if (minimized and had_keyboard) refocus();
    arrange();
}

// ---- maximize and fullscreen -----------------------------------------------------------------------------------

/// The screen at layout position (x, y), else the middle one.
fn outputAt(x: f64, y: f64) ?*c.wlr_output {
    return c.wlr_output_layout_output_at(server.output_layout, x, y) orelse c.wlr_output_layout_get_center_output(server.output_layout);
}

/// The screen a window is on: the one under its middle.
fn outputOf(t: *Toplevel) ?*c.wlr_output {
    const g = geometryOf(t);
    return outputAt(@floatFromInt(g.x + @divTrunc(g.w, 2)), @floatFromInt(g.y + @divTrunc(g.h, 2)));
}

/// What panels leave for windows on `output`.
fn workAreaOf(output: ?*c.wlr_output) layout.Rect {
    const wanted = output orelse return workArea();
    for (server.outputs.items) |o| {
        if (o.output != wanted) continue;
        return o.usable orelse break;
    }
    return screenAreaOf(output);
}

/// The whole of `output`, panels included, for fullscreen windows.
fn screenAreaOf(output: ?*c.wlr_output) layout.Rect {
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    if (output != null) c.wlr_output_layout_get_box(server.output_layout, output, &box);
    if (box.width <= 0 or box.height <= 0) return screenArea();
    return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
}

/// All the screens together.
fn screenArea() layout.Rect {
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    c.wlr_output_layout_get_box(server.output_layout, null, &box);
    if (box.width <= 0 or box.height <= 0) return .{ .x = 0, .y = 0, .w = 1280, .h = 720 };
    return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
}

fn setMaximized(t: *Toplevel, on: bool) void {
    if (!t.ready()) return;
    // Before it is shown it has no size or place to go back to; showing it
    // looks at what it asked for.
    if (!t.listed) return t.reconfigure();
    if (on == t.maximized) {
        t.reconfigure();
        return;
    }
    t.maximized = on;
    t.setMaxFlag(on);
    if (on) {
        if (t.before == null) t.before = geometryOf(t);
        place(t, workAreaOf(outputOf(t)));
    } else if (!t.fullscreen) {
        leaveBig(t);
    }
    arrange();
}

fn setFullscreen(t: *Toplevel, on: bool) void {
    if (!t.ready()) return;
    // Before it is shown it has no size or place to go back to; showing it
    // looks at what it asked for.
    if (!t.listed) return t.reconfigure();
    if (on == t.fullscreen) {
        t.reconfigure();
        return;
    }
    t.fullscreen = on;
    t.setFullFlag(on);
    if (on) {
        if (t.before == null) t.before = geometryOf(t);
        // The screen the program asked for, if it named one (a screenshot
        // editor must open on the screen it pictured).
        const asked: ?*c.wlr_output = if (t.xdg) |x| x.requested.fullscreen_output else null;
        place(t, screenAreaOf(asked orelse outputOf(t)));
    } else {
        if (t.maximized) place(t, workAreaOf(outputOf(t))) else leaveBig(t);
    }
    restackFullscreen();
    arrange();
}

/// The fullscreen window `t` is, or is a dialog of.
fn fullscreenOwner(t: *Toplevel) ?*Toplevel {
    if (t.fullscreen) return t;
    for (server.toplevels.items) |o| {
        if (o.fullscreen and t.isDialogOf(o)) return o;
    }
    return null;
}

/// Whether `t` belongs above the panels: it is a fullscreen window (or its dialog) that no other window the
/// user switched to since lies over. A window on another screen does not take a fullscreen one down.
fn aboveThePanels(t: *Toplevel) bool {
    const owner = fullscreenOwner(t) orelse return false;
    const area = geometryOf(owner);
    var later = false;
    for (server.toplevels.items) |o| {
        if (o == owner) {
            later = true;
            continue;
        }
        if (!later or o.below or o.minimized or o.shelved or !onActiveWorkspace(o) or !groupShows(o) or o.isDialogOf(owner)) continue;
        if (rectsOverlap(area, geometryOf(o))) return false;
    }
    return true;
}

/// Puts each window in the layer it belongs in: called when the focus order, what is shown or a fullscreen
/// state changes. In --app a fullscreen window stays in the window layer: the layer above would hide the
/// program's own dialogs.
fn restackFullscreen() void {
    if (app_mode) return;
    var moved = false;
    for (server.toplevels.items) |t| {
        const want = if (aboveThePanels(t)) server.fs_tree else server.trees[2];
        if (t.tree.*.node.parent == want) continue;
        c.wlr_scene_node_reparent(&t.tree.*.node, want);
        moved = true;
    }
    if (!moved) return;
    // A window moved to a layer lands on top of it: put them back in the order they were used.
    for (server.toplevels.items) |t| c.wlr_scene_node_raise_to_top(&t.tree.*.node);
    updateStacking();
}

/// Back to the place and size from before maximizing or fullscreen.
fn leaveBig(t: *Toplevel) void {
    if (t.before) |r| {
        place(t, r);
        t.before = null;
    }
}

// ---- screen lock (ext-session-lock-v1: swaylock, gtklock …) ---------------------------------------------------

const Lock = struct {
    lock: *c.wlr_session_lock_v1,
    /// `locked` has been sent.
    told: bool = false,
    new_surface: c.wl_listener = std.mem.zeroes(c.wl_listener),
    unlock: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    const onNewSurface = Lock_onNewSurface;
    const onUnlock = Lock_onUnlock;
    const onDestroy = Lock_onDestroy;
};

fn onNewLock(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const lock: *c.wlr_session_lock_v1 = @ptrCast(@alignCast(data));
    // One lock client at a time; but when the last one died without unlocking, another may take over.
    if (server.lock != null) {
        c._wlr_log(c.WLR_ERROR, "a second screen-lock program was refused");
        c.wlr_session_lock_v1_destroy(lock);
        return;
    }
    c._wlr_log(c.WLR_INFO, "screen locking");
    const self = gpa.create(Lock) catch {
        c.wlr_session_lock_v1_destroy(lock);
        return;
    };
    self.* = .{ .lock = lock };

    // A black cover over every output, above everything, before the lock is reported done.
    if (server.lock_tree == null) {
        const tree = c.wlr_scene_tree_create(&server.scene.*.tree) orelse {
            gpa.destroy(self);
            c.wlr_session_lock_v1_destroy(lock);
            return;
        };
        c.wlr_scene_node_raise_to_top(&tree.*.node);
        server.lock_tree = tree;
        coverOutputs();
    }
    server.locked = true;
    server.lock = self;
    // Nothing begun before the lock goes on under it: no drag, gesture,
    // painting, overview or turning cube.
    resetCursorMode();
    server.gesture_on = false;
    server.gesture_pts.clearRetainingCapacity();
    server.paint_down = false;
    destroyOverview();
    server.cube = null;
    // An open menu's grab would keep the lock screen from getting the keyboard and pointer.
    c.wlr_seat_keyboard_end_grab(server.seat);
    c.wlr_seat_pointer_end_grab(server.seat);
    c.wlr_seat_touch_end_grab(server.seat);
    // Nothing keeps the keyboard while locked until the lock surface takes it.
    c.wlr_seat_keyboard_clear_focus(server.seat);
    c.wlr_seat_pointer_clear_focus(server.seat);
    listen(&lock.events.new_surface, &self.new_surface, Lock.onNewSurface);
    listen(&lock.events.unlock, &self.unlock, Lock.onUnlock);
    listen(&lock.events.destroy, &self.destroy, Lock.onDestroy);
    awaitBlankScreens();
}

/// A screen that presents nothing (switched off underneath us) is not waited for longer than this.
const lock_frame_timeout_ms = 1000;
var lock_timer: ?*c.wl_event_source = null;

/// `locked` promises that no screen shows the desktop any more, and a locker suspends the machine on it: it is
/// sent once every screen has presented a frame drawn after the covers went up.
fn awaitBlankScreens() void {
    for (server.outputs.items) |o| {
        // A number no commit has yet: the frame handler sets the one to wait for.
        o.lock_wait = if (o.output.enabled) o.output.commit_seq +% (1 << 30) else null;
        if (o.lock_wait != null) c.wlr_output_schedule_frame(o.output);
    }
    if (lock_timer == null) lock_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(server.display), onLockTimeout, null);
    if (lock_timer) |t| _ = c.wl_event_source_timer_update(t, lock_frame_timeout_ms);
    confirmLock();
}

fn onLockTimeout(_: ?*anyopaque) callconv(.c) c_int {
    for (server.outputs.items) |o| {
        if (o.lock_wait != null) c._wlr_log(c.WLR_ERROR, "output %s presented no locked frame in time", o.output.name);
        o.lock_wait = null;
    }
    confirmLock();
    return 0;
}

fn confirmLock() void {
    const lock = server.lock orelse return;
    if (lock.told) return;
    for (server.outputs.items) |o| {
        if (o.lock_wait != null and o.output.enabled) return;
    }
    lock.told = true;
    if (lock_timer) |t| _ = c.wl_event_source_timer_update(t, 0);
    c.wlr_session_lock_v1_send_locked(lock.lock);
}

/// (Re)draws the black covers of a locked screen. Outputs come and go while it is locked (plugged in, or
/// back from another console), and each must be covered before its first frame.
fn coverOutputs() void {
    const tree = server.lock_tree orelse return;
    if (server.lock_covers) |old| c.wlr_scene_node_destroy(&old.*.node);
    const covers = c.wlr_scene_tree_create(tree);
    server.lock_covers = covers;
    const parent = covers orelse return;
    c.wlr_scene_node_lower_to_bottom(&parent.*.node);
    for (server.outputs.items) |o| {
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, o.output, &box);
        const black = [4]f32{ 0, 0, 0, 1 };
        if (c.wlr_scene_rect_create(parent, box.width, box.height, &black)) |rect| {
            c.wlr_scene_node_set_position(&rect.*.node, box.x, box.y);
        }
    }
}

fn lockSurfaceFor(surface: *c.wlr_session_lock_surface_v1) void {
    const tree = server.lock_tree orelse return;
    const output = surface.output orelse return;
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    c.wlr_output_layout_get_box(server.output_layout, output, &box);
    _ = c.wlr_session_lock_surface_v1_configure(surface, @intCast(box.width), @intCast(box.height));
    if (c.wlr_scene_subsurface_tree_create(tree, surface.surface)) |sub| {
        c.wlr_scene_node_set_position(&sub.*.node, box.x, box.y);
        // Kept to be moved when the screens change; both go with the surface.
        surface.data = sub;
    }
    watchLockSurface(surface);
    keyboardEnter(surface.surface);
}

/// A lock surface goes with its monitor. If it was the one with the keyboard, another must get it, or the
/// password cannot be typed and the screen cannot be unlocked.
const LockSurface = struct {
    surface: *c.wlr_session_lock_surface_v1,
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *LockSurface = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.destroy);
        focusLockSurface(self.surface);
        gpa.destroy(self);
    }
};

fn watchLockSurface(surface: *c.wlr_session_lock_surface_v1) void {
    const w = gpa.create(LockSurface) catch return;
    w.* = .{ .surface = surface };
    listen(&surface.events.destroy, &w.destroy, LockSurface.onDestroy);
}

/// While locked, gives the keyboard to a lock surface other than `gone`, unless one of those already has it.
fn focusLockSurface(gone: *c.wlr_session_lock_surface_v1) void {
    if (!server.locked) return;
    const lock = server.lock orelse return;
    if (server.seat.*.keyboard_state.focused_surface) |focused| {
        if (c.wlr_session_lock_surface_v1_try_from_wlr_surface(focused)) |holder| {
            if (holder != gone) return;
        }
    }
    var node: *c.struct_wl_list = @ptrCast(lock.lock.surfaces.next);
    while (node != &lock.lock.surfaces) : (node = @ptrCast(node.next)) {
        const surface: *c.wlr_session_lock_surface_v1 = @fieldParentPtr("link", node);
        if (surface != gone) return keyboardEnter(surface.surface);
    }
}

/// The one way a surface is given the keyboard. While the screen is locked only the lock screen's own
/// surfaces may have it: anything else would receive the password as it is typed.
fn keyboardEnter(surface: *c.wlr_surface) void {
    if (server.locked) {
        if (c.wlr_session_lock_surface_v1_try_from_wlr_surface(surface) == null) return;
        // A menu opened since the screen was locked must not hold on to the keyboard either.
        c.wlr_seat_keyboard_end_grab(server.seat);
    }
    if (c.wlr_seat_get_keyboard(server.seat)) |kb| {
        c.wlr_seat_keyboard_notify_enter(server.seat, surface, kb.*.keycodes[0..].ptr, kb.*.num_keycodes, &kb.*.modifiers);
    } else {
        // Coming back from another console the outputs can be here before the keyboards: the surface
        // still gets the focus, so that the keyboard that follows types into it.
        c.wlr_seat_keyboard_notify_enter(server.seat, surface, null, 0, null);
    }
    // A pointer lock or confinement belongs to the window that has the keyboard: it follows the focus.
    syncConstraint(server.seat.*.pointer_state.focused_surface);
}

fn Lock_onNewSurface(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    _ = listener;
    const surface: *c.wlr_session_lock_surface_v1 = @ptrCast(@alignCast(data));
    lockSurfaceFor(surface);
}

fn Lock_onUnlock(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    _ = listener;
    c._wlr_log(c.WLR_INFO, "screen unlocked");
    server.locked = false;
    if (server.lock_tree) |tree| c.wlr_scene_node_destroy(&tree.*.node);
    server.lock_tree = null;
    server.lock_covers = null;
    // The common path: an exclusive launcher or prompt gets the keyboard back, not only a window.
    refocus();
}

fn Lock_onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const self: *Lock = @fieldParentPtr("destroy", listener.?);
    unlisten(&self.new_surface);
    unlisten(&self.unlock);
    unlisten(&self.destroy);
    // Destroyed without unlocking: the screen stays locked (the cover stays), and a new lock client may start.
    if (server.locked) c._wlr_log(c.WLR_ERROR, "the screen-lock program ended without unlocking; the screen stays locked until another one unlocks it");
    server.lock = null;
    gpa.destroy(self);
}

// ---- workspaces ----------------------------------------------------------------------------------------------

/// A window is drawn when it is on the current workspace and not minimized.
fn onActiveWorkspace(t: *const Toplevel) bool {
    return t.sticky or t.workspace == server.ws.active;
}

fn showIfVisible(t: *Toplevel) void {
    // A shelved window is drawn by the composer as a thumbnail; a window behind another tab is hidden.
    const shown = !t.minimized and onActiveWorkspace(t) and !t.shelved and groupShows(t);
    c.wlr_scene_node_set_enabled(&t.tree.*.node, shown);
    restackFullscreen();
    // A video in a window that was just hidden no longer keeps the screen from locking.
    extras.apply();
}

/// For extras: false for a surface of a window that is minimized, behind another tab or on another workspace
/// (a shelved one is still on the screen, small).
fn surfaceSeen(surface: *c.wlr_surface) bool {
    const root = c.wlr_surface_get_root_surface(surface);
    for (server.toplevels.items) |t| {
        if (t.surf() == @as(?*c.wlr_surface, root)) return !t.minimized and onActiveWorkspace(t) and groupShows(t);
    }
    return true;
}

/// Whether the keyboard goes to `t`, or to nothing a window could be missed by.
fn holdsKeyboard(t: *Toplevel) bool {
    const focused = server.seat.*.keyboard_state.focused_surface orelse return true;
    return t.surf() == @as(?*c.wlr_surface, focused);
}

/// The window on top of what can be seen takes the keyboard. When there is
/// none, nothing has it: what is typed must never reach a window that is not
/// there to be seen.
fn refocus() void {
    if (server.locked) return;
    if (exclusiveLayer()) |ls| return focusLayer(ls);
    if (topWindow()) |t| {
        // focus() does nothing for the window that already has the keyboard.
        c.wlr_seat_keyboard_clear_focus(server.seat);
        return focus(t);
    }
    c.wlr_seat_keyboard_clear_focus(server.seat);
    for (server.toplevels.items) |t| {
        t.activate(false);
        if (t.handle) |h| c.wlr_foreign_toplevel_handle_v1_set_activated(h, false);
    }
}

/// The window on top among those on the current workspace, if any.
fn topWindow() ?*Toplevel {
    var i = server.toplevels.items.len;
    while (i > 0) : (i -= 1) {
        const t = server.toplevels.items[i - 1];
        if (!t.minimized and onActiveWorkspace(t) and !t.shelved and groupShows(t)) return t;
    }
    return null;
}

/// How workspaces change: `workspace-switch`, or the cube when only the old `cube` key is set.
fn switchStyle() config.WorkspaceSwitch {
    if (server.effects.workspace_switch != .none) return server.effects.workspace_switch;
    return if (server.effects.cube) .cube else .none;
}

fn switchWorkspace(index: usize) void {
    // A taskbar or workspace switcher asking while locked is not obeyed.
    if (server.locked) return;
    if (index >= server.ws.count or index == server.ws.active) return;
    const style = switchStyle();
    if (style != .none and server.gfx != null and server.overview == null and
        (style != .cube or server.ws.count >= 3) and (style == .cube or (server.ws.count <= 9)))
    {
        server.cube = .{ .from = server.ws.active, .to = index, .start_ms = currentMs() };
        wakeOutputs();
    }
    server.ws.active = index;
    for (server.toplevels.items) |t| showIfVisible(t);
    refocus();
    arrange();
    workspaces.refresh();
}

/// Sends a window to a workspace, and with it the rest of its tab group (a group lives on one
/// workspace: its tabs left behind would be hidden there with no strip to reach them).
fn setWorkspace(t: *Toplevel, index: usize) void {
    t.workspace = index;
    if (t.group != 0) for (server.managed.items) |o| {
        if (o != t and o.group == t.group) {
            o.workspace = index;
            o.sticky = t.sticky;
            showIfVisible(o);
        }
    };
    showIfVisible(t);
}

/// Alt+Shift+number: sends the focused window to another workspace.
fn moveWindowToWorkspace(index: usize) void {
    if (index >= server.ws.count) return;
    const t = topWindow() orelse return;
    setWorkspace(t, index);
    refocus();
    arrange();
}

fn removeManaged(t: *Toplevel) void {
    for (server.managed.items, 0..) |item, i| {
        if (item == t) {
            _ = server.managed.orderedRemove(i);
            return;
        }
    }
}

/// The part of the screen windows may use (the whole output layout for now;
/// panels will reserve their strips from it).
fn workArea() layout.Rect {
    if (server.usable) |u| return u;
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    c.wlr_output_layout_get_box(server.output_layout, null, &box);
    if (box.width <= 0 or box.height <= 0) return .{ .x = 0, .y = 0, .w = 1280, .h = 720 };
    return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
}

fn geometryOf(t: *Toplevel) layout.Rect {
    // The scene puts the window's geometry (its content, without shadows) at the tree's position.
    const size = t.contentSize();
    return .{ .x = t.tree.*.node.x, .y = t.tree.*.node.y, .w = size.w, .h = size.h };
}

fn place(t: *Toplevel, r: layout.Rect) void {
    c.wlr_scene_node_set_position(&t.tree.*.node, r.x, r.y);
    // A panel with a large exclusive zone can leave no room at all: a size below zero aborts wlroots.
    if (t.xdg) |x| _ = c.wlr_xdg_toplevel_set_size(x, @max(r.w, 0), @max(r.h, 0));
    if (t.xs) |x| c.wlr_xwayland_surface_configure(x, @intCast(r.x), @intCast(r.y), @intCast(@max(r.w, 1)), @intCast(@max(r.h, 1)));
}

/// Places a window in a tiling cell and tells it so (clients then draw square, shadowless windows).
fn placeTiled(t: *Toplevel, r: layout.Rect) void {
    t.cell = r;
    t.setTiledEdges(c.WLR_EDGE_TOP | c.WLR_EDGE_BOTTOM | c.WLR_EDGE_LEFT | c.WLR_EDGE_RIGHT);
    place(t, r);
}

/// The windows tiling covers on this workspace, in tiling order.
fn tiledWindows(tiled: *std.ArrayList(*Toplevel)) void {
    for (server.managed.items) |t| {
        if (!t.floating and !t.minimized and !t.maximized and !t.fullscreen and !t.sticky and !t.shelved and groupShows(t) and t.workspace == server.ws.active) tiled.append(gpa, t) catch return;
    }
}

/// Puts every window where the policy says. Floating windows stay put.
fn arrange() void {
    if (server.policy != .tiling) return;
    var tiled: std.ArrayList(*Toplevel) = .empty;
    defer tiled.deinit(gpa);
    tiledWindows(&tiled);
    const cells = gpa.alloc(layout.Rect, tiled.items.len) catch return;
    defer gpa.free(cells);
    layout.tile(workArea(), tiled.items.len, server.layout_options, cells);
    for (tiled.items, cells) |t, cell| {
        if (t.saved == null) t.saved = geometryOf(t);
        placeTiled(t, cell);
    }
}

/// Super+Shift+T: the next way of tiling.
fn cycleTileLayout() void {
    server.layout_options.kind = server.layout_options.kind.next();
    arrange();
}

/// Super+Ctrl+H / L: the master wider or narrower.
fn changeMasterRatio(delta: f32) void {
    server.layout_options.master_ratio = layout.ratioChanged(server.layout_options.master_ratio, delta);
    arrange();
}

/// The focused window's place among the tiled ones, with the cells they have now.
fn tilePosition(tiled: []*Toplevel, cells: []layout.Rect) ?usize {
    const top = topWindow() orelse return null;
    layout.tile(workArea(), tiled.len, server.layout_options, cells);
    for (tiled, 0..) |t, i| if (t == top) return i;
    return null;
}

/// Super+H/J/K/L: focus the tiled window in that direction.
fn focusTiled(dir: layout.Direction) void {
    if (server.policy != .tiling) return;
    var tiled: std.ArrayList(*Toplevel) = .empty;
    defer tiled.deinit(gpa);
    tiledWindows(&tiled);
    const cells = gpa.alloc(layout.Rect, tiled.items.len) catch return;
    defer gpa.free(cells);
    const from = tilePosition(tiled.items, cells) orelse return;
    if (layout.neighbor(cells, from, dir, server.layout_options.kind)) |j| focus(tiled.items[j]);
}

fn indexInManaged(t: *Toplevel) ?usize {
    for (server.managed.items, 0..) |m, i| if (m == t) return i;
    return null;
}

/// Swaps two tiled windows' places in the tiling order.
fn swapTiled(a: *Toplevel, b: *Toplevel) void {
    const i = indexInManaged(a) orelse return;
    const j = indexInManaged(b) orelse return;
    server.managed.items[i] = b;
    server.managed.items[j] = a;
    arrange();
}

/// Super+Shift+H/J/K/L: the focused window changes places with its neighbour that way.
fn swapTiledDir(dir: layout.Direction) void {
    if (server.policy != .tiling) return;
    var tiled: std.ArrayList(*Toplevel) = .empty;
    defer tiled.deinit(gpa);
    tiledWindows(&tiled);
    const cells = gpa.alloc(layout.Rect, tiled.items.len) catch return;
    defer gpa.free(cells);
    const from = tilePosition(tiled.items, cells) orelse return;
    if (layout.neighbor(cells, from, dir, server.layout_options.kind)) |j| swapTiled(tiled.items[from], tiled.items[j]);
}

/// Super+Shift+Return: the focused window becomes the master; the master itself swaps with the next window.
fn swapWithMaster() void {
    if (server.policy != .tiling) return;
    var tiled: std.ArrayList(*Toplevel) = .empty;
    defer tiled.deinit(gpa);
    tiledWindows(&tiled);
    if (tiled.items.len < 2) return;
    const top = topWindow() orelse return;
    const other = if (tiled.items[0] == top) tiled.items[1] else tiled.items[0];
    for (tiled.items) |t| if (t == top) return swapTiled(top, other);
}

/// Floating <-> tiling for the whole screen.
fn togglePolicy() void {
    server.policy = server.policy.toggled();
    if (server.policy == .tiling) {
        arrange();
    } else {
        for (server.managed.items) |t| restore(t);
    }
}

/// Gives a window back the place and size it had before tiling.
fn restore(t: *Toplevel) void {
    t.cell = null;
    t.setTiledEdges(0);
    if (t.saved) |r| {
        place(t, r);
        t.saved = null;
    }
}

/// Alt+Shift+Space: keeps the focused window out of the tiling, or puts it back in.
fn toggleWindowFloating() void {
    const t = topWindow() orelse return;
    t.floating = !t.floating;
    if (t.floating) restore(t);
    arrange();
}

/// libseat can fail under us; wlroots then frees the session.
var backend_destroy: c.wl_listener = std.mem.zeroes(c.wl_listener);
/// wlroots destroyed the backend itself (the seat was lost, as at shutdown): let go of it and end.
var backend_gone = false;

fn onBackendDestroy(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    unlisten(&backend_destroy);
    unlisten(&server.new_output);
    unlisten(&server.new_input);
    backend_gone = true;
    c.wl_display_terminate(server.display);
}

fn onSessionDestroy(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    unlisten(&server.session_destroy);
    server.session = null;
}

/// A new size, scale or arrangement of the screens: the lock screen's surfaces
/// follow, or the password box could be off the screen.
fn fitLockSurfaces() void {
    const lock = server.lock orelse return;
    var node: *c.struct_wl_list = @ptrCast(lock.lock.surfaces.next);
    while (node != &lock.lock.surfaces) : (node = @ptrCast(node.next)) {
        const surface: *c.wlr_session_lock_surface_v1 = @fieldParentPtr("link", node);
        const output = surface.output orelse continue;
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, output, &box);
        if (box.width <= 0 or box.height <= 0) continue;
        _ = c.wlr_session_lock_surface_v1_configure(surface, @intCast(box.width), @intCast(box.height));
        const tree: *c.wlr_scene_tree = @ptrCast(@alignCast(surface.data orelse continue));
        c.wlr_scene_node_set_position(&tree.*.node, box.x, box.y);
    }
}

fn onLayoutChange(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    coverOutputs();
    fitLockSurfaces();
    arrangeLayers();
    rescueStranded();
    arrange();
    publishOutputs();
}

/// A screen that went away (an undocked laptop, a switched-off monitor) takes its windows' places with it: a
/// window whose middle is on no screen any more is brought onto the nearest one, whole if it fits.
fn rescueStranded() void {
    const center = c.wlr_output_layout_get_center_output(server.output_layout) orelse return;
    for (server.managed.items) |t| {
        if (t.cell != null or t.maximized or t.fullscreen) continue;
        const g = geometryOf(t);
        const mx: f64 = @floatFromInt(g.x + @divTrunc(g.w, 2));
        const my: f64 = @floatFromInt(g.y + @divTrunc(g.h, 2));
        if (c.wlr_output_layout_output_at(server.output_layout, mx, my) != null) continue;
        const area = workAreaOf(center);
        if (area.w <= 0 or area.h <= 0) continue;
        const w = @min(g.w, area.w);
        const h = @min(g.h, area.h);
        place(t, .{
            .x = std.math.clamp(g.x, area.x, area.x + area.w - w),
            .y = std.math.clamp(g.y, area.y, area.y + area.h - h),
            .w = w,
            .h = h,
        });
    }
}

fn onNewToplevel(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const xdg: *c.wlr_xdg_toplevel = @ptrCast(@alignCast(data));
    c._wlr_log(c.WLR_INFO, "new window");
    const t = gpa.create(Toplevel) catch return;
    const tree = c.wlr_scene_xdg_surface_create(server.trees[2], xdg.base) orelse {
        gpa.destroy(t);
        return;
    };
    t.* = .{ .xdg = xdg, .tree = tree };
    tree.*.node.data = t;
    xdg.base.*.data = tree;

    const surface = xdg.base.*.surface;
    listen(&surface.*.events.map, &t.map, Toplevel.onMap);
    listen(&surface.*.events.unmap, &t.unmap, Toplevel.onUnmap);
    listen(&surface.*.events.commit, &t.commit, Toplevel.onCommit);
    listen(&xdg.events.destroy, &t.destroy, Toplevel.onDestroy);
    listen(&xdg.events.request_move, &t.request_move, Toplevel.onRequestMove);
    listen(&xdg.events.request_resize, &t.request_resize, Toplevel.onRequestResize);
    listen(&xdg.events.request_maximize, &t.request_maximize, Toplevel.onRequestMaximize);
    listen(&xdg.events.request_fullscreen, &t.request_fullscreen, Toplevel.onRequestFullscreen);
    listen(&xdg.events.request_minimize, &t.request_minimize, Toplevel.onRequestMinimize);
}

// ---- X11 programs (Xwayland) -----------------------------------------------------------------------------------

fn onNewXSurface(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const xs: *c.wlr_xwayland_surface = @ptrCast(@alignCast(data));
    const t = gpa.create(Toplevel) catch return;
    const tree = c.wlr_scene_tree_create(server.trees[2]) orelse {
        gpa.destroy(t);
        return;
    };
    t.* = .{ .xs = xs, .tree = tree };
    tree.*.node.data = t;
    listen(&xs.events.associate, &t.x_associate, onXAssociate);
    listen(&xs.events.dissociate, &t.x_dissociate, onXDissociate);
    listen(&xs.events.destroy, &t.destroy, Toplevel.onDestroy);
    listen(&xs.events.request_configure, &t.x_request_configure, onXRequestConfigure);
    listen(&xs.events.request_maximize, &t.request_maximize, Toplevel.onRequestMaximize);
    listen(&xs.events.request_fullscreen, &t.request_fullscreen, Toplevel.onRequestFullscreen);
    listen(&xs.events.request_minimize, &t.request_minimize, Toplevel.onRequestMinimize);
    // A title bar the program draws itself asks for the move or resize.
    listen(&xs.events.request_move, &t.request_move, Toplevel.onRequestMove);
    listen(&xs.events.request_resize, &t.request_resize, Toplevel.onRequestResize);
    listen(&xs.events.request_activate, &t.x_request_activate, Toplevel.onXRequestActivate);
    // Already associated with a surface (it can happen before we hear of it)?
    if (xs.surface != null) onXAssociate(&t.x_associate, null);
}

/// The window now has a wl_surface: draw it, and follow its map and unmap.
fn onXAssociate(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("x_associate", listener.?);
    const xs = t.xs.?;
    const surface = xs.surface orelse return;
    t.x_scene = c.wlr_scene_surface_create(t.tree, surface);
    // wlroots removes this node by itself when the wl_surface is destroyed, which can come before dissociate.
    if (t.x_scene) |scene| listen(&scene.*.buffer.*.node.events.destroy, &t.x_scene_destroy, onXSceneDestroy);
    listen(&surface.*.events.map, &t.map, Toplevel.onMap);
    listen(&surface.*.events.unmap, &t.unmap, Toplevel.onUnmap);
}

fn onXDissociate(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("x_dissociate", listener.?);
    unlisten(&t.map);
    unlisten(&t.unmap);
    if (t.x_scene) |scene| c.wlr_scene_node_destroy(&scene.*.buffer.*.node);
    t.x_scene = null;
}

fn onXSceneDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("x_scene_destroy", listener.?);
    unlisten(&t.x_scene_destroy);
    t.x_scene = null;
}

/// The program asks to move or resize itself. Floating windows may; a tiled one is put back in its cell.
fn onXRequestConfigure(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const t: *Toplevel = @fieldParentPtr("x_request_configure", listener.?);
    const ev: *c.wlr_xwayland_surface_configure_event = @ptrCast(@alignCast(data));
    const xs = t.xs.?;
    // Fullscreen and maximized first: a window that was tiled and then asked for the whole screen must not be
    // put back in its old cell.
    if (t.maximized or t.fullscreen) {
        c.wlr_xwayland_surface_configure(xs, xs.x, xs.y, xs.width, xs.height);
        return;
    }
    if (t.cell) |cell| {
        c.wlr_xwayland_surface_configure(xs, @intCast(cell.x), @intCast(cell.y), @intCast(@max(cell.w, 1)), @intCast(@max(cell.h, 1)));
        return;
    }
    c.wlr_xwayland_surface_configure(xs, ev.x, ev.y, ev.width, ev.height);
    // A menu or tooltip moves itself (a combo list, a popup placed again): it is not in any list, but it is
    // drawn where it last asked.
    if (t.unmanaged() or t.handle != null) c.wlr_scene_node_set_position(&t.tree.*.node, ev.x, ev.y);
}

const Popup = struct {
    xdg: *c.wlr_xdg_popup,
    /// Where its parent is drawn.
    parent: *c.wlr_scene_tree,
    commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    reposition: c.wl_listener = std.mem.zeroes(c.wl_listener),

    /// The program asked for the popup to be placed again (GTK does this for a tooltip once it knows its size):
    /// the same rules keep it on the screen, or it is left where the new rules put it, possibly off the edge.
    fn onReposition(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Popup = @fieldParentPtr("reposition", listener.?);
        self.keepOnScreen();
        _ = c.wlr_xdg_surface_schedule_configure(self.xdg.base);
    }

    fn onCommit(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Popup = @fieldParentPtr("commit", listener.?);
        if (self.xdg.base.*.initial_commit) {
            self.keepOnScreen();
            _ = c.wlr_xdg_surface_schedule_configure(self.xdg.base);
        }
    }

    /// Lets the menu's own rules (flip, slide, shrink) keep it on the screen
    /// its parent is on.
    fn keepOnScreen(self: *Popup) void {
        var x: c_int = 0;
        var y: c_int = 0;
        _ = c.wlr_scene_node_coords(&self.parent.node, &x, &y);
        const screen = screenAreaOf(outputAt(@floatFromInt(x), @floatFromInt(y)));
        // Wanted in the parent's own coordinates.
        var box: c.wlr_box = .{ .x = screen.x - x, .y = screen.y - y, .width = screen.w, .height = screen.h };
        c.wlr_xdg_popup_unconstrain_from_box(self.xdg, &box);
    }

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Popup = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.commit);
        unlisten(&self.destroy);
        unlisten(&self.reposition);
        gpa.destroy(self);
    }
};

fn onNewPopup(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const xdg: *c.wlr_xdg_popup = @ptrCast(@alignCast(data));
    // A popup of a layer surface has no xdg parent; the layer surface announces it itself.
    const parent_surface = xdg.parent orelse return;
    const parent = c.wlr_xdg_surface_try_from_wlr_surface(parent_surface) orelse return;
    const parent_tree: *c.wlr_scene_tree = @ptrCast(@alignCast(parent.*.data orelse return));
    addPopup(xdg, parent_tree);
}

fn addPopup(xdg: *c.wlr_xdg_popup, parent_tree: *c.wlr_scene_tree) void {
    const popup = gpa.create(Popup) catch return;
    popup.* = .{ .xdg = xdg, .parent = parent_tree };
    xdg.base.*.data = c.wlr_scene_xdg_surface_create(parent_tree, xdg.base);
    listen(&xdg.base.*.surface.*.events.commit, &popup.commit, Popup.onCommit);
    listen(&xdg.events.destroy, &popup.destroy, Popup.onDestroy);
    listen(&xdg.events.reposition, &popup.reposition, Popup.onReposition);
}

/// Gives the keyboard focus to `t` and raises it.
// ---- shelf: windows shrunk to thumbnails at the edge ------------------------------------------------------------

const shelf_scale: f32 = 0.28;

fn anyShelved() bool {
    for (server.toplevels.items) |t| {
        if (t.shelved and onActiveWorkspace(t) and !t.minimized) return true;
    }
    return false;
}

/// Where a shelved window's thumbnail is (layout coordinates): along the bottom right, newest toward the middle.
fn shelfSlot(t: *const Toplevel) layout.Rect {
    const area = workArea();
    var right: i32 = area.x + area.w - 14;
    for (server.toplevels.items) |o| {
        if (!o.shelved or !onActiveWorkspace(o) or o.minimized) continue;
        const g = geometryOf(o);
        const w: i32 = @intFromFloat(@as(f32, @floatFromInt(g.w)) * shelf_scale);
        const h: i32 = @intFromFloat(@as(f32, @floatFromInt(g.h)) * shelf_scale);
        const r = layout.Rect{ .x = right - w, .y = area.y + area.h - 14 - h, .w = w, .h = h };
        if (o == t) return r;
        right -= w + 12;
    }
    return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
}

fn shelfXf(t: *Toplevel) ?anim.Xf {
    if (!onActiveWorkspace(t) or t.minimized) return null;
    const slot = shelfSlot(t);
    const node = t.tree.*.node;
    return .{
        .scale = shelf_scale,
        .ax = @floatFromInt(node.x),
        .ay = @floatFromInt(node.y),
        .tx = @as(f32, @floatFromInt(slot.x - node.x)),
        .ty = @as(f32, @floatFromInt(slot.y - node.y)),
        .alpha = 0.95,
        .force = true,
    };
}

fn shelfAt(px: f64, py: f64) ?*Toplevel {
    var i = server.toplevels.items.len;
    while (i > 0) : (i -= 1) {
        const t = server.toplevels.items[i - 1];
        if (!t.shelved or !onActiveWorkspace(t) or t.minimized) continue;
        const r = shelfSlot(t);
        if (px >= @as(f64, @floatFromInt(r.x)) and px < @as(f64, @floatFromInt(r.x + r.w)) and py >= @as(f64, @floatFromInt(r.y)) and py < @as(f64, @floatFromInt(r.y + r.h))) return t;
    }
    return null;
}

fn toggleShelf(t: *Toplevel) void {
    if (!server.effects.shelf) return;
    t.shelved = !t.shelved;
    showIfVisible(t);
    if (t.shelved) {
        refocus();
    } else focus(t);
    arrange();
    wakeOutputs();
}

// ---- tab groups ---------------------------------------------------------------------------------------------------------

fn groupRec(id: u32) ?*GroupRec {
    for (server.groups.items) |*g| {
        if (g.id == id) return g;
    }
    return null;
}

/// Whether the window is shown as far as its group goes (not in one, or the active tab).
fn groupShows(t: *const Toplevel) bool {
    if (t.group == 0) return true;
    const g = groupRec(t.group) orelse return true;
    return g.active == t;
}

fn groupMembers(id: u32, out: []*Toplevel) usize {
    var n: usize = 0;
    for (server.managed.items) |t| {
        if (t.group == id and n < out.len) {
            out[n] = t;
            n += 1;
        }
    }
    return n;
}

/// Makes `t` the shown tab of its group; it takes the place of the one it replaces.
fn activateTab(t: *Toplevel) void {
    const g = groupRec(t.group) orelse return;
    const old = g.active;
    if (old == t) return;
    t.floating = true;
    t.cell = null;
    place(t, geometryOf(old));
    g.active = t;
    showIfVisible(old);
    showIfVisible(t);
}

/// Takes `t` out of its group; a group of one is dissolved.
fn leaveGroup(t: *Toplevel) void {
    if (t.group == 0) return;
    const id = t.group;
    t.group = 0;
    var rest: [32]*Toplevel = undefined;
    const n = groupMembers(id, &rest);
    const rec = groupRec(id) orelse return;
    if (n <= 1) {
        for (rest[0..n]) |o| o.group = 0;
        for (server.groups.items, 0..) |g, i| {
            if (g.id == id) {
                _ = server.groups.orderedRemove(i);
                break;
            }
        }
        for (rest[0..n]) |o| showIfVisible(o);
    } else if (rec.active == t) {
        rec.active = rest[0];
        showIfVisible(rest[0]);
    }
    showIfVisible(t);
}

/// Super+G: group the window with the one below it into tabs, or take it out of its group.
fn toggleGroup() void {
    if (!server.effects.groups) return;
    const t = topWindow() orelse return;
    if (t.group != 0) {
        leaveGroup(t);
        return;
    }
    // The partner: the window below this one on the workspace.
    var partner: ?*Toplevel = null;
    var i = server.toplevels.items.len;
    while (i > 0) : (i -= 1) {
        const o = server.toplevels.items[i - 1];
        if (o != t and !o.minimized and !o.shelved and onActiveWorkspace(o) and !o.unmanaged()) {
            partner = o;
            break;
        }
    }
    const p = partner orelse return;
    if (p.group == 0) {
        const id = server.next_group;
        server.next_group += 1;
        server.groups.append(gpa, .{ .id = id, .active = p }) catch return;
        p.group = id;
    }
    t.group = p.group;
    activateTab(t);
    focus(t);
}

fn tabStep(dir: i32) void {
    const t = topWindow() orelse return;
    if (t.group == 0) return;
    var members: [32]*Toplevel = undefined;
    const n = groupMembers(t.group, &members);
    if (n < 2) return;
    var idx: usize = 0;
    for (members[0..n], 0..) |m, k| {
        if (m == t) idx = k;
    }
    const next = members[@intCast(@mod(@as(i64, @intCast(idx)) + dir, @as(i64, @intCast(n))))];
    activateTab(next);
    focus(next);
}

/// The coloured strips above the groups' windows: one segment per tab, the shown one bright.
fn updateTabUi() void {
    var sig: u64 = 1469598103934665603;
    for (server.groups.items) |g| {
        const t = g.active;
        if (t.minimized or !onActiveWorkspace(t) or t.shelved) continue;
        const r = geometryOf(t);
        var members: [32]*Toplevel = undefined;
        const n = groupMembers(g.id, &members);
        for ([_]u64{ @bitCast(@as(i64, r.x)), @bitCast(@as(i64, r.y)), @bitCast(@as(i64, r.w)), n, @intFromPtr(t) }) |v| sig = (sig ^ v) *% 1099511628211;
    }
    if (sig == server.tab_sig) return;
    server.tab_sig = sig;
    for (server.tab_rects.items) |r| c.wlr_scene_node_destroy(&r.*.node);
    server.tab_rects.clearRetainingCapacity();
    for (server.groups.items) |g| {
        const t = g.active;
        if (t.minimized or !onActiveWorkspace(t) or t.shelved) continue;
        const r = geometryOf(t);
        var members: [32]*Toplevel = undefined;
        const n = groupMembers(g.id, &members);
        if (n == 0) continue;
        const seg = @min(@as(i32, 96), @divTrunc(r.w, @as(i32, @intCast(n))));
        for (members[0..n], 0..) |m, k| {
            const color = if (m == t) [4]f32{ 0.21, 0.52, 0.89, 1 } else [4]f32{ 0.45, 0.47, 0.52, 1 };
            const box = layout.Rect{ .x = r.x + @as(i32, @intCast(k)) * (seg + 2), .y = r.y - 7, .w = seg, .h = 5 };
            if (sceneRect(server.trees[4], box, color)) |rect| server.tab_rects.append(gpa, rect) catch {};
        }
    }
}

// ---- mouse gestures -----------------------------------------------------------------------------------------------------

fn superHeld() bool {
    for (server.keyboards.items) |k| {
        if (c.wlr_keyboard_get_modifiers(k.keyboard) & c.WLR_MODIFIER_LOGO != 0) return true;
    }
    return false;
}

fn gestureAction(name: []const u8) ?keys.Action {
    // The settings first, then the built-in ones.
    for (server.gestures) |e| {
        if (std.mem.eql(u8, e.key, name)) return keys.parseAction(e.action);
    }
    for (gesture_mod.defaults) |e| {
        if (std.mem.eql(u8, e.name, name)) return keys.parseAction(e.action);
    }
    return null;
}

fn finishGesture() void {
    server.gesture_on = false;
    var buf: [8]u8 = undefined;
    const name = gesture_mod.classify(server.gesture_pts.items, &buf);
    server.gesture_pts.clearRetainingCapacity();
    wakeOutputs();
    if (name.len == 0) return;
    if (gestureAction(name)) |action| perform(action);
}

// ---- Scale and Expo --------------------------------------------------------------------------------------------

const Entry = struct {
    t: *Toplevel,
    /// Where the window is, and how big (its content), when the overview opens.
    x: i32,
    y: i32,
    size: overview.Size,
    /// Where the overview puts it.
    target: overview.Place,
    /// Expo: the workspace tile it sits on.
    tile: usize = 0,
    /// Where the switcher last drew it (for clicks).
    shown: layout.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};

const Overview = struct {
    expo: bool,
    start_ms: u32,
    closing: bool = false,
    entries: std.ArrayList(Entry) = .empty,
    screen: layout.Rect,
    tiles: overview.Tiles = undefined,
    bg: *c.wlr_scene_tree,
    tile_rects: std.ArrayList(*c.wlr_scene_rect) = .empty,
    highlight: ?*c.wlr_scene_rect = null,
    /// The entry and the workspace tile under the pointer.
    hover: ?usize = null,
    hover_tile: ?usize = null,
    /// A press on an entry: it is dragged to another tile (Expo) or picked on release.
    press: ?usize = null,
    /// The workspace that closing switches to (Expo).
    pick_ws: ?usize = null,
    /// The Alt+Tab switcher (a strip or a ring of previews): the chosen window, and the animated position between them.
    switcher: config.Switcher = .off,
    sel: usize = 0,
    pos_from: f32 = 0,
    pos_to: f32 = 0,
    pos_start: u32 = 0,

    fn duration() u32 {
        return if (server.effects.animations) server.effects.animation_ms else 0;
    }

    /// 0 = windows where they are, 1 = laid out in the overview.
    fn progress(self: *const Overview) f32 {
        const f = anim.fraction(.{ .kind = .open, .start_ms = self.start_ms, .duration_ms = duration() }, currentMs());
        const e = anim.easeOut(f);
        return if (self.closing) 1 - e else e;
    }

    /// The switcher's position, easing from one window to the next.
    fn posNow(self: *const Overview) f32 {
        const f = anim.fraction(.{ .kind = .open, .start_ms = self.pos_start, .duration_ms = duration() }, currentMs());
        return self.pos_from + (self.pos_to - self.pos_from) * anim.easeOut(f);
    }

    fn posMoving(self: *const Overview) bool {
        return self.switcher != .off and !anim.done(.{ .kind = .open, .start_ms = self.pos_start, .duration_ms = duration() }, currentMs());
    }

    fn finished(self: *const Overview) bool {
        return anim.done(.{ .kind = .open, .start_ms = self.start_ms, .duration_ms = duration() }, currentMs());
    }

    fn entryFor(self: *const Overview, t: *const Toplevel) ?usize {
        for (self.entries.items, 0..) |e, i| {
            if (e.t == t) return i;
        }
        return null;
    }

    fn xfFor(self: *Overview, t: *Toplevel) ?anim.Xf {
        const i = self.entryFor(t) orelse return null;
        const e = self.entries.items[i];
        var p = self.progress();
        var alpha: f32 = 1;
        if (self.switcher != .off) {
            const pos = self.posNow();
            const th = switch (self.switcher) {
                .ring => overview.ringThumb(self.screen, e.size, i, self.entries.items.len, pos),
                .coverflow => overview.coverThumb(self.screen, e.size, i, pos),
                else => overview.stripThumb(self.screen, e.size, i, pos),
            };
            const w: f32 = @floatFromInt(e.size.w);
            const h: f32 = @floatFromInt(e.size.h);
            const left = th.cx - w * th.scale / 2;
            const top = th.cy - h * th.scale / 2;
            self.entries.items[i].shown = .{ .x = @intFromFloat(left), .y = @intFromFloat(top), .w = @intFromFloat(w * th.scale), .h = @intFromFloat(h * th.scale) };
            var xf: anim.Xf = .{
                .scale = 1 + (th.scale - 1) * p,
                .ax = @floatFromInt(e.x),
                .ay = @floatFromInt(e.y),
                .tx = (left - @as(f32, @floatFromInt(e.x))) * p,
                .ty = (top - @as(f32, @floatFromInt(e.y))) * p,
                .alpha = 1 + (th.alpha - 1) * p,
                .force = true,
            };
            // Cover-flow turns the windows; that needs the GLES composer (without it they stand flat).
            if (th.turn != 0 and server.gfx != null) {
                e.t.deform = .{ .x = @as(f32, @floatFromInt(e.x)), .y = @as(f32, @floatFromInt(e.y)), .w = w, .h = h, .tilt = th.turn * p };
                xf.deform = &e.t.deform;
            }
            return xf;
        }
        if (self.closing and self.expo) {
            // Windows of the other workspaces stay on their tile and fade; the picked workspace's grow back.
            if (self.pick_ws != null and e.tile != self.pick_ws.?) {
                alpha = p;
                p = 1;
            }
        }
        var tx = e.target.x;
        var ty = e.target.y;
        var scale = e.target.scale;
        if (self.press) |pi| {
            if (pi == i and self.expo and !self.closing) {
                // Dragged: the thumbnail follows the pointer.
                scale = self.tiles.scale(self.screen);
                tx = @as(i32, @intFromFloat(server.cursor.*.x)) - @as(i32, @intFromFloat(@as(f32, @floatFromInt(e.size.w)) * scale / 2));
                ty = @as(i32, @intFromFloat(server.cursor.*.y)) - @as(i32, @intFromFloat(@as(f32, @floatFromInt(e.size.h)) * scale / 2));
                p = 1;
            }
        }
        return .{
            .scale = 1 + (scale - 1) * p,
            .ax = @floatFromInt(e.x),
            .ay = @floatFromInt(e.y),
            .tx = @as(f32, @floatFromInt(tx - e.x)) * p,
            .ty = @as(f32, @floatFromInt(ty - e.y)) * p,
            .alpha = alpha,
            .force = true,
        };
    }

    /// The thumbnail rectangles in layout coordinates, for hit tests.
    fn thumb(e: Entry) layout.Rect {
        if (e.shown.w > 0) return e.shown;
        return .{ .x = e.target.x, .y = e.target.y, .w = @intFromFloat(@as(f32, @floatFromInt(e.size.w)) * e.target.scale), .h = @intFromFloat(@as(f32, @floatFromInt(e.size.h)) * e.target.scale) };
    }

    fn entryAt(self: *const Overview, px: i32, py: i32) ?usize {
        // Front to back: the entries are in stacking order.
        var i = self.entries.items.len;
        while (i > 0) : (i -= 1) {
            const r = thumb(self.entries.items[i - 1]);
            if (px >= r.x and px < r.x + r.w and py >= r.y and py < r.y + r.h) return i - 1;
        }
        return null;
    }
};

const overlay_dim = [4]f32{ 0, 0, 0, 0.55 };
const tile_fill = [4]f32{ 0.10, 0.11, 0.14, 1 };
const tile_hover = [4]f32{ 0.21, 0.52, 0.89, 1 };

fn overviewMoving() bool {
    const ov = server.overview orelse return false;
    return !ov.finished() or ov.posMoving();
}

fn openOverview(expo: bool) void {
    if (server.locked) return;
    if (server.overview) |ov| {
        // The same key again closes it.
        _ = ov;
        closeOverview(null);
        return;
    }
    if (expo and !server.effects.expo) return;
    if (!expo and !server.effects.scale) return;
    if (server.cursor_mode != .passthrough) return;
    // Not where it could not be drawn: it would swallow the keys and clicks unseen.
    if (!composable()) return;
    const ov = gpa.create(Overview) catch return;
    const bg = c.wlr_scene_tree_create(server.trees[1]) orelse {
        gpa.destroy(ov);
        return;
    };
    ov.* = .{ .expo = expo, .start_ms = currentMs(), .screen = screenArea(), .bg = bg };
    server.overview = ov;
    c.wlr_seat_pointer_clear_focus(server.seat);

    var visible: std.ArrayList(*Toplevel) = .empty;
    defer visible.deinit(gpa);
    for (server.toplevels.items) |t| {
        if (t.minimized or t.unmanaged()) continue;
        if (!expo and !onActiveWorkspace(t)) continue;
        visible.append(gpa, t) catch {};
    }
    const screen = ov.screen;
    _ = sceneRect(bg, screen, overlay_dim);
    if (expo) {
        ov.highlight = sceneRect(bg, .{ .x = 0, .y = 0, .w = 10, .h = 10 }, tile_hover);
        ov.tiles = overview.expoTiles(screen, server.ws.count, @max(12, @divTrunc(screen.w, 60)));
        var i: usize = 0;
        while (i < server.ws.count) : (i += 1) {
            if (sceneRect(bg, ov.tiles.rect(i), tile_fill)) |r| ov.tile_rects.append(gpa, r) catch {};
        }
        for (visible.items) |t| {
            const g = geometryOf(t);
            const tile = if (t.sticky) server.ws.active else t.workspace;
            ov.entries.append(gpa, .{ .t = t, .x = g.x, .y = g.y, .size = .{ .w = g.w, .h = g.h }, .target = ov.tiles.place(screen, tile, g.x, g.y), .tile = tile }) catch {};
        }
        ov.hover_tile = server.ws.active;
    } else {
        const area = workArea();
        const sizes = gpa.alloc(overview.Size, visible.items.len) catch return;
        defer gpa.free(sizes);
        const places = gpa.alloc(overview.Place, visible.items.len) catch return;
        defer gpa.free(places);
        for (visible.items, 0..) |t, k| {
            const g = geometryOf(t);
            sizes[k] = .{ .w = g.w, .h = g.h };
        }
        overview.scaleCells(area, sizes, @max(16, @divTrunc(area.w, 50)), places);
        for (visible.items, 0..) |t, k| {
            const g = geometryOf(t);
            ov.entries.append(gpa, .{ .t = t, .x = g.x, .y = g.y, .size = sizes[k], .target = places[k] }) catch {};
        }
    }
    updateOverviewHover();
    wakeOutputs();
}

/// Closes the overview; `pick` is the window to focus, `ws` the workspace to go to (Expo).
fn closeOverview(pick: ?*Toplevel) void {
    const ov = server.overview orelse return;
    if (ov.closing) return;
    ov.closing = true;
    ov.start_ms = currentMs();
    ov.press = null;
    if (ov.expo) {
        const ws = if (pick) |t| (if (t.sticky) server.ws.active else t.workspace) else (ov.hover_tile orelse server.ws.active);
        ov.pick_ws = ws;
        if (ws != server.ws.active) switchWorkspace(ws);
    }
    if (pick) |t| {
        if (t.minimized) setMinimized(t, false);
        focus(t);
    }
    wakeOutputs();
}

fn destroyOverview() void {
    const ov = server.overview orelse return;
    c.wlr_scene_node_destroy(&ov.bg.*.node);
    ov.entries.deinit(gpa);
    ov.tile_rects.deinit(gpa);
    server.overview = null;
    gpa.destroy(ov);
    // The scene output redraws everything when the normal path takes over again.
    wakeOutputs();
}

/// A window went away while the overview was up.
fn overviewForget(t: *Toplevel) void {
    const ov = server.overview orelse return;
    const i = ov.entryFor(t) orelse return;
    _ = ov.entries.orderedRemove(i);
    // The window chosen in the switcher stays the chosen one.
    if (ov.sel > i) ov.sel -= 1;
    if (ov.sel >= ov.entries.items.len) ov.sel = ov.entries.items.len -| 1;
    ov.hover = null;
    ov.press = null;
}

fn updateOverviewHover() void {
    const ov = server.overview orelse return;
    const px: i32 = @intFromFloat(server.cursor.*.x);
    const py: i32 = @intFromFloat(server.cursor.*.y);
    ov.hover = ov.entryAt(px, py);
    if (ov.expo) {
        ov.hover_tile = ov.tiles.at(server.ws.count, px, py);
        // A frame shows behind the tile under the pointer.
        if (ov.highlight) |h| {
            if (ov.hover_tile) |ti| {
                const r = ov.tiles.rect(ti);
                const b: i32 = 3;
                c.wlr_scene_node_set_position(&h.*.node, r.x - b, r.y - b);
                c.wlr_scene_rect_set_size(h, r.w + 2 * b, r.h + 2 * b);
                c.wlr_scene_node_set_enabled(&h.*.node, true);
            } else c.wlr_scene_node_set_enabled(&h.*.node, false);
        }
    }
    wakeOutputs();
}

// ---- the Alt+Tab switcher ----------------------------------------------------------------------------------

/// Draws the windows back to front by their distance from the chosen one, so the nearest is on top.
fn restackSwitcher(ov: *Overview) void {
    const n = ov.entries.items.len;
    var dist: usize = n;
    while (dist > 0) : (dist -= 1) {
        for (ov.entries.items, 0..) |e, i| {
            const d: usize = if (i > ov.sel) i - ov.sel else ov.sel - i;
            const dd = if (ov.switcher == .ring) @min(d, n - d) else d;
            if (dd == dist - 1 and dd < n) c.wlr_scene_node_raise_to_top(&e.t.tree.*.node);
        }
    }
}

/// Alt+Tab (dir = 1) or Alt+Shift+Tab (-1): opens the switcher on the next window, or moves on within it.
fn switcherStep(dir: i32) void {
    if (server.locked) return;
    if (server.overview) |ov| {
        if (ov.switcher == .off or ov.closing) return;
        const n = ov.entries.items.len;
        if (n == 0) return;
        ov.pos_from = ov.posNow();
        ov.pos_start = currentMs();
        const ni: i64 = @as(i64, @intCast(ov.sel)) + dir;
        const wrapped: usize = @intCast(@mod(ni, @as(i64, @intCast(n))));
        if (ov.switcher == .ring) {
            ov.pos_to = std.math.round(ov.pos_from) + @as(f32, @floatFromInt(dir));
        } else ov.pos_to = @floatFromInt(wrapped);
        ov.sel = wrapped;
        restackSwitcher(ov);
        wakeOutputs();
        return;
    }
    const kind = server.effects.switcher;
    if (kind == .off or server.cursor_mode != .passthrough) return;
    const ov = gpa.create(Overview) catch return;
    const bg = c.wlr_scene_tree_create(server.trees[1]) orelse {
        gpa.destroy(ov);
        return;
    };
    ov.* = .{ .expo = false, .start_ms = currentMs(), .screen = screenArea(), .bg = bg, .switcher = kind };
    // Most recently used first.
    var i = server.toplevels.items.len;
    while (i > 0) : (i -= 1) {
        const t = server.toplevels.items[i - 1];
        if (t.unmanaged() or !onActiveWorkspace(t)) continue;
        const g = geometryOf(t);
        ov.entries.append(gpa, .{ .t = t, .x = g.x, .y = g.y, .size = .{ .w = g.w, .h = g.h }, .target = .{ .x = g.x, .y = g.y, .scale = 1 } }) catch {};
    }
    if (ov.entries.items.len == 0) {
        c.wlr_scene_node_destroy(&bg.*.node);
        ov.entries.deinit(gpa);
        gpa.destroy(ov);
        return;
    }
    _ = sceneRect(bg, ov.screen, overlay_dim);
    const n = ov.entries.items.len;
    ov.sel = if (n > 1) (if (dir > 0) 1 else n - 1) else 0;
    ov.pos_from = @floatFromInt(ov.sel);
    ov.pos_to = ov.pos_from;
    ov.pos_start = 0;
    server.overview = ov;
    c.wlr_seat_pointer_clear_focus(server.seat);
    restackSwitcher(ov);
    wakeOutputs();
}

/// The Alt key came up: go to the chosen window.
fn confirmSwitcher() void {
    const ov = server.overview orelse return;
    if (ov.switcher == .off or ov.closing) return;
    if (ov.sel < ov.entries.items.len) closeOverview(ov.entries.items[ov.sel].t) else closeOverview(null);
}

fn overviewMotion() void {
    c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");
    updateOverviewHover();
}

/// A button press or release while the overview is up. Returns true: the client never sees it.
fn overviewButton(pressed: bool) bool {
    const ov = server.overview orelse return false;
    if (ov.closing) return true;
    const px: i32 = @intFromFloat(server.cursor.*.x);
    const py: i32 = @intFromFloat(server.cursor.*.y);
    if (pressed) {
        ov.press = ov.entryAt(px, py);
        if (ov.press == null and !ov.expo) closeOverview(null);
        if (ov.press == null and ov.expo and ov.tiles.at(server.ws.count, px, py) == null) closeOverview(null);
        wakeOutputs();
        return true;
    }
    const pressed_entry = ov.press;
    ov.press = null;
    if (ov.expo) {
        const tile = ov.tiles.at(server.ws.count, px, py);
        if (pressed_entry) |pi| {
            const e = &ov.entries.items[pi];
            if (tile != null and tile.? != e.tile) {
                // Dropped on another workspace: the window moves there and the overview stays up.
                const t = e.t;
                t.sticky = false;
                setWorkspace(t, tile.?);
                for (ov.entries.items) |*o| {
                    if (o.t != t and t.group != 0 and o.t.group == t.group) o.tile = tile.?;
                }
                e.tile = tile.?;
                e.target = ov.tiles.place(ov.screen, tile.?, e.x, e.y);
                updateOverviewHover();
                return true;
            }
            closeOverview(e.t);
            return true;
        }
        if (tile) |ti| {
            ov.hover_tile = ti;
            closeOverview(null);
        }
        return true;
    }
    if (pressed_entry) |pi| closeOverview(ov.entries.items[pi].t);
    return true;
}

/// A key while the overview is up (Escape closes it, Return picks the window under the pointer).
fn overviewKey(sym: c.xkb_keysym_t) void {
    const ov = server.overview orelse return;
    if (sym == c.XKB_KEY_Escape) {
        closeOverview(null);
    } else if (sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter) {
        if (ov.hover) |i| closeOverview(ov.entries.items[i].t) else closeOverview(null);
    }
}

// ---- zoom and colour filters (GLES only) --------------------------------------------------------------------

fn zoomMoving() bool {
    return @abs(server.zoom_now - server.zoom_target) > 0.002;
}

/// Eases the zoom toward its target.
fn tickZoom(now: u32) void {
    if (!zoomMoving()) {
        server.zoom_now = server.zoom_target;
        if (server.zoom_target == 1) server.zoom_win = null;
        return;
    }
    const dt: f32 = @floatFromInt(@min(now -% server.zoom_ms, 100));
    server.zoom_ms = now;
    // About a fifth of the way each frame at 60 Hz.
    const k = 1 - std.math.pow(f32, 0.8, dt / 16.0);
    server.zoom_now += (server.zoom_target - server.zoom_now) * k;
}

/// What is done to the finished frame: the zoom about the pointer and the colour filter.
fn currentPost(output: *c.wlr_output) gfx.Post {
    var p: gfx.Post = .{};
    if (server.gfx == null) return p;
    if (server.zoom_now > 1.001) {
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, output, &box);
        p.zoom = server.zoom_now;
        const fx = (server.cursor.*.x - @as(f64, @floatFromInt(box.x))) / @as(f64, @floatFromInt(@max(box.width, 1)));
        const fy = (server.cursor.*.y - @as(f64, @floatFromInt(box.y))) / @as(f64, @floatFromInt(@max(box.height, 1)));
        p.fx = @floatCast(std.math.clamp(fx, 0, 1));
        p.fy = @floatCast(std.math.clamp(fy, 0, 1));
        if (server.zoom_win) |w| {
            // Zoomed onto a window: the focus keeps the window's centre in the middle of the screen at every step.
            const bw: f32 = @floatFromInt(@max(box.width, 1));
            const bh: f32 = @floatFromInt(@max(box.height, 1));
            const cx = (@as(f32, @floatFromInt(w.x - box.x)) + @as(f32, @floatFromInt(w.w)) / 2) / bw;
            const cy = (@as(f32, @floatFromInt(w.y - box.y)) + @as(f32, @floatFromInt(w.h)) / 2) / bh;
            p.fx = zoomfit.focusFor(cx, server.zoom_now);
            p.fy = zoomfit.focusFor(cy, server.zoom_now);
        }
    }
    if (server.lens_on and server.effects.lens) {
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, output, &box);
        const bw: f64 = @floatFromInt(@max(box.width, 1));
        const bh: f64 = @floatFromInt(@max(box.height, 1));
        p.lens_x = @floatCast(std.math.clamp((server.cursor.*.x - @as(f64, @floatFromInt(box.x))) / bw, 0, 1));
        p.lens_y = @floatCast(std.math.clamp((server.cursor.*.y - @as(f64, @floatFromInt(box.y))) / bh, 0, 1));
        p.lens_r = 0.2; // a fifth of the screen's height
        p.lens_zoom = 2.5;
    }
    if (server.effects.water or ripplesLive()) {
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, output, &box);
        const bw: f32 = @floatFromInt(@max(box.width, 1));
        const bh: f32 = @floatFromInt(@max(box.height, 1));
        const now = currentMs();
        for (&server.ripples) |*r| {
            if (!r.live) continue;
            const f = anim.fraction(.{ .kind = .open, .start_ms = r.start_ms, .duration_ms = 1700 }, now);
            if (f >= 1) {
                r.live = false;
                continue;
            }
            p.ripples[p.ripple_count] = .{ (r.x - @as(f32, @floatFromInt(box.x))) / bw, (r.y - @as(f32, @floatFromInt(box.y))) / bh, 0.01 + 0.4 * anim.easeOut(f), (1 - f) };
            p.ripple_count += 1;
        }
    }
    if (server.effects.motion_blur) {
        const now_m = currentMs();
        if (server.cursor_mode == .move or anyWobble() or server.animating > 0 or server.cube != null or overviewMoving()) server.motion_ms = now_m;
        const since = now_m -% server.motion_ms;
        if (server.motion_ms != 0 and since < 180) p.motion = @as(f32, @floatFromInt(server.effects.motion_blur_amount)) / 100.0 * (1 - @as(f32, @floatFromInt(since)) / 180.0);
    }
    if (server.filter != .none or server.night_amount > 0) {
        var m = filters.matrixFor(server.filter);
        if (server.night_amount > 0) m = nightlight.apply(m, server.effects.night_temperature, server.night_amount);
        p.m = gfx.fromRows(m.rows);
        p.off = m.off;
    }
    return p;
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

fn nightTick(_: ?*anyopaque) callconv(.c) c_int {
    nightUpdate();
    return 0;
}

/// Looks at the clock (and the settings) and warms or cools the screen; looks again in half a minute while it is on.
fn nightUpdate() void {
    const e = server.effects;
    var amount: f32 = 0;
    if (e.night_light and server.gfx != null) amount = nightlight.strength(localMinutes(), e.night_start, e.night_end, 30);
    if (amount != server.night_amount) {
        server.night_amount = amount;
        wakeOutputs();
    }
    if (!e.night_light) return;
    if (server.night_timer == null) server.night_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(server.display), nightTick, null);
    if (server.night_timer) |tm| _ = c.wl_event_source_timer_update(tm, 30000);
}

fn zoomBy(factor: f32) void {
    if (server.gfx == null or !server.effects.zoom) return;
    server.zoom_win = null;
    server.zoom_target = std.math.clamp(server.zoom_target * factor, 1.0, 8.0);
    if (server.zoom_target < 1.05) server.zoom_target = 1.0;
    server.zoom_ms = currentMs();
    wakeOutputs();
}

/// Zooms the screen onto the focused window so that it fills most of it, or back out when it already is.
fn zoomWindow() void {
    if (server.gfx == null or !server.effects.zoom or server.locked) return;
    if (server.zoom_win != null and server.zoom_target > 1) {
        server.zoom_target = 1;
        server.zoom_ms = currentMs();
        wakeOutputs();
        return;
    }
    const t = topWindow() orelse return;
    const out = outputOf(t) orelse return;
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    c.wlr_output_layout_get_box(server.output_layout, out, &box);
    if (box.width <= 0 or box.height <= 0) return;
    const g = geometryOf(t);
    const bw: f32 = @floatFromInt(box.width);
    const bh: f32 = @floatFromInt(box.height);
    const fit = zoomfit.fit(.{
        .x = @as(f32, @floatFromInt(g.x - box.x)) / bw,
        .y = @as(f32, @floatFromInt(g.y - box.y)) / bh,
        .w = @as(f32, @floatFromInt(g.w)) / bw,
        .h = @as(f32, @floatFromInt(g.h)) / bh,
    }, 0.92);
    if (fit.zoom <= 1.05) return;
    server.zoom_win = g;
    server.zoom_target = fit.zoom;
    server.zoom_ms = currentMs();
    wakeOutputs();
}

fn nextFilter() void {
    if (server.gfx == null) return;
    server.filter = server.filter.next();
    wakeOutputs();
}

// ---- animations ------------------------------------------------------------------------------------------------

fn nowMs(ts: *const std.c.timespec) u32 {
    const ms: i64 = @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    return @truncate(@as(u64, @bitCast(ms)));
}

fn currentMs() u32 {
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &now);
    return nowMs(&now);
}

/// The transform of a window tree while it is animated (the lookup `render` calls for each tree).
fn xfOf(node: *c.wlr_scene_node) ?anim.Xf {
    if (node.parent != server.trees[2] and node.parent != server.fs_tree and node.parent != server.menu_tree) return null;
    const t: *Toplevel = @ptrCast(@alignCast(node.data orelse return null));
    if (face_filter) |f| {
        // One face of the cube: this workspace's windows (and sticky ones), drawn plainly, and nothing else.
        if (t.minimized or t.shelved or !groupShows(t) or !(t.sticky or t.workspace == f)) return .{ .hidden = true };
        return .{ .force = true };
    }
    var result: ?anim.Xf = null;
    if (server.overview) |ov| result = ov.xfFor(t);
    if (result == null and t.shelved) result = shelfXf(t);
    if (result == null) {
        if (t.anim) |a| {
            const size = t.contentSize();
            const screen = screenArea();
            result = anim.atStyled(a, currentMs(), @floatFromInt(node.x), @floatFromInt(node.y), @floatFromInt(size.w), @floatFromInt(size.h), @floatFromInt(screen.y + screen.h), &t.deform);
        }
    }
    if (t.wobble) |w| {
        var xf = result orelse anim.Xf{};
        xf.warp = &w.warp;
        result = xf;
    }
    // Translucent windows (their own opacity, or dimmed for not having the focus) lie on a blurred background.
    if (server.effects.blur and server.gfx != null and effectiveOpacity(t) < 1.0) {
        var xf = result orelse anim.Xf{};
        xf.blur = true;
        var g = geometryOf(t);
        g.h = shownHeight(t, g.h);
        xf.blur_rect = rectF(g);
        result = xf;
    }
    if (looksOn()) {
        var xf = result orelse anim.Xf{};
        xf.look = lookOf(t);
        result = xf;
    }
    if (dimOf(t)) |amount| {
        var xf = result orelse anim.Xf{};
        xf.dim = amount;
        result = xf;
    }
    return result;
}

/// How much darker the window is drawn because a dialog that belongs to it has the focus, or null.
fn dimOf(t: *const Toplevel) ?f32 {
    if (server.effects.dim_parent == 0 or server.gfx == null) return null;
    const me = t.xdg orelse return null;
    const top = topWindow() orelse return null;
    // The dialog's parent, its parent's parent and so on.
    var p = (top.xdg orelse return null).*.parent;
    var depth: usize = 0;
    while (p != null and depth < 8) : (depth += 1) {
        if (p.? == me) return @as(f32, @floatFromInt(server.effects.dim_parent)) / 100.0;
        p = p.?.*.parent;
    }
    return null;
}

/// Whether the dialog the user is in dims the window it belongs to, so the composer has to draw the frame.
fn dimNeeded() bool {
    if (server.effects.dim_parent == 0 or server.gfx == null) return false;
    const top = topWindow() orelse return false;
    const x = top.xdg orelse return false;
    return x.*.parent != null;
}

/// Whether any window is dressed by the composer: a shadow, rounded corners or a glow.
fn looksOn() bool {
    if (server.gfx == null) return false;
    const e = server.effects;
    return e.shadow_size > 0 or e.corner_radius > 0 or e.focus_glow;
}

/// How the composer dresses this window; windows that fill the screen are left square and shadowless.
fn lookOf(t: *Toplevel) anim.Look {
    const g = geometryOf(t);
    var look: anim.Look = .{ .x = @floatFromInt(g.x), .y = @floatFromInt(g.y), .w = @floatFromInt(g.w), .h = @floatFromInt(shownHeight(t, g.h)) };
    if (t.fullscreen) return look;
    const e = server.effects;
    if (!t.maximized) look.radius = @floatFromInt(e.corner_radius);
    look.shadow_size = @floatFromInt(e.shadow_size);
    look.shadow_alpha = @as(f32, @floatFromInt(e.shadow_strength)) / 100.0;
    look.shadow_dy = look.shadow_size * 0.25;
    if (e.focus_glow and isFocused(t)) {
        look.glow = .{ e.glow_color[0], e.glow_color[1], e.glow_color[2], 0.8 };
        look.glow_size = 14;
    }
    return look;
}

/// The cube for this frame while it turns; null when it is done or not in use.
fn currentCube(now: u32) ?gfx.Cube {
    const turn = server.cube orelse return null;
    const ms = anim.switchMs(server.effects.animation_ms, server.effects.switch_speed);
    const f = anim.fraction(.{ .kind = .open, .start_ms = turn.start_ms, .duration_ms = ms }, now);
    if (f >= 1 or server.gfx == null or server.overview != null) {
        server.cube = null;
        return null;
    }
    const flat: ?cube_mod.Switch = switch (switchStyle()) {
        .none, .cube => null,
        inline else => |named| @field(cube_mod.Switch, @tagName(named)),
    };
    // Switching the setting off during a change lets that change finish as the cube.
    return .{
        .pos = cube_mod.position(turn.from, turn.to, server.ws.count, anim.easeOut(f)),
        .tilt = if (flat == null) 0.28 * @sin(std.math.pi * f) else 0,
        .count = server.ws.count,
        .filter = setFaceFilter,
        .style = flat,
        .from = turn.from,
        .to = turn.to,
        .forward = turn.to > turn.from,
        .progress = anim.easeOut(f),
    };
}

/// What falls over the desktop: `weather`, or snow when only the old `snow` key is set.
fn weatherKind() ?snow_mod.Kind {
    return switch (server.effects.weather) {
        .none => if (server.effects.snow) snow_mod.Kind.snow else null,
        inline else => |named| @field(snow_mod.Kind, @tagName(named)),
    };
}

/// Snow, the pointer finder, flames and the paint strokes, as the sprites to draw this frame.
fn currentSprites(now: u32, output: *c.wlr_output) []const gfx.Sprite {
    server.sprite_list.clearRetainingCapacity();
    const list = &server.sprite_list;
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    c.wlr_output_layout_get_box(server.output_layout, output, &box);
    const w: f32 = @floatFromInt(@max(box.width, 1));
    const h: f32 = @floatFromInt(@max(box.height, 1));
    if (server.gfx == null) return list.items;
    if (weatherKind()) |kind| {
        const count = @max(1, snow_mod.baseCount(kind) * server.effects.weather_amount / 100);
        const speed: f32 = @as(f32, @floatFromInt(server.effects.weather_speed)) / 100.0;
        // Another kind, amount or speed starts the weather again.
        if (server.snow == null or server.snow.?.kind != kind or server.snow.?.count != @min(count, snow_mod.max_flakes) or server.snow.?.speed != speed)
            server.snow = snow_mod.Snow.initKind(kind, w, h, count, speed, @as(u64, now) | 1);
        const dt: f32 = @as(f32, @floatFromInt(@min(now -% server.snow_ms, 100))) / 1000.0;
        server.snow_ms = now;
        server.snow.?.step(dt, w, h);
        var dots: [snow_mod.max_dots]snow_mod.Dot = undefined;
        const n = server.snow.?.dots(&dots);
        for (dots[0..n]) |d| {
            list.append(gpa, .{ .x = d.x + @as(f32, @floatFromInt(box.x)), .y = d.y + @as(f32, @floatFromInt(box.y)), .radius = d.radius, .alpha = d.alpha, .kind = if (d.ring) .ring else if (d.glow) .glow else .dot, .tint = d.tint }) catch break;
        }
    } else server.snow = null;
    if (server.finder_ms != 0) {
        const f = anim.fraction(.{ .kind = .open, .start_ms = server.finder_ms, .duration_ms = 900 }, now);
        if (f >= 1) {
            server.finder_ms = 0;
        } else {
            const e = anim.easeOut(f);
            list.append(gpa, .{ .x = @floatCast(server.cursor.*.x), .y = @floatCast(server.cursor.*.y), .radius = 30 + 160 * e, .alpha = 1 - f, .kind = .ring }) catch {};
        }
    }
    if (server.effects.fire and (server.fire_on or (server.fire != null and server.fire.?.count > 0))) {
        if (server.fire == null) server.fire = fire_mod.Fire.init(@as(u64, now) | 1);
        const dt: f32 = @as(f32, @floatFromInt(@min(now -% server.fire_ms, 100))) / 1000.0;
        server.fire_ms = now;
        server.fire.?.step(dt, server.fire_on, @floatCast(server.cursor.*.x), @floatCast(server.cursor.*.y));
        for (server.fire.?.particles[0..server.fire.?.count]) |p| {
            const pr = fire_mod.Fire.progress(p);
            list.append(gpa, .{ .x = p.x, .y = p.y, .radius = p.size * (1 - 0.65 * pr), .alpha = 1 - pr, .kind = .flame }) catch break;
        }
    } else if (!server.effects.fire) {
        server.fire = null;
        server.fire_on = false;
    }
    if (server.sparks) |*sp| {
        if (now != server.sparks_ms) {
            sp.step(@as(f32, @floatFromInt(@min(now -% server.sparks_ms, 100))) / 1000.0);
            server.sparks_ms = now;
        }
        for (sp.items[0..sp.count]) |spark| {
            const pr = sparks_mod.Sparks.progress(spark);
            list.append(gpa, .{ .x = spark.x, .y = spark.y, .radius = spark.size * (1 - 0.5 * pr), .alpha = (1 - pr) * 0.9, .kind = if (spark.glow) .glow else .dot, .tint = spark.tint }) catch break;
        }
    }
    if (server.gesture_on) {
        for (server.gesture_pts.items) |pt| {
            list.append(gpa, .{ .x = pt[0], .y = pt[1], .radius = 4, .alpha = 0.9, .tint = .{ 0.3, 0.65, 1.0 } }) catch break;
        }
    }
    if (server.effects.paint) {
        for (server.paint_pts.items) |pt| {
            list.append(gpa, .{ .x = pt[0], .y = pt[1], .radius = 4.5, .alpha = 0.95, .tint = .{ 1.0, 0.18, 0.1 } }) catch break;
        }
    }
    return list.items;
}

/// A window that closes leaves its last picture to fade (the animations setting).
fn startGhost(t: *Toplevel) void {
    const buf = t.snap orelse return;
    // A close that bends the window (genie, tv, ...) is a ghost of its own kind.
    const bend: ?anim.Style = switch (server.effects.close_effect) {
        .slide => anim.Style.slide,
        .tv => .tv,
        .genie => .genie,
        .dream => .dream,
        .spin => .spin,
        .flip => .flip,
        .fall => .fall,
        .accordion => .accordion,
        else => null,
    };
    if (!server.effects.animations or server.gfx == null or t.minimized or !onActiveWorkspace(t) or t.snap_rect[2] <= 0) {
        t.releaseSnap();
        return;
    }
    const now = currentMs();
    // `random` takes one of the three each time.
    const style: gfx.Ghost.Style = switch (server.effects.close_effect) {
        .fade => .fade,
        .burn => .burn,
        .shatter => .shatter,
        .random => switch (((now *% 2654435761) >> 7) % 3) {
            0 => .fade,
            1 => .burn,
            else => .shatter,
        },
        else => .bent,
    };
    // The ghost takes over the lock.
    server.ghosts.append(gpa, .{ .buf = buf, .x = t.snap_rect[0], .y = t.snap_rect[1], .w = t.snap_rect[2], .h = t.snap_rect[3], .start_ms = now, .style = style, .look = bend orelse .fade, .seed = now | 1 }) catch {
        t.releaseSnap();
        return;
    };
    t.snap = null;
    wakeOutputs();
}

/// The fading windows for this frame; the ones that have faded are let go.
fn currentGhosts(now: u32) []const gfx.Ghost {
    server.ghost_out.clearRetainingCapacity();
    var i: usize = 0;
    while (i < server.ghosts.items.len) {
        const gh = server.ghosts.items[i];
        const duration: u32 = switch (gh.style) {
            .fade => server.effects.animation_ms,
            .burn => @max(900, server.effects.animation_ms * 4),
            .shatter => @max(800, server.effects.animation_ms * 4),
            .bent => @max(250, server.effects.animation_ms),
        };
        const f = anim.fraction(.{ .kind = .open, .start_ms = gh.start_ms, .duration_ms = duration }, now);
        if (f >= 1 or server.gfx == null) {
            c.wlr_buffer_unlock(&gh.buf.*.base);
            _ = server.ghosts.orderedRemove(i);
            continue;
        }
        if (gh.buf.*.texture) |tex| {
            const e = anim.easeOut(f);
            var ghost: gfx.Ghost = .{ .texture = tex, .x = gh.x, .y = gh.y, .w = gh.w, .h = gh.h, .scale = if (gh.style == .fade) 1 - 0.1 * e else 1, .alpha = if (gh.style == .fade) 1 - e else 1, .style = gh.style, .t = f, .seed = gh.seed };
            if (gh.style == .bent) {
                // A genie runs to the bottom middle of the screen, where the taskbar usually is.
                const screen = screenArea();
                ghost.deform = .{ .style = gh.look, .a = e, .x = gh.x, .y = gh.y, .w = gh.w, .h = gh.h, .tx = @floatFromInt(screen.x + @divTrunc(screen.w, 2)), .ty = @floatFromInt(screen.y + screen.h), .screen_h = @floatFromInt(screen.y + screen.h) };
                ghost.alpha = ghost.deform.alpha();
                if (gh.look == .slide) ghost.slide = e * gh.h * 0.6;
            }
            server.ghost_out.append(gpa, ghost) catch {};
        }
        i += 1;
    }
    return server.ghost_out.items;
}

fn addRipple(now: u32) void {
    var slot: usize = 0;
    var oldest: u32 = 0;
    for (server.ripples, 0..) |r, i| {
        if (!r.live) {
            slot = i;
            oldest = std.math.maxInt(u32);
            break;
        }
        const age = now -% r.start_ms;
        if (age >= oldest) {
            oldest = age;
            slot = i;
        }
    }
    server.ripples[slot] = .{ .x = @floatCast(server.cursor.*.x), .y = @floatCast(server.cursor.*.y), .start_ms = now, .live = true };
}

fn ripplesLive() bool {
    for (server.ripples) |r| {
        if (r.live) return true;
    }
    return false;
}

fn toggleLens() void {
    if (server.gfx == null or !server.effects.lens) return;
    server.lens_on = !server.lens_on;
    wakeOutputs();
}

fn toggleFire() void {
    if (server.gfx == null or !server.effects.fire) return;
    server.fire_on = !server.fire_on;
    server.fire_ms = currentMs();
    wakeOutputs();
}

fn togglePaint() void {
    if (server.gfx == null or !server.effects.paint) return;
    server.paint_on = !server.paint_on;
    server.paint_down = false;
    if (server.paint_on) c.wlr_seat_pointer_clear_focus(server.seat);
    wakeOutputs();
}

fn clearPaint() void {
    server.paint_pts.clearRetainingCapacity();
    wakeOutputs();
}

/// Adds a point to the stroke being drawn, filling in the gap since the last one.
fn paintPoint() void {
    const x: f32 = @floatCast(server.cursor.*.x);
    const y: f32 = @floatCast(server.cursor.*.y);
    if (server.paint_pts.items.len > 20000) return;
    if (server.paint_pts.items.len > 0 and server.paint_down) {
        const last = server.paint_pts.items[server.paint_pts.items.len - 1];
        const dx = x - last[0];
        const dy = y - last[1];
        const dist = @sqrt(dx * dx + dy * dy);
        if (dist < 1.5) return;
        var k: f32 = 3;
        while (k < dist) : (k += 3) {
            server.paint_pts.append(gpa, .{ last[0] + dx * k / dist, last[1] + dy * k / dist }) catch return;
        }
    }
    server.paint_pts.append(gpa, .{ x, y }) catch {};
}

fn showPointer() void {
    if (server.gfx == null) return;
    server.finder_ms = currentMs();
    wakeOutputs();
}

/// With blur on, a frame that has a translucent window on it is composed by the GLES composer.
fn blurNeeded() bool {
    if (!server.effects.blur or server.gfx == null) return false;
    if (server.opened == 0) return false;
    for (server.toplevels.items) |t| {
        if (t.minimized or !onActiveWorkspace(t)) continue;
        if (effectiveOpacity(t) < 1.0) return true;
    }
    return false;
}

fn anyWobble() bool {
    for (server.toplevels.items) |t| {
        if (t.wobble != null) return true;
    }
    return false;
}

fn freeWobble(t: *Toplevel) void {
    if (t.wobble) |w| gpa.destroy(w);
    t.wobble = null;
}

fn rectF(r: layout.Rect) [4]f32 {
    return .{ @floatFromInt(r.x), @floatFromInt(r.y), @floatFromInt(r.w), @floatFromInt(r.h) };
}

/// Wobbly windows: follows each window's real rectangle with its spring mesh. A window that jumps (a snap,
/// maximize, a tiling change) starts a wobble from where it was; a drag holds the mesh at the pointer.
fn tickWobbles(now: u32) void {
    const dt: f32 = @as(f32, @floatFromInt(@min(now -% server.wobble_ms, 100))) / 1000.0;
    server.wobble_ms = now;
    const on = server.effects.wobbly and server.gfx != null;
    for (server.toplevels.items) |t| {
        if (!on) {
            freeWobble(t);
            continue;
        }
        const g = geometryOf(t);
        if (t.wobble) |w| {
            const r = rectF(g);
            w.setRest(r[0], r[1], r[2], r[3]);
            w.step(dt);
            if (w.settled()) freeWobble(t);
        } else if (t.last_geom) |old| {
            const moved = @abs(old.x - g.x) > 8 or @abs(old.y - g.y) > 8 or @abs(old.w - g.w) > 8 or @abs(old.h - g.h) > 8;
            if (moved and !t.minimized and server.overview == null and t.anim == null and g.w > 0 and g.h > 0) {
                const w = gpa.create(wobble_mod.Wobble) catch continue;
                const o = rectF(old);
                w.* = wobble_mod.Wobble.init(o[0], o[1], o[2], o[3]);
                w.params = wobble_mod.paramsFor(server.effects.wobble_stiffness, server.effects.wobble_friction);
                const r = rectF(g);
                w.setRest(r[0], r[1], r[2], r[3]);
                w.step(dt);
                t.wobble = w;
            }
        }
        t.last_geom = g;
    }
}

fn wakeOutputs() void {
    for (server.outputs.items) |o| c.wlr_output_schedule_frame(o.output);
}

/// Whether any screen can show what the effects draw: the composer draws upright screens only.
fn composable() bool {
    for (server.outputs.items) |o| {
        if (o.output.enabled and o.output.transform == c.WL_OUTPUT_TRANSFORM_NORMAL) return true;
    }
    return false;
}

fn startAnimation(t: *Toplevel, kind: anim.Kind) void {
    if (!server.effects.animations or !composable()) return;
    var a: anim.Anim = .{ .kind = kind, .start_ms = currentMs(), .duration_ms = server.effects.animation_ms };
    // The styles that bend a window need the GLES composer; without it every style is a fade.
    const choice = if (kind == .minimize) server.effects.minimize_style else server.effects.open_style;
    a.style = config.styleOf(choice, a.start_ms);
    if (server.gfx == null and a.style != .zoom) a.style = .fade;
    if (kind == .minimize) {
        // Shrink toward the bottom middle of the screen, where the taskbar usually is.
        const screen = screenArea();
        const size = t.contentSize();
        a.to_x = @as(f32, @floatFromInt(screen.x + @divTrunc(screen.w, 2))) - @as(f32, @floatFromInt(t.tree.*.node.x + @divTrunc(size.w, 2)));
        a.to_y = @as(f32, @floatFromInt(screen.y + screen.h)) - @as(f32, @floatFromInt(t.tree.*.node.y + @divTrunc(size.h, 2)));
        a.target_x = @floatFromInt(t.tree.*.node.x + @divTrunc(size.w, 2) + @as(i32, @intFromFloat(a.to_x)));
        a.target_y = @floatFromInt(screen.y + screen.h);
    } else {
        // Coming in, a genie grows out of the same place a minimized window goes to.
        const screen = screenArea();
        a.target_x = @floatFromInt(screen.x + @divTrunc(screen.w, 2));
        a.target_y = @floatFromInt(screen.y + screen.h);
    }
    if (t.anim == null) server.animating += 1;
    t.anim = a;
    wakeOutputs();
}

fn finishAnimation(t: *Toplevel) void {
    if (t.anim == null) return;
    t.anim = null;
    if (server.animating > 0) server.animating -= 1;
    showIfVisible(t);
}

/// Called before each frame: ends the animations that have run their course.
fn tickAnimations(now: u32) void {
    if (server.overview) |ov| {
        if (ov.closing and ov.finished()) destroyOverview();
    }
    if (server.animating == 0) return;
    for (server.toplevels.items) |t| {
        if (t.anim) |a| {
            if (anim.done(a, now)) finishAnimation(t);
        }
    }
}

// ---- rules, placement, stacking and opacity ---------------------------------------------------------------------

fn spanOrEmpty(p: [*c]const u8) []const u8 {
    return if (p == null) "" else std.mem.span(p);
}

/// What the window's `[[rules]]` say about it, apart from where it goes (see `placeNew`).
fn applyRule(t: *Toplevel, r: rules.Rule) void {
    if (r.floating) |f| t.floating = f;
    if (r.workspace) |w| {
        if (w < server.ws.count) t.workspace = w;
    }
    if (r.sticky) |v| t.sticky = v;
    if (r.above) |v| {
        t.above = v;
        if (v) t.below = false;
    }
    if (r.below) |v| {
        t.below = v;
        if (v) t.above = false;
    }
    if (r.opacity) |v| t.opacity = v;
}

/// The rectangles of the other windows on the screen (for smart placement and edge magnetism).
fn otherWindows(except: *const Toplevel, out: []layout.Rect) usize {
    var n: usize = 0;
    for (server.managed.items) |o| {
        if (o == except or o.minimized or !onActiveWorkspace(o) or n >= out.len) continue;
        out[n] = geometryOf(o);
        n += 1;
    }
    return n;
}

// ---- remembered window sizes and places (remember-geometry) -----------------------------------------------

var remembered: geometry_mod.Memory = .{};
var remembered_loaded = false;

fn memoryPath(buf: []u8) ?[:0]const u8 {
    if (std.c.getenv("XDG_STATE_HOME")) |d| return std.fmt.bufPrintSentinel(buf, "{s}/dkde/window-geometry", .{std.mem.span(d)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.local/state/dkde/window-geometry", .{std.mem.span(home)}, 0) catch null;
}

fn rememberedFor(app_id: []const u8) ?geometry_mod.Entry {
    if (!remembered_loaded) {
        remembered_loaded = true;
        var buf: [1024]u8 = undefined;
        if (memoryPath(&buf)) |path| if (readFile(path)) |text| {
            defer gpa.free(text);
            remembered = geometry_mod.parse(gpa, text) catch .{};
        };
    }
    return remembered.get(app_id);
}

/// As a floating window closes: keeps where it was, for the next time its program opens.
fn rememberGeometry(t: *Toplevel) void {
    if (!server.remember_geometry or t.hasParent() or t.minimized or t.maximized or t.fullscreen) return;
    if (server.policy == .tiling and !t.floating) return;
    const id = spanOrEmpty(t.appId());
    if (id.len == 0) return;
    _ = rememberedFor(id); // loads the file first
    const g = geometryOf(t);
    const changed = remembered.put(gpa, id, .{ .x = g.x, .y = g.y, .w = g.w, .h = g.h }) catch false;
    if (!changed) return;
    var buf: [1024]u8 = undefined;
    const path = memoryPath(&buf) orelse return;
    const text = geometry_mod.format(gpa, &remembered) catch return;
    defer gpa.free(text);
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| mkdirAll(path[0..slash]);
    // Written beside the file and renamed over it: a crash or a full disk mid-write
    // must not leave a half file that the next start reads as the whole memory.
    var tmp_buf: [1100]u8 = undefined;
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.new", .{path}, 0) catch return;
    const f = c.fopen(tmp.ptr, "wb") orelse return;
    const wrote = c.fwrite(text.ptr, 1, text.len, f) == text.len;
    const closed = c.fclose(f) == 0;
    if (!wrote or !closed or c.rename(tmp.ptr, path.ptr) != 0) _ = c.unlink(tmp.ptr);
}

/// `mkdir -p`: every missing folder on the way.
fn mkdirAll(dir: []const u8) void {
    var buf: [1024]u8 = undefined;
    if (dir.len == 0 or dir.len >= buf.len) return;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    var i: usize = 1;
    while (i <= dir.len) : (i += 1) {
        if (i != dir.len and buf[i] != '/') continue;
        const keep = buf[i];
        buf[i] = 0;
        _ = c.mkdir(@ptrCast(&buf), 0o755);
        buf[i] = keep;
    }
}

/// Puts a window that has just appeared where its rule or the `placement` setting says.
/// Moves a window without resizing it. An X11 program is told: it places its menus and tooltips by where it
/// believes its window is.
fn moveWindow(t: *Toplevel, x: i32, y: i32) void {
    c.wlr_scene_node_set_position(&t.tree.*.node, x, y);
    const xs = t.xs orelse return;
    if (t.unmanaged()) return;
    c.wlr_xwayland_surface_configure(xs, std.math.lossyCast(i16, x), std.math.lossyCast(i16, y), xs.width, xs.height);
}

fn placeNew(t: *Toplevel, rule: rules.Rule) void {
    var r = rule;
    // A rule that says nothing about size or place leaves it to what the program had last time.
    if (server.remember_geometry and !t.hasParent() and (server.policy == .floating or t.floating) and
        r.width == null and r.height == null and r.x == null and r.y == null and r.position == null)
    {
        if (rememberedFor(spanOrEmpty(t.appId()))) |e| {
            const a = workArea();
            const fit = geometry_mod.fit(e, a.x, a.y, a.w, a.h);
            r.x = fit.x;
            r.y = fit.y;
            r.width = fit.w;
            r.height = fit.h;
        }
    }
    const area = workArea();
    const size = t.contentSize();
    const w = r.width orelse (if (size.w > 0) size.w else 640);
    const h = r.height orelse (if (size.h > 0) size.h else 420);
    var rect = layout.Rect{ .x = area.x, .y = area.y, .w = w, .h = h };
    if (r.x != null or r.y != null) {
        rect.x = r.x orelse area.x;
        rect.y = r.y orelse area.y;
    } else if (r.position) |p| {
        rect = place_mod.put(area, w, h, p);
    } else switch (server.placement) {
        .cascade => {
            const step = layout.cascade(area, server.opened);
            const spot = layout.within(area, step.x, step.y, w, h);
            rect.x = spot.x;
            rect.y = spot.y;
        },
        .center => rect = place_mod.put(area, w, h, .center),
        .smart => {
            var others: [64]layout.Rect = undefined;
            const n = otherWindows(t, &others);
            const spot = place_mod.smart(area, w, h, others[0..n]);
            rect.x = spot.x;
            rect.y = spot.y;
        },
        .pointer => {
            rect.x = std.math.clamp(@as(i32, @intFromFloat(server.cursor.*.x)) - @divTrunc(w, 2), area.x, @max(area.x, area.x + area.w - w));
            rect.y = std.math.clamp(@as(i32, @intFromFloat(server.cursor.*.y)) - @divTrunc(h, 2), area.y, @max(area.y, area.y + area.h - h));
        },
    }
    moveWindow(t, rect.x, rect.y);
    if (r.width != null or r.height != null) place(t, rect);
}

/// Windows kept above or below the rest go back to their layer after anything else was raised.
fn updateStacking() void {
    for (server.toplevels.items) |t| {
        if (t.below) c.wlr_scene_node_lower_to_bottom(&t.tree.*.node);
    }
    for (server.toplevels.items) |t| {
        if (t.above) c.wlr_scene_node_raise_to_top(&t.tree.*.node);
    }
}

fn setBufferOpacity(buffer: ?*c.wlr_scene_buffer, _: c_int, _: c_int, data: ?*anyopaque) callconv(.c) void {
    const v: *f32 = @ptrCast(@alignCast(data.?));
    c.wlr_scene_buffer_set_opacity(buffer, v.*);
}

fn isFocused(t: *const Toplevel) bool {
    const surface = t.surf() orelse return false;
    return server.seat.*.keyboard_state.focused_surface == surface;
}

/// The window's own opacity, times the dimming for windows that do not have the focus.
fn applyOpacity(t: *Toplevel) void {
    var v: f32 = effectiveOpacity(t);
    c.wlr_scene_node_for_each_buffer(&t.tree.*.node, setBufferOpacity, &v);
}

/// How far down the focus order a window is on its workspace (0 = the one on top).
fn focusRank(t: *const Toplevel) usize {
    var rank: usize = 0;
    var i = server.toplevels.items.len;
    while (i > 0) : (i -= 1) {
        const o = server.toplevels.items[i - 1];
        if (o == t) return rank;
        if (!o.minimized and onActiveWorkspace(o)) rank += 1;
    }
    return rank;
}

/// The window's own opacity, with dimming for not having the focus: one step, or (trailfocus) more the further back.
fn effectiveOpacity(t: *Toplevel) f32 {
    var v: f32 = t.opacity;
    if (server.effects.trailfocus) {
        v *= @max(0.35, 1.0 - 0.17 * @as(f32, @floatFromInt(focusRank(t))));
    } else if (server.inactive_opacity < 1.0 and !isFocused(t)) {
        v *= server.inactive_opacity;
    }
    if (opacified(t)) v *= 0.28;
    return v;
}

fn rectsOverlap(a: layout.Rect, b: layout.Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

/// With Opacify on: whether `t` lies over the window the pointer is on.
fn opacified(t: *Toplevel) bool {
    if (!server.effects.opacify) return false;
    const h = server.opacify_for orelse return false;
    if (h == t or h.minimized) return false;
    var seen_h = false;
    for (server.toplevels.items) |o| {
        if (o == h) {
            seen_h = true;
            continue;
        }
        if (o == t) return seen_h and !t.minimized and onActiveWorkspace(t) and rectsOverlap(geometryOf(t), geometryOf(h));
    }
    return false;
}

/// The pointer moved onto a (different) window, or off all of them.
fn updateOpacify(over: ?*Toplevel) void {
    if (!server.effects.opacify) return;
    if (server.opacify_for == over) return;
    server.opacify_for = over;
    refreshOpacity();
    wakeOutputs();
}

fn refreshOpacity() void {
    for (server.toplevels.items) |t| applyOpacity(t);
}

/// Put the window at a corner, an edge or the centre; it keeps its size and leaves the tiling.
fn putWindow(t: *Toplevel, pos: place_mod.Position) void {
    if (t.maximized) {
        t.maximized = false;
        t.setMaxFlag(false);
    }
    t.floating = true;
    t.cell = null;
    t.saved = null;
    t.setTiledEdges(0);
    const size = t.contentSize();
    const rect = place_mod.put(workAreaOf(outputOf(t)), size.w, size.h, pos);
    moveWindow(t, rect.x, rect.y);
    restackFullscreen();
    arrange();
}

/// The part of a window that is shown now, in layout pixels tall: all of it, or what a roll has got to.
fn shownHeight(t: *const Toplevel, full: i32) i32 {
    if (!t.rolled and !t.rolling) return full;
    return @min(full, @as(i32, @intFromFloat(@max(t.roll_h, 1))));
}

/// Crops the window to `h` pixels from the top of its content (null: whole again).
fn applyRollClip(t: *Toplevel, h: ?f32) void {
    const node = &t.tree.*.node;
    const h_px = h orelse return c.wlr_scene_subsurface_tree_set_clip(node, null);
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    if (t.xdg) |x| {
        box = .{ .x = x.base.*.geometry.x, .y = x.base.*.geometry.y, .width = x.base.*.geometry.width, .height = @intFromFloat(@max(h_px, 1)) };
    } else {
        box = .{ .x = 0, .y = 0, .width = t.contentSize().w, .height = @intFromFloat(@max(h_px, 1)) };
    }
    c.wlr_scene_subsurface_tree_set_clip(node, &box);
}

/// Rolls the window up to its title bar, or back down. A full-screen window is not rolled.
fn toggleRollup(t: *Toplevel) void {
    if (t.fullscreen or t.shelved) return;
    const full: f32 = @floatFromInt(t.contentSize().h);
    if (full <= 0) return;
    const now = currentMs();
    t.roll_from = if (t.rolling or t.rolled) t.roll_h else full;
    t.rolled = !t.rolled;
    t.roll_to = if (t.rolled) @min(full, @as(f32, @floatFromInt(server.rollup_height))) else full;
    t.roll_start = now;
    // Without animations the change is at once.
    if (!server.effects.animations) {
        t.roll_h = t.roll_to;
        t.rolling = false;
        applyRollClip(t, if (t.rolled) t.roll_h else null);
        wakeOutputs();
        return;
    }
    t.rolling = true;
    t.roll_h = t.roll_from;
    wakeOutputs();
}

/// Moves the rolls in progress along; true while any is still going.
fn tickRollups(now: u32) bool {
    var any = false;
    for (server.toplevels.items) |t| {
        if (!t.rolling) continue;
        const f = anim.fraction(.{ .kind = .open, .start_ms = t.roll_start, .duration_ms = @max(120, server.effects.animation_ms) }, now);
        t.roll_h = t.roll_from + (t.roll_to - t.roll_from) * anim.easeOut(f);
        if (f >= 1) {
            t.rolling = false;
            t.roll_h = t.roll_to;
            applyRollClip(t, if (t.rolled) t.roll_h else null);
        } else {
            applyRollClip(t, t.roll_h);
            any = true;
        }
    }
    return any;
}

fn toggleSticky(t: *Toplevel) void {
    t.sticky = !t.sticky;
    if (!t.sticky) t.workspace = server.ws.active;
    if (t.group != 0) for (server.managed.items) |o| {
        if (o != t and o.group == t.group) {
            o.sticky = t.sticky;
            o.workspace = t.workspace;
            showIfVisible(o);
        }
    };
    showIfVisible(t);
    arrange();
}

fn toggleAbove(t: *Toplevel) void {
    t.above = !t.above;
    if (t.above) t.below = false;
    updateStacking();
}

fn toggleBelow(t: *Toplevel) void {
    t.below = !t.below;
    if (t.below) t.above = false;
    updateStacking();
}

fn changeOpacity(t: *Toplevel, delta: f32) void {
    t.opacity = std.math.clamp(t.opacity + delta, 0.2, 1.0);
    applyOpacity(t);
}

/// Minimizes every window of the workspace, or brings back the ones it hid.
fn showDesktop() void {
    var batch: [64]*Toplevel = undefined;
    var n: usize = 0;
    for (server.toplevels.items) |t| {
        if (!t.minimized and onActiveWorkspace(t) and n < batch.len) {
            batch[n] = t;
            n += 1;
        }
    }
    if (n > 0) {
        for (batch[0..n]) |t| t.hidden_by_desktop = true;
        for (batch[0..n]) |t| setMinimized(t, true);
        return;
    }
    for (server.toplevels.items) |t| {
        if (t.hidden_by_desktop and n < batch.len) {
            batch[n] = t;
            n += 1;
        }
    }
    for (batch[0..n]) |t| {
        t.hidden_by_desktop = false;
        setMinimized(t, false);
    }
}

fn focus(t: *Toplevel) void {
    if (server.locked or t.unmanaged()) return;
    if (t.shelved) {
        t.shelved = false;
        showIfVisible(t);
    }
    if (t.group != 0) activateTab(t);
    const seat = server.seat;
    const surface = t.surf() orelse return;
    const previous = seat.*.keyboard_state.focused_surface;
    if (previous == surface) return;
    // A dialog taking or giving up the focus dims or lights the window it belongs to.
    if (server.effects.dim_parent > 0) wakeOutputs();
    if (previous) |prev| {
        for (server.toplevels.items) |other| {
            if (other.surf() == prev) other.activate(false);
        }
    }
    c.wlr_scene_node_raise_to_top(&t.tree.*.node);
    removeFromList(t);
    server.toplevels.append(gpa, t) catch {};
    t.activate(true);
    for (server.toplevels.items) |other| {
        if (other.handle) |h| c.wlr_foreign_toplevel_handle_v1_set_activated(h, other == t);
    }
    // A window that appears or is clicked does not take what is being typed
    // into a launcher or prompt; it gets the keyboard when that closes.
    if (exclusiveLayer() == null) keyboardEnter(surface);
    restackFullscreen();
    updateStacking();
    if (server.inactive_opacity < 1.0 or server.effects.trailfocus or server.effects.opacify) refreshOpacity();
}

const Hit = struct { toplevel: ?*Toplevel, layer: ?*LayerSurface, surface: *c.wlr_surface, sx: f64, sy: f64 };

/// The window and surface under layout position (lx, ly), if any.
fn windowAt(lx: f64, ly: f64) ?Hit {
    var sx: f64 = 0;
    var sy: f64 = 0;
    const node = c.wlr_scene_node_at(&server.scene.*.tree.node, lx, ly, &sx, &sy) orelse return null;
    if (node.*.type != c.WLR_SCENE_NODE_BUFFER) return null;
    const buffer = c.wlr_scene_buffer_from_node(node);
    const scene_surface = c.wlr_scene_surface_try_from_buffer(buffer) orelse return null;
    // Walk up to the tree that stands for a window or a layer surface; its parent says which.
    var tree: ?*c.wlr_scene_tree = node.*.parent;
    while (tree) |t| : (tree = t.node.parent) {
        // The lock screen: the pointer reaches it, nothing else.
        if (server.lock_tree != null and t == server.lock_tree.?) {
            return .{ .toplevel = null, .layer = null, .surface = scene_surface.*.surface, .sx = sx, .sy = sy };
        }
        const data = t.node.data orelse continue;
        const parent = t.node.parent orelse return null;
        // Overlay layer surfaces share a tree with fullscreen windows: which of
        // the two this is, is settled by the list, never by where it hangs.
        for (server.layer_surfaces.items) |ls| if (@intFromPtr(ls) == @intFromPtr(data)) {
            return .{ .toplevel = null, .layer = ls, .surface = scene_surface.*.surface, .sx = sx, .sy = sy };
        };
        if (parent == server.trees[2] or parent == server.fs_tree or parent == server.menu_tree) {
            return .{ .toplevel = @ptrCast(@alignCast(data)), .layer = null, .surface = scene_surface.*.surface, .sx = sx, .sy = sy };
        }
    }
    return null;
}

// ---- layer surfaces: panels, launchers, the desktop background -------------------------------------------

const LayerSurface = struct {
    surface: *c.wlr_layer_surface_v1,
    scene: *c.wlr_scene_layer_surface_v1,
    map: c.wl_listener = std.mem.zeroes(c.wl_listener),
    unmap: c.wl_listener = std.mem.zeroes(c.wl_listener),
    commit: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    new_popup: c.wl_listener = std.mem.zeroes(c.wl_listener),

    fn onMap(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *LayerSurface = @fieldParentPtr("map", listener.?);
        arrangeLayers();
        focusLayer(self);
    }

    fn onUnmap(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *LayerSurface = @fieldParentPtr("unmap", listener.?);
        // A layer surface that held the keyboard gives it to what is next.
        if (server.seat.*.keyboard_state.focused_surface == self.surface.*.surface) {
            c.wlr_seat_keyboard_clear_focus(server.seat);
            refocus();
        }
        arrangeLayers();
    }

    fn onCommit(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *LayerSurface = @fieldParentPtr("commit", listener.?);
        const surface = self.surface;
        // Arranging sends every layer surface a configure, which each answers
        // with a commit. So only a commit that changes the layout may arrange:
        // doing it for each redraw set the compositor and the panel talking
        // without end.
        const changed = surface.*.current.committed;
        if (!surface.*.initial_commit and changed == 0) return;
        if (changed & c.WLR_LAYER_SURFACE_V1_STATE_LAYER != 0) {
            const layer: usize = surface.*.current.layer;
            c.wlr_scene_node_reparent(&self.scene.*.tree.*.node, server.trees[if (layer >= 2) layer + 1 else layer]);
        }
        arrangeLayers();
        if (changed & c.WLR_LAYER_SURFACE_V1_STATE_KEYBOARD_INTERACTIVITY != 0 and surface.*.surface.*.mapped) {
            if (surface.*.current.keyboard_interactive != c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE) {
                focusLayer(self);
            } else if (server.seat.*.keyboard_state.focused_surface == surface.*.surface) {
                c.wlr_seat_keyboard_clear_focus(server.seat);
                refocus();
            }
        }
    }

    fn onNewPopup(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *LayerSurface = @fieldParentPtr("new_popup", listener.?);
        const popup: *c.wlr_xdg_popup = @ptrCast(@alignCast(data));
        addPopup(popup, self.scene.*.tree);
    }

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *LayerSurface = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.map);
        unlisten(&self.unmap);
        unlisten(&self.commit);
        unlisten(&self.destroy);
        unlisten(&self.new_popup);
        for (server.layer_surfaces.items, 0..) |item, i| {
            if (item == self) {
                _ = server.layer_surfaces.orderedRemove(i);
                break;
            }
        }
        gpa.destroy(self);
        arrangeLayers();
    }
};

fn onNewLayerSurface(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const surface: *c.wlr_layer_surface_v1 = @ptrCast(@alignCast(data));
    // A client that names no output gets the primary one.
    if (surface.output == null) {
        surface.output = c.wlr_output_layout_get_center_output(server.output_layout);
        if (surface.output == null) {
            c.wlr_layer_surface_v1_destroy(surface);
            return;
        }
    }
    const layer: usize = surface.pending.layer;
    const parent = server.trees[if (layer >= 2) layer + 1 else layer];
    const scene = c.wlr_scene_layer_surface_v1_create(parent, surface) orelse return;
    const self = gpa.create(LayerSurface) catch return;
    self.* = .{ .surface = surface, .scene = scene };
    // Not in the list, the hit test would take its data for a window's: refuse it.
    server.layer_surfaces.append(gpa, self) catch {
        gpa.destroy(self);
        c.wlr_layer_surface_v1_destroy(surface);
        return;
    };
    scene.*.tree.*.node.data = self;
    listen(&surface.*.surface.*.events.map, &self.map, LayerSurface.onMap);
    listen(&surface.*.surface.*.events.unmap, &self.unmap, LayerSurface.onUnmap);
    listen(&surface.*.surface.*.events.commit, &self.commit, LayerSurface.onCommit);
    listen(&surface.*.events.destroy, &self.destroy, LayerSurface.onDestroy);
    listen(&surface.*.events.new_popup, &self.new_popup, LayerSurface.onNewPopup);
}

/// Gives a layer surface the keyboard when it asks for it (a launcher), unless it asked not to have it.
fn focusLayer(ls: *LayerSurface) void {
    const mode = ls.surface.*.current.keyboard_interactive;
    if (mode == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE) return;
    if (!ls.surface.*.surface.*.mapped) return;
    if (exclusiveLayer()) |holder| if (holder != ls and !wantsExclusive(ls)) return;
    keyboardEnter(ls.surface.*.surface);
}

/// A panel-level or overlay surface that asked to have the keyboard to itself
/// (a launcher, a password prompt).
fn wantsExclusive(ls: *LayerSurface) bool {
    return ls.surface.*.surface.*.mapped and ls.surface.*.current.layer >= c.ZWLR_LAYER_SHELL_V1_LAYER_TOP and
        ls.surface.*.current.keyboard_interactive == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE;
}

/// The newest of those: while it is there, no window takes the keyboard.
fn exclusiveLayer() ?*LayerSurface {
    var i = server.layer_surfaces.items.len;
    while (i > 0) : (i -= 1) {
        if (wantsExclusive(server.layer_surfaces.items[i - 1])) return server.layer_surfaces.items[i - 1];
    }
    return null;
}

/// Lays out every layer surface on the primary output and works out what is left for windows.
fn arrangeLayers() void {
    const primary = c.wlr_output_layout_get_center_output(server.output_layout) orelse return;
    var changed = false;
    // Each screen has its own panels, wallpaper and room left for windows.
    for (server.outputs.items) |o| {
        var full: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, o.output, &full);
        if (full.width <= 0 or full.height <= 0) continue; // switched off
        var usable = full;
        // Surfaces that reserve space first, so the others lay out in what remains.
        var pass: u8 = 0;
        while (pass < 2) : (pass += 1) {
            var layer: i32 = 3;
            while (layer >= 0) : (layer -= 1) {
                for (server.layer_surfaces.items) |ls| {
                    // wlroots asserts on configuring one before its first commit.
                    if (!ls.surface.*.initialized) continue;
                    if (ls.surface.*.output != o.output) continue;
                    if (ls.surface.*.current.layer != layer) continue;
                    const exclusive = ls.surface.*.current.exclusive_zone > 0;
                    if ((pass == 0) != exclusive) continue;
                    c.wlr_scene_layer_surface_v1_configure(ls.scene, &full, &usable);
                }
            }
        }
        const area = layout.Rect{ .x = usable.x, .y = usable.y, .w = usable.width, .h = usable.height };
        if (o.usable == null or !std.meta.eql(o.usable.?, area)) changed = true;
        o.usable = area;
        if (o.output == primary) server.usable = area;
    }
    if (!changed) return;
    for (server.managed.items) |t| {
        if (t.maximized and !t.fullscreen and t.ready()) place(t, workAreaOf(outputOf(t)));
    }
    arrange();
}

// ---- pointer -------------------------------------------------------------------------------------------------

/// The pointer's picture for a drag: the arrow of the edge or corner being pulled, or the closed hand for a move.
fn grabCursorName(mode: CursorMode, edges: u32) [:0]const u8 {
    if (mode != .resize) return "grabbing";
    const top = edges & c.WLR_EDGE_TOP != 0;
    const bottom = edges & c.WLR_EDGE_BOTTOM != 0;
    const left = edges & c.WLR_EDGE_LEFT != 0;
    const right = edges & c.WLR_EDGE_RIGHT != 0;
    if (top and left) return "nw-resize";
    if (top and right) return "ne-resize";
    if (bottom and left) return "sw-resize";
    if (bottom and right) return "se-resize";
    if (top) return "n-resize";
    if (bottom) return "s-resize";
    if (left) return "w-resize";
    if (right) return "e-resize";
    return "default";
}

fn resetCursorMode() void {
    if (server.grabbed) |t| {
        if (t.wobble) |w| w.held = null;
    }
    if (server.cursor_mode != .passthrough and !server.shake_hidden) {
        // The program under the pointer gives its own picture again when the pointer enters it anew.
        c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");
        c.wlr_seat_pointer_clear_focus(server.seat);
    }
    server.cursor_mode = .passthrough;
    server.grabbed = null;
    // A window dragged to another screen may uncover a fullscreen one, or cover it.
    restackFullscreen();
    hideSnapPreview();
}

fn hideSnapPreview() void {
    server.snap_target = null;
    server.snap_hit = null;
    server.overlay_on = false;
    if (server.snap_preview) |r| c.wlr_scene_node_set_enabled(&r.*.node, false);
    if (server.overlay_tree) |t| c.wlr_scene_node_set_enabled(&t.node, false);
}

fn outputBoxAtCursor() layout.Rect {
    var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
    const out = c.wlr_output_layout_output_at(server.output_layout, server.cursor.*.x, server.cursor.*.y);
    c.wlr_output_layout_get_box(server.output_layout, out, &box);
    return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
}

fn sceneRect(parent: *c.wlr_scene_tree, r: layout.Rect, color: [4]f32) ?*c.wlr_scene_rect {
    const rect = c.wlr_scene_rect_create(parent, r.w, r.h, &color) orelse return null;
    c.wlr_scene_node_set_position(&rect.*.node, r.x, r.y);
    return rect;
}

const zone_idle = [4]f32{ 0.55, 0.57, 0.62, 1 };
const zone_hover = [4]f32{ 0.21, 0.52, 0.89, 1 };

/// The card of layouts at the top of the screen, drawn from scene rectangles (built again when the output changes).
fn showOverlay(box: layout.Rect, hover: ?layout.ZoneIndex) void {
    if (server.overlay_tree != null and !std.meta.eql(server.overlay_box, box)) {
        c.wlr_scene_node_destroy(&server.overlay_tree.?.node);
        server.overlay_tree = null;
        server.overlay_zones = std.mem.zeroes([layout.snap_layouts.len][4]?*c.wlr_scene_rect);
    }
    if (server.overlay_tree == null) {
        const tree = c.wlr_scene_tree_create(server.trees[3]) orelse return;
        const card = layout.overlayCard(box);
        _ = sceneRect(tree, card, .{ 0.09, 0.09, 0.11, 0.95 });
        for (layout.snap_layouts, 0..) |l, i| {
            if (!layout.isShown(i)) continue;
            _ = sceneRect(tree, layout.overlayCell(card, i), .{ 0.16, 0.16, 0.19, 1 });
            for (l, 0..) |_, j| server.overlay_zones[i][j] = sceneRect(tree, layout.overlayZone(card, i, j), zone_idle);
        }
        server.overlay_tree = tree;
        server.overlay_box = box;
    }
    const tree = server.overlay_tree.?;
    c.wlr_scene_node_set_enabled(&tree.node, true);
    c.wlr_scene_node_raise_to_top(&tree.node);
    for (layout.snap_layouts, 0..) |l, i| {
        if (!layout.isShown(i)) continue;
        for (l, 0..) |_, j| {
            const rect = server.overlay_zones[i][j] orelse continue;
            const hot = if (hover) |h| h.i == i and h.j == j else false;
            c.wlr_scene_rect_set_color(rect, if (hot) &zone_hover else &zone_idle);
        }
    }
}

/// While a window is dragged: the layout card when the pointer is at the top of the screen, and the outline of
/// where the window would go if it were let go now (an edge, a corner, or the zone under the pointer).
fn updateSnapPreview() void {
    if (!server.edge_snap) return;
    const box = outputBoxAtCursor();
    const x: i32 = @intFromFloat(server.cursor.*.x);
    const y: i32 = @intFromFloat(server.cursor.*.y);
    const drop = layout.dropTarget(box, x, y, server.overlay_on, server.snap_layouts);
    server.overlay_on = drop.overlay;
    server.snap_hit = if (drop.overlay) layout.overlayZoneAt(box, x, y) else null;
    if (drop.overlay) showOverlay(box, layout.overlayZoneAt(box, x, y)) else if (server.overlay_tree) |t| c.wlr_scene_node_set_enabled(&t.node, false);

    const target = drop.target orelse {
        server.snap_target = null;
        if (server.snap_preview) |r| c.wlr_scene_node_set_enabled(&r.*.node, false);
        return;
    };
    if (server.snap_target != null and std.meta.eql(server.snap_target.?, target)) {
        // The card stays above the outline.
        if (server.overlay_tree) |t| if (drop.overlay) c.wlr_scene_node_raise_to_top(&t.node);
        return;
    }
    server.snap_target = target;
    const area = workAreaOf(outputAt(server.cursor.*.x, server.cursor.*.y));
    const rect = switch (target) {
        .region => |r| layout.regionRect(area, r),
        .maximize => area,
    };
    if (server.snap_preview == null) {
        // Premultiplied: a 30% blue over whatever is below.
        const tint = [4]f32{ 0.063, 0.156, 0.267, 0.30 };
        server.snap_preview = c.wlr_scene_rect_create(server.trees[3], rect.w, rect.h, &tint);
    }
    const preview = server.snap_preview orelse return;
    c.wlr_scene_rect_set_size(preview, rect.w, rect.h);
    c.wlr_scene_node_set_position(&preview.*.node, rect.x, rect.y);
    c.wlr_scene_node_set_enabled(&preview.*.node, true);
    c.wlr_scene_node_raise_to_top(&preview.*.node);
    if (server.overlay_tree) |t| if (drop.overlay) c.wlr_scene_node_raise_to_top(&t.node);
}

/// The button was let go after a drag: a window dropped on a screen edge snaps there.
fn finishMove() void {
    if (server.cursor_mode != .move) return;
    const t = server.grabbed orelse return;
    // Where the drag left it: once, at the end, is enough for an X11 program.
    moveWindow(t, t.tree.*.node.x, t.tree.*.node.y);
    const target = server.snap_target orelse return;
    switch (target) {
        .region => |region| snapTo(t, region),
        .maximize => setMaximized(t, true),
    }
    // Dropped on a zone of the layout card: the other windows are offered for the zones still empty.
    if (server.snap_hit) |hit| {
        const box = server.overlay_box;
        const area = workAreaOf(outputAt(server.cursor.*.x, server.cursor.*.y));
        var buf: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "dkde-snap --assist {d},{d},{d},{d},{d},{d}", .{ hit.i, hit.j, area.x - box.x, area.y - box.y, area.w, area.h }) catch return;
        runCommand(line);
    }
}

/// Takes a maximized window back to its earlier size, moved under the pointer if it would not be there, and
/// returns where it was put (the program has not taken the new size yet).
fn unmaximizeUnderPointer(t: *Toplevel) layout.Rect {
    var r = t.before orelse geometryOf(t);
    const cx = std.math.lossyCast(i32, server.cursor.*.x);
    const cy = std.math.lossyCast(i32, server.cursor.*.y);
    if (cx < r.x or cx >= r.x + r.w or cy < r.y or cy >= r.y + r.h) {
        r.x = cx - @divTrunc(r.w, 2);
        r.y = cy - @divTrunc(r.h, 2);
    }
    setMaximized(t, false);
    place(t, r);
    return r;
}

/// The window a button is held down on (compared only, never used through): see `beginGrab`.
var pressed_on: ?*Toplevel = null;
/// A button is held down on some surface (a window, a panel, a launcher or a popup), which keeps the pointer.
var button_held = false;

fn beginGrab(t: *Toplevel, mode: CursorMode, edges: u32) void {
    // An unmapped window is in none of the lists that forget a grab on it.
    if (!t.listed) return;
    // Only the window that has the pointer may start a grab: the one under it, or the one the button was
    // pressed on. A pointer thrown out of the window in one movement has left it by the time the client
    // asks to be moved, and the drag still belongs to that window.
    const focused = server.seat.*.pointer_state.focused_surface;
    const has_pointer = focused != null and t.surf() != null and t.surf().? == c.wlr_surface_get_root_surface(focused);
    if (!has_pointer and pressed_on != t) return;
    // A fullscreen window has nowhere to go. A maximized one is let out first, under the pointer.
    if (t.fullscreen) return;
    var size = t.contentSize();
    if (t.maximized) {
        const r = unmaximizeUnderPointer(t);
        size = .{ .w = r.w, .h = r.h };
    }
    server.grabbed = t;
    server.cursor_mode = mode;
    // While it is dragged the pointer shows what is being done (the program that had the pointer is not asked).
    if (!server.shake_hidden) c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, grabCursorName(mode, edges));
    const cursor = server.cursor;
    if (mode == .move) {
        server.grab_x = cursor.*.x - @as(f64, @floatFromInt(t.tree.*.node.x));
        server.grab_y = cursor.*.y - @as(f64, @floatFromInt(t.tree.*.node.y));
        if (server.effects.wobbly and server.gfx != null) {
            var g = geometryOf(t);
            g.w = size.w;
            g.h = size.h;
            if (t.wobble == null) {
                if (gpa.create(wobble_mod.Wobble)) |w| {
                    const r = rectF(g);
                    w.* = wobble_mod.Wobble.init(r[0], r[1], r[2], r[3]);
                    w.params = wobble_mod.paramsFor(server.effects.wobble_stiffness, server.effects.wobble_friction);
                    t.wobble = w;
                } else |_| {}
            }
            if (t.wobble) |w| w.held = .{
                @floatCast(std.math.clamp(server.grab_x / @as(f64, @floatFromInt(@max(g.w, 1))), 0, 1)),
                @floatCast(std.math.clamp(server.grab_y / @as(f64, @floatFromInt(@max(g.h, 1))), 0, 1)),
            };
        }
    } else {
        const geo = size;
        const border_x = @as(f64, @floatFromInt(t.tree.*.node.x)) + (if (edges & c.WLR_EDGE_RIGHT != 0) @as(f64, @floatFromInt(geo.w)) else 0);
        const border_y = @as(f64, @floatFromInt(t.tree.*.node.y)) + (if (edges & c.WLR_EDGE_BOTTOM != 0) @as(f64, @floatFromInt(geo.h)) else 0);
        server.grab_x = cursor.*.x - border_x;
        server.grab_y = cursor.*.y - border_y;
        server.grab_box = .{ .x = 0, .y = 0, .width = geo.w, .height = geo.h };
        server.grab_box.x = t.tree.*.node.x;
        server.grab_box.y = t.tree.*.node.y;
        server.resize_edges = edges;
    }
    // The drag starts on the first motion after the press. A pointer thrown at the top of the screen in
    // one movement has already arrived by then and no motion follows, so the edge is checked now: let go,
    // and the window maximizes (or snaps) as it does when the pointer is moved in small steps.
    if (mode == .move) updateSnapPreview();
}

// ---- pointer constraints, relative motion and activation (games, launchers) --------------------------------------
//
// A game that grabs the mouse (mouse-look) asks for a lock or a confinement of the pointer to its window and
// reads relative motion; Proton and SDL ask the same through Xwayland. Without these the camera does not move.

var relative_pointer: ?*c.wlr_relative_pointer_manager_v1 = null;
var pointer_constraints: ?*c.wlr_pointer_constraints_v1 = null;
var new_constraint_listener: c.wl_listener = std.mem.zeroes(c.wl_listener);
var activation_listener: c.wl_listener = std.mem.zeroes(c.wl_listener);
/// The constraint in force: its surface has the pointer.
var constraint_active: ?*c.wlr_pointer_constraint_v1 = null;
/// Where the surface under the pointer has its origin in layout coordinates (cursor minus the surface position).
var focus_origin: [2]f64 = .{ 0, 0 };

const Constraint = struct {
    constraint: *c.wlr_pointer_constraint_v1,
    destroy: c.wl_listener = undefined,

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Constraint = @fieldParentPtr("destroy", listener.?);
        // The client let go (or went): the pointer goes where it said it would be, if it said.
        if (constraint_active == self.constraint) {
            releaseHint(self.constraint);
            constraint_active = null;
        }
        unlisten(&self.destroy);
        gpa.destroy(self);
    }
};

fn onNewConstraint(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const constraint: *c.wlr_pointer_constraint_v1 = @ptrCast(@alignCast(data));
    const tracker = gpa.create(Constraint) catch return;
    tracker.* = .{ .constraint = constraint };
    listen(&constraint.events.destroy, &tracker.destroy, Constraint.onDestroy);
    // Already has the pointer: in force at once; otherwise when the pointer enters it.
    const focused = server.seat.*.pointer_state.focused_surface;
    if (focused != null and focused.? == constraint.surface) setConstraint(constraint);
}

/// After a lock ends, put the pointer where the client's cursor hint says (it draws its own cursor while locked).
fn releaseHint(constraint: *c.wlr_pointer_constraint_v1) void {
    if (constraint.type != c.WLR_POINTER_CONSTRAINT_V1_LOCKED or !constraint.current.cursor_hint.enabled) return;
    _ = c.wlr_cursor_warp(server.cursor, null, focus_origin[0] + constraint.current.cursor_hint.x, focus_origin[1] + constraint.current.cursor_hint.y);
}

/// A pointer constraint may hold only for a window that has the keyboard and can be seen: otherwise a program
/// the user never switched to could trap the pointer, and a lock would outlive a workspace switch or a minimize.
fn constraintMayHold(has_keyboard: bool, window_visible: bool) bool {
    return has_keyboard and window_visible;
}

test "a pointer constraint needs the keyboard and a visible window" {
    try std.testing.expect(constraintMayHold(true, true));
    try std.testing.expect(!constraintMayHold(false, true));
    try std.testing.expect(!constraintMayHold(true, false));
}

fn constraintAllowed(constraint: *c.wlr_pointer_constraint_v1) bool {
    const root = c.wlr_surface_get_root_surface(constraint.surface);
    const kb = server.seat.*.keyboard_state.focused_surface;
    const has_keyboard = kb != null and c.wlr_surface_get_root_surface(kb) == root;
    var visible = true;
    for (server.toplevels.items) |t| {
        if (t.surf() == @as(?*c.wlr_surface, root)) {
            visible = !t.minimized and onActiveWorkspace(t);
            break;
        }
    }
    return constraintMayHold(has_keyboard, visible);
}

/// Makes `next` the constraint in force (null: none), telling the client whose pointer is freed or held.
fn setConstraint(requested: ?*c.wlr_pointer_constraint_v1) void {
    const next = if (requested) |r| (if (constraintAllowed(r)) r else null) else null;
    if (constraint_active == next) return;
    if (constraint_active) |old| {
        // A oneshot constraint is destroyed and freed inside send_deactivated: the hint is read before, and
        // `old` is not the one in force while our destroy listener runs, so the pointer is warped once.
        constraint_active = null;
        releaseHint(old);
        c.wlr_pointer_constraint_v1_send_deactivated(old);
    }
    constraint_active = next;
    if (next) |n| c.wlr_pointer_constraint_v1_send_activated(n);
}

/// The surface that has the pointer is the one a constraint (if it asked for one) applies to.
fn syncConstraint(surface: ?*c.wlr_surface) void {
    const manager = pointer_constraints orelse return;
    const found = if (surface) |sf| c.wlr_pointer_constraints_v1_constraint_for_surface(manager, sf, server.seat) else null;
    setConstraint(found);
}

/// Applies the constraint in force to a motion by (dx, dy). Returns true when the pointer must stay where
/// it is (locked); a confinement shortens the motion to what stays inside its region.
fn constrainMotion(dx: *f64, dy: *f64) bool {
    const constraint = constraint_active orelse return false;
    if (server.cursor_mode != .passthrough or server.locked) return false;
    // The window lost the keyboard, was minimized or left the workspace: the pointer is free again.
    if (!constraintAllowed(constraint)) {
        setConstraint(null);
        return false;
    }
    const focused = server.seat.*.pointer_state.focused_surface;
    if (focused == null or focused.? != constraint.surface) return false;
    if (constraint.type == c.WLR_POINTER_CONSTRAINT_V1_LOCKED) return true;
    const sx = server.cursor.*.x - focus_origin[0];
    const sy = server.cursor.*.y - focus_origin[1];
    var cx: f64 = sx;
    var cy: f64 = sy;
    if (c.wlr_region_confine(&constraint.region, sx, sy, sx + dx.*, sy + dy.*, &cx, &cy)) {
        dx.* = cx - sx;
        dy.* = cy - sy;
    }
    return false;
}

/// A program asks to be brought forward (a launcher after a click, a notification, a second start of an app):
/// only with a token that came from input (it names a seat), so a program cannot raise itself unasked.
fn onActivationRequest(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_xdg_activation_v1_request_activate_event = @ptrCast(@alignCast(data));
    const token = event.token;
    if (server.locked or token.*.seat == null or token.*.surface == null) return;
    // The serial must be one the token's maker really received from input: wlroots only stores it.
    const maker = c.wl_resource_get_client(token.*.surface.*.resource);
    const seat_client = c.wlr_seat_client_for_wl_client(token.*.seat, maker) orelse return;
    if (!c.wlr_seat_client_validate_event_serial(seat_client, token.*.serial)) return;
    const root = c.wlr_surface_get_root_surface(event.surface);
    for (server.toplevels.items) |t| {
        if (t.surf() == @as(?*c.wlr_surface, root)) {
            bringForward(t);
            return;
        }
    }
}

// ---- shake to find the pointer ----------------------------------------------------------------------------------

/// The pointer's picture as a buffer the scene can draw at any size.
const CursorBuf = struct {
    base: c.wlr_buffer,
    pixels: []u8,
    stride: usize,
    hot_x: f32,
    hot_y: f32,
};

fn cursorBufDestroy(buffer: [*c]c.wlr_buffer) callconv(.c) void {
    const self: *CursorBuf = @fieldParentPtr("base", @as(*c.wlr_buffer, @ptrCast(buffer)));
    c.wlr_buffer_finish(&self.base);
    gpa.free(self.pixels);
    gpa.destroy(self);
}

fn cursorBufBegin(buffer: [*c]c.wlr_buffer, _: u32, data: [*c]?*anyopaque, format: [*c]u32, stride: [*c]usize) callconv(.c) bool {
    const self: *CursorBuf = @fieldParentPtr("base", @as(*c.wlr_buffer, @ptrCast(buffer)));
    data.* = self.pixels.ptr;
    format.* = 0x34325241; // DRM_FORMAT_ARGB8888 ('AR24')
    stride.* = self.stride;
    return true;
}

fn cursorBufEnd(_: [*c]c.wlr_buffer) callconv(.c) void {}

const cursor_buf_impl: c.wlr_buffer_impl = .{
    .destroy = cursorBufDestroy,
    .get_dmabuf = null,
    .get_shm = null,
    .begin_data_ptr_access = cursorBufBegin,
    .end_data_ptr_access = cursorBufEnd,
};

/// How many times the theme is loaded larger for the enlarged pointer (it is then drawn at up to the biggest size).
const shake_theme_scale = 4;

fn shakeImage() ?*CursorBuf {
    if (server.shake_img) |b| return b;
    const xc = c.wlr_xcursor_manager_get_xcursor(server.cursor_mgr, "default", shake_theme_scale) orelse return null;
    if (xc.*.image_count == 0) return null;
    const img = xc.*.images[0];
    const w: usize = img.*.width;
    const h: usize = img.*.height;
    if (w == 0 or h == 0) return null;
    const buf = gpa.create(CursorBuf) catch return null;
    const pixels = gpa.dupe(u8, img.*.buffer[0 .. w * h * 4]) catch {
        gpa.destroy(buf);
        return null;
    };
    buf.* = .{ .base = undefined, .pixels = pixels, .stride = w * 4, .hot_x = @floatFromInt(img.*.hotspot_x), .hot_y = @floatFromInt(img.*.hotspot_y) };
    c.wlr_buffer_init(&buf.base, &cursor_buf_impl, @intCast(w), @intCast(h));
    server.shake_img = buf;
    return buf;
}

fn neverAcceptsInput(_: [*c]c.wlr_scene_buffer, _: [*c]f64, _: [*c]f64) callconv(.c) bool {
    return false;
}

fn shakeTick(_: ?*anyopaque) callconv(.c) c_int {
    shakeUpdate(currentMs());
    return 0;
}

/// Draws the pointer at the size the shaking has made it; puts the real one back when it is down to its own.
fn shakeUpdate(now: u32) void {
    if (!input_settings.shake_to_find) return;
    const s = server.shake.step(now);
    if (s <= 1) {
        if (server.shake_hidden) shakeEnd();
        return;
    }
    const img = shakeImage() orelse return;
    if (server.shake_node == null) {
        const node = c.wlr_scene_buffer_create(&server.scene.*.tree, &img.base) orelse return;
        // The enlarged picture is only a picture: clicks go to what is under it.
        node.*.point_accepts_input = neverAcceptsInput;
        server.shake_node = node;
    }
    const node = server.shake_node.?;
    const k = s / shake_theme_scale;
    const w: f32 = @as(f32, @floatFromInt(img.base.width)) * k;
    const h: f32 = @as(f32, @floatFromInt(img.base.height)) * k;
    c.wlr_scene_buffer_set_dest_size(node, @intFromFloat(@max(w, 1)), @intFromFloat(@max(h, 1)));
    c.wlr_scene_node_set_position(&node.*.node, @intFromFloat(server.cursor.*.x - img.hot_x * k), @intFromFloat(server.cursor.*.y - img.hot_y * k));
    c.wlr_scene_node_set_enabled(&node.*.node, true);
    c.wlr_scene_node_raise_to_top(&node.*.node);
    if (!server.shake_hidden) {
        server.shake_hidden = true;
        c.wlr_cursor_unset_image(server.cursor);
    }
    // Back again in a moment, to shrink it as time passes.
    if (server.shake_timer == null) server.shake_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(server.display), shakeTick, null);
    if (server.shake_timer) |tm| _ = c.wl_event_source_timer_update(tm, 16);
}

fn shakeEnd() void {
    server.shake_hidden = false;
    if (server.shake_node) |n| c.wlr_scene_node_set_enabled(&n.*.node, false);
    c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");
    // The program under the pointer gives its own picture again when the pointer enters it anew.
    c.wlr_seat_pointer_clear_focus(server.seat);
}

/// The action for a hot corner, if one is set.
fn cornerAction(corner: corners_mod.Corner) ?keys.Action {
    for (server.corner_actions) |e| {
        if (std.mem.eql(u8, e.key, corner.key())) return keys.parseAction(e.action);
    }
    return null;
}

fn cornerTick(_: ?*anyopaque) callconv(.c) c_int {
    cornerCheck();
    return 0;
}

/// Runs the action of the corner the pointer has waited in, and asks to be called again while it is still waiting.
fn cornerCheck() void {
    if (server.corner_actions.len == 0 or server.locked) return;
    const now = currentMs();
    if (server.corner_track.due(now, server.corner_delay_ms)) |corner| {
        if (cornerAction(corner)) |action| perform(action);
    }
}

/// The pointer moved: is it in a corner, and for how long?
fn cornerMotion() void {
    if (server.corner_actions.len == 0) return;
    const cursor = server.cursor;
    var found: ?corners_mod.Corner = null;
    if (c.wlr_output_layout_output_at(server.output_layout, cursor.*.x, cursor.*.y)) |out| {
        var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
        c.wlr_output_layout_get_box(server.output_layout, out, &box);
        found = corners_mod.at(cursor.*.x, cursor.*.y, @floatFromInt(box.x), @floatFromInt(box.y), @floatFromInt(box.width), @floatFromInt(box.height));
        // A corner that touches another screen is not the edge of the desktop.
        if (found != null and c.wlr_output_layout_output_at(server.output_layout, cursor.*.x + (if (found.? == .top_right or found.? == .bottom_right) @as(f64, 4) else -4), cursor.*.y) != null) found = null;
    }
    const now = currentMs();
    server.corner_track.enter(now, found);
    if (found == null) return;
    if (server.corner_delay_ms == 0) return cornerCheck();
    if (server.corner_timer == null) server.corner_timer = c.wl_event_loop_add_timer(c.wl_display_get_event_loop(server.display), cornerTick, null);
    if (server.corner_timer) |tm| _ = c.wl_event_source_timer_update(tm, @intCast(server.corner_delay_ms + 5));
}

fn processCursorMotion(time: u32) void {
    const cursor = server.cursor;
    moveDragIcon();
    cornerMotion();
    if (input_settings.shake_to_find and !server.locked) {
        server.shake.max_scale = @floatFromInt(input_settings.shake_size);
        const now = currentMs();
        server.shake.motion(now, @floatCast(cursor.*.x), @floatCast(cursor.*.y));
        shakeUpdate(now);
    }
    if (server.zoom_now > 1.001) wakeOutputs();
    if (server.overview != null and !server.locked) {
        overviewMotion();
        return;
    }
    if (server.gesture_on) {
        server.gesture_pts.append(gpa, .{ @floatCast(cursor.*.x), @floatCast(cursor.*.y) }) catch {};
        wakeOutputs();
        return;
    }
    if (server.paint_on and !server.locked) {
        c.wlr_cursor_set_xcursor(cursor, server.cursor_mgr, "crosshair");
        if (server.paint_down) paintPoint();
        wakeOutputs();
        return;
    }
    if (server.gfx != null and (server.effects.pointer_trail != .none)) {
        if (server.sparks == null) server.sparks = sparks_mod.Sparks.init(@as(u64, currentMs()) | 1);
        const tx = cursor.*.x - server.trail_last[0];
        const ty = cursor.*.y - server.trail_last[1];
        // The first motion, or a jump from somewhere else, leaves no line across the screen.
        if (@abs(tx) < 400 and @abs(ty) < 400) server.sparks.?.trail(server.effects.pointer_trail, @floatCast(cursor.*.x), @floatCast(cursor.*.y), @floatCast(tx), @floatCast(ty));
        server.trail_last = .{ cursor.*.x, cursor.*.y };
        wakeOutputs();
    }
    if (server.effects.water and server.gfx != null) {
        const dx = cursor.*.x - server.ripple_last[0];
        const dy = cursor.*.y - server.ripple_last[1];
        if (dx * dx + dy * dy > 30 * 30) {
            server.ripple_last = .{ cursor.*.x, cursor.*.y };
            addRipple(currentMs());
            wakeOutputs();
        }
    }
    switch (server.cursor_mode) {
        .move => {
            if (server.grabbed) |t| {
                var nx: i32 = @intFromFloat(cursor.*.x - server.grab_x);
                var ny: i32 = @intFromFloat(cursor.*.y - server.grab_y);
                if (server.snap_windows) {
                    var others: [64]layout.Rect = undefined;
                    const n = otherWindows(t, &others);
                    const size = t.contentSize();
                    const meet = place_mod.magnet(.{ .x = nx, .y = ny, .w = size.w, .h = size.h }, workArea(), others[0..n], 14);
                    nx = meet.x;
                    ny = meet.y;
                }
                c.wlr_scene_node_set_position(&t.tree.*.node, nx, ny);
                updateSnapPreview();
            }
            return;
        },
        .resize => {
            if (server.grabbed) |t| {
                const border_x: i32 = @intFromFloat(cursor.*.x - server.grab_x);
                const border_y: i32 = @intFromFloat(cursor.*.y - server.grab_y);
                var new_left = server.grab_box.x;
                var new_right = server.grab_box.x + server.grab_box.width;
                var new_top = server.grab_box.y;
                var new_bottom = server.grab_box.y + server.grab_box.height;
                if (server.resize_edges & c.WLR_EDGE_TOP != 0) {
                    new_top = border_y;
                    if (new_top >= new_bottom) new_top = new_bottom - 1;
                } else if (server.resize_edges & c.WLR_EDGE_BOTTOM != 0) {
                    new_bottom = border_y;
                    if (new_bottom <= new_top) new_bottom = new_top + 1;
                }
                if (server.resize_edges & c.WLR_EDGE_LEFT != 0) {
                    new_left = border_x;
                    if (new_left >= new_right) new_left = new_right - 1;
                } else if (server.resize_edges & c.WLR_EDGE_RIGHT != 0) {
                    new_right = border_x;
                    if (new_right <= new_left) new_right = new_left + 1;
                }
                c.wlr_scene_node_set_position(&t.tree.*.node, new_left, new_top);
                if (t.xdg) |x| _ = c.wlr_xdg_toplevel_set_size(x, new_right - new_left, new_bottom - new_top);
                if (t.xs) |x| c.wlr_xwayland_surface_configure(x, @intCast(new_left), @intCast(new_top), @intCast(@max(new_right - new_left, 1)), @intCast(@max(new_bottom - new_top, 1)));
            }
            return;
        },
        .passthrough => {},
    }

    // A button held on a window keeps the pointer with that window until it is let go (the implicit grab):
    // a drag that leaves the window, a title bar thrown at the top of the screen in one movement, goes on
    // reaching it, with positions outside its edges. Without this it is told the pointer left and drops the drag.
    if (button_held and server.seat.*.pointer_state.focused_surface != null) {
        c.wlr_seat_pointer_notify_motion(server.seat, time, cursor.*.x - focus_origin[0], cursor.*.y - focus_origin[1]);
        return;
    }
    if (server.effects.opacify) updateOpacify(if (windowAt(cursor.*.x, cursor.*.y)) |h| h.toplevel else null);
    if (windowAt(cursor.*.x, cursor.*.y)) |hit| {
        focus_origin = .{ cursor.*.x - hit.sx, cursor.*.y - hit.sy };
        c.wlr_seat_pointer_notify_enter(server.seat, hit.surface, hit.sx, hit.sy);
        syncConstraint(hit.surface);
        c.wlr_seat_pointer_notify_motion(server.seat, time, hit.sx, hit.sy);
    } else {
        c.wlr_cursor_set_xcursor(cursor, server.cursor_mgr, "default");
        c.wlr_seat_pointer_clear_focus(server.seat);
        syncConstraint(null);
    }
}

fn onCursorMotion(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_pointer_motion_event = @ptrCast(@alignCast(data));
    if (heldBack(event.pointer)) return;
    // Relative motion goes to the program that asked for it, locked or not.
    if (relative_pointer) |rp| c.wlr_relative_pointer_manager_v1_send_relative_motion(rp, server.seat, @as(u64, event.time_msec) * 1000, event.delta_x, event.delta_y, event.unaccel_dx, event.unaccel_dy);
    var dx = event.delta_x;
    var dy = event.delta_y;
    if (constrainMotion(&dx, &dy)) return;
    c.wlr_cursor_move(server.cursor, &event.pointer.*.base, dx, dy);
    processCursorMotion(event.time_msec);
}

fn onCursorMotionAbsolute(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_pointer_motion_absolute_event = @ptrCast(@alignCast(data));
    if (heldBack(event.pointer)) return;
    // A locked pointer does not follow a device that reports positions (a tablet, a virtual machine's pointer).
    var none: f64 = 0;
    if (constraint_active != null and constrainMotion(&none, &none)) return;
    c.wlr_cursor_warp_absolute(server.cursor, &event.pointer.*.base, event.x, event.y);
    processCursorMotion(event.time_msec);
}

/// Is Alt down on any keyboard? (A machine can have several; the seat tracks only the last one used.)
fn altHeld() bool {
    for (server.keyboards.items) |k| {
        if (c.wlr_keyboard_get_modifiers(k.keyboard) & c.WLR_MODIFIER_ALT != 0) return true;
    }
    return false;
}

fn onCursorButton(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_pointer_button_event = @ptrCast(@alignCast(data));
    noteActivity();
    if (heldBack(event.pointer)) return;
    pointerButton(event);
}

/// A button of the pointer, or a pen standing in for one.
fn pointerButton(event: *const c.wlr_pointer_button_event) void {
    if (server.locked) {
        // Only the lock screen is told of the click. It also gives the clicked lock surface the keyboard.
        if (event.state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
            if (windowAt(server.cursor.*.x, server.cursor.*.y)) |hit| keyboardEnter(c.wlr_surface_get_root_surface(hit.surface));
        }
        _ = c.wlr_seat_pointer_notify_button(server.seat, event.time_msec, event.button, event.state);
        // A button let go while locked ends the drag it began before.
        if (event.state == c.WL_POINTER_BUTTON_STATE_RELEASED) {
            pressed_on = null;
            button_held = false;
        }
        return;
    }
    if (server.overview != null) {
        _ = overviewButton(event.state == c.WL_POINTER_BUTTON_STATE_PRESSED);
        return;
    }
    if (server.effects.gestures and event.button == 0x111) {
        if (event.state == c.WL_POINTER_BUTTON_STATE_PRESSED and superHeld() and server.gesture_pts.items.len == 0) {
            server.gesture_on = true;
            server.gesture_pts.append(gpa, .{ @floatCast(server.cursor.*.x), @floatCast(server.cursor.*.y) }) catch {};
            c.wlr_seat_pointer_clear_focus(server.seat);
            return;
        }
        if (event.state == c.WL_POINTER_BUTTON_STATE_RELEASED and server.gesture_on) {
            finishGesture();
            return;
        }
    }
    if (server.effects.shelf and event.state == c.WL_POINTER_BUTTON_STATE_PRESSED) {
        if (shelfAt(server.cursor.*.x, server.cursor.*.y)) |t| {
            toggleShelf(t);
            return;
        }
    }
    if (server.paint_on) {
        server.paint_down = event.state == c.WL_POINTER_BUTTON_STATE_PRESSED;
        if (server.paint_down) paintPoint();
        wakeOutputs();
        return;
    }
    if (event.state == c.WL_POINTER_BUTTON_STATE_PRESSED and server.gfx != null and server.effects.click_effect != .none) {
        if (server.sparks == null) server.sparks = sparks_mod.Sparks.init(@as(u64, currentMs()) | 1);
        server.sparks.?.burst(server.effects.click_effect, @floatCast(server.cursor.*.x), @floatCast(server.cursor.*.y));
        wakeOutputs();
    }
    c._wlr_log(c.WLR_DEBUG, "button %u state %d alt=%d keyboards=%d", event.button, @as(c_int, @intCast(event.state)), @as(c_int, @intFromBool(altHeld())), @as(c_int, @intCast(server.keyboards.items.len)));
    // Alt + left button drags the window under the pointer, Alt + right button resizes it from the nearest corner;
    // the client never sees these clicks.
    if (kiosk == null and event.state == c.WL_POINTER_BUTTON_STATE_PRESSED and altHeld()) {
        const BTN_LEFT = 0x110;
        const BTN_RIGHT = 0x111;
        if (windowAt(server.cursor.*.x, server.cursor.*.y)) |hit| {
            if (hit.toplevel) |t| {
                // A fullscreen window has nowhere else to go: the click is the program's.
                if ((event.button == BTN_LEFT or event.button == BTN_RIGHT) and !t.fullscreen) {
                    focus(t);
                    // Moving or resizing a tiled window takes it out of the tiling.
                    if (server.policy == .tiling and !t.floating) {
                        t.floating = true;
                        restore(t);
                        arrange();
                    }
                    if (event.button == BTN_LEFT) {
                        beginGrab(t, .move, 0);
                    } else {
                        const box = geometryOf(t);
                        const mid_x = @as(f64, @floatFromInt(box.x)) + @as(f64, @floatFromInt(box.w)) / 2;
                        const mid_y = @as(f64, @floatFromInt(box.y)) + @as(f64, @floatFromInt(box.h)) / 2;
                        var edges: u32 = if (server.cursor.*.x < mid_x) c.WLR_EDGE_LEFT else c.WLR_EDGE_RIGHT;
                        edges |= if (server.cursor.*.y < mid_y) c.WLR_EDGE_TOP else c.WLR_EDGE_BOTTOM;
                        beginGrab(t, .resize, edges);
                    }
                    if (server.cursor_mode != .passthrough) return;
                }
            }
        }
    }
    _ = c.wlr_seat_pointer_notify_button(server.seat, event.time_msec, event.button, event.state);
    if (event.state == c.WL_POINTER_BUTTON_STATE_RELEASED) {
        pressed_on = null;
        button_held = false;
        finishMove();
        resetCursorMode();
    } else if (windowAt(server.cursor.*.x, server.cursor.*.y)) |hit| {
        pressed_on = hit.toplevel;
        button_held = true;
        if (hit.toplevel) |t| focus(t);
        if (hit.layer) |ls| focusLayer(ls);
    }
}

fn onCursorAxis(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    if (server.overview != null or server.paint_on) return;
    const event: *c.wlr_pointer_axis_event = @ptrCast(@alignCast(data));
    if (heldBack(event.pointer)) return;
    c.wlr_seat_pointer_notify_axis(server.seat, event.time_msec, event.orientation, event.delta, event.delta_discrete, event.source, event.relative_direction);
}

fn onCursorFrame(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    c.wlr_seat_pointer_notify_frame(server.seat);
}

// ---- drawing tablets ------------------------------------------------------------------------
//
// A program that understands pens (wp-tablet-v2) gets pressure and tilt from them. Over anything
// else, and over our own screens (lock, Scale, painting), the pen is a mouse.

var tablet_manager: ?*c.wlr_tablet_manager_v2 = null;
var pen_axis: c.wl_listener = std.mem.zeroes(c.wl_listener);
var pen_proximity: c.wl_listener = std.mem.zeroes(c.wl_listener);
var pen_tip: c.wl_listener = std.mem.zeroes(c.wl_listener);
var pen_button: c.wl_listener = std.mem.zeroes(c.wl_listener);
/// The tip is down and is being treated as the left button.
var pen_as_mouse = false;
/// Where the surface under a pen that is down begins.
var pen_origin: [2]f64 = .{ 0, 0 };

fn addTablet(device: *c.wlr_input_device) void {
    const tablet = c.wlr_tablet_from_input_device(device);
    tablet.*.data = c.wlr_tablet_create(tablet_manager.?, server.seat, device);
}

// ---- touch screens ----------------------------------------------------------------------------------------------
//
// A touch goes to the program under the finger, as the pointer does: the window it lands on is focused and
// raised, and the later movement and the lift go to that same surface wherever the finger goes. The
// compositor's own gestures (moving a window by its edge, the overview, the shelf) stay with the pointer.

var touch_devices: usize = 0;

/// A touch screen, kept so that its removal is noticed. The listener must come off the device's signal before
/// wlroots finishes the device, or it aborts the compositor (unplugging, suspend, switching consoles, exit).
const TouchDevice = struct {
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *TouchDevice = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.destroy);
        gpa.destroy(self);
        touch_devices -= 1;
        updateCapabilities();
    }
};

fn addTouch(device: *c.wlr_input_device) void {
    const t = gpa.create(TouchDevice) catch return;
    t.* = .{};
    touch_devices += 1;
    listen(&device.events.destroy, &t.destroy, TouchDevice.onDestroy);
}

/// Tells programs what kinds of input there are.
fn updateCapabilities() void {
    var caps: u32 = c.WL_SEAT_CAPABILITY_POINTER;
    if (server.keyboards.items.len > 0) caps |= c.WL_SEAT_CAPABILITY_KEYBOARD;
    if (touch_devices > 0) caps |= c.WL_SEAT_CAPABILITY_TOUCH;
    c.wlr_seat_set_capabilities(server.seat, caps);
}

/// Where a finger that went down at (lx, ly) on a surface has its origin, so that movement is reported in the
/// surface's own coordinates for as long as the finger is down.
const touch_slots = 10;
var touch_ids: [touch_slots]i32 = @splat(-1);
var touch_origin: [touch_slots][2]f64 = @splat(.{ 0, 0 });

fn touchSlot(id: i32) ?usize {
    for (touch_ids, 0..) |t, i| if (t == id) return i;
    return null;
}

fn onTouchDown(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_touch_down_event = @ptrCast(@alignCast(data));
    var lx: f64 = 0;
    var ly: f64 = 0;
    c.wlr_cursor_absolute_to_layout_coords(server.cursor, &event.touch.*.base, event.x, event.y, &lx, &ly);
    if (server.overview != null and !server.locked) return;
    const hit = windowAt(lx, ly) orelse return;
    const slot = touchSlot(-1) orelse return;
    if (!server.locked) {
        if (hit.toplevel) |t| if (!t.fullscreen) focus(t);
        if (hit.layer) |ls| focusLayer(ls);
    }
    touch_ids[slot] = event.touch_id;
    touch_origin[slot] = .{ lx - hit.sx, ly - hit.sy };
    _ = c.wlr_seat_touch_notify_down(server.seat, hit.surface, event.time_msec, event.touch_id, hit.sx, hit.sy);
}

fn onTouchMotion(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_touch_motion_event = @ptrCast(@alignCast(data));
    const slot = touchSlot(event.touch_id) orelse return;
    var lx: f64 = 0;
    var ly: f64 = 0;
    c.wlr_cursor_absolute_to_layout_coords(server.cursor, &event.touch.*.base, event.x, event.y, &lx, &ly);
    c.wlr_seat_touch_notify_motion(server.seat, event.time_msec, event.touch_id, lx - touch_origin[slot][0], ly - touch_origin[slot][1]);
}

fn onTouchUp(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_touch_up_event = @ptrCast(@alignCast(data));
    const slot = touchSlot(event.touch_id) orelse return;
    touch_ids[slot] = -1;
    _ = c.wlr_seat_touch_notify_up(server.seat, event.time_msec, event.touch_id);
}

fn onTouchCancel(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    // The device gave up on what is down (a palm, a gesture of its own): every finger is let go.
    var told: ?*c.wlr_seat_client = null;
    for (touch_ids) |id| {
        if (id < 0) continue;
        const point = c.wlr_seat_touch_get_point(server.seat, id) orelse continue;
        // One cancel per program: it ends all of its fingers.
        if (point.*.client != told) {
            told = point.*.client;
            c.wlr_seat_touch_notify_cancel(server.seat, point.*.client);
        }
    }
    touch_ids = @splat(-1);
}

fn onTouchFrame(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    c.wlr_seat_touch_notify_frame(server.seat);
}

var touch_down_l: c.wl_listener = std.mem.zeroes(c.wl_listener);
var touch_motion_l: c.wl_listener = std.mem.zeroes(c.wl_listener);
var touch_up_l: c.wl_listener = std.mem.zeroes(c.wl_listener);
var touch_cancel_l: c.wl_listener = std.mem.zeroes(c.wl_listener);
var touch_frame_l: c.wl_listener = std.mem.zeroes(c.wl_listener);

const Pen = struct {
    tool: *c.wlr_tablet_tool,
    handle: *c.wlr_tablet_v2_tablet_tool = undefined,
    set_cursor: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    fn onSetCursor(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const event: *c.wlr_tablet_v2_event_cursor = @ptrCast(@alignCast(data));
        c.wlr_cursor_set_surface(server.cursor, event.surface, event.hotspot_x, event.hotspot_y);
    }

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Pen = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.set_cursor);
        unlisten(&self.destroy);
        self.tool.data = null;
        gpa.destroy(self);
    }
};

fn penOf(tool: *c.wlr_tablet_tool) ?*Pen {
    if (tool.data) |p| return @ptrCast(@alignCast(p));
    const pen = gpa.create(Pen) catch return null;
    pen.* = .{ .tool = tool };
    // Ours first: it lets go of the handle before wlroots frees it.
    listen(&tool.events.destroy, &pen.destroy, Pen.onDestroy);
    pen.handle = c.wlr_tablet_tool_create(tablet_manager.?, server.seat, tool) orelse {
        unlisten(&pen.destroy);
        gpa.destroy(pen);
        return null;
    };
    listen(&pen.handle.events.set_cursor, &pen.set_cursor, Pen.onSetCursor);
    tool.data = pen;
    return pen;
}

fn penLeave(pen: *Pen) void {
    if (pen.handle.focused_surface != null) c.wlr_tablet_v2_tablet_tool_notify_proximity_out(pen.handle);
}

/// The pen is now where the cursor is. True if a program took it as a pen.
fn penMove(pen: *Pen, tablet: *c.wlr_tablet, time: u32) bool {
    const cursor = server.cursor;
    const handle = pen.handle;
    // Held down, it stays with the surface it began on.
    if (handle.is_down and handle.focused_surface != null) {
        c.wlr_tablet_v2_tablet_tool_notify_motion(handle, cursor.*.x - pen_origin[0], cursor.*.y - pen_origin[1]);
        return true;
    }
    const ours = pen_as_mouse or server.locked or server.overview != null or server.paint_on or server.gesture_on or server.cursor_mode != .passthrough or altHeld();
    const v2: ?*c.wlr_tablet_v2_tablet = @ptrCast(@alignCast(tablet.data));
    if (!ours) if (v2) |t| if (windowAt(cursor.*.x, cursor.*.y)) |hit| if (c.wlr_surface_accepts_tablet_v2(hit.surface, t)) {
        pen_origin = .{ cursor.*.x - hit.sx, cursor.*.y - hit.sy };
        if (handle.focused_surface != hit.surface) {
            penLeave(pen);
            c.wlr_seat_pointer_clear_focus(server.seat);
            c.wlr_tablet_v2_tablet_tool_notify_proximity_in(handle, t, hit.surface);
        }
        c.wlr_tablet_v2_tablet_tool_notify_motion(handle, hit.sx, hit.sy);
        return true;
    };
    penLeave(pen);
    processCursorMotion(time);
    c.wlr_seat_pointer_notify_frame(server.seat);
    return false;
}

fn onPenAxis(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_tablet_tool_axis_event = @ptrCast(@alignCast(data));
    const pen = penOf(event.tool) orelse return;
    const axes = event.updated_axes;
    const moved = axes & (c.WLR_TABLET_TOOL_AXIS_X | c.WLR_TABLET_TOOL_AXIS_Y) != 0;
    if (moved) {
        // An axis that did not change is NaN, which leaves the cursor where it is.
        const x = if (axes & c.WLR_TABLET_TOOL_AXIS_X != 0) event.x else std.math.nan(f64);
        const y = if (axes & c.WLR_TABLET_TOOL_AXIS_Y != 0) event.y else std.math.nan(f64);
        c.wlr_cursor_warp_absolute(server.cursor, &event.tablet.*.base, x, y);
        _ = penMove(pen, event.tablet, event.time_msec);
    }
    const handle = pen.handle;
    if (handle.focused_surface == null) return;
    if (axes & c.WLR_TABLET_TOOL_AXIS_PRESSURE != 0) c.wlr_tablet_v2_tablet_tool_notify_pressure(handle, event.pressure);
    if (axes & c.WLR_TABLET_TOOL_AXIS_DISTANCE != 0) c.wlr_tablet_v2_tablet_tool_notify_distance(handle, event.distance);
    if (axes & (c.WLR_TABLET_TOOL_AXIS_TILT_X | c.WLR_TABLET_TOOL_AXIS_TILT_Y) != 0) c.wlr_tablet_v2_tablet_tool_notify_tilt(handle, event.tilt_x, event.tilt_y);
    if (axes & c.WLR_TABLET_TOOL_AXIS_ROTATION != 0) c.wlr_tablet_v2_tablet_tool_notify_rotation(handle, event.rotation);
    if (axes & c.WLR_TABLET_TOOL_AXIS_SLIDER != 0) c.wlr_tablet_v2_tablet_tool_notify_slider(handle, event.slider);
    if (axes & c.WLR_TABLET_TOOL_AXIS_WHEEL != 0) c.wlr_tablet_v2_tablet_tool_notify_wheel(handle, event.wheel_delta, 0);
}

fn onPenProximity(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_tablet_tool_proximity_event = @ptrCast(@alignCast(data));
    const pen = penOf(event.tool) orelse return;
    if (event.state == c.WLR_TABLET_TOOL_PROXIMITY_OUT) return penLeave(pen);
    c.wlr_cursor_warp_absolute(server.cursor, &event.tablet.*.base, event.x, event.y);
    _ = penMove(pen, event.tablet, event.time_msec);
}

fn onPenTip(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_tablet_tool_tip_event = @ptrCast(@alignCast(data));
    const pen = penOf(event.tool) orelse return;
    const down = event.state == c.WLR_TABLET_TOOL_TIP_DOWN;
    if (down) {
        if (penMove(pen, event.tablet, event.time_msec)) {
            c.wlr_tablet_v2_tablet_tool_notify_down(pen.handle);
            c.wlr_tablet_tool_v2_start_implicit_grab(pen.handle);
            if (windowAt(server.cursor.*.x, server.cursor.*.y)) |hit| {
                if (hit.toplevel) |t| focus(t);
                if (hit.layer) |ls| focusLayer(ls);
            }
            return;
        }
        pen_as_mouse = true;
    } else if (!pen_as_mouse) {
        c.wlr_tablet_v2_tablet_tool_notify_up(pen.handle);
        return;
    }
    penAsButton(event.time_msec, 0x110, down);
    if (!down) pen_as_mouse = false;
}

fn onPenButton(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    noteActivity();
    const event: *c.wlr_tablet_tool_button_event = @ptrCast(@alignCast(data));
    const pen = penOf(event.tool) orelse return;
    const down = event.state == c.WLR_BUTTON_PRESSED;
    if (pen.handle.focused_surface != null) {
        c.wlr_tablet_v2_tablet_tool_notify_button(pen.handle, event.button, @intCast(event.state));
        return;
    }
    // BTN_STYLUS is the right button, BTN_STYLUS2 the middle one.
    penAsButton(event.time_msec, if (event.button == 0x14c) 0x112 else 0x111, down);
}

fn penAsButton(time: u32, button: u32, down: bool) void {
    var click = std.mem.zeroes(c.wlr_pointer_button_event);
    click.time_msec = time;
    click.button = button;
    click.state = if (down) c.WL_POINTER_BUTTON_STATE_PRESSED else c.WL_POINTER_BUTTON_STATE_RELEASED;
    pointerButton(&click);
    c.wlr_seat_pointer_notify_frame(server.seat);
}

// ---- keyboards -----------------------------------------------------------------------------------------------

/// The xkb key code for an evdev one; null for a code no keyboard has (a virtual keyboard sends any u32,
/// and the addition would overflow).
fn xkbKeycode(evdev: u32) ?u32 {
    if (evdev > 0xFFFF) return null;
    return evdev + 8;
}

test "xkbKeycode drops codes that would overflow" {
    try std.testing.expectEqual(@as(?u32, 38), xkbKeycode(30));
    try std.testing.expectEqual(@as(?u32, null), xkbKeycode(0xFFFFFFFF));
    try std.testing.expectEqual(@as(?u32, null), xkbKeycode(0xFFFFFFF8));
}

const Keyboard = struct {
    keyboard: *c.wlr_keyboard,
    /// A virtual keyboard (an on-screen keyboard, wtype) brings its own keymap.
    virtual: bool = false,
    /// Keys taken as shortcuts and still down: no program saw them go down.
    taken: std.StaticBitSet(768) = .empty,
    /// The key that asked for a console switch, until it comes up: no program saw it go down.
    vt_key: ?u32 = null,
    modifiers: c.wl_listener = std.mem.zeroes(c.wl_listener),
    key: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    fn onModifiers(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Keyboard = @fieldParentPtr("modifiers", listener.?);
        if (server.locked and self.virtual) return;
        if (!server.locked and !self.virtual and inputmethod.forwardModifiers(self.keyboard)) return;
        c.wlr_seat_set_keyboard(server.seat, self.keyboard);
        c.wlr_seat_keyboard_notify_modifiers(server.seat, &self.keyboard.*.modifiers);
        // The switcher goes to the chosen window when Alt comes up (a key release, or a virtual keyboard
        // that only reports the modifier state).
        if (server.overview) |ov| {
            if (ov.switcher != .off and !ov.closing and modsOf(c.wlr_keyboard_get_modifiers(self.keyboard)) & keys.Mod.alt == 0) confirmSwitcher();
        }
    }

    fn onKey(listener: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
        const self: *Keyboard = @fieldParentPtr("key", listener.?);
        const event: *c.wlr_keyboard_key_event = @ptrCast(@alignCast(data));
        noteActivity();

        // Translate the evdev keycode to an xkb one and look up what the key is without Shift
        // (level 0), so "S-1" matches the 1 key whatever the layout makes of Shift.
        const keycode: u32 = xkbKeycode(event.keycode) orelse return;
        // Console switching comes before everything that can take or forward a key: the screen lock,
        // painting, Scale and Expo, and the user's shortcuts.
        if (self.switchConsole(event, keycode)) return;
        const mods = modsOf(c.wlr_keyboard_get_modifiers(self.keyboard));
        const layout_index = c.xkb_state_key_get_layout(self.keyboard.*.xkb_state, keycode);
        var syms: [*c]const c.xkb_keysym_t = null;
        const count = c.xkb_keymap_key_get_syms_by_level(self.keyboard.*.keymap, keycode, layout_index, 0, &syms);
        var handled = false;
        const pressed = event.state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
        // While the screen is locked no shortcut works: every key goes to the lock
        // screen, from real keyboards only (`heldBack` says why).
        if (server.locked) {
            if (self.virtual) return;
            c.wlr_seat_set_keyboard(server.seat, self.keyboard);
            c.wlr_seat_keyboard_notify_key(server.seat, event.time_msec, event.keycode, event.state);
            return;
        }
        if (server.paint_on and pressed) {
            var k: usize = 0;
            while (k < @as(usize, @intCast(@max(count, 0)))) : (k += 1) {
                if (syms[k] == c.XKB_KEY_Escape) {
                    togglePaint();
                    return;
                }
            }
        }
        if (server.overview != null) {
            // Nothing reaches the programs while Scale or Expo is up; the shortcuts and Escape/Return still work.
            var k: usize = 0;
            while (k < @as(usize, @intCast(@max(count, 0)))) : (k += 1) {
                if (!pressed) {
                    if ((syms[k] == c.XKB_KEY_Alt_L or syms[k] == c.XKB_KEY_Alt_R) and server.overview != null and server.overview.?.switcher != .off) confirmSwitcher();
                    continue;
                }
                if (isSuper(syms[k])) continue;
                if (!runBinding(mods, syms[k])) overviewKey(syms[k]);
            }
            return;
        }
        var i: usize = 0;
        while (i < @as(usize, @intCast(@max(count, 0)))) : (i += 1) {
            const sym = syms[i];
            if (pressed) {
                if (isSuper(sym) and activeInhibitor() == null) {
                    // A bare Super tap acts when the key comes up, if nothing else was pressed meanwhile.
                    server.super_pending = true;
                    handled = true;
                    continue;
                }
                server.super_pending = false;
                if (activeInhibitor()) |inhibitor| {
                    // The program has the keys. Super+Escape takes them back.
                    if (mods == keys.Mod.logo and sym == c.XKB_KEY_Escape) {
                        c.wlr_keyboard_shortcuts_inhibitor_v1_deactivate(inhibitor);
                        handled = true;
                    }
                    continue;
                }
                if (runBinding(mods, sym)) handled = true;
            } else if (isSuper(sym)) {
                if (server.super_pending) {
                    server.super_pending = false;
                    _ = runBinding(0, c.XKB_KEY_Super_L);
                }
            }
        }
        // The Super key itself is also sent on, so clients see a normal key press (some use it).
        if (count > 0 and isSuper(syms[0])) handled = false;
        if (event.keycode < 768) {
            if (pressed) {
                self.taken.setValue(event.keycode, handled);
            } else if (self.taken.isSet(event.keycode)) {
                self.taken.unset(event.keycode);
                handled = true;
            }
        }
        if (!handled) {
            // The input method (typing Chinese, Japanese, Korean) gets the key first, when it has asked
            // for them; what it does not use comes back through its own virtual keyboard.
            if (!self.virtual and inputmethod.forwardKey(self.keyboard, event.time_msec, event.keycode, event.state)) return;
            c.wlr_seat_set_keyboard(server.seat, self.keyboard);
            c.wlr_seat_keyboard_notify_key(server.seat, event.time_msec, event.keycode, event.state);
        }
    }

    /// Ctrl+Alt+F1..F12. True when the key was one of these and must go no further. With no session
    /// (nested, headless) it is an ordinary key.
    fn switchConsole(self: *Keyboard, event: *const c.wlr_keyboard_key_event, keycode: u32) bool {
        // A program's keyboard has whatever keys the program gave it; only a
        // person at the machine changes console.
        if (self.virtual) return false;
        if (event.state != c.WL_KEYBOARD_KEY_STATE_PRESSED) {
            if (self.vt_key != event.keycode) return false;
            self.vt_key = null;
            return true;
        }
        const session = server.session orelse return false;
        // With the modifiers applied: the keymap has XF86Switch_VT_n on the Ctrl+Alt level of F1..F12.
        var syms: [*c]const c.xkb_keysym_t = null;
        const count = c.xkb_state_key_get_syms(self.keyboard.*.xkb_state, keycode, &syms);
        var i: usize = 0;
        while (i < @as(usize, @intCast(@max(count, 0)))) : (i += 1) {
            const vt = keys.consoleOf(syms[i]) orelse continue;
            self.vt_key = event.keycode;
            server.super_pending = false;
            c._wlr_log(c.WLR_INFO, "switching to console %u", vt);
            if (!c.wlr_session_change_vt(session, vt)) c._wlr_log(c.WLR_ERROR, "cannot switch to console %u", vt);
            return true;
        }
        return false;
    }

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Keyboard = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.modifiers);
        unlisten(&self.key);
        unlisten(&self.destroy);
        for (server.keyboards.items, 0..) |item, i| {
            if (item == self) {
                _ = server.keyboards.orderedRemove(i);
                break;
            }
        }
        // The seat must keep a keyboard, or the next change of focus is not
        // told to the program, and what is typed next goes to the old one.
        const current = c.wlr_seat_get_keyboard(server.seat);
        if (current == null or current == self.keyboard) {
            var next: ?*c.wlr_keyboard = null;
            for (server.keyboards.items) |k| {
                if (next == null or !k.virtual) next = k.keyboard;
            }
            if (next) |kb| c.wlr_seat_set_keyboard(server.seat, kb);
        }
        gpa.destroy(self);
    }
};

// ---- shortcuts -----------------------------------------------------------------------------------------------

const Binding = struct {
    mods: u8,
    sym: c.xkb_keysym_t,
    action: keys.Action,
};

fn modsOf(raw: u32) u8 {
    var m: u8 = 0;
    if (raw & c.WLR_MODIFIER_SHIFT != 0) m |= keys.Mod.shift;
    if (raw & c.WLR_MODIFIER_CTRL != 0) m |= keys.Mod.ctrl;
    if (raw & c.WLR_MODIFIER_ALT != 0) m |= keys.Mod.alt;
    if (raw & c.WLR_MODIFIER_LOGO != 0) m |= keys.Mod.logo;
    return m;
}

fn keysymNamed(name: []const u8) ?c.xkb_keysym_t {
    const z = gpa.dupeSentinel(u8, name, 0) catch return null;
    defer gpa.free(z);
    var sym = c.xkb_keysym_from_name(z.ptr, c.XKB_KEYSYM_NO_FLAGS);
    if (sym == c.XKB_KEY_NoSymbol) sym = c.xkb_keysym_from_name(z.ptr, c.XKB_KEYSYM_CASE_INSENSITIVE);
    // "W-Q" means the Q key, whose level-0 symbol is the lower-case q (a capital would need Shift, which is S-):
    // bindings are matched against level 0, so a capital letter would never fire.
    if (sym >= 'A' and sym <= 'Z') sym += 'a' - 'A';
    return if (sym == c.XKB_KEY_NoSymbol) null else sym;
}

fn clearBindings() void {
    for (server.bindings.items) |b| {
        switch (b.action) {
            .exec => |cmd| gpa.free(cmd),
            else => {},
        }
    }
    server.bindings.clearRetainingCapacity();
}

fn addBinding(key_text: []const u8, action_text: []const u8) void {
    const pk = keys.parseKey(key_text) orelse return;
    const sym = keysymNamed(pk.name) orelse {
        c._wlr_log(c.WLR_ERROR, "unknown key name in a shortcut: %.*s", @as(c_int, @intCast(pk.name.len)), pk.name.ptr);
        return;
    };
    var action = keys.parseAction(action_text) orelse return;
    // Whatever this key did before is replaced.
    var i: usize = 0;
    while (i < server.bindings.items.len) {
        const b = server.bindings.items[i];
        if (b.mods == pk.mods and b.sym == sym) {
            switch (b.action) {
                .exec => |cmd| gpa.free(cmd),
                else => {},
            }
            _ = server.bindings.orderedRemove(i);
        } else i += 1;
    }
    if (action == .none) return;
    if (action == .exec) action = .{ .exec = gpa.dupe(u8, action.exec) catch return };
    server.bindings.append(gpa, .{ .mods = pk.mods, .sym = sym, .action = action }) catch {};
}

/// The built-in shortcuts, then the user's from compositor.toml on top.
fn buildBindings(user: []const keys.Entry) void {
    clearBindings();
    if (kiosk != null) {
        if (app_mode) {
            for (keys.defaults) |d| {
                for ([_][]const u8{ "next-window", "prev-window", "close" }) |wanted| {
                    if (std.mem.eql(u8, d.action, wanted)) addBinding(d.key, d.action);
                }
            }
            // Sound and the other settings, over the program (dkconsole keeps Shift+F1 to F5 for itself).
            addBinding(keys.app_settings_key, "exec dkde-settings --page audio");
            // The user's [keys] too, so that key can be moved or removed.
            for (user) |e| addBinding(e.key, e.action);
        }
        return;
    }
    for (keys.defaults) |d| addBinding(d.key, d.action);
    for (user) |e| addBinding(e.key, e.action);
}

// ---- programs that ask for the shortcut keys --------------------------------------------------

var shortcuts_inhibit: ?*c.wlr_keyboard_shortcuts_inhibit_manager_v1 = null;
var new_inhibitor: c.wl_listener = std.mem.zeroes(c.wl_listener);

fn onNewInhibitor(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const inhibitor: *c.wlr_keyboard_shortcuts_inhibitor_v1 = @ptrCast(@alignCast(data));
    c.wlr_keyboard_shortcuts_inhibitor_v1_activate(inhibitor);
}

/// The inhibitor in force: an active one of the window that has the keyboard.
fn activeInhibitor() ?*c.wlr_keyboard_shortcuts_inhibitor_v1 {
    const manager = shortcuts_inhibit orelse return null;
    const focused = server.seat.*.keyboard_state.focused_surface orelse return null;
    var node = manager.inhibitors.next;
    while (node != &manager.inhibitors) : (node = node.*.next) {
        const inhibitor: *c.wlr_keyboard_shortcuts_inhibitor_v1 = @alignCast(@fieldParentPtr("link", @as(*c.wl_list, @ptrCast(node))));
        if (inhibitor.active and inhibitor.surface == focused) return inhibitor;
    }
    return null;
}

fn runBinding(mods: u8, sym: c.xkb_keysym_t) bool {
    for (server.bindings.items) |b| {
        if (b.mods == mods and b.sym == sym) {
            perform(b.action);
            return true;
        }
    }
    return false;
}

fn isSuper(sym: c.xkb_keysym_t) bool {
    return sym == c.XKB_KEY_Super_L or sym == c.XKB_KEY_Super_R;
}

/// Runs a shell command in the background, without waiting for it.
/// A shortcut's command. Only dkde's own programs may write into our log.
fn execCommand(cmd: []const u8) void {
    if (std.mem.startsWith(u8, cmd, "dkde-")) return runCommand(cmd);
    const line = gpa.dupeSentinel(u8, cmd, 0) catch return;
    defer gpa.free(line);
    detached.runQuiet(line);
}

fn runCommand(cmd: []const u8) void {
    const line = gpa.dupeSentinel(u8, cmd, 0) catch return;
    defer gpa.free(line);
    detached.run(line);
}

fn perform(action: keys.Action) void {
    // Whatever asks (a gesture, a corner), no action runs on a locked screen.
    if (server.locked) return;
    switch (action) {
        .none => {},
        .quit => c.wl_display_terminate(server.display),
        .close => if (topWindow()) |t| t.sendClose(),
        .next_window => {
            if (server.effects.switcher != .off) {
                switcherStep(1);
                return;
            }
            // The window at the bottom of this workspace comes to the top.
            for (server.toplevels.items) |t| {
                if (!t.minimized and onActiveWorkspace(t) and !t.shelved and groupShows(t)) {
                    focus(t);
                    break;
                }
            }
        },
        .prev_window => {
            if (server.effects.switcher != .off) {
                switcherStep(-1);
                return;
            }
            var seen: usize = 0;
            var i = server.toplevels.items.len;
            while (i > 0) : (i -= 1) {
                const t = server.toplevels.items[i - 1];
                if (t.minimized or !onActiveWorkspace(t) or t.shelved or !groupShows(t)) continue;
                seen += 1;
                if (seen == 2) {
                    focus(t);
                    break;
                }
            }
        },
        .maximize => if (topWindow()) |t| setMaximized(t, !t.maximized),
        .fullscreen => if (topWindow()) |t| setFullscreen(t, !t.fullscreen),
        .float => toggleWindowFloating(),
        .toggle_layout => togglePolicy(),
        .cycle_tile_layout => cycleTileLayout(),
        .focus_dir => |d| focusTiled(d),
        .swap_dir => |d| swapTiledDir(d),
        .swap_master => swapWithMaster(),
        .tile_grow => changeMasterRatio(0.05),
        .tile_shrink => changeMasterRatio(-0.05),
        .workspace => |n| switchWorkspace(n),
        .workspace_prev => switchWorkspace((server.ws.active + server.ws.count - 1) % server.ws.count),
        .workspace_next => switchWorkspace((server.ws.active + 1) % server.ws.count),
        .move_to_workspace => |n| moveWindowToWorkspace(n),
        .move_to_prev => moveWindowToWorkspace((server.ws.active + server.ws.count - 1) % server.ws.count),
        .move_to_next => moveWindowToWorkspace((server.ws.active + 1) % server.ws.count),
        .snap => |region| if (topWindow()) |t| snapTo(t, region),
        .put => |pos| if (topWindow()) |t| putWindow(t, pos),
        .sticky => if (topWindow()) |t| toggleSticky(t),
        .rollup => if (topWindow()) |t| toggleRollup(t),
        .above => if (topWindow()) |t| toggleAbove(t),
        .below => if (topWindow()) |t| toggleBelow(t),
        .show_desktop => showDesktop(),
        .zoom_in => zoomBy(1.0 + @as(f32, @floatFromInt(server.effects.zoom_step)) / 100.0),
        .zoom_out => zoomBy(1.0 / (1.0 + @as(f32, @floatFromInt(server.effects.zoom_step)) / 100.0)),
        .zoom_reset => zoomBy(0.01),
        .zoom_window => zoomWindow(),
        .next_filter => nextFilter(),
        .show_pointer => showPointer(),
        .lens => toggleLens(),
        .fire => toggleFire(),
        .paint => togglePaint(),
        .paint_clear => clearPaint(),
        .group => toggleGroup(),
        .next_tab => tabStep(1),
        .prev_tab => tabStep(-1),
        .shelf => if (topWindow()) |t| toggleShelf(t),
        .scale => openOverview(false),
        .expo => openOverview(true),
        .opacity_up => if (topWindow()) |t| changeOpacity(t, 0.1),
        .opacity_down => if (topWindow()) |t| changeOpacity(t, -0.1),
        .exec => |cmd| execCommand(cmd),
    }
}

/// Puts a window in a part of the screen and keeps it out of the tiling.
fn snapTo(t: *Toplevel, region: keys.Region) void {
    if (t.maximized) {
        t.maximized = false;
        t.setMaxFlag(false);
    }
    t.floating = true;
    t.cell = null;
    t.saved = null;
    t.setTiledEdges(0);
    place(t, layout.regionRect(workAreaOf(outputOf(t)), region));
    arrange();
}

// ---- input settings --------------------------------------------------------------------------------------------

/// The `[input]` settings, kept as C strings for xkb.
var xkb_layout: ?[:0]u8 = null;
var xkb_variant: ?[:0]u8 = null;
var xkb_options: ?[:0]u8 = null;
var input_settings: config.Input = .{};

fn replaceString(slot: *?[:0]u8, value: ?[]const u8) void {
    if (slot.*) |old| gpa.free(old);
    slot.* = if (value) |v| gpa.dupeSentinel(u8, v, 0) catch null else null;
}

fn applyKeymap(keyboard: *c.wlr_keyboard) void {
    // Null names fall back to XKB_DEFAULT_LAYOUT and friends, which labwc's environment file may set.
    var names = std.mem.zeroes(c.xkb_rule_names);
    if (xkb_layout) |v| names.layout = v.ptr;
    if (xkb_variant) |v| names.variant = v.ptr;
    if (xkb_options) |v| names.options = v.ptr;
    const context = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS);
    defer c.xkb_context_unref(context);
    const keymap = c.xkb_keymap_new_from_names(context, &names, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse {
        c._wlr_log(c.WLR_ERROR, "the keyboard layout in compositor.toml is not valid; keeping the current one");
        return;
    };
    defer c.xkb_keymap_unref(keymap);
    _ = c.wlr_keyboard_set_keymap(keyboard, keymap);
    if (input_settings.numlock) {
        // Num Lock is the "Mod2" modifier; lock it on (keeping Caps Lock and the like as they are).
        const idx = c.xkb_keymap_mod_get_index(keymap, "Mod2");
        if (idx != c.XKB_MOD_INVALID) {
            const locked = c.xkb_state_serialize_mods(keyboard.*.xkb_state, c.XKB_STATE_MODS_LOCKED);
            c.wlr_keyboard_notify_modifiers(keyboard, keyboard.*.modifiers.depressed, keyboard.*.modifiers.latched, locked | (@as(u32, 1) << @intCast(idx)), keyboard.*.modifiers.group);
        }
    }
    c.wlr_keyboard_set_repeat_info(keyboard, input_settings.repeat_rate, input_settings.repeat_delay);
}

fn configurePointer(device: *c.wlr_input_device) void {
    if (!c.wlr_input_device_is_libinput(device)) return;
    const li = c.wlr_libinput_get_device_handle(device) orelse return;
    if (input_settings.natural_scrolling) |v| {
        if (c.libinput_device_config_scroll_has_natural_scroll(li) != 0) _ = c.libinput_device_config_scroll_set_natural_scroll_enabled(li, @intFromBool(v));
    }
    if (input_settings.tap_to_click) |v| {
        if (c.libinput_device_config_tap_get_finger_count(li) > 0) {
            _ = c.libinput_device_config_tap_set_enabled(li, if (v) c.LIBINPUT_CONFIG_TAP_ENABLED else c.LIBINPUT_CONFIG_TAP_DISABLED);
        }
    }
    // Unset means a little faster than libinput's 0, which feels slow.
    {
        const v = input_settings.pointer_speed orelse 0.4;
        if (c.libinput_device_config_accel_is_available(li) != 0) _ = c.libinput_device_config_accel_set_speed(li, v);
    }
}

/// Puts the `[input]` settings on every device already plugged in.
fn applyInput() void {
    for (server.keyboards.items) |k| {
        if (!k.virtual) applyKeymap(k.keyboard);
    }
    for (server.pointers.items) |p| configurePointer(p.device);
}

/// labwc's `~/.config/labwc/environment` (KEY=VALUE lines; Settings > Keyboard writes XKB_DEFAULT_* there):
/// each variable not already set is set, so the layout chosen in Settings applies here too.
fn loadEnvironmentFile() void {
    var path_buf: [1024]u8 = undefined;
    const path = blk: {
        if (std.c.getenv("XDG_CONFIG_HOME")) |d| break :blk std.fmt.bufPrintSentinel(&path_buf, "{s}/labwc/environment", .{std.mem.span(d)}, 0) catch return;
        const home = std.c.getenv("HOME") orelse return;
        break :blk std.fmt.bufPrintSentinel(&path_buf, "{s}/.config/labwc/environment", .{std.mem.span(home)}, 0) catch return;
    };
    const text = readFile(path) orelse return;
    defer gpa.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const kz = gpa.dupeSentinel(u8, key, 0) catch continue;
        defer gpa.free(kz);
        const vz = gpa.dupeSentinel(u8, value, 0) catch continue;
        defer gpa.free(vz);
        _ = c.setenv(kz.ptr, vz.ptr, 0);
    }
}

fn addKeyboard(device: *c.wlr_input_device, set_keymap: bool) void {
    const keyboard = c.wlr_keyboard_from_input_device(device);
    const k = gpa.create(Keyboard) catch return;
    k.* = .{ .keyboard = keyboard, .virtual = !set_keymap };

    // A virtual keyboard brings its own keymap; a real one gets ours.
    if (set_keymap) applyKeymap(keyboard);

    listen(&keyboard.*.events.modifiers, &k.modifiers, Keyboard.onModifiers);
    listen(&keyboard.*.events.key, &k.key, Keyboard.onKey);
    listen(&device.events.destroy, &k.destroy, Keyboard.onDestroy);
    c.wlr_seat_set_keyboard(server.seat, keyboard);
    server.keyboards.append(gpa, k) catch {};
}

/// A real pointer, kept so that changed `[input]` settings reach it.
const Pointer = struct {
    device: *c.wlr_input_device,
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Pointer = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.destroy);
        for (server.pointers.items, 0..) |item, i| {
            if (item == self) {
                _ = server.pointers.orderedRemove(i);
                break;
            }
        }
        gpa.destroy(self);
    }
};

fn addPointer(device: *c.wlr_input_device) void {
    const p = gpa.create(Pointer) catch return;
    p.* = .{ .device = device };
    server.pointers.append(gpa, p) catch {
        gpa.destroy(p);
        return;
    };
    listen(&device.events.destroy, &p.destroy, Pointer.onDestroy);
}

fn onNewInput(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const device: *c.wlr_input_device = @ptrCast(@alignCast(data));
    c._wlr_log(c.WLR_INFO, "input device added: %s (type %d)", @as([*c]const u8, device.name), @as(c_int, @intCast(device.type)));
    switch (device.type) {
        c.WLR_INPUT_DEVICE_KEYBOARD => addKeyboard(device, true),
        c.WLR_INPUT_DEVICE_POINTER => {
            c.wlr_cursor_attach_input_device(server.cursor, device);
            addPointer(device);
            configurePointer(device);
        },
        c.WLR_INPUT_DEVICE_TABLET => {
            c.wlr_cursor_attach_input_device(server.cursor, device);
            addTablet(device);
        },
        c.WLR_INPUT_DEVICE_TOUCH => {
            // Mapped to the screen, as a touch screen is: a point on it is a point on the layout.
            c.wlr_cursor_attach_input_device(server.cursor, device);
            addTouch(device);
        },
        else => {},
    }
    updateCapabilities();
}

/// Clients that ask for server-side decorations get client-side ones: the windows draw their own title bars.
const Decoration = struct {
    deco: *c.wlr_xdg_toplevel_decoration_v1,
    request_mode: c.wl_listener = std.mem.zeroes(c.wl_listener),
    destroy: c.wl_listener = std.mem.zeroes(c.wl_listener),
    /// Waits for the window's first commit, before which no mode can be sent.
    commit: c.wl_listener = std.mem.zeroes(c.wl_listener),

    fn apply(self: *Decoration) void {
        _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(self.deco, c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_CLIENT_SIDE);
    }

    fn onRequestMode(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Decoration = @fieldParentPtr("request_mode", listener.?);
        if (self.deco.toplevel.*.base.*.initialized) self.apply();
    }

    /// Without an answer a client takes it that we draw the title bar (Qt does, and had no buttons).
    fn onCommit(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Decoration = @fieldParentPtr("commit", listener.?);
        if (!self.deco.toplevel.*.base.*.initialized) return;
        unlisten(&self.commit);
        self.apply();
    }

    fn onDestroy(listener: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
        const self: *Decoration = @fieldParentPtr("destroy", listener.?);
        unlisten(&self.commit);
        unlisten(&self.request_mode);
        unlisten(&self.destroy);
        gpa.destroy(self);
    }
};

fn onNewDecoration(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const deco: *c.wlr_xdg_toplevel_decoration_v1 = @ptrCast(@alignCast(data));
    const d = gpa.create(Decoration) catch return;
    d.* = .{ .deco = deco };
    listen(&deco.events.request_mode, &d.request_mode, Decoration.onRequestMode);
    listen(&deco.events.destroy, &d.destroy, Decoration.onDestroy);
    if (deco.toplevel.*.base.*.initialized) d.apply() else listen(&deco.toplevel.*.base.*.surface.*.events.commit, &d.commit, Decoration.onCommit);
}

/// Whether `client` is told of `global`, and may bind it. Asked each time, so
/// it must always answer the same for one client.
fn offerGlobal(client: ?*const c.wl_client, global: ?*const c.wl_global, data: ?*anyopaque) callconv(.c) bool {
    const manager: *c.wlr_security_context_manager_v1 = @ptrCast(@alignCast(data));
    if (c.wlr_security_context_manager_v1_lookup_client(manager, client) == null) return true;
    const interface = c.wl_global_get_interface(global) orelse return false;
    return !protect.isPrivileged(std.mem.span(interface.*.name));
}

/// Marks (as its `data`) a pointer that a program made, not a device.
var tool_pointer: u8 = 0;

/// While the screen is locked only real devices act: a program must not type
/// or click on the lock screen.
fn heldBack(pointer: *c.wlr_pointer) bool {
    return server.locked and pointer.base.data == @as(?*anyopaque, &tool_pointer);
}

/// Tools that type and click for the user (on-screen keyboards, wtype, dkde-pointer, dkde-snap).
fn onNewVirtualKeyboard(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const vk: *c.wlr_virtual_keyboard_v1 = @ptrCast(@alignCast(data));
    addKeyboard(&vk.keyboard.base, false);
    // Under dkde-run --inline the keys come from a terminal, which repeats a held key itself (dkde-stream passes
    // those repeats on). A program repeating on its own timer as well runs away whenever the terminal is slow to
    // send the release: "eeeeeee" in a search box. So its timer is switched off.
    if (c.getenv("DKDE_TTY") != null) c.wlr_keyboard_set_repeat_info(&vk.keyboard, 0, 0);
    updateCapabilities();
}

fn onNewVirtualPointer(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_virtual_pointer_v1_new_pointer_event = @ptrCast(@alignCast(data));
    event.new_pointer.*.pointer.base.data = &tool_pointer;
    c.wlr_cursor_attach_input_device(server.cursor, &event.new_pointer.*.pointer.base);
    // Made for one screen: its positions are that screen's, not the whole layout's.
    if (event.suggested_output) |output| c.wlr_cursor_map_input_to_output(server.cursor, &event.new_pointer.*.pointer.base, output);
    // A machine with no real pointer (a tablet, a test) still gets a wl_pointer once a tool brings a virtual one.
    // Programs see the new wl_pointer only after the focus is dropped, so the next motion enters them again.
    if (server.seat.*.capabilities & c.WL_SEAT_CAPABILITY_POINTER == 0) c.wlr_seat_pointer_clear_focus(server.seat);
    updateCapabilities();
}

/// Says in the log who asked to own a selection, and whether it took effect. wlroots ignores a request whose
/// serial is older than the one it holds, so a program can ask and the old text stays: only the log shows that.
fn logSelectionRequest(what: [*:0]const u8, mimes: ?*const c.wl_array, serial: u32, took: bool) void {
    var app: [*c]const u8 = "none";
    if (server.seat.*.keyboard_state.focused_surface) |surface| {
        app = "other";
        if (c.wlr_xdg_toplevel_try_from_wlr_surface(surface)) |top| {
            if (top.*.app_id != null) app = top.*.app_id;
        }
    }
    var first: [*c]const u8 = "";
    var count: usize = 0;
    if (mimes) |m| {
        count = m.size / @sizeOf(?[*:0]u8);
        if (count > 0) {
            const items: [*]const ?[*:0]const u8 = @ptrCast(@alignCast(m.data));
            if (items[0]) |t| first = t;
        }
    }
    c._wlr_log(
        c.WLR_INFO,
        "%s requested by a program (focus: %s), serial %u, %zu types (first: %s): %s",
        what,
        app,
        serial,
        count,
        first,
        @as([*:0]const u8, if (took) "taken" else "IGNORED, a newer owner holds it"),
    );
}

fn onRequestSetPrimary(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_request_set_primary_selection_event = @ptrCast(@alignCast(data));
    c.wlr_seat_set_primary_selection(server.seat, event.source, event.serial);
    logSelectionRequest("primary selection", if (event.source) |src| &src.*.mime_types else null, event.serial, server.seat.*.primary_selection_source == event.source);
}

/// wp-cursor-shape: the client names a shape ("pointer", "text") instead of sending an image.
fn onRequestSetShape(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_cursor_shape_manager_v1_request_set_shape_event = @ptrCast(@alignCast(data));
    if (server.seat.*.pointer_state.focused_client != event.seat_client) return;
    if (server.shake_hidden) return;
    c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, c.wlr_cursor_shape_v1_name(event.shape));
}

/// Anything the user does counts as activity for the idle timers (screen lock, blanking).
fn noteActivity() void {
    c.wlr_idle_notifier_v1_notify_activity(server.idle, server.seat);
}

fn onRequestCursor(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_pointer_request_set_cursor_event = @ptrCast(@alignCast(data));
    // Only the client with the pointer may set the cursor image.
    if (server.seat.*.pointer_state.focused_client == event.seat_client and !server.shake_hidden) {
        c.wlr_cursor_set_surface(server.cursor, event.surface, event.hotspot_x, event.hotspot_y);
    }
}

fn onPointerFocusChange(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_pointer_focus_change_event = @ptrCast(@alignCast(data));
    if (event.new_surface == null) c.wlr_cursor_set_xcursor(server.cursor, server.cursor_mgr, "default");
}

fn onRequestSetSelection(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_request_set_selection_event = @ptrCast(@alignCast(data));
    c.wlr_seat_set_selection(server.seat, event.source, event.serial);
    logSelectionRequest("clipboard", if (event.source) |src| &src.*.mime_types else null, event.serial, server.seat.*.selection_source == event.source);
}

// ---- settings ------------------------------------------------------------------------------------------------

/// A client asks to start a drag: only with the serial of a button press it really received.
fn onRequestStartDrag(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const event: *c.wlr_seat_request_start_drag_event = @ptrCast(@alignCast(data));
    if (!server.locked and c.wlr_seat_validate_pointer_grab_serial(server.seat, event.origin, event.serial)) {
        c.wlr_seat_start_pointer_drag(server.seat, event.drag, event.serial);
    } else if (event.drag.*.source) |source| {
        c.wlr_data_source_destroy(source);
    }
}

/// The drag began: its icon (if it has one) is drawn above everything, following the pointer.
fn onStartDrag(_: ?*c.wl_listener, data: ?*anyopaque) callconv(.c) void {
    const drag: *c.wlr_drag = @ptrCast(@alignCast(data));
    const icon = drag.icon orelse return;
    const tree = c.wlr_scene_drag_icon_create(&server.scene.*.tree, icon) orelse return;
    server.drag_icon = tree;
    listen(&icon.*.events.destroy, &server.drag_icon_destroy, onDragIconDestroy);
    moveDragIcon();
}

fn onDragIconDestroy(_: ?*c.wl_listener, _: ?*anyopaque) callconv(.c) void {
    // wlroots takes the scene node away with the icon.
    server.drag_icon = null;
    unlisten(&server.drag_icon_destroy);
}

fn moveDragIcon() void {
    const tree = server.drag_icon orelse return;
    c.wlr_scene_node_set_position(&tree.node, @intFromFloat(server.cursor.*.x), @intFromFloat(server.cursor.*.y));
}

/// Where the settings file is: DKDE_COMPOSITOR_CONFIG, or ~/.config/dkde/compositor.toml.
fn configPath(buf: []u8) ?[:0]const u8 {
    if (std.c.getenv("DKDE_COMPOSITOR_CONFIG")) |p| return std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.span(p)}, 0) catch null;
    if (std.c.getenv("XDG_CONFIG_HOME")) |d| return std.fmt.bufPrintSentinel(buf, "{s}/dkde/compositor.toml", .{std.mem.span(d)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.config/dkde/compositor.toml", .{std.mem.span(home)}, 0) catch null;
}

/// compositor.toml's remember-geometry; dkde.toml's main switch can overrule it.
var remember_wanted = true;

/// ~/.config/dkde/dkde.toml, or under $XDG_CONFIG_HOME.
fn dkdeTomlPath(buf: []u8) ?[:0]const u8 {
    if (std.c.getenv("XDG_CONFIG_HOME")) |d| return std.fmt.bufPrintSentinel(buf, "{s}/dkde/dkde.toml", .{std.mem.span(d)}, 0) catch null;
    const home = std.c.getenv("HOME") orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.config/dkde/dkde.toml", .{std.mem.span(home)}, 0) catch null;
}

fn applyWindowMemory() void {
    var buf: [1024]u8 = undefined;
    var on = true;
    if (dkdeTomlPath(&buf)) |path| if (readFile(path)) |text| {
        defer gpa.free(text);
        on = config.windowMemory(gpa, text);
    };
    server.remember_geometry = remember_wanted and on;
    if (on) return;
    // Switched off altogether: what was remembered goes too.
    var mem_buf: [1024]u8 = undefined;
    if (memoryPath(&mem_buf)) |path| _ = c.unlink(path.ptr);
    remembered.deinit(gpa);
    remembered = .{};
    remembered_loaded = false;
}

/// Reads the settings file (a missing one is fine) and applies it.
/// Set once a settings file has been applied (or the defaults at start): later failures to read keep it.
var config_loaded = false;

fn loadConfig() void {
    var path_buf: [1024]u8 = undefined;
    var cfg: config.Config = .{};
    // After the first load, a file that cannot be read (an editor saving by rename makes it vanish for a moment)
    // or understood leaves what is in use alone: defaults would throw the shortcuts and rules away and move windows.
    var kept = false;
    if (configPath(&path_buf)) |path| {
        if (readFile(path)) |text| {
            defer gpa.free(text);
            var warnings: std.ArrayList([]const u8) = .empty;
            defer {
                for (warnings.items) |w| gpa.free(w);
                warnings.deinit(gpa);
            }
            if (config.parse(gpa, text, &warnings)) |parsed| {
                cfg = parsed;
            } else |_| {
                if (config_loaded) kept = true;
            }
            for (warnings.items) |w| c._wlr_log(c.WLR_ERROR, "%s: %.*s", path.ptr, @as(c_int, @intCast(w.len)), w.ptr);
        } else if (config_loaded) kept = true;
    }
    if (kept) {
        c._wlr_log(c.WLR_INFO, "settings file unreadable; keeping the settings in use");
        return;
    }
    config_loaded = true;
    buildBindings(cfg.keys);
    input_settings = cfg.input;
    replaceString(&xkb_layout, cfg.input.layout);
    replaceString(&xkb_variant, cfg.input.variant);
    replaceString(&xkb_options, cfg.input.options);
    input_settings.layout = null;
    input_settings.variant = null;
    input_settings.options = null;
    rules.freeAll(gpa, server.rules);
    server.rules = cfg.rules;
    cfg.rules = &.{};
    for (server.gestures) |e| {
        gpa.free(e.key);
        gpa.free(e.action);
    }
    gpa.free(server.gestures);
    server.gestures = cfg.gestures;
    cfg.gestures = &.{};
    for (server.corner_actions) |e| {
        gpa.free(e.key);
        gpa.free(e.action);
    }
    gpa.free(server.corner_actions);
    server.corner_actions = cfg.corners;
    cfg.corners = &.{};
    server.corner_delay_ms = cfg.corner_delay_ms;
    server.rollup_height = cfg.rollup_height;
    server.placement = cfg.placement;
    server.snap_windows = cfg.snap_windows;
    remember_wanted = cfg.remember_geometry;
    applyWindowMemory();
    const dimming_changed = server.inactive_opacity != cfg.inactive_opacity or server.effects.trailfocus != cfg.effects.trailfocus or server.effects.opacify != cfg.effects.opacify;
    server.inactive_opacity = cfg.inactive_opacity;
    server.effects = cfg.effects;
    if (server.gfx) |g| g.blur_passes = cfg.effects.blur_strength;
    nightUpdate();
    // An effect switched off by the reload must not leave its mode on: paint mode swallows the pointer, and
    // only the (now disabled) toggle could leave it; shelved windows are hidden and could not be brought back.
    if (!cfg.effects.paint and server.paint_on) {
        server.paint_on = false;
        server.paint_down = false;
        server.paint_pts.clearRetainingCapacity();
    }
    if (!cfg.effects.fire) server.fire_on = false;
    if (!cfg.effects.lens) server.lens_on = false;
    if (!cfg.effects.shelf) {
        for (server.managed.items) |t| {
            if (!t.shelved) continue;
            t.shelved = false;
            showIfVisible(t);
        }
    }
    server.filter = cfg.effects.filter;
    if (!cfg.effects.zoom) server.zoom_target = 1;
    if (server.overview != null and !(cfg.effects.scale or cfg.effects.expo or cfg.effects.switcher != .off)) closeOverview(null);
    config.free(gpa, cfg);
    cfg.keys = &.{};
    if (dimming_changed) refreshOpacity();
    const was = server.policy;
    applyInput();
    server.ws.count = cfg.workspaces;
    // Windows on a desktop that is no more move to the last one there is.
    for (server.managed.items) |t| {
        if (t.workspace < server.ws.count) continue;
        t.workspace = server.ws.count - 1;
        showIfVisible(t);
    }
    if (server.ws.active >= server.ws.count) {
        // While locked switchWorkspace does nothing, and the index would stay out of range for good.
        if (server.locked) {
            server.ws.active = server.ws.count - 1;
            for (server.managed.items) |t| showIfVisible(t);
        } else switchWorkspace(server.ws.count - 1);
    }
    workspaces.refresh();
    server.policy = cfg.policy;
    server.layout_options = cfg.options;
    server.edge_snap = cfg.edge_snap;
    server.snap_layouts = cfg.snap_layouts;
    layout.choices = cfg.snap_layout_choices;
    // The card is built when first shown: a changed choice needs it built again.
    if (server.overlay_tree) |t| {
        c.wlr_scene_node_destroy(&t.node);
        server.overlay_tree = null;
        server.overlay_zones = std.mem.zeroes([layout.snap_layouts.len][4]?*c.wlr_scene_rect);
    }
    if (!cfg.edge_snap or !cfg.snap_layouts) hideSnapPreview();
    // The policy changed: put windows where it says (or back where they were).
    if (was != cfg.policy) {
        if (cfg.policy == .floating) {
            for (server.managed.items) |t| restore(t);
        }
    }
    arrange();
}

/// The most that is read of a settings file (1 MiB).
const max_settings_bytes = 1024 * 1024;

fn readFile(path: [:0]const u8) ?[]u8 {
    const file = c.fopen(path.ptr, "rb") orelse return null;
    defer _ = c.fclose(file);
    var list: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, file);
        if (n == 0) break;
        // A settings file is a few kilobytes; a huge one is a mistake (or a hostile file) and is not read.
        if (list.items.len + n > max_settings_bytes) {
            list.deinit(gpa);
            return null;
        }
        list.appendSlice(gpa, buf[0..n]) catch {
            list.deinit(gpa);
            return null;
        };
    }
    return list.toOwnedSlice(gpa) catch null;
}

/// SIGHUP: read the settings again.
fn onReload(_: c_int, _: ?*anyopaque) callconv(.c) c_int {
    c._wlr_log(c.WLR_INFO, "reloading the settings");
    loadConfig();
    return 0;
}

/// Settings (and the person's editor) rewrite compositor.toml; apply it as soon as it changes, without a signal.
var config_watch_fd: c_int = -1;
var config_name_buf: [256]u8 = undefined;
var config_name: []const u8 = "compositor.toml";

fn onConfigFileChanged(fd: c_int, _: u32, _: ?*anyopaque) callconv(.c) c_int {
    var buf: [4096]u8 align(@alignOf(c.struct_inotify_event)) = undefined;
    var changed = false;
    var switches = false;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) break;
        var off: usize = 0;
        while (off < @as(usize, @intCast(n))) {
            const ev: *const c.struct_inotify_event = @ptrCast(@alignCast(&buf[off]));
            const name_ptr: [*]const u8 = @ptrCast(&buf[off + @sizeOf(c.struct_inotify_event)]);
            if (ev.len > 0 and std.mem.eql(u8, std.mem.sliceTo(name_ptr[0..ev.len], 0), config_name)) changed = true;
            if (ev.len > 0 and std.mem.eql(u8, std.mem.sliceTo(name_ptr[0..ev.len], 0), "dkde.toml")) switches = true;
            off += @sizeOf(c.struct_inotify_event) + ev.len;
        }
    }
    if (changed) {
        c._wlr_log(c.WLR_INFO, "compositor.toml changed; reloading the settings");
        loadConfig();
    } else if (switches) applyWindowMemory();
    return 0;
}

fn watchConfigFile(display: *c.wl_display) void {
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
    config_watch_fd = fd;
    // dkde.toml is elsewhere when DKDE_COMPOSITOR_CONFIG points away.
    var dkde_buf: [1024]u8 = undefined;
    if (dkdeTomlPath(&dkde_buf)) |dkde_path| {
        const end = std.mem.lastIndexOfScalar(u8, dkde_path, '/') orelse 0;
        var other_buf: [1024]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&other_buf, "{s}", .{dkde_path[0..end]}, 0)) |other| {
            if (!std.mem.eql(u8, other, dir)) _ = c.inotify_add_watch(fd, other.ptr, c.IN_CLOSE_WRITE | c.IN_MOVED_TO | c.IN_DELETE | c.IN_MOVED_FROM);
        } else |_| {}
    }
    _ = c.wl_event_loop_add_fd(c.wl_display_get_event_loop(display), fd, c.WL_EVENT_READABLE, onConfigFileChanged, null);
}

/// SIGTERM or SIGINT: end the session (Settings' "Log Off" sends SIGTERM).
// What the test socket is told (testipc.zig). Only in a -Dtest-ipc build.

fn startTestSocket(display: *c.wl_display, name: [*c]const u8) void {
    const runtime = std.c.getenv("XDG_RUNTIME_DIR") orelse return;
    testipc.start(c.wl_display_get_event_loop(display).?, .{
        .locked = testLocked,
        .settled = testSettled,
        .hasWindow = testHasWindow,
        .write = testWrite,
    }, std.mem.span(runtime), std.mem.span(@as([*:0]const u8, @ptrCast(name)))) catch |err| {
        c._wlr_log(c.WLR_ERROR, "no test socket: %s", @errorName(err).ptr);
    };
}

fn testLocked() bool {
    return server.locked;
}

fn testSettled() bool {
    return server.animating == 0 and server.cube == null and !server.settle_queued;
}

/// A client's text, as JSON can carry it.
fn testText(text: [*c]const u8) []const u8 {
    const s = std.mem.span(@as([*:0]const u8, @ptrCast(text)));
    return if (std.unicode.utf8ValidateSlice(s)) s else "";
}

fn testHasWindow(app_id: []const u8) bool {
    for (server.toplevels.items) |t| if (std.mem.eql(u8, testText(t.appId()), app_id)) return true;
    return false;
}

fn testWrite(what: testipc.Host.What, out: *std.ArrayList(u8)) anyerror!void {
    switch (what) {
        .windows => {
            try out.append(std.heap.c_allocator, '[');
            for (server.toplevels.items, 0..) |t, i| {
                const g = geometryOf(t);
                try testValue(out, .{
                    .app_id = testText(t.appId()),
                    .title = testText(t.title()),
                    .x = g.x,
                    .y = g.y,
                    .width = g.w,
                    .height = g.h,
                    .workspace = t.workspace,
                    .focused = isFocused(t),
                    .minimized = t.minimized,
                    .maximized = t.maximized,
                    .fullscreen = t.fullscreen,
                    .raised = t.tree.*.node.parent == server.fs_tree,
                    .floating = t.floating,
                    .x11 = t.xs != null,
                });
                if (i + 1 < server.toplevels.items.len) try out.append(std.heap.c_allocator, ',');
            }
            try out.append(std.heap.c_allocator, ']');
        },
        .outputs => {
            try out.append(std.heap.c_allocator, '[');
            for (server.outputs.items, 0..) |o, i| {
                var box: c.wlr_box = std.mem.zeroes(c.wlr_box);
                c.wlr_output_layout_get_box(server.output_layout, o.output, &box);
                try testValue(out, .{
                    .name = testText(o.output.name),
                    .x = box.x,
                    .y = box.y,
                    .width = box.width,
                    .height = box.height,
                    .scale = o.output.scale,
                });
                if (i + 1 < server.outputs.items.len) try out.append(std.heap.c_allocator, ',');
            }
            try out.append(std.heap.c_allocator, ']');
        },
        .state => try testValue(out, .{ .locked = server.locked, .workspace = server.ws.active, .settled = testSettled() }),
    }
}

fn testValue(out: *std.ArrayList(u8), value: anytype) !void {
    const text = try std.json.Stringify.valueAlloc(std.heap.c_allocator, value, .{});
    defer std.heap.c_allocator.free(text);
    try out.appendSlice(std.heap.c_allocator, text);
}

fn onTerminate(_: c_int, data: ?*anyopaque) callconv(.c) c_int {
    c.wl_display_terminate(@ptrCast(@alignCast(data)));
    return 0;
}

// ---- autostart -----------------------------------------------------------------------------------------------

/// What a session needs running beside the compositor: the same as dkde's labwc autostart. A user's own
/// `~/.config/dkde/autostart` (a shell script) replaces it. Set DKDE_NO_AUTOSTART to start nothing (tests).
const default_autostart =
    // Programs the bus starts for the session (portals, gvfs helpers) need to know which display this is.
    "command -v dbus-update-activation-environment >/dev/null 2>&1 && dbus-update-activation-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE DKDE_SESSION_PID 2>/dev/null\n" ++
    // The panel is started again when it ends; five quick ends in a row slow that to one try in 30 s.
    "(n=0; while kill -0 \"$DKDE_SESSION_PID\" 2>/dev/null; do t=$(date +%s); dkde-panel; if [ $(($(date +%s) - t)) -lt 10 ]; then n=$((n + 1)); else n=0; fi; echo \"dkde-panel ended\" >&2; if [ $n -ge 5 ]; then sleep 30; else sleep 1; fi; done) &\n" ++
    "[ -f \"${XDG_CONFIG_HOME:-$HOME/.config}/dkde/display.sh\" ] && sh \"${XDG_CONFIG_HOME:-$HOME/.config}/dkde/display.sh\" &\n" ++
    "(n=0; while kill -0 \"$DKDE_SESSION_PID\" 2>/dev/null && [ $n -lt 5 ]; do t=$(date +%s); dkde-idle; if [ $(($(date +%s) - t)) -lt 10 ]; then n=$((n + 1)); else n=0; fi; sleep 2; done\n" ++
    " [ $n -ge 5 ] && command -v notify-send >/dev/null 2>&1 && notify-send -u critical 'Screen lock' 'dkde-idle keeps ending: the screen will not lock by itself.') &\n" ++
    "command -v pkexec >/dev/null 2>&1 && dkde-polkit &\n" ++
    // Sound: the audio server, its session manager and the PulseAudio socket. Left alone when something else
    // already runs it (the socket is there: systemd user units, a dinit user service); the other two wait for
    // the first one's socket, which they connect to.
    "if command -v pipewire >/dev/null 2>&1 && [ ! -S \"${XDG_RUNTIME_DIR:-/nonexistent}/pipewire-0\" ]; then\n" ++
    "  (pipewire >/dev/null 2>&1 & n=0; while [ ! -S \"$XDG_RUNTIME_DIR/pipewire-0\" ] && [ $n -lt 10 ]; do sleep 1; n=$((n + 1)); done\n" ++
    "   command -v wireplumber >/dev/null 2>&1 && wireplumber >/dev/null 2>&1 &\n" ++
    "   command -v pipewire-pulse >/dev/null 2>&1 && pipewire-pulse >/dev/null 2>&1 &) &\n" ++
    "fi\n";

fn runAutostart() void {
    if (kiosk) |command| {
        runCommand(command);
        return;
    }
    if (std.c.getenv("DKDE_NO_AUTOSTART") != null) return;
    var path_buf: [1024]u8 = undefined;
    const user_script: ?[:0]const u8 = blk: {
        if (std.c.getenv("XDG_CONFIG_HOME")) |d| break :blk std.fmt.bufPrintSentinel(&path_buf, "{s}/dkde/autostart", .{std.mem.span(d)}, 0) catch null;
        const home = std.c.getenv("HOME") orelse break :blk null;
        break :blk std.fmt.bufPrintSentinel(&path_buf, "{s}/.config/dkde/autostart", .{std.mem.span(home)}, 0) catch null;
    };
    if (user_script) |path| {
        if (c.access(path.ptr, c.R_OK) == 0) {
            // In single quotes, with any quote of its own written as '\'' : the path comes from the environment.
            var quoted: std.ArrayList(u8) = .empty;
            defer quoted.deinit(gpa);
            quoted.append(gpa, '\'') catch return;
            for (std.mem.span(path.ptr)) |ch| {
                if (ch == '\'') quoted.appendSlice(gpa, "'\\''") catch return else quoted.append(gpa, ch) catch return;
            }
            quoted.append(gpa, '\'') catch return;
            const line = std.fmt.allocPrint(gpa, "command -v dbus-update-activation-environment >/dev/null 2>&1 && dbus-update-activation-environment WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE DKDE_SESSION_PID 2>/dev/null; sh {s}", .{quoted.items}) catch return;
            defer gpa.free(line);
            runCommand(line);
            return;
        }
    }
    // Written to a file first: the script has quotes of its own. A name nobody can
    // guess, made new: a fixed name in /tmp could be a link someone else planted.
    var dir: []const u8 = if (std.c.getenv("XDG_RUNTIME_DIR")) |r| std.mem.span(r) else "/tmp";
    if (std.mem.indexOfScalar(u8, dir, '\'') != null) dir = "/tmp"; // it goes into the command line in single quotes
    const script_path = std.fmt.bufPrintSentinel(&path_buf, "{s}/dkde-autostart.XXXXXX", .{dir}, 0) catch return;
    const fd = c.mkstemp(script_path.ptr);
    if (fd < 0) return;
    _ = c.write(fd, default_autostart.ptr, default_autostart.len);
    _ = c.close(fd);
    var cmd_buf: [1100]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cmd_buf, "sh '{s}'; rm -f '{s}'", .{ script_path, script_path }) catch return;
    runCommand(cmd);
}

// ---- start ---------------------------------------------------------------------------------------------------

const version = "0.3.9-rc26";

const help_text =
    "dkde-compositor - DKDE's own Wayland compositor\n\n" ++
    "USAGE:\n" ++
    "    dkde-compositor                     run the desktop session compositor\n" ++
    "    dkde-compositor --kiosk COMMAND     login screen: only COMMAND\n" ++
    "    dkde-compositor --app COMMAND       one program full screen (dkde-run)\n\n" ++
    "MODES:\n" ++
    "    --kiosk COMMAND  Start only COMMAND (a shell command line): no shortcuts,\n" ++
    "                     no X11 programs, no Alt-drag. COMMAND ends the session\n" ++
    "                     with: kill \"$DKDE_SESSION_PID\"\n" ++
    "    --app COMMAND    Start only COMMAND with its windows maximized and X11\n" ++
    "                     programs supported. Only Alt+Tab, Alt+F4, Shift+F8 and\n" ++
    "                     your [keys] work. The last of --kiosk/--app given wins.\n\n" ++
    "GENERAL OPTIONS:\n" ++
    "    -h, --help       Show this help and exit (status 0).\n" ++
    "    -V, --version    Show the version and exit (status 0).\n\n" ++
    "ENVIRONMENT:\n" ++
    "    DKDE_COMPOSITOR_CONFIG=FILE  settings file instead of\n" ++
    "                                 ~/.config/dkde/compositor.toml\n" ++
    "    DKDE_DEBUG=1                 log at debug level\n" ++
    "    DKDE_NO_AUTOSTART=1          start no session programs\n" ++
    "    DKDE_NO_XWAYLAND=1           do not offer Xwayland\n" ++
    "    DKDE_OUTPUT_SIZE=WxH         size of a headless output\n" ++
    "    WLR_BACKENDS, WLR_RENDERER   wlroots: drm, wayland, x11, headless;\n" ++
    "                                 gles2 or pixman (effects need gles2)\n\n" ++
    "SIGNALS:\n" ++
    "    SIGHUP re-reads the settings; SIGTERM or SIGINT end the session.\n\n" ++
    "EXIT STATUS:\n" ++
    "    0 normal end   1 could not start (see the log)   2 bad option\n\n" ++
    "EXAMPLES:\n" ++
    "    Nested in another Wayland session:   dkde-compositor\n" ++
    "    Try another settings file:           DKDE_COMPOSITOR_CONFIG=./c.toml \\\n" ++
    "                                           dkde-compositor\n" ++
    "    Reload settings of a running one:    kill -HUP $DKDE_SESSION_PID\n\n" ++
    "DOCUMENTATION:\n" ++
    "    man dkde-compositor     man compositor.toml\n";

pub fn main(init: std.process.Init.Minimal) !void {
    // The command-line contract every dkde program follows: --help and --version exit 0; an unknown option exits 2.
    var args = init.args.vector[1..];
    while (args.len > 0) {
        const arg = std.mem.span(args[0]);
        args = args[1..];
        if ((std.mem.eql(u8, arg, "--kiosk") or std.mem.eql(u8, arg, "--app")) and args.len > 0) {
            app_mode = std.mem.eql(u8, arg, "--app");
            kiosk = std.mem.span(args[0]);
            args = args[1..];
            continue;
        }
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            _ = std.c.write(1, help_text.ptr, help_text.len);
            return;
        }
        if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            const text = "dkde-compositor " ++ version ++ "\n";
            _ = std.c.write(1, text.ptr, text.len);
            return;
        }
        if (arg.len > 0 and arg[0] == '-') {
            const text = "dkde-compositor: unknown option\nTry 'dkde-compositor --help'.\n";
            _ = std.c.write(2, text.ptr, text.len);
            std.process.exit(2);
        }
    }
    loadEnvironmentFile();
    // Settings > For developers: the log level (wlroots has error, info and debug) and a log file.
    const dev = developer.read_file();
    // Under dkde-run, what the program prints belongs to the terminal it was started from.
    if (!app_mode) developer.redirectStderr(dev, "dkde-compositor");
    c.wlr_log_init(if (dev.debug()) c.WLR_DEBUG else if (dev.level == .err or dev.level == .warn) c.WLR_ERROR else c.WLR_INFO, null);
    c._wlr_log(c.WLR_INFO, "dkde-compositor %s starting (log level %s)", version.ptr, @tagName(dev.level).ptr);

    const display = c.wl_display_create() orelse return error.NoDisplay;
    var session: ?*c.wlr_session = null;
    const backend = c.wlr_backend_autocreate(c.wl_display_get_event_loop(display), @ptrCast(&session)) orelse return error.NoBackend;
    const renderer = c.wlr_renderer_autocreate(backend) orelse return error.NoRenderer;
    _ = c.wlr_renderer_init_wl_display(renderer, display);
    const allocator = c.wlr_allocator_autocreate(backend, renderer) orelse return error.NoAllocator;

    // Sandboxes mark their programs' connections with this, and the filter
    // then keeps from them what reaches past the sandbox.
    const security_context = c.wlr_security_context_manager_v1_create(display) orelse return error.NoProtocol;
    c.wl_display_set_global_filter(display, offerGlobal, security_context);

    // The protocols every client expects.
    const compositor = c.wlr_compositor_create(display, 5, renderer) orelse return error.NoProtocol;
    _ = c.wlr_subcompositor_create(display);
    _ = c.wlr_data_device_manager_create(display);
    _ = c.wlr_screencopy_manager_v1_create(display);
    // The newer way to capture the screen, which recorders and screen sharing are moving to.
    _ = c.wlr_ext_image_copy_capture_manager_v1_create(display, 1);
    _ = c.wlr_ext_output_image_capture_source_manager_v1_create(display, 1);
    // Virtual machines and remote desktops ask for the keys that are otherwise ours.
    shortcuts_inhibit = c.wlr_keyboard_shortcuts_inhibit_v1_create(display) orelse return error.NoProtocol;
    tablet_manager = c.wlr_tablet_v2_create(display) orelse return error.NoProtocol;

    const output_layout = c.wlr_output_layout_create(display) orelse return error.NoLayout;
    _ = c.wlr_xdg_output_manager_v1_create(display, output_layout);
    const scene = c.wlr_scene_create() orelse return error.NoScene;
    const scene_layout = c.wlr_scene_attach_output_layout(scene, output_layout) orelse return error.NoScene;
    const xdg_shell = c.wlr_xdg_shell_create(display, 3) orelse return error.NoXdgShell;
    const layer_shell = c.wlr_layer_shell_v1_create(display, 4) orelse return error.NoLayerShell;
    const foreign = c.wlr_foreign_toplevel_manager_v1_create(display) orelse return error.NoForeignToplevel;
    var trees: [5]*c.wlr_scene_tree = undefined;
    for (&trees) |*t| t.* = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.NoScene;
    const fs_tree = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.NoScene;
    c.wlr_scene_node_place_below(&fs_tree.*.node, &trees[4].*.node);
    const menu_tree = c.wlr_scene_tree_create(&scene.*.tree) orelse return error.NoScene;
    c.wlr_scene_node_place_below(&menu_tree.*.node, &trees[4].*.node);
    const decoration_manager = c.wlr_xdg_decoration_manager_v1_create(display) orelse return error.NoProtocol;
    const virtual_keyboard = c.wlr_virtual_keyboard_manager_v1_create(display) orelse return error.NoProtocol;
    const virtual_pointer = c.wlr_virtual_pointer_manager_v1_create(display) orelse return error.NoProtocol;
    _ = c.wlr_primary_selection_v1_device_manager_create(display);
    _ = c.wlr_viewporter_create(display);
    relative_pointer = c.wlr_relative_pointer_manager_v1_create(display);
    pointer_constraints = c.wlr_pointer_constraints_v1_create(display);
    if (pointer_constraints) |pc| listen(&pc.*.events.new_constraint, &new_constraint_listener, onNewConstraint);
    if (c.wlr_xdg_activation_v1_create(display)) |activation| listen(&activation.*.events.request_activate, &activation_listener, onActivationRequest);
    _ = c.wlr_fractional_scale_manager_v1_create(display, 1);
    const shape_manager = c.wlr_cursor_shape_manager_v1_create(display, 1) orelse return error.NoProtocol;
    const idle = c.wlr_idle_notifier_v1_create(display) orelse return error.NoProtocol;
    const output_manager = c.wlr_output_manager_v1_create(display) orelse return error.NoProtocol;
    const output_power = c.wlr_output_power_manager_v1_create(display) orelse return error.NoProtocol;
    const session_lock = c.wlr_session_lock_manager_v1_create(display) orelse return error.NoProtocol;
    const cursor = c.wlr_cursor_create() orelse return error.NoCursor;
    c.wlr_cursor_attach_output_layout(cursor, output_layout);
    const cursor_mgr = c.wlr_xcursor_manager_create(null, 24) orelse return error.NoCursor;
    const seat = c.wlr_seat_create(display, "seat0") orelse return error.NoSeat;

    server = .{
        .display = display,
        .backend = backend,
        .session = session,
        .renderer = renderer,
        .allocator = allocator,
        .scene = scene,
        .scene_layout = scene_layout,
        .output_layout = output_layout,
        .xdg_shell = xdg_shell,
        .layer_shell = layer_shell,
        .foreign = foreign,
        .trees = trees,
        .fs_tree = fs_tree,
        .menu_tree = menu_tree,
        .idle = idle,
        .output_manager = output_manager,
        .session_lock = session_lock,
        .cursor = cursor,
        .cursor_mgr = cursor_mgr,
        .seat = seat,
    };

    extras.init(display, scene, seat, idle, cursor);
    extras.visible = surfaceSeen;
    inputmethod.init(display, seat, output_layout, trees[4]);
    workspaces.init(display, &server.ws);
    server.gfx = gfx.Gfx.create(gpa, renderer);
    if (server.gfx == null) c._wlr_log(c.WLR_INFO, "effects: not using the GLES renderer; zoom and colour filters are off");
    loadConfig();
    _ = c.wl_event_loop_add_signal(c.wl_display_get_event_loop(display), c.SIGHUP, onReload, null);
    _ = c.wl_event_loop_add_signal(c.wl_display_get_event_loop(display), c.SIGTERM, onTerminate, display);
    _ = c.wl_event_loop_add_signal(c.wl_display_get_event_loop(display), c.SIGINT, onTerminate, display);
    watchConfigFile(display);
    listen(&output_layout.*.events.change, &server.layout_change, onLayoutChange);
    listen(&backend.*.events.new_output, &server.new_output, onNewOutput);
    listen(&backend.*.events.destroy, &backend_destroy, onBackendDestroy);
    if (session) |s| listen(&s.events.destroy, &server.session_destroy, onSessionDestroy);
    listen(&xdg_shell.*.events.new_toplevel, &server.new_xdg_toplevel, onNewToplevel);
    listen(&xdg_shell.*.events.new_popup, &server.new_xdg_popup, onNewPopup);
    listen(&layer_shell.*.events.new_surface, &server.new_layer_surface, onNewLayerSurface);
    listen(&cursor.*.events.motion, &server.cursor_motion, onCursorMotion);
    listen(&cursor.*.events.motion_absolute, &server.cursor_motion_absolute, onCursorMotionAbsolute);
    listen(&cursor.*.events.button, &server.cursor_button, onCursorButton);
    listen(&cursor.*.events.tablet_tool_axis, &pen_axis, onPenAxis);
    listen(&cursor.*.events.tablet_tool_proximity, &pen_proximity, onPenProximity);
    listen(&cursor.*.events.tablet_tool_tip, &pen_tip, onPenTip);
    listen(&cursor.*.events.tablet_tool_button, &pen_button, onPenButton);
    listen(&cursor.*.events.touch_down, &touch_down_l, onTouchDown);
    listen(&cursor.*.events.touch_motion, &touch_motion_l, onTouchMotion);
    listen(&cursor.*.events.touch_up, &touch_up_l, onTouchUp);
    listen(&cursor.*.events.touch_cancel, &touch_cancel_l, onTouchCancel);
    listen(&cursor.*.events.touch_frame, &touch_frame_l, onTouchFrame);
    listen(&cursor.*.events.axis, &server.cursor_axis, onCursorAxis);
    listen(&cursor.*.events.frame, &server.cursor_frame, onCursorFrame);
    listen(&backend.*.events.new_input, &server.new_input, onNewInput);
    listen(&session_lock.*.events.new_lock, &server.new_lock, onNewLock);
    listen(&output_manager.*.events.apply, &server.output_apply, onOutputApply);
    listen(&output_manager.*.events.@"test", &server.output_test, onOutputTest);
    listen(&output_power.*.events.set_mode, &server.output_power, onOutputPower);
    listen(&decoration_manager.*.events.new_toplevel_decoration, &server.new_decoration, onNewDecoration);
    listen(&virtual_keyboard.*.events.new_virtual_keyboard, &server.new_virtual_keyboard, onNewVirtualKeyboard);
    listen(&shortcuts_inhibit.?.events.new_inhibitor, &new_inhibitor, onNewInhibitor);
    listen(&virtual_pointer.*.events.new_virtual_pointer, &server.new_virtual_pointer, onNewVirtualPointer);
    listen(&shape_manager.*.events.request_set_shape, &server.request_set_shape, onRequestSetShape);
    listen(&seat.*.events.request_set_primary_selection, &server.request_set_primary, onRequestSetPrimary);
    listen(&seat.*.events.request_set_cursor, &server.request_cursor, onRequestCursor);
    listen(&seat.*.pointer_state.events.focus_change, &server.pointer_focus_change, onPointerFocusChange);
    listen(&seat.*.events.request_set_selection, &server.request_set_selection, onRequestSetSelection);
    listen(&seat.*.events.request_start_drag, &server.request_start_drag, onRequestStartDrag);
    listen(&seat.*.events.start_drag, &server.start_drag, onStartDrag);

    // X11 programs: Xwayland starts when the first one connects.
    var xwayland: ?*c.wlr_xwayland = null;
    if ((kiosk == null or app_mode) and std.c.getenv("DKDE_NO_XWAYLAND") == null) {
        xwayland = c.wlr_xwayland_create(display, compositor, true);
        if (xwayland) |xw| {
            listen(&xw.events.new_surface, &server.new_x_surface, onNewXSurface);
            c.wlr_xwayland_set_seat(xw, seat);
            _ = c.setenv("DISPLAY", xw.display_name, 1);
        }
    }

    const socket = c.wl_display_add_socket_auto(display) orelse return error.NoSocket;
    if (!c.wlr_backend_start(backend)) return error.BackendStart;
    _ = c.setenv("WAYLAND_DISPLAY", socket, 1);
    c._wlr_log(c.WLR_INFO, "dkde-compositor running on WAYLAND_DISPLAY=%s", socket);
    // Programs started by the session (Settings, the panel) learn who runs it, to find its config and to end it.
    if (test_ipc) startTestSocket(display, socket);
    defer if (test_ipc) testipc.stop();
    _ = c.setenv("DKDE_SESSION_COMPOSITOR", "dkde-compositor", 1);
    var pid_buf: [24]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&pid_buf, "{d}", .{c.getpid()}, 0)) |pid| _ = c.setenv("DKDE_SESSION_PID", pid.ptr, 1) else |_| {}
    runAutostart();

    c.wl_display_run(display);

    workspaces.deinit();
    if (xwayland) |xw| {
        unlisten(&server.new_x_surface);
        c.wlr_xwayland_destroy(xw);
    }
    // Detach the listeners first: wlroots asserts that none are left when it frees an object.
    // wlroots asserts at display destruction that nobody listens on these any more.
    unlisten(&new_constraint_listener);
    unlisten(&activation_listener);
    unlisten(&server.new_output);
    unlisten(&server.session_destroy);
    unlisten(&server.layout_change);
    unlisten(&server.new_xdg_toplevel);
    unlisten(&server.new_xdg_popup);
    unlisten(&server.new_layer_surface);
    unlisten(&server.cursor_motion);
    unlisten(&server.cursor_motion_absolute);
    unlisten(&server.cursor_button);
    unlisten(&server.cursor_axis);
    unlisten(&server.cursor_frame);
    unlisten(&touch_down_l);
    unlisten(&touch_motion_l);
    unlisten(&touch_up_l);
    unlisten(&touch_cancel_l);
    unlisten(&touch_frame_l);
    unlisten(&pen_axis);
    unlisten(&pen_proximity);
    unlisten(&pen_tip);
    unlisten(&pen_button);
    if (shortcuts_inhibit != null) unlisten(&new_inhibitor);
    unlisten(&server.new_input);
    unlisten(&server.new_lock);
    unlisten(&server.output_apply);
    unlisten(&server.output_test);
    unlisten(&server.output_power);
    unlisten(&server.new_decoration);
    unlisten(&server.new_virtual_keyboard);
    unlisten(&server.new_virtual_pointer);
    unlisten(&server.request_set_shape);
    unlisten(&server.request_set_primary);
    unlisten(&server.request_cursor);
    unlisten(&server.pointer_focus_change);
    unlisten(&server.request_set_selection);
    unlisten(&server.request_start_drag);
    unlisten(&server.start_drag);
    extras.finish();
    inputmethod.finish();
    // Shut down in the order wlroots wants: clients, then the scene, then the rest.
    c.wl_display_destroy_clients(display);
    c.wlr_scene_node_destroy(&scene.*.tree.node);
    c.wlr_xcursor_manager_destroy(cursor_mgr);
    c.wlr_cursor_destroy(cursor);
    c.wlr_allocator_destroy(allocator);
    c.wlr_renderer_destroy(renderer);
    if (!backend_gone) {
        unlisten(&backend_destroy);
        c.wlr_backend_destroy(backend);
    }
    c.wl_display_destroy(display);
}
